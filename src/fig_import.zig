//! Imports Figma `.fig` files as editable designs.
//!
//! `fig.zig` decodes the file. This module maps its node tree to version 2
//! source text (see `source.zig`) and opens that text the way a `.kannwas`
//! file opens, so an import gets nesting and components like any design and
//! saves the same way. The `.fig` itself is only read.
//!
//! - Pages sit left to right on one artboard, in the order Figma lists them.
//! - Frames, groups, sections and rectangles become frames, ellipses
//!   ellipses and text text, nested as in Figma, with each layer's bounding
//!   box as its geometry.
//! - Components become top-level layers and instances refer to them, with
//!   overrides, component properties and resized parts as override blocks.
//!   Components that instances use but that sit inside a frame, or come
//!   from a library, are drawn in a components area right of the pages;
//!   a nested one's place shows an instance of it.
//! - Solid color styles become `colors` tokens.
//! - What the editor can't keep is counted in a `Report`, which the import
//!   also writes as comments at the top of the design.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const fig = @import("fig.zig");
const storage = @import("storage.zig");
const document = @import("document.zig");
const Color = document.Color;
const Kind = document.Kind;
const TextAlign = document.TextAlign;
const Guid = fig.Guid;
const Value = fig.Value;

pub const extension = ".fig";

/// The file name extension says whether `path` is a Figma file.
pub fn isFigPath(path: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(path, extension);
}

pub const Error = fig.DecodeError || storage.OpenError || Io.Writer.Error || error{
    /// The file holds no page with layers.
    NothingToImport,
};

/// Says in plain words why `importBytes` or `importFile` failed.
pub fn printReason(w: *Io.Writer, err: anyerror) Io.Writer.Error!void {
    switch (err) {
        error.NothingToImport => try w.writeAll("has no layers to import"),
        error.NotFigFile, error.UnsupportedVersion, error.UnsupportedCompression, error.Truncated, error.Malformed, error.LimitExceeded => try w.writeAll(fig.errorMessage(@errorCast(err))),
        error.Unsupported => try w.writeAll("is larger than this version can keep"),
        else => try storage.printReason(w, err, &.{}),
    }
}

/// Something the editor can't keep, counted per layer.
pub const Loss = enum {
    vectors,
    images,
    gradients,
    extra_fills,
    extra_strokes,
    effects,
    rotation,
    auto_layout,
    fonts,
    mixed_text,
    corner_radii,
    masks,
    blend_modes,
    swaps,
    missing_components,
    unmatched_overrides,
    other_layers,
    too_deep,
};

pub const Report = struct {
    pages: std.ArrayList([]const u8) = .empty,
    empty_pages: u32 = 0,
    layers: u32 = 0,
    components: u32 = 0,
    instances: u32 = 0,
    /// Components nested in frames, copied to the components area.
    hoisted: u32 = 0,
    /// Components from libraries, added to the components area.
    library: u32 = 0,
    tokens: u32 = 0,
    counts: std.EnumArray(Loss, u32) = .initFill(0),
    /// Up to three layer names (or font names) per loss.
    examples: std.EnumArray(Loss, std.ArrayList([]const u8)) = .initFill(.empty),

    fn note(r: *Report, a: Allocator, loss: Loss, example: []const u8) Allocator.Error!void {
        r.counts.getPtr(loss).* += 1;
        const list = r.examples.getPtr(loss);
        if (list.items.len >= 3 or example.len == 0) return;
        for (list.items) |e| if (std.mem.eql(u8, e, example)) return;
        try list.append(a, try clean(a, example, 40));
    }

    /// How many kinds of things the editor couldn't keep.
    pub fn lossCount(r: *const Report) usize {
        var n: usize = 0;
        for (r.counts.values) |c| n += @intFromBool(c > 0);
        return n;
    }

    /// One line of what was imported.
    pub fn writeSummary(r: *const Report, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("Imported {d} {s} with {d} layers", .{ r.pages.items.len, plural(r.pages.items.len, "page", "pages"), r.layers });
        if (r.components > 0) try w.print(", {d} {s}", .{ r.components, plural(r.components, "component", "components") });
        if (r.instances > 0) try w.print(" and {d} {s}", .{ r.instances, plural(r.instances, "instance", "instances") });
        try w.writeAll(".");
    }

    /// One line per note, each without a line break, for a dialog and for
    /// the comments at the top of the design.
    pub fn writeNotes(r: *const Report, w: *Io.Writer) Io.Writer.Error!void {
        if (r.pages.items.len > 1) {
            try w.writeAll("Pages sit left to right: ");
            for (r.pages.items, 0..) |p, i| try w.print("{s}{s}", .{ if (i == 0) "" else ", ", p });
            try w.writeAll(".\n");
        }
        if (r.empty_pages > 0) try w.print("{d} empty {s} left out.\n", .{ r.empty_pages, plural(r.empty_pages, "page was", "pages were") });
        if (r.tokens > 0) try w.print("{d} color {s} became colors tokens.\n", .{ r.tokens, plural(r.tokens, "style", "styles") });
        if (r.hoisted > 0) try w.print("{d} {s} right of the pages, where editing {s} changes every instance; {s} original {s} instances.\n", .{ r.hoisted, plural(r.hoisted, "component inside a frame sits", "components inside frames sit"), plural(r.hoisted, "it", "them"), plural(r.hoisted, "its", "their"), plural(r.hoisted, "place shows", "places show") });
        if (r.library > 0) try w.print("{d} library {s} right of the pages.\n", .{ r.library, plural(r.library, "component sits", "components sit") });
        for (std.enums.values(Loss)) |loss| {
            const n = r.counts.get(loss);
            if (n == 0) continue;
            const one = n == 1;
            switch (loss) {
                .vectors => try w.print("{d} vector {s} (icons, paths, stars, polygons, boolean shapes) became empty frames", .{ n, plural(n, "shape", "shapes") }),
                .images => try w.print("{d} image {s} gray", .{ n, if (one) "fill is" else "fills are" }),
                .gradients => try w.print("{d} gradient {s} their first color", .{ n, if (one) "fill uses" else "fills use" }),
                .extra_fills => try w.print("{d} {s} more than one fill and {s} only the top one", .{ n, if (one) "layer had" else "layers had", if (one) "keeps" else "keep" }),
                .extra_strokes => try w.print("{d} {s} more than one stroke and {s} only the top one", .{ n, if (one) "layer had" else "layers had", if (one) "keeps" else "keep" }),
                .effects => try w.print("{d} {s} shadows or blurs, which were dropped", .{ n, if (one) "layer has" else "layers have" }),
                .rotation => try w.print("{d} rotated or flipped {s} upright in {s} bounding box", .{ n, if (one) "layer is" else "layers are", if (one) "its" else "their" }),
                .auto_layout => try w.print("{d} auto layout {s} {s} children where Figma put them but no longer {s} them out", .{ n, plural(n, "frame", "frames"), if (one) "keeps its" else "keep their", if (one) "lays" else "lay" }),
                .fonts => try w.print("Text keeps its size, color and alignment, but not its font", .{}),
                .mixed_text => try w.print("{d} {s} several styles and {s} the first", .{ n, if (one) "text mixes" else "texts mix", if (one) "uses" else "use" }),
                .corner_radii => try w.print("{d} {s} different corner radii and {s} the largest", .{ n, if (one) "layer has" else "layers have", if (one) "uses" else "use" }),
                .masks => try w.print("{d} {s} drawn as plain layers", .{ n, if (one) "mask is" else "masks are" }),
                .blend_modes => try w.print("{d} {s} blend modes, drawn as normal", .{ n, if (one) "layer uses" else "layers use" }),
                .swaps => try w.print("{d} swapped nested {s} {s} the original component", .{ n, plural(n, "instance", "instances"), if (one) "shows" else "show" }),
                .missing_components => try w.print("{d} {s} whose component isn't in the file became plain frames", .{ n, plural(n, "instance", "instances") }),
                .unmatched_overrides => try w.print("{d} instance {s} matched no layer and {s} dropped", .{ n, plural(n, "override", "overrides"), if (one) "was" else "were" }),
                .other_layers => try w.print("{d} {s} of other kinds (stickies, connectors, widgets, embeds) {s} left out", .{ n, plural(n, "layer", "layers"), if (one) "was" else "were" }),
                .too_deep => try w.print("{d} {s} nested too deeply {s} left out", .{ n, plural(n, "layer", "layers"), if (one) "was" else "were" }),
            }
            const ex = r.examples.get(loss);
            if (ex.items.len > 0) {
                try w.writeAll(if (loss == .fonts) ": " else ", such as ");
                for (ex.items, 0..) |e, i| try w.print("{s}{s}", .{ if (i == 0) "" else ", ", e });
            }
            try w.writeAll(".\n");
        }
    }
};

