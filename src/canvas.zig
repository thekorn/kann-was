//! Canvas view and input: turns pointer, wheel and key events into edits of
//! a `Document`, and tells the renderer where to draw selection feedback.
//!
//! Coordinates: document units for shapes; screen pixels relative to the
//! canvas element's top-left for everything the app passes in or the
//! renderer gets back. `screen = doc * zoom + pan`.
//!
//! Undo: every gesture (draw, move, resize, nudge, delete, text placement)
//! is one undo step. Drags open `doc.beginEdit()` right before their first
//! change and close it on release; gestures that change nothing record
//! nothing.
const std = @import("std");
const document = @import("document.zig");

const Document = document.Document;
const Id = document.Id;
const Kind = document.Kind;

pub const Vec2 = struct {
    x: f32 = 0,
    y: f32 = 0,

    pub fn add(a: Vec2, b: Vec2) Vec2 {
        return .{ .x = a.x + b.x, .y = a.y + b.y };
    }
    pub fn sub(a: Vec2, b: Vec2) Vec2 {
        return .{ .x = a.x - b.x, .y = a.y - b.y };
    }
    pub fn scale(a: Vec2, s: f32) Vec2 {
        return .{ .x = a.x * s, .y = a.y * s };
    }
};

pub const Rect = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,

    /// The rectangle spanned by two corners, in any order.
    pub fn fromPoints(a: Vec2, b: Vec2) Rect {
        return .{ .x = @min(a.x, b.x), .y = @min(a.y, b.y), .w = @abs(b.x - a.x), .h = @abs(b.y - a.y) };
    }
    pub fn contains(r: Rect, p: Vec2) bool {
        return p.x >= r.x and p.x <= r.x + r.w and p.y >= r.y and p.y <= r.y + r.h;
    }
    pub fn intersects(a: Rect, b: Rect) bool {
        return a.x <= b.x + b.w and b.x <= a.x + a.w and a.y <= b.y + b.h and b.y <= a.y + a.h;
    }
    pub fn merge(a: Rect, b: Rect) Rect {
        const x0 = @min(a.x, b.x);
        const y0 = @min(a.y, b.y);
        return .{ .x = x0, .y = y0, .w = @max(a.x + a.w, b.x + b.w) - x0, .h = @max(a.y + a.h, b.y + b.h) - y0 };
    }
    pub fn center(r: Rect) Vec2 {
        return .{ .x = r.x + r.w / 2, .y = r.y + r.h / 2 };
    }
};

pub const Tool = enum { select, rect, ellipse, text };
/// Same order as NanoUI's `ui.MouseButton`.
pub const Button = enum { left, right, middle };
pub const Mods = struct {
    shift: bool = false,
    alt: bool = false,
    ctrl: bool = false,
    /// Space held: left drag pans.
    space: bool = false,
};

/// Resize handles, clockwise from the top-left corner.
pub const Handle = enum(u3) { nw, n, ne, e, se, s, sw, w };

pub const Cursor = enum { default, move, crosshair, text, grab, grabbing, resize_nwse, resize_nesw, resize_ns, resize_ew };

/// What the renderer draws on top of the shapes, all in screen pixels.
pub const Feedback = struct {
    /// Shape under the pointer (not selected), to outline.
    hover: ?Id = null,
    /// Bounding box of the selection.
    selection: ?Rect = null,
    /// Resize handle squares, indexed by `Handle`; valid when `show_handles`.
    handles: [8]Rect = @splat(.{}),
    show_handles: bool = false,
    /// Rubber-band selection box.
    marquee: ?Rect = null,
    cursor: Cursor = .default,
    /// A text shape the app should open for editing, set by placing text
    /// or double-clicking it. The app clears it with `view.edit_text = null`.
    edit_text: ?Id = null,
    /// Distances from the selection to the hovered shape, in screen pixels;
    /// `Guide.value` stays in document units.
    measure: Measurement = .{},
};

/// One line of a measurement between two boxes.
pub const Guide = struct {
    kind: enum {
        /// A distance between two edges, labeled with `value`.
        distance,
        /// A dashed line carrying a distance over to the edge it ends at,
        /// when the boxes sit diagonally.
        extension,
        /// Two edges or centers at the same position, drawn across both.
        alignment,
    },
    a: Vec2,
    b: Vec2,
    /// For `distance`: its length in document units.
    value: f32 = 0,
};

/// The guides between a selection and the shape the pointer is over.
pub const Measurement = struct {
    pub const max_guides = 16;
    guides: [max_guides]Guide = undefined,
    len: usize = 0,
    /// Where the boxes overlap when neither holds the other.
    overlap: ?Rect = null,

    pub fn items(m: *const Measurement) []const Guide {
        return m.guides[0..m.len];
    }

    pub fn shown(m: *const Measurement) bool {
        return m.len > 0 or m.overlap != null;
    }

    fn add(m: *Measurement, g: Guide) void {
        if (m.len == max_guides) return;
        m.guides[m.len] = g;
        m.len += 1;
    }
};

pub const min_zoom: f32 = 0.05;
pub const max_zoom: f32 = 32;
/// Screen pixels the pointer must travel before a press becomes a drag.
pub const drag_threshold: f32 = 3;
pub const handle_size: f32 = 8;
/// Size of a shape placed by clicking with the rect or ellipse tool.
pub const click_size: f32 = 100;
pub const text_size = Vec2{ .x = 200, .y = 40 };
/// Smallest width or height a resize leaves, in document units.
pub const min_size: f32 = 1;

const Gesture = union(enum) {
    none,
    pan: struct { start: Vec2, start_pan: Vec2 },
    /// Select tool pressed on a shape: moves the selection once dragged.
    move: struct { start: Vec2, applied: Vec2 = .{}, dragging: bool = false },
    resize: struct { handle: Handle, start: Vec2, box: Rect },
    marquee: struct { start: Vec2, additive: bool },
    /// Rect or ellipse tool: `id` is null until the press becomes a drag.
    draw: struct { kind: Kind, start: Vec2, id: ?Id = null },
};

