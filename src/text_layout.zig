//! Lays out a text layer's lines, as the canvas, SVG export and the web
//! editor draw them: a line per `\n`, and with `wrap` more lines where the
//! next word no longer fits the box, breaking after spaces and after a
//! hyphen inside a word, as CSS does, and at a soft hyphen (U+00AD, HTML's
//! `&shy;`), drawn as `-` only where a line breaks at it. The first line has
//! `text_indent` less room. With `strong_weight` set, `**…**` marks runs drawn at that weight,
//! the markers left out, so a sentence can hold a bold word. With
//! `underline_thickness` set, `__…__` marks underlined runs. `{{name}}`
//! leaves room for an inline mark, such as a dot before a link: a layer
//! the caller knows by that name (`Measure.mark`), as wide as the room,
//! kept on one line with the word after it.
//!
//! Widths come from the caller's `Measure`, in whatever units it measures
//! in; the box's width and the indent are given in the same units.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Shape = @import("document.zig").Shape;

/// Part of a line drawn in one weight, `x` from the line's start.
/// A mark's segment leaves room for it: its `text` is the mark's name.
pub const Segment = struct { text: []const u8, strong: bool, underline: bool = false, mark: bool = false, x: f32, w: f32 };

/// `w` leaves out the spaces a wrapped line ends in, as CSS hangs them.
pub const Line = struct { segments: []const Segment, w: f32 };

pub const Measure = struct {
    ctx: *const anyopaque,
    width: *const fn (ctx: *const anyopaque, text: []const u8, strong: bool) f32,
    /// The width of the inline mark `name`, or null when there is none,
    /// which leaves `{{name}}` as written.
    mark: ?*const fn (ctx: *const anyopaque, name: []const u8) ?f32 = null,

    fn of(m: Measure, text: []const u8, strong: bool) f32 {
        return if (text.len == 0) 0 else m.width(m.ctx, text, strong);
    }

    fn markWidth(m: Measure, name: []const u8) ?f32 {
        const f = m.mark orelse return null;
        return f(m.ctx, name);
    }
};

/// The runs of `s.text`, its markup taken out; a mark's `text` is its name.
const Run = struct { text: []const u8, strong: bool, underline: bool = false, mark: bool = false };

/// `s.text` split at its markup: `**` with `strong_weight` set, `__` with
/// `underline_thickness` set, and `{{name}}` where `m` knows the mark.
fn runsOf(a: Allocator, s: Shape, m: Measure) Allocator.Error![]Run {
    var runs: std.ArrayList(Run) = .empty;
    var strong = false;
    var underline = false;
    var start: usize = 0;
    var i: usize = 0;
    const t = s.text;
    while (i < t.len) {
        var skip: usize = 0;
        var mark: ?[]const u8 = null;
        if (s.strong_weight > 0 and std.mem.startsWith(u8, t[i..], "**")) {
            skip = 2;
        } else if (s.underline_thickness > 0 and std.mem.startsWith(u8, t[i..], "__")) {
            skip = 2;
        } else if (std.mem.startsWith(u8, t[i..], "{{")) {
            if (std.mem.find(u8, t[i + 2 ..], "}}")) |end| {
                const name = t[i + 2 ..][0..end];
                if (m.markWidth(name) != null) {
                    mark = name;
                    skip = end + 4;
                }
            }
        }
        if (skip == 0) {
            i += 1;
            continue;
        }
        if (i > start) try runs.append(a, .{ .text = t[start..i], .strong = strong, .underline = underline });
        if (mark) |name| {
            try runs.append(a, .{ .text = name, .strong = strong, .underline = underline, .mark = true });
        } else if (t[i] == '*') strong = !strong else underline = !underline;
        i += skip;
        start = i;
    }
    if (start < t.len) try runs.append(a, .{ .text = t[start..], .strong = strong, .underline = underline });
    return runs.toOwnedSlice(a);
}

/// A soft hyphen: where a word may break, with a hyphen drawn if it does.
const shy = "\u{AD}";

