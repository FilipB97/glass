//! Linux: sysfs, procfs and udev's database, which anyone may read. Everything here takes the
//! root it reads under and what the few calls and tools said, so it's tested anywhere; what
//! only runs on Linux is in `linux/native.rs`.
//!
//! Left out, for needing root: a drive's own health and wear.

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};

use super::Item;
use super::facts::{Battery, Computer, Display, Drive, Facts, Graphics, List, Module, Network, Usb, Volume, Wifi, bytes, clean, usb_best, usb_kind};

#[cfg(target_os = "linux")]
mod native;
#[cfg(target_os = "linux")]
pub use native::{Reader, watch};

/// What isn't in a file.
pub struct Asked<'a> {
    /// Free and all the bytes of what's mounted there.
    pub space: &'a dyn Fn(&str) -> Option<(u64, u64)>,
    /// `iw dev … link`.
    pub iw: &'a dyn Fn(&str) -> Option<String>,
    /// The most a network adapter can do, bits a second.
    pub fastest: &'a dyn Fn(&str) -> Option<u64>,
    /// `xrandr --current`, on X11.
    pub xrandr: Option<String>,
    pub bluetooth: Vec<Item>,
}

/// A place in sysfs.
#[derive(Clone)]
struct Dir(PathBuf);

impl Dir {
    fn at(&self, path: &str) -> Dir {
        Dir(self.0.join(path))
    }
    fn text(&self, file: &str) -> Option<String> {
        let s = String::from_utf8_lossy(&std::fs::read(self.0.join(file)).ok()?).trim_matches(|c: char| c.is_whitespace() || c == '\0').to_owned();
        (!s.is_empty()).then_some(s)
    }
    fn number(&self, file: &str) -> Option<i64> {
        self.text(file)?.parse().ok()
    }
    fn positive(&self, file: &str) -> Option<u64> {
        self.number(file).and_then(|n| u64::try_from(n).ok()).filter(|n| *n > 0)
    }
    fn hex(&self, file: &str) -> Option<u64> {
        u64::from_str_radix(self.text(file)?.trim_start_matches("0x"), 16).ok()
    }
    /// What's in it, by name.
    fn list(&self, dir: &str) -> Vec<(String, Dir)> {
        let mut all: Vec<_> = std::fs::read_dir(self.0.join(dir)).into_iter().flatten().flatten().map(|e| (e.file_name().to_string_lossy().into_owned(), Dir(e.path()))).collect();
        all.sort_by(|a, b| a.0.cmp(&b.0));
        all
    }
    fn exists(&self, path: &str) -> bool {
        self.0.join(path).exists()
    }
    /// Where it really is: what it hangs from is in the path.
    fn real(&self) -> PathBuf {
        self.0.canonicalize().unwrap_or_else(|_| self.0.clone())
    }
    /// The name of what a link points to.
    fn target(&self, link: &str) -> Option<String> {
        Some(std::fs::read_link(self.0.join(link)).ok()?.file_name()?.to_string_lossy().into_owned())
    }
}

/// What makers leave in the firmware when they don't fill it in.
fn filled(s: String) -> Option<String> {
    let low = s.to_lowercase();
    let blank = ["to be filled", "system product name", "system version", "system manufacturer", "default string", "not specified", "not applicable", "unknown", "o.e.m", "invalid", "none"].iter().any(|b| low.contains(b));
    (!blank && !low.chars().all(|c| "0.- x".contains(c))).then_some(s)
}

pub fn facts(root: &Path, asked: &Asked) -> Facts {
    let root = Dir(root.to_owned());
    let usb = usb(&root);
    let (battery, adapter) = power(&root);
    Facts {
        computer: computer(&root),
        battery,
        adapter,
        heat: None,
        sensors: sensors(&root),
        drives: drives(&root, &usb, asked),
        displays: asked.xrandr.as_deref().map(|x| xrandr(x, &root)).filter(|d| !d.is_empty()).unwrap_or_else(|| displays(&root)),
        thunderbolt: thunderbolt(&root),
        bluetooth: asked.bluetooth.clone(),
        networks: networks(&root, asked),
        sound: sound(&root),
        cameras: cameras(&root),
        cards: cards(&root),
        usb,
    }
}

fn computer(root: &Dir) -> Computer {
    let dmi = root.at("sys/class/dmi/id");
    let get = |f: &str| dmi.text(f).and_then(filled);
    let maker = get("sys_vendor");
    // Lenovo's product name is a code, and its version the name people know.
    let (name, code) = match (get("product_name"), get("product_version")) {
        (Some(code), Some(name)) if maker.as_deref() == Some("LENOVO") => (Some(name), Some(code)),
        (name, _) => (name, None),
    };
    let model = match (maker, name) {
        (Some(m), Some(n)) if !n.to_lowercase().starts_with(&m.to_lowercase()) => format!("{m} {n}"),
        (_, Some(n)) => n,
        (Some(m), None) => m,
        // A board with no firmware to ask (a Raspberry Pi).
        _ => root.text("proc/device-tree/model").unwrap_or_default(),
    };
    let modules = modules(root);
    let installed: u64 = modules.0.iter().map(|m| m.size).sum();
    Computer {
        model,
        code,
        firmware: get("bios_version"),
        cores: cores(root),
        chip: root.text("proc/cpuinfo").and_then(|c| c.lines().find_map(|l| Some(l.strip_prefix("model name")?.split_once(':')?.1.trim().to_owned()))),
        // (What the kernel has to share out is a little less than what's in the computer.)
        memory: Some(installed).filter(|m| *m > 0).or_else(|| Some(root.text("proc/meminfo")?.lines().find_map(|l| l.strip_prefix("MemTotal:"))?.split_whitespace().next()?.parse::<u64>().ok()? * 1024)),
        modules: modules.0,
        slots: modules.1,
        graphics: graphics(root),
        ..Default::default()
    }
}

