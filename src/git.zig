//! Tracks a design's saved changes in git and commits them when the user asks.
//!
//! The desktop editor calls these after it opens, saves or commits a design,
//! or when the user starts tracking one. Each call runs the `git` command in
//! the design's folder and waits for it. Saved changes pile up in the working
//! tree until the user commits; nothing here stages, commits or pushes on its
//! own. `commit` writes exactly one file to history, the design as it is on
//! disk, and leaves every other path's staged and unstaged work as it was.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const log = @import("log.zig").Scoped(.git);

pub const State = enum {
    /// No `git` executable on PATH.
    no_git,
    /// The design's folder is in no repository; `startTracking` makes one.
    outside_repo,
    /// In a repository, but .gitignore excludes the design.
    ignored,
    /// In a repository, never committed (also when the repository has no
    /// commits yet). Committing adds it.
    untracked,
    /// The file on disk differs from HEAD: the saved, uncommitted changes.
    changed,
    /// The file on disk matches HEAD.
    unchanged,
    /// The design has unresolved conflicts, or the repository is in the
    /// middle of a merge, rebase, cherry-pick or revert. Resolve that in git
    /// first; `commit` refuses.
    conflicted,
};

pub const Status = struct {
    state: State,
    /// Top folder of the repository (owned), null for no_git and outside_repo.
    root: ?[]u8 = null,
    /// Lines added and removed against HEAD (untracked: added = line count).
    added: u32 = 0,
    removed: u32 = 0,

    pub fn deinit(s: *Status, gpa: Allocator) void {
        if (s.root) |r| gpa.free(r);
        s.* = undefined;
    }
};

/// git's own words when a call fails: the first line it printed to stderr,
/// such as "Author identity unknown" or a hook's message. Empty on success.
pub const Diagnostics = struct {
    buf: [256]u8 = undefined,
    len: usize = 0,

    pub fn message(d: *const Diagnostics) []const u8 {
        return d.buf[0..d.len];
    }

    /// Keeps the first line that is not a hint, without "fatal: " or
    /// "error: ", cut to fit at a UTF-8 boundary.
    fn set(d: *Diagnostics, stderr: []const u8) void {
        d.len = 0;
        var lines = std.mem.splitScalar(u8, stderr, '\n');
        const line = while (lines.next()) |l| {
            const t = std.mem.trim(u8, l, " \t\r");
            if (t.len > 0 and !std.mem.startsWith(u8, t, "hint:")) break t;
        } else return;
        var text = line;
        for ([_][]const u8{ "fatal: ", "error: " }) |prefix| {
            if (std.mem.startsWith(u8, text, prefix)) text = text[prefix.len..];
        }
        var n = @min(text.len, d.buf.len);
        while (n < text.len and n > 0 and text[n] & 0xC0 == 0x80) n -= 1;
        @memcpy(d.buf[0..n], text[0..n]);
        d.len = n;
    }
};

pub const Error = error{
    /// No `git` executable on PATH.
    GitNotFound,
    /// The design's folder is in no repository.
    NotARepository,
    /// .gitignore excludes the design.
    Ignored,
    /// Unresolved conflicts, or a merge, rebase, cherry-pick or revert in
    /// progress.
    Conflicted,
    /// The design on disk matches HEAD.
    NothingToCommit,
    /// The message is blank.
    EmptyMessage,
    /// git failed; `Diagnostics` holds its message.
    GitFailed,
} || Allocator.Error || Io.Cancelable;

/// A commit `commit` made. SHA-256 repositories have 64 digit hashes.
pub const Commit = struct {
    hash: [64]u8,
    hash_len: u8,

    pub fn full(c: *const Commit) []const u8 {
        return c.hash[0..c.hash_len];
    }

    /// The first 7 digits, as git shows them.
    pub fn short(c: *const Commit) []const u8 {
        return c.hash[0..@min(7, c.hash_len)];
    }
};