/// The lines of text shape `s` in a box `width` wide, the first indented
/// by `indent`, allocated with `a`.
pub fn layout(a: Allocator, s: Shape, width: f32, indent: f32, m: Measure) Allocator.Error![]Line {
    const runs = try runsOf(a, s, m);

    // The paragraphs, between `\n`s: their spaces and atoms, the words
    // with what follows them up to where a line may break.
    var paras: std.ArrayList(std.ArrayList(Part)) = .empty;
    try paras.append(a, .empty);
    var b: Builder = .{ .a = a, .m = m, .lines = undefined };
    for (runs) |run| {
        var it = std.mem.splitScalar(u8, run.text, '\n');
        var first = true;
        while (it.next()) |para| : (first = false) {
            if (!first) try paras.append(a, .empty);
            const parts = &paras.items[paras.items.len - 1];
            var rest = if (run.mark) "" else para;
            if (run.mark) {
                // A mark is a word of its own width.
                const w = m.markWidth(run.text).?;
                try b.add(parts, .{ .runs = try a.dupe(Run, &.{run}), .atom = true, .hyphen = false, .w = w, .fit = w }, true);
            }
            var start = true;
            while (rest.len > 0) : (start = false) {
                // Spaces join what comes before them: a line can't break
                // in front of them.
                const spaces = rest.len - std.mem.trimStart(u8, rest, " ").len;
                const n = if (spaces > 0) spaces else atomLength(rest);
                const text = rest[0..n];
                rest = rest[n..];
                const content = std.mem.trimEnd(u8, text, " \r");
                // Broken at a soft hyphen, the line ends in a hyphen.
                const hyphen = spaces == 0 and std.mem.endsWith(u8, content, shy);
                try b.add(parts, .{
                    .runs = try a.dupe(Run, &.{.{ .text = text, .strong = run.strong, .underline = run.underline }}),
                    .atom = spaces == 0,
                    .hyphen = hyphen,
                    .w = try b.measure(text, run.strong, false),
                    .fit = if (spaces == 0) try b.measure(content, run.strong, hyphen) else 0,
                }, first and start);
            }
        }
    }

    var lines: std.ArrayList(Line) = .empty;
    b.lines = &lines;
    for (paras.items, 0..) |para, pi| {
        const parts = para.items;
        const first_room = width - if (pi == 0) indent else 0;
        const starts = if (!s.wrap) &.{} else switch (s.wrap_style) {
            .auto => try greedy(a, parts, width, first_room),
            .balance => try balance(a, s, parts, width, first_room),
            .pretty => try pretty(a, s, parts, width, first_room),
        };
        var next: usize = 0;
        for (parts, 0..) |part, i| {
            if (next < starts.len and starts[next] == i) {
                try b.endLine(true);
                next += 1;
            }
            try b.parts.appendSlice(a, part.runs);
        }
        try b.endLine(false);
    }
    return lines.toOwnedSlice(a);
}

/// A paragraph's spaces or atom, and its width as drawn: `fit` is how much
/// of the line an atom fills when the line ends after it, without its
/// spaces, with the hyphen of a soft hyphen it ends in.
/// An atom's runs are those of one word, such as a mark and the word after
/// it, or the part of a word before a run's marker and the part after.
const Part = struct { runs: []const Run, atom: bool, hyphen: bool, w: f32, fit: f32 };

/// The units of `width` per unit of the shape's own width, as the canvas
/// zooms it: the scores and steps below are in CSS pixels.
fn scaleOf(s: Shape, width: f32) f32 {
    return if (s.w > 0 and width > 0) width / s.w else 1;
}

/// Where lines start, by part, when each takes all the atoms that fit, the
/// first `first_room` wide and the others `room`, as CSS wraps text.
fn greedy(a: Allocator, parts: []const Part, room: f32, first_room: f32) Allocator.Error![]usize {
    var starts: std.ArrayList(usize) = .empty;
    var w: f32 = 0;
    var empty = true;
    for (parts, 0..) |p, i| {
        if (p.atom and !empty) {
            const r = if (starts.items.len == 0) first_room else room;
            if (w + p.fit > r + 0.01) {
                try starts.append(a, i);
                w = 0;
            }
        }
        empty = false;
        w += p.w;
    }
    return starts.toOwnedSlice(a);
}

/// How wide the line from part `from` up to `to` is drawn, ending in the
/// last atom's `fit`.
fn lineWidth(parts: []const Part, from: usize, to: usize) f32 {
    var w: f32 = 0;
    var end: usize = to;
    while (end > from and !parts[end - 1].atom) end -= 1;
    if (end == from) return 0;
    for (parts[from .. end - 1]) |p| w += p.w;
    return w + parts[end - 1].fit;
}

