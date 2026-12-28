//! What the Swift app calls (`ios/Glass/Native/glass.h`, `Native.swift`). Anything with a shape
//! goes over as JSON; sessions go by number, so one that's gone is just not found. The same
//! calls as the Android app's (`crates/glass-android/src/jni_api.rs`).
//!
//! Strings in are borrowed UTF-8; strings out belong to the app, which gives them back to
//! `glass_free`.

use std::collections::HashMap;
use std::ffi::{CStr, CString, c_char, c_void};
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;

use anyhow::Result;
use glass_proto::InputEvent;
use serde_json::{Value, json};
use tokio::runtime::Runtime;

use crate::screen::OnPicture;
use crate::viewer::{Session, Status, Target, keys, saved};
use crate::{device, signin};

type Text = *const c_char;
type Given = *mut c_char;

static SESSIONS: Mutex<Option<HashMap<i64, Arc<Session>>>> = Mutex::new(None);
/// A sign-in waiting for the browser.
static SIGN_IN: Mutex<Option<Arc<signin::SignIn>>> = Mutex::new(None);

fn runtime() -> &'static Runtime {
    static RT: OnceLock<Runtime> = OnceLock::new();
    RT.get_or_init(|| tokio::runtime::Builder::new_multi_thread().worker_threads(2).thread_name("glass").enable_all().build().expect("threads"))
}

fn session(id: i64) -> Option<Arc<Session>> {
    SESSIONS.lock().unwrap().as_ref()?.get(&id).cloned()
}

fn text(s: Text) -> String {
    if s.is_null() {
        return String::new();
    }
    // SAFETY: the app passes NUL-terminated strings that outlive the call.
    unsafe { CStr::from_ptr(s) }.to_string_lossy().into_owned()
}

fn give(s: impl Into<Vec<u8>>) -> Given {
    CString::new(s).map(CString::into_raw).unwrap_or(std::ptr::null_mut())
}

/// Gives back a string from any of these.
#[unsafe(no_mangle)]
extern "C" fn glass_free(s: Given) {
    if !s.is_null() {
        // SAFETY: it came from `give`, once.
        drop(unsafe { CString::from_raw(s) });
    }
}

/// `{"ok": …}` or `{"error": "why"}`.
fn answer(r: Result<Value>) -> Given {
    let v = match r {
        Ok(v) => json!({ "ok": v }),
        Err(e) => {
            tracing::warn!("{e:#}");
            json!({ "error": format!("{e:#}") })
        }
    };
    give(v.to_string())
}

fn target_json(t: &Target) -> Value {
    json!({ "name": t.name, "dns": t.dns, "token": t.token, "link": t.link, "remote": t.remote, "at": t.at, "typed": t.typed })
}

fn target_from(v: &Value) -> Option<Target> {
    let s = |k: &str| v[k].as_str().filter(|s| !s.is_empty()).map(str::to_string);
    Some(Target {
        name: s("name")?,
        dns: s("dns")?,
        is_self: false,
        token: s("token"),
        link: s("link"),
        remote: serde_json::from_value(v["remote"].clone()).ok().flatten(),
        at: s("at").and_then(|a| a.parse().ok()),
        typed: s("typed"),
    })
}

/// Once, before anything else: the app's own folder, what this device is called, and the
/// website accounts and remote access go through.
#[unsafe(no_mangle)]
extern "C" fn glass_init(dir: Text, name: Text, base: Text) {
    static ONCE: std::sync::Once = std::sync::Once::new();
    let device = device::Device { dir: text(dir).into(), name: text(name), base: text(base) };
    ONCE.call_once(|| {
        let _ = tracing_subscriber::fmt().with_ansi(false).with_writer(std::io::stderr).with_max_level(tracing::Level::INFO).try_init();
        let _ = rustls::crypto::ring::default_provider().install_default();
        device::set(device);
    });
}

#[unsafe(no_mangle)]
extern "C" fn glass_screen_hz(hz: f32) {
    device::set_screen_hz(hz);
}

// ---- Computers ----

/// A link, a name or an address, as the computer it leads to. Blocking: an address is asked
/// who's there.
#[unsafe(no_mangle)]
extern "C" fn glass_resolve(what: Text) -> Given {
    let what = text(what);
    let r = Target::from_url(&what).ok_or_else(|| anyhow::anyhow!("That doesn't look like a Glass link or an address.")).and_then(Target::settle).map(|t| target_json(&t));
    answer(r)
}

