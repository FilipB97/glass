//! A computer, drawn, with what's on its screen: the same drawings as the iPhone app's. A Mac
//! that has been opened once is shown as macOS's own picture of it.

use std::sync::Arc;

use gpui_kit::component::{h_flex, v_flex};
use gpui_kit::prelude::*;
use gpui_kit::*;

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Kind {
    MacBook,
    Laptop,
    IMac,
    Mini,
    Studio,
    MacPro,
    Tower,
    Server,
    Display,
}

impl Kind {
    /// By what it says it is, or else by what it's called.
    pub fn of(model: &str, name: &str, os: &str) -> Kind {
        let os = os.to_lowercase();
        [model, name].iter().find_map(|s| Self::guess(&s.to_lowercase(), &os)).unwrap_or(if os == "windows" || os == "linux" { Kind::Tower } else { Kind::Display })
    }

    fn guess(s: &str, os: &str) -> Option<Kind> {
        let has = |words: &[&str]| words.iter().any(|w| s.contains(w));
        if os == "macos" || os.is_empty() {
            for (words, kind) in [
                (&["macbook", "mbp", "mba"][..], Kind::MacBook),
                (&["imac"], Kind::IMac),
                (&["mini"], Kind::Mini),
                (&["studio"], Kind::Studio),
                (&["mac pro", "mac-pro", "macpro"], Kind::MacPro),
            ] {
                if has(words) {
                    return Some(kind);
                }
            }
            if os == "macos" {
                return None;
            }
        }
        for (words, kind) in [
            (
                &[
                    "laptop", "notebook", "thinkpad", "ideapad", "yoga", "xps 13", "xps 14", "xps 15", "xps 16", "zenbook", "vivobook", "elitebook", "probook", "chromebook",
                    "matebook", "surface", "latitude", "zephyrus", "framework", "blade",
                ][..],
                Kind::Laptop,
            ),
            (&["server", "nas", "proxmox", "poweredge", "proliant", "rack", "homelab"], Kind::Server),
            (&["nuc", "raspberry", "mini", "beelink", "minisforum"], Kind::Mini),
            (&["tower", "desktop", "gaming", "workstation", "optiplex", "precision"], Kind::Tower),
        ] {
            if has(words) {
                return Some(kind);
            }
        }
        None
    }
}

/// A picture of a computer, as its own system has it.
#[derive(Clone)]
pub struct Portrait {
    /// Trimmed to what's drawn, its display (if it has one) cut out.
    pub image: Arc<RenderImage>,
    pub width: f32,
    pub height: f32,
    /// Where the display is, 0..1: left, top, width, height.
    pub display: Option<[f32; 4]>,
}

/// Pixels as they're drawn here (BGRA).
pub fn picture(width: u32, height: u32, bgra: Vec<u8>) -> Option<Arc<RenderImage>> {
    Some(Arc::new(RenderImage::new(vec![image::Frame::new(image::RgbaImage::from_raw(width, height, bgra)?)])))
}

/// A look at a screen (JPEG).
pub fn screen(jpeg: &[u8]) -> Option<Arc<RenderImage>> {
    let mut limits = image::Limits::default();
    (limits.max_image_width, limits.max_image_height) = (Some(4096), Some(4096));
    let mut reader = image::ImageReader::with_format(std::io::Cursor::new(jpeg), image::ImageFormat::Jpeg);
    reader.limits(limits);
    let mut rgba = reader.decode().ok()?.to_rgba8();
    rgba.pixels_mut().for_each(|p| p.0.swap(0, 2));
    let (w, h) = rgba.dimensions();
    picture(w, h, rgba.into_raw())
}

