//! Auto layout: frames with `reflow` let their content flow as it does in
//! CSS. A wrapping text in such a frame is as tall as its lines; when it
//! has more or fewer lines than its box holds, as in another font, the
//! layers below it move down or up by as much, and the frame grows or
//! shrinks with its content. A frame that grows moves what lies below it
//! in its own frame, if that has `reflow` too.
//!
//! The design keeps its own geometry. A layer belongs below another when
//! its top is at or below the other's bottom, so layers beside a text,
//! such as an icon in the same row, stay. A layer below two growing ones
//! side by side moves by the larger growth, and one below a column of
//! them by their sum.
//!
//! Inline marks (`Shape.inline`) sit where the text beside them leaves
//! room for them (`{{name}}`), at the top of that line, with their own
//! layers; they take no part in the flow.
//!
//! `apply` lays the document out again from that geometry and records
//! how far it moved each shape in `Shape.flow_y` and `Shape.flow_h`;
//! saving takes those off again, so the file keeps its own geometry.
const std = @import("std");
const Allocator = std.mem.Allocator;
const document = @import("document.zig");
const Document = document.Document;
const Shape = document.Shape;

/// Where a text's line leaves room for the inline mark `name`: `x` from
/// the text box's left edge, on line `line`, counting from 0.
pub const MarkAt = struct { name: []const u8, x: f32, line: usize };

/// How a text shape lays out in the fonts at hand.
pub const Laid = struct { lines: usize, marks: []const MarkAt = &.{} };

pub const Lines = struct {
    ctx: *const anyopaque,
    /// Allocates `Laid.marks` with `a`.
    layout: *const fn (ctx: *const anyopaque, a: Allocator, s: *const Shape) Allocator.Error!Laid,
};

/// Two edges this close count as touching.
const eps = 0.5;

