//! Web Push: notifications on a viewer's phone, tablet or laptop even when Glass isn't open
//! there (an agent needs you, someone asks to connect, a message). Each browser subscribes
//! once (over its signed-in session); this host signs with its own VAPID key and encrypts
//! every message end to end (RFC 8291), so the push service only relays ciphertext.
//!
//! The iPhone and iPad app is one more such browser: its push service is glassdesk.dev, which
//! hands what it gets to Apple (site/src/push.js) and can't read it either.
//!
//! Subscriptions live in `push.json` in the config dir. Each carries a random `key` the
//! browser's service worker uses to act on a notification (Allow / Deny) without the token.

use std::path::PathBuf;
use std::sync::Mutex;
use std::time::Duration;

use anyhow::{Context, Result, bail};
use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD as B64;
use ring::rand::{SecureRandom, SystemRandom};
use ring::signature::{ECDSA_P256_SHA256_FIXED_SIGNING, EcdsaKeyPair, KeyPair};
use ring::{aead, agreement, hkdf};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

/// Kept per device; the oldest go first past this.
const MAX_SUBSCRIPTIONS: usize = 64;
/// How long a push service keeps an undelivered message (a sleeping phone).
const TTL_SECS: u64 = 12 * 3600;

/// What a device asked to hear about.
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq)]
pub struct Kinds {
    /// Chat messages.
    #[serde(default = "yes")]
    pub chat: bool,
    /// Things waiting for an answer: an agent's question, a connection request. Owner only.
    #[serde(default = "yes")]
    pub asks: bool,
    /// Someone joined, a recording was saved, an update is ready. Owner only.
    #[serde(default)]
    pub activity: bool,
    /// This computer needs looking after: it's low on disk space. Owner only. Apps ask for it;
    /// a browser that doesn't know of it isn't told.
    #[serde(default)]
    pub computer: bool,
    /// This computer can't be reached any more. Owner only, and only for the app: glassdesk.dev
    /// is who notices (`when_offline`).
    #[serde(default)]
    pub offline: bool,
}

fn yes() -> bool {
    true
}

