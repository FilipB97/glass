//! Hardware H.264 / HEVC decoding with VideoToolbox, into IOSurface-backed pixel buffers
//! that GPUI's Metal renderer (on iOS, a sample buffer layer) draws as they are: no copy from
//! decode to screen. (But for those with colour as large as themselves on a Mac: `double`.)

use std::ffi::c_void;
use std::ptr::{self, NonNull};
use std::sync::Arc;

use anyhow::{Result, bail};
use objc2_core_foundation::{CFBoolean, CFDictionary, CFNumber, CFRetained, CFString, CFType};
use objc2_core_media::{
    CMBlockBuffer, CMFormatDescription, CMSampleBuffer, CMTime, CMVideoFormatDescriptionCreateFromH264ParameterSets,
    CMVideoFormatDescriptionCreateFromHEVCParameterSets, kCMBlockBufferAssureMemoryNowFlag, kCMVideoCodecType_HEVC,
};
use objc2_core_video::{
    CVImageBuffer, CVPixelBuffer, kCVPixelBufferIOSurfacePropertiesKey, kCVPixelBufferMetalCompatibilityKey,
    kCVPixelBufferPixelFormatTypeKey, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
    kCVPixelFormatType_444YpCbCr8BiPlanarFullRange,
};
use objc2_video_toolbox::{
    VTDecodeFrameFlags, VTDecodeInfoFlags, VTDecompressionOutputCallbackRecord, VTDecompressionSession,
    VTIsHardwareDecodeSupported, VTSessionCopyProperty, VTSessionSetProperty, kVTDecompressionPropertyKey_RealTime,
    kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
    kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder,
};

use super::annexb;

/// A decoded picture. Pixel buffers are reference counted and safe to hand between threads.
#[derive(Clone)]
pub struct Picture(
    /// What's drawn.
    pub CFRetained<CVPixelBuffer>,
    /// As it was decoded, where that isn't it (4:4:4).
    #[cfg(target_os = "macos")]
    Option<CFRetained<CVPixelBuffer>>,
);
unsafe impl Send for Picture {}
unsafe impl Sync for Picture {}

/// Where decoded frames go: (picture, frame id), or `None` when one couldn't be decoded.
pub type Output = Arc<dyn Fn(Option<(Picture, u32)>) + Send + Sync>;

/// Whether this Mac decodes HEVC in hardware (so the host may send it).
pub fn hevc_supported() -> bool {
    unsafe { VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) }
}

/// Whether this device decodes HEVC in 4:4:4 (sharp text), and in hardware as far as it says:
/// proved once, with a frame a Mac encoded. One viewer that can't takes it from them all.
pub fn full_colour_supported() -> bool {
    static OK: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *OK.get_or_init(|| {
        use std::sync::atomic::{AtomicBool, Ordering};
        let key: &[u8] = include_bytes!("testdata/hevc-444.bin");
        let decoded = Arc::new(AtomicBool::new(false));
        let d = decoded.clone();
        let ok = hevc_supported()
            && Decoder::new(key, true, Arc::new(move |p| d.store(p.is_some(), Ordering::Relaxed)))
                .and_then(|dec| dec.decode(key, 0).map(|()| dec.in_hardware()))
                .is_ok_and(|hardware| hardware != Some(false))
            && decoded.load(Ordering::Relaxed);
        tracing::info!("viewer: HEVC 4:4:4 decoding {}", if ok { "works" } else { "doesn't work" });
        ok
    })
}

#[cfg(target_os = "macos")]
impl Picture {
    /// `decoded` as it is, with what to draw of it. `None`: that can't be made.
    pub(super) fn new(decoded: CFRetained<CVPixelBuffer>, doubled: &mut Option<super::ahead::buffer::Pool>) -> Option<Self> {
        if objc2_core_video::CVPixelBufferGetPixelFormatType(&decoded) != kCVPixelFormatType_444YpCbCr8BiPlanarFullRange {
            return Some(Self(decoded, None));
        }
        Some(Self(super::double::doubled(doubled, &decoded)?, Some(decoded)))
    }

    pub(super) fn decoded(&self) -> &CVPixelBuffer {
        self.1.as_ref().unwrap_or(&self.0)
    }
}

