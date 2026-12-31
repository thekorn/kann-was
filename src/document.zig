//! The editable design document, independent of any UI.
//!
//! Shapes live in `Document.shapes` in paint order: index 0 is the bottom,
//! the last item is the top. Every shape has a stable `Id`.
//!
//! Undo is snapshot based. Every mutating `Document` method records one undo
//! step by itself. Direct field writes (for example while dragging) record
//! nothing, so wrap them in `beginEdit()` / `endEdit()`: `beginEdit` takes one
//! snapshot, and every method called until `endEdit` joins that same step.
//! `revertToCheckpoint` restores the last snapshot (Esc during a gesture).
//!
//! Strings (`Shape.name`, `Shape.text`) are owned by the document and
//! allocated with `Document.gpa`; change them with `setName` / `setText`.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Id = u32;

/// 8-bit sRGB color with straight (non-premultiplied) alpha.
pub const Color = struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8 = 255,

    /// `Color.hex(0xFF6B4A)` is opaque coral.
    pub fn hex(rgb: u24) Color {
        return .{ .r = @truncate(rgb >> 16), .g = @truncate(rgb >> 8), .b = @truncate(rgb) };
    }
};

/// `vector` is a path (`Shape.path`): icons, curves, lines.
pub const Kind = enum { rect, ellipse, text, vector };

pub const TextAlign = enum { left, center, right };

/// How an image fills its shape's bounds: all of them, cut to fit
/// (`cover`); whole, with room left on two sides (`contain`); or stretched
/// to them (`stretch`).
pub const ImageFit = enum { cover, contain, stretch };

/// How wrapped lines are chosen, as CSS's `text-wrap-style`: greedily
/// (`auto`), evened out over a few lines (`balance`, for headings), or with
/// a short last line avoided (`pretty`, for paragraphs), as Chromium does.
pub const WrapStyle = enum { auto, balance, pretty };

/// A fill's opacity `at` a fraction of the way across a shape.
pub const FadeStop = struct { at: f32, opacity: f32 };

pub const Shape = struct {
    id: Id,
    kind: Kind,
    /// Layer name shown in the layer list. Owned by the document.
    name: []const u8,
    /// Bounds in document units: top-left corner plus size, w and h >= 0.
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    /// Fill color; for text this is the text color. null = no fill.
    fill: ?Color = null,
    stroke: ?Color = null,
    stroke_width: f32 = 0,
    /// Whole-shape opacity, 0..1, applied on top of the colors' alpha.
    opacity: f32 = 1,
    /// Rect only.
    corner_radius: f32 = 0,
    /// Text only: UTF-8, owned by the document, drawn from the top of the
    /// bounds and aligned horizontally within `w`.
    text: []const u8 = "",
    font_size: f32 = 16,
    text_align: TextAlign = .left,
    /// Text only: the font's family, owned by the document; "" is the
    /// editor's own font.
    font_family: []const u8 = "",
    /// Text only: on CSS's scale of 1 to 1000, 400 regular and 700 bold.
    font_weight: f32 = 400,
    /// Text only: space added after each character.
    letter_spacing: f32 = 0,
    /// Text only: how far apart lines are, as a multiple of `font_size`,
    /// as CSS's `line-height: 1.4`; each line's extra room goes half
    /// above, half below its glyphs.
    line_height: f32 = 1.2,
    /// Text only: drawn in the family's italic face, as CSS's
    /// `font-style: italic`.
    italic: bool = false,
    /// Text only: lines break where the next word no longer fits the
    /// box's width, as CSS wraps text (`text_layout.zig`); else only at
    /// `\n`.
    wrap: bool = false,
    /// Text only, when it wraps: how its lines are chosen (`text_layout.zig`).
    wrap_style: WrapStyle = .auto,
    /// Text only: above 0, `**…**` in the text marks runs drawn at this
    /// weight, the markers left out; 0 leaves `**` as it is.
    strong_weight: f32 = 0,
    /// Text only: the font of the strong runs, when not the text's; their
    /// baseline is the line's, as CSS sets an inline element in a font of
    /// its own.
    strong_family: []const u8 = "",
    /// Text only: the size of the strong runs; 0 for the text's size.
    strong_size: f32 = 0,
    /// Text only: above 0, `__…__` in the text marks runs underlined this
    /// thick, the markers left out, `underline_offset` below the baseline
    /// in `underline_color`, or the text's color when null, as CSS's
    /// `text-decoration` draws a link's underline; 0 leaves `__` as it is.
    underline_thickness: f32 = 0,
    underline_offset: f32 = 0,
    underline_color: ?Color = null,
    /// Text only: how far the first line starts in from the box's left
    /// edge, as CSS's `text-indent`; negative hangs it out. The other
    /// lines keep to the edge, so a badge or initial drawn over the
    /// start of the text has room beside the first line in any font.
    text_indent: f32 = 0,
    /// Rect only: how much what lies under the frame is blurred where it
    /// shows through, as CSS's `backdrop-filter: blur()`: the standard
    /// deviation of the blur, in design units; 0 for none.
    backdrop_blur: f32 = 0,
    /// Rect and ellipse only: CSS gradients drawn over the fill
    /// (`gradient.zig`), owned by the document; "" for none.
    gradient: []const u8 = "",
    /// Vector only: the stroke's ends and corners are round, as
    /// `stroke-linecap` and `stroke-linejoin` `round` make them in SVG;
    /// else its ends are cut square and its corners pointed.
    stroke_round: bool = false,
    /// Vector only: SVG path data (`path.zig`), owned by the document, in
    /// the shape's unit box: 0,0 is its top left and 1,1 its bottom right,
    /// so the path scales with the bounds. Filled with `fill` and outlined
    /// with `stroke`.
    path: []const u8 = "",
    /// Vector only: a dashed stroke, dashes and the gaps between them this
    /// long; solid when either is 0.
    stroke_dash: f32 = 0,
    stroke_gap: f32 = 0,
    /// Rect and ellipse: a PNG or JPEG picture as a `data:` URL, drawn over
    /// the fill as `image_fit` says; "" for none. Kept once in
    /// `Document.interned` and shared by every copy and undo step.
    image: []const u8 = "",
    image_fit: ImageFit = .cover,
    /// Rect only: the shape's descendants show only inside its bounds,
    /// with its corners rounded.
    clip: bool = false,
    /// A drop shadow under the shape in this color, offset by `shadow_x`,
    /// `shadow_y` and blurred `shadow_blur` wide; null for none. Text has
    /// none.
    shadow: ?Color = null,
    shadow_x: f32 = 0,
    shadow_y: f32 = 4,
    shadow_blur: f32 = 12,
    /// Rect and ellipse: the fill fades in from transparent at each edge
    /// over this fraction of the shape, 0 to 1; 0 is no fade. Edges of one
    /// axis that overlap meet at a peak below full opacity, and the two
    /// axes multiply. The stroke and picture don't fade; a backdrop blur
    /// fades with the fill, as a CSS mask-image fades a backdrop-filter.
    fade_top: f32 = 0,
    fade_bottom: f32 = 0,
    fade_left: f32 = 0,
    fade_right: f32 = 0,
    /// Rect, ellipse and vector: an inline mark, such as a dot before a
    /// link. A text beside it in the same frame with `{{name}}` in its
    /// contents leaves room for it there, and the mark sits in that room,
    /// at the top of its line, wherever the words wrap (`reflow.zig`).
    @"inline": bool = false,
    /// Rect only: when a text in the frame wraps into more or fewer lines
    /// than its box holds, the layers below it move by as much and the
    /// frame grows or shrinks with them, as content flows in CSS
    /// (`reflow.zig`).
    reflow: bool = false,
    /// How far `reflow.zig` moved the shape across and down and made it taller than
    /// the design places it. `x`, `y`, `w` and `h` are where it shows;
    /// saving takes these off again, so the file keeps its own geometry.
    flow_x: f32 = 0,
    flow_y: f32 = 0,
    flow_h: f32 = 0,
    /// Hidden shapes are neither drawn nor hit.
    visible: bool = true,
    /// Locked shapes are drawn but not hit, so the canvas cannot grab them.
    locked: bool = false,
    /// For a layer read from a v2 file that places a component: the
    /// component it shows, as the file names it, such as "danger" or
    /// "Button.danger"; "" otherwise. Switching an instance to another
    /// variant changes it, so undo and redo carry the switch along.
    component: []const u8 = "",
    /// The frame or instance this shape belongs to, or null at the top
    /// level. Positions stay absolute; `moveBy` and `moveSelectionBy` carry
    /// descendants along with their parent.
    parent: ?Id = null,

    /// How far `text_indent` moves the first line's anchor: all of it when
    /// left aligned, half when centered in the room the indent leaves, and
    /// none when right aligned, as CSS lays it out.
    pub fn firstLineShift(s: Shape) f32 {
        return switch (s.text_align) {
            .left => s.text_indent,
            .center => s.text_indent / 2,
            .right => 0,
        };
    }

    /// Whether the point lies inside the shape (ellipses use their outline).
    pub fn contains(s: Shape, px: f32, py: f32) bool {
        if (px < s.x or py < s.y or px > s.x + s.w or py > s.y + s.h) return false;
        if (s.kind != .ellipse) return true;
        const rx = s.w / 2;
        const ry = s.h / 2;
        if (rx <= 0 or ry <= 0) return false;
        const dx = (px - s.x - rx) / rx;
        const dy = (py - s.y - ry) / ry;
        return dx * dx + dy * dy <= 1;
    }

    /// How far the shape's stroke draws past its box, at most: a vector's is
    /// centered on its outline and sharp corners reach out to the miter
    /// limit, four times half its width; any other's lies inside.
    pub fn strokeReach(s: Shape) f32 {
        if (s.kind != .vector) return 0;
        return if (s.stroke_round) s.stroke_width / 2 else 2 * s.stroke_width;
    }

    /// How far the shape's stroke and shadow draw past its box, at most: a
    /// shadow spreads by its blur.
    pub fn reach(s: Shape) f32 {
        return s.strokeReach() + if (s.shadow != null) 2 * s.shadow_blur + @max(@abs(s.shadow_x), @abs(s.shadow_y)) else 0;
    }

    pub fn fades(s: Shape) bool {
        return s.fade_top > 0 or s.fade_bottom > 0 or s.fade_left > 0 or s.fade_right > 0;
    }

    /// The fill's opacity across one axis, from the edge that fades over
    /// `start` to the one that fades over `end`, as stops of a linear
    /// gradient: opacity 1 between the fades, or a peak where they overlap.
    pub fn fadeStops(start: f32, end: f32) [4]FadeStop {
        const a = std.math.clamp(start, 0, 1);
        const b = std.math.clamp(end, 0, 1);
        if (a + b > 1) {
            const peak: FadeStop = .{ .at = a / (a + b), .opacity = 1 / (a + b) };
            return .{ .{ .at = 0, .opacity = 0 }, peak, peak, .{ .at = 1, .opacity = 0 } };
        }
        return .{
            .{ .at = 0, .opacity = if (a > 0) 0 else 1 },
            .{ .at = a, .opacity = 1 },
            .{ .at = 1 - b, .opacity = 1 },
            .{ .at = 1, .opacity = if (b > 0) 0 else 1 },
        };
    }

    /// The strings a shape owns. `image` is shared (`Document.interned`).
    pub const strings = [_][]const u8{ "name", "text", "font_family", "path", "gradient", "component" };

    fn clone(s: Shape, gpa: Allocator) Allocator.Error!Shape {
        var c = s;
        var done: usize = 0;
        errdefer inline for (strings, 0..) |f, i| if (i < done) gpa.free(@field(c, f));
        inline for (strings) |f| {
            @field(c, f) = try gpa.dupe(u8, @field(s, f));
            done += 1;
        }
        return c;
    }

    fn deinit(s: Shape, gpa: Allocator) void {
        inline for (strings) |f| gpa.free(@field(s, f));
    }
};