impl Portrait {
    pub fn read(png: &[u8]) -> Option<Portrait> {
        let mut decoder = png::Decoder::new(std::io::Cursor::new(png));
        decoder.set_transformations(png::Transformations::normalize_to_color8() | png::Transformations::ALPHA);
        let mut reader = decoder.read_info().ok()?;
        let (w, h) = (reader.info().width as usize, reader.info().height as usize);
        if w > 1024 || h > 1024 {
            return None;
        }
        let mut px = vec![0; reader.output_buffer_size()];
        let info = reader.next_frame(&mut px).ok()?;
        if info.color_type != png::ColorType::Rgba {
            return None;
        }
        let at = |x: usize, y: usize| (y * w + x) * 4;
        // Without the empty margins (a shadow is no part of it).
        let (mut x0, mut y0, mut x1, mut y1) = (w, h, 0, 0);
        for y in 0..h {
            for x in 0..w {
                if px[at(x, y) + 3] > 200 {
                    (x0, x1, y0, y1) = (x0.min(x), x1.max(x), y0.min(y), y1.max(y));
                }
            }
        }
        if x1 < x0 + 16 || y1 < y0 + 8 {
            return None;
        }
        let (fw, fh) = ((x1 - x0 + 1) as f32, (y1 - y0 + 1) as f32);
        // Its display is blue, whatever Mac it is, with black around it. (Not looked for
        // through the middle: there's a notch at the top of some.)
        let blue = |px: &[u8], x: usize, y: usize| px[at(x, y) + 2] as i32 > px[at(x, y)] as i32 + 28 && px[at(x, y) + 2] > 60;
        let (mx, my) = (x0 + (x1 - x0) * 3 / 10, y0 + (y1 - y0) * 2 / 5);
        let mut display = None;
        if blue(&px, mx, my) {
            let (mut l, mut r, mut t, mut b) = (mx, mx, my, my);
            while l > x0 && blue(&px, l - 1, my) {
                l -= 1;
            }
            while r < x1 && blue(&px, r + 1, my) {
                r += 1;
            }
            while t > y0 && blue(&px, mx, t - 1) {
                t -= 1;
            }
            while b < y1 && blue(&px, mx, b + 1) {
                b += 1;
            }
            if r - l > (x1 - x0) / 2 && b - t > (y1 - y0) / 3 {
                for y in t..=b {
                    for x in l..=r {
                        if blue(&px, x, y) {
                            px[at(x, y)..at(x, y) + 4].fill(0);
                        }
                    }
                }
                display = Some([(l - x0) as f32 / fw, (t - y0) as f32 / fh, (r - l + 1) as f32 / fw, (b - t + 1) as f32 / fh]);
            }
        }
        let mut cut = Vec::with_capacity((fw * fh) as usize * 4);
        for y in y0..=y1 {
            cut.extend_from_slice(&px[at(x0, y)..at(x1, y) + 4]);
        }
        cut.chunks_exact_mut(4).for_each(|p| p.swap(0, 2));
        Some(Portrait { image: picture(fw as u32, fh as u32, cut)?, width: fw, height: fh, display })
    }
}

fn grey(l: f32) -> Hsla {
    hsla(0., 0., l, 1.)
}

struct Pen {
    dark: bool,
    screen: Option<Arc<RenderImage>>,
}

/// The computer, `width` wide and 0.6 of that high, standing at the bottom.
pub fn device(kind: Kind, portrait: Option<&Portrait>, screen: Option<Arc<RenderImage>>, dark: bool, width: f32) -> Div {
    let u = width / 100.;
    let pen = Pen { dark, screen };
    let drawn = match (portrait, kind) {
        (Some(p), _) if p.display.is_some() => pen.real(p, u),
        (_, Kind::MacBook) => pen.laptop(u * 1.12, false),
        (_, Kind::Laptop) => pen.laptop(u * 1.12, true),
        (_, Kind::IMac) => pen.imac(u * 1.07),
        (_, Kind::Display) => pen.monitor(u * 1.23),
        _ => h_flex().items_end().gap(px(3. * u)).child(pen.monitor(u * 1.19)).child(match portrait {
            Some(p) => {
                let ratio = p.width / p.height;
                let w = (if kind == Kind::Studio { 21. * u } else { 18. * u }).min(33. * u * ratio);
                v_flex().items_center().child(img(ImageSource::Render(p.image.clone())).w(px(w)).h(px(w / ratio))).child(pen.shadow(w, u))
            }
            None => pen.case(kind, u),
        }),
    };
    v_flex().w(px(width)).h(px(width * 0.6)).items_center().justify_end().pb(px(4. * u)).child(drawn)
}

impl Pen {
    fn silver(&self) -> Background {
        let (a, b) = if self.dark { (0.72, 0.52) } else { (0.90, 0.72) };
        linear_gradient(180., linear_color_stop(grey(a), 0.), linear_color_stop(grey(b), 1.))
    }

    fn graphite(&self) -> Background {
        let (a, b) = if self.dark { (0.34, 0.22) } else { (0.30, 0.17) };
        linear_gradient(180., linear_color_stop(grey(a), 0.), linear_color_stop(grey(b), 1.))
    }

    /// Takes no room: what stands on it stays where it is.
    fn shadow(&self, w: f32, u: f32) -> Div {
        let color = black().opacity(if self.dark { 0.6 } else { 0.26 });
        div().h(px(0.)).w(px(w * 0.94)).rounded_full().shadow(vec![BoxShadow::new(px(0.), px(0.7 * u), color).blur_radius(px(2. * u)).spread_radius(px(0.3 * u))])
    }

