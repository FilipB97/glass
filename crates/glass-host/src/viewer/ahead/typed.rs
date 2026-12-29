//! Letters before the other computer has answered.
//!
//! After a key, what changed has the caret at its right end: that's found first. From then on each key moves it,
//! and what's between where it was and where it is now is what that key draws. The next time it's drawn at once, at
//! the caret, and taken away again when a picture has it (or when none does in time).
//!
//! Letters are kept by the place they were learned in. Those of another place aren't used until two of them have
//! shown up as themselves where the caret is now; then they're this one's too. So where dots are shown for letters
//! none is ever drawn: there it learns dots, and they vouch for nothing but dots. Anything that may have moved the
//! caret makes it a new place.
//!
//! What a letter looks like is only taken from a picture that can't be of another key: one key was old enough to be
//! in it (none is younger than the way there and back), and those before it are known to be answered. A wrong
//! letter is worse than a late one.

use super::{Colour, Ms, Out, Pic};

/// Keys kept that weren't seen yet.
const KEYS: usize = 64;
const LETTERS: usize = 400;
const LINE: usize = 512;
const TILE: usize = 16;
const PIECES: usize = 24;
const PLACES: usize = 16;
/// Of 255: another colour.
const OTHER: i32 = 34;
/// So many letters of another place have to look the same here.
const SURE: i32 = 2;

/// What a key does.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Does {
    /// Writes something: a number for which key, with what held.
    Writes(u32),
    /// Takes the last letter off.
    Back,
    /// Anything else that may move the caret.
    Away,
}

#[derive(Clone, Copy)]
struct Key {
    /// `None`: takes the last one off.
    label: Option<u32>,
    at: Ms,
}

#[derive(Clone, Copy)]
struct Caret {
    x: usize,
    y: usize,
    w: usize,
    h: usize,
    colour: Colour,
}

impl Caret {
    /// How far letters go over it, and under it.
    fn above(&self) -> usize {
        (self.h / 8).min(self.y)
    }
}

struct Letter {
    label: u32,
    w: usize,
    h: usize,
    /// The height of the caret beside it.
    line: usize,
    px: Vec<Colour>,
    ground: Colour,
    /// How much of it isn't ground.
    ink: f64,
    place: u32,
    used: Ms,
    /// So often did it look different, one after the other.
    wrong: u32,
}

#[derive(PartialEq, Clone, Copy)]
enum Look {
    Same,
    /// A space tells nothing.
    Nothing,
    Different,
}

#[derive(Default)]
pub struct Typed {
    /// Sent, not seen.
    keys: Vec<Key>,
    /// The caret, once its place is known.
    caret: Option<Caret>,
    caret_seen: Ms,
    last: Option<Ms>,
    /// Where each letter written here begins, and the last of them.
    began: Vec<usize>,
    latest: Option<u32>,
    letters: Vec<Letter>,
    /// This one, of all there were.
    place: u32,
    /// So many letters of that place looked the same here.
    others: Vec<(u32, i32)>,
    delay: Option<Ms>,
    /// There and back: no key is answered sooner.
    pub way: Ms,
    /// The keys before the first one waiting are known to be answered.
    clear: bool,
    /// The last one a picture was taken to have.
    answered: Option<Key>,
    /// As `ahead` said last.
    drawn: usize,
}

fn differ(a: u8, b: u8) -> i32 {
    a.abs_diff(b) as i32
}

fn other(a: Colour, b: Colour, much: i32) -> bool {
    differ(a[0], b[0]) > much || differ(a[2], b[2]) > (much + 10) / 2 || differ(a[1], b[1]) > (much + 20) / 2
}

/// A column with nothing on it.
fn empty(p: &Pic, x: usize, y: usize, h: usize, ground: Colour) -> bool {
    (y..y + h).all(|y| !other(p.at(x, y), ground, 14))
}

/// What's behind the letters: the colour right of the caret.
fn ground_of(p: &Pic, c: &Caret) -> Option<Colour> {
    let x = c.x + c.w + c.h / 6 + 2;
    if x + 2 >= p.w || c.y + c.h > p.h {
        return None;
    }
    let ground = p.at(x, c.y + c.h / 2);
    (empty(p, x, c.y, c.h, ground) && empty(p, x + 2, c.y, c.h, ground)).then_some(ground)
}

