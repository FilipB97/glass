//! What only runs on Linux: a few tools, two calls, and the kernel's own word (netlink) that a
//! device came or went. No polling: the thread sleeps until there's something to hear.

use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::path::Path;
use std::process::Command;
use std::time::Duration;

use super::Asked;
use crate::hardware::{Item, Report, What, changed, tool};

#[derive(Default)]
pub struct Reader {
    bluetooth: Vec<Item>,
}

/// How long one of the tools may take.
const LIMIT: Duration = Duration::from_secs(4);

impl Reader {
    pub fn read(&mut self, what: What) -> Report {
        if what == What::Devices {
            self.bluetooth = bluetooth();
        }
        let asked = Asked {
            space: &space,
            iw: &|name| tool(Command::new("iw").args(["dev", name, "link"]), LIMIT),
            fastest: &fastest,
            xrandr: std::env::var_os("DISPLAY").and_then(|_| tool(Command::new("xrandr").arg("--current"), LIMIT)),
            bluetooth: self.bluetooth.clone(),
        };
        let mut facts = super::facts(Path::new("/"), &asked);
        facts.computer.system = crate::stats::fixed().1.clone();
        facts.report()
    }
}

fn bluetooth() -> Vec<Item> {
    // (Asking wakes BlueZ up: only where there's Bluetooth at all.)
    if std::fs::read_dir("/sys/class/bluetooth").is_ok_and(|mut d| d.next().is_none()) || !Path::new("/sys/class/bluetooth").exists() {
        return Vec::new();
    }
    let said = tool(Command::new("bluetoothctl").args(["devices", "Connected"]), LIMIT).unwrap_or_default();
    super::bluetooth_devices(&said).iter().take(16).enumerate().filter_map(|(i, address)| super::bluetooth(&tool(Command::new("bluetoothctl").args(["info", address]), LIMIT)?, i)).collect()
}

fn space(at: &str) -> Option<(u64, u64)> {
    let at = std::ffi::CString::new(at).ok()?;
    // SAFETY: a NUL-terminated path and a struct the call fills in.
    let mut s: libc::statvfs = unsafe { std::mem::zeroed() };
    if unsafe { libc::statvfs(at.as_ptr(), &mut s) } != 0 {
        return None;
    }
    #[allow(clippy::unnecessary_cast)] // u32 on some
    let (free, total, block) = (s.f_bavail as u64, s.f_blocks as u64, s.f_frsize as u64);
    (total > 0).then_some((free * block, total * block))
}

/// `ETHTOOL_GLINKSETTINGS` (linux/ethtool.h), which only reads and is for anyone.
fn fastest(name: &str) -> Option<u64> {
    const SIOCETHTOOL: libc::c_ulong = 0x8946;
    const GLINKSETTINGS: u32 = 0x4c;
    /// `link_mode_masks_nwords`, after two words and six bytes; the masks come after 48 bytes.
    const WORDS: usize = 14;
    const MASKS: usize = 48 / 4;
    // SAFETY: a socket of our own; the kernel fills in at most what the count it was given
    // says (three masks of that many words), for which there's room.
    unsafe {
        let socket = libc::socket(libc::AF_INET, libc::SOCK_DGRAM | libc::SOCK_CLOEXEC, 0);
        if socket < 0 {
            return None;
        }
        let socket = OwnedFd::from_raw_fd(socket);
        let mut settings = [0u32; MASKS + 3 * 127];
        let mut request: libc::ifreq = std::mem::zeroed();
        for (to, from) in request.ifr_name.iter_mut().take(libc::IFNAMSIZ - 1).zip(name.bytes()) {
            *to = from as libc::c_char;
        }
        let words = |s: &[u32]| s.as_ptr().cast::<i8>().add(WORDS).read();
        let mut ask = |settings: &mut [u32]| {
            settings[0] = GLINKSETTINGS;
            request.ifr_ifru.ifru_data = settings.as_mut_ptr().cast();
            libc::ioctl(socket.as_raw_fd(), SIOCETHTOOL as _, &mut request) == 0
        };
        // Asked with no room, it says how much it needs (less than none); then for real.
        if !ask(&mut settings) {
            return None;
        }
        let need = words(&settings);
        if need >= 0 {
            return None;
        }
        settings.fill(0);
        settings.as_mut_ptr().cast::<i8>().add(WORDS).write(-need);
        let n = need.unsigned_abs() as usize;
        (ask(&mut settings) && words(&settings) == -need).then(|| super::fastest(&settings[MASKS..MASKS + n])).flatten()
    }
}

/// Stops when dropped.
pub struct Watch {
    stop: Option<OwnedFd>,
    thread: Option<std::thread::JoinHandle<()>>,
}

