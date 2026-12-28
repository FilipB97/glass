//! macOS: the IOKit registry for USB, drives and the battery, CoreGraphics for the displays'
//! modes, CoreWLAN for Wi-Fi, and `system_profiler` for what only it knows. The parsing is
//! here, apart from what asks the system (`native`), so it's tested everywhere.

use serde_json::Value;

use super::facts::{Battery, Computer, Drive, Graphics, List, Module, Network, Usb, bits, clean, usb_best, usb_kind};
use super::{Item, Speed};

#[cfg(target_os = "macos")]
mod native;
#[cfg(target_os = "macos")]
pub use native::{Reader, watch};

fn text<'a>(v: &'a Value, key: &str) -> Option<&'a str> {
    v[key].as_str().map(str::trim).filter(|s| !s.is_empty())
}

fn number(v: &Value, key: &str) -> Option<u64> {
    v[key].as_u64()
}

/// "36 GB", "1.6 GHz": the number.
fn leading(s: &str) -> Option<f64> {
    s.split_whitespace().next()?.trim_end_matches('%').parse().ok()
}

/// What identifies a computer, a device or a person, by its name in the registry and in
/// `system_profiler`. Dropped before anything looks at the rest.
fn private(key: &str) -> bool {
    let key = key.to_ascii_lowercase();
    ["serial", "uuid", "udid", "address", "unique", "ssid", "guid", "uid_key", "mac"].iter().any(|p| key.contains(p)) && !key.starts_with("machine")
}

fn scrub(v: &mut Value) {
    match v {
        Value::Object(o) => {
            o.retain(|k, _| !private(k));
            o.values_mut().for_each(scrub);
        }
        Value::Array(a) => a.iter_mut().for_each(scrub),
        _ => {}
    }
}

/// What `system_profiler -json` said, without what's private.
fn profile(json: &str) -> Value {
    let mut v = serde_json::from_str(json).unwrap_or_default();
    scrub(&mut v);
    v
}

fn list<'a>(v: &'a Value, kind: &str) -> &'a [Value] {
    v[kind].as_array().map(Vec::as_slice).unwrap_or_default()
}

fn items(v: &Value) -> &[Value] {
    v["_items"].as_array().map(Vec::as_slice).unwrap_or_default()
}

fn computer(p: &Value) -> Computer {
    let hw = list(p, "SPHardwareDataType").first().cloned().unwrap_or_default();
    let mut c = Computer {
        model: text(&hw, "machine_name").unwrap_or_default().into(),
        code: text(&hw, "machine_model").map(Into::into),
        firmware: text(&hw, "boot_rom_version").map(Into::into),
        chip: text(&hw, "chip_type").or(text(&hw, "cpu_type")).map(Into::into),
        ..Default::default()
    };
    for m in list(p, "SPMemoryDataType") {
        let kind = |m: &Value| text(m, "dimm_type").filter(|k| *k != "empty").map(str::to_owned);
        if items(m).is_empty() {
            c.memory_kind = c.memory_kind.or_else(|| kind(m));
            continue;
        }
        // An Intel Mac's: each slot, filled or not.
        *c.slots.get_or_insert(0) += items(m).len() as u32;
        for d in items(m) {
            let Some(size) = text(d, "dimm_size").and_then(leading).filter(|s| *s > 0.0) else { continue };
            let mega = text(d, "dimm_size").is_some_and(|s| s.contains("MB"));
            c.modules.push(Module {
                place: text(d, "_name").unwrap_or_default().into(),
                size: (size * if mega { (1u64 << 20) as f64 } else { (1u64 << 30) as f64 }) as u64,
                kind: kind(d),
                speed: text(d, "dimm_speed").and_then(leading).map(|s| s as u32),
                rated: None,
                maker: text(d, "dimm_manufacturer").filter(|m| !m.starts_with("0x")).map(Into::into),
            });
        }
    }
    for g in list(p, "SPDisplaysDataType") {
        let Some(name) = text(g, "sppci_model").or(text(g, "_name")) else { continue };
        c.graphics.push(Graphics {
            name: name.into(),
            cores: text(g, "sppci_cores").and_then(|c| c.parse().ok()),
            memory: text(g, "spdisplays_vram").or(text(g, "_spdisplays_vram")).map(Into::into),
            driver: None,
        });
    }
    c
}

