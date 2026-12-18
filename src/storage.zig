//! Saves and reopens editable designs as `.kannwas` files.
//!
//! The first line names the format and its version. Version 2 holds the
//! authored structure of a design, with tokens, nested layers and components;
//! see `source.zig`. `open` reads both versions and `save` writes a design
//! back in the version it came from, so version 1 stays the default for new
//! designs. `read`, `write`, `loadFile` and `saveFile` handle version 1 only.
//!
//! Version 1 is UTF-8 text with one record per line, so files diff well and
//! stay editable by hand:
//!
//!     kannwas 1
//!     document width=1280 height=800 background=#f5f1eaff next_id=3
//!     rect id=1 name="Card" x=80 y=80 w=1120 h=640 fill=#ffffffff stroke=none stroke_width=0 opacity=1 corner_radius=32 visible=true locked=false
//!     text id=2 name="Title" x=160 y=240 w=520 h=84 fill=#1f1b16ff stroke=none stroke_width=0 opacity=1 text="Design\nanything." font_size=64 text_align=left visible=true locked=false
//!
//! The first line names the format and its version. The `document` line comes
//! next and holds the artboard. Each shape follows on its own line in paint
//! order, bottom first: its kind, then `key=value` fields. Colors are
//! `#rrggbbaa` or `none`. Only `id`, `name`, `x`, `y`, `w`, and `h` are
//! required on shapes; missing style fields take the editor's defaults. Strings are double-quoted
//! with `\\`, `\"`, `\n`, `\t`, and `\r` escapes. Blank lines and lines
//! starting with `#` are ignored. A reader rejects a newer version, unknown
//! records, unknown or repeated fields, and missing required fields, rather
//! than silently dropping parts of a design.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const document = @import("document.zig");
const Document = document.Document;
const Shape = document.Shape;
const Color = document.Color;
const Kind = document.Kind;
const TextAlign = document.TextAlign;
const Id = document.Id;
const source = @import("source.zig");
pub const Source = source.Source;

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

/// Where reading failed, for messages such as "line 12 is malformed".
pub const Diagnostics = source.Diagnostics;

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

/// Checks a version 1 header and returns the remaining text.
fn parseHeader(bytes: []const u8) ParseError![]const u8 {
    const h = try header(bytes);
    if (h.version > format_version) return error.UnsupportedVersion;
    return h.rest;
}

