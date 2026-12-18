//! The editor window: toolbar, layers sidebar, canvas, inspector sidebar
//! and status bar. It owns the document and the canvas view, routes
//! pointer and keyboard input to them, and runs the file actions.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const theme = @import("theme.zig");
const document = @import("document.zig");
const canvas = @import("canvas.zig");
const storage = @import("storage.zig");
const svg = @import("svg.zig");
const render = @import("render.zig");
const panels_mod = @import("panels.zig");

const Document = document.Document;
const Id = document.Id;
const Vec2 = canvas.Vec2;

/// A file action that opens a system dialog, so it runs between frames.
pub const Action = enum { new, open, save, save_as, export_svg };

pub const App = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    window: ?*nanoui.Window = null,

    doc: Document,
    cv: canvas.Canvas = .{},
    panels: panels_mod.Panels = .{},
    /// Where the document was opened from or last saved to (owned).
    path: ?[]u8 = null,
    /// `doc.revision` when it was last opened or saved.
    saved_revision: u64 = 0,

    /// The canvas box from the last layout, in window coordinates.
    canvas_rect: ?ui.Rect = null,
    /// Fit the artboard in view once the canvas box has a size.
    fit_pending: bool = true,
    /// The frame whose pointer input was handed to the canvas: rebuild
    /// passes of one frame see the same input and must not repeat it.
    input_frame: u64 = std.math.maxInt(u64),
    pressing: bool = false,
    last_mouse: ui.Point = .{ .x = -1e6, .y = -1e6 },

    /// The text shape being edited in place, and its field's buffer.
    editing: ?Id = null,
    text_buf: ui.TextBuffer = .{},

    pending: ?Action = null,
    status_buf: [200]u8 = undefined,
    status_len: usize = 0,
    title_buf: [160]u8 = undefined,
    title_len: usize = 0,

    pub fn init(gpa: std.mem.Allocator, io: std.Io) !App {
        var s: App = .{ .gpa = gpa, .io = io, .doc = try Document.example(gpa) };
        s.setStatus("Example design: draw with R, O and T, select with V", .{});
        return s;
    }

    pub fn deinit(s: *App) void {
        s.doc.deinit();
        s.panels.deinit();
        s.text_buf.deinit();
        if (s.path) |p| s.gpa.free(p);
    }

    pub fn dirty(s: *const App) bool {
        return s.doc.revision != s.saved_revision;
    }

    pub fn setStatus(s: *App, comptime fmt: []const u8, args: anytype) void {
        s.status_len = if (std.mem.print(&s.status_buf, fmt, args)) |m| m.len else |_| s.status_buf.len;
    }

    fn fileName(s: *const App) []const u8 {
        const p = s.path orelse return "Untitled";
        return std.Io.Dir.path.basename(p);
    }

    // ---- view -------------------------------------------------------------

    pub fn view(s: *App, c: *ui.Context) void {
        c.theme.dark = true;
        c.theme.accent = theme.accent;
        c.theme.text = theme.text;
        c.theme.muted = theme.muted;
        c.hand_cursor = false;
        s.keys(c);
        s.updateTitle();

        const root = ui.div(c).column().sizeFull().bg(theme.canvas_bg);
        defer root.end();
        s.toolbar(c);
        {
            const body = ui.div(c).row().wFull().grow();
            defer body.end();
            {
                const left = sidebar(c);
                defer left.end();
                s.panels.layers(c, &s.doc);
            }
            s.canvasRegion(c);
            {
                const right = sidebar(c);
                defer right.end();
                s.panels.inspector(c, &s.doc);
            }
        }
        s.statusbar(c);
    }

    fn updateTitle(s: *App) void {
        var buf: [160]u8 = undefined;
        const t = std.mem.print(&buf, "{s}{s} — kann-was", .{ if (s.dirty()) "• " else "", s.fileName() }) catch return;
        if (std.mem.eql(u8, t, s.title_buf[0..s.title_len])) return;
        @memcpy(s.title_buf[0..t.len], t);
        s.title_len = t.len;
        if (s.window) |w| if (comptime @hasDecl(nanoui.Window, "setTitle")) w.setTitle(t);
    }

    // ---- toolbar ----------------------------------------------------------

    fn toolbar(s: *App, c: *ui.Context) void {
        const bar = ui.div(c).row().wFull().h(theme.toolbar_height).px(10).gap(6).itemsCenter()
            .bg(theme.toolbar_bg).border(theme.border).borderW(1);
        defer bar.end();

        {
            const brand = ui.div(c).row().gap(8).itemsCenter().w(theme.sidebar_width - 10);
            defer brand.end();
            const logo = ui.div(c).w(22).h(22).rounded(6).center()
                .bg(theme.accent).gradient(Color.hex(0x8B5CF6));
            ui.text(c, "k", .{ .size = 13, .weight = .bold, .color = .white });
            logo.end();
            ui.text(c, s.fileName(), .{ .size = 13, .weight = .semibold, .color = theme.text, .truncate = .ellipsis });
            if (s.dirty()) ui.text(c, "Edited", .{ .size = 11, .color = theme.muted });
        }

        s.toolButton(c, .select, icons.select, "Select (V)");
        s.toolButton(c, .rect, icons.rect, "Rectangle (R)");
        s.toolButton(c, .ellipse, icons.ellipse, "Ellipse (O)");
        s.toolButton(c, .text, icons.text, "Text (T)");
        separator(c);
        if (iconButton(c, "undo", icons.undo, "Undo (⌘Z)", s.doc.canUndo())) s.undo();
        if (iconButton(c, "redo", icons.redo, "Redo (⇧⌘Z)", s.doc.canRedo())) s.redo();

        ui.div(c).grow().end();

        if (iconButton(c, "zoom-out", icons.minus, "Zoom out (⌘−)", true)) s.zoomBy(1.0 / 1.25);
        {
            const z = ui.div(c).w(52).h(28).rounded(theme.radius).center().hover(theme.hover_bg).tooltip("Zoom to fit (⌘1)", .{});
            ui.text(c, c.print("{d:.0}%", .{s.cv.zoom * 100}), .{ .size = 12, .color = theme.text });
            if (z.clicked()) s.fit();
            z.end();
        }
        if (iconButton(c, "zoom-in", icons.plus, "Zoom in (⌘+)", true)) s.zoomBy(1.25);
        separator(c);
        if (textButton(c, "New", false)) s.request(.new);
        if (textButton(c, "Open…", false)) s.request(.open);
        if (textButton(c, "Save", false)) s.request(.save);
        if (textButton(c, "Export SVG", true)) s.request(.export_svg);
    }

    fn toolButton(s: *App, c: *ui.Context, tool: canvas.Tool, icon_svg: []const u8, tip: []const u8) void {
        const on = s.cv.tool == tool;
        ui.key(c, @tagName(tool));
        const b = ui.div(c).w(32).h(30).rounded(theme.radius).center().tooltip(tip, .{});
        if (on) _ = b.bg(theme.accent) else _ = b.hover(theme.hover_bg);
        _ = ui.svg(c, .{ .key = @tagName(tool), .bytes = icon_svg, .size = 18, .color = if (on) .white else theme.text });
        if (b.clicked()) s.cv.tool = tool;
        b.end();
    }

    fn statusbar(s: *App, c: *ui.Context) void {
        const bar = ui.div(c).row().wFull().h(theme.statusbar_height).px(12).gap(16).itemsCenter()
            .bg(theme.toolbar_bg).border(theme.border).borderW(1);
        defer bar.end();
        {
            const msg = ui.div(c).grow();
            ui.text(c, s.status_buf[0..s.status_len], .{ .size = 11, .color = theme.muted, .truncate = .ellipsis });
            msg.end();
        }
        const n = s.doc.selection.items.len;
        if (n > 0) ui.text(c, c.print("{d} selected", .{n}), .{ .size = 11, .color = theme.muted });
        ui.text(c, c.print("{d} layers", .{s.doc.shapes.items.len}), .{ .size = 11, .color = theme.muted });
        ui.text(c, c.print("{d:.0} × {d:.0}", .{ s.doc.width, s.doc.height }), .{ .size = 11, .color = theme.muted });
    }

    // ---- canvas -----------------------------------------------------------

    fn canvasRegion(s: *App, c: *ui.Context) void {
        const box = ui.div(c).grow().hFull().clip().bg(theme.canvas_bg);
        defer box.end();
        const it = box.interaction();
        if (it.rect) |r| {
            s.canvas_rect = r;
            if (s.fit_pending and r.w > 0 and r.h > 0) {
                s.fit_pending = false;
                fitArtboard(&s.cv, &s.doc, .{ .x = r.w, .y = r.h });
                c.changed = true;
            }
            if (s.input_frame != c.frame) {
                s.input_frame = c.frame;
                s.pointer(c, r, it);
            }
        }
        const fb = s.cv.feedback(&s.doc);
        if (fb.edit_text) |id| if (s.editing != id) s.startEdit(id);
        c.cursor = cursorFor(fb.cursor);

        render.paint(c, &s.doc, &s.cv, fb, .{});
        if (s.editing) |id| s.textEditor(c, id);
    }

    fn mods(s: *const App, c: *const ui.Context) canvas.Mods {
        return .{ .shift = c.input.shift, .alt = c.input.alt, .ctrl = c.input.ctrl or c.input.cmd, .space = s.cv.space };
    }

    fn pointer(s: *App, c: *ui.Context, r: ui.Rect, it: ui.Interaction) void {
        const in = &c.input;
        const pos: Vec2 = .{ .x = in.mouse.x - r.x, .y = in.mouse.y - r.y };
        const inside = in.mouse.x >= r.x and in.mouse.y >= r.y and in.mouse.x < r.x + r.w and in.mouse.y < r.y + r.h;
        if (inside or s.pressing) c.wants_moves = true;
        if (inside) c.wants_wheel = true;
        const m = s.mods(c);
        var changed = false;

        if (in.pointer_cancelled and s.pressing) {
            s.pressing = false;
            s.cv.cancel(&s.doc);
            changed = true;
        } else if (in.pressed and it.hovered and !in.secondary) {
            s.commitEdit();
            const button: canvas.Button = switch (in.button) {
                .left => .left,
                .middle => .middle,
                .right => .right,
            };
            if (button == .left and in.click_count >= 2) {
                s.cv.doubleClick(&s.doc, pos);
            } else {
                s.cv.pointerDown(&s.doc, pos, button, m) catch s.setStatus("Out of memory", .{});
                s.pressing = true;
            }
            changed = true;
        } else if (in.released and s.pressing) {
            s.pressing = false;
            s.cv.pointerUp(&s.doc, pos, m) catch s.setStatus("Out of memory", .{});
            changed = true;
        } else if (in.mouse.x != s.last_mouse.x or in.mouse.y != s.last_mouse.y) {
            if (inside or s.pressing) {
                s.cv.pointerMove(&s.doc, pos, m) catch {};
                changed = true;
            }
        }
        s.last_mouse = in.mouse;

        if (inside and (in.scroll.x != 0 or in.scroll.y != 0)) {
            const k: f32 = if (in.precise) 1 else 40;
            s.cv.wheel(pos, -in.scroll.x * k, -in.scroll.y * k, m);
            changed = true;
        }
        if (inside and in.zoom != 1) {
            s.cv.pinch(pos, in.zoom);
            changed = true;
        }
        if (changed) c.changed = true;
    }

    fn startEdit(s: *App, id: Id) void {
        s.commitEdit();
        const shape = s.doc.find(id) orelse return;
        s.editing = id;
        s.cv.edit_text = id;
        s.text_buf.set(shape.text);
        s.text_buf.want_selection = .{ 0, shape.text.len };
        s.text_buf.focus();
    }

    /// Writes the field's text to the shape (one undo step) and closes it.
    /// An emptied text shape is removed, as design tools do.
    pub fn commitEdit(s: *App) void {
        const id = s.editing orelse return;
        s.editing = null;
        s.cv.edit_text = null;
        const t = s.text_buf.text();
        const shape = s.doc.find(id) orelse return;
        if (std.mem.trim(u8, t, " \t\r\n").len == 0) {
            s.doc.remove(id) catch {};
        } else if (!std.mem.eql(u8, t, shape.text)) {
            s.doc.setText(id, t) catch s.setStatus("Couldn't change the text: out of memory", .{});
        }
    }

    fn textEditor(s: *App, c: *ui.Context, id: Id) void {
        const shape = s.doc.find(id) orelse {
            s.editing = null;
            return;
        };
        const r = s.cv.rectToScreen(.{ .x = shape.x, .y = shape.y, .w = shape.w, .h = shape.h });
        const size = std.math.clamp(shape.font_size * s.cv.zoom, 8, 160);
        const box = ui.div(c).absolute().offset(r.x - 4, r.y - 4).layer(10).rounded(4)
            .bg(theme.panel_bg).border(theme.accent).borderW(1.5).shadowMd().px(4).py(2);
        defer box.end();
        const res = ui.textField(c, &s.text_buf, .{
            .width = .{ .px = @max(r.w, 60) },
            .size = size,
            .bare = true,
            .color = theme.text,
        });
        if (res.submitted) {
            s.commitEdit();
            c.changed = true;
        }
    }

    // ---- keys -------------------------------------------------------------

    fn keys(s: *App, c: *ui.Context) void {
        const Key = ui.Shortcut;
        if (c.shortcut(.{ .key = 's', .cmd = true })) s.request(.save);
        if (c.shortcut(.{ .key = 's', .cmd = true, .shift = true })) s.request(.save_as);
        if (c.shortcut(.{ .key = 'o', .cmd = true })) s.request(.open);
        if (c.shortcut(.{ .key = 'n', .cmd = true })) s.request(.new);
        if (c.shortcut(.{ .key = 'e', .cmd = true })) s.request(.export_svg);
        if (c.shortcut(.{ .key = '0', .cmd = true })) s.zoomBy(1 / s.cv.zoom);
        if (c.shortcut(.{ .key = '1', .cmd = true })) s.fit();
        if (c.shortcut(.{ .key = '=', .cmd = true }) or c.shortcut(.{ .key = '+', .cmd = true })) s.zoomBy(1.25);
        if (c.shortcut(.{ .key = '-', .cmd = true })) s.zoomBy(1.0 / 1.25);

        if (s.editing != null) {
            if (plainKey(c, Key.escape, false)) s.commitEdit();
            return;
        }
        // Plain keys belong to a focused field (the inspector's).
        if (ui.focusedId(c) != 0) return;
        if (c.shortcut(.{ .key = 'z', .cmd = true })) s.undo();
        if (c.shortcut(.{ .key = 'z', .cmd = true, .shift = true }) or c.shortcut(.{ .key = 'y', .cmd = true })) s.redo();
        if (c.shortcut(.{ .key = 'a', .cmd = true })) s.doc.selectAll() catch {};
        if (c.shortcut(.{ .key = 'd', .cmd = true })) s.doc.duplicateSelection() catch {};
        if (plainKey(c, 'v', false)) s.cv.tool = .select;
        if (plainKey(c, 'r', false)) s.cv.tool = .rect;
        if (plainKey(c, 'o', false) or plainKey(c, 'e', false)) s.cv.tool = .ellipse;
        if (plainKey(c, 't', false)) s.cv.tool = .text;
        if (plainKey(c, Key.backspace, false) or plainKey(c, Key.forward_delete, false))
            s.cv.deleteSelection(&s.doc) catch {};
        if (plainKey(c, Key.escape, false)) {
            if (s.pressing) {
                s.pressing = false;
                s.cv.cancel(&s.doc);
            } else {
                s.doc.clearSelection();
                s.cv.tool = .select;
            }
        }
        if (plainKey(c, Key.enter, false)) if (s.doc.primarySelected()) |p| if (p.kind == .text) s.startEdit(p.id);
        inline for (.{ .{ Key.left, -1, 0 }, .{ Key.right, 1, 0 }, .{ Key.up, 0, -1 }, .{ Key.down, 0, 1 } }) |a| {
            if (plainKey(c, a[0], false)) s.cv.nudge(&s.doc, a[1], a[2]) catch {};
            if (plainKey(c, a[0], true)) s.cv.nudge(&s.doc, a[1] * 10, a[2] * 10) catch {};
        }
    }

    pub fn undo(s: *App) void {
        if (s.pressing) return;
        s.commitEdit();
        _ = s.doc.undo() catch {};
    }

    pub fn redo(s: *App) void {
        if (s.pressing) return;
        s.commitEdit();
        _ = s.doc.redo() catch {};
    }

    fn viewport(s: *const App) Vec2 {
        const r = s.canvas_rect orelse return .{ .x = 800, .y = 600 };
        return .{ .x = r.w, .y = r.h };
    }

    fn zoomBy(s: *App, factor: f32) void {
        s.cv.zoomAt(s.viewport().scale(0.5), factor);
    }

    /// Fits the whole artboard in view with a margin, never past 100%.
    fn fit(s: *App) void {
        fitArtboard(&s.cv, &s.doc, s.viewport());
    }

    // ---- files ------------------------------------------------------------

    /// Runs `a` after this frame: system dialogs must not open while a
    /// frame is being built.
    pub fn request(s: *App, a: Action) void {
        s.commitEdit();
        s.pending = a;
        nanoui.App.after(0, s, runPending);
    }

    fn runPending(ctx: ?*anyopaque) callconv(.c) void {
        const s: *App = @ptrCast(@alignCast(ctx));
        const a = s.pending orelse return;
        s.pending = null;
        s.perform(a);
        if (s.window) |w| w.redraw();
    }

    fn perform(s: *App, a: Action) void {
        switch (a) {
            .new => {
                if (!s.confirmDiscard()) return;
                s.replaceDocument(Document.init(s.gpa), null);
                s.setStatus("New design", .{});
            },
            .open => {
                if (!s.confirmDiscard()) return;
                const paths = nanoui.dialog.open(s.gpa, .{
                    .title = "Open Design",
                    .filters = &.{.{ .name = "kann-was design", .extensions = &.{storage.extension[1..]} }},
                }) catch |e| return s.setStatus("Couldn't show the open dialog: {t}", .{e});
                const list = paths orelse return;
                defer {
                    for (list) |p| s.gpa.free(p);
                    s.gpa.free(list);
                }
                if (list.len > 0) s.openPath(list[0]);
            },
            .save => if (s.path) |p| s.saveTo(p) else s.perform(.save_as),
            .save_as => {
                var name_buf: [128]u8 = undefined;
                const name = std.mem.print(&name_buf, "{s}{s}", .{ stem(s.fileName()), storage.extension }) catch "Untitled.kannwas";
                const path = (nanoui.dialog.save(s.gpa, .{
                    .title = "Save Design",
                    .name = name,
                    .filters = &.{.{ .name = "kann-was design", .extensions = &.{storage.extension[1..]} }},
                }) catch |e| return s.setStatus("Couldn't show the save dialog: {t}", .{e})) orelse return;
                defer s.gpa.free(path);
                s.saveTo(path);
            },
            .export_svg => {
                var name_buf: [128]u8 = undefined;
                const name = std.mem.print(&name_buf, "{s}.svg", .{stem(s.fileName())}) catch "Untitled.svg";
                const path = (nanoui.dialog.save(s.gpa, .{
                    .title = "Export SVG",
                    .name = name,
                    .filters = &.{.{ .name = "SVG image", .extensions = &.{"svg"} }},
                }) catch |e| return s.setStatus("Couldn't show the export dialog: {t}", .{e})) orelse return;
                defer s.gpa.free(path);
                s.exportSvg(path);
            },
        }
    }

    fn confirmDiscard(s: *App) bool {
        if (!s.dirty()) return true;
        const r = nanoui.dialog.message(.{
            .title = "Discard unsaved changes?",
            .detail = "Your changes to this design will be lost.",
            .kind = .warning,
            .buttons = &.{ "Discard", "Cancel" },
        });
        return r.button == 0;
    }

    fn replaceDocument(s: *App, doc: Document, path: ?[]const u8) void {
        s.editing = null;
        s.pressing = false;
        s.doc.deinit();
        s.doc = doc;
        s.cv = .{};
        s.saved_revision = s.doc.revision;
        s.setPath(path);
        s.fit_pending = true;
    }

    fn setPath(s: *App, path: ?[]const u8) void {
        const copy = if (path) |p| s.gpa.dupe(u8, p) catch null else null;
        if (s.path) |old| s.gpa.free(old);
        s.path = copy;
    }

    pub fn openPath(s: *App, path: []const u8) void {
        var diag: storage.Diagnostics = .{};
        const doc = storage.loadFile(s.io, s.gpa, path, &diag) catch |e| {
            const name = std.Io.Dir.path.basename(path);
            const why = switch (e) {
                error.BadMagic => "not a kann-was design",
                error.UnsupportedVersion => "made by a newer kann-was",
                error.Malformed => "damaged",
                error.FileNotFound => "not found",
                else => @errorName(e),
            };
            if (diag.line > 0) return s.setStatus("Couldn't open {s}: {s} (line {d})", .{ name, why, diag.line });
            return s.setStatus("Couldn't open {s}: {s}", .{ name, why });
        };
        s.replaceDocument(doc, path);
        s.setStatus("Opened {s}", .{std.Io.Dir.path.basename(path)});
    }

    pub fn saveTo(s: *App, path: []const u8) void {
        s.commitEdit();
        storage.saveFile(s.io, s.gpa, &s.doc, path) catch |e|
            return s.setStatus("Couldn't save {s}: {t}", .{ std.Io.Dir.path.basename(path), e });
        s.saved_revision = s.doc.revision;
        if (s.path == null or !std.mem.eql(u8, s.path.?, path)) s.setPath(path);
        s.setStatus("Saved {s}", .{std.Io.Dir.path.basename(path)});
    }

    pub fn exportSvg(s: *App, path: []const u8) void {
        s.commitEdit();
        writeSvg(s.io, s.gpa, &s.doc, path) catch |e|
            return s.setStatus("Couldn't export {s}: {t}", .{ std.Io.Dir.path.basename(path), e });
        s.setStatus("Exported {s}", .{std.Io.Dir.path.basename(path)});
    }
};

