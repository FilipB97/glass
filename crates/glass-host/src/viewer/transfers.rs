//! Files on their way, either way: each with a number of its own, so it can be stopped, and
//! kept through a lost connection to carry on in the next one (uploads by their key, downloads
//! by the file browser's path they came from: `FileHeader::resume`, `offset`).

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime};

use anyhow::Result;
use serde_json::{Value, json};
use tokio::io::{AsyncReadExt, AsyncSeekExt, AsyncWriteExt};
use tokio::sync::{Notify, Semaphore, mpsc, watch};

use super::Viewer;
use super::net::{Conn, Rx};

/// Files sent at once; the rest wait their turn.
const AT_ONCE: usize = 3;
const CHUNK: usize = 256 << 10;
const REPORT_EVERY: Duration = Duration::from_millis(250);
/// What a file that isn't all here yet ends with.
const PART: &str = "glassdownload";

/// The connection a transfer goes over.
#[derive(Clone)]
pub struct Link {
    pub conn: Conn,
    /// Control messages, to the computer.
    pub say: mpsc::UnboundedSender<Value>,
    /// Its other end goes when the session does.
    pub over: watch::Receiver<()>,
    /// The computer lets transfers carry on.
    pub resume: bool,
}

impl Link {
    async fn over(&self) {
        let mut over = self.over.clone();
        while over.changed().await.is_ok() {}
    }
}

/// A file to send, as it was when it was chosen.
#[derive(Clone)]
struct Up {
    path: PathBuf,
    /// With the folders it's in, when a folder is sent ("Photos/2024/a.jpg").
    name: String,
    dir: Option<String>,
    key: String,
    size: u64,
    modified: Option<SystemTime>,
}

/// A file that's coming.
#[derive(Clone)]
struct Down {
    name: String,
    fetch: String,
    part: PathBuf,
    got: u64,
    total: u64,
    /// When it was last changed there, if the computer says.
    modified: Option<u64>,
}

#[derive(Clone)]
enum Half {
    Up(Up),
    Down(Down),
}

struct Transfer {
    id: u32,
    stop: Notify,
    /// Cut off, and waiting for the next connection.
    paused: Mutex<Option<Half>>,
}

/// How a transfer's turn on the wire ended.
enum End {
    Done,
    Stopped,
    /// The connection went.
    Cut,
    Failed(anyhow::Error),
}

pub struct Transfers {
    next: AtomicU32,
    all: Mutex<Vec<Arc<Transfer>>>,
    turns: Semaphore,
    /// When one was last stopped here, and what the computer last complained of.
    stopped: Mutex<Option<Instant>>,
    complaint: Mutex<Option<(Instant, String)>>,
}

impl Default for Transfers {
    fn default() -> Self {
        Self { next: AtomicU32::new(1), all: Default::default(), turns: Semaphore::new(AT_ONCE), stopped: Default::default(), complaint: Default::default() }
    }
}

impl Drop for Transfers {
    /// Halves nothing will come for.
    fn drop(&mut self) {
        for t in self.all.get_mut().unwrap().iter() {
            if let Some(Half::Down(d)) = &*t.paused.lock().unwrap() {
                let _ = std::fs::remove_file(&d.part);
            }
        }
    }
}

impl Transfers {
    fn start(&self) -> Arc<Transfer> {
        let t = Arc::new(Transfer { id: self.next.fetch_add(1, Ordering::Relaxed), stop: Notify::new(), paused: Mutex::new(None) });
        self.all.lock().unwrap().push(t.clone());
        t
    }

    fn end(&self, id: u32) {
        self.all.lock().unwrap().retain(|t| t.id != id);
    }

    /// Those waiting for a connection.
    fn paused(&self) -> Vec<(Arc<Transfer>, Half)> {
        self.all.lock().unwrap().iter().filter_map(|t| Some((t.clone(), t.paused.lock().unwrap().clone()?))).collect()
    }

