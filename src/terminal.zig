//! `kann-was-cli terminal`: draws one page of a design, or a frame on it, in
//! the terminal it runs in, with the kitty graphics protocol, which Rex,
//! Ghostty, kitty and other terminals understand
//! (https://sw.kovidgoyal.net/kitty/graphics-protocol/).
//!
//! The page is painted offscreen by the editor's own renderer (`render.zig`)
//! at the size it takes in the terminal, so it is as sharp as on the canvas,
//! and cut to its artboard or to the frame. The pixels go to the terminal
//! inside the escape codes, not as a file, so it also works over SSH.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const posix = std.posix;
const flate = std.compress.flate;
const ui = @import("nanoui").ui;
const App = @import("app.zig").App;
const cli = @import("cli.zig");
const fatal = cli.fatal;
const frameAt = cli.frameAt;
const pageTitled = cli.pageTitled;
const canvas = @import("canvas.zig");
const render = @import("render.zig");
const log = @import("log.zig");
const mcp_desktop = @import("mcp_desktop.zig");
const rex_block = @import("rex_block.zig");

const usage =
    \\Usage: kann-was-cli terminal DESIGN [PAGE] [--frame PATH] [--width COLUMNS]
    \\                             [--watch] [--mcp]
    \\                             [--split DIRECTION [--size FRACTION]]
    \\       kann-was-cli terminal --rex-plugin
    \\
    \\Draws a page of a design in the terminal, which must support the kitty
    \\graphics protocol, as Rex, Ghostty and kitty do.
    \\
    \\  DESIGN             a .kw design, or a Figma .fig file
    \\  PAGE               the page's title; the first page without it
    \\  --frame PATH       draw only this frame of the page: its name in the design
    \\                     file, after those of the frames it is in, as
    \\                     card/actions; kann-was-cli --list-frames prints them
    \\  --width COLUMNS    draw the page this wide, however tall that makes it,
    \\                     instead of fitting all of it in the window
    \\  --watch            keep the page on the screen and draw it again whenever
    \\                     the design or a file it imports changes, until Ctrl+C;
    \\                     the left and right arrow keys switch pages
    \\  --mcp              like --watch, and let agents read and change the design
    \\                     over MCP meanwhile; they connect with kann-was-mcp
    \\  --split DIRECTION  watch the page in a new Rex pane instead of this one:
    \\                     right, left, down or up; in the block that
    \\                     --rex-plugin serves if Rex has it
    \\  --size FRACTION    how much of the space the new pane takes, from 0.2 to
    \\                     0.95; 0.5 without it
    \\  --rex-plugin       serve the block design.kann-was.show; for Rex to run,
    \\                     from rex.plugin in its init.lua
    \\
;

const Options = struct {
    design: []const u8,
    page: ?[]const u8 = null,
    /// The path of the frame to draw instead of the whole page.
    frame: ?[]const u8 = null,
    width: ?u16 = null,
    watch: bool = false,
    /// Watches too: agents have the design while the page is shown.
    mcp: bool = false,
    split: ?Direction = null,
    size: ?f32 = null,
};

/// Where a split puts the new pane.
const Direction = enum { right, left, down, up };

/// Runs the command with the `args` after its name.
pub fn run(init: std.process.Init, args: []const [:0]const u8) !void {
    const io = init.io;
    for (args) |arg| if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h"))
        return Io.File.stdout().writeStreamingAll(io, usage);
    if (comptime builtin.os.tag != .windows) if (args.len == 1 and std.mem.eql(u8, args[0], "--rex-plugin")) return rex_block.run(init);
    const opts = parse(args) orelse {
        try Io.File.stderr().writeStreamingAll(io, usage);
        std.process.exit(2);
    };
    if (comptime builtin.os.tag == .windows) fatal(io, "Windows isn't supported yet", .{});

    var state = try App.init(init.gpa, io);
    defer state.deinit();
    const files = load(&state, opts.design) orelse std.process.exit(1);
    if (opts.page) |title| state.showPage(pageTitled(&state.doc, title) orelse cli.unknownPage(io, &state.doc, title));
    if (opts.frame) |path| if (frameAt(&state, path) == null) cli.unknownFrame(io, &state, path);
    if (opts.split) |direction| return openSplit(init, opts, direction);

    const file = Io.Dir.openFileAbsolute(io, "/dev/tty", .{ .mode = .read_write }) catch
        fatal(io, "there is no terminal to draw in", .{});
    defer file.close(io);
    const tty: Tty = .{ .io = io, .file = file };
    var buf: [1024]u8 = undefined;
    // A query for one black pixel, which draws nothing, and the cell's size.
    const about = try tty.ask("\x1b_Gi=1,a=q,f=24,s=1,v=1;AAAA\x1b\\\x1b[16t", &buf);
    if (!std.mem.eql(u8, graphicsReply(about) orelse "", "OK"))
        fatal(io, "this terminal doesn't support the kitty graphics protocol; Rex, Ghostty and kitty do", .{});
    const cell = cellSize(about) orelse fatal(io, "this terminal doesn't say how large its cells are", .{});
    const window = tty.size() orelse fatal(io, "this terminal doesn't say how large it is", .{});
    // What agents' calls wake this with, to run them.
    var wake: [2]posix.fd_t = .{ -1, -1 };
    if (opts.mcp and std.c.pipe(&wake) != 0) return error.SystemResources;
    const server = if (opts.mcp) mcp_desktop.Server.start(init.gpa, &state, .{
        .runtime_dir = init.environ_map.get("XDG_RUNTIME_DIR"),
    }, .{ .own = wake[1] }) catch |e| fatal(io, "MCP access couldn't start: {t}", .{e}) else null;
    defer if (server) |s| s.stop();
    if (opts.watch or opts.mcp) return watch(init.gpa, &state, tty, opts, files, cell, server, wake[0]);

    var painter: Painter = undefined;
    try painter.init(init.gpa, &state);
    defer painter.deinit();
    const box = painter.boxOf(opts.frame);
    const columns = columnsFor(box.w / box.h, window, cell, opts.width);
    const pixels = try painter.draw(box, @as(f32, @floatFromInt(columns)) * cell.w);
    var image: Io.Writer.Allocating = .init(init.gpa);
    defer image.deinit();
    // The terminal picks the picture's id, so pages drawn before stay in the
    // scrollback. The cursor stays (`C=1`): moving it, terminals stop short
    // of the end of a picture taller than the window, and add a row after
    // one as wide as it.
    try writeImage(init.gpa, &image.writer, pixels, .all(pixels), try std.mem.print(&buf, "a=T,I=1,C=1,c={d}", .{columns}));
    const drawn = graphicsReply(try tty.ask(image.written(), &buf)) orelse "no answer";
    if (!std.mem.eql(u8, drawn, "OK")) fatal(io, "the terminal didn't draw the page: {s}", .{drawn});
    // Down past the picture, scrolling it up as needed.
    image.clearRetainingCapacity();
    try image.writer.splatByteAll('\n', rowsOf(pixels, columns, cell));
    try file.writeStreamingAll(io, image.written());
}

fn parse(args: []const [:0]const u8) ?Options {
    var design: ?[]const u8 = null;
    var page: ?[]const u8 = null;
    var frame: ?[]const u8 = null;
    var width: ?u16 = null;
    var watching = false;
    var mcp = false;
    var split: ?Direction = null;
    var size: ?f32 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--frame")) {
            i += 1;
            if (i == args.len) return null;
            frame = args[i];
        } else if (std.mem.eql(u8, arg, "--width")) {
            i += 1;
            if (i == args.len) return null;
            width = std.fmt.parseInt(u16, args[i], 10) catch return null;
            if (width == 0) return null;
        } else if (std.mem.eql(u8, arg, "--watch")) {
            watching = true;
        } else if (std.mem.eql(u8, arg, "--mcp")) {
            mcp = true;
        } else if (std.mem.eql(u8, arg, "--split")) {
            i += 1;
            if (i == args.len) return null;
            split = std.meta.stringToEnum(Direction, args[i]) orelse return null;
        } else if (std.mem.eql(u8, arg, "--size")) {
            i += 1;
            if (i == args.len) return null;
            size = std.fmt.parseFloat(f32, args[i]) catch return null;
            if (!(size.? >= 0.2 and size.? <= 0.95)) return null;
        } else if (std.mem.startsWith(u8, arg, "--")) {
            return null;
        } else if (design == null) {
            design = arg;
        } else if (page == null) {
            page = arg;
        } else return null;
    }
    if (size != null and split == null) return null;
    return .{ .design = design orelse return null, .page = page, .frame = frame, .width = width, .watch = watching, .mcp = mcp, .split = split, .size = size };
}

