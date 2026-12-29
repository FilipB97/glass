//! Scrolling before the other computer has answered.
//!
//! Each picture is compared with the one before it, as means of a few pixels along a row. Where it changed, the
//! distance that explains most of the change is how far the page went, looked for among the sums of what was sent
//! and hasn't been seen yet. What moved by it is the part that scrolls; what stayed though its surroundings moved
//! (a header, a box to write in) lies over it. From then on that part is drawn as far ahead as what's still on its
//! way says. Whatever the other computer doesn't follow (the end of a page) goes back.

use super::{Colour, Ms, Out, Pic};

const PLACES: usize = 4;
/// Scrolls kept that weren't seen yet.
const SENT: usize = 512;
/// Changed blocks looked at to find how far it went.
const SAMPLES: usize = 1536;
/// Of `Place::calm`: a page has something else to show by then, mostly.
const CALM: u8 = 36;
/// Of 255: more than what an encoder does to a still picture.
const CHANGED: i32 = 8;
/// A tile, in blocks and rows.
const TILE_X: usize = 8;
const TILE_Y: usize = 16;
/// Pictures are looked at for this long after a scroll.
const AWAKE: Ms = 1500.;

#[derive(Clone, Copy)]
struct Step {
    at: Ms,
    dy: f64,
}

/// Something that scrolls. Its places are in blocks and rows.
#[derive(Default)]
struct Place {
    known: bool,
    sure: bool,
    /// Up and down: it's known where it ends, it's there now, and where that is.
    ends: [bool; 2],
    stuck: [bool; 2],
    end: [f64; 2],
    /// How far it has gone.
    at: f64,
    x0: usize,
    x1: usize,
    y0: usize,
    y1: usize,
    /// For each block of each row: moved (more than 0) or stayed (less) when the rest did.
    moves: Vec<i8>,
    /// What lies over it.
    over: Vec<bool>,
    /// For how far (in 2 rows) it was the same, while the rest moved.
    calm: Vec<u8>,
    /// It goes by so many rows at a time (0: it doesn't), seen so often.
    by: i32,
    times: u32,
    used: Ms,
}

impl Place {
    fn has(&self, x: usize, y: usize) -> bool {
        self.known && (self.x0..self.x1).contains(&x) && (self.y0..self.y1).contains(&y)
    }

    /// A terminal goes by whole lines, whatever it's told.
    fn line(&self) -> i32 {
        if self.times >= 4 { self.by } else { 0 }
    }

    fn went(&mut self, by: i32) {
        let (mut a, mut b) = (self.by, by.abs());
        while b != 0 {
            (a, b) = (b, a % b);
        }
        if a < 8 {
            a = 0;
            self.times = 0;
        }
        self.by = a;
        self.times += 1;
    }
}

/// The newest picture and the one before it, in blocks, and where the pointer is.
struct Sight<'a> {
    block: usize,
    bw: usize,
    h: usize,
    now: &'a [u8],
    was: &'a [u8],
    /// Of the pointer: its block and row.
    x: usize,
    y: usize,
}

#[derive(Default)]
pub struct Roll {
    w: usize,
    h: usize,
    /// A block is so many pixels wide: 8, and 16 of a picture with two to the point.
    block: usize,
    bw: usize,
    /// Empty: no picture yet.
    now: Vec<u8>,
    was: Vec<u8>,
    /// The picture `now` is of.
    number: u64,
    sent: Vec<Step>,
    /// Sent and never seen, since it last moved.
    lost: f64,
    /// Goes back by itself.
    ebb: f64,
    /// 0..1: how much of it is shown.
    gain: f64,
    eased: Option<Ms>,
    last: Option<Ms>,
    /// From a scroll to its picture.
    delay: Option<Ms>,
    x: f64,
    y: f64,
    /// It moved since the pointer came here.
    moved: bool,
    places: [Place; PLACES],
    here: Option<usize>,
}

fn differ(a: u8, b: u8) -> i32 {
    a.abs_diff(b) as i32
}

