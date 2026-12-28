//! What each system fills in, how it's shown, and when it's a problem. A problem is only
//! something the system itself says is so: a false alarm is worse than none.

use super::{Fact, Item, Problem, Report, Section, Speed};

/// Everything read, whatever the system.
#[derive(Default, Debug)]
pub struct Facts {
    pub computer: Computer,
    pub battery: Option<Battery>,
    /// The adapter's watts (`Some(None)`: there's one, of unknown watts).
    pub adapter: Option<Option<u32>>,
    pub heat: Option<Heat>,
    pub sensors: Vec<Item>,
    pub drives: Vec<Drive>,
    pub displays: Vec<Display>,
    pub usb: Vec<Usb>,
    pub thunderbolt: Vec<Item>,
    pub bluetooth: Vec<Item>,
    pub networks: Vec<Network>,
    pub sound: Vec<Item>,
    pub cameras: Vec<Item>,
    pub cards: Vec<Item>,
}

#[derive(Default, Debug)]
pub struct Computer {
    pub model: String,
    /// "Mac15,9".
    pub code: Option<String>,
    pub system: Option<String>,
    pub firmware: Option<String>,
    pub chip: Option<String>,
    /// "12 performance and 4 efficiency".
    pub cores: Option<String>,
    /// Bytes.
    pub memory: Option<u64>,
    pub memory_kind: Option<String>,
    pub modules: Vec<Module>,
    /// Places for modules, when known.
    pub slots: Option<u32>,
    pub graphics: Vec<Graphics>,
}

#[derive(Default, Debug)]
pub struct Module {
    pub place: String,
    pub size: u64,
    pub kind: Option<String>,
    /// MT/s: what it runs at, and what it's made for.
    pub speed: Option<u32>,
    pub rated: Option<u32>,
    pub maker: Option<String>,
}

#[derive(Default, Debug)]
pub struct Graphics {
    pub name: String,
    pub cores: Option<u32>,
    pub memory: Option<String>,
    pub driver: Option<String>,
}

#[derive(Default, Debug)]
pub struct Battery {
    /// 0..1.
    pub level: Option<f32>,
    pub charging: Option<bool>,
    pub plugged: Option<bool>,
    pub cycles: Option<u32>,
    /// What it still holds of what it was made to, in percent.
    pub capacity: Option<u32>,
    /// The system says it needs seeing to.
    pub service: bool,
    /// Into the battery, or (less than none) out of it.
    pub watts: Option<f64>,
}

/// How hot the system says it is.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
pub enum Heat {
    Normal,
    Warm,
    Hot,
    Critical,
}

#[derive(Default, Debug)]
pub struct Drive {
    pub id: String,
    pub name: String,
    pub internal: bool,
    /// "USB", "NVMe", "SATA", "Thunderbolt", "SD card".
    pub how: String,
    pub solid: Option<bool>,
    pub size: Option<u64>,
    pub volumes: Vec<Volume>,
    pub healthy: Option<bool>,
    /// °C.
    pub temperature: Option<i32>,
    /// Percent of the writing it was made for.
    pub worn: Option<u8>,
    pub written: Option<u64>,
    pub hours: Option<u64>,
    /// Its USB link: bits a second now, and the most it can do.
    pub link: Option<(u64, Option<u64>)>,
}

#[derive(Default, Debug, Clone, PartialEq)]
pub struct Volume {
    pub name: String,
    pub free: u64,
    pub total: u64,
    pub writable: bool,
}

#[derive(Default, Debug)]
pub struct Display {
    pub id: String,
    pub name: String,
    pub builtin: bool,
    pub main: bool,
    /// Pixels.
    pub size: Option<(u32, u32)>,
    pub hz: Option<f64>,
    /// The most it can do at this very size.
    pub best_hz: Option<f64>,
    pub how: Option<String>,
}

#[derive(Default, Debug, Clone)]
pub struct Usb {
    pub id: String,
    /// The id of what it's plugged into.
    pub parent: Option<String>,
    pub name: String,
    pub maker: Option<String>,
    pub kind: &'static str,
    /// Bits a second.
    pub now: Option<u64>,
    pub best: Option<u64>,
    /// What it asked for.
    pub milliamps: Option<u32>,
}

