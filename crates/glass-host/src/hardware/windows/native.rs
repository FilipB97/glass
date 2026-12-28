//! What asks Windows: PowerShell for its management classes, and documented calls for the USB
//! tree (CfgMgr and the hubs' own requests, as the SDK's USBView makes them), the displays'
//! modes, connected Bluetooth devices, and word of what's plugged in. All of it from the
//! `windows` crate that's here already, as whoever is signed in, reading only.

use std::ffi::c_void;
use std::time::Duration;

use serde_json::Value;
use windows::Win32::Devices::Bluetooth::{BLUETOOTH_DEVICE_INFO, BLUETOOTH_DEVICE_SEARCH_PARAMS, BluetoothFindDeviceClose, BluetoothFindFirstDevice, BluetoothFindNextDevice};
use windows::Win32::Devices::DeviceAndDriverInstallation as cm;
use windows::Win32::Devices::Display as dc;
use windows::Win32::Devices::Properties as dp;
use windows::Win32::Devices::Usb as wusb;
use windows::Win32::Foundation::{CloseHandle, DEVPROPKEY, HANDLE};
use windows::Win32::Graphics::Gdi::{DEVMODEW, ENUM_CURRENT_SETTINGS, ENUM_DISPLAY_SETTINGS_MODE, EnumDisplaySettingsW};
use windows::Win32::NetworkManagement::IpHelper::{CancelMibChangeNotify2, MIB_IPINTERFACE_ROW, MIB_NOTIFICATION_TYPE, NotifyIpInterfaceChange};
use windows::Win32::Networking::WinSock::AF_UNSPEC;
use windows::Win32::Storage::FileSystem::{CreateFileW, FILE_FLAGS_AND_ATTRIBUTES, FILE_SHARE_READ, FILE_SHARE_WRITE, OPEN_EXISTING};
use windows::Win32::System::IO::DeviceIoControl;
use windows::Win32::System::Power::{DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS, HPOWERNOTIFY, PowerSettingRegisterNotification, PowerSettingUnregisterNotification};
use windows::Win32::System::SystemServices::{GUID_ACDC_POWER_SOURCE, GUID_BATTERY_PERCENTAGE_REMAINING};
use windows::Win32::UI::WindowsAndMessaging::REGISTER_NOTIFICATION_FLAGS;
use windows::core::PCWSTR;

use super::{Found, SCRIPT};
use crate::hardware::facts::{Display, Facts, Usb, clean};
use crate::hardware::{Item, Report, What, changed, tool};

/// How long PowerShell may take (its first start on a slow computer takes many seconds).
const LIMIT: Duration = Duration::from_secs(40);

#[derive(Default)]
pub struct Reader {
    said: serde_json::Map<String, Value>,
    usb: Vec<Usb>,
    bluetooth: Vec<Item>,
}

impl Reader {
    pub fn read(&mut self, what: What) -> Report {
        // (A first try that took too long is made up for by the next.)
        let all = what == What::Devices || !self.said.contains_key("computer");
        let script = format!("$all = ${all}\n{SCRIPT}");
        if let Some(Value::Object(new)) = tool(&mut crate::platform::powershell(&script), LIMIT).and_then(|s| serde_json::from_str(s.trim()).ok()) {
            self.said.extend(new);
        }
        if all {
            self.usb = usb();
            self.bluetooth = bluetooth();
        }
        let v = Value::Object(self.said.clone());
        let mut computer = super::computer(&v);
        let (chip, system) = crate::stats::fixed().clone();
        computer.system = system;
        computer.chip = computer.chip.or(chip);
        let (battery, adapter) = super::battery(&v);
        let on = |place: &str| self.usb_under(place);
        Facts {
            computer,
            battery,
            adapter,
            drives: super::drives(&v, &on),
            displays: displays(),
            usb: self.usb.clone(),
            bluetooth: self.bluetooth.clone(),
            networks: super::networks(&v),
            sound: super::named(&v, "sound", "sound"),
            cameras: super::named(&v, "cameras", "camera"),
            ..Default::default()
        }
        .report()
    }

