//! Read-only MCP tools for the design open in the editor, unsaved work
//! included: the file and its state, the artboard, the selection, layers
//! with their hierarchy, geometry, style and text, and the authored v2
//! structure behind them: tokens, components, instances, overrides and the
//! complete source text.
//!
//! Layers are named by their document `id`, which editing tools take, or by
//! their v2 `path`, such as "card/ok/label". Paths follow the v2 file as of
//! the last open or save, as editing tools resolve them, so a layer added
//! since has no path until the next save. Field names match the ones
//! editing tools accept: `x`, `y`, `width`, `height` (absolute document
//! units), `fill`, `stroke` ("#RRGGBB" or "#RRGGBBAA", null for none),
//! `stroke_width`, `opacity`, `corner_radius`, `text`, `font_size`,
//! `align`, `visible`, `locked`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Stringify = std.json.Stringify;
const document = @import("document.zig");
const source = @import("source.zig");
const storage = @import("storage.zig");
const mcp = @import("mcp_tool.zig");
const Live = mcp.Live;
const Tool = mcp.Tool;
const Result = mcp.Result;
const Shape = document.Shape;
const Id = document.Id;
const Kind = document.Kind;
const Color = document.Color;
const Key = source.Key;

pub const tools: []const Tool = &.{
    .{
        .name = "get_design",
        .title = "Get design overview",
        .description =
        \\Start here. Describes the design open in kann-was right now, including unsaved work: the file and whether it has unsaved changes, its pages and the one shown, the artboard (the canvas size and background), the selection, a text layer being typed into, undo and redo, counts of layers, tokens and components, and the top-level layers.
        \\A design can have several pages, each a canvas of its own with its own artboard, layers and undo. Every tool reads and edits the shown page (`page`); show_page switches to another, and add_page, rename_page and delete_page manage them. `get_source` returns every page.
        \\Layers are named by `id`, which every tool that reads or edits a layer accepts. Ids stay the same while the design is open and change when another design is opened, so check `file.path` again after the file changes.
        ,
        .input_schema =
        \\{"type":"object","properties":{},"additionalProperties":false}
        ,
        .read_only = true,
        .idempotent = true,
        .call = tool(getDesign),
    },
    .{
        .name = "get_selection",
        .title = "Get selected layers",
        .description =
        \\Returns every selected layer in full, as get_layers does, in the order they were selected. The last one is the primary selection, which the inspector shows.
        ,
        .input_schema =
        \\{"type":"object","properties":{},"additionalProperties":false}
        ,
        .read_only = true,
        .idempotent = true,
        .call = tool(getSelection),
    },
    .{
        .name = "list_layers",
        .title = "List the layer hierarchy",
        .description =
        \\Returns the layer tree: each layer's id, name, kind (frame, ellipse or text), v2 path, bounds, visibility and lock, with its children nested under it. Siblings come front-most first, as the layer list shows them; `index` is the paint order, where 0 is the bottom.
        \\Pass `root` to list one layer's subtree and `depth` to stop early; a cut-off layer still reports `child_count`.
        ,
        .input_schema =
        \\{"type":"object","properties":{
        \\"root":{"type":["integer","string"],"description":"A layer id or v2 path such as \"card/ok\". Default: the whole design."},
        \\"depth":{"type":"integer","minimum":0,"description":"Levels of children to include below the listed layers. 0 lists only them. Default: all."},
        \\"include_hidden":{"type":"boolean","description":"Include hidden layers. Default: true."}
        \\},"additionalProperties":false}
        ,
        .read_only = true,
        .idempotent = true,
        .call = tool(listLayers),
    },
    .{
        .name = "get_layers",
        .title = "Get layers in detail",
        .description =
        \\Returns layers in full: hierarchy (parent, children, paint index, path), geometry (absolute x, y, width, height and left, top relative to the parent), style (fill, stroke, stroke_width, opacity, corner_radius), text (text, font_size, align), a vector's outline (outline, SVG path data in its box from 0 to 1), visibility, lock and selection. `tokens` maps each property whose value comes from a design token to that token, such as {"fill":"colors.accent"}, unsaved changes included.
        \\`source` explains the layer in the v2 file as of the last open or save: its identifier, the component it is an instance of, the instance it is part of, which properties come from the layer itself, an instance override, a component or a default and which token each refers to. `source` is null for a layer added since. An instance also lists its `overrides`.
        ,
        .input_schema =
        \\{"type":"object","properties":{
        \\"layers":{"type":"array","minItems":1,"maxItems":200,"items":{"type":["integer","string"]},"description":"Layer ids or v2 paths such as \"card/ok/label\"."}
        \\},"required":["layers"],"additionalProperties":false}
        ,
        .read_only = true,
        .idempotent = true,
        .call = tool(getLayers),
    },
    .{
        .name = "find_layers",
        .title = "Find layers",
        .description =
        \\Finds layers by name, text, kind or place, front-most first, and returns each one's id, name, kind, path and bounds. All given conditions must match. `at` finds the layers under a point, as a click would hit them when `visible_only` is set.
        ,
        .input_schema =
        \\{"type":"object","properties":{
        \\"name":{"type":"string","description":"Part of the layer name or v2 identifier, ignoring case."},
        \\"text":{"type":"string","description":"Part of a text layer's text, ignoring case."},
        \\"kind":{"type":"string","enum":["frame","ellipse","text"]},
        \\"at":{"type":"object","properties":{"x":{"type":"number"},"y":{"type":"number"}},"required":["x","y"],"description":"A point in document units the layer covers."},
        \\"within":{"type":"object","properties":{"x":{"type":"number"},"y":{"type":"number"},"width":{"type":"number"},"height":{"type":"number"}},"required":["x","y","width","height"],"description":"An area in document units the layer overlaps."},
        \\"visible_only":{"type":"boolean","description":"Skip hidden layers, and with `at` also locked ones. Default: false."},
        \\"limit":{"type":"integer","minimum":1,"maximum":1000,"description":"Default: 100."}
        \\},"additionalProperties":false}
        ,
        .read_only = true,
        .idempotent = true,
        .call = tool(findLayers),
    },
    .{
        .name = "list_tokens",
        .title = "List design tokens",
        .description =
        \\Lists the token groups the design can use, its own and those its imports export, and their tokens: colors, numbers and strings that layer properties refer to as "group.name". create_layer, update_layer and set_canvas set a property to one with {"token":"group.name"}. Each token gives its resolved value, the token it aliases if any, and the layers and properties that use it, with a null `id` for the artboard.
        ,
        .input_schema =
        \\{"type":"object","properties":{
        \\"group":{"type":"string","description":"Only this token group."}
        \\},"additionalProperties":false}
        ,
        .read_only = true,
        .idempotent = true,
        .call = tool(listTokens),
    },
    .{
        .name = "list_components",
        .title = "List components and instances",
        .description =
        \\Lists the components of the v2 file, which are its top-level layers, with the layer id that draws each one, whether it is exported, the component it builds on, its variants (the instances of it its `@variants(...)` lists), the component it is a variant of, and the instances that use it. Use list_layers with `root` to see a component's parts and get_layers on an instance to see its overrides.
        ,
        .input_schema =
        \\{"type":"object","properties":{
        \\"used_only":{"type":"boolean","description":"Only components that are exported or have instances. Default: false."}
        \\},"additionalProperties":false}
        ,
        .read_only = true,
        .idempotent = true,
        .call = tool(listComponents),
    },
    .{
        .name = "get_source",
        .title = "Get v2 source",
        .description =
        \\Returns the complete design as kannwas 2 source text, exactly what saving now would write, unsaved changes included, with its tokens, nesting, components, instances and comments. Text being typed on the canvas is not included until it is committed. Reading it does not save the file.
        ,
        .input_schema =
        \\{"type":"object","properties":{},"additionalProperties":false}
        ,
        .read_only = true,
        .idempotent = true,
        .call = tool(getSource),
    },
};