/// The tailnet computers a Glass host (`https://mac.tailnet.ts.net`) knows of. Blocking.
#[unsafe(no_mangle)]
extern "C" fn glass_machines(dns: Text) -> Given {
    let dns = text(dns);
    let r = (|| -> Result<Value> {
        let base = crate::viewer::glass_at(&dns)?;
        let agent = ureq::Agent::config_builder().timeout_global(Some(Duration::from_secs(8))).build().new_agent();
        let v: Value = agent.get(format!("{base}/machines.json")).call()?.body_mut().read_json()?;
        Ok(v["machines"].clone())
    })();
    answer(r)
}

/// Whether Glass answers at a tailnet name. Blocking, briefly.
#[unsafe(no_mangle)]
extern "C" fn glass_is_glass(dns: Text) -> bool {
    let dns = text(dns);
    crate::viewer::glass_at(&dns).is_ok()
}

/// Computers opened before by an address, with where each answers right now. Blocking.
#[unsafe(no_mangle)]
extern "C" fn glass_saved() -> Given {
    let all = saved::all();
    // Each may take a while to not answer: asked all at once.
    let list: Vec<Value> = std::thread::scope(|s| {
        let asked: Vec<_> = all.iter().map(|c| s.spawn(move || crate::viewer::reach(c))).collect();
        all.iter()
            .zip(asked)
            .map(|(c, at)| json!({ "id": c.id, "name": c.name, "os": c.os, "dns": c.url, "at": at.join().ok().flatten(), "last": c.last }))
            .collect()
    });
    give(Value::from(list).to_string())
}

/// A computer's screen as it is now and how it's doing, without opening it: `{hash, jpeg, stats}`
/// (base64; null when it's the one `have` names, or `have` is null), or null when it has none
/// for this device. Blocking.
#[unsafe(no_mangle)]
extern "C" fn glass_peek(target: Text, have: Text) -> Given {
    let have = (!have.is_null()).then(|| text(have));
    let r = serde_json::from_str(&text(target))
        .ok()
        .as_ref()
        .and_then(target_from)
        .ok_or_else(|| anyhow::anyhow!("That isn't a computer."))
        .and_then(|t| runtime().block_on(crate::viewer::peek(&t, have.as_deref())));
    answer(r)
}

/// Forgets a computer opened by an address, and the way in it gave this device.
#[unsafe(no_mangle)]
extern "C" fn glass_forget(id: Text, dns: Text) {
    let (id, dns) = (text(id), text(dns));
    saved::forget(&id);
    crate::viewer::prefs::update(&dns, |m| (m.pass, m.token) = (None, None));
}

/// The id a computer on the account announces itself by on its own network.
#[unsafe(no_mangle)]
extern "C" fn glass_nearby_id(key: Text) -> Given {
    let id = crate::wire::nearby_id(&text(key));
    give(id)
}

// ---- The account ----

/// Starts signing in: the page to open, where the passkey is. Blocking.
#[unsafe(no_mangle)]
extern "C" fn glass_sign_in() -> Given {
    let r = signin::sign_in().map(|s| {
        let url = s.url.clone();
        *SIGN_IN.lock().unwrap() = Some(Arc::new(s));
        json!({ "url": url })
    });
    answer(r)
}

/// Whether the browser has said yes. Blocking.
#[unsafe(no_mangle)]
extern "C" fn glass_sign_in_done() -> Given {
    let waiting = SIGN_IN.lock().unwrap().clone();
    let r = match waiting {
        Some(s) => s.poll().map(Value::from),
        None => Err(anyhow::anyhow!("Press Sign in again.")),
    };
    if !matches!(r, Ok(Value::Bool(false))) {
        *SIGN_IN.lock().unwrap() = None;
    }
    answer(r)
}

/// What to ask the passkey to sign in, without a browser. Blocking.
#[unsafe(no_mangle)]
extern "C" fn glass_passkey_options() -> Given {
    let r = signin::passkey_options();
    answer(r)
}

/// Signs in with what the passkey answered. Blocking.
#[unsafe(no_mangle)]
extern "C" fn glass_passkey_sign_in(passkey: Text) -> Given {
    let passkey = text(passkey);
    let r = serde_json::from_str(&passkey).map_err(Into::into).and_then(|a| signin::with_passkey(&a)).map(|()| Value::Null);
    answer(r)
}

