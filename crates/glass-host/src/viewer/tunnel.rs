//! The viewer's end of a TCP tunnel (see `crate::tunnel`): a port on this computer that
//! reaches one on, or near, the other. `glass tunnel`.

use std::net::SocketAddr;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use anyhow::{Context, Result};
use base64::Engine;
use base64::engine::general_purpose::STANDARD as B64;
use serde_json::json;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::sync::mpsc;

use crate::tunnel::ServerTunnel;

#[cfg(not(target_os = "ios"))]
use super::Status;
use super::{Session, Viewer};

/// What the other side said about one tunnel.
pub(super) type Inbox = mpsc::UnboundedSender<ServerTunnel>;

impl Viewer {
    /// A tunnel message from the host, to its connection here.
    pub(super) fn tunnel_msg(&self, msg: &serde_json::Value) {
        let Ok(t) = serde_json::from_value::<ServerTunnel>(msg.clone()) else { return };
        let id = match &t {
            ServerTunnel::Opened { id } | ServerTunnel::Data { id, .. } | ServerTunnel::Closed { id, .. } => *id,
        };
        let mut open = self.tunnels.lock().unwrap();
        if let Some(tx) = open.get(&id) {
            let _ = tx.send(t);
        }
        if matches!(msg["op"].as_str(), Some("closed")) {
            open.remove(&id);
        }
    }

    /// A new session: the host's ends of the old one's tunnels are gone.
    pub(super) fn tunnels_lost(&self) {
        self.tunnels.lock().unwrap().clear();
    }
}

static NEXT: AtomicU64 = AtomicU64::new(1);

/// A port here that leads to one there, for as long as this lives. It keeps the session
/// open: let go of it first.
pub struct Forward {
    pub addr: SocketAddr,
    task: tokio::task::JoinHandle<()>,
}

impl Forward {
    /// Stops listening; once this returns the port is free again.
    #[cfg(target_os = "ios")]
    pub async fn close(mut self) {
        self.task.abort();
        let _ = (&mut self.task).await;
    }
}

impl Drop for Forward {
    fn drop(&mut self) {
        self.task.abort();
    }
}

impl Session {
    /// Whether something answers on `port` of the other computer: a tunnel to it, opened and
    /// closed again.
    #[cfg(target_os = "ios")]
    pub async fn answers(&self, port: u16) -> Result<()> {
        let id = NEXT.fetch_add(1, Ordering::Relaxed);
        let (in_tx, mut in_rx) = mpsc::unbounded_channel();
        self.viewer.tunnels.lock().unwrap().insert(id, in_tx);
        self.control(json!({ "t": "tunnel", "op": "open", "id": id, "port": port }));
        let said = tokio::time::timeout(Duration::from_secs(12), in_rx.recv()).await;
        self.viewer.tunnels.lock().unwrap().remove(&id);
        self.control(json!({ "t": "tunnel", "op": "close", "id": id }));
        match said {
            Ok(Some(ServerTunnel::Opened { .. })) => Ok(()),
            Ok(Some(ServerTunnel::Closed { error: Some(e), .. })) => Err(anyhow::Error::msg(e)),
            _ => Err(anyhow::anyhow!("The other computer didn't open the tunnel.")),
        }
    }

    /// Lets go of what's still going through tunnels: the session is over.
    #[cfg(target_os = "ios")]
    pub fn end_tunnels(&self) {
        self.viewer.tunnels_lost();
    }

    /// Listens on `local` (0: any free port) on this computer, and carries each connection
    /// made to it to `port` on the other computer (or on `host`, an address it can reach).
    pub async fn forward(&self, local: u16, host: Option<String>, port: u16) -> Result<Forward> {
        let listener = tokio::net::TcpListener::bind(("127.0.0.1", local)).await.with_context(|| format!("port {local} here"))?;
        let addr = listener.local_addr()?;
        let (tx, viewer) = (self.tx.clone(), self.viewer.clone());
        let task = tokio::spawn(async move {
            // They hold on to the session, so they go when this does.
            let mut pipes = tokio::task::JoinSet::new();
            loop {
                let sock = tokio::select! {
                    // The session is over: so is the port.
                    _ = tx.closed() => return,
                    Some(_) = pipes.join_next() => continue,
                    s = listener.accept() => match s {
                        Ok((sock, _)) => sock,
                        Err(_) => return,
                    },
                };
                let id = NEXT.fetch_add(1, Ordering::Relaxed);
                let (in_tx, in_rx) = mpsc::unbounded_channel();
                viewer.tunnels.lock().unwrap().insert(id, in_tx);
                let control = {
                    let tx = tx.clone();
                    move |v: serde_json::Value| {
                        let _ = tx.send(super::net::Out::Control(v));
                    }
                };
                control(json!({ "t": "tunnel", "op": "open", "id": id, "port": port, "host": host }));
                pipes.spawn(pipe(id, sock, in_rx, control, viewer.clone()));
            }
        });
        Ok(Forward { addr, task })
    }
}

