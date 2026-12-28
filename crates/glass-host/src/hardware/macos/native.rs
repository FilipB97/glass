//! What asks macOS. IOKit, CoreGraphics and CoreAudio are frameworks Glass uses already; the
//! calls below are IOKit's own C interface to its registry (public headers), which has no
//! crate here. CoreWLAN is loaded for one thing: how good the Wi-Fi is, without ever hearing
//! any network's name, which is what the alternative (`system_profiler`) is full of.

use std::collections::HashMap;
use std::ffi::{CStr, c_char, c_int, c_void};
use std::process::Command;
use std::ptr::{NonNull, null, null_mut};
use std::time::Duration;

use objc2::msg_send;
use objc2::rc::Retained;
use objc2::runtime::{AnyClass, AnyObject};
use objc2_core_audio as ca;
use objc2_core_foundation::{CFArray, CFBoolean, CFDictionary, CFRetained, CFString, CFType, CFUUID, CFUUIDBytes};
use objc2_core_graphics as cg;
use objc2_foundation::{NSArray, NSDictionary, NSNumber, NSProcessInfo, NSProcessInfoThermalState, NSString};
use serde_json::{Value, json};

use crate::hardware::facts::{Display, Drive, Facts, Heat, Network, Usb, Volume, Wifi};
use crate::hardware::{Report, What, changed, tool};

type Object = u32;

#[link(name = "IOKit", kind = "framework")]
unsafe extern "C" {
    fn IOServiceMatching(name: *const c_char) -> *mut c_void;
    fn IOServiceGetMatchingServices(port: u32, matching: *mut c_void, found: *mut Object) -> i32;
    fn IOServiceAddMatchingNotification(port: *mut c_void, kind: *const c_char, matching: *mut c_void, told: extern "C" fn(*mut c_void, Object), context: *mut c_void, found: *mut Object) -> i32;
    fn IONotificationPortCreate(port: u32) -> *mut c_void;
    fn IONotificationPortDestroy(port: *mut c_void);
    fn IONotificationPortSetDispatchQueue(port: *mut c_void, queue: *const c_void);
    fn IOIteratorNext(iterator: Object) -> Object;
    fn IOObjectRelease(object: Object) -> i32;
    fn IOObjectConformsTo(object: Object, class: *const c_char) -> u8;
    fn IORegistryEntryCreateCFProperty(entry: Object, key: &CFString, allocator: *const c_void, options: u32) -> *mut CFType;
    fn IORegistryEntryGetParentEntry(entry: Object, plane: *const c_char, parent: *mut Object) -> i32;
    fn IORegistryEntryGetChildIterator(entry: Object, plane: *const c_char, found: *mut Object) -> i32;
    fn IORegistryEntryCreateIterator(entry: Object, plane: *const c_char, options: u32, found: *mut Object) -> i32;
    fn IORegistryEntryGetRegistryEntryID(entry: Object, id: *mut u64) -> i32;
    fn IOCreatePlugInInterfaceForService(service: Object, plugin: *const c_void, interface: *const c_void, made: *mut Com, score: *mut i32) -> i32;
    fn IODestroyPlugInInterface(interface: Com) -> i32;
}

#[link(name = "CoreWLAN", kind = "framework")]
unsafe extern "C" {}

unsafe extern "C" {
    // <notify.h>, in libSystem.
    fn notify_register_dispatch(name: *const c_char, token: *mut c_int, queue: *const c_void, told: *const c_void) -> u32;
    fn notify_cancel(token: c_int) -> u32;
}

const PLANE: &CStr = c"IOService";
const RECURSIVELY: u32 = 1;

/// A registry entry (or iterator), let go of when it's done with.
struct Entry(Object);
impl Drop for Entry {
    fn drop(&mut self) {
        // SAFETY: ours, released once.
        unsafe { IOObjectRelease(self.0) };
    }
}

impl Entry {
    fn all(class: &CStr) -> Vec<Entry> {
        let mut found = 0;
        // SAFETY: the dictionary made here is consumed by the call.
        if unsafe { IOServiceGetMatchingServices(0, IOServiceMatching(class.as_ptr()), &mut found) } != 0 {
            return Vec::new();
        }
        Entry(found).each()
    }