// ---- plumbing ------------------------------------------------------------

/// One call: its arguments, the JSON it writes and, when the arguments are
/// wrong, the message to send instead.
const Ctx = struct {
    live: *Live,
    arena: Allocator,
    args: std.json.Value,
    aw: Io.Writer.Allocating,
    jw: Stringify,
    message: []const u8 = "",
    path_map: ?std.AutoHashMapUnmanaged(Id, []const u8) = null,

    const Error = error{ Invalid, OutOfMemory, WriteFailed };

    /// Fails the call with a message for the caller.
    fn fail(c: *Ctx, comptime fmt: []const u8, args: anytype) Error {
        c.message = c.arena.print(fmt, args) catch return error.OutOfMemory;
        return error.Invalid;
    }

    /// The argument `name`, or null when it is missing or null.
    fn arg(c: *Ctx, name: []const u8) ?std.json.Value {
        if (c.args != .object) return null;
        const v = c.args.object.get(name) orelse return null;
        return if (v == .null) null else v;
    }

    fn number(c: *Ctx, v: std.json.Value, name: []const u8) Error!f32 {
        return switch (v) {
            .integer => |i| @floatFromInt(i),
            .float => |f| @floatCast(f),
            else => c.fail("`{s}` must be a number", .{name}),
        };
    }

    fn integer(c: *Ctx, name: []const u8, min: i64, max: i64) Error!?i64 {
        const v = c.arg(name) orelse return null;
        if (v != .integer or v.integer < min or v.integer > max) return c.fail("`{s}` must be a whole number from {d} to {d}", .{ name, min, max });
        return v.integer;
    }

    fn boolean(c: *Ctx, name: []const u8, default: bool) Error!bool {
        const v = c.arg(name) orelse return default;
        if (v != .bool) return c.fail("`{s}` must be true or false", .{name});
        return v.bool;
    }

    fn string(c: *Ctx, name: []const u8) Error!?[]const u8 {
        const v = c.arg(name) orelse return null;
        if (v != .string) return c.fail("`{s}` must be a string", .{name});
        return v.string;
    }

    fn field(c: *Ctx, obj: std.json.Value, parent: []const u8, name: []const u8) Error!f32 {
        const v = obj.object.get(name) orelse return c.fail("`{s}` needs `{s}`", .{ parent, name });
        return c.number(v, name);
    }

    /// A layer named by id or path, failing the call when it does not exist.
    fn layer(c: *Ctx, ref: std.json.Value) Error!Id {
        if (resolveLayer(c.live, ref)) |id| return id;
        return switch (ref) {
            .integer => |i| c.fail("no layer with id {d}; list_layers shows the ids", .{i}),
            .string => |s| c.fail("no layer at path \"{s}\"; list_layers shows the paths, and layers added since the last save have none yet", .{s}),
            else => c.fail("a layer is an id number or a path string", .{}),
        };
    }
};

/// Makes a tool call from a body that writes the JSON result.
fn tool(comptime body: fn (*Ctx) Ctx.Error!void) mcp.Call {
    return &struct {
        fn call(live: *Live, arena: Allocator, args: std.json.Value) Allocator.Error!Result {
            var c: Ctx = .{ .live = live, .arena = arena, .args = args, .aw = .init(arena), .jw = undefined };
            c.jw = .{ .writer = &c.aw.writer };
            if (args != .object and args != .null) return .{ .fail = "arguments must be an object" };
            body(&c) catch |err| return switch (err) {
                error.Invalid => .{ .fail = c.message },
                error.OutOfMemory, error.WriteFailed => error.OutOfMemory,
            };
            return .{ .ok = c.aw.written() };
        }
    }.call;
}

/// The layer `ref` names: a document id (a JSON integer) or a v2 path such
/// as "card/ok/label", the identifiers from a top-level layer down, as the
/// file stood at the last open or save. Editing tools resolve the same way.
pub fn resolveLayer(live: *const Live, ref: std.json.Value) ?Id {
    const id: Id = switch (ref) {
        .integer => |i| std.math.cast(Id, i) orelse return null,
        .string => |s| findPath(live.source, s) orelse return null,
        else => return null,
    };
    return if (id != 0 and live.doc.indexOf(id) != null) id else null;
}

/// The layer at path `p`, on whichever page it is.
pub fn findPath(src: *storage.Source, p: []const u8) ?Id {
    var it = std.mem.splitScalar(u8, p, '/');
    const first = it.first();
    var e = for (src.root.items.items) |item| {
        if (item == .layer and std.mem.eql(u8, item.layer.name, first)) break item.layer.entry orelse return null;
    } else return null;
    while (it.next()) |name| {
        e = for (e.children) |child| {
            if (std.mem.eql(u8, child.head.name, name)) break child;
        } else return null;
    }
    return if (e.id == 0) null else e.id;
}

/// The path of every layer the v2 file places, by id.
fn paths(c: *Ctx) Ctx.Error!*const std.AutoHashMapUnmanaged(Id, []const u8) {
    if (c.path_map == null) {
        var map: std.AutoHashMapUnmanaged(Id, []const u8) = .empty;
        for (c.live.source.root.items.items) |item| if (item == .layer) {
            if (item.layer.entry) |e| try addPaths(c, &map, e, "");
        };
        c.path_map = map;
    }
    return &c.path_map.?;
}

fn addPaths(c: *Ctx, map: *std.AutoHashMapUnmanaged(Id, []const u8), e: anytype, prefix: []const u8) Ctx.Error!void {
    const p = if (prefix.len == 0) e.head.name else try c.arena.print("{s}/{s}", .{ prefix, e.head.name });
    if (e.id != 0) try map.put(c.arena, e.id, p);
    for (e.children) |child| try addPaths(c, map, child, p);
}

/// The document's parent links, indexed once per call.
const Tree = struct {
    index: std.AutoHashMapUnmanaged(Id, usize) = .empty,
    /// Paint indices of layers without a parent in the document.
    top: std.ArrayList(usize) = .empty,
    kids: std.AutoHashMapUnmanaged(Id, std.ArrayList(usize)) = .empty,

    fn build(c: *Ctx) Ctx.Error!Tree {
        var t: Tree = .{};
        const shapes = c.live.doc.shapes.items;
        for (shapes, 0..) |s, i| try t.index.put(c.arena, s.id, i);
        for (shapes, 0..) |s, i| {
            if (s.parent) |p| if (p != s.id and t.index.contains(p)) {
                const gop = try t.kids.getOrPut(c.arena, p);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                try gop.value_ptr.append(c.arena, i);
                continue;
            };
            try t.top.append(c.arena, i);
        }
        return t;
    }

    fn children(t: *const Tree, id: Id) []const usize {
        return if (t.kids.get(id)) |l| l.items else &.{};
    }
};

// ---- JSON values ---------------------------------------------------------

fn kindName(k: Kind) []const u8 {
    return switch (k) {
        .rect => "frame",
        .ellipse => "ellipse",
        .text => "text",
        .vector => "vector",
    };
}

