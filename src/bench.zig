//! `just bench design.kw`: times the editor's frames while the
//! canvas pans and zooms, offscreen, as `snapshot.zig` renders it: by Metal
//! on macOS and by NanoUI's CPU renderer on Linux and elsewhere.
//!
//! Each scenario moves the canvas a step per frame, as a trackpad does,
//! and times the whole frame (the view built, laid out and painted into
//! GPU instances) and, with `--render`, drawing it to pixels too;
//! `zoom-rest` times only the first frames after each short zoom, once
//! the canvas rests and is painted exactly; `zoom-in` only zooms in, and
//! its `--snap` shows the frame while it still moves, not once it rests. It
//! prints the median, 95th percentile and worst frame per scenario, and
//! with `--json FILE` writes them for a later `--compare FILE` to set the
//! new numbers beside.
//!
//!     just bench design.kw --json before.json
//!     just bench design.kw --compare before.json
const std = @import("std");
const builtin = @import("builtin");
const ui = @import("nanoui").ui;
const App = @import("app.zig").App;
const canvas = @import("canvas.zig");

const usage =
    \\usage: kann-was-bench DESIGN.kw [options]
    \\  --frames N       frames per scenario (default 120)
    \\  --width W        window width in points (default 1440)
    \\  --height H       window height in points (default 900)
    \\  --scale S        device pixels per point (default 2)
    \\  --render         also draw each frame to pixels (GPU or CPU)
    \\  --only NAME      run only the scenarios whose names contain NAME
    \\  --json FILE      write the results as JSON
    \\  --snap DIR       write each scenario's last frame to DIR/NAME.png,
    \\                   once the canvas rests (zoom-in: while it zooms)
    \\  --compare FILE   print these results beside an earlier --json run
    \\
;

const Options = struct {
    design: []const u8 = "",
    frames: usize = 120,
    width: f32 = 1440,
    height: f32 = 900,
    scale: f32 = 2,
    render: bool = false,
    only: ?[]const u8 = null,
    json: ?[]const u8 = null,
    compare: ?[]const u8 = null,
    snap: ?[]const u8 = null,
};

/// How a scenario moves the canvas: called before frame `i` of `n`.
const Step = *const fn (cv: *canvas.Canvas, center: canvas.Vec2, i: usize, n: usize) void;

const Scenario = struct {
    name: []const u8,
    about: []const u8,
    /// The zoom to start from: null for the whole artboard fitted.
    zoom: ?f32,
    step: Step,
    /// Times only the first `rest_frames` frames once each step's zoom
    /// comes to rest, not the frames that move it: `step` is then a
    /// gesture's frame, and is called until the canvas rests.
    rest: bool = false,
    /// `--snap` shows the last frame as it was drawn while moving, not
    /// painted again once the canvas rests.
    snap_moving: bool = false,
};

const scenarios = [_]Scenario{
    .{ .name = "idle", .about = "redraw with nothing moving", .zoom = null, .step = still },
    .{ .name = "pan-fit", .about = "pan, whole artboard fitted", .zoom = null, .step = pan },
    .{ .name = "zoom", .about = "zoom in from fit and back out", .zoom = null, .step = zoomInOut },
    .{ .name = "pan-100", .about = "pan at 100%", .zoom = 1, .step = pan },
    .{ .name = "pan-300", .about = "pan at 300%", .zoom = 3, .step = pan },
    .{ .name = "zoom-rest", .about = "first frames once a short zoom rests", .zoom = null, .step = zoomGesture, .rest = true },
    .{ .name = "zoom-in", .about = "zoom in 4x from fit, snapped while moving", .zoom = null, .step = zoomIn, .snap_moving = true },
};

/// Frames timed after each gesture of a `rest` scenario: the first, which
/// paints exactly, and those making pictures at their new sizes.
const rest_frames = 4;

/// Frames a gesture of a `rest` scenario zooms for.
const gesture_frames = 5;

