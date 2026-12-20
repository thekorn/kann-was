//! The AI chat: describe a change to the design in words, and kann-was asks
//! OpenAI for it and applies the answer to the canvas as one undo step.
//! Questions about the selection or the design get an answer and change
//! nothing.
//!
//! Nothing leaves the editor until the user sends a message. Then
//! `ai_edit.context` describes the selection and the design as they are at
//! that moment, and `openai.zig` sends it with the message and the earlier
//! turns about this design, off the UI thread. The chat polls the call
//! every frame while it runs, so the window stays responsive. A reply is
//! applied only when nothing changed in between: an edit, an undo, another
//! design or Stop makes it stale, and it is dropped and said so.
//!
//! The log gets the request's shape (turns, selected layers, outcome),
//! never the message, the reply, the design or the key.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const theme = @import("theme.zig");
const document = @import("document.zig");
const openai = @import("openai.zig");
const ai_edit = @import("ai_edit.zig");
const mcp_tool = @import("mcp_tool.zig");
const App = @import("app.zig").App;
const log = @import("log.zig").Scoped(.ai);

const Color = ui.Color;
const Id = document.Id;

pub const width: f32 = 440;
/// Earlier turns sent with a request, newest last.
const max_history = 12;

const applied_fg = Color.hex(0x1A7F37);
const failed_fg = Color.hex(0xCF222E);
const stale_fg = theme.tab_text;

pub const Turn = struct {
    /// What the user wrote (owned).
    request: []u8,
    /// What the request was about when it was sent, such as "Sun" or
    /// "the whole design" (owned).
    scope: []u8,
    state: State = .running,
    /// The model's answer, or why nothing was applied (owned).
    reply: []u8 = &.{},
    /// `doc.revision` right after the reply was applied: Undo is offered
    /// while the design is still there.
    revision_after: u64 = 0,
    /// `App.design` when it was sent: only turns about the open design are
    /// sent as history.
    design: u64,

    pub const State = enum { running, applied, answered, failed, stale, stopped };

    fn deinit(t: *Turn, gpa: std.mem.Allocator) void {
        gpa.free(t.request);
        gpa.free(t.scope);
        gpa.free(t.reply);
    }
};

