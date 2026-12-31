//! The floating layers list and the properties inspector.
//! Both read the document every frame and change it only
//! through its own methods, so the canvas redraws from the same state and
//! every change can be undone.
//!
//!     state.panels.layers(c, &state.doc);     // left panel
//!     state.panels.inspector(c, &state.doc, state.source);  // right sidebar
//!
//! A typing burst in one field, a slider drag or a scrub of a field's label
//! is one undo step: the step starts at the first real change (a click into
//! a field records nothing) and ends when the field loses the keyboard or
//! the pointer is let go.
const std = @import("std");
const ui = @import("nanoui").ui;
const document = @import("document.zig");
const theme = @import("theme.zig");
const source = @import("source.zig");

const Document = document.Document;
const Shape = document.Shape;
const Id = document.Id;

/// Every text field the panels own, one buffer each.
const Field = enum {
    rename,
    page_name,
    name,
    x,
    y,
    w,
    h,
    radius,
    opacity,
    fill,
    text,
    font_size,
    reply,
    comment,

    /// Whether the field is in the Layers panel, not the inspector.
    fn inLayers(f: Field) bool {
        return f == .rename or f == .page_name;
    }
};

/// What the Pages list asks the app to do once the frame is built: show a
/// page, add one, or remove one after asking.
pub const PageRequest = union(enum) { show: usize, add, remove: usize };

/// What `Panels.apply` writes.
const Value = union(enum) { num: f32, color: ?document.Color, str: []const u8 };

/// The color of a page name the list refused.
const refused_fg = ui.Color.hex(0xCF222E);

const fill_presets = [_]u24{ 0x1F1B16, 0xFFFFFF, 0xD9D4CC, 0xFF6B4A, 0xF5B83D, 0x3FB27F, 0x3B82F6, 0x8B5CF6 };

