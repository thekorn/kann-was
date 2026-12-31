//! MCP tools that edit the design open in the editor, live: create, change,
//! move, nest, reorder, duplicate and delete layers, select them, set up the
//! artboard, undo and redo, and compose whole designs in one batch.
//!
//! Every call that changes the design is one undo step, a batch included.
//! A call that fails changes nothing: not the design, not its history and
//! not its unsaved state. Layers use the field names the inspection tools
//! report, with absolute positions in document units.
//!
//! Edits keep what a v2 save can express. Layers nest only in plain
//! frames, never inside a component instance, and a layer the design file
//! already places keeps its parent. Reordering moves a layer with all its
//! children among its siblings, so the order survives saving.

const std = @import("std");
const Allocator = std.mem.Allocator;
const json = std.json;
const document = @import("document.zig");
const Document = document.Document;
const Shape = document.Shape;
const Color = document.Color;
const Kind = document.Kind;
const TextAlign = document.TextAlign;
const Id = document.Id;
const source = @import("source.zig");
const storage = @import("storage.zig");
const Key = source.Key;
const mcp_read = @import("mcp_read.zig");
const mcp_tool = @import("mcp_tool.zig");
const Live = mcp_tool.Live;
const Tool = mcp_tool.Tool;
const Result = mcp_tool.Result;

/// The most operations one `apply_batch` call may hold.
pub const max_batch = 1000;

// ---- tools -------------------------------------------------------------

const Op = enum {
    create_layer,
    update_layer,
    move_layers,
    set_parent,
    reorder_layer,
    duplicate_layers,
    delete_layers,
    set_selection,
    set_canvas,
    undo,
    redo,
    apply_batch,
};

pub const tools: []const Tool = &.{
    .{
        .name = "create_layer",
        .title = "Create a layer",
        .description = "Adds a frame, ellipse or text layer on top of the design, or on top of the children of `parent`, and selects it. " ++
            "Positions are absolute document units. Unset properties take the editor's defaults for the kind. " ++
            token_help ++ "`children` creates layers inside a new frame, later ones on top. Returns the new `id` and every created id in `ids`.",
        .input_schema = obj(create_props, "[\"kind\"]"),
        .read_only = false,
        .call = callFor(.create_layer),
    },
    .{
        .name = "update_layer",
        .title = "Change a layer",
        .description = "Sets any of a layer's properties: name, text, style, position or size. " ++
            "Setting x or y moves the layer's children with it; width and height do not scale them. " ++
            "corner_radius applies to frames only; text, font_size and align to text only. " ++ token_help ++
            "Returns the layer, with the tokens its properties refer to in `tokens`.",
        .input_schema = obj(layer_target ++ "," ++ style_props, "[]"),
        .read_only = false,
        .idempotent = true,
        .call = callFor(.update_layer),
    },
    .{
        .name = "move_layers",
        .title = "Move layers",
        .description = "Moves layers by dx, dy, each with its children, and each once even when a layer and its parent are both listed.",
        .input_schema = obj(
            \\"ids":{"type":"array","items":
        ++ layer_ref ++
            \\,"minItems":1},"dx":{"type":"number"},"dy":{"type":"number"}
        , "[\"ids\"]"),
        .read_only = false,
        .call = callFor(.move_layers),
    },
    .{
        .name = "set_parent",
        .title = "Nest or unnest a layer",
        .description = "Puts a layer, with its children, inside frame `parent` on top of its children, or at the top level when parent is null. " ++
            "The layer keeps its place on the artboard. Only plain frames hold layers: not ellipses, text or component instances. " ++
            "A layer the design file already places keeps its parent; duplicate it and nest the copy instead.",
        .input_schema = obj(layer_target ++
            \\,"parent":{"description":"A frame, or null for the top level","oneOf":[{"type":"null"},
        ++ layer_ref ++ "]}", "[\"parent\"]"),
        .read_only = false,
        .idempotent = true,
        .call = callFor(.set_parent),
    },
    .{
        .name = "reorder_layer",
        .title = "Reorder a layer",
        .description = "Changes a layer's paint order among its siblings, the layers with the same parent, carrying its children along. " ++
            "Give `position` (front, back, forward or backward), or a sibling to go directly `above` or `below`. Returns the new paint index.",
        .input_schema = obj(layer_target ++
            \\,"position":{"enum":["front","back","forward","backward"]},"above":
        ++ layer_ref ++
            \\,"below":
        ++ layer_ref, "[]"),
        .read_only = false,
        .call = callFor(.reorder_layer),
    },
    .{
        .name = "duplicate_layers",
        .title = "Duplicate layers",
        .description = "Copies layers with all their children, offset by dx, dy (16 each by default), each copy directly above its original, " ++
            "and selects the copies. Copies of component instances become plain layers. Returns the copies' ids in the order given.",
        .input_schema = obj(
            \\"ids":{"type":"array","items":
        ++ layer_ref ++
            \\,"minItems":1},"dx":{"type":"number"},"dy":{"type":"number"}
        , "[\"ids\"]"),
        .read_only = false,
        .call = callFor(.duplicate_layers),
    },
    .{
        .name = "delete_layers",
        .title = "Delete layers",
        .description = "Deletes layers and everything inside them. With keep_children, children stay where they are " ++
            "and join the nearest surviving parent. Undo brings the layers back.",
        .input_schema = obj(
            \\"ids":{"type":"array","items":
        ++ layer_ref ++
            \\,"minItems":1},"keep_children":{"type":"boolean"}
        , "[\"ids\"]"),
        .read_only = false,
        .destructive = true,
        .idempotent = true,
        .call = callFor(.delete_layers),
    },
    .{
        .name = "set_selection",
        .title = "Select layers",
        .description = "Replaces the editor's selection with `ids`, or adds or removes them. The last id becomes the primary selection, " ++
            "which the inspector shows. Selection is not an undoable change. Returns the selection.",
        .input_schema = obj(
            \\"ids":{"type":"array","items":
        ++ layer_ref ++
            \\},"mode":{"enum":["replace","add","remove"]}
        , "[\"ids\"]"),
        .read_only = false,
        .idempotent = true,
        .call = callFor(.set_selection),
    },
    .{
        .name = "set_canvas",
        .title = "Set up the artboard",
        .description = "Sets the width, height and background color of the artboard (null for transparent). " ++ token_help,
        .input_schema = obj(canvas_props, "[]"),
        .read_only = false,
        .idempotent = true,
        .call = callFor(.set_canvas),
    },
    .{
        .name = "undo",
        .title = "Undo",
        .description = "Undoes the last change, made in the editor or by a tool. A batch undoes as one step.",
        .input_schema = obj("", "[]"),
        .read_only = false,
        .call = callFor(.undo),
    },
    .{
        .name = "redo",
        .title = "Redo",
        .description = "Redoes the last undone change.",
        .input_schema = obj("", "[]"),
        .read_only = false,
        .call = callFor(.redo),
    },
    .{
        .name = "apply_batch",
        .title = "Apply a batch of edits",
        .description = "Runs edit operations in order as one undo step, to compose or rework a whole design at once. " ++
            "Each operation names a `tool` (create_layer, update_layer, move_layers, set_parent, reorder_layer, duplicate_layers, " ++
            "delete_layers, set_selection or set_canvas) and takes that tool's arguments. A create_layer can set `ref`, a name that later " ++
            "operations use in place of the new layer's id. When any operation fails, nothing changes and the error names it. " ++
            "Returns each operation's result and the ids of the refs.",
        .input_schema = obj(
            \\"operations":{"type":"array","minItems":1,"maxItems":1000,"items":{"type":"object","properties":{"tool":{"enum":
            \\["create_layer","update_layer","move_layers","set_parent","reorder_layer","duplicate_layers","delete_layers","set_selection","set_canvas"]}},
            \\"required":["tool"]}}
        , "[\"operations\"]"),
        .read_only = false,
        .call = callFor(.apply_batch),
    },
};

/// A layer: its id, its v2 path such as "card/ok/label", or a batch ref.
const layer_ref =
    \\{"oneOf":[{"type":"integer","minimum":1},{"type":"string","minLength":1}],"description":"A layer id, its v2 path such as \"card/ok\", or a ref from earlier in the batch"}
;

const layer_target =
    \\"id":
++ layer_ref ++
    \\,"path":{"type":"string","description":"The layer's v2 path, in place of id"}
;

const token_help = "Any color, number, text or name can be a design token from list_tokens instead of a plain value, as in " ++
    "\"fill\":{\"token\":\"colors.primary\"}: the design then refers to the token. Prefer a token over its value when the design has one. ";

/// The schema of a property that takes `plain` or a design token.
fn orToken(comptime plain: []const u8) []const u8 {
    return "{\"oneOf\":[" ++ plain ++
        \\,{"type":"object","properties":{"token":{"type":"string","description":"A token such as \"colors.primary\""}},"required":["token"],"additionalProperties":false}]}
    ;
}

const number = orToken("{\"type\":\"number\"}");
const from_zero = orToken("{\"type\":\"number\",\"minimum\":0}");
const above_zero = orToken("{\"type\":\"number\",\"exclusiveMinimum\":0}");
const color = orToken(
    \\{"type":["string","null"],"pattern":"^#([0-9A-Fa-f]{3}|[0-9A-Fa-f]{6}|[0-9A-Fa-f]{8})$","description":"#RRGGBB or #RRGGBBAA, or null for none"}
);

const style_props =
    "\"name\":" ++ orToken("{\"type\":\"string\",\"minLength\":1}") ++
    ",\"x\":" ++ number ++ ",\"y\":" ++ number ++
    ",\"width\":" ++ from_zero ++ ",\"height\":" ++ from_zero ++
    ",\"fill\":" ++ color ++ ",\"stroke\":" ++ color ++ ",\"stroke_width\":" ++ from_zero ++
    ",\"opacity\":" ++ orToken("{\"type\":\"number\",\"minimum\":0,\"maximum\":1}") ++
    ",\"corner_radius\":" ++ orToken("{\"type\":\"number\",\"minimum\":0,\"description\":\"Frames only\"}") ++
    ",\"text\":" ++ orToken("{\"type\":\"string\",\"description\":\"Text layers only\"}") ++
    ",\"font_size\":" ++ orToken("{\"type\":\"number\",\"exclusiveMinimum\":0,\"description\":\"Text layers only\"}") ++
    \\,"align":{"enum":["left","center","right"],"description":"Text layers only"},
    \\"visible":{"type":"boolean"},"locked":{"type":"boolean"}
;

const create_props =
    \\"kind":{"enum":["frame","ellipse","text"]},
    \\"parent":