fn still(_: *canvas.Canvas, _: canvas.Vec2, _: usize, _: usize) void {}

/// 6 points a frame, turning every 30 frames, diagonally.
fn pan(cv: *canvas.Canvas, _: canvas.Vec2, i: usize, _: usize) void {
    const dir: f32 = if ((i / 30) % 2 == 0) -1 else 1;
    cv.pan = cv.pan.add(.{ .x = 6 * dir, .y = 3 * dir });
}

/// In by 4% a frame for the first half, then back out.
fn zoomInOut(cv: *canvas.Canvas, center: canvas.Vec2, i: usize, n: usize) void {
    cv.zoomAt(center, if (i < n / 2) 1.04 else 1.0 / 1.04);
}

/// In to 4 times the zoom it starts at, evenly over the `n` frames.
fn zoomIn(cv: *canvas.Canvas, center: canvas.Vec2, _: usize, n: usize) void {
    cv.zoomAt(center, std.math.pow(f32, 4, 1 / @as(f32, @floatFromInt(n))));
}

/// A gesture of 5 frames, 2% each: in for the first half of the gestures,
/// then back out. `i` counts timed frames.
fn zoomGesture(cv: *canvas.Canvas, center: canvas.Vec2, i: usize, n: usize) void {
    cv.zoomAt(center, if (i < n / 2) 1.02 else 1.0 / 1.02);
}

pub const Stat = struct {
    median: f64,
    p95: f64,
    max: f64,
    mean: f64,

    pub fn of(v: []f64) Stat {
        std.mem.sort(f64, v, {}, std.sort.asc(f64));
        var sum: f64 = 0;
        for (v) |x| sum += x;
        return .{
            .median = v[v.len / 2],
            .p95 = v[@min(v.len - 1, (v.len * 95) / 100)],
            .max = v[v.len - 1],
            .mean = sum / @as(f64, @floatFromInt(v.len)),
        };
    }
};

/// One scenario's numbers, in milliseconds per frame.
const Result = struct {
    name: []const u8,
    frame: Stat,
    build: Stat,
    layout: Stat,
    paint: Stat,
    render: ?Stat = null,
    nodes: usize,
    instances: usize,
};