impl Roll {
    /// Whether it changes by itself, with nothing sent and no picture.
    pub fn busy(&self) -> bool {
        !self.sent.is_empty() || self.ebb.abs() >= 0.5
    }

    /// Scrolled by `dy` of the picture's pixels (positive: what's in it goes up), with the pointer at `x`, `y`.
    pub fn scrolled(&mut self, x: f64, y: f64, dy: f64, now: Ms) {
        if dy == 0. {
            return;
        }
        if self.last.is_none_or(|t| now - t > 400.) {
            self.moved = false;
            self.lost = 0.;
        }
        (self.x, self.y, self.last) = (x, y, Some(now));
        if self.now.is_empty() {
            return;
        }
        self.find_place(now);
        if self.sent.len() == SENT {
            self.sent.remove(0);
        }
        self.sent.push(Step { at: now, dy });
    }

    fn pointer(&self) -> (usize, usize) {
        ((self.x.max(0.) as usize / self.block).min(self.bw - 1), (self.y.max(0.) as usize).min(self.h - 1))
    }

    fn find_place(&mut self, now: Ms) {
        let (x, y) = self.pointer();
        if self.here.is_some_and(|i| self.places[i].has(x, y)) {
            return;
        }
        let used = |a: &usize, b: &usize| self.places[*a].used.total_cmp(&self.places[*b].used);
        let known = (0..PLACES).filter(|&i| self.places[i].has(x, y)).max_by(used);
        let oldest = (0..PLACES).min_by(used).unwrap_or(0);
        // (One that's still being found out about can grow to where the pointer is.)
        let best = known.or(self.here.filter(|&i| !self.places[i].known)).unwrap_or_else(|| {
            self.places[oldest] = Place::default();
            oldest
        });
        if self.here != Some(best) {
            self.moved = false;
        }
        self.here = Some(best);
        self.places[best].used = now;
    }

    // ---- Looking at a picture ----

    fn look(&mut self, p: &Pic, number: u64) {
        if self.w != p.w || self.h != p.h || self.now.is_empty() {
            let block = if p.w > 2200 { 16 } else { 8 };
            let bw = p.w / block;
            let blank = vec![0; bw * p.h];
            *self = Roll { w: p.w, h: p.h, block, bw, now: blank.clone(), was: blank, last: self.last, delay: self.delay, x: self.x, y: self.y, ..Roll::default() };
        } else {
            std::mem::swap(&mut self.now, &mut self.was);
        }
        for (y, out) in self.now.chunks_exact_mut(self.bw).enumerate() {
            let row = &p.row(y)[..self.bw * self.block];
            // (Said twice: each is made for its width.)
            if self.block == 16 {
                for (o, s) in out.iter_mut().zip(row.as_chunks::<16>().0) {
                    *o = (s.iter().map(|&v| v as u16).sum::<u16>() >> 4) as u8;
                }
            } else {
                for (o, s) in out.iter_mut().zip(row.as_chunks::<8>().0) {
                    *o = (s.iter().map(|&v| v as u16).sum::<u16>() >> 3) as u8;
                }
            }
        }
        self.number = number;
    }

    /// A picture came. `number`: none comes twice.
    pub fn seen(&mut self, p: &Pic, number: u64, now: Ms) {
        let had = !self.now.is_empty() && self.w == p.w && self.h == p.h;
        if !self.now.is_empty() && self.last.is_none_or(|t| now - t > AWAKE) && !self.busy() {
            return;
        }
        self.look(p, number);
        let Some(here) = self.here.filter(|_| had && !self.sent.is_empty()) else { return };
        let (x, y) = self.pointer();
        let sight = Sight { block: self.block, bw: self.bw, h: self.h, now: &self.now, was: &self.was, x, y };
        let place = &mut self.places[here];
        let cells = sight.changes(place);
        if cells.len() < 24 {
            return;
        }
        let Some(d) = sight.distance(&self.sent, &cells) else { return };
        if !sight.learn(place, d) {
            return;
        }
        place.sure = true;
        place.stuck = [false; 2];
        place.at += d as f64;
        place.went(d);
        if place.at < place.end[0] - 2. {
            place.ends[0] = false;
        }
        if place.at > place.end[1] + 2. {
            place.ends[1] = false;
        }
        self.moved = true;
        self.lost = 0.;
        self.arrived(d as f64, now);
    }