// ---- a split -------------------------------------------------------------

/// Watches the page in a new pane beside this one, which keeps the focus: in
/// the block of `rex_block.zig` where Rex has it, else in a terminal. Rex
/// closes a pane when its program ends and sizes it only once that runs, so
/// drawing once won't do.
fn openSplit(init: std.process.Init, opts: Options, direction: Direction) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const pane = init.environ_map.get("REX_BLOCK") orelse fatal(io, "--split works only in Rex", .{});
    const rex = if (init.environ_map.get("REX_BIN_DIR")) |dir| try Io.Dir.path.join(arena, &.{ dir, "rex" }) else "rex";

    const cwd = try std.process.currentPathAlloc(io, arena);
    const as_block = hasBlock(io, arena, rex);
    var split: std.ArrayList([]const u8) = .empty;
    try split.append(arena, rex);
    try split.appendSlice(arena, if (as_block) &.{ "block", "new" } else &.{"split"});
    try split.appendSlice(arena, &.{ "--block", pane, "--focus=false", "--split", switch (direction) {
        .right => "right",
        .left => "left",
        .down => "below",
        .up => "above",
    } });
    if (as_block) {
        const options: rex_block.Options = .{
            .path = try Io.Dir.path.resolveAlloc(arena, &.{ cwd, opts.design }),
            .page = opts.page,
            .frame = opts.frame,
            .width = opts.width,
            .mcp = opts.mcp,
        };
        try split.appendSlice(arena, &.{ rex_block.flavor, try std.json.Stringify.valueAlloc(arena, options, .{ .emit_null_optional_fields = false }) });
    } else {
        try split.appendSlice(arena, &.{ "--cwd", cwd, "--shell=none", "--" });
        try split.appendSlice(arena, &.{ try std.process.executablePathAlloc(io, arena), "terminal", opts.design });
        if (opts.page) |title| try split.append(arena, title);
        if (opts.frame) |path| try split.appendSlice(arena, &.{ "--frame", path });
        if (opts.width) |columns| try split.appendSlice(arena, &.{ "--width", try arena.print("{d}", .{columns}) });
        try split.append(arena, if (opts.mcp) "--mcp" else "--watch");
    }
    const new = runRex(io, arena, split.items);

    // Not with `rex split --ratio`: Rex evens new splits out by default.
    const size = opts.size orelse 0.5;
    const new_first = direction == .left or direction == .up;
    const border = try arena.print(
        \\{{"direction":"{s}","before_block_id":"{s}","after_block_id":"{s}","ratio":{d}}}
    , .{
        if (direction == .left or direction == .right) "horizontal" else "vertical",
        if (new_first) new else pane,
        if (new_first) pane else new,
        if (new_first) size else 1 - size,
    });
    _ = runRex(io, arena, &.{ rex, "api", "call", "--session", pane, "session.resize_pane", border });
}

/// Whether Rex runs kann-was-cli as a plugin. Versions without plugins don't
/// know the command.
fn hasBlock(io: Io, arena: std.mem.Allocator, rex: []const u8) bool {
    const r = std.process.run(arena, io, .{ .argv = &.{ rex, "block", "types", "--json" } }) catch return false;
    return std.mem.find(u8, r.stdout, "\"" ++ rex_block.flavor ++ "\"") != null;
}

/// Runs Rex's command line and returns what it prints; ends the program with
/// Rex's own message when that fails.
fn runRex(io: Io, arena: std.mem.Allocator, argv: []const []const u8) []const u8 {
    const r = std.process.run(arena, io, .{ .argv = argv }) catch |err|
        fatal(io, "couldn't run {s}: {t}", .{ argv[0], err });
    if (!std.meta.eql(r.term, .{ .exited = 0 }))
        fatal(io, "rex {s} failed: {s}", .{ argv[1], std.mem.trim(u8, r.stderr, " \n") });
    return std.mem.trim(u8, r.stdout, " \n");
}

// ---- the design's files --------------------------------------------------

/// Opens the design at `path` and returns the `stamp` of the files it was
/// read from; null when it can't be read, which `openPath` logs and says in
/// the status, keeping the design open before.
pub fn load(app: *App, path: []const u8) ?u64 {
    app.shows_changes = false;
    while (true) {
        const before = stamp(app, path);
        const design = app.design;
        app.openPath(path);
        if (app.design == design) return null;
        // Again if a file was written meanwhile, or it imports others now.
        if (stamp(app, path) == before) return before;
    }
}

/// A number that changes when the design at `path` or a file it imports is
/// written, replaced or removed. A design without a file has 0.
fn stamp(app: *const App, file: ?[]const u8) u64 {
    const path = file orelse return 0;
    var hash: std.hash.Wyhash = .init(0);
    stampFile(&hash, app.io, path);
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    for (app.source.imported.items) |f| {
        const dir = Io.Dir.path.dirname(path) orelse ".";
        stampFile(&hash, app.io, std.mem.print(&buf, "{s}/{s}", .{ dir, f.path }) catch continue);
    }
    return hash.final();
}

fn stampFile(hash: *std.hash.Wyhash, io: Io, path: []const u8) void {
    const now: [3]i128 = if (Io.Dir.cwd().statFile(io, path, .{})) |st| .{ st.inode, st.size, st.mtime.nanoseconds } else |_| @splat(0);
    hash.update(std.mem.asBytes(&now));
}

// ---- the page ------------------------------------------------------------

/// Terminals built on libghostty, such as Rex, refuse pictures with a
/// longer side. A page past it is drawn smaller and scaled up by them.
const max_side = 10_000;

const Pixels = @typeInfo(@typeInfo(@TypeOf(ui.Tester.render)).@"fn".return_type.?).error_union.payload;

