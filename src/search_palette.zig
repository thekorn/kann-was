//! The global search (⌘K): a field over the canvas that finds layers and
//! components on every page of the design (`search.zig`) and lists them
//! with the page and the layers each sits in. ↑ and ↓ move through the
//! list, Return or a click goes to the hit, and Escape or a click outside
//! closes it. It reads the design only; the app does the jump.
const std = @import("std");
const ui = @import("nanoui").ui;
const theme = @import("theme.zig");
const document = @import("document.zig");
const source = @import("source.zig");
const search = @import("search.zig");
const panels = @import("panels.zig");

/// The layer the user picked: the app shows its page, selects and centers
/// it, and reveals it in Layers.
pub const Choice = struct { page: usize, id: document.Id };

/// Hits the list holds; the rest are counted below it.
const limit = 200;
const row_height: f32 = 46;
const visible_rows = 8;

pub const Palette = struct {
    open: bool = false,
    query: ui.TextBuffer = .{},
    /// The highlighted hit, which Return goes to.
    active: usize = 0,
    /// Scroll the active row into view at the next frame.
    follow: bool = false,
    /// The hits for `found_query` in the design and revision `found_for`,
    /// kept in `arena` until either changes.
    arena: ?std.heap.ArenaAllocator = null,
    results: search.Results = .{ .hits = &.{}, .total = 0 },
    found_query: []const u8 = "",
    found_for: ?[2]u64 = null,

    pub fn deinit(p: *Palette) void {
        p.query.deinit();
        if (p.arena) |*a| a.deinit();
        p.* = .{};
    }

    /// Opens with an empty field that has the keyboard.
    pub fn show(p: *Palette) void {
        p.open = true;
        p.query.clear();
        p.active = 0;
        p.query.focus();
    }

    pub fn close(p: *Palette, c: *ui.Context) void {
        if (ui.focusedId(c) == p.query.last_id) ui.focusId(c, 0);
        p.open = false;
        p.query.clear();
    }

    /// The hits for the field's text, found again when it or the design
    /// (`key`: its design and revision) changed.
    fn hits(p: *Palette, gpa: std.mem.Allocator, doc: *const document.Document, src: *source.Source, key: [2]u64) search.Results {
        const q = p.query.text();
        if (p.found_for) |f| if (std.mem.eql(u64, &f, &key) and std.mem.eql(u8, q, p.found_query)) return p.results;
        if (p.arena == null) p.arena = .init(gpa);
        const arena = &p.arena.?;
        _ = arena.reset(.retain_capacity);
        p.found_query = arena.allocator().dupe(u8, q) catch "";
        p.results = search.find(arena.allocator(), doc, src, q, limit) catch .{ .hits = &.{}, .total = 0 };
        p.found_for = key;
        p.active = @min(p.active, p.results.hits.len -| 1);
        return p.results;
    }

    /// Draws the palette while it is open and returns the hit chosen in
    /// this frame, after which it is closed.
    pub fn view(p: *Palette, c: *ui.Context, gpa: std.mem.Allocator, doc: *const document.Document, src: *source.Source, key: [2]u64) ?Choice {
        if (!p.open) return null;
        // Outside the palette: a click closes it, and the canvas under it
        // gets nothing.
        ui.key(c, "search-backdrop");
        const backdrop = ui.div(c).fixed().offset(0, 0).w(c.size.w).h(c.size.h).layer(55).occlude().bg(theme.text.alpha(0.06));
        const outside = backdrop.clicked();
        backdrop.end();
        if (outside) {
            p.close(c);
            return null;
        }

        const focused = p.query.last_id != 0 and ui.focusedId(c) == p.query.last_id;
        var choice: ?usize = null;
        var r = p.hits(gpa, doc, src, key);
        const n = r.hits.len;
        if (focused) if (c.input.key) |k| switch (k) {
            .down, .up => {
                if (n > 0) p.active = if (k == .down) @min(p.active + 1, n - 1) else p.active -| 1;
                p.follow = true;
                c.input.key = null;
                c.changed = true;
            },
            .escape => {
                c.input.key = null;
                p.close(c);
                return null;
            },
            else => {},
        };

        const width = @min(560, c.size.w - 40);
        ui.key(c, "search-palette");
        const box = ui.div(c).fixed().offset((c.size.w - width) / 2, theme.toolbar_height + 2 * theme.margin).w(width).layer(60).occlude()
            .column().rounded(14).bg(theme.panel_bg).border(theme.border).borderW(1).shadows(&theme.shadows).clip();
        defer box.end();

        const field = ui.div(c).row().wFull().h(48).px(14).gap(10).itemsCenter();
        ui.icon(c, "magnifyingglass", .{ .size = 15, .color = theme.muted });
        const res = ui.textField(c, &p.query, .{ .width = .fill, .size = 15, .bare = true, .placeholder = "Find a layer or component on any page", .label = "Search all pages" });
        hint(c, "esc");
        field.end();
        if (res.changed) {
            r = p.hits(gpa, doc, src, key);
            p.active = 0;
            p.follow = true;
        }
        if (res.submitted and r.hits.len > 0) choice = @min(p.active, r.hits.len - 1);

        const q = std.mem.trim(u8, p.query.text(), " \t");
        if (q.len == 0) {
            const pages = doc.pageCount();
            note(c, if (pages > 1)
                c.print("Names of layers and components on all {d} pages. ↑ ↓ to move, Return to go there.", .{pages})
            else
                "Names of layers and components. ↑ ↓ to move, Return to go there.");
        } else if (r.hits.len == 0) {
            note(c, c.print("No layer or component is called “{s}”.", .{q}));
        } else {
            ui.div(c).wFull().h(1).bg(theme.border).end();
            const shown = @min(r.hits.len, visible_rows);
            const pitch = row_height + 2;
            const list_h = pitch * @as(f32, @floatFromInt(shown)) + 10;
            const list_id = c.peekId(null);
            var scroll_to: ?f32 = null;
            if (p.follow) {
                p.follow = false;
                const top = pitch * @as(f32, @floatFromInt(p.active));
                const now = ui.scrollOffset(c, list_id, .y);
                if (top < now) scroll_to = top else if (top + pitch > now + list_h - 10) scroll_to = top + pitch - (list_h - 10);
            }
            var list = ui.list(c, .{ .count = r.hits.len, .row_height = row_height, .gap = 2, .height = .{ .px = list_h }, .padding = .xy(6, 5), .scroll_to = scroll_to });
            while (list.next()) |k| {
                if (hitRow(c, doc, r.hits[k], k == p.active)) choice = k;
            }
            list.end();
            if (r.total > r.hits.len) note(c, c.print("The first {d} of {d} matches. Type more to narrow them.", .{ r.hits.len, r.total }));
        }

        const k = choice orelse return null;
        const hit = r.hits[k];
        p.close(c);
        return .{ .page = hit.page, .id = hit.id };
    }
};

