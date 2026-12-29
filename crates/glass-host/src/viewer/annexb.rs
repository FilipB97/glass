//! Annex B (start-code delimited) H.264 and HEVC, as the host sends it, into what
//! VideoToolbox takes: the parameter sets on their own and length-prefixed NAL units.

/// The NAL units in `data`, without their start codes.
pub fn nal_units(data: &[u8]) -> Vec<&[u8]> {
    let mut starts = Vec::new();
    let mut i = 0;
    while i + 3 <= data.len() {
        if data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1 {
            starts.push((i, i + 3));
            i += 3;
        } else {
            i += 1;
        }
    }
    let mut out = Vec::with_capacity(starts.len());
    for (n, &(_, body)) in starts.iter().enumerate() {
        let mut end = starts.get(n + 1).map_or(data.len(), |s| s.0);
        // A four-byte start code's leading zero belongs to it, not to this unit.
        while end > body && data[end - 1] == 0 && n + 1 < starts.len() {
            end -= 1;
        }
        if end > body {
            out.push(&data[body..end]);
        }
    }
    out
}

pub fn nal_type(nal: &[u8], hevc: bool) -> u8 {
    match nal.first() {
        Some(b) if hevc => (b >> 1) & 0x3f,
        Some(b) => b & 0x1f,
        None => 0,
    }
}

/// Parameter sets (H.264: SPS 7, PPS 8; HEVC: VPS 32, SPS 33, PPS 34) and access unit
/// delimiters (9; 35) don't go in the sample.
fn is_param_or_aud(t: u8, hevc: bool) -> bool {
    if hevc { matches!(t, 32..=35) } else { matches!(t, 7..=9) }
}

/// The parameter sets a keyframe starts with, in the order VideoToolbox wants them
/// (H.264: SPS, PPS; HEVC: VPS, SPS, PPS), or `None` if one is missing.
pub fn parameter_sets(data: &[u8], hevc: bool) -> Option<Vec<&[u8]>> {
    let nals = nal_units(data);
    let find = |t: u8| nals.iter().copied().find(|n| nal_type(n, hevc) == t);
    if hevc { Some(vec![find(32)?, find(33)?, find(34)?]) } else { Some(vec![find(7)?, find(8)?]) }
}

/// The frame as length-prefixed (4-byte big-endian) NAL units, parameter sets left out.
pub fn to_length_prefixed(data: &[u8], hevc: bool) -> Vec<u8> {
    let mut out = Vec::with_capacity(data.len() + 16);
    for nal in nal_units(data) {
        if is_param_or_aud(nal_type(nal, hevc), hevc) {
            continue;
        }
        out.extend_from_slice(&(nal.len() as u32).to_be_bytes());
        out.extend_from_slice(nal);
    }
    out
}

/// Whether an HEVC keyframe's colour is as large as its picture (4:4:4), by its SPS.
pub fn full_colour(keyframe: &[u8]) -> bool {
    parameter_sets(keyframe, true).is_some_and(|sets| chroma_format(sets[1]) == Some(3))
}

/// `chroma_format_idc` of an HEVC SPS: 1 is 4:2:0, 2 is 4:2:2, 3 is 4:4:4 (H.265, 7.3.2.2.1).
fn chroma_format(sps: &[u8]) -> Option<u32> {
    // Two bytes of header; a 3 after two zeros is only there to keep start codes out.
    let mut data = Vec::with_capacity(sps.len());
    for &b in sps.get(2..)? {
        if !(b == 3 && data.ends_with(&[0, 0])) {
            data.push(b);
        }
    }
    let mut at = 0;
    let mut bits = |n: usize| {
        (0..n).try_fold(0u32, |v, _| {
            let bit = data.get(at / 8)? >> (7 - at % 8) & 1;
            at += 1;
            Some(v << 1 | bit as u32)
        })
    };
    const PROFILE: usize = 88;
    const LEVEL: usize = 8;
    bits(4)?;
    let layers = bits(3)? as usize;
    bits(1)?;
    let skip = |bits: &mut dyn FnMut(usize) -> Option<u32>, n: usize| (0..n).try_for_each(|_| bits(1).map(drop));
    skip(&mut bits, PROFILE + LEVEL)?;
    // Which of the layers below say their own profile and level.
    let says = (0..if layers > 0 { 8 } else { 0 }).map(|_| Some((bits(1)? == 1, bits(1)? == 1))).collect::<Option<Vec<_>>>()?;
    for (profile, level) in says.into_iter().take(layers) {
        skip(&mut bits, if profile { PROFILE } else { 0 } + if level { LEVEL } else { 0 })?;
    }
    let mut number = || {
        let zeros = (0..32).find_map(|n| match bits(1) {
            Some(0) => None,
            Some(_) => Some(Some(n)),
            None => Some(None),
        })??;
        Some((1u32 << zeros) - 1 + bits(zeros)?)
    };
    number()?; // which SPS it is
    number()
}

#[cfg(test)]
mod tests {
    use super::*;

    const H264_KEY: &[u8] = &[
        0, 0, 0, 1, 0x67, 0x64, 0, 0x33, // SPS
        0, 0, 0, 1, 0x68, 0xee, 0x3c, // PPS
        0, 0, 1, 0x65, 0x88, 0x80, 0, 0, // IDR slice (ends with zeros that are data)
    ];

    #[test]
    fn splits_three_and_four_byte_start_codes() {
        let nals = nal_units(H264_KEY);
        assert_eq!(nals, [&[0x67, 0x64, 0, 0x33][..], &[0x68, 0xee, 0x3c], &[0x65, 0x88, 0x80, 0, 0]]);
        assert_eq!(nals.iter().map(|n| nal_type(n, false)).collect::<Vec<_>>(), [7, 8, 5]);
    }

    #[test]
    fn finds_parameter_sets_and_prefixes_the_rest() {
        assert_eq!(parameter_sets(H264_KEY, false).unwrap(), [&[0x67, 0x64, 0, 0x33][..], &[0x68, 0xee, 0x3c]]);
        assert_eq!(to_length_prefixed(H264_KEY, false), [0, 0, 0, 5, 0x65, 0x88, 0x80, 0, 0]);
        // A delta has no parameter sets.
        assert!(parameter_sets(&[0, 0, 0, 1, 0x41, 1], false).is_none());
    }

    #[test]
    fn knows_full_colour() {
        assert!(!full_colour(include_bytes!("testdata/hevc-main.bin")));
        assert!(full_colour(include_bytes!("testdata/hevc-444.bin")));
        assert!(!full_colour(H264_KEY));
        // Cut short anywhere, it's only not known.
        let key = include_bytes!("testdata/hevc-444.bin");
        let sps = parameter_sets(key, true).unwrap()[1];
        assert_eq!(chroma_format(sps), Some(3));
        assert!((0..sps.len()).all(|n| matches!(chroma_format(&sps[..n]), None | Some(3))));
    }

    #[test]
    fn hevc_types() {
        let key = [0, 0, 0, 1, 0x40, 1, 0xaa, 0, 0, 0, 1, 0x42, 1, 0xbb, 0, 0, 0, 1, 0x44, 1, 0xcc, 0, 0, 0, 1, 0x26, 1, 0xdd];
        let sets = parameter_sets(&key, true).unwrap();
        assert_eq!(sets.iter().map(|n| nal_type(n, true)).collect::<Vec<_>>(), [32, 33, 34]);
        assert_eq!(to_length_prefixed(&key, true), [0, 0, 0, 3, 0x26, 1, 0xdd]);
    }
}
