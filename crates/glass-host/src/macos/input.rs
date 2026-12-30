//! Injects client input as system-level CGEvents. Requires Accessibility permission.

use std::collections::HashSet;

use glass_proto::{
    GESTURE_APPS, GESTURE_MOMENTUM, GESTURE_ROTATE, GESTURE_SCROLL, GESTURE_SHOW_DESKTOP, GESTURE_SMART_ZOOM, GESTURE_ZOOM, InputEvent, PHASE_BEGAN, PHASE_CHANGED,
    PHASE_ENDED,
};
use objc2_core_foundation::{CFRetained, CGPoint, CGRect};
use objc2_core_graphics::{
    CGDirectDisplayID, CGDisplayBounds, CGEvent, CGEventField, CGEventFlags, CGEventSource,
    CGEventMouseSubtype, CGEventSourceStateID, CGEventTapLocation, CGEventType, CGMouseButton,
    CGScrollEventUnit,
};

const KVK_V: u16 = 0x09;
// kVK_* keycodes for modifiers.
const KVK_COMMAND: u16 = 0x37;
const KVK_SHIFT: u16 = 0x38;
const KVK_OPTION: u16 = 0x3A;
const KVK_CONTROL: u16 = 0x3B;
const KVK_RIGHT_COMMAND: u16 = 0x36;
const KVK_RIGHT_SHIFT: u16 = 0x3C;
const KVK_RIGHT_OPTION: u16 = 0x3D;
const KVK_RIGHT_CONTROL: u16 = 0x3E;

/// A trackpad's own event for a gesture. They aren't documented: the fields are what the
/// trackpad's events have, and AppKit reads them back (see the test).
fn gesture_event(kind: u8, phase: u8, value: f32) -> Option<CFRetained<CGEvent>> {
    const TYPE: CGEventField = CGEventField(55);
    const HID_TYPE: CGEventField = CGEventField(110);
    const ZOOM: CGEventField = CGEventField(113);
    const ROTATION: CGEventField = CGEventField(114);
    const PHASE: CGEventField = CGEventField(132);
    let ev = CGEvent::new(None)?;
    let set = |field, v: f64| CGEvent::set_double_value_field(Some(&ev), field, v);
    // NSEventTypeGesture, then which (IOHIDEventType).
    set(TYPE, 29.0);
    match kind {
        GESTURE_ZOOM => {
            set(HID_TYPE, 8.0);
            set(PHASE, phase.into());
            set(ZOOM, value.clamp(-1.0, 4.0).into());
        }
        GESTURE_ROTATE => {
            set(HID_TYPE, 5.0);
            set(PHASE, phase.into());
            set(ROTATION, value.clamp(-180.0, 180.0).into());
        }
        GESTURE_SMART_ZOOM => set(HID_TYPE, 22.0),
        _ => return None,
    }
    Some(ev)
}

/// CGMomentumScrollPhase: 1 begins, 2 goes on, 3 ends.
fn momentum_phase(phase: u8) -> i64 {
    match phase {
        PHASE_BEGAN => 1,
        PHASE_ENDED => 3,
        _ => 2,
    }
}

fn run(what: &str, args: &[&str]) {
    match std::process::Command::new(what).args(args).spawn() {
        // Waited for, so nothing of it stays behind.
        Ok(mut child) => _ = std::thread::spawn(move || child.wait()),
        Err(e) => tracing::warn!("input: {what}: {e}"),
    }
}

#[link(name = "ApplicationServices", kind = "framework")]
unsafe extern "C" {
    fn AXIsProcessTrusted() -> bool;
}

#[link(name = "IOKit", kind = "framework")]
unsafe extern "C" {
    fn IOPMAssertionDeclareUserActivity(name: *const std::ffi::c_void, user_type: u32, id: *mut u32) -> i32;
}

/// kIOPMUserActiveLocal: what a person at the keyboard declares (the remote kind doesn't
/// wake the display).
const USER_ACTIVE_LOCAL: u32 = 0;

