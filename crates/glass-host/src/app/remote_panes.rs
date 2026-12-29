//! A computer's displays, each in a window of its own: the app's window shows one of them, and each other one has
//! a window with nothing but its picture. On as many screens as there are displays, each goes to the one in its place.

use std::rc::Rc;

use glass_proto::MAX_STREAMS;
use gpui_kit::prelude::*;
use gpui_kit::*;
use serde_json::json;

use super::remote::{RemoteView, position_names};
use crate::viewer::Status;

/// Which of a computer's windows.
#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Place {
    /// The app's.
    App,
    /// The one with this display.
    Own(u32),
}

/// The separate windows of a computer.
#[derive(Default)]
pub struct Panes {
    /// The display in the app's window.
    home: u32,
    all: Vec<Pane>,
    /// Closed by hand.
    shut: Vec<u32>,
    /// The displays there were when they were given out.
    given: Vec<u32>,
    /// All of them have come since.
    whole: bool,
}

struct Pane {
    display: u32,
    /// `None`: it's about to open.
    window: Option<AnyWindowHandle>,
    area: Area,
    keys: Keys,
}

/// Where the picture is drawn in one of the windows.
#[derive(Clone, Copy, Default)]
pub struct Area {
    pub bounds: Bounds<Pixels>,
    pub scale: f32,
    /// The top left of that window's inside, on the desktop here.
    pub corner: Point<Pixels>,
}

/// Whether a window is in front, and its picture has the keyboard.
#[derive(Clone, Copy, Default, PartialEq)]
pub struct Keys {
    pub front: bool,
    pub focused: bool,
}

impl Pane {
    fn close(self, cx: &mut App) {
        if let Some(window) = self.window {
            cx.defer(move |cx| {
                let _ = window.update(cx, |_, window, _| window.remove_window());
            });
        }
    }
}

impl Panes {
    pub fn any(&self) -> bool {
        !self.all.is_empty()
    }

    fn pane(&mut self, place: Place) -> Option<&mut Pane> {
        self.all.iter_mut().find(|p| Place::Own(p.display) == place)
    }

    /// The window a display is in. `None`: it was closed.
    pub fn place_of(&self, display: u32) -> Option<Place> {
        if self.all.is_empty() || display == self.home { Some(Place::App) } else { self.all.iter().find(|p| p.display == display).map(|p| Place::Own(p.display)) }
    }

    pub fn areas(&self) -> impl Iterator<Item = (Place, Area)> + '_ {
        self.all.iter().map(|p| (Place::Own(p.display), p.area))
    }

    pub fn keys(&self) -> impl Iterator<Item = Keys> + '_ {
        self.all.iter().map(|p| p.keys)
    }

    /// A new connection: they're given out anew.
    pub fn connected(&mut self) {
        self.given.clear();
        self.whole = false;
    }

    pub fn close(self, cx: &mut App) {
        for p in self.all {
            p.close(cx);
        }
    }
}

/// Which display goes where: the one in the app's window, and each other with the screen it goes to. `displays` and
/// `screens` from left to right; `mine`: the screen the app is on; `shown`: the display that's there now, and whether
/// it has to stay.
fn deal(displays: &[u32], (shown, stays): (Option<u32>, bool), screens: usize, mine: usize) -> (u32, Vec<(u32, usize)>) {
    let shown = shown.filter(|s| displays.contains(s));
    if screens == displays.len() && !(stays && shown.is_some()) {
        // The same picture as over there.
        let home = displays.get(mine).or(displays.first()).copied().unwrap_or(0);
        return (home, displays.iter().copied().zip(0..).filter(|(d, _)| *d != home).collect());
    }
    let home = shown.or(displays.first().copied()).unwrap_or(0);
    let free = (0..screens).filter(|s| *s != mine).chain(std::iter::repeat(mine));
    (home, displays.iter().copied().filter(|d| *d != home).zip(free).collect())
}

