//! The dev tools overlay, on with KANN_WAS_DEVTOOLS=1 in any build: the
//! editor's frame rate and a rolling timeline of its frame times, each
//! green within the 60 FPS budget and red past it.
//!
//! A frame's time runs from when the editor starts building it to when
//! it has painted it, as `App.view` and the view's `after_frame` see
//! them. The time between frames, while the editor waits for input, is in
//! none of them, so an idle editor never reads as a slow one. Frames that
//! only shift the last scene for a scroll build nothing and aren't counted.
const std = @import("std");
const ui = @import("nanoui").ui;

pub const env_key = "KANN_WAS_DEVTOOLS";

/// The longest a frame may take for 60 frames a second, in milliseconds.
pub const budget_ms: f32 = 1000.0 / 60.0;

const green = ui.Color.hex(0x22C55E);
const red = ui.Color.hex(0xEF4444);

/// Frames in the timeline, newest on the right.
const capacity = 90;
/// Frames the frame rate averages.
const fps_frames = 30;
const bar_w: f32 = 2;
const bar_gap: f32 = 1;
const graph_w: f32 = capacity * (bar_w + bar_gap) - bar_gap;
const graph_h: f32 = 36;
/// The overlay's padding and its first line, for placing it from below.
const pad: f32 = 8;
const line_h: f32 = 16;
pub const height: f32 = 2 * pad + line_h + 6 + graph_h;
const width: f32 = 2 * pad + graph_w;
/// How long after the last frame the overlay draws once more, to show it.
const catch_up: f32 = 0.2;

/// Whether KANN_WAS_DEVTOOLS turns the overlay on: set, and not "0".
pub fn enabled(value: ?[]const u8) bool {
    const v = value orelse return false;
    return v.len > 0 and !std.mem.eql(u8, v, "0");
}

/// How a frame that took `ms` shows: green within the budget, red past it.
pub fn color(ms: f32) ui.Color {
    return if (ms > budget_ms) red else green;
}

