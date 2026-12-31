//! The desktop editor's MCP server, on only when the editor starts with
//! `--mcp` (or `KANN_WAS_MCP=1`). `kann-was-cli terminal --mcp` runs it too.
//!
//! It listens on a Unix socket in a directory only this user can enter
//! (`mcp_socket.zig`); `kann-was-mcp` relays an MCP client's stdio to it.
//! Each client gets a thread that reads its messages and answers them with
//! `mcp.respond`. A tool call hops to the UI thread, waits there while the
//! user is mid-gesture or in a dialog, runs on the live document, redraws
//! the window, and hands the answer back. Closing the editor stops the
//! threads and removes the socket; so does Ctrl+C or a termination signal.
//!
//! The tools are the file tools here, which need the editor itself, then
//! the read tools of `mcp_read.zig` and the editing tools of `mcp_edit.zig`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = std.json;
const c = std.c;
const nanoui = @import("nanoui");
const App = @import("app.zig").App;
const document = @import("document.zig");
const storage = @import("storage.zig");
const svg = @import("svg.zig");
const mcp = @import("mcp.zig");
const mcp_socket = @import("mcp_socket.zig");
const mcp_tool = @import("mcp_tool.zig");
const Tool = mcp_tool.Tool;
const Result = mcp_tool.Result;

// ---- tools ------------------------------------------------------------------

const FileTool = struct {
    tool: Tool,
    run: *const fn (app: *App, arena: Allocator, args: json.Value) Allocator.Error!Result,
};

/// Every tool the server offers, in the order `tools/list` shows them.
pub const tools: []const Tool = blk: {
    var list: []const Tool = &.{};
    for (file_tools) |f| list = list ++ [_]Tool{f.tool};
    for (tool_modules) |m| list = list ++ m;
    for (list, 0..) |a, i| for (list[0..i]) |b| {
        if (std.mem.eql(u8, a.name, b.name)) @compileError("two MCP tools are named " ++ a.name);
    };
    break :blk list;
};

const tool_modules = [_][]const Tool{ @import("mcp_read.zig").tools, @import("mcp_edit.zig").tools };

/// Runs `tools[index]` on the UI thread, on the design the window shows.
pub fn dispatch(app: *App, arena: Allocator, index: usize, args: json.Value) Allocator.Error!Result {
    if (index < file_tools.len) {
        const result = try file_tools[index].run(app, arena, args);
        redraw(app);
        return result;
    }
    const tool = tools[index];
    if (!tool.read_only) app.settleForAgent();
    var live: mcp_tool.Live = .{
        .gpa = app.gpa,
        .doc = &app.doc,
        .source = app.source,
        .path = app.path,
        .saved_revision = app.saved_revision,
        .editing = app.editing,
        .editing_text = if (app.editing != null) app.text_buf.text() else "",
    };
    const result = try tool.call(&live, arena, args);
    if (!tool.read_only) redraw(app);
    return result;
}

fn redraw(app: *App) void {
    if (app.window) |w| w.redraw();
}

fn unused(_: *mcp_tool.Live, _: Allocator, _: json.Value) Allocator.Error!Result {
    return .{ .fail = "This tool runs in the editor" };
}

const discard_schema =
    \\"discard_unsaved":{"type":"boolean","description":"When the open design has unsaved changes: ask the user in the editor whether to discard them. Without it the call fails instead."}
;

const file_tools = [_]FileTool{
    .{ .run = listDesigns, .tool = .{
        .name = "list_designs",
        .title = "List design files",
        .description = "Lists the folders this agent may open, save and export designs in, the design files in them (.kw, and .kannwas from before .kw), and the design open in the editor. A folder is allowed once the user has opened or saved a design in it in this editor session. Paths are absolute.",
        .input_schema = "{\"type\":\"object\",\"properties\":{},\"additionalProperties\":false}",
        .output_schema =
        \\{"type":"object","properties":{"folders":{"type":"array","items":{"type":"string"}},"designs":{"type":"array","items":{"type":"string"}},"open":{"type":["string","null"]},"unsaved":{"type":"boolean"}},"required":["folders","designs","open","unsaved"]}
        ,
        .read_only = true,
        .call = unused,
    } },
    .{ .run = newDesign, .tool = .{
        .name = "new_design",
        .title = "Start a new design",
        .description = "Replaces the design in the editor with a new, empty, untitled one. Layer ids start afresh.",
        .input_schema = "{\"type\":\"object\",\"properties\":{" ++ discard_schema ++ "},\"additionalProperties\":false}",
        .read_only = false,
        .destructive = true,
        .call = unused,
    } },
    .{ .run = openDesign, .tool = .{
        .name = "open_design",
        .title = "Open a design file",
        .description = "Opens a design file (.kw or the older .kannwas) in the editor in place of the current design. The file must be in a folder list_designs reports. Layer ids start afresh. A file the editor can't open without losing something is refused with its line and reason, and the current design stays.",
        .input_schema = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"Absolute path of the .kw or .kannwas file\"}," ++ discard_schema ++ "},\"required\":[\"path\"],\"additionalProperties\":false}",
        .read_only = false,
        .destructive = true,
        .call = unused,
    } },
    .{ .run = saveDesign, .tool = .{
        .name = "save_design",
        .title = "Save the design",
        .description = "Saves the design in the editor as kannwas 2 text, merging changes into the file's tokens, components and nesting. Without a path it saves to the file the design came from. With a path, the design is saved there and that becomes its file; the path must end in .kw (or .kannwas, the older extension, for a file that already uses it) and be in a folder list_designs reports, and an existing file other than the design's own is only replaced with overwrite: true.",
        .input_schema = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"Absolute path of the .kw file to save to\"},\"overwrite\":{\"type\":\"boolean\",\"description\":\"Replace another existing file at path\"}},\"additionalProperties\":false}",
        .read_only = false,
        .idempotent = true,
        .call = unused,
    } },
    .{ .run = exportSvg, .tool = .{
        .name = "export_svg",
        .title = "Export as SVG",
        .description = "Renders the design, with unsaved changes, as SVG. Without a path it returns the SVG text. With a path it writes the file, which must end in .svg and be in a folder list_designs reports; an existing file is only replaced with overwrite: true.",
        .input_schema = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"Absolute path of the .svg file to write\"},\"overwrite\":{\"type\":\"boolean\",\"description\":\"Replace an existing file at path\"}},\"additionalProperties\":false}",
        .read_only = false,
        .idempotent = true,
        .call = unused,
    } },
    .{ .run = replaceDesign, .tool = .{
        .name = "replace_design",
        .title = "Replace the design with kannwas 2 source",
        .description = "Replaces the whole design in the editor with a design written in the kannwas 2 format (the text get_source returns, starting with the line `kannwas 2`). The design keeps its file, so save_design writes the new design there; until then it is unsaved. Source the editor can't open without losing something is refused with its line and reason, and the design stays. Layer ids start afresh. This can't be undone in the editor.",
        .input_schema = "{\"type\":\"object\",\"properties\":{\"source\":{\"type\":\"string\",\"description\":\"The complete design as kannwas 2 text\"}," ++ discard_schema ++ "},\"required\":[\"source\"],\"additionalProperties\":false}",
        .read_only = false,
        .destructive = true,
        .call = unused,
    } },
    .{ .run = showPage, .tool = .{
        .name = "show_page",
        .title = "Show a page",
        .description = "Shows another page of the design in the editor. A design can have several pages, each a canvas of its own with its own artboard, layers and undo; every other tool reads and edits the page shown. Name the page by its index from get_design's `pages`, or by its name. Returns the pages and the one shown.",
        .input_schema = "{\"type\":\"object\",\"properties\":{" ++ page_schema ++ "},\"required\":[\"page\"],\"additionalProperties\":false}",
        .output_schema = pages_output,
        .read_only = false,
        .idempotent = true,
        .call = unused,
    } },
    .{ .run = addPage, .tool = .{
        .name = "add_page",
        .title = "Add a page",
        .description = "Adds an empty page after the last one, with the shown page's artboard size and background, and shows it unless show is false. Without a name it is called \"Page N\". Names are unique among the design's pages and fit on one line. Adding a page is unsaved work but no undo step. Returns the pages and the one shown.",
        .input_schema = "{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\",\"minLength\":1},\"show\":{\"type\":\"boolean\",\"description\":\"Show the new page; true unless false\"}},\"additionalProperties\":false}",
        .output_schema = pages_output,
        .read_only = false,
        .call = unused,
    } },
    .{ .run = renamePage, .tool = .{
        .name = "rename_page",
        .title = "Rename a page",
        .description = "Renames a page, named by its index or its current name. The new name must fit on one line and no other page may have it. Renaming is unsaved work but no undo step. Returns the pages and the one shown.",
        .input_schema = "{\"type\":\"object\",\"properties\":{" ++ page_schema ++ ",\"name\":{\"type\":\"string\",\"minLength\":1}},\"required\":[\"page\",\"name\"],\"additionalProperties\":false}",
        .output_schema = pages_output,
        .read_only = false,
        .idempotent = true,
        .call = unused,
    } },
    .{ .run = deletePage, .tool = .{
        .name = "delete_page",
        .title = "Delete a page",
        .description = "Deletes a page with every layer and comment on it, after the user agrees in the editor; it can't be undone. The design's only page can't be deleted. Returns the pages and the one shown.",
        .input_schema = "{\"type\":\"object\",\"properties\":{" ++ page_schema ++ "},\"required\":[\"page\"],\"additionalProperties\":false}",
        .output_schema = pages_output,
        .read_only = false,
        .destructive = true,
        .call = unused,
    } },
};

