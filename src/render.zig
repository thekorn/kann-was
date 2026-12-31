//! Paints the design canvas into the NanoUI box the editor gives it: the
//! workspace backdrop, the artboard, every visible shape bottom to top, and
//! the selection overlay on top.
//!
//! Positions come from canvas.zig's transform, `screen = doc * zoom + pan`,
//! in points from the box's top left, so pointer positions in that box and
//! what is painted agree. Box edges and line widths land on whole device
//! pixels, which keeps the artboard, rectangles, outlines and handles sharp
//! at every zoom.
//!
//! NanoUI's `ui.canvas` draws shapes but not text, so the picture is a
//! stack of layers in document order: shapes go into a canvas layer, each
//! text shape is an absolutely placed `ui.text`, and a shape after a text
//! shape starts a new canvas layer above it. Vectors are SVG documents
//! drawn by `ui.svg` and images `ui.image`s, placed the same way. Shapes
//! inside frames that clip go in a clipping box of that frame's bounds.
const std = @import("std");
const ui = @import("nanoui").ui;
const document = @import("document.zig");
const canvas = @import("canvas.zig");
const theme = @import("theme.zig");
const path = @import("path.zig");
const svg = @import("svg.zig");
const text_layout = @import("text_layout.zig");
const reflow = @import("reflow.zig");

pub const Theme = struct {
    backdrop: ui.Color = theme.canvas_bg,
    /// What the backdrop shades into at the bottom.
    backdrop_bottom: ui.Color = theme.canvas_bottom,
    accent: ui.Color = theme.accent,
    handle_fill: ui.Color = .hex(0xFFFFFF),
    artboard_shadow: ui.Color = .{ .a = 0.1 },
    /// Outline of an artboard with no background.
    artboard_edge: ui.Color = theme.border,
    /// Text with no fill of its own.
    text: ui.Color = .hex(0x111111),
    /// Distance guides and their labels.
    measure: ui.Color = .hex(0xE5484D),
};

/// Distance labels keep this size on screen at every zoom.
const label_size = 11;

/// Shared by the threads that decode pictures (`Cache.Decode`).
const decode_gpa = std.heap.smp_allocator;

/// Text smaller than this on screen, in points, is left out: it would be
/// an unreadable smudge.
const min_text_size = 1;

/// Paints `doc` as `view` shows it, with the hover, selection, handles and
/// marquee from `fb`. Fills its parent; wrap it in whatever takes the
/// pointer. The text shape in `fb.edit_text` is left out, for the editor's
/// text field to sit in its place. Shapes off screen are left out too.
pub fn paint(c: *ui.Context, doc: *const document.Document, view: *const canvas.Canvas, fb: canvas.Feedback, th: Theme, cache: *Cache) void {
    const root = ui.div(c).sizeFull().clip().bg(th.backdrop).gradient(th.backdrop_bottom);
    defer root.end();
    // Vectors and pictures up to the window's size, several at once.
    ui.imageLimits(c, .{ .picture_side = 4096, .atlas_side = 8192, .decoded_bytes = 64 << 20 });
    cache.trim();
    cache.pumpDecodes(c);
    // While the zoom moves, the design is painted at the zoom step at or
    // above it and scaled down to it: glyphs, pictures and vectors are
    // then made once a step, not once a frame. Exact once it rests.
    var at = view.*;
    var by: f32 = 1;
    var fallback = false;
    if (cache.zooming(c, view.zoom)) {
        // The step painted last while it is near enough, so a step is
        // drawn afresh only every few frames: scaled up a little blurred,
        // or down.
        const close = if (cache.step) |st| view.zoom / st >= 0.6 and view.zoom / st <= 1.25 else false;
        if (!close) cache.step = zoomStep(view.zoom);
        at.zoom = cache.step.?;
        by = view.zoom / at.zoom;
        at.pan = view.pan.scale(1 / by);
        cache.settling = 0;
    } else {
        // At rest after a zoom, text and pictures are made at their new
        // sizes a few a frame (`textShape`, `image`), and NanoUI leaves out
        // pictures it hasn't made yet: until a frame draws them all, each
        // is drawn first as the moving zoom drew it, under its new one, so
        // none blinks out. Decided once a frame,
        // whichever of its builds this is.
        if (cache.decided != c.frame) {
            cache.decided = c.frame;
            const moved = if (cache.rested) |was| was.zoom != view.zoom else false;
            const missing = cache.settling == 0 or c.text.images.skipped or cache.deferred;
            cache.deferred = false;
            cache.settling = if (moved and missing and cache.settling < max_settling) cache.settling + 1 else 0;
            // Settled: every picture is made as at this view.
            if (cache.settling == 0) {
                cache.rested = view.*;
                cache.pictures_made.clearRetainingCapacity();
            }
        }
        if (cache.settling > 0) {
            fallback = true;
            c.frameIn(0);
        }
    }
    const screen: ui.Rect = .{ .w = c.size.w / by, .h = c.size.h / by };
    // As large as the screen is at that step, so what it holds fills the
    // window once scaled.
    const scaled = ui.div(c).absolute().w(screen.w).h(screen.h);
    // The canvas's top left in the window, where it was last frame.
    const window = if (c.rects.get(root.id())) |r| r else ui.Rect{};
    // About the canvas's top left.
    if (by != 1) c.node(scaled.index).style.transform = .{ .a = by, .d = by, .e = window.x * (1 - by), .f = window.y * (1 - by) };
    var p: Painter = .{ .c = c, .doc = doc, .view = &at, .cache = cache, .px = 1 / c.scale, .screen = screen, .visible = screen, .layer_size = .{ .w = screen.w, .h = screen.h }, .rough = by != 1, .fallback = fallback, .picture_left = if (cache.settling == 1) 0 else pictures_per_frame, .window = .{ .x = window.x, .y = window.y } };

    p.artboard(doc, th);
    // Out of memory: nothing is clipped this frame.
    const clips = doc.clips(c.alloc()) catch &.{};
    // Out of memory: shapes in hidden frames show this frame.
    const shown = doc.shown(c.alloc()) catch &.{};
    for (doc.shapes.items, 0..) |*s, i| {
        if (!s.visible or (i < shown.len and !shown[i])) continue;
        // Text is culled once laid out, as it can run past its box.
        if (s.kind != .text and p.offscreen(s)) continue;
        p.clipTo(if (i < clips.len) clips[i] else null);
        switch (s.kind) {
            .rect => p.rectShape(s),
            .ellipse => p.ellipseShape(s),
            .vector => p.vectorShape(s),
            .text => if (fb.edit_text != s.id) p.textShape(s, th),
        }
    }
    p.clipTo(null);
    scaled.end();
    p.makeRoom();
    Drawing.make(&p.missing, &c.text.images);
    // The selection and guides are drawn at the zoom itself.
    var o: Painter = .{ .c = c, .doc = doc, .view = view, .cache = cache, .px = 1 / c.scale, .screen = .{ .w = c.size.w, .h = c.size.h }, .visible = .{ .w = c.size.w, .h = c.size.h }, .layer_size = c.size };
    o.overlay(doc, fb, th);
}

/// Zoom steps a quarter of an octave apart, which a moving zoom is painted at.
const steps_per_octave = 4;

/// The zoom step at or above `zoom`.
fn zoomStep(zoom: f32) f32 {
    return std.math.exp2(@ceil(std.math.log2(zoom) * steps_per_octave - 1e-3) / steps_per_octave);
}

/// How long the zoom rests before it is painted exactly, in seconds.
const zoom_rest = 0.15;

/// Characters of text a moving zoom draws at a new step a frame, at most:
/// about what fits a frame alongside the rest.
const text_per_frame = 2000;

/// Pixels of pictures, as stored, a zoom that comes to rest asks for at
/// their new sizes a frame, at most, after the first, which draws the
/// rest anew: NanoUI decodes a picture whole, whatever size it is drawn
/// at, in the frame that asks.
const pictures_per_frame = 1 << 19;

/// Pictures a moving zoom makes again at its step a frame, at most: a
/// decoded one costs NanoUI a scaling of its pixels, a few ms if large.
const sharpen_per_frame = 2;

/// How much larger than made a moving zoom shows a picture before it makes
/// it again: scaled down, or up a little, it stays sharp enough.
const sharpen_above = 1.25;

/// Pictures of more pixels than this are decoded on threads of their own,
/// off the frame (`Cache.pixels`); smaller ones in it, as NanoUI does.
const decode_apart = 256 * 256;

/// A vector of more pixels than this is drawn in bands (`vectorShape`),
/// unless its path is long, which each band reads.
const band_pixels = 1 << 16;

/// Bytes of pixels decoded off the frame kept, at most; past it, pictures
/// are decoded in the frame again.
const decoded_budget = 256 << 20;

/// Frames at rest that draw pictures as the moving zoom did under their
/// new sizes, at most, should some never be made.
const max_settling = 120;

const transparent: ui.Color = .{ .a = 0 };

/// The vertex type of `ui.Canvas`, for the quads it has no call for: a box
/// with an inside border, and a blurred shadow.
const Instance = @typeInfo(@FieldType(@FieldType(ui.Canvas, "shapes"), "items")).pointer.child;
/// `gpu.Kind.shadow`, which NanoUI doesn't export.
const shadow_kind: f32 = 2;

/// A text shape's styles at `zoom`, plain and for its strong runs,
/// without their color.
fn textStyles(s: document.Shape, zoom: f32) [2]ui.TextStyle {
    const size = s.font_size * zoom;
    const style: ui.TextStyle = .{
        .size = size,
        .line_height = size * s.line_height,
        .family = if (s.font_family.len > 0) s.font_family else null,
        .css_weight = cssWeight(s.font_weight),
        .italic = s.italic,
        .tracking = s.letter_spacing * zoom,
        // As CSS does once letters are spaced.
        .ligatures = s.letter_spacing == 0,
    };
    var strong = style;
    strong.css_weight = cssWeight(s.strong_weight);
    if (s.strong_family.len > 0) strong.family = s.strong_family;
    if (s.strong_size > 0) strong.size = s.strong_size * zoom;
    return .{ style, strong };
}

/// Widths of text in a text shape's styles, for `text_layout.zig`.
const TextMeasure = struct {
    c: *ui.Context,
    styles: *const [2]ui.TextStyle,
    /// The document and shape the inline marks are looked up in.
    doc: ?*const document.Document = null,
    shape: ?*const document.Shape = null,

    fn measure(m: *const TextMeasure) text_layout.Measure {
        return .{ .ctx = m, .width = width, .mark = markWidth };
    }

    fn markWidth(ctx: *const anyopaque, name: []const u8) ?f32 {
        const m: *const TextMeasure = @ptrCast(@alignCast(ctx));
        const mk = (m.doc orelse return null).inlineMark((m.shape orelse return null).*, name) orelse return null;
        return mk.w;
    }

    /// The exact width: `ui.measureText` rounds a box's width up to the
    /// pixel, which, word by word, would wrap lines early, and at each
    /// zoom differently.
    fn width(ctx: *const anyopaque, text: []const u8, is_strong: bool) f32 {
        const m: *const TextMeasure = @ptrCast(@alignCast(ctx));
        const st = m.styles[@intFromBool(is_strong)];
        if (!m.c.text_warmed) _ = ui.measureText(m.c, " ", st, null);
        return m.c.text.width(text, st);
    }
};

/// How text shape `s` lays out in its fonts, at its own size: its lines
/// and where they leave room for marks, for auto layout (`reflow.zig`).
/// Allocates with `a`.
pub fn textLayout(c: *ui.Context, doc: *const document.Document, cache: *Cache, a: std.mem.Allocator, s: *const document.Shape) std.mem.Allocator.Error!reflow.Laid {
    const lines = cache.lines(c, doc, s) orelse return error.OutOfMemory;
    var marks: std.ArrayList(reflow.MarkAt) = .empty;
    var shift = s.firstLineShift();
    for (lines, 0..) |line, i| {
        defer shift = 0;
        const x = shift + switch (s.text_align) {
            .left => 0,
            .center => (s.w - line.w) / 2,
            .right => s.w - line.w,
        };
        for (line.segments) |seg| if (seg.mark)
            try marks.append(a, .{ .name = try a.dupe(u8, seg.text), .x = x + seg.x, .line = i });
    }
    return .{ .lines = lines.len, .marks = try marks.toOwnedSlice(a) };
}

/// `box` grown to hold everything `doc`'s shown shapes draw, with room to
/// spare: their strokes and shadows, and text that runs past its own box.
/// In design units.
pub fn extent(c: *ui.Context, doc: *const document.Document, cache: *Cache, box: canvas.Rect) std.mem.Allocator.Error!canvas.Rect {
    const clips = try doc.clips(c.alloc());
    const shown = try doc.shown(c.alloc());
    var all = box;
    for (doc.shapes.items, clips, shown) |*s, clip, shows| {
        if (!shows) continue;
        var r = Painter.upright(.{ .x = s.x, .y = s.y, .w = s.w, .h = s.h });
        if (s.kind == .text) {
            const styles = textStyles(s.*, 1);
            r = textBounds(s, cache.lines(c, doc, s) orelse return error.OutOfMemory, @max(styles[0].line_height, styles[1].line_height), 1, r);
        } else r = outset(r, reachOf(s, 1));
        if (clip) |cl| r = intersect(r, .{ .x = cl.x, .y = cl.y, .w = cl.w, .h = cl.h });
        if (r.w > 0 and r.h > 0) all = all.merge(.{ .x = r.x, .y = r.y, .w = r.w, .h = r.h });
    }
    return all;
}

/// How far shape `s` (not text) draws past its box at `zoom`, at most.
fn reachOf(s: *const document.Shape, zoom: f32) f32 {
    return s.reach() * zoom + 2;
}

/// What `lines` of text shape `s`, whose box is `r` at `zoom`, can cover:
/// a line's and a letter's room around them for what glyphs reach past.
fn textBounds(s: *const document.Shape, lines: []const text_layout.Line, line_height: f32, zoom: f32, r: ui.Rect) ui.Rect {
    const anchor = switch (s.text_align) {
        .left => r.x,
        .center => r.x + r.w / 2,
        .right => r.x + r.w,
    };
    const shift = @abs(s.firstLineShift() * zoom);
    const size = s.font_size * zoom;
    var reach = size + shift;
    for (lines) |line| reach = @max(reach, line.w * zoom + size + shift);
    return .{
        .x = anchor - reach,
        .y = r.y - line_height,
        .w = 2 * reach,
        .h = (@as(f32, @floatFromInt(lines.len)) + 2) * line_height,
    };
}

