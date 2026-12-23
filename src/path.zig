//! SVG path data, the `path` of a vector layer: `M`, `L`, `H`, `V`, `C`,
//! `S`, `Q`, `T`, `A` and `Z`, each also lowercase (relative), as in
//! the `d` attribute of SVG. `Parser` reads it into absolute segments, with
//! `H` and `V` as lines, `S` and `T` with their control points worked out
//! and arcs as cubic curves, so every consumer handles four kinds of
//! segment. `write` writes them back mapped by an affine transform.

const std = @import("std");
const Writer = std.Io.Writer;

pub const Point = struct {
    x: f32,
    y: f32,
};

pub const Segment = union(enum) {
    move: Point,
    line: Point,
    quad: struct { c: Point, p: Point },
    cubic: struct { c1: Point, c2: Point, p: Point },
    close,
};

/// x' = a x + c y + tx and y' = b x + d y + ty.
pub const Affine = struct {
    a: f32 = 1,
    b: f32 = 0,
    c: f32 = 0,
    d: f32 = 1,
    tx: f32 = 0,
    ty: f32 = 0,

    pub fn apply(t: Affine, p: Point) Point {
        return .{ .x = t.a * p.x + t.c * p.y + t.tx, .y = t.b * p.x + t.d * p.y + t.ty };
    }

    /// Scales by `sx`, `sy`, then moves by `x`, `y`.
    pub fn box(x: f32, y: f32, sx: f32, sy: f32) Affine {
        return .{ .a = sx, .d = sy, .tx = x, .ty = y };
    }
};

pub const Error = error{InvalidPath};