const page_schema =
    \\"page":{"oneOf":[{"type":"integer","minimum":0},{"type":"string","minLength":1}],"description":"The page's index in get_design's pages, or its name"}
;

const pages_output =
    \\{"type":"object","properties":{"pages":{"type":"array","items":{"type":"string"}},"page":{"type":"integer"},"unsaved":{"type":"boolean"}},"required":["pages","page","unsaved"]}
;

/// The page the `page` argument names, or why it names none.
fn pageArg(app: *App, arena: Allocator, args: json.Value) Allocator.Error!union(enum) { index: usize, fail: []const u8 } {
    const doc = &app.doc;
    const v = (if (args == .object) args.object.get("page") else null) orelse return .{ .fail = "Pass page, a page's index or name" };
    switch (v) {
        .integer => |i| {
            if (i >= 0 and i < doc.pageCount()) return .{ .index = @intCast(i) };
            return .{ .fail = try arena.print("No page {d}: the design has {d} pages, from 0", .{ i, doc.pageCount() }) };
        },
        .string => |name| {
            for (0..doc.pageCount()) |i| if (std.mem.eql(u8, doc.pageName(i), name)) return .{ .index = i };
            return .{ .fail = try arena.print("No page is called \"{s}\"", .{name}) };
        },
        else => return .{ .fail = "page must be a page's index or name" },
    }
}

/// What the page tools report: every page's name and the one shown.
fn pagesResult(app: *App, arena: Allocator) Allocator.Error!Result {
    const names = try arena.alloc([]const u8, app.doc.pageCount());
    for (names, 0..) |*n, i| n.* = app.doc.pageName(i);
    return ok(arena, .{ .pages = names, .page = app.doc.page, .unsaved = app.dirty() });
}

fn pageNameError(arena: Allocator, e: document.Document.PageError, name: []const u8) Allocator.Error!Result {
    return .{ .fail = switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PageNameTaken => try arena.print("Another page is called \"{s}\"", .{name}),
        error.InvalidPageName => "A page name needs some text, on one line",
        error.LastPage => "The design's only page can't be deleted",
    } };
}

fn showPage(app: *App, arena: Allocator, args: json.Value) Allocator.Error!Result {
    const i = switch (try pageArg(app, arena, args)) {
        .index => |i| i,
        .fail => |f| return .{ .fail = f },
    };
    if (i != app.doc.page) {
        app.showPage(i);
        app.setStatus("An agent showed {s}", .{app.doc.pageName(i)});
    }
    return pagesResult(app, arena);
}

fn addPage(app: *App, arena: Allocator, args: json.Value) Allocator.Error!Result {
    app.settleForAgent();
    var buf: [32]u8 = undefined;
    const name = string(args, "name") orelse app.doc.newPageName(&buf);
    const i = app.doc.addPage(name) catch |e| return pageNameError(arena, e, name);
    const show = if (args == .object) if (args.object.get("show")) |v| v != .bool or v.bool else true else true;
    if (show) app.showPage(i);
    app.setStatus("An agent added {s}", .{app.doc.pageName(i)});
    return pagesResult(app, arena);
}

fn renamePage(app: *App, arena: Allocator, args: json.Value) Allocator.Error!Result {
    const i = switch (try pageArg(app, arena, args)) {
        .index => |i| i,
        .fail => |f| return .{ .fail = f },
    };
    const name = string(args, "name") orelse return .{ .fail = "Pass name, the page's new name" };
    app.doc.renamePage(i, name) catch |e| return pageNameError(arena, e, name);
    app.panels.renaming_page = null;
    return pagesResult(app, arena);
}