/// What painting worked out once and keeps from frame to frame, so a
/// frame that only pans or zooms doesn't do it again: text laid out at its
/// own size, vectors' SVG documents, and pictures' decoded bytes. Each is
/// found by what decides it, so an edit finds a new one. Kept by the
/// editor and given to `paint` every frame.
pub const Cache = struct {
    arena: std.heap.ArenaAllocator,
    /// Lines at the shape's own size, by what decides them (`textKey`).
    texts: std.AutoHashMapUnmanaged(u64, []const text_layout.Line) = .empty,
    /// Vector SVG documents, by what they draw (`vectorShape`).
    vectors: std.AutoHashMapUnmanaged(u64, []const u8) = .empty,
    /// Pictures, by the address of their data URL, which the document
    /// keeps once (`Document.interned`) for as long as it is open.
    pictures: std.AutoHashMapUnmanaged(usize, Picture) = .empty,
    /// The zoom painted last, and when it last changed (`zooming`).
    zoom: ?f32 = null,
    zoomed_at: f64 = -std.math.inf(f64),
    /// Large pictures decoded off the frame, by the hash of their key, in
    /// `decode_gpa`, which threads may share; kept while the cache is.
    decodes: std.AutoHashMapUnmanaged(u64, *Decode) = .empty,
    /// Bytes of pixels they hold or will.
    decoded_bytes: u64 = 0,
    /// Threads decoding now, and how many may.
    threads: usize = 0,
    decodes_at_once: usize = 2,
    /// The zoom step a moving zoom is painted at; null once it rests.
    step: ?f32 = null,
    /// The view painted last at rest, exactly: a moving zoom asks for
    /// pictures at the sizes they were drawn at then.
    rested: ?canvas.Canvas = null,
    /// Frames since the zoom came to rest whose pictures are still being
    /// made at their new sizes; 0 once they are.
    settling: u8 = 0,
    /// The frame `settling` was last decided in.
    decided: u64 = std.math.maxInt(u64),
    /// The zoom each text shape was drawn at last, by id (`textShape`).
    text_zooms: std.AutoHashMapUnmanaged(document.Id, f32) = .empty,
    /// The zoom each picture was last asked for at its exact size, by
    /// its shape's id (`image`).
    picture_zooms: std.AutoHashMapUnmanaged(document.Id, f32) = .empty,
    /// The zoom and box each picture a zoom made again at its step, by its
    /// shape's id, until the canvas settles; the rest as at `rested`.
    pictures_made: std.AutoHashMapUnmanaged(document.Id, Made) = .empty,
    /// A paint since `settling` was last decided left text or pictures
    /// for a later frame to draw at the zoom it rests at.
    deferred: bool = false,

    /// A picture decoded on a thread of its own (`pixels`).
    const Decode = struct {
        /// Its own copy of the encoded bytes: the cache's may go meanwhile.
        bytes: []u8,
        started: bool = false,
        thread: ?std.Thread = null,
        /// Set by the thread once `result` is.
        done: std.atomic.Value(bool) = .init(false),
        /// Null when the bytes are no picture.
        result: ?ui.DecodedImage = null,
        /// The picture halved again and again: NanoUI makes each size from
        /// the smallest at least as large, not from every pixel decoded.
        halves: [8]ui.ImageSource.Pixels = undefined,
        halved: u8 = 0,

        fn run(d: *Decode) void {
            d.result = ui.decodeImage(decode_gpa, d.bytes, 4096) catch null;
            decode_gpa.free(d.bytes);
            d.bytes = &.{};
            if (d.result) |r| d.halve(r.pixels());
            d.done.store(true, .release);
        }

        /// Averages each two by two pixels of `from` into one, down to a
        /// longest side of 256.
        fn halve(d: *Decode, from: ui.ImageSource.Pixels) void {
            var src = from;
            while (d.halved < d.halves.len and @max(src.width, src.height) >= 512) {
                const w = @max(1, src.width / 2);
                const h = @max(1, src.height / 2);
                const out = decode_gpa.alloc(u8, @as(usize, w) * h * 4) catch return;
                for (0..h) |y| for (0..w) |x| {
                    const y1 = @min(2 * y + 1, src.height - 1);
                    const x1 = @min(2 * x + 1, src.width - 1);
                    for (0..4) |k| {
                        var sum: u32 = 0;
                        for ([2]usize{ 2 * y, y1 }) |sy| for ([2]usize{ 2 * x, x1 }) |sx| {
                            sum += src.bgra[(sy * src.width + sx) * 4 + k];
                        };
                        out[(y * w + x) * 4 + k] = @intCast((sum + 2) / 4);
                    }
                };
                src = .{ .bgra = out, .width = w, .height = h };
                d.halves[d.halved] = src;
                d.halved += 1;
            }
        }

        /// The pixels to make the picture from at `side` pixels on its
        /// longest side.
        fn at(d: *const Decode, r: ui.DecodedImage, side: f32) ui.ImageSource.Pixels {
            // NanoUI keeps large pictures at sides of whole 64 pixels.
            const need = if (side > 512) std.mem.alignForward(u32, @intFromFloat(@ceil(side)), 64) else @as(u32, @intFromFloat(@ceil(side)));
            var i = d.halved;
            while (i > 0) : (i -= 1) {
                const h = d.halves[i - 1];
                if (@max(h.width, h.height) >= need) return h;
            }
            return r.pixels();
        }

        fn deinit(d: *Decode) void {
            if (d.thread) |t| t.join();
            decode_gpa.free(d.bytes);
            if (d.result) |r| r.deinit(decode_gpa);
            for (d.halves[0..d.halved]) |h| decode_gpa.free(h.bgra);
            decode_gpa.destroy(d);
        }
    };

    const Made = struct { zoom: f32, w: f32, h: f32 };

    const PictureSource = union(enum) { bytes, waiting, pixels: ui.ImageSource.Pixels };

    const Picture = struct {
        /// The length of the URL and the hash of its end, which tell it from
        /// another kept at the same address once the first is gone.
        len: usize,
        tail: u64,
        key: []const u8,
        bytes: []const u8,
    };

    /// Kept up to this much, then all let go to be made again as needed.
    const budget = 128 << 20;

    pub fn init(gpa: std.mem.Allocator) Cache {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(cache: *Cache) void {
        var it = cache.decodes.valueIterator();
        while (it.next()) |d| d.*.deinit();
        cache.decodes.deinit(decode_gpa);
        cache.arena.deinit();
    }

    /// Whether pictures are still being decoded off the frame: frames until
    /// it is false show them all.
    pub fn decoding(cache: *const Cache) bool {
        var it = cache.decodes.valueIterator();
        while (it.next()) |d| if (!d.*.done.load(.acquire) or d.*.thread != null) return true;
        return false;
    }

    /// Waits until those being decoded are done, for the next frame to show.
    pub fn finishDecodes(cache: *Cache) void {
        var it = cache.decodes.valueIterator();
        while (it.next()) |d| if (d.*.thread) |t| {
            t.join();
            d.*.thread = null;
            cache.threads -= 1;
        };
    }

    /// Picks up decodes that finished and starts those waiting, while
    /// room allows; asks for frames until none is left to finish.
    fn pumpDecodes(cache: *Cache, c: *ui.Context) void {
        var waiting = false;
        var it = cache.decodes.valueIterator();
        while (it.next()) |dp| {
            const d = dp.*;
            if (d.thread) |t| if (d.done.load(.acquire)) {
                t.join();
                d.thread = null;
                cache.threads -= 1;
            };
            if (!d.done.load(.acquire)) waiting = true;
        }
        if (!waiting) return;
        cache.startDecodes();
        c.frameIn(1.0 / 60.0);
    }

    /// Starts decodes that wait, while room allows.
    fn startDecodes(cache: *Cache) void {
        var it = cache.decodes.valueIterator();
        while (it.next()) |dp| {
            if (cache.threads >= cache.decodes_at_once) break;
            const d = dp.*;
            if (d.started) continue;
            d.started = true;
            d.thread = std.Thread.spawn(.{}, Decode.run, .{d}) catch {
                // No thread: decoded here, this once.
                d.run();
                continue;
            };
            cache.threads += 1;
        }
    }

    /// Where the pixels of `pic`, `size` pixels large, come from: a large
    /// picture decoded off the frame, once, or `.waiting` until it is; a
    /// small one, or one past `decoded_budget`, from its bytes in the frame.
    /// `side`: the longest side in pixels it is to be made at.
    fn pixels(cache: *Cache, pic: Picture, size: ui.Size, side: f32) PictureSource {
        const own = @as(u64, @intFromFloat(size.w)) * @as(u64, @intFromFloat(size.h));
        if (own <= decode_apart) return .bytes;
        const k = std.hash.Wyhash.hash(0, pic.key);
        if (cache.decodes.get(k)) |d| {
            // Only from the next frame on, so what a frame shows doesn't
            // depend on when a thread is done.
            if (d.thread != null or !d.done.load(.acquire)) return .waiting;
            return if (d.result) |r| .{ .pixels = d.at(r, side) } else .bytes;
        }
        // With its halves, a third more.
        const kept = own * 4 / 3 * 4;
        if (cache.decoded_bytes + kept > decoded_budget) return .bytes;
        const d = decode_gpa.create(Decode) catch return .bytes;
        d.* = .{ .bytes = decode_gpa.dupe(u8, pic.bytes) catch {
            decode_gpa.destroy(d);
            return .bytes;
        } };
        cache.decodes.put(decode_gpa, k, d) catch {
            d.deinit();
            return .bytes;
        };
        cache.decoded_bytes += kept;
        // Now, while the rest of the frame is made.
        cache.startDecodes();
        return .waiting;
    }

    /// The next view is painted exactly, however far it is from the last:
    /// nobody watches the zoom move there.
    pub fn jump(cache: *Cache) void {
        cache.zoom = null;
        cache.rested = null;
        cache.settling = 0;
    }

    /// Whether the zoom has moved in the last `zoom_rest` seconds; asks for
    /// a frame once it has rested that long, to paint it exactly.
    fn zooming(cache: *Cache, c: *ui.Context, zoom: f32) bool {
        if (cache.zoom) |was| if (was != zoom) {
            cache.zoomed_at = c.time;
        };
        cache.zoom = zoom;
        const since: f32 = @floatCast(c.time - cache.zoomed_at);
        if (since >= zoom_rest) {
            cache.step = null;
            return false;
        }
        c.frameIn(zoom_rest - since);
        return true;
    }

    /// Lets everything go once it holds more than `budget`; only between
    /// frames, as what a frame drew points into it.
    fn trim(cache: *Cache) void {
        if (cache.arena.queryCapacity() <= budget) return;
        _ = cache.arena.reset(.retain_capacity);
        cache.texts = .empty;
        cache.text_zooms = .empty;
        cache.picture_zooms = .empty;
        cache.pictures_made = .empty;
        cache.vectors = .empty;
        cache.pictures = .empty;
    }

    /// The lines of text shape `s` at its own size, as auto layout and
    /// the canvas at every zoom break them. A text with inline marks is
    /// laid out afresh each time, as its room depends on other layers.
    /// Null when out of memory.
    fn lines(cache: *Cache, c: *ui.Context, doc: *const document.Document, s: *const document.Shape) ?[]const text_layout.Line {
        const marked = std.mem.find(u8, s.text, "{{") != null;
        const key = textKey(s);
        if (!marked) if (cache.texts.get(key)) |kept| return kept;
        const styles = textStyles(s.*, 1);
        const m: TextMeasure = .{ .c = c, .styles = &styles, .doc = doc, .shape = s };
        const laid = text_layout.layout(c.alloc(), s.*, s.w, s.text_indent, m.measure()) catch return null;
        // Fonts only measure once text has been drawn: kept from then on.
        if (marked or !c.text_warmed) return laid;
        const a = cache.arena.allocator();
        const kept = a.alloc(text_layout.Line, laid.len) catch return laid;
        for (laid, kept) |line, *k| {
            const segments = a.alloc(text_layout.Segment, line.segments.len) catch return laid;
            for (line.segments, segments) |seg, *sg| {
                sg.* = seg;
                // Its own copy: the shape's text may change or go.
                sg.text = a.dupe(u8, seg.text) catch return laid;
            }
            k.* = .{ .segments = segments, .w = line.w };
        }
        cache.texts.put(a, key, kept) catch return laid;
        return kept;
    }

    /// The bytes of the picture at data URL `url` and the key it is drawn
    /// by; null when it isn't a base64 data URL.
    fn picture(cache: *Cache, url: []const u8) ?Picture {
        const tail = std.hash.Wyhash.hash(0, url[url.len - @min(url.len, 64) ..]);
        const at = @intFromPtr(url.ptr);
        if (cache.pictures.get(at)) |pic| if (pic.len == url.len and pic.tail == tail) return pic;
        const a = cache.arena.allocator();
        const bytes = decodeDataUrl(a, url) orelse return null;
        const key = a.print("kann-was-image-{x}", .{std.hash.Wyhash.hash(0, url)}) catch return null;
        const pic: Picture = .{ .len = url.len, .tail = tail, .key = key, .bytes = bytes };
        cache.pictures.put(a, at, pic) catch {};
        return pic;
    }
};

/// What decides how text shape `s` lays out (`text_layout.zig`) at its own
/// size, in its fonts.
fn textKey(s: *const document.Shape) u64 {
    var h: std.hash.Wyhash = .init(0);
    inline for (.{ "text", "font_family", "strong_family" }) |f| {
        h.update(@field(s, f));
        h.update(&.{0});
    }
    inline for (.{ "w", "font_size", "font_weight", "letter_spacing", "line_height", "strong_weight", "strong_size", "underline_thickness", "text_indent" }) |f|
        h.update(std.mem.asBytes(&@field(s, f)));
    h.update(&.{ @intFromBool(s.italic), @intFromBool(s.wrap), @intFromEnum(s.wrap_style) });
    return h.final();
}

/// The pictures NanoUI keeps, which it doesn't export.
const Images = @FieldType(@typeInfo(@FieldType(ui.Context, "text")).pointer.child, "images");

/// An SVG document to draw, in pixels.
const Drawing = struct {
    text: []const u8,
    width: u32,
    height: u32,
    made: ?ui.DecodedImage = null,

    const Map = std.AutoArrayHashMapUnmanaged(u64, Drawing);

    /// Fewer pixels take less time than starting a thread for them is worth.
    const worth_a_thread = 1 << 14;

    /// Draws them all into `images`, on several threads at once.
    fn make(missing: *Map, images: *Images) void {
        const all = missing.values();
        if (all.len == 0) return;
        var pixels: usize = 0;
        for (all) |one| pixels += @as(usize, one.width) * one.height;
        var next: std.atomic.Value(usize) = .init(0);
        var threads: [15]?std.Thread = @splat(null);
        const cpus = std.Thread.getCpuCount() catch 1;
        const others = threads[0 .. std.math.clamp(@min(all.len, pixels / worth_a_thread), 1, @min(cpus, threads.len + 1)) - 1];
        for (others) |*t| t.* = std.Thread.spawn(.{}, run, .{ missing, images, &next }) catch null;
        run(missing, images, &next);
        for (others) |t| if (t) |one| one.join();
        for (missing.keys(), all) |key, one| {
            if (one.made) |made| if (images.decoded.put(images.gpa, .{ .key = key, .side = 0 }, made)) {
                images.kept_bytes += made.bgra.len;
            } else |_| made.deinit(images.gpa);
            // Finds it there, or draws it if there was no memory for it.
            _ = one.draw(key, images);
        }
    }

    fn run(missing: *const Map, images: *const Images, next: *std.atomic.Value(usize)) void {
        var own: Images = .{ .gpa = images.gpa, .limits = images.limits, .device_side = images.device_side };
        defer own.deinit();
        while (true) {
            const i = next.fetchAdd(1, .monotonic);
            if (i >= missing.count()) return;
            const one = &missing.values()[i];
            one.made = one.draw(missing.keys()[i], &own);
            // They are `one`'s now.
            own.decoded.clearRetainingCapacity();
            own.kept_bytes = 0;
        }
    }

    fn draw(one: Drawing, key: u64, images: *Images) ?ui.DecodedImage {
        return images.infoSvg(key, one.text, .{ .width = one.width, .height = one.height, .current = .{ 0, 0, 0, 1 } });
    }
};

const Painter = struct {
    c: *ui.Context,
    doc: *const document.Document,
    view: *const canvas.Canvas,
    cache: *Cache,
    /// One device pixel, in points.
    px: f32,
    /// The layer shapes go into. Null after a text shape, so the next shape
    /// starts a layer above that text.
    cv: ?*ui.Canvas = null,
    /// The clip of the box shapes go into now, and that box.
    clip: ?document.Document.Clip = null,
    clip_box: ?ui.Div = null,
    /// The size of that box, or of `screen` without one.
    layer_size: ui.Size = .{},
    /// The box's top left on screen: what goes in it is placed from there.
    origin: ui.Point = .{},
    /// The screen, in points from the canvas's top left, as painted at
    /// `view`'s zoom: larger than the window while a zoom is scaled down.
    screen: ui.Rect,
    /// What can show on screen, in points from the canvas's top left.
    visible: ui.Rect = .{},
    /// Painted for a moving zoom: text is placed by its widths at its own
    /// size, not measured again at this one.
    rough: bool = false,
    /// Pictures are being made at their sizes at rest: each is drawn as the
    /// moving zoom made it under its new one meanwhile.
    fallback: bool = false,
    /// The canvas's top left in the window, which transforms are about.
    window: ui.Point = .{},
    /// Characters of text this frame may still draw at a new zoom step.
    text_left: usize = text_per_frame,
    /// Pixels of pictures this frame may still decode at a new size.
    picture_left: f32 = pictures_per_frame,
    /// Pictures this frame of a moving zoom may still make at its step.
    sharpen_left: u8 = sharpen_per_frame,
    /// The drawings NanoUI doesn't have yet, by their keys.
    missing: Drawing.Map = .empty,
    /// How many pixels each picture and drawing takes in NanoUI's atlas, by
    /// its key.
    room: std.AutoArrayHashMapUnmanaged(u64, f32) = .empty,

    /// Puts the shapes that follow in a box cut to `clip`, or in none.
    fn clipTo(p: *Painter, clip: ?document.Document.Clip) void {
        if (std.meta.eql(p.clip, clip)) return;
        if (p.clip_box) |b| b.end();
        p.clip_box = null;
        p.clip = clip;
        p.cv = null;
        p.origin = .{};
        p.visible = p.screen;
        p.layer_size = .{ .w = p.screen.w, .h = p.screen.h };
        const cl = clip orelse return;
        const r = p.snapRect(upright(p.view.rectToScreen(.{ .x = cl.x, .y = cl.y, .w = cl.w, .h = cl.h })));
        p.clip_box = ui.div(p.c).absolute().offset(r.x, r.y).w(r.w).h(r.h).clip().rounded(cl.radius * p.view.zoom);
        p.origin = .{ .x = r.x, .y = r.y };
        p.layer_size = .{ .w = r.w, .h = r.h };
        p.visible = intersect(p.visible, r);
    }

    /// A screen rect as placed in the current box.
    fn local(p: *const Painter, r: ui.Rect) ui.Rect {
        return .{ .x = r.x - p.origin.x, .y = r.y - p.origin.y, .w = r.w, .h = r.h };
    }

    /// An absolutely placed box at screen point `x`, `y`, for a leaf such as
    /// text or a picture above the shapes so far.
    fn place(p: *Painter, x: f32, y: f32) ui.Div {
        p.cv = null;
        return ui.div(p.c).absolute().offset(x - p.origin.x, y - p.origin.y);
    }

    fn layer(p: *Painter) *ui.Canvas {
        if (p.cv) |cv| return cv;
        // Sized, not filling its box: NanoUI builds the frame again for a
        // canvas it has no size for yet, which every layer that moves to
        // another place among the boxes is.
        const cv = ui.canvas(p.c, .{ .absolute = true, .width = .{ .px = p.layer_size.w }, .height = .{ .px = p.layer_size.h } });
        p.cv = cv;
        return cv;
    }

    fn snap(p: *const Painter, v: f32) f32 {
        return @round(v / p.px) * p.px;
    }

    /// `r` with its edges on device pixels, at least one pixel each way.
    fn snapRect(p: *const Painter, r: ui.Rect) ui.Rect {
        const x0 = p.snap(r.x);
        const y0 = p.snap(r.y);
        const x1 = @max(p.snap(r.x + r.w), x0 + p.px);
        const y1 = @max(p.snap(r.y + r.h), y0 + p.px);
        return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
    }

    /// A line `w` points wide, in whole device pixels and at least one, so
    /// a hairline stays visible when zoomed out.
    fn snapWidth(p: *const Painter, w: f32) f32 {
        return @max(1, @round(w / p.px)) * p.px;
    }

    /// A screen box, its corner at the top left.
    fn upright(r: canvas.Rect) ui.Rect {
        return .{ .x = @min(r.x, r.x + r.w), .y = @min(r.y, r.y + r.h), .w = @abs(r.w), .h = @abs(r.h) };
    }

    /// A shape's box on screen, snapped to device pixels, as placed in the
    /// current box.
    fn box(p: *const Painter, s: *const document.Shape) ui.Rect {
        return p.local(p.screenBox(s));
    }

    fn screenBox(p: *const Painter, s: *const document.Shape) ui.Rect {
        return p.snapRect(upright(p.view.rectToScreen(.{ .x = s.x, .y = s.y, .w = s.w, .h = s.h })));
    }

    /// Whether nothing of shape `s` (not text), its stroke and shadow
    /// included, lands on screen.
    fn offscreen(p: *const Painter, s: *const document.Shape) bool {
        const r = upright(p.view.rectToScreen(.{ .x = s.x, .y = s.y, .w = s.w, .h = s.h }));
        const out = intersect(outset(r, reachOf(s, p.view.zoom)), p.screen);
        return out.w <= 0 or out.h <= 0;
    }

    fn artboard(p: *Painter, doc: *const document.Document, th: Theme) void {
        const r = p.snapRect(upright(p.view.rectToScreen(.{ .w = doc.width, .h = doc.height })));
        const cv = p.layer();
        const bg = doc.background orelse return quad(cv, r, transparent, th.artboard_edge, p.snapWidth(1), 0);
        add(cv, .{
            .rect = .{ r.x, r.y + 2, r.w, r.h },
            .color = rgba(th.artboard_shadow),
            .border_width = 8,
            .kind = shadow_kind,
        });
        quad(cv, r, color(bg, 1), transparent, 0, 0);
    }

    /// The stroke width of `s` on screen, 0 for none, at most half of `r`.
    fn strokeWidth(p: *const Painter, s: *const document.Shape, r: ui.Rect) f32 {
        if (s.stroke == null or s.stroke_width <= 0) return 0;
        return @min(p.snapWidth(s.stroke_width * p.view.zoom), @min(r.w, r.h) / 2);
    }

    fn rectShape(p: *Painter, s: *const document.Shape) void {
        const r = p.box(s);
        const fill = color(s.fill, s.opacity);
        const bw = p.strokeWidth(s, r);
        const radius = @min(s.corner_radius * p.view.zoom, @min(r.w, r.h) / 2);
        p.shadow(s, r, radius);
        if (s.backdrop_blur > 0) p.backdropBlur(s, r, radius);
        if (s.image.len > 0 and p.image(s, r, radius)) {
            // The stroke goes above the picture, in a layer of its own.
            quad(p.layer(), r, transparent, color(s.stroke, s.opacity), bw, radius);
            return;
        }
        if (s.gradient.len > 0) {
            if (fill.a > 0) {
                if (s.fades()) p.fadedFill(s, r, radius) else quad(p.layer(), r, fill, transparent, 0, radius);
            }
            p.gradients(s, r);
            if (bw > 0) quad(p.layer(), r, transparent, color(s.stroke, s.opacity), bw, radius);
            return;
        }
        if (fill.a == 0 and bw == 0) return;
        if (fill.a > 0 and s.fades()) {
            p.fadedFill(s, r, radius);
            if (bw > 0) quad(p.layer(), r, transparent, color(s.stroke, s.opacity), bw, radius);
            return;
        }
        quad(p.layer(), r, fill, color(s.stroke, s.opacity), bw, radius);
    }

    /// Panes that blur what was painted under the frame, as CSS's
    /// backdrop-filter, below its own fill. Where the frame fades, the
    /// blur fades with it, as a CSS mask-image fades it: in bands, each
    /// blurred by the fade's opacity at its middle.
    fn backdropBlur(p: *Painter, s: *const document.Shape, r: ui.Rect, radius: f32) void {
        const blur = s.backdrop_blur * p.view.zoom;
        const vertical = s.fade_top > 0 or s.fade_bottom > 0;
        const across = s.fade_left > 0 or s.fade_right > 0;
        if (!vertical and !across) {
            const pane = p.place(r.x + p.origin.x, r.y + p.origin.y).w(r.w).h(r.h).rounded(radius)
                .glass(.{ .style = .frost, .blur = blur });
            pane.end();
            return;
        }
        const stops = if (vertical) document.Shape.fadeStops(s.fade_top, s.fade_bottom) else document.Shape.fadeStops(s.fade_left, s.fade_right);
        const bands = 24;
        const step = (if (vertical) r.h else r.w) / bands;
        for (0..bands) |i| {
            const at = (@as(f32, @floatFromInt(i)) + 0.5) / bands;
            const o = fadeAt(stops, at);
            if (o <= 0.01) continue;
            const d = step * @as(f32, @floatFromInt(i));
            const band = if (vertical)
                p.place(r.x + p.origin.x, r.y + d + p.origin.y).w(r.w).h(step)
            else
                p.place(r.x + d + p.origin.x, r.y + p.origin.y).w(step).h(r.h);
            const pane = band.glass(.{ .style = .frost, .blur = blur * o });
            pane.end();
        }
    }

    fn ellipseShape(p: *Painter, s: *const document.Shape) void {
        const r = p.box(s);
        const fill = color(s.fill, s.opacity);
        const bw = p.strokeWidth(s, r);
        p.shadow(s, r, @min(r.w, r.h) / 2);
        if (s.image.len > 0 and p.image(s, r, 0)) {
            p.ellipse(r, transparent, color(s.stroke, s.opacity), bw);
            return;
        }
        if (s.gradient.len > 0) {
            if (fill.a > 0) {
                if (s.fades()) p.fadedFill(s, r, 0) else p.ellipse(r, fill, transparent, 0);
            }
            p.gradients(s, r);
            if (bw > 0) p.ellipse(r, transparent, color(s.stroke, s.opacity), bw);
            return;
        }
        if (fill.a == 0 and bw == 0) return;
        if (fill.a > 0 and s.fades()) {
            p.fadedFill(s, r, 0);
            if (bw > 0) p.ellipse(r, transparent, color(s.stroke, s.opacity), bw);
            return;
        }
        p.ellipse(r, fill, color(s.stroke, s.opacity), bw);
    }

    /// The fill of `s`, which fades, over the box `r`: an SVG document of
    /// the part that shows, as SVG export writes it, so the fade is smooth.
    fn fadedFill(p: *Painter, s: *const document.Shape, r: ui.Rect, radius: f32) void {
        const screen: ui.Rect = .{ .x = r.x + p.origin.x, .y = r.y + p.origin.y, .w = r.w, .h = r.h };
        const in_view = intersect(screen, p.visible);
        if (in_view.w <= 0 or in_view.h <= 0) return;
        const shown = p.snapRect(in_view);
        // The shape in screen points from its box's top left, with neither
        // a stroke nor a shadow: they are drawn as for any other shape.
        var at_box = s.*;
        at_box.x = 0;
        at_box.y = 0;
        at_box.w = r.w;
        at_box.h = r.h;
        at_box.corner_radius = radius;
        at_box.opacity = 1;
        var out: std.Io.Writer.Allocating = .init(p.c.alloc());
        const w = &out.writer;
        w.print("<svg xmlns=\"http://www.w3.org/2000/svg\" preserveAspectRatio=\"none\" viewBox=\"{d} {d} {d} {d}\">", .{ shown.x - screen.x, shown.y - screen.y, shown.w, shown.h }) catch return;
        svg.writeFadedFill(w, at_box, 1) catch return;
        w.writeAll("</svg>") catch return;
        p.drawing(std.hash.Wyhash.hash(0, out.written()), out.written(), shown, s.opacity);
    }

    /// The gradients of `s` over the box `r`: an SVG document of the part
    /// that shows, in design units, as SVG export writes them.
    fn gradients(p: *Painter, s: *const document.Shape, r: ui.Rect) void {
        const screen: ui.Rect = .{ .x = r.x + p.origin.x, .y = r.y + p.origin.y, .w = r.w, .h = r.h };
        const in_view = intersect(screen, p.visible);
        if (in_view.w <= 0 or in_view.h <= 0) return;
        const shown = p.snapRect(in_view);
        // Units per screen point across and down the box.
        const kx = s.w / @max(r.w, 1e-3);
        const ky = s.h / @max(r.h, 1e-3);
        var at_box = s.*;
        at_box.x = 0;
        at_box.y = 0;
        at_box.opacity = 1;
        var out: std.Io.Writer.Allocating = .init(p.c.alloc());
        const w = &out.writer;
        w.print("<svg xmlns=\"http://www.w3.org/2000/svg\" preserveAspectRatio=\"none\" viewBox=\"{d} {d} {d} {d}\">", .{ (shown.x - screen.x) * kx, (shown.y - screen.y) * ky, shown.w * kx, shown.h * ky }) catch return;
        var defs: usize = 0;
        svg.writeGradients(p.c.alloc(), w, at_box, &defs) catch return;
        w.writeAll("</svg>") catch return;
        p.drawing(std.hash.Wyhash.hash(0, out.written()), out.written(), shown, s.opacity);
    }

    /// The shape's shadow under the box `r`, its corners `radius` round.
    fn shadow(p: *Painter, s: *const document.Shape, r: ui.Rect, radius: f32) void {
        const sc = color(s.shadow, s.opacity);
        if (sc.a == 0) return;
        const z = p.view.zoom;
        add(p.layer(), .{
            .rect = .{ r.x + s.shadow_x * z, r.y + s.shadow_y * z, r.w, r.h },
            .color = rgba(sc),
            .radius = -radius,
            // NanoUI blurs by a standard deviation: half the blur's width.
            .border_width = s.shadow_blur * z / 2,
            .kind = shadow_kind,
        });
    }

    /// The shape's fill, then its picture over it, both cut to the ellipse
    /// `s` is or to a box with corners of `radius`; false
    /// when the picture can't be read, for the caller to draw the fill as
    /// if it had none.
    fn image(p: *Painter, s: *const document.Shape, r: ui.Rect, radius: f32) bool {
        const screen: ui.Rect = .{ .x = r.x + p.origin.x, .y = r.y + p.origin.y, .w = r.w, .h = r.h };
        if (intersect(screen, p.visible).w <= 0 or r.w < 1 or r.h < 1) return true;
        const pic = p.cache.picture(s.image) orelse return false;
        const size = ui.imageSize(p.c, pic.key, pic.bytes) orelse return false;
        const fill = color(s.fill, s.opacity);
        if (fill.a > 0) {
            if (s.fades()) p.fadedFill(s, r, radius) else if (s.kind == .ellipse) p.ellipse(r, fill, transparent, 0) else quad(p.layer(), r, fill, transparent, 0, radius);
        }
        if (s.gradient.len > 0) p.gradients(s, r);
        const made = p.madeAt(s);
        if (p.rough) {
            // Those it shows blurred, larger than made, a few a frame made
            // again at the step's size, once decoded; the rest scaled from
            // the size they were made at last.
            const zoom = p.cache.zoom orelse p.view.zoom;
            const stale = if (made) |m| zoom / m.zoom > sharpen_above else true;
            if (!stale or p.sharpen_left == 0 or p.cache.pixels(pic, size, 0) == .waiting)
                return p.picture(s, r, radius, pic, size, made);
            p.sharpen_left -= 1;
            p.keepMade(s, r);
            return p.picture(s, r, radius, pic, size, null);
        }
        if (p.fallback) {
            // Made at its new size once its turn comes: until then only as
            // the moving zoom drew it.
            const z = p.view.zoom;
            if (p.cache.picture_zooms.get(s.id) != z) {
                if (p.picture_left <= 0) {
                    p.cache.deferred = true;
                    return p.picture(s, r, radius, pic, size, made);
                }
                p.picture_left -= size.w * size.h;
                p.cache.picture_zooms.put(p.cache.arena.allocator(), s.id, z) catch {};
            }
            _ = p.picture(s, r, radius, pic, size, made);
        }
        return p.picture(s, r, radius, pic, size, null);
    }

    /// The zoom and box picture `s` was made at last: as kept, else as at
    /// the zoom the canvas last rested at; null before it has.
    fn madeAt(p: *const Painter, s: *const document.Shape) ?Cache.Made {
        if (p.cache.pictures_made.get(s.id)) |m| return m;
        const rest = p.cache.rested orelse return null;
        const was = p.snapRect(upright(rest.rectToScreen(.{ .x = s.x, .y = s.y, .w = s.w, .h = s.h })));
        return .{ .zoom = rest.zoom, .w = was.w, .h = was.h };
    }

    /// Keeps that picture `s` is made at this zoom, on its box `r`.
    fn keepMade(p: *Painter, s: *const document.Shape, r: ui.Rect) void {
        p.cache.pictures_made.put(p.cache.arena.allocator(), s.id, .{ .zoom = p.view.zoom, .w = r.w, .h = r.h }) catch {};
    }

    /// The picture `pic` of `s` onto its box `r`, at its size there, or
    /// at the size it was `made` at and scaled onto the box.
    fn picture(p: *Painter, s: *const document.Shape, r: ui.Rect, radius: f32, pic: Cache.Picture, size: ui.Size, made: ?Cache.Made) bool {
        // NanoUI makes a picture again for every size it is asked at, in
        // the frame that asks: so most frames of a moving zoom ask for it
        // at a size it already has, scaled by `k` onto its box.
        var w = r.w;
        var h = r.h;
        var k: f32 = 1;
        if (made) |m| {
            w = m.w;
            h = m.h;
            k = p.view.zoom / m.zoom;
        }
        const ia = size.w / @max(size.h, 1);
        const ba = w / @max(h, 1e-3);
        // How many times the box's width and height the picture's are.
        const across: f32, const down: f32 = switch (s.image_fit) {
            .stretch => .{ 1, 1 },
            .cover => if (ia > ba) .{ ia / ba, 1 } else .{ 1, ba / ia },
            .contain => if (ia > ba) .{ 1, ba / ia } else .{ ia / ba, 1 },
        };
        // The part of the picture in the box: past its edges where it leaves
        // room, which a box around the picture then cuts away.
        const part: [4]f32 = .{ (1 - 1 / across) / 2, (1 - 1 / down) / 2, (1 + 1 / across) / 2, (1 + 1 / down) / 2 };
        const x = r.x + p.origin.x;
        const y = r.y + p.origin.y;
        const inset: ui.Point = .{ .x = @max(0, (1 - across) / 2 * w * k), .y = @max(0, (1 - down) / 2 * h * k) };
        const cut: ?ui.Div = if (s.image_fit == .contain)
            p.place(x + inset.x, y + inset.y).w(w * k - 2 * inset.x).h(h * k - 2 * inset.y).clip()
        else
            null;
        defer if (cut) |d| d.end();
        const holder = if (cut != null) ui.div(p.c).absolute().offset(-inset.x, -inset.y) else p.place(x, y);
        defer holder.end();

        // The longest side NanoUI makes the picture at (`imageSide` there).
        const longest = @max(w * across, h * down);
        // It rounds corners evenly, so an ellipse is a circle stretched to
        // its box, of the diameter that makes the picture at that side.
        const made_box: ui.Size = if (s.kind == .ellipse) round: {
            const d = longest / @max(across, down);
            break :round .{ .w = d, .h = d };
        } else .{ .w = w, .h = h };
        // Scaled about its own top left onto the box. A transform, not
        // `scale`, which would shrink the clip of the frame it is in along
        // with it.
        const kx = w * k / made_box.w;
        const ky = h * k / made_box.h;
        if (kx != 1 or ky != 1) {
            const ax = p.window.x + x;
            const ay = p.window.y + y;
            p.c.node(holder.index).style.transform = .{ .a = kx, .d = ky, .e = ax * (1 - kx), .f = ay * (1 - ky) };
        }
        const side = longest * p.c.scale;
        const most = @min(@max(size.w, size.h), side + 64);
        p.takesRoom(std.hash.Wyhash.hash(0, pic.key), most, most * @min(ia, 1 / ia));
        const source: ui.ImageSource = switch (p.cache.pixels(pic, size, side)) {
            .bytes => .{ .encoded = pic.bytes },
            .pixels => |px| .{ .pixels = px },
            // Not yet decoded: only its fill for now, and a zoom coming to
            // rest isn't done until it shows.
            .waiting => {
                if (p.fallback) p.cache.deferred = true;
                return true;
            },
        };
        if (!ui.image(p.c, .{
            .key = pic.key,
            .source = source,
            .box = made_box,
            .radius = if (s.kind == .ellipse) made_box.w / 2 else radius / k,
            .opacity = std.math.clamp(s.opacity, 0, 1),
            .part = part,
        })) return false;
        // Circular arcs, as the fill and stroke have.
        p.c.node(p.c.node(holder.index).first_child).style.corner_circular = true;
        return true;
    }

    /// A vector drawn as an SVG document of only the part that shows, so
    /// it stays sharp and small at any zoom. Its bounds map to its box on
    /// device pixels, as a rectangle's do, so edges they share line up.
    fn vectorShape(p: *Painter, s: *const document.Shape) void {
        const fill = s.fill != null and s.fill.?.a > 0;
        const stroke = s.stroke != null and s.stroke.?.a > 0 and s.stroke_width > 0;
        const shadowed = s.shadow != null and s.shadow.?.a > 0;
        if (!fill and !stroke or s.path.len == 0) return;

        const z = p.view.zoom;
        // Its edges snapped apart, the box could change size by a pixel
        // from frame to frame as it moves (`shown` below).
        const sb = if (p.rough) upright(p.view.rectToScreen(.{ .x = s.x, .y = s.y, .w = s.w, .h = s.h })) else p.screenBox(s);
        // Room for the stroke and the shadow, in points.
        const line = if (stroke) s.strokeReach() * z else 0;
        const spread = if (shadowed) s.shadow_blur * z + line else 0;
        const sx = s.shadow_x * z;
        const sy = s.shadow_y * z;
        const x0 = @min(-line, if (shadowed) sx - spread else 0) - 1;
        const y0 = @min(-line, if (shadowed) sy - spread else 0) - 1;
        const x1 = @max(sb.w + line, if (shadowed) sb.w + sx + spread else 0) + 1;
        const y1 = @max(sb.h + line, if (shadowed) sb.h + sy + spread else 0) + 1;
        const whole: ui.Rect = .{ .x = sb.x + x0, .y = sb.y + y0, .w = x1 - x0, .h = y1 - y0 };
        const in_view = intersect(whole, p.visible);
        if (in_view.w <= 0 or in_view.h <= 0) return;
        // NanoUI keeps a picture of each, by what it draws, in the atlas it
        // shares with pictures. While the zoom moves, shapes move by parts
        // of a pixel and past the window's edges every frame: placed as
        // they fall and cut on a coarse grid of their own box, one picture
        // then serves every frame of a step, instead of a new one a frame
        // filling the atlas until NanoUI makes it larger, in one frame.
        const shown = if (p.rough) roughly: {
            const g = 64 * p.px;
            var a = in_view.x - sb.x;
            var b = in_view.y - sb.y;
            var c = a + in_view.w;
            var d = b + in_view.h;
            a = if (a <= x0) x0 else @max(x0, @floor(a / g) * g);
            b = if (b <= y0) y0 else @max(y0, @floor(b / g) * g);
            c = if (c >= x1) x1 else @min(x1, @ceil(c / g) * g);
            d = if (d >= y1) y1 else @min(y1, @ceil(d / g) * g);
            break :roughly ui.Rect{ .x = sb.x + a, .y = sb.y + b, .w = c - a, .h = d - b };
        } else p.snapRect(in_view);

        // A large one in bands of rows, which threads draw at once: each on
        // whole device pixels, so no seams show, which they would scaled.
        const rows = @round(shown.h * p.c.scale);
        const most: f32 = @floatFromInt(@max(band_pixels, 64 * s.path.len));
        const bands: f32 = if (p.rough) 1 else @floor(std.math.clamp(rows * shown.w * p.c.scale / most, 1, @min(rows, 16)));
        var i: f32 = 0;
        while (i < bands) : (i += 1) {
            const top = if (p.rough) 0 else @floor(rows * i / bands) / p.c.scale;
            const end = if (p.rough) shown.h else @floor(rows * (i + 1) / bands) / p.c.scale;
            p.vectorPart(s, sb, .{ .x = shown.x, .y = shown.y + top, .w = shown.w, .h = end - top }, fill, stroke, shadowed);
        }
    }

    /// The part of a vector, whose box is at `sb`, that is in `shown`.
    fn vectorPart(p: *Painter, s: *const document.Shape, sb: ui.Rect, shown: ui.Rect, fill: bool, stroke: bool, shadowed: bool) void {
        const z = p.view.zoom;
        const view: [4]f32 = .{ shown.x - sb.x, shown.y - sb.y, shown.w, shown.h };
        // Found by what it draws, so it is written only when that changes.
        var h: std.hash.Wyhash = .init(0);
        h.update(s.path);
        h.update(std.mem.asBytes(&[_]f32{ sb.w, sb.h, z, view[0], view[1], view[2], view[3], s.stroke_width, s.stroke_dash, s.stroke_gap, s.shadow_x, s.shadow_y, s.shadow_blur }));
        for ([_]?document.Color{ s.fill, s.stroke, s.shadow }) |col| {
            const v = col orelse document.Color{ .r = 0, .g = 0, .b = 0, .a = 0 };
            h.update(&.{ @intFromBool(col != null), v.r, v.g, v.b, v.a });
        }
        h.update(&.{ @intFromBool(fill), @intFromBool(stroke), @intFromBool(shadowed), @intFromBool(s.stroke_round) });
        const hash = h.final();
        const svg_text = p.cache.vectors.get(hash) orelse made: {
            const a = p.cache.arena.allocator();
            var out: std.Io.Writer.Allocating = .init(a);
            writeVectorSvg(&out.writer, s, .box(0, 0, sb.w, sb.h), z, view, fill, stroke, shadowed) catch return;
            const text = out.toOwnedSlice() catch return;
            p.cache.vectors.put(a, hash, text) catch {};
            break :made text;
        };
        p.drawing(hash, svg_text, shown, s.opacity);
    }

    fn takesRoom(p: *Painter, key: u64, w: f32, h: f32) void {
        p.room.put(p.c.alloc(), key, (w + 1) * (h + 1)) catch {};
    }

    /// Has NanoUI make its atlas large enough for what this frame shows, when
    /// that has nothing in it yet: it would double it as it fills, clearing it
    /// and packing it again each time. It packs one again rather than double
    /// it while what is drawn takes at most half.
    fn makeRoom(p: *const Painter) void {
        const images = &p.c.text.images;
        if (images.entries.count() > 0) return;
        var sum: f32 = 0;
        for (p.room.values()) |one| sum += one;
        const side = std.mem.alignForward(u32, @intFromFloat(@ceil(@sqrt(2 * sum))), 256);
        images.side = std.math.clamp(side, images.side, @max(images.side, images.atlasLimit()));
    }

    /// Shows the SVG document `text`, which `hash` tells from others, over
    /// `shown`: as `ui.svg` does, but those NanoUI doesn't have yet are drawn
    /// together once the frame has all it shows (`Drawing.make`).
    fn drawing(p: *Painter, hash: u64, text: []const u8, shown: ui.Rect, opacity: f32) void {
        const one: Drawing = .{
            .text = text,
            .width = @intFromFloat(@max(1, @round(shown.w * p.c.scale))),
            .height = @intFromFloat(@max(1, @round(shown.h * p.c.scale))),
        };
        const key = std.hash.Wyhash.hash(hash, std.mem.asBytes(&[2]u32{ one.width, one.height }));
        p.takesRoom(key, @floatFromInt(one.width), @floatFromInt(one.height));
        if (!p.c.text.images.decoded.contains(.{ .key = key, .side = 0 })) p.missing.put(p.c.alloc(), key, one) catch return;
        const holder = p.place(shown.x, shown.y);
        defer holder.end();
        _ = p.c.leaf(.{ .width = .{ .px = shown.w }, .height = .{ .px = shown.h } }, .{ .image = .{ .key = key, .source = .{ .encoded = text }, .opacity = std.math.clamp(opacity, 0, 1), .snap = true } }, null);
    }

    /// An ellipse filling `r`, its stroke inside it as a rectangle's is.
    fn ellipse(p: *Painter, r: ui.Rect, fill: ui.Color, stroke: ui.Color, bw: f32) void {
        const cv = p.layer();
        // Snapping opposite edges can make a circle one pixel wider than tall.
        if (@abs(r.w - r.h) <= p.px) return quad(cv, r, fill, stroke, bw, @min(r.w, r.h) / 2);

        const center: ui.Point = .{ .x = r.x + r.w / 2, .y = r.y + r.h / 2 };
        const rx = r.w / 2;
        const ry = r.h / 2;
        // A point about every 2 points along the outline.
        const around = 2 * std.math.pi * @sqrt((rx * rx + ry * ry) / 2);
        const count: usize = @intFromFloat(std.math.clamp(@ceil(around / 2), 24, 720));
        const pts = p.c.alloc().alloc(ui.Point, count + 1) catch return;
        if (fill.a > 0) {
            outline(pts, center, rx, ry);
            // A fan from the center, only the outer edges smoothed (2: the
            // second corner to the third), so the slices meet without seams.
            for (pts[0..count], pts[1..]) |a, b| cv.triangle(center, a, b, fill, 2);
        }
        if (bw > 0) {
            outline(pts, center, rx - bw / 2, ry - bw / 2);
            cv.polyline(pts, .{ .width = bw, .color = stroke });
        }
    }

    /// Text shape `s`. NanoUI shapes text and makes its glyphs again for
    /// every size, so a moving zoom, and one coming to rest, draws text
    /// at a new zoom only up to `text_per_frame` characters a frame, in
    /// order, and the rest as it drew them last, scaled, until later
    /// frames get to them.
    fn textShape(p: *Painter, s: *const document.Shape, th: Theme) void {
        const z = p.view.zoom;
        const was = p.cache.text_zooms.get(s.id) orelse if (p.cache.rested) |r| r.zoom else z;
        // While moving, and while a zoom comes to rest.
        const new = (p.rough or p.fallback) and was != z;
        // Only text in view waits for a later frame.
        if (new and p.text_left == 0) {
            if (p.textScaled(s, th, was)) p.cache.deferred = true;
            return;
        }
        if (!p.drawText(s, th)) return;
        if (new) p.text_left -|= s.text.len;
        p.cache.text_zooms.put(p.cache.arena.allocator(), s.id, z) catch {};
    }

    /// Text shape `s` as drawn at zoom `at`, scaled to this one about the
    /// canvas's top left; false when none of it is in view.
    fn textScaled(p: *Painter, s: *const document.Shape, th: Theme, at: f32) bool {
        const k = p.view.zoom / at;
        var view = p.view.*;
        view.zoom = at;
        view.pan = p.view.pan.scale(1 / k);
        // At the canvas's top left, in whatever box clips it.
        const screen: ui.Rect = .{ .w = p.screen.w / k, .h = p.screen.h / k };
        const holder = ui.div(p.c).absolute().offset(-p.origin.x, -p.origin.y).w(screen.w).h(screen.h);
        defer holder.end();
        p.c.node(holder.index).style.transform = .{ .a = k, .d = k, .e = p.window.x * (1 - k), .f = p.window.y * (1 - k) };
        var q = p.*;
        q.view = &view;
        q.cv = null;
        q.clip = null;
        q.clip_box = null;
        q.origin = .{};
        q.screen = screen;
        q.layer_size = .{ .w = screen.w, .h = screen.h };
        q.visible = .{ .x = p.visible.x / k, .y = p.visible.y / k, .w = p.visible.w / k, .h = p.visible.h / k };
        const drawn = q.drawText(s, th);
        p.cv = null;
        return drawn;
    }

    /// Text shape `s` at this zoom; false when none of it is in view.
    fn drawText(p: *Painter, s: *const document.Shape, th: Theme) bool {
        const size = s.font_size * p.view.zoom;
        if (size < min_text_size or s.text.len == 0) return false;
        const r = upright(p.view.rectToScreen(.{ .x = s.x, .y = s.y, .w = s.w, .h = s.h }));
        // As SVG export lays it out (`text_layout.zig`): a line per `\n`
        // and, when it wraps, where words no longer fit; lines
        // `line_height` × size apart from the box's top, each anchored at
        // the left, middle or right of the box, the first moved by its
        // indent, and strong runs in their own weight.
        var styles = textStyles(s.*, p.view.zoom);
        styles[0].color = if (s.fill) |f| color(f, s.opacity) else th.text.alpha(th.text.a * s.opacity);
        styles[1].color = styles[0].color;
        const style = styles[0];
        const strong = styles[1];
        // Strong runs in a font or size of their own sit on the line's
        // baseline, as CSS aligns an inline element.
        const strong_dy = baselineOf(p.c, style) - baselineOf(p.c, strong);
        // Lines broken at the design's own size, as auto layout breaks
        // them (`reflow.zig`), so they break alike at every zoom and inline
        // marks find their room; then drawn at the zoom.
        const z = p.view.zoom;
        const lines = p.cache.lines(p.c, p.doc, s) orelse return false;
        const m: TextMeasure = .{ .c = p.c, .styles = &styles, .doc = p.doc, .shape = s };
        const under: ui.Color = if (s.underline_color != null) color(s.underline_color, s.opacity) else styles[0].color.?;
        const anchor = switch (s.text_align) {
            .left => r.x,
            .center => r.x + r.w / 2,
            .right => r.x + r.w,
        };
        var shift = s.firstLineShift() * z;
        // Nothing to draw when all its lines are off screen.
        const line_height = @max(style.line_height, strong.line_height);
        const in_view = intersect(textBounds(s, lines, line_height, z, r), p.visible);
        if (in_view.w <= 0 or in_view.h <= 0) return false;
        p.cv = null;
        var y = r.y;
        for (lines) |line| {
            defer {
                y += style.line_height;
                shift = 0;
            }
            if (y + line_height < p.visible.y or y - line_height > p.visible.y + p.visible.h) continue;
            // Where lines break is the design's, but glyphs' widths don't
            // scale exactly with their size: each segment is placed by its
            // width at this one, a mark's room by its own.
            const xs = p.c.alloc().alloc(f32, line.segments.len + 1) catch return false;
            xs[0] = 0;
            for (line.segments, 0..) |seg, k| {
                const sw = if (seg.mark or p.rough) seg.w * z else TextMeasure.width(&m, seg.text, seg.strong);
                xs[k + 1] = xs[k] + sw;
            }
            const w = xs[line.segments.len];
            const x = shift + switch (s.text_align) {
                .left => anchor,
                .center => anchor - w / 2,
                .right => anchor - w,
            };
            for (line.segments, 0..) |seg, k| {
                // A mark's room: the mark draws itself.
                if (seg.mark) continue;
                const holder = p.place(p.snap(x + xs[k]), p.snap(y + if (seg.strong) strong_dy else 0));
                defer holder.end();
                ui.text(p.c, seg.text, styles[@intFromBool(seg.strong)]);
            }
            // Underlined runs: a bar under each, below the baseline, joined
            // where they meet.
            var i: usize = 0;
            while (i < line.segments.len) {
                if (!line.segments[i].underline) {
                    i += 1;
                    continue;
                }
                const from = i;
                i += 1;
                while (i < line.segments.len and line.segments[i].underline) i += 1;
                const bar_y = y + baselineOf(p.c, style) + s.underline_offset * z;
                const bar = p.local(.{ .x = x + xs[from], .y = bar_y, .w = xs[i] - xs[from], .h = @max(s.underline_thickness * z, p.px) });
                quad(p.layer(), bar, under, transparent, 0, 0);
            }
        }
        return true;
    }

    /// How far below the top of its line `st` puts the baseline, as
    /// `ui.text` places glyphs in their line.
    fn baselineOf(c: *ui.Context, st: ui.TextStyle) f32 {
        const f = c.text.font(st);
        if (c.text.baseline_rule == .glyph_box and st.line_height != f.lineHeight())
            return (st.line_height - f.ascent - f.descent) / 2 + f.ascent;
        return (st.line_height - f.lineHeight()) / 2 + f.leading / 2 + f.ascent;
    }

    fn overlay(p: *Painter, doc: *const document.Document, fb: canvas.Feedback, th: Theme) void {
        p.cv = null;
        const cv = p.layer();
        const hair = p.snapWidth(1);
        if (fb.hover) |id| if (doc.indexOf(id)) |i| {
            const s = &doc.shapes.items[i];
            const r = p.box(s);
            const w = @min(p.snapWidth(1.5), @min(r.w, r.h) / 2);
            switch (s.kind) {
                .ellipse => p.ellipse(r, transparent, th.accent, w),
                .rect => quad(cv, r, transparent, th.accent, w, @min(s.corner_radius * p.view.zoom, @min(r.w, r.h) / 2)),
                .text, .vector => quad(cv, r, transparent, th.accent, w, 0),
            }
        };
        if (fb.marquee) |m| quad(cv, p.snapRect(upright(m)), th.accent.alpha(0.12), th.accent, hair, 0);
        if (fb.selection) |s| quad(cv, p.snapRect(upright(s)), transparent, th.accent, hair, 0);
        if (fb.show_handles) for (fb.handles) |h| {
            quad(cv, p.snapRect(upright(h)), th.handle_fill, th.accent, hair, h.w / 2);
        };
        p.measurement(cv, fb.measure, th);
    }

    /// The guides between the selection and the hovered shape: overlaps
    /// shaded, alignments as faint lines, extensions dashed, and distances
    /// as solid lines with end ticks and a label in document units.
    fn measurement(p: *Painter, cv: *ui.Canvas, m: canvas.Measurement, th: Theme) void {
        if (m.overlap) |o| quad(cv, p.snapRect(upright(o)), th.measure.alpha(0.14), th.measure, p.snapWidth(1), 0);
        for (m.items()) |g| switch (g.kind) {
            .alignment => p.guideLine(cv, g.a, g.b, th.measure.alpha(0.55)),
            .extension => {
                const len = @abs(g.b.x - g.a.x) + @abs(g.b.y - g.a.y);
                const dir = g.b.sub(g.a).scale(1 / @max(len, 1e-6));
                var t: f32 = 0;
                while (t < len) : (t += 7) {
                    p.guideLine(cv, g.a.add(dir.scale(t)), g.a.add(dir.scale(@min(t + 4, len))), th.measure);
                }
            },
            .distance => {
                p.guideLine(cv, g.a, g.b, th.measure);
                // Ticks across both ends.
                const across: canvas.Vec2 = if (@abs(g.b.x - g.a.x) >= @abs(g.b.y - g.a.y)) .{ .y = 4 } else .{ .x = 4 };
                for ([_]canvas.Vec2{ g.a, g.b }) |end| p.guideLine(cv, end.sub(across), end.add(across), th.measure);
            },
        };
        // Labels are text, so they go above the lines' canvas layer.
        p.cv = null;
        for (m.items()) |g| if (g.kind == .distance) {
            var buf: [32]u8 = undefined;
            const label = p.c.print("{s}", .{canvas.formatDistance(&buf, g.value)});
            const style: ui.TextStyle = .{ .size = label_size, .weight = .medium, .color = .white };
            const size = ui.measureText(p.c, label, style, null);
            const pad_x = 4;
            const pad_y = 2;
            const mid = g.a.add(g.b).scale(0.5);
            const pill = ui.div(p.c).absolute()
                .offset(p.snap(mid.x - size.w / 2 - pad_x), p.snap(mid.y - size.h / 2 - pad_y))
                .px(pad_x).py(pad_y).rounded(4).bg(th.measure);
            defer pill.end();
            ui.text(p.c, label, style);
        };
    }

    /// An upright or level line from `a` to `b`, one device pixel wide.
    fn guideLine(p: *const Painter, cv: *ui.Canvas, a: canvas.Vec2, b: canvas.Vec2, col: ui.Color) void {
        const w = p.snapWidth(1);
        const r: ui.Rect = if (@abs(b.x - a.x) >= @abs(b.y - a.y))
            .{ .x = @min(a.x, b.x), .y = a.y - w / 2, .w = @abs(b.x - a.x), .h = w }
        else
            .{ .x = a.x - w / 2, .y = @min(a.y, b.y), .w = w, .h = @abs(b.y - a.y) };
        quad(cv, p.snapRect(r), col, transparent, 0, 0);
    }
};

/// The SVG document of vector `s` showing `view` (x, y, width, height):
/// its shadow, then its fill and stroke, its path's unit box mapped by
/// `xf` and its lengths scaled by `scale`.
fn writeVectorSvg(w: *std.Io.Writer, s: *const document.Shape, xf: path.Affine, scale: f32, view: [4]f32, fill: bool, stroke: bool, shadowed: bool) !void {
    try w.writeAll("<svg xmlns=\"http://www.w3.org/2000/svg\" preserveAspectRatio=\"none\" viewBox=\"");
    for (view, 0..) |v, i| {
        if (i > 0) try w.writeByte(' ');
        try path.writeNumber(w, v, 3);
    }
    try w.writeAll("\">");
    if (shadowed) {
        // A blur, roughly: the shape grown by ever larger steps up to the
        // blur's width, each faint, so the shadow fades out past its edge.
        const sc = s.shadow.?;
        const layers = 6;
        const alpha = 0.6 * @as(f32, @floatFromInt(sc.a)) / 255 / layers;
        try w.writeAll("<g transform=\"translate(");
        try path.writeNumber(w, s.shadow_x * scale, 3);
        try w.writeByte(' ');
        try path.writeNumber(w, s.shadow_y * scale, 3);
        try w.writeAll(")\" stroke-linejoin=\"round\">");
        const base = if (stroke) s.stroke_width * scale else 0;
        for (0..layers) |k| {
            try w.writeAll("<g opacity=\"");
            try path.writeNumber(w, alpha, 4);
            try w.writeAll("\"><path d=\"");
            try path.write(w, s.path, xf, 3);
            try w.writeAll("\"");
            try writeSvgPaint(w, "fill", if (fill) document.Color{ .r = sc.r, .g = sc.g, .b = sc.b } else null);
            try writeSvgPaint(w, "stroke", .{ .r = sc.r, .g = sc.g, .b = sc.b });
            try w.writeAll(" stroke-width=\"");
            try path.writeNumber(w, base + 2 * s.shadow_blur * scale * @as(f32, @floatFromInt(k)) / layers, 3);
            try w.writeAll("\"/></g>");
        }
        try w.writeAll("</g>");
    }
    try w.writeAll("<path d=\"");
    try path.write(w, s.path, xf, 3);
    try w.writeAll("\"");
    try writeSvgPaint(w, "fill", if (fill) s.fill else null);
    if (stroke) {
        try writeSvgPaint(w, "stroke", s.stroke);
        try w.writeAll(" stroke-width=\"");
        try path.writeNumber(w, s.stroke_width * scale, 3);
        try w.writeAll("\"");
        if (s.stroke_round) try w.writeAll(svg.round_stroke);
        if (s.stroke_dash > 0 and s.stroke_gap > 0) {
            try w.writeAll(" stroke-dasharray=\"");
            try path.writeNumber(w, s.stroke_dash * scale, 3);
            try w.writeByte(' ');
            try path.writeNumber(w, s.stroke_gap * scale, 3);
            try w.writeAll("\"");
        }
    }
    try w.writeAll("/></svg>");
}

/// The opacity of fade `stops` at `at`, 0 to 1 across the shape.
fn fadeAt(stops: [4]document.FadeStop, at: f32) f32 {
    for (stops[1..], 0..) |b, i| {
        const a = stops[i];
        if (at <= b.at) return if (b.at > a.at) a.opacity + (b.opacity - a.opacity) * (at - a.at) / (b.at - a.at) else b.opacity;
    }
    return stops[3].opacity;
}

fn cssWeight(w: f32) u16 {
    return @intFromFloat(std.math.clamp(@round(w), 1, 1000));
}

fn writeSvgPaint(w: *std.Io.Writer, comptime name: []const u8, c: ?document.Color) !void {
    const v = c orelse return w.writeAll(" " ++ name ++ "=\"none\"");
    try w.print(" " ++ name ++ "=\"#{x:0>2}{x:0>2}{x:0>2}\"", .{ v.r, v.g, v.b });
    if (v.a < 255) {
        try w.writeAll(" " ++ name ++ "-opacity=\"");
        try path.writeNumber(w, @as(f32, @floatFromInt(v.a)) / 255, 4);
        try w.writeAll("\"");
    }
}

/// The bytes of a base64 `data:` URL, or null when it isn't one.
fn decodeDataUrl(a: std.mem.Allocator, url: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, url, "data:")) return null;
    const comma = std.mem.findScalar(u8, url, ',') orelse return null;
    if (!std.mem.endsWith(u8, url[0..comma], ";base64")) return null;
    const data = url[comma + 1 ..];
    const dec = std.base64.standard.Decoder;
    const n = dec.calcSizeForSlice(data) catch return null;
    const out = a.alloc(u8, n) catch return null;
    dec.decode(out, data) catch return null;
    return out;
}