/// Lays out every frame of `d` with `reflow` again; returns whether a shape
/// moved or changed height. Allocates scratch from `a`.
pub fn apply(d: *Document, a: Allocator, lines: Lines) Allocator.Error!bool {
    const shapes = d.shapes.items;
    const n = shapes.len;
    var any = false;
    for (shapes) |s| if (s.reflow or s.@"inline" or s.flow_x != 0 or s.flow_y != 0 or s.flow_h != 0) {
        any = true;
        break;
    };
    if (!any) return false;

    var laid_state: std.heap.ArenaAllocator = .init(a);
    defer laid_state.deinit();
    var at: std.AutoHashMapUnmanaged(document.Id, u32) = .empty;
    defer at.deinit(a);
    try at.ensureTotalCapacity(a, @intCast(n));
    for (shapes, 0..) |s, i| at.putAssumeCapacity(s.id, @intCast(i));
    const parent = try a.alloc(?u32, n);
    defer a.free(parent);
    for (shapes, parent) |s, *p| p.* = if (s.parent) |id| at.get(id) else null;

    // The design's own geometry, and what the layout changes of it: each
    // shape's move within its frame and how much taller it grows.
    const left = try a.alloc(f32, n);
    defer a.free(left);
    const top = try a.alloc(f32, n);
    defer a.free(top);
    const height = try a.alloc(f32, n);
    defer a.free(height);
    const move = try a.alloc(f32, n);
    defer a.free(move);
    const grow = try a.alloc(f32, n);
    defer a.free(grow);
    // The marks the texts leave room for, by text.
    const marks = try a.alloc([]const MarkAt, n);
    defer a.free(marks);
    for (shapes, 0..) |s, i| {
        left[i] = s.x - s.flow_x;
        top[i] = s.y - s.flow_y;
        height[i] = s.h - s.flow_h;
        move[i] = 0;
        grow[i] = 0;
        marks[i] = &.{};
        if (s.kind != .text or s.text.len == 0) continue;
        const flows = s.wrap and if (parent[i]) |p| shapes[p].kind == .rect and shapes[p].reflow else false;
        const marked = std.mem.find(u8, s.text, "{{") != null;
        if (!flows and !marked) continue;
        const laid = try lines.layout(lines.ctx, laid_state.allocator(), &s);
        marks[i] = laid.marks;
        if (flows) {
            const count: f32 = @floatFromInt(laid.lines);
            const g = count * s.font_size * s.line_height - height[i];
            // A box rounded to the hundredth holds its lines.
            grow[i] = if (@abs(g) < 0.01) 0 else g;
        }
    }

    // Frames deepest first, so a frame knows how much its child frames grow.
    const depth = try a.alloc(u32, n);
    defer a.free(depth);
    for (0..n) |i| {
        var k: u32 = 0;
        var p = parent[i];
        while (p) |pi| : (p = parent[pi]) {
            k += 1;
            // A cycle of parents ends here.
            if (k > n) break;
        }
        depth[i] = k;
    }
    var frames: std.ArrayList(u32) = .empty;
    defer frames.deinit(a);
    for (shapes, 0..) |s, i| if (s.kind == .rect and s.reflow) try frames.append(a, @intCast(i));
    std.mem.sort(u32, frames.items, depth, struct {
        fn deeper(dp: []const u32, x: u32, y: u32) bool {
            return dp[x] > dp[y];
        }
    }.deeper);

    // Each shape's children, in paint order: `child` from `first[p]` to
    // `first[p + 1]`, so each frame finds its own without a pass over
    // every shape.
    const first = try a.alloc(u32, n + 1);
    defer a.free(first);
    @memset(first, 0);
    for (parent) |p| if (p) |pi| {
        first[pi + 1] += 1;
    };
    for (1..n + 1) |i| first[i] += first[i - 1];
    const child = try a.alloc(u32, first[n]);
    defer a.free(child);
    const fill = try a.dupe(u32, first[0..n]);
    defer a.free(fill);
    for (parent, 0..) |p, i| if (p) |pi| {
        child[fill[pi]] = @intCast(i);
        fill[pi] += 1;
    };

    var kids: std.ArrayList(u32) = .empty;
    defer kids.deinit(a);
    for (frames.items) |f| {
        kids.clearRetainingCapacity();
        for (child[first[f]..first[f + 1]]) |i| if (!shapes[i].@"inline") try kids.append(a, i);
        if (kids.items.len == 0) continue;
        std.mem.sort(u32, kids.items, top, struct {
            fn above(t: []const f32, x: u32, y: u32) bool {
                return t[x] < t[y];
            }
        }.above);
        var old_bottom: f32 = -std.math.inf(f32);
        var new_bottom: f32 = -std.math.inf(f32);
        for (kids.items, 0..) |k, j| {
            // The layers right above `k`: those it lies below, but not
            // those above another of them.
            var lowest: f32 = -std.math.inf(f32);
            for (kids.items[0..j]) |q| if (top[q] + height[q] <= top[k] + eps) {
                lowest = @max(lowest, top[q]);
            };
            var by: ?f32 = null;
            for (kids.items[0..j]) |q| {
                const bottom = top[q] + height[q];
                if (bottom <= top[k] + eps and bottom > lowest + eps) {
                    const m = move[q] + grow[q];
                    by = if (by) |b| @max(b, m) else m;
                }
            }
            move[k] = by orelse 0;
            old_bottom = @max(old_bottom, top[k] + height[k]);
            new_bottom = @max(new_bottom, top[k] + height[k] + move[k] + grow[k]);
        }
        grow[f] = new_bottom - old_bottom;
    }

    // A shape moves with every frame it is in.
    const dx = try a.alloc(f32, n);
    defer a.free(dx);
    const dy = try a.alloc(f32, n);
    defer a.free(dy);
    for (0..n) |i| {
        dx[i] = 0;
        dy[i] = move[i];
        var p = parent[i];
        var steps: usize = 0;
        while (p) |pi| : (p = parent[pi]) {
            dy[i] += move[pi];
            steps += 1;
            if (steps > n) break;
        }
    }

    // Marks go where their text leaves room for them, with their layers.
    const shift = try a.alloc([2]f32, n);
    defer a.free(shift);
    @memset(shift, .{ 0, 0 });
    for (shapes, 0..) |s, i| for (marks[i]) |mk| {
        for (shapes, 0..) |m, j| {
            if (!m.@"inline" or m.kind == .text or !std.meta.eql(m.parent, s.parent) or !std.mem.eql(u8, m.name, mk.name)) continue;
            const line: f32 = @floatFromInt(mk.line);
            const across = left[i] + mk.x - (left[j] + dx[j]);
            const down = top[i] + dy[i] + line * s.font_size * s.line_height - (top[j] + dy[j]);
            // Where the design has it, but for how differently fonts at
            // hand kern a line: up to a pixel or so.
            if (@abs(across) >= 2 or @abs(down) >= 2) shift[j] = .{ across, down };
            break;
        }
    };
    for (0..n) |j| if (shift[j][0] != 0 or shift[j][1] != 0) {
        for (0..n) |k| {
            var p: ?u32 = @intCast(k);
            var steps: usize = 0;
            while (p) |pi| : (p = parent[pi]) {
                if (pi == j) {
                    dx[k] += shift[j][0];
                    dy[k] += shift[j][1];
                    break;
                }
                steps += 1;
                if (steps > n) break;
            }
        }
    };

    var changed = false;
    for (shapes, 0..) |*s, i| {
        const x = left[i] + dx[i];
        const y = top[i] + dy[i];
        const h = height[i] + grow[i];
        if (x != s.x or y != s.y or h != s.h) changed = true;
        s.x = x;
        s.y = y;
        s.h = h;
        s.flow_x = dx[i];
        s.flow_y = dy[i];
        s.flow_h = grow[i];
    }
    return changed;
}

