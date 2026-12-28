//! Where decoded pictures go: the Swift view showing the session, while there is one.

use std::ffi::c_void;
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};

use objc2_core_foundation::CFRetained;
use objc2_core_video::CVPixelBuffer;

use crate::viewer::decode::Picture;

/// Called with each picture (borrowed: kept only if retained) and the stream it's of, on the
/// network's thread.
pub type OnPicture = extern "C" fn(context: *mut c_void, stream: i32, picture: *const c_void);

struct Sink {
    call: OnPicture,
    context: *mut c_void,
}
// SAFETY: the app hands over a context any thread may use, until it takes it back.
unsafe impl Send for Sink {}

#[derive(Default)]
pub struct Screen {
    sink: Mutex<Option<Sink>>,
    /// There's a picture on the view.
    pub drawn: AtomicBool,
}

impl Screen {
    /// The view to draw on, or none: once this returns, the one before is called no more.
    pub fn set(&self, to: Option<(OnPicture, *mut c_void)>) {
        let mut sink = self.sink.lock().unwrap();
        *sink = to.map(|(call, context)| Sink { call, context });
        self.drawn.store(false, Ordering::Relaxed);
    }

    /// Shows a stream's picture; true when it's the first one on this view.
    pub fn show(&self, stream: usize, picture: &Picture) -> bool {
        let sink = self.sink.lock().unwrap();
        let Some(s) = &*sink else { return false };
        (s.call)(s.context, stream as i32, CFRetained::<CVPixelBuffer>::as_ptr(&picture.0).as_ptr() as *const c_void);
        !self.drawn.swap(true, Ordering::Relaxed)
    }
}
