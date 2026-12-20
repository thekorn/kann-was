//! Asks OpenAI for a reply in a given JSON shape, for the desktop editor's
//! design chat.
//!
//! The editor builds a `Client` from the environment when it starts:
//! OPENAI_API_KEY (`env_key`), and optionally OPENAI_MODEL (`env_model`) and
//! KANN_WAS_AI_MOCK (`env_mock`). `Client.start` sends one `Request` to the
//! Responses API and returns a `Call` at once; the request runs on the
//! client's `Io`, off the UI thread, and the UI asks `Call.poll` for the
//! `Reply` until it arrives. A call stops on `Call.cancel`, or after
//! `time_limit`, whichever comes first.
//!
//! The request goes to https://api.openai.com/v1/responses over TLS, checked
//! against the system's root certificates, with Structured Outputs in strict
//! mode and `store: false`. The reply is the model's JSON text, its refusal,
//! or a `Failure` the chat can show. Nothing here checks what the JSON means:
//! the caller validates the JSON before it changes anything.
//!
//! The key stays in memory: it is not logged, written to a file or passed to
//! another process. Logs name the outcome, HTTP status and duration, never
//! the key, a prompt or a reply.
//!
//! With KANN_WAS_AI_MOCK set to a file, no request leaves the machine and no
//! key is needed: each call is answered by the next entry of the file, a
//! JSON array of `{"status": 200, "delay_ms": 800, "body": {...}}` where
//! `body` is what OpenAI would send back. Entries are used in order and the
//! last one repeats. Replies go through the same checks as OpenAI's own.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const log = @import("log.zig").Scoped(.openai);

/// The model used unless OPENAI_MODEL names another.
pub const default_model = "gpt-6.3-astra";
pub const env_key = "OPENAI_API_KEY";
pub const env_model = "OPENAI_MODEL";
pub const env_mock = "KANN_WAS_AI_MOCK";

const endpoint = "https://api.openai.com/v1/responses";
/// The longest a call may take, from connecting to the last byte of the reply.
pub const time_limit: Io.Duration = .fromSeconds(120);
/// Larger replies are refused as malformed.
const max_reply_bytes = 1 << 20;
const max_mock_bytes = 4 << 20;

pub const Config = struct {
    /// The value of OPENAI_API_KEY, read when the editor starts. The client
    /// keeps a copy and wipes it in `deinit`.
    api_key: ?[]const u8,
    model: ?[]const u8 = null,
    /// A mock file: when set, nothing goes over the network.
    mock_path: ?[]const u8 = null,
};

pub const Mode = enum { openai, mock, missing_key };

pub const Role = enum { user, assistant };
pub const Message = struct { role: Role, text: []const u8 };

pub const Request = struct {
    /// The system prompt.
    instructions: []const u8,
    /// The chat so far, oldest first, ending with the user's newest message.
    messages: []const Message,
    schema_name: []const u8,
    /// A JSON Schema object as JSON text, in the subset strict Structured
    /// Outputs accepts. It is sent as is.
    schema: []const u8,
    max_output_tokens: u32 = 8000,
};

pub const Failure = enum {
    missing_key,
    cancelled,
    timed_out,
    network,
    unauthorized,
    rate_limited,
    rejected,
    server_error,
    incomplete,
    malformed,

    /// One sentence for the chat.
    pub fn message(f: Failure) []const u8 {
        return switch (f) {
            .missing_key => "Set OPENAI_API_KEY to an OpenAI API key, then start kann-was again.",
            .cancelled => "Stopped.",
            .timed_out => "OpenAI took longer than two minutes to answer. Try again, or ask for a smaller change.",
            .network => "Couldn't reach OpenAI over a secure connection. Check the internet connection and try again.",
            .unauthorized => "OpenAI didn't accept the key in OPENAI_API_KEY. Check the key and what its project may use.",
            .rate_limited => "OpenAI is limiting requests, or the account is out of credit. Wait a moment, or check the account's usage and billing.",
            .rejected => "OpenAI rejected the request. Check that OPENAI_MODEL, if set, names a model the key can use.",
            .server_error => "OpenAI had a problem answering. Try again in a moment.",
            .incomplete => "OpenAI's answer was cut off. Try asking for a smaller change.",
            .malformed => "OpenAI's answer wasn't in the expected form. Try again.",
        };
    }
};

