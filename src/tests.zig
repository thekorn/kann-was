//! Every test in the app: `zig build test`. Each module adds its import here.
const std = @import("std");
const ui = @import("nanoui").ui;
const App = @import("app.zig").App;
const log = @import("log.zig");
const document = @import("document.zig");

test {
    _ = @import("app.zig");
    _ = @import("theme.zig");
    _ = @import("document.zig");
    _ = @import("canvas.zig");
    _ = @import("render.zig");
    _ = @import("storage.zig");
    _ = @import("source.zig");
    _ = @import("svg.zig");
    _ = @import("png.zig");
    _ = @import("text_layout.zig");
    _ = @import("reflow.zig");
    _ = @import("gradient.zig");
    _ = @import("panels.zig");
    _ = @import("search.zig");
    _ = @import("wasm.zig");
    _ = @import("lsp.zig");
    _ = @import("mcp_tool.zig");
    _ = @import("mcp_read.zig");
    _ = @import("mcp_edit.zig");
    _ = @import("ai_edit.zig");
    _ = @import("fig_import.zig");
    _ = @import("mcp.zig");
    _ = @import("mcp_socket.zig");
    _ = @import("mcp_desktop.zig");
    _ = @import("fig.zig");
    _ = @import("git.zig");
    _ = @import("path.zig");
    _ = @import("log.zig");
    _ = @import("openai.zig");
    _ = @import("chat.zig");
    _ = @import("devtools.zig");
    _ = @import("cli.zig");
    _ = @import("terminal.zig");
    _ = @import("terminal_bench.zig");
    _ = @import("export.zig");
    _ = @import("rex_block.zig");
}

const gpa = std.testing.allocator;

/// The canvas fills the window, with controls floating over its edges.
fn open(t: *ui.Tester, state: *App) !void {
    try t.init(gpa, .init(state, App.view), .{ .width = 1200, .height = 800 });
    t.settle(0.2);
}

test "the editor opens on the editable example" {
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();
    try std.testing.expect(state.doc.shapes.items.len > 3);
    try std.testing.expect(t.hasText("Export SVG"));
    try std.testing.expect(!state.dirty());
}

test "search for a layer, inspect it and close both panels without changing the design" {
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();
    try std.testing.expect(!t.hasText("Layers"));
    try std.testing.expect(!t.hasText("Inspector"));
    const initial = state.cv.zoom;

    try t.clickText("Search all pages…");
    t.typeText("sUn");
    t.settle(0.1);
    try std.testing.expect(t.hasText("Sun"));
    try std.testing.expect(!t.hasText("Moon"));
    t.key(.enter);
    try std.testing.expectEqualStrings("Sun", state.doc.primarySelected().?.name);
    _ = t.shortcut(.{ .key = 'e', .shift = true });
    t.settle(0.4);
    try std.testing.expect(t.hasText("Ellipse"));
    try std.testing.expect(t.hasText("760"));
    // Going to the layer centered it at the same zoom.
    try std.testing.expectEqual(initial, state.cv.zoom);

    const pan = state.cv.pan;
    t.move(95, 600);
    t.scroll(95, 600, 2);
    t.click(95, 600); // blank space inside Layers, over the canvas
    try std.testing.expectEqual(pan, state.cv.pan);
    try std.testing.expectEqualStrings("Sun", state.doc.primarySelected().?.name);
    t.typeText("S"); // GTK can deliver shifted keys as text
    t.typeText("E");
    t.settle(0.4);
    try std.testing.expect(!t.hasText("Layers"));
    try std.testing.expect(!t.hasText("Ellipse"));
    try std.testing.expectEqual(initial, state.cv.zoom);
    try std.testing.expect(!state.dirty());
}

test "the hand tool pans without drawing and manual framing survives panel changes" {
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();
    const start = state.cv.pan;
    t.click(32, 467); // hand, last tool in the strip
    t.drag(540, 300, 590, 280);
    try std.testing.expectEqual(start.x + 50, state.cv.pan.x);
    try std.testing.expectEqual(start.y - 20, state.cv.pan.y);
    try std.testing.expect(!state.dirty());
    t.typeText("v");
    try std.testing.expect(!state.cv.space);
    _ = t.shortcut(.{ .key = 's', .shift = true });
    t.settle(0.2);
    try std.testing.expectEqual(start.x + 50, state.cv.pan.x);
    _ = t.shortcut(.{ .key = '1', .cmd = true });
    t.settle(0.1);
    try std.testing.expect(state.cv.pan.x > 300);
}

test "the dev tools overlay drags to where it is dropped, inside the window, and leaves the canvas alone" {
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    state.devtools = .{};
    var t: ui.Tester = undefined;
    try t.init(gpa, state.uiView(), .{ .width = 1200, .height = 800 });
    defer t.deinit();
    t.settle(0.2);
    // At home above the bottom bar: 285 × 74 points from (10, 662).
    try std.testing.expectEqual(null, state.devtools.?.moved_to);
    const pan = state.cv.pan;
    const selected = state.doc.selection.items.len;
    // Held 20 points into it, dragged up and right across the canvas.
    t.drag(30, 682, 430, 382);
    t.settle(0.1);
    try std.testing.expectEqual(ui.Point{ .x = 410, .y = 362 }, state.devtools.?.moved_to.?);
    try std.testing.expectEqual(pan, state.cv.pan);
    try std.testing.expectEqual(selected, state.doc.selection.items.len);
    try std.testing.expect(!state.dirty());
    // A drag on the canvas beside it still pans with the hand tool.
    t.click(32, 467);
    t.drag(800, 300, 850, 300);
    try std.testing.expectEqual(pan.x + 50, state.cv.pan.x);
    try std.testing.expectEqual(ui.Point{ .x = 410, .y = 362 }, state.devtools.?.moved_to.?);
    // It stops at the window's edge.
    t.drag(430, 382, 5000, 5000);
    t.settle(0.1);
    try std.testing.expectEqual(ui.Point{ .x = 1200 - 285, .y = 800 - 74 }, state.devtools.?.moved_to.?);
}

test "R and a drag draw a rectangle; ⌘Z takes it back" {
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();
    const before = state.doc.shapes.items.len;

    t.typeText("r"); // Linux delivers plain letters as typed text
    t.drag(500, 300, 640, 420);
    t.settle(0.1);
    try std.testing.expectEqual(before + 1, state.doc.shapes.items.len);
    const drawn = state.doc.primarySelected().?;
    try std.testing.expectEqual(.rect, drawn.kind);
    // 140 × 120 screen points at the fitted zoom.
    try std.testing.expectApproxEqAbs(140 / state.cv.zoom, drawn.w, 0.5);
    try std.testing.expectApproxEqAbs(120 / state.cv.zoom, drawn.h, 0.5);
    try std.testing.expect(state.dirty());
    try std.testing.expectEqual(.select, state.cv.tool);

    _ = t.shortcut(.{ .key = 'z', .cmd = true });
    t.settle(0.1);
    try std.testing.expectEqual(before, state.doc.shapes.items.len);
}

test "Delete removes the selection; Escape clears it" {
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();
    const before = state.doc.shapes.items.len;
    try state.doc.select(state.doc.shapes.items[before - 1].id);
    t.key(.backspace);
    try std.testing.expectEqual(before - 1, state.doc.shapes.items.len);
    try state.doc.select(state.doc.shapes.items[0].id);
    t.key(.escape);
    try std.testing.expectEqual(0, state.doc.selection.items.len);
    try std.testing.expectEqual(before - 1, state.doc.shapes.items.len);
}

test "the text tool places text that is typed in place" {
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();

    t.typeText("t");
    t.click(520, 600);
    t.settle(0.1);
    const id = state.editing orelse return error.TestNoTextField;
    t.typeText("Hello Elyx");
    t.key(.enter);
    t.settle(0.1);
    try std.testing.expectEqual(null, state.editing);
    const shape = state.doc.find(id).?;
    try std.testing.expectEqualStrings("Hello Elyx", shape.text);
    try std.testing.expect(t.hasText("Hello Elyx"));
}

test "the arrow beside a layer asks for a size, and picking one exports at it" {
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();
    const id = try state.doc.addShape(.rect, state.doc.width / 2 - 20, 40, 40, 40);
    try state.doc.select(id);
    t.settle(0.2);
    const r = onScreen(&state, id);
    const arrow: ui.Point = .{ .x = r.x + r.w / 2 + 96, .y = r.y + r.h + 28 };

    // Escape and a second click leave without exporting, the layer selected.
    t.click(arrow.x, arrow.y);
    t.settle(0.2);
    try std.testing.expect(t.hasText("1×") and t.hasText("2×") and t.hasText("3×"));
    t.key(.escape);
    t.settle(0.2);
    try std.testing.expect(!t.hasText("3×"));
    t.click(arrow.x, arrow.y);
    t.settle(0.2);
    t.click(arrow.x, arrow.y);
    t.settle(0.2);
    try std.testing.expect(!t.hasText("3×"));
    try std.testing.expectEqual(null, state.pending);
    try std.testing.expectEqual(id, state.doc.primarySelected().?.id);

    t.click(arrow.x, arrow.y);
    t.settle(0.2);
    try t.clickText("3×");
    t.settle(0.2);
    try std.testing.expectEqual(.export_png, state.pending.?);
    try std.testing.expectEqual(3, state.png_scale);
    // A second click, as in a double click, finds the same choice.
    try std.testing.expect(t.hasText("3×"));
}

test "a design saves, reopens and exports as SVG" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [256]u8 = undefined;
    const design = try std.mem.print(&buf, ".zig-cache/tmp/{s}/poster.kw", .{tmp.sub_path});
    var svg_buf: [256]u8 = undefined;
    const svg_path = try std.mem.print(&svg_buf, ".zig-cache/tmp/{s}/poster.svg", .{tmp.sub_path});

    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    const id = try state.doc.addShape(.ellipse, 10, 20, 30, 40);
    try std.testing.expect(state.dirty());
    state.saveTo(design);
    try std.testing.expect(!state.dirty());
    try std.testing.expectEqualStrings("poster.kw", std.Io.Dir.path.basename(state.path.?));
    const count = state.doc.shapes.items.len;

    try state.doc.deleteSelection();
    try std.testing.expect(state.doc.find(id) == null);
    state.openPath(design);
    try std.testing.expectEqual(count, state.doc.shapes.items.len);
    try std.testing.expect(!state.dirty());
    try std.testing.expectEqualStrings("Opened poster.kw", state.status_buf[0..state.status_len]);

    state.exportSvg(svg_path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, svg_path, gpa, .limited(1 << 20));
    defer gpa.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, "<svg") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "<ellipse") != null);
}

test "the example designs open and save back unchanged" {
    const storage = @import("storage.zig");
    const io = std.testing.io;
    var count: usize = 0;
    // library/ holds the files dialog.kw imports; each opens on its own.
    for ([_][]const u8{ "examples", "examples/library" }) |folder| {
        var dir = try std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (!storage.isDesignName(entry.name)) continue;
            count += 1;
            const path = try std.Io.Dir.path.join(gpa, &.{ folder, entry.name });
            defer gpa.free(path);
            const bytes = try dir.readFileAlloc(io, entry.name, gpa, .limited(storage.max_file_bytes));
            defer gpa.free(bytes);
            var diag: storage.Diagnostics = .{};
            var o = storage.openFile(io, gpa, path, &diag) catch |e| {
                std.debug.print("{s}: {s} line {d} {s}\n", .{ path, diag.file(), diag.line, diag.subject() });
                return e;
            };
            defer o.deinit();
            var out: std.Io.Writer.Allocating = .init(gpa);
            defer out.deinit();
            try storage.save(&o.doc, o.source, &out.writer);
            try std.testing.expectEqualStrings(bytes, out.written());
        }
    }
    try std.testing.expect(count >= 5);
}