/// As CSS's `text-wrap-style: balance` in Chromium: a paragraph of two to
/// six lines keeps its number of lines, broken where they come out most
/// even (`scored`), or else at the narrowest width that keeps them, found by
/// bisecting down to a pixel from 80% of its average line.
fn balance(a: Allocator, s: Shape, parts: []const Part, room: f32, first_room: f32) Allocator.Error![]usize {
    const starts = try greedy(a, parts, room, first_room);
    const n = starts.len + 1;
    if (n < 2 or n > 6) return starts;
    if (try scored(a, s, parts, room, first_room, starts, 0, true)) |even| return even;
    var sum: f32 = 0;
    for (0..n) |l| sum += lineWidth(parts, if (l == 0) 0 else starts[l - 1], if (l + 1 < n) starts[l] else parts.len);
    var lower = @round(sum / @as(f32, @floatFromInt(n)) * 0.8);
    var upper = room;
    const epsilon = @max(1, @ceil(scaleOf(s, room)));
    const indent = room - first_room;
    while (lower + epsilon < upper) {
        const middle = (upper + lower) / 2;
        if ((try greedy(a, parts, middle, middle - indent)).len + 1 > n) lower = middle else upper = middle;
    }
    return greedy(a, parts, upper, upper - indent);
}

/// As CSS's `text-wrap-style: pretty` in Chromium: when the last line is
/// one short word, or the two lines before it both end hyphenated, the
/// last four lines are broken anew (`scored`).
fn pretty(a: Allocator, s: Shape, parts: []const Part, room: f32, first_room: f32) Allocator.Error![]usize {
    const starts = try greedy(a, parts, room, first_room);
    const n = starts.len + 1;
    if (n < 2) return starts;
    // Lines before the last four stay as they are.
    const k = n -| 4;
    const last_from = starts[n - 2];
    // Words, not atoms: a soft hyphen is no place to break for this.
    var words: usize = 0;
    for (parts[last_from..], last_from..) |p, i| words += @intFromBool(p.atom and (i == last_from or !parts[i - 1].hyphen));
    const short_last = lineWidth(parts, last_from, parts.len) < room / 3 and words == 1;
    const hyphenated = n - k >= 3 and endsHyphenated(parts, starts[n - 2]) and endsHyphenated(parts, starts[n - 3]);
    if (!short_last and !hyphenated) return starts;
    return try scored(a, s, parts, room, first_room, starts, k, false) orelse starts;
}

/// The greedy lines `starts` from line `k` on, broken anew where they score
/// best, as Chromium's `ScoreLineBreaker` does after Android's line breaker:
/// each line costs the square of the room it leaves, a hyphen and a line
/// more, and the last break, with the hyphenated ones before it, much more,
/// against a lone word at the end. For `balanced`, the last line counts as
/// the others; else it's free but for a hyphen before it. Null when there
/// are too few places to break or the best breaks change the line count.
fn scored(a: Allocator, s: Shape, parts: []const Part, room: f32, first_room: f32, starts: []const usize, k: usize, balanced: bool) Allocator.Error!?[]usize {
    const n = starts.len + 1;
    const from = if (k == 0) 0 else starts[k - 1];
    const lines = n - k;
    // The candidates to break at, by the part they start a line at, with
    // the start and end as sentinels.
    const Candidate = struct { at: usize, no_break: f32, if_break: f32, penalty: f32 };
    const scale = scaleOf(s, room);
    const hyphen_penalty = room * s.font_size * scale * 2;
    const line_penalty = hyphen_penalty * 2;
    var cs: std.ArrayList(Candidate) = .empty;
    var x: f32 = 0;
    var atom_x: f32 = 0;
    var last_atom: ?usize = null;
    for (parts[from..], from..) |p, i| {
        if (p.atom) {
            if (last_atom) |la| try cs.append(a, .{
                .at = i,
                .no_break = x,
                .if_break = atom_x + parts[la].fit,
                .penalty = if (parts[la].hyphen) hyphen_penalty else 0,
            }) else try cs.append(a, .{ .at = i, .no_break = 0, .if_break = 0, .penalty = 0 });
            last_atom = i;
            atom_x = x;
        }
        x += p.w;
    }
    if (last_atom) |la| try cs.append(a, .{ .at = parts.len, .no_break = x, .if_break = atom_x + parts[la].fit, .penalty = 0 });
    if (cs.items.len < 5) return null;
    // Increase the penalties of the last break, and the hyphenated ones
    // before it, to avoid a lone word at the end.
    var c = cs.items.len - 1;
    while (c > 0) {
        c -= 1;
        cs.items[c].penalty += 10000 * scale * scale;
        if (!parts[cs.items[c].at - 1].hyphen) break;
    }

    // The best score of a break, the candidate starting its line, and its
    // line number.
    const Score = struct { score: f32, prev: usize, line: usize };
    var scores = try a.alloc(Score, cs.items.len);
    scores[0] = .{ .score = 0, .prev = 0, .line = 0 };
    for (1..cs.items.len) |e| {
        const is_last = e == cs.items.len - 1;
        var best = std.math.floatMax(f32);
        var best_prev: usize = 0;
        for (0..e) |st| {
            const avail = if (k + scores[st].line == 0) first_room else room;
            const delta = cs.items[st].no_break - (cs.items[e].if_break - avail);
            var width_score: f32 = 0;
            var extra: f32 = 0;
            if (delta < 0) width_score = 1e12 else if (is_last and !balanced) {
                extra = 4 * cs.items[st].penalty;
            } else width_score = delta * delta / scale;
            const score = scores[st].score + width_score + extra;
            if (score <= best) {
                best = score;
                best_prev = st;
            }
        }
        scores[e] = .{ .score = best + cs.items[e].penalty + line_penalty, .prev = best_prev, .line = scores[best_prev].line + 1 };
    }
    if (scores[cs.items.len - 1].line != lines) return null;
    var out = try a.alloc(usize, n - 1);
    @memcpy(out[0 .. k -| 1], starts[0 .. k -| 1]);
    if (k > 0) out[k - 1] = from;
    var e = scores[cs.items.len - 1].prev;
    var l = n - 1;
    while (e != 0) : (e = scores[e].prev) {
        l -= 1;
        out[l] = cs.items[e].at;
    }
    return out;
}

