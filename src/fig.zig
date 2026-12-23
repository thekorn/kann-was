//! Decoder for Figma `.fig` files, the binary Figma writes for "Save local
//! copy". It reads the file into a list of nodes with their raw properties;
//! `fig_import.zig` maps those to an editable design.
//!
//! Format (undocumented by Figma; checked against real exports):
//! - The file is a zip holding `canvas.fig`, `meta.json`, `thumbnail.png`
//!   and `images/<sha1 hex>`. Older exports, and `canvas.fig` itself, are a
//!   bare canvas, which `decode` also accepts.
//! - A canvas starts with an 8-byte magic (`fig-kiwi` for designs,
//!   `fig-jam.` for FigJam), a little-endian u32 format version, then chunks
//!   of a little-endian u32 length and that many bytes.
//! - Chunk 0 is a Kiwi binary schema (https://github.com/evanw/kiwi) and
//!   chunk 1 one or more `Message` values encoded with it. Each chunk is raw
//!   deflate, or Zstandard in exports since about version 70. Since every
//!   file carries its own schema, fields are read by name and Figma's
//!   additions to the schema need no change here.
//! - `Message.nodeChanges` is a flat list of nodes. Each names its parent's
//!   GUID and a position string; children sort by that string bytewise.
//!
//! Untrusted input is bounded by `Limits`: input size, decompressed chunk
//! size, total memory (all allocations go through a budget), node count and
//! nesting depth. Every failure is a `DecodeError`, never a crash.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Reader = std.Io.Reader;
const flate = std.compress.flate;
const zstd = std.compress.zstd;

pub const Limits = struct {
    /// Size of the file passed to `decode`.
    max_input_bytes: usize = 256 << 20,
    /// Size of each decompressed zip entry and canvas chunk.
    max_chunk_bytes: usize = 256 << 20,
    /// All memory `decode` allocates, including what the `File` keeps.
    max_memory_bytes: usize = 1 << 30,
    max_nodes: usize = 1_000_000,
    /// Nesting of decoded values and of the node tree.
    max_depth: u32 = 128,
};

pub const DecodeError = error{
    NotFigFile,
    UnsupportedVersion,
    UnsupportedCompression,
    Truncated,
    Malformed,
    LimitExceeded,
    OutOfMemory,
};

/// A sentence for the user about why a file could not be opened.
pub fn errorMessage(err: DecodeError) []const u8 {
    return switch (err) {
        error.NotFigFile => "This is not a Figma file. Save one from Figma with File > Save local copy.",
        error.UnsupportedVersion => "This Figma file uses a format this version of the importer doesn't know.",
        error.UnsupportedCompression => "This Figma file is packed in a way the importer doesn't support.",
        error.Truncated => "This Figma file is incomplete; it may not have finished downloading or copying.",
        error.Malformed => "This Figma file is damaged and can't be read.",
        error.LimitExceeded => "This Figma file is too large or too deeply nested to import.",
        error.OutOfMemory => "There isn't enough memory to import this Figma file.",
    };
}

pub const Kind = enum { design, figjam, other };

/// A node's ID, unique within a file.
pub const Guid = struct {
    session_id: u32,
    local_id: u32,

    pub fn order(a: Guid, b: Guid) std.math.Order {
        const ord = std.math.order(a.session_id, b.session_id);
        return if (ord != .eq) ord else std.math.order(a.local_id, b.local_id);
    }
};

/// The GUID in a raw `{sessionID, localID}` value, as in `guid`,
/// `parentIndex.guid`, `symbolData.symbolID` and `guidPath.guids`.
pub fn guidOf(v: Value) ?Guid {
    const session = (v.get("sessionID") orelse return null).asUint() orelse return null;
    const local = (v.get("localID") orelse return null).asUint() orelse return null;
    return .{
        .session_id = std.math.cast(u32, session) orelse return null,
        .local_id = std.math.cast(u32, local) orelse return null,
    };
}

/// A decoded Kiwi value. Strings and bytes point into the `File`.
pub const Value = union(enum) {
    null,
    bool: bool,
    int: i64,
    uint: u64,
    float: f64,
    string: []const u8,
    bytes: []const u8,
    /// An enum value by its schema name, such as "GRADIENT_LINEAR".
    enum_name: []const u8,
    array: []const Value,
    object: Object,

    /// The field `name` of an object; null for absent fields and non-objects.
    pub fn get(v: Value, name: []const u8) ?Value {
        return switch (v) {
            .object => |o| o.get(name),
            else => null,
        };
    }

    pub fn asFloat(v: Value) ?f64 {
        return switch (v) {
            .float => |f| f,
            .int => |i| @floatFromInt(i),
            .uint => |u| @floatFromInt(u),
            else => null,
        };
    }

    pub fn asUint(v: Value) ?u64 {
        return switch (v) {
            .uint => |u| u,
            .int => |i| std.math.cast(u64, i),
            else => null,
        };
    }

    pub fn asBool(v: Value) ?bool {
        return switch (v) {
            .bool => |b| b,
            else => null,
        };
    }

    /// The text of a string or the name of an enum value.
    pub fn asString(v: Value) ?[]const u8 {
        return switch (v) {
            .string, .enum_name => |s| s,
            else => null,
        };
    }

    pub fn asArray(v: Value) []const Value {
        return switch (v) {
            .array => |a| a,
            else => &.{},
        };
    }
};

/// A decoded Kiwi struct or message, with only the fields the file sets.
pub const Object = struct {
    type_name: []const u8,
    fields: []const Field,

    pub fn get(o: Object, name: []const u8) ?Value {
        for (o.fields) |f| {
            if (std.mem.eql(u8, f.name, name)) return f.value;
        }
        return null;
    }
};

pub const Field = struct { name: []const u8, value: Value };

pub const Vec2 = struct { x: f32, y: f32 };

/// A 2×3 affine matrix: x' = m00·x + m01·y + m02, y' = m10·x + m11·y + m12.
pub const Transform = struct { m00: f32, m01: f32, m02: f32, m10: f32, m11: f32, m12: f32 };

pub const Node = struct {
    guid: Guid,
    parent: ?Guid,
    /// Sort key among siblings, compared bytewise.
    position: []const u8,
    /// Figma's node type, such as "DOCUMENT", "CANVAS", "FRAME", "TEXT",
    /// "SYMBOL" (a component) or "INSTANCE"; empty when the file omits it.
    type: []const u8,
    name: []const u8,
    visible: bool,
    opacity: f32,
    size: ?Vec2,
    /// Relative to the parent.
    transform: ?Transform,
    /// The whole decoded `NodeChange`, with Figma's field names.
    fields: Value,
};

pub const Image = struct {
    /// The file name under `images/`: the lowercase hex SHA-1 that paints
    /// reference in `image.hash`.
    hash_hex: []const u8,
    bytes: []const u8,
};

