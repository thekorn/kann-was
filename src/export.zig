//! `kann-was-cli export`: writes a page of a design to an SVG or PNG file, as
//! the editor exports designs and layers. It needs no window or terminal.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const ui = @import("nanoui").ui;
const app_mod = @import("app.zig");
const App = app_mod.App;
const cli = @import("cli.zig");
const terminal = @import("terminal.zig");

const usage =
    \\Usage: kann-was-cli export DESIGN [PAGE] FILE [--scale N]
    \\
    \\Writes a page of a design to a file, cut to its artboard and see-through
    \\where that has no background.
    \\
    \\  DESIGN             a .kw design, or a Figma .fig file
    \\  PAGE               the page's title; the first page without it
    \\  FILE               the file to write or replace; its name ends in .svg or
    \\                     .png, which picks the format
    \\  --scale N          how many pixels a design unit gets in a .png: 1, 2 or
    \\                     3; 2 without it
    \\
;

const Options = struct {
    design: []const u8,
    page: ?[]const u8 = null,
    file: []const u8,
    format: enum { svg, png },
    /// Pixels a design unit in a PNG.
    scale: u8 = 2,
};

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
    const size = write(&state, opts) catch |e| cli.fatal(io, "couldn't export {s}: {t}", .{ opts.file, e });
    var buf: [256]u8 = undefined;
    var w = Io.File.stdout().writerStreaming(io, &buf);
    try w.interface.print("Exported {s}", .{opts.file});
    if (size) |s| try w.interface.print(" ({d} × {d})", .{ s[0], s[1] });
    try w.interface.writeAll("\n");
    try w.interface.flush();
}

fn parse(args: []const [:0]const u8) ?Options {
    var names: [3][]const u8 = undefined;
    var count: usize = 0;
    var scale: ?u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--scale")) {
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
    const svg = std.ascii.endsWithIgnoreCase(file, ".svg");
    if (!svg and !std.ascii.endsWithIgnoreCase(file, ".png")) return null;
    if (svg and scale != null) return null;
    return .{
        .design = names[0],
        .page = if (count == 3) names[1] else null,
        .file = file,
        .format = if (svg) .svg else .png,
        .scale = scale orelse 2,
    };
}

/// Writes the page shown in `app`. Returns the size of a PNG in pixels.
fn write(app: *App, opts: Options) !?[2]usize {
    // Wrapped text moves layers and makes frames taller, and fonts measure it.
    var t: ui.Tester = undefined;
    try t.init(app.gpa, .init(app, App.reflow), .{ .width = 1, .height = 1, .scale = 1 });
    t.deinit();
    switch (opts.format) {
        .svg => {
            try app_mod.writeSvg(app.io, app.gpa, &app.doc, opts.file);
            return null;
        },
        .png => return try app_mod.writePng(app.io, app.gpa, &app.doc, null, opts.scale, opts.file),
    }
}

// ---- tests ---------------------------------------------------------------

const testing = std.testing;

test "export takes a design, a page and last the file, whose name picks the format" {
    const png = parse(&.{ "--scale", "3", "a.kw", "Sign in", "out/b.PNG" }).?;
    try testing.expectEqualStrings("a.kw", png.design);
    try testing.expectEqualStrings("Sign in", png.page.?);
    try testing.expectEqualStrings("out/b.PNG", png.file);
    try testing.expectEqual(.png, png.format);
    try testing.expectEqual(3, png.scale);
    try testing.expectEqual(2, parse(&.{ "a.kw", "b.png" }).?.scale);
    const svg = parse(&.{ "a.kw", "b.svg" }).?;
    try testing.expectEqual(null, svg.page);
    try testing.expectEqual(.svg, svg.format);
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
        &.{ "a.kw", "b.png", "--frame", "card" },
    }) |bad| try testing.expectEqual(null, parse(bad));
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
    try testing.expectEqual([2]usize{ 120, 200 }, (try write(&app, .{ .design = "", .file = png_path, .format = .png, .scale = 1 })).?);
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
    try testing.expectEqual(null, try write(&app, .{ .design = "", .file = svg_path, .format = .svg }));
    const text = try tmp.dir.readFileAlloc(testing.io, "two.svg", gpa, .unlimited);
    defer gpa.free(text);
    try testing.expect(std.mem.find(u8, text, "viewBox=\"0 0 120 200\"") != null);
}