/// Tells macOS someone is using the computer. Posted events alone don't count while the
/// display sleeps, and the lock screen won't check a password until someone does: without
/// this, typing the right password from a viewer fails as "incorrect". At most once a second.
pub(crate) fn declare_user_active() {
    use std::sync::atomic::{AtomicU32, AtomicU64, Ordering};
    static ID: AtomicU32 = AtomicU32::new(0);
    static AT: AtomicU64 = AtomicU64::new(0);
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64);
    if now.saturating_sub(AT.swap(now, Ordering::Relaxed)) < 1000 {
        return;
    }
    let name = objc2_core_foundation::CFString::from_str("Glass remote input");
    let mut id = ID.load(Ordering::Relaxed);
    // SAFETY: a valid CFString; the same assertion is updated each time.
    unsafe { IOPMAssertionDeclareUserActivity((&*name as *const objc2_core_foundation::CFString).cast(), USER_ACTIVE_LOCAL, &mut id) };
    ID.store(id, Ordering::Relaxed);
}

/// Without Accessibility permission, posted events are silently dropped.
pub fn has_accessibility() -> bool {
    unsafe { AXIsProcessTrusted() }
}

/// kCGMouseEventClickState
const CLICK_STATE: CGEventField = CGEventField(1);
/// kCGMouseEventDeltaX / DeltaY
const DELTA_X: CGEventField = CGEventField(4);
const DELTA_Y: CGEventField = CGEventField(5);

fn contains(b: CGRect, p: CGPoint) -> bool {
    p.x >= b.origin.x && p.y >= b.origin.y && p.x < b.origin.x + b.size.width && p.y < b.origin.y + b.size.height
}

pub struct Injector {
    source: Option<CFRetained<CGEventSource>>,
    /// The streamed displays, indexed by stream number. Their bounds are looked up as
    /// they're used: a display we just added or mirrored settles a moment later.
    displays: Vec<CGDirectDisplayID>,
    /// A streamed window's global bounds, instead of the displays.
    window: Option<CGRect>,
    pos: CGPoint,
    buttons: [bool; 3],
    /// The keys now down.
    held: HashSet<u16>,
    last_click: Option<(u8, std::time::Instant, CGPoint)>,
    click_count: i64,
    /// Relative motion for the next move event (games read these, not the position).
    delta: (i64, i64),
    /// A pen in proximity (Apple Pencil): mouse events carry its tablet data.
    pen: Option<Pen>,
    /// Scrolling not sent yet, under a point (x, y): trackpads send fractions.
    scroll: (f32, f32),
    /// Whose scrolling it is, from `InputEvent::Gesture`: nobody's in particular (a wheel, a
    /// browser), fingers', or what they set rolling.
    scroller: Scroller,
}

#[derive(Clone, Copy, PartialEq)]
enum Scroller {
    Any,
    Fingers,
    Momentum,
}

/// The pen's latest state, from `InputEvent::Pen`.
#[derive(Clone, Copy)]
struct Pen {
    eraser: bool,
    pressure: f32,
    tilt: (i8, i8),
    twist: f32,
}

/// Ours, so apps see one consistent tablet pointer.
const PEN_DEVICE_ID: i64 = 0x6c61;
/// NX_TABLET_POINTER_PEN.
const POINTER_TYPE_PEN: i64 = 1;
/// NX_TABLET_POINTER_ERASER.
const POINTER_TYPE_ERASER: i64 = 3;
/// NX_TABLET_CAPABILITY_* (IOLLEvent.h): device id, absolute x and y, buttons, tilt x and
/// y, pressure, rotation.
const PEN_CAPABILITIES: i64 = 0x0001 | 0x0002 | 0x0004 | 0x0040 | 0x0080 | 0x0100 | 0x0400 | 0x2000;

// CGEventSource and CGEventPost are safe to use from any thread; access is serialized by a Mutex.
unsafe impl Send for Injector {}

impl Injector {
    pub fn new(display: CGDirectDisplayID) -> Self {
        Self {
            source: CGEventSource::new(CGEventSourceStateID::HIDSystemState),
            displays: vec![display],
            window: None,
            pos: CGDisplayBounds(display).origin,
            buttons: [false; 3],
            held: HashSet::new(),
            last_click: None,
            click_count: 1,
            delta: (0, 0),
            pen: None,
            scroll: (0.0, 0.0),
            scroller: Scroller::Any,
        }
    }

