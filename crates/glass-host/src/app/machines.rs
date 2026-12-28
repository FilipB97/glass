//! Machines: your other computers, each with its screen as it is now, to open or wake.
//! However many ways there are to one, it's here once (`computers`).

use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime};

use gpui_kit::component::button::{Button, ButtonVariants};
use gpui_kit::component::menu::{ContextMenuExt, DropdownMenu, PopupMenu, PopupMenuItem};
use gpui_kit::component::{ActiveTheme, Icon, Sizable, h_flex, v_flex};
use gpui_kit::prelude::*;
use gpui_kit::*;
use serde_json::Value;

use super::art::{self, Kind, Portrait};
use super::computers::Computer;
use super::data::Tailnet;
use super::text_size::pt;
use super::ui::{self, I};
use super::{GlassApp, Page, Store, act, actions};

/// How often a screen is looked at again, while the page is open: on a network of ours, and
/// through the internet.
const LOOK_EVERY: Duration = Duration::from_secs(20);
const LOOK_FAR_EVERY: Duration = Duration::from_secs(90);
const LOOKS_AT_ONCE: usize = 3;
/// Between tiles.
const GAP: f32 = 16.;
/// A tile is at least this wide: for a computer that's on, and for one that isn't.
const NARROWEST: f32 = 290.;
const NARROWEST_ASLEEP: f32 = 190.;
const WIDEST_PAGE: f32 = 1180.;

/// What a computer last showed.
#[derive(Default)]
pub(super) struct Look {
    hash: String,
    screen: Option<Arc<RenderImage>>,
    cpu: Option<f64>,
    memory: Option<f64>,
    asked: Option<Instant>,
    busy: bool,
    model: String,
    portrait: Option<Portrait>,
    /// When the two above were kept.
    kept: Option<SystemTime>,
}

impl Look {
    fn numbers(&self) -> Option<String> {
        let percent = |name: &str, v: Option<f64>| v.map(|v| format!("{name} {:.0}%", v.clamp(0., 1.) * 100.));
        let all: Vec<String> = [percent("CPU", self.cpu), percent("RAM", self.memory)].into_iter().flatten().collect();
        (!all.is_empty()).then(|| all.join("  "))
    }
}

impl GlassApp {
    /// Looks at the screens on the page, a few at a time, for as long as it's open.
    pub(super) fn keep_looking(cx: &mut Context<Self>) {
        cx.spawn(async move |this, cx| {
            while this.update(cx, |this, cx| this.look_around(cx)).is_ok() {
                cx.background_executor().timer(Duration::from_secs(1)).await;
            }
        })
        .detach();
    }

    fn look_around(&mut self, cx: &mut Context<Self>) {
        #[cfg(any(target_os = "macos", windows))]
        let covered = self.showing.is_some();
        #[cfg(not(any(target_os = "macos", windows)))]
        let covered = false;
        if self.page != Page::Machines || covered || self.setup.is_some() || cx.active_window().is_none() {
            return;
        }
        let computers = self.store.read(cx).computers();
        let gone: Vec<String> = self.looks.keys().filter(|id| !computers.iter().any(|c| c.id == **id)).cloned().collect();
        for id in gone {
            if let Some(image) = self.looks.remove(&id).and_then(|l| l.screen) {
                cx.drop_image(image, None);
            }
        }
        let rt = self.store.read(cx).rt.clone();
        let mut busy = self.looks.values().filter(|l| l.busy).count();
        for c in computers {
            let look = self.looks.entry(c.id.clone()).or_default();
            recall(&c, look, cx);
            let every = if c.ways.first().is_some_and(|w| w.remote.is_some()) { LOOK_FAR_EVERY } else { LOOK_EVERY };
            if busy >= LOOKS_AT_ONCE || look.busy || !c.online() || look.asked.is_some_and(|at| at.elapsed() < every) {
                continue;
            }
            busy += 1;
            (look.busy, look.asked) = (true, Some(Instant::now()));
            let have = look.hash.clone();
            let asked = rt.spawn(async move {
                for way in &c.ways {
                    if let Ok(v) = crate::viewer::peek(way, Some(&have)).await {
                        let screen = v["jpeg"].as_str().and_then(|j| {
                            use base64::Engine;
                            art::screen(&base64::engine::general_purpose::STANDARD.decode(j).ok()?)
                        });
                        return (c.id, Some((v, screen)));
                    }
                }
                (c.id, None)
            });
            cx.spawn(async move |this, cx| {
                let Ok((id, seen)) = asked.await else { return };
                let _ = this.update(cx, |this, cx| this.saw(&id, seen, cx));
            })
            .detach();
        }
    }