#[derive(Default, Debug)]
pub struct Network {
    pub id: String,
    pub name: String,
    pub up: bool,
    /// Bits a second.
    pub now: Option<u64>,
    pub best: Option<u64>,
    pub full_duplex: Option<bool>,
    /// Received and sent badly, since it started.
    pub errors: Option<(u64, u64)>,
    pub wifi: Option<Wifi>,
}

#[derive(Default, Debug)]
pub struct Wifi {
    /// "Wi-Fi 6 (802.11ax)".
    pub standard: Option<String>,
    /// "5 GHz".
    pub band: Option<&'static str>,
    pub channel: Option<u32>,
    /// MHz.
    pub width: Option<u32>,
    /// dBm.
    pub signal: Option<i32>,
    pub noise: Option<i32>,
}

const GIGABIT: u64 = 1_000_000_000;
/// The slowest of the fast USB (3.0), and the fastest of the old.
const USB3: u64 = 5 * GIGABIT;
const USB2: u64 = 480_000_000;

/// "480 Mbit/s", "2.5 Gbit/s".
pub fn bits(n: u64) -> String {
    let (n, unit) = if n >= GIGABIT { (n as f64 / 1e9, "Gbit/s") } else { (n as f64 / 1e6, "Mbit/s") };
    format!("{} {unit}", short(n))
}

/// "994.7 GB": thousands, as drives are sold and systems count them.
pub fn bytes(n: u64) -> String {
    let (n, unit) = [(1e12, "TB"), (1e9, "GB"), (1e6, "MB")].into_iter().find(|(u, _)| n as f64 >= u * 0.9995).map_or((n as f64 / 1e3, "KB"), |(u, name)| (n as f64 / u, name));
    format!("{} {unit}", short(n))
}

/// Memory is counted in 1024s.
pub fn memory(n: u64) -> String {
    format!("{} GB", short(n as f64 / (1u64 << 30) as f64))
}

/// At most one digit after the point, and none for nothing.
fn short(n: f64) -> String {
    let s = format!("{n:.1}");
    s.strip_suffix(".0").map(str::to_owned).unwrap_or(s)
}

fn hertz(n: f64) -> String {
    // 59.94 and 119.88 are what people call 60 and 120.
    format!("{} Hz", if (n - n.round()).abs() < 0.13 { n.round().to_string() } else { format!("{n:.1}") })
}

/// A name as a device gives it, fit to be shown: one line, not endless, and without a
/// hardware address (some put theirs in it).
pub fn clean(name: &str) -> String {
    let words: Vec<&str> = name.split(|c: char| c.is_whitespace() || c.is_control()).filter(|w| !w.is_empty() && !address(w)).collect();
    words.join(" ").chars().take(80).collect()
}

fn address(word: &str) -> bool {
    let word = word.trim_matches(|c: char| "()[]<>,".contains(c));
    let parts: Vec<&str> = word.split([':', '-', '_']).collect();
    let hex = |s: &str| s.chars().all(|c| c.is_ascii_hexdigit());
    (parts.len() == 6 && parts.iter().all(|p| p.len() == 2 && hex(p))) || (word.len() == 12 && hex(word) && word.chars().any(|c| c.is_ascii_digit()))
}

fn some(name: &str) -> Option<String> {
    Some(clean(name)).filter(|n| !n.is_empty())
}

/// The facts there are, in order.
#[derive(Default)]
pub struct List(pub Vec<Fact>);
impl List {
    pub fn add(mut self, name: &'static str, value: Option<impl Into<String>>) -> Self {
        if let Some(value) = value.map(Into::into).filter(|v: &String| !v.is_empty()) {
            self.0.push(Fact { name, value });
        }
        self
    }
}

fn join(parts: impl IntoIterator<Item = Option<String>>) -> Option<String> {
    Some(parts.into_iter().flatten().collect::<Vec<_>>().join(" · ")).filter(|s| !s.is_empty())
}