/// Whether the caret is at `x`, `w` wide. (One a pixel wide may be spread over two, and paler.)
fn is_caret(p: &Pic, c: &Caret, x: i32, w: usize, ground: Colour) -> bool {
    if x < 0 || w < 1 || x as usize + w > p.w {
        return false;
    }
    let full = c.colour[0] as i32 - ground[0] as i32;
    (x as usize..x as usize + w).all(|x| {
        let same = (c.y..c.y + c.h).filter(|&y| {
            let d = p.luma(x, y) as i32 - ground[0] as i32;
            if full > 0 { d * 10 >= full * 4 } else { d * 10 <= full * 4 }
        });
        same.count() * 10 >= c.h * 8
    })
}

/// Where it is on its line now: it's the last thing there. `None`: not to be seen (they blink).
fn on_line(p: &Pic, was: &Pic, c: &Caret) -> Option<usize> {
    let ground = ground_of(was, c)?;
    let mut end = c.x + c.w;
    let most = (end + c.h * 8).min(p.w);
    while end < most && empty(was, end, c.y, c.h, ground) {
        end += 1;
    }
    let (mut x, least) = (end as i32 - 1, c.x as i32 - c.h as i32 * 8);
    while x >= 0 && x > least && empty(p, x as usize, c.y, c.h, ground) {
        x -= 1;
    }
    // Its edge may be a pixel off, when it was squeezed. And a block as wide as a letter is a pixel wider in one
    // place than in another.
    let widths = [c.w, c.w - 1, c.w + 1];
    widths[..if c.w >= 5 { 3 } else { 1 }].iter().find_map(|&w| [1, 0, -1].iter().map(|k| x - w as i32 + 1 + k).find(|&x| is_caret(p, c, x, w, ground))).map(|x| x as usize)
}

/// A line straight down, in one colour, with nothing right of it.
fn upright(p: &Pic, x: usize, y0: usize, y1: usize) -> Option<Caret> {
    let (mut h, mut from, mut y) = (0, 0, y0);
    while y < y1 {
        let k = p.at(x, y);
        let end = (y + 1..y1).find(|&y| other(p.at(x, y), k, 26)).unwrap_or(y1);
        if end - y > h && other(k, p.at(if x + 4 < p.w { x + 4 } else { x }, (y + end) / 2), OTHER) {
            (h, from) = (end - y, y);
        }
        y = end;
    }
    if h < 9 || h * 10 < (y1 - y0) * 5 {
        return None;
    }
    let mut c = Caret { x, y: from, w: 1, h, colour: p.at(x, from + h / 2) };
    while c.x > 0 && c.w < h && (from..from + h).filter(|&y| !other(p.at(c.x - 1, y), c.colour, 40)).count() * 10 >= h * 9 {
        c.x -= 1;
        c.w += 1;
    }
    let ground = ground_of(p, &c)?;
    let thin_or_block = c.w * 5 <= h || (c.w * 10 >= h * 3 && c.w * 10 <= h * 8);
    (thin_or_block && differ(c.colour[0], ground[0]) > OTHER).then_some(c)
}

/// In what changed since the picture before.
fn find_caret(p: &Pic, was: &Pic) -> Option<Caret> {
    let (tw, th) = (p.w.div_ceil(TILE), p.h.div_ceil(TILE));
    let mut tiles = vec![false; tw * th];
    for y in 0..p.h {
        let row = &mut tiles[y / TILE * tw..][..tw];
        for ((a, b), t) in p.row(y).chunks(TILE).zip(was.row(y).chunks(TILE)).zip(row) {
            // (Without stopping at the first one: it's faster so.)
            *t |= a.iter().zip(b).fold(false, |any, (a, b)| any | (a.abs_diff(*b) > 40));
        }
    }
    let mut best: Option<Caret> = None;
    let mut pieces = 0;
    for i in 0..tiles.len() {
        if !tiles[i] {
            continue;
        }
        pieces += 1;
        if pieces > PIECES {
            break;
        }
        let (mut x0, mut x1, mut y0, mut y1) = (i % tw, i % tw, i / tw, i / tw);
        let mut list = vec![i];
        tiles[i] = false;
        while let Some(k) = list.pop() {
            let (x, y) = (k % tw, k / tw);
            (x0, x1, y0, y1) = (x0.min(x), x1.max(x), y0.min(y), y1.max(y));
            for v in y.saturating_sub(1)..=(y + 1).min(th - 1) {
                for u in x.saturating_sub(2)..=(x + 2).min(tw - 1) {
                    if std::mem::take(&mut tiles[v * tw + u]) {
                        list.push(v * tw + u);
                    }
                }
            }
        }
        // To the pixel.
        let (mut l, mut r, mut top, mut low) = (p.w, 0, p.h, 0);
        for y in y0 * TILE..((y1 + 1) * TILE).min(p.h) {
            for x in x0 * TILE..((x1 + 1) * TILE).min(p.w) {
                if differ(p.luma(x, y), was.luma(x, y)) > 24 {
                    (l, r, top, low) = (l.min(x), r.max(x), top.min(y), y);
                }
            }
        }
        if !(8..=100).contains(&(low as i32 - top as i32)) {
            continue;
        }
        if let Some(c) = (l..=r).rev().find_map(|x| upright(p, x, top, low + 1))
            && best.is_none_or(|b| c.h > b.h)
        {
            best = Some(c);
        }
    }
    best
}

