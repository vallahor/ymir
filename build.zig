const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Strip debug information from the binary");
    const build_id = b.option([]const u8, "build_id", "Build id reported by the client") orelse
        "dev";
    const version = b.option([]const u8, "version", "Product version (default dev)") orelse "dev";
    const test_filters = b.option(
        []const []const u8,
        "filter",
        "Run only tests whose name contains this text (repeatable)",
    ) orelse &.{};

    const ymir = b.dependency("ymir", .{
        .target = target,
        .optimize = optimize,
        .build_id = build_id,
        .version = version,
    });
    const ymir_host = if (target.query.isNative()) ymir else b.dependency("ymir", .{
        .target = b.graph.host,
        .optimize = .Debug,
        .build_id = build_id,
        .version = version,
    });

    const client = ymir.module("ymir_client");
    const client_test = ymir.module("ymir_client_test");
    const server = ymir.module("ymir_server");
    const state_db = ymir.module("state_db");
    const state_paths = ymir.module("state_paths");
    const pty = ymir.module("pty");
    const oneshot = ymir.module("oneshot");
    const server_exe = ymir.artifact("ymir-server");

    const native_subscription = b.createModule(.{
        .root_source_file = b.path("shared/native_subscription.zig"),
        .target = target,
        .optimize = optimize,
    });

    const check = b.step("check", "Type check ymir-gui, its tests, and GUI tools");
    const test_step = b.step("test", "Run ymir-gui tests");

    // UI lint tool (kit ownership and old UI call count)
    const lint_module = b.createModule(.{
        .root_source_file = b.path("tools/ui_lint.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    lint_module.addAnonymousImport("owners", .{
        .root_source_file = b.path("ui/ymui/kit/owners.zig"),
    });
    const lint = b.addRunArtifact(b.addExecutable(.{
        .name = "ui_lint",
        .root_module = lint_module,
    }));
    lint.addDirectoryArg(b.path("ui"));
    const lint_step = b.step("ui_lint", "Check kit ownership and count old UI calls");
    lint_step.dependOn(&lint.step);
    check.dependOn(lint_step);
    const lint_tests = b.addRunArtifact(b.addTest(.{
        .root_module = lint_module,
        .filters = test_filters,
    }));
    b.step("ui_lint_test", "Test the UI lint rules").dependOn(&lint_tests.step);
    test_step.dependOn(&lint_tests.step);

    // ymui (Clay layout + component kit + themes)
    const ymui = b.addModule("ymui", .{
        .root_source_file = b.path("ui/ymui/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "ymir_client", .module = client }},
    });
    const ymui_test = b.createModule(.{
        .root_source_file = b.path("ui/ymui/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "ymir_client", .module = client_test }},
    });
    link_clay(b, ymui, target);
    link_clay(b, ymui_test, target);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = ymui,
        .filters = test_filters,
    })).step);
    check.dependOn(&b.addTest(.{ .root_module = ymui }).step);

    // stb_png built from our own vendored stb image headers (no server/ boundary violation)
    const stb = b.dependency("stb", .{});
    const stb_png = link_stb_png(b, target, optimize);

    // ymir_app
    const app = b.addModule("ymir_app", .{
        .root_source_file = b.path("ui/app/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "ymui", .module = ymui },
            .{ .name = "ymir_client", .module = client },
            .{ .name = "native_subscription", .module = native_subscription },
            .{ .name = "stb_png", .module = stb_png.module },
        },
    });
    app.linkLibrary(stb_png.library);
    const app_test = b.createModule(.{
        .root_source_file = b.path("ui/app/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "ymui", .module = ymui_test },
            .{ .name = "ymir_client", .module = client_test },
            .{ .name = "native_subscription", .module = native_subscription },
            .{ .name = "stb_png", .module = stb_png.module },
        },
    });
    app_test.linkLibrary(stb_png.library);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = app_test,
        .filters = test_filters,
    })).step);
    check.dependOn(&b.addTest(.{ .root_module = app }).step);

    const state_store = settings_store(b, target, optimize, state_db, state_paths, ymui, app);
    const state_store_test = settings_store(
        b,
        target,
        optimize,
        state_db,
        state_paths,
        ymui_test,
        app_test,
    );
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = state_store,
        .filters = test_filters,
    })).step);
    check.dependOn(&b.addTest(.{ .root_module = state_store }).step);

    // Cross-boundary ymir.db state test (only place importing ymir_server in ymir-gui)
    const interoperability = b.createModule(.{
        .root_source_file = b.path("server/tests/gui_state.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "state_store", .module = state_store },
            .{ .name = "ymir_server", .module = server },
            .{ .name = "ymir_app", .module = app },
        },
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = interoperability,
        .filters = test_filters,
    })).step);
    check.dependOn(&b.addTest(.{ .root_module = interoperability }).step);

    // SDL3 headers, stb_truetype, fonts, wuffs_c
    const sdl_host = b.dependency("sdl", .{ .target = b.graph.host, .optimize = optimize });
    const sans = b.dependency("font_sans", .{});
    const mono = b.dependency("font_mono", .{});
    const fonts = fonts_module(b, sans, mono);

    const sdl_header = b.addTranslateC(.{
        .root_source_file = b.path("ui/gui/sdl.h"),
        .target = target,
        .optimize = optimize,
    });
    sdl_header.addIncludePath(sdl_host.path("include"));
    const sdl = sdl_header.createModule();

    const stb_header = b.addTranslateC(.{
        .root_source_file = b.path("ui/gui/stb_truetype_api.h"),
        .target = target,
        .optimize = optimize,
    });
    stb_header.addIncludePath(stb.path("."));

    const gui = b.createModule(.{
        .root_source_file = b.path("ui/gui/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "ymui", .module = ymui },
            .{ .name = "sdl", .module = sdl },
            .{ .name = "stb_truetype", .module = stb_header.createModule() },
            .{ .name = "fonts", .module = fonts },
            .{ .name = "ymir_client", .module = client },
        },
    });
    const rasterizer = c_library(b, target, "stb_truetype");
    rasterizer.root_module.addIncludePath(stb.path("."));
    rasterizer.root_module.addCSourceFile(.{
        .file = b.path("ui/gui/stb_truetype.c"),
        .flags = &.{"-std=c11"},
    });
    if (target.result.os.tag == .macos) {
        rasterizer.root_module.addCSourceFile(.{ .file = b.path("ui/gui/system_font.m") });
        gui.linkSystemLibrary("objc", .{});
        gui.linkFramework("ImageIO", .{});
        gui.linkFramework("Metal", .{});
        gui.linkFramework("QuartzCore", .{});
        gui.linkFramework("AVFoundation", .{});
        for ([_][]const u8{ "AppKit", "CoreFoundation", "CoreText", "CoreGraphics" }) |framework|
            gui.linkFramework(framework, .{});
    }
    gui.linkLibrary(rasterizer);

    const ghostty = b.dependency("ghostty", .{
        .target = target,
        .optimize = optimize,
        .simd = false,
    });
    const wuffs = ghostty.builder.lazyDependency("wuffs", .{
        .target = target,
        .optimize = optimize,
    }) orelse return;
    const wuffs_c = wuffs.module("wuffs").import_table.get("wuffs_c") orelse return;
    gui.addImport("wuffs_c", wuffs_c);

    test_step.dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = gui,
        .filters = test_filters,
    })).step);
    check.dependOn(&b.addTest(.{ .root_module = gui }).step);

    const gui_build_options = b.addOptions();
    gui_build_options.addOptionPathUntracked("source_root", b.path("."));

    const io_threaded = io_threaded_module(b, target, optimize);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = io_threaded,
        .filters = test_filters,
    })).step);

    const main_options: std.Build.Module.CreateOptions = .{
        .root_source_file = b.path("ui/gui/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "gui", .module = gui },
            .{ .name = "state_store", .module = state_store },
            .{ .name = "pty", .module = pty },
            .{ .name = "ymui", .module = ymui },
            .{ .name = "ymir_app", .module = app },
            .{ .name = "ymir_client", .module = client },
            .{ .name = "oneshot", .module = oneshot },
            .{ .name = "sdl", .module = sdl },
            .{ .name = "gui_build_options", .module = gui_build_options.createModule() },
            .{ .name = "io_threaded", .module = io_threaded },
        },
    };

    // GUI unit and integration tests
    var headless_options = main_options;
    headless_options.root_source_file = b.path("ui/gui/headless_run.zig");
    const headless_module = b.createModule(headless_options);
    if (target.query.isNative()) headless_module.linkLibrary(sdl_host.artifact("SDL3"));
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = headless_module,
        .filters = test_filters,
    })).step);

    var terminal_options = main_options;
    terminal_options.root_source_file = b.path("ui/gui/TerminalRuntime.zig");
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = b.createModule(terminal_options),
        .filters = test_filters,
    })).step);

    const connection_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("ui/gui/HostConnection.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "ymir_app", .module = app_test },
                .{ .name = "ymir_client", .module = client_test },
                .{ .name = "state_store", .module = state_store_test },
            },
        }),
        .filters = test_filters,
    });
    test_step.dependOn(&b.addRunArtifact(connection_tests).step);

    const live_subagents_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("ui/gui/live_subagents_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "ymui", .module = ymui_test },
                .{ .name = "ymir_app", .module = app_test },
                .{ .name = "ymir_client", .module = client_test },
                .{ .name = "state_db", .module = state_db },
            },
        }),
        .filters = test_filters,
    });
    test_step.dependOn(&b.addRunArtifact(live_subagents_tests).step);

    for ([_][]const u8{
        "ui/gui/skill_install.zig",
        "ui/gui/checks_io.zig",
        "ui/gui/rebuild_job.zig",
    }) |src| {
        var opts = main_options;
        opts.root_source_file = b.path(src);
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{
            .root_module = b.createModule(opts),
            .filters = test_filters,
        })).step);
    }

    var drop_options = main_options;
    drop_options.root_source_file = b.path("ui/gui/composer_drop_test.zig");
    const drop_run = b.addRunArtifact(b.addTest(.{
        .root_module = b.createModule(drop_options),
        .filters = test_filters,
    }));
    test_step.dependOn(&drop_run.step);
    b.step("composer_drop_test", "Check a file drop on the composer").dependOn(&drop_run.step);

    check.dependOn(&b.addExecutable(.{
        .name = "ymir-gui",
        .root_module = b.createModule(main_options),
    }).step);

    // GUI tools
    const host_safe_root = ymir_host.module("safe_root");
    const host_state_db = ymir_host.module("state_db");
    const headless_check_mod = b.createModule(.{
        .root_source_file = b.path("tools/gate/headless_check.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
        .link_libc = true,
        .imports = &.{
            .{ .name = "safe_root", .module = host_safe_root },
            .{ .name = "state_db", .module = host_state_db },
        },
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = headless_check_mod,
        .filters = test_filters,
    })).step);
    check.dependOn(&b.addTest(.{ .root_module = headless_check_mod }).step);
    check.dependOn(&b.addExecutable(.{
        .name = "headless_check",
        .root_module = headless_check_mod,
    }).step);

    const icon_glyphs_mod = tool_module(b, "icon_glyphs", host_safe_root);
    const icon_glyphs = b.addRunArtifact(b.addExecutable(.{
        .name = "icon_glyphs",
        .root_module = icon_glyphs_mod,
    }));
    icon_glyphs.setCwd(b.path("."));
    icon_glyphs.has_side_effects = true;
    b.step("icon_glyphs", "Write ui/gui/icons/lucide_glyphs.zig from ui/gui/icons/lucide.ttf")
        .dependOn(&icon_glyphs.step);

    for ([_][]const u8{
        "gui_pacing_probe",
        "gui_scroll_probe",
        "gui_idle",
        "icon_glyphs",
    }) |tool_name| {
        const mod = tool_module(b, tool_name, host_safe_root);
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{
            .root_module = mod,
            .filters = test_filters,
        })).step);
        check.dependOn(&b.addTest(.{ .root_module = mod }).step);
        check.dependOn(&b.addExecutable(.{ .name = tool_name, .root_module = mod }).step);
    }

    // Elements benchmark
    const elements_bench_options = b.addOptions();
    elements_bench_options.addOption(bool, "has_gui", true);
    const elements_bench_mod = b.createModule(.{
        .root_source_file = b.path("tools/elements_bench.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "ymui", .module = ymui },
            .{ .name = "gui", .module = gui },
        },
    });
    elements_bench_mod.addOptions("bench_options", elements_bench_options);
    const elements_bench = b.addExecutable(.{
        .name = "elements-bench",
        .root_module = elements_bench_mod,
    });
    const elements_bench_run = b.addRunArtifact(elements_bench);
    elements_bench_run.addPassthruArgs();
    b.step("bench_elements", "Run the element API bench (FRAMES and ROWS after --)")
        .dependOn(&elements_bench_run.step);

    // Cross-compile type check for Windows
    const check_windows = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build",
        "check",
        "-Dtarget=x86_64-windows",
    });
    check_windows.setCwd(b.path("."));
    check_windows.has_side_effects = true;
    b.step("check_windows", "Type check ymir-gui for Windows").dependOn(&check_windows.step);
    // Restart: build ReleaseFast ymir-gui and relaunch against the running ymir-server.
    const restart_mod = b.createModule(.{
        .root_source_file = b.path("tools/gate/restart.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
        .link_libc = true,
        .imports = &.{
            .{ .name = "ymir_client", .module = ymir_host.module("ymir_client") },
        },
    });
    const restart_exe = b.addExecutable(.{ .name = "restart", .root_module = restart_mod });
    const restart_run = b.addRunArtifact(restart_exe);
    restart_run.setCwd(b.path("."));
    restart_run.has_side_effects = true;
    restart_run.addArgs(&.{ "--zig", b.graph.zig_exe });
    if (b.option([]const u8, "restart_out", "Restart: output folder (default cache/ymir-gate)")) |dir| {
        restart_run.addArgs(&.{ "--out", dir });
    }
    const restart_jobs = b.option(u16, "restart_jobs", "Restart: -jN for the build (default 2)") orelse 2;
    restart_run.addArgs(&.{ "--jobs", b.fmt("{d}", .{restart_jobs}) });
    if (b.option([]const u8, "state", "Restart: YMIR_STATE_DIR override")) |dir| {
        restart_run.addArgs(&.{ "--state", dir });
    }
    if (b.option(bool, "build_only", "Restart: build and update gui-current without relaunching") orelse false) {
        restart_run.addArg("--build-only");
    }
    if (b.option(bool, "rebuild", "Restart: force rebuild even when gui-release-SHA exists") orelse false) {
        restart_run.addArg("--rebuild");
    }
    restart_run.addPassthruArgs();
    b.step("restart", "Build ReleaseFast ymir-gui and relaunch against the running server (REV after --)")
        .dependOn(&restart_run.step);
    const restart_tests = b.addTest(.{ .root_module = restart_mod, .filters = test_filters });
    test_step.dependOn(&b.addRunArtifact(restart_tests).step);
    check.dependOn(&b.addTest(.{ .root_module = restart_mod }).step);
    check.dependOn(&b.addExecutable(.{ .name = "check-restart", .root_module = restart_mod }).step);

    // Release: standalone ymir-gui zip (requires ymir installed).
    const release_mod = b.createModule(.{
        .root_source_file = b.path("tools/release/main.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
        .imports = &.{
            .{ .name = "zip_pack", .module = ymir_host.module("zip_pack") },
            .{ .name = "Version", .module = ymir_host.module("ymir_version") },
        },
    });
    const release_exe = b.addExecutable(.{ .name = "release", .root_module = release_mod });
    const release_tests = b.addTest(.{ .root_module = release_mod, .filters = test_filters });
    test_step.dependOn(&b.addRunArtifact(release_tests).step);
    check.dependOn(&b.addTest(.{ .root_module = release_mod }).step);
    check.dependOn(&b.addExecutable(.{ .name = "check-release", .root_module = release_mod }).step);
    const release_channel = b.option([]const u8, "release_channel", "Release: channel (stable or nightly)");
    const release_out = b.option([]const u8, "release_out", "Release: output folder (default zig-out/release)");
    const release_jobs = b.option(u16, "release_jobs", "Release: -jN for the nested zig build");
    const release_debug = b.option(bool, "release_debug", "Release: build Debug (check only)") orelse false;
    const target_system = b.fmt("{t}-{t}", .{ target.result.os.tag, target.result.cpu.arch });
    const ReleaseKind = enum { release, release_dry };
    for ([_]struct { ReleaseKind, []const u8 }{
        .{ .release, "Build standalone ymir-gui release folder and zip" },
        .{ .release_dry, "Print ymir-gui release plan and check its inputs" },
    }) |entry| {
        const kind, const desc = entry;
        const rel_run = b.addRunArtifact(release_exe);
        rel_run.setCwd(b.path("."));
        rel_run.has_side_effects = true;
        rel_run.addArgs(&.{ "--zig", b.graph.zig_exe, "--target", target_system });
        if (kind == .release_dry) rel_run.addArg("--dry");
        if (!std.mem.eql(u8, version, "dev")) rel_run.addArgs(&.{ "--version", version });
        if (release_channel) |ch| rel_run.addArgs(&.{ "--channel", ch });
        if (release_debug) rel_run.addArg("--debug");
        if (release_out) |dir| rel_run.addArgs(&.{ "--out", dir });
        if (release_jobs) |j| rel_run.addArgs(&.{ "--jobs", b.fmt("{d}", .{j}) });
        b.step(@tagName(kind), desc).dependOn(&rel_run.step);
    }

    // Steps requiring native or Windows SDL link
    const gui_step = b.step("gui", "Build and install ymir-gui");
    const run_step = b.step("run_gui", "Run ymir-gui (arguments after --)");
    const headless_step = b.step("headless", "Run headless GUI scripts (SCRIPT... after --)");
    const cache_step = b.step("gui_cache_test", "Compare cached and full SDL frames");

    if (!target.query.isNative()) {
        const fail = b.addFail(
            "ymir-gui builds for native or Windows only; use `zig build check` for type checks",
        );
        run_step.dependOn(&fail.step);
        headless_step.dependOn(&fail.step);
        cache_step.dependOn(&fail.step);
        if (target.result.os.tag != .windows) {
            gui_step.dependOn(&fail.step);
            return;
        }
        const sdl_windows = b.lazyDependency("sdl", .{
            .target = target,
            .optimize = optimize,
        }) orelse return;
        _ = install_gui(b, gui_step, .{
            .main_options = main_options,
            .strip = strip,
            .sdl = sdl_windows,
        }, sdl_host, stb);
        b.getInstallStep().dependOn(gui_step);
        return;
    }

    // Native SDL-linked tests, probes, and profile_routes
    const profile_mod = b.createModule(.{
        .root_source_file = b.path("tools/profile_routes.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{
            .{ .name = "gui", .module = gui },
            .{ .name = "ymui", .module = ymui },
            .{ .name = "ymir_app", .module = app },
            .{ .name = "ymir_client", .module = client },
            .{ .name = "ymir_server", .module = server },
        },
    });
    profile_mod.linkLibrary(sdl_host.artifact("SDL3"));
    const profile = b.addExecutable(.{ .name = "profile-routes", .root_module = profile_mod });
    check.dependOn(&b.addExecutable(.{
        .name = "check-profile-routes",
        .root_module = profile.root_module,
    }).step);
    const profile_run = b.addRunArtifact(profile);
    profile_run.has_side_effects = true;
    profile_run.addPassthruArgs();
    b.step("profile_routes", "Trace the private GUI and runner fixture")
        .dependOn(&profile_run.step);

    var cache_options = main_options;
    cache_options.root_source_file = b.path("ui/gui/cache_oracle.zig");
    const cache_module = b.createModule(cache_options);
    cache_module.linkLibrary(sdl_host.artifact("SDL3"));
    cache_step.dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = cache_module,
        .filters = test_filters,
    })).step);

    var tab_options = main_options;
    tab_options.root_source_file = b.path("ui/gui/tab_paint_test.zig");
    const tab_module = b.createModule(tab_options);
    tab_module.linkLibrary(sdl_host.artifact("SDL3"));
    const tab_run = b.addRunArtifact(b.addTest(.{
        .root_module = tab_module,
        .filters = test_filters,
    }));
    b.step("tab_paint_test", "Check tab interactions and paint on the offscreen GUI")
        .dependOn(&tab_run.step);
    test_step.dependOn(&tab_run.step);

    var probe_options = main_options;
    probe_options.root_source_file = b.path("ui/gui/window_scroll_probe.zig");
    const probe_module = b.createModule(probe_options);
    probe_module.linkLibrary(sdl_host.artifact("SDL3"));
    const probe = b.addExecutable(.{ .name = "gui-scroll-probe", .root_module = probe_module });
    const probe_run = b.addRunArtifact(b.addExecutable(.{
        .name = "gui_scroll_probe",
        .root_module = tool_module(b, "gui_scroll_probe", host_safe_root),
    }));
    probe_run.addArtifactArg(probe);
    probe_run.has_side_effects = true;
    const probe_step = b.step(
        "gui_scroll_probe",
        "Install and run the native window scroll probe (macOS, YMIR_SCRATCH set)",
    );
    probe_step.dependOn(&b.addInstallArtifact(probe, .{}).step);
    probe_step.dependOn(&probe_run.step);

    var pacing_options = main_options;
    pacing_options.root_source_file = b.path("ui/gui/window_pacing_probe.zig");
    const pacing_module = b.createModule(pacing_options);
    pacing_module.linkLibrary(sdl_host.artifact("SDL3"));
    const pacing = b.addExecutable(.{ .name = "gui-pacing-probe", .root_module = pacing_module });
    const pacing_run = b.addRunArtifact(b.addExecutable(.{
        .name = "gui_pacing_probe",
        .root_module = tool_module(b, "gui_pacing_probe", host_safe_root),
    }));
    pacing_run.addArtifactArg(pacing);
    pacing_run.has_side_effects = true;
    const pacing_step = b.step(
        "gui_pacing_probe",
        "Install and run the native frame pacing probe (YMIR_SCRATCH set)",
    );
    pacing_step.dependOn(&b.addInstallArtifact(pacing, .{}).step);
    pacing_step.dependOn(&pacing_run.step);

    var bench_paint_options = main_options;
    bench_paint_options.root_source_file = b.path("ui/gui/paint_bench.zig");
    const bench_paint_module = b.createModule(bench_paint_options);
    bench_paint_module.linkLibrary(sdl_host.artifact("SDL3"));
    const bench_paint = b.addExecutable(.{ .name = "bench-paint", .root_module = bench_paint_module });
    check.dependOn(&bench_paint.step);
    const bench_paint_run = b.addRunArtifact(bench_paint);
    bench_paint_run.addPassthruArgs();
    bench_paint_run.has_side_effects = true;
    b.step("bench_paint", "Replay frames in full and cached paint (FRAMES and window after --)")
        .dependOn(&bench_paint_run.step);

    var bench_memory_options = main_options;
    bench_memory_options.root_source_file = b.path("ui/gui/memory_bench.zig");
    const bench_memory_module = b.createModule(bench_memory_options);
    bench_memory_module.linkLibrary(sdl_host.artifact("SDL3"));
    const bench_memory = b.addExecutable(.{
        .name = "bench-memory",
        .root_module = bench_memory_module,
    });
    check.dependOn(&bench_memory.step);
    const bench_memory_run = b.addRunArtifact(bench_memory);
    bench_memory_run.has_side_effects = true;
    b.step("bench_memory", "Report resident and live bytes across a large-to-small session switch")
        .dependOn(&bench_memory_run.step);

    var bench_redraw_options = main_options;
    bench_redraw_options.root_source_file = b.path("ui/gui/redraw_bench.zig");
    const bench_redraw_module = b.createModule(bench_redraw_options);
    bench_redraw_module.linkLibrary(sdl_host.artifact("SDL3"));
    const bench_redraw = b.addExecutable(.{
        .name = "bench-redraw",
        .root_module = bench_redraw_module,
    });
    check.dependOn(&bench_redraw.step);
    const bench_redraw_run = b.addRunArtifact(bench_redraw);
    bench_redraw_run.addPassthruArgs();
    bench_redraw_run.has_side_effects = true;
    b.step("bench_redraw", "Play host bursts and pointer sweeps in the frame loop (EVENTS MOTIONS)")
        .dependOn(&bench_redraw_run.step);

    var bench_block_options = main_options;
    bench_block_options.root_source_file = b.path("ui/gui/block_bench.zig");
    const bench_block_module = b.createModule(bench_block_options);
    bench_block_module.linkLibrary(sdl_host.artifact("SDL3"));
    const bench_block = b.addExecutable(.{
        .name = "bench-block",
        .root_module = bench_block_module,
    });
    check.dependOn(&bench_block.step);
    const bench_block_run = b.addRunArtifact(bench_block);
    bench_block_run.has_side_effects = true;
    b.step("bench_block", "Report the longest UI-thread frame of a session open, images, Storage")
        .dependOn(&bench_block_run.step);

    const exe = install_gui(b, gui_step, .{
        .main_options = main_options,
        .strip = strip,
        .sdl = sdl_host,
    }, sdl_host, stb);
    b.getInstallStep().dependOn(gui_step);

    const idle = b.addRunArtifact(b.addExecutable(.{
        .name = "gui_idle",
        .root_module = tool_module(b, "gui_idle", host_safe_root),
    }));
    idle.addArtifactArg(server_exe);
    idle.addArtifactArg(exe);
    idle.addPassthruArgs();
    idle.has_side_effects = true;
    b.step("gui_idle", "Run the idle and resize check of the app window (macOS)")
        .dependOn(&idle.step);

    // Install ymir-server beside ymir-gui for local run_gui and headless runs.
    const install_server = b.addInstallArtifact(server_exe, .{});

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    run.step.dependOn(gui_step);
    run.step.dependOn(&install_server.step);
    run_step.dependOn(&run.step);

    const headless_exe = b.addExecutable(.{
        .name = "headless_check",
        .root_module = headless_check_mod,
    });
    const headless = b.addRunArtifact(headless_exe);
    for ([_][]const u8{ "YMIR_HEADLESS_ROOT", "YMIR_HEADLESS_REAL", "YMIR_SCRATCH" }) |key| {
        if (b.graph.environ_map.get(key)) |value| headless.setEnvironmentVariable(key, value);
    }
    headless.stdio = .inherit;
    headless.setCwd(b.path("."));
    headless.addFileArg(.{ .relative = .{ .base = .install_bin, .sub_path = exe.out_filename } });
    const headless_mode: []const u8 = switch (optimize) {
        .Debug => "debug",
        .ReleaseSafe => "safe",
        .ReleaseFast => "fast",
        .ReleaseSmall => "small",
    };
    headless.addArgs(&.{ "--mode", headless_mode });
    const headless_jobs = b.option(u32, "headless_jobs", "Headless: scripts at a time (default 4)");
    if (headless_jobs) |n| headless.addArgs(&.{ "--jobs", b.fmt("{d}", .{n}) });
    const headless_times = b.option([]const u8, "headless_times", "Headless: write times to file");
    if (headless_times) |path| headless.addArgs(&.{ "--times", path });
    headless.addPassthruArgs();
    headless.step.dependOn(gui_step);
    headless.step.dependOn(&install_server.step);
    headless.has_side_effects = true;
    headless_step.dependOn(&headless.step);
}