pub const Arrange = enum { forward, backward, front, back };

/// One remark in a thread: who wrote it, when and what.
pub const Comment = struct {
    /// The author, such as git's `user.name`.
    by: []const u8,
    /// When, in UTC to the second: "2026-12-21T09:14:00Z" (`formatTime`).
    at: []const u8,
    text: []const u8,
};

/// A conversation about a layer, or about one of its properties. The whole
/// thread is resolved or open, not each comment.
pub const Thread = struct {
    /// The property it is about, as a design writes it, such as "fill";
    /// "" for the layer itself.
    property: []const u8 = "",
    /// Who resolved the thread and when; both "" while it is open.
    resolved_by: []const u8 = "",
    resolved_at: []const u8 = "",
    /// Oldest first; replies are added at the end.
    comments: []const Comment = &.{},

    pub fn resolved(t: Thread) bool {
        return t.resolved_at.len > 0;
    }

    pub fn equals(a: Thread, b: Thread) bool {
        const eq = std.mem.eql;
        if (!eq(u8, a.property, b.property) or !eq(u8, a.resolved_by, b.resolved_by) or !eq(u8, a.resolved_at, b.resolved_at)) return false;
        if (a.comments.len != b.comments.len) return false;
        for (a.comments, b.comments) |x, y| {
            if (!eq(u8, x.by, y.by) or !eq(u8, x.at, y.at) or !eq(u8, x.text, y.text)) return false;
        }
        return true;
    }

    /// `list` with every string copied to `a`.
    pub fn cloneList(a: Allocator, list: []const Thread) Allocator.Error![]Thread {
        const out = try a.alloc(Thread, list.len);
        var done: usize = 0;
        errdefer {
            for (out[0..done]) |t| t.deinit(a);
            a.free(out);
        }
        for (list, out) |t, *slot| {
            slot.* = try t.clone(a);
            done += 1;
        }
        return out;
    }

    pub fn freeList(a: Allocator, list: []const Thread) void {
        for (list) |t| t.deinit(a);
        a.free(list);
    }

    fn clone(t: Thread, a: Allocator) Allocator.Error!Thread {
        var c: Thread = .{};
        errdefer c.deinit(a);
        c.property = try a.dupe(u8, t.property);
        c.resolved_by = try a.dupe(u8, t.resolved_by);
        c.resolved_at = try a.dupe(u8, t.resolved_at);
        const comments = try a.alloc(Comment, t.comments.len);
        @memset(comments, .{ .by = "", .at = "", .text = "" });
        c.comments = comments;
        for (t.comments, comments) |x, *slot| {
            slot.by = try a.dupe(u8, x.by);
            slot.at = try a.dupe(u8, x.at);
            slot.text = try a.dupe(u8, x.text);
        }
        return c;
    }

    fn deinit(t: Thread, a: Allocator) void {
        a.free(t.property);
        a.free(t.resolved_by);
        a.free(t.resolved_at);
        for (t.comments) |x| {
            a.free(x.by);
            a.free(x.at);
            a.free(x.text);
        }
        a.free(t.comments);
    }
};

/// Seconds since 1970 in UTC as a comment's time: "2026-12-21T09:14:00Z".
pub fn formatTime(buf: *[20]u8, unix: i64) []const u8 {
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(0, unix)) };
    const day = es.getEpochDay().calculateYearDay();
    const md = day.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.mem.print(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        day.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
    }) catch unreachable;
}

/// Whether `s` is a time as `formatTime` writes it.
pub fn validTime(s: []const u8) bool {
    if (s.len != 20) return false;
    for (s, "0000-00-00T00:00:00Z") |c, f| {
        if (f == '0') {
            if (!std.ascii.isDigit(c)) return false;
        } else if (c != f) return false;
    }
    return true;
}

const ThreadMap = std.AutoHashMapUnmanaged(Id, []Thread);

fn cloneThreadMap(gpa: Allocator, m: *const ThreadMap) Allocator.Error!ThreadMap {
    var out: ThreadMap = .empty;
    errdefer freeThreadMap(gpa, &out);
    try out.ensureTotalCapacity(gpa, m.count());
    var it = m.iterator();
    while (it.next()) |kv| out.putAssumeCapacity(kv.key_ptr.*, try Thread.cloneList(gpa, kv.value_ptr.*));
    return out;
}

fn freeThreadMap(gpa: Allocator, m: *ThreadMap) void {
    var it = m.valueIterator();
    while (it.next()) |v| Thread.freeList(gpa, v.*);
    m.deinit(gpa);
}

/// A design token picked for a property of a layer, or of the artboard
/// (`Document.artboard`), since the design was opened. The property's value
/// stays in the shape; a save refers to the token while it gives that value.
pub const TokenPick = struct {
    id: Id,
    /// As a design writes it, such as "fill".
    property: []const u8,
    /// Such as "colors.accent".
    token: []const u8,
};

const Snapshot = struct {
    width: f32,
    height: f32,
    background: ?Color,
    shapes: std.ArrayList(Shape),
    selection: std.ArrayList(Id),
    picks: std.ArrayList(TokenPick),
    threads: ThreadMap,
    next_id: Id,

    fn deinit(s: *Snapshot, gpa: Allocator) void {
        freeShapes(gpa, &s.shapes);
        s.selection.deinit(gpa);
        s.picks.deinit(gpa);
        freeThreadMap(gpa, &s.threads);
    }
};

fn freeShapes(gpa: Allocator, list: *std.ArrayList(Shape)) void {
    for (list.items) |s| s.deinit(gpa);
    list.deinit(gpa);
}

/// What each page keeps to itself: its artboard, layers, selection,
/// comment threads and undo history. The active page's are the
/// `Document`'s own fields; the others wait here.
const Canvas = struct {
    width: f32 = 1280,
    height: f32 = 800,
    background: ?Color = Color.hex(0xFFFFFF),
    shapes: std.ArrayList(Shape) = .empty,
    selection: std.ArrayList(Id) = .empty,
    picks: std.ArrayList(TokenPick) = .empty,
    threads: ThreadMap = .empty,
    undo_stack: std.ArrayList(Snapshot) = .empty,
    redo_stack: std.ArrayList(Snapshot) = .empty,

    fn deinit(c: *Canvas, gpa: Allocator) void {
        freeShapes(gpa, &c.shapes);
        c.selection.deinit(gpa);
        c.picks.deinit(gpa);
        freeThreadMap(gpa, &c.threads);
        Document.clearStack(gpa, &c.undo_stack);
        c.undo_stack.deinit(gpa);
        Document.clearStack(gpa, &c.redo_stack);
        c.redo_stack.deinit(gpa);
    }
};

/// One page of a design: a named canvas of its own.
pub const Page = struct {
    /// Unique among the document's pages and never reused while it is open.
    id: u32,
    /// Owned by the document.
    name: []const u8,
    /// The page's canvas while another page is shown.
    parked: Canvas = .{},
};

/// The fields of a page's canvas, whether it is shown or not.
pub const PageCanvas = struct {
    width: f32,
    height: f32,
    background: ?Color,
    shapes: []const Shape,
    picks: []const TokenPick,
    threads: *const ThreadMap,

    pub fn threadsOf(c: PageCanvas, id: Id) []const Thread {
        return c.threads.get(id) orelse &.{};
    }
};

