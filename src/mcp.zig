//! The Model Context Protocol as the editor speaks it: JSON-RPC 2.0, one
//! message per line, as on the MCP stdio transport. `respond` answers one
//! message with the tools a `Host` offers. It has no UI dependency: the
//! desktop server (`mcp_desktop.zig`) runs it for each line from a client,
//! and the stdio bridge (`mcp_bridge.zig`) relays those lines.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = std.json;
const mcp_tool = @import("mcp_tool.zig");
const Tool = mcp_tool.Tool;
const Result = mcp_tool.Result;

pub const server_name = "kann-was";
pub const server_version = "0.1.0";

/// Protocol revisions this server speaks, newest first. A client asking for
/// another gets the newest.
pub const protocol_versions = [_][]const u8{ "2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05" };

/// The longest message a client may send: room for a large design's source.
pub const max_message = 32 * 1024 * 1024;

pub const instructions =
    \\kann-was is a design editor. These tools work on the design open in the running editor window, including unsaved changes, and the user sees every change at once.
    \\Start with get_design. Layers are named by their numeric id, which stays the same while the design is open and changes when another design is opened. Every change is one undo step the user can undo.
    \\Files: open_design, save_design and export_svg only reach folders the user opened or saved a design in themselves; list_designs shows them. new_design, open_design and replace_design refuse to drop unsaved work unless you pass discard_unsaved, and then the user must confirm in the editor.
;

/// What `respond` offers: the tools to list, and how to run one of them.
pub const Host = struct {
    tools: []const Tool,
    ctx: *anyopaque,
    /// Runs `tools[index]` with the call's arguments object (or `.null`).
    call: *const fn (ctx: *anyopaque, arena: Allocator, index: usize, args: json.Value) Allocator.Error!Result,
};

pub const Error = Allocator.Error || Io.Writer.Error;

const ErrorCode = enum(i32) {
    parse_error = -32700,
    invalid_request = -32600,
    method_not_found = -32601,
    invalid_params = -32602,
};

/// Answers one message from a client, writing the response and a newline to
/// `out`. Notifications and responses get no answer, so nothing is written.
pub fn respond(arena: Allocator, line: []const u8, host: Host, out: *Io.Writer) Error!void {
    const msg = json.parseFromSliceLeaky(json.Value, arena, line, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail(out, .null, .parse_error, "Parse error: send one JSON-RPC message per line"),
    };
    if (msg != .object) return fail(out, .null, .invalid_request, "Invalid request: expected a JSON-RPC object");
    const obj = msg.object;
    const id = obj.get("id") orelse return; // a notification
    const method = switch (obj.get("method") orelse return) { // a response to us
        .string => |s| s,
        else => return fail(out, id, .invalid_request, "Invalid request: method must be a string"),
    };
    if (id != .integer and id != .string) return fail(out, .null, .invalid_request, "Invalid request: id must be a string or number");
    const params: json.Value = obj.get("params") orelse .null;

    if (std.mem.eql(u8, method, "initialize")) return initialize(out, id, params);
    if (std.mem.eql(u8, method, "ping")) return reply(out, id, struct {}{});
    if (std.mem.eql(u8, method, "tools/list")) return listTools(out, id, host.tools);
    if (std.mem.eql(u8, method, "tools/call")) return callTool(arena, out, id, params, host);
    return fail(out, id, .method_not_found, "Method not found");
}

fn initialize(out: *Io.Writer, id: json.Value, params: json.Value) Error!void {
    const asked = if (params == .object) params.object.get("protocolVersion") else null;
    const version = if (asked) |v| switch (v) {
        .string => |s| for (protocol_versions) |known| {
            if (std.mem.eql(u8, s, known)) break known;
        } else protocol_versions[0],
        else => protocol_versions[0],
    } else protocol_versions[0];
    return reply(out, id, .{
        .protocolVersion = version,
        .capabilities = .{ .tools = .{ .listChanged = false } },
        .serverInfo = .{ .name = server_name, .title = "kann-was design editor", .version = server_version },
        .instructions = instructions,
    });
}