const GuiInstall = struct {
    main_options: std.Build.Module.CreateOptions,
    strip: ?bool,
    sdl: *std.Build.Dependency,
};

const GUI_WINDOWS_STACK_BYTES = 64 << 20;

fn install_gui(
    b: *std.Build,
    gui_step: *std.Build.Step,
    gui_install: GuiInstall,
    sdl_host: *std.Build.Dependency,
    stb: *std.Build.Dependency,
) *std.Build.Step.Compile {
    var main_options = gui_install.main_options;
    main_options.strip = gui_install.strip;
    const main = b.createModule(main_options);
    main.linkLibrary(gui_install.sdl.artifact("SDL3"));
    const exe = b.addExecutable(.{ .name = "ymir-gui", .root_module = main });
    if (exe.rootModuleTarget().os.tag == .windows) exe.stack_size = GUI_WINDOWS_STACK_BYTES;
    gui_step.dependOn(&b.addInstallArtifact(exe, .{}).step);

    const licences = [_]struct { std.Build.LazyPath, []const u8 }{
        .{ sdl_host.path("LICENSE.txt"), "SDL-LICENSE.txt" },
        .{ stb.path("LICENSE"), "stb-LICENSE.txt" },
        .{ b.path("ui/gui/sherpa/LICENSE"), "sherpa-onnx-LICENSE.txt" },
        .{ b.path("ui/gui/icons/LICENSE"), "lucide-LICENSE.txt" },
        .{ b.path("ui/gui/icons/LICENSE-jetbrains-icons"), "JetBrains-icons-LICENSE.txt" },
        .{ b.path("ui/gui/icons/LICENSE-octicons"), "octicons-LICENSE.txt" },
        .{ b.path("ui/gui/fonts/SourceSans3-LICENSE.md"), "SourceSans3-LICENSE.md" },
        .{ b.path("ui/gui/fonts/SourceCodePro-LICENSE.md"), "SourceCodePro-LICENSE.md" },
    };
    for (licences) |licence| {
        const path, const name = licence;
        const installed = b.fmt("share/licenses/ymir-gui/{s}", .{name});
        gui_step.dependOn(&b.addInstallFile(path, installed).step);
    }
    for (THEME_LICENSES) |name| {
        const installed = b.fmt("share/licenses/ymir-gui/{s}", .{name});
        const licence = b.addInstallFile(b.path(b.fmt("licenses/{s}", .{name})), installed);
        gui_step.dependOn(&licence.step);
    }
    return exe;
}