pub const Document = struct {
    gpa: Allocator,
    width: f32 = 1280,
    height: f32 = 800,
    /// Artboard color; null = transparent.
    background: ?Color = Color.hex(0xFFFFFF),
    /// Paint order, index 0 = bottom.
    shapes: std.ArrayList(Shape) = .empty,
    /// Selected ids in the order they were selected; the last is the primary.
    selection: std.ArrayList(Id) = .empty,
    next_id: Id = 1,
    undo_stack: std.ArrayList(Snapshot) = .empty,
    redo_stack: std.ArrayList(Snapshot) = .empty,
    /// True between beginEdit and endEdit.
    editing: bool = false,
    /// Grows on every change, undo and redo; compare with the value at the
    /// last save to show unsaved changes. Selection changes do not count.
    revision: u64 = 0,
    /// Every image any shape has had (`Shape.image`), and the strings of
    /// `picks`, each kept once until the document goes, so shapes, copies
    /// and undo steps share them.
    interned: std.StringHashMapUnmanaged(void) = .empty,
    /// The tokens picked for properties, at most one for each (`pickToken`).
    /// Undo and redo restore them with the shapes.
    picks: std.ArrayList(TokenPick) = .empty,
    /// The comment threads on each layer that has any, and on the artboard
    /// under `artboard`, in the order the design writes them. Owned; undo and
    /// redo restore them with the shapes. A shape's copies start without
    /// threads.
    threads: ThreadMap = .empty,
    /// The design's pages in order. Empty until a page is added or named:
    /// a design then has one page, `default_page_name`. The fields above
    /// are the canvas of page `page`; the others keep theirs in `parked`.
    pages: std.ArrayList(Page) = .empty,
    page: usize = 0,
    next_page_id: u32 = 1,

    pub const max_history = 100;
    /// The name of a design's only page until someone names it.
    pub const default_page_name = "Page 1";
    pub const PageError = Allocator.Error || error{
        /// Empty, only spaces, or with a line break or other control character.
        InvalidPageName,
        /// Another page has the name.
        PageNameTaken,
        /// The design's only page cannot be removed.
        LastPage,
    };
    /// The id `threadsOf` and `setThreads` take for the threads on the artboard;
    /// no shape has it.
    pub const artboard: Id = 0;
    pub const Error = Allocator.Error || error{UnknownShape};

    pub fn init(gpa: Allocator) Document {
        return .{ .gpa = gpa };
    }

    pub fn deinit(d: *Document) void {
        freeShapes(d.gpa, &d.shapes);
        d.selection.deinit(d.gpa);
        clearStack(d.gpa, &d.undo_stack);
        d.undo_stack.deinit(d.gpa);
        clearStack(d.gpa, &d.redo_stack);
        d.redo_stack.deinit(d.gpa);
        var it = d.interned.keyIterator();
        while (it.next()) |k| d.gpa.free(k.*);
        d.interned.deinit(d.gpa);
        d.picks.deinit(d.gpa);
        freeThreadMap(d.gpa, &d.threads);
        for (d.pages.items) |*p| {
            p.parked.deinit(d.gpa);
            d.gpa.free(p.name);
        }
        d.pages.deinit(d.gpa);
        d.* = undefined;
    }

    // ---- pages -----------------------------------------------------------

    pub fn pageCount(d: *const Document) usize {
        return @max(1, d.pages.items.len);
    }

    pub fn pageName(d: *const Document, i: usize) []const u8 {
        return if (d.pages.items.len == 0) default_page_name else d.pages.items[i].name;
    }

    /// Page `i`'s id, which stays while pages are added, moved or renamed.
    pub fn pageId(d: *const Document, i: usize) u32 {
        return if (d.pages.items.len == 0) 0 else d.pages.items[i].id;
    }

    /// The index of the page with id `id`.
    pub fn pageIndex(d: *const Document, id: u32) ?usize {
        if (d.pages.items.len == 0) return if (id == 0) 0 else null;
        for (d.pages.items, 0..) |p, i| if (p.id == id) return i;
        return null;
    }

    /// The page layer `id` is on.
    pub fn pageOf(d: *const Document, id: Id) ?usize {
        if (d.indexOf(id) != null) return d.page;
        for (d.pages.items, 0..) |p, i| {
            if (i == d.page) continue;
            for (p.parked.shapes.items) |s| if (s.id == id) return i;
        }
        return null;
    }

    /// Page `i`'s artboard, layers and threads, read only. Valid until the
    /// next change to the document.
    pub fn pageCanvas(d: *const Document, i: usize) PageCanvas {
        if (i == d.page) return .{ .width = d.width, .height = d.height, .background = d.background, .shapes = d.shapes.items, .picks = d.picks.items, .threads = &d.threads };
        const c = &d.pages.items[i].parked;
        return .{ .width = c.width, .height = c.height, .background = c.background, .shapes = c.shapes.items, .picks = c.picks.items, .threads = &c.threads };
    }

    /// Gives the one implicit page an entry in `pages`.
    fn listPages(d: *Document) Allocator.Error!void {
        if (d.pages.items.len > 0) return;
        const name = try d.gpa.dupe(u8, default_page_name);
        errdefer d.gpa.free(name);
        try d.pages.append(d.gpa, .{ .id = 0, .name = name });
    }

    /// A copy of `name` without surrounding spaces, if it may name a page
    /// other than `except`.
    fn pageNameFor(d: *Document, name: []const u8, except: ?usize) PageError![]const u8 {
        const trimmed = std.mem.trim(u8, name, " ");
        if (trimmed.len == 0) return error.InvalidPageName;
        for (trimmed) |c| if (std.ascii.isControl(c)) return error.InvalidPageName;
        for (0..d.pageCount()) |i| {
            if (i != except and std.mem.eql(u8, d.pageName(i), trimmed)) return error.PageNameTaken;
        }
        return d.gpa.dupe(u8, trimmed);
    }

    /// "Page 2", "Page 3" …: the first such name no page has.
    pub fn newPageName(d: *const Document, buf: *[32]u8) []const u8 {
        var n: usize = d.pageCount() + 1;
        while (true) : (n += 1) {
            const name = std.mem.print(buf, "Page {d}", .{n}) catch unreachable;
            for (0..d.pageCount()) |i| {
                if (std.mem.eql(u8, d.pageName(i), name)) break;
            } else return name;
        }
    }

    /// Adds an empty page called `name` after the last one, its artboard
    /// the size and color of the shown page's, and returns its index. The
    /// shown page stays. Not an undo step; it counts as a change.
    pub fn addPage(d: *Document, name: []const u8) PageError!usize {
        try d.listPages();
        const owned = try d.pageNameFor(name, null);
        errdefer d.gpa.free(owned);
        try d.pages.append(d.gpa, .{
            .id = d.next_page_id,
            .name = owned,
            .parked = .{ .width = d.width, .height = d.height, .background = d.background },
        });
        d.next_page_id += 1;
        d.revision += 1;
        return d.pages.items.len - 1;
    }

    /// Renames page `i`. Not an undo step; it counts as a change.
    pub fn renamePage(d: *Document, i: usize, name: []const u8) PageError!void {
        if (std.mem.eql(u8, d.pageName(i), std.mem.trim(u8, name, " "))) return;
        try d.listPages();
        const owned = try d.pageNameFor(name, i);
        d.gpa.free(d.pages.items[i].name);
        d.pages.items[i].name = owned;
        d.revision += 1;
    }

    /// Removes page `i` with everything on it; the page before it shows
    /// when it was shown. Not an undo step; it counts as a change.
    pub fn removePage(d: *Document, i: usize) PageError!void {
        if (d.pageCount() < 2) return error.LastPage;
        if (i == d.page) d.showPage(if (i > 0) i - 1 else 1);
        var p = d.pages.orderedRemove(i);
        p.parked.deinit(d.gpa);
        d.gpa.free(p.name);
        if (d.page > i) d.page -= 1;
        d.revision += 1;
    }

    /// Moves page `from` to index `to`. Not an undo step; it counts as a
    /// change.
    pub fn movePage(d: *Document, from: usize, to: usize) void {
        if (from == to or d.pages.items.len < 2) return;
        const id = d.pages.items[d.page].id;
        const p = d.pages.orderedRemove(from);
        d.pages.insertAssumeCapacity(@min(to, d.pages.items.len), p);
        d.page = d.pageIndex(id).?;
        d.revision += 1;
    }

    /// Shows page `i`: its canvas becomes the document's, with its own
    /// selection and undo history, and the shown page's waits as it is.
    /// Ends an open edit.
    pub fn showPage(d: *Document, i: usize) void {
        d.editing = false;
        if (i == d.page) return;
        const was = &d.pages.items[d.page].parked;
        const next = &d.pages.items[i].parked;
        inline for (@typeInfo(Canvas).@"struct".field_names) |f| {
            @field(was, f) = @field(d, f);
            @field(d, f) = @field(next, f);
        }
        next.* = .{};
        d.page = i;
    }

    /// The document's copy of `data`, made on first use.
    fn intern(d: *Document, data: []const u8) Allocator.Error![]const u8 {
        if (data.len == 0) return "";
        const gop = try d.interned.getOrPut(d.gpa, data);
        if (!gop.found_existing) {
            gop.key_ptr.* = d.gpa.dupe(u8, data) catch |e| {
                d.interned.removeByPtr(gop.key_ptr);
                return e;
            };
        }
        return gop.key_ptr.*;
    }

    // ---- lookup ----------------------------------------------------------

    pub fn indexOf(d: *const Document, id: Id) ?usize {
        for (d.shapes.items, 0..) |s, i| if (s.id == id) return i;
        return null;
    }

    /// The pointer is valid until the next call that adds, removes or
    /// reorders shapes, or undo/redo.
    pub fn find(d: *Document, id: Id) ?*Shape {
        const i = d.indexOf(id) orelse return null;
        return &d.shapes.items[i];
    }

    /// Topmost shown, unlocked shape under the point.
    pub fn hitTest(d: *const Document, x: f32, y: f32) ?Id {
        var i = d.shapes.items.len;
        while (i > 0) {
            i -= 1;
            const s = d.shapes.items[i];
            if (s.visible and !s.locked and s.contains(x, y) and d.shownIndex(i)) return s.id;
        }
        return null;
    }

    /// Where a shape shows when frames above it clip (`Shape.clip`): their
    /// bounds intersected, rounded with the corner radius of the frame that
    /// gives the whole area, if one does.
    pub const Clip = struct {
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        radius: f32 = 0,
    };

    /// Each shape's clip, in paint order; null for shapes no frame clips.
    /// The caller owns the slice.
    pub fn clips(d: *const Document, a: Allocator) Allocator.Error![]?Clip {
        const n = d.shapes.items.len;
        var at: std.AutoHashMapUnmanaged(Id, u32) = .empty;
        defer at.deinit(a);
        try at.ensureTotalCapacity(a, @intCast(n));
        for (d.shapes.items, 0..) |s, i| at.putAssumeCapacity(s.id, @intCast(i));
        const out = try a.alloc(?Clip, n);
        errdefer a.free(out);
        const done = try a.alloc(bool, n);
        defer a.free(done);
        @memset(done, false);
        for (0..n) |i| _ = d.clipAt(&at, out, done, i);
        return out;
    }

    fn clipAt(d: *const Document, at: *const std.AutoHashMapUnmanaged(Id, u32), out: []?Clip, done: []bool, i: usize) ?Clip {
        if (done[i]) return out[i];
        // Set first, so a cycle of parents ends here.
        done[i] = true;
        out[i] = null;
        const pi = at.get(d.shapes.items[i].parent orelse return null) orelse return null;
        const p = d.shapes.items[pi];
        var c = d.clipAt(at, out, done, pi);
        if (p.kind == .rect and p.clip) {
            const own: Clip = .{ .x = p.x, .y = p.y, .w = p.w, .h = p.h, .radius = std.math.clamp(p.corner_radius, 0, @min(p.w, p.h) / 2) };
            c = if (c) |outer| intersect(outer, own) else own;
        }
        out[i] = c;
        return c;
    }

    /// Whether each shape shows, in paint order: it is visible and so is
    /// every frame it sits in, so hiding a frame hides what is in it. The
    /// caller owns the slice.
    pub fn shown(d: *const Document, a: Allocator) Allocator.Error![]bool {
        const n = d.shapes.items.len;
        var at: std.AutoHashMapUnmanaged(Id, u32) = .empty;
        defer at.deinit(a);
        try at.ensureTotalCapacity(a, @intCast(n));
        for (d.shapes.items, 0..) |s, i| at.putAssumeCapacity(s.id, @intCast(i));
        const out = try a.alloc(bool, n);
        errdefer a.free(out);
        const done = try a.alloc(bool, n);
        defer a.free(done);
        @memset(done, false);
        for (0..n) |i| _ = d.shownAt(&at, out, done, i);
        return out;
    }

    fn shownAt(d: *const Document, at: *const std.AutoHashMapUnmanaged(Id, u32), out: []bool, done: []bool, i: usize) bool {
        if (done[i]) return out[i];
        // Set first, so a cycle of parents ends here.
        done[i] = true;
        const s = d.shapes.items[i];
        out[i] = s.visible;
        if (!s.visible) return false;
        const pi = at.get(s.parent orelse return true) orelse return true;
        out[i] = d.shownAt(at, out, done, pi);
        return out[i];
    }

    /// The inline mark `name` that text shape `text` leaves room for with
    /// `{{name}}`: a layer with `inline` in the same frame.
    pub fn inlineMark(d: *const Document, text: Shape, name: []const u8) ?*const Shape {
        for (d.shapes.items) |*m| {
            if (m.@"inline" and m.kind != .text and std.meta.eql(m.parent, text.parent) and std.mem.eql(u8, m.name, name)) return m;
        }
        return null;
    }

    /// Whether the shape at `i` shows (`shown`), for one shape.
    pub fn shownIndex(d: *const Document, i: usize) bool {
        var s = d.shapes.items[i];
        var steps: usize = 0;
        while (s.visible) : (steps += 1) {
            const p = s.parent orelse return true;
            // A cycle of parents ends here.
            if (steps > d.shapes.items.len) return true;
            s = d.shapes.items[d.indexOf(p) orelse return true];
        }
        return false;
    }

    fn intersect(a: Clip, b: Clip) Clip {
        const x0 = @max(a.x, b.x);
        const y0 = @max(a.y, b.y);
        const x1 = @max(x0, @min(a.x + a.w, b.x + b.w));
        const y1 = @max(y0, @min(a.y + a.h, b.y + b.h));
        const r: Clip = .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
        const same = struct {
            fn f(p: Clip, q: Clip) bool {
                return p.x == q.x and p.y == q.y and p.w == q.w and p.h == q.h;
            }
        }.f;
        var out = r;
        out.radius = if (same(r, b)) b.radius else if (same(r, a)) a.radius else 0;
        return out;
    }

    // ---- selection (not recorded in undo) --------------------------------

    pub fn isSelected(d: *const Document, id: Id) bool {
        return std.mem.findScalar(Id, d.selection.items, id) != null;
    }

    /// Replaces the selection with `id`.
    pub fn select(d: *Document, id: Id) Allocator.Error!void {
        d.selection.clearRetainingCapacity();
        try d.selection.append(d.gpa, id);
    }

    pub fn addToSelection(d: *Document, id: Id) Allocator.Error!void {
        if (!d.isSelected(id)) try d.selection.append(d.gpa, id);
    }

    pub fn toggleSelected(d: *Document, id: Id) Allocator.Error!void {
        if (std.mem.findScalar(Id, d.selection.items, id)) |i| {
            _ = d.selection.orderedRemove(i);
        } else try d.selection.append(d.gpa, id);
    }

    /// Selects every shown, unlocked shape, bottom to top.
    pub fn selectAll(d: *Document) Allocator.Error!void {
        d.selection.clearRetainingCapacity();
        const shows = try d.shown(d.gpa);
        defer d.gpa.free(shows);
        for (d.shapes.items, shows) |s, show| {
            if (show and !s.locked) try d.selection.append(d.gpa, s.id);
        }
    }

    pub fn clearSelection(d: *Document) void {
        d.selection.clearRetainingCapacity();
    }

    /// The most recently selected shape, if any.
    pub fn primarySelected(d: *Document) ?*Shape {
        const items = d.selection.items;
        if (items.len == 0) return null;
        return d.find(items[items.len - 1]);
    }

    // ---- undo / redo -----------------------------------------------------

    fn snapshot(d: *const Document) Allocator.Error!Snapshot {
        var shapes: std.ArrayList(Shape) = try .initCapacity(d.gpa, d.shapes.items.len);
        errdefer freeShapes(d.gpa, &shapes);
        for (d.shapes.items) |s| shapes.appendAssumeCapacity(try s.clone(d.gpa));
        var selection = try d.selection.clone(d.gpa);
        errdefer selection.deinit(d.gpa);
        var picks = try d.picks.clone(d.gpa);
        errdefer picks.deinit(d.gpa);
        const threads = try cloneThreadMap(d.gpa, &d.threads);
        return .{ .width = d.width, .height = d.height, .background = d.background, .shapes = shapes, .selection = selection, .picks = picks, .threads = threads, .next_id = d.next_id };
    }

    /// Takes ownership of `s`.
    fn restore(d: *Document, s: Snapshot) void {
        freeShapes(d.gpa, &d.shapes);
        d.selection.deinit(d.gpa);
        d.picks.deinit(d.gpa);
        d.picks = s.picks;
        freeThreadMap(d.gpa, &d.threads);
        d.threads = s.threads;
        d.width = s.width;
        d.height = s.height;
        d.background = s.background;
        d.shapes = s.shapes;
        d.selection = s.selection;
        d.next_id = s.next_id;
    }

    fn clearStack(gpa: Allocator, stack: *std.ArrayList(Snapshot)) void {
        for (stack.items) |*s| s.deinit(gpa);
        stack.clearRetainingCapacity();
    }

    /// Pushes the current state as one undo step and clears redo.
    pub fn checkpoint(d: *Document) Allocator.Error!void {
        var s = try d.snapshot();
        errdefer s.deinit(d.gpa);
        try d.undo_stack.append(d.gpa, s);
        clearStack(d.gpa, &d.redo_stack);
        if (d.undo_stack.items.len > max_history) {
            var oldest = d.undo_stack.orderedRemove(0);
            oldest.deinit(d.gpa);
        }
    }

    /// Called by every mutating method before it changes anything.
    fn record(d: *Document) Allocator.Error!void {
        if (!d.editing) try d.checkpoint();
        d.revision += 1;
    }

    /// Starts one undo step that spans many changes: a drag, a slider move,
    /// a typing burst. Nested calls are ignored.
    pub fn beginEdit(d: *Document) Allocator.Error!void {
        if (d.editing) return;
        try d.checkpoint();
        d.editing = true;
        d.revision += 1;
    }

    pub fn endEdit(d: *Document) void {
        d.editing = false;
    }

    /// Restores the last checkpoint and drops it without creating a redo
    /// step, for cancelling a gesture. Also ends an open edit.
    pub fn revertToCheckpoint(d: *Document) bool {
        d.editing = false;
        const s = d.undo_stack.pop() orelse return false;
        d.restore(s);
        d.revision += 1;
        return true;
    }

    /// One undo step that may still be abandoned, such as a batch of edits
    /// from a tool that fails halfway. Unlike `beginEdit`, it keeps the redo
    /// steps until it is committed.
    pub const Transaction = struct {
        redo: std.ArrayList(Snapshot),
        revision: u64,
    };

    /// Opens a transaction; no edit may be open. Every method called until
    /// `commit` or `abort` joins its one undo step. Direct field writes
    /// must add 1 to `revision` themselves.
    pub fn begin(d: *Document) Allocator.Error!Transaction {
        std.debug.assert(!d.editing);
        const t: Transaction = .{ .redo = d.redo_stack, .revision = d.revision };
        d.redo_stack = .empty;
        d.beginEdit() catch |err| {
            d.redo_stack = t.redo;
            return err;
        };
        return t;
    }

    /// Keeps the transaction as one undo step and returns true when it
    /// changed anything; otherwise aborts it and returns false.
    pub fn commit(d: *Document, t: *Transaction) bool {
        d.endEdit();
        if (d.revision == t.revision + 1) {
            d.abort(t);
            return false;
        }
        clearStack(d.gpa, &t.redo);
        t.redo.deinit(d.gpa);
        return true;
    }

    /// Restores the document, its redo steps and `revision` as they were
    /// before `begin`. (When history was full, `begin` dropped the oldest
    /// undo step, and that stays dropped.)
    pub fn abort(d: *Document, t: *Transaction) void {
        _ = d.revertToCheckpoint();
        clearStack(d.gpa, &d.redo_stack);
        d.redo_stack.deinit(d.gpa);
        d.redo_stack = t.redo;
        d.revision = t.revision;
    }

    pub fn canUndo(d: *const Document) bool {
        return d.undo_stack.items.len > 0;
    }

    pub fn canRedo(d: *const Document) bool {
        return d.redo_stack.items.len > 0;
    }

    pub fn undo(d: *Document) Allocator.Error!bool {
        return d.step(&d.undo_stack, &d.redo_stack);
    }

    pub fn redo(d: *Document) Allocator.Error!bool {
        return d.step(&d.redo_stack, &d.undo_stack);
    }

    fn step(d: *Document, from: *std.ArrayList(Snapshot), to: *std.ArrayList(Snapshot)) Allocator.Error!bool {
        d.editing = false;
        if (from.items.len == 0) return false;
        try to.ensureUnusedCapacity(d.gpa, 1);
        const current = try d.snapshot();
        to.appendAssumeCapacity(current);
        // Undo and redo never hand out an id again: saved files and
        // editing tools keep shapes by id, so an undone shape's id must
        // not name a new one. (An abandoned edit may reuse its ids.)
        const next_id = d.next_id;
        d.restore(from.pop().?);
        d.next_id = @max(d.next_id, next_id);
        d.revision += 1;
        return true;
    }

    /// Drops all undo and redo steps, for example after loading a file.
    pub fn clearHistory(d: *Document) void {
        d.editing = false;
        clearStack(d.gpa, &d.undo_stack);
        clearStack(d.gpa, &d.redo_stack);
    }

    // ---- editing ---------------------------------------------------------

    /// Adds a shape with the default style for its kind on top, selects it
    /// and returns its id. Text gets the string "Text".
    pub fn addShape(d: *Document, kind: Kind, x: f32, y: f32, w: f32, h: f32) Allocator.Error!Id {
        var shape: Shape = .{ .id = 0, .kind = kind, .name = "", .x = x, .y = y, .w = w, .h = h };
        switch (kind) {
            .rect => {
                shape.fill = Color.hex(0xD9D4CC);
                shape.corner_radius = 8;
            },
            .ellipse => shape.fill = Color.hex(0xFF6B4A),
            .text => {
                shape.fill = Color.hex(0x1F1B16);
                shape.text = "Text";
                shape.font_size = 24;
            },
            // A diamond.
            .vector => {
                shape.fill = Color.hex(0x2D4A3E);
                shape.path = "M0.5 0L1 0.5L0.5 1L0 0.5Z";
            },
        }
        const id = try d.insert(shape);
        try d.select(id);
        return id;
    }

    /// Adds a copy of `template` on top. Strings are copied. An `id` of 0
    /// gets a fresh id; any other id is kept (for loading files) and
    /// `next_id` moves past it. An empty name becomes "Rectangle 3" etc.
    pub fn insert(d: *Document, template: Shape) Allocator.Error!Id {
        try d.record();
        var shape = template;
        if (shape.id == 0) {
            shape.id = d.next_id;
        }
        d.next_id = @max(d.next_id, shape.id + 1);
        var name_buf: [32]u8 = undefined;
        if (shape.name.len == 0) shape.name = defaultName(&name_buf, shape.kind, shape.id);
        shape.image = try d.intern(shape.image);
        shape = try shape.clone(d.gpa);
        errdefer shape.deinit(d.gpa);
        try d.shapes.append(d.gpa, shape);
        return shape.id;
    }

    fn defaultName(buf: []u8, kind: Kind, id: Id) []const u8 {
        const label = switch (kind) {
            .rect => "Rectangle",
            .ellipse => "Ellipse",
            .text => "Text",
            .vector => "Vector",
        };
        return std.mem.print(buf, "{s} {d}", .{ label, id }) catch label;
    }

    /// Records an undo step and returns the shape for direct field writes,
    /// such as `(try doc.edit(id)).fill = c`. Use setName / setText for
    /// strings.
    pub fn edit(d: *Document, id: Id) Error!*Shape {
        if (d.indexOf(id) == null) return error.UnknownShape;
        try d.record();
        return d.find(id).?;
    }

    /// Replaces every field of shape `id` with `template`'s, keeping its id
    /// and parent. Strings are copied.
    pub fn replace(d: *Document, id: Id, template: Shape) Error!void {
        if (d.indexOf(id) == null) return error.UnknownShape;
        var s = template;
        s.image = try d.intern(s.image);
        s = try s.clone(d.gpa);
        errdefer s.deinit(d.gpa);
        try d.record();
        const slot = d.find(id).?;
        s.id = id;
        s.parent = slot.parent;
        slot.deinit(d.gpa);
        slot.* = s;
    }

    pub fn setName(d: *Document, id: Id, name: []const u8) Error!void {
        try d.setString(id, name, .name);
    }

    pub fn setText(d: *Document, id: Id, text: []const u8) Error!void {
        try d.setString(id, text, .text);
    }

    pub fn setFontFamily(d: *Document, id: Id, family: []const u8) Error!void {
        try d.setString(id, family, .font_family);
    }

    pub fn setPath(d: *Document, id: Id, path_data: []const u8) Error!void {
        try d.setString(id, path_data, .path);
    }

    pub fn setImage(d: *Document, id: Id, data: []const u8) Error!void {
        if (d.indexOf(id) == null) return error.UnknownShape;
        const kept = try d.intern(data);
        try d.record();
        d.find(id).?.image = kept;
    }

    /// The comment threads on layer `id`, oldest first; empty for none.
    /// Valid until the next change, undo or redo.
    pub fn threadsOf(d: *const Document, id: Id) []const Thread {
        return d.threads.get(id) orelse &.{};
    }

    /// Replaces the threads of layer `id`, or of the artboard, with copies of
    /// `list`, as one undo step.
    pub fn setThreads(d: *Document, id: Id, list: []const Thread) Error!void {
        if (id != artboard and d.indexOf(id) == null) return error.UnknownShape;
        const copy = try Thread.cloneList(d.gpa, list);
        errdefer Thread.freeList(d.gpa, copy);
        try d.threads.ensureUnusedCapacity(d.gpa, 1);
        try d.record();
        if (d.threads.fetchRemove(id)) |old| Thread.freeList(d.gpa, old.value);
        if (copy.len == 0) {
            d.gpa.free(copy);
        } else d.threads.putAssumeCapacity(id, copy);
    }

    /// Picks `token`, such as "colors.accent", for `property` of layer `id`
    /// or of the artboard, as one undo step. It counts while the property
    /// has the token's value, which the caller sets.
    pub fn pickToken(d: *Document, id: Id, property: []const u8, token: []const u8) Error!void {
        if (id != artboard and d.indexOf(id) == null) return error.UnknownShape;
        const pick: TokenPick = .{ .id = id, .property = try d.intern(property), .token = try d.intern(token) };
        try d.picks.ensureUnusedCapacity(d.gpa, 1);
        try d.record();
        for (d.picks.items) |*p| if (p.id == id and std.mem.eql(u8, p.property, property)) {
            p.* = pick;
            return;
        };
        d.picks.appendAssumeCapacity(pick);
    }

    fn setString(d: *Document, id: Id, value: []const u8, comptime field: enum { name, text, font_family, path }) Error!void {
        if (d.indexOf(id) == null) return error.UnknownShape;
        const copy = try d.gpa.dupe(u8, value);
        errdefer d.gpa.free(copy);
        try d.record();
        const s = d.find(id).?;
        const slot = &@field(s, @tagName(field));
        d.gpa.free(slot.*);
        slot.* = copy;
    }

    /// Whether `ancestor` is the parent of `id`, or its parent's parent, etc.
    pub fn isDescendant(d: *const Document, id: Id, ancestor: Id) bool {
        var cur = d.parentOf(id);
        var depth: usize = 0;
        while (cur) |p| : (depth += 1) {
            if (p == ancestor) return true;
            if (depth > d.shapes.items.len) return false; // cycle guard
            cur = d.parentOf(p);
        }
        return false;
    }

    fn parentOf(d: *const Document, id: Id) ?Id {
        const i = d.indexOf(id) orelse return null;
        return d.shapes.items[i].parent;
    }

    /// Whether `id` or one of its ancestors is selected.
    fn underSelection(d: *const Document, id: Id) bool {
        for (d.selection.items) |sel| {
            if (sel == id or d.isDescendant(id, sel)) return true;
        }
        return false;
    }

    /// Moves a shape and all its descendants by (dx, dy). One undo step,
    /// or part of the open edit.
    pub fn moveBy(d: *Document, id: Id, dx: f32, dy: f32) Error!void {
        if (d.indexOf(id) == null) return error.UnknownShape;
        if (dx == 0 and dy == 0) return;
        try d.record();
        for (d.shapes.items) |*s| {
            if (s.id == id or d.isDescendant(s.id, id)) {
                s.x += dx;
                s.y += dy;
            }
        }
    }

    /// Moves a shape's top-left corner to (x, y), carrying its descendants,
    /// as the inspector's X and Y fields need.
    pub fn moveTo(d: *Document, id: Id, x: f32, y: f32) Error!void {
        const i = d.indexOf(id) orelse return error.UnknownShape;
        const s = d.shapes.items[i];
        try d.moveBy(id, x - s.x, y - s.y);
    }

    /// Moves every selected shape and its descendants by (dx, dy), each one
    /// once even when a shape and its parent are both selected. For drags
    /// and nudges; call it inside beginEdit/endEdit to join the gesture.
    pub fn moveSelectionBy(d: *Document, dx: f32, dy: f32) Allocator.Error!void {
        if (d.selection.items.len == 0 or (dx == 0 and dy == 0)) return;
        try d.record();
        for (d.shapes.items) |*s| {
            if (d.underSelection(s.id)) {
                s.x += dx;
                s.y += dy;
            }
        }
    }

    /// Children of removed shapes move up to the nearest surviving
    /// ancestor, keeping their place on the artboard.
    fn adoptOrphans(d: *Document, removed: []const Id) void {
        for (d.shapes.items) |*s| {
            while (s.parent) |p| {
                if (std.mem.findScalar(Id, removed, p) == null) break;
                s.parent = d.parentOf(p);
            }
        }
    }

    /// Removes one shape. Its children stay and join its parent.
    pub fn remove(d: *Document, id: Id) Error!void {
        const i = d.indexOf(id) orelse return error.UnknownShape;
        try d.record();
        d.adoptOrphans(&.{id});
        d.shapes.orderedRemove(i).deinit(d.gpa);
        d.dropThreads(id);
        if (std.mem.findScalar(Id, d.selection.items, id)) |j| _ = d.selection.orderedRemove(j);
    }

    /// Removes every selected shape as one undo step. Children that are
    /// not selected stay and join the nearest surviving ancestor.
    pub fn deleteSelection(d: *Document) Allocator.Error!void {
        if (d.selection.items.len == 0) return;
        try d.record();
        d.adoptOrphans(d.selection.items);
        var i: usize = 0;
        while (i < d.shapes.items.len) {
            if (d.isSelected(d.shapes.items[i].id)) {
                d.dropThreads(d.shapes.items[i].id);
                d.shapes.orderedRemove(i).deinit(d.gpa);
            } else i += 1;
        }
        d.selection.clearRetainingCapacity();
    }

    /// A removed layer's threads go with it; undo brings both back.
    fn dropThreads(d: *Document, id: Id) void {
        if (d.threads.fetchRemove(id)) |old| Thread.freeList(d.gpa, old.value);
    }

    /// Copies every selected shape with all its descendants, offset by 16
    /// units, and selects the copies of the selected shapes. Each copied
    /// group goes directly above the topmost layer of its original, in the
    /// same order, so a frame's copy keeps its contents together. Copied
    /// descendants belong to their parent's copy. One undo step.
    pub fn duplicateSelection(d: *Document) Allocator.Error!void {
        if (d.selection.items.len == 0) return;
        try d.record();
        // Top shapes of the copied groups, in paint order.
        var roots: std.ArrayList(Id) = .empty;
        defer roots.deinit(d.gpa);
        for (d.shapes.items) |sh| {
            if (!d.underSelection(sh.id)) continue;
            if (sh.parent) |p| if (d.underSelection(p) and d.indexOf(p) != null) continue;
            try roots.append(d.gpa, sh.id);
        }
        var selected: std.ArrayList(Id) = .empty;
        defer selected.deinit(d.gpa);
        var group: std.ArrayList(Shape) = .empty;
        defer group.deinit(d.gpa);
        var sources: std.ArrayList(Id) = .empty;
        defer sources.deinit(d.gpa);
        for (roots.items) |root| {
            group.clearRetainingCapacity();
            sources.clearRetainingCapacity();
            errdefer for (group.items) |c| c.deinit(d.gpa);
            var last: usize = 0;
            for (d.shapes.items, 0..) |sh, i| {
                if (sh.id != root and !d.isDescendant(sh.id, root)) continue;
                try group.ensureUnusedCapacity(d.gpa, 1);
                try sources.append(d.gpa, sh.id);
                var copy = try sh.clone(d.gpa);
                copy.id = d.next_id + @as(Id, @intCast(group.items.len));
                copy.x += 16;
                copy.y += 16;
                group.appendAssumeCapacity(copy);
                last = i;
            }
            for (group.items) |*c| {
                const p = c.parent orelse continue;
                if (std.mem.findScalar(Id, sources.items, p)) |k| c.parent = group.items[k].id;
            }
            try selected.ensureUnusedCapacity(d.gpa, group.items.len);
            try d.shapes.insertSlice(d.gpa, last + 1, group.items);
            d.next_id += @intCast(group.items.len);
            for (sources.items, group.items) |src, c| {
                if (d.isSelected(src)) selected.appendAssumeCapacity(c.id);
            }
            group.clearRetainingCapacity(); // now owned by the document
        }
        d.selection.clearRetainingCapacity();
        try d.selection.appendSlice(d.gpa, selected.items);
    }

    /// Moves a shape to `index` in paint order (clamped; 0 = bottom).
    pub fn moveToIndex(d: *Document, id: Id, index: usize) Error!void {
        const from = d.indexOf(id) orelse return error.UnknownShape;
        const to = @min(index, d.shapes.items.len - 1);
        if (from == to) return;
        try d.record();
        const s = d.shapes.orderedRemove(from);
        d.shapes.insertAssumeCapacity(to, s);
    }

    /// Puts layer `id` directly above or below the layer at paint index
    /// `target`, as a layer list shows them: a drop in the list.
    pub fn moveLayer(d: *Document, id: Id, target: usize, above: bool) Error!void {
        const from = d.indexOf(id) orelse return error.UnknownShape;
        if (from == target or target >= d.shapes.items.len) return;
        const to: usize = if (above)
            (if (from < target) target else target + 1)
        else
            (if (from < target) target - 1 else target);
        try d.moveToIndex(id, to);
    }

    /// Moves every selected layer one step (or all the way) up or down as one
    /// undo step, keeping their order among themselves: a selected layer
    /// stops below another selected one instead of jumping over it.
    pub fn arrangeSelection(d: *Document, how: Arrange) Allocator.Error!void {
        const len = d.shapes.items.len;
        if (len == 0 or d.selection.items.len == 0) return;
        var ids: std.ArrayList(Id) = .empty;
        defer ids.deinit(d.gpa);
        for (d.shapes.items) |s| if (d.isSelected(s.id)) try ids.append(d.gpa, s.id);
        const owns = !d.editing;
        if (owns) try d.beginEdit();
        defer if (owns) d.endEdit();
        const up = how == .forward or how == .front;
        var bound: usize = if (up) len else 0; // the first index the next layer may not pass
        var k: usize = 0;
        while (k < ids.items.len) : (k += 1) {
            const id = ids.items[if (up) ids.items.len - 1 - k else k];
            const i = d.indexOf(id).?;
            const to: usize = switch (how) {
                .forward => @min(i + 1, bound - 1),
                .front => bound - 1,
                .backward => @max(i -| 1, bound),
                .back => bound,
            };
            const dest = if (up) @max(to, i) else @min(to, i);
            if (dest != i) d.moveToIndex(id, dest) catch |e| switch (e) {
                error.UnknownShape => unreachable,
                error.OutOfMemory => return error.OutOfMemory,
            };
            bound = if (up) dest else dest + 1;
        }
    }

    /// Selects the layers from the primary selection to `id` in paint order,
    /// with `id` as the new primary: a shift-click in a layer list. Without a
    /// selection it selects just `id`.
    pub fn selectRange(d: *Document, id: Id) Error!void {
        const to = d.indexOf(id) orelse return error.UnknownShape;
        const primary = d.primarySelected() orelse return d.select(id);
        const from = d.indexOf(primary.id).?;
        const lo = @min(from, to);
        const hi = @max(from, to);
        d.clearSelection();
        for (d.shapes.items[lo .. hi + 1]) |s| if (s.id != id) try d.addToSelection(s.id);
        try d.addToSelection(id);
    }

    pub fn arrange(d: *Document, id: Id, how: Arrange) Error!void {
        const i = d.indexOf(id) orelse return error.UnknownShape;
        const last = d.shapes.items.len - 1;
        const to: usize = switch (how) {
            .forward => @min(i + 1, last),
            .backward => i -| 1,
            .front => last,
            .back => 0,
        };
        try d.moveToIndex(id, to);
    }

    // ---- example ---------------------------------------------------------

    /// A small poster that shows every shape kind and style, with empty
    /// history and nothing selected.
    pub fn example(gpa: Allocator) Allocator.Error!Document {
        var d = init(gpa);
        errdefer d.deinit();
        d.background = Color.hex(0xF5F1EA);

        const ink = Color.hex(0x1F1B16);
        const coral = Color.hex(0xFF6B4A);
        const items = [_]Shape{
            .{ .id = 0, .kind = .rect, .name = "Card", .x = 80, .y = 80, .w = 1120, .h = 640, .fill = Color.hex(0xFFFFFF), .stroke = Color.hex(0xE4DED3), .stroke_width = 1, .corner_radius = 32 },
            .{ .id = 0, .kind = .ellipse, .name = "Halo", .x = 700, .y = 120, .w = 440, .h = 440, .stroke = coral, .stroke_width = 2, .opacity = 0.4 },
            .{ .id = 0, .kind = .ellipse, .name = "Sun", .x = 760, .y = 180, .w = 320, .h = 320, .fill = coral },
            .{ .id = 0, .kind = .rect, .name = "Hill", .x = 700, .y = 420, .w = 440, .h = 220, .fill = Color.hex(0x2D4A3E), .corner_radius = 24 },
            .{ .id = 0, .kind = .ellipse, .name = "Moon", .x = 1060, .y = 150, .w = 56, .h = 56, .fill = Color.hex(0xF2C14E) },
            .{ .id = 0, .kind = .text, .name = "Eyebrow", .x = 160, .y = 200, .w = 480, .h = 24, .fill = coral, .text = "KANN WAS · DESIGN STUDIO", .font_size = 16 },
            .{ .id = 0, .kind = .text, .name = "Title", .x = 160, .y = 240, .w = 520, .h = 84, .fill = ink, .text = "Design anything.", .font_size = 64 },
            .{ .id = 0, .kind = .text, .name = "Body", .x = 160, .y = 344, .w = 500, .h = 64, .fill = Color.hex(0x6B645A), .text = "Draw shapes, set type, then move,\nrestyle and reorder every layer.", .font_size = 20 },
            .{ .id = 0, .kind = .rect, .name = "Button", .x = 160, .y = 460, .w = 220, .h = 64, .fill = ink, .corner_radius = 32 },
            .{ .id = 0, .kind = .text, .name = "Button label", .x = 160, .y = 480, .w = 220, .h = 24, .fill = Color.hex(0xFFFFFF), .text = "Start editing", .font_size = 20, .text_align = .center },
            .{ .id = 0, .kind = .text, .name = "Footnote", .x = 160, .y = 640, .w = 400, .h = 20, .fill = Color.hex(0xA39B8F), .text = "Made with Zig and NanoUI", .font_size = 14 },
        };
        for (items) |s| _ = try d.insert(s);
        d.clearHistory();
        d.revision = 0;
        return d;
    }
};

