//! Tracks a design's saved changes in git and commits them when the user asks.
//!
//! The desktop editor calls these after it opens, saves or commits a design,
//! or when the user starts tracking one. Each call works on the repository
//! the design's folder is in through libgit2, so no `git` command needs to
//! be installed, and waits until it is done. Saved changes pile up in the
//! working tree until the user commits; nothing here stages, commits or
//! pushes on its own. `commit` writes exactly one file to history, the
//! design as it is on disk, and leaves every other path's staged and
//! unstaged work as it was. It runs no hooks and doesn't sign commits.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const c = @import("git2");
const log = @import("log.zig").Scoped(.git);

pub const State = enum {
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
    /// Top folder of the repository (owned), null for outside_repo.
    root: ?[]u8 = null,
    /// Lines added and removed against HEAD (untracked: added = line count).
    added: u32 = 0,
    removed: u32 = 0,

    pub fn deinit(s: *Status, gpa: Allocator) void {
        if (s.root) |r| gpa.free(r);
        s.* = undefined;
    }
};

/// libgit2's words when a call fails, such as "Author identity unknown" or
/// "failed to lock file". Empty on success.
pub const Diagnostics = struct {
    buf: [256]u8 = undefined,
    len: usize = 0,

    pub fn message(d: *const Diagnostics) []const u8 {
        return d.buf[0..d.len];
    }

    /// Keeps the first line that has text, cut to fit at a UTF-8 boundary.
    fn set(d: *Diagnostics, text: []const u8) void {
        d.len = 0;
        var lines = std.mem.splitScalar(u8, text, '\n');
        const line = while (lines.next()) |l| {
            const t = std.mem.trim(u8, l, " \t\r");
            if (t.len > 0) break t;
        } else return;
        var n = @min(line.len, d.buf.len);
        while (n < line.len and n > 0 and line[n] & 0xC0 == 0x80) n -= 1;
        @memcpy(d.buf[0..n], line[0..n]);
        d.len = n;
    }
};

pub const Error = error{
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
    /// libgit2 failed; `Diagnostics` holds its message.
    GitFailed,
} || Allocator.Error || Io.Cancelable;

/// A commit `commit` made. SHA-256 repositories have 64 digit hashes.
pub const Commit = struct {
    hash: [64]u8,
    hash_len: u8,

    pub fn full(cm: *const Commit) []const u8 {
        return cm.hash[0..cm.hash_len];
    }

    /// The first 7 digits, as git shows them.
    pub fn short(cm: *const Commit) []const u8 {
        return cm.hash[0..@min(7, cm.hash_len)];
    }
};

/// Where the design is in git's terms, for `status`, `diff` and `commit`.
pub fn status(io: Io, gpa: Allocator, path: []const u8) Error!Status {
    const timer = Timer.begin(io, "status", path);
    defer timer.end();
    const p = try probe(io, gpa, path, null);
    var r = p.repo orelse return .{ .state = p.state };
    defer r.deinit(gpa);
    var st: Status = .{ .state = p.state };
    if (p.state == .untracked or p.state == .changed) {
        const d = try r.diff();
        defer c.git_diff_free(d);
        var stats: ?*c.git_diff_stats = null;
        try check(c.git_diff_get_stats(&stats, d), "diff", r.dir, null);
        defer c.git_diff_stats_free(stats);
        st.added = @intCast(@min(c.git_diff_stats_insertions(stats), std.math.maxInt(u32)));
        st.removed = @intCast(@min(c.git_diff_stats_deletions(stats), std.math.maxInt(u32)));
    }
    st.root = r.root;
    r.root = &.{};
    return st;
}