pub const Reply = union(enum) {
    /// The model's text, which parses as a JSON object.
    output: []const u8,
    /// The model's explanation of why it declined.
    refusal: []const u8,
    failure: Failure,
};

/// One answer from the mock file.
const Canned = struct { status: u16, delay: Io.Duration, body: []const u8 };

pub const Client = struct {
    gpa: Allocator,
    io: Io,
    key: ?[]u8,
    model: []u8,
    /// The mock file's entries, in `mock_arena`.
    mock: ?[]const Canned = null,
    mock_arena: std.heap.ArenaAllocator,
    mock_next: usize = 0,
    http: std.http.Client,
    /// Where requests go; tests point it at a local server.
    url: []const u8 = endpoint,
    time_limit: Io.Duration = time_limit,

    /// `io` must run tasks concurrently, as `std.Io.Threaded` does. A mock
    /// file that can't be read or isn't in the expected form is an error
    /// (`error.InvalidMockFile`), logged with its path.
    pub fn init(gpa: Allocator, io: Io, config: Config) !Client {
        var c: Client = .{
            .gpa = gpa,
            .io = io,
            .key = null,
            .model = try gpa.dupe(u8, config.model orelse default_model),
            .mock_arena = .init(gpa),
            .http = .{ .allocator = gpa, .io = io },
        };
        errdefer c.deinit();
        if (config.mock_path) |path| {
            c.mock = loadMock(c.mock_arena.allocator(), io, path) catch |e| {
                log.err("couldn't use the OpenAI mock file {s}: {t}", .{ path, e });
                return error.InvalidMockFile;
            };
        } else if (config.api_key) |key| {
            const trimmed = std.mem.trim(u8, key, " \t\r\n");
            if (trimmed.len > 0) c.key = try gpa.dupe(u8, trimmed);
        }
        return c;
    }

    /// After every call's `deinit`.
    pub fn deinit(c: *Client) void {
        if (c.key) |k| {
            std.crypto.secureZero(u8, k);
            c.gpa.free(k);
        }
        c.gpa.free(c.model);
        c.mock_arena.deinit();
        c.http.deinit();
        c.* = undefined;
    }

    pub fn mode(c: *const Client) Mode {
        if (c.mock != null) return .mock;
        return if (c.key != null) .openai else .missing_key;
    }

    /// Copies `request` and sends it. Without a key the call is over at
    /// once with `.missing_key`, and nothing is sent. The client must stay
    /// at its address until the call's `deinit`.
    pub fn start(c: *Client, request: Request) !*Call {
        const call = try c.gpa.create(Call);
        errdefer c.gpa.destroy(call);
        call.* = .{ .client = c, .arena = .init(c.gpa) };
        errdefer call.arena.deinit();
        if (c.mode() == .missing_key) {
            call.finish(.{ .failure = .missing_key });
            return call;
        }
        call.body = try requestBody(c.gpa, c.model, request);
        errdefer c.gpa.free(call.body);
        if (c.mock) |entries| {
            call.canned = entries[@min(c.mock_next, entries.len - 1)];
            c.mock_next += 1;
        }
        call.future = try c.io.concurrent(Call.run, .{call});
        return call;
    }
};