pub const Devtools = struct {
    /// Frame times in milliseconds, a ring: `count` of them, the oldest
    /// at `next` once it is full.
    times: [capacity]f32 = @splat(0),
    count: usize = 0,
    next: usize = 0,
    /// When the frame being built started; null between frames.
    started: ?f64 = null,
    /// When the last frame asked for one more to show its own time.
    asked: ?f64 = null,
    /// Where the overlay was dragged to; null where the editor places it.
    moved_to: ?ui.Point = null,
    /// Where on the overlay the pointer holds it, while dragging.
    grab: ?ui.Point = null,

    /// The frame starts building at `now`; later passes of it change nothing.
    pub fn begin(d: *Devtools, now: f64) void {
        if (d.started != null) return;
        d.started = now;
        // Each frame shows the times up to the one before it, so it asks for
        // one more after a moment to show its own. That one, coming once
        // frames stopped, asks no more: an idle editor stays idle.
        const catching_up = if (d.asked) |t| now - t >= catch_up else false;
        d.asked = if (catching_up) null else now;
    }

    /// The frame was painted at `now`.
    pub fn end(d: *Devtools, now: f64) void {
        const start = d.started orelse return;
        d.started = null;
        d.record(@floatCast((now - start) * 1000));
    }

    fn record(d: *Devtools, ms: f32) void {
        d.times[d.next] = ms;
        d.next = (d.next + 1) % capacity;
        d.count = @min(d.count + 1, capacity);
    }

    /// The `i`th of the recorded frame times, oldest first.
    fn at(d: *const Devtools, i: usize) f32 {
        const first = if (d.count < capacity) 0 else d.next;
        return d.times[(first + i) % capacity];
    }

    /// Frames a second at the average time of the last few frames.
    pub fn fps(d: *const Devtools) f32 {
        const n = @min(d.count, fps_frames);
        if (n == 0) return 0;
        var sum: f32 = 0;
        for (d.count - n..d.count) |i| sum += d.at(i);
        return @as(f32, @floatFromInt(n)) * 1000 / @max(sum, 0.001);
    }

    /// Draws the overlay with its top left at `home` until it is dragged
    /// elsewhere, always inside the window. Pressing it only drags it; the
    /// wheel reaches what is under it.
    pub fn view(d: *Devtools, c: *ui.Context, home: ui.Point) void {
        if (d.asked != null) c.frameIn(catch_up);
        ui.key(c, "devtools");
        const box = ui.div(c).fixed().layer(28).column().p(pad).gap(6).rounded(8).bg(ui.Color.hex(0x111827).alpha(0.86));
        defer box.end();
        const it = box.interaction();
        var pos = d.moved_to orelse home;
        if (it.pressed) {
            const m = c.input.mouse;
            const grab = d.grab orelse ui.Point{ .x = m.x - pos.x, .y = m.y - pos.y };
            d.grab = grab;
            pos = .{ .x = m.x - grab.x, .y = m.y - grab.y };
            // Follows the pointer off the overlay too, as it moves faster.
            c.wants_moves = true;
            c.cursor = .closed_hand;
        } else {
            d.grab = null;
            if (it.hovered) c.cursor = .open_hand;
        }
        // Kept whole inside the window, also as the window shrinks.
        pos = .{
            .x = std.math.clamp(pos.x, 0, @max(0, c.size.w - width)),
            .y = std.math.clamp(pos.y, 0, @max(0, c.size.h - height)),
        };
        if (d.moved_to != null or d.grab != null) d.moved_to = pos;
        _ = box.offset(pos.x, pos.y);
        const rate = d.fps();
        const latest = if (d.count > 0) d.at(d.count - 1) else 0;
        const head = ui.div(c).row().h(line_h).gap(8).itemsCenter();
        ui.textf(c, .{ .size = 12, .weight = .semibold, .color = if (d.count == 0) ui.Color.white else color(1000 / @max(rate, 0.001)) }, "{d:.0} FPS", .{rate});
        ui.textf(c, .{ .size = 11, .color = ui.Color.hex(0xD1D5DB) }, "{d:.1} ms · 60 FPS target", .{latest});
        head.end();
        const graph = ui.canvas(c, .{ .width = .{ .px = graph_w }, .height = .{ .px = graph_h } });
        // The budget halfway up: a bar reaching past it took too long.
        graph.rect(.{ .x = 0, .y = graph_h / 2, .w = graph_w, .h = 1 }, ui.Color.white.alpha(0.3), 0);
        const from = capacity - d.count;
        for (0..d.count) |i| {
            const ms = d.at(i);
            const h = std.math.clamp(ms / (2 * budget_ms), 0, 1) * graph_h;
            const bx = @as(f32, @floatFromInt(from + i)) * (bar_w + bar_gap);
            graph.rect(.{ .x = bx, .y = graph_h - @max(h, 1), .w = bar_w, .h = @max(h, 1) }, color(ms), 0);
        }
    }
};

const testing = std.testing;

test "frames within 1000/60 ms are green, longer ones red" {
    try testing.expectEqual(green, color(16.6));
    try testing.expectEqual(green, color(budget_ms));
    try testing.expectEqual(red, color(16.7));
    try testing.expectEqual(red, color(40));
}

test "a frame's time leaves out the idle time before it" {
    var d: Devtools = .{};
    d.begin(10.0);
    d.begin(10.003); // a second pass of the same frame
    d.end(10.005);
    // Five seconds without frames, then a slow one.
    d.begin(15.0);
    d.end(15.025);
    // It came well after the frame that asked for one more: it is that one,
    // and asks for none, so idle frames don't go on.
    try testing.expectEqual(null, d.asked);
    d.end(16.0); // a scroll that built nothing
    try testing.expectEqual(2, d.count);
    // The next frame, from input, asks for one more to show its own time.
    d.begin(16.05);
    try testing.expect(d.asked != null);
    try testing.expectApproxEqAbs(5, d.at(0), 0.01);
    try testing.expectApproxEqAbs(25, d.at(1), 0.01);
    try testing.expectApproxEqAbs(1000.0 / 15.0, d.fps(), 0.1);
}

test "the frame rate follows the latest frames once the timeline is full" {
    var d: Devtools = .{};
    for (0..capacity) |_| d.record(50);
    for (0..fps_frames) |_| d.record(5);
    try testing.expectEqual(capacity, d.count);
    try testing.expectApproxEqAbs(200, d.fps(), 0.1);
    try testing.expectEqual(5, d.at(capacity - 1));
    try testing.expectEqual(50, d.at(0));
}

test "KANN_WAS_DEVTOOLS turns the overlay on unless empty or 0" {
    try testing.expect(enabled("1"));
    try testing.expect(!enabled(null));
    try testing.expect(!enabled(""));
    try testing.expect(!enabled("0"));
}