    /// Of an iterator: what's in it.
    fn each(self) -> Vec<Entry> {
        // SAFETY: a valid iterator; each object is ours to release.
        std::iter::from_fn(|| Some(unsafe { IOIteratorNext(self.0) }).filter(|o| *o != 0).map(Entry)).collect()
    }

    fn is(&self, class: &CStr) -> bool {
        // SAFETY: a valid object and a NUL-terminated name.
        unsafe { IOObjectConformsTo(self.0, class.as_ptr()) != 0 }
    }

    fn parent(&self) -> Option<Entry> {
        let mut parent = 0;
        // SAFETY: a valid entry and out pointer.
        (unsafe { IORegistryEntryGetParentEntry(self.0, PLANE.as_ptr(), &mut parent) } == 0 && parent != 0).then_some(Entry(parent))
    }

    fn below(&self, everything: bool) -> Vec<Entry> {
        let mut found = 0;
        // SAFETY: as above.
        let r = unsafe { if everything { IORegistryEntryCreateIterator(self.0, PLANE.as_ptr(), RECURSIVELY, &mut found) } else { IORegistryEntryGetChildIterator(self.0, PLANE.as_ptr(), &mut found) } };
        if r == 0 { Entry(found).each() } else { Vec::new() }
    }

    fn id(&self) -> u64 {
        let mut id = 0;
        // SAFETY: as above.
        unsafe { IORegistryEntryGetRegistryEntryID(self.0, &mut id) };
        id
    }

    /// Only these are asked for: a serial number among the rest is never even read.
    fn read(&self, keys: &[&str]) -> Value {
        keys.iter().map(|k| (k.to_string(), self.one(k))).filter(|(_, v)| !v.is_null()).collect::<serde_json::Map<_, _>>().into()
    }

    fn one(&self, key: &str) -> Value {
        let key = CFString::from_str(key);
        // SAFETY: a valid entry and key; the value is ours (Create), and every property list
        // value is an object of its toll-free bridged class.
        unsafe {
            let v = IORegistryEntryCreateCFProperty(self.0, &key, null(), 0);
            Retained::from_raw(v.cast::<AnyObject>()).map(|v| plain(&v)).unwrap_or_default()
        }
    }
}

/// A property list value. (Raw data is left out.)
fn plain(v: &AnyObject) -> Value {
    // SAFETY: every object is a CFType.
    if let Some(b) = unsafe { &*(v as *const AnyObject as *const CFType) }.downcast_ref::<CFBoolean>() {
        return json!(b.as_bool());
    }
    if let Some(s) = v.downcast_ref::<NSString>() {
        json!(s.to_string())
    } else if let Some(n) = v.downcast_ref::<NSNumber>() {
        json!(n.as_i64())
    } else if let Some(a) = v.downcast_ref::<NSArray>() {
        a.iter().map(|v| plain(&v)).collect()
    } else if let Some(d) = v.downcast_ref::<NSDictionary>() {
        let (keys, values) = d.to_vecs();
        keys.iter().zip(&values).filter_map(|(k, v)| Some((k.downcast_ref::<NSString>()?.to_string(), plain(v)))).filter(|(k, _)| !super::private(k)).collect::<serde_json::Map<_, _>>().into()
    } else {
        Value::Null
    }
}

/// IOKit's plug-ins are COM: a pointer to a table of functions, the first four of which are
/// spoken for (one unused, QueryInterface, AddRef, Release).
type Com = *mut *const [*const c_void; 40];

