//! A picture's memory: read where the decoder put it, and copies to draw in.

use std::ptr::NonNull;

use objc2_core_foundation::{CFBoolean, CFDictionary, CFNumber, CFRetained, CFString, CFType};
use objc2_core_video::*;

use super::{Out, Pic, Picture};

const HALF: u32 = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
const FULL: u32 = kCVPixelFormatType_444YpCbCr8BiPlanarFullRange;

impl Picture {
    pub fn size(&self) -> (usize, usize) {
        (CVPixelBufferGetWidth(self.decoded()), CVPixelBufferGetHeight(self.decoded()))
    }

    /// `None`: it isn't one that can be read.
    pub(super) fn read<R>(&self, f: impl FnOnce(&Pic) -> R) -> Option<R> {
        let (w, h) = self.size();
        if w < 64 || h < 64 {
            return None;
        }
        let held = Locked::read(self.decoded())?;
        let ((y, y_stride), (uv, uv_stride)) = (held.luma(), held.colour());
        Some(f(&Pic { w, h, y, y_stride, uv, uv_stride, full: held.full }))
    }
}

/// A buffer's two planes, held in memory: its luma, and its colour (as large in 4:4:4, half as wide and high in 4:2:0).
pub struct Locked<'a> {
    of: &'a CVPixelBuffer,
    how: CVPixelBufferLockFlags,
    pub w: usize,
    pub h: usize,
    full: bool,
    /// Each one's memory, and the bytes from row to row.
    planes: [(*mut u8, usize); 2],
}

impl<'a> Locked<'a> {
    pub fn read(of: &'a CVPixelBuffer) -> Option<Self> {
        Self::new(of, CVPixelBufferLockFlags::ReadOnly)
    }

    /// Only for one nobody else has yet.
    pub fn write(of: &'a CVPixelBuffer) -> Option<Self> {
        Self::new(of, CVPixelBufferLockFlags(0))
    }

    fn new(of: &'a CVPixelBuffer, how: CVPixelBufferLockFlags) -> Option<Self> {
        let format = CVPixelBufferGetPixelFormatType(of);
        if !matches!(format, HALF | FULL) || unsafe { CVPixelBufferLockBaseAddress(of, how) } != 0 {
            return None;
        }
        let planes = [0, 1].map(|i| (CVPixelBufferGetBaseAddressOfPlane(of, i).cast(), CVPixelBufferGetBytesPerRowOfPlane(of, i)));
        let locked = Self { of, how, w: CVPixelBufferGetWidth(of), h: CVPixelBufferGetHeight(of), full: format == FULL, planes };
        planes.iter().all(|(p, _)| !p.is_null()).then_some(locked)
    }

    fn rows(&self, plane: usize) -> usize {
        if plane == 0 || self.full { self.h } else { self.h.div_ceil(2) }
    }

    fn plane(&self, i: usize) -> (&[u8], usize) {
        let (at, stride) = self.planes[i];
        // The buffer is locked, so it stays for as long as this does; nothing writes to one that's read.
        (unsafe { std::slice::from_raw_parts(at, stride * self.rows(i)) }, stride)
    }

    pub fn luma(&self) -> (&[u8], usize) {
        self.plane(0)
    }

    pub fn colour(&self) -> (&[u8], usize) {
        self.plane(1)
    }

    /// To write in (`write`).
    pub fn both(&mut self) -> [(&mut [u8], usize); 2] {
        assert!(self.how == CVPixelBufferLockFlags(0));
        [0, 1].map(|i| {
            let (at, stride) = self.planes[i];
            (unsafe { std::slice::from_raw_parts_mut(at, stride * self.rows(i)) }, stride)
        })
    }
}

impl Drop for Locked<'_> {
    fn drop(&mut self) {
        unsafe { CVPixelBufferUnlockBaseAddress(self.of, self.how) };
    }
}

/// Buffers for copies: none is given again that a window still draws from.
pub struct Pool {
    of: CFRetained<CVPixelBufferPool>,
    size: (usize, usize),
    format: u32,
}