/// `doc`'s shapes as the design places them, without what `apply` moved:
/// for saving. Allocated with `a`; the strings are `doc`'s.
pub fn designed(a: Allocator, shapes: []const Shape) Allocator.Error![]Shape {
    const out = try a.dupe(Shape, shapes);
    for (out) |*s| {
        s.x -= s.flow_x;
        s.y -= s.flow_y;
        s.h -= s.flow_h;
        s.flow_x = 0;
        s.flow_y = 0;
        s.flow_h = 0;
    }
    return out;
}

const testing = std.testing;

/// A line per 10 characters, as if each were 1 wide in a box 10 wide,
/// with room for the mark `{{dot}}` 2 wide.
fn tenPerLine(_: *const anyopaque, a: Allocator, s: *const Shape) Allocator.Error!Laid {
    const at = std.mem.find(u8, s.text, "{{dot}}") orelse return .{ .lines = (s.text.len + 9) / 10 };
    const len = s.text.len - 7 + 2;
    const mark = try a.alloc(MarkAt, 1);
    mark[0] = .{ .name = "dot", .x = @floatFromInt(at % 10), .line = at / 10 };
    return .{ .lines = (len + 9) / 10, .marks = mark };
}

const by_ten: Lines = .{ .ctx = undefined, .layout = tenPerLine };

fn add(d: *Document, kind: document.Kind, parent: ?document.Id, y: f32, h: f32) !document.Id {
    var s: Shape = .{ .id = 0, .kind = kind, .name = "", .x = 0, .y = y, .w = 10, .h = h, .parent = parent, .line_height = 1, .font_size = 10 };
    if (kind == .text) s.wrap = true;
    return d.insert(s);
}

fn shape(d: *Document, id: document.Id) *Shape {
    return d.find(id).?;
}

test "a text with another line moves the layers below it, and its frame grows" {
    var d: Document = .init(testing.allocator);
    defer d.deinit();
    const card = try add(&d, .rect, null, 100, 70);
    shape(&d, card).reflow = true;
    const title = try add(&d, .text, card, 110, 10);
    // Beside the title, in its row: stays.
    const icon = try add(&d, .rect, card, 105, 20);
    const byline = try add(&d, .text, card, 130, 10);
    const rule = try add(&d, .rect, card, 150, 1);
    // Below the card, outside any frame: stays.
    const below = try add(&d, .rect, null, 200, 10);
    try d.setText(title, "0123456789012345678901234");
    try d.setText(byline, "0123456789");

    try testing.expect(try apply(&d, testing.allocator, by_ten));
    try testing.expectEqual(@as(f32, 110), shape(&d, title).y);
    try testing.expectEqual(@as(f32, 30), shape(&d, title).h);
    try testing.expectEqual(@as(f32, 105), shape(&d, icon).y);
    try testing.expectEqual(@as(f32, 150), shape(&d, byline).y);
    try testing.expectEqual(@as(f32, 170), shape(&d, rule).y);
    try testing.expectEqual(@as(f32, 90), shape(&d, card).h);
    try testing.expectEqual(@as(f32, 200), shape(&d, below).y);

    // Again from the design's geometry: nothing changes.
    try testing.expect(!try apply(&d, testing.allocator, by_ten));
    try testing.expectEqual(@as(f32, 170), shape(&d, rule).y);

    // Saved where the design has it.
    const saved = try designed(testing.allocator, d.shapes.items);
    defer testing.allocator.free(saved);
    for (saved) |s| if (s.id == rule) try testing.expectEqual(@as(f32, 150), s.y);

    // Moved by hand while laid out: the design moves by as much.
    shape(&d, rule).y += 5;
    _ = try apply(&d, testing.allocator, by_ten);
    try testing.expectEqual(@as(f32, 175), shape(&d, rule).y);

    // Back to the line the box holds: back where the design has it.
    try d.setText(title, "01234");
    try testing.expect(try apply(&d, testing.allocator, by_ten));
    try testing.expectEqual(@as(f32, 130), shape(&d, byline).y);
    try testing.expectEqual(@as(f32, 155), shape(&d, rule).y);
    try testing.expectEqual(@as(f32, 70), shape(&d, card).h);
}

