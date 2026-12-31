//! `just bench-terminal design.kw`: times how long `kann-was-cli terminal`
//! takes to show a page in Rex, or in another terminal that draws pictures.
//!
//! It runs the real program in a terminal of its own and passes on what that
//! and the terminal around this say to each other, as a Rex block does
//! (`rex_block.zig`). Each scenario causes a picture, such as by saving the
//! design, and takes the time until the terminal has it: right after the
//! picture goes a question that terminals answer once they are done with all
//! that came before it. As it knows nothing of how the program works, it can
//! run any build of it, so one from before a change and one from after it are
//! measured alike.
//!
//! It draws in the terminal it is started in. Without one that takes
//! pictures, as in a script or an agent's shell, it opens a session in Rex's
//! server, which needs no window, and prints what it found there.
//!
//!     just bench-terminal design.kw --json before.json
//!     just bench-terminal design.kw --compare before.json
//!
//! What it can't see is how long Rex's app then takes to put the picture on
//! the display.
const std = @import("std");
const Io = std.Io;
const posix = std.posix;
const App = @import("app.zig").App;
const Stat = @import("bench.zig").Stat;
const Child = @import("rex_block.zig").Child;
const cli = @import("cli.zig");
const document = @import("document.zig");
const mcp_socket = @import("mcp_socket.zig");
const readable = @import("terminal.zig").readable;
const storage = @import("storage.zig");

const usage =
    \\usage: kann-was-bench-terminal DESIGN.kw [PAGE] [options]
    \\  --runs N         how often each scenario runs (default 30)
    \\  --cells WxH      the terminal's size in cells (default 160x50)
    \\  --cell WxH       a cell's size in pixels (default 14x28, as Rex for Mac
    \\                   has on a Retina display)
    \\  --only NAME      run only the scenarios whose names contain NAME
    \\  --cli PATH       the kann-was-cli to time (default: the one beside this)
    \\  --json FILE      write the results as JSON
    \\  --compare FILE   print these results beside an earlier --json run
    \\
;

const Options = struct {
    design: []const u8 = "",
    page: ?[]const u8 = null,
    runs: usize = 30,
    cells: [2]u16 = .{ 160, 50 },
    cell: [2]u16 = .{ 14, 28 },
    only: ?[]const u8 = null,
    cli: ?[]const u8 = null,
    json: ?[]const u8 = null,
    compare: ?[]const u8 = null,
};

const Scenario = enum {
    /// Draws the page once and ends.
    draw,
    /// Starts to watch the page, as a pane that `--split` opens does.
    watch,
    /// The design is saved with another color in the middle of the page.
    save,
    /// An arrow key shows the next page, or the one before.
    turn,
    /// The window gets a row and a column smaller, or larger again.
    resize,
    /// An agent changes that color over MCP.
    agent,

    fn about(s: Scenario) []const u8 {
        return switch (s) {
            .draw => "run the command, which draws the page and ends",
            .watch => "start --watch, as a new pane does",
            .save => "save the design with one layer changed",
            .turn => "press an arrow key for another page",
            .resize => "resize the window",
            .agent => "change one layer over MCP",
        };
    }
};

/// One scenario's numbers: milliseconds from the cause until the terminal has
/// the picture, how much of that passed before it was sent any of it, and
/// how much it was sent.
const Result = struct {
    name: []const u8,
    shown: Stat,
    before_sending: Stat,
    kib: Stat,
};

