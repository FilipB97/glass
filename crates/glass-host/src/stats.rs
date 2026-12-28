//! How this computer is doing (processor, memory, disk, network, power), for an app's list
//! of its owner's computers: goes with a look at the screen (`crate::peek`). Only read when
//! asked. What can't be read is left out.

use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

use serde::Serialize;
use sysinfo::{CpuRefreshKind, MemoryRefreshKind, Networks, System};

#[derive(Serialize, Clone, Debug, Default, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Stats {
    /// "Apple M1 Max".
    #[serde(skip_serializing_if = "Option::is_none")]
    pub chip: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cores: Option<usize>,
    /// "macOS 26.5".
    #[serde(skip_serializing_if = "Option::is_none")]
    pub system: Option<String>,
    /// 0..1, all cores together, since the last time it was read (a minute at most).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cpu: Option<f32>,
    /// Bytes, as are the next three.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub memory_used: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub memory_total: Option<u64>,
    /// The disk the system is on.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub disk_free: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub disk_total: Option<u64>,
    /// Bytes a second.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub down: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub up: Option<f64>,
    /// 0..1, when there's a battery.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub battery: Option<f32>,
    /// On mains power.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub plugged: Option<bool>,
    /// Seconds since it started.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub uptime: Option<u64>,
}

struct Reader {
    system: System,
    networks: Networks,
    at: Instant,
    last: Option<Stats>,
}

/// Several asking at once share an answer this long. (Also about the least time over which
/// processor use means anything.)
const FRESH: Duration = Duration::from_secs(1);
/// Longer ago than this, an average since then says little about now.
const STALE: Duration = Duration::from_secs(60);

/// Blocking: a quarter of a second when it hasn't been asked for a while.
pub fn read() -> Stats {
    static READER: Mutex<Option<Reader>> = Mutex::new(None);
    let mut reader = READER.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(r) = &*reader
        && r.at.elapsed() < FRESH
        && let Some(last) = &r.last
    {
        return last.clone();
    }
    if reader.as_ref().is_none_or(|r| r.at.elapsed() > STALE) {
        let mut system = System::new();
        system.refresh_cpu_specifics(CpuRefreshKind::new().with_cpu_usage());
        *reader = Some(Reader { system, networks: Networks::new_with_refreshed_list(), at: Instant::now(), last: None });
        std::thread::sleep(Duration::from_millis(250));
    }
    let r = reader.as_mut().expect("just made");
    let secs = r.at.elapsed().as_secs_f64();
    r.at = Instant::now();
    r.system.refresh_cpu_specifics(CpuRefreshKind::new().with_cpu_usage());
    r.system.refresh_memory_specifics(MemoryRefreshKind::new().with_ram());
    r.networks.refresh();
    // The busiest one each way: what goes through a VPN goes through the network under it too.
    let busiest = |of: fn(&sysinfo::NetworkData) -> u64| r.networks.iter().filter(|(name, _)| !loopback(name)).map(|(_, n)| of(n)).max().map(|b| b as f64 / secs);
    let (memory, disk, power) = (r.system.total_memory(), disk(), power());
    let stats = Stats {
        chip: fixed().0.clone(),
        cores: r.system.physical_core_count(),
        system: fixed().1.clone(),
        cpu: Some((r.system.global_cpu_usage() / 100.0).clamp(0.0, 1.0)).filter(|c| c.is_finite()),
        memory_used: (memory > 0).then(|| r.system.used_memory().min(memory)),
        memory_total: (memory > 0).then_some(memory),
        disk_free: disk.map(|d| d.0),
        disk_total: disk.map(|d| d.1),
        down: busiest(sysinfo::NetworkData::received),
        up: busiest(sysinfo::NetworkData::transmitted),
        battery: power.0.map(|p| f32::from(p) / 100.0),
        plugged: power.1,
        uptime: Some(System::uptime()).filter(|&u| u > 0),
    };
    r.last = Some(stats.clone());
    stats
}

fn loopback(name: &str) -> bool {
    name == "lo" || name == "lo0" || name.to_ascii_lowercase().contains("loopback")
}

/// The chip and the system, which don't change while Glass runs.
pub(crate) fn fixed() -> &'static (Option<String>, Option<String>) {
    static FIXED: OnceLock<(Option<String>, Option<String>)> = OnceLock::new();
    FIXED.get_or_init(|| {
        let some = |s: String| Some(s.trim().to_string()).filter(|s| !s.is_empty());
        #[cfg(windows)]
        return (some(crate::platform::system::cpu_name()), some(crate::platform::os_version()));
        #[cfg(not(windows))]
        {
            let mut s = System::new();
            s.refresh_cpu_specifics(CpuRefreshKind::new());
            let chip = s.cpus().first().and_then(|c| some(c.brand().to_string()));
            #[cfg(target_os = "macos")]
            let system = System::os_version().map(|v| format!("macOS {v}"));
            #[cfg(not(target_os = "macos"))]
            let system = std::fs::read_to_string("/etc/os-release").ok().map(|s| crate::fleet::parse_os_release(&s));
            (chip, system)
        }
    })
}