#[cfg(target_os = "macos")]
impl Picture {
    /// The picture as a PNG (BT.709, full range: what the decoder was asked for).
    pub fn png(&self) -> Option<Vec<u8>> {
        use objc2_core_video::*;
        let pb = self.decoded();
        let part = if self.1.is_some() { 1 } else { 2 };
        unsafe { CVPixelBufferLockBaseAddress(pb, CVPixelBufferLockFlags::ReadOnly) };
        let (w, h) = (CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb));
        let (y, ys) = (CVPixelBufferGetBaseAddressOfPlane(pb, 0) as *const u8, CVPixelBufferGetBytesPerRowOfPlane(pb, 0));
        let (uv, uvs) = (CVPixelBufferGetBaseAddressOfPlane(pb, 1) as *const u8, CVPixelBufferGetBytesPerRowOfPlane(pb, 1));
        let mut rgb = vec![0u8; w * h * 3];
        for r in 0..h {
            for c in 0..w {
                let yv = unsafe { *y.add(r * ys + c) } as f32;
                let u = unsafe { *uv.add((r / part) * uvs + (c / part) * 2) } as f32 - 128.0;
                let v = unsafe { *uv.add((r / part) * uvs + (c / part) * 2 + 1) } as f32 - 128.0;
                let px = &mut rgb[(r * w + c) * 3..][..3];
                px[0] = (yv + 1.5748 * v).clamp(0.0, 255.0) as u8;
                px[1] = (yv - 0.1873 * u - 0.4681 * v).clamp(0.0, 255.0) as u8;
                px[2] = (yv + 1.8556 * u).clamp(0.0, 255.0) as u8;
            }
        }
        unsafe { CVPixelBufferUnlockBaseAddress(pb, CVPixelBufferLockFlags::ReadOnly) };
        let mut out = Vec::new();
        let mut enc = png::Encoder::new(&mut out, w as u32, h as u32);
        enc.set_color(png::ColorType::Rgb);
        enc.set_depth(png::BitDepth::Eight);
        enc.write_header().ok()?.write_image_data(&rgb).ok()?;
        Some(out)
    }
}

pub struct Decoder {
    session: CFRetained<VTDecompressionSession>,
    format: CFRetained<CMFormatDescription>,
    /// The parameter sets it was made for: new ones (a new size, codec) need a new decoder.
    params: Vec<Vec<u8>>,
    hevc: bool,
    /// The callback's context; lives as long as the session.
    _output: Box<Sink>,
}

// VTDecompressionSession is thread-safe; one stream's frames are decoded in order.
unsafe impl Send for Decoder {}

struct Sink {
    output: Output,
    /// Its pictures come one at a time.
    #[cfg(target_os = "macos")]
    doubled: std::sync::Mutex<Option<super::ahead::buffer::Pool>>,
}

impl Sink {
    fn picture(&self, image: CFRetained<CVPixelBuffer>) -> Option<Picture> {
        #[cfg(target_os = "macos")]
        return Picture::new(image, &mut self.doubled.lock().unwrap());
        #[cfg(target_os = "ios")]
        Some(Picture(image))
    }
}

unsafe extern "C-unwind" fn on_decoded(
    refcon: *mut c_void,
    frame_refcon: *mut c_void,
    status: i32,
    _flags: VTDecodeInfoFlags,
    image: *mut CVImageBuffer,
    _pts: CMTime,
    _duration: CMTime,
) {
    let sink = unsafe { &*(refcon as *const Sink) };
    let id = frame_refcon as usize as u32;
    let image = NonNull::new(image).filter(|_| status == 0).map(|image| unsafe { CFRetained::retain(image) });
    let picture = image.and_then(|image| sink.picture(image));
    if picture.is_none() {
        tracing::warn!("viewer: decode failed ({status})");
    }
    (sink.output)(picture.map(|p| (p, id)));
}

