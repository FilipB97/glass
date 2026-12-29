//! Scrolling and typing, shown before the other computer has answered: what scrolls is moved already (`roll`), and
//! letters are there already (`typed`), in the newest picture. Both know nothing but the pictures that come and
//! what was sent: which part moves, and what a key looks like, they learn from what earlier ones did. Nothing is
//! kept but in memory, and a key's look is learned anew in each place, so a password's letters are dots here too.

pub mod buffer;
mod roll;
mod typed;

use std::time::Instant;

use glass_proto::{InputEvent, MAX_STREAMS};

use super::decode::Picture;
use super::keys;
use buffer::Copies;
use roll::Roll;
use typed::{Does, Typed};

/// Milliseconds since this began.
type Ms = f64;

/// Luma, and the two of the colour (BT.709's Cb and Cr).
type Colour = [u8; 3];

/// A picture as the decoder gives it, in two planes.
pub struct Pic<'a> {
    pub w: usize,
    pub h: usize,
    y: &'a [u8],
    y_stride: usize,
    uv: &'a [u8],
    uv_stride: usize,
    /// Its colour is as large as it is (4:4:4), not half as wide and high (4:2:0).
    full: bool,
}

impl Pic<'_> {
    /// The luma of a row.
    fn row(&self, y: usize) -> &[u8] {
        &self.y[y * self.y_stride..][..self.w]
    }

    fn luma(&self, x: usize, y: usize) -> u8 {
        self.row(y)[x]
    }

    fn at(&self, x: usize, y: usize) -> Colour {
        let (cx, cy) = if self.full { (x, y) } else { (x / 2, y / 2) };
        let uv = &self.uv[cy * self.uv_stride + cx * 2..][..2];
        [self.luma(x, y), uv[0], uv[1]]
    }
}

/// One to draw in.
pub struct Out<'a> {
    w: usize,
    h: usize,
    y: &'a mut [u8],
    y_stride: usize,
    uv: &'a mut [u8],
    uv_stride: usize,
    /// As the picture it's a copy of.
    full: bool,
}

impl Out<'_> {
    /// Row `from` of `p` to row `to`, between `x0` and `x1` (even).
    fn copy(&mut self, p: &Pic, from: usize, to: usize, x0: usize, x1: usize) {
        self.y[to * self.y_stride..][x0..x1].copy_from_slice(&p.row(from)[x0..x1]);
        if self.full {
            self.uv[to * self.uv_stride..][x0 * 2..x1 * 2].copy_from_slice(&p.uv[from * p.uv_stride..][x0 * 2..x1 * 2]);
        } else if to.is_multiple_of(2) {
            // A row of colour is two of the picture: by an odd distance it's between two.
            let last = (p.h - 1) / 2;
            let row = |y: usize| &p.uv[y.min(last) * p.uv_stride..][x0..x1];
            let out = &mut self.uv[to / 2 * self.uv_stride..][x0..x1];
            if from.is_multiple_of(2) {
                out.copy_from_slice(row(from / 2));
            } else {
                for ((o, a), b) in out.iter_mut().zip(row(from / 2)).zip(row(from / 2 + 1)) {
                    *o = ((*a as u16 + *b as u16) / 2) as u8;
                }
            }
        }
    }

    fn fill(&mut self, x0: usize, x1: usize, y0: usize, y1: usize, c: Colour) {
        let (x1, y1) = (x1.min(self.w), y1.min(self.h));
        for y in y0..y1 {
            if x0 < x1 {
                self.y[y * self.y_stride..][x0..x1].fill(c[0]);
            }
            for x in x0..x1 {
                self.colour(x, y, c);
            }
        }
    }

    /// `px`, `w` to a row, at `x`, `y`.
    fn put(&mut self, x: usize, y: usize, w: usize, px: &[Colour]) {
        let (wide, high) = (self.w.saturating_sub(x), self.h.saturating_sub(y));
        for (v, row) in px.chunks_exact(w).enumerate().take(high) {
            for (u, c) in row.iter().enumerate().take(wide) {
                self.y[(y + v) * self.y_stride + x + u] = c[0];
                self.colour(x + u, y + v, *c);
            }
        }
    }

    /// The colour there. (Of four pixels that share one, it's the first's.)
    fn colour(&mut self, x: usize, y: usize, c: Colour) {
        let at = match self.full {
            true => y * self.uv_stride + x * 2,
            false if y.is_multiple_of(2) && x.is_multiple_of(2) => y / 2 * self.uv_stride + x,
            false => return,
        };
        self.uv[at..][..2].copy_from_slice(&c[1..]);
    }
}