const Report = struct {
    terminal: []const u8,
    design: []const u8,
    cells: [2]u16,
    cell: [2]u16,
    runs: usize,
    results: []const Result,
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    const opts = parse(args) catch {
        std.debug.print("{s}", .{usage});
        std.process.exit(2);
    };
    const tty = openTty(io) orelse {
        // Started by itself below, or by hand in Rex's own terminal.
        if (init.environ_map.get("REX_BLOCK") != null) fail("this terminal takes no pictures", .{});
        return inRex(init, args);
    };
    const before = try posix.tcgetattr(tty);
    try posix.tcsetattr(tty, .FLUSH, raw(before));
    const results = run(init, opts, tty);
    writeAll(tty, "\x1b_Ga=d,d=A,q=2\x1b\\\x1b[?1049l\x1b[?25h\x1b[?7h") catch {};
    posix.tcsetattr(tty, .FLUSH, before) catch {};

    const report: Report = .{
        .terminal = try arena.print("{s} {s}", .{ init.environ_map.get("TERM_PROGRAM") orelse "unknown", init.environ_map.get("TERM_PROGRAM_VERSION") orelse "" }),
        .design = Io.Dir.path.basename(opts.design),
        .cells = opts.cells,
        .cell = opts.cell,
        .runs = opts.runs,
        .results = results catch |e| fail("{t}", .{e}),
    };
    var buf: [4096]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(io, &buf);
    if (opts.compare) |path| {
        const text = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(16 << 20)) catch |e| fail("couldn't read {s}: {t}", .{ path, e });
        const old = std.json.parseFromSliceLeaky(Report, arena, text, .{ .ignore_unknown_fields = true }) catch |e| fail("{s} is no report of this: {t}", .{ path, e });
        try printCompare(&out.interface, old, report);
    } else try printTable(&out.interface, report);
    try out.interface.flush();
    if (opts.json) |path| try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = try std.json.Stringify.valueAlloc(arena, report, .{ .whitespace = .indent_2 }) });
}

fn fail(comptime format: []const u8, args: anytype) noreturn {
    std.debug.print("kann-was-bench-terminal: " ++ format ++ "\n", args);
    std.process.exit(1);
}

fn parse(args: []const [:0]const u8) !Options {
    var o: Options = .{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (!std.mem.startsWith(u8, a, "--")) {
            if (o.design.len == 0) o.design = a else if (o.page == null) o.page = a else return error.UnknownArgument;
            continue;
        }
        i += 1;
        if (i == args.len) return error.MissingValue;
        const v = args[i];
        if (std.mem.eql(u8, a, "--runs")) {
            o.runs = @max(1, try std.fmt.parseInt(usize, v, 10));
        } else if (std.mem.eql(u8, a, "--cells")) {
            o.cells = try parseSize(v);
        } else if (std.mem.eql(u8, a, "--cell")) {
            o.cell = try parseSize(v);
        } else if (std.mem.eql(u8, a, "--only")) {
            o.only = v;
        } else if (std.mem.eql(u8, a, "--cli")) {
            o.cli = v;
        } else if (std.mem.eql(u8, a, "--json")) {
            o.json = v;
        } else if (std.mem.eql(u8, a, "--compare")) {
            o.compare = v;
        } else return error.UnknownOption;
    }
    if (o.design.len == 0) return error.MissingDesign;
    return o;
}

fn parseSize(v: []const u8) ![2]u16 {
    const w, const h = std.mem.cutScalar(u8, v, 'x') orelse return error.NoSize;
    return .{ try std.fmt.parseInt(u16, w, 10), try std.fmt.parseInt(u16, h, 10) };
}

// ---- a session in Rex ------------------------------------------------------

/// Runs this program again with the same arguments in a new session of Rex's
/// server, and prints what it prints there.
fn inRex(init: std.process.Init, args: []const [:0]const u8) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const rex = if (init.environ_map.get("REX_BIN_DIR")) |dir| try Io.Dir.path.join(arena, &.{ dir, "rex" }) else "rex";
    const printed = try arena.print("/tmp/kann-was-bench-{d}.txt", .{std.c.getpid()});
    defer Io.Dir.deleteFileAbsolute(io, printed) catch {};
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ rex, "new", "--json", "--keep-open", "--shell=none", "--cwd", try std.process.currentPathAlloc(io, arena), "--", "/bin/sh", "-c", "to=$1; shift; exec \"$@\" >\"$to\" 2>&1", "sh", printed, try std.process.executablePathAlloc(io, arena) });
    for (args[1..]) |a| try argv.append(arena, a);
    std.debug.print("This terminal takes no pictures: running in a session of Rex's server.\n", .{});
    const made = std.process.run(arena, io, .{ .argv = argv.items }) catch |e| fail("couldn't run {s}: {t}", .{ rex, e });
    const Session = struct { session_id: []const u8, initial_windows: []const struct { block_ids: []const []const u8 } };
    const session = std.json.parseFromSliceLeaky(Session, arena, made.stdout, .{ .ignore_unknown_fields = true }) catch fail("rex new failed: {s}", .{made.stderr});
    const ended = try std.process.run(arena, io, .{ .argv = &.{ rex, "wait", session.initial_windows[0].block_ids[0] } });
    _ = try std.process.run(arena, io, .{ .argv = &.{ rex, "kill", session.session_id } });
    try Io.File.stdout().writeStreamingAll(io, try Io.Dir.cwd().readFileAlloc(io, printed, arena, .unlimited));
    if (!std.meta.eql(ended.term, .{ .exited = 0 })) std.process.exit(1);
}