/// Cores, not threads, and which are which where there are two kinds.
fn cores(root: &Dir) -> Option<String> {
    let cpus = root.at("sys/devices/system/cpu");
    let core = |cpu: u32| {
        let t = cpus.at(&format!("cpu{cpu}/topology"));
        Some((t.number("physical_package_id")?, t.number("core_id")?))
    };
    let count = |list: String| ranges(&list).into_iter().filter_map(core).collect::<BTreeSet<_>>().len();
    let kind = |k: &str| root.text(&format!("sys/devices/{k}/cpus")).map(count).filter(|n| *n > 0);
    match (kind("cpu_core"), kind("cpu_atom")) {
        (Some(p), Some(e)) => Some(format!("{p} performance and {e} efficiency")),
        _ => cpus.text("present").map(count).filter(|n| *n > 0).map(|n| n.to_string()),
    }
}

/// "0-3,8": 0, 1, 2, 3 and 8.
fn ranges(s: &str) -> Vec<u32> {
    s.split(',')
        .filter_map(|r| {
            let (a, b) = r.split_once('-').unwrap_or((r, r));
            Some(a.trim().parse::<u32>().ok()?..=b.trim().parse::<u32>().ok()?.min(4095))
        })
        .flatten()
        .collect()
}

/// The memory modules, and how many there's room for: udev reads them from the firmware as
/// root when the computer starts, and leaves them for all to see.
fn modules(root: &Dir) -> (Vec<Module>, Option<u32>) {
    let said = root.text("run/udev/data/+dmi:id").unwrap_or_default();
    let all: BTreeMap<&str, &str> = said.lines().filter_map(|l| l.strip_prefix("E:")?.split_once('=')).collect();
    let slots = all.get("MEMORY_ARRAY_NUM_DEVICES").and_then(|n| n.parse::<u32>().ok());
    let modules = (0..slots.unwrap_or(0).min(64))
        .filter_map(|i| {
            let get = |what: &str| all.get(format!("MEMORY_DEVICE_{i}_{what}").as_str()).map(|v| v.to_string());
            let speed = |what: &str| get(what)?.parse().ok().filter(|s| *s > 0);
            Some(Module {
                size: get("SIZE")?.parse().ok().filter(|s| *s > 0)?,
                place: get("LOCATOR").and_then(filled).unwrap_or_default(),
                kind: get("TYPE").and_then(filled),
                speed: speed("CONFIGURED_SPEED_MTS"),
                rated: speed("SPEED_MTS"),
                maker: get("MANUFACTURER").and_then(filled),
            })
        })
        .collect();
    (modules, slots)
}

/// A PCI device's name, from the list every distribution has.
fn pci_name(ids: &str, vendor: u64, device: u64) -> Option<String> {
    let (vendor, device) = (format!("{vendor:04x}  "), format!("\t{device:04x}  "));
    let mut lines = ids.lines().skip_while(|l| !l.starts_with(&vendor));
    let maker = lines.next()?.get(vendor.len()..)?;
    let name = lines.take_while(|l| l.starts_with('\t') || l.starts_with('#') || l.is_empty()).find_map(|l| l.strip_prefix(device.as_str()))?;
    // "GA104 [GeForce RTX 3070]": the name in the shop is the one in brackets.
    let short = |s: &str| s.split_once('[').and_then(|(_, r)| r.rsplit_once(']')).map_or(s, |(n, _)| n).to_owned();
    let maker = short(maker);
    Some(format!("{} {}", maker.split([' ', '/']).next().unwrap_or_default(), short(name)))
}

fn pci_ids(root: &Dir) -> String {
    ["usr/share/hwdata/pci.ids", "usr/share/misc/pci.ids"].iter().find_map(|p| root.text(p)).unwrap_or_default()
}

fn graphics(root: &Dir) -> Vec<Graphics> {
    let ids = pci_ids(root);
    root.list("sys/class/drm")
        .into_iter()
        .filter(|(n, _)| n.strip_prefix("card").is_some_and(|n| n.parse::<u32>().is_ok()))
        .filter_map(|(_, card)| {
            let device = card.at("device");
            let vendor = device.hex("vendor")?;
            let maker = match vendor {
                0x8086 => "Intel",
                0x10de => "NVIDIA",
                0x1002 => "AMD",
                _ => "",
            };
            let name = pci_name(&ids, vendor, device.hex("device")?).unwrap_or_else(|| format!("{maker} graphics").trim().to_owned());
            // (amdgpu tells how much memory of its own it has.)
            let memory = device.positive("mem_info_vram_total").map(|b| super::facts::memory(b));
            Some(Graphics { name, cores: None, memory, driver: device.target("driver") })
        })
        .collect()
}

/// The USB device something hangs from, by its path: the last one on the way ("1-2.3").
fn usb_above(path: &Path) -> Option<String> {
    let port = |s: &str| s.split_once('-').is_some_and(|(bus, ports)| bus.parse::<u32>().is_ok() && !ports.is_empty() && ports.split('.').all(|p| p.parse::<u32>().is_ok()));
    // Only what's under a bus ("usb1"): others have names like these too.
    let mut parts = path.components().map(|c| c.as_os_str().to_string_lossy()).skip_while(|p| !p.strip_prefix("usb").is_some_and(|n| n.parse::<u32>().is_ok()));
    parts.next()?;
    parts.take_while(|p| port(p)).last().map(|p| p.into_owned())
}

fn usb(root: &Dir) -> Vec<Usb> {
    root.list("sys/bus/usb/devices")
        .into_iter()
        // (Those with a colon are a device's functions, "usb1" is the bus itself.)
        .filter(|(n, _)| n.contains('-') && !n.contains(':'))
        .map(|(name, d)| {
            let functions: Vec<u64> = d.list("").into_iter().filter(|(n, _)| n.starts_with(&format!("{name}:"))).filter_map(|(_, f)| f.hex("bInterfaceClass")).collect();
            let now = d.text("speed").and_then(|s| s.parse::<f64>().ok()).map(|m| (m * 1e6) as u64);
            Usb {
                id: format!("usb-{name}"),
                parent: name.rsplit_once('.').map(|(hub, _)| format!("usb-{hub}")),
                name: d.text("product").unwrap_or_default(),
                maker: d.text("manufacturer").filter(|m| !m.starts_with("Linux")),
                kind: usb_kind(d.hex("bDeviceClass").unwrap_or(0), &functions),
                now,
                best: std::fs::read(d.0.join("bos_descriptors")).ok().and_then(|b| usb_best(&b)),
                milliamps: d.text("bMaxPower").and_then(|p| p.strip_suffix("mA")?.parse().ok()),
            }
        })
        .collect()
}

