//! Display capture with ScreenCaptureKit. Frames arrive as IOSurface-backed
//! pixel buffers and go straight to the hardware encoder without a copy.

use std::sync::{Arc, mpsc};

use anyhow::{Context, Result, anyhow, bail};
use block2::RcBlock;
use dispatch2::{DispatchQueue, DispatchQueueAttr};
use objc2::rc::Retained;
use objc2::runtime::ProtocolObject;
use objc2::{AllocAnyThread, DefinedClass, define_class, msg_send};
use objc2_core_foundation::CFRetained;
use objc2_core_graphics::{
    CGDirectDisplayID, CGDisplayBounds, CGDisplayIsBuiltin, CGDisplayIsMain, CGDisplayPixelsHigh,
    CGDisplayPixelsWide,
};
use objc2_core_media::{CMSampleBuffer, CMTime};
use objc2_core_video::CVImageBuffer;
use objc2_foundation::{NSArray, NSError, NSObject, NSObjectProtocol};
use objc2_screen_capture_kit::{
    SCContentFilter, SCDisplay, SCShareableContent, SCStream, SCStreamConfiguration,
    SCStreamDelegate, SCStreamErrorCode, SCStreamOutput, SCStreamOutputType, SCWindow,
};

use super::audio::Packetizer;
use super::clock::{cmtime_us, now_us};
use super::encode::Encoder;
pub use crate::media::{DisplayInfo, WindowInfo};

/// kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ('420v'), the encoder's native input.
const PIXEL_FORMAT_420V: u32 = u32::from_be_bytes(*b"420v");
/// kCVPixelFormatType_32BGRA: full colour, for the HEVC 4:2:2 sharp-text encoder.
const PIXEL_FORMAT_BGRA: u32 = u32::from_be_bytes(*b"BGRA");

/// The most recent captured frame, kept so a keyframe can be produced on demand: a static
/// screen yields no new frames, and a client that just connected would otherwise wait.
/// With its capture time, for lossless refresh.
struct LastFrame(Option<CFRetained<CVImageBuffer>>, u64);
// CVPixelBuffers are thread-safe, reference-counted CF objects.
unsafe impl Send for LastFrame {}

/// Whether a capture is the one its stream number goes out from. A replacement starts shut, so
/// a failed start leaves the old capture running; the old one is shut first and the new one
/// opened after, and from then on nothing of the old one reaches viewers, however late it
/// comes out of VideoToolbox. A stream number only ever has one encoder feeding it.
#[derive(Default)]
pub struct Gate(std::sync::Mutex<bool>);

impl Gate {
    pub fn open(&self) {
        *self.0.lock().unwrap() = true;
    }

    /// Once this returns, `pass` runs nothing more.
    pub fn close(&self) {
        *self.0.lock().unwrap() = false;
    }

    pub fn is_open(&self) -> bool {
        *self.0.lock().unwrap()
    }

    /// Runs `send` if open; held meanwhile, so `close` waits for one under way.
    pub fn pass(&self, send: impl FnOnce()) {
        let open = self.0.lock().unwrap();
        if *open {
            send();
        }
    }
}

/// When pictures go to the encoder: at the frame-rate ceiling, on a steady beat of its own.
#[derive(Default)]
struct Pace {
    /// When the next new picture may go. A refinement of a still one doesn't move it: the
    /// change after it (a typed character) would wait up to a whole frame interval for it.
    due_us: u64,
    /// The time given with the last one, of either kind, and with the last new one.
    stamped_us: u64,
    fresh_us: u64,
}

impl Pace {
    /// How long a new picture waits for its turn, at one every `every` µs. ScreenCaptureKit
    /// gives every picture the display shows: asked for 60 a second of one with 164, each
    /// third (55), so what's a little early goes too.
    fn wait(&mut self, now: u64, every: u64) -> u64 {
        // (The rate may have gone up since.)
        self.due_us = self.due_us.min(now + every);
        if now + every / 4 >= self.due_us { 0 } else { self.due_us - now }
    }

    /// Notes a picture captured at `us` going to the encoder; the time to give it. Times only
    /// go up: a change captured just before a refinement was made, and sent just after it, is
    /// moved past it.
    fn encoding(&mut self, us: u64, now: u64, every: u64, refresh: bool) -> u64 {
        if !refresh {
            // One that's early or late doesn't move the next. (But a display a hair faster than
            // the beat pulls it along, or its pictures would come to wait for it.)
            self.due_us = match self.due_us {
                due if due > now => due + every - (due - now) / 16,
                due if now - due < every => due + every,
                _ => now + every,
            };
        }
        self.stamped_us = us.max(self.stamped_us + 1);
        if !refresh {
            self.fresh_us = self.stamped_us;
        }
        self.stamped_us
    }
}

/// An encoder that says nothing for this long isn't waited for.
const ENCODER_STUCK_US: u64 = 250_000;

pub struct FrameState {
    encoder: Arc<Encoder>,
    gate: Arc<Gate>,
    /// Its stream number, for flow control (crate::flow).
    stream: u8,
    last: std::sync::Mutex<LastFrame>,
    /// Frame-rate ceiling from the sharpness policy (fewer, sharper frames on a slow link).
    fps_cap: Arc<std::sync::atomic::AtomicU32>,
    pace: std::sync::Mutex<Pace>,
    /// Bumped on every new image.
    generation: std::sync::atomic::AtomicU64,
    /// The newest image waits (for its turn, for the encoder, or while a viewer's link is full)
    /// and still needs sending.
    unsent: std::sync::atomic::AtomicBool,
    /// It's to be sent again, unchanged, once the encoder is free (a keyframe was asked for).
    again: std::sync::atomic::AtomicBool,
    /// When the encoder was given what it's at now; 0: it's free. One picture at a time: more
    /// would only wait in front of it, getting old, while newer ones come.
    busy_us: std::sync::atomic::AtomicU64,
    /// Which `schedule_check` is the latest: the only one that does anything.
    check: std::sync::atomic::AtomicU64,
    /// Sharp text: a picture that stands still is captured once more, exactly.
    exact: Exact,
    /// Idle refreshes done since the screen went still, how many came out tiny, and the
    /// bytes they took.
    refreshes: std::sync::atomic::AtomicU32,
    tiny: std::sync::atomic::AtomicU32,
    refresh_bytes: std::sync::atomic::AtomicU64,
    /// When the picture last changed (capture time of the last real frame encoded).
    changed_us: std::sync::atomic::AtomicU64,
    queue: dispatch2::DispatchRetained<DispatchQueue>,
    /// ScreenCaptureKit ended the stream (e.g. its display slept); it won't resume by itself.
    stopped: std::sync::atomic::AtomicBool,
    /// The person at this Mac stopped it (the screen-recording indicator): not to be restarted
    /// unless a viewer picks what to show again.
    user_stopped: std::sync::atomic::AtomicBool,
}

/// A still screen is re-encoded this often for a while, so it sharpens to near-lossless
/// after motion (each pass refines the previous one). How many, and how many bytes they
/// may take, follows the bitrate (rate::refresh_budget); they stop after 3 tiny outputs
/// (already sharp), and wait while a frame is still on its way to a viewer (crate::flow),
/// so a refinement never queues ahead of the next real change.
const REFRESH_INTERVAL: std::time::Duration = std::time::Duration::from_millis(83);
const TINY_FRAME: u64 = 1024;
/// Refining starts once the picture has been still this long (voxl waits 150 ms too).
const STILL_FOR_US: u64 = 150_000;