/// Deletes the account, with what its passkey answered. Blocking.
#[unsafe(no_mangle)]
extern "C" fn glass_delete_account(passkey: Text) -> Given {
    let passkey = text(passkey);
    let r = serde_json::from_str(&passkey).map_err(Into::into).and_then(|a| signin::delete_account(&a)).map(|()| Value::Null);
    answer(r)
}

/// What to ask the passkey to open the computer a session is waiting for: `{cmd, options}`.
#[unsafe(no_mangle)]
extern "C" fn glass_open_options(id: i64) -> Given {
    let r = session(id)
        .and_then(|s| s.viewer.passkey_open())
        .ok_or_else(|| anyhow::anyhow!("It isn't waiting for a passkey."))
        .and_then(|(host, hash)| signin::open_command(&host, &hash))
        .map(|(cmd, options)| json!({ "cmd": cmd, "options": options }));
    answer(r)
}

/// Opens it with what the passkey answered. Blocking.
#[unsafe(no_mangle)]
extern "C" fn glass_open_with(id: i64, cmd: Text, passkey: Text) -> Given {
    let (cmd, passkey) = (text(cmd), text(passkey));
    let r = (|| {
        let (host, _) = session(id).and_then(|s| s.viewer.passkey_open()).ok_or_else(|| anyhow::anyhow!("It isn't waiting for a passkey."))?;
        signin::open_computer(&host, &cmd, &serde_json::from_str(&passkey)?)?;
        Ok(Value::Null)
    })();
    answer(r)
}

#[unsafe(no_mangle)]
extern "C" fn glass_signed_in() -> bool {
    signin::signed_in()
}

/// The account's computers, or null when not signed in. Blocking.
#[unsafe(no_mangle)]
extern "C" fn glass_account_computers() -> Given {
    let r = signin::computers().map(|list| match list {
        Some(list) => list.iter().map(|c| json!({ "id": c.id, "key": c.key, "name": c.name, "online": c.online })).collect(),
        None => Value::Null,
    });
    answer(r)
}

/// Blocking.
#[unsafe(no_mangle)]
extern "C" fn glass_sign_out() {
    signin::sign_out();
}

// ---- A session ----

/// Connects to a computer (as `resolve` gives it). Returns the session's number, 0 if that
/// isn't a computer.
#[unsafe(no_mangle)]
extern "C" fn glass_open(target: Text, sound: bool) -> i64 {
    static NEXT: std::sync::atomic::AtomicI64 = std::sync::atomic::AtomicI64::new(1);
    let Some(target) = serde_json::from_str(&text(target)).ok().as_ref().and_then(target_from) else { return 0 };
    let session = Session::start(runtime().handle(), target);
    session.viewer.audio_on.store(sound, Ordering::Relaxed);
    let id = NEXT.fetch_add(1, Ordering::Relaxed);
    SESSIONS.lock().unwrap().get_or_insert_default().insert(id, Arc::new(session));
    id
}

#[unsafe(no_mangle)]
extern "C" fn glass_close(id: i64) {
    let gone = SESSIONS.lock().unwrap().as_mut().and_then(|all| all.remove(&id));
    if let Some(s) = gone {
        ports_closed(id, &s);
        s.viewer.screen.set(None);
        // Whoever waits for news of it lets go of it too, which ends the connection.
        s.viewer.wake();
    }
}

