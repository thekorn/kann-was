//! The editor window: a full-window canvas with floating controls.
//! It owns the document and the canvas view, routes
//! pointer and keyboard input to them, and runs the file actions.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const theme = @import("theme.zig");
const document = @import("document.zig");
const canvas = @import("canvas.zig");
const storage = @import("storage.zig");
const source = @import("source.zig");
const svg = @import("svg.zig");
const png = @import("png.zig");
const render = @import("render.zig");
const reflow_mod = @import("reflow.zig");
const panels_mod = @import("panels.zig");
const fig_import = @import("fig_import.zig");
const git = @import("git.zig");
const changes_mod = @import("changes.zig");
const chat_mod = @import("chat.zig");
const devtools_mod = @import("devtools.zig");
const search_palette = @import("search_palette.zig");
const log = @import("log.zig").Scoped(.app);

const Document = document.Document;
const Id = document.Id;
const Vec2 = canvas.Vec2;

/// A file action that opens a system dialog or runs git, so it runs
/// between frames.
pub const Action = enum { new, open, save, save_as, export_svg, export_png, commit, start_tracking, remove_page };

/// The system dialogs that ask the user: those of nanoui, unless a test answers
/// for the user.
pub const Dialogs = struct {
    open: *const @TypeOf(nanoui.dialog.open) = nanoui.dialog.open,
    save: *const @TypeOf(nanoui.dialog.save) = nanoui.dialog.save,
    message: *const @TypeOf(nanoui.dialog.message) = nanoui.dialog.message,
};