/// Unified diff of the saved file against HEAD, owned: the whole file as
/// added lines for an untracked design, empty when unchanged. No color and
/// no external diff tool.
pub fn diff(io: Io, gpa: Allocator, path: []const u8, diag: ?*Diagnostics) Error![]u8 {
    if (diag) |d| d.len = 0;
    const timer = Timer.begin(io, "diff", path);
    defer timer.end();
    const p = try probe(io, gpa, path, diag);
    var r = p.repo orelse return error.NotARepository;
    defer r.deinit(gpa);
    switch (p.state) {
        .outside_repo => unreachable,
        .ignored => return error.Ignored,
        .unchanged => return gpa.alloc(u8, 0),
        .untracked, .changed, .conflicted => {},
    }
    const d = try r.diff();
    defer c.git_diff_free(d);
    var buf = std.mem.zeroes(c.git_buf);
    defer c.git_buf_dispose(&buf);
    try check(c.git_diff_to_buf(&buf, d, c.GIT_DIFF_FORMAT_PATCH), "diff", r.dir, diag);
    return gpa.dupe(u8, buf.ptr[0..buf.size]);
}

/// The explicit "start tracking" action for a design outside any
/// repository: a new repository in the design's folder, as `git init`
/// makes. It never adds or commits anything, and does nothing when the
/// folder is already in a repository.
pub fn startTracking(io: Io, gpa: Allocator, path: []const u8, diag: ?*Diagnostics) Error!void {
    if (diag) |d| d.len = 0;
    const timer = Timer.begin(io, "init", path);
    defer timer.end();
    const at = Location.of(path);
    const dir = try gpa.dupeSentinel(u8, at.dir, 0);
    defer gpa.free(dir);
    if (try openHandle(dir, diag)) |h| return c.git_repository_free(h);
    var h: ?*c.git_repository = null;
    try check(c.git_repository_init(&h, dir.ptr, 0), "init", at.dir, diag);
    c.git_repository_free(h);
}

/// The name git signs commits with for the design at `path`, or in the
/// current folder for a design not saved yet: `user.name` (owned). null when
/// git's configuration sets no name.
pub fn userName(io: Io, gpa: Allocator, path: ?[]const u8) Error!?[]u8 {
    _ = io;
    const dir = try gpa.dupeSentinel(u8, if (path) |p| Location.of(p).dir else ".", 0);
    defer gpa.free(dir);
    var cfg: ?*c.git_config = null;
    const opened = if (openHandle(dir, null) catch null) |h| blk: {
        defer c.git_repository_free(h);
        break :blk c.git_repository_config(&cfg, h);
    } else c.git_config_open_default(&cfg);
    if (opened < 0) return null;
    defer c.git_config_free(cfg);
    var buf = std.mem.zeroes(c.git_buf);
    defer c.git_buf_dispose(&buf);
    if (c.git_config_get_string_buf(&buf, cfg, "user.name") < 0) return null;
    const name = std.mem.trim(u8, buf.ptr[0..buf.size], " \t\r\n");
    if (name.len == 0) return null;
    return try gpa.dupe(u8, name);
}