fn plural(n: usize, one: []const u8, many: []const u8) []const u8 {
    return if (n == 1) one else many;
}

/// An imported design: the editable document and source, as `storage.open`
/// returns them, and what the import couldn't keep.
pub const Imported = struct {
    opened: storage.Opened,
    arena: std.heap.ArenaAllocator,
    report: Report,

    pub fn deinit(im: *Imported) void {
        im.opened.deinit();
        im.arena.deinit();
        im.* = undefined;
    }
};

/// Imports the bytes of a `.fig` file. `bytes` may be freed on return.
pub fn importBytes(gpa: Allocator, bytes: []const u8) Error!Imported {
    var file = try fig.decode(gpa, bytes, .{});
    defer file.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    var report: Report = .{};
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    convert(arena.allocator(), &file, &report, &out.writer) catch |e| switch (e) {
        error.WriteFailed => return error.OutOfMemory,
        else => |e2| return e2,
    };
    const opened = try storage.open(gpa, out.written(), null);
    return .{ .opened = opened, .arena = arena, .report = report };
}

/// Reads and imports the `.fig` file at `path`, which it leaves unchanged.
pub fn importFile(io: Io, gpa: Allocator, path: []const u8) (Error || Io.Dir.ReadFileAllocError)!Imported {
    const limits: fig.Limits = .{};
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(limits.max_input_bytes));
    defer gpa.free(bytes);
    return importBytes(gpa, bytes);
}

// ---- reading decoded fields ---------------------------------------------

fn get(v: ?Value, name: []const u8) ?Value {
    const val = v orelse return null;
    return val.get(name);
}

fn num(v: ?Value) ?f32 {
    const val = v orelse return null;
    const f: f64 = switch (val) {
        .float => |x| x,
        .int => |x| @floatFromInt(x),
        .uint => |x| @floatFromInt(x),
        else => return null,
    };
    const r: f32 = @floatCast(f);
    return if (std.math.isFinite(r)) r else null;
}

fn boolean(v: ?Value) ?bool {
    const val = v orelse return null;
    return switch (val) {
        .bool => |b| b,
        else => null,
    };
}

fn str(v: ?Value) ?[]const u8 {
    const val = v orelse return null;
    return switch (val) {
        .string => |s| s,
        .enum_name => |s| s,
        else => null,
    };
}

fn items(v: ?Value) []const Value {
    const val = v orelse return &.{};
    return switch (val) {
        .array => |a| a,
        else => &.{},
    };
}

fn is(v: ?Value, name: []const u8) bool {
    return if (str(v)) |s| std.mem.eql(u8, s, name) else false;
}

fn guid(v: ?Value) ?Guid {
    return fig.guidOf(v orelse return null);
}

/// The id overrides use for a node: its override key when it has one.
fn keyOf(n: *const fig.Node) Guid {
    return guid(get(n.fields, "overrideKey")) orelse n.guid;
}

/// A Figma color, 0..1 per channel, times `opacity`.
fn colorOf(v: ?Value, opacity: f32) ?Color {
    const c = v orelse return null;
    const ch = struct {
        fn f(x: ?f32) u8 {
            return @intFromFloat(@round(std.math.clamp(x orelse 1, 0, 1) * 255));
        }
    }.f;
    const a = (num(get(c, "a")) orelse 1) * opacity;
    return .{ .r = ch(num(get(c, "r"))), .g = ch(num(get(c, "g"))), .b = ch(num(get(c, "b"))), .a = ch(a) };
}

const placeholder_gray = Color.hex(0xD9D9D9);

/// The one paint the editor can show for a Figma paint list: the top
/// visible paint, or none. Counts what it drops.
fn paintOf(m: *Mapper, paints: []const Value, name: []const u8, more: Loss) Allocator.Error!?Color {
    var top: ?Value = null;
    var visible: usize = 0;
    for (paints) |p| {
        if (boolean(get(p, "visible")) == false) continue;
        visible += 1;
        top = p;
    }
    const p = top orelse return null;
    if (visible > 1) try m.note(more, name);
    const opacity = num(get(p, "opacity")) orelse 1;
    const kind = str(get(p, "type")) orelse "SOLID";
    if (std.mem.eql(u8, kind, "SOLID")) return colorOf(get(p, "color"), opacity);
    if (std.mem.startsWith(u8, kind, "GRADIENT")) {
        try m.note(.gradients, name);
        const stops = items(get(p, "stops"));
        if (stops.len == 0) return null;
        return colorOf(get(stops[0], "color"), opacity);
    }
    try m.note(.images, name);
    return placeholder_gray;
}

// ---- geometry -------------------------------------------------------------

/// x' = a x + c y + tx and y' = b x + d y + ty, in the order Figma
/// writes them: m00 m01 m02 and m10 m11 m12.
const Affine = struct {
    a: f32 = 1,
    b: f32 = 0,
    c: f32 = 0,
    d: f32 = 1,
    tx: f32 = 0,
    ty: f32 = 0,

    fn of(v: ?Value) Affine {
        const t = v orelse return .{};
        return .{
            .a = num(get(t, "m00")) orelse 1,
            .c = num(get(t, "m01")) orelse 0,
            .tx = num(get(t, "m02")) orelse 0,
            .b = num(get(t, "m10")) orelse 0,
            .d = num(get(t, "m11")) orelse 1,
            .ty = num(get(t, "m12")) orelse 0,
        };
    }

    fn then(p: Affine, q: Affine) Affine {
        return .{
            .a = p.a * q.a + p.c * q.b,
            .b = p.b * q.a + p.d * q.b,
            .c = p.a * q.c + p.c * q.d,
            .d = p.b * q.c + p.d * q.d,
            .tx = p.a * q.tx + p.c * q.ty + p.tx,
            .ty = p.b * q.tx + p.d * q.ty + p.ty,
        };
    }

    fn rotated(t: Affine) bool {
        return @abs(t.b) > 1e-4 or @abs(t.c) > 1e-4 or t.a < 0 or t.d < 0;
    }

    /// The axis-aligned box around the rectangle 0, 0, w, h.
    fn box(t: Affine, w: f32, h: f32) Box {
        const xs = [4]f32{ t.tx, t.tx + t.a * w, t.tx + t.c * h, t.tx + t.a * w + t.c * h };
        const ys = [4]f32{ t.ty, t.ty + t.b * w, t.ty + t.d * h, t.ty + t.b * w + t.d * h };
        const x0 = @min(@min(xs[0], xs[1]), @min(xs[2], xs[3]));
        const y0 = @min(@min(ys[0], ys[1]), @min(ys[2], ys[3]));
        const x1 = @max(@max(xs[0], xs[1]), @max(xs[2], xs[3]));
        const y1 = @max(@max(ys[0], ys[1]), @max(ys[2], ys[3]));
        return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
    }
};