pub const File = struct {
    budget: *Budget,
    arena: std.heap.ArenaAllocator,
    kind: Kind,
    version: u32,
    /// The first decoded `Message`, for fields such as `blobs`.
    message: Value,
    /// In file order, without removed nodes.
    nodes: []const Node,
    images: []const Image,
    meta_json: ?[]const u8,
    root_index: ?usize,
    child_map: std.AutoHashMapUnmanaged(Guid, []const *const Node),

    pub fn deinit(self: *File) void {
        const gpa = self.budget.child;
        self.arena.deinit();
        gpa.destroy(self.budget);
        self.* = undefined;
    }

    /// The DOCUMENT node, whose children are the pages (CANVAS nodes).
    pub fn root(self: *const File) ?*const Node {
        return if (self.root_index) |i| &self.nodes[i] else null;
    }

    /// The children of `node` in Figma's order, bottom of the stack first.
    /// Walking down from `root` always ends: decode rejects duplicate GUIDs
    /// and trees deeper than `Limits.max_depth`.
    pub fn children(self: *const File, node: *const Node) []const *const Node {
        return self.child_map.get(node.guid) orelse &.{};
    }

    /// The image a paint's `image.hash` bytes refer to.
    pub fn imageByHash(self: *const File, hash: []const u8) ?[]const u8 {
        if (hash.len > 64) return null;
        var buf: [128]u8 = undefined;
        const hex = std.mem.print(&buf, "{x}", .{hash}) catch return null;
        for (self.images) |img| {
            if (std.ascii.eqlIgnoreCase(img.hash_hex, hex)) return img.bytes;
        }
        return null;
    }
};

/// Decodes a `.fig` file: a Figma zip export or a bare canvas. The result
/// does not reference `bytes`.
pub fn decode(gpa: Allocator, bytes: []const u8, limits: Limits) DecodeError!File {
    if (bytes.len > limits.max_input_bytes) return error.LimitExceeded;
    const budget = try gpa.create(Budget);
    budget.* = .{ .child = gpa, .limit = limits.max_memory_bytes };
    var arena: std.heap.ArenaAllocator = .init(budget.allocator());
    var file = decodeInto(arena.allocator(), bytes, limits) catch |err| {
        arena.deinit();
        gpa.destroy(budget);
        return if (err == error.OutOfMemory and budget.exceeded) error.LimitExceeded else err;
    };
    file.budget = budget;
    file.arena = arena;
    return file;
}

fn decodeInto(arena: Allocator, bytes: []const u8, limits: Limits) DecodeError!File {
    var canvas = bytes;
    var images: []const Image = &.{};
    var meta_json: ?[]const u8 = null;
    if (std.mem.startsWith(u8, bytes, "PK\x03\x04") or std.mem.startsWith(u8, bytes, "PK\x05\x06")) {
        const zip = try readZip(arena, bytes, limits);
        canvas = zip.canvas;
        images = zip.images;
        meta_json = zip.meta_json;
    }

    if (canvas.len < 12) {
        return if (canvas.len >= 4 and std.mem.startsWith(u8, canvas, "fig-")) error.Truncated else error.NotFigFile;
    }
    if (!std.mem.startsWith(u8, canvas, "fig-")) return error.NotFigFile;
    const magic = canvas[0..8];
    const kind: Kind = if (std.mem.eql(u8, magic, "fig-kiwi"))
        .design
    else if (std.mem.eql(u8, magic, "fig-jam."))
        .figjam
    else
        .other;
    const version = std.mem.readInt(u32, canvas[8..12], .little);

    var chunks: [2][]const u8 = undefined;
    var count: usize = 0;
    var pos: usize = 12;
    while (pos < canvas.len) {
        if (canvas.len - pos < 4) return error.Truncated;
        const len = std.mem.readInt(u32, canvas[pos..][0..4], .little);
        pos += 4;
        if (len > canvas.len - pos) return error.Truncated;
        if (count < chunks.len) chunks[count] = canvas[pos..][0..len];
        count += 1;
        pos += len;
    }
    if (count < 2) return error.Truncated;

    const schema_bytes = try decompress(arena, chunks[0], limits.max_chunk_bytes);
    const schema = try Schema.parse(arena, schema_bytes);
    const message_def = schema.find("Message", .message) orelse return error.UnsupportedVersion;

    const data = try decompress(arena, chunks[1], limits.max_chunk_bytes);
    var dec: Decoder = .{ .buf = data, .schema = &schema, .arena = arena, .depth_left = limits.max_depth };
    defer dec.scratch.deinit(arena);
    var messages: std.ArrayList(Value) = .empty;
    var node_count: usize = 0;
    while (true) {
        const msg = try dec.definition(message_def);
        node_count += at(msg, "nodeChanges").asArray().len;
        if (node_count > limits.max_nodes) return error.LimitExceeded;
        try messages.append(arena, msg);
        if (dec.pos == dec.buf.len) break;
    }
    if (messages.items[0].get("nodeChanges") == null) return error.UnsupportedVersion;

    var file: File = .{
        .budget = undefined,
        .arena = undefined,
        .kind = kind,
        .version = version,
        .message = messages.items[0],
        .nodes = &.{},
        .images = images,
        .meta_json = meta_json,
        .root_index = null,
        .child_map = .empty,
    };
    try buildTree(arena, &file, messages.items, node_count, limits.max_depth);
    return file;
}

fn buildTree(arena: Allocator, file: *File, messages: []const Value, count: usize, max_depth: u32) DecodeError!void {
    const nodes = try arena.alloc(Node, count);
    var n: usize = 0;
    for (messages) |msg| {
        for (at(msg, "nodeChanges").asArray()) |nc| {
            if (nc.get("phase")) |phase| {
                if (std.mem.eql(u8, phase.asString() orelse "", "REMOVED")) continue;
            }
            nodes[n] = try nodeOf(nc);
            n += 1;
        }
    }
    file.nodes = nodes[0..n];

    var by_guid: std.AutoHashMapUnmanaged(Guid, void) = .empty;
    try by_guid.ensureTotalCapacity(arena, @intCast(n));
    const linked = try arena.alloc(*const Node, n);
    var linked_len: usize = 0;
    for (file.nodes, 0..) |*node, i| {
        if (by_guid.getOrPutAssumeCapacity(node.guid).found_existing) return error.Malformed;
        if (node.parent) |p| {
            if (p.session_id != node.guid.session_id or p.local_id != node.guid.local_id) {
                linked[linked_len] = node;
                linked_len += 1;
            }
        } else if (file.root_index == null or
            !std.mem.eql(u8, file.nodes[file.root_index.?].type, "DOCUMENT"))
        {
            file.root_index = i;
        }
    }

    const sorted = linked[0..linked_len];
    std.mem.sort(*const Node, sorted, {}, siblingLessThan);
    var start: usize = 0;
    while (start < sorted.len) {
        const parent = sorted[start].parent.?;
        var end = start + 1;
        while (end < sorted.len and std.meta.eql(sorted[end].parent.?, parent)) end += 1;
        try file.child_map.put(arena, parent, sorted[start..end]);
        start = end;
    }

    // Unique GUIDs and no self-parents make the tree below the root acyclic;
    // bound its depth so recursive walks stay within the stack.
    const root = file.root() orelse return;
    const Entry = struct { node: *const Node, depth: u32 };
    var stack: std.ArrayList(Entry) = .empty;
    try stack.append(arena, .{ .node = root, .depth = 0 });
    while (stack.pop()) |e| {
        if (e.depth > max_depth) return error.LimitExceeded;
        for (file.children(e.node)) |child| try stack.append(arena, .{ .node = child, .depth = e.depth + 1 });
    }
}

