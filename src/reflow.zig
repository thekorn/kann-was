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
//! `apply` lays the document out again from that geometry and records
//! how far it moved each shape in `Shape.flow_y` and `Shape.flow_h`;
//! saving takes those off again, so the file keeps its own geometry.
const std = @import("std");
const Allocator = std.mem.Allocator;
const document = @import("document.zig");
const Document = document.Document;
const Shape = document.Shape;

/// The number of lines a wrapping text shape lays out into.
pub const Lines = struct {
    ctx: *const anyopaque,
    count: *const fn (ctx: *const anyopaque, s: *const Shape) usize,
};

/// Two edges this close count as touching.
const eps = 0.5;

/// Lays out every frame of `d` with `reflow` again; returns whether a shape
/// moved or changed height. Allocates scratch from `a`.
pub fn apply(d: *Document, a: Allocator, lines: Lines) Allocator.Error!bool {
    const shapes = d.shapes.items;
    const n = shapes.len;
    var any = false;
    for (shapes) |s| if (s.reflow or s.flow_y != 0 or s.flow_h != 0) {
        any = true;
        break;
    };
    if (!any) return false;

    var at: std.AutoHashMapUnmanaged(document.Id, u32) = .empty;
    defer at.deinit(a);
    try at.ensureTotalCapacity(a, @intCast(n));
    for (shapes, 0..) |s, i| at.putAssumeCapacity(s.id, @intCast(i));
    const parent = try a.alloc(?u32, n);
    defer a.free(parent);
    for (shapes, parent) |s, *p| p.* = if (s.parent) |id| at.get(id) else null;

    // The design's own geometry, and what the layout changes of it: each
    // shape's move within its frame and how much taller it grows.
    const top = try a.alloc(f32, n);
    defer a.free(top);
    const height = try a.alloc(f32, n);
    defer a.free(height);
    const move = try a.alloc(f32, n);
    defer a.free(move);
    const grow = try a.alloc(f32, n);
    defer a.free(grow);
    for (shapes, 0..) |s, i| {
        top[i] = s.y - s.flow_y;
        height[i] = s.h - s.flow_h;
        move[i] = 0;
        grow[i] = 0;
        const p = parent[i] orelse continue;
        if (s.kind == .text and s.wrap and s.text.len > 0 and shapes[p].kind == .rect and shapes[p].reflow) {
            const count: f32 = @floatFromInt(lines.count(lines.ctx, &s));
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

    var kids: std.ArrayList(u32) = .empty;
    defer kids.deinit(a);
    for (frames.items) |f| {
        kids.clearRetainingCapacity();
        for (parent, 0..) |p, i| if (p == f) try kids.append(a, @intCast(i));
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
    var changed = false;
    for (shapes, 0..) |*s, i| {
        var dy = move[i];
        var p = parent[i];
        var steps: usize = 0;
        while (p) |pi| : (p = parent[pi]) {
            dy += move[pi];
            steps += 1;
            if (steps > n) break;
        }
        const y = top[i] + dy;
        const h = height[i] + grow[i];
        if (y != s.y or h != s.h) changed = true;
        s.y = y;
        s.h = h;
        s.flow_y = dy;
        s.flow_h = grow[i];
    }
    return changed;
}

/// `doc`'s shapes as the design places them, without what `apply` moved:
/// for saving. Allocated with `a`; the strings are `doc`'s.
pub fn designed(a: Allocator, shapes: []const Shape) Allocator.Error![]Shape {
    const out = try a.dupe(Shape, shapes);
    for (out) |*s| {
        s.y -= s.flow_y;
        s.h -= s.flow_h;
        s.flow_y = 0;
        s.flow_h = 0;
    }
    return out;
}

const testing = std.testing;

/// A line per 10 characters, as if each were 1 wide in a box 10 wide.
fn tenPerLine(_: *const anyopaque, s: *const Shape) usize {
    return (s.text.len + 9) / 10;
}

const by_ten: Lines = .{ .ctx = undefined, .count = tenPerLine };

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
