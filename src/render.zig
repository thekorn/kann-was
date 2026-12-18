//! Paints the design canvas into the NanoUI box the editor gives it: the
//! workspace backdrop, the artboard, every visible shape bottom to top, and
//! the selection overlay on top.
//!
//! Positions come from canvas.zig's transform, `screen = doc * zoom + pan`,
//! in points from the box's top left, so pointer positions in that box and
//! what is painted agree. Box edges and line widths land on whole device
//! pixels, which keeps the artboard, rectangles, outlines and handles sharp
//! at every zoom.
//!
//! NanoUI's `ui.canvas` draws shapes but not text, so the picture is a
//! stack of layers in document order: shapes go into a canvas layer, each
//! text shape is an absolutely placed `ui.text`, and a shape after a text
//! shape starts a new canvas layer above it.
const std = @import("std");
const ui = @import("nanoui").ui;
const document = @import("document.zig");
const canvas = @import("canvas.zig");
const theme = @import("theme.zig");

pub const Theme = struct {
    backdrop: ui.Color = theme.canvas_bg,
    accent: ui.Color = theme.accent,
    handle_fill: ui.Color = .hex(0xFFFFFF),
    artboard_shadow: ui.Color = .{ .a = 0.1 },
    /// Outline of an artboard with no background.
    artboard_edge: ui.Color = theme.border,
    /// Text with no fill of its own.
    text: ui.Color = .hex(0x111111),
    /// Distance guides and their labels.
    measure: ui.Color = .hex(0xE5484D),
};

/// Distance labels keep this size on screen at every zoom.
const label_size = 11;

/// Text smaller than this on screen, in points, is left out: it would be
/// an unreadable smudge.
const min_text_size = 1;

/// Space between text lines as a multiple of font size, as in SVG export.
const line_height = 1.2;

/// Paints `doc` as `view` shows it, with the hover, selection, handles and
/// marquee from `fb`. Fills its parent; wrap it in whatever takes the
/// pointer. The text shape in `fb.edit_text` is left out, for the editor's
/// text field to sit in its place.
pub fn paint(c: *ui.Context, doc: *const document.Document, view: *const canvas.Canvas, fb: canvas.Feedback, th: Theme) void {
    const root = ui.div(c).sizeFull().clip().bg(th.backdrop).gradient(theme.canvas_bottom);
    defer root.end();
    var p: Painter = .{ .c = c, .view = view, .px = 1 / c.scale };

    p.artboard(doc, th);
    for (doc.shapes.items) |*s| {
        if (!s.visible) continue;
        switch (s.kind) {
            .rect => p.rectShape(s),
            .ellipse => p.ellipseShape(s),
            .text => if (fb.edit_text != s.id) p.textShape(s, th),
        }
    }
    p.overlay(doc, fb, th);
}

const transparent: ui.Color = .{ .a = 0 };

/// The vertex type of `ui.Canvas`, for the quads it has no call for: a box
/// with an inside border, and a blurred shadow.
const Instance = @typeInfo(@FieldType(@FieldType(ui.Canvas, "shapes"), "items")).pointer.child;
/// `gpu.Kind.shadow`, which NanoUI doesn't export.
const shadow_kind: f32 = 2;