/// Where the design is in git's terms, for `status`, `diff` and `commit`.
pub fn status(io: Io, gpa: Allocator, path: []const u8) Error!Status {
    var p = try probe(io, gpa, path);
    errdefer p.status.deinit(gpa);
    const at = Location.of(path);
    switch (p.status.state) {
        .untracked => {
            const lines = try numstat(io, gpa, at, &.{ "diff", "--no-index", "--numstat", "--", "/dev/null", at.name });
            p.status.added = lines.added;
        },
        .changed => {
            const lines = try numstat(io, gpa, at, &.{ "diff", "--numstat", "HEAD", "--", at.name });
            p.status.added = lines.added;
            p.status.removed = lines.removed;
        },
        else => {},
    }
    return p.status;
}

/// Unified diff of the saved file against HEAD, owned: the whole file as
/// added lines for an untracked design, empty when unchanged. No color and
/// no external diff tool.
pub fn diff(io: Io, gpa: Allocator, path: []const u8, diag: ?*Diagnostics) Error![]u8 {
    if (diag) |d| d.len = 0;
    var p = try probe(io, gpa, path);
    defer p.status.deinit(gpa);
    const at = Location.of(path);
    const opts = [_][]const u8{ "--no-color", "--no-ext-diff", "--no-textconv" };
    var r = switch (p.status.state) {
        .no_git => return error.GitNotFound,
        .outside_repo => return error.NotARepository,
        .ignored => return error.Ignored,
        .unchanged => return gpa.alloc(u8, 0),
        .untracked => try git(io, gpa, at.dir, &(.{"diff"} ++ opts ++ .{ "--no-index", "--", "/dev/null", at.name })),
        .changed, .conflicted => try git(io, gpa, at.dir, &(.{"diff"} ++ opts ++ .{ "HEAD", "--", at.name })),
    };
    defer gpa.free(r.err);
    errdefer gpa.free(r.out);
    // `diff --no-index` exits with 1 when the files differ, which they do.
    const ok = r.code == 0 or (p.status.state == .untracked and r.code == 1);
    if (!ok) return r.fail(diag);
    return r.out;
}

/// The explicit "start tracking" action for a design outside any
/// repository: `git init` in the design's folder. It never adds or commits
/// anything, and does nothing when the folder is already in a repository.
pub fn startTracking(io: Io, gpa: Allocator, path: []const u8, diag: ?*Diagnostics) Error!void {
    if (diag) |d| d.len = 0;
    const at = Location.of(path);
    var where = try locate(io, gpa, at);
    defer where.deinit(gpa);
    switch (where) {
        .no_git => return error.GitNotFound,
        .repo => return,
        .outside => {},
    }
    var r = try git(io, gpa, at.dir, &.{ "init", "--quiet" });
    defer r.deinit(gpa);
    if (r.code != 0) return r.fail(diag);
}

/// The name git signs commits with for the design at `path`, or in the
/// current folder for a design not saved yet: `user.name` (owned). null when
/// git is missing or sets no name.
pub fn userName(io: Io, gpa: Allocator, path: ?[]const u8) Error!?[]u8 {
    const dir = if (path) |p| Location.of(p).dir else ".";
    var r = git(io, gpa, dir, &.{ "config", "user.name" }) catch |e| return if (e == error.GitNotFound) null else e;
    defer r.deinit(gpa);
    // Exit 1: no name set.
    if (r.code != 0) return null;
    const name = std.mem.trim(u8, r.out, " \t\r\n");
    if (name.len == 0) return null;
    return try gpa.dupe(u8, name);
}