pub const Canvas = struct {
    pan: Vec2 = .{},
    zoom: f32 = 1,
    tool: Tool = .select,
    edit_text: ?Id = null,
    /// Last pointer position (screen).
    pointer: Vec2 = .{ .x = -1e6, .y = -1e6 },
    space: bool = false,
    gesture: Gesture = .none,
    /// The current gesture already opened its undo step (`doc.beginEdit`).
    changed: bool = false,

    // Transforms ----------------------------------------------------------

    pub fn toScreen(c: *const Canvas, p: Vec2) Vec2 {
        return p.scale(c.zoom).add(c.pan);
    }
    pub fn toDoc(c: *const Canvas, p: Vec2) Vec2 {
        return p.sub(c.pan).scale(1 / c.zoom);
    }
    pub fn rectToScreen(c: *const Canvas, r: Rect) Rect {
        const p = c.toScreen(.{ .x = r.x, .y = r.y });
        return .{ .x = p.x, .y = p.y, .w = r.w * c.zoom, .h = r.h * c.zoom };
    }
    pub fn rectToDoc(c: *const Canvas, r: Rect) Rect {
        const p = c.toDoc(.{ .x = r.x, .y = r.y });
        return .{ .x = p.x, .y = p.y, .w = r.w / c.zoom, .h = r.h / c.zoom };
    }

    /// Scales by `factor` keeping the document point under `pos` in place.
    pub fn zoomAt(c: *Canvas, pos: Vec2, factor: f32) void {
        const anchor = c.toDoc(pos);
        c.zoom = std.math.clamp(c.zoom * factor, min_zoom, max_zoom);
        c.pan = pos.sub(anchor.scale(c.zoom));
    }

    /// A pinch gesture (NanoUI's `input.zoom`) about `pos`.
    pub fn pinch(c: *Canvas, pos: Vec2, factor: f32) void {
        c.zoomAt(pos, factor);
    }

    /// Wheel or trackpad scroll in screen pixels (multiply a mouse wheel's
    /// lines by about 40). Pans; with ctrl held, zooms about `pos`.
    pub fn wheel(c: *Canvas, pos: Vec2, dx: f32, dy: f32, mods: Mods) void {
        if (mods.ctrl) {
            c.zoomAt(pos, @exp(-dy * 0.01));
        } else if (mods.shift and dx == 0) {
            c.pan.x -= dy;
        } else {
            c.pan = c.pan.sub(.{ .x = dx, .y = dy });
        }
    }

    pub fn resetZoom(c: *Canvas, viewport: Vec2) void {
        c.zoomAt(viewport.scale(0.5), 1 / c.zoom);
    }

    /// Fits all shapes in a viewport of `size` pixels with a margin, never
    /// zooming in past 100%. Centers the origin for an empty document.
    pub fn zoomToFit(c: *Canvas, doc: *const Document, size: Vec2) void {
        const margin: f32 = 40;
        const bounds = allBounds(doc) orelse {
            c.zoom = 1;
            c.pan = size.scale(0.5);
            return;
        };
        const fit_x = (size.x - 2 * margin) / @max(bounds.w, min_size);
        const fit_y = (size.y - 2 * margin) / @max(bounds.h, min_size);
        c.zoom = std.math.clamp(@min(@min(fit_x, fit_y), 1), min_zoom, max_zoom);
        c.pan = size.scale(0.5).sub(bounds.center().scale(c.zoom));
    }

    /// Fits the whole artboard in a viewport of `size` pixels with a margin,
    /// never zooming in past 100%, and centers it.
    pub fn fitArtboard(c: *Canvas, doc: *const Document, size: Vec2) void {
        const margin: f32 = 48;
        const zx = (size.x - 2 * margin) / @max(doc.width, 1);
        const zy = (size.y - 2 * margin) / @max(doc.height, 1);
        c.zoom = std.math.clamp(@min(zx, zy, 1), min_zoom, max_zoom);
        c.pan = .{ .x = (size.x - doc.width * c.zoom) / 2, .y = (size.y - doc.height * c.zoom) / 2 };
    }

    // Pointer input -------------------------------------------------------

    pub fn pointerDown(c: *Canvas, doc: *Document, pos: Vec2, button: Button, mods: Mods) !void {
        c.pointer = pos;
        c.space = mods.space;
        if (c.gesture != .none) return;
        c.changed = false;
        if (button == .middle or (button == .left and mods.space)) {
            c.gesture = .{ .pan = .{ .start = pos, .start_pan = c.pan } };
            return;
        }
        if (button != .left) return;
        const p = c.toDoc(pos);
        switch (c.tool) {
            .rect => c.gesture = .{ .draw = .{ .kind = .rect, .start = p } },
            .ellipse => c.gesture = .{ .draw = .{ .kind = .ellipse, .start = p } },
            .text => {
                c.edit_text = try doc.addShape(.text, p.x, p.y, text_size.x, text_size.y);
                c.tool = .select;
            },
            .select => {
                if (c.handleAt(doc, pos)) |h| {
                    c.gesture = .{ .resize = .{ .handle = h, .start = p, .box = selectionBounds(doc).? } };
                } else if (c.shapeAt(doc, pos)) |id| {
                    if (mods.shift) {
                        try doc.toggleSelected(id);
                        if (!doc.isSelected(id)) return;
                    } else if (!doc.isSelected(id)) {
                        try doc.select(id);
                    }
                    c.gesture = .{ .move = .{ .start = p } };
                } else {
                    if (!mods.shift) doc.clearSelection();
                    c.gesture = .{ .marquee = .{ .start = pos, .additive = mods.shift } };
                }
            },
        }
    }

    pub fn pointerMove(c: *Canvas, doc: *Document, pos: Vec2, mods: Mods) !void {
        c.pointer = pos;
        c.space = mods.space;
        const p = c.toDoc(pos);
        switch (c.gesture) {
            .none => {},
            .pan => |g| c.pan = g.start_pan.add(pos.sub(g.start)),
            .move => |*g| {
                if (!g.dragging and !c.beyondThreshold(g.start, p)) return;
                g.dragging = true;
                var want = p.sub(g.start);
                if (mods.shift) {
                    if (@abs(want.x) > @abs(want.y)) want.y = 0 else want.x = 0;
                }
                const delta = want.sub(g.applied);
                if (delta.x == 0 and delta.y == 0) return;
                try c.beginChange(doc);
                try doc.moveSelectionBy(delta.x, delta.y);
                g.applied = want;
            },
            .resize => |g| {
                const target = resizeBox(g.box, g.handle, p.sub(g.start), mods.shift);
                const current = selectionBounds(doc) orelse return;
                if (std.meta.eql(target, current)) return;
                try c.beginChange(doc);
                mapSelection(doc, current, target);
            },
            .marquee => |g| {
                const box = c.rectToDoc(Rect.fromPoints(g.start, pos));
                if (!g.additive) doc.clearSelection();
                for (doc.shapes.items, 0..) |s, i| {
                    if (grabbable(s) and box.intersects(shapeRect(s)) and doc.shownIndex(i)) try doc.addToSelection(s.id);
                }
            },
            .draw => |*g| {
                if (g.id == null) {
                    if (!c.beyondThreshold(g.start, p)) return;
                    try c.beginChange(doc);
                    g.id = try doc.addShape(g.kind, g.start.x, g.start.y, 0, 0);
                }
                var end = p;
                if (mods.shift) {
                    const side = @max(@abs(p.x - g.start.x), @abs(p.y - g.start.y));
                    end = .{ .x = g.start.x + std.math.copysign(side, p.x - g.start.x), .y = g.start.y + std.math.copysign(side, p.y - g.start.y) };
                }
                setRect(doc.find(g.id.?).?, Rect.fromPoints(g.start, end));
            },
        }
    }

    pub fn pointerUp(c: *Canvas, doc: *Document, pos: Vec2, mods: Mods) !void {
        try c.pointerMove(doc, pos, mods);
        switch (c.gesture) {
            .draw => |g| {
                if (g.id == null) {
                    // A click places a default-sized shape centered on it.
                    const half = click_size / 2;
                    _ = try doc.addShape(g.kind, g.start.x - half, g.start.y - half, click_size, click_size);
                }
                c.tool = .select;
            },
            else => {},
        }
        if (c.changed) doc.endEdit();
        c.gesture = .none;
        c.changed = false;
    }

    /// Opens a text shape under `pos` for editing (a double click).
    pub fn doubleClick(c: *Canvas, doc: *Document, pos: Vec2) void {
        const id = c.shapeAt(doc, pos) orelse return;
        if (doc.find(id).?.kind == .text) c.edit_text = id;
    }

    /// Abandons the current gesture (Esc, or NanoUI's `pointer_cancelled`),
    /// restoring the document to how it was before the gesture.
    pub fn cancel(c: *Canvas, doc: *Document) void {
        if (c.changed) _ = doc.revertToCheckpoint();
        if (c.gesture == .draw) c.tool = .select;
        c.gesture = .none;
        c.changed = false;
    }

    // Keyboard edits ------------------------------------------------------

    /// Moves the selection by (dx, dy) document units, as one undo step.
    pub fn nudge(c: *Canvas, doc: *Document, dx: f32, dy: f32) !void {
        if (c.gesture != .none or selectionBounds(doc) == null) return;
        try doc.beginEdit();
        defer doc.endEdit();
        try doc.moveSelectionBy(dx, dy);
    }

    /// Deletes the selected shapes, as one undo step.
    pub fn deleteSelection(c: *Canvas, doc: *Document) !void {
        if (c.gesture != .none or selectionBounds(doc) == null) return;
        try doc.deleteSelection();
    }

    /// Updates the space key state, which turns left drags into panning.
    pub fn setSpace(c: *Canvas, down: bool) void {
        c.space = down;
    }

    // Queries -------------------------------------------------------------

    pub fn feedback(c: *const Canvas, doc: *const Document) Feedback {
        var f = Feedback{ .edit_text = c.edit_text };
        if (selectionBounds(doc)) |b| {
            const s = c.rectToScreen(b);
            f.selection = s;
            f.show_handles = c.gesture != .marquee and !(c.gesture == .move and c.gesture.move.dragging);
            for (&f.handles, 0..) |*r, i| {
                const at = handlePoint(s, @enumFromInt(i));
                r.* = .{ .x = at.x - handle_size / 2, .y = at.y - handle_size / 2, .w = handle_size, .h = handle_size };
            }
        }
        if (c.gesture == .marquee) f.marquee = Rect.fromPoints(c.gesture.marquee.start, c.pointer);
        f.cursor = switch (c.gesture) {
            .pan => .grabbing,
            .move => |g| if (g.dragging) .move else .default,
            .resize => |g| handleCursor(g.handle),
            .draw => .crosshair,
            .marquee => .default,
            .none => switch (c.tool) {
                .rect, .ellipse => .crosshair,
                .text => .text,
                .select => if (c.space) .grab else if (c.handleAt(doc, c.pointer)) |h| handleCursor(h) else .default,
            },
        };
        if (c.gesture == .none and c.tool == .select and !c.space and c.handleAt(doc, c.pointer) == null) {
            if (c.shapeAt(doc, c.pointer)) |id| {
                if (!doc.isSelected(id)) f.hover = id;
            }
        }
        if (f.hover) |id| if (selectionBounds(doc)) |sel| {
            f.measure = measure(sel, shapeRect(doc.shapes.items[doc.indexOf(id).?]));
            for (f.measure.guides[0..f.measure.len]) |*g| {
                g.a = c.toScreen(g.a);
                g.b = c.toScreen(g.b);
            }
            if (f.measure.overlap) |o| f.measure.overlap = c.rectToScreen(o);
        };
        return f;
    }

    /// The topmost shape under screen point `pos`.
    pub fn shapeAt(c: *const Canvas, doc: *const Document, pos: Vec2) ?Id {
        const p = c.toDoc(pos);
        const slop = 3 / c.zoom;
        var i = doc.shapes.items.len;
        while (i > 0) {
            i -= 1;
            const s = doc.shapes.items[i];
            if (grabbable(s) and hits(s.kind, shapeRect(s), p, slop) and doc.shownIndex(i)) return s.id;
        }
        return null;
    }

    /// The selection's resize handle under screen point `pos`.
    pub fn handleAt(c: *const Canvas, doc: *const Document, pos: Vec2) ?Handle {
        const b = c.rectToScreen(selectionBounds(doc) orelse return null);
        const reach = handle_size / 2 + 2;
        for (0..8) |i| {
            const h: Handle = @enumFromInt(i);
            const at = handlePoint(b, h);
            if (@abs(pos.x - at.x) <= reach and @abs(pos.y - at.y) <= reach) return h;
        }
        return null;
    }

    fn beyondThreshold(c: *const Canvas, a: Vec2, b: Vec2) bool {
        const d = b.sub(a).scale(c.zoom);
        return @abs(d.x) > drag_threshold or @abs(d.y) > drag_threshold;
    }

    fn beginChange(c: *Canvas, doc: *Document) !void {
        if (c.changed) return;
        try doc.beginEdit();
        c.changed = true;
    }
};