test "pages switch from Layers, keep their own edits and undo, and save and reopen whole" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [256]u8 = undefined;
    const design = try std.mem.print(&buf, ".zig-cache/tmp/{s}/pages.kw", .{tmp.sub_path});

    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    state.openPath("examples/pages.kw");
    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();
    _ = t.shortcut(.{ .key = 's', .shift = true });
    t.settle(0.3);
    for ([_][]const u8{ "Pages", "Sign in", "Welcome", "Components", "password" }) |text| try std.testing.expect(t.hasText(text));
    try std.testing.expectEqual(@as(usize, 0), state.doc.page);

    // An edit on Sign in, then Welcome from the list: its own layers, no undo.
    const title = try named(&state, "title");
    try state.doc.moveBy(title, 0, 10);
    try t.clickText("Welcome");
    t.settle(0.3);
    try std.testing.expectEqual(@as(usize, 1), state.doc.page);
    try std.testing.expect(t.hasText("greeting") and !t.hasText("password"));
    try std.testing.expect(t.hasText("• pages.kw · Welcome"));
    try std.testing.expect(!state.doc.canUndo());
    const dot = try state.doc.addShape(.ellipse, 10, 10, 20, 20);

    // ⌘PageUp goes back, and ⌘Z there undoes Sign in's move, not the dot.
    _ = t.shortcut(.{ .key = ui.Shortcut.page_up, .cmd = true });
    t.settle(0.2);
    try std.testing.expectEqual(@as(usize, 0), state.doc.page);
    _ = t.shortcut(.{ .key = 'z', .cmd = true });
    try std.testing.expectEqual(@as(f32, 120), state.doc.find(title).?.y);
    try std.testing.expect(!state.doc.canUndo());
    try std.testing.expectEqual(@as(?usize, 1), state.doc.pageOf(dot));

    // A new page is named in its row as it is added.
    state.addPage();
    t.settle(0.2);
    try std.testing.expectEqual(@as(usize, 3), state.doc.page);
    t.typeText("Notes");
    t.key(.enter);
    t.settle(0.2);
    try std.testing.expectEqualStrings("Notes", state.doc.pageName(3));
    // A name another page has is refused, and the list says why.
    state.panels.renamePage(&state.doc, 3);
    t.settle(0.1);
    t.typeText("Welcome");
    t.key(.enter);
    t.settle(0.2);
    try std.testing.expectEqualStrings("Notes", state.doc.pageName(3));
    try std.testing.expect(t.hasText("Another page has that name."));

    // Another mode keeps the page shown.
    state.showPage(1);
    state.switchMode("dark");
    try std.testing.expectEqual(@as(usize, 1), state.doc.page);
    try std.testing.expectEqual(document.Color.hex(0x1F1B16), state.doc.background.?);

    state.saveTo(design);
    try std.testing.expect(!state.dirty());
    state.openPath(design);
    try std.testing.expectEqual(@as(usize, 4), state.doc.pageCount());
    try std.testing.expectEqualStrings("Notes", state.doc.pageName(3));
    try std.testing.expectEqual(@as(f32, 120), state.doc.find(try named(&state, "title")).?.y);
    state.showPage(1);
    // avatar, greeting, start and its label, and the dot.
    try std.testing.expectEqual(@as(usize, 5), state.doc.shapes.items.len);
    try std.testing.expectEqualStrings("dark", state.source.activeMode());

    // Deleting the page shown shows the one before it, or after the first.
    try state.deletePage(state.doc.pageId(1));
    try std.testing.expectEqualStrings("Deleted Welcome", state.status_buf[0..state.status_len]);
    try std.testing.expectEqual(@as(usize, 3), state.doc.pageCount());
    try std.testing.expectEqualStrings("Sign in", state.doc.pageName(state.doc.page));
    try state.deletePage(state.doc.pageId(0));
    try std.testing.expectEqualStrings("Components", state.doc.pageName(state.doc.page));
    // Another page goes without changing the one shown; the last one stays.
    try state.deletePage(state.doc.pageId(1));
    try std.testing.expectEqualStrings("Components", state.doc.pageName(state.doc.page));
    try std.testing.expectError(error.LastPage, state.deletePage(state.doc.pageId(0)));
    try std.testing.expectEqual(@as(usize, 1), state.doc.pageCount());
}

test "⌘K finds a layer on any page and goes there without touching the design or undo" {
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    state.openPath("examples/pages.kw");
    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();
    const revision = state.doc.revision;
    const shapes = state.doc.shapes.items.len;
    try std.testing.expect(!state.layers_open);

    // Three layers are called "label": the button's own on Components and
    // one in each instance of it, told apart by page and frame.
    _ = t.shortcut(.{ .key = 'k', .cmd = true });
    t.settle(0.1);
    try std.testing.expect(state.search.open);
    t.typeText("label");
    t.settle(0.1);
    for ([_][]const u8{ "in button", "in submit", "in start", "Components", "Sign in", "Welcome" }) |text| try std.testing.expect(t.hasText(text));
    t.key(.down);
    t.key(.down);
    t.key(.enter);
    t.settle(0.4);
    try std.testing.expect(!state.search.open);
    try std.testing.expectEqual(@as(usize, 1), state.doc.page);
    const label = state.doc.primarySelected().?;
    try std.testing.expectEqualStrings("label", label.name);
    try std.testing.expectEqualStrings("start", state.doc.find(label.parent.?).?.name);
    try std.testing.expectEqual(@as(usize, 1), state.doc.selection.items.len);
    // Centered between the panels, with its row shown in Layers.
    try std.testing.expect(state.layers_open);
    const r = onScreen(&state, label.id);
    try std.testing.expectApproxEqAbs(state.workspace.x + state.workspace.w / 2, r.x + r.w / 2, 0.5);
    try std.testing.expectApproxEqAbs(state.workspace.h / 2, r.y + r.h / 2, 0.5);
    const row = t.findText("label").?;
    try std.testing.expect(row.x < @import("theme.zig").layers_width);
    try std.testing.expectEqual(revision, state.doc.revision);
    try std.testing.expect(!state.doc.canUndo());
    try std.testing.expectEqual(@as(usize, 0), state.doc.pages.items[0].parked.undo_stack.items.len);

    // Escape, or a click outside, closes the search and changes nothing.
    const pan = state.cv.pan;
    _ = t.shortcut(.{ .key = 'k', .cmd = true });
    t.typeText("hint");
    t.settle(0.1);
    t.key(.escape);
    t.settle(0.1);
    try std.testing.expect(!state.search.open);
    try std.testing.expectEqual(label.id, state.doc.primarySelected().?.id);
    try t.clickText("Search all pages…");
    t.typeText("hint");
    t.settle(0.1);
    t.click(state.workspace.x + 200, 600);
    t.settle(0.1);
    try std.testing.expect(!state.search.open);
    try std.testing.expectEqual(@as(usize, 1), state.doc.page);
    try std.testing.expectEqual(label.id, state.doc.primarySelected().?.id);
    try std.testing.expectEqual(pan, state.cv.pan);

    // The two "hint"s on Sign in name the field each is in; the top one
    // comes first, and Return goes back to Sign in for it.
    _ = t.shortcut(.{ .key = 'k', .cmd = true });
    t.typeText("hint");
    t.settle(0.1);
    try std.testing.expect(t.hasText("in password") and t.hasText("in email"));
    t.key(.enter);
    t.settle(0.4);
    try std.testing.expectEqual(@as(usize, 0), state.doc.page);
    const hint = state.doc.primarySelected().?;
    try std.testing.expectEqualStrings("hint", hint.name);
    try std.testing.expectEqualStrings("password", state.doc.find(hint.parent.?).?.name);
    try std.testing.expectEqual(revision, state.doc.revision);
    try std.testing.expectEqual(shapes, state.doc.shapes.items.len);
    try std.testing.expect(!state.doc.canUndo());
    try std.testing.expect(!state.dirty());
}

test "the search names instances of imported components nested in a frame" {
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    state.openPath("examples/dialog.kw");
    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();
    _ = t.shortcut(.{ .key = 'k', .cmd = true });
    t.typeText("Button.button");
    t.settle(0.1);
    try std.testing.expect(t.hasText("Instance of Button.button"));
    try std.testing.expect(t.hasText("in dialog"));
    t.key(.enter);
    t.settle(0.3);
    try std.testing.expectEqual(try named(&state, "discard"), state.doc.primarySelected().?.id);
}

test "a design that imports files opens and switches modes in the editor" {
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    state.openPath("examples/dialog.kw");
    try std.testing.expectEqualStrings("Opened dialog.kw", state.status_buf[0..state.status_len]);
    // The library's dark mode, listed and applied through the reopen.
    const modes = try state.source.modes(gpa);
    defer gpa.free(modes);
    try std.testing.expectEqual(@as(usize, 1), modes.len);
    try std.testing.expectEqualStrings("dark", modes[0]);
    const Color = document.Color;
    try std.testing.expectEqual(Color.hex(0xF5F1EA), state.doc.background.?);
    state.switchMode("dark");
    try std.testing.expectEqualStrings("Showing dark", state.status_buf[0..state.status_len]);
    try std.testing.expectEqual(Color.hex(0x14110E), state.doc.background.?);
    // Inside the imported button too.
    try std.testing.expectEqual(Color.hex(0xF5F1EA), state.doc.find(try named(&state, "discard")).?.fill.?);
    state.switchMode("");
    try std.testing.expectEqual(Color.hex(0x1F1B16), state.doc.find(try named(&state, "discard")).?.fill.?);
}

test "a .kannwas design with mixed imports opens, edits and saves in place" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Designs from before .kw, such as a modular DESIGN.kannwas, may import
    // either extension, and a .kw file may import a .kannwas one.
    const tokens = "kannwas 2\n\nexport colors = tokens {\n  ink: #1F1B16\n}\n";
    const button = "kannwas 2\n\nimport \"tokens.kannwas\"\n\nexport pill = frame {width: 80, height: 32, fill: colors.ink}\n";
    try tmp.dir.createDirPath(io, "lib");
    try tmp.dir.writeFile(io, .{ .sub_path = "lib/tokens.kannwas", .data = tokens });
    try tmp.dir.writeFile(io, .{ .sub_path = "lib/button.kw", .data = button });
    try tmp.dir.writeFile(io, .{ .sub_path = "DESIGN.kannwas", .data =
        \\kannwas 2
        \\
        \\import "lib/tokens.kannwas"
        \\import "lib/button.kw" as Button
        \\
        \\ok = frame : Button.pill {left: 10, top: 20}
        \\
    });
    var buf: [256]u8 = undefined;
    const design = try std.mem.print(&buf, ".zig-cache/tmp/{s}/DESIGN.kannwas", .{tmp.sub_path});

    var state = try App.init(gpa, io);
    defer state.deinit();
    state.openPath(design);
    try std.testing.expectEqualStrings("Opened DESIGN.kannwas", state.status_buf[0..state.status_len]);
    _ = try named(&state, "ok");
    _ = try state.doc.addShape(.ellipse, 10, 20, 30, 40);
    try std.testing.expect(state.dirty());
    // Save, as ⌘S does: to the design's own file, under its own name.
    state.saveTo(state.path.?);
    try std.testing.expectEqualStrings("Saved DESIGN.kannwas", state.status_buf[0..state.status_len]);
    try std.testing.expectEqualStrings("DESIGN.kannwas", std.Io.Dir.path.basename(state.path.?));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "DESIGN.kw", .{}));
    const saved = try tmp.dir.readFileAlloc(io, "DESIGN.kannwas", gpa, .limited(1 << 20));
    defer gpa.free(saved);
    try std.testing.expect(std.mem.find(u8, saved, "import \"lib/tokens.kannwas\"\nimport \"lib/button.kw\" as Button\n") != null);
    try std.testing.expect(std.mem.find(u8, saved, "ellipse") != null);
    // The imported files stay as they were.
    const kept = try tmp.dir.readFileAlloc(io, "lib/button.kw", gpa, .limited(1 << 20));
    defer gpa.free(kept);
    try std.testing.expectEqualStrings(button, kept);

    state.openPath(design);
    try std.testing.expectEqualStrings("Opened DESIGN.kannwas", state.status_buf[0..state.status_len]);
    try std.testing.expect(!state.dirty());
}