test "a text with fewer lines than its box holds moves the layers below it up" {
    var d: Document = .init(testing.allocator);
    defer d.deinit();
    const card = try add(&d, .rect, null, 0, 50);
    shape(&d, card).reflow = true;
    const title = try add(&d, .text, card, 0, 30);
    const rule = try add(&d, .rect, card, 40, 1);
    try d.setText(title, "0123456789");
    _ = try apply(&d, testing.allocator, by_ten);
    try testing.expectEqual(@as(f32, 10), shape(&d, title).h);
    try testing.expectEqual(@as(f32, 20), shape(&d, rule).y);
    try testing.expectEqual(@as(f32, 30), shape(&d, card).h);
}

test "growth adds up down a column, takes the larger of a row, and passes up through frames" {
    var d: Document = .init(testing.allocator);
    defer d.deinit();
    const page = try add(&d, .rect, null, 0, 100);
    shape(&d, page).reflow = true;
    // A row of two cards, the left one's text a line taller, the right
    // one's two.
    const left = try add(&d, .rect, page, 0, 20);
    const right = try add(&d, .rect, page, 0, 20);
    shape(&d, left).reflow = true;
    shape(&d, right).reflow = true;
    const a = try add(&d, .text, left, 5, 10);
    const b = try add(&d, .text, right, 5, 10);
    // Then a column: a text a line taller, and a rule under it.
    const c = try add(&d, .text, page, 30, 10);
    const rule = try add(&d, .rect, page, 50, 1);
    try d.setText(a, "01234567890123456789");
    try d.setText(b, "012345678901234567890123456789");
    try d.setText(c, "01234567890123456789");

    _ = try apply(&d, testing.allocator, by_ten);
    try testing.expectEqual(@as(f32, 30), shape(&d, left).h);
    try testing.expectEqual(@as(f32, 40), shape(&d, right).h);
    // Below the taller card, not below both added up.
    try testing.expectEqual(@as(f32, 50), shape(&d, c).y);
    // Below the row and then the column's text.
    try testing.expectEqual(@as(f32, 80), shape(&d, rule).y);
    try testing.expectEqual(@as(f32, 130), shape(&d, page).h);
}

test "an inline mark sits where its text leaves room for it, with its own layers" {
    var d: Document = .init(testing.allocator);
    defer d.deinit();
    const card = try add(&d, .rect, null, 0, 40);
    shape(&d, card).reflow = true;
    const body = try add(&d, .text, card, 0, 10);
    // Designed where the room is when the text fits one line: x 5.
    const dot = try add(&d, .rect, card, 0, 10);
    shape(&d, dot).@"inline" = true;
    shape(&d, dot).x = 5;
    shape(&d, dot).w = 2;
    try d.setName(dot, "dot");
    const inner = try add(&d, .ellipse, dot, 4, 2);
    shape(&d, inner).x = 5;
    const rule = try add(&d, .rect, card, 20, 1);

    try d.setText(body, "01234{{dot}}567");
    try testing.expect(!try apply(&d, testing.allocator, by_ten));

    // Ahead of the mark, a line and three characters more: the mark moves
    // down a line and across, its dot with it; the mark takes no part in
    // the flow, the text does.
    try d.setText(body, "0123456789012{{dot}}567");
    try testing.expect(try apply(&d, testing.allocator, by_ten));
    try testing.expectEqual(@as(f32, 3), shape(&d, dot).x);
    try testing.expectEqual(@as(f32, 10), shape(&d, dot).y);
    try testing.expectEqual(@as(f32, 3), shape(&d, inner).x);
    try testing.expectEqual(@as(f32, 14), shape(&d, inner).y);
    try testing.expectEqual(@as(f32, 30), shape(&d, rule).y);

    const saved = try designed(testing.allocator, d.shapes.items);
    defer testing.allocator.free(saved);
    for (saved) |s| if (s.id == inner) {
        try testing.expectEqual(@as(f32, 5), s.x);
        try testing.expectEqual(@as(f32, 4), s.y);
    };
}