fn siblingLessThan(_: void, a: *const Node, b: *const Node) bool {
    const by_parent = a.parent.?.order(b.parent.?);
    if (by_parent != .eq) return by_parent == .lt;
    return switch (std.mem.order(u8, a.position, b.position)) {
        .lt => true,
        .gt => false,
        .eq => a.guid.order(b.guid) == .lt,
    };
}

fn nodeOf(nc: Value) DecodeError!Node {
    const guid = guidOf(nc.get("guid") orelse return error.Malformed) orelse return error.Malformed;
    const parent_index = nc.get("parentIndex");
    return .{
        .guid = guid,
        .parent = if (parent_index) |p| guidOf(p.get("guid") orelse return error.Malformed) orelse return error.Malformed else null,
        .position = if (parent_index) |p| at(p, "position").asString() orelse "" else "",
        .type = at(nc, "type").asString() orelse "",
        .name = at(nc, "name").asString() orelse "",
        .visible = at(nc, "visible").asBool() orelse true,
        .opacity = floatField(nc, "opacity") orelse 1,
        .size = if (nc.get("size")) |s| .{
            .x = floatField(s, "x") orelse 0,
            .y = floatField(s, "y") orelse 0,
        } else null,
        .transform = if (nc.get("transform")) |t| .{
            .m00 = floatField(t, "m00") orelse 1,
            .m01 = floatField(t, "m01") orelse 0,
            .m02 = floatField(t, "m02") orelse 0,
            .m10 = floatField(t, "m10") orelse 0,
            .m11 = floatField(t, "m11") orelse 1,
            .m12 = floatField(t, "m12") orelse 0,
        } else null,
        .fields = nc,
    };
}

fn at(v: Value, name: []const u8) Value {
    return v.get(name) orelse .null;
}

fn floatField(v: Value, name: []const u8) ?f32 {
    const f = (v.get(name) orelse return null).asFloat() orelse return null;
    return @floatCast(f);
}

/// Counts every allocation against `limit`. `exceeded` tells an
/// OutOfMemory caused by the limit from a real one.
const Budget = struct {
    child: Allocator,
    limit: usize,
    used: usize = 0,
    exceeded: bool = false,

    fn allocator(self: *Budget) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    fn reserve(self: *Budget, len: usize) bool {
        if (len > self.limit - self.used) {
            self.exceeded = true;
            return false;
        }
        self.used += len;
        return true;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Budget = @ptrCast(@alignCast(ctx));
        if (!self.reserve(len)) return null;
        return self.child.rawAlloc(len, alignment, ret_addr) orelse {
            self.used -= len;
            return null;
        };
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *Budget = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len and !self.reserve(new_len - memory.len)) return false;
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) {
            if (new_len > memory.len) self.used -= new_len - memory.len;
            return false;
        }
        if (new_len < memory.len) self.used -= memory.len - new_len;
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *Budget = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len and !self.reserve(new_len - memory.len)) return null;
        const p = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse {
            if (new_len > memory.len) self.used -= new_len - memory.len;
            return null;
        };
        if (new_len < memory.len) self.used -= memory.len - new_len;
        return p;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *Budget = @ptrCast(@alignCast(ctx));
        self.used -= memory.len;
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

const Zip = struct {
    canvas: []const u8,
    meta_json: ?[]const u8,
    images: []const Image,
};

/// Reads the entries of a Figma zip export from its central directory.
fn readZip(arena: Allocator, bytes: []const u8, limits: Limits) DecodeError!Zip {
    const end_record_len = 22;
    if (bytes.len < end_record_len) return error.Truncated;
    const search_from = bytes.len -| (end_record_len + 0xffff);
    const end_record = search_from + (std.mem.findLast(u8, bytes[search_from..], "PK\x05\x06") orelse return error.Truncated);
    if (bytes.len - end_record < end_record_len) return error.Truncated;
    const entry_count = std.mem.readInt(u16, bytes[end_record + 10 ..][0..2], .little);
    const dir_size = std.mem.readInt(u32, bytes[end_record + 12 ..][0..4], .little);
    const dir_offset = std.mem.readInt(u32, bytes[end_record + 16 ..][0..4], .little);
    if (dir_offset == 0xffff_ffff or entry_count == 0xffff) return error.UnsupportedCompression; // zip64
    if (dir_offset > end_record or dir_size > end_record - dir_offset) return error.Truncated;

    var zip: Zip = .{ .canvas = &.{}, .meta_json = null, .images = &.{} };
    var found_canvas = false;
    var images: std.ArrayList(Image) = .empty;
    var pos: usize = dir_offset;
    for (0..entry_count) |_| {
        if (end_record - pos < 46) return error.Truncated;
        const h = bytes[pos..][0..46];
        if (!std.mem.eql(u8, h[0..4], "PK\x01\x02")) return error.Malformed;
        const flags = std.mem.readInt(u16, h[8..10], .little);
        const method = std.mem.readInt(u16, h[10..12], .little);
        const crc = std.mem.readInt(u32, h[16..20], .little);
        const packed_len = std.mem.readInt(u32, h[20..24], .little);
        const len = std.mem.readInt(u32, h[24..28], .little);
        const name_len = std.mem.readInt(u16, h[28..30], .little);
        const extra_len = std.mem.readInt(u16, h[30..32], .little);
        const comment_len = std.mem.readInt(u16, h[32..34], .little);
        const local = std.mem.readInt(u32, h[42..46], .little);
        const entry_end = pos + 46 + @as(usize, name_len) + extra_len + comment_len;
        if (entry_end > end_record) return error.Truncated;
        const name = bytes[pos + 46 ..][0..name_len];
        pos = entry_end;

        const is_canvas = std.mem.eql(u8, name, "canvas.fig");
        const is_meta = std.mem.eql(u8, name, "meta.json");
        const is_image = std.mem.startsWith(u8, name, "images/") and name.len > "images/".len;
        if (!is_canvas and !is_meta and !is_image) continue;
        if (flags & 1 != 0) return error.UnsupportedCompression; // encrypted
        if (packed_len == 0xffff_ffff or len == 0xffff_ffff or local == 0xffff_ffff) return error.UnsupportedCompression;
        if (len > limits.max_chunk_bytes) return error.LimitExceeded;

        if (local > bytes.len or bytes.len - local < 30) return error.Truncated;
        const lh = bytes[local..][0..30];
        if (!std.mem.eql(u8, lh[0..4], "PK\x03\x04")) return error.Malformed;
        const data_start = @as(usize, local) + 30 + std.mem.readInt(u16, lh[26..28], .little) + std.mem.readInt(u16, lh[28..30], .little);
        if (data_start > bytes.len or bytes.len - data_start < packed_len) return error.Truncated;
        const raw = bytes[data_start..][0..packed_len];

        const contents: []const u8 = switch (method) {
            0 => if (packed_len != len) return error.Malformed else if (is_canvas) raw else try arena.dupe(u8, raw),
            8 => try inflate(arena, raw, len),
            else => return error.UnsupportedCompression,
        };
        if (std.hash.Crc32.hash(contents) != crc) return error.Malformed;

        if (is_canvas) {
            zip.canvas = contents;
            found_canvas = true;
        } else if (is_meta) {
            zip.meta_json = contents;
        } else {
            try images.append(arena, .{ .hash_hex = try arena.dupe(u8, name["images/".len..]), .bytes = contents });
        }
    }
    if (!found_canvas) return error.NotFigFile;
    zip.images = images.items;
    return zip;
}

