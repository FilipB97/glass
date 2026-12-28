//! Windows: its management classes (CIM), read in one go by a PowerShell script that asks only
//! for what's shown, and what those don't know from the calls in `windows/native.rs`. What the
//! script says is taken apart here, so it's tested anywhere.
//!
//! Left out: the Wi-Fi's band, channel and signal (Windows only gives them along with the
//! network's name, and to those allowed to know where the computer is), temperatures and fans
//! (nothing documented gives them without an administrator).

use serde_json::Value;

use super::Item;
use super::facts::{Battery, Computer, Drive, Graphics, Module, Network, Usb, Volume, Wifi, clean};

#[cfg(windows)]
mod native;
#[cfg(windows)]
pub use native::{Reader, watch};

/// What's asked. `$all` is false for the parts that change by themselves. Every class is asked
/// for these properties alone: serial numbers and addresses aren't among them, but for a
/// drive's place in the device tree (`PNPDeviceID`), which goes no further than this process.
#[cfg_attr(not(windows), allow(dead_code))]
const SCRIPT: &str = r#"
$ErrorActionPreference = 'SilentlyContinue'
$ProgressPreference = 'SilentlyContinue'
[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding $false
function Ask($class, $properties, $filter, $space = 'root/cimv2') {
  $a = @{ ClassName = $class; Namespace = $space; Property = $properties }
  if ($filter) { $a.Filter = $filter }
  @(Get-CimInstance @a | Select-Object $properties)
}
$r = @{}
$r.volumes = Ask Win32_LogicalDisk DeviceID,VolumeName,FreeSpace,Size,DriveType 'DriveType=2 OR DriveType=3'
$r.places = @(Get-CimInstance Win32_LogicalDiskToPartition | ForEach-Object { @{ disk = $_.Antecedent.DeviceID; volume = $_.Dependent.DeviceID } })
$r.full = Ask BatteryFullChargedCapacity FullChargedCapacity $null 'root/wmi'
$r.design = Ask BatteryStaticData DesignedCapacity $null 'root/wmi'
$r.cycles = Ask BatteryCycleCount CycleCount $null 'root/wmi'
$r.battery = Ask BatteryStatus Charging,PowerOnline,ChargeRate,DischargeRate,RemainingCapacity $null 'root/wmi'
$r.network = @(Get-NetAdapter -Physical | ForEach-Object {
  $s = Get-NetAdapterStatistics -Name $_.Name
  $d = Get-NetAdapterAdvancedProperty -Name $_.Name -RegistryKeyword '*SpeedDuplex'
  @{ id = $_.ifIndex; name = $_.Name; medium = [int]$_.NdisPhysicalMedium; up = ([string]$_.Status -eq 'Up'); speed = $_.Speed; full = $_.FullDuplex; speeds = @($d.ValidRegistryValues); in = $s.ReceivedPacketErrors; out = $s.OutboundPacketErrors }
})
if ($all) {
  $r.computer = Ask Win32_ComputerSystem Manufacturer,Model,TotalPhysicalMemory
  $r.product = Ask Win32_ComputerSystemProduct Version
  $r.bios = Ask Win32_BIOS SMBIOSBIOSVersion
  $r.chip = Ask Win32_Processor Name,NumberOfCores
  $r.modules = Ask Win32_PhysicalMemory DeviceLocator,Capacity,Speed,ConfiguredClockSpeed,SMBIOSMemoryType,Manufacturer
  $r.slots = Ask Win32_PhysicalMemoryArray MemoryDevices 'Use=3'
  $r.graphics = Ask Win32_VideoController Name,DriverVersion "PNPDeviceID LIKE 'PCI%'"
  $r.disks = Ask Win32_DiskDrive Index,DeviceID,Model,Size,Status,InterfaceType,PNPDeviceID
  $r.physical = @(Get-PhysicalDisk | ForEach-Object { @{ id = $_.DeviceId; bus = [string]$_.BusType; media = [string]$_.MediaType; health = [string]$_.HealthStatus } })
  $r.sound = Ask Win32_SoundDevice Name
  $r.cameras = Ask Win32_PnPEntity Name,Present "PNPClass='Camera'"
}
ConvertTo-Json -InputObject $r -Depth 4 -Compress
"#;

fn list<'a>(v: &'a Value, key: &str) -> &'a [Value] {
    match &v[key] {
        Value::Array(a) => a,
        // PowerShell makes a list of one into that one.
        o @ Value::Object(_) => std::slice::from_ref(o),
        _ => &[],
    }
}