// ---- tests ---------------------------------------------------------------

const testing = std.testing;

test "example builds without leaks and has no history" {
    var d = try Document.example(testing.allocator);
    defer d.deinit();
    try testing.expect(d.shapes.items.len > 8);
    try testing.expect(!d.canUndo());
    try testing.expectEqualStrings("Card", d.shapes.items[0].name);
    try testing.expectEqual(@as(Id, 1), d.shapes.items[0].id);
}

test "addShape selects, names and undoes" {
    var d = Document.init(testing.allocator);
    defer d.deinit();
    const a = try d.addShape(.rect, 10, 10, 50, 40);
    const t = try d.addShape(.text, 0, 0, 100, 30);
    try testing.expectEqualStrings("Rectangle 1", d.find(a).?.name);
    try testing.expectEqualStrings("Text", d.find(t).?.text);
    try testing.expect(d.isSelected(t) and !d.isSelected(a));

    try testing.expect(try d.undo());
    try testing.expect(d.find(t) == null);
    try testing.expect(d.find(a) != null);
    try testing.expect(try d.redo());
    try testing.expectEqualStrings("Text", d.find(t).?.text);
    try testing.expect(!try d.redo());
}

test "new ids never reuse undone ids' successors incorrectly" {
    var d = Document.init(testing.allocator);
    defer d.deinit();
    _ = try d.addShape(.rect, 0, 0, 1, 1);
    const b = try d.addShape(.rect, 0, 0, 1, 1);
    try d.remove(b);
    const c = try d.addShape(.ellipse, 0, 0, 1, 1);
    try testing.expect(c != b);
}