/// The field name tools use for a v2 key: `contents` is `text`, and a
/// vector's `path` is `outline`, apart from the layer's v2 `path`.
pub fn fieldName(k: Key) []const u8 {
    return switch (k) {
        .contents => "text",
        .path => "outline",
        else => @tagName(k),
    };
}

fn writeNull(c: *Ctx) Ctx.Error!void {
    try c.jw.print("null", .{});
}

fn writeNumber(c: *Ctx, v: f32) Ctx.Error!void {
    if (std.math.isFinite(v)) try c.jw.print("{d}", .{v}) else try writeNull(c);
}

fn writeColor(c: *Ctx, v: ?Color) Ctx.Error!void {
    const x = v orelse return writeNull(c);
    var buf: [9]u8 = undefined;
    const s = (if (x.a == 255)
        std.mem.print(&buf, "#{X:0>2}{X:0>2}{X:0>2}", .{ x.r, x.g, x.b })
    else
        std.mem.print(&buf, "#{X:0>2}{X:0>2}{X:0>2}{X:0>2}", .{ x.r, x.g, x.b, x.a })) catch unreachable;
    try c.jw.write(s);
}

fn writeOptId(c: *Ctx, id: ?Id) Ctx.Error!void {
    if (id) |i| try c.jw.write(i) else try writeNull(c);
}

fn writeOptString(c: *Ctx, s: ?[]const u8) Ctx.Error!void {
    if (s) |x| try c.jw.write(x) else try writeNull(c);
}

/// A layer field's value, with `left` and `top` relative to (px, py).
fn writeField(c: *Ctx, s: Shape, key: Key, px: f32, py: f32) Ctx.Error!void {
    switch (key) {
        .name => try c.jw.write(s.name),
        .left => try writeNumber(c, s.x - px),
        .top => try writeNumber(c, s.y - py),
        .width => try writeNumber(c, s.w),
        .height => try writeNumber(c, s.h),
        .fill => try writeColor(c, s.fill),
        .stroke => try writeColor(c, s.stroke),
        .stroke_width => try writeNumber(c, s.stroke_width),
        .opacity => try writeNumber(c, s.opacity),
        .corner_radius => try writeNumber(c, s.corner_radius),
        .contents => try c.jw.write(s.text),
        .font_size => try writeNumber(c, s.font_size),
        .@"align" => try c.jw.write(@tagName(s.text_align)),
        .visible => try c.jw.write(s.visible),
        .locked => try c.jw.write(s.locked),
        .font_family => try c.jw.write(s.font_family),
        .font_weight => try writeNumber(c, s.font_weight),
        .letter_spacing => try writeNumber(c, s.letter_spacing),
        .line_height => try writeNumber(c, s.line_height),
        .italic => try c.jw.write(s.italic),
        .wrap => try c.jw.write(s.wrap),
        .text_wrap_style => try c.jw.write(@tagName(s.wrap_style)),
        .strong_weight => try writeNumber(c, s.strong_weight),
        .strong_family => try c.jw.write(s.strong_family),
        .strong_size => try writeNumber(c, s.strong_size),
        .text_indent => try writeNumber(c, s.text_indent),
        .path => try c.jw.write(s.path),
        .gradient => try c.jw.write(s.gradient),
        .stroke_dash => try writeNumber(c, s.stroke_dash),
        .stroke_gap => try writeNumber(c, s.stroke_gap),
        .stroke_round => try c.jw.write(s.stroke_round),
        // The picture's type and size: its data would flood the reply.
        .image => if (s.image.len == 0) try writeNull(c) else {
            const head = s.image[0 .. std.mem.findScalar(u8, s.image, ',') orelse s.image.len];
            try c.jw.print("\"{s},… ({d} characters)\"", .{ head, s.image.len });
        },
        .image_fit => try c.jw.write(@tagName(s.image_fit)),
        .clip => try c.jw.write(s.clip),
        .shadow => try writeColor(c, s.shadow),
        .shadow_x => try writeNumber(c, s.shadow_x),
        .shadow_y => try writeNumber(c, s.shadow_y),
        .shadow_blur => try writeNumber(c, s.shadow_blur),
        .backdrop_blur => try writeNumber(c, s.backdrop_blur),
        .reflow => try c.jw.write(s.reflow),
        .underline_thickness => try writeNumber(c, s.underline_thickness),
        .underline_offset => try writeNumber(c, s.underline_offset),
        .underline_color => try writeColor(c, s.underline_color),
        .@"inline" => try c.jw.write(s.@"inline"),
        .fade_top => try writeNumber(c, s.fade_top),
        .fade_bottom => try writeNumber(c, s.fade_bottom),
        .fade_left => try writeNumber(c, s.fade_left),
        .fade_right => try writeNumber(c, s.fade_right),
        .background, .mode => unreachable,
    }
}

fn writeComments(c: *Ctx, comments: []const []const u8) Ctx.Error!void {
    try c.jw.beginArray();
    for (comments) |line| try c.jw.write(line);
    try c.jw.endArray();
}

fn tokenRef(c: *Ctx, group: []const u8, name: []const u8) Ctx.Error![]const u8 {
    return c.arena.print("{s}.{s}", .{ group, name });
}

/// The fields every layer listing has, inside an open object.
fn writeSummary(c: *Ctx, t: *const Tree, s: Shape) Ctx.Error!void {
    const jw = &c.jw;
    try jw.objectField("id");
    try jw.write(s.id);
    try jw.objectField("name");
    try jw.write(s.name);
    try jw.objectField("kind");
    try jw.write(kindName(s.kind));
    try jw.objectField("path");
    try writeOptString(c, (try paths(c)).get(s.id));
    try jw.objectField("index");
    try jw.write(t.index.get(s.id).?);
    inline for (.{ "x", "y", "width", "height" }, .{ s.x, s.y, s.w, s.h }) |name, v| {
        try jw.objectField(name);
        try writeNumber(c, v);
    }
    try jw.objectField("visible");
    try jw.write(s.visible);
    try jw.objectField("locked");
    try jw.write(s.locked);
    if (source.layerInfo(c.live.source, s.id)) |info| if (info.component) |base| {
        try jw.objectField("component");
        try jw.write(base);
    };
    try jw.objectField("child_count");
    try jw.write(t.children(s.id).len);
}

