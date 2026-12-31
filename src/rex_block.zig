//! The Rex block `design.kann-was.show`: `kann-was-cli terminal --rex-plugin`,
//! which Rex runs once for all of them when its init.lua has
//!
//!     rex.plugin{ name = "kann-was", command = { "/path/to/kann-was-cli", "terminal", "--rex-plugin" } }
//!
//! Rex and its plugins exchange JSON messages, one to a line, over two pipes.
//! What a block shows goes to a socket instead, as the output of a terminal
//! program, and what is typed in it comes back there. So each block runs
//! `kann-was-cli terminal --watch` in a terminal of its own, and this passes
//! both on.
//!
//! Rex doesn't document this yet. It is what Rex 1.1.0-preview.4 does with
//! its own plugins, at the API revision below. Later versions of Rex go on
//! speaking the revisions before theirs.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const posix = std.posix;
const c = std.c;
const json = std.json;

pub const flavor = creator ++ ".show";
const creator = "design.kann-was";
const api_revision = 69;

/// What a block is made with. Rex keeps it, and makes the block again from
/// it after a restart.
pub const Options = struct {
    path: []const u8,
    page: ?[]const u8 = null,
    frame: ?[]const u8 = null,
    width: ?u16 = null,
    mcp: bool = false,
};

const options_schema =
    \\{"type":"object","properties":{
    ++
    \\"path":{"type":"string","description":"The absolute path of the design, a .kw or .fig file"},
    ++
    \\"page":{"type":"string","description":"The page's title; the first page without it"},
    ++
    \\"frame":{"type":"string","description":"Draw only this frame of the page, given by its path, such as card/actions"},
    ++
    \\"width":{"type":"integer","minimum":1,"description":"Draw the page this many columns wide instead of fitting all of it in the block"},
    ++
    \\"mcp":{"type":"boolean","description":"Let agents read and change the design over MCP, with kann-was-mcp"}
    ++
    \\},"required":["path"],"additionalProperties":false}
;

/// What follows the revision in the answer to Rex's first message.
const offer =
    \\,"creators":[{"name":"
++ creator ++
    \\","title":"kann-was","description":"Shows kann-was designs","flavors":[{"name":"show","title":"kann-was Design","description":"Shows a page of a design and draws it again when the design changes","ui":["terminal"],"options_schema":
++ options_schema ++
    \\}]}]}
;

/// The fields used here of any message Rex sends.
const Message = struct {
    type: []const u8,
    id: u64 = 0,
    api_revision: u32 = 0,
    data_endpoint: []const u8 = "",
    block_id: []const u8 = "",
    seq: u64 = 0,
    options: json.Value = .null,
    stream_id: u64 = 0,
    token: []const u8 = "",
    size: Size = .{},
};

const Size = struct { columns: u16 = 0, rows: u16 = 0, cell_width: u16 = 0, cell_height: u16 = 0 };

/// Serves Rex until it says to stop or is gone.
pub fn run(init: std.process.Init) !void {
    const pipes = init.environ_map.get("REX_PLUGIN_PIPES") orelse return error.NotStartedByRex;
    const in, const out = std.mem.cutScalar(u8, pipes, ',') orelse return error.NotStartedByRex;
    var plugin: Plugin = .{
        .gpa = init.gpa,
        .io = init.io,
        // Found now, as a new build may take its place later.
        .exe = try std.process.executablePathAlloc(init.io, init.arena.allocator()),
        .in = try std.fmt.parseInt(posix.fd_t, in, 10),
        .out = try std.fmt.parseInt(posix.fd_t, out, 10),
    };
    defer plugin.deinit();
    try plugin.serve();
}

