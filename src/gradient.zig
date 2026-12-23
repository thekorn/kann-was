//! A frame's or ellipse's `gradient`: CSS's `linear-gradient(…)` and
//! `radial-gradient(…)`, one or several separated by commas, the first on
//! top, as in CSS's `background-image`. They are drawn over the fill.
//!
//!     linear-gradient(123deg, #FFF2ED 5%, #E9ECFF 92%)
//!     linear-gradient(to bottom, transparent, #1D2A3CCC 40%)
//!     radial-gradient(95% 60% at 50% 105%, #E2001ABF, #8C0029B3 45%, transparent)
//!     radial-gradient(circle closest-side, #E2001A, transparent)
//!
//! Directions are an angle (`deg`, `turn`, `rad`) or `to` a side or corner;
//! radial sizes two lengths, one for a circle, or `closest-side`,
//! `farthest-side`, `closest-corner` or `farthest-corner` (the default);
//! positions follow `at`. Lengths are `%` of the box or plain numbers in
//! design units. Colors are `#rgb`, `#rrggbb`, `#rrggbbaa`, `rgb()`,
//! `rgba()`, `white`, `black` or `transparent`, each with up to two stop
//! positions. A transparent stop fades the colors beside it out, as CSS's
//! premultiplied blending does, instead of through black.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Color = @import("document.zig").Color;

pub const Error = error{ InvalidGradient, OutOfMemory };

/// A color `at` a fraction of the way along the gradient's line or ray.
pub const Stop = struct { at: f32, color: Color };

/// One gradient resolved against a box `w` × `h`, in units from its top
/// left: a line from `x1, y1` to `x2, y2`, or an ellipse at `cx, cy` with
/// radii `rx, ry`.
pub const Gradient = struct {
    radial: bool,
    x1: f32 = 0,
    y1: f32 = 0,
    x2: f32 = 0,
    y2: f32 = 0,
    cx: f32 = 0,
    cy: f32 = 0,
    rx: f32 = 0,
    ry: f32 = 0,
    stops: []const Stop,
};

/// Whether `text` is a gradient this reads, or empty.
pub fn valid(text: []const u8) bool {
    var buf: [16 * 1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buf);
    _ = parse(fixed.allocator(), text, 100, 100) catch |e| return e == error.OutOfMemory;
    return true;
}

/// The gradients of `text` over a box `w` × `h`, bottom first, so they are
/// drawn in order; allocated with `a`.
pub fn parse(a: Allocator, text: []const u8, w: f32, h: f32) Error![]Gradient {
    var out: std.ArrayList(Gradient) = .empty;
    const items = try splitTop(a, text);
    var i = items.len;
    while (i > 0) {
        i -= 1;
        const item = std.mem.trim(u8, items[i], " \t\n");
        const open = std.mem.findScalar(u8, item, '(') orelse return error.InvalidGradient;
        if (item[item.len - 1] != ')') return error.InvalidGradient;
        const name = std.mem.trim(u8, item[0..open], " ");
        const args = try splitTop(a, item[open + 1 .. item.len - 1]);
        if (args.len == 0) return error.InvalidGradient;
        if (std.mem.eql(u8, name, "linear-gradient")) {
            try out.append(a, try linear(a, args, w, h));
        } else if (std.mem.eql(u8, name, "radial-gradient")) {
            try out.append(a, try radial(a, args, w, h));
        } else return error.InvalidGradient;
    }
    return out.toOwnedSlice(a);
}

fn linear(a: Allocator, args: []const []const u8, w: f32, h: f32) Error!Gradient {
    // CSS angles: 0deg points up, 90deg right; the default is to bottom.
    var angle: f32 = std.math.pi;
    var first: usize = 0;
    const head = std.mem.trim(u8, args[0], " ");
    if (std.mem.startsWith(u8, head, "to ")) {
        var dx: f32 = 0;
        var dy: f32 = 0;
        var words = std.mem.tokenizeScalar(u8, head[3..], ' ');
        while (words.next()) |word| {
            if (same(word, "left")) dx = -1 else if (same(word, "right")) dx = 1 else if (same(word, "top")) dy = -1 else if (same(word, "bottom")) dy = 1 else return error.InvalidGradient;
        }
        if (dx == 0 and dy == 0) return error.InvalidGradient;
        // To a corner, the line is upright to the diagonal between the
        // other two corners, as CSS draws it.
        const vx = if (dx != 0 and dy != 0) dx * h else dx;
        const vy = if (dx != 0 and dy != 0) dy * w else dy;
        angle = std.math.atan2(vx, -vy);
        first = 1;
    } else if (parseAngle(head)) |v| {
        angle = v;
        first = 1;
    }
    const sx = @sin(angle);
    const sy = -@cos(angle);
    // The line through the middle, long enough that the corners fall on
    // its ends' perpendiculars.
    const len = @abs(w * sx) + @abs(h * sy);
    const stops = try parseStops(a, args[first..], len);
    return .{
        .radial = false,
        .x1 = w / 2 - sx * len / 2,
        .y1 = h / 2 - sy * len / 2,
        .x2 = w / 2 + sx * len / 2,
        .y2 = h / 2 + sy * len / 2,
        .stops = stops,
    };
}