    /// The computer said something went wrong. False when that's only this end having stopped.
    pub fn heard_error(&self, viewer: &Viewer, msg: &str) -> bool {
        let recent = |at: &Option<Instant>| at.is_some_and(|at| at.elapsed() < Duration::from_secs(5));
        if msg.contains("stream stopped") && recent(&self.stopped.lock().unwrap()) {
            return false;
        }
        *self.complaint.lock().unwrap() = Some((Instant::now(), msg.to_string()));
        // The rest of a file that isn't there, or isn't the same any more, won't come.
        for (t, half) in self.paused() {
            if let Half::Down(d) = half
                && msg.contains(&d.fetch)
            {
                let _ = std::fs::remove_file(&d.part);
                self.end(t.id);
                viewer.post(json!({ "t": "_downloadFailed", "id": t.id, "name": d.name, "fetch": d.fetch, "error": msg }));
                return false;
            }
        }
        true
    }

    /// What the computer said about `name` just now.
    fn complaint(&self, name: &str) -> Option<String> {
        self.complaint.lock().unwrap().as_ref().filter(|(at, msg)| at.elapsed() < Duration::from_secs(3) && msg.contains(name)).map(|(_, msg)| msg.clone())
    }
}

/// Stops a transfer, wherever it is. What to tell the computer, if anything: what came of an
/// upload is no use to it.
#[cfg_attr(not(target_os = "ios"), allow(dead_code))]
pub fn stop(viewer: &Viewer, id: u32) -> Option<Value> {
    let all = &viewer.transfers;
    let t = all.all.lock().unwrap().iter().find(|t| t.id == id).cloned()?;
    let half = t.paused.lock().unwrap().take();
    let Some(half) = half else {
        t.stop.notify_one();
        return None;
    };
    all.end(id);
    viewer.post(json!({ "t": "_cancelled", "id": id }));
    match half {
        Half::Up(up) => Some(up.gone()),
        Half::Down(d) => {
            let _ = std::fs::remove_file(&d.part);
            None
        }
    }
}

/// A new connection: what the last one cut off carries on.
pub fn carry_on(viewer: &Viewer, link: &Link) {
    for (t, half) in viewer.transfers.paused() {
        match half {
            Half::Up(up) if link.resume => {
                let mut ask = json!({ "t": "uploadStatus", "key": up.key, "name": up.name });
                if let Some(dir) = &up.dir {
                    ask["dir"] = dir.as_str().into();
                }
                let _ = link.say.send(ask);
            }
            Half::Down(d) if link.resume => {
                let _ = link.say.send(json!({ "t": "filesFetch", "path": d.fetch, "offset": d.got }));
            }
            half => fail(viewer, &t, &half, "the connection was lost"),
        }
    }
}

/// `uploadStatus`: how much of a cut-off upload is there.
pub fn upload_status(viewer: &Arc<Viewer>, link: &Link, msg: &Value) {
    let found = viewer.transfers.paused().into_iter().find_map(|(t, half)| match half {
        Half::Up(up) if msg["key"] == up.key.as_str() => Some((t, up)),
        _ => None,
    });
    let Some((t, mut up)) = found else { return };
    *t.paused.lock().unwrap() = None;
    let mut have = msg["have"].as_u64().unwrap_or(0);
    // Changed here meanwhile: the two halves wouldn't be one file.
    let now = std::fs::metadata(&up.path).ok();
    if have > up.size || now.as_ref().is_some_and(|m| m.len() != up.size || m.modified().ok() != up.modified) {
        let _ = link.say.send(up.gone());
        have = 0;
        up.key = key();
        if let Some(m) = now {
            (up.size, up.modified) = (m.len(), m.modified().ok());
        }
    }
    let (viewer, link) = (viewer.clone(), link.clone());
    tokio::spawn(async move { send_one(&viewer, &link, &t, up, have).await });
}