const Box = struct { x: f32, y: f32, w: f32, h: f32 };

fn sizeOf(fields: Value) [2]f32 {
    const s = get(fields, "size");
    return .{ @max(0, num(get(s, "x")) orelse 0), @max(0, num(get(s, "y")) orelse 0) };
}

/// Keeps written numbers short and comparisons stable.
fn round(v: f32) f32 {
    const r = @round(v * 100) / 100;
    return if (r == 0) 0 else r;
}

// ---- the design to write --------------------------------------------------

/// A color, and the token it came from when a color style set it.
const Fill = struct {
    color: ?Color,
    token: ?[]const u8 = null,

    fn same(a: Fill, b: Fill) bool {
        return std.meta.eql(a.color, b.color);
    }
};

/// Property values of a layer or an override; null leaves a field unset.
const Props = struct {
    left: ?f32 = null,
    top: ?f32 = null,
    width: ?f32 = null,
    height: ?f32 = null,
    fill: ?Fill = null,
    stroke: ?Fill = null,
    stroke_width: ?f32 = null,
    opacity: ?f32 = null,
    corner_radius: ?f32 = null,
    contents: ?[]const u8 = null,
    font_size: ?f32 = null,
    text_align: ?TextAlign = null,
    visible: ?bool = null,
    locked: ?bool = null,

    /// The fields of `p` that differ from `base`.
    fn diff(p: Props, base: Props) Props {
        var out: Props = .{};
        inline for (@typeInfo(Props).@"struct".field_names) |fname| {
            if (@field(p, fname)) |v| {
                const same = if (@field(base, fname)) |b| switch (@TypeOf(v)) {
                    Fill => v.same(b),
                    []const u8 => std.mem.eql(u8, v, b),
                    // Rounded positions of a moved copy can differ by 0.01.
                    f32 => @abs(v - b) < 0.015,
                    else => v == b,
                } else false;
                if (!same) @field(out, fname) = v;
            }
        }
        return out;
    }

    /// `q`'s fields over `p`'s.
    fn merge(p: *Props, q: Props) void {
        inline for (@typeInfo(Props).@"struct".field_names) |fname| {
            if (@field(q, fname)) |v| @field(p, fname) = v;
        }
    }

    /// Drops fields equal to the editor's defaults, which need not be written.
    fn withoutDefaults(p: Props) Props {
        var out = p;
        if (out.left == 0) out.left = null;
        if (out.top == 0) out.top = null;
        if (out.fill) |f| if (f.color == null) {
            out.fill = null;
        };
        if (out.stroke) |f| if (f.color == null) {
            out.stroke = null;
        };
        if (out.stroke_width == 0) out.stroke_width = null;
        if (out.opacity == 1) out.opacity = null;
        if (out.corner_radius == 0) out.corner_radius = null;
        if (out.font_size == 16) out.font_size = null;
        if (out.text_align == .left) out.text_align = null;
        if (out.visible == true) out.visible = null;
        if (out.locked == false) out.locked = null;
        return out;
    }
};

const Override = struct {
    ident: []const u8,
    props: Props = .{},
    children: std.ArrayList(*Override) = .empty,

    fn child(o: *Override, a: Allocator, ident: []const u8) Allocator.Error!*Override {
        for (o.children.items) |c| if (std.mem.eql(u8, c.ident, ident)) return c;
        const c = try a.create(Override);
        c.* = .{ .ident = ident };
        try o.children.append(a, c);
        return c;
    }
};

const Layer = struct {
    node: *const fig.Node,
    ident: []const u8,
    /// The Figma name, shown in the layer list.
    name: []const u8,
    kind: Kind,
    /// Every field, as drawn.
    full: Props,
    parent: ?*Layer,
    children: std.ArrayList(*Layer) = .empty,
    /// Identifiers of the children, which must differ.
    names: std.StringHashMapUnmanaged(void) = .empty,
    /// Bounds on the artboard, and the transform from the layer to it.
    box: Box,
    xf: Affine,
    depth: usize,
    figma_instance: bool = false,
    state: enum { unresolved, resolving, resolved } = .unresolved,
    /// The component this layer is an instance of.
    base: ?*Layer = null,
    /// Overrides of the base's children, as a block for this layer.
    overrides: Override = .{ .ident = "" },
    /// The page this layer came from, or null for a library component.
    page: ?usize,
    /// A component written in the components area, right of the pages: a
    /// library component, or one nested in a frame, whose place then
    /// shows an instance of it (`slot`).
    area: bool = false,
    slot: bool = false,
    /// The top-level identifier of the copy in the components area.
    area_ident: []const u8 = "",
    /// What this layer draws inside it, as instances of it see it.
    parts: ?[]Part = null,
};

/// One layer inside a component or instance, as drawn there.
const Part = struct {
    ident: []const u8,
    /// The node that declares it, in the component.
    node: *const fig.Node,
    kind: Kind,
    /// Every field, with the position relative to the enclosing part.
    props: Props,
    /// Figma's transform relative to the enclosing part, and its size.
    local: Affine,
    w: f32,
    h: f32,
    children: []Part,
};

const Token = struct { ident: []const u8, color: Color };

/// Deeper layers are left out: `source.zig` refuses nesting past 64.
const max_depth = 60;
const page_gap = 400;
const margin = 80;
const default_background = Color.hex(0xF5F5F5);

fn oneOf(s: []const u8, list: []const []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, s, x)) return true;
    return false;
}

/// Valid UTF-8 of at most `max` bytes, or any length when null. A bounded
/// string also loses its line breaks, for comments and the layer list.
fn clean(a: Allocator, s: []const u8, max: ?usize) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 0;
        const ok = n > 0 and i + n <= s.len and std.unicode.utf8ValidateSlice(s[i .. i + n]);
        const ch: []const u8 = if (!ok) "\u{FFFD}" else if (max != null and s[i] < 0x20) " " else s[i .. i + n];
        if (max) |m| if (out.items.len + ch.len > m) {
            try out.appendSlice(a, "…");
            break;
        };
        try out.appendSlice(a, ch);
        i += if (ok) n else 1;
    }
    return out.items;
}

