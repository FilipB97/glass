//! Hardware H.264 or HEVC encoding with VideoToolbox in low-latency rate-control mode.
//!
//! Output is Annex B (start-code delimited) with the parameter sets (SPS/PPS, plus VPS
//! for HEVC) prepended to every keyframe, which WebCodecs decodes without an
//! out-of-band `description`.

use std::ptr::{self, NonNull};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};

use anyhow::{Result, bail};
use block2::RcBlock;
use objc2_core_foundation::{
    CFArray, CFBoolean, CFDictionary, CFNumber, CFRetained, CFString, CFType,
};
use objc2_core_media::{
    CMFormatDescription, CMSampleBuffer, CMTime,
    CMVideoFormatDescriptionGetH264ParameterSetAtIndex,
    CMVideoFormatDescriptionGetHEVCParameterSetAtIndex, kCMTimeInvalid, kCMVideoCodecType_H264,
    kCMVideoCodecType_HEVC,
};
use objc2_core_video::{
    CVAttachmentMode, CVImageBuffer, CVPixelBuffer, CVPixelBufferCreate, CVPixelBufferGetPixelFormatType, CVPixelBufferPool,
    kCVImageBufferColorPrimariesKey,
    kCVImageBufferColorPrimaries_ITU_R_709_2, kCVImageBufferColorPrimaries_P3_D65,
    kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB,
    kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVPixelBufferHeightKey, kCVPixelBufferIOSurfacePropertiesKey,
    kCVPixelBufferPixelFormatTypeKey, kCVPixelBufferWidthKey, kCVPixelFormatType_32BGRA, kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange,
};
use objc2_video_toolbox::{
    VTCompressionSession, VTEncodeInfoFlags, VTPixelTransferSession, VTSessionSetProperty,
    kVTPixelTransferPropertyKey_DestinationYCbCrMatrix, kVTPixelTransferPropertyKey_RealTime,
    kVTCompressionPropertyKey_AllowFrameReordering, kVTCompressionPropertyKey_AverageBitRate,
    kVTCompressionPropertyKey_ColorPrimaries, kVTCompressionPropertyKey_TransferFunction,
    kVTCompressionPropertyKey_YCbCrMatrix,
    kVTCompressionPropertyKey_DataRateLimits, kVTCompressionPropertyKey_ExpectedFrameRate,
    kVTCompressionPropertyKey_MaxAllowedFrameQP, kVTCompressionPropertyKey_MaxKeyFrameInterval,
    kVTCompressionPropertyKey_MinAllowedFrameQP, kVTCompressionPropertyKey_ProfileLevel,
    kVTCompressionPropertyKey_RealTime,
    kVTEncodeFrameOptionKey_ForceKeyFrame, kVTProfileLevel_H264_High_AutoLevel,
    kVTProfileLevel_HEVC_Main_AutoLevel,
    kVTVideoEncoderSpecification_EnableLowLatencyRateControl,
    kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder,
};

const START_CODE: [u8; 4] = [0, 0, 0, 1];
const MAX_GOP_FRAMES: i32 = 900;
/// Past this many frames since the last keyframe, the next still moment (see
/// [`Encoder::early_keyframe`]) takes the keyframe the limit would force soon anyway. At
/// 120 fps the limit comes every 7.5 s, and a keyframe in the middle of motion is a stall
/// of its size on a slow link (177 KB on 10 Mbps: 140 ms); on a still screen nobody sees it.
const EARLY_KEY_FRAMES: u32 = MAX_GOP_FRAMES as u32 / 2;

/// Frames the encoder skipped to stay within its rate limits, logged every few seconds.
fn note_skipped_frame() {
    use std::sync::Mutex;
    static SKIPPED: Mutex<(u32, Option<std::time::Instant>)> = Mutex::new((0, None));
    let mut s = SKIPPED.lock().unwrap();
    s.0 += 1;
    let since = *s.1.get_or_insert_with(std::time::Instant::now);
    if since.elapsed() >= std::time::Duration::from_secs(5) {
        tracing::info!(
            "encoder skipped {} frames in {:.0}s to stay within the bitrate",
            s.0,
            since.elapsed().as_secs_f64()
        );
        *s = (0, Some(std::time::Instant::now()));
    }
}

/// The average target, plus a loose ceiling of twice that over any second. With low-latency
/// rate control VideoToolbox was measured to ignore this limit, at any setting (see
/// `vt_at_low_bitrates`); what steers it is the average and the QP it's allowed (`Steer`).
fn set_rate(session: &VTCompressionSession, bps: u32) {
    let bytes_per_sec = bps as f64 / 8.0;
    let limits = [
        CFNumber::new_f64(bytes_per_sec * 2.0),
        CFNumber::new_f64(1.0),
    ];
    let limits = CFArray::from_retained_objects(&limits);
    let average = CFNumber::new_i32(bps as i32);
    for (key, value, what) in unsafe {
        [
            (
                kVTCompressionPropertyKey_AverageBitRate,
                &*average as &CFType,
                "bitrate",
            ),
            (
                kVTCompressionPropertyKey_DataRateLimits,
                &*limits as &CFType,
                "data rate limits",
            ),
        ]
    } {
        let status = unsafe { VTSessionSetProperty(session, key, Some(value)) };
        if status != 0 {
            tracing::warn!("set {what} ({bps} bps): {status}");
        }
    }
}

pub use crate::media::EncodedFrame;

/// How coarse each picture may be (QP: 6 more halves it). Every moving one is as fine as fits
/// its share of the link, and the next is coarser at once when one didn't. Left to itself the
/// encoder keeps to a number of bits a second: it skips pictures that can't be coarser, and
/// makes those that are left bigger the fewer there are. Those take long to arrive, so the
/// link looks slow, which gets it even fewer.
#[derive(Debug, Default)]
struct Steer {
    /// How coarse one should be at most (`rate::policy`); 0: whatever the encoder makes of it.
    cap: u32,
    /// How coarse the next one is.
    at: u32,
    /// Bytes a moving one should fit in.
    fits: f64,
}

/// How far below and above the policy's cap a picture may go.
const FINER: u32 = 8;
const COARSER: u32 = 16;
/// How much coarser than the cap a keyframe is at least: whoever waits for one gets it sooner.
const KEY_COARSER: u32 = 4;
/// What a still picture is refined by, each time.
const STEP: u32 = 6;
/// From this rate on a picture gets 1/120 s of it at most, however few there are: the rest
/// would only be delay.
const EASY_BPS: u32 = 30_000_000;

