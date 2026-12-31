const std = @import("std");
const zlinter = @import("zlinter");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const portable = b.option(bool, "portable", "Use portable text and CPU rendering") orelse false;
    const filters = b.option([]const []const u8, "test-filter", "Run only the tests whose names contain this") orelse &.{};

    const nanoui = b.dependency("nanoui", .{
        .target = target,
        .optimize = optimize,
        .portable = portable,
    }).module("nanoui");
    // libgit2, for the Changes panel: designs are tracked in git without
    // the git command. Only local repository work, no network.
    const git2_dep = b.dependency("libgit2", .{
        .target = target,
        .optimize = optimize,
    });
    // Its static library links Security and CoreFoundation itself, and in the
    // Nix sandbox Zig searches no framework paths for a static library, so
    // hand it the SDK's (Nix sets SDKROOT; elsewhere ask xcrun). It links iconv
    // too, and Zig searches no library paths when the target names a macOS
    // version, as `just mac-app` does.
    if (target.result.os.tag == .macos) {
        const sdk = b.graph.environ_map.get("SDKROOT") orelse
            std.zig.system.darwin.getSdk(b.allocator, b.graph.io, &target.result);
        if (sdk) |path| {
            const module = git2_dep.artifact("git2").root_module;
            module.addSystemFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{ path, "System/Library/Frameworks" }) });
            module.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ path, "usr/lib" }) });
        }
    }
    const git2 = git2_dep.module("git2");
    const imports: []const std.Build.Module.Import = &.{
        .{ .name = "nanoui", .module = nanoui },
        .{ .name = "git2", .module = git2 },
    };

    const exe = b.addExecutable(.{
        .name = "kann-was",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = imports,
        }),
    });
    // A window of its own on Windows, without a console window beside it.
    if (target.result.os.tag == .windows) exe.subsystem = .windows;
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run the editor (opens its window)").dependOn(&run.step);

    // The language server for .kw files, for editors such as Zed:
    // LSP over stdin and stdout, no arguments needed.
    const lsp = b.addExecutable(.{
        .name = "kannwas-lsp",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/lsp.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    b.installArtifact(lsp);
    b.step("lsp", "Build the language server into zig-out/bin/").dependOn(&b.addInstallArtifact(lsp, .{}).step);

    // The stdio MCP server for agents, which relays to an editor started
    // with --mcp. libc for the socket directory's owner and mode checks.
    const mcp_bridge = b.addExecutable(.{
        .name = "kann-was-mcp",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/mcp_bridge.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    b.installArtifact(mcp_bridge);
    macApp(b, target, exe, mcp_bridge);

    // Works with designs from the command line, such as to draw a page in a
    // terminal such as Rex: `just cli terminal design.kw "Page"`.
    const cli = b.addExecutable(.{
        .name = "kann-was-cli",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cli.zig"),
            .target = target,
            .optimize = optimize,
            .imports = imports,
        }),
    });
    b.installArtifact(cli);
    b.step("cli", "Build the command line tool into zig-out/bin/").dependOn(&b.addInstallArtifact(cli, .{}).step);

    // The editor rendered offscreen to a PNG: `zig build snapshot -- out.png`.
    const snapshot = b.addRunArtifact(b.addExecutable(.{
        .name = "kann-was-snapshot",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/snapshot.zig"),
            .target = target,
            .optimize = optimize,
            .imports = imports,
        }),
    }));
    snapshot.addPassthruArgs();
    b.step("snapshot", "Render the editor offscreen to a PNG (-- out.png [design.kw])").dependOn(&snapshot.step);

    // Frame times while the canvas pans and zooms, offscreen:
    // `just bench design.kw`.
    const bench_exe = b.addExecutable(.{
        .name = "kann-was-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bench.zig"),
            .target = target,
            .optimize = optimize,
            .imports = imports,
        }),
    });
    const bench = b.addRunArtifact(bench_exe);
    bench.addPassthruArgs();
    b.step("bench", "Time canvas frames while panning and zooming (-- design.kw [--render] [--json FILE] [--compare FILE])").dependOn(&bench.step);

    // How long kann-was-cli takes to show a page in Rex:
    // `just bench-terminal design.kw`.
    const bench_terminal = b.addExecutable(.{
        .name = "kann-was-bench-terminal",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/terminal_bench.zig"),
            .target = target,
            .optimize = optimize,
            .imports = imports,
        }),
    });
    const bench_terminal_step = b.step("bench-terminal", "Build the terminal benchmark, and the kann-was-cli it times, into zig-out/bin/");
    for ([_]*std.Build.Step.Compile{ cli, bench_terminal }) |tool| bench_terminal_step.dependOn(&b.addInstallArtifact(tool, .{}).step);

    // The web editor: the document and canvas logic compiled to WebAssembly,
    // next to the JavaScript UI and WebGL renderer in web/. It is part of the
    // install step, so `zig build` catches a broken web build too. Serve
    // zig-out/web/ with any static file server.
    const wasm = b.addExecutable(.{
        .name = "kann-was",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/wasm.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding }),
            .optimize = .ReleaseSmall,
        }),
    });
    // No main: the browser calls the exported functions.
    wasm.entry = .disabled;
    wasm.rdynamic = true;
    const web_dir: std.Build.InstallDir = .{ .custom = "web" };
    const web = b.step("web", "Build the web editor into zig-out/web/");
    web.dependOn(&b.addInstallArtifact(wasm, .{ .dest_dir = .{ .override = web_dir } }).step);
    web.dependOn(&b.addInstallDirectory(.{ .source_dir = b.path("web"), .install_dir = web_dir, .install_subdir = "" }).step);
    // The app icon as the page's favicon, which index.html links.
    web.dependOn(&b.addInstallFileWithDir(b.path("assets/app-icon.svg"), web_dir, "favicon.svg").step);
    b.getInstallStep().dependOn(web);

    // Tests render views offscreen with ui.Tester: no window opens.
    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = imports,
        }),
        .filters = filters,
        .test_runner = .{ .path = b.path("src/test_runner.zig"), .mode = .simple },
    });
    // The Figma example in examples/, for the importer's tests.
    tests.root_module.addAnonymousImport("boarding_pass_fig", .{ .root_source_file = b.path("examples/Boarding Pass.fig") });
    // `just coverage` runs these tests under zig-cov, which passes both
    // options. Instrumenting needs the LLVM backend, SanitizerCoverage
    // counters (fuzz) and libc, whose atexit handler writes the counts.
    if (b.option(bool, "coverage", "Instrument the tests for zig-cov") orelse false) {
        tests.use_llvm = true;
        tests.root_module.fuzz = true;
        tests.root_module.link_libc = true;
        if (b.option([]const u8, "coverage-rt", "Path to zig-cov-rt.o")) |rt| {
            tests.root_module.addObjectFile(.{ .cwd_relative = rt });
        }
    }
    b.step("test", "Run the tests").dependOn(&b.addRunArtifact(tests).step);

    // Lint with zlinter. Only our own sources: not zig-pkg/ or .zig-cache/.
    b.step("lint", "Lint the source code").dependOn(lint: {
        var linter = zlinter.builder(b, .{});
        linter.addPaths(.{
            .include_dirs = &.{b.path("src")},
            .include_files = &.{b.path("build.zig")},
        });
        // Short names such as x, w, and r are normal in drawing code.
        linter.addRule(.{ .builtin = .field_naming }, .{
            .error_field_min_len = .off,
            .enum_field_min_len = .off,
            .struct_field_min_len = .off,
            .union_field_min_len = .off,
        });
        linter.addRule(.{ .builtin = .declaration_naming }, .{ .decl_name_min_len = .off });
        // Exported functions are named by the ABI they serve, such as the
        // fuzzer hooks in the test runner.
        linter.addRule(.{ .builtin = .function_naming }, .{ .exclude_export = true });
        linter.addRule(.{ .builtin = .file_naming }, .{});
        linter.addRule(.{ .builtin = .switch_case_ordering }, .{});
        linter.addRule(.{ .builtin = .no_unused }, .{});
        linter.addRule(.{ .builtin = .no_deprecated }, .{});
        linter.addRule(.{ .builtin = .no_orelse_unreachable }, .{});
        break :lint linter.build();
    });
}

