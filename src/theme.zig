//! The editor's look, shared by the app shell, panels and canvas painting.
const ui = @import("nanoui").ui;
const Color = ui.Color;

pub const panel_bg = Color.white;
pub const border = Color.hex(0xDFE2E4);
pub const canvas_bg = Color.hex(0xF6F6F6);
pub const canvas_bottom = Color.hex(0xEDEDED);
pub const text = Color.hex(0x3D4D5E);
pub const muted = Color.hex(0x687580);
pub const accent = Color.hex(0x3B82F6);
pub const accent_soft = Color.hex(0xE4EDFE);
pub const input_bg = Color.hex(0xF1F3F4);
pub const hover_bg = Color.hex(0xE8ECEF);
pub const tab_text = Color.hex(0xAD6900);
pub const shadows = [_]ui.Shadow{
    .{ .color = .{ .a = 0.07 }, .blur = 22, .y = 8 },
    .{ .color = .{ .a = 0.04 }, .blur = 4, .y = 1 },
};

pub const toolbar_height: f32 = 44;
pub const margin: f32 = 10;
pub const layers_width: f32 = 252;
pub const inspector_width: f32 = 300;
pub const row_height: f32 = 28;
pub const inset: f32 = 10;
pub const radius: f32 = 6;
pub const font_size: f32 = 13;
pub const title_size: f32 = 12;