/// Runs `f` with a device's own interface, if it has one of this kind.
fn with_interface<T>(service: &Entry, plugin: [u8; 16], interface: [u8; 16], f: impl FnOnce(Com) -> Option<T>) -> Option<T> {
    const PLUGIN_INTERFACE: [u8; 16] = [0xC2, 0x44, 0xE8, 0x58, 0x10, 0x9C, 0x11, 0xD4, 0x91, 0xD4, 0x00, 0x50, 0xE4, 0xC6, 0x42, 0x6F];
    // SAFETY: CFUUIDBytes is sixteen bytes.
    let bytes = |b: [u8; 16]| unsafe { std::mem::transmute::<[u8; 16], CFUUIDBytes>(b) };
    let uuid = |b| CFUUID::from_uuid_bytes(None, bytes(b));
    let (kind, wanted) = (uuid(plugin)?, uuid(PLUGIN_INTERFACE)?);
    let raw = |u: &CFUUID| (u as *const CFUUID).cast::<c_void>();
    let (mut made, mut score): (Com, i32) = (null_mut(), 0);
    // SAFETY: valid ids and out pointers. The tables are laid out as IOCFPlugIn.h says; both
    // interfaces are let go of before the service is.
    unsafe {
        if IOCreatePlugInInterfaceForService(service.0, raw(&kind), raw(&wanted), &mut made, &mut score) != 0 || made.is_null() {
            return None;
        }
        let query: unsafe extern "C" fn(Com, CFUUIDBytes, *mut Com) -> i32 = std::mem::transmute((**made)[1]);
        let mut own: Com = null_mut();
        let out = if query(made, bytes(interface), &mut own) == 0 && !own.is_null() {
            let out = f(own);
            let release: unsafe extern "C" fn(Com) -> u32 = std::mem::transmute((**own)[3]);
            release(own);
            out
        } else {
            None
        };
        IODestroyPlugInInterface(made);
        out
    }
}

/// Asks a USB device what it's capable of: a standard request for a descriptor, which needs
/// neither the device opened nor its driver out of the way (IOUSBLib.h, `DeviceRequestTO`).
fn capabilities(device: &Entry) -> Option<Vec<u8>> {
    #[repr(C)]
    struct Request {
        kind: u8,
        request: u8,
        value: u16,
        index: u16,
        length: u16,
        data: *mut c_void,
        done: u32,
        no_data_timeout: u32,
        timeout: u32,
    }
    const CLIENT: [u8; 16] = [0x9d, 0xc7, 0xb7, 0x80, 0x9e, 0xc0, 0x11, 0xD4, 0xa5, 0x4f, 0x00, 0x0a, 0x27, 0x05, 0x28, 0x61];
    const DEVICE_182: [u8; 16] = [0x15, 0x2f, 0xc4, 0x96, 0x48, 0x91, 0x11, 0xD5, 0x9d, 0x52, 0x00, 0x0a, 0x27, 0x80, 0x1e, 0x86];
    const DEVICE_REQUEST_TO: usize = 30;
    with_interface(device, CLIENT, DEVICE_182, |own| {
        // SAFETY: the function at that place in IOUSBDeviceInterface182.
        let ask: unsafe extern "C" fn(Com, *mut Request) -> i32 = unsafe { std::mem::transmute((**own)[DEVICE_REQUEST_TO]) };
        let get = |length: u16| {
            let mut data = vec![0u8; length as usize];
            // From the device, standard, to the device: GET_DESCRIPTOR, of the binary object store.
            let mut r = Request { kind: 0x80, request: 6, value: 0x0f00, index: 0, length, data: data.as_mut_ptr().cast(), done: 0, no_data_timeout: 300, timeout: 500 };
            // SAFETY: the buffer is as long as it says, and outlives the call.
            let ok = unsafe { ask(own, &mut r) } == 0;
            data.truncate(r.done as usize);
            ok.then_some(data)
        };
        let head = get(5)?;
        let all = u16::from_le_bytes([*head.get(2)?, *head.get(3)?]);
        get(all.clamp(5, 1024))
    })
}

/// An NVMe drive's health log (NVMeSMARTLibExternal.h).
fn nvme_log(device: &Entry) -> Option<[u8; 512]> {
    const CLIENT: [u8; 16] = [0xAA, 0x0F, 0xA6, 0xF9, 0xC2, 0xD6, 0x45, 0x7F, 0xB1, 0x0B, 0x59, 0xA1, 0x32, 0x53, 0x29, 0x2F];
    const SMART: [u8; 16] = [0xCC, 0xD1, 0xDB, 0x19, 0xFD, 0x9A, 0x4D, 0xAF, 0xBF, 0x95, 0x12, 0x45, 0x4B, 0x23, 0x0A, 0xB6];
    with_interface(device, CLIENT, SMART, |own| {
        // SAFETY: after the four and a pair of 16-bit version numbers comes SMARTReadData,
        // which fills in 512 bytes.
        let read: unsafe extern "C" fn(Com, *mut u8) -> i32 = unsafe { std::mem::transmute((**own)[5]) };
        let mut log = [0u8; 512];
        (unsafe { read(own, log.as_mut_ptr()) } == 0).then_some(log)
    })
}