test "the example Figma file imports" {
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    state.openPath("examples/figma-sample.fig");
    try std.testing.expect(std.mem.startsWith(u8, state.status_buf[0..state.status_len], "Imported figma-sample.fig."));
    _ = try named(&state, "Component 2");
}

test "new designs save as version 2, and other versions are refused" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [256]u8 = undefined;
    const design = try std.mem.print(&buf, ".zig-cache/tmp/{s}/new.kw", .{tmp.sub_path});
    var old_buf: [256]u8 = undefined;
    const old = try std.mem.print(&old_buf, ".zig-cache/tmp/{s}/old.kw", .{tmp.sub_path});
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "old.kw", .data = "kannwas 99\n\nb = frame {width: 10, height: 10}\n" });

    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    state.saveTo(design);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, design, gpa, .limited(1 << 20));
    defer gpa.free(bytes);
    try std.testing.expect(std.mem.startsWith(u8, bytes, "kannwas 2\n"));

    const count = state.doc.shapes.items.len;
    state.openPath(old);
    try std.testing.expectEqualStrings("Couldn't open old.kw: uses a format version this kann-was can't read (line 1)", state.status_buf[0..state.status_len]);
    try std.testing.expectEqual(count, state.doc.shapes.items.len);
    try std.testing.expectEqualStrings("new.kw", std.Io.Dir.path.basename(state.path.?));

    state.openPath(design);
    try std.testing.expectEqual(count, state.doc.shapes.items.len);
    try std.testing.expectEqualStrings("Opened new.kw", state.status_buf[0..state.status_len]);
}

test "a Figma file imports unsaved, saves only as a design and reopens edited" {
    const io = std.testing.io;
    const figma = @embedFile("testdata/fig/structure.fig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "Website.fig", .data = figma });
    var buf: [256]u8 = undefined;
    const fig_path = try std.mem.print(&buf, ".zig-cache/tmp/{s}/Website.fig", .{tmp.sub_path});
    var design_buf: [256]u8 = undefined;
    const design = try std.mem.print(&design_buf, ".zig-cache/tmp/{s}/Website.kw", .{tmp.sub_path});

    var state = try App.init(gpa, io);
    defer state.deinit();
    state.openPath(fig_path);
    try std.testing.expectEqualStrings("Imported Website.fig. 1 kind of thing couldn't be kept; the notes are at the top of the design.", state.status_buf[0..state.status_len]);
    // The import has no file yet: it counts as unsaved and Save asks where.
    try std.testing.expect(state.path == null);
    try std.testing.expect(state.dirty());
    try std.testing.expectEqualStrings("Website.fig", state.import_name.?);

    state.saveTo(fig_path);
    try std.testing.expect(state.dirty());
    try std.testing.expect(std.mem.startsWith(u8, state.status_buf[0..state.status_len], "Choose a name ending in .kw"));

    const third = try named(&state, "Component 3");
    try state.doc.moveBy(third, 0, 30);
    const y = state.doc.find(third).?.y;
    const count = state.doc.shapes.items.len;
    state.saveTo(design);
    try std.testing.expect(!state.dirty());
    try std.testing.expectEqualStrings("Website.kw", std.Io.Dir.path.basename(state.path.?));

    state.openPath(design);
    try std.testing.expectEqualStrings("Opened Website.kw", state.status_buf[0..state.status_len]);
    try std.testing.expectEqual(count, state.doc.shapes.items.len);
    try std.testing.expectEqual(y, state.doc.find(try named(&state, "Component 3")).?.y);

    const after = try tmp.dir.readFileAlloc(io, "Website.fig", gpa, .limited(1 << 20));
    defer gpa.free(after);
    try std.testing.expectEqualSlices(u8, figma, after);
}

test "a damaged Figma file keeps the current design" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "broken.fig", .data = "not a figma file" });
    var buf: [256]u8 = undefined;
    const path = try std.mem.print(&buf, ".zig-cache/tmp/{s}/broken.fig", .{tmp.sub_path});
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    const count = state.doc.shapes.items.len;
    state.openPath(path);
    try std.testing.expect(std.mem.startsWith(u8, state.status_buf[0..state.status_len], "Couldn't import broken.fig: "));
    try std.testing.expectEqual(count, state.doc.shapes.items.len);
    try std.testing.expect(state.import_name == null);
}

test "opening a file that isn't a design keeps the current one and logs why" {
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    const count = state.doc.shapes.items.len;
    _ = log.captured();
    state.openPath("build.zig");
    try std.testing.expectEqual(count, state.doc.shapes.items.len);
    try std.testing.expect(state.path == null);
    try std.testing.expect(std.mem.startsWith(u8, state.status_buf[0..state.status_len], "Couldn't open build.zig"));
    try std.testing.expectEqualStrings("error(app): Couldn't open build.zig: not a kann-was design (line 1); path: build.zig\n", log.captured());
}

test "moving a frame with arrows or the inspector carries its children" {
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();
    const frame = try state.doc.addShape(.rect, 100, 100, 200, 100);
    const child = try state.doc.addShape(.text, 120, 130, 80, 24);
    (try state.doc.edit(child)).parent = frame;

    try state.doc.select(frame);
    t.key(.right); // GTK delivers arrows as named keys
    _ = t.shortcut(.{ .key = ui.Shortcut.down, .shift = true });
    try std.testing.expectEqual(101, state.doc.find(frame).?.x);
    try std.testing.expectEqual(121, state.doc.find(child).?.x);
    try std.testing.expectEqual(140, state.doc.find(child).?.y);

    // A frame and its child selected together move once.
    try state.doc.addToSelection(child);
    t.key(.left);
    try std.testing.expectEqual(120, state.doc.find(child).?.x);

    // ⌘Z takes back the last nudge for both.
    _ = t.shortcut(.{ .key = 'z', .cmd = true });
    try std.testing.expectEqual(121, state.doc.find(child).?.x);
    try std.testing.expectEqual(101, state.doc.find(frame).?.x);
}

test "moving a component instance carries its label, in the editor and the saved file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [256]u8 = undefined;
    const path = try std.mem.print(&buf, ".zig-cache/tmp/{s}/components.kw", .{tmp.sub_path});
    const orig = try std.Io.Dir.cwd().readFileAlloc(io, "examples/components.kw", gpa, .limited(1 << 20));
    defer gpa.free(orig);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = orig });

    var state = try App.init(gpa, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();
    state.openPath(path);
    t.settle(0.1);
    var cancel: ?u32 = null;
    for (state.doc.shapes.items) |sh| if (std.mem.eql(u8, sh.name, "cancel")) {
        cancel = sh.id;
    };
    var label: ?u32 = null;
    for (state.doc.shapes.items) |sh| if (sh.parent == cancel.?) {
        label = sh.id;
    };
    const button_x = state.doc.find(cancel.?).?.x;
    const label_x = state.doc.find(label.?).?.x;

    try state.doc.select(cancel.?);
    t.key(.right); // GTK delivers arrows as named keys
    _ = t.shortcut(.{ .key = ui.Shortcut.right, .shift = true });
    try std.testing.expectEqual(button_x + 11, state.doc.find(cancel.?).?.x);
    try std.testing.expectEqual(label_x + 11, state.doc.find(label.?).?.x);

    state.saveTo(path);
    const saved = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20));
    defer gpa.free(saved);
    try std.testing.expect(std.mem.find(u8, saved, "left: 261,") != null);
    try std.testing.expect(std.mem.find(u8, saved, "label {contents: copy.cancel, fill: colors.ink}") != null);
}

const Id = @import("document.zig").Id;

fn named(state: *App, name: []const u8) !Id {
    for (state.doc.shapes.items) |s| if (std.mem.eql(u8, s.name, name)) return s.id;
    return error.TestNoSuchLayer;
}

/// A shape's bounds on screen.
fn onScreen(state: *App, id: Id) ui.Rect {
    const s = state.doc.find(id).?;
    const r = state.cv.rectToScreen(.{ .x = s.x, .y = s.y, .w = s.w, .h = s.h });
    return .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h };
}

/// Where the icon named `name` was drawn in the last frame, for buttons
/// that show only an icon.
fn findIcon(t: *ui.Tester, name: []const u8) ?ui.Rect {
    for (t.ctx.nodes.items) |n| switch (n.content) {
        .icon => |i| if (std.mem.eql(u8, i.name, name)) return n.rect,
        else => {},
    };
    return null;
}

test "⌘⇧Z and ⌘Y redo what ⌘Z took back, and ⌘Z waits for a drag to end" {
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();
    const before = state.doc.shapes.items.len;

    t.typeText("r");
    t.drag(500, 300, 640, 420);
    const id = state.doc.primarySelected().?.id;
    _ = t.shortcut(.{ .key = 'z', .cmd = true });
    try std.testing.expectEqual(before, state.doc.shapes.items.len);
    _ = t.shortcut(.{ .key = 'z', .cmd = true, .shift = true });
    try std.testing.expectEqual(before + 1, state.doc.shapes.items.len);
    _ = t.shortcut(.{ .key = 'z', .cmd = true });
    _ = t.shortcut(.{ .key = 'y', .cmd = true });
    try std.testing.expect(state.doc.find(id) != null);
    try std.testing.expect(!state.doc.canRedo());

    // Undo in the middle of a move would pull the shape out from under the
    // gesture, so it is ignored until the pointer comes up.
    const x = state.doc.find(id).?.x;
    t.down(570, 360);
    t.move(600, 360);
    _ = t.shortcut(.{ .key = 'z', .cmd = true });
    _ = t.shortcut(.{ .key = 'z', .cmd = true, .shift = true });
    t.up();
    try std.testing.expectApproxEqAbs(x + 30 / state.cv.zoom, state.doc.find(id).?.x, 0.01);
    _ = t.shortcut(.{ .key = 'z', .cmd = true });
    try std.testing.expectEqual(x, state.doc.find(id).?.x);
    try std.testing.expectEqual(before + 1, state.doc.shapes.items.len);
}

test "a pointer the system takes away puts a dragged shape back" {
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();
    const sun = try named(&state, "Sun");
    const start = state.doc.find(sun).?.x;
    const steps = state.doc.undo_stack.items.len;

    const r = onScreen(&state, sun);
    t.down(r.x + r.w / 2, r.y + r.h / 2);
    t.move(r.x + r.w / 2 + 40, r.y + r.h / 2);
    try std.testing.expect(state.doc.find(sun).?.x > start);
    t.ctx.input.pointer_cancelled = true;
    t.frame();
    try std.testing.expectEqual(start, state.doc.find(sun).?.x);
    try std.testing.expectEqual(steps, state.doc.undo_stack.items.len);
    try std.testing.expect(!state.pressing);
}

test "zoom shortcuts keep the middle of the workspace in place; ⌘1 fits again" {
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();
    const fit = state.cv.zoom;
    const mid: @TypeOf(state.cv.pan) = .{ .x = state.workspace.x + state.workspace.w / 2, .y = state.workspace.h / 2 };
    const anchor = state.cv.toDoc(mid);

    _ = t.shortcut(.{ .key = '=', .cmd = true });
    t.settle(0.1); // and is not fitted back on the next frame
    try std.testing.expectApproxEqAbs(fit * 1.25, state.cv.zoom, 1e-4);
    try std.testing.expectApproxEqAbs(anchor.x, state.cv.toDoc(mid).x, 0.01);
    try std.testing.expectApproxEqAbs(anchor.y, state.cv.toDoc(mid).y, 0.01);
    _ = t.shortcut(.{ .key = '-', .cmd = true });
    try std.testing.expectApproxEqAbs(fit, state.cv.zoom, 1e-4);
    _ = t.shortcut(.{ .key = '0', .cmd = true });
    try std.testing.expectApproxEqAbs(1, state.cv.zoom, 1e-4);
    try std.testing.expectApproxEqAbs(anchor.x, state.cv.toDoc(mid).x, 0.01);
    _ = t.shortcut(.{ .key = '1', .cmd = true });
    t.settle(0.1);
    try std.testing.expectApproxEqAbs(fit, state.cv.zoom, 1e-4);
    try std.testing.expect(!state.dirty());
}