/// Paints the page shown in `app`, and keeps what that takes: the fonts, the
/// pictures' pixels and the page's own. So after a change it only makes and
/// paints what the change did.
const Painter = struct {
    gpa: std.mem.Allocator,
    page: PageView,
    t: ui.Tester,
    /// The page's pixels. The CPU paints only what is new in them, the GPU all.
    pixels: if (ui.portable) ui.PixelCanvas else ?Pixels = if (ui.portable) .{} else null,

    /// In place, as the view points into it.
    fn init(p: *Painter, gpa: std.mem.Allocator, app: *App) !void {
        p.* = .{ .gpa = gpa, .page = .{ .app = app }, .t = undefined };
        app.render_cache.decodes_at_once = std.Thread.getCpuCount() catch 2;
        try p.t.init(gpa, .init(&p.page, PageView.view), .{ .width = 1, .height = 1, .scale = 1 });
    }

    fn deinit(p: *Painter) void {
        if (comptime ui.portable) p.pixels.deinit(p.gpa) else if (p.pixels) |px| px.deinit(p.gpa);
        p.t.deinit();
    }

    /// What to draw of the page, in design units: the frame at `path`, or the
    /// whole artboard without one or when the page doesn't have it.
    fn boxOf(p: *Painter, path: ?[]const u8) canvas.Rect {
        const app = p.page.app;
        const id = (if (path) |one| frameAt(app, one) else null) orelse return .{ .w = app.doc.width, .h = app.doc.height };
        // Wrapped text moves frames and makes them taller, and fonts measure it.
        p.page.at = null;
        p.t.frame();
        const s = app.doc.find(id).?;
        return .{ .x = s.x, .y = s.y, .w = @max(1, s.w), .h = @max(1, s.h) };
    }

    /// The page cut to `box` and `width` pixels wide, or less where it would
    /// pass `max_side`. They are the painter's, until it draws again.
    fn draw(p: *Painter, box: canvas.Rect, width: f32) !Pixels {
        const t = &p.t;
        const cache = &p.page.app.render_cache;
        const zoom = @min(width / box.w, max_side / @max(box.w, box.h));
        p.page.at = .{ .zoom = zoom, .pan = .{ .x = -box.x * zoom, .y = -box.y * zoom } };
        t.size = .{ .w = @max(1, @round(box.w * zoom)), .h = @max(1, @round(box.h * zoom)) };
        cache.jump();
        t.frame();
        // Large pictures are decoded off the frame, and NanoUI makes the others
        // a few a frame: until they all show.
        while (cache.decoding() or t.ctx.text.images.wants_frame) {
            cache.finishDecodes();
            t.frame();
        }
        t.settle(0.5);
        if (comptime !ui.portable) {
            const px = try t.render(p.gpa);
            if (p.pixels) |old| old.deinit(p.gpa);
            p.pixels = px;
            return px;
        }
        p.pixels.draw(p.gpa, .{
            .instances = t.instances.items,
            .text = t.text,
            .clear = t.ctx.theme.background,
            .size = t.size,
            .scale = t.scale,
            .textures = t.ctx.textures.items,
            .gradients = t.ctx.gradients.items,
        });
        const px: Pixels = .{ .bytes = p.pixels.bytes, .width = p.pixels.width, .height = p.pixels.height };
        // It says nothing when there is no memory for them.
        if (px.width != @as(usize, @intFromFloat(t.size.w)) or px.height != @as(usize, @intFromFloat(t.size.h))) return error.OutOfMemory;
        return px;
    }
};

/// A page with nothing of the editor around it.
const PageView = struct {
    app: *App,
    /// Null while it is only laid out.
    at: ?canvas.Canvas = null,

    fn view(v: *PageView, c: *ui.Context) void {
        v.app.reflow(c);
        if (v.at) |*at| render.paint(c, &v.app.doc, at, .{}, .{}, &v.app.render_cache);
    }
};

/// Some of a picture's pixels.
const Part = struct {
    x: usize = 0,
    y: usize = 0,
    w: usize,
    h: usize,

    fn all(pixels: Pixels) Part {
        return .{ .w = pixels.width, .h = pixels.height };
    }

    fn row(part: Part, pixels: Pixels, y: usize) []u8 {
        return pixels.bytes[((part.y + y) * pixels.width + part.x) * 4 ..][0 .. part.w * 4];
    }
};

/// The part outside which `new` is as `old`, which is as large; null when all
/// of it is.
fn changedPart(old: Pixels, new: Pixels) ?Part {
    const all: Part = .all(new);
    var top: usize = 0;
    while (top < all.h and std.mem.eql(u8, all.row(old, top), all.row(new, top))) top += 1;
    if (top == all.h) return null;
    var bottom = all.h;
    while (std.mem.eql(u8, all.row(old, bottom - 1), all.row(new, bottom - 1))) bottom -= 1;
    var left = all.w;
    var right: usize = 0;
    for (top..bottom) |y| {
        const was = all.row(old, y);
        const is = all.row(new, y);
        if (std.mem.findDiff(u8, was[0 .. left * 4], is[0 .. left * 4])) |at| left = at / 4;
        while (!std.mem.eql(u8, was[right * 4 ..], is[right * 4 ..])) right += 1;
    }
    return .{ .x = left, .y = top, .w = right - left, .h = bottom - top };
}

// ---- watching ------------------------------------------------------------

