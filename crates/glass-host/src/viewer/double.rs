//! Full colour in a window. GPUI's renderer takes 4:2:0 pictures only, whose colour is half as
//! wide and high as they are. So one with colour as large as itself (4:4:4) goes to it twice as
//! large: each pixel is four alike, and their colour is just that pixel's. Drawn at the size it
//! had, what's on the screen is every pixel as it was.

use objc2_core_foundation::CFRetained;
use objc2_core_video::{CVPixelBuffer, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange};

use super::ahead::buffer::{Locked, Pool};

/// The widest and highest a texture may be, on every GPU of a Mac.
const TEXTURE: usize = 16384;

/// Whether one this large can be drawn like that.
pub fn fits(w: usize, h: usize) -> bool {
    w.max(h) * 2 <= TEXTURE
}

/// `full` (4:4:4, full range, BT.709) as the window draws it.
pub fn doubled(pool: &mut Option<Pool>, full: &CVPixelBuffer) -> Option<CFRetained<CVPixelBuffer>> {
    let from = Locked::read(full)?;
    let (w, h) = (from.w, from.h);
    let to = Pool::of(pool, (w * 2, h * 2), kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)?.buffer()?;
    let mut out = Locked::write(&to)?;
    let ((y, y_stride), (uv, uv_stride)) = (from.luma(), from.colour());
    let [(luma, luma_stride), (colour, colour_stride)] = out.both();
    // Two at once: 0.6 ms for 1.3 at 2560×1440, 3 for 5.4 at 5120×2880 (M3 Max). More gain nothing.
    let half = h.div_ceil(2);
    let ((luma, luma2), (colour, colour2)) = (luma.split_at_mut(half * 2 * luma_stride), colour.split_at_mut(half * colour_stride));
    let rows = |luma: &mut [u8], colour: &mut [u8], first: usize, n: usize| {
        for (i, (luma, colour)) in luma.chunks_mut(luma_stride * 2).zip(colour.chunks_mut(colour_stride)).take(n).enumerate() {
            let (top, bottom) = luma.split_at_mut(luma_stride);
            row(&y[(first + i) * y_stride..][..w], &uv[(first + i) * uv_stride..][..w * 2], &mut top[..w * 2], &mut colour[..w * 2]);
            bottom[..w * 2].copy_from_slice(&top[..w * 2]);
        }
    };
    std::thread::scope(|s| {
        s.spawn(|| rows(luma2, colour2, half, h - half));
        rows(luma, colour, 0, half);
    });
    drop(out);
    Some(to)
}

/// A row, each of its pixels twice. GPUI makes RGB of it with BT.601's numbers, and a Mac writes
/// BT.709's: here it's turned into the ones that come out right.
fn row(y: &[u8], uv: &[u8], luma: &mut [u8], colour: &mut [u8]) {
    let near = |n: i16| (n + 64) >> 7;
    let pixels = y.iter().zip(uv.chunks_exact(2)).zip(luma.chunks_exact_mut(2)).zip(colour.chunks_exact_mut(2));
    for (((y, c), twice), out) in pixels {
        let (u, v) = (c[0] as i16 - 128, c[1] as i16 - 128);
        twice.fill((*y as i16 + near(13 * u + 25 * v)).clamp(0, 255) as u8);
        out[0] = (128 + near(127 * u - 14 * v)).clamp(0, 255) as u8;
        out[1] = (128 + near(126 * v - 9 * u)).clamp(0, 255) as u8;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// As the window's shader does it (GPUI, `surface_fragment`).
    fn drawn(y: u8, u: u8, v: u8) -> [f32; 3] {
        let (y, u, v) = (y as f32, u as f32 - 127.5, v as f32 - 127.5);
        [y + 1.402 * v, y - 0.3441 * u - 0.7141 * v, y + 1.772 * u].map(|c| c.clamp(0., 255.))
    }

    /// BT.709, full range.
    fn sent([r, g, b]: [f32; 3]) -> [u8; 3] {
        let y = 0.2126 * r + 0.7152 * g + 0.0722 * b;
        [y, (b - y) / 1.8556 + 128., (r - y) / 1.5748 + 128.].map(|v| v.round().clamp(0., 255.) as u8)
    }

    #[test]
    fn colours_come_out_as_they_were() {
        for rgb in [[0., 0., 0.], [255., 255., 255.], [128., 128., 128.], [255., 0., 0.], [0., 255., 0.], [0., 0., 255.], [86., 156., 214.], [206., 145., 120.], [255., 255., 0.]] {
            let [y, u, v] = sent(rgb);
            let (mut luma, mut colour) = ([0; 2], [0; 2]);
            row(&[y], &[u, v], &mut luma, &mut colour);
            assert_eq!(luma[0], luma[1]);
            let is = drawn(luma[0], colour[0], colour[1]);
            assert!(is.iter().zip(rgb).all(|(a, b)| (a - b).abs() < 4.), "{rgb:?} came out as {is:?}");
        }
    }

    #[test]
    fn every_pixel_keeps_its_own_colour() {
        use objc2_core_video::kCVPixelFormatType_444YpCbCr8BiPlanarFullRange as FULL;
        let (w, h) = (70, 67);
        let mut pool = None;
        let full = Pool::of(&mut pool, (w, h), FULL).unwrap().buffer().unwrap();
        // Stripes a pixel wide, whose luma is one and the same.
        let of = |x: usize, y: usize| if (x + y) % 2 == 0 { (90u8, 90u8) } else { (170, 170) };
        {
            let mut out = Locked::write(&full).unwrap();
            let [(luma, _), (colour, stride)] = out.both();
            luma.fill(120);
            for (y, row) in colour.chunks_mut(stride).enumerate().take(h) {
                for (x, c) in row.chunks_exact_mut(2).enumerate().take(w) {
                    (c[0], c[1]) = of(x, y);
                }
            }
        }
        let to = doubled(&mut None, &full).unwrap();
        let to = Locked::read(&to).unwrap();
        assert_eq!((to.w, to.h), (w * 2, h * 2));
        let ((luma, luma_stride), (colour, stride)) = (to.luma(), to.colour());
        for y in 0..h {
            for x in 0..w {
                let (mut l, mut c) = ([0; 2], [0; 2]);
                let (u, v) = of(x, y);
                row(&[120], &[u, v], &mut l, &mut c);
                assert_eq!(colour[y * stride + x * 2..][..2], c, "{x}, {y}");
                for (dx, dy) in [(0, 0), (1, 0), (0, 1), (1, 1)] {
                    assert_eq!(luma[(y * 2 + dy) * luma_stride + x * 2 + dx], l[0], "{x}, {y}");
                }
            }
        }
    }
}