/// The name and the connection of the display with this number.
fn display_name(p: &Value, id: u32) -> (Option<String>, Option<String>) {
    let d = list(p, "SPDisplaysDataType").iter().flat_map(|g| list(g, "spdisplays_ndrvs")).find(|d| text(d, "_spdisplays_displayID").and_then(|i| u32::from_str_radix(i, 16).ok()) == Some(id));
    let Some(d) = d else { return (None, None) };
    let how = text(d, "spdisplays_connection_type").and_then(|c| match c.trim_start_matches("spdisplays_") {
        "internal" => Some("Built in"),
        "displayport" | "displayport_dongletype_dp" => Some("DisplayPort"),
        "hdmi" => Some("HDMI"),
        "airplay" => Some("AirPlay"),
        _ => None,
    });
    (text(d, "_name").map(Into::into), how.map(Into::into))
}

/// The registry's battery, and what the system makes of its health.
fn battery(raw: &Value, p: &Value) -> Option<Battery> {
    if raw["BatteryInstalled"] != Value::Bool(true) {
        return None;
    }
    let of = |section: &str| list(p, "SPPowerDataType").iter().find_map(|s| s.get(section)).cloned().unwrap_or_default();
    let health = of("sppower_battery_health_info");
    // Percent on Apple silicon (of a hundred), mAh on Intel.
    let level = number(raw, "CurrentCapacity").zip(number(raw, "MaxCapacity")).filter(|(_, max)| *max > 0).map(|(now, max)| (now as f32 / max as f32).clamp(0.0, 1.0));
    // (Less than none comes as a very large number.)
    let amps = raw["InstantAmperage"].as_i64().or(raw["InstantAmperage"].as_u64().map(|a| a as i64));
    Some(Battery {
        level,
        charging: raw["IsCharging"].as_bool(),
        plugged: raw["ExternalConnected"].as_bool(),
        cycles: number(raw, "CycleCount").map(|c| c as u32),
        capacity: text(&health, "sppower_battery_health_maximum_capacity").and_then(leading).map(|c| c as u32),
        service: text(&health, "sppower_battery_health").is_some_and(|h| ["service", "poor", "check", "replace"].iter().any(|w| h.to_ascii_lowercase().contains(w))),
        watts: number(raw, "Voltage").zip(amps).map(|(mv, ma)| mv as f64 * ma as f64 / 1e6).filter(|w| w.abs() < 400.0),
    })
}

/// There's an adapter, and its watts if it says.
fn adapter(raw: &Value) -> Option<Option<u32>> {
    (raw["ExternalConnected"] == Value::Bool(true)).then(|| number(&raw["AdapterDetails"], "Watts").filter(|w| *w > 0).map(|w| w as u32))
}

/// A device's place is its location: a bus, then a port of each hub on the way (one digit
/// each, zeroes after the last). Its hub's is the same without the last.
fn hub_of(location: u32) -> Option<u32> {
    let digit = (0..6).find(|d| location >> (d * 4) & 0xf != 0)?;
    let hub = location & !(0xf << (digit * 4));
    (hub & 0x00ff_ffff != 0).then_some(hub)
}

fn usb_id(location: u32) -> String {
    format!("usb-{location:08x}")
}

/// The registry's USB devices. `best` was added to those worth asking.
fn usb(devices: &[Value]) -> Vec<Usb> {
    devices
        .iter()
        .filter_map(|d| {
            let location = number(d, "locationID")? as u32;
            let interfaces: Vec<u64> = d["interfaces"].as_array().into_iter().flatten().filter_map(Value::as_u64).collect();
            Some(Usb {
                id: usb_id(location),
                parent: hub_of(location).map(usb_id),
                name: text(d, "kUSBProductString").or(text(d, "USB Product Name")).unwrap_or_default().into(),
                maker: text(d, "kUSBVendorString").or(text(d, "USB Vendor Name")).map(Into::into),
                kind: usb_kind(number(d, "bDeviceClass").unwrap_or(0), &interfaces),
                now: number(d, "UsbLinkSpeed"),
                best: number(d, "best"),
                milliamps: number(d, "UsbPowerSinkAllocation").map(|m| m as u32),
            })
        })
        .collect()
}