/// The keys held that change what others write.
#[derive(Default)]
struct Held {
    shift: bool,
    option: bool,
    command: bool,
    control: bool,
    caps: bool,
}

impl Held {
    fn hold(&mut self, keycode: u16, on: bool) -> bool {
        match keycode {
            keys::SHIFT | keys::RIGHT_SHIFT => self.shift = on,
            keys::OPTION | keys::RIGHT_OPTION => self.option = on,
            keys::COMMAND | keys::RIGHT_COMMAND => self.command = on,
            keys::CONTROL | keys::RIGHT_CONTROL => self.control = on,
            keys::CAPS_LOCK => self.caps = on,
            keys::FUNCTION => {}
            _ => return false,
        }
        true
    }

    /// A key went down there. `None`: it does nothing by itself.
    fn down(&mut self, keycode: u16) -> Option<Does> {
        const DELETE: u16 = 0x33;
        /// Letters, digits, signs and the space; the keypad's too. Not Return (0x24) or Tab (0x30).
        fn writes(k: u16) -> bool {
            matches!(k, 0..=0x23 | 0x25..=0x2f | 0x31 | 0x32 | 0x41 | 0x43 | 0x45 | 0x4b | 0x4e | 0x51..=0x59 | 0x5b | 0x5c)
        }
        if self.hold(keycode, true) {
            return None;
        }
        if self.zooms() {
            return Some(Does::Away);
        }
        if keycode == DELETE && !self.option {
            return Some(Does::Back);
        }
        if !writes(keycode) {
            return Some(Does::Away);
        }
        Some(Does::Writes(keycode as u32 | (self.shift as u32) << 8 | (self.option as u32) << 9 | (self.caps as u32) << 10))
    }

    /// ⌘ or ⌃ with a scroll makes it larger, mostly.
    fn zooms(&self) -> bool {
        self.command || self.control
    }
}

/// A picture with something drawn ahead.
struct Shown {
    /// How far it's scrolled, how many keys are in it, and of which picture it is.
    of: (i32, usize, u64),
    picture: Picture,
    part: [f32; 4],
}

/// One display's.
#[derive(Default)]
struct One {
    roll: Roll,
    typed: Typed,
    newest: Option<(u64, Picture)>,
    /// Something was sent.
    last: Option<Ms>,
    shown: Option<Shown>,
    copies: Copies,
}

pub struct Ahead {
    began: Instant,
    on: bool,
    streams: [One; MAX_STREAMS],
    held: Held,
    /// Where the pointer is there (0..1), and whether it's moved by how far only (games).
    pointer: (usize, f32, f32),
    relative: bool,
    /// Which stream has what's typed: where it was clicked last.
    typing: usize,
}

impl Default for Ahead {
    fn default() -> Self {
        Self { began: Instant::now(), on: false, streams: Default::default(), held: Held::default(), pointer: (0, 0., 0.), relative: false, typing: 0 }
    }
}

impl Ahead {
    /// Off, what was learned is forgotten.
    pub fn set(&mut self, on: bool) {
        self.on = on;
        if !on {
            self.streams = Default::default();
        }
    }

    fn now(&self) -> Ms {
        self.began.elapsed().as_secs_f64() * 1000.
    }

    /// This goes to the other computer now; its display's height is `high`, in its points. Whether there may be
    /// something to draw.
    pub fn sent(&mut self, ev: &InputEvent, high: impl Fn(usize) -> f64) -> bool {
        self.sent_at(ev, high, self.now())
    }

