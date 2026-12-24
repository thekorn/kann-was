//! Saves and reopens editable designs as `.kw` files.
//!
//! A design file is UTF-8 text whose first line is `kannwas 2`. The rest is
//! the authored structure of the design: tokens, nested layers and
//! components; see `source.zig`. `open` turns a file into the flat
//! `Document` the editor edits plus the `Source` it came from, and `save`
//! merges the document back into that source. New designs start from an
//! empty source (`newSource`) and save the same way.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const document = @import("document.zig");
const Document = document.Document;
const source = @import("source.zig");
pub const Source = source.Source;

/// New designs are saved as `.kw` files.
pub const extension = source.extension;
/// Deprecated: designs saved before `.kw` became the default. They still
/// open, import and save in place under their own name.
pub const legacy_extension = source.legacy_extension;
/// Both extensions without their dot, for file dialogs.
pub const dialog_extensions = [_][]const u8{ extension[1..], legacy_extension[1..] };
pub const isDesignName = source.isDesignName;
pub const magic = "kannwas";
pub const format_version: u32 = source.version;

/// Files larger than this are rejected before parsing.
pub const max_file_bytes = 64 * 1024 * 1024;

/// Where reading failed: the line and, for references, the name.
pub const Diagnostics = source.Diagnostics;

pub const HeaderError = error{
    /// The first line is not `kannwas <number>`.
    BadMagic,
    /// The first line names a format version other than `format_version`.
    UnsupportedVersion,
};

pub const OpenError = HeaderError || source.Error || Allocator.Error;

/// A design opened by `open`: the editable document and the source it came
/// from, which `save` needs to write it back.
pub const Opened = struct {
    doc: Document,
    source: *Source,

    pub fn deinit(o: *Opened) void {
        o.doc.deinit();
        o.source.destroy();
        o.* = undefined;
    }
};

/// An empty source for a design that was never saved, such as a new or
/// example design. Its first save writes every layer.
pub fn newSource(gpa: Allocator) Allocator.Error!*Source {
    return Source.create(gpa);
}

/// Checks the `kannwas 2` header and returns the text after it.
fn header(bytes: []const u8) HeaderError![]const u8 {
    const nl = std.mem.findScalar(u8, bytes, '\n') orelse bytes.len;
    const line = std.mem.trimEnd(u8, bytes[0..nl], "\r");
    var it = std.mem.splitScalar(u8, line, ' ');
    if (!std.mem.eql(u8, it.first(), magic)) return error.BadMagic;
    const v = it.next() orelse return error.BadMagic;
    if (it.next() != null) return error.BadMagic;
    const version = std.fmt.parseInt(u32, v, 10) catch return error.BadMagic;
    if (version != format_version) return error.UnsupportedVersion;
    return bytes[@min(nl + 1, bytes.len)..];
}

/// Reads a design. `bytes` may be freed on return. On failure `diag` names
/// the line and, for references, the name, such as "colors.ivory". A
/// design that imports other files needs `openAt` or `openFile`.
pub fn open(gpa: Allocator, bytes: []const u8, diag: ?*Diagnostics) OpenError!Opened {
    return read(gpa, bytes, null, diag);
}

/// Reads a design whose file is at `path`, relative to the current
/// directory unless absolute, from `bytes` rather than the file, reading
/// the files it imports from beside it. See `open`.
pub fn openAt(io: Io, gpa: Allocator, bytes: []const u8, path: []const u8, diag: ?*Diagnostics) OpenError!Opened {
    const dir: Folder = .{ .io = io, .path = Io.Dir.path.dirname(path) orelse "." };
    return read(gpa, bytes, .{ .ctx = &dir, .name = Io.Dir.path.basename(path), .readFn = Folder.read }, diag);
}

/// The folder a design is in, where its imports are read from.
const Folder = struct {
    io: Io,
    path: []const u8,

    fn read(ctx: *const anyopaque, a: Allocator, rel: []const u8) (error{FileNotFound} || Allocator.Error)![]const u8 {
        const f: *const Folder = @ptrCast(@alignCast(ctx));
        const full = try Io.Dir.path.join(a, &.{ f.path, rel });
        defer a.free(full);
        return Io.Dir.cwd().readFileAlloc(f.io, full, a, .limited(max_file_bytes)) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.FileNotFound,
        };
    }
};

fn read(gpa: Allocator, bytes: []const u8, files: ?source.Files, diag: ?*Diagnostics) OpenError!Opened {
    if (diag) |d| d.* = .{};
    const rest = header(bytes) catch |err| {
        if (diag) |d| d.line = 1;
        return err;
    };
    const doc, const src = source.readFiles(gpa, rest, 2, files, diag) catch |err| {
        if (diag) |d| if (err == error.OutOfMemory) {
            d.* = .{};
        };
        return err;
    };
    return .{ .doc = doc, .source = src };
}

/// Merges `doc` into `src` and writes it, keeping the tokens, nesting and
/// instances the user did not change. Call it again after undo or redo; it
/// compares against the last open or save, not against history.
pub fn save(doc: *const Document, src: *Source, w: *Io.Writer) (Allocator.Error || Io.Writer.Error)!void {
    return source.write(src, doc, w);
}

/// Says in plain words why `open` or `openFile` failed, without the line:
/// "refers to unknown colors.ivory". Shared by the desktop and web editors.
pub fn printReason(w: *Io.Writer, err: anyerror, diag: *const Diagnostics) Io.Writer.Error!void {
    const what = diag.subject();
    switch (err) {
        error.BadMagic => try w.writeAll("not a kann-was design"),
        error.UnsupportedVersion => try w.writeAll("uses a format version this kann-was can't read"),
        error.Malformed => try w.writeAll("damaged"),
        error.Unsupported => if (std.mem.eql(u8, what, "import"))
            try w.writeAll("imports other files, which only the desktop editor can read")
        else if (what.len > 0)
            try w.print("uses {s}, which this version can't keep", .{what})
        else
            try w.writeAll("uses something this version can't keep"),
        error.UnknownReference => try w.print("refers to unknown {s}", .{what}),
        error.CircularReference => try w.print("{s} refers to itself", .{what}),
        error.NotVariant => try w.print("names {s} as a variant, though it isn't one of that component", .{what}),
        error.TypeMismatch => try w.print("{s} has the wrong kind of value", .{what}),
        error.MissingFile => try w.print("imports {s}, which is missing", .{what}),
        error.ImportCycle => try w.print("imports {s}, which imports it back", .{what}),
        error.Conflict => try w.print("uses {s} for two things", .{what}),
        error.OutsidePage => try w.print("has {s} outside its pages", .{what}),
        error.InsidePage => try w.print("sets {s} inside a page, though it belongs to the whole design", .{what}),
        error.OutOfMemory => try w.writeAll("out of memory"),
        error.FileNotFound => try w.writeAll("not found"),
        else => try w.writeAll(@errorName(err)),
    }
}