impl FrameState {
    /// `refresh`: the image was encoded before (only refining it), not a new one.
    fn encode_last(self: &Arc<Self>, refresh: bool) {
        use std::sync::atomic::Ordering::Relaxed;
        let (image, captured) = {
            let last = self.last.lock().unwrap();
            let Some(image) = last.0.clone() else { return };
            (image, last.1)
        };
        let now = now_us();
        let at = self.pace.lock().unwrap().encoding(if refresh { now } else { captured }, now, self.every(), refresh);
        if !refresh {
            self.changed_us.store(now, Relaxed);
        }
        self.busy_us.store(now, Relaxed);
        let state = Arc::downgrade(self);
        let done = Arc::new(move || {
            let Some(state) = state.upgrade() else { return };
            let queue = state.queue.clone();
            queue.exec_async(move || state.encoded(now));
        });
        self.encoder.encode_then(&image, unsafe { CMTime::new(at as i64, 1_000_000) }, at, refresh, done);
    }

    /// The picture given to the encoder at `since` is out: what has come meanwhile goes.
    fn encoded(self: &Arc<Self>, since: u64) {
        use std::sync::atomic::Ordering::Relaxed;
        if self.busy_us.compare_exchange(since, 0, Relaxed, Relaxed).is_err() || !self.gate.is_open() {
            return;
        }
        if self.unsent.load(Relaxed) {
            self.send();
        } else if self.again.swap(false, Relaxed) {
            self.encode_last(true);
        }
    }

    fn busy(&self) -> bool {
        let since = self.busy_us.load(std::sync::atomic::Ordering::Relaxed);
        since != 0 && now_us().saturating_sub(since) < ENCODER_STUCK_US
    }

    /// Between pictures at the frame-rate ceiling, in µs.
    fn every(&self) -> u64 {
        1_000_000 / self.fps_cap.load(std::sync::atomic::Ordering::Relaxed).max(1) as u64
    }

    /// The newest picture goes now, or as soon as it may.
    fn send(self: &Arc<Self>) {
        use std::sync::atomic::Ordering::Relaxed;
        self.unsent.store(true, Relaxed);
        if self.held() {
            return self.schedule_check(crate::flow::HELD_POLL);
        }
        if self.busy() {
            // `encoded` sends it. (The check is for an encoder that never says.)
            return self.schedule_check(std::time::Duration::from_micros(ENCODER_STUCK_US));
        }
        let wait = match self.encoder.keyframe_pending() {
            true => 0,
            false => self.pace.lock().unwrap().wait(now_us(), self.every()),
        };
        if wait > 0 {
            // (A newer one that comes first takes its turn.)
            return self.schedule_check(std::time::Duration::from_micros(wait));
        }
        self.unsent.store(false, Relaxed);
        self.encode_last(false);
        self.schedule_idle_check();
    }

    /// Sends the picture there is again (see `Capture::refresh`).
    fn send_again(self: &Arc<Self>) {
        use std::sync::atomic::Ordering::Relaxed;
        if self.unsent.load(Relaxed) {
            self.send();
        } else if self.busy() {
            self.again.store(true, Relaxed);
        } else {
            self.encode_last(true);
        }
    }

    /// Capture should wait: a viewer's link is still busy (crate::flow). A keyframe someone
    /// is waiting for goes anyway.
    fn held(&self) -> bool {
        crate::flow::held(self.stream) && !self.encoder.keyframe_pending()
    }

    /// After a frame: if nothing newer arrives, keep refining the still picture for a while.
    fn schedule_idle_check(self: &Arc<Self>) {
        self.schedule_check(REFRESH_INTERVAL.max(std::time::Duration::from_micros(self.every())));
    }

    /// In place of the check there was.
    fn schedule_check(self: &Arc<Self>, wait: std::time::Duration) {
        use std::sync::atomic::Ordering::Relaxed;
        let check = self.check.fetch_add(1, Relaxed) + 1;
        let state = self.clone();
        let Ok(when) = dispatch2::DispatchTime::try_from(wait) else {
            return;
        };
        let _ = self.queue.after(when, move || {
            // Replaced or not yet in use, or a newer check took over.
            if state.gate.is_open() && state.check.load(Relaxed) == check {
                state.look();
            }
        });
    }

    /// Sends what waits, or refines what stands still.
    fn look(self: &Arc<Self>) {
        use std::sync::atomic::Ordering::Relaxed;
        if self.unsent.load(Relaxed) {
            return self.send();
        }
        // Not yet still for long enough, or a frame is still on its way: later.
        let still = now_us().saturating_sub(self.changed_us.load(Relaxed));
        if still < STILL_FOR_US {
            return self.schedule_check(std::time::Duration::from_micros(STILL_FOR_US - still));
        }
        self.shoot();
        if self.busy() || !crate::flow::idle(self.stream) {
            return self.schedule_check(crate::flow::POLL);
        }
        let done = self.refreshes.load(Relaxed);
        if done > 0 {
            // The last refresh has come out by now: count it.
            let size = self.encoder.last_frame_size();
            self.refresh_bytes.fetch_add(size, Relaxed);
            if size < TINY_FRAME {
                self.tiny.fetch_add(1, Relaxed);
            }
        }
        // Just gone still, with a keyframe due soon: it goes now, while nothing moves,
        // instead of in the middle of the next motion; the refinements after it
        // sharpen it as they would any frame.
        if !(done == 0 && self.encoder.early_keyframe()) {
            let (count, bytes) = crate::rate::refresh_budget(self.encoder.bitrate(), self.fps_cap.load(Relaxed));
            if done >= count || self.refresh_bytes.load(Relaxed) >= bytes || self.tiny.load(Relaxed) >= 3 {
                return;
            }
        }
        self.refreshes.fetch_add(1, Relaxed);
        self.encode_last(true);
        self.schedule_idle_check();
    }

    /// Captures the picture that stands still once more, exactly, if that's wanted and hasn't
    /// been done. All of them in full colour would each have to be converted by the encoder.
    fn shoot(self: &Arc<Self>) {
        use std::sync::atomic::Ordering::Relaxed;
        let of = self.generation.load(Relaxed);
        if !self.exact.on.load(Relaxed) || self.exact.asked.swap(of + 1, Relaxed) == of + 1 {
            return;
        }
        let Some(from) = self.exact.from.get() else { return };
        let capture_us = self.pace.lock().unwrap().fresh_us;
        let state = self.clone();
        shot(&from.0, &from.1, move |picture| match picture {
            Ok((width, height, bgra)) => {
                // (Unless the screen has changed since: this may be either.)
                if state.generation.load(Relaxed) == of {
                    let picture = crate::lossless::RawFrame { width, height, bgra, capture_us };
                    *state.exact.picture.lock().unwrap() = Some((of, Arc::new(picture)));
                }
            }
            Err(e) => {
                tracing::debug!("exact picture of stream {}: {e:#}", state.stream);
                state.exact.asked.store(0, Relaxed);
            }
        });
    }
}