struct Mount {
    /// "disk3s1s1".
    device: String,
    at: String,
    volume: Volume,
}

/// What's mounted where people see it.
fn mounts() -> Vec<Mount> {
    const MNT_DONTBROWSE: u32 = 0x0010_0000;
    // SAFETY: first asks how many, then fills in at most as many as there's room for.
    let all = unsafe {
        let n = libc::getfsstat(null_mut(), 0, libc::MNT_NOWAIT);
        let mut all: Vec<libc::statfs> = vec![std::mem::zeroed(); n.max(0) as usize + 4];
        let n = libc::getfsstat(all.as_mut_ptr(), (all.len() * size_of::<libc::statfs>()) as i32, libc::MNT_NOWAIT);
        all.truncate(n.max(0) as usize);
        all
    };
    // SAFETY: the system ends its strings with NUL.
    let string = |s: &[c_char]| unsafe { CStr::from_ptr(s.as_ptr()) }.to_string_lossy().into_owned();
    all.iter()
        .filter(|m| m.f_flags & MNT_DONTBROWSE == 0)
        .filter_map(|m| {
            let at = string(&m.f_mntonname);
            let name = at.rsplit('/').next().unwrap_or_default().to_owned();
            let block = u64::from(m.f_bsize);
            // The system's own volume is sealed, but its space is everyone's.
            let writable = at == "/" || m.f_flags & libc::MNT_RDONLY as u32 == 0;
            Some(Mount { device: string(&m.f_mntfromname).strip_prefix("/dev/")?.to_owned(), at, volume: Volume { name, free: m.f_bavail * block, total: m.f_blocks * block, writable } })
        })
        .collect()
}

fn sysctl(name: &str) -> Option<Vec<u8>> {
    let name = std::ffi::CString::new(name).ok()?;
    let mut len = 0;
    // SAFETY: asks for the length, then fills in that much.
    unsafe {
        if libc::sysctlbyname(name.as_ptr(), null_mut(), &mut len, null_mut(), 0) != 0 {
            return None;
        }
        let mut out = vec![0u8; len];
        (libc::sysctlbyname(name.as_ptr(), out.as_mut_ptr().cast(), &mut len, null_mut(), 0) == 0).then(|| {
            out.truncate(len);
            out
        })
    }
}

/// "12 performance and 4 efficiency", by the names the system has for them.
fn cores() -> Option<String> {
    let number = |name: &str| sysctl(name)?.get(..4).map(|b| i32::from_ne_bytes([b[0], b[1], b[2], b[3]]));
    let kinds: Vec<String> = (0..number("hw.nperflevels").unwrap_or(0))
        .filter_map(|i| {
            let n = number(&format!("hw.perflevel{i}.physicalcpu"))?;
            let name = sysctl(&format!("hw.perflevel{i}.name"))?;
            Some(format!("{n} {}", String::from_utf8_lossy(&name).trim_end_matches('\0').to_lowercase()))
        })
        .collect();
    if kinds.len() > 1 { Some(kinds.join(" and ")) } else { number("hw.physicalcpu").map(|n| n.to_string()) }
}

fn wifi() -> Option<(Wifi, Option<u64>)> {
    let class = AnyClass::get(c"CWWiFiClient")?;
    // SAFETY: CoreWLAN's documented methods, with the types its headers give them. None of
    // them asks for a network's name.
    unsafe {
        let client: Option<Retained<AnyObject>> = msg_send![class, sharedWiFiClient];
        let interface: Option<Retained<AnyObject>> = msg_send![&*client?, interface];
        let i = interface?;
        let on: bool = msg_send![&*i, powerOn];
        let channel: Option<Retained<AnyObject>> = msg_send![&*i, wlanChannel];
        let (Some(channel), true) = (channel, on) else { return Some((Wifi::default(), None)) };
        let (number, width, band): (isize, isize, isize) = (msg_send![&*channel, channelNumber], msg_send![&*channel, channelWidth], msg_send![&*channel, channelBand]);
        let (mode, signal, noise): (isize, isize, isize) = (msg_send![&*i, activePHYMode], msg_send![&*i, rssiValue], msg_send![&*i, noiseMeasurement]);
        let rate: f64 = msg_send![&*i, transmitRate];
        let standard = match mode {
            4 => Some("Wi-Fi 4 (802.11n)"),
            5 => Some("Wi-Fi 5 (802.11ac)"),
            6 => Some("Wi-Fi 6 (802.11ax)"),
            7 => Some("Wi-Fi 7 (802.11be)"),
            1 => Some("802.11a"),
            2 => Some("802.11b"),
            3 => Some("802.11g"),
            _ => None,
        };
        let w = Wifi {
            standard: standard.map(Into::into),
            band: match band {
                1 => Some("2.4 GHz"),
                2 => Some("5 GHz"),
                3 => Some("6 GHz"),
                _ => None,
            },
            channel: u32::try_from(number).ok().filter(|n| *n > 0),
            width: match width {
                1 => Some(20),
                2 => Some(40),
                3 => Some(80),
                4 => Some(160),
                _ => None,
            },
            signal: Some(signal as i32),
            noise: Some(noise as i32),
        };
        Some((w, Some((rate * 1e6) as u64).filter(|r| *r > 0)))
    }
}

