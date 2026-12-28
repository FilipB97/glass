//! What the iOS app asks a computer's web server: to wake another, to let a company account
//! in, and for its console. A web page does these from the computer's own page; an app has to
//! see to it that nothing secret goes over plain HTTP. All blocking.

use std::net::IpAddr;

use anyhow::{Context, Result, bail, ensure};
use serde_json::{Value, json};

use super::{Target, net, prefs};

/// Whether passwords and passes may go to this address: encrypted, or on this device.
pub fn private(target: &Target, base: &str) -> bool {
    base.starts_with("https://") || here(target, base)
}

fn here(target: &Target, base: &str) -> bool {
    target.at.is_some_and(|ip| ip.is_loopback()) || net::is_this_device(base)
}

/// The address as a browser on this device can open it. One that's heard on the network is
/// only reached by its name with help a browser doesn't have.
fn in_browser(target: &Target, base: &str) -> Option<String> {
    match target.at {
        None => private(target, base).then(|| base.to_string()),
        Some(IpAddr::V4(ip)) if ip.is_loopback() => Some(format!("http://{ip}:{}", base.rsplit_once(':')?.1)),
        Some(_) => None,
    }
}

fn reach(target: &Target) -> Result<(ureq::Agent, String, Value)> {
    ensure!(target.remote.is_none(), "{} is only reached from anywhere.", target.name);
    net::site(target)
}

/// The addresses its network cards have, to wake it by later.
pub fn macs(target: &Target) -> Result<Vec<String>> {
    let (_, _, config) = reach(target)?;
    Ok(config["macs"].as_array().into_iter().flatten().filter_map(|m| m.as_str().map(str::to_string)).collect())
}

/// Has a computer send the wake-up for these network addresses.
pub fn wake(rt: &tokio::runtime::Runtime, by: &Target, macs: &[String]) -> Result<()> {
    ensure!(!macs.is_empty(), "nothing to wake");
    // Its web server does it without a session, which people there would see come and go.
    if by.remote.is_none()
        && let Ok((agent, base, _)) = net::site(by)
        && private(by, &base)
    {
        let token = by.token.clone().or_else(|| prefs::load(&by.dns).token);
        let sent = macs.iter().all(|mac| {
            let mut r = agent.post(format!("{base}/admin/api/wake"));
            if let Some(t) = &token {
                r = r.header("authorization", format!("Bearer {t}"));
            }
            r.send_json(json!({ "target": mac })).is_ok_and(|r| r.status().is_success())
        });
        if sent {
            return Ok(());
        }
    }
    rt.block_on(net::ask_to_wake(by, macs))
}

/// The company sign-ins it takes from here: `{sso, ldap, why}`. `why`: it has one, but not
/// for this app: "old" (its Glass is), or "open" (nothing's encrypted at this address).
pub fn ways(target: &Target) -> Result<Value> {
    let none = json!({ "sso": false, "ldap": false, "why": null });
    if target.remote.is_some() {
        return Ok(none);
    }
    let (_, base, config) = net::site(target)?;
    let (sso, ldap) = (config["sso"] == true, config["ldap"] == true);
    if !sso && !ldap {
        return Ok(none);
    }
    if !private(target, &base) {
        return Ok(json!({ "sso": false, "ldap": false, "why": "open" }));
    }
    let app = config["ssoApp"] == true;
    let page = in_browser(target, &base).is_some();
    let why = (sso && !ldap && !(app && page)).then_some(if app { "open" } else { "old" });
    Ok(json!({ "sso": sso && app && page, "ldap": ldap, "why": why }))
}

/// The page to sign in on, and the secret to finish with.
pub fn sso_start(target: &Target) -> Result<Value> {
    let (_, base, _) = reach(target)?;
    let base = in_browser(target, &base).context("Single sign-on doesn't work at this address.")?;
    let mut raw = [0u8; 32];
    crate::control::getrandom(&mut raw)?;
    let verifier = crate::remote::b64url(&raw);
    let challenge = crate::remote::b64url(ring::digest::digest(&ring::digest::SHA256, verifier.as_bytes()).as_ref());
    Ok(json!({ "url": format!("{base}/sso/start?app={challenge}"), "verifier": verifier }))
}

pub fn sso_finish(target: &Target, code: &str, verifier: &str) -> Result<()> {
    sign_in(target, "/sso/app", json!({ "code": code, "verifier": verifier }))
}

pub fn directory(target: &Target, user: &str, password: &str) -> Result<()> {
    sign_in(target, "/sso/ldap", json!({ "user": user, "password": password }))
}

/// The pass it answers with is kept, as one from a link: the next connection uses it.
fn sign_in(target: &Target, path: &str, what: Value) -> Result<()> {
    let (agent, base, _) = reach(target)?;
    ensure!(private(target, &base), "This address isn't encrypted.");
    let answer: Value = agent.post(format!("{base}{path}")).send_json(what)?.body_mut().read_json().unwrap_or_default();
    let (Some(pass), Some(expires)) = (answer["pass"].as_str(), answer["expires"].as_u64()) else {
        bail!("{}", answer["error"].as_str().unwrap_or("Sign-in didn't work. Try again."));
    };
    prefs::update(&target.dns, |m| (m.pass, m.token) = (Some((pass.to_string(), expires)), None));
    Ok(())
}

/// The console's page, and the cookie that signs this device in there; null where its owner's
/// tailnet does that by itself. The access token goes no further than this.
pub fn console(target: &Target) -> Result<Value> {
    let (agent, base, _) = reach(target)?;
    let page = in_browser(target, &base).context("The console only opens over Tailscale.")?;
    let url = format!("{page}/admin/");
    if agent.get(format!("{base}/admin/api/state")).call()?.status().is_success() {
        return Ok(json!({ "url": url, "cookie": null }));
    }
    let token = target.token.clone().or_else(|| prefs::load(&target.dns).token).context("The console is only for its owner.")?;
    let r = agent.get(format!("{base}/admin/auth")).query("t", &token).call()?;
    let cookie = r.headers().get("set-cookie").and_then(|c| c.to_str().ok()).and_then(|c| c.split(';').next()?.split_once('=')).context("The console is only for its owner.")?;
    Ok(json!({ "url": url, "cookie": { "name": cookie.0.trim(), "value": cookie.1 } }))
}