/// Commits exactly this design as it is on disk, with `message`, to the
/// local repository. Every other path's index entry and file stay as they
/// were: other staged files stay staged and are not part of the commit.
/// Bytes the user staged for the design outside the app give way to the
/// file on disk. Works for an untracked design and in a repository with no
/// commits yet. Runs the repository's hooks and never pushes.
pub fn commit(io: Io, gpa: Allocator, path: []const u8, message: []const u8, diag: ?*Diagnostics) Error!Commit {
    if (diag) |d| d.len = 0;
    const msg = std.mem.trim(u8, message, " \t\r\n");
    if (msg.len == 0) return error.EmptyMessage;
    var p = try probe(io, gpa, path);
    const state = p.status.state;
    p.status.deinit(gpa);
    switch (state) {
        .no_git => return error.GitNotFound,
        .outside_repo => return error.NotARepository,
        .ignored => return error.Ignored,
        .conflicted => return error.Conflicted,
        .unchanged => return error.NothingToCommit,
        .untracked, .changed => {},
    }
    const at = Location.of(path);

    // `commit --only <path>` commits HEAD plus that one path from disk,
    // without the rest of the index, but only for a path the index knows.
    // An intent-to-add entry makes it known without staging its content.
    if (!p.in_index) {
        var r = try git(io, gpa, at.dir, &.{ "add", "--intent-to-add", "--", at.name });
        defer r.deinit(gpa);
        if (r.code != 0) return r.fail(diag);
    }
    {
        var r = try git(io, gpa, at.dir, &.{ "commit", "--quiet", "--only", "-m", msg, "--", at.name });
        defer r.deinit(gpa);
        if (r.code != 0) {
            // Take back the intent-to-add entry, so the index is as it was.
            if (!p.in_index) {
                if (git(io, gpa, at.dir, &.{ "rm", "--cached", "--quiet", "--", at.name })) |undo| {
                    var u = undo;
                    u.deinit(gpa);
                } else |_| {}
            }
            return r.fail(diag);
        }
    }
    var r = try git(io, gpa, at.dir, &.{ "rev-parse", "HEAD" });
    defer r.deinit(gpa);
    if (r.code != 0) return r.fail(diag);
    const hash = std.mem.trim(u8, r.out, " \r\n");
    var c: Commit = .{ .hash = undefined, .hash_len = @intCast(@min(hash.len, 64)) };
    @memcpy(c.hash[0..c.hash_len], hash[0..c.hash_len]);
    return c;
}

/// The design's folder, where git runs, and its file name there, which
/// git reads as a literal path rather than a pattern.
const Location = struct {
    dir: []const u8,
    name: []const u8,

    fn of(path: []const u8) Location {
        return .{ .dir = Io.Dir.path.dirname(path) orelse ".", .name = Io.Dir.path.basename(path) };
    }
};

/// A finished git command: its output (owned) and exit code, null when a
/// signal ended it, with the subcommand and folder it ran in (borrowed).
const Run = struct {
    out: []u8,
    err: []u8,
    code: ?u8,
    cmd: []const u8,
    dir: []const u8,

    fn deinit(r: *Run, gpa: Allocator) void {
        gpa.free(r.out);
        gpa.free(r.err);
    }

    /// Logs the failure as an error, reports git's message to `diag` and
    /// returns error.GitFailed. The log names the command and folder but
    /// not its other arguments, such as a commit message.
    fn fail(r: *const Run, diag: ?*Diagnostics) Error {
        var d: Diagnostics = .{};
        d.set(r.err);
        const why = if (d.len > 0) d.message() else "git printed no message";
        if (r.code) |c|
            log.err("git {s} failed in {s} (exit {d}): {s}", .{ r.cmd, r.dir, c, why })
        else
            log.err("git {s} in {s} was ended by a signal", .{ r.cmd, r.dir });
        if (diag) |out| out.* = d;
        return error.GitFailed;
    }
};

/// Runs `git -C <dir> <args>` with stdin closed, so neither a pager, an
/// editor nor a hook waits for input.
fn git(io: Io, gpa: Allocator, dir: []const u8, args: []const []const u8) Error!Run {
    const prefix = [_][]const u8{ "git", "--no-pager", "--literal-pathspecs", "-C", dir };
    var argv: [prefix.len + 12][]const u8 = undefined;
    @memcpy(argv[0..prefix.len], &prefix);
    @memcpy(argv[prefix.len..][0..args.len], args);
    const start: Io.Timestamp = .now(io, .awake);
    const r = std.process.run(gpa, io, .{ .argv = argv[0 .. prefix.len + args.len] }) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Canceled,
        error.FileNotFound => {
            log.debug("git isn't on PATH", .{});
            return error.GitNotFound;
        },
        else => {
            log.err("couldn't run git {s} in {s}: {t}", .{ args[0], dir, e });
            return error.GitFailed;
        },
    };
    const run: Run = .{ .out = r.stdout, .err = r.stderr, .cmd = args[0], .dir = dir, .code = switch (r.term) {
        .exited => |c| c,
        else => null,
    } };
    log.debug("git {s} in {s}: exit {?d} after {d} ms", .{ args[0], dir, run.code, start.untilNow(io, .awake).toMilliseconds() });
    return run;
}