/// Waits for news of a session (a second at most) and says how it is; null once it's closed.
#[unsafe(no_mangle)]
extern "C" fn glass_next(id: i64) -> Given {
    let Some(s) = session(id) else { return std::ptr::null_mut() };
    let _ = runtime().block_on(async { tokio::time::timeout(Duration::from_millis(500), s.viewer.changed()).await });
    if session(id).is_none() {
        return std::ptr::null_mut();
    }
    let v = &s.viewer;
    let (status, msg) = match v.status() {
        Status::Connecting(m) => ("connecting", m),
        Status::Live => ("live", String::new()),
        Status::Refused(m) => ("refused", m),
    };
    let live = v.live.lock().unwrap().clone();
    let welcome = v.welcome().unwrap_or_default();
    // The rest are for the session's tools, as they came: each reads its own (Tools.swift).
    let (inbox, tools): (Vec<Value>, Vec<Value>) = v.take_inbox().into_iter().partition(|m| matches!(m["t"].as_str(), Some("clipboard" | "textFocus" | "caret" | "notice" | "chat" | "error" | "cursor" | "device" | "lock" | "unlockSetup" | "_file" | "_error" | "_progress" | "_uploadFailed" | "_downloadFailed" | "_cancelled")));
    let tools: Vec<Value> = tools.iter().map(|m| json!({ "t": m["t"], "json": m.to_string() })).collect();
    let news = json!({
        "status": status,
        "msg": msg,
        "needsToken": v.needs_token.load(Ordering::Relaxed),
        "passkey": v.passkey_url.lock().unwrap().take().map(|url| json!({ "url": url, "origins": v.passkey_origins() })),
        "confirm": device::take_ask(),
        "os": welcome["host_os"],
        "computer": welcome["computer"],
        "input": welcome["perms"]["input"] != false,
        "gestures": welcome["features"]["gestures"] == true,
        "unlock": welcome["features"]["unlock"] == true,
        "width": live.width,
        "height": live.height,
        "picture": v.screen.drawn.load(Ordering::Relaxed),
        "stats": { "fps": live.fps.round(), "ms": live.latency_ms.round(), "rtt": live.rtt_ms.round(), "mbps": live.mbps, "codec": live.codec },
        "displays": v.displays().iter().map(|d| json!({ "id": d["id"], "name": d["name"], "width": d["width"], "height": d["height"], "x": d["x"], "y": d["y"], "main": d["main"], "builtin": d["builtin"] })).collect::<Vec<_>>(),
        "streams": v.streams().iter().map(|s| json!({ "id": s.display, "width": s.width, "height": s.height, "x": s.x, "y": s.y, "pointsWidth": s.points_width, "pointsHeight": s.points_height })).collect::<Vec<_>>(),
        "inbox": inbox,
        "tools": tools,
        "welcome": json!({ "session": welcome["session"], "guest": welcome["guest"], "perms": welcome["perms"], "features": welcome["features"] }).to_string(),
    });
    give(news.to_string())
}

#[unsafe(no_mangle)]
extern "C" fn glass_confirmed(yes: bool) {
    device::answer(yes);
}

/// Where to show pictures, or null: once this returns, the one before is called no more.
#[unsafe(no_mangle)]
extern "C" fn glass_show(id: i64, call: Option<OnPicture>, context: *mut c_void) {
    let Some(s) = session(id) else { return };
    // Nothing is sent that couldn't be shown; turned on again, it starts with a whole picture.
    if call.is_none() {
        s.control(json!({ "t": "video", "on": false }));
    }
    s.viewer.screen.set(call.map(|c| (c, context)));
    if call.is_some() {
        s.control(json!({ "t": "video", "on": true }));
    }
}

/// The computer's pointer, as last heard.
#[repr(C)]
struct Cursor {
    x: f32,
    y: f32,
    shape: u32,
    /// `glass_proto`'s CURSOR_VISIBLE, CURSOR_BAKED.
    flags: u8,
    /// Which of the streamed displays it's on.
    stream: u8,
}

/// Where the computer's pointer is; false when it hasn't said.
#[unsafe(no_mangle)]
extern "C" fn glass_cursor(id: i64, out: *mut Cursor) -> bool {
    let Some(c) = session(id).and_then(|s| s.viewer.cursor()) else { return false };
    if out.is_null() {
        return false;
    }
    // SAFETY: the app passes room for one.
    unsafe { out.write(Cursor { x: c.x, y: c.y, shape: c.shape, flags: c.flags, stream: c.stream }) };
    true
}

/// Sends a file to the computer's Downloads. News of it comes as `_progress` and `_uploadFailed`.
#[unsafe(no_mangle)]
extern "C" fn glass_send_file(id: i64, path: Text) {
    if let Some(s) = session(id) {
        s.send_file(text(path).into(), None);
    }
}

/// Puts an image on the computer's clipboard and pastes it there.
#[unsafe(no_mangle)]
extern "C" fn glass_paste_image(id: i64, mime: Text, bytes: *const u8, len: usize) {
    let Some(s) = session(id) else { return };
    if bytes.is_null() || len == 0 || len > crate::clip::MAX_IMAGE {
        return;
    }
    // SAFETY: the app passes that many bytes, for the length of the call.
    let bytes = unsafe { std::slice::from_raw_parts(bytes, len) }.to_vec();
    s.clipboard_image(text(mime), bytes, String::new(), true);
}