/// Commits exactly this design as it is on disk, with `message`, to the
/// local repository. Every other path's index entry and file stay as they
/// were: other staged files stay staged and are not part of the commit.
/// Bytes the user staged for the design outside the app give way to the
/// file on disk. Works for an untracked design and in a repository with no
/// commits yet. Runs no hooks, doesn't sign and never pushes.
pub fn commit(io: Io, gpa: Allocator, path: []const u8, message: []const u8, diag: ?*Diagnostics) Error!Commit {
    if (diag) |d| d.len = 0;
    const msg = std.mem.trim(u8, message, " \t\r\n");
    if (msg.len == 0) return error.EmptyMessage;
    const timer = Timer.begin(io, "commit", path);
    defer timer.end();
    const p = try probe(io, gpa, path, diag);
    var r = p.repo orelse return error.NotARepository;
    defer r.deinit(gpa);
    switch (p.state) {
        .outside_repo => unreachable,
        .ignored => return error.Ignored,
        .conflicted => return error.Conflicted,
        .unchanged => return error.NothingToCommit,
        .untracked, .changed => {},
    }

    // The message as `git commit -m` keeps it: no trailing spaces or
    // blank lines around it.
    const msg_z = try gpa.dupeSentinel(u8, msg, 0);
    defer gpa.free(msg_z);
    var clean = std.mem.zeroes(c.git_buf);
    defer c.git_buf_dispose(&clean);
    try check(c.git_message_prettify(&clean, msg_z.ptr, 0, '#'), "commit", r.dir, diag);

    var author: ?*c.git_signature = null;
    var committer: ?*c.git_signature = null;
    const signed = c.git_signature_default_from_env(&author, &committer, r.handle);
    if (signed == c.GIT_ENOTFOUND) return failWith("Author identity unknown: set user.name and user.email", "commit", r.dir, diag);
    try check(signed, "commit", r.dir, diag);
    defer c.git_signature_free(author);
    defer c.git_signature_free(committer);

    // Stage the file from disk in memory only: the index is written once
    // the commit exists, so a failure leaves it as it was.
    var index: ?*c.git_index = null;
    try check(c.git_repository_index(&index, r.handle), "commit", r.dir, diag);
    defer c.git_index_free(index);
    try check(c.git_index_add_bypath(index, r.rel.ptr), "commit", r.dir, diag);
    const entry = c.git_index_get_bypath(index, r.rel.ptr, 0) orelse
        return failWith("the design is missing from the index", "commit", r.dir, diag);

    // HEAD's tree with only the design replaced, not the index's tree.
    const parent = try r.headCommit(diag);
    defer if (parent) |pc| c.git_commit_free(pc);
    var base: ?*c.git_tree = null;
    if (parent) |pc| try check(c.git_commit_tree(&base, pc), "commit", r.dir, diag);
    defer if (base) |b| c.git_tree_free(b);
    const update: c.git_tree_update = .{
        .action = c.GIT_TREE_UPDATE_UPSERT,
        .id = entry.*.id,
        .filemode = entry.*.mode,
        .path = r.rel.ptr,
    };
    var tree_id: c.git_oid = undefined;
    try check(c.git_tree_create_updated(&tree_id, r.handle, base, 1, &update), "commit", r.dir, diag);
    var tree: ?*c.git_tree = null;
    try check(c.git_tree_lookup(&tree, r.handle, &tree_id), "commit", r.dir, diag);
    defer c.git_tree_free(tree);

    var parents = [1]?*const c.git_commit{parent};
    var id: c.git_oid = undefined;
    try check(c.git_commit_create(&id, r.handle, "HEAD", author, committer, null, clean.ptr, tree, @intFromBool(parent != null), &parents), "commit", r.dir, diag);
    // The design's index entry now matches the commit, as after `git
    // commit --only`. The commit stands even when this fails.
    check(c.git_index_write(index), "commit", r.dir, null) catch {};

    var hex: [65]u8 = @splat(0);
    _ = c.git_oid_tostr(&hex, hex.len, &id);
    const hash = std.mem.sliceTo(&hex, 0);
    var cm: Commit = .{ .hash = undefined, .hash_len = @intCast(hash.len) };
    @memcpy(cm.hash[0..hash.len], hash);
    return cm;
}

/// The design's folder, where the repository is looked up, and its file
/// name there.
const Location = struct {
    dir: []const u8,
    name: []const u8,

    fn of(path: []const u8) Location {
        return .{ .dir = Io.Dir.path.dirname(path) orelse ".", .name = Io.Dir.path.basename(path) };
    }
};

/// Logs how long an operation took, for --verbose.
const Timer = struct {
    io: Io,
    op: []const u8,
    path: []const u8,
    start: Io.Timestamp,

    fn begin(io: Io, op: []const u8, path: []const u8) Timer {
        return .{ .io = io, .op = op, .path = path, .start = .now(io, .awake) };
    }

    fn end(t: *const Timer) void {
        log.debug("git {s} of {s} took {d} ms", .{ t.op, t.path, t.start.untilNow(t.io, .awake).toMilliseconds() });
    }
};

/// Returns error.GitFailed when a libgit2 call failed, with its message
/// logged and reported to `diag`.
fn check(rc: c_int, op: []const u8, dir: []const u8, diag: ?*Diagnostics) Error!void {
    if (rc >= 0) return;
    const e = c.git_error_last();
    const msg: []const u8 = if (e != null and e.*.message != null) std.mem.span(e.*.message) else "";
    return failWith(msg, op, dir, diag);
}