pub const Panels = struct {
    bufs: std.EnumArray(Field, ui.TextBuffer) = .initFill(.{}),
    search: ui.TextBuffer = .{},
    /// The field with the keyboard as of the last frame.
    focus: ?Field = null,
    /// The field that opened the undo step under way (`beginEdit`).
    session: ?Field = null,
    /// The shape the inspector showed last frame; 0 for none.
    shown: Id = 0,
    /// The layer whose name is being edited in the list; 0 for none.
    renaming: Id = 0,
    /// The page whose name is being edited in the Pages list; null for none.
    renaming_page: ?usize = null,
    /// Why the last page name was refused; "" for none.
    page_note: []const u8 = "",
    /// What the Pages list asked for this frame; the app does it.
    page_request: ?PageRequest = null,
    /// A field label being dragged to change its value.
    scrub: ?Scrub = null,
    /// The mode the user picked this frame, "" for none; the app draws
    /// the design in it once the frame is built.
    mode_request: ?[]const u8 = null,
    /// The variant the user picked this frame for the inspected instance;
    /// the app switches it once the frame is built.
    variant_request: ?VariantRequest = null,
    /// Layers whose contents the list hides. Every other layer with
    /// children shows them, so a new frame starts open.
    collapsed: std.AutoHashMapUnmanaged(Id, void) = .empty,
    /// The primary selection as the list last saw it; when another layer
    /// becomes primary, the list reveals it once.
    seen: Id = 0,
    /// The layer to show at the list's next frame: its ancestors opened and
    /// its row scrolled into view. 0 for none.
    reveal: Id = 0,
    /// Set by "Focus in layer view": the app opens Layers if it is closed.
    layers_request: bool = false,
    /// The layer double-clicked in the list this frame: the app pans the
    /// canvas to center it. 0 for none.
    center: Id = 0,
    /// Who signs new comments, and the time now in seconds since 1970, UTC;
    /// the app sets both before each frame.
    author: []const u8 = "",
    now: i64 = 0,
    /// What a new comment on the inspected layer is about: a property, or
    /// null for the layer itself.
    target: ?source.Key = null,
    /// The thread, by its place on the inspected layer, whose reply field
    /// is open.
    replying: ?usize = null,
    /// Resolved threads opened to show their comments, by layer and place.
    expanded: std.AutoHashMapUnmanaged(ThreadKey, void) = .empty,
    /// Set by a comment marker on the canvas: the inspector scrolls to its
    /// end, where the comments are, at its next frame.
    show_comments: bool = false,

    const Scrub = struct { field: Field, start: f32, from_x: f32 };

    pub const VariantRequest = struct { id: Id, name: []const u8 };
    const ThreadKey = struct { id: Id, index: usize };

    pub fn deinit(p: *Panels, gpa: std.mem.Allocator) void {
        for (&p.bufs.values) |*b| b.deinit();
        p.search.deinit();
        p.collapsed.deinit(gpa);
        p.expanded.deinit(gpa);
        p.* = .{};
    }

    pub fn closeLayers(p: *Panels, c: *ui.Context) void {
        if ((p.focus != null and p.focus.?.inLayers()) or ui.focusedId(c) == p.search.last_id) {
            ui.focusId(c, 0);
            p.focus = null;
        }
        p.renaming = 0;
        p.renaming_page = null;
        p.page_note = "";
        p.search.clear();
    }

    pub fn closeInspector(p: *Panels, c: *ui.Context, doc: *Document) void {
        p.endSession(doc);
        p.scrub = null;
        if (p.focus != null and !p.focus.?.inLayers()) {
            ui.focusId(c, 0);
            p.focus = null;
        }
    }

    // ---- layers ----------------------------------------------------------

    /// The layer list: each layer under the frame it belongs to, the top of
    /// the paint order first. Fills its parent. A layer that becomes the
    /// primary selection anywhere but in the list is revealed once: its
    /// ancestors open and its row scrolls into view, highlighted as
    /// selected. Scrolling and collapsing afterwards are the user's.
    pub fn layers(p: *Panels, c: *ui.Context, doc: *Document) void {
        ui.column(c, .{ .width = .fill, .height = .fill });
        defer ui.end(c);

        const primary: Id = if (doc.primarySelected()) |s| s.id else 0;
        if (primary != p.seen) {
            if (primary != 0) p.reveal = primary;
            p.seen = primary;
        }
        if (p.reveal != 0) {
            if (doc.indexOf(p.reveal) == null) p.reveal = 0 else p.expandAncestors(doc, p.reveal);
        }

        p.pages(c, doc);
        p.layersHeader(c, doc);
        const inset = ui.div(c).wFull().px(theme.inset).pb(8);
        const filter = ui.div(c).row().wFull().h(30).px(8).gap(6).itemsCenter().rounded(8).bg(theme.input_bg);
        ui.icon(c, "magnifyingglass", .{ .size = 13, .color = theme.muted });
        const escape = p.search.last_id != 0 and ui.focusedId(c) == p.search.last_id and c.input.key == .escape;
        const result = ui.textField(c, &p.search, .{ .width = .fill, .size = theme.font_size, .bare = true, .placeholder = "Search layers", .select_all_on_focus = true });
        if (result.focused) _ = filter.border(theme.accent);
        if (escape) p.search.clear();
        filter.end();
        inset.end();

        // A search lists the matching layers flat; otherwise the tree.
        const query = p.search.text();
        const rows: []const Row = if (query.len > 0)
            matchingRows(c.alloc(), doc, query) catch &.{}
        else
            treeRows(c.alloc(), doc, &p.collapsed) catch &.{};
        var nested = false;
        if (query.len == 0) for (rows) |r| {
            if (r.depth > 0 or r.children) nested = true;
        };

        ui.column(c, .{ .width = .fill, .grow = 1 });
        if (doc.shapes.items.len == 0) {
            ui.column(c, .{ .width = .fill, .padding = .xy(theme.inset + 4, 16), .gap = 4 });
            ui.text(c, "No layers yet", .{ .size = theme.font_size, .color = theme.text });
            ui.text(c, "Draw a rectangle, ellipse or text on the canvas.", .{ .size = theme.font_size, .color = theme.muted, .wrap = true });
            ui.end(c);
        } else if (rows.len == 0) {
            ui.column(c, .{ .width = .fill, .padding = .xy(theme.inset + 4, 0) });
            ui.text(c, "No matching layers", .{ .size = theme.font_size, .color = theme.muted });
            ui.end(c);
        }

        const list_id = c.peekId(null);
        if (p.reveal != 0) p.scrollToRow(c, list_id, rows);
        var renaming_seen = false;
        var list = ui.list(c, .{ .count = rows.len, .row_height = theme.row_height, .gap = row_gap, .padding = .xy(theme.inset - 2, 0) });
        while (list.next()) |k| {
            const r = rows[k];
            // A row's action may have added, removed or moved layers.
            const i = if (r.index < doc.shapes.items.len and doc.shapes.items[r.index].id == r.id) r.index else doc.indexOf(r.id) orelse {
                _ = c.leaf(.{ .height = .{ .px = theme.row_height } }, .none, null);
                continue;
            };
            p.layerRow(c, doc, i, r, nested);
            if (r.id == p.renaming) renaming_seen = true;
        }
        list.end();
        ui.end(c);
        if (!renaming_seen) p.renaming = 0;
        if (result.submitted) if (rows.len > 0) {
            doc.select(rows[0].id) catch |e| report(e);
            ui.focusId(c, 0);
        };
        // A selection made in the list needs no reveal: its row is in view.
        p.seen = if (doc.primarySelected()) |s| s.id else 0;

        ui.divider(c);
        arrangeBar(c, doc);
    }

    /// The design's pages, the shown one highlighted, with + to add one. A
    /// click shows a page, a double-click names it, and the bin, on the
    /// row under the pointer, removes it once the app has asked.
    fn pages(p: *Panels, c: *ui.Context, doc: *Document) void {
        ui.row(c, .{ .width = .fill, .height = .{ .px = 36 }, .padding = .xy(theme.inset + 6, 0), .gap = 10, .align_items = .center });
        ui.text(c, "Pages", .{ .size = theme.font_size, .weight = .semibold, .color = theme.text });
        ui.spacer(c);
        ui.key(c, "add-page");
        const b = c.open(.{ .width = .{ .px = 22 }, .height = .{ .px = 22 }, .radius = 5, .align_items = .center, .justify = .center }, null);
        const hit = c.interact(b, .{});
        if (hit.hovered) c.node(b).style.background = theme.hover_bg;
        ui.icon(c, "plus", .{ .size = 13, .color = if (hit.hovered) theme.text else theme.muted });
        ui.end(c);
        ui.tooltip(c, b, "Add a page", .{});
        if (hit.clicked) p.page_request = .add;
        ui.end(c);

        const n = doc.pageCount();
        if (p.renaming_page) |i| if (i >= n) {
            p.renaming_page = null;
        };
        // Up to five rows; more pages scroll.
        const shown: f32 = @floatFromInt(@min(n, 5));
        ui.column(c, .{ .width = .fill, .height = .{ .px = shown * (theme.row_height + row_gap) } });
        var list = ui.list(c, .{ .count = n, .row_height = theme.row_height, .gap = row_gap, .padding = .xy(theme.inset - 2, 0) });
        while (list.next()) |i| p.pageRow(c, doc, i);
        list.end();
        ui.end(c);
        if (p.page_note.len > 0) {
            ui.column(c, .{ .width = .fill, .padding = .{ .left = theme.inset + 6, .right = theme.inset, .top = 4 } });
            ui.text(c, p.page_note, .{ .size = theme.title_size, .color = refused_fg, .wrap = true });
            ui.end(c);
        }
        ui.column(c, .{ .width = .fill, .padding = .{ .top = 8 } });
        ui.divider(c);
        ui.end(c);
    }

    fn pageRow(p: *Panels, c: *ui.Context, doc: *Document, i: usize) void {
        const current = i == doc.page;
        ui.key(c, c.print("page-{d}", .{doc.pageId(i)}));
        const row = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = theme.row_height }, .padding = .{ .left = 8, .right = 8 }, .gap = 8, .align_items = .center, .radius = 5 }, null);
        const it = c.interact(row, .{});
        c.node(row).style.background = if (current) theme.accent_soft else if (it.hovered) theme.hover_bg else null;
        ui.icon(c, "doc", .{ .size = 13, .frame = 16, .color = if (current) theme.text else theme.muted });
        if (p.renaming_page == i) {
            p.pageNameField(c, doc, i);
        } else {
            ui.column(c, .{ .grow = 1, .clip = true });
            ui.text(c, doc.pageName(i), .{ .size = theme.font_size, .color = theme.text, .weight = if (current) .medium else .regular, .wrap = false });
            ui.end(c);
        }
        var removing = false;
        if (it.hovered and doc.pageCount() > 1 and p.renaming_page != i) {
            if (toggleIcon(c, "trash", false, true, "Delete page")) {
                p.page_request = .{ .remove = i };
                removing = true;
            }
        }
        c.end();
        if (removing) return;
        if (it.double_clicked) {
            p.renamePage(doc, i);
        } else if (it.clicked and !current) {
            p.page_request = .{ .show = i };
        }
        if (it.clicked) c.animationFrame();
    }

    /// Edits page `i`'s name in its row.
    pub fn renamePage(p: *Panels, doc: *const Document, i: usize) void {
        p.renaming_page = i;
        p.page_note = "";
        const buf = p.bufs.getPtr(.page_name);
        buf.set(doc.pageName(i));
        buf.focus();
        buf.want_selection = .{ 0, doc.pageName(i).len };
    }

    fn pageNameField(p: *Panels, c: *ui.Context, doc: *Document, i: usize) void {
        const buf = p.bufs.getPtr(.page_name);
        // Read before the field, which gives up the keyboard on Escape.
        const cancel = p.focus == .page_name and c.input.key == .escape;
        const r = ui.textField(c, buf, .{ .width = .fill, .size = theme.font_size, .bare = true, .label = "Page name" });
        if (cancel) {
            p.renaming_page = null;
            ui.focusId(c, 0);
        } else if (r.submitted or (!r.focused and p.focus == .page_name)) {
            p.page_note = "";
            doc.renamePage(i, buf.text()) catch |e| {
                p.page_note = switch (e) {
                    error.PageNameTaken => "Another page has that name.",
                    error.InvalidPageName => "A page needs a name on one line.",
                    else => blk: {
                        report(e);
                        break :blk "";
                    },
                };
            };
            p.renaming_page = null;
            if (r.focused) ui.focusId(c, 0);
        }
        if (r.focused) p.focus = .page_name else if (p.focus == .page_name) p.focus = null;
    }

    /// "Layers" with the layer count and, when frames hold layers, Collapse
    /// all while any of them is open, else Expand all. A search lists the
    /// layers flat, so it hides the control.
    fn layersHeader(p: *Panels, c: *ui.Context, doc: *Document) void {
        ui.row(c, .{ .width = .fill, .height = .{ .px = 36 }, .padding = .xy(theme.inset + 6, 0), .gap = 10, .align_items = .center });
        defer ui.end(c);
        ui.text(c, "Layers", .{ .size = theme.font_size, .weight = .semibold, .color = theme.text });
        ui.spacer(c);
        const frames = if (p.search.text().len > 0) &.{} else frameIds(c.alloc(), doc) catch &.{};
        if (frames.len > 0) {
            const open = for (frames) |id| {
                if (!p.collapsed.contains(id)) break true;
            } else false;
            const b = c.open(.{ .padding = .xy(6, 3), .radius = 5 }, null);
            const hit = c.interact(b, .{});
            if (hit.hovered) c.node(b).style.background = theme.hover_bg;
            ui.text(c, if (open) "Collapse all" else "Expand all", .{ .size = theme.title_size, .color = if (hit.hovered) theme.text else theme.muted });
            ui.end(c);
            if (hit.clicked) {
                if (open) {
                    for (frames) |id| p.collapsed.put(doc.gpa, id, {}) catch |e| report(e);
                } else p.collapsed.clearRetainingCapacity();
                c.animationFrame();
            }
        }
        ui.text(c, c.print("{d}", .{doc.shapes.items.len}), .{ .size = theme.title_size, .color = theme.muted });
    }

    /// Collapses (`close`) or expands frame `id` and every frame inside it,
    /// at any depth: an Alt- or Shift-click on its chevron.
    fn foldSubtree(p: *Panels, c: *ui.Context, doc: *Document, id: Id, close: bool) void {
        const frames = frameIds(c.alloc(), doc) catch |e| return report(e);
        for (frames) |f| {
            if (f != id and !doc.isDescendant(f, id)) continue;
            if (close) p.collapsed.put(doc.gpa, f, {}) catch |e| report(e) else _ = p.collapsed.remove(f);
        }
    }

    /// Opens every collapsed layer `id` sits in, and only those.
    fn expandAncestors(p: *Panels, doc: *Document, id: Id) void {
        var cur = (doc.find(id) orelse return).parent;
        var steps: usize = 0;
        while (cur) |a| : (steps += 1) {
            if (steps > doc.shapes.items.len) break; // a cycle of parents
            _ = p.collapsed.remove(a);
            cur = (doc.find(a) orelse break).parent;
        }
    }

    /// Scrolls `list` so the row of `p.reveal` shows, centered when it was
    /// out of view, then forgets the request. A row the list does not show
    /// (a search that leaves it out) is left alone. Waits a frame when the
    /// list has not been laid out yet.
    fn scrollToRow(p: *Panels, c: *ui.Context, list: u64, rows: []const Row) void {
        const k = for (rows, 0..) |r, k| {
            if (r.id == p.reveal) break k;
        } else {
            p.reveal = 0;
            return;
        };
        const box = c.rects.get(list) orelse return c.animationFrame();
        const top = @as(f32, @floatFromInt(k)) * (theme.row_height + row_gap);
        const now = ui.scrollOffset(c, list, .y);
        if (top < now or top + theme.row_height > now + box.h) {
            ui.setScrollOffset(c, list, .y, @max(0, top - (box.h - theme.row_height) / 2));
        }
        p.reveal = 0;
    }

    fn layerRow(p: *Panels, c: *ui.Context, doc: *Document, i: usize, r: Row, nested: bool) void {
        const s = doc.shapes.items[i];
        const id = s.id;
        const selected = doc.isSelected(id);
        const dim: f32 = if (s.visible) 1 else 0.45;

        ui.keyInt(c, id);
        const row_i = c.open(.{
            .direction = .row,
            .width = .fill,
            .height = .{ .px = theme.row_height },
            .padding = .{ .left = if (nested) 2 else 8, .right = 8 },
            .gap = 8,
            .align_items = .center,
            .radius = 5,
        }, null);
        const src = ui.dragSource(c, row_i, id);
        const it = src.interaction;
        c.node(row_i).style.background = if (selected) theme.accent_soft else if (it.hovered or src.dragging) theme.hover_bg else null;
        if (src.dragging) c.node(row_i).style.opacity = 0.6;

        // Where a dragged layer would land: a line above or below this row.
        if (ui.dragging(c)) |d| if (it.rect) |rect| if (d.payload != id and rect.contains(d.point)) {
            const above = d.point.y < rect.y + rect.h / 2;
            _ = c.leaf(.{ .absolute = true, .width = .{ .px = rect.w - 8 }, .height = .{ .px = 2 }, .radius = 1, .background = theme.accent, .offset = .{ .x = -4, .y = if (above) -1 else rect.h - 1 } }, .none, null);
        };
        if (it.rect) |rect| if (ui.dropTarget(c, rect)) |payload| {
            const above = c.input.mouse.y < rect.y + rect.h / 2;
            dropLayer(doc, @intCast(payload), i, above);
        };

        if (nested) {
            ui.row(c, .{ .gap = 2, .align_items = .center });
            if (r.depth > 0) _ = c.leaf(.{ .width = .{ .px = indent * @as(f32, @floatFromInt(r.depth)) } }, .none, null);
            if (r.children) {
                const open = !p.collapsed.contains(id);
                const b = c.open(.{ .width = .{ .px = 16 }, .height = .{ .px = 20 }, .radius = 4, .align_items = .center, .justify = .center }, null);
                const hit = c.interact(b, .{});
                if (hit.hovered) c.node(b).style.background = theme.text.alpha(0.08);
                ui.icon(c, if (open) "chevron.down" else "chevron.right", .{ .size = 10, .color = if (hit.hovered) theme.text else theme.muted });
                ui.end(c);
                ui.tooltip(c, b, if (open) "Collapse (Alt-click: everything inside too)" else "Expand (Alt-click: everything inside too)", .{});
                // Shift does what Alt does: NanoUI's GTK backend leaves Alt
                // out of clicks, so on Linux Alt-click never arrives.
                if (hit.clicked) {
                    if (c.input.alt or c.input.shift) {
                        p.foldSubtree(c, doc, id, open);
                    } else if (open) p.collapsed.put(doc.gpa, id, {}) catch |e| report(e) else _ = p.collapsed.remove(id);
                    c.animationFrame(); // this frame's rows were made before the click
                }
            } else _ = c.leaf(.{ .width = .{ .px = 16 } }, .none, null);
            ui.icon(c, kindIcon(s.kind), .{ .size = 13, .frame = 16, .color = (if (selected) theme.text else theme.muted).alpha(dim) });
            ui.end(c);
        } else {
            ui.icon(c, kindIcon(s.kind), .{ .size = 13, .frame = 16, .color = (if (selected) theme.text else theme.muted).alpha(dim) });
        }

        if (p.renaming == id) {
            p.renameField(c, doc, s);
        } else {
            ui.column(c, .{ .grow = 1, .clip = true });
            ui.text(c, s.name, .{ .size = theme.font_size, .color = theme.text.alpha(dim), .weight = if (selected) .medium else .regular, .wrap = false });
            ui.end(c);
        }

        const show_toggles = it.hovered or !s.visible or s.locked;
        // How many of its comment threads are open.
        var open: usize = 0;
        for (doc.threadsOf(id)) |t| {
            if (!t.resolved()) open += 1;
        }
        if (open > 0 and !show_toggles) {
            const badge = c.open(.{ .min_width = 18, .height = .{ .px = 16 }, .padding = .xy(5, 0), .radius = 8, .align_items = .center, .justify = .center, .background = theme.accent.alpha(0.12) }, null);
            ui.text(c, c.print("{d}", .{open}), .{ .size = theme.title_size - 1, .weight = .medium, .color = theme.accent });
            ui.end(c);
            ui.tooltip(c, badge, if (open == 1) "1 open comment thread" else c.print("{d} open comment threads", .{open}), .{});
        }
        if (show_toggles) {
            if (toggleIcon(c, if (s.locked) "lock.fill" else "lock.open", s.locked, it.hovered, if (s.locked) "Unlock" else "Lock")) {
                if (doc.edit(id)) |shape| shape.locked = !shape.locked else |e| report(e);
            }
            if (toggleIcon(c, "eye.slash", !s.visible, it.hovered, if (s.visible) "Hide" else "Show")) {
                if (doc.edit(id)) |shape| shape.visible = !shape.visible else |e| report(e);
            }
        }
        c.end();

        if (it.double_clicked) {
            doc.select(id) catch |e| report(e);
            p.center = id;
        } else if (it.clicked) {
            selectFromList(c, doc, id);
        }
        // This frame drew the rows and the canvas before the click.
        if (it.clicked) c.animationFrame();
    }

    /// Edits layer `id`'s name in its row, revealed first.
    pub fn rename(p: *Panels, doc: *Document, id: Id) void {
        const s = doc.find(id) orelse return;
        p.renaming = id;
        p.reveal = id;
        p.search.clear();
        const buf = p.bufs.getPtr(.rename);
        buf.set(s.name);
        buf.focus();
        buf.want_selection = .{ 0, s.name.len };
    }

    fn renameField(p: *Panels, c: *ui.Context, doc: *Document, s: Shape) void {
        const buf = p.bufs.getPtr(.rename);
        // Read before the field, which gives up the keyboard on Escape.
        const cancel = p.focus == .rename and c.input.key == .escape;
        const r = ui.textField(c, buf, .{ .width = .fill, .size = theme.font_size, .bare = true, .label = "Layer name" });
        if (cancel) {
            p.renaming = 0;
            ui.focusId(c, 0);
        } else if (r.submitted or (!r.focused and p.focus == .rename)) {
            const name = std.mem.trim(u8, buf.text(), " ");
            if (name.len > 0 and !std.mem.eql(u8, name, s.name)) doc.setName(s.id, name) catch |e| report(e);
            p.renaming = 0;
            if (r.focused) ui.focusId(c, 0);
        }
        if (r.focused) p.focus = .rename else if (p.focus == .rename) p.focus = null;
    }

    // ---- inspector -------------------------------------------------------

    /// The properties of the selection; the primary shape's values are
    /// shown and edits apply to every selected shape. Fills its parent.
    /// Under a value that comes from a design token, `src` names the token
    /// and the aliases it resolves through.
    pub fn inspector(p: *Panels, c: *ui.Context, doc: *Document, src: *source.Source) void {
        ui.column(c, .{ .width = .fill, .height = .fill });
        defer ui.end(c);

        const primary = doc.primarySelected();
        const id: Id = if (primary) |s| s.id else 0;
        if (id != p.shown) {
            // Another shape: its values replace whatever was being typed.
            p.endSession(doc);
            if (p.focus) |f| if (!f.inLayers()) {
                ui.focusId(c, 0);
                p.focus = null;
            };
            p.scrub = null;
            p.shown = id;
            p.target = null;
            p.replying = null;
            p.bufs.getPtr(.reply).clear();
            p.bufs.getPtr(.comment).clear();
        }
        var focused: ?Field = if (p.focus) |f| (if (f.inLayers()) f else null) else null;

        const s = primary orelse {
            header(c, "Inspector", "");
            // Scrolls when a design has more modes than the panel holds.
            p.scrollToComments(c);
            ui.scroll(c, .{ .width = .fill, .grow = 1, .padding = .xy(theme.inset + 6, 16), .gap = 4, .scrollbar = .{ .overlay = theme.muted } });
            ui.text(c, "Nothing selected", .{ .size = theme.font_size, .color = theme.text });
            ui.text(c, "Select a layer to edit its position, size, fill and text.", .{ .size = theme.font_size, .color = theme.muted, .wrap = true });
            ui.textf(c, .{ .size = theme.font_size, .color = theme.muted }, "Artboard {d:.0} × {d:.0}", .{ doc.width, doc.height });
            const modes = src.modes(c.alloc()) catch &.{};
            if (modes.len > 0) {
                section(c, "Mode");
                modeRow(p, c, modes, src.activeMode());
            }
            p.comments(c, doc, Document.artboard, null, &focused);
            ui.end(c);
            p.focus = focused;
            p.endUnlessActive(c, doc);
            return;
        };
        const n = doc.selection.items.len;
        const kind = s.kind;

        if (n > 1) header(c, c.print("{d} layers", .{n}), "") else header(c, kindLabel(kind), "");
        p.scrollToComments(c);
        ui.scroll(c, .{ .width = .fill, .grow = 1, .padding = .{ .left = 16, .right = 16, .bottom = 16 }, .gap = 7, .scrollbar = .{ .overlay = theme.muted } });
        defer ui.end(c);

        if (focusButton(c)) p.focusInLayers(id);

        if (n == 1) {
            const name = ui.div(c).row().wFull().itemsCenter();
            ui.text(c, "Name", .{ .size = theme.font_size, .color = theme.muted });
            ui.spacer(c);
            const field = ui.div(c).w(152);
            if (p.textInput(c, doc, .name, s.name, .{ .placeholder = "Name" })) |v| p.apply(doc, .name, .{ .str = v });
            if (p.focus == .name) focused = .name;
            field.end();
            name.end();
            // An instance of a component with variants picks among them.
            if (source.variantChoices(src, c.alloc(), id) catch null) |v| {
                section(c, "Variant");
                if (segmentRow(c, v.names, v.names, v.current)) |i| p.variant_request = .{ .id = id, .name = v.names[i] };
            }
        }

        section(c, "Size");
        p.numberField(c, doc, .w, "Width", s.w, &focused);
        tokenRow(c, doc, src, s.*, .width);
        p.numberField(c, doc, .h, "Height", s.h, &focused);
        tokenRow(c, doc, src, s.*, .height);
        section(c, "Position");
        p.numberField(c, doc, .x, "X", s.x, &focused);
        tokenRow(c, doc, src, s.*, .left);
        p.numberField(c, doc, .y, "Y", s.y, &focused);
        tokenRow(c, doc, src, s.*, .top);

        section(c, "Appearance");
        p.opacityRow(c, doc, s.opacity);
        tokenRow(c, doc, src, s.*, .opacity);
        if (kind == .rect) {
            p.numberField(c, doc, .radius, "Radius", s.corner_radius, &focused);
            tokenRow(c, doc, src, s.*, .corner_radius);
        }

        section(c, if (kind == .text) "Color" else "Fill");
        p.fillRows(c, doc, s.fill, tokenChain(c, doc, src, s.*, .fill), &focused);

        if (kind == .text) {
            section(c, "Text");
            if (p.textInput(c, doc, .text, s.text, .{ .placeholder = "Text", .multiline = true, .max_lines = 6 })) |v| p.apply(doc, .text, .{ .str = v });
            if (p.focus == .text) focused = .text;
            tokenRow(c, doc, src, s.*, .contents);
            p.numberField(c, doc, .font_size, "Font size", s.font_size, &focused);
            tokenRow(c, doc, src, s.*, .font_size);
            alignRow(c, doc, s.text_align);
        }

        if (n == 1) p.comments(c, doc, id, kind, &focused);

        p.focus = focused;
        p.endUnlessActive(c, doc);
    }

    /// Shows layer `id` in the layer list at its next frame, wherever the
    /// list was scrolled and whichever frames around it were collapsed.
    /// Clears a search, which could leave its row out, and asks the app to
    /// open Layers.
    pub fn focusInLayers(p: *Panels, id: Id) void {
        p.reveal = id;
        p.search.clear();
        p.layers_request = true;
    }

    fn numberField(p: *Panels, c: *ui.Context, doc: *Document, field: Field, label_text: []const u8, value: f32, focused: *?Field) void {
        const row = ui.div(c).row().wFull().h(theme.row_height).gap(6).itemsCenter();
        defer row.end();

        // The label is a handle: dragging it left or right changes the value.
        const handle = c.open(.{ .height = .fill, .padding = .{ .right = 8 }, .justify = .center, .min_width = 24 }, null);
        const hit = c.interact(handle, .{});
        ui.text(c, label_text, .{ .size = theme.font_size, .color = if (hit.hovered or (p.scrub != null and p.scrub.?.field == field)) theme.text else theme.muted });
        ui.end(c);
        if (hit.hovered or hit.pressed) c.cursor = .resize_left_right;
        if (hit.pressed) {
            if (p.scrub == null or p.scrub.?.field != field) {
                p.scrub = .{ .field = field, .start = value, .from_x = c.input.mouse.x };
                if (p.focus) |f| if (!f.inLayers()) {
                    ui.focusId(c, 0);
                    p.focus = null;
                    focused.* = null;
                };
            }
            const sc = p.scrub.?;
            const step: f32 = if (c.input.shift) 10 else 1;
            const v = sc.start + @round((c.input.mouse.x - sc.from_x) / 2) * step;
            if (v != value) p.apply(doc, field, .{ .num = v });
        } else if (p.scrub != null and p.scrub.?.field == field) {
            p.scrub = null;
        }

        ui.spacer(c);
        const frame = ui.div(c).w(78).hFull().px(10).justifyCenter().rounded(theme.radius).bg(theme.input_bg);
        const buf = p.bufs.getPtr(field);
        if (p.focus != field) syncBuffer(buf, formatNumber(c, value));
        const r = ui.textField(c, buf, .{ .width = .fill, .size = theme.font_size, .bare = true, .mono = true, .label = label_text, .filter = numberChar });
        frame.end();
        const unit = ui.div(c).w(34).hFull().center().rounded(theme.radius).bg(theme.input_bg);
        ui.text(c, "pt", .{ .size = theme.font_size, .color = theme.text });
        unit.end();
        if (r.focused) {
            focused.* = field;
            _ = frame.border(theme.accent);
            var bump: f32 = 0;
            if (c.input.key == .up) bump = 1;
            if (c.input.key == .down) bump = -1;
            if (bump != 0) {
                const v = value + bump * (if (c.input.shift) @as(f32, 10) else 1);
                p.apply(doc, field, .{ .num = v });
                buf.set(formatNumber(c, clampField(field, v)));
            } else if (r.changed) {
                if (parseNumber(buf.text())) |v| p.apply(doc, field, .{ .num = v });
            }
            if (r.submitted) ui.focusId(c, 0);
        }
    }

    fn opacityRow(p: *Panels, c: *ui.Context, doc: *Document, opacity: f32) void {
        ui.row(c, .{ .width = .fill, .gap = 10, .align_items = .center, .height = .{ .px = theme.row_height } });
        defer ui.end(c);
        ui.text(c, "Opacity", .{ .size = theme.font_size, .color = theme.muted });
        var v = opacity;
        ui.column(c, .{ .grow = 1, .width = .{ .px = 0 } });
        if (ui.slider(c, &v, .{ .width = .fill, .label = "Opacity" })) p.apply(doc, .opacity, .{ .num = @round(v * 100) / 100 });
        ui.end(c);
        ui.row(c, .{ .width = .{ .px = 58 }, .height = .fill, .align_items = .center, .justify = .center, .radius = theme.radius, .background = theme.input_bg });
        ui.textf(c, .{ .size = theme.font_size, .color = theme.text }, "{d:.0}%", .{opacity * 100});
        ui.end(c);
    }

    fn fillRows(p: *Panels, c: *ui.Context, doc: *Document, fill: ?document.Color, tokens: []const source.TokenRef, focused: *?Field) void {
        if (fill) |col| {
            ui.row(c, .{ .width = .fill, .gap = 8, .align_items = .center });
            const frame = c.open(.{ .direction = .row, .grow = 1, .width = .{ .px = 0 }, .height = .{ .px = theme.row_height }, .padding = .{ .left = 6, .right = 8 }, .gap = 8, .align_items = .center, .radius = theme.radius, .background = theme.input_bg, .border = theme.input_bg }, null);
            _ = c.leaf(.{ .width = .{ .px = 16 }, .height = .{ .px = 16 }, .radius = 4, .background = toUi(col), .border = theme.text.alpha(0.18) }, .none, null);
            ui.text(c, "#", .{ .size = theme.font_size, .color = theme.muted });
            const buf = p.bufs.getPtr(.fill);
            if (p.focus != .fill) syncBuffer(buf, formatHex(c, col));
            const r = ui.textField(c, buf, .{ .width = .fill, .size = theme.font_size, .bare = true, .mono = true, .label = "Fill color", .filter = hexChar });
            if (r.focused) {
                focused.* = .fill;
                c.node(frame).style.border = theme.accent;
                if (r.changed) if (parseHex(buf.text())) |v| p.apply(doc, .fill, .{ .color = v });
                if (r.submitted) ui.focusId(c, 0);
            }
            ui.end(c);
            if (iconButton(c, "minus", "Remove fill", true)) p.apply(doc, .fill, .{ .color = null });
            ui.end(c);
            tokenChips(c, tokens);

            ui.row(c, .{ .width = .fill, .gap = 6, .padding = .{ .top = 2 } });
            for (fill_presets) |hex| {
                const pc = document.Color.hex(hex);
                const current = pc.r == col.r and pc.g == col.g and pc.b == col.b;
                const sw = c.open(.{ .width = .{ .px = 20 }, .height = .{ .px = 20 }, .radius = 10, .background = toUi(pc), .border = if (current) theme.accent else theme.text.alpha(0.15), .border_width = if (current) 2 else 1 }, null);
                const hit = c.interact(sw, .{});
                ui.end(c);
                if (hit.clicked and !current) p.apply(doc, .fill, .{ .color = .{ .r = pc.r, .g = pc.g, .b = pc.b, .a = col.a } });
            }
            ui.end(c);
        } else {
            ui.row(c, .{ .width = .fill, .gap = 8, .align_items = .center, .height = .{ .px = theme.row_height } });
            ui.text(c, "No fill", .{ .size = theme.font_size, .color = theme.muted });
            ui.spacer(c);
            if (iconButton(c, "plus", "Add fill", true)) p.apply(doc, .fill, .{ .color = document.Color.hex(0xD9D4CC) });
            ui.end(c);
        }
    }

    /// A one-field row bound to a string of the shape; returns the new text
    /// when the user changed it this frame.
    fn textInput(p: *Panels, c: *ui.Context, doc: *Document, field: Field, value: []const u8, opts: struct { placeholder: []const u8, multiline: bool = false, max_lines: u16 = 1 }) ?[]const u8 {
        _ = doc;
        const buf = p.bufs.getPtr(field);
        if (p.focus != field) syncBuffer(buf, value);
        const frame = c.open(.{ .direction = .row, .width = .fill, .min_height = theme.row_height, .padding = .xy(8, 6), .align_items = .center, .radius = theme.radius, .background = theme.input_bg, .border = theme.input_bg }, null);
        defer ui.end(c);
        const r = ui.textField(c, buf, .{ .width = .fill, .size = theme.font_size, .bare = true, .placeholder = opts.placeholder, .label = opts.placeholder, .multiline = opts.multiline, .max_lines = opts.max_lines });
        if (r.focused) {
            p.focus = field;
            c.node(frame).style.border = theme.accent;
            if (r.submitted and !opts.multiline) ui.focusId(c, 0);
        } else if (p.focus == field) p.focus = null;
        if (r.changed and r.focused) return buf.text();
        return null;
    }

    // ---- comments --------------------------------------------------------

    /// Scrolls the inspector's list, which opens next, to its end when a
    /// marker asked for the comments.
    fn scrollToComments(p: *Panels, c: *ui.Context) void {
        if (!p.show_comments) return;
        p.show_comments = false;
        ui.scrollToEnd(c, c.peekId(null));
    }

    /// The comment threads of layer `id`, or of the artboard for a null
    /// `kind`, then a field to start one about it or one of its properties.
    /// Open threads show their comments and a reply field; resolved ones
    /// fold to one line until opened.
    fn comments(p: *Panels, c: *ui.Context, doc: *Document, id: Id, kind: ?document.Kind, focused: *?Field) void {
        const threads = doc.threadsOf(id);
        var open: usize = 0;
        for (threads) |t| {
            if (!t.resolved()) open += 1;
        }
        ui.row(c, .{ .width = .fill, .padding = .{ .top = 12, .bottom = 4 }, .align_items = .center });
        ui.text(c, "Comments", .{ .size = theme.font_size, .weight = .semibold, .color = theme.text });
        ui.spacer(c);
        if (threads.len > 0) ui.text(c, c.print("{d} open", .{open}), .{ .size = theme.title_size, .color = theme.muted });
        ui.end(c);

        for (threads, 0..) |t, i| {
            // A change replaces the threads this loop walks; the next frame
            // shows the new ones.
            if (p.thread(c, doc, id, kind == null, t, i, focused)) {
                c.animationFrame();
                break;
            }
        }

        // What a new comment is about: the layer, or a property it shows.
        ui.row(c, .{ .width = .fill, .padding = .all(2), .gap = 2, .wrap_rows = 3, .radius = theme.radius, .background = theme.input_bg });
        const keys = commentKeys(kind);
        for (0..keys.len + 1) |k| {
            const key: ?source.Key = if (k == 0) null else keys[k - 1];
            const on = key == p.target;
            const seg = c.open(.{ .grow = 1, .height = .{ .px = theme.row_height - 6 }, .padding = .xy(7, 0), .radius = theme.radius - 2, .align_items = .center, .justify = .center, .background = if (on) theme.text else null }, null);
            const hit = c.interact(seg, .{});
            if (hit.hovered and !on) c.node(seg).style.background = theme.hover_bg.alpha(0.5);
            ui.text(c, if (key) |x| x.text() else if (kind == null) "Artboard" else "Layer", .{ .size = theme.title_size, .color = if (on) .white else theme.muted, .weight = if (on) .medium else .regular });
            ui.end(c);
            if (hit.clicked) p.target = key;
        }
        ui.end(c);
        const about = if (p.target) |key| c.print("Comment on {s}", .{key.text()}) else if (kind == null) "Comment on the artboard" else "Comment on this layer";
        if (p.commentField(c, .comment, about, focused)) |text| {
            const property = if (p.target) |key| key.text() else "";
            var list: std.ArrayList(document.Thread) = .empty;
            list.appendSlice(c.alloc(), threads) catch |e| return report(e);
            list.append(c.alloc(), .{ .property = property, .comments = p.newComment(c, text) }) catch |e| return report(e);
            p.setThreads(doc, id, list.items);
        }
        ui.text(c, c.print("Signed {s}, saved in the design", .{p.signature()}), .{ .size = theme.title_size, .color = theme.muted, .wrap = true });
    }

    /// One thread as a card; returns true when the user changed it.
    fn thread(p: *Panels, c: *ui.Context, doc: *Document, id: Id, on_artboard: bool, t: document.Thread, i: usize, focused: *?Field) bool {
        const key: ThreadKey = .{ .id = id, .index = i };
        const shows = !t.resolved() or p.expanded.contains(key);
        ui.keyInt(c, i);
        ui.column(c, .{ .width = .fill, .padding = .all(8), .gap = 6, .radius = theme.radius, .border = theme.border, .background = if (t.resolved()) theme.input_bg else null });
        defer ui.end(c);

        ui.row(c, .{ .width = .fill, .gap = 4, .align_items = .center });
        if (t.resolved()) {
            if (iconButton(c, if (shows) "chevron.down" else "chevron.right", if (shows) "Fold" else "Show the comments", true)) {
                if (shows) _ = p.expanded.remove(key) else p.expanded.put(doc.gpa, key, {}) catch |e| report(e);
                c.animationFrame();
            }
        }
        ui.row(c, .{ .padding = .xy(7, 3), .radius = 5, .background = theme.accent.alpha(0.1) });
        ui.text(c, if (t.property.len > 0) t.property else if (on_artboard) "Artboard" else "Layer", .{ .size = theme.font_size - 1, .mono = t.property.len > 0, .color = theme.accent });
        ui.end(c);
        if (t.resolved()) ui.text(c, "Resolved", .{ .size = theme.title_size, .color = theme.muted });
        ui.spacer(c);
        var changed = false;
        if (t.resolved()) {
            if (iconButton(c, "arrow.clockwise", "Reopen", true)) {
                p.resolve(c, doc, id, i, false);
                changed = true;
            }
        } else if (iconButton(c, "checkmark", "Resolve", true)) {
            p.resolve(c, doc, id, i, true);
            changed = true;
        }
        if (iconButton(c, "trash", "Delete thread", true)) {
            const old = doc.threadsOf(id);
            var list: std.ArrayList(document.Thread) = .empty;
            list.appendSlice(c.alloc(), old[0..i]) catch |e| report(e);
            list.appendSlice(c.alloc(), old[i + 1 ..]) catch |e| report(e);
            p.expanded.clearRetainingCapacity();
            p.replying = null;
            p.setThreads(doc, id, list.items);
            changed = true;
        }
        ui.end(c);
        if (changed) return true;

        if (!shows) {
            const first = t.comments[0];
            // Its first line: the summary is one line.
            const line = first.text[0 .. std.mem.findScalar(u8, first.text, '\n') orelse first.text.len];
            const more = t.comments.len - 1;
            ui.text(c, if (more > 0) c.print("{s}: {s} · {d} more", .{ first.by, line, more }) else c.print("{s}: {s}", .{ first.by, line }), .{ .size = theme.font_size, .color = theme.muted, .truncate = .ellipsis });
            return false;
        }
        for (t.comments) |m| {
            ui.column(c, .{ .width = .fill, .gap = 2 });
            ui.row(c, .{ .width = .fill, .gap = 6, .align_items = .center });
            ui.text(c, m.by, .{ .size = theme.font_size, .weight = .semibold, .color = theme.text, .truncate = .ellipsis });
            ui.text(c, shortTime(c, m.at), .{ .size = theme.title_size, .color = theme.muted });
            ui.end(c);
            ui.text(c, m.text, .{ .size = theme.font_size, .color = theme.text, .wrap = true });
            ui.end(c);
        }
        if (t.resolved()) {
            ui.text(c, c.print("Resolved by {s}, {s}", .{ t.resolved_by, shortTime(c, t.resolved_at) }), .{ .size = theme.title_size, .color = theme.muted, .wrap = true });
            return false;
        }
        if (p.replying == i) {
            if (p.commentField(c, .reply, "Reply", focused)) |text| {
                const old = doc.threadsOf(id);
                const list = c.alloc().dupe(document.Thread, old) catch |e| {
                    report(e);
                    return false;
                };
                const added = c.alloc().alloc(document.Comment, old[i].comments.len + 1) catch |e| {
                    report(e);
                    return false;
                };
                @memcpy(added[0 .. added.len - 1], old[i].comments);
                added[added.len - 1] = p.newComment(c, text)[0];
                list[i].comments = added;
                p.replying = null;
                p.setThreads(doc, id, list);
                return true;
            }
        } else {
            const b = c.open(.{ .padding = .xy(6, 3), .radius = 5 }, null);
            const hit = c.interact(b, .{});
            if (hit.hovered) c.node(b).style.background = theme.hover_bg;
            ui.text(c, "Reply", .{ .size = theme.title_size, .color = if (hit.hovered) theme.text else theme.accent });
            ui.end(c);
            if (hit.clicked) {
                p.replying = i;
                const buf = p.bufs.getPtr(.reply);
                buf.clear();
                buf.focus();
                c.animationFrame();
            }
        }
        return false;
    }

    /// A field for a comment, Shift+Enter starting a new line; returns its
    /// trimmed text when the user pressed Enter on some, and empties it.
    fn commentField(p: *Panels, c: *ui.Context, field: Field, placeholder: []const u8, focused: *?Field) ?[]const u8 {
        const buf = p.bufs.getPtr(field);
        const frame = c.open(.{ .direction = .row, .width = .fill, .min_height = theme.row_height, .padding = .xy(8, 6), .align_items = .center, .radius = theme.radius, .background = theme.input_bg, .border = theme.input_bg }, null);
        const r = ui.textField(c, buf, .{ .width = .fill, .size = theme.font_size, .bare = true, .placeholder = placeholder, .label = placeholder, .multiline = true, .max_lines = 6 });
        ui.end(c);
        if (!r.focused) return null;
        focused.* = field;
        c.node(frame).style.border = theme.accent;
        if (!r.submitted) return null;
        const text = std.mem.trim(u8, buf.text(), " \t\r\n");
        if (text.len == 0) return null;
        const out = c.alloc().dupe(u8, text) catch |e| {
            report(e);
            return null;
        };
        buf.clear();
        ui.focusId(c, 0);
        return out;
    }

    /// One comment, signed and timed now, for this frame.
    fn newComment(p: *Panels, c: *ui.Context, text: []const u8) []const document.Comment {
        const out = c.alloc().alloc(document.Comment, 1) catch |e| {
            report(e);
            return &.{};
        };
        out[0] = .{ .by = p.signature(), .at = p.time(c), .text = text };
        return out;
    }

    fn signature(p: *const Panels) []const u8 {
        return if (p.author.len > 0) p.author else "unknown";
    }

    fn time(p: *const Panels, c: *ui.Context) []const u8 {
        var buf: [20]u8 = undefined;
        return c.alloc().dupe(u8, document.formatTime(&buf, p.now)) catch "1970-01-01T00:00:00Z";
    }

    fn resolve(p: *Panels, c: *ui.Context, doc: *Document, id: Id, i: usize, on: bool) void {
        const list = c.alloc().dupe(document.Thread, doc.threadsOf(id)) catch |e| return report(e);
        list[i].resolved_by = if (on) p.signature() else "";
        list[i].resolved_at = if (on) p.time(c) else "";
        if (p.replying == i) p.replying = null;
        p.setThreads(doc, id, list);
    }

    /// Replaces layer `id`'s threads as one undo step of its own.
    fn setThreads(p: *Panels, doc: *Document, id: Id, list: []const document.Thread) void {
        p.endSession(doc);
        doc.setThreads(id, list) catch |e| report(e);
    }

    // ---- changes ---------------------------------------------------------

    /// Writes `v` to `field` of every selected shape that has it, as part
    /// of the undo step `field` holds open.
    fn apply(p: *Panels, doc: *Document, field: Field, v: Value) void {
        var changes = false;
        for (doc.selection.items) |id| {
            const s = doc.find(id) orelse continue;
            if (differs(s, field, v)) changes = true;
        }
        if (!changes) return;
        if (p.session != field or !doc.editing) {
            p.endSession(doc);
            doc.beginEdit() catch |e| return report(e);
            p.session = field;
        }
        for (doc.selection.items) |id| {
            const s = doc.find(id) orelse continue;
            if (!differs(s, field, v)) continue;
            switch (v) {
                .str => |str| (if (field == .name) doc.setName(id, str) else doc.setText(id, str)) catch |e| report(e),
                .num => |n| switch (field) {
                    // X and Y carry a frame's children along.
                    .x => doc.moveTo(id, n, s.y) catch |e| report(e),
                    .y => doc.moveTo(id, s.x, n) catch |e| report(e),
                    else => {
                        const shape = doc.edit(id) catch |e| return report(e);
                        numberSlot(shape, field).* = clampField(field, n);
                    },
                },
                .color => |col| (doc.edit(id) catch |e| return report(e)).fill = col,
            }
        }
    }

    pub fn endSession(p: *Panels, doc: *Document) void {
        if (p.session != null) doc.endEdit();
        p.session = null;
    }

    /// Closes the undo step once its field is let go: the keyboard left it,
    /// or the pointer that drags a slider or label was released.
    fn endUnlessActive(p: *Panels, c: *ui.Context, doc: *Document) void {
        const f = p.session orelse return;
        const held = switch (f) {
            .opacity => c.input.down,
            else => p.focus == f or (p.scrub != null and p.scrub.?.field == f),
        };
        if (!held) p.endSession(doc);
    }
};

