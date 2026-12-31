//! SVG export of a whole document: a standalone SVG 1.1 file sized to the
//! artboard, with every visible shape in paint order (bottom first).
//!
//! Mapping from the document model:
//! - Colors become `#rrggbb`; alpha below 255 becomes fill-opacity or
//!   stroke-opacity. A null fill becomes `fill="none"` (SVG defaults to
//!   black), and a stroke is written only when it has a color and a width.
//! - Shape opacity below 1 becomes `opacity`. Hidden shapes are skipped,
//!   and so is everything in a hidden frame.
//! - The stroke of a frame or ellipse lies inside its edge, as the canvas
//!   draws it; SVG centers strokes, so its outline is drawn half a stroke in.
//! - Corner radius is clamped to half the shorter side, as SVG does for rx.
//! - Text hangs from the top of its bounds (dominant-baseline
//!   text-before-edge), is anchored at the left, center or right of `w`,
//!   keeps repeated spaces, and starts a new line at its line height ×
//!   font size for every '\n'. Its font family comes first in `font-family`, ahead of
//!   the editor's fallbacks.
//! - Vectors become `path`s at absolute coordinates, images `image`s
//!   embedding their `data:` URL, cut to rounded corners by a `clipPath`.
//! - Frames that clip wrap their descendants in a group with a
//!   `clipPath`.
//! - A shadow is the whole shape in the shadow's color, moved, blurred by an
//!   `feGaussianBlur` and drawn under the shape: it shows through a fill that
//!   lets it, as on the canvas, where `feDropShadow` would fade with the fill.
//! - A frame's backdrop blur draws what lies under it again, blurred by an
//!   `feGaussianBlur` and cut to the frame, before the frame; where the
//!   frame fades, a mask fades the blur too.
//! - A fill that fades is a `linearGradient` of its color, masked by a
//!   second one when it fades both across and down; its stroke is a
//!   separate element above it, so it doesn't fade.

const std = @import("std");
const document = @import("document.zig");
const path = @import("path.zig");
const text_layout = @import("text_layout.zig");
const gradient = @import("gradient.zig");
const canvas = @import("canvas.zig");
const Document = document.Document;
const Shape = document.Shape;
const Color = document.Color;
const Clip = Document.Clip;
const Writer = std.Io.Writer;
const Allocator = std.mem.Allocator;

pub const font_family = "Inter, Helvetica, Arial, sans-serif";
/// The attributes of a stroke whose ends and corners are round.
pub const round_stroke = " stroke-linecap=\"round\" stroke-linejoin=\"round\"";

/// What is known of the fonts text is drawn in.
pub const Fonts = struct {
    /// The width of `text` in text shape `s`, which breaks its lines.
    width: *const fn (s: *const Shape, text: []const u8, strong: bool) f32,
    /// How far below the top of a line of `s` its baseline is. Without it
    /// text hangs from the top of its glyphs, which Safari ignores in spans.
    baseline: ?*const fn (s: *const Shape) f32 = null,
};

/// Writes `doc` as a standalone SVG document. No font is at hand here, so
/// wrapped lines break where estimated widths say.
pub fn write(gpa: Allocator, w: *Writer, doc: *const Document) (Writer.Error || Allocator.Error)!void {
    return writeView(gpa, w, doc, .{ .x = 0, .y = 0, .w = doc.width, .h = doc.height }, 1, .{ .width = text_layout.estimate });
}