/// A still picture, captured once more in full colour by a screenshot.
#[derive(Default)]
struct Exact {
    on: std::sync::atomic::AtomicBool,
    from: std::sync::OnceLock<ShotFrom>,
    /// The generation after the one it was last asked for; 0: none.
    asked: std::sync::atomic::AtomicU64,
    /// The one there is, and its generation.
    picture: std::sync::Mutex<Option<(u64, Arc<crate::lossless::RawFrame>)>>,
}

/// What to capture, and how.
struct ShotFrom(Retained<SCContentFilter>, Retained<SCStreamConfiguration>);
// Only read once made, but for the pointer's setter (`set_shows_cursor`).
unsafe impl Send for ShotFrom {}
unsafe impl Sync for ShotFrom {}

/// Whether macOS takes screenshots of what a capture shows (14 and newer).
pub fn takes_shots() -> bool {
    objc2::runtime::AnyClass::get(c"SCScreenshotManager").is_some()
}

/// A picture of `filter`, as `config` has it (BGRA); `done` gets its size and pixels, on a
/// thread of ScreenCaptureKit's.
fn shot(filter: &SCContentFilter, config: &SCStreamConfiguration, done: impl Fn(Result<(usize, usize, Vec<u8>)>) + Send + 'static) {
    let handler = RcBlock::new(move |sample: *mut CMSampleBuffer, err: *mut NSError| {
        done(match unsafe { sample.as_ref() } {
            Some(sample) => unsafe { sample.image_buffer() }
                .and_then(|image| copy_bgra(&image))
                .ok_or_else(|| anyhow!("no picture")),
            None => Err(match unsafe { err.as_ref() } {
                Some(e) => anyhow!("{}", e.localizedDescription()),
                None => anyhow!("no screenshot"),
            }),
        });
    });
    unsafe {
        objc2_screen_capture_kit::SCScreenshotManager::captureSampleBufferWithFilter_configuration_completionHandler(
            filter,
            config,
            Some(&handler),
        )
    };
}

pub struct Ivars {
    state: Arc<FrameState>,
    audio: Option<Arc<std::sync::Mutex<Packetizer>>>,
    display: CGDirectDisplayID,
    /// Capturing a whole display (not a window): its changes go to crate::damage.
    damage: bool,
    started: std::time::Instant,
    frames: std::sync::atomic::AtomicU64,
    idle: std::sync::atomic::AtomicU64,
}

define_class!(
    #[unsafe(super(NSObject))]
    #[name = "GlassStreamOutput"]
    #[ivars = Ivars]
    struct StreamOutput;

    unsafe impl NSObjectProtocol for StreamOutput {}

    unsafe impl SCStreamOutput for StreamOutput {
        #[unsafe(method(stream:didOutputSampleBuffer:ofType:))]
        unsafe fn stream_did_output(
            &self,
            _stream: &SCStream,
            sample: &CMSampleBuffer,
            kind: SCStreamOutputType,
        ) {
            if kind == SCStreamOutputType::Audio {
                if let Some(audio) = &self.ivars().audio
                    && self.ivars().state.gate.is_open()
                {
                    audio.lock().unwrap().push(sample);
                }
                return;
            }
            if kind != SCStreamOutputType::Screen {
                return;
            }
            use std::sync::atomic::Ordering::Relaxed;
            let ivars = self.ivars();
            // Idle frames (screen unchanged) carry no pixel buffer.
            let Some(image) = (unsafe { sample.image_buffer() }) else {
                if ivars.idle.fetch_add(1, Relaxed) == 0 && ivars.frames.load(Relaxed) == 0 {
                    tracing::info!("display {}: idle before any frame", ivars.display);
                }
                return;
            };
            let first = ivars.frames.fetch_add(1, Relaxed) == 0;
            if first {
                tracing::info!(
                    "display {}: first frame after {} ms",
                    ivars.display,
                    ivars.started.elapsed().as_millis()
                );
            }
            if ivars.damage {
                note_damage(ivars.display, sample, &image, first);
            }
            let pts = unsafe { sample.presentation_time_stamp() };
            let capture_us = match cmtime_us(pts) {
                0 => now_us(),
                us => us,
            };
            let state = &ivars.state;
            *state.last.lock().unwrap() = LastFrame(Some(image), capture_us);
            // Not in use yet: it's kept for when it is.
            if !state.gate.is_open() {
                state.unsent.store(true, Relaxed);
                return;
            }
            state.generation.fetch_add(1, Relaxed);
            state.refreshes.store(0, Relaxed);
            state.tiny.store(0, Relaxed);
            state.refresh_bytes.store(0, Relaxed);
            state.exact.picture.lock().unwrap().take();
            state.send();
        }
    }

    unsafe impl SCStreamDelegate for StreamOutput {
        #[unsafe(method(stream:didStopWithError:))]
        unsafe fn stream_did_stop(&self, _stream: &SCStream, error: &NSError) {
            let ivars = self.ivars();
            // Stopped from this Mac's screen-recording indicator: leave it stopped.
            if error.code() == SCStreamErrorCode::UserStopped.0 {
                tracing::info!("display {}: capture stopped from this Mac", ivars.display);
                ivars.state.user_stopped.store(true, std::sync::atomic::Ordering::Relaxed);
                return;
            }
            tracing::warn!(
                "display {}: capture stopped: {}",
                ivars.display,
                error.localizedDescription()
            );
            ivars
                .state
                .stopped
                .store(true, std::sync::atomic::Ordering::Relaxed);
        }
    }
);

impl StreamOutput {
    fn new(
        state: Arc<FrameState>,
        audio: Option<Arc<std::sync::Mutex<Packetizer>>>,
        display: CGDirectDisplayID,
        damage: bool,
    ) -> Retained<Self> {
        let this = Self::alloc().set_ivars(Ivars {
            state,
            audio,
            display,
            damage,
            started: std::time::Instant::now(),
            frames: Default::default(),
            idle: Default::default(),
        });
        unsafe { msg_send![super(this), init] }
    }
}

/// Keeps the stream and its output alive; capture stops when dropped.
pub struct Capture {
    /// Of a whole display.
    _whole: Option<Whole>,
    stream: Retained<SCStream>,
    /// Kept to change the frame interval later (`set_max_fps`).
    config: Retained<SCStreamConfiguration>,
    state: Arc<FrameState>,
    _output: Retained<StreamOutput>,
    queue: dispatch2::DispatchRetained<DispatchQueue>,
    _audio_queue: dispatch2::DispatchRetained<DispatchQueue>,
}

// SCStream is safe to stop from any thread; the manager serializes access.
unsafe impl Send for Capture {}

impl Capture {
    /// Delivers up to `fps` frames a second from now on (a viewer with a faster or slower
    /// screen came or went), without restarting the stream.
    pub fn set_max_fps(&self, fps: u32) {
        unsafe {
            self.config.setMinimumFrameInterval(CMTime::new(1, fps.max(1) as i32));
            self.stream.updateConfiguration_completionHandler(&self.config, None);
        }
    }

    /// Draws the pointer into the picture from now on, or leaves it out (`crate::cursor`),
    /// without restarting the stream.
    pub fn set_shows_cursor(&self, on: bool) {
        unsafe {
            if let Some(from) = self.state.exact.from.get() {
                from.1.setShowsCursor(on);
            }
            self.config.setShowsCursor(on);
            self.stream.updateConfiguration_completionHandler(&self.config, None);
        }
    }
}

