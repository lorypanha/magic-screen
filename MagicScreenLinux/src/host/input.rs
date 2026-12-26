//! Maps Wire v4 `Touch` events onto Linux X11 (`xdotool`) or Wayland (`ydotool`) input.

#[cfg(target_os = "linux")]
use std::process::Command;

use crate::host::display::{DisplayBounds, DisplayServer};
use crate::proto::touch::{Act, Touch};

/// Translates normalized `[0, 1]` touch coordinates and gestures into desktop pointer events.
pub struct InputInjector {
    server: DisplayServer,
    bounds: DisplayBounds,
    dragging: bool,
    scroll_acc_x: f32,
    scroll_acc_y: f32,
}

impl InputInjector {
    pub fn new(server: DisplayServer, bounds: DisplayBounds) -> Self {
        Self {
            server,
            bounds,
            dragging: false,
            scroll_acc_x: 0.0,
            scroll_acc_y: 0.0,
        }
    }

    pub fn set_bounds(&mut self, bounds: DisplayBounds) {
        self.bounds = bounds;
    }

    /// Maps normalized `(x, y)` in `[0.0, 1.0]` onto pixel coordinates within `bounds`.
    pub fn map_point(&self, x: f32, y: f32) -> (i32, i32) {
        let px = self.bounds.x
            + ((x.clamp(0.0, 1.0) * (self.bounds.width - 1).max(0) as f32).round() as i32);
        let py = self.bounds.y
            + ((y.clamp(0.0, 1.0) * (self.bounds.height - 1).max(0) as f32).round() as i32);
        (px, py)
    }

    /// Handles a Wire v4 `Touch` event.
    pub fn handle(&mut self, t: Touch) {
        let (px, py) = self.map_point(t.x, t.y);
        match t.act {
            Act::Tap => {
                self.move_to(px, py);
                self.click(1);
            }
            Act::Right => {
                self.move_to(px, py);
                self.click(3);
            }
            Act::Down => {
                self.move_to(px, py);
                self.button_down(1);
                self.dragging = true;
            }
            Act::Drag => {
                if self.dragging {
                    self.move_to(px, py);
                }
            }
            Act::Up => {
                if self.dragging {
                    self.move_to(px, py);
                    self.button_up(1);
                    self.dragging = false;
                }
            }
            Act::Swipe => {
                self.move_to(px, py);
                self.scroll_acc_x = 0.0;
                self.scroll_acc_y = 0.0;
            }
            Act::Scroll | Act::Move | Act::Glide => {
                self.move_to(px, py);
                self.scroll_acc_x += t.dx;
                self.scroll_acc_y += t.dy;
                let step = 12.0f32;
                let ticks_y = (self.scroll_acc_y / step).trunc() as i32;
                let ticks_x = (self.scroll_acc_x / step).trunc() as i32;
                if ticks_y != 0 {
                    self.scroll_acc_y -= ticks_y as f32 * step;
                    self.scroll_vertical(ticks_y);
                }
                if ticks_x != 0 {
                    self.scroll_acc_x -= ticks_x as f32 * step;
                    self.scroll_horizontal(ticks_x);
                }
            }
            Act::Lift => {
                self.scroll_acc_x = 0.0;
                self.scroll_acc_y = 0.0;
            }
        }
    }

    /// Releases any held mouse button when the link disconnects.
    pub fn release(&mut self) {
        if self.dragging {
            self.button_up(1);
            self.dragging = false;
        }
    }

    #[cfg(target_os = "linux")]
    fn move_to(&self, x: i32, y: i32) {
        if self.server.is_wayland() {
            let _ = Command::new("ydotool")
                .args(["mousemove", "--absolute", "-x", &x.to_string(), "-y", &y.to_string()])
                .status();
        } else {
            let _ = Command::new("xdotool")
                .args(["mousemove", "--sync", &x.to_string(), &y.to_string()])
                .status();
        }
    }

    #[cfg(not(target_os = "linux"))]
    fn move_to(&self, _x: i32, _y: i32) {
        let _ = self.server;
    }

    #[cfg(target_os = "linux")]
    fn click(&self, button: u8) {
        if self.server.is_wayland() {
            let code = if button == 3 { "0xC1" } else { "0xC0" };
            let _ = Command::new("ydotool").args(["click", code]).status();
        } else {
            let _ = Command::new("xdotool")
                .args(["click", &button.to_string()])
                .status();
        }
    }

    #[cfg(not(target_os = "linux"))]
    fn click(&self, _button: u8) {}

    #[cfg(target_os = "linux")]
    fn button_down(&self, button: u8) {
        if self.server.is_wayland() {
            let code = if button == 3 { "0x41" } else { "0x40" };
            let _ = Command::new("ydotool").args(["click", code]).status();
        } else {
            let _ = Command::new("xdotool")
                .args(["mousedown", &button.to_string()])
                .status();
        }
    }

    #[cfg(not(target_os = "linux"))]
    fn button_down(&self, _button: u8) {}

    #[cfg(target_os = "linux")]
    fn button_up(&self, button: u8) {
        if self.server.is_wayland() {
            let code = if button == 3 { "0x81" } else { "0x80" };
            let _ = Command::new("ydotool").args(["click", code]).status();
        } else {
            let _ = Command::new("xdotool")
                .args(["mouseup", &button.to_string()])
                .status();
        }
    }

    #[cfg(not(target_os = "linux"))]
    fn button_up(&self, _button: u8) {}

    #[cfg(target_os = "linux")]
    fn scroll_vertical(&self, ticks: i32) {
        if self.server.is_wayland() {
            let _ = Command::new("ydotool")
                .args(["mousemove", "--wheel", "-x", "0", "-y", &ticks.to_string()])
                .status();
        } else {
            let btn = if ticks > 0 { "4" } else { "5" };
            let count = ticks.unsigned_abs().min(10).to_string();
            let _ = Command::new("xdotool")
                .args(["click", "--repeat", &count, btn])
                .status();
        }
    }

    #[cfg(not(target_os = "linux"))]
    fn scroll_vertical(&self, _ticks: i32) {}

    #[cfg(target_os = "linux")]
    fn scroll_horizontal(&self, ticks: i32) {
        if self.server.is_wayland() {
            let _ = Command::new("ydotool")
                .args(["mousemove", "--wheel", "-x", &ticks.to_string(), "-y", "0"])
                .status();
        } else {
            let btn = if ticks > 0 { "7" } else { "6" };
            let count = ticks.unsigned_abs().min(10).to_string();
            let _ = Command::new("xdotool")
                .args(["click", "--repeat", &count, btn])
                .status();
        }
    }

    #[cfg(not(target_os = "linux"))]
    fn scroll_horizontal(&self, _ticks: i32) {}
}
