//! What the shared encoders write. Every viewer gets the same stream, so HEVC is on only when
//! the host can encode it, every connected viewer said it can decode it (WebRTC viewers get RTP
//! H.264, so they keep it H.264), and there's a reason for it: `glass config hevc on`, or sharp
//! text, whose colour is then as large as the picture (4:4:4), if everyone can decode that too,
//! someone's screen shows it, and nothing records (recordings are H.264).
//!
//! Frames carry FLAG_HEVC, so a viewer switches decoders on the first keyframe in the
//! new codec; the `codec` message is only a heads-up.

use std::sync::Mutex;
use std::sync::atomic::{AtomicUsize, Ordering};

/// HEVC or H.264, and whether colour is as large as the picture (4:4:4, only in HEVC) or a
/// quarter of it (4:2:0).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Codec {
    pub hevc: bool,
    pub full: bool,
}

impl Codec {
    pub fn name(self) -> &'static str {
        if self.hevc { "hevc" } else { "h264" }
    }
}

/// A viewer: what it decodes, and whether its video goes over RTP.
#[derive(Clone, Copy)]
pub struct Viewer {
    pub can: Codec,
    /// 4:4:4 is on its screen as it was sent. Some take it and show a quarter of the colour
    /// (Safari, iPhone and Windows apps): it's not sent for them alone.
    pub draws_full: bool,
    pub rtp: bool,
}

static VIEWERS: Mutex<Vec<(u64, Viewer)>> = Mutex::new(Vec::new());
/// In use: the encoders may have turned down what was asked.
static NOW: Mutex<Codec> = Mutex::new(Codec { hevc: false, full: false });

/// Held for a session's lifetime.
pub struct Guard(u64);

impl Drop for Guard {
    fn drop(&mut self) {
        VIEWERS.lock().unwrap().retain(|(session, _)| *session != self.0);
        reapply();
    }
}

pub fn joined(session: u64, viewer: Viewer) -> Guard {
    VIEWERS.lock().unwrap().push((session, viewer));
    reapply();
    Guard(session)
}

/// Recordings running: they keep H.264 only.
static RECORDINGS: AtomicUsize = AtomicUsize::new(0);

/// Held while something records: sharp text doesn't turn HEVC on for as long.
pub struct Recorded(());

impl Drop for Recorded {
    fn drop(&mut self) {
        RECORDINGS.fetch_sub(1, Ordering::SeqCst);
        reapply();
    }
}

pub fn recorded() -> Recorded {
    RECORDINGS.fetch_add(1, Ordering::SeqCst);
    reapply();
    Recorded(())
}

pub fn current() -> &'static str {
    NOW.lock().unwrap().name()
}

/// What to encode, with `can` what the host is able to. `enabled`: HEVC for its own sake.
/// `sharp`: sharp text may turn it on.
pub fn decide(enabled: bool, sharp: bool, can: Codec, viewers: &[Viewer]) -> Codec {
    let all = |decode: fn(Codec) -> bool| !viewers.is_empty() && viewers.iter().all(|v| !v.rtp && decode(v.can));
    let full = sharp && can.full && all(|c| c.hevc && c.full) && viewers.iter().any(|v| v.draws_full);
    Codec { hevc: full || (enabled && can.hevc && all(|c| c.hevc)), full }
}

/// Recomputes it after a viewer joins or leaves or turns sharp text on or off, or when the
/// encoders have caught up with one that couldn't start at first; switching restarts every
/// encoder, so it happens off the async runtime.
pub fn reapply() {
    let Some(shared) = crate::server::shared() else {
        return;
    };
    crate::media::reconfigure(move || {
        let viewers: Vec<Viewer> = VIEWERS.lock().unwrap().iter().map(|(_, v)| *v).collect();
        let sharp = crate::sharp::ask();
        let was = *NOW.lock().unwrap();
        // Nobody watching: keep the current codec rather than restart encoders for no one.
        let now = if viewers.is_empty() {
            was
        } else {
            let can = Codec { hevc: shared.video.supports_hevc(), full: sharp && shared.video.supports_full_colour() };
            let enabled = crate::settings::load().hevc;
            let sharp = sharp && (enabled || RECORDINGS.load(Ordering::SeqCst) == 0);
            let want = decide(enabled, sharp, can, &viewers);
            if want == was { was } else { shared.video.set_codec(want) }
        };
        *NOW.lock().unwrap() = now;
        if now != was {
            tracing::info!("viewers' codec: {}{}", now.name(), if now.full { " 4:4:4" } else { "" });
            shared.video.request_keyframe(None);
        }
        if now.hevc != was.hevc {
            let _ = shared.events.send(crate::control::ServerMsg::Codec { codec: now.name() });
        }
        crate::sharp::settle(&shared, sharp, now.full);
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    const H264: Codec = Codec { hevc: false, full: false };
    const HEVC: Codec = Codec { hevc: true, full: false };
    const FULL: Codec = Codec { hevc: true, full: true };

    fn on(can: Codec) -> Viewer {
        Viewer { can, draws_full: can.full, rtp: false }
    }

    #[test]
    fn hevc_only_when_everyone_can() {
        assert_eq!(decide(true, false, HEVC, &[on(HEVC), on(FULL)]), HEVC);
        assert_eq!(decide(false, false, FULL, &[on(FULL)]), H264, "setting off");
        assert_eq!(decide(true, false, H264, &[on(HEVC)]), H264, "encoder can't");
        assert_eq!(decide(true, false, HEVC, &[]), H264, "nobody watching");
        assert_eq!(decide(true, false, HEVC, &[on(HEVC), on(H264)]), H264, "one can't decode");
        assert_eq!(decide(true, false, HEVC, &[on(HEVC), Viewer { rtp: true, ..on(HEVC) }]), H264, "RTP is H.264");
    }

    #[test]
    fn sharp_text_has_full_colour_when_everyone_can() {
        assert_eq!(decide(false, true, FULL, &[on(FULL), on(FULL)]), FULL, "whatever the setting");
        assert_eq!(decide(true, true, FULL, &[on(FULL)]), FULL);
        assert_eq!(decide(false, true, FULL, &[on(FULL), on(HEVC)]), H264, "one can't decode it");
        assert_eq!(decide(true, true, FULL, &[on(FULL), on(HEVC)]), HEVC);
        assert_eq!(decide(false, true, HEVC, &[on(FULL)]), H264, "encoder can't");
        assert_eq!(decide(false, true, FULL, &[Viewer { rtp: true, ..on(FULL) }]), H264, "RTP is H.264");
        assert_eq!(decide(false, true, FULL, &[]), H264);
        let halves = Viewer { draws_full: false, ..on(FULL) };
        assert_eq!(decide(false, true, FULL, &[halves]), H264, "nobody would see it");
        assert_eq!(decide(false, true, FULL, &[halves, on(FULL)]), FULL);
    }
}
