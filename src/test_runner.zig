//! Test runner for `zig build test`, adapted for Zig 0.17 from
//! https://gist.github.com/karlseguin/c6bea5b35e4e8d26af6f81c22cb5d76b
//!
//! Prints one line per test with its time, a summary, and the slowest tests.
//! Output goes to stderr, so tests keep stdout to themselves.
//! Filter with `zig build test -Dtest-filter=...`. Environment variables:
//!   TEST_VERBOSE=false     print a dot per test instead of its name and time
//!   TEST_FAIL_FIRST=true   stop at the first failing test
//! Tests named "tests:beforeAll" and "tests:afterAll" run once before and
//! after all other tests.
const std = @import("std");
const Io = std.Io;
const builtin = @import("builtin");

const border: *const [80]u8 = &@splat('=');

pub const std_options: std.Options = .{ .logFn = log };

// Named in the panic handler, so a crash says which test caused it.
var current_test: ?[]const u8 = null;
var log_err_count: usize = 0;

pub fn main(init: std.process.Init) !void {
    const env = Env.init(init.environ_map);

    var slowest = SlowTracker.init(init.gpa, 5);
    defer slowest.deinit();

    var pass: usize = 0;
    var fail: usize = 0;
    var skip: usize = 0;
    var leak: usize = 0;

    for (builtin.test_functions) |t| {
        if (isSetup(t)) {
            runFn(init, t) catch |err| {
                printStatus(.fail, "\nsetup \"{s}\" failed: {t}\n", .{ t.name, err });
                return err;
            };
        }
    }

    for (builtin.test_functions) |t| {
        if (isSetup(t) or isTeardown(t)) continue;

        const name = friendlyName(t.name);
        current_test = name;
        const outcome = runTest(init, name, t);
        current_test = null;
        slowest.record(name, outcome.ns);

        var status: Status = .pass;
        if (outcome.result) |_| {
            if (outcome.log_errors > 0) {
                status = .fail;
                printStatus(.fail, "\n{s}\n\"{s}\" - logged {d} error{s}\n{s}\n", .{ border, name, outcome.log_errors, plural(outcome.log_errors), border });
            }
        } else |err| {
            status = if (err == error.SkipZigTest) .skip else .fail;
        }
        if (outcome.leaks > 0) {
            leak += 1;
            status = .fail;
            printStatus(.fail, "\n{s}\n\"{s}\" - Memory Leak\n{s}\n", .{ border, name, border });
        }
        switch (status) {
            .pass => pass += 1,
            .fail => fail += 1,
            .skip => skip += 1,
        }

        if (env.verbose) {
            const ms = @as(f64, @floatFromInt(outcome.ns)) / 1_000_000.0;
            printStatus(status, "{s} ({d:.2}ms)\n", .{ name, ms });
        } else {
            printStatus(status, ".", .{});
        }
        if (status == .fail and env.fail_first) break;
    }

    for (builtin.test_functions) |t| {
        if (isTeardown(t)) {
            runFn(init, t) catch |err| {
                printStatus(.fail, "\nteardown \"{s}\" failed: {t}\n", .{ t.name, err });
                return err;
            };
        }
    }

    const total = pass + fail;
    printStatus(if (fail == 0) .pass else .fail, "\n{d} of {d} test{s} passed\n", .{ pass, total, plural(total) });
    if (skip > 0) printStatus(.skip, "{d} test{s} skipped\n", .{ skip, plural(skip) });
    if (leak > 0) printStatus(.fail, "{d} test{s} leaked\n", .{ leak, plural(leak) });
    std.debug.print("\n", .{});
    slowest.display();
    std.debug.print("\n", .{});
    std.process.exit(if (fail == 0) 0 else 1);
}

const Outcome = struct {
    result: anyerror!void,
    ns: u64,
    log_errors: usize,
    leaks: usize,
};

/// Runs one test with a fresh std.testing allocator and Io, as the default
/// runner does, and counts what it leaked and logged as errors. Prints a
/// failure here, while its error return trace is still available.
fn runTest(init: std.process.Init, name: []const u8, t: std.lang.TestFn) Outcome {
    setUpTesting(init);
    log_err_count = 0;
    const start = Io.Clock.awake.now(init.io);
    const result = t.func();
    const ns: u64 = @intCast(start.durationTo(Io.Clock.awake.now(init.io)).toNanoseconds());
    if (result) |_| {} else |err| if (err != error.SkipZigTest) {
        printStatus(.fail, "\n{s}\n\"{s}\" - {t}\n{s}\n", .{ border, name, err, border });
        if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
    }
    const log_errors = log_err_count;
    std.testing.io_instance.deinit();
    return .{
        .result = result,
        .ns = ns,
        .log_errors = log_errors,
        .leaks = std.testing.allocator_instance.deinit(),
    };
}

fn runFn(init: std.process.Init, t: std.lang.TestFn) anyerror!void {
    setUpTesting(init);
    defer {
        std.testing.io_instance.deinit();
        _ = std.testing.allocator_instance.deinit();
    }
    return t.func();
}