++ layer_ref ++
    \\,"ref":{"type":"string","minLength":1,"description":"A name for this layer that later batch operations can use as its id"},
    \\"children":{"type":"array","items":{"type":"object"},"description":"create_layer arguments for layers inside this frame, without parent"},
++ style_props;

const canvas_props = "\"width\":" ++ above_zero ++ ",\"height\":" ++ above_zero ++ ",\"background\":" ++ color;

fn obj(comptime props: []const u8, comptime required: []const u8) []const u8 {
    return "{\"type\":\"object\",\"properties\":{" ++ props ++ "},\"required\":" ++ required ++ ",\"additionalProperties\":false}";
}

fn callFor(comptime op: Op) mcp_tool.Call {
    return struct {
        fn call(live: *Live, arena: Allocator, args: json.Value) Allocator.Error!Result {
            return run(live, arena, op, args);
        }
    }.call;
}

// ---- running a call ----------------------------------------------------

const Failure = error{ Invalid, WriteFailed } || Allocator.Error;

const Ctx = struct {
    live: *Live,
    doc: *Document,
    a: Allocator,
    out: *json.Stringify,
    /// Batch refs: names for layers created earlier in the call.
    refs: std.array_hash_map.String(Id) = .empty,
    message: []const u8 = "",

    /// Records why the call fails, in the caller's terms.
    fn fail(c: *Ctx, comptime fmt: []const u8, args: anytype) Failure {
        c.message = try c.a.print(fmt, args);
        return error.Invalid;
    }
};

fn run(live: *Live, arena: Allocator, op: Op, args: json.Value) Allocator.Error!Result {
    const d = live.doc;
    if (d.editing) return .{ .fail = "the editor is in the middle of another edit; try again" };
    var out: std.Io.Writer.Allocating = .init(arena);
    var s: json.Stringify = .{ .writer = &out.writer };
    var c: Ctx = .{ .live = live, .doc = d, .a = arena, .out = &s };

    // Undo, redo and selection record no edit of their own.
    const transact = switch (op) {
        .undo, .redo, .set_selection => false,
        else => true,
    };
    var t: ?Document.Transaction = if (transact) try d.begin() else null;
    dispatch(&c, op, args) catch |err| {
        if (t) |*tr| d.abort(tr);
        return switch (err) {
            error.Invalid => .{ .fail = c.message },
            error.OutOfMemory, error.WriteFailed => error.OutOfMemory,
        };
    };
    if (t) |*tr| _ = d.commit(tr);
    return .{ .ok = out.written() };
}

fn dispatch(c: *Ctx, op: Op, value: json.Value) Failure!void {
    const args = try Args.init(c, value, @tagName(op));
    switch (op) {
        .create_layer => {
            var ids: std.ArrayList(Id) = .empty;
            const id = try create(c, args, null, &ids);
            try c.out.beginObject();
            try c.out.objectField("id");
            try c.out.write(id);
            try c.out.objectField("ids");
            try c.out.write(ids.items);
            try c.out.endObject();
        },
        .update_layer => try update(c, args),
        .move_layers => try moveLayers(c, args),
        .set_parent => try setParent(c, args),
        .reorder_layer => try reorder(c, args),
        .duplicate_layers => try duplicate(c, args),
        .delete_layers => try delete(c, args),
        .set_selection => try setSelection(c, args),
        .set_canvas => try setCanvas(c, args),
        .undo, .redo => try history(c, args, op == .undo),
        .apply_batch => try batch(c, args),
    }
}

// ---- arguments ---------------------------------------------------------

/// A token given for a property.
const Pick = struct { key: Key, token: []const u8 };

/// The argument that sets `key`. x and y are absolute; as a token, each is
/// the layer's distance from its parent, as the design file has it.
fn argName(key: Key) []const u8 {
    return switch (key) {
        .left => "x",
        .top => "y",
        else => mcp_read.fieldName(key),
    };
}

const Args = struct {
    c: *Ctx,
    map: ?json.ObjectMap,
    /// The tool or batch operation, for messages.
    what: []const u8,

    fn init(c: *Ctx, value: json.Value, what: []const u8) Failure!Args {
        return switch (value) {
            .null => .{ .c = c, .map = null, .what = what },
            .object => |m| .{ .c = c, .map = m, .what = what },
            else => c.fail("{s} takes an object of arguments", .{what}),
        };
    }

    fn get(a: Args, key: []const u8) ?json.Value {
        const m = a.map orelse return null;
        return m.get(key);
    }

    /// Fails on any argument not in `allowed`, so a misspelled property is
    /// not silently ignored.
    fn only(a: Args, allowed: []const []const u8) Failure!void {
        const m = a.map orelse return;
        next: for (m.keys()) |k| {
            for (allowed) |x| if (std.mem.eql(u8, k, x)) continue :next;
            return a.c.fail("{s} has no argument \"{s}\"", .{ a.what, k });
        }
    }

    fn number(a: Args, key: []const u8) Failure!?f32 {
        const v = a.get(key) orelse return null;
        const f: f64 = switch (v) {
            .integer => |i| @floatFromInt(i),
            .float => |x| x,
            else => return a.c.fail("{s} needs a number for {s}", .{ a.what, key }),
        };
        const x: f32 = @floatCast(f);
        if (!std.math.isFinite(x)) return a.c.fail("{s} is too large in {s}", .{ key, a.what });
        return x;
    }

    /// A number from `min` up, or above `min` when `exclusive`.
    fn atLeast(a: Args, key: []const u8, min: f32, exclusive: bool) Failure!?f32 {
        const x = try a.number(key) orelse return null;
        if (x < min or (exclusive and x == min))
            return a.c.fail("{s} must be {s} {d}, not {d}", .{ key, if (exclusive) "more than" else "at least", min, x });
        return x;
    }

    fn string(a: Args, key: []const u8) Failure!?[]const u8 {
        const v = a.get(key) orelse return null;
        if (v != .string) return a.c.fail("{s} needs a string for {s}", .{ a.what, key });
        return v.string;
    }

    fn boolean(a: Args, key: []const u8) Failure!?bool {
        const v = a.get(key) orelse return null;
        if (v != .bool) return a.c.fail("{s} needs true or false for {s}", .{ a.what, key });
        return v.bool;
    }

    fn oneOf(a: Args, comptime E: type, key: []const u8) Failure!?E {
        const s = try a.string(key) orelse return null;
        return std.meta.stringToEnum(E, s) orelse a.c.fail("{s} can't be \"{s}\"", .{ key, s });
    }

    /// Absent is null; JSON null is a color of null (none).
    fn color(a: Args, key: []const u8) Failure!??Color {
        const v = a.get(key) orelse return null;
        if (v == .null) return @as(?Color, null);
        if (v == .string) if (source.parseColor(v.string)) |col| return col;
        return a.c.fail("{s} must be a color such as \"#FF6B4A\" or \"#FF6B4A80\", a token such as {{\"token\":\"colors.primary\"}}, or null", .{key});
    }

    /// The token given for `key` in place of a value, or null when it is
    /// absent or a plain value.
    fn token(a: Args, key: Key) Failure!?struct { []const u8, source.TokenValue } {
        const name = argName(key);
        const v = a.get(name) orelse return null;
        if (v != .object) return null;
        const t = v.object.get("token") orelse json.Value.null;
        if (t != .string or v.object.count() != 1) return a.c.fail("{s} takes a plain value or a token such as {{\"token\":\"colors.primary\"}}", .{name});
        const value = source.tokenValue(a.c.live.source, t.string) orelse
            return a.c.fail("the design has no token \"{s}\"; list_tokens lists its tokens", .{t.string});
        const want = @tagName(key.valueType());
        if (!std.mem.eql(u8, @tagName(value), want))
            return a.c.fail("{s} needs a {s}, and the token {s} is a {s}", .{ name, want, t.string, @tagName(value) });
        return .{ t.string, value };
    }

    /// These arguments with each token given for one of `keys` replaced by
    /// its value, so it is checked and set as a plain one is, and the tokens,
    /// to pick once their values are set. `s` is the layer they are for.
    fn withoutTokens(a: Args, keys: []const Key, s: ?Shape) Failure!struct { Args, []const Pick } {
        var out = a;
        if (a.map) |m| out.map = try m.clone(a.c.a);
        var picks: std.ArrayList(Pick) = .empty;
        for (keys) |key| {
            const name, const value = try a.token(key) orelse continue;
            try picks.append(a.c.a, .{ .key = key, .token = name });
            try out.map.?.put(a.c.a, argName(key), switch (value) {
                .number => |x| .{ .float = x + if (s) |l| source.placement(a.c.doc, l, key) else 0 },
                .string => |x| .{ .string = x },
                .color => |x| if (x) |col| .{ .string = try a.c.a.print("#{X:0>2}{X:0>2}{X:0>2}{X:0>2}", .{ col.r, col.g, col.b, col.a }) } else .null,
            });
        }
        return .{ out, picks.items };
    }

    /// The layer an argument names, or null when it is absent or null.
    fn layer(a: Args, key: []const u8) Failure!?Id {
        const v = a.get(key) orelse return null;
        if (v == .null) return null;
        return try resolve(a.c, v);
    }

    fn layers(a: Args, key: []const u8) Failure![]Id {
        const v = a.get(key) orelse return a.c.fail("{s} needs {s}", .{ a.what, key });
        if (v != .array) return a.c.fail("{s} needs a list of layers for {s}", .{ a.what, key });
        const ids = try a.c.a.alloc(Id, v.array.items.len);
        for (v.array.items, ids) |item, *id| id.* = try resolve(a.c, item);
        return ids;
    }

    /// The layer the call is about: `id`, or `path`.
    fn target(a: Args) Failure!Id {
        if (a.get("id")) |v| return resolve(a.c, v);
        if (a.get("path")) |v| return resolve(a.c, v);
        return a.c.fail("{s} needs the layer's id or path", .{a.what});
    }
};

/// A layer from an id, a batch ref or a v2 path.
fn resolve(c: *Ctx, v: json.Value) Failure!Id {
    switch (v) {
        .integer => |i| {
            if (i >= 1 and i <= std.math.maxInt(Id)) if (c.doc.indexOf(@intCast(i)) != null) return @intCast(i);
            return c.fail("no layer with id {d}", .{i});
        },
        .string => |s| {
            if (c.refs.get(s)) |id| {
                if (c.doc.indexOf(id) == null) return c.fail("layer \"{s}\" was deleted earlier in the batch", .{s});
                return id;
            }
            if (findPath(c.live.source, s)) |id| if (c.doc.indexOf(id) != null) return id;
            return c.fail("no layer with the path or ref \"{s}\"", .{s});
        },
        else => return c.fail("a layer is an id number, a path or a ref string", .{}),
    }
}