const Plugin = struct {
    gpa: Allocator,
    io: Io,
    /// The program that draws a block: this one.
    exe: [:0]const u8,
    in: posix.fd_t,
    out: posix.fd_t,
    /// Where Rex takes what the blocks show.
    endpoint: []const u8 = "",
    /// By their ids, which they own.
    blocks: std.array_hash_map.String(*Block) = .empty,

    fn deinit(p: *Plugin) void {
        for (p.blocks.values()) |b| b.deinit(p.gpa);
        p.blocks.deinit(p.gpa);
        p.gpa.free(p.endpoint);
    }

    fn serve(p: *Plugin) !void {
        keepFromChildren(p.in);
        keepFromChildren(p.out);
        var received: std.ArrayList(u8) = .empty;
        defer received.deinit(p.gpa);
        var polled: std.ArrayList(posix.pollfd) = .empty;
        defer polled.deinit(p.gpa);
        while (true) {
            polled.clearRetainingCapacity();
            try polled.append(p.gpa, .{ .fd = p.in, .events = posix.POLL.IN, .revents = 0 });
            // poll skips those below 0.
            for (p.blocks.values()) |b| for ([_]posix.fd_t{
                if (b.terminal) |t| t.socket else -1,
                if (b.terminal) |t| if (t.child) |child| child.pty else -1 else -1,
            }) |fd| try polled.append(p.gpa, .{ .fd = fd, .events = posix.POLL.IN, .revents = 0 });
            _ = try posix.poll(polled.items, -1);

            for (p.blocks.values(), 0..) |b, i| {
                if (polled.items[1 + 2 * i].revents != 0) try p.takeInput(b);
                if (polled.items[2 + 2 * i].revents != 0) try p.passOutput(b);
            }
            if (polled.items[0].revents == 0) continue;
            var buf: [4096]u8 = undefined;
            const n = try posix.read(p.in, &buf);
            if (n == 0) return;
            try received.appendSlice(p.gpa, buf[0..n]);
            var start: usize = 0;
            while (std.mem.findScalarPos(u8, received.items, start, '\n')) |newline| : (start = newline + 1) {
                if (!try p.handle(received.items[start..newline])) return;
            }
            received.replaceRangeAssumeCapacity(0, start, "");
        }
    }

    /// Does what the message in `line` says. False when it says to stop.
    fn handle(p: *Plugin, line: []const u8) !bool {
        var arena: std.heap.ArenaAllocator = .init(p.gpa);
        defer arena.deinit();
        const m = try json.parseFromSliceLeaky(Message, arena.allocator(), line, .{ .ignore_unknown_fields = true });
        const Type = enum { hello, ping, @"block.create", @"block.restore", @"block.snapshot", @"block.close", @"block.event", @"terminal.open", @"data.cancel", shutdown };
        switch (std.meta.stringToEnum(Type, m.type) orelse return true) {
            .hello => {
                p.endpoint = try p.gpa.dupe(u8, m.data_endpoint);
                const welcome = try arena.allocator().print("{{\"type\":\"welcome\",\"api_revision\":{d}{s}\n", .{ @min(api_revision, m.api_revision), offer });
                try writeAll(p.out, welcome);
            },
            // A block has nothing to save besides its options.
            .ping, .@"block.snapshot" => try p.reply(m.id, null),
            .@"block.create", .@"block.restore" => try p.reply(m.id, try p.create(m)),
            .@"block.close" => {
                if (p.blocks.fetchOrderedRemove(m.block_id)) |b| b.value.deinit(p.gpa);
                try p.reply(m.id, null);
            },
            .@"block.event" => try p.send(.{ .type = "ack", .block_id = m.block_id, .seq = m.seq }),
            .@"terminal.open" => try p.reply(m.id, try p.open(m)),
            .@"data.cancel" => if (p.blocks.get(m.block_id)) |b| if (b.terminal) |t| {
                if (t.stream == m.stream_id) try p.disconnect(b, .failed);
            },
            .shutdown => {
                try p.send(.{ .type = "bye", .reason = "shutdown" });
                return false;
            },
        }
        return true;
    }

    fn send(p: *Plugin, message: anytype) !void {
        const line = try json.Stringify.valueAlloc(p.gpa, message, .{ .emit_null_optional_fields = false });
        defer p.gpa.free(line);
        try writeAll(p.out, line);
        try writeAll(p.out, "\n");
    }

    const Failure = struct { code: []const u8, message: []const u8 };

    fn reply(p: *Plugin, id: u64, failure: ?Failure) !void {
        try p.send(.{ .type = "reply", .id = id, .@"error" = failure });
    }

    /// Makes the block, which shows nothing until Rex opens its terminal.
    fn create(p: *Plugin, m: Message) !?Failure {
        const b = try p.gpa.create(Block);
        b.* = .{ .arena = .init(p.gpa) };
        errdefer b.deinit(p.gpa);
        const arena = b.arena.allocator();
        const options = json.parseFromValueLeaky(Options, arena, m.options, .{}) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                b.deinit(p.gpa);
                return .{ .code = "invalid_input", .message = "the options are path, the design's absolute path, and if you like page, frame, width and mcp" };
            },
        };
        // Rex doesn't say which directory a relative one would be in.
        if (!Io.Dir.path.isAbsolute(options.path) or options.width == 0) {
            b.deinit(p.gpa);
            return .{ .code = "invalid_input", .message = "path must be absolute, and width at least 1" };
        }
        var argv: std.ArrayList(?[*:0]const u8) = .empty;
        try argv.appendSlice(arena, &.{ p.exe, "terminal", try arena.dupeSentinel(u8, options.path, 0) });
        if (options.page) |page| try argv.append(arena, try arena.dupeSentinel(u8, page, 0));
        if (options.frame) |path| try argv.appendSlice(arena, &.{ "--frame", try arena.dupeSentinel(u8, path, 0) });
        if (options.width) |width| try argv.appendSlice(arena, &.{ "--width", try arena.printSentinel("{d}", .{width}, 0) });
        try argv.append(arena, if (options.mcp) "--mcp" else "--watch");
        b.argv = try argv.toOwnedSliceSentinel(arena, null);
        b.id = try arena.dupe(u8, m.block_id);
        b.title = Io.Dir.path.basename(options.path);
        try p.blocks.put(p.gpa, b.id, b);
        return null;
    }

    /// Connects the block to the terminal Rex has for it, and draws in it.
    fn open(p: *Plugin, m: Message) !?Failure {
        const b = p.blocks.get(m.block_id) orelse return .{ .code = "invalid_input", .message = "there is no such block" };
        if (b.terminal != null) try p.disconnect(b, .failed);
        var hello: [17]u8 = .{1} ++ @as([16]u8, @splat(0));
        std.base64.url_safe_no_pad.Decoder.decode(hello[1..], m.token) catch
            return .{ .code = "invalid_input", .message = "the token isn't 16 bytes" };
        const address = Io.net.UnixAddress.init(p.endpoint) catch return .{ .code = "internal", .message = "the data endpoint is no socket" };
        const stream = address.connect(p.io) catch return .{ .code = "internal", .message = "the data endpoint doesn't answer" };
        const socket = stream.socket.handle;
        keepFromChildren(socket);
        b.terminal = .{ .socket = socket, .stream = m.stream_id, .size = .{
            .col = m.size.columns,
            .row = m.size.rows,
            .xpixel = m.size.columns *| m.size.cell_width,
            .ypixel = m.size.rows *| m.size.cell_height,
        } };
        const t = &b.terminal.?;
        // The token says which block this is.
        t.show(&hello);
        t.sent = 0;
        t.show("\x1b]2;");
        t.show(b.title);
        t.show("\x1b\\");
        t.child = try .start(b.argv, t.size);
        return null;
    }

    const Ending = enum {
        /// Closes the block too.
        done,
        failed,
    };

    fn disconnect(p: *Plugin, b: *Block, ending: Ending) !void {
        const t = &b.terminal.?;
        const sent = t.sent;
        const stream = t.stream;
        t.deinit(p.gpa);
        b.terminal = null;
        try p.send(.{ .type = "data.closed", .block_id = b.id, .stream_id = stream, .count = sent, .terminal_result = ending });
    }

    /// Passes on what Rex sends to the block: what is typed in it, and its
    /// size when that changes. Each part starts with its kind and length.
    fn takeInput(p: *Plugin, b: *Block) !void {
        const t = &b.terminal.?;
        var buf: [4096]u8 = undefined;
        const n = posix.read(t.socket, &buf) catch 0;
        if (n == 0) return p.disconnect(b, .failed);
        try t.received.appendSlice(p.gpa, buf[0..n]);
        var rest: []const u8 = t.received.items;
        while (rest.len >= 5) {
            const len = std.mem.readInt(u32, rest[1..5], .big);
            if (rest.len - 5 < len) break;
            const part = rest[5..][0..len];
            switch (rest[0]) {
                1 => if (t.child) |child| {
                    // Doesn't wait: what is typed faster than the page is
                    // drawn is lost once the terminal holds no more of it.
                    _ = c.write(child.pty, part.ptr, part.len);
                } else if (std.mem.findScalar(u8, part, 3) != null) {
                    return p.disconnect(b, .done);
                } else if (std.mem.findScalar(u8, part, '\r') != null) {
                    t.show("\x1b[H\x1b[2J");
                    t.child = try .start(b.argv, t.size);
                },
                2 => if (len == 16) {
                    var size: [4]u16 = undefined;
                    for (&size, 0..) |*s, i| s.* = std.math.lossyCast(u16, std.mem.readInt(u32, part[4 * i ..][0..4], .big));
                    t.size = .{ .col = size[0], .row = size[1], .xpixel = size[0] *| size[2], .ypixel = size[1] *| size[3] };
                    if (t.child) |child| child.resize(t.size);
                },
                // Who typed it, and whether anyone looks at the block.
                else => {},
            }
            rest = rest[5 + len ..];
        }
        t.received.replaceRangeAssumeCapacity(0, t.received.items.len - rest.len, "");
    }

    /// Shows what the block's program prints. Once that ends the block
    /// closes, or stays with what the program said went wrong.
    fn passOutput(p: *Plugin, b: *Block) !void {
        // Its end may have come with the input just before this.
        const t = &(b.terminal orelse return);
        const child = t.child orelse return;
        var buf: [16 * 1024]u8 = undefined;
        const n = posix.read(child.pty, &buf) catch |e| switch (e) {
            error.WouldBlock => return,
            // How Linux says that the program is gone.
            else => 0,
        };
        if (n > 0) return t.show(buf[0..n]);
        t.child = null;
        if (child.stop() == 0) return p.disconnect(b, .done);
        t.show("\r\nEnter tries again. Ctrl+C closes this.");
    }
};