    /// What has been seen of it isn't on its way any more. Which of the sums it was, when two are as good: the one
    /// that took as long as they do.
    fn arrived(&mut self, d: f64, now: Ms) {
        let (mut sum, mut best) = (0., None::<(f64, usize)>);
        for (i, s) in self.sent.iter().enumerate() {
            sum += s.dy;
            let off = (sum - d).abs();
            if off > 1.6 {
                continue;
            }
            let x = off + self.delay.map_or((self.sent.len() - i) as f64 * 1e-3, |usual| (now - s.at - usual).abs() / usual.max(1.));
            if best.is_none_or(|b| x < b.0) {
                best = Some((x, i));
            }
        }
        if let Some((_, upto)) = best {
            let took = now - self.sent[upto].at;
            self.delay = Some(self.delay.map_or(took, |usual| usual + (took - usual) * 0.2));
            self.sent.drain(..=upto);
            return;
        }
        let mut left = d;
        let whole = self.sent.iter().take_while(|s| {
            let all = left * s.dy > 0. && s.dy.abs() <= left.abs();
            if all {
                left -= s.dy;
            }
            all
        });
        let whole = whole.count();
        self.sent.drain(..whole);
        if let Some(s) = self.sent.first_mut().filter(|s| left * s.dy > 0.) {
            s.dy -= left;
        }
    }

    // ---- What to show now ----

    /// The page may be another one since it was last scrolled: what stayed then has to be there still.
    fn again(&mut self, p: &Pic, number: u64) {
        if number == self.number {
            return;
        }
        let had = self.w == p.w && self.h == p.h;
        self.look(p, number);
        if !had {
            return;
        }
        for place in self.places.iter_mut().filter(|p| p.known) {
            let (mut same, mut other) = (0u32, 0u32);
            for ((&m, &a), &b) in place.moves.iter().zip(&self.now).zip(&self.was) {
                if m < 0 {
                    if differ(a, b) <= CHANGED * 2 { same += 1 } else { other += 1 }
                }
            }
            if other * 6 > same {
                place.sure = false;
                place.ends = [false; 2];
            }
        }
    }

    /// How far what scrolls is to be moved in the newest picture, now. 0: not at all.
    pub fn ahead(&mut self, p: &Pic, number: u64, now: Ms) -> i32 {
        if self.now.is_empty() {
            self.look(p, number);
            return 0;
        }
        if !self.busy() {
            self.eased = Some(now);
            return 0;
        }
        self.again(p, number);
        let dt = self.eased.map_or(0., |t| (now - t).max(0.));
        self.eased = Some(now);

        // It should have come by now, and didn't.
        let most = self.delay.map_or(300., |d| (d * 1.8).max(d + 70.));
        let late = self.sent.iter().take_while(|s| now - s.at > most).count();
        if late > 0 {
            let gone: f64 = self.sent.drain(..late).map(|s| s.dy).sum();
            self.ebb += gone;
            self.lost += gone;
            if let Some(place) = self.here.map(|i| &mut self.places[i])
                && self.lost.abs() > (24 + place.line()) as f64
            {
                let way = (self.lost > 0.) as usize;
                place.stuck[way] = true;
                place.ends[way] = true;
                place.end[way] = place.at;
            }
        }
        self.ebb *= (-dt / 45.).exp();
        if self.ebb.abs() < 0.5 {
            self.ebb = 0.;
        }

        let pending: f64 = self.sent.iter().map(|s| s.dy).sum();
        let sum = pending + self.ebb;
        let Some(place) = self.here.map(|i| &self.places[i]).filter(|p| p.known) else {
            self.gain = 0.;
            return 0;
        };
        let (x, y) = self.pointer();
        // (Nothing says that what lies over it scrolls it.)
        let on = place.sure && !place.stuck[(sum > 0.) as usize] && (self.moved || !place.has(x, y) || !place.over[y * self.bw + x]);
        if (sum - self.sent.last().map_or(0., |s| s.dy)).abs() < 0.5 {
            self.gain = on as u8 as f64; // it starts: nothing to ease into
        }
        self.gain = (self.gain + if on { dt / 70. } else { -dt / 70. }).clamp(0., 1.);
        let high = (place.y1 - place.y0) as f64 * 0.85;
        let mut off = (sum * self.gain).clamp(-high, high);
        if place.ends[0] {
            off = off.max((place.end[0] - place.at).min(0.));
        }
        if place.ends[1] {
            off = off.min((place.end[1] - place.at).max(0.));
        }
        match place.line() {
            0 => off.round() as i32,
            by => (off / by as f64).round() as i32 * by,
        }
    }