fn radial(a: Allocator, args: []const []const u8, w: f32, h: f32) Error!Gradient {
    var cx = w / 2;
    var cy = h / 2;
    var circle = false;
    var extent: enum { closest_side, farthest_side, closest_corner, farthest_corner, given } = .farthest_corner;
    var sizes: [2]f32 = undefined;
    var n_sizes: usize = 0;
    var first: usize = 0;
    const head = std.mem.trim(u8, args[0], " ");
    // The shape and position, when the first argument isn't a color stop.
    if (parseColor(firstWord(head)) == null) {
        first = 1;
        const at = std.mem.find(u8, head, "at ");
        var words = std.mem.tokenizeScalar(u8, head[0 .. at orelse head.len], ' ');
        while (words.next()) |word| {
            if (same(word, "circle")) circle = true else if (same(word, "ellipse")) circle = false else if (same(word, "closest-side")) {
                extent = .closest_side;
            } else if (same(word, "farthest-side")) {
                extent = .farthest_side;
            } else if (same(word, "closest-corner")) {
                extent = .closest_corner;
            } else if (same(word, "farthest-corner")) {
                extent = .farthest_corner;
            } else {
                if (n_sizes == 2) return error.InvalidGradient;
                sizes[n_sizes] = parseLength(word, if (n_sizes == 0) w else h) orelse return error.InvalidGradient;
                n_sizes += 1;
                extent = .given;
            }
        }
        if (at) |i| {
            var pos = std.mem.tokenizeScalar(u8, head[i + 3 ..], ' ');
            const px = pos.next() orelse return error.InvalidGradient;
            const py = pos.next() orelse "center";
            if (pos.next() != null) return error.InvalidGradient;
            cx = position(px, w, "left", "right") orelse return error.InvalidGradient;
            cy = position(py, h, "top", "bottom") orelse return error.InvalidGradient;
        }
    }
    const left = cx;
    const right = w - cx;
    const top = cy;
    const bottom = h - cy;
    var rx: f32 = 0;
    var ry: f32 = 0;
    switch (extent) {
        .given => {
            rx = sizes[0];
            ry = if (n_sizes == 2) sizes[1] else sizes[0];
            if (n_sizes == 1) circle = true;
        },
        .closest_side, .farthest_side => {
            const pick: *const fn (f32, f32) f32 = if (extent == .closest_side) minF else maxF;
            rx = pick(@abs(left), @abs(right));
            ry = pick(@abs(top), @abs(bottom));
            if (circle) {
                rx = pick(rx, ry);
                ry = rx;
            }
        },
        .closest_corner, .farthest_corner => {
            const pick: *const fn (f32, f32) f32 = if (extent == .closest_corner) minF else maxF;
            const dx = pick(@abs(left), @abs(right));
            const dy = pick(@abs(top), @abs(bottom));
            if (circle) {
                rx = @sqrt(dx * dx + dy * dy);
                ry = rx;
            } else {
                // The ellipse of the sides' proportions through the corner.
                rx = dx * std.math.sqrt2;
                ry = dy * std.math.sqrt2;
            }
        },
    }
    if (rx <= 0 or ry <= 0) return error.InvalidGradient;
    return .{ .radial = true, .cx = cx, .cy = cy, .rx = rx, .ry = ry, .stops = try parseStops(a, args[first..], rx) };
}