/// `r` grown by `m` on every side.
fn outset(r: ui.Rect, m: f32) ui.Rect {
    return .{ .x = r.x - m, .y = r.y - m, .w = r.w + 2 * m, .h = r.h + 2 * m };
}

fn intersect(a: ui.Rect, b: ui.Rect) ui.Rect {
    const x0 = @max(a.x, b.x);
    const y0 = @max(a.y, b.y);
    const x1 = @min(a.x + a.w, b.x + b.w);
    const y1 = @min(a.y + a.h, b.y + b.h);
    return .{ .x = x0, .y = y0, .w = @max(0, x1 - x0), .h = @max(0, y1 - y0) };
}

/// `count + 1` points round an ellipse into `pts`, the last the first again.
fn outline(pts: []ui.Point, center: ui.Point, rx: f32, ry: f32) void {
    const count = pts.len - 1;
    for (pts, 0..) |*pt, i| {
        const t = 2 * std.math.pi * @as(f32, @floatFromInt(i % count)) / @as(f32, @floatFromInt(count));
        pt.* = .{ .x = center.x + rx * @cos(t), .y = center.y + ry * @sin(t) };
    }
}

fn add(cv: *ui.Canvas, i: Instance) void {
    cv.shapes.append(cv.c.alloc(), i) catch {};
}