fn fail(viewer: &Viewer, t: &Transfer, half: &Half, why: &str) {
    viewer.transfers.end(t.id);
    match half {
        Half::Up(up) => viewer.post(json!({ "t": "_uploadFailed", "id": t.id, "name": up.shown(), "error": why })),
        Half::Down(d) => {
            let _ = std::fs::remove_file(&d.part);
            viewer.post(json!({ "t": "_downloadFailed", "id": t.id, "name": d.name, "fetch": d.fetch, "error": why }));
        }
    }
}

// ---- To the computer ----

impl Up {
    fn shown(&self) -> &str {
        self.name.rsplit('/').next().unwrap_or(&self.name)
    }

    fn progress(&self, id: u32, done: u64) -> Value {
        json!({ "t": "_progress", "id": id, "name": self.shown(), "done": done, "total": self.size, "dir": "up" })
    }

    /// Has the computer throw away what it has of this.
    fn gone(&self) -> Value {
        let mut v = json!({ "t": "uploadCancel", "key": self.key, "name": self.name });
        if let Some(dir) = &self.dir {
            v["dir"] = dir.as_str().into();
        }
        v
    }
}

fn key() -> String {
    let mut raw = [0u8; 12];
    let _ = crate::control::getrandom(&mut raw);
    raw.iter().map(|b| format!("{b:02x}")).collect()
}

/// Sends a file, or a folder's files in their folders.
pub async fn send(link: Link, viewer: Arc<Viewer>, path: PathBuf, dir: Option<String>) {
    let found = tokio::task::spawn_blocking(move || collect(&path).map_err(|e| (path, e))).await;
    let files = match found {
        Ok(Ok(files)) => files,
        Ok(Err((path, e))) => {
            let name = path.file_name().map(|n| n.to_string_lossy().into_owned());
            return viewer.post(json!({ "t": "_uploadFailed", "name": name, "error": plain(&e.into()) }));
        }
        Err(_) => return,
    };
    // All of them are said to be on their way before the first one is.
    let mut waiting = Vec::new();
    for (path, name, meta) in files {
        let up = Up { path, name, dir: dir.clone(), key: key(), size: meta.len(), modified: meta.modified().ok() };
        let t = viewer.transfers.start();
        viewer.post(up.progress(t.id, 0));
        waiting.push((t, up));
    }
    for (t, up) in waiting {
        send_one(&viewer, &link, &t, up, 0).await;
    }
}

type Found = (PathBuf, String, std::fs::Metadata);

/// The files at `path`, and what each is called there. In a folder, hidden files (`.DS_Store`)
/// and links (which may lead anywhere, or round and round) stay here.
fn collect(path: &Path) -> std::io::Result<Vec<Found>> {
    fn walk(dir: &Path, name: &str, out: &mut Vec<Found>) -> std::io::Result<()> {
        let mut entries: Vec<_> = std::fs::read_dir(dir)?.collect::<std::io::Result<_>>()?;
        entries.sort_by_key(|e| e.file_name());
        for e in entries {
            let own = e.file_name().to_string_lossy().into_owned();
            let kind = e.file_type()?;
            if own.starts_with('.') || kind.is_symlink() {
                continue;
            }
            let name = format!("{name}/{own}");
            if kind.is_dir() {
                walk(&e.path(), &name, out)?;
            } else if kind.is_file() {
                out.push((e.path(), name, e.metadata()?));
            }
        }
        Ok(())
    }
    let name = path.file_name().map_or_else(|| "file".into(), |n| n.to_string_lossy().into_owned());
    let meta = std::fs::metadata(path)?;
    let mut out = Vec::new();
    if meta.is_dir() {
        walk(path, &name, &mut out)?;
    } else {
        out.push((path.to_path_buf(), name, meta));
    }
    Ok(out)
}