/// Shows the page until Ctrl+C, and draws it again when the window or a file
/// it comes from changes. `files` is the `stamp` the design was opened at.
/// While it can't be drawn, as when a save broke it, the page drawn last
/// stays, with the reason under it. The left and right arrow keys switch
/// pages.
///
/// With `server`, agents' calls run in between, as soon as there is something
/// to read from `wake`, and what they change is drawn too. Their changes are
/// in no file until they save: until then, a file that changes isn't read,
/// and Ctrl+C asks for another before it drops them.
fn watch(gpa: std.mem.Allocator, app: *App, tty: Tty, opts: Options, files: u64, cell_then: Cell, server: ?*mcp_desktop.Server, wake: posix.fd_t) !void {
    const before = try posix.tcgetattr(tty.file.handle);
    // Reads don't wait: `typed` does.
    try posix.tcsetattr(tty.file.handle, .DRAIN, rawMode(before, 0));
    defer posix.tcsetattr(tty.file.handle, .FLUSH, before) catch {};
    // The alternate screen, which keeps the scrollback out of this, without
    // a cursor and without wrapping a long message.
    try tty.file.writeStreamingAll(tty.io, "\x1b[?1049h\x1b[?25l\x1b[?7l");
    defer tty.file.writeStreamingAll(tty.io, "\x1b_Ga=d,d=A,q=2\x1b\\\x1b[?7h\x1b[?25h\x1b[?1049l") catch {};
    // Errors go under the page, not over it.
    log.silence();

    const Seen = struct { files: u64, window: posix.winsize };
    var seen: Seen = .{ .files = files, .window = tty.size() orelse return };
    var read: ?u64 = files;
    // The design's file and the page to show of it, which agents and the
    // arrow keys can switch.
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    var path: ?[]const u8 = opts.design;
    var title_buf: std.ArrayList(u8) = .empty;
    defer title_buf.deinit(gpa);
    var title = opts.page;
    // `doc.revision` as the file has it.
    var opened = app.doc.revision;
    var outdated = false;
    var stopping = false;
    var refresh = false;
    var sized: ?posix.winsize = null;
    var cell = cell_then;
    var has_page = true;
    // Where the page to show was before the design lost it.
    var gone: usize = 0;
    // How many pages on the keys typed since the last look turn.
    var turn: isize = 0;
    var picture: ?Picture = null;
    var top: usize = 0;
    var problem_buf: [256]u8 = undefined;
    var problem: ?[]const u8 = null;
    var painter: Painter = undefined;
    try painter.init(gpa, app);
    defer painter.deinit();
    // The pixels of `picture`, to send only what changes in it, unless the
    // terminal can't change a picture it has.
    var sent: ?Pixels = null;
    defer if (sent) |px| px.deinit(gpa);
    var edits = true;
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var buf: [4096]u8 = undefined;
    while (true) {
        var redraw = false;
        var stop = false;
        const shown = [2]u64{ app.design, app.doc.revision };
        if (server) |s| {
            const files_then = stamp(app, path);
            if (s.runWaiting()) {
                refresh = true;
                path = if (app.path) |p| std.mem.print(&path_buf, "{s}", .{p}) catch unreachable else if (app.import_name != null) opts.design else null;
                // A file an agent saved or opened is the design as it is now.
                // Reading it again would give the layers other ids.
                if (path == null or read == files_then) read = stamp(app, path);
            }
        }
        var turned = false;
        if (turn != 0) {
            const count = app.doc.pageCount();
            // Instead of a page that is gone, the one in its place.
            const to = if (has_page) turnedTo(app.doc.page, turn, count) else @min(gone, count - 1);
            turn = 0;
            if (to != app.doc.page or !has_page) {
                app.showPage(to);
                top = 0;
                turned = true;
            }
        }
        if (turned or !std.mem.eql(u64, &shown, &.{ app.design, app.doc.revision })) {
            redraw = true;
            refresh = true;
            has_page = true;
            if (title != null or app.doc.page != 0) {
                title_buf.clearRetainingCapacity();
                try title_buf.appendSlice(gpa, app.doc.pageName(app.doc.page));
                title = title_buf.items;
            }
        }
        const now: Seen = .{ .files = stamp(app, path), .window = tty.size() orelse return };
        // Not in the middle of a save or of dragging the window's edge.
        const settled = std.meta.eql(now, seen);
        seen = now;
        const changed = unsaved(app, opened);
        if (settled and outdated != (changed and read != now.files)) {
            outdated = !outdated;
            refresh = true;
        }
        // A failed read is tried again even so: what broke it may be in a
        // file it imports only since, which isn't watched yet.
        if (settled and !changed and read != now.files) {
            if (has_page) gone = app.doc.page;
            const failed = read == null;
            read = load(app, path.?);
            if (read != null) {
                opened = app.doc.revision;
                const page = if (title) |t| pageTitled(&app.doc, t) else 0;
                has_page = page != null;
                if (page) |i| app.showPage(i);
                redraw = has_page;
                problem = if (has_page) null else std.mem.print(&problem_buf, "The design has no page \"{s}\". ← and → show another.", .{title.?}) catch "The design doesn't have the page. ← and → show another.";
                refresh = true;
            } else if (failed) {
                // Said once it fails again: half of a file may be all there is
                // yet of a slow save. A copy, as agents' calls change the
                // status too.
                const why = app.status_buf[0..app.status_len];
                if (problem == null or !std.mem.eql(u8, problem.?, why)) {
                    problem = std.mem.print(&problem_buf, "{s}", .{why}) catch unreachable;
                    refresh = true;
                }
            }
        }
        if (settled and !std.meta.eql(sized, now.window)) {
            sized = now.window;
            const about = try tty.ask("\x1b[16t", &buf);
            if (std.mem.findScalar(u8, about, ctrl_c) != null) stop = true;
            turn += turns(about);
            cell = cellSize(about) orelse cell;
            redraw = has_page;
            refresh = true;
        }
        if (redraw) {
            const box = painter.boxOf(opts.frame);
            const columns = columnsFor(box.w / box.h, now.window, cell, opts.width);
            const pixels = try painter.draw(box, @as(f32, @floatFromInt(columns)) * cell.w);
            var next: Picture = .{
                .id = 1,
                .width = pixels.width,
                .height = pixels.height,
                .columns = columns,
                .rows = rowsOf(pixels, columns, cell),
                .row = cell.h * @as(f32, @floatFromInt(pixels.width)) / (@as(f32, @floatFromInt(columns)) * cell.w),
            };
            var drawn: []const u8 = "OK";
            var part: ?Part = .all(pixels);
            if (picture) |p| {
                // Beside the one on the screen, which stays until this one is in.
                next.id = p.other();
                if (sent) |old| if (old.width == pixels.width and old.height == pixels.height) {
                    part = changedPart(old, pixels);
                    if (part == null) next.id = p.id;
                };
                if (part) |one| if (edits and one.w * one.h < pixels.width * pixels.height / 2) {
                    out.clearRetainingCapacity();
                    var keys: [64]u8 = undefined;
                    try writeImage(gpa, &out.writer, pixels, one, try std.mem.print(&keys, "a=f,i={d},r=1,x={d},y={d}", .{ p.id, one.x, one.y }));
                    const answer = try tty.ask(out.written(), &buf);
                    if (std.mem.findScalar(u8, answer, ctrl_c) != null) stop = true;
                    turn += turns(answer);
                    edits = std.mem.eql(u8, graphicsReply(answer) orelse "", "OK");
                    if (edits) {
                        next.id = p.id;
                        for (0..one.h) |y| @memcpy(one.row(sent.?, y), one.row(pixels, y));
                        part = null;
                    } else part = .all(pixels);
                };
            }
            if (part != null) {
                out.clearRetainingCapacity();
                var keys: [16]u8 = undefined;
                try writeImage(gpa, &out.writer, pixels, .all(pixels), try std.mem.print(&keys, "a=t,i={d}", .{next.id}));
                const answer = try tty.ask(out.written(), &buf);
                if (std.mem.findScalar(u8, answer, ctrl_c) != null) stop = true;
                turn += turns(answer);
                drawn = graphicsReply(answer) orelse "no answer";
                if (std.mem.eql(u8, drawn, "OK")) {
                    if (sent) |old| old.deinit(gpa);
                    sent = null;
                    sent = .{ .bytes = try gpa.dupe(u8, pixels.bytes), .width = pixels.width, .height = pixels.height };
                }
            }
            if (std.mem.eql(u8, drawn, "OK")) {
                picture = next;
                if (read != null) problem = null;
            } else problem = std.mem.print(&problem_buf, "The terminal didn't draw the page: {s}", .{drawn}) catch "The terminal didn't draw the page";
        }
        // The last row is for the message.
        const high = @max(1, now.window.row - 1);
        if (refresh) {
            out.clearRetainingCapacity();
            // Clears the text; the pictures stay.
            try out.writer.writeAll("\x1b[H\x1b[J");
            if (picture) |p| {
                top = @min(top, p.rows -| high);
                try p.place(&out.writer, top, high);
                try out.writer.print("\x1b_Ga=d,d=I,i={d},q=2\x1b\\", .{p.other()});
            }
            try out.writer.print("\x1b[{d}H", .{now.window.row});
            const name = if (path) |p| Io.Dir.path.basename(p) else "a new design";
            if (stopping) {
                try out.writer.writeAll("An agent's changes aren't saved. Ctrl+C again drops them.");
            } else if (problem) |why| {
                try out.writer.writeAll(why);
            } else if (outdated) {
                try out.writer.print("{s} changed on disk, but this shows an agent's unsaved changes. Saving them replaces the file.", .{name});
            } else {
                try out.writer.print("Watching {s}", .{name});
                const pages = app.doc.pageCount();
                if (pages > 1) try out.writer.print(" · {s} ({d} of {d})", .{ app.doc.pageName(app.doc.page), app.doc.page + 1, pages });
                try out.writer.print("{s}. Ctrl+C stops.", .{if (changed) ", with an agent's unsaved changes" else ""});
                if (opts.frame) |f| if (frameAt(app, f) == null) try out.writer.print(" This page has no frame \"{s}\".", .{f});
                if (server) |s| try out.writer.print(" MCP access is on at {s}.", .{s.path()});
                if (pages > 1) try out.writer.writeAll(" ← and → switch pages.");
                if (picture) |p| if (p.rows > high) try out.writer.writeAll(" ↑ and ↓ scroll.");
            }
            try tty.file.writeStreamingAll(tty.io, out.written());
            refresh = false;
        }

        const typed = try tty.typed(wake, if (turn != 0) 0 else if (!settled) settle_time else if (read == null) retry_time else look_time, &buf);
        if (stop or std.mem.findScalar(u8, typed, ctrl_c) != null) {
            if (stopping or !changed) return;
            stopping = true;
            refresh = true;
        } else if (stopping and !changed) {
            stopping = false;
            refresh = true;
        }
        turn += turns(typed);
        const p = picture orelse continue;
        const to = scrolled(top, typed, high, p.rows -| high);
        if (to == top) continue;
        top = to;
        out.clearRetainingCapacity();
        try p.place(&out.writer, top, high);
        try tty.file.writeStreamingAll(tty.io, out.written());
    }
}

const ctrl_c = 3;

/// How long until the files and the window are looked at again, in
/// milliseconds: as a rule, once either changed, as it counts only when it
/// then stays so, and when the design couldn't be read. A look takes some
/// microseconds, and the Mac may wait up to twice as long.
const look_time = 15;
const settle_time = 5;
const retry_time = 100;

/// Whether agents changed the design since it was read, at revision
/// `opened`, or saved. A Figma file is unsaved from the start.
fn unsaved(app: *const App, opened: u64) bool {
    return app.dirty() and (app.import_name == null or app.doc.revision != opened);
}

