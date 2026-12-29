//! On pages made up here: a tall one that scrolls under a bar, and a line that's typed in.

use super::*;

const W: usize = 480;
const H: usize = 320;
/// From what's done to its picture.
const DELAY: Ms = 80.;
const TICK: Ms = 1000. / 60.;
const WAY: Ms = 60.;

fn grain(a: usize, b: usize) -> usize {
    let mut x = (a * 7919 + b * 104729 + 12345) & 0xffff_ffff;
    x = ((x ^ (x >> 13)) * 1274126177) & 0xffff_ffff;
    (x ^ (x >> 16)) & 0xffff
}

/// Luma only.
type Page = Vec<u8>;

/// Lines of made-up words, `gone` of them up already, under a bar that stays.
fn page(gone: usize) -> Page {
    let mut px = vec![255; W * H];
    for y in 0..H {
        let line = y + gone;
        for x in 0..W {
            if y < 32 {
                px[y * W + x] = if x % 40 < 20 && y > 10 && y < 22 { 90 } else { 200 };
            } else if x > 40 && x < 440 && line % 20 < 12 && grain(line / 20, x / 5) % 3 != 0 && !grain(line, x).is_multiple_of(4) {
                px[y * W + x] = 40;
            }
        }
    }
    px
}

/// What was typed (Mac keycodes), on its line, and the caret after it. `secret`: dots.
fn field(typed: &[u16], secret: bool) -> Page {
    let mut px = vec![255; W * H];
    let mut x = 60;
    for &k in typed {
        let k = k as usize;
        let wide = if secret { 9 } else { 7 + k % 3 };
        for v in 0..18 {
            for u in 0..wide - 1 {
                let on = if secret { (2..7).contains(&u) && (7..12).contains(&v) } else { (3..15).contains(&v) && grain(k * 64 + v / 2, u / 2) % 2 == 0 };
                if on {
                    px[(100 + v) * W + x + u] = 30;
                }
            }
        }
        x += wide;
    }
    for v in 0..18 {
        px[(100 + v) * W + x] = 0;
    }
    px
}

/// The colour of a pixel, in `full` colour: it goes where its luma does.
fn tint(luma: u8) -> u8 {
    128 - (255 - luma) / 4
}

fn picture(page: &Page, full: bool) -> Picture {
    let p = buffer::blank(W, H, full);
    buffer::write(&p, |out| {
        out.uv.fill(128);
        for (o, i) in out.y.chunks_exact_mut(out.y_stride).zip(page.chunks_exact(W)) {
            o[..W].copy_from_slice(i);
        }
        for (o, i) in out.uv.chunks_exact_mut(out.uv_stride).zip(page.chunks_exact(W)).filter(|_| full) {
            o.chunks_exact_mut(2).zip(i).for_each(|(o, i)| o.fill(tint(*i)));
        }
    });
    Picture::new(p, &mut None).unwrap()
}

/// How many pixels are otherwise.
fn off(a: &Page, b: &Page) -> usize {
    a.iter().zip(b).filter(|(a, b)| a.abs_diff(**b) > 40).count()
}

struct There {
    ahead: Ahead,
    full: bool,
    number: u64,
    now: Ms,
}

impl There {
    fn new() -> Self {
        Self::of(false)
    }

    fn of(full: bool) -> Self {
        let mut ahead = Ahead::default();
        ahead.set(true);
        ahead.sent_at(&InputEvent::MouseMove { x: 0.5, y: 0.6, stream: 0 }, |_| H as f64, 0.);
        Self { ahead, full, number: 0, now: 1000. }
    }

    fn send(&mut self, ev: InputEvent) {
        self.ahead.sent_at(&ev, |_| H as f64, self.now);
    }

    /// This picture comes: what's shown?
    fn comes(&mut self, raw: &Page) -> Page {
        self.number += 1;
        let Some((p, part)) = self.ahead.show_at(0, self.number, &picture(raw, self.full), WAY, self.now) else { return raw.clone() };
        assert!(part[0] >= 0. && part[1] >= 0. && part[2] > part[0] && part[3] > part[1]);
        p.read(|p| {
            assert!(p.full == self.full && (!p.full || (0..W * H).map(|i| p.at(i % W, i / W)).all(|[y, u, v]| (u, v) == (tint(y), tint(y)))));
            (0..H).flat_map(|y| p.row(y).to_vec()).collect()
        }).unwrap()
    }

    /// Types these, one every 120 ms, and what's seen of each comes `DELAY` later. `look`: how many are there and
    /// how many were typed, what came and what's shown.
    fn types(&mut self, typed: &[u16], secret: bool, mut look: impl FnMut(usize, usize, &Page, &Page)) {
        let (start, mut sent) = (self.now, 0);
        let at = |i: usize| start + 120. * (i + 1) as Ms;
        while self.now < at(typed.len()) + DELAY {
            while sent < typed.len() && at(sent) <= self.now {
                self.send(InputEvent::KeyDown { keycode: typed[sent] });
                self.send(InputEvent::KeyUp { keycode: typed[sent] });
                sent += 1;
            }
            let there = (0..typed.len()).filter(|&i| at(i) + DELAY <= self.now).count();
            let raw = field(&typed[..there], secret);
            let is = self.comes(&raw);
            look(there, sent, &raw, &is);
            self.now += TICK;
        }
    }
}

#[test]
fn a_page_scrolls_before_its_pictures_come() {
    scrolls(There::new());
}

#[test]
fn so_it_does_in_full_colour() {
    scrolls(There::of(true));
    types(There::of(true));
}