/// A tunnel that's open; it closes at both ends however this one goes.
struct Open<F: Fn(serde_json::Value)> {
    id: u64,
    control: F,
    viewer: Arc<Viewer>,
}

impl<F: Fn(serde_json::Value)> Drop for Open<F> {
    fn drop(&mut self) {
        // Not there any more: the other side closed it.
        if self.viewer.tunnels.lock().unwrap().remove(&self.id).is_some() {
            (self.control)(json!({ "t": "tunnel", "op": "close", "id": self.id }));
        }
    }
}

async fn pipe(id: u64, sock: tokio::net::TcpStream, mut rx: mpsc::UnboundedReceiver<ServerTunnel>, control: impl Fn(serde_json::Value), viewer: Arc<Viewer>) {
    let open = Open { id, control, viewer };
    let control = &open.control;
    let opened = tokio::time::timeout(Duration::from_secs(15), rx.recv()).await;
    match opened {
        Ok(Some(ServerTunnel::Opened { .. })) => {}
        Ok(Some(ServerTunnel::Closed { error, .. })) => {
            eprintln!("{}", error.unwrap_or_else(|| "The other computer closed it.".into()));
            return;
        }
        _ => {
            eprintln!("The other computer didn't open the tunnel.");
            return;
        }
    }
    let _ = sock.set_nodelay(true);
    let (mut r, mut w) = sock.into_split();
    let up = async {
        let mut buf = vec![0u8; 32 * 1024];
        while let Ok(n @ 1..) = r.read(&mut buf).await {
            control(json!({ "t": "tunnel", "op": "data", "id": id, "data": B64.encode(&buf[..n]) }));
        }
        control(json!({ "t": "tunnel", "op": "close", "id": id }));
    };
    let down = async {
        while let Some(ServerTunnel::Data { data, .. }) = rx.recv().await {
            let Ok(bytes) = B64.decode(data) else { break };
            if w.write_all(&bytes).await.is_err() {
                break;
            }
        }
        let _ = w.shutdown().await;
    };
    tokio::join!(up, down);
}

/// `glass tunnel`: forwards a local port to the other computer until stopped (Ctrl+C).
#[cfg(not(target_os = "ios"))]
pub async fn run(target: &str, token: Option<String>, port: u16, local: u16, host: Option<String>, rdp: bool) -> Result<()> {
    let session = Session::start(&tokio::runtime::Handle::current(), {
        let mut t = super::Target::from_url(target).with_context(|| format!("{target} isn't an address or Glass link"))?;
        t.token = token.or(t.token);
        t
    });
    // No picture or sound: just the connection.
    session.viewer.audio_on.store(false, Ordering::Relaxed);
    session.viewer.video_on.store(false, Ordering::Relaxed);
    loop {
        match session.viewer.status() {
            Status::Live => break,
            Status::Refused(m) => anyhow::bail!("{m}"),
            _ => tokio::time::sleep(Duration::from_millis(100)).await,
        }
    }
    let welcome = session.viewer.welcome.lock().unwrap().clone().unwrap_or_default();
    anyhow::ensure!(
        welcome["features"]["tunnels"].as_bool().unwrap_or(false),
        "{} doesn't offer tunnels: it needs a newer Glass, you need to be its owner, and its organization has to allow the terminal",
        session.target.name
    );
    let forward = session.forward(local, host.clone(), port).await?;
    let addr = forward.addr;
    let there = format!("{}:{port}", host.as_deref().unwrap_or(&session.target.name));
    println!("{addr} → {there}. Ctrl+C to stop.");
    if rdp {
        open_rdp(addr)?;
    }
    tokio::signal::ctrl_c().await?;
    Ok(())
}

/// Opens this computer's Remote Desktop client at the tunnel.
#[cfg(not(target_os = "ios"))]
fn open_rdp(addr: SocketAddr) -> Result<()> {
    #[cfg(windows)]
    std::process::Command::new("mstsc").arg(format!("/v:{addr}")).spawn()?;
    #[cfg(target_os = "macos")]
    std::process::Command::new("open").arg(format!("rdp://full%20address=s%3A{addr}")).spawn()?;
    #[cfg(target_os = "linux")]
    std::process::Command::new("xfreerdp").arg(format!("/v:{addr}")).spawn().context("xfreerdp isn't installed; connect your Remote Desktop client to the address above")?;
    Ok(())
}
