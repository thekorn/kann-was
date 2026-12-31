//! PNG export of a page, or of one layer with everything in it, painted
//! offscreen as the canvas paints it (`render.zig`), in the same fonts, on a
//! transparent ground.
//!
//! A page is cut to its artboard, and see-through where that has no
//! background.
//!
//! With a layer, neither the artboard nor the layers around it show. The
//! picture is the layer's box at as many pixels a design unit as asked,
//! and larger only where something in the layer draws past that box, such
//! as a shadow or a child that sticks out. Frames around the layer don't
//! clip it.
const std = @import("std");
const ui = @import("nanoui").ui;
const document = @import("document.zig");
const canvas = @import("canvas.zig");
const layer = @import("layer.zig");
const painting = @import("render.zig");
const Document = document.Document;
const Allocator = std.mem.Allocator;

/// Straight RGBA pixels, top row first.
pub const Picture = struct {
    rgba: []u8,
    width: usize,
    height: usize,
    /// What it shows of the design, in design units.
    view: canvas.Rect,

    pub fn deinit(p: Picture, gpa: Allocator) void {
        gpa.free(p.rgba);
    }
};

/// Paints layer `id` of `doc` with everything in it, at `pixels` a design
/// unit, or the whole page without `id`. A hidden layer shows; hidden layers
/// inside it don't.
pub fn render(gpa: Allocator, doc: *const Document, id: ?document.Id, pixels: f32) !Picture {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var part = if (id) |one| try layer.only(arena.allocator(), doc, one) else doc.*;
    const box: canvas.Rect = if (id) |one| box: {
        const root = part.find(one).?;
        break :box .fromPoints(.{ .x = root.x, .y = root.y }, .{ .x = root.x + root.w, .y = root.y + root.h });
    } else .{ .w = doc.width, .h = doc.height };
    var scene: Scene = .{ .doc = &part, .cache = .init(gpa), .box = box };
    defer scene.cache.deinit();

    // Its first frame measures, as text takes fonts.
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&scene, Scene.view), .{ .width = 1, .height = 1, .scale = pixels });
    defer t.deinit();
    const frame: layer.Frame = .init(box, if (id == null) box else scene.extent orelse return error.OutOfMemory, pixels);
    t.size = .{ .w = frame.view.w, .h = frame.view.h };
    t.scale = frame.scale;
    t.text.setScale(frame.scale);
    scene.view_at.pan = .{ .x = -frame.view.x, .y = -frame.view.y };

    try scene.show(&t, .black);
    const black = try t.render(gpa);
    defer black.deinit(gpa);
    try scene.show(&t, .white);
    const white = try t.render(gpa);
    defer white.deinit(gpa);

    // The box in pixels, then as much around a layer's as was drawn on.
    const left, const top, const right, const bottom = frame.edges(black.width, black.height);
    var x0, var y0, var x1, var y1 = .{ left, top, right, bottom };
    if (id != null) for (0..black.height) |py| for (0..black.width) |px| {
        if (alphaAt(black, white, px, py) == 0) continue;
        x0 = @min(x0, px);
        y0 = @min(y0, py);
        x1 = @max(x1, px + 1);
        y1 = @max(y1, py + 1);
    };

    const out: Picture = .{
        .rgba = try gpa.alloc(u8, (x1 - x0) * (y1 - y0) * 4),
        .width = x1 - x0,
        .height = y1 - y0,
        // The box's own edges, which may lie within a pixel, where nothing
        // is drawn past them.
        .view = .fromPoints(.{
            .x = if (x0 < left) frame.view.x + @as(f32, @floatFromInt(x0)) / frame.scale else box.x,
            .y = if (y0 < top) frame.view.y + @as(f32, @floatFromInt(y0)) / frame.scale else box.y,
        }, .{
            .x = if (x1 > right) frame.view.x + @as(f32, @floatFromInt(x1)) / frame.scale else box.x + box.w,
            .y = if (y1 > bottom) frame.view.y + @as(f32, @floatFromInt(y1)) / frame.scale else box.y + box.h,
        }),
    };
    for (0..out.height) |py| for (0..out.width) |px| {
        const a = alphaAt(black, white, x0 + px, y0 + py);
        const color = black.bytes[((y0 + py) * black.width + x0 + px) * 4 ..][0..3];
        const to = out.rgba[(py * out.width + px) * 4 ..][0..4];
        for (0..3) |k| to[k] = if (a == 0) 0 else @intCast(@min(255, (@as(u32, color[2 - k]) * 255 + a / 2) / a));
        to[3] = a;
    };
    return out;
}