/// A drive from the registry's block device, before its volumes and health.
fn drive(device: &Value, media: &Value, usb: Option<&Usb>, tunnelled: bool) -> Option<Drive> {
    let (about, wire) = (&device["Device Characteristics"], &device["Protocol Characteristics"]);
    let bus = text(wire, "Physical Interconnect").unwrap_or_default();
    // Disk images.
    if bus.is_empty() || bus.starts_with("Virtual") || text(wire, "Physical Interconnect Location") == Some("File") {
        return None;
    }
    let how = match bus {
        "Apple Fabric" => "Apple Fabric (built in)",
        "PCI-Express" if tunnelled => "Thunderbolt",
        "PCI-Express" => "NVMe",
        "Secure Digital" => "SD card slot",
        b => b,
    };
    let (maker, name) = (text(about, "Vendor Name").unwrap_or_default(), text(about, "Product Name").unwrap_or_default());
    Some(Drive {
        id: text(media, "BSD Name")?.to_owned(),
        name: if maker.is_empty() || name.to_ascii_lowercase().starts_with(&maker.to_ascii_lowercase()) { name.into() } else { format!("{maker} {name}") },
        internal: text(wire, "Physical Interconnect Location") == Some("Internal") && !tunnelled && bus != "Secure Digital",
        how: how.into(),
        solid: match text(about, "Medium Type") {
            Some("Solid State") => Some(true),
            Some("Rotational") => Some(false),
            _ => None,
        },
        size: number(media, "Size").filter(|s| *s > 0),
        link: usb.and_then(|u| Some((u.now?, u.best))),
        ..Default::default()
    })
}

/// Its S.M.A.R.T. status, for drives that say no more.
fn smart(p: &Value, disk: &str) -> Option<bool> {
    let all = ["SPNVMeDataType", "SPSerialATADataType"];
    let d = all.iter().flat_map(|k| list(p, k)).flat_map(items).find(|d| text(d, "bsd_name") == Some(disk))?;
    match text(d, "smart_status")? {
        "Verified" => Some(true),
        "Failing" => Some(false),
        _ => None,
    }
}

/// An NVMe drive's health log (NVMe 1.4, 5.14.1.2).
fn health(d: &mut Drive, log: &[u8; 512]) {
    let kelvin = i32::from(u16::from_le_bytes([log[1], log[2]]));
    let long = |at: usize| u64::from_le_bytes(log[at..at + 8].try_into().expect("8 bytes"));
    // All nought isn't a drive's.
    if kelvin == 0 {
        return;
    }
    // Little spare left, unreliable, or can only be read. (Heat and a flat backup pass.)
    d.healthy = Some(log[0] & 0b1101 == 0);
    d.temperature = Some(kelvin - 273).filter(|t| (-20..120).contains(t));
    d.worn = Some(log[5]);
    // In thousands of 512 bytes.
    d.written = Some(long(48).saturating_mul(512_000)).filter(|w| *w > 0);
    d.hours = Some(long(128)).filter(|h| *h > 0);
}