pub const Chat = struct {
    open: bool = false,
    input: ui.TextBuffer = .{},
    turns: std.ArrayList(Turn) = .empty,
    /// The connection to OpenAI, or to the mock replies; null when main
    /// set none up (tests without AI).
    client: ?*openai.Client = null,
    /// The request on its way, for the last turn.
    call: ?*openai.Call = null,
    /// What the running request was asked against.
    base_revision: u64 = 0,
    base_design: u64 = 0,
    /// The layers it was about (owned), for the progress badge on the canvas.
    targets: []Id = &.{},
    started: f64 = 0,

    pub fn deinit(ch: *Chat, gpa: std.mem.Allocator) void {
        if (ch.call) |call| call.deinit();
        ch.call = null;
        for (ch.turns.items) |*t| t.deinit(gpa);
        ch.turns.deinit(gpa);
        gpa.free(ch.targets);
        ch.input.deinit();
    }

    pub fn running(ch: *const Chat) bool {
        return ch.call != null;
    }

    pub fn available(ch: *const Chat) bool {
        const client = ch.client orelse return false;
        return client.mode() != .missing_key;
    }

    pub fn toggle(ch: *Chat) void {
        ch.open = !ch.open;
        if (ch.open) ch.input.focus();
    }

    /// Opens the chat with the composer focused.
    pub fn show(ch: *Chat) void {
        ch.open = true;
        ch.input.focus();
    }

    fn last(ch: *Chat) *Turn {
        return &ch.turns.items[ch.turns.items.len - 1];
    }

    fn finish(ch: *Chat, gpa: std.mem.Allocator, state: Turn.State, comptime fmt: []const u8, args: anytype) void {
        if (ch.call) |call| call.deinit();
        ch.call = null;
        gpa.free(ch.targets);
        ch.targets = &.{};
        const t = ch.last();
        t.state = state;
        gpa.free(t.reply);
        t.reply = gpa.print(fmt, args) catch &.{};
    }

    /// Stops the running request; whatever it would have answered is
    /// dropped. `why` finishes "Stopped" in the chat.
    pub fn stop(ch: *Chat, gpa: std.mem.Allocator, why: []const u8) void {
        if (ch.call == null) return;
        ch.finish(gpa, .stopped, "Stopped{s}. Nothing was changed.", .{why});
        log.info("AI request stopped", .{});
    }

    // ---- requests ---------------------------------------------------------

    /// Sends what the user wrote, with the selection and design as they are
    /// now. Called from the view, once per submission.
    fn submit(ch: *Chat, app: *App, c: *ui.Context) void {
        const gpa = app.gpa;
        const text = std.mem.trim(u8, ch.input.text(), " \t\r\n");
        if (text.len == 0 or ch.running()) return;
        const client = ch.client orelse return;
        if (client.mode() == .missing_key) return;

        app.settleForAgent();
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var live = liveOf(app);
        const ctx = ai_edit.context(&live, arena) catch return app.setStatus("Couldn't ask: out of memory", .{});

        var messages: std.ArrayList(openai.Message) = .empty;
        const first = firstHistoryTurn(ch.turns.items, app.design);
        for (ch.turns.items[first..]) |t| if (t.design == app.design and (t.state == .applied or t.state == .answered)) {
            messages.append(arena, .{ .role = .user, .text = t.request }) catch return;
            messages.append(arena, .{ .role = .assistant, .text = t.reply }) catch return;
        };
        const history = messages.items.len / 2;
        const newest = std.mem.concat(arena, u8, &.{ ctx, "\n\n", text }) catch return;
        messages.append(arena, .{ .role = .user, .text = newest }) catch return;

        const call = client.start(.{
            .instructions = ai_edit.instructions,
            .messages = messages.items,
            .schema_name = ai_edit.schema_name,
            .schema = ai_edit.schema,
        }) catch |e| {
            log.err("AI request couldn't start: {t}", .{e});
            return app.setStatus("Couldn't send the request: {t}", .{e});
        };

        const turn: Turn = .{
            .request = gpa.dupe(u8, text) catch {
                call.deinit();
                return;
            },
            .scope = scopeLabel(gpa, &app.doc) catch {
                call.deinit();
                return;
            },
            .design = app.design,
        };
        ch.turns.append(gpa, turn) catch {
            var t = turn;
            t.deinit(gpa);
            call.deinit();
            return;
        };
        gpa.free(ch.targets);
        ch.targets = gpa.dupe(Id, app.doc.selection.items) catch &.{};
        ch.call = call;
        ch.base_revision = app.doc.revision;
        ch.base_design = app.design;
        ch.started = c.time;
        ch.input.clear();
        log.info("AI request sent with {d} earlier turns and {d} selected layers", .{ history, ch.targets.len });
    }

    /// Takes the reply when it has come, and applies it if the design is
    /// still the one it was asked about. Waits while the user is in the
    /// middle of a gesture or a dialog.
    pub fn poll(ch: *Chat, app: *App) void {
        const call = ch.call orelse return;
        if (app.pressing or app.modal or app.pending != null) return;
        const reply = call.poll() orelse return;
        const gpa = app.gpa;
        switch (reply) {
            .failure => |f| {
                if (f == .cancelled) return ch.stop(gpa, "");
                log.err("AI request failed: {t}", .{f});
                ch.finish(gpa, .failed, "{s}", .{f.message()});
            },
            .refusal => |why| {
                log.info("AI request refused", .{});
                ch.finish(gpa, .failed, "OpenAI declined: {s}", .{why});
            },
            .output => |output| {
                if (app.design != ch.base_design) {
                    log.info("AI reply dropped: another design is open", .{});
                    return ch.finish(gpa, .stale, "Not applied: another design is open now.", .{});
                }
                app.settleForAgent();
                var arena_state: std.heap.ArenaAllocator = .init(gpa);
                defer arena_state.deinit();
                var live = liveOf(app);
                const before = app.doc.revision;
                const outcome = ai_edit.apply(&live, arena_state.allocator(), ch.base_revision, output) catch
                    return ch.finish(gpa, .failed, "Couldn't apply the reply: out of memory.", .{});
                switch (outcome) {
                    .applied => |a| {
                        const edited = app.doc.revision != before;
                        ch.finish(gpa, if (edited) .applied else .answered, "{s}", .{a.message});
                        ch.last().revision_after = app.doc.revision;
                        log.info("AI reply applied: {d} operations, {s}", .{ a.changes, if (edited) "one undo step" else "no change" });
                        if (edited) app.setStatus("AI edit applied. Undo takes it back in one step.", .{});
                    },
                    .stale => |why| {
                        log.info("AI reply dropped: the design changed", .{});
                        ch.finish(gpa, .stale, "{s}", .{why});
                    },
                    .rejected => |why| {
                        log.info("AI reply rejected", .{});
                        ch.finish(gpa, .failed, "{s}", .{why});
                    },
                }
            },
        }
    }

    // ---- view -------------------------------------------------------------

    /// The chat panel, `area` the room between the open side panels.
    pub fn panel(ch: *Chat, app: *App, c: *ui.Context, area: ui.Rect) void {
        if (ch.running()) c.frameIn(0.1);
        if (!ch.open) return;
        const w = @min(width, area.w - 2 * theme.margin);
        if (w < 240) return;
        // Sized to its content, up to the room between the toolbars, and
        // standing on the bottom bar.
        const top = theme.toolbar_height + 2 * theme.margin;
        const room = c.size.h - 2 * top;
        if (room < 200) return;
        const x = area.x + (area.w - w) / 2;
        ui.key(c, "ai-chat");
        const column = ui.div(c).fixed().offset(x, top).w(w).h(room).layer(45).column().justifyEnd();
        defer column.end();
        const box = ui.div(c).occlude().rounded(16).bg(theme.panel_bg).border(theme.border).borderW(1)
            .shadows(&theme.shadows).column().wFull().maxH(room).p(12).gap(10);
        defer box.end();

        ch.header(app, c);
        ch.transcript(app, c, room - 190);
        ch.composer(app, c);
    }

    fn header(ch: *Chat, app: *App, c: *ui.Context) void {
        _ = app;
        const head = ui.div(c).row().wFull().itemsCenter().gap(8);
        defer head.end();
        _ = ui.svg(c, .{ .key = "ai", .bytes = icons.sparkle, .size = 18, .color = theme.accent });
        ui.text(c, "AI edits", .{ .size = 14, .weight = .semibold, .color = theme.text });
        if (ch.client) |client| switch (client.mode()) {
            .mock => badge(c, "Mock replies", stale_fg),
            .openai => badge(c, "OpenAI", theme.muted),
            .missing_key => {},
        };
        // The model requests go to, which OPENAI_MODEL sets. A long name
        // is cut, so the close button stays in reach; the tooltip has all of it.
        const model = ui.div(c).grow().clip();
        if (ch.client) |client| if (client.mode() == .openai) {
            _ = model.tooltip(c.print("Model: {s}. Set OPENAI_MODEL to use another.", .{client.model}), .{});
            ui.text(c, client.model, .{ .size = 12, .weight = .medium, .color = theme.muted, .truncate = .ellipsis });
        };
        model.end();
        ui.key(c, "close-ai");
        const x = ui.div(c).size(28, 28).rounded(8).center().hover(theme.hover_bg).tooltip("Close (Ctrl J)", .{});
        _ = ui.svg(c, .{ .key = "close", .bytes = icons.close, .size = 16, .color = theme.muted });
        if (x.clicked()) ch.open = false;
        x.end();
    }

    fn transcript(ch: *Chat, app: *App, c: *ui.Context, max_height: f32) void {
        if (!ch.available()) {
            const note = ui.div(c).column().wFull().gap(6).p(12).rounded(10).bg(theme.input_bg);
            ui.text(c, "AI edits need an OpenAI API key", .{ .size = theme.font_size, .weight = .medium, .color = theme.text });
            ui.text(c, "Quit kann-was, set OPENAI_API_KEY in its environment and start it again. The key is read at startup and never saved.", .{ .size = 12, .color = theme.muted, .wrap = true });
            const cmd = ui.div(c).wFull().px(8).py(6).rounded(6).bg(theme.panel_bg);
            ui.text(c, "OPENAI_API_KEY=sk-… kann-was design.kannwas", .{ .size = 12, .mono = true, .color = theme.text, .truncate = .ellipsis });
            cmd.end();
            note.end();
            return;
        }
        ui.scroll(c, .{ .width = .fill, .max_height = @max(80, max_height), .gap = 10, .follow_end = true, .scrollbar = .{ .overlay = theme.muted } });
        defer ui.end(c);
        if (ch.turns.items.len == 0) {
            ui.text(c, "Describe a change to the design, or ask about it. For example:", .{ .size = 12, .color = theme.muted, .wrap = true });
            for ([_][]const u8{ "Make the sun coral and twice as big", "Add a caption under the title", "Which fonts does this design use?" }) |example| {
                ui.key(c, example);
                const e = ui.div(c).wFull().px(10).py(7).rounded(8).bg(theme.input_bg).hover(theme.hover_bg);
                ui.text(c, example, .{ .size = 12, .color = theme.text, .wrap = true });
                if (e.clicked()) {
                    ch.input.set(example);
                    ch.input.focus();
                }
                e.end();
            }
            return;
        }
        for (ch.turns.items, 0..) |*t, i| {
            ui.key(c, c.print("turn-{d}", .{i}));
            const turn = ui.div(c).column().wFull().gap(6);
            defer turn.end();
            const asked = ui.div(c).column().wFull().gap(2).px(10).py(8).rounded(10).bg(theme.accent_soft);
            ui.text(c, t.request, .{ .size = theme.font_size, .color = theme.text, .wrap = true });
            ui.text(c, c.print("About {s}", .{t.scope}), .{ .size = 11, .color = theme.muted, .truncate = .ellipsis });
            asked.end();
            ch.answer(app, c, t);
        }
    }

    fn answer(ch: *Chat, app: *App, c: *ui.Context, t: *Turn) void {
        const row = ui.div(c).column().wFull().gap(4).px(2);
        defer row.end();
        switch (t.state) {
            .running => {
                const line = ui.div(c).row().wFull().itemsCenter().gap(8);
                const pulse: f32 = @floatCast(0.5 + 0.5 * @sin(c.time * 5));
                ui.div(c).size(8, 8).rounded(4).bg(theme.accent.alpha(0.35 + 0.65 * pulse)).end();
                const secs = @max(0, c.time - ch.started);
                const stale = app.design != ch.base_design or app.doc.revision != ch.base_revision;
                ui.text(c, if (stale)
                    c.print("Working… {d:.0} s. You changed the design, so this reply won't be applied.", .{secs})
                else
                    c.print("Working… {d:.0} s", .{secs}), .{ .size = 12, .color = if (stale) stale_fg else theme.muted, .wrap = true });
                line.end();
            },
            .applied => {
                status(c, applied_fg, "Applied as one undo step");
                ui.text(c, t.reply, .{ .size = theme.font_size, .color = theme.text, .wrap = true });
                if (app.doc.revision == t.revision_after and app.doc.canUndo()) {
                    ui.key(c, "undo-ai");
                    const b = ui.div(c).row().h(26).px(10).rounded(7).center().bg(theme.input_bg).hover(theme.hover_bg);
                    ui.text(c, "Undo", .{ .size = 12, .weight = .medium, .color = theme.text });
                    if (b.clicked()) app.undo();
                    b.end();
                }
            },
            .answered => ui.text(c, t.reply, .{ .size = theme.font_size, .color = theme.text, .wrap = true }),
            .failed => ui.text(c, t.reply, .{ .size = 12, .color = failed_fg, .wrap = true }),
            .stale => ui.text(c, t.reply, .{ .size = 12, .color = stale_fg, .wrap = true }),
            .stopped => ui.text(c, t.reply, .{ .size = 12, .color = theme.muted, .wrap = true }),
        }
    }

    fn composer(ch: *Chat, app: *App, c: *ui.Context) void {
        const ready = ch.available();
        const field = ui.div(c).column().wFull().px(10).py(8).gap(6).rounded(12).bg(theme.input_bg);
        const top = ui.div(c).row().wFull().itemsEnd().gap(8);
        const r = ui.textField(c, &ch.input, .{
            .width = .fill,
            .size = theme.font_size,
            .bare = true,
            .multiline = true,
            .max_lines = 5,
            .placeholder = if (ready) "Describe a change, or ask about the selection…" else "Set OPENAI_API_KEY to use AI edits",
            .label = "Message to the AI",
            .color = theme.text,
        });
        if (r.focused) {
            _ = field.border(theme.accent);
            if (c.shortcut(.{ .key = ui.Shortcut.escape })) ch.open = false;
        }
        const has_text = std.mem.trim(u8, ch.input.text(), " \t\r\n").len > 0;
        ui.key(c, "send-ai");
        const b = ui.div(c).size(28, 28).rounded(14).center();
        if (ch.running()) {
            _ = b.bg(theme.text).hover(Color.hex(0x293847)).tooltip("Stop", .{});
            ui.div(c).size(9, 9).rounded(2).bg(.white).end();
        } else {
            _ = b.bg(if (ready and has_text) theme.text else theme.muted.alpha(0.3)).tooltip("Send (Enter)", .{});
            _ = ui.svg(c, .{ .key = "send", .bytes = icons.send, .size = 16, .color = .white });
        }
        const clicked = b.clicked();
        b.end();
        top.end();
        const scope = ui.div(c).row().wFull().itemsCenter().gap(6);
        ui.text(c, c.print("About {s}", .{scopeName(c, &app.doc)}), .{ .size = 11, .weight = .medium, .color = theme.muted, .truncate = .ellipsis });
        scope.end();
        field.end();
        ui.text(c, "Nothing is sent while you type. Send shares your message, the selected layers and an outline of this design with OpenAI.", .{ .size = 11, .color = theme.muted, .wrap = true });

        if (ch.running()) {
            if (clicked) ch.stop(app.gpa, " by you");
        } else if (ready and has_text and (clicked or r.submitted)) {
            ch.submit(app, c);
            c.changed = true;
        }
    }

    /// A badge over the layers a running request is about, as the canvas
    /// shows them now.
    pub fn progressBadge(ch: *Chat, app: *App, c: *ui.Context) void {
        if (!ch.running() or ch.targets.len == 0) return;
        var box: ?ui.Rect = null;
        for (ch.targets) |id| {
            const s = app.doc.find(id) orelse continue;
            const r: ui.Rect = .{ .x = s.x, .y = s.y, .w = s.w, .h = s.h };
            box = if (box) |b| union2(b, r) else r;
        }
        const doc_box = box orelse return;
        const r = app.cv.rectToScreen(.{ .x = doc_box.x, .y = doc_box.y, .w = doc_box.w, .h = doc_box.h });
        ui.div(c).absolute().offset(r.x - 3, r.y - 3).size(r.w + 6, r.h + 6).rounded(6).border(theme.accent).borderW(2).layer(12).end();
        const label_w: f32 = 128;
        ui.key(c, "ai-progress");
        const pill = ui.div(c).absolute().offset(r.x + (r.w - label_w) / 2, r.y + r.h / 2 - 15).size(label_w, 30).layer(12)
            .row().itemsCenter().gap(7).px(10).roundedFull().bg(theme.text.alpha(0.9)).shadowSm();
        const pulse: f32 = @floatCast(0.5 + 0.5 * @sin(c.time * 5));
        ui.div(c).size(8, 8).rounded(4).bg(Color.white.alpha(0.4 + 0.6 * pulse)).end();
        ui.text(c, "AI is working…", .{ .size = 12, .weight = .medium, .color = .white });
        pill.end();
    }
};

