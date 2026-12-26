//! Wire v4 video frame packing/unpacking and Annex-B <-> AVCC/HVCC conversion.

/// One compressed video frame on the wire:
/// `u32_be(number) || u8(sets.len) || [u32_be(set.len) || set]... || picture`
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Frame {
    pub number: u32,
    /// Codec parameter sets (VPS/SPS/PPS for HEVC, SPS/PPS for AVC); empty for non-keyframes.
    pub sets: Vec<Vec<u8>>,
    /// Length-prefixed (AVCC/HVCC) compressed picture payload.
    pub picture: Vec<u8>,
}

impl Frame {
    pub const MAX_SETS: usize = 8;

    pub fn new(number: u32, sets: Vec<Vec<u8>>, picture: Vec<u8>) -> Self {
        Self {
            number,
            sets,
            picture,
        }
    }

    pub fn is_key(&self) -> bool {
        !self.sets.is_empty()
    }

    /// Packs the frame into the exact Magic Screen Wire v4 binary layout.
    pub fn pack(&self) -> Vec<u8> {
        let extra: usize = self.sets.iter().map(|s| 4 + s.len()).sum();
        let mut out = Vec::with_capacity(5 + extra + self.picture.len());
        out.extend_from_slice(&self.number.to_be_bytes());
        out.push(self.sets.len().min(Self::MAX_SETS) as u8);
        for s in self.sets.iter().take(Self::MAX_SETS) {
            out.extend_from_slice(&(s.len() as u32).to_be_bytes());
            out.extend_from_slice(s);
        }
        out.extend_from_slice(&self.picture);
        out
    }

    /// Unpacks a frame from raw bytes, rejecting truncated or malformed payloads.
    pub fn unpack(raw: &[u8]) -> Option<Self> {
        if raw.len() < 5 {
            return None;
        }
        let number = u32::from_be_bytes([raw[0], raw[1], raw[2], raw[3]]);
        let count = raw[4] as usize;
        if count > Self::MAX_SETS {
            return None;
        }
        let mut at = 5usize;
        let mut sets = Vec::with_capacity(count);
        for _ in 0..count {
            if raw.len().saturating_sub(at) < 4 {
                return None;
            }
            let len =
                u32::from_be_bytes([raw[at], raw[at + 1], raw[at + 2], raw[at + 3]]) as usize;
            at += 4;
            if len == 0 || raw.len().saturating_sub(at) < len {
                return None;
            }
            sets.push(raw[at..at + len].to_vec());
            at += len;
        }
        if at >= raw.len() {
            return None;
        }
        let picture = raw[at..].to_vec();
        Some(Self {
            number,
            sets,
            picture,
        })
    }
}

/// Converts a 4-byte length-prefixed AVCC/HVCC bitstream into an Annex-B bitstream
/// (`0x00 0x00 0x00 0x01` start codes).
pub fn avcc_to_annex_b(avcc: &[u8]) -> Option<Vec<u8>> {
    let mut out = Vec::with_capacity(avcc.len());
    let mut at = 0usize;
    while at < avcc.len() {
        if avcc.len() - at < 4 {
            return None;
        }
        let len =
            u32::from_be_bytes([avcc[at], avcc[at + 1], avcc[at + 2], avcc[at + 3]]) as usize;
        at += 4;
        if len == 0 || avcc.len() - at < len {
            return None;
        }
        out.extend_from_slice(&[0x00, 0x00, 0x00, 0x01]);
        out.extend_from_slice(&avcc[at..at + len]);
        at += len;
    }
    Some(out)
}

/// Converts an Annex-B bitstream (`0x00 0x00 0x01` or `0x00 0x00 0x00 0x01` start codes)
/// into 4-byte big-endian length-prefixed AVCC/HVCC NAL units.
pub fn annex_b_to_avcc(annex_b: &[u8]) -> Vec<u8> {
    let nals = split_annex_b_nals(annex_b);
    let mut out = Vec::with_capacity(annex_b.len() + nals.len() * 4);
    for nal in nals {
        if nal.is_empty() {
            continue;
        }
        out.extend_from_slice(&(nal.len() as u32).to_be_bytes());
        out.extend_from_slice(nal);
    }
    out
}

/// Splits an Annex-B byte stream into individual raw NAL unit slices (without start codes).
pub fn split_annex_b_nals(data: &[u8]) -> Vec<&[u8]> {
    let mut nals = Vec::new();
    let mut i = 0usize;
    let mut nal_start: Option<usize> = None;

    while i < data.len() {
        let sc_len = if i + 4 <= data.len()
            && data[i] == 0
            && data[i + 1] == 0
            && data[i + 2] == 0
            && data[i + 3] == 1
        {
            4
        } else if i + 3 <= data.len() && data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1 {
            3
        } else {
            0
        };

        if sc_len > 0 {
            if let Some(start) = nal_start {
                if i > start {
                    nals.push(&data[start..i]);
                }
            }
            i += sc_len;
            nal_start = Some(i);
        } else {
            i += 1;
        }
    }

    if let Some(start) = nal_start {
        if start < data.len() {
            nals.push(&data[start..]);
        }
    }
    nals
}

/// Infers whether parameter sets belong to HEVC (`true`) or H.264/AVC (`false`).
pub fn is_hevc_sets(sets: &[Vec<u8>]) -> bool {
    if sets.len() >= 3 {
        return true;
    }
    for s in sets {
        if let Some(&b0) = s.first() {
            let hevc_type = (b0 >> 1) & 0x3f;
            if matches!(hevc_type, 32 | 33 | 34) && (b0 & 0x80) == 0 {
                // Distinguish from AVC SPS/PPS (type 7/8):
                // AVC SPS typically starts with 0x67 (nal_type=7, hevc_type=51) or 0x27 (hevc_type=19)
                // AVC PPS typically starts with 0x68 (nal_type=8, hevc_type=52) or 0x28 (hevc_type=20)
                // HEVC VPS=0x40 (32), SPS=0x42 (33), PPS=0x44 (34)
                return true;
            }
        }
    }
    false
}