const Report = struct {
    os: []const u8,
    optimize: []const u8,
    renderer: []const u8,
    design: []const u8,
    frames: usize,
    width: f32,
    height: f32,
    scale: f32,
    results: []const Result,
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const opts = parse(args) catch {
        std.debug.print("{s}", .{usage});
        std.process.exit(2);
    };
    const io = init.io;

    var state = try App.init(init.gpa, io);
    defer state.deinit();
    // The editor logs why a design can't be opened, and keeps its example.
    state.openPath(opts.design);
    if (state.path == null) std.process.exit(1);
    // As the editor opens: no layers list, no inspector.

    var t: ui.Tester = undefined;
    try t.init(init.gpa, .init(&state, App.view), .{ .width = opts.width, .height = opts.height, .scale = opts.scale });
    defer t.deinit();

    // NanoUI draws with Metal on macOS, on the CPU on Linux or when built portable.
    const renderer = if (ui.portable) "cpu" else "metal";
    std.debug.print("kann-was-bench: {s}, {d} shapes, {d}x{d} @{d}x, {s} build, {s} renderer, {d} frames per scenario\n", .{
        std.Io.Dir.path.basename(opts.design), state.doc.shapes.items.len, opts.width, opts.height, opts.scale, @tagName(builtin.mode), renderer, opts.frames,
    });

    // Warm up: open, fit, and let pictures decode, as a user waits for the
    // design to show before moving it.
    t.settle(2);
    t.pump(0.2);
    // Large pictures are decoded off the frame, by threads.
    while (state.render_cache.decoding()) t.frame();
    t.settle(2);

    var results: std.ArrayList(Result) = .empty;
    const center: canvas.Vec2 = .{ .x = state.workspace.x + state.workspace.w / 2, .y = state.workspace.h / 2 };
    for (scenarios) |sc| {
        if (opts.only) |o| if (std.mem.find(u8, sc.name, o) == null) continue;
        // Start each from the artboard fitted, then at its zoom about the
        // middle of the workspace, settled so it starts warm.
        state.fitted = true;
        t.frame();
        state.fitted = false;
        if (sc.zoom) |z| state.cv.zoomAt(center, z / state.cv.zoom);
        t.settle(1);
        // Past the moving zoom's rest, so it starts painted exactly.
        t.advance(0.3);

        const n = opts.frames;
        const frame_ms = try arena.alloc(f64, n);
        const build_ms = try arena.alloc(f64, n);
        const layout_ms = try arena.alloc(f64, n);
        const paint_ms = try arena.alloc(f64, n);
        const render_ms = try arena.alloc(f64, n);
        for (0..n) |i| {
            if (sc.rest and (i % rest_frames == 0)) {
                // A gesture, then still frames until the canvas rests (in
                // well under a second): the frame it rests in is timed.
                for (0..gesture_frames) |_| {
                    sc.step(&state.cv, center, i, n);
                    t.frame();
                }
                frame_ms[i] = 0;
                for (0..60) |_| {
                    const t0 = std.Io.Clock.awake.now(io);
                    t.frame();
                    const t1 = std.Io.Clock.awake.now(io);
                    if (state.render_cache.step != null) continue;
                    frame_ms[i] = ms(t0, t1);
                    break;
                }
            } else {
                if (!sc.rest) sc.step(&state.cv, center, i, n);
                const t0 = std.Io.Clock.awake.now(io);
                t.frame();
                frame_ms[i] = ms(t0, std.Io.Clock.awake.now(io));
            }
            const t1 = std.Io.Clock.awake.now(io);
            build_ms[i] = t.ctx.stats.build_ms;
            layout_ms[i] = t.ctx.stats.layout_ms;
            paint_ms[i] = t.ctx.stats.paint_ms;
            if (opts.render) {
                const px = try t.render(init.gpa);
                px.deinit(init.gpa);
                render_ms[i] = ms(t1, std.Io.Clock.awake.now(io));
            }
        }
        const r: Result = .{
            .name = sc.name,
            .frame = .of(frame_ms),
            .build = .of(build_ms),
            .layout = .of(layout_ms),
            .paint = .of(paint_ms),
            .render = if (opts.render) Stat.of(render_ms) else null,
            .nodes = t.ctx.stats.nodes,
            .instances = t.ctx.stats.instances,
        };
        try results.append(arena, r);
        if (opts.snap) |dir| {
            // As it rests, painted exactly, unless it shows the moving frame.
            if (!sc.snap_moving) t.advance(0.3);
            std.Io.Dir.cwd().createDirPath(io, dir) catch {};
            try t.screenshot(try arena.print("{s}/{s}.png", .{ dir, sc.name }));
        }
        std.debug.print("  {s:<8} {s}\n", .{ sc.name, sc.about });
    }

    const report: Report = .{
        .os = @tagName(builtin.os.tag),
        .optimize = @tagName(builtin.mode),
        .renderer = renderer,
        .design = std.Io.Dir.path.basename(opts.design),
        .frames = opts.frames,
        .width = opts.width,
        .height = opts.height,
        .scale = opts.scale,
        .results = results.items,
    };

    var buf: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writer(io, &buf);
    const w = &out.interface;
    if (opts.compare) |path| {
        const before_text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(16 << 20)) catch |e| {
            std.debug.print("kann-was-bench: couldn't read {s}: {t}\n", .{ path, e });
            std.process.exit(1);
        };
        const before = std.json.parseFromSliceLeaky(Report, arena, before_text, .{ .ignore_unknown_fields = true }) catch |e| {
            std.debug.print("kann-was-bench: {s} isn't a bench report: {t}\n", .{ path, e });
            std.process.exit(1);
        };
        try printCompare(w, before, report);
    } else try printTable(w, report);
    try w.flush();

    if (opts.json) |path| {
        var file = try std.Io.Dir.cwd().createFile(io, path, .{});
        defer file.close(io);
        var file_buf: [4096]u8 = undefined;
        var fw = file.writer(io, &file_buf);
        try std.json.Stringify.value(report, .{ .whitespace = .indent_2 }, &fw.interface);
        try fw.interface.writeByte('\n');
        try fw.interface.flush();
    }
}

