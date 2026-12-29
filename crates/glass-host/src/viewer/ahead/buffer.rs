//! A picture's memory: read where the decoder put it, and copies to draw in.

use std::ptr::NonNull;

use objc2_core_foundation::{CFBoolean, CFDictionary, CFNumber, CFRetained, CFString, CFType};
use objc2_core_video::*;

use super::{Out, Pic, Picture};

const FORMAT: u32 = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;

impl Picture {
    pub fn size(&self) -> (usize, usize) {
        (CVPixelBufferGetWidth(&self.0), CVPixelBufferGetHeight(&self.0))
    }

    /// `None`: it isn't one that can be read.
    pub(super) fn read<R>(&self, f: impl FnOnce(&Pic) -> R) -> Option<R> {
        let (w, h) = self.size();
        if w < 64 || h < 64 {
            return None;
        }
        let held = Locked::new(self, CVPixelBufferLockFlags::ReadOnly)?;
        let [(y, y_stride), (uv, uv_stride)] = held.planes;
        // The buffer is locked, so these stay for as long as `held` does; nothing writes to a decoded picture.
        let (y, uv) = unsafe { (std::slice::from_raw_parts(y, y_stride * h), std::slice::from_raw_parts(uv, uv_stride * h.div_ceil(2))) };
        Some(f(&Pic { w, h, y, y_stride, uv, uv_stride }))
    }
}

struct Locked<'a> {
    of: &'a Picture,
    how: CVPixelBufferLockFlags,
    /// Each one's memory, and the bytes from row to row.
    planes: [(*mut u8, usize); 2],
}

impl<'a> Locked<'a> {
    fn new(of: &'a Picture, how: CVPixelBufferLockFlags) -> Option<Self> {
        if CVPixelBufferGetPixelFormatType(&of.0) != FORMAT || unsafe { CVPixelBufferLockBaseAddress(&of.0, how) } != 0 {
            return None;
        }
        let planes = [0, 1].map(|i| (CVPixelBufferGetBaseAddressOfPlane(&of.0, i).cast(), CVPixelBufferGetBytesPerRowOfPlane(&of.0, i)));
        let locked = Self { of, how, planes };
        planes.iter().all(|(p, _)| !p.is_null()).then_some(locked)
    }
}

impl Drop for Locked<'_> {
    fn drop(&mut self) {
        unsafe { CVPixelBufferUnlockBaseAddress(&self.of.0, self.how) };
    }
}

/// Buffers for copies: none is given again that a window still draws from.
pub struct Pool {
    of: CFRetained<CVPixelBufferPool>,
    size: (usize, usize),
}

// Thread-safe, as Core Video's objects are.
unsafe impl Send for Pool {}

impl Pool {
    fn new(size: (usize, usize)) -> Option<Self> {
        let [format, w, h] = [FORMAT as i32, size.0 as i32, size.1 as i32].map(CFNumber::new_i32);
        let none = CFDictionary::<CFString, CFType>::from_slices(&[], &[]);
        let yes = CFBoolean::new(true);
        let attrs = unsafe {
            CFDictionary::<CFString, CFType>::from_slices(
                &[kCVPixelBufferPixelFormatTypeKey, kCVPixelBufferWidthKey, kCVPixelBufferHeightKey, kCVPixelBufferIOSurfacePropertiesKey, kCVPixelBufferMetalCompatibilityKey],
                &[format.as_ref(), w.as_ref(), h.as_ref(), none.as_ref(), yes.as_ref()],
            )
        };
        let mut raw: *mut CVPixelBufferPool = std::ptr::null_mut();
        let made = unsafe { CVPixelBufferPool::create(None, None, Some(attrs.as_opaque()), NonNull::from(&mut raw)) };
        let of = unsafe { CFRetained::from_raw(NonNull::new(raw).filter(|_| made == 0)?) };
        Some(Self { of, size })
    }

    pub fn picture(&self) -> Option<Picture> {
        let mut raw: *mut CVPixelBuffer = std::ptr::null_mut();
        let made = unsafe { CVPixelBufferPool::create_pixel_buffer(None, &self.of, NonNull::from(&mut raw)) };
        Some(Picture(unsafe { CFRetained::from_raw(NonNull::new(raw).filter(|_| made == 0)?) }))
    }

    /// A copy of `from`, with `draw` over it.
    pub fn copy(pool: &mut Option<Pool>, from: &Picture, draw: impl FnOnce(&Pic, &mut Out)) -> Option<Picture> {
        let size = from.size();
        if pool.as_ref().is_none_or(|p| p.size != size) {
            *pool = Pool::new(size);
        }
        let to = pool.as_ref()?.picture()?;
        from.read(|p| to.write(|out| {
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
        Some(to)
    }
}

impl Picture {
    /// Only for one nobody else has yet.
    pub(super) fn write<R>(&self, f: impl FnOnce(&mut Out) -> R) -> Option<R> {
        let held = Locked::new(self, CVPixelBufferLockFlags(0))?;
        let ((w, h), [(y, y_stride), (uv, uv_stride)]) = (self.size(), held.planes);
        let (y, uv) = unsafe { (std::slice::from_raw_parts_mut(y, y_stride * h), std::slice::from_raw_parts_mut(uv, uv_stride * h.div_ceil(2))) };
        Some(f(&mut Out { w, h, y, y_stride, uv, uv_stride }))
    }
}

/// For tests.
#[cfg(test)]
pub fn blank(w: usize, h: usize) -> Picture {
    Pool::new((w, h)).and_then(|p| p.picture()).expect("a picture")
}