test "the wheel pans the canvas and a pinch zooms about the fingers" {
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();
    const start = state.cv.pan;

    t.move(600, 400); // a move rebuilds the frame; the canvas must still ask for the wheel
    t.scroll(600, 400, 2); // two wheel lines of about 40 points
    t.settle(0.1);
    try std.testing.expectEqual(start.x, state.cv.pan.x);
    try std.testing.expectEqual(start.y + 80, state.cv.pan.y);

    const zoom = state.cv.zoom;
    const under = state.cv.toDoc(.{ .x = 300, .y = 500 });
    t.pinch(300, 500, 1.5, 0, 0);
    t.settle(0.1);
    try std.testing.expectApproxEqAbs(zoom * 1.5, state.cv.zoom, 1e-4);
    try std.testing.expectApproxEqAbs(under.x, state.cv.toDoc(.{ .x = 300, .y = 500 }).x, 0.01);
    try std.testing.expectApproxEqAbs(under.y, state.cv.toDoc(.{ .x = 300, .y = 500 }).y, 0.01);
    try std.testing.expect(!state.dirty());
}

test "a bar under the selection brings it forward, and hides while drawing" {
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();
    const sun = try named(&state, "Sun");
    try std.testing.expect(findIcon(&t, "chevron.up") == null);

    try state.doc.select(sun);
    t.settle(0.1);
    const forward = findIcon(&t, "chevron.up") orelse return error.TestNoSelectionBar;
    const shape = onScreen(&state, sun);
    try std.testing.expect(forward.y > shape.y + shape.h); // just below the shape
    const at = state.doc.indexOf(sun).?;
    t.click(forward.x + forward.w / 2, forward.y + forward.h / 2);
    try std.testing.expectEqual(at + 1, state.doc.indexOf(sun).?);
    try std.testing.expect(state.dirty());

    t.typeText("r"); // a drawing tool hides it, so it can't block the canvas
    t.settle(0.1);
    try std.testing.expect(findIcon(&t, "chevron.up") == null);
}

test "Enter edits a selected text layer, Escape keeps the text, and emptied text is removed" {
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();
    const title = try named(&state, "Title");
    const count = state.doc.shapes.items.len;

    try state.doc.select(title);
    t.key(.enter);
    t.settle(0.1);
    try std.testing.expectEqual(title, state.editing.?);
    t.typeText("Hello"); // replaces the text, which opens selected
    t.key(.escape);
    try std.testing.expectEqual(null, state.editing);
    try std.testing.expectEqualStrings("Hello", state.doc.find(title).?.text);
    _ = t.shortcut(.{ .key = 'z', .cmd = true });
    try std.testing.expectEqualStrings("Design anything.", state.doc.find(title).?.text);

    const r = onScreen(&state, title);
    t.doubleClick(r.x + r.w / 2, r.y + r.h / 2);
    t.settle(0.1);
    try std.testing.expectEqual(title, state.editing.?);
    t.key(.backspace);
    t.key(.enter);
    try std.testing.expectEqual(null, state.editing);
    try std.testing.expect(state.doc.find(title) == null);
    try std.testing.expectEqual(count - 1, state.doc.shapes.items.len);
    _ = t.shortcut(.{ .key = 'z', .cmd = true });
    try std.testing.expectEqualStrings("Design anything.", state.doc.find(title).?.text);
}

test "⌘A selects the layers that can be grabbed and ⌘D copies them in one step" {
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();
    const card = try named(&state, "Card");
    (try state.doc.edit(card)).locked = true;
    const n = state.doc.shapes.items.len;

    _ = t.shortcut(.{ .key = 'a', .cmd = true });
    t.settle(0.1);
    try std.testing.expectEqual(n - 1, state.doc.selection.items.len);
    try std.testing.expect(!state.doc.isSelected(card));
    var buf: [32]u8 = undefined;
    try std.testing.expect(t.hasText(try std.mem.print(&buf, "{d} selected", .{n - 1})));

    const steps = state.doc.undo_stack.items.len;
    _ = t.shortcut(.{ .key = 'd', .cmd = true });
    try std.testing.expectEqual(2 * n - 1, state.doc.shapes.items.len);
    for (state.doc.selection.items) |id| try std.testing.expect(id > n); // the copies
    try std.testing.expectEqual(steps + 1, state.doc.undo_stack.items.len);
    _ = t.shortcut(.{ .key = 'z', .cmd = true });
    try std.testing.expectEqual(n, state.doc.shapes.items.len);
}

test "in a narrow window opening one side panel closes the other" {
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();
    t.resize(800, 700);
    t.settle(0.2);

    _ = t.shortcut(.{ .key = 's', .shift = true });
    t.settle(0.2);
    try std.testing.expect(state.layers_open);
    _ = t.shortcut(.{ .key = 'e', .shift = true });
    t.settle(0.4);
    try std.testing.expect(state.inspector_open and !state.layers_open);
    _ = t.shortcut(.{ .key = 's', .shift = true });
    t.settle(0.4);
    try std.testing.expect(state.layers_open and !state.inspector_open);
    try std.testing.expect(t.hasText("Search all pages…") or t.hasText("Sun"));
}

test "shift-click in the layer list selects a range; the add key toggles one" {
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();
    _ = t.shortcut(.{ .key = 's', .shift = true });
    t.settle(0.2);
    const sun = try named(&state, "Sun");
    const hill = try named(&state, "Hill");
    const moon = try named(&state, "Moon");

    try t.clickText("Sun");
    t.setMods(.{ .shift = true });
    try t.clickText("Moon"); // Sun, Hill and Moon are adjacent in paint order
    t.setMods(.{});
    try std.testing.expectEqualSlices(Id, &.{ sun, hill, moon }, state.doc.selection.items);

    const mac = @import("builtin").os.tag == .macos;
    t.setMods(.{ .cmd = mac, .ctrl = !mac });
    try t.clickText("Hill");
    t.setMods(.{});
    try std.testing.expectEqualSlices(Id, &.{ sun, moon }, state.doc.selection.items);
    try std.testing.expect(!state.dirty());
}

test "the home button and the zoom percentage fit the artboard again" {
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();
    const fit = state.cv.zoom;

    _ = t.shortcut(.{ .key = '=', .cmd = true });
    t.settle(0.1);
    try t.clickText("kann-was");
    t.settle(0.1);
    try std.testing.expectApproxEqAbs(fit, state.cv.zoom, 1e-4);

    _ = t.shortcut(.{ .key = '=', .cmd = true });
    t.settle(0.1);
    var buf: [16]u8 = undefined;
    try t.clickText(try std.mem.print(&buf, "{d:.0}%", .{state.cv.zoom * 100}));
    t.settle(0.1);
    try std.testing.expectApproxEqAbs(fit, state.cv.zoom, 1e-4);
}

test "clicking a status message clears it and opens the search" {
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();
    state.openPath("build.zig");
    t.settle(0.1);
    const msg = state.status_buf[0..state.status_len];
    try std.testing.expect(std.mem.startsWith(u8, msg, "Couldn't open build.zig"));
    var pill: ?ui.Rect = null;
    for (t.ctx.nodes.items) |n| switch (n.content) {
        .text => |tx| if (std.mem.startsWith(u8, tx.str, "Couldn't open")) {
            pill = n.rect;
        },
        else => {},
    };
    const r = pill orelse return error.TestNoStatus;
    t.click(r.x + 4, r.y + r.h / 2);
    t.settle(0.2);
    try std.testing.expectEqual(0, state.status_len);
    try std.testing.expect(state.search.open);
    t.typeText("moon"); // the search has the keyboard
    t.settle(0.2);
    try std.testing.expect(t.hasText("Moon"));
    try std.testing.expect(!t.hasText("Sun"));
}

test "the selection bar sits above a shape near the bottom and hides when it's off screen" {
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();
    const footnote = try named(&state, "Footnote");
    try state.doc.select(footnote);
    state.fitted = false;
    state.cv.pan.y = 700 - (footnote_bottom: {
        const f = state.doc.find(footnote).?;
        break :footnote_bottom (f.y + f.h) * state.cv.zoom;
    }); // the shape ends 100 points above the window's bottom
    t.settle(0.1);
    const shape = onScreen(&state, footnote);
    const bar = findIcon(&t, "chevron.up") orelse return error.TestNoSelectionBar;
    try std.testing.expect(bar.y + bar.h < shape.y); // no room below it

    state.cv.pan.x -= 3000; // the shape is far left of the workspace
    t.settle(0.1);
    try std.testing.expect(findIcon(&t, "chevron.up") == null);
}

test "a text layer removed while it is being edited closes the editor" {
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();
    const title = try named(&state, "Title");
    try state.doc.select(title);
    t.key(.enter);
    t.settle(0.1);
    try std.testing.expectEqual(title, state.editing.?);

    try state.doc.remove(title); // as an undo or another tool would
    t.settle(0.1);
    try std.testing.expectEqual(null, state.editing);
    t.typeText("v"); // keys reach the editor again: back to the select tool
    try std.testing.expectEqual(.select, state.cv.tool);
    t.typeText("r");
    try std.testing.expectEqual(.rect, state.cv.tool);
}

test "hovering a shape with another selected shows the distance, and only until either ends" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [256]u8 = undefined;
    const svg_path = try std.mem.print(&buf, ".zig-cache/tmp/{s}/poster.svg", .{tmp.sub_path});
    const svg = @import("svg.zig");

    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();
    const before = try svg.allocPrint(gpa, &state.doc);
    defer gpa.free(before);
    const button = try named(&state, "Button");

    // Title's bottom (324) to Button's top (460), in design units at any zoom.
    try state.doc.select(try named(&state, "Title"));
    const b = onScreen(&state, button);
    t.move(b.x + b.w * 0.8, b.y + b.h * 0.15);
    t.settle(0.1);
    try std.testing.expect(t.hasText("136"));
    try std.testing.expect(findIcon(&t, "chevron.up") != null); // the selection bar stays
    _ = t.shortcut(.{ .key = '=', .cmd = true });
    const z = onScreen(&state, button);
    t.move(z.x + z.w * 0.8, z.y + z.h * 0.15);
    t.settle(0.1);
    try std.testing.expect(t.hasText("136"));

    // Measuring changes nothing in the design or what is exported.
    try std.testing.expect(!state.dirty());
    try std.testing.expect(!state.doc.canUndo());
    state.exportSvg(svg_path);
    const exported = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, svg_path, gpa, .limited(1 << 20));
    defer gpa.free(exported);
    try std.testing.expectEqualStrings(before, exported);

    // Off the canvas, onto the bottom bar: gone, and the bar is back.
    t.move(100, 780);
    t.settle(0.1);
    try std.testing.expect(!t.hasText("136"));
    try std.testing.expect(findIcon(&t, "chevron.up") != null);

    // Back over Button, then Escape ends the selection and the guides.
    t.move(z.x + z.w * 0.8, z.y + z.h * 0.15);
    t.settle(0.1);
    try std.testing.expect(t.hasText("136"));
    t.key(.escape);
    t.settle(0.1);
    try std.testing.expect(!t.hasText("136"));

    // With guides showing, a click still selects the hovered shape and a
    // drag still moves it.
    try state.doc.select(try named(&state, "Title"));
    t.settle(0.1);
    try std.testing.expect(t.hasText("136"));
    t.click(z.x + z.w * 0.8, z.y + z.h * 0.15);
    try std.testing.expectEqual(button, state.doc.primarySelected().?.id);
    const x = state.doc.find(button).?.x;
    t.drag(z.x + z.w * 0.8, z.y + z.h * 0.15, z.x + z.w * 0.8 + 50, z.y + z.h * 0.15);
    try std.testing.expectApproxEqAbs(x + 50 / state.cv.zoom, state.doc.find(button).?.x, 0.01);
    try std.testing.expect(!t.hasText("136"));
}