pub const Call = struct {
    client: *Client,
    /// The reply's memory, used by the running task until `finished`.
    arena: std.heap.ArenaAllocator,
    body: []u8 = &.{},
    canned: ?Canned = null,
    future: ?Io.Future(void) = null,
    finished: std.atomic.Value(bool) = .init(false),
    reply: Reply = undefined,

    /// The reply once the call is over, else null. Its text lives until
    /// `deinit`. Doesn't block.
    pub fn poll(call: *Call) ?Reply {
        return if (call.finished.load(.acquire)) call.reply else null;
    }

    /// Stops the request and waits the moment it takes to unwind. The reply
    /// is then `.cancelled`, even if an answer had arrived.
    pub fn cancel(call: *Call) void {
        if (call.future) |*f| f.cancel(call.client.io);
        call.future = null;
        call.finish(.{ .failure = .cancelled });
    }

    /// Cancels the call if it still runs, and frees it.
    pub fn deinit(call: *Call) void {
        if (call.future) |*f| f.cancel(call.client.io);
        const gpa = call.client.gpa;
        gpa.free(call.body);
        call.arena.deinit();
        gpa.destroy(call);
    }

    fn finish(call: *Call, reply: Reply) void {
        call.reply = reply;
        call.finished.store(true, .release);
    }

    /// The task: races the exchange against the time limit.
    fn run(call: *Call) void {
        const io = call.client.io;
        const Race = union(enum) { answer: Reply, timer: Io.Cancelable!void };
        var buf: [2]Race = undefined;
        var race: Io.Select(Race) = .init(io, &buf);
        defer race.cancelDiscard();
        race.concurrent(.answer, exchange, .{call}) catch return call.finish(.{ .failure = .network });
        race.concurrent(.timer, Io.sleep, .{ io, call.client.time_limit, .awake }) catch
            return call.finish(.{ .failure = .network });
        const first = race.await() catch {
            log.info("OpenAI request stopped", .{});
            return; // `cancel` sets the reply
        };
        switch (first) {
            .answer => |reply| call.finish(reply),
            .timer => {
                log.warn("OpenAI request took longer than {d} s", .{call.client.time_limit.toSeconds()});
                call.finish(.{ .failure = .timed_out });
            },
        }
    }

    fn exchange(call: *Call) Reply {
        const io = call.client.io;
        const began = Io.Timestamp.now(io, .awake);
        if (call.canned) |canned| {
            io.sleep(canned.delay, .awake) catch return .{ .failure = .cancelled };
            log.info("mock OpenAI answered with status {d}", .{canned.status});
            return interpret(call.arena.allocator(), canned.status, canned.body);
        }
        const status, const body = send(call) catch |e| {
            log.warn("OpenAI request failed: {t}", .{e});
            return .{ .failure = .network };
        };
        log.info("OpenAI answered with status {d} in {d} ms", .{ status, began.untilNow(io, .awake).toMilliseconds() });
        return interpret(call.arena.allocator(), status, body);
    }

    /// POSTs the body and reads the whole answer, up to `max_reply_bytes`.
    fn send(call: *Call) !struct { u16, []const u8 } {
        const c = call.client;
        var auth_buf: [1024]u8 = undefined;
        defer std.crypto.secureZero(u8, &auth_buf);
        const auth = try std.mem.print(&auth_buf, "Bearer {s}", .{c.key.?});
        if (std.mem.findAny(u8, auth, "\r\n") != null) return error.InvalidKey;
        var req = try c.http.request(.POST, try std.Uri.parse(c.url), .{
            .keep_alive = false,
            .redirect_behavior = .not_allowed,
            .headers = .{
                .authorization = .{ .override = auth },
                .content_type = .{ .override = "application/json" },
                .accept_encoding = .omit,
                .user_agent = .{ .override = "kann-was" },
            },
        });
        defer req.deinit();
        try req.sendBodyComplete(call.body);
        var response = try req.receiveHead(&.{});
        const status: u16 = @intFromEnum(response.head.status);
        var transfer: [4096]u8 = undefined;
        const body = response.reader(&transfer).allocRemaining(call.arena.allocator(), .limited(max_reply_bytes)) catch |e| switch (e) {
            error.StreamTooLong => return .{ status, "" },
            else => |other| return other,
        };
        return .{ status, body };
    }
};

/// The Responses API request: the chat as input messages and the schema
/// as a strict `json_schema` text format.
fn requestBody(gpa: Allocator, model: []const u8, request: Request) ![]u8 {
    const schema = std.mem.trim(u8, request.schema, " \t\r\n");
    if (!std.mem.startsWith(u8, schema, "{") or !try std.json.validate(gpa, schema)) return error.InvalidSchema;
    var out: Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var w: std.json.Stringify = .{ .writer = &out.writer };
    try w.beginObject();
    try w.objectField("model");
    try w.write(model);
    try w.objectField("instructions");
    try w.write(request.instructions);
    try w.objectField("input");
    try w.beginArray();
    for (request.messages) |m| {
        try w.beginObject();
        try w.objectField("role");
        try w.write(@tagName(m.role));
        try w.objectField("content");
        try w.write(m.text);
        try w.endObject();
    }
    try w.endArray();
    try w.objectField("text");
    try w.beginObject();
    try w.objectField("format");
    try w.beginObject();
    try w.objectField("type");
    try w.write("json_schema");
    try w.objectField("name");
    try w.write(request.schema_name);
    try w.objectField("strict");
    try w.write(true);
    try w.objectField("schema");
    try w.beginWriteRaw();
    try w.writer.writeAll(schema);
    w.endWriteRaw();
    try w.endObject();
    try w.endObject();
    try w.objectField("max_output_tokens");
    try w.write(request.max_output_tokens);
    try w.objectField("store");
    try w.write(false);
    try w.endObject();
    return out.toOwnedSlice();
}