pub const App = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// The Io that runs git, `io` unless main sets another: under the nanoui
    /// precompiled runtime on macOS, `io` can't read a child process's output.
    git_io: std.Io,
    window: ?*nanoui.Window = null,
    dialogs: Dialogs = .{},

    doc: Document,
    /// The authored structure of the design, which saving writes back.
    source: *storage.Source,
    cv: canvas.Canvas = .{},
    /// What painting the canvas keeps from frame to frame, such as text
    /// laid out, which auto layout (`reflow.zig`) reads too.
    render_cache: render.Cache,
    /// False where nothing shows the Changes panel, as in kann-was-cli: git
    /// then isn't asked about the design, which takes a while.
    shows_changes: bool = true,
    /// The design and revision auto layout last laid out, once fonts
    /// measure: until either changes, it would lay them out the same.
    laid_out: ?[2]u64 = null,
    panels: panels_mod.Panels = .{},
    layers_open: bool = false,
    inspector_open: bool = false,
    /// The saved design's changes since its last git commit.
    changes: changes_mod.Changes = .{},
    changes_open: bool = false,
    /// The global search (⌘K), over every page.
    search: search_palette.Palette = .{},
    /// The layer the search went to: the next frame, laid out with Layers
    /// open, centers it. 0 for none.
    centering: Id = 0,
    /// The AI chat, which turns what the user writes into edits.
    chat: chat_mod.Chat = .{},
    /// The frame rate overlay, with KANN_WAS_DEVTOOLS=1; null otherwise.
    devtools: ?devtools_mod.Devtools = null,
    /// Counts the designs shown in this window: a reply asked about one
    /// design never lands on the next, whose revisions and ids start afresh.
    design: u64 = 0,
    /// Where the document was opened from or last saved to (owned).
    path: ?[]u8 = null,
    /// `doc.revision` when it was last opened or saved.
    saved_revision: u64 = 0,
    /// The Figma file an unsaved import came from (owned), for the title
    /// and the name Save suggests. The import never writes to it.
    import_name: ?[]u8 = null,
    /// Who signs comments: git's `user.name` for the design's folder, else
    /// `user_env` (owned); null until asked again after the path changed.
    author: ?[]u8 = null,
    author_known: bool = false,
    /// The login name from the environment ($USER), which main sets.
    user_env: ?[]const u8 = null,

    /// Keep the artboard between the panels until the user pans or zooms.
    fitted: bool = true,
    /// Where each page other than the shown one was last looked at, by
    /// page id, so switching back finds it as it was left.
    views: std.AutoHashMapUnmanaged(u32, PageView) = .empty,
    /// The id of the page Delete Page asks about.
    page_to_remove: u32 = 0,
    workspace: ui.Rect = .{},
    /// The frame whose pointer input was handed to the canvas: rebuild
    /// passes of one frame see the same input and must not repeat it.
    input_frame: u64 = std.math.maxInt(u64),
    pressing: bool = false,
    last_mouse: ui.Point = .{ .x = -1e6, .y = -1e6 },

    /// The text shape being edited in place, and its field's buffer.
    editing: ?Id = null,
    text_buf: ui.TextBuffer = .{},

    pending: ?Action = null,
    /// The layer whose bar asks how large to export it as PNG; 0 for none.
    exporting: Id = 0,
    /// Pixels a design unit in PNG exports, as last picked.
    png_scale: u8 = 2,
    /// The canvas leaves out comment markers (Shift+C).
    markers_hidden: bool = false,
    /// The mode the user picked, which the next frame draws the design in
    /// before it shows anything (owned); "" for none.
    next_mode: ?[]u8 = null,
    /// A system dialog is open: its loop also runs MCP calls, which wait.
    modal: bool = false,
    /// Folders the user opened or saved a design in this session, resolved
    /// (owned): the only folders MCP clients may read and write designs in.
    folders: std.ArrayList([:0]u8) = .empty,
    status_buf: [200]u8 = undefined,
    status_len: usize = 0,
    title_buf: [160]u8 = undefined,
    title_len: usize = 0,

    pub fn init(gpa: std.mem.Allocator, io: std.Io) !App {
        registerFonts();
        var doc = try Document.example(gpa);
        errdefer doc.deinit();
        return .{ .gpa = gpa, .io = io, .git_io = io, .doc = doc, .source = try storage.newSource(gpa), .render_cache = .init(gpa) };
    }

    /// Brings the font NanoUI carries on Linux, once. NanoUI looks for
    /// installed ones only in folders such as /usr/share/fonts, which NixOS
    /// doesn't have, and without any font it draws no text.
    fn registerFonts() void {
        if (comptime @import("builtin").os.tag != .linux) return;
        const once = struct {
            var done = false;
        };
        if (once.done) return;
        once.done = true;
        if (!nanoui.sdl.registerBundledFonts()) log.err("Couldn't register the bundled fonts", .{});
    }

    pub fn deinit(s: *App) void {
        s.doc.deinit();
        s.source.destroy();
        s.panels.deinit(s.gpa);
        s.text_buf.deinit();
        s.changes.deinit(s.gpa);
        s.chat.deinit(s.gpa);
        s.search.deinit();
        s.render_cache.deinit();
        if (s.path) |p| s.gpa.free(p);
        if (s.import_name) |n| s.gpa.free(n);
        if (s.author) |a| s.gpa.free(a);
        if (s.next_mode) |m| s.gpa.free(m);
        for (s.folders.items) |f| s.gpa.free(f);
        s.folders.deinit(s.gpa);
        s.views.deinit(s.gpa);
    }

    /// Whether the user is in the middle of something an MCP call must not
    /// interleave with: a pointer gesture, a dialog or a file action.
    pub fn busy(s: *const App) bool {
        return s.pressing or s.modal or s.pending != null;
    }

    /// Finishes what the user is typing, in place or in the inspector, as
    /// its own undo step before an MCP call changes the design.
    pub fn settleForAgent(s: *App) void {
        s.commitEdit();
        s.panels.endSession(&s.doc);
    }

    /// Lets MCP clients use the folder of `path`, a design the user chose.
    fn authorize(s: *App, path: []const u8) void {
        const dir = std.Io.Dir.path.dirname(path) orelse ".";
        const real = std.Io.Dir.cwd().realPathFileAlloc(s.io, dir, s.gpa) catch return;
        for (s.folders.items) |f| if (std.mem.eql(u8, f, real)) {
            s.gpa.free(real);
            return;
        };
        s.folders.append(s.gpa, real) catch s.gpa.free(real);
    }

    pub fn dirty(s: *const App) bool {
        return s.doc.revision != s.saved_revision;
    }

    /// Shows a message in the status bar; `--verbose` also logs it.
    pub fn setStatus(s: *App, comptime fmt: []const u8, args: anytype) void {
        s.status_len = if (std.mem.print(&s.status_buf, fmt, args)) |m| m.len else |_| s.status_buf.len;
        log.info("{s}", .{s.status_buf[0..s.status_len]});
    }

    /// Shows a failure in the status bar and logs it as an error, with the
    /// full path of the file it concerns, which the status bar shortens.
    fn failed(s: *App, path: ?[]const u8, comptime fmt: []const u8, args: anytype) void {
        s.status_len = if (std.mem.print(&s.status_buf, fmt, args)) |m| m.len else |_| s.status_buf.len;
        const msg = s.status_buf[0..s.status_len];
        if (path) |p| log.err("{s}; path: {s}", .{ msg, p }) else log.err("{s}", .{msg});
    }

    fn fileName(s: *const App) []const u8 {
        if (s.path) |p| return std.Io.Dir.path.basename(p);
        return s.import_name orelse "Untitled";
    }

    /// Lays out the frames with auto layout, as the fonts at hand set
    /// their texts (`reflow.zig`).
    pub fn reflow(s: *App, c: *ui.Context) void {
        const Ctx = struct {
            app: *App,
            c: *ui.Context,
            fn layout(ctx: *const anyopaque, a: std.mem.Allocator, sh: *const document.Shape) std.mem.Allocator.Error!reflow_mod.Laid {
                const x: *const @This() = @ptrCast(@alignCast(ctx));
                return render.textLayout(x.c, &x.app.doc, &x.app.render_cache, a, sh);
            }
        };
        const now: [2]u64 = .{ s.design, s.doc.revision };
        if (s.laid_out) |done| if (std.mem.eql(u64, &done, &now)) return;
        const ctx: Ctx = .{ .app = s, .c = c };
        _ = reflow_mod.apply(&s.doc, c.alloc(), .{ .ctx = &ctx, .layout = Ctx.layout }) catch return;
        // Until fonts measure, the next frame may lay text out otherwise.
        s.laid_out = if (c.text_warmed) now else null;
    }

    // ---- view -------------------------------------------------------------

    pub fn view(s: *App, c: *ui.Context) void {
        if (s.devtools) |*d| d.begin(ui.clock.now());
        c.theme = .light;
        c.theme.accent = theme.accent;
        c.theme.text = theme.text;
        c.theme.muted = theme.muted;
        c.hand_cursor = false;
        if (s.next_mode) |m| {
            s.next_mode = null;
            defer s.gpa.free(m);
            s.switchMode(m);
        }
        s.reflow(c);
        const root = ui.div(c).sizeFull().clip();
        defer root.end();
        s.keys(c);
        s.chat.poll(s);
        if (c.size.w < 900 and s.inspector_open and s.layers_open) s.toggleLayers(c);
        const slide = c.animate(root.id(), 1, if (s.inspector_open) 1 else 0, 28);
        const right = c.size.w - theme.inspector_width * slide;
        const left = if (s.layers_open) theme.layers_width + theme.margin else 0;
        s.workspace = .{ .x = left, .w = right - left, .h = c.size.h };
        if (s.centering != 0) {
            s.centerOn(s.centering);
            s.centering = 0;
        }
        s.updateTitle();
        s.canvasRegion(c);
        s.toolbar(c);
        s.bottomBar(c, right);
        if (s.layers_open) {
            const top = theme.toolbar_height + 2 * theme.margin;
            const panel = island(c, "layers-panel", theme.margin, top).column().w(theme.layers_width).h(@max(0, c.size.h - 2 * top)).py(5);
            s.panels.layers(c, &s.doc);
            panel.end();
            if (s.panels.page_request) |r| {
                s.panels.page_request = null;
                switch (r) {
                    .show => |i| s.showPage(i),
                    .add => s.addPage(),
                    .remove => |i| {
                        s.page_to_remove = s.doc.pageId(i);
                        s.request(.remove_page);
                    },
                }
                c.animationFrame(); // the canvas was drawn before the list
            }
            if (s.panels.center != 0) {
                s.centerOn(s.panels.center);
                s.panels.center = 0;
                c.animationFrame(); // the canvas was drawn before the list
            }
        }
        if (slide > 0) {
            ui.key(c, "inspector-panel");
            const panel = ui.div(c).fixed().layer(20).offset(right, 0).w(theme.inspector_width).hFull().bg(theme.panel_bg).border(theme.border).pt(64).occlude();
            s.panels.author = s.authorName();
            s.panels.now = std.Io.Timestamp.now(s.git_io, .real).toSeconds();
            s.panels.inspector(c, &s.doc, s.source);
            panel.end();
            if (s.panels.layers_request) {
                s.panels.layers_request = false;
                if (!s.layers_open) s.toggleLayers(c);
                if (s.window) |w| w.redraw();
            }
            if (s.panels.variant_request) |v| {
                s.panels.variant_request = null;
                s.doc.endEdit();
                if (source.switchVariant(s.source, &s.doc, v.id, v.name)) |_| {
                    if (s.window) |w| w.redraw();
                } else |err| log.err("switching to the variant {s} failed: {t}", .{ v.name, err });
            }
            if (s.panels.mode_request) |m| {
                s.panels.mode_request = null;
                if (s.next_mode) |old| s.gpa.free(old);
                s.next_mode = s.gpa.dupe(u8, m) catch null;
                if (s.window) |w| w.redraw();
            }
        }
        if (s.changes_open) {
            const top = theme.toolbar_height + 2 * theme.margin;
            const panel = island(c, "changes-panel", c.size.w - theme.margin - changes_mod.width, top).column().w(changes_mod.width).p(14).gap(10).layer(45);
            const req = s.changes.panel(c, s.dirty());
            panel.end();
            if (req) |r| s.request(switch (r) {
                .save => .save,
                .commit => .commit,
                .start_tracking => .start_tracking,
            });
        }
        s.chat.panel(s, c, s.workspace);
        if (s.search.view(c, s.gpa, &s.doc, s.source, .{ s.design, s.doc.revision })) |hit| s.jumpTo(c, hit.page, hit.id);
        // Above the bottom bar, at the canvas's left edge, until dragged.
        if (s.devtools) |*d| d.view(c, .{ .x = s.workspace.x + theme.margin, .y = c.size.h - theme.toolbar_height - 2 * theme.margin - devtools_mod.height });
    }

    /// The editor's view, which ends each frame's time once it is painted
    /// while the dev tools overlay is on.
    pub fn uiView(s: *App) ui.View {
        var v: ui.View = .init(s, view);
        if (s.devtools != null) v.after_frame = struct {
            fn call(p: *anyopaque, _: *ui.Context) void {
                const app: *App = @ptrCast(@alignCast(p));
                if (app.devtools) |*d| d.end(ui.clock.now());
            }
        }.call;
        return v;
    }

    fn updateTitle(s: *App) void {
        var buf: [160]u8 = undefined;
        const t = std.mem.print(&buf, "{s}{s} — kann-was", .{ if (s.dirty()) "• " else "", s.fileName() }) catch return;
        if (std.mem.eql(u8, t, s.title_buf[0..s.title_len])) return;
        @memcpy(s.title_buf[0..t.len], t);
        s.title_len = t.len;
        if (s.window) |w| if (comptime @hasDecl(nanoui.Window, "setTitle")) w.setTitle(t);
    }

    // ---- toolbar ----------------------------------------------------------

    fn toolbar(s: *App, c: *ui.Context) void {
        const nav = bar(c, "navigation", theme.margin, theme.margin);
        const home = ui.div(c).row().h(32).px(10).gap(7).itemsCenter().rounded(9).bg(theme.input_bg).hover(theme.hover_bg).tooltip("Fit artboard", .{});
        icon(c, "home", icons.home, theme.text);
        ui.text(c, "kann-was", .{ .size = 13, .weight = .medium, .color = theme.text });
        if (home.clicked()) s.fitted = true;
        home.end();
        if (iconButton(c, "new", icons.plus, "New design", .normal)) s.request(.new);
        if (iconButton(c, "open", icons.folder, "Open design…", .normal)) s.request(.open);
        if (iconButton(c, "layers", icons.layers, "Layers (Shift+S)", if (s.layers_open) .active else .normal)) s.toggleLayers(c);
        nav.end();

        const width = @min(320, c.size.w - 510);
        const tab = bar(c, "document", (c.size.w - width) / 2, theme.margin).w(width);
        if (iconButton(c, "undo", icons.undo, "Undo", if (s.doc.canUndo()) .normal else .disabled)) s.undo();
        if (iconButton(c, "redo", icons.redo, "Redo", if (s.doc.canRedo()) .normal else .disabled)) s.redo();
        const name = ui.div(c).row().grow().h(32).px(8).center().rounded(10).bg(theme.panel_bg).border(theme.border).shadowSm().clip();
        const page = if (s.doc.pageCount() > 1) c.print(" · {s}", .{s.doc.pageName(s.doc.page)}) else "";
        ui.text(c, c.print("{s}{s}{s}", .{ if (s.dirty()) "• " else "", s.fileName(), page }), .{ .size = 13, .weight = .medium, .color = theme.tab_text, .truncate = .ellipsis });
        name.end();
        tab.end();

        const actions = bar(c, "actions", c.size.w - theme.margin - 264, theme.margin).w(264).layer(40);
        s.changesButton(c);
        if (textButton(c, "Save", false)) s.request(.save);
        if (textButton(c, "Export SVG", true)) s.request(.export_svg);
        ui.spacer(c);
        if (iconButton(c, "inspector", icons.inspector, "Inspector (Shift+E)", if (s.inspector_open) .active else .normal)) s.toggleInspector(c);
        actions.end();

        const x = if (s.layers_open) theme.layers_width + 2 * theme.margin else theme.margin;
        const tools = island(c, "tools", x, (c.size.h - 186) / 2).column().w(44).p(6).gap(2).itemsCenter();
        s.toolButton(c, .select, icons.select, "Select (V)");
        s.toolButton(c, .rect, icons.rect, "Rectangle (R)");
        s.toolButton(c, .text, icons.text, "Text (T)");
        s.toolButton(c, .ellipse, icons.ellipse, "Ellipse (O)");
        ui.div(c).w(18).h(1).bg(theme.border).end();
        if (iconButton(c, "pan", icons.hand, "Pan", if (s.cv.space) .active else .normal)) {
            s.commitEdit();
            s.cv.tool = .select;
            s.cv.setSpace(!s.cv.space);
        }
        tools.end();
    }

    fn toolButton(s: *App, c: *ui.Context, tool: canvas.Tool, icon_svg: []const u8, tip: []const u8) void {
        const on = s.cv.tool == tool and !s.cv.space;
        if (iconButton(c, @tagName(tool), icon_svg, tip, if (on) .active else .normal)) s.chooseTool(tool);
    }

    fn chooseTool(s: *App, tool: canvas.Tool) void {
        s.commitEdit();
        s.cv.setSpace(false);
        s.cv.tool = tool;
    }

    fn toggleLayers(s: *App, c: *ui.Context) void {
        s.layers_open = !s.layers_open;
        if (s.layers_open and c.size.w < 900 and s.inspector_open) s.toggleInspector(c);
        if (!s.layers_open) s.panels.closeLayers(c);
    }

    /// Opens Changes with a dot while saved changes wait for a commit.
    fn changesButton(s: *App, c: *ui.Context) void {
        const pending = s.changes.pending();
        const tip = if (s.changes.status) |st| switch (st.state) {
            .changed => c.print("Changes (Shift+G): +{d} −{d} lines saved since the last commit", .{ st.added, st.removed }),
            .untracked => c.print("Changes (Shift+G): saved, never committed", .{}),
            else => "Changes (Shift+G)",
        } else "Changes (Shift+G)";
        const b = ui.div(c).size(32, 32);
        if (iconButton(c, "changes", icons.branch, tip, if (s.changes_open) .active else .normal)) s.toggleChanges();
        if (pending) ui.div(c).absolute().offset(21, 5).size(8, 8).rounded(4).bg(theme.accent).border(theme.panel_bg).borderW(1.5).end();
        b.end();
    }

    fn toggleChanges(s: *App) void {
        s.commitEdit();
        s.changes_open = !s.changes_open;
        if (s.changes_open) {
            s.refreshChanges();
            s.changes.message.focus();
        }
    }

    /// Reads the saved design's git status again.
    pub fn refreshChanges(s: *App) void {
        if (!s.shows_changes) return;
        s.changes.refresh(s.git_io, s.gpa, s.path);
    }

    fn toggleInspector(s: *App, c: *ui.Context) void {
        s.inspector_open = !s.inspector_open;
        if (!s.inspector_open) s.panels.closeInspector(c, &s.doc);
    }

    fn toggleChat(s: *App) void {
        s.commitEdit();
        s.chat.toggle();
    }

    /// Opens the global search, which finds layers on every page.
    fn findAnywhere(s: *App) void {
        s.commitEdit();
        s.status_len = 0;
        s.search.show();
    }

    /// Goes to layer `id` on page `page`, as a search hit does: shows the
    /// page, selects the layer alone, reveals it in Layers and, at the next
    /// frame, centers it on the canvas at the page's zoom, which fits the
    /// artboard on a page not looked at yet. Only the view and selection
    /// change; nothing is added to undo.
    pub fn jumpTo(s: *App, c: *ui.Context, page: usize, id: Id) void {
        s.showPage(page);
        s.commitEdit();
        s.doc.select(id) catch return;
        // The zoom it shows at, before Layers takes room.
        if (s.fitted) s.fit();
        if (!s.layers_open) s.toggleLayers(c);
        s.panels.search.clear();
        s.panels.reveal = id;
        s.centering = id;
        c.animationFrame();
    }

    fn bottomBar(s: *App, c: *ui.Context, right: f32) void {
        const y = c.size.h - theme.toolbar_height - theme.margin;
        if (right >= 680) {
            const info = bar(c, "summary", theme.margin, y).px(14).gap(8);
            icon(c, "layers", icons.layers, theme.muted);
            const n = s.doc.selection.items.len;
            const count = if (n > 0) c.print("{d} selected", .{n}) else c.print("{d} layers", .{s.doc.shapes.items.len});
            ui.text(c, count, .{ .size = 12, .color = theme.muted });
            ui.div(c).w(1).h(16).bg(theme.border).end();
            ui.textf(c, .{ .size = 12, .color = theme.muted }, "{d:.0} × {d:.0}", .{ s.doc.width, s.doc.height });
            // Shows or hides the comment markers, while there are any.
            if (openThreads(&s.doc) > 0) {
                ui.div(c).w(1).h(16).bg(theme.border).end();
                const tip = if (s.markers_hidden) "Show comment markers (Shift+C)" else "Hide comment markers (Shift+C)";
                if (iconButton(c, if (s.markers_hidden) "comment-markers-off" else "comment-markers", if (s.markers_hidden) icons.comment_off else icons.comment, tip, if (s.markers_hidden) .normal else .active)) s.markers_hidden = !s.markers_hidden;
            }
            info.end();
        }

        const width = @min(320, right - (if (right >= 680) @as(f32, 460) else 172));
        if (width > 0) {
            // Centered together with Ask AI beside it.
            const x = if (right >= 680) (right - width - ai_button_width - 8) / 2 else theme.margin;
            const msg = s.status_buf[0..s.status_len];
            const pill = bar(c, "find", x, y).w(width).roundedFull().pl(16).pr(9).gap(8).hover(theme.input_bg);
            _ = pill.tooltip(if (msg.len > 0) msg else "Find a layer or component on any page", .{});
            const label = ui.div(c).grow().clip();
            ui.text(c, if (msg.len > 0) msg else "Search all pages…", .{ .size = 13, .color = theme.muted, .truncate = .ellipsis });
            label.end();
            if (msg.len == 0 and width >= 200) {
                const hint = ui.div(c).h(22).px(6).center().rounded(6).bg(theme.input_bg);
                ui.text(c, if (@import("builtin").os.tag == .macos) "⌘K" else "Ctrl K", .{ .size = 11, .color = theme.muted });
                hint.end();
            }
            icon(c, "search", icons.search, theme.muted);
            if (pill.clicked()) s.findAnywhere();
            pill.end();
            s.aiButton(c, x + width + 8, y, right - theme.margin - 148);
        }

        const zoom = bar(c, "zoom", right - theme.margin - 140, y).w(140).justifyBetween();
        if (iconButton(c, "zoom-out", icons.minus, "Zoom out", .normal)) s.zoomBy(1.0 / 1.25);
        const z = ui.div(c).w(54).h(32).rounded(theme.radius).center().hover(theme.hover_bg).tooltip("Zoom to fit", .{});
        ui.text(c, c.print("{d:.0}%", .{s.cv.zoom * 100}), .{ .size = 13, .color = theme.muted });
        if (z.clicked()) s.fitted = true;
        z.end();
        if (iconButton(c, "zoom-in", icons.plus, "Zoom in", .normal)) s.zoomBy(1.25);
        zoom.end();
    }

    /// Opens the AI chat, as ⌘J does, in the bottom bar from `x` when it
    /// fits before `limit`; it pulses while a request runs.
    fn aiButton(s: *App, c: *ui.Context, x: f32, y: f32, limit: f32) void {
        if (x + ai_button_width > limit) return;
        const shortcut = if (@import("builtin").os.tag == .macos) "⌘J" else "Ctrl J";
        const b = bar(c, "ask-ai", x, y).w(ai_button_width).roundedFull().px(12).gap(6).hover(theme.input_bg)
            .tooltip(c.print("{s} ({s})", .{ if (s.chat.running()) "AI is working…" else "Ask AI to change the design", shortcut }), .{});
        if (s.chat.open) _ = b.bg(theme.accent_soft);
        const color = if (s.chat.running()) theme.accent.alpha(@floatCast(0.55 + 0.45 * @sin(c.time * 5))) else theme.accent;
        icon(c, "sparkle", chat_mod.icons.sparkle, color);
        ui.text(c, "Ask AI", .{ .size = 13, .weight = .medium, .color = theme.text });
        if (b.clicked()) s.toggleChat();
        b.end();
    }

    // ---- canvas -----------------------------------------------------------

    fn canvasRegion(s: *App, c: *ui.Context) void {
        const box = ui.div(c).sizeFull().clip();
        const it = box.interaction();
        if (s.fitted) s.fit();
        // Every pass asks again: a rebuild pass starts without these.
        if (it.hovered or s.pressing) c.wants_moves = true;
        if (it.hovered) c.wants_wheel = true;
        if (s.input_frame != c.frame) {
            s.input_frame = c.frame;
            s.pointer(c, it.hovered);
        }
        var fb = s.cv.feedback(&s.doc);
        if (fb.edit_text) |id| if (s.editing != id) s.startEdit(id);
        const bar_at = s.selectionBarAt(c, fb);
        if (it.hovered or s.pressing) c.cursor = cursorFor(fb.cursor);
        if (!it.hovered and !s.pressing or (bar_at != null and approaching(fb.selection.?, bar_at.?, s.cv.pointer))) {
            // Nothing to measure to off the canvas, nor on the way from the
            // selection to its bar, where layers below would flash guides.
            fb.hover = null;
            fb.measure = .{};
        }

        render.paint(c, &s.doc, &s.cv, fb, .{}, &s.render_cache);
        const label = ui.div(c).absolute().offset(s.cv.pan.x, s.cv.pan.y - 21).w(s.doc.width * s.cv.zoom).clip();
        ui.text(c, if (s.doc.pageCount() > 1) s.doc.pageName(s.doc.page) else stem(s.fileName()), .{ .size = 13, .color = theme.muted, .truncate = .ellipsis });
        label.end();
        if (s.editing) |id| s.textEditor(c, id);
        s.chat.progressBadge(s, c);
        box.end();
        s.commentMarkers(c);

        const one = s.doc.selection.items.len == 1;
        if (!one or s.doc.selection.items[0] != s.exporting) s.exporting = 0;
        const at = bar_at orelse return;
        const quick = island(c, "selection", at.x, at.y).row().size(at.w, at.h).itemsCenter().pr(3).roundedFull().layer(15);
        if (s.exporting != 0) s.scaleChoice(c) else {
            const arrange = ui.div(c).grow();
            panels_mod.arrangeBar(c, &s.doc);
            arrange.end();
            if (iconButton(c, "ask-selection", chat_mod.icons.sparkle, "Ask AI about the selection (Ctrl J)", if (s.chat.open) .active else .normal)) {
                s.commitEdit();
                s.chat.show();
            }
        }
        if (iconButton(c, "export-png", icons.export_arrow, if (one) "Export PNG" else "Select one layer to export it as PNG", if (!one) .disabled else if (s.exporting != 0) .active else .normal)) {
            s.exporting = if (s.exporting != 0) 0 else s.doc.selection.items[0];
            c.changed = true;
        }
        if (iconButton(c, "properties", icons.settings, "Inspector (Shift+E)", if (s.inspector_open) .active else .normal)) s.toggleInspector(c);
        quick.end();
    }

    /// In the selection's bar, how many pixels a design unit to export the
    /// layer at. A click exports it; the shortcut takes the last one picked.
    /// The choice stays for another size, so that a second click doesn't
    /// land on an action of the bar it covers.
    fn scaleChoice(s: *App, c: *ui.Context) void {
        const choice = ui.div(c).grow().row().itemsCenter().gap(2).pl(14).pr(4);
        defer choice.end();
        const label = ui.div(c).grow();
        ui.text(c, "Export PNG", .{ .size = theme.font_size, .weight = .medium, .color = theme.text });
        label.end();
        for (1..4) |n| {
            const last = n == s.png_scale;
            ui.keyInt(c, n);
            const b = ui.div(c).size(36, 26).rounded(8).center().hover(theme.hover_bg);
            defer b.end();
            if (last) _ = b.bg(theme.input_bg);
            ui.text(c, c.print("{d}×", .{n}), .{ .size = theme.font_size, .weight = if (last) .medium else .regular, .color = if (last) theme.text else theme.muted });
            _ = b.tooltip(c.print("{d} pixel{s} per unit{s}", .{ n, if (n == 1) "" else "s", if (!last) "" else if (@import("builtin").os.tag == .macos) " (⇧⌘E)" else " (Ctrl Shift E)" }), .{});
            if (!b.clicked()) continue;
            s.png_scale = @intCast(n);
            s.request(.export_png);
        }
    }

    /// A marker at the top-right corner of each shown layer, and of the
    /// artboard, with open comment threads: their count. A click selects
    /// the layer, or nothing for the artboard, and opens the inspector at
    /// its comments. Hidden while a gesture or text edit is under way.
    fn commentMarkers(s: *App, c: *ui.Context) void {
        if (s.markers_hidden or s.pressing or s.editing != null or s.doc.threads.count() == 0) return;
        const shows = s.doc.shown(c.alloc()) catch return;
        var it = s.doc.threads.iterator();
        while (it.next()) |kv| {
            const id = kv.key_ptr.*;
            var open: usize = 0;
            var first: []const u8 = "";
            for (kv.value_ptr.*) |t| if (!t.resolved()) {
                if (open == 0) first = t.comments[0].text;
                open += 1;
            };
            if (open == 0) continue;
            const box: canvas.Rect = if (id == Document.artboard)
                .{ .x = 0, .y = 0, .w = s.doc.width, .h = s.doc.height }
            else blk: {
                const i = s.doc.indexOf(id) orelse continue;
                if (!shows[i]) continue;
                const sh = s.doc.shapes.items[i];
                break :blk .{ .x = sh.x, .y = sh.y, .w = sh.w, .h = sh.h };
            };
            const r = s.cv.rectToScreen(box);
            const size: f32 = 22;
            const x = r.x + r.w - size / 2;
            const y = r.y - size / 2;
            // Off the canvas, the marker would float over the toolbar.
            if (x + size < s.workspace.x or x > s.workspace.x + s.workspace.w or y + size < theme.toolbar_height + theme.margin or y > c.size.h) continue;
            ui.keyInt(c, @as(u64, id) + 1);
            const pin = ui.div(c).fixed().offset(x, y).size(size, size).layer(14).occlude().center().roundedFull()
                .bg(theme.accent).border(Color.white).borderW(2).shadowSm();
            const hit = pin.interaction();
            ui.text(c, c.print("{d}", .{open}), .{ .size = 11, .weight = .semibold, .color = .white });
            const line = first[0 .. std.mem.findScalar(u8, first, '\n') orelse first.len];
            _ = pin.tooltip(if (open == 1) c.print("1 open thread: {s}", .{line}) else c.print("{d} open threads: {s}", .{ open, line }), .{});
            pin.end();
            if (hit.clicked) {
                s.commitEdit();
                if (id == Document.artboard) s.doc.clearSelection() else s.doc.select(id) catch {};
                if (!s.inspector_open) s.toggleInspector(c);
                s.panels.show_comments = true;
                c.animationFrame();
            }
        }
    }

    /// Where the bar of actions for the selection goes: under it, or above
    /// it near the bottom; null while it would be in the way or off screen.
    fn selectionBarAt(s: *const App, c: *const ui.Context, fb: canvas.Feedback) ?ui.Rect {
        if (s.pressing or s.editing != null or s.cv.space or s.cv.tool != .select) return null;
        const selection = fb.selection orelse return null;
        const width = 294;
        const left = s.workspace.x + 64;
        const right = s.workspace.x + s.workspace.w - theme.margin;
        if (right - left < width or selection.x > right or selection.x + selection.w < left) return null;
        const x = std.math.clamp(selection.x + (selection.w - width) / 2, left, right - width);
        const below = selection.y + selection.h + 10;
        const y = if (below < c.size.h - 100) below else selection.y - 46;
        if (y < 64 or y > c.size.h - 100) return null;
        return .{ .x = x, .y = y, .w = width, .h = 36 };
    }

    fn mods(s: *const App, c: *const ui.Context) canvas.Mods {
        return .{ .shift = c.input.shift, .alt = c.input.alt, .ctrl = c.input.ctrl or c.input.cmd, .space = s.cv.space };
    }

    fn pointer(s: *App, c: *ui.Context, inside: bool) void {
        const in = &c.input;
        const pos: Vec2 = .{ .x = in.mouse.x, .y = in.mouse.y };
        const m = s.mods(c);
        var changed = false;

        if (in.pointer_cancelled and s.pressing) {
            s.pressing = false;
            s.cv.cancel(&s.doc);
            changed = true;
        } else if (in.pressed and inside and !in.secondary) {
            s.status_len = 0;
            s.exporting = 0;
            s.commitEdit();
            const button: canvas.Button = switch (in.button) {
                .left => .left,
                .middle => .middle,
                .right => .right,
            };
            if (button == .left and !m.space and in.click_count >= 2) {
                s.cv.doubleClick(&s.doc, pos);
            } else {
                s.cv.pointerDown(&s.doc, pos, button, m) catch s.failed(null, "Out of memory", .{});
                if (s.cv.gesture == .pan) s.fitted = false;
                s.pressing = true;
            }
            changed = true;
        } else if (in.released and s.pressing) {
            s.pressing = false;
            s.cv.pointerUp(&s.doc, pos, m) catch s.failed(null, "Out of memory", .{});
            changed = true;
        } else if (in.mouse.x != s.last_mouse.x or in.mouse.y != s.last_mouse.y) {
            if (inside or s.pressing) {
                s.cv.pointerMove(&s.doc, pos, m) catch {};
                changed = true;
            }
        }
        s.last_mouse = in.mouse;

        if (inside and (in.scroll.x != 0 or in.scroll.y != 0)) {
            const k: f32 = if (in.precise) 1 else 40;
            s.cv.wheel(pos, -in.scroll.x * k, -in.scroll.y * k, m);
            s.fitted = false;
            changed = true;
        }
        if (inside and in.zoom != 1) {
            s.cv.pinch(pos, in.zoom);
            s.fitted = false;
            changed = true;
        }
        if (changed) c.changed = true;
    }

    fn startEdit(s: *App, id: Id) void {
        s.commitEdit();
        const shape = s.doc.find(id) orelse return;
        s.editing = id;
        s.cv.edit_text = id;
        s.text_buf.set(shape.text);
        s.text_buf.want_selection = .{ 0, shape.text.len };
        s.text_buf.focus();
    }

    /// Writes the field's text to the shape (one undo step) and closes it.
    /// An emptied text shape is removed, as design tools do.
    pub fn commitEdit(s: *App) void {
        const id = s.editing orelse return;
        s.editing = null;
        s.cv.edit_text = null;
        const t = s.text_buf.text();
        const shape = s.doc.find(id) orelse return;
        if (std.mem.trim(u8, t, " \t\r\n").len == 0) {
            s.doc.remove(id) catch {};
        } else if (!std.mem.eql(u8, t, shape.text)) {
            s.doc.setText(id, t) catch s.failed(null, "Couldn't change the text: out of memory", .{});
        }
    }

    fn textEditor(s: *App, c: *ui.Context, id: Id) void {
        const shape = s.doc.find(id) orelse {
            s.editing = null;
            return;
        };
        const r = s.cv.rectToScreen(.{ .x = shape.x, .y = shape.y, .w = shape.w, .h = shape.h });
        const size = std.math.clamp(shape.font_size * s.cv.zoom, 8, 160);
        const box = ui.div(c).absolute().offset(r.x - 4, r.y - 4).layer(10).rounded(4)
            .bg(theme.panel_bg).border(theme.accent).borderW(1.5).shadowMd().px(4).py(2);
        defer box.end();
        const res = ui.textField(c, &s.text_buf, .{
            .width = .{ .px = @max(r.w, 60) },
            .size = size,
            .bare = true,
            .color = theme.text,
        });
        if (res.submitted) {
            s.commitEdit();
            c.changed = true;
        }
    }

    // ---- keys -------------------------------------------------------------

    fn keys(s: *App, c: *ui.Context) void {
        const Key = ui.Shortcut;
        if (c.shortcut(.{ .key = 's', .cmd = true })) s.request(.save);
        if (c.shortcut(.{ .key = 's', .cmd = true, .shift = true })) s.request(.save_as);
        if (c.shortcut(.{ .key = 'o', .cmd = true })) s.request(.open);
        if (c.shortcut(.{ .key = 'n', .cmd = true })) s.request(.new);
        if (c.shortcut(.{ .key = 'e', .cmd = true })) s.request(.export_svg);
        if (c.shortcut(.{ .key = 'e', .cmd = true, .shift = true })) s.request(.export_png);
        if (c.shortcut(.{ .key = 'k', .cmd = true })) s.findAnywhere();
        if (c.shortcut(.{ .key = 'j', .cmd = true })) s.toggleChat();
        if (c.shortcut(.{ .key = '0', .cmd = true })) s.zoomBy(1 / s.cv.zoom);
        if (c.shortcut(.{ .key = '1', .cmd = true })) s.fitted = true;
        if (c.shortcut(.{ .key = '=', .cmd = true }) or c.shortcut(.{ .key = '+', .cmd = true })) s.zoomBy(1.25);
        if (c.shortcut(.{ .key = '-', .cmd = true })) s.zoomBy(1.0 / 1.25);
        // The next and previous page, as tabs switch in browsers.
        if (c.shortcut(.{ .key = Key.page_down, .cmd = true }) and s.doc.page + 1 < s.doc.pageCount()) s.showPage(s.doc.page + 1);
        if (c.shortcut(.{ .key = Key.page_up, .cmd = true }) and s.doc.page > 0) s.showPage(s.doc.page - 1);

        // Plain keys don't reach the design behind the search.
        if (s.search.open) {
            if (plainKey(c, Key.escape, false)) s.search.close(c);
            return;
        }
        if (s.editing != null) {
            if (plainKey(c, Key.escape, false)) s.commitEdit();
            return;
        }
        // Plain keys belong to a focused field (the inspector's).
        if (ui.focusedId(c) != 0) return;
        if (c.shortcut(.{ .key = 'z', .cmd = true })) s.undo();
        if (c.shortcut(.{ .key = 'z', .cmd = true, .shift = true }) or c.shortcut(.{ .key = 'y', .cmd = true })) s.redo();
        if (c.shortcut(.{ .key = 'a', .cmd = true })) s.doc.selectAll() catch {};
        if (c.shortcut(.{ .key = 'd', .cmd = true })) s.doc.duplicateSelection() catch {};
        if (plainKey(c, 's', true)) s.toggleLayers(c);
        if (plainKey(c, 'e', true)) s.toggleInspector(c);
        if (plainKey(c, 'g', true)) s.toggleChanges();
        if (plainKey(c, 'c', true)) s.markers_hidden = !s.markers_hidden;
        if (plainKey(c, 'v', false)) s.chooseTool(.select);
        if (plainKey(c, 'r', false)) s.chooseTool(.rect);
        if (plainKey(c, 'o', false) or plainKey(c, 'e', false)) s.chooseTool(.ellipse);
        if (plainKey(c, 't', false)) s.chooseTool(.text);
        if (plainKey(c, Key.backspace, false) or plainKey(c, Key.forward_delete, false))
            s.cv.deleteSelection(&s.doc) catch {};
        if (plainKey(c, Key.escape, false)) {
            if (s.pressing) {
                s.pressing = false;
                s.cv.cancel(&s.doc);
            } else if (s.exporting != 0) {
                s.exporting = 0;
            } else if (s.changes_open) {
                s.changes_open = false;
            } else {
                s.doc.clearSelection();
                s.chooseTool(.select);
            }
        }
        if (plainKey(c, Key.enter, false)) if (s.doc.primarySelected()) |p| if (p.kind == .text) s.startEdit(p.id);
        // F2 renames the selected layer in its row, as files are renamed.
        if (c.input.key == .f2 and !(c.input.cmd or c.input.ctrl or c.input.alt or c.input.shift)) if (s.doc.primarySelected()) |p| {
            c.input.key = null;
            if (!s.layers_open) s.toggleLayers(c);
            s.panels.rename(&s.doc, p.id);
        };
        inline for (.{ .{ Key.left, -1, 0 }, .{ Key.right, 1, 0 }, .{ Key.up, 0, -1 }, .{ Key.down, 0, 1 } }) |a| {
            if (plainKey(c, a[0], false)) s.cv.nudge(&s.doc, a[1], a[2]) catch {};
            if (plainKey(c, a[0], true)) s.cv.nudge(&s.doc, a[1] * 10, a[2] * 10) catch {};
        }
    }

    pub fn undo(s: *App) void {
        if (s.pressing) return;
        s.commitEdit();
        _ = s.doc.undo() catch {};
    }

    pub fn redo(s: *App) void {
        if (s.pressing) return;
        s.commitEdit();
        _ = s.doc.redo() catch {};
    }

    /// Pans the canvas so layer `id` sits in the middle of the room
    /// between the panels, at the same zoom. The design doesn't change.
    fn centerOn(s: *App, id: Id) void {
        const shape = s.doc.find(id) orelse return;
        s.fitted = false;
        const middle: Vec2 = .{ .x = s.workspace.x + s.workspace.w / 2, .y = s.workspace.h / 2 };
        const at: Vec2 = .{ .x = shape.x + shape.w / 2, .y = shape.y + shape.h / 2 };
        s.cv.pan = middle.sub(at.scale(s.cv.zoom));
    }

    /// Fits the artboard in the workspace, with extra clearance for the
    /// tool strip, artboard label and bottom bar.
    fn fit(s: *App) void {
        const area = s.workspace.inset(.xy(20, 40));
        s.cv.fitArtboard(&s.doc, .{ .x = area.w, .y = area.h });
        s.cv.pan = s.cv.pan.add(.{ .x = area.x, .y = area.y });
    }

    fn zoomBy(s: *App, factor: f32) void {
        s.fitted = false;
        s.cv.zoomAt(.{ .x = s.workspace.x + s.workspace.w / 2, .y = s.workspace.h / 2 }, factor);
    }

    // ---- pages ------------------------------------------------------------

    /// Shows page `i` where it was last left, or with its artboard fitted
    /// the first time. What is being typed is kept first; a reply the AI
    /// chat was asked about the page left isn't applied to this one.
    pub fn showPage(s: *App, i: usize) void {
        if (i >= s.doc.pageCount() or i == s.doc.page) return;
        s.commitEdit();
        s.panels.endSession(&s.doc);
        if (s.pressing) {
            s.pressing = false;
            s.cv.cancel(&s.doc);
        }
        s.views.put(s.gpa, s.doc.pageId(s.doc.page), .{ .pan = s.cv.pan, .zoom = s.cv.zoom, .fitted = s.fitted }) catch {};
        s.doc.showPage(i);
        s.design += 1;
        s.cv = .{ .tool = s.cv.tool };
        s.fitted = true;
        if (s.views.get(s.doc.pageId(i))) |v| {
            s.cv.pan = v.pan;
            s.cv.zoom = v.zoom;
            s.fitted = v.fitted;
        }
        s.panels.renaming = 0;
    }

    /// Adds a page after the last, shows it and names it in Layers.
    pub fn addPage(s: *App) void {
        s.commitEdit();
        var buf: [32]u8 = undefined;
        const i = s.doc.addPage(s.doc.newPageName(&buf)) catch |e| return s.failed(null, "Couldn't add a page: {t}", .{e});
        s.showPage(i);
        s.layers_open = true;
        s.panels.renamePage(&s.doc, i);
    }

    /// Deletes page `id` with everything on it, after asking: there is no
    /// undo for it. The page before it shows when it was shown.
    fn removePage(s: *App, id: u32) void {
        const i = s.doc.pageIndex(id) orelse return;
        if (s.doc.pageCount() < 2) return;
        var title_buf: [160]u8 = undefined;
        const r = s.dialogs.message(.{
            .title = std.mem.print(&title_buf, "Delete the page “{s}”?", .{s.doc.pageName(i)}) catch "Delete this page?",
            .detail = "Its layers and comments go with it, and this can't be undone. The file keeps it until you save.",
            .kind = .warning,
            .buttons = &.{ "Delete Page", "Cancel" },
        });
        if (r.button != 0) return;
        s.deletePage(id) catch |e| s.failed(null, "Couldn't delete the page: {t}", .{e});
    }

    /// Deletes page `id` with everything on it, without asking; the page
    /// before it shows when it was shown.
    pub fn deletePage(s: *App, id: u32) document.Document.PageError!void {
        const i = s.doc.pageIndex(id) orelse return;
        if (s.doc.pageCount() < 2) return error.LastPage;
        if (i == s.doc.page) s.showPage(if (i > 0) i - 1 else 1);
        var name_buf: [64]u8 = undefined;
        const name = std.mem.print(&name_buf, "{s}", .{s.doc.pageName(i)}) catch "the page";
        try s.doc.removePage(i);
        _ = s.views.remove(id);
        s.panels.renaming_page = null;
        s.setStatus("Deleted {s}", .{name});
    }

    // ---- files ------------------------------------------------------------

    /// Runs `a` after this frame: system dialogs must not open while a
    /// frame is being built.
    pub fn request(s: *App, a: Action) void {
        s.commitEdit();
        s.pending = a;
        nanoui.App.after(0, s, runPending);
    }

    fn runPending(ctx: ?*anyopaque) callconv(.c) void {
        const s: *App = @ptrCast(@alignCast(ctx));
        const a = s.pending orelse return;
        s.pending = null;
        s.modal = true;
        s.perform(a);
        s.modal = false;
        if (s.window) |w| w.redraw();
    }

    /// Draws the design in mode `name`, "" for its tokens' own values: the
    /// edits so far and the new mode are written into the source and read
    /// back, so every token takes that mode's value. The view stays where
    /// it is; undo starts afresh.
    pub fn switchMode(s: *App, name: []const u8) void {
        s.commitEdit();
        s.panels.endSession(&s.doc);
        var out: std.Io.Writer.Allocating = .init(s.gpa);
        defer out.deinit();
        s.source.setMode(name) catch |e| return s.failed(null, "Couldn't switch modes: {t}", .{e});
        storage.save(&s.doc, s.source, &out.writer) catch |e| return s.failed(null, "Couldn't switch modes: {t}", .{e});
        const opened = (if (s.path) |p| storage.openAt(s.io, s.gpa, out.written(), p, null) else storage.open(s.gpa, out.written(), null)) catch |e|
            return s.failed(null, "Couldn't switch modes: {t}", .{e});
        const keep_view = s.cv;
        const keep_fitted = s.fitted;
        const keep_page = s.doc.page;
        const path = if (s.path) |p| s.gpa.dupe(u8, p) catch null else null;
        defer if (path) |p| s.gpa.free(p);
        s.replaceDocument(opened, path);
        if (keep_page < s.doc.pageCount()) s.doc.showPage(keep_page);
        s.cv = keep_view;
        s.fitted = keep_fitted;
        // The file on disk is still in the mode it was saved in.
        s.saved_revision = std.math.maxInt(u64);
        s.setStatus("Showing {s}", .{if (name.len == 0) "the default mode" else name});
    }

    /// Runs the file action `a` now, dialogs and all; `request` runs it
    /// after the frame.
    pub fn perform(s: *App, a: Action) void {
        switch (a) {

            .new => {
                if (!s.confirmDiscard()) return;
                const src = storage.newSource(s.gpa) catch |e| return s.failed(null, "Couldn't start a new design: {t}", .{e});
                s.replaceDocument(.{ .doc = Document.init(s.gpa), .source = src }, null);
                s.setStatus("New design", .{});
            },
            .open => {
                if (!s.confirmDiscard()) return;
                const paths = s.dialogs.open(s.gpa, .{
                    .title = "Open Design",
                    .filters = &.{
                        .{ .name = "Designs", .extensions = &(storage.dialog_extensions ++ .{fig_import.extension[1..]}) },
                        .{ .name = "kann-was design", .extensions = &storage.dialog_extensions },
                        .{ .name = "Figma file", .extensions = &.{fig_import.extension[1..]} },
                    },
                }) catch |e| return s.failed(null, "Couldn't show the open dialog: {t}", .{e});
                const list = paths orelse return;
                defer {
                    for (list) |p| s.gpa.free(p);
                    s.gpa.free(list);
                }
                if (list.len == 0) return;
                if (fig_import.isFigPath(list[0])) s.importFig(list[0], true) else s.openPath(list[0]);
            },
            .save => if (s.path) |p| s.saveTo(p) else s.perform(.save_as),
            .save_as => {
                var name_buf: [128]u8 = undefined;
                // A design saved as .kannwas keeps that extension; others get .kw.
                const ext = if (s.path != null and std.mem.endsWith(u8, s.path.?, storage.legacy_extension)) storage.legacy_extension else storage.extension;
                const name = std.mem.print(&name_buf, "{s}{s}", .{ stem(s.fileName()), ext }) catch "Untitled" ++ storage.extension;
                const path = (s.dialogs.save(s.gpa, .{
                    .title = "Save Design",
                    .name = name,
                    .filters = &.{.{ .name = "kann-was design", .extensions = &storage.dialog_extensions }},
                }) catch |e| return s.failed(null, "Couldn't show the save dialog: {t}", .{e})) orelse return;
                defer s.gpa.free(path);
                s.saveTo(path);
            },
            .export_svg => {
                var name_buf: [128]u8 = undefined;
                const name = std.mem.print(&name_buf, "{s}.svg", .{stem(s.fileName())}) catch "Untitled.svg";
                const path = (s.dialogs.save(s.gpa, .{
                    .title = "Export SVG",
                    .name = name,
                    .filters = &.{.{ .name = "SVG image", .extensions = &.{"svg"} }},
                }) catch |e| return s.failed(null, "Couldn't show the export dialog: {t}", .{e})) orelse return;
                defer s.gpa.free(path);
                s.exportSvg(path);
            },
            .export_png => {
                if (s.doc.selection.items.len != 1) return s.setStatus("Select one layer to export it as PNG", .{});
                const layer = s.doc.primarySelected() orelse return;
                const id = layer.id;
                var name_buf: [128]u8 = undefined;
                const path = (s.dialogs.save(s.gpa, .{
                    .title = "Export PNG",
                    .name = pngName(&name_buf, layer.name),
                    .filters = &.{.{ .name = "PNG image", .extensions = &.{"png"} }},
                }) catch |e| return s.failed(null, "Couldn't show the export dialog: {t}", .{e})) orelse return;
                defer s.gpa.free(path);
                s.exportPng(id, path);
            },
            .commit => s.commitDesign(),
            .remove_page => s.removePage(s.page_to_remove),
            .start_tracking => {
                const path = s.path orelse return;
                const folder = std.Io.Dir.path.dirname(path) orelse ".";
                var detail_buf: [400]u8 = undefined;
                const r = s.dialogs.message(.{
                    .title = "Start tracking this folder with git?",
                    .detail = std.mem.print(&detail_buf, "kann-was creates a git repository in {s}. Nothing is added or committed until you commit.", .{folder}) catch "kann-was creates a git repository in the design's folder.",
                    .buttons = &.{ "Cancel", "Start Tracking" },
                });
                if (r.button != 1) return;
                var diag: git.Diagnostics = .{};
                git.startTracking(s.git_io, s.gpa, path, &diag) catch |e| {
                    s.refreshChanges();
                    return s.changes.fail("Couldn't start tracking", e, &diag);
                };
                s.refreshChanges();
                s.setStatus("Tracking {s} with git", .{std.Io.Dir.path.basename(folder)});
            },
        }
    }

    /// Commits the saved design, and only it, with the panel's message.
    /// Unsaved edits stay out of it: the panel asks to save first.
    pub fn commitDesign(s: *App) void {
        const path = s.path orelse return;
        if (s.dirty()) return s.changes.note(true, "Save first: a commit takes the saved design.", .{});
        var diag: git.Diagnostics = .{};
        const done = git.commit(s.git_io, s.gpa, path, s.changes.messageText(), &diag) catch |e| {
            s.refreshChanges();
            return s.changes.fail("Couldn't commit", e, &diag);
        };
        s.changes.message.clear();
        s.refreshChanges();
        s.changes.note(false, "Committed {s}", .{done.short()});
        s.setStatus("Committed {s} as {s}", .{ std.Io.Dir.path.basename(path), done.short() });
    }

    fn confirmDiscard(s: *App) bool {
        if (!s.dirty()) return true;
        const r = s.dialogs.message(.{
            .title = "Discard unsaved changes?",
            .detail = "Your changes to this design will be lost.",
            .kind = .warning,
            .buttons = &.{ "Discard", "Cancel" },
        });
        return r.button == 0;
    }

    pub fn replaceDocument(s: *App, opened: storage.Opened, path: ?[]const u8) void {
        s.chat.designChanged(s.gpa);
        s.design += 1;
        s.editing = null;
        s.pressing = false;
        s.panels.deinit(s.gpa);
        s.doc.deinit();
        s.doc = opened.doc;
        s.source.destroy();
        s.source = opened.source;
        s.cv = .{};
        s.views.clearRetainingCapacity();
        s.saved_revision = s.doc.revision;
        s.setPath(path);
        if (s.import_name) |n| s.gpa.free(n);
        s.import_name = null;
        s.fitted = true;
        s.refreshChanges();
    }

    fn setPath(s: *App, path: ?[]const u8) void {
        const copy = if (path) |p| s.gpa.dupe(u8, p) catch null else null;
        if (s.path) |old| s.gpa.free(old);
        s.path = copy;
        // Another folder may have another git identity.
        s.author_known = false;
    }

    /// Who signs comments, asked of git once per design folder; "" when
    /// neither git nor the environment names anyone.
    fn authorName(s: *App) []const u8 {
        if (!s.author_known) {
            s.author_known = true;
            if (s.author) |a| s.gpa.free(a);
            s.author = git.userName(s.git_io, s.gpa, s.path) catch null;
            if (s.author == null) if (s.user_env) |u| {
                s.author = s.gpa.dupe(u8, u) catch null;
            };
        }
        return s.author orelse "";
    }

    /// Opens a file the system hands the editor, such as a design
    /// double-clicked in the Finder, as Open does: after asking to discard
    /// unsaved edits, and importing a Figma file.
    pub fn openFromSystem(s: *App, path: []const u8) void {
        if (!s.confirmDiscard()) return;
        if (fig_import.isFigPath(path)) s.importFig(path, true) else s.openPath(path);
        if (s.window) |w| w.redraw();
    }

    /// Opens a design, or imports a Figma file (see `importFig`).
    pub fn openPath(s: *App, path: []const u8) void {
        if (fig_import.isFigPath(path)) return s.importFig(path, false);
        var diag: storage.Diagnostics = .{};
        const opened = storage.openFile(s.io, s.gpa, path, &diag) catch |e| {
            const name = std.Io.Dir.path.basename(path);
            var buf: [160]u8 = undefined;
            var why: std.Io.Writer = .fixed(&buf);
            storage.printReason(&why, e, &diag) catch {};
            storage.printWhere(&why, &diag) catch {};
            return s.failed(path, "Couldn't open {s}: {s}", .{ name, why.buffered() });
        };
        s.replaceDocument(opened, path);
        s.authorize(path);
        s.setStatus("Opened {s}", .{std.Io.Dir.path.basename(path)});
    }

    /// Imports the Figma file at `path` as a new, unsaved design, which
    /// saving writes to a `.kw` file the user chooses; the `.fig`
    /// stays as it was. What couldn't be kept goes to the status bar and
    /// the comments at the top of the design, and with `show_notes` also
    /// to a dialog.
    pub fn importFig(s: *App, path: []const u8, show_notes: bool) void {
        const name = std.Io.Dir.path.basename(path);
        var im = fig_import.importFile(s.io, s.gpa, path) catch |e| {
            var buf: [120]u8 = undefined;
            var why: std.Io.Writer = .fixed(&buf);
            fig_import.printReason(&why, e) catch {};
            return s.failed(path, "Couldn't import {s}: {s}", .{ name, why.buffered() });
        };
        defer im.arena.deinit();
        s.replaceDocument(im.opened, null);
        // Unsaved until saved: no revision of the import is the saved one.
        s.saved_revision = std.math.maxInt(u64);
        s.import_name = s.gpa.dupe(u8, name) catch null;
        const losses = im.report.lossCount();
        if (losses == 0)
            s.setStatus("Imported {s}. Save it as a kann-was design.", .{name})
        else
            s.setStatus("Imported {s}. {d} {s} couldn't be kept; the notes are at the top of the design.", .{ name, losses, if (losses == 1) "kind of thing" else "kinds of things" });
        if (!show_notes) return;
        var detail: std.Io.Writer.Allocating = .init(s.gpa);
        defer detail.deinit();
        im.report.writeSummary(&detail.writer) catch return;
        detail.writer.writeAll(" Save it as a kann-was design; the Figma file stays unchanged.\n\n") catch return;
        im.report.writeNotes(&detail.writer) catch return;
        var title_buf: [160]u8 = undefined;
        _ = s.dialogs.message(.{
            .title = std.mem.print(&title_buf, "Imported {s}", .{name}) catch "Imported a Figma file",
            .detail = std.mem.trimEnd(u8, detail.written(), "\n"),
        });
    }

    pub fn saveTo(s: *App, path: []const u8) void {
        // Saving never replaces a Figma file, such as the one imported.
        if (fig_import.isFigPath(path)) return s.setStatus("Choose a name ending in {s}: kann-was doesn't write Figma files", .{storage.extension});
        s.trySave(path) catch |e|
            return s.failed(path, "Couldn't save {s}: {t}", .{ std.Io.Dir.path.basename(path), e });
        s.setStatus("Saved {s}", .{std.Io.Dir.path.basename(path)});
    }

    /// Saves to `path`, which becomes the design's file.
    pub fn trySave(s: *App, path: []const u8) storage.SaveError!void {
        s.commitEdit();
        try storage.saveToFile(s.io, s.gpa, &s.doc, s.source, path);
        s.saved_revision = s.doc.revision;
        if (s.path == null or !std.mem.eql(u8, s.path.?, path)) s.setPath(path);
        s.authorize(path);
        s.refreshChanges();
    }

    pub fn exportSvg(s: *App, path: []const u8) void {
        s.commitEdit();
        writeSvg(s.io, s.gpa, &s.doc, path) catch |e|
            return s.failed(path, "Couldn't export {s}: {t}", .{ std.Io.Dir.path.basename(path), e });
        s.setStatus("Exported {s}", .{std.Io.Dir.path.basename(path)});
    }

    /// Writes layer `id` with everything in it to a PNG at `path`.
    pub fn exportPng(s: *App, id: Id, path: []const u8) void {
        s.commitEdit();
        const size = writePng(s.io, s.gpa, &s.doc, id, s.png_scale, path) catch |e|
            return s.failed(path, "Couldn't export {s}: {t}", .{ std.Io.Dir.path.basename(path), e });
        s.setStatus("Exported {s} ({d} × {d})", .{ std.Io.Dir.path.basename(path), size[0], size[1] });
    }
};