    /// Moves it, in a copy of that picture.
    pub fn draw(&self, p: &Pic, off: i32, out: &mut Out) {
        let Some(place) = self.here.map(|i| &self.places[i]).filter(|p| p.known && off != 0) else { return };
        let block = self.block;
        // What shows where nothing is known: the colour most of a column has, and for most columns the same one
        // (noise between them would show as stripes).
        let mut grounds: Vec<Colour> = (place.x0..place.x1).map(|x| ground(p, place, x * block + block / 2)).collect();
        let usual = common(grounds.iter().step_by(3));
        for g in &mut grounds {
            if close(*g, usual) {
                *g = usual;
            }
        }
        #[derive(PartialEq, Clone, Copy)]
        enum What {
            Stays,
            Moves,
            Unknown,
        }
        for y in place.y0..place.y1 {
            let from = y as i32 + off;
            let from = (place.y0 as i32..place.y1 as i32).contains(&from).then_some(from as usize);
            let what = |x: usize| match from {
                _ if place.over[y * self.bw + x] => What::Stays,
                Some(f) if !place.over[f * self.bw + x] => What::Moves,
                _ => What::Unknown,
            };
            let mut x = place.x0;
            while x < place.x1 {
                let kind = what(x);
                let end = (x + 1..place.x1).find(|&x| what(x) != kind).unwrap_or(place.x1);
                match (kind, from) {
                    (What::Moves, Some(from)) => out.copy(p, from, y, x * block, end * block),
                    (What::Unknown, _) => {
                        for b in x..end {
                            out.fill(b * block, (b + 1) * block, y, y + 1, grounds[b - place.x0]);
                        }
                    }
                    _ => {}
                }
                x = end;
            }
        }
    }

    /// Where that is: left, top, right, bottom.
    pub fn part(&self) -> [usize; 4] {
        self.here.map(|i| &self.places[i]).map_or([0; 4], |p| [p.x0 * self.block, p.y0, p.x1 * self.block, p.y1])
    }
}

fn close(a: Colour, b: Colour) -> bool {
    differ(a[0], b[0]) <= 6 && differ(a[1], b[1]) <= 5 && differ(a[2], b[2]) <= 5
}

/// The one most of them are close to.
fn common<'a>(all: impl Iterator<Item = &'a Colour> + Clone) -> Colour {
    let same = |a: &Colour| all.clone().filter(|b| close(*a, **b)).count();
    // (The first of them, when several are as good.)
    all.clone().map(|a| (same(a), a)).reduce(|best, x| if x.0 > best.0 { x } else { best }).map_or([0, 128, 128], |b| *b.1)
}

fn ground(p: &Pic, place: &Place, x: usize) -> Colour {
    const LOOKS: usize = 48;
    let seen: [Colour; LOOKS] = std::array::from_fn(|i| p.at(x, place.y0 + (place.y1 - place.y0 - 1) * i / (LOOKS - 1)));
    common(seen.iter())
}

/// In tiles, or blocks and rows.
#[derive(Clone, Copy)]
struct Area {
    x0: usize,
    y0: usize,
    x1: usize,
    y1: usize,
}

