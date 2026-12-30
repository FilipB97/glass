//! Sharp text: a viewer reading code or documents asks for the picture to favour detail
//! over motion. While any viewer has it on, that viewer's displays are encoded at native
//! size, the encoders follow a stricter text policy (each frame finer: see `rate::policy`),
//! and, where the host and every viewer can, colour is as large as the picture (HEVC 4:4:4,
//! see `codec`) instead of a quarter of it, so coloured text and thin lines don't smear.
//!
//! Every viewer shares the encoders, so this changes the picture for all of them; view-only
//! guests can't turn it on.

use std::collections::HashSet;
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};

/// The sessions with it on.
static ON: Mutex<Option<HashSet<u64>>> = Mutex::new(None);
static ACTIVE: AtomicBool = AtomicBool::new(false);
/// What's in force: the text policy, and 4:4:4.
static NOW: Mutex<(bool, bool)> = Mutex::new((false, false));

/// The text policy is in force.
pub fn active() -> bool {
    ACTIVE.load(Ordering::Relaxed)
}

/// "4:4:4" when no colour is left out, "sharp" when only the policy applies, "off".
fn mode((on, full): (bool, bool)) -> &'static str {
    match (on, full) {
        (true, true) => "4:4:4",
        (true, false) => "sharp",
        _ => "off",
    }
}

/// What's in force, as viewers are told (`ServerMsg::Sharp`).
pub fn current() -> &'static str {
    mode(*NOW.lock().unwrap())
}

/// Held for a session's lifetime.
pub struct Guard(u64);

impl Drop for Guard {
    fn drop(&mut self) {
        if session_on(self.0) {
            set(self.0, false);
        }
    }
}

pub fn joined(session: u64) -> Guard {
    Guard(session)
}

pub fn set(session: u64, on: bool) {
    {
        let mut sessions = ON.lock().unwrap();
        let sessions = sessions.get_or_insert_default();
        if on { sessions.insert(session) } else { sessions.remove(&session) };
    }
    crate::codec::reapply();
}

/// This session has sharp text on.
pub fn session_on(session: u64) -> bool {
    ON.lock().unwrap().as_ref().is_some_and(|s| s.contains(&session))
}

/// Whether anyone has it on. Encoders started from now on follow it.
pub fn ask() -> bool {
    let on = ON.lock().unwrap().as_ref().is_some_and(|s| !s.is_empty());
    ACTIVE.store(on, Ordering::Relaxed);
    on
}

/// The encoders run as they should for `on`, in 4:4:4 or not: the rest follows.
pub fn settle(shared: &crate::server::Shared, on: bool, full: bool) {
    let now = (on, on && full);
    if std::mem::replace(&mut *NOW.lock().unwrap(), now) == now {
        return;
    }
    if crate::testmode::enabled() {
        crate::testmode::record("sharp", serde_json::json!({ "on": now.0, "full": now.1 }));
    }
    tracing::info!("sharp text: {}", mode(now));
    // A still screen can also go out losslessly.
    shared.video.set_full_colour(on);
    crate::server::reapply_policy();
    let _ = shared.events.send(crate::control::ServerMsg::Sharp { mode: mode(now) });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn says_what_is_in_force() {
        assert_eq!(mode((true, true)), "4:4:4");
        assert_eq!(mode((true, false)), "sharp");
        assert_eq!(mode((false, false)), "off");
    }
}