/// A key pressed without ⌘, Ctrl or ⌥, however the platform delivers it:
/// offered as a shortcut, or (on Linux) as a named key or typed text.
/// Taken, it is cleared, so the frame's rebuild passes don't see it again.
fn plainKey(c: *ui.Context, code: u21, shift: bool) bool {
    if (c.shortcut(.{ .key = code, .shift = shift })) return true;
    const in = &c.input;
    if (in.cmd or in.ctrl or in.alt) return false;
    // GTK can commit the capital letter before it reports the Shift modifier.
    const capital = in.chars.len == 1 and std.ascii.isUpper(in.chars[0]);
    if (in.shift != shift and !(shift and capital)) return false;
    if (in.key) |k| if (namedCode(k) == code) {
        in.key = null;
        c.changed = true;
        return true;
    };
    if (code < 128 and in.chars.len == 1 and std.ascii.toLower(in.chars[0]) == code) {
        in.chars = "";
        c.changed = true;
        return true;
    }
    return false;
}

fn namedCode(k: anytype) ?u21 {
    const Key = ui.Shortcut;
    return switch (k) {
        .backspace => Key.backspace,
        .delete => Key.forward_delete,
        .left => Key.left,
        .right => Key.right,
        .up => Key.up,
        .down => Key.down,
        .enter => Key.enter,
        .escape => Key.escape,
        else => null,
    };
}

