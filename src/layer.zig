//! One layer taken out of a design to be exported as a picture, by the
//! desktop's painter (`png.zig`) or as an SVG the browser draws (`wasm.zig`):
//! the layer alone, and how large its picture is.
const std = @import("std");
const document = @import("document.zig");
const canvas = @import("canvas.zig");
const Document = document.Document;
const Rect = canvas.Rect;

/// The longest side in pixels, as large as Metal and browsers draw, and the
/// most pixels in all: a larger layer gets fewer pixels a design unit.
const max_side = 16384;
const max_pixels = 64 << 20;

/// A document of layer `id` and what is in it, as they are placed in `doc`,
/// with no artboard. It borrows `doc`'s strings: `a` is an arena, and the
/// document is never freed. A hidden layer shows; hidden layers in it don't.
pub fn only(a: std.mem.Allocator, doc: *const Document, id: document.Id) Document.Error!Document {
    var part: Document = .init(a);
    part.width = 0;
    part.height = 0;
    part.background = null;
    const root = doc.shapes.items[doc.indexOf(id) orelse return error.UnknownShape];
    for (doc.shapes.items) |s| {
        var copy = s;
        if (s.id == id) {
            copy.parent = null;
            copy.visible = true;
        } else if (root.kind == .text and s.@"inline" and std.meta.eql(s.parent, root.parent)) {
            // A mark beside the text: not drawn, but its words leave it room.
            copy.parent = null;
            copy.visible = false;
        } else if (!doc.isDescendant(s.id, id)) continue;
        try part.shapes.append(a, copy);
    }
    return part;
}

/// What to paint so a layer's box `box` and all it draws past it, `extent`,
/// fit: in design units, and the pixels each of them gets.
pub const Frame = struct {
    view: Rect,
    scale: f32,
    /// The layer's box from the frame's top left, in design units.
    box: Rect,

    /// At `pixels` a design unit, or as many as the limits leave.
    pub fn init(box: Rect, extent: Rect, pixels: f32) Frame {
        // Room around the layer's box in whole units, so its edges stay on
        // whole pixels.
        const left = @ceil(box.x - extent.x);
        const top = @ceil(box.y - extent.y);
        const w = left + @ceil(@max(1, extent.x + extent.w - box.x));
        const h = top + @ceil(@max(1, extent.y + extent.h - box.y));
        return .{
            .view = .{ .x = box.x - left, .y = box.y - top, .w = w, .h = h },
            .scale = @min(pixels, max_side / @max(w, h), @sqrt(max_pixels / (w * h))),
            .box = .{ .x = left, .y = top, .w = box.w, .h = box.h },
        };
    }

    /// The layer's box in a picture `width` × `height`: its left, top, right
    /// and bottom edge, at least a pixel apart.
    pub fn edges(f: Frame, width: usize, height: usize) [4]usize {
        const x: usize = @intFromFloat(@round(f.box.x * f.scale));
        const y: usize = @intFromFloat(@round(f.box.y * f.scale));
        return .{
            x,
            y,
            @min(width, @max(x + 1, @as(usize, @intFromFloat(@round((f.box.x + f.box.w) * f.scale))))),
            @min(height, @max(y + 1, @as(usize, @intFromFloat(@round((f.box.y + f.box.h) * f.scale))))),
        };
    }
};
