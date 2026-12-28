//! What each computer is ("Mac mini"), and a Mac's own picture of its model: sent when it's
//! opened, kept for the app's list of computers (`devices/` in the config folder).

use serde_json::{Value, json};

fn path(dns: &str) -> std::path::PathBuf {
    let hash = ring::digest::digest(&ring::digest::SHA256, dns.as_bytes());
    crate::config_dir().join("devices").join(format!("{}.json", crate::wire::b64url(&hash.as_ref()[..12])))
}

/// Keeps what a computer said it is (the host's `device` message).
pub fn keep(dns: &str, msg: &Value) {
    // Somebody else's computer sent it: no more than a picture's worth.
    let picture = msg["picture"].as_str().filter(|p| p.len() < 2_700_000);
    let model: String = msg["model"].as_str().unwrap_or_default().chars().filter(|c| !c.is_control()).take(80).collect();
    let path = path(dns);
    let new = json!({ "model": model, "picture": picture }).to_string();
    if std::fs::read_to_string(&path).is_ok_and(|old| old == new) {
        return;
    }
    let _ = std::fs::create_dir_all(path.parent().unwrap());
    let _ = std::fs::write(path, new);
}

/// Its model, and its picture (PNG).
pub fn load(dns: &str) -> Option<(String, Option<Vec<u8>>)> {
    use base64::Engine;
    let v: Value = serde_json::from_slice(&std::fs::read(path(dns)).ok()?).ok()?;
    let picture = v["picture"].as_str().and_then(|p| base64::engine::general_purpose::STANDARD.decode(p).ok());
    Some((v["model"].as_str()?.to_string(), picture))
}

pub fn forget(dns: &str) {
    let _ = std::fs::remove_file(path(dns));
}

/// When that was last kept.
pub fn changed(dns: &str) -> Option<std::time::SystemTime> {
    std::fs::metadata(path(dns)).ok()?.modified().ok()
}
