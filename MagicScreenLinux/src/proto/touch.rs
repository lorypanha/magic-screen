//! Wire v4 17-byte touch event packing/unpacking.

/// Touch action byte matching `Touch.Act` in `Touch.swift` (`1..=10`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum Act {
    Down = 1,
    Drag = 2,
    Up = 3,
    Right = 4,
    Scroll = 5,
    Tap = 6,
    Swipe = 7,
    Move = 8,
    Lift = 9,
    Glide = 10,
}

impl Act {
    pub fn from_u8(v: u8) -> Option<Self> {
        match v {
            1 => Some(Self::Down),
            2 => Some(Self::Drag),
            3 => Some(Self::Up),
            4 => Some(Self::Right),
            5 => Some(Self::Scroll),
            6 => Some(Self::Tap),
            7 => Some(Self::Swipe),
            8 => Some(Self::Move),
            9 => Some(Self::Lift),
            10 => Some(Self::Glide),
            _ => None,
        }
    }
}

/// 17-byte touch event: `u8(act) || f32_be(x) || f32_be(y) || f32_be(dx) || f32_be(dy)`.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Touch {
    pub act: Act,
    pub x: f32,
    pub y: f32,
    pub dx: f32,
    pub dy: f32,
}

impl Touch {
    pub const PACKED_LEN: usize = 17;

    pub fn new(act: Act, x: f32, y: f32, dx: f32, dy: f32) -> Self {
        Self { act, x, y, dx, dy }
    }

    pub fn pack(&self) -> [u8; Self::PACKED_LEN] {
        let mut out = [0u8; Self::PACKED_LEN];
        out[0] = self.act as u8;
        out[1..5].copy_from_slice(&self.x.to_bits().to_be_bytes());
        out[5..9].copy_from_slice(&self.y.to_bits().to_be_bytes());
        out[9..13].copy_from_slice(&self.dx.to_bits().to_be_bytes());
        out[13..17].copy_from_slice(&self.dy.to_bits().to_be_bytes());
        out
    }

    pub fn unpack(raw: &[u8]) -> Option<Self> {
        if raw.len() != Self::PACKED_LEN {
            return None;
        }
        let act = Act::from_u8(raw[0])?;
        let x = f32::from_bits(u32::from_be_bytes([raw[1], raw[2], raw[3], raw[4]]));
        let y = f32::from_bits(u32::from_be_bytes([raw[5], raw[6], raw[7], raw[8]]));
        let dx = f32::from_bits(u32::from_be_bytes([raw[9], raw[10], raw[11], raw[12]]));
        let dy = f32::from_bits(u32::from_be_bytes([raw[13], raw[14], raw[15], raw[16]]));
        if !x.is_finite() || !y.is_finite() || !dx.is_finite() || !dy.is_finite() {
            return None;
        }
        Some(Self {
            act,
            x: x.clamp(0.0, 1.0),
            y: y.clamp(0.0, 1.0),
            dx: dx.clamp(-2000.0, 2000.0),
            dy: dy.clamp(-2000.0, 2000.0),
        })
    }
}
