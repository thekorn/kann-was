//! Every test in the app: `zig build test`. Each module adds its import here.
const std = @import("std");
const ui = @import("nanoui").ui;
const App = @import("app.zig").App;

test {
    _ = @import("app.zig");
    _ = @import("theme.zig");
    _ = @import("document.zig");
    _ = @import("canvas.zig");
    _ = @import("render.zig");
    _ = @import("storage.zig");
    _ = @import("source.zig");
    _ = @import("svg.zig");
    _ = @import("panels.zig");
    _ = @import("wasm.zig");
    _ = @import("lsp.zig");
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

test "find a layer, inspect it and close both panels without changing the design" {
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try open(&t, &state);
    defer t.deinit();
    try std.testing.expect(!t.hasText("Layers"));
    try std.testing.expect(!t.hasText("Inspector"));
    const initial = state.cv.zoom;

    try t.clickText("Find a layer…");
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
    try std.testing.expect(state.cv.zoom < initial);

    const pan = state.cv.pan;
    t.move(95, 380);
    t.scroll(95, 380, 2);
    t.click(95, 380); // blank space inside Layers, over the canvas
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

test "a design saves, reopens and exports as SVG" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [256]u8 = undefined;
    const design = try std.mem.print(&buf, ".zig-cache/tmp/{s}/poster.kannwas", .{tmp.sub_path});
    var svg_buf: [256]u8 = undefined;
    const svg_path = try std.mem.print(&svg_buf, ".zig-cache/tmp/{s}/poster.svg", .{tmp.sub_path});

    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    const id = try state.doc.addShape(.ellipse, 10, 20, 30, 40);
    try std.testing.expect(state.dirty());
    state.saveTo(design);
    try std.testing.expect(!state.dirty());
    try std.testing.expectEqualStrings("poster.kannwas", std.Io.Dir.path.basename(state.path.?));
    const count = state.doc.shapes.items.len;

    try state.doc.deleteSelection();
    try std.testing.expect(state.doc.find(id) == null);
    state.openPath(design);
    try std.testing.expectEqual(count, state.doc.shapes.items.len);
    try std.testing.expect(!state.dirty());
    try std.testing.expectEqualStrings("Opened poster.kannwas", state.status_buf[0..state.status_len]);

    state.exportSvg(svg_path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, svg_path, gpa, .limited(1 << 20));
    defer gpa.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, "<svg") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "<ellipse") != null);
}

test "the example designs open and save back unchanged" {
    const storage = @import("storage.zig");
    const io = std.testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, "examples", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var count: usize = 0;
    while (try it.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, storage.extension)) continue;
        count += 1;
        const bytes = try dir.readFileAlloc(io, entry.name, gpa, .limited(storage.max_file_bytes));
        defer gpa.free(bytes);
        var diag: storage.Diagnostics = .{};
        var o = storage.open(gpa, bytes, &diag) catch |e| {
            std.debug.print("{s}: line {d} {s}\n", .{ entry.name, diag.line, diag.subject() });
            return e;
        };
        defer o.deinit();
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try storage.save(&o.doc, o.source, &out.writer);
        try std.testing.expectEqualStrings(bytes, out.written());
    }
    try std.testing.expect(count >= 2);
}

test "new designs save as version 2, and other versions are refused" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [256]u8 = undefined;
    const design = try std.mem.print(&buf, ".zig-cache/tmp/{s}/new.kannwas", .{tmp.sub_path});
    var old_buf: [256]u8 = undefined;
    const old = try std.mem.print(&old_buf, ".zig-cache/tmp/{s}/old.kannwas", .{tmp.sub_path});
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "old.kannwas", .data = "kannwas 99\n\nb = frame {width: 10, height: 10}\n" });

    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    state.saveTo(design);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, design, gpa, .limited(1 << 20));
    defer gpa.free(bytes);
    try std.testing.expect(std.mem.startsWith(u8, bytes, "kannwas 2\n"));

    const count = state.doc.shapes.items.len;
    state.openPath(old);
    try std.testing.expectEqualStrings("Couldn't open old.kannwas: uses a format version this kann-was can't read (line 1)", state.status_buf[0..state.status_len]);
    try std.testing.expectEqual(count, state.doc.shapes.items.len);
    try std.testing.expectEqualStrings("new.kannwas", std.Io.Dir.path.basename(state.path.?));

    state.openPath(design);
    try std.testing.expectEqual(count, state.doc.shapes.items.len);
    try std.testing.expectEqualStrings("Opened new.kannwas", state.status_buf[0..state.status_len]);
}

test "opening a file that isn't a design keeps the current one" {
    var state = try App.init(gpa, std.testing.io);
    defer state.deinit();
    const count = state.doc.shapes.items.len;
    state.openPath("build.zig");
    try std.testing.expectEqual(count, state.doc.shapes.items.len);
    try std.testing.expect(state.path == null);
    try std.testing.expect(std.mem.startsWith(u8, state.status_buf[0..state.status_len], "Couldn't open build.zig"));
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
    const path = try std.mem.print(&buf, ".zig-cache/tmp/{s}/components.kannwas", .{tmp.sub_path});
    const orig = try std.Io.Dir.cwd().readFileAlloc(io, "examples/components.kannwas", gpa, .limited(1 << 20));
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