/// The stops of `args`, positions as fractions of `len`, missing ones
/// spread evenly as CSS does, transparent ones taking their neighbors'
/// color.
fn parseStops(a: Allocator, args: []const []const u8, len: f32) Error![]const Stop {
    var raw: std.ArrayList(struct { color: ?Color, at: ?f32 }) = .empty;
    for (args) |arg| {
        const t = std.mem.trim(u8, arg, " ");
        const end = colorEnd(t);
        const c = parseColor(t[0..end]) orelse return error.InvalidGradient;
        const clear = isTransparent(t[0..end]);
        var positions = std.mem.tokenizeScalar(u8, t[end..], ' ');
        var any = false;
        while (positions.next()) |p| {
            const v = parseLength(p, len) orelse return error.InvalidGradient;
            try raw.append(a, .{ .color = if (clear) null else c, .at = v / @max(len, 1e-6) });
            any = true;
        }
        if (!any) try raw.append(a, .{ .color = if (clear) null else c, .at = null });
    }
    if (raw.items.len < 2) return error.InvalidGradient;
    const items = raw.items;
    if (items[0].at == null) items[0].at = 0;
    if (items[items.len - 1].at == null) items[items.len - 1].at = 1;
    // Positions never go back, and missing ones spread between known ones.
    var last: f32 = items[0].at.?;
    var i: usize = 0;
    while (i < items.len) : (i += 1) {
        if (items[i].at) |v| {
            last = @max(last, v);
            items[i].at = last;
            continue;
        }
        var j = i;
        while (items[j].at == null) j += 1;
        const end = @max(last, items[j].at.?);
        const steps: f32 = @floatFromInt(j - i + 1);
        for (i..j) |k| items[k].at = last + (end - last) * @as(f32, @floatFromInt(k - i + 1)) / steps;
    }
    var out: std.ArrayList(Stop) = .empty;
    for (items, 0..) |it, k| {
        if (it.color) |c| {
            try out.append(a, .{ .at = it.at.?, .color = c });
            continue;
        }
        // Transparent: each neighbor's color, clear, on its side.
        const before = neighbor(items, k, -1);
        const after = neighbor(items, k, 1);
        const b = before orelse after orelse Color{ .r = 0, .g = 0, .b = 0 };
        try out.append(a, .{ .at = it.at.?, .color = .{ .r = b.r, .g = b.g, .b = b.b, .a = 0 } });
        if (after) |c| if (before != null and !std.meta.eql(c, b)) {
            try out.append(a, .{ .at = it.at.?, .color = .{ .r = c.r, .g = c.g, .b = c.b, .a = 0 } });
        };
    }
    return out.toOwnedSlice(a);
}

fn neighbor(items: anytype, k: usize, dir: i32) ?Color {
    var i: i64 = @as(i64, @intCast(k)) + dir;
    while (i >= 0 and i < items.len) : (i += dir) {
        if (items[@intCast(i)].color) |c| return c;
    }
    return null;
}

/// Splits `t` at the commas outside parentheses.
fn splitTop(a: Allocator, t: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var depth: usize = 0;
    var start: usize = 0;
    for (t, 0..) |c, i| switch (c) {
        '(' => depth += 1,
        ')' => depth -|= 1,
        ',' => if (depth == 0) {
            try out.append(a, t[start..i]);
            start = i + 1;
        },
        else => {},
    };
    if (std.mem.trim(u8, t[start..], " \t\n").len > 0 or out.items.len > 0) try out.append(a, t[start..]);
    return out.toOwnedSlice(a);
}

fn firstWord(t: []const u8) []const u8 {
    return t[0..colorEnd(t)];
}

/// Where the color a stop starts with ends: after its closing
/// parenthesis, or at the first space.
fn colorEnd(t: []const u8) usize {
    if (std.mem.findScalar(u8, t, '(')) |open| {
        if (std.mem.findScalarPos(u8, t, open, ')')) |close| {
            if (std.mem.findScalar(u8, t[0..open], ' ') == null) return close + 1;
        }
    }
    return std.mem.findScalar(u8, t, ' ') orelse t.len;
}

fn isTransparent(t: []const u8) bool {
    return same(t, "transparent");
}