const Painter = struct {
    c: *ui.Context,
    view: *const canvas.Canvas,
    /// One device pixel, in points.
    px: f32,
    /// The layer shapes go into. Null after a text shape, so the next shape
    /// starts a layer above that text.
    cv: ?*ui.Canvas = null,

    fn layer(p: *Painter) *ui.Canvas {
        if (p.cv) |cv| return cv;
        const cv = ui.canvas(p.c, .{ .absolute = true, .width = .fill, .height = .fill });
        p.cv = cv;
        return cv;
    }

    fn snap(p: *const Painter, v: f32) f32 {
        return @round(v / p.px) * p.px;
    }

    /// `r` with its edges on device pixels, at least one pixel each way.
    fn snapRect(p: *const Painter, r: ui.Rect) ui.Rect {
        const x0 = p.snap(r.x);
        const y0 = p.snap(r.y);
        const x1 = @max(p.snap(r.x + r.w), x0 + p.px);
        const y1 = @max(p.snap(r.y + r.h), y0 + p.px);
        return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
    }

    /// A line `w` points wide, in whole device pixels and at least one, so
    /// a hairline stays visible when zoomed out.
    fn snapWidth(p: *const Painter, w: f32) f32 {
        return @max(1, @round(w / p.px)) * p.px;
    }

    /// A screen box, its corner at the top left.
    fn upright(r: canvas.Rect) ui.Rect {
        return .{ .x = @min(r.x, r.x + r.w), .y = @min(r.y, r.y + r.h), .w = @abs(r.w), .h = @abs(r.h) };
    }

    /// A shape's box on screen, snapped to device pixels.
    fn box(p: *const Painter, s: *const document.Shape) ui.Rect {
        return p.snapRect(upright(p.view.rectToScreen(.{ .x = s.x, .y = s.y, .w = s.w, .h = s.h })));
    }

    fn artboard(p: *Painter, doc: *const document.Document, th: Theme) void {
        const r = p.snapRect(upright(p.view.rectToScreen(.{ .w = doc.width, .h = doc.height })));
        const cv = p.layer();
        const bg = doc.background orelse return quad(cv, r, transparent, th.artboard_edge, p.snapWidth(1), 0);
        add(cv, .{
            .rect = .{ r.x, r.y + 2, r.w, r.h },
            .color = rgba(th.artboard_shadow),
            .border_width = 8,
            .kind = shadow_kind,
        });
        quad(cv, r, color(bg, 1), transparent, 0, 0);
    }

    /// The stroke width of `s` on screen, 0 for none, at most half of `r`.
    fn strokeWidth(p: *const Painter, s: *const document.Shape, r: ui.Rect) f32 {
        if (s.stroke == null or s.stroke_width <= 0) return 0;
        return @min(p.snapWidth(s.stroke_width * p.view.zoom), @min(r.w, r.h) / 2);
    }

    fn rectShape(p: *Painter, s: *const document.Shape) void {
        const r = p.box(s);
        const fill = color(s.fill, s.opacity);
        const bw = p.strokeWidth(s, r);
        if (fill.a == 0 and bw == 0) return;
        const radius = @min(s.corner_radius * p.view.zoom, @min(r.w, r.h) / 2);
        quad(p.layer(), r, fill, color(s.stroke, s.opacity), bw, radius);
    }

    fn ellipseShape(p: *Painter, s: *const document.Shape) void {
        const r = p.box(s);
        const fill = color(s.fill, s.opacity);
        const bw = p.strokeWidth(s, r);
        if (fill.a == 0 and bw == 0) return;
        p.ellipse(r, fill, color(s.stroke, s.opacity), bw);
    }

    /// An ellipse filling `r`, its stroke inside it as a rectangle's is.
    fn ellipse(p: *Painter, r: ui.Rect, fill: ui.Color, stroke: ui.Color, bw: f32) void {
        const cv = p.layer();
        // Snapping opposite edges can make a circle one pixel wider than tall.
        if (@abs(r.w - r.h) <= p.px) return quad(cv, r, fill, stroke, bw, @min(r.w, r.h) / 2);

        const center: ui.Point = .{ .x = r.x + r.w / 2, .y = r.y + r.h / 2 };
        const rx = r.w / 2;
        const ry = r.h / 2;
        // A point about every 2 points along the outline.
        const around = 2 * std.math.pi * @sqrt((rx * rx + ry * ry) / 2);
        const count: usize = @intFromFloat(std.math.clamp(@ceil(around / 2), 24, 720));
        const pts = p.c.alloc().alloc(ui.Point, count + 1) catch return;
        if (fill.a > 0) {
            outline(pts, center, rx, ry);
            // A fan from the center, only the outer edges smoothed (2: the
            // second corner to the third), so the slices meet without seams.
            for (pts[0..count], pts[1..]) |a, b| cv.triangle(center, a, b, fill, 2);
        }
        if (bw > 0) {
            outline(pts, center, rx - bw / 2, ry - bw / 2);
            cv.polyline(pts, .{ .width = bw, .color = stroke });
        }
    }

    fn textShape(p: *Painter, s: *const document.Shape, th: Theme) void {
        const size = s.font_size * p.view.zoom;
        if (size < min_text_size or s.text.len == 0) return;
        const r = upright(p.view.rectToScreen(.{ .x = s.x, .y = s.y, .w = s.w, .h = s.h }));
        p.cv = null;
        // As SVG export lays it out: no wrapping, a line per `\n`, lines
        // `line_height` × size apart from the box's top, each anchored at
        // the left, middle or right of the box.
        const style: ui.TextStyle = .{
            .size = size,
            .color = if (s.fill) |f| color(f, s.opacity) else th.text.alpha(th.text.a * s.opacity),
            .line_height = size * line_height,
        };
        const anchor = switch (s.text_align) {
            .left => r.x,
            .center => r.x + r.w / 2,
            .right => r.x + r.w,
        };
        var lines = std.mem.splitScalar(u8, s.text, '\n');
        var y = r.y;
        while (lines.next()) |raw| : (y += style.line_height) {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (line.len == 0) continue;
            const w = ui.measureText(p.c, line, style, null).w;
            const x = switch (s.text_align) {
                .left => anchor,
                .center => anchor - w / 2,
                .right => anchor - w,
            };
            const holder = ui.div(p.c).absolute().offset(p.snap(x), p.snap(y));
            defer holder.end();
            ui.text(p.c, line, style);
        }
    }

    fn overlay(p: *Painter, doc: *const document.Document, fb: canvas.Feedback, th: Theme) void {
        p.cv = null;
        const cv = p.layer();
        const hair = p.snapWidth(1);
        if (fb.hover) |id| if (doc.indexOf(id)) |i| {
            const s = &doc.shapes.items[i];
            const r = p.box(s);
            const w = @min(p.snapWidth(1.5), @min(r.w, r.h) / 2);
            switch (s.kind) {
                .ellipse => p.ellipse(r, transparent, th.accent, w),
                .rect => quad(cv, r, transparent, th.accent, w, @min(s.corner_radius * p.view.zoom, @min(r.w, r.h) / 2)),
                .text => quad(cv, r, transparent, th.accent, w, 0),
            }
        };
        if (fb.marquee) |m| quad(cv, p.snapRect(upright(m)), th.accent.alpha(0.12), th.accent, hair, 0);
        if (fb.selection) |s| quad(cv, p.snapRect(upright(s)), transparent, th.accent, hair, 0);
        if (fb.show_handles) for (fb.handles) |h| {
            quad(cv, p.snapRect(upright(h)), th.handle_fill, th.accent, hair, h.w / 2);
        };
        p.measurement(cv, fb.measure, th);
    }

    /// The guides between the selection and the hovered shape: overlaps
    /// shaded, alignments as faint lines, extensions dashed, and distances
    /// as solid lines with end ticks and a label in document units.
    fn measurement(p: *Painter, cv: *ui.Canvas, m: canvas.Measurement, th: Theme) void {
        if (m.overlap) |o| quad(cv, p.snapRect(upright(o)), th.measure.alpha(0.14), th.measure, p.snapWidth(1), 0);
        for (m.items()) |g| switch (g.kind) {
            .alignment => p.guideLine(cv, g.a, g.b, th.measure.alpha(0.55)),
            .extension => {
                const len = @abs(g.b.x - g.a.x) + @abs(g.b.y - g.a.y);
                const dir = g.b.sub(g.a).scale(1 / @max(len, 1e-6));
                var t: f32 = 0;
                while (t < len) : (t += 7) {
                    p.guideLine(cv, g.a.add(dir.scale(t)), g.a.add(dir.scale(@min(t + 4, len))), th.measure);
                }
            },
            .distance => {
                p.guideLine(cv, g.a, g.b, th.measure);
                // Ticks across both ends.
                const across: canvas.Vec2 = if (@abs(g.b.x - g.a.x) >= @abs(g.b.y - g.a.y)) .{ .y = 4 } else .{ .x = 4 };
                for ([_]canvas.Vec2{ g.a, g.b }) |end| p.guideLine(cv, end.sub(across), end.add(across), th.measure);
            },
        };
        // Labels are text, so they go above the lines' canvas layer.
        p.cv = null;
        for (m.items()) |g| if (g.kind == .distance) {
            var buf: [32]u8 = undefined;
            const label = p.c.print("{s}", .{canvas.formatDistance(&buf, g.value)});
            const style: ui.TextStyle = .{ .size = label_size, .weight = .medium, .color = .white };
            const size = ui.measureText(p.c, label, style, null);
            const pad_x = 4;
            const pad_y = 2;
            const mid = g.a.add(g.b).scale(0.5);
            const pill = ui.div(p.c).absolute()
                .offset(p.snap(mid.x - size.w / 2 - pad_x), p.snap(mid.y - size.h / 2 - pad_y))
                .px(pad_x).py(pad_y).rounded(4).bg(th.measure);
            defer pill.end();
            ui.text(p.c, label, style);
        };
    }

    /// An upright or level line from `a` to `b`, one device pixel wide.
    fn guideLine(p: *const Painter, cv: *ui.Canvas, a: canvas.Vec2, b: canvas.Vec2, col: ui.Color) void {
        const w = p.snapWidth(1);
        const r: ui.Rect = if (@abs(b.x - a.x) >= @abs(b.y - a.y))
            .{ .x = @min(a.x, b.x), .y = a.y - w / 2, .w = @abs(b.x - a.x), .h = w }
        else
            .{ .x = a.x - w / 2, .y = @min(a.y, b.y), .w = w, .h = @abs(b.y - a.y) };
        quad(cv, p.snapRect(r), col, transparent, 0, 0);
    }
};