// Thread-safe, as Core Video's objects are.
unsafe impl Send for Pool {}

impl Pool {
    fn new(size: (usize, usize), format: u32) -> Option<Self> {
        let [kind, w, h] = [format as i32, size.0 as i32, size.1 as i32].map(CFNumber::new_i32);
        let none = CFDictionary::<CFString, CFType>::from_slices(&[], &[]);
        let yes = CFBoolean::new(true);
        let attrs = unsafe {
            CFDictionary::<CFString, CFType>::from_slices(
                &[kCVPixelBufferPixelFormatTypeKey, kCVPixelBufferWidthKey, kCVPixelBufferHeightKey, kCVPixelBufferIOSurfacePropertiesKey, kCVPixelBufferMetalCompatibilityKey],
                &[kind.as_ref(), w.as_ref(), h.as_ref(), none.as_ref(), yes.as_ref()],
            )
        };
        let mut raw: *mut CVPixelBufferPool = std::ptr::null_mut();
        let made = unsafe { CVPixelBufferPool::create(None, None, Some(attrs.as_opaque()), NonNull::from(&mut raw)) };
        let of = unsafe { CFRetained::from_raw(NonNull::new(raw).filter(|_| made == 0)?) };
        Some(Self { of, size, format })
    }

    /// The one in `pool` if its buffers are like this, else a new one there.
    pub fn of(pool: &mut Option<Pool>, size: (usize, usize), format: u32) -> Option<&Pool> {
        if pool.as_ref().is_none_or(|p| (p.size, p.format) != (size, format)) {
            *pool = Pool::new(size, format);
        }
        pool.as_ref()
    }

    pub fn buffer(&self) -> Option<CFRetained<CVPixelBuffer>> {
        let mut raw: *mut CVPixelBuffer = std::ptr::null_mut();
        let made = unsafe { CVPixelBufferPool::create_pixel_buffer(None, &self.of, NonNull::from(&mut raw)) };
        Some(unsafe { CFRetained::from_raw(NonNull::new(raw).filter(|_| made == 0)?) })
    }
}

/// Copies to draw in.
#[derive(Default)]
pub struct Copies {
    pool: Option<Pool>,
    /// For what's drawn of them, in full colour.
    doubled: Option<Pool>,
}

impl Copies {
    /// A copy of `from`, with `draw` over it.
    pub fn copy(&mut self, from: &Picture, draw: impl FnOnce(&Pic, &mut Out)) -> Option<Picture> {
        let to = Pool::of(&mut self.pool, from.size(), CVPixelBufferGetPixelFormatType(from.decoded()))?.buffer()?;
        from.read(|p| write(&to, |out| {
            for (out, out_stride, px, stride) in [(&mut *out.y, out.y_stride, p.y, p.y_stride), (&mut *out.uv, out.uv_stride, p.uv, p.uv_stride)] {
                if out_stride == stride {
                    out.copy_from_slice(px);
                } else {
                    for (o, i) in out.chunks_exact_mut(out_stride).zip(px.chunks_exact(stride)) {
                        let n = o.len().min(i.len());
                        o[..n].copy_from_slice(&i[..n]);
                    }
                }
            }
            draw(p, out)
        }))??;
        Picture::new(to, &mut self.doubled)
    }
}

/// Only in one nobody else has yet.
pub(super) fn write<R>(to: &CVPixelBuffer, f: impl FnOnce(&mut Out) -> R) -> Option<R> {
    let mut held = Locked::write(to)?;
    let (w, h, full) = (held.w, held.h, held.full);
    let [(y, y_stride), (uv, uv_stride)] = held.both();
    Some(f(&mut Out { w, h, y, y_stride, uv, uv_stride, full }))
}

/// For tests.
#[cfg(test)]
pub fn blank(w: usize, h: usize, full: bool) -> CFRetained<CVPixelBuffer> {
    Pool::new((w, h), if full { FULL } else { HALF }).and_then(|p| p.buffer()).expect("a buffer")
}