async fn send_one(viewer: &Arc<Viewer>, link: &Link, t: &Arc<Transfer>, up: Up, offset: u64) {
    let end = tokio::select! {
        biased;
        _ = t.stop.notified() => End::Stopped,
        _ = link.over() => End::Cut,
        r = write(viewer, link, t.id, &up, offset) => match r {
            Ok(()) => End::Done,
            Err(e) => why(link, t, e).await,
        },
    };
    match end {
        End::Done => {
            viewer.transfers.end(t.id);
            viewer.post(up.progress(t.id, up.size));
        }
        End::Stopped => {
            viewer.transfers.end(t.id);
            if link.resume {
                let _ = link.say.send(up.gone());
            }
            viewer.post(json!({ "t": "_cancelled", "id": t.id }));
        }
        End::Cut if link.resume => {
            let mut v = up.progress(t.id, offset);
            v["paused"] = true.into();
            v["done"] = Value::Null;
            *t.paused.lock().unwrap() = Some(Half::Up(up));
            viewer.post(v);
        }
        End::Cut => fail(viewer, t, &Half::Up(up), "the connection was lost"),
        End::Failed(e) => {
            let why = viewer.transfers.complaint(up.shown()).unwrap_or_else(|| plain(&e));
            fail(viewer, t, &Half::Up(up), &why)
        }
    }
}

/// Whether it failed or the connection did (which can take a moment to show).
async fn why(link: &Link, t: &Transfer, e: anyhow::Error) -> End {
    tokio::select! {
        biased;
        _ = t.stop.notified() => End::Stopped,
        _ = link.over() => End::Cut,
        _ = tokio::time::sleep(Duration::from_secs(1)) => End::Failed(e),
    }
}

async fn write(viewer: &Viewer, link: &Link, id: u32, up: &Up, offset: u64) -> Result<()> {
    let _turn = viewer.transfers.turns.acquire().await?;
    let mut file = tokio::fs::File::open(&up.path).await?;
    file.seek(std::io::SeekFrom::Start(offset)).await?;
    let mut header = json!({ "name": up.name, "size": up.size - offset });
    if let Some(dir) = &up.dir {
        header["dir"] = dir.as_str().into();
    }
    if link.resume {
        header["resume"] = up.key.as_str().into();
        header["offset"] = offset.into();
    }
    let header = serde_json::to_vec(&header)?;
    let mut s = Closing(Some(link.conn.open_uni().await?));
    let mut prefix = vec![crate::control::STREAM_FILE];
    prefix.extend_from_slice(&(header.len() as u32).to_le_bytes());
    prefix.extend_from_slice(&header);
    let out = s.0.as_mut().unwrap();
    out.write_all(&prefix).await?;
    let mut buf = vec![0u8; CHUNK];
    let mut sent = offset;
    let mut last = Instant::now();
    // Not more than was promised, even if it's being written to.
    while sent < up.size {
        let want = CHUNK.min((up.size - sent) as usize);
        let n = file.read(&mut buf[..want]).await?;
        anyhow::ensure!(n > 0, "it changed while it was being sent");
        out.write_all(&buf[..n]).await?;
        sent += n as u64;
        // (All of it isn't said until the computer has it.)
        if sent < up.size && last.elapsed() > REPORT_EVERY {
            last = Instant::now();
            viewer.post(up.progress(id, sent));
        }
    }
    out.finish().await?;
    s.0 = None;
    Ok(())
}

/// A stream given up on halfway is closed, not left open.
struct Closing(Option<super::net::Tx>);
impl Drop for Closing {
    fn drop(&mut self) {
        if let Some(s) = self.0.take() {
            s.give_up();
        }
    }
}

// ---- From the computer ----

impl Down {
    fn progress(&self, id: u32, streamed: bool) -> Value {
        json!({ "t": "_progress", "id": id, "name": self.name, "done": self.got, "total": if streamed { Value::Null } else { self.total.into() }, "dir": "down", "fetch": self.fetch })
    }
}

/// Where files from the other computer go: this computer's Downloads.
fn folder() -> PathBuf {
    // A phone: this app's own folder; the app moves it on to where people look.
    #[cfg(any(target_os = "android", target_os = "ios"))]
    return crate::config_dir().join("received");
    // (`GLASS_VIEWER_DOWNLOADS`: elsewhere, for the self-test.)
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    std::env::var_os("GLASS_VIEWER_DOWNLOADS")
        .map(PathBuf::from)
        .unwrap_or_else(|| std::env::var_os(if cfg!(windows) { "USERPROFILE" } else { "HOME" }).map(PathBuf::from).unwrap_or_default().join("Downloads"))
}