impl Steer {
    /// A new policy: `bps` for `fps` pictures a second, `cap` as coarse as they should get.
    /// The bitrate to ask the encoder for.
    fn policy(&mut self, bps: u32, fps: u32, cap: u32) -> u32 {
        let fps = fps.max(1);
        let bps = match bps {
            EASY_BPS.. if cap > 0 && fps < 120 => EASY_BPS.max((bps as u64 * fps as u64 / 120) as u32),
            _ => bps,
        };
        self.fits = (bps / 8 / fps).max(1) as f64;
        self.cap = cap;
        self.at = if self.at == 0 { cap } else { self.within(self.at as i32) };
        bps
    }

    fn within(&self, qp: i32) -> u32 {
        qp.clamp(self.cap.saturating_sub(FINER) as i32, (self.cap + COARSER).min(51) as i32) as u32
    }

    /// The finest and the coarsest the next picture may be.
    fn next(&mut self, keyframe: bool, refresh: bool) -> (u32, u32) {
        if self.cap == 0 {
            return (0, 51);
        }
        // Capped, a keyframe gets bigger, not sharper (661 → 981 KB). What comes after sharpens it.
        if keyframe {
            return ((self.cap + KEY_COARSER).min(51), 51);
        }
        if refresh {
            self.at = self.within(self.at as i32 - STEP as i32);
            // The last step: as fine as the encoder likes.
            if self.at == self.cap.saturating_sub(FINER) {
                return (0, self.at);
            }
        }
        (self.at, self.at)
    }

    /// A picture (not a keyframe) came out in `bytes`; 0: it was skipped.
    fn learn(&mut self, bytes: usize, refresh: bool) {
        if self.cap == 0 || (refresh && bytes > 0) {
            return;
        }
        let share = bytes as f64 / self.fits;
        let by = match bytes {
            0 => 4,
            _ if share > 1.1 => (6.0 * share.log2()).ceil() as i32,
            _ if share < 0.35 => -2,
            _ if share < 0.7 => -1,
            _ => 0,
        };
        self.at = self.within(self.at as i32 + by);
    }
}

/// The frame rate to tell the encoder of. Under a cap `Steer` sees to the pictures' sizes, and
/// it's told of few: it refuses a keyframe far bigger than one picture's share, and every one
/// after it. A page of text at 120 fps and 20 Mbps never got a picture from 2880×1800 up, nor
/// at 60 fps from 4096×2304 up (`vt_at_low_bitrates`).
fn told_fps(fps: u32, cap: u32, (w, h): (i32, i32)) -> u32 {
    match cap {
        0 => fps,
        _ => fps.min(if w as i64 * h as i64 > 6_000_000 { 5 } else { 15 }),
    }
}

/// Says of a captured 4:2:0 picture what the encoder was told to write. ScreenCaptureKit
/// says BT.709 of all of them; where that differs (sRGB's curve, P3), VideoToolbox converts
/// each picture first, which takes longer than encoding it (`vt_time_by_picture`).
pub fn label(image: &CVImageBuffer, p3: bool) {
    let primaries = unsafe { if p3 { kCVImageBufferColorPrimaries_P3_D65 } else { kCVImageBufferColorPrimaries_ITU_R_709_2 } };
    let labels = unsafe {
        [
            (kCVImageBufferColorPrimariesKey, primaries),
            (kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB),
            (kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2),
        ]
    };
    for (key, value) in labels {
        unsafe { image.set_attachment(key, value, CVAttachmentMode::ShouldPropagate) };
    }
}

/// VideoToolbox's name for HEVC with colour as large as the picture. Its headers don't have it;
/// encoders that can say so (`kVTCompressionPropertyKey_ProfileLevel`'s supported values).
const HEVC_MAIN_444: &str = "HEVC_Main444_AutoLevel";
/// What it takes for that. Given anything else (BGRA, 4:2:2), it writes 4:2:0 in low-latency
/// mode and says nothing, whatever the profile.
const PIXEL_FORMAT_444V: u32 = kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange;

/// Captured BGRA to what `HEVC_MAIN_444` takes, on the GPU: 1.4 ms at 2560×1440, 5 at
/// 5120×2880 (M3 Max).
struct ToFull {
    session: CFRetained<VTPixelTransferSession>,
    pool: CFRetained<CVPixelBufferPool>,
}

impl ToFull {
    fn new(width: i32, height: i32) -> Result<Self> {
        let mut raw: *mut VTPixelTransferSession = ptr::null_mut();
        let status = unsafe { VTPixelTransferSession::create(None, NonNull::from(&mut raw)) };
        let Some(raw) = NonNull::new(raw).filter(|_| status == 0) else { bail!("VTPixelTransferSessionCreate failed: {status}") };
        let session = unsafe { CFRetained::from_raw(raw) };
        unsafe {
            VTSessionSetProperty(&session, kVTPixelTransferPropertyKey_RealTime, Some(CFBoolean::new(true)));
            VTSessionSetProperty(&session, kVTPixelTransferPropertyKey_DestinationYCbCrMatrix, Some(kCVImageBufferYCbCrMatrix_ITU_R_709_2));
        }
        let [format, w, h] = [PIXEL_FORMAT_444V as i32, width, height].map(CFNumber::new_i32);
        let none = CFDictionary::<CFString, CFType>::empty();
        let attrs = unsafe {
            CFDictionary::<CFString, CFType>::from_slices(
                &[kCVPixelBufferPixelFormatTypeKey, kCVPixelBufferWidthKey, kCVPixelBufferHeightKey, kCVPixelBufferIOSurfacePropertiesKey],
                &[format.as_ref(), w.as_ref(), h.as_ref(), none.as_ref()],
            )
        };
        let mut raw: *mut CVPixelBufferPool = ptr::null_mut();
        let status = unsafe { CVPixelBufferPool::create(None, None, Some(attrs.as_opaque()), NonNull::from(&mut raw)) };
        let Some(raw) = NonNull::new(raw).filter(|_| status == 0) else { bail!("CVPixelBufferPoolCreate failed: {status}") };
        Ok(Self { session, pool: unsafe { CFRetained::from_raw(raw) } })
    }

    fn convert(&self, image: &CVImageBuffer) -> Result<CFRetained<CVImageBuffer>> {
        let mut raw: *mut CVPixelBuffer = ptr::null_mut();
        let status = unsafe { CVPixelBufferPool::create_pixel_buffer(None, &self.pool, NonNull::from(&mut raw)) };
        let Some(raw) = NonNull::new(raw).filter(|_| status == 0) else { bail!("no buffer: {status}") };
        let full = unsafe { CFRetained::from_raw(raw) };
        let status = unsafe { self.session.transfer_image(image, &full) };
        if status != 0 {
            bail!("VTPixelTransferSessionTransferImage failed: {status}");
        }
        Ok(full)
    }
}

