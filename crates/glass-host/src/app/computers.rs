//! Your other computers, each once, however many ways there are to it: on the tailnet, on
//! your account, on this network, or opened before.

use super::Store;
use super::data::Machine;
use crate::viewer::Target;

#[derive(Clone, Debug, PartialEq)]
pub enum Place {
    Tailscale,
    Network,
    Account,
    /// At an address it had before.
    Before,
}

impl Place {
    pub fn label(&self) -> &'static str {
        match self {
            Place::Tailscale => "Tailscale",
            Place::Network => "This network",
            Place::Account => "Your account",
            Place::Before => "Opened before",
        }
    }
}

#[derive(Clone, Debug)]
pub struct Computer {
    /// Stays the same while it's found the same way.
    pub id: String,
    pub name: String,
    pub os: String,
    /// The ways to it that work now, best first. None: it's off or asleep.
    pub ways: Vec<Target>,
    pub place: Place,
    /// Everything it's remembered by (`viewer::prefs`, `viewer::devices`).
    pub known_as: Vec<String>,
    /// Its tailnet name, when it can be woken.
    pub wake: Option<String>,
    /// Its id among the computers opened before, to forget it.
    pub saved: Option<String>,
}

impl Computer {
    pub fn online(&self) -> bool {
        !self.ways.is_empty()
    }
}

/// A tailnet's name for a computer called this.
fn tailnet_name(name: &str) -> String {
    let dashed: String = name.to_lowercase().replace(['\'', '’'], "").chars().map(|c| if c.is_ascii_alphanumeric() { c } else { '-' }).collect();
    dashed.split('-').filter(|p| !p.is_empty()).collect::<Vec<_>>().join("-")
}

/// Takes the first that fits out of the list.
fn take<T>(list: &mut Vec<T>, fits: impl Fn(&T) -> bool) -> Option<T> {
    list.iter().position(fits).map(|i| list.remove(i))
}

fn target(name: &str, dns: &str, at: Option<std::net::IpAddr>) -> Target {
    Target { name: name.into(), dns: dns.into(), is_self: false, token: None, link: None, remote: None, typed: None, at }
}

fn anywhere(base: &str, c: &crate::account::Computer) -> Option<Target> {
    let mut t = Target::from_url(&format!("{}/app/#r={}", base.trim_end_matches('/'), c.key))?;
    t.name = c.name.clone();
    Some(t)
}

type Saved = crate::viewer::saved::Computer;

fn merge(
    base: &str,
    tailnet: &[Machine],
    mut account: Vec<crate::account::Computer>,
    saved: &[Saved],
    reach: &std::collections::HashMap<String, std::net::IpAddr>,
    mut nearby: Vec<crate::nearby::Found>,
) -> Vec<Computer> {
    let mut out = Vec::new();
    // This one isn't a computer to go to.
    for m in tailnet.iter().filter(|m| m.is_self) {
        nearby.retain(|f| !at_name(&f.url, &m.dns));
    }
    for m in tailnet.iter().filter(|m| !m.is_self) {
        let label = m.dns.split('.').next().unwrap_or_default();
        let on_account = take(&mut account, |a| tailnet_name(&a.name) == label);
        let heard = take(&mut nearby, |f| at_name(&f.url, &m.dns));
        let by_key = on_account.as_ref().and_then(|a| anywhere(base, a));
        if let Some(a) = &on_account {
            let id = crate::nearby::id_for(&a.key);
            nearby.retain(|f| f.id != id);
        }
        let name = on_account.as_ref().map_or(&m.name, |a| &a.name).clone();
        let mut ways = Vec::new();
        ways.extend(m.online.then(|| target(&name, &m.dns, None)));
        ways.extend(by_key.clone().filter(|_| on_account.as_ref().is_some_and(|a| a.online)));
        ways.extend(heard.as_ref().map(|f| target(&name, &f.url, Some(f.at))));
        out.push(Computer {
            id: format!("tailnet:{}", m.dns),
            os: m.os.clone(),
            place: if m.online {
                Place::Tailscale
            } else if heard.is_some() {
                Place::Network
            } else {
                Place::Account
            },
            known_as: std::iter::once(m.dns.clone()).chain(by_key.map(|t| t.dns)).chain(heard.map(|f| f.url)).collect(),
            wake: m.wakeable.then(|| m.dns.clone()),
            saved: None,
            name,
            ways,
        });
    }
    for s in saved {
        // Kept by its tailnet name: listed above.
        if tailnet.iter().any(|m| at_name(&s.url, &m.dns)) {
            nearby.retain(|f| f.id != s.id);
            continue;
        }
        let heard = take(&mut nearby, |f| f.id == s.id);
        let on_account = take(&mut account, |a| crate::nearby::id_for(&a.key) == s.id);
        let by_key = on_account.as_ref().and_then(|a| anywhere(base, a));
        let at = heard.as_ref().map(|f| f.at).or_else(|| reach.get(&s.id).copied());
        let mut ways = Vec::new();
        ways.extend(at.map(|at| target(&s.name, &s.url, Some(at))));
        ways.extend(by_key.clone().filter(|_| on_account.as_ref().is_some_and(|a| a.online)));
        out.push(Computer {
            id: format!("saved:{}", s.id),
            name: s.name.clone(),
            os: s.os.clone(),
            place: if heard.is_some() {
                Place::Network
            } else if at.is_none() && !ways.is_empty() {
                Place::Account
            } else {
                Place::Before
            },
            ways,
            known_as: std::iter::once(s.url.clone()).chain(by_key.map(|t| t.dns)).collect(),
            wake: None,
            saved: Some(s.id.clone()),
        });
    }
    for a in account {
        let id = crate::nearby::id_for(&a.key);
        let heard = take(&mut nearby, |f| f.id == id);
        let by_key = anywhere(base, &a);
        let mut ways = Vec::new();
        ways.extend(heard.as_ref().map(|f| target(&a.name, &f.url, Some(f.at))));
        ways.extend(by_key.clone().filter(|_| a.online));
        out.push(Computer {
            id: format!("key:{}", a.key),
            os: heard.as_ref().map(|f| f.os.clone()).unwrap_or_default(),
            place: if heard.is_some() { Place::Network } else { Place::Account },
            known_as: by_key.map(|t| t.dns).into_iter().chain(heard.map(|f| f.url)).collect(),
            name: a.name,
            ways,
            wake: None,
            saved: None,
        });
    }
    for f in nearby {
        out.push(Computer {
            id: format!("saved:{}", f.id),
            ways: vec![target(&f.name, &f.url, Some(f.at))],
            place: Place::Network,
            known_as: vec![f.url],
            name: f.name,
            os: f.os,
            wake: None,
            saved: None,
        });
    }
    out.sort_by_key(|c| (!c.online(), c.name.to_lowercase(), c.id.clone()));
    out
}