struct Mount {
    /// "nvme0n1p2", "dm-0".
    device: String,
    at: String,
    writable: bool,
}

fn mounts(root: &Dir) -> Vec<Mount> {
    let mut seen = BTreeSet::new();
    root.text("proc/self/mounts")
        .unwrap_or_default()
        .lines()
        .filter_map(|l| {
            let mut w = l.split(' ');
            let (device, at, _, options) = (w.next()?.strip_prefix("/dev/")?, w.next()?.replace("\\040", " "), w.next()?, w.next()?);
            // (/dev/mapper/root is a link to ../dm-0.)
            let device = root.at("dev").target(device).unwrap_or_else(|| device.to_owned());
            // Those it starts from are no one's.
            let own = ["/boot", "/efi", "/snap/", "/var/lib/", "/var/snap/"].iter().any(|p| at.starts_with(p));
            Some(Mount { device, at, writable: options.split(',').any(|o| o == "rw") }).filter(|_| !own)
        })
        // One volume can be mounted in many places (btrfs, flatpak): the first is its own.
        .filter(|m| seen.insert(m.device.clone()))
        .collect()
}

/// The disks something is on: a partition's, or those under an encrypted or joined volume.
fn disks_of(root: &Dir, device: &str, disks: &[String], depth: u32) -> Vec<String> {
    if let Some(d) = disks.iter().find(|d| *d == device || root.exists(&format!("sys/block/{d}/{device}"))) {
        return vec![d.clone()];
    }
    if depth > 4 {
        return Vec::new();
    }
    root.list(&format!("sys/block/{device}/slaves")).into_iter().flat_map(|(n, _)| disks_of(root, &n, disks, depth + 1)).collect()
}

fn celsius(milli: i64) -> Option<i32> {
    Some((milli as f64 / 1000.0).round() as i32).filter(|c| (1..150).contains(c))
}

fn drives(root: &Dir, usb: &[Usb], asked: &Asked) -> Vec<Drive> {
    const NOT: [&str; 8] = ["loop", "ram", "zram", "dm-", "md", "sr", "nbd", "fd"];
    let blocks: Vec<(String, Dir)> = root
        .list("sys/block")
        .into_iter()
        // (An eMMC's boot partitions are disks of their own.)
        .filter(|(n, d)| !NOT.iter().any(|p| n.starts_with(p)) && !n.contains("boot") && !n.contains("rpmb") && d.positive("size").is_some())
        .collect();
    let names: Vec<String> = blocks.iter().map(|(n, _)| n.clone()).collect();
    let mut volumes: BTreeMap<String, Vec<Volume>> = BTreeMap::new();
    for m in mounts(root) {
        let on = disks_of(root, &m.device, &names, 0);
        // One over several disks is on none of them.
        if let ([disk], Some((free, total))) = (&on[..], (asked.space)(&m.at)) {
            let name = m.at.rsplit('/').next().filter(|n| !n.is_empty()).unwrap_or("System").to_owned();
            volumes.entry(disk.clone()).or_default().push(Volume { name, free, total, writable: m.writable });
        }
    }
    blocks
        .into_iter()
        .map(|(id, d)| {
            let path = d.real();
            let device = d.at("device");
            let on = usb_above(&path).and_then(|u| usb.iter().find(|x| x.id == format!("usb-{u}")));
            let ata = path.components().any(|c| c.as_os_str().to_string_lossy().starts_with("ata"));
            let (how, internal) = if on.is_some() {
                ("USB", false)
            } else if id.starts_with("nvme") {
                ("NVMe", true)
            } else if id.starts_with("mmcblk") {
                if device.text("type").as_deref() == Some("SD") { ("SD card", false) } else { ("eMMC", true) }
            } else if ata {
                ("SATA", true)
            } else {
                ("", d.number("removable") != Some(1))
            };
            let vendor = device.text("vendor").filter(|v| v != "ATA" && !v.starts_with("0x"));
            let model = device.text("model").or_else(|| device.text("name"));
            // Under the drive itself, or under its own folder of them.
            let hot = ["", "hwmon"].iter().flat_map(|w| device.list(w)).filter(|(n, _)| n.strip_prefix("hwmon").is_some_and(|n| n.parse::<u32>().is_ok())).find_map(|(_, h)| celsius(h.number("temp1_input")?));
            Drive {
                name: [vendor, model].into_iter().flatten().collect::<Vec<_>>().join(" "),
                internal,
                how: how.into(),
                // (Of a USB one it's the adapter that says so, and most say it turns.)
                solid: d.number("queue/rotational").filter(|_| on.is_none()).map(|r| r == 0),
                size: d.positive("size").map(|s| s * 512),
                volumes: volumes.remove(&id).unwrap_or_default(),
                temperature: hot,
                link: on.and_then(|u| Some((u.now?, u.best))),
                id,
                ..Default::default()
            }
        })
        .collect()
}

/// The display's name, from what it says about itself (EDID 1.4, 3.10.3). Its serial number is
/// in there as well, and stays there.
fn edid_name(edid: &[u8]) -> Option<String> {
    (0..4).filter_map(|i| edid.get(54 + i * 18..72 + i * 18)).find(|d| d[..4] == [0, 0, 0, 0xfc]).map(|d| clean(&String::from_utf8_lossy(&d[5..])))
}

/// "card1-HDMI-A-1": the plug, and how it's called elsewhere.
fn plug(connector: &str) -> (&'static str, bool) {
    let kinds = [("eDP", "", true), ("LVDS", "", true), ("DSI", "", true), ("HDMI", "HDMI", false), ("DP", "DisplayPort", false), ("DVI", "DVI", false), ("VGA", "VGA", false)];
    kinds.into_iter().find(|(k, ..)| connector.contains(k)).map_or(("", false), |(_, name, own)| (name, own))
}

fn connectors(root: &Dir) -> Vec<(String, Dir)> {
    root.list("sys/class/drm")
        .into_iter()
        .filter_map(|(n, d)| Some((n.split_once('-').filter(|(c, _)| c.starts_with("card"))?.1.to_owned(), d)))
        .filter(|(_, d)| d.text("status").as_deref() == Some("connected") && d.text("enabled").as_deref() != Some("disabled"))
        .collect()
}