/// The Mac app: `zig build app` puts the editor and kann-was-mcp in
/// zig-out/KannWas.app, with the icon from assets/ and .kw and .kannwas
/// designs declared as its documents, so the Finder opens them in it. Only
/// on macOS; `zig build` alone leaves it out.
fn macApp(b: *std.Build, target: std.Build.ResolvedTarget, exe: *std.Build.Step.Compile, mcp_bridge: *std.Build.Step.Compile) void {
    const app_step = b.step("app", "Build the Mac app, zig-out/KannWas.app (macOS only)");
    if (target.result.os.tag != .macos) {
        app_step.dependOn(&b.addFail("KannWas.app is a macOS app: build it on a Mac").step);
        return;
    }
    const bundle = b.addWriteFiles();
    _ = bundle.add("Contents/Info.plist", info_plist);
    _ = bundle.addCopyFile(exe.getEmittedBin(), "Contents/MacOS/kann-was");
    // The MCP server for agents, so MCP clients can run it from the app.
    _ = bundle.addCopyFile(mcp_bridge.getEmittedBin(), "Contents/MacOS/kann-was-mcp");
    // Made from assets/app-icon-1024.png with its corners cut round and
    // inset to the 824-pixel tile of macOS icons, with sips and iconutil.
    _ = bundle.addCopyFile(b.path("assets/KannWas.icns"), "Contents/Resources/KannWas.icns");
    app_step.dependOn(&b.addInstallDirectory(.{
        .source_dir = bundle.getDirectory(),
        .install_dir = .prefix,
        .install_subdir = "KannWas.app",
    }).step);
}

