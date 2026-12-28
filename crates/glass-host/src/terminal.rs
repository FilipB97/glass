//! A shell on the host for the owner, in the viewer (xterm.js), over the control stream.
//! The shell runs in a pseudo-terminal as this user, in the home folder; it ends when the
//! viewer closes it or the session ends. A viewer that comes and goes (a phone) can ask for it
//! to be kept a while after a lost connection, and picks it up where it was.

use std::collections::{HashMap, VecDeque};
use std::fs::File;
use std::io::{Read, Write};
#[cfg(unix)]
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
#[cfg(unix)]
use std::process::{Child, Command, Stdio};
use std::sync::{Arc, LazyLock, Mutex};
use std::time::Duration;

use anyhow::{Context, Result};
use base64::Engine;
use base64::engine::general_purpose::STANDARD as B64;
use serde::{Deserialize, Serialize};
use tokio::sync::mpsc::UnboundedSender;

use crate::control::ServerMsg;

#[cfg(windows)]
mod conpty;
#[cfg(windows)]
use conpty::{Child, login_shell};

#[derive(Debug, Clone, Deserialize)]
#[serde(tag = "op", rename_all = "camelCase")]
pub enum ClientTerm {
    Open {
        cols: u16,
        rows: u16,
        /// The viewer's number for this shell, repeated on what comes from it, so it can tell
        /// an old shell's last words from the new one's. (Older viewers don't send one.)
        #[serde(default)]
        shell: u64,
        /// The viewer's secret name for a shell to keep when the connection is lost: opening
        /// with it again carries on with that shell, if it's still there. (`terminal_keep`)
        #[serde(default)]
        keep: Option<String>,
        /// How many bytes of its output this viewer has already.
        #[serde(default)]
        have: u64,
    },
    /// Keystrokes, base64.
    Input { data: String },
    Resize { cols: u16, rows: u16 },
    Close,
}

#[derive(Debug, Clone, Serialize)]
#[serde(tag = "op", rename_all = "camelCase")]
pub enum ServerTerm {
    /// Output, base64.
    Output {
        data: String,
        #[serde(skip_serializing_if = "is_zero")]
        shell: u64,
    },
    /// To a viewer that wants its shell kept, before anything else: what follows is the
    /// shell's output from byte `from` on. More than it has: the part between is gone.
    Attached { shell: u64, from: u64, new: bool },
    Exit {
        code: Option<i32>,
        #[serde(skip_serializing_if = "is_zero")]
        shell: u64,
    },
}

/// A viewer that didn't number its shell gets the messages it always did.
fn is_zero(n: &u64) -> bool {
    *n == 0
}

/// A pty on Unix, a ConPTY on Windows.
pub const SUPPORTED: bool = true;

/// A login shell on Unix; PowerShell without its banner on Windows.
#[cfg(unix)]
const SHELL_ARGS: &[&str] = &["-l"];
#[cfg(windows)]
const SHELL_ARGS: &[&str] = &["-NoLogo"];

/// Output is sent in pieces of at most this many bytes.
const CHUNK: usize = 16 << 10;
/// How often a shell whose terminal has closed is looked at, until it exits.
const EXIT_CHECK: Duration = Duration::from_millis(20);
/// How long a shell is kept for a viewer that lost its connection.
const KEEP: Duration = Duration::from_secs(10 * 60);
/// How much of a kept shell's output is held for it.
const RECENT: usize = 1 << 20;

/// The shell commands run in: the user's login shell, or PowerShell on Windows.
pub(crate) fn shell_path() -> String {
    login_shell()
}

/// A shell in a pseudo-terminal.
struct Shell {
    master: File,
    child: Arc<Mutex<Child>>,
    /// For resizing, while it's open; closed once the shell exits.
    #[cfg(windows)]
    console: Arc<Mutex<Option<conpty::Console>>>,
}