fn speed(now: Option<u64>, best: Option<u64>) -> Option<Speed> {
    now.filter(|n| *n > 0).map(|n| Speed { now: bits(n), best: best.filter(|b| *b > n).map(bits) })
}

impl Computer {
    fn items(self) -> Vec<Item> {
        let mut out = vec![Item {
            id: "computer".into(),
            kind: "computer",
            name: some(&self.model).unwrap_or_else(|| "This computer".into()),
            detail: self.system.clone(),
            facts: List::default().add("Model", self.code).add("System", self.system).add("Firmware", self.firmware).0,
            ..Default::default()
        }];
        if let Some(chip) = self.chip {
            out.push(Item { id: "chip".into(), kind: "chip", name: clean(&chip), detail: self.cores.as_ref().map(|c| format!("{c} cores")), facts: List::default().add("Cores", self.cores).0, ..Default::default() });
        }
        if let Some(size) = self.memory {
            let free = self.slots.map(|s| s.saturating_sub(self.modules.len() as u32)).filter(|_| !self.modules.is_empty());
            // What they all have in common goes for the whole.
            let running = self.modules.iter().map(|m| m.speed).reduce(|a, b| if a == b { a } else { None }).flatten();
            out.push(Item {
                id: "memory".into(),
                kind: "memory",
                name: format!("{} memory", memory(size)),
                detail: join([self.memory_kind.clone().or_else(|| self.modules.first().and_then(|m| m.kind.clone())), running.map(|s| format!("{s} MT/s"))]),
                facts: List::default()
                    .add("Type", self.memory_kind)
                    .add("Slots", self.slots.map(|s| match free { Some(f) => format!("{s}, {f} free"), None => s.to_string() }))
                    .0,
                items: self.modules.into_iter().enumerate().map(|(i, m)| m.item(i)).collect(),
                ..Default::default()
            });
        }
        for (i, g) in self.graphics.into_iter().enumerate() {
            out.push(Item {
                id: format!("graphics-{i}"),
                kind: "graphics",
                name: clean(&g.name),
                detail: join([Some("Graphics".into()), g.cores.map(|c| format!("{c} cores")), g.memory.clone()]),
                facts: List::default().add("Cores", g.cores.map(|c| c.to_string())).add("Memory", g.memory).add("Driver", g.driver).0,
                ..Default::default()
            });
        }
        out
    }
}

impl Module {
    fn item(self, i: usize) -> Item {
        let rated = self.rated.filter(|r| self.speed.is_none_or(|s| *r > s));
        Item {
            id: format!("memory-{i}"),
            kind: "memory",
            name: some(&self.place).unwrap_or_else(|| format!("Module {}", i + 1)),
            detail: join([Some(memory(self.size)), self.kind.clone()]),
            speed: self.speed.map(|s| Speed { now: format!("{s} MT/s"), best: rated.map(|r| format!("{r} MT/s")) }),
            facts: List::default().add("Size", Some(memory(self.size))).add("Type", self.kind).add("Maker", self.maker.and_then(|m| some(&m))).0,
            ..Default::default()
        }
    }
}

/// Below this share of what it held when new, a battery is worn: what makers go by.
const WORN: u32 = 80;

