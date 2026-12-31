//! kann-was-cli: works with designs from the command line. `terminal` draws a
//! page (terminal.zig), `export` writes one to a file (export.zig), and
//! `--list-frames` prints the paths of the frames.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const App = @import("app.zig").App;
const document = @import("document.zig");
const Document = document.Document;
const export_mod = @import("export.zig");
const log = @import("log.zig");
const mcp_read = @import("mcp_read.zig");
const source = @import("source.zig");
const terminal = @import("terminal.zig");

/// As in the editor (main.zig), so that `log.silence` covers nanoui too.
pub const std_options: std.Options = .{ .logFn = log.logFn };

const usage =
    \\Usage: kann-was-cli terminal DESIGN [PAGE] [OPTIONS]
    \\       kann-was-cli export DESIGN [PAGE] FILE [--frame PATH] [--scale N]
    \\       kann-was-cli export DESIGN FOLDER --all [--format F] [--scale N]
    \\       kann-was-cli --list-frames DESIGN [PAGE]
    \\
    \\  terminal           draw a page of the design in the terminal;
    \\                     kann-was-cli terminal --help lists the options
    \\  export             write a page of the design, or a frame on it, to FILE,
    \\                     or every page into FOLDER, as SVG or PNG;
    \\                     kann-was-cli export --help says more
    \\  --list-frames      print the path of every frame on the page, one a line;
    \\                     without PAGE, those of every page under its title
    \\
    \\  DESIGN             a .kw design, or a Figma .fig file
    \\  PAGE               the page's title
    \\
;

/// What to list the frames of.
const Options = struct {
    design: []const u8,
    page: ?[]const u8 = null,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = (try init.minimal.args.toSlice(init.arena.allocator()))[1..];
    if (args.len > 0 and std.mem.eql(u8, args[0], "terminal")) return terminal.run(init, args[1..]);
    if (args.len > 0 and std.mem.eql(u8, args[0], "export")) return export_mod.run(init, args[1..]);
    for (args) |arg| if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h"))
        return Io.File.stdout().writeStreamingAll(io, usage);
    const opts = parse(args) orelse {
        try Io.File.stderr().writeStreamingAll(io, usage);
        std.process.exit(2);
    };
    if (comptime builtin.os.tag == .windows) fatal(io, "Windows isn't supported yet", .{});

    var state = try App.init(init.gpa, io);
    defer state.deinit();
    _ = terminal.load(&state, opts.design) orelse std.process.exit(1);
    if (opts.page) |title| state.showPage(pageTitled(&state.doc, title) orelse unknownPage(io, &state.doc, title));
    var buf: [1024]u8 = undefined;
    var w = Io.File.stdout().writerStreaming(io, &buf);
    if (opts.page != null or state.doc.pageCount() == 1) {
        try writeFrames(&w.interface, &state, "");
    } else for (0..state.doc.pageCount()) |i| {
        state.showPage(i);
        try w.interface.print("{s}\n", .{state.doc.pageName(i)});
        try writeFrames(&w.interface, &state, "  ");
    }
    try w.interface.flush();
}

fn parse(args: []const [:0]const u8) ?Options {
    var list_frames = false;
    var design: ?[]const u8 = null;
    var page: ?[]const u8 = null;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--list-frames")) {
            list_frames = true;
        } else if (std.mem.startsWith(u8, arg, "--")) {
            return null;
        } else if (design == null) {
            design = arg;
        } else if (page == null) {
            page = arg;
        } else return null;
    }
    if (!list_frames) return null;
    return .{ .design = design orelse return null, .page = page };
}

pub fn fatal(io: Io, comptime format: []const u8, args: anytype) noreturn {
    var buf: [256]u8 = undefined;
    var w = Io.File.stderr().writerStreaming(io, &buf);
    w.interface.print("kann-was-cli: " ++ format ++ "\n", args) catch {};
    w.interface.flush() catch {};
    std.process.exit(1);
}

pub fn unknownPage(io: Io, doc: *const Document, title: []const u8) noreturn {
    var buf: [256]u8 = undefined;
    var w = Io.File.stderr().writerStreaming(io, &buf);
    w.interface.print("kann-was-cli: the design has no page \"{s}\". Its pages:\n", .{title}) catch {};
    for (0..doc.pageCount()) |i| w.interface.print("  {s}\n", .{doc.pageName(i)}) catch {};
    w.interface.flush() catch {};
    std.process.exit(1);
}

pub fn pageTitled(doc: *const Document, title: []const u8) ?usize {
    for (0..doc.pageCount()) |i| if (std.mem.eql(u8, doc.pageName(i), title)) return i;
    return null;
}

pub fn unknownFrame(io: Io, app: *App, path: []const u8) noreturn {
    var buf: [256]u8 = undefined;
    var w = Io.File.stderr().writerStreaming(io, &buf);
    w.interface.print("kann-was-cli: the page \"{s}\" has no frame \"{s}\". Its frames:\n", .{ app.doc.pageName(app.doc.page), path }) catch {};
    writeFrames(&w.interface, app, "  ") catch {};
    w.interface.flush() catch {};
    std.process.exit(1);
}

/// The frame at `path` on the page shown.
pub fn frameAt(app: *App, path: []const u8) ?document.Id {
    const s = app.doc.find(mcp_read.findPath(app.source, path) orelse return null) orelse return null;
    return if (s.kind == .rect) s.id else null;
}

/// Writes the path of each frame on the page shown on a line of its own,
/// after `indent`.
pub fn writeFrames(w: *Io.Writer, app: *App, indent: []const u8) Io.Writer.Error!void {
    for (app.doc.shapes.items) |s| if (s.kind == .rect) {
        try w.writeAll(indent);
        try writePath(w, app, s);
        try w.writeAll("\n");
    };
}

/// Writes the path `frameAt` finds `s` by.
fn writePath(w: *Io.Writer, app: *App, s: document.Shape) Io.Writer.Error!void {
    if (s.parent) |id| if (app.doc.find(id)) |parent| {
        try writePath(w, app, parent.*);
        try w.writeAll("/");
    };
    try w.writeAll(if (source.layerInfo(app.source, s.id)) |l| l.name else s.name);
}

// ---- tests ---------------------------------------------------------------

const testing = std.testing;

test "--list-frames takes a design and a page, in any order" {
    const o = parse(&.{ "--list-frames", "a.kw", "Sign in" }).?;
    try testing.expectEqualStrings("a.kw", o.design);
    try testing.expectEqualStrings("Sign in", o.page.?);
    try testing.expectEqual(null, parse(&.{ "a.kw", "--list-frames" }).?.page);
    for ([_][]const [:0]const u8{
        &.{},
        &.{"--list-frames"},
        // Without a command, there is nothing else to do with a design.
        &.{"a.kw"},
        &.{ "--list-frames", "a.kw", "b", "c" },
        &.{ "--list-frames", "a.kw", "--watch" },
    }) |bad| try testing.expectEqual(null, parse(bad));
}