/// Whether `p` is on its way from the selection to the bar of actions at
/// `bar`: past the selection's edge, within the box spanning both, which
/// holds every straight path between them, or a little around the bar.
fn approaching(selection: canvas.Rect, bar_at: ui.Rect, p: Vec2) bool {
    if (selection.contains(p)) return false;
    const slack = 16;
    const around: canvas.Rect = .{ .x = bar_at.x - slack, .y = bar_at.y - slack, .w = bar_at.w + 2 * slack, .h = bar_at.h + 2 * slack };
    return around.merge(selection).contains(p);
}

fn stem(name: []const u8) []const u8 {
    const ext = std.Io.Dir.path.extension(name);
    return name[0 .. name.len - ext.len];
}

/// The file a layer named `layer` is exported to, without what a file's
/// name can't hold on every system.
fn pngName(buf: []u8, layer: []const u8) []const u8 {
    const name = std.mem.print(buf, "{s}.png", .{layer}) catch return "Untitled.png";
    cleanFileName(name);
    return name;
}

/// Puts a - for each character that a file's name can't hold on every
/// system.
pub fn cleanFileName(name: []u8) void {
    for (name) |*ch| if (std.ascii.isControl(ch.*) or std.mem.findScalar(u8, "/\\:*?\"<>|", ch.*) != null) {
        ch.* = '-';
    };
}