pub const Parser = struct {
    s: []const u8,
    i: usize = 0,
    cmd: u8 = 0,
    cur: Point = .{ .x = 0, .y = 0 },
    start: Point = .{ .x = 0, .y = 0 },
    /// The last curve's second control point, for `S` and `T`.
    ctrl: ?Point = null,
    /// The kind of that curve, `C` or `Q`.
    last: u8 = 0,
    /// Curves an arc became, still to hand out.
    queue: [4]Segment = undefined,
    queued: u8 = 0,
    taken: u8 = 0,

    pub fn init(s: []const u8) Parser {
        return .{ .s = s };
    }

    /// The next segment in absolute coordinates, or null at the end.
    pub fn next(p: *Parser) Error!?Segment {
        if (p.taken < p.queued) {
            p.taken += 1;
            return p.queue[p.taken - 1];
        }
        p.skipSpace();
        if (p.i >= p.s.len) return null;
        const ch = p.s[p.i];
        if (std.ascii.isAlphabetic(ch)) {
            if (std.mem.findScalar(u8, "MmLlHhVvCcSsQqTtAaZz", ch) == null) return error.InvalidPath;
            p.cmd = ch;
            p.i += 1;
        } else if (p.cmd == 0 or p.cmd == 'Z' or p.cmd == 'z') {
            return error.InvalidPath;
        } else {
            // Numbers after a command repeat it; after a move, as lines.
            p.skipComma();
            if (p.cmd == 'M') p.cmd = 'L' else if (p.cmd == 'm') p.cmd = 'l';
        }
        const rel = std.ascii.isLower(p.cmd);
        const o: Point = if (rel) p.cur else .{ .x = 0, .y = 0 };
        const upper = std.ascii.toUpper(p.cmd);
        // `S` and `T` mirror the last control point only after their kind.
        const smooth = p.ctrl;
        p.ctrl = null;
        switch (upper) {
            'Z' => {
                p.cur = p.start;
                return .close;
            },
            'M' => {
                const pt = try p.point(o);
                p.cur = pt;
                p.start = pt;
                return .{ .move = pt };
            },
            'L' => {
                p.cur = try p.point(o);
                return .{ .line = p.cur };
            },
            'H' => {
                p.cur = .{ .x = try p.number() + o.x, .y = p.cur.y };
                return .{ .line = p.cur };
            },
            'V' => {
                p.cur = .{ .x = p.cur.x, .y = try p.number() + o.y };
                return .{ .line = p.cur };
            },
            'C', 'S' => {
                const c1 = if (upper == 'C') try p.point(o) else reflect(smooth, p.cur, p.last, 'C');
                const c2 = try p.point(o);
                const end = try p.point(o);
                p.cur = end;
                p.ctrl = c2;
                p.last = 'C';
                return .{ .cubic = .{ .c1 = c1, .c2 = c2, .p = end } };
            },
            'Q', 'T' => {
                const c = if (upper == 'Q') try p.point(o) else reflect(smooth, p.cur, p.last, 'Q');
                const end = try p.point(o);
                p.cur = end;
                p.ctrl = c;
                p.last = 'Q';
                return .{ .quad = .{ .c = c, .p = end } };
            },
            'A' => {
                const rx = try p.number();
                const ry = try p.number();
                const angle = try p.number();
                const large = try p.flag();
                const sweep = try p.flag();
                const end = try p.point(o);
                const from = p.cur;
                p.cur = end;
                p.queued = arc(&p.queue, from, rx, ry, angle, large, sweep, end);
                p.taken = 0;
                if (p.queued == 0) return .{ .line = end };
                p.taken = 1;
                return p.queue[0];
            },
            else => unreachable,
        }
    }

    fn reflect(ctrl: ?Point, cur: Point, last: u8, kind: u8) Point {
        const c = ctrl orelse return cur;
        if (last != kind) return cur;
        return .{ .x = 2 * cur.x - c.x, .y = 2 * cur.y - c.y };
    }

    fn skipSpace(p: *Parser) void {
        while (p.i < p.s.len and std.ascii.isWhitespace(p.s[p.i])) p.i += 1;
    }

    fn skipComma(p: *Parser) void {
        p.skipSpace();
        if (p.i < p.s.len and p.s[p.i] == ',') p.i += 1;
        p.skipSpace();
    }

    fn point(p: *Parser, o: Point) Error!Point {
        const x = try p.number();
        const y = try p.number();
        return .{ .x = x + o.x, .y = y + o.y };
    }

    fn flag(p: *Parser) Error!bool {
        p.skipComma();
        if (p.i >= p.s.len) return error.InvalidPath;
        const ch = p.s[p.i];
        if (ch != '0' and ch != '1') return error.InvalidPath;
        p.i += 1;
        return ch == '1';
    }

    /// A number: sign, digits, a fraction and an exponent, as SVG writes
    /// them, so `.5.5` is two numbers.
    fn number(p: *Parser) Error!f32 {
        p.skipComma();
        const begin = p.i;
        if (p.i < p.s.len and (p.s[p.i] == '-' or p.s[p.i] == '+')) p.i += 1;
        var digits: usize = 0;
        while (p.i < p.s.len and std.ascii.isDigit(p.s[p.i])) : (digits += 1) p.i += 1;
        if (p.i < p.s.len and p.s[p.i] == '.') {
            p.i += 1;
            while (p.i < p.s.len and std.ascii.isDigit(p.s[p.i])) : (digits += 1) p.i += 1;
        }
        if (digits == 0) return error.InvalidPath;
        if (p.i < p.s.len and (p.s[p.i] == 'e' or p.s[p.i] == 'E')) {
            var j = p.i + 1;
            if (j < p.s.len and (p.s[j] == '-' or p.s[j] == '+')) j += 1;
            if (j < p.s.len and std.ascii.isDigit(p.s[j])) {
                while (j < p.s.len and std.ascii.isDigit(p.s[j])) j += 1;
                p.i = j;
            }
        }
        const v = std.fmt.parseFloat(f32, p.s[begin..p.i]) catch return error.InvalidPath;
        if (!std.math.isFinite(v)) return error.InvalidPath;
        return v;
    }
};