/// The layer at a v2 path such as "card/ok/label": a top-level layer, then
/// the names of children down from it. Layers added since the design was
/// last opened or saved have no path yet.
fn findPath(src: *storage.Source, path: []const u8) ?Id {
    var it = std.mem.splitScalar(u8, path, '/');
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

// ---- operations --------------------------------------------------------

const style_keys = [_][]const u8{ "name", "x", "y", "width", "height", "fill", "stroke", "stroke_width", "opacity", "corner_radius", "text", "font_size", "align", "visible", "locked" };
const target_keys = [_][]const u8{ "id", "path" };

/// Drops the UnknownShape a Document method cannot return for a layer the
/// call has already found.
fn must(result: anytype) Allocator.Error!@typeInfo(@TypeOf(result)).error_union.payload {
    return result catch |err| switch (err) {
        error.UnknownShape => unreachable,
        else => |e| e,
    };
}

fn shapeOf(c: *Ctx, id: Id) *Shape {
    return c.doc.find(id).?;
}

fn kindName(k: Kind) []const u8 {
    return switch (k) {
        .rect => "frame",
        .ellipse => "ellipse",
        .text => "text",
        .vector => "vector",
    };
}

/// Whether layers put inside `id` stay inside it when the design is saved:
/// it is a frame, and not a component instance or part of one, whose
/// contents come from its component.
fn checkNest(c: *Ctx, id: Id) Failure!void {
    const s = shapeOf(c, id);
    if (s.kind != .rect) return c.fail("only frames hold layers, and \"{s}\" ({d}) is {s}", .{ s.name, id, if (s.kind == .text) "text" else "an ellipse" });
    const e = c.live.source.entries.get(id) orelse return;
    if (e.head.base) |base| return c.fail("\"{s}\" ({d}) is an instance of the component \"{s}\", whose layers come from the component", .{ s.name, id, base });
    if (e.head.kind == null) return c.fail("\"{s}\" ({d}) is part of a component instance, whose layers come from the component", .{ s.name, id });
}

/// Whether one of `ids` other than `id` is an ancestor of `id`.
fn insideAny(d: *const Document, ids: []const Id, id: Id) bool {
    for (ids) |other| if (other != id and d.isDescendant(id, other)) return true;
    return false;
}

fn create(c: *Ctx, args: Args, parent_frame: ?Id, ids: *std.ArrayList(Id)) Failure!Id {
    const d = c.doc;
    try args.only(&(style_keys ++ [_][]const u8{ "kind", "parent", "ref", "children" }));
    const kind_name = try args.string("kind") orelse return c.fail("{s} needs kind: frame, ellipse or text", .{args.what});
    const kind = source.parseKind(kind_name) orelse return c.fail("kind must be frame, ellipse or text, not \"{s}\"", .{kind_name});
    var parent = parent_frame;
    if (args.get("parent") != null) {
        if (parent_frame != null) return c.fail("layers in children are inside the frame that lists them, so they take no parent", .{});
        parent = try args.layer("parent");
    }
    if (parent) |p| try checkNest(c, p);
    const ref = try args.string("ref");
    if (ref) |r| if (c.refs.contains(r)) return c.fail("the ref \"{s}\" is already taken", .{r});

    const id = try d.addShape(kind, 0, 0, if (kind == .text) 240 else 100, if (kind == .text) 32 else 100);
    if (parent) |p| {
        (try must(d.edit(id))).parent = p;
        try moveBlock(c, id, p, true);
    }
    try applyStyle(c, args, id);
    if (ref) |r| try c.refs.put(c.a, r, id);
    try ids.append(c.a, id);

    if (args.get("children")) |children| {
        if (children != .array) return c.fail("children must be a list of layers", .{});
        if (children.array.items.len > 0 and kind != .rect) return c.fail("only frames have children, and this is {s}", .{kindName(kind)});
        for (children.array.items) |child| _ = try create(c, try Args.init(c, child, "a child layer"), id, ids);
    }
    return id;
}

fn applyStyle(c: *Ctx, given: Args, id: Id) Failure!void {
    const d = c.doc;
    const kind = shapeOf(c, id).kind;
    const args, const picks = try given.withoutTokens(Key.fields(kind), shapeOf(c, id).*);
    if (kind != .rect and args.get("corner_radius") != null) return c.fail("corner_radius applies to frames only", .{});
    if (kind != .text) for ([_][]const u8{ "text", "font_size", "align" }) |key| {
        if (args.get(key) != null) return c.fail("{s} applies to text layers only", .{key});
    };

    if (try args.string("name")) |name| {
        if (name.len == 0) return c.fail("a layer's name can't be empty", .{});
        if (!std.mem.eql(u8, name, shapeOf(c, id).name)) try must(d.setName(id, name));
    }
    if (try args.string("text")) |text| if (!std.mem.eql(u8, text, shapeOf(c, id).text)) try must(d.setText(id, text));
    const x = try args.number("x");
    const y = try args.number("y");
    if (x != null or y != null) {
        const s = shapeOf(c, id);
        try must(d.moveTo(id, x orelse s.x, y orelse s.y));
    }
    if (try args.atLeast("width", 0, false)) |w| try setField(c, id, "w", w);
    if (try args.atLeast("height", 0, false)) |h| try setField(c, id, "h", h);
    if (try args.color("fill")) |fill| try setField(c, id, "fill", fill);
    if (try args.color("stroke")) |stroke| try setField(c, id, "stroke", stroke);
    if (try args.atLeast("stroke_width", 0, false)) |sw| try setField(c, id, "stroke_width", sw);
    if (try args.atLeast("opacity", 0, false)) |o| {
        if (o > 1) return c.fail("opacity must be at most 1, not {d}", .{o});
        try setField(c, id, "opacity", o);
    }
    if (try args.atLeast("corner_radius", 0, false)) |r| try setField(c, id, "corner_radius", r);
    if (try args.atLeast("font_size", 0, true)) |f| try setField(c, id, "font_size", f);
    if (try args.oneOf(TextAlign, "align")) |a| try setField(c, id, "text_align", a);
    if (try args.boolean("visible")) |v| try setField(c, id, "visible", v);
    if (try args.boolean("locked")) |v| try setField(c, id, "locked", v);
    for (picks) |p| {
        const bound = try source.boundToken(c.live.source, d, c.a, shapeOf(c, id).*, p.key) orelse "";
        if (!std.mem.eql(u8, bound, p.token)) try must(d.pickToken(id, p.key.text(), p.token));
    }
}

/// Sets a field only when it differs, so setting a value the layer already
/// has records no change.
fn setField(c: *Ctx, id: Id, comptime name: []const u8, value: @FieldType(Shape, name)) Failure!void {
    if (std.meta.eql(@field(shapeOf(c, id).*, name), value)) return;
    const s = try must(c.doc.edit(id));
    @field(s.*, name) = value;
}

fn update(c: *Ctx, args: Args) Failure!void {
    try args.only(&(target_keys ++ style_keys));
    const id = try args.target();
    try applyStyle(c, args, id);
    try writeLayer(c, shapeOf(c, id).*);
}

fn moveLayers(c: *Ctx, args: Args) Failure!void {
    try args.only(&.{ "ids", "dx", "dy" });
    const ids = try args.layers("ids");
    const dx = try args.number("dx") orelse 0;
    const dy = try args.number("dy") orelse 0;
    for (ids, 0..) |id, i| {
        // Once each, and not again inside a moved parent.
        if (std.mem.findScalar(Id, ids[0..i], id) != null or insideAny(c.doc, ids, id)) continue;
        try must(c.doc.moveBy(id, dx, dy));
    }
    try writeIds(c, "ids", ids);
}

fn setParent(c: *Ctx, args: Args) Failure!void {
    const d = c.doc;
    try args.only(&(target_keys ++ [_][]const u8{"parent"}));
    const id = try args.target();
    if (args.get("parent") == null) return c.fail("set_parent needs parent: a frame, or null for the top level", .{});
    const parent = try args.layer("parent");
    const s = shapeOf(c, id);
    if (std.meta.eql(s.parent, parent)) return writeLayer(c, s.*);
    if (c.live.source.entries.contains(id)) return c.fail("\"{s}\" ({d}) keeps its parent because the design file places it there, " ++
        "and a save would put it back; duplicate it and nest the copy instead", .{ s.name, id });
    if (parent) |p| {
        if (p == id or d.isDescendant(p, id)) return c.fail("a layer can't go inside itself or its own children", .{});
        try checkNest(c, p);
    }
    // Into a frame: on top of its children. Out to the top level: directly
    // above the tree it left, so it looks the same.
    var anchor = parent orelse id;
    if (parent == null) while (shapeOf(c, anchor).parent) |p| {
        anchor = p;
    };
    (try must(d.edit(id))).parent = parent;
    try moveBlock(c, id, anchor, true);
    try writeLayer(c, shapeOf(c, id).*);
}

const Position = enum { front, back, forward, backward };

fn reorder(c: *Ctx, args: Args) Failure!void {
    const d = c.doc;
    try args.only(&(target_keys ++ [_][]const u8{ "position", "above", "below" }));
    const id = try args.target();
    const parent = shapeOf(c, id).parent;
    var given: usize = 0;
    for ([_][]const u8{ "position", "above", "below" }) |k| given += @intFromBool(args.get(k) != null);
    if (given != 1) return c.fail("reorder_layer needs exactly one of position, above or below", .{});

    var anchor: ?Id = null;
    var above = true;
    if (try args.oneOf(Position, "position")) |pos| {
        const at = d.indexOf(id).?;
        var first: ?Id = null;
        var last: ?Id = null;
        var before: ?Id = null;
        var after: ?Id = null;
        for (d.shapes.items, 0..) |s, i| {
            if (s.id == id or !std.meta.eql(s.parent, parent)) continue;
            if (first == null) first = s.id;
            last = s.id;
            if (i < at) before = s.id;
            if (i > at and after == null) after = s.id;
        }
        anchor, above = switch (pos) {
            .front => .{ last, true },
            .back => .{ first, false },
            .forward => .{ after, true },
            .backward => .{ before, false },
        };
    } else {
        above = args.get("above") != null;
        const other = (try args.layer(if (above) "above" else "below")) orelse return c.fail("give the sibling as an id, path or ref", .{});
        if (other == id) return c.fail("a layer can't go above or below itself", .{});
        if (!std.meta.eql(shapeOf(c, other).parent, parent))
            return c.fail("\"{s}\" and \"{s}\" have different parents; reorder_layer moves a layer among its siblings, and set_parent changes its parent", .{ shapeOf(c, id).name, shapeOf(c, other).name });
        anchor = other;
    }
    if (anchor) |a| try moveBlock(c, id, a, above);
    try c.out.beginObject();
    try c.out.objectField("id");
    try c.out.write(id);
    try c.out.objectField("index");
    try c.out.write(d.indexOf(id).?);
    try c.out.endObject();
}

/// Moves `id` and its descendants, keeping their order, directly above the
/// topmost layer of `anchor`'s tree, or directly below `anchor`.
fn moveBlock(c: *Ctx, id: Id, anchor: Id, above: bool) Failure!void {
    const d = c.doc;
    const before = try c.a.alloc(Id, d.shapes.items.len);
    for (d.shapes.items, before) |s, *b| b.* = s.id;
    var members: std.ArrayList(bool) = .empty;
    for (d.shapes.items) |s| try members.append(c.a, s.id == id or d.isDescendant(s.id, id));
    var block: std.ArrayList(Shape) = .empty;
    var keep: usize = 0;
    for (d.shapes.items, members.items) |s, member| {
        if (member) {
            try block.append(c.a, s);
        } else {
            d.shapes.items[keep] = s;
            keep += 1;
        }
    }
    d.shapes.items.len = keep;
    var at = d.indexOf(anchor).?;
    if (above) {
        for (d.shapes.items, 0..) |s, i| if (s.id == anchor or d.isDescendant(s.id, anchor)) {
            at = i;
        };
        at += 1;
    }
    // The removed layers left room, so this cannot allocate.
    d.shapes.insertSliceAssumeCapacity(at, block.items);
    for (d.shapes.items, before) |s, b| if (s.id != b) {
        d.revision += 1;
        break;
    };
}

fn duplicate(c: *Ctx, args: Args) Failure!void {
    const d = c.doc;
    try args.only(&.{ "ids", "dx", "dy" });
    const ids = try args.layers("ids");
    const dx = try args.number("dx") orelse 16;
    const dy = try args.number("dy") orelse 16;
    for (ids) |id| {
        const p = shapeOf(c, id).parent orelse continue;
        if (insideAny(d, ids, id)) continue;
        checkNest(c, p) catch |err| {
            if (err != error.Invalid) return err;
            return c.fail("a copy of \"{s}\" ({d}) could not stay where it is: {s}", .{ shapeOf(c, id).name, id, c.message });
        };
    }
    d.clearSelection();
    for (ids) |id| try d.addToSelection(id);
    try d.duplicateSelection();
    try d.moveSelectionBy(dx - 16, dy - 16);
    try writeIds(c, "ids", d.selection.items);
}

fn delete(c: *Ctx, args: Args) Failure!void {
    const d = c.doc;
    try args.only(&.{ "ids", "keep_children" });
    const ids = try args.layers("ids");
    const keep_children = try args.boolean("keep_children") orelse false;
    var gone: std.ArrayList(Id) = .empty;
    for (d.shapes.items) |s| {
        const listed = std.mem.findScalar(Id, ids, s.id) != null;
        if (listed or (!keep_children and insideAny(d, ids, s.id))) try gone.append(c.a, s.id);
    }
    for (gone.items) |id| try must(d.remove(id));
    try writeIds(c, "deleted", gone.items);
}

fn setSelection(c: *Ctx, args: Args) Failure!void {
    const d = c.doc;
    try args.only(&.{ "ids", "mode" });
    const ids = try args.layers("ids");
    const mode = try args.oneOf(enum { replace, add, remove }, "mode") orelse .replace;
    if (mode == .replace) d.clearSelection();
    for (ids) |id| switch (mode) {
        .replace, .add => try d.addToSelection(id),
        .remove => if (d.isSelected(id)) try d.toggleSelected(id),
    };
    try writeIds(c, "selection", d.selection.items);
}

fn setCanvas(c: *Ctx, given: Args) Failure!void {
    const d = c.doc;
    try given.only(&.{ "width", "height", "background" });
    const keys = [_]Key{ .width, .height, .background };
    const args, const picks = try given.withoutTokens(&keys, null);
    const w = try args.atLeast("width", 0, true);
    const h = try args.atLeast("height", 0, true);
    const bg = try args.color("background");
    // Direct writes: the open transaction holds the undo step.
    if (w) |x| if (x != d.width) {
        d.width = x;
        d.revision += 1;
    };
    if (h) |x| if (x != d.height) {
        d.height = x;
        d.revision += 1;
    };
    if (bg) |x| if (!std.meta.eql(x, d.background)) {
        d.background = x;
        d.revision += 1;
    };
    for (picks) |p| {
        const bound = try artboardToken(c, p.key) orelse "";
        if (!std.mem.eql(u8, bound, p.token)) try must(d.pickToken(Document.artboard, p.key.text(), p.token));
    }
    try c.out.beginObject();
    try c.out.objectField("width");
    try c.out.print("{d}", .{d.width});
    try c.out.objectField("height");
    try c.out.print("{d}", .{d.height});
    try c.out.objectField("background");
    try writeColor(c, d.background);
    try c.out.objectField("tokens");
    try c.out.beginObject();
    for (keys) |key| if (try artboardToken(c, key)) |token| {
        try c.out.objectField(argName(key));
        try c.out.write(token);
    };
    try c.out.endObject();
    try c.out.endObject();
}

/// The token `key` of the artboard refers to, as "group.name".
fn artboardToken(c: *Ctx, key: Key) Failure!?[]const u8 {
    const p = source.artboardToken(c.live.source, c.doc, key) orelse return null;
    return try c.a.print("{s}.{s}", .{ p.token_group, p.token_name });
}

fn history(c: *Ctx, args: Args, back: bool) Failure!void {
    const d = c.doc;
    try args.only(&.{});
    const changed = if (back) try d.undo() else try d.redo();
    try c.out.beginObject();
    try c.out.objectField("changed");
    try c.out.write(changed);
    try c.out.objectField("can_undo");
    try c.out.write(d.canUndo());
    try c.out.objectField("can_redo");
    try c.out.write(d.canRedo());
    try c.out.endObject();
}

fn batch(c: *Ctx, args: Args) Failure!void {
    try args.only(&.{"operations"});
    const ops = args.get("operations") orelse return c.fail("apply_batch needs operations", .{});
    if (ops != .array or ops.array.items.len == 0) return c.fail("operations must be a list of one or more operations", .{});
    if (ops.array.items.len > max_batch) return c.fail("a batch holds at most {d} operations, not {d}", .{ max_batch, ops.array.items.len });
    try c.out.beginObject();
    try c.out.objectField("results");
    try c.out.beginArray();
    for (ops.array.items, 1..) |item, n| {
        runOperation(c, item) catch |err| {
            if (err != error.Invalid) return err;
            const tool = if (item == .object) if (item.object.get("tool")) |t| if (t == .string) t.string else "" else "" else "";
            return c.fail("operation {d}{s}{s}{s} failed, so the batch changed nothing: {s}", .{ n, if (tool.len > 0) " (" else "", tool, if (tool.len > 0) ")" else "", c.message });
        };
    }
    try c.out.endArray();
    try c.out.objectField("refs");
    try c.out.beginObject();
    for (c.refs.keys(), c.refs.values()) |name, id| {
        try c.out.objectField(name);
        try c.out.write(id);
    }
    try c.out.endObject();
    try c.out.endObject();
}

fn runOperation(c: *Ctx, item: json.Value) Failure!void {
    if (item != .object) return c.fail("an operation is an object with a tool and its arguments", .{});
    const tool = item.object.get("tool") orelse return c.fail("the operation needs a tool", .{});
    if (tool != .string) return c.fail("tool must be a tool's name", .{});
    const op = std.meta.stringToEnum(Op, tool.string) orelse return c.fail("there is no tool \"{s}\"", .{tool.string});
    switch (op) {
        .undo, .redo, .apply_batch => return c.fail("{s} can't run inside a batch", .{tool.string}),
        else => {},
    }
    // The operation's arguments are the object without its tool.
    var copy = item;
    copy.object = try item.object.clone(c.a);
    _ = copy.object.orderedRemove("tool");
    try dispatch(c, op, copy);
}

// ---- results -----------------------------------------------------------

fn writeIds(c: *Ctx, key: []const u8, ids: []const Id) Failure!void {
    try c.out.beginObject();
    try c.out.objectField(key);
    try c.out.write(ids);
    try c.out.endObject();
}

fn writeColor(c: *Ctx, col: ?Color) Failure!void {
    const x = col orelse return c.out.write(null);
    if (x.a == 255) {
        try c.out.print("\"#{X:0>2}{X:0>2}{X:0>2}\"", .{ x.r, x.g, x.b });
    } else try c.out.print("\"#{X:0>2}{X:0>2}{X:0>2}{X:0>2}\"", .{ x.r, x.g, x.b, x.a });
}

/// A layer with the fields and names the inspection tools report.
fn writeLayer(c: *Ctx, s: Shape) Failure!void {
    const o = c.out;
    try o.beginObject();
    try o.objectField("id");
    try o.write(s.id);
    try o.objectField("kind");
    try o.write(kindName(s.kind));
    try o.objectField("name");
    try o.write(s.name);
    try o.objectField("parent");
    try o.write(s.parent);
    inline for (.{ "x", "y", "width", "height", "stroke_width", "opacity" }, .{ s.x, s.y, s.w, s.h, s.stroke_width, s.opacity }) |name, v| {
        try o.objectField(name);
        try o.print("{d}", .{v});
    }
    try o.objectField("fill");
    try writeColor(c, s.fill);
    try o.objectField("stroke");
    try writeColor(c, s.stroke);
    if (s.kind == .rect) {
        try o.objectField("corner_radius");
        try o.print("{d}", .{s.corner_radius});
    }
    if (s.kind == .text) {
        try o.objectField("text");
        try o.write(s.text);
        try o.objectField("font_size");
        try o.print("{d}", .{s.font_size});
        try o.objectField("align");
        try o.write(@tagName(s.text_align));
    }
    try o.objectField("visible");
    try o.write(s.visible);
    try o.objectField("locked");
    try o.write(s.locked);
    try o.objectField("tokens");
    try o.beginObject();
    for (Key.fields(s.kind)) |key| if (try source.boundToken(c.live.source, c.doc, c.a, s, key)) |token| {
        try o.objectField(argName(key));
        try o.write(token);
    };
    try o.endObject();
    try o.endObject();
}

// ---- tests -------------------------------------------------------------

const testing = std.testing;

/// A design open as in the editor, with the tools called as the server
/// calls them.
const Harness = struct {
    opened: storage.Opened,
    live: Live,
    arena: std.heap.ArenaAllocator,

    fn open(gpa: Allocator, text: ?[]const u8) !*Harness {
        const h = try gpa.create(Harness);
        errdefer gpa.destroy(h);
        h.opened = if (text) |t| try storage.open(gpa, t, null) else .{ .doc = .init(gpa), .source = try storage.newSource(gpa) };
        h.live = .{ .gpa = gpa, .doc = &h.opened.doc, .source = h.opened.source };
        h.arena = .init(gpa);
        return h;
    }

    fn deinit(h: *Harness) void {
        const gpa = h.live.gpa;
        h.arena.deinit();
        h.opened.deinit();
        gpa.destroy(h);
    }

    fn call(h: *Harness, name: []const u8, args: []const u8) !Result {
        _ = h.arena.reset(.retain_capacity);
        const a = h.arena.allocator();
        const v = try json.parseFromSliceLeaky(json.Value, a, args, .{});
        for (tools) |t| if (std.mem.eql(u8, t.name, name)) return t.call(&h.live, a, v);
        return error.NoSuchTool;
    }

    /// The result of a call that must succeed, parsed.
    fn ok(h: *Harness, name: []const u8, args: []const u8) !json.Value {
        switch (try h.call(name, args)) {
            .ok => |text| return json.parseFromSliceLeaky(json.Value, h.arena.allocator(), text, .{}),
            .fail => |message| {
                std.debug.print("{s} failed: {s}\n", .{ name, message });
                return error.TestUnexpectedResult;
            },
        }
    }

    /// A call that must fail, changing nothing, with a message that says `why`.
    fn fails(h: *Harness, name: []const u8, args: []const u8, why: []const u8) !void {
        const d = h.live.doc;
        const shapes = d.shapes.items.len;
        const undo = d.undo_stack.items.len;
        const redo = d.redo_stack.items.len;
        const revision = d.revision;
        switch (try h.call(name, args)) {
            .ok => |text| {
                std.debug.print("{s} should have failed but gave {s}\n", .{ name, text });
                return error.TestUnexpectedResult;
            },
            .fail => |message| if (std.mem.find(u8, message, why) == null) {
                std.debug.print("expected \"{s}\" in: {s}\n", .{ why, message });
                return error.TestUnexpectedResult;
            },
        }
        try testing.expectEqual(shapes, d.shapes.items.len);
        try testing.expectEqual(undo, d.undo_stack.items.len);
        try testing.expectEqual(redo, d.redo_stack.items.len);
        try testing.expectEqual(revision, d.revision);
        try testing.expect(!d.editing);
    }

    /// The caller frees the result.
    fn save(h: *Harness) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        errdefer out.deinit();
        try storage.save(h.live.doc, h.live.source, &out.writer);
        return out.toOwnedSlice();
    }

    fn named(h: *Harness, name: []const u8) *Shape {
        for (h.live.doc.shapes.items) |*s| if (std.mem.eql(u8, s.name, name)) return s;
        std.debug.panic("no layer {s}", .{name});
    }

    /// Layer names in paint order, joined by spaces, from `a`.
    fn order(h: *Harness) ![]const u8 {
        var out: std.Io.Writer.Allocating = .init(h.arena.allocator());
        for (h.live.doc.shapes.items, 0..) |s, i| try out.writer.print("{s}{s}", .{ if (i > 0) " " else "", s.name });
        return out.written();
    }
};