pub struct Encoder {
    session: CFRetained<VTCompressionSession>,
    hevc: bool,
    /// HEVC 4:4:4 (sharp text): fed BGRA, so no colour is left out before encoding.
    full: Option<ToFull>,
    force_keyframe: Arc<AtomicBool>,
    on_frame: Arc<dyn Fn(EncodedFrame) + Send + Sync>,
    size: (i32, i32),
    /// Captured in Display P3.
    p3: bool,
    steer: Arc<std::sync::Mutex<Steer>>,
    /// The finest and coarsest the session was last set to.
    between: std::sync::Mutex<(u32, u32)>,
    /// The bitrate and frame rate to set it to before the next picture. VideoToolbox's
    /// low-latency rate control locks up for good when it's called while it hands over a
    /// picture (seen on macOS 26.5 with two in the encoder), so it's only called between them.
    ask: std::sync::Mutex<Option<(u32, u32)>>,
    /// Bytes produced, for sharing the bitrate between displays by activity.
    bytes: Arc<AtomicU64>,
    /// Size of the latest output frame (an idle refresh stops once these get tiny).
    last_size: Arc<AtomicU64>,
    /// The bitrate its policy was last applied for.
    bps: AtomicU32,
    /// Frames out since the last keyframe (VideoToolbox makes one at MAX_GOP_FRAMES itself).
    since_key: Arc<AtomicU32>,
}

// VTCompressionSession is thread-safe; frames are submitted from the capture queue only.
unsafe impl Send for Encoder {}
unsafe impl Sync for Encoder {}

impl Encoder {
    pub fn new(
        width: i32,
        height: i32,
        fps: i32,
        bitrate: i32,
        hevc: bool,
        // Sharp text: colour as large as the picture (4:4:4), which 4:2:0 quarters. Takes
        // about 15% longer to encode (`vt_time_by_picture`). Only with HEVC.
        full: bool,
        // The picture is Display P3 (a wide-colour display), not sRGB.
        p3: bool,
        force_keyframe: Arc<AtomicBool>,
        on_frame: Arc<dyn Fn(EncodedFrame) + Send + Sync>,
    ) -> Result<Self> {
        let full = (full && hevc).then(|| ToFull::new(width, height)).transpose()?;
        let yes = CFBoolean::new(true);
        let spec_keys = unsafe {
            [
                kVTVideoEncoderSpecification_EnableLowLatencyRateControl,
                kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder,
            ]
        };
        let spec = CFDictionary::<CFString, CFType>::from_slices(&spec_keys, &[yes, yes]);

        let mut raw: *mut VTCompressionSession = ptr::null_mut();
        let status = unsafe {
            VTCompressionSession::create(
                None,
                width,
                height,
                if hevc {
                    kCMVideoCodecType_HEVC
                } else {
                    kCMVideoCodecType_H264
                },
                Some(spec.as_opaque()),
                None,
                None,
                None,
                ptr::null_mut(),
                NonNull::from(&mut raw),
            )
        };
        if status != 0 || raw.is_null() {
            bail!("VTCompressionSessionCreate failed: {status}");
        }
        let session = unsafe { CFRetained::from_raw(NonNull::new_unchecked(raw)) };

        let set = |key: &CFString, value: &CFType| {
            let status = unsafe { VTSessionSetProperty(&session, key, Some(value)) };
            if status != 0 {
                tracing::warn!("VTSessionSetProperty({key}) failed: {status}");
            }
            status
        };
        unsafe {
            set(kVTCompressionPropertyKey_RealTime, yes);
            set(
                kVTCompressionPropertyKey_AllowFrameReordering,
                CFBoolean::new(false),
            );
            let main_444 = CFString::from_static_str(HEVC_MAIN_444);
            let profile_status = set(
                kVTCompressionPropertyKey_ProfileLevel,
                if full.is_some() {
                    &main_444
                } else if hevc {
                    kVTProfileLevel_HEVC_Main_AutoLevel
                } else {
                    kVTProfileLevel_H264_High_AutoLevel
                },
            );
            if full.is_some() && profile_status != 0 {
                session.invalidate();
                bail!("this encoder has no HEVC 4:4:4 profile ({profile_status})");
            }

            set(
                kVTCompressionPropertyKey_ExpectedFrameRate,
                &CFNumber::new_i32(fps),
            );
            // Colour, written into the stream (VUI) so the browser shows it as captured:
            // Display P3 on a wide-colour display (not clipped to sRGB), else sRGB.
            set(
                kVTCompressionPropertyKey_ColorPrimaries,
                if p3 {
                    kCVImageBufferColorPrimaries_P3_D65
                } else {
                    kCVImageBufferColorPrimaries_ITU_R_709_2
                },
            );
            set(kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_sRGB);
            set(kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2);
            // Keyframes on demand (new client or reported loss), plus one before H.264's
            // frame_num wraps at 1024: Safari's hardware decoder fails on the wrap.
            set(
                kVTCompressionPropertyKey_MaxKeyFrameInterval,
                &CFNumber::new_i32(MAX_GOP_FRAMES),
            );
            set_rate(&session, bitrate as u32);
            session.prepare_to_encode_frames();
        }

        Ok(Self {
            session,
            hevc,
            full,
            force_keyframe,
            on_frame,
            size: (width, height),
            p3,
            steer: Default::default(),
            between: Default::default(),
            ask: Default::default(),
            bytes: Arc::new(AtomicU64::new(0)),
            last_size: Arc::new(AtomicU64::new(0)),
            bps: AtomicU32::new(bitrate as u32),
            since_key: Arc::new(AtomicU32::new(0)),
        })
    }

    /// Applies the sharpness policy for `bps` (see `rate::sharp_policy`): the bitrate, the
    /// expected frame rate and how coarse frames may get (`Steer`). Returns the frame-rate
    /// ceiling for capture (at most `max_fps`: what the display and viewers can show).
    pub fn apply_policy(&self, bps: u32, max_fps: u32) -> u32 {
        let (fps, qp) = crate::rate::sharp_policy(bps, max_fps);
        self.aim(bps, fps, qp);
        fps
    }