/// Whether that's what is at `x`, `w` wide on the caret's line. (A letter isn't always at the same part of a pixel:
/// both are softened across.)
fn compare(p: &Pic, c: &Caret, l: &Letter, x: usize, w: usize) -> Look {
    let y = c.y - c.above();
    if w.abs_diff(l.w) > 2 || y + l.h > p.h || x + w > p.w {
        return Look::Different;
    }
    if l.ink < (l.w * l.h) as f64 * 5. {
        return if empty(p, x + (w > 4) as usize, y, l.h, l.ground) { Look::Nothing } else { Look::Different };
    }
    let mut best = f64::MAX;
    for x in (x as i32 - 1).max(0) as usize..=x + 1 {
        if x + l.w > p.w {
            continue;
        }
        let mut sum = 0;
        for (v, b) in l.px.chunks_exact(l.w).enumerate() {
            let a = &p.row(y + v)[x..x + l.w];
            let d = |u: usize| a[u] as i32 - b[u][0] as i32;
            let (mut was, mut is) = (0, d(0));
            for u in 0..l.w {
                let next = if u + 1 < l.w { d(u + 1) } else { 0 };
                sum += (was + 2 * is + next).abs();
                (was, is) = (is, next);
            }
        }
        best = best.min(sum as f64 / 4.);
    }
    if best < l.ink * 0.4 {
        Look::Same
    } else if best < l.ink * 0.6 {
        Look::Nothing
    } else {
        Look::Different
    }
}

impl Letter {
    fn keep(&mut self, p: &Pic, x: usize, y: usize, ground: Colour) {
        self.px.clear();
        for v in y..y + self.h {
            self.px.extend((x..x + self.w).map(|x| p.at(x, v)));
        }
        self.ground = ground;
        self.ink = self.px.iter().map(|c| differ(c[0], ground[0]) as f64).sum();
    }
}

impl Typed {
    /// Whether it changes by itself, with nothing sent and no picture.
    pub fn busy(&self) -> bool {
        !self.keys.is_empty()
    }

    fn new_place(&mut self) {
        self.place += 1;
        self.began.clear();
        self.latest = None;
        self.others.clear();
    }

    fn elsewhere(&mut self) {
        self.keys.clear();
        self.caret = None;
        self.new_place();
    }

    pub fn key(&mut self, does: Does, now: Ms) {
        let since = self.last.map_or(f64::MAX, |t| now - t);
        if since > self.delay.map_or(250., |d| (d * 2.5).max(250.)) {
            self.clear = true;
            self.keys.clear();
        }
        if does == Does::Away || since > 10_000. || self.keys.len() == KEYS {
            self.elsewhere();
        }
        self.last = Some(now);
        match does {
            Does::Away => {}
            Does::Back => self.keys.push(Key { label: None, at: now }),
            Does::Writes(label) => self.keys.push(Key { label: Some(label), at: now }),
        }
    }

    // ---- What keys look like ----

    fn find(&self, label: u32) -> Option<usize> {
        self.letters.iter().position(|l| l.label == label && l.place == self.place)
    }

    fn letter(&self, label: u32) -> Option<&Letter> {
        self.find(label).map(|i| &self.letters[i])
    }