/// The displays with a picture on them, apart from the ones Glass makes up.
fn displays(p: &Value) -> Vec<Display> {
    let mut ids = [0u32; 16];
    let mut count = 0;
    // SAFETY: room for as many as it's told.
    if unsafe { cg::CGGetOnlineDisplayList(ids.len() as u32, ids.as_mut_ptr(), &mut count) } != cg::CGError::Success {
        return Vec::new();
    }
    let made_up = |id| [0xF1A5, u32::from_be_bytes(*b"unkn")].contains(&cg::CGDisplayVendorNumber(id));
    ids[..count as usize]
        .iter()
        .filter(|id| !made_up(**id))
        .map(|&id| {
            let mode = cg::CGDisplayCopyDisplayMode(id);
            let mode = mode.as_deref();
            let of = |m: Option<&cg::CGDisplayMode>| (cg::CGDisplayMode::pixel_width(m), cg::CGDisplayMode::pixel_height(m), cg::CGDisplayMode::width(m));
            let hz = |m: Option<&cg::CGDisplayMode>| Some(cg::CGDisplayMode::refresh_rate(m)).filter(|h| *h > 1.0);
            let (w, h, _) = of(mode);
            let (name, how) = super::display_name(p, id);
            let builtin = cg::CGDisplayIsBuiltin(id);
            Display {
                id: format!("display-{id}"),
                name: name.unwrap_or_else(|| if builtin { "Built-in display".into() } else { "Display".into() }),
                builtin,
                main: cg::CGDisplayIsMain(id),
                size: (w > 0).then_some((w as u32, h as u32)),
                hz: hz(mode),
                best_hz: mode.and_then(|now| modes(id).iter().filter(|m| of(Some(m)) == of(Some(now)) && cg::CGDisplayMode::is_usable_for_desktop_gui(Some(m))).filter_map(|m| hz(Some(m))).max_by(f64::total_cmp)),
                how,
            }
        })
        .collect()
}

fn modes(display: u32) -> Vec<CFRetained<cg::CGDisplayMode>> {
    // SAFETY: a constant of CoreGraphics. (Retina modes are only listed when asked for.)
    let key: &NSString = unsafe { &*(cg::kCGDisplayShowDuplicateLowResolutionModes as *const CFString as *const NSString) };
    let options = NSDictionary::from_retained_objects(&[key], &[NSNumber::new_bool(true)]);
    // SAFETY: toll-free bridged; the array holds display modes.
    unsafe {
        let options: &CFDictionary = &*(Retained::as_ptr(&options) as *const CFDictionary);
        let Some(all) = cg::CGDisplayCopyAllDisplayModes(display, Some(options)) else { return Vec::new() };
        (0..CFArray::count(&all)).filter_map(|i| NonNull::new(CFArray::value_at_index(&all, i) as *mut cg::CGDisplayMode).map(|m| CFRetained::retain(m))).collect()
    }
}

/// How long one of `system_profiler`'s chapters may take. (Most take a fifth of a second.)
const LIMIT: Duration = Duration::from_secs(15);