/// Where a screen is among the others here. (GPUI's Macs all begin at 0.)
fn corner(screen: &dyn PlatformDisplay) -> Point<Pixels> {
    #[cfg(target_os = "macos")]
    {
        let at = objc2_core_graphics::CGDisplayBounds(u64::from(screen.id()) as u32).origin;
        point(px(at.x as f32), px(at.y as f32))
    }
    #[cfg(not(target_os = "macos"))]
    screen.bounds().origin
}

/// The top left of a window's inside, on the desktop here.
pub fn inside(window: &Window, cx: &App) -> Point<Pixels> {
    let at = window.bounds();
    let screen = if cfg!(target_os = "macos") { window.display(cx).map(|d| corner(&*d)) } else { None };
    screen.unwrap_or_default() + at.origin + point(px(0.), at.size.height - window.viewport_size().height)
}

/// The largest of this shape that fits.
fn fitted(shape: Size<Pixels>, room: Size<Pixels>) -> Size<Pixels> {
    let by = (room.width / shape.width.max(px(1.))).min(room.height / shape.height.max(px(1.)));
    shape.map(|v| v * by)
}

impl RemoteView {
    /// Separate windows, or all of it in the app's again.
    pub(super) fn set_split(&mut self, on: bool, window: &mut Window, cx: &mut Context<Self>) {
        if self.split.is_some() == on {
            return;
        }
        crate::viewer::prefs::update(self.dns(), |p| p.split = Some(on));
        if on {
            self.split = Some(Panes::default());
            return self.sync_split(window, cx);
        }
        let home = self.split.as_ref().filter(|s| s.any()).map(|s| s.home);
        self.end_split(cx);
        if let Some(id) = home {
            self.session.control(json!({ "t": "selectDisplay", "id": id }));
        }
    }

    /// Shows something else than each display in its window: that's over, then.
    pub(super) fn show_only(&mut self, msg: serde_json::Value, cx: &mut Context<Self>) {
        if self.split.is_some() {
            crate::viewer::prefs::update(self.dns(), |p| p.split = Some(false));
            self.end_split(cx);
        }
        self.session.control(msg);
    }

    /// Over: its other windows go, too. (What they last drew holds on to this.)
    pub fn leave(&mut self, cx: &mut Context<Self>) {
        if let Some(s) = self.split.take() {
            s.close(cx);
        }
    }

    fn end_split(&mut self, cx: &mut Context<Self>) {
        self.leave(cx);
        self.sent_viewport.clear();
        if !self.visible {
            self.session.control(json!({ "t": "video", "on": false }));
        }
        self.sync_keys(cx);
        cx.notify();
    }

    /// Gives out the displays when there are others than before.
    pub(super) fn sync_split(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.split.is_none() || self.session.viewer.status() != Status::Live {
            return;
        }
        let mut displays: Vec<(f64, f64, u32, Size<Pixels>)> = self
            .session
            .viewer
            .displays()
            .iter()
            .map(|d| {
                let n = |k: &str| d[k].as_f64().unwrap_or(0.);
                (n("x"), n("y"), d["id"].as_u64().unwrap_or(0) as u32, size(px(n("width") as f32), px(n("height") as f32)))
            })
            .collect();
        displays.sort_by(|a, b| (a.0, a.1).partial_cmp(&(b.0, b.1)).unwrap_or(std::cmp::Ordering::Equal));
        displays.truncate(MAX_STREAMS);
        let ids: Vec<u32> = displays.iter().map(|d| d.2).collect();
        let streams = self.session.viewer.streams();
        let full = self.full_screen();
        let Some(s) = &mut self.split else { return };
        if s.given == ids {
            // Every one of them came, and then fewer: someone chose something else to show.
            let all = streams.len() >= ids.len();
            s.whole |= all;
            if s.whole && !all && s.any() {
                self.end_split(cx);
            }
            return;
        }
        s.given = ids.clone();
        s.whole = false;

        let mut screens = cx.displays();
        screens.sort_by(|a, b| {
            let (a, b) = (corner(&**a), corner(&**b));
            (a.x, a.y).partial_cmp(&(b.x, b.y)).unwrap_or(std::cmp::Ordering::Equal)
        });
        let here = window.display(cx).map(|d| d.id());
        let mine = screens.iter().position(|d| Some(d.id()) == here).unwrap_or(0);
        // The windows there are stay as they are.
        let fresh = s.all.is_empty() && s.shut.is_empty();
        let shown = if fresh { streams.first().filter(|_| streams.len() == 1).map(|s| s.display) } else { Some(s.home) };
        let (home, others) = deal(&ids, (shown, !fresh), screens.len(), mine);
        s.home = home;
        let (kept, gone): (Vec<_>, Vec<_>) = std::mem::take(&mut s.all).into_iter().partition(|p| ids.contains(&p.display) && p.display != home && ids.len() > 1);
        s.all = kept;
        for p in gone {
            p.close(cx);
        }
        for (display, screen) in others {
            if s.shut.contains(&display) || s.all.iter().any(|p| p.display == display) {
                continue;
            }
            let n = s.all.len();
            s.all.push(Pane { display, window: None, area: Area::default(), keys: Keys::default() });
            let shape = displays.iter().find(|d| d.2 == display).map_or(size(px(16.), px(9.)), |d| d.3);
            let screen = screens.get(screen).or(screens.get(mine)).cloned();
            let other = screen.as_ref().is_some_and(|d| Some(d.id()) != here);
            let this = cx.entity().downgrade();
            cx.defer(move |cx| open(this, display, shape, screen, other, full && other, n, cx));
        }
        if s.any() && streams.len() < ids.len() {
            self.session.control(json!({ "t": "showAll" }));
        }
        self.sent_viewport.clear();
        cx.notify();
    }