fn ms(a: std.Io.Timestamp, b: std.Io.Timestamp) f64 {
    return @as(f64, @floatFromInt(a.durationTo(b).toNanoseconds())) / 1e6;
}

fn parse(args: []const [:0]const u8) !Options {
    var o: Options = .{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--render")) {
            o.render = true;
            continue;
        }
        if (!std.mem.startsWith(u8, a, "--")) {
            o.design = a;
            continue;
        }
        i += 1;
        if (i >= args.len) return error.MissingValue;
        const v = args[i];
        if (std.mem.eql(u8, a, "--frames")) {
            o.frames = @max(2, try std.fmt.parseInt(usize, v, 10));
        } else if (std.mem.eql(u8, a, "--width")) {
            o.width = try std.fmt.parseFloat(f32, v);
        } else if (std.mem.eql(u8, a, "--height")) {
            o.height = try std.fmt.parseFloat(f32, v);
        } else if (std.mem.eql(u8, a, "--scale")) {
            o.scale = try std.fmt.parseFloat(f32, v);
        } else if (std.mem.eql(u8, a, "--only")) {
            o.only = v;
        } else if (std.mem.eql(u8, a, "--json")) {
            o.json = v;
        } else if (std.mem.eql(u8, a, "--compare")) {
            o.compare = v;
        } else if (std.mem.eql(u8, a, "--snap")) {
            o.snap = v;
        } else return error.UnknownOption;
    }
    if (o.design.len == 0) return error.MissingDesign;
    return o;
}

fn printTable(w: *std.Io.Writer, r: Report) !void {
    try w.print("\nms per frame       median    p95    max |  build layout  paint{s} |  fps(median)\n", .{if (r.results.len > 0 and r.results[0].render != null) " render" else ""});
    for (r.results) |x| {
        try w.print("{s:<16} {d:>8.2} {d:>6.2} {d:>6.2} | {d:>6.2} {d:>6.2} {d:>6.2}", .{ x.name, x.frame.median, x.frame.p95, x.frame.max, x.build.median, x.layout.median, x.paint.median });
        if (x.render) |rr| try w.print(" {d:>6.2}", .{rr.median});
        try w.print(" | {d:>8.1}\n", .{fps(x.frame.median + if (x.render) |rr| rr.median else 0)});
    }
}

fn printCompare(w: *std.Io.Writer, before: Report, after: Report) !void {
    try w.print("\nbefore: {s} {s} {s}   after: {s} {s} {s}\n", .{ before.os, before.optimize, before.renderer, after.os, after.optimize, after.renderer });
    try w.print("ms per frame (median / p95)   before            after        speedup\n", .{});
    for (after.results) |a| {
        const b = for (before.results) |b| {
            if (std.mem.eql(u8, b.name, a.name)) break b;
        } else continue;
        const bt = b.frame.median + if (b.render) |r| r.median else 0;
        const at = a.frame.median + if (a.render) |r| r.median else 0;
        try w.print("{s:<16} {d:>8.2} / {d:>7.2}   {d:>7.2} / {d:>7.2}   {d:>6.1}x\n", .{ a.name, bt, b.frame.p95, at, a.frame.p95, bt / @max(at, 1e-6) });
    }
}

fn fps(frame_ms: f64) f64 {
    return 1000 / @max(frame_ms, 1e-6);
}