test "insert keeps explicit ids and advances next_id" {
    var d = Document.init(testing.allocator);
    defer d.deinit();
    _ = try d.insert(.{ .id = 7, .kind = .rect, .name = "Kept", .x = 0, .y = 0, .w = 1, .h = 1 });
    const n = try d.addShape(.rect, 0, 0, 1, 1);
    try testing.expectEqual(@as(Id, 8), n);
    try testing.expectEqualStrings("Kept", d.find(7).?.name);
}

test "setText and setName are undoable and do not leak" {
    var d = Document.init(testing.allocator);
    defer d.deinit();
    const t = try d.addShape(.text, 0, 0, 100, 30);
    try d.setText(t, "Hello");
    try d.setName(t, "Greeting");
    try testing.expectEqualStrings("Hello", d.find(t).?.text);
    _ = try d.undo();
    try testing.expectEqualStrings("Text 1", d.find(t).?.name);
    _ = try d.undo();
    try testing.expectEqualStrings("Text", d.find(t).?.text);
    try testing.expectError(error.UnknownShape, d.setText(99, "x"));
}

test "beginEdit groups many changes into one undo step" {
    var d = Document.init(testing.allocator);
    defer d.deinit();
    const a = try d.addShape(.rect, 0, 0, 10, 10);
    try d.beginEdit();
    for (0..5) |_| d.find(a).?.x += 3;
    (try d.edit(a)).fill = Color.hex(0x000000);
    try d.setText(a, "ignored for rects but harmless");
    d.endEdit();
    try testing.expectEqual(@as(f32, 15), d.find(a).?.x);
    try testing.expectEqual(@as(usize, 2), d.undo_stack.items.len);
    _ = try d.undo();
    try testing.expectEqual(@as(f32, 0), d.find(a).?.x);
    try testing.expectEqual(@as(u8, 0xD9), d.find(a).?.fill.?.r);
}

