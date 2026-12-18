//! The editor window: toolbar, layers sidebar, canvas, inspector sidebar
//! and status bar. Modules (document, canvas, render, panels, storage,
//! svg) plug into the regions here as they land.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const theme = @import("theme.zig");

pub const App = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    window: ?*nanoui.Window = null,

    pub fn init(gpa: std.mem.Allocator, io: std.Io) !App {
        return .{ .gpa = gpa, .io = io };
    }

    pub fn deinit(s: *App) void {
        _ = s;
    }

    pub fn view(s: *App, c: *ui.Context) void {
        const root = ui.div(c).column().sizeFull().bg(theme.canvas_bg);
        defer root.end();
        s.toolbar(c);
        {
            const body = ui.div(c).row().wFull().grow();
            defer body.end();
            sidebar(c, "Layers");
            {
                const canvas_box = ui.div(c).column().grow().hFull().center();
                defer canvas_box.end();
                ui.text(c, "Canvas", .{ .size = theme.font_size, .color = theme.muted });
            }
            sidebar(c, "Inspector");
        }
        statusbar(c);
    }

    fn toolbar(s: *App, c: *ui.Context) void {
        _ = s;
        const bar = ui.div(c).row().wFull().h(theme.toolbar_height).px(12).gap(8).itemsCenter()
            .bg(theme.toolbar_bg).border(theme.border).borderW(1);
        defer bar.end();
        ui.text(c, "kann-was", .{ .size = 13, .weight = .semibold, .color = theme.text });
    }

    fn sidebar(c: *ui.Context, title: []const u8) void {
        const side = ui.div(c).column().w(theme.sidebar_width).hFull().p(theme.inset).gap(6)
            .bg(theme.panel_bg).border(theme.border).borderW(1);
        defer side.end();
        ui.text(c, title, .{ .size = theme.title_size, .weight = .semibold, .color = theme.muted });
    }

    fn statusbar(c: *ui.Context) void {
        const bar = ui.div(c).row().wFull().h(theme.statusbar_height).px(12).itemsCenter()
            .bg(theme.toolbar_bg).border(theme.border).borderW(1);
        defer bar.end();
        ui.text(c, "Ready", .{ .size = 11, .color = theme.muted });
    }
};
