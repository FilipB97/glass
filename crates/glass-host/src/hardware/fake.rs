//! The test host's computer: a laptop on a desk, with a drive on a slow port, a display below
//! its best, and a stick to plug in and pull out (`POST /test/hardware?plug=stick`,
//! `?unplug=stick`). Made up, all of it. (Any other name works too: it becomes a USB device.)

use std::sync::Mutex;

use super::facts::{Battery, Computer, Display, Drive, Facts, Graphics, Heat, List, Network, Usb, Volume, Wifi};
use super::{Item, Report, Speed, What};

const G: u64 = 1_000_000_000;

static PLUGGED: Mutex<Vec<String>> = Mutex::new(Vec::new());

pub fn plug(name: &str, on: bool) {
    let mut plugged = PLUGGED.lock().unwrap_or_else(|e| e.into_inner());
    plugged.retain(|p| p != name);
    if on {
        plugged.push(name.to_owned());
    }
    drop(plugged);
    super::changed(What::Devices);
}

pub fn read() -> Report {
    let volume = |name: &str, free, total| Volume { name: name.into(), free, total, writable: true };
    let usb = |id: &str, parent: Option<&str>, name: &str, maker: &str, kind, now, best, milliamps| Usb {
        id: format!("usb-{id}"),
        parent: parent.map(|p| format!("usb-{p}")),
        name: name.into(),
        maker: Some(maker.into()),
        kind,
        now: Some(now),
        best,
        milliamps: Some(milliamps),
    };
    let mut facts = Facts {
        computer: Computer {
            model: "MacBook Pro (14-inch)".into(),
            code: Some("Mac15,8".into()),
            system: Some("macOS 26.1".into()),
            firmware: Some("13822.41.1".into()),
            chip: Some("Apple M3 Max".into()),
            cores: Some("10 performance and 4 efficiency".into()),
            memory: Some(36 << 30),
            memory_kind: Some("LPDDR5".into()),
            graphics: vec![Graphics { name: "Apple M3 Max".into(), cores: Some(30), ..Default::default() }],
            ..Default::default()
        },
        battery: Some(Battery { level: Some(0.82), charging: Some(true), plugged: Some(true), cycles: Some(143), capacity: Some(94), service: false, watts: Some(38.4) }),
        adapter: Some(Some(96)),
        heat: Some(Heat::Normal),
        drives: vec![
            Drive {
                id: "disk0".into(),
                name: "Built-in SSD".into(),
                internal: true,
                how: "Apple Fabric".into(),
                solid: Some(true),
                size: Some(1_000 * G),
                volumes: vec![volume("Macintosh HD", 412 * G, 994 * G)],
                healthy: Some(true),
                temperature: Some(34),
                worn: Some(3),
                written: Some(48_200 * G),
                hours: Some(1_904),
                link: None,
            },
            Drive {
                id: "disk4".into(),
                name: "Samsung T7".into(),
                how: "USB".into(),
                solid: Some(true),
                size: Some(2_000 * G),
                volumes: vec![volume("Backups", 1_260 * G, 2_000 * G)],
                link: Some((480_000_000, Some(10 * G))),
                ..Default::default()
            },
        ],
        displays: vec![
            Display { id: "display-1".into(), name: "Built-in display".into(), builtin: true, main: true, size: Some((3024, 1964)), hz: Some(120.0), best_hz: Some(120.0), how: None },
            Display { id: "display-2".into(), name: "LG UltraGear".into(), size: Some((3840, 2160)), hz: Some(60.0), best_hz: Some(144.0), how: Some("DisplayPort".into()), ..Default::default() },
        ],
        usb: vec![
            usb("01", None, "USB 3 hub", "Anker", "hub", 5 * G, None, 0),
            usb("011", Some("01"), "Portable SSD T7", "Samsung", "external", 480_000_000, Some(10 * G), 896),
            usb("012", Some("01"), "Keychron K2", "Keychron", "input", 12_000_000, None, 500),
            usb("02", None, "C920 HD Pro Webcam", "Logitech", "camera", 480_000_000, None, 500),
        ],
        thunderbolt: vec![Item {
            id: "tb-1".into(),
            kind: "thunderbolt",
            name: "CalDigit TS4".into(),
            detail: Some("CalDigit".into()),
            speed: Some(Speed { now: "40 Gbit/s".into(), best: None }),
            facts: List::default().add("Maker", Some("CalDigit")).0,
            ..Default::default()
        }],
        bluetooth: vec![Item { id: "bt-1".into(), kind: "headphones", name: "AirPods Pro".into(), detail: Some("Battery 76%".into()), level: Some(0.76), facts: List::default().add("Left", Some("76%")).add("Right", Some("81%")).add("Case", Some("54%")).0, ..Default::default() }],
        networks: vec![
            Network { id: "net-en7".into(), name: "Thunderbolt Ethernet".into(), up: true, now: Some(2_500_000_000), best: Some(2_500_000_000), full_duplex: Some(true), errors: Some((0, 0)), wifi: None },
            Network {
                id: "net-en0".into(),
                name: "Wi-Fi".into(),
                up: true,
                now: Some(1_200_000_000),
                errors: Some((0, 0)),
                wifi: Some(Wifi { standard: Some("Wi-Fi 6 (802.11ax)".into()), band: Some("5 GHz"), channel: Some(149), width: Some(80), signal: Some(-51), noise: Some(-92) }),
                ..Default::default()
            },
        ],
        sound: vec![
            Item { id: "sound-0".into(), kind: "sound", name: "MacBook Pro Speakers".into(), detail: Some("Output in use".into()), ..Default::default() },
            Item { id: "sound-1".into(), kind: "microphone", name: "MacBook Pro Microphone".into(), detail: Some("Input in use".into()), ..Default::default() },
        ],
        cameras: vec![Item { id: "camera-0".into(), kind: "camera", name: "FaceTime HD Camera".into(), ..Default::default() }],
        ..Default::default()
    };
    for (i, name) in PLUGGED.lock().unwrap_or_else(|e| e.into_inner()).iter().enumerate() {
        if name == "stick" {
            facts.usb.push(usb("03", None, "SanDisk Ultra", "SanDisk", "external", 5 * G, Some(5 * G), 224));
            facts.drives.push(Drive {
                id: "disk5".into(),
                name: "SanDisk Ultra".into(),
                how: "USB".into(),
                solid: Some(true),
                size: Some(64 * G),
                volumes: vec![volume("PHOTOS", 21 * G, 64 * G)],
                link: Some((5 * G, Some(5 * G))),
                ..Default::default()
            });
        } else {
            facts.usb.push(usb(&format!("1{i}"), None, name, "", "usb", 480_000_000, None, 100));
        }
    }
    facts.report()
}

#[cfg(test)]
mod tests {
    #[test]
    fn it_has_a_slow_drive_and_a_slow_display() {
        let report = super::read();
        let about: Vec<_> = report.problems.iter().filter_map(|p| p.item.as_deref()).collect();
        assert_eq!(about, ["disk4", "display-2"]);
    }
}
