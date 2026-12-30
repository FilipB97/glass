//! A viewer whose WebTransport doesn't open (Safari on an iPhone, on every page after its
//! first) over a WebSocket on the web port instead. web/ws-transport.js is the other end,
//! and says when it's used.
//!
//! Like a WebRTC viewer (crate::remote), each one is bridged to the ordinary WebTransport
//! server on a local address, so sessions work the same. Unlike there, the viewer's address
//! is known: its connection comes straight here. The session is told it, and signs the viewer
//! in as if it had connected directly.

use std::collections::HashMap;
use std::net::{IpAddr, SocketAddr};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};

use anyhow::{Context, Result, bail};
use axum::extract::ConnectInfo;
use axum::extract::ws::{Message, WebSocket, WebSocketUpgrade};
use axum::http::StatusCode;
use axum::response::IntoResponse;
use axum::routing::get;
use bytes::{BufMut, Bytes, BytesMut};
use futures_util::stream::{SplitSink, SplitStream};
use futures_util::{SinkExt, StreamExt};
use tokio::sync::mpsc;
use tracing::{info, warn};
use wtransport::{Connection, RecvStream, SendStream};

use crate::remote::{Admit, FrameGate, bridge_secret, video_backlog};

// Each message is a kind, then for a stream its id (u32, little endian), then bytes.
const DATAGRAM: u8 = 0;
const OPEN_BI: u8 = 1;
const OPEN_UNI: u8 = 2;
const DATA: u8 = 3;
const END: u8 = 4;
const RESET: u8 = 5;
/// Ids of streams opened here start at this; the viewer's are below.
const HOST_STREAMS: u32 = 0x8000_0000;

/// The viewer sends at most 64 KB of a stream at a time.
const MAX_MESSAGE: usize = 128 * 1024;
const CHUNK: usize = 16 * 1024;
/// Messages waiting per direction or stream before whoever makes them has to wait.
const STREAM_QUEUE: usize = 16;
const KEYFRAME_ASK_EVERY: Duration = Duration::from_millis(500);

pub fn routes(wt_port: u16, dial: IpAddr) -> axum::Router {
    axum::Router::new().route(
        "/ws",
        get(move |ConnectInfo(peer): ConnectInfo<SocketAddr>, upgrade: WebSocketUpgrade| async move {
            if address_hidden(&crate::settings::load().allow_from, peer.ip()) {
                warn!("{peer}: refused a WebSocket: allow-from is set, and this may be a proxy's address");
                return StatusCode::FORBIDDEN.into_response();
            }
            upgrade.max_message_size(MAX_MESSAGE).on_upgrade(move |socket| async move {
                info!("{peer}: connecting over a WebSocket");
                if let Err(e) = bridge(socket, peer, wt_port, dial).await {
                    info!("{peer}: WebSocket ended: {e:#}");
                }
            })
        }),
    )
}

/// Whether `allow_from` can't be checked. Unlike WebTransport, a WebSocket gets through a proxy
/// on this computer (`tailscale serve`, or the owner's own): the viewer then seems to be this
/// computer, which `allow_from` always lets in.
fn address_hidden(allow_from: &[String], peer: IpAddr) -> bool {
    !allow_from.is_empty() && crate::oauth::is_this_computer(peer)
}

fn session_url(peer: SocketAddr, wt_port: u16, dial: IpAddr) -> String {
    let (host, ip, port) = (crate::listen::host(dial), peer.ip().to_canonical(), peer.port());
    format!("https://{host}:{wt_port}/ws?ip={ip}&port={port}&k={}", bridge_secret())
}

/// The viewer a session through this bridge is for, from the path it asked for. Only the
/// bridge knows the secret, so nobody else can say who they are this way.
pub fn viewer(path: &str) -> Option<SocketAddr> {
    let query = path.strip_prefix("/ws?")?;
    let value = |key: &str| query.split('&').find_map(|pair| pair.strip_prefix(key)?.strip_prefix('='));
    if !crate::control::token_matches(value("k")?, bridge_secret()) {
        return None;
    }
    Some(SocketAddr::new(value("ip")?.parse().ok()?, value("port")?.parse().ok()?))
}

/// Runs until the viewer or the session ends, and then ends the other.
async fn bridge(socket: WebSocket, peer: SocketAddr, wt_port: u16, dial: IpAddr) -> Result<()> {
    let config = wtransport::ClientConfig::builder().with_bind_default().with_no_cert_validation().build();
    let endpoint = wtransport::Endpoint::client(config)?;
    let conn = endpoint.connect(session_url(peer, wt_port, dial)).await.context("local WebTransport session")?;

    let (sink, source) = socket.split();
    let (streams, streams_out) = mpsc::channel(STREAM_QUEUE);
    let (datagrams, datagrams_out) = mpsc::unbounded_channel();
    let queued = AtomicUsize::new(0);
    let result = tokio::select! {
        r = from_viewer(source, &conn, streams.clone()) => r,
        r = from_host(&conn, streams, datagrams, &queued) => r,
        r = to_viewer(sink, datagrams_out, streams_out, &queued) => r,
    };
    conn.close(0u32.into(), b"viewer gone");
    result
}