fn field(v: json.Value, name: []const u8) json.Value {
    return v.object.get(name).?;
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.find(u8, haystack, needle) == null) {
        std.debug.print("expected to find:\n{s}\nin:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedContains;
    }
}

const with_instance =
    \\kannwas 2
    \\
    \\export button = frame {
    \\  left: 0,
    \\  top: 500,
    \\  width: 100,
    \\  height: 40
    \\
    \\  label = text {top: 10, width: 100, height: 20, contents: "Button"}
    \\}
    \\
    \\card = frame {
    \\  left: 100,
    \\  top: 100,
    \\  width: 400,
    \\  height: 300
    \\
    \\  ok = frame : button {left: 20, top: 200}
    \\
    \\  dot = ellipse {left: 10, top: 10, width: 8, height: 8}
    \\}
    \\
;

test "every tool has a unique name and its schemas are JSON objects" {
    for (tools, 0..) |t, i| {
        for (tools[0..i]) |other| try testing.expect(!std.mem.eql(u8, t.name, other.name));
        const parsed = try json.parseFromSlice(json.Value, testing.allocator, t.input_schema, .{});
        defer parsed.deinit();
        try testing.expectEqualStrings("object", field(parsed.value, "type").string);
        try testing.expect(!t.read_only);
        _ = std.meta.stringToEnum(Op, t.name).?;
    }
    try testing.expectEqual(std.enums.values(Op).len, tools.len);
}