fn deletePage(app: *App, arena: Allocator, args: json.Value) Allocator.Error!Result {
    const i = switch (try pageArg(app, arena, args)) {
        .index => |i| i,
        .fail => |f| return .{ .fail = f },
    };
    if (app.doc.pageCount() < 2) return pageNameError(arena, error.LastPage, "");
    // Without a window there's nobody to ask.
    if (app.window == null) return .{ .fail = "Deleting a page needs the user's agreement, and the user can't be asked, so nothing was changed." };
    const id = app.doc.pageId(i);
    const title = try arena.print("Delete the page \u{201C}{s}\u{201D}?", .{app.doc.pageName(i)});
    app.modal = true;
    // The safe answer comes first: a dialog that can't show returns it.
    const answer = app.dialogs.message(.{
        .title = title,
        .detail = "An agent wants to delete this page. Its layers and comments go with it, and this can't be undone.",
        .kind = .warning,
        .buttons = &.{ "Keep Page", "Delete Page" },
    });
    app.modal = false;
    if (answer.button != 1) return .{ .fail = "The user kept the page, so nothing was changed." };
    app.settleForAgent();
    app.deletePage(id) catch |e| return pageNameError(arena, e, "");
    return pagesResult(app, arena);
}

fn listDesigns(app: *App, arena: Allocator, _: json.Value) Allocator.Error!Result {
    var designs: std.ArrayList([]const u8) = .empty;
    for (app.folders.items) |folder| {
        var dir = Io.Dir.openDirAbsolute(app.io, folder, .{ .iterate = true }) catch continue;
        defer dir.close(app.io);
        var it = dir.iterate();
        while (it.next(app.io) catch null) |entry| {
            if (entry.kind != .file or !storage.isDesignName(entry.name)) continue;
            try designs.append(arena, try std.Io.Dir.path.join(arena, &.{ folder, entry.name }));
        }
    }
    std.mem.sort([]const u8, designs.items, {}, lessThan);
    return ok(arena, .{ .folders = app.folders.items, .designs = designs.items, .open = app.path, .unsaved = app.dirty() });
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn newDesign(app: *App, arena: Allocator, args: json.Value) Allocator.Error!Result {
    if (try mayDiscard(app, arena, args, "start a new design")) |no| return no;
    const src = try storage.newSource(app.gpa);
    app.replaceDocument(.{ .doc = document.Document.init(app.gpa), .source = src }, null);
    app.setStatus("An agent started a new design", .{});
    return opened(app, arena);
}

fn openDesign(app: *App, arena: Allocator, args: json.Value) Allocator.Error!Result {
    const path = switch (try allowedPath(app, arena, args, .design, .read)) {
        .path => |p| p,
        .fail => |f| return .{ .fail = f },
    };
    var diag: storage.Diagnostics = .{};
    var design = storage.openFile(app.io, app.gpa, path, &diag) catch |e| return .{ .fail = try reason(arena, "Couldn't open", path, e, &diag) };
    if (try mayDiscard(app, arena, args, "open another design")) |no| {
        design.deinit();
        return no;
    }
    app.replaceDocument(design, path);
    app.setStatus("An agent opened {s}", .{std.Io.Dir.path.basename(path)});
    return opened(app, arena);
}

fn saveDesign(app: *App, arena: Allocator, args: json.Value) Allocator.Error!Result {
    const path = if (string(args, "path") == null) app.path orelse
        return .{ .fail = "This design has no file yet. Pass a path in a folder list_designs reports, or ask the user to save it once." } else switch (try allowedPath(app, arena, args, .design, .write)) {
        .path => |p| p,
        .fail => |f| return .{ .fail = f },
    };
    const owned = try arena.dupe(u8, path); // trySave may replace app.path
    app.trySave(owned) catch |e| return .{ .fail = try arena.print("Couldn't save {s}: {t}", .{ owned, e }) };
    app.setStatus("An agent saved {s}", .{std.Io.Dir.path.basename(owned)});
    return ok(arena, .{ .path = owned, .unsaved = false });
}

fn exportSvg(app: *App, arena: Allocator, args: json.Value) Allocator.Error!Result {
    app.commitEdit();
    const text = try svg.allocPrint(arena, &app.doc);
    if (string(args, "path") == null) return ok(arena, .{ .svg = text });
    const path = switch (try allowedPath(app, arena, args, .svg, .write)) {
        .path => |p| p,
        .fail => |f| return .{ .fail = f },
    };
    Io.Dir.cwd().writeFile(app.io, .{ .sub_path = path, .data = text }) catch |e|
        return .{ .fail = try arena.print("Couldn't export {s}: {t}", .{ path, e }) };
    app.setStatus("An agent exported {s}", .{std.Io.Dir.path.basename(path)});
    return ok(arena, .{ .path = path, .bytes = text.len });
}

fn replaceDesign(app: *App, arena: Allocator, args: json.Value) Allocator.Error!Result {
    const text = string(args, "source") orelse return .{ .fail = "Pass the design as source, kannwas 2 text" };
    var diag: storage.Diagnostics = .{};
    // Imports are read from beside the design's file.
    const read = if (app.path) |p| storage.openAt(app.io, app.gpa, text, p, &diag) else storage.open(app.gpa, text, &diag);
    var design = read catch |e| return .{ .fail = try reason(arena, "Couldn't read", "the source", e, &diag) };
    if (try mayDiscard(app, arena, args, "replace this design")) |no| {
        design.deinit();
        return no;
    }
    app.replaceDocument(design, app.path);
    // Unsaved until saved: no revision of the new document is the saved one.
    app.saved_revision = std.math.maxInt(u64);
    app.setStatus("An agent replaced the design", .{});
    return opened(app, arena);
}

/// What a tool that put another design in the editor reports.
fn opened(app: *App, arena: Allocator) Allocator.Error!Result {
    return ok(arena, .{
        .path = app.path,
        .unsaved = app.dirty(),
        .revision = app.doc.revision,
        .width = app.doc.width,
        .height = app.doc.height,
        .layers = app.doc.shapes.items.len,
    });
}

/// Null when the open design may be dropped: it has no unsaved changes, or
/// the agent asked to discard them and the user agreed. Otherwise why not.
fn mayDiscard(app: *App, arena: Allocator, args: json.Value, what: []const u8) Allocator.Error!?Result {
    if (!app.dirty()) return null;
    if (!boolean(args, "discard_unsaved"))
        return .{ .fail = "The design in the editor has unsaved changes, so nothing was changed. Save it with save_design first, or pass discard_unsaved: true to ask the user to discard them." };
    // Without a window there's nobody to ask.
    if (app.window == null) return .{ .fail = "The design in the editor has unsaved changes and the user can't be asked, so nothing was changed." };
    const detail = try arena.print("An agent wants to {s}. Your unsaved changes to this design will be lost.", .{what});
    app.modal = true;
    defer app.modal = false;
    // The safe answer comes first: a dialog that can't show returns it.
    const answer = app.dialogs.message(.{
        .title = "Discard unsaved changes?",
        .detail = detail,
        .kind = .warning,
        .buttons = &.{ "Keep Changes", "Discard" },
    });
    if (answer.button != 1) return .{ .fail = "The user kept their unsaved changes, so nothing was changed." };
    return null;
}

const Access = enum { read, write };
/// What kind of file a path must name: a design, ending in `.kw` or the
/// older `.kannwas`, or an SVG image.
const FileKind = enum { design, svg };
const Allowed = union(enum) { path: []const u8, fail: []const u8 };

/// The `path` argument, resolved, when it names a file of kind `kind`
/// directly in a folder the user opened or saved a design in, and is no
/// link. Writing over an existing file other than the design's own also
/// needs `overwrite`.
fn allowedPath(app: *App, arena: Allocator, args: json.Value, kind: FileKind, access: Access) Allocator.Error!Allowed {
    const given = string(args, "path") orelse return .{ .fail = "Pass path, an absolute file path" };
    if (!std.Io.Dir.path.isAbsolute(given)) return .{ .fail = "path must be absolute" };
    const name = std.Io.Dir.path.basename(given);
    const named = switch (kind) {
        .design => storage.isDesignName(name),
        .svg => std.mem.endsWith(u8, name, ".svg") and name.len > ".svg".len,
    };
    if (!named) return .{ .fail = switch (kind) {
        .design => "path must name a " ++ storage.extension ++ " file (or a " ++ storage.legacy_extension ++ " file, the older extension)",
        .svg => "path must name a .svg file",
    } };
    const dir = std.Io.Dir.path.dirname(given) orelse return .{ .fail = "path must name a file in a folder" };
    const real = Io.Dir.cwd().realPathFileAlloc(app.io, dir, arena) catch
        return .{ .fail = try arena.print("The folder {s} doesn't exist", .{dir}) };
    for (app.folders.items) |f| {
        if (std.mem.eql(u8, f, real)) break;
    } else return .{ .fail = try arena.print("{s} isn't a folder the user opened or saved a design in, so this agent can't use it. list_designs shows the folders it can use; the user can allow another by opening or saving a design there.", .{dir}) };
    const path = try std.Io.Dir.path.joinZ(arena, &.{ real, name });
    if (mcp_socket.lstat(path)) |info| {
        if (info.mode & c.S.IFMT != c.S.IFREG) return .{ .fail = try arena.print("{s} is a link or not a regular file", .{path}) };
        const own = if (app.path) |p| samePath(app, arena, p, path) else false;
        if (access == .write and !own and !boolean(args, "overwrite"))
            return .{ .fail = try arena.print("{s} already exists. Pass overwrite: true to replace it.", .{path}) };
    } else if (access == .read) return .{ .fail = try arena.print("{s} doesn't exist", .{path}) };
    return .{ .path = path };
}

fn samePath(app: *App, arena: Allocator, a: []const u8, resolved: []const u8) bool {
    const real = Io.Dir.cwd().realPathFileAlloc(app.io, a, arena) catch return false;
    return std.mem.eql(u8, real, resolved);
}

fn reason(arena: Allocator, verb: []const u8, what: []const u8, e: anyerror, diag: *const storage.Diagnostics) Allocator.Error![]const u8 {
    var why: Io.Writer.Allocating = .init(arena);
    storage.printReason(&why.writer, e, diag) catch return error.OutOfMemory;
    storage.printWhere(&why.writer, diag) catch return error.OutOfMemory;
    return arena.print("{s} {s}: {s}", .{ verb, what, why.written() });
}

fn ok(arena: Allocator, value: anytype) Allocator.Error!Result {
    return .{ .ok = try json.Stringify.valueAlloc(arena, value, .{}) };
}

fn string(args: json.Value, key: []const u8) ?[]const u8 {
    if (args != .object) return null;
    return switch (args.object.get(key) orelse return null) {
        .string => |s| s,
        else => null,
    };
}

fn boolean(args: json.Value, key: []const u8) bool {
    if (args != .object) return false;
    return switch (args.object.get(key) orelse return false) {
        .bool => |b| b,
        else => false,
    };
}

// ---- server -----------------------------------------------------------------

/// How many MCP clients may be connected at once; more are turned away.
pub const max_clients = 8;

/// How calls reach the UI thread: through the main loop of nanoui, or, in a
/// program that doesn't run it, when that calls `Server.runWaiting`. `own` is
/// the end of a pipe that gets a byte for each call that waits for that.
pub const Loop = union(enum) { nanoui, own: c.fd_t };

pub const Server = struct {
    gpa: Allocator,
    app: *App,
    loop: Loop,
    /// The server's own threads' I/O, apart from the UI's.
    threaded: Io.Threaded,
    listener: Io.net.Server,
    path_buf: [mcp_socket.max_path:0]u8,
    path_len: usize,
    accept_thread: std.Thread,
    /// Guards `stopping` and the clients' `state`, `stream` and `pending`.
    mutex: Io.Mutex = .init,
    stopping: bool = false,
    clients: [max_clients]Client,

    pub const StartError = error{Unsupported} || mcp_socket.Error || Allocator.Error ||
        Io.net.UnixAddress.ListenError || std.Thread.SpawnError;

    /// Starts listening on this editor's socket in the private directory.
    pub fn start(gpa: Allocator, app: *App, env: mcp_socket.Env, loop: Loop) StartError!*Server {
        if (comptime !mcp_socket.supported) return error.Unsupported;
        const s = try gpa.create(Server);
        errdefer gpa.destroy(s);
        s.* = .{
            .gpa = gpa,
            .app = app,
            .loop = loop,
            .threaded = .init(gpa, .{}),
            .listener = undefined,
            .path_buf = undefined,
            .path_len = 0,
            .accept_thread = undefined,
            .clients = @splat(.{}),
        };
        errdefer s.threaded.deinit();
        const io = s.threaded.io();
        for (&s.clients) |*client| client.server = s;

        var dir_buf: [mcp_socket.max_path:0]u8 = undefined;
        const dir = try mcp_socket.privateDir(&dir_buf, env);
        removeStale(io, dir);
        const sock = try mcp_socket.socketPath(&s.path_buf, dir, c.getpid());
        s.path_len = sock.len;
        // Left by an earlier process with this id, which bind would trip on.
        _ = c.unlink(sock.ptr);
        const addr = Io.net.UnixAddress.init(sock) catch return error.NameTooLong;
        s.listener = try addr.listen(io, .{});
        errdefer {
            s.listener.deinit(io);
            _ = c.unlink(sock.ptr);
        }
        _ = c.chmod(sock.ptr, 0o600);
        s.accept_thread = try std.Thread.spawn(.{}, acceptLoop, .{s});
        cleanup.install(sock);
        return s;
    }

    /// The socket clients connect to.
    pub fn path(s: *const Server) [:0]const u8 {
        return s.path_buf[0..s.path_len :0];
    }

    /// Runs the calls that wait for the UI thread, which must be this one, and
    /// says whether there were any. Only for `Loop.own`.
    pub fn runWaiting(s: *Server) bool {
        var ran = false;
        for (&s.clients) |*client| {
            s.lock();
            const waiting = client.pending;
            s.unlock();
            if (!waiting) continue;
            Client.run(client);
            ran = true;
        }
        return ran;
    }

    /// Stops accepting, ends every connection, answers calls still waiting
    /// for the UI thread, and removes the socket. On the UI thread.
    pub fn stop(s: *Server) void {
        const io = s.threaded.io();
        s.lock();
        s.stopping = true;
        s.unlock();
        // Wake the accept loop with a connection of its own.
        if (Io.net.UnixAddress.init(s.path())) |addr| {
            if (addr.connect(io)) |stream| stream.close(io) else |_| {}
        } else |_| {}
        s.accept_thread.join();

        s.lock();
        for (&s.clients) |*client| {
            if (client.state == .running) client.stream.shutdown(io, .both) catch {};
            if (client.pending) {
                client.pending = false;
                client.result = .{ .fail = "The editor is closing" };
                client.done.set(io);
            }
        }
        s.unlock();
        for (&s.clients) |*client| if (client.state != .free) client.thread.join();

        cleanup.uninstall();
        s.listener.deinit(io);
        _ = c.unlink(s.path().ptr);
        s.threaded.deinit();
        s.gpa.destroy(s);
    }

    fn acceptLoop(s: *Server) void {
        const io = s.threaded.io();
        while (true) {
            const stream = s.listener.accept(io) catch |e| {
                if (s.isStopping()) return;
                std.log.warn("MCP: couldn't accept a connection: {t}", .{e});
                io.sleep(.fromMilliseconds(100), .awake) catch {};
                continue;
            };
            s.lock();
            const client = if (s.stopping) null else s.freeClient();
            if (client) |cl| {
                cl.stream = stream;
                cl.state = .running;
            }
            s.unlock();
            const cl = client orelse {
                if (!s.isStopping()) std.log.warn("MCP: turned a client away: {d} are connected already", .{max_clients});
                stream.close(io);
                if (s.isStopping()) return;
                continue;
            };
            cl.thread = std.Thread.spawn(.{}, Client.serve, .{cl}) catch |e| {
                std.log.warn("MCP: couldn't serve a client: {t}", .{e});
                s.lock();
                cl.state = .free;
                s.unlock();
                stream.close(io);
                continue;
            };
        }
    }

    fn lock(s: *Server) void {
        s.mutex.lockUncancelable(s.threaded.io());
    }

    fn unlock(s: *Server) void {
        s.mutex.unlock(s.threaded.io());
    }

    fn isStopping(s: *Server) bool {
        s.lock();
        defer s.unlock();
        return s.stopping;
    }

    /// A slot for a new client, joining the thread of one that ended. With
    /// the mutex held.
    fn freeClient(s: *Server) ?*Client {
        for (&s.clients) |*client| switch (client.state) {
            .free => return client,
            .finished => {
                client.thread.join();
                client.state = .free;
                return client;
            },
            .running => {},
        };
        return null;
    }
};

const Client = struct {
    server: *Server = undefined,
    state: enum { free, running, finished } = .free,
    thread: std.Thread = undefined,
    stream: Io.net.Stream = undefined,
    /// The tool call waiting for the UI thread.
    pending: bool = false,
    arena: Allocator = undefined,
    index: usize = 0,
    args: json.Value = .null,
    result: Result = undefined,
    done: Io.Event = .unset,

    fn serve(cl: *Client) void {
        const s = cl.server;
        const io = s.threaded.io();
        defer {
            s.lock();
            cl.stream.close(io);
            cl.state = .finished;
            s.unlock();
        }
        var read_buf: [64 * 1024]u8 = undefined;
        var write_buf: [64 * 1024]u8 = undefined;
        var reader = cl.stream.reader(io, &read_buf);
        var writer = cl.stream.writer(io, &write_buf);
        var line: Io.Writer.Allocating = .init(s.gpa);
        defer line.deinit();
        const host: mcp.Host = .{ .tools = tools, .ctx = cl, .call = call };
        while (true) {
            const msg = mcp.readLine(&reader.interface, &line, mcp.max_message) catch return orelse return;
            if (msg.len == 0) continue;
            var arena: std.heap.ArenaAllocator = .init(s.gpa);
            defer arena.deinit();
            mcp.respond(arena.allocator(), msg, host, &writer.interface) catch return;
            writer.interface.flush() catch return;
        }
    }

    /// Hands the call to the UI thread and waits for its answer.
    fn call(ctx: *anyopaque, arena: Allocator, index: usize, args: json.Value) Allocator.Error!Result {
        const cl: *Client = @ptrCast(@alignCast(ctx));
        const s = cl.server;
        s.lock();
        if (s.stopping) {
            s.unlock();
            return .{ .fail = "The editor is closing" };
        }
        cl.arena = arena;
        cl.index = index;
        cl.args = args;
        cl.done = .unset;
        cl.pending = true;
        s.unlock();
        switch (s.loop) {
            .nanoui => if (!nanoui.App.onMain(cl, run)) {
                s.lock();
                defer s.unlock();
                cl.pending = false;
                return .{ .fail = "The editor couldn't run the call" };
            },
            .own => |wake| _ = c.write(wake, "!", 1),
        }
        cl.done.waitUncancelable(s.threaded.io());
        return cl.result;
    }

    /// On the UI thread: runs the waiting call once the user is between
    /// gestures and dialogs.
    fn run(ctx: ?*anyopaque) callconv(.c) void {
        const cl: *Client = @ptrCast(@alignCast(ctx));
        const s = cl.server;
        // `stop`, also on this thread, answered it already.
        if (!cl.pending) return;
        if (s.app.busy()) return nanoui.App.after(25, cl, run);
        const result = dispatch(s.app, cl.arena, cl.index, cl.args) catch Result{ .fail = "The editor ran out of memory" };
        s.lock();
        cl.result = result;
        cl.pending = false;
        cl.done.set(s.threaded.io());
        s.unlock();
    }
};

/// Removes sockets in the private directory that no editor answers on any
/// more, left by an editor that was killed.
fn removeStale(io: Io, dir_path: [:0]const u8) void {
    var dir = Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (!mcp_socket.isSocketName(entry.name)) continue;
        var buf: [mcp_socket.max_path:0]u8 = undefined;
        const p = std.mem.printSentinel(&buf, "{s}/{s}", .{ dir_path, entry.name }, 0) catch continue;
        if (!mcp_socket.isOwnSocket(p)) continue;
        const addr = Io.net.UnixAddress.init(p) catch continue;
        if (addr.connect(io)) |stream| stream.close(io) else |e| if (e == error.ConnectionRefused) {
            _ = c.unlink(p.ptr);
        }
    }
}