/// A key pressed without ⌘, Ctrl or ⌥, however the platform delivers it:
/// offered as a shortcut, or (on Linux) as a named key or typed text.
/// Taken, it is cleared, so the frame's rebuild passes don't see it again.
fn plainKey(c: *ui.Context, code: u21, shift: bool) bool {
    if (c.shortcut(.{ .key = code, .shift = shift })) return true;
    const in = &c.input;
    if (in.cmd or in.ctrl or in.alt or in.shift != shift) return false;
    if (in.key) |k| if (namedCode(k) == code) {
        in.key = null;
        c.changed = true;
        return true;
    };
    if (code < 128 and in.chars.len == 1 and std.ascii.toLower(in.chars[0]) == code) {
        in.chars = "";
        c.changed = true;
        return true;
    }
    return false;
}

fn namedCode(k: anytype) ?u21 {
    const Key = ui.Shortcut;
    return switch (k) {
        .backspace => Key.backspace,
        .delete => Key.forward_delete,
        .left => Key.left,
        .right => Key.right,
        .up => Key.up,
        .down => Key.down,
        .enter => Key.enter,
        .escape => Key.escape,
        else => null,
    };
}

fn fitArtboard(cv: *canvas.Canvas, doc: *const Document, size: Vec2) void {
    const margin: f32 = 48;
    const zx = (size.x - 2 * margin) / @max(doc.width, 1);
    const zy = (size.y - 2 * margin) / @max(doc.height, 1);
    cv.zoom = std.math.clamp(@min(zx, zy, 1), canvas.min_zoom, canvas.max_zoom);
    cv.pan = .{ .x = (size.x - doc.width * cv.zoom) / 2, .y = (size.y - doc.height * cv.zoom) / 2 };
}