/// What `system_profiler` is asked, a process each, all at once.
const ONCE: &[&str] = &["SPHardwareDataType", "SPMemoryDataType"];
const DEVICES: [&[&str]; 4] = [
    &["SPDisplaysDataType"],
    &["SPThunderboltDataType", "SPPCIDataType", "SPNVMeDataType", "SPSerialATADataType"],
    &["SPBluetoothDataType", "SPAudioDataType"],
    // The slowest by far.
    &["SPCameraDataType"],
];
const POWER: &[&str] = &["SPPowerDataType"];

#[derive(Default)]
pub struct Reader {
    profile: serde_json::Map<String, Value>,
    /// What each USB device said it can do, by its number in the registry: asked once.
    best: HashMap<u64, Option<u64>>,
}

impl Reader {
    pub fn read(&mut self, what: What) -> Report {
        objc2::rc::autoreleasepool(|_| self.facts(what).report())
    }

    fn facts(&mut self, what: What) -> Facts {
        self.ask(what);
        let p = Value::Object(self.profile.clone());
        let usb = self.usb();
        let battery = Entry::all(c"AppleSmartBattery").first().map(|b| b.read(&["BatteryInstalled", "CurrentCapacity", "MaxCapacity", "InstantAmperage", "Voltage", "CycleCount", "IsCharging", "ExternalConnected", "AdapterDetails"])).unwrap_or_default();
        let mut computer = super::computer(&p);
        computer.system = crate::stats::fixed().1.clone();
        computer.cores = cores();
        computer.memory = sysctl("hw.memsize").and_then(|b| Some(u64::from_ne_bytes(b.try_into().ok()?)));
        Facts {
            computer,
            battery: super::battery(&battery, &p),
            adapter: super::adapter(&battery),
            heat: match NSProcessInfo::processInfo().thermalState() {
                NSProcessInfoThermalState::Nominal => Some(Heat::Normal),
                NSProcessInfoThermalState::Fair => Some(Heat::Warm),
                NSProcessInfoThermalState::Serious => Some(Heat::Hot),
                NSProcessInfoThermalState::Critical => Some(Heat::Critical),
                _ => None,
            },
            sensors: Vec::new(),
            drives: drives(&p, &usb),
            displays: displays(&p),
            usb: usb.into_iter().map(|(_, u)| u).collect(),
            thunderbolt: super::thunderbolt(&p),
            bluetooth: super::bluetooth(&p),
            networks: networks(),
            sound: super::sound(&p),
            cameras: super::cameras(&p),
            cards: super::cards(&p),
        }
    }

    fn ask(&mut self, what: What) {
        let mut chapters = vec![POWER];
        if what == What::Devices {
            chapters.extend(DEVICES);
        }
        if !self.profile.contains_key(ONCE[0]) {
            chapters.push(ONCE);
        }
        let said: Vec<Option<String>> = std::thread::scope(|s| {
            let asked: Vec<_> = chapters.iter().map(|c| s.spawn(move || tool(Command::new("/usr/sbin/system_profiler").arg("-json").args(*c), LIMIT))).collect();
            asked.into_iter().map(|a| a.join().ok().flatten()).collect()
        });
        for json in said.into_iter().flatten() {
            if let Value::Object(o) = super::profile(&json) {
                self.profile.extend(o);
            }
        }
    }

    /// By location.
    fn usb(&mut self) -> Vec<(u32, Usb)> {
        let mut seen = HashMap::new();
        let found: Vec<Value> = Entry::all(c"IOUSBHostDevice")
            .iter()
            .map(|d| {
                let mut v = d.read(&["locationID", "kUSBProductString", "USB Product Name", "kUSBVendorString", "USB Vendor Name", "bDeviceClass", "bcdUSB", "UsbLinkSpeed", "UsbPowerSinkAllocation"]);
                v["interfaces"] = d.below(false).iter().filter(|i| i.is(c"IOUSBHostInterface")).map(|i| i.one("bInterfaceClass")).collect();
                // Worth asking: it's new enough to have an answer (2.1), and may do better.
                let new = v["bcdUSB"].as_u64().is_some_and(|b| b >= 0x0210);
                if new && v["bDeviceClass"] != json!(9) && v["UsbLinkSpeed"].as_u64().is_some_and(|s| s < 10_000_000_000) {
                    let id = d.id();
                    let best = self.best.get(&id).copied().unwrap_or_else(|| capabilities(d).and_then(|c| super::usb_best(&c)));
                    seen.insert(id, best);
                    v["best"] = json!(best);
                }
                v
            })
            .collect();
        self.best = seen;
        super::usb(&found).into_iter().filter_map(|u| Some((u32::from_str_radix(u.id.strip_prefix("usb-")?, 16).ok()?, u))).collect()
    }
}

