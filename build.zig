const std = @import("std");
const impact = @import("tools/test_impact.zig");
const Version = @import("shared/Version.zig");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // Debug is the default because it compiles fastest. Use -Doptimize=ReleaseFast for
    // benchmarks and profiling only.
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Strip debug information from the binaries");
    const base = b.option([]const u8, "base", "test_impact: compare BASE...HEAD (e.g. main)");
    const selected = if (base) |ref| impact.changed_roots(b, ref) else impact.Roots.empty;
    const gui_option = b.option(bool, "gui", "Build ymir with SDL3 and its fonts");
    const gui_enabled = (gui_option orelse false) or selected.contains(.gui);
    const build_id = b.option([]const u8, "build_id", "Build id that the server reports") orelse
        "dev";
    // Without -Dversion a build is a local build, `dev`: the same commit gives the same binary,
    // with no date or git call in the build, and `update --check` says that it has no version.
    // `zig build release` passes the calendar version (lesson 150).
    const version = b.option([]const u8, "version", "Product version " ++
        "YEAR.MONTH.DAY.wW.dD.LN-CHANNEL (default dev: a local build)") orelse Version.DEV;
    _ = Version.parse_build(version) catch |err| {
        std.process.fatal("-Dversion={s}: {t} (shared/Version.zig)", .{ version, err });
    };
    const release_repo = b.option([]const u8, "release_repo", "GitHub repository (OWNER/REPO) " ++
        "for update --check (zig build release default: vallahor/ymir)") orelse "";
    const test_filters = b.option([]const []const u8, "filter", "Run only tests whose name " ++
        "contains this text (repeatable)") orelse &.{};

    const options = b.addOptions();
    options.addOption([]const u8, "build_id", build_id);
    options.addOption([]const u8, "version", version);
    options.addOption([]const u8, "release_repo", release_repo);
    // The zig that runs this build: the grammar compile test runs it (a zig found on PATH can be a
    // version manager's shim that needs more than PATH).
    options.addOption([]const u8, "zig_exe", b.graph.zig_exe);
    // The test fixtures go in their own options set that only the test module imports, so
    // `zig build` and `check` do not build them. The exe and check module get the same names
    // with empty paths, so the test code type checks.
    const fixture_options = b.addOptions();
    const timing_help = "Print memory fixture timings";
    const memory_timing = b.option(bool, "memory_timing", timing_help) orelse false;
    options.addOption(bool, "memory_timing", memory_timing);
    const no_fixture_options = b.addOptions();
    for (FIXTURE_NAMES) |name| no_fixture_options.addOption([]const u8, name, "");
    // The fake language server the lsp client tests start (server/src/lsp/lsp_test.zig).
    const fake_lsp = b.addExecutable(.{
        .name = "fake-lsp",
        .root_module = b.createModule(.{
            .root_source_file = b.path("server/tests/lsp/fake_server.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    fixture_options.addOptionPath("fake_lsp", fake_lsp.getEmittedBin());
    // The fake stdio MCP server the MCP server tests start (server/src/mcp/servers.zig).
    const fake_mcp = b.addExecutable(.{
        .name = "fake-mcp",
        .root_module = b.createModule(.{
            .root_source_file = b.path("server/tests/mcp/fake_server.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    fixture_options.addOptionPath("fake_mcp", fake_mcp.getEmittedBin());
    // The fake `claude` the Claude Code backend tests start (server/src/runner/claude_test.zig).
    const fake_claude = b.addExecutable(.{
        .name = "fake-claude",
        .root_module = b.createModule(.{
            .root_source_file = b.path("server/tests/claude/fake_claude.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    fixture_options.addOptionPath("fake_claude", fake_claude.getEmittedBin());
    // The fake `rg` that hangs, for the search stop tests (server/src/search/backends.zig).
    const fake_rg = b.addExecutable(.{
        .name = "fake-rg",
        .root_module = b.createModule(.{
            .root_source_file = b.path("server/tests/search/fake_rg.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    fixture_options.addOptionPath("fake_rg", fake_rg.getEmittedBin());
    // The fake backend child for the L1 agent backend tests (server/src/backend/child.zig).
    const fake_backend = b.addExecutable(.{
        .name = "fake-backend",
        .root_module = b.createModule(.{
            .root_source_file = b.path("server/tests/backend/fake_backend.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    fixture_options.addOptionPath("fake_backend", fake_backend.getEmittedBin());

    // The native plugin ABI: the server reads the header's own translation.
    const plugin_header = b.addTranslateC(.{
        .root_source_file = b.path("sdk/plugin/ymir_plugin.h"),
        .target = target,
        .optimize = optimize,
    }).createModule();
    // The executables and tests share the server sources, imports and C libraries.
    var server_options: std.Build.Module.CreateOptions = .{
        .root_source_file = b.path("server/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    };
    const server = b.addModule("ymir_server", server_options);
    const server_test = b.createModule(server_options);
    server_options.optimize = .ReleaseSafe;
    const conformance_server = b.createModule(server_options);
    const native_subscription = b.createModule(.{
        .root_source_file = b.path("shared/native_subscription.zig"),
        .target = target,
        .optimize = optimize,
    });
    const modules = [_]*std.Build.Module{ server, server_test, conformance_server };
    for (modules) |module| {
        if (target.result.os.tag == .macos) {
            module.linkFramework("IOKit", .{});
            module.linkFramework("CoreFoundation", .{});
        }
        module.addImport("native_subscription", native_subscription);
        module.addOptions("build_options", options);
        // The settings doc test compares docs/configuration.md with the settings table.
        module.addAnonymousImport(
            "configuration_doc",
            .{ .root_source_file = b.path("docs/configuration.md") },
        );
        // server_info.wire is the fnv64a hash of the wire schema text.
        module.addAnonymousImport(
            "wire_schema",
            .{ .root_source_file = b.path("docs/api/schema-v1.json") },
        );
        // The Lua custom-wire example, loaded unchanged by the plugin tests.
        module.addAnonymousImport(
            "custom_wire_lua",
            .{ .root_source_file = b.path("examples/plugins/custom_wire_lua/plugin.lua") },
        );
        module.addAnonymousImport(
            "custom_wire_lua_manifest",
            .{ .root_source_file = b.path("examples/plugins/custom_wire_lua/plugin.json") },
        );
        module.addImport("ymir_plugin_h", plugin_header);
    }
    const pty = b.addModule("pty", .{
        .root_source_file = b.path("shared/pty.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    if (target.result.os.tag != .windows) {
        const ghostty = b.dependency("ghostty", .{
            .target = target,
            .optimize = optimize,
            .simd = false,
        });
        pty.addImport("ghostty-vt", ghostty.module("ghostty-vt"));
    }
    for (modules) |module| module.addImport("pty", pty);
    // The product version scheme: one parser for build.zig, the server and the clients.
    const version_module = b.addModule("ymir_version", .{
        .root_source_file = b.path("shared/Version.zig"),
        .target = target,
        .optimize = optimize,
    });
    for (modules) |module| module.addImport("ymir_version", version_module);
    server.addOptions("test_options", no_fixture_options);
    server_test.addOptions("test_options", fixture_options);
    conformance_server.addOptions("test_options", no_fixture_options);
    const state_paths = b.addModule("state_paths", .{
        .root_source_file = b.path("shared/state_paths.zig"),
        .target = target,
        .optimize = optimize,
    });
    const safe_root = b.addModule("safe_root", .{
        .root_source_file = b.path("shared/safe_root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "state_paths", .module = state_paths }},
    });
    for (modules) |module| {
        module.addImport("state_paths", state_paths);
        module.addImport("safe_root", safe_root);
    }
    const sqlite = b.addModule("sqlite", .{
        .root_source_file = b.path("shared/sqlite.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const state_db = b.addModule("state_db", .{
        .root_source_file = b.path("shared/store.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "sqlite", .module = sqlite }},
    });
    for (modules) |module| module.addImport("state_db", state_db);
    link_sqlite(b, &.{sqlite}, target);
    for (modules) |module| module.addImport("sqlite", sqlite);
    link_tree_sitter(b, &modules, target);
    const stb_png = link_stb_png(b, &modules, target, optimize);
    // The native plugin examples the plugin tests load: the custom wire in Zig and a tool in C.
    const custom_wire_native = b.addLibrary(.{
        .name = "custom_wire_native",
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/plugins/custom_wire_native/plugin.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "ymir_plugin_h", .module = plugin_header }},
        }),
    });
    fixture_options.addOptionPath("custom_wire_native", custom_wire_native.getEmittedBin());
    const provider_fixture = b.addLibrary(.{
        .name = "provider_fixture",
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = b.path("server/tests/provider_fixture.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "ymir_plugin_h", .module = plugin_header }},
        }),
    });
    fixture_options.addOptionPath("provider_fixture", provider_fixture.getEmittedBin());
    const plugin_marker_fixture = b.addLibrary(.{
        .name = "plugin_marker_fixture",
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = b.path("server/tests/plugin_marker_fixture.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "ymir_plugin_h", .module = plugin_header }},
        }),
    });
    fixture_options.addOptionPath(
        "plugin_marker_fixture",
        plugin_marker_fixture.getEmittedBin(),
    );
    const hello_c = b.addLibrary(.{
        .name = "hello_c",
        .linkage = .dynamic,
        .root_module = b.createModule(
            .{ .target = target, .optimize = optimize, .link_libc = true },
        ),
    });
    hello_c.root_module.addIncludePath(b.path("sdk/plugin"));
    hello_c.root_module.addCSourceFile(
        .{ .file = b.path("examples/plugins/hello_c/plugin.c"), .flags = &.{"-std=c11"} },
    );
    fixture_options.addOptionPath("hello_c", hello_c.getEmittedBin());
    // A library with fff's functions whose index never opens (server/src/search/fff.zig).
    const fake_fff = b.addLibrary(.{
        .name = "fake_fff",
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = b.path("server/tests/fff/fake_fff.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    fixture_options.addOptionPath("fake_fff", fake_fff.getEmittedBin());

    const exe = b.addExecutable(.{
        .name = "ymir-server",
        .root_module = b.createModule(.{
            .root_source_file = b.path("server/src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .imports = &.{.{ .name = "ymir_server", .module = server }},
        }),
    });
    b.installArtifact(exe);
    const fff_install = fff_library(b, target.result);
    if (fff_install) |step| b.getInstallStep().dependOn(step);
    fixture_options.addOptionPath("runner_exe", exe.getEmittedBin());
    no_fixture_options.addOption([]const u8, "runner_exe", "");

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run ymir-server").dependOn(&run_cmd.step);

    const server_tests = b.addTest(.{ .root_module = server_test, .filters = test_filters });
    const test_step = b.step("test", "Run the tests");
    // TV2 can pass this same binary to its shard driver without another test compile.
    b.addNamedLazyPath("server_tests", server_tests.getEmittedBin());
    const shards = b.addRunArtifact(tool_exe(b, "test_shards"));
    shards.setCwd(b.path("."));
    shards.has_side_effects = true;
    shards.addFileArg(b.named_lazy_paths.get("server_tests").?);
    const count = b.option(u8, "shards", "Server test concurrency (1 or 2)") orelse 1;
    shards.addArg(b.fmt("{d}", .{count}));
    const seed = b.option(u32, "shard_seed", "Server test seed (default 0)") orelse 0;
    shards.addArg(b.fmt("--seed=0x{x}", .{seed}));
    b.step("test_shards", "Run one server binary in isolated shards").dependOn(&shards.step);
    test_step.dependOn(&b.addRunArtifact(server_tests).step);
    const safe_root_tests = b.addTest(.{ .root_module = safe_root, .filters = test_filters });
    test_step.dependOn(&b.addRunArtifact(safe_root_tests).step);
    const pty_tests = b.addTest(.{ .root_module = pty, .filters = test_filters });
    test_step.dependOn(&b.addRunArtifact(pty_tests).step);

    // The pattern step-limit case takes over four billion steps. Optimize this server
    // so the case can reach the limit before the timeout, with safety checks still on.
    const conformance_exe = b.addExecutable(.{
        .name = "ymir-server",
        .root_module = b.createModule(.{
            .root_source_file = b.path("server/src/main.zig"),
            .target = target,
            .optimize = .ReleaseSafe,
            .imports = &.{.{ .name = "ymir_server", .module = conformance_server }},
        }),
    });
    const conformance = gate_run(b, "conformance");
    conformance.addArtifactArg(conformance_exe);
    conformance.addPassthruArgs();
    b.step(
        "conformance",
        "Run the script corpus (NAME... after -- limits it)",
    ).dependOn(&conformance.step);
    // The gate compiles this server in its test step, in the build slot that the long server
    // test run leaves free; its conformance step then only runs the corpus.
    b.step("conformance_server", "Compile the server that conformance runs")
        .dependOn(&conformance_exe.step);
    const doc_check = gate_run(b, "doc_check");
    doc_check.addArtifactArg(exe);
    // The doc check builds the C plugin example of docs/plugins.md with this zig and runs the
    // plugin check program on it.
    doc_check.addArg(b.graph.zig_exe);
    doc_check.addArtifactArg(tool_exe(b, "plugin_check"));
    b.step("doc_check", "Check the public docs").dependOn(&doc_check.step);
    const prim_run = gate_run(b, "primitives");
    prim_run.addPassthruArgs();
    b.step("primitives_classify", "Validate or classify paths via docs/architecture/primitives.zon")
        .dependOn(&prim_run.step);
    // `zig build plugin_check -- DIR [--call OPERATION ...]`: the plugin check on a package.
    const plugin_check = b.addRunArtifact(tool_exe(b, "plugin_check"));
    plugin_check.addArtifactArg(exe);
    plugin_check.addPassthruArgs();
    plugin_check.has_side_effects = true;
    b.step("plugin_check", "Check a plugin package (DIR and its options after --)")
        .dependOn(&plugin_check.step);
    // `zig build icon_glyphs`: add custom and Geist geometric glyphs to the icon font, in place.
    const icon_glyphs = b.addRunArtifact(tool_exe(b, "icon_glyphs"));
    icon_glyphs.setCwd(b.path("."));
    icon_glyphs.addArg("ui/gui/icons/lucide.ttf");
    icon_glyphs.has_side_effects = true;
    b.step("icon_glyphs", "Add custom and Geist role glyphs to ui/gui/icons/lucide.ttf")
        .dependOn(&icon_glyphs.step);
    // `zig build p0_driver -Doptimize=ReleaseFast`: the P1 process driver on this build's
    // server, which also runs the fake provider (docs/metrics/p0.md).
    const p0_driver = b.addRunArtifact(tool_exe(b, "p0_driver"));
    p0_driver.addArtifactArg(exe);
    p0_driver.addArtifactArg(exe);
    p0_driver.has_side_effects = true;
    b.step("p0_driver", "Run the P1 process driver on this build's server")
        .dependOn(&p0_driver.step);
    // `zig build bench_arm -- APP_TREE DIR | --clean DIR`: the Zig server arm of the bench
    // runner. The tool builds the ReleaseFast server itself, with the app's build id.
    const bench_arm = b.addRunArtifact(tool_exe(b, "bench_arm"));
    bench_arm.setCwd(b.path("."));
    bench_arm.setEnvironmentVariable("ZIG", b.graph.zig_exe);
    bench_arm.addPassthruArgs();
    bench_arm.has_side_effects = true;
    b.step("bench_arm", "Make a bench arm dir (APP_TREE DIR, or --clean DIR, after --)")
        .dependOn(&bench_arm.step);
    // `zig build codemode_bench -Doptimize=ReleaseFast -- BASE_BIN [REPS]`: the codemode chunks
    // on this build's server and on the BASE_BIN evaluator, timed per process.
    const codemode_bench = b.addRunArtifact(tool_exe(b, "codemode_bench"));
    codemode_bench.setCwd(b.path("."));
    codemode_bench.addArtifactArg(exe);
    codemode_bench.addPassthruArgs();
    codemode_bench.has_side_effects = true;
    b.step("codemode_bench", "Time the codemode chunks against BASE_BIN (BASE_BIN [REPS] after --)")
        .dependOn(&codemode_bench.step);
    // `zig build hostlink_probe -- BIN [CASE...]`: real turns of BIN's native agent through its
    // session host, with a fake provider and a private root under /tmp.
    const hostlink_probe = b.addRunArtifact(tool_exe(b, "hostlink_probe"));
    hostlink_probe.setCwd(b.path("."));
    hostlink_probe.addPassthruArgs();
    hostlink_probe.has_side_effects = true;
    b.step("hostlink_probe", "Drive BIN's session host with a fake provider (BIN [CASE...])")
        .dependOn(&hostlink_probe.step);
    // `zig build backend_conformance -- [--claude-only|--agy-only] [--keep-tmp]`: the opt-in
    // live probe of the installed Claude Code and agy backends (tool surface, overhead, times).
    const backend_conformance = b.addRunArtifact(tool_exe(b, "backend_conformance"));
    backend_conformance.setCwd(b.path("."));
    backend_conformance.addPassthruArgs();
    backend_conformance.has_side_effects = true;
    b.step("backend_conformance", "Live probe of the installed Claude Code and agy backends")
        .dependOn(&backend_conformance.step);
    // `zig build disk [-- --dir PATH --cache PATH]`: check the free-space floor and local
    // .zig-cache cap (docs/gate.md, tools/gate/disk.zig).
    const disk_check = gate_run(b, "disk");
    disk_check.addPassthruArgs();
    b.step("disk", "Check free disk space and local .zig-cache size")
        .dependOn(&disk_check.step);
    // `zig build gate -- REV`: the gate of REV in a shared clone with its own HOME and
    // TMPDIR, one log per step and a summary (docs/gate.md, tools/gate/gate.zig).
    const gate = gate_run(b, "gate");
    gate.addArgs(&.{ "--zig", b.graph.zig_exe });
    const gate_texts = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "gate_fff", "--fff", "Gate: the fff library (default: YMIR_FFF_LIB, else " ++
            "ymir-gate/current in the user cache folder)" },
        .{ "gate_out", "--out", "Gate: the folder of gate-SHA (default .ymir/local/runs)" },
        .{ "gate_path", "--path", "Gate: folders put first on PATH (default on macOS: " ++
            "/opt/homebrew/bin)" },
        .{ "gate_steps", "--steps", "Gate: the steps, a comma list (default: all)" },
    };
    for (gate_texts) |text| {
        const name, const flag, const description = text;
        if (b.option([]const u8, name, description)) |value| gate.addArgs(&.{ flag, value });
    }
    const gate_jobs = b.option(u16, "gate_jobs", "Gate: -jN of each build (default 2)") orelse 2;
    gate.addArgs(&.{ "--jobs", b.fmt("{d}", .{gate_jobs}) });
    const gate_case_jobs = b.option(u16, "gate_case_jobs", "Gate: the headless scripts at a " ++
        "time (default: 2 x gate_jobs)");
    if (gate_case_jobs) |n| gate.addArgs(&.{ "--case-jobs", b.fmt("{d}", .{n}) });
    const gate_tag = b.option(bool, "gate_tag", "Gate: tag REV green/SHA when every default " ++
        "step passes (local, no push)") orelse false;
    if (gate_tag) gate.addArg("--tag");
    const gate_keep = b.option(bool, "gate_keep", "Gate: keep the clone folder") orelse false;
    if (gate_keep) gate.addArg("--keep");
    gate.addPassthruArgs();
    b.step("gate", "Run the gate of a revision in a clone (REV after --)")
        .dependOn(&gate.step);
    // `zig build gate_triage -- OUT/gate-SHA`: blame-backed failure triage for a gate folder
    // (tools/gate/triage.zig).
    const gate_triage = gate_run(b, "triage");
    gate_triage.addPassthruArgs();
    const triage_desc = "Triage a failed gate folder into triage.txt and triage.json " ++
        "(DIR after --)";
    b.step("gate_triage", triage_desc).dependOn(&gate_triage.step);
    // `zig build restart [-Dbuild_only] [-Drebuild] [-Drestart_out=DIR] [-Drestart_jobs=N]
    // [-Dstate=DIR] [-- REV]` and `zig build stop [-Dstate=DIR]` (docs/gate.md,
    // tools/gate/restart.zig).
    const restart_out = b.option([]const u8, "restart_out", "Restart: the output folder " ++
        "(default: ymir-gate in the user cache folder)");
    const restart_jobs = b.option(u16, "restart_jobs", "Restart: -jN of the build (default 2)");
    const restart_state = b.option(
        []const u8,
        "state",
        "Restart/stop: override the ymir state folder",
    );
    const build_only = b.option(
        bool,
        "build_only",
        "Restart: build REV and update DIR/current without stopping or starting host/GUI",
    ) orelse false;
    const rebuild = b.option(
        bool,
        "rebuild",
        "Restart: rebuild REV even when DIR/release-SHA already exists",
    ) orelse false;

    const restart = gate_run(b, "restart");
    restart.addArgs(&.{ "--zig", b.graph.zig_exe });
    if (restart_out) |out| restart.addArgs(&.{ "--out", out });
    restart.addArgs(&.{ "--jobs", b.fmt("{d}", .{restart_jobs orelse 2}) });
    if (restart_state) |state| restart.addArgs(&.{ "--state", state });
    if (build_only) restart.addArg("--build-only");
    if (rebuild) restart.addArg("--rebuild");
    restart.addPassthruArgs();
    b.step(
        "restart",
        "Build REV (default main) if needed, update DIR/current and restart host + GUI",
    ).dependOn(&restart.step);

    const stop = gate_run(b, "restart");
    stop.addArg("--stop-only");
    if (restart_state) |state| stop.addArgs(&.{ "--state", state });
    b.step("stop", "Stop the running ymir host and connected GUI windows cleanly")
        .dependOn(&stop.step);
    // `zig build smoke`: the installed ymir-server and ymir-tui (next to each other, as ymir-tui
    // needs) in a throwaway project that is not ymir's own.
    const smoke = gate_run(b, "smoke");
    for ([_][]const u8{ "YMIR_SMOKE_ROOT", "YMIR_SCRATCH" }) |key| {
        if (b.graph.environ_map.get(key)) |value| smoke.setEnvironmentVariable(key, value);
    }
    smoke.addFileArg(.{ .relative = .{ .base = .install_bin, .sub_path = exe.out_filename } });
    smoke.step.dependOn(b.getInstallStep());
    const smoke_text = "Run the one-shot client in a throwaway project with the fake provider";
    b.step("smoke", smoke_text).dependOn(&smoke.step);
    // The parse bench: the Lua parser alone on the vm_golden scripts (and the files after --).
    const parse_bench_module = b.createModule(.{
        .root_source_file = b.path("server/src/lua/parse_bench.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    parse_bench_module.addAnonymousImport(
        "vm_golden",
        .{ .root_source_file = b.path("server/src/codemode/testdata/vm_golden.jsonl") },
    );
    const parse_bench = b.addExecutable(
        .{ .name = "lua-parse-bench", .root_module = parse_bench_module },
    );
    const parse_bench_run = b.addRunArtifact(parse_bench);
    parse_bench_run.addPassthruArgs();
    parse_bench_run.setCwd(b.path("."));
    b.step(
        "bench_lua_parse",
        "Run the Lua parse bench (REPS and FILE... after --)",
    ).dependOn(&parse_bench_run.step);
    // The subagent list bench: the read behind subagents/list on a project.db of many runs.
    const subagent_list_bench = b.addExecutable(.{
        .name = "subagent-list-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/subagent_list_bench.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "ymir_server", .module = server }},
        }),
    });
    const subagent_list_bench_run = b.addRunArtifact(subagent_list_bench);
    subagent_list_bench_run.addPassthruArgs();
    subagent_list_bench_run.setCwd(b.path("."));
    subagent_list_bench_run.has_side_effects = true;
    b.step(
        "bench_subagent_list",
        "Time the subagent list read (RUNS, LIVE and REPS after --)",
    ).dependOn(&subagent_list_bench_run.step);

    // Not installed, so no binary is emitted: the fastest compile check.
    const check_exe = b.addExecutable(.{ .name = "ymir-server", .root_module = exe.root_module });
    const check_tests = b.addTest(.{ .root_module = server });
    const check = b.step("check", "Type check the server and its tests");
    const lint_module = tool_module(b, "ui_lint");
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
    const repo_lint_exe = tool_exe(b, "repo_lint");
    const repo_lint_run = b.addRunArtifact(repo_lint_exe);
    repo_lint_run.setCwd(b.path("."));
    repo_lint_run.has_side_effects = true;
    const repo_lint_step = b.step(
        "repo_lint",
        "Check tracked scripts, Lua embeds, forbidden words, and Zig function names",
    );
    repo_lint_step.dependOn(&repo_lint_run.step);
    const repo_lint_check = b.addRunArtifact(repo_lint_exe);
    repo_lint_check.addArg("--quiet");
    repo_lint_check.setCwd(b.path("."));
    repo_lint_check.has_side_effects = true;
    check.dependOn(&repo_lint_check.step);
    const lint_tests = b.addRunArtifact(b.addTest(.{
        .root_module = lint_module,
        .filters = test_filters,
    }));
    b.step("ui_lint_test", "Test the UI lint rules").dependOn(&lint_tests.step);
    test_step.dependOn(&lint_tests.step);
    check.dependOn(&check_exe.step);
    check.dependOn(&check_tests.step);
    const version_tests = b.addTest(.{ .root_module = version_module, .filters = test_filters });
    test_step.dependOn(&b.addRunArtifact(version_tests).step);
    check.dependOn(&b.addTest(.{ .root_module = version_module }).step);
    for (GATE_TEST_ROOTS) |name| {
        const module = gate_module(b, name);
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{
            .root_module = module,
            .filters = test_filters,
        })).step);
        check.dependOn(&b.addTest(.{ .root_module = module }).step);
        if (!std.mem.eql(u8, name, "common")) {
            check.dependOn(&b.addExecutable(.{ .name = name, .root_module = module }).step);
        }
    }
    for (TOOL_ROOTS) |name| {
        const module = tool_module(b, name);
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{
            .root_module = module,
            .filters = test_filters,
        })).step);
        check.dependOn(&b.addTest(.{ .root_module = module }).step);
        check.dependOn(&b.addExecutable(.{ .name = name, .root_module = module }).step);
    }

    const gui_exe = add_ui(
        b,
        target,
        optimize,
        strip,
        test_filters,
        test_step,
        check,
        exe,
        conformance_exe,
        gui_enabled,
        build_id,
        version,
        server,
        state_db,
        state_paths,
        safe_root,
        native_subscription,
        pty,
        fff_install,
        stb_png,
    );
    // A tester release can take a Debug GUI (std's safety checks) with a ReleaseFast server.
    const gui_debug = b.option(bool, "release_gui_debug", "Release: build ymir.exe in Debug " ++
        "(the zip name ends in -debug)") orelse false;
    add_release(b, .{
        .target = target,
        .version = version,
        .gui = gui_enabled,
        .repo = release_repo,
        .gui_exe = gui_exe,
        .gui_debug = gui_debug,
        .test_filters = test_filters,
        .test_step = test_step,
        .check = check,
    });
    // `zig build test_times [-Dgui] [-Dfilter=NAME] [-Dtest_times_count=N]`: each test of the
    // test step run alone through the test runner protocol, the slowest first
    // (tools/test_times.zig).
    const test_times = b.addRunArtifact(tool_exe(b, "test_times"));
    test_times.setCwd(b.path("."));
    test_times.has_side_effects = true;
    const slowest = b.option(u32, "test_times_count", "test_times: the slowest tests shown " ++
        "(default 25)") orelse 25;
    test_times.addArg(b.fmt("{d}", .{slowest}));
    const runs = test_runs(b, test_step);
    for (runs) |run| {
        const compile = run.producer.?;
        test_times.addArg(compile.root_module.root_source_file.?.getDisplayName());
        test_times.addArtifactArg(compile);
    }
    // `zig build test_repeat [-Dgui] [-Dfilter=NAME] [-Dcount=N]`: repeat each matching test N
    // times through the test runner protocol and report the pass count (tools/test_repeat.zig).
    const repeat_count = b.option(u32, "count", "test_repeat: runs per matching test " ++
        "(default 10)") orelse 10;
    const test_repeat_step = b.step(
        "test_repeat",
        "Repeat each matching test -Dcount=N times and report the pass count",
    );
    if (repeat_count == 0) {
        test_repeat_step.dependOn(&b.addFail("test_repeat: -Dcount must be at least 1").step);
    } else {
        const test_repeat = b.addRunArtifact(tool_exe(b, "test_repeat"));
        test_repeat.setCwd(b.path("."));
        test_repeat.has_side_effects = true;
        test_repeat.addArg(b.fmt("{d}", .{repeat_count}));
        test_repeat.addArg(b.fmt("{d}", .{test_filters.len}));
        test_repeat.addArgs(test_filters);
        for (runs) |run| {
            const compile = run.producer.?;
            test_repeat.addArg(compile.root_module.root_source_file.?.getDisplayName());
            test_repeat.addArtifactArg(compile);
        }
        test_repeat_step.dependOn(&test_repeat.step);
    }
    const driver = tool_exe(b, "test_impact");
    inline for (@typeInfo(impact.Root).@"enum".field_names) |name| {
        const step = b.step("test_" ++ name, "Run the " ++ name ++ " test roots");
        const root: impact.Root = @field(impact.Root, name);
        if (root == .gui and !gui_enabled) {
            step.dependOn(&b.addFail("test_gui needs -Dgui").step);
        } else {
            impact.attach(b, step, runs, .initOne(root), driver, test_filters);
        }
    }
    const lane = b.step("test_impact", "Run tests for git diff BASE...HEAD (-Dbase=BASE)");
    if (base != null) {
        impact.attach(b, lane, runs, selected, driver, test_filters);
    } else {
        lane.dependOn(&b.addFail("test_impact needs -Dbase=BASE (e.g. main)").step);
    }
    // `zig build diff_lint -Dbase=BASE`: the handoff faults that a token scan finds on the Zig
    // lines a lane added (tools/diff_lint.zig). `zig build verify_table [-Dbase=BASE]`: the
    // check, test steps and filters by area, read from the tree (tools/verify_table.zig).
    const diff_lint = b.step("diff_lint", "Lint the Zig lines added in BASE...HEAD (-Dbase=BASE)");
    const verify_table = b.addRunArtifact(tool_exe(b, "verify_table"));
    verify_table.setCwd(b.path("."));
    verify_table.addPassthruArgs();
    verify_table.has_side_effects = true;
    if (base) |ref| {
        const run = b.addRunArtifact(tool_exe(b, "diff_lint"));
        run.addArg(ref);
        run.setCwd(b.path("."));
        run.has_side_effects = true;
        diff_lint.dependOn(&run.step);
        verify_table.addArg(ref);
    } else {
        diff_lint.dependOn(&b.addFail("diff_lint needs -Dbase=BASE (e.g. main)").step);
    }
    b.step("verify_table", "Print the check, test steps and filters by area (-Dbase=BASE)")
        .dependOn(&verify_table.step);
    const merge_plan = b.addRunArtifact(tool_exe(b, "merge_plan"));
    merge_plan.setCwd(b.path("."));
    merge_plan.addPassthruArgs();
    merge_plan.has_side_effects = true;
    b.step("merge_plan", "Plan merge order, conflicts and test filters for branches")
        .dependOn(&merge_plan.step);

    // `zig build branch_ledger -- [--repo PATH | --db PATH] [--now-ms MS] [--max-age-hours H]`:
    // prints the branch ledger rows of a project and fails when any merge_pending row is >= 24h.
    const branch_ledger_run = b.addRunArtifact(tool_exe(b, "branch_ledger"));
    branch_ledger_run.setCwd(b.path("."));
    branch_ledger_run.addPassthruArgs();
    branch_ledger_run.has_side_effects = true;
    b.step("branch_ledger", "Print branch ledger rows and fail on overdue merge_pending")
        .dependOn(&branch_ledger_run.step);
    b.step("test_times", "Time each test of the test step alone, the slowest first")
        .dependOn(&test_times.step);
    // Cross-compile check for Windows (server, GUI and their tests). Kept separate from `check`
    // so native checks stay fast; the gate can invoke this step later.
    const check_windows_jobs = b.option(
        u16,
        "check_windows_jobs",
        "check_windows: -jN for the nested zig build (default 2)",
    ) orelse 2;
    const check_windows = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build",
        "check",
        "-Dgui",
        "-Dtarget=x86_64-windows",
        b.fmt("-j{d}", .{check_windows_jobs}),
    });
    check_windows.setCwd(b.path("."));
    check_windows.has_side_effects = true;
    b.step("check_windows", "Type check the server, GUI and tests for x86_64-windows")
        .dependOn(&check_windows.step);
}

/// Share the full gate's test binaries and fixture edges with the lane and timing steps.
fn test_runs(b: *std.Build, test_step: *std.Build.Step) []const *std.Build.Step.Run {
    var runs: std.ArrayList(*std.Build.Step.Run) = .empty;
    const DEPTH_MAX = 4;
    var stack: [DEPTH_MAX]*std.Build.Step = undefined;
    stack[0] = test_step;
    var depth: usize = 1;
    while (depth > 0) {
        depth -= 1;
        for (stack[depth].dependencies.items) |dependency| {
            if (dependency.cast(std.Build.Step.Run)) |test_run| {
                const compile = test_run.producer orelse continue;
                if (compile.kind != .@"test") continue;
                runs.append(b.allocator, test_run) catch @panic("OOM");
            } else if (dependency.tag == .top_level) {
                if (depth == DEPTH_MAX) std.process.fatal("test_times: steps nest too deep", .{});
                stack[depth] = dependency;
                depth += 1;
            }
        }
    }
    return runs.items;
}

/// The step that installs fff, the file finder library that ymir-server loads from beside its
/// binary (server/src/search/fff.zig LIBRARY_NAME), from the npm package of the target. Null:
/// the target has no package (the server then searches without fff), or the package is not
/// fetched yet (the build fetches it and configures again).
fn fff_library(b: *std.Build, target: std.Target) ?*std.Build.Step {
    const musl = target.abi.isMusl();
    const package: []const u8 = switch (target.os.tag) {
        .macos => switch (target.cpu.arch) {
            .aarch64 => "fff_darwin_arm64",
            .x86_64 => "fff_darwin_x64",
            else => return null,
        },
        .linux => switch (target.cpu.arch) {
            .aarch64 => if (musl) "fff_linux_arm64_musl" else "fff_linux_arm64_gnu",
            .x86_64 => if (musl) "fff_linux_x64_musl" else "fff_linux_x64_gnu",
            else => return null,
        },
        .windows => switch (target.cpu.arch) {
            .aarch64 => "fff_win32_arm64",
            .x86_64 => "fff_win32_x64",
            else => return null,
        },
        else => return null,
    };
    // The Windows package names its library fff_c.dll; the server loads libfff_c.dll.
    const source: []const u8, const installed: []const u8 = switch (target.os.tag) {
        .macos => .{ "libfff_c.dylib", "libfff_c.dylib" },
        .windows => .{ "fff_c.dll", "libfff_c.dll" },
        else => .{ "libfff_c.so", "libfff_c.so" },
    };
    const fff = b.lazyDependency(package, .{}) orelse return null;
    return &b.addInstallBinFile(fff.path(source), installed).step;
}

/// The inputs of the release steps from build().
const ReleaseOptions = struct {
    target: std.Build.ResolvedTarget,
    version: []const u8,
    gui: bool,
    repo: []const u8,
    gui_exe: ?*std.Build.Step.Compile,
    gui_debug: bool,
    test_filters: []const []const u8,
    test_step: *std.Build.Step,
    check: *std.Build.Step,
};

/// `zig build release`, `release_dry` and `release_all` (docs/release.md): the release tool
/// (tools/release/main.zig, built for this machine) builds ymir with a nested `zig build` and the
/// release version, then makes OUT/ymir-VERSION-OS-ARCH[-nofff] (the layout of docs/install.md
/// "The release folder"), its SHA256SUMS, the zip beside it and the zip's line in OUT/SHA256SUMS.
fn add_release(b: *std.Build, options: ReleaseOptions) void {
    // A tester release can take a Debug GUI (std's safety checks) with a ReleaseFast server; the
    // GUI's root module sets the mode of its std (and so of Io.Threaded).
    if (options.gui_debug) {
        if (options.gui_exe) |gui_exe| {
            gui_exe.root_module.optimize = .debug;
            gui_exe.root_module.strip = false;
        }
    }
    const channel = b.option(Version.Channel, "release_channel", "Release: the channel of " ++
        "the default version (default nightly)");
    const fff = b.option([]const u8, "release_fff", "Release: the fff library to ship " ++
        "(default: YMIR_FFF_LIB, else the npm package of the target)");
    const no_fff = b.option(bool, "release_no_fff", "Release: the variant without the fff " ++
        "library (the name ends in -nofff)") orelse false;
    const out = b.option([]const u8, "release_out", "Release: the output folder " ++
        "(default zig-out/release)");
    const jobs = b.option(u16, "release_jobs", "Release: -jN for the nested zig build");
    const debug = b.option(bool, "release_debug", "Release: build Debug, a check of the " ++
        "release steps, never a release") orelse false;

    const release_module = b.createModule(.{
        .root_source_file = b.path("tools/release/main.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
        .imports = &.{
            .{ .name = "zip_pack", .module = b.createModule(.{
                .root_source_file = b.path("server/src/zip_pack.zig"),
                .target = b.graph.host,
                .optimize = .Debug,
            }) },
            .{ .name = "Version", .module = b.createModule(.{
                .root_source_file = b.path("shared/Version.zig"),
                .target = b.graph.host,
                .optimize = .Debug,
            }) },
        },
    });
    const tool = b.addExecutable(.{ .name = "release", .root_module = release_module });
    const tool_tests = b.addTest(.{
        .root_module = release_module,
        .filters = options.test_filters,
    });
    options.test_step.dependOn(&b.addRunArtifact(tool_tests).step);
    options.check.dependOn(&b.addTest(.{ .root_module = release_module }).step);

    const target = options.target.result;
    const system = b.fmt("{t}-{t}", .{ target.os.tag, target.cpu.arch });
    const Kind = enum { release, release_dry, release_all };
    const steps = [_]struct { Kind, []const u8 }{
        .{ .release, "Make the release folder and zip of -Dtarget (docs/release.md)" },
        .{ .release_dry, "Print the release plan and check its inputs" },
        .{ .release_all, "Make the releases of every system, with and without fff" },
    };
    for (steps) |entry| {
        const kind, const description = entry;
        const run = b.addRunArtifact(tool);
        run.setCwd(b.path("."));
        run.has_side_effects = true;
        run.addArgs(&.{ "--zig", b.graph.zig_exe });
        if (options.repo.len > 0) run.addArgs(&.{ "--repo", options.repo });
        switch (kind) {
            .release => run.addArgs(&.{ "--target", system }),
            .release_dry => run.addArgs(&.{ "--dry", "--target", system }),
            .release_all => run.addArg("--all"),
        }
        if (kind != .release_all) {
            if (fff) |path| run.addArgs(&.{ "--fff", path });
            if (no_fff) run.addArg("--no-fff");
        }
        if (!std.mem.eql(u8, options.version, Version.DEV)) {
            run.addArgs(&.{ "--version", options.version });
        }
        if (channel) |value| run.addArgs(&.{ "--channel", @tagName(value) });
        if (options.gui) run.addArg("--gui");
        if (options.gui_debug) run.addArg("--gui-debug");
        if (debug) run.addArg("--debug");
        if (out) |path| run.addArgs(&.{ "--out", path });
        if (jobs) |count| run.addArgs(&.{ "--jobs", b.fmt("{d}", .{count}) });
        b.step(@tagName(kind), description).dependOn(&run.step);
    }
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
        .imports = &.{
            .{ .name = "state_db", .module = state_db },
            .{ .name = "state_paths", .module = state_paths },
            .{ .name = "ymui", .module = ymui },
            .{ .name = "ymir_app", .module = app },
        },
    });
}

/// The ui layer (`ui/ymui`), the wire client (`ui/client`), the app screens (`ui/app`) and the
/// TUI client (`ui/tui`, binary `ymir-tui`). They never import server code: a client talks to
/// the server only through the wire. `zig build ui_test` runs their tests, and `zig build test`
/// runs them too.
fn add_ui(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    strip: ?bool,
    test_filters: []const []const u8,
    test_step: *std.Build.Step,
    check: *std.Build.Step,
    server_exe: *std.Build.Step.Compile,
    conformance_exe: *std.Build.Step.Compile,
    gui_enabled: bool,
    build_id: []const u8,
    version: []const u8,
    server: *std.Build.Module,
    state_db: *std.Build.Module,
    state_paths: *std.Build.Module,
    safe_root: *std.Build.Module,
    native_subscription: *std.Build.Module,
    pty: *std.Build.Module,
    fff_install: ?*std.Build.Step,
    stb_png: StbPng,
) ?*std.Build.Step.Compile {
    const ymui = b.addModule("ymui", .{
        .root_source_file = b.path("ui/ymui/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    link_clay(b, ymui, target);
    const ui_test = b.step("ui_test", "Run the tests of the ui layer, the TUI and the GUI");
    test_step.dependOn(ui_test);
    ui_test.dependOn(
        &b.addRunArtifact(b.addTest(.{ .root_module = ymui, .filters = test_filters })).step,
    );
    check.dependOn(&b.addTest(.{ .root_module = ymui }).step);
    // The wire client the TUI and the GUI share. Its tests start the server binary built here
    // as a real host; the check module gets an empty path.
    const client = b.addModule("ymir_client", .{
        .root_source_file = b.path("ui/client/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const client_test = b.addModule("ymir_client_test", .{
        .root_source_file = b.path("ui/client/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    client.addImport("safe_root", safe_root);
    client_test.addImport("safe_root", safe_root);
    const client_fixture_options = b.addOptions();
    client_fixture_options.addOptionPath("ymir_server", server_exe.getEmittedBin());
    const client_no_fixture_options = b.addOptions();
    client_no_fixture_options.addOption([]const u8, "ymir_server", "");
    client.addOptions("test_options", client_no_fixture_options);
    client_test.addOptions("test_options", client_fixture_options);
    // The build id the host of this build reports: a client names a host of another build.
    const client_build_options = b.addOptions();
    client_build_options.addOption([]const u8, "build_id", build_id);
    client_build_options.addOption([]const u8, "version", version);
    const wire_hash = std.hash.Fnv1a_64.hash(@embedFile("docs/api/schema-v1.json"));
    client_build_options.addOption([]const u8, "wire_id", b.fmt("{x:0>16}", .{wire_hash}));
    client.addOptions("build_options", client_build_options);
    client_test.addOptions("build_options", client_build_options);
    ui_test.dependOn(
        &b.addRunArtifact(b.addTest(.{ .root_module = client_test, .filters = test_filters })).step,
    );
    check.dependOn(&b.addTest(.{ .root_module = client }).step);

    // The app screens the TUI and the GUI share. Its real-host tests take the client module
    // with the server binary.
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
            .{ .name = "ymui", .module = ymui },
            .{ .name = "ymir_client", .module = client_test },
            .{ .name = "native_subscription", .module = native_subscription },
            .{ .name = "stb_png", .module = stb_png.module },
        },
    });
    app_test.linkLibrary(stb_png.library);
    ui_test.dependOn(
        &b.addRunArtifact(b.addTest(.{ .root_module = app_test, .filters = test_filters })).step,
    );
    check.dependOn(&b.addTest(.{ .root_module = app }).step);

    const test_store = settings_store(b, target, optimize, state_db, state_paths, ymui, app_test);
    const ui_modules: UiModules = .{
        .ymui = ymui,
        .client = client,
        .app = app,
        .client_test = client_test,
        .app_test = app_test,
        .state_db = state_db,
        .state_store_test = test_store,
    };
    const state_store = settings_store(b, target, optimize, state_db, state_paths, ymui, app);
    // Print mode needs the wire client and its start_at preference, but no terminal renderer.
    const oneshot = b.addModule("oneshot", .{
        .root_source_file = b.path("ui/tui/oneshot.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "ymir_client", .module = client },
            .{ .name = "state_db", .module = state_db },
            .{ .name = "state_paths", .module = state_paths },
        },
    });
    server_exe.root_module.addImport("oneshot", oneshot);
    conformance_exe.root_module.addImport("oneshot", oneshot);
    // Only this integration test imports both sides. The GUI has no server dependency.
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
    const cross_tests = b.addTest(.{ .root_module = interoperability, .filters = test_filters });
    ui_test.dependOn(&b.addRunArtifact(cross_tests).step);
    check.dependOn(&b.addTest(.{ .root_module = interoperability }).step);
    const state_tests = b.addTest(.{ .root_module = state_store, .filters = test_filters });
    ui_test.dependOn(&b.addRunArtifact(state_tests).step);
    check.dependOn(&b.addTest(.{ .root_module = state_store }).step);
    var gui_module: ?*std.Build.Module = null;
    const gui_exe = add_gui(
        b,
        target,
        optimize,
        strip,
        test_filters,
        ui_test,
        check,
        ui_modules,
        oneshot,
        gui_enabled,
        server_exe,
        state_store,
        pty,
        fff_install,
        &gui_module,
    );
    if (gui_module != null and target.query.isNative()) {
        const gm = gui_module.?;
        const module = b.createModule(.{
            .root_source_file = b.path("tools/profile_routes.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .imports = &.{
                .{ .name = "gui", .module = gm },
                .{ .name = "ymui", .module = ymui },
                .{ .name = "ymir_app", .module = app },
                .{ .name = "ymir_client", .module = client },
                .{ .name = "ymir_server", .module = server },
            },
        });
        const profile = b.addExecutable(.{ .name = "profile-routes", .root_module = module });
        const sdl = b.dependency("sdl", .{ .target = b.graph.host, .optimize = optimize });
        profile.root_module.linkLibrary(sdl.artifact("SDL3"));
        check.dependOn(&b.addExecutable(.{
            .name = "check-profile-routes",
            .root_module = profile.root_module,
        }).step);
        const run = b.addRunArtifact(profile);
        run.clearEnvironment();
        const allowed_env = [_][]const u8{
            "PATH",            "YMIR_FFF_LIB",    "YMIR_SCRATCH", "DISPLAY",
            "WAYLAND_DISPLAY", "XDG_RUNTIME_DIR", "SYSTEMROOT",
        };
        for (allowed_env) |key| {
            if (b.graph.environ_map.get(key)) |value| run.setEnvironmentVariable(key, value);
        }
        if (b.graph.environ_map.get("YMIR_SCRATCH")) |scratch| {
            run.setEnvironmentVariable("HOME", scratch);
            run.setEnvironmentVariable("TMPDIR", scratch);
            run.setEnvironmentVariable("YMIR_STATE_DIR", b.pathJoin(&.{ scratch, "state" }));
        }
        run.has_side_effects = true;
        run.addPassthruArgs();
        b.step("profile_routes", "Trace the private GUI and runner fixture").dependOn(&run.step);
    }
    // The frame time and allocations of the begin/end API against the element API.
    const elements_bench_options = b.addOptions();
    elements_bench_options.addOption(bool, "has_gui", gui_module != null);
    const elements_bench_mod = b.createModule(.{
        .root_source_file = b.path("tools/elements_bench.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "ymui", .module = ymui }},
    });
    elements_bench_mod.addOptions("bench_options", elements_bench_options);
    if (gui_module) |gm| elements_bench_mod.addImport("gui", gm);
    const elements_bench = b.addExecutable(.{
        .name = "elements-bench",
        .root_module = elements_bench_mod,
    });
    const elements_bench_run = b.addRunArtifact(elements_bench);
    elements_bench_run.addPassthruArgs();
    b.step("bench_elements", "Run the element API bench (FRAMES and ROWS after --)")
        .dependOn(&elements_bench_run.step);

    // The TUI has a POSIX terminal only: the Windows console comes after the first release.
    if (target.result.os.tag == .windows) return gui_exe;
    // The GUI step owns bin/ymir when enabled. Never register both installers.
    if (!gui_enabled) {
        const print_main = b.createModule(.{
            .root_source_file = b.path("ui/print_main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .imports = &.{.{ .name = "oneshot", .module = oneshot }},
        });
        b.installArtifact(b.addExecutable(.{ .name = "ymir", .root_module = print_main }));
        const check_print = b.addExecutable(.{ .name = "ymir", .root_module = print_main });
        check.dependOn(&check_print.step);
    }
    // The terminal core of Ghostty: its VT parser, its Unicode width and its terminal model.
    // Without SIMD it has no C++ dependencies; the TUI parses a few bytes per key.
    const ghostty = b.dependency(
        "ghostty",
        .{ .target = target, .optimize = optimize, .simd = false },
    );
    // Two modules on the same sources, as for the server: their `test_options` differ, and the
    // test module's client has the server binary for the real-host tests of the app screen.
    const tui = b.createModule(.{
        .root_source_file = b.path("ui/tui/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "ymui", .module = ymui },
            .{ .name = "ghostty-vt", .module = ghostty.module("ghostty-vt") },
            .{ .name = "ymir_client", .module = client },
            // Only the color depth tests draw the app screens; the renderer does not use it.
            .{ .name = "ymir_app", .module = app },
        },
    });
    const tui_test = b.createModule(.{
        .root_source_file = b.path("ui/tui/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "ymui", .module = ymui },
            .{ .name = "ghostty-vt", .module = ghostty.module("ghostty-vt") },
            .{ .name = "ymir_client", .module = client_test },
            // The color depth tests draw the app screens.
            .{ .name = "ymir_app", .module = app_test },
        },
    });
    // The restore tests start this program in a pseudo terminal and end it on each exit path.
    const restore_fixture = b.addExecutable(.{
        .name = "tui-restore-fixture",
        .root_module = b.createModule(.{
            .root_source_file = b.path("ui/tui/tests/restore_fixture.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "tui", .module = tui }},
        }),
    });
    const exe = b.addExecutable(.{
        .name = "ymir-tui",
        .root_module = b.createModule(.{
            .root_source_file = b.path("ui/tui/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .imports = &.{
                .{ .name = "tui", .module = tui },
                .{ .name = "ymui", .module = ymui },
                .{ .name = "ymir_app", .module = app },
                .{ .name = "ymir_client", .module = client },
            },
        }),
    });
    // The app screen tests start this ymir-tui in a pseudo terminal against a real host.
    const fixture_options = b.addOptions();
    fixture_options.addOptionPath("restore_fixture", restore_fixture.getEmittedBin());
    fixture_options.addOptionPath("ymir_tui", exe.getEmittedBin());
    const no_fixture_options = b.addOptions();
    no_fixture_options.addOption([]const u8, "restore_fixture", "");
    no_fixture_options.addOption([]const u8, "ymir_tui", "");
    tui.addImport("state_db", state_db);
    tui.addImport("state_paths", state_paths);
    tui_test.addImport("state_db", state_db);
    tui_test.addImport("state_paths", state_paths);
    tui.addOptions("test_options", no_fixture_options);
    tui_test.addOptions("test_options", fixture_options);
    b.installArtifact(exe);
    // The licences of the code that goes into the binary: Ghostty (MIT) and the Unicode data
    // library it builds its tables from (MIT and Unicode-3.0).
    b.getInstallStep().dependOn(
        &b.addInstallFile(ghostty.path("LICENSE"), "share/licenses/ymir-tui/ghostty-LICENSE").step,
    );
    const uucode = ghostty.builder.dependency("uucode", .{});
    b.getInstallStep().dependOn(
        &b.addInstallFile(
            uucode.path("LICENSE.md"),
            "share/licenses/ymir-tui/uucode-LICENSE.md",
        ).step,
    );
    // The two files uucode's LICENSE.md names, which its package does not hold: copies in
    // licenses/.
    for ([_][]const u8{ "uucode-LICENSE_unicode", "uucode-LICENSE_Bjoern_Hoehrmann" }) |name| {
        const source = b.path(b.fmt("licenses/{s}", .{name}));
        const licence = b.addInstallFile(source, b.fmt("share/licenses/ymir-tui/{s}", .{name}));
        b.getInstallStep().dependOn(&licence.step);
    }
    // The image decoders of ghostty-vt's Kitty graphics: MIT or Apache-2.0; ymir takes MIT.
    if (ghostty.builder.lazyDependency("wuffs", .{})) |ghostty_wuffs| {
        if (ghostty_wuffs.builder.lazyDependency("wuffs", .{})) |wuffs| {
            const installed = "share/licenses/ymir-tui/wuffs-LICENSE-MIT";
            const licence = b.addInstallFile(wuffs.path("LICENSE-MIT"), installed);
            b.getInstallStep().dependOn(&licence.step);
        }
    }
    // The colors of the theme presets (ui/ymui/themes.zig).
    for (THEME_LICENSES) |name| {
        const installed = b.fmt("share/licenses/ymir-tui/{s}", .{name});
        const licence = b.addInstallFile(b.path(b.fmt("licenses/{s}", .{name})), installed);
        b.getInstallStep().dependOn(&licence.step);
    }

    const run_tui = b.addRunArtifact(exe);
    run_tui.addPassthruArgs();
    b.step("run_tui", "Run ymir-tui").dependOn(&run_tui.step);

    ui_test.dependOn(
        &b.addRunArtifact(b.addTest(.{ .root_module = tui_test, .filters = test_filters })).step,
    );
    check.dependOn(&b.addExecutable(.{ .name = "ymir-tui", .root_module = exe.root_module }).step);
    check.dependOn(&b.addTest(.{ .root_module = tui }).step);
    return null;
}

/// The modules of the ui layer that the GUI imports.
const UiModules = struct {
    ymui: *std.Build.Module,
    client: *std.Build.Module,
    app: *std.Build.Module,
    /// The client and the app with the server binary, for the real-host tests.
    client_test: *std.Build.Module,
    app_test: *std.Build.Module,
    /// project.db for the real-host tests that write rows the host reads.
    state_db: *std.Build.Module,
    /// The GUI state store on `app_test`, for the real-host tests that restore a saved state.
    state_store_test: *std.Build.Module,
};

/// The GUI client (`ui/gui`, binary `ymir`) on SDL3, which its Zig package builds from source
/// (build.zig.zon). `zig build gui -Dgui` installs it, with the ymir-server and the fff library
/// that it starts and that server loads; the default install does not install ymir, until it is
/// complete. SDL is a lazy package: only `-Dgui` fetches it, so the server and the TUI build
/// without it, and `check` and the tests cover the GUI with `-Dgui` only. The tests and
/// `check` need the SDL headers only, not the library.
fn add_gui(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    strip: ?bool,
    test_filters: []const []const u8,
    ui_test: *std.Build.Step,
    check: *std.Build.Step,
    modules: UiModules,
    oneshot: *std.Build.Module,
    gui_enabled: bool,
    server_exe: *std.Build.Step.Compile,
    state_store: *std.Build.Module,
    pty: *std.Build.Module,
    fff_install: ?*std.Build.Step,
    gui_module_out: *?*std.Build.Module,
) ?*std.Build.Step.Compile {
    const gui_text = "Build and install ymir, the GUI (with -Dgui; the native target or Windows";
    const gui_step = b.step("gui", gui_text);
    const run_step = b.step("run_gui", "Run ymir, the GUI (with -Dgui; arguments after --)");
    const headless_text = "Run the GUI's headless scripts " ++
        "(with -Dgui; SCRIPT... after -- limits them)";
    const headless_step = b.step("headless", headless_text);
    const cache_step = b.step("gui_cache_test", "Compare cached and full SDL frames (with -Dgui)");
    if (!gui_enabled) {
        const fail = b.addFail("ymir (the GUI) needs SDL3, stb_truetype and its fonts, " ++
            "which only -Dgui fetches: zig build gui -Dgui");
        gui_step.dependOn(&fail.step);
        run_step.dependOn(&fail.step);
        headless_step.dependOn(&fail.step);
        cache_step.dependOn(&fail.step);
        return null;
    }
    // The headers do not depend on the target, so they come from a configure for the host: a
    // configure for another target needs more (an SDK path for macOS, the Linux headers package).
    const sdl_options = .{ .target = b.graph.host, .optimize = optimize };
    const sdl_lazy = b.lazyDependency("sdl", sdl_options);
    const stb_lazy = b.lazyDependency("stb", .{});
    const sans_lazy = b.lazyDependency("font_sans", .{});
    const mono_lazy = b.lazyDependency("font_mono", .{});
    // A null: the build fetches the missing packages, all in one pass, and configures again.
    const sdl_host = sdl_lazy orelse return null;
    const stb = stb_lazy orelse return null;
    const fonts = fonts_module(b, sans_lazy orelse return null, mono_lazy orelse return null);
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
            .{ .name = "ymui", .module = modules.ymui },
            .{ .name = "sdl", .module = sdl },
            .{ .name = "stb_truetype", .module = stb_header.createModule() },
            .{ .name = "fonts", .module = fonts },
            .{ .name = "ymir_client", .module = modules.client },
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
        rasterizer.root_module.addCSourceFile(.{ .file = b.path("ui/gui/toast_shadow_metal.m") });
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
    }) orelse return null;
    const wuffs_c = wuffs.module("wuffs").import_table.get("wuffs_c") orelse return null;
    gui.addImport("wuffs_c", wuffs_c);
    gui_module_out.* = gui;
    // The tests use the SDL types and constants only: no window, and no SDL library to link.
    // They link the rasterizer: the font tests draw glyphs.
    const gui_test = b.addTest(.{ .root_module = gui, .filters = test_filters });
    ui_test.dependOn(&b.addRunArtifact(gui_test).step);
    check.dependOn(&b.addTest(.{ .root_module = gui }).step);
    const project_paths = b.createModule(.{
        .root_source_file = b.path("server/src/search/confine.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    // Rebuild & reload runs `zig build` in the checkout this binary was built from
    // (ui/app/Rebuild.zig; YMIR_SRC overrides it).
    const gui_build_options = b.addOptions();
    gui_build_options.addOptionPathUntracked("source_root", b.path("."));
    const io_threaded = io_threaded_module(b, target, optimize);
    // Its test runs only on Windows: elsewhere it skips.
    ui_test.dependOn(&b.addRunArtifact(b.addTest(.{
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
            .{ .name = "project_paths", .module = project_paths },
            .{ .name = "pty", .module = pty },
            .{ .name = "ymui", .module = modules.ymui },
            .{ .name = "ymir_app", .module = modules.app },
            .{ .name = "ymir_client", .module = modules.client },
            .{ .name = "oneshot", .module = oneshot },
            .{ .name = "sdl", .module = sdl },
            .{ .name = "gui_build_options", .module = gui_build_options.createModule() },
            .{ .name = "io_threaded", .module = io_threaded },
        },
    };
    var headless_options = main_options;
    headless_options.root_source_file = b.path("ui/gui/headless_run.zig");
    const headless_module = b.createModule(headless_options);
    if (target.query.isNative()) headless_module.linkLibrary(sdl_host.artifact("SDL3"));
    const headless_tests = b.addTest(.{
        .root_module = headless_module,
        .filters = test_filters,
    });
    ui_test.dependOn(&b.addRunArtifact(headless_tests).step);
    var terminal_options = main_options;
    terminal_options.root_source_file = b.path("ui/gui/TerminalRuntime.zig");
    const terminal_tests = b.addTest(.{
        .root_module = b.createModule(terminal_options),
        .filters = test_filters,
    });
    ui_test.dependOn(&b.addRunArtifact(terminal_tests).step);
    // The host connection's tests attach to a real host: the modules with the server binary.
    const connection_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("ui/gui/HostConnection.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "ymir_app", .module = modules.app_test },
                .{ .name = "ymir_client", .module = modules.client_test },
                .{ .name = "state_store", .module = modules.state_store_test },
            },
        }),
        .filters = test_filters,
    });
    ui_test.dependOn(&b.addRunArtifact(connection_tests).step);
    // The live subagent list against a real host whose project.db the test fills.
    const live_subagents_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("ui/gui/live_subagents_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "ymui", .module = modules.ymui },
                .{ .name = "ymir_app", .module = modules.app_test },
                .{ .name = "ymir_client", .module = modules.client_test },
                .{ .name = "state_db", .module = modules.state_db },
            },
        }),
        .filters = test_filters,
    });
    ui_test.dependOn(&b.addRunArtifact(live_subagents_tests).step);
    var skill_options = main_options;
    skill_options.root_source_file = b.path("ui/gui/skill_install.zig");
    const skill_tests = b.addTest(.{
        .root_module = b.createModule(skill_options),
        .filters = test_filters,
    });
    ui_test.dependOn(&b.addRunArtifact(skill_tests).step);
    var checks_io_options = main_options;
    checks_io_options.root_source_file = b.path("ui/gui/checks_io.zig");
    const checks_io_tests = b.addTest(.{
        .root_module = b.createModule(checks_io_options),
        .filters = test_filters,
    });
    ui_test.dependOn(&b.addRunArtifact(checks_io_tests).step);
    var rebuild_job_options = main_options;
    rebuild_job_options.root_source_file = b.path("ui/gui/rebuild_job.zig");
    const rebuild_job_tests = b.addTest(.{
        .root_module = b.createModule(rebuild_job_options),
        .filters = test_filters,
    });
    ui_test.dependOn(&b.addRunArtifact(rebuild_job_tests).step);
    // Exercise SDL event translation and the app together without a window or a host.
    var drop_options = main_options;
    drop_options.root_source_file = b.path("ui/gui/composer_drop_test.zig");
    const drop_tests = b.addTest(.{
        .root_module = b.createModule(drop_options),
        .filters = test_filters,
    });
    const drop_run = b.addRunArtifact(drop_tests);
    ui_test.dependOn(&drop_run.step);
    b.step("composer_drop_test", "Check a file drop on the composer").dependOn(&drop_run.step);
    // The check emits no binary, so it links nothing (it does not wait for the SDL build) and
    // works for every target.
    check.dependOn(
        &b.addExecutable(.{ .name = "ymir", .root_module = b.createModule(main_options) }).step,
    );

    if (!target.query.isNative()) {
        const fail = b.addFail("ymir (the GUI) builds for the native target or Windows only " ++
            "for now: drop -Dtarget, or use `zig build check` for a type check");
        run_step.dependOn(&fail.step);
        headless_step.dependOn(&fail.step);
        cache_step.dependOn(&fail.step);
        if (target.result.os.tag != .windows) {
            gui_step.dependOn(&fail.step);
            return null;
        }
        // The SDL package builds for Windows on any host with Zig's MinGW headers, so `gui`
        // cross builds there. The probes and the tests stay native: they run on the host.
        const sdl_options_windows = .{ .target = target, .optimize = optimize };
        const sdl_windows = b.lazyDependency("sdl", sdl_options_windows) orelse return null;
        const windows_gui = GuiInstall{
            .main_options = main_options,
            .strip = strip,
            .sdl = sdl_windows,
        };
        return install_gui(b, gui_step, windows_gui, sdl_host, stb, server_exe, fff_install);
    }
    var cache_options = main_options;
    cache_options.root_source_file = b.path("ui/gui/cache_oracle.zig");
    const cache_module = b.createModule(cache_options);
    cache_module.linkLibrary(sdl_host.artifact("SDL3"));
    const cache_test = b.addTest(.{ .root_module = cache_module, .filters = test_filters });
    cache_step.dependOn(&b.addRunArtifact(cache_test).step);

    var tab_options = main_options;
    tab_options.root_source_file = b.path("ui/gui/tab_paint_test.zig");
    const tab_module = b.createModule(tab_options);
    tab_module.linkLibrary(sdl_host.artifact("SDL3"));
    const tab_run = b.addRunArtifact(
        b.addTest(.{ .root_module = tab_module, .filters = test_filters }),
    );
    b.step(
        "tab_paint_test",
        "Check tab interactions and paint on the offscreen GUI",
    ).dependOn(&tab_run.step);
    ui_test.dependOn(&tab_run.step);

    // A separate native executable. The window probe is not part of the app or its tests.
    var probe_options = main_options;
    probe_options.root_source_file = b.path("ui/gui/window_scroll_probe.zig");
    const probe_module = b.createModule(probe_options);
    probe_module.linkLibrary(sdl_host.artifact("SDL3"));
    const probe = b.addExecutable(.{ .name = "gui-scroll-probe", .root_module = probe_module });
    // tools/gui_scroll_probe.zig runs the probe in a private root under YMIR_SCRATCH.
    const probe_run = b.addRunArtifact(tool_exe(b, "gui_scroll_probe"));
    probe_run.addArtifactArg(probe);
    probe_run.has_side_effects = true;
    const probe_step = b.step(
        "gui_scroll_probe",
        "Install and run the native window scroll probe (-Dgui, macOS, YMIR_SCRATCH set)",
    );
    probe_step.dependOn(&b.addInstallArtifact(probe, .{}).step);
    probe_step.dependOn(&probe_run.step);

    var pacing_options = main_options;
    pacing_options.root_source_file = b.path("ui/gui/window_pacing_probe.zig");
    const pacing_module = b.createModule(pacing_options);
    pacing_module.linkLibrary(sdl_host.artifact("SDL3"));
    const pacing = b.addExecutable(.{ .name = "gui-pacing-probe", .root_module = pacing_module });
    // tools/gui_pacing_probe.zig runs the probe in a private root under YMIR_SCRATCH.
    const pacing_run = b.addRunArtifact(tool_exe(b, "gui_pacing_probe"));
    pacing_run.addArtifactArg(pacing);
    pacing_run.has_side_effects = true;
    const pacing_step = b.step(
        "gui_pacing_probe",
        "Install and run the native frame pacing probe (-Dgui, YMIR_SCRATCH set)",
    );
    pacing_step.dependOn(&b.addInstallArtifact(pacing, .{}).step);
    pacing_step.dependOn(&pacing_run.step);

    const native_gui = GuiInstall{
        .main_options = main_options,
        .strip = strip,
        .sdl = sdl_host,
    };
    const exe = install_gui(b, gui_step, native_gui, sdl_host, stb, server_exe, fff_install);
    // `zig build gui_idle -Dgui [-- 5|60 [STDERR_FILE]]`: the idle check of the app window.
    const idle = b.addRunArtifact(tool_exe(b, "gui_idle"));
    idle.addArtifactArg(server_exe);
    idle.addArtifactArg(exe);
    idle.addPassthruArgs();
    idle.has_side_effects = true;
    b.step("gui_idle", "Run the idle and resize check of the app window (-Dgui, macOS)")
        .dependOn(&idle.step);
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    // ymir starts the ymir-server next to it.
    run.step.dependOn(b.getInstallStep());
    run.step.dependOn(gui_step);
    run_step.dependOn(&run.step);
    // The headless check runs the scripts on the installed ymir, with the ymir-server next to it
    // for the real-host scripts.
    const headless = gate_run(b, "headless_check");
    // Keep the direct script and this step on the same guard. Do not replace an unsafe
    // override with a default. Show the resolved project paths or refusal to the caller.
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
    const headless_jobs = b.option(u32, "headless_jobs", "Headless: the scripts at a time " ++
        "(default 4)");
    if (headless_jobs) |n| headless.addArgs(&.{ "--jobs", b.fmt("{d}", .{n}) });
    const headless_times = b.option([]const u8, "headless_times", "Headless: write per-script " ++
        "times to this file");
    if (headless_times) |path| headless.addArgs(&.{ "--times", path });
    headless.addPassthruArgs();
    headless.step.dependOn(b.getInstallStep());
    headless.step.dependOn(gui_step);
    headless.has_side_effects = true;
    headless_step.dependOn(&headless.step);
    return exe;
}

/// The ymir module options and the SDL package (built for the target) that it links.
const GuiInstall = struct {
    main_options: std.Build.Module.CreateOptions,
    strip: ?bool,
    sdl: *std.Build.Dependency,
};

/// Installs ymir with the ymir-server and the fff library beside it, and the licences.
fn install_gui(
    b: *std.Build,
    gui_step: *std.Build.Step,
    gui_install: GuiInstall,
    sdl_host: *std.Build.Dependency,
    stb: *std.Build.Dependency,
    server_exe: *std.Build.Step.Compile,
    fff_install: ?*std.Build.Step,
) *std.Build.Step.Compile {
    var main_options = gui_install.main_options;
    main_options.strip = gui_install.strip;
    const main = b.createModule(main_options);
    main.linkLibrary(gui_install.sdl.artifact("SDL3"));
    const exe = b.addExecutable(.{ .name = "ymir", .root_module = main });
    // The app runs on the main thread. Windows paths make its Debug frames larger than the
    // 16 MiB default stack (`std.fs.max_path_bytes` is about 96 KiB there): a stack overflow
    // at start.
    if (exe.rootModuleTarget().os.tag == .windows) exe.stack_size = GUI_WINDOWS_STACK_BYTES;
    gui_step.dependOn(&b.addInstallArtifact(exe, .{}).step);
    // ymir starts the ymir-server beside it, and that server loads fff beside it.
    gui_step.dependOn(&b.addInstallArtifact(server_exe, .{}).step);
    if (fff_install) |step| gui_step.dependOn(step);
    // The licences of SDL (zlib), stb_truetype (MIT or public domain) and the fonts (SIL Open
    // Font License 1.1) go with the binary.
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
        const installed = b.fmt("share/licenses/ymir/{s}", .{name});
        gui_step.dependOn(&b.addInstallFile(path, installed).step);
    }
    for (THEME_LICENSES) |name| {
        const installed = b.fmt("share/licenses/ymir/{s}", .{name});
        const licence = b.addInstallFile(b.path(b.fmt("licenses/{s}", .{name})), installed);
        gui_step.dependOn(&licence.step);
    }
    return exe;
}

/// The GUI's fonts, from their packages (build.zig.zon), as a module of embedded files:
/// `@embedFile` reads only inside a module's own folder, so the files go next to its root.
/// shared/io_threaded.zig, with std's Io/Threaded.zig patched for Windows thread parking by
/// tools/threaded_patch.zig (from the std of the zig that runs the build) as `threaded_windows`.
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

/// Clay (layout) from its C source, pinned by its build.zig.zon hash. Its licence (zlib) goes
/// with the installed files.
fn link_clay(b: *std.Build, module: *std.Build.Module, target: std.Build.ResolvedTarget) void {
    const source = b.dependency("clay", .{});
    const library = c_library(b, target, "clay");
    library.root_module.addIncludePath(source.path("."));
    library.root_module.addCSourceFile(
        .{ .file = b.path("ui/ymui/clay.c"), .flags = &.{"-std=c11"} },
    );
    module.linkLibrary(library);
    const licence = b.addInstallFile(source.path("LICENSE.md"), "share/licenses/clay/LICENSE.md");
    b.getInstallStep().dependOn(&licence.step);
}

/// The licences of the theme palettes (ui/ymui/themes.zig), in licenses/: both front ends
/// install them. tools/release/plan.zig lists them too.
/// The main thread stack of the GUI on Windows (reserved; Windows commits it on use).
const GUI_WINDOWS_STACK_BYTES = 64 << 20;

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

/// The fixture paths of `test_options`: binaries and libraries the tests start or load.
const FIXTURE_NAMES = [_][]const u8{
    "fake_lsp",
    "fake_mcp",
    "fake_claude",
    "custom_wire_native",
    "provider_fixture",
    "plugin_marker_fixture",
    "hello_c",
    "fake_fff",
    "fake_rg",
    "fake_backend",
};

/// The files of tools/gate whose tests `zig build test` runs; each but common is a program.
const GATE_TEST_ROOTS = [_][]const u8{
    "common",
    "disk",
    "conformance",
    "doc_check",
    "primitives",
    "smoke",
    "headless_check",
    "gate",
    "triage",
    "restart",
};

fn gate_module(b: *std.Build, name: []const u8) *std.Build.Module {
    const module = b.createModule(.{
        .root_source_file = b.path(b.fmt("tools/gate/{s}.zig", .{name})),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    // The smoke and the headless check guard their private roots (each path they write or
    // remove) like the servers do.
    if (std.mem.eql(u8, name, "disk") or std.mem.eql(u8, name, "gate")) {
        if (b.graph.host.result.os.tag != .windows) module.link_libc = true;
    }
    if (std.mem.eql(u8, name, "triage") or std.mem.eql(u8, name, "gate")) {
        module.addImport("failure_lines", b.createModule(.{
            .root_source_file = b.path("server/src/harness/failure_lines.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }));
    }
    if (std.mem.eql(u8, name, "restart")) {
        const state_paths = b.createModule(.{
            .root_source_file = b.path("shared/state_paths.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        });
        const host_safe_root = b.createModule(.{
            .root_source_file = b.path("shared/safe_root.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
            .link_libc = true,
            .imports = &.{.{ .name = "state_paths", .module = state_paths }},
        });
        const restart_client = b.createModule(.{
            .root_source_file = b.path("ui/client/root.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
            .imports = &.{.{ .name = "safe_root", .module = host_safe_root }},
        });
        const client_test_opts = b.addOptions();
        client_test_opts.addOption([]const u8, "ymir_server", "");
        restart_client.addOptions("test_options", client_test_opts);
        const client_build_opts = b.addOptions();
        client_build_opts.addOption([]const u8, "build_id", "dev");
        client_build_opts.addOption([]const u8, "version", "dev");
        const wire_hash = std.hash.Fnv1a_64.hash(@embedFile("docs/api/schema-v1.json"));
        client_build_opts.addOption([]const u8, "wire_id", b.fmt("{x:0>16}", .{wire_hash}));
        restart_client.addOptions("build_options", client_build_opts);
        module.addImport("ymir_client", restart_client);
        module.link_libc = true;
    }
    const smoke = std.mem.eql(u8, name, "smoke");
    const headless = std.mem.eql(u8, name, "headless_check");
    if (smoke or headless) {
        const state_paths = b.createModule(.{
            .root_source_file = b.path("shared/state_paths.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        });
        module.addImport("safe_root", b.createModule(.{
            .root_source_file = b.path("shared/safe_root.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
            .link_libc = true,
            .imports = &.{.{ .name = "state_paths", .module = state_paths }},
        }));
        module.link_libc = true;
        if (headless) {
            const sqlite = b.createModule(.{
                .root_source_file = b.path("shared/sqlite.zig"),
                .target = b.graph.host,
                .optimize = .Debug,
                .link_libc = true,
            });
            sqlite.linkSystemLibrary("sqlite3", .{});
            const state_db = b.createModule(.{
                .root_source_file = b.path("shared/store.zig"),
                .target = b.graph.host,
                .optimize = .Debug,
                .imports = &.{.{ .name = "sqlite", .module = sqlite }},
            });
            module.addImport("state_db", state_db);
        }
    }
    // The smoke drives ymir-tui in a pseudo terminal with the clients' terminal model.
    if (smoke) {
        const pty = b.createModule(.{
            .root_source_file = b.path("shared/pty.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
            .link_libc = true,
        });
        if (b.graph.host.result.os.tag != .windows) {
            const ghostty = b.dependency("ghostty", .{
                .target = b.graph.host,
                .optimize = .Debug,
                .simd = false,
            });
            pty.addImport("ghostty-vt", ghostty.module("ghostty-vt"));
        }
        module.addImport("pty", pty);
    }
    return module;
}

/// A run of the gate program tools/gate/NAME.zig, built for this machine, from the repository
/// root. It needs no installed ymir and no ymir-server as a script host.
fn gate_run(b: *std.Build, name: []const u8) *std.Build.Step.Run {
    const exe = b.addExecutable(.{ .name = name, .root_module = gate_module(b, name) });
    const run = b.addRunArtifact(exe);
    run.setCwd(b.path("."));
    run.has_side_effects = true;
    return run;
}

/// The project tool programs tools/NAME.zig: `zig build check` compiles each one with its
/// tests, and `zig build test` runs the tests.
const TOOL_ROOTS = [_][]const u8{
    "plugin_check",
    "test_times",
    "test_repeat",
    "test_shards",
    "test_impact",
    "gui_pacing_probe",
    "gui_scroll_probe",
    "p0_driver",
    "gui_idle",
    "bench_arm",
    "codemode_bench",
    "hostlink_probe",
    "backend_conformance",
    "icon_glyphs",
    "diff_lint",
    "repo_lint",
    "verify_table",
    "merge_plan",
    "branch_ledger",
};

/// The tools that start a host: they check their private root with shared/safe_root.zig.
const SAFE_ROOT_TOOLS = [_][]const u8{
    "test_shards",
    "p0_driver",
    "gui_idle",
    "hostlink_probe",
};

fn tool_module(b: *std.Build, name: []const u8) *std.Build.Module {
    const module = b.createModule(.{
        .root_source_file = b.path(b.fmt("tools/{s}.zig", .{name})),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    for (SAFE_ROOT_TOOLS) |tool| {
        if (!std.mem.eql(u8, tool, name)) continue;
        const state_paths = b.createModule(.{
            .root_source_file = b.path("shared/state_paths.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        });
        module.addImport("safe_root", b.createModule(.{
            .root_source_file = b.path("shared/safe_root.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
            .link_libc = true,
            .imports = &.{.{ .name = "state_paths", .module = state_paths }},
        }));
    }
    // The idle check resizes the app window through the macOS AX API.
    if (std.mem.eql(u8, name, "gui_idle") and b.graph.host.result.os.tag == .macos) {
        module.linkFramework("ApplicationServices", .{});
        module.linkFramework("CoreFoundation", .{});
    }
    // The host link probe and branch ledger read project.db with the server's SQLite module.
    if (std.mem.eql(u8, name, "hostlink_probe") or std.mem.eql(u8, name, "branch_ledger")) {
        const sqlite = b.createModule(.{
            .root_source_file = b.path("shared/sqlite.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
            .link_libc = true,
        });
        link_sqlite(b, &.{sqlite}, b.graph.host);
        module.addImport("sqlite", sqlite);
    }
    return module;
}

/// The tool program tools/NAME.zig, built for this machine.
fn tool_exe(b: *std.Build, name: []const u8) *std.Build.Step.Compile {
    return b.addExecutable(.{ .name = name, .root_module = tool_module(b, name) });
}

/// A grammar built into the binary: its build.zig.zon dependency, the folder of its
/// `parser.c` and whether it has a `scanner.c`. server/src/syntax/grammars.zig lists the same ids.
const BuiltinGrammar = struct {
    dependency: []const u8,
    src: []const u8,
    scanner: bool,
    local_highlights: ?[]const u8 = null,
    local_root: ?[]const u8 = null,
    /// The highlight query's path in the package.
    highlights: []const u8 = HIGHLIGHTS_PATH,
};

/// The default highlight query: `queries/highlights.scm` of its package,
/// embedded as `<dependency>_highlights` (server/src/syntax/grammars.zig).
const HIGHLIGHTS_PATH = "queries/highlights.scm";

const BUILTIN_GRAMMARS = [_]BuiltinGrammar{
    .{
        .dependency = "grammar_odin",
        .src = "src",
        .scanner = true,
        .local_highlights = "server/src/syntax/queries/odin/highlights.scm",
    },
    .{ .dependency = "grammar_lua", .src = "src", .scanner = true },
    .{ .dependency = "grammar_go", .src = "src", .scanner = false },
    .{ .dependency = "grammar_rust", .src = "src", .scanner = true },
    .{ .dependency = "grammar_cpp", .src = "src", .scanner = true },
    .{ .dependency = "grammar_java", .src = "src", .scanner = false },
    .{ .dependency = "grammar_csharp", .src = "src", .scanner = true },
    .{ .dependency = "grammar_ruby", .src = "src", .scanner = true },
    .{ .dependency = "grammar_php", .src = "php/src", .scanner = true },
    .{ .dependency = "grammar_zig", .src = "src", .scanner = false },
    .{ .dependency = "grammar_yaml", .src = "src", .scanner = true },
    .{
        .dependency = "grammar_c",
        .src = "src",
        .scanner = false,
        .local_root = "server/vendor/tree_sitter/c",
    },
    .{ .dependency = "grammar_python", .src = "src", .scanner = true },
    .{ .dependency = "grammar_json", .src = "src", .scanner = false },
    .{
        .dependency = "grammar_markdown",
        .src = "tree-sitter-markdown/src",
        .scanner = true,
        .highlights = "tree-sitter-markdown/queries/highlights.scm",
    },
    .{ .dependency = "grammar_bash", .src = "src", .scanner = true },
    .{
        .dependency = "grammar_javascript",
        .src = "src",
        .scanner = true,
        .local_root = "server/vendor/tree_sitter/javascript",
    },
    .{
        .dependency = "grammar_typescript",
        .src = "typescript/src",
        .scanner = true,
        .local_root = "server/vendor/tree_sitter/typescript",
    },
    .{
        .dependency = "grammar_tsx",
        .src = "tsx/src",
        .scanner = true,
        .local_root = "server/vendor/tree_sitter/typescript",
    },
    .{ .dependency = "grammar_toml", .src = "src", .scanner = true },
    .{ .dependency = "grammar_html", .src = "src", .scanner = true },
    .{ .dependency = "grammar_css", .src = "src", .scanner = true },
    .{ .dependency = "grammar_dockerfile", .src = "src", .scanner = true },
    .{ .dependency = "grammar_make", .src = "src", .scanner = false },
    .{
        .dependency = "grammar_gitignore",
        .src = "src",
        .scanner = false,
        // The repository has no highlight query: the reference's pinned query (ORIGIN.md there).
        .local_highlights = "server/src/syntax/queries/gitignore/highlights.scm",
    },
    .{ .dependency = "grammar_gitattributes", .src = "src", .scanner = false },
    .{ .dependency = "grammar_gitconfig", .src = "src", .scanner = false },
};

/// The tree-sitter runtime (`src/lib.c` of the published 0.27.1 crate, without
/// TREE_SITTER_FEATURE_WASM: no wasm grammars) and the built-in grammars, in one static library.
/// The sources are pinned by their build.zig.zon hashes.
fn link_tree_sitter(
    b: *std.Build,
    modules: []const *std.Build.Module,
    target: std.Build.ResolvedTarget,
) void {
    const runtime = b.dependency("tree_sitter", .{});
    const library = c_library(b, target, "tree_sitter");
    library.root_module.addIncludePath(runtime.path("src"));
    library.root_module.addIncludePath(runtime.path("include"));
    library.root_module.addCSourceFile(.{
        .file = runtime.path("src/lib.c"),
        .flags = &.{ "-std=c11", "-D_DEFAULT_SOURCE", "-D_BSD_SOURCE", "-D_DARWIN_C_SOURCE" },
    });
    for (modules) |module| module.linkLibrary(library);
    // One library per grammar: each one includes its own `tree_sitter/*.h` from its source folder.
    for (BUILTIN_GRAMMARS) |grammar| {
        const source = if (grammar.local_root) |root|
            b.path(root)
        else
            b.dependency(grammar.dependency, .{}).path("");
        const grammar_library = c_library(b, target, grammar.dependency);
        grammar_library.root_module.addIncludePath(source.path(b, grammar.src));
        grammar_library.root_module.addCSourceFile(.{
            .file = source.path(b, b.fmt("{s}/parser.c", .{grammar.src})),
            .flags = &.{"-std=c11"},
        });
        if (grammar.scanner) grammar_library.root_module.addCSourceFile(.{
            .file = source.path(b, b.fmt("{s}/scanner.c", .{grammar.src})),
            .flags = &.{"-std=c11"},
        });
        const highlights = if (grammar.local_highlights) |path|
            b.path(path)
        else
            source.path(b, grammar.highlights);
        for (modules) |module| {
            module.linkLibrary(grammar_library);
            module.addAnonymousImport(b.fmt("{s}_highlights", .{grammar.dependency}), .{
                .root_source_file = highlights,
            });
        }
    }
}

const StbPng = struct {
    module: *std.Build.Module,
    library: *std.Build.Step.Compile,
};

/// The image codec shared by server read_image and ui/app Images: stb_image v2.32,
/// stb_image_resize2 v2.50 and stb_image_write v1.18 (server/vendor/stb/ORIGIN.md), in one
/// static library with PNG and JPEG decoders only.
fn link_stb_png(
    b: *std.Build,
    modules: []const *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) StbPng {
    const header = b.addTranslateC(.{
        .root_source_file = b.path("server/src/agent/stb_png.h"),
        .target = target,
        .optimize = optimize,
    });
    header.addIncludePath(b.path("server/vendor/stb"));
    const stb_png = header.createModule();
    const library = c_library(b, target, "stb_png");
    library.root_module.addIncludePath(b.path("server/vendor/stb"));
    library.root_module.addCSourceFile(.{
        .file = b.path("server/src/agent/stb_png.c"),
        .flags = &.{"-std=c11"},
    });
    for (modules) |module| {
        module.addImport("stb_png", stb_png);
        module.linkLibrary(library);
    }
    return .{ .module = stb_png, .library = library };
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
            // The runtime and the generated parsers are tested upstream; an optimized build keeps
            // the server's debug tests fast.
            .optimize = .ReleaseFast,
            .link_libc = true,
        }),
    });
}

/// macOS links the system SQLite (the SDK's library), so A/B runs against other builds on the
/// same machine measure the same library. Linux and Windows compile the official amalgamation
/// of the same release (build.zig.zon), so every target has the same SQLite features.
fn link_sqlite(
    b: *std.Build,
    modules: []const *std.Build.Module,
    target: std.Build.ResolvedTarget,
) void {
    if (target.result.os.tag == .macos) {
        // Zig searches the SDK only for the native target. The SDK's libsqlite3.tbd covers
        // x86_64 and arm64, so a release for the other Mac CPU links the same library.
        const sdk = if (target.query.isNative())
            null
        else
            std.zig.system.darwin.getSdk(b.allocator, b.graph.io, &target.result);
        for (modules) |module| {
            if (sdk) |path| {
                module.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ path, "usr/lib" }) });
            }
            module.linkSystemLibrary("sqlite3", .{});
        }
        return;
    }
    const source = b.lazyDependency("sqlite", .{}) orelse return;
    const library = b.addLibrary(.{
        .name = "sqlite3",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            // SQLite is tested upstream; an optimized build keeps the server's debug tests fast.
            .optimize = .ReleaseFast,
            .link_libc = true,
        }),
    });
    library.root_module.addCSourceFile(.{
        .file = source.path("sqlite3.c"),
        .flags = &.{
            // Serialized mode: connections open with SQLITE_OPEN_FULLMUTEX anyway.
            "-DSQLITE_THREADSAFE=1",
            // The project search index is an FTS5 table.
            "-DSQLITE_ENABLE_FTS5",
            // The server loads no SQLite extension; this also drops the libdl dependency.
            "-DSQLITE_OMIT_LOAD_EXTENSION",
        },
    });
    for (modules) |module| module.linkLibrary(library);
}
