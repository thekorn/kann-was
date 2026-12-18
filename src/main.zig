//! kann-was: a native design editor. One window showing the view in app.zig.
const std = @import("std");
const nanoui = @import("nanoui");
const App = @import("app.zig").App;
const mcp_desktop = @import("mcp_desktop.zig");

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
    // `kann-was design.kannwas` opens that design instead of the example,
    // and `--mcp` (or KANN_WAS_MCP=1) lets agents work on it over MCP.
    // nanoui.Init is std.process.Init on some platforms, its Minimal on others.
    const minimal = if (@hasField(nanoui.Init, "minimal")) init.minimal else init;
    var mcp = if (env(minimal, "KANN_WAS_MCP")) |v| v.len > 0 and !std.mem.eql(u8, v, "0") else false;
    var design: ?[]const u8 = null;
    var args = minimal.args.iterate();
    _ = args.skip();
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--mcp")) {
            mcp = true;
        } else if (!std.mem.startsWith(u8, arg, "--") and design == null) design = arg;
    }
    if (design) |path| state.openPath(path);
    state.window = try app.newWindow(.{
        .title = "kann-was",
        .width = 1360,
        .height = 860,
        .min_width = 700,
        .min_height = 400,
        .content = .{ .view = .init(&state, App.view) },
    });
    const server = if (mcp) startMcp(app.gpa, &state, minimal) else null;
    defer if (server) |s| s.stop();
    try app.run();
}

fn startMcp(gpa: std.mem.Allocator, state: *App, minimal: anytype) ?*mcp_desktop.Server {
    const server = mcp_desktop.Server.start(gpa, state, .{
        .runtime_dir = env(minimal, "XDG_RUNTIME_DIR"),
        .tmp_dir = env(minimal, "TMPDIR"),
    }) catch |e| {
        std.log.err("MCP access couldn't start: {t}", .{e});
        state.setStatus("MCP access couldn't start: {t}", .{e});
        return null;
    };
    std.log.info("MCP access is on at {s}; agents connect with kann-was-mcp", .{server.path()});
    state.setStatus("MCP access is on", .{});
    return server;
}

fn env(minimal: anytype, key: []const u8) ?[]const u8 {
    if (comptime !@import("mcp_socket.zig").supported) return null;
    return minimal.environ.getPosix(key);
}