fn setUpTesting(init: std.process.Init) void {
    std.testing.allocator_instance = .init(std.heap.page_allocator, .{
        .canary = 0xc3a701ba,
        .check_write_after_free = true,
    });
    std.testing.io_instance = .init(std.testing.allocator, .{
        .argv0 = .init(init.minimal.args),
        .environ = init.minimal.environ,
    });
    std.testing.environ = init.minimal.environ;
    std.testing.log_level = .warn;
}

/// "document.test.undo restores the text" -> "undo restores the text"
fn friendlyName(name: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, name, '.');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, "test")) {
            const rest = it.rest();
            return if (rest.len > 0) rest else name;
        }
    }
    return name;
}

fn plural(n: usize) []const u8 {
    return if (n != 1) "s" else "";
}

fn log(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    if (@backingInt(level) <= @backingInt(std.log.Level.err)) log_err_count +|= 1;
    if (@backingInt(level) <= @backingInt(std.testing.log_level)) {
        std.debug.print("[" ++ @tagName(scope) ++ "] (" ++ @tagName(level) ++ "): " ++ format ++ "\n", args);
    }
}

const Status = enum { pass, fail, skip };

fn printStatus(s: Status, comptime format: []const u8, args: anytype) void {
    std.debug.print("{s}", .{switch (s) {
        .pass => "\x1b[32m",
        .fail => "\x1b[31m",
        .skip => "\x1b[33m",
    }});
    std.debug.print(format ++ "\x1b[0m", args);
}

const SlowTracker = struct {
    max: usize,
    slowest: SlowestQueue,
    allocator: std.mem.Allocator,

    const SlowestQueue = std.PriorityDequeue(TestInfo, void, compareTiming);
    const TestInfo = struct { ns: u64, name: []const u8 };

    fn init(allocator: std.mem.Allocator, count: u32) SlowTracker {
        var slowest: SlowestQueue = .empty;
        slowest.ensureTotalCapacity(allocator, count) catch @panic("OOM");
        return .{ .max = count, .slowest = slowest, .allocator = allocator };
    }

    fn deinit(self: *SlowTracker) void {
        self.slowest.deinit(self.allocator);
    }

    fn record(self: *SlowTracker, name: []const u8, ns: u64) void {
        if (self.slowest.count() >= self.max) {
            // Faster than the fastest tracked test: not one of the slowest.
            if (self.slowest.peekMin().?.ns > ns) return;
            _ = self.slowest.popMin();
        }
        self.slowest.push(self.allocator, .{ .ns = ns, .name = name }) catch @panic("OOM");
    }

    fn display(self: *SlowTracker) void {
        const count = self.slowest.count();
        std.debug.print("Slowest {d} test{s}:\n", .{ count, plural(count) });
        while (self.slowest.popMin()) |info| {
            const ms = @as(f64, @floatFromInt(info.ns)) / 1_000_000.0;
            std.debug.print("  {d:.2}ms\t{s}\n", .{ ms, info.name });
        }
    }

    fn compareTiming(_: void, a: TestInfo, b: TestInfo) std.math.Order {
        return std.math.order(a.ns, b.ns);
    }
};

const Env = struct {
    verbose: bool,
    fail_first: bool,

    fn init(map: *const std.process.Environ.Map) Env {
        return .{
            .verbose = readBool(map, "TEST_VERBOSE", true),
            .fail_first = readBool(map, "TEST_FAIL_FIRST", false),
        };
    }

    fn readBool(map: *const std.process.Environ.Map, key: []const u8, default: bool) bool {
        const value = map.get(key) orelse return default;
        return std.ascii.eqlIgnoreCase(value, "true");
    }
};

pub const panic = std.debug.FullPanic(struct {
    fn panicFn(msg: []const u8, first_trace_addr: ?usize) noreturn {
        if (current_test) |name| {
            std.debug.print("\x1b[31m{s}\npanic running \"{s}\"\n{s}\x1b[0m\n", .{ border, name, border });
        }
        std.debug.defaultPanic(msg, first_trace_addr);
    }
}.panicFn);

// `just coverage` builds the tests with -ffuzz, which links Zig's fuzzer, and
// the fuzzer calls back into the test runner through these functions. Only
// fuzzing calls them, and this runner never starts it.
comptime {
    if (builtin.fuzz) _ = fuzz_hooks;
}

const fuzz_hooks = struct {
    const Slice = std.Build.abi.fuzz.Slice;

    fn unsupported() noreturn {
        @panic("this test runner does not support fuzzing");
    }

    export fn runner_test_run(_: u32) void {
        unsupported();
    }
    export fn runner_test_name(_: u32) Slice {
        unsupported();
    }
    export fn runner_broadcast_input(_: u32, _: Slice) void {
        unsupported();
    }
    export fn runner_start_input_poller() void {
        unsupported();
    }
    export fn runner_stop_input_poller() void {
        unsupported();
    }
    export fn runner_futex_wait(_: *const u32, _: u32) bool {
        unsupported();
    }
    export fn runner_futex_wake(_: *const u32, _: u32) void {
        unsupported();
    }
};

fn isSetup(t: std.lang.TestFn) bool {
    return std.mem.endsWith(u8, t.name, "tests:beforeAll");
}

fn isTeardown(t: std.lang.TestFn) bool {
    return std.mem.endsWith(u8, t.name, "tests:afterAll");
}
