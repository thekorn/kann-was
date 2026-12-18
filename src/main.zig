//! kann-was: a native design editor. One window showing the view in app.zig.
const std = @import("std");
const nanoui = @import("nanoui");
const App = @import("app.zig").App;

pub const panic = nanoui.panic;
pub const std_options = nanoui.std_options;
pub const std_options_debug_threaded_io = nanoui.std_options_debug_threaded_io;

pub fn main(init: nanoui.Init) void {
    const app = nanoui.App.create(init, .{ .name = "kann-was" }) catch return;
    defer app.destroy();
    var state = App.init(app.gpa, app.io) catch return;
    defer state.deinit();
    state.window = app.newWindow(.{
        .title = "kann-was",
        .width = 1360,
        .height = 860,
        .content = .{ .view = .init(&state, App.view) },
    }) catch return;
    app.run() catch return;
}