/// Removes the socket when a signal ends the editor (Ctrl+C in its
/// terminal, a logout, `kill`), then ends it as the signal would have.
const cleanup = struct {
    const signals = [_]std.posix.SIG{ .INT, .TERM, .HUP };
    var path_buf: [mcp_socket.max_path:0]u8 = @splat(0);
    var previous: [signals.len]std.posix.Sigaction = undefined;

    fn install(p: [:0]const u8) void {
        @memcpy(path_buf[0..p.len], p);
        path_buf[p.len] = 0;
        const action: std.posix.Sigaction = .{ .handler = .{ .handler = handle }, .mask = std.posix.sigemptyset(), .flags = std.posix.SA.RESETHAND };
        for (signals, &previous) |sig, *old| std.posix.sigaction(sig, &action, old);
    }

    fn uninstall() void {
        for (signals, &previous) |sig, *old| std.posix.sigaction(sig, old, null);
        path_buf[0] = 0;
    }

    fn handle(sig: std.posix.SIG) callconv(.c) void {
        if (path_buf[0] != 0) _ = c.unlink(&path_buf);
        _ = c.raise(sig);
    }
};

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

const Fixture = struct {
    app: App,
    arena: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    /// The resolved test folder, which the user hasn't chosen yet.
    root: []const u8,

    fn init(f: *Fixture) !void {
        f.app = try App.init(testing.allocator, testing.io);
        f.arena = .init(testing.allocator);
        f.tmp = testing.tmpDir(.{});
        f.root = try f.tmp.dir.realPathFileAlloc(testing.io, ".", f.arena.allocator());
    }

    fn deinit(f: *Fixture) void {
        f.tmp.cleanup();
        f.arena.deinit();
        f.app.deinit();
    }

    fn path(f: *Fixture, parts: []const []const u8) []const u8 {
        var all: std.ArrayList([]const u8) = .empty;
        all.append(f.arena.allocator(), f.root) catch unreachable;
        all.appendSlice(f.arena.allocator(), parts) catch unreachable;
        return std.Io.Dir.path.join(f.arena.allocator(), all.items) catch unreachable;
    }

    /// Calls the tool `name` with arguments `args` (JSON) as a client would.
    fn call(f: *Fixture, name: []const u8, arguments: []const u8) !Result {
        const a = f.arena.allocator();
        const index = for (tools, 0..) |t, i| {
            if (std.mem.eql(u8, t.name, name)) break i;
        } else return error.UnknownTool;
        return dispatch(&f.app, a, index, try json.parseFromSliceLeaky(json.Value, a, arguments, .{}));
    }

    fn args(f: *Fixture, comptime fmt: []const u8, values: anytype) []const u8 {
        return f.arena.allocator().print(fmt, values) catch unreachable;
    }

    fn okValue(f: *Fixture, r: Result) !json.ObjectMap {
        switch (r) {
            .ok => |text| return (try json.parseFromSliceLeaky(json.Value, f.arena.allocator(), text, .{})).object,
            .fail => |msg| {
                std.debug.print("unexpected failure: {s}\n", .{msg});
                return error.TestUnexpectedResult;
            },
        }
    }

    fn expectFail(r: Result, contains: []const u8) !void {
        switch (r) {
            .ok => |text| {
                std.debug.print("unexpected success: {s}\n", .{text});
                return error.TestUnexpectedResult;
            },
            .fail => |msg| if (std.mem.find(u8, msg, contains) == null) {
                std.debug.print("\"{s}\" doesn't contain \"{s}\"\n", .{ msg, contains });
                return error.TestUnexpectedResult;
            },
        }
    }
};