/// The one window of Glass's own that no picture of a display shows (by its number): the
/// call's bar (`super::callbar`).
static LEFT_OUT: std::sync::Mutex<Option<u32>> = std::sync::Mutex::new(None);
/// The running captures of whole displays, to leave that window out of.
static WHOLE: std::sync::Mutex<Vec<(u64, Shown)>> = std::sync::Mutex::new(Vec::new());

struct Shown {
    display: Retained<SCDisplay>,
    stream: Retained<SCStream>,
}
// As Capture.
unsafe impl Send for Shown {}

/// Keeps a capture in `WHOLE` for as long as it runs.
struct Whole(u64);

impl Whole {
    /// `without`: what its filter leaves out already.
    fn list(display: &SCDisplay, stream: &Retained<SCStream>, without: Option<u32>) -> Self {
        static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
        let id = NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let display = unsafe { Retained::retain(display as *const SCDisplay as *mut SCDisplay) }.unwrap();
        WHOLE.lock().unwrap().push((id, Shown { display: display.clone(), stream: stream.clone() }));
        // A call started or ended while this was starting.
        if *LEFT_OUT.lock().unwrap() != without
            && let Ok((filter, _)) = display_filter(&display)
        {
            unsafe { stream.updateContentFilter_completionHandler(&filter, None) };
        }
        Self(id)
    }
}

impl Drop for Whole {
    fn drop(&mut self) {
        WHOLE.lock().unwrap().retain(|(id, _)| *id != self.0);
    }
}

/// A whole display but for `LEFT_OUT`, and what that was.
fn display_filter(display: &SCDisplay) -> Result<(Retained<SCContentFilter>, Option<u32>)> {
    let without = *LEFT_OUT.lock().unwrap();
    let windows = match without {
        Some(id) => left_out(id)?,
        None => NSArray::new(),
    };
    Ok((unsafe { SCContentFilter::initWithDisplay_excludingWindows(SCContentFilter::alloc(), display, &windows) }, without))
}

fn left_out(id: u32) -> Result<Retained<NSArray<SCWindow>>> {
    let content = shareable_content()?;
    let windows: Vec<_> = unsafe { content.windows() }.iter().filter(|w| unsafe { w.windowID() } == id).collect();
    Ok(NSArray::from_retained_slice(&windows))
}

/// Leaves window `id` out of every picture of a display from now on (`None`: nothing), the
/// running captures included. Returns once they do. Not for the main thread.
pub fn leave_out(id: Option<u32>) -> Result<()> {
    *LEFT_OUT.lock().unwrap() = id;
    let windows = match id {
        Some(id) => left_out(id)?,
        None => NSArray::new(),
    };
    anyhow::ensure!(id.is_none() || windows.count() > 0, "ScreenCaptureKit doesn't list the window");
    let (tx, rx) = mpsc::channel();
    {
        let whole = WHOLE.lock().unwrap();
        for (_, shown) in whole.iter() {
            let tx = tx.clone();
            let done = RcBlock::new(move |err: *mut NSError| {
                let _ = tx.send(unsafe { err.as_ref() }.map(|e| e.localizedDescription().to_string()));
            });
            unsafe {
                let filter = SCContentFilter::initWithDisplay_excludingWindows(SCContentFilter::alloc(), &shown.display, &windows);
                shown.stream.updateContentFilter_completionHandler(&filter, Some(&done));
            }
        }
    }
    drop(tx);
    let mut failed = None;
    while let Ok(answer) = rx.recv_timeout(std::time::Duration::from_secs(2)) {
        failed = answer.or(failed);
    }
    match failed {
        Some(e) => bail!("updateContentFilter: {e}"),
        None => Ok(()),
    }
}

/// A display's refresh rate (60 when it doesn't say).
pub fn refresh_rate(display: CGDirectDisplayID) -> u32 {
    let mode = objc2_core_graphics::CGDisplayCopyDisplayMode(display);
    let hz = objc2_core_graphics::CGDisplayMode::refresh_rate(mode.as_deref());
    if hz >= 1.0 { hz.round() as u32 } else { 60 }
}

/// Whether a display shows wide colour (Display P3), so capture shouldn't clip to sRGB.
pub fn wide_colour(display: CGDirectDisplayID) -> bool {
    objc2_core_graphics::CGDisplayCopyColorSpace(display).is_wide_gamut_rgb()
}

/// The Display P3 ICC profile, for tagging lossless pictures of a wide-colour display.
pub fn p3_icc() -> Option<Vec<u8>> {
    let space = objc2_core_graphics::CGColorSpace::with_name(Some(unsafe { objc2_core_graphics::kCGColorSpaceDisplayP3 }))?;
    let data = objc2_core_graphics::CGColorSpace::icc_data(Some(&space))?;
    Some(data.to_vec())
}

impl Capture {
    /// Re-encodes the last captured frame (on the capture queue, so it stays ordered with
    /// new frames). With a keyframe pending, this delivers it even if the screen is static.
    pub fn refresh(&self) {
        let state = self.state.clone();
        self.queue.exec_async(move || {
            if state.gate.is_open() {
                state.send_again();
            }
        });
    }

    /// This capture is now the one its stream goes out from: what it has goes out, and a still
    /// screen goes on to sharpen as usual.
    pub fn go_live(&self) {
        self.state.gate.open();
        let state = self.state.clone();
        self.queue.exec_async(move || {
            state.send_again();
            state.schedule_idle_check();
        });
    }

    /// Has a still picture's exact pixels ready from now on (`read_bgra`), or no longer.
    pub fn set_exact(&self, on: bool) {
        use std::sync::atomic::Ordering::Relaxed;
        if self.state.exact.on.swap(on, Relaxed) == on {
            return;
        }
        if on {
            // What stands still now too.
            let state = self.state.clone();
            self.queue.exec_async(move || state.schedule_idle_check());
        } else {
            self.state.exact.asked.store(0, Relaxed);
            *self.state.exact.picture.lock().unwrap() = None;
        }
    }

    /// Stops anything of this capture reaching viewers from now on.
    pub fn retire(&self) {
        self.state.gate.close();
    }

    /// Someone at this Mac stopped it.
    pub fn user_stopped(&self) -> bool {
        self.state.user_stopped.load(std::sync::atomic::Ordering::Relaxed)
    }

    /// Bumped on every new image.
    pub fn generation(&self) -> u64 {
        self.state.generation.load(std::sync::atomic::Ordering::Relaxed)
    }

    /// The last image as packed BGRA: if it was captured in full colour, or else once it has
    /// stood still and been captured again (`set_exact`).
    pub fn read_bgra(&self) -> Option<Arc<crate::lossless::RawFrame>> {
        if let Some((of, picture)) = &*self.state.exact.picture.lock().unwrap()
            && *of == self.generation()
        {
            return Some(picture.clone());
        }
        let (image, capture_us) = {
            let last = self.state.last.lock().unwrap();
            (last.0.clone()?, last.1)
        };
        let (width, height, bgra) = copy_bgra(&image)?;
        Some(Arc::new(crate::lossless::RawFrame { width, height, bgra, capture_us }))
    }