    /// Retargets absolute mouse coordinates after the streamed displays change.
    pub fn set_displays(&mut self, displays: &[CGDirectDisplayID]) {
        self.release_all();
        self.displays = displays.to_vec();
        self.window = None;
    }

    /// Global bounds of a stream (or the first one).
    fn bounds(&self, stream: usize) -> Option<CGRect> {
        if let Some(w) = self.window {
            return Some(w);
        }
        self.displays.get(stream).or(self.displays.first()).map(|&d| CGDisplayBounds(d))
    }

    pub fn handle(&mut self, ev: InputEvent) {
        match ev {
            InputEvent::MouseMove { x, y, stream } => {
                let Some(b) = self.bounds(stream as usize) else {
                    return;
                };
                self.move_to(to_global(b, x, y));
            }
            InputEvent::MouseDown { button } | InputEvent::MouseUp { button } => {
                let down = matches!(ev, InputEvent::MouseDown { .. });
                let Some((ty, cg_button)) = mouse_button(button, down) else {
                    return;
                };
                self.buttons[button as usize] = down;
                if down {
                    self.click_count = self.next_click_count(button);
                }
                self.mouse(ty, cg_button);
            }
            InputEvent::Pen { near, eraser, pressure, tilt_x, tilt_y, twist } => {
                // Turned around: apps learn which end it is as it comes near.
                if near && self.pen.is_some_and(|p| p.eraser != eraser) {
                    self.proximity(false);
                    self.pen = None;
                }
                let was_near = self.pen.is_some();
                if near {
                    self.pen = Some(Pen { eraser, pressure, tilt: (tilt_x, tilt_y), twist });
                    if !was_near {
                        self.proximity(true);
                    }
                } else if was_near {
                    self.proximity(false);
                    self.pen = None;
                }
            }
            InputEvent::MouseMoveBy { dx, dy } => {
                // Stay on the display the pointer is on (or the first streamed one).
                let b = match self.window {
                    Some(w) => Some(w),
                    None => self
                        .displays
                        .iter()
                        .map(|&d| CGDisplayBounds(d))
                        .find(|b| contains(*b, self.pos))
                        .or_else(|| self.bounds(0)),
                };
                let Some(b) = b else { return };
                let to = CGPoint {
                    x: (self.pos.x + dx as f64).clamp(b.origin.x, b.origin.x + b.size.width - 1.0),
                    y: (self.pos.y + dy as f64).clamp(b.origin.y, b.origin.y + b.size.height - 1.0),
                };
                self.delta = (dx.round() as i64, dy.round() as i64);
                self.move_to(to);
                self.delta = (0, 0);
            }
            InputEvent::Scroll { dx, dy } => {
                // DOM: +dy scrolls down; CG: +wheel scrolls up. Pixel units are points.
                let Some((x, y)) = whole_points(&mut self.scroll, -dx, -dy) else { return };
                self.wheel(x, y, PHASE_CHANGED);
            }
            InputEvent::Gesture { kind, phase, value } => self.gesture(kind, phase, value),
            // Routed to crate::gamepad by the server, never here; text goes to type_text.
            InputEvent::Gamepad { .. } | InputEvent::Text { .. } => {}
            InputEvent::KeyDown { keycode } | InputEvent::KeyUp { keycode } => {
                let down = matches!(ev, InputEvent::KeyDown { .. });
                if down {
                    self.held.insert(keycode);
                } else {
                    self.held.remove(&keycode);
                }
                let ev = CGEvent::new_keyboard_event(self.source.as_deref(), keycode, down);
                self.post_with(ev, key_flags(keycode));
            }
        }
    }