const Lines = struct { added: u32 = 0, removed: u32 = 0 };

/// Runs a `diff --numstat` and reads its first line, "added<TAB>removed".
fn numstat(io: Io, gpa: Allocator, at: Location, args: []const []const u8) Error!Lines {
    var r = try git(io, gpa, at.dir, args);
    defer r.deinit(gpa);
    if (r.code != 0 and r.code != 1) return r.fail(null);
    var fields = std.mem.splitScalar(u8, r.out, '\t');
    // Binary files show "-" for both.
    return .{
        .added = std.fmt.parseInt(u32, fields.first(), 10) catch 0,
        .removed = std.fmt.parseInt(u32, fields.next() orelse "", 10) catch 0,
    };
}

/// Whether the design's folder is in a repository, and its root and
/// unfinished operations when it is.
const Where = union(enum) {
    no_git,
    outside,
    repo: struct { root: []u8, busy: bool },

    fn deinit(w: *Where, gpa: Allocator) void {
        if (w.* == .repo) gpa.free(w.repo.root);
    }
};

fn locate(io: Io, gpa: Allocator, at: Location) Error!Where {
    const ops = [_][]const u8{ "MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-merge", "rebase-apply" };
    var args: [1 + 1 + 2 * ops.len][]const u8 = undefined;
    args[0] = "rev-parse";
    args[1] = "--show-toplevel";
    for (ops, 0..) |op, i| args[2 + 2 * i ..][0..2].* = .{ "--git-path", op };
    var r = git(io, gpa, at.dir, &args) catch |e| return if (e == error.GitNotFound) .no_git else e;
    defer r.deinit(gpa);
    if (r.code != 0) {
        // git words this differently in other languages; those fail safe
        // as GitFailed instead of offering to initialize a repository.
        if (std.mem.find(u8, r.err, "not a git repository") != null) return .outside;
        return r.fail(null);
    }
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, r.out, "\n"), '\n');
    const root = try gpa.dupe(u8, std.mem.trimEnd(u8, lines.first(), "\r"));
    errdefer gpa.free(root);
    // The paths are relative to the design's folder, or absolute.
    var dir = Io.Dir.cwd().openDir(io, at.dir, .{}) catch |e| {
        log.err("couldn't open {s}: {t}", .{ at.dir, e });
        return error.GitFailed;
    };
    defer dir.close(io);
    var busy = false;
    while (lines.next()) |l| {
        if (dir.access(io, std.mem.trimEnd(u8, l, "\r"), .{})) |_| {
            busy = true;
        } else |e| if (e == error.Canceled) return error.Canceled;
    }
    return .{ .repo = .{ .root = root, .busy = busy } };
}

const Probe = struct {
    status: Status,
    /// The index has an entry for the design, so `commit --only` can name it.
    in_index: bool = false,
};

/// The state without line counts. The root in `status` is owned.
fn probe(io: Io, gpa: Allocator, path: []const u8) Error!Probe {
    const at = Location.of(path);
    var where = try locate(io, gpa, at);
    const repo = switch (where) {
        .no_git => return .{ .status = .{ .state = .no_git } },
        .outside => return .{ .status = .{ .state = .outside_repo } },
        .repo => |repo| repo,
    };
    errdefer where.deinit(gpa);

    var r = try git(io, gpa, at.dir, &.{ "status", "--porcelain=v2", "-z", "--branch", "--untracked-files=all", "--ignored=matching", "--", at.name });
    defer r.deinit(gpa);
    if (r.code != 0) return r.fail(null);

    var initial = false;
    var entry: ?[]const u8 = null;
    var records = std.mem.splitScalar(u8, r.out, 0);
    while (records.next()) |rec| {
        if (std.mem.eql(u8, rec, "# branch.oid (initial)")) initial = true;
        if (rec.len > 0 and rec[0] != '#' and entry == null) entry = rec;
        // A rename record is followed by its original path.
        if (rec.len > 0 and rec[0] == '2') _ = records.next();
    }

    // Ordinary ("1") and renamed ("2") records start "1 XY", with X the
    // index against HEAD and Y the file against the index. No record means
    // the design matches both, or does not exist.
    const kind: u8 = if (entry) |e| e[0] else '1';
    const xy: []const u8 = if (entry) |e| (if (e.len >= 4) e[2..4] else "..") else "..";
    const in_index = switch (kind) {
        '1', '2' => xy[0] != 'D',
        else => false,
    };
    const in_head = !initial and kind != '?' and kind != '!' and xy[0] != 'A' and xy[1] != 'A';

    const state: State = if (repo.busy or kind == 'u')
        .conflicted
    else if (kind == '!')
        .ignored
    else if (!in_head)
        .untracked
    else if (try differsFromHead(io, gpa, at))
        .changed
    else
        .unchanged;
    return .{ .status = .{ .state = state, .root = repo.root }, .in_index = in_index };
}

