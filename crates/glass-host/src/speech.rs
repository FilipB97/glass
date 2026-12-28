//! Dictation understood by this computer (`dictate`): for a viewer that can't do it itself, or
//! would send the voice to someone else for it. The viewer's voice comes over the control
//! stream (every word of it, in order), what it says goes back as text, and the viewer types
//! that like any other. Owner only.
//!
//! macOS 26 and newer, with what's built in (native/speech, `SpeechAnalyzer`): nothing leaves
//! this Mac, and nothing is kept.

use base64::Engine;
use serde::{Deserialize, Serialize};
use tokio::sync::mpsc;

use crate::control::ServerMsg;

/// What comes in: 16 kHz mono s16 LE.
const RATE: usize = 16_000;
/// One dictation is at most this long.
const MOST: usize = RATE * 60 * 15;
/// One message's sound is at most this long.
const MOST_AT_ONCE: usize = RATE * 5;

#[derive(Debug, Deserialize)]
#[serde(tag = "op", rename_all = "camelCase")]
pub enum ClientDictate {
    /// Get this language ready, downloading it if it's new here (`Dictation::Getting`, then
    /// `Ready` or `Failed`, with this `id`).
    Prepare { id: u32, language: String },
    /// Listen. `words`: names and the like it should know.
    Start {
        id: u32,
        language: String,
        #[serde(default)]
        words: Vec<String>,
    },
    /// `pcm`: base64.
    Sound { id: u32, pcm: String },
    /// That was all: `Dictation::Done` follows, once the last words are in.
    Finish { id: u32 },
    Cancel { id: u32 },
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(tag = "state", rename_all = "camelCase")]
pub enum Dictation {
    /// The language is being downloaded: 0..1.
    Getting { id: u32, progress: f64 },
    Ready { id: u32 },
    /// All that was said so far. The end of it may still change.
    Heard { id: u32, text: String },
    Done { id: u32 },
    Failed { id: u32, msg: String },
}

/// What the engine says.
#[derive(Debug)]
enum Said {
    Heard(String),
    Getting(f64),
    Done,
    Failed(String),
}
type Tell = Box<dyn FnMut(Said) + Send>;

/// Tests don't listen for real, unless that's what's being tried (`GLASS_TEST_SPEECH=real`).
fn pretend() -> bool {
    crate::testmode::enabled() && std::env::var("GLASS_TEST_SPEECH").as_deref() != Ok("real")
}

pub fn supported() -> bool {
    if pretend() {
        return !crate::testmode::deaf_to_speech();
    }
    engine::supported()
}

/// One viewer's dictation. What it's in the middle of ends with it.
pub struct Session {
    tx: mpsc::UnboundedSender<ServerMsg>,
    now: Option<(u32, usize, Listening)>,
}

enum Listening {
    Real(engine::Listening),
    Test(crate::testmode::Listening),
}

impl Session {
    pub fn new(tx: mpsc::UnboundedSender<ServerMsg>) -> Self {
        Self { tx, now: None }
    }

    fn say(&self, d: Dictation) {
        let _ = self.tx.send(ServerMsg::Dictation(d));
    }

    fn tell(&self, id: u32, done: fn(u32) -> Dictation) -> Tell {
        let tx = self.tx.clone();
        Box::new(move |said| {
            let _ = tx.send(ServerMsg::Dictation(match said {
                Said::Heard(text) => Dictation::Heard { id, text },
                Said::Getting(progress) => Dictation::Getting { id, progress },
                Said::Done => done(id),
                Said::Failed(msg) => {
                    tracing::warn!("dictation: {msg}");
                    Dictation::Failed { id, msg }
                }
            }));
        })
    }