const Block = struct {
    /// Holds the rest.
    arena: std.heap.ArenaAllocator,
    id: []const u8 = "",
    title: []const u8 = "",
    argv: [:null]const ?[*:0]const u8 = &.{},
    terminal: ?Terminal = null,

    fn deinit(b: *Block, gpa: Allocator) void {
        if (b.terminal) |*t| t.deinit(gpa);
        b.arena.deinit();
        gpa.destroy(b);
    }
};

/// The terminal Rex has for a block.
const Terminal = struct {
    socket: posix.fd_t,
    stream: u64,
    size: posix.winsize,
    /// What draws in it; null after that failed.
    child: ?Child = null,
    /// How many bytes were shown.
    sent: u64 = 0,
    received: std.ArrayList(u8) = .empty,

    fn deinit(t: *Terminal, gpa: Allocator) void {
        if (t.child) |child| _ = child.stop();
        _ = c.close(t.socket);
        t.received.deinit(gpa);
    }

    /// When Rex no longer takes it, reading the socket says so too.
    fn show(t: *Terminal, bytes: []const u8) void {
        writeAll(t.socket, bytes) catch return;
        t.sent += bytes.len;
    }
};

/// The request, which Zig leaves out for the Mac.
const set_window_size: c_int = if (builtin.os.tag.isDarwin()) @bitCast(@as(c_uint, 0x80087467)) else posix.T.IOCSWINSZ;

