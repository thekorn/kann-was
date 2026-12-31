//! kann-was-show: draws one page of a design in the terminal it runs in,
//! with the kitty graphics protocol, which Rex, Ghostty, kitty and other
//! terminals understand (https://sw.kovidgoyal.net/kitty/graphics-protocol/).
//!
//! The page is painted offscreen by the editor's own renderer (`render.zig`)
//! at the size it takes in the terminal, so it is as sharp as on the canvas,
//! and cut to its artboard. The pixels go to the terminal inside the escape
//! codes, not as a file, so it also works over SSH.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const posix = std.posix;
const flate = std.compress.flate;
const ui = @import("nanoui").ui;
const App = @import("app.zig").App;
const Document = @import("document.zig").Document;
const render = @import("render.zig");
const log = @import("log.zig");

/// As in the editor (main.zig), so that `log.silence` covers nanoui too.
pub const std_options: std.Options = .{ .logFn = log.logFn };

const usage =
    \\Usage: kann-was-show DESIGN [PAGE] [--width COLUMNS] [--watch]
    \\
    \\Draws a page of a design in the terminal, which must support the kitty
    \\graphics protocol, as Rex, Ghostty and kitty do.
    \\
    \\  DESIGN           a .kw design, or a Figma .fig file
    \\  PAGE             the page's title; the first page without it
    \\  --width COLUMNS  draw the page this wide, however tall that makes it,
    \\                   instead of fitting all of it in the window
    \\  --watch          keep the page on the screen and draw it again whenever
    \\                   the design or a file it imports changes, until Ctrl+C
    \\
;

const Options = struct {
    design: []const u8,
    page: ?[]const u8 = null,
    width: ?u16 = null,
    watch: bool = false,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    for (args[1..]) |arg| if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h"))
        return Io.File.stdout().writeStreamingAll(io, usage);
    const opts = parse(args[1..]) orelse {
        try Io.File.stderr().writeStreamingAll(io, usage);
        std.process.exit(2);
    };
    if (comptime builtin.os.tag == .windows) fatal(io, "Windows isn't supported yet", .{});

    var state = try App.init(init.gpa, io);
    defer state.deinit();
    const files = load(&state, opts.design) orelse std.process.exit(1);
    if (opts.page) |title| state.showPage(pageTitled(&state.doc, title) orelse unknownPage(io, &state.doc, title));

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
    if (opts.watch) return watch(init.gpa, &state, tty, opts, files, cell);

    const columns = columnsFor(state.doc.width / state.doc.height, window, cell, opts.width);
    const pixels = try draw(init.gpa, &state, @as(f32, @floatFromInt(columns)) * cell.w);
    defer pixels.deinit(init.gpa);
    var image: Io.Writer.Allocating = .init(init.gpa);
    defer image.deinit();
    // The terminal picks the picture's id, so pages drawn before stay in the
    // scrollback. The cursor stays (`C=1`): moving it, terminals stop short
    // of the end of a picture taller than the window, and add a row after
    // one as wide as it.
    try writeImage(init.gpa, &image.writer, pixels, try std.mem.print(&buf, "a=T,I=1,C=1,c={d}", .{columns}));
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
    var width: ?u16 = null;
    var watching = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--width")) {
            i += 1;
            if (i == args.len) return null;
            width = std.fmt.parseInt(u16, args[i], 10) catch return null;
            if (width == 0) return null;
        } else if (std.mem.eql(u8, arg, "--watch")) {
            watching = true;
        } else if (std.mem.startsWith(u8, arg, "--")) {
            return null;
        } else if (design == null) {
            design = arg;
        } else if (page == null) {
            page = arg;
        } else return null;
    }
    return .{ .design = design orelse return null, .page = page, .width = width, .watch = watching };
}

fn fatal(io: Io, comptime format: []const u8, args: anytype) noreturn {
    var buf: [256]u8 = undefined;
    var w = Io.File.stderr().writerStreaming(io, &buf);
    w.interface.print("kann-was-show: " ++ format ++ "\n", args) catch {};
    w.interface.flush() catch {};
    std.process.exit(1);
}