/// What an HTTP status and body from the Responses API mean for the chat.
fn interpret(arena: Allocator, status: u16, body: []const u8) Reply {
    return switch (status) {
        200...299 => parseResponse(arena, body),
        401, 403 => .{ .failure = .unauthorized },
        429 => .{ .failure = .rate_limited },
        500...599 => .{ .failure = .server_error },
        else => .{ .failure = .rejected },
    };
}

/// A Response object: a refusal wins, else the output text must be a
/// complete JSON object.
fn parseResponse(arena: Allocator, body: []const u8) Reply {
    const malformed: Reply = .{ .failure = .malformed };
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch return malformed;
    if (root != .object) return malformed;
    const status = string(root.object.get("status")) orelse return malformed;
    if (std.mem.eql(u8, status, "incomplete")) return .{ .failure = .incomplete };
    if (std.mem.eql(u8, status, "failed")) return .{ .failure = .server_error };
    if (!std.mem.eql(u8, status, "completed")) return malformed;

    const output = root.object.get("output") orelse return malformed;
    if (output != .array) return malformed;
    var text: Io.Writer.Allocating = .init(arena);
    for (output.array.items) |item| {
        if (item != .object) return malformed;
        if (!std.mem.eql(u8, string(item.object.get("type")) orelse "", "message")) continue;
        const content = item.object.get("content") orelse return malformed;
        if (content != .array) return malformed;
        for (content.array.items) |part| {
            if (part != .object) return malformed;
            const kind = string(part.object.get("type")) orelse return malformed;
            if (std.mem.eql(u8, kind, "refusal")) {
                return .{ .refusal = string(part.object.get("refusal")) orelse return malformed };
            } else if (std.mem.eql(u8, kind, "output_text")) {
                text.writer.writeAll(string(part.object.get("text")) orelse return malformed) catch return malformed;
            }
        }
    }
    const json = text.written();
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch return malformed;
    if (parsed != .object) return malformed;
    return .{ .output = json };
}

fn string(v: ?std.json.Value) ?[]const u8 {
    const value = v orelse return null;
    return if (value == .string) value.string else null;
}

fn loadMock(arena: Allocator, io: Io, path: []const u8) ![]const Canned {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_mock_bytes));
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
    if (root != .array or root.array.items.len == 0) return error.NotAnArrayOfEntries;
    const entries = try arena.alloc(Canned, root.array.items.len);
    for (root.array.items, entries) |item, *entry| {
        if (item != .object) return error.EntryNotAnObject;
        const status = item.object.get("status") orelse std.json.Value{ .integer = 200 };
        const delay = item.object.get("delay_ms") orelse std.json.Value{ .integer = 0 };
        const body = item.object.get("body") orelse return error.EntryWithoutBody;
        if (status != .integer or status.integer < 100 or status.integer > 599) return error.BadStatus;
        if (delay != .integer or delay.integer < 0) return error.BadDelay;
        entry.* = .{
            .status = @intCast(status.integer),
            .delay = .fromMilliseconds(delay.integer),
            .body = try std.json.Stringify.valueAlloc(arena, body, .{}),
        };
    }
    return entries;
}

/// A Response object whose output text is `output`, as OpenAI sends it,
/// for tests and mock files.
pub fn mockBody(gpa: Allocator, output: []const u8) ![]u8 {
    return std.json.Stringify.valueAlloc(gpa, .{
        .id = "resp_mock",
        .object = "response",
        .status = "completed",
        .output = .{.{
            .id = "msg_mock",
            .type = "message",
            .status = "completed",
            .role = "assistant",
            .content = .{.{ .type = "output_text", .text = output, .annotations = .{} }},
        }},
    }, .{});
}