/// A box filled with `fill`, a border `bw` wide inside its edge, its
/// corners circular arcs `radius` wide as in SVG and CSS.
fn quad(cv: *ui.Canvas, r: ui.Rect, fill: ui.Color, border: ui.Color, bw: f32, radius: f32) void {
    add(cv, .{
        .rect = .{ r.x, r.y, r.w, r.h },
        .color = rgba(fill),
        .border_color = rgba(if (bw > 0) border else transparent),
        .border_width = bw,
        // NanoUI draws a positive radius as a continuous (squircle) corner.
        .radius = -radius,
    });
}

fn rgba(c: ui.Color) [4]f32 {
    return .{ c.r, c.g, c.b, c.a };
}

/// A document color as NanoUI's, its alpha times `opacity`; transparent
/// for none.
fn color(col: ?document.Color, opacity: f32) ui.Color {
    const v = col orelse return transparent;
    return .{
        .r = @as(f32, @floatFromInt(v.r)) / 255,
        .g = @as(f32, @floatFromInt(v.g)) / 255,
        .b = @as(f32, @floatFromInt(v.b)) / 255,
        .a = @as(f32, @floatFromInt(v.a)) / 255 * std.math.clamp(opacity, 0, 1),
    };
}

// ---- tests ---------------------------------------------------------------