pub fn parseColor(t: []const u8) ?Color {
    if (same(t, "transparent")) return .{ .r = 0, .g = 0, .b = 0, .a = 0 };
    if (same(t, "white")) return .hex(0xFFFFFF);
    if (same(t, "black")) return .hex(0x000000);
    if (t.len > 1 and t[0] == '#') {
        const hex = t[1..];
        var v: [8]u8 = undefined;
        switch (hex.len) {
            3, 4 => for (hex, 0..) |c, i| {
                v[2 * i] = c;
                v[2 * i + 1] = c;
            },
            6, 8 => @memcpy(v[0..hex.len], hex),
            else => return null,
        }
        const n = if (hex.len <= 4) hex.len * 2 else hex.len;
        var bytes: [4]u8 = .{ 0, 0, 0, 255 };
        for (0..n / 2) |i| bytes[i] = std.fmt.parseInt(u8, v[2 * i .. 2 * i + 2], 16) catch return null;
        return .{ .r = bytes[0], .g = bytes[1], .b = bytes[2], .a = bytes[3] };
    }
    for ([_][]const u8{ "rgba(", "rgb(" }) |func| if (std.mem.startsWith(u8, t, func) and t[t.len - 1] == ')') {
        var parts: [4]f32 = .{ 0, 0, 0, 1 };
        var n: usize = 0;
        var it = std.mem.tokenizeAny(u8, t[func.len .. t.len - 1], " ,/");
        while (it.next()) |p| : (n += 1) {
            if (n == 4) return null;
            const pct = std.mem.endsWith(u8, p, "%");
            const v = std.fmt.parseFloat(f32, if (pct) p[0 .. p.len - 1] else p) catch return null;
            parts[n] = if (pct) v / 100 * @as(f32, if (n == 3) 1 else 255) else v;
        }
        if (n < 3) return null;
        const byte = struct {
            fn f(v: f32) u8 {
                return @intFromFloat(std.math.clamp(@round(v), 0, 255));
            }
        }.f;
        return .{ .r = byte(parts[0]), .g = byte(parts[1]), .b = byte(parts[2]), .a = byte(parts[3] * 255) };
    };
    return null;
}

fn parseAngle(t: []const u8) ?f32 {
    const units = [_]struct { []const u8, f32 }{ .{ "deg", std.math.pi / 180.0 }, .{ "turn", 2 * std.math.pi }, .{ "rad", 1 } };
    for (units) |u| if (std.mem.endsWith(u8, t, u[0])) {
        const v = std.fmt.parseFloat(f32, t[0 .. t.len - u[0].len]) catch return null;
        return v * u[1];
    };
    return null;
}

/// A length: `%` of `whole`, or a number of design units (`px` allowed).
fn parseLength(t: []const u8, whole: f32) ?f32 {
    if (std.mem.endsWith(u8, t, "%")) {
        const v = std.fmt.parseFloat(f32, t[0 .. t.len - 1]) catch return null;
        return v / 100 * whole;
    }
    const digits = if (std.mem.endsWith(u8, t, "px")) t[0 .. t.len - 2] else t;
    const v = std.fmt.parseFloat(f32, digits) catch return null;
    return if (std.math.isFinite(v)) v else null;
}

fn position(t: []const u8, whole: f32, comptime start: []const u8, comptime end: []const u8) ?f32 {
    if (same(t, "center")) return whole / 2;
    if (same(t, start)) return 0;
    if (same(t, end)) return whole;
    return parseLength(t, whole);
}

fn same(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn minF(a: f32, b: f32) f32 {
    return @min(a, b);
}

fn maxF(a: f32, b: f32) f32 {
    return @max(a, b);
}

const testing = std.testing;

test "linear gradients run along CSS's line, stops spread and transparent fades its neighbors" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // To bottom by default, over a 200 × 100 box: a line down the middle.
    const down = (try parse(a, "linear-gradient(#FF0000, transparent 50%, #0000FF)", 200, 100))[0];
    try testing.expectApproxEqAbs(@as(f32, 100), down.x1, 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 0), down.y1, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 100), down.y2, 1e-4);
    // Transparent at 50% is red, clear, then blue, clear, in one place.
    try testing.expectEqual(@as(usize, 4), down.stops.len);
    try testing.expectEqual(Color{ .r = 255, .g = 0, .b = 0, .a = 0 }, down.stops[1].color);
    try testing.expectEqual(Color{ .r = 0, .g = 0, .b = 255, .a = 0 }, down.stops[2].color);
    try testing.expectApproxEqAbs(@as(f32, 0.5), down.stops[2].at, 1e-3);

    // 90deg runs left to right; unplaced stops share the room evenly.
    const right = (try parse(a, "linear-gradient(90deg, #000, rgb(255 0 0 / 50%), #fff 80%, white)", 200, 100))[0];
    try testing.expectApproxEqAbs(@as(f32, 0), right.x1, 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 200), right.x2, 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 0.4), right.stops[1].at, 1e-5);
    try testing.expectEqual(Color{ .r = 255, .g = 0, .b = 0, .a = 128 }, right.stops[1].color);

    // To a corner: the line is upright to the other diagonal, and long
    // enough that both corners lie on its ends' perpendiculars.
    const corner = (try parse(a, "linear-gradient(to bottom right, #000, #fff)", 200, 100))[0];
    try testing.expect(corner.x2 > corner.x1 and corner.y2 > corner.y1);
    const dx = corner.x2 - corner.x1;
    const dy = corner.y2 - corner.y1;
    // (200, -100), the other diagonal, is upright to the line.
    try testing.expectApproxEqAbs(@as(f32, 0), dx * 200 - dy * 100, 1e-2);
    try testing.expectApproxEqAbs(@as(f32, 0), ((200 - corner.x1) * dx + (100 - corner.y1) * dy) / (dx * dx + dy * dy) - 1, 1e-4);
}