/// How opaque a pixel is, from what it shows over black and over white: the
/// same when opaque, the ground itself when nothing was drawn. A pane that
/// blurs what is under it is only ever drawn opaque, over a ground, so its
/// see-through parts are found no other way.
fn alphaAt(black: anytype, white: @TypeOf(black), x: usize, y: usize) u8 {
    const i = (y * black.width + x) * 4;
    var least: u8 = 255;
    for (black.bytes[i..][0..3], white.bytes[i..][0..3]) |b, w| least = @min(least, w -| b);
    return 255 - least;
}

const Scene = struct {
    doc: *const Document,
    cache: painting.Cache,
    /// The artboard or the layer's own box, and that box grown to hold all
    /// that is drawn, which the first frame measures.
    box: canvas.Rect,
    extent: ?canvas.Rect = null,
    view_at: canvas.Canvas = .{},
    /// What it is painted over; null while it is only measured.
    ground: ?ui.Color = null,

    fn view(s: *Scene, c: *ui.Context) void {
        const ground = s.ground orelse {
            s.extent = painting.extent(c, s.doc, &s.cache, s.box) catch null;
            return;
        };
        painting.paint(c, s.doc, &s.view_at, .{}, .{ .backdrop = ground, .backdrop_bottom = ground, .artboard_shadow = .{ .a = 0 }, .artboard_edge = .{ .a = 0 } }, &s.cache);
    }

    /// Paints it over `ground` until every picture in it shows.
    fn show(s: *Scene, t: *ui.Tester, ground: ui.Color) error{PicturesTooLarge}!void {
        s.ground = ground;
        t.settle(0.5);
        while (s.cache.decoding()) t.frame();
        t.settle(0.5);
        // NanoUI makes room for a few pictures a frame.
        var tries: usize = 0;
        while (t.ctx.text.images.skipped) : (tries += 1) {
            if (tries == 60) return error.PicturesTooLarge;
            t.frame();
        }
    }
};

/// `p` as a PNG file.
pub fn encode(gpa: Allocator, p: Picture) (Allocator.Error || std.Io.Writer.Error)![]u8 {
    const flate = std.compress.flate;
    var data: std.Io.Writer.Allocating = try .initCapacity(gpa, 4096);
    defer data.deinit();
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    const z = try gpa.create(flate.Compress);
    defer gpa.destroy(z);
    z.* = try .init(&data.writer, window, .zlib, .default);
    // Each row as its difference from the one above, which is mostly none.
    const stride = p.width * 4;
    const row = try gpa.alloc(u8, stride);
    defer gpa.free(row);
    for (0..p.height) |y| {
        const now = p.rgba[y * stride ..][0..stride];
        if (y == 0) @memcpy(row, now) else for (row, now, p.rgba[(y - 1) * stride ..][0..stride]) |*r, v, up| {
            r.* = v -% up;
        }
        try z.writer.writeByte(if (y == 0) 0 else 2);
        try z.writer.writeAll(row);
    }
    try z.finish();

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll("\x89PNG\r\n\x1a\n");
    var head: [13]u8 = undefined;
    std.mem.writeInt(u32, head[0..4], @intCast(p.width), .big);
    std.mem.writeInt(u32, head[4..8], @intCast(p.height), .big);
    head[8..13].* = .{ 8, 6, 0, 0, 0 }; // 8-bit RGBA
    try chunk(w, "IHDR", &head);
    try chunk(w, "IDAT", data.written());
    try chunk(w, "IEND", "");
    return out.toOwnedSlice();
}

fn chunk(w: *std.Io.Writer, tag: *const [4]u8, data: []const u8) std.Io.Writer.Error!void {
    try w.writeInt(u32, @intCast(data.len), .big);
    try w.writeAll(tag);
    try w.writeAll(data);
    var crc: std.hash.Crc32 = .init();
    crc.update(tag);
    crc.update(data);
    try w.writeInt(u32, crc.final(), .big);
}

// ---- tests ---------------------------------------------------------------

const testing = std.testing;