fn drives(p: &Value, usb: &[(u32, Usb)]) -> Vec<Drive> {
    let mounts = mounts();
    Entry::all(c"IOBlockStorageDevice")
        .iter()
        .filter_map(|device| {
            let about = device.read(&["Device Characteristics", "Protocol Characteristics", "NVMe SMART Capable"]);
            let media: Vec<Value> = device.below(true).iter().filter(|e| e.is(c"IOMedia")).map(|m| m.read(&["BSD Name", "Whole", "Size", "FullName"])).collect();
            let whole = media.iter().find(|m| m["Whole"] == json!(true))?;
            let (mut link, mut tunnelled) = (None, false);
            let mut up = device.parent();
            while let Some(e) = up {
                if e.is(c"IOUSBHostDevice") {
                    let at = e.one("locationID").as_u64();
                    link = usb.iter().find(|(l, _)| Some(u64::from(*l)) == at).map(|(_, u)| u);
                    break;
                }
                tunnelled |= e.is(c"IOPCIDevice") && e.one("IOPCITunnelled") == json!(true);
                up = e.parent();
            }
            let mut d = super::drive(&about, whole, link, tunnelled)?;
            if about["NVMe SMART Capable"] == json!(true)
                && let Some(log) = nvme_log(device)
            {
                super::health(&mut d, &log);
            }
            d.healthy = d.healthy.or_else(|| super::smart(p, &d.id));
            d.volumes = mounts
                .iter()
                .filter_map(|m| {
                    // The system runs from a snapshot of its volume: disk3s1s1, of disk3s1.
                    let snapshot = m.at == "/" && m.device.matches('s').count() > 2;
                    let name = if snapshot { m.device.rsplit_once('s')?.0 } else { &m.device };
                    let v = media.iter().find(|v| v["BSD Name"] == json!(name))?;
                    let mut volume = m.volume.clone();
                    if let Some(name) = v["FullName"].as_str().filter(|_| m.at == "/") {
                        volume.name = name.into();
                    } else if volume.name.is_empty() {
                        volume.name = "System".into();
                    }
                    Some(volume)
                })
                .collect();
            Some(d)
        })
        .collect()
}

fn networks() -> Vec<Network> {
    let limit = Duration::from_secs(5);
    let Some(ports) = tool(Command::new("/usr/sbin/networksetup").arg("-listallhardwareports"), limit) else { return Vec::new() };
    let said = tool(Command::new("/sbin/ifconfig").arg("-am"), limit).unwrap_or_default();
    let counts = sysinfo::Networks::new_with_refreshed_list();
    super::ports(&ports)
        .into_iter()
        .filter_map(|(name, device)| {
            let mut n = super::network(&said, &device, &name)?;
            n.errors = counts.iter().find(|(c, _)| **c == device).map(|(_, c)| (c.total_errors_on_received(), c.total_errors_on_transmitted()));
            if name == "Wi-Fi" {
                let (w, rate) = wifi().unwrap_or_default();
                (n.wifi, n.now, n.best) = (Some(w), rate, None);
            }
            Some(n)
        })
        .collect()
}

/// The system's own word that something changed. Stops when dropped.
pub struct Watch {
    queue: dispatch2::DispatchRetained<dispatch2::DispatchQueue>,
    port: *mut c_void,
    found: Vec<Entry>,
    tokens: Vec<c_int>,
}

extern "C" fn came_or_went(_: *mut c_void, found: Object) {
    // Told again only once these have been taken.
    // SAFETY: the notification's own iterator, which stays ours.
    while let Some(o) = Some(unsafe { IOIteratorNext(found) }).filter(|o| *o != 0) {
        drop(Entry(o));
    }
    changed(What::Devices);
}

unsafe extern "C-unwind" fn display_changed(_: u32, flags: cg::CGDisplayChangeSummaryFlags, _: *mut c_void) {
    if !flags.contains(cg::CGDisplayChangeSummaryFlags::BeginConfigurationFlag) {
        changed(What::Devices);
    }
}