const Mapper = struct {
    a: Allocator,
    file: *const fig.File,
    report: *Report,
    /// Nodes by guid and by override key.
    nodes: std.AutoHashMapUnmanaged(Guid, *const fig.Node) = .empty,
    /// Nodes by their library key, for styles referenced by asset key.
    keyed: std.StringHashMapUnmanaged(*const fig.Node) = .empty,
    /// Layers by their node's guid and override key.
    layers: std.AutoHashMapUnmanaged(Guid, *Layer) = .empty,
    tops: std.ArrayList(*Layer) = .empty,
    top_names: std.StringHashMapUnmanaged(void) = .empty,
    instances: std.ArrayList(*Layer) = .empty,
    /// Components drawn right of the pages, in the order they were found.
    area: std.ArrayList(*Layer) = .empty,
    tokens: std.ArrayList(Token) = .empty,
    token_names: std.StringHashMapUnmanaged(void) = .empty,
    token_of_style: std.AutoHashMapUnmanaged(Guid, ?[]const u8) = .empty,
    fonts: std.StringHashMapUnmanaged(void) = .empty,

    fn note(m: *Mapper, loss: Loss, example: []const u8) Allocator.Error!void {
        try m.report.note(m.a, loss, example);
    }

    fn index(m: *Mapper) Allocator.Error!void {
        for (m.file.nodes) |*n| {
            try m.nodes.put(m.a, n.guid, n);
            if (guid(get(n.fields, "overrideKey"))) |k| try m.nodes.put(m.a, k, n);
            if (str(get(n.fields, "key"))) |k| if (k.len > 0) try m.keyed.put(m.a, k, n);
        }
    }

    // ---- layers ----------------------------------------------------------

    /// Maps `node` and its children, or returns null for what the editor
    /// can't show. `to_artboard` places the parent on the artboard.
    fn layer(m: *Mapper, node: *const fig.Node, parent: ?*Layer, to_artboard: Affine, depth: usize, page: ?usize) Allocator.Error!?*Layer {
        const f = node.fields;
        const t = node.type;
        const name = str(get(f, "name")) orelse "";
        const Form = enum { frame, rect, ellipse, text, vector, line };
        const shape: Form = if (oneOf(t, &.{ "FRAME", "GROUP", "SECTION", "SYMBOL", "INSTANCE" }))
            .frame
        else if (oneOf(t, &.{ "RECTANGLE", "ROUNDED_RECTANGLE" }))
            .rect
        else if (std.mem.eql(u8, t, "ELLIPSE"))
            .ellipse
        else if (std.mem.eql(u8, t, "TEXT"))
            .text
        else if (oneOf(t, &.{ "VECTOR", "STAR", "REGULAR_POLYGON", "BOOLEAN_OPERATION" }))
            .vector
        else if (std.mem.eql(u8, t, "LINE"))
            .line
        else {
            // Slices only mark export areas and draw nothing.
            if (!std.mem.eql(u8, t, "SLICE")) try m.note(.other_layers, name);
            return null;
        };
        if (depth > max_depth) {
            try m.note(.too_deep, name);
            return null;
        }
        const kind: Kind = switch (shape) {
            .ellipse => .ellipse,
            .text => .text,
            else => .rect,
        };

        const xf = to_artboard.then(Affine.of(get(f, "transform")));
        const w, const h = sizeOf(f);
        const weight = @max(0, num(get(f, "strokeWeight")) orelse 1);
        var box = xf.box(w, if (shape == .line) 0 else h);
        if (shape == .line) {
            // A line is its stroke: a thin box along the line.
            const t_w = @max(weight, 1);
            if (box.h < t_w) {
                box.y -= (t_w - box.h) / 2;
                box.h = t_w;
            } else if (box.w < t_w) {
                box.x -= (t_w - box.w) / 2;
                box.w = t_w;
            } else try m.note(.rotation, name);
        } else if (xf.rotated() and !(parent != null and parent.?.xf.rotated())) try m.note(.rotation, name);

        const l = try m.a.create(Layer);
        l.* = .{
            .node = node,
            .ident = "",
            .name = name,
            .kind = kind,
            .full = .{},
            .parent = parent,
            .box = box,
            .xf = xf,
            .depth = depth,
            .page = page,
        };
        l.ident = try m.identFor(if (parent) |p| &p.names else &m.top_names, name, @tagName(shape));

        var p: Props = .{
            .left = round(box.x - if (parent) |pa| pa.box.x else 0),
            .top = round(box.y - if (parent) |pa| pa.box.y else 0),
            .width = round(box.w),
            .height = round(box.h),
            .opacity = std.math.clamp(num(get(f, "opacity")) orelse 1, 0, 1),
            .visible = boolean(get(f, "visible")) orelse true,
            .locked = boolean(get(f, "locked")) orelse false,
            .stroke = .{ .color = null },
            .stroke_width = 0,
            .fill = .{ .color = null },
        };
        switch (shape) {
            .vector => try m.note(.vectors, name),
            .line => p.fill = try m.fillOf(f, "strokePaints", "styleIdForStrokeFill", "inheritFillStyleIDForStroke", name, .extra_strokes),
            else => {
                p.fill = try m.fillOf(f, "fillPaints", "styleIdForFill", "inheritFillStyleID", name, .extra_fills);
                const stroke = try m.fillOf(f, "strokePaints", "styleIdForStrokeFill", "inheritFillStyleIDForStroke", name, .extra_strokes);
                if (stroke.color != null and weight > 0) {
                    p.stroke = stroke;
                    p.stroke_width = round(weight);
                }
            },
        }
        if (kind == .rect) p.corner_radius = if (shape == .vector or shape == .line) 0 else try m.radius(f, name);
        if (kind == .text) try m.text(f, &p, name);
        for (items(get(f, "effects"))) |e| if (boolean(get(e, "visible")) != false) {
            try m.note(.effects, name);
            break;
        };
        if (str(get(f, "stackMode"))) |mode| if (!std.mem.eql(u8, mode, "NONE")) try m.note(.auto_layout, name);
        if (boolean(get(f, "mask")) == true) try m.note(.masks, name);
        if (str(get(f, "blendMode"))) |mode| if (!oneOf(mode, &.{ "NORMAL", "PASS_THROUGH" })) try m.note(.blend_modes, name);
        l.full = p;

        m.report.layers += 1;
        try m.layers.put(m.a, node.guid, l);
        try m.layers.put(m.a, keyOf(node), l);
        if (std.mem.eql(u8, t, "SYMBOL")) m.report.components += 1;
        if (std.mem.eql(u8, t, "INSTANCE")) {
            // Its parts come from its component, which `resolve` finds.
            l.figma_instance = true;
            m.report.instances += 1;
            try m.instances.append(m.a, l);
        } else if (shape == .frame or shape == .rect) try m.addChildren(l);
        return l;
    }

    fn addChildren(m: *Mapper, l: *Layer) Allocator.Error!void {
        for (m.file.children(l.node)) |c| {
            if (try m.layer(c, l, l.xf, l.depth + 1, l.page)) |cl| try l.children.append(m.a, cl);
        }
    }

    fn fillOf(m: *Mapper, f: Value, paints: []const u8, style_id: []const u8, inherit_id: []const u8, name: []const u8, more: Loss) Allocator.Error!Fill {
        const color = try paintOf(m, items(get(f, paints)), name, more);
        var out: Fill = .{ .color = color };
        if (color) |c| if (try m.tokenFor(get(f, style_id), get(f, inherit_id))) |t| {
            if (std.meta.eql(t.color, c)) out.token = t.ident;
        };
        return out;
    }

    fn radius(m: *Mapper, f: Value, name: []const u8) Allocator.Error!f32 {
        var r = num(get(f, "cornerRadius")) orelse 0;
        if (boolean(get(f, "rectangleCornerRadiiIndependent")) == true) {
            const corners = [_][]const u8{ "rectangleTopLeftCornerRadius", "rectangleTopRightCornerRadius", "rectangleBottomRightCornerRadius", "rectangleBottomLeftCornerRadius" };
            var lo: f32 = std.math.inf(f32);
            var hi: f32 = 0;
            for (corners) |k| {
                const v = num(get(f, k)) orelse r;
                lo = @min(lo, v);
                hi = @max(hi, v);
            }
            if (hi != lo) try m.note(.corner_radii, name);
            r = hi;
        }
        return round(@max(0, r));
    }

    fn text(m: *Mapper, f: Value, p: *Props, name: []const u8) Allocator.Error!void {
        const data = get(f, "textData");
        p.contents = try clean(m.a, str(get(data, "characters")) orelse "", null);
        const size = num(get(f, "fontSize")) orelse 12;
        p.font_size = round(if (size > 0) size else 12);
        p.text_align = alignOf(str(get(f, "textAlignHorizontal")) orelse "LEFT");
        if (str(get(get(f, "fontName"), "family"))) |family| if (!m.fonts.contains(family)) {
            try m.fonts.put(m.a, family, {});
            try m.note(.fonts, family);
        };
        for (items(get(data, "characterStyleIDs"))) |id| if ((num(id) orelse 0) != 0) {
            try m.note(.mixed_text, name);
            break;
        };
    }

    /// The token for the color style a node refers to, made on first use.
    fn tokenFor(m: *Mapper, style_ref: ?Value, inherit: ?Value) Allocator.Error!?Token {
        const style: *const fig.Node = blk: {
            if (str(get(get(style_ref, "assetRef"), "key"))) |k| if (m.keyed.get(k)) |n| break :blk n;
            if (guid(get(style_ref, "guid"))) |g| if (m.nodes.get(g)) |n| break :blk n;
            if (guid(inherit)) |g| if (m.nodes.get(g)) |n| break :blk n;
            return null;
        };
        const gop = try m.token_of_style.getOrPut(m.a, style.guid);
        if (!gop.found_existing) {
            gop.value_ptr.* = null;
            const paints = items(get(style.fields, "fillPaints"));
            if (paints.len == 1 and is(get(paints[0], "type"), "SOLID")) {
                const name = str(get(style.fields, "name")) orelse "";
                const ident = try m.identFor(&m.token_names, name, "color");
                const c = colorOf(get(paints[0], "color"), num(get(paints[0], "opacity")) orelse 1).?;
                try m.tokens.append(m.a, .{ .ident = ident, .color = c });
                m.report.tokens += 1;
                gop.value_ptr.* = ident;
            }
        }
        const ident = gop.value_ptr.* orelse return null;
        for (m.tokens.items) |t| if (std.mem.eql(u8, t.ident, ident)) return t;
        return null;
    }

    /// A v2 identifier for a Figma name: its letters, digits, `_` and `-`,
    /// unique within `scope`.
    fn identFor(m: *Mapper, scope: *std.StringHashMapUnmanaged(void), name: []const u8, fallback: []const u8) Allocator.Error![]const u8 {
        var buf: [48]u8 = undefined;
        var n: usize = 0;
        for (name) |c| {
            if (n == 40) break;
            if (std.ascii.isAlphanumeric(c) or c == '_') {
                buf[n] = c;
                n += 1;
            } else if (n > 0 and buf[n - 1] != '-') {
                buf[n] = '-';
                n += 1;
            }
        }
        while (n > 0 and buf[n - 1] == '-') n -= 1;
        var base: []const u8 = buf[0..n];
        if (n == 0) base = fallback else if (std.ascii.isDigit(buf[0])) base = try m.a.print("_{s}", .{buf[0..n]});
        for ([_][]const u8{ "artboard", "export", "import", "none", "true", "false", "colors" }) |r| {
            if (scope == &m.top_names and std.mem.eql(u8, base, r)) {
                base = try m.a.print("{s}-layer", .{base});
                break;
            }
        }
        var ident = try m.a.dupe(u8, base);
        var i: usize = 2;
        while (scope.contains(ident)) : (i += 1) ident = try m.a.print("{s}-{d}", .{ base, i });
        try scope.put(m.a, ident, {});
        return ident;
    }

    // ---- components and instances ------------------------------------------

    /// What `l` draws inside it, as an instance of it would show it.
    fn partsOf(m: *Mapper, l: *Layer) Allocator.Error![]Part {
        if (l.figma_instance) try m.resolve(l);
        if (l.parts) |p| return p;
        const parts = try m.a.alloc(Part, l.children.items.len);
        for (l.children.items, parts) |c, *p| {
            const w, const h = sizeOf(c.node.fields);
            p.* = .{
                .ident = c.ident,
                .node = c.node,
                .kind = c.kind,
                .props = c.full,
                .local = Affine.of(get(c.node.fields, "transform")),
                .w = w,
                .h = h,
                .children = try m.partsOf(c),
            };
        }
        l.parts = parts;
        return parts;
    }

    /// Finds the component of a Figma instance and turns everything the
    /// instance changes in its parts into override blocks.
    fn resolve(m: *Mapper, l: *Layer) Allocator.Error!void {
        switch (l.state) {
            .resolved => return,
            .resolving => return m.detach(l), // it contains itself
            .unresolved => {},
        }
        l.state = .resolving;
        defer l.state = .resolved;
        const f = l.node.fields;
        const data = get(f, "symbolData");
        const base = try m.component(guid(get(data, "symbolID"))) orelse return m.detach(l);
        if (base.state == .resolving or base == l) return m.detach(l);
        const base_parts = try m.partsOf(base);
        l.base = base;
        l.parts = try m.applyParts(base_parts, &.{}, items(get(data, "symbolOverrides")), items(get(f, "derivedSymbolData")), items(get(f, "componentPropAssignments")), l.xf, l.box, &l.overrides);
    }

    /// An instance whose component is missing: a plain frame.
    fn detach(m: *Mapper, l: *Layer) Allocator.Error!void {
        try m.note(.missing_components, l.name);
        l.figma_instance = false;
        l.parts = &.{};
    }

    /// The layer of the component `id`, mapping it from the file when no
    /// page shows it, as for a library component.
    fn component(m: *Mapper, id: ?Guid) Allocator.Error!?*Layer {
        const g = id orelse return null;
        if (m.layers.get(g)) |l| return if (std.mem.eql(u8, l.node.type, "SYMBOL")) l else null;
        const node = m.nodes.get(g) orelse return null;
        if (!std.mem.eql(u8, node.type, "SYMBOL")) return null;
        const l = try m.layer(node, null, .{}, 0, null) orelse return null;
        l.area = true;
        l.area_ident = l.ident;
        m.report.library += 1;
        try m.area.append(m.a, l);
        return l;
    }

    fn applyParts(
        m: *Mapper,
        base: []const Part,
        path: []const Guid,
        overrides: []const Value,
        derived: []const Value,
        assigns: []const Value,
        parent_xf: Affine,
        parent_box: Box,
        block: *Override,
    ) Allocator.Error![]Part {
        const out = try m.a.alloc(Part, base.len);
        for (base, out) |bp, *p| {
            const full = try m.a.alloc(Guid, path.len + 1);
            @memcpy(full[0..path.len], path);
            full[path.len] = keyOf(bp.node);
            p.* = bp;

            var moved = false;
            for (derived) |d| if (pathIs(d, full)) {
                if (get(d, "size")) |sz| {
                    p.w = @max(0, num(get(sz, "x")) orelse p.w);
                    p.h = @max(0, num(get(sz, "y")) orelse p.h);
                    moved = true;
                }
                if (get(d, "transform")) |t| {
                    p.local = Affine.of(t);
                    moved = true;
                }
            };
            const xf = parent_xf.then(p.local);
            var box: Box = .{ .x = parent_box.x + (bp.props.left orelse 0), .y = parent_box.y + (bp.props.top orelse 0), .w = bp.props.width orelse 0, .h = bp.props.height orelse 0 };
            if (moved) {
                box = xf.box(p.w, p.h);
                p.props.left = round(box.x - parent_box.x);
                p.props.top = round(box.y - parent_box.y);
                p.props.width = round(box.w);
                p.props.height = round(box.h);
            }

            const name = str(get(bp.node.fields, "name")) orelse bp.ident;
            // Component properties bound to this part.
            for (items(get(bp.node.fields, "componentPropRefs"))) |ref| {
                if (boolean(get(ref, "isDeleted")) == true) continue;
                const def = guid(get(ref, "defID")) orelse continue;
                for (assigns) |as| if (std.meta.eql(guid(get(as, "defID")), def)) {
                    try m.assign(&p.props, bp, as, str(get(ref, "componentPropNodeField")) orelse "", name);
                };
            }
            var child_assigns: []const Value = assigns;
            if (std.mem.eql(u8, bp.node.type, "INSTANCE")) child_assigns = &.{};
            for (overrides) |o| if (pathIs(o, full)) {
                try m.override(&p.props, bp, o, name);
                // Assignments to a nested instance's properties.
                if (get(o, "componentPropAssignments")) |a| child_assigns = items(a);
            };

            const o = try block.child(m.a, bp.ident);
            o.props.merge(p.props.diff(bp.props));
            p.children = try m.applyParts(bp.children, full, overrides, derived, child_assigns, xf, box, o);
        }
        // Overrides of layers this level doesn't have.
        if (path.len == 0) for (overrides) |o| {
            const guids = items(get(get(o, "guidPath"), "guids"));
            if (guids.len == 0 or m.findPath(base, guids)) continue;
            // An override of the instance itself is already on its node.
            if (guids.len == 1 and m.layers.get(guid(guids[0]) orelse continue) != null and
                std.mem.eql(u8, m.layers.get(guid(guids[0]).?).?.node.type, "SYMBOL")) continue;
            try m.note(.unmatched_overrides, "");
        };
        return out;
    }

    /// Whether `guids` names a part in `parts`.
    fn findPath(m: *Mapper, parts: []const Part, guids: []const Value) bool {
        const g = guid(guids[0]) orelse return false;
        for (parts) |p| if (std.meta.eql(keyOf(p.node), g)) {
            return guids.len == 1 or m.findPath(p.children, guids[1..]);
        };
        return false;
    }

    /// Applies an instance override to a part's fields.
    fn override(m: *Mapper, p: *Props, bp: Part, o: Value, name: []const u8) Allocator.Error!void {
        if (get(o, "overriddenSymbolID") != null) try m.note(.swaps, name);
        if (boolean(get(o, "visible"))) |v| p.visible = v;
        if (num(get(o, "opacity"))) |v| p.opacity = std.math.clamp(v, 0, 1);
        if (get(o, "fillPaints") != null) p.fill = try m.fillOf(o, "fillPaints", "styleIdForFill", "inheritFillStyleID", name, .extra_fills);
        if (get(o, "strokePaints") != null) {
            const stroke = try m.fillOf(o, "strokePaints", "styleIdForStrokeFill", "inheritFillStyleIDForStroke", name, .extra_strokes);
            p.stroke = stroke;
            if (stroke.color != null and (p.stroke_width orelse 0) == 0) p.stroke_width = round(@max(0, num(get(bp.node.fields, "strokeWeight")) orelse 1));
        }
        if (num(get(o, "strokeWeight"))) |v| if (p.stroke != null and p.stroke.?.color != null) {
            p.stroke_width = round(@max(0, v));
        };
        if (bp.kind == .rect) if (num(get(o, "cornerRadius"))) |v| {
            p.corner_radius = round(@max(0, v));
        };
        if (bp.kind == .text) {
            if (str(get(get(o, "textData"), "characters"))) |c| p.contents = try clean(m.a, c, null);
            if (num(get(o, "fontSize"))) |v| if (v > 0) {
                p.font_size = round(v);
            };
            if (str(get(o, "textAlignHorizontal"))) |h| p.text_align = alignOf(h);
        }
    }

    /// Applies a component property assignment to the field it is bound to.
    fn assign(m: *Mapper, p: *Props, bp: Part, as: Value, field: []const u8, name: []const u8) Allocator.Error!void {
        const value = get(as, "value");
        const var_value = get(get(get(as, "varValue"), "value"), "value") orelse get(get(as, "varValue"), "value");
        if (std.mem.eql(u8, field, "TEXT_DATA")) {
            if (bp.kind != .text) return;
            const c = str(get(get(value, "textValue"), "characters")) orelse
                str(get(get(var_value, "textDataValue"), "characters")) orelse return;
            p.contents = try clean(m.a, c, null);
        } else if (std.mem.eql(u8, field, "VISIBLE")) {
            p.visible = boolean(get(value, "boolValue")) orelse boolean(get(var_value, "boolValue")) orelse return;
        } else if (std.mem.eql(u8, field, "OVERRIDDEN_SYMBOL_ID")) {
            try m.note(.swaps, name);
        }
    }
};

