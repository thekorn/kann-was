//! `kann-was-cli export`: writes a page of a design, a frame on it or every
//! page to SVG or PNG files, as the editor exports designs and layers. It
//! needs no window or terminal.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const ui = @import("nanoui").ui;
const app_mod = @import("app.zig");
const App = app_mod.App;
const cli = @import("cli.zig");
const document = @import("document.zig");
const layer = @import("layer.zig");
const png = @import("png.zig");
const svg = @import("svg.zig");
const terminal = @import("terminal.zig");
const text_layout = @import("text_layout.zig");

const usage =
    \\Usage: kann-was-cli export DESIGN [PAGE] FILE [--frame PATH] [--scale N]
    \\       kann-was-cli export DESIGN FOLDER --all [--format F] [--scale N]
    \\
    \\Writes a page of a design to a file, cut to its artboard and see-through
    \\where that has no background.
    \\
    \\  DESIGN             a .kw design, or a Figma .fig file
    \\  PAGE               the page's title; the first page without it
    \\  FILE               the file to write or replace; its name ends in .svg or
    \\                     .png, which picks the format
    \\  --all              write every page into FOLDER, which is made if it isn't
    \\                     there, each to a file named after the page's title;
    \\                     files of the same names are replaced
    \\  --format F         what --all writes: png or svg; png without it
    \\  --frame PATH       write only this frame of the page, by itself on a
    \\                     transparent ground, with what it draws past its edges,
    \\                     such as a shadow; its path is its name in the design
    \\                     file, after those of the frames it is in, as
    \\                     card/actions; kann-was-cli --list-frames prints them
    \\  --scale N          how many pixels a design unit gets in a .png: 1, 2 or
    \\                     3; 2 without it
    \\
;

const Options = struct {
    design: []const u8,
    page: ?[]const u8 = null,
    /// With `all`, the folder.
    file: []const u8,
    format: Format,
    /// Write every page.
    all: bool = false,
    /// The path of the frame to write instead of the whole page.
    frame: ?[]const u8 = null,
    /// Pixels a design unit in a PNG.
    scale: u8 = 2,
};

const Format = enum { svg, png };

/// Runs the command with the `args` after its name.
pub fn run(init: std.process.Init, args: []const [:0]const u8) !void {
    const io = init.io;
    for (args) |arg| if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h"))
        return Io.File.stdout().writeStreamingAll(io, usage);
    const opts = parse(args) orelse {
        try Io.File.stderr().writeStreamingAll(io, usage);
        std.process.exit(2);
    };
    if (comptime builtin.os.tag == .windows) cli.fatal(io, "Windows isn't supported yet", .{});

    var state = try App.init(init.gpa, io);
    defer state.deinit();
    _ = terminal.load(&state, opts.design) orelse std.process.exit(1);
    if (opts.page) |title| state.showPage(cli.pageTitled(&state.doc, title) orelse cli.unknownPage(io, &state.doc, title));
    const frame = if (opts.frame) |path| cli.frameAt(&state, path) orelse cli.unknownFrame(io, &state, path) else null;
    if (!opts.all) return writeAndSay(&state, opts, frame);

    Io.Dir.cwd().createDirPath(io, opts.file) catch |e| cli.fatal(io, "couldn't make the folder {s}: {t}", .{ opts.file, e });
    const arena = init.arena.allocator();
    for (try fileNames(arena, &state.doc, opts.format), 0..) |name, i| {
        state.showPage(i);
        var page = opts;
        page.file = try Io.Dir.path.join(arena, &.{ opts.file, name });
        try writeAndSay(&state, page, null);
    }
}

/// Writes one file as `write` does and says so, or ends the program and says
/// why it can't.
fn writeAndSay(app: *App, opts: Options, frame: ?document.Id) !void {
    const size = write(app, opts, frame) catch |e| cli.fatal(app.io, "couldn't export {s}: {t}", .{ opts.file, e });
    var buf: [256]u8 = undefined;
    var w = Io.File.stdout().writerStreaming(app.io, &buf);
    try w.interface.print("Exported {s}", .{opts.file});
    if (size) |s| try w.interface.print(" ({d} × {d})", .{ s[0], s[1] });
    try w.interface.writeAll("\n");
    try w.interface.flush();
}

