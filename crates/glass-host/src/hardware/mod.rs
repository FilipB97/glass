//! What this computer is made of and what's plugged into it (`hardware`), for its owner: read
//! while someone looks at it, and again when the system says something was connected,
//! disconnected or changed. Nothing runs when nobody looks. Only ever reads: nothing is
//! ejected, reset or written, and nothing needs an administrator.
//!
//! Private: serial numbers, hardware addresses, network names and unique ids are never asked
//! for where there's a choice, are dropped as they're read where there isn't, and are neither
//! sent nor logged.
//!
//! Each system fills in the same facts (`facts.rs`), which say how they're shown and what's
//! wrong. A fact that can't be read for certain is left out.

mod facts;
pub mod fake;
#[cfg(any(target_os = "linux", test))]
mod linux;
#[cfg(any(target_os = "macos", test))]
mod macos;
#[cfg(any(windows, test))]
mod windows;

use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, LazyLock, Mutex, mpsc};
use std::time::{Duration, Instant};

use serde::Serialize;
use tokio::sync::broadcast;

use crate::control::ServerMsg;

/// Everything there is to show. The words are the host's, so a viewer shows what it hasn't
/// heard of too.
#[derive(Serialize, Clone, Debug, Default, PartialEq)]
pub struct Report {
    pub problems: Vec<Problem>,
    pub sections: Vec<Section>,
}

#[derive(Serialize, Clone, Debug, PartialEq)]
pub struct Section {
    pub id: &'static str,
    pub title: &'static str,
    pub items: Vec<Item>,
}

#[derive(Serialize, Clone, Debug, Default, PartialEq)]
pub struct Item {
    /// The same for as long as it's plugged in where it is. Says nothing about which one it is.
    pub id: String,
    /// What it's drawn as: "drive", "usb", "display"… A viewer has a plain one for the rest.
    pub kind: &'static str,
    pub name: String,
    /// The one line about it.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub speed: Option<Speed>,
    /// How full it is, 0..1.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub level: Option<f32>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub facts: Vec<Fact>,
    /// What's plugged into it, or part of it.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub items: Vec<Item>,
    /// It's listed elsewhere too, which tells when it comes and goes.
    #[serde(skip)]
    pub quiet: bool,
}

/// How fast it runs now, and how fast it could: only when that's more, and known for certain.
#[derive(Serialize, Clone, Debug, PartialEq)]
pub struct Speed {
    pub now: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub best: Option<String>,
}

#[derive(Serialize, Clone, Debug, PartialEq)]
pub struct Fact {
    pub name: &'static str,
    pub value: String,
}

/// Something wrong, in a sentence, and what to try.
#[derive(Serialize, Clone, Debug, PartialEq)]
pub struct Problem {
    pub id: String,
    /// The item it's about.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub item: Option<String>,
    /// It may cost data or break; the others only cost speed or room.
    pub bad: bool,
    pub text: String,
    #[serde(rename = "try")]
    pub remedy: String,
}

/// Something was connected (`on`) or disconnected.
#[derive(Serialize, Clone, Debug, PartialEq, Eq, Hash)]
pub struct Change {
    pub name: String,
    pub kind: &'static str,
    pub on: bool,
}

/// What may be different, so that the slow parts are only read again when they are.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
#[cfg_attr(target_os = "linux", allow(dead_code))]
pub(crate) enum What {
    Devices,
    /// A cable or an adapter's speed, a volume, the battery.
    Small,
}

enum Event {
    Changed(What),
    Again,
    Stop,
}

pub fn supported() -> bool {
    crate::testmode::enabled() || cfg!(any(target_os = "macos", target_os = "linux", windows))
}

/// The reports, for every session looking.
static NEWS: LazyLock<broadcast::Sender<(Report, Vec<Change>)>> = LazyLock::new(|| broadcast::channel(4).0);

struct Running {
    watchers: usize,
    events: mpsc::Sender<Event>,
    over: Arc<AtomicBool>,
    last: Arc<Mutex<Option<Report>>>,
}
static RUNNING: Mutex<Option<Running>> = Mutex::new(None);

/// Told by the system's notifications (`watch` of each).
pub(crate) fn changed(what: What) {
    if let Some(r) = &*RUNNING.lock().unwrap_or_else(|e| e.into_inner()) {
        let _ = r.events.send(Event::Changed(what));
    }
}

/// A plug is several devices, and a drive's volumes come a moment after it: wait until it's
/// been quiet this long, but not forever.
const QUIET: Duration = Duration::from_millis(900);
const PATIENCE: Duration = Duration::from_secs(5);