/// (free, total) in bytes, of the disk the system is on.
pub fn disk() -> Option<(u64, u64)> {
    #[cfg(windows)]
    return crate::platform::system::system_disk();
    #[cfg(unix)]
    {
        // SAFETY: a NUL-terminated path and a struct the call fills in.
        let mut s: libc::statvfs = unsafe { std::mem::zeroed() };
        if unsafe { libc::statvfs(c"/".as_ptr(), &mut s) } != 0 {
            return None;
        }
        #[allow(clippy::unnecessary_cast)] // u32 on a Mac, u64 on Linux
        let (free, total, block) = (s.f_bavail as u64, s.f_blocks as u64, s.f_frsize as u64);
        (total > 0).then_some((free * block, total * block))
    }
}

/// The battery's percent, and whether it's on mains power.
fn power() -> (Option<u8>, Option<bool>) {
    #[cfg(windows)]
    return (crate::platform::system::battery(), crate::platform::system::plugged());
    #[cfg(target_os = "macos")]
    return std::process::Command::new("/usr/bin/pmset").args(["-g", "batt"]).output().map(|o| parse_pmset(&String::from_utf8_lossy(&o.stdout))).unwrap_or_default();
    #[cfg(not(any(windows, target_os = "macos")))]
    linux_power(std::path::Path::new("/sys/class/power_supply"))
}

/// "Now drawing from 'AC Power'\n -InternalBattery-0 (id=…)	83%; …"
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
fn parse_pmset(s: &str) -> (Option<u8>, Option<bool>) {
    let from = s.lines().next().unwrap_or_default();
    let plugged = if from.contains("AC Power") { Some(true) } else if from.contains("Battery Power") { Some(false) } else { None };
    // (A UPS is listed too, or a mouse.)
    (s.lines().find(|l| l.contains("InternalBattery")).and_then(crate::fleet::parse_battery), plugged)
}

/// The laptop's own battery and its adapter; a wireless mouse's battery is in there too
/// (`scope` Device).
#[cfg_attr(any(windows, target_os = "macos"), allow(dead_code))]
fn linux_power(dir: &std::path::Path) -> (Option<u8>, Option<bool>) {
    let (mut battery, mut plugged) = (None, None);
    for supply in std::fs::read_dir(dir).into_iter().flatten().flatten() {
        let get = |f: &str| std::fs::read_to_string(supply.path().join(f)).map(|s| s.trim().to_string()).unwrap_or_default();
        match get("type").as_str() {
            "Battery" if get("scope") != "Device" => {
                battery = battery.or(get("capacity").parse::<u8>().ok().filter(|p| *p <= 100));
                if get("status") == "Discharging" {
                    plugged = plugged.or(Some(false));
                }
            }
            "Mains" | "USB" if get("online") == "1" => plugged = Some(true),
            "Mains" => plugged = plugged.or(Some(false)),
            _ => {}
        }
    }
    (battery, plugged)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn this_computer_adds_up() {
        let s = read();
        assert!(s.cpu.is_some_and(|c| (0.0..=1.0).contains(&c)), "{s:?}");
        assert!(s.memory_used.unwrap() > 0 && s.memory_used <= s.memory_total, "{s:?}");
        assert!(s.disk_free <= s.disk_total && s.disk_total.unwrap() > 1 << 30, "{s:?}");
        assert!(s.uptime.unwrap() > 0 && s.system.is_some(), "{s:?}");
        // Asked again at once: the same answer, not one measured over nothing.
        assert_eq!(read(), s);
    }

    #[test]
    fn mac_power() {
        assert_eq!(parse_pmset("Now drawing from 'AC Power'\n -InternalBattery-0 (id=1)\t83%; charging; 0:40 remaining present: true"), (Some(83), Some(true)));
        assert_eq!(parse_pmset("Now drawing from 'Battery Power'\n -InternalBattery-0 (id=1)\t9%; discharging;"), (Some(9), Some(false)));
        assert_eq!(parse_pmset("Now drawing from 'AC Power'\n"), (None, Some(true)));
    }

    #[test]
    fn linux_batteries() {
        let dir = std::env::temp_dir().join(format!("glass-power-{}", std::process::id()));
        let put = |name: &str, files: &[(&str, &str)]| {
            std::fs::create_dir_all(dir.join(name)).unwrap();
            for (f, v) in files {
                std::fs::write(dir.join(name).join(f), format!("{v}\n")).unwrap();
            }
        };
        put("hidpp_battery_0", &[("type", "Battery"), ("scope", "Device"), ("capacity", "20"), ("status", "Discharging")]);
        assert_eq!(linux_power(&dir), (None, None));
        put("BAT0", &[("type", "Battery"), ("capacity", "71"), ("status", "Discharging")]);
        put("AC", &[("type", "Mains"), ("online", "0")]);
        assert_eq!(linux_power(&dir), (Some(71), Some(false)));
        put("AC", &[("type", "Mains"), ("online", "1")]);
        put("BAT0", &[("type", "Battery"), ("capacity", "71"), ("status", "Charging")]);
        assert_eq!(linux_power(&dir), (Some(71), Some(true)));
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