fn stem(name: []const u8) []const u8 {
    const ext = std.Io.Dir.path.extension(name);
    return name[0 .. name.len - ext.len];
}

const Color = ui.Color;

fn separator(c: *ui.Context) void {
    const gap = ui.div(c).w(9).h(20).center();
    ui.div(c).w(1).hFull().bg(theme.border).end();
    gap.end();
}

fn iconButton(c: *ui.Context, key: []const u8, icon_svg: []const u8, tip: []const u8, enabled: bool) bool {
    ui.key(c, key);
    const b = ui.div(c).w(30).h(30).rounded(theme.radius).center().tooltip(tip, .{});
    if (enabled) _ = b.hover(theme.hover_bg);
    _ = ui.svg(c, .{ .key = key, .bytes = icon_svg, .size = 18, .color = if (enabled) theme.text else theme.muted.alpha(0.5) });
    const clicked = enabled and b.clicked();
    b.end();
    return clicked;
}

fn textButton(c: *ui.Context, label: []const u8, primary: bool) bool {
    ui.key(c, label);
    const b = ui.div(c).h(28).px(12).rounded(theme.radius).center();
    if (primary) _ = b.bg(theme.accent).hover(Color.hex(0x2563EB)) else _ = b.bg(theme.input_bg).hover(theme.hover_bg);
    ui.text(c, label, .{ .size = 12, .weight = .medium, .color = if (primary) .white else theme.text });
    const clicked = b.clicked();
    b.end();
    return clicked;
}