/// The page as the terminal holds it: `row` of its pixels to a row.
const Picture = struct {
    id: u8,
    width: usize,
    height: usize,
    columns: u16,
    rows: usize,
    row: f32,

    /// The id of the picture before or after this one.
    fn other(p: Picture) u8 {
        return 3 - p.id;
    }

    /// Shows its rows from `top` on, at most `high`, from the window's top
    /// left corner, instead of those it showed before.
    fn place(p: Picture, w: *Io.Writer, top: usize, high: usize) !void {
        const y: usize = @min(p.height - 1, @as(usize, @intFromFloat(@round(@as(f32, @floatFromInt(top)) * p.row))));
        const h: usize = @intFromFloat(@as(f32, @floatFromInt(high)) * p.row);
        try w.print("\x1b[H\x1b_Ga=p,i={d},p=1,C=1,q=2,c={d},w={d},y={d},h={d}\x1b\\", .{ p.id, p.columns, p.width, y, std.math.clamp(h, 1, p.height - y) });
    }
};

/// Where the arrow and page keys in `typed` scroll to from row `top`, with
/// `page` rows in the window and `last` the furthest. The wheel sends arrow
/// keys too, as there is no scrollback on the alternate screen.
fn scrolled(top: usize, typed: []const u8, page: usize, last: usize) usize {
    const down = std.mem.count(u8, typed, "\x1b[B") + page * std.mem.count(u8, typed, "\x1b[6~");
    const up = std.mem.count(u8, typed, "\x1b[A") + page * std.mem.count(u8, typed, "\x1b[5~");
    return @min(top + down -| up, last);
}

/// How many pages on the left and right arrow keys in `typed` turn, below 0
/// for back.
fn turns(typed: []const u8) isize {
    const on: isize = @intCast(std.mem.count(u8, typed, "\x1b[C"));
    return on - @as(isize, @intCast(std.mem.count(u8, typed, "\x1b[D")));
}

/// The page `turn` pages on from `page`, of `count`, stopping at the ends.
fn turnedTo(page: usize, turn: isize, count: usize) usize {
    return @intCast(std.math.clamp(@as(isize, @intCast(page)) + turn, 0, @as(isize, @intCast(count)) - 1));
}

// ---- the terminal --------------------------------------------------------

/// A character cell, in pixels.
const Cell = struct { w: f32, h: f32 };

const Tty = struct {
    io: Io,
    file: Io.File,

    /// How long the terminal may stay silent before it counts as done, in
    /// tenths of a second.
    const patience = 50;

    /// Sends `message` and returns what the terminal answers, in `buf`.
    fn ask(tty: Tty, message: []const u8, buf: []u8) ![]const u8 {
        const fd = tty.file.handle;
        const before = try posix.tcgetattr(fd);
        // Answers come as typed input. Ctrl+C waits too, as half a picture
        // would swallow what follows it.
        try posix.tcsetattr(fd, .DRAIN, rawMode(before, patience));
        defer posix.tcsetattr(fd, .DRAIN, before) catch {};

        try tty.file.writeStreamingAll(tty.io, message);
        // Every terminal answers this one, after what came before it.
        try tty.file.writeStreamingAll(tty.io, "\x1b[c");
        var len: usize = 0;
        while (len < buf.len) {
            const n = try posix.read(fd, buf[len..]);
            if (n == 0) break;
            len += n;
            const last = std.mem.find(u8, buf[0..len], "\x1b[?") orelse continue;
            if (std.mem.findScalarPos(u8, buf[0..len], last, 'c') != null) break;
        }
        return buf[0..len];
    }

    /// Waits at most `wait` milliseconds until something is typed or there is
    /// something to read from `wake`, and returns what was typed, in `buf`.
    fn typed(tty: Tty, wake: posix.fd_t, wait: u32, buf: []u8) ![]const u8 {
        const keys, const calls = readable(2, .{ tty.file.handle, wake }, wait);
        var bytes: [64]u8 = undefined;
        if (calls) _ = try posix.read(wake, &bytes);
        return if (keys) buf[0..try posix.read(tty.file.handle, buf)] else "";
    }

    /// Null when it doesn't say, or is gone. Asked of libc: `Io.operate`
    /// passes the address as a number, and optimized builds for the Mac then
    /// take `ws` to be unchanged.
    fn size(tty: Tty) ?posix.winsize {
        var ws: posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
        const rc = std.c.ioctl(tty.file.handle, posix.T.IOCGWINSZ, &ws);
        return if (rc < 0 or ws.row == 0 or ws.col == 0) null else ws;
    }
};

/// Waits at most `wait` milliseconds until there is something to read from any
/// of `fds`, leaving out those below 0, and says from which. With `select`, as
/// `poll` on the Mac takes no /dev/tty.
pub fn readable(comptime n: usize, fds: [n]posix.fd_t, wait: u32) [n]bool {
    const libc = struct {
        /// A bit for each file.
        const Set = std.bit_set.ArrayBitSet(usize, 1024);
        extern "c" fn select(count: c_int, read: *Set, write: ?*Set, failed: ?*Set, wait: *std.c.timeval) c_int;
    };
    var set: libc.Set = .empty;
    var count: c_int = 0;
    for (fds) |fd| if (fd >= 0) {
        set.set(@intCast(fd));
        count = @max(count, fd + 1);
    };
    var time: std.c.timeval = .{ .sec = @intCast(wait / 1000), .usec = @intCast(wait % 1000 * 1000) };
    const some = libc.select(count, &set, null, null, &time) > 0;
    var found: [n]bool = undefined;
    for (&found, fds) |*f, fd| f.* = some and fd >= 0 and set.isSet(@intCast(fd));
    return found;
}

/// `mode` with what is typed not shown, not held until Enter and no signal;
/// a read waits for it at most `wait` tenths of a second.
fn rawMode(mode: posix.termios, wait: u8) posix.termios {
    var raw = mode;
    raw.lflag.ECHO = false;
    raw.lflag.ICANON = false;
    raw.lflag.ISIG = false;
    raw.cc[@backingInt(posix.V.MIN)] = 0;
    raw.cc[@backingInt(posix.V.TIME)] = wait;
    return raw;
}

/// The message of the graphics reply in `replies`: "OK", or an error.
fn graphicsReply(replies: []const u8) ?[]const u8 {
    const reply = between(replies, "\x1b_G", "\x1b\\") orelse return null;
    return reply[(std.mem.findScalar(u8, reply, ';') orelse return null) + 1 ..];
}

/// The cell size in `replies`, which `CSI 16 t` asks for.
fn cellSize(replies: []const u8) ?Cell {
    var it = std.mem.splitScalar(u8, between(replies, "\x1b[6;", "t") orelse return null, ';');
    const h = std.fmt.parseInt(u16, it.first(), 10) catch return null;
    const w = std.fmt.parseInt(u16, it.next() orelse return null, 10) catch return null;
    if (w == 0 or h == 0) return null;
    return .{ .w = @floatFromInt(w), .h = @floatFromInt(h) };
}

fn between(s: []const u8, start: []const u8, end: []const u8) ?[]const u8 {
    const from = (std.mem.find(u8, s, start) orelse return null) + start.len;
    const to = std.mem.findPos(u8, s, from, end) orelse return null;
    return s[from..to];
}

/// How many columns wide to draw a page `aspect` times as wide as tall:
/// `width` when given, else as many as show all of it with a row left for
/// the prompt. Never more than the window has.
fn columnsFor(aspect: f32, window: posix.winsize, cell: Cell, width: ?u16) u16 {
    const high = @as(f32, @floatFromInt(window.row -| 1)) * cell.h;
    const fitting: u16 = std.math.lossyCast(u16, high * aspect / cell.w);
    return std.math.clamp(width orelse fitting, 1, window.col);
}

/// How many rows `pixels` reach into, drawn `columns` wide.
fn rowsOf(pixels: Pixels, columns: u16, cell: Cell) usize {
    const w: f32 = @floatFromInt(pixels.width);
    const h: f32 = @floatFromInt(pixels.height);
    return @intFromFloat(@ceil(@as(f32, @floatFromInt(columns)) * cell.w * h / w / cell.h));
}