fn scrolls(mut t: There) {
    let (mut without, mut with) = (0, 0);
    let mut gone = vec![(0., 400)];
    for tick in 0..60 {
        t.now += TICK;
        if tick > 4 && tick < 45 {
            let by = if tick < 10 { (tick - 4) * 2 } else { 9 };
            gone.push((t.now, gone.last().unwrap().1 + by));
            t.send(InputEvent::Scroll { dx: 0., dy: by as f32 });
        }
        let there = gone.iter().rev().find(|g| g.0 + DELAY <= t.now).unwrap().1;
        let (raw, truth) = (page(there), page(gone.last().unwrap().1));
        let is = t.comes(&raw);
        without += off(&raw, &truth);
        with += off(&is, &truth);
        assert_eq!(is[..32 * W], raw[..32 * W], "the bar stays where it is");
    }
    assert!(with * 3 < without, "{with} of {without}");
    // All of it came: it's the picture itself again.
    t.now += 400.;
    let last = page(gone.last().unwrap().1);
    assert!(t.comes(&last) == last && !t.ahead.busy());
}

#[test]
fn a_page_that_doesnt_follow_goes_back() {
    let mut t = There::new();
    t.comes(&page(400));
    let scrolled = |t: &mut There, by: usize, follows: bool, at: &mut usize| {
        let mut on_its_way = std::collections::VecDeque::from([0; 5]);
        (0..40).map(|tick| {
            t.now += TICK;
            let by = if tick < 20 { by } else { 0 };
            if by > 0 {
                t.send(InputEvent::Scroll { dx: 0., dy: by as f32 });
            }
            on_its_way.push_back(if follows { by } else { 0 });
            *at += on_its_way.pop_front().unwrap();
            let raw = page(*at);
            off(&t.comes(&raw), &raw)
        }).collect::<Vec<_>>()
    };
    let mut at = 400;
    let on = scrolled(&mut t, 6, true, &mut at);
    assert!(on.iter().filter(|n| **n > 0).count() > 15, "ahead while it follows: {on:?}");
    let end = scrolled(&mut t, 6, false, &mut at);
    assert_eq!(end.last(), Some(&0), "and back where it is: {end:?}");
    let again = scrolled(&mut t, 6, false, &mut at);
    assert!(again.iter().all(|n| *n == 0), "it's known to end there: {again:?}");
}

#[test]
fn letters_are_there_before_their_pictures_once_theyre_known() {
    types(There::new());
}

fn types(mut t: There) {
    t.comes(&vec![255; W * H]);
    let (mut without, mut with, mut ahead) = (0, 0, 0);
    let typed = [1, 2, 3, 1, 2, 3, 3, 1, 2, 1, 1, 3, 2, 2, 1, 3];
    t.types(&typed, false, |_, sent, raw, is| {
        let truth = field(&typed[..sent], false);
        without += off(raw, &truth);
        with += off(is, &truth);
        ahead += (raw != is) as usize;
    });
    assert!(ahead > 20 && with * 2 < without, "{ahead} pictures, {with} of {without}");
}

#[test]
fn a_passwords_letters_are_never_drawn() {
    let mut t = There::new();
    t.comes(&vec![255; W * H]);
    t.types(&[1, 2, 3, 5, 1, 2, 3, 5, 1, 2, 3, 5], false, |_, _, _, _| {});
    // Another field, with a click: the same letters are dots there.
    t.now += 500.;
    t.send(InputEvent::MouseDown { button: 0 });
    t.comes(&field(&[], true));
    let (secret, mut dots) = ([1, 2, 3, 5, 5, 3, 2, 1, 1, 2, 3, 5], 0);
    t.types(&secret, true, |there, sent, _, is| {
        // Dots, as many as there are or were typed; nothing else.
        let n = (there..=sent).find(|&n| off(is, &field(&secret[..n], true)) == 0).expect("something else than dots");
        dots += (n > there) as usize;
    });
    assert!(dots > 5);
}

#[test]
fn keys_by_what_they_do() {
    let mut h = Held::default();
    let a = h.down(0);
    assert!(matches!(a, Some(Does::Writes(_))) && h.down(keys::SHIFT).is_none());
    let big = h.down(0);
    assert!(matches!(big, Some(Does::Writes(_))) && big != a);
    h.hold(keys::SHIFT, false);
    assert_eq!(h.down(0), a);
    h.down(keys::CAPS_LOCK);
    assert_ne!(h.down(0), a);
    h.hold(keys::CAPS_LOCK, false);
    assert_eq!((h.down(0), h.down(0x33)), (a, Some(Does::Back)));
    assert!(matches!(h.down(0x31), Some(Does::Writes(_))));
    // Return, Tab, an arrow.
    for k in [0x24, 0x30, 0x7b] {
        assert_eq!(h.down(k), Some(Does::Away));
    }
    h.down(keys::COMMAND);
    assert!(h.zooms() && h.down(0) == Some(Does::Away));
    h.hold(keys::COMMAND, false);
    assert_eq!((h.zooms(), h.down(0)), (false, a));
}

#[test]
fn nothing_is_drawn_when_its_off() {
    let mut t = There::new();
    t.ahead.set(false);
    t.comes(&page(400));
    for _ in 0..10 {
        t.now += TICK;
        assert!(!t.ahead.sent_at(&InputEvent::Scroll { dx: 0., dy: 9. }, |_| H as f64, t.now));
        assert!(!t.ahead.sent_at(&InputEvent::KeyDown { keycode: 1 }, |_| H as f64, t.now));
        assert!(t.comes(&page(400)) == page(400) && !t.ahead.busy());
    }
}