impl Decoder {
    /// A decoder for the stream a keyframe starts (its parameter sets).
    pub fn new(keyframe: &[u8], hevc: bool, output: Output) -> Result<Self> {
        let Some(sets) = annexb::parameter_sets(keyframe, hevc) else { bail!("keyframe without parameter sets") };
        let pointers: Vec<NonNull<u8>> = sets.iter().map(|s| NonNull::new(s.as_ptr() as *mut u8).unwrap()).collect();
        let sizes: Vec<usize> = sets.iter().map(|s| s.len()).collect();
        let mut format: *const CMFormatDescription = ptr::null();
        let status = unsafe {
            let (p, s, out) = (NonNull::new(pointers.as_ptr() as *mut _).unwrap(), NonNull::new(sizes.as_ptr() as *mut _).unwrap(), NonNull::from(&mut format));
            if hevc {
                CMVideoFormatDescriptionCreateFromHEVCParameterSets(None, sets.len(), p, s, 4, None, out)
            } else {
                CMVideoFormatDescriptionCreateFromH264ParameterSets(None, sets.len(), p, s, 4, out)
            }
        };
        let Some(format) = NonNull::new(format as *mut CMFormatDescription).filter(|_| status == 0) else {
            bail!("CMVideoFormatDescriptionCreate failed: {status}")
        };
        let format = unsafe { CFRetained::from_raw(format) };

        let yes = CFBoolean::new(true);
        let spec = unsafe {
            CFDictionary::<CFString, CFType>::from_slices(&[kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder], &[yes.as_ref()])
        };
        // What GPUI's renderer draws: bi-planar 4:2:0, full range, in an IOSurface Metal can use.
        // All the colour there is, where it can be shown.
        #[cfg(target_os = "macos")]
        let full = hevc && annexb::full_colour(keyframe) && {
            let size = unsafe { objc2_core_media::CMVideoFormatDescriptionGetDimensions(&format) };
            super::double::fits(size.width as usize, size.height as usize)
        };
        #[cfg(target_os = "ios")]
        let full = false;
        let pixel_format = if full { kCVPixelFormatType_444YpCbCr8BiPlanarFullRange } else { kCVPixelFormatType_420YpCbCr8BiPlanarFullRange };
        let pixel_format = CFNumber::new_i32(pixel_format as i32);
        let no_props = CFDictionary::<CFString, CFType>::from_slices(&[], &[]);
        let attrs = unsafe {
            CFDictionary::<CFString, CFType>::from_slices(
                &[kCVPixelBufferPixelFormatTypeKey, kCVPixelBufferMetalCompatibilityKey, kCVPixelBufferIOSurfacePropertiesKey],
                &[pixel_format.as_ref(), yes.as_ref(), no_props.as_ref()],
            )
        };
        let output = Box::new(Sink {
            output,
            #[cfg(target_os = "macos")]
            doubled: Default::default(),
        });
        let record = VTDecompressionOutputCallbackRecord {
            decompressionOutputCallback: Some(on_decoded),
            decompressionOutputRefCon: &*output as *const Sink as *mut c_void,
        };
        let mut raw: *mut VTDecompressionSession = ptr::null_mut();
        let status = unsafe {
            VTDecompressionSession::create(None, &format, Some(spec.as_opaque()), Some(attrs.as_opaque()), &record, NonNull::from(&mut raw))
        };
        let Some(raw) = NonNull::new(raw).filter(|_| status == 0) else { bail!("VTDecompressionSessionCreate failed: {status}") };
        let session = unsafe { CFRetained::from_raw(raw) };
        unsafe { VTSessionSetProperty(&session, kVTDecompressionPropertyKey_RealTime, Some(yes.as_ref())) };
        Ok(Self { session, format, params: sets.iter().map(|s| s.to_vec()).collect(), hevc, _output: output })
    }

    /// Whether this keyframe continues the stream this decoder was made for.
    pub fn fits(&self, keyframe: &[u8], hevc: bool) -> bool {
        hevc == self.hevc && annexb::parameter_sets(keyframe, hevc).is_some_and(|s| s.iter().copied().eq(self.params.iter().map(Vec::as_slice)))
    }

    /// Whether the GPU does it. `None`: it doesn't say.
    fn in_hardware(&self) -> Option<bool> {
        let mut value: *const CFBoolean = ptr::null();
        let status = unsafe {
            VTSessionCopyProperty(&self.session, kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder, None, (&raw mut value).cast())
        };
        let value = NonNull::new(value.cast_mut()).filter(|_| status == 0)?;
        Some(unsafe { CFRetained::from_raw(value) }.as_bool())
    }

