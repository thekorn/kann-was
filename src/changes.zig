//! The Changes panel: what the open design changed since its last git
//! commit, and committing it. Saves accumulate in the file, also when it
//! is closed and opened again, until the user commits them here with a
//! message. The panel keeps unsaved edits apart: a commit takes the saved
//! file, never the editor's unsaved state. Nothing is committed or pushed
//! on its own; `git.zig` runs git.
const std = @import("std");
const ui = @import("nanoui").ui;
const theme = @import("theme.zig");
const git = @import("git.zig");
const log = @import("log.zig").Scoped(.git);

const Color = ui.Color;

/// What the user asked for in the panel, which the app runs after the frame.
pub const Request = enum { save, commit, start_tracking };

pub const width: f32 = 360;
/// Diff lines the panel shows; the rest is summed up below them.
const max_diff_lines = 400;

const unsaved_color = theme.tab_text;
const added_fg = Color.hex(0x1A7F37);
const added_bg = Color.hex(0xE6FFEC);
const removed_fg = Color.hex(0xCF222E);
const removed_bg = Color.hex(0xFFEBE9);

pub const Changes = struct {
    /// The saved file's git status; null for a design that was never saved.
    status: ?git.Status = null,
    /// The saved changes since the last commit as a unified diff (owned).
    diff: []u8 = &.{},
    message: ui.TextBuffer = .{},
    /// The outcome of the last commit or failure, shown under the message.
    note_buf: [320]u8 = undefined,
    note_len: usize = 0,
    note_failed: bool = false,

    pub fn deinit(ch: *Changes, gpa: std.mem.Allocator) void {
        ch.clear(gpa);
        ch.message.deinit();
    }

    fn clear(ch: *Changes, gpa: std.mem.Allocator) void {
        if (ch.status) |*st| st.deinit(gpa);
        ch.status = null;
        gpa.free(ch.diff);
        ch.diff = &.{};
        ch.note_len = 0;
    }

    /// Reads git's view of the design saved at `path` again: after it was
    /// opened, saved or committed, and when the panel opens. Null for an
    /// unsaved design. Runs git, so not every frame.
    pub fn refresh(ch: *Changes, io: std.Io, gpa: std.mem.Allocator, path: ?[]const u8) void {
        ch.clear(gpa);
        const p = path orelse return;
        ch.status = git.status(io, gpa, p) catch |e| return ch.fail("Couldn't read the git status", e, null);
        const st = ch.status.?;
        log.debug("{s} is {t} in git: +{d} −{d} lines", .{ std.Io.Dir.path.basename(p), st.state, st.added, st.removed });
        if (!ch.pending()) return;
        var diag: git.Diagnostics = .{};
        ch.diff = git.diff(io, gpa, p, &diag) catch |e| return ch.fail("Couldn't read the changes", e, &diag);
    }

    /// The saved design differs from its last commit, or was never
    /// committed, in a repository.
    pub fn pending(ch: *const Changes) bool {
        const st = ch.status orelse return false;
        return st.state == .changed or st.state == .untracked;
    }

    pub fn note(ch: *Changes, failed: bool, comptime fmt: []const u8, args: anytype) void {
        ch.note_len = if (std.mem.print(&ch.note_buf, fmt, args)) |m| m.len else |_| ch.note_buf.len;
        ch.note_failed = failed;
    }

    /// Notes why a git call failed, in git's words where it gave some.
    pub fn fail(ch: *Changes, what: []const u8, err: anyerror, diag: ?*const git.Diagnostics) void {
        const why: []const u8 = switch (err) {
            error.GitNotFound => "git isn't installed",
            error.NotARepository => "the folder isn't in a git repository",
            error.Ignored => ".gitignore excludes this design",
            error.Conflicted => "resolve the merge in git first",
            error.EmptyMessage => "write a message first",
            error.NothingToCommit => "the saved design matches the last commit",
            error.OutOfMemory => "out of memory",
            // `status` takes no Diagnostics, so its failures have no words.
            error.GitFailed => if (diag != null and diag.?.message().len > 0) diag.?.message() else "git failed",
            else => @errorName(err),
        };
        ch.note(true, "{s}: {s}", .{ what, why });
        // git.zig logged GitFailed with the command already, and the rest
        // of these are the user's to fix, so only verbose shows them.
        switch (err) {
            error.GitFailed, error.NotARepository, error.Ignored, error.Conflicted, error.EmptyMessage, error.NothingToCommit => log.info("{s}: {s}", .{ what, why }),
            else => log.err("{s}: {s}", .{ what, why }),
        }
    }

    /// The commit message, trimmed.
    pub fn messageText(ch: *Changes) []const u8 {
        return std.mem.trim(u8, ch.message.text(), " \t\r\n");
    }

    /// The panel's content. `dirty`: the editor has unsaved edits.
    pub fn panel(ch: *Changes, c: *ui.Context, dirty: bool) ?Request {
        var req: ?Request = null;
        const head = ui.div(c).row().wFull().itemsCenter().gap(8);
        ui.text(c, "Changes", .{ .size = 14, .weight = .semibold, .color = theme.text });
        ui.spacer(c);
        if (ch.status) |st| if (st.root) |root|
            ui.text(c, std.Io.Dir.path.basename(root), .{ .size = 12, .color = theme.muted, .truncate = .ellipsis });
        head.end();

        if (dirty) {
            if (row(c, "unsaved", unsaved_color, "Unsaved edits", "Only saved edits can be committed.", "Save")) req = .save;
        }

        const st = ch.status orelse {
            if (ch.note_len == 0) paragraph(c, "Save this design to track its changes in git.", theme.muted);
            ch.noteView(c);
            return req;
        };
        switch (st.state) {
            .no_git => paragraph(c, "git isn't installed, so kann-was can't track this design.", theme.muted),
            .outside_repo => {
                paragraph(c, "This design's folder isn't in a git repository.", theme.text);
                paragraph(c, "Start tracking creates a repository there. Nothing is added or committed until you commit.", theme.muted);
                if (button(c, "Start tracking", true)) req = .start_tracking;
            },
            .ignored => paragraph(c, ".gitignore excludes this design, so it can't be committed.", theme.muted),
            .conflicted => paragraph(c, "Resolve the merge in git first. Committing waits until git has no merge, rebase or cherry-pick in progress.", theme.muted),
            .unchanged => _ = row(c, "committed", added_fg, "Everything saved is committed", if (dirty) "Your unsaved edits are not." else "Edits you save show up here.", null),
            .changed, .untracked => {
                const detail = if (st.state == .untracked)
                    c.print("Never committed: {d} lines", .{st.added})
                else
                    c.print("+{d} −{d} lines since the last commit", .{ st.added, st.removed });
                _ = row(c, "saved", theme.accent, "Saved, not committed", detail, null);
                diffView(c, ch.diff);
                if (ch.commitForm(c, dirty)) req = .commit;
            },
        }
        ch.noteView(c);
        return req;
    }

    /// The message field and Commit. Returns whether the user commits.
    fn commitForm(ch: *Changes, c: *ui.Context, dirty: bool) bool {
        const field = ui.div(c).row().wFull().h(34).px(10).itemsCenter().rounded(8).bg(theme.input_bg);
        const r = ui.textField(c, &ch.message, .{ .width = .fill, .size = theme.font_size, .bare = true, .placeholder = "Describe the change", .label = "Commit message" });
        if (r.focused) _ = field.border(theme.accent);
        field.end();
        const ready = !dirty and ch.messageText().len > 0;
        const line = ui.div(c).row().wFull().itemsCenter().gap(8);
        ui.text(c, if (dirty) "Save first to commit." else "Commits only this design, locally.", .{ .size = 12, .color = theme.muted, .wrap = true });
        ui.spacer(c);
        const clicked = button(c, "Commit", ready);
        line.end();
        return ready and (clicked or r.submitted);
    }

    fn noteView(ch: *Changes, c: *ui.Context) void {
        if (ch.note_len == 0) return;
        paragraph(c, ch.note_buf[0..ch.note_len], if (ch.note_failed) removed_fg else added_fg);
    }
};