/// A program in a terminal of its own.
pub const Child = struct {
    pid: c.pid_t,
    pty: posix.fd_t,

    extern "c" fn forkpty(pty: *c_int, name: ?[*:0]u8, mode: ?*const posix.termios, size: ?*const posix.winsize) c.pid_t;

    pub fn start(argv: [:null]const ?[*:0]const u8, size: posix.winsize) !Child {
        var pty: c_int = undefined;
        const pid = forkpty(&pty, null, null, &size);
        if (pid < 0) return error.SystemResources;
        if (pid == 0) {
            _ = c.execve(argv[0].?, argv, c.environ);
            c._exit(127);
        }
        keepFromChildren(pty);
        const flags = c.fcntl(pty, posix.F.GETFL);
        _ = c.fcntl(pty, posix.F.SETFL, flags | @as(c_int, @bitCast(posix.O{ .NONBLOCK = true })));
        return .{ .pid = pid, .pty = pty };
    }

    pub fn resize(child: Child, size: posix.winsize) void {
        _ = c.ioctl(child.pty, set_window_size, &size);
    }

    /// Ends it as closing a terminal does, if it still runs. Returns its exit
    /// code, or null when a signal ended it.
    pub fn stop(child: Child) ?u8 {
        // No program is left to write to it.
        _ = c.kill(child.pid, .HUP);
        _ = c.close(child.pty);
        var status: c_int = 0;
        while (c.waitpid(child.pid, &status, 0) < 0) if (posix.errno(-1) != .INTR) return null;
        const s: u32 = @bitCast(status);
        return if (posix.W.IFEXITED(s)) posix.W.EXITSTATUS(s) else null;
    }
};