test "file tools reach only the folders the user opened or saved a design in" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.tmp.dir.createDir(testing.io, "mine", .default_dir);
    try f.tmp.dir.createDir(testing.io, "other", .default_dir);
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "other/secret.kw", .data = "kannwas 2\n" });

    // Nothing is allowed before the user chooses a file.
    const empty = try f.okValue(try f.call("list_designs", "{}"));
    try testing.expectEqual(0, empty.get("folders").?.array.items.len);
    try Fixture.expectFail(try f.call("save_design", f.args("{{\"path\":\"{s}\"}}", .{f.path(&.{ "mine", "a.kw" })})), "isn't a folder");
    try Fixture.expectFail(try f.call("save_design", "{}"), "has no file yet");

    // The user saves into mine/, which lets agents use mine/ and only it.
    f.app.saveTo(f.path(&.{ "mine", "a.kw" }));
    try testing.expect(!f.app.dirty());
    const listed = try f.okValue(try f.call("list_designs", "{}"));
    try testing.expectEqualStrings(f.path(&.{"mine"}), listed.get("folders").?.array.items[0].string);
    try testing.expectEqualStrings(f.path(&.{ "mine", "a.kw" }), listed.get("designs").?.array.items[0].string);

    try Fixture.expectFail(try f.call("open_design", f.args("{{\"path\":\"{s}\"}}", .{f.path(&.{ "other", "secret.kw" })})), "isn't a folder");
    try Fixture.expectFail(try f.call("open_design", f.args("{{\"path\":\"{s}\"}}", .{f.path(&.{ "mine", "..", "other", "secret.kw" })})), "isn't a folder");
    try Fixture.expectFail(try f.call("open_design", "{\"path\":\"mine/a.kw\"}"), "absolute");
    try Fixture.expectFail(try f.call("open_design", f.args("{{\"path\":\"{s}\"}}", .{f.path(&.{ "mine", "missing.kw" })})), "doesn't exist");
    try Fixture.expectFail(try f.call("export_svg", f.args("{{\"path\":\"{s}\"}}", .{f.path(&.{ "mine", "a.png" })})), ".svg file");
    try Fixture.expectFail(try f.call("save_design", f.args("{{\"path\":\"{s}\"}}", .{f.path(&.{ "mine", "a.svg" })})), ".kw file");

    // A link in the folder can't lead an agent out of it.
    const target = try f.arena.allocator().dupeSentinel(u8, f.path(&.{ "other", "secret.kw" }), 0);
    const link = try f.arena.allocator().dupeSentinel(u8, f.path(&.{ "mine", "link.kw" }), 0);
    try testing.expectEqual(0, c.symlink(target.ptr, link.ptr));
    try Fixture.expectFail(try f.call("open_design", f.args("{{\"path\":\"{s}\"}}", .{link})), "link");
    try Fixture.expectFail(try f.call("save_design", f.args("{{\"path\":\"{s}\",\"overwrite\":true}}", .{link})), "link");

    // Saving elsewhere in the folder moves the design there; replacing
    // another existing file needs overwrite.
    _ = try f.app.doc.addShape(.rect, 10, 10, 50, 50);
    const b = f.path(&.{ "mine", "b.kw" });
    const saved = try f.okValue(try f.call("save_design", f.args("{{\"path\":\"{s}\"}}", .{b})));
    try testing.expectEqualStrings(b, saved.get("path").?.string);
    try testing.expectEqualStrings(b, f.app.path.?);
    try testing.expect(!f.app.dirty());
    _ = try f.okValue(try f.call("save_design", "{}"));
    try Fixture.expectFail(try f.call("save_design", f.args("{{\"path\":\"{s}\"}}", .{f.path(&.{ "mine", "a.kw" })})), "overwrite");
    _ = try f.okValue(try f.call("save_design", f.args("{{\"path\":\"{s}\",\"overwrite\":true}}", .{f.path(&.{ "mine", "a.kw" })})));

    // A design with the older .kannwas extension is listed, opens, and
    // saves back to its own file.
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "mine/old.kannwas", .data = "kannwas 2\n" });
    const old = f.path(&.{ "mine", "old.kannwas" });
    const both = (try f.okValue(try f.call("list_designs", "{}"))).get("designs").?.array.items;
    try testing.expectEqual(3, both.len);
    try testing.expectEqualStrings(old, both[2].string);
    _ = try f.okValue(try f.call("open_design", f.args("{{\"path\":\"{s}\"}}", .{old})));
    _ = try f.app.doc.addShape(.rect, 1, 1, 5, 5);
    try testing.expectEqualStrings(old, (try f.okValue(try f.call("save_design", "{}"))).get("path").?.string);
    try testing.expectEqualStrings(old, f.app.path.?);
    try testing.expect(!std.mem.eql(u8, "kannwas 2\n", try f.tmp.dir.readFileAlloc(testing.io, "mine/old.kannwas", f.arena.allocator(), .unlimited)));

    // SVG: as text, or written into the folder.
    const svg_text = (try f.okValue(try f.call("export_svg", "{}"))).get("svg").?.string;
    try testing.expect(std.mem.find(u8, svg_text, "<svg") != null);
    const out = f.path(&.{ "mine", "a.svg" });
    _ = try f.okValue(try f.call("export_svg", f.args("{{\"path\":\"{s}\"}}", .{out})));
    try Fixture.expectFail(try f.call("export_svg", f.args("{{\"path\":\"{s}\"}}", .{out})), "overwrite");
    const written = try f.tmp.dir.readFileAlloc(testing.io, "mine/a.svg", f.arena.allocator(), .unlimited);
    try testing.expectEqualStrings(svg_text, written);

    // Opening a design from the folder replaces the one in the editor.
    const reopened = try f.okValue(try f.call("open_design", f.args("{{\"path\":\"{s}\"}}", .{b})));
    try testing.expectEqualStrings(b, reopened.get("path").?.string);
    try testing.expect(!reopened.get("unsaved").?.bool);
}