// ---- the scenarios ---------------------------------------------------------

const Sample = struct { shown: f64, before_sending: f64, kib: f64 };

fn run(init: std.process.Init, opts: Options, tty: posix.fd_t) ![]const Result {
    const io = init.io;
    const arena = init.arena.allocator();
    const program = opts.cli orelse try Io.Dir.path.join(arena, &.{ Io.Dir.path.dirname(try std.process.executablePathAlloc(io, arena)).?, "kann-was-cli" });
    // Not the design itself, which stays as it is.
    const root = try arena.print("/tmp/kann-was-bench-{d}", .{std.c.getpid()});
    defer Io.Dir.cwd().deleteTree(io, root) catch {};
    const copies = try copyDesign(init, opts, root);
    const design = copies.path;

    var results: std.ArrayList(Result) = .empty;
    for (std.enums.values(Scenario)) |scenario| {
        if (opts.only) |o| if (std.mem.find(u8, @tagName(scenario), o) == null) continue;
        if (scenario == .turn and copies.pages < 2) continue;
        try writeAll(tty, "\x1b_Ga=d,d=A,q=2\x1b\\\x1b[?1049h\x1b[2J");
        const samples = try arena.alloc(Sample, opts.runs);
        var argv: std.ArrayList(?[*:0]const u8) = .empty;
        try argv.appendSlice(arena, &.{ try arena.dupeSentinel(u8, program, 0), "terminal", design });
        if (opts.page) |page| try argv.append(arena, try arena.dupeSentinel(u8, page, 0));
        switch (scenario) {
            .draw => {},
            .agent => try argv.append(arena, "--mcp"),
            else => try argv.append(arena, "--watch"),
        }
        const command = try argv.toOwnedSliceSentinel(arena, null);

        if (scenario == .draw or scenario == .watch) {
            for (samples) |*s| {
                // The one before may take a while to go, with what it has of
                // the GPU.
                try io.sleep(.fromMilliseconds(200), .awake);
                const start = Io.Clock.awake.now(io);
                var relay: Relay = try .start(io, init.gpa, tty, command, opts);
                defer relay.stop();
                s.* = try relay.sample(start);
            }
        } else {
            var relay: Relay = try .start(io, init.gpa, tty, command, opts);
            defer relay.stop();
            _ = try relay.sample(Io.Clock.awake.now(io));
            var agent: ?Agent = null;
            defer if (agent) |a| a.stream.close(io);
            if (scenario == .agent) {
                relay.expect();
                agent = try .connect(init, relay.child.pid, copies);
                _ = try relay.sample(Io.Clock.awake.now(io));
            }
            var random: std.Random.DefaultPrng = .init(1);
            for (samples, 0..) |*s, i| {
                // At any moment of a program that only looks now and then.
                try io.sleep(.fromMilliseconds(random.random().uintLessThan(u32, 100)), .awake);
                relay.expect();
                const start = Io.Clock.awake.now(io);
                switch (scenario) {
                    .draw, .watch => unreachable,
                    .save => try copies.save(io, 1 - i % 2),
                    .turn => try writeAll(relay.child.pty, if (i % 2 == 0) "\x1b[C" else "\x1b[D"),
                    .resize => relay.resize(if (i % 2 == 0) .{ opts.cells[0] - 1, opts.cells[1] - 1 } else opts.cells),
                    .agent => try agent.?.recolor(1 - i % 2),
                }
                s.* = try relay.sample(start);
            }
        }
        const values = try arena.alloc(f64, samples.len);
        var result: Result = undefined;
        result.name = @tagName(scenario);
        inline for (@typeInfo(Sample).@"struct".field_names) |field| {
            for (values, samples) |*v, s| v.* = @field(s, field);
            @field(result, field) = .of(values);
        }
        try results.append(arena, result);
    }
    return results.items;
}