fn listTools(out: *Io.Writer, id: json.Value, tools: []const Tool) Error!void {
    var jw = try begin(out, id);
    try jw.objectField("result");
    try jw.beginObject();
    try jw.objectField("tools");
    try jw.beginArray();
    for (tools) |t| {
        try jw.beginObject();
        try jw.objectField("name");
        try jw.write(t.name);
        try jw.objectField("title");
        try jw.write(t.title);
        try jw.objectField("description");
        try jw.write(t.description);
        try jw.objectField("inputSchema");
        try raw(&jw, t.input_schema);
        if (t.output_schema) |schema| {
            try jw.objectField("outputSchema");
            try raw(&jw, schema);
        }
        try jw.objectField("annotations");
        try jw.write(.{
            .title = t.title,
            .readOnlyHint = t.read_only,
            .destructiveHint = !t.read_only and t.destructive,
            .idempotentHint = t.read_only or t.idempotent,
            .openWorldHint = false,
        });
        try jw.endObject();
    }
    try jw.endArray();
    try jw.endObject();
    try end(&jw);
}

fn callTool(arena: Allocator, out: *Io.Writer, id: json.Value, params: json.Value, host: Host) Error!void {
    if (params != .object) return fail(out, id, .invalid_params, "Invalid params: expected {name, arguments}");
    const name = switch (params.object.get("name") orelse .null) {
        .string => |s| s,
        else => return fail(out, id, .invalid_params, "Invalid params: name must be a tool name"),
    };
    const args: json.Value = params.object.get("arguments") orelse .null;
    if (args != .object and args != .null) return fail(out, id, .invalid_params, "Invalid params: arguments must be an object");
    const index = for (host.tools, 0..) |t, i| {
        if (std.mem.eql(u8, t.name, name)) break i;
    } else {
        const msg = try arena.print("Unknown tool: {s}", .{name});
        return fail(out, id, .invalid_params, msg);
    };
    var result = try host.call(host.ctx, arena, index, args);
    // structuredContent must be a JSON object; a tool that broke that is a
    // bug, reported as a failed call instead of a broken response.
    if (result == .ok) {
        const parsed = json.parseFromSliceLeaky(json.Value, arena, result.ok, .{}) catch null;
        if (parsed == null or parsed.? != .object) result = .{ .fail = "Internal error: the tool returned something other than a JSON object" };
    }
    var jw = try begin(out, id);
    try jw.objectField("result");
    try jw.beginObject();
    try jw.objectField("content");
    try jw.beginArray();
    try jw.write(.{ .type = "text", .text = switch (result) {
        .ok, .fail => |s| s,
    } });
    try jw.endArray();
    if (result == .ok) {
        try jw.objectField("structuredContent");
        try raw(&jw, result.ok);
    }
    try jw.objectField("isError");
    try jw.write(result == .fail);
    try jw.endObject();
    try end(&jw);
}

fn begin(out: *Io.Writer, id: json.Value) Error!json.Stringify {
    var jw: json.Stringify = .{ .writer = out };
    try jw.beginObject();
    try jw.objectField("jsonrpc");
    try jw.write("2.0");
    try jw.objectField("id");
    try jw.write(id);
    return jw;
}

fn end(jw: *json.Stringify) Error!void {
    try jw.endObject();
    try jw.writer.writeByte('\n');
}

/// Writes JSON text as a value, without newlines so the message stays one line.
fn raw(jw: *json.Stringify, text: []const u8) Error!void {
    try jw.beginWriteRaw();
    for (text) |ch| try jw.writer.writeByte(if (ch == '\n' or ch == '\r') ' ' else ch);
    jw.endWriteRaw();
}

fn reply(out: *Io.Writer, id: json.Value, result: anytype) Error!void {
    var jw = try begin(out, id);
    try jw.objectField("result");
    try jw.write(result);
    try end(&jw);
}

fn fail(out: *Io.Writer, id: json.Value, code: ErrorCode, message: []const u8) Error!void {
    var jw = try begin(out, id);
    try jw.objectField("error");
    try jw.write(.{ .code = @intFromEnum(code), .message = message });
    try end(&jw);
}