    /// Decodes one Annex B frame; the picture goes to the output (before this returns).
    pub fn decode(&self, frame: &[u8], id: u32) -> Result<()> {
        let sample = annexb::to_length_prefixed(frame, self.hevc);
        if sample.is_empty() {
            bail!("frame has no picture");
        }
        unsafe {
            let mut block: *mut CMBlockBuffer = ptr::null_mut();
            let status = CMBlockBuffer::create_with_memory_block(
                None,
                ptr::null_mut(),
                sample.len(),
                None,
                ptr::null(),
                0,
                sample.len(),
                kCMBlockBufferAssureMemoryNowFlag,
                NonNull::from(&mut block),
            );
            let Some(block) = NonNull::new(block).filter(|_| status == 0) else { bail!("CMBlockBufferCreate failed: {status}") };
            let block = CFRetained::from_raw(block);
            let status = CMBlockBuffer::replace_data_bytes(NonNull::new_unchecked(sample.as_ptr() as *mut c_void), &block, 0, sample.len());
            if status != 0 {
                bail!("CMBlockBufferReplaceDataBytes failed: {status}");
            }
            let mut buf: *mut CMSampleBuffer = ptr::null_mut();
            let size = sample.len();
            let status = CMSampleBuffer::create_ready(None, Some(&block), Some(&self.format), 1, 0, ptr::null(), 1, &size, NonNull::from(&mut buf));
            let Some(buf) = NonNull::new(buf).filter(|_| status == 0) else { bail!("CMSampleBufferCreateReady failed: {status}") };
            let buf = CFRetained::from_raw(buf);
            // Synchronous: the picture is out before this returns, so frames stay in order and
            // nothing waits in a queue.
            let status = self.session.decode_frame(&buf, VTDecodeFrameFlags(0), id as usize as *mut c_void, ptr::null_mut());
            if status != 0 {
                bail!("VTDecompressionSessionDecodeFrame failed: {status}");
            }
        }
        Ok(())
    }
}