    fn aim(&self, bps: u32, fps: u32, qp: u32) {
        self.bps.store(bps, Ordering::Relaxed);
        let ask = self.steer.lock().unwrap().policy(bps, fps, qp);
        *self.ask.lock().unwrap() = Some((ask, told_fps(fps, qp, self.size)));
    }

    /// Sets how fine and how coarse the next picture may be, never the wrong way round.
    fn allow(&self, (finest, coarsest): (u32, u32)) {
        let mut now = self.between.lock().unwrap();
        let min = |v| self.set(unsafe { kVTCompressionPropertyKey_MinAllowedFrameQP }, v, "finest QP");
        let max = |v| self.set(unsafe { kVTCompressionPropertyKey_MaxAllowedFrameQP }, v, "coarsest QP");
        let up = coarsest > now.1;
        if up {
            max(coarsest);
        }
        if finest != now.0 {
            min(finest);
        }
        if !up && coarsest != now.1 {
            max(coarsest);
        }
        *now = (finest, coarsest);
    }

    /// Waits for every submitted frame to come out.
    pub fn flush(&self) {
        unsafe { self.session.complete_frames(kCMTimeInvalid) };
    }

    /// Capture should deliver BGRA (full colour) rather than 4:2:0, for HEVC 4:4:4.
    pub fn wants_bgra(&self) -> bool {
        self.full.is_some()
    }

    fn set(&self, key: &CFString, value: u32, what: &str) {
        let n = CFNumber::new_i32(value as i32);
        let status = unsafe { VTSessionSetProperty(&self.session, key, Some(&n)) };
        if status != 0 {
            tracing::warn!("set {what} ({value}): {status}");
        }
    }

    /// Bytes produced since the last call.
    pub fn take_bytes(&self) -> u64 {
        self.bytes.swap(0, Ordering::Relaxed)
    }

    pub fn bitrate(&self) -> u32 {
        self.bps.load(Ordering::Relaxed)
    }

    pub fn last_frame_size(&self) -> u64 {
        self.last_size.load(Ordering::Relaxed)
    }

    pub fn keyframe_pending(&self) -> bool {
        self.force_keyframe.load(Ordering::Relaxed)
    }

    /// The screen has gone still: if a keyframe will be due soon anyway, asks for it now
    /// (the next frame encoded is one) and says so.
    pub fn early_keyframe(&self) -> bool {
        let due = self.since_key.load(Ordering::Relaxed) >= EARLY_KEY_FRAMES;
        if due {
            self.force_keyframe.store(true, Ordering::Relaxed);
        }
        due
    }

    /// `refresh`: the picture is unchanged since the last encode (see FLAG_REFRESH).
    pub fn encode(&self, image: &CVImageBuffer, pts: CMTime, capture_us: u64, refresh: bool) {
        self.encode_then(image, pts, capture_us, refresh, Arc::new(|| {}));
    }

    /// `encode`; `done` is called (on any thread) once it's out, or won't be: the next picture
    /// waits for that.
    pub fn encode_then(&self, image: &CVImageBuffer, pts: CMTime, capture_us: u64, refresh: bool, done: Arc<dyn Fn() + Send + Sync>) {
        let keyframe = self.force_keyframe.swap(false, Ordering::Relaxed);
        if let Some((bps, fps)) = self.ask.lock().unwrap().take() {
            set_rate(&self.session, bps);
            self.set(unsafe { kVTCompressionPropertyKey_ExpectedFrameRate }, fps, "frame rate");
        }
        let between = self.steer.lock().unwrap().next(keyframe, refresh);
        self.allow(between);
        let full = self.full.as_ref().map(|to| {
            // (Labelled alike before and after: only the matrix is left to do.)
            label(image, self.p3);
            to.convert(image)
        });
        let image = match &full {
            Some(Ok(full)) => full,
            Some(Err(e)) => {
                tracing::warn!("encode: to 4:4:4: {e:#}");
                if keyframe {
                    self.force_keyframe.store(true, Ordering::Relaxed);
                }
                return done();
            }
            None => image,
        };
        if CVPixelBufferGetPixelFormatType(image) != kCVPixelFormatType_32BGRA {
            label(image, self.p3);
        }
        let props = keyframe.then(|| {
            let keys = unsafe { [kVTEncodeFrameOptionKey_ForceKeyFrame] };
            CFDictionary::<CFString, CFType>::from_slices(&keys, &[CFBoolean::new(true)])
        });
        let on_frame = self.on_frame.clone();
        let hevc = self.hevc;
        let (bytes, last_size) = (self.bytes.clone(), self.last_size.clone());
        let force_keyframe = self.force_keyframe.clone();
        let since_key = self.since_key.clone();
        let steer = self.steer.clone();
        let out = done.clone();
        let handler = RcBlock::new(
            move |status: i32, _flags: VTEncodeInfoFlags, sample: *mut CMSampleBuffer| {
                out();
                if status != 0 {
                    tracing::warn!("encode failed: {status}");
                    // A keyframe someone is waiting for is asked for again.
                    if keyframe {
                        force_keyframe.store(true, Ordering::Relaxed);
                    }
                    return;
                }
                if sample.is_null() {
                    // Dropped by rate control to stay within the limits: count, don't shout.
                    // A keyframe someone is waiting for (never seen dropped; see
                    // `vt_at_low_bitrates`) would be asked for again.
                    note_skipped_frame();
                    if !keyframe {
                        steer.lock().unwrap().learn(0, refresh);
                    }
                    // A keyframe someone is waiting for is asked for again.
                    if keyframe {
                        tracing::info!("encoder dropped a keyframe; asking again");
                        force_keyframe.store(true, Ordering::Relaxed);
                    }
                    return;
                }
                if let Some(frame) = unsafe { annex_b(&*sample, hevc) } {
                    if frame.keyframe {
                        since_key.store(0, Ordering::Relaxed);
                    } else {
                        since_key.fetch_add(1, Ordering::Relaxed);
                        steer.lock().unwrap().learn(frame.data.len(), refresh);
                    }
                    bytes.fetch_add(frame.data.len() as u64, Ordering::Relaxed);
                    last_size.store(frame.data.len() as u64, Ordering::Relaxed);
                    on_frame(EncodedFrame {
                        capture_us,
                        refresh,
                        ..frame
                    });
                }
            },
        );
        let status = unsafe {
            self.session.encode_frame_with_output_handler(
                image,
                pts,
                CMTime::new(0, 0),
                props.as_deref().map(|d| d.as_opaque()),
                ptr::null_mut(),
                RcBlock::as_ptr(&handler),
            )
        };
        if status != 0 {
            tracing::warn!("VTCompressionSessionEncodeFrame failed: {status}");
            if keyframe {
                self.force_keyframe.store(true, Ordering::Relaxed);
            }
            done();
        }
    }
}