impl Area {
    fn take(&mut self, x: usize, y: usize) {
        self.x0 = self.x0.min(x);
        self.x1 = self.x1.max(x + 1);
        self.y0 = self.y0.min(y);
        self.y1 = self.y1.max(y + 1);
    }
}

/// The tiles that hang together with the one at `at`, with small gaps between them. They're taken out.
fn together(tiles: &mut [bool], tw: usize, at: usize, gap_x: usize, gap_y: usize) -> Area {
    let th = tiles.len() / tw;
    let mut area = Area { x0: at % tw, y0: at / tw, x1: at % tw + 1, y1: at / tw + 1 };
    let mut list = vec![at];
    tiles[at] = false;
    while let Some(i) = list.pop() {
        let (x, y) = (i % tw, i / tw);
        area.take(x, y);
        for v in y.saturating_sub(gap_y)..=(y + gap_y).min(th - 1) {
            for u in x.saturating_sub(gap_x)..=(x + gap_x).min(tw - 1) {
                let k = v * tw + u;
                if std::mem::take(&mut tiles[k]) {
                    list.push(k);
                }
            }
        }
    }
    area
}

impl Sight<'_> {
    /// Blocks near the pointer that changed, a fair few of them: (block, row).
    fn changes(&self, place: &Place) -> Vec<(usize, usize)> {
        let (x0, x1, y0, y1) = if place.known { (place.x0, place.x1, place.y0, place.y1) } else { (self.x.saturating_sub(45), (self.x + 45).min(self.bw), 0, self.h) };
        let (mut out, mut seen, mut dice) = (Vec::with_capacity(SAMPLES), 0u32, 1u32);
        for y in y0..y1 {
            let (a, b) = (&self.now[y * self.bw..][x0..x1], &self.was[y * self.bw..][x0..x1]);
            for (x, (a, b)) in a.iter().zip(b).enumerate() {
                if differ(*a, *b) <= CHANGED {
                    continue;
                }
                seen += 1;
                if out.len() < SAMPLES {
                    out.push((x0 + x, y));
                    continue;
                }
                dice = dice.wrapping_mul(1103515245).wrapping_add(12345);
                if let Some(c) = out.get_mut(((dice >> 8) % seen) as usize) {
                    *c = (x0 + x, y);
                }
            }
        }
        out
    }

    /// How badly `d` explains them.
    fn cost(&self, cells: &[(usize, usize)], d: i32) -> f64 {
        let sum: i32 = cells
            .iter()
            .map(|&(x, y)| {
                let from = y as i32 + d;
                if from < 0 || from >= self.h as i32 { 16 } else { differ(self.now[y * self.bw + x], self.was[from as usize * self.bw + x]).min(48) }
            })
            .sum();
        sum as f64 / cells.len() as f64
    }

    /// How far it went since the picture before. `None`: it didn't, or that can't be told.
    fn distance(&self, sent: &[Step], cells: &[(usize, usize)]) -> Option<i32> {
        let (mut top, mut low, mut sum, mut last) = (0f64, 0f64, 0f64, 0);
        let mut best = (f64::MAX, 0);
        let mut look = |d: i32| {
            let x = if d == 0 { f64::MAX } else { self.cost(cells, d) };
            if x < best.0 {
                best = (x, d);
            }
            best
        };
        let mut found = (f64::MAX, 0);
        for s in sent {
            sum += s.dy;
            top = top.max(sum);
            low = low.min(sum);
            let at = sum.round() as i32;
            for d in at - 1..=at + 1 {
                if d != last {
                    found = look(d);
                }
            }
            last = at + 1;
        }
        // What it would be at a distance that means nothing.
        let (from, to) = (low as i32 - 60, top as i32 + 60);
        let mut other: Vec<f64> = (0..24).map(|i| from + (to - from) * i / 23).filter(|at| (at - found.1).abs() >= 5).map(|at| self.cost(cells, at)).collect();
        if other.len() < 6 {
            return None;
        }
        other.sort_by(f64::total_cmp);
        let most = other[other.len() / 2] * 0.45;
        if found.0 > most {
            // Not one of those: perhaps it goes by lines, or faster than it was told.
            for d in (low * 1.5) as i32 - 24..=(top * 1.5) as i32 + 24 {
                found = look(d);
            }
        }
        (found.0 <= most).then_some(found.1)
    }

    /// What moved, and what stayed, when it went by `d`. False: it still can't be told what scrolls.
    fn learn(&self, place: &mut Place, d: i32) -> bool {
        let (bw, all) = (self.bw, self.bw * self.h);
        if place.moves.len() != all {
            place.moves = vec![0; all];
            place.over = vec![false; all];
            place.calm = vec![0; all];
        }
        let far = (d.unsigned_abs() / 2).min(100) as u8;
        let row = |y: i32| y as usize * bw..(y as usize + 1) * bw;
        for y in (-d).max(0)..(self.h as i32 - d).min(self.h as i32) {
            let (a, same, from) = (&self.now[row(y)], &self.was[row(y)], &self.was[row(y + d)]);
            // (What comes out from under a box is as new as if it had stayed: then what was here has gone on. So has
            // the inside of a box of one colour, it seems: that one never changes.)
            let on = if (0..self.h as i32).contains(&(y - d)) { &self.now[row(y - d)] } else { from };
            let moves = &mut place.moves[y as usize * bw..][..bw];
            let calm = &mut place.calm[y as usize * bw..][..bw];
            for x in 0..bw {
                let (still, went) = (differ(a[x], same[x]), differ(a[x], from[x]));
                calm[x] = if still > CHANGED { 0 } else { calm[x].saturating_add(far) };
                if still > went + CHANGED {
                    if moves[x] < 3 {
                        moves[x] += 2;
                    }
                } else if went > still + CHANGED && still <= CHANGED && (differ(same[x], on[x]) > CHANGED || calm[x] >= CALM) && moves[x] > -3 {
                    moves[x] -= 2;
                }
            }
        }
        self.outline(place);
        place.known
    }

    /// Where it is, and what lies over it.
    fn outline(&self, place: &mut Place) {
        let (tw, th) = (self.bw.div_ceil(TILE_X), self.h.div_ceil(TILE_Y));
        let mut count = vec![(0u32, 0u32); tw * th];
        for (y, m) in place.moves.chunks_exact(self.bw).enumerate() {
            let row = &mut count[y / TILE_Y * tw..][..tw];
            for (m, c) in m.chunks(TILE_X).zip(row) {
                c.0 += m.iter().filter(|m| **m > 0).count() as u32;
                c.1 += m.iter().filter(|m| **m < 0).count() as u32;
            }
        }
        let mut tiles: Vec<bool> = count.iter().map(|&(went, still)| went >= 3 && went > 2 * still).collect();
        // The one nearest to the pointer.
        let away = |i: &usize| {
            let dx = ((i % tw) as f64 + 0.5) * TILE_X as f64 - self.x as f64;
            let dy = ((i / tw) as f64 + 0.5) * TILE_Y as f64 - self.y as f64;
            (dx * self.block as f64).powi(2) + dy * dy
        };
        place.known = false;
        let Some(near) = (0..tiles.len()).filter(|&i| tiles[i]).min_by(|a, b| away(a).total_cmp(&away(b))) else { return };
        let t = together(&mut tiles, tw, near, 3, 10);
        // The same, to the row and the block.
        let mut b = Area { x0: self.bw, y0: self.h, x1: 0, y1: 0 };
        for y in t.y0 * TILE_Y..(t.y1 * TILE_Y).min(self.h) {
            for x in t.x0 * TILE_X..(t.x1 * TILE_X).min(self.bw) {
                if place.moves[y * self.bw + x] >= 2 {
                    b.take(x, y);
                }
            }
        }
        if b.x1 < b.x0 + 6 || b.y1 < b.y0 + 40 {
            return;
        }
        // The pointer is in it: there may be nothing to see there.
        b.take(self.x, self.y);
        (place.x0, place.x1, place.y0, place.y1) = (b.x0, b.x1, b.y0, b.y1);
        place.known = true;
        self.covers(place);
        self.square(place, tw, th);
    }

    /// Whether a block stayed and isn't a speck in what moved.
    fn stayed(&self, place: &Place, x: usize, y: usize) -> bool {
        if place.moves[y * self.bw + x] >= 0 {
            return false;
        }
        let (mut still, mut went) = (0, 0);
        for v in y.saturating_sub(1)..=(y + 1).min(self.h - 1) {
            for &m in &place.moves[v * self.bw..][x.saturating_sub(2)..(x + 3).min(self.bw)] {
                still += (m < 0) as i32;
                went += (m > 0) as i32;
            }
        }
        still >= 4 && still * 2 > went
    }

    /// What lies over it: what stayed, and in each column all below that up to something that moved; above it too,
    /// as long as it's the same colour and never changed. (The inside of a box is one colour: it can't be told
    /// whether it moved. Taken for the page, it would be painted over.)
    fn covers(&self, place: &mut Place) {
        let bw = self.bw;
        place.over.fill(false);
        for x in place.x0..place.x1 {
            let mut under = false;
            for y in place.y0..place.y1 {
                if place.moves[y * bw + x] > 0 {
                    under = false;
                } else if self.stayed(place, x, y) {
                    under = true;
                }
                place.over[y * bw + x] = under;
            }
            for y in (place.y0..place.y1 - 1).rev() {
                let (at, next) = (y * bw + x, (y + 1) * bw + x);
                if place.over[next] && place.moves[at] <= 0 && place.calm[at] >= CALM && differ(self.now[at], self.now[next]) <= 3 {
                    place.over[at] = true;
                }
            }
        }
    }

    /// Straight edges: they're boxes, and the odd block of one couldn't be told.
    fn square(&self, place: &mut Place, tw: usize, th: usize) {
        let bw = self.bw;
        let mut count = vec![0; tw * th];
        for y in place.y0..place.y1 {
            for x in place.x0..place.x1 {
                count[y / TILE_Y * tw + x / TILE_X] += place.over[y * bw + x] as usize;
            }
        }
        let mut tiles: Vec<bool> = count.iter().map(|c| *c >= TILE_X).collect();
        for i in 0..tiles.len() {
            if !tiles[i] {
                continue;
            }
            let t = together(&mut tiles, tw, i, 1, 1);
            let all = Area { x0: (t.x0 * TILE_X).max(place.x0), x1: (t.x1 * TILE_X).min(place.x1), y0: (t.y0 * TILE_Y).max(place.y0), y1: (t.y1 * TILE_Y).min(place.y1) };
            // How much of it is covered.
            let filled = |x0: usize, x1: usize, y0: usize, y1: usize| {
                let sum: usize = (y0..y1).map(|y| place.over[y * bw + x0..y * bw + x1].iter().filter(|o| **o).count()).sum();
                sum as f64 / (((x1 - x0) * (y1 - y0)) as f64).max(1.)
            };
            let Area { mut x0, mut x1, mut y0, mut y1 } = all;
            while y0 < y1 && filled(x0, x1, y0, y0 + 1) < 0.5 {
                y0 += 1;
            }
            while y1 > y0 && filled(x0, x1, y1 - 1, y1) < 0.5 {
                y1 -= 1;
            }
            while x0 < x1 && filled(x0, x0 + 1, y0, y1) < 0.5 {
                x0 += 1;
            }
            while x1 > x0 && filled(x1 - 1, x1, y0, y1) < 0.5 {
                x1 -= 1;
            }
            if x1 <= x0 || y1 <= y0 || filled(x0, x1, y0, y1) <= 0.7 {
                continue;
            }
            for y in all.y0..all.y1 {
                for x in all.x0..all.x1 {
                    place.over[y * bw + x] = (x0..x1).contains(&x) && (y0..y1).contains(&y);
                }
            }
        }
    }
}
