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
    _ = @import("svg.zig");
    _ = @import("panels.zig");
}

test "the editor shell renders its regions offscreen" {
    var state = try App.init(std.testing.allocator, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(&state, App.view), .{ .width = 1200, .height = 800 });
    defer t.deinit();
    t.settle(0.2);
    try std.testing.expect(t.hasText("Layers"));
    try std.testing.expect(t.hasText("Inspector"));
}