// ---- layer list helpers --------------------------------------------------

/// Points between rows, and how far each level of nesting moves a row in.
const row_gap: f32 = 1;
const indent: f32 = 14;

/// One row of the layer list: a layer, how deep it is nested, and whether
/// it has children to show or hide. `index` is its paint index when the
/// rows were made.
const Row = struct { id: Id, index: usize, depth: u32, children: bool };

/// The layer tree as the list shows it: each layer followed by its
/// children, siblings top of the paint order first, and nothing inside a
/// collapsed layer. A layer whose parent is missing is at the top level. A
/// cycle of parents, which only a damaged file has, is broken where the
/// walk first meets it, so every layer is listed once.
fn treeRows(a: std.mem.Allocator, doc: *const Document, collapsed: *const std.AutoHashMapUnmanaged(Id, void)) std.mem.Allocator.Error![]Row {
    const shapes = doc.shapes.items;
    const n = shapes.len;
    const none = std.math.maxInt(usize);
    var at: std.AutoHashMapUnmanaged(Id, usize) = .empty;
    try at.ensureTotalCapacity(a, @intCast(n));
    for (shapes, 0..) |s, i| at.putAssumeCapacity(s.id, i);

    // Each layer's children as a linked list, bottom of the paint order
    // first, so pushing them in order pops the top one first.
    const parent = try a.alloc(usize, n);
    const first = try a.alloc(usize, n);
    const last = try a.alloc(usize, n);
    const next = try a.alloc(usize, n);
    @memset(first, none);
    @memset(next, none);
    for (shapes, 0..) |s, i| {
        parent[i] = if (s.parent) |pid| at.get(pid) orelse none else none;
        if (parent[i] == i) parent[i] = none;
        const p = parent[i];
        if (p == none) continue;
        if (first[p] == none) first[p] = i else next[last[p]] = i;
        last[p] = i;
    }

    const seen = try a.alloc(bool, n);
    @memset(seen, false);
    var rows: std.ArrayList(Row) = try .initCapacity(a, n);
    const Item = struct { index: usize, depth: u32, shown: bool };
    var stack: std.ArrayList(Item) = .empty;
    // Real top-level layers first; then whatever only a cycle reaches.
    for ([_]bool{ true, false }) |roots_only| {
        var i = n;
        while (i > 0) {
            i -= 1;
            if (seen[i] or (roots_only and parent[i] != none)) continue;
            seen[i] = true;
            try stack.append(a, .{ .index = i, .depth = 0, .shown = true });
            while (stack.pop()) |item| {
                const s = shapes[item.index];
                if (item.shown) rows.appendAssumeCapacity(.{ .id = s.id, .index = item.index, .depth = item.depth, .children = first[item.index] != none });
                const open = item.shown and !collapsed.contains(s.id);
                var ch = first[item.index];
                while (ch != none) : (ch = next[ch]) {
                    if (seen[ch]) continue;
                    seen[ch] = true;
                    try stack.append(a, .{ .index = ch, .depth = item.depth + 1, .shown = open });
                }
            }
        }
    }
    return rows.items;
}