const testing = std.testing;

test "the request carries the chat, the schema as JSON and no storage" {
    const gpa = testing.allocator;
    const body = try requestBody(gpa, "gpt-test", .{
        .instructions = "Edit designs.\nAnswer as JSON.",
        .messages = &.{
            .{ .role = .user, .text = "Make the \"Sun\" red" },
            .{ .role = .assistant, .text = "{\"message\":\"Done\"}" },
            .{ .role = .user, .text = "Make the café sign bigger" },
        },
        .schema_name = "design_edit",
        .schema = " {\"type\":\"object\",\"properties\":{},\"required\":[],\"additionalProperties\":false}\n",
        .max_output_tokens = 1234,
    });
    defer gpa.free(body);
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, body, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try testing.expectEqualStrings("gpt-test", root.get("model").?.string);
    try testing.expectEqualStrings("Edit designs.\nAnswer as JSON.", root.get("instructions").?.string);
    const input = root.get("input").?.array.items;
    try testing.expectEqual(3, input.len);
    try testing.expectEqualStrings("assistant", input[1].object.get("role").?.string);
    try testing.expectEqualStrings("{\"message\":\"Done\"}", input[1].object.get("content").?.string);
    try testing.expectEqualStrings("Make the café sign bigger", input[2].object.get("content").?.string);
    const format = root.get("text").?.object.get("format").?.object;
    try testing.expectEqualStrings("json_schema", format.get("type").?.string);
    try testing.expectEqualStrings("design_edit", format.get("name").?.string);
    try testing.expect(format.get("strict").?.bool);
    // An object, not a string holding one.
    try testing.expect(!format.get("schema").?.object.get("additionalProperties").?.bool);
    try testing.expectEqual(1234, root.get("max_output_tokens").?.integer);
    try testing.expect(!root.get("store").?.bool);

    for ([_][]const u8{ "", "[1]", "{\"type\":", "\"{}\"" }) |schema| {
        try testing.expectError(error.InvalidSchema, requestBody(gpa, "m", .{ .instructions = "", .messages = &.{}, .schema_name = "s", .schema = schema }));
    }
}

test "OpenAI's answers become output, refusals or failures" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Reasoning models put a reasoning item before the message.
    const completed =
        \\{"id":"resp_1","object":"response","status":"completed","error":null,"incomplete_details":null,
        \\ "output":[{"id":"rs_1","type":"reasoning","summary":[]},
        \\  {"id":"msg_1","type":"message","status":"completed","role":"assistant",
        \\   "content":[{"type":"output_text","annotations":[],"text":"{\"message\":\"Made it red.\",\"operations\":[]}"}]}]}
    ;
    try testing.expectEqualStrings("{\"message\":\"Made it red.\",\"operations\":[]}", interpret(arena, 200, completed).output);

    const refusal =
        \\{"status":"completed","output":[{"type":"message","role":"assistant",
        \\ "content":[{"type":"refusal","refusal":"I can't help with that."}]}]}
    ;
    try testing.expectEqualStrings("I can't help with that.", interpret(arena, 200, refusal).refusal);

    const Case = struct { status: u16, body: []const u8, want: Failure };
    const cases = [_]Case{
        // Cut off at max_output_tokens: the text is partial JSON.
        .{ .status = 200, .body =
        \\{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},
        \\ "output":[{"type":"message","content":[{"type":"output_text","text":"{\"message\":\"Ma"}]}]}
        , .want = .incomplete },
        .{ .status = 200, .body = "{\"status\":\"failed\",\"error\":{\"code\":\"server_error\"},\"output\":[]}", .want = .server_error },
        .{ .status = 200, .body = "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"Sure! Here you go\"}]}]}", .want = .malformed },
        .{ .status = 200, .body = "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"[1,2]\"}]}]}", .want = .malformed },
        .{ .status = 200, .body = "{\"status\":\"completed\",\"output\":[]}", .want = .malformed },
        .{ .status = 200, .body = "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"output_text\"}]}]}", .want = .malformed },
        .{ .status = 200, .body = "{\"status\":\"completed\",\"output\":[{\"type\":\"mess", .want = .malformed },
        .{ .status = 200, .body = "", .want = .malformed },
        .{ .status = 200, .body = "{\"status\":\"in_progress\",\"output\":[]}", .want = .malformed },
        // OpenAI's 401 message names part of the key, so it is never shown.
        .{ .status = 401, .body = "{\"error\":{\"message\":\"Incorrect API key provided: sk-abc*****xyz.\",\"code\":\"invalid_api_key\"}}", .want = .unauthorized },
        .{ .status = 403, .body = "{}", .want = .unauthorized },
        .{ .status = 429, .body = "{\"error\":{\"code\":\"insufficient_quota\"}}", .want = .rate_limited },
        .{ .status = 400, .body = "{\"error\":{\"code\":\"invalid_json_schema\"}}", .want = .rejected },
        .{ .status = 404, .body = "{\"error\":{\"code\":\"model_not_found\"}}", .want = .rejected },
        .{ .status = 503, .body = "upstream connect error", .want = .server_error },
    };
    for (cases) |case| {
        const got = interpret(arena, case.status, case.body);
        testing.expectEqual(case.want, got.failure) catch |e| {
            std.debug.print("status {d}, body {s}: got {any}\n", .{ case.status, case.body, got });
            return e;
        };
    }
}