fn display(connector: &str, d: Option<&Dir>) -> Display {
    let (how, builtin) = plug(connector);
    let name = d.and_then(|d| edid_name(&std::fs::read(d.0.join("edid")).ok()?)).filter(|n| !n.is_empty());
    Display {
        id: format!("display-{connector}"),
        name: name.unwrap_or_else(|| if builtin { "Built-in display".into() } else { "Display".into() }),
        builtin,
        how: Some(how.to_owned()).filter(|h| !h.is_empty()),
        ..Default::default()
    }
}

/// On Wayland only the desktop knows what size and how fast each runs: just what's connected.
fn displays(root: &Dir) -> Vec<Display> {
    connectors(root).iter().map(|(n, d)| display(n, Some(d))).collect()
}

/// `xrandr --current`: "DP-1 connected primary 3840x2160+0+0 …", then a line for each size with
/// its rates, "*" after the one it runs at.
fn xrandr(said: &str, root: &Dir) -> Vec<Display> {
    let known = connectors(root);
    let mut out: Vec<Display> = Vec::new();
    let mut open = false;
    for line in said.lines() {
        if !line.starts_with(char::is_whitespace) {
            let mut words = line.split(' ');
            let name = words.next().unwrap_or_default();
            open = words.next() == Some("connected") && !name.starts_with("XWAYLAND");
            if open {
                // Some drivers say HDMI-1 for HDMI-A-1.
                let d = known.iter().find(|(n, _)| n == name || n.replace("HDMI-A-", "HDMI-") == name).map(|(_, d)| d);
                out.push(Display { main: line.contains(" primary "), ..display(name, d) });
            }
        } else if let (true, Some(d)) = (open, out.last_mut())
            && line.contains('*')
        {
            let mut words = line.split_whitespace();
            d.size = words.next().and_then(|s| s.split_once('x')).and_then(|(w, h)| Some((w.parse().ok()?, h.parse().ok()?)));
            let rate = |w: &str| w.trim_end_matches(['*', '+']).parse::<f64>().ok();
            let rates: Vec<&str> = words.collect();
            d.hz = rates.iter().find(|r| r.contains('*')).and_then(|r| rate(r));
            d.best_hz = rates.iter().filter_map(|r| rate(r)).max_by(f64::total_cmp);
        }
    }
    // One that's connected but off has no size.
    out.retain(|d| d.size.is_some());
    out
}

fn thunderbolt(root: &Dir) -> Vec<Item> {
    root.list("sys/bus/thunderbolt/devices")
        .into_iter()
        // "0-1", "0-301": what's plugged in. "0-0" is the computer's own end.
        .filter(|(n, d)| n.split_once('-').is_some_and(|(_, r)| r != "0" && u64::from_str_radix(r, 16).is_ok()) && d.exists("device_name"))
        .map(|(n, d)| {
            let maker = d.text("vendor_name").map(|m| clean(&m));
            let speed = d.text("rx_speed").and_then(|s| s.split(' ').next()?.parse::<f64>().ok()).zip(d.number("rx_lanes")).map(|(s, lanes)| super::Speed { now: super::facts::bits((s * lanes as f64 * 1e9) as u64), best: None });
            let generation = d.number("generation").map(|g| if g >= 4 { "USB4".to_owned() } else { format!("Thunderbolt {g}") });
            Item { id: format!("tb-{n}"), kind: "thunderbolt", name: clean(&d.text("device_name").unwrap_or_default()), detail: maker.clone(), speed, facts: List::default().add("Maker", maker).add("Standard", generation).0, ..Default::default() }
        })
        .collect()
}

/// `bluetoothctl devices Connected`: "Device 00:00:5E:00:53:01 Name". The address is only for
/// asking about it.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
fn bluetooth_devices(said: &str) -> Vec<String> {
    said.lines().filter_map(|l| l.strip_prefix("Device ")?.split(' ').next().map(str::to_owned)).collect()
}

/// `bluetoothctl info …`.
fn bluetooth(said: &str, i: usize) -> Option<Item> {
    let get = |key: &str| said.lines().find_map(|l| l.trim().strip_prefix(key)?.strip_prefix(": "));
    if get("Connected") != Some("yes") {
        return None;
    }
    let level = get("Battery Percentage").and_then(|b| b.split_once('(')?.1.trim_end_matches(')').parse::<f32>().ok()).map(|p| p / 100.0);
    let kind = match get("Icon").unwrap_or_default() {
        "input-keyboard" => "keyboard",
        "input-mouse" | "input-tablet" => "mouse",
        "input-gaming" => "gamepad",
        i if i.starts_with("audio") => "headphones",
        _ => "bluetooth",
    };
    let name = Some(clean(get("Name").or_else(|| get("Alias")).unwrap_or_default())).filter(|n| !n.is_empty());
    Some(Item { id: format!("bt-{i}"), kind, name: name.unwrap_or_else(|| "Bluetooth device".into()), detail: level.map(|l| format!("Battery {}%", (l * 100.0).round())), level, ..Default::default() })
}

fn networks(root: &Dir, asked: &Asked) -> Vec<Network> {
    let real: Vec<_> = root.list("sys/class/net").into_iter().filter(|(_, d)| d.exists("device")).collect();
    let wireless = |d: &Dir| d.exists("wireless") || d.exists("phy80211");
    real.iter()
        .map(|(name, d)| {
            let wifi = wireless(d);
            let up = d.text("operstate").as_deref() == Some("up");
            let said = if wifi && up { (asked.iw)(name) } else { None };
            let (w, rate) = said.as_deref().map(iw).unwrap_or_default();
            let word = if wifi { "Wi-Fi" } else { "Ethernet" };
            // Several of a kind are told apart by the system's names for them, unless that's
            // made of the hardware address (enx0000…).
            let several = real.iter().filter(|(_, o)| wireless(o) == wifi).count() > 1;
            let shown = if several && name.len() < 12 { format!("{word} ({name})") } else { word.to_owned() };
            Network {
                id: format!("net-{}", d.number("ifindex").unwrap_or_default()),
                name: shown,
                up,
                now: if wifi { rate } else { d.positive("speed").filter(|_| up).map(|m| m * 1_000_000) },
                best: if wifi { None } else { (asked.fastest)(name) },
                full_duplex: d.text("duplex").and_then(|x| match x.as_str() { "full" => Some(true), "half" => Some(false), _ => None }),
                errors: d.number("statistics/rx_errors").zip(d.number("statistics/tx_errors")).map(|(r, t)| (r.max(0) as u64, t.max(0) as u64)),
                wifi: wifi.then_some(w),
            }
        })
        .collect()
}