/// Every layer that holds another one, each once.
fn frameIds(a: std.mem.Allocator, doc: *const Document) std.mem.Allocator.Error![]const Id {
    var ids: std.AutoHashMapUnmanaged(Id, bool) = .empty;
    try ids.ensureTotalCapacity(a, @intCast(doc.shapes.items.len));
    for (doc.shapes.items) |s| ids.putAssumeCapacity(s.id, false);
    var out: std.ArrayList(Id) = .empty;
    for (doc.shapes.items) |s| {
        const pid = s.parent orelse continue;
        if (pid == s.id) continue;
        const holds = ids.getPtr(pid) orelse continue;
        if (holds.*) continue;
        holds.* = true;
        try out.append(a, pid);
    }
    return out.items;
}

/// The layers whose names contain `query`, ignoring case, top first.
fn matchingRows(a: std.mem.Allocator, doc: *const Document, query: []const u8) std.mem.Allocator.Error![]Row {
    var rows: std.ArrayList(Row) = .empty;
    var i = doc.shapes.items.len;
    while (i > 0) {
        i -= 1;
        const s = doc.shapes.items[i];
        if (std.ascii.findIgnoreCase(s.name, query) != null) try rows.append(a, .{ .id = s.id, .index = i, .depth = 0, .children = false });
    }
    return rows.items;
}


fn selectFromList(c: *ui.Context, doc: *Document, id: Id) void {
    if (c.input.adding()) {
        doc.toggleSelected(id) catch |e| report(e);
    } else if (c.input.shift) {
        doc.selectRange(id) catch |e| report(e);
    } else {
        doc.select(id) catch |e| report(e);
    }
}

fn dropLayer(doc: *Document, dragged: Id, target: usize, above: bool) void {
    if (doc.indexOf(dragged) == target) return;
    doc.moveLayer(dragged, target, above) catch |e| report(e);
    doc.select(dragged) catch |e| report(e);
}

/// Forward, backward, front, back, duplicate and delete for the selection.
pub fn arrangeBar(c: *ui.Context, doc: *Document) void {
    ui.row(c, .{ .width = .fill, .padding = .xy(theme.inset, 4), .gap = 2, .align_items = .center });
    defer ui.end(c);
    const any = doc.selection.items.len > 0;
    if (iconButtonRotated(c, "arrow.up", "Bring to front", any, 0)) arrangeSelection(doc, .front);
    if (iconButton(c, "chevron.up", "Bring forward", any)) arrangeSelection(doc, .forward);
    if (iconButton(c, "chevron.down", "Send backward", any)) arrangeSelection(doc, .backward);
    if (iconButtonRotated(c, "arrow.up", "Send to back", any, std.math.pi)) arrangeSelection(doc, .back);
    ui.spacer(c);
    if (iconButton(c, "square.on.square", "Duplicate", any)) doc.duplicateSelection() catch |e| report(e);
    if (iconButton(c, "trash", "Delete", any)) doc.deleteSelection() catch |e| report(e);
}

fn arrangeSelection(doc: *Document, how: document.Arrange) void {
    doc.arrangeSelection(how) catch |e| report(e);
}

// ---- small widgets -------------------------------------------------------

fn header(c: *ui.Context, title: []const u8, detail: []const u8) void {
    ui.row(c, .{ .width = .fill, .height = .{ .px = 36 }, .padding = .xy(theme.inset + 6, 0), .align_items = .center });
    defer ui.end(c);
    ui.text(c, title, .{ .size = theme.font_size, .weight = .semibold, .color = theme.text });
    ui.spacer(c);
    ui.text(c, detail, .{ .size = theme.title_size, .color = theme.muted });
}