/// Each port, and what's on it.
fn thunderbolt(p: &Value) -> Vec<Item> {
    fn rate(tag: &Value) -> Option<(String, bool)> {
        let said = text(tag, "current_speed_key")?;
        let most = said.starts_with("Up to");
        let n = leading(said.trim_start_matches("Up to").trim())?;
        Some((bits((n * 1e9) as u64), most))
    }
    fn device(d: &Value, id: String) -> Item {
        let link = rate(&d["receptacle_upstream_ambiguous_tag"]).or_else(|| rate(&d["receptacle_upstream_tag"])).filter(|(_, most)| !most);
        let inside: Vec<Item> = items(d).iter().enumerate().map(|(i, d)| device(d, format!("{id}-{i}"))).collect();
        let kind = match text(d, "mode_key") {
            Some("usb_four") => Some("USB4"),
            Some("thunderbolt_three") => Some("Thunderbolt 3"),
            _ => None,
        };
        let name = clean(text(d, "device_name_key").or(text(d, "_name")).unwrap_or("Thunderbolt device"));
        Item {
            // By what it is as well as where, so another in its place is another.
            id: format!("{id}-{}", text(d, "device_id_key").unwrap_or_default()),
            kind: "thunderbolt",
            detail: text(d, "vendor_name_key").map(clean),
            speed: link.map(|(now, _)| Speed { now, best: None }),
            facts: List::default().add("Maker", text(d, "vendor_name_key").map(clean)).add("Connected by", kind).add("Firmware", text(d, "switch_version_key")).0,
            items: inside,
            name,
            ..Default::default()
        }
    }
    let mut ports: Vec<(String, Item)> = list(p, "SPThunderboltDataType")
        .iter()
        .filter_map(|bus| {
            let port = &bus["receptacle_1_tag"];
            let number = text(port, "receptacle_id_key")?.to_owned();
            let on: Vec<Item> = items(bus).iter().enumerate().map(|(i, d)| device(d, format!("tb-{number}-{i}"))).collect();
            let most = rate(port).filter(|(_, most)| *most).map(|(r, _)| r);
            let item = Item {
                id: format!("tb-port-{number}"),
                kind: "port",
                name: format!("Port {number}"),
                // (A USB device in it isn't on Thunderbolt.)
                detail: Some(if on.is_empty() { "No Thunderbolt device" } else { "In use" }.into()),
                facts: List::default().add("Up to", most).0,
                items: on,
                ..Default::default()
            };
            Some((number, item))
        })
        .collect();
    ports.sort_by(|a, b| a.0.cmp(&b.0));
    ports.into_iter().map(|(_, i)| i).collect()
}