    /// Its window was closed by hand; without any, it's all in the app's again.
    fn pane_closed(&mut self, display: u32, cx: &mut Context<Self>) {
        let Some(s) = &mut self.split else { return };
        let Some(i) = s.all.iter().position(|p| p.display == display) else { return };
        s.all.remove(i);
        s.shut.push(display);
        if !s.any() {
            let home = s.home;
            return self.show_only(json!({ "t": "selectDisplay", "id": home }), cx);
        }
        self.size_streams();
        self.sync_keys(cx);
        cx.notify();
    }

    /// Where a window has its picture now.
    pub(super) fn set_area(&mut self, place: Place, area: Area) {
        match place {
            Place::App => (self.bounds, self.scale, self.corner) = (area.bounds, area.scale, area.corner),
            own => {
                if let Some(p) = self.split.as_mut().and_then(|s| s.pane(own)) {
                    p.area = area;
                }
            }
        }
    }

    pub(super) fn area(&self, place: Place) -> Area {
        let own = self.split.iter().flat_map(|s| s.areas()).find(|(p, _)| *p == place);
        own.map_or(Area { bounds: self.bounds, scale: self.scale, corner: self.corner }, |(_, a)| a)
    }

    /// Whether the keyboard goes over from this window, as things are with it now.
    pub(super) fn keys_from(&mut self, place: Place, focus: &FocusHandle, window: &Window, cx: &mut Context<Self>) {
        let front = window.is_window_active();
        let keys = Keys { front, focused: front && focus.is_focused(window) };
        match place {
            Place::App => self.keys_here = keys,
            own => {
                if let Some(p) = self.split.as_mut().and_then(|s| s.pane(own)) {
                    p.keys = keys;
                }
            }
        }
        self.sync_keys(cx);
    }

    /// Whether one of its windows is in front.
    pub(super) fn in_front(&self, window: &Window) -> bool {
        window.is_window_active() || self.split.iter().flat_map(|s| s.keys()).any(|k| k.front)
    }

    /// A button is held and the pointer has left the picture it went down in: on to the display it's over now, or
    /// along the edge.
    pub(super) fn drag_out(&mut self, from: Place, p: Point<Pixels>) {
        let Some(s) = self.split.as_ref().filter(|s| s.any() && self.held == Some(from)) else { return };
        let at = self.area(from).corner + p;
        let over = std::iter::once((Place::App, self.area(Place::App))).filter(|_| self.visible).chain(s.areas()).find(|(to, a)| *to != from && a.bounds.contains(&(at - a.corner)));
        let (place, p) = over.map_or((from, p), |(to, a)| (to, at - a.corner));
        if let Some((stream, x, y)) = self.locate(place, p) {
            self.session.input(glass_proto::InputEvent::MouseMove { x, y, stream });
        }
    }