/// Two states of the design, a file that is one of them, and how many pages
/// it has.
const Copies = struct {
    path: [:0]const u8,
    texts: [2][]const u8,
    pages: usize,
    /// The layer that differs, in design units.
    x: f32,
    y: f32,
    side: f32,

    const colors = [2]u24{ 0xFF6B4A, 0x2D4A3E };

    /// As editors do: another file takes the place of the one there was.
    fn save(copies: Copies, io: Io, which: usize) !void {
        var file = try Io.Dir.cwd().createFileAtomic(io, copies.path, .{ .replace = true });
        defer file.deinit(io);
        try file.file.writeStreamingAll(io, copies.texts[which]);
        try file.replace(io);
    }
};

/// Writes a copy of the design under `root` with a square in the middle of
/// the page, whose color is what changes.
fn copyDesign(init: std.process.Init, opts: Options, root: []const u8) !Copies {
    const io = init.io;
    const arena = init.arena.allocator();
    var app = try App.init(init.gpa, io);
    defer app.deinit();
    app.openPath(opts.design);
    if (app.path == null) return error.NoDesign;
    if (opts.page) |title| app.showPage(cli.pageTitled(&app.doc, title) orelse return error.NoSuchPage);

    // Deep enough for imports from folders above.
    const dir = try Io.Dir.path.join(arena, &.{ root, "1/2/3/4" });
    try Io.Dir.cwd().createDirPath(io, dir);
    for (app.source.imported.items) |f| {
        const to = try Io.Dir.path.resolve(arena, &.{ dir, f.path });
        if (!std.mem.startsWith(u8, to, root)) return error.ImportsFromTooFarUp;
        const from = try Io.Dir.path.join(arena, &.{ Io.Dir.path.dirname(opts.design) orelse ".", f.path });
        try Io.Dir.cwd().createDirPath(io, Io.Dir.path.dirname(to).?);
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = to, .data = try Io.Dir.cwd().readFileAlloc(io, from, arena, .limited(storage.max_file_bytes)) });
    }

    var copies: Copies = undefined;
    copies.pages = app.doc.pageCount();
    copies.side = @round(@min(app.doc.width, app.doc.height) / 8);
    copies.x = @round((app.doc.width - copies.side) / 2);
    copies.y = @round((app.doc.height - copies.side) / 2);
    const id = try app.doc.insert(.{ .id = 0, .kind = .rect, .name = "Bench", .x = copies.x, .y = copies.y, .w = copies.side, .h = copies.side });
    for (&copies.texts, Copies.colors) |*text, color| {
        app.doc.find(id).?.fill = .hex(color);
        var out: Io.Writer.Allocating = .init(arena);
        try storage.save(&app.doc, app.source, &out.writer);
        text.* = out.written();
    }
    copies.path = try arena.printSentinel("{s}/design.kw", .{dir}, 0);
    try copies.save(io, 0);
    return copies;
}