/// Says where `open` or `openFile` failed: " (line 3)", or
/// " (tokens/colors.kw, line 3)" in an imported file; nothing when the
/// failure is not tied to a line.
pub fn printWhere(w: *Io.Writer, diag: *const Diagnostics) Io.Writer.Error!void {
    if (diag.line == 0) return;
    if (diag.file().len > 0) return w.print(" ({s}, line {d})", .{ diag.file(), diag.line });
    try w.print(" (line {d})", .{diag.line});
}

pub const OpenFileError = OpenError || Io.Dir.ReadFileAllocError;

/// Reads the design at `path`, relative to the current directory unless
/// absolute, and the files it imports. See `open`.
pub fn openFile(io: Io, gpa: Allocator, path: []const u8, diag: ?*Diagnostics) OpenFileError!Opened {
    if (diag) |d| d.* = .{};
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_file_bytes));
    defer gpa.free(bytes);
    return openAt(io, gpa, bytes, path, diag);
}

pub const SaveError = Allocator.Error || Io.Dir.CreateFileAtomicError || Io.File.Writer.Error || Io.File.Atomic.ReplaceError;

/// Saves `doc` to `path`. The bytes go to a temporary file that then
/// replaces `path`, so a failed save leaves any previous file intact.
pub fn saveToFile(io: Io, gpa: Allocator, doc: *const Document, src: *Source, path: []const u8) SaveError!void {
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    save(doc, src, &out.writer) catch return error.OutOfMemory;

    var af = try Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
    defer af.deinit(io);
    try af.file.writeStreamingAll(io, out.written());
    try af.replace(io);
}

// ---- tests -------------------------------------------------------------

const testing = std.testing;

const small = "kannwas 2\n\nc = tokens {\n  ink: #111111\n}\n\nb = frame {left: 1, top: 2, width: 3, height: 4, fill: c.ink}\n";

/// Compares everything the editor can change, ignoring ids and parents,
/// which a reopened document numbers afresh.
fn expectSameDocument(a: *const Document, b: *const Document) !void {
    try testing.expectEqual(a.width, b.width);
    try testing.expectEqual(a.height, b.height);
    try testing.expectEqual(a.background, b.background);
    try testing.expectEqual(a.shapes.items.len, b.shapes.items.len);
    for (a.shapes.items, b.shapes.items) |x, y| {
        try testing.expectEqualStrings(x.name, y.name);
        try testing.expectEqualStrings(x.text, y.text);
        var xs = x;
        var ys = y;
        inline for (.{ &xs, &ys }) |s| {
            s.name = "";
            s.text = "";
            s.id = 0;
            s.parent = null;
        }
        try testing.expectEqual(xs, ys);
    }
}

/// Saves `doc` with `src` and returns the text; the caller frees it.
fn saveToString(doc: *const Document, src: *Source) ![]u8 {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    try save(doc, src, &out.writer);
    return out.toOwnedSlice();
}

test "the header must name version 2" {
    try testing.expectEqualStrings("rest\n", try header("kannwas 2\nrest\n"));
    try testing.expectEqualStrings("", try header("kannwas 2\r\n"));
    try testing.expectEqualStrings("", try header("kannwas 2"));
    try testing.expectError(error.UnsupportedVersion, header("kannwas 99\n"));
    try testing.expectError(error.UnsupportedVersion, header("kannwas 3\n"));
    try testing.expectError(error.UnsupportedVersion, header("kannwas 0\n"));
    try testing.expectError(error.BadMagic, header("kannwas\n"));
    try testing.expectError(error.BadMagic, header("kannwas two\n"));
    try testing.expectError(error.BadMagic, header("kannwas 2 extra\n"));
    try testing.expectError(error.BadMagic, header("<svg>\n"));
    try testing.expectError(error.BadMagic, header(""));
}

test "every field of every shape kind round trips from a new design" {
    var doc = try Document.example(testing.allocator);
    defer doc.deinit();
    doc.width = 1440.5;
    doc.background = null;
    // Values that differ from every default, so a dropped field shows up.
    _ = try doc.insert(.{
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
    _ = try doc.insert(.{ .id = 0, .kind = .rect, .name = "R", .x = 1, .y = 2, .w = 3, .h = 4, .corner_radius = 5.5, .locked = true });
    _ = try doc.insert(.{ .id = 0, .kind = .ellipse, .name = "E", .x = 1, .y = 2, .w = 3, .h = 4, .visible = false });

    const src = try newSource(testing.allocator);
    defer src.destroy();
    const bytes = try saveToString(&doc, src);
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.startsWith(u8, bytes, "kannwas 2\n"));

    var loaded = try open(testing.allocator, bytes, null);
    defer loaded.deinit();
    try expectSameDocument(&doc, &loaded.doc);
    try testing.expect(!loaded.doc.canUndo());
    try testing.expectEqual(@as(u64, 0), loaded.doc.revision);
    try testing.expectEqual(@as(usize, 0), loaded.doc.selection.items.len);

    // Saving the reopened design changes nothing.
    const again = try saveToString(&loaded.doc, loaded.source);
    defer testing.allocator.free(again);
    try testing.expectEqualStrings(bytes, again);
}

test "an empty design round trips" {
    var doc = Document.init(testing.allocator);
    defer doc.deinit();
    const src = try newSource(testing.allocator);
    defer src.destroy();
    const bytes = try saveToString(&doc, src);
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings("kannwas 2\n", bytes);
    var loaded = try open(testing.allocator, bytes, null);
    defer loaded.deinit();
    try expectSameDocument(&doc, &loaded.doc);
}

test "open keeps references and save writes them back" {
    var o = try open(testing.allocator, small, null);
    defer o.deinit();
    try testing.expectEqual(document.Color.hex(0x111111), o.doc.shapes.items[0].fill.?);
    const out = try saveToString(&o.doc, o.source);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(small, out);
}

test "unsupported headers and bad designs name their line" {
    const cases = [_]struct { src: []const u8, err: anyerror, line: usize, subject: []const u8 = "" }{
        .{ .src = "", .err = error.BadMagic, .line = 1 },
        .{ .src = "{\"shapes\":[]}", .err = error.BadMagic, .line = 1 },
        .{ .src = "kannwas 99\n\nb = frame {width: 10, height: 10}\n", .err = error.UnsupportedVersion, .line = 1 },
        .{ .src = "kannwas 3\n", .err = error.UnsupportedVersion, .line = 1 },
        .{ .src = "kannwas 2\n\nt = text {fill: c.ink}\n", .err = error.UnknownReference, .line = 3, .subject = "c.ink" },
        .{ .src = "kannwas 2\nrect id=1 name=\"a\"\n", .err = error.Malformed, .line = 2, .subject = "id" },
    };
    for (cases) |c| {
        var diag: Diagnostics = .{};
        testing.expectError(c.err, open(testing.allocator, c.src, &diag)) catch |e| {
            std.debug.print("source:\n{s}\n", .{c.src});
            return e;
        };
        try testing.expectEqual(c.line, diag.line);
        try testing.expectEqualStrings(c.subject, diag.subject());
    }
}

test "a design saves after its input bytes are freed" {
    const bytes = try testing.allocator.dupe(u8, small);
    var o = open(testing.allocator, bytes, null) catch |err| {
        testing.allocator.free(bytes);
        return err;
    };
    defer o.deinit();
    @memset(bytes, 'U');
    testing.allocator.free(bytes);

    const out = try saveToString(&o.doc, o.source);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(small, out);
}

test "running out of memory while opening leaks nothing" {
    var doc = try Document.example(testing.allocator);
    defer doc.deinit();
    const src = try newSource(testing.allocator);
    defer src.destroy();
    const bytes = try saveToString(&doc, src);
    defer testing.allocator.free(bytes);
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator, b: []const u8) !void {
            var o = try open(gpa, b, null);
            o.deinit();
        }
    }.run, .{bytes});
}

