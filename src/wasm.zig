//! The editor core of the web build, compiled to WebAssembly. It holds one
//! `Document` and one `canvas.Canvas`, and applies the native editor's
//! rules to them: the same gestures, undo steps, shortcuts, in-place text
//! commits and file handling as app.zig, minus the drawing and widgets,
//! which live in JavaScript (web/bridge.js wraps the exports below).
//!
//! `Editor` is plain Zig, tested with the rest of the app by `zig build test`. The
//! `kw_*` exports at the bottom adapt it to WebAssembly: numbers in, status
//! codes out, and bytes through linear memory. JavaScript writes strings into
//! buffers from `kw_alloc`; anything the core returns (state JSON, a saved
//! design, SVG, an error message) is left in one output buffer read with
//! `kw_out_ptr` and `kw_out_len`. A call that fails returns -1 and leaves its
//! error message in the output buffer.
//!
//! Coordinates are CSS pixels from the canvas element's top left, as in
//! canvas.zig: `screen = doc * zoom + pan`.
const std = @import("std");
const builtin = @import("builtin");
const document = @import("document.zig");
const gradient = @import("gradient.zig");
const canvas = @import("canvas.zig");
const storage = @import("storage.zig");
const svg = @import("svg.zig");
const layer = @import("layer.zig");
const text_layout = @import("text_layout.zig");
const layer_search = @import("search.zig");

const Allocator = std.mem.Allocator;
const Document = document.Document;
const Shape = document.Shape;
const Color = document.Color;
const Id = document.Id;
const Vec2 = canvas.Vec2;

/// What a key did: nothing, an edit, or a file action JavaScript must run
/// (it owns the file pickers), as native ⌘N, ⌘O, ⌘S, ⇧⌘S, ⌘E and ⇧⌘E do.
pub const KeyResult = enum(i32) { unhandled, handled, new, open, save, save_as, export_svg, export_png };

/// Modifier keys of a key press; `ctrl` is Ctrl or ⌘.
pub const KeyMods = struct { shift: bool = false, alt: bool = false, ctrl: bool = false };

/// A shape property JavaScript can set, as in the inspector and layer list.
pub const Prop = enum(u8) {
    name,
    text,
    x,
    y,
    w,
    h,
    corner_radius,
    opacity,
    font_size,
    stroke_width,
    fill,
    stroke,
    text_align,
    visible,
    locked,
};