    /// What's on the screen, or a screen that's off.
    fn lit(&self, w: f32, h: f32, corner: f32) -> Div {
        let base = div().w(px(w)).h(px(h)).rounded(px(corner)).overflow_hidden();
        match &self.screen {
            Some(s) => base.bg(black()).child(img(ImageSource::Render(s.clone())).size_full().rounded(px(corner)).object_fit(ObjectFit::Contain)),
            None => base.bg(linear_gradient(115., linear_color_stop(rgb(0x2c333b), 0.58), linear_color_stop(rgb(0x20262d), 0.585))),
        }
    }

    fn glass(&self, w: f32, h: f32, corner: f32, edge: f32) -> Div {
        div().w(px(w)).h(px(h)).p(px(edge)).rounded(px(corner)).bg(black()).child(self.lit(w - edge * 2., h - edge * 2., (corner - edge).max(0.5)))
    }

    /// What it showed last is behind the hole where its display was.
    fn real(&self, p: &Portrait, u: f32) -> Div {
        let fit = (90. * u / p.width).min(51. * u / p.height);
        let (w, h) = (p.width * fit, p.height * fit);
        let [x, y, dw, dh] = p.display.unwrap_or_default();
        v_flex()
            .items_center()
            .child(
                div()
                    .relative()
                    .w(px(w))
                    .h(px(h))
                    .child(div().absolute().left(px(x * w)).top(px(y * h)).child(self.lit(dw * w, dh * h, 0.)))
                    .child(img(ImageSource::Render(p.image.clone())).absolute().left_0().top_0().size_full()),
            )
            .child(self.shadow(w * 0.96, u))
    }

    fn laptop(&self, u: f32, dark: bool) -> Div {
        let metal = if dark { self.graphite() } else { self.silver() };
        v_flex()
            .items_center()
            .child(
                div()
                    .relative()
                    .p(px(0.35 * u))
                    .rounded_t(px(2.6 * u))
                    .bg(metal)
                    .child(self.glass(64. * u, 41.5 * u, 2.2 * u, 1.2 * u))
                    .when(!dark, |d| d.child(div().absolute().top(px(0.35 * u)).left(px(28.35 * u)).w(px(8. * u)).h(px(2.6 * u)).rounded_b(px(0.8 * u)).bg(black()))),
            )
            .child(
                h_flex()
                    .items_start()
                    .justify_center()
                    .w(px(80. * u))
                    .h(px(2.7 * u))
                    .rounded_b(px(2. * u))
                    .bg(metal)
                    .child(div().w(px(11. * u)).h(px(1. * u)).rounded_b(px(0.9 * u)).bg(black().opacity(0.22))),
            )
            .child(self.shadow(78. * u, u))
    }

    fn monitor(&self, u: f32) -> Div {
        v_flex()
            .items_center()
            .child(div().p(px(0.3 * u)).rounded(px(1.4 * u)).bg(self.silver()).child(self.glass(56. * u, 33. * u, 1.1 * u, 0.9 * u)))
            .child(div().w(px(9. * u)).h(px(6. * u)).bg(grey(if self.dark { 0.5 } else { 0.72 })))
            .child(div().w(px(18. * u)).h(px(1.1 * u)).rounded(px(0.5 * u)).bg(self.silver()))
            .child(self.shadow(20. * u, u))
    }

    fn imac(&self, u: f32) -> Div {
        v_flex()
            .items_center()
            .child(
                v_flex()
                    .rounded(px(1.8 * u))
                    .bg(self.silver())
                    .child(self.glass(62. * u, 36. * u, 1.4 * u, 1.4 * u))
                    .child(div().h(px(5. * u))),
            )
            .child(div().w(px(12. * u)).h(px(5. * u)).bg(grey(if self.dark { 0.5 } else { 0.72 })))
            .child(div().w(px(19. * u)).h(px(1. * u)).rounded(px(0.4 * u)).bg(self.silver()))
            .child(self.shadow(22. * u, u))
    }