/// Inflates a zip entry, which must come to exactly `len` bytes.
fn inflate(arena: Allocator, raw: []const u8, len: usize) DecodeError![]const u8 {
    const out = try arena.alloc(u8, len);
    var in: Reader = .fixed(raw);
    var d: flate.Decompress = .init(&in, .raw, &.{});
    var w: std.Io.Writer = .fixed(out);
    const n = d.reader.streamRemaining(&w) catch |err| return switch (err) {
        error.WriteFailed => error.Malformed, // longer than its header says
        error.ReadFailed => flateError(d.err),
    };
    if (n != len) return error.Malformed;
    return out;
}

fn flateError(err: ?flate.Decompress.Error) DecodeError {
    const e = err orelse return error.Malformed;
    return if (e == error.EndOfStream) error.Truncated else error.Malformed;
}

fn isZstd(chunk: []const u8) bool {
    return std.mem.startsWith(u8, chunk, "\x28\xb5\x2f\xfd");
}

/// Decompresses a canvas chunk: Zstandard when it starts with the zstd
/// magic, raw deflate otherwise.
fn decompress(arena: Allocator, chunk: []const u8, max_len: usize) DecodeError![]const u8 {
    var in: Reader = .fixed(chunk);
    var out: std.Io.Writer.Allocating = .init(arena);
    if (isZstd(chunk)) {
        // Size the window from the frame header, so the output buffer
        // starts no larger than the frame needs.
        var header_reader: Reader = .fixed(chunk[4..]);
        const header = zstd.Decompress.Frame.Zstandard.Header.decode(&header_reader) catch |err| return switch (err) {
            error.EndOfStream => error.Truncated,
            else => error.Malformed,
        };
        const window = header.windowSize() orelse header.content_size orelse return error.Malformed;
        if (window > max_len) return error.LimitExceeded;
        const window_len = std.math.cast(u32, @max(window, 1)) orelse return error.LimitExceeded;
        var d: zstd.Decompress = .init(&in, &.{}, .{ .window_len = window_len });
        while (true) {
            _ = d.reader.stream(&out.writer, .unlimited) catch |err| switch (err) {
                error.EndOfStream => break,
                error.WriteFailed => return error.OutOfMemory,
                error.ReadFailed => return switch (d.err orelse error.MalformedFrame) {
                    error.EndOfStream => error.Truncated,
                    error.DictionaryIdFlagUnsupported => error.UnsupportedCompression,
                    else => error.Malformed,
                },
            };
            if (out.writer.end > max_len) return error.LimitExceeded;
        }
    } else {
        var d: flate.Decompress = .init(&in, .raw, &.{});
        while (true) {
            _ = d.reader.stream(&out.writer, .limited(max_len + 1 - out.writer.end)) catch |err| switch (err) {
                error.EndOfStream => break,
                error.WriteFailed => return error.OutOfMemory,
                error.ReadFailed => return flateError(d.err),
            };
            if (out.writer.end > max_len) return error.LimitExceeded;
        }
    }
    return out.written();
}

const Builtin = enum(u8) { bool, byte, int, uint, float, string, int64, uint64 };

const FieldType = union(enum) {
    builtin: Builtin,
    /// Index into `Schema.definitions`.
    definition: u32,
};

const SchemaField = struct {
    name: []const u8,
    type: FieldType,
    is_array: bool,
    value: u32,
};

const DefinitionKind = enum(u8) { enumeration = 0, structure = 1, message = 2 };

const Definition = struct {
    name: []const u8,
    kind: DefinitionKind,
    fields: []const SchemaField,
    /// For enums and messages: the index in `fields` of each field value,
    /// or `none`.
    by_value: []const u16,

    const none = std.math.maxInt(u16);
};

/// A Kiwi binary schema: definitions, each with a name, a kind and fields.
const Schema = struct {
    definitions: []const Definition,

    /// Values above this are rejected, which bounds `by_value` tables.
    const max_field_value = 1 << 16;

    fn parse(arena: Allocator, bytes: []const u8) DecodeError!Schema {
        var dec: Decoder = .{ .buf = bytes, .schema = undefined, .arena = arena, .depth_left = 0 };
        const count = try dec.varUint();
        if (count > bytes.len) return error.Truncated;
        const defs = try arena.alloc(Definition, count);
        for (defs) |*def| {
            def.name = try dec.string();
            def.kind = std.enums.fromInt(DefinitionKind, try dec.byte()) orelse return error.Malformed;
            const field_count = try dec.varUint();
            if (field_count > dec.buf.len - dec.pos) return error.Truncated;
            if (field_count >= Definition.none) return error.Malformed;
            const fields = try arena.alloc(SchemaField, field_count);
            var max_value: u32 = 0;
            for (fields) |*f| {
                f.name = try dec.string();
                const type_id: i32 = @bitCast(zigzag(try dec.varUint()));
                // Enum members carry a type code that means nothing.
                f.type = if (def.kind == .enumeration)
                    .{ .builtin = .uint }
                else if (type_id < 0)
                    .{ .builtin = std.enums.fromInt(Builtin, ~type_id) orelse return error.Malformed }
                else
                    .{ .definition = @intCast(type_id) };
                f.is_array = try dec.byte() & 1 != 0;
                f.value = try dec.varUint();
                if (f.value > max_field_value) return error.Malformed;
                max_value = @max(max_value, f.value);
            }
            def.fields = fields;
            def.by_value = &.{};
            if (def.kind != .structure and field_count > 0) {
                const table = try arena.alloc(u16, max_value + 1);
                @memset(table, Definition.none);
                for (fields, 0..) |f, i| table[f.value] = @intCast(i);
                def.by_value = table;
            }
        }
        if (dec.pos != bytes.len) return error.Malformed;
        for (defs) |def| {
            for (def.fields) |f| switch (f.type) {
                .builtin => {},
                .definition => |i| if (i >= defs.len) return error.Malformed,
            };
        }
        return .{ .definitions = defs };
    }

    fn find(schema: *const Schema, name: []const u8, kind: DefinitionKind) ?u32 {
        for (schema.definitions, 0..) |def, i| {
            if (def.kind == kind and std.mem.eql(u8, def.name, name)) return @intCast(i);
        }
        return null;
    }
};