    /// Keeps what's between `x` and `x + w` on the caret's line as what `label` draws.
    fn learn(&mut self, p: &Pic, c: &Caret, label: u32, x: usize, w: usize) {
        let (up, h) = (c.above(), c.h + c.h / 8 * 2);
        if w < 1 || x + w > p.w || up != c.h / 8 || c.y - up + h > p.h {
            return;
        }
        let Some(ground) = ground_of(p, c) else { return };
        let used = self.last.unwrap_or(0.);
        let i = self.find(label).unwrap_or_else(|| {
            if self.letters.len() == LETTERS
                && let Some(old) = (0..LETTERS).min_by(|&a, &b| self.letters[a].used.total_cmp(&self.letters[b].used))
            {
                self.letters.swap_remove(old);
            }
            self.letters.push(Letter { label, w, h, line: c.h, px: Vec::new(), ground, ink: 0., place: self.place, used, wrong: 0 });
            self.letters.len() - 1
        });
        let l = &mut self.letters[i];
        (l.w, l.h, l.line, l.used, l.wrong) = (w, h, c.h, used, 0);
        l.keep(p, x, c.y - up, ground);
    }

    /// The last one, in a later picture.
    fn sharper(&mut self, p: &Pic, c: &Caret) {
        let (Some(i), Some(&x)) = (self.latest.and_then(|l| self.find(l)), self.began.last()) else { return };
        let (l, y) = (&mut self.letters[i], c.y - c.above());
        if x + l.w == c.x
            && y + l.h <= p.h
            && let Some(ground) = ground_of(p, c)
        {
            l.keep(p, x, y, ground);
        }
    }

    // ---- A picture came ----

    fn drop_keys(&mut self, n: usize, now: Ms) {
        let Some(last) = self.keys.drain(..n).next_back() else { return };
        let took = now - last.at;
        self.delay = Some(self.delay.map_or(took, |usual| usual + (took - usual) * 0.2));
        self.answered = Some(last);
    }

    /// How many keys are old enough to be in a picture.
    fn old(&self, now: Ms) -> usize {
        self.keys.iter().take_while(|k| now - k.at >= self.way).count()
    }

    /// Which of the first `n` it's of: up to the one that was sent as long ago as they take.
    fn due(&self, n: usize, now: Ms) -> usize {
        let Some(usual) = self.delay else { return n };
        let off = |i: usize| (now - self.keys[i].at - usual).abs();
        (1..n).fold(0, |best, i| if off(i) <= off(best) { i } else { best }) + 1
    }

    /// Where this one was learned, was it the same?
    fn vouch(&mut self, p: &Pic, c: &Caret, letter: usize, x: usize, w: usize) {
        let l = &self.letters[letter];
        let from = l.place;
        let look = if l.line.abs_diff(c.h) > 1 { Look::Different } else { compare(p, c, l, x, w) };
        let i = match self.others.iter().position(|o| o.0 == from) {
            Some(i) => i,
            None if self.others.len() == PLACES => return,
            None => {
                self.others.push((from, 0));
                self.others.len() - 1
            }
        };
        let same = &mut self.others[i].1;
        match look {
            Look::Different => *same = -100,
            Look::Same => *same += 1,
            Look::Nothing => {}
        }
        if look != Look::Same || *same < SURE {
            return;
        }
        for i in (0..self.letters.len()).rev() {
            if self.letters[i].place != from {
                continue;
            }
            if self.find(self.letters[i].label).is_some() {
                self.letters.swap_remove(i);
            } else {
                self.letters[i].place = self.place;
            }
        }
    }

    /// A key did this here: from `x`, `w` wide. `sure`: it can't have been another.
    fn echoed(&mut self, p: &Pic, c: &Caret, label: u32, x: usize, w: usize, mut sure: bool) {
        let mut i = 0;
        while self.find(label).is_none() && i < self.letters.len() {
            if self.letters[i].label == label && self.letters[i].place != self.place {
                self.vouch(p, c, i, x, w);
            }
            i += 1;
        }
        let found = self.find(label);
        let look = found.map_or(Look::Nothing, |i| compare(p, c, &self.letters[i], x, w));
        match look {
            Look::Same => self.clear = true,
            Look::Different => (self.clear, sure) = (false, false),
            Look::Nothing => {}
        }
        if look == Look::Different
            && let Some(i) = found
        {
            // (It may have another look here now, after all.)
            self.letters[i].wrong += 1;
            if self.letters[i].wrong == 3 {
                self.letters.swap_remove(i);
            }
        } else if look == Look::Same || sure {
            self.learn(p, c, label, x, w);
        }
        if self.began.len() == LINE {
            self.began.clear();
        }
        self.began.push(x);
        self.latest = (look == Look::Same || sure).then_some(label);
    }