    /// ScreenCaptureKit ended this stream; only a new one brings frames back.
    pub fn stopped(&self) -> bool {
        self.state
            .stopped
            .load(std::sync::atomic::Ordering::Relaxed)
    }
}

/// Where a frame of display `display` changed, for crate::damage: ScreenCaptureKit's dirty
/// rects (in the frame's pixels). A capture's first frame is how the display looks, not a
/// change (ScreenCaptureKit calls all of it dirty).
fn note_damage(display: CGDirectDisplayID, sample: &CMSampleBuffer, image: &CVImageBuffer, first: bool) {
    use objc2_core_video::{CVPixelBufferGetHeight, CVPixelBufferGetWidth};
    let size = (CVPixelBufferGetWidth(image), CVPixelBufferGetHeight(image));
    if first {
        crate::damage::note(display, size, &[]);
        return;
    }
    match dirty_rects(sample, size) {
        Some(rects) => crate::damage::note(display, size, &rects),
        None => crate::damage::note_all(display, size),
    }
}

/// A frame's dirty rects (SCStreamFrameInfoDirtyRects), clipped to its `w`×`h` pixels, as
/// (x0, y0, x1, y1); `None` when it doesn't have them.
fn dirty_rects(sample: &CMSampleBuffer, (w, h): (usize, usize)) -> Option<Vec<(u32, u32, u32, u32)>> {
    use objc2_core_foundation::{CFArray, CFDictionary, CGRect};
    use objc2_screen_capture_kit::SCStreamFrameInfoDirtyRects;
    let attachments = unsafe { sample.sample_attachments_array(false) }?;
    if attachments.count() == 0 {
        return None;
    }
    // SAFETY: a sample's attachments are dictionaries; the dirty rects an array of
    // CGRect dictionaries. NSString keys are toll-free bridged to CFString.
    let info = unsafe { (attachments.value_at_index(0) as *const CFDictionary).as_ref() }?;
    let key: &objc2_foundation::NSString = unsafe { SCStreamFrameInfoDirtyRects };
    let list = unsafe { (info.value((key as *const objc2_foundation::NSString).cast()) as *const CFArray).as_ref() }?;
    let mut out = Vec::with_capacity(list.count().max(0) as usize);
    for i in 0..list.count() {
        let dict = unsafe { (list.value_at_index(i) as *const CFDictionary).as_ref() };
        let mut r = CGRect::default();
        if !unsafe { objc2_core_graphics::CGRectMakeWithDictionaryRepresentation(dict, &mut r) } {
            continue;
        }
        let x0 = r.origin.x.floor().clamp(0.0, w as f64) as u32;
        let y0 = r.origin.y.floor().clamp(0.0, h as f64) as u32;
        let x1 = (r.origin.x + r.size.width).ceil().clamp(0.0, w as f64) as u32;
        let y1 = (r.origin.y + r.size.height).ceil().clamp(0.0, h as f64) as u32;
        if x1 > x0 && y1 > y0 {
            out.push((x0, y0, x1, y1));
        }
    }
    Some(out)
}

pub struct WatchIvars {
    display: CGDirectDisplayID,
    frames: std::sync::atomic::AtomicU64,
    stopped: Arc<std::sync::atomic::AtomicBool>,
}

define_class!(
    /// Hears a display's changes for crate::damage, and nothing else.
    #[unsafe(super(NSObject))]
    #[name = "GlassDamageOutput"]
    #[ivars = WatchIvars]
    struct DamageOutput;

    unsafe impl NSObjectProtocol for DamageOutput {}

    unsafe impl SCStreamOutput for DamageOutput {
        #[unsafe(method(stream:didOutputSampleBuffer:ofType:))]
        unsafe fn stream_did_output(
            &self,
            _stream: &SCStream,
            sample: &CMSampleBuffer,
            kind: SCStreamOutputType,
        ) {
            if kind != SCStreamOutputType::Screen {
                return;
            }
            let Some(image) = (unsafe { sample.image_buffer() }) else {
                return;
            };
            let ivars = self.ivars();
            let first = ivars.frames.fetch_add(1, std::sync::atomic::Ordering::Relaxed) == 0;
            note_damage(ivars.display, sample, &image, first);
        }
    }

    unsafe impl SCStreamDelegate for DamageOutput {
        #[unsafe(method(stream:didStopWithError:))]
        unsafe fn stream_did_stop(&self, _stream: &SCStream, _error: &NSError) {
            self.ivars().stopped.store(true, std::sync::atomic::Ordering::Relaxed);
        }
    }
);

/// A display watched for changes alone (an agent waits on it and no viewer streams it);
/// stops when dropped.
pub struct Watch {
    _whole: Whole,
    stream: Retained<SCStream>,
    _output: Retained<DamageOutput>,
    _queue: dispatch2::DispatchRetained<DispatchQueue>,
    stopped: Arc<std::sync::atomic::AtomicBool>,
}

// As Capture.
unsafe impl Send for Watch {}

impl Watch {
    pub fn stopped(&self) -> bool {
        self.stopped.load(std::sync::atomic::Ordering::Relaxed)
    }
}

impl Drop for Watch {
    fn drop(&mut self) {
        unsafe { self.stream.stopCaptureWithCompletionHandler(None) };
    }
}

/// The widest a watched display is captured: its dirty rects still find a caret.
const WATCH_WIDTH: usize = 1920;

/// Starts watching `display` for changes: a small capture with no encoder, whose dirty
/// rects go to crate::damage.
pub fn watch(display: &Display) -> Result<Watch> {
    let (w, h) = (display.info.width.max(1), display.info.height.max(1));
    let scale = (WATCH_WIDTH as f64 / w as f64).min(1.0);
    let (width, height) = (((w as f64 * scale) as usize).max(2) & !1, ((h as f64 * scale) as usize).max(2) & !1);
    let (filter, without) = display_filter(&display.sc)?;
    let config = unsafe { SCStreamConfiguration::new() };
    unsafe {
        config.setWidth(width);
        config.setHeight(height);
        config.setMinimumFrameInterval(CMTime::new(1, 30));
        config.setPixelFormat(PIXEL_FORMAT_420V);
        // The pointer moving isn't the screen changing.
        config.setShowsCursor(false);
        config.setQueueDepth(3);
    }
    let stopped = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let output = DamageOutput::alloc().set_ivars(WatchIvars {
        display: display.info.id,
        frames: Default::default(),
        stopped: stopped.clone(),
    });
    let output: Retained<DamageOutput> = unsafe { msg_send![super(output), init] };
    let stream = unsafe {
        SCStream::initWithFilter_configuration_delegate(
            SCStream::alloc(),
            &filter,
            &config,
            Some(ProtocolObject::from_ref(&*output)),
        )
    };
    let queue = DispatchQueue::new("glass.damage", DispatchQueueAttr::SERIAL);
    unsafe {
        stream
            .addStreamOutput_type_sampleHandlerQueue_error(
                ProtocolObject::from_ref(&*output),
                SCStreamOutputType::Screen,
                Some(&queue),
            )
            .map_err(|e| anyhow!("addStreamOutput: {}", e.localizedDescription()))?;
    }
    let (tx, rx) = mpsc::channel();
    let handler = RcBlock::new(move |err: *mut NSError| {
        let _ = tx.send(unsafe { err.as_ref() }.map(|e| e.localizedDescription().to_string()));
    });
    unsafe { stream.startCaptureWithCompletionHandler(Some(&handler)) };
    let started = answer(&rx, "starting a watch");
    if started.is_err() {
        unsafe { stream.stopCaptureWithCompletionHandler(None) };
    }
    if let Some(err) = started? {
        bail!("startCapture: {err}");
    }
    let id = display.info.id;
    tracing::info!("display {id}: watching for changes for an agent ({width}x{height})");
    let whole = Whole::list(&display.sc, &stream, without);
    Ok(Watch { _whole: whole, stream, _output: output, _queue: queue, stopped })
}