test "a batch composes a nested design as one undo step that saves as v2" {
    const h = try Harness.open(testing.allocator, null);
    defer h.deinit();
    const result = try h.ok("apply_batch",
        \\{"operations":[
        \\ {"tool":"set_canvas","width":800,"height":600,"background":"#F5F1EA"},
        \\ {"tool":"create_layer","kind":"frame","ref":"card","name":"Card","x":100,"y":50,"width":400,"height":300,"fill":"#FFFFFF","corner_radius":24,
        \\  "children":[
        \\   {"kind":"text","ref":"title","name":"Title","x":120,"y":70,"width":300,"height":40,"text":"Hello","font_size":32,"fill":"#1F1B16"},
        \\   {"kind":"frame","ref":"button","name":"Button","x":120,"y":250,"width":160,"height":48,"fill":"#FF6B4A80"}]},
        \\ {"tool":"create_layer","kind":"text","parent":"button","name":"Label","x":130,"y":262,"width":140,"height":24,"text":"Go","align":"center"},
        \\ {"tool":"update_layer","id":"title","text":"Hello, world"},
        \\ {"tool":"create_layer","kind":"ellipse","name":"Sun","x":600,"y":40,"width":120,"height":120}
        \\]}
    );
    try testing.expectEqual(@as(usize, 5), field(result, "results").array.items.len);
    const refs = field(result, "refs");
    try testing.expectEqual(@as(i64, 1), field(refs, "card").integer);
    try testing.expectEqual(@as(i64, 3), field(refs, "button").integer);

    const d = h.live.doc;
    try testing.expectEqualStrings("Card Title Button Label Sun", try h.order());
    try testing.expectEqual(@as(f32, 800), d.width);
    try testing.expectEqual(@as(?Id, 3), h.named("Label").parent);
    try testing.expectEqual(@as(?Id, 1), h.named("Button").parent);
    try testing.expectEqual(@as(usize, 1), d.undo_stack.items.len);

    // The file nests the layers, with positions relative to their parent.
    const bytes = try h.save();
    defer testing.allocator.free(bytes);
    try expectContains(bytes, "artboard {width: 800, height: 600, background: #F5F1EA}");
    try expectContains(bytes, "  title = text {\n    name: \"Title\",\n    left: 20,\n    top: 20,");
    try expectContains(bytes, "contents: \"Hello, world\"");
    try expectContains(bytes, "fill: #FF6B4A80");
    try expectContains(bytes, "    label = text {\n      name: \"Label\",\n      left: 10,\n      top: 12,");
    var reopened = try storage.open(testing.allocator, bytes, null);
    defer reopened.deinit();
    try testing.expectEqual(d.shapes.items.len, reopened.doc.shapes.items.len);
    for (d.shapes.items, reopened.doc.shapes.items) |a, b| {
        try testing.expectEqualStrings(a.name, b.name);
        try testing.expectEqual(a.x, b.x);
        try testing.expectEqual(a.y, b.y);
        try testing.expectEqual(a.parent, b.parent);
    }

    const undone = try h.ok("undo", "{}");
    try testing.expect(field(undone, "changed").bool and !field(undone, "can_undo").bool);
    try testing.expectEqual(@as(usize, 0), d.shapes.items.len);
    try testing.expectEqual(@as(f32, 1280), d.width);
    _ = try h.ok("redo", "{}");
    try testing.expectEqualStrings("Card Title Button Label Sun", try h.order());
    try testing.expect(!field(try h.ok("redo", "{}"), "changed").bool);
}

test "a failing batch changes nothing and names the operation" {
    const h = try Harness.open(testing.allocator, null);
    defer h.deinit();
    _ = try h.ok("create_layer", "{\"kind\":\"frame\",\"name\":\"Kept\"}");
    _ = try h.ok("create_layer", "{\"kind\":\"ellipse\"}");
    _ = try h.ok("undo", "{}"); // leaves a redo step the failure must keep
    try h.fails("apply_batch",
        \\{"operations":[{"tool":"create_layer","kind":"text","ref":"t"},{"tool":"update_layer","id":"t","corner_radius":4}]}
    , "operation 2 (update_layer) failed, so the batch changed nothing: corner_radius applies to frames only");
    try h.fails("apply_batch",
        \\{"operations":[{"tool":"delete_layers","ids":[1]},{"tool":"update_layer","id":1,"name":"Gone"}]}
    , "no layer with id 1");
    try h.fails("apply_batch", "{\"operations\":[{\"tool\":\"undo\"}]}", "undo can't run inside a batch");
    try h.fails("apply_batch", "{\"operations\":[{\"tool\":\"create_layer\",\"kind\":\"frame\",\"ref\":\"a\"},{\"tool\":\"create_layer\",\"kind\":\"frame\",\"ref\":\"a\"}]}", "ref \"a\" is already taken");
    try testing.expectEqualStrings("Kept", h.named("Kept").name);
    try testing.expect(field(try h.ok("redo", "{}"), "changed").bool);
}