test "agents can't drop unsaved work, and bad source leaves the design alone" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = f.path(&.{"a.kw"});
    f.app.saveTo(a);
    const layers = f.app.doc.shapes.items.len;
    _ = try f.app.doc.addShape(.ellipse, 0, 0, 20, 20);
    const revision = f.app.doc.revision;

    try Fixture.expectFail(try f.call("new_design", "{}"), "unsaved changes");
    try Fixture.expectFail(try f.call("open_design", f.args("{{\"path\":\"{s}\"}}", .{a})), "unsaved changes");
    try Fixture.expectFail(try f.call("replace_design", "{\"source\":\"kannwas 2\\n\"}"), "unsaved changes");
    // Asking to discard needs the user, and there's no window to ask in.
    try Fixture.expectFail(try f.call("new_design", "{\"discard_unsaved\":true}"), "can't be asked");
    try testing.expectEqual(layers + 1, f.app.doc.shapes.items.len);
    try testing.expectEqual(revision, f.app.doc.revision);

    try Fixture.expectFail(try f.call("replace_design", "{\"source\":\"kannwas 2\\nbox = frame {width: oops}\\n\"}"), "line 2");
    try Fixture.expectFail(try f.call("replace_design", "{\"source\":\"kannwas 99\\n\"}"), "Couldn't read");
    try testing.expectEqual(revision, f.app.doc.revision);

    // Once saved, the design can be replaced; it keeps its file and is
    // unsaved until saved again.
    f.app.saveTo(a);
    const replaced = try f.okValue(try f.call("replace_design",
        \\{"source":"kannwas 2\nartboard {width: 400, height: 300}\nbox = frame {left: 10, top: 20, width: 100, height: 50, fill: #FF6B4A}\n"}
    ));
    try testing.expect(replaced.get("unsaved").?.bool);
    try testing.expectEqualStrings(a, replaced.get("path").?.string);
    try testing.expectEqual(1, f.app.doc.shapes.items.len);
    try testing.expectEqual(400, f.app.doc.width);
    try testing.expect(f.app.dirty());
    _ = try f.okValue(try f.call("save_design", "{}"));
    const text = try f.tmp.dir.readFileAlloc(testing.io, "a.kw", f.arena.allocator(), .unlimited);
    try testing.expect(std.mem.find(u8, text, "box = frame") != null);

    const fresh = try f.okValue(try f.call("new_design", "{}"));
    try testing.expect(fresh.get("path").? == .null);
    try testing.expectEqual(0, f.app.doc.shapes.items.len);
}