/// An agent's connection to the program started with `--mcp`.
const Agent = struct {
    io: Io,
    stream: Io.net.Stream,

    /// Connects and adds a layer over the one in the design, whose color
    /// then changes.
    fn connect(init: std.process.Init, pid: posix.pid_t, copies: Copies) !Agent {
        var dir_buf: [mcp_socket.max_path:0]u8 = undefined;
        const dir = try mcp_socket.privateDir(&dir_buf, .{ .runtime_dir = init.environ_map.get("XDG_RUNTIME_DIR") });
        var buf: [mcp_socket.max_path:0]u8 = undefined;
        const address = try Io.net.UnixAddress.init(try mcp_socket.socketPath(&buf, dir, pid));
        const agent: Agent = .{ .io = init.io, .stream = try address.connect(init.io) };
        try agent.call("create_layer", "\"kind\":\"frame\",\"ref\":\"bench\",\"x\":{d},\"y\":{d},\"width\":{d},\"height\":{d},\"fill\":\"#{X:0>6}\"", .{ copies.x, copies.y, copies.side, copies.side, Copies.colors[0] });
        return agent;
    }

    fn recolor(agent: Agent, which: usize) !void {
        try agent.call("update_layer", "\"id\":\"bench\",\"fill\":\"#{X:0>6}\"", .{Copies.colors[which]});
    }

    /// Doesn't wait for the answer. Those to the calls before are dropped, as
    /// the program waits once too many are left.
    fn call(agent: Agent, tool: []const u8, comptime format: []const u8, args: anytype) !void {
        var answers: [4096]u8 = undefined;
        while (readable(1, .{agent.stream.socket.handle}, 0)[0]) if (try posix.read(agent.stream.socket.handle, &answers) == 0) return error.ProgramGone;
        var buf: [512]u8 = undefined;
        var w: Io.Writer = .fixed(&buf);
        try w.print("{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{{\"name\":\"{s}\",\"arguments\":{{", .{tool});
        try w.print(format, args);
        try w.writeAll("}}}\n");
        try writeAll(agent.stream.socket.handle, w.buffered());
    }
};

// ---- between the program and the terminal ----------------------------------