const test_request: Request = .{
    .instructions = "Edit designs.",
    .messages = &.{.{ .role = .user, .text = "Make the sun red" }},
    .schema_name = "design_edit",
    .schema = "{\"type\":\"object\"}",
};

/// Polls until the call is over, for up to two seconds.
fn wait(call: *Call) !Reply {
    for (0..400) |_| {
        if (call.poll()) |reply| return reply;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    return error.TestCallNeverFinished;
}

fn writeMock(tmp: *testing.TmpDir, buf: []u8, contents: []const u8) ![]const u8 {
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "mock.json", .data = contents });
    return std.mem.print(buf, ".zig-cache/tmp/{s}/mock.json", .{tmp.sub_path});
}

test "a mock file answers calls in order without a key, repeating its last entry" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const first = try mockBody(gpa, "{\"message\":\"Made it red.\",\"operations\":[]}");
    defer gpa.free(first);
    const file = try std.mem.concat(gpa, u8, &.{
        "[{\"delay_ms\": 20, \"body\": ", first, "},\n",
        " {\"body\": {\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"refusal\",\"refusal\":\"No.\"}]}]}},\n",
        " {\"status\": 429, \"body\": {\"error\": {\"code\": \"rate_limit_exceeded\"}}}]",
    });
    defer gpa.free(file);
    var path_buf: [256]u8 = undefined;
    var client: Client = try .init(gpa, testing.io, .{ .api_key = null, .mock_path = try writeMock(&tmp, &path_buf, file) });
    defer client.deinit();
    try testing.expectEqual(.mock, client.mode());

    const wants = [_]Reply{
        .{ .output = "{\"message\":\"Made it red.\",\"operations\":[]}" },
        .{ .refusal = "No." },
        .{ .failure = .rate_limited },
        .{ .failure = .rate_limited },
    };
    for (wants) |want| {
        const call = try client.start(test_request);
        defer call.deinit();
        const got = try wait(call);
        try testing.expectEqual(std.meta.activeTag(want), std.meta.activeTag(got));
        switch (want) {
            .output => |s| try testing.expectEqualStrings(s, got.output),
            .refusal => |s| try testing.expectEqualStrings(s, got.refusal),
            .failure => |f| try testing.expectEqual(f, got.failure),
        }
    }
}

test "a mock file in the wrong form is refused" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [256]u8 = undefined;
    for ([_][]const u8{ "[]", "{\"body\":{}}", "[{\"status\":200}]", "[{\"status\":\"200\",\"body\":{}}]", "[{\"delay_ms\":-1,\"body\":{}}]", "[{" }) |contents| {
        try testing.expectError(error.InvalidMockFile, Client.init(testing.allocator, testing.io, .{ .api_key = "sk-x", .mock_path = try writeMock(&tmp, &path_buf, contents) }));
    }
    try testing.expectError(error.InvalidMockFile, Client.init(testing.allocator, testing.io, .{ .api_key = null, .mock_path = "no/such/mock.json" }));
}