const testing = std.testing;

const Scene = struct {
    doc: *document.Document,
    cam: canvas.Canvas,
    cache: Cache = .init(testing.allocator),
    pub fn view(s: *Scene, c: *ui.Context) void {
        paint(c, s.doc, &s.cam, s.cam.feedback(s.doc), .{}, &s.cache);
    }
};

/// The BGRA pixel under the point `x`, `y`.
fn pixel(px: anytype, scale: f32, x: f32, y: f32) [4]u8 {
    const ix: usize = @intFromFloat(x * scale);
    const iy: usize = @intFromFloat(y * scale);
    return px.bytes[(iy * px.width + ix) * 4 ..][0..4].*;
}

fn near(got: [4]u8, rgb: u24) bool {
    const want = [3]u8{ @truncate(rgb), @truncate(rgb >> 8), @truncate(rgb >> 16) };
    for (0..3) |i| if (@abs(@as(i16, got[i]) - want[i]) > 6) return false;
    return true;
}

test "shapes land on device pixels at a fractional zoom and pan, with handles in the accent" {
    const gpa = testing.allocator;
    var doc = document.Document.init(gpa);
    defer doc.deinit();
    doc.width = 400;
    doc.height = 300;
    doc.background = .hex(0xFFFFFF);
    _ = try doc.insert(.{ .id = 0, .kind = .rect, .name = "", .x = 10, .y = 10, .w = 40, .h = 30, .fill = .hex(0xFF0000) });
    const oval = try doc.insert(.{ .id = 0, .kind = .ellipse, .name = "", .x = 70, .y = 10, .w = 40, .h = 20, .fill = .hex(0x0000FF) });
    _ = try doc.insert(.{ .id = 0, .kind = .rect, .name = "", .x = 10, .y = 60, .w = 40, .h = 30, .fill = .hex(0x00FF00), .visible = false });
    try doc.select(oval);

    // Rect on screen: x 35.3 to 95.3, y 25.7 to 70.7; at 2x its edges snap
    // to 35.5 and 95.5, so device column 70 is all artboard, 71 all red.
    var s: Scene = .{ .doc = &doc, .cam = .{ .zoom = 1.5, .pan = .{ .x = 20.3, .y = 10.7 } } };
    defer s.cache.deinit();
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, Scene.view), .{ .width = 240, .height = 160 });
    defer t.deinit();
    t.settle(0.1);
    const shot = try t.render(gpa);
    defer shot.deinit(gpa);
    const sc = t.scale;

    try testing.expect(near(pixel(shot, sc, 10, 5), 0xF6F6F6)); // backdrop
    // Rows clear of the top and bottom edges (25.5 and 70.5), whose corner
    // pixels are antialiased.
    for ([_]f32{ 30, 50, 69 }) |y| {
        try testing.expect(near(pixel(shot, sc, 35.0, y), 0xFFFFFF));
        try testing.expect(near(pixel(shot, sc, 35.5, y), 0xFF0000));
        try testing.expect(near(pixel(shot, sc, 95.0, y), 0xFF0000));
        try testing.expect(near(pixel(shot, sc, 95.5, y), 0xFFFFFF));
    }
    // Ellipse on screen: 125.3, 25.7, 60 by 30. Filled at its center, not in
    // its box's corner, clear of the corner handle.
    try testing.expect(near(pixel(shot, sc, 155.5, 40.5), 0x0000FF));
    try testing.expect(near(pixel(shot, sc, 132, 28), 0xFFFFFF));
    // The hidden rect isn't painted.
    try testing.expect(near(pixel(shot, sc, 60, 120), 0xFFFFFF));
    // The left handle's outer edge (121.5) is accent, its inside white.
    try testing.expect(near(pixel(shot, sc, 121.5, 40.5), 0x3B82F6));
    try testing.expect(near(pixel(shot, sc, 125, 40.5), 0xFFFFFF));
}