/// The first turn worth sending: the newest `max_history` about `design`.
fn firstHistoryTurn(turns: []const Turn, design: u64) usize {
    var n: usize = 0;
    var i = turns.len;
    while (i > 0) : (i -= 1) {
        const t = turns[i - 1];
        if (t.design != design) return i;
        if (t.state != .applied and t.state != .answered) continue;
        n += 1;
        if (n == max_history) return i - 1;
    }
    return 0;
}

/// The design as MCP tools see it, which `ai_edit` works on.
fn liveOf(app: *App) mcp_tool.Live {
    return .{
        .gpa = app.gpa,
        .doc = &app.doc,
        .source = app.source,
        .path = app.path,
        .saved_revision = app.saved_revision,
        .editing = app.editing,
        .editing_text = if (app.editing != null) app.text_buf.text() else "",
    };
}

fn scopeName(c: *ui.Context, doc: *document.Document) []const u8 {
    const n = doc.selection.items.len;
    if (n == 0) return "the whole design";
    const p = doc.primarySelected() orelse return "the whole design";
    const name = if (p.name.len > 0) p.name else @tagName(p.kind);
    if (n == 1) return c.print("“{s}”", .{name});
    return c.print("“{s}” and {d} more", .{ name, n - 1 });
}

fn scopeLabel(gpa: std.mem.Allocator, doc: *document.Document) ![]u8 {
    const n = doc.selection.items.len;
    const p = (if (n > 0) doc.primarySelected() else null) orelse return gpa.dupe(u8, "the whole design");
    const name = if (p.name.len > 0) p.name else @tagName(p.kind);
    if (n == 1) return gpa.print("“{s}”", .{name});
    return gpa.print("“{s}” and {d} more", .{ name, n - 1 });
}