impl Drop for Decoder {
    fn drop(&mut self) {
        unsafe { self.session.invalidate() };
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Mutex;
    use std::sync::atomic::AtomicBool;

    use objc2_core_media::CMTime;
    use objc2_core_video::*;

    use super::*;
    use crate::platform::encode::{EncodedFrame, Encoder};

    /// A picture the encoder takes: BGRA (4:4:4 sharp text) or 420v, with moving bars.
    pub(super) fn picture(w: usize, h: usize, bgra: bool, t: usize) -> CFRetained<CVImageBuffer> {
        let format = if bgra { kCVPixelFormatType_32BGRA } else { u32::from_be_bytes(*b"420v") };
        let mut raw: *mut CVPixelBuffer = ptr::null_mut();
        assert_eq!(unsafe { CVPixelBufferCreate(None, w, h, format, None, NonNull::from(&mut raw)) }, 0);
        let image = unsafe { CFRetained::from_raw(NonNull::new(raw).unwrap()) };
        unsafe { CVPixelBufferLockBaseAddress(&image, CVPixelBufferLockFlags(0)) };
        if bgra {
            let (base, stride) = (CVPixelBufferGetBaseAddress(&image) as *mut u8, CVPixelBufferGetBytesPerRow(&image));
            for y in 0..h {
                for x in 0..w {
                    let on = (x + t * 8) / 40 % 2 == 0;
                    let p = unsafe { base.add(y * stride + x * 4) };
                    let c = [if on { 255 } else { 20 }, (y * 255 / h) as u8, (x * 255 / w) as u8, 255];
                    unsafe { std::ptr::copy_nonoverlapping(c.as_ptr(), p, 4) };
                }
            }
        } else {
            let (yp, ys) = (CVPixelBufferGetBaseAddressOfPlane(&image, 0) as *mut u8, CVPixelBufferGetBytesPerRowOfPlane(&image, 0));
            let (uv, uvs) = (CVPixelBufferGetBaseAddressOfPlane(&image, 1) as *mut u8, CVPixelBufferGetBytesPerRowOfPlane(&image, 1));
            for y in 0..h {
                for x in 0..w {
                    unsafe { *yp.add(y * ys + x) = if (x + t * 8) / 40 % 2 == 0 { 220 } else { 30 } };
                }
            }
            for y in 0..h / 2 {
                for x in 0..w {
                    unsafe { *uv.add(y * uvs + x) = 128u8.wrapping_add((x / 50) as u8) };
                }
            }
        }
        unsafe { CVPixelBufferUnlockBaseAddress(&image, CVPixelBufferLockFlags(0)) };
        image
    }

    /// Real VideoToolbox both ways: the host's encoder, this decoder, in every codec the
    /// viewer offers (HEVC 4:4:4 where this Mac encodes it). Every frame comes out, as what
    /// GPUI draws (bi-planar 4:2:0 full range).
    /// `cargo test -p glass-host decodes_every_codec -- --ignored --nocapture`
    #[test]
    #[ignore = "real VideoToolbox: run by hand"]
    fn decodes_every_codec() {
        let mut modes = vec![("h264", false, false), ("hevc", true, false)];
        if crate::platform::encode::supports_full_colour() {
            modes.push(("hevc 4:4:4", true, true));
        }
        for (name, hevc, full) in modes {
            let (w, h, n) = (1280usize, 720usize, 30usize);
            let frames = Arc::new(Mutex::new(Vec::<EncodedFrame>::new()));
            let f = frames.clone();
            let enc = Encoder::new(w as i32, h as i32, 60, 8_000_000, hevc, full, false, Arc::new(AtomicBool::new(true)), Arc::new(move |e| f.lock().unwrap().push(e))).unwrap();
            for t in 0..n {
                let us = 1_000 + t as u64 * 16_666;
                enc.encode(&picture(w, h, enc.wants_bgra(), t), unsafe { CMTime::new(us as i64, 1_000_000) }, us, false);
            }
            enc.flush();
            let frames = std::mem::take(&mut *frames.lock().unwrap());
            assert!(frames.first().is_some_and(|f| f.keyframe), "{name}: starts on a keyframe");
            let out = Arc::new(Mutex::new(Vec::<(u32, usize, usize, u32, bool)>::new()));
            let o = out.clone();
            let dec = Decoder::new(
                &frames[0].data,
                hevc,
                Arc::new(move |p| {
                    let (pic, id) = p.expect("decoded");
                    o.lock().unwrap().push((id, CVPixelBufferGetWidth(&pic.0), CVPixelBufferGetHeight(&pic.0), CVPixelBufferGetPixelFormatType(&pic.0), pic.1.is_some()));
                }),
            )
            .unwrap();
            for (i, f) in frames.iter().enumerate() {
                dec.decode(&f.data, i as u32).unwrap();
            }
            let out = out.lock().unwrap();
            println!("{name}: {} encoded, {} decoded, {}x{}", frames.len(), out.len(), out[0].1, out[0].2);
            assert_eq!(out.len(), frames.len(), "{name}: every frame decoded");
            let twice = if full { 2 } else { 1 };
            assert!(out.iter().all(|o| (o.1, o.2, o.3, o.4) == (w * twice, h * twice, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, full)), "{name}: {out:?}");
        }
    }
}

#[cfg(test)]
mod colour {
    use std::sync::Mutex;
    use std::sync::atomic::AtomicBool;

    use objc2_core_media::CMTime;
    use objc2_core_video::*;

    use super::*;
    use crate::platform::encode::{EncodedFrame, Encoder};