/// Writes what `view` shows of `doc`, `scale` pixels a design unit.
pub fn writeView(gpa: Allocator, w: *Writer, doc: *const Document, view: canvas.Rect, scale: f32, fonts: Fonts) (Writer.Error || Allocator.Error)!void {
    const clips = try doc.clips(gpa);
    defer gpa.free(clips);
    const shown = try doc.shown(gpa);
    defer gpa.free(shown);
    try w.writeAll("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"");
    try writeNum(w, view.w * scale);
    try w.writeAll("\" height=\"");
    try writeNum(w, view.h * scale);
    try w.writeAll("\" viewBox=\"");
    for ([_]f32{ view.x, view.y, view.w, view.h }, 0..) |v, i| {
        if (i > 0) try w.writeAll(" ");
        try writeNum(w, v);
    }
    try w.writeAll("\">\n");
    var defs: usize = 0;
    try writeScene(gpa, w, doc, clips, shown, doc.shapes.items.len, &defs, fonts);
    try w.writeAll("</svg>\n");
}

/// The background and the shapes below index `end`, in paint order.
fn writeScene(gpa: Allocator, w: *Writer, doc: *const Document, clips: []const ?Clip, shown: []const bool, end: usize, defs: *usize, fonts: Fonts) (Writer.Error || Allocator.Error)!void {
    if (doc.background) |bg| {
        try w.writeAll("<rect width=\"100%\" height=\"100%\"");
        try writePaint(w, "fill", bg);
        try w.writeAll("/>\n");
    }
    // The clip of the open group, if one is open.
    var open: ?Clip = null;
    for (doc.shapes.items[0..end], clips[0..end], shown[0..end], 0..) |s, clip, show, i| {
        if (!show) continue;
        if (!std.meta.eql(open, clip)) {
            if (open != null) try w.writeAll("</g>\n");
            open = clip;
            if (clip) |c| {
                defs.* += 1;
                try w.print("<clipPath id=\"clip-{d}\">", .{defs.*});
                try writeRect(w, c.x, c.y, c.w, c.h, c.radius);
                try w.print("/></clipPath>\n<g clip-path=\"url(#clip-{d})\">\n", .{defs.*});
            }
        }
        if (s.backdrop_blur > 0 and s.kind == .rect) {
            // What lies under the frame, drawn again blurred and cut to
            // it, as CSS's backdrop-filter shows it.
            defs.* += 1;
            const id = defs.*;
            try w.print("<clipPath id=\"backdrop-{d}-clip\">", .{id});
            try writeRect(w, s.x, s.y, s.w, s.h, s.corner_radius);
            try w.print("/></clipPath>\n<filter id=\"backdrop-{d}\" filterUnits=\"userSpaceOnUse\"", .{id});
            try writeAttr(w, "x", s.x - 3 * s.backdrop_blur);
            try writeAttr(w, "y", s.y - 3 * s.backdrop_blur);
            try writeAttr(w, "width", s.w + 6 * s.backdrop_blur);
            try writeAttr(w, "height", s.h + 6 * s.backdrop_blur);
            try w.writeAll("><feGaussianBlur");
            try writeAttr(w, "stdDeviation", s.backdrop_blur);
            try w.writeAll(" edgeMode=\"duplicate\"/></filter>\n");
            // A frame that fades fades its blur too, as a CSS mask-image does.
            const vertical = s.fade_top > 0 or s.fade_bottom > 0;
            const across = s.fade_left > 0 or s.fade_right > 0;
            if (vertical) try writeFadeMask(w, s, id, true, "-blur");
            if (across) try writeFadeMask(w, s, id, false, "-blur-x");
            try w.print("<g clip-path=\"url(#backdrop-{d}-clip)\"", .{id});
            if (vertical) try w.print(" mask=\"url(#fade-{d}-blur-mask)\"", .{id});
            try w.writeAll(">");
            if (across) try w.print("<g mask=\"url(#fade-{d}-blur-x-mask)\">", .{id});
            try w.print("<g filter=\"url(#backdrop-{d})\">\n", .{id});
            try writeScene(gpa, w, doc, clips, shown, i, defs, fonts);
            try w.writeAll(if (across) "</g></g></g>\n" else "</g></g>\n");
        }
        try writeShape(gpa, w, doc, s, defs, fonts);
    }
    if (open != null) try w.writeAll("</g>\n");
}

/// Returns `doc` as an SVG document owned by the caller.
pub fn allocPrint(gpa: std.mem.Allocator, doc: *const Document) std.mem.Allocator.Error![]u8 {
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    write(gpa, &out.writer, doc) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// `box` grown to hold everything `doc`'s shown shapes draw, with room to
/// spare, as `render.zig`'s `extent` measures it with the canvas's fonts.
pub fn extent(a: Allocator, doc: *const Document, box: canvas.Rect, fonts: Fonts) Allocator.Error!canvas.Rect {
    const clips = try doc.clips(a);
    const shown = try doc.shown(a);
    var x0, var y0, var x1, var y1 = .{ box.x, box.y, box.x + box.w, box.y + box.h };
    for (doc.shapes.items, clips, shown) |*s, clip, shows| {
        if (!shows) continue;
        var l, var t, var r, var b = .{ s.x, s.y, s.x + s.w, s.y + s.h };
        if (s.kind == .text) {
            // A line and a letter around them for what glyphs reach past.
            const lines = try textLines(a, doc, s, fonts);
            const size = @max(s.font_size, s.strong_size);
            var reach: f32 = 0;
            for (lines) |line| reach = @max(reach, line.w);
            reach += size + @abs(s.firstLineShift());
            const anchor = switch (s.text_align) {
                .left => s.x,
                .center => s.x + s.w / 2,
                .right => s.x + s.w,
            };
            const line_height = size * @max(1.2, s.line_height);
            l, r = .{ anchor - reach, anchor + reach };
            t, b = .{ s.y - line_height, s.y + (@as(f32, @floatFromInt(lines.len)) + 1) * line_height };
        } else {
            const reach = s.reach() + 2;
            l, t, r, b = .{ l - reach, t - reach, r + reach, b + reach };
        }
        if (clip) |c| {
            l, t = .{ @max(l, c.x), @max(t, c.y) };
            r, b = .{ @min(r, c.x + c.w), @min(b, c.y + c.h) };
        }
        if (r <= l or b <= t) continue;
        x0, y0 = .{ @min(x0, l), @min(y0, t) };
        x1, y1 = .{ @max(x1, r), @max(y1, b) };
    }
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

/// The lines of text shape `s`, broken as the canvas breaks them.
fn textLines(a: Allocator, doc: *const Document, s: *const Shape, fonts: Fonts) Allocator.Error![]text_layout.Line {
    const Measured = struct {
        doc: *const Document,
        s: *const Shape,
        fonts: Fonts,
        fn width(ctx: *const anyopaque, text: []const u8, strong: bool) f32 {
            const m: *const @This() = @ptrCast(@alignCast(ctx));
            return m.fonts.width(m.s, text, strong);
        }
        fn mark(ctx: *const anyopaque, name: []const u8) ?f32 {
            const m: *const @This() = @ptrCast(@alignCast(ctx));
            return (m.doc.inlineMark(m.s.*, name) orelse return null).w;
        }
    };
    const m: Measured = .{ .doc = doc, .s = s, .fonts = fonts };
    return text_layout.layout(a, s.*, s.w, s.text_indent, .{ .ctx = &m, .width = Measured.width, .mark = Measured.mark });
}

fn writeRect(w: *Writer, x: f32, y: f32, width: f32, height: f32, radius: f32) Writer.Error!void {
    try w.writeAll("<rect");
    try writeAttr(w, "x", x);
    try writeAttr(w, "y", y);
    try writeAttr(w, "width", width);
    try writeAttr(w, "height", height);
    const r = std.math.clamp(radius, 0, @min(width, height) / 2);
    if (r > 0) try writeAttr(w, "rx", r);
}

/// `s` with the outline its stroke is centered on, for the stroke to lie
/// inside its edge. A vector's stroke is centered on its path.
fn strokeInside(s: Shape) Shape {
    if (s.kind == .vector or s.stroke == null or s.stroke_width <= 0) return s;
    var in = s;
    const half = @min(s.w, s.h) / 2;
    // From half the shorter side on, the stroke covers the whole shape.
    in.stroke_width = @min(s.stroke_width, half);
    in.x += in.stroke_width / 2;
    in.y += in.stroke_width / 2;
    in.w -= in.stroke_width;
    in.h -= in.stroke_width;
    in.corner_radius = @max(0, @min(s.corner_radius, half) - in.stroke_width / 2);
    return in;
}

/// The element of a rect, ellipse or vector, before its style.
fn writeOutline(w: *Writer, s: Shape) Writer.Error!void {
    switch (s.kind) {
        .rect => try writeRect(w, s.x, s.y, s.w, s.h, s.corner_radius),
        .ellipse => {
            try w.writeAll("<ellipse");
            try writeAttr(w, "cx", s.x + s.w / 2);
            try writeAttr(w, "cy", s.y + s.h / 2);
            try writeAttr(w, "rx", s.w / 2);
            try writeAttr(w, "ry", s.h / 2);
        },
        .vector => {
            try w.writeAll("<path d=\"");
            // Loading checks the path; one that fails draws nothing.
            path.write(w, s.path, .box(s.x, s.y, s.w, s.h), 3) catch |e| switch (e) {
                error.InvalidPath => {},
                else => |we| return we,
            };
            try w.writeAll("\"");
            if (s.stroke_dash > 0 and s.stroke_gap > 0 and s.stroke != null and s.stroke_width > 0) {
                try w.writeAll(" stroke-dasharray=\"");
                try writeNum(w, s.stroke_dash);
                try w.writeAll(" ");
                try writeNum(w, s.stroke_gap);
                try w.writeAll("\"");
            }
            if (s.stroke_round and s.stroke != null and s.stroke_width > 0) try w.writeAll(round_stroke);
        },
        .text => unreachable,
    }
}

fn writeShape(gpa: Allocator, w: *Writer, doc: *const Document, s: Shape, defs: *usize, fonts: Fonts) (Writer.Error || Allocator.Error)!void {
    switch (s.kind) {
        .rect, .ellipse, .vector => {
            if (s.shadow != null and s.shadow.?.a > 0) {
                defs.* += 1;
                try writeShadow(w, s, defs.*);
            }
            // Fill, gradients, picture, then the stroke above them all.
            if (s.gradient.len > 0) {
                var under = s;
                under.stroke = null;
                if (s.fill != null and s.fades()) {
                    defs.* += 1;
                    try writeFadedFill(w, under, defs.*);
                } else if (s.fill != null) {
                    try writeOutline(w, under);
                    try writeStyle(w, under);
                    try w.writeAll("/>\n");
                }
                try writeGradients(gpa, w, s, defs);
            } else if (s.fill != null and s.fades()) {
                defs.* += 1;
                try writeFadedFill(w, s, defs.*);
            } else {
                // A solid stroke hides the fill under it, so one element
                // draws both.
                const one = s.image.len == 0 and (s.fill == null or s.stroke == null or s.stroke.?.a == 255);
                try writeOutline(w, if (one) strokeInside(s) else s);
                if (one) {
                    try writeStyle(w, strokeInside(s));
                    return w.writeAll("/>\n");
                }
                var fill_only = s;
                fill_only.stroke = null;
                try writeStyle(w, fill_only);
                try w.writeAll("/>\n");
            }
            if (s.image.len > 0) try writeImage(w, s, defs);
            if (s.stroke != null and s.stroke_width > 0) {
                var line = strokeInside(s);
                line.fill = null;
                try writeOutline(w, line);
                try writeStyle(w, line);
                try w.writeAll("/>\n");
            }
            return;
        },
        .text => {
            const anchor_x, const anchor = switch (s.text_align) {
                .left => .{ s.x, "start" },
                .center => .{ s.x + s.w / 2, "middle" },
                .right => .{ s.x + s.w, "end" },
            };
            try w.writeAll("<text xml:space=\"preserve\"");
            try writeAttr(w, "x", anchor_x + s.firstLineShift());
            // Without a font, the glyphs sit where they do at 1.2, moved by
            // half of the extra room a larger line height adds, as CSS
            // centers them.
            try writeAttr(w, "y", s.y + if (fonts.baseline) |f| f(&s) else (s.line_height - 1.2) * s.font_size / 2);
            try writeAttr(w, "font-size", s.font_size);
            try w.writeAll(" font-family=\"");
            if (s.font_family.len > 0) {
                try writeEscaped(w, s.font_family);
                try w.writeAll(", ");
            }
            try w.print("{s}\"", .{font_family});
            if (s.font_weight != 400) try writeAttr(w, "font-weight", s.font_weight);
            if (s.italic) try w.writeAll(" font-style=\"italic\"");
            if (s.letter_spacing != 0) try writeAttr(w, "letter-spacing", s.letter_spacing);
            try w.print(" text-anchor=\"{s}\"", .{anchor});
            if (fonts.baseline == null) try w.writeAll(" dominant-baseline=\"text-before-edge\"");
        },
    }
    try writeStyle(w, s);
    try w.writeAll(">");
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const lines = try textLines(arena.allocator(), doc, &s, fonts);
    if (lines.len == 1) {
        try writeSegments(w, s, lines[0]);
    } else {
        const anchor_x = switch (s.text_align) {
            .left => s.x,
            .center => s.x + s.w / 2,
            .right => s.x + s.w,
        };
        for (lines, 0..) |line, i| {
            try w.writeAll("<tspan");
            try writeAttr(w, "x", if (i == 0) anchor_x + s.firstLineShift() else anchor_x);
            try writeAttr(w, "dy", if (i == 0) 0 else s.font_size * s.line_height);
            try w.writeAll(">");
            try writeSegments(w, s, line);
            try w.writeAll("</tspan>");
        }
    }
    try w.writeAll("</text>\n");
}

/// The shape's gradients, bottom first, each its outline filled with a
/// `gradient-{id}`, the shape's opacity on each.
pub fn writeGradients(gpa: Allocator, w: *Writer, s: Shape, defs: *usize) (Writer.Error || Allocator.Error)!void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    // Loading checks the gradient; one that fails draws nothing.
    const layers = gradient.parse(arena.allocator(), s.gradient, s.w, s.h) catch |e| switch (e) {
        error.InvalidGradient => return,
        error.OutOfMemory => return error.OutOfMemory,
    };
    for (layers) |g| {
        defs.* += 1;
        if (g.radial) {
            try w.print("<radialGradient id=\"gradient-{d}\" gradientUnits=\"userSpaceOnUse\"", .{defs.*});
            try writeAttr(w, "cx", s.x + g.cx);
            try writeAttr(w, "cy", s.y + g.cy);
            try writeAttr(w, "r", g.rx);
            if (g.ry != g.rx) {
                // Squeezed upright about its middle into an ellipse.
                try w.writeAll(" gradientTransform=\"matrix(1 0 0 ");
                try writeNum(w, g.ry / g.rx);
                try w.writeAll(" 0 ");
                try writeNum(w, (s.y + g.cy) * (1 - g.ry / g.rx));
                try w.writeAll(")\"");
            }
        } else {
            try w.print("<linearGradient id=\"gradient-{d}\" gradientUnits=\"userSpaceOnUse\"", .{defs.*});
            try writeAttr(w, "x1", s.x + g.x1);
            try writeAttr(w, "y1", s.y + g.y1);
            try writeAttr(w, "x2", s.x + g.x2);
            try writeAttr(w, "y2", s.y + g.y2);
        }
        try w.writeAll(">");
        for (g.stops) |stop| {
            try w.writeAll("<stop");
            try writeAttr(w, "offset", stop.at);
            try w.print(" stop-color=\"#{x:0>2}{x:0>2}{x:0>2}\"", .{ stop.color.r, stop.color.g, stop.color.b });
            if (stop.color.a < 255) try writeAttr(w, "stop-opacity", @as(f32, @floatFromInt(stop.color.a)) / 255);
            try w.writeAll("/>");
        }
        try w.writeAll(if (g.radial) "</radialGradient>\n" else "</linearGradient>\n");
        var outline = s;
        outline.stroke = null;
        try writeOutline(w, outline);
        try w.print(" fill=\"url(#gradient-{d})\"", .{defs.*});
        try writeOpacity(w, s);
        try w.writeAll("/>\n");
    }
}

/// A line's text, its strong runs in spans of their weight, its underlined
/// ones underlined, and the room for a mark as space before what follows.
fn writeSegments(w: *Writer, s: Shape, line: text_layout.Line) Writer.Error!void {
    var room: f32 = 0;
    for (line.segments) |seg| {
        if (seg.mark) {
            room += seg.w;
            continue;
        }
        const span = seg.strong or seg.underline or room > 0;
        if (span) try w.writeAll("<tspan");
        if (room > 0) try writeAttr(w, "dx", room);
        room = 0;
        if (seg.underline) try w.writeAll(" text-decoration=\"underline\"");
        if (seg.strong) {
            try writeAttr(w, "font-weight", s.strong_weight);
            if (s.strong_family.len > 0) {
                try w.writeAll(" font-family=\"");
                try writeEscaped(w, s.strong_family);
                try w.print(", {s}\"", .{font_family});
            }
            if (s.strong_size > 0) try writeAttr(w, "font-size", s.strong_size);
        }
        if (span) try w.writeAll(">");
        try writeEscaped(w, seg.text);
        if (span) try w.writeAll("</tspan>");
    }
}

/// The shape's shadow: the whole box of a frame or ellipse, filled or not,
/// and what a vector draws, in one color, moved and blurred.
fn writeShadow(w: *Writer, s: Shape, id: usize) Writer.Error!void {
    const c = s.shadow.?;
    const solid: Color = .{ .r = c.r, .g = c.g, .b = c.b };
    var cast = s;
    cast.x += s.shadow_x;
    cast.y += s.shadow_y;
    cast.opacity = std.math.clamp(s.opacity, 0, 1) * @as(f32, @floatFromInt(c.a)) / 255;
    if (s.kind == .vector) {
        if (s.fill != null) cast.fill = solid;
        if (s.stroke != null) cast.stroke = solid;
    } else {
        cast.fill = solid;
        cast.stroke = null;
    }
    if (s.shadow_blur > 0) {
        // Room for all of the blur.
        const pad = 2 * s.shadow_blur + s.strokeReach();
        try w.print("<filter id=\"shadow-{d}\" filterUnits=\"userSpaceOnUse\"", .{id});
        try writeAttr(w, "x", cast.x - pad);
        try writeAttr(w, "y", cast.y - pad);
        try writeAttr(w, "width", s.w + 2 * pad);
        try writeAttr(w, "height", s.h + 2 * pad);
        try w.writeAll("><feGaussianBlur");
        // A blur's width is twice the Gaussian's standard deviation, as in CSS.
        try writeAttr(w, "stdDeviation", s.shadow_blur / 2);
        try w.writeAll("/></filter>\n");
    }
    try writeOutline(w, cast);
    try writeStyle(w, cast);
    if (s.shadow_blur > 0) try w.print(" filter=\"url(#shadow-{d})\"", .{id});
    try w.writeAll("/>\n");
}

/// The shape's picture over its bounds, cut to its corners or ellipse.
fn writeImage(w: *Writer, s: Shape, defs: *usize) Writer.Error!void {
    const round = s.kind == .ellipse or s.corner_radius > 0;
    if (round) {
        defs.* += 1;
        try w.print("<clipPath id=\"image-{d}\">", .{defs.*});
        var outline = s;
        outline.image = "";
        try writeOutline(w, outline);
        try w.writeAll("/></clipPath>\n");
    }
    try w.writeAll("<image");
    try writeAttr(w, "x", s.x);
    try writeAttr(w, "y", s.y);
    try writeAttr(w, "width", s.w);
    try writeAttr(w, "height", s.h);
    try w.print(" preserveAspectRatio=\"{s}\"", .{switch (s.image_fit) {
        .cover => "xMidYMid slice",
        .contain => "xMidYMid meet",
        .stretch => "none",
    }});
    if (round) try w.print(" clip-path=\"url(#image-{d})\"", .{defs.*});
    const opacity = std.math.clamp(s.opacity, 0, 1);
    if (opacity < 1) try writeAttr(w, "opacity", opacity);
    try w.writeAll(" href=\"");
    try writeEscaped(w, s.image);
    try w.writeAll("\"/>\n");
}

fn writeStyle(w: *Writer, s: Shape) Writer.Error!void {
    if (s.fill) |c| try writePaint(w, "fill", c) else try w.writeAll(" fill=\"none\"");
    if (s.stroke) |c| if (s.stroke_width > 0) {
        try writePaint(w, "stroke", c);
        try writeAttr(w, "stroke-width", s.stroke_width);
    };
    try writeOpacity(w, s);
}

fn writeOpacity(w: *Writer, s: Shape) Writer.Error!void {
    const opacity = std.math.clamp(s.opacity, 0, 1);
    if (opacity < 1) try writeAttr(w, "opacity", opacity);
}

/// The fill of `s`, which fades, without its stroke: the gradient
/// `fade-{id}` of its color, across its height when the top or bottom fades
/// and its width otherwise. When both do, the fade across the width is the
/// mask `fade-{id}-mask`.
pub fn writeFadedFill(w: *Writer, s: Shape, id: usize) Writer.Error!void {
    const vertical = s.fade_top > 0 or s.fade_bottom > 0;
    const both = vertical and (s.fade_left > 0 or s.fade_right > 0);
    try writeFadeGradient(w, s, s.fill.?, vertical, id, "");
    if (both) {
        try writeFadeGradient(w, s, .hex(0xFFFFFF), false, id, "-x");
        try w.print("<mask id=\"fade-{d}-mask\">", .{id});
        try writeRect(w, s.x, s.y, s.w, s.h, 0);
        try w.print(" fill=\"url(#fade-{d}-x)\"/></mask>\n", .{id});
    }
    try writeOutline(w, s);
    try w.print(" fill=\"url(#fade-{d})\"", .{id});
    if (both) try w.print(" mask=\"url(#fade-{d}-mask)\"", .{id});
    try writeOpacity(w, s);
    try w.writeAll("/>\n");
}

/// The mask `fade-{id}{suffix}-mask`: white where `s` is solid, fading out
/// at its edges as its fill does, across its height or its width.
fn writeFadeMask(w: *Writer, s: Shape, id: usize, vertical: bool, comptime suffix: []const u8) Writer.Error!void {
    try writeFadeGradient(w, s, .hex(0xFFFFFF), vertical, id, suffix);
    try w.print("<mask id=\"fade-{d}" ++ suffix ++ "-mask\">", .{id});
    try writeRect(w, s.x, s.y, s.w, s.h, 0);
    try w.print(" fill=\"url(#fade-{d}" ++ suffix ++ ")\"/></mask>\n", .{id});
}

fn writeFadeGradient(w: *Writer, s: Shape, c: Color, vertical: bool, id: usize, comptime suffix: []const u8) Writer.Error!void {
    try w.print("<linearGradient id=\"fade-{d}" ++ suffix ++ "\" gradientUnits=\"userSpaceOnUse\"", .{id});
    try writeAttr(w, "x1", s.x);
    try writeAttr(w, "y1", s.y);
    try writeAttr(w, "x2", if (vertical) s.x else s.x + s.w);
    try writeAttr(w, "y2", if (vertical) s.y + s.h else s.y);
    try w.writeAll(">");
    const stops = if (vertical) Shape.fadeStops(s.fade_top, s.fade_bottom) else Shape.fadeStops(s.fade_left, s.fade_right);
    for (stops, 0..) |stop, i| {
        if (i > 0 and std.meta.eql(stop, stops[i - 1])) continue;
        try w.writeAll("<stop");
        try writeAttr(w, "offset", stop.at);
        try w.print(" stop-color=\"#{x:0>2}{x:0>2}{x:0>2}\"", .{ c.r, c.g, c.b });
        const a = @as(f32, @floatFromInt(c.a)) / 255 * stop.opacity;
        if (a < 1) try writeAttr(w, "stop-opacity", a);
        try w.writeAll("/>");
    }
    try w.writeAll("</linearGradient>\n");
}

fn writePaint(w: *Writer, comptime name: []const u8, c: Color) Writer.Error!void {
    try w.print(" " ++ name ++ "=\"#{x:0>2}{x:0>2}{x:0>2}\"", .{ c.r, c.g, c.b });
    if (c.a < 255) try writeAttr(w, name ++ "-opacity", @as(f32, @floatFromInt(c.a)) / 255);
}

fn writeAttr(w: *Writer, name: []const u8, v: f32) Writer.Error!void {
    try w.print(" {s}=\"", .{name});
    try writeNum(w, v);
    try w.writeAll("\"");
}

/// Rounds to 3 decimals and drops trailing zeros: 10.33333 -> 10.333.
fn writeNum(w: *Writer, v: f32) Writer.Error!void {
    const x: f64 = if (std.math.isFinite(v)) @round(@as(f64, v) * 1000) / 1000 else 0;
    try w.print("{d}", .{if (x == 0) 0 else x}); // no "-0"
}

/// Escapes the five XML special characters and drops the control characters
/// XML 1.0 cannot represent at all.
fn writeEscaped(w: *Writer, s: []const u8) Writer.Error!void {
    var start: usize = 0;
    for (s, 0..) |c, i| {
        const rep: []const u8 = switch (c) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => "&quot;",
            '\'' => "&apos;",
            '\t', '\n', '\r' => continue,
            0...8, 11, 12, 14...31 => "",
            else => continue,
        };
        try w.writeAll(s[start..i]);
        try w.writeAll(rep);
        start = i + 1;
    }
    try w.writeAll(s[start..]);
}

// ---- tests ---------------------------------------------------------------

const testing = std.testing;

fn render(doc: *const Document) ![]u8 {
    return allocPrint(testing.allocator, doc);
}

/// A document with no background, so the output holds only `shapes`.
fn docWith(shapes: []const Shape) !Document {
    var d = Document.init(testing.allocator);
    errdefer d.deinit();
    d.width = 200;
    d.height = 100;
    d.background = null;
    for (shapes) |s| _ = try d.insert(s);
    return d;
}

/// The SVG body between the root element's tags.
fn body(svg: []const u8) []const u8 {
    const open = std.mem.find(u8, svg, "\">\n").? + 3;
    const close = std.mem.findLast(u8, svg, "</svg>").?;
    return svg[open..close];
}

fn expectBody(shapes: []const Shape, expected: []const u8) !void {
    var d = try docWith(shapes);
    defer d.deinit();
    const svg = try render(&d);
    defer testing.allocator.free(svg);
    try testing.expectEqualStrings(expected, body(svg));
}

test "root element matches the artboard and paints the background first" {
    var d = try docWith(&.{.{ .id = 0, .kind = .rect, .name = "a", .x = 0, .y = 0, .w = 1, .h = 1 }});
    defer d.deinit();
    d.width = 1280.5;
    d.height = 800;
    d.background = .{ .r = 0xF5, .g = 0xF1, .b = 0x0A };
    const svg = try render(&d);
    defer testing.allocator.free(svg);
    try testing.expectEqualStrings(
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<svg xmlns="http://www.w3.org/2000/svg" width="1280.5" height="800" viewBox="0 0 1280.5 800">
        \\<rect width="100%" height="100%" fill="#f5f10a"/>
        \\<rect x="0" y="0" width="1" height="1" fill="none"/>
        \\</svg>
        \\
    , svg);
}

test "transparent background writes no backdrop" {
    try expectBody(&.{}, "");
}

test "rect: bounds, corner radius clamped to half the shorter side, fill and stroke" {
    try expectBody(&.{
        .{ .id = 0, .kind = .rect, .name = "a", .x = 10, .y = 20.25, .w = 30, .h = 40, .fill = .{ .r = 255, .g = 107, .b = 74 }, .corner_radius = 8 },
        .{ .id = 0, .kind = .rect, .name = "b", .x = 0, .y = 0, .w = 30, .h = 10, .stroke = .{ .r = 0, .g = 0, .b = 0 }, .stroke_width = 2.5, .corner_radius = 99 },
        .{ .id = 0, .kind = .rect, .name = "c", .x = 0, .y = 0, .w = 30, .h = 10, .fill = .{ .r = 1, .g = 2, .b = 3 }, .stroke = .{ .r = 0, .g = 0, .b = 0 }, .stroke_width = 8 },
    },
        \\<rect x="10" y="20.25" width="30" height="40" rx="8" fill="#ff6b4a"/>
        \\<rect x="1.25" y="1.25" width="27.5" height="7.5" rx="3.75" fill="none" stroke="#000000" stroke-width="2.5"/>
        \\<rect x="2.5" y="2.5" width="25" height="5" fill="#010203" stroke="#000000" stroke-width="5"/>
        \\
    );
}

test "ellipse: center and radii come from the bounds" {
    try expectBody(&.{
        .{ .id = 0, .kind = .ellipse, .name = "e", .x = 10, .y = 20, .w = 30, .h = 50, .fill = .{ .r = 1, .g = 2, .b = 3 } },
    },
        \\<ellipse cx="25" cy="45" rx="15" ry="25" fill="#010203"/>
        \\
    );
}

test "alpha, shape opacity, and strokes without width or color" {
    try expectBody(&.{
        // Half-transparent fill, quarter-transparent stroke, 40% shape opacity.
        .{ .id = 0, .kind = .rect, .name = "a", .x = 0, .y = 0, .w = 4, .h = 4, .fill = .{ .r = 255, .g = 255, .b = 255, .a = 128 }, .stroke = .{ .r = 0, .g = 0, .b = 0, .a = 191 }, .stroke_width = 1, .opacity = 0.4 },
        // A stroke color with zero width draws nothing; so does a width with no color.
        .{ .id = 0, .kind = .ellipse, .name = "b", .x = 0, .y = 0, .w = 4, .h = 4, .stroke = .{ .r = 9, .g = 9, .b = 9 }, .stroke_width = 0 },
        .{ .id = 0, .kind = .ellipse, .name = "c", .x = 0, .y = 0, .w = 4, .h = 4, .stroke_width = 3, .opacity = 1.5 },
    },
        \\<rect x="0" y="0" width="4" height="4" fill="#ffffff" fill-opacity="0.502" opacity="0.4"/>
        \\<rect x="0.5" y="0.5" width="3" height="3" fill="none" stroke="#000000" stroke-opacity="0.749" stroke-width="1" opacity="0.4"/>
        \\<ellipse cx="2" cy="2" rx="2" ry="2" fill="none"/>
        \\<ellipse cx="2" cy="2" rx="2" ry="2" fill="none"/>
        \\
    );
}

test "text: color, size, alignment anchors within the box" {
    const ink: Color = .{ .r = 0x1F, .g = 0x1B, .b = 0x16 };
    try expectBody(&.{
        .{ .id = 0, .kind = .text, .name = "l", .x = 10, .y = 5, .w = 100, .h = 20, .fill = ink, .text = "Left", .font_size = 24 },
        .{ .id = 0, .kind = .text, .name = "c", .x = 10, .y = 5, .w = 100, .h = 20, .fill = ink, .text = "Mid", .text_align = .center },
        .{ .id = 0, .kind = .text, .name = "r", .x = 10, .y = 5, .w = 100, .h = 20, .text = "End", .text_align = .right },
    },
        \\<text xml:space="preserve" x="10" y="5" font-size="24" font-family="Inter, Helvetica, Arial, sans-serif" text-anchor="start" dominant-baseline="text-before-edge" fill="#1f1b16">Left</text>
        \\<text xml:space="preserve" x="60" y="5" font-size="16" font-family="Inter, Helvetica, Arial, sans-serif" text-anchor="middle" dominant-baseline="text-before-edge" fill="#1f1b16">Mid</text>
        \\<text xml:space="preserve" x="110" y="5" font-size="16" font-family="Inter, Helvetica, Arial, sans-serif" text-anchor="end" dominant-baseline="text-before-edge" fill="none">End</text>
        \\
    );
}

test "text: newlines become lines a line height apart at the same anchor" {
    try expectBody(&.{
        .{ .id = 0, .kind = .text, .name = "t", .x = 0, .y = 0, .w = 50, .h = 60, .text = "a\r\n\nb  c", .font_size = 10, .text_align = .center },
        .{ .id = 0, .kind = .text, .name = "u", .x = 0, .y = 100, .w = 50, .h = 60, .text = "a\nb", .font_size = 10, .line_height = 1.4 },
    },
        \\<text xml:space="preserve" x="25" y="0" font-size="10" font-family="Inter, Helvetica, Arial, sans-serif" text-anchor="middle" dominant-baseline="text-before-edge" fill="none"><tspan x="25" dy="0">a</tspan><tspan x="25" dy="12"></tspan><tspan x="25" dy="12">b  c</tspan></text>
        \\<text xml:space="preserve" x="0" y="101" font-size="10" font-family="Inter, Helvetica, Arial, sans-serif" text-anchor="start" dominant-baseline="text-before-edge" fill="none"><tspan x="0" dy="0">a</tspan><tspan x="0" dy="14">b</tspan></text>
        \\
    );
}

test "text: wrapped lines and strong runs become spans" {
    try expectBody(&.{
        // Characters about 5 wide at size 10: "one two" fits 40, "three" not.
        .{ .id = 0, .kind = .text, .name = "w", .x = 0, .y = 0, .w = 40, .h = 60, .text = "one two three", .font_size = 10, .wrap = true },
        .{ .id = 0, .kind = .text, .name = "b", .x = 0, .y = 50, .w = 200, .h = 20, .text = "**Live:** <now>", .font_size = 10, .strong_weight = 700 },
        .{ .id = 0, .kind = .text, .name = "c", .x = 0, .y = 80, .w = 200, .h = 20, .text = "**Note:** more", .font_size = 10, .strong_weight = 500, .strong_family = "Georgia", .strong_size = 9 },
    },
        \\<text xml:space="preserve" x="0" y="0" font-size="10" font-family="Inter, Helvetica, Arial, sans-serif" text-anchor="start" dominant-baseline="text-before-edge" fill="none"><tspan x="0" dy="0">one two</tspan><tspan x="0" dy="12">three</tspan></text>
        \\<text xml:space="preserve" x="0" y="50" font-size="10" font-family="Inter, Helvetica, Arial, sans-serif" text-anchor="start" dominant-baseline="text-before-edge" fill="none"><tspan font-weight="700">Live:</tspan> &lt;now&gt;</text>
        \\<text xml:space="preserve" x="0" y="80" font-size="10" font-family="Inter, Helvetica, Arial, sans-serif" text-anchor="start" dominant-baseline="text-before-edge" fill="none"><tspan font-weight="500" font-family="Georgia, Inter, Helvetica, Arial, sans-serif" font-size="9">Note:</tspan> more</text>
        \\
    );
}

test "gradients export as SVG gradients over the fill, the stroke above them" {
    try expectBody(&.{
        .{ .id = 0, .kind = .rect, .name = "g", .x = 10, .y = 20, .w = 100, .h = 50, .fill = .hex(0xFF0000), .stroke = .hex(0x000000), .stroke_width = 1, .gradient = "radial-gradient(50% 20% at 50% 100%, #FFFFFF, transparent), linear-gradient(90deg, #000 20%, #00F)" },
    },
        \\<rect x="10" y="20" width="100" height="50" fill="#ff0000"/>
        \\<linearGradient id="gradient-1" gradientUnits="userSpaceOnUse" x1="10" y1="45" x2="110" y2="45"><stop offset="0.2" stop-color="#000000"/><stop offset="1" stop-color="#0000ff"/></linearGradient>
        \\<rect x="10" y="20" width="100" height="50" fill="url(#gradient-1)"/>
        \\<radialGradient id="gradient-2" gradientUnits="userSpaceOnUse" cx="60" cy="70" r="50" gradientTransform="matrix(1 0 0 0.2 0 56)"><stop offset="0" stop-color="#ffffff"/><stop offset="1" stop-color="#ffffff" stop-opacity="0"/></radialGradient>
        \\<rect x="10" y="20" width="100" height="50" fill="url(#gradient-2)"/>
        \\<rect x="10.5" y="20.5" width="99" height="49" fill="none" stroke="#000000" stroke-width="1"/>
        \\
    );
}

test "gradients over a fill that fades stay solid, as the canvas draws them" {
    try expectBody(&.{
        .{ .id = 0, .kind = .rect, .name = "g", .x = 0, .y = 0, .w = 100, .h = 50, .fill = .hex(0xFF0000), .fade_bottom = 0.5, .stroke = .hex(0x000000), .stroke_width = 1, .gradient = "linear-gradient(90deg, #000, #00F)" },
    },
        \\<linearGradient id="fade-1" gradientUnits="userSpaceOnUse" x1="0" y1="0" x2="0" y2="50"><stop offset="0" stop-color="#ff0000"/><stop offset="0.5" stop-color="#ff0000"/><stop offset="1" stop-color="#ff0000" stop-opacity="0"/></linearGradient>
        \\<rect x="0" y="0" width="100" height="50" fill="url(#fade-1)"/>
        \\<linearGradient id="gradient-2" gradientUnits="userSpaceOnUse" x1="0" y1="25" x2="100" y2="25"><stop offset="0" stop-color="#000000"/><stop offset="1" stop-color="#0000ff"/></linearGradient>
        \\<rect x="0" y="0" width="100" height="50" fill="url(#gradient-2)"/>
        \\<rect x="0.5" y="0.5" width="99" height="49" fill="none" stroke="#000000" stroke-width="1"/>
        \\
    );
}

test "text leaves room for an inline mark as space before what follows" {
    try expectBody(&.{
        .{ .id = 1, .kind = .text, .name = "t", .x = 0, .y = 0, .w = 200, .h = 20, .text = "a{{dot}}b {{nope}}", .font_size = 10 },
        .{ .id = 2, .kind = .ellipse, .name = "dot", .x = 0, .y = 0, .w = 8, .h = 8, .@"inline" = true },
    },
        \\<text xml:space="preserve" x="0" y="0" font-size="10" font-family="Inter, Helvetica, Arial, sans-serif" text-anchor="start" dominant-baseline="text-before-edge" fill="none">a<tspan dx="8">b {{nope}}</tspan></text>
        \\<ellipse cx="4" cy="4" rx="4" ry="4" fill="none"/>
        \\
    );
}

test "a backdrop blur draws what lies under the frame again, blurred and cut to it" {
    try expectBody(&.{
        .{ .id = 0, .kind = .ellipse, .name = "e", .x = 0, .y = 0, .w = 10, .h = 10, .fill = .hex(0x000000) },
        .{ .id = 0, .kind = .rect, .name = "glass", .x = 5, .y = 0, .w = 10, .h = 10, .fill = .{ .r = 255, .g = 255, .b = 255, .a = 128 }, .corner_radius = 2, .backdrop_blur = 1 },
    },
        \\<ellipse cx="5" cy="5" rx="5" ry="5" fill="#000000"/>
        \\<clipPath id="backdrop-1-clip"><rect x="5" y="0" width="10" height="10" rx="2"/></clipPath>
        \\<filter id="backdrop-1" filterUnits="userSpaceOnUse" x="2" y="-3" width="16" height="16"><feGaussianBlur stdDeviation="1" edgeMode="duplicate"/></filter>
        \\<g clip-path="url(#backdrop-1-clip)"><g filter="url(#backdrop-1)">
        \\<ellipse cx="5" cy="5" rx="5" ry="5" fill="#000000"/>
        \\</g></g>
        \\<rect x="5" y="0" width="10" height="10" rx="2" fill="#ffffff" fill-opacity="0.502"/>
        \\
    );
}

test "a backdrop blur fades where its frame fades, through a mask" {
    try expectBody(&.{
        .{ .id = 0, .kind = .ellipse, .name = "e", .x = 0, .y = 0, .w = 10, .h = 10, .fill = .hex(0x000000) },
        .{ .id = 0, .kind = .rect, .name = "fade", .x = 0, .y = 0, .w = 10, .h = 10, .backdrop_blur = 1, .fade_top = 0.5 },
    },
        \\<ellipse cx="5" cy="5" rx="5" ry="5" fill="#000000"/>
        \\<clipPath id="backdrop-1-clip"><rect x="0" y="0" width="10" height="10"/></clipPath>
        \\<filter id="backdrop-1" filterUnits="userSpaceOnUse" x="-3" y="-3" width="16" height="16"><feGaussianBlur stdDeviation="1" edgeMode="duplicate"/></filter>
        \\<linearGradient id="fade-1-blur" gradientUnits="userSpaceOnUse" x1="0" y1="0" x2="0" y2="10"><stop offset="0" stop-color="#ffffff" stop-opacity="0"/><stop offset="0.5" stop-color="#ffffff"/><stop offset="1" stop-color="#ffffff"/></linearGradient>
        \\<mask id="fade-1-blur-mask"><rect x="0" y="0" width="10" height="10" fill="url(#fade-1-blur)"/></mask>
        \\<g clip-path="url(#backdrop-1-clip)" mask="url(#fade-1-blur-mask)"><g filter="url(#backdrop-1)">
        \\<ellipse cx="5" cy="5" rx="5" ry="5" fill="#000000"/>
        \\</g></g>
        \\<rect x="0" y="0" width="10" height="10" fill="none"/>
        \\
    );
}

test "text is XML-escaped and keeps UTF-8" {
    try expectBody(&.{
        .{ .id = 0, .kind = .text, .name = "t", .x = 0, .y = 0, .w = 1, .h = 1, .text = "<b>Tom & \"Jerry's\"</b>\x01\x1b · ü 🎨" },
    },
        \\<text xml:space="preserve" x="0" y="0" font-size="16" font-family="Inter, Helvetica, Arial, sans-serif" text-anchor="start" dominant-baseline="text-before-edge" fill="none">&lt;b&gt;Tom &amp; &quot;Jerry&apos;s&quot;&lt;/b&gt; · ü 🎨</text>
        \\
    );
}

test "shapes follow paint order and hidden shapes are skipped" {
    var d = try docWith(&.{
        .{ .id = 0, .kind = .rect, .name = "bottom", .x = 1, .y = 0, .w = 1, .h = 1 },
        .{ .id = 0, .kind = .ellipse, .name = "hidden", .x = 2, .y = 0, .w = 2, .h = 2, .visible = false },
        .{ .id = 0, .kind = .rect, .name = "middle", .x = 2, .y = 0, .w = 1, .h = 1, .locked = true },
        .{ .id = 0, .kind = .rect, .name = "top", .x = 3, .y = 0, .w = 1, .h = 1 },
    });
    defer d.deinit();
    try d.arrange(4, .back); // top -> bottom
    try d.arrange(1, .front); // bottom -> top
    const svg = try render(&d);
    defer testing.allocator.free(svg);
    try testing.expectEqualStrings(
        \\<rect x="3" y="0" width="1" height="1" fill="none"/>
        \\<rect x="2" y="0" width="1" height="1" fill="none"/>
        \\<rect x="1" y="0" width="1" height="1" fill="none"/>
        \\
    , body(svg));
}

test "numbers are rounded to 3 decimals without -0" {
    try expectBody(&.{
        .{ .id = 0, .kind = .rect, .name = "a", .x = 1.0 / 3.0, .y = -0.0001, .w = 2.0 / 3.0, .h = 1e6 },
    },
        \\<rect x="0.333" y="0" width="0.667" height="1000000" fill="none"/>
        \\
    );
}

test "non-finite numbers write 0 and out-of-range styles are clamped" {
    try expectBody(&.{
        .{ .id = 0, .kind = .rect, .name = "a", .x = std.math.nan(f32), .y = std.math.inf(f32), .w = 4, .h = 2, .fill = .{ .r = 0, .g = 0, .b = 0, .a = 0 }, .corner_radius = -3, .opacity = -0.5 },
    },
        \\<rect x="0" y="0" width="4" height="2" fill="#000000" fill-opacity="0" opacity="0"/>
        \\
    );
}

test "a design file exports nested layers at absolute positions and skips hidden layers and what is in them" {
    const storage = @import("storage.zig");
    // A hidden frame hides only itself: visibility is per layer, as on the canvas.
    var o = try storage.open(testing.allocator,
        \\kannwas 2
        \\
        \\colors = tokens {
        \\  ink: #1F1B16,
        \\  glass: #FFFFFF80
        \\}
        \\
        \\artboard {width: 400, height: 300, background: #F5F1EA80}
        \\
        \\export chip = frame {
        \\  left: 10, top: 20, width: 100, height: 40, fill: colors.ink, corner-radius: 8
        \\  label = text {top: 10, width: 100, height: 20, contents: "<Tom & Jerry>", align: .center, fill: #FFFFFF}
        \\}
        \\
        \\panel = frame {
        \\  left: 150, top: 100, width: 200, height: 150, fill: colors.glass
        \\  dot = ellipse {left: 10, top: 10, width: 20, height: 10, fill: colors.ink}
        \\  gone = ellipse {left: 50, top: 10, width: 20, height: 10, fill: colors.ink, visible: false}
        \\  copy = frame : chip {
        \\    left: 20, top: 100, opacity: 0.5
        \\    label {contents: "Say \"hi\"\n\tbye"}
        \\  }
        \\}
        \\
        \\veil = frame {
        \\  left: 0, top: 0, width: 50, height: 50, fill: colors.ink, visible: false
        \\  inside = ellipse {width: 20, height: 20, fill: colors.ink}
        \\}
        \\
    , null);
    defer o.deinit();
    const svg = try render(&o.doc);
    defer testing.allocator.free(svg);
    try testing.expectEqualStrings(
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<svg xmlns="http://www.w3.org/2000/svg" width="400" height="300" viewBox="0 0 400 300">
        \\<rect width="100%" height="100%" fill="#f5f1ea" fill-opacity="0.502"/>
        \\<rect x="10" y="20" width="100" height="40" rx="8" fill="#1f1b16"/>
        \\<text xml:space="preserve" x="60" y="30" font-size="16" font-family="Inter, Helvetica, Arial, sans-serif" text-anchor="middle" dominant-baseline="text-before-edge" fill="#ffffff">&lt;Tom &amp; Jerry&gt;</text>
        \\<rect x="150" y="100" width="200" height="150" fill="#ffffff" fill-opacity="0.502"/>
        \\<ellipse cx="170" cy="115" rx="10" ry="5" fill="#1f1b16"/>
        \\<rect x="170" y="200" width="100" height="40" rx="8" fill="#1f1b16" opacity="0.5"/>
        \\<text xml:space="preserve" x="220" y="210" font-size="16" font-family="Inter, Helvetica, Arial, sans-serif" text-anchor="middle" dominant-baseline="text-before-edge" fill="#ffffff"><tspan x="220" dy="0">Say &quot;hi&quot;</tspan><tspan x="220" dy="19.2">
    ++ "\tbye</tspan></text>\n</svg>\n", svg);
}

test "clipping frames, vectors, shadows, pictures, fonts and indents export as SVG draws them" {
    const storage = @import("storage.zig");
    var o = try storage.open(testing.allocator,
        \\kannwas 2
        \\
        \\images = tokens {dot: "data:image/png;base64,iVBORw0KGgo="}
        \\
        \\artboard {width: 400, height: 300, background: none}
        \\
        \\card = frame {
        \\  left: 10, top: 20, width: 100, height: 50, corner-radius: 6, clip: true
        \\  tick = vector {
        \\    left: 80, top: 30, width: 40, height: 40, path: "M0 0L1 0.5L0 1Z",
        \\    fill: #112233, shadow: #00000040, shadow-y: 2, shadow-blur: 8
        \\  }
        \\  photo = ellipse {width: 20, height: 20, image: images.dot, image-fit: .contain, stroke: #FFFFFF, stroke-width: 1}
        \\  title = text {left: 30, width: 60, height: 20, contents: "Hi", font-family: "Roboto", font-weight: 600, italic: true, letter-spacing: -0.5, text-indent: 4, fill: #000000}
        \\}
        \\
        \\tear = vector {left: 0, top: 100, width: 300, height: 1, path: "M0 0.5L1 0.5", stroke: #B3B3B3, stroke-width: 1, stroke-dash: 6, stroke-gap: 5, stroke-round: true}
        \\
        \\note = text {left: 0, top: 120, width: 80, height: 40, contents: "a\nb", text-indent: 12, align: .center}
        \\
    , null);
    defer o.deinit();
    const svg = try render(&o.doc);
    defer testing.allocator.free(svg);
    try testing.expectEqualStrings(
        \\<rect x="10" y="20" width="100" height="50" rx="6" fill="none"/>
        \\<clipPath id="clip-1"><rect x="10" y="20" width="100" height="50" rx="6"/></clipPath>
        \\<g clip-path="url(#clip-1)">
        \\<filter id="shadow-2" filterUnits="userSpaceOnUse" x="74" y="36" width="72" height="72"><feGaussianBlur stdDeviation="4"/></filter>
        \\<path d="M90 52L130 72L90 92Z" fill="#000000" opacity="0.251" filter="url(#shadow-2)"/>
        \\<path d="M90 50L130 70L90 90Z" fill="#112233"/>
        \\<ellipse cx="20" cy="30" rx="10" ry="10" fill="none"/>
        \\<clipPath id="image-3"><ellipse cx="20" cy="30" rx="10" ry="10"/></clipPath>
        \\<image x="10" y="20" width="20" height="20" preserveAspectRatio="xMidYMid meet" clip-path="url(#image-3)" href="data:image/png;base64,iVBORw0KGgo="/>
        \\<ellipse cx="20" cy="30" rx="9.5" ry="9.5" fill="none" stroke="#ffffff" stroke-width="1"/>
        \\<text xml:space="preserve" x="44" y="20" font-size="16" font-family="Roboto, Inter, Helvetica, Arial, sans-serif" font-weight="600" font-style="italic" letter-spacing="-0.5" text-anchor="start" dominant-baseline="text-before-edge" fill="#000000">Hi</text>
        \\</g>
        \\<path d="M0 100.5L300 100.5" stroke-dasharray="6 5" stroke-linecap="round" stroke-linejoin="round" fill="none" stroke="#b3b3b3" stroke-width="1"/>
        \\<text xml:space="preserve" x="46" y="120" font-size="16" font-family="Inter, Helvetica, Arial, sans-serif" text-anchor="middle" dominant-baseline="text-before-edge" fill="none"><tspan x="46" dy="0">a</tspan><tspan x="40" dy="19.2">b</tspan></text>
        \\
    , body(svg));
}

test "a shadow is the whole shape under it, whatever its fill lets through" {
    try expectBody(&.{
        .{ .id = 0, .kind = .rect, .name = "glass", .x = 10, .y = 20, .w = 40, .h = 30, .fill = .{ .r = 255, .g = 255, .b = 255, .a = 51 }, .corner_radius = 4, .shadow = .{ .r = 0, .g = 0, .b = 0, .a = 128 }, .shadow_x = 1, .shadow_y = 2, .shadow_blur = 6, .opacity = 0.5 },
        // Hard, under a frame with no fill, inside its outline.
        .{ .id = 0, .kind = .rect, .name = "bare", .x = 0, .y = 0, .w = 10, .h = 10, .stroke = .hex(0x112233), .stroke_width = 2, .shadow = .hex(0x445566), .shadow_y = 3, .shadow_blur = 0 },
    },
        \\<filter id="shadow-1" filterUnits="userSpaceOnUse" x="-1" y="10" width="64" height="54"><feGaussianBlur stdDeviation="3"/></filter>
        \\<rect x="11" y="22" width="40" height="30" rx="4" fill="#000000" opacity="0.251" filter="url(#shadow-1)"/>
        \\<rect x="10" y="20" width="40" height="30" rx="4" fill="#ffffff" fill-opacity="0.2" opacity="0.5"/>
        \\<rect x="0" y="3" width="10" height="10" fill="#445566"/>
        \\<rect x="1" y="1" width="8" height="8" fill="none" stroke="#112233" stroke-width="2"/>
        \\
    );
}

test "a fill that fades is a gradient of its color, below a solid stroke" {
    const storage = @import("storage.zig");
    var o = try storage.open(testing.allocator,
        \\kannwas 2
        \\artboard {width: 400, height: 300, background: none}
        \\scrim = frame {width: 100, height: 200, fill: #1D2A3CCC, fade-top: 0.4, stroke: #FFFFFF, stroke-width: 2}
        \\// Both sides fade past the middle, and the bottom half fades too.
        \\spot = ellipse {left: 200, width: 100, height: 50, fill: #000000, fade-left: 0.6, fade-right: 0.6, fade-bottom: 0.5}
        \\
    , null);
    defer o.deinit();
    const svg = try render(&o.doc);
    defer testing.allocator.free(svg);
    try testing.expectEqualStrings(
        \\<linearGradient id="fade-1" gradientUnits="userSpaceOnUse" x1="0" y1="0" x2="0" y2="200"><stop offset="0" stop-color="#1d2a3c" stop-opacity="0"/><stop offset="0.4" stop-color="#1d2a3c" stop-opacity="0.8"/><stop offset="1" stop-color="#1d2a3c" stop-opacity="0.8"/></linearGradient>
        \\<rect x="0" y="0" width="100" height="200" fill="url(#fade-1)"/>
        \\<rect x="1" y="1" width="98" height="198" fill="none" stroke="#ffffff" stroke-width="2"/>
        \\<linearGradient id="fade-2" gradientUnits="userSpaceOnUse" x1="200" y1="0" x2="200" y2="50"><stop offset="0" stop-color="#000000"/><stop offset="0.5" stop-color="#000000"/><stop offset="1" stop-color="#000000" stop-opacity="0"/></linearGradient>
        \\<linearGradient id="fade-2-x" gradientUnits="userSpaceOnUse" x1="200" y1="0" x2="300" y2="0"><stop offset="0" stop-color="#ffffff" stop-opacity="0"/><stop offset="0.5" stop-color="#ffffff" stop-opacity="0.833"/><stop offset="1" stop-color="#ffffff" stop-opacity="0"/></linearGradient>
        \\<mask id="fade-2-mask"><rect x="200" y="0" width="100" height="50" fill="url(#fade-2-x)"/></mask>
        \\<ellipse cx="250" cy="25" rx="50" ry="25" fill="url(#fade-2)" mask="url(#fade-2-mask)"/>
        \\
    , body(svg));
}

test "example document exports one element per visible shape" {
    var d = try Document.example(testing.allocator);
    defer d.deinit();
    d.shapes.items[1].visible = false;
    const svg = try render(&d);
    defer testing.allocator.free(svg);
    var elements: usize = 0;
    var lines = std.mem.splitScalar(u8, body(svg), '\n');
    while (lines.next()) |line| {
        if (line.len > 0) elements += 1;
    }
    // Backdrop plus every shape except the hidden one.
    try testing.expectEqual(d.shapes.items.len, elements);
    try testing.expect(std.mem.find(u8, svg, "KANN WAS · DESIGN STUDIO") != null);
    try testing.expect(std.mem.endsWith(u8, svg, "</svg>\n"));
}

test "allocPrint leaks nothing on allocation failure" {
    var d = try Document.example(testing.allocator);
    defer d.deinit();
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator, doc: *const Document) !void {
            gpa.free(try allocPrint(gpa, doc));
        }
    }.run, .{@as(*const Document, &d)});
}