/// A BGRA pixel buffer's pixels, rows packed (`None` for other formats).
pub(crate) fn copy_bgra(image: &CVImageBuffer) -> Option<(usize, usize, Vec<u8>)> {
    use objc2_core_video::{
        CVPixelBufferGetBaseAddress, CVPixelBufferGetBytesPerRow, CVPixelBufferGetHeight,
        CVPixelBufferGetPixelFormatType, CVPixelBufferGetWidth, CVPixelBufferLockBaseAddress,
        CVPixelBufferLockFlags, CVPixelBufferUnlockBaseAddress,
    };
    if CVPixelBufferGetPixelFormatType(image) != PIXEL_FORMAT_BGRA {
        return None;
    }
    let (w, h) = (CVPixelBufferGetWidth(image), CVPixelBufferGetHeight(image));
    if unsafe { CVPixelBufferLockBaseAddress(image, CVPixelBufferLockFlags::ReadOnly) } != 0 {
        return None;
    }
    let base = CVPixelBufferGetBaseAddress(image) as *const u8;
    let stride = CVPixelBufferGetBytesPerRow(image);
    let mut bgra = Vec::with_capacity(w * h * 4);
    if !base.is_null() && stride >= w * 4 {
        for y in 0..h {
            // SAFETY: locked, and each row holds at least w * 4 bytes.
            let row = unsafe { std::slice::from_raw_parts(base.add(y * stride), w * 4) };
            bgra.extend_from_slice(row);
        }
    }
    unsafe { CVPixelBufferUnlockBaseAddress(image, CVPixelBufferLockFlags::ReadOnly) };
    (bgra.len() == w * h * 4).then_some((w, h, bgra))
}

/// A small picture of one display, for previews (ScreenCaptureKit screenshots: macOS 14+).
pub fn screenshot(display_id: CGDirectDisplayID, max: [u32; 2]) -> Result<crate::lossless::RawFrame> {
    if !takes_shots() {
        bail!("screenshots need macOS 14");
    }
    let display = list_displays()?
        .into_iter()
        .find(|d| d.info.id == display_id)
        .context("no such display")?;
    let (w, h) = crate::thumbs::fit(display.info.width as usize, display.info.height as usize, max);
    let (filter, _) = display_filter(&display.sc)?;
    let config = unsafe { SCStreamConfiguration::new() };
    unsafe {
        config.setWidth(w);
        config.setHeight(h);
        config.setPixelFormat(PIXEL_FORMAT_BGRA);
        config.setShowsCursor(false);
    }
    let (tx, rx) = mpsc::channel();
    shot(&filter, &config, move |picture| {
        let _ = tx.send(picture);
    });
    let (width, height, bgra) = rx.recv_timeout(std::time::Duration::from_secs(3))??;
    Ok(crate::lossless::RawFrame { width, height, bgra, capture_us: 0 })
}

impl Drop for Capture {
    fn drop(&mut self) {
        self.retire();
        let (tx, rx) = mpsc::channel();
        let handler = RcBlock::new(move |_err: *mut NSError| {
            let _ = tx.send(());
        });
        unsafe { self.stream.stopCaptureWithCompletionHandler(Some(&handler)) };
        let _ = rx.recv_timeout(std::time::Duration::from_secs(2));
    }
}

pub struct Display {
    pub sc: Retained<SCDisplay>,
    pub info: DisplayInfo,
}

unsafe impl Send for Display {}

/// A window to stream on its own (single-app streaming).
pub struct Window {
    pub sc: Retained<SCWindow>,
    pub info: WindowInfo,
}

unsafe impl Send for Window {}

impl Window {
    /// The window as a stream: its pixel size, and its frame on the desktop.
    pub fn stream_info(&self) -> DisplayInfo {
        DisplayInfo {
            id: self.info.id,
            width: self.info.width,
            height: self.info.height,
            x: self.info.x,
            y: self.info.y,
            points_width: self.info.points_width,
            points_height: self.info.points_height,
            main: false,
            builtin: false,
        }
    }
}

