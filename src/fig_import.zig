//! Imports Figma `.fig` files as editable designs.
//!
//! `fig.zig` decodes the file. This module maps its node tree to version 2
//! source text (see `source.zig`) and opens that text the way a `.kw`
//! file opens, so an import gets nesting and components like any design and
//! saves the same way. The `.fig` itself is only read.
//!
//! - Each Figma page becomes a page of the design, in the order Figma lists
//!   them, with an artboard around its layers in the page's background.
//! - Frames, groups, sections and rectangles become frames, ellipses
//!   ellipses and text text, nested as in Figma, with each layer's bounding
//!   box as its geometry. Frames clip their content as in Figma.
//! - Vectors, lines, boolean shapes, stars and polygons become vector
//!   layers with the outline Figma stores for them, as do rectangles and
//!   ellipses that are rotated, arcs or have different corner radii.
//!   Their points are mapped through every transform above them, so
//!   rotated and flipped vectors keep their look.
//! - PNG and JPEG image fills become `images` string tokens holding `data:`
//!   URLs. A cropped image becomes a clipping frame with the whole picture
//!   in it.
//! - Text keeps its font family, weight and letter spacing; a drop shadow
//!   keeps its color, offset and blur.
//! - Components become top-level layers and instances refer to them, with
//!   overrides, component properties and resized parts as override blocks.
//!   Components that instances use but that sit inside a frame, or come
//!   from a library, are drawn on a page of their own, Components; a
//!   nested one's place shows an instance of it.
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
const ImageFit = document.ImageFit;
const path_data = @import("path.zig");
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
        if (r.empty_pages > 0) try w.print("{d} empty {s} left out.\n", .{ r.empty_pages, plural(r.empty_pages, "page was", "pages were") });
        if (r.tokens > 0) try w.print("{d} color {s} became colors tokens.\n", .{ r.tokens, plural(r.tokens, "style", "styles") });
        if (r.hoisted > 0) try w.print("{d} {s} on the Components page, where editing {s} changes every instance; {s} original {s} instances.\n", .{ r.hoisted, plural(r.hoisted, "component inside a frame sits", "components inside frames sit"), plural(r.hoisted, "it", "them"), plural(r.hoisted, "its", "their"), plural(r.hoisted, "place shows", "places show") });
        if (r.library > 0) try w.print("{d} library {s} on the Components page.\n", .{ r.library, plural(r.library, "component sits", "components sit") });
        for (std.enums.values(Loss)) |loss| {
            const n = r.counts.get(loss);
            if (n == 0) continue;
            const one = n == 1;
            switch (loss) {
                .vectors => try w.print("{d} vector {s} no outline in the file and {s} nothing", .{ n, if (one) "shape has" else "shapes have", if (one) "draws" else "draw" }),
                .images => try w.print("{d} image {s} gray", .{ n, if (one) "fill is" else "fills are" }),
                .gradients => try w.print("{d} gradient {s} their first color", .{ n, if (one) "fill uses" else "fills use" }),
                .extra_fills => try w.print("{d} {s} more than one fill and {s} only the top one", .{ n, if (one) "layer had" else "layers had", if (one) "keeps" else "keep" }),
                .extra_strokes => try w.print("{d} {s} more than one stroke and {s} only the top one", .{ n, if (one) "layer had" else "layers had", if (one) "keeps" else "keep" }),
                .effects => try w.print("{d} {s} inner shadows, blurs, spread or several shadows, which were dropped", .{ n, if (one) "layer has" else "layers have" }),
                .rotation => try w.print("{d} rotated or flipped {s} upright in {s} bounding box", .{ n, if (one) "layer is" else "layers are", if (one) "its" else "their" }),
                .auto_layout => try w.print("{d} auto layout {s} {s} children where Figma put them but no longer {s} them out", .{ n, plural(n, "frame", "frames"), if (one) "keeps its" else "keep their", if (one) "lays" else "lay" }),
                .fonts => try w.print("Italic text is upright", .{}),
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
    return importDecoded(gpa, &file);
}

/// Imports a decoded `.fig` file, which may be freed on return.
fn importDecoded(gpa: Allocator, file: *const fig.File) Error!Imported {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    var report: Report = .{};
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    convert(arena.allocator(), file, &report, &out.writer) catch |e| switch (e) {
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

    fn identity(t: Affine) bool {
        return std.meta.eql(t, Affine{});
    }

    fn asPath(t: Affine) path_data.Affine {
        return .{ .a = t.a, .b = t.b, .c = t.c, .d = t.d, .tx = t.tx, .ty = t.ty };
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
    path: ?[]const u8 = null,
    contents: ?[]const u8 = null,
    font_family: ?[]const u8 = null,
    font_size: ?f32 = null,
    font_weight: ?f32 = null,
    letter_spacing: ?f32 = null,
    text_align: ?TextAlign = null,
    fill: ?Fill = null,
    stroke: ?Fill = null,
    stroke_width: ?f32 = null,
    stroke_dash: ?f32 = null,
    stroke_gap: ?f32 = null,
    opacity: ?f32 = null,
    corner_radius: ?f32 = null,
    clip: ?bool = null,
    /// The `images` token of the picture.
    image: ?[]const u8 = null,
    image_fit: ?ImageFit = null,
    shadow: ?Fill = null,
    shadow_x: ?f32 = null,
    shadow_y: ?f32 = null,
    shadow_blur: ?f32 = null,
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
        if (out.stroke_dash == 0) out.stroke_dash = null;
        if (out.stroke_gap == 0) out.stroke_gap = null;
        if (out.opacity == 1) out.opacity = null;
        if (out.corner_radius == 0) out.corner_radius = null;
        if (out.clip == false) out.clip = null;
        if (out.image) |i| if (i.len == 0) {
            out.image = null;
        };
        if (out.image_fit == .cover) out.image_fit = null;
        if (out.font_family) |f| if (f.len == 0) {
            out.font_family = null;
        };
        if (out.font_size == 16) out.font_size = null;
        if (out.font_weight == 400) out.font_weight = null;
        if (out.letter_spacing == 0) out.letter_spacing = null;
        if (out.text_align == .left) out.text_align = null;
        if (out.shadow) |f| if (f.color == null) {
            out.shadow = null;
        };
        if (out.shadow_x == 0) out.shadow_x = null;
        if (out.shadow_y == 4) out.shadow_y = null;
        if (out.shadow_blur == 12) out.shadow_blur = null;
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
    /// A component written in the components area, on the Components page: a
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
const ImageToken = struct { ident: []const u8, url: []const u8 };

/// What a vector layer draws: its outline in the unit box of `box`.
const Vector = struct {
    box: Box,
    d: []const u8 = "",
    fill: Fill = .{ .color = null },
    stroke: Fill = .{ .color = null },
    width: f32 = 0,
    dash: f32 = 0,
    gap: f32 = 0,
};

/// A cropped picture: where the whole picture lies, from 0 to 1 across
/// the layer that shows part of it.
const Crop = struct { ident: []const u8, x0: f32, y0: f32, x1: f32, y1: f32 };

/// Figma's path blobs: a command byte (0 close, 1 move, 2 line, 3 quad,
/// 4 cubic) then its points as little-endian f32 pairs, in the node's own
/// coordinates. Stops at the first byte it doesn't know.
const Geometry = struct {
    bytes: []const u8,
    i: usize = 0,

    fn next(g: *Geometry) ?path_data.Segment {
        if (g.i >= g.bytes.len) return null;
        const cmd = g.bytes[g.i];
        const n: usize = switch (cmd) {
            0 => 0,
            1, 2 => 1,
            3 => 2,
            4 => 3,
            else => return null,
        };
        if (g.i + 1 + n * 8 > g.bytes.len) return null;
        var pts: [3]path_data.Point = undefined;
        for (0..n) |k| {
            const at = g.i + 1 + k * 8;
            pts[k] = .{ .x = float(g.bytes[at..][0..4]), .y = float(g.bytes[at + 4 ..][0..4]) };
        }
        g.i += 1 + n * 8;
        return switch (cmd) {
            0 => .close,
            1 => .{ .move = pts[0] },
            2 => .{ .line = pts[0] },
            3 => .{ .quad = .{ .c = pts[0], .p = pts[1] } },
            else => .{ .cubic = .{ .c1 = pts[0], .c2 = pts[1], .p = pts[2] } },
        };
    }

    fn float(b: *const [4]u8) f32 {
        const v: f32 = @bitCast(std.mem.readInt(u32, b, .little));
        return if (std.math.isFinite(v)) v else 0;
    }
};

fn mapSegment(seg: path_data.Segment, t: path_data.Affine) path_data.Segment {
    return switch (seg) {
        .move => |p| .{ .move = t.apply(p) },
        .line => |p| .{ .line = t.apply(p) },
        .quad => |q| .{ .quad = .{ .c = t.apply(q.c), .p = t.apply(q.p) } },
        .cubic => |c| .{ .cubic = .{ .c1 = t.apply(c.c1), .c2 = t.apply(c.c2), .p = t.apply(c.p) } },
        .close => .close,
    };
}

/// The map from the artboard to the unit box of `b`.
fn toUnit(b: Box) path_data.Affine {
    const sx: f32 = if (b.w > 0) 1 / b.w else 0;
    const sy: f32 = if (b.h > 0) 1 / b.h else 0;
    return .{ .a = sx, .d = sy, .tx = -b.x * sx, .ty = -b.y * sy };
}

/// CSS's weight for a font style name, such as 600 for "Semi Bold".
fn weightOfStyle(style: []const u8) f32 {
    // Longer names first: "Extra Bold" before "Bold".
    const names = [_]struct { []const u8, f32 }{
        .{ "Extra Light", 200 }, .{ "ExtraLight", 200 }, .{ "Ultra Light", 200 },
        .{ "Semi Bold", 600 },   .{ "SemiBold", 600 },   .{ "Demi Bold", 600 },
        .{ "Extra Bold", 800 },  .{ "ExtraBold", 800 },  .{ "Ultra Bold", 800 },
        .{ "Hairline", 100 },    .{ "Thin", 100 },       .{ "Light", 300 },
        .{ "Medium", 500 },      .{ "Bold", 700 },       .{ "Black", 900 },
        .{ "Heavy", 900 },
    };
    for (names) |n| if (std.ascii.findIgnoreCase(style, n[0]) != null) return n[1];
    return 400;
}

/// Deeper layers are left out: `source.zig` refuses nesting past 64.
const max_depth = 60;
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
    /// Components drawn on the Components page, in the order they were found.
    area: std.ArrayList(*Layer) = .empty,
    tokens: std.ArrayList(Token) = .empty,
    token_names: std.StringHashMapUnmanaged(void) = .empty,
    token_of_style: std.AutoHashMapUnmanaged(Guid, ?[]const u8) = .empty,
    fonts: std.StringHashMapUnmanaged(void) = .empty,
    /// `images` tokens, and their identifiers by the picture's hex SHA-1.
    images: std.ArrayList(ImageToken) = .empty,
    image_names: std.StringHashMapUnmanaged(void) = .empty,
    image_of_hash: std.StringHashMapUnmanaged([]const u8) = .empty,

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
        var shape: Form = if (oneOf(t, &.{ "FRAME", "GROUP", "SECTION", "SYMBOL", "INSTANCE" }))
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
        const xf = to_artboard.then(Affine.of(get(f, "transform")));
        // Outlines a frame can't draw: rotated rectangles and ellipses,
        // rectangles with different corners, arcs and rings.
        if ((shape == .rect or shape == .ellipse) and items(get(f, "fillGeometry")).len > 0 and
            (xf.rotated() or (shape == .rect and mixedCorners(f)) or (shape == .ellipse and partialArc(f))))
            shape = .vector;
        const kind: Kind = switch (shape) {
            .ellipse => .ellipse,
            .text => .text,
            .vector, .line => .vector,
            else => .rect,
        };

        const w, const h = sizeOf(f);
        const weight = @max(0, num(get(f, "strokeWeight")) orelse 1);
        const vec: ?Vector = if (kind == .vector) try m.vector(f, shape == .line, xf, w, h, name) else null;
        const box = if (vec) |v| v.box else xf.box(w, h);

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
        var crop: ?Crop = null;
        if (vec) |v| {
            p.path = v.d;
            p.fill = v.fill;
            p.stroke = v.stroke;
            p.stroke_width = round(v.width);
            p.stroke_dash = v.dash;
            p.stroke_gap = v.gap;
        } else {
            crop = try m.fillsOf(f, &p, kind, name);
            const stroke = try m.fillOf(f, "strokePaints", "styleIdForStrokeFill", "inheritFillStyleIDForStroke", name, .extra_strokes);
            if (stroke.color != null and weight > 0) {
                p.stroke = stroke;
                p.stroke_width = round(weight);
            }
        }
        if (kind == .rect) {
            p.corner_radius = try m.radius(f, name);
            p.clip = crop != null or clipsContent(node);
        }
        if (kind == .text) try m.text(f, &p, name);
        try m.effects(f, &p, kind, name);
        // Vectors keep their turn in their outline; a frame that draws
        // nothing of its own only passes it on to its children.
        const draws = p.fill.?.color != null or p.stroke.?.color != null or hasImage(p);
        if (kind != .vector and draws and xf.rotated() and !(parent != null and parent.?.xf.rotated())) try m.note(.rotation, name);
        if (str(get(f, "stackMode"))) |mode| if (!std.mem.eql(u8, mode, "NONE")) try m.note(.auto_layout, name);
        if (boolean(get(f, "mask")) == true) try m.note(.masks, name);
        if (str(get(f, "blendMode"))) |mode| if (!oneOf(mode, &.{ "NORMAL", "PASS_THROUGH" })) try m.note(.blend_modes, name);
        l.full = p;
        if (crop) |c| try m.cropChild(l, c);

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

    /// The bytes of the blob a `commandsBlob` names.
    fn blob(m: *Mapper, at: ?Value) ?[]const u8 {
        const i = (at orelse return null).asUint() orelse return null;
        const blobs = items(m.file.message.get("blobs"));
        if (i >= blobs.len) return null;
        return switch (get(blobs[i], "bytes") orelse return null) {
            .bytes => |b| b,
            else => null,
        };
    }

    /// The outline of Figma geometry (`fillGeometry`, `strokeGeometry`)
    /// mapped by `xf`, as path data in the unit box of its bounds joined
    /// with `node_box`; null when it has no points.
    fn outline(m: *Mapper, geometry: []const Value, xf: Affine, node_box: Box) Allocator.Error!?struct { d: []const u8, box: Box } {
        var segments: std.ArrayList(path_data.Segment) = .empty;
        var lo: path_data.Point = .{ .x = std.math.inf(f32), .y = std.math.inf(f32) };
        var hi: path_data.Point = .{ .x = -std.math.inf(f32), .y = -std.math.inf(f32) };
        for (geometry) |g| {
            var it: Geometry = .{ .bytes = m.blob(get(g, "commandsBlob")) orelse continue };
            while (it.next()) |raw| {
                const seg = mapSegment(raw, xf.asPath());
                var buf: [3]path_data.Point = undefined;
                const pts: []const path_data.Point = switch (seg) {
                    .move, .line => |pt| blk: {
                        buf[0] = pt;
                        break :blk buf[0..1];
                    },
                    .quad => |q| blk: {
                        buf[0..2].* = .{ q.c, q.p };
                        break :blk buf[0..2];
                    },
                    .cubic => |c| blk: {
                        buf = .{ c.c1, c.c2, c.p };
                        break :blk buf[0..3];
                    },
                    .close => buf[0..0],
                };
                for (pts) |pt| {
                    lo = .{ .x = @min(lo.x, pt.x), .y = @min(lo.y, pt.y) };
                    hi = .{ .x = @max(hi.x, pt.x), .y = @max(hi.y, pt.y) };
                }
                try segments.append(m.a, seg);
            }
        }
        if (segments.items.len == 0 or lo.x > hi.x) return null;
        const box = boxUnion(.{ .x = lo.x, .y = lo.y, .w = hi.x - lo.x, .h = hi.y - lo.y }, node_box);
        var out: Io.Writer.Allocating = .init(m.a);
        for (segments.items) |seg| path_data.writeSegment(&out.writer, seg, toUnit(box), 5) catch return error.OutOfMemory;
        return .{ .d = out.written(), .box = box };
    }

    /// The outline, paints and dashes of a vector, or of a line when
    /// `line`, which strokes the segment from its start along its width.
    fn vector(m: *Mapper, f: Value, line: bool, xf: Affine, w: f32, h: f32, name: []const u8) Allocator.Error!Vector {
        const weight = @max(0, num(get(f, "strokeWeight")) orelse 1);
        const stroke = try m.fillOf(f, "strokePaints", "styleIdForStrokeFill", "inheritFillStyleIDForStroke", name, .extra_strokes);
        const stroked = stroke.color != null and weight > 0;
        var v: Vector = .{ .box = xf.box(w, h) };
        var dashed = stroked;
        if (line) {
            const a = xf.asPath().apply(.{ .x = 0, .y = 0 });
            const b = xf.asPath().apply(.{ .x = w, .y = 0 });
            var box: Box = .{ .x = @min(a.x, b.x), .y = @min(a.y, b.y), .w = @abs(b.x - a.x), .h = @abs(b.y - a.y) };
            // Room across the line for its stroke.
            if (box.h < weight) {
                box.y -= (weight - box.h) / 2;
                box.h = weight;
            }
            if (box.w < weight) {
                box.x -= (weight - box.w) / 2;
                box.w = weight;
            }
            var out: Io.Writer.Allocating = .init(m.a);
            const t = toUnit(box);
            path_data.writeSegment(&out.writer, .{ .move = t.apply(a) }, .{}, 5) catch return error.OutOfMemory;
            path_data.writeSegment(&out.writer, .{ .line = t.apply(b) }, .{}, 5) catch return error.OutOfMemory;
            v.box = box;
            v.d = out.written();
            if (stroked) {
                v.stroke = stroke;
                v.width = weight;
            }
        } else {
            const fill = try m.fillOf(f, "fillPaints", "styleIdForFill", "inheritFillStyleID", name, .extra_fills);
            const stroke_geometry = items(get(f, "strokeGeometry"));
            // An outline only: Figma's outline of the stroke, filled, keeps
            // its caps, joins, alignment and dashes.
            const only_stroke = fill.color == null and stroked and stroke_geometry.len > 0;
            const geometry = if (only_stroke) stroke_geometry else items(get(f, "fillGeometry"));
            if (try m.outline(geometry, xf, v.box)) |o| {
                v.d = o.d;
                v.box = o.box;
            } else if (fill.color != null or stroked) try m.note(.vectors, name);
            if (only_stroke) {
                v.fill = stroke;
                dashed = false;
            } else {
                v.fill = fill;
                if (stroked) {
                    v.stroke = stroke;
                    v.width = weight;
                }
            }
        }
        const dashes = items(get(f, "dashPattern"));
        if (dashed and dashes.len >= 2) {
            v.dash = round(@max(0, num(dashes[0]) orelse 0));
            v.gap = round(@max(0, num(dashes[1]) orelse 0));
        }
        return v;
    }

    /// The fill of a frame, rectangle or ellipse, with its picture when the
    /// top paint is a PNG or JPEG image; a cropped picture when the layer
    /// must show part of it, for `cropChild`.
    fn fillsOf(m: *Mapper, f: Value, p: *Props, kind: Kind, name: []const u8) Allocator.Error!?Crop {
        const list = items(get(f, "fillPaints"));
        var top: ?usize = null;
        var shown: usize = 0;
        for (list, 0..) |pt, i| if (boolean(get(pt, "visible")) != false) {
            top = i;
            shown += 1;
        };
        if (kind == .rect or kind == .ellipse) {
            p.image = "";
            p.image_fit = .cover;
        }
        image: {
            if (kind != .rect and kind != .ellipse) break :image;
            const i = top orelse break :image;
            const pt = list[i];
            if (!is(get(pt, "type"), "IMAGE")) break :image;
            const ident = try m.imageFor(pt, name) orelse break :image;
            // What shows through the picture: the paint under it.
            p.fill = .{ .color = try paintOf(m, list[0..i], name, .extra_fills) };
            // Alone, the picture's opacity is the layer's.
            if (shown == 1) p.opacity = round((p.opacity orelse 1) * std.math.clamp(num(get(pt, "opacity")) orelse 1, 0, 1));
            const mode = str(get(pt, "imageScaleMode")) orelse "FILL";
            p.image_fit = if (std.mem.eql(u8, mode, "FIT")) .contain else if (std.mem.eql(u8, mode, "STRETCH")) .stretch else .cover;
            if (std.mem.eql(u8, mode, "TILE")) try m.note(.images, name);
            if (std.mem.eql(u8, mode, "STRETCH")) {
                // Figma's crop maps the layer's unit box into the picture's.
                const t = Affine.of(get(pt, "transform"));
                if (!t.identity() and !t.rotated() and t.a > 1e-3 and t.d > 1e-3) {
                    if (kind == .rect) return .{ .ident = ident, .x0 = -t.tx / t.a, .y0 = -t.ty / t.d, .x1 = (1 - t.tx) / t.a, .y1 = (1 - t.ty) / t.d };
                    p.image_fit = .cover;
                }
            }
            p.image = ident;
            return null;
        }
        p.fill = try m.fillOf(f, "fillPaints", "styleIdForFill", "inheritFillStyleID", name, .extra_fills);
        return null;
    }

    /// A child that shows the whole cropped picture, which its frame cuts.
    fn cropChild(m: *Mapper, l: *Layer, c: Crop) Allocator.Error!void {
        const w = l.box.w;
        const h = l.box.h;
        const box: Box = .{ .x = l.box.x + c.x0 * w, .y = l.box.y + c.y0 * h, .w = (c.x1 - c.x0) * w, .h = (c.y1 - c.y0) * h };
        const child = try m.a.create(Layer);
        child.* = .{
            .node = l.node,
            .ident = try m.identFor(&l.names, "image", "image"),
            .name = try m.a.print("{s} image", .{l.name}),
            .kind = .rect,
            .full = .{
                .left = round(box.x - l.box.x),
                .top = round(box.y - l.box.y),
                .width = round(box.w),
                .height = round(box.h),
                .image = c.ident,
                .image_fit = .stretch,
                // A frame's opacity fades only its own paint, so the
                // picture needs the layer's as well.
                .opacity = l.full.opacity,
            },
            .parent = l,
            .box = box,
            .xf = l.xf,
            .depth = l.depth + 1,
            .page = l.page,
            .parts = &.{},
        };
        try l.children.append(m.a, child);
    }

    /// The `images` token of a paint's picture, made on first use; null
    /// when the file lacks it or it is neither PNG nor JPEG.
    fn imageFor(m: *Mapper, paint: Value, name: []const u8) Allocator.Error!?[]const u8 {
        const hash = switch (get(get(paint, "image"), "hash") orelse return null) {
            .bytes => |b| b,
            else => return null,
        };
        const bytes = m.file.imageByHash(hash) orelse return null;
        const mime = if (std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n"))
            "png"
        else if (std.mem.startsWith(u8, bytes, "\xff\xd8\xff"))
            "jpeg"
        else
            return null;
        const key = try m.a.print("{x}", .{hash});
        if (m.image_of_hash.get(key)) |ident| return ident;
        const ident = try m.identFor(&m.image_names, name, "image");
        const enc = std.base64.standard.Encoder;
        const prefix = try m.a.print("data:image/{s};base64,", .{mime});
        const url = try m.a.alloc(u8, prefix.len + enc.calcSize(bytes.len));
        @memcpy(url[0..prefix.len], prefix);
        _ = enc.encode(url[prefix.len..], bytes);
        try m.images.append(m.a, .{ .ident = ident, .url = url });
        try m.image_of_hash.put(m.a, key, ident);
        return ident;
    }

    /// The first drop shadow, which every layer but text can have. A frame
    /// that draws no fill casts the shadow of its content in Figma, which
    /// the editor can't draw.
    fn effects(m: *Mapper, f: Value, p: *Props, kind: Kind, name: []const u8) Allocator.Error!void {
        var dropped = false;
        const casts = kind != .text and (kind != .rect or p.fill.?.color != null or hasImage(p.*));
        for (items(get(f, "effects"))) |e| {
            if (boolean(get(e, "visible")) == false) continue;
            const ok = casts and p.shadow == null and is(get(e, "type"), "DROP_SHADOW") and (num(get(e, "spread")) orelse 0) == 0;
            if (!ok) {
                dropped = true;
                continue;
            }
            p.shadow = .{ .color = colorOf(get(e, "color"), 1) };
            p.shadow_x = round(num(get(get(e, "offset"), "x")) orelse 0);
            p.shadow_y = round(num(get(get(e, "offset"), "y")) orelse 0);
            p.shadow_blur = round(@max(0, num(get(e, "radius")) orelse 0));
        }
        if (dropped) try m.note(.effects, name);
    }

    fn fillOf(m: *Mapper, f: Value, paints_field: []const u8, style_id: []const u8, inherit_id: []const u8, name: []const u8, more: Loss) Allocator.Error!Fill {
        const color = try paintOf(m, items(get(f, paints_field)), name, more);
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
        try m.font(f, p);
        const spacing = get(f, "letterSpacing");
        const ls = num(get(spacing, "value")) orelse 0;
        p.letter_spacing = round(if (is(get(spacing, "units"), "PERCENT")) ls / 100 * p.font_size.? else ls);
        for (items(get(data, "characterStyleIDs"))) |id| if ((num(id) orelse 0) != 0) {
            try m.note(.mixed_text, name);
            break;
        };
    }

    /// A text's font family and weight; italics are noted.
    fn font(m: *Mapper, f: Value, p: *Props) Allocator.Error!void {
        const name = get(f, "fontName");
        const family = str(get(name, "family")) orelse return;
        const style = str(get(name, "style")) orelse "";
        p.font_family = try clean(m.a, family, 80);
        p.font_weight = weightOfStyle(style);
        for (items(get(get(f, "derivedTextData"), "fontMetaData"))) |md| if (num(get(md, "fontWeight"))) |wt| if (wt >= 1 and wt <= 1000) {
            p.font_weight = wt;
            break;
        };
        if (std.ascii.findIgnoreCase(style, "italic") != null or std.ascii.findIgnoreCase(style, "oblique") != null) {
            const key = try m.a.print("{s} {s}", .{ family, style });
            if (!m.fonts.contains(key)) {
                try m.fonts.put(m.a, key, {});
                try m.note(.fonts, key);
            }
        }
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
        for ([_][]const u8{ "artboard", "export", "import", "none", "true", "false", "colors", "images" }) |r| {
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
        if (get(o, "fillPaints") != null) {
            if (bp.kind == .vector) {
                p.fill = try m.fillOf(o, "fillPaints", "styleIdForFill", "inheritFillStyleID", name, .extra_fills);
            } else if (try m.fillsOf(o, p, bp.kind, name) != null) {
                // A crop needs a child the component doesn't have.
                try m.note(.images, name);
            }
        }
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
            if (get(o, "fontName") != null) try m.font(o, p);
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

fn hasImage(p: Props) bool {
    const i = p.image orelse return false;
    return i.len > 0;
}

/// Whether a rectangle's corners differ.
fn mixedCorners(f: Value) bool {
    if (boolean(get(f, "rectangleCornerRadiiIndependent")) != true) return false;
    const r = num(get(f, "cornerRadius")) orelse 0;
    const corners = [_][]const u8{ "rectangleTopLeftCornerRadius", "rectangleTopRightCornerRadius", "rectangleBottomRightCornerRadius", "rectangleBottomLeftCornerRadius" };
    for (corners) |k| if ((num(get(f, k)) orelse r) != r) return true;
    return false;
}

/// Whether an ellipse is an arc or a ring.
fn partialArc(f: Value) bool {
    const arc = get(f, "arcData") orelse return false;
    const start = num(get(arc, "startingAngle")) orelse 0;
    const end = num(get(arc, "endingAngle")) orelse 2 * std.math.pi;
    return (num(get(arc, "innerRadius")) orelse 0) > 0 or @abs(@abs(end - start) - 2 * std.math.pi) > 1e-3;
}

/// Whether Figma cuts a frame's content to it: frames, components and
/// instances unless "Clip content" is off; never groups.
fn clipsContent(node: *const fig.Node) bool {
    if (!oneOf(node.type, &.{ "FRAME", "SYMBOL", "INSTANCE" })) return false;
    if (boolean(get(node.fields, "resizeToFit")) == true) return false;
    return boolean(get(node.fields, "frameMaskDisabled")) != true;
}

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

    // Each page moved so its layers start at the margin of its artboard.
    var pages: std.ArrayList(PageOut) = .empty;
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
        const bb = bounds orelse {
            report.empty_pages += 1;
            continue;
        };
        const name = try pageTitle(a, str(get(page.fields, "name")) orelse "", pages.items);
        const index = report.pages.items.len;
        try report.pages.append(a, name);
        try pages.append(a, .{
            .title = name,
            .w = bb.w + 2 * margin,
            .h = bb.h + 2 * margin,
            .background = if (get(page.fields, "backgroundColor")) |c| colorOf(c, 1) else null,
        });
        const shift: Affine = .{ .tx = margin - bb.x, .ty = margin - bb.y };
        for (kids) |k| if (try m.layer(k, null, shift, 0, index)) |l| try m.tops.append(a, l);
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

    // The components area: one column on a page of its own.
    var area_w: f32 = 0;
    var area_h: f32 = margin;
    for (m.area.items) |l| {
        area_w = @max(area_w, l.box.w);
        area_h += l.box.h + margin;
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

    var wr: Writer = .{ .m = &m, .w = w };
    for (pages.items, 0..) |pg, index| {
        try writePageStart(w, pg);
        for (m.tops.items) |l| if (l.page == index) try wr.layer(l, 0, null);
        try w.writeAll("}\n");
    }
    if (m.area.items.len > 0) {
        try writePageStart(w, .{
            .title = try pageTitle(a, "Components", pages.items),
            .w = area_w + 2 * margin,
            .h = area_h,
            .background = if (pages.items.len > 0) pages.items[0].background else null,
        });
        var y: f32 = margin;
        for (m.area.items) |l| {
            try wr.areaCopy(l, margin, y);
            y += l.box.h + margin;
        }
        try w.writeAll("}\n");
    }
    // Last, so the layers come first in the file.
    if (m.images.items.len > 0) {
        try w.writeAll("\n// The pictures of image fills, as PNG or JPEG data URLs.\nimages = tokens {\n");
        for (m.images.items) |t| try w.print("  {s}: \"{s}\"\n", .{ t.ident, t.url });
        try w.writeAll("}\n");
    }
}

/// A page of the import: its title and the artboard around its layers.
const PageOut = struct { title: []const u8, w: f32, h: f32, background: ?Color };

fn writePageStart(w: *Io.Writer, pg: PageOut) Io.Writer.Error!void {
    try w.writeAll("\npage ");
    try writeString(w, pg.title);
    try w.print(" {{\n  artboard {{width: {d}, height: {d}, background: ", .{ round(pg.w), round(pg.h) });
    try writeColor(w, pg.background orelse default_background);
    try w.writeAll("}\n");
}

/// A page title from Figma's page name: on one line, trimmed, \"Page\" when
/// nothing is left, and followed by a number when an earlier page has it.
fn pageTitle(a: Allocator, raw: []const u8, before: []const PageOut) Allocator.Error![]const u8 {
    const cleaned = try a.dupe(u8, try clean(a, raw, 40));
    // `clean` keeps DEL, which no page title may hold either.
    std.mem.replaceScalar(u8, cleaned, 0x7F, ' ');
    const stem = std.mem.trim(u8, cleaned, " ");
    const base = if (stem.len == 0) "Page" else stem;
    var n: usize = 1;
    while (true) : (n += 1) {
        const name = if (n == 1) base else try a.print("{s} {d}", .{ base, n });
        for (before) |p| {
            if (std.mem.eql(u8, p.title, name)) break;
        } else return name;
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
    /// Levels every line is indented by: 1 inside a page.
    offset: usize = 1,

    fn indent(wr: *Writer, n: usize) Io.Writer.Error!void {
        try wr.w.splatByteAll(' ', (n + wr.offset) * 2);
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
        try wr.indent(0);
        try w.print("export {s} = frame {{\n", .{l.area_ident});
        var p = l.full.withoutDefaults();
        p.left = round(x);
        p.top = round(y);
        // A library component keeps its own name; a copy names itself
        // after the original so the layer list shows them as one.
        try wr.propsNamed(p, l.name, l.area_ident, 1);
        for (l.children.items) |c| try wr.layer(c, 1, l);
        try wr.indent(0);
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
        inline for (@typeInfo(Props).@"struct".field_names) |fname| if (@field(p, fname)) |v| {
            try wr.indent(depth);
            try w.writeAll(comptime keyText(fname) ++ ": ");
            if (comptime std.mem.eql(u8, fname, "image")) {
                if (v.len == 0) try w.writeAll("\"\"") else try w.print("images.{s}", .{v});
            } else switch (@TypeOf(v)) {
                f32 => try w.print("{d}", .{round(v)}),
                bool => try w.print("{}", .{v}),
                []const u8 => try writeString(w, v),
                Fill => if (v.token) |t| try w.print("colors.{s}", .{t}) else try writeColor(w, v.color),
                TextAlign, ImageFit => try w.print(".{t}", .{v}),
                else => @compileError("no way to write " ++ fname),
            }
            try w.writeAll("\n");
        };
    }
};

/// A `Props` field's key in the file: `text_align` is `align`, `contents`
/// stays, and the rest change `_` to `-`.
fn keyText(comptime field: []const u8) []const u8 {
    comptime {
        if (std.mem.eql(u8, field, "text_align")) return "align";
        var buf: [field.len]u8 = field[0..field.len].*;
        for (&buf) |*c| if (c.* == '_') {
            c.* = '-';
        };
        const out = buf;
        return &out;
    }
}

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
const source = @import("source.zig");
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

/// The decoder's value for parsed JSON.
fn figValue(a: Allocator, v: std.json.Value) Allocator.Error!Value {
    return switch (v) {
        .null => .null,
        .bool => |b| .{ .bool = b },
        .integer => |i| .{ .int = i },
        .float => |f| .{ .float = f },
        .number_string, .string => |s| .{ .string = s },
        .array => |arr| blk: {
            const out = try a.alloc(Value, arr.items.len);
            for (arr.items, out) |x, *o| o.* = try figValue(a, x);
            break :blk .{ .array = out };
        },
        .object => |obj| blk: {
            const out = try a.alloc(fig.Field, obj.count());
            for (obj.keys(), obj.values(), out) |k, x, *o| o.* = .{ .name = k, .value = try figValue(a, x) };
            break :blk .{ .object = .{ .type_name = "", .fields = out } };
        },
    };
}

/// Imports a file of hand-written nodes as `importBytes` imports a decoded
/// one. `nodes` is a JSON array of nodes with Figma's field names: the
/// first is the document, every other one names its parent's id in
/// `parent`, and siblings come bottom first. A GUID is written
/// `{"sessionID":0,"localID":id}`, and geometry's `commandsBlob` is an
/// index into `blobs`.
fn importNodes(gpa: Allocator, nodes: []const u8, blobs: []const []const u8) !Imported {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, nodes, .{});
    const list = try a.alloc(fig.Node, parsed.array.items.len);
    for (parsed.array.items, list) |n, *node| {
        const o = n.object;
        node.* = .{
            .guid = .{ .session_id = 0, .local_id = @intCast(o.get("id").?.integer) },
            .parent = if (o.get("parent")) |p| .{ .session_id = 0, .local_id = @intCast(p.integer) } else null,
            .position = "",
            .type = o.get("type").?.string,
            .name = if (o.get("name")) |s| s.string else "",
            .visible = true,
            .opacity = 1,
            .size = null,
            .transform = null,
            .fields = try figValue(a, n),
        };
    }
    var kids: std.array_hash_map.Auto(Guid, std.ArrayList(*const fig.Node)) = .empty;
    for (list) |*node| if (node.parent) |p| {
        const gop = try kids.getOrPut(a, p);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(a, node);
    };
    const blob_values = try a.alloc(Value, blobs.len);
    for (blobs, blob_values) |b, *v| v.* = .{ .object = .{ .type_name = "", .fields = try a.dupe(fig.Field, &.{.{ .name = "bytes", .value = .{ .bytes = b } }}) } };
    var file: fig.File = .{
        .budget = undefined,
        .arena = undefined,
        .kind = .design,
        .version = 0,
        .message = .{ .object = .{ .type_name = "", .fields = try a.dupe(fig.Field, &.{.{ .name = "blobs", .value = .{ .array = blob_values } }}) } },
        .nodes = list,
        .images = &.{},
        .meta_json = null,
        .root_index = 0,
        .child_map = .empty,
    };
    for (kids.keys(), kids.values()) |p, l| try file.child_map.put(a, p, l.items);
    return importDecoded(gpa, &file);
}

/// A Figma path blob: a closed outline through `points`.
fn outlineBlob(a: Allocator, points: []const [2]f32) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (points, 0..) |p, i| {
        try out.append(a, if (i == 0) 1 else 2);
        for (p) |v| {
            var b: [4]u8 = undefined;
            std.mem.writeInt(u32, &b, @bitCast(v), .little);
            try out.appendSlice(a, &b);
        }
    }
    try out.append(a, 0);
    return out.items;
}

/// The token layer `id`'s `key` refers to in the file, as "group.name",
/// or "" for none.
fn tokenOf(a: Allocator, im: *Imported, id: document.Id, key: source.Key) ![]const u8 {
    const p = source.propInfo(im.opened.source, &im.opened.doc, im.opened.doc.find(id).?.*, key).?;
    if (p.token_name.len == 0) return "";
    return a.print("{s}.{s}", .{ p.token_group, p.token_name });
}

/// The design as it saves.
fn savedText(a: Allocator, im: *Imported) ![]const u8 {
    var out: Io.Writer.Allocating = .init(a);
    try storage.save(&im.opened.doc, im.opened.source, &out.writer);
    return out.written();
}

test "solid color styles become colors tokens that fills and strokes keep using" {
    const gpa = testing.allocator;
    var im = try importNodes(gpa,
        \\[{"id":1,"type":"DOCUMENT"},
        \\ {"id":2,"parent":1,"type":"CANVAS","name":"Page"},
        \\ {"id":3,"parent":2,"type":"RECTANGLE","name":"Card","size":{"x":100,"y":50},
        \\  "fillPaints":[{"type":"SOLID","color":{"r":0,"g":0,"b":0,"a":1}}],"styleIdForFill":{"guid":{"sessionID":0,"localID":11}}},
        \\ {"id":4,"parent":2,"type":"RECTANGLE","name":"Edited","size":{"x":10,"y":10},"transform":{"m02":200},
        \\  "fillPaints":[{"type":"SOLID","color":{"r":1,"g":0,"b":0,"a":1}}],"styleIdForFill":{"guid":{"sessionID":0,"localID":11}}},
        \\ {"id":5,"parent":2,"type":"ELLIPSE","name":"Ring","size":{"x":10,"y":10},"transform":{"m02":300},"strokeWeight":2,
        \\  "strokePaints":[{"type":"SOLID","color":{"r":1,"g":1,"b":1,"a":1}}],"styleIdForStrokeFill":{"assetRef":{"key":"lib-paper"}}},
        \\ {"id":6,"parent":2,"type":"RECTANGLE","name":"Inherits","size":{"x":10,"y":10},"transform":{"m02":400},
        \\  "fillPaints":[{"type":"SOLID","color":{"r":0,"g":0,"b":0,"a":1}}],"inheritFillStyleID":{"sessionID":0,"localID":11}},
        \\ {"id":7,"parent":2,"type":"RECTANGLE","name":"Fade","size":{"x":10,"y":10},"transform":{"m02":500},
        \\  "fillPaints":[{"type":"SOLID","color":{"r":0,"g":1,"b":0,"a":1}}],"styleIdForFill":{"guid":{"sessionID":0,"localID":13}}},
        \\ {"id":10,"parent":1,"type":"CANVAS","name":"Styles","internalOnly":true},
        \\ {"id":11,"parent":10,"type":"RECTANGLE","name":"Brand / Ink","fillPaints":[{"type":"SOLID","color":{"r":0,"g":0,"b":0,"a":1}}]},
        \\ {"id":12,"parent":10,"type":"RECTANGLE","name":"Paper","key":"lib-paper","fillPaints":[{"type":"SOLID","color":{"r":1,"g":1,"b":1,"a":1}}]},
        \\ {"id":13,"parent":10,"type":"RECTANGLE","name":"Two greens","fillPaints":[{"type":"SOLID","color":{"r":0,"g":1,"b":0,"a":1}},{"type":"SOLID","color":{"r":0,"g":0.5,"b":0,"a":1}}]}]
    , &.{});
    defer im.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const text = try savedText(arena.allocator(), &im);

    // One token per style used with its own color; a style of several
    // paints is no token, and its user keeps a plain color.
    try testing.expectEqual(@as(u32, 2), im.report.tokens);
    try testing.expect(std.mem.find(u8, text, "// 2 color styles became colors tokens.\n") != null);
    try testing.expect(std.mem.find(u8, text, "colors = tokens {\n  Brand-Ink: #000000,\n  Paper: #FFFFFF\n}\n") != null);
    const doc = &im.opened.doc;
    const a = arena.allocator();
    for ([_][]const u8{ "Card", "Inherits" }) |name|
        try testing.expectEqualStrings("colors.Brand-Ink", try tokenOf(a, &im, (try shapeIn(doc, null, name)).id, .fill));
    try testing.expectEqualStrings("colors.Paper", try tokenOf(a, &im, (try shapeIn(doc, null, "Ring")).id, .stroke));
    // A fill changed away from its style keeps the color it shows.
    const edited = try shapeIn(doc, null, "Edited");
    try testing.expectEqual(Color.hex(0xFF0000), edited.fill.?);
    try testing.expectEqualStrings("", try tokenOf(a, &im, edited.id, .fill));
    try testing.expectEqualStrings("", try tokenOf(a, &im, (try shapeIn(doc, null, "Fade")).id, .fill));
}

test "the report counts what the editor can't keep, and pages without layers are left out" {
    const gpa = testing.allocator;
    var im = try importNodes(gpa,
        \\[{"id":1,"type":"DOCUMENT"},
        \\ {"id":2,"parent":1,"type":"CANVAS","name":"Empty"},
        \\ {"id":3,"parent":1,"type":"CANVAS","name":"Only a slice"},
        \\ {"id":4,"parent":3,"type":"SLICE","name":"Export area","size":{"x":50,"y":50}},
        \\ {"id":5,"parent":1,"type":"CANVAS","name":"Losses"},
        \\ {"id":6,"parent":5,"type":"RECTANGLE","name":"Sky","size":{"x":100,"y":50},
        \\  "fillPaints":[{"type":"GRADIENT_LINEAR","stops":[{"color":{"r":0,"g":0,"b":1,"a":1},"position":0},{"color":{"r":1,"g":1,"b":1,"a":1},"position":1}]}],
        \\  "rectangleCornerRadiiIndependent":true,"cornerRadius":4,"rectangleTopLeftCornerRadius":12,"rectangleBottomRightCornerRadius":0},
        \\ {"id":7,"parent":5,"type":"TEXT","name":"Headline","size":{"x":200,"y":30},"transform":{"m12":100},
        \\  "fontSize":24,"fontName":{"family":"Inter","style":"Bold Italic"},"textData":{"characters":"Mixed","characterStyleIDs":[0,0,1]}},
        \\ {"id":8,"parent":5,"type":"TEXT","name":"Caption","size":{"x":200,"y":20},"transform":{"m12":150},
        \\  "fontName":{"family":"Inter","style":"Bold Italic"},"textData":{"characters":"Same font"}},
        \\ {"id":9,"parent":5,"type":"WIDGET","name":"Poll","size":{"x":10,"y":10}},
        \\ {"id":10,"parent":5,"type":"SLICE","name":"Crop marks","size":{"x":1000,"y":1000},"transform":{"m02":-500}}]
    , &.{});
    defer im.deinit();
    const r = &im.report;
    try testing.expectEqual(@as(u32, 2), r.empty_pages);
    try testing.expectEqual(@as(usize, 1), r.pages.items.len);
    const doc = &im.opened.doc;
    try testing.expectEqual(@as(usize, 1), doc.pageCount());
    // The slice marks an export area and widens nothing.
    try testing.expectEqual(@as(f32, 200 + 2 * margin), doc.width);
    try testing.expectEqual(@as(f32, 170 + 2 * margin), doc.height);

    // A gradient shows its first stop; differing corners their largest.
    const sky = try shapeIn(doc, null, "Sky");
    try testing.expectEqual(Color.hex(0x0000FF), sky.fill.?);
    try testing.expectEqual(@as(f32, 12), sky.corner_radius);
    // Italic text keeps its weight; the font is noted once for both texts.
    const headline = try shapeIn(doc, null, "Headline");
    try testing.expectEqual(@as(f32, 700), headline.font_weight);
    try testing.expectEqual(@as(f32, 24), headline.font_size);
    try testing.expectEqual(@as(f32, 12), (try shapeIn(doc, null, "Caption")).font_size);
    try testing.expectError(error.TestShapeMissing, shapeIn(doc, null, "Poll"));

    const expected = [_]struct { Loss, u32, []const u8 }{
        .{ .gradients, 1, "Sky" },
        .{ .corner_radii, 1, "Sky" },
        .{ .fonts, 1, "Inter Bold Italic" },
        .{ .mixed_text, 1, "Headline" },
        .{ .other_layers, 1, "Poll" },
    };
    for (expected) |e| {
        try testing.expectEqual(e[1], r.counts.get(e[0]));
        try testing.expectEqualStrings(e[2], r.examples.get(e[0]).items[0]);
    }
    try testing.expectEqual(expected.len, r.lossCount());
    var notes: Io.Writer.Allocating = .init(gpa);
    defer notes.deinit();
    try r.writeNotes(&notes.writer);
    try testing.expect(std.mem.startsWith(u8, notes.written(), "2 empty pages were left out.\n"));
}

test "lines, outlines and shapes Figma draws as paths become vectors with their strokes" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const square = try outlineBlob(a, &.{ .{ 0, 0 }, .{ 10, 0 }, .{ 10, 10 }, .{ 0, 10 } });
    const triangle = try outlineBlob(a, &.{ .{ 0, 0 }, .{ 20, 0 }, .{ 10, 20 } });
    var im = try importNodes(gpa,
        \\[{"id":1,"type":"DOCUMENT"},
        \\ {"id":2,"parent":1,"type":"CANVAS","name":"Page"},
        \\ {"id":3,"parent":2,"type":"LINE","name":"Divider","size":{"x":100,"y":0},"strokeWeight":4,
        \\  "strokePaints":[{"type":"SOLID","color":{"r":0,"g":0,"b":0,"a":1}}],"transform":{"m00":0,"m01":-1,"m10":1,"m11":0,"m02":50}},
        \\ {"id":4,"parent":2,"type":"VECTOR","name":"Tick","size":{"x":10,"y":10},"transform":{"m02":100},"strokeWeight":2,"dashPattern":[3,3],
        \\  "strokePaints":[{"type":"SOLID","color":{"r":1,"g":0,"b":0,"a":1}}],"strokeGeometry":[{"commandsBlob":0}]},
        \\ {"id":5,"parent":2,"type":"VECTOR","name":"Arrow","size":{"x":20,"y":20},"transform":{"m02":200},"strokeWeight":1.5,"dashPattern":[6,4],
        \\  "fillPaints":[{"type":"SOLID","color":{"r":0,"g":0,"b":1,"a":1}}],"strokePaints":[{"type":"SOLID","color":{"r":0,"g":0,"b":0,"a":1}}],
        \\  "fillGeometry":[{"commandsBlob":1}]},
        \\ {"id":6,"parent":2,"type":"ROUNDED_RECTANGLE","name":"Tab","size":{"x":10,"y":10},"transform":{"m02":300},
        \\  "fillPaints":[{"type":"SOLID","color":{"r":0,"g":1,"b":0,"a":1}}],"rectangleCornerRadiiIndependent":true,"rectangleTopLeftCornerRadius":5,
        \\  "fillGeometry":[{"commandsBlob":0}]},
        \\ {"id":7,"parent":2,"type":"STAR","name":"Ghost","size":{"x":10,"y":10},"transform":{"m02":400},
        \\  "fillPaints":[{"type":"SOLID","color":{"r":0,"g":1,"b":0,"a":1}}]}]
    , &.{ square, triangle });
    defer im.deinit();
    const doc = &im.opened.doc;

    // A vertical line gets room across it for its stroke.
    const divider = try shapeIn(doc, null, "Divider");
    try testing.expectEqual(Kind.vector, divider.kind);
    try testing.expectEqual(@as(f32, 4), divider.w);
    try testing.expectEqual(@as(f32, 100), divider.h);
    try testing.expectEqualStrings("M0.5 0L0.5 1", divider.path);
    try testing.expectEqual(Color.hex(0x000000), divider.stroke.?);
    try testing.expectEqual(@as(f32, 4), divider.stroke_width);

    // A stroke alone is Figma's outline of it, filled, dashes included.
    const tick = try shapeIn(doc, null, "Tick");
    try testing.expectEqualStrings("M0 0L1 0L1 1L0 1Z", tick.path);
    try testing.expectEqual(Color.hex(0xFF0000), tick.fill.?);
    try testing.expectEqual(@as(?Color, null), tick.stroke);
    try testing.expectEqual(@as(f32, 0), tick.stroke_dash);

    // A fill keeps the stroke over it, with its dashes.
    const arrow = try shapeIn(doc, null, "Arrow");
    try testing.expectEqualStrings("M0 0L1 0L0.5 1Z", arrow.path);
    try testing.expectEqual(Color.hex(0x0000FF), arrow.fill.?);
    try testing.expectEqual(Color.hex(0x000000), arrow.stroke.?);
    try testing.expectEqual(@as(f32, 1.5), arrow.stroke_width);
    try testing.expectEqual(@as(f32, 6), arrow.stroke_dash);
    try testing.expectEqual(@as(f32, 4), arrow.stroke_gap);

    // Corners that differ need the outline Figma stores.
    const tab = try shapeIn(doc, null, "Tab");
    try testing.expectEqual(Kind.vector, tab.kind);
    try testing.expectEqualStrings("M0 0L1 0L1 1L0 1Z", tab.path);
    try testing.expectEqual(@as(u32, 0), im.report.counts.get(.corner_radii));

    // A shape without an outline in the file draws nothing and is noted.
    try testing.expectEqualStrings("", (try shapeIn(doc, null, "Ghost")).path);
    try testing.expectEqual(@as(u32, 1), im.report.counts.get(.vectors));
    try testing.expectEqualStrings("Ghost", im.report.examples.get(.vectors).items[0]);
}

test "instances take component properties and overrides, and library components get the Components page" {
    const gpa = testing.allocator;
    var im = try importNodes(gpa,
        \\[{"id":1,"type":"DOCUMENT"},
        \\ {"id":2,"parent":1,"type":"CANVAS","name":"Page"},
        \\ {"id":3,"parent":2,"type":"SYMBOL","name":"Button","size":{"x":100,"y":40},
        \\  "fillPaints":[{"type":"SOLID","color":{"r":0.8,"g":0.8,"b":0.8,"a":1}}]},
        \\ {"id":4,"parent":3,"type":"TEXT","name":"Label","size":{"x":80,"y":20},"transform":{"m02":10,"m12":10},"fontSize":14,
        \\  "textData":{"characters":"Button"},"componentPropRefs":[
        \\   {"defID":{"sessionID":0,"localID":91},"componentPropNodeField":"TEXT_DATA","isDeleted":true},
        \\   {"defID":{"sessionID":0,"localID":90},"componentPropNodeField":"TEXT_DATA"}]},
        \\ {"id":5,"parent":3,"type":"RECTANGLE","name":"Outline","size":{"x":100,"y":40}},
        \\ {"id":6,"parent":2,"type":"INSTANCE","name":"Buy","size":{"x":100,"y":40},"transform":{"m12":100},
        \\  "fillPaints":[{"type":"SOLID","color":{"r":0.8,"g":0.8,"b":0.8,"a":1}}],
        \\  "symbolData":{"symbolID":{"sessionID":0,"localID":3},"symbolOverrides":[
        \\   {"guidPath":{"guids":[{"sessionID":0,"localID":5}]},"strokePaints":[{"type":"SOLID","color":{"r":1,"g":0,"b":0,"a":1}}],"strokeWeight":3},
        \\   {"guidPath":{"guids":[{"sessionID":0,"localID":4}]},"fontSize":18}]},
        \\  "componentPropAssignments":[
        \\   {"defID":{"sessionID":0,"localID":91},"value":{"textValue":{"characters":"Deleted"}}},
        \\   {"defID":{"sessionID":0,"localID":90},"value":{"textValue":{"characters":"Buy now"}}}]},
        \\ {"id":7,"parent":2,"type":"INSTANCE","name":"Plain","size":{"x":30,"y":30},"transform":{"m12":200},
        \\  "fillPaints":[{"type":"SOLID","color":{"r":1,"g":0,"b":0,"a":1}}],
        \\  "symbolData":{"symbolID":{"sessionID":0,"localID":21}}},
        \\ {"id":20,"parent":1,"type":"CANVAS","name":"Library","internalOnly":true},
        \\ {"id":21,"parent":20,"type":"SYMBOL","name":"Badge","size":{"x":30,"y":30},
        \\  "fillPaints":[{"type":"SOLID","color":{"r":1,"g":0,"b":0,"a":1}}]}]
    , &.{});
    defer im.deinit();
    try testing.expectEqual(@as(u32, 1), im.report.library);
    try testing.expectEqual(@as(u32, 2), im.report.instances);
    try testing.expectEqual(@as(usize, 0), im.report.lossCount());

    var again = try reopen(gpa, &im.opened);
    defer again.deinit();
    for ([_]*Document{ &im.opened.doc, &again.doc }) |doc| {
        // The live property sets the text; the deleted one doesn't.
        const label = try shapeIn(doc, "Buy", "Label");
        try testing.expectEqualStrings("Buy now", label.text);
        try testing.expectEqual(@as(f32, 18), label.font_size);
        const outline = try shapeIn(doc, "Buy", "Outline");
        try testing.expectEqual(Color.hex(0xFF0000), outline.stroke.?);
        try testing.expectEqual(@as(f32, 3), outline.stroke_width);
        // The component itself is unchanged.
        try testing.expectEqualStrings("Button", (try shapeIn(doc, "Button", "Label")).text);
        try testing.expectEqual(@as(f32, 14), (try shapeIn(doc, "Button", "Label")).font_size);
        try testing.expectEqual(@as(?Color, null), (try shapeIn(doc, "Button", "Outline")).stroke);

        // The library's Badge is drawn on the Components page, and Plain
        // is an instance of it.
        try testing.expectEqual(Color.hex(0xFF0000), (try shapeIn(doc, null, "Plain")).fill.?);
        try testing.expectEqual(@as(usize, 2), doc.pageCount());
        try testing.expectEqualStrings("Components", doc.pageName(1));
        doc.showPage(1);
        _ = try shapeIn(doc, null, "Badge");
        doc.showPage(0);
    }
}

test "component property assignments set a part's text and visibility, and swaps are noted" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var report: Report = .{};
    var m: Mapper = .{ .a = a, .file = undefined, .report = &report };
    const obj = struct {
        fn of(fields: []const fig.Field) Value {
            return .{ .object = .{ .type_name = "", .fields = fields } };
        }
    }.of;
    const node: fig.Node = .{ .guid = .{ .session_id = 1, .local_id = 2 }, .parent = null, .position = "", .type = "TEXT", .name = "Label", .visible = true, .opacity = 1, .size = null, .transform = null, .fields = .null };
    const part: Part = .{ .ident = "label", .node = &node, .kind = .text, .props = .{}, .local = .{}, .w = 0, .h = 0, .children = &.{} };
    var p: Props = .{};

    // Text from the assignment's value, or from a variable's.
    try m.assign(&p, part, obj(&.{.{ .name = "value", .value = obj(&.{.{ .name = "textValue", .value = obj(&.{.{ .name = "characters", .value = .{ .string = "Buy now" } }}) }}) }}), "TEXT_DATA", "Label");
    try testing.expectEqualStrings("Buy now", p.contents.?);
    const var_text = obj(&.{.{ .name = "value", .value = obj(&.{.{ .name = "textDataValue", .value = obj(&.{.{ .name = "characters", .value = .{ .string = "From a variable" } }}) }}) }});
    try m.assign(&p, part, obj(&.{.{ .name = "varValue", .value = var_text }}), "TEXT_DATA", "Label");
    try testing.expectEqualStrings("From a variable", p.contents.?);
    // A text assignment to a part that isn't text changes nothing.
    var frame = part;
    frame.kind = .rect;
    var q: Props = .{};
    try m.assign(&q, frame, obj(&.{.{ .name = "value", .value = obj(&.{.{ .name = "textValue", .value = obj(&.{.{ .name = "characters", .value = .{ .string = "x" } }}) }}) }}), "TEXT_DATA", "Box");
    try testing.expectEqual(@as(?[]const u8, null), q.contents);

    try m.assign(&p, part, obj(&.{.{ .name = "value", .value = obj(&.{.{ .name = "boolValue", .value = .{ .bool = false } }}) }}), "VISIBLE", "Label");
    try testing.expectEqual(@as(?bool, false), p.visible);
    // Without a value, the field stays as it was.
    try m.assign(&p, part, obj(&.{}), "VISIBLE", "Label");
    try testing.expectEqual(@as(?bool, false), p.visible);

    try testing.expectEqual(@as(usize, 0), report.lossCount());
    try m.assign(&p, part, obj(&.{}), "OVERRIDDEN_SYMBOL_ID", "Icon slot");
    try testing.expectEqual(@as(u32, 1), report.counts.get(.swaps));
    try testing.expectEqualStrings("Icon slot", report.examples.get(.swaps).items[0]);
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
    // The component sits on a Components page; its place shows an instance.
    _ = try shapeIn(doc, "Symbols and images", "Component 1");
    try testing.expectEqual(@as(usize, 2), doc.pageCount());
    try testing.expectEqualStrings("Components", doc.pageName(1));
    doc.showPage(1);
    const component = try shapeIn(doc, null, "Component 1");
    try testing.expectEqual(@as(f32, margin), component.x);
    try testing.expectEqual(Color.hex(0xD9D9D9), (try shapeIn(doc, "Component 1", "Rectangle 1")).fill.?);
    doc.showPage(0);

    const r = &im.report;
    try testing.expectEqual(@as(usize, 1), r.pages.items.len);
    try testing.expectEqual(@as(u32, 1), r.components);
    try testing.expectEqual(@as(u32, 2), r.instances);
    try testing.expectEqual(@as(u32, 1), r.hoisted);
    try testing.expectEqual(@as(u32, 0), r.counts.get(.images));
    try testing.expectEqual(@as(u32, 0), r.counts.get(.vectors));
    // Image fills keep their pictures, vectors their outlines, text its font.
    try testing.expect(std.mem.startsWith(u8, (try shapeIn(doc, "Symbols and images", "social-twitter 1")).image, "data:image/jpeg;base64,"));
    try testing.expect(std.mem.startsWith(u8, (try shapeIn(doc, "Symbols and images", "sketch 1")).image, "data:image/png;base64,"));
    const logo = try shapeIn(doc, "logo-icon 1", "Vector");
    try testing.expectEqual(Kind.vector, logo.kind);
    try testing.expectEqualStrings("M0.21818 0.03293L0.5 0L0.78182 0.03293L1 0.35714L0.5 1L0 0.35714L0.21818 0.03293Z", logo.path);
    try testing.expectEqualStrings("Inter", label.font_family);

    // Editing the component reaches the instance that doesn't override the
    // text, after saving and reopening as well.
    doc.showPage(1);
    const component_id = (try shapeIn(doc, null, "Component 1")).id;
    const text_id = for (doc.shapes.items) |sh| {
        if (sh.parent == component_id and sh.kind == .text) break sh.id;
    } else return error.TestShapeMissing;
    try doc.setText(text_id, "Hello");
    doc.showPage(0);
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
    try testing.expect(std.mem.find(u8, text, "\n// 1 layer has inner shadows, blurs, spread or several shadows, which were dropped, such as Group 2.\n") != null);
    // The pictures follow the layers, under a note that says what they are.
    try testing.expect(std.mem.find(u8, text, "\n// The pictures of image fills, as PNG or JPEG data URLs.\nimages = tokens {\n  social-twitter-1: \"data:image/jpeg;base64,") != null);
    try testing.expect(std.mem.find(u8, text, "image: images.sketch-1\n") != null);
}

// Boarding Pass.fig: two phone screens of a flight app, with photos, a world
// map cropped into a frame, a curved card that casts a shadow, Inter text,
// icons drawn as vectors and a dashed tear-off line.
test "the boarding pass example keeps its pictures, outlines, shadows and fonts" {
    const gpa = testing.allocator;
    var im = try importBytes(gpa, @embedFile("boarding_pass_fig"));
    defer im.deinit();
    for (im.report.counts.values) |n| try testing.expectEqual(@as(u32, 0), n);
    const doc = &im.opened.doc;

    const screen = try shapeIn(doc, null, "iPhone 13 / 13 Pro - 1");
    try testing.expect(screen.clip);
    const card = try shapeIn(doc, "iPhone 13 / 13 Pro - 1", "Rectangle 2");
    try testing.expectEqual(Kind.vector, card.kind);
    try testing.expect(std.mem.startsWith(u8, card.path, "M0 0.07797C"));
    try testing.expectEqual(Color{ .r = 0x61, .g = 0x43, .b = 0x43, .a = 0x26 }, card.shadow.?);
    try testing.expectEqual(@as(f32, 10), card.shadow_blur);

    const title = try shapeIn(doc, "iPhone 13 / 13 Pro - 1", "My Flights");
    try testing.expectEqualStrings("Inter", title.font_family);
    try testing.expectEqual(@as(f32, 600), title.font_weight);

    const map = try shapeIn(doc, "iPhone 13 / 13 Pro - 1", "png-clipart-world-map-globe-map-mapa-mundi-globe-grey 1");
    try testing.expect(std.mem.startsWith(u8, map.image, "data:image/png;base64,"));
    // The cropped copy of the map shows the same picture through a frame.
    const crop = try shapeIn(doc, "iPhone 13 / 13 Pro - 2", "png-clipart-world-map-globe-map-mapa-mundi-globe-grey 2");
    try testing.expect(crop.clip);
    const cropped = try shapeIn(doc, crop.name, "png-clipart-world-map-globe-map-mapa-mundi-globe-grey 2 image");
    try testing.expectEqual(map.image.ptr, cropped.image.ptr);
    try testing.expectEqual(@as(f32, 0.28), cropped.opacity);
    try testing.expect(cropped.x < crop.x and cropped.x + cropped.w > crop.x + crop.w);

    const tear = try shapeIn(doc, "iPhone 13 / 13 Pro - 2", "Line 2");
    try testing.expectEqualStrings("M0 0.5L1 0.5", tear.path);
    try testing.expectEqual(@as(f32, 6), tear.stroke_dash);
    try testing.expectEqual(@as(f32, 5), tear.stroke_gap);

    // It saves and reopens as the same design.
    var again = try reopen(gpa, &im.opened);
    defer again.deinit();
    try testing.expectEqual(doc.shapes.items.len, again.doc.shapes.items.len);
    try testing.expectEqualStrings(card.path, (try shapeIn(&again.doc, "iPhone 13 / 13 Pro - 1", "Rectangle 2")).path);
    try testing.expectEqualStrings(map.image, (try shapeIn(&again.doc, crop.name, "png-clipart-world-map-globe-map-mapa-mundi-globe-grey 2 image")).image);
}

test "each Figma page becomes a page with its own artboard" {
    const gpa = testing.allocator;
    var im = try importBytes(gpa, @embedFile("testdata/fig/prototyping.fig"));
    defer im.deinit();
    const pages = im.report.pages.items;
    try testing.expectEqual(@as(usize, 2), pages.len);
    const doc = &im.opened.doc;
    try testing.expectEqual(@as(usize, 2), doc.pageCount());
    try testing.expectEqualStrings("Scrolling", doc.pageName(0));
    try testing.expectEqualStrings("Overlays", doc.pageName(1));
    // The first page holds only "Frame 1" and "Overlay centre"; the
    // second its 16 layers. Each page's layers start at its margin, and
    // its artboard holds them.
    for ([_]usize{ 2, 16 }, 0..) |tops, i| {
        doc.showPage(i);
        var n: usize = 0;
        var left: f32 = std.math.inf(f32);
        var top: f32 = std.math.inf(f32);
        for (doc.shapes.items) |sh| {
            if (sh.parent != null) continue;
            n += 1;
            left = @min(left, sh.x);
            top = @min(top, sh.y);
            try testing.expect(sh.x + sh.w <= doc.width + 0.01 and sh.y + sh.h <= doc.height + 0.01);
            if (i == 0) try testing.expect(std.mem.eql(u8, sh.name, "Frame 1") or std.mem.eql(u8, sh.name, "Overlay centre"));
        }
        try testing.expectEqual(tops, n);
        try testing.expectApproxEqAbs(@as(f32, margin), left, 0.01);
        try testing.expectApproxEqAbs(@as(f32, margin), top, 0.01);
    }
}

test "page titles stay on one line and apart" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var before: std.ArrayList(PageOut) = .empty;
    for ([_][]const u8{ "Home", "  ", "Home", "Two\nlines\x7F", "Page" }) |raw| {
        try before.append(a, .{ .title = try pageTitle(a, raw, before.items), .w = 1, .h = 1, .background = null });
    }
    const want = [_][]const u8{ "Home", "Page", "Home 2", "Two lines", "Page 2" };
    for (want, before.items) |w, p| try testing.expectEqualStrings(w, p.title);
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