test "text keeps to one line per newline, anchored in its box, as SVG export lays it out" {
    const gpa = testing.allocator;
    var doc = document.Document.init(gpa);
    defer doc.deinit();
    // Far wider than its 20-wide box: centered on x 30, not wrapped.
    _ = try doc.insert(.{ .id = 0, .kind = .text, .name = "", .x = 20, .y = 10, .w = 20, .h = 24, .text = "Design anything.", .font_size = 20, .text_align = .center });
    // Right aligned at x 200, the second line 1.2 × 10 below the first.
    _ = try doc.insert(.{ .id = 0, .kind = .text, .name = "", .x = 100, .y = 60, .w = 100, .h = 30, .text = "first\r\nsecond", .font_size = 10, .text_align = .right });
    // Lines 1.5 × 10 apart, as CSS's `line-height: 1.5`.
    _ = try doc.insert(.{ .id = 0, .kind = .text, .name = "", .x = 10, .y = 60, .w = 80, .h = 30, .text = "upper\nlower", .font_size = 10, .line_height = 1.5 });

    var s: Scene = .{ .doc = &doc, .cam = .{} };
    defer s.cache.deinit();
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, Scene.view), .{ .width = 240, .height = 120 });
    defer t.deinit();
    t.settle(0.1);

    const title = t.findText("Design anything.").?;
    try testing.expect(title.w > 100);
    try testing.expect(title.h < 30);
    try testing.expectApproxEqAbs(@as(f32, 30), title.x + title.w / 2, 1);

    const first = t.findText("first").?;
    const second = t.findText("second").?;
    try testing.expectApproxEqAbs(@as(f32, 200), first.x + first.w, 1);
    try testing.expectApproxEqAbs(@as(f32, 200), second.x + second.w, 1);
    try testing.expectApproxEqAbs(@as(f32, 12), second.y - first.y, 0.6);
    try testing.expectApproxEqAbs(@as(f32, 15), t.findText("lower").?.y - t.findText("upper").?.y, 0.6);
}

test "a fill fades smoothly, row by row, along the edges it fades from, under a solid stroke" {
    const gpa = testing.allocator;
    var doc = document.Document.init(gpa);
    defer doc.deinit();
    doc.width = 240;
    doc.height = 140;
    doc.background = .hex(0xFFFFFF);
    // Clear at its top, black from 50 down; then one clear at its left,
    // black from 50 across, outlined in red.
    _ = try doc.insert(.{ .id = 0, .kind = .rect, .name = "", .x = 10, .y = 20, .w = 50, .h = 100, .fill = .hex(0x000000), .fade_top = 0.5 });
    _ = try doc.insert(.{ .id = 0, .kind = .rect, .name = "", .x = 100, .y = 20, .w = 100, .h = 50, .fill = .hex(0x000000), .fade_left = 0.5, .stroke = .hex(0xFF0000), .stroke_width = 2 });

    var s: Scene = .{ .doc = &doc, .cam = .{} };
    defer s.cache.deinit();
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, Scene.view), .{ .width = 240, .height = 140 });
    defer t.deinit();
    t.settle(0.1);
    const shot = try t.render(gpa);
    defer shot.deinit(gpa);
    const sc = t.scale;

    // White over the first 50 points, a step darker every one of them.
    var last: u8 = 255;
    for (1..50) |i| {
        const d: f32 = @floatFromInt(i);
        const want: u24 = @intFromFloat(@round(255 * (1 - d / 50)));
        const down = pixel(shot, sc, 35, 20 + d);
        try testing.expect(near(down, want * 0x010101));
        try testing.expect(down[0] < last);
        last = down[0];
        // Across, the same, clear of the stroke.
        if (i > 2) try testing.expect(near(pixel(shot, sc, 100 + d, 45), want * 0x010101));
    }
    try testing.expect(near(pixel(shot, sc, 35, 100), 0x000000));
    try testing.expect(near(pixel(shot, sc, 180, 45), 0x000000));
    // The stroke doesn't fade with the fill.
    try testing.expect(near(pixel(shot, sc, 100.5, 45), 0xFF0000));
}

test "a text indent moves only the first line, by half when centered, in any font" {
    const gpa = testing.allocator;
    var doc = document.Document.init(gpa);
    defer doc.deinit();
    // Room for a badge drawn over the start of the text: the first line
    // starts 21 in, the second back at the box's left edge, x 20.
    _ = try doc.insert(.{ .id = 0, .kind = .text, .name = "", .x = 20, .y = 10, .w = 120, .h = 24, .text = "first\nsecond", .font_size = 10, .text_indent = 21 });
    // Centered in the 70 the indent leaves of 100: on x 165, not 150.
    _ = try doc.insert(.{ .id = 0, .kind = .text, .name = "", .x = 100, .y = 40, .w = 100, .h = 12, .text = "mid", .font_size = 10, .text_align = .center, .text_indent = 30 });
    // Right aligned, the indent leaves the end at the box's right edge.
    _ = try doc.insert(.{ .id = 0, .kind = .text, .name = "", .x = 100, .y = 60, .w = 100, .h = 12, .text = "end", .font_size = 10, .text_align = .right, .text_indent = 30 });

    var s: Scene = .{ .doc = &doc, .cam = .{ .zoom = 2 } };
    defer s.cache.deinit();
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, Scene.view), .{ .width = 480, .height = 200 });
    defer t.deinit();
    t.settle(0.1);

    try testing.expectApproxEqAbs(@as(f32, 82), t.findText("first").?.x, 1);
    try testing.expectApproxEqAbs(@as(f32, 40), t.findText("second").?.x, 1);
    const mid = t.findText("mid").?;
    try testing.expectApproxEqAbs(@as(f32, 330), mid.x + mid.w / 2, 1);
    const end = t.findText("end").?;
    try testing.expectApproxEqAbs(@as(f32, 400), end.x + end.w, 1);
}

test "wrapped text breaks where words no longer fit, strong words in their weight" {
    const gpa = testing.allocator;
    var doc = document.Document.init(gpa);
    defer doc.deinit();
    // Far too narrow for both words on one line.
    _ = try doc.insert(.{ .id = 0, .kind = .text, .name = "", .x = 10, .y = 10, .w = 60, .h = 40, .text = "Wrapping words", .font_size = 10, .wrap = true });
    // The strong word starts the line, the rest follows it on the same line.
    _ = try doc.insert(.{ .id = 0, .kind = .text, .name = "", .x = 10, .y = 60, .w = 200, .h = 12, .text = "**Topic** message", .font_size = 10, .strong_weight = 700 });

    var s: Scene = .{ .doc = &doc, .cam = .{} };
    defer s.cache.deinit();
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, Scene.view), .{ .width = 240, .height = 120 });
    defer t.deinit();
    t.settle(0.1);

    const first = t.findText("Wrapping").?;
    const second = t.findText("words").?;
    try testing.expectApproxEqAbs(first.x, second.x, 1);
    try testing.expectApproxEqAbs(@as(f32, 12), second.y - first.y, 0.6);
    const topic = t.findText("Topic").?;
    const message = t.findText(" message").?;
    try testing.expectApproxEqAbs(topic.y, message.y, 0.6);
    try testing.expectApproxEqAbs(topic.x + topic.w, message.x, 1);
    try testing.expect(t.findText("**Topic** message") == null);
}

test "wrapped text fits a box exactly as wide as its words, as a browser does" {
    const gpa = testing.allocator;
    var doc = document.Document.init(gpa);
    defer doc.deinit();
    const words = "Fill the line to its very end";
    const id = try doc.insert(.{ .id = 0, .kind = .text, .name = "", .x = 10, .y = 10, .w = 400, .h = 30, .text = words, .font_size = 10.3, .wrap = true });

    var s: Scene = .{ .doc = &doc, .cam = .{} };
    defer s.cache.deinit();
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, Scene.view), .{ .width = 420, .height = 60 });
    defer t.deinit();
    t.settle(0.1);
    // Each word's width rounded up to the pixel, summed, is wider than the
    // line: the words still fit on it.
    const style: ui.TextStyle = .{ .size = 10.3, .line_height = 10.3 * 1.2 };
    (try doc.edit(id)).w = t.ctx.text.width(words, style);
    t.settle(0.1);
    try testing.expect(t.findText(words) != null);
}

test "a gradient runs smoothly over its fill, as CSS draws it" {
    const gpa = testing.allocator;
    var doc = document.Document.init(gpa);
    defer doc.deinit();
    doc.width = 240;
    doc.height = 140;
    doc.background = .hex(0xFFFFFF);
    // Black to white, left to right, with no fill under it.
    _ = try doc.insert(.{ .id = 0, .kind = .rect, .name = "", .x = 10, .y = 20, .w = 100, .h = 40, .gradient = "linear-gradient(90deg, #000000, #FFFFFF)" });
    // Red under a gradient that is clear at its top and blue at its bottom.
    _ = try doc.insert(.{ .id = 0, .kind = .rect, .name = "", .x = 130, .y = 20, .w = 60, .h = 100, .fill = .hex(0xFF0000), .gradient = "linear-gradient(transparent, #0000FF)" });

    var s: Scene = .{ .doc = &doc, .cam = .{} };
    defer s.cache.deinit();
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, Scene.view), .{ .width = 240, .height = 140 });
    defer t.deinit();
    t.settle(0.1);
    const shot = try t.render(gpa);
    defer shot.deinit(gpa);
    const sc = t.scale;

    try testing.expect(near(pixel(shot, sc, 35, 40), 0x404040));
    try testing.expect(near(pixel(shot, sc, 60, 40), 0x808080));
    try testing.expect(near(pixel(shot, sc, 85, 40), 0xBFBFBF));
    // Red fading to blue, not through black: half way, half of each.
    try testing.expect(near(pixel(shot, sc, 160, 21), 0xFF0000));
    try testing.expect(near(pixel(shot, sc, 160, 70), 0x800080));
    try testing.expect(near(pixel(shot, sc, 160, 119), 0x0000FF));
}