/// Kiwi's signed varints: zigzag encoding of the unsigned varint.
fn zigzag(u: u32) u32 {
    return if (u & 1 != 0) ~(u >> 1) else u >> 1;
}

fn zigzag64(u: u64) i64 {
    return @bitCast(if (u & 1 != 0) ~(u >> 1) else u >> 1);
}

/// Reads Kiwi values from `buf`. Strings and byte arrays are slices of
/// `buf`, so it must live as long as the values.
const Decoder = struct {
    buf: []const u8,
    pos: usize = 0,
    schema: *const Schema,
    arena: Allocator,
    depth_left: u32,
    /// Fields of the messages being decoded, innermost last.
    scratch: std.ArrayList(Field) = .empty,

    fn byte(d: *Decoder) DecodeError!u8 {
        if (d.pos >= d.buf.len) return error.Truncated;
        d.pos += 1;
        return d.buf[d.pos - 1];
    }

    /// Like kiwi's readVarUint: at most five bytes, truncated to 32 bits.
    fn varUint(d: *Decoder) DecodeError!u32 {
        var value: u64 = 0;
        var shift: u6 = 0;
        while (true) {
            const b = try d.byte();
            value |= @as(u64, b & 0x7f) << shift;
            shift += 7;
            if (b & 0x80 == 0 or shift >= 35) break;
        }
        return @truncate(value);
    }

    /// Like kiwi's readVarUint64: the ninth byte carries all eight bits.
    fn varUint64(d: *Decoder) DecodeError!u64 {
        var value: u64 = 0;
        var shift: u6 = 0;
        while (true) {
            const b = try d.byte();
            if (b & 0x80 == 0 or shift >= 56) {
                value |= @as(u64, b) << shift;
                return value;
            }
            value |= @as(u64, b & 0x7f) << shift;
            shift += 7;
        }
    }

    /// Kiwi floats: zero is one 0 byte; otherwise four bytes holding the
    /// IEEE bits rotated so the exponent comes first.
    fn varFloat(d: *Decoder) DecodeError!f32 {
        if (d.pos >= d.buf.len) return error.Truncated;
        if (d.buf[d.pos] == 0) {
            d.pos += 1;
            return 0;
        }
        if (d.buf.len - d.pos < 4) return error.Truncated;
        const bits = std.mem.readInt(u32, d.buf[d.pos..][0..4], .little);
        d.pos += 4;
        return @bitCast(std.math.rotl(u32, bits, 23));
    }

    /// A null-terminated UTF-8 string.
    fn string(d: *Decoder) DecodeError![]const u8 {
        const len = std.mem.findScalar(u8, d.buf[d.pos..], 0) orelse return error.Truncated;
        const s = d.buf[d.pos..][0..len];
        d.pos += len + 1;
        if (!std.unicode.utf8ValidateSlice(s)) return error.Malformed;
        return s;
    }

    fn field(d: *Decoder, f: SchemaField) DecodeError!Value {
        if (!f.is_array) return d.single(f.type);
        const len = try d.varUint();
        const remaining = d.buf.len - d.pos;
        switch (f.type) {
            .builtin => |b| if (b == .byte) {
                if (len > remaining) return error.Truncated;
                d.pos += len;
                return .{ .bytes = d.buf[d.pos - len .. d.pos] };
            },
            .definition => {},
        }
        // Every element takes at least a byte, except structs, whose
        // allocation the memory budget bounds.
        const may_be_empty = switch (f.type) {
            .builtin => false,
            .definition => |i| d.schema.definitions[i].kind == .structure,
        };
        if (!may_be_empty and len > remaining) return error.Truncated;
        const items = try d.arena.alloc(Value, len);
        for (items) |*item| item.* = try d.single(f.type);
        return .{ .array = items };
    }

    fn single(d: *Decoder, t: FieldType) DecodeError!Value {
        return switch (t) {
            .builtin => |b| switch (b) {
                .bool => .{ .bool = try d.byte() != 0 },
                .byte => .{ .uint = try d.byte() },
                .int => .{ .int = @as(i32, @bitCast(zigzag(try d.varUint()))) },
                .uint => .{ .uint = try d.varUint() },
                .float => .{ .float = try d.varFloat() },
                .string => .{ .string = try d.string() },
                .int64 => .{ .int = zigzag64(try d.varUint64()) },
                .uint64 => .{ .uint = try d.varUint64() },
            },
            .definition => |i| d.definition(i),
        };
    }

    fn definition(d: *Decoder, index: u32) DecodeError!Value {
        const def = &d.schema.definitions[index];
        switch (def.kind) {
            .enumeration => {
                const v = try d.varUint();
                if (v >= def.by_value.len or def.by_value[v] == Definition.none) return error.Malformed;
                return .{ .enum_name = def.fields[def.by_value[v]].name };
            },
            .structure => {
                if (d.depth_left == 0) return error.LimitExceeded;
                d.depth_left -= 1;
                defer d.depth_left += 1;
                const fields = try d.arena.alloc(Field, def.fields.len);
                for (fields, def.fields) |*out, f| out.* = .{ .name = f.name, .value = try d.field(f) };
                return .{ .object = .{ .type_name = def.name, .fields = fields } };
            },
            .message => {
                if (d.depth_left == 0) return error.LimitExceeded;
                d.depth_left -= 1;
                defer d.depth_left += 1;
                const start = d.scratch.items.len;
                defer d.scratch.shrinkRetainingCapacity(start);
                while (true) {
                    const v = try d.varUint();
                    if (v == 0) break;
                    if (v >= def.by_value.len or def.by_value[v] == Definition.none) return error.Malformed;
                    const f = def.fields[def.by_value[v]];
                    const value = try d.field(f);
                    try d.scratch.append(d.arena, .{ .name = f.name, .value = value });
                }
                const fields = try d.arena.dupe(Field, d.scratch.items[start..]);
                return .{ .object = .{ .type_name = def.name, .fields = fields } };
            },
        }
    }
};

// Tests. Expected values for the real exports come from decoding them with
// the reference JavaScript kiwi-schema, fzstd and fflate packages.

const testing = std.testing;
const structure_fig = @embedFile("testdata/fig/structure.fig");
const instances_fig = @embedFile("testdata/fig/prototyping_swaps_and_instances.fig");

fn findNode(file: *const File, session_id: u32, local_id: u32) !*const Node {
    for (file.nodes) |*n| {
        if (n.guid.session_id == session_id and n.guid.local_id == local_id) return n;
    }
    return error.TestExpectedNode;
}

fn expectChildren(file: *const File, parent: *const Node, expected: []const [2]u32) !void {
    const kids = file.children(parent);
    try testing.expectEqual(expected.len, kids.len);
    for (kids, expected) |kid, e| try testing.expectEqual(Guid{ .session_id = e[0], .local_id = e[1] }, kid.guid);
}