// Geometry helpers ---------------------------------------------------------

/// Hidden and locked shapes cannot be hit or marquee-selected, nor can
/// shapes in a hidden frame (`Document.shownIndex`).
fn grabbable(s: document.Shape) bool {
    return s.visible and !s.locked;
}

fn shapeRect(s: anytype) Rect {
    return .{ .x = s.x, .y = s.y, .w = s.w, .h = s.h };
}

fn setRect(s: anytype, r: Rect) void {
    s.x = r.x;
    s.y = r.y;
    s.w = r.w;
    s.h = r.h;
}

fn hits(kind: Kind, r: Rect, p: Vec2, slop: f32) bool {
    const grown = Rect{ .x = r.x - slop, .y = r.y - slop, .w = r.w + 2 * slop, .h = r.h + 2 * slop };
    if (!grown.contains(p)) return false;
    if (kind != .ellipse) return true;
    const rx = grown.w / 2;
    const ry = grown.h / 2;
    const c = grown.center();
    const nx = (p.x - c.x) / rx;
    const ny = (p.y - c.y) / ry;
    return nx * nx + ny * ny <= 1;
}

/// Positions closer than this, in document units, count as the same.
const same: f32 = 1e-3;

/// The guides between the selection's box `sel` and another shape's box
/// `other`, in document units:
///
/// - one box inside the other: the four insets of the inner box, along
///   its center lines;
/// - boxes apart: the horizontal and vertical gaps between their facing
///   edges. Gaps run through the middle of the span both boxes share, or
///   from the selection's center when they sit diagonally, with dashed
///   extensions to the edge they measure to;
/// - boxes overlapping: the shared area, and no gaps.
///
/// Edges that line up, and edges that touch, get alignment lines instead of
/// a distance of zero.
pub fn measure(sel: Rect, other: Rect) Measurement {
    var m: Measurement = .{};
    if (holds(other, sel)) {
        insets(&m, sel, other);
        return m;
    }
    if (holds(sel, other)) {
        insets(&m, other, sel);
        return m;
    }
    const sx = Span.of(sel.x, sel.w);
    const ox = Span.of(other.x, other.w);
    const sy = Span.of(sel.y, sel.h);
    const oy = Span.of(other.y, other.h);
    const shared_x = sx.shared(ox);
    const shared_y = sy.shared(oy);
    if (shared_x.len() > same and shared_y.len() > same) {
        m.overlap = .{ .x = shared_x.lo, .y = shared_y.lo, .w = shared_x.len(), .h = shared_y.len() };
    } else {
        // Horizontal gap.
        if (shared_x.len() < -same) {
            const y = if (shared_y.len() >= -same) shared_y.mid() else sel.center().y;
            const from = if (sx.hi <= ox.lo) sx.hi else sx.lo;
            const to = if (sx.hi <= ox.lo) ox.lo else ox.hi;
            m.add(.{ .kind = .distance, .a = .{ .x = from, .y = y }, .b = .{ .x = to, .y = y }, .value = @abs(to - from) });
            if (shared_y.len() < -same) m.add(.{ .kind = .extension, .a = .{ .x = to, .y = y }, .b = .{ .x = to, .y = oy.nearest(y) } });
        }
        // Vertical gap.
        if (shared_y.len() < -same) {
            const x = if (shared_x.len() >= -same) shared_x.mid() else sel.center().x;
            const from = if (sy.hi <= oy.lo) sy.hi else sy.lo;
            const to = if (sy.hi <= oy.lo) oy.lo else oy.hi;
            m.add(.{ .kind = .distance, .a = .{ .x = x, .y = from }, .b = .{ .x = x, .y = to }, .value = @abs(to - from) });
            if (shared_x.len() < -same) m.add(.{ .kind = .extension, .a = .{ .x = x, .y = to }, .b = .{ .x = ox.nearest(x), .y = to } });
        }
    }
    // Lined-up edges and centers, drawn across both boxes.
    const across_y = sy.merge(oy);
    const across_x = sx.merge(ox);
    for (sx.marks(), 0..) |a, i| for (ox.marks(), 0..) |b, j| {
        if ((i == 1) == (j == 1) and @abs(a - b) <= same)
            m.add(.{ .kind = .alignment, .a = .{ .x = a, .y = across_y.lo }, .b = .{ .x = a, .y = across_y.hi } });
    };
    for (sy.marks(), 0..) |a, i| for (oy.marks(), 0..) |b, j| {
        if ((i == 1) == (j == 1) and @abs(a - b) <= same)
            m.add(.{ .kind = .alignment, .a = .{ .x = across_x.lo, .y = a }, .b = .{ .x = across_x.hi, .y = a } });
    };
    return m;
}