/// Checks the `kannwas <version>` header for any version this build reads.
fn header(bytes: []const u8) ParseError!struct { version: u32, rest: []const u8 } {
    const nl = std.mem.findScalar(u8, bytes, '\n') orelse bytes.len;
    const line = std.mem.trimEnd(u8, bytes[0..nl], "\r");
    var it = std.mem.splitScalar(u8, line, ' ');
    if (!std.mem.eql(u8, it.first(), magic)) return error.BadMagic;
    const v = it.next() orelse return error.BadMagic;
    if (it.next() != null) return error.BadMagic;
    const version = std.fmt.parseInt(u32, v, 10) catch return error.BadMagic;
    if (version == 0) return error.BadMagic;
    if (version > source.version) return error.UnsupportedVersion;
    return .{ .version = version, .rest = bytes[@min(nl + 1, bytes.len)..] };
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

fn writeColor(w: *Io.Writer, c: ?Color) Io.Writer.Error!void {
    if (c) |v| try w.print("#{x:0>2}{x:0>2}{x:0>2}{x:0>2}", .{ v.r, v.g, v.b, v.a }) else try w.writeAll("none");
}

fn parseColor(s: []const u8) ParseError!?Color {
    if (std.mem.eql(u8, s, "none")) return null;
    if (s.len != 9 or s[0] != '#') return error.Malformed;
    const v = std.fmt.parseInt(u32, s[1..], 16) catch return error.Malformed;
    return .{ .r = @truncate(v >> 24), .g = @truncate(v >> 16), .b = @truncate(v >> 8), .a = @truncate(v) };
}

// ---- documents -------------------------------------------------------------

/// Writes `doc` in the current format version. Undo history and selection are
/// not saved.
pub fn write(doc: *const Document, w: *Io.Writer) Io.Writer.Error!void {
    try w.print("{s} {d}\n", .{ magic, format_version });
    try w.writeAll("document width=");
    try writeFloat(w, doc.width);
    try w.writeAll(" height=");
    try writeFloat(w, doc.height);
    try w.writeAll(" background=");
    try writeColor(w, doc.background);
    try w.print(" next_id={d}\n", .{doc.next_id});

    for (doc.shapes.items) |s| {
        try w.print("{t} id={d} name=", .{ s.kind, s.id });
        try writeString(w, s.name);
        inline for (.{ "x", "y", "w", "h" }) |k| {
            try w.writeAll(" " ++ k ++ "=");
            try writeFloat(w, @field(s, k));
        }
        try w.writeAll(" fill=");
        try writeColor(w, s.fill);
        try w.writeAll(" stroke=");
        try writeColor(w, s.stroke);
        try w.writeAll(" stroke_width=");
        try writeFloat(w, s.stroke_width);
        try w.writeAll(" opacity=");
        try writeFloat(w, s.opacity);
        switch (s.kind) {
            .rect => {
                try w.writeAll(" corner_radius=");
                try writeFloat(w, s.corner_radius);
            },
            .ellipse => {},
            .text => {
                try w.writeAll(" text=");
                try writeString(w, s.text);
                try w.writeAll(" font_size=");
                try writeFloat(w, s.font_size);
                try w.print(" text_align={t}", .{s.text_align});
            },
        }
        try w.print(" visible={} locked={}\n", .{ s.visible, s.locked });
    }
}

pub const ReadError = ParseError || Allocator.Error;

/// Builds a new document from `bytes`, with empty history, nothing selected,
/// and `revision` 0. The caller owns the result and must `deinit` it. When
/// reading fails and `diag` is given, `diag.line` names the failing line.
pub fn read(gpa: Allocator, bytes: []const u8, diag: ?*Diagnostics) ReadError!Document {
    var line_no: usize = 1;
    return readLines(gpa, bytes, &line_no) catch |err| {
        if (diag) |d| d.* = .{ .line = if (err == error.OutOfMemory) 0 else line_no };
        return err;
    };
}

fn readLines(gpa: Allocator, bytes: []const u8, line_no: *usize) ReadError!Document {
    const rest = try parseHeader(bytes);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();

    var doc: Document = .init(gpa);
    errdefer doc.deinit();
    // One undo step for the whole load instead of one per shape.
    try doc.beginEdit();

    var document_line: usize = 0;
    var file_next_id: ?Id = null;
    var lines = std.mem.splitScalar(u8, rest, '\n');
    while (lines.next()) |raw_line| {
        line_no.* += 1;
        _ = arena_state.reset(.retain_capacity);
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        const trimmed = std.mem.trimStart(u8, line, " ");
        if (trimmed.len == 0 or trimmed[0] == '#') continue;

        const r = try Record.parse(arena_state.allocator(), line);
        if (std.mem.eql(u8, r.keyword, "document")) {
            if (document_line != 0) return error.Malformed;
            document_line = line_no.*;
            doc.width = try positive(try r.float("width"));
            doc.height = try positive(try r.float("height"));
            doc.background = try parseColor(try r.raw("background"));
            if (r.get("next_id") != null) file_next_id = try r.int(Id, "next_id");
        } else {
            const kind = std.meta.stringToEnum(Kind, r.keyword) orelse return error.Malformed;
            if (document_line == 0) return error.Malformed;
            var s: Shape = .{
                .id = try r.int(Id, "id"),
                .kind = kind,
                .name = try r.string("name"),
                .x = try r.float("x"),
                .y = try r.float("y"),
                .w = try nonNegative(try r.float("w")),
                .h = try nonNegative(try r.float("h")),
            };
            if (s.id == 0 or s.id == std.math.maxInt(Id) or doc.indexOf(s.id) != null) return error.Malformed;
            if (r.get("fill") != null) s.fill = try parseColor(try r.raw("fill"));
            if (r.get("stroke") != null) s.stroke = try parseColor(try r.raw("stroke"));
            s.stroke_width = try nonNegative(try r.optFloat("stroke_width", s.stroke_width));
            s.opacity = try r.optFloat("opacity", s.opacity);
            if (s.opacity < 0 or s.opacity > 1) return error.Malformed;
            switch (kind) {
                .rect => s.corner_radius = try nonNegative(try r.optFloat("corner_radius", s.corner_radius)),
                .ellipse => {},
                .text => {
                    if (r.get("text") != null) s.text = try r.string("text");
                    s.font_size = try positive(try r.optFloat("font_size", s.font_size));
                    if (r.get("text_align") != null) s.text_align = try r.enumValue(TextAlign, "text_align");
                },
            }
            if (r.get("visible") != null) s.visible = try r.enumValue(Bool, "visible") == .true;
            if (r.get("locked") != null) s.locked = try r.enumValue(Bool, "locked") == .true;
            try r.finish();
            _ = try doc.insert(s);
            continue;
        }
        try r.finish();
    }
    line_no.* = 0;
    if (document_line == 0) return error.Malformed;
    if (file_next_id) |n| {
        if (n < doc.next_id) {
            line_no.* = document_line;
            return error.Malformed;
        }
        doc.next_id = n;
    }
    doc.clearHistory();
    doc.revision = 0;
    return doc;
}

const Bool = enum { true, false };

fn positive(v: f32) ParseError!f32 {
    return if (v > 0) v else error.Malformed;
}

fn nonNegative(v: f32) ParseError!f32 {
    return if (v >= 0) v else error.Malformed;
}

pub const SaveError = Allocator.Error || Io.Dir.CreateFileAtomicError || Io.File.Writer.Error || Io.File.Atomic.ReplaceError;

/// Saves `doc` to `path`, relative to the current directory unless absolute.
/// The bytes go to a temporary file that then replaces `path`, so a failed
/// save leaves any previous file intact.
pub fn saveFile(io: Io, gpa: Allocator, doc: *const Document, path: []const u8) SaveError!void {
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    write(doc, &out.writer) catch return error.OutOfMemory;

    var af = try Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
    defer af.deinit(io);
    try af.file.writeStreamingAll(io, out.written());
    try af.replace(io);
}

pub const LoadError = ReadError || Io.Dir.ReadFileAllocError;

/// Reads the design at `path`. See `read`.
pub fn loadFile(io: Io, gpa: Allocator, path: []const u8, diag: ?*Diagnostics) LoadError!Document {
    if (diag) |d| d.* = .{};
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_file_bytes));
    defer gpa.free(bytes);
    return read(gpa, bytes, diag);
}

