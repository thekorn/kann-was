//! Saves and reopens editable designs as `.kannwas` files.
//!
//! The format is UTF-8 text with one record per line, so files diff well and
//! stay editable by hand:
//!
//!     kannwas 1
//!     artboard w=1440 h=900
//!     rect id=1 name="Card" x=40 y=40 w=320 h=200 fill=#ffffffff stroke=#1f2937ff stroke_width=1 radius=12
//!     text id=2 name="Title" x=64 y=64 w=272 h=32 fill=#111827ff content="Hello\nworld" font_size=24 align=left
//!
//! The first line names the format and its version. Every later line is a
//! record keyword followed by `key=value` fields. Strings are double-quoted
//! with `\\`, `\"`, `\n`, `\t`, and `\r` escapes. Blank lines and lines
//! starting with `#` are ignored. A reader rejects a newer version, unknown
//! records, unknown or repeated fields, and missing required fields, rather
//! than silently dropping parts of a design.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const extension = ".kannwas";
pub const magic = "kannwas";
pub const format_version: u32 = 1;

/// Files larger than this are rejected before parsing.
pub const max_file_bytes = 64 * 1024 * 1024;

pub const ParseError = error{
    /// The first line is not `kannwas <version>`.
    BadMagic,
    /// The file was written by a newer format version.
    UnsupportedVersion,
    /// A line is not valid for this version.
    Malformed,
};

/// One `key=value` field of a record line. String values are unescaped.
const Field = struct {
    key: []const u8,
    value: []const u8,
    quoted: bool,
};

/// Splits one record line into its keyword and fields. Unescaped strings are
/// allocated from `arena`.
const Record = struct {
    keyword: []const u8,
    fields: []Field,
    used: []bool,

    fn parse(arena: Allocator, line: []const u8) (ParseError || Allocator.Error)!Record {
        var i: usize = 0;
        skipSpaces(line, &i);
        const kw_start = i;
        while (i < line.len and line[i] != ' ') i += 1;
        const keyword = line[kw_start..i];
        if (keyword.len == 0) return error.Malformed;

        var fields: std.ArrayList(Field) = .empty;
        while (true) {
            skipSpaces(line, &i);
            if (i >= line.len) break;
            const key_start = i;
            while (i < line.len and line[i] != '=' and line[i] != ' ') i += 1;
            if (i >= line.len or line[i] != '=' or i == key_start) return error.Malformed;
            const key = line[key_start..i];
            i += 1;
            for (fields.items) |f| if (std.mem.eql(u8, f.key, key)) return error.Malformed;
            if (i < line.len and line[i] == '"') {
                i += 1;
                var buf: std.ArrayList(u8) = .empty;
                while (true) {
                    if (i >= line.len) return error.Malformed;
                    const c = line[i];
                    i += 1;
                    switch (c) {
                        '"' => break,
                        '\\' => {
                            if (i >= line.len) return error.Malformed;
                            const e = line[i];
                            i += 1;
                            try buf.append(arena, switch (e) {
                                '\\' => '\\',
                                '"' => '"',
                                'n' => '\n',
                                't' => '\t',
                                'r' => '\r',
                                else => return error.Malformed,
                            });
                        },
                        else => try buf.append(arena, c),
                    }
                }
                if (i < line.len and line[i] != ' ') return error.Malformed;
                if (!std.unicode.utf8ValidateSlice(buf.items)) return error.Malformed;
                try fields.append(arena, .{ .key = key, .value = buf.items, .quoted = true });
            } else {
                const v_start = i;
                while (i < line.len and line[i] != ' ') i += 1;
                if (i == v_start) return error.Malformed;
                try fields.append(arena, .{ .key = key, .value = line[v_start..i], .quoted = false });
            }
        }
        const used = try arena.alloc(bool, fields.items.len);
        @memset(used, false);
        return .{ .keyword = keyword, .fields = fields.items, .used = used };
    }

    fn get(r: Record, key: []const u8) ?Field {
        for (r.fields, r.used) |f, *u| if (std.mem.eql(u8, f.key, key)) {
            u.* = true;
            return f;
        };
        return null;
    }

    fn raw(r: Record, key: []const u8) ParseError![]const u8 {
        const f = r.get(key) orelse return error.Malformed;
        if (f.quoted) return error.Malformed;
        return f.value;
    }

    fn string(r: Record, key: []const u8) ParseError![]const u8 {
        const f = r.get(key) orelse return error.Malformed;
        if (!f.quoted) return error.Malformed;
        return f.value;
    }

    fn float(r: Record, key: []const u8) ParseError!f32 {
        return parseFloat(try r.raw(key));
    }

    fn optFloat(r: Record, key: []const u8, default: f32) ParseError!f32 {
        if (r.get(key) == null) return default;
        return r.float(key);
    }

    fn int(r: Record, comptime T: type, key: []const u8) ParseError!T {
        return std.fmt.parseInt(T, try r.raw(key), 10) catch error.Malformed;
    }

    fn enumValue(r: Record, comptime E: type, key: []const u8) ParseError!E {
        return std.meta.stringToEnum(E, try r.raw(key)) orelse error.Malformed;
    }

    /// Fails when a field was never read, which means it is unknown here.
    fn finish(r: Record) ParseError!void {
        for (r.used) |u| if (!u) return error.Malformed;
    }
};