/// A layer with everything tools can read about it.
fn writeLayer(c: *Ctx, t: *const Tree, s: Shape) Ctx.Error!void {
    const jw = &c.jw;
    const live = c.live;
    try jw.beginObject();
    try writeSummary(c, t, s);
    try jw.objectField("parent");
    const parent: ?Shape = if (s.parent) |p| (if (t.index.get(p)) |i| live.doc.shapes.items[i] else null) else null;
    try writeOptId(c, if (parent) |p| p.id else null);
    try jw.objectField("children");
    try jw.beginArray();
    const kids = t.children(s.id);
    var k = kids.len;
    while (k > 0) {
        k -= 1;
        try jw.write(live.doc.shapes.items[kids[k]].id);
    }
    try jw.endArray();
    try jw.objectField("selected");
    try jw.write(live.doc.isSelected(s.id));

    const px = if (parent) |p| p.x else 0;
    const py = if (parent) |p| p.y else 0;
    for (Key.fields(s.kind)) |key| switch (key) {
        .name, .width, .height, .visible, .locked => {}, // in the summary
        else => {
            try jw.objectField(fieldName(key));
            try writeField(c, s, key, px, py);
        },
    };
    try writeTokens(c, s);
    if (live.editing == s.id) {
        try jw.objectField("editing_text");
        try jw.write(live.editing_text);
    }

    try jw.objectField("source");
    if (source.layerInfo(live.source, s.id)) |info| {
        try jw.beginObject();
        try jw.objectField("name");
        try jw.write(info.name);
        try jw.objectField("component");
        try writeOptString(c, info.component);
        try jw.objectField("part");
        try jw.write(info.part);
        if (info.part) {
            // The instance this part was copied into: the nearest ancestor
            // that is not a part itself.
            var cur = parent;
            var depth: usize = 0;
            while (cur) |p| : (depth += 1) {
                const pi = source.layerInfo(live.source, p.id) orelse break;
                if (!pi.part or depth > 64) break;
                cur = if (p.parent) |pp| (if (t.index.get(pp)) |i| live.doc.shapes.items[i] else null) else null;
            }
            try jw.objectField("instance");
            try writeOptId(c, if (cur) |p| p.id else null);
        }
        try jw.objectField("exported");
        try jw.write(info.exported);
        try jw.objectField("top_level");
        try jw.write(info.top_level);
        if (info.variant_of) |base| {
            try jw.objectField("variant_of");
            try jw.write(base);
        }
        if (info.variants.len > 0) {
            try jw.objectField("variants");
            try jw.write(info.variants);
        }
        try jw.objectField("comments");
        try writeComments(c, source.layerComments(live.source, s.id));
        try jw.objectField("properties");
        try jw.beginObject();
        for (Key.fields(s.kind)) |key| {
            const p = source.propInfo(live.source, live.doc, s, key).?;
            if (p.origin == .default) continue;
            try jw.objectField(fieldName(key));
            try writeProp(c, p, try boundToken(c, s, key));
        }
        try jw.endObject();
        if (info.component != null) {
            try jw.objectField("overrides");
            try jw.beginArray();
            try writeOverrides(c, t, s);
            try jw.endArray();
        }
        try jw.endObject();
    } else try writeNull(c);
    try jw.endObject();
}

/// The token `s`'s value for `key` is bound to, as the inspector shows it
/// and a save would write it: an unsaved edit to another value breaks the
/// binding, and undo back to the token's value restores it.
fn boundToken(c: *Ctx, s: Shape, key: Key) Ctx.Error!?[]const u8 {
    return source.boundToken(c.live.source, c.live.doc, c.arena, s, key);
}

/// The tokens a layer's properties are bound to, by property.
fn writeTokens(c: *Ctx, s: Shape) Ctx.Error!void {
    try c.jw.objectField("tokens");
    try c.jw.beginObject();
    for (Key.fields(s.kind)) |key| if (try boundToken(c, s, key)) |token| {
        try c.jw.objectField(fieldName(key));
        try c.jw.write(token);
    };
    try c.jw.endObject();
}

fn writeProp(c: *Ctx, p: source.PropInfo, token: ?[]const u8) Ctx.Error!void {
    const jw = &c.jw;
    try jw.beginObject();
    try jw.objectField("origin");
    try jw.write(@tagName(p.origin));
    if (p.origin == .component) {
        try jw.objectField("from");
        try jw.write(p.component);
    }
    try jw.objectField("token");
    try writeOptString(c, token);
    try jw.endObject();
}

/// The properties an instance's override blocks set on its parts, with the
/// values they have now.
fn writeOverrides(c: *Ctx, t: *const Tree, instance: Shape) Ctx.Error!void {
    const doc = c.live.doc;
    for (t.children(instance.id)) |i| {
        const s = doc.shapes.items[i];
        const info = source.layerInfo(c.live.source, s.id) orelse continue;
        if (!info.part) continue;
        for (Key.fields(s.kind)) |key| {
            const p = source.propInfo(c.live.source, doc, s, key).?;
            if (p.origin != .override) continue;
            try c.jw.beginObject();
            try c.jw.objectField("id");
            try c.jw.write(s.id);
            try c.jw.objectField("path");
            try writeOptString(c, (try paths(c)).get(s.id));
            try c.jw.objectField("property");
            try c.jw.write(fieldName(key));
            try c.jw.objectField("value");
            try writeField(c, s, key, instance.x, instance.y);
            try c.jw.objectField("token");
            try writeOptString(c, try boundToken(c, s, key));
            try c.jw.endObject();
        }
        // Parts of parts belong to the same instance.
        try writeOverrides(c, t, s);
    }
}

// ---- tools ---------------------------------------------------------------

fn getDesign(c: *Ctx) Ctx.Error!void {
    const live = c.live;
    const doc = live.doc;
    const jw = &c.jw;
    const t = try Tree.build(c);
    const groups = try source.tokenGroups(live.source, c.arena);
    var tokens: usize = 0;
    for (groups) |g| tokens += g.tokens.len;
    var instances: usize = 0;
    for (doc.shapes.items) |s| if (source.layerInfo(live.source, s.id)) |info| {
        if (info.component != null and !info.part) instances += 1;
    };

    try jw.beginObject();
    try jw.objectField("file");
    try jw.beginObject();
    try jw.objectField("path");
    try writeOptString(c, live.path);
    try jw.objectField("name");
    try writeOptString(c, if (live.path) |p| Io.Dir.path.basename(p) else null);
    try jw.objectField("unsaved");
    try jw.write(live.unsaved());
    try jw.objectField("revision");
    try jw.write(doc.revision);
    try jw.endObject();

    try jw.objectField("pages");
    try jw.beginArray();
    for (0..doc.pageCount()) |i| try jw.write(doc.pageName(i));
    try jw.endArray();
    try jw.objectField("page");
    try jw.write(doc.page);

    try jw.objectField("artboard");
    try jw.beginObject();
    try jw.objectField("width");
    try writeNumber(c, doc.width);
    try jw.objectField("height");
    try writeNumber(c, doc.height);
    try jw.objectField("background");
    try writeColor(c, doc.background);
    try jw.endObject();

    try jw.objectField("selection");
    try jw.write(doc.selection.items);
    try jw.objectField("primary");
    try writeOptId(c, if (doc.selection.items.len > 0) doc.selection.items[doc.selection.items.len - 1] else null);
    try jw.objectField("editing");
    if (live.editing) |id| {
        try jw.beginObject();
        try jw.objectField("id");
        try jw.write(id);
        try jw.objectField("text");
        try jw.write(live.editing_text);
        try jw.endObject();
    } else try writeNull(c);
    try jw.objectField("can_undo");
    try jw.write(doc.canUndo());
    try jw.objectField("can_redo");
    try jw.write(doc.canRedo());

    try jw.objectField("counts");
    try jw.beginObject();
    try jw.objectField("layers");
    try jw.write(doc.shapes.items.len);
    try jw.objectField("token_groups");
    try jw.write(groups.len);
    try jw.objectField("tokens");
    try jw.write(tokens);
    try jw.objectField("components");
    try jw.write((try source.components(live.source, c.arena)).len);
    try jw.objectField("instances");
    try jw.write(instances);
    try jw.endObject();

    try jw.objectField("layers");
    try jw.beginArray();
    var k = t.top.items.len;
    while (k > 0) {
        k -= 1;
        try jw.beginObject();
        try writeSummary(c, &t, doc.shapes.items[t.top.items[k]]);
        try jw.endObject();
    }
    try jw.endArray();
    try jw.endObject();
}

fn getSelection(c: *Ctx) Ctx.Error!void {
    const doc = c.live.doc;
    const t = try Tree.build(c);
    try c.jw.beginObject();
    try c.jw.objectField("primary");
    try writeOptId(c, if (doc.selection.items.len > 0) doc.selection.items[doc.selection.items.len - 1] else null);
    try c.jw.objectField("layers");
    try c.jw.beginArray();
    for (doc.selection.items) |id| if (t.index.get(id)) |i| try writeLayer(c, &t, doc.shapes.items[i]);
    try c.jw.endArray();
    try c.jw.endObject();
}