test "decodes a deflate export with pages, an instance override and image fills" {
    var file = try decode(testing.allocator, structure_fig, .{});
    defer file.deinit();
    try testing.expectEqual(Kind.design, file.kind);
    try testing.expectEqual(48, file.version);
    try testing.expectEqual(26, file.nodes.len);
    try testing.expectEqual(3, file.images.len);
    try testing.expect(file.meta_json != null);

    const root = file.root().?;
    try testing.expectEqualStrings("DOCUMENT", root.type);
    const pages = file.children(root);
    try testing.expectEqual(2, pages.len);
    try testing.expectEqualStrings("Page 1", pages[0].name);
    try testing.expectEqualStrings("Internal Only Canvas", pages[1].name);
    try testing.expectEqual(true, at(pages[1].fields, "internalOnly").asBool());
    const bg = at(pages[0].fields, "backgroundColor");
    try testing.expectApproxEqAbs(0.9607843160629272, at(bg, "r").asFloat().?, 1e-7);

    // File order is 1:24, 1:25, 1:34, 1:37, 1:38, 1:45; positions !S !T !R !O !P !Q.
    const frame = try findNode(&file, 1, 4);
    try testing.expectEqualStrings("Symbols and images", frame.name);
    try expectChildren(&file, frame, &.{ .{ 1, 37 }, .{ 1, 38 }, .{ 1, 45 }, .{ 1, 34 }, .{ 1, 24 }, .{ 1, 25 } });

    const instance = try findNode(&file, 1, 38);
    try testing.expectEqualStrings("INSTANCE", instance.type);
    try testing.expectEqual(Vec2{ .x = 106, .y = 45 }, instance.size.?);
    try testing.expectEqual(56, instance.transform.?.m02);
    try testing.expectEqual(131, instance.transform.?.m12);
    const symbol_data = at(instance.fields, "symbolData");
    try testing.expectEqual(Guid{ .session_id = 1, .local_id = 37 }, guidOf(at(symbol_data, "symbolID")).?);
    const override = at(symbol_data, "symbolOverrides").asArray()[0];
    const path = at(at(override, "guidPath"), "guids").asArray();
    try testing.expectEqual(Guid{ .session_id = 1, .local_id = 42 }, guidOf(path[0]).?);
    try testing.expectEqualStrings("XYZ", at(at(override, "textData"), "characters").asString().?);

    const text = try findNode(&file, 1, 42);
    try testing.expectEqualStrings("ABC", at(at(text.fields, "textData"), "characters").asString().?);
    try testing.expectEqualStrings("LEFT", at(text.fields, "textAlignHorizontal").asString().?);

    const picture = try findNode(&file, 1, 24);
    const paint = at(picture.fields, "fillPaints").asArray()[0];
    try testing.expectEqualStrings("IMAGE", at(paint, "type").asString().?);
    const hash = at(at(paint, "image"), "hash").bytes;
    try testing.expectEqual(20, hash.len);
    try testing.expectEqual(2942, file.imageByHash(hash).?.len);
    try testing.expectEqualSlices(u8, "\x89PNG", file.imageByHash(hash).?[0..4]);
}

test "decodes a zstd export with a component, its instances and gradients" {
    var file = try decode(testing.allocator, instances_fig, .{});
    defer file.deinit();
    try testing.expectEqual(106, file.version);
    // Modern exports: raw deflate schema, Zstandard data.
    const canvas = canvasOf(instances_fig);
    try testing.expect(!isZstd(chunkOf(canvas, 0)));
    try testing.expect(isZstd(chunkOf(canvas, 1)));
    try testing.expectEqual(23, file.nodes.len);
    try testing.expectEqual(0, file.images.len);

    // File order is 14:8, 14:9, 14:63, 18:64; positions ! " !O !7.
    const card = try findNode(&file, 18, 65);
    try testing.expectEqualStrings("SYMBOL", card.type);
    try expectChildren(&file, card, &.{ .{ 14, 8 }, .{ 18, 64 }, .{ 14, 63 }, .{ 14, 9 } });

    var instances: usize = 0;
    for (file.nodes) |n| {
        if (!std.mem.eql(u8, n.type, "INSTANCE")) continue;
        instances += 1;
        try testing.expectEqual(Guid{ .session_id = 18, .local_id = 65 }, guidOf(at(at(n.fields, "symbolData"), "symbolID")).?);
    }
    try testing.expectEqual(3, instances);

    const overlay = try findNode(&file, 14, 3);
    const gradient = at(overlay.fields, "fillPaints").asArray()[0];
    try testing.expectEqualStrings("GRADIENT_LINEAR", at(gradient, "type").asString().?);
    const stop = at(gradient, "stops").asArray()[1];
    try testing.expectEqual(1, at(stop, "position").asFloat().?);
    try testing.expectApproxEqAbs(0.8807467222213745, at(at(stop, "color"), "g").asFloat().?, 1e-7);

    const button = try findNode(&file, 1, 4);
    try testing.expectEqualStrings("Button", at(at(button.fields, "textData"), "characters").asString().?);
    try testing.expectEqualStrings("Bold", at(at(button.fields, "fontName"), "style").asString().?);
    try testing.expectEqual(12, at(button.fields, "fontSize").asFloat().?);
    try testing.expectEqualStrings("PERCENT", at(at(button.fields, "lineHeight"), "units").asString().?);
}

/// The stored canvas.fig of a zip that has sizes in its local header.
fn canvasOf(zip: []const u8) []const u8 {
    const start = 30 + @as(usize, std.mem.readInt(u16, zip[26..28], .little)) + std.mem.readInt(u16, zip[28..30], .little);
    return zip[start..][0..std.mem.readInt(u32, zip[18..22], .little)];
}

fn chunkOf(canvas: []const u8, index: usize) []const u8 {
    var pos: usize = 12;
    for (0..index) |_| pos += 4 + std.mem.readInt(u32, canvas[pos..][0..4], .little);
    return canvas[pos + 4 ..][0..std.mem.readInt(u32, canvas[pos..][0..4], .little)];
}

test "decodes multi-page and component exports" {
    var pages = try decode(testing.allocator, @embedFile("testdata/fig/prototyping.fig"), .{});
    defer pages.deinit();
    try testing.expectEqual(67, pages.nodes.len);
    const page_list = pages.children(pages.root().?);
    try testing.expectEqual(3, page_list.len);
    try testing.expectEqualStrings("Scrolling", page_list[0].name);
    try testing.expectEqualStrings("Internal Only Canvas", page_list[1].name); // position "~"
    try testing.expectEqualStrings("Overlays", page_list[2].name); // position "~!"

    var components = try decode(testing.allocator, @embedFile("testdata/fig/prototyping_components.fig"), .{});
    defer components.deinit();
    try testing.expectEqual(10, components.nodes.len);
    var symbols: usize = 0;
    for (components.nodes) |n| symbols += @intFromBool(std.mem.eql(u8, n.type, "SYMBOL"));
    try testing.expectEqual(2, symbols);
}