/// Runs git in `root` and returns its output (owned), failing unless it
/// exits with 0.
fn gitOut(root: []const u8, args: []const []const u8) ![]u8 {
    var argv: [12][]const u8 = undefined;
    argv[0..3].* = .{ "git", "-C", root };
    @memcpy(argv[3..][0..args.len], args);
    const r = try std.process.run(gpa, std.testing.io, .{ .argv = argv[0 .. 3 + args.len] });
    defer gpa.free(r.stderr);
    errdefer gpa.free(r.stdout);
    if (r.term != .exited or r.term.exited != 0) return error.GitFailed;
    return r.stdout;
}

test "saved edits accumulate in Changes until the user commits only the design" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var buf: [512]u8 = undefined;
    const design = try std.mem.print(&buf, "{s}/poster.kw", .{root});

    var state = try App.init(gpa, io);
    defer state.deinit();
    state.saveTo(design);
    // The test sets up and checks the repository with the git command.
    gpa.free(gitOut(root, &.{"--version"}) catch |e| return if (e == error.FileNotFound) error.SkipZigTest else e);

    // A repository with another file staged, which must stay staged and
    // out of the design's commit.
    for ([_][]const []const u8{
        &.{ "init", "-q" },
        &.{ "config", "user.name", "Test" },
        &.{ "config", "user.email", "test@example.com" },
        &.{ "config", "commit.gpgsign", "false" },
    }) |args| gpa.free(try gitOut(root, args));
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "draft\n" });
    gpa.free(try gitOut(root, &.{ "add", "notes.txt" }));

    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();
    _ = t.shortcut(.{ .key = 'g', .shift = true });
    t.settle(0.1);
    try std.testing.expect(t.hasText("Saved, not committed"));
    try std.testing.expect(t.containsText("Never committed"));

    // Unsaved edits are told apart and keep Commit from taking anything.
    _ = try state.doc.addShape(.rect, 10, 20, 30, 40);
    t.typeText("First poster");
    t.settle(0.1);
    try std.testing.expect(t.hasText("Unsaved edits"));
    try std.testing.expect(t.hasText("Save first to commit."));
    state.commitDesign();
    try std.testing.expectError(error.GitFailed, gitOut(root, &.{ "rev-parse", "-q", "--verify", "HEAD" }));

    // Saves accumulate, also across reopening, until the commit.
    state.saveTo(design);
    _ = try state.doc.addShape(.ellipse, 50, 60, 70, 80);
    state.saveTo(design);
    state.openPath(design);
    t.settle(0.1);
    try std.testing.expect(!t.hasText("Unsaved edits"));
    try std.testing.expect(state.changes.pending());
    state.commitDesign();
    try std.testing.expect(std.mem.startsWith(u8, state.status_buf[0..state.status_len], "Committed poster.kw as "));
    try std.testing.expect(!state.changes.pending());
    try std.testing.expectEqualStrings("", state.changes.message.text());

    const committed = try gitOut(root, &.{ "show", "--name-only", "--format=%s", "HEAD" });
    defer gpa.free(committed);
    try std.testing.expectEqualStrings("First poster\n\nposter.kw\n", committed);
    const staged = try gitOut(root, &.{ "diff", "--cached", "--name-only" });
    defer gpa.free(staged);
    try std.testing.expectEqualStrings("notes.txt\n", staged);

    // The next saved edit is pending again, against the commit.
    try state.doc.moveBy(state.doc.shapes.items[0].id, 5, 0);
    state.saveTo(design);
    t.settle(0.1);
    try std.testing.expectEqual(.changed, state.changes.status.?.state);
    try std.testing.expect(t.containsText("lines since the last commit"));
}

test "Changes says why a design can't be committed and offers to track a folder outside git" {
    const io = std.testing.io;
    var state = try App.init(gpa, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();
    _ = t.shortcut(.{ .key = 'g', .shift = true });
    t.settle(0.1);
    try std.testing.expect(t.hasText("Save this design to track its changes in git."));

    // A folder under /tmp is in no repository, as the git tests assume.
    var bytes: [8]u8 = undefined;
    io.random(&bytes);
    var root_buf: [64]u8 = undefined;
    const root = try std.mem.print(&root_buf, "/tmp/kann-was-changes-{s}", .{&std.fmt.bytesToHex(bytes, .lower)});
    try std.Io.Dir.cwd().createDirPath(io, root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    var buf: [128]u8 = undefined;
    const design = try std.mem.print(&buf, "{s}/poster.kw", .{root});
    state.saveTo(design);
    t.settle(0.1);
    try std.testing.expect(t.hasText("This design's folder isn't in a git repository."));
    try std.testing.expect(t.hasText("Start tracking"));

    // A commit asks for a message first, then names what stands in its way.
    state.commitDesign();
    t.settle(0.1);
    try std.testing.expect(t.hasText("Couldn't commit: write a message first"));
    state.changes.message.set("Poster");
    state.commitDesign();
    t.settle(0.1);
    try std.testing.expect(t.hasText("Couldn't commit: the folder isn't in a git repository"));

    // In a repository whose .gitignore excludes it, it can't be committed.
    try @import("git.zig").startTracking(io, gpa, design, null);
    var dir = try std.Io.Dir.cwd().openDir(io, root, .{});
    defer dir.close(io);
    try dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "poster.kw\n" });
    state.refreshChanges();
    t.settle(0.1);
    try std.testing.expect(t.hasText(".gitignore excludes this design, so it can't be committed."));
    state.commitDesign();
    t.settle(0.1);
    try std.testing.expect(t.hasText("Couldn't commit: .gitignore excludes this design"));
}

test "auto layout in the editor lays text out in its fonts and grows its frame" {
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    state.perform(.new);
    const d = &state.doc;
    _ = try d.insert(.{ .id = 1, .kind = .rect, .name = "Card", .x = 0, .y = 0, .w = 120, .h = 60, .reflow = true });
    // One line in its box as written, many in its fonts at this width.
    _ = try d.insert(.{ .id = 2, .kind = .text, .name = "Body", .x = 10, .y = 10, .w = 100, .h = 20, .font_size = 16, .wrap = true, .parent = 1, .text = "A sentence long enough to need several lines {{dot}} in a box this narrow" });
    _ = try d.insert(.{ .id = 3, .kind = .ellipse, .name = "dot", .x = 0, .y = 0, .w = 8, .h = 8, .parent = 1, .@"inline" = true });
    _ = try d.insert(.{ .id = 4, .kind = .rect, .name = "Rule", .x = 10, .y = 40, .w = 100, .h = 1, .parent = 1 });
    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();
    t.settle(0.3);
    const body = d.find(2).?;
    try std.testing.expect(body.h > 40);
    // What's below the text moves down by as much, and the frame grows.
    try std.testing.expectApproxEqAbs(@as(f32, 40) + body.h - 20, d.find(4).?.y, 0.01);
    try std.testing.expect(d.find(1).?.h > 60);
    // The mark sits inside the text's box.
    const dot = d.find(3).?;
    try std.testing.expect(dot.y >= body.y and dot.y + dot.h <= body.y + body.h + 0.01);
}

// ---- file actions -------------------------------------------------------------

const nanoui = @import("nanoui");

/// answers the system dialogs in place of the user: the path the next
/// open and save dialogs choose (null cancels), the button every message
/// box gets, and what the app asked.
const answers = struct {
    var open_path: ?[]const u8 = null;
    var save_path: ?[]const u8 = null;
    var button: usize = 0;
    var messages: usize = 0;
    var saves: usize = 0;
    var title_buf: [200]u8 = undefined;
    var title: []const u8 = "";
    var name_buf: [200]u8 = undefined;
    var name: []const u8 = "";

    const dialogs: @import("app.zig").Dialogs = .{ .open = openPicked, .save = saveAt, .message = answer };

    fn reset() void {
        open_path = null;
        save_path = null;
        button = 0;
        messages = 0;
        saves = 0;
        title = "";
        name = "";
    }

    fn Ret(comptime f: anytype) type {
        return @typeInfo(@TypeOf(f)).@"fn".return_type.?;
    }

    fn openPicked(a: std.mem.Allocator, _: nanoui.dialog.OpenOptions) Ret(nanoui.dialog.open) {
        const p = open_path orelse return null;
        const list = a.alloc([]u8, 1) catch @panic("OOM");
        list[0] = a.dupe(u8, p) catch @panic("OOM");
        return list;
    }

    fn saveAt(a: std.mem.Allocator, opts: nanoui.dialog.SaveOptions) Ret(nanoui.dialog.save) {
        saves += 1;
        name = std.mem.print(&name_buf, "{s}", .{opts.name}) catch unreachable;
        const p = save_path orelse return null;
        return a.dupe(u8, p) catch @panic("OOM");
    }

    fn answer(opts: nanoui.dialog.MessageOptions) nanoui.dialog.MessageResult {
        messages += 1;
        title = std.mem.print(&title_buf, "{s}", .{opts.title}) catch unreachable;
        return .{ .button = button };
    }
};

fn status(state: *const App) []const u8 {
    return state.status_buf[0..state.status_len];
}