/// The program and the terminal, and what passes between them.
const Relay = struct {
    io: Io,
    gpa: std.mem.Allocator,
    tty: posix.fd_t,
    child: Child,
    cell: [2]u16,
    ended: bool = false,
    /// Reads what the program sends.
    codes: Codes = .{},
    /// What the terminal sent of an answer that isn't all here yet.
    answer: std.ArrayList(u8) = .empty,
    /// Whose questions the terminal still has to answer, in order.
    asked: std.ArrayList(enum { program, bench }) = .empty,
    /// What it said besides pictures, to show when none came.
    said: std.ArrayList(u8) = .empty,
    /// Since `expect`: how much was sent, when the first picture began to
    /// and when the terminal had the last.
    bytes: usize = 0,
    began: ?Io.Timestamp = null,
    shown: ?Io.Timestamp = null,

    /// How long nothing is said once a cause has had all its effect, in
    /// milliseconds: longer than a program that looks ten times a second
    /// takes to look twice.
    const quiet = 250;
    /// How long a picture may take, in seconds.
    const patience = 30;

    fn start(io: Io, gpa: std.mem.Allocator, tty: posix.fd_t, command: [:null]const ?[*:0]const u8, opts: Options) !Relay {
        return .{ .io = io, .gpa = gpa, .tty = tty, .cell = opts.cell, .child = try .start(command, windowOf(opts.cells, opts.cell)) };
    }

    fn windowOf(cells: [2]u16, cell: [2]u16) posix.winsize {
        return .{ .col = cells[0], .row = cells[1], .xpixel = cells[0] *| cell[0], .ypixel = cells[1] *| cell[1] };
    }

    fn stop(r: *Relay) void {
        _ = r.child.stop();
        r.answer.deinit(r.gpa);
        r.asked.deinit(r.gpa);
        r.said.deinit(r.gpa);
        // It had no time to clean up.
        writeAll(r.tty, "\x1b_Ga=d,d=A,q=2\x1b\\") catch {};
    }

    fn resize(r: *Relay, cells: [2]u16) void {
        r.child.resize(windowOf(cells, r.cell));
    }

    /// What comes from now on is the effect of the next cause.
    fn expect(r: *Relay) void {
        r.bytes = 0;
        r.began = null;
        r.shown = null;
    }

    /// Passes everything on until the picture caused at `start` is shown and
    /// nothing more comes.
    fn sample(r: *Relay, start_at: Io.Timestamp) !Sample {
        while (true) {
            const active = try r.pass(quiet);
            if (r.ended or !active) if (r.shown) |shown| if (r.asked.items.len == 0) return if (start_at.durationTo(r.began.?).toNanoseconds() < 0) error.PictureBeforeItsCause else .{
                .shown = ms(start_at, shown),
                .before_sending = ms(start_at, r.began.?),
                .kib = @as(f64, @floatFromInt(r.bytes)) / 1024,
            };
            if ((r.ended and r.asked.items.len == 0) or ms(start_at, Io.Clock.awake.now(r.io)) > patience * 1000) {
                std.debug.print("It showed no picture. It said: {s}\n", .{r.said.items});
                return error.NoPicture;
            }
        }
    }

    /// Passes on what is there, or comes within `wait` milliseconds. False
    /// when nothing did.
    fn pass(r: *Relay, wait: u32) !bool {
        const output, const answer = readable(2, .{ if (r.ended) -1 else r.child.pty, r.tty }, wait);
        if (answer) try r.takeAnswer();
        if (output) try r.takeOutput();
        return answer or output;
    }

    fn takeOutput(r: *Relay) !void {
        var buf: [64 * 1024]u8 = undefined;
        const n = posix.read(r.child.pty, &buf) catch |e| switch (e) {
            error.WouldBlock => return,
            // How Linux says that the program is gone.
            else => 0,
        };
        if (n == 0) {
            r.ended = true;
            return;
        }
        r.bytes += n;
        var sent: usize = 0;
        for (buf[0..n], 1..) |byte, end| switch (r.codes.next(byte)) {
            .more => {},
            .text => if (r.said.items.len < 4096) try r.said.append(r.gpa, byte),
            .picture_begins => if (r.began == null) {
                r.began = Io.Clock.awake.now(r.io);
            },
            .question => try r.asked.append(r.gpa, .program),
            .picture_shows => {
                try writeAll(r.tty, buf[sent..end]);
                sent = end;
                try writeAll(r.tty, "\x1b[c");
                try r.asked.append(r.gpa, .bench);
            },
        };
        try writeAll(r.tty, buf[sent..n]);
    }

    fn takeAnswer(r: *Relay) !void {
        var buf: [4096]u8 = undefined;
        const n = try posix.read(r.tty, &buf);
        if (n == 0) return error.TerminalGone;
        if (std.mem.findScalar(u8, buf[0..n], 3) != null) return error.Stopped;
        try r.answer.appendSlice(r.gpa, buf[0..n]);
        while (codeLen(r.answer.items)) |len| {
            const code = r.answer.items[0..len];
            var text: [32]u8 = undefined;
            var pass_on: []const u8 = code;
            if (std.mem.startsWith(u8, code, "\x1b[?") and code[len - 1] == 'c' and r.asked.items.len > 0) {
                if (r.asked.orderedRemove(0) == .bench) {
                    r.shown = Io.Clock.awake.now(r.io);
                    pass_on = "";
                }
            } else if (std.mem.startsWith(u8, code, "\x1b[6;") and code[len - 1] == 't') {
                // The size the program's terminal is said to have.
                pass_on = try std.mem.print(&text, "\x1b[6;{d};{d}t", .{ r.cell[1], r.cell[0] });
            }
            if (!r.ended) try writeAll(r.child.pty, pass_on);
            r.answer.replaceRangeAssumeCapacity(0, len, "");
        }
    }
};

/// How long the escape code or the character is that `s` starts with, or
/// null when it isn't all there.
fn codeLen(s: []const u8) ?usize {
    if (s.len == 0) return null;
    if (s[0] != '\x1b') return 1;
    if (s.len == 1) return null;
    switch (s[1]) {
        '[' => for (s[2..], 3..) |byte, end| if (byte >= 0x40 and byte <= 0x7E) return end,
        '_' => return (std.mem.find(u8, s, "\x1b\\") orelse return null) + 2,
        else => return 2,
    }
    return null;
}