/// `count + 1` points round an ellipse into `pts`, the last the first again.
fn outline(pts: []ui.Point, center: ui.Point, rx: f32, ry: f32) void {
    const count = pts.len - 1;
    for (pts, 0..) |*pt, i| {
        const t = 2 * std.math.pi * @as(f32, @floatFromInt(i % count)) / @as(f32, @floatFromInt(count));
        pt.* = .{ .x = center.x + rx * @cos(t), .y = center.y + ry * @sin(t) };
    }
}

fn add(cv: *ui.Canvas, i: Instance) void {
    cv.shapes.append(cv.c.alloc(), i) catch {};
}

/// A box filled with `fill`, a border `bw` wide inside its edge, its
/// corners circular arcs `radius` wide as in SVG and CSS.
fn quad(cv: *ui.Canvas, r: ui.Rect, fill: ui.Color, border: ui.Color, bw: f32, radius: f32) void {
    add(cv, .{
        .rect = .{ r.x, r.y, r.w, r.h },
        .color = rgba(fill),
        .border_color = rgba(if (bw > 0) border else transparent),
        .border_width = bw,
        // NanoUI draws a positive radius as a continuous (squircle) corner.
        .radius = -radius,
    });
}

fn rgba(c: ui.Color) [4]f32 {
    return .{ c.r, c.g, c.b, c.a };
}