test "file actions ask through the system dialogs and do what the user answered" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var bufs: [4][256]u8 = undefined;
    const design = try std.mem.print(&bufs[0], ".zig-cache/tmp/{s}/poster.kw", .{tmp.sub_path});
    const svg_path = try std.mem.print(&bufs[1], ".zig-cache/tmp/{s}/poster.svg", .{tmp.sub_path});
    const png_path = try std.mem.print(&bufs[3], ".zig-cache/tmp/{s}/badge.png", .{tmp.sub_path});
    const legacy = try std.mem.print(&bufs[2], ".zig-cache/tmp/{s}/old.kannwas", .{tmp.sub_path});

    var state = try App.init(gpa, io);
    defer state.deinit();
    state.dialogs = answers.dialogs;
    answers.reset();

    // Save without a file asks where, suggesting the design's name.
    answers.save_path = design;
    state.perform(.save);
    try std.testing.expectEqualStrings("Untitled.kw", answers.name);
    try std.testing.expectEqualStrings(design, state.path.?);
    try std.testing.expect(!state.dirty());
    // With a file, Save writes it without asking; cancelling Save As keeps it.
    _ = try state.doc.addShape(.rect, 1, 2, 3, 4);
    state.perform(.save);
    try std.testing.expectEqual(@as(usize, 1), answers.saves);
    try std.testing.expect(!state.dirty());
    answers.save_path = null;
    state.perform(.save_as);
    try std.testing.expectEqualStrings("poster.kw", answers.name);
    try std.testing.expectEqualStrings(design, state.path.?);

    // Export SVG suggests the design's name with .svg and writes there.
    answers.save_path = svg_path;
    state.perform(.export_svg);
    try std.testing.expectEqualStrings("poster.svg", answers.name);
    try std.testing.expectEqualStrings("Exported poster.svg", status(&state));
    const svg_text = try tmp.dir.readFileAlloc(io, "poster.svg", gpa, .unlimited);
    defer gpa.free(svg_text);
    try std.testing.expect(std.mem.startsWith(u8, svg_text, "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<svg "));

    // Export PNG takes one selected layer, named after it without what a
    // file's name can't hold, and changes nothing in the design.
    const badge = try state.doc.addShape(.rect, -30, 10, 40, 25);
    try state.doc.setName(badge, "Badge / new");
    const revision = state.doc.revision;
    answers.name = "";
    answers.save_path = png_path;
    try state.doc.selectAll();
    state.perform(.export_png);
    try std.testing.expectEqualStrings("", answers.name); // not asked
    try std.testing.expectEqualStrings("Select one layer to export it as PNG", status(&state));
    try state.doc.select(badge);
    state.perform(.export_png);
    try std.testing.expectEqualStrings("Badge - new.png", answers.name);
    try std.testing.expectEqualStrings("Exported badge.png (80 × 50)", status(&state));
    state.png_scale = 3;
    state.perform(.export_png);
    try std.testing.expectEqualStrings("Exported badge.png (120 × 75)", status(&state));
    const png_bytes = try tmp.dir.readFileAlloc(io, "badge.png", gpa, .unlimited);
    defer gpa.free(png_bytes);
    try std.testing.expect(std.mem.startsWith(u8, png_bytes, "\x89PNG\r\n"));
    try std.testing.expectEqual(revision, state.doc.revision);
    try state.doc.remove(badge);

    // New with unsaved edits asks first; Cancel keeps them, Discard doesn't.
    _ = try state.doc.addShape(.ellipse, 5, 6, 7, 8);
    const shapes = state.doc.shapes.items.len;
    answers.button = 1;
    state.perform(.new);
    try std.testing.expectEqualStrings("Discard unsaved changes?", answers.title);
    try std.testing.expectEqual(shapes, state.doc.shapes.items.len);
    try std.testing.expect(state.dirty());
    answers.button = 0;
    state.perform(.new);
    try std.testing.expectEqualStrings("New design", status(&state));
    try std.testing.expectEqual(@as(?[]const u8, null), state.path);
    try std.testing.expectEqual(@as(usize, 0), state.doc.shapes.items.len);

    // Open reads what the user picks; cancelling changes nothing.
    const asked = answers.messages;
    state.perform(.open);
    try std.testing.expectEqual(@as(?[]const u8, null), state.path);
    try std.testing.expectEqual(asked, answers.messages); // nothing unsaved to ask about
    answers.open_path = design;
    state.perform(.open);
    try std.testing.expectEqualStrings(design, state.path.?);
    try std.testing.expectEqual(shapes - 1, state.doc.shapes.items.len);

    // A design saved as .kannwas keeps that extension when saved again.
    state.saveTo(legacy);
    answers.save_path = null;
    state.perform(.save_as);
    try std.testing.expectEqualStrings("old.kannwas", answers.name);

    // A Figma file imports with its notes in a dialog, and saves under its name.
    answers.open_path = "examples/figma-sample.fig";
    state.perform(.open);
    try std.testing.expectEqualStrings("Imported figma-sample.fig", answers.title);
    try std.testing.expect(std.mem.startsWith(u8, status(&state), "Imported figma-sample.fig."));
    state.perform(.save_as);
    try std.testing.expectEqualStrings("figma-sample.kw", answers.name);

    // Deleting a page asks, naming it; Cancel keeps it.
    answers.button = 0;
    answers.open_path = "examples/pages.kw";
    state.perform(.open); // the import is unsaved: Discard
    try std.testing.expectEqual(@as(usize, 3), state.doc.pageCount());
    state.page_to_remove = state.doc.pageId(1);
    answers.button = 1;
    state.perform(.remove_page);
    try std.testing.expectEqualStrings("Delete the page “Welcome”?", answers.title);
    try std.testing.expectEqual(@as(usize, 3), state.doc.pageCount());
    answers.button = 0;
    state.perform(.remove_page);
    try std.testing.expectEqual(@as(usize, 2), state.doc.pageCount());
    try std.testing.expectEqualStrings("Deleted Welcome", status(&state));
}

test "start tracking asks before it makes a repository for the design's folder" {
    const io = std.testing.io;
    var state = try App.init(gpa, io);
    defer state.deinit();
    state.dialogs = answers.dialogs;
    answers.reset();
    // Without a file there's no folder to track.
    state.perform(.start_tracking);
    try std.testing.expectEqual(@as(usize, 0), answers.messages);

    var bytes: [8]u8 = undefined;
    io.random(&bytes);
    var root_buf: [64]u8 = undefined;
    const root = try std.mem.print(&root_buf, "/tmp/kann-was-track-{s}", .{&std.fmt.bytesToHex(bytes, .lower)});
    try std.Io.Dir.cwd().createDirPath(io, root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    var buf: [128]u8 = undefined;
    state.saveTo(try std.mem.print(&buf, "{s}/poster.kw", .{root}));
    try std.testing.expectEqual(.outside_repo, state.changes.status.?.state);

    answers.button = 0; // Cancel
    state.perform(.start_tracking);
    try std.testing.expectEqualStrings("Start tracking this folder with git?", answers.title);
    try std.testing.expectEqual(.outside_repo, state.changes.status.?.state);
    answers.button = 1;
    state.perform(.start_tracking);
    try std.testing.expectEqual(.untracked, state.changes.status.?.state);
    try std.testing.expect(std.mem.startsWith(u8, status(&state), "Tracking kann-was-track-"));
}

// ---- AI chat ------------------------------------------------------------------

const openai = @import("openai.zig");

/// A mock OpenAI with `entries`, a JSON array of mock file entries, at a
/// path in `tmp`; `path_buf` holds the path.
fn mockClient(tmp: *std.testing.TmpDir, path_buf: []u8, entries: []const u8) !openai.Client {
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "mock.json", .data = entries });
    const path = try std.mem.print(path_buf, ".zig-cache/tmp/{s}/mock.json", .{tmp.sub_path});
    return openai.Client.init(gpa, std.testing.io, .{ .api_key = null, .mock_path = path });
}

/// A mock entry answering with the model output `output` after `delay_ms`.
fn mockEntry(a: std.mem.Allocator, delay_ms: u32, output: []const u8) ![]const u8 {
    const body = try openai.mockBody(a, output);
    return a.print("{{\"delay_ms\":{d},\"body\":{s}}}", .{ delay_ms, body });
}

/// Draws frames until the chat's request is over, for up to four seconds.
fn waitForReply(t: *ui.Tester, state: *App) !void {
    for (0..800) |_| {
        t.settle(0.02);
        if (!state.chat.running()) return;
        try std.testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    return error.TestReplyNeverCame;
}

fn ask(t: *ui.Tester, request: []const u8) void {
    t.typeText(request);
    t.key(.enter);
    t.settle(0.05);
}

test "the AI chat applies a described change as one undo step and answers follow-ups" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    const sun = try named(&state, "Sun");
    const coral = state.doc.find(sun).?.fill.?;
    const amber = try a.print("{{\"message\":\"Made the sun amber.\",\"operations\":[{{\"op\":\"update\",\"layer\":\"{d}\",\"fill\":\"#F2A541\",\"width\":400}}]}}", .{sun});
    const entries = try std.mem.concat(a, u8, &.{
        "[",                                                                         try mockEntry(a, 50, amber), ",",
        try mockEntry(a, 0, "{\"message\":\"It is amber now.\",\"operations\":[]}"), "]",
    });
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [256]u8 = undefined;
    var client = try mockClient(&tmp, &path_buf, entries);
    defer client.deinit();
    state.chat.client = &client;
    log.setVerbose(true);
    defer log.setVerbose(false);
    _ = log.captured();

    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();
    const r = onScreen(&state, sun);
    t.click(r.x + r.w / 2, r.y + r.h / 3);
    _ = t.shortcut(.{ .key = 'j', .cmd = true });
    t.settle(0.2);
    try std.testing.expect(t.hasText("About “Sun”"));
    const undo_steps = state.doc.undo_stack.items.len;

    ask(&t, "Make the sun amber");
    try std.testing.expect(state.chat.running());
    try std.testing.expect(t.containsText("Working…"));
    try waitForReply(&t, &state);
    try std.testing.expect(t.hasText("Made the sun amber."));
    try std.testing.expect(t.hasText("Applied as one undo step"));
    try std.testing.expectEqual(@import("document.zig").Color.hex(0xF2A541), state.doc.find(sun).?.fill.?);
    try std.testing.expectEqual(@as(f32, 400), state.doc.find(sun).?.w);
    try std.testing.expectEqual(undo_steps + 1, state.doc.undo_stack.items.len);

    // A follow-up question gets an answer and changes nothing.
    const revision = state.doc.revision;
    ask(&t, "What color is it now?");
    try waitForReply(&t, &state);
    try std.testing.expect(t.hasText("It is amber now."));
    try std.testing.expectEqual(revision, state.doc.revision);

    // The log tells what happened, never what was asked or answered.
    const lines = log.captured();
    try std.testing.expect(std.mem.find(u8, lines, "AI request sent with 1 earlier turns, 1 selected layers and 0 images") != null);
    for ([_][]const u8{ "Make the sun", "amber", "What color", "Sun" }) |secret|
        try std.testing.expect(std.mem.find(u8, lines, secret) == null);

    // Undo in the chat takes the whole edit back in one step.
    try t.clickText("Undo");
    t.settle(0.1);
    try std.testing.expectEqual(coral, state.doc.find(sun).?.fill.?);
    try std.testing.expectEqual(@as(f32, 320), state.doc.find(sun).?.w);
    try std.testing.expect(!t.hasText("Undo"));

    // In the empty message field, Ctrl+Shift+Z and Ctrl+Z redo and undo
    // the design; with text typed they stay the field's.
    state.chat.input.focus();
    t.settle(0.05);
    try std.testing.expect(t.shortcut(.{ .key = 'z', .cmd = true, .shift = true }));
    t.settle(0.05);
    try std.testing.expectEqual(@as(f32, 400), state.doc.find(sun).?.w);
    t.typeText("x");
    t.settle(0.05);
    _ = t.shortcut(.{ .key = 'z', .cmd = true });
    t.settle(0.05);
    try std.testing.expectEqual(@as(f32, 400), state.doc.find(sun).?.w);
    state.chat.input.clear();
    t.settle(0.05);
    try std.testing.expect(t.shortcut(.{ .key = 'z', .cmd = true }));
    t.settle(0.05);
    try std.testing.expectEqual(@as(f32, 320), state.doc.find(sun).?.w);
    // The same through the Edit menu, as macOS sends ⌘Z to a focused field.
    _ = t.chooseUndo(.redo);
    t.settle(0.05);
    try std.testing.expectEqual(@as(f32, 400), state.doc.find(sun).?.w);
    _ = t.chooseUndo(.undo);
    t.settle(0.05);
    try std.testing.expectEqual(@as(f32, 320), state.doc.find(sun).?.w);
}

