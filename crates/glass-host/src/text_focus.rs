//! Whether a text field has the keyboard, for viewers on phones and tablets: they bring up
//! their on-screen keyboard when one does (a tap on a search box, Tab into a form) and put
//! it away when it stops. Asked of Accessibility (macOS) or UI Automation (Windows) a
//! moment after the viewer clicks or types, since either can move the focus; told only
//! when it changes. Linux can't say.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU8, AtomicU64, Ordering};
use std::time::Duration;

use tokio::sync::mpsc;

use crate::control::ServerMsg;
use crate::server::Shared;

/// When, after a click or key, the focus is asked about: most apps have moved it within
/// a frame or two; web pages and slow apps a little later. Each look is cheap, and the
/// viewer is told as soon as one finds a change.
const LOOKS_MS: [u64; 3] = [20, 120, 450];

const UNKNOWN: u8 = 0;
const NO: u8 = 1;
const YES: u8 = 2;
/// A password field.
const SECRET: u8 = 3;

/// One viewer's interest in the focus, and what it was last told.
#[derive(Default)]
pub struct Watch {
    /// The viewer asked (`watchTextFocus`).
    on: AtomicBool,
    /// It also wants to know where the text cursor is.
    caret: AtomicBool,
    caret_told: std::sync::Mutex<Option<[f64; 4]>>,
    /// Bumped by each click or key: older looks give way to the newest.
    press: AtomicU64,
    told: AtomicU8,
}

impl Drop for Watch {
    fn drop(&mut self) {
        self.set(false, false);
    }
}

impl Watch {
    pub fn set(&self, on: bool, caret: bool) {
        self.caret.store(on && caret, Ordering::Relaxed);
        *self.caret_told.lock().unwrap() = None;
        if self.on.swap(on, Ordering::Relaxed) != on {
            #[cfg(target_os = "macos")]
            crate::platform::ax::hold_chromium(on);
        }
        // Asking again starts fresh: the next look is told whatever it finds.
        self.told.store(UNKNOWN, Ordering::Relaxed);
    }

    /// The viewer pressed or released a button or key: look at the focus right away and
    /// again a little later (a newer press takes over from this one).
    pub fn poke(self: &Arc<Self>, tx: &mpsc::UnboundedSender<ServerMsg>, shared: &Arc<Shared>) {
        if !self.on.load(Ordering::Relaxed) {
            return;
        }
        let press = self.press.fetch_add(1, Ordering::AcqRel) + 1;
        let watch = self.clone();
        let tx = tx.clone();
        let shared = shared.clone();
        tokio::spawn(async move {
            let mut at = 0;
            for ms in LOOKS_MS {
                tokio::time::sleep(Duration::from_millis(ms - at)).await;
                at = ms;
                if watch.press.load(Ordering::Acquire) != press {
                    return;
                }
                // Accessibility waits on the focused app, which may be slow to answer.
                let look = || {
                    let prompt = password_prompt();
                    takes_text().or(prompt.then_some(true)).map(|on| (on, prompt || (on && secret())))
                };
                let Ok(Some((on, secret))) = tokio::task::spawn_blocking(look).await else { continue };
                let now = if secret { SECRET } else if on { YES } else { NO };
                if watch.told.swap(now, Ordering::Relaxed) != now {
                    let _ = tx.send(ServerMsg::TextFocus { on, secret });
                }
                if !on || !watch.caret.load(Ordering::Relaxed) {
                    continue;
                }
                let Ok(Some(at)) = tokio::task::spawn_blocking(caret).await else { continue };
                let Some(at) = shared.injector.lock().unwrap().on_stream(at) else { continue };
                if watch.caret_told.lock().unwrap().replace(at) != Some(at) {
                    let _ = tx.send(ServerMsg::Caret { x: at[0], y: at[1], h: at[3] });
                }
            }
        });
    }
}

/// Whether what has the keyboard takes typing; `None` when that can't be told.
fn takes_text() -> Option<bool> {
    if let Some(there) = crate::testmode::caret() {
        return Some(there.is_some());
    }
    #[cfg(target_os = "macos")]
    {
        crate::platform::ax::focus_takes_text()
    }
    #[cfg(windows)]
    {
        crate::platform::uia::focus_takes_text()
    }
    #[cfg(not(any(target_os = "macos", windows)))]
    None
}

/// Whether a terminal is asking for a password, which no field says.
fn password_prompt() -> bool {
    #[cfg(target_os = "macos")]
    if !crate::testmode::enabled() {
        return crate::platform::tty::asks_for_password();
    }
    false
}

/// Whether what has the keyboard is a password field.
fn secret() -> bool {
    if crate::testmode::enabled() {
        return crate::testmode::caret_secret();
    }
    #[cfg(target_os = "macos")]
    {
        crate::platform::ax::focus_is_password()
    }
    #[cfg(windows)]
    {
        crate::platform::uia::focus_is_password()
    }
    #[cfg(not(any(target_os = "macos", windows)))]
    false
}

/// The text cursor, in global desktop points. Only macOS says, and not in every app.
fn caret() -> Option<[f64; 4]> {
    if let Some(there) = crate::testmode::caret() {
        return there;
    }
    #[cfg(target_os = "macos")]
    {
        crate::platform::ax::caret()
    }
    #[cfg(not(target_os = "macos"))]
    None
}