test "update_layer checks every value and moves children with their frame" {
    const h = try Harness.open(testing.allocator, with_instance);
    defer h.deinit();
    const revision = h.live.doc.revision;
    try h.fails("update_layer", "{\"path\":\"card/dot\",\"opacity\":2}", "opacity must be at most 1");
    try h.fails("update_layer", "{\"path\":\"card/dot\",\"text\":\"x\"}", "text applies to text layers only");
    try h.fails("update_layer", "{\"path\":\"card/dot\",\"background\":\"#000000\"}", "no argument \"background\"");
    try h.fails("update_layer", "{\"path\":\"card/dot\",\"fill\":\"red\"}", "fill must be a color");
    try h.fails("update_layer", "{\"path\":\"card/dot\",\"width\":-1}", "width must be at least 0");
    try h.fails("update_layer", "{\"path\":\"card/nope\",\"x\":1}", "no layer with the path or ref \"card/nope\"");
    try h.fails("update_layer", "{\"id\":99,\"x\":1}", "no layer with id 99");
    try h.fails("update_layer", "{\"x\":1}", "needs the layer's id or path");
    try testing.expectEqual(revision, h.live.doc.revision);

    const card = try h.ok("update_layer", "{\"path\":\"card\",\"x\":150,\"fill\":null,\"stroke\":\"#11223344\",\"name\":\"Main card\"}");
    try testing.expectEqualStrings("#11223344", field(card, "stroke").string);
    try testing.expect(field(card, "fill") == .null);
    try testing.expectEqualStrings("frame", field(card, "kind").string);
    // The children came along, the instance's label too.
    try testing.expectEqual(@as(f32, 160), h.named("dot").x);
    try testing.expectEqual(@as(f32, 170), h.live.doc.find(findPath(h.live.source, "card/ok/label").?).?.x);
    try testing.expectEqual(@as(usize, 1), h.live.doc.undo_stack.items.len);

    // An instance's child takes an override, keeping the instance.
    _ = try h.ok("update_layer", "{\"path\":\"card/ok/label\",\"text\":\"OK\",\"align\":\"center\"}");
    const bytes = try h.save();
    defer testing.allocator.free(bytes);
    try expectContains(bytes, "ok = frame : button {\n    left: 20,\n    top: 200\n    label {contents: \"OK\", align: .center}\n  }");
}

test "nesting keeps to what v2 can save" {
    const h = try Harness.open(testing.allocator, with_instance);
    defer h.deinit();
    try h.fails("set_parent", "{\"path\":\"card/dot\",\"parent\":null}", "keeps its parent because the design file places it there");
    try h.fails("create_layer", "{\"kind\":\"text\",\"parent\":\"card/ok\"}", "is an instance of the component \"button\"");
    try h.fails("create_layer", "{\"kind\":\"text\",\"parent\":\"card/ok/label\"}", "only frames hold layers");
    try h.fails("create_layer", "{\"kind\":\"ellipse\",\"children\":[{\"kind\":\"text\"}]}", "only frames have children");
    try h.fails("create_layer", "{\"kind\":\"frame\",\"children\":[{\"kind\":\"text\",\"parent\":1}]}", "take no parent");
    try h.fails("duplicate_layers", "{\"ids\":[\"card/ok/label\"]}", "could not stay where it is");

    // New layers nest in plain frames and move between them.
    const id = field(try h.ok("create_layer", "{\"kind\":\"frame\",\"name\":\"Badge\",\"x\":400,\"y\":120,\"width\":40,\"height\":40}"), "id").integer;
    try testing.expectEqual(@as(i64, 7), id);
    try h.fails("set_parent", "{\"id\":7,\"parent\":7}", "inside itself");
    _ = try h.ok("create_layer", "{\"kind\":\"text\",\"name\":\"Count\",\"x\":410,\"y\":130,\"parent\":7}");
    _ = try h.ok("set_parent", "{\"id\":7,\"parent\":\"card\"}");
    // On top of the card's tree, carrying its text along.
    try testing.expectEqualStrings("button label card ok label dot Badge Count", try h.order());
    try h.fails("create_layer", "{\"kind\":\"ellipse\",\"parent\":8}", "only frames hold layers, and \"Count\" (8) is text");
    try h.fails("set_parent", "{\"id\":7,\"parent\":8}", "inside itself or its own children");
    // Back to the top level, directly above the tree it left.
    const top = try h.ok("set_parent", "{\"id\":7,\"parent\":null}");
    try testing.expect(field(top, "parent") == .null);
    try testing.expectEqual(@as(f32, 400), h.named("Badge").x);
    try testing.expectEqualStrings("button label card ok label dot Badge Count", try h.order());

    _ = try h.ok("set_parent", "{\"id\":7,\"parent\":\"card\"}");
    const nested = try h.save();
    defer testing.allocator.free(nested);
    try expectContains(nested, "  badge = frame {\n    name: \"Badge\",\n    left: 300,\n    top: 20,");
    try expectContains(nested, "    count = text {\n      name: \"Count\",\n      left: 10,");
    // Saved, the file places it, and it has a path.
    try h.fails("set_parent", "{\"path\":\"card/badge\",\"parent\":null}", "keeps its parent");
}

test "reordering moves a layer with its children among its siblings" {
    const h = try Harness.open(testing.allocator, null);
    defer h.deinit();
    _ = try h.ok("apply_batch",
        \\{"operations":[
        \\ {"tool":"create_layer","kind":"frame","name":"A","children":[{"kind":"text","name":"a1"},{"kind":"ellipse","name":"a2"}]},
        \\ {"tool":"create_layer","kind":"frame","name":"B","children":[{"kind":"frame","name":"b1","children":[{"kind":"text","name":"b1x"}]}]},
        \\ {"tool":"create_layer","kind":"ellipse","name":"C"}
        \\]}
    );
    const steps = h.live.doc.undo_stack.items.len;
    try testing.expectEqualStrings("A a1 a2 B b1 b1x C", try h.order());
    _ = try h.ok("reorder_layer", "{\"id\":1,\"position\":\"front\"}");
    try testing.expectEqualStrings("B b1 b1x C A a1 a2", try h.order());
    _ = try h.ok("reorder_layer", "{\"id\":1,\"position\":\"backward\"}");
    try testing.expectEqualStrings("B b1 b1x A a1 a2 C", try h.order());
    const r = try h.ok("reorder_layer", "{\"id\":7,\"below\":4}");
    try testing.expectEqual(@as(i64, 0), field(r, "index").integer);
    try testing.expectEqualStrings("C B b1 b1x A a1 a2", try h.order());
    _ = try h.ok("reorder_layer", "{\"id\":4,\"above\":1}");
    try testing.expectEqualStrings("C A a1 a2 B b1 b1x", try h.order());
    _ = try h.ok("reorder_layer", "{\"id\":2,\"position\":\"forward\"}");
    try testing.expectEqualStrings("C A a2 a1 B b1 b1x", try h.order());
    try testing.expectEqual(steps + 5, h.live.doc.undo_stack.items.len);

    // Already in front: no change and no undo step.
    _ = try h.ok("reorder_layer", "{\"id\":4,\"position\":\"front\"}");
    _ = try h.ok("reorder_layer", "{\"id\":5,\"position\":\"back\"}");
    try testing.expectEqual(steps + 5, h.live.doc.undo_stack.items.len);
    try h.fails("reorder_layer", "{\"id\":2,\"above\":5}", "have different parents");
    try h.fails("reorder_layer", "{\"id\":2,\"position\":\"top\"}", "position can't be \"top\"");
    try h.fails("reorder_layer", "{\"id\":2,\"position\":\"front\",\"above\":3}", "exactly one of");

    // The order survives saving.
    const bytes = try h.save();
    defer testing.allocator.free(bytes);
    var reopened = try storage.open(testing.allocator, bytes, null);
    defer reopened.deinit();
    for (h.live.doc.shapes.items, reopened.doc.shapes.items) |a, b| try testing.expectEqualStrings(a.name, b.name);
}

test "move, duplicate, delete and select by id, path and ref" {
    const h = try Harness.open(testing.allocator, with_instance);
    defer h.deinit();
    const d = h.live.doc;
    // A frame and its own child listed together move once.
    _ = try h.ok("move_layers", "{\"ids\":[\"card\",\"card/dot\",\"card\"],\"dx\":5,\"dy\":-5}");
    try testing.expectEqual(@as(f32, 115), h.named("dot").x);
    try testing.expectEqual(@as(f32, 105), h.named("card").x);

    const copies = try h.ok("duplicate_layers", "{\"ids\":[\"card/dot\"],\"dx\":0,\"dy\":30}");
    const copy: Id = @intCast(field(copies, "ids").array.items[0].integer);
    try testing.expectEqual(@as(f32, 115), d.find(copy).?.x);
    try testing.expectEqual(@as(f32, 135), d.find(copy).?.y);
    try testing.expectEqual(h.named("card").id, d.find(copy).?.parent.?);
    try testing.expectEqualSlices(Id, &.{copy}, d.selection.items);

    const sel = try h.ok("set_selection", "{\"ids\":[\"card\",\"card/ok\"],\"mode\":\"add\"}");
    try testing.expectEqual(@as(usize, 3), field(sel, "selection").array.items.len);
    _ = try h.ok("set_selection", "{\"ids\":[\"card\"],\"mode\":\"remove\"}");
    try testing.expectEqual(h.named("ok").id, d.primarySelected().?.id);
    const steps = d.undo_stack.items.len;
    _ = try h.ok("set_selection", "{\"ids\":[]}");
    try testing.expectEqual(@as(usize, 0), d.selection.items.len);
    try testing.expectEqual(steps, d.undo_stack.items.len);

    // keep_children keeps the card's contents; without it they go too.
    const kept = try h.ok("delete_layers", "{\"ids\":[\"card\"],\"keep_children\":true}");
    try testing.expectEqual(@as(usize, 1), field(kept, "deleted").array.items.len);
    try testing.expectEqual(@as(?Id, null), h.named("dot").parent);
    _ = try h.ok("undo", "{}");
    const gone = try h.ok("delete_layers", "{\"ids\":[\"card\"]}");
    try testing.expectEqual(@as(usize, 5), field(gone, "deleted").array.items.len);
    try testing.expectEqualStrings("button label", try h.order());
    try h.fails("delete_layers", "{\"ids\":[\"card\"]}", "no layer with the path or ref \"card\"");
    try h.fails("set_canvas", "{\"width\":0}", "width must be more than 0");
    _ = try h.ok("set_canvas", "{\"background\":null}");
    try testing.expectEqual(@as(?Color, null), d.background);
}

test "the tools wait while the editor is mid-gesture" {
    const h = try Harness.open(testing.allocator, null);
    defer h.deinit();
    try h.live.doc.beginEdit();
    defer h.live.doc.endEdit();
    const r = try h.call("create_layer", "{\"kind\":\"frame\"}");
    try testing.expect(r == .fail);
    try testing.expectEqual(@as(usize, 0), h.live.doc.shapes.items.len);
}