    /// What it did is a key's that an earlier picture was taken to have already.
    fn late(&mut self, mut c: Caret, x: usize, now: Ms) {
        let by = x as i32 - c.x as i32;
        let since = self.answered.map_or(f64::MAX, |k| now - k.at);
        if by > c.h as i32 * 2 || by < -(c.h as i32) || since > 600. {
            return self.elsewhere();
        }
        self.delay = self.delay.map(|d| d + (since - d) * 0.4);
        c.x = x;
        self.caret = Some(c);
        self.began.clear();
        self.latest = None;
        self.clear = true;
    }

    /// The caret is at `x` now: which keys did that?
    fn moved(&mut self, p: &Pic, c: Caret, x: usize, now: Ms) {
        let n = self.old(now);
        let from = c.x;
        if n == 0 {
            return self.late(c, x, now);
        }
        if !self.clear
            && x > from
            && let Some(label) = self.answered.and_then(|k| k.label)
            && let Some(l) = self.letter(label)
            && self.keys[0].label != Some(label)
        {
            let next = self.keys[0].label.and_then(|m| self.letter(m));
            let is = |l: &Letter| compare(p, &c, l, from, x - from) == Look::Same;
            if is(l) && !next.is_some_and(is) {
                return self.late(c, x, now);
            }
        }
        // As far as they're known, where would the caret be after each?
        let (mut at, mut began, mut best, mut off) = (from, self.began.clone(), 0, 3);
        for k in 0..n {
            match self.keys[k].label {
                None => {
                    let Some(b) = began.pop() else { break };
                    at = b;
                }
                Some(label) => {
                    let Some(l) = self.letter(label).filter(|_| began.len() < LINE) else { break };
                    let taken_off = k + 1 < n && self.keys[k + 1].label.is_none();
                    if compare(p, &c, l, at, l.w) == Look::Different && !taken_off {
                        break;
                    }
                    began.push(at);
                    at += l.w;
                }
            }
            if at.abs_diff(x) < off {
                (off, best) = (at.abs_diff(x), k + 1);
            }
        }
        let c = Caret { x, ..c };
        self.caret = Some(c);
        if best > 0 {
            let sure = self.clear && n == 1;
            if n > 1 {
                self.clear = false;
            }
            let mut from = from;
            for i in 0..best {
                let Some(label) = self.keys[i].label else {
                    from = self.began.pop().unwrap_or(from);
                    continue;
                };
                let w = if i == best - 1 { x.saturating_sub(from) } else { self.letter(label).map_or(0, |l| l.w) };
                if w > 0 {
                    self.echoed(p, &c, label, from, w, sure);
                }
                from += w;
            }
            return self.drop_keys(best, now);
        }
        // One of them is new, or looks another way here.
        let k = self.due(n, now);
        let (left, h) = (x as i32 - from as i32, c.h as i32);
        let back = self.keys[..k].iter().any(|k| k.label.is_none());
        if left > k as i32 * h * 3 / 2 || (left < 1 && (!back || left < -(k as i32) * h)) {
            return self.elsewhere();
        }
        if n > 1 {
            self.clear = false;
        }
        match self.keys[0].label {
            Some(label) if k == 1 && left <= h => self.echoed(p, &c, label, from, left as usize, self.clear),
            _ => {
                // Can't be told: it goes on from here.
                self.began.clear();
                self.latest = None;
            }
        }
        self.drop_keys(k, now);
    }