/// The arc from `from` to `to` as up to four cubic curves in `out`, as
/// the SVG implementation notes draw it; 0 when it is a straight line.
fn arc(out: *[4]Segment, from: Point, rx_in: f32, ry_in: f32, angle_deg: f32, large: bool, sweep: bool, to: Point) u8 {
    if (from.x == to.x and from.y == to.y) return 0;
    var rx = @abs(rx_in);
    var ry = @abs(ry_in);
    if (rx == 0 or ry == 0) return 0;
    const phi = angle_deg * std.math.pi / 180;
    const cos = @cos(phi);
    const sin = @sin(phi);
    const dx2 = (from.x - to.x) / 2;
    const dy2 = (from.y - to.y) / 2;
    const x1p = cos * dx2 + sin * dy2;
    const y1p = -sin * dx2 + cos * dy2;
    const lambda = x1p * x1p / (rx * rx) + y1p * y1p / (ry * ry);
    if (lambda > 1) {
        rx *= @sqrt(lambda);
        ry *= @sqrt(lambda);
    }
    const num = rx * rx * ry * ry - rx * rx * y1p * y1p - ry * ry * x1p * x1p;
    const den = rx * rx * y1p * y1p + ry * ry * x1p * x1p;
    const sign: f32 = if (large != sweep) 1 else -1;
    const factor = sign * @sqrt(@max(0, num / den));
    const mid_x = factor * rx * y1p / ry;
    const mid_y = factor * -ry * x1p / rx;
    const cx = cos * mid_x - sin * mid_y + (from.x + to.x) / 2;
    const cy = sin * mid_x + cos * mid_y + (from.y + to.y) / 2;
    const ux = (x1p - mid_x) / rx;
    const uy = (y1p - mid_y) / ry;
    const vx = (-x1p - mid_x) / rx;
    const vy = (-y1p - mid_y) / ry;
    const theta1 = std.math.atan2(uy, ux);
    var turn = std.math.atan2(ux * vy - uy * vx, ux * vx + uy * vy);
    if (!sweep and turn > 0) turn -= 2 * std.math.pi;
    if (sweep and turn < 0) turn += 2 * std.math.pi;
    const n: u8 = @intFromFloat(std.math.clamp(@ceil(@abs(turn) / (std.math.pi / 2.0) - 1e-4), 1, 4));
    const delta = turn / @as(f32, @floatFromInt(n));
    const t = 4.0 / 3.0 * @tan(delta / 4);
    const map = struct {
        fn f(u: f32, v: f32, c: [6]f32) Point {
            return .{ .x = c[0] + c[2] * u * c[4] - c[3] * v * c[5], .y = c[1] + c[2] * u * c[5] + c[3] * v * c[4] };
        }
    }.f;
    const k = [6]f32{ cx, cy, rx, ry, cos, sin };
    var a = theta1;
    for (0..n) |i| {
        const b = a + delta;
        const ca = @cos(a);
        const sa = @sin(a);
        const cb = @cos(b);
        const sb = @sin(b);
        const end = if (i == n - 1) to else map(cb, sb, k);
        out[i] = .{ .cubic = .{ .c1 = map(ca - t * sa, sa + t * ca, k), .c2 = map(cb + t * sb, sb - t * cb, k), .p = end } };
        a = b;
    }
    return n;
}

/// Whether `d` is path data `Parser` reads to the end.
pub fn valid(d: []const u8) bool {
    var p: Parser = .init(d);
    while (p.next() catch return false) |_| {}
    return true;
}

/// Writes `d` in absolute `M`, `L`, `Q`, `C` and `Z` commands with every
/// point mapped by `t`, its numbers rounded to `decimals` places.
pub fn write(w: *Writer, d: []const u8, t: Affine, decimals: u8) (Writer.Error || Error)!void {
    var p: Parser = .init(d);
    while (try p.next()) |seg| try writeSegment(w, seg, t, decimals);
}

pub fn writeSegment(w: *Writer, seg: Segment, t: Affine, decimals: u8) Writer.Error!void {
    switch (seg) {
        .move => |pt| try writeCmd(w, 'M', &.{t.apply(pt)}, decimals),
        .line => |pt| try writeCmd(w, 'L', &.{t.apply(pt)}, decimals),
        .quad => |q| try writeCmd(w, 'Q', &.{ t.apply(q.c), t.apply(q.p) }, decimals),
        .cubic => |c| try writeCmd(w, 'C', &.{ t.apply(c.c1), t.apply(c.c2), t.apply(c.p) }, decimals),
        .close => try w.writeByte('Z'),
    }
}