    /// Red and blue lines a pixel wide, upright and across, through the host's encoder and this
    /// decoder: how far their colours are from what they were, at most and on average.
    fn off(full: bool) -> (u8, f64) {
        let (w, h) = (640usize, 360usize);
        let of = |x: usize, y: usize| if (if y < h / 2 { x } else { y }).is_multiple_of(2) { [230u8, 40, 40] } else { [40, 40, 230] };
        let mut raw: *mut CVPixelBuffer = ptr::null_mut();
        assert_eq!(unsafe { CVPixelBufferCreate(None, w, h, kCVPixelFormatType_32BGRA, None, NonNull::from(&mut raw)) }, 0);
        let image = unsafe { CFRetained::from_raw(NonNull::new(raw).unwrap()) };
        unsafe { CVPixelBufferLockBaseAddress(&image, CVPixelBufferLockFlags(0)) };
        let (base, stride) = (CVPixelBufferGetBaseAddress(&image) as *mut u8, CVPixelBufferGetBytesPerRow(&image));
        for y in 0..h {
            for x in 0..w {
                let [r, g, b] = of(x, y);
                unsafe { base.add(y * stride + x * 4).cast::<[u8; 4]>().write([b, g, r, 255]) };
            }
        }
        unsafe { CVPixelBufferUnlockBaseAddress(&image, CVPixelBufferLockFlags(0)) };
        let frames = Arc::new(Mutex::new(Vec::<EncodedFrame>::new()));
        let f = frames.clone();
        let enc = Encoder::new(w as i32, h as i32, 60, 40_000_000, true, full, false, Arc::new(AtomicBool::new(true)), Arc::new(move |e| f.lock().unwrap().push(e))).unwrap();
        // The first is a keyframe, the rest refine it.
        for t in 0..6u64 {
            enc.encode(&image, unsafe { CMTime::new(1_000 + t as i64 * 16_666, 1_000_000) }, 1_000 + t * 16_666, t > 0);
        }
        enc.flush();
        let frames = std::mem::take(&mut *frames.lock().unwrap());
        assert_eq!(annexb::full_colour(&frames[0].data), full);
        let last = Arc::new(Mutex::new(None::<Picture>));
        let l = last.clone();
        let dec = Decoder::new(&frames[0].data, true, Arc::new(move |p| *l.lock().unwrap() = p.map(|p| p.0))).unwrap();
        for f in &frames {
            dec.decode(&f.data, 0).unwrap();
        }
        let png = last.lock().unwrap().take().unwrap().png().unwrap();
        let mut reader = png::Decoder::new(std::io::Cursor::new(png)).read_info().unwrap();
        let mut rgb = vec![0; reader.output_buffer_size()];
        reader.next_frame(&mut rgb).unwrap();
        let by = rgb.chunks_exact(3).enumerate().flat_map(|(i, px)| of(i % w, i / w).into_iter().zip(px).map(|(a, b)| a.abs_diff(*b)).collect::<Vec<_>>()).collect::<Vec<u8>>();
        (*by.iter().max().unwrap(), by.iter().map(|b| *b as f64).sum::<f64>() / by.len() as f64)
    }

    /// `cargo test -p glass-host sharp_text_keeps_the_colour -- --ignored --nocapture`
    #[test]
    #[ignore = "real VideoToolbox: run by hand"]
    fn sharp_text_keeps_the_colour_of_every_pixel() {
        let (half, full) = (off(false), off(true));
        println!("off by at most and on average: 4:2:0 {half:?}, 4:4:4 {full:?}");
        assert!(full.1 < 3. && half.1 > 30.);
    }
}

#[cfg(test)]
mod vectors {
    use std::sync::Mutex;
    use std::sync::atomic::AtomicBool;

    use objc2_core_media::CMTime;

    use super::*;
    use crate::platform::encode::{EncodedFrame, Encoder};

    /// Writes the HEVC keyframes the Windows viewer decodes to find out what it can take
    /// (`src/viewer/testdata`): Main, and Main 4:4:4 (sharp text).
    /// `cargo test -p glass-host write_hevc_vectors -- --ignored`
    #[test]
    #[ignore = "regenerates checked-in files"]
    fn write_hevc_vectors() {
        let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("src/viewer/testdata");
        std::fs::create_dir_all(&dir).unwrap();
        for (name, full) in [("hevc-main.bin", false), ("hevc-444.bin", true)] {
            let out = Arc::new(Mutex::new(None::<Vec<u8>>));
            let o = out.clone();
            let enc = Encoder::new(128, 72, 30, 500_000, true, full, false, Arc::new(AtomicBool::new(true)), Arc::new(move |e: EncodedFrame| {
                o.lock().unwrap().get_or_insert(e.data);
            }))
            .unwrap();
            let image = super::tests::picture(128, 72, enc.wants_bgra(), 0);
            enc.encode(&image, unsafe { CMTime::new(1, 1_000_000) }, 1, false);
            enc.flush();
            let key = out.lock().unwrap().take().unwrap();
            assert!(annexb::parameter_sets(&key, true).is_some());
            std::fs::write(dir.join(name), &key).unwrap();
            println!("{name}: {} bytes", key.len());
        }
    }
}