/// The devices connected now. (The ones it has only met are nobody's business here.)
fn bluetooth(p: &Value) -> Vec<Item> {
    let mut out: Vec<Item> = Vec::new();
    for d in list(p, "SPBluetoothDataType").iter().flat_map(|c| list(c, "device_connected")).filter_map(Value::as_object).flatten() {
        let (name, about) = (clean(d.0), d.1);
        let battery = |part: &str| text(about, &format!("device_batteryLevel{part}")).and_then(leading).map(|b| b as u32).filter(|b| *b <= 100);
        let kind = match text(about, "device_minorType").unwrap_or_default() {
            "Keyboard" => "keyboard",
            "Mouse" | "Trackpad" | "Magic Trackpad" => "mouse",
            "Headphones" | "Headset" => "headphones",
            "Speaker" => "sound",
            "Gamepad" | "Joystick" => "gamepad",
            _ => "bluetooth",
        };
        let parts = [("Main", "Battery"), ("Left", "Left battery"), ("Right", "Right battery"), ("Case", "Case battery")];
        let levels: Vec<(&'static str, u32)> = parts.into_iter().filter_map(|(part, name)| Some((name, battery(part)?))).collect();
        let least = levels.iter().filter(|(n, _)| *n != "Case battery").map(|(_, l)| *l).min();
        let same = out.iter().filter(|o| o.name == name).count();
        out.push(Item {
            id: format!("bt-{name}-{same}"),
            kind,
            detail: least.map(|l| format!("{l}% battery")),
            level: least.map(|l| l as f32 / 100.0),
            facts: List(Vec::new()).add("Type", text(about, "device_minorType")).add("Firmware", text(about, "device_firmwareVersion")).0.into_iter().chain(levels.iter().map(|(n, l)| super::Fact { name: n, value: format!("{l}%") })).collect(),
            name,
            ..Default::default()
        });
    }
    out
}

fn sound(p: &Value) -> Vec<Item> {
    let mut out: Vec<Item> = Vec::new();
    for d in list(p, "SPAudioDataType").iter().flat_map(items) {
        // What apps make up isn't plugged in.
        let how = match text(d, "coreaudio_device_transport").unwrap_or_default().trim_start_matches("coreaudio_device_type_") {
            "virtual" | "aggregate" | "autoaggregate" | "unknown" | "" => continue,
            "builtin" => "Built in",
            "usb" => "USB",
            "bluetooth" | "bluetoothle" => "Bluetooth",
            "displayport" => "DisplayPort",
            "hdmi" => "HDMI",
            "thunderbolt" => "Thunderbolt",
            "airplay" => "AirPlay",
            "pci" => "PCI Express",
            _ => continue,
        };
        let name = clean(text(d, "_name").unwrap_or("Sound device"));
        let (input, output) = (number(d, "coreaudio_device_input"), number(d, "coreaudio_device_output"));
        let yes = |k: &str| text(d, k) == Some("spaudio_yes");
        let used = match (yes("coreaudio_default_audio_input_device"), yes("coreaudio_default_audio_output_device")) {
            (true, true) => Some("In use for sound in and out"),
            (true, false) => Some("In use as the microphone"),
            (false, true) => Some("In use for sound out"),
            _ => None,
        };
        let channels = |n: Option<u64>| n.filter(|n| *n > 0).map(|n| format!("{n} {}", if n == 1 { "channel" } else { "channels" }));
        let facts = List::default().add("Connected by", Some(how)).add("Sound in", channels(input)).add("Sound out", channels(output)).add("Sample rate", number(d, "coreaudio_device_srate").map(|r| format!("{} kHz", r as f64 / 1000.0))).0;
        // Its microphone and its speaker come as two of the same name.
        if let Some(o) = out.iter_mut().find(|o| o.name == name) {
            for f in facts {
                if !o.facts.iter().any(|g| g.name == f.name) {
                    o.facts.push(f);
                }
            }
            if used.is_some() {
                o.detail = used.map(Into::into);
            }
            continue;
        }
        out.push(Item { id: format!("sound-{name}"), kind: if output.is_none() { "microphone" } else { "sound" }, name, detail: Some(used.unwrap_or(how).into()), facts, ..Default::default() });
    }
    out
}

fn cameras(p: &Value) -> Vec<Item> {
    list(p, "SPCameraDataType").iter().filter_map(|c| text(c, "_name")).enumerate().map(|(i, n)| Item { id: format!("camera-{i}"), kind: "camera", name: clean(n), ..Default::default() }).collect()
}

/// Cards in slots and in Thunderbolt boxes. Their links slow down when idle, so nothing's said
/// about how fast they could be.
fn cards(p: &Value) -> Vec<Item> {
    list(p, "SPPCIDataType")
        .iter()
        .enumerate()
        .map(|(i, c)| {
            let kind = match text(c, "sppci_device_type").unwrap_or_default().trim_start_matches("sppci_") {
                "ethernet" => "Network",
                "gpu" | "spdisplays_gpu" => "Graphics",
                "nvme" | "sata" | "scsi" | "raid" => "Storage",
                "audio" => "Sound",
                "usb" => "USB",
                _ => "Card",
            };
            let slot = text(c, "sppci_slot_name").map(|s| s.split('@').next().unwrap_or(s));
            // Without a name of its own it goes by its type.
            let name = text(c, "sppci_model").or(text(c, "_name")).filter(|n| !n.starts_with("pci") && *n != "ethernet");
            Item {
                id: format!("card-{i}"),
                kind: "card",
                name: name.map(clean).unwrap_or_else(|| format!("{kind} card")),
                detail: slot.map(|s| if s == "Thunderbolt" { "Through Thunderbolt".into() } else { clean(s) }),
                facts: List::default().add("Type", Some(kind)).add("Lanes", text(c, "sppci_link-width").map(|w| w.trim_start_matches('x'))).add("Speed of each", text(c, "sppci_link-speed")).0,
                ..Default::default()
            }
        })
        .collect()
}

/// `networksetup -listallhardwareports`: (name, device). Not the ones that are really
/// something else: Thunderbolt's own, and the ones Apple's chips keep for themselves.
fn ports(said: &str) -> Vec<(String, String)> {
    let mut out = Vec::new();
    let mut name = None;
    for line in said.lines() {
        if let Some(n) = line.strip_prefix("Hardware Port: ") {
            name = Some(n.trim());
        } else if let (Some(device), Some(n)) = (line.strip_prefix("Device: "), name.take()) {
            let inner = n.starts_with("Ethernet Adapter (en") || n == "Thunderbolt Bridge" || n.strip_prefix("Thunderbolt ").is_some_and(|r| r.parse::<u8>().is_ok());
            if !inner {
                out.push((n.to_owned(), device.trim().to_owned()));
            }
        }
    }
    out
}

/// "1000baseT", "2500Base-T", "10Gbase-T", "100baseTX": bits a second.
fn medium(name: &str) -> Option<u64> {
    let digits = name.find(|c: char| !c.is_ascii_digit())?;
    let n: u64 = name[..digits].parse().ok()?;
    let rest = name[digits..].to_ascii_lowercase();
    if rest.starts_with("gbase") { Some(n * 1_000_000_000) } else if rest.starts_with("base") { Some(n * 1_000_000) } else { None }
}

/// One adapter in `ifconfig -am`: whether there's a cable, its speed now, all it can do.
fn network(said: &str, device: &str, name: &str) -> Option<Network> {
    let start = format!("{device}: ");
    let mut lines = said.lines().skip_while(|l| !l.starts_with(&start));
    lines.next()?;
    let mut n = Network { id: device.into(), name: name.into(), ..Default::default() };
    for line in lines.take_while(|l| l.starts_with(char::is_whitespace)).map(str::trim) {
        if let Some(media) = line.strip_prefix("media: ") {
            // "autoselect (1000baseT <full-duplex>)", or without "autoselect" when it's fixed.
            let now = media.split_once('(').map_or(media, |(_, m)| m);
            n.now = medium(now);
            n.full_duplex = n.now.map(|_| now.contains("full-duplex"));
        } else if let Some(media) = line.strip_prefix("media ") {
            n.best = n.best.max(medium(media));
        } else if let Some(status) = line.strip_prefix("status: ") {
            n.up = status == "active";
        }
    }
    Some(n)
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;
    use crate::hardware::facts::Facts;

    /// Made up, in the shape `system_profiler -json` has, private parts and all.
    const PROFILE: &str = include_str!("samples/macos-profile.json");
    const PRIVATE: [&str; 5] = ["SECRETSERIAL", "SECRET-UUID", "02:00:00:aa:bb:cc", "SECRETSSID", "0xSECRETUID"];

    #[test]
    fn the_whole_profile_without_what_is_private() {
        assert!(PRIVATE.iter().all(|s| PROFILE.contains(s)), "the sample has them");
        let p = profile(PROFILE);
        let raw = json!({"BatteryInstalled": true, "CurrentCapacity": 48, "MaxCapacity": 100, "InstantAmperage": -1500, "Voltage": 12000, "CycleCount": 301, "IsCharging": false, "ExternalConnected": true, "AdapterDetails": {"Watts": 96}});
        let facts = Facts { computer: computer(&p), battery: battery(&raw, &p), adapter: adapter(&raw), thunderbolt: thunderbolt(&p), bluetooth: bluetooth(&p), sound: sound(&p), cameras: cameras(&p), cards: cards(&p), ..Default::default() };
        let report = facts.report();
        let said = serde_json::to_string(&report).unwrap();
        for s in PRIVATE {
            assert!(!said.contains(s), "{s} in {said}");
        }
        let section = |id: &str| &report.sections.iter().find(|s| s.id == id).unwrap_or_else(|| panic!("no {id}")).items;
        let names = |id: &str| section(id).iter().map(|i| i.name.as_str()).collect::<Vec<_>>();
        assert_eq!(names("computer"), ["MacBook Pro", "Apple M9 Max", "Apple M9 Max"]);
        assert_eq!(names("power"), ["Battery", "Power adapter"]);
        let battery = &section("power")[0];
        assert_eq!(battery.detail.as_deref(), Some("48% · Plugged in, not charging"));
        assert!(battery.facts.iter().any(|f| f.name == "Using" && f.value == "18 W"), "{battery:?}");
        assert!(battery.facts.iter().any(|f| f.name == "Capacity" && f.value == "88% of new"));
        // Ports in order, the dock in the first, connected ones only.
        assert_eq!(names("thunderbolt"), ["Port 1", "Port 2"]);
        let dock = &section("thunderbolt")[0].items[0];
        assert_eq!((dock.name.as_str(), dock.speed.as_ref().unwrap().now.as_str()), ("Desk Dock", "40 Gbit/s"));
        assert_eq!(names("bluetooth"), ["Someone’s Buds", "Keys"]);
        assert_eq!(section("bluetooth")[0].detail.as_deref(), Some("61% battery"));
        assert_eq!(names("sound"), ["Podcaster", "MacBook Pro Speakers"]);
        assert_eq!(section("sound")[0].detail.as_deref(), Some("In use as the microphone"));
        assert_eq!(names("cameras"), ["FaceTime HD Camera"]);
        assert_eq!(names("cards"), ["Network card"]);
        assert!(report.problems.is_empty(), "{:?}", report.problems);
        assert_eq!(display_name(&p, 0x1a), (Some("Wide 34".into()), Some("DisplayPort".into())));
    }

    #[test]
    fn an_intel_macs_memory() {
        let p = json!({"SPMemoryDataType": [{"_name": "global_name", "_items": [
            {"_name": "BANK 0/ChannelA-DIMM0", "dimm_size": "8 GB", "dimm_speed": "2667 MHz", "dimm_type": "DDR4", "dimm_manufacturer": "0x802C"},
            {"_name": "BANK 1/ChannelA-DIMM1", "dimm_size": "empty", "dimm_speed": "empty", "dimm_type": "empty"}]}]});
        let c = computer(&p);
        assert_eq!((c.slots, c.modules.len(), c.modules[0].size, c.modules[0].speed), (Some(2), 1, 8 << 30, Some(2667)));
        assert_eq!(c.modules[0].maker, None, "a number isn't a name");
    }

    #[test]
    fn worn_batteries_and_none() {
        let raw = json!({"BatteryInstalled": true, "CurrentCapacity": 2400, "MaxCapacity": 4800});
        let p = json!({"SPPowerDataType": [{"sppower_battery_health_info": {"sppower_battery_health": "Service Recommended", "sppower_battery_health_maximum_capacity": "74%"}}]});
        let b = battery(&raw, &p).unwrap();
        assert_eq!((b.level, b.service, b.capacity), (Some(0.5), true, Some(74)));
        assert!(battery(&json!({}), &p).is_none());
    }

    #[test]
    fn usb_places() {
        assert_eq!(hub_of(0x0011_2100), Some(0x0011_2000));
        assert_eq!(hub_of(0x0110_0000), None);
        assert_eq!(hub_of(0x0100_0000), None);
        let devices = [
            json!({"locationID": 0x0110_0000, "kUSBProductString": "Hub", "bDeviceClass": 9, "UsbLinkSpeed": 480_000_000}),
            json!({"locationID": 0x0112_0000, "kUSBProductString": "Stick", "kUSBVendorString": "Maker", "bDeviceClass": 0, "interfaces": [8], "UsbLinkSpeed": 480_000_000, "best": 5_000_000_000u64}),
        ];
        let all = usb(&devices);
        assert_eq!(all[0].kind, "hub");
        assert_eq!((all[1].kind, all[1].parent.as_deref(), all[1].best), ("external", Some("usb-01100000"), Some(5_000_000_000)));
    }

    #[test]
    fn what_a_usb_device_could_do() {
        // A USB 2.0 extension (LPM) alone: it's an old device, for all it says 2.1.
        assert_eq!(usb_best(&[5, 0x0f, 12, 0, 1, 7, 0x10, 2, 2, 0, 0, 0]), None);
        // The same with SuperSpeed: full, high and 5 Gbit/s.
        let fast = [5, 0x0f, 22, 0, 2, 7, 0x10, 2, 2, 0, 0, 0, 10, 0x10, 3, 0, 0x0e, 0, 1, 10, 0xff, 7];
        assert_eq!(usb_best(&fast), Some(5_000_000_000));
        // And SuperSpeedPlus with a 10 Gbit/s lane each way.
        let mut plus = fast.to_vec();
        plus.extend([20, 0x10, 10, 0, 1, 0, 0, 0, 0, 0x11, 0, 0, 0x30, 0x40, 10, 0, 0xb0, 0x40, 10, 0]);
        assert_eq!(usb_best(&plus), Some(10_000_000_000));
        // Cut short, or not one at all.
        assert_eq!(usb_best(&fast[..15]), None);
        assert_eq!(usb_best(&[]), None);
        assert_eq!(usb_best(&[5, 0x0f, 9, 0, 1, 0, 0]), None);
    }

    #[test]
    fn drives() {
        let media = json!({"BSD Name": "disk4", "Size": 128_000_000_000u64});
        let of = |bus: &str, place: &str| json!({"Protocol Characteristics": {"Physical Interconnect": bus, "Physical Interconnect Location": place}, "Device Characteristics": {"Vendor Name": "Samsung", "Product Name": "Type-C", "Medium Type": "Solid State", "Serial Number": "SECRETSERIAL"}});
        let link = Usb { now: Some(480_000_000), best: Some(5_000_000_000), ..Default::default() };
        let d = drive(&of("USB", "External"), &media, Some(&link), false).unwrap();
        assert_eq!((d.name.as_str(), d.internal, d.how.as_str(), d.link), ("Samsung Type-C", false, "USB", Some((480_000_000, Some(5_000_000_000)))));
        assert!(drive(&of("Virtual Interface", "File"), &media, None, false).is_none(), "a disk image");
        assert!(drive(&of("Secure Digital", "Internal"), &json!({}), None, false).is_none(), "an empty slot");
        let boxed = drive(&of("PCI-Express", "Internal"), &media, None, true).unwrap();
        assert_eq!((boxed.how.as_str(), boxed.internal), ("Thunderbolt", false));
    }

    #[test]
    fn nvme_health() {
        let mut log = [0u8; 512];
        let mut d = Drive::default();
        health(&mut d, &log);
        assert_eq!((d.healthy, d.temperature), (None, None), "nothing read");
        log[1..3].copy_from_slice(&308u16.to_le_bytes());
        log[5] = 3;
        log[48..56].copy_from_slice(&2_000_000u64.to_le_bytes());
        log[128..136].copy_from_slice(&900u64.to_le_bytes());
        health(&mut d, &log);
        assert_eq!((d.healthy, d.temperature, d.worn, d.written, d.hours), (Some(true), Some(35), Some(3), Some(1_024_000_000_000), Some(900)));
        log[0] = 0b10;
        health(&mut d, &log);
        assert_eq!(d.healthy, Some(true), "hot isn't failing");
        log[0] = 0b100;
        health(&mut d, &log);
        assert_eq!(d.healthy, Some(false));
        let p = json!({"SPSerialATADataType": [{"_items": [{"bsd_name": "disk0", "smart_status": "Failing"}, {"bsd_name": "disk2", "smart_status": "Not Supported"}]}]});
        assert_eq!((smart(&p, "disk0"), smart(&p, "disk2"), smart(&p, "disk9")), (Some(false), None, None));
    }

    #[test]
    fn networks() {
        let said = "Hardware Port: Ethernet Adapter (en4)\nDevice: en4\nEthernet Address: 02:00:00:aa:bb:cc\n\nHardware Port: USB LAN\nDevice: en15\nEthernet Address: 02:00:00:aa:bb:cc\n\nHardware Port: Thunderbolt Bridge\nDevice: bridge0\n\nHardware Port: Wi-Fi\nDevice: en0\n\nHardware Port: Thunderbolt 1\nDevice: en1\n\nHardware Port: Thunderbolt Ethernet Slot 0\nDevice: en8\n";
        let found = ports(said);
        assert_eq!(found, [("USB LAN", "en15"), ("Wi-Fi", "en0"), ("Thunderbolt Ethernet Slot 0", "en8")].map(|(a, b)| (a.to_string(), b.to_string())));
        let ifconfig = include_str!("samples/ifconfig.txt");
        let n = network(ifconfig, "en15", "USB LAN").unwrap();
        assert_eq!((n.up, n.now, n.best, n.full_duplex), (true, Some(100_000_000), Some(5_000_000_000), Some(true)));
        let idle = network(ifconfig, "en8", "Dock").unwrap();
        assert_eq!((idle.up, idle.now, idle.best), (false, None, Some(2_500_000_000)));
        assert!(network(ifconfig, "en1", "None").is_none());
        assert_eq!(medium("10Gbase-T"), Some(10_000_000_000));
        assert_eq!(medium("autoselect"), None);
    }
}