test "agents show, add and rename pages, and edit the page shown" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.app.openPath("examples/pages.kw");
    const a = f.path(&.{"pages.kw"});
    f.app.saveTo(a);

    const shown = try f.okValue(try f.call("show_page", "{\"page\":\"Components\"}"));
    try testing.expectEqual(2, shown.get("page").?.integer);
    try testing.expectEqual(3, shown.get("pages").?.array.items.len);
    try testing.expectEqual(@as(usize, 2), f.app.doc.page);
    // The editing tools now work on Components: its button.
    const design = try f.okValue(try f.call("get_design", "{}"));
    try testing.expectEqual(2, design.get("page").?.integer);
    try testing.expectEqualStrings("button", design.get("layers").?.array.items[1].object.get("path").?.string);

    try Fixture.expectFail(try f.call("show_page", "{\"page\":7}"), "No page 7");
    try Fixture.expectFail(try f.call("show_page", "{\"page\":\"Nope\"}"), "No page is called");
    try Fixture.expectFail(try f.call("rename_page", "{\"page\":0,\"name\":\"Welcome\"}"), "Another page");

    // A new page is shown and drawn on; the page left keeps its own undo.
    const added = try f.okValue(try f.call("add_page", "{\"name\":\"Settings\"}"));
    try testing.expectEqual(3, added.get("page").?.integer);
    try testing.expect(added.get("unsaved").?.bool);
    try testing.expect(!f.app.doc.canUndo());
    _ = try f.okValue(try f.call("create_layer", "{\"kind\":\"ellipse\",\"name\":\"Toggle\",\"width\":20,\"height\":20}"));
    _ = try f.okValue(try f.call("add_page", "{\"show\":false}"));
    try testing.expectEqual(@as(usize, 3), f.app.doc.page);
    try testing.expectEqualStrings("Page 5", f.app.doc.pageName(4));
    _ = try f.okValue(try f.call("rename_page", "{\"page\":\"Page 5\",\"name\":\"Profile\"}"));
    // Deleting asks the user, and there's no window to ask in.
    try Fixture.expectFail(try f.call("delete_page", "{\"page\":\"Profile\"}"), "can't be asked");
    try testing.expectEqual(@as(usize, 5), f.app.doc.pageCount());

    _ = try f.okValue(try f.call("save_design", "{}"));
    const text = try f.tmp.dir.readFileAlloc(testing.io, "pages.kw", f.arena.allocator(), .unlimited);
    try testing.expect(std.mem.find(u8, text, "page \"Settings\" {") != null);
    try testing.expect(std.mem.find(u8, text, "name: \"Toggle\"") != null);
    try testing.expect(std.mem.find(u8, text, "page \"Profile\" {") != null);
}