test "saveToFile and openFile round trip and replace the old file" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testing.allocator.print(".zig-cache/tmp/{s}/poster" ++ extension, .{&tmp.sub_path});
    defer testing.allocator.free(path);

    var diag: Diagnostics = .{};
    try testing.expectError(error.FileNotFound, openFile(io, testing.allocator, path, &diag));

    var first = Document.init(testing.allocator);
    defer first.deinit();
    _ = try first.addShape(.rect, 1, 2, 3, 4);
    const first_src = try newSource(testing.allocator);
    defer first_src.destroy();
    try saveToFile(io, testing.allocator, &first, first_src, path);

    var doc = try Document.example(testing.allocator);
    defer doc.deinit();
    const src = try newSource(testing.allocator);
    defer src.destroy();
    try saveToFile(io, testing.allocator, &doc, src, path);

    var loaded = try openFile(io, testing.allocator, path, &diag);
    defer loaded.deinit();
    try expectSameDocument(&doc, &loaded.doc);

    try tmp.dir.writeFile(io, .{ .sub_path = "poster" ++ extension, .data = "kannwas 2\n\nb = frame {fill: #12}\n" });
    try testing.expectError(error.Malformed, openFile(io, testing.allocator, path, &diag));
    try testing.expectEqual(@as(usize, 3), diag.line);
}

/// Opens `text`, printing where it failed when it does not open.
fn openOk(text: []const u8) !Opened {
    var diag: Diagnostics = .{};
    return open(testing.allocator, text, &diag) catch |err| {
        std.debug.print("{s}\nline {d}: {s}\n", .{ text, diag.line, diag.subject() });
        return err;
    };
}

/// The `nth` shape named `name`, in paint order.
fn shapeNamed(doc: *Document, name: []const u8, nth: usize) *document.Shape {
    var n = nth;
    for (doc.shapes.items) |*s| if (std.mem.eql(u8, s.name, name)) {
        if (n == 0) return s;
        n -= 1;
    };
    std.debug.panic("no shape {s} #{d}", .{ name, nth });
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.find(u8, haystack, needle) == null) {
        std.debug.print("expected to find:\n{s}\nin:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedContains;
    }
}

test "printReason says in plain words why a design did not open" {
    const cases = [_]struct { src: []const u8, reason: []const u8 }{
        .{ .src = "", .reason = "not a kann-was design" },
        .{ .src = "kannwas 99\n", .reason = "uses a format version this kann-was can't read" },
        .{ .src = "kannwas 2\nx = frame {fill: #12}\n", .reason = "damaged" },
        .{ .src = "kannwas 2\nx = frame {padding: 1}\n", .reason = "uses padding, which this version can't keep" },
        .{ .src = "kannwas 2\n@", .reason = "uses something this version can't keep" },
        .{ .src = "kannwas 2\nx = frame {fill: c.ink}\n", .reason = "refers to unknown c.ink" },
        .{ .src = "kannwas 2\nx = frame : x {}\n", .reason = "x refers to itself" },
        .{ .src = "kannwas 2\nx = text {contents: 5}\n", .reason = "contents has the wrong kind of value" },
    };
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    for (cases) |c| {
        var diag: Diagnostics = .{};
        const err = if (open(testing.allocator, c.src, &diag)) |o| {
            var opened = o;
            opened.deinit();
            return error.TestUnexpectedResult;
        } else |e| e;
        out.clearRetainingCapacity();
        try printReason(&out.writer, err, &diag);
        try testing.expectEqualStrings(c.reason, out.written());
    }

    // Failures outside the file have no subject.
    const none: Diagnostics = .{};
    for ([_]struct { anyerror, []const u8 }{
        .{ error.OutOfMemory, "out of memory" },
        .{ error.FileNotFound, "not found" },
        .{ error.AccessDenied, "AccessDenied" },
    }) |c| {
        out.clearRetainingCapacity();
        try printReason(&out.writer, c[0], &none);
        try testing.expectEqualStrings(c[1], out.written());
    }
}

/// `big` builds on `primary`, which builds on `base`, and is written before
/// the component it names.
const chained =
    \\kannwas 2
    \\
    \\colors = tokens {
    \\  ink: #111111,
    \\  paper: #FAFAFA
    \\}
    \\
    \\big = frame : primary {top: 200, height: 80}
    \\
    \\primary = frame : base {
    \\  top: 100,
    \\  fill: #FF0000
    \\  label {contents: "Primary"}
    \\}
    \\
    \\export base = frame {
    \\  width: 100,
    \\  height: 40,
    \\  fill: colors.ink,
    \\  corner-radius: 4
    \\
    \\  label = text {top: 10, width: 100, height: 20, contents: "Base", fill: colors.paper}
    \\}
    \\