fn alignOf(h: []const u8) TextAlign {
    return if (std.mem.eql(u8, h, "CENTER")) .center else if (std.mem.eql(u8, h, "RIGHT")) .right else .left;
}

/// Whether an override or derived entry's guid path is `path`.
fn pathIs(o: Value, path: []const Guid) bool {
    const guids = items(get(get(o, "guidPath"), "guids"));
    if (guids.len != path.len) return false;
    for (guids, path) |g, p| if (!std.meta.eql(guid(g), p)) return false;
    return true;
}

// ---- converting -------------------------------------------------------------

/// Writes the version 2 source text for `file`, header included.
fn convert(a: Allocator, file: *const fig.File, report: *Report, w: *Io.Writer) (Error || Allocator.Error)!void {
    var m: Mapper = .{ .a = a, .file = file, .report = report };
    try m.index();
    const root = file.root() orelse return error.NothingToImport;

    // Pages left to right, each moved so its layers start at the margin.
    var x: f32 = margin;
    var bottom: f32 = margin;
    var background: ?Color = null;
    for (file.children(root)) |page| {
        if (!std.mem.eql(u8, page.type, "CANVAS")) continue;
        // Library components live on internal pages; `component` maps
        // the ones instances use.
        if (boolean(get(page.fields, "internalOnly")) == true) continue;
        const kids = file.children(page);
        var bounds: ?Box = null;
        for (kids) |k| {
            if (std.mem.eql(u8, k.type, "SLICE")) continue;
            const w_, const h_ = sizeOf(k.fields);
            const b = Affine.of(get(k.fields, "transform")).box(w_, h_);
            bounds = if (bounds) |u| boxUnion(u, b) else b;
        }
        const name = try clean(a, str(get(page.fields, "name")) orelse "Page", 40);
        const bb = bounds orelse {
            report.empty_pages += 1;
            continue;
        };
        if (background == null) {
            if (get(page.fields, "backgroundColor")) |c| background = colorOf(c, 1);
        }
        const index = report.pages.items.len;
        try report.pages.append(a, name);
        const shift: Affine = .{ .tx = x - bb.x, .ty = margin - bb.y };
        for (kids) |k| if (try m.layer(k, null, shift, 0, index)) |l| try m.tops.append(a, l);
        x += bb.w + page_gap;
        bottom = @max(bottom, margin + bb.h);
    }

    var i: usize = 0;
    while (i < m.instances.items.len) : (i += 1) try m.resolve(m.instances.items[i]);
    for (m.instances.items) |l| if (l.base) |b| if (!b.area and b.parent != null) {
        b.area = true;
        b.slot = true;
        b.area_ident = try m.identFor(&m.top_names, b.name, "component");
        report.hoisted += 1;
        try m.area.append(a, b);
    };
    if (m.tops.items.len == 0 and m.area.items.len == 0) return error.NothingToImport;

    // The components area: one column right of the pages.
    var area_x: f32 = x;
    var area_y: f32 = margin;
    var area_w: f32 = 0;
    for (m.area.items) |l| {
        area_w = @max(area_w, l.box.w);
        area_y += l.box.h + margin;
    }
    if (m.area.items.len > 0) {
        bottom = @max(bottom, area_y - margin);
        area_x = x;
        x += area_w + page_gap;
    }

    try w.print("{s} {d}\n\n", .{ storage.magic, storage.format_version });
    try w.writeAll("// Imported from Figma. ");
    try report.writeSummary(w);
    try w.writeAll("\n");
    var notes: Io.Writer.Allocating = .init(a);
    try report.writeNotes(&notes.writer);
    var lines = std.mem.splitScalar(u8, notes.written(), '\n');
    while (lines.next()) |line| if (line.len > 0) try w.print("// {s}\n", .{line});

    if (m.tokens.items.len > 0) {
        try w.writeAll("colors = tokens {\n");
        for (m.tokens.items) |t| {
            try w.print("  {s}: ", .{t.ident});
            try writeColor(w, t.color);
            try w.writeAll("\n");
        }
        try w.writeAll("}\n");
    }
    try w.print("\nartboard {{width: {d}, height: {d}, background: ", .{ round(x - page_gap + margin), round(bottom + margin) });
    try writeColor(w, background orelse default_background);
    try w.writeAll("}\n");

    var wr: Writer = .{ .m = &m, .w = w };
    for (m.tops.items) |l| try wr.layer(l, 0, null);
    var y: f32 = margin;
    for (m.area.items) |l| {
        try wr.areaCopy(l, area_x, y);
        y += l.box.h + margin;
    }
}