fn run(events: mpsc::Receiver<Event>, over: Arc<AtomicBool>, last: Arc<Mutex<Option<Report>>>) {
    let test = crate::testmode::enabled();
    // Before the first look: what comes in between isn't missed. Until this is dropped.
    let _told = (!test).then(platform::watch);
    let mut reader = platform::Reader::default();
    let mut what = What::Devices;
    let mut asked = false;
    loop {
        let report = if test { fake::read() } else { reader.read(what) };
        if over.load(Ordering::SeqCst) {
            return;
        }
        let changes = {
            let mut last = last.lock().unwrap_or_else(|e| e.into_inner());
            // The same again is only for someone who asked.
            let told = (asked || last.as_ref() != Some(&report)).then(|| last.as_ref().map(|l| changes(l, &report)).unwrap_or_default());
            *last = Some(report.clone());
            told
        };
        if let Some(changes) = changes {
            let _ = NEWS.send((report, changes));
        }
        (what, asked) = (What::Small, false);
        let mut next = events.recv();
        let until = Instant::now() + PATIENCE;
        loop {
            match next {
                Ok(Event::Stop) | Err(_) => return,
                Ok(Event::Again) => (what, asked) = (What::Devices, true),
                Ok(Event::Changed(w)) if w == What::Devices => what = w,
                Ok(Event::Changed(_)) => {}
            }
            // Someone waiting gets what there is.
            let wait = if asked || test { Duration::ZERO } else { QUIET.min(until.saturating_duration_since(Instant::now())) };
            match events.recv_timeout(wait) {
                Ok(e) => next = Ok(e),
                Err(mpsc::RecvTimeoutError::Timeout) => break,
                Err(mpsc::RecvTimeoutError::Disconnected) => return,
            }
        }
    }
}

/// One session's look at the hardware.
pub struct Session {
    owner: bool,
    task: Option<tokio::task::JoinHandle<()>>,
}

impl Session {
    pub fn new(owner: bool) -> Self {
        Self { owner, task: None }
    }

    /// Starts (or, when it's on already, reads everything again) or stops. False: not for a
    /// guest, who is told nothing.
    #[must_use]
    pub fn set(&mut self, on: bool, tx: tokio::sync::mpsc::UnboundedSender<ServerMsg>) -> bool {
        if !self.owner {
            return false;
        }
        if on && supported() { self.start(tx) } else { self.stop() }
        true
    }

    fn start(&mut self, tx: tokio::sync::mpsc::UnboundedSender<ServerMsg>) {
        let mut running = RUNNING.lock().unwrap_or_else(|e| e.into_inner());
        if self.task.is_some() {
            if let Some(r) = &*running {
                let _ = r.events.send(Event::Again);
            }
            return;
        }
        let mut news = NEWS.subscribe();
        let mut first = None;
        match running.as_mut() {
            Some(r) => {
                r.watchers += 1;
                // What there is, at once, and then how it is now.
                first = r.last.lock().unwrap_or_else(|e| e.into_inner()).clone();
                let _ = r.events.send(Event::Again);
            }
            None => {
                let (events, heard) = mpsc::channel();
                let (over, last) = (Arc::new(AtomicBool::new(false)), Arc::new(Mutex::new(None)));
                let (o, l) = (over.clone(), last.clone());
                if let Err(e) = std::thread::Builder::new().name("glass-hardware".into()).spawn(move || run(heard, o, l)) {
                    tracing::warn!("hardware: {e}");
                    return;
                }
                *running = Some(Running { watchers: 1, events, over, last });
                if crate::testmode::enabled() {
                    crate::testmode::record("hardware", serde_json::json!(true));
                }
            }
        }
        self.task = Some(tokio::spawn(async move {
            if let Some(report) = first {
                let _ = tx.send(ServerMsg::Hardware { report, changes: Vec::new() });
            }
            loop {
                match news.recv().await {
                    Ok((report, changes)) => {
                        if tx.send(ServerMsg::Hardware { report, changes }).is_err() {
                            return;
                        }
                    }
                    Err(broadcast::error::RecvError::Lagged(_)) => {}
                    Err(broadcast::error::RecvError::Closed) => return,
                }
            }
        }));
    }

    fn stop(&mut self) {
        let Some(task) = self.task.take() else { return };
        task.abort();
        let mut running = RUNNING.lock().unwrap_or_else(|e| e.into_inner());
        let Some(r) = running.as_mut() else { return };
        r.watchers -= 1;
        if r.watchers == 0 {
            r.over.store(true, Ordering::SeqCst);
            let _ = r.events.send(Event::Stop);
            *running = None;
            if crate::testmode::enabled() {
                crate::testmode::record("hardware", serde_json::json!(false));
            }
        }
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        self.stop();
    }
}