/// `iw dev … link`, but for the network's name and address.
fn iw(said: &str) -> (Wifi, Option<u64>) {
    let get = |key: &str| said.lines().find_map(|l| l.trim().strip_prefix(key)?.strip_prefix(':')).map(str::trim);
    let mhz = get("freq").and_then(|f| f.parse::<f64>().ok()).map(|f| f as u32);
    let rates = [get("rx bitrate"), get("tx bitrate")];
    let says = |w: &str| rates.iter().flatten().any(|r| r.split(' ').any(|x| x.starts_with(w)));
    let standard = [("EHT-", "Wi-Fi 7 (802.11be)"), ("HE-", "Wi-Fi 6 (802.11ax)"), ("VHT-", "Wi-Fi 5 (802.11ac)"), ("MCS", "Wi-Fi 4 (802.11n)")].into_iter().find(|(w, _)| says(w)).map(|(_, s)| s.to_owned());
    let (band, channel) = match mhz {
        Some(2484) => (Some("2.4 GHz"), Some(14)),
        Some(f @ 2412..=2472) => (Some("2.4 GHz"), Some((f - 2407) / 5)),
        Some(f @ 5150..=5895) => (Some("5 GHz"), Some((f - 5000) / 5)),
        Some(f @ 5955..=7115) => (Some("6 GHz"), Some((f - 5950) / 5)),
        _ => (None, None),
    };
    let width = rates.iter().flatten().find_map(|r| r.split(' ').find_map(|w| w.strip_suffix("MHz")?.parse().ok()));
    let rate = rates[1].and_then(|r| r.split(' ').next()?.parse::<f64>().ok()).map(|m| (m * 1e6) as u64);
    (Wifi { standard, band, channel, width, signal: get("signal").and_then(|s| s.split(' ').next()?.parse().ok()), noise: None }, rate)
}

/// The most a network adapter says it can do, from its list of link modes (`ethtool.h`,
/// `ETHTOOL_LINK_MODE_*`): bit by bit, 32 to a word.
fn fastest(modes: &[u32]) -> Option<u64> {
    const MODES: [(u64, &[usize]); 9] = [
        (100_000, &[36, 37, 38, 39]),
        (50_000, &[34, 35, 40]),
        (40_000, &[23, 24, 25, 26]),
        (25_000, &[31, 32, 33]),
        (10_000, &[12, 18, 19, 20, 42, 43, 44, 45, 46]),
        (5_000, &[48]),
        (2_500, &[15, 47]),
        (1_000, &[4, 5, 17, 41]),
        (100, &[2, 3]),
    ];
    let has = |bit: usize| modes.get(bit / 32).is_some_and(|w| w >> (bit % 32) & 1 == 1);
    MODES.iter().find(|(_, bits)| bits.iter().any(|b| has(*b))).map(|(mbit, _)| mbit * 1_000_000)
}

fn power(root: &Dir) -> (Option<Battery>, Option<Option<u32>>) {
    let supplies = root.list("sys/class/power_supply");
    // A wireless mouse's is in there too.
    let own = |d: &Dir| d.text("scope").as_deref() != Some("Device");
    let mains: Vec<bool> = supplies.iter().filter(|(_, d)| own(d) && matches!(d.text("type").as_deref(), Some("Mains" | "USB"))).filter_map(|(_, d)| d.number("online").map(|o| o > 0)).collect();
    let plugged = (!mains.is_empty()).then(|| mains.contains(&true));
    let battery = supplies.iter().find(|(_, d)| own(d) && d.text("type").as_deref() == Some("Battery") && d.number("present") != Some(0)).map(|(_, d)| {
        let state = d.text("status").unwrap_or_default();
        let whole = ["energy", "charge"].iter().find_map(|k| Some((d.positive(&format!("{k}_full"))?, d.positive(&format!("{k}_full_design"))?)));
        let watts = d.positive("power_now").map(|w| w as f64 / 1e6).or_else(|| Some(d.positive("current_now")? as f64 * d.positive("voltage_now")? as f64 / 1e12));
        Battery {
            level: d.number("capacity").map(|c| c.clamp(0, 100) as f32 / 100.0),
            charging: (!state.is_empty() && state != "Unknown").then(|| state == "Charging"),
            plugged,
            cycles: d.positive("cycle_count").map(|c| c as u32),
            capacity: whole.map(|(full, new)| (full * 100 / new).min(100) as u32),
            service: false,
            watts: match state.as_str() {
                "Charging" => watts,
                "Discharging" => watts.map(|w| -w),
                _ => None,
            },
        }
    });
    let adapter = (battery.is_some() && plugged == Some(true)).then_some(None);
    (battery, adapter)
}

fn sensors(root: &Dir) -> Vec<Item> {
    let mut out = Vec::new();
    for (n, h) in root.list("sys/class/hwmon") {
        let name = h.text("name").unwrap_or_default();
        let what = match name.as_str() {
            "k10temp" | "coretemp" | "zenpower" | "cpu_thermal" => Some("Processor"),
            "amdgpu" | "nouveau" => Some("Graphics"),
            _ => None,
        };
        if let Some((what, t)) = what.zip(h.number("temp1_input").and_then(celsius)) {
            out.push(Item { id: format!("{n}-temp"), kind: "heat", name: format!("{what} temperature"), detail: Some(format!("{t} °C")), ..Default::default() });
        }
        for i in 1..=8 {
            if let Some(rpm) = h.positive(&format!("fan{i}_input")) {
                let label = h.text(&format!("fan{i}_label")).map(|l| clean(&l)).unwrap_or_else(|| if what == Some("Graphics") { "Graphics fan".into() } else { format!("Fan {i}") });
                out.push(Item { id: format!("{n}-fan{i}"), kind: "fan", name: label, detail: Some(format!("{rpm} rpm")), ..Default::default() });
            }
        }
    }
    out
}