/// What a file sent as `name` may be called here: one plain name, never hidden, and with room
/// for what a part of it is called.
fn clean(name: &str) -> String {
    let odd = |c: char| matches!(c, '/' | '\\' | '\0') || cfg!(windows) && matches!(c, ':' | '*' | '?' | '"' | '<' | '>' | '|');
    let name: String = name.chars().map(|c| if odd(c) { '_' } else { c }).collect();
    let name = name.trim_start_matches('.').trim();
    if name.is_empty() {
        return "file".into();
    }
    let (stem, ext) = split(name);
    let ext = if ext.len() > 40 { "" } else { ext };
    let mut end = stem.len().min(200);
    while !stem.is_char_boundary(end) {
        end -= 1;
    }
    format!("{}{ext}", &stem[..end])
}

/// "a.txt" as "a" and ".txt".
fn split(name: &str) -> (&str, &str) {
    match name.rfind('.') {
        Some(i) if i > 0 => name.split_at(i),
        _ => (name, ""),
    }
}

/// "a.txt", then "a 2.txt", and so on.
fn names(name: &str) -> impl Iterator<Item = String> + '_ {
    let (stem, ext) = split(name);
    std::iter::once(name.to_string()).chain((2..).map(move |i| format!("{stem} {i}{ext}")))
}

/// A new file for what's coming, that nothing else is writing to.
fn new_part(dir: &Path, name: &str) -> std::io::Result<PathBuf> {
    std::fs::create_dir_all(dir)?;
    for name in names(name) {
        let part = dir.join(format!("{name}.{PART}"));
        if dir.join(&name).exists() {
            continue;
        }
        match std::fs::File::create_new(&part) {
            Ok(_) => return Ok(part),
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(e),
        }
    }
    unreachable!()
}

/// It's all here: under its own name, or one like it that's free. Never over another file.
fn finish(part: &Path, dir: &Path, name: &str) -> std::io::Result<PathBuf> {
    static ONE: Mutex<()> = Mutex::new(());
    let _one = ONE.lock().unwrap();
    let to = names(name).map(|n| dir.join(n)).find(|p| p.symlink_metadata().is_err()).unwrap();
    std::fs::rename(part, &to)?;
    Ok(to)
}

/// Whether a zip made as it was sent is whole: it ends with the zip's own end.
async fn whole_zip(file: &mut tokio::fs::File, len: u64) -> bool {
    let mut tail = [0u8; 4];
    len >= 22 && file.seek(std::io::SeekFrom::Start(len - 22)).await.is_ok() && file.read_exact(&mut tail).await.is_ok() && tail == *b"PK\x05\x06"
}