impl Default for Kinds {
    fn default() -> Self {
        Self { chat: true, asks: true, activity: false, computer: false, offline: false }
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Kind {
    Chat,
    Ask,
    Activity,
    Computer,
    Offline,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Subscription {
    pub id: String,
    pub endpoint: String,
    /// The browser's P-256 public key and auth secret, base64url.
    pub p256dh: String,
    pub auth: String,
    /// Proves a notification action came from this device's service worker.
    pub key: String,
    /// "Safari on iPad".
    pub device: String,
    /// The page to open from a notification.
    pub url: String,
    /// Signed in as the computer's owner (not a guest link).
    pub owner: bool,
    pub kinds: Kinds,
    pub created: u64,
    /// Notifications since this device last looked (its home-screen badge).
    #[serde(default)]
    pub unread: u32,
    /// What let it subscribe: when that ends, so does the subscription. One saved before this
    /// was kept is dropped the same way, and made again when the device next connects.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub credential: Option<Credential>,
}

/// What a subscription stands on.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "snake_case")]
pub enum Credential {
    /// The access token, by its hash.
    Token(String),
    /// The owner's own tailnet device.
    Tailnet,
    /// Someone else on the tailnet, while the access rules name them.
    TailnetGuest(String),
    /// A guest pass, by its short id.
    Pass(String),
}

/// What's in force now, to check credentials against.
struct Standing {
    token: Option<String>,
    passes: Vec<String>,
}

impl Standing {
    fn now(shared: &crate::server::Shared) -> Self {
        Self {
            token: crate::control::load_or_create_token(&shared.token_file).ok().filter(|t| !t.is_empty()).map(|t| crate::grants::hash(&t)),
            passes: crate::access::list(&crate::access::file_for(&shared.token_file)).into_iter().map(|p| p.id).collect(),
        }
    }

    fn holds(&self, c: Option<&Credential>, tailnet_guest: impl Fn(&str) -> bool) -> bool {
        match c {
            Some(Credential::Token(h)) => self.token.as_ref().is_some_and(|t| keys_match(t, h)),
            Some(Credential::Tailnet) => true,
            Some(Credential::TailnetGuest(login)) => tailnet_guest(login),
            Some(Credential::Pass(id)) => self.passes.contains(id),
            None => false,
        }
    }
}

impl Subscription {
    fn wants(&self, kind: Kind) -> bool {
        match kind {
            Kind::Chat => self.kinds.chat,
            Kind::Ask => self.owner && self.kinds.asks,
            Kind::Activity => self.owner && self.kinds.activity,
            Kind::Computer => self.owner && self.kinds.computer,
            Kind::Offline => self.owner && self.kinds.offline,
        }
    }
}

#[derive(Default, Serialize, Deserialize)]
struct Store {
    #[serde(default)]
    subscriptions: Vec<Subscription>,
    /// Said to be low on disk space, and still so: said once, not at each start.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    low_disk: bool,
}

static LOCK: Mutex<()> = Mutex::new(());

fn file() -> PathBuf {
    crate::config_dir().join("push.json")
}

fn load() -> Store {
    std::fs::read(file()).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default()
}

fn save(store: &Store) -> Result<()> {
    crate::settings::write_private(&file(), &serde_json::to_vec_pretty(store)?)
}

fn update<T>(f: impl FnOnce(&mut Store) -> T) -> Result<T> {
    let _guard = LOCK.lock().unwrap();
    let mut store = load();
    let out = f(&mut store);
    save(&store)?;
    Ok(out)
}

pub fn list() -> Vec<Subscription> {
    load().subscriptions
}

/// What a browser sends to subscribe (its `PushSubscription`, plus what it wants).
#[derive(Debug, Clone, Deserialize)]
pub struct NewSubscription {
    pub endpoint: String,
    pub p256dh: String,
    pub auth: String,
    #[serde(default)]
    pub url: String,
    #[serde(default)]
    pub kinds: Kinds,
}

/// Forgets subscriptions whose credential has ended (a token reset, a pass revoked or
/// expired, an access rule gone). Only the running host: it knows which token file is its own.
fn drop_lapsed() {
    let Some(shared) = crate::server::shared() else { return };
    let standing = Standing::now(&shared);
    let holds = |x: &Subscription| standing.holds(x.credential.as_ref(), |login| crate::acl::tailnet_guest_scope(login).is_some());
    if load().subscriptions.iter().all(holds) {
        return;
    }
    let _ = update(|s| {
        s.subscriptions.retain(|x| {
            let keep = holds(x);
            if !keep {
                tracing::info!("push: {} no longer holds what it subscribed with; forgetting it", x.device);
            }
            keep
        });
    });
}

/// Adds (or refreshes) a device's subscription; returns its action key.
pub fn subscribe(new: NewSubscription, device: &str, owner: bool, credential: Credential) -> Result<String> {
    check_endpoint(&new.endpoint)?;
    let p256dh = B64.decode(new.p256dh.trim_end_matches('=')).context("p256dh")?;
    let auth = B64.decode(new.auth.trim_end_matches('=')).context("auth")?;
    if p256dh.len() != 65 || auth.len() != 16 {
        bail!("not a push subscription");
    }
    // The page that subscribed (https, or this computer itself), for opening from a notification.
    let local = ["http://localhost", "http://127.0.0.1"].iter().any(|p| new.url.strip_prefix(p).is_some_and(|r| r.starts_with([':', '/'])));
    let url = if new.url.starts_with("https://") || local { new.url } else { String::new() };
    update(|s| {
        // Same endpoint: the same browser, re-subscribing (keep its key and badge).
        let old = s.subscriptions.iter().position(|x| x.endpoint == new.endpoint).map(|i| s.subscriptions.remove(i));
        let key = old.as_ref().map(|o| o.key.clone()).unwrap_or_else(|| random_id(24));
        s.subscriptions.push(Subscription {
            id: old.as_ref().map(|o| o.id.clone()).unwrap_or_else(|| random_id(6)),
            endpoint: new.endpoint,
            p256dh: new.p256dh,
            auth: new.auth,
            key: key.clone(),
            device: device.chars().take(80).collect(),
            url,
            owner,
            kinds: new.kinds,
            created: crate::access::now(),
            unread: old.map_or(0, |o| o.unread),
            credential: Some(credential),
        });
        let extra = s.subscriptions.len().saturating_sub(MAX_SUBSCRIPTIONS);
        s.subscriptions.drain(..extra);
        key
    })
}

/// Removes a subscription by its endpoint, id or action key; true if one went.
pub fn remove(which: &str) -> Result<bool> {
    update(|s| {
        let before = s.subscriptions.len();
        s.subscriptions.retain(|x| x.endpoint != which && x.id != which && !keys_match(&x.key, which));
        s.subscriptions.len() != before
    })
}

/// The device looked (its viewer is open): clear its badge.
pub fn seen(endpoint: &str) {
    let _ = update(|s| {
        for x in s.subscriptions.iter_mut().filter(|x| x.endpoint == endpoint) {
            x.unread = 0;
        }
    });
}

/// The owner subscription holding this action key.
pub fn owner_by_key(key: &str) -> Option<Subscription> {
    drop_lapsed();
    load().subscriptions.into_iter().find(|x| x.owner && keys_match(&x.key, key))
}

fn keys_match(a: &str, b: &str) -> bool {
    !a.is_empty() && crate::control::token_matches(a, b)
}

/// Only real push services: a viewer must not be able to make this host post to any URL.
fn check_endpoint(endpoint: &str) -> Result<()> {
    // Parsed as ureq will parse it, so the host checked here is the host it connects to.
    let uri: ureq::http::Uri = endpoint.parse().context("push endpoint")?;
    if uri.scheme_str() != Some("https") {
        bail!("push endpoint must be https");
    }
    let authority = uri.authority().context("push endpoint has no host")?;
    if authority.as_str().contains('@') || authority.port_u16().is_some_and(|p| p != 443) {
        bail!("not a push service's address");
    }
    let host = authority.host();
    if app_service(host, uri.path(), &crate::remote::base()) {
        return Ok(());
    }
    const SERVICES: [&str; 6] = [
        "fcm.googleapis.com",
        "android.googleapis.com",
        "push.apple.com",
        "push.services.mozilla.com",
        "notify.windows.com",
        "push.api.chromium.org",
    ];
    if SERVICES.iter().any(|s| host == *s || host.ends_with(&format!(".{s}"))) {
        Ok(())
    } else {
        bail!("unknown push service {host}")
    }
}

/// Where the iPhone and iPad app gets its notifications: glassdesk.dev, or for an app built
/// for a site of your own (`glass config relay`), there. That one path, nothing else on it.
fn app_service(host: &str, path: &str, base: &str) -> bool {
    let own = base.parse::<ureq::http::Uri>().ok();
    path == "/api/push" && (host == "glassdesk.dev" || own.as_ref().and_then(|u| u.host()) == Some(host))
}

fn random_id(bytes: usize) -> String {
    let mut buf = vec![0u8; bytes];
    SystemRandom::new().fill(&mut buf).expect("random");
    B64.encode(buf)
}

// ---- VAPID ----

fn vapid_file() -> PathBuf {
    crate::config_dir().join("vapid.p8")
}

static VAPID: Mutex<Option<std::sync::Arc<EcdsaKeyPair>>> = Mutex::new(None);

fn vapid() -> Result<std::sync::Arc<EcdsaKeyPair>> {
    let mut slot = VAPID.lock().unwrap();
    if let Some(k) = slot.as_ref() {
        return Ok(k.clone());
    }
    let rng = SystemRandom::new();
    let pkcs8 = match std::fs::read(vapid_file()) {
        Ok(b) => b,
        Err(_) => {
            let doc = EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, &rng).map_err(|_| anyhow::anyhow!("generate a push key"))?;
            crate::settings::write_private(&vapid_file(), doc.as_ref())?;
            doc.as_ref().to_vec()
        }
    };
    let key = EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, &pkcs8, &rng).map_err(|_| anyhow::anyhow!("read the push key"))?;
    let key = std::sync::Arc::new(key);
    *slot = Some(key.clone());
    Ok(key)
}

/// The public key browsers subscribe with (`applicationServerKey`), base64url.
pub fn public_key() -> Option<String> {
    vapid().ok().map(|k| B64.encode(k.public_key().as_ref()))
}

/// `Authorization: vapid t=<JWT>, k=<public key>` for this endpoint's push service.
fn authorization(endpoint: &str) -> Result<String> {
    let key = vapid()?;
    let origin = endpoint.splitn(4, '/').take(3).collect::<Vec<_>>().join("/");
    let header = B64.encode(br#"{"typ":"JWT","alg":"ES256"}"#);
    let claims = B64.encode(serde_json::to_vec(&json!({
        "aud": origin,
        "exp": crate::access::now() + 12 * 3600,
        "sub": "https://glassdesk.dev",
    }))?);
    let signing_input = format!("{header}.{claims}");
    let sig = key
        .sign(&SystemRandom::new(), signing_input.as_bytes())
        .map_err(|_| anyhow::anyhow!("sign"))?;
    Ok(format!("vapid t={signing_input}.{}, k={}", B64.encode(sig.as_ref()), B64.encode(key.public_key().as_ref())))
}

// ---- Encryption (RFC 8291, aes128gcm) ----

struct Len(usize);

impl hkdf::KeyType for Len {
    fn len(&self) -> usize {
        self.0
    }
}

fn hkdf(salt: &[u8], ikm: &[u8], info: &[u8], len: usize) -> Vec<u8> {
    let prk = hkdf::Salt::new(hkdf::HKDF_SHA256, salt).extract(ikm);
    let mut out = vec![0u8; len];
    prk.expand(&[info], Len(len)).expect("hkdf length").fill(&mut out).expect("hkdf fill");
    out
}

/// Encrypts `plaintext` for a browser: the `aes128gcm` body, one record.
fn encrypt(plaintext: &[u8], ua_public: &[u8], auth: &[u8]) -> Result<Vec<u8>> {
    let rng = SystemRandom::new();
    let private = agreement::EphemeralPrivateKey::generate(&agreement::ECDH_P256, &rng).map_err(|_| anyhow::anyhow!("ecdh key"))?;
    let as_public = private.compute_public_key().map_err(|_| anyhow::anyhow!("ecdh key"))?;
    let mut salt = [0u8; 16];
    rng.fill(&mut salt).map_err(|_| anyhow::anyhow!("random"))?;
    let peer = agreement::UnparsedPublicKey::new(&agreement::ECDH_P256, ua_public);
    let ecdh = agreement::agree_ephemeral(private, &peer, |s| s.to_vec()).map_err(|_| anyhow::anyhow!("ecdh"))?;
    encrypt_with(plaintext, ua_public, auth, &ecdh, as_public.as_ref(), salt)
}

/// The rest of RFC 8291 once the ECDH secret is known.
fn encrypt_with(plaintext: &[u8], ua_public: &[u8], auth: &[u8], ecdh: &[u8], as_public: &[u8], salt: [u8; 16]) -> Result<Vec<u8>> {
    let mut key_info = b"WebPush: info\0".to_vec();
    key_info.extend_from_slice(ua_public);
    key_info.extend_from_slice(as_public);
    let ikm = hkdf(auth, ecdh, &key_info, 32);
    let cek = hkdf(&salt, &ikm, b"Content-Encoding: aes128gcm\0", 16);
    let nonce = hkdf(&salt, &ikm, b"Content-Encoding: nonce\0", 12);

    let mut record = plaintext.to_vec();
    record.push(2); // the last (only) record, no padding
    let key = aead::LessSafeKey::new(aead::UnboundKey::new(&aead::AES_128_GCM, &cek).map_err(|_| anyhow::anyhow!("aes key"))?);
    let nonce = aead::Nonce::try_assume_unique_for_key(&nonce).map_err(|_| anyhow::anyhow!("nonce"))?;
    key.seal_in_place_append_tag(nonce, aead::Aad::empty(), &mut record).map_err(|_| anyhow::anyhow!("encrypt"))?;

    let mut body = Vec::with_capacity(86 + record.len());
    body.extend_from_slice(&salt);
    body.extend_from_slice(&4096u32.to_be_bytes());
    body.push(as_public.len() as u8);
    body.extend_from_slice(as_public);
    body.extend_from_slice(&record);
    Ok(body)
}

// ---- Sending ----

/// One notification.
#[derive(Debug, Clone)]
pub struct Note {
    pub kind: Kind,
    pub title: String,
    pub body: String,
    /// Replaces an earlier notification with the same tag.
    pub tag: String,
    /// For the service worker: what the actions answer (`connect` / `agent`) and its id.
    pub action: Option<(&'static str, u64, &'static str, &'static str)>,
}

/// Sends to every device that wants this kind. Never blocks; failures are logged.
pub fn send(note: Note) {
    drop_lapsed();
    let subs: Vec<Subscription> = load().subscriptions.into_iter().filter(|s| s.wants(note.kind)).collect();
    if subs.is_empty() {
        return;
    }
    // Count it against each device's badge first.
    let unread: std::collections::HashMap<String, u32> = update(|s| {
        s.subscriptions
            .iter_mut()
            .filter(|x| subs.iter().any(|y| y.endpoint == x.endpoint))
            .map(|x| {
                x.unread = x.unread.saturating_add(1);
                (x.endpoint.clone(), x.unread)
            })
            .collect()
    })
    .unwrap_or_default();
    std::thread::spawn(move || deliver_all(&note, subs, &unread));
}

/// Delivers to each device in turn; returns how many took it.
fn deliver_all(note: &Note, subs: Vec<Subscription>, unread: &std::collections::HashMap<String, u32>) -> usize {
    let mut ok = 0;
    for sub in subs {
        let badge = unread.get(&sub.endpoint).copied().unwrap_or(sub.unread.max(1));
        match deliver(&sub, &payload(note, &sub, badge)) {
            Ok(true) => ok += 1,
            Ok(false) => {}
            Err(Gone) => {
                tracing::info!("push: {} unsubscribed; forgetting it", sub.device);
                let _ = remove(&sub.endpoint);
            }
        }
    }
    ok
}

/// A test notification to every device (or one, by id), now; how many took it.
pub fn test(id: Option<&str>) -> Result<usize> {
    let subs: Vec<Subscription> = list().into_iter().filter(|s| id.is_none_or(|id| s.id == id)).collect();
    if subs.is_empty() {
        bail!(if id.is_some() { "no such device" } else { "no devices have notifications on" });
    }
    let note = Note {
        kind: Kind::Chat,
        title: "Glass".into(),
        body: "Notifications work on this device.".into(),
        tag: "test".into(),
        action: None,
    };
    Ok(deliver_all(&note, subs, &Default::default()))
}

/// The message: Declarative Web Push (Safari shows it with no service worker code), which
/// other browsers hand to the service worker as is.
fn payload(note: &Note, sub: &Subscription, badge: u32) -> Value {
    let mut data = json!({ "kind": match note.kind { Kind::Chat => "chat", Kind::Ask => "ask", Kind::Activity => "activity", Kind::Computer => "computer", Kind::Offline => "offline" } });
    if let Some((what, id, yes, no)) = note.action {
        data["answer"] = json!({ "what": what, "id": id, "yes": yes, "no": no });
    }
    json!({
        "web_push": 8030,
        "notification": {
            "title": note.title,
            "body": note.body.chars().take(400).collect::<String>(),
            "navigate": if sub.url.is_empty() { "/".to_string() } else { sub.url.clone() },
            "tag": note.tag,
            "silent": false,
            "data": data,
        },
        "app_badge": badge,
    })
}

struct Gone;

/// Follows no redirects: a push service has no need of them, and one could lead anywhere.
fn agent() -> ureq::Agent {
    ureq::Agent::config_builder()
        .timeout_global(Some(Duration::from_secs(15)))
        .http_status_as_error(false)
        .max_redirects(0)
        .build()
        .new_agent()
}

/// Ok(true): delivered; Ok(false): failed for now; Err(Gone): the subscription is dead.
fn deliver(sub: &Subscription, payload: &Value) -> Result<bool, Gone> {
    // Again here: one saved by an older version may not pass the check it does now.
    if let Err(e) = check_endpoint(&sub.endpoint) {
        tracing::warn!("push to {}: {e:#}", sub.device);
        return Err(Gone);
    }
    // Tests: record what would be sent instead of calling a real push service.
    if crate::testmode::enabled() {
        // And as it would have gone, for a test that opens it as the device does.
        let key = |k: &str| B64.decode(k.trim_end_matches('=')).unwrap_or_default();
        let body = encrypt(&serde_json::to_vec(payload).unwrap_or_default(), &key(&sub.p256dh), &key(&sub.auth)).ok().map(|b| B64.encode(b));
        crate::testmode::record("push", json!({ "device": sub.device, "endpoint": sub.endpoint, "payload": payload, "body": body, "key": public_key() }));
        return Ok(true);
    }
    let result = (|| -> Result<u16> {
        let ua_public = B64.decode(sub.p256dh.trim_end_matches('='))?;
        let auth = B64.decode(sub.auth.trim_end_matches('='))?;
        let body = encrypt(&serde_json::to_vec(payload)?, &ua_public, &auth)?;
        let response = agent()
            .post(&sub.endpoint)
            .header("Authorization", authorization(&sub.endpoint)?)
            .header("Content-Encoding", "aes128gcm")
            .header("Content-Type", "application/octet-stream")
            .header("TTL", TTL_SECS.to_string())
            .header("Urgency", "high")
            .send(&body[..])?;
        Ok(response.status().as_u16())
    })();
    match result {
        Ok(200..=299) => Ok(true),
        // The browser unsubscribed, or the subscription expired.
        Ok(404 | 410) => Err(Gone),
        Ok(code) => {
            tracing::warn!("push to {}: HTTP {code}", sub.device);
            Ok(false)
        }
        Err(e) => {
            tracing::warn!("push to {}: {e:#}", sub.device);
            Ok(false)
        }
    }
}

// ---- Events ----

pub fn chat(from: &str, text: &str) {
    send(Note { kind: Kind::Chat, title: from.into(), body: text.into(), tag: "chat".into(), action: None });
}

pub fn connect_request(id: u64, who: &str) {
    send(Note {
        kind: Kind::Ask,
        title: "Someone wants to connect".into(),
        body: who.into(),
        tag: format!("connect-{id}"),
        action: Some(("connect", id, "Allow", "Deny")),
    });
}

pub fn agent_ask(id: u64, kind: &str, text: &str) {
    let title = match kind {
        "help" => "An agent needs your help",
        "consent" => "An agent asks to use this computer",
        _ => "An agent asks before it acts",
    };
    send(Note {
        kind: Kind::Ask,
        title: title.into(),
        // A consent's text ends with its request id and an instruction; the notification says it once.
        body: if kind == "consent" {
            let text = text.rsplit_once(" [").map_or(text, |(t, _)| t);
            let text = text.trim_end_matches(" Tap the number if its sign-in page shows it.");
            format!("{text} Open Glass and tap the number its sign-in page shows.")
        } else {
            text.into()
        },
        tag: format!("agent-{id}"),
        // A consent needs the number from the sign-in page, so it's answered in Glass.
        action: (kind == "confirm").then_some(("agent", id, "Allow", "Don't")),
    });
}

pub fn activity(title: &str, body: &str, tag: &str) {
    send(Note { kind: Kind::Activity, title: title.into(), body: body.into(), tag: tag.into(), action: None });
}

/// A notification left with glassdesk.dev for when this computer is gone. It's sealed for one
/// phone like any other; the site only learns where it may send it.
#[derive(Debug, Clone, Serialize)]
pub struct Left {
    /// What the phone's address has after `?to=`.
    pub to: String,
    pub auth: String,
    pub body: String,
}

/// Who asked to hear when this computer goes offline.
pub fn offline_subscribers() -> Vec<Subscription> {
    let asked = |all: Vec<Subscription>| all.into_iter().filter(|s| s.wants(Kind::Offline)).collect::<Vec<_>>();
    if asked(load().subscriptions).is_empty() {
        return Vec::new();
    }
    drop_lapsed();
    asked(load().subscriptions)
}

/// What to leave with the site at `base` for them (`remote::signal`).
pub fn when_offline(subs: &[Subscription], base: &str) -> Vec<Left> {
    let note = Note {
        kind: Kind::Offline,
        title: "Offline".into(),
        body: "It went to sleep, shut down or lost its connection.".into(),
        tag: "offline".into(),
        action: None,
    };
    let at = format!("{}/api/push?to=", base.trim_end_matches('/'));
    subs.iter()
        .filter_map(|s| {
            let to = s.endpoint.strip_prefix(&at)?.to_string();
            let key = |k: &str| B64.decode(k.trim_end_matches('=')).ok();
            let body = encrypt(&serde_json::to_vec(&payload(&note, s, s.unread.saturating_add(1))).ok()?, &key(&s.p256dh)?, &key(&s.auth)?).ok()?;
            Some(Left { to, auth: authorization(&s.endpoint).ok()?, body: B64.encode(body) })
        })
        .collect()
}

/// How often the disk is looked at.
const DISK_EVERY: Duration = Duration::from_secs(600);

/// Whether this little is low: a twentieth of the disk, but at least 5 GB and at most 20.
/// Once said, only half as much again is enough, so it isn't said over and over around the edge.
fn disk_low(free: u64, total: u64, said: bool) -> bool {
    const GB: u64 = 1_000_000_000;
    let low = (total / 20).clamp(5 * GB, 20 * GB).min(total / 4);
    free < if said { low + low / 2 } else { low }
}

/// Says so when the disk is running out, to those who asked to hear it.
pub fn check_disk(free: u64, total: u64) {
    let store = load();
    let low = disk_low(free, total, store.low_disk);
    // Nobody to tell: whoever asks later hears it then.
    if low == store.low_disk || (low && !store.subscriptions.iter().any(|s| s.wants(Kind::Computer))) {
        return;
    }
    let _ = update(|s| s.low_disk = low);
    if low {
        send(Note {
            kind: Kind::Computer,
            title: "Low on disk space".into(),
            body: format!("{:.1} GB left of {:.0} GB.", free as f64 / 1e9, total as f64 / 1e9),
            tag: "disk".into(),
            action: None,
        });
    }
}

/// Keeps an eye on the disk while Glass runs.
pub fn watch_disk() {
    if crate::testmode::enabled() {
        return;
    }
    std::thread::spawn(|| {
        loop {
            std::thread::sleep(DISK_EVERY);
            if let Some((free, total)) = crate::stats::disk() {
                check_disk(free, total);
            }
        }
    });
}

// ---- A notification's Allow / Deny ----

/// Over HTTP from a browser's service worker; from the app, in place of a sign-in (`Hello`'s
/// `act`), which also gets here from anywhere. The key says whose notification it was.
#[derive(Debug, Deserialize)]
pub struct Act {
    key: String,
    /// `connect` or `agent`: what is answered. `off`: no more notifications for that device.
    what: String,
    #[serde(default)]
    id: u64,
    #[serde(default)]
    yes: bool,
}

/// Does it: whether there was still something to answer. None: no such device. Blocking.
pub fn take(a: &Act) -> Option<bool> {
    if a.what == "off" {
        // A guest's too: it's their own.
        return remove(&a.key).unwrap_or(false).then_some(true);
    }
    let sub = owner_by_key(&a.key)?;
    let ok = match a.what.as_str() {
        "connect" => crate::approval::decide(a.id, a.yes),
        "agent" => {
            crate::computer::answer_from(a.id, crate::computer::Answer { ok: a.yes, note: None }, false);
            true
        }
        _ => false,
    };
    tracing::info!("push: {} answered {} {} from a notification", sub.device, a.what, if a.yes { "yes" } else { "no" });
    Some(ok)
}

pub fn routes() -> axum::Router {
    axum::Router::new().route("/push/act", axum::routing::post(act))
}

async fn act(axum::Json(a): axum::Json<Act>) -> (axum::http::StatusCode, axum::Json<Value>) {
    use axum::http::StatusCode;
    let Some(ok) = take(&a) else {
        tokio::time::sleep(Duration::from_millis(300)).await;
        return (StatusCode::FORBIDDEN, axum::Json(json!({ "error": "unknown device" })));
    };
    (StatusCode::OK, axum::Json(json!({ "ok": ok })))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// RFC 8291 appendix A.
    #[test]
    fn encrypts_like_the_rfc_example() {
        let d = |s: &str| B64.decode(s).unwrap();
        let ua_public = d("BCVxsr7N_eNgVRqvHtD0zTZsEc6-VV-JvLexhqUzORcxaOzi6-AYWXvTBHm4bjyPjs7Vd8pZGH6SRpkNtoIAiw4");
        let auth = d("BTBZMqHH6r4Tts7J_aSIgg");
        let as_public = d("BP4z9KsN6nGRTbVYI_c7VJSPQTBtkgcy27mlmlMoZIIgDll6e3vCYLocInmYWAmS6TlzAC8wEqKK6PBru3jl7A8");
        let ecdh = d("kyrL1jIIOHEzg3sM2ZWRHDRB62YACZhhSlknJ672kSs");
        let salt: [u8; 16] = d("DGv6ra1nlYgDCS1FRnbzlw").try_into().unwrap();
        let body = encrypt_with(b"When I grow up, I want to be a watermelon", &ua_public, &auth, &ecdh, &as_public, salt).unwrap();
        assert_eq!(
            B64.encode(body),
            "DGv6ra1nlYgDCS1FRnbzlwAAEABBBP4z9KsN6nGRTbVYI_c7VJSPQTBtkgcy27mlmlMoZIIgDll6e3vCYLocInmYWAmS6TlzAC8wEqKK6PBru3jl7A_yl95bQpu6cVPTpK4Mqgkf1CXztLVBSt2Ks3oZwbuwXPXLWyouBWLVWGNWQexSgSxsj_Qulcy4a-fN"
        );
    }

    #[test]
    fn a_subscription_lasts_as_long_as_what_let_it_subscribe() {
        let s = Standing { token: Some(crate::grants::hash("new")), passes: vec!["abcd1234".into()] };
        let token = |t: &str| Credential::Token(crate::grants::hash(t));
        assert!(s.holds(Some(&token("new")), |_| false));
        assert!(!s.holds(Some(&token("old")), |_| true), "the token was reset");
        assert!(s.holds(Some(&Credential::Tailnet), |_| false));
        assert!(s.holds(Some(&Credential::Pass("abcd1234".into())), |_| false));
        assert!(!s.holds(Some(&Credential::Pass("gone".into())), |_| true), "the pass was revoked");
        assert!(s.holds(Some(&Credential::TailnetGuest("a@b.c".into())), |l| l == "a@b.c"));
        assert!(!s.holds(Some(&Credential::TailnetGuest("a@b.c".into())), |_| false), "no rule names them now");
        assert!(!s.holds(None, |_| true), "saved before credentials were kept: made again on connecting");
        let no_token = Standing { token: None, passes: Vec::new() };
        assert!(!no_token.holds(Some(&token("new")), |_| true));
    }

    #[test]
    fn older_subscriptions_still_load() {
        let s: Store = serde_json::from_str(
            r#"{"subscriptions":[{"id":"i","endpoint":"e","p256dh":"p","auth":"a","key":"k","device":"d","url":"u","owner":true,"kinds":{},"created":1}]}"#,
        )
        .unwrap();
        assert_eq!(s.subscriptions[0].credential, None);
    }

    #[test]
    fn only_real_push_services() {
        assert!(check_endpoint("https://fcm.googleapis.com/fcm/send/abc").is_ok());
        assert!(check_endpoint("https://web.push.apple.com/QO").is_ok());
        assert!(check_endpoint("https://updates.push.services.mozilla.com/wpush/v2/x").is_ok());
        assert!(check_endpoint("https://evil.example/fcm.googleapis.com").is_err());
        assert!(check_endpoint("http://fcm.googleapis.com/x").is_err());
        assert!(check_endpoint("https://fcm.googleapis.com.evil.example/x").is_err());
        assert!(check_endpoint("https://localhost:8080/").is_err());
        assert!(check_endpoint("https://fcm.googleapis.com:443/fcm/send/abc").is_ok());
        assert!(check_endpoint("https://wns2-by3p.notify.windows.com/w/?token=a%2fb").is_ok());
        for bad in [
            "https://127.0.0.1:8443?.fcm.googleapis.com",
            "https://127.0.0.1:8443#.fcm.googleapis.com",
            "https://evil.example?.fcm.googleapis.com",
            "https://evil.example#.fcm.googleapis.com",
            "https://evil.example\\.fcm.googleapis.com/x",
            "https://evil.example@fcm.googleapis.com/x",
            "https://fcm.googleapis.com@evil.example/x",
            "https://fcm.googleapis.com:8443/x",
            "https://",
            "https:///x",
            "fcm.googleapis.com",
            "",
        ] {
            assert!(check_endpoint(bad).is_err(), "{bad}");
        }
    }

    #[test]
    fn the_app_hears_through_the_site_and_only_there() {
        assert!(check_endpoint("https://glassdesk.dev/api/push?to=abc").is_ok());
        for bad in [
            "http://glassdesk.dev/api/push?to=abc",
            "https://glassdesk.dev/api/feedback",
            "https://glassdesk.dev/api/push/../feedback",
            "https://x.glassdesk.dev/api/push?to=abc",
            "https://glassdesk.dev.evil.example/api/push?to=abc",
            "https://evil.example/api/push?glassdesk.dev",
            "https://glassdesk.dev:8443/api/push",
        ] {
            assert!(check_endpoint(bad).is_err(), "{bad}");
        }
        assert!(app_service("glass.example.com", "/api/push", "https://glass.example.com/"));
        assert!(!app_service("other.example.com", "/api/push", "https://glass.example.com"));
    }

    #[test]
    fn low_on_disk_is_said_once_until_there_is_room_again() {
        let gb = |n: u64| n * 1_000_000_000;
        assert!(!disk_low(gb(21), gb(1000), false));
        assert!(disk_low(gb(19), gb(1000), false));
        assert!(disk_low(gb(25), gb(1000), true), "still about as low");
        assert!(!disk_low(gb(31), gb(1000), true));
        assert!(disk_low(gb(4), gb(60), false) && !disk_low(gb(6), gb(60), false));
        assert!(!disk_low(gb(3), gb(8), false), "a small disk isn't always low");
    }

    #[test]
    fn a_browser_that_never_heard_of_it_is_not_told_about_the_disk() {
        let k: Kinds = serde_json::from_str(r#"{"chat":true,"asks":true,"activity":true}"#).unwrap();
        assert!(!k.computer);
    }

    #[test]
    fn what_is_left_for_when_it_goes_offline() {
        let sub = |endpoint: &str, owner: bool, kinds: &str| -> Subscription {
            let key = B64.encode(EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, &SystemRandom::new()).unwrap().as_ref(), &SystemRandom::new()).unwrap().public_key().as_ref());
            serde_json::from_value(json!({ "id": "i", "endpoint": endpoint, "p256dh": key, "auth": B64.encode([7; 16]), "key": "k", "device": "d", "url": "", "owner": owner, "kinds": serde_json::from_str::<Value>(kinds).unwrap(), "created": 1 })).unwrap()
        };
        let app = "https://glassdesk.dev/api/push?to=abc";
        assert!(!sub(app, true, "{}").wants(Kind::Offline), "off until it's asked for");
        assert!(!sub(app, false, r#"{"offline":true}"#).wants(Kind::Offline), "not for guests");
        let phone = sub(app, true, r#"{"offline":true}"#);
        assert!(phone.wants(Kind::Offline));
        // A browser's push service isn't the site's to send to.
        let browser = sub("https://web.push.apple.com/QO", true, r#"{"offline":true}"#);
        let left = when_offline(&[phone, browser], "https://glassdesk.dev/");
        assert_eq!(left.len(), 1);
        assert_eq!(left[0].to, "abc");
        assert!(left[0].auth.starts_with("vapid t="));
        assert!(!String::from_utf8_lossy(&B64.decode(&left[0].body).unwrap()).contains("Offline"), "only the phone can read it");
        // The site takes this much (`MAX_MESSAGE`, `keepNotes`).
        assert!(left[0].body.len() < 3840 && left[0].auth.len() < 1024);
    }

    #[test]
    fn a_bad_endpoint_saved_earlier_is_forgotten() {
        let sub: Subscription = serde_json::from_str(
            r#"{"id":"i","endpoint":"https://127.0.0.1:1?.fcm.googleapis.com","p256dh":"p","auth":"a","key":"k","device":"d","url":"u","owner":false,"kinds":{},"created":1}"#,
        )
        .unwrap();
        assert!(matches!(deliver(&sub, &json!({})), Err(Gone)));
    }

    #[test]
    fn redirects_are_not_followed() {
        use std::io::{Read, Write};
        let target = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        target.set_nonblocking(true).unwrap();
        let to = target.local_addr().unwrap();
        let service = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}/", service.local_addr().unwrap());
        let served = std::thread::spawn(move || {
            let (mut c, _) = service.accept().unwrap();
            let mut got = Vec::new();
            let mut buf = [0u8; 1024];
            while !got.ends_with(b"body") {
                let n = c.read(&mut buf).unwrap();
                assert!(n > 0, "closed early");
                got.extend_from_slice(&buf[..n]);
            }
            write!(c, "HTTP/1.1 302 Found\r\nLocation: http://{to}/\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").unwrap();
        });
        let response = agent().post(&url).send(&b"body"[..]).unwrap();
        served.join().unwrap();
        assert_eq!(response.status().as_u16(), 302);
        assert!(target.accept().is_err(), "it went where the redirect pointed");
    }
}