test "an ellipse keeps its outline under a gradient, a fade and its stroke, and a picture fits a tall box" {
    const gpa = testing.allocator;
    var doc = document.Document.init(gpa);
    defer doc.deinit();
    doc.width = 400;
    doc.height = 260;
    doc.background = .hex(0xFFFFFF);
    // Red under a gradient clear at its top and blue at its bottom, in black.
    _ = try doc.insert(.{ .id = 0, .kind = .ellipse, .name = "", .x = 10, .y = 10, .w = 100, .h = 100, .fill = .hex(0xFF0000), .gradient = "linear-gradient(transparent, #0000FF)", .stroke = .hex(0x000000), .stroke_width = 4 });
    // A gradient alone, black to white across.
    _ = try doc.insert(.{ .id = 0, .kind = .ellipse, .name = "", .x = 130, .y = 10, .w = 100, .h = 100, .gradient = "linear-gradient(90deg, #000000, #FFFFFF)" });
    // Black, clear at its top and solid from half way down, in red.
    _ = try doc.insert(.{ .id = 0, .kind = .ellipse, .name = "", .x = 10, .y = 130, .w = 100, .h = 100, .fill = .hex(0x000000), .fade_top = 0.5, .stroke = .hex(0xFF0000), .stroke_width = 2 });
    // A blue square picture fit into a box twice as tall as wide.
    _ = try doc.insert(.{ .id = 0, .kind = .rect, .name = "", .x = 250, .y = 10, .w = 40, .h = 80, .image_fit = .contain, .image = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAIAAAAlC+aJAAAAS0lEQVR42u3PQQkAAAgAsetfWiP4FgYrsGqeExAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBA4LMf88OL0EKXAAAAAAElFTkSuQmCC" });

    var s: Scene = .{ .doc = &doc, .cam = .{} };
    defer s.cache.deinit();
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, Scene.view), .{ .width = 400, .height = 260 });
    defer t.deinit();
    // Pictures decode off the frame.
    for (0..200) |_| {
        t.settle(0.05);
        const shot = try t.render(gpa);
        defer shot.deinit(gpa);
        if (near(pixel(shot, t.scale, 270, 50), 0x0000FF)) break;
        try std.testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    const shot = try t.render(gpa);
    defer shot.deinit(gpa);
    const sc = t.scale;

    // Red fading to blue, not through black, inside a black outline.
    try testing.expect(near(pixel(shot, sc, 60, 60), 0x800080));
    try testing.expect(near(pixel(shot, sc, 60, 12), 0x000000));
    try testing.expect(near(pixel(shot, sc, 60, 107), 0x000000));
    try testing.expect(near(pixel(shot, sc, 180, 60), 0x808080));
    try testing.expect(near(pixel(shot, sc, 155, 60), 0x404040));
    // Half way down the fade is half black; past it, solid.
    try testing.expect(near(pixel(shot, sc, 60, 155), 0x808080));
    try testing.expect(near(pixel(shot, sc, 60, 200), 0x000000));
    try testing.expect(near(pixel(shot, sc, 60, 131), 0xFF0000));
    // Round: each box's corners stay white.
    for ([_][2]f32{ .{ 14, 14 }, .{ 106, 106 }, .{ 134, 14 }, .{ 226, 106 }, .{ 14, 134 }, .{ 106, 226 } }) |corner|
        try testing.expect(near(pixel(shot, sc, corner[0], corner[1]), 0xFFFFFF));
    // The picture is as wide as its box and centered down it.
    try testing.expect(near(pixel(shot, sc, 270, 50), 0x0000FF));
    try testing.expect(near(pixel(shot, sc, 252, 32), 0x0000FF));
    try testing.expect(near(pixel(shot, sc, 270, 25), 0xFFFFFF));
    try testing.expect(near(pixel(shot, sc, 270, 75), 0xFFFFFF));
}

test "a picture and its fill keep to their ellipse, also while the zoom moves" {
    const gpa = testing.allocator;
    var doc = document.Document.init(gpa);
    defer doc.deinit();
    doc.width = 400;
    doc.height = 300;
    doc.background = .hex(0xFFFFFF);
    const blue = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAIAAAAlC+aJAAAAS0lEQVR42u3PQQkAAAgAsetfWiP4FgYrsGqeExAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBA4LMf88OL0EKXAAAAAAElFTkSuQmCC";
    // One it covers, and one it is as tall as, a red fill at its sides.
    _ = try doc.insert(.{ .id = 0, .kind = .ellipse, .name = "", .x = 20, .y = 20, .w = 160, .h = 80, .fill = .hex(0xFF0000), .image = blue });
    _ = try doc.insert(.{ .id = 0, .kind = .ellipse, .name = "", .x = 200, .y = 20, .w = 160, .h = 80, .fill = .hex(0xFF0000), .image = blue, .image_fit = .contain });

    var s: Scene = .{ .doc = &doc, .cam = .{} };
    defer s.cache.deinit();
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, Scene.view), .{ .width = 400, .height = 300 });
    defer t.deinit();
    t.settle(0.1);
    s.cam.zoom = 0.5;
    t.settle(0.1);
    t.advance(0.3);
    // At rest, then scaled from the size they had there.
    for ([_]f32{ 0.5, 0.9 }) |z| {
        s.cam.zoom = z;
        t.frame();
        const shot = try t.render(gpa);
        defer shot.deinit(gpa);
        // 60 across from the middle, the ellipse is 26 tall each way.
        for ([_][2]f32{ .{ 100, 60 }, .{ 40, 38 }, .{ 160, 82 }, .{ 280, 24 }, .{ 280, 96 }, .{ 246, 60 } }) |in|
            try testing.expect(near(pixel(shot, t.scale, in[0] * z, in[1] * z), 0x0000FF));
        for ([_][2]f32{ .{ 40, 29 }, .{ 160, 29 }, .{ 40, 91 }, .{ 160, 91 }, .{ 220, 29 }, .{ 340, 91 }, .{ 243, 22 }, .{ 317, 98 } }) |out|
            try testing.expect(near(pixel(shot, t.scale, out[0] * z, out[1] * z), 0xFFFFFF));
        for ([_][2]f32{ .{ 230, 60 }, .{ 330, 60 } }) |side|
            try testing.expect(near(pixel(shot, t.scale, side[0] * z, side[1] * z), 0xFF0000));
    }
}

test "a vector's sharp corner reaches past its box to its tip" {
    const gpa = testing.allocator;
    var doc = document.Document.init(gpa);
    defer doc.deinit();
    doc.width = 200;
    doc.height = 200;
    doc.background = .hex(0xFFFFFF);
    // Its top corner is 2 atan(1/3) wide, so the stroke's tip is 5 × √10,
    // 15.8, above the box.
    _ = try doc.insert(.{ .id = 0, .kind = .vector, .name = "", .x = 70, .y = 60, .w = 60, .h = 90, .path = "M0 1L0.5 0L1 1", .stroke = .hex(0x000000), .stroke_width = 10 });

    var s: Scene = .{ .doc = &doc, .cam = .{} };
    defer s.cache.deinit();
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, Scene.view), .{ .width = 200, .height = 200 });
    defer t.deinit();
    t.settle(0.1);
    const shot = try t.render(gpa);
    defer shot.deinit(gpa);
    try testing.expect(near(pixel(shot, t.scale, 100, 48), 0x000000));
    try testing.expect(near(pixel(shot, t.scale, 100, 42), 0xFFFFFF));
}

test "a large vector, drawn in bands, is as if drawn whole at any display scale" {
    const gpa = testing.allocator;
    const card = "M0 .2C0 .1 .1 0 .2 0L.7 .1C.9 .15 1 .2 1 .4L1 1L.6 .8L0 1Z";
    for ([_]f32{ 1, 1.5 }) |scale| {
        var shots: [2]@typeInfo(@typeInfo(@TypeOf(ui.Tester.render)).@"fn".return_type.?).error_union.payload = undefined;
        // Spaces draw nothing, but make a path too long to read once a band.
        for ([_][]const u8{ card, card ++ @as([100_000]u8, @splat(' ')) }, &shots, 0..) |d, *shot, i| {
            errdefer for (shots[0..i]) |one| one.deinit(gpa);
            var doc = document.Document.init(gpa);
            defer doc.deinit();
            doc.width = 500;
            doc.height = 500;
            _ = try doc.insert(.{ .id = 0, .kind = .vector, .name = "", .x = 31, .y = 27, .w = 300, .h = 290, .path = d, .fill = .{ .r = 200, .g = 60, .b = 20, .a = 128 }, .stroke = .hex(0x102030), .stroke_width = 5, .shadow = .hex(0x000000), .shadow_y = 8, .shadow_blur = 12, .opacity = 0.7 });
            var s: Scene = .{ .doc = &doc, .cam = .{ .zoom = 1.37, .pan = .{ .x = 3.3, .y = 7.9 } } };
            defer s.cache.deinit();
            var t: ui.Tester = undefined;
            try t.init(gpa, .init(&s, Scene.view), .{ .width = 520, .height = 500, .scale = scale });
            defer t.deinit();
            t.settle(0.1);
            // The large one is in several drawings.
            try testing.expectEqual(i == 0, t.ctx.text.images.entries.count() > 1);
            shot.* = try t.render(gpa);
        }
        defer for (shots) |one| one.deinit(gpa);
        // Up to how exactly an SVG document says where a band starts.
        for (shots[0].bytes, shots[1].bytes) |a, b| try testing.expect(@abs(@as(i16, a) - b) <= 2);
    }
}

test "a frame's backdrop blur blurs what lies under it, and only there, fading as its fill does" {
    const gpa = testing.allocator;
    var doc = document.Document.init(gpa);
    defer doc.deinit();
    doc.width = 240;
    doc.height = 140;
    doc.background = .hex(0xFFFFFF);
    // A black bar ending at x 60, half under a clear frame that blurs.
    _ = try doc.insert(.{ .id = 0, .kind = .rect, .name = "", .x = 10, .y = 20, .w = 50, .h = 100, .fill = .hex(0x000000) });
    _ = try doc.insert(.{ .id = 0, .kind = .rect, .name = "", .x = 40, .y = 40, .w = 60, .h = 60, .backdrop_blur = 6 });
    // Another bar, ending at x 170, under a frame whose blur fades in
    // from its top: none there, all of it at its bottom.
    _ = try doc.insert(.{ .id = 0, .kind = .rect, .name = "", .x = 120, .y = 10, .w = 50, .h = 120, .fill = .hex(0x000000) });
    _ = try doc.insert(.{ .id = 0, .kind = .rect, .name = "", .x = 150, .y = 20, .w = 60, .h = 100, .backdrop_blur = 6, .fade_top = 1 });

    var s: Scene = .{ .doc = &doc, .cam = .{} };
    defer s.cache.deinit();
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, Scene.view), .{ .width = 240, .height = 140 });
    defer t.deinit();
    t.settle(0.1);
    const shot = try t.render(gpa);
    defer shot.deinit(gpa);
    const sc = t.scale;

    // Outside the frame the bar's edge stays sharp.
    try testing.expect(near(pixel(shot, sc, 58, 30), 0x000000));
    try testing.expect(near(pixel(shot, sc, 62, 30), 0xFFFFFF));
    // Inside it, the edge is a gray ramp on both sides.
    const dark = pixel(shot, sc, 58, 70);
    const light = pixel(shot, sc, 62, 70);
    try testing.expect(dark[0] > 40 and dark[0] < 200);
    try testing.expect(light[0] > 40 and light[0] < 220);
    try testing.expect(light[0] > dark[0]);
    // Far from the edge, inside, the colors stay.
    try testing.expect(near(pixel(shot, sc, 44, 70), 0x000000));
    try testing.expect(near(pixel(shot, sc, 96, 70), 0xFFFFFF));
    // The faded blur: sharp at the frame's top, soft at its bottom.
    try testing.expect(near(pixel(shot, sc, 168, 22), 0x000000));
    try testing.expect(near(pixel(shot, sc, 172, 22), 0xFFFFFF));
    const low = pixel(shot, sc, 172, 116);
    try testing.expect(low[0] > 40 and low[0] < 220);
}

test "a moving zoom draws the whole window, scaled from its step, and exactly once it rests" {
    const gpa = testing.allocator;
    var doc = document.Document.init(gpa);
    defer doc.deinit();
    doc.width = 400;
    doc.height = 300;
    doc.background = .hex(0xFFFFFF);
    // Near the window's far corner once zoomed: outside what the window
    // holds at the zoom's step, unless that is scaled to the window.
    _ = try doc.insert(.{ .id = 0, .kind = .rect, .name = "", .x = 330, .y = 240, .w = 20, .h = 20, .fill = .hex(0xFF0000) });

    var s: Scene = .{ .doc = &doc, .cam = .{} };
    defer s.cache.deinit();
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, Scene.view), .{ .width = 400, .height = 300 });
    defer t.deinit();
    t.settle(0.1);

    // Zoomed by 10%: painted at the step above, 2^(1/4), scaled down.
    s.cam.zoom = 1.1;
    t.frame();
    try testing.expect(t.ctx.frame_in != null);
    const moving = try t.render(gpa);
    defer moving.deinit(gpa);
    try testing.expect(near(pixel(moving, t.scale, 340 * 1.1, 250 * 1.1), 0xFF0000));
    try testing.expect(near(pixel(moving, t.scale, 320 * 1.1, 250 * 1.1), 0xFFFFFF));

    t.advance(0.3);
    const rested = try t.render(gpa);
    defer rested.deinit(gpa);
    try testing.expect(near(pixel(rested, t.scale, 340 * 1.1, 250 * 1.1), 0xFF0000));
    try testing.expect(near(pixel(rested, t.scale, 320 * 1.1, 250 * 1.1), 0xFFFFFF));
}

test "a moving zoom builds each frame once, as shapes come into view" {
    const gpa = testing.allocator;
    var doc = document.Document.init(gpa);
    defer doc.deinit();
    doc.width = 600;
    doc.height = 300;
    // Past the window's right edge until the zoom shrinks: its layer, after
    // the text's, is then a box the last frame didn't have.
    _ = try doc.insert(.{ .id = 0, .kind = .text, .name = "", .x = 20, .y = 20, .w = 100, .h = 20, .text = "Zoom", .font_size = 12 });
    _ = try doc.insert(.{ .id = 0, .kind = .rect, .name = "", .x = 440, .y = 20, .w = 40, .h = 40, .fill = .hex(0x0000FF) });

    var s: Scene = .{ .doc = &doc, .cam = .{} };
    defer s.cache.deinit();
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, Scene.view), .{ .width = 400, .height = 300 });
    defer t.deinit();
    t.settle(0.1);

    for (0..12) |_| {
        s.cam.zoom /= 1.04;
        t.frame();
        try testing.expectEqual(@as(u32, 1), t.ctx.stats.passes);
    }
}

test "a moving zoom draws each vector once a step, however its pan falls on pixels" {
    const gpa = testing.allocator;
    var doc = document.Document.init(gpa);
    defer doc.deinit();
    doc.width = 400;
    doc.height = 300;
    // Between pixels, and past the window's right edge.
    _ = try doc.insert(.{ .id = 0, .kind = .vector, .name = "", .x = 40.3, .y = 30.7, .w = 50.45, .h = 40.15, .path = "M0.5 0L1 0.5L0.5 1L0 0.5Z", .fill = .hex(0xFF0000) });
    _ = try doc.insert(.{ .id = 0, .kind = .vector, .name = "", .x = 300.3, .y = 100.7, .w = 200.45, .h = 40.15, .path = "M0.5 0L1 0.5L0.5 1L0 0.5Z", .fill = .hex(0x0000FF) });

    var s: Scene = .{ .doc = &doc, .cam = .{} };
    defer s.cache.deinit();
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, Scene.view), .{ .width = 400, .height = 300 });
    defer t.deinit();
    t.settle(0.1);

    // Within one step: the zoom and pan move by parts of a pixel.
    s.cam.zoom = 1.1;
    t.frame();
    const step = s.cache.step.?;
    const drawn = t.ctx.text.images.entries.count();
    for (1..12) |i| {
        const f: f32 = @floatFromInt(i);
        s.cam.zoom = 1.1 + 0.003 * f;
        s.cam.pan = .{ .x = -0.37 * f, .y = -0.29 * f };
        t.frame();
        try testing.expectEqual(step, s.cache.step.?);
        try testing.expectEqual(drawn, t.ctx.text.images.entries.count());
    }
}