/// A stream with a file on it, its header read.
pub async fn receive(link: &Link, viewer: &Arc<Viewer>, mut r: Rx, header: &Value) -> Result<()> {
    let n = |k: &str| header[k].as_u64().unwrap_or(0);
    let name = header["name"].as_str().unwrap_or("file").to_string();
    let fetch = header["fetch"].as_str().unwrap_or_default().to_string();
    let streamed = header["streamed"].as_bool().unwrap_or(false);
    let (offset, size) = (n("offset"), n("size"));
    let modified = header["modified"].as_u64();
    let cut_off = viewer.transfers.paused().into_iter().find_map(|(t, half)| match half {
        Half::Down(d) if !fetch.is_empty() && d.fetch == fetch && (offset == 0 || d.got == offset) => Some((t, d)),
        _ => None,
    });
    let (t, mut d) = match cut_off {
        Some((t, d)) if offset > 0 => {
            if d.total != offset + size || d.modified.is_some() && d.modified != modified {
                // Not the file it was: the two halves wouldn't be one. From the start, then.
                r.give_up();
                *viewer.transfers.stopped.lock().unwrap() = Some(Instant::now());
                let _ = tokio::fs::remove_file(&d.part).await;
                *t.paused.lock().unwrap() = Some(Half::Down(Down { got: 0, ..d }));
                let _ = link.say.send(json!({ "t": "filesFetch", "path": fetch }));
                return Ok(());
            }
            (t, d)
        }
        None if offset > 0 => {
            r.give_up();
            anyhow::bail!("{name}: the rest of something that isn't here");
        }
        // Asked for again from the start, or new.
        again => {
            let t = match again {
                Some((t, d)) => {
                    let _ = tokio::fs::remove_file(&d.part).await;
                    t
                }
                None => viewer.transfers.start(),
            };
            (t, Down { name, fetch, part: PathBuf::new(), got: 0, total: size, modified })
        }
    };
    *t.paused.lock().unwrap() = None;
    let mut file = None;
    let end = match open(&mut d).await {
        Err(e) => End::Failed(e.into()),
        Ok(f) => {
            let f = file.insert(f);
            viewer.post(d.progress(t.id, streamed));
            let end = tokio::select! {
                biased;
                _ = t.stop.notified() => End::Stopped,
                _ = link.over() => End::Cut,
                pulled = pull(&mut r, f, &mut d, viewer, t.id, streamed) => match pulled {
                    Ok(()) => End::Done,
                    Err(e) => why(link, &t, e).await,
                },
            };
            // What was written is there, before anything counts on it.
            match f.flush().await {
                Err(e) if matches!(end, End::Done | End::Cut) => End::Failed(e.into()),
                _ => end,
            }
        }
    };
    drop(file);
    match end {
        End::Done => {
            let (part, name) = (d.part.clone(), clean(&d.name));
            match tokio::task::spawn_blocking(move || finish(&part, &folder(), &name)).await? {
                Ok(path) => {
                    viewer.transfers.end(t.id);
                    viewer.post(json!({ "t": "_file", "id": t.id, "name": d.name, "path": path.to_string_lossy(), "size": d.got, "fetch": d.fetch }));
                }
                Err(e) => fail(viewer, &t, &Half::Down(d), &plain(&e.into())),
            }
        }
        End::Stopped => {
            r.give_up();
            *viewer.transfers.stopped.lock().unwrap() = Some(Instant::now());
            viewer.transfers.end(t.id);
            let _ = tokio::fs::remove_file(&d.part).await;
            viewer.post(json!({ "t": "_cancelled", "id": t.id }));
        }
        // A folder is zipped as it comes: there's no asking for the rest of one.
        End::Cut if link.resume && !streamed && !d.fetch.is_empty() => {
            let mut v = d.progress(t.id, streamed);
            v["paused"] = true.into();
            *t.paused.lock().unwrap() = Some(Half::Down(d));
            viewer.post(v);
        }
        End::Cut => fail(viewer, &t, &Half::Down(d), "the connection was lost"),
        End::Failed(e) => {
            r.give_up();
            tracing::warn!("viewer: {}: {e:#}", d.name);
            *viewer.transfers.stopped.lock().unwrap() = Some(Instant::now());
            fail(viewer, &t, &Half::Down(d), &plain(&e));
        }
    }
    Ok(())
}

/// The part to write on to: a new one, or the one there is, up to where it's known to be good.
async fn open(d: &mut Down) -> std::io::Result<tokio::fs::File> {
    if d.got > 0 {
        let mut f = tokio::fs::OpenOptions::new().read(true).write(true).open(&d.part).await?;
        f.set_len(d.got).await?;
        f.seek(std::io::SeekFrom::End(0)).await?;
        return Ok(f);
    }
    let name = clean(&d.name);
    d.part = tokio::task::spawn_blocking(move || new_part(&folder(), &name)).await.map_err(std::io::Error::other)??;
    tokio::fs::OpenOptions::new().read(true).write(true).open(&d.part).await
}