/// Whether the line before the one starting at part `at` ends at a soft
/// hyphen, drawing a hyphen.
fn endsHyphenated(parts: []const Part, at: usize) bool {
    var i = at;
    while (i > 0) {
        i -= 1;
        if (parts[i].atom) return parts[i].hyphen;
    }
    return false;
}

const Builder = struct {
    a: Allocator,
    m: Measure,
    lines: *std.ArrayList(Line),
    parts: std.ArrayList(Run) = .empty,
    /// Of the parts so far, trailing spaces included.
    width: f32 = 0,

    /// Adds `part` to a paragraph's `parts`. An atom that starts a run
    /// (`starts_run`) right after an atom, with no space or hyphen between
    /// (an atom keeps the spaces after it),
    /// is the rest of that word: a line can't break inside it.
    fn add(b: *Builder, parts: *std.ArrayList(Part), part: Part, starts_run: bool) Allocator.Error!void {
        if (starts_run and part.atom and parts.items.len > 0) {
            const prev = &parts.items[parts.items.len - 1];
            const last = prev.runs[prev.runs.len - 1];
            const ends_break = !last.mark and (last.text.len == 0 or std.mem.findScalar(u8, " -", last.text[last.text.len - 1]) != null or std.mem.endsWith(u8, last.text, shy));
            if (prev.atom and !ends_break) {
                prev.runs = try std.mem.concat(b.a, Run, &.{ prev.runs, part.runs });
                prev.fit = prev.w + part.fit;
                prev.w += part.w;
                prev.hyphen = part.hyphen;
                return;
            }
        }
        try parts.append(b.a, part);
    }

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
                if (!p.mark and !last.mark and last.strong == p.strong and last.underline == p.underline and last.text.ptr + last.text.len == p.text.ptr) {
                    last.text = last.text.ptr[0 .. last.text.len + p.text.len];
                    continue;
                }
            }
            try segments.append(b.a, .{ .text = p.text, .strong = p.strong, .underline = p.underline, .mark = p.mark, .x = 0, .w = 0 });
        }
        b.parts.clearRetainingCapacity();
        b.width = 0;
        // A trailing `\r` of a Windows line end is not drawn.
        if (segments.items.len > 0) {
            const last = &segments.items[segments.items.len - 1];
            if (!last.mark) last.text = std.mem.trimEnd(u8, last.text, if (soft) " \r" else "\r");
            if (last.text.len == 0) segments.items.len -= 1;
        }
        for (segments.items, 0..) |*sg, i| {
            if (sg.mark) continue;
            const hyphen = soft and i + 1 == segments.items.len and std.mem.endsWith(u8, sg.text, shy);
            if (hyphen or std.mem.find(u8, sg.text, shy) != null) sg.text = try drawn(b.a, sg.text, hyphen);
        }
        var x: f32 = 0;
        for (segments.items) |*sg| {
            sg.x = x;
            sg.w = if (sg.mark) b.m.markWidth(sg.text).? else b.m.of(sg.text, sg.strong);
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
            const size = if (strong and sh.strong_size > 0) sh.strong_size else sh.font_size;
            const advance = size * (0.5 + 0.06 * std.math.clamp((weight - 400) / 300, -1, 1));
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

test "underlined runs and marks: a mark keeps to the word after it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The mark "dot" is 3 wide; there is no other.
    const m: Measure = .{ .ctx = undefined, .width = fixed, .mark = struct {
        fn f(_: *const anyopaque, name: []const u8) ?f32 {
            return if (std.mem.eql(u8, name, "dot")) 3 else null;
        }
    }.f };
    const s: Shape = .{ .id = 0, .kind = .text, .name = "", .x = 0, .y = 0, .w = 10, .h = 0, .text = "in our {{dot}}__live ticker__.", .underline_thickness = 1, .wrap = true };
    // "in our " fits 10, the mark and "live" (7) don't, so they move on
    // together: a line can't end between them.
    const lines = try layout(a, s, 10, 0, m);
    try testing.expectEqual(@as(usize, 3), lines.len);
    const second = lines[1].segments;
    try testing.expect(second[0].mark);
    try testing.expectEqualStrings("dot", second[0].text);
    try testing.expectEqual(@as(f32, 3), second[1].x);
    try testing.expectEqualStrings("live", second[1].text);
    try testing.expect(second[1].underline);
    // Underlined up to the marker, then plain.
    const third = lines[2].segments;
    try testing.expectEqualStrings("ticker", third[0].text);
    try testing.expect(third[0].underline);
    try testing.expectEqualStrings(".", third[1].text);
    try testing.expect(!third[1].underline);

    // A marker inside a word is no place to break.
    var inside = s;
    inside.text = "x ab__cd__ef";
    const word = try layout(a, inside, 7, 0, m);
    try testing.expectEqual(@as(usize, 2), word.len);
    try testing.expectEqual(@as(usize, 3), word[1].segments.len);

    // An unknown mark, and `__` without an underline, stay as written.
    var plain = s;
    plain.text = "a {{star}} __b__";
    plain.underline_thickness = 0;
    plain.wrap = false;
    const one = try layout(a, plain, 0, 0, m);
    try testing.expectEqualStrings("a {{star}} __b__", one[0].segments[0].text);
}