    /// The computer itself, beside its monitor.
    fn case(&self, kind: Kind, u: f32) -> Div {
        let dot = |size: f32, color: Hsla| div().size(px(size)).flex_none().rounded_full().bg(color);
        let (w, body) = match kind {
            Kind::Mini | Kind::Studio => {
                let studio = kind == Kind::Studio;
                let (w, h) = if studio { (21. * u, 9.4 * u) } else { (18. * u, 6.2 * u) };
                let port = || div().w(px(0.6 * u)).h(px(1.5 * u)).rounded_full().bg(black().opacity(0.85));
                return v_flex()
                    .items_center()
                    .child(
                        h_flex()
                            .w(px(w))
                            .h(px(h))
                            .items_end()
                            .px(px(3.2 * u))
                            .pb(px(1.4 * u))
                            .gap(px(1.3 * u))
                            .rounded_t(px(0.8 * u))
                            .rounded_b(px(0.3 * u))
                            .bg(self.silver())
                            .child(port())
                            .child(port())
                            .when(studio, |d| d.child(div().w(px(3.6 * u)).h(px(0.5 * u)).mb(px(0.5 * u)).rounded_full().bg(black().opacity(0.85))))
                            .child(div().flex_1())
                            .child(div().pb(px(0.4 * u)).child(dot(0.6 * u, white()))),
                    )
                    .child(div().w(px(w * 0.84)).h(px(1.1 * u)).rounded_b(px(0.8 * u)).bg(grey(if studio { 0.35 } else { 0.1 })))
                    .child(self.shadow(w * 0.82, u));
            }
            Kind::MacPro => (
                18. * u,
                v_flex().w(px(18. * u)).h(px(31. * u)).rounded(px(1.4 * u)).bg(self.silver()).items_center().justify_center().gap(px(0.9 * u)).children(
                    (0..12).map(|_| h_flex().gap(px(0.9 * u)).children((0..6).map(|_| dot(1.4 * u, black().opacity(0.55))))),
                ),
            ),
            Kind::Server => (
                20. * u,
                v_flex().gap(px(0.8 * u)).children((0..4).map(|i| {
                    h_flex()
                        .w(px(20. * u))
                        .h(px(5.4 * u))
                        .px(px(1.8 * u))
                        .gap(px(0.9 * u))
                        .rounded(px(0.7 * u))
                        .bg(self.graphite())
                        .child(dot(0.9 * u, rgb(0x4cc46a).into()))
                        .child(dot(0.9 * u, rgb(if i == 1 { 0xf2b84b } else { 0x4cc46a }).into()))
                        .child(div().flex_1())
                        .children((0..5).map(|_| div().w(px(0.6 * u)).h(px(2.8 * u)).rounded_full().bg(white().opacity(0.22))))
                })),
            ),
            _ => (
                16. * u,
                v_flex()
                    .w(px(16. * u))
                    .h(px(32. * u))
                    .pt(px(2.6 * u))
                    .gap(px(1.4 * u))
                    .items_center()
                    .rounded(px(1.4 * u))
                    .bg(self.graphite())
                    .child(dot(1. * u, white().opacity(0.9)))
                    .child(div().w(px(9. * u)).h(px(0.6 * u)).rounded_full().bg(white().opacity(0.16))),
            ),
        };
        v_flex().items_center().child(body).child(self.shadow(w, u))
    }
}

#[cfg(test)]
mod tests {
    use super::{Kind, Portrait};

    #[test]
    fn kinds() {
        assert_eq!(Kind::of("", "Sam's MacBook Pro", "macOS"), Kind::MacBook);
        assert_eq!(Kind::of("Mac mini", "office", "macos"), Kind::Mini);
        assert_eq!(Kind::of("", "office", "macos"), Kind::Display);
        assert_eq!(Kind::of("ThinkPad X1", "work", "windows"), Kind::Laptop);
        assert_eq!(Kind::of("", "ubuntu-server", "linux"), Kind::Server);
        assert_eq!(Kind::of("", "work", "windows"), Kind::Tower);
    }

    #[test]
    fn a_portrait_is_trimmed_and_its_display_cut_out() {
        let (w, h) = (200, 160);
        let mut px = vec![0u8; w * h * 4];
        let mut rect = |x0: usize, y0: usize, x1: usize, y1: usize, c: [u8; 4]| {
            for y in y0..y1 {
                for x in x0..x1 {
                    px[(y * w + x) * 4..][..4].copy_from_slice(&c);
                }
            }
        };
        rect(20, 30, 180, 130, [10, 10, 10, 255]);
        rect(30, 40, 170, 120, [40, 90, 200, 255]);
        let mut png = Vec::new();
        let mut e = png::Encoder::new(&mut png, w as u32, h as u32);
        e.set_color(png::ColorType::Rgba);
        e.write_header().unwrap().write_image_data(&px).unwrap();
        let p = Portrait::read(&png).unwrap();
        assert_eq!((p.width, p.height), (160., 100.));
        assert_eq!(p.display, Some([10. / 160., 0.1, 140. / 160., 0.8]));
        let px = p.image.as_bytes(0).unwrap();
        assert_eq!(px[(50 * 160 + 80) * 4 + 3], 0);
        assert_eq!(px[3], 255);
    }
}