;

test "a component built on a component inherits through both" {
    var o = try openOk(chained);
    defer o.deinit();
    const big = shapeNamed(&o.doc, "big", 0);
    // Its own size and place; paint and corners from further up the chain.
    try testing.expectEqual(@as(f32, 0), big.x);
    try testing.expectEqual(@as(f32, 200), big.y);
    try testing.expectEqual(@as(f32, 100), big.w);
    try testing.expectEqual(@as(f32, 80), big.h);
    try testing.expectEqual(document.Color.hex(0xFF0000), big.fill.?);
    try testing.expectEqual(@as(f32, 4), big.corner_radius);
    // Position is not inherited: `primary` sits at its own top only.
    try testing.expectEqual(@as(f32, 100), shapeNamed(&o.doc, "primary", 0).y);
    try testing.expectEqual(@as(f32, 0), shapeNamed(&o.doc, "base", 0).y);

    const label = shapeNamed(&o.doc, "label", 0);
    try testing.expectEqual(big.id, label.parent.?);
    try testing.expectEqualStrings("Primary", label.text);
    try testing.expectEqual(@as(f32, 210), label.y);
    try testing.expectEqual(document.Color.hex(0xFAFAFA), label.fill.?);
    try testing.expectEqualStrings("Base", shapeNamed(&o.doc, "label", 2).text);

    const bytes = try saveToString(&o.doc, o.source);
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings(chained, bytes);
}

test "edits to a chain of components land on the layer that owns them" {
    var o = try openOk(chained);
    defer o.deinit();
    (try o.doc.edit(shapeNamed(&o.doc, "label", 2).id)).font_size = 30;
    try o.doc.setText(shapeNamed(&o.doc, "label", 0).id, "Big");
    (try o.doc.edit(shapeNamed(&o.doc, "primary", 0).id)).fill = document.Color.hex(0x00FF00);

    const bytes = try saveToString(&o.doc, o.source);
    defer testing.allocator.free(bytes);
    try expectContains(bytes, "big = frame : primary {\n  top: 200,\n  height: 80\n  label {contents: \"Big\"}\n}\n");
    try expectContains(bytes, "  top: 100,\n  fill: #00FF00\n");
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "font-size: 30"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "#00FF00"));

    var r = try openOk(bytes);
    defer r.deinit();
    for (0..3) |i| try testing.expectEqual(@as(f32, 30), shapeNamed(&r.doc, "label", i).font_size);
    try testing.expectEqualStrings("Big", shapeNamed(&r.doc, "label", 0).text);
    try testing.expectEqualStrings("Primary", shapeNamed(&r.doc, "label", 1).text);
    try testing.expectEqualStrings("Base", shapeNamed(&r.doc, "label", 2).text);
    // `big` sets no fill of its own, so it follows `primary`.
    try testing.expectEqual(document.Color.hex(0x00FF00), shapeNamed(&r.doc, "big", 0).fill.?);
    try testing.expectEqual(document.Color.hex(0x111111), shapeNamed(&r.doc, "base", 0).fill.?);
}

test "v2 syntax errors name their line and what is wrong" {
    const head = "kannwas 2\nb = frame {label = text {}}\n";
    const cases = [_]struct { src: []const u8, err: anyerror, line: usize, subject: []const u8 }{
        .{ .src = head ++ "artboard {width: 10}\nartboard {width: 20}\n", .err = error.Malformed, .line = 4, .subject = "artboard" },
        .{ .src = head ++ "x = frame {\n  @if(a)\n}\n", .err = error.Unsupported, .line = 4, .subject = "if" },
        .{ .src = head ++ "x = frame {5}\n", .err = error.Malformed, .line = 3, .subject = "5" },
        .{ .src = head ++ "x = frame {left 5}\n", .err = error.Malformed, .line = 3, .subject = "5" },
        .{ .src = head ++ "x = frame {left: $}\n", .err = error.Malformed, .line = 3, .subject = "$" },
        .{ .src = head ++ "x = frame {left: 1e999}\n", .err = error.Malformed, .line = 3, .subject = "1e999" },
        .{ .src = head ++ "x = frame : b.c {}\n", .err = error.UnknownReference, .line = 3, .subject = "b.c" },
        .{ .src = head ++ "export = frame {}\n", .err = error.Malformed, .line = 3, .subject = "=" },
        .{ .src = head ++ "x = frame {a = text {}, a = text {}}\n", .err = error.Malformed, .line = 3, .subject = "a" },
        .{ .src = head ++ "x = frame : b {label {}, label {}}\n", .err = error.Malformed, .line = 3, .subject = "label" },
        .{ .src = head ++ "x = frame : b {label {y = text {}}}\n", .err = error.Unsupported, .line = 3, .subject = "y" },
        .{ .src = head ++ "x = frame : b {\n  label {\n    inner {}\n  }\n}\n", .err = error.UnknownReference, .line = 5, .subject = "inner" },
        .{ .src = head ++ "x = frame {fill: a.b.c}\n", .err = error.UnknownReference, .line = 3, .subject = "a.b.c" },
        .{ .src = head ++ "x = frame {fill: a.b.c.d}\n", .err = error.Unsupported, .line = 3, .subject = "a.b.c.d" },
        .{ .src = head ++ "x = frame {fill: a.}\n", .err = error.Malformed, .line = 3, .subject = "a." },
        .{ .src = head ++ "x = text {contents: \"\\q\"}\n", .err = error.Malformed, .line = 3, .subject = "\"\\q\"" },
        .{ .src = head ++ "x = text {contents: \"\xff\"}\n", .err = error.Malformed, .line = 3, .subject = "" },
        .{ .src = head ++ "// \xff\nx = frame {}\n", .err = error.Malformed, .line = 3, .subject = "" },
        .{ .src = head ++ "t = tokens {5: 1}\n", .err = error.Malformed, .line = 3, .subject = "5" },
        .{ .src = head ++ "t = tokens {a: 1, a: 2}\n", .err = error.Malformed, .line = 3, .subject = "a" },
        .{ .src = head ++ "t = tokens {on: true}\n", .err = error.TypeMismatch, .line = 3, .subject = "on" },
        .{ .src = head ++ "t = tokens {side: .left}\n", .err = error.TypeMismatch, .line = 3, .subject = "side" },
        .{ .src = head ++ "t = tokens {\n  a: b,\n  b: c,\n  c: a\n}\n", .err = error.CircularReference, .line = 4, .subject = "a" },
        .{ .src = head ++ "c = tokens {ink: #111111}\nartboard {width: c.ink}\n", .err = error.TypeMismatch, .line = 4, .subject = "width" },
        .{ .src = head ++ "artboard {fill: #FFFFFF}\n", .err = error.Unsupported, .line = 3, .subject = "fill" },
        .{ .src = head ++ "artboard {width: 0, height: 10}\n", .err = error.Malformed, .line = 3, .subject = "artboard" },
        .{ .src = head ++ "x = text {font-size: 0}\n", .err = error.Malformed, .line = 3, .subject = "x" },
        .{ .src = head ++ "x = frame {opacity: 1.5}\n", .err = error.Malformed, .line = 3, .subject = "x" },
        .{ .src = head ++ "x = frame : b {\n  label {contents: 5}\n}\n", .err = error.TypeMismatch, .line = 4, .subject = "contents" },
    };
    for (cases) |c| {
        var diag: Diagnostics = .{};
        if (open(testing.allocator, c.src, &diag)) |o| {
            var opened = o;
            opened.deinit();
            std.debug.print("opened:\n{s}\n", .{c.src});
            return error.TestUnexpectedResult;
        } else |err| {
            errdefer std.debug.print("source:\n{s}\ngot {t} at line {d}: {s}\n", .{ c.src, err, diag.line, diag.subject() });
            try testing.expectEqual(c.err, err);
            try testing.expectEqual(c.line, diag.line);
            try testing.expectEqualStrings(c.subject, diag.subject());
        }
    }
}