/// Reads one line, without its line ending, into `line`. Null at the end of
/// input. `error.StreamTooLong` for a line longer than `limit`.
pub fn readLine(r: *Io.Reader, line: *Io.Writer.Allocating, limit: usize) (Io.Reader.StreamDelimiterLimitError || error{ReadFailed})!?[]const u8 {
    line.clearRetainingCapacity();
    _ = try r.streamDelimiterLimit(&line.writer, '\n', .limited(limit));
    _ = r.takeByte() catch |e| switch (e) {
        error.EndOfStream => if (line.written().len == 0) return null,
        error.ReadFailed => return error.ReadFailed,
    };
    return std.mem.trimEnd(u8, line.written(), "\r");
}

// ---- tests -----------------------------------------------------------------

const testing = std.testing;

const Fake = struct {
    calls: usize = 0,
    last_args: json.Value = .null,

    fn echo(_: *mcp_tool.Live, _: Allocator, _: json.Value) Allocator.Error!Result {
        unreachable;
    }

    fn call(ctx: *anyopaque, arena: Allocator, index: usize, args: json.Value) Allocator.Error!Result {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        f.calls += 1;
        f.last_args = args;
        return switch (index) {
            0 => .{ .ok = try arena.print("{{\"count\":{d}}}", .{f.calls}) },
            1 => .{ .fail = "no layer with id 42" },
            else => .{ .ok = "[1,2]" },
        };
    }

    const tools = [_]Tool{
        .{ .name = "count", .title = "Count", .description = "Counts.", .input_schema = "{\"type\":\"object\",\n\"properties\":{}}", .output_schema = "{\"type\":\"object\"}", .read_only = true, .call = echo },
        .{ .name = "remove", .title = "Remove", .description = "Removes.", .input_schema = "{\"type\":\"object\"}", .read_only = false, .destructive = true, .call = echo },
        .{ .name = "broken", .title = "Broken", .description = "Returns an array.", .input_schema = "{\"type\":\"object\"}", .read_only = false, .call = echo },
    };

    fn host(f: *Fake) Host {
        return .{ .tools = &tools, .ctx = f, .call = call };
    }
};

/// Sends `line` and parses the one response line.
fn exchange(arena: Allocator, f: *Fake, line: []const u8) !json.Value {
    var out: Io.Writer.Allocating = .init(arena);
    try respond(arena, line, f.host(), &out.writer);
    const text = out.written();
    try testing.expect(text.len > 0 and text[text.len - 1] == '\n');
    try testing.expect(std.mem.findScalar(u8, text[0 .. text.len - 1], '\n') == null);
    return json.parseFromSliceLeaky(json.Value, arena, text, .{});
}

test "initialize agrees on a protocol version and lists the tools with their hints" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    var f: Fake = .{};

    const known = try exchange(a.allocator(), &f, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-03-26\",\"capabilities\":{}}}");
    try testing.expectEqual(1, known.object.get("id").?.integer);
    const init = known.object.get("result").?.object;
    try testing.expectEqualStrings("2025-03-26", init.get("protocolVersion").?.string);
    try testing.expectEqualStrings("kann-was", init.get("serverInfo").?.object.get("name").?.string);
    try testing.expect(init.get("capabilities").?.object.get("tools") != null);

    const future = try exchange(a.allocator(), &f, "{\"jsonrpc\":\"2.0\",\"id\":\"a\",\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2099-01-01\"}}");
    try testing.expectEqualStrings("a", future.object.get("id").?.string);
    try testing.expectEqualStrings(protocol_versions[0], future.object.get("result").?.object.get("protocolVersion").?.string);
    // A version that isn't a string, or none, gets the newest too.
    for ([_][]const u8{ "{\"protocolVersion\":20250326}", "{}" }) |params| {
        const line = try a.allocator().print("{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"initialize\",\"params\":{s}}}", .{params});
        const r = try exchange(a.allocator(), &f, line);
        try testing.expectEqualStrings(protocol_versions[0], r.object.get("result").?.object.get("protocolVersion").?.string);
    }

    const list = try exchange(a.allocator(), &f, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}");
    const tools = list.object.get("result").?.object.get("tools").?.array.items;
    try testing.expectEqual(3, tools.len);
    try testing.expectEqualStrings("count", tools[0].object.get("name").?.string);
    try testing.expectEqualStrings("object", tools[0].object.get("inputSchema").?.object.get("type").?.string);
    try testing.expect(tools[0].object.get("outputSchema") != null);
    try testing.expect(tools[1].object.get("outputSchema") == null);
    const hints = tools[1].object.get("annotations").?.object;
    try testing.expect(!hints.get("readOnlyHint").?.bool);
    try testing.expect(hints.get("destructiveHint").?.bool);
    try testing.expect(tools[0].object.get("annotations").?.object.get("readOnlyHint").?.bool);
    try testing.expect(!tools[0].object.get("annotations").?.object.get("destructiveHint").?.bool);
}