#[cfg(unix)]
impl Shell {
    fn spawn(program: &str, args: &[&str], cols: u16, rows: u16) -> Result<(Self, File)> {
        let (master, slave) = openpty(cols, rows)?;
        let mut cmd = Command::new(program);
        cmd.args(args)
            .current_dir(crate::home())
            .env("TERM", "xterm-256color")
            .env("COLORTERM", "truecolor")
            .stdin(Stdio::from(slave.try_clone()?))
            .stdout(Stdio::from(slave.try_clone()?))
            .stderr(Stdio::from(slave));
        // Started by the system rather than from a terminal, nothing says what text is written
        // in, and programs would take it for plain ASCII.
        if ["LC_ALL", "LC_CTYPE", "LANG"].iter().all(|k| std::env::var_os(k).is_none_or(|v| v.is_empty())) {
            cmd.env("LANG", if cfg!(target_os = "macos") { "en_US.UTF-8" } else { "C.UTF-8" });
        }
        // A pretend computer's shell says nothing of the person running the tests.
        if crate::testmode::enabled() {
            let home = crate::config_dir();
            let _ = std::fs::create_dir_all(&home);
            cmd.current_dir(&home).env("HOME", &home).env("PS1", "studio:~ $ ").env_remove("ENV").env_remove("HISTFILE");
        }
        // A new session with the pty as its controlling terminal, so job control and
        // Ctrl+C work like in any terminal.
        unsafe {
            use std::os::unix::process::CommandExt;
            cmd.pre_exec(|| {
                // What Glass was started with may ignore some (`glass &` in a script does), and
                // a shell can't take that back: Ctrl+C would do nothing in it.
                for s in [libc::SIGINT, libc::SIGQUIT, libc::SIGHUP, libc::SIGTERM, libc::SIGTSTP, libc::SIGTTIN, libc::SIGTTOU, libc::SIGCHLD] {
                    libc::signal(s, libc::SIG_DFL);
                }
                if libc::setsid() < 0 {
                    return Err(std::io::Error::last_os_error());
                }
                if libc::ioctl(0, libc::TIOCSCTTY as _, 0) < 0 {
                    return Err(std::io::Error::last_os_error());
                }
                Ok(())
            });
        }
        let child = cmd.spawn().with_context(|| format!("start {program}"))?;
        let master = File::from(master);
        let reader = master.try_clone()?;
        Ok((
            Self {
                master,
                child: Arc::new(Mutex::new(child)),
            },
            reader,
        ))
    }

    fn resize(&self, cols: u16, rows: u16) -> Result<()> {
        let ws = winsize(cols, rows);
        if unsafe { libc::ioctl(self.master.as_raw_fd(), libc::TIOCSWINSZ as _, &ws) } < 0 {
            return Err(std::io::Error::last_os_error().into());
        }
        Ok(())
    }
}