test "balance evens out a heading's lines and pretty keeps a word from ending alone" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m: Measure = .{ .ctx = undefined, .width = fixed };
    var out: std.ArrayList(u8) = .empty;
    // Greedily "some text that fits|a"; 11 wide is the narrowest of two lines.
    var s: Shape = .{ .id = 0, .kind = .text, .name = "", .x = 0, .y = 0, .w = 20, .h = 0, .text = "some text that fits a", .wrap = true, .wrap_style = .balance };
    try testing.expectEqualStrings("some text|that fits a", try texts(try layout(a, s, 20, 0, m), &out, a));
    // Zoomed twice, the same lines.
    out.clearRetainingCapacity();
    try testing.expectEqualStrings("some text|that fits a", try texts(try layout(a, s, 40, 0, .{ .ctx = undefined, .width = struct {
        fn f(_: *const anyopaque, text: []const u8, _: bool) f32 {
            return @floatFromInt(text.len * 2);
        }
    }.f }), &out, a));
    // Too few words to score breaks: the narrowest width that keeps two
    // lines, not greedily "wide go|a".
    s.text = "wide go a";
    s.w = 8;
    out.clearRetainingCapacity();
    try testing.expectEqualStrings("wide|go a", try texts(try layout(a, s, 8, 0, m), &out, a));

    // Greedily "the of to|in at by|a": of the three lines with two words
    // last, the one leaving 3 and 1 free beats 0 and 4, squared.
    s = .{ .id = 0, .kind = .text, .name = "", .x = 0, .y = 0, .w = 9, .h = 0, .text = "the of to in at by a", .wrap = true, .wrap_style = .pretty };
    out.clearRetainingCapacity();
    try testing.expectEqualStrings("the of|to in at|by a", try texts(try layout(a, s, 9, 0, m), &out, a));
    // A word that could break at a soft hyphen is still one word.
    s.text = "the of to in at by a" ++ shy ++ "b";
    out.clearRetainingCapacity();
    try testing.expectEqualStrings("the of|to in at|by ab", try texts(try layout(a, s, 9, 0, m), &out, a));
    // A last line a third full or more stays.
    s.text = "the of to in at by words";
    out.clearRetainingCapacity();
    try testing.expectEqualStrings("the of to|in at by|words", try texts(try layout(a, s, 9, 0, m), &out, a));
}