impl Drop for Watch {
    fn drop(&mut self) {
        // Closing the pipe is what the thread hears.
        self.stop.take();
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
    }
}

fn netlink(protocol: i32, groups: u32) -> Option<OwnedFd> {
    // SAFETY: a socket of our own, bound to an address of the size given.
    unsafe {
        let s = libc::socket(libc::AF_NETLINK, libc::SOCK_RAW | libc::SOCK_CLOEXEC | libc::SOCK_NONBLOCK, protocol);
        if s < 0 {
            return None;
        }
        let s = OwnedFd::from_raw_fd(s);
        let mut at: libc::sockaddr_nl = std::mem::zeroed();
        at.nl_family = libc::AF_NETLINK as u16;
        at.nl_groups = groups;
        (libc::bind(s.as_raw_fd(), (&raw const at).cast(), size_of::<libc::sockaddr_nl>() as u32) == 0).then_some(s)
    }
}

pub fn watch() -> Watch {
    let mut ends = [0; 2];
    // SAFETY: two descriptors, ours from here on.
    let pipe = unsafe { (libc::pipe2(ends.as_mut_ptr(), libc::O_CLOEXEC) == 0).then(|| (OwnedFd::from_raw_fd(ends[0]), OwnedFd::from_raw_fd(ends[1]))) };
    let Some((stopped, stop)) = pipe else { return Watch { stop: None, thread: None } };
    let thread = std::thread::Builder::new().name("glass-hardware-events".into()).spawn(move || listen(stopped)).ok();
    Watch { stop: Some(stop), thread }
}

fn listen(stopped: OwnedFd) {
    // The kernel's own events (group 1), and links going up and down (RTMGRP_LINK).
    let devices = netlink(libc::NETLINK_KOBJECT_UEVENT, 1);
    let links = netlink(libc::NETLINK_ROUTE, 1);
    let mounts = std::fs::File::open("/proc/self/mounts").ok();
    let fd = |f: Option<i32>| f.unwrap_or(-1);
    let mut on = [
        libc::pollfd { fd: stopped.as_raw_fd(), events: libc::POLLIN, revents: 0 },
        libc::pollfd { fd: fd(devices.as_ref().map(|d| d.as_raw_fd())), events: libc::POLLIN, revents: 0 },
        libc::pollfd { fd: fd(links.as_ref().map(|d| d.as_raw_fd())), events: libc::POLLIN, revents: 0 },
        // (How procfs says something was mounted.)
        libc::pollfd { fd: fd(mounts.as_ref().map(|d| d.as_raw_fd())), events: libc::POLLPRI, revents: 0 },
    ];
    let mut buf = [0u8; 16384];
    loop {
        // SAFETY: valid descriptors (or -1, which is skipped) and a buffer of the size given.
        if unsafe { libc::poll(on.as_mut_ptr(), on.len() as _, -1) } < 0 {
            if std::io::Error::last_os_error().kind() == std::io::ErrorKind::Interrupted {
                continue;
            }
            return;
        }
        if on[0].revents != 0 {
            return;
        }
        let mut heard = None;
        for i in [1, 2] {
            if on[i].revents == 0 {
                continue;
            }
            loop {
                let n = unsafe { libc::recv(on[i].fd, buf.as_mut_ptr().cast(), buf.len(), 0) };
                if n <= 0 {
                    // Too much at once and some was lost: then there's certainly something new.
                    if n < 0 && std::io::Error::last_os_error().raw_os_error() == Some(libc::ENOBUFS) {
                        heard = Some(What::Devices);
                    }
                    break;
                }
                let what = if i == 2 { Some(What::Small) } else { event(&buf[..n as usize]) };
                heard = if what == Some(What::Devices) { what } else { heard.or(what) };
            }
            // One that's broken would wake us for ever.
            if on[i].revents & (libc::POLLHUP | libc::POLLNVAL) != 0 {
                on[i].fd = -1;
            }
        }
        if on[3].revents != 0 {
            heard = heard.or(Some(What::Small));
        }
        if let Some(what) = heard {
            changed(what);
        }
    }
}

/// "add@/devices/…\0ACTION=add\0SUBSYSTEM=usb\0…"
fn event(message: &[u8]) -> Option<What> {
    let kind = message.split(|b| *b == 0).find_map(|l| l.strip_prefix(b"SUBSYSTEM="))?;
    match kind {
        b"usb" | b"block" | b"drm" | b"net" | b"thunderbolt" | b"bluetooth" | b"sound" | b"video4linux" | b"input" => Some(What::Devices),
        b"power_supply" => Some(What::Small),
        _ => None,
    }
}