/// Layer `id` of `doc`, or all of it, exported, then read back from the PNG
/// by NanoUI's decoder: premultiplied BGRA.
fn exported(doc: *const Document, id: ?document.Id, pixels: f32) !ui.DecodedImage {
    const picture = try render(testing.allocator, doc, id, pixels);
    defer picture.deinit(testing.allocator);
    const bytes = try encode(testing.allocator, picture);
    defer testing.allocator.free(bytes);
    const read = try ui.decodeImage(testing.allocator, bytes, 4096);
    errdefer read.deinit(testing.allocator);
    try testing.expectEqual(picture.width, read.pixels().width);
    try testing.expectEqual(picture.height, read.pixels().height);
    return read;
}

/// Whether the pixel at `x`, `y` is `want`, premultiplied RGBA, but for
/// rounding.
fn expectPixel(d: ui.DecodedImage, x: usize, y: usize, want: [4]u8) !void {
    const px = d.pixels();
    const got = px.bgra[(y * px.width + x) * 4 ..][0..4];
    for ([4]u8{ got[2], got[1], got[0], got[3] }, want) |g, w| {
        if (@abs(@as(i16, g) - w) <= 2) continue;
        std.debug.print("at {d},{d}: bgra {any}, want rgba {any}\n", .{ x, y, got.*, want });
        return error.TestUnexpectedPixel;
    }
}

test "a layer exports with what is in it, on a transparent ground, without its surroundings" {
    const gpa = testing.allocator;
    var doc: Document = .init(gpa);
    defer doc.deinit();
    doc.background = .hex(0x00FF00);
    // A frame that clips most of the card, a layer under it and one over it.
    const around = try doc.insert(.{ .id = 0, .kind = .rect, .name = "", .x = 0, .y = 0, .w = 60, .h = 60, .clip = true, .fill = .hex(0x00FFFF) });
    const card = try doc.insert(.{ .id = 0, .kind = .rect, .name = "", .parent = around, .x = 50.3, .y = 40.6, .w = 40, .h = 20, .corner_radius = 8, .fill = .{ .r = 255, .g = 0, .b = 0, .a = 128 }, .visible = false });
    // One child inside it, one 5 units past its left edge, one hidden.
    _ = try doc.insert(.{ .id = 0, .kind = .rect, .name = "", .parent = card, .x = 70.3, .y = 40.6, .w = 10, .h = 10, .fill = .hex(0x0000FF) });
    _ = try doc.insert(.{ .id = 0, .kind = .rect, .name = "", .parent = card, .x = 45.3, .y = 45.6, .w = 10, .h = 10, .fill = .hex(0xFFFFFF) });
    _ = try doc.insert(.{ .id = 0, .kind = .rect, .name = "", .parent = card, .x = 0, .y = 0, .w = 200, .h = 200, .fill = .hex(0x000000), .visible = false });
    _ = try doc.insert(.{ .id = 0, .kind = .rect, .name = "", .x = 40, .y = 30, .w = 80, .h = 80, .fill = .hex(0x00FF00) });

    const d = try exported(&doc, card, 2);
    defer d.deinit(gpa);
    // 40 × 20 at two pixels a unit, and the 5 units sticking out.
    try testing.expectEqual(90, d.pixels().width);
    try testing.expectEqual(40, d.pixels().height);
    try expectPixel(d, 60, 30, .{ 128, 0, 0, 128 }); // the card's own fill, half clear
    try expectPixel(d, 89, 0, .{ 0, 0, 0, 0 }); // past its round corner
    try expectPixel(d, 0, 0, .{ 0, 0, 0, 0 }); // beside it
    try expectPixel(d, 1, 11, .{ 255, 255, 255, 255 });
    try expectPixel(d, 51, 1, .{ 0, 0, 255, 255 });
    // The same at one and at three pixels a unit.
    for ([_]usize{ 1, 3 }) |n| {
        const other = try exported(&doc, card, @floatFromInt(n));
        defer other.deinit(gpa);
        try testing.expectEqual(45 * n, other.pixels().width);
        try testing.expectEqual(20 * n, other.pixels().height);
        try expectPixel(other, 30 * n, 15 * n, .{ 128, 0, 0, 128 });
        try expectPixel(other, 25 * n + n / 2, n / 2, .{ 0, 0, 255, 255 });
    }
    try testing.expectError(error.UnknownShape, render(gpa, &doc, 999, 2));
}