const Color = ui.Color;

const ai_button_width: f32 = 96;

/// How a page was last looked at.
const PageView = struct { pan: Vec2, zoom: f32, fitted: bool };

fn island(c: *ui.Context, key: []const u8, x: f32, y: f32) ui.Div {
    ui.key(c, key);
    return ui.div(c).fixed().offset(x, y).layer(30).occlude().rounded(16).bg(theme.panel_bg).border(theme.border).borderW(1).shadows(&theme.shadows);
}

fn bar(c: *ui.Context, key: []const u8, x: f32, y: f32) ui.Div {
    return island(c, key, x, y).row().h(theme.toolbar_height).px(6).gap(3).itemsCenter();
}

fn icon(c: *ui.Context, key: []const u8, bytes: []const u8, color: Color) void {
    _ = ui.svg(c, .{ .key = key, .bytes = bytes, .size = 20, .color = color });
}

fn iconButton(c: *ui.Context, key: []const u8, icon_svg: []const u8, tip: []const u8, state: enum { normal, active, disabled }) bool {
    ui.key(c, key);
    const b = ui.div(c).size(32, 32).rounded(9).center().tooltip(tip, .{});
    defer b.end();
    if (state == .active) _ = b.bg(theme.input_bg);
    if (state != .disabled) _ = b.hover(theme.hover_bg);
    icon(c, key, icon_svg, switch (state) {
        .active => theme.text,
        .normal => theme.muted,
        .disabled => theme.muted.alpha(0.4),
    });
    return state != .disabled and b.clicked();
}