impl Battery {
    fn show(self, problems: &mut Vec<Problem>) -> Item {
        if self.service || self.capacity.is_some_and(|c| c > 0 && c < WORN) {
            problems.push(Problem {
                id: "worn-battery".into(),
                item: Some("battery".into()),
                bad: false,
                text: match self.capacity {
                    Some(c) if c > 0 => format!("The battery is worn: it holds {c}% of what it did when new."),
                    _ => "The battery needs service.".into(),
                },
                remedy: "Have the battery replaced if it doesn’t last long enough.".into(),
            });
        }
        let state = match (self.charging, self.plugged) {
            (Some(true), _) => Some("Charging"),
            (_, Some(true)) => Some("Plugged in, not charging"),
            (_, Some(false)) => Some("On battery"),
            _ => None,
        };
        let watts = self.watts.filter(|w| w.abs() >= 0.5);
        Item {
            id: "battery".into(),
            kind: "battery",
            name: "Battery".into(),
            detail: join([self.level.map(percent), state.map(Into::into)]),
            level: self.level,
            facts: List::default()
                .add("Charge", self.level.map(percent))
                .add("State", state)
                .add(if watts.is_some_and(|w| w < 0.0) { "Using" } else { "Charging at" }, watts.map(|w| format!("{} W", short(w.abs()))))
                .add("Capacity", self.capacity.filter(|c| *c > 0).map(|c| format!("{c}% of new")))
                .add("Charge cycles", self.cycles.filter(|c| *c > 0).map(|c| c.to_string()))
                .add("Condition", self.service.then_some("Needs service"))
                .0,
            ..Default::default()
        }
    }
}

fn percent(level: f32) -> String {
    format!("{}%", (level * 100.0).round())
}

impl Heat {
    fn show(self, problems: &mut Vec<Problem>) -> Item {
        if matches!(self, Heat::Hot | Heat::Critical) {
            problems.push(Problem {
                id: "hot".into(),
                item: Some("heat".into()),
                bad: self == Heat::Critical,
                text: "The computer is hot and slows itself down to cool off.".into(),
                remedy: "Give it air around its vents, and quit what keeps it busy.".into(),
            });
        }
        let word = match self {
            Heat::Normal => "Normal",
            Heat::Warm => "A little warm",
            Heat::Hot => "Hot: running slower",
            Heat::Critical => "Too hot: running much slower",
        };
        Item { id: "heat".into(), kind: "heat", name: "Temperature".into(), detail: Some(word.into()), ..Default::default() }
    }
}

/// Fuller than this and with less left than that, the system soon has no room to work.
const FULL: f64 = 0.10;
const LITTLE: u64 = 25_000_000_000;

impl Drive {
    fn show(self, problems: &mut Vec<Problem>) -> Item {
        let name = some(&self.name).unwrap_or_else(|| "Drive".into());
        let mut problem = |what: &str, bad, text, remedy: &str| problems.push(Problem { id: format!("{what}-{}", self.id), item: Some(self.id.clone()), bad, text, remedy: remedy.into() });
        if self.healthy == Some(false) {
            problem("failing", true, format!("{name} says it’s failing."), "Copy what’s on it somewhere else now, then replace it.");
        } else if self.worn.is_some_and(|w| w >= 100) {
            problem("worn", true, format!("{name} has been written to as much as it was made for."), "It may go on for long, but keep a backup and plan to replace it.");
        }
        // Only the old, slow USB: between two fast ones, the port may well be the fastest there is.
        if let Some((now, Some(best))) = self.link
            && now <= USB2
            && best >= USB3
        {
            problem("slow", false, format!("{name} runs at {}, but can do {}.", bits(now), bits(best)), "Try another port, without a hub in between, and the cable it came with.");
        }
        if self.internal {
            for v in self.volumes.iter().filter(|v| v.writable && v.total > 0 && v.free < LITTLE && (v.free as f64) < v.total as f64 * FULL) {
                problem("full", false, format!("{} is nearly full: {} left.", v.name, bytes(v.free)), "Delete or move big files you don’t need, and empty the trash.");
            }
        }
        let volume = |v: &Volume| format!("{} free of {}", bytes(v.free), bytes(v.total));
        let used = |v: &Volume| (v.total > 0).then(|| 1.0 - (v.free as f64 / v.total as f64) as f32);
        // A drive with one volume is that volume to its owner.
        let only = (self.volumes.len() == 1).then(|| &self.volumes[0]);
        let kind = match self.solid {
            Some(true) => Some("Solid state"),
            Some(false) => Some("Hard disk"),
            None => None,
        };
        Item {
            id: self.id.clone(),
            kind: if self.internal { "drive" } else { "external" },
            detail: join([only.map(volume).or_else(|| self.size.map(bytes)), Some(self.how.clone()).filter(|h| !h.is_empty())]),
            speed: self.link.and_then(|(now, best)| speed(Some(now), best)),
            level: only.and_then(used),
            facts: List::default()
                .add("Size", self.size.map(bytes))
                .add("Volume", only.map(|v| v.name.clone()))
                .add("Free", only.map(|v| bytes(v.free)))
                .add("Connected by", Some(self.how.clone()))
                .add("Kind", kind)
                .add("Health", self.healthy.map(|h| if h { "Good" } else { "Failing" }))
                .add("Temperature", self.temperature.map(|t| format!("{t} °C")))
                .add("Wear", self.worn.map(|w| format!("{w}% of its writing life")))
                .add("Written", self.written.map(bytes))
                .add("Powered on", self.hours.map(|h| format!("{h} hours")))
                .0,
            items: if only.is_some() {
                Vec::new()
            } else {
                self.volumes
                    .iter()
                    .enumerate()
                    .map(|(i, v)| Item { id: format!("{}-{i}", self.id), kind: "volume", name: v.name.clone(), detail: Some(volume(v)), level: used(v), quiet: true, ..Default::default() })
                    .collect()
            },
            quiet: self.how == "USB",
            name,
        }
    }
}