pub const OpenError = ReadError || source.Error;

/// A design opened by `open`: the editable document and, for version 2
/// files, the source it came from, which `save` needs to write it back.
pub const Opened = struct {
    doc: Document,
    source: ?*Source,

    pub fn deinit(o: *Opened) void {
        o.doc.deinit();
        if (o.source) |s| s.destroy();
        o.* = undefined;
    }
};

/// Reads a design of any supported version. `bytes` may be freed on
/// return. On failure `diag` names the
/// line and, for references, the name, such as "colors.ivory".
pub fn open(gpa: Allocator, bytes: []const u8, diag: ?*Diagnostics) OpenError!Opened {
    if (diag) |d| d.* = .{};
    const h = header(bytes) catch |err| {
        if (diag) |d| d.line = 1;
        return err;
    };
    if (h.version == 1) return .{ .doc = try read(gpa, bytes, diag), .source = null };
    const doc, const src = source.read(gpa, h.rest, 2, diag) catch |err| {
        if (diag) |d| if (err == error.OutOfMemory) {
            d.* = .{};
        };
        return err;
    };
    return .{ .doc = doc, .source = src };
}

/// Writes `doc` as version 1 when `src` is null, else merges it into `src`
/// and writes version 2, keeping the tokens, nesting and instances the
/// user did not change. Call it again after undo or redo; it compares
/// against the last load or save, not against history.
pub fn save(doc: *const Document, src: ?*Source, w: *Io.Writer) (Allocator.Error || Io.Writer.Error)!void {
    if (src) |s| return source.write(s, doc, w);
    return write(doc, w);
}

/// Says in plain words why `open` or `openFile` failed, without the line:
/// "refers to unknown colors.ivory". Shared by the desktop and web editors.
pub fn printReason(w: *Io.Writer, err: anyerror, diag: *const Diagnostics) Io.Writer.Error!void {
    const what = diag.subject();
    switch (err) {
        error.BadMagic => try w.writeAll("not a kann-was design"),
        error.UnsupportedVersion => try w.writeAll("made by a newer kann-was"),
        error.Malformed => try w.writeAll("damaged"),
        error.Unsupported => if (what.len > 0)
            try w.print("uses {s}, which this version can't keep", .{what})
        else
            try w.writeAll("uses something this version can't keep"),
        error.UnknownReference => try w.print("refers to unknown {s}", .{what}),
        error.CircularReference => try w.print("{s} refers to itself", .{what}),
        error.TypeMismatch => try w.print("{s} has the wrong kind of value", .{what}),
        error.OutOfMemory => try w.writeAll("out of memory"),
        error.FileNotFound => try w.writeAll("not found"),
        else => try w.writeAll(@errorName(err)),
    }
}