unsafe extern "C-unwind" fn sound_changed(_: ca::AudioObjectID, _: u32, _: NonNull<ca::AudioObjectPropertyAddress>, _: *mut c_void) -> i32 {
    changed(What::Devices);
    0
}

const SOUND_DEVICES: ca::AudioObjectPropertyAddress = ca::AudioObjectPropertyAddress { mSelector: ca::kAudioHardwarePropertyDevices, mScope: ca::kAudioObjectPropertyScopeGlobal, mElement: ca::kAudioObjectPropertyElementMain };

pub fn watch() -> Watch {
    let queue = dispatch2::DispatchQueue::new("dev.glassdesk.hardware", None);
    let raw: *const c_void = (&*queue as *const dispatch2::DispatchQueue).cast();
    let (mut found, mut tokens) = (Vec::new(), Vec::new());
    // SAFETY: documented calls. The callbacks carry no pointer of ours, and everything is
    // undone in `drop`.
    let port = unsafe {
        let port = IONotificationPortCreate(0);
        IONotificationPortSetDispatchQueue(port, raw);
        // (Bluetooth keyboards and mice are HID devices; headphones, sound devices.)
        for class in [c"IOUSBHostDevice", c"IOThunderboltSwitch", c"IOMedia", c"IOHIDDevice", c"IOEthernetInterface"] {
            for kind in [c"IOServiceFirstMatch", c"IOServiceTerminate"] {
                let mut all = 0;
                if IOServiceAddMatchingNotification(port, kind.as_ptr(), IOServiceMatching(class.as_ptr()), came_or_went, null_mut(), &mut all) == 0 {
                    // What's there already. Nothing more is told until it's been taken.
                    while let Some(o) = Some(IOIteratorNext(all)).filter(|o| *o != 0) {
                        drop(Entry(o));
                    }
                    found.push(Entry(all));
                }
            }
        }
        // The network, volumes, the charger, and each percent of the battery.
        let told = block2::RcBlock::new(|_: c_int| changed(What::Small));
        for name in [c"com.apple.system.config.network_change", c"com.apple.system.kernel.mount", c"com.apple.system.kernel.unmount", c"com.apple.system.powersources.source", c"com.apple.system.powersources.percent"] {
            let mut token = 0;
            if notify_register_dispatch(name.as_ptr(), &mut token, raw, block2::RcBlock::as_ptr(&told).cast()) == 0 {
                tokens.push(token);
            }
        }
        let _ = cg::CGDisplayRegisterReconfigurationCallback(Some(display_changed), null_mut());
        ca::AudioObjectAddPropertyListener(ca::kAudioObjectSystemObject as u32, NonNull::from(&SOUND_DEVICES), Some(sound_changed), null_mut());
        port
    };
    Watch { queue, port, found, tokens }
}

impl Drop for Watch {
    fn drop(&mut self) {
        // SAFETY: what `watch` started, once each. On the queue, so nothing is told meanwhile.
        unsafe {
            ca::AudioObjectRemovePropertyListener(ca::kAudioObjectSystemObject as u32, NonNull::from(&SOUND_DEVICES), Some(sound_changed), null_mut());
            let _ = cg::CGDisplayRemoveReconfigurationCallback(Some(display_changed), null_mut());
            for t in self.tokens.drain(..) {
                notify_cancel(t);
            }
            self.found.clear();
            let port = self.port as usize;
            self.queue.exec_sync(move || IONotificationPortDestroy(port as *mut c_void));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// This very Mac, read only: `cargo test -p glass-host this_mac -- --ignored --nocapture`.
    /// (What it prints is about its owner: not for sharing.)
    #[test]
    #[ignore]
    fn this_mac() {
        let from = std::time::Instant::now();
        let told = watch();
        let mut reader = Reader::default();
        let report = reader.read(What::Devices);
        println!("{:?}", from.elapsed());
        println!("{}", serde_json::to_string_pretty(&report).unwrap());
        for d in Entry::all(c"IOUSBHostDevice") {
            println!("capable of {:?}", capabilities(&d).map(|c| super::super::usb_best(&c)));
        }
        let again = std::time::Instant::now();
        assert_eq!(reader.read(What::Small).sections.len(), report.sections.len());
        println!("again {:?}", again.elapsed());
        drop(told);
        assert!(report.sections.iter().any(|s| s.id == "computer"));
    }
}