/// Whether `inner` lies within `outer`, edges included.
fn holds(outer: Rect, inner: Rect) bool {
    return inner.x >= outer.x - same and inner.y >= outer.y - same and
        inner.x + inner.w <= outer.x + outer.w + same and inner.y + inner.h <= outer.y + outer.h + same;
}

/// The distances from `inner`'s edges to `outer`'s, along `inner`'s center
/// lines; a flush edge is an alignment line along it.
fn insets(m: *Measurement, inner: Rect, outer: Rect) void {
    const c = inner.center();
    const ix1 = inner.x + inner.w;
    const iy1 = inner.y + inner.h;
    const ox1 = outer.x + outer.w;
    const oy1 = outer.y + outer.h;
    inset(m, .{ .x = outer.x, .y = c.y }, .{ .x = inner.x, .y = c.y }, .{ .x = inner.x, .y = outer.y }, .{ .x = inner.x, .y = oy1 });
    inset(m, .{ .x = ix1, .y = c.y }, .{ .x = ox1, .y = c.y }, .{ .x = ix1, .y = outer.y }, .{ .x = ix1, .y = oy1 });
    inset(m, .{ .x = c.x, .y = outer.y }, .{ .x = c.x, .y = inner.y }, .{ .x = outer.x, .y = inner.y }, .{ .x = ox1, .y = inner.y });
    inset(m, .{ .x = c.x, .y = iy1 }, .{ .x = c.x, .y = oy1 }, .{ .x = outer.x, .y = iy1 }, .{ .x = ox1, .y = iy1 });
}

fn inset(m: *Measurement, a: Vec2, b: Vec2, edge_a: Vec2, edge_b: Vec2) void {
    const d = @abs(b.x - a.x) + @abs(b.y - a.y);
    if (d > same) {
        m.add(.{ .kind = .distance, .a = a, .b = b, .value = d });
    } else {
        m.add(.{ .kind = .alignment, .a = edge_a, .b = edge_b });
    }
}

/// A box's extent along one axis.
const Span = struct {
    lo: f32,
    hi: f32,

    fn of(start: f32, size: f32) Span {
        return .{ .lo = start, .hi = start + size };
    }
    /// The part both spans cover; `len` is negative by the gap between
    /// them when they don't meet.
    fn shared(a: Span, b: Span) Span {
        return .{ .lo = @max(a.lo, b.lo), .hi = @min(a.hi, b.hi) };
    }
    fn merge(a: Span, b: Span) Span {
        return .{ .lo = @min(a.lo, b.lo), .hi = @max(a.hi, b.hi) };
    }
    fn len(s: Span) f32 {
        return s.hi - s.lo;
    }
    fn mid(s: Span) f32 {
        return (s.lo + s.hi) / 2;
    }
    fn nearest(s: Span, v: f32) f32 {
        return if (@abs(v - s.lo) <= @abs(v - s.hi)) s.lo else s.hi;
    }
    /// Start, center and end.
    fn marks(s: Span) [3]f32 {
        return .{ s.lo, s.mid(), s.hi };
    }
};

/// A distance as its label shows it: rounded to two decimals, without
/// trailing zeros.
pub fn formatDistance(buf: []u8, v: f32) []const u8 {
    const s = std.mem.print(buf, "{d:.2}", .{@round(v * 100) / 100}) catch return "";
    return std.mem.trimEnd(u8, std.mem.trimEnd(u8, s, "0"), ".");
}

fn allBounds(doc: *const Document) ?Rect {
    var out: ?Rect = null;
    for (doc.shapes.items) |s| out = if (out) |b| b.merge(shapeRect(s)) else shapeRect(s);
    return out;
}

/// Bounding box of the selected shapes, in document units.
pub fn selectionBounds(doc: *const Document) ?Rect {
    var out: ?Rect = null;
    for (doc.shapes.items) |s| {
        if (doc.isSelected(s.id)) out = if (out) |b| b.merge(shapeRect(s)) else shapeRect(s);
    }
    return out;
}

/// Maps every selected shape from box `from` to box `to`, scaling positions
/// and sizes so a multi-selection resizes as one group.
fn mapSelection(doc: *Document, from: Rect, to: Rect) void {
    const sx = to.w / from.w;
    const sy = to.h / from.h;
    for (doc.shapes.items) |*s| {
        if (!doc.isSelected(s.id)) continue;
        s.x = to.x + (s.x - from.x) * sx;
        s.y = to.y + (s.y - from.y) * sy;
        s.w *= sx;
        s.h *= sy;
    }
}

fn handlePoint(r: Rect, h: Handle) Vec2 {
    const fx: f32 = switch (h) {
        .nw, .w, .sw => 0,
        .n, .s => 0.5,
        .ne, .e, .se => 1,
    };
    const fy: f32 = switch (h) {
        .nw, .n, .ne => 0,
        .w, .e => 0.5,
        .sw, .s, .se => 1,
    };
    return .{ .x = r.x + r.w * fx, .y = r.y + r.h * fy };
}

fn handleCursor(h: Handle) Cursor {
    return switch (h) {
        .nw, .se => .resize_nwse,
        .ne, .sw => .resize_nesw,
        .n, .s => .resize_ns,
        .e, .w => .resize_ew,
    };
}