fn union2(a: ui.Rect, b: ui.Rect) ui.Rect {
    const x = @min(a.x, b.x);
    const y = @min(a.y, b.y);
    return .{ .x = x, .y = y, .w = @max(a.x + a.w, b.x + b.w) - x, .h = @max(a.y + a.h, b.y + b.h) - y };
}

fn badge(c: *ui.Context, label: []const u8, color: Color) void {
    const b = ui.div(c).h(20).px(7).center().rounded(6).bg(color.alpha(0.12));
    ui.text(c, label, .{ .size = 11, .weight = .medium, .color = color });
    b.end();
}

fn status(c: *ui.Context, color: Color, label: []const u8) void {
    const line = ui.div(c).row().itemsCenter().gap(6);
    ui.div(c).size(7, 7).rounded(4).bg(color).end();
    ui.text(c, label, .{ .size = 11, .weight = .medium, .color = color });
    line.end();
}

pub const icons = struct {
    const head = "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24' fill='none' stroke='currentColor' stroke-width='1.8' stroke-linecap='round' stroke-linejoin='round'>";
    pub const sparkle = head ++ "<path d='M12 3l1.9 5.1L19 10l-5.1 1.9L12 17l-1.9-5.1L5 10l5.1-1.9zM19 16l.8 2.2L22 19l-2.2.8L19 22l-.8-2.2L16 19l2.2-.8z'/></svg>";
    const close = head ++ "<path d='M6 6l12 12M18 6L6 18'/></svg>";
    const send = head ++ "<path d='M12 19V5M6 11l6-6 6 6'/></svg>";
};