pub const OpenFileError = OpenError || Io.Dir.ReadFileAllocError;

/// Reads the design at `path`. See `open`.
pub fn openFile(io: Io, gpa: Allocator, path: []const u8, diag: ?*Diagnostics) OpenFileError!Opened {
    if (diag) |d| d.* = .{};
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_file_bytes));
    defer gpa.free(bytes);
    return open(gpa, bytes, diag);
}

/// Saves like `saveFile`, in the version `save` picks.
pub fn saveToFile(io: Io, gpa: Allocator, doc: *const Document, src: ?*Source, path: []const u8) SaveError!void {
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    save(doc, src, &out.writer) catch return error.OutOfMemory;

    var af = try Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
    defer af.deinit(io);
    try af.file.writeStreamingAll(io, out.written());
    try af.replace(io);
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
    try testing.expect(std.mem.findScalar(u8, out.written(), '\n') == null);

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

fn expectSameDocument(a: *const Document, b: *const Document) !void {
    try testing.expectEqual(a.width, b.width);
    try testing.expectEqual(a.height, b.height);
    try testing.expectEqual(a.background, b.background);
    try testing.expectEqual(a.next_id, b.next_id);
    try testing.expectEqual(a.shapes.items.len, b.shapes.items.len);
    for (a.shapes.items, b.shapes.items) |x, y| {
        try testing.expectEqualStrings(x.name, y.name);
        try testing.expectEqualStrings(x.text, y.text);
        var xs = x;
        var ys = y;
        xs.name = "";
        xs.text = "";
        ys.name = "";
        ys.text = "";
        try testing.expectEqual(xs, ys);
    }
}

fn saveToString(doc: *const Document) ![]u8 {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    try write(doc, &out.writer);
    return out.toOwnedSlice();
}

test "every field of every shape kind round trips" {
    var doc = try Document.example(testing.allocator);
    defer doc.deinit();
    doc.width = 1440.5;
    doc.background = null;
    // Values that differ from every default, so a dropped field shows up.
    const t = try doc.insert(.{
        .id = 0,
        .kind = .text,
        .name = "Odd \"name\"\\ with\nnewline",
        .x = -12.25,
        .y = 1.0 / 3.0,
        .w = 0,
        .h = 7,
        .fill = .{ .r = 1, .g = 2, .b = 3, .a = 4 },
        .stroke = .{ .r = 250, .g = 0, .b = 128, .a = 0 },
        .stroke_width = 2.5,
        .opacity = 0.125,
        .text = "Zeile 1\nZeile 2\t\"zitiert\" ü",
        .font_size = 11,
        .text_align = .right,
        .visible = false,
        .locked = true,
    });
    const r = try doc.insert(.{ .id = 0, .kind = .rect, .name = "R", .x = 1, .y = 2, .w = 3, .h = 4, .corner_radius = 5.5, .locked = true });
    _ = try doc.insert(.{ .id = 0, .kind = .ellipse, .name = "E", .x = 1, .y = 2, .w = 3, .h = 4, .text_align = .center, .visible = false });
    try doc.remove(r); // leaves a gap in ids, and next_id beyond the last id
    try doc.select(t);

    const bytes = try saveToString(&doc);
    defer testing.allocator.free(bytes);
    var loaded = try read(testing.allocator, bytes, null);
    defer loaded.deinit();

    // Ellipses do not save text alignment, so compare it as the default.
    doc.shapes.items[doc.shapes.items.len - 1].text_align = .left;
    try expectSameDocument(&doc, &loaded);
    try testing.expect(!loaded.canUndo());
    try testing.expectEqual(@as(u64, 0), loaded.revision);
    try testing.expectEqual(@as(usize, 0), loaded.selection.items.len);

    // Saving the loaded copy gives identical bytes.
    const again = try saveToString(&loaded);
    defer testing.allocator.free(again);
    try testing.expectEqualStrings(bytes, again);

    // New shapes after reopening never reuse a saved id.
    const fresh = try loaded.addShape(.rect, 0, 0, 1, 1);
    try testing.expect(fresh >= doc.next_id);
}

test "an empty document round trips" {
    var doc = Document.init(testing.allocator);
    defer doc.deinit();
    const bytes = try saveToString(&doc);
    defer testing.allocator.free(bytes);
    var loaded = try read(testing.allocator, bytes, null);
    defer loaded.deinit();
    try expectSameDocument(&doc, &loaded);
}

test "hand-written files take defaults for optional fields" {
    const src =
        "kannwas 1\r\n" ++
        "\n" ++
        "# a comment\n" ++
        "document width=100 height=50 background=none\n" ++
        "  text id=7 name=\"T\" x=1 y=2 w=3 h=4\n" ++
        "ellipse id=3 name=\"\" x=0 y=0 w=10 h=10 fill=#ff000080\n";
    var doc = try read(testing.allocator, src, null);
    defer doc.deinit();
    try testing.expectEqual(@as(usize, 2), doc.shapes.items.len);
    const t = doc.shapes.items[0];
    try testing.expectEqual(@as(Id, 7), t.id);
    try testing.expectEqual(@as(f32, 16), t.font_size);
    try testing.expectEqual(@as(f32, 1), t.opacity);
    try testing.expect(t.visible and !t.locked and t.fill == null);
    try testing.expectEqual(Color{ .r = 255, .g = 0, .b = 0, .a = 128 }, doc.shapes.items[1].fill.?);
    try testing.expectEqualStrings("Ellipse 3", doc.shapes.items[1].name);
    try testing.expectEqual(@as(Id, 8), doc.next_id);
    try testing.expect(doc.background == null);
}

test "invalid files fail with the line that caused it" {
    const head = "kannwas 1\ndocument width=10 height=10 background=none\n";
    const rect = "rect id=1 name=\"a\" x=0 y=0 w=1 h=1";
    const cases = [_]struct { src: []const u8, err: anyerror, line: usize }{
        .{ .src = "", .err = error.BadMagic, .line = 1 },
        .{ .src = "{\"shapes\":[]}", .err = error.BadMagic, .line = 1 },
        .{ .src = "kannwas 9\n", .err = error.UnsupportedVersion, .line = 1 },
        .{ .src = "kannwas 1\n", .err = error.Malformed, .line = 0 },
        .{ .src = "kannwas 1\n" ++ rect ++ "\n", .err = error.Malformed, .line = 2 },
        .{ .src = head ++ "document width=10 height=10 background=none\n", .err = error.Malformed, .line = 3 },
        .{ .src = "kannwas 1\ndocument width=0 height=10 background=none\n", .err = error.Malformed, .line = 2 },
        .{ .src = "kannwas 1\ndocument width=10 height=10\n", .err = error.Malformed, .line = 2 },
        .{ .src = head ++ "triangle id=1 name=\"a\" x=0 y=0 w=1 h=1\n", .err = error.Malformed, .line = 3 },
        .{ .src = head ++ "\n" ++ rect ++ "\n" ++ rect ++ "\n", .err = error.Malformed, .line = 5 },
        .{ .src = head ++ "rect id=0 name=\"a\" x=0 y=0 w=1 h=1\n", .err = error.Malformed, .line = 3 },
        .{ .src = head ++ "rect id=-1 name=\"a\" x=0 y=0 w=1 h=1\n", .err = error.Malformed, .line = 3 },
        .{ .src = head ++ "rect id=1 name=\"a\" x=0 y=0 w=-1 h=1\n", .err = error.Malformed, .line = 3 },
        .{ .src = head ++ "rect id=1 name=\"a\" x=0 y=0 w=1\n", .err = error.Malformed, .line = 3 },
        .{ .src = head ++ "rect id=1 name=a x=0 y=0 w=1 h=1\n", .err = error.Malformed, .line = 3 },
        .{ .src = head ++ rect ++ " fill=#fff\n", .err = error.Malformed, .line = 3 },
        .{ .src = head ++ rect ++ " fill=#gg0000ff\n", .err = error.Malformed, .line = 3 },
        .{ .src = head ++ rect ++ " opacity=1.5\n", .err = error.Malformed, .line = 3 },
        .{ .src = head ++ rect ++ " visible=yes\n", .err = error.Malformed, .line = 3 },
        .{ .src = head ++ rect ++ " shadow=4\n", .err = error.Malformed, .line = 3 },
        // Text fields belong to text shapes only.
        .{ .src = head ++ rect ++ " text=\"x\"\n", .err = error.Malformed, .line = 3 },
        .{ .src = head ++ "text id=1 name=\"a\" x=0 y=0 w=1 h=1 font_size=0\n", .err = error.Malformed, .line = 3 },
        .{ .src = head ++ "text id=1 name=\"a\" x=0 y=0 w=1 h=1 text_align=justify\n", .err = error.Malformed, .line = 3 },
        .{ .src = "kannwas 1\ndocument width=10 height=10 background=none next_id=2\nrect id=5 name=\"a\" x=0 y=0 w=1 h=1\n", .err = error.Malformed, .line = 2 },
    };
    for (cases) |c| {
        var diag: Diagnostics = .{ .line = 99 };
        try testing.expectError(c.err, read(testing.allocator, c.src, &diag));
        testing.expectEqual(c.line, diag.line) catch |e| {
            std.debug.print("source:\n{s}\n", .{c.src});
            return e;
        };
    }
}

test "running out of memory while reading leaks nothing" {
    var doc = try Document.example(testing.allocator);
    defer doc.deinit();
    const bytes = try saveToString(&doc);
    defer testing.allocator.free(bytes);
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator, b: []const u8) !void {
            var d = try read(gpa, b, null);
            d.deinit();
        }
    }.run, .{bytes});
}