/// A status line: a colored dot, a title and a detail, with an optional
/// button. Returns whether the button was clicked.
fn row(c: *ui.Context, key: []const u8, color: Color, title: []const u8, detail: []const u8, action: ?[]const u8) bool {
    ui.key(c, key);
    const r = ui.div(c).row().wFull().p(10).gap(10).itemsCenter().rounded(10).bg(theme.input_bg);
    defer r.end();
    ui.div(c).size(8, 8).rounded(4).bg(color).end();
    const text = ui.div(c).column().grow().gap(2);
    ui.text(c, title, .{ .size = theme.font_size, .weight = .medium, .color = theme.text });
    ui.text(c, detail, .{ .size = 12, .color = theme.muted, .wrap = true });
    text.end();
    return if (action) |a| button(c, a, true) else false;
}

fn paragraph(c: *ui.Context, text: []const u8, color: Color) void {
    const p = ui.div(c).wFull();
    ui.text(c, text, .{ .size = theme.font_size, .color = color, .wrap = true });
    p.end();
}

fn button(c: *ui.Context, label: []const u8, enabled: bool) bool {
    ui.key(c, label);
    const b = ui.div(c).row().h(30).px(12).rounded(8).center();
    if (enabled) _ = b.bg(theme.text).hover(Color.hex(0x293847)) else _ = b.bg(theme.input_bg);
    ui.text(c, label, .{ .size = 13, .weight = .medium, .color = if (enabled) .white else theme.muted.alpha(0.6) });
    const clicked = b.clicked();
    b.end();
    return enabled and clicked;
}

/// The hunks of the diff, colored by line, without git's file headers.
fn diffView(c: *ui.Context, diff: []const u8) void {
    if (diff.len == 0) return;
    ui.scroll(c, .{ .width = .fill, .max_height = 320, .padding = .xy(0, 4), .scrollbar = .{ .overlay = theme.muted } });
    defer ui.end(c);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, diff, "\n"), '\n');
    var in_hunk = false;
    var shown: usize = 0;
    var rest: usize = 0;
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "@@")) in_hunk = true;
        if (!in_hunk or std.mem.startsWith(u8, line, "\\")) continue;
        if (shown == max_diff_lines) {
            rest += 1;
            continue;
        }
        shown += 1;
        const fg, const bg = switch (if (line.len > 0) line[0] else ' ') {
            '+' => .{ added_fg, added_bg },
            '-' => .{ removed_fg, removed_bg },
            '@' => .{ theme.muted, theme.input_bg },
            else => .{ theme.text, Color.white },
        };
        const l = ui.div(c).wFull().px(6).bg(bg);
        ui.text(c, if (line.len > 0) line else " ", .{ .size = 11, .mono = true, .color = fg, .truncate = .ellipsis });
        l.end();
    }
    if (rest > 0) ui.textf(c, .{ .size = 11, .color = theme.muted }, "… {d} more lines", .{rest});
}