/// Finds the pictures in what a program sends to a terminal, a byte at a
/// time.
const Codes = struct {
    state: enum { text, escape, control, keys, payload, payload_escape } = .text,
    /// The keys of a graphics code, or what is in a control code.
    keys: [128]u8 = undefined,
    len: usize = 0,
    /// Whether the picture being sent, in several codes, shows once it is
    /// there, or changes one that does.
    shows: bool = false,
    sending: bool = false,

    const Event = enum {
        more,
        text,
        /// The first code of a picture, or of something done to one.
        picture_begins,
        /// The terminal shows something else from here on.
        picture_shows,
        /// `CSI c`, which the terminal answers.
        question,
    };

    fn next(c: *Codes, byte: u8) Event {
        switch (c.state) {
            .text => if (byte == '\x1b') {
                c.state = .escape;
            } else return .text,
            .escape => {
                c.len = 0;
                c.state = switch (byte) {
                    '[' => .control,
                    '_' => .keys,
                    else => .text,
                };
            },
            .control => {
                if (byte < 0x40 or byte > 0x7E) {
                    c.keep(byte);
                    return .more;
                }
                c.state = .text;
                if (byte == 'c' and c.len == 0) return .question;
            },
            .keys => switch (byte) {
                '\x1b', ';' => {
                    c.state = if (byte == ';') .payload else .payload_escape;
                    if (c.sending) return .more;
                    // Not a question whether the terminal takes pictures, and
                    // not the removal of one.
                    const action = c.value("a") orelse "t";
                    c.shows = switch (action[0]) {
                        'T', 'p', 'f', 'a', 'c' => true,
                        else => false,
                    };
                    if (action[0] != 'q' and action[0] != 'd') return .picture_begins;
                },
                else => c.keep(byte),
            },
            .payload => if (byte == '\x1b') {
                c.state = .payload_escape;
            },
            .payload_escape => {
                c.state = .text;
                c.sending = std.mem.eql(u8, c.value("m") orelse "0", "1");
                if (!c.sending and c.shows) return .picture_shows;
            },
        }
        return .more;
    }

    fn keep(c: *Codes, byte: u8) void {
        if (c.len == c.keys.len) return;
        c.keys[c.len] = byte;
        c.len += 1;
    }

    fn value(c: *const Codes, key: []const u8) ?[]const u8 {
        var it = std.mem.splitScalar(u8, std.mem.cutPrefix(u8, c.keys[0..c.len], "G") orelse return null, ',');
        while (it.next()) |pair| {
            const k, const v = std.mem.cutScalar(u8, pair, '=') orelse continue;
            if (std.mem.eql(u8, k, key) and v.len > 0) return v;
        }
        return null;
    }
};

// ---- the terminal ----------------------------------------------------------

/// The terminal this runs in, if it has one that takes pictures.
fn openTty(io: Io) ?posix.fd_t {
    const file = Io.Dir.openFileAbsolute(io, "/dev/tty", .{ .mode = .read_write }) catch return null;
    const fd = file.handle;
    const before = posix.tcgetattr(fd) catch return null;
    posix.tcsetattr(fd, .FLUSH, raw(before)) catch return null;
    defer posix.tcsetattr(fd, .FLUSH, before) catch {};
    writeAll(fd, "\x1b_Gi=1,a=q,f=24,s=1,v=1;AAAA\x1b\\\x1b[c") catch return null;
    var buf: [256]u8 = undefined;
    var len: usize = 0;
    while (len < buf.len) {
        if (!readable(1, .{fd}, 5000)[0]) return null;
        const n = posix.read(fd, buf[len..]) catch return null;
        if (n == 0) return null;
        len += n;
        const last = std.mem.find(u8, buf[0..len], "\x1b[?") orelse continue;
        if (std.mem.findScalarPos(u8, buf[0..len], last, 'c') != null) break;
    }
    return if (std.mem.find(u8, buf[0..len], ";OK\x1b\\") != null) fd else null;
}

/// `mode` with everything passed on as it is, both ways.
fn raw(mode: posix.termios) posix.termios {
    var to = mode;
    to.iflag.ICRNL = false;
    to.iflag.IXON = false;
    to.oflag.OPOST = false;
    to.lflag.ECHO = false;
    to.lflag.ICANON = false;
    to.lflag.ISIG = false;
    to.lflag.IEXTEN = false;
    to.cc[@backingInt(posix.V.MIN)] = 1;
    to.cc[@backingInt(posix.V.TIME)] = 0;
    return to;
}

const writeAll = @import("rex_block.zig").writeAll;

fn ms(a: Io.Timestamp, b: Io.Timestamp) f64 {
    return @as(f64, @floatFromInt(a.durationTo(b).toNanoseconds())) / 1e6;
}

