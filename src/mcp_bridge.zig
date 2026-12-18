//! kann-was-mcp: an MCP server on stdin and stdout for clients such as Amp,
//! Claude Code or Zed. It relays each message to the kann-was editor that
//! was started with `--mcp`, over that editor's private socket (see
//! `mcp_socket.zig`), so the tools work on the design open in its window.
//!
//! It connects when a message arrives, so it can start before the editor,
//! and reconnects after the editor restarts. While no editor is reachable,
//! every request gets an error that says how to start one.
const std = @import("std");
const Io = std.Io;
const json = std.json;
const mcp = @import("mcp.zig");
const mcp_socket = @import("mcp_socket.zig");

const usage =
    \\Usage: kann-was-mcp [--socket PATH]
    \\
    \\An MCP server on stdin and stdout for the kann-was editor running with
    \\`kann-was --mcp`. Add it to an MCP client as a stdio server.
    \\
    \\  --socket PATH  connect to this editor socket instead of finding the one
    \\                 running editor (also KANN_WAS_MCP_SOCKET)
    \\
;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    var socket: ?[]const u8 = init.environ_map.get("KANN_WAS_MCP_SOCKET");
    var args = init.minimal.args.iterate();
    _ = args.skip();
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--socket")) {
            socket = args.next() orelse return fatal(io, "--socket needs a path");
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try Io.File.stdout().writeStreamingAll(io, usage);
            return;
        } else return fatal(io, "unknown argument; see kann-was-mcp --help");
    }

    if (!mcp_socket.supported) return fatal(io, "this system has no Unix sockets, which the editor's MCP server needs");

    var in_buf: [64 * 1024]u8 = undefined;
    var out_buf: [64 * 1024]u8 = undefined;
    var stdin = Io.File.stdin().readerStreaming(io, &in_buf);
    var stdout = Io.File.stdout().writerStreaming(io, &out_buf);
    var bridge: Bridge = .{
        .io = io,
        .gpa = gpa,
        .socket = socket,
        .env = .{ .runtime_dir = init.environ_map.get("XDG_RUNTIME_DIR"), .tmp_dir = init.environ_map.get("TMPDIR") },
        .out = &stdout.interface,
    };
    defer bridge.disconnect();
    var line: Io.Writer.Allocating = .init(gpa);
    defer line.deinit();
    while (true) {
        const msg = mcp.readLine(&stdin.interface, &line, mcp.max_message) catch |e| switch (e) {
            error.StreamTooLong => {
                try bridge.answerError(.null, "Message too long");
                // Skip the rest of the line.
                _ = stdin.interface.discardDelimiterInclusive('\n') catch return;
                continue;
            },
            else => return,
        } orelse return;
        if (msg.len == 0) continue;
        try bridge.relay(msg);
    }
}

fn fatal(io: Io, msg: []const u8) void {
    var buf: [256]u8 = undefined;
    var w = Io.File.stderr().writerStreaming(io, &buf);
    w.interface.print("kann-was-mcp: {s}\n", .{msg}) catch {};
    w.interface.flush() catch {};
    std.process.exit(2);
}