test "without a key a call fails at once and sends nothing" {
    for ([_]?[]const u8{ null, "", " \n" }) |key| {
        var client: Client = try .init(testing.allocator, testing.io, .{ .api_key = key });
        defer client.deinit();
        try testing.expectEqual(.missing_key, client.mode());
        client.url = "https://127.0.0.1:1/"; // would fail as .network if used
        const call = try client.start(test_request);
        defer call.deinit();
        try testing.expectEqual(Failure.missing_key, call.poll().?.failure);
    }
}

test "cancelling a slow mock call ends it at once, even after its answer came" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [256]u8 = undefined;
    const path = try writeMock(&tmp, &path_buf, "[{\"delay_ms\": 60000, \"body\": {}}, {\"body\": {\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"{}\"}]}]}}]");
    var client: Client = try .init(gpa, testing.io, .{ .api_key = null, .mock_path = path });
    defer client.deinit();

    const began = Io.Timestamp.now(testing.io, .awake);
    const slow = try client.start(test_request);
    defer slow.deinit();
    try testing.expectEqual(null, slow.poll());
    slow.cancel();
    try testing.expect(began.untilNow(testing.io, .awake).toMilliseconds() < 1000);
    try testing.expectEqual(Failure.cancelled, slow.poll().?.failure);

    // A reply that arrived before Stop is not passed on.
    const quick = try client.start(test_request);
    defer quick.deinit();
    _ = try wait(quick);
    quick.cancel();
    try testing.expectEqual(Failure.cancelled, quick.poll().?.failure);
}

/// A server that accepts connections and never answers, as a stalled
/// network would.
const Silent = struct {
    server: Io.net.Server,
    url_buf: [64]u8 = undefined,

    fn init() !Silent {
        const address: Io.net.IpAddress = try .parse("127.0.0.1", 0);
        return .{ .server = try address.listen(testing.io, .{}) };
    }

    fn url(s: *Silent) ![]const u8 {
        return std.mem.print(&s.url_buf, "https://127.0.0.1:{d}/v1/responses", .{s.server.socket.address.getPort()});
    }
};

test "a call over HTTPS to a stalled server times out or is cancelled, and never logs the key" {
    var silent: Silent = try .init();
    defer silent.server.deinit(testing.io);
    const key = "sk-test-0123456789abcdef";
    var client: Client = try .init(testing.allocator, testing.io, .{ .api_key = key });
    defer client.deinit();
    try testing.expectEqual(.openai, client.mode());
    client.url = try silent.url();
    client.time_limit = .fromMilliseconds(300);
    @import("log.zig").setVerbose(true);
    defer @import("log.zig").setVerbose(false);
    _ = @import("log.zig").captured();

    const timed = try client.start(test_request);
    defer timed.deinit();
    try testing.expectEqual(Failure.timed_out, (try wait(timed)).failure);

    client.time_limit = time_limit;
    const began = Io.Timestamp.now(testing.io, .awake);
    const stopped = try client.start(test_request);
    defer stopped.deinit();
    try testing.io.sleep(.fromMilliseconds(100), .awake);
    try testing.expectEqual(null, stopped.poll());
    stopped.cancel();
    try testing.expect(began.untilNow(testing.io, .awake).toMilliseconds() < 1500);
    try testing.expectEqual(Failure.cancelled, stopped.poll().?.failure);

    const logged = @import("log.zig").captured();
    try testing.expect(std.mem.find(u8, logged, "took longer than 0 s") != null);
    try testing.expect(std.mem.find(u8, logged, "0123456789abcdef") == null);
    try testing.expect(std.mem.find(u8, logged, "sun") == null);
}

test "an endpoint that refuses connections is a network failure" {
    var silent: Silent = try .init();
    var client: Client = try .init(testing.allocator, testing.io, .{ .api_key = "sk-test" });
    defer client.deinit();
    client.url = try silent.url();
    silent.server.deinit(testing.io); // nothing listens on the port any more
    const call = try client.start(test_request);
    defer call.deinit();
    try testing.expectEqual(Failure.network, (try wait(call)).failure);
}