fn text(v: &Value, key: &str) -> Option<String> {
    v[key].as_str().map(str::trim).filter(|s| !s.is_empty()).map(str::to_owned)
}

/// A number, which can come as text (64-bit ones do).
fn number(v: &Value) -> Option<u64> {
    v.as_u64().or_else(|| v.as_str()?.trim().parse().ok())
}

fn positive(v: &Value, key: &str) -> Option<u64> {
    number(&v[key]).filter(|n| *n > 0)
}

/// What makers leave in the firmware when they don't fill it in.
fn filled(s: String) -> Option<String> {
    let low = s.to_lowercase();
    let blank = ["to be filled", "system product name", "system version", "system manufacturer", "default string", "o.e.m", "unknown", "undefined"].iter().any(|b| low.contains(b));
    (!blank).then_some(s)
}

fn computer(v: &Value) -> Computer {
    let get = |class: &str, key: &str| list(v, class).first().and_then(|c| text(c, key)).and_then(filled);
    let maker = get("computer", "Manufacturer");
    // Lenovo's model is a code, and its version the name people know.
    let (name, code) = match (get("computer", "Model"), get("product", "Version")) {
        (Some(code), Some(name)) if maker.as_deref() == Some("LENOVO") => (Some(name), Some(code)),
        (name, _) => (name, None),
    };
    let modules: Vec<Module> = list(v, "modules")
        .iter()
        .filter_map(|m| {
            // SMBIOS 3.7, 7.18.2.
            let kind = match number(&m["SMBIOSMemoryType"])? {
                24 => Some("DDR3"),
                26 => Some("DDR4"),
                29 => Some("LPDDR3"),
                30 => Some("LPDDR4"),
                34 => Some("DDR5"),
                35 => Some("LPDDR5"),
                _ => None,
            };
            Some(Module {
                size: positive(m, "Capacity")?,
                place: text(m, "DeviceLocator").unwrap_or_default(),
                kind: kind.map(Into::into),
                speed: positive(m, "ConfiguredClockSpeed").map(|s| s as u32),
                rated: positive(m, "Speed").map(|s| s as u32),
                maker: text(m, "Manufacturer").and_then(filled),
            })
        })
        .collect();
    let installed: u64 = modules.iter().map(|m| m.size).sum();
    let slots: u64 = list(v, "slots").iter().filter_map(|s| positive(s, "MemoryDevices")).sum();
    let cores: u64 = list(v, "chip").iter().filter_map(|c| positive(c, "NumberOfCores")).sum();
    Computer {
        model: match (maker, name) {
            (Some(m), Some(n)) if !n.to_lowercase().starts_with(&m.to_lowercase()) => format!("{m} {n}"),
            (_, Some(n)) => n,
            (m, None) => m.unwrap_or_default(),
        },
        code,
        firmware: get("bios", "SMBIOSBIOSVersion"),
        chip: get("chip", "Name"),
        cores: (cores > 0).then(|| cores.to_string()),
        memory: Some(installed).filter(|m| *m > 0).or_else(|| list(v, "computer").first().and_then(|c| positive(c, "TotalPhysicalMemory"))),
        slots: (slots > 0).then_some(slots as u32),
        modules,
        graphics: list(v, "graphics").iter().filter_map(|g| Some(Graphics { name: text(g, "Name")?, driver: text(g, "DriverVersion"), ..Default::default() })).collect(),
        ..Default::default()
    }
}