test "an instance overrides any child of its component, not only the first" {
    const text =
        \\kannwas 2
        \\
        \\card = frame {
        \\  width: 200,
        \\  height: 100
        \\
        \\  title = text {width: 200, height: 20, contents: "Title"}
        \\
        \\  body = text {top: 30, width: 200, height: 20, contents: "Body"}
        \\}
        \\
        \\news = frame : card {
        \\  top: 300
        \\  body {contents: "Hello"}
        \\}
        \\
    ;
    var o = try openOk(text);
    defer o.deinit();
    try testing.expectEqualStrings("Hello", shapeNamed(&o.doc, "body", 1).text);
    try testing.expectEqualStrings("Title", shapeNamed(&o.doc, "title", 1).text);
    try testing.expectEqual(@as(f32, 330), shapeNamed(&o.doc, "body", 1).y);
    try testing.expectEqualStrings("Body", shapeNamed(&o.doc, "body", 0).text);

    // An edit to the first child adds its override, in the component's order.
    try o.doc.setText(shapeNamed(&o.doc, "title", 1).id, "News");
    const bytes = try saveToString(&o.doc, o.source);
    defer testing.allocator.free(bytes);
    try expectContains(bytes, "news = frame : card {\n  top: 300\n  title {contents: \"News\"}\n  body {contents: \"Hello\"}\n}\n");
    var r = try openOk(bytes);
    defer r.deinit();
    try testing.expectEqualStrings("News", shapeNamed(&r.doc, "title", 1).text);
    try testing.expectEqualStrings("Hello", shapeNamed(&r.doc, "body", 1).text);
}