/// A control message, as JSON.
#[unsafe(no_mangle)]
extern "C" fn glass_control(id: i64, msg: Text) {
    let msg = text(msg);
    if let (Some(s), Ok(v)) = (session(id), serde_json::from_str::<Value>(&msg)) {
        s.control(v);
    }
}

#[unsafe(no_mangle)]
extern "C" fn glass_sound(id: i64, on: bool) {
    if let Some(s) = session(id) {
        s.audio(on);
    }
}

/// The pointer: 0 moves it to `a`,`b` (0..1 of the picture), 1 and 2 press and let go of
/// `button`, 3 scrolls by `a`,`b`, 4 moves it by `a`,`b`.
#[unsafe(no_mangle)]
extern "C" fn glass_pointer(id: i64, kind: i32, button: i32, a: f32, b: f32) {
    let Some(s) = session(id) else { return };
    let button = button as u8;
    s.input(match kind {
        0 => InputEvent::MouseMove { x: a.clamp(0.0, 1.0), y: b.clamp(0.0, 1.0), stream: 0 },
        1 => InputEvent::MouseDown { button },
        2 => InputEvent::MouseUp { button },
        3 => InputEvent::Scroll { dx: a, dy: b },
        4 => InputEvent::MouseMoveBy { dx: a, dy: b },
        _ => return,
    });
}

/// A trackpad's gesture (`glass_proto::GESTURE_*`), for computers that take them.
#[unsafe(no_mangle)]
extern "C" fn glass_gesture(id: i64, kind: i32, phase: i32, value: f32) {
    let Some(s) = session(id) else { return };
    s.input(InputEvent::Gesture { kind: kind as u8, phase: phase as u8, value });
}

/// A key (macOS virtual keycode, as on the wire).
#[unsafe(no_mangle)]
extern "C" fn glass_key(id: i64, keycode: i32, down: bool) {
    let (Some(s), Ok(keycode)) = (session(id), u16::try_from(keycode)) else { return };
    s.input(if down { InputEvent::KeyDown { keycode } } else { InputEvent::KeyUp { keycode } });
}

/// Types text. On a Mac as it is, whatever its keyboard: keys would go through its layout,
/// or be composed into something else by its input method (Pinyin, say). With keys held
/// (`chord`) and on other computers, key by key where every character has one.
#[unsafe(no_mangle)]
extern "C" fn glass_type(id: i64, what: Text, chord: bool) {
    let what = text(what);
    let Some(s) = session(id) else { return };
    let mac = s.viewer.welcome().is_some_and(|w| w["host_os"] == "macos");
    // Return and Tab do things rather than write.
    if mac && !chord && !what.contains(['\n', '\t']) {
        return s.text(&what);
    }
    let Some(typed) = what.chars().map(keys::for_char).collect::<Option<Vec<_>>>() else {
        return s.text(&what);
    };
    for (keycode, shift) in typed {
        if shift {
            s.input(InputEvent::KeyDown { keycode: keys::SHIFT });
        }
        s.input(InputEvent::KeyDown { keycode });
        s.input(InputEvent::KeyUp { keycode });
        if shift {
            s.input(InputEvent::KeyUp { keycode: keys::SHIFT });
        }
    }
}

// ---- Notifications ----

/// The key a computer opened at an address proves itself with there; null when it has none.
#[unsafe(no_mangle)]
extern "C" fn glass_proof(dns: Text) -> Given {
    let known = saved::by_url(&text(dns));
    known.map_or(std::ptr::null_mut(), |c| give(c.key))
}

/// Answers a notification: `act` is `{key, what, id, yes}`, `proof` as above. False: too late.
/// Blocking.
#[unsafe(no_mangle)]
extern "C" fn glass_act(target: Text, act: Text, proof: Text) -> Given {
    let proof = Some(text(proof)).filter(|p| !p.is_empty());
    let r = (|| {
        let target = serde_json::from_str(&text(target)).ok().as_ref().and_then(target_from).ok_or_else(|| anyhow::anyhow!("That isn't a computer."))?;
        let act = serde_json::from_str(&text(act))?;
        runtime().block_on(crate::viewer::act(&target, &act, proof.as_deref())).map(Value::from)
    })();
    answer(r)
}

// ---- Pencil, drawing and games ----