    fn pane_title(&self, display: u32) -> String {
        let name = position_names(&self.session.viewer.displays()).remove(&display);
        format!("{} · {}", name.unwrap_or_else(|| "Display".into()), self.name())
    }

    /// Full screen goes along to the windows on other screens.
    pub(super) fn fill_panes(&self, on: bool, window: &Window, cx: &mut Context<Self>) {
        let here = window.display(cx).map(|d| d.id());
        for pane in self.split.iter().flat_map(|s| &s.all).filter_map(|p| p.window) {
            cx.defer(move |cx| {
                let _ = pane.update(cx, |_, window, cx| {
                    if window.is_fullscreen() != on && window.display(cx).map(|d| d.id()) != here {
                        window.toggle_fullscreen();
                    }
                });
            });
        }
    }
}

/// Opens a display's window: `n`th of those on the app's own screen, or filling most of another.
#[allow(clippy::too_many_arguments)]
fn open(remote: WeakEntity<RemoteView>, display: u32, shape: Size<Pixels>, screen: Option<Rc<dyn PlatformDisplay>>, other: bool, full: bool, n: usize, cx: &mut App) {
    // (It was turned off again meanwhile.)
    let Some(title) = remote.read_with(cx, |v, _| v.split.as_ref().is_some_and(|s| s.place_of(display) == Some(Place::Own(display))).then(|| v.pane_title(display))).ok().flatten() else { return };
    let room = screen.as_ref().or(cx.primary_display().as_ref()).map_or(Bounds::new(Point::default(), size(px(1280.), px(800.))), |d| d.visible_bounds());
    let within = fitted(shape, room.size.map(|v| v * if other { 0.92 } else { 0.66 }));
    let along = px(if other { 0. } else { 28. * (n + 1) as f32 });
    let bounds = Bounds::new(room.center() - point(within.width / 2., within.height / 2.) + point(along, along), within);
    let options = WindowOptions {
        window_bounds: Some(if full { WindowBounds::Fullscreen(bounds) } else { WindowBounds::Windowed(bounds) }),
        window_min_size: Some(size(px(320.), px(200.))),
        titlebar: Some(TitlebarOptions { title: Some(title.clone().into()), ..Default::default() }),
        display_id: screen.map(|d| d.id()),
        // The app's window keeps the keyboard.
        focus: false,
        app_id: Some("dev.glassdesk.app".into()),
        ..Default::default()
    };
    let view = remote.clone();
    let opened = gpui_kit::open_window(options, cx, |window, cx| {
        super::apply_theme(window, cx);
        cx.new(|cx| PaneView::new(view, display, title, window, cx))
    });
    let _ = remote.update(cx, |v, cx| {
        let Some(s) = &mut v.split else { return };
        match opened {
            Ok((window, _)) => {
                if let Some(p) = s.pane(Place::Own(display)) {
                    p.window = Some(window);
                }
            }
            Err(e) => {
                tracing::warn!("viewer: no window for one of the displays: {e:#}");
                s.all.retain(|p| p.display != display);
            }
        }
        cx.notify();
    });
}

/// A window with one display's picture.
pub struct PaneView {
    remote: WeakEntity<RemoteView>,
    display: u32,
    focus: FocusHandle,
    title: String,
    _subs: Vec<Subscription>,
}