const ListOptions = struct { depth: usize, hidden: bool };

fn listLayers(c: *Ctx) Ctx.Error!void {
    const t = try Tree.build(c);
    const opts: ListOptions = .{
        .depth = @intCast(try c.integer("depth", 0, 1000) orelse 1000),
        .hidden = try c.boolean("include_hidden", true),
    };
    try c.jw.beginObject();
    try c.jw.objectField("layers");
    try c.jw.beginArray();
    if (c.arg("root")) |root| {
        const id = try c.layer(root);
        try writeNode(c, &t, t.index.get(id).?, opts, 0);
    } else {
        var k = t.top.items.len;
        while (k > 0) {
            k -= 1;
            try writeNode(c, &t, t.top.items[k], opts, 0);
        }
    }
    try c.jw.endArray();
    try c.jw.endObject();
}

fn writeNode(c: *Ctx, t: *const Tree, i: usize, opts: ListOptions, level: usize) Ctx.Error!void {
    const s = c.live.doc.shapes.items[i];
    if (!opts.hidden and !s.visible and level > 0) return;
    try c.jw.beginObject();
    try writeSummary(c, t, s);
    const kids = t.children(s.id);
    // Files nest at most 64 deep; a damaged parent cycle stops there too.
    if (level < opts.depth and level < 64 and kids.len > 0) {
        try c.jw.objectField("children");
        try c.jw.beginArray();
        var k = kids.len;
        while (k > 0) {
            k -= 1;
            try writeNode(c, t, kids[k], opts, level + 1);
        }
        try c.jw.endArray();
    }
    try c.jw.endObject();
}

fn getLayers(c: *Ctx) Ctx.Error!void {
    const list = c.arg("layers") orelse return c.fail("`layers` lists the layer ids or paths to read", .{});
    if (list != .array or list.array.items.len == 0) return c.fail("`layers` must be a list of layer ids or paths", .{});
    if (list.array.items.len > 200) return c.fail("`layers` takes at most 200 layers per call", .{});
    var ids: std.ArrayList(Id) = .empty;
    for (list.array.items) |ref| try ids.append(c.arena, try c.layer(ref));
    const t = try Tree.build(c);
    try c.jw.beginObject();
    try c.jw.objectField("layers");
    try c.jw.beginArray();
    for (ids.items) |id| try writeLayer(c, &t, c.live.doc.shapes.items[t.index.get(id).?]);
    try c.jw.endArray();
    try c.jw.endObject();
}

fn findLayers(c: *Ctx) Ctx.Error!void {
    const doc = c.live.doc;
    const name = try c.string("name");
    const text = try c.string("text");
    const kind: ?Kind = if (try c.string("kind")) |k|
        source.parseKind(k) orelse return c.fail("`kind` is frame, ellipse or text, not \"{s}\"", .{k})
    else
        null;
    const visible_only = try c.boolean("visible_only", false);
    const limit: usize = @intCast(try c.integer("limit", 1, 1000) orelse 100);
    var at: ?[2]f32 = null;
    if (c.arg("at")) |v| {
        if (v != .object) return c.fail("`at` must be an object with x and y", .{});
        at = .{ try c.field(v, "at", "x"), try c.field(v, "at", "y") };
    }
    var within: ?[4]f32 = null;
    if (c.arg("within")) |v| {
        if (v != .object) return c.fail("`within` must be an object with x, y, width and height", .{});
        within = .{ try c.field(v, "within", "x"), try c.field(v, "within", "y"), try c.field(v, "within", "width"), try c.field(v, "within", "height") };
    }

    const t = try Tree.build(c);
    try c.jw.beginObject();
    try c.jw.objectField("layers");
    try c.jw.beginArray();
    var found: usize = 0;
    var more = false;
    var i = doc.shapes.items.len;
    while (i > 0) {
        i -= 1;
        const s = doc.shapes.items[i];
        if (visible_only and !s.visible) continue;
        if (kind) |k| if (s.kind != k) continue;
        if (name) |n| {
            const ident = if (source.layerInfo(c.live.source, s.id)) |info| info.name else "";
            if (std.ascii.findIgnoreCase(s.name, n) == null and std.ascii.findIgnoreCase(ident, n) == null) continue;
        }
        if (text) |x| if (s.kind != .text or std.ascii.findIgnoreCase(s.text, x) == null) continue;
        if (at) |p| if (!s.contains(p[0], p[1]) or (visible_only and s.locked)) continue;
        if (within) |r| if (s.x > r[0] + r[2] or s.x + s.w < r[0] or s.y > r[1] + r[3] or s.y + s.h < r[1]) continue;
        if (found == limit) {
            more = true;
            break;
        }
        found += 1;
        try c.jw.beginObject();
        try writeSummary(c, &t, s);
        if (s.kind == .text) {
            try c.jw.objectField("text");
            try c.jw.write(s.text);
        }
        try c.jw.endObject();
    }
    try c.jw.endArray();
    try c.jw.objectField("count");
    try c.jw.write(found);
    try c.jw.objectField("truncated");
    try c.jw.write(more);
    try c.jw.endObject();
}

/// One property of one layer that refers to a token.
/// `id` is null for the artboard.
const Use = struct { token: []const u8, id: ?Id, property: []const u8, origin: source.Origin };

fn listTokens(c: *Ctx) Ctx.Error!void {
    const live = c.live;
    const only = try c.string("group");
    const groups = try source.tokenGroups(live.source, c.arena);
    if (only) |g| for (groups) |gi| {
        if (std.mem.eql(u8, gi.name, g)) break;
    } else return c.fail("no token group \"{s}\"; list_tokens without `group` lists them", .{g});

    var uses: std.ArrayList(Use) = .empty;
    for (live.doc.shapes.items) |s| for (Key.fields(s.kind)) |key| {
        const p = source.propInfo(live.source, live.doc, s, key) orelse continue;
        const token = try boundToken(c, s, key) orelse continue;
        try uses.append(c.arena, .{ .token = token, .id = s.id, .property = fieldName(key), .origin = p.origin });
    };
    for ([_]Key{ .width, .height, .background }) |key| if (source.artboardToken(live.source, live.doc, key)) |p| {
        try uses.append(c.arena, .{ .token = try tokenRef(c, p.token_group, p.token_name), .id = null, .property = fieldName(key), .origin = p.origin });
    };

    const jw = &c.jw;
    try jw.beginObject();
    try jw.objectField("groups");
    try jw.beginArray();
    for (groups) |g| {
        if (only) |o| if (!std.mem.eql(u8, o, g.name)) continue;
        try jw.beginObject();
        try jw.objectField("name");
        try jw.write(g.name);
        try jw.objectField("exported");
        try jw.write(g.exported);
        try jw.objectField("comments");
        try writeComments(c, g.comments);
        try jw.objectField("tokens");
        try jw.beginArray();
        for (g.tokens) |token| {
            const ref = try tokenRef(c, g.name, token.name);
            try jw.beginObject();
            try jw.objectField("token");
            try jw.write(ref);
            try jw.objectField("name");
            try jw.write(token.name);
            try jw.objectField("type");
            try jw.write(@tagName(token.value));
            try jw.objectField("value");
            switch (token.value) {
                .number => |x| try writeNumber(c, x),
                .color => |x| try writeColor(c, x),
                .string => |x| try jw.write(x),
            }
            try jw.objectField("alias");
            if (token.alias_name.len > 0)
                try jw.write(try tokenRef(c, if (token.alias_group.len > 0) token.alias_group else g.name, token.alias_name))
            else
                try writeNull(c);
            try jw.objectField("comments");
            try writeComments(c, token.comments);
            try jw.objectField("used_by");
            try jw.beginArray();
            for (uses.items) |u| if (std.mem.eql(u8, u.token, ref)) {
                try jw.beginObject();
                try jw.objectField("id");
                try writeOptId(c, u.id);
                try jw.objectField("property");
                try jw.write(u.property);
                try jw.objectField("origin");
                try jw.write(@tagName(u.origin));
                try jw.endObject();
            };
            try jw.endArray();
            try jw.endObject();
        }
        try jw.endArray();
        try jw.endObject();
    }
    try jw.endArray();
    try jw.endObject();
}