test "running out of memory mid-batch leaks nothing and leaves the design whole" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            const h = try Harness.open(gpa, with_instance);
            defer h.deinit();
            const before = h.live.doc.shapes.items.len;
            const r = h.call("apply_batch",
                \\{"operations":[
                \\ {"tool":"create_layer","kind":"frame","ref":"f","children":[{"kind":"text","text":"Hi"}]},
                \\ {"tool":"set_parent","id":"f","parent":"card"},
                \\ {"tool":"duplicate_layers","ids":["card"]},
                \\ {"tool":"reorder_layer","path":"card","position":"back"},
                \\ {"tool":"delete_layers","ids":["card/dot"]}
                \\]}
            ) catch |err| {
                try testing.expectEqual(before, h.live.doc.shapes.items.len);
                try testing.expect(!h.live.doc.editing);
                return err;
            };
            try testing.expect(r == .ok);
        }
    }.run, .{});
}

test "setting values a layer already has records no change and keeps redo" {
    const h = try Harness.open(testing.allocator, null);
    defer h.deinit();
    const d = h.live.doc;
    _ = try h.ok("create_layer", "{\"kind\":\"frame\",\"name\":\"A\",\"x\":10,\"y\":20}");
    _ = try h.ok("update_layer", "{\"id\":1,\"fill\":\"#000000\"}");
    try testing.expect(field(try h.ok("undo", "{}"), "can_redo").bool);
    const steps = d.undo_stack.items.len;
    const revision = d.revision;

    // Each of these names what the design already is.
    _ = try h.ok("update_layer", "{\"id\":1,\"name\":\"A\",\"x\":10,\"y\":20,\"width\":100,\"fill\":\"#D9D4CC\",\"corner_radius\":8,\"visible\":true,\"locked\":false}");
    _ = try h.ok("set_canvas", "{\"width\":1280,\"background\":\"#FFFFFF\"}");
    _ = try h.ok("set_parent", "{\"id\":1,\"parent\":null}");
    _ = try h.ok("reorder_layer", "{\"id\":1,\"position\":\"front\"}");
    _ = try h.ok("move_layers", "{\"ids\":[1]}");
    try testing.expectEqual(steps, d.undo_stack.items.len);
    try testing.expectEqual(revision, d.revision);

    // So the undone change can still come back.
    const redone = try h.ok("redo", "{}");
    try testing.expect(field(redone, "changed").bool and !field(redone, "can_redo").bool);
    try testing.expectEqual(Color.hex(0x000000), d.find(1).?.fill.?);
}

test "malformed arguments fail with a message that says what to fix" {
    const h = try Harness.open(testing.allocator, null);
    defer h.deinit();
    _ = try h.ok("create_layer", "{\"kind\":\"frame\",\"name\":\"A\"}");
    const cases = [_][3][]const u8{
        .{ "create_layer", "[1]", "create_layer takes an object of arguments" },
        .{ "create_layer", "null", "create_layer needs kind" },
        .{ "create_layer", "{\"kind\":\"star\"}", "kind must be frame, ellipse or text, not \"star\"" },
        .{ "create_layer", "{\"kind\":\"frame\",\"x\":\"10\"}", "create_layer needs a number for x" },
        .{ "create_layer", "{\"kind\":\"frame\",\"x\":1e300}", "x is too large" },
        .{ "create_layer", "{\"kind\":\"frame\",\"visible\":1}", "needs true or false for visible" },
        .{ "create_layer", "{\"kind\":\"frame\",\"name\":3}", "needs a string for name" },
        .{ "create_layer", "{\"kind\":\"frame\",\"name\":\"\"}", "name can't be empty" },
        .{ "create_layer", "{\"kind\":\"text\",\"font_size\":0}", "font_size must be more than 0" },
        .{ "create_layer", "{\"kind\":\"text\",\"align\":\"justify\"}", "align can't be \"justify\"" },
        .{ "create_layer", "{\"kind\":\"frame\",\"children\":{}}", "children must be a list" },
        .{ "create_layer", "{\"kind\":\"frame\",\"children\":[3]}", "a child layer takes an object of arguments" },
        .{ "create_layer", "{\"kind\":\"frame\",\"parent\":true}", "a layer is an id number, a path or a ref" },
        .{ "move_layers", "{}", "move_layers needs ids" },
        .{ "move_layers", "{\"ids\":1}", "needs a list of layers for ids" },
        .{ "move_layers", "{\"ids\":[0]}", "no layer with id 0" },
        .{ "move_layers", "{\"ids\":[-1]}", "no layer with id -1" },
        .{ "move_layers", "{\"ids\":[4294967297]}", "no layer with id 4294967297" },
        .{ "set_parent", "{\"id\":1}", "set_parent needs parent" },
        .{ "reorder_layer", "{\"id\":1}", "exactly one of" },
        .{ "reorder_layer", "{\"id\":1,\"above\":null}", "give the sibling as an id" },
        .{ "reorder_layer", "{\"id\":1,\"below\":1}", "can't go above or below itself" },
        .{ "delete_layers", "{\"ids\":[1],\"keep_children\":\"yes\"}", "needs true or false for keep_children" },
        .{ "set_selection", "{\"ids\":[1],\"mode\":\"toggle\"}", "mode can't be \"toggle\"" },
        .{ "set_canvas", "{\"background\":\"#12345\"}", "background must be a color" },
        .{ "set_canvas", "{\"height\":-5}", "height must be more than 0" },
        .{ "undo", "{\"steps\":2}", "undo has no argument \"steps\"" },
    };
    for (cases) |case| try h.fails(case[0], case[1], case[2]);
    try testing.expectEqualStrings("A", try h.order());
}

test "a batch refuses malformed operations and rolls back canvas and selection" {
    const h = try Harness.open(testing.allocator, with_instance);
    defer h.deinit();
    const d = h.live.doc;
    _ = try h.ok("set_selection", "{\"ids\":[\"card\"]}");
    try h.fails("apply_batch", "{}", "apply_batch needs operations");
    try h.fails("apply_batch", "{\"operations\":{}}", "a list of one or more operations");
    try h.fails("apply_batch", "{\"operations\":[]}", "a list of one or more operations");
    try h.fails("apply_batch", "{\"operations\":[1]}", "operation 1 failed, so the batch changed nothing: an operation is an object");
    try h.fails("apply_batch", "{\"operations\":[{}]}", "operation 1 failed, so the batch changed nothing: the operation needs a tool");
    try h.fails("apply_batch", "{\"operations\":[{\"tool\":7}]}", "tool must be a tool's name");
    try h.fails("apply_batch", "{\"operations\":[{\"tool\":\"save_design\"}]}", "there is no tool \"save_design\"");
    try h.fails("apply_batch", "{\"operations\":[{\"tool\":\"redo\"}]}", "redo can't run inside a batch");
    try h.fails("apply_batch", "{\"operations\":[{\"tool\":\"apply_batch\",\"operations\":[]}]}", "apply_batch can't run inside a batch");

    // Too many operations: refused before any runs.
    var many: std.Io.Writer.Allocating = .init(testing.allocator);
    defer many.deinit();
    try many.writer.writeAll("{\"operations\":[");
    for (0..max_batch + 1) |i| try many.writer.print("{s}{{\"tool\":\"set_canvas\",\"width\":{d}}}", .{ if (i > 0) "," else "", i + 1 });
    try many.writer.writeAll("]}");
    try h.fails("apply_batch", many.written(), "at most 1000 operations, not 1001");

    // Later operations fail on a ref to a layer deleted earlier, and a
    // failure deep inside the children of a create names its operation.
    try h.fails("apply_batch",
        \\{"operations":[{"tool":"create_layer","kind":"ellipse","ref":"e"},{"tool":"delete_layers","ids":["e"]},{"tool":"move_layers","ids":["e"],"dx":1}]}
    , "operation 3 (move_layers) failed, so the batch changed nothing: layer \"e\" was deleted earlier in the batch");
    try h.fails("apply_batch",
        \\{"operations":[{"tool":"set_canvas","width":10,"background":null},{"tool":"set_selection","ids":[]},
        \\ {"tool":"create_layer","kind":"frame","children":[{"kind":"frame","children":[{"kind":"text","corner_radius":2}]}]}]}
    , "operation 3 (create_layer) failed, so the batch changed nothing: corner_radius applies to frames only");
    try testing.expectEqual(@as(f32, 1280), d.width);
    try testing.expectEqual(Color.hex(0xFFFFFF), d.background.?);
    try testing.expectEqualSlices(Id, &.{h.named("card").id}, d.selection.items);

    // A batch may select, unlike undo and redo, and that joins its step.
    _ = try h.ok("apply_batch", "{\"operations\":[{\"tool\":\"create_layer\",\"kind\":\"ellipse\",\"ref\":\"e\"},{\"tool\":\"set_selection\",\"ids\":[\"e\",\"card\"]}]}");
    try testing.expectEqual(@as(usize, 2), d.selection.items.len);
    _ = try h.ok("undo", "{}");
    try testing.expectEqualSlices(Id, &.{h.named("card").id}, d.selection.items);
    const empty = try h.ok("undo", "{}");
    try testing.expect(!field(empty, "changed").bool and !field(empty, "can_undo").bool and field(empty, "can_redo").bool);
}

test "refs, paths and ids name layers, and a ref wins over a path" {
    const h = try Harness.open(testing.allocator, with_instance);
    defer h.deinit();
    const d = h.live.doc;
    const card = h.named("card").id;
    // A batch ref called "card" names the new layer, not the file's card.
    const r = try h.ok("apply_batch",
        \\{"operations":[{"tool":"create_layer","kind":"frame","ref":"card","name":"Other"},
        \\ {"tool":"update_layer","id":"card","x":900},{"tool":"update_layer","path":"card","name":"Renamed"}]}
    );
    try testing.expectEqual(@as(f32, 900), h.named("Renamed").x);
    try testing.expectEqual(@as(f32, 100), d.find(card).?.x);
    try testing.expectEqualStrings("frame", field(field(r, "results").array.items[1], "kind").string);
    // Outside the batch, the ref is gone and the path names the file's card.
    _ = try h.ok("update_layer", "{\"id\":\"card\",\"y\":150}");
    try testing.expectEqual(@as(f32, 150), d.find(card).?.y);

    // An instance's part has a path through the instance; a layer added
    // since the last save has none yet.
    const label = try h.ok("update_layer", "{\"path\":\"card/ok/label\",\"locked\":true,\"stroke_width\":2}");
    try testing.expectEqualStrings("label", field(label, "name").string);
    try testing.expectEqual(@as(i64, @intCast(h.named("ok").id)), field(label, "parent").integer);
    try testing.expectEqualStrings("left", field(label, "align").string);
    try h.fails("update_layer", "{\"path\":\"renamed\",\"x\":1}", "no layer with the path or ref \"renamed\"");
    try h.fails("update_layer", "{\"path\":\"button/label/deeper\",\"x\":1}", "no layer with the path or ref");

    // Selecting by path keeps one entry per layer, and removing what is
    // not selected changes nothing.
    _ = try h.ok("set_selection", "{\"ids\":[\"card/ok/label\",\"card/dot\",\"card/ok/label\"]}");
    const sel = try h.ok("set_selection", "{\"ids\":[\"card\"],\"mode\":\"remove\"}");
    try testing.expectEqual(@as(usize, 2), field(sel, "selection").array.items.len);
    try testing.expectEqual(h.named("dot").id, d.primarySelected().?.id);
}