async fn pull(r: &mut Rx, file: &mut tokio::fs::File, d: &mut Down, viewer: &Viewer, id: u32, streamed: bool) -> Result<()> {
    let mut buf = vec![0u8; CHUNK];
    let mut last = Instant::now();
    while let Some(n) = r.read(&mut buf).await? {
        file.write_all(&buf[..n]).await?;
        d.got += n as u64;
        if last.elapsed() > REPORT_EVERY {
            last = Instant::now();
            viewer.post(d.progress(id, streamed));
        }
    }
    file.flush().await?;
    if streamed {
        anyhow::ensure!(whole_zip(file, d.got).await, "it was cut short");
    } else {
        anyhow::ensure!(d.got == d.total, "it was cut short");
    }
    Ok(())
}

/// What went wrong, for the person.
fn plain(e: &anyhow::Error) -> String {
    use std::io::ErrorKind;
    use wtransport::error::StreamWriteError;
    match e.downcast_ref::<std::io::Error>().map(|e| e.kind()) {
        Some(ErrorKind::StorageFull | ErrorKind::QuotaExceeded) => return "there isn’t enough room".into(),
        Some(ErrorKind::NotFound) => return "it isn’t there any more".into(),
        Some(ErrorKind::PermissionDenied) => return "it isn’t allowed".into(),
        _ => {}
    }
    match e.downcast_ref::<StreamWriteError>() {
        Some(StreamWriteError::Stopped(_)) => "the computer couldn’t take it".into(),
        Some(_) => "the connection was lost".into(),
        None => format!("{e:#}"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tmp() -> PathBuf {
        let d = std::env::temp_dir().join(format!("glass-transfers-{}", key()));
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn a_name_from_there_is_one_plain_name_here() {
        assert_eq!(clean("Report.pdf"), "Report.pdf");
        assert_eq!(clean("../../etc/passwd"), "_.._etc_passwd");
        assert_eq!(clean(".zshrc"), "zshrc");
        assert_eq!(clean("..."), "file");
        assert_eq!(clean(""), "file");
        let long = clean(&format!("{}.pdf", "é".repeat(150)));
        assert!(long.len() <= 204 && long.ends_with(".pdf"), "{long}");
    }

    #[test]
    fn nothing_here_is_written_over() {
        let d = tmp();
        std::fs::write(d.join("a.txt"), b"mine").unwrap();
        // Two of the same name at once.
        let (one, two) = (new_part(&d, "a.txt").unwrap(), new_part(&d, "a.txt").unwrap());
        assert_ne!(one, two);
        std::fs::write(&one, b"1").unwrap();
        std::fs::write(&two, b"2").unwrap();
        assert_eq!(finish(&one, &d, "a.txt").unwrap(), d.join("a 2.txt"));
        assert_eq!(finish(&two, &d, "a.txt").unwrap(), d.join("a 3.txt"));
        assert_eq!(std::fs::read(d.join("a.txt")).unwrap(), b"mine");
        assert_eq!(std::fs::read(d.join("a 3.txt")).unwrap(), b"2");
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    #[cfg(unix)]
    fn a_folder_keeps_its_folders_and_leaves_links_and_hidden_files() {
        let d = tmp();
        let trip = d.join("Trip");
        std::fs::create_dir_all(trip.join("Day 1")).unwrap();
        std::fs::write(trip.join("Day 1/a.jpg"), b"a").unwrap();
        std::fs::write(trip.join("notes.txt"), b"n").unwrap();
        std::fs::write(trip.join(".DS_Store"), b"x").unwrap();
        std::os::unix::fs::symlink(&trip, trip.join("again")).unwrap();
        let names: Vec<String> = collect(&trip).unwrap().into_iter().map(|f| f.1).collect();
        assert_eq!(names, ["Trip/Day 1/a.jpg", "Trip/notes.txt"]);
        assert_eq!(collect(&trip.join("notes.txt")).unwrap()[0].1, "notes.txt");
        assert!(collect(&d.join("gone")).is_err());
        let _ = std::fs::remove_dir_all(&d);
    }
}