fn boxUnion(a: Box, b: Box) Box {
    const x0 = @min(a.x, b.x);
    const y0 = @min(a.y, b.y);
    return .{ .x = x0, .y = y0, .w = @max(a.x + a.w, b.x + b.w) - x0, .h = @max(a.y + a.h, b.y + b.h) - y0 };
}

fn writeColor(w: *Io.Writer, c: ?Color) Io.Writer.Error!void {
    const v = c orelse return w.writeAll("none");
    try w.print("#{X:0>2}{X:0>2}{X:0>2}", .{ v.r, v.g, v.b });
    if (v.a != 255) try w.print("{X:0>2}", .{v.a});
}

fn writeString(w: *Io.Writer, s: []const u8) Io.Writer.Error!void {
    try w.writeByte('"');
    for (s) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\t' => try w.writeAll("\\t"),
        '\r' => try w.writeAll("\\r"),
        else => try w.writeByte(c),
    };
    try w.writeByte('"');
}

const Writer = struct {
    m: *Mapper,
    w: *Io.Writer,

    fn indent(wr: *Writer, n: usize) Io.Writer.Error!void {
        try wr.w.splatByteAll(' ', n * 2);
    }

    /// The identifier instances use for a component.
    fn topIdent(l: *const Layer) []const u8 {
        return if (l.area) l.area_ident else l.ident;
    }

    fn layer(wr: *Writer, l: *Layer, depth: usize, _: ?*Layer) Io.Writer.Error!void {
        const w = wr.w;
        try wr.indent(depth);
        if (l.slot) {
            // The component moved to the components area; its place
            // shows an instance of it.
            try w.print("{s} = frame : {s} {{\n", .{ l.ident, l.area_ident });
            try wr.props(.{ .left = l.full.left, .top = l.full.top }, l, depth + 1);
            try wr.indent(depth);
            return w.writeAll("}\n");
        }
        const exported = depth == 0 and std.mem.eql(u8, l.node.type, "SYMBOL");
        try w.print("{s}{s} = {s}", .{ if (exported) "export " else "", l.ident, kindText(l.kind) });
        if (l.base) |b| {
            try w.print(" : {s} {{\n", .{topIdent(b)});
            var p = l.full.diff(b.full);
            p.left = l.full.left;
            p.top = l.full.top;
            try wr.props(p, l, depth + 1);
            for (l.overrides.children.items) |o| try wr.overrideBlock(o, depth + 1);
        } else {
            try w.writeAll(" {\n");
            try wr.props(l.full.withoutDefaults(), l, depth + 1);
            for (l.children.items) |c| try wr.layer(c, depth + 1, l);
        }
        try wr.indent(depth);
        try w.writeAll("}\n");
    }

    /// A component in the components area, at `x`, `y` on the artboard.
    fn areaCopy(wr: *Writer, l: *Layer, x: f32, y: f32) Io.Writer.Error!void {
        const w = wr.w;
        try w.print("export {s} = frame {{\n", .{l.area_ident});
        var p = l.full.withoutDefaults();
        p.left = round(x);
        p.top = round(y);
        // A library component keeps its own name; a copy names itself
        // after the original so the layer list shows them as one.
        try wr.propsNamed(p, l.name, l.area_ident, 1);
        for (l.children.items) |c| try wr.layer(c, 1, l);
        try w.writeAll("}\n");
    }

    fn overrideBlock(wr: *Writer, o: *Override, depth: usize) Io.Writer.Error!void {
        if (empty(o)) return;
        try wr.indent(depth);
        try wr.w.print("{s} {{\n", .{o.ident});
        try wr.propsNamed(o.props, "", "", depth + 1);
        for (o.children.items) |c| try wr.overrideBlock(c, depth + 1);
        try wr.indent(depth);
        try wr.w.writeAll("}\n");
    }

    fn empty(o: *const Override) bool {
        inline for (@typeInfo(Props).@"struct".field_names) |fname| if (@field(o.props, fname) != null) return false;
        for (o.children.items) |c| if (!empty(c)) return false;
        return true;
    }

    fn props(wr: *Writer, p: Props, l: *const Layer, depth: usize) Io.Writer.Error!void {
        return wr.propsNamed(p, l.name, l.ident, depth);
    }

    /// One property per line, in the order `source.zig` writes them.
    fn propsNamed(wr: *Writer, p: Props, name: []const u8, ident: []const u8, depth: usize) Io.Writer.Error!void {
        const w = wr.w;
        if (name.len > 0 and !std.mem.eql(u8, name, ident)) {
            try wr.indent(depth);
            try w.writeAll("name: ");
            try writeString(w, name);
            try w.writeAll("\n");
        }
        const sizes = .{ .{ "left", p.left }, .{ "top", p.top }, .{ "width", p.width }, .{ "height", p.height } };
        inline for (sizes) |kv| if (kv[1]) |v| {
            try wr.indent(depth);
            try w.print(kv[0] ++ ": {d}\n", .{v});
        };
        if (p.contents) |c| {
            try wr.indent(depth);
            try w.writeAll("contents: ");
            try writeString(w, c);
            try w.writeAll("\n");
        }
        if (p.font_size) |v| {
            try wr.indent(depth);
            try w.print("font-size: {d}\n", .{v});
        }
        if (p.text_align) |v| {
            try wr.indent(depth);
            try w.print("align: .{t}\n", .{v});
        }
        inline for (.{ .{ "fill", p.fill }, .{ "stroke", p.stroke } }) |kv| if (kv[1]) |f| {
            try wr.indent(depth);
            try w.writeAll(kv[0] ++ ": ");
            if (f.token) |t| try w.print("colors.{s}", .{t}) else try writeColor(w, f.color);
            try w.writeAll("\n");
        };
        const rest = .{ .{ "stroke-width", p.stroke_width }, .{ "opacity", p.opacity }, .{ "corner-radius", p.corner_radius } };
        inline for (rest) |kv| if (kv[1]) |v| {
            try wr.indent(depth);
            try w.print(kv[0] ++ ": {d}\n", .{round(v)});
        };
        inline for (.{ .{ "visible", p.visible }, .{ "locked", p.locked } }) |kv| if (kv[1]) |v| {
            try wr.indent(depth);
            try w.print(kv[0] ++ ": {}\n", .{v});
        };
    }
};