const Bridge = struct {
    io: Io,
    gpa: std.mem.Allocator,
    socket: ?[]const u8,
    env: mcp_socket.Env,
    out: *Io.Writer,
    conn: ?*Conn = null,

    const Conn = struct {
        stream: Io.net.Stream,
        reader: Io.net.Stream.Reader,
        writer: Io.net.Stream.Writer,
        read_buf: [64 * 1024]u8,
        write_buf: [64 * 1024]u8,
        line: Io.Writer.Allocating,
    };

    /// Sends `msg` to the editor and, for a request, its answer to the
    /// client. A message that never reached the editor is sent again on a
    /// new connection once; one that did is not, so no edit runs twice.
    fn relay(b: *Bridge, msg: []const u8) !void {
        var arena: std.heap.ArenaAllocator = .init(b.gpa);
        defer arena.deinit();
        const parsed = json.parseFromSliceLeaky(json.Value, arena.allocator(), msg, .{}) catch null;
        // A request has a method and an id; anything unparsable gets the
        // editor's parse error.
        const id: ?json.Value = if (parsed) |v| (if (v == .object and v.object.get("method") != null) v.object.get("id") else null) else .null;

        var attempt: u8 = 0;
        while (attempt < 2) : (attempt += 1) {
            const conn = b.conn orelse b.connect() catch |e| {
                if (id) |i| try b.answerError(i, reason(e));
                return;
            };
            conn.writer.interface.writeAll(msg) catch {
                b.disconnect();
                continue;
            };
            conn.writer.interface.writeByte('\n') catch {
                b.disconnect();
                continue;
            };
            conn.writer.interface.flush() catch {
                b.disconnect();
                continue;
            };
            const i = id orelse return;
            const answer = (mcp.readLine(&conn.reader.interface, &conn.line, mcp.max_message) catch null) orelse {
                b.disconnect();
                return b.answerError(i, "The kann-was editor closed the connection before answering, so the call may or may not have run. Check with get_design before trying again.");
            };
            try b.out.writeAll(answer);
            try b.out.writeByte('\n');
            try b.out.flush();
            return;
        }
        if (id) |i| try b.answerError(i, "Couldn't send the message to the kann-was editor");
    }

    fn connect(b: *Bridge) ConnectError!*Conn {
        const stream = if (b.socket) |path| blk: {
            const addr = Io.net.UnixAddress.init(path) catch return error.NoEditor;
            break :blk addr.connect(b.io) catch return error.NoEditor;
        } else try b.discover();
        const conn = b.gpa.create(Conn) catch {
            stream.close(b.io);
            return error.OutOfMemory;
        };
        conn.stream = stream;
        conn.reader = stream.reader(b.io, &conn.read_buf);
        conn.writer = stream.writer(b.io, &conn.write_buf);
        conn.line = .init(b.gpa);
        b.conn = conn;
        return conn;
    }

    /// Connects to the one editor that answers in the private directory.
    fn discover(b: *Bridge) ConnectError!Io.net.Stream {
        var dir_buf: [mcp_socket.max_path:0]u8 = undefined;
        const dir_path = mcp_socket.privateDir(&dir_buf, b.env) catch return error.NoEditor;
        var dir = Io.Dir.openDirAbsolute(b.io, dir_path, .{ .iterate = true }) catch return error.NoEditor;
        defer dir.close(b.io);
        var found: ?Io.net.Stream = null;
        errdefer if (found) |s| s.close(b.io);
        var it = dir.iterate();
        while (it.next(b.io) catch null) |entry| {
            if (!mcp_socket.isSocketName(entry.name)) continue;
            var path_buf: [mcp_socket.max_path:0]u8 = undefined;
            const path = std.mem.printSentinel(&path_buf, "{s}/{s}", .{ dir_path, entry.name }, 0) catch continue;
            if (!mcp_socket.isOwnSocket(path)) continue;
            const addr = Io.net.UnixAddress.init(path) catch continue;
            // An editor that quit without cleaning up refuses the connection.
            const stream = addr.connect(b.io) catch continue;
            if (found != null) {
                stream.close(b.io);
                return error.SeveralEditors;
            }
            found = stream;
        }
        return found orelse error.NoEditor;
    }

    const ConnectError = error{ NoEditor, SeveralEditors, OutOfMemory };

    fn reason(e: ConnectError) []const u8 {
        return switch (e) {
            error.NoEditor => "No kann-was editor is running with MCP access turned on. Ask the user to start it with `kann-was --mcp` (or with KANN_WAS_MCP=1), then try again.",
            error.SeveralEditors => "Several kann-was editors are running with MCP access turned on. Start kann-was-mcp with --socket and the path of one of them, which each editor prints when it starts.",
            error.OutOfMemory => "kann-was-mcp ran out of memory",
        };
    }

    fn disconnect(b: *Bridge) void {
        const conn = b.conn orelse return;
        conn.stream.close(b.io);
        conn.line.deinit();
        b.gpa.destroy(conn);
        b.conn = null;
    }

    fn answerError(b: *Bridge, id: json.Value, message: []const u8) !void {
        var jw: json.Stringify = .{ .writer = b.out };
        try jw.write(.{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = -32000, .message = message } });
        try b.out.writeByte('\n');
        try b.out.flush();
    }
};