/// The blocks' programs don't get it: it would stay open as long as they run.
fn keepFromChildren(fd: posix.fd_t) void {
    _ = c.fcntl(fd, posix.F.SETFD, @as(c_int, posix.FD_CLOEXEC));
}

pub fn writeAll(fd: posix.fd_t, bytes: []const u8) !void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = c.write(fd, rest.ptr, rest.len);
        switch (posix.errno(n)) {
            .SUCCESS => rest = rest[@intCast(n)..],
            .INTR => {},
            else => return error.WriteFailed,
        }
    }
}

// ---- tests ---------------------------------------------------------------

const testing = std.testing;

/// Rex's side of a plugin that runs `script` in place of kann-was-cli.
const FakeRex = struct {
    tmp: testing.TmpDir,
    listening: Io.net.Server,
    plugin: Plugin,
    thread: std.Thread = undefined,
    to: posix.fd_t,
    from: posix.fd_t,

    fn start(rex: *FakeRex, arena: Allocator, script: []const u8) !void {
        const io = testing.io;
        rex.tmp = testing.tmpDir(.{});
        try rex.tmp.dir.writeFile(io, .{ .sub_path = "cli", .data = script, .flags = .{ .permissions = .executable_file } });
        const dir = try rex.tmp.dir.realPathFileAlloc(io, ".", arena);
        const endpoint = try arena.print("{s}/s", .{dir});
        rex.listening = try (try Io.net.UnixAddress.init(endpoint)).listen(io, .{});
        var down: [2]posix.fd_t = undefined;
        var up: [2]posix.fd_t = undefined;
        try testing.expectEqual(0, c.pipe(&down));
        try testing.expectEqual(0, c.pipe(&up));
        for (down ++ up) |fd| keepFromChildren(fd);
        rex.to = down[1];
        rex.from = up[0];
        rex.plugin = .{ .gpa = testing.allocator, .io = io, .exe = try arena.printSentinel("{s}/cli", .{dir}, 0), .in = down[0], .out = up[1] };
        rex.thread = try .spawn(.{}, Plugin.serve, .{&rex.plugin});
        try rex.say(try arena.print("{{\"type\":\"hello\",\"api_revision\":70,\"data_endpoint\":\"{s}\"}}", .{endpoint}));
    }

    fn stop(rex: *FakeRex) void {
        _ = c.close(rex.to);
        rex.thread.join();
        rex.plugin.deinit();
        for ([_]posix.fd_t{ rex.from, rex.plugin.in, rex.plugin.out }) |fd| _ = c.close(fd);
        rex.listening.deinit(testing.io);
        rex.tmp.cleanup();
    }

    fn say(rex: *FakeRex, message: []const u8) !void {
        try writeAll(rex.to, message);
        try writeAll(rex.to, "\n");
    }

    /// The plugin's next message.
    fn hear(rex: *FakeRex, arena: Allocator) ![]const u8 {
        var line: std.ArrayList(u8) = .empty;
        while (true) {
            var byte: [1]u8 = undefined;
            if (try posix.read(rex.from, &byte) == 0) return error.EndOfStream;
            if (byte[0] == '\n') return line.items;
            try line.append(arena, byte[0]);
        }
    }
};

/// Reads what a block shows until it ends in `end`.
fn expectShown(fd: posix.fd_t, arena: Allocator, end: []const u8) ![]const u8 {
    var shown: std.ArrayList(u8) = .empty;
    while (!std.mem.endsWith(u8, shown.items, end)) {
        var byte: [1]u8 = undefined;
        if (try posix.read(fd, &byte) == 0) {
            std.debug.print("shown until its end: {s}\n", .{shown.items});
            return error.EndOfStream;
        }
        try shown.append(arena, byte[0]);
    }
    return shown.items;
}

