//! Lays out a text layer's lines, as the canvas, SVG export and the web
//! editor draw them: a line per `\n`, and with `wrap` more lines where the
//! next word no longer fits the box, breaking after spaces and after a
//! hyphen inside a word, as CSS does, and at a soft hyphen (U+00AD, HTML's
//! `&shy;`), drawn as `-` only where a line breaks at it. The first line has
//! `text_indent` less room. With `strong_weight` set, `**…**` marks runs drawn at that weight,
//! the markers left out, so a sentence can hold a bold word.
//!
//! Widths come from the caller's `Measure`, in whatever units it measures
//! in; the box's width and the indent are given in the same units.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Shape = @import("document.zig").Shape;

/// Part of a line drawn in one weight, `x` from the line's start.
pub const Segment = struct { text: []const u8, strong: bool, x: f32, w: f32 };

/// `w` leaves out the spaces a wrapped line ends in, as CSS hangs them.
pub const Line = struct { segments: []const Segment, w: f32 };

pub const Measure = struct {
    ctx: *const anyopaque,
    width: *const fn (ctx: *const anyopaque, text: []const u8, strong: bool) f32,

    fn of(m: Measure, text: []const u8, strong: bool) f32 {
        return if (text.len == 0) 0 else m.width(m.ctx, text, strong);
    }
};

/// The runs of `s.text`: its markup taken out when `strong_weight` is set.
const Run = struct { text: []const u8, strong: bool };

/// A soft hyphen: where a word may break, with a hyphen drawn if it does.
const shy = "\u{AD}";

/// The lines of text shape `s` in a box `width` wide, the first indented
/// by `indent`, allocated with `a`.
pub fn layout(a: Allocator, s: Shape, width: f32, indent: f32, m: Measure) Allocator.Error![]Line {
    var runs: std.ArrayList(Run) = .empty;
    if (s.strong_weight > 0) {
        var strong = false;
        var it = std.mem.splitSequence(u8, s.text, "**");
        while (it.next()) |t| : (strong = !strong) {
            if (t.len > 0) try runs.append(a, .{ .text = t, .strong = strong });
        }
    } else try runs.append(a, .{ .text = s.text, .strong = false });

    var lines: std.ArrayList(Line) = .empty;
    var b: Builder = .{ .a = a, .m = m, .lines = &lines };
    for (runs.items) |run| {
        var paras = std.mem.splitScalar(u8, run.text, '\n');
        var first = true;
        while (paras.next()) |para| : (first = false) {
            if (!first) try b.endLine(false);
            var rest = para;
            while (rest.len > 0) {
                // Spaces join what comes before them: a line can't break
                // in front of them.
                const spaces = rest.len - std.mem.trimStart(u8, rest, " ").len;
                if (spaces > 0) {
                    try b.parts.append(a, .{ .text = rest[0..spaces], .strong = run.strong });
                    b.width += try b.measure(rest[0..spaces], run.strong, false);
                    rest = rest[spaces..];
                    continue;
                }
                const n = atomLength(rest);
                const atom = rest[0..n];
                rest = rest[n..];
                if (s.wrap and b.parts.items.len > 0) {
                    const room = width - if (lines.items.len == 0) indent else 0;
                    const content = std.mem.trimEnd(u8, atom, " \r");
                    // Broken at a soft hyphen, the line ends in a hyphen.
                    const hyphen = std.mem.endsWith(u8, content, shy);
                    if (b.width + try b.measure(content, run.strong, hyphen) > room + 0.01) try b.endLine(true);
                }
                try b.parts.append(a, .{ .text = atom, .strong = run.strong });
                b.width += try b.measure(atom, run.strong, false);
            }
        }
    }
    try b.endLine(false);
    return lines.toOwnedSlice(a);
}