/// What each page of `doc` is written to in a folder: its title with an
/// extension. Titles can differ only in what a file's name can't hold, or in
/// case, which some systems ignore; the later page then gets a number.
fn fileNames(arena: std.mem.Allocator, doc: *const document.Document, format: Format) ![]const []const u8 {
    const names = try arena.alloc([]const u8, doc.pageCount());
    for (names, 0..) |*name, i| {
        const title = try arena.dupe(u8, doc.pageName(i));
        app_mod.cleanFileName(title);
        name.* = try arena.print("{s}.{t}", .{ title, format });
        var n: usize = 2;
        while (for (names[0..i]) |other| {
            if (std.ascii.eqlIgnoreCase(other, name.*)) break true;
        } else false) : (n += 1) name.* = try arena.print("{s} {d}.{t}", .{ title, n, format });
    }
    return names;
}

fn parse(args: []const [:0]const u8) ?Options {
    var names: [3][]const u8 = undefined;
    var count: usize = 0;
    var all = false;
    var format: ?Format = null;
    var frame: ?[]const u8 = null;
    var scale: ?u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--all")) {
            all = true;
        } else if (std.mem.eql(u8, arg, "--format")) {
            i += 1;
            if (i == args.len) return null;
            format = std.meta.stringToEnum(Format, args[i]) orelse return null;
        } else if (std.mem.eql(u8, arg, "--frame")) {
            i += 1;
            if (i == args.len) return null;
            frame = args[i];
        } else if (std.mem.eql(u8, arg, "--scale")) {
            i += 1;
            if (i == args.len) return null;
            scale = std.fmt.parseInt(u8, args[i], 10) catch return null;
            if (scale.? < 1 or scale.? > 3) return null;
        } else if (std.mem.startsWith(u8, arg, "--") or count == names.len) {
            return null;
        } else {
            names[count] = arg;
            count += 1;
        }
    }
    if (count < 2) return null;
    const file = names[count - 1];
    if (all) {
        if (count == 3 or frame != null) return null;
        format = format orelse .png;
    } else {
        // The file's name says it.
        if (format != null) return null;
        format = if (std.ascii.endsWithIgnoreCase(file, ".svg")) .svg else if (std.ascii.endsWithIgnoreCase(file, ".png")) .png else return null;
    }
    if (format == .svg and scale != null) return null;
    return .{
        .design = names[0],
        .page = if (count == 3) names[1] else null,
        .file = file,
        .format = format.?,
        .all = all,
        .frame = frame,
        .scale = scale orelse 2,
    };
}

/// Writes `frame` of the page shown in `app`, or all of the page without it.
/// Returns the size of a PNG in pixels.
fn write(app: *App, opts: Options, frame: ?document.Id) !?[2]usize {
    // Wrapped text moves layers and makes frames taller, and fonts measure it.
    var t: ui.Tester = undefined;
    try t.init(app.gpa, .init(app, App.reflow), .{ .width = 1, .height = 1, .scale = 1 });
    t.deinit();
    switch (opts.format) {
        .svg => {
            if (frame) |id| try writeFrameSvg(app, id, opts.file) else try app_mod.writeSvg(app.io, app.gpa, &app.doc, opts.file);
            return null;
        },
        .png => return try app_mod.writePng(app.io, app.gpa, &app.doc, frame, opts.scale, opts.file),
    }
}

fn writeFrameSvg(app: *App, id: document.Id, path: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // Painted to see how far past its box it draws: the SVG shows what a PNG
    // of it does.
    const painted = try png.render(a, &app.doc, id, 2);
    const part = try layer.only(a, &app.doc, id);
    var out: Io.Writer.Allocating = .init(a);
    try svg.writeView(a, &out.writer, &part, painted.view, 1, .{ .width = text_layout.estimate });
    try Io.Dir.cwd().writeFile(app.io, .{ .sub_path = path, .data = out.written() });
}

// ---- tests ---------------------------------------------------------------

const testing = std.testing;