fn unknownPage(io: Io, doc: *const Document, title: []const u8) noreturn {
    var buf: [256]u8 = undefined;
    var w = Io.File.stderr().writerStreaming(io, &buf);
    w.interface.print("kann-was-show: the design has no page \"{s}\". Its pages:\n", .{title}) catch {};
    for (0..doc.pageCount()) |i| w.interface.print("  {s}\n", .{doc.pageName(i)}) catch {};
    w.interface.flush() catch {};
    std.process.exit(1);
}

fn pageTitled(doc: *const Document, title: []const u8) ?usize {
    for (0..doc.pageCount()) |i| if (std.mem.eql(u8, doc.pageName(i), title)) return i;
    return null;
}

// ---- the design's files --------------------------------------------------

/// Opens the design at `path` and returns the `stamp` of the files it was
/// read from; null when it can't be read, which `openPath` logs and says in
/// the status, keeping the design open before.
fn load(app: *App, path: []const u8) ?u64 {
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
/// written, replaced or removed.
fn stamp(app: *const App, path: []const u8) u64 {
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

/// The page shown in `app`, cut to its artboard and `width` pixels wide,
/// or less where it would pass `max_side`. Free with `deinit`.
fn draw(gpa: std.mem.Allocator, app: *App, width: f32) !Pixels {
    // It goes by the frames and the clock of the one `Tester` it was used in.
    app.render_cache.deinit();
    app.render_cache = .init(app.gpa);
    const doc = &app.doc;
    const zoom = @min(width / doc.width, max_side / @max(doc.width, doc.height));
    var page: PageView = .{ .app = app, .zoom = zoom };
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&page, PageView.view), .{
        .width = @max(1, @round(doc.width * zoom)),
        .height = @max(1, @round(doc.height * zoom)),
        .scale = 1,
    });
    defer t.deinit();
    t.settle(0.5);
    // Large pictures are decoded off the frame, and NanoUI makes the others
    // a few a frame: until they all show.
    while (app.render_cache.decoding() or t.ctx.text.images.wants_frame) t.frame();
    t.settle(0.5);
    return t.render(gpa);
}

const Pixels = @typeInfo(@typeInfo(@TypeOf(ui.Tester.render)).@"fn".return_type.?).error_union.payload;

/// A page with nothing of the editor around it.
const PageView = struct {
    app: *App,
    zoom: f32,

    fn view(v: *PageView, c: *ui.Context) void {
        v.app.reflow(c);
        render.paint(c, &v.app.doc, &.{ .zoom = v.zoom }, .{}, .{}, &v.app.render_cache);
    }
};

// ---- watching ------------------------------------------------------------