    fn wheel(&self, x: i32, y: i32, phase: u8) {
        let ev = CGEvent::new_scroll_wheel_event2(self.source.as_deref(), CGScrollEventUnit::Pixel, 2, y, x, 0);
        // Continuous, as a trackpad's: apps scroll by exactly these points rather
        // than treating each event as a wheel notch.
        // Adapted from voxl (MIT, github.com/tembo/voxl): src/mac/input.rs.
        CGEvent::set_integer_value_field(ev.as_deref(), CGEventField::ScrollWheelEventIsContinuous, 1);
        match self.scroller {
            Scroller::Any => {}
            Scroller::Fingers => CGEvent::set_integer_value_field(ev.as_deref(), CGEventField::ScrollWheelEventScrollPhase, phase.into()),
            Scroller::Momentum => CGEvent::set_integer_value_field(ev.as_deref(), CGEventField::ScrollWheelEventMomentumPhase, momentum_phase(phase)),
        }
        self.post(ev);
    }

    fn gesture(&mut self, kind: u8, phase: u8, value: f32) {
        match kind {
            GESTURE_ZOOM | GESTURE_ROTATE | GESTURE_SMART_ZOOM => {
                if let Some(ev) = gesture_event(kind, phase, value) {
                    CGEvent::set_location(Some(&ev), self.pos);
                    self.post(Some(ev));
                }
            }
            GESTURE_SCROLL | GESTURE_MOMENTUM => {
                let who = if kind == GESTURE_SCROLL { Scroller::Fingers } else { Scroller::Momentum };
                if phase == PHASE_BEGAN {
                    self.end_scroll();
                    self.scroll = (0.0, 0.0);
                    self.scroller = who;
                    self.wheel(0, 0, PHASE_BEGAN);
                } else if self.scroller == who {
                    self.end_scroll();
                }
            }
            // As its own app does it, whatever keys or gestures are set for it.
            GESTURE_SHOW_DESKTOP => run("/System/Applications/Mission Control.app/Contents/MacOS/Mission Control", &["1"]),
            GESTURE_APPS => {
                let apps = "/System/Applications/Apps.app";
                run("/usr/bin/open", &[if std::path::Path::new(apps).exists() { apps } else { "/System/Applications/Launchpad.app" }]);
            }
            _ => {}
        }
    }

    /// Scrolling that began ends, so no app waits for the rest of it.
    fn end_scroll(&mut self) {
        if self.scroller != Scroller::Any {
            self.wheel(0, 0, PHASE_ENDED);
            self.scroller = Scroller::Any;
        }
    }

    fn move_to(&mut self, pos: CGPoint) {
        self.pos = pos;
        let (ty, button) = match self.buttons {
            [true, _, _] => (CGEventType::LeftMouseDragged, CGMouseButton::Left),
            [_, _, true] => (CGEventType::RightMouseDragged, CGMouseButton::Right),
            [_, true, _] => (CGEventType::OtherMouseDragged, CGMouseButton::Center),
            _ => (CGEventType::MouseMoved, CGMouseButton::Left),
        };
        self.mouse(ty, button);
    }

    /// Types `text` whatever the keyboard layout: key events carrying the characters
    /// themselves, a few at a time (apps drop longer strings per event).
    pub fn type_text(&mut self, text: &str) {
        let units: Vec<u16> = text.encode_utf16().collect();
        for chunk in units.chunks(16) {
            for down in [true, false] {
                let ev = CGEvent::new_keyboard_event(self.source.as_deref(), 0, down);
                // SAFETY: `chunk` outlives the call, and its length is passed with it.
                unsafe { CGEvent::keyboard_set_unicode_string(ev.as_deref(), chunk.len() as _, chunk.as_ptr()) };
                self.post(ev);
            }
            std::thread::sleep(std::time::Duration::from_millis(4));
        }
    }

    /// Pastes the clipboard: Cmd+V.
    pub fn paste(&mut self) {
        for ev in paste_keys(&self.held) {
            self.handle(ev);
        }
    }

    /// Releases anything still held, e.g. when a client disconnects mid-drag.
    pub fn release_all(&mut self) {
        self.end_scroll();
        for button in 0..3u8 {
            if self.buttons[button as usize] {
                self.handle(InputEvent::MouseUp { button });
            }
        }
        if self.pen.is_some() {
            self.proximity(false);
            self.pen = None;
        }
        // Modifiers last, as fingers would: a key let go without them is just let go.
        for keycode in release_order(self.held.iter().copied()) {
            self.handle(InputEvent::KeyUp { keycode });
        }
    }