fn section(c: *ui.Context, title: []const u8) void {
    ui.row(c, .{ .width = .fill, .padding = .{ .top = 12, .bottom = 4 } });
    defer ui.end(c);
    ui.text(c, title, .{ .size = theme.font_size, .weight = .semibold, .color = theme.text });
}

fn alignRow(c: *ui.Context, doc: *Document, current: document.TextAlign) void {
    ui.row(c, .{ .width = .fill, .padding = .all(2), .gap = 2, .radius = theme.radius, .background = theme.input_bg });
    defer ui.end(c);
    inline for (.{ .left, .center, .right }, .{ "Left", "Center", "Right" }) |a, name| {
        const on = current == a;
        const seg = c.open(.{ .grow = 1, .width = .{ .px = 0 }, .height = .{ .px = theme.row_height - 4 }, .radius = theme.radius - 2, .align_items = .center, .justify = .center, .background = if (on) theme.text else null }, null);
        const hit = c.interact(seg, .{});
        if (hit.hovered and !on) c.node(seg).style.background = theme.hover_bg.alpha(0.5);
        ui.text(c, name, .{ .size = theme.font_size, .color = if (on) .white else theme.muted, .weight = if (on) .medium else .regular });
        ui.end(c);
        if (hit.clicked and !on) setAlign(doc, a);
    }
}

/// The design's modes, and its tokens' own values as Default: the one it
/// is drawn in marked, the others to pick. Each segment is as wide as its
/// name, and the segments wrap onto more lines and stretch to fill each
/// one, so any number of names of any length stay whole and apart; only a
/// name wider than the panel is cut, in the middle, and shows whole on
/// hover.
fn modeRow(p: *Panels, c: *ui.Context, modes: []const []const u8, current: []const u8) void {
    const labels = c.alloc().alloc([]const u8, modes.len + 1) catch return;
    labels[0] = "Default";
    @memcpy(labels[1..], modes);
    var on: usize = 0;
    for (modes, 1..) |m, i| if (std.mem.eql(u8, m, current)) {
        on = i;
    };
    if (segmentRow(c, labels, labels[1..], on)) |i| p.mode_request = if (i == 0) "" else modes[i - 1];
}

/// One segment per label, `current` marked, the others to pick; returns
/// the one clicked. Each segment is as wide as its label, and the segments
/// wrap onto more lines and stretch to fill each one, so any number of
/// labels of any length stay whole and apart; only a label wider than the
/// panel is cut, in the middle, and shows whole on hover. `tips` are the
/// last labels, which get that hover.
fn segmentRow(c: *ui.Context, labels: []const []const u8, tips: []const []const u8, current: ?usize) ?usize {
    ui.row(c, .{ .width = .fill, .padding = .all(2), .gap = 2, .wrap_rows = 2, .radius = theme.radius, .background = theme.input_bg });
    defer ui.end(c);
    var picked: ?usize = null;
    for (labels, 0..) |label, i| {
        const on = current == i;
        const seg = c.open(.{ .grow = 1, .height = .{ .px = theme.row_height - 4 }, .padding = .xy(10, 0), .radius = theme.radius - 2, .align_items = .center, .justify = .center, .background = if (on) theme.text else null }, null);
        const hit = c.interact(seg, .{});
        if (hit.hovered and !on) c.node(seg).style.background = theme.hover_bg.alpha(0.5);
        ui.text(c, label, .{ .size = theme.font_size, .color = if (on) .white else theme.muted, .weight = if (on) .medium else .regular, .truncate = .middle });
        ui.end(c);
        if (i + tips.len >= labels.len) ui.tooltip(c, seg, label, .{});
        if (hit.clicked and !on) picked = i;
    }
    return picked;
}

fn setAlign(doc: *Document, a: document.TextAlign) void {
    const owns = !doc.editing;
    if (owns) doc.beginEdit() catch |e| return report(e);
    defer if (owns) doc.endEdit();
    for (doc.selection.items) |id| {
        const s = doc.find(id) orelse continue;
        if (s.kind == .text) (doc.edit(id) catch |e| return report(e)).text_align = a;
    }
}

/// The tokens behind `s`'s value for `key`, for this frame.
fn tokenChain(c: *ui.Context, doc: *const Document, src: *source.Source, s: Shape, key: source.Key) []const source.TokenRef {
    return source.tokenChain(src, doc, c.alloc(), s, key) catch &.{};
}

/// Names the token behind `s`'s value for `key`, if any, under its field.
fn tokenRow(c: *ui.Context, doc: *const Document, src: *source.Source, s: Shape, key: source.Key) void {
    tokenChips(c, tokenChain(c, doc, src, s, key));
}

/// The token a value refers to, then each alias in the order it resolves,
/// such as colors.accent → colors.coral. Nothing for a plain value.
fn tokenChips(c: *ui.Context, tokens: []const source.TokenRef) void {
    if (tokens.len == 0) return;
    ui.row(c, .{ .width = .fill, .gap = 5, .align_items = .center, .padding = .{ .bottom = 2 } });
    defer ui.end(c);
    for (tokens, 0..) |t, i| {
        if (i > 0) ui.icon(c, "arrow.right", .{ .size = 10, .color = theme.muted });
        ui.row(c, .{ .padding = .xy(7, 3), .radius = 5, .background = theme.accent.alpha(0.1) });
        ui.text(c, c.print("{s}.{s}", .{ t.group, t.name }), .{ .size = theme.font_size - 1, .mono = true, .color = theme.accent });
        ui.end(c);
    }
}

fn iconButton(c: *ui.Context, name: []const u8, tip: []const u8, enabled: bool) bool {
    return iconButtonRotated(c, name, tip, enabled, 0);
}

fn iconButtonRotated(c: *ui.Context, name: []const u8, tip: []const u8, enabled: bool, rotation: f32) bool {
    const b = c.open(.{ .width = .{ .px = 26 }, .height = .{ .px = 26 }, .radius = theme.radius, .align_items = .center, .justify = .center }, null);
    const hit = c.interact(b, .{});
    if (enabled and hit.hovered) c.node(b).style.background = theme.hover_bg;
    ui.icon(c, name, .{ .size = 14, .color = if (!enabled) theme.muted.alpha(0.4) else if (hit.hovered) theme.text else theme.muted, .rotation = rotation });
    ui.end(c);
    ui.tooltip(c, b, tip, .{});
    return enabled and hit.clicked;
}

/// "Focus in layer view", the width of the inspector.
fn focusButton(c: *ui.Context) bool {
    const b = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = theme.row_height }, .padding = .xy(10, 0), .gap = 8, .align_items = .center, .radius = theme.radius, .background = theme.input_bg }, null);
    const hit = c.interact(b, .{});
    if (hit.hovered) c.node(b).style.background = theme.hover_bg;
    ui.icon(c, "list.bullet", .{ .size = 13, .color = if (hit.hovered) theme.text else theme.muted });
    ui.text(c, "Focus in layer view", .{ .size = theme.font_size, .color = theme.text });
    ui.end(c);
    return hit.clicked;
}

/// A small toggle on a layer row: bright when on, faint on the row's hover.
fn toggleIcon(c: *ui.Context, name: []const u8, on: bool, row_hovered: bool, tip: []const u8) bool {
    const b = c.open(.{ .width = .{ .px = 20 }, .height = .{ .px = 20 }, .radius = 4, .align_items = .center, .justify = .center }, null);
    const hit = c.interact(b, .{});
    if (hit.hovered) c.node(b).style.background = theme.text.alpha(0.08);
    const color = if (hit.hovered) theme.text else if (on) theme.muted else theme.muted.alpha(if (row_hovered) 0.6 else 0);
    ui.icon(c, name, .{ .size = 12, .color = color });
    ui.end(c);
    ui.tooltip(c, b, tip, .{});
    return hit.clicked;
}

pub fn kindIcon(kind: document.Kind) []const u8 {
    return switch (kind) {
        .rect => "square",
        .ellipse => "circle",
        .text => "textformat",
        .vector => "pencil",
    };
}

fn kindLabel(kind: document.Kind) []const u8 {
    return switch (kind) {
        .rect => "Rectangle",
        .ellipse => "Ellipse",
        .text => "Text",
        .vector => "Vector",
    };
}

// ---- values --------------------------------------------------------------

/// The properties a new comment can be about: those the inspector shows
/// for a layer of `kind`, or those of the artboard for null.
fn commentKeys(kind: ?document.Kind) []const source.Key {
    return switch (kind orelse return &.{ .width, .height, .background }) {
        .rect => &.{ .fill, .width, .height, .left, .top, .opacity, .corner_radius },
        .text => &.{ .contents, .fill, .font_size, .width, .height, .left, .top, .opacity },
        .ellipse, .vector => &.{ .fill, .width, .height, .left, .top, .opacity },
    };
}

/// A comment's time as "Dec 21, 09:14", in UTC.
fn shortTime(c: *ui.Context, at: []const u8) []const u8 {
    if (!document.validTime(at)) return at;
    const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    const month = std.fmt.parseInt(usize, at[5..7], 10) catch return at;
    const day = std.fmt.parseInt(u8, at[8..10], 10) catch return at;
    if (month < 1 or month > 12) return at;
    return c.print("{s} {d}, {s}", .{ months[month - 1], day, at[11..16] });
}

fn numberSlot(s: *Shape, field: Field) *f32 {
    return switch (field) {
        .x => &s.x,
        .y => &s.y,
        .w => &s.w,
        .h => &s.h,
        .radius => &s.corner_radius,
        .opacity => &s.opacity,
        .font_size => &s.font_size,
        else => unreachable,
    };
}

fn clampField(field: Field, v: f32) f32 {
    return switch (field) {
        .w, .h => @max(1, v),
        .radius => @max(0, v),
        .opacity => std.math.clamp(v, 0, 1),
        .font_size => std.math.clamp(v, 1, 999),
        else => v,
    };
}

fn differs(s: *Shape, field: Field, v: Value) bool {
    return switch (v) {
        .str => |str| !std.mem.eql(u8, str, if (field == .name) s.name else s.text),
        .num => |n| switch (field) {
            .radius => s.kind == .rect and s.corner_radius != clampField(field, n),
            .font_size => s.kind == .text and s.font_size != clampField(field, n),
            else => numberSlot(s, field).* != clampField(field, n),
        },
        .color => |col| if (col) |a| (if (s.fill) |b| !std.meta.eql(a, b) else true) else s.fill != null,
    } and (field != .text or s.kind == .text);
}

fn syncBuffer(buf: *ui.TextBuffer, value: []const u8) void {
    if (!std.mem.eql(u8, buf.text(), value)) buf.set(value);
}

/// Up to two decimals, without trailing zeros: 120, 12.5, -3.25.
fn formatNumber(c: *ui.Context, v: f32) []const u8 {
    const r = @round(v * 100) / 100;
    if (r == @trunc(r)) return c.print("{d:.0}", .{r});
    if (r * 10 == @trunc(r * 10)) return c.print("{d:.1}", .{r});
    return c.print("{d:.2}", .{r});
}

fn parseNumber(s: []const u8) ?f32 {
    const t = std.mem.trim(u8, s, " ");
    const v = std.fmt.parseFloat(f32, t) catch return null;
    return if (std.math.isFinite(v)) v else null;
}

fn numberChar(cp: u21) ?u21 {
    return switch (cp) {
        '0'...'9', '.', '-' => cp,
        ',' => '.',
        else => null,
    };
}

fn hexChar(cp: u21) ?u21 {
    return switch (cp) {
        '0'...'9', 'A'...'F' => cp,
        'a'...'f' => cp - 32,
        else => null,
    };
}

/// RRGGBB, plus AA when not opaque.
fn formatHex(c: *ui.Context, col: document.Color) []const u8 {
    if (col.a == 255) return c.print("{X:0>2}{X:0>2}{X:0>2}", .{ col.r, col.g, col.b });
    return c.print("{X:0>2}{X:0>2}{X:0>2}{X:0>2}", .{ col.r, col.g, col.b, col.a });
}

/// RGB, RRGGBB or RRGGBBAA, with or without '#'.
fn parseHex(s: []const u8) ?document.Color {
    const t = std.mem.trimStart(u8, std.mem.trim(u8, s, " "), "#");
    const v = std.fmt.parseInt(u32, t, 16) catch return null;
    return switch (t.len) {
        3 => .{ .r = @intCast((v >> 8 & 0xF) * 17), .g = @intCast((v >> 4 & 0xF) * 17), .b = @intCast((v & 0xF) * 17) },
        6 => document.Color.hex(@intCast(v)),
        8 => .{ .r = @intCast(v >> 24), .g = @intCast(v >> 16 & 0xFF), .b = @intCast(v >> 8 & 0xFF), .a = @intCast(v & 0xFF) },
        else => null,
    };
}

fn toUi(col: document.Color) ui.Color {
    return .{ .r = @as(f32, @floatFromInt(col.r)) / 255, .g = @as(f32, @floatFromInt(col.g)) / 255, .b = @as(f32, @floatFromInt(col.b)) / 255, .a = @as(f32, @floatFromInt(col.a)) / 255 };
}

fn report(e: anyerror) void {
    std.log.err("panels: {s}", .{@errorName(e)});
}

// ---- tests ---------------------------------------------------------------

const testing = std.testing;