impl Shell {
    fn kill(&self) {
        let mut child = self.child.lock().unwrap();
        if matches!(child.try_wait(), Ok(None)) {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

impl Drop for Shell {
    fn drop(&mut self) {
        self.kill();
    }
}

#[cfg(unix)]
fn winsize(cols: u16, rows: u16) -> libc::winsize {
    libc::winsize {
        ws_row: rows.max(1),
        ws_col: cols.max(1),
        ws_xpixel: 0,
        ws_ypixel: 0,
    }
}

#[cfg(unix)]
fn openpty(cols: u16, rows: u16) -> Result<(OwnedFd, OwnedFd)> {
    let (mut master, mut slave) = (0, 0);
    let mut ws = winsize(cols, rows);
    let r = unsafe {
        libc::openpty(
            &mut master,
            &mut slave,
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            &mut ws,
        )
    };
    if r < 0 {
        return Err(std::io::Error::last_os_error()).context("openpty");
    }
    unsafe {
        // The shell gets the slave side as stdio only.
        libc::fcntl(master, libc::F_SETFD, libc::FD_CLOEXEC);
        libc::fcntl(slave, libc::F_SETFD, libc::FD_CLOEXEC);
        Ok((OwnedFd::from_raw_fd(master), OwnedFd::from_raw_fd(slave)))
    }
}

/// The user's login shell.
#[cfg(unix)]
fn login_shell() -> String {
    std::env::var("SHELL")
        .ok()
        .filter(|s| std::path::Path::new(s).exists())
        .or_else(|| {
            ["/bin/zsh", "/bin/bash", "/bin/sh"]
                .into_iter()
                .find(|s| std::path::Path::new(s).exists())
                .map(String::from)
        })
        .unwrap_or_else(|| "/bin/sh".into())
}

/// Where a shell's output goes.
struct Line {
    /// The session listening, and its number for the shell.
    to: Option<(UnboundedSender<ServerMsg>, u64)>,
    /// Counts who has listened, so one that's gone doesn't let go of the next one's shell.
    turn: u64,
    /// Only for a shell that's kept.
    recent: Option<Recent>,
    exited: Option<Option<i32>>,
}

/// The end of what a kept shell said.
struct Recent {
    key: String,
    bytes: VecDeque<u8>,
    /// Everything it ever said, in bytes.
    total: u64,
}

impl Line {
    fn new(out: UnboundedSender<ServerMsg>, shell: u64, keep: Option<String>) -> Self {
        let recent = keep.map(|key| Recent { key, bytes: VecDeque::new(), total: 0 });
        Self { to: Some((out, shell)), turn: 0, recent, exited: None }
    }

    fn output(&mut self, bytes: &[u8]) {
        if let Some(r) = &mut self.recent {
            r.bytes.extend(bytes);
            r.total += bytes.len() as u64;
            let over = r.bytes.len().saturating_sub(RECENT);
            r.bytes.drain(..over);
        }
        if let Some((out, shell)) = &self.to
            && out.send(ServerMsg::Term(ServerTerm::Output { data: B64.encode(bytes), shell: *shell })).is_err()
        {
            self.to = None;
        }
    }

    /// Nobody hears it, and nobody will.
    fn abandoned(&self) -> bool {
        self.recent.is_none() && self.to.as_ref().is_none_or(|(out, _)| out.is_closed())
    }

    /// Another session listens from now on, from what it `have`s already.
    fn attach(&mut self, out: UnboundedSender<ServerMsg>, shell: u64, have: u64) -> u64 {
        self.turn += 1;
        if let Some(r) = &mut self.recent {
            let oldest = r.total - r.bytes.len() as u64;
            let from = if (oldest..=r.total).contains(&have) { have } else { oldest };
            let _ = out.send(ServerMsg::Term(ServerTerm::Attached { shell, from, new: false }));
            for piece in r.bytes.make_contiguous()[(from - oldest) as usize..].chunks(CHUNK) {
                let _ = out.send(ServerMsg::Term(ServerTerm::Output { data: B64.encode(piece), shell }));
            }
        }
        if let Some(code) = self.exited {
            let _ = out.send(ServerMsg::Term(ServerTerm::Exit { code, shell }));
        }
        self.to = Some((out, shell));
        self.turn
    }
}

/// Reads the pty until the shell exits, then reports its exit code.
fn pump(mut reader: File, child: Arc<Mutex<Child>>, line: Arc<Mutex<Line>>) {
    let mut buf = vec![0u8; CHUNK];
    loop {
        match reader.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => {
                let mut line = line.lock().unwrap();
                line.output(&buf[..n]);
                if line.abandoned() {
                    return;
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            // EIO once the shell (the last holder of the slave side) has exited.
            Err(_) => break,
        }
    }
    // A shell can close its terminal and go on running. The lock isn't held while it does:
    // ending that shell (`Drop for Shell`) needs it, on the task reading the viewer's messages.
    let code = loop {
        let status = child.lock().unwrap().try_wait();
        match status {
            Ok(Some(status)) => break status.code(),
            Ok(None) if line.lock().unwrap().abandoned() => return,
            Ok(None) => std::thread::sleep(EXIT_CHECK),
            Err(_) => break None,
        }
    };
    let mut line = line.lock().unwrap();
    line.exited = Some(code);
    let heard = line.to.as_ref().is_some_and(|(out, shell)| out.send(ServerMsg::Term(ServerTerm::Exit { code, shell: *shell })).is_ok());
    let key = line.recent.as_ref().filter(|_| heard).map(|r| r.key.clone());
    drop(line);
    if let Some(key) = key {
        KEPT.lock().unwrap().remove(&key);
    }
}

/// A shell and where its output goes.
struct Running {
    shell: Shell,
    line: Arc<Mutex<Line>>,
}

/// Shells to carry on with, by the name their viewer gave them.
static KEPT: LazyLock<Mutex<HashMap<String, Arc<Running>>>> = LazyLock::new(Default::default);

impl Running {
    /// Ends it, whoever else still holds it.
    fn end(&self) {
        let key = self.line.lock().unwrap().recent.as_ref().map(|r| r.key.clone());
        if let Some(key) = key {
            KEPT.lock().unwrap().remove(&key);
        }
        self.shell.kill();
    }
}

/// One session's shell, if it opened one. Dropping it ends the shell, unless it's to be kept.
#[derive(Default)]
pub struct Session {
    shell: Option<Arc<Running>>,
    turn: u64,
}

impl Session {
    /// Handles one message; output goes to `out`.
    pub fn handle(&mut self, msg: ClientTerm, out: UnboundedSender<ServerMsg>) -> Result<()> {
        match msg {
            ClientTerm::Open { cols, rows, shell: id, keep, have } => {
                // Long enough not to be guessed.
                let keep = keep.filter(|k| (20..=100).contains(&k.len()));
                let kept = keep.as_ref().and_then(|k| KEPT.lock().unwrap().get(k).cloned());
                if let Some(kept) = kept {
                    if !self.shell.as_ref().is_some_and(|s| Arc::ptr_eq(s, &kept)) {
                        self.close();
                    }
                    let _ = kept.shell.resize(cols, rows);
                    let mut line = kept.line.lock().unwrap();
                    self.turn = line.attach(out, id, have);
                    let over = line.exited.is_some();
                    drop(line);
                    if over {
                        kept.end();
                    }
                    self.shell = Some(kept);
                    return Ok(());
                }
                // One shell per session: opening again starts a fresh one.
                self.close();
                // Tests don't run the shell setup of whoever runs them.
                let plain = cfg!(unix) && (cfg!(test) || crate::testmode::enabled());
                let (shell, args) = if plain { ("/bin/sh".into(), &[][..]) } else { (login_shell(), SHELL_ARGS) };
                let (s, reader) = Shell::spawn(&shell, args, cols, rows)?;
                let child = s.child.clone();
                if keep.is_some() {
                    let _ = out.send(ServerMsg::Term(ServerTerm::Attached { shell: id, from: 0, new: true }));
                }
                let line = Arc::new(Mutex::new(Line::new(out, id, keep.clone())));
                let running = Arc::new(Running { shell: s, line: line.clone() });
                if let Some(key) = keep {
                    KEPT.lock().unwrap().insert(key, running.clone());
                }
                std::thread::spawn(move || pump(reader, child, line));
                tracing::info!("terminal: started {shell}");
                (self.shell, self.turn) = (Some(running), 0);
            }
            ClientTerm::Input { data } => {
                let s = self.shell.as_ref().context("no terminal open")?;
                let bytes = B64.decode(data.as_bytes()).context("bad terminal input")?;
                (&s.shell.master).write_all(&bytes)?;
            }
            ClientTerm::Resize { cols, rows } => {
                if let Some(s) = &self.shell {
                    s.shell.resize(cols, rows)?;
                }
            }
            ClientTerm::Close => self.close(),
        }
        Ok(())
    }

    /// Ends the shell, unless another session has taken it over.
    fn close(&mut self) {
        if let Some(s) = self.shell.take()
            && s.line.lock().unwrap().turn == self.turn
        {
            s.end();
        }
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        let Some(s) = self.shell.take() else { return };
        let mut line = s.line.lock().unwrap();
        if line.turn != self.turn {
            return;
        }
        if line.recent.is_none() {
            drop(line);
            return s.end();
        }
        line.to = None;
        line.turn += 1;
        let turn = line.turn;
        drop(line);
        let Ok(rt) = tokio::runtime::Handle::try_current() else { return s.end() };
        let kept = Arc::downgrade(&s);
        rt.spawn(async move {
            tokio::time::sleep(KEEP).await;
            if let Some(s) = kept.upgrade()
                && s.line.lock().unwrap().turn == turn
            {
                tracing::info!("terminal: nobody came back for a shell");
                s.end();
            }
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn line(out: UnboundedSender<ServerMsg>, shell: u64) -> Arc<Mutex<Line>> {
        Arc::new(Mutex::new(Line::new(out, shell, None)))
    }

    fn collect(
        rx: &mut tokio::sync::mpsc::UnboundedReceiver<ServerMsg>,
    ) -> (String, Option<i32>) {
        let mut text = Vec::new();
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
        while std::time::Instant::now() < deadline {
            match rx.try_recv() {
                Ok(ServerMsg::Term(ServerTerm::Output { data, .. })) => {
                    text.extend(B64.decode(data).unwrap())
                }
                Ok(ServerMsg::Term(ServerTerm::Exit { code, .. })) => {
                    return (String::from_utf8_lossy(&text).into_owned(), code);
                }
                Ok(_) => {}
                Err(_) => std::thread::sleep(std::time::Duration::from_millis(10)),
            }
        }
        panic!("no exit; got {:?}", String::from_utf8_lossy(&text));
    }

    #[test]
    #[cfg(unix)]
    fn runs_a_program_in_a_pty() {
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let (shell, reader) = Shell::spawn(
            "/bin/sh",
            &["-c", "stty size; printf glass-ok; exit 3"],
            100,
            30,
        )
        .unwrap();
        let child = shell.child.clone();
        std::thread::spawn(move || pump(reader, child, line(tx, 0)));
        let (text, code) = collect(&mut rx);
        assert!(text.contains("30 100"), "{text:?}");
        assert!(text.contains("glass-ok"), "{text:?}");
        assert_eq!(code, Some(3));
        drop(shell);
    }

    #[test]
    #[cfg(unix)]
    fn input_reaches_the_shell() {
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let (mut shell, reader) = Shell::spawn("/bin/sh", &[], 80, 24).unwrap();
        let child = shell.child.clone();
        std::thread::spawn(move || pump(reader, child, line(tx, 0)));
        shell.resize(120, 40).unwrap();
        shell
            .master
            .write_all(b"stty size; echo done-$((40+2)); exit\n")
            .unwrap();
        let (text, _) = collect(&mut rx);
        assert!(text.contains("40 120"), "{text:?}");
        assert!(text.contains("done-42"), "{text:?}");
    }

    /// What a ConPTY drew, without its escape sequences or any whitespace: it moves the
    /// cursor rather than printing runs of spaces.
    #[cfg(windows)]
    fn plain(text: &str) -> String {
        let mut out = String::new();
        let mut chars = text.chars();
        while let Some(c) = chars.next() {
            match c {
                '\x1b' => match chars.next() {
                    Some('[') => {
                        chars.find(|c| ('@'..='~').contains(c));
                    }
                    Some(']') => {
                        chars.find(|&c| c == '\x07' || c == '\x1b');
                    }
                    _ => {}
                },
                c if c.is_whitespace() => {}
                c => out.push(c),
            }
        }
        out
    }

    #[test]
    #[cfg(windows)]
    fn runs_a_program_in_a_conpty() {
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let (shell, reader) = Shell::spawn(
            "cmd.exe",
            &["/c", "mode con & echo glass-ok & exit 3"],
            100,
            30,
        )
        .unwrap();
        let child = shell.child.clone();
        std::thread::spawn(move || pump(reader, child, line(tx, 0)));
        let (text, code) = collect(&mut rx);
        let text = plain(&text);
        assert!(text.contains("Lines:30"), "{text:?}");
        assert!(text.contains("Columns:100"), "{text:?}");
        assert!(text.contains("glass-ok"), "{text:?}");
        assert_eq!(code, Some(3));
        drop(shell);
    }

    #[test]
    #[cfg(windows)]
    fn input_reaches_the_shell() {
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let (mut shell, reader) = Shell::spawn("cmd.exe", &[], 80, 24).unwrap();
        let child = shell.child.clone();
        std::thread::spawn(move || pump(reader, child, line(tx, 0)));
        shell.resize(120, 40).unwrap();
        // Enter is a carriage return, as a terminal sends it.
        shell
            .master
            .write_all(b"set /a x=40+2\rmode con\recho done-%x%\rexit\r")
            .unwrap();
        let (text, code) = collect(&mut rx);
        let text = plain(&text);
        assert!(text.contains("Lines:40"), "{text:?}");
        assert!(text.contains("Columns:120"), "{text:?}");
        assert!(text.contains("done-42"), "{text:?}");
        assert_eq!(code, Some(0));
    }

    #[test]
    fn messages_parse() {
        let m: ClientTerm = serde_json::from_str(r#"{"op":"open","cols":80,"rows":24}"#).unwrap();
        assert!(matches!(m, ClientTerm::Open { cols: 80, rows: 24, shell: 0, keep: None, have: 0 }), "as older viewers send it");
        let s =
            serde_json::to_string(&ServerMsg::Term(ServerTerm::Exit { code: Some(0), shell: 0 })).unwrap();
        assert_eq!(s, r#"{"t":"term","op":"exit","code":0}"#, "as older viewers read it");
        let m: ClientTerm = serde_json::from_str(r#"{"op":"open","cols":80,"rows":24,"shell":7}"#).unwrap();
        assert!(matches!(m, ClientTerm::Open { shell: 7, .. }));
        let s =
            serde_json::to_string(&ServerMsg::Term(ServerTerm::Exit { code: None, shell: 7 })).unwrap();
        assert_eq!(s, r#"{"t":"term","op":"exit","code":null,"shell":7}"#);
    }

    /// Reads what a numbered shell says until it exits; the number on all of it.
    fn numbers_on(rx: &mut tokio::sync::mpsc::UnboundedReceiver<ServerMsg>) -> Vec<u64> {
        let mut seen = Vec::new();
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
        while std::time::Instant::now() < deadline {
            match rx.try_recv() {
                Ok(ServerMsg::Term(ServerTerm::Output { shell, .. })) => seen.push(shell),
                Ok(ServerMsg::Term(ServerTerm::Exit { shell, .. })) => {
                    seen.push(shell);
                    return seen;
                }
                Ok(_) => {}
                Err(_) => std::thread::sleep(std::time::Duration::from_millis(10)),
            }
        }
        panic!("no exit; got {seen:?}");
    }

    #[test]
    #[cfg(unix)]
    fn each_shell_says_which_it_is() {
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let (shell, reader) = Shell::spawn("/bin/sh", &["-c", "printf hi"], 80, 24).unwrap();
        let child = shell.child.clone();
        std::thread::spawn(move || pump(reader, child, line(tx, 7)));
        let seen = numbers_on(&mut rx);
        assert!(seen.len() >= 2 && seen.iter().all(|&n| n == 7), "{seen:?}");
        drop(shell);
    }

    #[test]
    #[cfg(unix)]
    fn a_shell_that_closed_its_terminal_doesnt_hold_up_ending_it() {
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let (shell, reader) = Shell::spawn("/bin/sh", &["-c", "exec 0<&- 1>&- 2>&-; exec sleep 30"], 80, 24).unwrap();
        let child = shell.child.clone();
        std::thread::spawn(move || pump(reader, child, line(tx, 3)));
        // Long enough for the pump to see its terminal close and start waiting.
        std::thread::sleep(std::time::Duration::from_millis(300));
        let start = std::time::Instant::now();
        drop(shell);
        assert!(start.elapsed() < std::time::Duration::from_secs(5), "{:?}", start.elapsed());
        assert_eq!(numbers_on(&mut rx).last(), Some(&3), "and its exit is still reported");
    }

    #[cfg(unix)]
    fn open(key: &str, shell: u64, have: u64) -> ClientTerm {
        ClientTerm::Open { cols: 80, rows: 24, shell, keep: Some(key.into()), have }
    }

    #[cfg(unix)]
    fn typed(text: &str) -> ClientTerm {
        ClientTerm::Input { data: B64.encode(text) }
    }

    /// What a shell says until it has said `what`; how it was attached, if it says so.
    #[cfg(unix)]
    async fn until(rx: &mut tokio::sync::mpsc::UnboundedReceiver<ServerMsg>, what: &str) -> (String, Option<(u64, bool)>) {
        let (mut text, mut how) = (Vec::new(), None);
        let read = async {
            while !String::from_utf8_lossy(&text).contains(what) {
                match rx.recv().await.expect("still there") {
                    ServerMsg::Term(ServerTerm::Output { data, .. }) => text.extend(B64.decode(data).unwrap()),
                    ServerMsg::Term(ServerTerm::Attached { from, new, .. }) => how = Some((from, new)),
                    _ => {}
                }
            }
        };
        let ok = tokio::time::timeout(Duration::from_secs(10), read).await.is_ok();
        let text = String::from_utf8_lossy(&text).into_owned();
        assert!(ok, "no {what:?} in {text:?}");
        (text, how)
    }

    #[tokio::test]
    #[cfg(unix)]
    async fn a_kept_shell_carries_on_after_a_lost_connection() {
        let key = "a-secret-name-for-this-test";
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let mut first = Session::default();
        first.handle(open(key, 1, 0), tx.clone()).unwrap();
        first.handle(typed("kept=$((40+2)); echo one-$kept\n"), tx).unwrap();
        let (text, how) = until(&mut rx, "one-42").await;
        assert_eq!(how, Some((0, true)));
        let have = text.len() as u64;

        // The next connection can be there before the last one is known to be gone.
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let mut second = Session::default();
        second.handle(open(key, 2, have), tx.clone()).unwrap();
        drop(first);
        second.handle(typed("echo two-$kept\n"), tx).unwrap();
        let (text, how) = until(&mut rx, "two-42").await;
        assert_eq!(how, Some((have, false)));
        assert!(!text.contains("one-42"), "nothing twice: {text:?}");

        // A viewer that lost its own screen hears it all again.
        drop(second);
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let mut third = Session::default();
        third.handle(open(key, 3, 0), tx.clone()).unwrap();
        until(&mut rx, "one-42").await;
        // Ended is ended.
        third.handle(ClientTerm::Close, tx).unwrap();
        assert!(!KEPT.lock().unwrap().contains_key(key));
    }

    #[test]
    fn a_kept_shell_says_when_part_of_it_is_gone() {
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let mut line = Line::new(tx.clone(), 1, Some("k".into()));
        line.output(&vec![b'x'; RECENT]);
        line.output(b"end");
        while rx.try_recv().is_ok() {}
        line.attach(tx, 2, 1);
        assert!(matches!(rx.try_recv(), Ok(ServerMsg::Term(ServerTerm::Attached { shell: 2, from: 3, new: false }))));
    }
}