test "export takes a design, a page and last the file, whose name picks the format" {
    const full = parse(&.{ "--scale", "3", "a.kw", "--frame", "card/ok", "Sign in", "out/b.PNG" }).?;
    try testing.expectEqualStrings("a.kw", full.design);
    try testing.expectEqualStrings("Sign in", full.page.?);
    try testing.expectEqualStrings("out/b.PNG", full.file);
    try testing.expectEqual(.png, full.format);
    try testing.expectEqualStrings("card/ok", full.frame.?);
    try testing.expectEqual(3, full.scale);
    try testing.expectEqual(2, parse(&.{ "a.kw", "b.png" }).?.scale);
    const short = parse(&.{ "a.kw", "b.svg" }).?;
    try testing.expectEqual(null, short.page);
    try testing.expectEqual(null, short.frame);
    try testing.expectEqual(.svg, short.format);
    for ([_][]const [:0]const u8{
        &.{},
        &.{"a.png"},
        // The file is missing, which must not write over the design.
        &.{"a.kw"},
        &.{ "a.kw", "Sign in" },
        &.{ "a.kw", "b.kw" },
        &.{ "a.kw", "b.jpg" },
        &.{ "a.kw", "Sign in", "again", "b.png" },
        &.{ "a.kw", "b.png", "--scale" },
        &.{ "a.kw", "b.png", "--scale", "0" },
        &.{ "a.kw", "b.png", "--scale", "4" },
        // An SVG has no pixels.
        &.{ "a.kw", "b.svg", "--scale", "2" },
        &.{ "a.kw", "b.png", "--frame" },
        &.{ "a.kw", "b.png", "--width", "80" },
        // The file's name picks the format, and --all takes a folder only.
        &.{ "a.kw", "b.png", "--format", "png" },
        &.{ "a.kw", "--all" },
        &.{ "a.kw", "Sign in", "out", "--all" },
        &.{ "a.kw", "out", "--all", "--frame", "card" },
        &.{ "a.kw", "out", "--all", "--format" },
        &.{ "a.kw", "out", "--all", "--format", "jpg" },
        &.{ "a.kw", "out", "--all", "--format", "svg", "--scale", "2" },
    }) |bad| try testing.expectEqual(null, parse(bad));

    const all = parse(&.{ "a.kw", "--all", "out", "--scale", "1" }).?;
    try testing.expect(all.all and !short.all);
    try testing.expectEqualStrings("out", all.file);
    try testing.expectEqual(.png, all.format);
    try testing.expectEqual(1, all.scale);
    try testing.expectEqual(.svg, parse(&.{ "--format", "svg", "--all", "a.kw", "out" }).?.format);
}

test "every page has a file of its own, named after its title" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const design =
        \\kannwas 2
        \\page "Sign in" {}
        \\page "Flow / Step 1" {}
        \\page "Flow - Step 1" {}
        \\page "sign in" {}
        \\page "Sign in 2" {}
        \\page "Café" {}
        \\
    ;
    var opened = try @import("storage.zig").open(testing.allocator, design, null);
    defer opened.deinit();
    const names = try fileNames(arena.allocator(), &opened.doc, .svg);
    for ([_][]const u8{ "Sign in.svg", "Flow - Step 1.svg", "Flow - Step 1 2.svg", "sign in 2.svg", "Sign in 2 2.svg", "Café.svg" }, names) |want, name|
        try testing.expectEqualStrings(want, name);

    var plain = try @import("storage.zig").open(testing.allocator, "kannwas 2\n", null);
    defer plain.deinit();
    try testing.expectEqualStrings("Page 1.png", (try fileNames(arena.allocator(), &plain.doc, .png))[0]);
}