/// The escape codes that send `part` of `pixels`; `keys` say what to do with it.
fn writeImage(gpa: std.mem.Allocator, w: *Io.Writer, pixels: Pixels, part: Part, keys: []const u8) !void {
    const data = try pack(gpa, pixels, part);
    defer gpa.free(data);
    // At most 4096 bytes of base64 each.
    var chunks = std.mem.window(u8, data, 3072, 3072);
    var first = true;
    while (chunks.next()) |chunk| : (first = false) {
        try w.writeAll("\x1b_G");
        if (first) {
            try w.print("{s},f=24,o=z,s={d},v={d},", .{ keys, part.w, part.h });
        } else if (std.mem.startsWith(u8, keys, "a=f,")) {
            // As the protocol has it, unlike for a new picture.
            try w.writeAll("a=f,");
        }
        try w.print("m={d};", .{@intFromBool(chunks.index != null)});
        try std.base64.standard.Encoder.encodeWriter(w, chunk);
        try w.writeAll("\x1b\\");
    }
}

/// `part` of `pixels` as red, green and blue, compressed for `o=z`: opaque, as
/// the canvas paints a backdrop. Large parts are cut into bands of rows, which
/// threads compress at once.
fn pack(gpa: std.mem.Allocator, pixels: Pixels, part: Part) ![]u8 {
    var all: [16]Band = undefined;
    const cpus = std.Thread.getCpuCount() catch 1;
    const bands = all[0..std.math.clamp(part.w * part.h / Band.worth_a_thread, 1, @min(cpus, all.len, part.h))];
    for (bands, 0..) |*b, i| {
        const y = part.h * i / bands.len;
        b.* = .{
            .pixels = pixels,
            .part = .{ .x = part.x, .y = part.y + y, .w = part.w, .h = part.h * (i + 1) / bands.len - y },
            .last = i + 1 == bands.len,
            .out = .init(gpa),
        };
    }
    defer for (bands) |*b| b.out.deinit();
    var threads: [all.len]?std.Thread = @splat(null);
    for (bands[1..], threads[1..bands.len]) |*b, *t| t.* = std.Thread.spawn(.{}, Band.run, .{b}) catch null;
    for (bands, threads[0..bands.len]) |*b, t| if (t) |one| one.join() else b.run();

    // They follow each other in one zlib stream.
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, flate.Container.header(.zlib));
    var sum: std.hash.Adler32 = .{};
    for (bands) |*b| {
        if (b.failed) return error.OutOfMemory;
        try out.appendSlice(gpa, b.out.written());
        sum.adler = adlerOfBoth(sum.adler, b.sum.adler, b.part.w * b.part.h * 3);
    }
    try out.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToBig(u32, sum.adler)));
    return out.toOwnedSlice(gpa);
}

const Band = struct {
    pixels: Pixels,
    part: Part,
    /// Whether the compressed data ends with it.
    last: bool,
    out: Io.Writer.Allocating,
    sum: std.hash.Adler32 = .{},
    failed: bool = false,

    /// Fewer pixels take less time than starting a thread for them is worth.
    const worth_a_thread = 1 << 16;

    fn run(b: *Band) void {
        // Only for want of memory.
        b.compress() catch {
            b.failed = true;
        };
    }

    fn compress(b: *Band) !void {
        const gpa = b.out.allocator;
        try b.out.ensureUnusedCapacity(4096);
        const history = try gpa.alloc(u8, flate.max_window_len);
        defer gpa.free(history);
        const rgb = try gpa.alloc(u8, b.part.w * 3);
        defer gpa.free(rgb);
        var z: flate.Compress = try .init(&b.out.writer, history, .raw, .fastest);
        for (0..b.part.h) |y| {
            const bgra = b.part.row(b.pixels, y);
            for (0..b.part.w) |x| rgb[x * 3 ..][0..3].* = .{ bgra[x * 4 + 2], bgra[x * 4 + 1], bgra[x * 4] };
            b.sum.update(rgb);
            try z.writer.writeAll(rgb);
        }
        // Up to a whole byte, where the next band goes on.
        if (b.last) try z.finish() else try z.writer.flush();
    }
};

/// The Adler-32 of some bytes and `len` more after them, from that of each.
fn adlerOfBoth(first: u32, second: u32, len: usize) u32 {
    const base = 65521;
    const a1 = first & 0xFFFF;
    const a = (a1 + (second & 0xFFFF) + base - 1) % base;
    const b = ((first >> 16) + (second >> 16) + (len % base) * (a1 + base - 1)) % base;
    return @intCast(b << 16 | a);
}

// ---- tests ---------------------------------------------------------------

const testing = std.testing;

test "the arguments are a design, a page and options, in any order" {
    const o = parse(&.{ "--width", "100", "a.kw", "--watch", "Sign in", "--frame", "card/ok" }).?;
    try testing.expectEqualStrings("a.kw", o.design);
    try testing.expectEqualStrings("Sign in", o.page.?);
    try testing.expectEqualStrings("card/ok", o.frame.?);
    try testing.expectEqual(100, o.width);
    try testing.expect(o.watch);
    try testing.expectEqual(null, parse(&.{"a.kw"}).?.page);
    try testing.expectEqual(null, parse(&.{"a.kw"}).?.frame);
    try testing.expect(!parse(&.{"a.kw"}).?.watch);
    try testing.expect(parse(&.{ "--mcp", "a.kw" }).?.mcp);
    try testing.expect(!parse(&.{ "a.kw", "--watch" }).?.mcp);
    const split = parse(&.{ "--size", "0.3", "a.kw", "--split", "up" }).?;
    try testing.expectEqual(.up, split.split);
    try testing.expectEqual(0.3, split.size);
    for ([_][:0]const u8{ "0.2", "0.95" }) |size|
        try testing.expect(parse(&.{ "a.kw", "--split", "up", "--size", size }) != null);
    for ([_][]const [:0]const u8{
        &.{},
        &.{ "a.kw", "--width" },
        &.{ "a.kw", "--width", "0" },
        &.{ "a.kw", "--page" },
        &.{ "a.kw", "--frame" },
        &.{ "a.kw", "b", "c" },
        &.{ "a.kw", "--split" },
        &.{ "a.kw", "--split", "below" },
        // Only a split has a size, from 0.2 to 0.95.
        &.{ "a.kw", "--size", "0.3" },
        &.{ "a.kw", "--split", "up", "--size", "0.19" },
        &.{ "a.kw", "--split", "up", "--size", "0.96" },
        &.{ "a.kw", "--split", "up", "--size", "nan" },
    }) |bad| try testing.expectEqual(null, parse(bad));
}

test "a page fits the window with a row for the prompt, or takes the width asked for" {
    const window: posix.winsize = .{ .col = 80, .row = 25, .xpixel = 0, .ypixel = 0 };
    const cell: Cell = .{ .w = 10, .h = 20 };
    // 24 rows are 480 pixels: a page half as wide is 240 wide, 24 columns.
    try testing.expectEqual(24, columnsFor(0.5, window, cell, null));
    // Wide pages stop at the window's edge, and so does a width past it.
    try testing.expectEqual(80, columnsFor(3, window, cell, null));
    try testing.expectEqual(80, columnsFor(0.5, window, cell, 200));
    try testing.expectEqual(60, columnsFor(0.5, window, cell, 60));
    // A sliver still shows.
    try testing.expectEqual(1, columnsFor(0.001, window, cell, null));
}

test "a picture reaches into every row it touches, also scaled up" {
    const cell: Cell = .{ .w = 10, .h = 20 };
    try testing.expectEqual(3, rowsOf(.{ .bytes = &.{}, .width = 120, .height = 60 }, 12, cell));
    try testing.expectEqual(4, rowsOf(.{ .bytes = &.{}, .width = 120, .height = 61 }, 12, cell));
    try testing.expectEqual(1000, rowsOf(.{ .bytes = &.{}, .width = 60, .height = 10_000 }, 12, cell));
}