fn differsFromHead(io: Io, gpa: Allocator, at: Location) Error!bool {
    var r = try git(io, gpa, at.dir, &.{ "diff", "--quiet", "--no-ext-diff", "HEAD", "--", at.name });
    defer r.deinit(gpa);
    return switch (r.code orelse return r.fail(null)) {
        0 => false,
        1 => true,
        else => r.fail(null),
    };
}

// Tests drive real git in disposable repositories under /tmp, outside any
// repository, so `outside_repo` holds there. They skip without git.

const testing = std.testing;
const logs = @import("log.zig");

const Scratch = struct {
    arena: std.heap.ArenaAllocator,
    root: []const u8,

    fn init() !Scratch {
        if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        errdefer arena.deinit();
        var bytes: [8]u8 = undefined;
        testing.io.random(&bytes);
        const root = try arena.allocator().print("/tmp/kann-was-git-{s}", .{&std.fmt.bytesToHex(bytes, .lower)});
        try Io.Dir.cwd().createDirPath(testing.io, root);
        var s: Scratch = .{ .arena = arena, .root = root };
        var r = git(testing.io, testing.allocator, root, &.{"--version"}) catch |e| {
            s.deinit();
            return if (e == error.GitNotFound) error.SkipZigTest else e;
        };
        r.deinit(testing.allocator);
        return s;
    }

    fn deinit(s: *Scratch) void {
        Io.Dir.cwd().deleteTree(testing.io, s.root) catch {};
        s.arena.deinit();
    }

    fn path(s: *Scratch, sub: []const u8) []const u8 {
        return Io.Dir.path.join(s.arena.allocator(), &.{ s.root, sub }) catch @panic("OOM");
    }

    fn write(s: *Scratch, sub: []const u8, data: []const u8) !void {
        const p = s.path(sub);
        if (Io.Dir.path.dirname(p)) |d| try Io.Dir.cwd().createDirPath(testing.io, d);
        try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = p, .data = data });
    }

    fn read(s: *Scratch, sub: []const u8) ![]u8 {
        return Io.Dir.cwd().readFileAlloc(testing.io, s.path(sub), s.arena.allocator(), .unlimited);
    }

    /// Runs git in the scratch folder, expects success and returns stdout.
    fn run(s: *Scratch, args: []const []const u8) ![]const u8 {
        var r = try git(testing.io, testing.allocator, s.root, args);
        defer r.deinit(testing.allocator);
        if (r.code != 0) {
            std.debug.print("git {s} failed: {s}\n", .{ args[0], r.err });
            return error.TestUnexpectedResult;
        }
        return s.arena.allocator().dupe(u8, r.out);
    }

    /// A repository with an identity, no signing and no hooks from the
    /// machine's global config.
    fn initRepo(s: *Scratch) !void {
        _ = try s.run(&.{ "init", "--quiet" });
        _ = try s.run(&.{ "config", "user.name", "Test" });
        _ = try s.run(&.{ "config", "user.email", "test@example.com" });
        _ = try s.run(&.{ "config", "commit.gpgsign", "false" });
        _ = try s.run(&.{ "config", "core.hooksPath", ".git/no-hooks" });
    }

    fn state(s: *Scratch, sub: []const u8) !Status {
        return status(testing.io, testing.allocator, s.path(sub));
    }

    fn commitDesign(s: *Scratch, sub: []const u8, msg: []const u8) !Commit {
        return commit(testing.io, testing.allocator, s.path(sub), msg, null);
    }
};