fn skipSpaces(line: []const u8, i: *usize) void {
    while (i.* < line.len and line[i.*] == ' ') i.* += 1;
}

fn parseFloat(s: []const u8) ParseError!f32 {
    const v = std.fmt.parseFloat(f32, s) catch return error.Malformed;
    if (!std.math.isFinite(v)) return error.Malformed;
    return v;
}

/// Checks the `kannwas <version>` header and returns the remaining text.
fn parseHeader(bytes: []const u8) ParseError![]const u8 {
    const nl = std.mem.indexOfScalar(u8, bytes, '\n') orelse bytes.len;
    const line = std.mem.trimEnd(u8, bytes[0..nl], "\r");
    var it = std.mem.splitScalar(u8, line, ' ');
    if (!std.mem.eql(u8, it.first(), magic)) return error.BadMagic;
    const v = it.next() orelse return error.BadMagic;
    if (it.next() != null) return error.BadMagic;
    const version = std.fmt.parseInt(u32, v, 10) catch return error.BadMagic;
    if (version == 0) return error.BadMagic;
    if (version > format_version) return error.UnsupportedVersion;
    return bytes[@min(nl + 1, bytes.len)..];
}

fn writeString(w: *Io.Writer, s: []const u8) Io.Writer.Error!void {
    try w.writeByte('"');
    for (s) |c| switch (c) {
        '\\' => try w.writeAll("\\\\"),
        '"' => try w.writeAll("\\\""),
        '\n' => try w.writeAll("\\n"),
        '\t' => try w.writeAll("\\t"),
        '\r' => try w.writeAll("\\r"),
        else => try w.writeByte(c),
    };
    try w.writeByte('"');
}

fn writeFloat(w: *Io.Writer, v: f32) Io.Writer.Error!void {
    try w.print("{d}", .{v});
}

const testing = std.testing;

test "header accepts current version and rejects others" {
    try testing.expectEqualStrings("rest\n", try parseHeader("kannwas 1\nrest\n"));
    try testing.expectEqualStrings("", try parseHeader("kannwas 1\r\n"));
    try testing.expectEqualStrings("", try parseHeader("kannwas 1"));
    try testing.expectError(error.UnsupportedVersion, parseHeader("kannwas 2\n"));
    try testing.expectError(error.BadMagic, parseHeader("kannwas 0\n"));
    try testing.expectError(error.BadMagic, parseHeader("kannwas\n"));
    try testing.expectError(error.BadMagic, parseHeader("kannwas one\n"));
    try testing.expectError(error.BadMagic, parseHeader("kannwas 1 extra\n"));
    try testing.expectError(error.BadMagic, parseHeader("<svg>\n"));
    try testing.expectError(error.BadMagic, parseHeader(""));
}

test "strings round trip through escapes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const original = "quote \" back\\slash\nnew\ttab\r é name=x";

    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try out.writer.writeAll("t s=");
    try writeString(&out.writer, original);
    try testing.expect(std.mem.indexOfScalar(u8, out.written(), '\n') == null);

    const r = try Record.parse(arena, out.written());
    try testing.expectEqualStrings(original, try r.string("s"));
    try r.finish();
}

test "floats round trip exactly" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const values = [_]f32{ 0, -0.5, 1.0 / 3.0, 123456.79, 1e-7, -3.4e38, 16777216 };
    for (values) |v| {
        var out: Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try out.writer.writeAll("t v=");
        try writeFloat(&out.writer, v);
        const r = try Record.parse(arena_state.allocator(), out.written());
        try testing.expectEqual(v, try r.float("v"));
    }
}

test "record rejects malformed fields" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bad = [_][]const u8{
        "rect x",
        "rect x=",
        "rect =1",
        "rect x=1 x=2",
        "rect s=\"open",
        "rect s=\"bad\\q\"",
        "rect s=\"a\"b",
        "rect s=\"\xff\"",
    };
    for (bad) |line| try testing.expectError(error.Malformed, Record.parse(arena, line));

    const r = try Record.parse(arena, "rect x=nan y=inf z=1 s=\"1\"");
    try testing.expectError(error.Malformed, r.float("x"));
    try testing.expectError(error.Malformed, r.float("y"));
    try testing.expectError(error.Malformed, r.float("s"));
    try testing.expectError(error.Malformed, r.string("z"));
    try testing.expectError(error.Malformed, r.float("missing"));

    const extra = try Record.parse(arena, "rect x=1 color=red");
    _ = try extra.float("x");
    try testing.expectError(error.Malformed, extra.finish());
}