test "a moving zoom draws text at a new step a few shapes a frame, the rest scaled from before" {
    const gpa = testing.allocator;
    var doc = document.Document.init(gpa);
    defer doc.deinit();
    doc.width = 400;
    doc.height = 300;
    doc.background = .hex(0xFFFFFF);
    // Twice what a frame draws at a new step, in ten rows.
    const row: [text_per_frame / 5]u8 = @splat('H');
    for (0..10) |i| {
        const y: f32 = @floatFromInt(10 + i * 25);
        _ = try doc.insert(.{ .id = 0, .kind = .text, .name = "", .x = 20, .y = y, .w = 4000, .h = 14, .text = &row, .font_size = 12, .fill = .hex(0x000000) });
    }

    var s: Scene = .{ .doc = &doc, .cam = .{} };
    defer s.cache.deinit();
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, Scene.view), .{ .width = 400, .height = 300 });
    defer t.deinit();
    t.settle(0.1);

    for (0..3) |frame| {
        s.cam.zoom = 1.1 + 0.01 * @as(f32, @floatFromInt(frame));
        t.frame();
        const step = s.cache.step.?;
        var at_step: usize = 0;
        var it = s.cache.text_zooms.valueIterator();
        while (it.next()) |z| at_step += @intFromBool(z.* == step);
        // Half the rows at the step in the first frame, all by the second.
        try testing.expectEqual(@as(usize, if (frame == 0) 5 else 10), at_step);
        // Every row drawn, where it is at this zoom, either way.
        const shot = try t.render(gpa);
        defer shot.deinit(gpa);
        const z = s.cam.zoom;
        for (0..10) |i| {
            const y = (@as(f32, @floatFromInt(10 + i * 25)) + 7) * z;
            var inked = false;
            var x: f32 = 20 * z;
            while (x < 60 * z) : (x += 0.5) inked = inked or near(pixel(shot, t.scale, x, y), 0x000000);
            try testing.expect(inked);
        }
    }
}

test "a zoom coming to rest draws text at its zoom a few shapes a frame, then rests" {
    const gpa = testing.allocator;
    var doc = document.Document.init(gpa);
    defer doc.deinit();
    doc.width = 400;
    doc.height = 300;
    doc.background = .hex(0xFFFFFF);
    // Twice what a frame draws at a new zoom, in ten rows.
    const row: [text_per_frame / 5]u8 = @splat('H');
    for (0..10) |i| {
        const y: f32 = @floatFromInt(10 + i * 25);
        _ = try doc.insert(.{ .id = 0, .kind = .text, .name = "", .x = 20, .y = y, .w = 4000, .h = 14, .text = &row, .font_size = 12, .fill = .hex(0x000000) });
    }

    var s: Scene = .{ .doc = &doc, .cam = .{} };
    defer s.cache.deinit();
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, Scene.view), .{ .width = 400, .height = 300 });
    defer t.deinit();
    t.settle(0.1);

    // Moving for a few frames, then left to rest.
    for (0..4) |i| {
        s.cam.zoom = 1.02 + 0.01 * @as(f32, @floatFromInt(i));
        t.frame();
    }
    var frames: usize = 0;
    while (s.cache.step != null) : (frames += 1) {
        try testing.expect(frames < 30);
        t.frame();
    }
    const z = s.cam.zoom;
    for (0..3) |frame| {
        var at_rest: usize = 0;
        var it = s.cache.text_zooms.valueIterator();
        while (it.next()) |v| at_rest += @intFromBool(v.* == z);
        // Half the rows at the zoom it rests at in its first frame, all by
        // the second, and painted exactly from then on.
        try testing.expectEqual(@as(usize, if (frame == 0) 5 else 10), at_rest);
        t.frame();
    }
    try testing.expect(s.cache.settling == 0 and s.cache.rested.?.zoom == z);
}

test "a large picture is decoded off the frame, then drawn" {
    const gpa = testing.allocator;
    var doc = document.Document.init(gpa);
    defer doc.deinit();
    doc.width = 400;
    doc.height = 300;
    doc.background = .hex(0xFFFFFF);
    // 300 × 300 pixels of blue: more than a frame decodes itself.
    const url = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAASwAAAEsCAIAAAD2HxkiAAACdElEQVR42u3TMQ0AAAjAsPk3DRq4eJpUwZJVA7ySAEwIJgRMCCYETAgmBEwIJgRMCCYETAgmBEwIJgRMCCYETAgmBEwIJgRMCCYETAgmBEwIJgRMCCYETAgmBEwIJgRMCCYETAgmBEwIJgRMCCYETAgmBEwIJgRMCCYETAgmBEwIJgRMCCYETAgmBEwIJgRMCCYETAgmBEwIJgRMCCYEE0oAJgQTAiYEEwImBBMCJgQTAiYEEwImBBMCJgQTAiYEEwImBBMCJgQTAiYEEwImBBMCJgQTAiYEEwImBBMCJgQTAiYEEwImBBMCJgQTAiYEEwImBBMCJgQTAiYEEwImBBMCJgQTAiYEEwImBBMCJgQTAiYEEwImBBMCJgQTAiYEE4IJAROCCQETggkBE4IJAROCCQETggkBE4IJAROCCQETggkBE4IJAROCCQETggkBE4IJAROCCQETggkBE4IJAROCCQETggkBE4IJAROCCQETggkBE4IJAROCCQETggkBE4IJAROCCQETggkBE4IJAROCCQETggkBE4IJAROCCQEJwIRgQsCEYELAhGBCwIRgQsCEYELAhGBCwIRgQsCEYELAhGBCwIRgQsCEYELAhGBCwIRgQsCEYELAhGBCwIRgQsCEYELAhGBCwIRgQsCEYELAhGBCwIRgQsCEYELAhGBCwIRgQsCEYELAhGBCwIRgQsCEYELAhGBCwIRgQsCEYEJAAjAhmBAwIZgQMCGYEDAhmBAwIZgQMCGYEDAhmBAwIZgQMCGYEDAhmBAwIZgQMCGYEDAhmBAwIZgQMCGYEDAhmBAwIZgQMCGYEDAhmBAwIZgQOFl3TETztLRbFQAAAABJRU5ErkJggg==";
    _ = try doc.insert(.{ .id = 0, .kind = .rect, .name = "", .x = 50, .y = 50, .w = 100, .h = 100, .image = url });

    var s: Scene = .{ .doc = &doc, .cam = .{} };
    defer s.cache.deinit();
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, Scene.view), .{ .width = 400, .height = 300 });
    defer t.deinit();
    t.frame();
    try testing.expectEqual(@as(usize, 1), s.cache.decodes.count());
    // Frames keep coming until the thread is done; then it shows.
    var frames: usize = 0;
    while (s.cache.decoding()) : (frames += 1) {
        try testing.expect(t.ctx.frame_in != null and frames < 100_000);
        t.frame();
    }
    t.frame();
    const shot = try t.render(gpa);
    defer shot.deinit(gpa);
    try testing.expect(near(pixel(shot, t.scale, 100, 100), 0x0000FF));
}

test "a moving zoom makes pictures again at its step, two a frame" {
    const gpa = testing.allocator;
    var doc = document.Document.init(gpa);
    defer doc.deinit();
    doc.width = 400;
    doc.height = 300;
    const url = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAIAAAAlC+aJAAAAS0lEQVR42u3PQQkAAAgAsetfWiP4FgYrsGqeExAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBA4LMf88OL0EKXAAAAAAElFTkSuQmCC";
    for (0..5) |i| {
        const x: f32 = @floatFromInt(20 + i * 60);
        _ = try doc.insert(.{ .id = 0, .kind = .rect, .name = "", .x = x, .y = 20, .w = 40, .h = 40, .image = url });
    }

    var s: Scene = .{ .doc = &doc, .cam = .{} };
    defer s.cache.deinit();
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, Scene.view), .{ .width = 400, .height = 300 });
    defer t.deinit();
    s.cam.zoom = 0.5;
    t.settle(0.5);
    t.advance(0.3);

    // Shown larger than made: each frame of the zoom, two more at the step
    // it is painted at; the others as they were made at rest.
    for (0..4) |frame| {
        s.cam.zoom = 0.7 + 0.01 * @as(f32, @floatFromInt(frame));
        t.frame();
        const step = s.cache.step.?;
        var at_step: usize = 0;
        var it = s.cache.pictures_made.valueIterator();
        while (it.next()) |m| at_step += @intFromBool(m.zoom == step);
        try testing.expectEqual(@min(5, 2 * (frame + 1)), at_step);
    }
}

test "a moving zoom draws a picture in a frame that clips, scaled from another size onto exactly its box" {
    const gpa = testing.allocator;
    var doc = document.Document.init(gpa);
    defer doc.deinit();
    doc.width = 400;
    doc.height = 300;
    doc.background = .hex(0xFFFFFF);
    _ = try doc.insert(.{ .id = 1, .kind = .rect, .name = "", .x = 90, .y = 70, .w = 140, .h = 80, .clip = true, .corner_radius = 8 });
    // A blue 64×64 PNG covering a box wider than tall, in that frame.
    _ = try doc.insert(.{ .id = 0, .kind = .rect, .name = "", .parent = 1, .x = 100, .y = 80, .w = 120, .h = 60, .image = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAIAAAAlC+aJAAAAS0lEQVR42u3PQQkAAAgAsetfWiP4FgYrsGqeExAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBA4LMf88OL0EKXAAAAAAElFTkSuQmCC" });

    var s: Scene = .{ .doc = &doc, .cam = .{} };
    defer s.cache.deinit();
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, Scene.view), .{ .width = 400, .height = 300 });
    defer t.deinit();
    t.settle(0.1);

    // Rested at 0.5, then moving to 1.1 and back to 0.6: the picture is
    // asked for at the size it had at 0.5, scaled onto its box.
    s.cam.zoom = 0.5;
    t.settle(0.1);
    t.advance(0.3);
    for ([_]f32{ 1.1, 0.6 }) |z| {
        s.cam.zoom = z;
        t.frame();
        try testing.expect(s.cache.step != null);
        const moving = try t.render(gpa);
        defer moving.deinit(gpa);
        for ([_][2]f32{ .{ 104, 84 }, .{ 216, 84 }, .{ 104, 136 }, .{ 216, 136 }, .{ 160, 110 } }) |in|
            try testing.expect(near(pixel(moving, t.scale, in[0] * z, in[1] * z), 0x0000FF));
        for ([_][2]f32{ .{ 96, 110 }, .{ 224, 110 }, .{ 160, 76 }, .{ 160, 144 } }) |out|
            try testing.expect(near(pixel(moving, t.scale, out[0] * z, out[1] * z), 0xFFFFFF));
    }
}

test "pictures stay drawn while the zoom comes to rest and they are made at their exact size" {
    const gpa = testing.allocator;
    var doc = document.Document.init(gpa);
    defer doc.deinit();
    doc.width = 400;
    doc.height = 300;
    doc.background = .hex(0xFFFFFF);
    // More pictures than NanoUI decodes in one frame, each of its own.
    const urls = [_][]const u8{
        "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAIAAAAlC+aJAAAAS0lEQVR42u3PQQkAAAgAsetfWiP4FgYrsGqeExAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBA4LMf88OL0EKXAAAAAAElFTkSuQmCC",
        "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAIAAAAlC+aJAAAAS0lEQVR42u3PQQkAAAgAsesfWozgWxiswKp5TkBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEDgsMFe4OKZuaxdAAAAAElFTkSuQmCC",
        "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAIAAAAlC+aJAAAATElEQVR42u3PQQkAAAgAsevfWTCCb2GwAqvmOQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQGBwwK6wNDiEb5N8gAAAABJRU5ErkJggg==",
        "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAIAAAAlC+aJAAAATElEQVR42u3PQQkAAAgAseuf2YcRfAuDFVg1zwkICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgIHBa0IsDiJw7QhAAAAABJRU5ErkJggg==",
        "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAIAAAAlC+aJAAAATElEQVR42u3PQQkAAAgAsetf2Y8RfAuDFVg1zwkICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgIHBathLDidCjvKwAAAABJRU5ErkJggg==",
        "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAIAAAAlC+aJAAAATElEQVR42u3PQQkAAAgAsesf2ZcRfAuDFVg1zwkICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgIHBam5qDivH2JCgAAAABJRU5ErkJggg==",
        "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAIAAAAlC+aJAAAATElEQVR42u3PQQkAAAgAsevf2J8RfAuDFVg1zwkICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgIHBagSJDiSfiFDQAAAABJRU5ErkJggg==",
        "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAIAAAAlC+aJAAAATElEQVR42u3PQQkAAAgAseuf2KcRfAuDFVg1zwkICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgIHBaZqoDilQmDWQAAAABJRU5ErkJggg==",
        "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAIAAAAlC+aJAAAATElEQVR42u3PQQkAAAgAsetf2K8RfAuDFVg1zwkICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgIHBaTDHDivwDczAAAAABJRU5ErkJggg==",
        "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAIAAAAlC+aJAAAATElEQVR42u3PQQkAAAgAsesf2LcRfAuDFVg1zwkICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgIHBaMbmDiqC56JQAAAABJRU5ErkJggg==",
        "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAIAAAAlC+aJAAAATElEQVR42u3PQQkAAAgAsevf178RfAuDFVg1zwkICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgIHBaF0FDiyTzhrgAAAABJRU5ErkJggg==",
        "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAIAAAAlC+aJAAAATElEQVR42u3PQQkAAAgAseuf1wBG8C0MVmDVPCcgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgcFh/MkDivykRQQAAAABJRU5ErkJggg==",
    };
    for (urls, 0..) |url, i| {
        const x: f32 = @floatFromInt(20 + (i % 6) * 60);
        const y: f32 = @floatFromInt(20 + (i / 6) * 60);
        _ = try doc.insert(.{ .id = 0, .kind = .rect, .name = "", .x = x, .y = y, .w = 40, .h = 40, .image = url });
    }

    var s: Scene = .{ .doc = &doc, .cam = .{} };
    defer s.cache.deinit();
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, Scene.view), .{ .width = 400, .height = 300 });
    defer t.deinit();
    s.cam.zoom = 0.5;
    t.settle(0.5);
    t.advance(0.3);

    // Zoomed in a few frames, then left to rest: every frame shows every
    // picture, through the frames that make them at the new size.
    var frames: usize = 0;
    while (frames < 40) : (frames += 1) {
        if (frames < 5) s.cam.zoom *= 1.07;
        t.frame();
        const shot = try t.render(gpa);
        defer shot.deinit(gpa);
        const z = s.cam.zoom;
        for (0..urls.len) |i| {
            const x: f32 = @floatFromInt(20 + (i % 6) * 60 + 20);
            const y: f32 = @floatFromInt(20 + (i / 6) * 60 + 20);
            try testing.expect(!near(pixel(shot, t.scale, x * z, y * z), 0xFFFFFF));
        }
    }
    // Then each only at its new size, sharp.
    try testing.expect(s.cache.step == null and s.cache.settling == 0);
}