const Builder = struct {
    a: Allocator,
    m: Measure,
    lines: *std.ArrayList(Line),
    parts: std.ArrayList(Run) = .empty,
    /// Of the parts so far, trailing spaces included.
    width: f32 = 0,

    /// The width of `text` as drawn: without its soft hyphens, and with a
    /// hyphen after it when `hyphen`.
    fn measure(b: *Builder, text: []const u8, strong: bool, hyphen: bool) Allocator.Error!f32 {
        if (!hyphen and std.mem.find(u8, text, shy) == null) return b.m.of(text, strong);
        return b.m.of(try drawn(b.a, text, hyphen), strong);
    }

    /// Ends the line with the parts so far, joined into segments of one
    /// weight; `soft` when it breaks to wrap, which drops its last spaces.
    fn endLine(b: *Builder, soft: bool) Allocator.Error!void {
        var segments: std.ArrayList(Segment) = .empty;
        for (b.parts.items) |p| {
            if (segments.items.len > 0) {
                const last = &segments.items[segments.items.len - 1];
                if (last.strong == p.strong and last.text.ptr + last.text.len == p.text.ptr) {
                    last.text = last.text.ptr[0 .. last.text.len + p.text.len];
                    continue;
                }
            }
            try segments.append(b.a, .{ .text = p.text, .strong = p.strong, .x = 0, .w = 0 });
        }
        b.parts.clearRetainingCapacity();
        b.width = 0;
        // A trailing `\r` of a Windows line end is not drawn.
        if (segments.items.len > 0) {
            const last = &segments.items[segments.items.len - 1];
            last.text = std.mem.trimEnd(u8, last.text, if (soft) " \r" else "\r");
            if (last.text.len == 0) segments.items.len -= 1;
        }
        for (segments.items, 0..) |*sg, i| {
            const hyphen = soft and i + 1 == segments.items.len and std.mem.endsWith(u8, sg.text, shy);
            if (hyphen or std.mem.find(u8, sg.text, shy) != null) sg.text = try drawn(b.a, sg.text, hyphen);
        }
        var x: f32 = 0;
        for (segments.items) |*sg| {
            sg.x = x;
            sg.w = b.m.of(sg.text, sg.strong);
            x += sg.w;
        }
        try b.lines.append(b.a, .{ .segments = try segments.toOwnedSlice(b.a), .w = x });
    }
};

/// `text` without its soft hyphens, ending in a hyphen when `hyphen`.
fn drawn(a: Allocator, text: []const u8, hyphen: bool) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitSequence(u8, text, shy);
    while (it.next()) |part| try out.appendSlice(a, part);
    if (hyphen) try out.append(a, '-');
    return out.toOwnedSlice(a);
}

/// Bytes of `t`, which starts with a word, up to the next place a line
/// may break: the word with the spaces after it, or the word up to a
/// hyphen followed by a letter or a soft hyphen.
fn atomLength(t: []const u8) usize {
    var i: usize = 0;
    while (i < t.len and t[i] != ' ') : (i += 1) {
        if (std.mem.startsWith(u8, t[i..], shy) and i + shy.len < t.len and t[i + shy.len] != ' ') return i + shy.len;
        if (t[i] == '-' and i > 0 and i + 1 < t.len and std.ascii.isAlphabetic(t[i + 1])) return i + 1;
    }
    while (i < t.len and t[i] == ' ') i += 1;
    return i;
}

/// A measure for when no font is at hand, such as SVG export: an average
/// advance per character, wider when strong, plus the letter spacing.
pub fn estimate(s: *const Shape) Measure {
    return .{ .ctx = s, .width = struct {
        fn f(ctx: *const anyopaque, text: []const u8, strong: bool) f32 {
            const sh: *const Shape = @ptrCast(@alignCast(ctx));
            const n: f32 = @floatFromInt(std.unicode.utf8CountCodepoints(text) catch text.len);
            const weight = if (strong) sh.strong_weight else sh.font_weight;
            const advance = sh.font_size * (0.5 + 0.06 * std.math.clamp((weight - 400) / 300, -1, 1));
            return n * (advance + sh.letter_spacing);
        }
    }.f };
}