    fn saw(&mut self, id: &str, seen: Option<(Value, Option<Arc<RenderImage>>)>, cx: &mut Context<Self>) {
        let Some(look) = self.looks.get_mut(id) else { return };
        look.busy = false;
        let (stats, screen) = seen.unwrap_or_default();
        let s = &stats["stats"];
        look.cpu = s["cpu"].as_f64();
        look.memory = s["memoryUsed"].as_f64().zip(s["memoryTotal"].as_f64()).filter(|(_, all)| *all > 0.).map(|(used, all)| used / all);
        if let Some(screen) = screen {
            look.hash = stats["hash"].as_str().unwrap_or_default().to_string();
            if let Some(old) = look.screen.replace(screen) {
                cx.drop_image(old, None);
            }
        }
        cx.notify();
    }

    pub(super) fn machines(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let store = self.store.read(cx);
        let computers = store.computers();
        let looking = matches!(store.tailnet, Tailnet::Checking) && computers.is_empty();
        let rem = window.rem_size();
        let side = pt(36.).to_pixels(rem);
        let room = f32::from(window.viewport_size().width - pt(216.).to_pixels(rem) - side * 2.).min(WIDEST_PAGE) - 1.;
        // As many side by side as fit, and room for at least so many.
        let grid = |some: &[Computer], narrowest: f32, least: usize, cx: &mut Context<Self>| {
            let columns = (((room + GAP) / (narrowest + GAP)) as usize).clamp(1, some.len().max(least));
            let width = ((room - GAP * (columns - 1) as f32) / columns as f32).floor();
            let tiles: Vec<AnyElement> = some.iter().map(|c| self.machine_tile(c, width, cx)).collect();
            h_flex().flex_wrap().items_start().gap(px(GAP)).children(tiles)
        };
        // (The ones that are on come first.)
        let (on, off) = computers.split_at(computers.iter().take_while(|c| c.online()).count());

        let body = if computers.is_empty() {
            self.no_machines(looking, cx).into_any_element()
        } else {
            v_flex()
                .gap(px(GAP))
                .when(!on.is_empty(), |d| d.child(grid(on, NARROWEST, 2, cx)))
                .when(!off.is_empty(), |d| d.child(grid(off, NARROWEST_ASLEEP, 3, cx)))
                .into_any_element()
        };
        v_flex()
            .w(px(room))
            .mx(side)
            .pt_1()
            .pb(pt(40.))
            .gap(pt(22.))
            .child(
                h_flex()
                    .gap_3()
                    .child(div().flex_1().text_2xl().font_weight(FontWeight::SEMIBOLD).child("Machines"))
                    .children(self.link_field(cx))
                    .child(ui::icon_button("refresh-machines", I::RefreshCw, "Refresh").on_click(cx.listener(|this, _, _, cx| {
                        this.looks.values_mut().for_each(|l| l.asked = None);
                        Store::refresh_tailnet(cx);
                        Store::refresh_saved(cx);
                        Store::refresh_account(cx);
                    }))),
            )
            .child(body)
            .child(self.machines_account(cx))
    }