/// `usb` finds the USB device a drive's place in the tree hangs from.
fn drives(v: &Value, usb: &dyn Fn(&str) -> Option<Usb>) -> Vec<Drive> {
    list(v, "disks")
        .iter()
        .filter_map(|d| {
            let index = number(&d["Index"])?;
            let more = list(v, "physical").iter().find(|p| number(&p["id"]) == Some(index));
            let says = |key: &str| more.and_then(|p| text(p, key));
            let bus = says("bus").unwrap_or_default();
            // Not a drive but a file that plays one.
            if bus.contains("Virtual") {
                return None;
            }
            let external = bus == "USB" || text(d, "InterfaceType").as_deref() == Some("USB");
            let on = text(d, "PNPDeviceID").filter(|_| external).and_then(|p| usb(&p));
            let how = match bus.as_str() {
                _ if external => "USB",
                "NVMe" => "NVMe",
                "SATA" | "ATA" => "SATA",
                "SAS" => "SAS",
                "RAID" => "RAID",
                "SD" => "SD card",
                "MMC" => "eMMC",
                _ => "",
            };
            let volumes = list(v, "places")
                .iter()
                // "Disk #0, Partition #1"
                .filter(|p| p["disk"].as_str().is_some_and(|x| x.starts_with(&format!("Disk #{index},"))))
                .filter_map(|p| list(v, "volumes").iter().find(|x| x["DeviceID"] == p["volume"]))
                .filter_map(|x| {
                    let letter = text(x, "DeviceID")?;
                    let name = text(x, "VolumeName").map_or_else(|| letter.clone(), |n| format!("{n} ({letter})"));
                    Some(Volume { name, free: number(&x["FreeSpace"])?, total: positive(x, "Size")?, writable: true })
                })
                .collect();
            Some(Drive {
                id: format!("disk{index}"),
                name: text(d, "Model").map(|m| m.trim_end_matches(" USB Device").trim_end_matches(" SCSI Disk Device").to_owned()).unwrap_or_default(),
                internal: !external && bus != "SD",
                how: how.into(),
                solid: match says("media").as_deref() {
                    Some("SSD") => Some(true),
                    Some("HDD") => Some(false),
                    _ => None,
                },
                size: positive(d, "Size"),
                volumes,
                // ("Warning" can be many things: it's left at that.)
                healthy: match (says("health").as_deref(), text(d, "Status").as_deref()) {
                    (Some("Unhealthy"), _) | (_, Some("Pred Fail")) => Some(false),
                    (Some("Healthy"), _) => Some(true),
                    _ => None,
                },
                link: on.and_then(|u| Some((u.now?, u.best))),
                ..Default::default()
            })
        })
        .collect()
}

fn battery(v: &Value) -> (Option<Battery>, Option<Option<u32>>) {
    let get = |class: &str, key: &str| list(v, class).first().and_then(|c| positive(c, key));
    let Some(now) = list(v, "battery").first() else { return (None, None) };
    let (full, design) = (get("full", "FullChargedCapacity"), get("design", "DesignedCapacity"));
    let charging = now["Charging"].as_bool();
    let plugged = now["PowerOnline"].as_bool();
    // (Milliwatts; a battery that doesn't know says so with a huge one.)
    let rate = |key: &str| positive(now, key).filter(|r| *r < 500_000).map(|r| r as f64 / 1000.0);
    let battery = Battery {
        level: positive(now, "RemainingCapacity").zip(full).map(|(n, f)| (n as f32 / f as f32).min(1.0)),
        charging,
        plugged,
        cycles: get("cycles", "CycleCount").map(|c| c as u32),
        capacity: full.zip(design).map(|(f, d)| (f * 100 / d).min(100) as u32),
        service: false,
        watts: if charging == Some(true) { rate("ChargeRate") } else { rate("DischargeRate").map(|w| -w) },
    };
    (Some(battery), (plugged == Some(true)).then_some(None))
}