    fn sent_at(&mut self, ev: &InputEvent, high: impl Fn(usize) -> f64, now: Ms) -> bool {
        match *ev {
            InputEvent::MouseMove { x, y, stream } => (self.pointer, self.relative) = ((stream as usize, x, y), false),
            InputEvent::MouseMoveBy { .. } => self.relative = true,
            InputEvent::MouseDown { .. } => {
                self.typing = self.pointer.0;
                self.key(Does::Away, now);
            }
            InputEvent::Scroll { dy, .. } if self.on && !self.relative && !self.held.zooms() => return self.scroll(dy as f64, high, now),
            InputEvent::KeyDown { keycode } => {
                if let Some(does) = self.held.down(keycode) {
                    return self.key(does, now);
                }
            }
            InputEvent::KeyUp { keycode } => {
                self.held.hold(keycode, false);
            }
            // Characters that go as they are.
            InputEvent::Text { len, bytes, .. } => {
                for c in str::from_utf8(&bytes[..(len as usize).min(bytes.len())]).unwrap_or_default().chars() {
                    self.key(Does::Writes(0x10000 + c as u32), now);
                }
                return self.on;
            }
            _ => {}
        }
        false
    }

    fn scroll(&mut self, dy: f64, high: impl Fn(usize) -> f64, now: Ms) -> bool {
        let (stream, x, y) = self.pointer;
        let high = high(stream);
        let Some(one) = self.streams.get_mut(stream).filter(|_| high > 0.) else { return false };
        let Some((w, h)) = one.newest.as_ref().map(|(_, p)| p.size()) else { return false };
        one.last = Some(now);
        one.roll.scrolled(x as f64 * w as f64, y as f64 * h as f64, dy / high * h as f64, now);
        true
    }

    fn key(&mut self, does: Does, now: Ms) -> bool {
        let Some(one) = self.streams.get_mut(self.typing).filter(|_| self.on) else { return false };
        one.last = Some(now);
        one.typed.key(does, now);
        true
    }

    /// What to show of this stream's newest picture now (`number`: none comes twice), and what part of it (0..1:
    /// left, top, right, bottom) isn't as it came. `None`: the picture itself. `way`: there and back at least.
    pub fn show(&mut self, stream: usize, number: u64, picture: &Picture, way: Ms) -> Option<(Picture, [f32; 4])> {
        self.show_at(stream, number, picture, way, self.now())
    }

    fn show_at(&mut self, stream: usize, number: u64, picture: &Picture, way: Ms, now: Ms) -> Option<(Picture, [f32; 4])> {
        let one = self.streams.get_mut(stream).filter(|_| self.on)?;
        one.typed.way = way;
        if one.newest.as_ref().is_none_or(|(n, _)| *n != number) {
            let before = one.newest.replace((number, picture.clone()));
            // (Nothing was sent for a while: nothing to learn from it.)
            if before.is_none() || one.last.is_some_and(|t| now - t < 2000.) {
                picture.read(|p| {
                    one.roll.seen(p, number, now);
                    if let (Some((_, before)), Some(_)) = (&before, one.last) {
                        before.read(|was| one.typed.seen(p, was, now));
                    }
                });
            }
        }
        if !one.roll.busy() && !one.typed.busy() {
            one.shown = None;
            return None;
        }
        let (off, typed) = picture.read(|p| (one.roll.ahead(p, number, now), one.typed.ahead(p, now)))?;
        // (What's typed in a page on its way elsewhere is nowhere to be drawn.)
        let of = (off, if off == 0 { typed } else { 0 }, number);
        if of.0 == 0 && of.1 == 0 {
            one.shown = None;
            return None;
        }
        if one.shown.as_ref().is_none_or(|s| s.of != of) {
            let (roll, typed) = (&one.roll, &one.typed);
            one.shown = one.copies.copy(picture, |p, out| if off != 0 { roll.draw(p, off, out) } else { typed.draw(p, out) }).map(|copy| {
                let [l, t, r, b] = if off != 0 { roll.part() } else { typed.part() };
                let (w, h) = picture.size();
                Shown { of, picture: copy, part: [l as f32 / w as f32, t as f32 / h as f32, r as f32 / w as f32, b as f32 / h as f32] }
            });
        }
        one.shown.as_ref().map(|s| (s.picture.clone(), s.part))
    }

    /// Whether what `show` says may change with nothing sent and no picture.
    pub fn busy(&self) -> bool {
        self.on && self.streams.iter().any(|o| o.shown.is_some() || o.roll.busy() || o.typed.busy())
    }
}

#[cfg(test)]
mod tests;