    /// The USB device a drive (by its device's name) hangs from.
    fn usb_under(&self, device: &str) -> Option<Usb> {
        let mut node = 0;
        // SAFETY: a NUL-terminated name that outlives the calls, and out-parameters.
        unsafe {
            if cm::CM_Locate_DevNodeW(&mut node, PCWSTR(wide(device).as_ptr()), cm::CM_LOCATE_DEVNODE_NORMAL) != cm::CR_SUCCESS || cm::CM_Get_Parent(&mut node, node, 0) != cm::CR_SUCCESS {
                return None;
            }
        }
        let id = super::usb(Found { place: string(node, &dp::DEVPKEY_Device_LocationPaths)?, ..Default::default() })?.id;
        self.usb.iter().find(|u| u.id == id).cloned()
    }
}

fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain([0]).collect()
}

/// Up to the first NUL.
fn narrow(s: &[u16]) -> String {
    String::from_utf16_lossy(&s[..s.iter().position(|c| *c == 0).unwrap_or(s.len())])
}

fn property(node: u32, key: &DEVPROPKEY) -> Option<Vec<u8>> {
    let mut kind = dp::DEVPROPTYPE::default();
    let mut size = 0;
    // SAFETY: asks for the size, then fills in a buffer of it.
    unsafe {
        let _ = cm::CM_Get_DevNode_PropertyW(node, key, &mut kind, None, &mut size, 0);
        if size == 0 || size > 65536 {
            return None;
        }
        let mut out = vec![0u8; size as usize];
        (cm::CM_Get_DevNode_PropertyW(node, key, &mut kind, Some(out.as_mut_ptr()), &mut size, 0) == cm::CR_SUCCESS).then_some(out)
    }
}

/// A text, or the first of a list of them.
fn string(node: u32, key: &DEVPROPKEY) -> Option<String> {
    let bytes = property(node, key)?;
    Some(narrow(&bytes.chunks_exact(2).map(|b| u16::from_le_bytes([b[0], b[1]])).collect::<Vec<_>>())).filter(|s| !s.is_empty())
}

/// What's plugged in now. A device's name to Windows can have its serial number in it: it's
/// only used to find it again.
fn usb() -> Vec<Usb> {
    let filter = wide("USB");
    let flags = cm::CM_GETIDLIST_FILTER_ENUMERATOR | cm::CM_GETIDLIST_FILTER_PRESENT;
    let mut size = 0;
    // SAFETY: a NUL-terminated filter, and a buffer of the size it asks for.
    let ids = unsafe {
        if cm::CM_Get_Device_ID_List_SizeW(&mut size, PCWSTR(filter.as_ptr()), flags) != cm::CR_SUCCESS {
            return Vec::new();
        }
        let mut ids = vec![0u16; size as usize];
        if cm::CM_Get_Device_ID_ListW(PCWSTR(filter.as_ptr()), &mut ids, flags) != cm::CR_SUCCESS {
            return Vec::new();
        }
        ids
    };
    ids.split(|c| *c == 0)
        .filter(|id| !id.is_empty())
        .filter_map(|id| {
            let id: Vec<u16> = id.iter().copied().chain([0]).collect();
            let mut node = 0;
            // SAFETY: a NUL-terminated name and an out-parameter.
            if unsafe { cm::CM_Locate_DevNodeW(&mut node, PCWSTR(id.as_ptr()), cm::CM_LOCATE_DEVNODE_NORMAL) } != cm::CR_SUCCESS {
                return None;
            }
            let link = link(node);
            super::usb(Found {
                place: string(node, &dp::DEVPKEY_Device_LocationPaths)?,
                // What it calls itself, before what its driver does.
                name: [dp::DEVPKEY_Device_BusReportedDeviceDesc, dp::DEVPKEY_Device_FriendlyName, dp::DEVPKEY_Device_DeviceDesc].iter().find_map(|k| string(node, k)),
                maker: string(node, &dp::DEVPKEY_Device_Manufacturer),
                class: string(node, &dp::DEVPKEY_Device_Class).unwrap_or_default(),
                service: string(node, &dp::DEVPKEY_Device_Service).unwrap_or_default(),
                speed: link.map(|l| l.0),
                flags: link.and_then(|l| l.1),
            })
        })
        .collect()
}