test "a terminal's answers give its cell size and whether it draws pictures" {
    // As Rex answers.
    const rex = "\x1b_Gi=1;OK\x1b\\\x1b[6;16;8t\x1b[?62;22c";
    try testing.expectEqualStrings("OK", graphicsReply(rex).?);
    try testing.expectEqual(Cell{ .w = 8, .h = 16 }, cellSize(rex).?);
    try testing.expectEqualStrings("EINVAL: too large", graphicsReply("\x1b_Gi=9,I=1;EINVAL: too large\x1b\\\x1b[?62;22c").?);
    // As a terminal without graphics or cell sizes does.
    try testing.expectEqual(null, graphicsReply("\x1b[?1;2c"));
    try testing.expectEqual(null, cellSize("\x1b[?1;2c"));
}

test "a picture or a part of one is sent as compressed RGB in chunks the protocol allows" {
    const gpa = testing.allocator;
    // Noise, which doesn't compress: several chunks, and large enough for
    // several threads.
    const pixels: Pixels = .{ .bytes = try gpa.alloc(u8, 700 * 410 * 4), .width = 700, .height = 410 };
    defer pixels.deinit(gpa);
    var random: std.Random.DefaultPrng = .init(1);
    random.random().bytes(pixels.bytes);
    const Sent = struct { part: Part, keys: []const u8, first: []const u8, more: []const u8 };
    for ([_]Sent{
        .{ .part = .all(pixels), .keys = "a=T,I=1", .first = "a=T,I=1,f=24,o=z,s=700,v=410,m=1", .more = "m=" },
        .{ .part = .{ .x = 3, .y = 5, .w = 61, .h = 50 }, .keys = "a=f,i=2,r=1,x=3,y=5", .first = "a=f,i=2,r=1,x=3,y=5,f=24,o=z,s=61,v=50,m=1", .more = "a=f,m=" },
    }) |sent| {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try writeImage(gpa, &out.writer, pixels, sent.part, sent.keys);

        var data: std.ArrayList(u8) = .empty;
        defer data.deinit(gpa);
        var codes = std.mem.splitSequence(u8, std.mem.cutSuffix(u8, out.written(), "\x1b\\").?, "\x1b\\");
        var count: usize = 0;
        while (codes.next()) |code| : (count += 1) {
            const keys, const payload = std.mem.cutScalar(u8, std.mem.cutPrefix(u8, code, "\x1b_G").?, ';').?;
            if (count == 0) try testing.expectEqualStrings(sent.first, keys) else {
                try testing.expectEqualStrings(if (codes.peek() == null) "0" else "1", std.mem.cutPrefix(u8, keys, sent.more).?);
            }
            try testing.expect(payload.len <= 4096);
            const decoder = std.base64.standard.Decoder;
            try decoder.decode(try data.addManyAsSlice(gpa, try decoder.calcSizeForSlice(payload)), payload);
        }
        try testing.expect(count > 2);

        var in: Io.Reader = .fixed(data.items);
        const history = try gpa.alloc(u8, flate.max_window_len);
        defer gpa.free(history);
        var unpack: flate.Decompress = .init(&in, .zlib, history);
        const rgb = try unpack.reader.allocRemaining(gpa, .unlimited);
        defer gpa.free(rgb);
        try testing.expectEqual(sent.part.w * sent.part.h * 3, rgb.len);
        for (0..sent.part.h) |y| for (0..sent.part.w) |x| {
            const bgra = pixels.bytes[((sent.part.y + y) * pixels.width + sent.part.x + x) * 4 ..][0..4];
            try testing.expectEqual([3]u8{ bgra[2], bgra[1], bgra[0] }, rgb[(y * sent.part.w + x) * 3 ..][0..3].*);
        };
        // Which ends the data, and terminals check.
        try testing.expectEqual(std.hash.Adler32.hash(rgb), std.mem.readInt(u32, data.items[data.items.len - 4 ..][0..4], .big));
    }
}

test "what changed in a picture is the smallest part with every pixel that did" {
    const gpa = testing.allocator;
    const old: Pixels = .{ .bytes = try gpa.alloc(u8, 40 * 30 * 4), .width = 40, .height = 30 };
    defer old.deinit(gpa);
    @memset(old.bytes, 7);
    const new: Pixels = .{ .bytes = try gpa.dupe(u8, old.bytes), .width = 40, .height = 30 };
    defer new.deinit(gpa);
    try testing.expectEqual(null, changedPart(old, new));
    // One channel each: neither pixel is at a corner of the part.
    new.bytes[(9 * 40 + 31) * 4 + 2] = 8;
    try testing.expectEqual(Part{ .x = 31, .y = 9, .w = 1, .h = 1 }, changedPart(old, new).?);
    new.bytes[(12 * 40 + 5) * 4 + 1] = 8;
    try testing.expectEqual(Part{ .x = 5, .y = 9, .w = 27, .h = 4 }, changedPart(old, new).?);
    new.bytes[0] = 8;
    new.bytes[new.bytes.len - 1] = 8;
    try testing.expectEqual(Part.all(new), changedPart(old, new).?);
}