test "editing tools finish the user's typing first and each change is one undo step" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const before = f.app.doc.shapes.items.len;
    // The user is typing into a text layer on the canvas.
    const id = try f.app.doc.addShape(.text, 0, 0, 100, 20);
    f.app.editing = id;
    f.app.text_buf.set("Typed by the user");

    const made = try f.okValue(try f.call("create_layer", "{\"kind\":\"frame\",\"x\":10,\"y\":10,\"width\":40,\"height\":40}"));
    try testing.expect(made.get("id") != null);
    try testing.expectEqual(null, f.app.editing);
    try testing.expectEqualStrings("Typed by the user", f.app.doc.find(id).?.text);
    try testing.expectEqual(before + 2, f.app.doc.shapes.items.len);

    _ = try f.okValue(try f.call("undo", "{}"));
    try testing.expectEqual(before + 1, f.app.doc.shapes.items.len);
    try testing.expectEqualStrings("Typed by the user", f.app.doc.find(id).?.text);
}

test "the socket answers clients in the private directory and is removed on stop" {
    if (!mcp_socket.supported) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var wake: [2]c.fd_t = undefined;
    try testing.expectEqual(0, c.pipe(&wake));
    defer for (wake) |fd| {
        _ = c.close(fd);
    };
    const server = try Server.start(testing.allocator, &f.app, .{ .runtime_dir = f.root }, .{ .own = wake[1] });
    var stopped = false;
    defer if (!stopped) server.stop();
    const sock = try f.arena.allocator().dupeSentinel(u8, server.path(), 0);
    try testing.expect(std.mem.startsWith(u8, sock, f.path(&.{"kann-was"})));
    try testing.expect(mcp_socket.isOwnSocket(sock));
    try testing.expectEqual(0o600, mcp_socket.lstat(sock).?.mode & 0o777);

    const addr = try Io.net.UnixAddress.init(sock);
    const stream = try addr.connect(testing.io);
    defer stream.close(testing.io);
    var read_buf: [64 * 1024]u8 = undefined;
    var write_buf: [1024]u8 = undefined;
    var reader = stream.reader(testing.io, &read_buf);
    var writer = stream.writer(testing.io, &write_buf);
    try writer.interface.writeAll(
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}
        \\{"jsonrpc":"2.0","method":"notifications/initialized"}
        \\{"jsonrpc":"2.0","id":2,"method":"tools/list"}
        \\
    );
    try writer.interface.flush();
    var line: Io.Writer.Allocating = .init(testing.allocator);
    defer line.deinit();
    const a = f.arena.allocator();
    const init_reply = try json.parseFromSliceLeaky(json.Value, a, (try mcp.readLine(&reader.interface, &line, mcp.max_message)).?, .{});
    try testing.expectEqualStrings("2025-06-18", init_reply.object.get("result").?.object.get("protocolVersion").?.string);
    const list = try json.parseFromSliceLeaky(json.Value, a, (try mcp.readLine(&reader.interface, &line, mcp.max_message)).?, .{});
    const listed = list.object.get("result").?.object.get("tools").?.array.items;
    try testing.expectEqual(tools.len, listed.len);
    try testing.expectEqualStrings("list_designs", listed[0].object.get("name").?.string);

    // A call runs on this thread, when it asks for the calls waiting, and
    // wakes it to do so.
    try testing.expect(!server.runWaiting());
    try writer.interface.writeAll(
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"add_page","arguments":{"name":"From an agent"}}}
        \\
    );
    try writer.interface.flush();
    var woken: [8]u8 = undefined;
    try testing.expectEqual(1, try std.posix.read(wake[0], &woken));
    try testing.expect(server.runWaiting());
    try testing.expectEqualStrings("From an agent", f.app.doc.pageName(f.app.doc.page));
    const called = try json.parseFromSliceLeaky(json.Value, a, (try mcp.readLine(&reader.interface, &line, mcp.max_message)).?, .{});
    try testing.expect(!called.object.get("result").?.object.get("isError").?.bool);

    // Stopping ends the connection and removes the socket.
    server.stop();
    stopped = true;
    try testing.expectEqual(null, try mcp.readLine(&reader.interface, &line, mcp.max_message));
    try testing.expectEqual(null, mcp_socket.lstat(sock));
}