impl PaneView {
    fn new(remote: WeakEntity<RemoteView>, display: u32, title: String, window: &mut Window, cx: &mut Context<Self>) -> Self {
        let focus = cx.focus_handle();
        let mut subs = vec![
            cx.on_focus(&focus, window, Self::keys),
            cx.on_blur(&focus, window, Self::keys),
            cx.observe_window_activation(window, Self::keys),
            // It moved: a drag may go on in it.
            cx.observe_window_bounds(window, |this, window, cx| {
                let corner = inside(window, cx);
                let _ = this.remote.update(cx, |v, _| {
                    let at = Place::Own(this.display);
                    v.set_area(at, Area { corner, ..v.area(at) });
                });
            }),
            cx.on_release(|this, cx| {
                let (remote, display) = (this.remote.clone(), this.display);
                cx.defer(move |cx| {
                    let _ = remote.update(cx, |v, cx| v.pane_closed(display, cx));
                });
            }),
        ];
        if let Some(remote) = remote.upgrade() {
            subs.push(cx.observe(&remote, |_, _, cx| cx.notify()));
        }
        window.focus(&focus, cx);
        Self { remote, display, focus, title, _subs: subs }
    }

    fn keys(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let _ = self.remote.update(cx, |v, cx| v.keys_from(Place::Own(self.display), &self.focus, window, cx));
    }
}

impl Render for PaneView {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let screen = self.remote.update(cx, |v, cx| (v.pane_title(self.display), v.screen(Place::Own(self.display), &self.focus, window, cx), v.session.viewer.status())).ok();
        div().size_full().flex().bg(gpui_kit::black()).on_action(|_: &super::Close, window, _| window.remove_window()).when_some(screen, |d, (title, screen, status)| {
            if title != self.title {
                window.set_window_title(&title);
                self.title = title;
            }
            let said = match status {
                Status::Live => None,
                Status::Connecting(m) | Status::Refused(m) => Some(m),
            };
            d.child(screen).children(said.map(|m| div().absolute().inset_0().flex().items_center().justify_center().p_8().text_sm().text_color(gpui_kit::white().opacity(0.8)).child(m)))
        })
    }
}

#[cfg(test)]
mod tests {
    use super::{Area, Keys, Pane, Panes, Place, deal, fitted};
    use gpui_kit::{px, size};

    #[test]
    fn as_many_screens_as_displays_each_in_its_place() {
        assert_eq!(deal(&[7, 3], (Some(3), false), 2, 0), (7, vec![(3, 1)]), "the app is on the left one: it shows the left one");
        assert_eq!(deal(&[7, 3], (Some(7), false), 2, 1), (3, vec![(7, 0)]));
        assert_eq!(deal(&[1, 2, 3], (None, false), 3, 1), (2, vec![(1, 0), (3, 2)]));
    }

    #[test]
    fn otherwise_what_is_shown_stays() {
        assert_eq!(deal(&[7, 3], (Some(3), true), 2, 0), (3, vec![(7, 1)]), "windows are open already");
        assert_eq!(deal(&[7, 3], (Some(3), false), 1, 0), (3, vec![(7, 0)]), "one screen: both on it");
        assert_eq!(deal(&[7, 3], (None, false), 1, 0), (7, vec![(3, 0)]));
        assert_eq!(deal(&[1, 2, 3], (Some(2), false), 2, 0), (2, vec![(1, 1), (3, 0)]), "the free screen first");
        assert_eq!(deal(&[1, 2], (Some(9), true), 3, 1), (1, vec![(2, 0)]), "what's shown is gone");
        assert_eq!(deal(&[5], (Some(5), false), 2, 0), (5, vec![]));
    }

    #[test]
    fn a_window_has_its_displays_shape() {
        let s = fitted(size(px(3840.), px(2160.)), size(px(1000.), px(1000.)));
        assert_eq!((s.width.round(), s.height.floor()), (px(1000.), px(562.)));
        let s = fitted(size(px(1080.), px(1920.)), size(px(1000.), px(960.)));
        assert_eq!((s.width.round(), s.height.round()), (px(540.), px(960.)));
    }

    #[test]
    fn each_display_has_its_window() {
        let own = |display| Pane { display, window: None, area: Area::default(), keys: Keys::default() };
        let mut s = Panes { home: 1, all: vec![own(2)], ..Default::default() };
        assert_eq!((s.place_of(1), s.place_of(2), s.place_of(3)), (Some(Place::App), Some(Place::Own(2)), None));
        s.all.clear();
        assert_eq!(s.place_of(3), Some(Place::App), "none is open: all of it is in the app's");
    }
}
