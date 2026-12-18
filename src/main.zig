//! kann-was: a native design editor. One window showing the view in app.zig.
const std = @import("std");
const nanoui = @import("nanoui");
const App = @import("app.zig").App;

pub const panic = nanoui.panic;
pub const std_options: std.Options = blk: {
    var options = nanoui.std_options;
    if (nanoui.std_options_debug_threaded_io == null) options.logFn = logToStderr;
    break :blk options;
};
pub const std_options_debug_threaded_io = nanoui.std_options_debug_threaded_io;

/// On macOS nanoui leaves std's debug Io to its runtime library, so std.log's
/// default handler can't compile in the app; write to stderr through libc.
fn logToStderr(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    const prefix = comptime level.asText() ++ (if (scope == .default) ": " else "(" ++ @tagName(scope) ++ "): ");
    var buf: [512]u8 = undefined;
    const msg = std.mem.print(&buf, prefix ++ format ++ "\n", args) catch &buf;
    _ = std.c.write(2, msg.ptr, msg.len);
}

pub fn main(init: nanoui.Init) void {
    run(init) catch |e| {
        std.log.err("kann-was couldn't start: {t}", .{e});
        std.process.exit(1);
    };
}

fn run(init: nanoui.Init) !void {
    const app = try nanoui.App.create(init, .{ .name = "kann-was" });
    defer app.destroy();
    var state = try App.init(app.gpa, app.io);
    defer state.deinit();
    // `kann-was design.kannwas` opens that design instead of the example.
    // nanoui.Init is std.process.Init on some platforms, its Minimal on others.
    const minimal = if (@hasField(nanoui.Init, "minimal")) init.minimal else init;
    var args = minimal.args.iterate();
    _ = args.skip();
    if (args.next()) |path| state.openPath(path);
    state.window = try app.newWindow(.{
        .title = "kann-was",
        .width = 1360,
        .height = 860,
        .min_width = 700,
        .min_height = 400,
        .content = .{ .view = .init(&state, App.view) },
    });
    try app.run();
}