/// The pen, for the `glass_pointer` calls that follow: whether it's near (or touching), and as
/// what. Tilt in degrees toward +x and +y, `twist` how far it's rolled (0..359).
#[unsafe(no_mangle)]
extern "C" fn glass_pen(id: i64, near: bool, eraser: bool, pressure: f32, tilt_x: i8, tilt_y: i8, twist: f32) {
    let Some(s) = session(id) else { return };
    s.input(InputEvent::Pen { near, eraser, pressure, tilt_x, tilt_y, twist });
}

/// A game controller, in the web's standard layout: `kind` 0 a button (0..1), 1 a stick's way
/// (-1..1), 2 here (1) or gone (0).
#[unsafe(no_mangle)]
extern "C" fn glass_gamepad(id: i64, pad: i32, kind: i32, index: i32, value: f32) {
    let Some(s) = session(id) else { return };
    s.input(InputEvent::Gamepad { pad: pad as u8, kind: kind as u8, index: index as u16, value });
}

// ---- Files and the clipboard ----

/// Sends a file (or a folder's files) into one of the computer's folders, by its path from the
/// home folder. Only for its owner.
#[unsafe(no_mangle)]
extern "C" fn glass_send_file_to(id: i64, path: Text, dir: Text) {
    if let Some(s) = session(id) {
        s.send_file(text(path).into(), Some(text(dir)));
    }
}

/// Stops a file on its way, by the number its `_progress` has.
#[unsafe(no_mangle)]
extern "C" fn glass_stop_file(id: i64, file: u32) {
    if let Some(s) = session(id) {
        s.stop_file(file);
    }
}

/// Connects anew: the connection has probably been cut. Files on their way carry on.
#[unsafe(no_mangle)]
extern "C" fn glass_again(id: i64) {
    if let Some(s) = session(id) {
        s.again();
    }
}

/// The picture that came from the computer's clipboard (`_clipboardImage`), lent to `take` for
/// as long as the call lasts. False when there's none.
#[unsafe(no_mangle)]
extern "C" fn glass_clipboard_image(id: i64, take: extern "C" fn(*mut c_void, *const u8, usize), context: *mut c_void) -> bool {
    let Some((_, bytes)) = session(id).and_then(|s| s.viewer.take_clip_image()) else { return false };
    take(context, bytes.as_ptr(), bytes.len());
    true
}

// ---- Sound ----

/// This device's microphone: one packet (`AUDIO_FRAMES_PER_PACKET` samples, mono at 48 kHz).
/// The app says when it's on (`mic`, `voice`) with control messages.
#[unsafe(no_mangle)]
extern "C" fn glass_mic(id: i64, seq: u32, samples: *const i16, count: usize) {
    static CLOCK: OnceLock<std::time::Instant> = OnceLock::new();
    let Some(s) = session(id) else { return };
    if samples.is_null() || count != glass_proto::AUDIO_FRAMES_PER_PACKET {
        return;
    }
    // SAFETY: the app passes that many samples, for the length of the call.
    let samples = unsafe { std::slice::from_raw_parts(samples, count) };
    let at = CLOCK.get_or_init(std::time::Instant::now).elapsed().as_micros() as u64;
    // Laid out as the computer's own sound is, but for its kind.
    let mut p = glass_proto::audio_packet(seq, at, 1, samples);
    p[0] = glass_proto::KIND_MIC;
    s.mic_sound(p);
}

// ---- Displays ----

/// Moves the pointer to `x`,`y` (0..1) of one of the streamed displays.
#[unsafe(no_mangle)]
extern "C" fn glass_move(id: i64, stream: i32, x: f32, y: f32) {
    let (Some(s), Ok(stream)) = (session(id), u8::try_from(stream)) else { return };
    s.input(InputEvent::MouseMove { x: x.clamp(0.0, 1.0), y: y.clamp(0.0, 1.0), stream });
}

/// Sharp text: which exact picture of a stream is on top of its video now (0: none).
/// Asked for each time this screen draws.
#[unsafe(no_mangle)]
extern "C" fn glass_sharp_now(id: i64, stream: i32) -> u64 {
    session(id).map_or(0, |s| s.viewer.lossless().iter().filter(|(l, on)| *on && l.stream as i32 == stream).map(|(l, _)| l.capture_us).max().unwrap_or(0))
}