    /// A picture came, and `was` is the one before it.
    pub fn seen(&mut self, p: &Pic, was: &Pic, now: Ms) {
        if was.w != p.w || was.h != p.h || self.last.is_none_or(|t| now - t > 1500.) {
            return;
        }
        if self.caret.is_some_and(|c| c.y + c.h > p.h) {
            self.elsewhere();
        }
        if let Some(c) = self.caret {
            if let Some(x) = on_line(p, was, &c) {
                self.caret_seen = now;
                if x.abs_diff(c.x) > 1 {
                    self.moved(p, c, x, now);
                } else {
                    // It's sharper now than in its first picture.
                    self.sharper(p, &c);
                }
                return;
            }
            // On another line, perhaps, or gone for a blink.
            if self.keys.is_empty() {
                return;
            }
            let Some(found) = find_caret(p, was) else { return };
            if found.y.abs_diff(c.y) <= 1 && found.h.abs_diff(c.h) <= 1 && found.x.abs_diff(c.x) < c.h * 6 {
                self.caret_seen = now;
                if found.x.abs_diff(c.x) > 1 {
                    self.moved(p, c, found.x, now);
                }
                return;
            }
            self.new_place();
            self.caret = Some(found);
        } else {
            if self.keys.is_empty() {
                return;
            }
            let Some(found) = find_caret(p, was) else { return };
            self.caret = Some(found);
        }
        self.caret_seen = now;
        self.began.clear();
        self.latest = None;
        let n = self.old(now);
        if n > 1 {
            self.clear = false;
        }
        if n > 0 {
            self.drop_keys(self.due(n, now), now);
        }
    }

    // ---- What to show now ----

    /// How many keys are to be drawn into the newest picture, now.
    pub fn ahead(&mut self, p: &Pic, now: Ms) -> usize {
        self.drawn = 0;
        let Some(first) = self.keys.first() else { return 0 };
        if now - first.at > self.delay.map_or(400., |d| (d * 2.).max(d + 120.)) {
            self.elsewhere();
            return 0;
        }
        let Some(c) = self.caret.filter(|_| now - self.caret_seen <= 1200.) else { return 0 };
        let Some(ground) = ground_of(p, &c) else { return 0 };
        let from = c.x + c.w;
        let far = (from + c.h * 12).min(p.w);
        let free_to = (from..far).find(|&x| !empty(p, x, c.y, c.h, ground)).unwrap_or(far);
        let (mut x, mut began) = (c.x, self.began.clone());
        for (k, key) in self.keys.iter().enumerate() {
            match key.label {
                None => {
                    let Some(b) = began.pop() else { break };
                    x = b;
                }
                Some(label) => {
                    let Some(l) = self.letter(label) else { break };
                    if other(l.ground, ground, 12) || began.len() == LINE || x + l.w + c.w + c.h / 2 > free_to {
                        break;
                    }
                    began.push(x);
                    x += l.w;
                }
            }
            self.drawn = k + 1;
        }
        self.drawn
    }

    pub fn draw(&self, p: &Pic, out: &mut Out) {
        let Some(c) = self.caret.filter(|_| self.drawn > 0) else { return };
        let Some(ground) = ground_of(p, &c) else { return };
        let (top, low) = (c.y - c.above(), (c.y + c.h + c.above()).min(p.h));
        let (mut x, mut began) = (c.x, self.began.clone());
        out.fill(x, x + c.w, c.y, c.y + c.h, ground); // the caret goes from here
        for key in &self.keys[..self.drawn] {
            match key.label {
                None => {
                    let to = began.pop().unwrap_or(x);
                    out.fill(to, x, top, low, ground);
                    x = to;
                }
                Some(label) => {
                    let Some(l) = self.letter(label) else { break };
                    out.put(x, top, l.w, &l.px);
                    began.push(x);
                    x += l.w;
                }
            }
        }
        out.fill(x, x + c.w, c.y, c.y + c.h, c.colour);
    }

    /// Where that is: left, top, right, bottom.
    pub fn part(&self) -> [usize; 4] {
        let Some(c) = self.caret else { return [0; 4] };
        // How many of the letters there are left when most are taken off.
        let (mut left, mut least) = (self.began.len() as i32, self.began.len() as i32);
        for k in &self.keys[..self.drawn] {
            left += if k.label.is_some() { 1 } else { -1 };
            least = least.min(left);
        }
        let from = self.began.get(least.max(0) as usize).map_or(c.x, |x| c.x.min(*x));
        // (To where the letters can go: as far as `ahead` looks.)
        [from, c.y - c.above(), c.x + c.w + c.h * 12, c.y + c.h + c.above()]
    }
}