/// `box` with the edges `handle` holds moved by `d`. The opposite edges stay
/// put and sizes stop at `min_size` instead of flipping. With `keep_aspect`,
/// corner drags keep the box's proportions.
fn resizeBox(box: Rect, handle: Handle, d: Vec2, keep_aspect: bool) Rect {
    var x0 = box.x;
    var y0 = box.y;
    var x1 = box.x + box.w;
    var y1 = box.y + box.h;
    switch (handle) {
        .nw, .w, .sw => x0 = @min(x0 + d.x, x1 - min_size),
        .ne, .e, .se => x1 = @max(x1 + d.x, x0 + min_size),
        .n, .s => {},
    }
    switch (handle) {
        .nw, .n, .ne => y0 = @min(y0 + d.y, y1 - min_size),
        .sw, .s, .se => y1 = @max(y1 + d.y, y0 + min_size),
        .w, .e => {},
    }
    const corner = switch (handle) {
        .nw, .ne, .se, .sw => true,
        else => false,
    };
    if (keep_aspect and corner and box.w > 0 and box.h > 0) {
        const s = @max((x1 - x0) / box.w, (y1 - y0) / box.h);
        const w = box.w * s;
        const h = box.h * s;
        switch (handle) {
            .nw, .sw => x0 = x1 - w,
            else => x1 = x0 + w,
        }
        switch (handle) {
            .nw, .ne => y0 = y1 - h,
            else => y1 = y0 + h,
        }
    }
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

// Tests --------------------------------------------------------------------

const testing = std.testing;

fn expectRect(expected: Rect, s: anytype) !void {
    try testing.expectApproxEqAbs(expected.x, s.x, 1e-3);
    try testing.expectApproxEqAbs(expected.y, s.y, 1e-3);
    try testing.expectApproxEqAbs(expected.w, s.w, 1e-3);
    try testing.expectApproxEqAbs(expected.h, s.h, 1e-3);
}

/// Presses at `from`, moves through a few intermediate points, releases at `to`.
fn drag(c: *Canvas, doc: *Document, from: Vec2, to: Vec2, mods: Mods) !void {
    try c.pointerDown(doc, from, .left, mods);
    for (1..5) |i| {
        const t: f32 = @as(f32, @floatFromInt(i)) / 5;
        try c.pointerMove(doc, from.add(to.sub(from).scale(t)), mods);
    }
    try c.pointerUp(doc, to, mods);
}

fn click(c: *Canvas, doc: *Document, at: Vec2, mods: Mods) !void {
    try c.pointerDown(doc, at, .left, mods);
    try c.pointerUp(doc, at, mods);
}

test "transforms round-trip and zoom keeps the point under the cursor" {
    var c = Canvas{ .pan = .{ .x = 30, .y = -12 }, .zoom = 2.5 };
    const p = Vec2{ .x = 7, .y = 19 };
    const back = c.toDoc(c.toScreen(p));
    try testing.expectApproxEqAbs(p.x, back.x, 1e-4);
    try testing.expectApproxEqAbs(p.y, back.y, 1e-4);
    try expectRect(.{ .x = 47.5, .y = 35.5, .w = 25, .h = 5 }, c.rectToScreen(.{ .x = 7, .y = 19, .w = 10, .h = 2 }));

    const cursor = Vec2{ .x = 200, .y = 90 };
    const before = c.toDoc(cursor);
    c.zoomAt(cursor, 1.7);
    try testing.expectApproxEqAbs(@as(f32, 4.25), c.zoom, 1e-4);
    const after = c.toDoc(cursor);
    try testing.expectApproxEqAbs(before.x, after.x, 1e-3);
    try testing.expectApproxEqAbs(before.y, after.y, 1e-3);

    c.zoomAt(cursor, 1000);
    try testing.expectEqual(max_zoom, c.zoom);
    c.wheel(cursor, 0, 100000, .{ .ctrl = true });
    try testing.expectEqual(min_zoom, c.zoom);
}

test "wheel pans and ctrl+wheel zooms in for a negative delta" {
    var c = Canvas{};
    c.wheel(.{}, 5, -8, .{});
    try testing.expectEqual(Vec2{ .x = -5, .y = 8 }, c.pan);
    c.wheel(.{ .x = 50, .y = 50 }, 0, -20, .{ .ctrl = true });
    try testing.expect(c.zoom > 1);
}

test "dragging the rect tool backwards draws a normalized rect as one undo step" {
    var doc = Document.init(testing.allocator);
    defer doc.deinit();
    var c = Canvas{ .zoom = 2, .pan = .{ .x = 10, .y = 0 }, .tool = .rect };
    // Screen (110,20)..(50,80) is document (50,10)..(20,40).
    try drag(&c, &doc, .{ .x = 110, .y = 20 }, .{ .x = 50, .y = 80 }, .{});
    try testing.expectEqual(@as(usize, 1), doc.shapes.items.len);
    const s = doc.shapes.items[0];
    try testing.expectEqual(Kind.rect, s.kind);
    try expectRect(.{ .x = 20, .y = 10, .w = 30, .h = 30 }, s);
    try testing.expect(doc.isSelected(s.id));
    try testing.expectEqual(Tool.select, c.tool);
    _ = try doc.undo();
    try testing.expectEqual(@as(usize, 0), doc.shapes.items.len);
}

test "shift-drawing an ellipse keeps it circular toward the drag" {
    var doc = Document.init(testing.allocator);
    defer doc.deinit();
    var c = Canvas{ .tool = .ellipse };
    try drag(&c, &doc, .{ .x = 100, .y = 100 }, .{ .x = 70, .y = 140 }, .{ .shift = true });
    const s = doc.shapes.items[0];
    try testing.expectEqual(Kind.ellipse, s.kind);
    try expectRect(.{ .x = 60, .y = 100, .w = 40, .h = 40 }, s);
}

test "clicking with a shape tool places a default shape centered on the click" {
    var doc = Document.init(testing.allocator);
    defer doc.deinit();
    var c = Canvas{ .tool = .ellipse, .zoom = 0.5 };
    try click(&c, &doc, .{ .x = 100, .y = 100 }, .{});
    try testing.expectEqual(@as(usize, 1), doc.shapes.items.len);
    try expectRect(.{ .x = 150, .y = 150, .w = 100, .h = 100 }, doc.shapes.items[0]);
    // A tiny wobble below the threshold still counts as a click.
    c.tool = .rect;
    try drag(&c, &doc, .{ .x = 10, .y = 10 }, .{ .x = 12, .y = 11 }, .{});
    try testing.expectEqual(@as(usize, 2), doc.shapes.items.len);
    try testing.expectEqual(click_size, doc.shapes.items[1].w);
}

test "text tool places text, opens it for editing and undoes in one step" {
    var doc = Document.init(testing.allocator);
    defer doc.deinit();
    var c = Canvas{ .tool = .text, .pan = .{ .x = 20, .y = 20 } };
    try click(&c, &doc, .{ .x = 50, .y = 60 }, .{});
    const s = doc.shapes.items[0];
    try testing.expectEqual(Kind.text, s.kind);
    try testing.expectEqual(@as(f32, 30), s.x);
    try testing.expectEqual(@as(f32, 40), s.y);
    try testing.expectEqual(@as(?Id, s.id), c.feedback(&doc).edit_text);
    try testing.expectEqual(Tool.select, c.tool);

    c.edit_text = null;
    c.doubleClick(&doc, .{ .x = 60, .y = 70 });
    try testing.expectEqual(@as(?Id, s.id), c.edit_text);

    _ = try doc.undo();
    try testing.expectEqual(@as(usize, 0), doc.shapes.items.len);
}

test "moving the selection: one undo step, only selected shapes, shift locks an axis" {
    var doc = Document.init(testing.allocator);
    defer doc.deinit();
    const a = try doc.addShape(.rect, 0, 0, 50, 50);
    const b = try doc.addShape(.rect, 200, 0, 50, 50);
    var c = Canvas{ .zoom = 2 };
    try drag(&c, &doc, .{ .x = 20, .y = 20 }, .{ .x = 80, .y = 50 }, .{});
    try testing.expect(doc.isSelected(a) and !doc.isSelected(b));
    try expectRect(.{ .x = 30, .y = 15, .w = 50, .h = 50 }, doc.find(a).?.*);
    try expectRect(.{ .x = 200, .y = 0, .w = 50, .h = 50 }, doc.find(b).?.*);

    // Shift held after the press (a shift press would toggle the shape off).
    try c.pointerDown(&doc, .{ .x = 80, .y = 50 }, .left, .{});
    try c.pointerMove(&doc, .{ .x = 95, .y = 60 }, .{ .shift = true });
    try c.pointerUp(&doc, .{ .x = 100, .y = 120 }, .{ .shift = true });
    try expectRect(.{ .x = 30, .y = 50, .w = 50, .h = 50 }, doc.find(a).?.*);

    _ = try doc.undo();
    try expectRect(.{ .x = 30, .y = 15, .w = 50, .h = 50 }, doc.find(a).?.*);
    _ = try doc.undo();
    try expectRect(.{ .x = 0, .y = 0, .w = 50, .h = 50 }, doc.find(a).?.*);
}

test "clicks that change nothing leave no undo step" {
    var doc = Document.init(testing.allocator);
    defer doc.deinit();
    var c = Canvas{ .tool = .rect };
    try drag(&c, &doc, .{ .x = 0, .y = 0 }, .{ .x = 40, .y = 40 }, .{});
    try click(&c, &doc, .{ .x = 20, .y = 20 }, .{}); // select the shape
    try click(&c, &doc, .{ .x = 300, .y = 300 }, .{}); // deselect on empty canvas
    try drag(&c, &doc, .{ .x = 300, .y = 300 }, .{ .x = 250, .y = 250 }, .{}); // empty marquee
    try c.pointerDown(&doc, .{}, .middle, .{});
    try c.pointerUp(&doc, .{ .x = 9, .y = 9 }, .{}); // pan
    _ = try doc.undo(); // undoes the drawing, so nothing else took a checkpoint
    try testing.expectEqual(@as(usize, 0), doc.shapes.items.len);
}

test "the topmost shape wins, and ellipse corners fall through" {
    var doc = Document.init(testing.allocator);
    defer doc.deinit();
    const below = try doc.addShape(.rect, 0, 0, 100, 100);
    const ellipse = try doc.addShape(.ellipse, 0, 0, 100, 100);
    const c = Canvas{};
    try testing.expectEqual(@as(?Id, ellipse), c.shapeAt(&doc, .{ .x = 50, .y = 50 }));
    try testing.expectEqual(@as(?Id, below), c.shapeAt(&doc, .{ .x = 8, .y = 8 }));
    try testing.expectEqual(@as(?Id, null), c.shapeAt(&doc, .{ .x = 150, .y = 50 }));

    // Locked and hidden shapes are skipped, so the shape below is hit.
    doc.find(ellipse).?.locked = true;
    try testing.expectEqual(@as(?Id, below), c.shapeAt(&doc, .{ .x = 50, .y = 50 }));
    doc.find(ellipse).?.locked = false;
    doc.find(ellipse).?.visible = false;
    try testing.expectEqual(@as(?Id, below), c.shapeAt(&doc, .{ .x = 50, .y = 50 }));
}

test "shift-click toggles selection and marquee selects intersecting shapes" {
    var doc = Document.init(testing.allocator);
    defer doc.deinit();
    const a = try doc.addShape(.rect, 0, 0, 20, 20);
    const b = try doc.addShape(.rect, 100, 0, 20, 20);
    const far = try doc.addShape(.rect, 500, 500, 20, 20);
    var c = Canvas{};
    try click(&c, &doc, .{ .x = 10, .y = 10 }, .{});
    try click(&c, &doc, .{ .x = 110, .y = 10 }, .{ .shift = true });
    try testing.expect(doc.isSelected(a) and doc.isSelected(b));
    try click(&c, &doc, .{ .x = 10, .y = 10 }, .{ .shift = true });
    try testing.expect(!doc.isSelected(a) and doc.isSelected(b));

    // Marquee from empty space touching only the corner of a and b.
    try drag(&c, &doc, .{ .x = 60, .y = 60 }, .{ .x = 15, .y = 15 }, .{});
    try testing.expect(doc.isSelected(a) and !doc.isSelected(b) and !doc.isSelected(far));
    try drag(&c, &doc, .{ .x = 60, .y = 60 }, .{ .x = 105, .y = 15 }, .{ .shift = true });
    try testing.expect(doc.isSelected(a) and doc.isSelected(b) and !doc.isSelected(far));
}

test "resizing from handles: anchors, clamping, aspect lock, groups" {
    var doc = Document.init(testing.allocator);
    defer doc.deinit();
    const a = try doc.addShape(.rect, 100, 100, 100, 50);
    var c = Canvas{};
    try click(&c, &doc, .{ .x = 150, .y = 125 }, .{});

    // South-east handle sits at (200,150); drag it by (+40,+10).
    try testing.expectEqual(@as(?Handle, .se), c.handleAt(&doc, .{ .x = 201, .y = 149 }));
    try drag(&c, &doc, .{ .x = 200, .y = 150 }, .{ .x = 240, .y = 160 }, .{});
    try expectRect(.{ .x = 100, .y = 100, .w = 140, .h = 60 }, doc.find(a).?.*);

    // West handle dragged far past the east edge stops at min_size.
    try drag(&c, &doc, .{ .x = 100, .y = 130 }, .{ .x = 400, .y = 0 }, .{});
    try expectRect(.{ .x = 239, .y = 100, .w = 1, .h = 60 }, doc.find(a).?.*);
    _ = try doc.undo();
    try expectRect(.{ .x = 100, .y = 100, .w = 140, .h = 60 }, doc.find(a).?.*);

    // Shift on the north-west corner keeps 140:60 and anchors the south-east corner.
    try drag(&c, &doc, .{ .x = 100, .y = 100 }, .{ .x = 30, .y = 90 }, .{ .shift = true });
    try expectRect(.{ .x = 30, .y = 70, .w = 210, .h = 90 }, doc.find(a).?.*);

    // A group scales as one box.
    _ = try doc.undo();
    const b = try doc.addShape(.rect, 300, 100, 100, 60);
    try doc.addToSelection(a); // b is selected already; the box is now (100,100)..(400,160)
    try drag(&c, &doc, .{ .x = 400, .y = 160 }, .{ .x = 700, .y = 160 }, .{});
    try expectRect(.{ .x = 100, .y = 100, .w = 280, .h = 60 }, doc.find(a).?.*);
    try expectRect(.{ .x = 500, .y = 100, .w = 200, .h = 60 }, doc.find(b).?.*);
}

test "cancel restores the document mid-gesture" {
    var doc = Document.init(testing.allocator);
    defer doc.deinit();
    const a = try doc.addShape(.rect, 0, 0, 50, 50);
    var c = Canvas{};
    try c.pointerDown(&doc, .{ .x = 10, .y = 10 }, .left, .{});
    try c.pointerMove(&doc, .{ .x = 90, .y = 90 }, .{});
    c.cancel(&doc);
    try expectRect(.{ .x = 0, .y = 0, .w = 50, .h = 50 }, doc.find(a).?.*);
    try c.pointerUp(&doc, .{ .x = 120, .y = 120 }, .{}); // stray release after cancel
    try expectRect(.{ .x = 0, .y = 0, .w = 50, .h = 50 }, doc.find(a).?.*);

    c.tool = .rect;
    try c.pointerDown(&doc, .{ .x = 200, .y = 200 }, .left, .{});
    try c.pointerMove(&doc, .{ .x = 260, .y = 260 }, .{});
    c.cancel(&doc);
    try testing.expectEqual(@as(usize, 1), doc.shapes.items.len);
    try testing.expectEqual(Tool.select, c.tool);
}

test "middle drag and space drag pan without touching the document" {
    var doc = Document.init(testing.allocator);
    defer doc.deinit();
    const a = try doc.addShape(.rect, 0, 0, 50, 50);
    doc.clearSelection();
    var c = Canvas{};
    try c.pointerDown(&doc, .{ .x = 10, .y = 10 }, .middle, .{});
    try c.pointerMove(&doc, .{ .x = 40, .y = 25 }, .{});
    try testing.expectEqual(Cursor.grabbing, c.feedback(&doc).cursor);
    try c.pointerUp(&doc, .{ .x = 40, .y = 25 }, .{});
    try testing.expectEqual(Vec2{ .x = 30, .y = 15 }, c.pan);

    try drag(&c, &doc, .{ .x = 40, .y = 40 }, .{ .x = 0, .y = 40 }, .{ .space = true });
    try testing.expectEqual(Vec2{ .x = -10, .y = 15 }, c.pan);
    try expectRect(.{ .x = 0, .y = 0, .w = 50, .h = 50 }, doc.find(a).?.*);
    try testing.expect(!doc.isSelected(a));
}

test "feedback: screen-space selection, fixed-size handles, hover, marquee, cursors" {
    var doc = Document.init(testing.allocator);
    defer doc.deinit();
    const a = try doc.addShape(.rect, 10, 10, 20, 20);
    const b = try doc.addShape(.rect, 100, 10, 20, 20);
    var c = Canvas{ .zoom = 3, .pan = .{ .x = 5, .y = 0 } };
    try click(&c, &doc, c.toScreen(.{ .x = 20, .y = 20 }), .{});
    try c.pointerMove(&doc, c.toScreen(.{ .x = 110, .y = 20 }), .{});
    var f = c.feedback(&doc);
    try expectRect(.{ .x = 35, .y = 30, .w = 60, .h = 60 }, f.selection.?);
    try testing.expect(f.show_handles);
    try expectRect(.{ .x = 91, .y = 86, .w = handle_size, .h = handle_size }, f.handles[@intFromEnum(Handle.se)]);
    try testing.expectEqual(@as(?Id, b), f.hover);
    try testing.expectEqual(Cursor.default, f.cursor);

    try c.pointerMove(&doc, .{ .x = 35, .y = 60 }, .{});
    f = c.feedback(&doc);
    try testing.expectEqual(Cursor.resize_ew, f.cursor);
    try testing.expectEqual(@as(?Id, null), f.hover);

    try c.pointerDown(&doc, .{ .x = 600, .y = 600 }, .left, .{});
    try c.pointerMove(&doc, .{ .x = 500, .y = 550 }, .{});
    f = c.feedback(&doc);
    try expectRect(.{ .x = 500, .y = 550, .w = 100, .h = 50 }, f.marquee.?);
    try testing.expect(!doc.isSelected(a));
    try c.pointerUp(&doc, .{ .x = 500, .y = 550 }, .{});
    try testing.expectEqual(@as(?Rect, null), c.feedback(&doc).marquee);

    c.tool = .rect;
    try testing.expectEqual(Cursor.crosshair, c.feedback(&doc).cursor);
}

test "nudge and delete are single undo steps; zoom to fit frames everything" {
    var doc = Document.init(testing.allocator);
    defer doc.deinit();
    const a = try doc.addShape(.rect, 0, 0, 100, 100);
    _ = try doc.addShape(.ellipse, 300, 100, 100, 100);
    doc.clearSelection();
    var c = Canvas{};
    try c.nudge(&doc, 1, 0); // nothing selected: no-op
    try doc.select(a);
    try c.nudge(&doc, 10, -1);
    try expectRect(.{ .x = 10, .y = -1, .w = 100, .h = 100 }, doc.find(a).?.*);
    try c.deleteSelection(&doc);
    try testing.expectEqual(@as(usize, 1), doc.shapes.items.len);
    _ = try doc.undo();
    try testing.expectEqual(@as(usize, 2), doc.shapes.items.len);
    _ = try doc.undo();
    try expectRect(.{ .x = 0, .y = 0, .w = 100, .h = 100 }, doc.find(a).?.*);

    // Bounds (0,0)..(400,200) in an 880x440 viewport with 40 px margins: zoom 2 capped to 1, centered.
    c.zoomToFit(&doc, .{ .x = 880, .y = 440 });
    try testing.expectEqual(@as(f32, 1), c.zoom);
    try testing.expectEqual(Vec2{ .x = 240, .y = 120 }, c.pan);
    // A small viewport zooms out: (300-80)/400 = 0.55 < (300-80)/200.
    c.zoomToFit(&doc, .{ .x = 300, .y = 300 });
    try testing.expectApproxEqAbs(@as(f32, 0.55), c.zoom, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 150), c.toScreen(.{ .x = 200, .y = 100 }).x, 1e-3);
}