    fn no_machines(&self, looking: bool, cx: &mut Context<Self>) -> impl IntoElement {
        let theme = cx.theme();
        v_flex()
            .items_center()
            .gap_2()
            .py(pt(36.))
            .child(art::device(Kind::Display, None, None, theme.mode.is_dark(), 220.).opacity(0.6))
            .child(div().pt_2().font_weight(FontWeight::SEMIBOLD).child(if looking { "Looking for your computers…" } else { "No other computers yet" }))
            .when(!looking, |d| {
                d.child(div().text_sm().text_color(theme.muted_foreground).child("Install Glass on one and it shows up here.")).child(
                    div().pt_2().child(Button::new("machines-install").small().icon(I::Copy).label("Copy install command").on_click(|_, window, cx| {
                        cx.write_to_clipboard(ClipboardItem::new_string(super::home::INSTALL.into()));
                        super::toast(window, cx, Ok("Copied. Paste it into the other computer's terminal.".into()));
                    })),
                )
            })
    }

    fn machine_tile(&self, c: &Computer, width: f32, cx: &mut Context<Self>) -> AnyElement {
        let theme = cx.theme().clone();
        let look = self.looks.get(&c.id);
        let (online, wakes) = (c.online(), c.wake.is_some());
        let kind = Kind::of(look.map_or("", |l| &l.model), &c.name, &c.os);
        let state = match look.and_then(Look::numbers) {
            Some(numbers) if online => numbers,
            _ if online => c.place.label().to_string(),
            _ => "Asleep".to_string(),
        };
        let picture = art::device(kind, look.and_then(|l| l.portrait.as_ref()), look.and_then(|l| l.screen.clone()), theme.mode.is_dark(), width - 16.);
        let view = cx.entity();
        let menu = {
            let (c, view) = (c.clone(), view.clone());
            move |menu: PopupMenu, _: &mut Window, _: &mut Context<PopupMenu>| tile_menu(menu, &c, &view)
        };
        let quiet = theme.muted_foreground;
        let card = v_flex()
            .id(SharedString::from(format!("machine-{}", c.id)))
            .w(px(width))
            .rounded(px(18.))
            .bg(theme.secondary)
            .border_1()
            .border_color(theme.border)
            .overflow_hidden()
            .role(Role::Button)
            .aria_label(format!("{}, {state}", c.name))
            .tab_index(0)
            .focus_visible(|s| s.border_color(theme.ring))
            .child(v_flex().items_center().px(px(7.)).pt(px(6.)).when(!online, |d| d.opacity(0.45)).child(picture))
            .child(
                h_flex()
                    .items_end()
                    .gap_1()
                    .pl_4()
                    .pr_2()
                    .pt_1()
                    .pb_3()
                    .child(
                        v_flex()
                            .flex_1()
                            .min_w_0()
                            .gap_0p5()
                            .child(div().text_sm().font_weight(FontWeight::SEMIBOLD).truncate().when(!online, |d| d.text_color(quiet)).child(c.name.clone()))
                            .child(
                                h_flex()
                                    .gap_1p5()
                                    .text_xs()
                                    .text_color(quiet)
                                    .child(if online { ui::dot(theme.success).into_any_element() } else { Icon::new(I::Moon).xsmall().text_color(quiet).into_any_element() })
                                    .child(div().truncate().child(state)),
                            ),
                    )
                    .child(
                        // A press here isn't one on the tile.
                        div().id("more").on_click(|_, _, cx| cx.stop_propagation()).child(
                            ui::icon_button(SharedString::from(format!("more-{}", c.id)), I::Ellipsis, "More").dropdown_menu_with_anchor(Anchor::TopRight, menu.clone()),
                        ),
                    ),
            )
            .when(online || wakes, |d| {
                let c = c.clone();
                d.cursor_pointer()
                    .hover(|s| s.bg(theme.secondary_hover))
                    .active(|s| s.bg(theme.secondary_active))
                    .on_click(cx.listener(move |this, _, window, cx| this.enter(&c, window, cx)))
            });
        card.context_menu(menu).into_any_element()
    }