test "short value forms open as full values and save in one form" {
    const text =
        \\kannwas 2
        \\
        \\x = frame {left: 12px, top: -2.5, width: 1e1, height: 4, fill: #FFF, stroke: #11223344}
        \\
        \\t = text {width: 10, height: 10, contents: "a\tb \"q\"\\", fill: none, align: .center}
        \\
    ;
    var o = try openOk(text);
    defer o.deinit();
    const x = shapeNamed(&o.doc, "x", 0);
    try testing.expectEqual(@as(f32, 12), x.x);
    try testing.expectEqual(@as(f32, -2.5), x.y);
    try testing.expectEqual(@as(f32, 10), x.w);
    try testing.expectEqual(document.Color.hex(0xFFFFFF), x.fill.?);
    try testing.expectEqual(document.Color{ .r = 0x11, .g = 0x22, .b = 0x33, .a = 0x44 }, x.stroke.?);
    const t = shapeNamed(&o.doc, "t", 0);
    try testing.expectEqualStrings("a\tb \"q\"\\", t.text);
    try testing.expect(t.fill == null);
    try testing.expectEqual(document.TextAlign.center, t.text_align);

    const bytes = try saveToString(&o.doc, o.source);
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings(
        \\kannwas 2
        \\
        \\x = frame {left: 12, top: -2.5, width: 10, height: 4, fill: #FFFFFF, stroke: #11223344}
        \\
        \\t = text {width: 10, height: 10, contents: "a\tb \"q\"\\", fill: none, align: .center}
        \\
    , bytes);
}

test "comments stay with what they precede when the design is edited" {
    const text =
        \\kannwas 2
        \\
        \\// Brand colors.
        \\colors = tokens {
        \\  // The darkest ink.
        \\  ink: #111111
        \\  // More to come.
        \\}
        \\
        \\// The card.
        \\card = frame {
        \\  // Kept wide for the title.
        \\  width: 300,
        \\  height: 200,
        \\  fill: colors.ink
        \\
        \\  // The heading.
        \\  title = text {width: 300, height: 20, contents: "Hi"}
        \\  // End of card.
        \\}
        \\
        \\// End of file.
        \\
    ;
    var o = try openOk(text);
    defer o.deinit();
    const untouched = try saveToString(&o.doc, o.source);
    defer testing.allocator.free(untouched);
    try testing.expectEqualStrings(text, untouched);

    (try o.doc.edit(shapeNamed(&o.doc, "card", 0).id)).h = 250;
    try o.doc.setText(shapeNamed(&o.doc, "title", 0).id, "Hello");
    const bytes = try saveToString(&o.doc, o.source);
    defer testing.allocator.free(bytes);
    const taller = try std.mem.replaceOwned(u8, testing.allocator, text, "height: 200", "height: 250");
    defer testing.allocator.free(taller);
    const want = try std.mem.replaceOwned(u8, testing.allocator, taller, "\"Hi\"", "\"Hello\"");
    defer testing.allocator.free(want);
    try testing.expectEqualStrings(want, bytes);
}

test "artboard edits keep the token references they did not change" {
    const text =
        \\kannwas 2
        \\
        \\colors = tokens {
        \\  paper: #F5F1EA
        \\}
        \\
        \\sizes = tokens {
        \\  wide: 1280
        \\}
        \\
        \\artboard {width: sizes.wide, height: 800, background: colors.paper}
        \\
    ;
    var o = try openOk(text);
    defer o.deinit();
    try testing.expectEqual(@as(f32, 1280), o.doc.width);
    try testing.expectEqual(@as(f32, 800), o.doc.height);
    try testing.expectEqual(document.Color.hex(0xF5F1EA), o.doc.background.?);

    o.doc.background = document.Color.hex(0x000000);
    const bytes = try saveToString(&o.doc, o.source);
    defer testing.allocator.free(bytes);
    try expectContains(bytes, "\nartboard {width: sizes.wide, height: 800, background: #000000}\n");

    // A design without an artboard gains one, first, once it differs.
    var plain = try openOk("kannwas 2\n\nx = frame {width: 1, height: 1}\n");
    defer plain.deinit();
    plain.doc.height = 900;
    const grown = try saveToString(&plain.doc, plain.source);
    defer testing.allocator.free(grown);
    try testing.expectEqualStrings("kannwas 2\n\nartboard {height: 900}\n\nx = frame {width: 1, height: 1}\n", grown);
}

test "a layer moved up beside one of the same name keeps its name in the editor" {
    const text =
        \\kannwas 2
        \\
        \\title = text {width: 100, height: 20, contents: "Top"}
        \\
        \\card = frame {
        \\  left: 50,
        \\  top: 60,
        \\  width: 300,
        \\  height: 200
        \\
        \\  title = text {left: 10, top: 10, width: 100, height: 20, contents: "Inner"}
        \\}
        \\
    ;
    var o = try openOk(text);
    defer o.deinit();
    try o.doc.remove(shapeNamed(&o.doc, "card", 0).id);

    const bytes = try saveToString(&o.doc, o.source);
    defer testing.allocator.free(bytes);
    try expectContains(bytes, "\ntitle-2 = text {\n  name: \"title\",\n  left: 60,\n  top: 70,\n");
    var r = try openOk(bytes);
    defer r.deinit();
    try testing.expectEqual(@as(usize, 2), r.doc.shapes.items.len);
    const inner = shapeNamed(&r.doc, "title", 1);
    try testing.expectEqualStrings("Inner", inner.text);
    try testing.expectEqual(@as(f32, 60), inner.x);
    try testing.expectEqual(@as(f32, 70), inner.y);
    try testing.expect(inner.parent == null);
    try testing.expectEqualStrings("Top", shapeNamed(&r.doc, "title", 0).text);
}

test "deleting part of an instance, then the instance, keeps only its other parts" {
    const text =
        \\kannwas 2
        \\
        \\card = frame {
        \\  width: 200,
        \\  height: 100
        \\
        \\  title = text {width: 200, height: 20, contents: "Title"}
        \\
        \\  body = text {top: 30, width: 200, height: 20, contents: "Body"}
        \\}
        \\
        \\news = frame : card {
        \\  top: 300
        \\  body {contents: "Hello"}
        \\}
        \\
    ;
    var o = try openOk(text);
    defer o.deinit();
    try o.doc.remove(shapeNamed(&o.doc, "title", 1).id);
    try o.doc.remove(shapeNamed(&o.doc, "news", 0).id);

    const bytes = try saveToString(&o.doc, o.source);
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.find(u8, bytes, "news") == null);
    var r = try openOk(bytes);
    defer r.deinit();
    // The component, its two children, and the instance's surviving body.
    try testing.expectEqual(@as(usize, 4), r.doc.shapes.items.len);
    const body = shapeNamed(&r.doc, "body", 1);
    try testing.expectEqualStrings("Hello", body.text);
    try testing.expectEqual(@as(f32, 330), body.y);
    try testing.expect(body.parent == null);
    try testing.expectEqualStrings("Title", shapeNamed(&r.doc, "title", 0).text);
}

test "deep nesting and runaway instances are refused, naming the layer" {
    var text: Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    const w = &text.writer;

    // Frames nested 65 deep: the innermost starts on line 67.
    try w.writeAll("kannwas 2\n");
    for (0..66) |i| try w.print("l{d} = frame {{\n", .{i});
    for (0..66) |_| try w.writeAll("}\n");
    var diag: Diagnostics = .{};
    try testing.expectError(error.Unsupported, open(testing.allocator, text.written(), &diag));
    try testing.expectEqual(@as(usize, 67), diag.line);
    try testing.expectEqualStrings("nesting too deep", diag.subject());

    // Each level holds ten instances of the one before, so a few lines
    // would expand to 111,111 layers at `l5`, on line 7.
    text.clearRetainingCapacity();
    try w.writeAll("kannwas 2\nl0 = frame {}\n");
    for (1..6) |level| {
        try w.print("l{d} = frame {{", .{level});
        for (0..10) |i| try w.print("a{d} = frame : l{d} {{}} ", .{ i, level - 1 });
        try w.writeAll("}\n");
    }
    try testing.expectError(error.Unsupported, open(testing.allocator, text.written(), &diag));
    try testing.expectEqual(@as(usize, 7), diag.line);
    try testing.expectEqualStrings("too many layers", diag.subject());

    // One level less opens.
    const four = text.written()[0..std.mem.find(u8, text.written(), "l5 =").?];
    var o = try openOk(four);
    defer o.deinit();
    try testing.expectEqual(@as(usize, 1 + 11 + 111 + 1111 + 11111), o.doc.shapes.items.len);
}

test "names too long for one line still save and reopen unchanged" {
    const long: []const u8 = &@as([100]u8, @splat('a'));
    const text = try std.mem.concat(testing.allocator, u8, &.{ "kannwas 2\n\n", long, " = frame {width: 1, height: 1}\n\ncopy = frame : ", long, " {left: 5}\n" });
    defer testing.allocator.free(text);
    var o = try openOk(text);
    defer o.deinit();
    try testing.expectEqualStrings(long, o.doc.shapes.items[0].name);
    try testing.expectEqual(@as(f32, 1), shapeNamed(&o.doc, "copy", 0).w);
    const bytes = try saveToString(&o.doc, o.source);
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings(text, bytes);
}

/// Whether `a` sorts before `b`, for comparing layers regardless of the
/// order a save writes them in.
fn shapeLess(_: void, a: document.Shape, b: document.Shape) bool {
    const o = std.mem.order(u8, a.name, b.name);
    if (o != .eq) return o == .lt;
    const t = std.mem.order(u8, a.text, b.text);
    if (t != .eq) return t == .lt;
    if (@round(a.x) != @round(b.x)) return a.x < b.x;
    if (@round(a.y) != @round(b.y)) return a.y < b.y;
    if (@backingInt(a.kind) != @backingInt(b.kind)) return @backingInt(a.kind) < @backingInt(b.kind);
    // Copies can match in all of the above; order them by the rest.
    for ([_][2]f32{
        .{ a.w, b.w },                         .{ a.h, b.h },
        .{ a.stroke_width, b.stroke_width },   .{ a.opacity, b.opacity },
        .{ a.corner_radius, b.corner_radius }, .{ a.font_size, b.font_size },
    }) |p| if (p[0] != p[1]) return p[0] < p[1];
    const keys = [_][2]u64{
        .{ colorKey(a.fill), colorKey(b.fill) },
        .{ colorKey(a.stroke), colorKey(b.stroke) },
        .{ @backingInt(a.text_align), @backingInt(b.text_align) },
        .{ @intFromBool(a.visible), @intFromBool(b.visible) },
        .{ @intFromBool(a.locked), @intFromBool(b.locked) },
    };
    for (keys) |p| if (p[0] != p[1]) return p[0] < p[1];
    return false;
}

fn colorKey(c: ?document.Color) u64 {
    const x = c orelse return 0;
    return 1 + (@as(u64, x.r) << 24 | @as(u64, x.g) << 16 | @as(u64, x.b) << 8 | x.a);
}

/// Checks that `b`, reopened from a save of `a`, shows the same artboard and
/// the same visible layers with every field equal. Positions may differ by
/// rounding, since files store them relative to their parent.
fn expectSameVisible(a: *const Document, b: *const Document) !void {
    try testing.expectEqual(a.width, b.width);
    try testing.expectEqual(a.height, b.height);
    try testing.expectEqual(a.background, b.background);
    var lists: [2]std.ArrayList(document.Shape) = .{ .empty, .empty };
    defer for (&lists) |*l| l.deinit(testing.allocator);
    for ([_]*const Document{ a, b }, &lists) |d, *l| {
        for (d.shapes.items) |sh| if (sh.visible) try l.append(testing.allocator, sh);
        std.mem.sort(document.Shape, l.items, {}, shapeLess);
    }
    try testing.expectEqual(lists[0].items.len, lists[1].items.len);
    for (lists[0].items, lists[1].items) |x, y| {
        errdefer std.debug.print("layer \"{s}\" differs\n", .{x.name});
        // A copy of an instance still names its component until it is
        // read back as the plain layer it saves as; that draws nothing.
        inline for (document.Shape.strings ++ .{"image"}) |f| if (comptime !std.mem.eql(u8, f, "component")) try testing.expectEqualStrings(@field(x, f), @field(y, f));
        try testing.expectApproxEqAbs(x.x, y.x, 1e-2);
        try testing.expectApproxEqAbs(x.y, y.y, 1e-2);
        var xs = x;
        var ys = y;
        inline for (.{ &xs, &ys }) |sh| {
            inline for (document.Shape.strings ++ .{"image"}) |f| @field(sh, f) = "";
            sh.id = 0;
            sh.parent = null;
            sh.x = 0;
            sh.y = 0;
        }
        try testing.expectEqual(xs, ys);
    }
}

/// A design with tokens, an artboard, a two-part component and a frame of
/// instances, written as `save` writes it.
const rich =
    \\kannwas 2
    \\
    \\colors = tokens {
    \\  ink: #111111,
    \\  paper: #FAFAFA
    \\}
    \\
    \\artboard {width: 800, height: 600, background: colors.paper}
    \\
    \\// A two-part card.
    \\card = frame {
    \\  width: 200,
    \\  height: 100,
    \\  fill: colors.ink
    \\
    \\  title = text {width: 200, height: 20, contents: "Title"}
    \\
    \\  body = text {top: 30, width: 200, height: 20, contents: "Body"}
    \\}
    \\
    \\page = frame {
    \\  left: 300,
    \\  width: 400,
    \\  height: 500
    \\
    \\  first = frame : card {
    \\    top: 10
    \\    title {contents: "First"}
    \\  }
    \\
    \\  second = frame : card {
    \\    top: 200
    \\    body {contents: "Second"}
    \\  }
    \\}
    \\
;

/// Edits `rich` through every kind of change a save merges: a deleted
/// instance, an override, a moved frame, a new layer, a component edit, the
/// artboard, a deleted component part and a duplicated instance.
fn editRich(doc: *Document) !void {
    const card_title = shapeNamed(doc, "title", 0).id;
    const card_body = shapeNamed(doc, "body", 0).id;
    const first = shapeNamed(doc, "first", 0).id;
    const second = shapeNamed(doc, "second", 0).id;
    const second_body = shapeNamed(doc, "body", 2).id;
    try doc.remove(first);
    try doc.setText(second_body, "Changed");
    try doc.moveBy(shapeNamed(doc, "page", 0).id, 5, 5);
    _ = try doc.addShape(.ellipse, 10, 20, 30, 40);
    (try doc.edit(card_title)).font_size = 30;
    doc.background = document.Color.hex(0x000000);
    try doc.remove(card_body);
    try doc.select(second);
    try doc.duplicateSelection();
}

test "a save that fails part way leaves the design to save in full on retry" {
    var o = try openOk(rich);
    defer o.deinit();
    const untouched = try saveToString(&o.doc, o.source);
    defer testing.allocator.free(untouched);
    try testing.expectEqualStrings(rich, untouched);
    try editRich(&o.doc);
    const want = try saveToString(&o.doc, o.source);
    defer testing.allocator.free(want);
    // Every change reaches the file.
    var r = try openOk(want);
    defer r.deinit();
    try testing.expectEqual(document.Color.hex(0x000000), r.doc.background.?);
    try testing.expect(!shapeNamed(&r.doc, "body", 0).visible);
    try testing.expectEqual(@as(f32, 30), shapeNamed(&r.doc, "title", 0).font_size);
    // The deleted instance's parts stay as plain layers where they were.
    const kept = shapeNamed(&r.doc, "title", 1);
    try testing.expectEqualStrings("First", kept.text);
    try testing.expectEqual(@as(f32, 305), kept.x);
    try testing.expectEqual(@as(f32, 15), kept.y);
    try testing.expectEqual(shapeNamed(&r.doc, "page", 0).id, kept.parent.?);
    // The other instance keeps its override and shows the component's edit.
    try testing.expectEqualStrings("Changed", shapeNamed(&r.doc, "body", 2).text);
    try testing.expect(shapeNamed(&r.doc, "body", 2).visible);
    try testing.expectEqual(@as(f32, 30), shapeNamed(&r.doc, "title", 2).font_size);
    try testing.expectEqual(@as(f32, 205), shapeNamed(&r.doc, "second", 0).y);
    // The copy of it and the new ellipse.
    try testing.expectEqual(@as(f32, 221), shapeNamed(&r.doc, "second", 1).y);
    try testing.expectEqualStrings("Changed", shapeNamed(&r.doc, "body", 3).text);
    try testing.expectEqual(@as(f32, 40), shapeNamed(&r.doc, "Ellipse 11", 0).h);

    // Out of memory at every allocation the save makes.
    var k: usize = 0;
    while (true) : (k += 1) {
        var fa: testing.FailingAllocator = .init(testing.allocator, .{});
        var f = try open(fa.allocator(), rich, null);
        defer f.deinit();
        try editRich(&f.doc);
        fa.fail_index = fa.alloc_index + k;
        var out: Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        const failed = if (save(&f.doc, f.source, &out.writer)) false else |err| blk: {
            try testing.expectEqual(error.OutOfMemory, err);
            break :blk true;
        };
        fa.fail_index = std.math.maxInt(usize);
        const bytes = try saveToString(&f.doc, f.source);
        defer testing.allocator.free(bytes);
        testing.expectEqualStrings(want, bytes) catch |err| {
            std.debug.print("after failing allocation {d}\n", .{k});
            return err;
        };
        if (!failed) break;
    }
    try testing.expect(k > 0);

    // A writer that fills up at any point.
    var buf: [4096]u8 = undefined;
    var n: usize = 0;
    while (n < want.len) : (n += 7) {
        var f = try openOk(rich);
        defer f.deinit();
        try editRich(&f.doc);
        var w: Io.Writer = .fixed(buf[0..n]);
        try testing.expectError(error.WriteFailed, save(&f.doc, f.source, &w));
        const bytes = try saveToString(&f.doc, f.source);
        defer testing.allocator.free(bytes);
        try testing.expectEqualStrings(want, bytes);
    }
}

test "random edits with a save after each reopen as the design that was saved" {
    const names = [_][]const u8{ "title", "page", "card", "second", "New \"frame\" ü", "artboard" };
    const texts = [_][]const u8{ "", "Hello", "Zeile 1\nZeile 2", "\"quoted\" \\ and\ttab" };
    var seed: u64 = 0;
    while (seed < 40) : (seed += 1) {
        var random: std.Random.DefaultPrng = .init(seed);
        const rand = random.random();
        var o = try openOk(rich);
        defer o.deinit();
        // The component's own layers change what every instance shows when
        // reopened, so the edits leave them alone.
        const component = [_]document.Id{ o.doc.shapes.items[0].id, o.doc.shapes.items[1].id, o.doc.shapes.items[2].id };

        for (0..20) |step| {
            errdefer std.debug.print("seed {d}, step {d}\n", .{ seed, step });
            const len = o.doc.shapes.items.len;
            const target = if (len == 0) null else o.doc.shapes.items[rand.uintLessThan(usize, len)];
            const free = if (target) |t| std.mem.findScalar(document.Id, &component, t.id) == null else false;
            switch (rand.uintLessThan(u8, 10)) {
                0 => if (free and target.?.kind == .text) try o.doc.setText(target.?.id, texts[rand.uintLessThan(usize, texts.len)]),
                1 => if (free) try o.doc.setName(target.?.id, names[rand.uintLessThan(usize, names.len)]),
                2 => if (free) {
                    const sh = try o.doc.edit(target.?.id);
                    switch (rand.uintLessThan(u8, 8)) {
                        0 => sh.fill = if (rand.boolean()) null else document.Color.hex(rand.int(u24)),
                        1 => sh.stroke = .{ .r = rand.int(u8), .g = rand.int(u8), .b = rand.int(u8), .a = rand.int(u8) },
                        2 => sh.stroke_width = @floatFromInt(rand.uintLessThan(u8, 8)),
                        3 => sh.opacity = @as(f32, @floatFromInt(rand.uintAtMost(u8, 8))) / 8,
                        4 => sh.w = @floatFromInt(rand.uintLessThan(u16, 500)),
                        5 => if (sh.kind == .rect) {
                            sh.corner_radius = @floatFromInt(rand.uintLessThan(u8, 20));
                        } else if (sh.kind == .text) {
                            sh.font_size = @floatFromInt(rand.intRangeAtMost(u8, 8, 40));
                            sh.text_align = rand.enumValue(document.TextAlign);
                        },
                        6 => sh.visible = !sh.visible,
                        else => sh.locked = !sh.locked,
                    }
                },
                3 => if (free) try o.doc.moveBy(target.?.id, @floatFromInt(rand.intRangeAtMost(i8, -50, 50)), 0.5),
                4 => if (free) try o.doc.remove(target.?.id),
                5 => _ = try o.doc.addShape(rand.enumValue(document.Kind), 10, 10, 50, 30),
                6 => if (free) {
                    try o.doc.select(target.?.id);
                    try o.doc.duplicateSelection();
                },
                7 => _ = try o.doc.undo(),
                8 => _ = try o.doc.redo(),
                else => if (free) try o.doc.moveToIndex(target.?.id, rand.uintAtMost(usize, len)),
            }

            const bytes = try saveToString(&o.doc, o.source);
            defer testing.allocator.free(bytes);
            var r = try openOk(bytes);
            defer r.deinit();
            errdefer std.debug.print("{s}\n", .{bytes});
            try expectSameVisible(&o.doc, &r.doc);
            // Saving what was reopened changes nothing.
            const again = try saveToString(&r.doc, r.source);
            defer testing.allocator.free(again);
            try testing.expectEqualStrings(bytes, again);
        }
    }
}

test "a layer added after undoing a saved one is saved as itself" {
    var o = try openOk(rich);
    defer o.deinit();
    _ = try o.doc.addShape(.ellipse, 10, 20, 30, 40);
    const first = try saveToString(&o.doc, o.source);
    defer testing.allocator.free(first);
    _ = try o.doc.undo();
    // The new layer reuses the undone layer's id.
    const id = try o.doc.addShape(.text, 50, 60, 70, 80);
    try o.doc.setText(id, "Hello");

    const bytes = try saveToString(&o.doc, o.source);
    defer testing.allocator.free(bytes);
    var r = try openOk(bytes);
    defer r.deinit();
    try expectSameVisible(&o.doc, &r.doc);
    try testing.expect(std.mem.find(u8, bytes, "ellipse") == null);
}