test "a page painted again after changes, another page and another size is as if painted afresh" {
    const gpa = testing.allocator;
    var app = try App.init(gpa, testing.io);
    defer app.deinit();
    const design =
        \\kannwas 2
        \\page "One" {
        \\  artboard {width: 300, height: 200, background: #F0F0F0}
        \\  card = frame {left: 20, top: 20, width: 120, height: 90, fill: #336699, corner-radius: 12, shadow: #00000080, shadow-y: 6, shadow-blur: 14}
        \\  words = text {left: 150, top: 30, width: 100, height: 24, font-size: 18, contents: "Before"}
        \\  dot = ellipse {left: 200, top: 120, width: 60, height: 40, fill: #CC3300, opacity: 0.5}
        \\}
        \\page "Two" {
        \\  artboard {width: 300, height: 200, background: #203040}
        \\  other = text {left: 15, top: 30, width: 200, height: 40, font-size: 32, fill: #FFFFFF, contents: "Another"}
        \\}
        \\
    ;
    app.replaceDocument(try @import("storage.zig").open(gpa, design, null), null);
    var painter: Painter = undefined;
    try painter.init(gpa, &app);
    defer painter.deinit();
    const Step = enum { first, moved, said, turned, back, larger };
    for (std.enums.values(Step)) |step| {
        const shapes = app.doc.shapes.items;
        switch (step) {
            .first, .larger => {},
            .moved => shapes[0].x += 7,
            .said => app.doc.shapes.items[1].font_size = 11,
            .turned => app.showPage(1),
            .back => app.showPage(0),
        }
        const width: f32 = if (step == .larger) 471 else 300;
        const again = try painter.draw(painter.boxOf(null), width);
        var other = try App.init(gpa, testing.io);
        defer other.deinit();
        std.mem.swap(@TypeOf(app.render_cache), &app.render_cache, &other.render_cache);
        defer std.mem.swap(@TypeOf(app.render_cache), &app.render_cache, &other.render_cache);
        var fresh: Painter = undefined;
        try fresh.init(gpa, &app);
        defer fresh.deinit();
        const want = try fresh.draw(fresh.boxOf(null), width);
        try testing.expectEqual(want.width, again.width);
        try testing.expectEqualSlices(u8, want.bytes, again.bytes);
    }
}

test "the page named is drawn, edge to edge, at the width asked for" {
    const gpa = testing.allocator;
    var app = try App.init(gpa, testing.io);
    defer app.deinit();
    const design =
        \\kannwas 2
        \\page "One" {
        \\  artboard {width: 300, height: 100, background: #FF0000}
        \\}
        \\page "Two words" {
        \\  artboard {width: 90, height: 130, background: #00FF00}
        \\  half = frame {left: 45, top: -10, width: 200, height: 200, fill: #0000FF}
        \\}
        \\
    ;
    app.replaceDocument(try @import("storage.zig").open(gpa, design, null), null);
    try testing.expectEqual(null, pageTitled(&app.doc, "Two"));
    app.showPage(pageTitled(&app.doc, "Two words").?);
    // A zoom of 1.7: 221 pixels tall.
    var painter: Painter = undefined;
    try painter.init(gpa, &app);
    defer painter.deinit();
    const px = try painter.draw(painter.boxOf(null), 153);
    try testing.expectEqual(153, px.width);
    try testing.expectEqual(221, px.height);
    // The artboard reaches every corner, and the layer stops there.
    const last = px.width * (px.height - 1);
    for ([_]usize{ 0, last }) |left| try testing.expectEqual([4]u8{ 0, 255, 0, 255 }, px.bytes[left * 4 ..][0..4].*);
    for ([_]usize{ 0, last }) |left| try testing.expectEqual([4]u8{ 255, 0, 0, 255 }, px.bytes[(left + 152) * 4 ..][0..4].*);
}

test "a frame is drawn as the page shows it there, cut to where wrapped text puts it" {
    const gpa = testing.allocator;
    var app = try App.init(gpa, testing.io);
    defer app.deinit();
    const design =
        \\kannwas 2
        \\page "One" {
        \\  other = frame {width: 10, height: 10}
        \\}
        \\page "Two" {
        \\  artboard {width: 400, height: 400, background: #00FF00}
        \\  card = frame {
        \\    left: 40, top: 30, width: 100, height: 60, reflow: true
        \\    words = text {width: 100, height: 20, font-size: 16, wrap: true, contents: "Far more words than fit on the one line there is room for"}
        \\    bar = frame {left: 10, top: 30, width: 50, height: 20, fill: #0000FF}
        \\    dot = ellipse {left: 80, top: 30, width: 5, height: 5}
        \\  }
        \\  over = frame {left: 20, top: 0, width: 40, height: 400, fill: #FF0000}
        \\}
        \\
    ;
    app.replaceDocument(try @import("storage.zig").open(gpa, design, null), null);
    app.showPage(1);
    // Not what is on another page, is no frame or isn't there.
    for ([_][]const u8{ "other", "card/dot", "bar", "card/", "" }) |path| try testing.expectEqual(null, frameAt(&app, path));
    // The paths it does have are listed, frames only.
    var list: [64]u8 = undefined;
    var w: Io.Writer = .fixed(&list);
    try cli.writeFrames(&w, &app, "");
    try testing.expectEqualStrings("card\ncard/bar\nover\n", w.buffered());
    // Such a page is drawn whole.
    var painter: Painter = undefined;
    try painter.init(gpa, &app);
    defer painter.deinit();
    try testing.expectEqual(canvas.Rect{ .w = 400, .h = 400 }, painter.boxOf("other"));

    // The text's further lines move the bar down.
    const bar = painter.boxOf("card/bar");
    try testing.expectEqual(50, bar.x);
    try testing.expect(bar.y > 30 + 30 + 16);
    const px = try painter.draw(bar, 100);
    try testing.expectEqual(100, px.width);
    try testing.expectEqual(40, px.height);
    // What lies over its left fifth, then the bar up to its last pixel.
    for ([_]usize{ 0, 39 }) |y| {
        const row = px.bytes[y * 400 ..][0..400];
        try testing.expectEqual([4]u8{ 0, 0, 255, 255 }, row[19 * 4 ..][0..4].*);
        try testing.expectEqual([4]u8{ 255, 0, 0, 255 }, row[20 * 4 ..][0..4].*);
        try testing.expectEqual([4]u8{ 255, 0, 0, 255 }, row[99 * 4 ..][0..4].*);
    }
}

test "a page too large for a terminal is drawn as large as one takes" {
    const gpa = testing.allocator;
    var app = try App.init(gpa, testing.io);
    defer app.deinit();
    app.doc.width = 10;
    app.doc.height = 20_000;
    var painter: Painter = undefined;
    try painter.init(gpa, &app);
    defer painter.deinit();
    const px = try painter.draw(painter.boxOf(null), 40);
    try testing.expectEqual(5, px.width);
    try testing.expectEqual(max_side, px.height);
}

test "a design's stamp follows it and all it imports, and a broken save keeps the design" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const write = struct {
        fn write(dir: Io.Dir, path: []const u8, text: []const u8) !void {
            try dir.writeFile(testing.io, .{ .sub_path = path, .data = text });
        }
    }.write;
    try tmp.dir.createDirPath(io, "parts");
    try write(tmp.dir, "parts/colors.kw", "kannwas 2\nexport c = tokens {ink: #111111}\n");
    try write(tmp.dir, "parts/button.kw", "kannwas 2\nimport \"colors.kw\"\nexport button = frame {width: 9, height: 9, fill: c.ink}\n");
    try write(tmp.dir, "a.kw", "kannwas 2\nimport \"parts/button.kw\"\nartboard {width: 70, height: 50}\nb = frame : button {left: 5}\n");
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.mem.print(&buf, ".zig-cache/tmp/{s}/a.kw", .{tmp.sub_path});

    var app = try App.init(testing.allocator, io);
    defer app.deinit();
    const first = load(&app, path).?;
    try testing.expectEqual(first, stamp(&app, path));
    // An import of an import, longer now.
    try write(tmp.dir, "parts/colors.kw", "kannwas 2\nexport c = tokens {ink: #111111, red: #FF0000}\n");
    const second = load(&app, path).?;
    try testing.expect(second != first);
    // Another file of the same length under the same name.
    try write(tmp.dir, "new.kw", "kannwas 2\nimport \"parts/button.kw\"\nartboard {width: 80, height: 50}\nb = frame : button {left: 5}\n");
    try tmp.dir.rename("new.kw", tmp.dir, "a.kw", io);
    try testing.expect(stamp(&app, path) != second);
    try testing.expect(load(&app, path) != null);
    try testing.expectEqual(80, app.doc.width);

    _ = log.captured();
    try write(tmp.dir, "a.kw", "kannwas 2\nartboard {width: 90");
    try testing.expectEqual(null, load(&app, path));
    try testing.expectEqual(80, app.doc.width);
    try testing.expectStringStartsWith(log.captured(), "error(app): Couldn't open a.kw: ");
}

test "a page taller than the window scrolls by rows and stops at its ends" {
    // 100 rows, 35 of them in the window: 65 is as far as it goes.
    try testing.expectEqual(3, scrolled(0, "\x1b[B\x1b[B\x1b[B", 35, 65));
    try testing.expectEqual(38, scrolled(4, "\x1b[6~\x1b[A", 35, 65));
    try testing.expectEqual(65, scrolled(40, "\x1b[6~", 35, 65));
    try testing.expectEqual(0, scrolled(4, "\x1b[5~", 35, 65));
    try testing.expectEqual(4, scrolled(4, "q\x1b_Gi=1;OK\x1b\\", 35, 65));

    // Two rows of 28 pixels, then what is left of its 100 from the third on.
    const p: Picture = .{ .id = 2, .width = 90, .height = 100, .columns = 9, .rows = 4, .row = 28 };
    var buf: [128]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try p.place(&w, 1, 2);
    try testing.expectEqualStrings("\x1b[H\x1b_Ga=p,i=2,p=1,C=1,q=2,c=9,w=90,y=28,h=56\x1b\\", w.buffered());
    w = .fixed(&buf);
    try p.place(&w, 2, 3);
    try testing.expectEqualStrings("\x1b[H\x1b_Ga=p,i=2,p=1,C=1,q=2,c=9,w=90,y=56,h=44\x1b\\", w.buffered());
}

test "the arrow keys turn pages up to the first and last, also typed while a page is sent" {
    try testing.expectEqual(1, turns("\x1b[C\x1b[B\x1b[C\x1b[D"));
    // As Rex answers with the left arrow key pressed meanwhile.
    try testing.expectEqual(-1, turns("\x1b_Gi=1;OK\x1b\\\x1b[D\x1b[6;28;14t\x1b[?62;22c"));
    try testing.expectEqual(2, turnedTo(0, 2, 4));
    try testing.expectEqual(3, turnedTo(2, 5, 4));
    try testing.expectEqual(0, turnedTo(2, -3, 4));
}