#[derive(Debug, PartialEq)]
enum Frame {
    Datagram(Bytes),
    OpenBi(u32),
    OpenUni(u32),
    Data(u32, Bytes),
    End(u32),
    Reset(u32),
}

impl Frame {
    fn read(message: Bytes) -> Result<Self> {
        let kind = *message.first().context("an empty message")?;
        if kind == DATAGRAM {
            return Ok(Self::Datagram(message.slice(1..)));
        }
        let id = message.get(1..5).context("a message without its stream")?;
        let id = u32::from_le_bytes(id.try_into()?);
        Ok(match kind {
            OPEN_BI => Self::OpenBi(id),
            OPEN_UNI => Self::OpenUni(id),
            DATA => Self::Data(id, message.slice(5..)),
            END => Self::End(id),
            RESET => Self::Reset(id),
            _ => bail!("a message of unknown kind {kind}"),
        })
    }
}

fn stream_message(kind: u8, id: u32, bytes: &[u8]) -> Bytes {
    let mut message = BytesMut::with_capacity(5 + bytes.len());
    message.put_u8(kind);
    message.put_u32_le(id);
    message.put_slice(bytes);
    message.freeze()
}

fn datagram_message(bytes: &[u8]) -> Bytes {
    let mut message = BytesMut::with_capacity(1 + bytes.len());
    message.put_u8(DATAGRAM);
    message.put_slice(bytes);
    message.freeze()
}

async fn from_viewer(mut source: SplitStream<WebSocket>, conn: &Connection, out: mpsc::Sender<Bytes>) -> Result<()> {
    let mut streams: HashMap<u32, mpsc::Sender<Chunk>> = HashMap::new();
    while let Some(message) = source.next().await {
        let Message::Binary(message) = message? else { continue };
        match Frame::read(message)? {
            Frame::Datagram(bytes) => {
                let _ = conn.send_datagram(bytes);
            }
            Frame::OpenBi(id) => {
                let (send, recv) = conn.open_bi().await?.await?;
                streams.insert(id, write_stream(send));
                tokio::spawn(read_stream(recv, id, out.clone()));
            }
            Frame::OpenUni(id) => {
                streams.insert(id, write_stream(conn.open_uni().await?.await?));
            }
            Frame::Data(id, bytes) => {
                if let Some(stream) = streams.get(&id) {
                    let _ = stream.send(Chunk::Data(bytes)).await;
                }
            }
            Frame::End(id) => {
                if let Some(stream) = streams.remove(&id) {
                    let _ = stream.send(Chunk::End).await;
                }
            }
            Frame::Reset(id) => {
                streams.remove(&id);
            }
        }
    }
    Ok(())
}

enum Chunk {
    Data(Bytes),
    End,
}

/// Writes what it's sent to `send`. Dropped without an `End`, the stream is cut off: the
/// host must not take half a file for a whole one.
fn write_stream(mut send: SendStream) -> mpsc::Sender<Chunk> {
    let (tx, mut rx) = mpsc::channel(STREAM_QUEUE);
    tokio::spawn(async move {
        while let Some(chunk) = rx.recv().await {
            match chunk {
                Chunk::Data(bytes) => {
                    if send.write_all(&bytes).await.is_err() {
                        return;
                    }
                }
                Chunk::End => {
                    let _ = send.finish().await;
                    return;
                }
            }
        }
        let _ = send.reset(0u32.into());
    });
    tx
}

async fn read_stream(mut recv: RecvStream, id: u32, out: mpsc::Sender<Bytes>) {
    let mut buf = vec![0u8; CHUNK];
    loop {
        let (message, last) = match recv.read(&mut buf).await {
            Ok(Some(n)) => (stream_message(DATA, id, &buf[..n]), false),
            Ok(None) => (stream_message(END, id, &[]), true),
            Err(_) => (stream_message(RESET, id, &[]), true),
        };
        if out.send(message).await.is_err() || last {
            return;
        }
    }
}

/// What the session sends. `queued`: bytes of datagrams the socket hasn't taken yet. Past
/// a point whole frames are dropped instead, so a slow link never falls behind.
async fn from_host(
    conn: &Connection,
    streams: mpsc::Sender<Bytes>,
    datagrams: mpsc::UnboundedSender<Bytes>,
    queued: &AtomicUsize,
) -> Result<()> {
    let mut gate = FrameGate::default();
    let mut asked = Instant::now();
    let mut next_id = HOST_STREAMS;
    loop {
        tokio::select! {
            datagram = conn.receive_datagram() => {
                let bytes = datagram?.payload();
                let waiting = queued.load(Ordering::Relaxed);
                let budget = video_backlog(crate::server::applied_bitrate());
                if gate.admit(&bytes, waiting, budget) == Admit::Send {
                    let message = datagram_message(&bytes);
                    queued.fetch_add(message.len(), Ordering::Relaxed);
                    let _ = datagrams.send(message);
                }
                // The viewer can't tell that frames were dropped here, so the keyframe that
                // brings its picture back is asked for on its behalf, once there's room.
                for stream in gate.waiting_for_keyframe() {
                    if waiting < budget / 4 && asked.elapsed() >= KEYFRAME_ASK_EVERY {
                        asked = Instant::now();
                        let _ = conn.send_datagram([glass_proto::KIND_KEYFRAME_REQUEST, stream]);
                    }
                }
            }
            stream = conn.accept_uni() => {
                let (recv, id, out) = (stream?, next_id, streams.clone());
                next_id += 1;
                tokio::spawn(async move {
                    if out.send(stream_message(OPEN_UNI, id, &[])).await.is_ok() {
                        read_stream(recv, id, out).await;
                    }
                });
            }
        }
    }
}