/// What a capture shows: a whole display, one window, or one app's windows on a display.
pub enum Source<'a> {
    Display(&'a SCDisplay),
    Window(&'a SCWindow),
    /// By process id: its windows (menus, sheets and popovers too) and nothing else, less
    /// the display's top `f64` points (its menu bar).
    App(&'a SCDisplay, i32, f64),
}

/// Windows smaller than this (points) aren't worth listing: palettes, badges, menus.
const MIN_WINDOW: f64 = 100.0;

/// Windows that can be streamed on their own: on screen, titled, normal level, belonging to
/// another app. Front to back.
pub fn list_windows() -> Result<Vec<Window>> {
    let content = shareable_content()?;
    let own = std::process::id() as i32;
    let displays: Vec<(objc2_core_foundation::CGRect, f64)> = unsafe { content.displays() }
        .iter()
        .map(|d| {
            let id = unsafe { d.displayID() };
            let b = CGDisplayBounds(id);
            (b, pixel_size(id).0 as f64 / b.size.width.max(1.0))
        })
        .collect();
    let mut windows = Vec::new();
    for sc in unsafe { content.windows() }.iter() {
        let (frame, layer, on_screen) =
            unsafe { (sc.frame(), sc.windowLayer(), sc.isOnScreen()) };
        if layer != 0
            || !on_screen
            || frame.size.width < MIN_WINDOW
            || frame.size.height < MIN_WINDOW
        {
            continue;
        }
        let Some(app) = (unsafe { sc.owningApplication() }) else {
            continue;
        };
        if unsafe { app.processID() } == own {
            continue;
        }
        let title = unsafe { sc.title() }
            .map(|t| t.to_string())
            .unwrap_or_default();
        let app_name = unsafe { app.applicationName() }.to_string();
        if title.is_empty() || app_name.is_empty() {
            continue;
        }
        // Pixels per point of the display the window is mostly on (Retina: 2).
        let (cx, cy) = (
            frame.origin.x + frame.size.width / 2.0,
            frame.origin.y + frame.size.height / 2.0,
        );
        let scale = displays
            .iter()
            .find(|(b, _)| {
                cx >= b.origin.x
                    && cx < b.origin.x + b.size.width
                    && cy >= b.origin.y
                    && cy < b.origin.y + b.size.height
            })
            .or(displays.first())
            .map_or(1.0, |(_, s)| *s);
        let info = WindowInfo {
            id: unsafe { sc.windowID() },
            app: app_name,
            bundle: Some(unsafe { app.bundleIdentifier() }.to_string()).filter(|b| !b.is_empty()),
            title,
            width: ((frame.size.width * scale) as usize) & !1,
            height: ((frame.size.height * scale) as usize) & !1,
            x: frame.origin.x,
            y: frame.origin.y,
            points_width: frame.size.width,
            points_height: frame.size.height,
        };
        windows.push(Window { sc, info });
    }
    Ok(windows)
}

fn shareable_content() -> Result<Retained<SCShareableContent>> {
    let (tx, rx) = mpsc::channel();
    let handler = RcBlock::new(move |content: *mut SCShareableContent, err: *mut NSError| {
        let result = if content.is_null() {
            Err(match unsafe { err.as_ref() } {
                Some(e) => anyhow!("{}", e.localizedDescription()),
                None => anyhow!("no shareable content"),
            })
        } else {
            Ok(unsafe { Retained::retain(content).unwrap() })
        };
        let _ = tx.send(result);
    });
    unsafe { SCShareableContent::getShareableContentWithCompletionHandler(&handler) };
    answer(&rx, "listing displays")?.context(
        "Screen Recording permission is required (System Settings → Privacy & Security)",
    )
}

/// How long ScreenCaptureKit gets to answer a request. It normally takes milliseconds; it
/// doesn't answer at all when replayd (the system's capture service) is stuck.
const SCK_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(10);

/// Waits for ScreenCaptureKit's completion handler, but not forever: when it doesn't
/// answer, restarts replayd (see `recover_capture_service`) and fails, so the caller's
/// retry finds a working service instead of blocking Glass for good.
fn answer<T>(rx: &mpsc::Receiver<T>, what: &str) -> Result<T> {
    match rx.recv_timeout(SCK_TIMEOUT) {
        Ok(v) => Ok(v),
        Err(mpsc::RecvTimeoutError::Timeout) => {
            recover_capture_service();
            bail!("{what}: ScreenCaptureKit didn't answer in {}s", SCK_TIMEOUT.as_secs())
        }
        Err(mpsc::RecvTimeoutError::Disconnected) => bail!("{what}: ScreenCaptureKit dropped the request"),
    }
}

/// Restarts replayd, the per-user daemon behind ScreenCaptureKit, when it has stopped
/// answering (seen after a host restart: "application connection being interrupted", then
/// silence). Only this user's copy, at most every 5 minutes; launchd starts a fresh one on
/// the next request. Other apps recording the screen lose a moment of capture, which
/// beats a remote desktop that's down until someone at the Mac notices.
fn recover_capture_service() {
    use std::sync::Mutex;
    static LAST: Mutex<Option<std::time::Instant>> = Mutex::new(None);
    {
        let mut last = LAST.lock().unwrap();
        if last.is_some_and(|t| t.elapsed() < std::time::Duration::from_secs(300)) {
            return;
        }
        *last = Some(std::time::Instant::now());
    }
    // SAFETY: getuid can't fail.
    let uid = unsafe { libc::getuid() }.to_string();
    let killed = std::process::Command::new("/usr/bin/pkill")
        .args(["-KILL", "-x", "-U", &uid, "replayd"])
        .status()
        .is_ok_and(|s| s.success());
    if killed {
        tracing::warn!("screen capture service (replayd) wasn't answering; restarted it");
    } else {
        tracing::warn!("screen capture service (replayd) isn't answering and couldn't be restarted");
    }
}

/// A display's size in pixels. For a scaled (Retina) mode CGDisplayPixelsWide/High give its
/// size in points (half on a 2x display); the mode knows the pixels.
fn pixel_size(id: CGDirectDisplayID) -> (usize, usize) {
    let mode = objc2_core_graphics::CGDisplayCopyDisplayMode(id);
    let (w, h) = (
        objc2_core_graphics::CGDisplayMode::pixel_width(mode.as_deref()),
        objc2_core_graphics::CGDisplayMode::pixel_height(mode.as_deref()),
    );
    if w > 0 && h > 0 { (w, h) } else { (CGDisplayPixelsWide(id), CGDisplayPixelsHigh(id)) }
}

/// All capturable displays, main display first. Sleeping displays are not listed.
pub fn list_displays() -> Result<Vec<Display>> {
    let content = shareable_content()?;
    let mut displays: Vec<Display> = unsafe { content.displays() }
        .iter()
        .map(|sc| {
            let id = unsafe { sc.displayID() };
            let bounds = CGDisplayBounds(id);
            let (width, height) = pixel_size(id);
            let info = DisplayInfo {
                id,
                width,
                height,
                x: bounds.origin.x,
                y: bounds.origin.y,
                points_width: bounds.size.width,
                points_height: bounds.size.height,
                main: CGDisplayIsMain(id),
                builtin: CGDisplayIsBuiltin(id),
            };
            Display { sc, info }
        })
        .collect();
    displays.sort_by_key(|d| !d.info.main);
    if displays.is_empty() {
        bail!("no displays");
    }
    Ok(displays)
}

pub fn start(
    source: Source<'_>,
    stream: u8,
    width: usize,
    height: usize,
    fps: i32,
    encoder: Arc<Encoder>,
    // Shut until `go_live`.
    gate: Arc<Gate>,
    fps_cap: Arc<std::sync::atomic::AtomicU32>,
    audio: Option<Arc<std::sync::Mutex<Packetizer>>>,
    // Every picture in full colour, for lossless refreshes where macOS takes no screenshots.
    bgra: bool,
    // Capture in Display P3 (a wide-colour display) instead of sRGB.
    p3: bool,
    // Draw the pointer in; viewers that draw their own leave it out (`crate::cursor`).
    shows_cursor: bool,
) -> Result<Capture> {
    let captures_audio = audio.is_some();
    let mut without = None;
    let (filter, source_id) = match source {
        Source::Display(display) => {
            let (filter, left_out) = display_filter(display)?;
            without = left_out;
            (filter, unsafe { display.displayID() })
        }
        Source::Window(window) => (
            unsafe {
                SCContentFilter::initWithDesktopIndependentWindow(SCContentFilter::alloc(), window)
            },
            unsafe { window.windowID() },
        ),
        Source::App(display, pid, _) => {
            let content = shareable_content()?;
            let apps: Vec<_> = unsafe { content.applications() }
                .iter()
                .filter(|a| unsafe { a.processID() } == pid)
                .collect();
            anyhow::ensure!(!apps.is_empty(), "the app isn't running");
            let apps = NSArray::from_retained_slice(&apps);
            (
                unsafe {
                    SCContentFilter::initWithDisplay_includingApplications_exceptingWindows(
                        SCContentFilter::alloc(),
                        display,
                        &apps,
                        &NSArray::new(),
                    )
                },
                unsafe { display.displayID() },
            )
        }
    };
    // What's captured and how it looks: the same for the stream and an exact picture of it.
    let looks = |format| unsafe {
        let config = SCStreamConfiguration::new();
        config.setWidth(width);
        config.setHeight(height);
        config.setPixelFormat(format);
        if p3 {
            config.setColorSpaceName(objc2_core_graphics::kCGColorSpaceDisplayP3);
        }
        config.setShowsCursor(shows_cursor);
        if let Source::App(display, _, top) = source
            && top > 0.0
        {
            let b = CGDisplayBounds(display.displayID());
            config.setSourceRect(objc2_core_foundation::CGRect::new(
                objc2_core_foundation::CGPoint::new(0.0, top),
                objc2_core_foundation::CGSize::new(b.size.width, b.size.height - top),
            ));
        }
        config
    };
    let format = if bgra || encoder.wants_bgra() { PIXEL_FORMAT_BGRA } else { PIXEL_FORMAT_420V };
    let config = looks(format);
    let exact = Exact::default();
    if format != PIXEL_FORMAT_BGRA && takes_shots() {
        let _ = exact.from.set(ShotFrom(filter.clone(), looks(PIXEL_FORMAT_BGRA)));
    }
    unsafe {
        config.setMinimumFrameInterval(CMTime::new(1, fps));
        // One buffer is held as the last frame, so leave the pool room for new ones.
        config.setQueueDepth(4);
        config.setCapturesAudio(captures_audio);
        config.setExcludesCurrentProcessAudio(true);
        config.setSampleRate(glass_proto::AUDIO_SAMPLE_RATE as isize);
        config.setChannelCount(2);
    }

    let queue = DispatchQueue::new("glass.capture", DispatchQueueAttr::SERIAL);
    let state = Arc::new(FrameState {
        encoder,
        gate,
        stream,
        last: std::sync::Mutex::new(LastFrame(None, 0)),
        fps_cap,
        pace: Default::default(),
        generation: Default::default(),
        unsent: Default::default(),
        again: Default::default(),
        busy_us: Default::default(),
        check: Default::default(),
        exact,
        refreshes: Default::default(),
        tiny: Default::default(),
        refresh_bytes: Default::default(),
        changed_us: Default::default(),
        queue: queue.clone(),
        stopped: Default::default(),
        user_stopped: Default::default(),
    });
    let output = StreamOutput::new(state.clone(), audio, source_id, matches!(source, Source::Display(_)));
    // The output is also the delegate, to hear when ScreenCaptureKit ends the stream.
    let stream = unsafe {
        SCStream::initWithFilter_configuration_delegate(
            SCStream::alloc(),
            &filter,
            &config,
            Some(ProtocolObject::from_ref(&*output)),
        )
    };
    // Separate queue so audio never waits behind a frame being encoded.
    let audio_queue = DispatchQueue::new("glass.audio", DispatchQueueAttr::SERIAL);
    unsafe {
        stream
            .addStreamOutput_type_sampleHandlerQueue_error(
                ProtocolObject::from_ref(&*output),
                SCStreamOutputType::Screen,
                Some(&queue),
            )
            .map_err(|e| anyhow!("addStreamOutput: {}", e.localizedDescription()))?;
        if captures_audio {
            stream
                .addStreamOutput_type_sampleHandlerQueue_error(
                    ProtocolObject::from_ref(&*output),
                    SCStreamOutputType::Audio,
                    Some(&audio_queue),
                )
                .map_err(|e| anyhow!("addStreamOutput(audio): {}", e.localizedDescription()))?;
        }
    }

    let (tx, rx) = mpsc::channel();
    let handler = RcBlock::new(move |err: *mut NSError| {
        let _ = tx.send(unsafe { err.as_ref() }.map(|e| e.localizedDescription().to_string()));
    });
    unsafe { stream.startCaptureWithCompletionHandler(Some(&handler)) };
    let started = answer(&rx, "starting capture");
    if started.is_err() {
        // Should it still start later, stop it: no stream runs without a Capture owning it.
        unsafe { stream.stopCaptureWithCompletionHandler(None) };
    }
    if let Some(err) = started? {
        bail!("startCapture: {err}");
    }

    let whole = match source {
        Source::Display(display) => Some(Whole::list(display, &stream, without)),
        _ => None,
    };
    Ok(Capture {
        _whole: whole,
        stream,
        config,
        state,
        _output: output,
        queue,
        _audio_queue: audio_queue,
    })
}

#[cfg(test)]
mod tests {
    use super::{Gate, Pace};

    #[test]
    fn a_refinement_doesnt_hold_back_the_next_change() {
        let (mut pace, every) = (Pace::default(), 33_333);
        assert_eq!(pace.encoding(1_000_000, 1_000_000, every, false), 1_000_000);
        assert_eq!(pace.wait(1_010_000, every), 23_333, "the ceiling counts from the last change");
        // Refined 200 ms later; a change captured 2 ms before that arrives just after.
        assert_eq!(pace.encoding(1_200_000, 1_200_000, every, true), 1_200_000);
        assert_eq!(pace.wait(1_200_001, every), 0);
        assert_eq!(pace.encoding(1_198_000, 1_200_001, every, false), 1_200_001, "times given to the encoder only go up");
        assert_eq!(pace.encoding(1_234_000, 1_234_000, every, false), 1_234_000);
    }

    #[test]
    fn pictures_go_on_a_steady_beat_whatever_the_displays_own() {
        // A 164 Hz display, 60 a second asked for: every third picture alone would be 55.
        for (hz, fps, least) in [(164.0, 60, 59), (120.0, 60, 59), (60.0, 60, 59), (144.0, 120, 115), (60.2, 60, 59)] {
            let (mut pace, every, mut sent, mut timer) = (Pace::default(), 1_000_000 / fps, 0, None);
            let mut shown = 0u64;
            for now in (1_000_000..11_000_000u64).step_by(100) {
                let new = shown as f64 * 1e6 / hz + 1e6 <= now as f64;
                shown += new as u64;
                if new || timer.is_some_and(|t| t <= now) {
                    timer = None;
                    match pace.wait(now, every) {
                        0 => {
                            pace.encoding(now, now, every, false);
                            sent += 1;
                        }
                        wait => timer = Some(now + wait),
                    }
                }
            }
            let rate = sent / 10;
            assert!((least..=fps + 1).contains(&rate), "{hz} Hz, {fps} asked: {rate}");
        }
    }

    #[test]
    fn a_display_is_sized_in_pixels_not_points() {
        // On a Retina display CGDisplayPixelsWide gives points; the mode's pixels are more.
        let id = objc2_core_graphics::CGMainDisplayID();
        let (w, h) = super::pixel_size(id);
        let bounds = super::CGDisplayBounds(id);
        assert!(w as f64 >= bounds.size.width && h as f64 >= bounds.size.height);
        assert!(w >= super::CGDisplayPixelsWide(id) && h >= super::CGDisplayPixelsHigh(id));
    }

    #[test]
    fn a_gate_lets_through_only_while_open() {
        let gate = Gate::default();
        let mut sent = 0;
        gate.pass(|| sent += 1);
        assert_eq!(sent, 0, "a replacement starts shut");
        gate.open();
        gate.pass(|| sent += 1);
        assert!(gate.is_open());
        assert_eq!(sent, 1);
        gate.close();
        gate.pass(|| sent += 1);
        assert_eq!(sent, 1, "nothing of a retired capture goes out");
    }

    /// Needs Screen Recording permission: `cargo test -- --ignored screenshot`.
    #[test]
    #[ignore]
    fn screenshot_of_main_display() {
        let id = super::list_displays().unwrap()[0].info.id;
        let shot = super::screenshot(id, crate::thumbs::MAX).unwrap();
        assert!(shot.width <= 320 && shot.height <= 200 && shot.width > 0);
        assert_eq!(shot.bgra.len(), shot.width * shot.height * 4);
        assert!(shot.bgra.chunks_exact(4).any(|p| p[..3] != [0, 0, 0]), "all black");
    }
}