test "decodes a bare canvas like the zip around it" {
    const canvas = canvasOf(instances_fig);
    try testing.expectEqualStrings("fig-kiwi", canvas[0..8]);
    var file = try decode(testing.allocator, canvas, .{});
    defer file.deinit();
    try testing.expectEqual(23, file.nodes.len);
    try testing.expect(file.meta_json == null);
    try testing.expectEqualStrings("Overlay positions", file.children(file.root().?)[0].name);
}

/// Builds Kiwi schemas and messages, and canvases holding them.
const TestKiwi = struct {
    bytes: std.ArrayList(u8) = .empty,

    fn deinit(k: *TestKiwi) void {
        k.bytes.deinit(testing.allocator);
    }

    fn raw(k: *TestKiwi, b: []const u8) void {
        k.bytes.appendSlice(testing.allocator, b) catch @panic("OOM");
    }

    fn uint(k: *TestKiwi, value: u64) void {
        var v = value;
        while (v >= 0x80) : (v >>= 7) k.raw(&.{@as(u8, @truncate(v)) | 0x80});
        k.raw(&.{@intCast(v)});
    }

    fn str(k: *TestKiwi, s: []const u8) void {
        k.raw(s);
        k.raw(&.{0});
    }

    /// A schema field: `type_code` is 2·i for definition i and 2·k+1 for
    /// builtin k (bool, byte, int, uint, float, string, int64, uint64).
    fn field(k: *TestKiwi, name: []const u8, type_code: u32, is_array: bool, value: u32) void {
        k.str(name);
        k.uint(type_code);
        k.raw(&.{@intFromBool(is_array)});
        k.uint(value);
    }

    /// A canvas whose chunks are `schema` and `data` in stored deflate blocks.
    fn canvas(k: *TestKiwi, schema: []const u8, data: []const u8) []const u8 {
        k.raw("fig-kiwi\x30\x00\x00\x00");
        for ([_][]const u8{ schema, data }) |chunk| {
            var len: [4]u8 = undefined;
            std.mem.writeInt(u32, &len, @intCast(chunk.len + 5), .little);
            k.raw(&len);
            const n: u16 = @intCast(chunk.len);
            k.raw(&.{ 1, @truncate(n), @intCast(n >> 8), @truncate(~n), @intCast(~n >> 8) });
            k.raw(chunk);
        }
        return k.bytes.items;
    }
};

/// Message { NodeChange[] nodeChanges = 1; }
/// NodeChange { GUID guid = 1; NodeType type = 2; string name = 3;
///   ParentIndex parentIndex = 4; float opacity = 5; int64 delta = 6;
///   byte[] data = 7; Empty[] empties = 8; int count = 9; }
/// struct GUID { uint sessionID; uint localID; }
/// enum NodeType { DOCUMENT = 1; FRAME = 4; }
/// struct ParentIndex { GUID guid; string position; }
/// struct Empty {}
fn testSchema(k: *TestKiwi) void {
    k.uint(6);
    k.str("Message");
    k.raw(&.{2});
    k.uint(1);
    k.field("nodeChanges", 2, true, 1);
    k.str("NodeChange");
    k.raw(&.{2});
    k.uint(9);
    k.field("guid", 4, false, 1);
    k.field("type", 6, false, 2);
    k.field("name", 11, false, 3);
    k.field("parentIndex", 8, false, 4);
    k.field("opacity", 9, false, 5);
    k.field("delta", 13, false, 6);
    k.field("data", 3, true, 7);
    k.field("empties", 10, true, 8);
    k.field("count", 5, false, 9);
    k.str("GUID");
    k.raw(&.{1});
    k.uint(2);
    k.field("sessionID", 7, false, 1);
    k.field("localID", 7, false, 2);
    k.str("NodeType");
    k.raw(&.{0});
    k.uint(2);
    k.field("DOCUMENT", 0, false, 1);
    k.field("FRAME", 0, false, 4);
    k.str("ParentIndex");
    k.raw(&.{1});
    k.uint(2);
    k.field("guid", 4, false, 1);
    k.field("position", 11, false, 2);
    k.str("Empty");
    k.raw(&.{1});
    k.uint(0);
}

/// Decodes a canvas of the test schema whose message is `nodes` node
/// changes, given as raw field bytes, then 0 to end the message.
fn decodeNodes(nodes: []const []const u8, limits: Limits) DecodeError!File {
    var schema: TestKiwi = .{};
    defer schema.deinit();
    testSchema(&schema);
    var data: TestKiwi = .{};
    defer data.deinit();
    data.raw(&.{1});
    data.uint(nodes.len);
    for (nodes) |n| data.raw(n);
    data.raw(&.{0});
    var out: TestKiwi = .{};
    defer out.deinit();
    return decode(testing.allocator, out.canvas(schema.bytes.items, data.bytes.items), limits);
}

const doc_node = "\x01\x00\x00\x02\x01\x00";

test "decodes Kiwi values as the reference decoder does" {
    // A FRAME named "Ä" under 0:0: opacity 0.5 (bits 0x3f000000 rotated
    // right 23 bits = 0x0000007e), delta -3 (zigzag 5), count -2 (zigzag 3),
    // data [7 8], three empty structs.
    const frame = "\x01\x05\x07\x02\x04\x03\xc3\x84\x00\x04\x00\x00!\x00" ++
        "\x05\x7e\x00\x00\x00\x06\x05\x07\x02\x07\x08\x08\x03\x09\x03\x00";
    var file = try decodeNodes(&.{ doc_node, frame }, .{});
    defer file.deinit();
    const node = &file.nodes[1];
    try testing.expectEqual(Guid{ .session_id = 5, .local_id = 7 }, node.guid);
    try testing.expectEqualStrings("FRAME", node.type);
    try testing.expectEqualStrings("Ä", node.name);
    try testing.expectEqual(0.5, node.opacity);
    try testing.expectEqual(-3, at(node.fields, "delta").int);
    try testing.expectEqual(-2, at(node.fields, "count").int);
    try testing.expectEqualSlices(u8, &.{ 7, 8 }, at(node.fields, "data").bytes);
    try testing.expectEqual(3, at(node.fields, "empties").asArray().len);
    try testing.expectEqual(null, node.fields.get("size"));
    try testing.expectEqual(null, at(node.fields, "name").get("x"));
    try testing.expectEqual(node, file.children(file.root().?)[0]);
}

