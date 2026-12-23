//! `zig build snapshot -- out.png [design.kw]`: renders the editor
//! offscreen, as its window would show it, to a PNG. For checking the UI
//! where no display is at hand (agents, CI).
const std = @import("std");
const ui = @import("nanoui").ui;
const App = @import("app.zig").App;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) return error.MissingOutputPath;
    var state = try App.init(init.gpa, init.io);
    defer state.deinit();
    if (args.len > 2) state.openPath(args[2]);
    state.layers_open = true;
    state.inspector_open = true;
    var t: ui.Tester = undefined;
    try t.init(init.gpa, .init(&state, App.view), .{ .width = 1440, .height = 900 });
    defer t.deinit();
    t.settle(0.5);
    // Large pictures are decoded off the frame: until they all show.
    while (state.render_cache.decoding()) t.frame();
    t.settle(0.5);
    // Select a shape so the selection handles and inspector show.
    if (state.doc.shapes.items.len > 2) {
        const id = state.doc.shapes.items[2].id;
        state.doc.select(id) catch {};
        t.frame();
        t.settle(0.3);
    }
    try t.screenshot(args[1]);
}