/// That picture's parts, in drawing order. Those newer than `have` come with their PNG.
#[unsafe(no_mangle)]
extern "C" fn glass_sharp(id: i64, stream: i32, have: u64) -> Given {
    use base64::Engine;
    let Some(s) = session(id) else { return std::ptr::null_mut() };
    let parts: Vec<Value> = s
        .viewer
        .lossless()
        .iter()
        .filter(|(l, on)| *on && l.stream as i32 == stream && l.fw > 0 && l.fh > 0)
        .map(|(l, _)| {
            let png = (l.capture_us > have).then(|| base64::engine::general_purpose::STANDARD.encode(&*l.png));
            json!({ "at": l.capture_us, "x": l.x, "y": l.y, "w": l.w, "h": l.h, "fw": l.fw, "fh": l.fh, "png": png })
        })
        .collect();
    give(Value::from(parts).to_string())
}

// ---- Dictation ----

/// Writes text as it is (emoji, accents, any layout): never as keys, so never as shortcuts.
#[unsafe(no_mangle)]
extern "C" fn glass_text(id: i64, what: Text) {
    if let Some(s) = session(id) {
        s.text(&text(what));
    }
}

// ---- The computer: waking one, signing in with a company account, its console ----

fn with_target(target: Text, f: impl FnOnce(&Target) -> Result<Value>) -> Given {
    let t = serde_json::from_str(&text(target)).ok().as_ref().and_then(target_from);
    answer(t.ok_or_else(|| anyhow::anyhow!("That isn't a computer.")).and_then(|t| f(&t)))
}

/// The network addresses a computer can be woken by later. Blocking, like all of these.
#[unsafe(no_mangle)]
extern "C" fn glass_macs(target: Text) -> Given {
    with_target(target, |t| crate::viewer::site::macs(t).map(Value::from))
}

/// Has the computer `by` wake the one with these network addresses (separated by commas).
#[unsafe(no_mangle)]
extern "C" fn glass_wake(by: Text, macs: Text) -> Given {
    let macs: Vec<String> = text(macs).split(',').filter(|m| !m.is_empty()).map(str::to_string).collect();
    with_target(by, |t| crate::viewer::site::wake(runtime(), t, &macs).map(|()| Value::Null))
}

/// The company sign-ins a computer takes: `{sso, ldap, why}`.
#[unsafe(no_mangle)]
extern "C" fn glass_company(target: Text) -> Given {
    with_target(target, crate::viewer::site::ways)
}

/// `{url, verifier}`: the page to sign in on, and what `glass_sso_finish` wants with its code.
#[unsafe(no_mangle)]
extern "C" fn glass_sso_start(target: Text) -> Given {
    with_target(target, crate::viewer::site::sso_start)
}

#[unsafe(no_mangle)]
extern "C" fn glass_sso_finish(target: Text, code: Text, verifier: Text) -> Given {
    let (code, verifier) = (text(code), text(verifier));
    with_target(target, |t| crate::viewer::site::sso_finish(t, &code, &verifier).map(|()| Value::Null))
}

#[unsafe(no_mangle)]
extern "C" fn glass_directory(target: Text, user: Text, password: Text) -> Given {
    let (user, password) = (text(user), text(password));
    with_target(target, |t| crate::viewer::site::directory(t, &user, &password).map(|()| Value::Null))
}

/// `{url, cookie: {name, value} | null}`.
#[unsafe(no_mangle)]
extern "C" fn glass_console(target: Text) -> Given {
    with_target(target, crate::viewer::site::console)
}

// ---- The terminal, and the computer's web ports ----

/// What a shell said; `kind` says which of these mean something.
#[repr(C)]
struct Said {
    /// 0 nothing yet, 1 output, 2 attached to a kept shell, 3 it exited.
    kind: i32,
    /// The app's number for the shell.
    shell: u64,
    /// Output: bytes missing before these. Attached: where the output starts. Exited: the
    /// code, or -1.
    value: i64,
    /// Attached: it's a new one.
    fresh: bool,
    /// Output, for `glass_shell_free`.
    bytes: *mut u8,
    len: usize,
}