/// Logs the failure as an error, reports `msg` to `diag` and returns
/// error.GitFailed. The log names the operation and folder but nothing
/// else, such as a commit message.
fn failWith(msg: []const u8, op: []const u8, dir: []const u8, diag: ?*Diagnostics) Error {
    var d: Diagnostics = .{};
    d.set(msg);
    log.err("git {s} failed in {s}: {s}", .{ op, dir, if (d.len > 0) d.message() else "libgit2 gave no message" });
    if (diag) |out| out.* = d;
    return error.GitFailed;
}

/// The repository `dir` is in, null when it is in none.
fn openHandle(dir: [:0]const u8, diag: ?*Diagnostics) Error!?*c.git_repository {
    // Sets libgit2 up on first use. It stays set up: each later call only
    // counts up.
    if (c.git_libgit2_init() < 0) try check(-1, "init", dir, diag);
    var h: ?*c.git_repository = null;
    const rc = c.git_repository_open_ext(&h, dir.ptr, 0, null);
    if (rc == c.GIT_ENOTFOUND) return null;
    try check(rc, "open", dir, diag);
    return h;
}

/// An open repository with a design in its working tree.
const Repo = struct {
    handle: *c.git_repository,
    /// Top folder of the working tree, without a trailing slash (owned).
    root: []u8,
    /// The design's path from the top folder, with / between folders
    /// (owned). libgit2 reads it as a literal path rather than a pattern.
    rel: [:0]u8,
    /// The design's folder, for logs (borrowed).
    dir: []const u8,

    fn deinit(r: *Repo, gpa: Allocator) void {
        c.git_repository_free(r.handle);
        gpa.free(r.root);
        gpa.free(r.rel);
    }

    /// HEAD's commit, null on a branch with no commits yet.
    fn headCommit(r: *const Repo, diag: ?*Diagnostics) Error!?*c.git_commit {
        var obj: ?*c.git_object = null;
        const rc = c.git_revparse_single(&obj, r.handle, "HEAD^{commit}");
        if (rc == c.GIT_ENOTFOUND or rc == c.GIT_EUNBORNBRANCH) return null;
        try check(rc, "rev-parse", r.dir, diag);
        return @ptrCast(obj);
    }

    /// The design on disk against HEAD's tree, the empty tree without
    /// commits, as `git diff HEAD` compares them. Includes an untracked
    /// design's content.
    fn diff(r: *const Repo) Error!*c.git_diff {
        const head = try r.headCommit(null);
        defer if (head) |h| c.git_commit_free(h);
        var tree: ?*c.git_tree = null;
        if (head) |h| try check(c.git_commit_tree(&tree, h), "diff", r.dir, null);
        defer if (tree) |t| c.git_tree_free(t);
        var opts: c.git_diff_options = undefined;
        try check(c.git_diff_options_init(&opts, c.GIT_DIFF_OPTIONS_VERSION), "diff", r.dir, null);
        opts.flags = c.GIT_DIFF_DISABLE_PATHSPEC_MATCH | c.GIT_DIFF_INCLUDE_UNTRACKED |
            c.GIT_DIFF_RECURSE_UNTRACKED_DIRS | c.GIT_DIFF_SHOW_UNTRACKED_CONTENT;
        var paths = [1][*c]u8{r.rel.ptr};
        opts.pathspec = .{ .strings = &paths, .count = 1 };
        var d: ?*c.git_diff = null;
        try check(c.git_diff_tree_to_workdir(&d, r.handle, tree, &opts), "diff", r.dir, null);
        return d.?;
    }
};

const Probe = struct {
    state: State,
    /// null outside any repository.
    repo: ?Repo = null,
};