/// What came and went between two reports, each thing once: a dock, not all that's in it.
fn changes(before: &Report, after: &Report) -> Vec<Change> {
    fn walk<'a>(items: &'a [Item], parent: Option<&'a str>, out: &mut HashMap<&'a str, (&'a Item, Option<&'a str>)>) {
        for i in items {
            if !i.quiet {
                out.insert(&i.id, (i, parent));
            }
            walk(&i.items, Some(&i.id), out);
        }
    }
    const PLUGGED: [&str; 5] = ["displays", "drives", "usb", "thunderbolt", "bluetooth"];
    fn of(report: &Report) -> HashMap<&str, (&Item, Option<&str>)> {
        let mut out = HashMap::new();
        for s in report.sections.iter().filter(|s| PLUGGED.contains(&s.id)) {
            walk(&s.items, None, &mut out);
        }
        out
    }
    let (old, new) = (of(before), of(after));
    let mut said = HashSet::new();
    let mut out = Vec::new();
    for (from, to, on) in [(&new, &old, false), (&old, &new, true)] {
        let mut found: Vec<_> = to
            .iter()
            .filter(|(id, (_, parent))| !from.contains_key(*id) && parent.is_none_or(|p| from.contains_key(p) || !to.contains_key(p)))
            .collect();
        found.sort_by_key(|(id, _)| **id);
        for (_, (item, _)) in found {
            let change = Change { name: item.name.clone(), kind: item.kind, on };
            if said.insert(change.clone()) {
                out.push(change);
            }
        }
    }
    out
}

#[cfg(target_os = "linux")]
use linux as platform;
#[cfg(target_os = "macos")]
use macos as platform;
#[cfg(windows)]
use windows as platform;

/// Runs one of the system's own tools and gives what it says, or nothing once it has taken
/// longer than it may.
#[cfg_attr(all(windows, not(test)), allow(dead_code))]
fn tool(command: &mut std::process::Command, limit: Duration) -> Option<String> {
    use std::io::Read;
    use std::process::Stdio;
    let mut child = command.stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::null()).spawn().ok()?;
    let mut out = child.stdout.take()?;
    let (tx, rx) = mpsc::channel();
    std::thread::spawn(move || {
        let mut said = Vec::new();
        let _ = out.read_to_end(&mut said);
        let _ = tx.send(said);
    });
    let said = rx.recv_timeout(limit).ok();
    if said.is_none() {
        tracing::warn!("hardware: {} took too long", command.get_program().to_string_lossy());
        let _ = child.kill();
    }
    let _ = child.wait();
    said.map(|s| String::from_utf8_lossy(&s).into_owned())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn item(id: &str, name: &str, items: Vec<Item>) -> Item {
        Item { id: id.into(), kind: "usb", name: name.into(), items, ..Default::default() }
    }

    fn report(usb: Vec<Item>) -> Report {
        Report { problems: Vec::new(), sections: vec![Section { id: "usb", title: "USB", items: usb }] }
    }

    #[test]
    fn a_dock_comes_and_goes_as_one_thing() {
        let without = report(vec![item("a", "Keyboard", vec![])]);
        let dock = item("d", "Dock", vec![item("d1", "Hub", vec![item("d2", "Drive", vec![])])]);
        let with = report(vec![item("a", "Keyboard", vec![]), dock.clone()]);
        let dock_is = |on| vec![Change { name: "Dock".into(), kind: "usb", on }];
        assert_eq!(changes(&without, &with), dock_is(true));
        assert_eq!(changes(&with, &without), dock_is(false));
        assert_eq!(changes(&with, &with), vec![]);
        // One more thing in the dock is that thing.
        let mut more = dock;
        more.items.push(item("d3", "Camera", vec![]));
        assert_eq!(changes(&with, &report(vec![item("a", "Keyboard", vec![]), more])), vec![Change { name: "Camera".into(), kind: "usb", on: true }]);
    }

    #[test]
    fn a_drive_listed_twice_is_told_once() {
        let mut drive = item("disk4", "Stick", vec![]);
        drive.quiet = true;
        let mut after = report(vec![item("u1", "USB Stick", vec![])]);
        after.sections.push(Section { id: "drives", title: "Drives", items: vec![drive] });
        assert_eq!(changes(&report(vec![]), &after).len(), 1);
    }

    #[tokio::test]
    async fn a_guest_gets_nothing() {
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let mut guest = Session::new(false);
        assert!(!guest.set(true, tx.clone()));
        assert!(guest.task.is_none());
        assert!(RUNNING.lock().unwrap().is_none(), "nothing is read for a guest");
        assert!(!guest.set(false, tx));
        assert!(rx.recv().await.is_none(), "and nothing is sent");
    }

    #[cfg(unix)]
    #[test]
    fn a_tool_that_hangs_is_given_up_on() {
        let from = Instant::now();
        assert_eq!(tool(std::process::Command::new("sleep").arg("20"), Duration::from_millis(200)), None);
        assert!(from.elapsed() < Duration::from_secs(5));
        assert_eq!(tool(std::process::Command::new("echo").arg("hi"), Duration::from_secs(5)).as_deref(), Some("hi\n"));
    }
}