test "saveFile and loadFile round trip and replace the old file" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testing.allocator.print(".zig-cache/tmp/{s}/poster" ++ extension, .{&tmp.sub_path});
    defer testing.allocator.free(path);

    var diag: Diagnostics = .{};
    try testing.expectError(error.FileNotFound, loadFile(io, testing.allocator, path, &diag));

    var first = Document.init(testing.allocator);
    defer first.deinit();
    _ = try first.addShape(.rect, 1, 2, 3, 4);
    try saveFile(io, testing.allocator, &first, path);

    var doc = try Document.example(testing.allocator);
    defer doc.deinit();
    try saveFile(io, testing.allocator, &doc, path);

    var loaded = try loadFile(io, testing.allocator, path, &diag);
    defer loaded.deinit();
    try expectSameDocument(&doc, &loaded);

    try tmp.dir.writeFile(io, .{ .sub_path = "poster" ++ extension, .data = "kannwas 1\ndocument width=1 height=1 background=none\nrect\n" });
    try testing.expectError(error.Malformed, loadFile(io, testing.allocator, path, &diag));
    try testing.expectEqual(@as(usize, 3), diag.line);
}

test "open reads both versions and save writes each back in its own" {
    var v1doc = try Document.example(testing.allocator);
    defer v1doc.deinit();
    const v1 = try saveToString(&v1doc);
    defer testing.allocator.free(v1);
    var a = try open(testing.allocator, v1, null);
    defer a.deinit();
    try testing.expect(a.source == null);
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try save(&a.doc, a.source, &out.writer);
    try testing.expectEqualStrings(v1, out.written());

    const v2 = "kannwas 2\n\nc = tokens {\n  ink: #111111\n}\n\nt = text {left: 1, top: 2, width: 3, height: 4, fill: c.ink}\n";
    // The version 1 reader refuses version 2, so nothing flattens it.
    try testing.expectError(error.UnsupportedVersion, read(testing.allocator, v2, null));
    var b = try open(testing.allocator, v2, null);
    defer b.deinit();
    try testing.expect(b.source != null);
    try testing.expectEqual(Color.hex(0x111111), b.doc.shapes.items[0].fill.?);
    out.clearRetainingCapacity();
    try save(&b.doc, b.source, &out.writer);
    try testing.expectEqualStrings(v2, out.written());

    var diag: Diagnostics = .{};
    try testing.expectError(error.UnsupportedVersion, open(testing.allocator, "kannwas 3\n", &diag));
    try testing.expectEqual(@as(usize, 1), diag.line);
    try testing.expectError(error.UnknownReference, open(testing.allocator, "kannwas 2\n\nt = text {fill: c.ink}\n", &diag));
    try testing.expectEqual(@as(usize, 3), diag.line);
    try testing.expectEqualStrings("c.ink", diag.subject());
    try testing.expectError(error.Malformed, open(testing.allocator, "kannwas 1\ndocument\n", &diag));
    try testing.expectEqual(@as(usize, 2), diag.line);
}

test "a version 2 design saves after its input bytes are freed" {
    const v2 = "kannwas 2\n\nc = tokens {\n  ink: #111111\n}\n\nb = frame {left: 1, top: 2, width: 3, height: 4, fill: c.ink}\n";
    const bytes = try testing.allocator.dupe(u8, v2);
    var o = open(testing.allocator, bytes, null) catch |err| {
        testing.allocator.free(bytes);
        return err;
    };
    defer o.deinit();
    @memset(bytes, 'U');
    testing.allocator.free(bytes);

    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try save(&o.doc, o.source, &out.writer);
    try testing.expectEqualStrings(v2, out.written());
}