test "revertToCheckpoint cancels a gesture without a redo step" {
    var d = Document.init(testing.allocator);
    defer d.deinit();
    try d.beginEdit();
    const a = try d.addShape(.ellipse, 0, 0, 10, 10);
    d.find(a).?.w = 99;
    try testing.expect(d.revertToCheckpoint());
    try testing.expectEqual(@as(usize, 0), d.shapes.items.len);
    try testing.expect(!d.canRedo() and !d.canUndo() and !d.editing);
}

test "a new change clears redo" {
    var d = Document.init(testing.allocator);
    defer d.deinit();
    _ = try d.addShape(.rect, 0, 0, 1, 1);
    _ = try d.undo();
    try testing.expect(d.canRedo());
    _ = try d.addShape(.rect, 0, 0, 1, 1);
    try testing.expect(!d.canRedo());
}

test "history is capped" {
    var d = Document.init(testing.allocator);
    defer d.deinit();
    const a = try d.addShape(.rect, 0, 0, 1, 1);
    for (0..Document.max_history + 20) |_| (try d.edit(a)).x += 1;
    try testing.expectEqual(@as(usize, Document.max_history), d.undo_stack.items.len);
}

fn order(d: *const Document) [4]Id {
    var out: [4]Id = undefined;
    for (d.shapes.items, 0..) |s, i| out[i] = s.id;
    return out;
}