// ---- the report ------------------------------------------------------------

fn printTable(w: *Io.Writer, r: Report) !void {
    try w.print("\n{s} in {s}, {d} x {d} cells of {d} x {d} pixels, {d} runs each\n", .{ r.design, r.terminal, r.cells[0], r.cells[1], r.cell[0], r.cell[1], r.runs });
    try w.writeAll("ms until shown    median    p95    max | before sending     KiB |\n");
    for (r.results) |x| {
        try w.print("{s:<16} {d:>7.1} {d:>6.1} {d:>6.1} | {d:>14.1} {d:>7.1} | ", .{ x.name, x.shown.median, x.shown.p95, x.shown.max, x.before_sending.median, x.kib.median });
        if (std.meta.stringToEnum(Scenario, x.name)) |s| try w.writeAll(s.about());
        try w.writeAll("\n");
    }
}

fn printCompare(w: *Io.Writer, before: Report, after: Report) !void {
    try w.print("\n{s} in {s}, {d} x {d} cells of {d} x {d} pixels\n", .{ after.design, after.terminal, after.cells[0], after.cells[1], after.cell[0], after.cell[1] });
    if (!std.meta.eql(before.cells, after.cells) or !std.meta.eql(before.cell, after.cell) or !std.mem.eql(u8, before.design, after.design))
        try w.print("The earlier run was of another size or design: {s}, {d} x {d} cells of {d} x {d} pixels.\n", .{ before.design, before.cells[0], before.cells[1], before.cell[0], before.cell[1] });
    try w.writeAll("ms until shown   before (p95)       after (p95)        faster   KiB before  after\n");
    for (after.results) |a| {
        const b = for (before.results) |b| {
            if (std.mem.eql(u8, b.name, a.name)) break b;
        } else continue;
        try w.print("{s:<12} {d:>8.1} ({d:>6.1})   {d:>7.1} ({d:>6.1})   {d:>6.1}x   {d:>8.1} {d:>7.1}\n", .{
            a.name, b.shown.median, b.shown.p95, a.shown.median, a.shown.p95, b.shown.median / @max(a.shown.median, 1e-6), b.kib.median, a.kib.median,
        });
    }
}

// ---- tests -----------------------------------------------------------------

test "a picture counts as shown where the terminal has all of it and shows it" {
    const Expected = struct { sent: []const u8, events: []const Codes.Event };
    for ([_]Expected{
        // Sent in two codes, then placed.
        .{ .sent = "\x1b_Ga=t,i=1,m=1;AAAA\x1b\\\x1b_Gm=0;AAAA\x1b\\\x1b[c\x1b[H\x1b_Ga=p,i=1,q=2\x1b\\", .events = &.{ .picture_begins, .question, .picture_begins, .picture_shows } },
        .{ .sent = "\x1b_Ga=T,m=1;AAAA\x1b\\\x1b_Gm=0;AAAA\x1b\\", .events = &.{ .picture_begins, .picture_shows } },
        // Neither a question nor a removal is a picture.
        .{ .sent = "\x1b_Gi=1,a=q;AAAA\x1b\\\x1b_Ga=d,d=A\x1b\\\x1b[16t\x1b[0c", .events = &.{} },
    }) |x| {
        var codes: Codes = .{};
        var events: std.ArrayList(Codes.Event) = .empty;
        defer events.deinit(std.testing.allocator);
        for (x.sent) |byte| {
            const e = codes.next(byte);
            if (e != .more and e != .text) try events.append(std.testing.allocator, e);
        }
        try std.testing.expectEqualSlices(Codes.Event, x.events, events.items);
    }
}

test "answers are taken from the terminal one by one, also when they come in parts" {
    try std.testing.expectEqual(9, codeLen("\x1b[?62;22c\x1b[6;16;8t").?);
    try std.testing.expectEqual(null, codeLen("\x1b[?62;2"));
    try std.testing.expectEqual(null, codeLen("\x1b_Gi=1;OK\x1b"));
    try std.testing.expectEqual(11, codeLen("\x1b_Gi=1;OK\x1b\\").?);
    try std.testing.expectEqual(1, codeLen("ab").?);
}