test "a page exports cut to its artboard, as see-through as that is" {
    const gpa = testing.allocator;
    var doc: Document = .init(gpa);
    defer doc.deinit();
    doc.width = 40;
    doc.height = 30;
    doc.background = .{ .r = 255, .g = 0, .b = 0, .a = 128 };
    // Over the top right corner of the artboard, and past it.
    _ = try doc.insert(.{ .id = 0, .kind = .rect, .name = "", .x = 30, .y = -10, .w = 100, .h = 20, .fill = .hex(0x0000FF) });
    for ([_]usize{ 1, 2, 3 }) |n| {
        const page = try exported(&doc, null, @floatFromInt(n));
        defer page.deinit(gpa);
        try testing.expectEqual(40 * n, page.pixels().width);
        try testing.expectEqual(30 * n, page.pixels().height);
        // The background's own color up to every edge, without the shadow
        // the canvas gives the artboard.
        for ([_][2]usize{ .{ 0, 0 }, .{ 0, 30 * n - 1 }, .{ 40 * n - 1, 30 * n - 1 }, .{ 30 * n - 1, 0 }, .{ 40 * n - 1, 10 * n } }) |at|
            try expectPixel(page, at[0], at[1], .{ 128, 0, 0, 128 });
        for ([_][2]usize{ .{ 30 * n, 0 }, .{ 40 * n - 1, 10 * n - 1 } }) |at|
            try expectPixel(page, at[0], at[1], .{ 0, 0, 255, 255 });
    }
    // Without one, not even the outline the canvas draws instead.
    doc.background = null;
    const clear = try exported(&doc, null, 2);
    defer clear.deinit(gpa);
    try expectPixel(clear, 0, 0, .{ 0, 0, 0, 0 });
    try expectPixel(clear, 79, 59, .{ 0, 0, 0, 0 });
    try expectPixel(clear, 60, 0, .{ 0, 0, 255, 255 });
}

test "shadows and text past a layer's box are in its export, and frosted glass over nothing stays clear" {
    const gpa = testing.allocator;
    var doc: Document = .init(gpa);
    defer doc.deinit();
    const card = try doc.insert(.{ .id = 0, .kind = .rect, .name = "", .x = 100, .y = 100, .w = 60, .h = 40 });
    _ = try doc.insert(.{ .id = 0, .kind = .rect, .name = "", .parent = card, .x = 110, .y = 110, .w = 20, .h = 20, .backdrop_blur = 4 });
    const shaded = try doc.insert(.{ .id = 0, .kind = .rect, .name = "", .x = 300, .y = 100, .w = 60, .h = 40, .fill = .hex(0xFFFFFF), .shadow = .hex(0x000000), .shadow_y = 10, .shadow_blur = 0 });
    const line = try doc.insert(.{ .id = 0, .kind = .text, .name = "", .x = 100, .y = 200, .w = 10, .h = 20, .font_size = 16, .text = "Runs well past its box" });

    const glass = try exported(&doc, card, 2);
    defer glass.deinit(gpa);
    try testing.expectEqual(120, glass.pixels().width);
    try expectPixel(glass, 40, 40, .{ 0, 0, 0, 0 });

    const shadow = try exported(&doc, shaded, 2);
    defer shadow.deinit(gpa);
    // Ten units further down, where only the shadow is.
    try testing.expect(shadow.pixels().height >= 100 and shadow.pixels().height <= 104);
    const middle = shadow.pixels().width / 2;
    try expectPixel(shadow, middle, 40, .{ 255, 255, 255, 255 });
    try expectPixel(shadow, middle, 92, .{ 0, 0, 0, 255 });

    // A sharp corner's tip is 31.6 above the box, more than its stroke is wide.
    const peak = try doc.insert(.{ .id = 0, .kind = .vector, .name = "", .x = 100, .y = 300, .w = 60, .h = 90, .path = "M0 1L0.5 0L1 1", .stroke = .hex(0x000000), .stroke_width = 20 });
    const tip = try exported(&doc, peak, 1);
    defer tip.deinit(gpa);
    try testing.expect(tip.pixels().height >= 124 and tip.pixels().height <= 126);

    const words = try exported(&doc, line, 2);
    defer words.deinit(gpa);
    try testing.expect(words.pixels().width > 200);
}