fn settings_store(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    state_db: *std.Build.Module,
    state_paths: *std.Build.Module,
    ymui: *std.Build.Module,
    app: *std.Build.Module,
) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path("ui/gui/state_store.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "state_db", .module = state_db },
            .{ .name = "state_paths", .module = state_paths },
            .{ .name = "ymui", .module = ymui },
            .{ .name = "ymir_app", .module = app },
        },
    });
}

const StbPng = struct {
    module: *std.Build.Module,
    library: *std.Build.Step.Compile,
};

fn link_stb_png(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) StbPng {
    const header = b.addTranslateC(.{
        .root_source_file = b.path("ui/app/stb_png.h"),
        .target = target,
        .optimize = optimize,
    });
    header.addIncludePath(b.path("ui/app/vendor/stb"));
    const library = c_library(b, target, "stb_png");
    library.root_module.addIncludePath(b.path("ui/app/vendor/stb"));
    library.root_module.addCSourceFile(.{
        .file = b.path("ui/app/stb_png.c"),
        .flags = &.{"-std=c11"},
    });
    return .{ .module = header.createModule(), .library = library };
}

fn io_threaded_module(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    const patch = b.addExecutable(.{
        .name = "threaded-patch",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/threaded_patch.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const run = b.addRunArtifact(patch);
    run.addArg(b.graph.zig_exe);
    const threaded = b.createModule(.{
        .root_source_file = run.addOutputFileArg("Threaded.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    return b.createModule(.{
        .root_source_file = b.path("shared/io_threaded.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "threaded_windows", .module = threaded }},
    });
}

fn fonts_module(
    b: *std.Build,
    sans: *std.Build.Dependency,
    mono: *std.Build.Dependency,
) *std.Build.Module {
    const files = b.addWriteFiles();
    _ = files.addCopyFile(sans.path("TTF/SourceSans3-Regular.ttf"), "sans.ttf");
    _ = files.addCopyFile(sans.path("TTF/SourceSans3-Semibold.ttf"), "sans_bold.ttf");
    _ = files.addCopyFile(mono.path("SourceCodePro-Regular.ttf"), "mono.ttf");
    const root = files.add("fonts.zig",
        \\//! The bundled fonts (SIL Open Font License 1.1): Source Sans 3 and Source Code Pro.
        \\pub const sans = @embedFile("sans.ttf");
        \\pub const sans_bold = @embedFile("sans_bold.ttf");
        \\pub const mono = @embedFile("mono.ttf");
        \\
    );
    return b.createModule(.{ .root_source_file = root });
}

fn link_clay(b: *std.Build, module: *std.Build.Module, target: std.Build.ResolvedTarget) void {
    const source = b.dependency("clay", .{});
    const library = c_library(b, target, "clay");
    library.root_module.addIncludePath(source.path("."));
    library.root_module.addCSourceFile(.{
        .file = b.path("ui/ymui/clay.c"),
        .flags = &.{"-std=c11"},
    });
    module.linkLibrary(library);
    const licence = b.addInstallFile(source.path("LICENSE.md"), "share/licenses/clay/LICENSE.md");
    b.getInstallStep().dependOn(&licence.step);
}

fn c_library(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    name: []const u8,
) *std.Build.Step.Compile {
    return b.addLibrary(.{
        .name = name,
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = .ReleaseFast,
            .link_libc = true,
        }),
    });
}

fn tool_module(
    b: *std.Build,
    name: []const u8,
    safe_root: *std.Build.Module,
) *std.Build.Module {
    const module = b.createModule(.{
        .root_source_file = b.path(b.fmt("tools/{s}.zig", .{name})),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    if (std.mem.eql(u8, name, "gui_idle")) {
        module.addImport("safe_root", safe_root);
        module.link_libc = true;
    }
    if (std.mem.eql(u8, name, "gui_scroll_probe") and b.graph.host.result.os.tag == .macos) {
        module.linkFramework("ApplicationServices", .{});
    }
    return module;
}

const THEME_LICENSES = [_][]const u8{
    "catppuccin-palette-LICENSE",
    "rose-pine-neovim-LICENSE",
    "nord-LICENSE",
    "dracula-visual-studio-code-LICENSE",
    "kanagawa-nvim-LICENSE",
    "everforest-LICENSE",
    "onedark-vim-LICENSE",
    "solarized-LICENSE",
    "github-nvim-theme-LICENSE",
    "tokyonight-nvim-LICENSE",
    "gruvbox-LICENSE",
    "alduin-LICENSE",
    "asciinema-LICENSE",
    "aurora-LICENSE",
    "ayu-LICENSE",
    "fahrenheit-LICENSE",
    "flexoki-LICENSE",
    "harper-LICENSE",
    "hybrid-LICENSE",
    "jellybeans-LICENSE",
    "macos-classic-LICENSE",
    "mellifluous-LICENSE",
    "molokai-LICENSE",
    "spaceduck-LICENSE",
    "twilight-LICENSE",
};