test "a block runs kann-was-cli in Rex's terminal, tries again when it fails and closes when it stops" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rex: FakeRex = undefined;
    // Fails the first time, as when the design is gone.
    try rex.start(arena,
        \\#!/bin/sh
        \\cd "$(dirname "$0")"
        \\if ! [ -e ran ]; then touch ran; echo "no design"; exit 1; fi
        \\printf '%s|' "$@"; stty size
        \\read -r typed; echo "typed $typed"; stty size
        \\read -r typed
        \\
    );
    defer rex.stop();
    // Newer than the plugin, which answers with the revision it knows.
    try testing.expectStringStartsWith(try rex.hear(arena), "{\"type\":\"welcome\",\"api_revision\":69,\"creators\":[{\"name\":\"design.kann-was\"");

    try rex.say("{\"type\":\"block.create\",\"id\":1,\"block_id\":\"b\",\"options\":{\"path\":\"a.kw\"}}");
    try testing.expectStringStartsWith(try rex.hear(arena), "{\"type\":\"reply\",\"id\":1,\"error\":{\"code\":\"invalid_input\"");
    try rex.say("{\"type\":\"block.create\",\"id\":2,\"block_id\":\"b\",\"options\":{\"path\":\"/x/a.kw\",\"page\":\"Sign in\",\"frame\":\"card/ok\",\"width\":30}}");
    try testing.expectEqualStrings("{\"type\":\"reply\",\"id\":2}", try rex.hear(arena));
    try rex.say("{\"type\":\"block.event\",\"block_id\":\"b\",\"seq\":4,\"event\":{\"type\":\"session_attached\"}}");
    try testing.expectEqualStrings("{\"type\":\"ack\",\"block_id\":\"b\",\"seq\":4}", try rex.hear(arena));

    try rex.say("{\"type\":\"terminal.open\",\"id\":3,\"block_id\":\"b\",\"stream_id\":7,\"token\":\"-_-_-_-_-_-_-_-_-_-_-w\",\"size\":{\"columns\":80,\"rows\":24,\"cell_width\":8,\"cell_height\":16}}");
    try testing.expectEqualStrings("{\"type\":\"reply\",\"id\":3}", try rex.hear(arena));
    const stream = try rex.listening.accept(testing.io);
    defer stream.close(testing.io);
    const screen = stream.socket.handle;
    keepFromChildren(screen);
    const hello = "\x01\xfb\xff\xbf\xfb\xff\xbf\xfb\xff\xbf\xfb\xff\xbf\xfb\xff\xbf\xfb";
    const failed = try expectShown(screen, arena, "Ctrl+C closes this.");
    try testing.expectStringStartsWith(failed, hello ++ "\x1b]2;a.kw\x1b\\no design\r\n");

    // Enter, in two halves, after a part of a kind that has no use here.
    try writeAll(screen, "\x03\x00\x00\x00\x01\x01\x01\x00\x00");
    try writeAll(screen, "\x00\x01\r");
    const again = try expectShown(screen, arena, "24 80\r\n");
    try testing.expect(std.mem.endsWith(u8, again, "terminal|/x/a.kw|Sign in|--frame|card/ok|--width|30|--watch|24 80\r\n"));
    try writeAll(screen, "\x02\x00\x00\x00\x10\x00\x00\x00\x32\x00\x00\x00\x0a\x00\x00\x00\x08\x00\x00\x00\x10");
    try writeAll(screen, "\x01\x00\x00\x00\x03hi\r");
    const resized = try expectShown(screen, arena, "10 50\r\n");
    try testing.expect(std.mem.find(u8, resized, "typed hi\r\n") != null);

    try writeAll(screen, "\x01\x00\x00\x00\x01\r");
    const closed = try rex.hear(arena);
    try testing.expectStringStartsWith(closed, "{\"type\":\"data.closed\",\"block_id\":\"b\",\"stream_id\":7,\"count\":");
    try testing.expect(std.mem.endsWith(u8, closed, "\"terminal_result\":\"done\"}"));
}