fn kindText(k: Kind) []const u8 {
    return switch (k) {
        .rect => "frame",
        .ellipse => "ellipse",
        .text => "text",
        .vector => "vector",
    };
}

// ---- tests ---------------------------------------------------------------

const testing = std.testing;
const Document = document.Document;
const Shape = document.Shape;

/// The shape named `name` whose parent is named `parent`, or that has no
/// parent when `parent` is null.
fn shapeIn(doc: *Document, parent: ?[]const u8, name: []const u8) !*Shape {
    for (doc.shapes.items) |*s| {
        if (!std.mem.eql(u8, s.name, name)) continue;
        const p = if (s.parent) |id| doc.find(id).?.name else null;
        if (parent == null and p == null) return s;
        if (parent != null and p != null and std.mem.eql(u8, parent.?, p.?)) return s;
    }
    return error.TestShapeMissing;
}

fn reopen(gpa: Allocator, opened: *storage.Opened) !storage.Opened {
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try storage.save(&opened.doc, opened.source, &out.writer);
    return storage.open(gpa, out.written(), null);
}

// structure.fig, from fig2sketch's tests (MIT): component "Component 1"
// (a rectangle and the text "ABC") inside the frame "Symbols and images",
// with the instances "Component 2", which overrides the text with "XYZ",
// and "Component 3", which fills the rectangle red.
test "a Figma file imports with its layout, components and overrides" {
    const gpa = testing.allocator;
    var im = try importBytes(gpa, @embedFile("testdata/fig/structure.fig"));
    defer im.deinit();
    const doc = &im.opened.doc;

    // Positions relative to the parent frame, as Figma's transforms give them.
    const frame = try shapeIn(doc, null, "Symbols and images");
    const second = try shapeIn(doc, "Symbols and images", "Component 2");
    const third = try shapeIn(doc, "Symbols and images", "Component 3");
    try testing.expectEqual(@as(f32, 56), second.x - frame.x);
    try testing.expectEqual(@as(f32, 131), second.y - frame.y);
    try testing.expectEqual(@as(f32, 216), third.y - frame.y);
    try testing.expectEqual(@as(f32, 106), third.w);
    const label = try shapeIn(doc, "Component 3", "ABC");
    try testing.expectEqual(@as(f32, 53), label.x - third.x);
    try testing.expectEqual(@as(f32, 15), label.y - third.y);
    try testing.expectEqual(@as(f32, 12), label.font_size);

    try testing.expectEqualStrings("XYZ", (try shapeIn(doc, "Component 2", "ABC")).text);
    try testing.expectEqualStrings("ABC", label.text);
    try testing.expectEqual(Color.hex(0xFF0000), (try shapeIn(doc, "Component 3", "Rectangle 1")).fill.?);
    // The component sits right of the page; its place shows an instance.
    const component = try shapeIn(doc, null, "Component 1");
    try testing.expect(component.x > frame.x + frame.w);
    try testing.expectEqual(Color.hex(0xD9D9D9), (try shapeIn(doc, "Component 1", "Rectangle 1")).fill.?);
    _ = try shapeIn(doc, "Symbols and images", "Component 1");

    const r = &im.report;
    try testing.expectEqual(@as(usize, 1), r.pages.items.len);
    try testing.expectEqual(@as(u32, 1), r.components);
    try testing.expectEqual(@as(u32, 2), r.instances);
    try testing.expectEqual(@as(u32, 1), r.hoisted);
    try testing.expectEqual(@as(u32, 2), r.counts.get(.images));
    try testing.expectEqual(@as(u32, 8), r.counts.get(.vectors));

    // Editing the component reaches the instance that doesn't override the
    // text, after saving and reopening as well.
    const text_id = for (doc.shapes.items) |sh| {
        if (sh.parent == component.id and sh.kind == .text) break sh.id;
    } else return error.TestShapeMissing;
    try doc.setText(text_id, "Hello");
    var again = try reopen(gpa, &im.opened);
    defer again.deinit();
    try testing.expectEqualStrings("Hello", (try shapeIn(&again.doc, "Component 3", "ABC")).text);
    try testing.expectEqualStrings("XYZ", (try shapeIn(&again.doc, "Component 2", "ABC")).text);
    try testing.expectEqual(doc.shapes.items.len, again.doc.shapes.items.len);
}