test "arrange and moveToIndex reorder paint order" {
    var d = Document.init(testing.allocator);
    defer d.deinit();
    for (0..4) |_| _ = try d.addShape(.rect, 0, 0, 1, 1); // ids 1..4, 4 on top
    try d.arrange(1, .forward);
    try testing.expectEqual([4]Id{ 2, 1, 3, 4 }, order(&d));
    try d.arrange(1, .front);
    try testing.expectEqual([4]Id{ 2, 3, 4, 1 }, order(&d));
    try d.arrange(4, .back);
    try testing.expectEqual([4]Id{ 4, 2, 3, 1 }, order(&d));
    try d.arrange(4, .backward); // already at bottom: no change, no undo step
    const steps = d.undo_stack.items.len;
    try d.arrange(4, .backward);
    try testing.expectEqual(steps, d.undo_stack.items.len);
    try d.moveToIndex(1, 1);
    try testing.expectEqual([4]Id{ 4, 1, 2, 3 }, order(&d));
    _ = try d.undo();
    try testing.expectEqual([4]Id{ 4, 2, 3, 1 }, order(&d));
}

test "hitTest picks the topmost visible unlocked shape" {
    var d = Document.init(testing.allocator);
    defer d.deinit();
    const back = try d.addShape(.rect, 0, 0, 100, 100);
    const circle = try d.addShape(.ellipse, 0, 0, 100, 100);
    try testing.expectEqual(@as(?Id, circle), d.hitTest(50, 50));
    // Corner of the bounding box is outside the ellipse.
    try testing.expectEqual(@as(?Id, back), d.hitTest(5, 5));
    (try d.edit(circle)).visible = false;
    try testing.expectEqual(@as(?Id, back), d.hitTest(50, 50));
    (try d.edit(back)).locked = true;
    try testing.expectEqual(@as(?Id, null), d.hitTest(50, 50));
    try testing.expectEqual(@as(?Id, null), d.hitTest(150, 50));
}

test "revision tracks changes, undo and redo but not selection" {
    var d = Document.init(testing.allocator);
    defer d.deinit();
    const a = try d.addShape(.rect, 0, 0, 1, 1);
    const saved = d.revision;
    try d.select(a);
    try d.selectAll();
    try testing.expectEqual(saved, d.revision);
    (try d.edit(a)).x = 4;
    try testing.expect(d.revision != saved);
    const edited = d.revision;
    _ = try d.undo();
    try testing.expect(d.revision != edited and d.revision != saved);
    try d.beginEdit();
    d.find(a).?.y = 9;
    d.endEdit();
    try testing.expect(d.revision > edited);
}

fn frameWithChildren(d: *Document) !void {
    // 1 = frame, 2 = child of 1, 3 = grandchild via 2, 4 = top level.
    _ = try d.insert(.{ .id = 1, .kind = .rect, .name = "Frame", .x = 100, .y = 100, .w = 200, .h = 100 });
    _ = try d.insert(.{ .id = 2, .kind = .rect, .name = "Pill", .x = 120, .y = 130, .w = 80, .h = 30, .parent = 1 });
    _ = try d.insert(.{ .id = 3, .kind = .text, .name = "Label", .x = 130, .y = 135, .w = 60, .h = 20, .parent = 2 });
    _ = try d.insert(.{ .id = 4, .kind = .ellipse, .name = "Free", .x = 0, .y = 0, .w = 10, .h = 10 });
    d.clearHistory();
}

fn expectAt(d: *Document, id: Id, x: f32, y: f32) !void {
    try testing.expectEqual(x, d.find(id).?.x);
    try testing.expectEqual(y, d.find(id).?.y);
}

test "moving a parent carries every descendant once" {
    var d = Document.init(testing.allocator);
    defer d.deinit();
    try frameWithChildren(&d);
    try d.select(1);
    try d.addToSelection(3); // a selected descendant must not move twice
    try d.beginEdit();
    try d.moveSelectionBy(5, -2);
    try d.moveSelectionBy(5, -2);
    d.endEdit();
    try expectAt(&d, 1, 110, 96);
    try expectAt(&d, 2, 130, 126);
    try expectAt(&d, 3, 140, 131);
    try expectAt(&d, 4, 0, 0);
    try testing.expectEqual(@as(usize, 1), d.undo_stack.items.len);

    try d.moveTo(2, 200, 200); // inspector X/Y on a child moves its subtree only
    try expectAt(&d, 1, 110, 96);
    try expectAt(&d, 3, 210, 205);
    _ = try d.undo();
    _ = try d.undo();
    try expectAt(&d, 1, 100, 100);
    try expectAt(&d, 3, 130, 135);
    try testing.expectError(error.UnknownShape, d.moveBy(99, 1, 1));
}

test "deleting a frame keeps its children under the next ancestor" {
    var d = Document.init(testing.allocator);
    defer d.deinit();
    try frameWithChildren(&d);
    try d.remove(2);
    try testing.expectEqual(@as(?Id, 1), d.find(3).?.parent);
    try expectAt(&d, 3, 130, 135);
    _ = try d.undo();
    try testing.expectEqual(@as(?Id, 2), d.find(3).?.parent);

    try d.select(1);
    try d.addToSelection(2);
    try d.deleteSelection();
    try testing.expectEqual(@as(?Id, null), d.find(3).?.parent);
    try testing.expectEqual(@as(usize, 2), d.shapes.items.len);
}

test "duplicating a frame copies its contents as one group above it" {
    var d = Document.init(testing.allocator);
    defer d.deinit();
    try frameWithChildren(&d);
    try d.select(1); // the frame alone; its pill and label come along
    try d.duplicateSelection();
    try testing.expectEqual([5]Id{ 1, 2, 3, 5, 6 }, firstIds(5, &d));
    try testing.expectEqualSlices(Id, &.{5}, d.selection.items);
    try testing.expectEqual(@as(?Id, null), d.find(5).?.parent);
    try testing.expectEqual(@as(?Id, 5), d.find(6).?.parent);
    try testing.expectEqual(@as(?Id, 6), d.find(7).?.parent);
    try testing.expectEqualStrings("Label", d.find(7).?.name);
    try expectAt(&d, 7, 146, 151);
    try testing.expectEqual(@as(?Id, 2), d.find(3).?.parent); // originals untouched
    _ = try d.undo();
    try testing.expectEqual(@as(usize, 4), d.shapes.items.len);

    // Selecting a parent and its child copies the child once.
    try d.select(1);
    try d.addToSelection(2);
    try d.duplicateSelection();
    try testing.expectEqual(@as(usize, 7), d.shapes.items.len);
    try testing.expectEqualSlices(Id, &.{ 8, 9 }, d.selection.items); // undo does not reuse ids

    try d.select(3); // a lone copied child stays in the same parent
    try d.duplicateSelection();
    try testing.expectEqual(@as(?Id, 2), d.find(d.selection.items[0]).?.parent);
    try testing.expectEqual(@as(usize, 3), d.indexOf(d.selection.items[0]).?);
}

fn firstIds(comptime n: usize, d: *const Document) [n]Id {
    var out: [n]Id = undefined;
    for (out[0..], d.shapes.items[0..n]) |*o, sh| o.* = sh.id;
    return out;
}

test "nested clipping frames cut to where both clip, with the corners of the one that bounds it" {
    var d = Document.init(testing.allocator);
    defer d.deinit();
    _ = try d.insert(.{ .id = 1, .kind = .rect, .name = "Outer", .x = 0, .y = 0, .w = 100, .h = 100, .clip = true, .corner_radius = 10 });
    // Sticks out of the outer frame: only the shared square clips.
    _ = try d.insert(.{ .id = 2, .kind = .rect, .name = "Across", .x = 50, .y = 50, .w = 100, .h = 100, .clip = true, .corner_radius = 4, .parent = 1 });
    _ = try d.insert(.{ .id = 3, .kind = .rect, .name = "In across", .x = 60, .y = 60, .w = 10, .h = 10, .parent = 2 });
    // Inside it: its own rounded corners clip.
    _ = try d.insert(.{ .id = 4, .kind = .rect, .name = "Inside", .x = 20, .y = 20, .w = 30, .h = 30, .clip = true, .corner_radius = 6, .parent = 1 });
    _ = try d.insert(.{ .id = 5, .kind = .rect, .name = "In inside", .x = 25, .y = 25, .w = 5, .h = 5, .parent = 4 });
    // A frame that doesn't clip passes the outer clip on.
    _ = try d.insert(.{ .id = 6, .kind = .rect, .name = "Open", .x = 50, .y = 50, .w = 200, .h = 200, .parent = 1 });
    _ = try d.insert(.{ .id = 7, .kind = .rect, .name = "In open", .x = 60, .y = 60, .w = 10, .h = 10, .parent = 6 });
    // Wholly outside: nothing of it shows.
    _ = try d.insert(.{ .id = 8, .kind = .rect, .name = "Outside", .x = 200, .y = 200, .w = 10, .h = 10, .clip = true, .parent = 1 });
    _ = try d.insert(.{ .id = 9, .kind = .rect, .name = "In outside", .x = 200, .y = 200, .w = 5, .h = 5, .parent = 8 });

    const Clip = Document.Clip;
    const clips = try d.clips(testing.allocator);
    defer testing.allocator.free(clips);
    try testing.expectEqual([9]Id{ 1, 2, 3, 4, 5, 6, 7, 8, 9 }, firstIds(9, &d));
    const outer: Clip = .{ .x = 0, .y = 0, .w = 100, .h = 100, .radius = 10 };
    try testing.expectEqual(@as(?Clip, null), clips[0]);
    try testing.expectEqual(@as(?Clip, outer), clips[1]);
    try testing.expectEqual(@as(?Clip, .{ .x = 50, .y = 50, .w = 50, .h = 50, .radius = 0 }), clips[2]);
    try testing.expectEqual(@as(?Clip, .{ .x = 20, .y = 20, .w = 30, .h = 30, .radius = 6 }), clips[4]);
    try testing.expectEqual(@as(?Clip, outer), clips[6]);
    try testing.expectEqual(@as(f32, 0), clips[8].?.w);
    try testing.expectEqual(@as(f32, 0), clips[8].?.h);
}

test "a text's inline mark is the inline layer of that name in its frame" {
    var d = Document.init(testing.allocator);
    defer d.deinit();
    _ = try d.insert(.{ .id = 1, .kind = .rect, .name = "Card", .x = 0, .y = 0, .w = 100, .h = 100 });
    _ = try d.insert(.{ .id = 2, .kind = .rect, .name = "Other card", .x = 0, .y = 0, .w = 100, .h = 100 });
    _ = try d.insert(.{ .id = 3, .kind = .text, .name = "Label", .x = 0, .y = 0, .w = 50, .h = 20, .parent = 1 });
    _ = try d.insert(.{ .id = 4, .kind = .ellipse, .name = "dot", .x = 0, .y = 0, .w = 8, .h = 8, .parent = 2, .@"inline" = true });
    _ = try d.insert(.{ .id = 5, .kind = .rect, .name = "dot", .x = 0, .y = 0, .w = 8, .h = 8, .parent = 1 });
    _ = try d.insert(.{ .id = 6, .kind = .text, .name = "dot", .x = 0, .y = 0, .w = 8, .h = 8, .parent = 1, .@"inline" = true });
    const label = d.find(3).?.*;
    // In another frame, not inline, or text: none of them is the mark.
    try testing.expectEqual(@as(?*const Shape, null), d.inlineMark(label, "dot"));
    _ = try d.insert(.{ .id = 7, .kind = .ellipse, .name = "dot", .x = 0, .y = 0, .w = 12, .h = 8, .parent = 1, .@"inline" = true });
    try testing.expectEqual(@as(Id, 7), d.inlineMark(label, "dot").?.id);
    try testing.expectEqual(@as(?*const Shape, null), d.inlineMark(label, "Dot"));
}