impl Display {
    fn show(self, problems: &mut Vec<Problem>) -> Item {
        let name = some(&self.name).unwrap_or_else(|| "Display".into());
        let better = self.hz.zip(self.best_hz).filter(|(now, best)| *best >= now * 1.15 && *best - now >= 10.0);
        if let Some((now, best)) = better {
            problems.push(Problem {
                id: format!("slow-{}", self.id),
                item: Some(self.id.clone()),
                bad: false,
                text: format!("{name} runs at {}, but can do {}.", hertz(now), hertz(best)),
                remedy: format!("Choose {} in the computer’s display settings.", hertz(best)),
            });
        }
        let size = self.size.map(|(w, h)| format!("{w} × {h}"));
        Item {
            detail: join([size.clone(), self.main.then(|| "Main".into())]),
            speed: self.hz.map(|hz| Speed { now: hertz(hz), best: better.map(|(_, best)| hertz(best)) }),
            facts: List::default()
                .add("Resolution", size)
                .add("Best refresh rate", self.best_hz.map(hertz))
                .add("Connected by", self.how.or_else(|| self.builtin.then(|| "Built in".into())))
                .0,
            id: self.id,
            kind: if self.builtin { "laptop" } else { "display" },
            name,
            ..Default::default()
        }
    }
}

impl Usb {
    fn show(self, items: Vec<Item>) -> Item {
        // A hub is two, a fast one and a slow one: the slow one's better half is listed too.
        let best = self.best.filter(|_| self.kind != "hub");
        Item {
            detail: self.maker.as_deref().and_then(some).filter(|m| !self.name.starts_with(m.as_str())),
            speed: speed(self.now, best),
            facts: List::default().add("Maker", self.maker.as_deref().and_then(some)).add("Takes up to", self.milliamps.filter(|m| *m > 0).map(|m| format!("{m} mA"))).0,
            name: some(&self.name).unwrap_or_else(|| "USB device".into()),
            id: self.id,
            kind: self.kind,
            items,
            ..Default::default()
        }
    }

    /// Each under what it's plugged into.
    fn tree(mut all: Vec<Usb>) -> Vec<Item> {
        let known: std::collections::HashSet<String> = all.iter().map(|u| u.id.clone()).collect();
        all.sort_by(|a, b| a.id.cmp(&b.id));
        fn under(parent: Option<&str>, all: &[Usb], known: &std::collections::HashSet<String>, depth: usize) -> Vec<Item> {
            // (USB itself stops at seven.)
            if depth > 8 {
                return Vec::new();
            }
            all.iter().filter(|u| u.parent.as_deref().filter(|p| known.contains(*p)) == parent).map(|u| u.clone().show(under(Some(&u.id), all, known, depth + 1))).collect()
        }
        under(None, &all, &known, 0)
    }
}