fn expectState(want: State, s: *Scratch, sub: []const u8) !void {
    var st = try s.state(sub);
    defer st.deinit(testing.allocator);
    try testing.expectEqual(want, st.state);
}

test "saves pile up as changes against HEAD until the user commits them once" {
    var s = try Scratch.init();
    defer s.deinit();
    try s.initRepo();
    try s.write("d.kw", "kannwas 2\nframe a\n");
    {
        var st = try s.state("d.kw");
        defer st.deinit(testing.allocator);
        try testing.expectEqual(State.untracked, st.state);
        try testing.expectEqual(@as(u32, 2), st.added);
        try testing.expectEqualStrings(std.mem.trimEnd(u8, try s.run(&.{ "rev-parse", "--show-toplevel" }), "\n"), st.root.?);
    }
    const first = try s.commitDesign("d.kw", "Start the design");
    try expectState(.unchanged, &s, "d.kw");
    try testing.expectEqualStrings(std.mem.trimEnd(u8, try s.run(&.{ "rev-parse", "HEAD" }), "\n"), first.full());

    // Three saves, then one commit.
    try s.write("d.kw", "kannwas 2\nframe b\n");
    try expectState(.changed, &s, "d.kw");
    try s.write("d.kw", "kannwas 2\nframe b\nrect c\n");
    try s.write("d.kw", "kannwas 2\nframe b\nrect c\nrect d\n");
    {
        var st = try s.state("d.kw");
        defer st.deinit(testing.allocator);
        try testing.expectEqual(State.changed, st.state);
        try testing.expectEqual(@as(u32, 3), st.added);
        try testing.expectEqual(@as(u32, 1), st.removed);
    }
    const patch = try diff(testing.io, testing.allocator, s.path("d.kw"), null);
    defer testing.allocator.free(patch);
    for ([_][]const u8{ "-frame a\n", "+frame b\n", "+rect c\n", "+rect d\n" }) |line| {
        try testing.expect(std.mem.find(u8, patch, line) != null);
    }
    try testing.expect(std.mem.find(u8, patch, "\x1b[") == null);

    const second = try s.commitDesign("d.kw", "  Add c and d\n");
    try testing.expectEqualStrings(second.full()[0..7], second.short());
    try testing.expect(!std.mem.eql(u8, first.full(), second.full()));
    try testing.expectEqualStrings("Add c and d\nStart the design\n", try s.run(&.{ "log", "--format=%s" }));
    try testing.expectEqualStrings("kannwas 2\nframe b\nrect c\nrect d\n", try s.run(&.{ "show", "HEAD:d.kw" }));
    try expectState(.unchanged, &s, "d.kw");
    const empty = try diff(testing.io, testing.allocator, s.path("d.kw"), null);
    defer testing.allocator.free(empty);
    try testing.expectEqualStrings("", empty);
}

test "a commit leaves other files' staged and unstaged work as it was" {
    var s = try Scratch.init();
    defer s.deinit();
    try s.initRepo();
    try s.write("d.kw", "kannwas 2\n");
    try s.write("staged.txt", "one\n");
    try s.write("edited.txt", "one\n");
    _ = try s.run(&.{ "add", "." });
    _ = try s.run(&.{ "commit", "--quiet", "-m", "base" });

    try s.write("staged.txt", "two\n");
    _ = try s.run(&.{ "add", "staged.txt" });
    try s.write("staged.txt", "three\n");
    try s.write("edited.txt", "two\n");
    try s.write("new.txt", "new\n");
    try s.write("d.kw", "kannwas 2\nframe a\n");
    _ = try s.commitDesign("d.kw", "Frame a");

    try testing.expectEqualStrings("d.kw\n", try s.run(&.{ "show", "--name-only", "--format=", "HEAD" }));
    try testing.expectEqualStrings("two\n", try s.run(&.{ "show", ":staged.txt" }));
    try testing.expectEqualStrings("three\n", try s.read("staged.txt"));
    try testing.expectEqualStrings("one\n", try s.run(&.{ "show", ":edited.txt" }));
    try testing.expectEqualStrings("two\n", try s.read("edited.txt"));
    try testing.expectEqualStrings(
        " M edited.txt\nMM staged.txt\n?? new.txt\n",
        try s.run(&.{ "status", "--porcelain", "--untracked-files=all" }),
    );
}