fn textButton(c: *ui.Context, label: []const u8, primary: bool) bool {
    ui.key(c, label);
    const b = ui.div(c).row().h(32).px(10).gap(4).rounded(8).center();
    if (primary) {
        _ = b.bg(theme.text).hover(Color.hex(0x293847)).shadowSm();
        icon(c, "export", icons.export_arrow, .white);
    } else _ = b.bg(theme.input_bg).hover(theme.hover_bg);
    ui.text(c, label, .{ .size = 13, .weight = .medium, .color = if (primary) .white else theme.text });
    const clicked = b.clicked();
    b.end();
    return clicked;
}

fn cursorFor(k: canvas.Cursor) ?ui.Cursor {
    return switch (k) {
        .default => .arrow,
        .move => .open_hand,
        .crosshair => .crosshair,
        .text => .text,
        .grab => .open_hand,
        .grabbing => .closed_hand,
        .resize_nwse, .resize_nesw => .crosshair,
        .resize_ns => .resize_up_down,
        .resize_ew => .resize_left_right,
    };
}

/// Toolbar icons, 24-unit line icons drawn in the toolbar's color.
/// How many comment threads in the design are open, on layers and the
/// artboard.
fn openThreads(doc: *const Document) usize {
    var n: usize = 0;
    var it = doc.threads.valueIterator();
    while (it.next()) |list| for (list.*) |t| {
        if (!t.resolved()) n += 1;
    };
    return n;
}