/// A document color as NanoUI's, its alpha times `opacity`; transparent
/// for none.
fn color(col: ?document.Color, opacity: f32) ui.Color {
    const v = col orelse return transparent;
    return .{
        .r = @as(f32, @floatFromInt(v.r)) / 255,
        .g = @as(f32, @floatFromInt(v.g)) / 255,
        .b = @as(f32, @floatFromInt(v.b)) / 255,
        .a = @as(f32, @floatFromInt(v.a)) / 255 * std.math.clamp(opacity, 0, 1),
    };
}

// ---- tests ---------------------------------------------------------------

const testing = std.testing;

const Scene = struct {
    doc: *document.Document,
    cam: canvas.Canvas,
    pub fn view(s: *Scene, c: *ui.Context) void {
        paint(c, s.doc, &s.cam, s.cam.feedback(s.doc), .{});
    }
};

/// The BGRA pixel under the point `x`, `y`.
fn pixel(px: anytype, scale: f32, x: f32, y: f32) [4]u8 {
    const ix: usize = @intFromFloat(x * scale);
    const iy: usize = @intFromFloat(y * scale);
    return px.bytes[(iy * px.width + ix) * 4 ..][0..4].*;
}

fn near(got: [4]u8, rgb: u24) bool {
    const want = [3]u8{ @truncate(rgb), @truncate(rgb >> 8), @truncate(rgb >> 16) };
    for (0..3) |i| if (@abs(@as(i16, got[i]) - want[i]) > 6) return false;
    return true;
}