test "a design staged in part outside the app commits the bytes on disk" {
    var s = try Scratch.init();
    defer s.deinit();
    try s.initRepo();
    try s.write("d.kw", "kannwas 2\n");
    _ = try s.commitDesign("d.kw", "Empty");
    try s.write("d.kw", "kannwas 2\nframe staged\n");
    _ = try s.run(&.{ "add", "d.kw" });
    try s.write("d.kw", "kannwas 2\nframe saved\n");
    try expectState(.changed, &s, "d.kw");

    _ = try s.commitDesign("d.kw", "Saved");
    try testing.expectEqualStrings("kannwas 2\nframe saved\n", try s.run(&.{ "show", "HEAD:d.kw" }));
    try testing.expectEqualStrings("", try s.run(&.{ "status", "--porcelain" }));
}

test "start tracking makes a repository whose first commit holds only the design" {
    var s = try Scratch.init();
    defer s.deinit();
    try s.write("d.kw", "kannwas 2\n");
    {
        var st = try s.state("d.kw");
        defer st.deinit(testing.allocator);
        try testing.expectEqual(State.outside_repo, st.state);
        try testing.expectEqual(null, st.root);
    }
    try testing.expectError(error.NotARepository, s.commitDesign("d.kw", "No"));
    try testing.expectError(error.NotARepository, diff(testing.io, testing.allocator, s.path("d.kw"), null));

    try startTracking(testing.io, testing.allocator, s.path("d.kw"), null);
    try expectState(.untracked, &s, "d.kw");
    try testing.expectEqualStrings("", try s.run(&.{ "status", "--porcelain", "--untracked-files=no" }));
    _ = try s.run(&.{ "config", "user.name", "Test" });
    _ = try s.run(&.{ "config", "user.email", "test@example.com" });
    _ = try s.run(&.{ "config", "commit.gpgsign", "false" });

    const patch = try diff(testing.io, testing.allocator, s.path("d.kw"), null);
    defer testing.allocator.free(patch);
    try testing.expect(std.mem.find(u8, patch, "--- /dev/null\n") != null);
    try testing.expect(std.mem.find(u8, patch, "+kannwas 2\n") != null);

    try s.write("other.txt", "staged\n");
    _ = try s.run(&.{ "add", "other.txt" });
    _ = try s.commitDesign("d.kw", "First");
    try testing.expectEqualStrings("d.kw\n", try s.run(&.{ "show", "--name-only", "--format=", "HEAD" }));
    try testing.expectEqualStrings("A  other.txt\n", try s.run(&.{ "status", "--porcelain" }));

    // In a repository already, here a subfolder, it does nothing.
    try s.write("sub/e.kw", "kannwas 2\n");
    try startTracking(testing.io, testing.allocator, s.path("sub/e.kw"), null);
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().access(testing.io, s.path("sub/.git"), .{}));
    try expectState(.untracked, &s, "sub/e.kw");
}

test "a design in a subfolder with spaces and pattern characters commits alone" {
    var s = try Scratch.init();
    defer s.deinit();
    try s.initRepo();
    try s.write("my designs/a b*.kw", "kannwas 2\n");
    try s.write("my designs/a b1.kw", "kannwas 2\n");
    _ = try s.run(&.{ "add", "." });
    _ = try s.run(&.{ "commit", "--quiet", "-m", "base" });
    try s.write("my designs/a b*.kw", "kannwas 2\nframe x\n");
    try s.write("my designs/a b1.kw", "kannwas 2\nframe y\n");

    try expectState(.changed, &s, "my designs/a b*.kw");
    _ = try s.commitDesign("my designs/a b*.kw", "Frame x");
    try testing.expectEqualStrings("my designs/a b*.kw\n", try s.run(&.{ "-c", "core.quotePath=false", "show", "--name-only", "--format=", "HEAD" }));
    try expectState(.unchanged, &s, "my designs/a b*.kw");
    try expectState(.changed, &s, "my designs/a b1.kw");
}

