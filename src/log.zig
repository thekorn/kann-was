//! The desktop editor's log: one line per message on stderr, such as
//! "error(git): git commit failed in /home/me/designs (exit 1): hook says no".
//!
//! By default only errors are written: failures the user should know about,
//! such as a git command that failed. `kann-was --verbose` also writes
//! warnings, what the editor did (opened, saved, committed) and the git
//! commands it ran. Messages name files, folders and git's own words, never
//! a design's contents, a diff or a commit message.
//!
//! The app's own messages go through `Scoped`; `logFn` takes std.log's,
//! such as those from nanoui, through the same filter. Under `zig build test` the
//! lines go to a buffer tests read with `captured`, not to stderr, and the
//! test runner's own std.log handler stays in charge of std.log.
const std = @import("std");
const builtin = @import("builtin");

const Level = std.log.Level;

/// The least severe level written, null for none; `--verbose` lowers it to
/// debug.
var threshold: ?Level = .err;

pub fn setVerbose(on: bool) void {
    threshold = if (on) .debug else .err;
}

/// Writes nothing from now on, not even errors: for `kann-was-cli terminal
/// --watch`, which draws on the terminal stderr goes to.
pub fn silence() void {
    threshold = null;
}

pub fn enabled(level: Level) bool {
    return @intFromEnum(level) <= @intFromEnum(threshold orelse return false);
}

/// `log.Scoped(.git).err("...", .{...})`, like std.log.scoped.
pub fn Scoped(comptime scope: @EnumLiteral()) type {
    return struct {
        pub fn err(comptime format: []const u8, args: anytype) void {
            write(.err, scope, format, args);
        }
        pub fn warn(comptime format: []const u8, args: anytype) void {
            write(.warn, scope, format, args);
        }
        pub fn info(comptime format: []const u8, args: anytype) void {
            write(.info, scope, format, args);
        }
        pub fn debug(comptime format: []const u8, args: anytype) void {
            write(.debug, scope, format, args);
        }
    };
}

/// std.log's handler in the editor (`std_options.logFn` in main.zig).
pub fn logFn(comptime level: Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    write(level, scope, format, args);
}

/// A line written whatever the level, for output the user asked for with
/// an option, such as where `--mcp` listens.
pub fn print(comptime format: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    emit(std.mem.print(&buf, format ++ "\n", args) catch cut(&buf));
}

fn write(comptime level: Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    if (!enabled(level)) return;
    const prefix = comptime level.asText() ++ (if (scope == .default) ": " else "(" ++ @tagName(scope) ++ "): ");
    var buf: [1024]u8 = undefined;
    emit(std.mem.print(&buf, prefix ++ format ++ "\n", args) catch cut(&buf));
}

/// A message too long for the buffer, ended with "…" and a newline.
fn cut(buf: []u8) []const u8 {
    const tail = "…\n";
    var n = buf.len - tail.len;
    while (n > 0 and buf[n] & 0xC0 == 0x80) n -= 1;
    @memcpy(buf[n..][0..tail.len], tail);
    return buf[0 .. n + tail.len];
}

/// On macOS nanoui leaves std's debug Io to its runtime library, so
/// std.debug.print can't compile in the app; write through libc there.
fn emit(line: []const u8) void {
    if (builtin.is_test) return capture(line);
    if (builtin.link_libc and builtin.os.tag != .windows) {
        _ = std.c.write(2, line.ptr, line.len);
    } else std.debug.print("{s}", .{line});
}

var capture_buf: [8192]u8 = undefined;
var capture_len: usize = 0;

fn capture(line: []const u8) void {
    if (capture_len + line.len > capture_buf.len) capture_len = 0;
    const n = @min(line.len, capture_buf.len);
    @memcpy(capture_buf[capture_len..][0..n], line[0..n]);
    capture_len += n;
}

/// Tests only: the lines logged since the last call, which it forgets.
/// The slice holds until the next message.
pub fn captured() []const u8 {
    const lines = capture_buf[0..capture_len];
    capture_len = 0;
    return lines;
}

const testing = std.testing;

test "only errors by default; --verbose writes every level" {
    defer setVerbose(false);
    _ = captured();
    const log = Scoped(.git);
    log.err("git {s} failed", .{"commit"});
    log.warn("a warning", .{});
    log.info("Saved {s}", .{"a.kw"});
    log.debug("ran git", .{});
    try testing.expectEqualStrings("error(git): git commit failed\n", captured());

    setVerbose(true);
    log.err("e", .{});
    log.warn("w", .{});
    log.info("i", .{});
    log.debug("d", .{});
    logFn(.info, .default, "from std.log", .{});
    try testing.expectEqualStrings("error(git): e\nwarning(git): w\ninfo(git): i\ndebug(git): d\ninfo: from std.log\n", captured());

    setVerbose(false);
    logFn(.warn, .nanoui, "hidden", .{});
    print("MCP access is on at {s}", .{"/run/x.sock"});
    try testing.expectEqualStrings("MCP access is on at /run/x.sock\n", captured());
}

test "a message longer than a line is cut at a character" {
    _ = captured();
    var long: [1200]u8 = undefined;
    for (0..600) |i| long[2 * i ..][0..2].* = "é".*;
    Scoped(.default).err("{s}", .{&long});
    const line = captured();
    try testing.expect(std.mem.endsWith(u8, line, "…\n"));
    try testing.expect(std.unicode.utf8ValidateSlice(line));
    try testing.expect(line.len <= 1024);
}