fn writeCmd(w: *Writer, cmd: u8, pts: []const Point, decimals: u8) Writer.Error!void {
    try w.writeByte(cmd);
    for (pts, 0..) |pt, i| {
        if (i > 0) try w.writeByte(' ');
        try writeNumber(w, pt.x, decimals);
        try w.writeByte(' ');
        try writeNumber(w, pt.y, decimals);
    }
}

/// `v` rounded to `decimals` places, without trailing zeros or "-0".
pub fn writeNumber(w: *Writer, v: f32, decimals: u8) Writer.Error!void {
    const scale = std.math.pow(f64, 10, @floatFromInt(decimals));
    const x: f64 = if (std.math.isFinite(v)) @round(@as(f64, v) * scale) / scale else 0;
    try w.print("{d}", .{if (x == 0) 0 else x});
}

// ---- tests ---------------------------------------------------------------

const testing = std.testing;

fn expectWritten(d: []const u8, t: Affine, expected: []const u8) !void {
    var buf: [512]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try write(&w, d, t, 3);
    try testing.expectEqualStrings(expected, w.buffered());
}

test "relative, shorthand and repeated commands come out absolute" {
    // h/v relative to the current point, numbers after m as lines, S
    // mirroring the last C's control point, T mirroring the last Q control point.
    try expectWritten("m10 10 5 0 h5 v-10 z", .{}, "M10 10L15 10L20 10L20 0Z");
    try expectWritten("M0 0C0 10 10 10 10 0S20-10 20 0", .{}, "M0 0C0 10 10 10 10 0C10 -10 20 -10 20 0");
    try expectWritten("M0 0Q5 10 10 0T20 0", .{}, "M0 0Q5 10 10 0Q15 -10 20 0");
    // `S` after a line has no control point to mirror: it uses the point.
    try expectWritten("M0 0L10 0S20 5 20 0", .{}, "M0 0L10 0C10 0 20 5 20 0");
    // Compact numbers: .5.5 is two numbers, 1e1 an exponent, -1 a new one.
    try expectWritten("M.5.5l1e1-1", .{}, "M0.5 0.5L10.5 -0.5");
}

test "points map through the transform" {
    try expectWritten("M0 0L1 0.5L0 1Z", .box(10, 20, 100, 40), "M10 20L110 40L10 60Z");
}

test "arcs become cubic curves through the same end points" {
    // A half circle of radius 10 from (0, 10) to (20, 10) over the top.
    var p: Parser = .init("M0 10A10 10 0 0 1 20 10");
    _ = try p.next();
    var count: usize = 0;
    var last: Point = undefined;
    var top: f32 = std.math.inf(f32);
    while (try p.next()) |seg| : (count += 1) {
        const c = seg.cubic;
        last = c.p;
        top = @min(top, c.p.y);
    }
    try testing.expectEqual(@as(usize, 2), count);
    try testing.expectEqual(Point{ .x = 20, .y = 10 }, last);
    // The middle point is the circle's top, (10, 0).
    try testing.expectApproxEqAbs(@as(f32, 0), top, 1e-4);

    // Radii too small to reach the end grow until they do, as SVG says:
    // radius 1 between points 20 apart is the same half circle, and
    // sweep 0 takes it under instead of over.
    for ([_]struct { []const u8, f32 }{ .{ "M0 10A1 1 0 0 1 20 10", 0 }, .{ "M0 10A1 1 0 0 0 20 10", 20 } }) |case| {
        var q: Parser = .init(case[0]);
        _ = try q.next();
        const first = (try q.next()).?.cubic;
        const second = (try q.next()).?.cubic;
        try testing.expectEqual(@as(?Segment, null), try q.next());
        try testing.expectApproxEqAbs(@as(f32, 10), first.p.x, 1e-4);
        try testing.expectApproxEqAbs(case[1], first.p.y, 1e-4);
        try testing.expectEqual(Point{ .x = 20, .y = 10 }, second.p);
    }
}

test "malformed path data is refused" {
    try testing.expect(valid("M0 0L1 1Z"));
    try testing.expect(valid(""));
    try testing.expect(!valid("0 0L1 1"));
    try testing.expect(!valid("M0"));
    try testing.expect(!valid("M0 0X1 1"));
    try testing.expect(!valid("M0 0A1 1 0 2 0 1 1"));
    try testing.expect(!valid("M0 0Z 1 1"));
}