pub const Editor = struct {
    gpa: Allocator,
    doc: Document,
    /// The authored structure of the design, which `save` writes back.
    source: *storage.Source,
    cv: canvas.Canvas = .{},
    /// `doc.revision` when the design was last opened or saved.
    saved_revision: u64 = 0,
    /// A canvas gesture is under way (pointer down on the canvas).
    pressing: bool = false,
    /// The text shape being edited in place, and its live text.
    editing: ?Id = null,
    edit_text: std.ArrayList(u8) = .empty,
    /// JavaScript opened a group of updates (`beginEdit`). Its undo step
    /// starts at the first real change, so a group that changes nothing
    /// records nothing, as native inspector fields do.
    grouping: bool = false,
    /// The undo step `update` or `setDocument` opened, closed when the
    /// update or group ends.
    owns_edit: bool = false,
    /// Where the canvas last looked at each page not in view, by page id.
    views: std.AutoHashMapUnmanaged(u32, View) = .empty,
    /// Counts the designs opened, to tell their pictures apart (`writeState`).
    designs: u32 = 0,

    pub const View = struct { pan: Vec2, zoom: f32 };

    pub fn init(gpa: Allocator) Allocator.Error!Editor {
        var doc = try Document.example(gpa);
        errdefer doc.deinit();
        return .{ .gpa = gpa, .doc = doc, .source = try storage.newSource(gpa) };
    }

    pub fn deinit(e: *Editor) void {
        e.doc.deinit();
        e.source.destroy();
        e.edit_text.deinit(e.gpa);
        e.views.deinit(e.gpa);
    }

    pub fn dirty(e: *const Editor) bool {
        return e.doc.revision != e.saved_revision;
    }

    // ---- canvas input ------------------------------------------------------

    pub fn pointerDown(e: *Editor, pos: Vec2, button: canvas.Button, mods: canvas.Mods) Allocator.Error!void {
        e.settle();
        try e.cv.pointerDown(&e.doc, pos, button, mods);
        e.pressing = true;
        try e.syncTextEdit();
    }

    pub fn pointerMove(e: *Editor, pos: Vec2, mods: canvas.Mods) Allocator.Error!void {
        try e.cv.pointerMove(&e.doc, pos, mods);
    }

    pub fn pointerUp(e: *Editor, pos: Vec2, mods: canvas.Mods) Allocator.Error!void {
        if (!e.pressing) return;
        e.pressing = false;
        try e.cv.pointerUp(&e.doc, pos, mods);
    }

    pub fn doubleClick(e: *Editor, pos: Vec2) Allocator.Error!void {
        e.settle();
        e.cv.doubleClick(&e.doc, pos);
        try e.syncTextEdit();
    }

    /// Abandons the gesture under way (Esc, or a cancelled pointer).
    pub fn cancel(e: *Editor) void {
        if (!e.pressing) return;
        e.pressing = false;
        e.cv.cancel(&e.doc);
    }

    // ---- view ----------------------------------------------------------------

    /// Zooms about the center of a `size` viewport.
    pub fn zoomBy(e: *Editor, factor: f32, size: Vec2) void {
        e.cv.zoomAt(size.scale(0.5), factor);
    }

    /// 100%, about the center (⌘0).
    pub fn resetZoom(e: *Editor, size: Vec2) void {
        e.zoomBy(1 / e.cv.zoom, size);
    }

    /// The whole artboard in view, never past 100% (⌘1).
    pub fn zoomToFit(e: *Editor, size: Vec2) void {
        e.cv.fitArtboard(&e.doc, size);
    }

    /// Pans so layer `id` sits at `at`, at the same zoom, as a search hit
    /// does. The design doesn't change.
    pub fn centerOn(e: *Editor, id: Id, at: Vec2) Document.Error!void {
        const s = e.doc.find(id) orelse return error.UnknownShape;
        e.cv.pan = at.sub((Vec2{ .x = s.x + s.w / 2, .y = s.y + s.h / 2 }).scale(e.cv.zoom));
    }

    /// The best `limit` layers on every page whose name, or the component an
    /// instance places, holds `query`, as JSON `{total, hits}` with
    /// search.zig's fields. Changes nothing.
    pub fn search(e: *Editor, query: []const u8, limit: usize, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var arena: std.heap.ArenaAllocator = .init(e.gpa);
        defer arena.deinit();
        const r = layer_search.find(arena.allocator(), &e.doc, e.source, query, limit) catch return error.WriteFailed;
        var j: std.json.Stringify = .{ .writer = w };
        try j.write(.{ .total = r.total, .hits = r.hits });
    }

    // ---- text in place -------------------------------------------------------

    /// Opens the shape the canvas asked to edit (text placed, double-clicked).
    fn syncTextEdit(e: *Editor) Allocator.Error!void {
        const id = e.cv.edit_text orelse return;
        if (e.editing != id) try e.startTextEdit(id);
    }

    pub fn startTextEdit(e: *Editor, id: Id) Allocator.Error!void {
        e.commitText();
        const shape = e.doc.find(id) orelse return;
        e.edit_text.clearRetainingCapacity();
        try e.edit_text.appendSlice(e.gpa, shape.text);
        e.editing = id;
        e.cv.edit_text = id;
    }

    pub fn setEditText(e: *Editor, text: []const u8) Allocator.Error!void {
        if (e.editing == null) return;
        e.edit_text.clearRetainingCapacity();
        try e.edit_text.appendSlice(e.gpa, text);
    }

    /// Writes the edited text to its shape as one undo step and closes the
    /// field. An emptied text shape is removed, as design tools do.
    pub fn commitText(e: *Editor) void {
        e.cv.edit_text = null;
        const id = e.editing orelse return;
        e.editing = null;
        const t = e.edit_text.items;
        const shape = e.doc.find(id) orelse return;
        if (std.mem.trim(u8, t, " \t\r\n").len == 0) {
            e.doc.remove(id) catch {};
        } else if (!std.mem.eql(u8, t, shape.text)) {
            e.doc.setText(id, t) catch {};
        }
    }

    /// Closes what is open before another action, as native does before a
    /// click, undo or file action: a group of updates, and a text edit.
    fn settle(e: *Editor) void {
        e.endEdit();
        e.commitText();
    }

    // ---- commands ------------------------------------------------------------

    pub fn undo(e: *Editor) Allocator.Error!void {
        if (e.pressing) return;
        e.settle();
        _ = try e.doc.undo();
    }

    pub fn redo(e: *Editor) Allocator.Error!void {
        if (e.pressing) return;
        e.settle();
        _ = try e.doc.redo();
    }

    /// The selection or one layer (`id`) one step or all the way up or down.
    pub fn arrange(e: *Editor, id: ?Id, how: document.Arrange) document.Document.Error!void {
        if (id) |i| return e.doc.arrange(i, how);
        try e.doc.arrangeSelection(how);
    }

    pub const SelectMode = enum(u8) { replace, add, toggle, range };

    pub fn select(e: *Editor, id: Id, mode: SelectMode) Document.Error!void {
        if (e.doc.indexOf(id) == null) return error.UnknownShape;
        switch (mode) {
            .replace => try e.doc.select(id),
            .add => try e.doc.addToSelection(id),
            .toggle => try e.doc.toggleSelected(id),
            .range => try e.doc.selectRange(id),
        }
    }

    // ---- updates -------------------------------------------------------------

    /// Starts a group of updates that make one undo step until `endEdit`:
    /// a slider drag, a typing burst, a label scrub.
    pub fn beginEdit(e: *Editor) void {
        e.endEdit();
        e.grouping = true;
    }

    pub fn endEdit(e: *Editor) void {
        e.grouping = false;
        e.closeEdit();
    }

    fn closeEdit(e: *Editor) void {
        if (!e.owns_edit) return;
        e.owns_edit = false;
        e.doc.endEdit();
    }

    /// Opens the undo step for a real change, unless one is open already.
    fn openEdit(e: *Editor) Allocator.Error!void {
        if (e.doc.editing) return;
        try e.doc.beginEdit();
        e.owns_edit = true;
    }

    /// Ends one `update` or `setDocument` call: its step stays open while a
    /// group is.
    pub fn endUpdate(e: *Editor) void {
        if (!e.grouping) e.closeEdit();
    }

    pub const Value = union(enum) { num: f32, color: ?Color, str: []const u8, flag: bool, text_align: document.TextAlign };

    /// Sets `prop` on shape `id`, or on every selected shape that has it when
    /// `id` is null, clamped as the inspector clamps it. Call `endUpdate`
    /// after the last property of one update.
    pub fn set(e: *Editor, id: ?Id, prop: Prop, v: Value) Document.Error!void {
        if (v == .num and !std.math.isFinite(v.num)) return;
        if (id) |one| {
            if (e.doc.indexOf(one) == null) return error.UnknownShape;
            return e.setOne(one, prop, v);
        }
        // Ids first: setName and setText keep the selection, but copy it so
        // writes cannot disturb the loop.
        const ids = try e.gpa.dupe(Id, e.doc.selection.items);
        defer e.gpa.free(ids);
        for (ids) |one| if (e.doc.indexOf(one) != null) try e.setOne(one, prop, v);
    }

    fn setOne(e: *Editor, id: Id, prop: Prop, v: Value) Document.Error!void {
        const s = e.doc.find(id).?;
        if (!applies(s, prop) or !differs(s, prop, v)) return;
        try e.openEdit();
        switch (prop) {
            // X and Y carry a frame's children along.
            .x => try e.doc.moveTo(id, clamp(prop, v.num), s.y),
            .y => try e.doc.moveTo(id, s.x, clamp(prop, v.num)),
            .name => try e.doc.setName(id, v.str),
            .text => try e.doc.setText(id, v.str),
            else => {
                const shape = try e.doc.edit(id);
                switch (prop) {
                    .fill => shape.fill = v.color,
                    .stroke => shape.stroke = v.color,
                    .text_align => shape.text_align = v.text_align,
                    .visible => shape.visible = v.flag,
                    .locked => shape.locked = v.flag,
                    else => numberSlot(shape, prop).* = clamp(prop, v.num),
                }
            },
        }
    }

    /// Changes the artboard: positive sizes, any background.
    pub fn setDocument(e: *Editor, width: ?f32, height: ?f32, background: ?Color, set_background: bool) Allocator.Error!void {
        const w = if (width) |v| (if (std.math.isFinite(v)) @max(1, v) else e.doc.width) else e.doc.width;
        const h = if (height) |v| (if (std.math.isFinite(v)) @max(1, v) else e.doc.height) else e.doc.height;
        const bg = if (set_background) background else e.doc.background;
        if (w == e.doc.width and h == e.doc.height and std.meta.eql(bg, e.doc.background)) return;
        try e.openEdit();
        e.doc.width = w;
        e.doc.height = h;
        e.doc.background = bg;
    }

    // ---- keys ----------------------------------------------------------------

    /// The native shortcut table for one key press. `key` is a DOM
    /// `KeyboardEvent.key`, such as "z", "Z", "ArrowLeft" or " ".
    pub fn key(e: *Editor, name: []const u8, m: KeyMods, viewport: Vec2) Allocator.Error!KeyResult {
        var buf: [16]u8 = undefined;
        if (name.len > buf.len) return .unhandled;
        const k = std.ascii.lowerString(&buf, name);
        const cmd = m.ctrl and !m.alt;
        const plain = !m.ctrl and !m.alt;
        if (cmd) {
            const file: ?KeyResult = if (is(k, "s")) (if (m.shift) .save_as else .save) else if (m.shift and is(k, "e")) .export_png else if (m.shift) null else if (is(k, "o")) .open else if (is(k, "n")) .new else if (is(k, "e")) .export_svg else null;
            if (file) |f| {
                e.settle();
                return f;
            }
            if (!m.shift and is(k, "0")) return e.done(e.resetZoom(viewport));
            if (!m.shift and is(k, "1")) return e.done(e.zoomToFit(viewport));
            if (is(k, "=") or is(k, "+")) return e.done(e.zoomBy(1.25, viewport));
            if (!m.shift and is(k, "-")) return e.done(e.zoomBy(1.0 / 1.25, viewport));
        }
        if (e.editing != null) {
            if (plain and !m.shift and is(k, "escape")) return e.done(e.commitText());
            return .unhandled;
        }
        if (cmd) {
            if (is(k, "z")) return e.done(if (m.shift) try e.redo() else try e.undo());
            if (!m.shift and is(k, "y")) return e.done(try e.redo());
            if (!m.shift and is(k, "a")) return e.done(try e.doc.selectAll());
            if (!m.shift and is(k, "d")) return e.done(try e.doc.duplicateSelection());
            return .unhandled;
        }
        if (!plain) return .unhandled;
        if (is(k, " ")) return e.done(e.cv.setSpace(true));
        const arrows = [_]struct { []const u8, f32, f32 }{ .{ "ArrowLeft", -1, 0 }, .{ "ArrowRight", 1, 0 }, .{ "ArrowUp", 0, -1 }, .{ "ArrowDown", 0, 1 } };
        for (arrows) |a| if (is(name, a[0])) {
            const step: f32 = if (m.shift) 10 else 1;
            return e.done(try e.cv.nudge(&e.doc, a[1] * step, a[2] * step));
        };
        if (m.shift) return .unhandled;
        if (is(k, "v")) return e.setTool(.select);
        if (is(k, "r")) return e.setTool(.rect);
        if (is(k, "o") or is(k, "e")) return e.setTool(.ellipse);
        if (is(k, "t")) return e.setTool(.text);
        if (is(k, "backspace") or is(k, "delete")) return e.done(try e.cv.deleteSelection(&e.doc));
        if (is(k, "escape")) {
            if (e.pressing) {
                e.cancel();
            } else {
                e.doc.clearSelection();
                e.cv.tool = .select;
            }
            return .handled;
        }
        if (is(k, "enter")) {
            if (e.doc.primarySelected()) |p| if (p.kind == .text) try e.startTextEdit(p.id);
            return .handled;
        }
        return .unhandled;
    }

    pub fn keyUp(e: *Editor, name: []const u8) bool {
        if (!is(name, " ")) return false;
        e.cv.setSpace(false);
        return true;
    }

    fn setTool(e: *Editor, tool: canvas.Tool) KeyResult {
        e.cv.tool = tool;
        return .handled;
    }

    fn done(_: *Editor, _: void) KeyResult {
        return .handled;
    }

    // ---- pages ---------------------------------------------------------------

    /// Switches to page `i`, keeping where the canvas looked at the page it
    /// leaves. Returns whether page `i` had a view to return to; without one
    /// the canvas keeps its view, and the UI fits the artboard.
    pub fn showPage(e: *Editor, i: usize) !bool {
        if (i >= e.doc.pageCount()) return error.UnknownPage;
        if (i == e.doc.page) return true;
        e.cancel();
        e.settle();
        try e.views.put(e.gpa, e.doc.pageId(e.doc.page), .{ .pan = e.cv.pan, .zoom = e.cv.zoom });
        e.doc.showPage(i);
        return e.enterPage();
    }

    /// A fresh canvas on the page in view, at its last view if it has one:
    /// the pointer state and hover of the last page do not carry over.
    fn enterPage(e: *Editor) bool {
        e.cv = .{ .space = e.cv.space, .tool = e.cv.tool, .pan = e.cv.pan, .zoom = e.cv.zoom };
        const v = e.views.get(e.doc.pageId(e.doc.page)) orelse return false;
        e.cv.pan = v.pan;
        e.cv.zoom = v.zoom;
        return true;
    }

    /// Adds a page named "Page N" after the others and shows it.
    pub fn addPage(e: *Editor) !void {
        var buf: [32]u8 = undefined;
        const i = try e.doc.addPage(e.doc.newPageName(&buf));
        _ = try e.showPage(i);
    }

    pub fn renamePage(e: *Editor, i: usize, name: []const u8) !void {
        if (i >= e.doc.pageCount()) return error.UnknownPage;
        try e.doc.renamePage(i, name);
    }

    /// Removes page `i`. Removing the page in view shows the one the
    /// document moves to; returns whether it had a view to return to.
    pub fn removePage(e: *Editor, i: usize) !bool {
        if (i >= e.doc.pageCount()) return error.UnknownPage;
        if (e.doc.pageCount() == 1) return error.LastPage;
        if (i != e.doc.page) {
            _ = e.views.remove(e.doc.pageId(i));
            try e.doc.removePage(i);
            return true;
        }
        e.cancel();
        e.settle();
        try e.doc.removePage(i);
        return e.enterPage();
    }

    pub fn movePage(e: *Editor, from: usize, to: usize) !void {
        const n = e.doc.pageCount();
        if (from >= n or to >= n) return error.UnknownPage;
        e.doc.movePage(from, to);
    }

    // ---- files ---------------------------------------------------------------

    fn replaceDocument(e: *Editor, doc: Document, source: *storage.Source) void {
        e.grouping = false;
        e.owns_edit = false;
        e.editing = null;
        e.pressing = false;
        e.doc.deinit();
        e.doc = doc;
        e.designs += 1;
        e.source.destroy();
        e.source = source;
        const space = e.cv.space;
        e.cv = .{ .space = space };
        e.views.clearRetainingCapacity();
        e.saved_revision = e.doc.revision;
    }

    pub fn newDocument(e: *Editor) Allocator.Error!void {
        e.replaceDocument(Document.init(e.gpa), try storage.newSource(e.gpa));
    }

    pub fn exampleDocument(e: *Editor) Allocator.Error!void {
        var doc = try Document.example(e.gpa);
        errdefer doc.deinit();
        e.replaceDocument(doc, try storage.newSource(e.gpa));
    }

    /// Opens a .kw design. On failure the current design stays, and
    /// `message` gets the native status text, such as
    /// "Couldn't open a.kw: damaged (line 3)".
    pub fn load(e: *Editor, bytes: []const u8, name: []const u8, message: *std.Io.Writer) error{ Failed, WriteFailed }!void {
        var diag: storage.Diagnostics = .{};
        const opened = storage.open(e.gpa, bytes, &diag) catch |err| {
            try message.print("Couldn't open {s}: ", .{name});
            try storage.printReason(message, err, &diag);
            try storage.printWhere(message, &diag);
            return error.Failed;
        };
        e.replaceDocument(opened.doc, opened.source);
    }

    /// Writes the design, keeping the tokens, nesting and components it was
    /// opened with.
    pub fn save(e: *Editor, w: *std.Io.Writer) std.Io.Writer.Error!void {
        e.settle();
        storage.save(&e.doc, e.source, w) catch |err| switch (err) {
            error.OutOfMemory => return error.WriteFailed,
            error.WriteFailed => |x| return x,
        };
    }

    pub fn markSaved(e: *Editor) void {
        e.saved_revision = e.doc.revision;
    }

    pub fn exportSvg(e: *Editor, w: *std.Io.Writer) std.Io.Writer.Error!void {
        e.settle();
        svg.write(e.gpa, w, &e.doc) catch |err| switch (err) {
            error.OutOfMemory => return error.WriteFailed,
            else => |we| return we,
        };
    }

    /// Layer `id` with everything in it, for JavaScript to draw as a PNG at
    /// `pixels` a design unit: an SVG with room for all the layer draws, its
    /// `width` and `height`, and the edges of the layer's own `box` in it.
    /// The picture is cut to that box and whatever is drawn around it.
    pub fn exportLayer(e: *Editor, id: Id, pixels: f32, w: *std.Io.Writer) Document.Error!void {
        e.settle();
        var arena: std.heap.ArenaAllocator = .init(e.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var part = try layer.only(a, &e.doc, id);
        // Text without a fill takes the ink renderer.js gives it.
        for (part.shapes.items) |*s| if (s.kind == .text and s.fill == null) {
            s.fill = .hex(0x111111);
        };
        const root = part.find(id).?;
        const box: canvas.Rect = .fromPoints(.{ .x = root.x, .y = root.y }, .{ .x = root.x + root.w, .y = root.y + root.h });
        const frame: layer.Frame = .init(box, try svg.extent(a, &part, box, fonts), pixels);
        const width: usize = @intFromFloat(@round(frame.view.w * frame.scale));
        const height: usize = @intFromFloat(@round(frame.view.h * frame.scale));
        var drawn: std.Io.Writer.Allocating = .init(a);
        svg.writeView(a, &drawn.writer, &part, frame.view, frame.scale, fonts) catch return error.OutOfMemory;
        var j: std.json.Stringify = .{ .writer = w };
        j.write(.{ .width = width, .height = height, .box = frame.edges(width, height), .svg = drawn.written() }) catch return error.OutOfMemory;
    }

    // ---- state ---------------------------------------------------------------

    /// Everything the UI and the renderer draw from, as one JSON object.
    pub fn writeState(e: *Editor, revision: u64, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var j: std.json.Stringify = .{ .writer = w };
        const d = &e.doc;
        try j.beginObject();
        try j.objectField("revision");
        try j.write(revision);
        try j.objectField("doc");
        try j.write(.{ .width = d.width, .height = d.height, .background = rgba(d.background) });
        // Every page, in order; `page` is the index of the one in view,
        // which `doc` and `shapes` describe.
        try j.objectField("pages");
        try j.beginArray();
        for (0..d.pageCount()) |i| try j.write(.{ .id = d.pageId(i), .name = d.pageName(i) });
        try j.endArray();
        try j.objectField("page");
        try j.write(d.page);
        try j.objectField("shapes");
        try j.beginArray();
        const shown = d.shown(e.gpa) catch return error.WriteFailed;
        defer e.gpa.free(shown);
        const clips = d.clips(e.gpa) catch return error.WriteFailed;
        defer e.gpa.free(clips);
        var arena: std.heap.ArenaAllocator = .init(e.gpa);
        defer arena.deinit();
        for (d.shapes.items, shown, clips) |s, show, clip| try j.write(.{
            .id = s.id,
            .kind = s.kind,
            .name = s.name,
            .x = s.x,
            .y = s.y,
            .w = s.w,
            .h = s.h,
            .fill = rgba(s.fill),
            .stroke = rgba(s.stroke),
            .strokeWidth = s.stroke_width,
            .opacity = s.opacity,
            .cornerRadius = s.corner_radius,
            // What shows of the shape in frames that clip, or null.
            .clip = clip,
            .path = if (s.kind == .vector) s.path else null,
            .strokeDash = s.stroke_dash,
            .strokeGap = s.stroke_gap,
            .strokeRound = s.stroke_round,
            // The same for every shape with the same picture, whose data
            // `image` gives: too large to send with every change.
            .image = if (s.image.len > 0) [2]usize{ e.designs, @intFromPtr(s.image.ptr) } else null,
            .imageFit = s.image_fit,
            .fade = [4]f32{ s.fade_top, s.fade_bottom, s.fade_left, s.fade_right },
            // Bottom first, in units from the shape's top left; loading
            // checks them, and one that fails draws nothing.
            .gradients = gradient.parse(arena.allocator(), s.gradient, s.w, s.h) catch |err| switch (err) {
                error.InvalidGradient => &.{},
                error.OutOfMemory => return error.WriteFailed,
            },
            .shadow = rgba(s.shadow),
            .shadowX = s.shadow_x,
            .shadowY = s.shadow_y,
            .shadowBlur = s.shadow_blur,
            .text = s.text,
            .fontSize = s.font_size,
            .lineHeight = s.line_height,
            .wrap = s.wrap,
            .strongWeight = s.strong_weight,
            .underlineThickness = s.underline_thickness,
            .textAlign = s.text_align,
            .visible = s.visible,
            // Visible, in frames that are too.
            .shown = show,
            .locked = s.locked,
        });
        try j.endArray();
        try j.objectField("selection");
        try j.write(d.selection.items);
        try j.objectField("tool");
        try j.write(e.cv.tool);
        try j.objectField("view");
        try j.write(.{ .panX = e.cv.pan.x, .panY = e.cv.pan.y, .zoom = e.cv.zoom });
        try j.objectField("canUndo");
        try j.write(d.canUndo());
        try j.objectField("canRedo");
        try j.write(d.canRedo());
        try j.objectField("dirty");
        try j.write(e.dirty());
        try j.objectField("editing");
        if (e.editing) |id| try j.write(.{ .id = id, .text = e.edit_text.items }) else try j.write(null);
        const f = e.cv.feedback(d);
        try j.objectField("feedback");
        try j.write(.{
            .hover = f.hover,
            .selection = f.selection,
            .handles = f.handles,
            .showHandles = f.show_handles,
            .marquee = f.marquee,
            .cursor = f.cursor,
            .editText = f.edit_text,
            // Distances from the selection to the hovered shape, in screen
            // pixels; each guide's `value` stays in document units.
            .measure = .{ .guides = f.measure.items(), .overlap = f.measure.overlap },
        });
        try j.endObject();
    }
};

fn is(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// Wider than u8: std.json writes a u8 array that is valid UTF-8, such as
/// a dark translucent color, as a string.
fn rgba(c: ?Color) ?[4]u16 {
    const v = c orelse return null;
    return .{ v.r, v.g, v.b, v.a };
}

/// Text properties belong to text shapes and the radius to rectangles, as
/// in the inspector; the rest to every shape.
fn applies(s: *const Shape, prop: Prop) bool {
    return switch (prop) {
        .text, .font_size, .text_align => s.kind == .text,
        .corner_radius => s.kind == .rect,
        else => true,
    };
}

fn differs(s: *Shape, prop: Prop, v: Editor.Value) bool {
    return switch (prop) {
        .name => !is(s.name, v.str),
        .text => !is(s.text, v.str),
        .fill => !std.meta.eql(s.fill, v.color),
        .stroke => !std.meta.eql(s.stroke, v.color),
        .text_align => s.text_align != v.text_align,
        .visible => s.visible != v.flag,
        .locked => s.locked != v.flag,
        else => numberSlot(s, prop).* != clamp(prop, v.num),
    };
}

fn numberSlot(s: *Shape, prop: Prop) *f32 {
    return switch (prop) {
        .x => &s.x,
        .y => &s.y,
        .w => &s.w,
        .h => &s.h,
        .corner_radius => &s.corner_radius,
        .opacity => &s.opacity,
        .font_size => &s.font_size,
        .stroke_width => &s.stroke_width,
        else => unreachable,
    };
}

/// The inspector's limits, plus a stroke width that is never negative, as
/// .kw files require.
fn clamp(prop: Prop, v: f32) f32 {
    return switch (prop) {
        .w, .h => @max(1, v),
        .corner_radius, .stroke_width => @max(0, v),
        .opacity => std.math.clamp(v, 0, 1),
        .font_size => std.math.clamp(v, 1, 999),
        else => v,
    };
}

// ---- WebAssembly exports ---------------------------------------------------

const wasm = struct {
    /// wasm_allocator only builds for WebAssembly. Native tests call these
    /// exports on `test_gpa`, which checks leaks and can fail on purpose.
    const gpa = if (builtin.is_test) test_gpa.allocator() else std.heap.wasm_allocator;
    var test_gpa: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    var editor: Editor = undefined;
    var ready = false;
    var out: std.Io.Writer.Allocating = .init(gpa);
    /// Grows with every call that may have changed what `kw_state` shows.
    var counter: u64 = 1;

    fn changed() void {
        counter += 1;
    }

    /// The output buffer could not hold a failure message: memory ran out.
    var out_of_memory = false;
    const out_of_memory_message = "Out of memory";

    fn clearOut() void {
        out.clearRetainingCapacity();
        out_of_memory = false;
    }

    /// 0, or -1 with `message` in the output buffer.
    fn fail(comptime message: []const u8) i32 {
        clearOut();
        out.writer.writeAll(message) catch {
            out_of_memory = true;
        };
        return -1;
    }

    fn status(r: anyerror!void) i32 {
        changed();
        r catch |err| return switch (err) {
            error.OutOfMemory => fail("Out of memory"),
            error.UnknownShape => fail("No shape with that id"),
            error.UnknownPage => fail("No page with that number"),
            error.LastPage => fail("A design keeps at least one page"),
            error.InvalidPageName => fail("A page name can't be empty or have line breaks"),
            error.PageNameTaken => fail("Another page has that name"),
            else => fail("Failed"),
        };
        return 0;
    }

    fn bytes(ptr: [*]const u8, len: usize) []const u8 {
        return if (len == 0) "" else ptr[0..len];
    }

    fn mods(bits: u32) canvas.Mods {
        return .{ .shift = bits & 1 != 0, .alt = bits & 2 != 0, .ctrl = bits & 4 != 0, .space = bits & 8 != 0 };
    }

    fn optId(id: u32) ?Id {
        return if (id == 0) null else id;
    }

    fn color(present: bool, r: u8, g: u8, b: u8, a: u8) ?Color {
        return if (present) .{ .r = r, .g = g, .b = b, .a = a } else null;
    }

    /// Fills the output buffer with `write`'s bytes and returns their length.
    fn produce(comptime write: anytype) i32 {
        changed();
        clearOut();
        write(&editor, &out.writer) catch return fail("Out of memory");
        return @intCast(out.written().len);
    }

    pub fn init() callconv(.c) i32 {
        if (ready) return 0;
        editor = Editor.init(gpa) catch return fail("Out of memory");
        ready = true;
        return 0;
    }
    pub fn alloc(len: usize) callconv(.c) ?[*]u8 {
        const s = gpa.alloc(u8, @max(len, 1)) catch return null;
        return s.ptr;
    }
    pub fn free(ptr: [*]u8, len: usize) callconv(.c) void {
        gpa.free(ptr[0..@max(len, 1)]);
    }
    pub fn outPtr() callconv(.c) [*]const u8 {
        return if (out_of_memory) out_of_memory_message else out.written().ptr;
    }
    pub fn outLen() callconv(.c) usize {
        return if (out_of_memory) out_of_memory_message.len else out.written().len;
    }
    pub fn revision() callconv(.c) f64 {
        return @floatFromInt(counter);
    }
    pub fn state() callconv(.c) i32 {
        clearOut();
        editor.writeState(counter, &out.writer) catch return fail("Out of memory");
        return @intCast(out.written().len);
    }

    /// The `data:` URL of shape `id`'s picture. Changes nothing.
    pub fn image(id: u32) callconv(.c) i32 {
        clearOut();
        const i = editor.doc.indexOf(id) orelse return fail("No shape with that id");
        out.writer.writeAll(editor.doc.shapes.items[i].image) catch return fail("Out of memory");
        return @intCast(out.written().len);
    }

    pub fn pointerDown(x: f32, y: f32, button: u32, m: u32) callconv(.c) i32 {
        const b: canvas.Button = switch (button) {
            1 => .right,
            2 => .middle,
            else => .left,
        };
        return status(editor.pointerDown(.{ .x = x, .y = y }, b, mods(m)));
    }
    pub fn pointerMove(x: f32, y: f32, m: u32) callconv(.c) i32 {
        return status(editor.pointerMove(.{ .x = x, .y = y }, mods(m)));
    }
    pub fn pointerUp(x: f32, y: f32, m: u32) callconv(.c) i32 {
        return status(editor.pointerUp(.{ .x = x, .y = y }, mods(m)));
    }
    pub fn doubleClick(x: f32, y: f32) callconv(.c) i32 {
        return status(editor.doubleClick(.{ .x = x, .y = y }));
    }
    pub fn cancel() callconv(.c) i32 {
        return status(editor.cancel());
    }
    pub fn wheel(x: f32, y: f32, dx: f32, dy: f32, m: u32) callconv(.c) i32 {
        return status(editor.cv.wheel(.{ .x = x, .y = y }, dx, dy, mods(m)));
    }
    pub fn pinch(x: f32, y: f32, factor: f32) callconv(.c) i32 {
        if (!(factor > 0) or !std.math.isFinite(factor)) return 0;
        return status(editor.cv.pinch(.{ .x = x, .y = y }, factor));
    }
    pub fn setSpace(down: bool) callconv(.c) i32 {
        return status(editor.cv.setSpace(down));
    }
    pub fn setTool(tool: u32) callconv(.c) i32 {
        const t = std.enums.fromInt(canvas.Tool, tool) orelse return fail("Unknown tool");
        _ = editor.setTool(t);
        return status({});
    }
    pub fn zoomBy(factor: f32, w: f32, h: f32) callconv(.c) i32 {
        return status(editor.zoomBy(factor, .{ .x = w, .y = h }));
    }
    pub fn zoomToFit(w: f32, h: f32) callconv(.c) i32 {
        return status(editor.zoomToFit(.{ .x = w, .y = h }));
    }
    pub fn resetZoom(w: f32, h: f32) callconv(.c) i32 {
        return status(editor.resetZoom(.{ .x = w, .y = h }));
    }

    pub fn nudge(dx: f32, dy: f32) callconv(.c) i32 {
        return status(editor.cv.nudge(&editor.doc, dx, dy));
    }
    pub fn deleteSelection() callconv(.c) i32 {
        return status(editor.cv.deleteSelection(&editor.doc));
    }
    pub fn selectAll() callconv(.c) i32 {
        return status(editor.doc.selectAll());
    }
    pub fn duplicateSelection() callconv(.c) i32 {
        return status(editor.doc.duplicateSelection());
    }
    pub fn clearSelection() callconv(.c) i32 {
        return status(editor.doc.clearSelection());
    }
    pub fn undo() callconv(.c) i32 {
        return status(editor.undo());
    }
    pub fn redo() callconv(.c) i32 {
        return status(editor.redo());
    }
    pub fn select(id: u32, mode: u32) callconv(.c) i32 {
        const m = std.enums.fromInt(Editor.SelectMode, mode) orelse return fail("Unknown selection mode");
        return status(editor.select(id, m));
    }
    pub fn moveToIndex(id: u32, index: u32) callconv(.c) i32 {
        return status(editor.doc.moveToIndex(id, index));
    }
    pub fn moveLayer(id: u32, target: u32, above: bool) callconv(.c) i32 {
        return status(editor.doc.moveLayer(id, target, above));
    }
    pub fn arrange(id: u32, how: u32) callconv(.c) i32 {
        const a = std.enums.fromInt(document.Arrange, how) orelse return fail("Unknown arrangement");
        return status(editor.arrange(optId(id), a));
    }
    pub fn remove(id: u32) callconv(.c) i32 {
        return status(editor.doc.remove(id));
    }

    pub fn beginEdit() callconv(.c) i32 {
        return status(editor.beginEdit());
    }
    pub fn endEdit() callconv(.c) i32 {
        return status(editor.endEdit());
    }
    pub fn endUpdate() callconv(.c) i32 {
        return status(editor.endUpdate());
    }
    pub fn setNumber(id: u32, prop: u32, v: f32) callconv(.c) i32 {
        const p = std.enums.fromInt(Prop, prop) orelse return fail("Unknown property");
        return status(editor.set(optId(id), p, .{ .num = v }));
    }
    pub fn setColor(id: u32, prop: u32, present: bool, r: u8, g: u8, b: u8, a: u8) callconv(.c) i32 {
        const p = std.enums.fromInt(Prop, prop) orelse return fail("Unknown property");
        return status(editor.set(optId(id), p, .{ .color = color(present, r, g, b, a) }));
    }
    pub fn setString(id: u32, prop: u32, ptr: [*]const u8, len: usize) callconv(.c) i32 {
        const p = std.enums.fromInt(Prop, prop) orelse return fail("Unknown property");
        return status(editor.set(optId(id), p, .{ .str = bytes(ptr, len) }));
    }
    pub fn setFlag(id: u32, prop: u32, v: bool) callconv(.c) i32 {
        const p = std.enums.fromInt(Prop, prop) orelse return fail("Unknown property");
        return status(editor.set(optId(id), p, .{ .flag = v }));
    }
    pub fn setTextAlign(id: u32, how: u32) callconv(.c) i32 {
        const a = std.enums.fromInt(document.TextAlign, how) orelse return fail("Unknown alignment");
        return status(editor.set(optId(id), .text_align, .{ .text_align = a }));
    }
    /// Width and height <= 0 keep the current size.
    pub fn setDocument(w: f32, h: f32, set_background: bool, present: bool, r: u8, g: u8, b: u8, a: u8) callconv(.c) i32 {
        return status(editor.setDocument(
            if (w > 0) w else null,
            if (h > 0) h else null,
            color(present, r, g, b, a),
            set_background,
        ));
    }

    pub fn setEditText(ptr: [*]const u8, len: usize) callconv(.c) i32 {
        return status(editor.setEditText(bytes(ptr, len)));
    }
    pub fn clearEditText() callconv(.c) i32 {
        return status(editor.commitText());
    }
    /// A KeyResult.
    pub fn keyDown(ptr: [*]const u8, len: usize, m: u32, w: f32, h: f32) callconv(.c) i32 {
        changed();
        const km = mods(m);
        const r = editor.key(bytes(ptr, len), .{ .shift = km.shift, .alt = km.alt, .ctrl = km.ctrl }, .{ .x = w, .y = h }) catch return fail("Out of memory");
        return @intFromEnum(r);
    }
    pub fn keyUp(ptr: [*]const u8, len: usize) callconv(.c) i32 {
        changed();
        return @intFromBool(editor.keyUp(bytes(ptr, len)));
    }

    /// 1 when the page had a view to return to, 0 when the UI should fit
    /// the artboard, -1 on failure.
    fn viewed(r: anyerror!bool) i32 {
        const had_view = r catch |err| return status(err);
        changed();
        return @intFromBool(had_view);
    }
    pub fn showPage(i: u32) callconv(.c) i32 {
        return viewed(editor.showPage(i));
    }
    /// Reads only, so it leaves the revision alone.
    pub fn search(ptr: [*]const u8, len: usize, limit: u32) callconv(.c) i32 {
        clearOut();
        editor.search(bytes(ptr, len), limit, &out.writer) catch return fail("Out of memory");
        return @intCast(out.written().len);
    }
    pub fn centerOn(id: u32, x: f32, y: f32) callconv(.c) i32 {
        return status(editor.centerOn(id, .{ .x = x, .y = y }));
    }
    pub fn addPage() callconv(.c) i32 {
        return status(editor.addPage());
    }
    pub fn renamePage(i: u32, ptr: [*]const u8, len: usize) callconv(.c) i32 {
        return status(editor.renamePage(i, bytes(ptr, len)));
    }
    pub fn removePage(i: u32) callconv(.c) i32 {
        return viewed(editor.removePage(i));
    }
    pub fn movePage(from: u32, to: u32) callconv(.c) i32 {
        return status(editor.movePage(from, to));
    }

    pub fn newDocument() callconv(.c) i32 {
        return status(editor.newDocument());
    }
    pub fn exampleDocument() callconv(.c) i32 {
        return status(editor.exampleDocument());
    }
    pub fn load(ptr: [*]const u8, len: usize, name_ptr: [*]const u8, name_len: usize) callconv(.c) i32 {
        changed();
        clearOut();
        editor.load(bytes(ptr, len), bytes(name_ptr, name_len), &out.writer) catch |err| return switch (err) {
            error.Failed => -1,
            error.WriteFailed => fail("Out of memory"),
        };
        return 0;
    }
    pub fn save() callconv(.c) i32 {
        return produce(Editor.save);
    }
    pub fn markSaved() callconv(.c) i32 {
        return status(editor.markSaved());
    }
    pub fn exportSvg() callconv(.c) i32 {
        return produce(Editor.exportSvg);
    }
    pub fn exportLayer(id: u32, pixels: f32) callconv(.c) i32 {
        changed();
        clearOut();
        editor.exportLayer(id, pixels, &out.writer) catch |e| return status(e);
        return @intCast(out.written().len);
    }
};

/// What JavaScript measures in the fonts an exported layer is drawn in, in
/// CSS pixels: the width of `text`, and how far below the top of a line
/// `line` high the baseline is.
extern "env" fn kw_measure(text: [*]const u8, len: usize, family: [*]const u8, family_len: usize, size: f32, weight: f32, italic: bool) f32;
extern "env" fn kw_baseline(family: [*]const u8, family_len: usize, size: f32, weight: f32, italic: bool, line: f32) f32;

const fonts: svg.Fonts = if (builtin.target.cpu.arch.isWasm()) .{ .width = measuredWidth, .baseline = measuredBaseline } else .{ .width = text_layout.estimate };

fn measuredWidth(s: *const Shape, text: []const u8, strong: bool) f32 {
    const family = if (strong and s.strong_family.len > 0) s.strong_family else s.font_family;
    const size = if (strong and s.strong_size > 0) s.strong_size else s.font_size;
    const n: f32 = @floatFromInt(std.unicode.utf8CountCodepoints(text) catch text.len);
    return kw_measure(text.ptr, text.len, family.ptr, family.len, size, if (strong) s.strong_weight else s.font_weight, s.italic) + n * s.letter_spacing;
}

fn measuredBaseline(s: *const Shape) f32 {
    return kw_baseline(s.font_family.ptr, s.font_family.len, s.font_size, s.font_weight, s.italic, s.line_height * s.font_size);
}

comptime {
    if (builtin.target.cpu.arch.isWasm()) {
        // Every public function of `wasm`, as kw_snake_case.
        @setEvalBranchQuota(20_000);
        for (std.meta.declarations(wasm)) |name| @export(&@field(wasm, name), .{ .name = "kw_" ++ snake(name) });
    }
}

/// "pointerDown" -> "pointer_down", for the export names.
fn snake(comptime name: []const u8) []const u8 {
    comptime var s: []const u8 = "";
    inline for (name) |ch| s = s ++ if (std.ascii.isUpper(ch)) "_" ++ [_]u8{std.ascii.toLower(ch)} else [_]u8{ch};
    return s;
}

// ---- tests -------------------------------------------------------------------

const testing = std.testing;

fn testEditor() !Editor {
    var e = try Editor.init(testing.allocator);
    errdefer e.deinit();
    try e.newDocument();
    return e;
}

test "a group of updates is one undo step, and one that changes nothing is none" {
    var e = try testEditor();
    defer e.deinit();
    const a = try e.doc.addShape(.rect, 0, 0, 10, 10);
    const b = try e.doc.addShape(.text, 0, 0, 10, 10);
    try e.doc.selectAll();
    const steps = e.doc.undo_stack.items.len;

    e.beginEdit();
    try e.set(null, .opacity, .{ .num = 0.5 });
    e.endUpdate();
    try e.set(null, .opacity, .{ .num = 2 });
    try e.set(null, .corner_radius, .{ .num = -4 });
    e.endUpdate();
    e.endEdit();
    try testing.expectEqual(steps + 1, e.doc.undo_stack.items.len);
    try testing.expectEqual(1, e.doc.find(a).?.opacity);
    try testing.expectEqual(0, e.doc.find(a).?.corner_radius);
    // The radius is the rectangle's alone.
    try testing.expectEqual(0, e.doc.find(b).?.corner_radius);

    e.beginEdit();
    try e.set(a, .opacity, .{ .num = 1 });
    e.endEdit();
    try testing.expectEqual(steps + 1, e.doc.undo_stack.items.len);

    try e.undo();
    try testing.expectEqual(1, e.doc.find(a).?.opacity);
    try testing.expectEqual(8, e.doc.find(a).?.corner_radius);

    try e.setDocument(640, null, null, true);
    e.endUpdate();
    try testing.expectEqual(.{ 640, 800, null }, .{ e.doc.width, e.doc.height, e.doc.background });
    try e.undo();
    try testing.expectEqual(.{ 1280, 800, Color.hex(0xFFFFFF) }, .{ e.doc.width, e.doc.height, e.doc.background.? });
}

test "text edits commit before a click, and an emptied text shape goes" {
    var e = try testEditor();
    defer e.deinit();
    e.cv.tool = .text;
    try e.pointerDown(.{ .x = 50, .y = 50 }, .left, .{});
    try e.pointerUp(.{ .x = 50, .y = 50 }, .{});
    const id = e.editing.?;
    try testing.expectEqual(id, e.cv.feedback(&e.doc).edit_text.?);

    try e.setEditText("Hello");
    try e.pointerDown(.{ .x = 900, .y = 900 }, .left, .{});
    try e.pointerUp(.{ .x = 900, .y = 900 }, .{});
    try testing.expectEqual(null, e.editing);
    try testing.expectEqualStrings("Hello", e.doc.find(id).?.text);

    try e.select(id, .replace);
    try testing.expectEqual(.handled, try e.key("Enter", .{}, .{}));
    try e.setEditText("  \n");
    try testing.expectEqual(.save, try e.key("s", .{ .ctrl = true }, .{}));
    try testing.expectEqual(null, e.doc.indexOf(id));
}

test "keys follow the native shortcut table" {
    var e = try testEditor();
    defer e.deinit();
    const vp: Vec2 = .{ .x = 800, .y = 600 };
    try testing.expectEqual(.handled, try e.key("R", .{}, vp));
    try testing.expectEqual(.rect, e.cv.tool);
    try testing.expectEqual(.unhandled, try e.key("R", .{ .shift = true }, vp));
    try e.pointerDown(.{ .x = 10, .y = 10 }, .left, .{});
    try e.pointerUp(.{ .x = 10, .y = 10 }, .{});
    const id = e.doc.selection.items[0];
    try testing.expectEqual(.handled, try e.key("ArrowRight", .{ .shift = true }, vp));
    try testing.expectEqual(-30, e.doc.find(id).?.x);
    try testing.expectEqual(.handled, try e.key("z", .{ .ctrl = true }, vp));
    try testing.expectEqual(-40, e.doc.find(id).?.x);
    try testing.expectEqual(.handled, try e.key("Z", .{ .ctrl = true, .shift = true }, vp));
    try testing.expectEqual(-30, e.doc.find(id).?.x);
    try testing.expectEqual(.save_as, try e.key("S", .{ .ctrl = true, .shift = true }, vp));
    try testing.expectEqual(.export_svg, try e.key("e", .{ .ctrl = true }, vp));
    try testing.expectEqual(.export_png, try e.key("E", .{ .ctrl = true, .shift = true }, vp));
    try testing.expectEqual(.handled, try e.key("Backspace", .{}, vp));
    try testing.expectEqual(0, e.doc.shapes.items.len);
}

test "a damaged design names its line and keeps the open one" {
    var e = try Editor.init(testing.allocator);
    defer e.deinit();
    var msg: std.Io.Writer.Allocating = .init(testing.allocator);
    defer msg.deinit();
    const n = e.doc.shapes.items.len;
    try testing.expectError(error.Failed, e.load("kannwas 2\n\nb = frame {fill: #12}\n", "a.kw", &msg.writer));
    try testing.expectEqualStrings("Couldn't open a.kw: damaged (line 3)", msg.written());
    try testing.expectEqual(n, e.doc.shapes.items.len);
    msg.clearRetainingCapacity();
    // Other format versions are refused the same way.
    try testing.expectError(error.Failed, e.load("kannwas 99\n\nb = frame {width: 10, height: 10}\n", "old.kw", &msg.writer));
    try testing.expectEqualStrings("Couldn't open old.kw: uses a format version this kann-was can't read (line 1)", msg.written());
    try testing.expectEqual(n, e.doc.shapes.items.len);
    msg.clearRetainingCapacity();

    var saved: std.Io.Writer.Allocating = .init(testing.allocator);
    defer saved.deinit();
    try e.set(e.doc.shapes.items[0].id, .x, .{ .num = 3 });
    e.endUpdate();
    try testing.expect(e.dirty());
    try e.save(&saved.writer);
    e.markSaved();
    try testing.expect(!e.dirty());
    try e.load(saved.written(), "b.kw", &msg.writer);
    try testing.expectEqual(3, e.doc.shapes.items[0].x);
    try testing.expect(!e.dirty() and !e.doc.canUndo());
}

test "a version 2 design reopens with its references and saves them back" {
    var e = try Editor.init(testing.allocator);
    defer e.deinit();
    var msg: std.Io.Writer.Allocating = .init(testing.allocator);
    defer msg.deinit();
    const v2 = "kannwas 2\n\nc = tokens {\n  ink: #111111\n}\n\nb = frame {left: 1, top: 2, width: 3, height: 4, fill: c.ink}\n";
    try testing.expectError(error.Failed, e.load("kannwas 2\n\nb = frame {fill: c.ivory}\n", "x.kw", &msg.writer));
    try testing.expectEqualStrings("Couldn't open x.kw: refers to unknown c.ivory (line 3)", msg.written());

    try e.load(v2, "y.kw", &msg.writer);
    const kept = e.source;
    msg.clearRetainingCapacity();
    try testing.expectError(error.Failed, e.load("kannwas 2\nimport \"a.kw\" as A\n", "z.kw", &msg.writer));
    try testing.expectEqualStrings("Couldn't open z.kw: imports other files, which only the desktop editor can read (line 2)", msg.written());
    // A failed open keeps the open design and its source.
    try testing.expectEqual(kept, e.source);

    var saved: std.Io.Writer.Allocating = .init(testing.allocator);
    defer saved.deinit();
    try e.set(e.doc.shapes.items[0].id, .x, .{ .num = 5 });
    e.endUpdate();
    try e.save(&saved.writer);
    try testing.expectEqualStrings("kannwas 2\n\nc = tokens {\n  ink: #111111\n}\n\nb = frame {left: 5, top: 2, width: 3, height: 4, fill: c.ink}\n", saved.written());

    // A new design saves as version 2 too.
    try e.newDocument();
    _ = try e.doc.addShape(.rect, 1, 2, 3, 4);
    saved.clearRetainingCapacity();
    try e.save(&saved.writer);
    try testing.expect(std.mem.startsWith(u8, saved.written(), "kannwas 2\n"));
    try e.load(saved.written(), "new.kw", &msg.writer);
    try testing.expectEqual(1, e.doc.shapes.items.len);
}

test "a search lists layers of every page as JSON, and going to one changes only the view" {
    var e = try testEditor();
    defer e.deinit();
    const text = try std.Io.Dir.cwd().readFileAlloc(testing.io, "examples/pages.kw", testing.allocator, .unlimited);
    defer testing.allocator.free(text);
    var message: std.Io.Writer.Allocating = .init(testing.allocator);
    defer message.deinit();
    try e.load(text, "pages.kw", &message.writer);
    const revision = e.doc.revision;

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try e.search("button", 2, &out.writer);
    const Found = struct { total: usize, hits: []const struct { page: usize, id: Id, name: []const u8, role: []const u8, component: []const u8, path: []const u8, nth: u32, of: u32 } };
    const parsed = try std.json.parseFromSlice(Found, testing.allocator, out.written(), .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    // The component, then the instances placing it, two of three shown.
    try testing.expectEqual(3, parsed.value.total);
    try testing.expectEqual(2, parsed.value.hits.len);
    try testing.expectEqualStrings("component", parsed.value.hits[0].role);
    try testing.expectEqual(2, parsed.value.hits[0].page);
    const submit = parsed.value.hits[1];
    try testing.expectEqualStrings("instance", submit.role);
    try testing.expectEqualStrings("button", submit.component);
    try testing.expectEqual(0, submit.page);

    // Going there: the page, the layer alone, and the view centered on it.
    _ = try e.showPage(2);
    _ = try e.showPage(submit.page);
    try e.select(submit.id, .replace);
    e.cv.zoom = 0.5;
    try e.centerOn(submit.id, .{ .x = 400, .y = 300 });
    const s = e.doc.find(submit.id).?;
    try testing.expectEqual(Vec2{ .x = 400, .y = 300 }, e.cv.toScreen(.{ .x = s.x + s.w / 2, .y = s.y + s.h / 2 }));
    try testing.expectEqual(revision, e.doc.revision);
    try testing.expect(!e.doc.canUndo());
    try testing.expectError(error.UnknownShape, e.centerOn(9999, .{ .x = 0, .y = 0 }));
}

test "each page keeps its layers, view and undo history, and every page reopens" {
    var e = try testEditor();
    defer e.deinit();
    const a = try e.doc.addShape(.rect, 10, 10, 50, 50);
    try e.set(a, .x, .{ .num = 20 });
    e.endUpdate();
    e.cv.zoom = 2;
    e.cv.pan = .{ .x = 7, .y = 8 };

    try e.addPage();
    try testing.expectEqual(1, e.doc.page);
    try testing.expectEqualStrings("Page 2", e.doc.pageName(1));
    try testing.expectEqual(0, e.doc.shapes.items.len);
    try testing.expect(!e.doc.canUndo());
    const b = try e.doc.addShape(.text, 1, 2, 300, 40);
    try e.renamePage(1, "Detail");
    try testing.expectError(error.PageNameTaken, e.renamePage(1, "Page 1"));
    try testing.expectError(error.InvalidPageName, e.renamePage(1, "Two\nlines"));
    try testing.expectError(error.UnknownPage, e.showPage(2));
    e.cv.zoom = 3;
    // A text field open on the page left commits there.
    try e.startTextEdit(b);
    try e.setEditText("Typed on Detail");

    try testing.expect(try e.showPage(0));
    try testing.expectEqual(null, e.editing);
    try testing.expectEqual(.{ 2, 7, 8 }, .{ e.cv.zoom, e.cv.pan.x, e.cv.pan.y });
    try testing.expectEqual(a, e.doc.shapes.items[0].id);
    try e.undo();
    try testing.expectEqual(10, e.doc.find(a).?.x);
    try testing.expect(try e.showPage(1));
    try testing.expectEqual(3, e.cv.zoom);
    try testing.expectEqualStrings("Typed on Detail", e.doc.find(b).?.text);

    // The state JSON lists the pages and the one in view.
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try e.writeState(1, &out.writer);
    const State = struct { pages: []const struct { id: u32, name: []const u8 }, page: usize };
    const parsed = try std.json.parseFromSlice(State, testing.allocator, out.written(), .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try testing.expectEqual(2, parsed.value.pages.len);
    try testing.expectEqualStrings("Page 1", parsed.value.pages[0].name);
    try testing.expectEqualStrings("Detail", parsed.value.pages[1].name);
    try testing.expectEqual(1, parsed.value.page);
    try testing.expect(parsed.value.pages[0].id != parsed.value.pages[1].id);

    // Saved and reopened, every page comes back; the design opens on the
    // first, and the others have no view yet, so the UI fits them.
    out.clearRetainingCapacity();
    try e.save(&out.writer);
    var msg: std.Io.Writer.Allocating = .init(testing.allocator);
    defer msg.deinit();
    try e.load(out.written(), "pages.kw", &msg.writer);
    try testing.expect(!e.dirty());
    try testing.expectEqual(2, e.doc.pageCount());
    try testing.expectEqual(0, e.doc.page);
    try testing.expectEqual(1, e.doc.shapes.items.len);
    try testing.expectEqual(10, e.doc.shapes.items[0].x);
    try testing.expect(!try e.showPage(1));
    try testing.expectEqualStrings("Detail", e.doc.pageName(1));
    try testing.expectEqualStrings("Typed on Detail", e.doc.shapes.items[0].text);

    // Removing the page in view shows the one left, at its view.
    e.cv.zoom = 5;
    try testing.expect(try e.removePage(1));
    try testing.expectEqual(1, e.doc.pageCount());
    try testing.expect(e.cv.zoom != 5);
    try testing.expectEqual(.rect, e.doc.shapes.items[0].kind);
    try testing.expect(e.dirty());
    try testing.expectError(error.LastPage, e.removePage(0));

    // Removing another page keeps the one in view as it is.
    try e.load(out.written(), "pages.kw", &msg.writer);
    e.cv.zoom = 3;
    try testing.expect(try e.removePage(1));
    try testing.expectEqual(1, e.doc.pageCount());
    try testing.expectEqual(3, e.cv.zoom);
    try testing.expectEqual(10, e.doc.shapes.items[0].x);
    try testing.expectError(error.UnknownPage, e.removePage(4));
}

test "a design without pages saves back without them" {
    var e = try Editor.init(testing.allocator);
    defer e.deinit();
    var msg: std.Io.Writer.Allocating = .init(testing.allocator);
    defer msg.deinit();
    const plain = "kannwas 2\n\nb = frame {left: 1, top: 2, width: 3, height: 4}\n";
    try e.load(plain, "plain.kw", &msg.writer);
    try testing.expectEqual(1, e.doc.pageCount());
    var saved: std.Io.Writer.Allocating = .init(testing.allocator);
    defer saved.deinit();
    try e.save(&saved.writer);
    try testing.expectEqualStrings(plain, saved.written());

    // A second page writes both as pages, and the first keeps its layer.
    try e.addPage();
    saved.clearRetainingCapacity();
    try e.save(&saved.writer);
    try testing.expect(std.mem.find(u8, saved.written(), "page \"Page 1\"") != null);
    try e.load(saved.written(), "plain.kw", &msg.writer);
    try testing.expectEqual(2, e.doc.pageCount());
    try testing.expectEqual(1, e.doc.shapes.items.len);
}

test "kw_ page calls name what went wrong" {
    kwOpen(null);
    defer kwClose();
    try testing.expectEqual(0, wasm.init());
    try testing.expectEqual(0, wasm.newDocument());
    try expectFail(wasm.removePage(0), "A design keeps at least one page");
    try expectFail(wasm.showPage(1), "No page with that number");
    try testing.expectEqual(0, wasm.addPage());
    try expectFail(withString(wasm.renamePage, .{@as(u32, 1)}, "Page 1"), "Another page has that name");
    try expectFail(withString(wasm.renamePage, .{@as(u32, 1)}, ""), "A page name can't be empty or have line breaks");
    try expectFail(wasm.movePage(0, 2), "No page with that number");
    try testing.expectEqual(0, wasm.movePage(1, 0));
    try testing.expectEqualStrings("Page 2", wasm.editor.doc.pageName(0));
    // The page in view moves with it, and the one left keeps its view.
    try testing.expectEqual(0, wasm.editor.doc.page);
    try testing.expectEqual(1, wasm.showPage(1));
}

test "export numbers match what web/bridge.js sends" {
    // The tables in bridge.js, by position.
    const props = [_][]const u8{ "name", "text", "x", "y", "w", "h", "corner_radius", "opacity", "font_size", "stroke_width", "fill", "stroke", "text_align", "visible", "locked" };
    try testing.expectEqual(props.len, @typeInfo(Prop).@"enum".field_names.len);
    inline for (props, 0..) |p, i| try testing.expectEqual(i, @intFromEnum(@field(Prop, p)));
    inline for (.{ "select", "rect", "ellipse", "text" }, 0..) |t, i| try testing.expectEqual(i, @intFromEnum(@field(canvas.Tool, t)));
    inline for (.{ "replace", "add", "toggle", "range" }, 0..) |m, i| try testing.expectEqual(i, @intFromEnum(@field(Editor.SelectMode, m)));
    inline for (.{ "forward", "backward", "front", "back" }, 0..) |a, i| try testing.expectEqual(i, @intFromEnum(@field(document.Arrange, a)));
    inline for (.{ "left", "center", "right" }, 0..) |a, i| try testing.expectEqual(i, @intFromEnum(@field(document.TextAlign, a)));
    // keyActions: 0 is unhandled, 1 handled, then the file actions.
    inline for (.{ "unhandled", "handled", "new", "open", "save", "save_as", "export_svg", "export_png" }, 0..) |r, i| try testing.expectEqual(i, @intFromEnum(@field(KeyResult, r)));
    // modBits: shift 1, alt 2, ctrl or meta 4, space 8.
    try testing.expectEqual(canvas.Mods{ .shift = true, .ctrl = true, .space = true }, wasm.mods(1 | 4 | 8));
    try testing.expectEqual(canvas.Mods{ .alt = true }, wasm.mods(2));
    try testing.expectEqualStrings("kw_set_edit_text", "kw_" ++ comptime snake("setEditText"));
}

test "the state JSON carries what the web UI and renderer read" {
    var e = try testEditor();
    defer e.deinit();
    const r = try e.doc.addShape(.rect, 10, 20, 30, 40);
    try e.set(r, .stroke, .{ .color = .{ .r = 0x11, .g = 0x22, .b = 0x33, .a = 0x44 } });
    e.endUpdate();
    const t = try e.doc.addShape(.text, 0, 0, 200, 40);
    try e.startTextEdit(t);
    try e.setEditText("Draft");
    e.zoomBy(2, .{ .x = 800, .y = 600 });

    // Read by the names web/app.js and web/renderer.js use.
    const json = struct {
        fn at(v: std.json.Value, key: []const u8) std.json.Value {
            return v.object.get(key) orelse .null;
        }
        fn num(v: std.json.Value) f64 {
            return switch (v) {
                .integer => |i| @floatFromInt(i),
                .float => |f| f,
                else => std.math.nan(f64),
            };
        }
        fn rgba(v: std.json.Value) ?[4]f64 {
            if (v != .array) return null;
            const a = v.array.items;
            return .{ num(a[0]), num(a[1]), num(a[2]), num(a[3]) };
        }
        fn str(v: std.json.Value) []const u8 {
            return if (v == .string) v.string else "";
        }
    };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try e.writeState(7, &out.writer);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, out.written(), .{});
    defer parsed.deinit();
    const s = parsed.value;
    try testing.expectEqual(7, json.num(json.at(s, "revision")));
    const doc = json.at(s, "doc");
    try testing.expectEqual(.{ 1280, 800 }, .{ json.num(json.at(doc, "width")), json.num(json.at(doc, "height")) });
    try testing.expectEqual([4]f64{ 255, 255, 255, 255 }, json.rgba(json.at(doc, "background")).?);
    const shapes = json.at(s, "shapes").array.items;
    try testing.expectEqual(2, shapes.len);
    try testing.expectEqual(r, json.num(json.at(shapes[0], "id")));
    try testing.expectEqualStrings("rect", json.str(json.at(shapes[0], "kind")));
    try testing.expectEqual([4]f64{ 0xD9, 0xD4, 0xCC, 255 }, json.rgba(json.at(shapes[0], "fill")).?);
    // Channels that happen to be valid UTF-8 are numbers too, not a string.
    try testing.expectEqual([4]f64{ 0x11, 0x22, 0x33, 0x44 }, json.rgba(json.at(shapes[0], "stroke")).?);
    try testing.expectEqual(8, json.num(json.at(shapes[0], "cornerRadius")));
    try testing.expectEqual(24, json.num(json.at(shapes[1], "fontSize")));
    try testing.expectEqualStrings("text", json.str(json.at(shapes[1], "kind")));
    try testing.expectEqualStrings("left", json.str(json.at(shapes[1], "textAlign")));
    // The shape keeps its text until the field commits.
    try testing.expectEqualStrings("Text", json.str(json.at(shapes[1], "text")));
    const editing = json.at(s, "editing");
    try testing.expectEqual(t, json.num(json.at(editing, "id")));
    try testing.expectEqualStrings("Draft", json.str(json.at(editing, "text")));
    const feedback = json.at(s, "feedback");
    try testing.expectEqual(t, json.num(json.at(feedback, "editText")));
    try testing.expectEqualStrings("default", json.str(json.at(feedback, "cursor")));
    const selection = json.at(s, "selection").array.items;
    try testing.expectEqual(1, selection.len);
    try testing.expectEqual(t, json.num(selection[0]));
    try testing.expectEqualStrings("select", json.str(json.at(s, "tool")));
    const view = json.at(s, "view");
    try testing.expectEqual(.{ -400, -300, 2 }, .{ json.num(json.at(view, "panX")), json.num(json.at(view, "panY")), json.num(json.at(view, "zoom")) });
    try testing.expectEqual(.{ true, false, true }, .{ json.at(s, "canUndo").bool, json.at(s, "canRedo").bool, json.at(s, "dirty").bool });

    // A transparent artboard is null, and a saved design is not dirty.
    e.commitText();
    try e.setDocument(null, null, null, true);
    e.endUpdate();
    e.markSaved();
    out.clearRetainingCapacity();
    try e.writeState(8, &out.writer);
    const after = try std.json.parseFromSlice(std.json.Value, testing.allocator, out.written(), .{});
    defer after.deinit();
    const a = after.value;
    try testing.expectEqual(.null, json.at(json.at(a, "doc"), "background"));
    try testing.expectEqual(.null, json.at(a, "editing"));
    try testing.expectEqualStrings("Draft", json.str(json.at(json.at(a, "shapes").array.items[1], "text")));
    try testing.expect(!json.at(a, "dirty").bool);
}

test "the state JSON carries the distance guides to a hovered shape" {
    var e = try testEditor();
    defer e.deinit();
    const a = try e.doc.addShape(.rect, 100, 100, 50, 50);
    _ = try e.doc.addShape(.rect, 200, 100, 50, 50);
    e.cv.zoom = 2;
    e.cv.pan = .{};
    try e.doc.select(a);
    try e.pointerMove(.{ .x = 450, .y = 250 }, .{});

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try e.writeState(1, &out.writer);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, out.written(), .{});
    defer parsed.deinit();
    const measure = parsed.value.object.get("feedback").?.object.get("measure").?.object;
    const num = struct {
        fn of(v: std.json.Value) f64 {
            return switch (v) {
                .integer => |i| @floatFromInt(i),
                .float => |f| f,
                else => std.math.nan(f64),
            };
        }
    }.of;
    var found = false;
    for (measure.get("guides").?.array.items) |g| {
        if (!std.mem.eql(u8, g.object.get("kind").?.string, "distance")) continue;
        found = true;
        // The 50-unit gap, drawn from x 300 to 400 on screen at zoom 2.
        try testing.expectEqual(50, num(g.object.get("value").?));
        const xs = [2]f64{ num(g.object.get("a").?.object.get("x").?), num(g.object.get("b").?.object.get("x").?) };
        try testing.expectEqual(300, @min(xs[0], xs[1]));
        try testing.expectEqual(400, @max(xs[0], xs[1]));
    }
    try testing.expect(found);
    try testing.expectEqual(.null, measure.get("overlap").?);
}

test "Escape and a cancelled pointer undo the gesture under way, and undo waits for it" {
    var e = try testEditor();
    defer e.deinit();
    const id = try e.doc.addShape(.rect, 100, 100, 50, 50);
    const steps = e.doc.undo_stack.items.len;

    try e.pointerDown(.{ .x = 120, .y = 120 }, .left, .{});
    try e.pointerMove(.{ .x = 160, .y = 170 }, .{});
    try testing.expectEqual(.{ 140, 150 }, .{ e.doc.find(id).?.x, e.doc.find(id).?.y });
    try testing.expectEqual(.handled, try e.key("Escape", .{}, .{}));
    try testing.expectEqual(.{ 100, 100 }, .{ e.doc.find(id).?.x, e.doc.find(id).?.y });
    try testing.expectEqual(steps, e.doc.undo_stack.items.len);
    // The cancelled gesture keeps the selection.
    try testing.expectEqualSlices(Id, &.{id}, e.doc.selection.items);

    // A cancelled draw (pointercancel) leaves no shape and the select tool.
    e.cv.tool = .rect;
    try e.pointerDown(.{ .x = 300, .y = 300 }, .left, .{});
    try e.pointerMove(.{ .x = 340, .y = 360 }, .{});
    try testing.expectEqual(2, e.doc.shapes.items.len);
    e.cancel();
    try testing.expectEqual(1, e.doc.shapes.items.len);
    try testing.expectEqual(.select, e.cv.tool);

    // Undo during a drag does nothing; the finished drag is one step.
    try e.pointerDown(.{ .x = 120, .y = 120 }, .left, .{});
    try e.pointerMove(.{ .x = 130, .y = 140 }, .{});
    try e.undo();
    try testing.expectEqual(110, e.doc.find(id).?.x);
    try e.pointerUp(.{ .x = 130, .y = 140 }, .{});
    try e.undo();
    try testing.expectEqual(100, e.doc.find(id).?.x);
    try e.redo();
    try testing.expectEqual(110, e.doc.find(id).?.x);
}

test "a double-clicked text is edited in place, with shortcuts left to the field" {
    var e = try testEditor();
    defer e.deinit();
    const rect = try e.doc.addShape(.rect, 300, 0, 50, 50);
    const t = try e.doc.addShape(.text, 10, 10, 200, 40);
    e.doc.clearSelection();
    const steps = e.doc.undo_stack.items.len;

    try e.doubleClick(.{ .x = 320, .y = 20 });
    try testing.expectEqual(null, e.editing);
    try e.setEditText("ignored");
    try testing.expectEqualStrings("Text", e.doc.find(t).?.text);
    // A shape that is gone opens nothing.
    try e.startTextEdit(999);
    try testing.expectEqual(null, e.editing);

    try e.doubleClick(.{ .x = 20, .y = 20 });
    try testing.expectEqual(t, e.editing.?);
    try testing.expectEqualStrings("Text", e.edit_text.items);
    try e.setEditText("Hi");
    // Delete, undo and tools belong to the text field while it is open.
    e.doc.clearSelection();
    try e.select(rect, .replace);
    try testing.expectEqual(.unhandled, try e.key("Backspace", .{}, .{}));
    try testing.expectEqual(.unhandled, try e.key("z", .{ .ctrl = true }, .{}));
    try testing.expectEqual(.unhandled, try e.key("r", .{}, .{}));
    try testing.expectEqual(2, e.doc.shapes.items.len);
    try testing.expectEqual(.select, e.cv.tool);
    // Zoom still works.
    try testing.expectEqual(.handled, try e.key("=", .{ .ctrl = true }, .{ .x = 800, .y = 600 }));
    try testing.expectEqual(1.25, e.cv.zoom);
    try testing.expectEqual(t, e.editing.?);

    try testing.expectEqual(.handled, try e.key("Escape", .{}, .{}));
    try testing.expectEqual(null, e.editing);
    try testing.expectEqual(null, e.cv.feedback(&e.doc).edit_text);
    try testing.expectEqualStrings("Hi", e.doc.find(t).?.text);
    try testing.expectEqual(steps + 1, e.doc.undo_stack.items.len);
    try e.undo();
    try testing.expectEqualStrings("Text", e.doc.find(t).?.text);
}

test "zoom shortcuts zoom about the view center, ⌘0 resets and ⌘1 fits the artboard" {
    var e = try testEditor();
    defer e.deinit();
    const vp: Vec2 = .{ .x = 800, .y = 600 };
    try testing.expectEqual(.handled, try e.key("+", .{ .ctrl = true, .shift = true }, vp));
    try testing.expectEqual(.{ 1.25, -100, -75 }, .{ e.cv.zoom, e.cv.pan.x, e.cv.pan.y });
    try testing.expectEqual(.handled, try e.key("-", .{ .ctrl = true }, vp));
    try testing.expectApproxEqAbs(1, e.cv.zoom, 1e-6);
    try testing.expectApproxEqAbs(0, e.cv.pan.x, 1e-3);

    _ = try e.key("=", .{ .ctrl = true }, vp);
    _ = try e.key("=", .{ .ctrl = true }, vp);
    try testing.expectEqual(.unhandled, try e.key("0", .{ .ctrl = true, .shift = true }, vp));
    try testing.expectEqual(.unhandled, try e.key("0", .{ .ctrl = true, .alt = true }, vp));
    try testing.expectEqual(1.5625, e.cv.zoom);
    try testing.expectEqual(.handled, try e.key("0", .{ .ctrl = true }, vp));
    try testing.expectApproxEqAbs(1, e.cv.zoom, 1e-6);
    // The document point at the center stays there.
    try testing.expectApproxEqAbs(0, e.cv.toDoc(vp.scale(0.5)).x - 400, 1e-3);
    try testing.expectApproxEqAbs(0, e.cv.toDoc(vp.scale(0.5)).y - 300, 1e-3);

    // 1280 × 800 in 800 × 600 with 48 px margins: (800 - 96) / 1280 wins.
    try testing.expectEqual(.handled, try e.key("1", .{ .ctrl = true }, vp));
    try testing.expectApproxEqAbs(0.55, e.cv.zoom, 1e-6);
    try testing.expectApproxEqAbs(48, e.cv.pan.x, 1e-3);
    try testing.expectApproxEqAbs(80, e.cv.pan.y, 1e-3);
}

test "plain and ⌘ shortcuts pick tools, select, duplicate, redo and hold Space" {
    var e = try testEditor();
    defer e.deinit();
    const vp: Vec2 = .{ .x = 800, .y = 600 };
    inline for (.{ .{ "t", .text }, .{ "e", .ellipse }, .{ "R", .rect }, .{ "o", .ellipse }, .{ "v", .select } }) |k| {
        try testing.expectEqual(.handled, try e.key(k[0], .{}, vp));
        try testing.expectEqual(k[1], e.cv.tool);
    }
    try testing.expectEqual(.unhandled, try e.key("r", .{ .alt = true }, vp));
    try testing.expectEqual(.unhandled, try e.key("AVeryLongKeyName!", .{}, vp));
    try testing.expectEqual(.unhandled, try e.key("F5", .{}, vp));
    try testing.expectEqual(.select, e.cv.tool);
    try testing.expectEqual(.open, try e.key("o", .{ .ctrl = true }, vp));
    try testing.expectEqual(.new, try e.key("n", .{ .ctrl = true }, vp));
    try testing.expectEqual(.unhandled, try e.key("n", .{ .ctrl = true, .shift = true }, vp));

    const a = try e.doc.addShape(.rect, 0, 0, 10, 10);
    const hidden = try e.doc.addShape(.rect, 20, 0, 10, 10);
    try e.set(hidden, .visible, .{ .flag = false });
    e.endUpdate();
    try testing.expectEqual(.handled, try e.key("a", .{ .ctrl = true }, vp));
    try testing.expectEqualSlices(Id, &.{a}, e.doc.selection.items);
    try testing.expectEqual(.handled, try e.key("ArrowUp", .{}, vp));
    try testing.expectEqual(-1, e.doc.find(a).?.y);
    try testing.expectEqual(.handled, try e.key("ArrowDown", .{ .shift = true }, vp));
    try testing.expectEqual(9, e.doc.find(a).?.y);

    try testing.expectEqual(.handled, try e.key("d", .{ .ctrl = true }, vp));
    try testing.expectEqual(3, e.doc.shapes.items.len);
    const copy = e.doc.selection.items[0];
    try testing.expect(copy != a and copy != hidden);
    try testing.expectEqual(.handled, try e.key("z", .{ .ctrl = true }, vp));
    try testing.expectEqual(null, e.doc.indexOf(copy));
    try testing.expectEqual(.handled, try e.key("y", .{ .ctrl = true }, vp));
    try testing.expect(e.doc.indexOf(copy) != null);

    // Enter edits text only; Escape drops the selection and the tool.
    try testing.expectEqual(.handled, try e.key("Enter", .{}, vp));
    try testing.expectEqual(null, e.editing);
    e.cv.tool = .rect;
    try testing.expectEqual(.handled, try e.key("Escape", .{}, vp));
    try testing.expectEqual(0, e.doc.selection.items.len);
    try testing.expectEqual(.select, e.cv.tool);
    try testing.expectEqual(.handled, try e.key("Delete", .{}, vp));
    try testing.expectEqual(3, e.doc.shapes.items.len);

    // Space held makes a left drag pan, and survives opening another design.
    try testing.expectEqual(.handled, try e.key(" ", .{}, vp));
    try e.exampleDocument();
    try testing.expect(e.doc.shapes.items.len > 0 and !e.dirty() and !e.doc.canUndo());
    try testing.expect(e.cv.space);
    try e.pointerDown(.{ .x = 10, .y = 10 }, .left, .{ .space = true });
    try e.pointerMove(.{ .x = 40, .y = 30 }, .{ .space = true });
    try e.pointerUp(.{ .x = 40, .y = 30 }, .{ .space = true });
    try testing.expectEqual(.{ 30, 20 }, .{ e.cv.pan.x, e.cv.pan.y });
    try testing.expect(!e.dirty());
    try testing.expect(!e.keyUp("Shift"));
    try testing.expect(e.cv.space);
    try testing.expect(e.keyUp(" "));
    try testing.expect(!e.cv.space);
}

test "layer list selection modes, and unknown ids fail without changing anything" {
    var e = try testEditor();
    defer e.deinit();
    const a = try e.doc.addShape(.rect, 0, 0, 10, 10);
    const b = try e.doc.addShape(.rect, 0, 0, 10, 10);
    const c = try e.doc.addShape(.rect, 0, 0, 10, 10);
    try e.select(b, .replace);
    try e.select(c, .add);
    try e.select(c, .add);
    try testing.expectEqualSlices(Id, &.{ b, c }, e.doc.selection.items);
    try e.select(b, .toggle);
    try testing.expectEqualSlices(Id, &.{c}, e.doc.selection.items);
    // A range runs from the primary in paint order and ends on the clicked id.
    try e.select(a, .range);
    try testing.expectEqualSlices(Id, &.{ b, c, a }, e.doc.selection.items);

    try testing.expectError(error.UnknownShape, e.select(99, .replace));
    try testing.expectError(error.UnknownShape, e.set(99, .x, .{ .num = 1 }));
    try testing.expectEqualSlices(Id, &.{ b, c, a }, e.doc.selection.items);

    // Arrange without an id moves the selection; with one, that layer.
    try e.select(a, .replace);
    try e.arrange(null, .front);
    try testing.expectEqual(2, e.doc.indexOf(a).?);
    try e.arrange(b, .back);
    try testing.expectEqual(0, e.doc.indexOf(b).?);
    try testing.expectError(error.UnknownShape, e.arrange(99, .forward));
}

test "inspector updates clamp, skip shapes without the property, and make one step each" {
    var e = try testEditor();
    defer e.deinit();
    const r = try e.doc.addShape(.rect, 0, 0, 10, 10);
    const t = try e.doc.addShape(.text, 0, 0, 10, 10);
    const el = try e.doc.addShape(.ellipse, 0, 0, 10, 10);
    try e.doc.selectAll();
    const steps = e.doc.undo_stack.items.len;
    const blue: Color = .{ .r = 0x33, .g = 0x66, .b = 0x99, .a = 0x80 };

    try e.set(null, .fill, .{ .color = blue });
    e.endUpdate();
    for ([_]Id{ r, t, el }) |id| try testing.expectEqual(blue, e.doc.find(id).?.fill.?);
    try e.set(null, .font_size, .{ .num = 5000 });
    e.endUpdate();
    try testing.expectEqual(999, e.doc.find(t).?.font_size);
    try testing.expectEqual(16, e.doc.find(r).?.font_size);
    try e.set(null, .w, .{ .num = -5 });
    try e.set(null, .h, .{ .num = 0.25 });
    e.endUpdate();
    for ([_]Id{ r, t, el }) |id| try testing.expectEqual(.{ 1, 1 }, .{ e.doc.find(id).?.w, e.doc.find(id).?.h });
    try testing.expectEqual(steps + 3, e.doc.undo_stack.items.len);

    // Values that change nothing record nothing.
    try e.set(null, .stroke_width, .{ .num = -2 });
    try e.set(null, .stroke, .{ .color = null });
    try e.set(null, .opacity, .{ .num = std.math.nan(f32) });
    try e.set(null, .x, .{ .num = std.math.inf(f32) });
    try e.set(r, .text, .{ .str = "not a text shape" });
    try e.set(el, .text_align, .{ .text_align = .right });
    e.endUpdate();
    try testing.expectEqual(steps + 3, e.doc.undo_stack.items.len);
    try testing.expectEqualStrings("", e.doc.find(r).?.text);
    try testing.expectEqual(1, e.doc.find(r).?.opacity);

    try e.set(t, .text, .{ .str = "Hi" });
    try e.set(t, .text_align, .{ .text_align = .center });
    try e.set(r, .name, .{ .str = "Card" });
    try e.set(r, .stroke, .{ .color = blue });
    try e.set(r, .stroke_width, .{ .num = 2 });
    try e.set(r, .opacity, .{ .num = -1 });
    try e.set(r, .visible, .{ .flag = false });
    try e.set(r, .locked, .{ .flag = true });
    e.endUpdate();
    try testing.expectEqual(steps + 4, e.doc.undo_stack.items.len);
    const rs = e.doc.find(r).?;
    try testing.expectEqualStrings("Card", rs.name);
    try testing.expectEqual(.{ blue, 2, 0, false, true }, .{ rs.stroke.?, rs.stroke_width, rs.opacity, rs.visible, rs.locked });
    try testing.expectEqualStrings("Hi", e.doc.find(t).?.text);
    try testing.expectEqual(.center, e.doc.find(t).?.text_align);

    try e.undo();
    try testing.expect(e.doc.find(r).?.visible and !e.doc.find(r).?.locked);
    try testing.expectEqualStrings("Text", e.doc.find(t).?.text);

    // X and Y carry a frame's children along.
    const frame = try e.doc.addShape(.rect, 0, 0, 100, 100);
    const child = try e.doc.insert(.{ .id = 0, .kind = .rect, .name = "", .x = 10, .y = 20, .w = 5, .h = 5, .parent = frame });
    try e.set(frame, .x, .{ .num = 50 });
    try e.set(frame, .y, .{ .num = -30 });
    e.endUpdate();
    try testing.expectEqual(.{ 60, -10 }, .{ e.doc.find(child).?.x, e.doc.find(child).?.y });
}

test "the artboard keeps a positive size, and an unchanged one records nothing" {
    var e = try testEditor();
    defer e.deinit();
    const steps = e.doc.undo_stack.items.len;
    try e.setDocument(1280, 800, null, false);
    try e.setDocument(std.math.nan(f32), std.math.inf(f32), null, false);
    e.endUpdate();
    try testing.expectEqual(steps, e.doc.undo_stack.items.len);
    try testing.expect(!e.dirty());

    // A slider drag: one step however many updates it sends.
    e.beginEdit();
    try e.setDocument(-5, null, null, false);
    e.endUpdate();
    try e.setDocument(null, 0.5, .{ .r = 1, .g = 2, .b = 3 }, true);
    e.endUpdate();
    e.endEdit();
    try testing.expectEqual(steps + 1, e.doc.undo_stack.items.len);
    try testing.expectEqual(.{ 1, 1 }, .{ e.doc.width, e.doc.height });
    try testing.expectEqual(Color{ .r = 1, .g = 2, .b = 3 }, e.doc.background.?);
    try testing.expect(e.dirty());
    try e.undo();
    try testing.expectEqual(.{ 1280, 800 }, .{ e.doc.width, e.doc.height });
    try testing.expectEqual(Color.hex(0xFFFFFF), e.doc.background.?);
}

test "saving and SVG export commit the open text field first" {
    var e = try testEditor();
    defer e.deinit();
    const t = try e.doc.addShape(.text, 0, 0, 200, 40);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    try e.startTextEdit(t);
    try e.setEditText("Saved words");
    try e.save(&out.writer);
    try testing.expect(std.mem.find(u8, out.written(), "Saved words") != null);
    try testing.expectEqual(null, e.editing);

    try e.startTextEdit(t);
    try e.setEditText("Exported & escaped");
    out.clearRetainingCapacity();
    try e.exportSvg(&out.writer);
    try testing.expect(std.mem.find(u8, out.written(), "<svg") != null);
    try testing.expect(std.mem.find(u8, out.written(), "Exported &amp; escaped") != null);
    try testing.expectEqualStrings("Exported & escaped", e.doc.find(t).?.text);
}

test "a layer exports alone, in a picture with room for what it draws past its box" {
    var e = try Editor.init(testing.allocator);
    defer e.deinit();
    var message: std.Io.Writer.Discarding = .init(&.{});
    try e.load(
        \\kannwas 2
        \\artboard {width: 400, height: 300, background: #ABCDEF}
        \\around = frame {
        \\  left: 50, top: 50, width: 30, height: 30, clip: true, fill: #111111
        \\  card = frame {
        \\    left: 10.3, top: 5, width: 40, height: 20, fill: #222222, shadow: #000000, shadow-y: 10, shadow-blur: 0
        \\    dot = ellipse {left: -7, top: 0, width: 10, height: 10, fill: #333333}
        \\    off = ellipse {left: -100, top: 0, width: 10, height: 10, fill: #444444, visible: false}
        \\  }
        \\}
        \\wide = frame {left: 0, top: 200, width: 20000, height: 10, fill: #555555}
        \\
    , "a.kw", &message.writer);
    const named = struct {
        fn id(d: *const Document, name: []const u8) Id {
            for (d.shapes.items) |s| if (std.mem.eql(u8, s.name, name)) return s.id;
            unreachable;
        }
    };
    const Exported = struct { width: usize, height: usize, box: [4]usize, svg: []const u8 };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    try e.exportLayer(named.id(&e.doc, "card"), 3, &out.writer);
    const card = try std.json.parseFromSlice(Exported, testing.allocator, out.written(), .{});
    defer card.deinit();
    const c = card.value;
    // 40 × 20 at three pixels a unit, on whole pixels, with the dot's 7
    // units on its left and the shadow's 10 below it in the picture.
    try testing.expectEqual(120, c.box[2] - c.box[0]);
    try testing.expectEqual(60, c.box[3] - c.box[1]);
    try testing.expect(c.box[0] >= 7 * 3 and c.box[0] % 3 == 0);
    try testing.expect(c.height >= c.box[3] + 10 * 3);
    try testing.expect(std.mem.find(u8, c.svg, "#222222") != null);
    try testing.expect(std.mem.find(u8, c.svg, "#333333") != null);
    for ([_][]const u8{ "#abcdef", "#111111", "#444444", "#555555", "clip-path" }) |other| try testing.expectEqual(null, std.mem.find(u8, c.svg, other));

    // Too wide for three pixels a unit: as many as fit.
    out.clearRetainingCapacity();
    try e.exportLayer(named.id(&e.doc, "wide"), 3, &out.writer);
    const wide = try std.json.parseFromSlice(Exported, testing.allocator, out.written(), .{});
    defer wide.deinit();
    try testing.expect(wide.value.width > 16000 and wide.value.width <= 16384);

    try testing.expectError(error.UnknownShape, e.exportLayer(9999, 1, &out.writer));
}

test "the state has a vector's path, a shape's clip, gradients and shadow, and which shapes share a picture" {
    kwOpen(null);
    defer kwClose();
    _ = wasm.init();
    const design =
        \\kannwas 2
        \\images = tokens {a: "data:image/png;base64,AAAA", b: "data:image/png;base64,BBBB"}
        \\artboard {width: 400, height: 300, background: #FFFFFF}
        \\crop = frame {
        \\  left: 10, top: 20, width: 100, height: 50, corner-radius: 6, clip: true
        \\  one = frame {left: 5, top: 5, width: 200, height: 20, image: images.a, image-fit: .contain}
        \\}
        \\two = frame {width: 20, height: 20, image: images.a, shadow: #11223344, shadow-x: 1, shadow-y: -2, shadow-blur: 3}
        \\three = frame {width: 20, height: 40, image: images.b, gradient: "radial-gradient(circle 5 at 10% 25%, #FF0000, #0000FF80), linear-gradient(#000000, #FFFFFF 50%)"}
        \\tick = vector {width: 20, height: 20, path: "M0 0L1 1", stroke: #112233, stroke-width: 2, stroke-dash: 3, stroke-gap: 4, stroke-round: true}
        \\
    ;
    const Seen = struct {
        shapes: []const struct {
            id: u32,
            clip: ?struct { x: f32, y: f32, w: f32, h: f32, radius: f32 },
            image: ?[2]usize,
            path: ?[]const u8,
            shadow: ?[4]u8,
            gradients: []const gradient.Gradient,
        },
    };
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always };
    try testing.expectEqual(0, withString(wasm.load, .{ design.ptr, design.len }, "a.kw"));
    try testing.expect(wasm.state() > 0);
    for ([_][]const u8{ "\"imageFit\":\"contain\"", "\"strokeDash\":3,", "\"strokeGap\":4,", "\"strokeRound\":true", "\"shadowX\":1,\"shadowY\":-2,\"shadowBlur\":3," }) |part| {
        try testing.expect(std.mem.find(u8, kwOut(), part) != null);
    }
    const first = try std.json.parseFromSlice(Seen, testing.allocator, kwOut(), options);
    defer first.deinit();
    const crop, const one, const two, const three, const tick = first.value.shapes[0..5].*;
    try testing.expectEqual(null, crop.clip);
    try testing.expectEqual(.{ 10, 20, 100, 50, 6 }, .{ one.clip.?.x, one.clip.?.y, one.clip.?.w, one.clip.?.h, one.clip.?.radius });
    try testing.expectEqual(one.image.?, two.image.?);
    try testing.expect(!std.meta.eql(two.image, three.image));
    try testing.expectEqual(null, crop.image);
    try testing.expectEqual(null, crop.path);
    try testing.expectEqualStrings("M0 0L1 1", tick.path.?);
    try testing.expectEqual([4]u8{ 0x11, 0x22, 0x33, 0x44 }, two.shadow.?);
    try testing.expectEqual(null, three.shadow);
    // The one listed last is drawn first.
    try testing.expectEqual(0, two.gradients.len);
    try testing.expectEqual(2, three.gradients.len);
    const under, const over = three.gradients[0..2].*;
    try testing.expect(!under.radial and over.radial);
    try testing.expectApproxEqAbs(40, under.y2, 0.001);
    try testing.expectApproxEqAbs(0.5, under.stops[1].at, 0.001);
    try testing.expectEqual(.{ 2, 10, 5, 5 }, .{ over.cx, over.cy, over.rx, over.ry });
    try testing.expectEqual(document.Color{ .r = 0, .g = 0, .b = 255, .a = 128 }, over.stops[1].color);

    // Asking for a picture is no change.
    const revision = wasm.revision();
    try testing.expect(wasm.image(three.id) > 0);
    try testing.expectEqualStrings("data:image/png;base64,BBBB", kwOut());
    try testing.expectEqual(revision, wasm.revision());
    try expectFail(wasm.image(9999), "No shape with that id");

    // Another design's pictures are never taken for this one's, wherever
    // in memory they land.
    try testing.expectEqual(0, withString(wasm.load, .{ design.ptr, design.len }, "b.kw"));
    try testing.expect(wasm.state() > 0);
    const second = try std.json.parseFromSlice(Seen, testing.allocator, kwOut(), options);
    defer second.deinit();
    try testing.expect(second.value.shapes[1].image.?[0] != one.image.?[0]);
}

// ---- the kw_ exports, on wasm.test_gpa in native tests ---------------------

/// A fresh export instance whose allocator fails after `allocations`
/// allocations, if given.
fn kwOpen(allocations: ?usize) void {
    wasm.test_gpa = .init(testing.allocator, .{ .fail_index = allocations orelse std.math.maxInt(usize) });
    wasm.out = .init(wasm.gpa);
    wasm.counter = 1;
    wasm.ready = false;
}

fn kwClose() void {
    if (wasm.ready) wasm.editor.deinit();
    wasm.ready = false;
    wasm.out.deinit();
}

/// What the output buffer holds, as bridge.js reads it.
fn kwOut() []const u8 {
    return wasm.outPtr()[0..wasm.outLen()];
}

fn expectFail(rc: i32, message: []const u8) !void {
    try testing.expectEqual(-1, rc);
    try testing.expectEqualStrings(message, kwOut());
}

/// Calls `f` with `text` copied into memory from kw_alloc, as bridge.js does.
fn withBytes(text: []const u8, f: anytype, extra: anytype) i32 {
    const p = wasm.alloc(text.len).?;
    defer wasm.free(p, text.len);
    @memcpy(p[0..text.len], text);
    return @call(.auto, f, .{ p, text.len } ++ extra);
}

/// Calls `f` with a string between two leading and trailing arguments.
fn withString(f: anytype, before: anytype, text: []const u8) i32 {
    const p = wasm.alloc(text.len).?;
    defer wasm.free(p, text.len);
    @memcpy(p[0..text.len], text);
    return @call(.auto, f, before ++ .{ p, text.len });
}

test "kw_ calls report bad ids and numbers as -1 with a message, and change nothing" {
    kwOpen(null);
    defer kwClose();
    try testing.expectEqual(0, wasm.init());
    // A second init keeps the open design.
    const doc = &wasm.editor.doc;
    _ = try doc.addShape(.rect, 0, 0, 10, 10);
    try testing.expectEqual(0, wasm.init());
    const id = doc.selection.items[0];
    const n = doc.shapes.items.len;
    const revision = doc.revision;

    try expectFail(wasm.select(999, 0), "No shape with that id");
    try expectFail(wasm.select(id, 4), "Unknown selection mode");
    try expectFail(wasm.setNumber(id, 15, 1), "Unknown property");
    try expectFail(wasm.setColor(id, 99, true, 0, 0, 0, 255), "Unknown property");
    try expectFail(withString(wasm.setString, .{ id, 15 }, "x"), "Unknown property");
    try expectFail(wasm.setFlag(id, 99, true), "Unknown property");
    try expectFail(wasm.setTextAlign(id, 3), "Unknown alignment");
    try expectFail(wasm.setTool(4), "Unknown tool");
    try expectFail(wasm.arrange(0, 4), "Unknown arrangement");
    try expectFail(wasm.arrange(999, 0), "No shape with that id");
    try expectFail(wasm.moveToIndex(999, 0), "No shape with that id");
    try expectFail(wasm.moveLayer(999, 0, true), "No shape with that id");
    try expectFail(wasm.remove(999), "No shape with that id");
    try expectFail(wasm.setNumber(999, 2, 1), "No shape with that id");
    try testing.expectEqual(n, doc.shapes.items.len);
    try testing.expectEqual(revision, doc.revision);

    // State replaces the message, and carries the counter kw_revision reports.
    const before = wasm.revision();
    try testing.expectEqual(0, wasm.selectAll());
    try testing.expect(wasm.revision() > before);
    const len = wasm.state();
    try testing.expectEqual(@as(usize, @intCast(len)), wasm.outLen());
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, kwOut(), .{});
    defer parsed.deinit();
    try testing.expectEqual(wasm.revision(), @as(f64, @floatFromInt(parsed.value.object.get("revision").?.integer)));
}

test "kw_ pointer input: buttons, modifier bits, wheel and pinch" {
    kwOpen(null);
    defer kwClose();
    _ = wasm.init();
    _ = wasm.newDocument();
    const e = &wasm.editor;

    try testing.expectEqual(0, wasm.setTool(1));
    _ = wasm.pointerDown(100, 100, 0, 0);
    _ = wasm.pointerMove(200, 180, 0);
    _ = wasm.pointerUp(200, 180, 0);
    const rect = e.doc.shapes.items[0];
    try testing.expectEqual(.{ 100, 100, 100, 80 }, .{ rect.x, rect.y, rect.w, rect.h });

    // 2 is the middle button, which pans; 1 is the right, which does nothing.
    _ = wasm.pointerDown(300, 300, 2, 0);
    _ = wasm.pointerMove(330, 320, 0);
    _ = wasm.pointerUp(330, 320, 0);
    try testing.expectEqual(.{ 30, 20 }, .{ e.cv.pan.x, e.cv.pan.y });
    _ = wasm.pointerDown(150, 150, 1, 0);
    _ = wasm.pointerMove(250, 250, 0);
    _ = wasm.pointerUp(250, 250, 0);
    try testing.expectEqual(.{ 30, 20 }, .{ e.cv.pan.x, e.cv.pan.y });
    try testing.expectEqual(100, e.doc.shapes.items[0].x);
    // Bit 8 is Space: a left drag pans too.
    _ = wasm.pointerDown(0, 0, 0, 8);
    _ = wasm.pointerMove(-30, -20, 8);
    _ = wasm.pointerUp(-30, -20, 8);
    try testing.expectEqual(.{ 0, 0 }, .{ e.cv.pan.x, e.cv.pan.y });
    try testing.expectEqual(100, e.doc.shapes.items[0].x);
    // Bit 1 is Shift: a shift-click takes the selected shape out.
    _ = wasm.pointerDown(150, 150, 0, 1);
    _ = wasm.pointerUp(150, 150, 1);
    try testing.expectEqual(0, e.doc.selection.items.len);

    // A drag that is cancelled puts the shape back.
    _ = wasm.pointerDown(150, 150, 0, 0);
    _ = wasm.pointerMove(190, 150, 0);
    try testing.expectEqual(140, e.doc.shapes.items[0].x);
    try testing.expectEqual(0, wasm.cancel());
    try testing.expectEqual(100, e.doc.shapes.items[0].x);
    _ = wasm.pointerUp(190, 150, 0);
    try testing.expectEqual(100, e.doc.shapes.items[0].x);

    // Wheel pans; with bit 4 (ctrl) it zooms.
    _ = wasm.wheel(400, 300, 10, 20, 0);
    try testing.expectEqual(.{ -10, -20 }, .{ e.cv.pan.x, e.cv.pan.y });
    _ = wasm.wheel(400, 300, 0, -100, 4);
    try testing.expectApproxEqAbs(@exp(@as(f32, 1)), e.cv.zoom, 1e-5);

    // A pinch needs a finite positive factor; others are ignored outright.
    const zoom = e.cv.zoom;
    const revision = wasm.revision();
    for ([_]f32{ 0, -2, std.math.nan(f32), std.math.inf(f32) }) |f| try testing.expectEqual(0, wasm.pinch(400, 300, f));
    try testing.expectEqual(.{ zoom, revision }, .{ e.cv.zoom, wasm.revision() });
    _ = wasm.pinch(400, 300, 2);
    try testing.expectApproxEqAbs(zoom * 2, e.cv.zoom, 1e-5);

    try testing.expectEqual(0, wasm.setSpace(true));
    try testing.expect(e.cv.space);
    _ = wasm.setSpace(false);
    try testing.expect(!e.cv.space);
}

test "kw_ text editing passes strings through linear memory" {
    kwOpen(null);
    defer kwClose();
    _ = wasm.init();
    _ = wasm.newDocument();
    const e = &wasm.editor;

    _ = wasm.setTool(3);
    _ = wasm.pointerDown(50, 50, 0, 0);
    _ = wasm.pointerUp(50, 50, 0);
    const id = e.editing.?;
    try testing.expectEqual(0, withBytes("Hello ✓", wasm.setEditText, .{}));
    try testing.expectEqual(0, wasm.clearEditText());
    try testing.expectEqual(null, e.editing);
    try testing.expectEqualStrings("Hello ✓", e.doc.find(id).?.text);

    try testing.expectEqual(0, wasm.doubleClick(60, 60));
    try testing.expectEqual(id, e.editing.?);
    // An empty string arrives as zero bytes and removes the shape.
    try testing.expectEqual(0, withBytes("", wasm.setEditText, .{}));
    _ = wasm.clearEditText();
    try testing.expectEqual(null, e.doc.indexOf(id));
    _ = wasm.undo();
    try testing.expectEqualStrings("Hello ✓", e.doc.find(id).?.text);
    _ = wasm.redo();
    try testing.expectEqual(null, e.doc.indexOf(id));
}

test "kw_ inspector, layer and artboard calls" {
    kwOpen(null);
    defer kwClose();
    _ = wasm.init();
    _ = wasm.newDocument();
    const d = &wasm.editor.doc;
    const a = try d.addShape(.rect, 0, 0, 10, 10);
    const t = try d.addShape(.text, 0, 0, 10, 10);

    // Id 0 means the selection; a group is one undo step.
    try testing.expectEqual(0, wasm.selectAll());
    const steps = d.undo_stack.items.len;
    _ = wasm.beginEdit();
    _ = wasm.setNumber(0, 7, 0.5);
    _ = wasm.endUpdate();
    _ = wasm.setNumber(0, 7, 0.25);
    _ = wasm.endUpdate();
    _ = wasm.endEdit();
    try testing.expectEqual(steps + 1, d.undo_stack.items.len);
    try testing.expectEqual(.{ 0.25, 0.25 }, .{ d.find(a).?.opacity, d.find(t).?.opacity });

    try testing.expectEqual(0, wasm.setColor(a, 10, false, 9, 9, 9, 9));
    try testing.expectEqual(0, wasm.setColor(a, 11, true, 1, 2, 3, 4));
    try testing.expectEqual(0, wasm.setFlag(a, 14, true));
    try testing.expectEqual(0, wasm.setTextAlign(t, 2));
    try testing.expectEqual(0, withString(wasm.setString, .{ a, 0 }, "Card"));
    try testing.expectEqual(0, wasm.setNumber(t, 8, 0));
    _ = wasm.endUpdate();
    try testing.expectEqual(null, d.find(a).?.fill);
    try testing.expectEqual(Color{ .r = 1, .g = 2, .b = 3, .a = 4 }, d.find(a).?.stroke.?);
    try testing.expect(d.find(a).?.locked);
    try testing.expectEqual(.right, d.find(t).?.text_align);
    try testing.expectEqualStrings("Card", d.find(a).?.name);
    try testing.expectEqual(1, d.find(t).?.font_size);

    // Sizes <= 0 keep the current one; the background needs its flag.
    _ = wasm.setDocument(0, 600, false, true, 1, 2, 3, 255);
    _ = wasm.endUpdate();
    try testing.expectEqual(.{ 1280, 600 }, .{ d.width, d.height });
    try testing.expectEqual(Color.hex(0xFFFFFF), d.background.?);
    _ = wasm.setDocument(-1, -1, true, false, 0, 0, 0, 0);
    _ = wasm.endUpdate();
    try testing.expectEqual(null, d.background);
    _ = wasm.setDocument(640, 0, true, true, 1, 2, 3, 255);
    _ = wasm.endUpdate();
    try testing.expectEqual(.{ 640, 600 }, .{ d.width, d.height });
    try testing.expectEqual(Color{ .r = 1, .g = 2, .b = 3 }, d.background.?);

    // Layers: order, selection and removal.
    try testing.expectEqual(0, wasm.select(t, 0));
    try testing.expectEqual(0, wasm.select(a, 1));
    try testing.expectEqualSlices(Id, &.{ t, a }, d.selection.items);
    try testing.expectEqual(0, wasm.select(a, 2));
    try testing.expectEqualSlices(Id, &.{t}, d.selection.items);
    try testing.expectEqual(0, wasm.arrange(t, 3));
    try testing.expectEqual(0, d.indexOf(t).?);
    try testing.expectEqual(0, wasm.moveToIndex(t, 99));
    try testing.expectEqual(1, d.indexOf(t).?);
    try testing.expectEqual(0, wasm.moveLayer(t, 0, false));
    try testing.expectEqual(0, d.indexOf(t).?);
    try testing.expectEqual(0, wasm.arrange(0, 2));
    try testing.expectEqual(1, d.indexOf(t).?);
    try testing.expectEqual(0, wasm.nudge(5, -5));
    try testing.expectEqual(.{ 5, -5 }, .{ d.find(t).?.x, d.find(t).?.y });
    try testing.expectEqual(0, wasm.duplicateSelection());
    try testing.expectEqual(3, d.shapes.items.len);
    try testing.expectEqual(0, wasm.deleteSelection());
    try testing.expectEqual(2, d.shapes.items.len);
    try testing.expectEqual(0, wasm.clearSelection());
    try testing.expectEqual(0, d.selection.items.len);
    try testing.expectEqual(0, wasm.remove(a));
    try testing.expectEqualSlices(Id, &.{t}, &.{d.shapes.items[0].id});
}

test "kw_ keys and view calls" {
    kwOpen(null);
    defer kwClose();
    _ = wasm.init();
    const cv = &wasm.editor.cv;
    // Returns are KeyResult numbers: 0 unhandled, 1 handled, 4 save, 5 save as.
    try testing.expectEqual(4, withBytes("s", wasm.keyDown, .{ 4, 800, 600 }));
    try testing.expectEqual(5, withBytes("S", wasm.keyDown, .{ 1 | 4, 800, 600 }));
    try testing.expectEqual(0, withBytes("F5", wasm.keyDown, .{ 0, 800, 600 }));
    try testing.expectEqual(1, withBytes("r", wasm.keyDown, .{ 0, 800, 600 }));
    try testing.expectEqual(.rect, cv.tool);
    try testing.expectEqual(0, withBytes("r", wasm.keyDown, .{ 2, 800, 600 }));
    try testing.expectEqual(1, withBytes(" ", wasm.keyDown, .{ 0, 800, 600 }));
    try testing.expect(cv.space);
    try testing.expectEqual(0, withBytes("x", wasm.keyUp, .{}));
    try testing.expectEqual(1, withBytes(" ", wasm.keyUp, .{}));
    try testing.expect(!cv.space);

    try testing.expectEqual(0, wasm.zoomToFit(800, 600));
    try testing.expectApproxEqAbs(0.55, cv.zoom, 1e-6);
    try testing.expectEqual(0, wasm.zoomBy(2, 800, 600));
    try testing.expectApproxEqAbs(1.1, cv.zoom, 1e-6);
    try testing.expectEqual(0, wasm.resetZoom(800, 600));
    try testing.expectApproxEqAbs(1, cv.zoom, 1e-6);
}

test "kw_ files: a failed open leaves its message, save and export fill the buffer" {
    kwOpen(null);
    defer kwClose();
    _ = wasm.init();
    const d = &wasm.editor.doc;
    const n = d.shapes.items.len;

    const bad = "kannwas 2\n\nb = frame {fill: #12}\n";
    try expectFail(withString(wasm.load, .{ bad.ptr, bad.len }, "a.kw"), "Couldn't open a.kw: damaged (line 3)");
    try testing.expectEqual(n, d.shapes.items.len);

    _ = wasm.setNumber(d.shapes.items[0].id, 2, 3);
    _ = wasm.endUpdate();
    try testing.expect(wasm.editor.dirty());
    const len = wasm.save();
    try testing.expectEqual(@as(usize, @intCast(len)), kwOut().len);
    try testing.expect(std.mem.startsWith(u8, kwOut(), "kannwas 2\n"));
    const saved = try testing.allocator.dupe(u8, kwOut());
    defer testing.allocator.free(saved);
    try testing.expectEqual(0, wasm.markSaved());
    try testing.expect(!wasm.editor.dirty());

    try testing.expect(wasm.exportSvg() > 0);
    try testing.expect(std.mem.find(u8, kwOut(), "<svg") != null);
    try testing.expect(wasm.exportLayer(d.shapes.items[0].id, 2) > 0);
    try testing.expect(std.mem.startsWith(u8, kwOut(), "{\"width\":"));
    try expectFail(wasm.exportLayer(9999, 2), "No shape with that id");

    try testing.expectEqual(0, wasm.newDocument());
    try testing.expectEqual(0, wasm.editor.doc.shapes.items.len);
    try testing.expectEqual(0, withString(wasm.load, .{ saved.ptr, saved.len }, "b.kw"));
    try testing.expectEqual(n, wasm.editor.doc.shapes.items.len);
    try testing.expectEqual(3, wasm.editor.doc.shapes.items[0].x);
    try testing.expect(!wasm.editor.dirty());
    try testing.expectEqual(0, wasm.newDocument());
    try testing.expectEqual(0, wasm.exampleDocument());
    try testing.expectEqual(n, wasm.editor.doc.shapes.items.len);
}

test "kw_alloc and kw_free agree on zero-length buffers" {
    kwOpen(null);
    defer kwClose();
    const p = wasm.alloc(0).?;
    wasm.free(p, 0);
    const q = wasm.alloc(3).?;
    @memcpy(q[0..3], "abc");
    wasm.free(q, 3);
    try testing.expectEqual(wasm.test_gpa.allocations, wasm.test_gpa.deallocations);
}

test "kw_ calls out of memory fail with a message and keep the design" {
    kwOpen(0);
    defer kwClose();
    try testing.expectEqual(null, wasm.alloc(4));
    // The buffer has no room for the message, which still reaches JavaScript.
    try expectFail(wasm.init(), "Out of memory");

    kwClose();
    kwOpen(null);
    try testing.expectEqual(0, wasm.init());
    _ = wasm.state(); // gives the output buffer room for a message
    const d = &wasm.editor.doc;
    try d.selectAll();
    const n = d.shapes.items.len;
    const revision = d.revision;

    wasm.test_gpa.fail_index = wasm.test_gpa.alloc_index;
    try expectFail(wasm.duplicateSelection(), "Out of memory");
    // ⌘D straight from a key, with the key in memory JavaScript already owns.
    try expectFail(wasm.keyDown("d", 1, 4, 800, 600), "Out of memory");
    try testing.expectEqual(n, d.shapes.items.len);
    try testing.expectEqual(revision, d.revision);

    try expectFail(wasm.save(), "Out of memory");
    // Opening a design that needs memory fails like a damaged file would.
    const design = "kannwas 2\n\nb = frame {width: 10, height: 10}\n";
    try testing.expectEqual(-1, wasm.load(design, design.len, "b.kw", 4));
    try testing.expect(std.mem.startsWith(u8, kwOut(), "Couldn't open b.kw: "));
    try testing.expectEqual(n, d.shapes.items.len);
    try testing.expectEqual(revision, d.revision);

    wasm.test_gpa.fail_index = std.math.maxInt(usize);
    try testing.expectEqual(0, wasm.duplicateSelection());
    try testing.expectEqual(2 * n, d.shapes.items.len);
    try testing.expect(wasm.state() > 0);

    // Without room for the reason, the open still says why it failed.
    kwClose();
    kwOpen(null);
    try testing.expectEqual(0, wasm.init());
    wasm.test_gpa.fail_index = wasm.test_gpa.alloc_index;
    try expectFail(wasm.load(design, design.len, "b.kw", 4), "Out of memory");
    try expectFail(wasm.state(), "Out of memory");
}