    /// Opens a computer, or wakes it.
    fn enter(&mut self, c: &Computer, window: &mut Window, cx: &mut Context<Self>) {
        match (c.ways.first(), &c.wake) {
            #[cfg(any(target_os = "macos", windows))]
            (Some(way), _) => self.connect(way.clone(), window, cx),
            #[cfg(not(any(target_os = "macos", windows)))]
            (Some(way), _) => in_browser(way, window, cx),
            (None, Some(dns)) => {
                let dns = dns.clone();
                act(window, cx, move || actions::wake(&dns))
            }
            (None, None) => {}
        }
    }

    /// Your glassdesk.dev account, whose computers are here too; and Tailscale, when it's off.
    fn machines_account(&self, cx: &mut Context<Self>) -> impl IntoElement {
        let store = self.store.read(cx);
        let line = |text: &'static str, button: Button| h_flex().gap_2().child(text).child(button);
        v_flex()
            .gap_1()
            .text_xs()
            .text_color(cx.theme().muted_foreground)
            .child(match (&store.account, store.signing_in.is_some()) {
                (Some(_), _) => line(
                    "Signed in to your account.",
                    Button::new("account-out-m").xsmall().ghost().label("Sign out").on_click(|_, window, cx| Store::account_sign_out(window, cx)),
                ),
                (None, waiting) => line(
                    if waiting { "Say yes in your browser." } else { "Reach your computers from anywhere." },
                    Button::new("account-in-m").xsmall().ghost().label(if waiting { "Open it again" } else { "Sign in" }).on_click(|_, window, cx| Store::account_sign_in(window, cx)),
                ),
            })
            .when(matches!(store.tailnet, Tailnet::NotRunning | Tailnet::LoggedOut), |d| {
                d.child(line("Tailscale is off.", Button::new("tailscale-m").xsmall().ghost().label("Open Tailscale").on_click(|_, _, _| actions::open_tailscale())))
            })
    }

    /// Somebody else's computer, from a link they sent, or any computer by its address.
    #[cfg(any(target_os = "macos", windows))]
    fn link_field(&mut self, cx: &mut Context<Self>) -> Option<AnyElement> {
        use gpui_kit::component::input::Input;
        Some(
            h_flex()
                .gap_2()
                .child(div().w(pt(210.)).child(Input::new(&self.open_link).small()))
                .child(Button::new("open-link").small().label("Connect").on_click(cx.listener(|this, _, window, cx| this.open_typed(window, cx))))
                .into_any_element(),
        )
    }

    #[cfg(not(any(target_os = "macos", windows)))]
    fn link_field(&mut self, _: &mut Context<Self>) -> Option<AnyElement> {
        None
    }

    #[cfg(any(target_os = "macos", windows))]
    pub(super) fn open_typed(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let url = self.open_link.read(cx).value().to_string();
        let Some(target) = crate::viewer::Target::from_url(&url) else {
            return super::toast(window, cx, Err(anyhow::anyhow!("That doesn't look like a Glass link or an address.")));
        };
        // An address is looked up first: which computer is there, and what it's
        // remembered by. (A moment, off the main thread; a link comes straight back.)
        cx.spawn_in(window, async move |this, cx| {
            let settled = cx.background_executor().spawn(async move { target.settle() }).await;
            let _ = this.update_in(cx, |this, window, cx| match settled {
                Ok(target) => this.connect(target, window, cx),
                Err(e) => super::toast(window, cx, Err(e)),
            });
        })
        .detach();
    }