impl Network {
    fn show(self, problems: &mut Vec<Problem>) -> Item {
        let name = some(&self.name).unwrap_or_else(|| "Network".into());
        let wifi = self.wifi.is_some();
        // A Wi-Fi link's speed moves by itself; a cable's says something.
        if self.up
            && !wifi
            && let (Some(now), Some(best)) = (self.now, self.best)
            && now > 0
            && now <= GIGABIT / 10
            && best >= GIGABIT
        {
            problems.push(Problem {
                id: format!("slow-{}", self.id),
                item: Some(self.id.clone()),
                bad: false,
                text: format!("{name} is connected at {}, but can do {}.", bits(now), bits(best)),
                remedy: "Try another network cable, then another port on the router or switch.".into(),
            });
        }
        let w = self.wifi.unwrap_or_default();
        let signal = w.signal.filter(|s| (-120..0).contains(s));
        let strength = signal.map(|s| if s >= -60 { "Strong" } else if s >= -72 { "Fair" } else { "Weak" });
        let up = self.up;
        Item {
            kind: if wifi { "wifi" } else { "ethernet" },
            detail: if up { join([w.band.map(Into::into), strength.map(|s| format!("{s} signal"))]).or_else(|| Some("Connected".into())) } else { Some("Not connected".into()) },
            speed: speed(self.now.filter(|_| up), self.best.filter(|_| !wifi)),
            facts: List::default()
                .add("Fastest", self.best.map(bits))
                .add("Duplex", self.full_duplex.filter(|_| up && !wifi).map(|f| if f { "Full" } else { "Half" }))
                .add("Standard", w.standard)
                .add("Band", w.band)
                .add("Channel", w.channel.map(|c| match w.width { Some(mhz) => format!("{c}, {mhz} MHz wide"), None => c.to_string() }))
                .add("Signal", signal.map(|s| format!("{s} dBm")))
                .add("Noise", w.noise.filter(|n| (-120..0).contains(n)).map(|n| format!("{n} dBm")))
                .add("Errors", self.errors.filter(|_| up).map(|(i, o)| if i + o == 0 { "None".into() } else { format!("{i} received, {o} sent") }))
                .0,
            id: self.id,
            name,
            ..Default::default()
        }
    }
}

impl Facts {
    pub fn report(self) -> Report {
        let mut problems = Vec::new();
        let p = &mut problems;
        let mut computer = self.computer.items();
        if self.battery.is_some() {
            computer[0].kind = "laptop";
        }
        let mut power: Vec<Item> = self.battery.map(|b| b.show(p)).into_iter().collect();
        power.extend(self.adapter.map(|watts| Item { id: "adapter".into(), kind: "adapter", name: "Power adapter".into(), detail: watts.map(|w| format!("{w} W")), ..Default::default() }));
        power.extend(self.heat.map(|h| h.show(p)));
        power.extend(self.sensors);
        let mut drives = self.drives;
        drives.sort_by_key(|d| !d.internal);
        let mut networks = self.networks;
        networks.sort_by_key(|n| !n.up);
        let sections = [
            ("computer", "Computer", computer),
            ("power", "Power and temperature", power),
            ("drives", "Drives", drives.into_iter().map(|d| d.show(p)).collect()),
            ("displays", "Displays", self.displays.into_iter().map(|d| d.show(p)).collect()),
            ("network", "Network", networks.into_iter().map(|n| n.show(p)).collect()),
            ("usb", "USB", Usb::tree(self.usb)),
            ("thunderbolt", "Thunderbolt", self.thunderbolt),
            ("bluetooth", "Bluetooth", self.bluetooth),
            ("sound", "Sound", self.sound),
            ("cameras", "Cameras", self.cameras),
            ("cards", "PCI Express", self.cards),
        ];
        problems.sort_by_key(|p| !p.bad);
        Report { problems, sections: sections.into_iter().filter(|(_, _, items)| !items.is_empty()).map(|(id, title, items)| Section { id, title, items }).collect() }
    }
}