impl Drop for Encoder {
    fn drop(&mut self) {
        // Flush and stop so no late frames from this session follow the next encoder's
        // keyframe (the client would decode them against the wrong reference).
        unsafe {
            self.session.complete_frames(kCMTimeInvalid);
            self.session.invalidate();
        }
    }
}

/// True when HEVC 4:4:4 hardware encoding works here: probed once, by encoding a picture and
/// reading what came out, as an encoder that can't may write 4:2:0 instead.
pub fn supports_full_colour() -> bool {
    static SUPPORTED: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *SUPPORTED.get_or_init(|| {
        let ok = supports_hevc() && full_colour_keyframe().is_some_and(|key| crate::viewer::annexb::full_colour(&key));
        tracing::info!(
            "HEVC 4:4:4 hardware encoding: {}",
            if ok { "available" } else { "unavailable" }
        );
        ok
    })
}

/// A small picture as this Mac encodes it for sharp text.
pub fn full_colour_keyframe() -> Option<Vec<u8>> {
    let (w, h) = (640, 360);
    let out = Arc::new(std::sync::Mutex::new(None));
    let o = out.clone();
    let force = Arc::new(AtomicBool::new(true));
    let encoder = Encoder::new(w, h, 30, 1_000_000, true, true, false, force, Arc::new(move |f: EncodedFrame| {
        o.lock().unwrap().get_or_insert(f.data);
    }))
    .inspect_err(|e| tracing::debug!("HEVC 4:4:4: {e:#}"))
    .ok()?;
    let mut raw: *mut CVPixelBuffer = ptr::null_mut();
    unsafe { CVPixelBufferCreate(None, w as usize, h as usize, kCVPixelFormatType_32BGRA, None, NonNull::from(&mut raw)) };
    let image = unsafe { CFRetained::from_raw(NonNull::new(raw)?) };
    encoder.encode(&image, unsafe { CMTime::new(1, 1_000_000) }, 1, false);
    encoder.flush();
    out.lock().unwrap().take()
}

/// True when HEVC hardware encoding works here (probed once, with a tiny session).
pub fn supports_hevc() -> bool {
    static SUPPORTED: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *SUPPORTED.get_or_init(|| {
        let ok = Encoder::new(
            640,
            360,
            30,
            1_000_000,
            true,
            false,
            false,
            Arc::new(AtomicBool::new(false)),
            Arc::new(|_| {}),
        )
        .is_ok();
        tracing::info!(
            "HEVC hardware encoding: {}",
            if ok { "available" } else { "unavailable" }
        );
        ok
    })
}

/// Whether a NAL unit (header first) starts a keyframe: an IDR slice in H.264, any
/// random-access (IRAP, types 16–23) picture in HEVC.
fn is_keyframe_nal(nal: &[u8], hevc: bool) -> bool {
    match nal.first() {
        Some(h) if hevc => (16..=23).contains(&((h >> 1) & 0x3f)),
        Some(h) => h & 0x1f == 5,
        None => false,
    }
}

/// Converts VideoToolbox's AVCC/HVCC (4-byte length-prefixed) output to Annex B.
unsafe fn annex_b(sample: &CMSampleBuffer, hevc: bool) -> Option<EncodedFrame> {
    let block = unsafe { sample.data_buffer() }?;
    let len = unsafe { block.data_length() };
    let mut avcc = vec![0u8; len];
    let status =
        unsafe { block.copy_data_bytes(0, len, NonNull::new_unchecked(avcc.as_mut_ptr().cast())) };
    if status != 0 {
        return None;
    }

    let mut out = Vec::with_capacity(len + 64);
    let mut keyframe = false;
    let mut i = 0;
    while i + 4 <= avcc.len() {
        let n = u32::from_be_bytes(avcc[i..i + 4].try_into().unwrap()) as usize;
        let nal = avcc.get(i + 4..i + 4 + n)?;
        if is_keyframe_nal(nal, hevc) {
            keyframe = true;
        }
        out.extend_from_slice(&START_CODE);
        out.extend_from_slice(nal);
        i += 4 + n;
    }

    if keyframe {
        let format = unsafe { sample.format_description() }?;
        let mut params = Vec::new();
        // H.264: SPS, PPS. HEVC: VPS, SPS, PPS.
        for idx in 0..if hevc { 3 } else { 2 } {
            params.extend_from_slice(&START_CODE);
            params.extend_from_slice(unsafe { parameter_set(&format, idx, hevc) }?);
        }
        out.splice(0..0, params);
    }

    Some(EncodedFrame {
        stream: 0,
        data: out,
        keyframe,
        capture_us: 0,
        hevc,
        refresh: false,
    })
}