test "cancelling a press that changed nothing keeps the change before it" {
    var doc = Document.init(testing.allocator);
    defer doc.deinit();
    const a = try doc.addShape(.rect, 0, 0, 50, 50);
    var c = Canvas{};
    try c.nudge(&doc, 5, 0);
    const steps = doc.undo_stack.items.len;
    try c.pointerDown(&doc, .{ .x = 20, .y = 20 }, .left, .{}); // on a, not dragged
    c.cancel(&doc);
    try expectRect(.{ .x = 5, .y = 0, .w = 50, .h = 50 }, doc.find(a).?.*);
    try testing.expectEqual(steps, doc.undo_stack.items.len);
}

test "other buttons pressed during a drag neither restart nor pan it" {
    var doc = Document.init(testing.allocator);
    defer doc.deinit();
    const a = try doc.addShape(.rect, 0, 0, 50, 50);
    doc.clearSelection();
    var c = Canvas{};
    try c.pointerDown(&doc, .{ .x = 20, .y = 20 }, .right, .{}); // a context click
    try testing.expect(!doc.isSelected(a));
    try c.pointerUp(&doc, .{ .x = 20, .y = 20 }, .{});

    try c.pointerDown(&doc, .{ .x = 20, .y = 20 }, .left, .{});
    try c.pointerMove(&doc, .{ .x = 40, .y = 20 }, .{});
    try c.pointerDown(&doc, .{ .x = 40, .y = 20 }, .middle, .{});
    try c.pointerMove(&doc, .{ .x = 60, .y = 20 }, .{});
    try c.pointerUp(&doc, .{ .x = 60, .y = 20 }, .{});
    try expectRect(.{ .x = 40, .y = 0, .w = 50, .h = 50 }, doc.find(a).?.*);
    try testing.expectEqual(Vec2{}, c.pan);
    _ = try doc.undo(); // the whole move was one step
    try expectRect(.{ .x = 0, .y = 0, .w = 50, .h = 50 }, doc.find(a).?.*);
}