const version = @import("build.zig.zon").version;

/// One document type for both design extensions: the Finder shows them as
/// kann-was designs and opens them in the app, which takes them with
/// `App.onOpenFiles` (main.zig).
const info_plist =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    \\<plist version="1.0">
    \\<dict>
    \\  <key>CFBundleName</key><string>kann-was</string>
    \\  <key>CFBundleDisplayName</key><string>kann-was</string>
    \\  <key>CFBundleIdentifier</key><string>com.github.thekorn.kann-was</string>
    \\  <key>CFBundleExecutable</key><string>kann-was</string>
    \\  <key>CFBundleIconFile</key><string>KannWas</string>
    \\  <key>CFBundlePackageType</key><string>APPL</string>
    \\  <key>CFBundleShortVersionString</key><string>
++ version ++
    \\</string>
    \\  <key>CFBundleVersion</key><string>
++ version ++
    \\</string>
    \\  <key>LSMinimumSystemVersion</key><string>13.0</string>
    \\  <key>NSHighResolutionCapable</key><true/>
    \\  <key>NSPrincipalClass</key><string>NSApplication</string>
    \\  <key>CFBundleDocumentTypes</key>
    \\  <array>
    \\    <dict>
    \\      <key>CFBundleTypeName</key><string>kann-was design</string>
    \\      <key>CFBundleTypeRole</key><string>Editor</string>
    \\      <key>LSHandlerRank</key><string>Owner</string>
    \\      <key>LSItemContentTypes</key><array><string>com.github.thekorn.kann-was.design</string></array>
    \\    </dict>
    \\  </array>
    \\  <key>UTExportedTypeDeclarations</key>
    \\  <array>
    \\    <dict>
    \\      <key>UTTypeIdentifier</key><string>com.github.thekorn.kann-was.design</string>
    \\      <key>UTTypeDescription</key><string>kann-was design</string>
    \\      <key>UTTypeConformsTo</key><array><string>public.utf8-plain-text</string></array>
    \\      <key>UTTypeTagSpecification</key>
    \\      <dict>
    \\        <key>public.filename-extension</key><array><string>kw</string><string>kannwas</string></array>
    \\      </dict>
    \\    </dict>
    \\  </array>
    \\</dict>
    \\</plist>
    \\
;