test "edits to a design file save and reopen as they look in the editor" {
    const h = try Harness.open(testing.allocator, with_instance);
    defer h.deinit();
    _ = try h.ok("apply_batch",
        \\{"operations":[
        \\ {"tool":"set_canvas","width":640,"height":480},
        \\ {"tool":"reorder_layer","path":"card/dot","position":"back"},
        \\ {"tool":"update_layer","path":"card/ok","fill":"#2D4A3E","opacity":0.5},
        \\ {"tool":"duplicate_layers","ids":["card/dot","card"],"dx":0,"dy":400},
        \\ {"tool":"create_layer","kind":"text","parent":"card","name":"Note","x":300,"y":110,"text":"New","visible":false}
        \\]}
    );
    try testing.expectEqualStrings("button label card dot ok label Note card dot ok label", try h.order());

    const bytes = try h.save();
    defer testing.allocator.free(bytes);
    const r = try Harness.open(testing.allocator, bytes);
    defer r.deinit();
    const a = h.live.doc;
    const b = r.live.doc;
    try testing.expectEqual(@as(f32, 640), b.width);
    try testing.expectEqual(a.shapes.items.len, b.shapes.items.len);
    for (a.shapes.items, b.shapes.items) |x, y| {
        try testing.expectEqualStrings(x.name, y.name);
        try testing.expectEqualStrings(x.text, y.text);
        try testing.expectEqual(x.x, y.x);
        try testing.expectEqual(x.y, y.y);
        try testing.expectEqual(x.fill, y.fill);
        try testing.expectEqual(x.opacity, y.opacity);
        try testing.expectEqual(x.font_size, y.font_size);
        try testing.expectEqual(x.visible, y.visible);
        try testing.expectEqual(x.parent == null, y.parent == null);
        if (x.parent) |p| try testing.expectEqualStrings(a.find(p).?.name, b.find(y.parent.?).?.name);
    }
    // The original instance still builds on the component, the copy of the
    // card is a plain layer, and the reopened layers have paths.
    try expectContains(bytes, "ok = frame : button {");
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, ": button"));
    _ = try r.ok("update_layer", "{\"path\":\"card/note\",\"visible\":true}");
    try testing.expect(r.named("Note").visible);
}

const with_tokens =
    \\kannwas 2
    \\
    \\colors = tokens {
    \\  primary: #FF6B4A,
    \\  // The same color as primary.
    \\  accent: #FF6B4A,
    \\  link: primary,
    \\  paper: #FFFFFF,
    \\  none: none
    \\}
    \\
    \\sizes = tokens {
    \\  gap: 24,
    \\  radius: 12
    \\}
    \\
    \\copy = tokens {
    \\  title: "Hello"
    \\}
    \\
    \\button = frame {
    \\  left: 0,
    \\  top: 500,
    \\  width: 100,
    \\  height: 40,
    \\  fill: colors.accent
    \\
    \\  label = text {width: 100, height: 20, contents: "Go", fill: colors.accent}
    \\}
    \\
    \\card = frame {
    \\  left: 100,
    \\  top: 100,
    \\  width: 400,
    \\  height: 300
    \\
    \\  title = text {left: 10, top: 10, width: 200, height: 40, contents: "Hi", fill: #112233}
    \\
    \\  ok = frame : button {left: 20, top: 200}
    \\}
    \\
;

/// Saves and checks that the file has `needle`.
fn expectSaved(h: *Harness, needle: []const u8) !void {
    const bytes = try h.save();
    defer testing.allocator.free(bytes);
    try expectContains(bytes, needle);
}

test "a property set to a token refers to it in the file, and undo takes that back, also past a save" {
    const h = try Harness.open(testing.allocator, with_tokens);
    defer h.deinit();
    const label = findPath(h.live.source, "card/ok/label").?;

    const r = try h.ok("update_layer", "{\"path\":\"card/title\",\"fill\":{\"token\":\"colors.link\"}}");
    try testing.expectEqualStrings("colors.link", field(field(r, "tokens"), "fill").string);
    try testing.expectEqualStrings("#FF6B4A", field(r, "fill").string);
    try testing.expectEqual(@as(usize, 1), h.live.doc.undo_stack.items.len);
    try expectSaved(h, "fill: colors.link");
    _ = try h.ok("undo", "{}");
    try expectSaved(h, "fill: #112233");
    _ = try h.ok("redo", "{}");
    try expectSaved(h, "fill: colors.link");

    // Setting it again changes nothing; another value replaces it.
    const revision = h.live.doc.revision;
    _ = try h.ok("update_layer", "{\"path\":\"card/title\",\"fill\":{\"token\":\"colors.link\"}}");
    try testing.expectEqual(revision, h.live.doc.revision);
    const plain = try h.ok("update_layer", "{\"path\":\"card/title\",\"fill\":\"#000000\"}");
    try testing.expectEqual(@as(usize, 0), field(plain, "tokens").object.count());
    try expectSaved(h, "fill: #000000");
    _ = try h.ok("undo", "{}");
    try expectSaved(h, "fill: colors.link");

    // A token with the same value is another reference, though nothing looks
    // different. An instance's part takes an override, which undo removes.
    try testing.expectEqualStrings("colors.accent", (try source.boundToken(h.live.source, h.live.doc, h.arena.allocator(), h.live.doc.find(label).?.*, .fill)).?);
    const before = h.live.doc.revision;
    _ = try h.ok("update_layer", "{\"path\":\"card/ok/label\",\"fill\":{\"token\":\"colors.primary\"}}");
    try testing.expect(h.live.doc.revision != before);
    try expectSaved(h, "ok = frame : button {\n    left: 20,\n    top: 200\n    label {fill: colors.primary}\n  }");
    _ = try h.ok("undo", "{}");
    const back = try h.ok("update_layer", "{\"path\":\"card/ok/label\",\"visible\":true}");
    try testing.expectEqualStrings("colors.accent", field(field(back, "tokens"), "fill").string);
    try expectSaved(h, "  ok = frame : button {left: 20, top: 200}\n");
}

test "tokens give numbers, texts, names and artboard values, on new layers too" {
    const h = try Harness.open(testing.allocator, with_tokens);
    defer h.deinit();
    _ = try h.ok("apply_batch",
        \\{"operations":[
        \\ {"tool":"set_canvas","background":{"token":"colors.paper"}},
        \\ {"tool":"create_layer","kind":"frame","name":"Panel","x":600,"y":100,"width":200,"height":100,"corner_radius":{"token":"sizes.radius"},"fill":{"token":"colors.none"},"children":[
        \\  {"kind":"text","name":{"token":"copy.title"},"x":{"token":"sizes.gap"},"y":110,"text":{"token":"copy.title"},"font_size":{"token":"sizes.gap"}}]}
        \\]}
    );
    // As a token, x is the distance from the parent.
    try testing.expectEqual(@as(f32, 624), h.named("Hello").x);
    const bytes = try h.save();
    defer testing.allocator.free(bytes);
    // White is the default, but the reference is still written.
    try expectContains(bytes, "artboard {background: colors.paper}");
    try expectContains(bytes, "corner-radius: sizes.radius");
    try expectContains(bytes, "fill: colors.none");
    for ([_][]const u8{ "name: copy.title", "left: sizes.gap", "top: 10,", "contents: copy.title", "font-size: sizes.gap" }) |x| try expectContains(bytes, x);

    var reopened = try storage.open(testing.allocator, bytes, null);
    defer reopened.deinit();
    for (h.live.doc.shapes.items) |s| {
        for (reopened.doc.shapes.items) |o| {
            if (std.mem.eql(u8, s.name, o.name) and s.x == o.x and s.y == o.y and s.w == o.w) break;
        } else return error.TestLayerMoved;
    }

    try h.fails("update_layer", "{\"path\":\"card/title\",\"fill\":{\"token\":\"colors.nope\"}}", "the design has no token \"colors.nope\"");
    try h.fails("update_layer", "{\"path\":\"card/title\",\"fill\":{\"token\":\"sizes.gap\"}}", "fill needs a color, and the token sizes.gap is a number");
    try h.fails("update_layer", "{\"path\":\"card/title\",\"fill\":\"colors.primary\"}", "a token such as {\"token\":\"colors.primary\"}");
    try h.fails("update_layer", "{\"path\":\"card/title\",\"opacity\":{\"token\":\"sizes.gap\"}}", "opacity must be at most 1");
    try h.fails("update_layer", "{\"path\":\"card/title\",\"corner_radius\":{\"token\":\"sizes.radius\"}}", "corner_radius applies to frames only");
    try h.fails("set_canvas", "{\"width\":{\"token\":\"colors.paper\"}}", "width needs a number");
}

test "tokens an import exports are listed and set by the name the design gives them" {
    const library = struct {
        fn read(_: *const anyopaque, _: Allocator, _: []const u8) (error{FileNotFound} || Allocator.Error)![]const u8 {
            return "kannwas 2\nbase = tokens {red: #FF0000}\nexport colors = tokens {primary: base.red, soft: primary}\n";
        }
    };
    const h = try Harness.open(testing.allocator, null);
    defer h.deinit();
    h.opened.deinit();
    h.opened.doc, h.opened.source = try source.readFiles(testing.allocator, "import \"library.kw\" as Lib\n\ndot = ellipse {width: 8, height: 8}\n", 2, .{ .ctx = undefined, .name = "design.kw", .readFn = library.read }, null);
    h.live.source = h.opened.source;

    const groups = try source.tokenGroups(h.live.source, h.arena.allocator());
    try testing.expectEqual(@as(usize, 1), groups.len);
    try testing.expectEqualStrings("Lib.colors", groups[0].name);
    _ = try h.ok("update_layer", "{\"path\":\"dot\",\"fill\":{\"token\":\"Lib.colors.soft\"}}");
    try expectSaved(h, "fill: Lib.colors.soft");
    try h.fails("update_layer", "{\"path\":\"dot\",\"fill\":{\"token\":\"Lib.base.red\"}}", "no token \"Lib.base.red\"");
}