fn networks(v: &Value) -> Vec<Network> {
    list(v, "network")
        .iter()
        .filter_map(|n| {
            // NDIS_PHYSICAL_MEDIUM: 9 is Wi-Fi, 10 Bluetooth, 14 a cable.
            let medium = number(&n["medium"])?;
            if medium == 10 {
                return None;
            }
            let wifi = medium == 9;
            let up = n["up"].as_bool()?;
            // "*SpeedDuplex", standard since NDIS 6: what the driver lets it be set to.
            let best = n["speeds"].as_array().into_iter().flatten().filter_map(number).filter_map(|s| match s {
                1 | 2 => Some(10),
                3 | 4 => Some(100),
                5 | 6 => Some(1_000),
                7 => Some(10_000),
                2500 => Some(2_500),
                5000 => Some(5_000),
                _ => None,
            });
            Some(Network {
                id: format!("net-{}", number(&n["id"])?),
                name: text(n, "name").unwrap_or_default(),
                up,
                now: positive(n, "speed").filter(|_| up),
                best: best.max().filter(|_| !wifi).map(|m: u64| m * 1_000_000),
                full_duplex: n["full"].as_bool(),
                errors: number(&n["in"]).zip(number(&n["out"])),
                wifi: wifi.then(Wifi::default),
            })
        })
        .collect()
}

fn named(v: &Value, key: &str, kind: &'static str) -> Vec<Item> {
    list(v, key).iter().filter(|c| c["Present"] != Value::Bool(false)).filter_map(|c| text(c, "Name")).enumerate().map(|(i, name)| Item { id: format!("{key}-{i}"), kind, name: clean(&name), ..Default::default() }).collect()
}

/// A USB device as Windows' tree has it.
#[derive(Default)]
#[cfg_attr(not(any(windows, test)), allow(dead_code))]
struct Found {
    /// "PCIROOT(0)#PCI(1400)#USBROOT(0)#USB(2)#USB(3)": its place, port by port.
    place: String,
    name: Option<String>,
    maker: Option<String>,
    class: String,
    service: String,
    /// `USB_DEVICE_SPEED`, and the flags of `USB_NODE_CONNECTION_INFORMATION_EX_V2`.
    speed: Option<u8>,
    flags: Option<u32>,
}

fn usb(f: Found) -> Option<Usb> {
    // (The root hub itself, and a device's functions, aren't devices.)
    let (hub, port) = f.place.rsplit_once("#USB(")?;
    if !port.ends_with(')') || f.place.contains("USBMI(") {
        return None;
    }
    let flag = |bit: u32| f.flags.is_some_and(|x| x >> bit & 1 == 1);
    // At SuperSpeed or more, and SuperSpeedPlus: it doesn't say which of the faster ones.
    let now = match f.speed {
        _ if flag(2) => Some(10_000_000_000),
        _ if flag(0) => Some(5_000_000_000),
        Some(0) => Some(1_500_000),
        Some(1) => Some(12_000_000),
        Some(2) => Some(480_000_000),
        Some(3) => Some(5_000_000_000),
        _ => None,
    };
    let best = if flag(3) { Some(10_000_000_000) } else if flag(1) { Some(5_000_000_000) } else { None };
    let id = |place: &str| format!("usb-{}", place.to_lowercase().replace(|c: char| !c.is_ascii_alphanumeric(), "-"));
    let service = f.service.to_lowercase();
    Some(Usb {
        parent: hub.contains("#USB(").then(|| id(hub)),
        id: id(&f.place),
        name: f.name.unwrap_or_default(),
        // "(Standard USB Host Controller)", "(Generic USB Hub)": Windows' own driver, not a maker.
        maker: f.maker.filter(|m| !m.starts_with('(') && m != "Microsoft"),
        kind: match f.class.to_lowercase().as_str() {
            _ if service.contains("hub") => "hub",
            _ if service == "usbstor" || service == "uaspstor" => "external",
            "hidclass" | "keyboard" | "mouse" => "input",
            "camera" | "image" => "camera",
            "media" => "sound",
            "printer" => "printer",
            _ => "usb",
        },
        now,
        best,
        milliamps: None,
    })
}