/// H.264: index 0 is the SPS, 1 the PPS. HEVC: 0 VPS, 1 SPS, 2 PPS.
unsafe fn parameter_set(format: &CMFormatDescription, idx: usize, hevc: bool) -> Option<&[u8]> {
    let mut ptr: *const u8 = ptr::null();
    let mut size = 0usize;
    let get = if hevc {
        CMVideoFormatDescriptionGetHEVCParameterSetAtIndex
    } else {
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex
    };
    let status = unsafe {
        get(
            format,
            idx,
            &mut ptr,
            &mut size,
            ptr::null_mut(),
            ptr::null_mut(),
        )
    };
    (status == 0 && !ptr.is_null()).then(|| unsafe { std::slice::from_raw_parts(ptr, size) })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn steered(bps: u32, fps: u32, cap: u32) -> Steer {
        let mut s = Steer::default();
        s.policy(bps, fps, cap);
        s
    }

    #[test]
    fn a_picture_too_big_for_its_share_makes_the_next_coarser_at_once() {
        // 12 Mbps at 60: 25 KB each.
        let mut s = steered(12_000_000, 60, 28);
        assert_eq!(s.next(false, false), (28, 28));
        s.learn(26_000, false);
        assert_eq!(s.next(false, false), (28, 28), "about its share");
        s.learn(50_000, false);
        assert_eq!(s.next(false, false), (34, 34), "twice its share: half the size");
        s.learn(0, false);
        assert_eq!(s.next(false, false), (38, 38), "skipped");
        s.learn(5_000_000, false);
        assert_eq!(s.next(false, false), (28 + COARSER, 28 + COARSER), "no coarser than this");
        // Small again: finer by and by, to no finer than this.
        s.learn(12_000, false);
        assert_eq!(s.next(false, false), (43, 43));
        s.learn(3_000, false);
        assert_eq!(s.next(false, false), (41, 41));
        for _ in 0..30 {
            s.learn(3_000, false);
        }
        assert_eq!(s.next(false, false), (28 - FINER, 28 - FINER));
    }

    #[test]
    fn a_still_picture_is_refined_in_steps() {
        let mut s = steered(12_000_000, 60, 28);
        for _ in 0..3 {
            s.learn(100_000, false);
        }
        assert_eq!(s.next(false, true), (38, 38));
        s.learn(200_000, true);
        assert_eq!(s.next(false, true), (32, 32), "big while it stands still says nothing");
        assert_eq!(s.next(false, true), (26, 26));
        assert_eq!(s.next(false, true), (0, 20), "the last as fine as the encoder likes");
        assert_eq!(s.next(false, true), (0, 20));
    }

    #[test]
    fn keyframes_are_coarser_and_change_nothing() {
        let mut s = steered(12_000_000, 60, 28);
        assert_eq!(s.next(true, false), (32, 51), "no finer than this: they'd only take longer");
        assert_eq!(s.next(true, true), (32, 51), "nor do they refine");
        assert_eq!(s.next(false, false), (28, 28));
        let mut free = steered(12_000_000, 60, 0);
        free.learn(9_000_000, false);
        assert_eq!(free.next(false, false), (0, 51), "no cap: the encoder's own business");
    }

    #[test]
    fn a_policy_change_keeps_what_was_learned_within_its_bounds() {
        let mut s = steered(12_000_000, 60, 28);
        s.learn(50_000, false);
        s.policy(6_000_000, 45, 30);
        assert_eq!(s.next(false, false), (34, 34));
        s.policy(50_000_000, 120, 16);
        assert_eq!(s.next(false, false), (32, 32));
    }

    #[test]
    fn on_a_fast_link_a_picture_gets_no_more_than_a_120th_of_a_second() {
        let mut s = Steer::default();
        assert_eq!(s.policy(80_000_000, 60, 28), 40_000_000);
        assert_eq!(s.fits, (40_000_000 / 8 / 60) as f64);
        assert_eq!(s.policy(80_000_000, 120, 28), 80_000_000);
        assert_eq!(s.policy(40_000_000, 30, 28), EASY_BPS, "but not under this");
        assert_eq!(s.policy(20_000_000, 30, 28), 20_000_000);
    }

    #[test]
    fn the_encoder_is_told_of_few_frames_under_a_cap() {
        assert_eq!(told_fps(60, 28, (2560, 1440)), 15);
        assert_eq!(told_fps(10, 42, (2560, 1440)), 10);
        assert_eq!(told_fps(60, 28, (4096, 2304)), 5);
        assert_eq!(told_fps(60, 0, (4096, 2304)), 60);
    }

    #[test]
    fn keyframe_nals() {
        // H.264: IDR (5) yes, non-IDR slice (1) no.
        assert!(super::is_keyframe_nal(&[0x65], false));
        assert!(!super::is_keyframe_nal(&[0x41], false));
        // HEVC: IDR_W_RADL (19) and CRA (21) yes, TRAIL_R (1) and SPS (33) no.
        assert!(super::is_keyframe_nal(&[19 << 1, 1], true));
        assert!(super::is_keyframe_nal(&[21 << 1, 1], true));
        assert!(!super::is_keyframe_nal(&[1 << 1, 1], true));
        assert!(!super::is_keyframe_nal(&[33 << 1, 1], true));
    }

    /// A 420v picture of text-like lines, scrolled by `scroll` rows. Made here, not
    /// captured, so this runs next to a live session without touching the screen.
    fn test_picture(w: usize, h: usize, scroll: usize) -> CFRetained<CVImageBuffer> {
        use objc2_core_video::*;
        let mut raw: *mut CVPixelBuffer = ptr::null_mut();
        // On an IOSurface, as captured ones are.
        let surface = CFDictionary::<CFString, CFType>::from_slices(&[unsafe { kCVPixelBufferIOSurfacePropertiesKey }], &[CFDictionary::<CFString, CFType>::empty().as_ref()]);
        let status = unsafe {
            CVPixelBufferCreate(None, w, h, u32::from_be_bytes(*b"420v"), Some(surface.as_opaque()), NonNull::from(&mut raw))
        };
        assert_eq!(status, 0, "CVPixelBufferCreate");
        let image = unsafe { CFRetained::from_raw(NonNull::new(raw).unwrap()) };
        unsafe { CVPixelBufferLockBaseAddress(&image, CVPixelBufferLockFlags(0)) };
        let (y, ys) = (CVPixelBufferGetBaseAddressOfPlane(&image, 0) as *mut u8, CVPixelBufferGetBytesPerRowOfPlane(&image, 0));
        let (uv, uvs) = (CVPixelBufferGetBaseAddressOfPlane(&image, 1) as *mut u8, CVPixelBufferGetBytesPerRowOfPlane(&image, 1));
        for row in 0..h {
            let s = row + scroll;
            let (line, in_line) = (s / 24, s % 24);
            let len = 40 + (line * 7919) % (w - 200);
            for x in 0..w {
                let ink = (5..18).contains(&in_line)
                    && x > 40
                    && x < len
                    && (x / 9 + line * 31) % 7 != 0
                    && x % 9 < 7
                    && (x * 13 + s * 7 + line) % 5 < 3;
                unsafe { *y.add(row * ys + x) = if ink { 40 } else { 230 } };
            }
        }
        for row in 0..h / 2 {
            for x in 0..w {
                let c = 128u8.wrapping_add((((row + scroll / 2) / 60 + x / 200) % 5) as u8 * 6);
                unsafe { *uv.add(row * uvs + x) = c };
            }
        }
        unsafe { CVPixelBufferUnlockBaseAddress(&image, CVPixelBufferLockFlags(0)) };
        image
    }

    /// A change right after a refinement of the still picture before it, at a low rate, where
    /// frames are far apart (macos/capture.rs, `Pace`). Hardware only, no screen capture:
    /// `cargo test -p glass-host vt_takes_a_change -- --ignored --nocapture`
    #[test]
    #[ignore = "real VideoToolbox: run by hand"]
    fn vt_takes_a_change_right_after_a_refinement() {
        use std::sync::Mutex;
        for (bps, fps) in [(4_000_000u32, 30u32), (2_400_000, 15)] {
            let out = Arc::new(Mutex::new(Vec::<(u64, bool, usize)>::new()));
            let o = out.clone();
            let enc = Encoder::new(
                2560, 1440, 60, bps as i32, false, false, false,
                Arc::new(AtomicBool::new(true)),
                Arc::new(move |f: EncodedFrame| o.lock().unwrap().push((f.capture_us, f.refresh, f.data.len()))),
            )
            .unwrap();
            set_rate(&enc.session, bps);
            enc.set(unsafe { kVTCompressionPropertyKey_ExpectedFrameRate }, fps, "frame rate");
            let start = std::time::Instant::now();
            let send = |picture: &CVImageBuffer, us: u64, refresh: bool| {
                let due = start + std::time::Duration::from_micros(us);
                std::thread::sleep(due.saturating_duration_since(std::time::Instant::now()));
                enc.encode(picture, unsafe { CMTime::new(us as i64, 1_000_000) }, us, refresh);
            };
            // Ten changes 300 ms apart; each is refined 100, 183 and 266 ms after it, and the
            // next change comes 1 µs after a last refinement.
            let mut changes = Vec::new();
            for i in 0..10u64 {
                let picture = test_picture(2560, 1440, i as usize);
                let us = 1_000 + i * 300_000;
                send(&picture, us, false);
                changes.push(us);
                for after in [100_000, 183_000, 299_999] {
                    send(&picture, us + after, true);
                }
            }
            unsafe { enc.session.complete_frames(kCMTimeInvalid) };
            let out = out.lock().unwrap();
            let got: Vec<_> = changes.iter().map(|us| out.iter().find(|f| f.0 == *us && !f.1).map(|f| f.2)).collect();
            println!("{bps} {fps}: {}/40 frames out; changes: {got:?}", out.len());
            assert!(got.iter().all(Option::is_some), "a change was dropped");
            assert!(out.windows(2).all(|w| w[0].0 < w[1].0), "out of order");
        }
    }

    /// How long a picture takes in the encoder, by what it's given: 4:2:0 labelled BT.709 (as
    /// ScreenCaptureKit labels all of it), 4:2:0 labelled as it is, BGRA, and BGRA for 4:4:4,
    /// its conversion included. Hardware only,
    /// no screen capture: `cargo test -p glass-host vt_time_by_picture -- --ignored --nocapture`
    ///
    /// Measured on an M3 Max, median ms, H.264 and HEVC: at 2560×1440 10.4 and 11.3 labelled
    /// BT.709, 8.6 and 9.6 as it is, 10.0 and 11.1 from BGRA; at 3840×2160 21.6 and 26.9, 18.1 and
    /// 20.0, 21.4 and 30.8. In a later run HEVC 4:4:4 took 11.1 where 4:2:0 took 9.5, and 23.0 where
    /// it took 19.9. (More with something else at the encoder: once 100 for 20.)
    #[test]
    #[ignore = "real VideoToolbox: run by hand"]
    fn vt_time_by_picture() {
        use objc2_core_video::*;
        use std::sync::Mutex;
        let now = std::time::Instant::now();
        let us = move || now.elapsed().as_micros() as u64;
        #[derive(Clone, Copy, Debug, PartialEq)]
        enum Given { Bt709, AsItIs, Bgra, BgraTo444 }
        for (w, h, fps) in [(2560usize, 1440usize, 120u64), (2560, 1440, 60), (3840, 2160, 60)] {
            for (hevc, given) in [(false, Given::Bt709), (false, Given::AsItIs), (false, Given::Bgra), (true, Given::Bt709), (true, Given::AsItIs), (true, Given::Bgra), (true, Given::BgraTo444)] {
                let pictures: Vec<_> = (0..8).map(|i| if matches!(given, Given::Bgra | Given::BgraTo444) { bgra_picture(w, h, i * 6) } else { test_picture(w, h, i * 6) }).collect();
                for p in &pictures {
                    if given == Given::Bt709 {
                        unsafe {
                            p.set_attachment(kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, CVAttachmentMode::ShouldPropagate);
                            p.set_attachment(kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, CVAttachmentMode::ShouldPropagate);
                            p.set_attachment(kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, CVAttachmentMode::ShouldPropagate);
                        }
                    } else {
                        label(p, true);
                    }
                }
                let took = Arc::new(Mutex::new(Vec::<u64>::new()));
                let t = took.clone();
                let enc = Encoder::new(
                    w as i32, h as i32, fps as i32, 40_000_000, hevc, given == Given::BgraTo444, true,
                    Arc::new(AtomicBool::new(true)),
                    Arc::new(move |f: EncodedFrame| t.lock().unwrap().push(us() - f.capture_us)),
                )
                .unwrap();
                enc.apply_policy(40_000_000, fps as u32);
                let busy = Arc::new(AtomicBool::new(false));
                for i in 0..fps as usize * 3 / 2 {
                    let at = us();
                    if !busy.swap(true, Ordering::SeqCst) {
                        let b = busy.clone();
                        let done = Arc::new(move || b.store(false, Ordering::SeqCst));
                        enc.encode_then(&pictures[i % 8], unsafe { CMTime::new(at as i64, 1_000_000) }, at, false, done);
                    }
                    std::thread::sleep(std::time::Duration::from_micros((1_000_000 / fps).saturating_sub(us() - at)));
                }
                enc.flush();
                let mut took = took.lock().unwrap()[20..].to_vec();
                took.sort();
                println!(
                    "{w}x{h} at {fps} {} {given:?}: median {:.1} ms, 95% {:.1} ms",
                    if hevc { "HEVC" } else { "H.264" },
                    took[took.len() / 2] as f64 / 1000.,
                    took[took.len() * 95 / 100] as f64 / 1000.
                );
            }
        }
    }

    /// The luma of `test_picture`, as BGRA, its words in colours.
    fn bgra_picture(w: usize, h: usize, scroll: usize) -> CFRetained<CVImageBuffer> {
        use objc2_core_video::*;
        let from = test_picture(w, h, scroll);
        let mut raw: *mut CVPixelBuffer = ptr::null_mut();
        let surface = CFDictionary::<CFString, CFType>::from_slices(&[unsafe { kCVPixelBufferIOSurfacePropertiesKey }], &[CFDictionary::<CFString, CFType>::empty().as_ref()]);
        let status = unsafe { CVPixelBufferCreate(None, w, h, kCVPixelFormatType_32BGRA, Some(surface.as_opaque()), NonNull::from(&mut raw)) };
        assert_eq!(status, 0, "CVPixelBufferCreate");
        let image = unsafe { CFRetained::from_raw(NonNull::new(raw).unwrap()) };
        unsafe {
            CVPixelBufferLockBaseAddress(&from, CVPixelBufferLockFlags::ReadOnly);
            CVPixelBufferLockBaseAddress(&image, CVPixelBufferLockFlags(0));
        }
        let (y, ys) = (CVPixelBufferGetBaseAddressOfPlane(&from, 0) as *const u8, CVPixelBufferGetBytesPerRowOfPlane(&from, 0));
        let (to, ts) = (CVPixelBufferGetBaseAddress(&image) as *mut u8, CVPixelBufferGetBytesPerRow(&image));
        for row in 0..h {
            for x in 0..w {
                let v = unsafe { *y.add(row * ys + x) } as u32;
                let word = (x / 63 + (row + scroll) / 24 * 3) % 5;
                let px = if v < 128 { [0x1f1f1f, 0xaf00db, 0x0451a5, 0xa31515, 0x098658][word] } else { v * 0x0001_0101 };
                unsafe { (to.add(row * ts + x * 4) as *mut u32).write_unaligned(0xff00_0000 | px) };
            }
        }
        unsafe {
            CVPixelBufferUnlockBaseAddress(&image, CVPixelBufferLockFlags(0));
            CVPixelBufferUnlockBaseAddress(&from, CVPixelBufferLockFlags::ReadOnly);
        }
        image
    }

    /// What real VideoToolbox does at a bitrate: 3 s of a scrolling page of text, starting on a
    /// keyframe. Hardware only, and no screen capture:
    /// `cargo test -p glass-host vt_at_low_bitrates -- --ignored --nocapture`
    ///
    /// Measured on a Mac with an M3 Max (H.264, low-latency rate control):
    /// - `DataRateLimits` changed nothing, byte for byte, at any setting tried: two times
    ///   the rate over 1 s, half the rate over 1 s, the rate over 100 ms, 1.5 times over
    ///   33 ms. Only `AverageBitRate` and the QP it's allowed steer this encoder.
    /// - With no more than a cap on the QP it skips pictures that don't fit: at 2560×1440, 153 of
    ///   180 came out at 12 Mbps, 83 of 135 at 6, 14 of 30 at 1. With `Steer` 178, 133 and 24, and
    ///   of ten pictures nine take 13, 27 and 145 ms of the link at most (17, 47 and 22 before).
    /// - Told the true frame rate, 4096×2304 at 12 Mbps and 60 fps had its keyframe refused,
    ///   over and over: no picture at all.
    /// - A tight cap at a low rate is what makes frames huge: at 1 Mbps with a cap of 28, 4 of 30
    ///   came out, up to 200 KB each.
    ///
    /// The last ones are sharp text's, words in colours. At 40, 20 and 6 Mbps came out, of 360,
    /// 180 and 90 pictures: 181 to 183, 164 to 166 and 88 in H.264; 358, 178 and 88 in HEVC 4:4:4.
    #[test]
    #[ignore = "real VideoToolbox: run by hand"]
    fn vt_at_low_bitrates() {
        use std::sync::Mutex;
        println!("size bps fps qp | keyframe bytes | others out/given/captured, the biggest and the 90% (ms of the link) | kbps");
        for (size, sharp, full, all) in [
            ((2560, 1440), false, false, [(20_000_000u32, 120u32), (12_000_000, 60), (6_000_000, 45), (2_400_000, 15), (1_000_000, 10), (300_000, 10)].as_slice()),
            ((3024, 1964), false, false, &[(20_000_000, 120), (10_000_000, 120), (4_000_000, 30)]),
            ((4096, 2304), false, false, &[(12_000_000, 60), (4_000_000, 30), (1_500_000, 15)]),
            ((2560, 1440), true, false, &[(40_000_000, 120), (20_000_000, 60), (6_000_000, 30)]),
            ((2560, 1440), true, true, &[(40_000_000, 120), (20_000_000, 60), (6_000_000, 30)]),
        ] {
            let (w, h): (i32, i32) = size;
            let pictures: Vec<_> = (0..12).map(|i| if sharp { bgra_picture(w as usize, h as usize, i * 6) } else { test_picture(w as usize, h as usize, i * 6) }).collect();
            for &(bps, fps) in all {
                let qp = crate::rate::policy(bps, sharp, fps).1;
                let out = Arc::new(Mutex::new(Vec::<(bool, usize)>::new()));
                let o = out.clone();
                let enc = Encoder::new(
                    w, h, 60, bps as i32, full, full, false,
                    Arc::new(AtomicBool::new(true)),
                    Arc::new(move |f: EncodedFrame| o.lock().unwrap().push((f.keyframe, f.data.len()))),
                )
                .unwrap();
                enc.aim(bps, fps, qp);
                let busy = Arc::new(AtomicBool::new(false));
                let (total, mut asked) = (fps * 3, 0);
                let start = std::time::Instant::now();
                for i in 0..total {
                    // As capture.rs does: what comes while one is in the encoder isn't sent.
                    if !busy.swap(true, Ordering::SeqCst) {
                        let us = 1_000 + i as u64 * 1_000_000 / fps as u64;
                        let b = busy.clone();
                        let done = Arc::new(move || b.store(false, Ordering::SeqCst));
                        enc.encode_then(&pictures[i as usize % 12], unsafe { CMTime::new(us as i64, 1_000_000) }, us, false, done);
                        asked += 1;
                    }
                    let due = start + std::time::Duration::from_secs_f64((i + 1) as f64 / fps as f64);
                    std::thread::sleep(due.saturating_duration_since(std::time::Instant::now()));
                }
                enc.flush();
                let out = out.lock().unwrap();
                let keys: Vec<usize> = out.iter().filter(|f| f.0).map(|f| f.1).collect();
                let mut others: Vec<usize> = out.iter().filter(|f| !f.0).map(|f| f.1).collect();
                others.sort();
                let ms = |bytes: Option<&usize>| *bytes.unwrap_or(&0) as f64 * 8000.0 / bps as f64;
                println!(
                    "{w}x{h}{} {bps} {fps} {qp} | {keys:?} | {}/{asked}/{total}, {:.0} ms, {:.0} ms | {}",
                    if full { " 4:4:4" } else if sharp { " sharp" } else { "" },
                    others.len(),
                    ms(others.last()),
                    ms(others.get(others.len() * 9 / 10)),
                    out.iter().map(|f| f.1).sum::<usize>() * 8 / 3 / 1000
                );
                assert!(!keys.is_empty() && others.len() as u32 >= total / 5, "{w}x{h} at {bps}: hardly a picture");
            }
        }
    }
}
