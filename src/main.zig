//! kann-was: a native design editor. One window showing the view in app.zig.
const std = @import("std");
const nanoui = @import("nanoui");
const App = @import("app.zig").App;
const mcp_desktop = @import("mcp_desktop.zig");
const log = @import("log.zig");
const openai = @import("openai.zig");
const devtools = @import("devtools.zig");

pub const panic = nanoui.panic;
/// std.log, here and in nanoui, goes through log.zig, which writes errors
/// and, with --verbose, everything else. Every level is compiled in for that.
pub const std_options: std.Options = blk: {
    var options = nanoui.std_options;
    options.log_level = .debug;
    options.logFn = log.logFn;
    break :blk options;
};
pub const std_options_debug_threaded_io = nanoui.std_options_debug_threaded_io;

pub fn main(init: nanoui.Init) void {
    run(init) catch |e| {
        std.log.err("kann-was couldn't start: {t}", .{e});
        std.process.exit(1);
    };
}

fn run(init: nanoui.Init) !void {
    // `kann-was design.kw` opens that design instead of the example,
    // `--mcp` (or KANN_WAS_MCP=1) lets agents work on it over MCP, and
    // `--verbose` logs more than errors to stderr.
    // nanoui.Init is std.process.Init on some platforms, its Minimal on others.
    const minimal = if (@hasField(nanoui.Init, "minimal")) init.minimal else init;
    var mcp = if (env(minimal, "KANN_WAS_MCP")) |v| v.len > 0 and !std.mem.eql(u8, v, "0") else false;
    var design: ?[]const u8 = null;
    var args = minimal.args.iterate();
    _ = args.skip();
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--mcp")) {
            mcp = true;
        } else if (std.mem.eql(u8, arg, "--verbose")) {
            log.setVerbose(true);
        } else if (!std.mem.startsWith(u8, arg, "--") and design == null) design = arg;
    }
    std.log.info("kann-was starting with {s}, MCP access {s}", .{ design orelse "the example design", if (mcp) "on" else "off" });
    const app = try nanoui.App.create(init, .{ .name = "kann-was" });
    defer app.destroy();
    // git runs on an Io of the app's own: on macOS `app.io` comes from
    // the precompiled nanoui runtime, whose reads of git's output fail.
    var git_io: std.Io.Threaded = .init(app.gpa, .{ .environ = minimal.environ });
    defer git_io.deinit();
    // AI edits: the key is read from the environment now and kept only in
    // memory; KANN_WAS_AI_MOCK plays recorded replies instead of OpenAI.
    var ai: ?openai.Client = openai.Client.init(app.gpa, git_io.io(), .{
        .api_key = nonEmpty(env(minimal, openai.env_key)),
        .model = nonEmpty(env(minimal, openai.env_model)),
        .mock_path = nonEmpty(env(minimal, openai.env_mock)),
    }) catch |e| blk: {
        std.log.err("AI edits couldn't start: {t}", .{e});
        break :blk null;
    };
    defer if (ai) |*a| a.deinit();
    if (ai) |*a| std.log.info("AI edits: {t}", .{a.mode()});
    var state = try App.init(app.gpa, app.io);
    defer state.deinit();
    if (ai) |*a| state.chat.client = a;
    state.git_io = git_io.io();
    state.user_env = nonEmpty(env(minimal, "USER"));
    if (design) |path| state.openPath(path);
    if (devtools.enabled(env(minimal, devtools.env_key))) state.devtools = .{};
    state.window = try app.newWindow(.{
        .title = "kann-was",
        .width = 1360,
        .height = 860,
        .min_width = 700,
        .min_height = 400,
        .content = .{ .view = state.uiView() },
    });
    // Designs the system hands the app, such as one double-clicked in the
    // Finder or given to `open -a KannWas.app` (macOS only).
    app.onOpenFiles(&state, openFiles);
    const server = if (mcp) startMcp(app.gpa, &state, minimal) else null;
    defer if (server) |s| s.stop();
    try app.run();
}

fn startMcp(gpa: std.mem.Allocator, state: *App, minimal: anytype) ?*mcp_desktop.Server {
    const server = mcp_desktop.Server.start(gpa, state, .{
        .runtime_dir = env(minimal, "XDG_RUNTIME_DIR"),
    }, .nanoui) catch |e| {
        std.log.err("MCP access couldn't start: {t}", .{e});
        state.setStatus("MCP access couldn't start: {t}", .{e});
        return null;
    };
    log.print("MCP access is on at {s}; agents connect with kann-was-mcp", .{server.path()});
    state.setStatus("MCP access is on", .{});
    return server;
}

/// One window shows one design, so it takes the first file it is given.
fn openFiles(ctx: *anyopaque, paths: []const []const u8) void {
    const state: *App = @ptrCast(@alignCast(ctx));
    if (paths.len > 0) state.openFromSystem(paths[0]);
}

fn nonEmpty(v: ?[]const u8) ?[]const u8 {
    return if (v) |s| if (s.len > 0) s else null else null;
}

fn env(minimal: anytype, key: []const u8) ?[]const u8 {
    if (comptime !@import("mcp_socket.zig").supported) return null;
    return minimal.environ.getPosix(key);
}