fn listComponents(c: *Ctx) Ctx.Error!void {
    const live = c.live;
    const used_only = try c.boolean("used_only", false);
    const comps = try source.components(live.source, c.arena);
    const jw = &c.jw;
    try jw.beginObject();
    try jw.objectField("components");
    try jw.beginArray();
    for (comps) |comp| {
        var instances: std.ArrayList(Id) = .empty;
        for (live.doc.shapes.items) |s| if (source.layerInfo(live.source, s.id)) |info| {
            if (info.component) |b| if (std.mem.eql(u8, b, comp.name)) try instances.append(c.arena, s.id);
        };
        if (used_only and !comp.exported and instances.items.len == 0) continue;
        const drawn = if (comp.id) |id| live.doc.indexOf(id) != null else false;
        try jw.beginObject();
        try jw.objectField("name");
        try jw.write(comp.name);
        try jw.objectField("kind");
        try jw.write(kindName(comp.kind));
        try jw.objectField("id");
        try writeOptId(c, if (drawn) comp.id else null);
        try jw.objectField("exported");
        try jw.write(comp.exported);
        try jw.objectField("component");
        try writeOptString(c, comp.component);
        try jw.objectField("variant_of");
        try writeOptString(c, comp.variant_of);
        try jw.objectField("variants");
        try jw.write(comp.variants);
        try jw.objectField("comments");
        try writeComments(c, comp.comments);
        try jw.objectField("instances");
        try jw.beginArray();
        for (instances.items) |id| {
            try jw.beginObject();
            try jw.objectField("id");
            try jw.write(id);
            try jw.objectField("path");
            try writeOptString(c, (try paths(c)).get(id));
            try jw.endObject();
        }
        try jw.endArray();
        try jw.endObject();
    }
    try jw.endArray();
    try jw.endObject();
}

fn getSource(c: *Ctx) Ctx.Error!void {
    const live = c.live;
    var out: Io.Writer.Allocating = .init(c.arena);
    source.preview(live.source, live.doc, &out.writer) catch return error.OutOfMemory;
    const jw = &c.jw;
    try jw.beginObject();
    try jw.objectField("path");
    try writeOptString(c, live.path);
    try jw.objectField("unsaved");
    try jw.write(live.unsaved());
    try jw.objectField("pending_text_edit");
    try jw.write(live.editing != null);
    try jw.objectField("source");
    try jw.write(out.written());
    try jw.endObject();
}

// ---- tests ---------------------------------------------------------------

const testing = std.testing;

test "every read tool is read-only with valid JSON schemas" {
    for (tools) |t| {
        try testing.expect(t.read_only);
        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, t.input_schema, .{});
        parsed.deinit();
    }
}