    fn next_click_count(&mut self, button: u8) -> i64 {
        let now = std::time::Instant::now();
        let count = match self.last_click {
            Some((b, t, p))
                if b == button
                    && now.duration_since(t).as_millis() < 400
                    && (p.x - self.pos.x).abs() < 5.0
                    && (p.y - self.pos.y).abs() < 5.0 =>
            {
                self.click_count + 1
            }
            _ => 1,
        };
        self.last_click = Some((button, now, self.pos));
        count
    }

    fn mouse(&self, ty: CGEventType, button: CGMouseButton) {
        let ev = CGEvent::new_mouse_event(self.source.as_deref(), ty, self.pos, button);
        CGEvent::set_integer_value_field(ev.as_deref(), CLICK_STATE, self.click_count);
        if self.delta != (0, 0) {
            CGEvent::set_integer_value_field(ev.as_deref(), DELTA_X, self.delta.0);
            CGEvent::set_integer_value_field(ev.as_deref(), DELTA_Y, self.delta.1);
        }
        if let Some(pen) = self.pen {
            // A tablet point: NSEvent.pressure, .tilt and .rotation in drawing apps.
            let pressure = if self.buttons[0] { pen.pressure.max(0.01) as f64 } else { 0.0 };
            let ev = ev.as_deref();
            CGEvent::set_integer_value_field(ev, CGEventField::MouseEventSubtype, CGEventMouseSubtype::TabletPoint.0 as i64);
            CGEvent::set_double_value_field(ev, CGEventField::MouseEventPressure, pressure);
            CGEvent::set_double_value_field(ev, CGEventField::TabletEventPointPressure, pressure);
            CGEvent::set_double_value_field(ev, CGEventField::TabletEventTiltX, pen.tilt.0 as f64 / 90.0);
            CGEvent::set_double_value_field(ev, CGEventField::TabletEventTiltY, pen.tilt.1 as f64 / 90.0);
            CGEvent::set_double_value_field(ev, CGEventField::TabletEventRotation, pen.twist as f64);
            CGEvent::set_integer_value_field(ev, CGEventField::TabletEventPointButtons, self.buttons[0] as i64);
            CGEvent::set_integer_value_field(ev, CGEventField::TabletEventDeviceID, PEN_DEVICE_ID);
        }
        self.post(ev);
    }

    /// The pen came near the screen (or left): apps learn a tablet pen is in use.
    fn proximity(&self, enter: bool) {
        let ev = CGEvent::new(self.source.as_deref());
        let e = ev.as_deref();
        CGEvent::set_type(e, CGEventType::TabletProximity);
        CGEvent::set_location(e, self.pos);
        CGEvent::set_integer_value_field(e, CGEventField::MouseEventSubtype, CGEventMouseSubtype::TabletProximity.0 as i64);
        CGEvent::set_integer_value_field(e, CGEventField::TabletProximityEventDeviceID, PEN_DEVICE_ID);
        CGEvent::set_integer_value_field(e, CGEventField::TabletProximityEventSystemTabletID, PEN_DEVICE_ID);
        CGEvent::set_integer_value_field(e, CGEventField::TabletProximityEventPointerID, 1);
        CGEvent::set_integer_value_field(e, CGEventField::TabletProximityEventPointerType, if self.pen.is_some_and(|p| p.eraser) { POINTER_TYPE_ERASER } else { POINTER_TYPE_PEN });
        CGEvent::set_integer_value_field(e, CGEventField::TabletProximityEventCapabilityMask, PEN_CAPABILITIES);
        CGEvent::set_integer_value_field(e, CGEventField::TabletProximityEventEnterProximity, enter as i64);
        self.post(ev);
    }

    fn post(&self, ev: Option<CFRetained<CGEvent>>) {
        self.post_with(ev, CGEventFlags(0));
    }