test "the AI chat drops a reply when the design changed, was replaced or the request stopped" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    const sun = try named(&state, "Sun");
    const coral = state.doc.find(sun).?.fill.?;
    const recolor = try mockEntry(a, 300, try a.print("{{\"message\":\"Done.\",\"operations\":[{{\"op\":\"update\",\"layer\":\"{d}\",\"fill\":\"#000000\"}}]}}", .{sun}));
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [256]u8 = undefined;
    var client = try mockClient(&tmp, &path_buf, try std.mem.concat(a, u8, &.{ "[", recolor, "]" }));
    defer client.deinit();
    state.chat.client = &client;

    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();
    _ = t.shortcut(.{ .key = 'j', .cmd = true });
    t.settle(0.2);
    try std.testing.expect(t.hasText("About the whole design"));

    // An edit while the request runs: the reply is stale.
    ask(&t, "Make the sun black");
    try state.doc.moveBy(try named(&state, "Moon"), 10, 0);
    t.settle(0.05);
    try std.testing.expect(t.containsText("won't be applied"));
    try waitForReply(&t, &state);
    try std.testing.expectEqual(.stale, state.chat.turns.items[0].state);
    try std.testing.expectEqual(coral, state.doc.find(sun).?.fill.?);

    // Stop: nothing arrives, also after the reply would have.
    ask(&t, "Make the sun black");
    try std.testing.expect(state.chat.running());
    state.chat.stop(gpa, " by you");
    try std.testing.io.sleep(.fromMilliseconds(400), .awake);
    t.settle(0.1);
    try std.testing.expect(t.hasText("Stopped by you. Nothing was changed."));
    try std.testing.expectEqual(coral, state.doc.find(sun).?.fill.?);

    // Another design opening stops the request and drops its reply.
    state.chat.show();
    t.settle(0.05);
    ask(&t, "Make the sun black");
    try std.testing.expect(state.chat.running());
    state.replaceDocument(.{ .doc = .init(gpa), .source = try @import("storage.zig").newSource(gpa) }, null);
    try std.testing.io.sleep(.fromMilliseconds(400), .awake);
    t.settle(0.1);
    try std.testing.expect(!state.chat.running());
    try std.testing.expectEqual(.stopped, state.chat.turns.items[2].state);
    try std.testing.expectEqual(@as(usize, 0), state.doc.shapes.items.len);
}

test "without OPENAI_API_KEY the AI chat says how to set it and sends nothing" {
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    var client: openai.Client = try .init(gpa, std.testing.io, .{ .api_key = null });
    defer client.deinit();
    state.chat.client = &client;
    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();
    try t.clickText("Ask AI");
    t.settle(0.2);
    try std.testing.expect(t.hasText("AI edits need an OpenAI API key"));
    ask(&t, "Make the sun black");
    try std.testing.expectEqual(@as(usize, 0), state.chat.turns.items.len);
    try std.testing.expect(!state.chat.running());
}

test "the AI chat header names the model requests go to" {
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    var client: openai.Client = try .init(gpa, std.testing.io, .{ .api_key = "sk-test", .model = "gpt-from-env" });
    defer client.deinit();
    state.chat.client = &client;
    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();
    try t.clickText("Ask AI");
    t.settle(0.2);
    try std.testing.expect(t.hasText("OpenAI"));
    try std.testing.expect(t.hasText("gpt-from-env"));
}

/// The sparkle in the bar of actions under or over the selection, not the
/// Ask AI button in the bottom bar.
fn selectionSparkle(t: *ui.Tester) ?ui.Rect {
    const sparkle = @import("chat.zig").icons.sparkle;
    for (t.ctx.nodes.items) |n| switch (n.content) {
        .image => |i| switch (i.source) {
            .encoded => |bytes| if (bytes.ptr == sparkle.ptr and n.rect.y < t.ctx.size.h - 80) return n.rect,
            else => {},
        },
        else => {},
    };
    return null;
}

/// Whether a spacing guide's label, a bare number, is on screen.
fn hasDistanceLabel(t: *ui.Tester) bool {
    for (t.ctx.nodes.items) |n| switch (n.content) {
        .text => |x| if (std.fmt.parseFloat(f32, x.str) catch null != null) return true,
        else => {},
    };
    return false;
}

test "the selection's actions stay put on the way to them across other layers" {
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();
    const sun = try named(&state, "Sun");
    try state.doc.select(sun);
    t.settle(0.1);
    const r = onScreen(&state, sun);

    // Straight down, diagonally from a corner, and in tiny steps: the path
    // crosses Hill and Halo, but the bar never moves or hides, and no
    // guides flash on the way.
    const starts = [_][2]f32{ .{ r.x + r.w / 2, r.y + r.h / 2 }, .{ r.x + r.w * 0.15, r.y + r.h * 0.7 }, .{ r.x + r.w * 0.9, r.y + r.h * 0.6 } };
    for (starts, [_]f32{ 40, 40, 400 }) |from, steps| {
        t.move(from[0], from[1]);
        t.settle(0.1);
        const target = selectionSparkle(&t) orelse return error.TestNoSelectionBar;
        const to = [2]f32{ target.x + target.w / 2, target.y + target.h / 2 };
        var i: f32 = 1;
        while (i <= steps) : (i += 1) {
            const k = i / steps;
            t.move(from[0] + (to[0] - from[0]) * k, from[1] + (to[1] - from[1]) * k);
            const now = selectionSparkle(&t) orelse return error.TestSelectionBarHidden;
            try std.testing.expectEqual(target, now);
            try std.testing.expect(!hasDistanceLabel(&t));
        }
    }
    const target = selectionSparkle(&t).?;
    t.click(target.x + target.w / 2, target.y + target.h / 2);
    try std.testing.expect(state.chat.open);
    try std.testing.expectEqual(sun, state.doc.primarySelected().?.id);

    // Guides still show elsewhere: Title to Button, well clear of the bar.
    state.chat.open = false;
    try state.doc.select(try named(&state, "Title"));
    const b = onScreen(&state, try named(&state, "Button"));
    t.move(b.x + b.w * 0.8, b.y + b.h * 0.15);
    t.settle(0.1);
    try std.testing.expect(t.hasText("136"));

    // Near the bottom the bar sits above the selection, and stays reachable.
    try state.doc.select(sun);
    state.fitted = false;
    state.cv.pan.y += 760 - (r.y + r.h);
    t.settle(0.1);
    const s2 = onScreen(&state, sun);
    const above = selectionSparkle(&t) orelse return error.TestNoSelectionBar;
    try std.testing.expect(above.y < s2.y);
    const from = [2]f32{ s2.x + s2.w * 0.2, s2.y + s2.h * 0.3 };
    var i: f32 = 1;
    while (i <= 40) : (i += 1) {
        t.move(from[0] + (above.x - from[0]) * i / 40, from[1] + (above.y - from[1]) * i / 40);
        try std.testing.expectEqual(above, selectionSparkle(&t) orelse return error.TestSelectionBarHidden);
    }
}

/// A clipboard for the AI chat's paste tests.
const fake_clipboard = struct {
    var text: []const u8 = "";
    var image: []const u8 = "";

    fn readText(a: std.mem.Allocator) anyerror!?[]u8 {
        return if (text.len > 0) try a.dupe(u8, text) else null;
    }
    fn readImage(a: std.mem.Allocator) anyerror!?[]u8 {
        return if (image.len > 0) try a.dupe(u8, image) else null;
    }
    fn holds(t: []const u8, i: []const u8) void {
        text = t;
        image = i;
    }
    const clipboard: @import("chat.zig").Chat.Clipboard = .{ .readText = readText, .readImage = readImage, .deferred = false };
};

test "the AI chat pastes images, keeps text paste, and sends images with that message only" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    const sun = try named(&state, "Sun");
    const entries = try std.mem.concat(a, u8, &.{
        "[",                                                                    try mockEntry(a, 0, try a.print("{{\"message\":\"Built it.\",\"operations\":[{{\"op\":\"update\",\"layer\":\"{d}\",\"fill\":\"#2563EB\"}}]}}", .{sun})), ",",
        try mockEntry(a, 0, "{\"message\":\"Still blue.\",\"operations\":[]}"), "]",
    });
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [256]u8 = undefined;
    var client = try mockClient(&tmp, &path_buf, entries);
    defer client.deinit();
    state.chat.client = &client;
    state.chat.clipboard = fake_clipboard.clipboard;
    log.setVerbose(true);
    defer log.setVerbose(false);
    _ = log.captured();

    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();
    _ = t.shortcut(.{ .key = 'j', .cmd = true });
    t.settle(0.2);
    const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01";

    // Text on the clipboard pastes as text, also when there is an image.
    fake_clipboard.holds("Like this,\r\nplease", png);
    try std.testing.expect(t.shortcut(.{ .key = 'v', .cmd = true }));
    t.settle(0.1);
    try std.testing.expectEqualStrings("Like this,\nplease", state.chat.input.text());
    try std.testing.expectEqual(@as(usize, 0), state.chat.images.items.len);

    // An image alone is attached; one OpenAI can't take is refused.
    fake_clipboard.holds("", png);
    _ = t.shortcut(.{ .key = 'v', .cmd = true });
    fake_clipboard.holds("", "BM not an image we send");
    _ = t.shortcut(.{ .key = 'v', .cmd = true });
    t.settle(0.1);
    try std.testing.expectEqual(@as(usize, 1), state.chat.images.items.len);
    try std.testing.expect(t.containsText("isn't a PNG, JPEG, WEBP or GIF"));

    // Send carries the image; the text-only follow-up carries none.
    t.key(.enter);
    try waitForReply(&t, &state);
    try std.testing.expect(t.containsText("with 1 image"));
    try std.testing.expectEqual(@as(usize, 0), state.chat.images.items.len);
    try std.testing.expect(t.hasText("Applied as one undo step"));
    ask(&t, "Is it blue?");
    try waitForReply(&t, &state);
    try std.testing.expect(t.hasText("Still blue."));
    const lines = log.captured();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, lines, "carries 1 images"));
    try std.testing.expect(std.mem.find(u8, lines, "and 0 images") != null);
    try std.testing.expect(std.mem.find(u8, lines, "PNG") == null);
    for (state.doc.shapes.items) |s| try std.testing.expectEqualStrings("", s.image);

    // Another design drops images pasted for the last one.
    fake_clipboard.holds("", png);
    _ = t.shortcut(.{ .key = 'v', .cmd = true });
    try std.testing.expectEqual(@as(usize, 1), state.chat.images.items.len);
    state.replaceDocument(.{ .doc = .init(gpa), .source = try @import("storage.zig").newSource(gpa) }, null);
    try std.testing.expectEqual(@as(usize, 0), state.chat.images.items.len);
}

test "the inspector's mode switch draws the design in another mode and keeps edits" {
    const storage = @import("storage.zig");
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    const text =
        \\kannwas 2
        \\
        \\colors = tokens {
        \\  paper: #FFFFFF
        \\}
        \\
        \\night = mode {
        \\  colors.paper: #0F1A2A
        \\}
        \\
        \\artboard {width: 400, height: 300, background: colors.paper}
        \\
        \\card = frame {width: 100, height: 50, fill: colors.paper}
        \\
    ;
    state.replaceDocument(try storage.open(gpa, text, null), null);
    state.inspector_open = true;
    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();
    try std.testing.expect(t.hasText("Mode"));
    (try state.doc.edit(state.doc.shapes.items[0].id)).w = 120;

    try t.clickText("night");
    t.settle(0.2);
    try std.testing.expectEqual(document.Color.hex(0x0F1A2A), state.doc.background.?);
    try std.testing.expectEqual(document.Color.hex(0x0F1A2A), state.doc.shapes.items[0].fill.?);
    try std.testing.expectEqual(@as(f32, 120), state.doc.shapes.items[0].w);
    try std.testing.expect(state.dirty());

    try t.clickText("Default");
    t.settle(0.2);
    try std.testing.expectEqual(document.Color.hex(0xFFFFFF), state.doc.shapes.items[0].fill.?);
}

/// Opens `text` with the inspector showing and nothing selected, then
/// checks that every mode name, Default first, is drawn inside the panel,
/// apart from the others, and switches the design to its mode on a click.
fn expectModesClickable(text: []const u8, names: []const []const u8) !void {
    const storage = @import("storage.zig");
    const theme = @import("theme.zig");
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    state.replaceDocument(try storage.open(gpa, text, null), null);
    state.inspector_open = true;
    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();

    const left = 1200 - theme.inspector_width;
    var boxes: [32]ui.Rect = undefined;
    for (names, 0..) |name, i| {
        const r = t.findText(name) orelse try findCut(&t, name);
        try std.testing.expect(r.x >= left and r.x + r.w <= 1200);
        for (boxes[0..i]) |o| {
            const apart = r.x + r.w <= o.x or o.x + o.w <= r.x or r.y + r.h <= o.y or o.y + o.h <= r.y;
            try std.testing.expect(apart);
        }
        boxes[i] = r;
    }
    // Each one in turn, back to Default last.
    for (names[1..]) |name| {
        const r = t.findText(name) orelse try findCut(&t, name);
        t.click(r.x + r.w / 2, r.y + r.h / 2);
        t.settle(0.2);
        try std.testing.expectEqualStrings(name, state.source.activeMode());
    }
    try t.clickText("Default");
    t.settle(0.2);
    try std.testing.expectEqualStrings("", state.source.activeMode());
}