/// The two sidebars around an empty canvas, as the app lays them out.
const Host = struct {
    doc: Document,
    source: *source.Source,
    panels: Panels = .{},

    fn view(h: *Host, c: *ui.Context) void {
        ui.row(c, .{ .width = .fill, .height = .fill, .background = theme.canvas_bg });
        defer ui.end(c);
        ui.column(c, .{ .width = .{ .px = theme.layers_width }, .height = .fill, .background = theme.panel_bg });
        h.panels.layers(c, &h.doc);
        ui.end(c);
        ui.column(c, .{ .grow = 1, .height = .fill });
        ui.end(c);
        ui.column(c, .{ .width = .{ .px = theme.inspector_width }, .height = .fill, .background = theme.panel_bg });
        h.panels.inspector(c, &h.doc, h.source);
        ui.end(c);
    }

    fn init(t: *ui.Tester, h: *Host) !void {
        const doc = try Document.example(testing.allocator);
        h.* = .{ .doc = doc, .source = try source.Source.create(testing.allocator) };
        try t.init(testing.allocator, .init(h, view), .{ .width = 900, .height = 640 });
        t.settle(0.2);
    }

    /// Opens a design written after its `kannwas 2` line.
    fn open(t: *ui.Tester, h: *Host, text: []const u8) !void {
        const doc, const src = try source.read(testing.allocator, text, 2, null);
        h.* = .{ .doc = doc, .source = src };
        try t.init(testing.allocator, .init(h, view), .{ .width = 900, .height = 640 });
        t.settle(0.2);
    }

    fn deinit(t: *ui.Tester, h: *Host) void {
        t.deinit();
        h.panels.deinit(testing.allocator);
        h.doc.deinit();
        h.source.destroy();
    }

    fn id(h: *Host, name: []const u8) Id {
        for (h.doc.shapes.items) |s| if (std.mem.eql(u8, s.name, name)) return s.id;
        unreachable;
    }

    fn index(h: *Host, name: []const u8) usize {
        return h.doc.indexOf(h.id(name)).?;
    }
};

test "a layer clicked in the list is edited in the inspector, one undo step per field" {
    var h: Host = undefined;
    var t: ui.Tester = undefined;
    try Host.init(&t, &h);
    defer Host.deinit(&t, &h);

    try t.clickText("Sun");
    try testing.expectEqual(h.id("Sun"), h.doc.primarySelected().?.id);
    t.settle(0.2);
    try testing.expect(t.hasText("Ellipse"));

    // Replace X (760) by typing; each keystroke applies live.
    const x = t.findText("760").?;
    t.doubleClick(x.x + x.w / 2, x.y + x.h / 2);
    t.typeText("512");
    t.frame();
    try testing.expectEqual(@as(f32, 512), h.doc.find(h.id("Sun")).?.x);
    t.click(450, 300); // the canvas takes the keyboard away
    t.settle(0.2);
    try testing.expectEqual(@as(usize, 1), h.doc.undo_stack.items.len);

    _ = try h.doc.undo();
    t.settle(0.2);
    try testing.expectEqual(@as(f32, 760), h.doc.find(h.id("Sun")).?.x);
    try testing.expect(t.hasText("760")); // the field follows the document
}

test "dragging a layer in the list moves it in paint order" {
    var h: Host = undefined;
    var t: ui.Tester = undefined;
    try Host.init(&t, &h);
    defer Host.deinit(&t, &h);

    // Moon is listed near the top; drop it on the upper half of Card,
    // the bottom layer, so it lands just above Card.
    try testing.expectEqual(@as(usize, 0), h.index("Card"));
    const moon = t.findText("Moon").?;
    const card = t.findText("Card").?;
    t.drag(moon.x + 2, moon.y + moon.h / 2, card.x + 2, card.y + 1);
    t.settle(0.2);
    try testing.expectEqual(@as(usize, 1), h.index("Moon"));
    try testing.expectEqual(@as(usize, 0), h.index("Card"));
    try testing.expectEqual(h.id("Moon"), h.doc.primarySelected().?.id);
}

test "a layer is renamed in place; Escape cancels" {
    var h: Host = undefined;
    var t: ui.Tester = undefined;
    try Host.init(&t, &h);
    defer Host.deinit(&t, &h);

    h.panels.rename(&h.doc, h.id("Hill"));
    t.frame();
    t.typeText("Meadow");
    t.key(.enter);
    t.settle(0.2);
    try testing.expectEqualStrings("Meadow", h.doc.find(h.id("Meadow")).?.name);
    try testing.expect(t.hasText("Meadow"));

    h.panels.rename(&h.doc, h.id("Moon"));
    t.frame();
    t.typeText("Nope");
    t.key(.escape);
    t.settle(0.2);
    try testing.expect(t.hasText("Moon"));
}

test "arranging a selection keeps its members in order" {
    var d = try Document.example(testing.allocator);
    defer d.deinit();
    const a = d.shapes.items[1].id;
    const b = d.shapes.items[3].id;
    try d.select(a);
    try d.addToSelection(b);
    arrangeSelection(&d, .front);
    const n = d.shapes.items.len;
    try testing.expectEqual(n - 2, d.indexOf(a).?);
    try testing.expectEqual(n - 1, d.indexOf(b).?);
    try testing.expectEqual(@as(usize, 1), d.undo_stack.items.len);
    // Forward again at the top changes nothing and records nothing.
    arrangeSelection(&d, .forward);
    try testing.expectEqual(n - 1, d.indexOf(b).?);
    arrangeSelection(&d, .back);
    try testing.expectEqual(@as(usize, 0), d.indexOf(a).?);
    try testing.expectEqual(@as(usize, 1), d.indexOf(b).?);
}

test "hex colors parse in short, long and alpha forms" {
    try testing.expectEqual(document.Color{ .r = 0xFF, .g = 0x66, .b = 0x00 }, parseHex("#F60").?);
    try testing.expectEqual(document.Color.hex(0x3B82F6), parseHex("3b82f6").?);
    try testing.expectEqual(document.Color{ .r = 1, .g = 2, .b = 3, .a = 0x80 }, parseHex("01020380").?);
    try testing.expectEqual(@as(?document.Color, null), parseHex("12345"));
}

const threaded =
    \\b = frame {
    \\  width: 220,
    \\  height: 64,
    \\  fill: #1F1B16
    \\
    \\  thread {
    \\    comment {by: "mia", at: "2026-12-21T09:14:00Z", text: "Too tall?"}
    \\  }
    \\
    \\  thread fill {
    \\    resolved-by: "mia", resolved-at: "2026-12-22T08:30:00Z"
    \\    comment {by: "mia", at: "2026-12-21T10:02:00Z", text: "Darker?"}
    \\  }
    \\}
    \\
;

/// The last text `s` in the last frame, such as the target picker's "fill"
/// below a thread about fill.
fn lastText(t: *ui.Tester, s: []const u8) ?ui.Rect {
    var found: ?ui.Rect = null;
    for (t.ctx.nodes.items) |n| switch (n.content) {
        .text => |tx| if (std.mem.eql(u8, tx.str, s)) {
            found = n.rect;
        },
        else => {},
    };
    return found;
}

/// The icon `name` in the inspector, right of x.
fn inspectorIcon(t: *ui.Tester, name: []const u8) ?ui.Rect {
    for (t.ctx.nodes.items) |n| switch (n.content) {
        .icon => |i| if (std.mem.eql(u8, i.name, name) and n.rect.x > 900 - theme.inspector_width) return n.rect,
        else => {},
    };
    return null;
}

/// Scrolls the inspector to its end, where the comments are.
fn toComments(t: *ui.Tester) void {
    t.scroll(900 - theme.inspector_width / 2, 320, -4000);
    t.settle(0.2);
}

test "comments are added, answered, resolved, reopened and deleted in the inspector" {
    var h: Host = undefined;
    var t: ui.Tester = undefined;
    try Host.open(&t, &h, threaded);
    defer Host.deinit(&t, &h);
    const b = h.id("b");
    try h.doc.select(b);
    h.panels.author = "thekorn";
    h.panels.now = 1_797_844_445; // 2026-12-21T09:14:05Z
    t.settle(0.2);
    toComments(&t);
    try testing.expect(t.hasText("1 open"));
    // The resolved thread is folded to its first comment.
    try testing.expect(t.containsText("mia: Darker?"));
    try testing.expect(!t.hasText("Darker?"));

    // A reply goes at the end of its thread, signed and timed, as one step.
    const steps = h.doc.undo_stack.items.len;
    try t.clickText("Reply");
    t.settle(0.1);
    t.typeText("Let's try 48.");
    t.key(.enter);
    t.settle(0.2);
    var threads = h.doc.threadsOf(b);
    try testing.expectEqual(@as(usize, 2), threads[0].comments.len);
    const reply = threads[0].comments[1];
    try testing.expectEqualStrings("thekorn", reply.by);
    try testing.expectEqualStrings("2026-12-21T09:14:05Z", reply.at);
    try testing.expectEqualStrings("Let's try 48.", reply.text);
    try testing.expectEqual(steps + 1, h.doc.undo_stack.items.len);
    toComments(&t);
    try testing.expect(t.hasText("Let's try 48."));

    // Resolving takes the whole thread.
    clickAt(&t, inspectorIcon(&t, "checkmark").?);
    t.settle(0.2);
    threads = h.doc.threadsOf(b);
    try testing.expectEqualStrings("thekorn", threads[0].resolved_by);
    try testing.expectEqualStrings("2026-12-21T09:14:05Z", threads[0].resolved_at);
    try testing.expect(t.hasText("0 open"));

    // A new comment about the fill starts a thread of its own.
    toComments(&t);
    clickAt(&t, lastText(&t, "fill").?);
    t.settle(0.1);
    try testing.expect(t.hasText("Comment on fill"));
    try t.clickText("Comment on fill");
    t.typeText("Coral instead?");
    t.key(.enter);
    t.settle(0.2);
    threads = h.doc.threadsOf(b);
    try testing.expectEqual(@as(usize, 3), threads.len);
    try testing.expectEqualStrings("fill", threads[2].property);
    try testing.expectEqualStrings("Coral instead?", threads[2].comments[0].text);
    try testing.expect(!threads[2].resolved());

    // A folded thread opens to show its comments, and reopens.
    toComments(&t);
    clickAt(&t, inspectorIcon(&t, "chevron.right").?);
    t.settle(0.2);
    try testing.expect(t.hasText("Too tall?"));
    clickAt(&t, inspectorIcon(&t, "arrow.clockwise").?);
    t.settle(0.2);
    try testing.expect(!h.doc.threadsOf(b)[0].resolved());

    // Deleting the first thread leaves the others; undo brings it back.
    toComments(&t);
    clickAt(&t, inspectorIcon(&t, "trash").?);
    t.settle(0.2);
    threads = h.doc.threadsOf(b);
    try testing.expectEqual(@as(usize, 2), threads.len);
    try testing.expectEqualStrings("Darker?", threads[0].comments[0].text);
    _ = try h.doc.undo();
    try testing.expectEqualStrings("Too tall?", h.doc.threadsOf(b)[0].comments[0].text);

    // The layer list counts open threads.
    t.settle(0.2);
    try testing.expect(t.hasText("2"));
}

test "with nothing selected, the inspector holds the threads on the artboard; Shift+Enter starts a line" {
    var h: Host = undefined;
    var t: ui.Tester = undefined;
    try Host.open(&t, &h, threaded);
    defer Host.deinit(&t, &h);
    h.panels.author = "thekorn";
    h.panels.now = 1_797_844_445;
    t.settle(0.2);
    toComments(&t);
    try testing.expect(t.hasText("Artboard"));
    try testing.expect(t.hasText("Comment on the artboard"));
    try t.clickText("Comment on the artboard");
    t.typeText("Wider for");
    t.setMods(.{ .shift = true });
    t.key(.enter);
    t.setMods(.{});
    t.typeText("tablets?");
    // Shift+Enter started a line and sent nothing.
    try testing.expectEqual(@as(usize, 0), h.doc.threadsOf(Document.artboard).len);
    t.key(.enter);
    t.settle(0.2);
    const threads = h.doc.threadsOf(Document.artboard);
    try testing.expectEqual(@as(usize, 1), threads.len);
    try testing.expectEqualStrings("", threads[0].property);
    try testing.expectEqualStrings("Wider for\ntablets?", threads[0].comments[0].text);

    // A comment about the background of the artboard.
    toComments(&t);
    try t.clickText("background");
    t.settle(0.1);
    try t.clickText("Comment on background");
    t.typeText("Warmer?");
    t.key(.enter);
    t.settle(0.2);
    try testing.expectEqualStrings("background", h.doc.threadsOf(Document.artboard)[1].property);
}

fn fillOf(h: *Host, name: []const u8) ?document.Color {
    return h.doc.find(h.id(name)).?.fill;
}

/// Types `text` over all of the focused field's text, which is `now`.
fn retypeFocused(t: *ui.Tester, now: []const u8, text: []const u8) void {
    t.textOps(&.{.{ .select = .{ .anchor = 0, .caret = now.len } }});
    t.typeText(text);
    t.frame();
}

/// Selects all of a field's text and types `text` over it.
fn retype(t: *ui.Tester, shown: []const u8, text: []const u8) !void {
    const r = t.findText(shown) orelse return error.TestNoSuchField;
    t.doubleClick(r.x + r.w / 2, r.y + r.h / 2);
    t.typeText(text);
    t.frame();
}