test "selection set operations" {
    var d = Document.init(testing.allocator);
    defer d.deinit();
    try d.select(1);
    try d.toggleSelected(2);
    try d.addToSelection(2);
    try testing.expectEqualSlices(Id, &.{ 1, 2 }, d.selection.items);
    try d.toggleSelected(1);
    try testing.expectEqualSlices(Id, &.{2}, d.selection.items);
    d.clearSelection();
    try testing.expect(!d.isSelected(2));
}

test "shift-click range selection runs from the primary to the target, either way" {
    var d = Document.init(testing.allocator);
    defer d.deinit();
    for (0..5) |_| _ = try d.addShape(.rect, 0, 0, 1, 1); // ids 1..5, paint order
    d.clearSelection();
    const steps = d.undo_stack.items.len;
    const revision = d.revision;

    try d.selectRange(3); // nothing selected yet: just the target
    try testing.expectEqualSlices(Id, &.{3}, d.selection.items);
    try d.selectRange(5); // upward, the target becomes the primary
    try testing.expectEqualSlices(Id, &.{ 3, 4, 5 }, d.selection.items);
    try d.select(4);
    try d.selectRange(1); // downward from the new primary
    try testing.expectEqualSlices(Id, &.{ 2, 3, 4, 1 }, d.selection.items);
    try testing.expectEqual(@as(Id, 1), d.primarySelected().?.id);

    // Selection is not a change: no undo step, no unsaved marker.
    try testing.expectEqual(steps, d.undo_stack.items.len);
    try testing.expectEqual(revision, d.revision);
    try testing.expectError(error.UnknownShape, d.selectRange(99));
}

test "select all skips hidden and locked layers" {
    var d = Document.init(testing.allocator);
    defer d.deinit();
    for (0..4) |_| _ = try d.addShape(.rect, 0, 0, 1, 1);
    (try d.edit(2)).visible = false;
    (try d.edit(3)).locked = true;
    try d.selectAll();
    try testing.expectEqualSlices(Id, &.{ 1, 4 }, d.selection.items);
}

test "arranging inside an open edit joins it, and nested beginEdit adds no step" {
    var d = Document.init(testing.allocator);
    defer d.deinit();
    for (0..4) |_| _ = try d.addShape(.rect, 0, 0, 1, 1);
    d.clearHistory();
    try d.select(1);
    try d.addToSelection(3);

    try d.beginEdit();
    try d.beginEdit(); // nested: ignored
    // Each selected layer steps up one, without jumping over another
    // selected one: 1 passes 2, 3 passes 4.
    try d.arrangeSelection(.forward);
    try testing.expectEqual([4]Id{ 2, 1, 4, 3 }, order(&d));
    try testing.expect(d.editing); // the outer edit is still open
    try d.moveSelectionBy(10, 0);
    d.endEdit();
    try testing.expectEqual(@as(usize, 1), d.undo_stack.items.len);

    try testing.expect(try d.undo());
    try testing.expectEqual([4]Id{ 1, 2, 3, 4 }, order(&d));
    try testing.expectEqual(@as(f32, 0), d.find(1).?.x);
    try testing.expect(try d.redo());
    try testing.expectEqual([4]Id{ 2, 1, 4, 3 }, order(&d));
    try testing.expectEqual(@as(f32, 10), d.find(3).?.x);
}

test "a layer dropped above or below another lands next to it, from either side" {
    var d = Document.init(testing.allocator);
    defer d.deinit();
    for (0..5) |_| _ = try d.addShape(.rect, 0, 0, 1, 1); // [1 2 3 4 5], 5 on top
    d.clearHistory();
    try d.moveLayer(1, 3, true); // up, just above 4
    try testing.expectEqual([5]Id{ 2, 3, 4, 1, 5 }, firstIds(5, &d));
    try d.moveLayer(5, 0, false); // down, just below 2
    try testing.expectEqual([5]Id{ 5, 2, 3, 4, 1 }, firstIds(5, &d));
    try d.moveLayer(3, 0, true); // down, just above 5
    try testing.expectEqual([5]Id{ 5, 3, 2, 4, 1 }, firstIds(5, &d));
    try d.moveLayer(4, 1, false); // down, just below 3
    try testing.expectEqual([5]Id{ 5, 4, 3, 2, 1 }, firstIds(5, &d));
    try testing.expectEqual(@as(usize, 4), d.undo_stack.items.len);

    // Drops that leave it where it is, or miss the list, record nothing.
    try d.moveLayer(2, 4, false); // 2 is already just below 1
    try d.moveLayer(1, 9, true);
    try testing.expectEqual([5]Id{ 5, 4, 3, 2, 1 }, firstIds(5, &d));
    try testing.expectEqual(@as(usize, 4), d.undo_stack.items.len);
    try testing.expectError(error.UnknownShape, d.moveLayer(99, 0, true));
}

test "a parent cycle from a damaged file does not hang moves" {
    var d = Document.init(testing.allocator);
    defer d.deinit();
    _ = try d.insert(.{ .id = 1, .kind = .rect, .name = "A", .x = 0, .y = 0, .w = 1, .h = 1, .parent = 2 });
    _ = try d.insert(.{ .id = 2, .kind = .rect, .name = "B", .x = 0, .y = 0, .w = 1, .h = 1, .parent = 1 });
    _ = try d.insert(.{ .id = 3, .kind = .rect, .name = "C", .x = 0, .y = 0, .w = 1, .h = 1 });
    try testing.expect(!d.isDescendant(3, 1));
    try d.moveBy(3, 5, 0);
    try d.moveBy(1, 0, 7);
    try expectAt(&d, 1, 0, 7);
    try expectAt(&d, 2, 0, 7);
    try expectAt(&d, 3, 5, 0);
}

test "duplicateSelection copies above originals and selects copies" {
    var d = Document.init(testing.allocator);
    defer d.deinit();
    const a = try d.addShape(.text, 10, 10, 50, 20);
    const b = try d.addShape(.rect, 0, 0, 5, 5);
    const c = try d.addShape(.ellipse, 0, 0, 5, 5);
    try d.select(a);
    try d.addToSelection(c);
    try d.duplicateSelection();
    try testing.expectEqual(@as(usize, 5), d.shapes.items.len);
    const ids = [_]Id{ a, 4, b, c, 5 };
    for (ids, d.shapes.items) |id, s| try testing.expectEqual(id, s.id);
    try testing.expectEqualSlices(Id, &.{ 4, 5 }, d.selection.items);
    try testing.expectEqual(@as(f32, 26), d.find(4).?.x);
    try testing.expectEqualStrings("Text", d.find(4).?.text);
    _ = try d.undo();
    try testing.expectEqual(@as(usize, 3), d.shapes.items.len);
}

test "deleteSelection removes all selected as one step" {
    var d = Document.init(testing.allocator);
    defer d.deinit();
    const a = try d.addShape(.rect, 0, 0, 1, 1);
    const b = try d.addShape(.rect, 0, 0, 1, 1);
    const c = try d.addShape(.rect, 0, 0, 1, 1);
    try d.select(a);
    try d.addToSelection(c);
    try d.deleteSelection();
    try testing.expectEqual(@as(usize, 1), d.shapes.items.len);
    try testing.expectEqual(b, d.shapes.items[0].id);
    try testing.expectEqual(@as(usize, 0), d.selection.items.len);
    _ = try d.undo();
    try testing.expectEqual(@as(usize, 3), d.shapes.items.len);
}

test "threads are undoable, go with their layer, and copies start without them" {
    var d = Document.init(testing.allocator);
    defer d.deinit();
    const a = try d.addShape(.rect, 0, 0, 10, 10);
    var text = "Darker?".*;
    const thread: Thread = .{ .property = "fill", .comments = &.{.{ .by = "mia", .at = "2026-12-21T10:02:00Z", .text = &text }} };
    try d.setThreads(a, &.{thread});
    // The document keeps its own copy.
    text[0] = 'X';
    try testing.expectEqualStrings("Darker?", d.threadsOf(a)[0].comments[0].text);

    var resolved = thread;
    resolved.resolved_by = "thekorn";
    resolved.resolved_at = "2026-12-22T08:30:00Z";
    const revision = d.revision;
    try d.setThreads(a, &.{resolved});
    try testing.expect(d.revision > revision);
    try testing.expect(d.threadsOf(a)[0].resolved());
    _ = try d.undo();
    try testing.expect(!d.threadsOf(a)[0].resolved());
    _ = try d.redo();
    try testing.expect(d.threadsOf(a)[0].resolved());

    try d.select(a);
    try d.duplicateSelection();
    const copy = d.selection.items[0];
    try testing.expect(copy != a);
    try testing.expectEqual(@as(usize, 0), d.threadsOf(copy).len);

    try d.select(a);
    try d.deleteSelection();
    try testing.expectEqual(@as(usize, 0), d.threadsOf(a).len);
    _ = try d.undo();
    try testing.expectEqualStrings("thekorn", d.threadsOf(a)[0].resolved_by);

    try d.setThreads(a, &.{});
    try testing.expectEqual(@as(usize, 0), d.threadsOf(a).len);
    try testing.expectError(error.UnknownShape, d.setThreads(99, &.{thread}));
    // The artboard has an id of its own for its threads.
    try d.setThreads(Document.artboard, &.{thread});
    try testing.expectEqualStrings("fill", d.threadsOf(Document.artboard)[0].property);
    _ = try d.undo();
    try testing.expectEqual(@as(usize, 0), d.threadsOf(Document.artboard).len);
}

test "comment times are UTC to the second" {
    var buf: [20]u8 = undefined;
    try testing.expectEqualStrings("2026-12-21T09:14:05Z", formatTime(&buf, 1_797_844_445));
    try testing.expectEqualStrings("1970-01-01T00:00:00Z", formatTime(&buf, 0));
    try testing.expect(validTime("2026-12-21T09:14:05Z"));
    try testing.expect(!validTime("2026-12-21 09:14:05Z"));
    try testing.expect(!validTime("2026-12-21T09:14:05"));
}

test "allocation failures leak nothing" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            var d = try Document.example(gpa);
            defer d.deinit();
            try d.select(1);
            try d.addToSelection(7);
            try d.duplicateSelection();
            try d.setText(7, "Changed");
            try d.setThreads(7, &.{.{ .property = "fill", .comments = &.{.{ .by = "mia", .at = "2026-12-21T10:02:00Z", .text = "Darker?" }} }});
            _ = try d.undo();
            _ = try d.redo();
            try d.deleteSelection();
        }
    }.run, .{});
}