test "the page shown is written, with its layers where wrapped text puts them" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var app = try App.init(gpa, testing.io);
    defer app.deinit();
    const design =
        \\kannwas 2
        \\page "One" {
        \\  artboard {width: 10, height: 10, background: #FF0000}
        \\}
        \\page "Two" {
        \\  artboard {width: 120, height: 200, background: #00FF00}
        \\  card = frame {
        \\    left: 10, top: 0, width: 100, height: 60, reflow: true
        \\    words = text {width: 100, height: 20, font-size: 16, wrap: true, contents: "Far more words than fit on the one line there is room for"}
        \\    bar = frame {left: 0, top: 20, width: 100, height: 40, fill: #0000FF}
        \\  }
        \\}
        \\
    ;
    app.replaceDocument(try @import("storage.zig").open(gpa, design, null), null);
    app.showPage(1);
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const png_path = try std.mem.print(&buf, ".zig-cache/tmp/{s}/two.png", .{tmp.sub_path});
    try testing.expectEqual([2]usize{ 120, 200 }, (try write(&app, .{ .design = "", .file = png_path, .format = .png, .scale = 1 }, null)).?);
    const bytes = try tmp.dir.readFileAlloc(testing.io, "two.png", gpa, .unlimited);
    defer gpa.free(bytes);
    const picture = try ui.decodeImage(gpa, bytes, 4096);
    defer picture.deinit(gpa);
    const px = picture.pixels();
    const bar = app.doc.find(app.doc.shapes.items[2].id).?;
    // Two lines or more push the bar down from 20.
    try testing.expect(bar.y >= 36);
    const middle: usize = @intFromFloat(bar.y + bar.h / 2);
    try testing.expectEqual([4]u8{ 255, 0, 0, 255 }, px.bgra[(middle * px.width + 60) * 4 ..][0..4].*);
    try testing.expectEqual([4]u8{ 0, 255, 0, 255 }, px.bgra[(199 * px.width + 119) * 4 ..][0..4].*);

    const svg_path = try std.mem.print(&buf, ".zig-cache/tmp/{s}/two.svg", .{tmp.sub_path});
    try testing.expectEqual(null, try write(&app, .{ .design = "", .file = svg_path, .format = .svg }, null));
    const text = try tmp.dir.readFileAlloc(testing.io, "two.svg", gpa, .unlimited);
    defer gpa.free(text);
    try testing.expect(std.mem.find(u8, text, "viewBox=\"0 0 120 200\"") != null);
}

test "a frame is written alone, as an SVG of what its PNG shows" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var app = try App.init(gpa, testing.io);
    defer app.deinit();
    // card clips tag, and over lies on it. The child of tag sticks out 5 to
    // its left, and plain has an edge within a pixel.
    const design =
        \\kannwas 2
        \\artboard {width: 200, height: 200, background: #00FF00}
        \\card = frame {
        \\  left: 20, top: 20, width: 50, height: 50, clip: true
        \\  tag = frame {
        \\    left: 10, top: 10, width: 80, height: 30, fill: #0000FF
        \\    dot = frame {left: -5, top: 10, width: 10, height: 10, fill: #FF0000}
        \\  }
        \\  plain = frame {left: 0, top: 0, width: 40.3, height: 20, fill: #111111}
        \\}
        \\over = frame {left: 0, top: 0, width: 200, height: 200, fill: #FFFF00}
        \\
    ;
    app.replaceDocument(try @import("storage.zig").open(gpa, design, null), null);
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const png_path = try std.mem.print(&buf, ".zig-cache/tmp/{s}/tag.png", .{tmp.sub_path});
    try testing.expectEqual([2]usize{ 255, 90 }, (try write(&app, .{ .design = "", .file = png_path, .format = .png, .scale = 3 }, cli.frameAt(&app, "card/tag").?)).?);

    const svg_path = try std.mem.print(&buf, ".zig-cache/tmp/{s}/a.svg", .{tmp.sub_path});
    for ([_]struct { []const u8, []const u8 }{
        .{ "card/tag", "width=\"85\" height=\"30\" viewBox=\"25 30 85 30\"" },
        .{ "card/plain", "width=\"40.3\" height=\"20\" viewBox=\"20 20 40.3 20\"" },
    }) |case| {
        const path, const size = case;
        _ = try write(&app, .{ .design = "", .file = svg_path, .format = .svg }, cli.frameAt(&app, path).?);
        const text = try tmp.dir.readFileAlloc(testing.io, "a.svg", gpa, .unlimited);
        defer gpa.free(text);
        try testing.expect(std.mem.find(u8, text, size) != null);
        // Neither the artboard, what lies over it nor the clip of card.
        for ([_][]const u8{ "#00ff00", "#ffff00", "clip" }) |other| try testing.expectEqual(null, std.mem.find(u8, text, other));
    }
}