test "the notes say what the import couldn't keep, at the top of the design" {
    const gpa = testing.allocator;
    var im = try importBytes(gpa, @embedFile("testdata/fig/structure.fig"));
    defer im.deinit();
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try storage.save(&im.opened.doc, im.opened.source, &out.writer);
    const text = out.written();
    try testing.expect(std.mem.startsWith(u8, text, "kannwas 2\n\n// Imported from Figma. Imported 1 page with "));
    try testing.expect(std.mem.find(u8, text, "// 2 image fills are gray") != null);
    try testing.expect(std.mem.find(u8, text, "// 8 vector shapes") != null);
    try testing.expect(std.mem.find(u8, text, "but not its font: Inter.") != null);
}

test "pages sit left to right" {
    const gpa = testing.allocator;
    var im = try importBytes(gpa, @embedFile("testdata/fig/prototyping.fig"));
    defer im.deinit();
    const pages = im.report.pages.items;
    try testing.expectEqual(@as(usize, 2), pages.len);
    try testing.expectEqualStrings("Scrolling", pages[0]);
    try testing.expectEqualStrings("Overlays", pages[1]);
    // Every layer of the second page is right of every layer of the first,
    // which holds only "Frame 1" and "Overlay centre".
    const doc = &im.opened.doc;
    var first_right: f32 = 0;
    var second_left: f32 = std.math.inf(f32);
    var second: usize = 0;
    for (doc.shapes.items) |s| {
        if (s.parent != null) continue;
        if (std.mem.eql(u8, s.name, "Frame 1") or std.mem.eql(u8, s.name, "Overlay centre")) {
            first_right = @max(first_right, s.x + s.w);
        } else {
            second_left = @min(second_left, s.x);
            second += 1;
        }
    }
    try testing.expectEqual(@as(usize, 16), second);
    try testing.expect(first_right + page_gap <= second_left + 0.01);
    try testing.expect(doc.width >= 2 * margin + first_right);
}

test "files that aren't Figma files are refused" {
    try testing.expectError(error.NotFigFile, importBytes(testing.allocator, "kannwas 2\n"));
    var buf: [80]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try printReason(&w, error.NothingToImport);
    try testing.expectEqualStrings("has no layers to import", w.buffered());
}

test "identifiers are unique, valid and keep names readable" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var report: Report = .{};
    var m: Mapper = .{ .a = arena.allocator(), .file = undefined, .report = &report };
    var scope: std.StringHashMapUnmanaged(void) = .empty;
    try testing.expectEqualStrings("Card-title", try m.identFor(&scope, "Card / title", "x"));
    try testing.expectEqualStrings("Card-title-2", try m.identFor(&scope, "Card: title", "x"));
    try testing.expectEqualStrings("_9-99", try m.identFor(&scope, "9.99", "x"));
    try testing.expectEqualStrings("text", try m.identFor(&scope, "✨", "text"));
    try testing.expectEqualStrings("colors-layer", try m.identFor(&m.top_names, "colors", "x"));
    try testing.expectEqualStrings("a\u{FFFD}b", try clean(arena.allocator(), "a\xffb", null));
    try testing.expectEqualStrings("line one…", try clean(arena.allocator(), "line\none two", 8));
}