    pub fn handle(&mut self, msg: ClientDictate) {
        match msg {
            ClientDictate::Prepare { id, .. } | ClientDictate::Start { id, .. } if !supported() => {
                self.say(Dictation::Failed { id, msg: "This computer can't understand speech.".into() });
            }
            ClientDictate::Prepare { id, language } => {
                let tell = self.tell(id, |id| Dictation::Ready { id });
                if pretend() {
                    return crate::testmode::speech_ready(&language, tell_test(tell));
                }
                engine::prepare(&language, tell);
            }
            ClientDictate::Start { id, language, words } => {
                self.now = None;
                let words: Vec<String> = words.into_iter().take(100).map(|w| w.replace('\n', " ")).collect();
                let tell = self.tell(id, |id| Dictation::Done { id });
                let listening = if pretend() {
                    Listening::Test(crate::testmode::Listening::new(&language, words, tell_test(tell)))
                } else {
                    // Not in here for how it went: `tell` says so.
                    Listening::Real(engine::Listening::start(&language, &words, tell))
                };
                tracing::info!("dictation: listening ({language})");
                self.now = Some((id, 0, listening));
            }
            ClientDictate::Sound { id, pcm } => {
                let Some((_, so_far, listening)) = self.now.as_mut().filter(|n| n.0 == id) else { return };
                let Ok(bytes) = base64::engine::general_purpose::STANDARD.decode(pcm) else { return };
                let samples: Vec<i16> = bytes.chunks_exact(2).take(MOST_AT_ONCE).map(|b| i16::from_le_bytes([b[0], b[1]])).collect();
                *so_far += samples.len();
                if *so_far > MOST {
                    // As if they had let go: what was said still counts.
                    return listening.finish();
                }
                listening.sound(&samples);
            }
            ClientDictate::Finish { id } => {
                if let Some((_, _, listening)) = self.now.as_mut().filter(|n| n.0 == id) {
                    listening.finish();
                }
            }
            ClientDictate::Cancel { id } => {
                self.now.take_if(|n| n.0 == id);
            }
        }
    }
}

/// The stand-in says only what it heard and that it's done.
fn tell_test(mut tell: Tell) -> Box<dyn FnMut(Option<String>) + Send> {
    Box::new(move |text| tell(text.map_or(Said::Done, Said::Heard)))
}

impl Listening {
    fn sound(&mut self, samples: &[i16]) {
        match self {
            Listening::Real(l) => l.sound(samples),
            Listening::Test(l) => l.sound(samples),
        }
    }
    fn finish(&mut self) {
        match self {
            Listening::Real(l) => l.finish(),
            Listening::Test(l) => l.finish(),
        }
    }
}

/// native/speech/speech.swift. Dropped while it listens, it stops, and says so to nobody.
#[cfg(glass_speech)]
mod engine {
    use std::ffi::{CStr, CString, c_char, c_void};
    use std::sync::LazyLock;

    use super::{Said, Tell};

    type Callback = extern "C" fn(*mut c_void, i32, *const c_char, f64);
    unsafe extern "C" {
        fn glass_speech_supported() -> bool;
        fn glass_speech_prepare(language: *const c_char, words: *const c_char, context: *mut c_void, tell: Callback);
        fn glass_speech_start(language: *const c_char, words: *const c_char, context: *mut c_void, tell: Callback) -> *mut c_void;
        fn glass_speech_sound(listening: *mut c_void, samples: *const i16, count: isize);
        fn glass_speech_finish(listening: *mut c_void);
        fn glass_speech_cancel(listening: *mut c_void);
        fn glass_speech_release(listening: *mut c_void);
    }

    pub fn supported() -> bool {
        // SAFETY: takes nothing, and checks the system's version itself.
        static YES: LazyLock<bool> = LazyLock::new(|| unsafe { glass_speech_supported() });
        *YES
    }

    /// `context` is a `Box<Tell>` that's ours until the last call, which is 2 or 3.
    extern "C" fn told(context: *mut c_void, kind: i32, text: *const c_char, progress: f64) {
        // SAFETY: made by `into_raw` below; Swift calls one at a time, and never after the last.
        let tell = unsafe { &mut *context.cast::<Tell>() };
        let text = || unsafe { CStr::from_ptr(text) }.to_string_lossy().into_owned();
        match kind {
            0 => tell(Said::Heard(text())),
            1 => tell(Said::Getting(progress)),
            2 => tell(Said::Done),
            _ => tell(Said::Failed(text())),
        }
        if kind >= 2 {
            // SAFETY: as above: this was the last.
            drop(unsafe { Box::from_raw(context.cast::<Tell>()) });
        }
    }

    fn c(s: &str) -> CString {
        CString::new(s.replace('\0', "")).unwrap_or_default()
    }

    pub fn prepare(language: &str, tell: Tell) {
        // SAFETY: the strings are copied before it returns.
        unsafe { glass_speech_prepare(c(language).as_ptr(), c("").as_ptr(), Box::into_raw(Box::new(tell)).cast(), told) }
    }

    /// Null when it couldn't start (`tell` was told).
    pub struct Listening(*mut c_void);
    // SAFETY: what it points to may be used from any thread.
    unsafe impl Send for Listening {}

