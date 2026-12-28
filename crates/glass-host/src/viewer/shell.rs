//! What the computer's shell says (`crate::terminal`), on its way to the app's terminal. Apart
//! from the other messages: there can be a great deal of it, and none may be missing or late.

use std::collections::VecDeque;
use std::sync::Mutex;
use std::time::Duration;

use base64::Engine;
use base64::engine::general_purpose::STANDARD as B64;
use serde_json::Value;
use tokio::sync::Notify;

/// What a terminal that isn't reading holds up at most; then the oldest goes.
const MOST: usize = 8 << 20;
/// Given to the app in pieces of this size.
const PIECE: usize = 256 << 10;

pub enum News {
    /// `skipped`: bytes before these that had to go.
    Output { shell: u64, bytes: Vec<u8>, skipped: u64 },
    /// A shell that's kept: what follows starts at its byte `from`.
    Attached { shell: u64, from: u64, new: bool },
    Exit { shell: u64, code: Option<i32> },
}

#[derive(Default)]
pub struct Line {
    waiting: Mutex<VecDeque<News>>,
    more: Notify,
}

impl Line {
    pub(super) fn got(&self, msg: &Value) {
        let of = msg["shell"].as_u64().unwrap_or(0);
        let mut waiting = self.waiting.lock().unwrap();
        match msg["op"].as_str() {
            Some("output") => {
                let Some(more) = msg["data"].as_str().and_then(|d| B64.decode(d).ok()) else { return };
                match waiting.back_mut() {
                    Some(News::Output { shell, bytes, skipped }) if *shell == of => {
                        bytes.extend(more);
                        if bytes.len() > MOST {
                            let gone = bytes.len() - MOST / 2;
                            bytes.drain(..gone);
                            *skipped += gone as u64;
                        }
                    }
                    _ => waiting.push_back(News::Output { shell: of, bytes: more, skipped: 0 }),
                }
            }
            Some("attached") => waiting.push_back(News::Attached { shell: of, from: msg["from"].as_u64().unwrap_or(0), new: msg["new"] != false }),
            Some("exit") => waiting.push_back(News::Exit { shell: of, code: msg["code"].as_i64().map(|c| c as i32) }),
            _ => return,
        }
        drop(waiting);
        self.more.notify_one();
    }

    /// The next of it, waited for.
    pub async fn next(&self, wait: Duration) -> Option<News> {
        if let Some(n) = self.take() {
            return Some(n);
        }
        let _ = tokio::time::timeout(wait, self.more.notified()).await;
        self.take()
    }

    fn take(&self) -> Option<News> {
        let mut waiting = self.waiting.lock().unwrap();
        if let Some(News::Output { shell, bytes, skipped }) = waiting.front_mut()
            && bytes.len() > PIECE
        {
            let rest = bytes.split_off(PIECE);
            return Some(News::Output { shell: *shell, bytes: std::mem::replace(bytes, rest), skipped: std::mem::take(skipped) });
        }
        waiting.pop_front()
    }

    /// Nobody waits any longer: the session is closed.
    pub fn end(&self) {
        self.more.notify_one();
    }
}