/// The design's state without line counts, with its repository open.
fn probe(io: Io, gpa: Allocator, path: []const u8, diag: ?*Diagnostics) Error!Probe {
    const at = Location.of(path);
    const dir = try gpa.dupeSentinel(u8, at.dir, 0);
    defer gpa.free(dir);
    const h = try openHandle(dir, diag) orelse return .{ .state = .outside_repo };
    errdefer c.git_repository_free(h);

    const workdir = c.git_repository_workdir(h);
    if (workdir == null) return failWith("the repository has no working tree", "open", at.dir, diag);
    const root = try gpa.dupe(u8, trimSlash(std.mem.span(workdir)));
    errdefer gpa.free(root);

    // libgit2 names files from the top folder, which it resolved, so
    // resolve the design's folder too.
    const real = Io.Dir.cwd().realPathFileAlloc(io, at.dir, gpa) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Canceled,
        else => failWith(@errorName(e), "open", at.dir, diag),
    };
    defer gpa.free(real);
    if (Io.Dir.path.sep != '/') std.mem.replaceScalar(u8, real, Io.Dir.path.sep, '/');
    const inside = std.mem.startsWith(u8, real, root) and (real.len == root.len or real[root.len] == '/');
    if (!inside) return failWith("the design is outside the repository's working tree", "open", at.dir, diag);
    const sub = std.mem.trimStart(u8, real[root.len..], "/");
    const rel = if (sub.len == 0)
        try gpa.dupeSentinel(u8, at.name, 0)
    else
        try std.mem.concatWithSentinel(gpa, u8, &.{ sub, "/", at.name }, 0);
    errdefer gpa.free(rel);

    var r: Repo = .{ .handle = h, .root = root, .rel = rel, .dir = at.dir };
    var flags: c_uint = 0;
    const rc = c.git_status_file(&flags, h, rel.ptr);
    // Neither on disk nor in the index or HEAD: nothing to commit.
    if (rc == c.GIT_ENOTFOUND) return .{ .state = .unchanged, .repo = r };
    try check(rc, "status", at.dir, diag);

    const busy = switch (c.git_repository_state(h)) {
        c.GIT_REPOSITORY_STATE_NONE, c.GIT_REPOSITORY_STATE_BISECT => false,
        else => true,
    };
    const state: State = if (busy or has(flags, c.GIT_STATUS_CONFLICTED))
        .conflicted
    else if (has(flags, c.GIT_STATUS_IGNORED))
        .ignored
    else if (has(flags, c.GIT_STATUS_WT_NEW) or has(flags, c.GIT_STATUS_INDEX_NEW))
        .untracked
    else if (try differsFromHead(&r))
        .changed
    else
        .unchanged;
    return .{ .state = state, .repo = r };
}

fn has(flags: c_uint, flag: anytype) bool {
    return flags & @as(c_uint, @intCast(flag)) != 0;
}

/// Compares the file on disk with HEAD, skipping the index: a design staged
/// outside the app and saved back to HEAD's bytes is unchanged.
fn differsFromHead(r: *const Repo) Error!bool {
    const d = try r.diff();
    defer c.git_diff_free(d);
    return c.git_diff_num_deltas(d) > 0;
}

fn trimSlash(p: []const u8) []const u8 {
    return if (p.len > 1) std.mem.trimEnd(u8, p, "/") else p;
}

// Tests work in disposable repositories under /tmp, outside any
// repository, so `outside_repo` holds there. They set up and check the
// repositories with the git command, so real git reads what libgit2
// wrote, and skip without it.

const testing = std.testing;
const logs = @import("log.zig");