test "a failed commit reports git's message and leaves the index as it was" {
    var s = try Scratch.init();
    defer s.deinit();
    try s.initRepo();
    try s.write("hooks/pre-commit", "#!/bin/sh\necho 'hook says no' >&2\nexit 1\n");
    _ = try s.run(&.{ "config", "core.hooksPath", s.path("hooks") });
    const chmod = try std.process.run(testing.allocator, testing.io, .{ .argv = &.{ "chmod", "+x", s.path("hooks/pre-commit") } });
    testing.allocator.free(chmod.stdout);
    testing.allocator.free(chmod.stderr);

    try s.write("other.txt", "staged\n");
    _ = try s.run(&.{ "add", "other.txt" });
    try s.write("d.kw", "kannwas 2\n");
    const before = try s.run(&.{ "ls-files", "--stage" });

    var d: Diagnostics = .{};
    _ = logs.captured();
    try testing.expectError(error.GitFailed, commit(testing.io, testing.allocator, s.path("d.kw"), "Secret plan", &d));
    try testing.expectEqualStrings("hook says no", d.message());
    // The error log says which command failed where, in git's words, and
    // leaves the commit message out.
    const logged = logs.captured();
    const want = try s.arena.allocator().print("error(git): git commit failed in {s} (exit 1): hook says no\n", .{s.root});
    try testing.expectEqualStrings(want, logged);
    try testing.expectEqualStrings(before, try s.run(&.{ "ls-files", "--stage" }));
    try expectState(.untracked, &s, "d.kw");

    _ = try s.run(&.{ "config", "--unset", "core.hooksPath" });
    _ = try s.commitDesign("d.kw", "First");
    try testing.expectEqualStrings("A  other.txt\n", try s.run(&.{ "status", "--porcelain", "--untracked-files=no" }));
}

test "commit refuses blank messages, unchanged, ignored and conflicted designs" {
    var s = try Scratch.init();
    defer s.deinit();
    try s.initRepo();
    try s.write("d.kw", "kannwas 2\n");
    try testing.expectError(error.EmptyMessage, s.commitDesign("d.kw", " \n\t"));
    _ = try s.commitDesign("d.kw", "Base");
    try testing.expectError(error.NothingToCommit, s.commitDesign("d.kw", "Again"));

    try s.write(".gitignore", "ignored.kw\n");
    try s.write("ignored.kw", "kannwas 2\n");
    try expectState(.ignored, &s, "ignored.kw");
    try testing.expectError(error.Ignored, s.commitDesign("ignored.kw", "No"));

    // Both branches change the design: the merge stops on a conflict.
    const base = std.mem.trimEnd(u8, try s.run(&.{ "branch", "--show-current" }), "\n");
    _ = try s.run(&.{ "checkout", "--quiet", "-b", "other" });
    try s.write("d.kw", "kannwas 2\nframe theirs\n");
    _ = try s.commitDesign("d.kw", "Theirs");
    _ = try s.run(&.{ "checkout", "--quiet", base });
    try s.write("d.kw", "kannwas 2\nframe ours\n");
    _ = try s.commitDesign("d.kw", "Ours");
    var r = try git(testing.io, testing.allocator, s.root, &.{ "merge", "--quiet", "other" });
    r.deinit(testing.allocator);
    try testing.expectEqual(@as(?u8, 1), r.code);
    try expectState(.conflicted, &s, "d.kw");
    try testing.expectError(error.Conflicted, s.commitDesign("d.kw", "Mine"));

    // Resolved and saved but the merge is unfinished: still refused, since a
    // commit of one file can't conclude a merge.
    try s.write("d.kw", "kannwas 2\nframe both\n");
    _ = try s.run(&.{ "add", "d.kw" });
    try expectState(.conflicted, &s, "d.kw");
    _ = try s.run(&.{ "merge", "--abort" });
    try expectState(.unchanged, &s, "d.kw");
}

test "diagnostics keep git's first line without its prefix" {
    var d: Diagnostics = .{};
    d.set("hint: try this\nfatal: not a git repository\nmore\n");
    try testing.expectEqualStrings("not a git repository", d.message());
    var long: [401]u8 = undefined;
    long[0] = 'a';
    for (0..200) |i| long[1 + 2 * i ..][0..2].* = "é".*;
    d.set(&long);
    try testing.expectEqual(@as(usize, 255), d.message().len);
    try testing.expect(std.unicode.utf8ValidateSlice(d.message()));
}
