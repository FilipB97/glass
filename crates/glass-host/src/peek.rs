//! A look at the screen without a session: one small picture for an app's list of
//! computers, and how the computer is doing (`crate::stats`). Nothing is streamed, nobody is asked, and the screen isn't resized or woken.
//! Because nobody here is told each time, only the owner's own devices get one.

use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use base64::Engine;
use serde::Deserialize;

use crate::lossless::RawFrame;

/// Sharp enough for a phone's list, about 100 KB.
const MAX: [u32; 2] = [960, 640];
/// Several devices (or an eager one) share a picture this long.
const FRESH: Duration = Duration::from_secs(3);

/// What a viewer wants to see.
#[derive(Debug, Deserialize)]
pub struct Ask {
    /// The picture it has already, by its hash.
    #[serde(default)]
    pub have: String,
    /// It wants one at all (it can be only the numbers).
    #[serde(default)]
    pub picture: bool,
}

#[derive(Clone)]
pub struct Shot {
    /// The app says which picture it has: the same one isn't sent again.
    pub hash: String,
    /// Base64.
    pub jpeg: String,
}

/// The main display now, or nothing when it's off. Blocking.
pub fn take(video: &Arc<dyn crate::media::VideoSource>) -> Option<Shot> {
    static LAST: Mutex<Option<(Instant, Option<Shot>)>> = Mutex::new(None);
    // Held while it's taken: who asks meanwhile gets the same one.
    let mut last = LAST.lock().unwrap_or_else(|e| e.into_inner());
    if let Some((at, shot)) = &*last
        && at.elapsed() < FRESH
    {
        return shot.clone();
    }
    let shot = video.displays().ok().and_then(|d| video.picture(d.first()?.id, MAX)).and_then(|f| encode(&f));
    *last = Some((Instant::now(), shot.clone()));
    shot
}

fn encode(frame: &RawFrame) -> Option<Shot> {
    let small;
    let frame = if crate::thumbs::fit(frame.width, frame.height, MAX) == (frame.width, frame.height) {
        frame
    } else {
        small = crate::thumbs::downscale(&frame.bgra, frame.width, frame.height, frame.width * 4, false, MAX)?;
        &small
    };
    let rgb: Vec<u8> = frame.bgra.chunks_exact(4).flat_map(|p| [p[2], p[1], p[0]]).collect();
    // A display that's asleep: what the app has is worth more.
    if rgb.iter().all(|&c| c < 8) {
        return None;
    }
    let mut jpeg = Vec::new();
    image::codecs::jpeg::JpegEncoder::new_with_quality(&mut jpeg, 72)
        .encode(&rgb, frame.width as u32, frame.height as u32, image::ExtendedColorType::Rgb8)
        .ok()?;
    let hash = ring::digest::digest(&ring::digest::SHA256, &jpeg);
    let b64 = &base64::engine::general_purpose::URL_SAFE_NO_PAD;
    Some(Shot { hash: b64.encode(&hash.as_ref()[..12]), jpeg: base64::engine::general_purpose::STANDARD.encode(jpeg) })
}

/// Whether to note this device's look in the connection history: once an hour, not each one.
pub fn worth_noting(device: &str) -> bool {
    static NOTED: Mutex<Vec<(String, Instant)>> = Mutex::new(Vec::new());
    let mut noted = NOTED.lock().unwrap_or_else(|e| e.into_inner());
    noted.retain(|(_, at)| at.elapsed() < Duration::from_secs(3600));
    if noted.iter().any(|(d, _)| d == device) {
        return false;
    }
    noted.push((device.to_string(), Instant::now()));
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    fn frame(w: usize, h: usize, c: [u8; 4]) -> RawFrame {
        RawFrame { width: w, height: h, bgra: c.repeat(w * h), capture_us: 0 }
    }

    #[test]
    fn small_and_the_same_for_the_same_screen() {
        let shot = encode(&frame(1920, 1200, [200, 100, 30, 255])).unwrap();
        let jpeg = base64::engine::general_purpose::STANDARD.decode(&shot.jpeg).unwrap();
        let read = image::load_from_memory(&jpeg).unwrap().to_rgb8();
        assert_eq!(read.dimensions(), (960, 600));
        let p = read.get_pixel(480, 300).0;
        assert!(p[0].abs_diff(30) < 6 && p[1].abs_diff(100) < 6 && p[2].abs_diff(200) < 6, "{p:?}");
        assert_eq!(encode(&frame(1920, 1200, [200, 100, 30, 255])).unwrap().hash, shot.hash);
        assert_ne!(encode(&frame(1920, 1200, [30, 100, 200, 255])).unwrap().hash, shot.hash);
    }

    #[test]
    fn a_display_that_is_off_has_no_picture() {
        assert!(encode(&frame(100, 60, [0, 0, 0, 255])).is_none());
    }

    #[test]
    fn noted_once_an_hour() {
        assert!(worth_noting("Phone A"));
        assert!(!worth_noting("Phone A"));
        assert!(worth_noting("Phone B"));
    }
}