fn sidebar(c: *ui.Context) ui.Div {
    return ui.div(c).column().w(theme.sidebar_width).hFull().bg(theme.panel_bg);
}

fn cursorFor(k: canvas.Cursor) ?ui.Cursor {
    return switch (k) {
        .default => .arrow,
        .move => .open_hand,
        .crosshair => .crosshair,
        .text => .text,
        .grab => .open_hand,
        .grabbing => .closed_hand,
        .resize_nwse, .resize_nesw => .crosshair,
        .resize_ns => .resize_up_down,
        .resize_ew => .resize_left_right,
    };
}

/// Toolbar icons, 24-unit line icons drawn in the toolbar's color.
const icons = struct {
    const head = "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24' fill='none' stroke='currentColor' stroke-width='1.8' stroke-linecap='round' stroke-linejoin='round'>";
    const select = head ++ "<path d='M5 3l14 8-6.5 1.5L10 19z'/></svg>";
    const rect = head ++ "<rect x='4' y='5' width='16' height='14' rx='2'/></svg>";
    const ellipse = head ++ "<circle cx='12' cy='12' r='8'/></svg>";
    const text = head ++ "<path d='M5 6V4h14v2M12 4v16M9 20h6'/></svg>";
    const undo = head ++ "<path d='M9 14L4 9l5-5'/><path d='M4 9h10.5a5.5 5.5 0 0 1 0 11H11'/></svg>";
    const redo = head ++ "<path d='M15 14l5-5-5-5'/><path d='M20 9H9.5a5.5 5.5 0 0 0 0 11H13'/></svg>";
    const plus = head ++ "<path d='M12 5v14M5 12h14'/></svg>";
    const minus = head ++ "<path d='M5 12h14'/></svg>";
};

fn writeSvg(io: std.Io, gpa: std.mem.Allocator, doc: *const Document, path: []const u8) !void {
    const bytes = try svg.allocPrint(gpa, doc);
    defer gpa.free(bytes);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
}