/// Waits for what the session's shell says next (half a minute at most). False once the
/// session is closed. Blocking.
#[unsafe(no_mangle)]
extern "C" fn glass_shell_next(id: i64, out: *mut Said) -> bool {
    use crate::viewer::shell::News;
    let Some(s) = session(id).filter(|_| !out.is_null()) else { return false };
    let viewer = s.viewer.clone();
    // Not held while it waits: it would keep the connection open.
    drop(s);
    let news = runtime().block_on(viewer.shell.next(Duration::from_secs(30)));
    let mut said = Said { kind: 0, shell: 0, value: 0, fresh: false, bytes: std::ptr::null_mut(), len: 0 };
    match news {
        Some(News::Output { shell, bytes, skipped }) => {
            let bytes = bytes.into_boxed_slice();
            (said.kind, said.shell, said.value, said.len) = (1, shell, skipped as i64, bytes.len());
            said.bytes = Box::into_raw(bytes).cast();
        }
        Some(News::Attached { shell, from, new }) => (said.kind, said.shell, said.value, said.fresh) = (2, shell, from as i64, new),
        Some(News::Exit { shell, code }) => (said.kind, said.shell, said.value) = (3, shell, code.unwrap_or(-1).into()),
        None => {}
    }
    // SAFETY: the app passes room for one.
    unsafe { out.write(said) };
    session(id).is_some() || said_something(out)
}

fn said_something(out: *mut Said) -> bool {
    // SAFETY: just written.
    unsafe { (*out).kind != 0 }
}

#[unsafe(no_mangle)]
extern "C" fn glass_shell_free(bytes: *mut u8, len: usize) {
    if !bytes.is_null() {
        // SAFETY: it came from `glass_shell_next`, once, with that length.
        drop(unsafe { Box::from_raw(std::ptr::slice_from_raw_parts_mut(bytes, len)) });
    }
}

/// Ports here that lead to ones there, by session and port.
static PORTS: Mutex<Option<HashMap<(i64, u16), crate::viewer::tunnel::Forward>>> = Mutex::new(None);

/// A web port of the computer, as a page to open on this device: `{url, local}`. Through the
/// session, from a port here (`local`, or the same number, if they're free) that only this
/// device can reach; else from the computer's own web server, for ports its owner listed.
/// Blocking.
#[unsafe(no_mangle)]
extern "C" fn glass_port_open(id: i64, port: u16, local: u16) -> Given {
    let r = (|| -> Result<Value> {
        let s = session(id).ok_or_else(|| anyhow::anyhow!("It isn't connected right now."))?;
        let features = s.viewer.welcome().unwrap_or_default()["features"].take();
        if features["tunnels"] != true {
            anyhow::ensure!(features["forward_ports"].as_array().is_some_and(|p| p.iter().any(|p| *p == port)), "This computer doesn't open that port.");
            let base = crate::viewer::glass_at(&s.target.dns)?;
            // Its token opens everything there.
            anyhow::ensure!(s.target.token.is_none() || crate::viewer::site::private(&s.target, &base), "This address isn't encrypted. Connect over Tailscale to open its web ports.");
            let url = match &s.target.token {
                // As the web viewer does: it takes the token once and gives a cookie.
                Some(t) => format!("{base}/fwd/auth?t={}&to=/fwd/{port}/", t.bytes().map(|b| if b.is_ascii_alphanumeric() { (b as char).to_string() } else { format!("%{b:02X}") }).collect::<String>()),
                None => format!("{base}/fwd/{port}/"),
            };
            return Ok(json!({ "url": url, "local": 0 }));
        }
        let before = PORTS.lock().unwrap().get_or_insert_default().remove(&(id, port));
        runtime().block_on(async {
            if let Some(f) = before {
                f.close().await;
            }
            s.answers(port).await?;
            let mut forward = None;
            // The same number keeps a page's links to itself working.
            for here in [local, port, 0] {
                if (here == 0 || here >= 1024) && let Ok(f) = s.forward(here, None, port).await {
                    forward = Some(f);
                    break;
                }
            }
            let forward = forward.ok_or_else(|| anyhow::anyhow!("No port is free on this device."))?;
            let here = forward.addr.port();
            let mut all = PORTS.lock().unwrap();
            // Closed meanwhile: nobody would close this one.
            anyhow::ensure!(session(id).is_some(), "It isn't connected right now.");
            all.get_or_insert_default().insert((id, port), forward);
            Ok(json!({ "url": format!("http://localhost:{here}/"), "local": here }))
        })
    })();
    answer(r)
}

#[unsafe(no_mangle)]
extern "C" fn glass_port_close(id: i64, port: u16) {
    PORTS.lock().unwrap().get_or_insert_default().remove(&(id, port));
}

/// Its ports go with a session, and whoever waits for its shell stops.
fn ports_closed(id: i64, s: &Session) {
    PORTS.lock().unwrap().get_or_insert_default().retain(|(of, _), _| *of != id);
    s.end_tunnels();
    s.viewer.shell.end();
}