test "shapes land on device pixels at a fractional zoom and pan, with handles in the accent" {
    const gpa = testing.allocator;
    var doc = document.Document.init(gpa);
    defer doc.deinit();
    doc.width = 400;
    doc.height = 300;
    doc.background = .hex(0xFFFFFF);
    _ = try doc.insert(.{ .id = 0, .kind = .rect, .name = "", .x = 10, .y = 10, .w = 40, .h = 30, .fill = .hex(0xFF0000) });
    const oval = try doc.insert(.{ .id = 0, .kind = .ellipse, .name = "", .x = 70, .y = 10, .w = 40, .h = 20, .fill = .hex(0x0000FF) });
    _ = try doc.insert(.{ .id = 0, .kind = .rect, .name = "", .x = 10, .y = 60, .w = 40, .h = 30, .fill = .hex(0x00FF00), .visible = false });
    try doc.select(oval);

    // Rect on screen: x 35.3 to 95.3, y 25.7 to 70.7; at 2x its edges snap
    // to 35.5 and 95.5, so device column 70 is all artboard, 71 all red.
    var s: Scene = .{ .doc = &doc, .cam = .{ .zoom = 1.5, .pan = .{ .x = 20.3, .y = 10.7 } } };
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, Scene.view), .{ .width = 240, .height = 160 });
    defer t.deinit();
    t.settle(0.1);
    const shot = try t.render(gpa);
    defer shot.deinit(gpa);
    const sc = t.scale;

    try testing.expect(near(pixel(shot, sc, 10, 5), 0xF6F6F6)); // backdrop
    // Rows clear of the top and bottom edges (25.5 and 70.5), whose corner
    // pixels are antialiased.
    for ([_]f32{ 30, 50, 69 }) |y| {
        try testing.expect(near(pixel(shot, sc, 35.0, y), 0xFFFFFF));
        try testing.expect(near(pixel(shot, sc, 35.5, y), 0xFF0000));
        try testing.expect(near(pixel(shot, sc, 95.0, y), 0xFF0000));
        try testing.expect(near(pixel(shot, sc, 95.5, y), 0xFFFFFF));
    }
    // Ellipse on screen: 125.3, 25.7, 60 by 30. Filled at its center, not in
    // its box's corner, clear of the corner handle.
    try testing.expect(near(pixel(shot, sc, 155.5, 40.5), 0x0000FF));
    try testing.expect(near(pixel(shot, sc, 132, 28), 0xFFFFFF));
    // The hidden rect isn't painted.
    try testing.expect(near(pixel(shot, sc, 60, 120), 0xFFFFFF));
    // The left handle's outer edge (121.5) is accent, its inside white.
    try testing.expect(near(pixel(shot, sc, 121.5, 40.5), 0x3B82F6));
    try testing.expect(near(pixel(shot, sc, 125, 40.5), 0xFFFFFF));
}

test "text keeps to one line per newline, anchored in its box, as SVG export lays it out" {
    const gpa = testing.allocator;
    var doc = document.Document.init(gpa);
    defer doc.deinit();
    // Far wider than its 20-wide box: centered on x 30, not wrapped.
    _ = try doc.insert(.{ .id = 0, .kind = .text, .name = "", .x = 20, .y = 10, .w = 20, .h = 24, .text = "Design anything.", .font_size = 20, .text_align = .center });
    // Right aligned at x 200, the second line 1.2 × 10 below the first.
    _ = try doc.insert(.{ .id = 0, .kind = .text, .name = "", .x = 100, .y = 60, .w = 100, .h = 30, .text = "first\r\nsecond", .font_size = 10, .text_align = .right });

    var s: Scene = .{ .doc = &doc, .cam = .{} };
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, Scene.view), .{ .width = 240, .height = 120 });
    defer t.deinit();
    t.settle(0.1);

    const title = t.findText("Design anything.").?;
    try testing.expect(title.w > 100);
    try testing.expect(title.h < 30);
    try testing.expectApproxEqAbs(@as(f32, 30), title.x + title.w / 2, 1);

    const first = t.findText("first").?;
    const second = t.findText("second").?;
    try testing.expectApproxEqAbs(@as(f32, 200), first.x + first.w, 1);
    try testing.expectApproxEqAbs(@as(f32, 200), second.x + second.w, 1);
    try testing.expectApproxEqAbs(@as(f32, 12), second.y - first.y, 0.6);
}
