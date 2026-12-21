//! Where a running editor's MCP socket lives, shared by the editor and its
//! stdio bridge `kann-was-mcp`.
//!
//! Each editor started with `--mcp` listens on `<dir>/<pid>.sock`, where
//! `<dir>` is `$XDG_RUNTIME_DIR/kann-was`, else `/tmp/kann-was-<uid>`.
//! `$TMPDIR` is ignored: on macOS a login shell sets it to a per-user folder
//! while Nix shells unset it, so the editor and the bridge could disagree.
//! The directory is private: it must be a real
//! directory owned by this user that nobody else can enter, so only this
//! user's processes can connect.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const c = std.c;

pub const supported = Io.net.has_unix_sockets and builtin.os.tag != .windows and builtin.os.tag != .wasi;

/// The longest socket path the system takes, with room for its terminator.
pub const max_path = Io.net.UnixAddress.max_len;

pub const Error = error{ NameTooLong, CreateDirFailed, UnsafeDirectory };

/// The environment variables that choose the directory.
pub const Env = struct {
    runtime_dir: ?[]const u8 = null,
};

/// Creates the private socket directory if needed and returns its path in
/// `buf`. Refuses a directory someone else owns or could enter, and a
/// symbolic link in its place.
pub fn privateDir(buf: *[max_path:0]u8, env: Env) Error![:0]const u8 {
    const uid = c.getuid();
    const path = if (nonEmpty(env.runtime_dir)) |d|
        std.mem.printSentinel(buf, "{s}/kann-was", .{trimSlash(d)}, 0)
    else
        std.mem.printSentinel(buf, "/tmp/kann-was-{d}", .{uid}, 0);
    const dir = path catch return error.NameTooLong;
    switch (std.posix.errno(c.mkdir(dir.ptr, 0o700))) {
        .SUCCESS, .EXIST => {},
        else => return error.CreateDirFailed,
    }
    const st = lstat(dir) orelse return error.UnsafeDirectory;
    if (st.mode & c.S.IFMT != c.S.IFDIR or st.uid != uid or st.mode & 0o077 != 0) return error.UnsafeDirectory;
    return dir;
}

/// The socket path of the editor with process id `pid`.
pub fn socketPath(buf: *[max_path:0]u8, dir: []const u8, pid: i64) Error![:0]const u8 {
    return std.mem.printSentinel(buf, "{s}/{d}.sock", .{ dir, pid }, 0) catch error.NameTooLong;
}

/// Whether `name` is a socket file name in the private directory.
pub fn isSocketName(name: []const u8) bool {
    const stem = std.mem.cutSuffix(u8, name, ".sock") orelse return false;
    if (stem.len == 0) return false;
    for (stem) |ch| if (!std.ascii.isDigit(ch)) return false;
    return true;
}

/// Whether `path` is a socket, not a link to one, owned by this user.
pub fn isOwnSocket(path: [:0]const u8) bool {
    const st = lstat(path) orelse return false;
    return st.mode & c.S.IFMT == c.S.IFSOCK and st.uid == c.getuid();
}

/// The type, mode and owner of `path` itself, not of what a link names.
pub const Info = struct { mode: u32, uid: u32 };

pub fn lstat(path: [:0]const u8) ?Info {
    if (builtin.os.tag == .linux) {
        var sx: std.os.linux.Statx = undefined;
        if (c.statx(c.AT.FDCWD, path.ptr, c.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .MODE = true, .UID = true }, &sx) != 0) return null;
        return .{ .mode = sx.mode, .uid = sx.uid };
    }
    var st: c.Stat = undefined;
    if (c.fstatat(c.AT.FDCWD, path.ptr, &st, c.AT.SYMLINK_NOFOLLOW) != 0) return null;
    return .{ .mode = @intCast(st.mode), .uid = @intCast(st.uid) };
}

fn nonEmpty(s: ?[]const u8) ?[]const u8 {
    const v = s orelse return null;
    return if (v.len == 0) null else v;
}

fn trimSlash(s: []const u8) []const u8 {
    const t = std.mem.trimEnd(u8, s, "/");
    return if (t.len == 0) s[0..@min(s.len, 1)] else t;
}

test "socket names are a process id with .sock" {
    try std.testing.expect(isSocketName("4242.sock"));
    try std.testing.expect(!isSocketName(".sock"));
    try std.testing.expect(!isSocketName("42.sock.bak"));
    try std.testing.expect(!isSocketName("../42.sock"));
    try std.testing.expect(!isSocketName("42"));
}

test "the private directory is created for this user only and a shared one is refused" {
    if (!supported) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [max_path]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const root = root_buf[0..root_len];

    var buf: [max_path:0]u8 = undefined;
    const dir = try privateDir(&buf, .{ .runtime_dir = root });
    try std.testing.expect(std.mem.endsWith(u8, dir, "/kann-was"));
    try std.testing.expectEqual(0o700, lstat(dir).?.mode & 0o777);
    // A second editor reuses it.
    _ = try privateDir(&buf, .{ .runtime_dir = root });

    try std.testing.expectEqual(0, c.chmod(dir.ptr, 0o755));
    try std.testing.expectError(error.UnsafeDirectory, privateDir(&buf, .{ .runtime_dir = root }));

    // Without XDG_RUNTIME_DIR the directory is per user under /tmp.
    const fallback = try privateDir(&buf, .{});
    var want_buf: [max_path]u8 = undefined;
    try std.testing.expectEqualStrings(try std.fmt.bufPrint(&want_buf, "/tmp/kann-was-{d}", .{c.getuid()}), fallback);

    var sock_buf: [max_path:0]u8 = undefined;
    const sock = try socketPath(&sock_buf, fallback, 99);
    try std.testing.expect(std.mem.endsWith(u8, sock, "/99.sock"));
    try std.testing.expect(!isOwnSocket(sock));
}