    impl Listening {
        pub fn start(language: &str, words: &[String], mut tell: Tell) -> Self {
            let tell: Tell = Box::new(move |said| {
                // Let go of: nobody's waiting.
                if !matches!(&said, Said::Failed(why) if why == "cancelled") {
                    tell(said);
                }
            });
            // SAFETY: the strings are copied before it returns.
            Self(unsafe { glass_speech_start(c(language).as_ptr(), c(&words.join("\n")).as_ptr(), Box::into_raw(Box::new(tell)).cast(), told) })
        }
        pub fn sound(&mut self, samples: &[i16]) {
            if !self.0.is_null() && !samples.is_empty() {
                // SAFETY: alive until dropped; the samples are copied.
                unsafe { glass_speech_sound(self.0, samples.as_ptr(), samples.len() as isize) }
            }
        }
        pub fn finish(&mut self) {
            if !self.0.is_null() {
                // SAFETY: alive until dropped.
                unsafe { glass_speech_finish(self.0) }
            }
        }
    }

    impl Drop for Listening {
        fn drop(&mut self) {
            if !self.0.is_null() {
                // SAFETY: released once, here. (One that has finished already doesn't mind.)
                unsafe {
                    glass_speech_cancel(self.0);
                    glass_speech_release(self.0);
                }
            }
        }
    }
}

#[cfg(not(glass_speech))]
mod engine {
    use super::{Said, Tell};

    pub fn supported() -> bool {
        false
    }
    pub fn prepare(_: &str, mut tell: Tell) {
        tell(Said::Failed("This computer can't understand speech.".into()));
    }
    pub struct Listening;
    impl Listening {
        pub fn start(_: &str, _: &[String], mut tell: Tell) -> Self {
            tell(Said::Failed("This computer can't understand speech.".into()));
            Self
        }
        pub fn sound(&mut self, _: &[i16]) {}
        pub fn finish(&mut self) {}
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn messages() {
        let m: ClientDictate = serde_json::from_str(r#"{"op":"start","id":3,"language":"en-US"}"#).unwrap();
        assert!(matches!(m, ClientDictate::Start { id: 3, words, .. } if words.is_empty()));
        let out = serde_json::to_value(ServerMsg::Dictation(Dictation::Heard { id: 3, text: "Hi".into() })).unwrap();
        assert_eq!(out, serde_json::json!({ "t": "dictation", "state": "heard", "id": 3, "text": "Hi" }));
    }

    /// The real thing, with a voice macOS makes. By hand: it may download a language.
    /// `cargo test -p glass-host speech -- --ignored`
    #[cfg(glass_speech)]
    #[test]
    #[ignore]
    fn understands() {
        if !engine::supported() {
            return;
        }
        let wav = std::env::temp_dir().join(format!("glass-speech-{}.wav", std::process::id()));
        let made = std::process::Command::new("say").args(["--file-format=WAVE", "--data-format=LEI16@16000", "-o"]).arg(&wav).arg("Open the terminal and list the files.").status();
        assert!(made.unwrap().success());
        let sound: Vec<i16> = std::fs::read(&wav).unwrap()[44..].chunks_exact(2).map(|b| i16::from_le_bytes([b[0], b[1]])).collect();
        let _ = std::fs::remove_file(&wav);
        let (tx, rx) = std::sync::mpsc::channel();
        let mut l = engine::Listening::start("en-US", &[], Box::new(move |s| drop(tx.send(s))));
        for part in sound.chunks(1600) {
            l.sound(part);
        }
        l.finish();
        let mut heard = String::new();
        loop {
            match rx.recv_timeout(std::time::Duration::from_secs(60)).unwrap() {
                Said::Heard(t) => heard = t,
                Said::Getting(_) => {}
                Said::Done => break,
                Said::Failed(why) => panic!("{why}"),
            }
        }
        assert!(heard.to_lowercase().contains("open the terminal and list the files"), "{heard}");
        // One that's dropped says nothing more.
        let (tx, rx) = std::sync::mpsc::channel();
        drop(engine::Listening::start("en-US", &[], Box::new(move |s| drop(tx.send(s)))));
        while let Ok(s) = rx.recv_timeout(std::time::Duration::from_secs(20)) {
            assert!(matches!(s, Said::Getting(_)), "{s:?}");
        }
    }
}