    /// With flags of the event's own, besides those of the modifiers held.
    fn post_with(&self, ev: Option<CFRetained<CGEvent>>, own: CGEventFlags) {
        if let Some(ev) = ev {
            declare_user_active();
            CGEvent::set_flags(Some(&ev), CGEventFlags(held_flags(self.held.iter().copied()).0 | own.0));
            // Lets privacy mode's event tap tell these from the local keyboard and mouse.
            CGEvent::set_integer_value_field(
                Some(&ev),
                CGEventField(super::privacy::USER_DATA_FIELD),
                super::privacy::INJECTED_MARK,
            );
            CGEvent::post(CGEventTapLocation::HIDEventTap, Some(&ev));
            super::front::injected();
        }
    }
}

/// A point given as 0..1 of a stream, in global desktop points within `b` (a display,
/// or a streamed window).
fn to_global(b: CGRect, x: f32, y: f32) -> CGPoint {
    CGPoint {
        x: b.origin.x + x.clamp(0.0, 1.0) as f64 * b.size.width,
        y: b.origin.y + y.clamp(0.0, 1.0) as f64 * b.size.height,
    }
}

/// Adds a scroll to what's waiting in `acc` and takes the whole points out of it, keeping
/// the fraction for next time; `None` while there's less than a point either way.
fn whole_points(acc: &mut (f32, f32), dx: f32, dy: f32) -> Option<(i32, i32)> {
    if !dx.is_finite() || !dy.is_finite() {
        return None;
    }
    acc.0 += dx;
    acc.1 += dy;
    let (x, y) = (acc.0.trunc(), acc.1.trunc());
    acc.0 -= x;
    acc.1 -= y;
    (x != 0.0 || y != 0.0).then_some((x as i32, y as i32))
}

/// DOM button numbering: 0 left, 1 middle, 2 right.
fn mouse_button(button: u8, down: bool) -> Option<(CGEventType, CGMouseButton)> {
    Some(match (button, down) {
        (0, true) => (CGEventType::LeftMouseDown, CGMouseButton::Left),
        (0, false) => (CGEventType::LeftMouseUp, CGMouseButton::Left),
        (2, true) => (CGEventType::RightMouseDown, CGMouseButton::Right),
        (2, false) => (CGEventType::RightMouseUp, CGMouseButton::Right),
        (1, true) => (CGEventType::OtherMouseDown, CGMouseButton::Center),
        (1, false) => (CGEventType::OtherMouseUp, CGMouseButton::Center),
        _ => return None,
    })
}

/// Cmd+V, with the Cmd the client is holding (⌘V on its keyboard) or, for a Paste button on a
/// phone, one of its own.
fn paste_keys(held: &HashSet<u16>) -> Vec<InputEvent> {
    let (down, up) = (InputEvent::KeyDown { keycode: KVK_V }, InputEvent::KeyUp { keycode: KVK_V });
    if held.contains(&KVK_COMMAND) || held.contains(&KVK_RIGHT_COMMAND) {
        return vec![down, up];
    }
    vec![InputEvent::KeyDown { keycode: KVK_COMMAND }, down, up, InputEvent::KeyUp { keycode: KVK_COMMAND }]
}

/// The modifier flags of the keys down: one held with its other-side twin let go still counts.
fn held_flags(keys: impl Iterator<Item = u16>) -> CGEventFlags {
    CGEventFlags(keys.filter_map(modifier_flag).fold(0, |flags, flag| flags | flag.0))
}

/// What a real keyboard says of some keys, whatever is held with them. macOS's own shortcuts
/// (Mission Control, Spaces, Show Desktop) are for keys that say it: without, ⌃↑ does nothing.
fn key_flags(keycode: u16) -> CGEventFlags {
    let (function, pad) = (CGEventFlags::MaskSecondaryFn.0, CGEventFlags::MaskNumericPad.0);
    CGEventFlags(match keycode {
        // The arrows.
        0x7B..=0x7E => function | pad,
        // F1 to F19; Clear, Help, Home, Page Up, Forward Delete, End, Page Down.
        0x7A | 0x78 | 0x63 | 0x76 | 0x60 | 0x61 | 0x62 | 0x64 | 0x65 | 0x6D | 0x67 | 0x6F | 0x69 | 0x6B | 0x71 | 0x6A | 0x40 | 0x47 | 0x4F | 0x50 | 0x72..=0x75 | 0x77 | 0x79 => function,
        // The keypad.
        0x41 | 0x43 | 0x45 | 0x4B | 0x4C | 0x4E | 0x51..=0x59 | 0x5B | 0x5C => pad,
        _ => 0,
    })
}