/// How a device is connected, as the hub it's on says: its speed, and what more it could do.
fn link(node: u32) -> Option<(u8, Option<u32>)> {
    let port = u32::from_le_bytes(property(node, &dp::DEVPKEY_Device_Address)?.get(..4)?.try_into().ok()?);
    let mut hub = 0;
    let mut id = [0u16; 512];
    let mut size = 0;
    // SAFETY: buffers of the sizes given, structs of the kinds the requests are for (usbioctl.h),
    // and a handle closed below. No access is asked for, which is enough to ask a hub this.
    unsafe {
        if cm::CM_Get_Parent(&mut hub, node, 0) != cm::CR_SUCCESS || cm::CM_Get_Device_IDW(hub, &mut id, 0) != cm::CR_SUCCESS {
            return None;
        }
        let (class, present) = (wusb::GUID_DEVINTERFACE_USB_HUB, cm::CM_GET_DEVICE_INTERFACE_LIST_PRESENT);
        if cm::CM_Get_Device_Interface_List_SizeW(&mut size, &class, PCWSTR(id.as_ptr()), present) != cm::CR_SUCCESS || size < 2 {
            return None;
        }
        let mut path = vec![0u16; size as usize];
        if cm::CM_Get_Device_Interface_ListW(&class, PCWSTR(id.as_ptr()), &mut path, present) != cm::CR_SUCCESS {
            return None;
        }
        let hub = CreateFileW(PCWSTR(path.as_ptr()), 0, FILE_SHARE_READ | FILE_SHARE_WRITE, None, OPEN_EXISTING, FILE_FLAGS_AND_ATTRIBUTES(0), None).ok()?;
        let mut now = wusb::USB_NODE_CONNECTION_INFORMATION_EX { ConnectionIndex: port, ..Default::default() };
        let speed = ask(hub, wusb::IOCTL_USB_GET_NODE_CONNECTION_INFORMATION_EX, &mut now).then_some(now.Speed);
        let mut more = wusb::USB_NODE_CONNECTION_INFORMATION_EX_V2 { ConnectionIndex: port, Length: size_of::<wusb::USB_NODE_CONNECTION_INFORMATION_EX_V2>() as u32, ..Default::default() };
        // USB 1.1, 2.0 and 3.0: what we know to ask about.
        more.SupportedUsbProtocols.ul = 0b111;
        let flags = ask(hub, wusb::IOCTL_USB_GET_NODE_CONNECTION_INFORMATION_EX_V2, &mut more).then_some(more.Flags.ul);
        let _ = CloseHandle(hub);
        speed.map(|s| (s, flags))
    }
}

/// # Safety
/// `about` is the struct that request takes and fills in.
unsafe fn ask<T>(hub: HANDLE, request: u32, about: &mut T) -> bool {
    let (at, size) = ((about as *mut T).cast::<c_void>(), size_of::<T>() as u32);
    let mut done = 0;
    unsafe { DeviceIoControl(hub, request, Some(at), size, Some(at), size, Some(&mut done), None) }.is_ok()
}

/// Those connected now; it isn't asked to look for others. (Their addresses stay here.)
fn bluetooth() -> Vec<Item> {
    let search = BLUETOOTH_DEVICE_SEARCH_PARAMS { dwSize: size_of::<BLUETOOTH_DEVICE_SEARCH_PARAMS>() as u32, fReturnConnected: true.into(), ..Default::default() };
    let mut d = BLUETOOTH_DEVICE_INFO { dwSize: size_of::<BLUETOOTH_DEVICE_INFO>() as u32, ..Default::default() };
    let mut out = Vec::new();
    // SAFETY: structs that say their size, and a search that's closed.
    unsafe {
        let Ok(found) = BluetoothFindFirstDevice(&search, &mut d) else { return out };
        loop {
            if d.fConnected.as_bool() {
                let name = Some(clean(&narrow(&d.szName))).filter(|n| !n.is_empty()).unwrap_or_else(|| "Bluetooth device".into());
                out.push(Item { id: format!("bt-{}", out.len()), kind: super::bluetooth_kind(d.ulClassofDevice), name, ..Default::default() });
            }
            if out.len() > 32 || BluetoothFindNextDevice(found, &mut d).is_err() {
                break;
            }
        }
        let _ = BluetoothFindDeviceClose(found);
    }
    out
}

