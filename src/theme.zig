//! The editor's look, shared by the app shell, panels and canvas painting.
const ui = @import("nanoui").ui;
const Color = ui.Color;

pub const panel_bg = Color.hex(0x1E1E22);
pub const toolbar_bg = Color.hex(0x1A1A1E);
pub const border = Color.hex(0x2C2C31);
pub const canvas_bg = Color.hex(0x151518);
pub const text = Color.hex(0xE8E8EA);
pub const muted = Color.hex(0x8B8B93);
pub const accent = Color.hex(0x3B82F6);
pub const accent_soft = Color{ .r = accent.r, .g = accent.g, .b = accent.b, .a = 0.22 };
pub const input_bg = Color.hex(0x2A2A2F);
pub const hover_bg = Color.hex(0x2F2F35);
pub const danger = Color.hex(0xF87171);

pub const toolbar_height: f32 = 44;
pub const statusbar_height: f32 = 26;
pub const sidebar_width: f32 = 248;
pub const row_height: f32 = 28;
pub const inset: f32 = 8;
pub const radius: f32 = 6;
pub const font_size: f32 = 12;
pub const title_size: f32 = 11;