/// `keys` in the order to let go of them: modifiers last.
fn release_order(keys: impl Iterator<Item = u16>) -> Vec<u16> {
    let mut keys: Vec<u16> = keys.collect();
    keys.sort_by_key(|&k| (modifier_flag(k).is_some(), k));
    keys
}

fn modifier_flag(keycode: u16) -> Option<CGEventFlags> {
    Some(match keycode {
        KVK_COMMAND | KVK_RIGHT_COMMAND => CGEventFlags::MaskCommand,
        KVK_SHIFT | KVK_RIGHT_SHIFT => CGEventFlags::MaskShift,
        KVK_OPTION | KVK_RIGHT_OPTION => CGEventFlags::MaskAlternate,
        KVK_CONTROL | KVK_RIGHT_CONTROL => CGEventFlags::MaskControl,
        _ => return None,
    })
}

impl crate::media::InputSink for Injector {
    fn handle(&mut self, ev: glass_proto::InputEvent) {
        Injector::handle(self, ev)
    }
    fn paste(&mut self) {
        Injector::paste(self)
    }
    fn release_all(&mut self) {
        Injector::release_all(self)
    }
    fn set_window_rect(&mut self, rect: Option<[f64; 4]>) {
        // `None`: set_displays already put the display bounds back.
        // No release here: the window may be moving because it's being dragged.
        if let Some([x, y, w, h]) = rect {
            self.window = Some(CGRect {
                origin: CGPoint { x, y },
                size: objc2_core_foundation::CGSize {
                    width: w,
                    height: h,
                },
            });
        }
    }
    fn set_displays(&mut self, displays: &[u32]) {
        Injector::set_displays(self, displays)
    }
    fn on_stream(&self, [x, y, w, h]: [f64; 4]) -> Option<[f64; 4]> {
        let b = self.bounds(0)?;
        let (x, y) = ((x - b.origin.x) / b.size.width, (y - b.origin.y) / b.size.height);
        ((0.0..=1.0).contains(&x) && (0.0..=1.0).contains(&y)).then_some([x, y, w / b.size.width, h / b.size.height])
    }
    fn move_on_display(&mut self, display: u32, x: f32, y: f32) {
        self.move_to(to_global(CGDisplayBounds(display), x, y));
    }
    fn type_text(&mut self, text: &str) -> bool {
        Injector::type_text(self, text);
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_paste_brings_its_own_command_key() {
        let keys = |held: &[u16]| paste_keys(&held.iter().copied().collect());
        let v = [InputEvent::KeyDown { keycode: KVK_V }, InputEvent::KeyUp { keycode: KVK_V }];
        // ⌘V on the viewer's own keyboard: its ⌘ is down here already.
        assert_eq!(keys(&[KVK_COMMAND]), v);
        assert_eq!(keys(&[KVK_RIGHT_COMMAND]), v);
        // A Paste button on a phone holds nothing: V alone would type a "v".
        let (down, up) = (InputEvent::KeyDown { keycode: KVK_COMMAND }, InputEvent::KeyUp { keycode: KVK_COMMAND });
        assert_eq!(keys(&[]), [&[down][..], &v, &[up]].concat());
    }

    /// Posts nothing: only asks AppKit what an app would see.
    #[test]
    fn appkit_takes_them_for_a_trackpads() {
        use objc2::{class, msg_send, rc::Retained, runtime::AnyObject};
        let seen = |ev: &CGEvent| -> (usize, usize, Retained<AnyObject>) {
            // SAFETY: a valid CGEvent, which AppKit keeps for itself; plain getters.
            unsafe {
                let e: Option<Retained<AnyObject>> = msg_send![class!(NSEvent), eventWithCGEvent: ev];
                let e = e.expect("an NSEvent");
                (msg_send![&*e, type], msg_send![&*e, phase], e)
            }
        };
        // NSEventTypeMagnify, NSEventPhaseChanged.
        let (ty, phase, e) = seen(&gesture_event(GESTURE_ZOOM, PHASE_CHANGED, 0.25).unwrap());
        let zoom: f64 = unsafe { msg_send![&*e, magnification] };
        assert_eq!((ty, phase, zoom), (30, 4, 0.25));
        let (ty, phase, e) = seen(&gesture_event(GESTURE_ROTATE, PHASE_ENDED, -3.0).unwrap());
        let turn: f32 = unsafe { msg_send![&*e, rotation] };
        assert_eq!((ty, phase, turn), (18, 8, -3.0));
        assert_eq!(seen(&gesture_event(GESTURE_SMART_ZOOM, 0, 0.0).unwrap()).0, 32);
        assert!(gesture_event(200, 0, 0.0).is_none());
    }

    #[test]
    fn window_coordinates_land_inside_the_window() {
        let window = CGRect {
            origin: CGPoint { x: 100.0, y: 50.0 },
            size: objc2_core_foundation::CGSize {
                width: 800.0,
                height: 600.0,
            },
        };
        let p = to_global(window, 0.5, 0.25);
        assert_eq!((p.x, p.y), (500.0, 200.0));
        let edge = to_global(window, 1.5, -1.0);
        assert_eq!((edge.x, edge.y), (900.0, 50.0), "clamped to the window");
    }

    #[test]
    fn a_modifier_stays_held_until_both_sides_are_up() {
        let flags = |keys: &[u16]| held_flags(keys.iter().copied()).0;
        let command = CGEventFlags::MaskCommand.0;
        assert_eq!(flags(&[KVK_COMMAND, KVK_RIGHT_COMMAND]), command);
        assert_eq!(flags(&[KVK_RIGHT_COMMAND]), command, "the left one let go");
        assert_eq!(flags(&[KVK_COMMAND, KVK_SHIFT, KVK_V]), command | CGEventFlags::MaskShift.0);
        assert_eq!(flags(&[KVK_V]), 0);
    }

    #[test]
    fn keys_say_what_a_real_keyboards_do() {
        // As macOS itself makes them.
        let source = CGEventSource::new(CGEventSourceStateID::Private);
        let mask = CGEventFlags::MaskSecondaryFn.0 | CGEventFlags::MaskNumericPad.0;
        let made = |key| CGEvent::flags(CGEvent::new_keyboard_event(source.as_deref(), key, true).as_deref()).0 & mask;
        let keys = (0..0x80u16).filter(|k| modifier_flag(*k).is_none() && *k != 0x3F);
        let odd: Vec<String> = keys.filter(|&k| key_flags(k).0 != made(k)).map(|k| format!("{k:#x}: {:#x}", made(k))).collect();
        assert!(odd.is_empty(), "{odd:?}");
    }

    #[test]
    fn everything_held_is_let_go_modifiers_last() {
        assert_eq!(
            release_order([KVK_RIGHT_COMMAND, KVK_V, KVK_SHIFT, 0x00].into_iter()),
            [0x00, KVK_V, KVK_RIGHT_COMMAND, KVK_SHIFT]
        );
    }

    #[test]
    fn scroll_fractions_add_up_instead_of_vanishing() {
        let mut acc = (0.0, 0.0);
        // A slow trackpad: a third of a point a frame used to round to nothing, every time.
        assert_eq!(whole_points(&mut acc, 0.0, 0.4), None);
        assert_eq!(whole_points(&mut acc, 0.0, 0.4), None);
        assert_eq!(whole_points(&mut acc, 0.0, 0.4), Some((0, 1)));
        assert_eq!(whole_points(&mut acc, -2.5, 0.0), Some((-2, 0)));
        assert_eq!(whole_points(&mut acc, -0.5, 0.0), Some((-1, 0)));
        assert_eq!(whole_points(&mut acc, f32::NAN, 1.0), None);
        assert!(acc.0.abs() < 1e-6 && (acc.1 - 0.2).abs() < 1e-5);
    }
}