const Scratch = struct {
    arena: std.heap.ArenaAllocator,
    root: []const u8,

    fn init() !Scratch {
        if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
        var s: Scratch = .{ .arena = .init(testing.allocator), .root = undefined };
        errdefer s.arena.deinit();
        var bytes: [8]u8 = undefined;
        testing.io.random(&bytes);
        s.root = try s.arena.allocator().print("/tmp/kann-was-git-{s}", .{&std.fmt.bytesToHex(bytes, .lower)});
        try Io.Dir.cwd().createDirPath(testing.io, s.root);
        _ = s.exec(&.{"--version"}) catch |e| {
            Io.Dir.cwd().deleteTree(testing.io, s.root) catch {};
            return if (e == error.FileNotFound) error.SkipZigTest else e;
        };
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

    /// Runs the git command in the scratch folder: its stdout and stderr
    /// (in the arena) and exit code.
    fn exec(s: *Scratch, args: []const []const u8) !struct { out: []const u8, err: []const u8, code: ?u8 } {
        const prefix = [_][]const u8{ "git", "--no-pager", "-C", s.root };
        var argv: [prefix.len + 12][]const u8 = undefined;
        @memcpy(argv[0..prefix.len], &prefix);
        @memcpy(argv[prefix.len..][0..args.len], args);
        const r = try std.process.run(s.arena.allocator(), testing.io, .{ .argv = argv[0 .. prefix.len + args.len] });
        return .{ .out = r.stdout, .err = r.stderr, .code = switch (r.term) {
            .exited => |code| code,
            else => null,
        } };
    }

    /// Runs git in the scratch folder, expects success and returns stdout.
    fn run(s: *Scratch, args: []const []const u8) ![]const u8 {
        const r = try s.exec(args);
        if (r.code != 0) {
            std.debug.print("git {s} failed: {s}\n", .{ args[0], r.err });
            return error.TestUnexpectedResult;
        }
        return r.out;
    }

    /// A repository with an identity of its own, for commits made with
    /// git and with libgit2. Its git commands sign nothing and run no hooks
    /// from the machine's global config.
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

test "a failed commit reports libgit2's message and leaves the index as it was" {
    var s = try Scratch.init();
    defer s.deinit();
    try s.initRepo();
    try s.write("other.txt", "staged\n");
    _ = try s.run(&.{ "add", "other.txt" });
    try s.write("d.kw", "kannwas 2\n");
    const before = try s.run(&.{ "ls-files", "--stage" });

    // Another git holds the branch, so the commit can't move it.
    const branch = std.mem.trimEnd(u8, try s.run(&.{ "symbolic-ref", "HEAD" }), "\n");
    const lock = try s.arena.allocator().print(".git/{s}.lock", .{branch});
    try s.write(lock, "");

    var d: Diagnostics = .{};
    _ = logs.captured();
    try testing.expectError(error.GitFailed, commit(testing.io, testing.allocator, s.path("d.kw"), "Secret plan", &d));
    try testing.expect(std.mem.find(u8, d.message(), "lock") != null);
    // The error log says which operation failed where, in libgit2's words,
    // and leaves the commit message out.
    const logged = logs.captured();
    const want = try s.arena.allocator().print("error(git): git commit failed in {s}: {s}\n", .{ s.root, d.message() });
    try testing.expectEqualStrings(want, logged);
    try testing.expectEqualStrings(before, try s.run(&.{ "ls-files", "--stage" }));
    try expectState(.untracked, &s, "d.kw");

    try Io.Dir.cwd().deleteFile(testing.io, s.path(lock));
    _ = try s.commitDesign("d.kw", "First");
    try testing.expectEqualStrings("A  other.txt\n", try s.run(&.{ "status", "--porcelain", "--untracked-files=no" }));
}

test "commits run no hooks and aren't signed, whatever git's configuration asks" {
    var s = try Scratch.init();
    defer s.deinit();
    try s.initRepo();
    try s.write("hooks/pre-commit", "#!/bin/sh\nexit 1\n");
    _ = try s.run(&.{ "config", "core.hooksPath", s.path("hooks") });
    _ = try s.run(&.{ "config", "commit.gpgsign", "true" });
    try s.write("d.kw", "kannwas 2\n");
    _ = try s.commitDesign("d.kw", "First");
    const raw = try s.run(&.{ "cat-file", "commit", "HEAD" });
    try testing.expect(std.mem.find(u8, raw, "gpgsig") == null);
    try testing.expect(std.mem.endsWith(u8, raw, "\nFirst\n"));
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
    try testing.expectEqual(@as(?u8, 1), (try s.exec(&.{ "merge", "--quiet", "other" })).code);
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

test "diagnostics keep libgit2's first line" {
    var d: Diagnostics = .{};
    d.set("\n  could not find repository\nmore\n");
    try testing.expectEqualStrings("could not find repository", d.message());
    var long: [401]u8 = undefined;
    long[0] = 'a';
    for (0..200) |i| long[1 + 2 * i ..][0..2].* = "é".*;
    d.set(&long);
    try testing.expectEqual(@as(usize, 255), d.message().len);
    try testing.expect(std.unicode.utf8ValidateSlice(d.message()));
}