async fn to_viewer(
    mut sink: SplitSink<WebSocket, Message>,
    mut datagrams: mpsc::UnboundedReceiver<Bytes>,
    mut streams: mpsc::Receiver<Bytes>,
    queued: &AtomicUsize,
) -> Result<()> {
    loop {
        // Datagrams first, as QUIC does: a file on its way doesn't hold up the picture.
        tokio::select! {
            biased;
            Some(message) = datagrams.recv() => {
                let size = message.len();
                sink.send(Message::Binary(message)).await?;
                queued.fetch_sub(size, Ordering::Relaxed);
            }
            Some(message) = streams.recv() => sink.send(Message::Binary(message)).await?,
            else => return Ok(()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn read(bytes: &[u8]) -> Result<Frame> {
        Frame::read(Bytes::copy_from_slice(bytes))
    }

    #[test]
    fn messages_are_read_back_as_written() {
        assert_eq!(Frame::read(datagram_message(&[7, 8])).unwrap(), Frame::Datagram(Bytes::from_static(&[7, 8])));
        let id = HOST_STREAMS + 3;
        assert_eq!(Frame::read(stream_message(DATA, id, &[1, 2])).unwrap(), Frame::Data(id, Bytes::from_static(&[1, 2])));
        assert_eq!(Frame::read(stream_message(OPEN_BI, 1, &[])).unwrap(), Frame::OpenBi(1));
        assert_eq!(Frame::read(stream_message(OPEN_UNI, 2, &[])).unwrap(), Frame::OpenUni(2));
        assert_eq!(Frame::read(stream_message(END, 2, &[])).unwrap(), Frame::End(2));
        assert_eq!(Frame::read(stream_message(RESET, 2, &[])).unwrap(), Frame::Reset(2));
    }

    #[test]
    fn broken_messages_are_refused() {
        assert!(read(&[]).is_err());
        assert!(read(&[DATA, 1, 0]).is_err(), "cut off in its stream id");
        assert!(read(&[99, 1, 0, 0, 0]).is_err(), "unknown kind");
    }

    #[test]
    fn the_session_learns_the_viewers_real_address() {
        let dial = "127.0.0.1".parse().unwrap();
        for peer in ["100.64.0.7:5000", "[fd7a:115c:a1e0::7]:5000"] {
            let peer: SocketAddr = peer.parse().unwrap();
            let url = session_url(peer, 4433, dial);
            assert_eq!(viewer(url.strip_prefix("https://127.0.0.1:4433").unwrap()), Some(peer));
        }
        // A dual-stack listener sees IPv4 viewers this way.
        let url = session_url("[::ffff:100.64.0.7]:5000".parse().unwrap(), 4433, dial);
        assert_eq!(viewer(url.strip_prefix("https://127.0.0.1:4433").unwrap()), Some("100.64.0.7:5000".parse().unwrap()));
    }

    #[test]
    fn a_proxy_is_no_way_around_allow_from() {
        let rules = ["100.64.0.0/10".to_string()];
        for proxied in ["127.0.0.1", "::1", "::ffff:127.0.0.1"] {
            assert!(address_hidden(&rules, proxied.parse().unwrap()), "{proxied}");
            assert!(!address_hidden(&[], proxied.parse().unwrap()), "{proxied}, nothing to check");
        }
        // Another computer's address is its own: the session checks it, as for WebTransport.
        assert!(!address_hidden(&rules, "192.0.2.7".parse().unwrap()));
    }

    #[test]
    fn only_the_bridge_can_say_who_a_viewer_is() {
        assert_eq!(viewer("/ws?ip=100.64.0.7&port=5000&k=guess"), None);
        assert_eq!(viewer("/ws?ip=100.64.0.7&port=5000"), None);
        assert_eq!(viewer(&format!("/?ip=100.64.0.7&port=5000&k={}", bridge_secret())), None);
        // Nor does it make a viewer a WebRTC one, or the other way around.
        assert_eq!(crate::remote::relayed_peer(&format!("/ws?peer=100.64.0.7&k={}", bridge_secret())), None);
        assert_eq!(viewer(&format!("/rtc?ip=100.64.0.7&port=5000&k={}", bridge_secret())), None);
    }
}