const icons = struct {
    const comment = head ++ "<path d='M4 5h16a1 1 0 0 1 1 1v10a1 1 0 0 1-1 1h-9l-5 4v-4H4a1 1 0 0 1-1-1V6a1 1 0 0 1 1-1z'/></svg>";
    const comment_off = head ++ "<path d='M4 5h16a1 1 0 0 1 1 1v10a1 1 0 0 1-1 1h-9l-5 4v-4H4a1 1 0 0 1-1-1V6a1 1 0 0 1 1-1z'/><path d='M3 3l18 18'/></svg>";
    const head = "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24' fill='none' stroke='currentColor' stroke-width='1.8' stroke-linecap='round' stroke-linejoin='round'>";
    const home = head ++ "<path d='M4 10L12 3l8 7v9a1 1 0 0 1-1 1h-5v-6h-4v6H5a1 1 0 0 1-1-1z'/></svg>";
    const folder = head ++ "<path d='M2 6a2 2 0 0 1 2-2h5l3 3h8a2 2 0 0 1 2 2v9a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2z'/></svg>";
    const layers = head ++ "<path d='M2 9l10-6 10 6-10 6zM6 12l-4 3 10 6 10-6-4-3'/></svg>";
    const inspector = head ++ "<rect x='3' y='4' width='18' height='16' rx='3'/><path d='M16 7v10'/></svg>";
    const settings = head ++ "<path d='M3 8h4m6 0h8M3 16h8m6 0h4'/><circle cx='10' cy='8' r='3'/><circle cx='14' cy='16' r='3'/></svg>";
    const export_arrow = head ++ "<path d='M6 18L18 6M7 6h11v11'/></svg>";
    const search = head ++ "<circle cx='10' cy='10' r='6.5'/><path d='M15 15l5 5'/></svg>";
    const hand = head ++ "<path d='M7 12V5a1.6 1.6 0 0 1 3.2 0v6-7.5a1.6 1.6 0 0 1 3.2 0V11 5a1.6 1.6 0 0 1 3.2 0v7-4a1.6 1.6 0 0 1 3.2 0v6a7 7 0 0 1-13 4L3 12a1.7 1.7 0 0 1 2.7-2z'/></svg>";
    const select = head ++ "<path d='M5 3l14 8-6.5 1.5L10 19z'/></svg>";
    const rect = head ++ "<rect x='4' y='5' width='16' height='14' rx='2'/></svg>";
    const ellipse = head ++ "<circle cx='12' cy='12' r='8'/></svg>";
    const text = head ++ "<path d='M5 6V4h14v2M12 4v16M9 20h6'/></svg>";
    const undo = head ++ "<path d='M9 14L4 9l5-5'/><path d='M4 9h10.5a5.5 5.5 0 0 1 0 11H11'/></svg>";
    const redo = head ++ "<path d='M15 14l5-5-5-5'/><path d='M20 9H9.5a5.5 5.5 0 0 0 0 11H13'/></svg>";
    const plus = head ++ "<path d='M12 5v14M5 12h14'/></svg>";
    const minus = head ++ "<path d='M5 12h14'/></svg>";
    const branch = head ++ "<circle cx='6' cy='5' r='2'/><circle cx='6' cy='19' r='2'/><circle cx='18' cy='7' r='2'/><path d='M6 7v10M18 9a7 7 0 0 1-7 7H6.5'/></svg>";
};

/// Writes layer `id`, or the whole page without it, as the fonts laid it out
/// last (`App.reflow`). Returns the picture's width and height in pixels.
pub fn writePng(io: std.Io, gpa: std.mem.Allocator, doc: *const Document, id: ?Id, scale: u8, path: []const u8) ![2]usize {
    const picture = try png.render(gpa, doc, id, @floatFromInt(scale));
    defer picture.deinit(gpa);
    const bytes = try png.encode(gpa, picture);
    defer gpa.free(bytes);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
    return .{ picture.width, picture.height };
}

pub fn writeSvg(io: std.Io, gpa: std.mem.Allocator, doc: *const Document, path: []const u8) !void {
    const bytes = try svg.allocPrint(gpa, doc);
    defer gpa.free(bytes);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
}