test "the inspector names the tokens behind a value in the order they resolve, until an edit replaces them" {
    var h: Host = undefined;
    var t: ui.Tester = undefined;
    try Host.open(&t, &h,
        \\colors = tokens {coral: #FF6B4A, accent: coral}
        \\brand = tokens {primary: colors.accent}
        \\sizes = tokens {radius: 12}
        \\copy = tokens {title: "Hi", confirm: "Go"}
        \\button = frame {
        \\  left: 0, top: 600, width: 100, height: 40, fill: brand.primary, corner-radius: sizes.radius
        \\  label = text {width: 100, height: 20, contents: copy.title}
        \\}
        \\sun = ellipse {left: 500, top: 100, width: 320, height: 320, fill: colors.accent}
        \\ok = frame : button {
        \\  label {contents: copy.confirm}
        \\}
        \\
    );
    defer Host.deinit(&t, &h);

    try h.doc.select(h.id("sun"));
    t.settle(0.2);
    const accent = t.findText("colors.accent") orelse return error.TestNoToken;
    const coral = t.findText("colors.coral") orelse return error.TestNoAlias;
    try testing.expect(accent.x < coral.x and accent.y == coral.y);
    try testing.expect(!t.hasText("brand.primary")); // the 320s are plain

    // Another color replaces the reference, also in a save; undoing
    // brings it back, as the next save would.
    try retype(&t, "FF6B4A", "3B82F6");
    t.key(.enter);
    t.settle(0.2);
    try testing.expect(!t.hasText("colors.accent") and !t.hasText("colors.coral"));
    var saved: std.Io.Writer.Allocating = .init(testing.allocator);
    defer saved.deinit();
    try source.write(h.source, &h.doc, &saved.writer);
    t.settle(0.2);
    try testing.expect(!t.hasText("colors.accent"));
    _ = try h.doc.undo();
    t.settle(0.2);
    try testing.expect(t.hasText("colors.accent") and t.hasText("colors.coral"));

    // A token an agent picks shows before it is saved.
    try h.doc.pickToken(h.id("sun"), "fill", "brand.primary");
    t.settle(0.2);
    try testing.expect(t.findText("brand.primary").?.x < t.findText("colors.accent").?.x);

    // An instance takes its component's tokens, across groups.
    try h.doc.select(h.id("ok"));
    t.settle(0.2);
    const order = [_][]const u8{ "brand.primary", "colors.accent", "colors.coral" };
    for (order[1..], order[0..2]) |later, earlier| try testing.expect(t.findText(earlier).?.x < t.findText(later).?.x);
    try testing.expect(t.hasText("sizes.radius"));

    // Its part shows its own override, not the component's token.
    var label: Id = 0;
    for (h.doc.shapes.items) |s| if (std.mem.eql(u8, s.name, "label")) {
        label = s.id;
    };
    try h.doc.select(label);
    t.settle(0.2);
    try testing.expectEqualStrings("Go", h.doc.find(label).?.text);
    try testing.expect(t.hasText("copy.confirm") and !t.hasText("copy.title"));
}

test "a typed hex color fills every selected shape; it keeps only hex digits" {
    var h: Host = undefined;
    var t: ui.Tester = undefined;
    try Host.init(&t, &h);
    defer Host.deinit(&t, &h);
    try h.doc.select(h.id("Sun"));
    try h.doc.addToSelection(h.id("Moon"));
    t.settle(0.2);
    try testing.expect(t.hasText("2 layers"));
    try testing.expect(t.hasText("F2C14E")); // Moon, the primary

    try retype(&t, "F2C14E", "#3b82fg6"); // '#' and 'g' are dropped, letters capitalized
    try testing.expect(t.hasText("3B82F6"));
    try testing.expectEqual(document.Color.hex(0x3B82F6), fillOf(&h, "Sun").?);
    try testing.expectEqual(document.Color.hex(0x3B82F6), fillOf(&h, "Moon").?);
    try retype(&t, "3B82F6", "11223380");
    try testing.expectEqual(document.Color{ .r = 0x11, .g = 0x22, .b = 0x33, .a = 0x80 }, fillOf(&h, "Moon").?);
    try retype(&t, "11223380", "12345"); // not a color: the fill stays
    try testing.expectEqual(document.Color{ .r = 0x11, .g = 0x22, .b = 0x33, .a = 0x80 }, fillOf(&h, "Moon").?);
    t.key(.enter);
    t.settle(0.2);
    try testing.expect(t.hasText("11223380")); // the field shows the fill again

    // One typing session, one undo step for both shapes.
    try testing.expectEqual(@as(usize, 1), h.doc.undo_stack.items.len);
    _ = try h.doc.undo();
    try testing.expectEqual(document.Color.hex(0xFF6B4A), fillOf(&h, "Sun").?);
    try testing.expectEqual(document.Color.hex(0xF2C14E), fillOf(&h, "Moon").?);
}

fn findIcon(t: *ui.Tester, name: []const u8) ?ui.Rect {
    for (t.ctx.nodes.items) |n| switch (n.content) {
        .icon => |i| if (std.mem.eql(u8, i.name, name)) return n.rect,
        else => {},
    };
    return null;
}

fn clickAt(t: *ui.Tester, r: ui.Rect) void {
    t.click(r.x + r.w / 2, r.y + r.h / 2);
}

test "a swatch keeps the fill's alpha, and a fill can be removed and added back" {
    var h: Host = undefined;
    var t: ui.Tester = undefined;
    try Host.init(&t, &h);
    defer Host.deinit(&t, &h);
    const sun = h.id("Sun");
    (try h.doc.edit(sun)).fill.?.a = 0x80;
    try h.doc.select(sun);
    t.settle(0.2);

    const green = toUi(document.Color.hex(0x3FB27F));
    var swatch: ?ui.Rect = null;
    for (t.ctx.nodes.items) |n| if (n.rect.w == 20 and n.style.background != null and std.meta.eql(n.style.background.?, green)) {
        swatch = n.rect;
    };
    clickAt(&t, swatch orelse return error.TestNoSwatch);
    try testing.expectEqual(document.Color{ .r = 0x3F, .g = 0xB2, .b = 0x7F, .a = 0x80 }, fillOf(&h, "Sun").?);

    clickAt(&t, findIcon(&t, "minus") orelse return error.TestNoButton);
    t.settle(0.2);
    try testing.expectEqual(@as(?document.Color, null), fillOf(&h, "Sun"));
    try testing.expect(t.hasText("No fill"));
    // The inspector's +, not the one that adds a page.
    var add: ?ui.Rect = null;
    for (t.ctx.nodes.items) |n| if (n.content == .icon and std.mem.eql(u8, n.content.icon.name, "plus") and n.rect.x > theme.layers_width) {
        add = n.rect;
    };
    clickAt(&t, add orelse return error.TestNoButton);
    t.settle(0.2);
    try testing.expectEqual(document.Color.hex(0xD9D4CC), fillOf(&h, "Sun").?);
    _ = try h.doc.undo();
    try testing.expectEqual(@as(?document.Color, null), fillOf(&h, "Sun"));
}

test "alignment buttons align the selected text layers and skip other shapes" {
    var h: Host = undefined;
    var t: ui.Tester = undefined;
    try Host.init(&t, &h);
    defer Host.deinit(&t, &h);
    try h.doc.select(h.id("Sun"));
    try h.doc.addToSelection(h.id("Body"));
    try h.doc.addToSelection(h.id("Title")); // the primary is text: the buttons show
    t.settle(0.2);

    try t.clickText("Right");
    try testing.expectEqual(document.TextAlign.right, h.doc.find(h.id("Title")).?.text_align);
    try testing.expectEqual(document.TextAlign.right, h.doc.find(h.id("Body")).?.text_align);
    try testing.expectEqual(@as(usize, 1), h.doc.undo_stack.items.len);
    t.settle(0.2);
    try t.clickText("Right"); // already right: nothing to record
    try testing.expectEqual(@as(usize, 1), h.doc.undo_stack.items.len);
    _ = try h.doc.undo();
    try testing.expectEqual(document.TextAlign.left, h.doc.find(h.id("Body")).?.text_align);

    try h.doc.select(h.id("Sun"));
    t.settle(0.2);
    try testing.expect(!t.hasText("Center")); // no text, no alignment
}

test "number fields step with arrows, take commas, refuse junk and clamp sizes" {
    var h: Host = undefined;
    var t: ui.Tester = undefined;
    try Host.init(&t, &h);
    defer Host.deinit(&t, &h);
    const hill = h.id("Hill");
    try h.doc.select(hill);
    t.settle(0.2);

    const width = t.findText("440").?;
    t.click(width.x + width.w / 2, width.y + width.h / 2);
    t.key(.up);
    try testing.expectEqual(@as(f32, 441), h.doc.find(hill).?.w);
    t.setMods(.{ .shift = true });
    t.key(.up);
    t.setMods(.{});
    try testing.expectEqual(@as(f32, 451), h.doc.find(hill).?.w);
    t.key(.down);
    try testing.expectEqual(@as(f32, 450), h.doc.find(hill).?.w);

    retypeFocused(&t, "450", "12,5x"); // a decimal comma reads as a point
    try testing.expectEqual(@as(f32, 12.5), h.doc.find(hill).?.w);
    retypeFocused(&t, "12.5", "-");
    try testing.expectEqual(@as(f32, 12.5), h.doc.find(hill).?.w);
    retypeFocused(&t, "-", "-30"); // a size never goes below one point
    try testing.expectEqual(@as(f32, 1), h.doc.find(hill).?.w);
    t.key(.enter);
    t.settle(0.2);
    try testing.expect(t.hasText("1"));
    try testing.expectEqual(@as(usize, 1), h.doc.undo_stack.items.len);
    _ = try h.doc.undo();
    try testing.expectEqual(@as(f32, 440), h.doc.find(hill).?.w);

    // Fields show up to two decimals, without trailing zeros.
    h.doc.find(hill).?.w = 7.499;
    h.doc.find(hill).?.h = 3.14159;
    t.settle(0.2);
    try testing.expect(t.hasText("7.5") and !t.hasText("7.50"));
    try testing.expect(t.hasText("3.14"));
}

test "dragging a field's label scrubs its value, ten times faster with Shift" {
    var h: Host = undefined;
    var t: ui.Tester = undefined;
    try Host.init(&t, &h);
    defer Host.deinit(&t, &h);
    const hill = h.id("Hill");
    try h.doc.select(hill);
    t.settle(0.2);

    const label = t.findText("X").?;
    const y = label.y + label.h / 2;
    t.drag(label.x + 2, y, label.x + 42, y); // 2 points per step
    t.settle(0.2);
    try testing.expectEqual(@as(f32, 720), h.doc.find(hill).?.x);
    try testing.expect(t.hasText("720"));
    t.setMods(.{ .shift = true });
    t.drag(label.x + 2, y, label.x - 2, y);
    t.setMods(.{});
    t.settle(0.2);
    try testing.expectEqual(@as(f32, 700), h.doc.find(hill).?.x);
    try testing.expectEqual(@as(usize, 2), h.doc.undo_stack.items.len);
}

test "the text box edits a text layer's lines; Shift-Return adds a line" {
    var h: Host = undefined;
    var t: ui.Tester = undefined;
    try Host.init(&t, &h);
    defer Host.deinit(&t, &h);
    const title = h.id("Title");
    try h.doc.select(title);
    t.settle(0.2);

    const r = t.findText("Design anything.").?;
    t.click(r.x + r.w - 1, r.y + r.h / 2); // at the end
    t.typeText(" Now");
    t.setMods(.{ .shift = true });
    t.key(.enter);
    t.setMods(.{});
    t.typeText("go");
    t.key(.enter); // Return alone submits and adds nothing
    t.frame();
    try testing.expectEqualStrings("Design anything. Now\ngo", h.doc.find(title).?.text);
    t.click(450, 300); // the keyboard leaves: one step
    t.settle(0.2);
    try testing.expectEqual(@as(usize, 1), h.doc.undo_stack.items.len);
}

test "a layer row's eye and lock hide and lock it, each one undo step" {
    var h: Host = undefined;
    var t: ui.Tester = undefined;
    try Host.init(&t, &h);
    defer Host.deinit(&t, &h);
    const moon = h.id("Moon");
    try testing.expect(findIcon(&t, "eye.slash") == null); // only on hover

    try t.hoverText("Moon");
    clickAt(&t, findIcon(&t, "eye.slash") orelse return error.TestNoToggle);
    try testing.expect(!h.doc.find(moon).?.visible);
    clickAt(&t, findIcon(&t, "lock.open") orelse return error.TestNoToggle);
    try testing.expect(h.doc.find(moon).?.locked);
    t.moveTo(450, 300);
    t.settle(0.2);
    // Hidden and locked rows keep showing both, so they can be undone.
    try testing.expect(findIcon(&t, "lock.fill") != null and findIcon(&t, "eye.slash") != null);
    try testing.expectEqual(@as(usize, 2), h.doc.undo_stack.items.len);
    _ = try h.doc.undo();
    try testing.expect(!h.doc.find(moon).?.locked and !h.doc.find(moon).?.visible);
}

test "a search that matches nothing says so, and Escape clears it" {
    var h: Host = undefined;
    var t: ui.Tester = undefined;
    try Host.init(&t, &h);
    defer Host.deinit(&t, &h);
    try t.clickText("Search layers");
    t.typeText("zzz");
    t.settle(0.2);
    try testing.expect(t.hasText("No matching layers"));
    try testing.expect(!t.hasText("Moon"));
    t.key(.escape);
    t.settle(0.2);
    try testing.expect(t.hasText("Moon"));
    try testing.expect(!t.hasText("No matching layers"));
}

test "the layer tree nests children under their parent, top first, and skips collapsed contents" {
    var d = Document.init(testing.allocator);
    defer d.deinit();
    // Paint order, bottom first. 7's parent is gone; 8 and 9 are each
    // other's parent, as only a damaged file has.
    _ = try d.insert(.{ .id = 1, .kind = .rect, .name = "Frame", .x = 0, .y = 0, .w = 1, .h = 1 });
    _ = try d.insert(.{ .id = 2, .kind = .rect, .name = "Back", .x = 0, .y = 0, .w = 1, .h = 1, .parent = 1 });
    _ = try d.insert(.{ .id = 3, .kind = .rect, .name = "Top", .x = 0, .y = 0, .w = 1, .h = 1 });
    _ = try d.insert(.{ .id = 4, .kind = .rect, .name = "Group", .x = 0, .y = 0, .w = 1, .h = 1, .parent = 1 });
    _ = try d.insert(.{ .id = 5, .kind = .text, .name = "Label", .x = 0, .y = 0, .w = 1, .h = 1, .parent = 4 });
    _ = try d.insert(.{ .id = 6, .kind = .rect, .name = "Front", .x = 0, .y = 0, .w = 1, .h = 1, .parent = 1 });
    _ = try d.insert(.{ .id = 7, .kind = .rect, .name = "Orphan", .x = 0, .y = 0, .w = 1, .h = 1, .parent = 99 });
    _ = try d.insert(.{ .id = 8, .kind = .rect, .name = "A", .x = 0, .y = 0, .w = 1, .h = 1, .parent = 9 });
    _ = try d.insert(.{ .id = 9, .kind = .rect, .name = "B", .x = 0, .y = 0, .w = 1, .h = 1, .parent = 8 });

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var collapsed: std.AutoHashMapUnmanaged(Id, void) = .empty;
    defer collapsed.deinit(testing.allocator);

    const Want = struct { id: Id, depth: u32, children: bool };
    const all = [_]Want{
        .{ .id = 7, .depth = 0, .children = false },
        .{ .id = 3, .depth = 0, .children = false },
        .{ .id = 1, .depth = 0, .children = true },
        .{ .id = 6, .depth = 1, .children = false },
        .{ .id = 4, .depth = 1, .children = true },
        .{ .id = 5, .depth = 2, .children = false },
        .{ .id = 2, .depth = 1, .children = false },
        // The cycle comes last, entered at its top layer.
        .{ .id = 9, .depth = 0, .children = true },
        .{ .id = 8, .depth = 1, .children = true },
    };
    var rows = try treeRows(arena.allocator(), &d, &collapsed);
    try testing.expectEqual(all.len, rows.len);
    for (all, rows) |w, r| {
        try testing.expectEqual(w.id, r.id);
        try testing.expectEqual(w.depth, r.depth);
        try testing.expectEqual(w.children, r.children);
        try testing.expectEqual(d.indexOf(w.id).?, r.index);
    }

    // Collapsing Group hides Label only; collapsing Frame hides everything
    // in it, and Group stays collapsed inside.
    try collapsed.put(testing.allocator, 4, {});
    rows = try treeRows(arena.allocator(), &d, &collapsed);
    try testing.expectEqual(all.len - 1, rows.len);
    for (rows) |r| try testing.expect(r.id != 5);
    try collapsed.put(testing.allocator, 1, {});
    rows = try treeRows(arena.allocator(), &d, &collapsed);
    const ids = [_]Id{ 7, 3, 1, 9, 8 };
    try testing.expectEqual(ids.len, rows.len);
    for (ids, rows) |id, r| try testing.expectEqual(id, r.id);
}

/// A large design for the layer tree: 30 screens, each eight layers deep
/// at most, so the list scrolls far past its height. "Target" sits five levels
/// down in Screen 0, the bottom of the paint order and so the end of the
/// list; "Aside 0" beside it holds "Aside item 0".
fn nestedDesign(h: *Host) !void {
    var buf: [32]u8 = undefined;
    for (0..30) |k| {
        const screen = try h.doc.insert(.{ .id = 0, .kind = .rect, .name = try std.mem.print(&buf, "Screen {d}", .{k}), .x = 0, .y = 0, .w = 100, .h = 100 });
        const aside = try h.doc.insert(.{ .id = 0, .kind = .rect, .name = try std.mem.print(&buf, "Aside {d}", .{k}), .x = 0, .y = 0, .w = 10, .h = 10, .parent = screen });
        _ = try h.doc.insert(.{ .id = 0, .kind = .rect, .name = try std.mem.print(&buf, "Aside item {d}", .{k}), .x = 0, .y = 0, .w = 5, .h = 5, .parent = aside });
        var parent = screen;
        for ([_][]const u8{ "Body", "Group", "Card", "Row" }) |level| {
            parent = try h.doc.insert(.{ .id = 0, .kind = .rect, .name = try std.mem.print(&buf, "{s} {d}", .{ level, k }), .x = 0, .y = 0, .w = 50, .h = 50, .parent = parent });
        }
        const leaf = if (k == 0) "Target" else try std.mem.print(&buf, "Leaf {d}", .{k});
        _ = try h.doc.insert(.{ .id = 0, .kind = .text, .name = leaf, .x = 0, .y = 0, .w = 20, .h = 10, .parent = parent });
    }
    h.doc.clearHistory();
}

/// Opens Host on `nestedDesign` with nothing selected.
fn openNested(t: *ui.Tester, h: *Host) !void {
    h.* = .{ .doc = Document.init(testing.allocator), .source = try source.Source.create(testing.allocator) };
    try nestedDesign(h);
    try t.init(testing.allocator, .init(h, Host.view), .{ .width = 900, .height = 640 });
    t.settle(0.2);
}

/// Whether layer `name`'s row shows whole between the search field and
/// the arrange bar.
fn rowInView(t: *ui.Tester, name: []const u8) bool {
    const r = t.findText(name) orelse return false;
    const search = t.findText("Search layers") orelse return false;
    const bar = findIcon(t, "trash") orelse return false;
    return r.x < theme.layers_width and r.y >= search.y + search.h and r.y + r.h <= bar.y;
}

/// Whether the layer list builds a row for `name`, in view or not.
fn inList(t: *ui.Tester, name: []const u8) bool {
    for (t.ctx.nodes.items) |n| switch (n.content) {
        .text => |tx| if (std.mem.eql(u8, tx.str, name) and n.rect.x < theme.layers_width) return true,
        else => {},
    };
    return false;
}

/// Clicks the chevron on layer `name`'s row.
fn toggleRow(t: *ui.Tester, name: []const u8) !void {
    const r = t.findText(name) orelse return error.TestNoRow;
    for (t.ctx.nodes.items) |n| switch (n.content) {
        .icon => |i| if ((std.mem.eql(u8, i.name, "chevron.down") or std.mem.eql(u8, i.name, "chevron.right")) and
            n.rect.y < r.y + r.h and n.rect.y + n.rect.h > r.y and n.rect.x < r.x)
        {
            clickAt(t, n.rect);
            t.settle(0.2);
            return;
        },
        else => {},
    };
    return error.TestNoChevron;
}

fn listOffset(t: *ui.Tester) f32 {
    var most: f32 = 0;
    var it = t.ctx.scroll.valueIterator();
    while (it.next()) |v| most = @max(most, v.*);
    return most;
}

test "a layer selected elsewhere opens its frames and scrolls into view, other collapsed frames stay shut" {
    var h: Host = undefined;
    var t: ui.Tester = undefined;
    try openNested(&t, &h);
    defer Host.deinit(&t, &h);

    // The tree: Screen 29 on top, children indented under their frame.
    try testing.expect(rowInView(&t, "Screen 29"));
    try testing.expect(rowInView(&t, "Aside 29"));
    try testing.expect(t.findText("Aside 29").?.x > t.findText("Screen 29").?.x);
    try testing.expect(!inList(&t, "Target"));

    // Collapse an unrelated screen, and Target's own frames, top down.
    try toggleRow(&t, "Screen 29");
    try testing.expect(!inList(&t, "Aside 29"));
    h.panels.collapsed.put(testing.allocator, h.id("Screen 0"), {}) catch unreachable;
    h.panels.collapsed.put(testing.allocator, h.id("Card 0"), {}) catch unreachable;
    h.panels.collapsed.put(testing.allocator, h.id("Aside 0"), {}) catch unreachable;
    t.settle(0.2);

    // The canvas selects Target.
    try h.doc.select(h.id("Target"));
    t.settle(0.3);
    try testing.expect(rowInView(&t, "Target"));
    try testing.expect(rowInView(&t, "Row 0"));
    try testing.expect(t.findText("Target").?.x > t.findText("Row 0").?.x);
    try testing.expect(!h.panels.collapsed.contains(h.id("Screen 0")) and !h.panels.collapsed.contains(h.id("Card 0")));
    // Only Target's ancestors opened.
    try testing.expect(h.panels.collapsed.contains(h.id("Screen 29")) and h.panels.collapsed.contains(h.id("Aside 0")));
    try testing.expect(!inList(&t, "Aside item 0"));

    // The list scrolls freely afterwards: it does not snap back to Target.
    const revealed = listOffset(&t);
    const target = t.findText("Target").?;
    t.scroll(target.x, target.y, 20000);
    t.settle(0.5);
    try testing.expect(listOffset(&t) < revealed);
    try testing.expect(rowInView(&t, "Screen 29"));
    try testing.expect(!inList(&t, "Target"));
    t.settle(0.5);
    try testing.expect(!inList(&t, "Target"));
}

test "Focus in layer view shows the row again after scrolling away and collapsing its frame" {
    var h: Host = undefined;
    var t: ui.Tester = undefined;
    try openNested(&t, &h);
    defer Host.deinit(&t, &h);
    try toggleRow(&t, "Screen 29");

    try h.doc.select(h.id("Target"));
    t.settle(0.3);
    try testing.expect(rowInView(&t, "Target"));
    // Collapse Screen 0 around it, which scrolls it out of the list, and
    // scroll to the top.
    try toggleRow(&t, "Screen 0");
    try testing.expect(!inList(&t, "Target"));
    const s0 = t.findText("Screen 0").?;
    t.scroll(s0.x, s0.y, 20000);
    t.settle(0.5);
    try testing.expect(!inList(&t, "Target") and !inList(&t, "Screen 0"));
    // A search that leaves Target out.
    try t.clickText("Search layers");
    t.typeText("Leaf");
    t.settle(0.2);
    try testing.expect(!inList(&t, "Target"));

    try t.clickText("Focus in layer view");
    t.settle(0.3);
    try testing.expect(rowInView(&t, "Target"));
    try testing.expect(h.panels.layers_request); // the app opens Layers
    try testing.expectEqualStrings("", h.panels.search.text());
    try testing.expect(h.panels.collapsed.contains(h.id("Screen 29")));
    try testing.expectEqual(h.id("Target"), h.doc.primarySelected().?.id);
}

test "a layer clicked in the list keeps the list where it is" {
    var h: Host = undefined;
    var t: ui.Tester = undefined;
    try openNested(&t, &h);
    defer Host.deinit(&t, &h);
    const r = t.findText("Screen 28").?;
    t.scroll(r.x, r.y, -300);
    t.settle(0.5);
    const before = listOffset(&t);
    try testing.expect(before > 0);
    // The lowest row in view, partly hidden: clicking selects without a jump.
    const bar = findIcon(&t, "trash").?;
    t.click(150, bar.y - 40);
    t.settle(0.3);
    try testing.expect(h.doc.primarySelected() != null);
    try testing.expectEqual(before, listOffset(&t));
}

test "Collapse all closes every frame and Expand all opens them again" {
    var h: Host = undefined;
    var t: ui.Tester = undefined;
    try openNested(&t, &h);
    defer Host.deinit(&t, &h);
    try testing.expect(inList(&t, "Aside 29"));
    // One frame already collapsed by hand counts as closed, not open.
    try toggleRow(&t, "Screen 28");

    try t.clickText("Collapse all");
    t.settle(0.2);
    // Only the 30 screens are left, the top one first, all closed.
    try testing.expect(rowInView(&t, "Screen 29") and rowInView(&t, "Screen 20"));
    try testing.expectApproxEqAbs(theme.row_height + row_gap, t.findText("Screen 28").?.y - t.findText("Screen 29").?.y, 0.5);
    try testing.expect(!inList(&t, "Aside 29") and !inList(&t, "Body 29"));
    try testing.expect(t.hasText("Expand all") and !t.hasText("Collapse all"));
    // Every frame is collapsed, at every depth: opening a screen shows
    // its children closed.
    try toggleRow(&t, "Screen 29");
    try testing.expect(inList(&t, "Body 29") and !inList(&t, "Group 29") and !inList(&t, "Aside item 29"));
    try testing.expect(t.hasText("Collapse all")); // a frame is open again
    try toggleRow(&t, "Screen 29");

    try t.clickText("Expand all");
    t.settle(0.2);
    try testing.expect(inList(&t, "Aside 29") and inList(&t, "Aside item 29") and inList(&t, "Body 29"));
    try testing.expectEqual(@as(usize, 0), h.panels.collapsed.count());
    // The design itself is untouched.
    try testing.expect(!h.doc.canUndo());

    // A flat design and a search have nothing to fold.
    try t.clickText("Search layers");
    t.typeText("Screen");
    t.settle(0.2);
    try testing.expect(!t.hasText("Collapse all") and !t.hasText("Expand all"));
}

test "a flat design shows no Collapse all" {
    var h: Host = undefined;
    var t: ui.Tester = undefined;
    try Host.init(&t, &h);
    defer Host.deinit(&t, &h);
    try testing.expect(t.hasText("Layers"));
    try testing.expect(!t.hasText("Collapse all") and !t.hasText("Expand all"));
}

test "Alt- or Shift-clicking a chevron folds or opens that frame's whole subtree, and only it" {
    var h: Host = undefined;
    var t: ui.Tester = undefined;
    try openNested(&t, &h);
    defer Host.deinit(&t, &h);
    // Screen 28 sits right below Screen 29 once Screen 29 is folded.
    try toggleRow(&t, "Screen 28");

    t.setMods(.{ .alt = true });
    try toggleRow(&t, "Screen 29");
    t.setMods(.{});
    try testing.expect(!inList(&t, "Aside 29") and inList(&t, "Screen 28"));
    // A plain click opens Screen 29 alone: what is inside stayed folded.
    try toggleRow(&t, "Screen 29");
    try testing.expect(inList(&t, "Aside 29") and inList(&t, "Body 29"));
    try testing.expect(!inList(&t, "Aside item 29") and !inList(&t, "Group 29"));
    try testing.expect(h.panels.collapsed.contains(h.id("Row 29")));
    // Frames outside the subtree are untouched.
    try testing.expect(h.panels.collapsed.contains(h.id("Screen 28")));
    try testing.expect(!h.panels.collapsed.contains(h.id("Body 27")));

    // Shift-click, Alt-click where Linux drops Alt, on a folded frame
    // opens it and everything inside.
    try toggleRow(&t, "Screen 29");
    t.setMods(.{ .shift = true });
    try toggleRow(&t, "Screen 29");
    t.setMods(.{});
    try testing.expect(inList(&t, "Aside item 29") and inList(&t, "Leaf 29"));
    try testing.expect(h.panels.collapsed.contains(h.id("Screen 28")));
    try testing.expect(!h.doc.canUndo());
}

test "an instance of a component with variants picks one under Variant" {
    var h: Host = undefined;
    var t: ui.Tester = undefined;
    try Host.open(&t, &h,
        \\@variants(danger)
        \\button = frame {width: 100, height: 40, fill: #0078FF}
        \\danger = frame : button {top: 60, fill: #D92D20}
        \\submit = frame : button {top: 120}
        \\
    );
    defer Host.deinit(&t, &h);

    // The component itself has none to pick.
    try h.doc.select(h.id("button"));
    t.settle(0.2);
    try testing.expect(!t.hasText("Variant"));

    try h.doc.select(h.id("submit"));
    t.settle(0.2);
    try testing.expect(t.hasText("Variant"));
    // The segment in the inspector, not the layer's row in the list.
    var seg: ?ui.Rect = null;
    for (t.ctx.nodes.items) |n| if (n.content == .text and std.mem.eql(u8, n.content.text.str, "danger") and n.rect.x > theme.layers_width) {
        seg = n.rect;
    };
    clickAt(&t, seg orelse return error.TestNoSegment);
    const req = h.panels.variant_request.?;
    try testing.expectEqual(h.id("submit"), req.id);
    try testing.expectEqualStrings("danger", req.name);
}