/// One hit: its name and what it is, with its page on the right, and the
/// layers it sits in below. Returns whether it was clicked.
fn hitRow(c: *ui.Context, doc: *const document.Document, h: search.Hit, active: bool) bool {
    const row = ui.div(c).row().wFull().h(row_height).px(10).gap(10).itemsCenter().rounded(8);
    if (active) _ = row.bg(theme.accent_soft) else _ = row.hover(theme.hover_bg);
    const dim: f32 = if (h.hidden) 0.5 else 1;
    ui.icon(c, panels.kindIcon(h.kind), .{ .size = 14, .frame = 18, .color = theme.muted.alpha(dim) });

    const lines = ui.div(c).column().grow().gap(2).clip();
    const top = ui.div(c).row().wFull().gap(6).itemsCenter();
    ui.text(c, h.name, .{ .size = 13, .weight = .medium, .color = theme.text.alpha(dim), .truncate = .ellipsis });
    if (h.of > 1) badge(c, c.print("{d} of {d}", .{ h.nth, h.of }), false);
    switch (h.role) {
        .component => {
            badge(c, "Component", true);
            if (h.variants > 0) badge(c, c.print("{d} variant{s}", .{ h.variants, if (h.variants == 1) "" else "s" }), false);
        },
        .variant => badge(c, c.print("Variant of {s}", .{h.component}), true),
        .instance => badge(c, c.print("Instance of {s}", .{h.component}), true),
        .part => {},
        .layer => {},
    }
    if (h.hidden) badge(c, "Hidden", false);
    top.end();
    const where = if (h.path.len > 0) c.print("in {s}", .{h.path}) else "Top level";
    ui.text(c, where, .{ .size = 12, .color = theme.muted, .truncate = .ellipsis });
    lines.end();

    if (doc.pageCount() > 1) {
        const page = ui.div(c).maxW(160).clip();
        ui.text(c, doc.pageName(h.page), .{ .size = 12, .color = if (h.page == doc.page) theme.accent else theme.muted, .truncate = .ellipsis });
        page.end();
    }
    const clicked = row.clicked();
    row.end();
    return clicked;
}

fn badge(c: *ui.Context, label: []const u8, accent: bool) void {
    const b = ui.div(c).h(18).px(6).center().rounded(5).bg(if (accent) theme.accent.alpha(0.12) else theme.input_bg);
    ui.text(c, label, .{ .size = 11, .weight = .medium, .color = if (accent) theme.accent else theme.muted, .wrap = false });
    b.end();
}

fn hint(c: *ui.Context, label: []const u8) void {
    const b = ui.div(c).h(22).px(6).center().rounded(6).bg(theme.input_bg);
    ui.text(c, label, .{ .size = 11, .color = theme.muted });
    b.end();
}

fn note(c: *ui.Context, text: []const u8) void {
    const b = ui.div(c).wFull().px(16).py(12);
    ui.text(c, text, .{ .size = 12, .color = theme.muted, .wrap = true });
    b.end();
}