test "arrow keys and delete wait for a drag; a marquee skips hidden and locked shapes" {
    var doc = Document.init(testing.allocator);
    defer doc.deinit();
    const a = try doc.addShape(.rect, 0, 0, 20, 20);
    const hidden = try doc.addShape(.rect, 40, 0, 20, 20);
    const locked = try doc.addShape(.rect, 80, 0, 20, 20);
    doc.find(hidden).?.visible = false;
    doc.find(locked).?.locked = true;
    doc.clearSelection();
    var c = Canvas{};
    try drag(&c, &doc, .{ .x = 150, .y = 50 }, .{ .x = -10, .y = -10 }, .{});
    try testing.expectEqualSlices(Id, &.{a}, doc.selection.items);

    try c.pointerDown(&doc, .{ .x = 10, .y = 10 }, .left, .{});
    try c.pointerMove(&doc, .{ .x = 20, .y = 10 }, .{});
    try c.nudge(&doc, 0, 100);
    try c.deleteSelection(&doc);
    try c.pointerUp(&doc, .{ .x = 20, .y = 10 }, .{});
    try expectRect(.{ .x = 10, .y = 0, .w = 20, .h = 20 }, doc.find(a).?.*);
    try testing.expectEqual(@as(usize, 3), doc.shapes.items.len);
}

test "shift+wheel scrolls sideways; double-clicking a shape that isn't text edits nothing" {
    var doc = Document.init(testing.allocator);
    defer doc.deinit();
    _ = try doc.addShape(.rect, 0, 0, 50, 50);
    var c = Canvas{};
    c.wheel(.{}, 0, 30, .{ .shift = true });
    try testing.expectEqual(Vec2{ .x = -30, .y = 0 }, c.pan);
    c.pan = .{};
    c.doubleClick(&doc, .{ .x = 20, .y = 20 });
    c.doubleClick(&doc, .{ .x = 300, .y = 300 });
    try testing.expectEqual(@as(?Id, null), c.edit_text);
}

fn distances(m: Measurement) [Measurement.max_guides]f32 {
    var out: [Measurement.max_guides]f32 = @splat(-1);
    var n: usize = 0;
    for (m.items()) |g| if (g.kind == .distance) {
        out[n] = g.value;
        n += 1;
    };
    return out;
}

fn count(m: Measurement, kind: @FieldType(Guide, "kind")) usize {
    var n: usize = 0;
    for (m.items()) |g| n += @intFromBool(g.kind == kind);
    return n;
}

fn expectGuide(g: Guide, a: Vec2, b: Vec2) !void {
    try testing.expectApproxEqAbs(a.x, g.a.x, 1e-3);
    try testing.expectApproxEqAbs(a.y, g.a.y, 1e-3);
    try testing.expectApproxEqAbs(b.x, g.b.x, 1e-3);
    try testing.expectApproxEqAbs(b.y, g.b.y, 1e-3);
}