    /// Glass computers heard on this network. Connecting asks the person there, the first time.
    #[cfg(any(target_os = "macos", windows))]
    pub(super) fn nearby_rows(&mut self, nearby: &[crate::nearby::Found], cx: &mut Context<Self>) -> Vec<AnyElement> {
        let theme = cx.theme().clone();
        nearby
            .iter()
            .map(|f| {
                let icon = match f.os.as_str() {
                    "macos" => I::Laptop,
                    "linux" => I::Server,
                    _ => I::Monitor,
                };
                let known = crate::viewer::prefs::pass(&f.url).is_some();
                let detail = format!("{} · {}", f.at, if known { "lets this computer in" } else { "someone there allows it the first time" });
                let target = crate::viewer::Target { name: f.name.clone(), dns: f.url.clone(), is_self: false, token: None, link: None, remote: None, typed: None, at: Some(f.at) };
                let control = Button::new(SharedString::from(format!("connect-nearby-{}", f.id)))
                    .small()
                    .primary()
                    .label("Connect")
                    .icon(I::Monitor)
                    .on_click(cx.listener(move |this, _, window, cx| this.connect(target.clone(), window, cx)));
                ui::icon_row(icon, theme.success, f.name.clone(), detail, control, cx)
            })
            .collect()
    }

    #[cfg(not(any(target_os = "macos", windows)))]
    pub(super) fn nearby_rows(&mut self, _: &[crate::nearby::Found], _: &mut Context<Self>) -> Vec<AnyElement> {
        Vec::new()
    }
}

/// Reads what a computer said it is, when that's new.
fn recall(c: &Computer, look: &mut Look, cx: &mut Context<GlassApp>) {
    let Some((dns, at)) = c.known_as.iter().find_map(|d| Some((d.clone(), crate::viewer::devices::changed(d)?))) else { return };
    if look.kept == Some(at) {
        return;
    }
    look.kept = Some(at);
    let id = c.id.clone();
    cx.spawn(async move |this, cx| {
        let read = cx.background_executor().spawn(async move {
            let (model, picture) = crate::viewer::devices::load(&dns)?;
            Some((model, picture.and_then(|p| Portrait::read(&p))))
        });
        let Some((model, portrait)) = read.await else { return };
        let _ = this.update(cx, |this, cx| {
            if let Some(look) = this.looks.get_mut(&id) {
                (look.model, look.portrait) = (model, portrait);
                cx.notify();
            }
        });
    })
    .detach();
}

fn in_browser(way: &crate::viewer::Target, window: &mut Window, cx: &mut App) {
    if let Some((base, key)) = &way.remote {
        return actions::open(&format!("{}/app/#r={key}", base.trim_end_matches('/')));
    }
    let (dns, at) = (way.dns.clone(), way.at);
    act(window, cx, move || actions::open_machine(&dns, at));
}

fn tile_menu(menu: PopupMenu, c: &Computer, view: &Entity<GlassApp>) -> PopupMenu {
    let enter = {
        let (c, view) = (c.clone(), view.clone());
        move |_: &ClickEvent, window: &mut Window, cx: &mut App| view.update(cx, |this, cx| this.enter(&c, window, cx))
    };
    // Where it is, for telling two of a name apart.
    let place = match c.ways.first() {
        Some(way) if way.remote.is_none() => way.at.map_or_else(|| way.dns.clone(), |at| at.to_string()),
        _ => c.place.label().to_string(),
    };
    let mut menu = menu.item(PopupMenuItem::label(place));
    if let Some(way) = c.ways.first().cloned() {
        if cfg!(any(target_os = "macos", windows)) {
            menu = menu.item(PopupMenuItem::new("Connect").icon(I::Monitor).on_click(enter));
        }
        menu = menu.item(PopupMenuItem::new("Open in browser").icon(I::ExternalLink).on_click(move |_, window, cx| in_browser(&way, window, cx)));
    } else if c.wake.is_some() {
        menu = menu.item(PopupMenuItem::new("Wake").icon(I::Power).on_click(enter));
    }
    if let Some(id) = c.saved.clone() {
        let known_as = c.known_as.clone();
        menu = menu.separator().item(PopupMenuItem::new("Forget").icon(I::Trash).on_click(move |_, _, cx| {
            crate::viewer::saved::forget(&id);
            known_as.iter().for_each(|dns| crate::viewer::devices::forget(dns));
            Store::refresh_saved(cx);
        }));
    }
    menu
}