/// What a Bluetooth device is, from its class (Assigned Numbers, 2.8): the major one in bits
/// 8 to 12.
#[cfg_attr(not(any(windows, test)), allow(dead_code))]
fn bluetooth_kind(class: u32) -> &'static str {
    match (class >> 8 & 0x1f, class >> 6 & 3) {
        (4, _) => "headphones",
        (5, 1 | 3) => "keyboard",
        (5, 2) => "mouse",
        (5, _) if matches!(class >> 2 & 0xf, 1 | 2) => "gamepad",
        _ => "bluetooth",
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::hardware::facts::Facts;

    const SAID: &str = include_str!("samples/windows.json");

    fn said() -> Value {
        serde_json::from_str(SAID).unwrap()
    }

    #[test]
    fn a_computer() {
        let c = computer(&said());
        assert_eq!((c.model.as_str(), c.code.as_deref()), ("LENOVO ThinkPad T14 Gen 3", Some("21AH0000US")));
        assert_eq!((c.memory, c.slots, c.modules.len()), (Some(16 << 30), Some(2), 1));
        assert_eq!((c.modules[0].speed, c.modules[0].rated, c.modules[0].kind.as_deref()), (Some(2667), Some(3200), Some("DDR4")));
        assert_eq!((c.cores.as_deref(), c.graphics.len()), (Some("12"), 1));
    }

    #[test]
    fn drives_and_what_is_wrong_with_them() {
        let slow = Usb { now: Some(480_000_000), best: Some(5_000_000_000), ..Default::default() };
        let d = drives(&said(), &|place| place.starts_with("USBSTOR").then(|| slow.clone()));
        assert_eq!(d.iter().map(|d| (d.name.as_str(), d.how.as_str(), d.internal, d.solid, d.healthy)).collect::<Vec<_>>(), [
            ("Example NVMe 512GB", "NVMe", true, Some(true), Some(true)),
            ("Example Portable", "USB", false, None, Some(false)),
        ]);
        assert_eq!(d[0].volumes, [Volume { name: "Windows (C:)".into(), free: 12_000_000_000, total: 510_000_000_000, writable: true }]);
        let report = Facts { drives: d, ..Default::default() }.report();
        assert_eq!(report.problems.iter().map(|p| p.id.as_str()).collect::<Vec<_>>(), ["failing-disk1", "full-disk0", "slow-disk1"]);
        assert!(!serde_json::to_string(&report).unwrap().contains("SECRET"));
    }

    #[test]
    fn power_and_network() {
        let (b, adapter) = battery(&said());
        let b = b.unwrap();
        assert_eq!((b.capacity, b.cycles, b.charging, b.watts, adapter), (Some(75), Some(410), Some(true), Some(31.5), Some(None)));
        let n = networks(&said());
        assert_eq!(n.iter().map(|n| (n.name.as_str(), n.up, n.now, n.best, n.wifi.is_some())).collect::<Vec<_>>(), [
            ("Ethernet", true, Some(100_000_000), Some(1_000_000_000), false),
            ("Wi-Fi", false, None, None, true),
        ]);
        assert!(battery(&Value::Null).0.is_none());
    }

    #[test]
    fn the_usb_tree() {
        let at = |place: &str, service: &str, speed, flags| Found { place: place.into(), service: service.into(), name: Some("Thing".into()), speed: Some(speed), flags: Some(flags), ..Default::default() };
        let root = "PCIROOT(0)#PCI(1400)#USBROOT(0)";
        let hub = usb(at(&format!("{root}#USB(2)"), "USBHUB3", 2, 0)).unwrap();
        let drive = usb(at(&format!("{root}#USB(2)#USB(3)"), "UASPStor", 2, 0b1010)).unwrap();
        assert_eq!((hub.kind, hub.parent.as_deref(), hub.now), ("hub", None, Some(480_000_000)));
        assert_eq!((drive.kind, drive.parent.as_deref(), drive.now, drive.best), ("external", Some(hub.id.as_str()), Some(480_000_000), Some(10_000_000_000)));
        assert!(usb(at(root, "USBHUB3", 3, 1)).is_none());
        assert!(usb(at(&format!("{root}#USB(2)#USBMI(0)"), "HidUsb", 1, 0)).is_none());
    }

    #[test]
    fn bluetooth_kinds() {
        assert_eq!([0x240404, 0x002540, 0x002580, 0x002508, 0x5a020c].map(bluetooth_kind), ["headphones", "keyboard", "mouse", "gamepad", "bluetooth"]);
    }
}