const sample =
    \\kannwas 2
    \\
    \\colors = tokens {
    \\  ink: #1F1B16,
    \\  coral: #FF6B4A,
    \\  // What cards use.
    \\  accent: coral
    \\}
    \\
    \\copy = tokens {
    \\  ok: "OK"
    \\}
    \\
    \\artboard {width: 800, height: 600, background: #F5F1EA}
    \\
    \\// The component.
    \\export button = frame {
    \\  left: 0, top: 500, width: 100, height: 40, fill: colors.ink
    \\  label = text {top: 10, width: 100, height: 20, contents: "Button", fill: #FFFFFF}
    \\}
    \\
    \\card = frame {
    \\  left: 100, top: 100, width: 400, height: 300, fill: colors.accent
    \\  ok = frame : button {
    \\    left: 20, top: 200
    \\    label {contents: copy.ok}
    \\  }
    \\  dot = ellipse {left: 300, top: 20, width: 40, height: 40, fill: #FF6B4A80}
    \\}
    \\
;

/// A design opened as the editor would hold it, with calls by tool name.
const Harness = struct {
    opened: storage.Opened,
    live: Live,
    arena: std.heap.ArenaAllocator,

    fn init(h: *Harness, text: []const u8) !void {
        h.opened = try storage.open(testing.allocator, text, null);
        h.live = .{ .gpa = testing.allocator, .doc = &h.opened.doc, .source = h.opened.source, .path = "/designs/card.kw" };
        h.arena = .init(testing.allocator);
    }

    fn deinit(h: *Harness) void {
        h.arena.deinit();
        h.opened.deinit();
    }

    fn call(h: *Harness, name: []const u8, args: []const u8) !Result {
        const a = h.arena.allocator();
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, args, .{});
        for (tools) |t| if (std.mem.eql(u8, t.name, name)) return t.call(&h.live, a, parsed);
        return error.NoSuchTool;
    }

    /// The parsed result of a call that must succeed.
    fn ok(h: *Harness, name: []const u8, args: []const u8) !std.json.Value {
        switch (try h.call(name, args)) {
            .ok => |json| return std.json.parseFromSliceLeaky(std.json.Value, h.arena.allocator(), json, .{}),
            .fail => |m| {
                std.debug.print("{s} failed: {s}\n", .{ name, m });
                return error.ToolFailed;
            },
        }
    }

    fn fails(h: *Harness, name: []const u8, args: []const u8, message: []const u8) !void {
        switch (try h.call(name, args)) {
            .ok => |json| {
                std.debug.print("{s} succeeded: {s}\n", .{ name, json });
                return error.ToolSucceeded;
            },
            .fail => |m| if (std.mem.find(u8, m, message) == null) {
                std.debug.print("expected \"{s}\" in \"{s}\"\n", .{ message, m });
                return error.WrongMessage;
            },
        }
    }

    /// The id of the layer at a v2 path.
    fn id(h: *Harness, p: []const u8) Id {
        return resolveLayer(&h.live, .{ .string = p }).?;
    }
};

fn get(v: std.json.Value, keys: []const []const u8) std.json.Value {
    var cur = v;
    for (keys) |k| cur = if (k.len > 0 and std.ascii.isDigit(k[0]))
        cur.array.items[std.fmt.parseInt(usize, k, 10) catch unreachable]
    else
        cur.object.get(k) orelse std.debug.panic("no key {s}", .{k});
    return cur;
}

fn expectStr(want: []const u8, v: std.json.Value) !void {
    try testing.expect(v == .string);
    try testing.expectEqualStrings(want, v.string);
}

fn expectInt(want: i64, v: std.json.Value) !void {
    try testing.expect(v == .integer);
    try testing.expectEqual(want, v.integer);
}

test "an instance part explains its override, token and component" {
    var h: Harness = undefined;
    try h.init(sample);
    defer h.deinit();
    const ok_id = h.id("card/ok");
    const label = h.id("card/ok/label");
    try testing.expect(label != h.id("button/label"));

    const r = try h.ok("get_layers", "{\"layers\":[\"card/ok/label\"]}");
    const l = get(r, &.{ "layers", "0" });
    try expectInt(label, get(l, &.{"id"}));
    try expectStr("text", get(l, &.{"kind"}));
    try expectStr("card/ok/label", get(l, &.{"path"}));
    try expectStr("OK", get(l, &.{"text"}));
    try expectInt(ok_id, get(l, &.{"parent"}));
    // Absolute: card 100 + ok 20; relative to ok: 0, 10.
    try expectInt(120, get(l, &.{"x"}));
    try expectInt(310, get(l, &.{"y"}));
    try expectInt(10, get(l, &.{"top"}));
    try expectStr("#FFFFFF", get(l, &.{"fill"}));
    const src = get(l, &.{"source"});
    try testing.expect(get(src, &.{"part"}).bool);
    try expectInt(ok_id, get(src, &.{"instance"}));
    try expectStr("override", get(src, &.{ "properties", "text", "origin" }));
    try expectStr("copy.ok", get(src, &.{ "properties", "text", "token" }));
    try expectStr("component", get(src, &.{ "properties", "fill", "origin" }));
    try expectStr("button", get(src, &.{ "properties", "fill", "from" }));

    // The instance itself lists the override with its current value.
    const inst = get(try h.ok("get_layers", "{\"layers\":[\"card/ok\"]}"), &.{ "layers", "0" });
    try expectStr("button", get(inst, &.{"component"}));
    try expectStr("own", get(inst, &.{ "source", "properties", "left", "origin" }));
    try expectStr("colors.ink", get(inst, &.{ "source", "properties", "fill", "token" }));
    try expectStr("component", get(inst, &.{ "source", "properties", "fill", "origin" }));
    const over = get(inst, &.{ "source", "overrides" });
    try testing.expectEqual(@as(usize, 1), over.array.items.len);
    try expectInt(label, get(over, &.{ "0", "id" }));
    try expectStr("text", get(over, &.{ "0", "property" }));
    try expectStr("OK", get(over, &.{ "0", "value" }));

    // Translucent colors keep their alpha.
    try expectStr("#FF6B4A80", get(try h.ok("get_layers", "{\"layers\":[\"card/dot\"]}"), &.{ "layers", "0", "fill" }));
}

test "the overview shows the file, artboard, unsaved work and the text being typed" {
    var h: Harness = undefined;
    try h.init(sample);
    defer h.deinit();
    var d = try h.ok("get_design", "{}");
    try expectStr("card.kw", get(d, &.{ "file", "name" }));
    try testing.expect(!get(d, &.{ "file", "unsaved" }).bool);
    try expectInt(800, get(d, &.{ "artboard", "width" }));
    try expectStr("#F5F1EA", get(d, &.{ "artboard", "background" }));
    try expectStr("Page 1", get(d, &.{ "pages", "0" }));
    try expectInt(0, get(d, &.{"page"}));
    try expectInt(2, get(d, &.{ "counts", "token_groups" }));
    try expectInt(4, get(d, &.{ "counts", "tokens" }));
    try expectInt(2, get(d, &.{ "counts", "components" }));
    try expectInt(1, get(d, &.{ "counts", "instances" }));
    // Top-level layers, front-most first.
    try expectStr("card", get(d, &.{ "layers", "0", "path" }));
    try expectStr("button", get(d, &.{ "layers", "1", "path" }));
    try testing.expect(get(d, &.{"editing"}) == .null);

    const dot = h.id("card/dot");
    (try h.opened.doc.edit(dot)).fill = Color.hex(0x000000);
    try h.opened.doc.select(dot);
    const label = h.id("card/ok/label");
    h.live.editing = label;
    h.live.editing_text = "Okay";
    d = try h.ok("get_design", "{}");
    try testing.expect(get(d, &.{ "file", "unsaved" }).bool);
    try testing.expect(get(d, &.{"can_undo"}).bool);
    try expectInt(dot, get(d, &.{ "selection", "0" }));
    try expectInt(dot, get(d, &.{"primary"}));
    try expectInt(label, get(d, &.{ "editing", "id" }));
    try expectStr("Okay", get(d, &.{ "editing", "text" }));
    const sel = try h.ok("get_selection", "{}");
    try expectStr("#000000", get(sel, &.{ "layers", "0", "fill" }));
    try testing.expect(get(sel, &.{ "layers", "0", "selected" }).bool);
}

test "the source includes unsaved work and a later save keeps it" {
    var h: Harness = undefined;
    try h.init(sample);
    defer h.deinit();
    const untouched = get(try h.ok("get_source", "{}"), &.{"source"}).string;
    var reopened = try storage.open(testing.allocator, untouched, null);
    reopened.deinit();
    for ([_][]const u8{ "export button = frame", "ok = frame : button", "contents: copy.ok", "accent: coral", "// The component." }) |kept|
        try testing.expect(std.mem.find(u8, untouched, kept) != null);

    try h.opened.doc.setText(h.id("card/ok/label"), "Sure");
    const changed = get(try h.ok("get_source", "{}"), &.{"source"}).string;
    try testing.expect(std.mem.find(u8, changed, "label {contents: \"Sure\"}") != null);
    try testing.expect(h.live.unsaved()); // reading is not saving

    // Undo after the read: the next save must not keep the undone text.
    _ = try h.opened.doc.undo();
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try storage.save(&h.opened.doc, h.opened.source, &out.writer);
    try testing.expect(std.mem.find(u8, out.written(), "contents: copy.ok") != null);
}

test "layers list as a tree, front-most first, cut off at a depth" {
    var h: Harness = undefined;
    try h.init(sample);
    defer h.deinit();
    const all = try h.ok("list_layers", "{}");
    const card = get(all, &.{ "layers", "0" });
    try expectStr("card", get(card, &.{"path"}));
    // dot is painted above ok, so it comes first.
    try expectStr("card/dot", get(card, &.{ "children", "0", "path" }));
    try expectStr("card/ok/label", get(card, &.{ "children", "1", "children", "0", "path" }));
    try expectInt(0, get(all, &.{ "layers", "1", "index" }));

    const shallow = try h.ok("list_layers", "{\"root\":\"card\",\"depth\":0}");
    try testing.expectEqual(@as(usize, 1), get(shallow, &.{"layers"}).array.items.len);
    try expectInt(2, get(shallow, &.{ "layers", "0", "child_count" }));
    try testing.expect(get(shallow, &.{ "layers", "0" }).object.get("children") == null);

    (try h.opened.doc.edit(h.id("card/dot"))).visible = false;
    const shown = try h.ok("list_layers", "{\"root\":\"card\",\"include_hidden\":false}");
    try testing.expectEqual(@as(usize, 1), get(shown, &.{ "layers", "0", "children" }).array.items.len);
}

test "find layers by name, text, kind and place" {
    var h: Harness = undefined;
    try h.init(sample);
    defer h.deinit();
    const labels = try h.ok("find_layers", "{\"name\":\"LABEL\"}");
    try expectInt(2, get(labels, &.{"count"}));
    const texts = try h.ok("find_layers", "{\"text\":\"ok\",\"kind\":\"text\"}");
    try expectInt(1, get(texts, &.{"count"}));
    try expectStr("card/ok/label", get(texts, &.{ "layers", "0", "path" }));
    // Inside the dot's bounds but outside its circle, only the card is hit.
    const corner = try h.ok("find_layers", "{\"at\":{\"x\":401,\"y\":121}}");
    try expectStr("card", get(corner, &.{ "layers", "0", "path" }));
    try expectInt(1, get(corner, &.{"count"}));
    const middle = try h.ok("find_layers", "{\"at\":{\"x\":420,\"y\":140},\"limit\":1}");
    try expectStr("card/dot", get(middle, &.{ "layers", "0", "path" }));
    try testing.expect(get(middle, &.{"truncated"}).bool);
    const area = try h.ok("find_layers", "{\"within\":{\"x\":0,\"y\":480,\"width\":50,\"height\":50}}");
    // The button and its label, painted above it.
    try expectInt(2, get(area, &.{"count"}));
    try expectStr("button/label", get(area, &.{ "layers", "0", "path" }));
    try expectStr("button", get(area, &.{ "layers", "1", "path" }));
}

test "tokens list their values, aliases and users; components their instances" {
    var h: Harness = undefined;
    try h.init(sample);
    defer h.deinit();
    const r = try h.ok("list_tokens", "{\"group\":\"colors\"}");
    try testing.expectEqual(@as(usize, 1), get(r, &.{"groups"}).array.items.len);
    const accent = get(r, &.{ "groups", "0", "tokens", "2" });
    try expectStr("colors.accent", get(accent, &.{"token"}));
    try expectStr("#FF6B4A", get(accent, &.{"value"}));
    try expectStr("colors.coral", get(accent, &.{"alias"}));
    try expectStr("What cards use.", get(accent, &.{ "comments", "0" }));
    try expectInt(h.id("card"), get(accent, &.{ "used_by", "0", "id" }));
    // ink is written on the component and inherited by its instance.
    const ink = get(r, &.{ "groups", "0", "tokens", "0" });
    try testing.expectEqual(@as(usize, 2), get(ink, &.{"used_by"}).array.items.len);
    try expectStr("component", get(ink, &.{ "used_by", "1", "origin" }));
    try h.fails("list_tokens", "{\"group\":\"sizes\"}", "no token group \"sizes\"");

    const c = try h.ok("list_components", "{\"used_only\":true}");
    try testing.expectEqual(@as(usize, 1), get(c, &.{"components"}).array.items.len);
    const button = get(c, &.{ "components", "0" });
    try expectStr("button", get(button, &.{"name"}));
    try testing.expect(get(button, &.{"exported"}).bool);
    try expectInt(h.id("button"), get(button, &.{"id"}));
    try expectStr("The component.", get(button, &.{ "comments", "0" }));
    try expectStr("card/ok", get(button, &.{ "instances", "0", "path" }));
}

test "vectors read their outline and dashes, pictures their type and size without their data" {
    var h: Harness = undefined;
    try h.init(
        \\kannwas 2
        \\artboard {width: 400, height: 300}
        \\tick = vector {width: 40, height: 40, path: "M0 0L1 1", stroke: #112233, stroke-width: 2, stroke-dash: 6, stroke-gap: 4, stroke-round: true}
        \\photo = frame {left: 100, width: 50, height: 50, image: "data:image/png;base64,iVBORw0KGgo=", image-fit: .contain}
        \\
    );
    defer h.deinit();
    const tick = get(try h.ok("get_layers", "{\"layers\":[\"tick\"]}"), &.{ "layers", "0" });
    try expectStr("vector", get(tick, &.{"kind"}));
    // `path` stays the layer's v2 path; the outline has a name of its own.
    try expectStr("tick", get(tick, &.{"path"}));
    try expectStr("M0 0L1 1", get(tick, &.{"outline"}));
    try expectInt(6, get(tick, &.{"stroke_dash"}));
    try expectInt(4, get(tick, &.{"stroke_gap"}));
    try testing.expect(get(tick, &.{"stroke_round"}).bool);
    try testing.expect(tick.object.get("image") == null);

    const photo = get(try h.ok("get_layers", "{\"layers\":[\"photo\"]}"), &.{ "layers", "0" });
    try expectStr("data:image/png;base64,… (34 characters)", get(photo, &.{"image"}));
    try expectStr("contain", get(photo, &.{"image_fit"}));
}

test "a layer being typed into reads with the text typed so far" {
    var h: Harness = undefined;
    try h.init(sample);
    defer h.deinit();
    const label = h.id("button/label");
    h.live.editing = label;
    h.live.editing_text = "Butt";
    const l = get(try h.ok("get_layers", "{\"layers\":[\"button/label\"]}"), &.{ "layers", "0" });
    try expectStr("Butt", get(l, &.{"editing_text"}));
    // The layer's text stays what it was until typing ends.
    try expectStr("Button", get(l, &.{"text"}));
    const other = get(try h.ok("get_layers", "{\"layers\":[\"card/ok/label\"]}"), &.{ "layers", "0" });
    try testing.expect(other.object.get("editing_text") == null);
}

test "a layer added since the last save reads by id, without a path or source" {
    var h: Harness = undefined;
    try h.init(sample);
    defer h.deinit();
    const new = try h.opened.doc.addShape(.rect, 5, 5, 10, 10);
    var buf: [64]u8 = undefined;
    const l = get(try h.ok("get_layers", try std.mem.print(&buf, "{{\"layers\":[{d}]}}", .{new})), &.{ "layers", "0" });
    try testing.expect(get(l, &.{"path"}) == .null);
    try testing.expect(get(l, &.{"source"}) == .null);
    try expectStr("frame", get(l, &.{"kind"}));
}

test "wrong arguments fail with a message the caller can act on" {
    var h: Harness = undefined;
    try h.init(sample);
    defer h.deinit();
    try h.fails("get_layers", "{\"layers\":[999]}", "no layer with id 999");
    try h.fails("get_layers", "{\"layers\":[\"card/nope\"]}", "no layer at path \"card/nope\"");
    try h.fails("get_layers", "{\"layers\":[true]}", "a layer is an id number or a path string");
    try h.fails("get_layers", "{}", "`layers` lists");
    try h.fails("get_layers", "{\"layers\":[]}", "must be a list");
    try h.fails("list_layers", "{\"depth\":-1}", "`depth` must be a whole number");
    try h.fails("find_layers", "{\"kind\":\"star\"}", "not \"star\"");
    try h.fails("find_layers", "{\"at\":{\"x\":1}}", "`at` needs `y`");
    try h.fails("get_design", "[1]", "arguments must be an object");
    // Deleted layers are gone for paths too.
    try h.opened.doc.remove(h.id("card/dot"));
    try h.fails("get_layers", "{\"layers\":[\"card/dot\"]}", "no layer at path");
}

test "components list their variants, and a variant names its base" {
    var h: Harness = undefined;
    try h.init(
        \\kannwas 2
        \\@variants(danger)
        \\export button = frame {width: 100, height: 40}
        \\danger = frame : button {top: 50}
        \\
    );
    defer h.deinit();
    const c = try h.ok("list_components", "{}");
    const button = get(c, &.{ "components", "0" });
    try expectStr("danger", get(button, &.{ "variants", "0" }));
    try testing.expect(get(button, &.{"variant_of"}) == .null);
    const danger = get(c, &.{ "components", "1" });
    try expectStr("button", get(danger, &.{"variant_of"}));
    try testing.expectEqual(@as(usize, 0), get(danger, &.{"variants"}).array.items.len);
    const l = get(try h.ok("get_layers", "{\"layers\":[\"danger\"]}"), &.{ "layers", "0", "source" });
    try expectStr("button", get(l, &.{"variant_of"}));
}