/// The text drawn for `name` cut in the middle: its start, "…", its end.
fn findCut(t: *ui.Tester, name: []const u8) !ui.Rect {
    for (t.ctx.nodes.items) |n| if (n.content == .text) {
        const str = n.content.text.str;
        const at = std.mem.find(u8, str, "…") orelse continue;
        const head = str[0..at];
        const tail = str[at + "…".len ..];
        if (head.len > 0 and tail.len > 0 and std.mem.startsWith(u8, name, head) and std.mem.endsWith(u8, name, tail)) return n.rect;
    };
    return error.TextNotFound;
}

test "the inspector's mode names stay whole, apart and clickable however long or many" {
    try expectModesClickable(
        \\kannwas 2
        \\
        \\colors = tokens {
        \\  paper: #FFFFFF
        \\}
        \\
        \\dark = mode {
        \\  colors.paper: #0F1A2A
        \\}
        \\
        \\whitelabel = mode {
        \\  colors.paper: #F4F4F4
        \\}
        \\
        \\whitelabel-dark = mode {
        \\  colors.paper: #111111
        \\}
        \\
        \\artboard {width: 400, height: 300, background: colors.paper}
        \\
    , &.{ "Default", "dark", "whitelabel", "whitelabel-dark" });

    // A dozen modes, one with a name longer than the panel is wide.
    const long = "enterprise-whitelabel-high-contrast-dark-with-reduced-motion";
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try text.appendSlice(gpa, "kannwas 2\n\ncolors = tokens {\n  paper: #FFFFFF\n}\n\n");
    var names: std.ArrayList([]const u8) = .empty;
    defer {
        for (names.items[1..]) |n| gpa.free(n);
        names.deinit(gpa);
    }
    try names.append(gpa, "Default");
    for (0..11) |i| try names.append(gpa, try gpa.print("brand-{d}-dark", .{i}));
    try names.append(gpa, try gpa.dupe(u8, long));
    for (names.items[1..]) |n| try text.print(gpa, "{s} = mode {{\n  colors.paper: #0F1A2A\n}}\n\n", .{n});
    try text.appendSlice(gpa, "artboard {width: 400, height: 300, background: colors.paper}\n");
    try expectModesClickable(text.items, names.items);
}

test "double-clicking a layer row selects it and centers it on the canvas without moving it" {
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    // A badge two frames deep, far outside the artboard the editor fits.
    const holder = try state.doc.insert(.{ .id = 0, .kind = .rect, .name = "Holder", .x = 2000, .y = 1500, .w = 900, .h = 700 });
    const inner = try state.doc.insert(.{ .id = 0, .kind = .rect, .name = "Inner", .x = 2100, .y = 1600, .w = 600, .h = 500, .parent = holder });
    const badge = try state.doc.insert(.{ .id = 0, .kind = .ellipse, .name = "Badge", .x = 2400, .y = 1800, .w = 80, .h = 40, .parent = inner });
    state.doc.clearHistory();
    const revision = state.doc.revision;
    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();
    _ = t.shortcut(.{ .key = 's', .shift = true });
    t.settle(0.4);

    const middle = struct {
        fn of(s: *App, id: document.Id) @import("canvas.zig").Vec2 {
            const b = s.doc.find(id).?;
            return s.cv.toScreen(.{ .x = b.x + b.w / 2, .y = b.y + b.h / 2 });
        }
    }.of;
    const zoom = state.cv.zoom;
    try std.testing.expect(middle(&state, badge).x > 1200 or middle(&state, badge).y > 800); // offscreen

    const row = t.findText("Badge").?;
    t.doubleClick(row.x + row.w / 2, row.y + row.h / 2);
    t.settle(0.3);
    try std.testing.expectEqual(badge, state.doc.primarySelected().?.id);
    try std.testing.expectEqual(@as(usize, 1), state.doc.selection.items.len);
    const want_x = state.workspace.x + state.workspace.w / 2;
    try std.testing.expectApproxEqAbs(want_x, middle(&state, badge).x, 0.5);
    try std.testing.expectApproxEqAbs(state.workspace.h / 2, middle(&state, badge).y, 0.5);
    // Only the view moved: same zoom, same design, nothing to undo.
    try std.testing.expectEqual(zoom, state.cv.zoom);
    try std.testing.expectEqual(@as(f32, 2400), state.doc.find(badge).?.x);
    try std.testing.expectEqual(@as(f32, 1800), state.doc.find(badge).?.y);
    try std.testing.expectEqual(revision, state.doc.revision);
    try std.testing.expect(!state.doc.canUndo());
    // The view stays there: it is not fitted back to the artboard.
    t.settle(0.5);
    try std.testing.expectApproxEqAbs(want_x, middle(&state, badge).x, 0.5);

    // A single click still only selects, and a chevron only collapses.
    const pan = state.cv.pan;
    try t.clickText("Inner");
    t.settle(0.2);
    try std.testing.expectEqual(inner, state.doc.primarySelected().?.id);
    try std.testing.expectEqual(pan, state.cv.pan);
    const holder_row = t.findText("Holder").?;
    t.click(holder_row.x - 34, holder_row.y + holder_row.h / 2); // its chevron
    t.settle(0.2);
    try std.testing.expect(!t.hasText("Badge"));
    try std.testing.expectEqual(pan, state.cv.pan);
    try std.testing.expectEqual(inner, state.doc.primarySelected().?.id);

    // F2 renames the selected layer in its row instead, opening its frame.
    t.click(state.workspace.x + 300, 400); // the canvas takes the keyboard
    try state.doc.select(badge);
    t.settle(0.2);
    t.key(.f2);
    t.settle(0.2);
    t.typeText("Dot");
    t.key(.enter);
    t.settle(0.2);
    try std.testing.expectEqualStrings("Dot", state.doc.find(badge).?.name);
}

test "markers show open comment threads on the canvas and open them in the inspector" {
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    const text =
        \\kannwas 2
        \\
        \\artboard {
        \\  width: 800,
        \\  height: 600
        \\
        \\  thread {
        \\    comment {by: "mia", at: "2026-12-20T08:00:00Z", text: "Wider?"}
        \\  }
        \\}
        \\
        \\button = frame {
        \\  left: 100,
        \\  top: 200,
        \\  width: 220,
        \\  height: 64
        \\
        \\  thread {
        \\    comment {by: "mia", at: "2026-12-21T09:14:00Z", text: "Too tall?"}
        \\  }
        \\
        \\  thread fill {
        \\    comment {by: "mia", at: "2026-12-21T10:02:00Z", text: "Darker?"}
        \\  }
        \\}
        \\
        \\done = frame {
        \\  left: 500,
        \\  top: 200,
        \\  width: 100,
        \\  height: 100
        \\
        \\  thread {
        \\    resolved-by: "mia", resolved-at: "2026-12-22T08:30:00Z"
        \\    comment {by: "mia", at: "2026-12-21T09:00:00Z", text: "Fine now"}
        \\  }
        \\}
        \\
    ;
    state.replaceDocument(try @import("storage.zig").open(gpa, text, null), null);
    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();

    // Two open threads on the button, one on the artboard, none on the
    // layer whose only thread is resolved; each at its top-right corner.
    const button = state.doc.shapes.items[0];
    const corner = state.cv.toScreen(.{ .x = button.x + button.w, .y = button.y });
    const two = t.findText("2").?;
    try std.testing.expectApproxEqAbs(corner.x, two.x + two.w / 2, 2);
    try std.testing.expectApproxEqAbs(corner.y, two.y + two.h / 2, 2);
    const one = t.findText("1").?;
    const board = state.cv.toScreen(.{ .x = state.doc.width, .y = 0 });
    try std.testing.expectApproxEqAbs(board.x, one.x + one.w / 2, 2);
    for (t.ctx.nodes.items) |n| switch (n.content) {
        .text => |tx| try std.testing.expect(!std.mem.eql(u8, tx.str, "0")),
        else => {},
    };

    // A click selects the layer and opens the inspector at its comments,
    // without moving or changing anything.
    try t.clickText("2");
    t.settle(0.5);
    try std.testing.expectEqual(button.id, state.doc.primarySelected().?.id);
    try std.testing.expect(state.inspector_open);
    try std.testing.expect(t.hasText("Too tall?"));
    try std.testing.expect(t.hasText("Comment on this layer"));
    try std.testing.expectEqual(button.x, state.doc.shapes.items[0].x);
    try std.testing.expect(!state.dirty());

    // The marker on the artboard clears the selection for its threads.
    try t.clickText("1");
    t.settle(0.5);
    try std.testing.expect(state.doc.primarySelected() == null);
    try std.testing.expect(t.hasText("Wider?"));

    // Shift+C and the bottom bar's button hide and show them all.
    t.typeText("C");
    t.settle(0.2);
    try std.testing.expect(state.markers_hidden);
    try std.testing.expect(!t.hasText("2") and !t.hasText("1"));
    const toggle = t.findText("800 × 600").?;
    t.click(toggle.x + toggle.w + 30, toggle.y + toggle.h / 2);
    t.settle(0.2);
    try std.testing.expect(!state.markers_hidden);
    try std.testing.expect(t.hasText("2"));

    // Resolving the last open thread on a layer takes its marker away.
    try state.doc.setThreads(document.Document.artboard, &.{});
    t.settle(0.2);
    try std.testing.expect(!t.hasText("1"));
}

test "the inspector switches an instance to another variant, which ⌘Z takes back and a save keeps" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [256]u8 = undefined;
    const dir = try std.mem.print(&buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    for ([_][]const u8{ "dialog.kw", "library/button.kw", "library/tokens.kw" }) |f| {
        var name_buf: [64]u8 = undefined;
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, try std.mem.print(&name_buf, "examples/{s}", .{f}), gpa, .limited(1 << 20));
        defer gpa.free(bytes);
        var pbuf: [300]u8 = undefined;
        const to = try std.mem.print(&pbuf, "{s}/{s}", .{ dir, f });
        try std.Io.Dir.cwd().createDirPath(io, std.Io.Dir.path.dirname(to).?);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = to, .data = bytes });
    }
    var pbuf: [300]u8 = undefined;
    const path = try std.mem.print(&pbuf, "{s}/dialog.kw", .{dir});

    var state = try App.init(gpa, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();
    state.openPath(path);
    t.settle(0.1);
    const discard = try named(&state, "discard");
    try state.doc.select(discard);
    if (!t.hasText("Variant")) _ = t.shortcut(.{ .key = 'e', .shift = true });
    t.settle(0.3);
    try std.testing.expect(t.hasText("Variant") and t.hasText("Button.button"));
    try std.testing.expect(state.doc.find(discard).?.fill != null);

    try t.clickText("Button.quiet");
    t.settle(0.3);
    try std.testing.expect(state.doc.find(discard).?.fill == null);
    try std.testing.expect(state.dirty());

    _ = t.shortcut(.{ .key = 'z', .cmd = true });
    try std.testing.expect(state.doc.find(discard).?.fill != null);
    _ = t.shortcut(.{ .key = 'z', .cmd = true, .shift = true });
    try std.testing.expect(state.doc.find(discard).?.fill == null);

    state.saveTo(path);
    const saved = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20));
    defer gpa.free(saved);
    try std.testing.expect(std.mem.find(u8, saved, "discard = frame : Button.quiet {") != null);
    try std.testing.expect(std.mem.find(u8, saved, "Button.button") == null);
}