test "measure: gaps between facing edges, through the span both boxes share" {
    // Other to the right, sharing y 20..50: one gap of 30 at y 35.
    var m = measure(.{ .w = 100, .h = 50 }, .{ .x = 130, .y = 20, .w = 40, .h = 100 });
    try testing.expectEqual(@as(usize, 1), m.len);
    try testing.expectEqual(@as(f32, 30), m.items()[0].value);
    try expectGuide(m.items()[0], .{ .x = 100, .y = 35 }, .{ .x = 130, .y = 35 });
    try testing.expectEqual(@as(?Rect, null), m.overlap);

    // Other above, sharing x 10..40: the gap runs from the selection's top up.
    m = measure(.{ .x = 0, .y = 200, .w = 40, .h = 10 }, .{ .x = 10, .y = 0, .w = 90, .h = 57.5 });
    try testing.expectEqual(@as(usize, 1), m.len);
    try testing.expectEqual(@as(f32, 142.5), m.items()[0].value);
    try expectGuide(m.items()[0], .{ .x = 25, .y = 200 }, .{ .x = 25, .y = 57.5 });

    // Diagonal: both gaps from the selection's center, each carried over
    // to the edge it measures to by a dashed extension.
    m = measure(.{ .w = 10, .h = 10 }, .{ .x = 40, .y = 70, .w = 20, .h = 20 });
    try testing.expectEqual(@as(usize, 4), m.len);
    try testing.expectEqual(@as(usize, 2), count(m, .extension));
    try expectGuide(m.items()[0], .{ .x = 10, .y = 5 }, .{ .x = 40, .y = 5 });
    try expectGuide(m.items()[1], .{ .x = 40, .y = 5 }, .{ .x = 40, .y = 70 });
    try expectGuide(m.items()[2], .{ .x = 5, .y = 10 }, .{ .x = 5, .y = 70 });
    try expectGuide(m.items()[3], .{ .x = 5, .y = 70 }, .{ .x = 40, .y = 70 });
    try testing.expectEqualSlices(f32, &.{ 30, 60, -1 }, distances(m)[0..3]);
}

test "measure: lined-up and touching edges are alignments, never a zero gap" {
    // Same top, middle and bottom, 30 apart: three level alignments across both.
    var m = measure(.{ .w = 50, .h = 50 }, .{ .x = 80, .y = 0, .w = 20, .h = 50 });
    try testing.expectEqualSlices(f32, &.{ 30, -1 }, distances(m)[0..2]);
    try testing.expectEqual(@as(usize, 3), count(m, .alignment));
    try expectGuide(m.items()[1], .{ .x = 0, .y = 0 }, .{ .x = 100, .y = 0 });

    // Touching side by side: the shared edge, no distance.
    m = measure(.{ .w = 50, .h = 50 }, .{ .x = 50, .y = 10, .w = 20, .h = 20 });
    try testing.expectEqual(@as(usize, 1), m.len);
    try testing.expectEqual(.alignment, m.items()[0].kind);
    try expectGuide(m.items()[0], .{ .x = 50, .y = 0 }, .{ .x = 50, .y = 50 });
    try testing.expectEqual(@as(?Rect, null), m.overlap);

    // Left edges line up but the centers don't: only the left edge, not
    // the selection's center against the other's edge.
    m = measure(.{ .x = 160, .y = 240, .w = 520, .h = 84 }, .{ .x = 160, .y = 460, .w = 220, .h = 64 });
    try testing.expectEqualSlices(f32, &.{ 136, -1 }, distances(m)[0..2]);
    try testing.expectEqual(@as(usize, 1), count(m, .alignment));
    try expectGuide(m.items()[1], .{ .x = 160, .y = 240 }, .{ .x = 160, .y = 524 });
}

test "measure: nested boxes show insets, overlapping boxes their shared area" {
    // Selection inside the other, and the other way round: the inner box's
    // insets left, right, top, bottom along its center lines.
    for ([_][2]Rect{
        .{ .{ .x = 10, .y = 20, .w = 30, .h = 40 }, .{ .w = 100, .h = 100 } },
        .{ .{ .w = 100, .h = 100 }, .{ .x = 10, .y = 20, .w = 30, .h = 40 } },
    }) |pair| {
        const m = measure(pair[0], pair[1]);
        try testing.expectEqualSlices(f32, &.{ 10, 60, 20, 40, -1 }, distances(m)[0..5]);
        try expectGuide(m.items()[0], .{ .x = 0, .y = 40 }, .{ .x = 10, .y = 40 });
        try expectGuide(m.items()[3], .{ .x = 25, .y = 60 }, .{ .x = 25, .y = 100 });
        try testing.expectEqual(@as(?Rect, null), m.overlap);
    }

    // A label flush with its button's sides: those sides align, no zero.
    var m = measure(.{ .x = 160, .y = 460, .w = 220, .h = 64 }, .{ .x = 160, .y = 480, .w = 220, .h = 24 });
    try testing.expectEqualSlices(f32, &.{ 20, 20, -1 }, distances(m)[0..3]);
    try testing.expectEqual(@as(usize, 2), count(m, .alignment));
    try expectGuide(m.items()[0], .{ .x = 160, .y = 460 }, .{ .x = 160, .y = 524 });

    // Overlapping: the shared area and no gaps.
    m = measure(.{ .w = 50, .h = 50 }, .{ .x = 30, .y = 40, .w = 50, .h = 50 });
    try testing.expectEqual(@as(usize, 0), m.len);
    try expectRect(.{ .x = 30, .y = 40, .w = 20, .h = 10 }, m.overlap.?);
}

test "distance labels round to two decimals without trailing zeros" {
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("30", formatDistance(&buf, 30));
    try testing.expectEqualStrings("12.5", formatDistance(&buf, 12.5));
    try testing.expectEqualStrings("0.33", formatDistance(&buf, 1.0 / 3.0));
    try testing.expectEqualStrings("100", formatDistance(&buf, 100.004));
}

test "feedback measures from the selection to the hovered shape, in design units on screen" {
    var doc = Document.init(testing.allocator);
    defer doc.deinit();
    const a = try doc.addShape(.rect, 0, 0, 40, 40);
    _ = try doc.addShape(.rect, 100, 10, 40, 20);
    doc.clearSelection();
    var c = Canvas{ .zoom = 2, .pan = .{ .x = 10, .y = 5 } };

    // Hovering with nothing selected measures nothing.
    try c.pointerMove(&doc, c.toScreen(.{ .x = 120, .y = 20 }), .{});
    try testing.expect(!c.feedback(&doc).measure.shown());

    try doc.select(a);
    var f = c.feedback(&doc);
    // The gap, and the centers lined up at y 20.
    try testing.expectEqual(@as(usize, 2), f.measure.len);
    const g = f.measure.items()[0];
    try testing.expectEqual(@as(f32, 60), g.value); // document units, not 120 pixels
    try expectGuide(g, c.toScreen(.{ .x = 40, .y = 20 }), c.toScreen(.{ .x = 100, .y = 20 }));

    // Off the shape, or dragging the selection: no guides.
    try c.pointerMove(&doc, c.toScreen(.{ .x = 70, .y = 70 }), .{});
    try testing.expect(!c.feedback(&doc).measure.shown());
    try c.pointerDown(&doc, c.toScreen(.{ .x = 20, .y = 20 }), .left, .{});
    try c.pointerMove(&doc, c.toScreen(.{ .x = 120, .y = 20 }), .{});
    f = c.feedback(&doc);
    try testing.expect(!f.measure.shown());
    try c.pointerUp(&doc, c.toScreen(.{ .x = 120, .y = 20 }), .{});
}