const testing = std.testing;

/// Every character 1 wide, strong ones 2.
fn fixed(_: *const anyopaque, text: []const u8, strong: bool) f32 {
    return @as(f32, @floatFromInt(text.len)) * @as(f32, if (strong) 2 else 1);
}

fn texts(lines: []const Line, out: *std.ArrayList(u8), a: Allocator) ![]const u8 {
    for (lines, 0..) |l, i| {
        if (i > 0) try out.append(a, '|');
        for (l.segments) |sg| {
            if (sg.strong) try out.appendSlice(a, "*");
            try out.appendSlice(a, sg.text);
            if (sg.strong) try out.appendSlice(a, "*");
        }
    }
    return out.items;
}

test "wrapped lines break after spaces and hyphens, the first one indented" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m: Measure = .{ .ctx = undefined, .width = fixed };
    var out: std.ArrayList(u8) = .empty;
    const s: Shape = .{ .id = 0, .kind = .text, .name = "", .x = 0, .y = 0, .w = 10, .h = 0, .text = "ab cd fern Links-extreme\nx", .wrap = true };
    // 10 wide, the first line 4 of it: "ab " fits, "ab cd" doesn't.
    const lines = try layout(a, s, 10, 6, m);
    try testing.expectEqualStrings("ab|cd fern|Links-|extreme|x", try texts(lines, &out, a));
    // The space a wrapped line ends in doesn't count toward its width.
    try testing.expectEqual(@as(f32, 2), lines[0].w);
    try testing.expectEqual(@as(f32, 7), lines[1].w);

    // Without wrap, a line per `\n`, spaces kept.
    var nowrap = s;
    nowrap.wrap = false;
    nowrap.text = "ab cd \r\n\nef";
    out.clearRetainingCapacity();
    const kept = try layout(a, nowrap, 3, 0, m);
    try testing.expectEqualStrings("ab cd ||ef", try texts(kept, &out, a));
    try testing.expectEqual(@as(f32, 6), kept[0].w);
}

test "a soft hyphen breaks a word with a hyphen, and is drawn as nothing elsewhere" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m: Measure = .{ .ctx = undefined, .width = fixed };
    var out: std.ArrayList(u8) = .empty;
    // "every-" is 6 wide with its hyphen, all that fits.
    const s: Shape = .{ .id = 0, .kind = .text, .name = "", .x = 0, .y = 0, .w = 6, .h = 0, .text = "every" ++ shy ++ "body", .wrap = true };
    const lines = try layout(a, s, 6, 0, m);
    try testing.expectEqualStrings("every-|body", try texts(lines, &out, a));
    try testing.expectEqual(@as(f32, 6), lines[0].w);
    // Room for it all: no hyphen at all.
    out.clearRetainingCapacity();
    try testing.expectEqualStrings("everybody", try texts(try layout(a, s, 9, 0, m), &out, a));
}

test "strong runs keep their weight across lines and leave their markers out" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m: Measure = .{ .ctx = undefined, .width = fixed };
    var out: std.ArrayList(u8) = .empty;
    const s: Shape = .{ .id = 0, .kind = .text, .name = "", .x = 0, .y = 0, .w = 0, .h = 0, .text = "**Top story** now live", .strong_weight = 700, .wrap = true };
    const lines = try layout(a, s, 14, 0, m);
    // "Top story " is 20 wide strong: "Top " (8) fits, "story" (10) doesn't.
    try testing.expectEqualStrings("*Top*|*story* now|live", try texts(lines, &out, a));
    try testing.expectEqual(@as(f32, 10), lines[1].segments[1].x);
    try testing.expectEqual(@as(f32, 14), lines[1].w);

    // Without a strong weight the markers are plain text.
    var plain = s;
    plain.strong_weight = 0;
    plain.wrap = false;
    out.clearRetainingCapacity();
    try testing.expectEqualStrings("**Top story** now live", try texts(try layout(a, plain, 0, 0, m), &out, a));
}