test "tool calls answer with structured content, errors as results, and protocol errors" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var f: Fake = .{};

    const ok = (try exchange(arena, &f, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"count\",\"arguments\":{\"x\":1}}}")).object.get("result").?.object;
    try testing.expect(!ok.get("isError").?.bool);
    try testing.expectEqual(1, ok.get("structuredContent").?.object.get("count").?.integer);
    try testing.expectEqualStrings("{\"count\":1}", ok.get("content").?.array.items[0].object.get("text").?.string);
    try testing.expectEqual(1, f.last_args.object.get("x").?.integer);

    // Missing arguments reach the tool as null.
    _ = try exchange(arena, &f, "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"tools/call\",\"params\":{\"name\":\"count\"}}");
    try testing.expect(f.last_args == .null);

    const failed = (try exchange(arena, &f, "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/call\",\"params\":{\"name\":\"remove\",\"arguments\":{}}}")).object.get("result").?.object;
    try testing.expect(failed.get("isError").?.bool);
    try testing.expect(failed.get("structuredContent") == null);
    try testing.expectEqualStrings("no layer with id 42", failed.get("content").?.array.items[0].object.get("text").?.string);

    const broken = (try exchange(arena, &f, "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"tools/call\",\"params\":{\"name\":\"broken\"}}")).object.get("result").?.object;
    try testing.expect(broken.get("isError").?.bool);

    const calls = f.calls;
    const unknown = try exchange(arena, &f, "{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"tools/call\",\"params\":{\"name\":\"nope\"}}");
    try testing.expectEqual(-32602, unknown.object.get("error").?.object.get("code").?.integer);
    const unnamed = try exchange(arena, &f, "{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"tools/call\",\"params\":{\"name\":0}}");
    try testing.expectEqualStrings("Invalid params: name must be a tool name", unnamed.object.get("error").?.object.get("message").?.string);
    const bad_args = try exchange(arena, &f, "{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"tools/call\",\"params\":{\"name\":\"count\",\"arguments\":[1]}}");
    try testing.expectEqual(-32602, bad_args.object.get("error").?.object.get("code").?.integer);
    try testing.expectEqual(calls, f.calls);

    const method = try exchange(arena, &f, "{\"jsonrpc\":\"2.0\",\"id\":13,\"method\":\"resources/list\"}");
    try testing.expectEqual(-32601, method.object.get("error").?.object.get("code").?.integer);
    try testing.expectEqual(13, method.object.get("id").?.integer);
    const garbage = try exchange(arena, &f, "{\"jsonrpc\":");
    try testing.expectEqual(-32700, garbage.object.get("error").?.object.get("code").?.integer);
    try testing.expect(garbage.object.get("id").? == .null);
    const ping = try exchange(arena, &f, "{\"jsonrpc\":\"2.0\",\"id\":14,\"method\":\"ping\"}");
    try testing.expectEqual(0, ping.object.get("result").?.object.count());

    // Notifications and responses get no answer.
    var out: Io.Writer.Allocating = .init(arena);
    try respond(arena, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}", f.host(), &out.writer);
    try respond(arena, "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{}}", f.host(), &out.writer);
    try testing.expectEqual(0, out.written().len);
}

test "readLine splits messages and strips line endings" {
    var r: Io.Reader = .fixed("{\"a\":1}\r\n\n{\"b\":2}");
    var line: Io.Writer.Allocating = .init(testing.allocator);
    defer line.deinit();
    try testing.expectEqualStrings("{\"a\":1}", (try readLine(&r, &line, 100)).?);
    try testing.expectEqualStrings("", (try readLine(&r, &line, 100)).?);
    try testing.expectEqualStrings("{\"b\":2}", (try readLine(&r, &line, 100)).?);
    try testing.expectEqual(null, try readLine(&r, &line, 100));
    var long: Io.Reader = .fixed("0123456789\n");
    try testing.expectError(error.StreamTooLong, readLine(&long, &line, 4));
}