test "rejects files that are not Figma files or are damaged" {
    const cases = [_]struct { DecodeError, []const u8 }{
        .{ error.NotFigFile, "" },
        .{ error.NotFigFile, "hello, world: not a design at all" },
        .{ error.NotFigFile, "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR" },
        .{ error.Truncated, "fig-kiwi\x30\x00" },
        .{ error.Truncated, "fig-kiwi\x30\x00\x00\x00" },
        .{ error.Truncated, "fig-kiwi\x30\x00\x00\x00\x05\x00\x00\x00\x01" },
        .{ error.Truncated, "fig-kiwi\x30\x00\x00\x00\x00\x00\x00\x00\x00\x00" },
        .{ error.Truncated, instances_fig[0 .. instances_fig.len / 2] },
        .{ error.Truncated, "PK\x03\x04" },
        // A stored deflate block whose length check fails.
        .{ error.Malformed, "fig-kiwi\x30\x00\x00\x00\x0d\x00\x00\x00\x01\x02\x00\x00\x00abcdefgh\x01\x00\x00\x00\x00" },
        // A zstd chunk whose frame header sets a reserved bit.
        .{ error.Malformed, "fig-kiwi\x30\x00\x00\x00\x06\x00\x00\x00\x28\xb5\x2f\xfd\xf8\x00\x00\x00\x00\x00" },
    };
    for (cases) |case| try testing.expectError(case[0], decode(testing.allocator, case[1], .{}));

    // A zip without canvas.fig: an empty archive.
    try testing.expectError(error.NotFigFile, decode(testing.allocator, "PK\x05\x06" ++ @as([18]u8, @splat(0)), .{}));

    // A flipped byte in the stored canvas fails its CRC.
    const corrupt = try testing.allocator.dupe(u8, instances_fig);
    defer testing.allocator.free(corrupt);
    const canvas_start = @intFromPtr(canvasOf(instances_fig).ptr) - @intFromPtr(instances_fig.ptr);
    corrupt[canvas_start + 100] ^= 0x40;
    try testing.expectError(error.Malformed, decode(testing.allocator, corrupt, .{}));

    // An unknown compression method for canvas.fig (bzip2 in both headers).
    @memcpy(corrupt, instances_fig);
    std.mem.writeInt(u16, corrupt[8..10], 12, .little);
    const dir = std.mem.readInt(u32, corrupt[corrupt.len - 6 ..][0..4], .little);
    std.mem.writeInt(u16, corrupt[dir + 10 ..][0..2], 12, .little);
    try testing.expectError(error.UnsupportedCompression, decode(testing.allocator, corrupt, .{}));

    // Kiwi errors: an unknown message field, an unknown enum value, a
    // duplicate GUID, invalid UTF-8.
    try testing.expectError(error.Malformed, decodeNodes(&.{"\x0a\x00"}, .{}));
    try testing.expectError(error.Malformed, decodeNodes(&.{"\x02\x09\x00"}, .{}));
    try testing.expectError(error.Malformed, decodeNodes(&.{ doc_node, doc_node }, .{}));
    try testing.expectError(error.Malformed, decodeNodes(&.{"\x03\xff\x00\x00"}, .{}));
    // A message without its closing 0.
    try testing.expectError(error.Truncated, decodeNodes(&.{"\x02\x01"}, .{}));
}

test "stops at its limits" {
    try testing.expectError(error.LimitExceeded, decode(testing.allocator, structure_fig, .{ .max_input_bytes = 1000 }));
    try testing.expectError(error.LimitExceeded, decode(testing.allocator, structure_fig, .{ .max_chunk_bytes = 20_000 }));
    try testing.expectError(error.LimitExceeded, decode(testing.allocator, instances_fig, .{ .max_chunk_bytes = 50_000 }));
    try testing.expectError(error.LimitExceeded, decode(testing.allocator, structure_fig, .{ .max_memory_bytes = 100_000 }));
    try testing.expectError(error.LimitExceeded, decode(testing.allocator, structure_fig, .{ .max_nodes = 25 }));
    try testing.expectError(error.LimitExceeded, decode(testing.allocator, structure_fig, .{ .max_depth = 3 }));
    var file = try decode(testing.allocator, structure_fig, .{ .max_nodes = 26 });
    file.deinit();

    // Three bytes claim four billion empty structs; the budget refuses them
    // instead of allocating.
    try testing.expectError(error.LimitExceeded, decodeNodes(&.{"\x08\xff\xff\xff\xff\x0f\x00"}, .{}));
    // A tree deeper than max_depth, though each value is shallow: a chain
    // of frames, each the child of the previous.
    var chain: [8][]const u8 = undefined;
    var bufs: [8][16]u8 = undefined;
    chain[0] = doc_node;
    for (1..chain.len) |i| {
        const b = &bufs[i];
        b.* = .{ 1, @intCast(i), 0, 2, 4, 4, @intCast(i - 1), 0, '!', 0, 0, 0, 0, 0, 0, 0 };
        chain[i] = b[0..11];
    }
    try testing.expectError(error.LimitExceeded, decodeNodes(&chain, .{ .max_depth = 5 }));
    var deep = try decodeNodes(&chain, .{ .max_depth = 7 });
    deep.deinit();
}

test "the memory budget counts growing and shrinking in place, and refuses growth past its limit" {
    var budget: Budget = .{ .child = testing.allocator, .limit = 100 };
    const a = budget.allocator();
    var buf = try a.alloc(u8, 40);
    try testing.expectEqual(@as(usize, 40), budget.used);
    // Past the limit: refused, nothing counted, the buffer as it was.
    try testing.expectEqual(@as(?[]u8, null), a.remap(buf, 120));
    try testing.expect(budget.exceeded);
    try testing.expectEqual(@as(usize, 40), budget.used);
    buf = a.remap(buf, 10) orelse try a.realloc(buf, 10);
    try testing.expectEqual(@as(usize, 10), budget.used);
    if (a.remap(buf, 90)) |grown| buf = grown;
    try testing.expectEqual(buf.len, budget.used);
    a.free(buf);
    try testing.expectEqual(@as(usize, 0), budget.used);
}

test "fails cleanly on damaged copies of a real export" {
    // Mutations of the bare canvas, which has no CRC to catch them: each
    // must decode or fail with a DecodeError, without crashing or leaking.
    const canvas = canvasOf(instances_fig);
    const copy = try testing.allocator.dupe(u8, canvas);
    defer testing.allocator.free(copy);
    var rng: std.Random.DefaultPrng = .init(0x5eed);
    const random = rng.random();
    var failures: usize = 0;
    for (0..300) |_| {
        @memcpy(copy, canvas);
        for (0..random.intRangeAtMost(usize, 1, 4)) |_| copy[random.uintLessThan(usize, copy.len)] = random.int(u8);
        const len = if (random.boolean()) copy.len else random.uintLessThan(usize, copy.len);
        var file = decode(testing.allocator, copy[0..len], .{ .max_memory_bytes = 64 << 20 }) catch {
            failures += 1;
            continue;
        };
        file.deinit();
    }
    try testing.expect(failures > 0);
}

test "errors have messages" {
    const all = [_]DecodeError{ error.NotFigFile, error.UnsupportedVersion, error.UnsupportedCompression, error.Truncated, error.Malformed, error.LimitExceeded, error.OutOfMemory };
    for (all) |e| try testing.expect(errorMessage(e).len > 20);
}