/// Whether a web address is this tailnet name's.
fn at_name(url: &str, dns: &str) -> bool {
    url == format!("https://{dns}") || url.starts_with(&format!("https://{dns}:"))
}

impl Store {
    /// The other computers to open, each once: the ones that answer first.
    pub fn computers(&self) -> Vec<Computer> {
        let account = self.account.iter().flatten().filter(|c| Some(&c.key) != self.own_key.as_ref()).cloned().collect();
        merge(&crate::remote::base(), &self.machines, account, &self.saved, &self.reach, self.nearby.clone())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const BASE: &str = "https://glassdesk.dev";

    fn machine(name: &str, online: bool) -> Machine {
        Machine { name: name.into(), dns: format!("{name}.tail1.ts.net"), os: "macOS".into(), online, is_self: false, wakeable: !online }
    }
    fn on_account(name: &str, key: &str, online: bool) -> crate::account::Computer {
        crate::account::Computer { id: name.into(), key: key.into(), name: name.into(), online }
    }
    fn found(id: &str, url: &str) -> crate::nearby::Found {
        crate::nearby::Found { id: id.into(), name: "Studio".into(), os: "macos".into(), url: url.into(), at: [192, 168, 1, 20].into() }
    }
    fn opened(id: &str, url: &str) -> Saved {
        Saved { id: id.into(), name: "Studio".into(), os: "macos".into(), url: url.into(), key: String::new(), addrs: vec![], names: vec![], last: 0 }
    }

    #[test]
    fn one_computer_found_every_way_is_one_tile() {
        let key = "studiokey";
        let id = crate::nearby::id_for(key);
        let all = merge(
            BASE,
            &[machine("studio", true)],
            vec![on_account("Studio", key, true)],
            &[opened(&id, "https://studio.tail1.ts.net:8080")],
            &Default::default(),
            vec![found(&id, "https://studio.tail1.ts.net:8080")],
        );
        assert_eq!(all.len(), 1, "{all:?}");
        assert_eq!(all[0].place, Place::Tailscale);
        assert_eq!(all[0].ways.len(), 3);
        assert_eq!(all[0].ways[0].dns, "studio.tail1.ts.net");
    }

    #[test]
    fn without_a_tailnet_the_short_way_comes_first() {
        let key = "studiokey";
        let id = crate::nearby::id_for(key);
        let url = "http://glass-1.local:8080";
        for saved in [vec![], vec![opened(&id, url)]] {
            let all = merge(BASE, &[], vec![on_account("Studio", key, true)], &saved, &Default::default(), vec![found(&id, url)]);
            assert_eq!(all.len(), 1, "{all:?}");
            assert_eq!(all[0].place, Place::Network);
            assert!(all[0].ways[0].at.is_some() && all[0].ways[1].remote.is_some());
        }
    }

    #[test]
    fn asleep_ones_come_last_and_this_one_not_at_all() {
        let mut me = machine("aaa", true);
        me.is_self = true;
        let all = merge(BASE, &[me, machine("abc", false), machine("xyz", true)], vec![], &[opened("9", "http://glass-9.local:8080")], &Default::default(), vec![]);
        assert_eq!(all.iter().map(|c| (c.name.as_str(), c.online())).collect::<Vec<_>>(), [("xyz", true), ("abc", false), ("Studio", false)]);
        assert_eq!(all[1].wake.as_deref(), Some("abc.tail1.ts.net"));
        assert_eq!(all[2].saved.as_deref(), Some("9"));
    }

    #[test]
    fn names_as_a_tailnet_writes_them() {
        assert_eq!(tailnet_name("Sam’s MacBook Pro (2)"), "sams-macbook-pro-2");
    }
}