/// " 0 [PCH            ]: HDA-Intel - HDA Intel PCH"
fn sound(root: &Dir) -> Vec<Item> {
    let said = root.text("proc/asound/cards").unwrap_or_default();
    said.lines().filter_map(|l| l.split_once("]: ")?.1.split_once(" - ")).enumerate().map(|(i, (_, name))| Item { id: format!("sound-{i}"), kind: "sound", name: clean(name), ..Default::default() }).collect()
}

fn cameras(root: &Dir) -> Vec<Item> {
    // A camera has a node for its picture and more for what's said about it.
    let first = root.list("sys/class/video4linux").into_iter().filter(|(_, d)| d.number("index") == Some(0));
    // "HD Webcam: HD Webcam"
    let names = first.filter_map(|(_, d)| d.text("name")).map(|n| clean(n.split_once(": ").filter(|(a, b)| a.starts_with(b) || b.starts_with(a)).map_or(n.as_str(), |(a, _)| a)));
    names.enumerate().map(|(i, name)| Item { id: format!("camera-{i}"), kind: "camera", name, ..Default::default() }).collect()
}

/// Cards in a slot: graphics, network and storage that aren't part of the chipset (bus 0).
/// A link rests at a lower speed when it's idle, so its speed says nothing and isn't shown.
fn cards(root: &Dir) -> Vec<Item> {
    let ids = pci_ids(root);
    root.list("sys/bus/pci/devices")
        .into_iter()
        .filter(|(n, d)| !n.contains(":00:") && matches!(d.hex("class").map(|c| c >> 16), Some(1..=3)))
        .filter_map(|(n, d)| {
            let lanes = d.positive("current_link_width");
            let most = d.positive("max_link_width");
            Some(Item {
                id: format!("card-{n}"),
                kind: "card",
                name: clean(&pci_name(&ids, d.hex("vendor")?, d.hex("device")?)?),
                detail: lanes.map(|l| format!("PCI Express ×{l}")),
                facts: List::default().add("Lanes", lanes.map(|l| l.to_string())).add("Made for", most.map(|m| format!("{m} lanes"))).add("Memory", d.positive("mem_info_vram_total").map(bytes)).0,
                ..Default::default()
            })
        })
        .collect()
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;

    /// A little sysfs of our own. Everything in it is made up.
    struct Fake(tempdir::Temp);
    mod tempdir {
        pub struct Temp(pub std::path::PathBuf);
        impl Drop for Temp {
            fn drop(&mut self) {
                let _ = std::fs::remove_dir_all(&self.0);
            }
        }
    }
    impl Fake {
        fn new(name: &str) -> Self {
            let at = std::env::temp_dir().join(format!("glass-hardware-{name}-{}", std::process::id()));
            let _ = std::fs::remove_dir_all(&at);
            std::fs::create_dir_all(&at).unwrap();
            Self(tempdir::Temp(at.canonicalize().unwrap()))
        }
        fn dir(&self) -> Dir {
            Dir(self.0.0.clone())
        }
        fn put(&self, at: &str, files: &[(&str, &str)]) -> &Self {
            let dir = self.0.0.join(at);
            std::fs::create_dir_all(&dir).unwrap();
            for (f, text) in files {
                std::fs::create_dir_all(dir.join(f).parent().unwrap()).unwrap();
                std::fs::write(dir.join(f), format!("{text}\n")).unwrap();
            }
            self
        }
        fn link(&self, from: &str, to: &str) -> &Self {
            let from = self.0.0.join(from);
            std::fs::create_dir_all(from.parent().unwrap()).unwrap();
            std::os::unix::fs::symlink(self.0.0.join(to), from).unwrap();
            self
        }
    }

    fn asked() -> Asked<'static> {
        Asked { space: &|_| Some((40_000_000_000, 500_000_000_000)), iw: &|_| None, fastest: &|_| None, xrandr: None, bluetooth: Vec::new() }
    }

    #[test]
    fn a_computer() {
        let f = Fake::new("computer");
        f.put("sys/class/dmi/id", &[("sys_vendor", "LENOVO"), ("product_name", "20XW0000US"), ("product_version", "ThinkPad X1 Carbon Gen 9"), ("bios_version", "N32ET00W")]);
        f.put("proc", &[("cpuinfo", "processor\t: 0\nmodel name\t: Example CPU @ 3.00GHz"), ("meminfo", "MemTotal:       16000000 kB")]);
        for (cpu, core) in [(0, 0), (1, 0), (2, 1), (3, 1), (4, 8), (5, 9)] {
            f.put(&format!("sys/devices/system/cpu/cpu{cpu}/topology"), &[("physical_package_id", "0"), ("core_id", &core.to_string())]);
        }
        f.put("sys/devices", &[("cpu_core/cpus", "0-3"), ("cpu_atom/cpus", "4-5"), ("system/cpu/present", "0-5")]);
        f.put("run/udev/data", &[("+dmi:id", "E:MEMORY_ARRAY_NUM_DEVICES=2\nE:MEMORY_DEVICE_0_SIZE=8589934592\nE:MEMORY_DEVICE_0_TYPE=DDR4\nE:MEMORY_DEVICE_0_SPEED_MTS=3200\nE:MEMORY_DEVICE_0_CONFIGURED_SPEED_MTS=2666\nE:MEMORY_DEVICE_0_LOCATOR=DIMM A\nE:MEMORY_DEVICE_0_SERIAL_NUMBER=SECRET\nE:MEMORY_DEVICE_1_PRESENT=0")]);
        let c = computer(&f.dir());
        assert_eq!((c.model.as_str(), c.code.as_deref()), ("LENOVO ThinkPad X1 Carbon Gen 9", Some("20XW0000US")));
        assert_eq!(c.cores.as_deref(), Some("2 performance and 2 efficiency"));
        assert_eq!(c.chip.as_deref(), Some("Example CPU @ 3.00GHz"));
        assert_eq!((c.memory, c.slots, c.modules.len()), (Some(8 << 30), Some(2), 1));
        assert_eq!((c.modules[0].speed, c.modules[0].rated), (Some(2666), Some(3200)));
        let said = serde_json::to_string(&Facts { computer: c, ..Default::default() }.report()).unwrap();
        assert!(!said.contains("SECRET"), "{said}");
    }

    #[test]
    fn a_drive_on_slow_usb_and_one_that_is_encrypted() {
        let f = Fake::new("drives");
        let bos = [5u8, 0x0f, 15, 0, 1, 10, 0x10, 3, 0, 0x0e, 0, 1, 10, 0xff, 7];
        f.put("sys/devices/pci0/usb1/1-2/1-2.3", &[("speed", "480"), ("product", "Fast SSD"), ("manufacturer", "Example"), ("serial", "SECRET"), ("bDeviceClass", "00"), ("bMaxPower", "896mA"), ("1-2.3:1.0/bInterfaceClass", "08")]);
        std::fs::write(f.0.0.join("sys/devices/pci0/usb1/1-2/1-2.3/bos_descriptors"), bos).unwrap();
        f.put("sys/devices/pci0/usb1/1-2", &[("speed", "480"), ("product", "Hub"), ("bDeviceClass", "09")]);
        f.link("sys/bus/usb/devices/1-2", "sys/devices/pci0/usb1/1-2").link("sys/bus/usb/devices/1-2.3", "sys/devices/pci0/usb1/1-2/1-2.3");
        let sda = "sys/devices/pci0/usb1/1-2/1-2.3/1-2.3:1.0/host0/block/sda";
        f.put(sda, &[("size", "1000000000"), ("queue/rotational", "1"), ("device/vendor", "Example"), ("device/model", "Fast SSD"), ("sda1/x", "")]).link("sys/block/sda", sda);
        let nvme = "sys/devices/pci0/nvme/nvme0/nvme0n1";
        f.put(nvme, &[("size", "2000000000"), ("queue/rotational", "0"), ("device/model", "Example 980"), ("device/hwmon1/temp1_input", "41850"), ("nvme0n1p2/x", "")]).link("sys/block/nvme0n1", nvme);
        f.put("sys/block/dm-0/slaves/nvme0n1p2", &[]).put("sys/block/loop0", &[("size", "5")]);
        f.put("dev", &[("dm-0", "")]).link("dev/mapper/root", "dev/dm-0");
        f.put("proc/self", &[("mounts", "/dev/mapper/root / ext4 rw,relatime 0 0\n/dev/mapper/root /home ext4 rw 0 0\n/dev/nvme0n1p1 /boot/efi vfat rw 0 0\n/dev/sda1 /media/me/My\\040Files ext4 ro 0 0\nproc /proc proc rw 0 0")]);
        let facts = facts(&f.0.0, &asked());
        let [nvme, sda] = &facts.drives[..] else { panic!("{:?}", facts.drives) };
        assert_eq!((nvme.name.as_str(), nvme.how.as_str(), nvme.internal, nvme.temperature, nvme.solid), ("Example 980", "NVMe", true, Some(42), Some(true)));
        assert_eq!(nvme.volumes.iter().map(|v| v.name.as_str()).collect::<Vec<_>>(), ["System"]);
        assert_eq!((sda.name.as_str(), sda.how.as_str(), sda.internal, sda.solid), ("Example Fast SSD", "USB", false, None));
        assert_eq!(sda.link, Some((480_000_000, Some(5_000_000_000))));
        assert_eq!((sda.volumes[0].name.as_str(), sda.volumes[0].writable), ("My Files", false));
        let report = facts.report();
        // The system's volume has 40 of 500 GB left, which is plenty.
        assert_eq!(report.problems.iter().map(|p| p.id.as_str()).collect::<Vec<_>>(), ["slow-sda"]);
        let usb = &report.sections.iter().find(|s| s.id == "usb").unwrap().items;
        assert_eq!((usb.len(), usb[0].kind, usb[0].items[0].kind), (1, "hub", "external"));
        assert!(!serde_json::to_string(&report).unwrap().contains("SECRET"));
    }

    #[test]
    fn the_battery_and_not_the_mouse() {
        let f = Fake::new("power");
        f.put("sys/class/power_supply/AC", &[("type", "Mains"), ("online", "0")]);
        f.put("sys/class/power_supply/BAT0", &[("type", "Battery"), ("status", "Discharging"), ("capacity", "60"), ("cycle_count", "812"), ("energy_full", "35000000"), ("energy_full_design", "50000000"), ("power_now", "8200000")]);
        f.put("sys/class/power_supply/hidpp_battery_0", &[("type", "Battery"), ("scope", "Device"), ("capacity", "5")]);
        let (b, adapter) = power(&f.dir());
        let b = b.unwrap();
        assert_eq!((b.capacity, b.cycles, b.watts, b.plugged, b.charging, adapter), (Some(70), Some(812), Some(-8.2), Some(false), Some(false), None));
    }

    #[test]
    fn network_adapters_without_their_addresses() {
        let f = Fake::new("net");
        for (n, i, speed) in [("enx00005e005301", "2", "100"), ("eno1", "3", "1000")] {
            f.put(&format!("sys/class/net/{n}"), &[("ifindex", i), ("operstate", "up"), ("speed", speed), ("duplex", "full"), ("address", "00:00:5e:00:53:01"), ("statistics/rx_errors", "3"), ("statistics/tx_errors", "0"), ("device/x", "")]);
        }
        f.put("sys/class/net/wlp1s0", &[("ifindex", "4"), ("operstate", "up"), ("speed", "-1"), ("wireless/x", ""), ("device/x", "")]);
        f.put("sys/class/net/docker0", &[("ifindex", "5"), ("operstate", "up")]);
        let said = "Connected to 00:00:5e:00:53:02 (on wlp1s0)\n\tSSID: SECRET\n\tfreq: 5180.0\n\tsignal: -52 dBm\n\trx bitrate: 780.0 MBit/s 80MHz HE-MCS 8\n\ttx bitrate: 866.7 MBit/s 80MHz HE-MCS 9 HE-NSS 2";
        let nets = networks(&f.dir(), &Asked { iw: &|_| Some(said.into()), fastest: &|_| Some(1_000_000_000), ..asked() });
        assert_eq!(nets.len(), 3);
        let wifi = nets[2].wifi.as_ref().unwrap();
        assert_eq!((wifi.band, wifi.channel, wifi.width, wifi.signal, wifi.standard.as_deref()), (Some("5 GHz"), Some(36), Some(80), Some(-52), Some("Wi-Fi 6 (802.11ax)")));
        assert_eq!(nets[2].now, Some(866_700_000));
        let report = Facts { networks: nets, ..Default::default() }.report();
        assert_eq!(report.problems.len(), 1);
        let all = serde_json::to_string(&report).unwrap().to_lowercase();
        assert!(!all.contains("5e") && !all.contains("secret"), "{all}");
    }

    #[test]
    fn link_modes() {
        assert_eq!(fastest(&[0b10_1111, 0]), Some(1_000_000_000));
        assert_eq!(fastest(&[0b10_1111, 1 << 15]), Some(2_500_000_000));
        assert_eq!(fastest(&[0b1111]), Some(100_000_000));
        assert_eq!(fastest(&[]), None);
    }

    #[test]
    fn displays_on_x11_and_without() {
        let f = Fake::new("displays");
        let mut edid = vec![0u8; 128];
        edid[72..90].copy_from_slice(b"\0\0\0\xfc\0Example 27\n  ");
        edid[90..108].copy_from_slice(b"\0\0\0\xff\0SECRET\n      ");
        f.put("sys/class/drm/card1-HDMI-A-1", &[("status", "connected"), ("enabled", "enabled")]).put("sys/class/drm/card1-DP-2", &[("status", "disconnected")]);
        std::fs::write(f.0.0.join("sys/class/drm/card1-HDMI-A-1/edid"), &edid).unwrap();
        let plain = displays(&f.dir());
        assert_eq!((plain.len(), plain[0].name.as_str(), plain[0].how.as_deref(), plain[0].hz), (1, "Example 27", Some("HDMI"), None));
        let said = "Screen 0: minimum 320 x 200\nHDMI-1 connected primary 2560x1440+0+0 (normal left) 600mm x 340mm\n   2560x1440     59.95*+ 143.91   99.95\n   1920x1080     60.00\nDP-2 disconnected (normal)\n";
        let x = xrandr(said, &f.dir());
        assert_eq!((x[0].name.as_str(), x[0].size, x[0].hz, x[0].best_hz, x[0].main), ("Example 27", Some((2560, 1440)), Some(59.95), Some(143.91), true));
        assert_eq!(xrandr("XWAYLAND0 connected 100x100+0+0\n   100x100 59.9*+\n", &f.dir()).len(), 0);
    }

    #[test]
    fn the_rest() {
        let f = Fake::new("rest");
        f.put("proc/asound", &[("cards", " 0 [PCH            ]: HDA-Intel - HDA Intel PCH\n                      HDA Intel PCH at 0xb1 irq 1")]);
        f.put("sys/class/video4linux/video0", &[("index", "0"), ("name", "HD Webcam: HD Webcam")]).put("sys/class/video4linux/video1", &[("index", "1"), ("name", "HD Webcam: HD Webcam")]);
        f.put("sys/class/hwmon/hwmon2", &[("name", "k10temp"), ("temp1_input", "48250"), ("fan1_input", "900"), ("fan2_input", "0")]);
        f.put("sys/bus/thunderbolt/devices/0-0", &[("device_name", "Host")]).put("sys/bus/thunderbolt/devices/0-1", &[("device_name", "Dock"), ("vendor_name", "Example"), ("rx_speed", "20.0 Gb/s"), ("rx_lanes", "2"), ("generation", "3"), ("unique_id", "SECRET")]);
        f.put("usr/share/hwdata", &[("pci.ids", "# list\n1002  Advanced Micro Devices, Inc. [AMD/ATI]\n\t73bf  Navi 21 [Radeon RX 6800]\n\t\t1002 0001  Sub\n10de  NVIDIA Corporation\n\t2484  GA104 [GeForce RTX 3070]")]);
        f.put("sys/bus/pci/devices/0000:01:00.0", &[("class", "0x030000"), ("vendor", "0x10de"), ("device", "0x2484"), ("current_link_width", "16")]);
        let facts = facts(&f.0.0, &asked());
        assert_eq!(facts.sound[0].name, "HDA Intel PCH");
        assert_eq!(facts.cameras.iter().map(|c| c.name.as_str()).collect::<Vec<_>>(), ["HD Webcam"]);
        assert_eq!(facts.sensors.iter().filter_map(|s| s.detail.as_deref()).collect::<Vec<_>>(), ["48 °C", "900 rpm"]);
        assert_eq!((facts.thunderbolt.len(), facts.thunderbolt[0].speed.as_ref().unwrap().now.as_str()), (1, "40 Gbit/s"));
        assert_eq!((facts.cards[0].name.as_str(), facts.cards[0].detail.as_deref()), ("NVIDIA GeForce RTX 3070", Some("PCI Express ×16")));
        assert_eq!(pci_name("1002  Advanced Micro Devices, Inc. [AMD/ATI]\n\t73bf  Navi 21 [Radeon RX 6800]", 0x1002, 0x73bf).as_deref(), Some("AMD Radeon RX 6800"));
        assert_eq!(bluetooth_devices("Device 00:00:5E:00:53:01 Buds\nDevice 00:00:5E:00:53:02 Mouse").len(), 2);
        let buds = bluetooth("Device 00:00:5E:00:53:01 (public)\n\tName: Buds\n\tIcon: audio-headset\n\tConnected: yes\n\tBattery Percentage: 0x55 (85)", 0).unwrap();
        assert_eq!((buds.name.as_str(), buds.kind, buds.level), ("Buds", "headphones", Some(0.85)));
        assert!(bluetooth("\tName: Buds\n\tConnected: no", 0).is_none());
    }

    #[test]
    fn nothing_there_is_nothing_said() {
        let f = Fake::new("nothing");
        let report = facts(&f.0.0, &asked()).report();
        assert_eq!((report.problems.len(), report.sections.len()), (0, 1));
    }
}