/// What a USB device is, from its own class and its interfaces'. (USB-IF's class codes.)
#[cfg_attr(windows, allow(dead_code))]
pub fn usb_kind(class: u64, interfaces: &[u64]) -> &'static str {
    let has = |c: u64| class == c || interfaces.contains(&c);
    if class == 9 {
        "hub"
    } else if has(8) {
        "external"
    } else if has(14) {
        "camera"
    } else if has(1) {
        "sound"
    } else if has(7) {
        "printer"
    } else if has(3) {
        "input"
    } else {
        "usb"
    }
}

/// The most a device can do, from its binary object store (USB 3.2, 9.6.2): what it says it's
/// capable of, wherever it's plugged in.
#[cfg_attr(windows, allow(dead_code))]
pub fn usb_best(bos: &[u8]) -> Option<u64> {
    if bos.len() < 5 || bos[1] != 0x0f {
        return None;
    }
    let mut best = None;
    let mut rest = bos.get(bos[0] as usize..)?;
    while rest.len() >= 3 && rest[0] >= 3 {
        let d = rest.get(..rest[0] as usize)?;
        if d[1] == 0x10 {
            let speed = match d[2] {
                // SuperSpeed: bit 3 of the speeds it works at is 5 Gbit/s.
                3 if d.len() >= 6 && d[4] & 0b1000 != 0 => Some(5_000_000_000),
                // SuperSpeedPlus: each kind of lane it has, and how fast.
                10 if d.len() >= 16 => d[12..].chunks_exact(4).map(|a| {
                    let a = u32::from_le_bytes([a[0], a[1], a[2], a[3]]);
                    let unit = [1u64, 1_000, 1_000_000, 1_000_000_000][(a >> 4 & 3) as usize];
                    u64::from(a >> 16) * unit
                }).max(),
                _ => None,
            };
            best = best.max(speed);
        }
        rest = &rest[d.len()..];
    }
    // (More than any USB there is: it says something else than it means.)
    best.filter(|b| *b <= 20_000_000_000)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn of(f: impl FnOnce(&mut Facts)) -> Vec<String> {
        let mut facts = Facts::default();
        f(&mut facts);
        facts.report().problems.into_iter().map(|p| p.id).collect()
    }

    #[test]
    fn numbers_read_as_people_say_them() {
        assert_eq!(bits(480_000_000), "480 Mbit/s");
        assert_eq!(bits(2_500_000_000), "2.5 Gbit/s");
        assert_eq!(bits(1_500_000), "1.5 Mbit/s");
        assert_eq!(bytes(1_000_555_581_440), "1 TB");
        assert_eq!(bytes(994_662_584_320), "994.7 GB");
        assert_eq!(bytes(999_900_000_000), "1 TB");
        assert_eq!(memory(64 << 30), "64 GB");
        assert_eq!(hertz(59.94), "60 Hz");
        assert_eq!(hertz(119.88), "120 Hz");
        assert_eq!(hertz(164.998), "165 Hz");
    }

    #[test]
    fn names_lose_addresses() {
        assert_eq!(clean("Speaker AA:BB:CC:00:11:22"), "Speaker");
        assert_eq!(clean("Pad (aa-bb-cc-00-11-22)\n"), "Pad");
        assert_eq!(clean("Keyboard  aabbcc001122"), "Keyboard");
        assert_eq!(clean("USB 10/100/1G/2.5G LAN"), "USB 10/100/1G/2.5G LAN");
        assert_eq!(clean(&"x".repeat(500)).len(), 80);
    }

    #[test]
    fn a_drive_on_an_old_port() {
        let drive = |link| move |f: &mut Facts| f.drives.push(Drive { id: "d".into(), how: "USB".into(), link: Some(link), ..Default::default() });
        assert_eq!(of(drive((USB2, Some(10 * GIGABIT)))), ["slow-d"]);
        assert!(of(drive((USB2, None))).is_empty(), "nobody knows if it could do more");
        assert!(of(drive((USB2, Some(USB2)))).is_empty());
        assert!(of(drive((USB3, Some(10 * GIGABIT)))).is_empty(), "the port may be the fastest there is");
    }

    #[test]
    fn drives_that_fill_up_or_fail() {
        let gb = 1_000_000_000;
        let drive = |internal, free, total, writable| move |f: &mut Facts| f.drives.push(Drive { id: "d".into(), internal, volumes: vec![Volume { name: "V".into(), free, total, writable }], ..Default::default() });
        assert_eq!(of(drive(true, 9 * gb, 500 * gb, true)), ["full-d"]);
        assert!(of(drive(true, 90 * gb, 1000 * gb, true)).is_empty(), "plenty, for all it's 9%");
        assert!(of(drive(true, 20 * gb, 128 * gb, true)).is_empty());
        assert!(of(drive(false, gb, 128 * gb, true)).is_empty(), "sticks are filled on purpose");
        assert!(of(drive(true, 0, 10 * gb, false)).is_empty(), "what can't be written is always full");
        assert_eq!(of(|f| f.drives.push(Drive { id: "d".into(), healthy: Some(false), worn: Some(100), ..Default::default() })), ["failing-d"]);
        assert_eq!(of(|f| f.drives.push(Drive { id: "d".into(), healthy: Some(true), worn: Some(100), ..Default::default() })), ["worn-d"]);
    }

    #[test]
    fn displays_below_their_best() {
        let display = |hz, best| move |f: &mut Facts| f.displays.push(Display { id: "s".into(), hz, best_hz: best, ..Default::default() });
        assert_eq!(of(display(Some(60.0), Some(144.0))), ["slow-s"]);
        assert!(of(display(Some(164.0), Some(165.0))).is_empty());
        assert!(of(display(Some(59.94), Some(60.0))).is_empty());
        assert!(of(display(None, Some(144.0))).is_empty());
    }

    #[test]
    fn a_gigabit_adapter_at_a_tenth() {
        let net = |up, now, best, wifi: bool| move |f: &mut Facts| f.networks.push(Network { id: "n".into(), up, now, best, wifi: wifi.then(Wifi::default), ..Default::default() });
        assert_eq!(of(net(true, Some(100_000_000), Some(GIGABIT), false)), ["slow-n"]);
        assert!(of(net(true, Some(GIGABIT), Some(10 * GIGABIT), false)).is_empty(), "what it's plugged into is the likelier limit");
        assert!(of(net(false, Some(100_000_000), Some(GIGABIT), false)).is_empty());
        assert!(of(net(true, Some(100_000_000), None, false)).is_empty());
        assert!(of(net(true, Some(50_000_000), Some(GIGABIT), true)).is_empty(), "Wi-Fi slows down when idle");
    }

    #[test]
    fn batteries_and_heat() {
        let battery = |capacity, service| move |f: &mut Facts| f.battery = Some(Battery { capacity, service, ..Default::default() });
        assert_eq!(of(battery(Some(71), false)), ["worn-battery"]);
        assert_eq!(of(battery(None, true)), ["worn-battery"]);
        assert!(of(battery(Some(80), false)).is_empty());
        assert!(of(battery(Some(0), false)).is_empty(), "nothing read, not nothing left");
        assert!(of(|f| f.heat = Some(Heat::Warm)).is_empty());
        assert_eq!(of(|f| f.heat = Some(Heat::Hot)), ["hot"]);
    }

    #[test]
    fn hubs_hold_what_is_in_them() {
        let usb = |id: &str, parent: Option<&str>, kind| Usb { id: id.into(), parent: parent.map(Into::into), kind, now: Some(USB2), best: Some(USB3), ..Default::default() };
        let tree = Usb::tree(vec![usb("b", Some("a"), "usb"), usb("a", None, "hub"), usb("c", Some("gone"), "usb")]);
        assert_eq!(tree.len(), 2, "one whose hub isn't known isn't lost: {tree:?}");
        assert_eq!((tree[0].id.as_str(), tree[0].items[0].id.as_str()), ("a", "b"));
        assert!(tree[0].speed.as_ref().unwrap().best.is_none(), "a hub's other half is listed too");
    }
}