test "radial gradients take sizes, extents and positions, layered first on top" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const layers = try parse(a, "radial-gradient(95% 60% at 50% 105%, #E2001ABF, transparent), radial-gradient(circle closest-side, #000, #fff)", 200, 100);
    try testing.expectEqual(@as(usize, 2), layers.len);
    // The last listed is drawn first, at the bottom.
    try testing.expectApproxEqAbs(@as(f32, 50), layers[0].rx, 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 50), layers[0].ry, 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 190), layers[1].rx, 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 60), layers[1].ry, 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 105), layers[1].cy, 1e-3);

    // Extents measure from the center to the box's sides and corners: at
    // (20, 30) in 200 × 100 those are 20 and 180 across, 30 and 70 down.
    const at = " at 20px 30, #000, #fff)";
    const Radii = struct { f32, f32 };
    const cases = [_]struct { []const u8, Radii }{
        .{ "radial-gradient(farthest-side" ++ at, .{ 180, 70 } },
        .{ "radial-gradient(circle farthest-side" ++ at, .{ 180, 180 } },
        .{ "radial-gradient(circle closest-side" ++ at, .{ 20, 20 } },
        .{ "radial-gradient(closest-corner" ++ at, .{ 20 * std.math.sqrt2, 30 * std.math.sqrt2 } },
        .{ "radial-gradient(circle closest-corner" ++ at, .{ @sqrt(20.0 * 20 + 30 * 30), @sqrt(20.0 * 20 + 30 * 30) } },
        .{ "radial-gradient(circle farthest-corner" ++ at, .{ @sqrt(180.0 * 180 + 70 * 70), @sqrt(180.0 * 180 + 70 * 70) } },
        .{ "radial-gradient(ellipse" ++ at, .{ 180 * std.math.sqrt2, 70 * std.math.sqrt2 } },
        // One length is a circle; a second percentage is of the height.
        .{ "radial-gradient(40px at left bottom, #000, #fff)", .{ 40, 40 } },
        .{ "radial-gradient(10% 10%, #000, #fff)", .{ 20, 10 } },
    };
    for (cases) |case| {
        const g = (try parse(a, case[0], 200, 100))[0];
        errdefer std.debug.print("{s}: rx {d}, ry {d}\n", .{ case[0], g.rx, g.ry });
        try testing.expectApproxEqAbs(case[1][0], g.rx, 1e-3);
        try testing.expectApproxEqAbs(case[1][1], g.ry, 1e-3);
    }
    const corner = (try parse(a, "radial-gradient(40px at left bottom, #000, #fff)", 200, 100))[0];
    try testing.expectEqual(@as(f32, 0), corner.cx);
    try testing.expectEqual(@as(f32, 100), corner.cy);

    try testing.expect(valid(""));
    try testing.expect(!valid("radial-gradient(1px 2px 3px, #000, #fff)"));
    try testing.expect(!valid("radial-gradient(circle at 1 2 3, #000, #fff)"));
    try testing.expect(!valid("radial-gradient(closest-side at 0 0, #000, #fff)"));
    try testing.expect(valid("linear-gradient(123deg, #fff2ed 5%, #e9ecff 92%)"));
    try testing.expect(!valid("linear-gradient(#fff)"));
    try testing.expect(!valid("conic-gradient(#fff, #000)"));
    try testing.expect(!valid("linear-gradient(to nowhere, #fff, #000)"));
}