/// Shows the page until Ctrl+C, and draws it again when the window or a file
/// it comes from changes. `files` is the `stamp` the design was opened at.
/// While it can't be drawn, as when a save broke it, the page drawn last
/// stays, with the reason under it.
fn watch(gpa: std.mem.Allocator, app: *App, tty: Tty, opts: Options, files: u64, cell_then: Cell) !void {
    const before = try posix.tcgetattr(tty.file.handle);
    // Reads wait a tenth of a second: how often the files are looked at.
    try posix.tcsetattr(tty.file.handle, .DRAIN, rawMode(before, 1));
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
    var sized: ?posix.winsize = null;
    var cell = cell_then;
    var has_page = true;
    var picture: ?Picture = null;
    var top: usize = 0;
    var problem_buf: [256]u8 = undefined;
    var problem: ?[]const u8 = null;
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var buf: [4096]u8 = undefined;
    while (true) {
        const now: Seen = .{ .files = stamp(app, opts.design), .window = tty.size() orelse return };
        // Not in the middle of a save or of dragging the window's edge.
        const settled = std.meta.eql(now, seen);
        seen = now;
        var redraw = false;
        var refresh = false;
        // A failed read is tried again even so: what broke it may be in a
        // file it imports only since, which isn't watched yet.
        if (settled and read != now.files) {
            read = load(app, opts.design);
            if (read != null) {
                const page = if (opts.page) |title| pageTitled(&app.doc, title) else 0;
                has_page = page != null;
                if (page) |i| app.showPage(i);
                redraw = has_page;
            }
            problem = if (read == null)
                app.status_buf[0..app.status_len]
            else if (!has_page)
                std.mem.print(&problem_buf, "The design has no page \"{s}\"", .{opts.page.?}) catch "The design doesn't have the page"
            else
                null;
            refresh = true;
        }
        if (settled and !std.meta.eql(sized, now.window)) {
            sized = now.window;
            const about = try tty.ask("\x1b[16t", &buf);
            if (std.mem.findScalar(u8, about, ctrl_c) != null) return;
            cell = cellSize(about) orelse cell;
            redraw = has_page;
            refresh = true;
        }
        if (redraw) {
            const columns = columnsFor(app.doc.width / app.doc.height, now.window, cell, opts.width);
            const pixels = try draw(gpa, app, @as(f32, @floatFromInt(columns)) * cell.w);
            defer pixels.deinit(gpa);
            // Beside the one on the screen, which stays until this one is in.
            const next: Picture = .{
                .id = if (picture) |p| p.other() else 1,
                .width = pixels.width,
                .height = pixels.height,
                .columns = columns,
                .rows = rowsOf(pixels, columns, cell),
                .row = cell.h * @as(f32, @floatFromInt(pixels.width)) / (@as(f32, @floatFromInt(columns)) * cell.w),
            };
            out.clearRetainingCapacity();
            var keys: [16]u8 = undefined;
            try writeImage(gpa, &out.writer, pixels, try std.mem.print(&keys, "a=t,i={d}", .{next.id}));
            const answer = try tty.ask(out.written(), &buf);
            if (std.mem.findScalar(u8, answer, ctrl_c) != null) return;
            const drawn = graphicsReply(answer) orelse "no answer";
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
            if (problem) |why| try out.writer.writeAll(why) else {
                try out.writer.print("Watching {s}. Ctrl+C stops.", .{Io.Dir.path.basename(opts.design)});
                if (picture) |p| if (p.rows > high) try out.writer.writeAll(" ↑ and ↓ scroll.");
            }
            try tty.file.writeStreamingAll(tty.io, out.written());
        }

        const typed = buf[0..try posix.read(tty.file.handle, &buf)];
        if (std.mem.findScalar(u8, typed, ctrl_c) != null) return;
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

    /// Null when it doesn't say, or is gone. Asked of libc: `Io.operate`
    /// passes the address as a number, and optimized builds for the Mac then
    /// take `ws` to be unchanged.
    fn size(tty: Tty) ?posix.winsize {
        var ws: posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
        const rc = std.c.ioctl(tty.file.handle, posix.T.IOCGWINSZ, &ws);
        return if (rc < 0 or ws.row == 0 or ws.col == 0) null else ws;
    }
};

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

/// The escape codes that send `pixels`; `keys` say what to do with them.
fn writeImage(gpa: std.mem.Allocator, w: *Io.Writer, pixels: Pixels, keys: []const u8) !void {
    // Opaque, as the canvas paints a backdrop: red, green and blue do.
    const rgb = try gpa.alloc(u8, pixels.width * pixels.height * 3);
    defer gpa.free(rgb);
    for (0..pixels.width * pixels.height) |i| {
        const bgra = pixels.bytes[i * 4 ..][0..4];
        rgb[i * 3 ..][0..3].* = .{ bgra[2], bgra[1], bgra[0] };
    }
    var packed_rgb: Io.Writer.Allocating = try .initCapacity(gpa, 4096);
    defer packed_rgb.deinit();
    const history = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(history);
    var z: flate.Compress = try .init(&packed_rgb.writer, history, .zlib, .fastest);
    try z.writer.writeAll(rgb);
    try z.finish();

    // At most 4096 bytes of base64 each.
    var chunks = std.mem.window(u8, packed_rgb.written(), 3072, 3072);
    var first = true;
    while (chunks.next()) |chunk| : (first = false) {
        try w.writeAll("\x1b_G");
        if (first) try w.print("{s},f=24,o=z,s={d},v={d},", .{ keys, pixels.width, pixels.height });
        try w.print("m={d};", .{@intFromBool(chunks.index != null)});
        try std.base64.standard.Encoder.encodeWriter(w, chunk);
        try w.writeAll("\x1b\\");
    }
}

// ---- tests ---------------------------------------------------------------

const testing = std.testing;

test "the arguments are a design, a page and options, in any order" {
    const o = parse(&.{ "--width", "100", "a.kw", "--watch", "Sign in" }).?;
    try testing.expectEqualStrings("a.kw", o.design);
    try testing.expectEqualStrings("Sign in", o.page.?);
    try testing.expectEqual(100, o.width);
    try testing.expect(o.watch);
    try testing.expectEqual(null, parse(&.{"a.kw"}).?.page);
    try testing.expect(!parse(&.{"a.kw"}).?.watch);
    for ([_][]const [:0]const u8{ &.{}, &.{ "a.kw", "--width" }, &.{ "a.kw", "--width", "0" }, &.{ "a.kw", "--page" }, &.{ "a.kw", "b", "c" } }) |bad|
        try testing.expectEqual(null, parse(bad));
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

test "a picture is sent as compressed RGB in chunks the protocol allows" {
    const gpa = testing.allocator;
    // Noise, which doesn't compress: several chunks.
    var bytes: [64 * 50 * 4]u8 = undefined;
    var random: std.Random.DefaultPrng = .init(1);
    random.random().bytes(&bytes);
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try writeImage(gpa, &out.writer, .{ .bytes = &bytes, .width = 64, .height = 50 }, "a=T,I=1");

    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(gpa);
    var codes = std.mem.splitSequence(u8, std.mem.cutSuffix(u8, out.written(), "\x1b\\").?, "\x1b\\");
    var count: usize = 0;
    while (codes.next()) |code| : (count += 1) {
        const keys, const payload = std.mem.cutScalar(u8, std.mem.cutPrefix(u8, code, "\x1b_G").?, ';').?;
        const more = if (codes.peek() == null) "m=0" else "m=1";
        try testing.expectEqualStrings(if (count == 0) "a=T,I=1,f=24,o=z,s=64,v=50,m=1" else more, keys);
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
    try testing.expectEqual(64 * 50 * 3, rgb.len);
    for (0..64 * 50) |i|
        try testing.expectEqual([3]u8{ bytes[i * 4 + 2], bytes[i * 4 + 1], bytes[i * 4] }, rgb[i * 3 ..][0..3].*);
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
    const px = try draw(gpa, &app, 153);
    defer px.deinit(gpa);
    try testing.expectEqual(153, px.width);
    try testing.expectEqual(221, px.height);
    // The artboard reaches every corner, and the layer stops there.
    const last = px.width * (px.height - 1);
    for ([_]usize{ 0, last }) |left| try testing.expectEqual([4]u8{ 0, 255, 0, 255 }, px.bytes[left * 4 ..][0..4].*);
    for ([_]usize{ 0, last }) |left| try testing.expectEqual([4]u8{ 255, 0, 0, 255 }, px.bytes[(left + 152) * 4 ..][0..4].*);
}

test "a page too large for a terminal is drawn as large as one takes" {
    const gpa = testing.allocator;
    var app = try App.init(gpa, testing.io);
    defer app.deinit();
    app.doc.width = 10;
    app.doc.height = 20_000;
    const px = try draw(gpa, &app, 40);
    defer px.deinit(gpa);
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