fn mode(display: &[u16], which: ENUM_DISPLAY_SETTINGS_MODE) -> Option<DEVMODEW> {
    let mut m = DEVMODEW { dmSize: size_of::<DEVMODEW>() as u16, ..Default::default() };
    // SAFETY: a NUL-terminated name and a struct that says its size.
    unsafe { EnumDisplaySettingsW(PCWSTR(display.as_ptr()), which, &mut m) }.as_bool().then_some(m)
}

fn displays() -> Vec<Display> {
    fn header<T>(kind: dc::DISPLAYCONFIG_DEVICE_INFO_TYPE, adapter: windows::Win32::Foundation::LUID, id: u32) -> dc::DISPLAYCONFIG_DEVICE_INFO_HEADER {
        dc::DISPLAYCONFIG_DEVICE_INFO_HEADER { r#type: kind, size: size_of::<T>() as u32, adapterId: adapter, id }
    }
    let (mut paths, mut modes) = (0u32, 0u32);
    // SAFETY: out-parameters and buffers of the sizes asked for.
    let path_list = unsafe {
        if dc::GetDisplayConfigBufferSizes(dc::QDC_ONLY_ACTIVE_PATHS, &mut paths, &mut modes).is_err() {
            return Vec::new();
        }
        let mut path_list = vec![dc::DISPLAYCONFIG_PATH_INFO::default(); paths as usize];
        let mut mode_list = vec![dc::DISPLAYCONFIG_MODE_INFO::default(); modes as usize];
        if dc::QueryDisplayConfig(dc::QDC_ONLY_ACTIVE_PATHS, &mut paths, path_list.as_mut_ptr(), &mut modes, mode_list.as_mut_ptr(), None).is_err() {
            return Vec::new();
        }
        path_list.truncate(paths as usize);
        path_list
    };
    path_list
        .iter()
        .filter_map(|p| {
            let mut source = dc::DISPLAYCONFIG_SOURCE_DEVICE_NAME { header: header::<dc::DISPLAYCONFIG_SOURCE_DEVICE_NAME>(dc::DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME, p.sourceInfo.adapterId, p.sourceInfo.id), ..Default::default() };
            let mut target = dc::DISPLAYCONFIG_TARGET_DEVICE_NAME { header: header::<dc::DISPLAYCONFIG_TARGET_DEVICE_NAME>(dc::DISPLAYCONFIG_DEVICE_INFO_GET_TARGET_NAME, p.targetInfo.adapterId, p.targetInfo.id), ..Default::default() };
            // SAFETY: structs whose headers say their kind and size.
            if unsafe { dc::DisplayConfigGetDeviceInfo(&mut source.header) } != 0 || unsafe { dc::DisplayConfigGetDeviceInfo(&mut target.header) } != 0 {
                return None;
            }
            let now = mode(&source.viewGdiDeviceName, ENUM_CURRENT_SETTINGS)?;
            // (0 and 1 are "whatever it does by itself".)
            let hz = |m: &DEVMODEW| Some(f64::from(m.dmDisplayFrequency)).filter(|h| *h > 1.0);
            // SAFETY: a display's mode has a position.
            let at = unsafe { now.Anonymous1.Anonymous2.dmPosition };
            let builtin = [dc::DISPLAYCONFIG_OUTPUT_TECHNOLOGY_INTERNAL, dc::DISPLAYCONFIG_OUTPUT_TECHNOLOGY_DISPLAYPORT_EMBEDDED, dc::DISPLAYCONFIG_OUTPUT_TECHNOLOGY_LVDS].contains(&target.outputTechnology);
            let how = match target.outputTechnology {
                dc::DISPLAYCONFIG_OUTPUT_TECHNOLOGY_HDMI => Some("HDMI"),
                dc::DISPLAYCONFIG_OUTPUT_TECHNOLOGY_DISPLAYPORT_EXTERNAL => Some("DisplayPort"),
                dc::DISPLAYCONFIG_OUTPUT_TECHNOLOGY_DVI => Some("DVI"),
                dc::DISPLAYCONFIG_OUTPUT_TECHNOLOGY_HD15 => Some("VGA"),
                _ => None,
            };
            let name = clean(&narrow(&target.monitorFriendlyDeviceName));
            Some(Display {
                id: format!("display-{}-{}", p.sourceInfo.id, p.targetInfo.id),
                name: if !name.is_empty() { name } else if builtin { "Built-in display".into() } else { "Display".into() },
                builtin,
                main: (at.x, at.y) == (0, 0),
                size: Some((now.dmPelsWidth, now.dmPelsHeight)),
                hz: hz(&now),
                best_hz: (0..4096).map_while(|i| mode(&source.viewGdiDeviceName, ENUM_DISPLAY_SETTINGS_MODE(i))).filter(|m| (m.dmPelsWidth, m.dmPelsHeight) == (now.dmPelsWidth, now.dmPelsHeight)).filter_map(|m| hz(&m)).max_by(f64::total_cmp),
                how: how.map(Into::into),
            })
        })
        .collect()
}

unsafe extern "system" fn device_changed(_: cm::HCMNOTIFICATION, _: *const c_void, action: cm::CM_NOTIFY_ACTION, _: *const cm::CM_NOTIFY_EVENT_DATA, _: u32) -> u32 {
    if [cm::CM_NOTIFY_ACTION_DEVICEINTERFACEARRIVAL, cm::CM_NOTIFY_ACTION_DEVICEINTERFACEREMOVAL].contains(&action) {
        changed(What::Devices);
    }
    0
}

unsafe extern "system" fn network_changed(_: *const c_void, _: *const MIB_IPINTERFACE_ROW, _: MIB_NOTIFICATION_TYPE) {
    changed(What::Small);
}

unsafe extern "system" fn power_changed(_: *const c_void, _: u32, _: *const c_void) -> u32 {
    changed(What::Small);
    0
}

/// Stops when dropped.
pub struct Watch {
    devices: Option<cm::HCMNOTIFICATION>,
    network: Option<HANDLE>,
    power: Vec<*mut c_void>,
    /// Windows keeps a pointer to it for as long as it's told.
    _power: Box<DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS>,
}

pub fn watch() -> Watch {
    let filter = cm::CM_NOTIFY_FILTER { cbSize: size_of::<cm::CM_NOTIFY_FILTER>() as u32, Flags: cm::CM_NOTIFY_FILTER_FLAG_ALL_INTERFACE_CLASSES, FilterType: cm::CM_NOTIFY_FILTER_TYPE_DEVICEINTERFACE, ..Default::default() };
    let power = Box::new(DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS { Callback: Some(power_changed), Context: std::ptr::null_mut() });
    let mut w = Watch { devices: None, network: None, power: Vec::new(), _power: power };
    // SAFETY: callbacks that carry nothing of ours, undone in `drop`.
    unsafe {
        let mut h = cm::HCMNOTIFICATION::default();
        if cm::CM_Register_Notification(&filter, None, Some(device_changed), &mut h) == cm::CR_SUCCESS {
            w.devices = Some(h);
        }
        let mut h = HANDLE::default();
        if NotifyIpInterfaceChange(AF_UNSPEC, Some(network_changed), None, false, &mut h).is_ok() {
            w.network = Some(h);
        }
        const DEVICE_NOTIFY_CALLBACK: REGISTER_NOTIFICATION_FLAGS = REGISTER_NOTIFICATION_FLAGS(2);
        for what in [GUID_BATTERY_PERCENTAGE_REMAINING, GUID_ACDC_POWER_SOURCE] {
            let mut h = std::ptr::null_mut();
            if PowerSettingRegisterNotification(&what, DEVICE_NOTIFY_CALLBACK, HANDLE((&raw const *w._power).cast_mut().cast()), &mut h).is_ok() {
                w.power.push(h);
            }
        }
    }
    w
}

impl Drop for Watch {
    fn drop(&mut self) {
        // SAFETY: what `watch` started, once each; each call waits for its callback to be over.
        unsafe {
            if let Some(h) = self.devices.take() {
                let _ = cm::CM_Unregister_Notification(h);
            }
            if let Some(h) = self.network.take() {
                let _ = CancelMibChangeNotify2(h);
            }
            for h in self.power.drain(..) {
                let _ = PowerSettingUnregisterNotification(HPOWERNOTIFY(h as _));
            }
        }
    }
}
