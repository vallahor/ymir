const std = @import("std");
const impact = @import("tools/test_impact.zig");
const Version = @import("shared/Version.zig");
/// The mistakes in a route tree and the compile error of each.
const ROUTE_ERRORS: []const struct { case: []const u8, message: []const u8 } =
    @import("ui/ymui/titan/route/wrong_pages.zon");

pub const UiMode = enum {
    none,
    tui,
    gui,
    both,

    pub fn has_tui(self: UiMode) bool {
        return switch (self) {
            .tui, .both => true,
            .none, .gui => false,
        };
    }

    pub fn has_gui(self: UiMode) bool {
        return switch (self) {
            .gui, .both => true,
            .none, .tui => false,
        };
    }

    pub fn has_any(self: UiMode) bool {
        return self != .none;
    }
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // Debug is the default because it compiles fastest. Use -Doptimize=ReleaseFast for
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Strip debug information from the binaries");
    // -Dprofile: sampling profilers (sample, xctrace, samply, perf) unwind by frame pointer and
    // name frames from symbols; release modes omit the one and may strip the other.
    const profile = b.option(bool, "profile", "Keep frame pointers and symbols for " ++
        "sampling/flamegraph profiling") orelse false;
    const omit_frame_pointer: ?bool = if (profile) false else null;
    // An explicit -Dstrip wins; else a profile build keeps its symbols.
    const profile_strip: ?bool = if (profile) strip orelse false else strip;
    const base = b.option([]const u8, "base", "test_impact: compare BASE...HEAD (e.g. main)");
    const selected: impact.Selection = if (base) |ref|
        impact.changed_roots(b, ref)
    else
        .{ .roots = impact.Roots.empty };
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
    const ui_opt = b.option(
        UiMode,
        "ui",
        "UI targets: none, tui, gui, or both (default: tui)",
    );
    const ui_mode: UiMode = ui_opt orelse .tui;
    const fixtures = b.option(
        bool,
        "fixtures",
        "Build ymir-server and fake-* test fixtures for test_server (default: true)",
    ) orelse true;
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

    // The native plugin ABI: Zig C-ABI declarations matching sdk/plugin/ymir_plugin.h.
    const plugin_header = b.createModule(.{
        .root_source_file = b.path("sdk/plugin/ymir_plugin.zig"),
        .target = target,
        .optimize = optimize,
    });
    // The executables and tests share the server sources, imports and C libraries.
    var server_options: std.Build.Module.CreateOptions = .{
        .root_source_file = b.path("server/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .omit_frame_pointer = omit_frame_pointer,
    };
    const server = b.addModule("ymir_server", server_options);
    const server_test = b.createModule(server_options);
    server_options.optimize = .ReleaseSafe;
    const conformance_server = b.createModule(server_options);
    const modules = [_]*std.Build.Module{ server, server_test, conformance_server };
    for (modules) |module| {
        if (target.result.os.tag == .macos) {
            module.linkFramework("IOKit", .{});
            module.linkFramework("CoreFoundation", .{});
        }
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
    const vt = b.addModule("vt", .{
        .root_source_file = b.path("shared/vt/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const pty = b.addModule("pty", .{
        .root_source_file = b.path("shared/pty.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    if (target.result.os.tag != .windows) {
        pty.addImport("vt", vt);
    }
    for (modules) |module| module.addImport("pty", pty);
    const version_module = b.addModule("ymir_version", .{
        .root_source_file = b.path("shared/Version.zig"),
        .target = target,
        .optimize = optimize,
    });
    for (modules) |module| module.addImport("ymir_version", version_module);
    server.addOptions("test_options", no_fixture_options);
    server_test.addOptions("test_options", if (fixtures) fixture_options else no_fixture_options);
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
    const markdown_fence = b.addModule("markdown_fence", .{
        .root_source_file = b.path("shared/markdown_fence.zig"),
        .target = target,
        .optimize = optimize,
    });
    for (modules) |module| {
        module.addImport("markdown_fence", markdown_fence);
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
    const syntax_rules = create_syntax_rules_module(b, optimize);
    if (target.query.isNative()) {
        link_tree_sitter(b, &.{ server, server_test, conformance_server, syntax_rules }, target);
    } else {
        link_tree_sitter(b, &modules, target);
        link_tree_sitter(b, &.{syntax_rules}, b.graph.host);
    }
    const ast_lint_mod = b.createModule(.{
        .root_source_file = b.path("tools/ast_lint.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "syntax_rules", .module = syntax_rules }},
    });
    const ast_lint_exe = b.addExecutable(.{ .name = "ast_lint", .root_module = ast_lint_mod });
    _ = link_stb_png(b, &modules, target, optimize);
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
            .strip = profile_strip,
            .omit_frame_pointer = omit_frame_pointer,
            .imports = &.{.{ .name = "ymir_server", .module = server }},
        }),
    });
    const install_server = b.addInstallArtifact(exe, .{});
    b.getInstallStep().dependOn(&install_server.step);
    const fff_install = fff_library(b, target.result);
    if (fff_install) |step| b.getInstallStep().dependOn(step);
    fixture_options.addOptionPath("runner_exe", exe.getEmittedBin());
    no_fixture_options.addOption([]const u8, "runner_exe", "");
    const run_step = b.step(
        "run",
        "Install to zig-out/bin and run (gui|tui|server; gui/tui server restarts host)",
    );
    const run_bin = b.addRunArtifact(tool_exe(b, "run_bin"));
    run_bin.addDirectoryArg(.{ .relative = .{ .base = .install_bin, .sub_path = "" } });
    run_bin.addPassthruArgs();
    run_bin.has_side_effects = true;
    run_bin.step.dependOn(b.getInstallStep());
    run_step.dependOn(&run_bin.step);

    const server_tests = b.addTest(.{ .root_module = server_test });
    const test_step = b.step("test", "Run the tests");
    // TV2 can pass this same binary to its shard driver without another test compile.
    const server_bin = server_tests.getEmittedBin();
    b.addNamedLazyPath("server_tests", server_bin);
    const count = b.option(u8, "shards", "Server test concurrency (1..16, default 4)") orelse 4;
    const seed = b.option(u32, "shard_seed", "Server test seed (default 0)") orelse 0;
    const shards_exe = tool_exe(b, "test_shards");
    const shards = add_sharded_run(b, shards_exe, server_bin, count, seed, "tsv", test_filters);
    b.step("test_shards", "Run one server binary in isolated shards").dependOn(&shards.step);
    const shards_zig = add_sharded_run(b, shards_exe, server_bin, count, seed, "zig", &.{});
    const server_run = b.addRunArtifact(server_tests);
    test_step.dependOn(&server_run.step);
    const safe_root_tests = b.addTest(.{ .root_module = safe_root });
    test_step.dependOn(&b.addRunArtifact(safe_root_tests).step);
    const pty_tests = b.addTest(.{ .root_module = pty });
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
    // The generated Titan API index and component registry (tools/titan_index.zig) must match
    // the sources: `zig build titan_index` writes them, `doc_check` fails when they are stale.
    const titan_index_exe = tool_exe(b, "titan_index");
    const titan_index_check = b.addRunArtifact(titan_index_exe);
    titan_index_check.addArg("--check");
    titan_index_check.setCwd(b.path("."));
    titan_index_check.has_side_effects = true;
    // `zig build workflow_check`: the static check and seeded fuzz of every project and bundled
    // workflow (`ymir-server workflow check --all`): no model, no process, no write.
    const workflow_check = b.addRunArtifact(exe);
    workflow_check.addArgs(&.{ "workflow", "check", "--all" });
    workflow_check.setCwd(b.path("."));
    workflow_check.has_side_effects = true;
    b.step("workflow_check", "Check and fuzz every project and bundled workflow")
        .dependOn(&workflow_check.step);
    const doc_check_step = b.step("doc_check", "Check the public docs");
    doc_check_step.dependOn(&doc_check.step);
    doc_check_step.dependOn(&titan_index_check.step);
    const titan_index_run = b.addRunArtifact(titan_index_exe);
    titan_index_run.setCwd(b.path("."));
    titan_index_run.has_side_effects = true;
    titan_index_run.addPassthruArgs();
    b.step("titan_index", "Write docs/titan/api-index.md and component-registry.md (-- --check)")
        .dependOn(&titan_index_run.step);
    // `zig build compare_scenes -- --baseline DIR --current DIR --out DIR`: exit 0 pass,
    // 1 visual regression, 2 cannot compare (tools/compare_scenes.zig).
    const compare_scenes_run = b.addRunArtifact(tool_exe(b, "compare_scenes"));
    compare_scenes_run.setCwd(b.path("."));
    compare_scenes_run.addPassthruArgs();
    compare_scenes_run.has_side_effects = true;
    b.step("compare_scenes", "Compare two render_scenes runs (--baseline --current --out after --)")
        .dependOn(&compare_scenes_run.step);
    // `zig build ui_inspect_mcp -- [--socket PATH]`: the stdio MCP bridge to the live driver.
    const ui_inspect_run = b.addRunArtifact(tool_exe(b, "ui_inspect_mcp"));
    ui_inspect_run.addPassthruArgs();
    ui_inspect_run.has_side_effects = true;
    b.step("ui_inspect_mcp", "Run the stdio MCP bridge to the debug live-window driver")
        .dependOn(&ui_inspect_run.step);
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
    // `zig build p0_driver -Doptimize=ReleaseFast`: the P1 process driver on this build's
    // server, which also runs the fake provider (docs/metrics/p0.md).
    const p0_driver = b.addRunArtifact(tool_exe(b, "p0_driver"));
    p0_driver.addArtifactArg(exe);
    p0_driver.addArtifactArg(exe);
    p0_driver.has_side_effects = true;
    b.step("p0_driver", "Run the P1 process driver on this build's server")
        .dependOn(&p0_driver.step);
    // `zig build bench_arm -- DIR | --clean DIR`: the Zig server arm of the bench runner. The
    // tool installs this checkout, Debug, with `--prefix DIR`.
    const bench_arm = b.addRunArtifact(tool_exe(b, "bench_arm"));
    bench_arm.setCwd(b.path("."));
    bench_arm.setEnvironmentVariable("ZIG", b.graph.zig_exe);
    bench_arm.addPassthruArgs();
    bench_arm.has_side_effects = true;
    b.step("bench_arm", "Make a bench arm dir (DIR, or --clean DIR, after --)")
        .dependOn(&bench_arm.step);
    // `zig build bench_orchestration -- plan|score|compare ...`: orchestration fine-tuning
    // benchmark harness (A0-A4, T1-T4).
    const bench_orchestration = b.addRunArtifact(tool_exe(b, "orchestration_bench"));
    bench_orchestration.setCwd(b.path("."));
    bench_orchestration.addPassthruArgs();
    bench_orchestration.has_side_effects = true;
    b.step("bench_orchestration", "Run the orchestration fine-tuning benchmark harness")
        .dependOn(&bench_orchestration.step);
    // `zig build codemode_bench -Doptimize=ReleaseFast -- BASE_BIN [REPS]`: the codemode chunks
    // on this build's server and on the BASE_BIN evaluator, timed per process.
    const codemode_bench = b.addRunArtifact(tool_exe(b, "codemode_bench"));
    codemode_bench.setCwd(b.path("."));
    codemode_bench.addArtifactArg(exe);
    codemode_bench.addPassthruArgs();
    codemode_bench.has_side_effects = true;
    b.step("codemode_bench", "Time the codemode chunks against BASE_BIN (BASE_BIN [REPS] after --)")
        .dependOn(&codemode_bench.step);
    // `zig build codemode_eval -- ...`: reusable cross-project codemode validation & prompt stats.
    const codemode_eval_mod = tool_module(b, "codemode_eval");
    codemode_eval_mod.addImport("ymir_server", server);
    const codemode_eval_exe = b.addExecutable(.{ .name = "codemode_eval", .root_module = codemode_eval_mod });
    const codemode_eval = b.addRunArtifact(codemode_eval_exe);
    codemode_eval.setCwd(b.path("."));
    codemode_eval.addPassthruArgs();
    codemode_eval.has_side_effects = true;
    b.step("codemode_eval", "Run reusable cross-project codemode eval & prompt payload stats")
        .dependOn(&codemode_eval.step);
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
            "zig-out/bin or ymir-gate/current)" },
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
    const data_helpers_bench_mod = b.createModule(.{
        .root_source_file = b.path("server/src/data_helpers_bench.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const data_helpers_bench = b.addExecutable(.{
        .name = "data-helpers-bench",
        .root_module = data_helpers_bench_mod,
    });
    const data_helpers_bench_run = b.addRunArtifact(data_helpers_bench);
    data_helpers_bench_run.addPassthruArgs();
    data_helpers_bench_run.setCwd(b.path("."));
    b.step(
        "bench_data_helpers",
        "Run the codemode data_helpers bench (REPS and ROWS after --)",
    ).dependOn(&data_helpers_bench_run.step);
    const query_db_bench_mod = b.createModule(.{
        .root_source_file = b.path("server/src/query_db_bench.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    if (target.result.os.tag == .macos) {
        query_db_bench_mod.linkFramework("IOKit", .{});
        query_db_bench_mod.linkFramework("CoreFoundation", .{});
    }
    query_db_bench_mod.addOptions("build_options", options);
    query_db_bench_mod.addImport("ymir_plugin_h", plugin_header);
    query_db_bench_mod.addImport("sqlite", sqlite);
    query_db_bench_mod.addImport("ymir_version", version_module);
    query_db_bench_mod.addImport("state_paths", state_paths);
    query_db_bench_mod.addImport("safe_root", safe_root);
    query_db_bench_mod.addImport("markdown_fence", markdown_fence);
    query_db_bench_mod.addImport("state_db", state_db);
    link_tree_sitter(b, &.{query_db_bench_mod}, target);
    const query_db_bench = b.addExecutable(.{
        .name = "query-db-bench",
        .root_module = query_db_bench_mod,
    });
    const query_db_bench_run = b.addRunArtifact(query_db_bench);
    query_db_bench_run.addPassthruArgs();
    query_db_bench_run.setCwd(b.path("."));
    query_db_bench_run.has_side_effects = true;
    b.step(
        "bench_query_db",
        "Profile repo_query (symbols/files) and sqlite session reads (REPS [SESSION_DB] after --)",
    ).dependOn(&query_db_bench_run.step);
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
    const check = b.step("check", "Type check the server, selected UI, tools, and tests");
    const check_clients = b.step(
        "check_clients",
        "Type check selected UI client(s), their tests, and tools without ymir-server",
    );
    const repo_lint_exe = tool_exe(b, "repo_lint");
    const repo_lint_run = b.addRunArtifact(repo_lint_exe);
    repo_lint_run.addPassthruArgs();
    repo_lint_run.setCwd(b.path("."));
    repo_lint_run.has_side_effects = true;
    const repo_lint_step = b.step(
        "repo_lint",
        "Check tracked scripts, Lua embeds, forbidden words, and Zig function names",
    );
    repo_lint_step.dependOn(&repo_lint_run.step);
    add_repo_lint_check(b, repo_lint_exe, check, check_lint_paths(ui_mode));
    if (ui_mode.has_any()) {
        add_repo_lint_check(b, repo_lint_exe, check_clients, client_lint_paths(ui_mode));
    }
    // The UI layer import directions (docs/design/levi.md section 1.2): a static scan of ui/
    // with no SDL, so `check` runs it in each -Dui mode (tools/layer_lint.zig).
    const layer_lint_exe = tool_exe(b, "layer_lint");
    const layer_check = b.addRunArtifact(layer_lint_exe);
    layer_check.addArg("ui");
    layer_check.setCwd(b.path("."));
    layer_check.has_side_effects = true;
    b.step("layer_check", "Check the UI layer import directions and list tracked imports")
        .dependOn(&layer_check.step);
    const layer_check_quiet = b.addRunArtifact(layer_lint_exe);
    layer_check_quiet.addArgs(&.{ "--quiet", "ui" });
    layer_check_quiet.setCwd(b.path("."));
    layer_check_quiet.has_side_effects = true;
    check.dependOn(&layer_check_quiet.step);
    if (ui_mode.has_any()) check_clients.dependOn(&layer_check_quiet.step);
    // Levi is pure Zig: its tests build with no renderer in each -Dui mode. The GUI core
    // imports this module, and `gui_test` shares the one test run.
    const levi = b.createModule(.{
        .root_source_file = b.path("ui/ymui/levi/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const levi_test_run = b.addRunArtifact(b.addTest(.{ .root_module = levi }));
    test_step.dependOn(&levi_test_run.step);
    check.dependOn(&b.addTest(.{ .root_module = levi }).step);
    check.dependOn(&check_exe.step);
    check.dependOn(&check_tests.step);
    const version_tests = b.addTest(.{ .root_module = version_module });
    test_step.dependOn(&b.addRunArtifact(version_tests).step);
    check.dependOn(&b.addTest(.{ .root_module = version_module }).step);
    for (GATE_TEST_ROOTS) |name| {
        const module = gate_module(b, name);
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{
            .root_module = module,
        })).step);
        check.dependOn(&b.addTest(.{ .root_module = module }).step);
        if (!std.mem.eql(u8, name, "common")) {
            check.dependOn(&b.addExecutable(.{ .name = name, .root_module = module }).step);
        }
    }
    for (TOOL_ROOTS) |name| {
        const module = tool_module(b, name);
        const tool_test_run = b.addRunArtifact(b.addTest(.{ .root_module = module }));
        test_step.dependOn(&tool_test_run.step);
        check.dependOn(&b.addTest(.{ .root_module = module }).step);
        check.dependOn(&b.addExecutable(.{ .name = name, .root_module = module }).step);
    }
    // `codemode_eval` imports this suite, so it has tests and no program.
    const eval_oss_tests = b.addTest(.{ .root_module = tool_module(b, "codemode_eval_oss") });
    test_step.dependOn(&b.addRunArtifact(eval_oss_tests).step);
    check.dependOn(&eval_oss_tests.step);
    const package_gui_run = b.addRunArtifact(tool_exe(b, "package_gui"));
    package_gui_run.addPassthruArgs();
    package_gui_run.setCwd(b.path("."));
    package_gui_run.has_side_effects = true;
    b.step(
        "package_gui",
        "Package ymir-gui for macOS, Windows, or Linux (flags after --)",
    ).dependOn(&package_gui_run.step);
    const compile_shaders_run = b.addRunArtifact(tool_exe(b, "compile_shaders"));
    compile_shaders_run.addPassthruArgs();
    compile_shaders_run.setCwd(b.path("."));
    compile_shaders_run.has_side_effects = true;
    b.step(
        "compile_shaders",
        "Check or compile GUI SDF shaders (MSL, SPIR-V, DXIL; flags after --)",
    ).dependOn(&compile_shaders_run.step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = ast_lint_mod,
    })).step);
    check.dependOn(&b.addTest(.{ .root_module = ast_lint_mod }).step);
    check.dependOn(&ast_lint_exe.step);
    add_ui(b, .{
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .ui_mode = ui_mode,
        .test_step = test_step,
        .check = check,
        .check_clients = check_clients,
        .server = server,
        .server_exe = exe,
        .install_server = install_server,
        .fff_install = fff_install,
        .conformance_exe = conformance_exe,
        .build_id = build_id,
        .version = version,
        .state_db = state_db,
        .sqlite = sqlite,
        .state_paths = state_paths,
        .safe_root = safe_root,
        .markdown_fence = markdown_fence,
        .pty = pty,
        .levi = levi,
        .levi_test_run = &levi_test_run.step,
    });
    add_release(b, .{
        .target = target,
        .version = version,
        .repo = release_repo,
        .test_step = test_step,
        .check = check,
    });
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
    // `zig build test_repeat [-Dfilter=NAME] [-Dcount=N]`: repeat each matching test N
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
        impact.attach(b, step, runs, .initOne(root), driver, test_filters);
    }
    // Pure-leaf inner-loop server test steps: compile without tree-sitter, stb, pty, or fixtures.
    const leaf_server_tests = [_]struct {
        step: []const u8,
        path: []const u8,
        desc: []const u8,
        needs_pty: bool = false,
        needs_tree_sitter: bool = false,
    }{
        .{
            .step = "test_server_lua",
            .path = "server/src/test_lua.zig",
            .desc = "Fast leaf tests: Lua 5.4 VM, regex engine, and script runner",
            .needs_pty = true,
        },
        .{
            .step = "test_server_foundation",
            .path = "server/src/test_foundation.zig",
            .desc = "Fast leaf tests: wire, SQLite store, spend, vault, platform, process, loop",
        },
        .{
            .step = "test_server_providers",
            .path = "server/src/test_providers.zig",
            .desc = "Fast leaf tests: provider adapters, SSE/stream parsers, usage, and goldens",
        },
        .{
            .step = "test_server_syntax",
            .path = "server/src/test_syntax.zig",
            .desc = "Fast leaf tests: tree-sitter grammars, AST rules, highlighting, and census",
            .needs_tree_sitter = true,
        },
    };
    for (leaf_server_tests) |leaf| {
        const mod = b.createModule(.{
            .root_source_file = b.path(leaf.path),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .omit_frame_pointer = omit_frame_pointer,
        });
        if (target.result.os.tag == .macos) {
            mod.linkFramework("IOKit", .{});
            mod.linkFramework("CoreFoundation", .{});
        }
        mod.addOptions("build_options", options);
        mod.addOptions("test_options", no_fixture_options);
        mod.addAnonymousImport(
            "wire_schema",
            .{ .root_source_file = b.path("docs/api/schema-v1.json") },
        );
        mod.addImport("ymir_version", version_module);
        mod.addImport("state_paths", state_paths);
        mod.addImport("safe_root", safe_root);
        mod.addImport("markdown_fence", markdown_fence);
        mod.addImport("state_db", state_db);
        mod.addImport("sqlite", sqlite);
        if (leaf.needs_pty) mod.addImport("pty", pty);
        if (leaf.needs_tree_sitter) link_tree_sitter(b, &.{mod}, target);
        const leaf_bin = b.addTest(.{ .root_module = mod });
        const leaf_run = b.addRunArtifact(leaf_bin);
        const leaf_step = b.step(leaf.step, leaf.desc);
        impact.attach_runs(b, leaf_step, &.{leaf_run}, driver, test_filters);
        check.dependOn(&b.addTest(.{ .root_module = mod }).step);
    }
    const fuzz_lua_mod = b.createModule(.{
        .root_source_file = b.path("server/src/fuzz_lua.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .omit_frame_pointer = omit_frame_pointer,
    });
    if (target.result.os.tag == .macos) {
        fuzz_lua_mod.linkFramework("IOKit", .{});
        fuzz_lua_mod.linkFramework("CoreFoundation", .{});
    }
    fuzz_lua_mod.addOptions("build_options", options);
    fuzz_lua_mod.addOptions("test_options", no_fixture_options);
    fuzz_lua_mod.addImport("ymir_version", version_module);
    fuzz_lua_mod.addImport("state_paths", state_paths);
    fuzz_lua_mod.addImport("safe_root", safe_root);
    fuzz_lua_mod.addImport("state_db", state_db);
    fuzz_lua_mod.addImport("sqlite", sqlite);
    const fuzz_lua_bin = b.addTest(.{ .root_module = fuzz_lua_mod });
    const fuzz_lua_run = b.addRunArtifact(fuzz_lua_bin);
    b.step("fuzz_lua", "Run Lua 5.4 VM and regex fuzz targets (pass --fuzz)").dependOn(&fuzz_lua_run.step);

    const fuzz_cm_bin = b.addTest(.{ .root_module = server });
    const fuzz_cm_run = b.addRunArtifact(fuzz_cm_bin);
    b.step("fuzz_codemode", "Run full server/codemode fuzz targets (pass --fuzz)").dependOn(&fuzz_cm_run.step);
    const server_unit_bin = b.addTest(.{ .root_module = server });
    const server_unit_run = b.addRunArtifact(server_unit_bin);
    const server_unit_step = b.step(
        "test_server_unit",
        "Run server tests without building ymir-server or fake-* fixtures",
    );
    if (test_filters.len == 0 and count > 1) {
        const unit_sharded = add_sharded_run(
            b,
            shards_exe,
            server_unit_bin.getEmittedBin(),
            count,
            seed,
            "zig",
            &.{},
        );
        server_unit_step.dependOn(&unit_sharded.step);
    } else {
        impact.attach_runs(b, server_unit_step, &.{server_unit_run}, driver, test_filters);
    }
    const lane = b.step("test_impact", "Run tests for git diff BASE...HEAD (-Dbase=BASE)");
    if (base != null) {
        switch (selected) {
            .roots => |roots| impact.attach(b, lane, runs, roots, driver, test_filters),
            .empty_diff => |range| lane.dependOn(
                &b.addFail(b.fmt("{s}: EmptyDiff", .{range})).step,
            ),
        }
    } else {
        lane.dependOn(&b.addFail("test_impact needs -Dbase=BASE (e.g. main)").step);
    }
    if (test_filters.len != 0) {
        for ([_][]const u8{ "ui_test", "gui_test", "ui_lint_test" }) |step_name| {
            if (b.package.top_level_steps.get(step_name)) |tls| {
                const step_runs = test_runs(b, &tls.step);
                if (step_runs.len != 0) {
                    tls.step.dependencies.clearRetainingCapacity();
                    impact.attach_runs(b, &tls.step, step_runs, driver, test_filters);
                }
            }
        }
        test_step.dependencies.clearRetainingCapacity();
        impact.attach_runs(b, test_step, runs, driver, test_filters);
    } else if (count > 1) {
        replace_step_dep(test_step, &server_run.step, &shards_zig.step);
        if (b.package.top_level_steps.get("test_server")) |tls| {
            replace_step_dep(&tls.step, &server_run.step, &shards_zig.step);
        }
        replace_step_dep(lane, &server_run.step, &shards_zig.step);
    }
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
    // `zig build ast_lint -- [--root DIR] [--rules-dir DIR] [--quiet] [PATH...]`: evaluates
    // declarative `.ymir/rules/*.zon` AST rules across project files.
    const ast_lint_install = b.addInstallArtifact(ast_lint_exe, .{});
    const ast_lint_run = b.addRunArtifact(ast_lint_exe);
    ast_lint_run.setCwd(b.path("."));
    ast_lint_run.addPassthruArgs();
    ast_lint_run.has_side_effects = true;
    const ast_lint_step = b.step("ast_lint", "Evaluate declarative .ymir/rules/*.zon AST rules");
    ast_lint_step.dependOn(&ast_lint_install.step);
    ast_lint_step.dependOn(&ast_lint_run.step);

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
        "-Dtarget=x86_64-windows",
        b.fmt("-j{d}", .{check_windows_jobs}),
    });
    check_windows.setCwd(b.path("."));
    check_windows.has_side_effects = true;
    b.step("check_windows", "Type check the server, wire client, GUI and tests for Windows")
        .dependOn(&check_windows.step);
}
fn add_sharded_run(
    b: *std.Build,
    shards_exe: *std.Build.Step.Compile,
    test_bin: std.Build.LazyPath,
    count: u8,
    seed: u32,
    format: []const u8,
    filters: []const []const u8,
) *std.Build.Step.Run {
    const run = b.addRunArtifact(shards_exe);
    run.setCwd(b.path("."));
    run.has_side_effects = true;
    run.addFileArg(test_bin);
    run.addArg(b.fmt("{d}", .{count}));
    run.addArg(b.fmt("--seed=0x{x}", .{seed}));
    run.addArg(b.fmt("--format={s}", .{format}));
    run.addArgs(filters);
    return run;
}

fn replace_step_dep(
    step: *std.Build.Step,
    old_dep: *std.Build.Step,
    new_dep: *std.Build.Step,
) void {
    for (step.dependencies.items) |*dep| {
        if (dep.* == old_dep) dep.* = new_dep;
    }
}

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
                if (std.mem.indexOfScalar(*std.Build.Step.Run, runs.items, test_run) == null) {
                    runs.append(b.allocator, test_run) catch @panic("OOM");
                }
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
    repo: []const u8,
    test_step: *std.Build.Step,
    check: *std.Build.Step,
};

/// `zig build release`, `release_dry` and `release_all` (docs/release.md): the release tool
/// (tools/release/main.zig, built for this machine) builds ymir with a nested `zig build` and the
/// release version, then makes OUT/ymir-VERSION-OS-ARCH[-nofff] (the layout of docs/install.md
/// "The release folder"), its SHA256SUMS, the zip beside it and the zip's line in OUT/SHA256SUMS.
fn add_release(b: *std.Build, options: ReleaseOptions) void {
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
    const macos_sign = b.option([]const u8, "release_macos_sign", "Release: macOS codesign " ++
        "identity (Developer ID Application, Apple Development, or '-')");
    const macos_notarize = b.option([]const u8, "release_macos_notarize_profile", "Release: " ++
        "xcrun notarytool keychain profile for macOS archives");
    const windows_sign = b.option([]const u8, "release_windows_sign_thumbprint", "Release: " ++
        "Windows Authenticode certificate SHA-1 thumbprint");
    const windows_ts = b.option([]const u8, "release_windows_timestamp_url", "Release: " ++
        "Windows Authenticode RFC 3161 timestamp server URL");
    const zip_pack_module = b.addModule("zip_pack", .{
        .root_source_file = b.path("server/src/zip_pack.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const release_module = b.createModule(.{
        .root_source_file = b.path("tools/release/main.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
        .imports = &.{
            .{ .name = "zip_pack", .module = zip_pack_module },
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
        if (debug) run.addArg("--debug");
        if (out) |path| run.addArgs(&.{ "--out", path });
        if (jobs) |count| run.addArgs(&.{ "--jobs", b.fmt("{d}", .{count}) });
        if (macos_sign) |id| run.addArgs(&.{ "--macos-sign", id });
        if (macos_notarize) |prof| run.addArgs(&.{ "--macos-notarize-profile", prof });
        if (windows_sign) |sha1| run.addArgs(&.{ "--windows-sign-thumbprint", sha1 });
        if (windows_ts) |url| run.addArgs(&.{ "--windows-timestamp-url", url });
        b.step(@tagName(kind), description).dependOn(&run.step);
    }
}

/// The wire client (`ui/client`) and the unified TUI/CLI binary (`ui/tui`, binary `ymir`).
/// They never import server code: a client talks to the server only through the wire.
/// `zig build ui_test` runs their tests, and `zig build test` runs them too.
const UiOptions = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.lang.OptimizeMode,
    strip: ?bool,
    ui_mode: UiMode,
    test_step: *std.Build.Step,
    check: *std.Build.Step,
    check_clients: *std.Build.Step,
    server: *std.Build.Module,
    server_exe: *std.Build.Step.Compile,
    install_server: *std.Build.Step.InstallArtifact,
    fff_install: ?*std.Build.Step,
    conformance_exe: *std.Build.Step.Compile,
    build_id: []const u8,
    version: []const u8,
    state_db: *std.Build.Module,
    sqlite: *std.Build.Module,
    state_paths: *std.Build.Module,
    safe_root: *std.Build.Module,
    markdown_fence: *std.Build.Module,
    pty: *std.Build.Module,
    levi: *std.Build.Module,
    levi_test_run: *std.Build.Step,
};

fn add_run_installed(
    b: *std.Build,
    name: []const u8,
    exe: *std.Build.Step.Compile,
) *std.Build.Step.Run {
    const run = std.Build.Step.Run.create(b, name);
    run.addFileArg(.{ .relative = .{ .base = .install_bin, .sub_path = exe.out_filename } });
    run.addPassthruArgs();
    run.has_side_effects = true;
    return run;
}

const SharedUi = struct {
    client: *std.Build.Module,
    client_test: *std.Build.Module,
    oneshot: *std.Build.Module,
    vt: *std.Build.Module,
    stb_png: StbPng,
    image_shrink: *std.Build.Module,
    image_shrink_test: *std.Build.Module,
};

const SERVER_LINT_PATHS = [_][]const u8{
    "server",
    "shared",
    "tools",
    "build.zig",
    ".agents/skills",
    ".ymir/workflows",
    "examples",
};
const TUI_LINT_PATHS = [_][]const u8{ "ui/client", "ui/tui" };
const GUI_UI_LINT_PATHS = [_][]const u8{ "ui/client", "ui/ymui", "ui/app", "ui/gui" };
const GUI_TOOL_LINT_PATHS = [_][]const u8{
    "tools/ui_lint.zig",
    "tools/gate/headless_check.zig",
    "tools/gui_idle.zig",
    "tools/gui_pacing_probe.zig",
    "tools/gui_scroll_probe.zig",
    "tools/icon_glyphs.zig",
    "tools/gui_qa_fuzz.zig",
};
const CHECK_TUI_LINT_PATHS = SERVER_LINT_PATHS ++ TUI_LINT_PATHS;
const CHECK_GUI_LINT_PATHS = SERVER_LINT_PATHS ++ GUI_UI_LINT_PATHS;
const CLIENT_GUI_LINT_PATHS = GUI_UI_LINT_PATHS ++ GUI_TOOL_LINT_PATHS;
const CLIENT_BOTH_LINT_PATHS = [_][]const u8{"ui"} ++ GUI_TOOL_LINT_PATHS;

fn check_lint_paths(ui_mode: UiMode) []const []const u8 {
    return switch (ui_mode) {
        .both => &.{},
        .none => &SERVER_LINT_PATHS,
        .tui => &CHECK_TUI_LINT_PATHS,
        .gui => &CHECK_GUI_LINT_PATHS,
    };
}

fn client_lint_paths(ui_mode: UiMode) []const []const u8 {
    return switch (ui_mode) {
        .none => &.{},
        .tui => &TUI_LINT_PATHS,
        .gui => &CLIENT_GUI_LINT_PATHS,
        .both => &CLIENT_BOTH_LINT_PATHS,
    };
}

fn add_repo_lint_check(
    b: *std.Build,
    repo_lint_exe: *std.Build.Step.Compile,
    step: *std.Build.Step,
    paths: []const []const u8,
) void {
    const lint = b.addRunArtifact(repo_lint_exe);
    lint.addArg("--quiet");
    lint.addArgs(paths);
    lint.setCwd(b.path("."));
    lint.has_side_effects = true;
    step.dependOn(&lint.step);
}

fn add_client_check(opt: UiOptions, step: *std.Build.Step) void {
    opt.check.dependOn(step);
    opt.check_clients.dependOn(step);
}
fn add_ui(b: *std.Build, opt: UiOptions) void {
    const ui_test = b.step("ui_test", "Run the tests of the wire client and the TUI");
    const clients_step = b.step(
        "clients",
        "Build and install selected UI client(s) without ymir-server (-Dui=tui|gui|both)",
    );
    // Shared wire client layer: both TUI and GUI depend on it, never on each other.
    const client = b.addModule("ymir_client", .{
        .root_source_file = b.path("ui/client/root.zig"),
        .target = opt.target,
        .optimize = opt.optimize,
    });
    client.addImport("safe_root", opt.safe_root);
    client.addImport("markdown_fence", opt.markdown_fence);
    client.addImport("state_paths", opt.state_paths);
    client.addImport("sqlite", opt.sqlite);
    const client_no_fixture_options = b.addOptions();
    client_no_fixture_options.addOption([]const u8, "ymir_server", "");
    client.addOptions("test_options", client_no_fixture_options);
    // The build id the host of this build reports: a client names a host of another build.
    const client_build_options = b.addOptions();
    client_build_options.addOption([]const u8, "build_id", opt.build_id);
    client_build_options.addOption([]const u8, "version", opt.version);
    const wire_hash = std.hash.Fnv1a_64.hash(@embedFile("docs/api/schema-v1.json"));
    client_build_options.addOption([]const u8, "wire_id", b.fmt("{x:0>16}", .{wire_hash}));
    client.addOptions("build_options", client_build_options);

    // Print mode needs the wire client and its start_at preference, but no terminal renderer.
    const stb_png = link_app_stb_png(b, opt.target, opt.optimize);
    const image_shrink = add_image_shrink(b, opt, client, stb_png);
    const oneshot = b.addModule("oneshot", .{
        .root_source_file = b.path("ui/tui/oneshot.zig"),
        .target = opt.target,
        .optimize = opt.optimize,
        .imports = &.{
            .{ .name = "ymir_client", .module = client },
            .{ .name = "image_shrink", .module = image_shrink },
            .{ .name = "state_db", .module = opt.state_db },
            .{ .name = "state_paths", .module = opt.state_paths },
        },
    });
    opt.server_exe.root_module.addImport("oneshot", oneshot);
    opt.conformance_exe.root_module.addImport("oneshot", oneshot);

    if (!opt.ui_mode.has_any()) {
        const fail = b.addFail("UI steps require -Dui=tui, -Dui=gui, or -Dui=both");
        opt.check_clients.dependOn(&fail.step);
        _ = add_tui(b, opt, null, ui_test);
        _ = add_gui(b, opt, null);
        return;
    }
    opt.test_step.dependOn(ui_test);
    const client_test = b.addModule("ymir_client_test", .{
        .root_source_file = b.path("ui/client/root.zig"),
        .target = opt.target,
        .optimize = opt.optimize,
    });
    client_test.addImport("safe_root", opt.safe_root);
    client_test.addImport("markdown_fence", opt.markdown_fence);
    client_test.addImport("state_paths", opt.state_paths);
    client_test.addImport("sqlite", opt.sqlite);
    const client_fixture_options = b.addOptions();
    client_fixture_options.addOptionPath("ymir_server", opt.server_exe.getEmittedBin());
    client_test.addOptions("test_options", client_fixture_options);
    client_test.addOptions("build_options", client_build_options);
    ui_test.dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = client_test,
    })).step);
    add_client_check(opt, &b.addTest(.{ .root_module = client }).step);
    const vt = b.createModule(.{
        .root_source_file = b.path("shared/vt/root.zig"),
        .target = opt.target,
        .optimize = opt.optimize,
    });

    const shared_ui: SharedUi = .{
        .client = client,
        .client_test = client_test,
        .oneshot = oneshot,
        .vt = vt,
        .stb_png = stb_png,
        .image_shrink = image_shrink,
        .image_shrink_test = add_image_shrink(b, opt, client_test, stb_png),
    };
    const tui_step = add_tui(b, opt, shared_ui, ui_test);
    const gui_step = add_gui(b, opt, shared_ui);
    if (opt.ui_mode.has_tui() and opt.target.result.os.tag != .windows) {
        clients_step.dependOn(tui_step);
    }
    if (opt.ui_mode.has_gui()) clients_step.dependOn(gui_step);
}
fn add_tui(
    b: *std.Build,
    opt: UiOptions,
    maybe_shared: ?SharedUi,
    ui_test: *std.Build.Step,
) *std.Build.Step {
    const tui_step = b.step("tui", "Build and install ymir TUI without ymir-server");
    const run_tui_step = b.step("run_tui", "Install and run ymir from zig-out/bin");
    if (!opt.ui_mode.has_tui()) {
        const fail = b.addFail("TUI steps require -Dui=tui or -Dui=both");
        tui_step.dependOn(&fail.step);
        run_tui_step.dependOn(&fail.step);
        return tui_step;
    }
    // The TUI has a POSIX terminal only: the Windows console comes after the first release.
    if (opt.target.result.os.tag == .windows) {
        const fail = b.addFail("ymir TUI builds for POSIX targets only");
        tui_step.dependOn(&fail.step);
        run_tui_step.dependOn(&fail.step);
        return tui_step;
    }
    const shared_ui = maybe_shared.?;

    const tui = b.createModule(.{
        .root_source_file = b.path("ui/tui/root.zig"),
        .target = opt.target,
        .optimize = opt.optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "vt", .module = shared_ui.vt },
            .{ .name = "ymir_client", .module = shared_ui.client },
            .{ .name = "image_shrink", .module = shared_ui.image_shrink },
        },
    });
    const tui_test = b.createModule(.{
        .root_source_file = b.path("ui/tui/root.zig"),
        .target = opt.target,
        .optimize = opt.optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "vt", .module = shared_ui.vt },
            .{ .name = "ymir_client", .module = shared_ui.client_test },
            .{ .name = "image_shrink", .module = shared_ui.image_shrink_test },
        },
    });
    // The restore tests start this program in a pseudo terminal and end it on each exit path.
    const restore_fixture = b.addExecutable(.{
        .name = "tui-restore-fixture",
        .root_module = b.createModule(.{
            .root_source_file = b.path("ui/tui/tests/restore_fixture.zig"),
            .target = opt.target,
            .optimize = opt.optimize,
            .imports = &.{.{ .name = "tui", .module = tui }},
        }),
    });
    const exe = b.addExecutable(.{
        .name = "ymir",
        .root_module = b.createModule(.{
            .root_source_file = b.path("ui/tui/main.zig"),
            .target = opt.target,
            .optimize = opt.optimize,
            .strip = opt.strip,
            .imports = &.{
                .{ .name = "tui", .module = tui },
                .{ .name = "ymir_client", .module = shared_ui.client },
            },
        }),
    });
    // The app screen tests start this ymir in a pseudo terminal against a real host.
    const fixture_options = b.addOptions();
    fixture_options.addOptionPath("restore_fixture", restore_fixture.getEmittedBin());
    fixture_options.addOptionPath("ymir_tui", exe.getEmittedBin());
    const no_fixture_options = b.addOptions();
    no_fixture_options.addOption([]const u8, "restore_fixture", "");
    no_fixture_options.addOption([]const u8, "ymir_tui", "");
    tui.addImport("state_db", opt.state_db);
    tui.addImport("state_paths", opt.state_paths);
    tui_test.addImport("state_db", opt.state_db);
    tui_test.addImport("state_paths", opt.state_paths);
    tui.addOptions("test_options", no_fixture_options);
    tui_test.addOptions("test_options", fixture_options);
    tui_step.dependOn(&b.addInstallArtifact(exe, .{}).step);
    b.getInstallStep().dependOn(tui_step);
    const run_tui = add_run_installed(b, "run ymir", exe);
    run_tui.step.dependOn(tui_step);
    run_tui.step.dependOn(&opt.install_server.step);
    if (opt.fff_install) |fff| run_tui.step.dependOn(fff);
    run_tui_step.dependOn(&run_tui.step);
    ui_test.dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = shared_ui.vt,
    })).step);
    ui_test.dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = tui_test,
    })).step);
    add_client_check(
        opt,
        &b.addExecutable(.{ .name = "ymir", .root_module = exe.root_module }).step,
    );
    add_client_check(opt, &b.addTest(.{ .root_module = tui }).step);
    add_client_check(opt, &b.addTest(.{ .root_module = shared_ui.vt }).step);
    return tui_step;
}

fn add_gui(b: *std.Build, opt: UiOptions, maybe_shared: ?SharedUi) *std.Build.Step {
    const gui_test = b.step("gui_test", "Run the tests of ymui, ymir_app, and ymir-gui");
    const gui_step = b.step("gui", "Build and install ymir-gui without ymir-server");
    const run_step = b.step("run_gui", "Install and run ymir-gui from zig-out/bin");
    const cache_step = b.step("gui_cache_test", "Compare cached and full SDL frames");
    const headless_step = b.step("headless", "Run headless GUI scripts (SCRIPT... after --)");
    const visual_review_step = b.step(
        "visual_review",
        "Capture GUI visual review PNGs to zig-out/visual-review/",
    );
    const lint_step = b.step("ui_lint", "Check kit ownership and count old UI calls");
    const lint_test_step = b.step("ui_lint_test", "Test the UI lint rules");
    const route_errors_step = b.step("route_errors", "Compare the messages of wrong route trees");
    const drop_step = b.step("composer_drop_test", "Check a file drop on the composer");
    const icon_step = b.step(
        "icon_glyphs",
        "Write ui/gui/icons/lucide_glyphs.zig from ui/gui/icons/lucide.ttf",
    );
    const bench_elements_step = b.step(
        "bench_elements",
        "Run the element API bench (FRAMES and ROWS after --)",
    );
    const gui_qa_step = b.step(
        "gui_qa",
        "Run deterministic model-free GUI QA & layout fuzz suite (flags after --)",
    );

    if (!opt.ui_mode.has_gui()) {
        const fail = b.addFail("GUI steps require -Dui=gui or -Dui=both");
        for ([_]*std.Build.Step{
            gui_test,
            gui_step,
            run_step,
            headless_step,
            visual_review_step,
            cache_step,
            lint_step,
            lint_test_step,
            route_errors_step,
            drop_step,
            icon_step,
            bench_elements_step,
            gui_qa_step,
        }) |step| step.dependOn(&fail.step);
        return gui_step;
    }
    const shared_ui = maybe_shared.?;
    const ymui = b.addModule("ymui", .{
        .root_source_file = b.path("ui/ymui/root.zig"),
        .target = opt.target,
        .optimize = opt.optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "ymir_client", .module = shared_ui.client }},
    });
    const ymui_test = b.createModule(.{
        .root_source_file = b.path("ui/ymui/root.zig"),
        .target = opt.target,
        .optimize = opt.optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "ymir_client", .module = shared_ui.client_test }},
    });
    // The layers above the core (docs/design/levi.md section 1.2): Levi (L2) under the core,
    // Titan (L3) over it. One Levi serves both core variants.
    const levi = opt.levi;
    ymui.addImport("levi", levi);
    ymui_test.addImport("levi", levi);
    const titan = b.addModule("titan", .{
        .root_source_file = b.path("ui/ymui/titan/root.zig"),
        .target = opt.target,
        .optimize = opt.optimize,
        .imports = &.{
            .{ .name = "ymui", .module = ymui },
            .{ .name = "levi", .module = levi },
        },
    });
    const titan_test = b.createModule(.{
        .root_source_file = b.path("ui/ymui/titan/root.zig"),
        .target = opt.target,
        .optimize = opt.optimize,
        .imports = &.{
            .{ .name = "ymui", .module = ymui_test },
            .{ .name = "levi", .module = levi },
        },
    });
    gui_test.dependOn(opt.levi_test_run);
    const titan_test_run = b.addRunArtifact(b.addTest(.{ .root_module = titan_test }));
    gui_test.dependOn(&titan_test_run.step);
    add_client_check(opt, &b.addTest(.{ .root_module = titan }).step);
    // Each mistake in a route tree gives its own message. The compile stops there.
    for (ROUTE_ERRORS) |row| {
        const case = b.addOptions();
        case.addOption([]const u8, "name", row.case);
        const wrong = b.addTest(.{ .name = row.case, .root_module = b.createModule(.{
            .root_source_file = b.path("ui/ymui/titan/route/wrong_pages.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
            .imports = &.{.{ .name = "case", .module = case.createModule() }},
        }) });
        wrong.expect_errors = .{ .contains = row.message };
        route_errors_step.dependOn(&wrong.step);
    }
    gui_test.dependOn(route_errors_step);

    opt.test_step.dependOn(gui_test);
    // UI lint tool (kit ownership and old UI call count)
    const lint_module = b.createModule(.{
        .root_source_file = b.path("tools/ui_lint.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    lint_module.addAnonymousImport("owners", .{
        .root_source_file = b.path("ui/ymui/titan/controls/owners.zig"),
    });
    const lint = b.addRunArtifact(b.addExecutable(.{
        .name = "ui_lint",
        .root_module = lint_module,
    }));
    lint.addDirectoryArg(b.path("ui"));
    lint_step.dependOn(&lint.step);
    add_client_check(opt, lint_step);
    const lint_tests = b.addRunArtifact(b.addTest(.{
        .root_module = lint_module,
    }));
    lint_test_step.dependOn(&lint_tests.step);
    gui_test.dependOn(&lint_tests.step);

    gui_test.dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = ymui,
    })).step);
    add_client_check(opt, &b.addTest(.{ .root_module = ymui }).step);

    const native_subscription = b.createModule(.{
        .root_source_file = b.path("shared/native_subscription.zig"),
        .target = opt.target,
        .optimize = opt.optimize,
    });

    const stb_png = shared_ui.stb_png;
    const app = b.addModule("ymir_app", .{
        .root_source_file = b.path("ui/app/root.zig"),
        .target = opt.target,
        .optimize = opt.optimize,
        .imports = &.{
            .{ .name = "titan", .module = titan },
            .{ .name = "ymir_client", .module = shared_ui.client },
            .{ .name = "native_subscription", .module = native_subscription },
            .{ .name = "stb_png", .module = stb_png.module },
            .{ .name = "image_shrink", .module = shared_ui.image_shrink },
        },
    });
    app.linkLibrary(stb_png.library);
    const app_test = b.createModule(.{
        .root_source_file = b.path("ui/app/root.zig"),
        .target = opt.target,
        .optimize = opt.optimize,
        .imports = &.{
            .{ .name = "titan", .module = titan_test },
            .{ .name = "ymir_client", .module = shared_ui.client_test },
            .{ .name = "native_subscription", .module = native_subscription },
            .{ .name = "stb_png", .module = stb_png.module },
            .{ .name = "image_shrink", .module = shared_ui.image_shrink_test },
        },
    });
    app_test.linkLibrary(stb_png.library);
    gui_test.dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = app_test,
    })).step);
    add_client_check(opt, &b.addTest(.{ .root_module = app }).step);
    const qa_audit = b.createModule(.{
        .root_source_file = b.path("ui/app/qa_fuzz_test.zig"),
        .target = opt.target,
        .optimize = opt.optimize,
        .imports = &.{
            .{ .name = "titan", .module = titan },
            .{ .name = "ymir_app", .module = app },
            .{ .name = "ymir_client", .module = shared_ui.client },
        },
    });
    gui_test.dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = qa_audit,
    })).step);
    add_client_check(opt, &b.addTest(.{ .root_module = qa_audit }).step);

    const gui_qa_mod = b.createModule(.{
        .root_source_file = b.path("tools/gui_qa_fuzz.zig"),
        .target = opt.target,
        .optimize = opt.optimize,
        .imports = &.{
            .{ .name = "qa_audit", .module = qa_audit },
        },
    });
    const gui_qa_exe = b.addExecutable(.{
        .name = "gui_qa",
        .root_module = gui_qa_mod,
    });
    const gui_qa_run = b.addRunArtifact(gui_qa_exe);
    gui_qa_run.has_side_effects = true;
    gui_qa_run.addPassthruArgs();
    gui_qa_step.dependOn(&gui_qa_run.step);
    gui_test.dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = gui_qa_mod,
    })).step);
    add_client_check(opt, &b.addTest(.{ .root_module = gui_qa_mod }).step);
    add_client_check(opt, &gui_qa_exe.step);

    const state_store = settings_store(
        b,
        opt.target,
        opt.optimize,
        opt.state_db,
        opt.state_paths,
        ymui,
        app,
    );
    const state_store_test = settings_store(
        b,
        opt.target,
        opt.optimize,
        opt.state_db,
        opt.state_paths,
        ymui_test,
        app_test,
    );
    gui_test.dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = state_store,
    })).step);
    add_client_check(opt, &b.addTest(.{ .root_module = state_store }).step);

    const interoperability = b.createModule(.{
        .root_source_file = b.path("server/tests/gui_state.zig"),
        .target = opt.target,
        .optimize = opt.optimize,
        .imports = &.{
            .{ .name = "state_store", .module = state_store },
            .{ .name = "ymir_server", .module = opt.server },
            .{ .name = "ymir_app", .module = app },
        },
    });
    gui_test.dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = interoperability,
    })).step);
    opt.check.dependOn(&b.addTest(.{ .root_module = interoperability }).step);

    // Lazy GUI dependencies (never fetched in -Dui=tui builds)
    const stb = b.lazyDependency("stb", .{}) orelse return gui_step;
    const sans = b.lazyDependency("font_sans", .{}) orelse return gui_step;
    const mono = b.lazyDependency("font_mono", .{}) orelse return gui_step;
    const fonts = fonts_module(b, sans, mono);

    const sdl = b.createModule(.{
        .root_source_file = b.path("ui/gui/sdl.zig"),
        .target = opt.target,
        .optimize = opt.optimize,
    });
    const stb_truetype = b.createModule(.{
        .root_source_file = b.path("ui/gui/stb_truetype.zig"),
        .target = opt.target,
        .optimize = opt.optimize,
    });

    const gui = b.createModule(.{
        .root_source_file = b.path("ui/gui/root.zig"),
        .target = opt.target,
        .optimize = opt.optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "ymui", .module = ymui },
            .{ .name = "titan", .module = titan },
            .{ .name = "sdl", .module = sdl },
            .{ .name = "stb_truetype", .module = stb_truetype },
            .{ .name = "stb_png", .module = stb_png.module },
            .{ .name = "fonts", .module = fonts },
            .{ .name = "ymir_client", .module = shared_ui.client },
        },
    });
    gui.linkLibrary(stb_png.library);
    const rasterizer = c_library(b, opt.target, "stb_truetype");
    rasterizer.root_module.addIncludePath(stb.path("."));
    rasterizer.root_module.addCSourceFile(.{
        .file = b.path("ui/gui/stb_truetype.c"),
        .flags = &.{"-std=c11"},
    });
    if (opt.target.result.os.tag == .macos) {
        rasterizer.root_module.addCSourceFile(.{ .file = b.path("ui/gui/system_font.m") });
        gui.linkSystemLibrary("objc", .{});
        gui.linkFramework("ImageIO", .{});
        gui.linkFramework("Metal", .{});
        gui.linkFramework("QuartzCore", .{});
        gui.linkFramework("AVFoundation", .{});
        for ([_][]const u8{ "AppKit", "CoreFoundation", "CoreText", "CoreGraphics" }) |fw| {
            gui.linkFramework(fw, .{});
        }
    }
    gui.linkLibrary(rasterizer);
    gui_test.dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = gui,
    })).step);
    add_client_check(opt, &b.addTest(.{ .root_module = gui }).step);
    // The debug live-window driver (ui/gui/live_driver.zig): its socket code compiles in only
    // in a Debug build with -Dlive_driver=true; any other build gets an empty stub.
    const live_driver_flag = b.option(
        bool,
        "live_driver",
        "Compile the debug live-window driver into Debug GUI builds (YMIR_UI_DRIVER opts in)",
    ) orelse false;
    const live_driver_options = b.addOptions();
    live_driver_options.addOption(bool, "live_driver", live_driver_flag);
    const live_driver = b.addModule("gui_live_driver", .{
        .root_source_file = b.path("ui/gui/live_driver.zig"),
        .target = opt.target,
        .optimize = opt.optimize,
        .imports = &.{
            .{ .name = "ymui", .module = ymui },
            .{ .name = "live_driver_options", .module = live_driver_options.createModule() },
        },
    });
    gui_test.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = live_driver })).step);
    add_client_check(opt, &b.addTest(.{ .root_module = live_driver }).step);
    // The same tests with the gate open, so the socket code (Live.listen) compiles and runs.
    const live_driver_on_options = b.addOptions();
    live_driver_on_options.addOption(bool, "live_driver", true);
    const live_driver_on = b.createModule(.{
        .root_source_file = b.path("ui/gui/live_driver.zig"),
        .target = opt.target,
        .optimize = .Debug,
        .imports = &.{
            .{ .name = "ymui", .module = ymui },
            .{ .name = "live_driver_options", .module = live_driver_on_options.createModule() },
        },
    });
    gui_test.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = live_driver_on })).step);
    add_client_check(opt, &b.addTest(.{ .root_module = live_driver_on }).step);

    const gui_build_options = b.addOptions();
    gui_build_options.addOptionPathUntracked("source_root", b.path("."));

    const io_threaded = io_threaded_module(b, opt.target, opt.optimize);
    gui_test.dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = io_threaded,
    })).step);

    const main_options: std.Build.Module.CreateOptions = .{
        .root_source_file = b.path("ui/gui/main.zig"),
        .target = opt.target,
        .optimize = opt.optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "gui", .module = gui },
            .{ .name = "state_store", .module = state_store },
            .{ .name = "pty", .module = opt.pty },
            .{ .name = "ymui", .module = ymui },
            .{ .name = "titan", .module = titan },
            .{ .name = "ymir_app", .module = app },
            .{ .name = "ymir_client", .module = shared_ui.client },
            .{ .name = "oneshot", .module = shared_ui.oneshot },
            .{ .name = "sdl", .module = sdl },
            .{ .name = "gui_build_options", .module = gui_build_options.createModule() },
            .{ .name = "io_threaded", .module = io_threaded },
            .{ .name = "qa_audit", .module = qa_audit },
        },
    };

    var headless_options = main_options;
    headless_options.root_source_file = b.path("ui/gui/headless_run.zig");
    const headless_module = b.createModule(headless_options);
    if (opt.target.query.isNative()) link_sdl3(b, headless_module, opt.target);
    gui_test.dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = headless_module,
    })).step);
    const headless_qa_mod = b.createModule(.{
        .root_source_file = b.path("ui/gui/headless_qa_test.zig"),
        .target = opt.target,
        .optimize = opt.optimize,
        .imports = &.{
            .{ .name = "gui", .module = gui },
            .{ .name = "ymui", .module = ymui },
            .{ .name = "ymir_app", .module = app },
            .{ .name = "qa_audit", .module = qa_audit },
        },
    });
    gui_test.dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = headless_qa_mod,
    })).step);
    add_client_check(opt, &b.addTest(.{ .root_module = headless_qa_mod }).step);

    var terminal_options = main_options;
    terminal_options.root_source_file = b.path("ui/gui/TerminalRuntime.zig");
    gui_test.dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = b.createModule(terminal_options),
    })).step);

    const connection_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("ui/gui/HostConnection.zig"),
            .target = opt.target,
            .optimize = opt.optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "ymir_app", .module = app_test },
                .{ .name = "ymir_client", .module = shared_ui.client_test },
                .{ .name = "state_store", .module = state_store_test },
            },
        }),
    });
    gui_test.dependOn(&b.addRunArtifact(connection_tests).step);

    const live_subagents_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("ui/gui/live_subagents_test.zig"),
            .target = opt.target,
            .optimize = opt.optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "ymui", .module = ymui_test },
                .{ .name = "ymir_app", .module = app_test },
                .{ .name = "ymir_client", .module = shared_ui.client_test },
                .{ .name = "state_db", .module = opt.state_db },
            },
        }),
    });
    gui_test.dependOn(&b.addRunArtifact(live_subagents_tests).step);

    for ([_][]const u8{
        "ui/gui/skill_install.zig",
        "ui/gui/checks_io.zig",
        "ui/gui/rebuild_job.zig",
    }) |src| {
        var opts = main_options;
        opts.root_source_file = b.path(src);
        gui_test.dependOn(&b.addRunArtifact(b.addTest(.{
            .root_module = b.createModule(opts),
        })).step);
    }

    var drop_options = main_options;
    drop_options.root_source_file = b.path("ui/gui/composer_drop_test.zig");
    const drop_run = b.addRunArtifact(b.addTest(.{
        .root_module = b.createModule(drop_options),
    }));
    gui_test.dependOn(&drop_run.step);
    drop_step.dependOn(&drop_run.step);

    add_client_check(opt, &b.addExecutable(.{
        .name = "ymir-gui",
        .root_module = b.createModule(main_options),
    }).step);

    // GUI host tools
    const host_shared = create_host_shared(b);
    const host_sqlite = b.createModule(.{
        .root_source_file = b.path("shared/sqlite.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
        .link_libc = true,
    });
    link_sqlite(b, &.{host_sqlite}, b.graph.host);
    const host_state_db = b.createModule(.{
        .root_source_file = b.path("shared/store.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
        .imports = &.{.{ .name = "sqlite", .module = host_sqlite }},
    });
    const headless_check_mod = b.createModule(.{
        .root_source_file = b.path("tools/gate/headless_check.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
        .link_libc = true,
        .imports = &.{
            .{ .name = "safe_root", .module = host_shared.safe_root },
            .{ .name = "state_db", .module = host_state_db },
        },
    });
    gui_test.dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = headless_check_mod,
    })).step);
    add_client_check(opt, &b.addTest(.{ .root_module = headless_check_mod }).step);
    add_client_check(opt, &b.addExecutable(.{
        .name = "headless_check",
        .root_module = headless_check_mod,
    }).step);

    const icon_glyphs_mod = gui_tool_module(b, .icon_glyphs, host_shared.safe_root);
    const icon_glyphs = b.addRunArtifact(b.addExecutable(.{
        .name = "icon_glyphs",
        .root_module = icon_glyphs_mod,
    }));
    icon_glyphs.setCwd(b.path("."));
    icon_glyphs.addFileArg(b.path("ui/gui/icons/lucide.ttf"));
    icon_glyphs.has_side_effects = true;
    icon_step.dependOn(&icon_glyphs.step);

    for ([_]GuiTool{
        .gui_pacing_probe,
        .gui_scroll_probe,
        .gui_idle,
        .icon_glyphs,
    }) |tool| {
        const mod = gui_tool_module(b, tool, host_shared.safe_root);
        gui_test.dependOn(&b.addRunArtifact(b.addTest(.{
            .root_module = mod,
        })).step);
        add_client_check(opt, &b.addTest(.{ .root_module = mod }).step);
        add_client_check(opt, &b.addExecutable(.{
            .name = @tagName(tool),
            .root_module = mod,
        }).step);
    }

    // Elements benchmark
    const elements_bench_options = b.addOptions();
    elements_bench_options.addOption(bool, "has_gui", true);
    const elements_bench_mod = b.createModule(.{
        .root_source_file = b.path("tools/elements_bench.zig"),
        .target = opt.target,
        .optimize = opt.optimize,
        .imports = &.{
            .{ .name = "ymui", .module = ymui },
            .{ .name = "titan", .module = titan },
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
    bench_elements_step.dependOn(&elements_bench_run.step);

    if (!opt.target.query.isNative()) {
        const fail = b.addFail(
            "ymir-gui builds for native or Windows only; use `zig build check` for type checks",
        );
        if (opt.target.result.os.tag != .windows) {
            gui_step.dependOn(&fail.step);
            return gui_step;
        }
        _ = install_gui(b, gui_step, .{
            .main_options = main_options,
            .strip = opt.strip,
            .target = opt.target,
        }, stb);
        b.getInstallStep().dependOn(gui_step);
        return gui_step;
    }
    // Native SDL-linked tests, probes, benches, and profile_routes
    const profile_mod = b.createModule(.{
        .root_source_file = b.path("tools/profile_routes.zig"),
        .target = opt.target,
        .optimize = opt.optimize,
        .strip = opt.strip,
        .imports = &.{
            .{ .name = "gui", .module = gui },
            .{ .name = "ymui", .module = ymui },
            .{ .name = "ymir_app", .module = app },
            .{ .name = "ymir_client", .module = shared_ui.client },
            .{ .name = "ymir_server", .module = opt.server },
        },
    });
    link_sdl3(b, profile_mod, opt.target);
    const profile = b.addExecutable(.{ .name = "profile-routes", .root_module = profile_mod });
    opt.check.dependOn(&b.addExecutable(.{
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
    link_sdl3(b, cache_module, opt.target);
    cache_step.dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = cache_module,
    })).step);

    var tab_options = main_options;
    tab_options.root_source_file = b.path("ui/gui/tab_paint_test.zig");
    const tab_module = b.createModule(tab_options);
    link_sdl3(b, tab_module, opt.target);
    const tab_run = b.addRunArtifact(b.addTest(.{
        .root_module = tab_module,
    }));
    b.step("tab_paint_test", "Check tab interactions and paint on the offscreen GUI")
        .dependOn(&tab_run.step);
    gui_test.dependOn(&tab_run.step);

    var probe_options = main_options;
    probe_options.root_source_file = b.path("ui/gui/window_scroll_probe.zig");
    const probe_module = b.createModule(probe_options);
    link_sdl3(b, probe_module, opt.target);
    const probe = b.addExecutable(.{ .name = "gui-scroll-probe", .root_module = probe_module });
    const probe_run = b.addRunArtifact(b.addExecutable(.{
        .name = "gui_scroll_probe",
        .root_module = gui_tool_module(b, .gui_scroll_probe, host_shared.safe_root),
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
    link_sdl3(b, pacing_module, opt.target);
    const pacing = b.addExecutable(.{
        .name = "gui-pacing-probe",
        .root_module = pacing_module,
    });
    const pacing_run = b.addRunArtifact(b.addExecutable(.{
        .name = "gui_pacing_probe",
        .root_module = gui_tool_module(b, .gui_pacing_probe, host_shared.safe_root),
    }));
    pacing_run.addArtifactArg(pacing);
    pacing_run.has_side_effects = true;
    const pacing_step = b.step(
        "gui_pacing_probe",
        "Install and run the native frame pacing probe (YMIR_SCRATCH set)",
    );
    pacing_step.dependOn(&b.addInstallArtifact(pacing, .{}).step);
    pacing_step.dependOn(&pacing_run.step);

    add_gui_bench(b, opt, main_options, .{
        .src = "ui/gui/paint_bench.zig",
        .exe_name = "bench-paint",
        .step_name = "bench_paint",
        .desc = "Replay frames in full and cached paint (FRAMES and window after --)",
        .passthru = true,
    });
    add_gui_bench(b, opt, main_options, .{
        .src = "tools/perf_baseline.zig",
        .exe_name = "perf-baseline",
        .step_name = "perf_baseline",
        .desc = "Measure the GUI perf baseline and write a markdown report (--out PATH after --)",
        .passthru = true,
    });
    // `zig build render_scenes -Dui=gui -- --out DIR`: the Titan story scenes as PNG goldens
    // with a manifest (tools/render_scenes.zig); `zig build compare_scenes` compares two runs.
    var scenes_options = main_options;
    scenes_options.root_source_file = b.path("tools/render_scenes.zig");
    const scenes_module = b.createModule(scenes_options);
    scenes_module.addImport("titan", titan);
    link_sdl3(b, scenes_module, opt.target);
    const scenes_exe = b.addExecutable(.{ .name = "render-scenes", .root_module = scenes_module });
    add_client_check(opt, &scenes_exe.step);
    const scenes_run = b.addRunArtifact(scenes_exe);
    scenes_run.setCwd(b.path("."));
    scenes_run.addPassthruArgs();
    scenes_run.has_side_effects = true;
    b.step("render_scenes", "Render the Titan story scenes to PNG goldens (--out DIR after --)")
        .dependOn(&scenes_run.step);
    add_gui_bench(b, opt, main_options, .{
        .src = "ui/gui/memory_bench.zig",
        .exe_name = "bench-memory",
        .step_name = "bench_memory",
        .desc = "Report resident and live bytes across a large-to-small session switch",
        .passthru = false,
    });
    add_gui_bench(b, opt, main_options, .{
        .src = "ui/gui/redraw_bench.zig",
        .exe_name = "bench-redraw",
        .step_name = "bench_redraw",
        .desc = "Play host bursts and pointer sweeps in the frame loop (EVENTS MOTIONS)",
        .passthru = true,
    });
    add_gui_bench(b, opt, main_options, .{
        .src = "ui/gui/block_bench.zig",
        .exe_name = "bench-block",
        .step_name = "bench_block",
        .desc = "Report the longest UI-thread frame of a session open, images, Storage",
        .passthru = false,
    });

    const exe = install_gui(b, gui_step, .{
        .main_options = main_options,
        .strip = opt.strip,
        .target = opt.target,
    }, stb);
    b.getInstallStep().dependOn(gui_step);
    add_macos_app(b, opt, exe);
    const idle = b.addRunArtifact(b.addExecutable(.{
        .name = "gui_idle",
        .root_module = gui_tool_module(b, .gui_idle, host_shared.safe_root),
    }));
    idle.addArtifactArg(opt.server_exe);
    idle.addArtifactArg(exe);
    idle.addPassthruArgs();
    idle.has_side_effects = true;
    b.step("gui_idle", "Run the idle and resize check of the app window (macOS)")
        .dependOn(&idle.step);
    const run = add_run_installed(b, "run ymir-gui", exe);
    run.step.dependOn(gui_step);
    run.step.dependOn(&opt.install_server.step);
    if (opt.fff_install) |fff| run.step.dependOn(fff);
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
    const headless_mode: []const u8 = switch (opt.optimize) {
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
    headless.step.dependOn(&opt.install_server.step);
    headless.has_side_effects = true;
    headless_step.dependOn(&headless.step);

    const visual_review_mod = tool_module(b, "visual_review");
    add_client_check(opt, &b.addTest(.{ .root_module = visual_review_mod }).step);
    const visual_review_exe = b.addExecutable(.{
        .name = "visual_review",
        .root_module = visual_review_mod,
    });
    const visual_review = b.addRunArtifact(visual_review_exe);
    visual_review.stdio = .inherit;
    visual_review.setCwd(b.path("."));
    visual_review.addFileArg(.{
        .relative = .{ .base = .install_bin, .sub_path = exe.out_filename },
    });
    visual_review.addPassthruArgs();
    visual_review.step.dependOn(gui_step);
    visual_review.has_side_effects = true;
    visual_review_step.dependOn(&visual_review.step);
    return gui_step;
}
const GuiBench = struct {
    src: []const u8,
    exe_name: []const u8,
    step_name: []const u8,
    desc: []const u8,
    passthru: bool,
};

fn link_sdl3(b: *std.Build, mod: *std.Build.Module, target: std.Build.ResolvedTarget) void {
    if (target.result.os.tag == .macos) {
        const prefix = b.graph.environ_map.get("HOMEBREW_PREFIX") orelse "/opt/homebrew";
        const lib_dir = b.pathJoin(&.{ prefix, "lib" });
        mod.addLibraryPath(.{ .cwd_relative = lib_dir });
        mod.addRPath(.{ .cwd_relative = lib_dir });
    }
    mod.linkSystemLibrary("SDL3", .{});
}

fn add_gui_bench(
    b: *std.Build,
    opt: UiOptions,
    main_options: std.Build.Module.CreateOptions,
    bench: GuiBench,
) void {
    var options = main_options;
    options.root_source_file = b.path(bench.src);
    const mod = b.createModule(options);
    link_sdl3(b, mod, opt.target);
    const exe = b.addExecutable(.{ .name = bench.exe_name, .root_module = mod });
    add_client_check(opt, &exe.step);
    const run = b.addRunArtifact(exe);
    if (bench.passthru) run.addPassthruArgs();
    run.has_side_effects = true;
    b.step(bench.step_name, bench.desc).dependOn(&run.step);
}

const GuiInstall = struct {
    main_options: std.Build.Module.CreateOptions,
    strip: ?bool,
    target: std.Build.ResolvedTarget,
};

const GUI_WINDOWS_STACK_BYTES = 64 << 20;

fn install_gui(
    b: *std.Build,
    gui_step: *std.Build.Step,
    gui_install: GuiInstall,
    stb: *std.Build.Dependency,
) *std.Build.Step.Compile {
    var main_options = gui_install.main_options;
    main_options.strip = gui_install.strip;
    const main = b.createModule(main_options);
    link_sdl3(b, main, gui_install.target);
    const exe = b.addExecutable(.{ .name = "ymir-gui", .root_module = main });
    if (exe.rootModuleTarget().os.tag == .windows) exe.stack_size = GUI_WINDOWS_STACK_BYTES;
    gui_step.dependOn(&b.addInstallArtifact(exe, .{}).step);

    const licences = [_]struct { std.Build.LazyPath, []const u8 }{
        .{ b.path("licenses/SDL-LICENSE.txt"), "SDL-LICENSE.txt" },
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

/// `zig build macos_app` (optional `-Dmacos_sign=<identity>`): assembles `zig-out/Ymir.app`
/// with Info.plist, ymir-gui, ymir-server, and libfff_c.dylib inside Contents/MacOS so macOS
/// assigns Ymir its own bundle identity rather than inheriting the launching terminal's container.
fn add_macos_app(b: *std.Build, opt: UiOptions, gui_exe: *std.Build.Step.Compile) void {
    const macos_app = b.step(
        "macos_app",
        "Assemble zig-out/Ymir.app bundle (macOS; optional -Dmacos_sign=ID)",
    );
    const macos_sign = b.option(
        []const u8,
        "macos_sign",
        "macOS: codesign identity for zig build macos_app " ++
            "(Apple Development, Developer ID, or '-')",
    );
    if (opt.target.result.os.tag != .macos or b.graph.host.result.os.tag != .macos) {
        macos_app.dependOn(&b.addFail("macos_app requires a macOS host and target").step);
        return;
    }

    const app_contents: std.Build.InstallDir = .{ .custom = "Ymir.app/Contents" };
    const app_macos: std.Build.InstallDir = .{ .custom = "Ymir.app/Contents/MacOS" };

    const plist = b.addInstallFileWithDir(b.path("ui/gui/Info.plist"), app_contents, "Info.plist");
    const app_gui = b.addInstallArtifact(gui_exe, .{
        .dest_dir = .{ .override = app_macos },
    });
    const app_server = b.addInstallArtifact(opt.server_exe, .{
        .dest_dir = .{ .override = app_macos },
    });

    const fff_pkg: ?[]const u8 = switch (opt.target.result.cpu.arch) {
        .aarch64 => "fff_darwin_arm64",
        .x86_64 => "fff_darwin_x64",
        else => null,
    };
    var app_fff_step: ?*std.Build.Step = null;
    if (fff_pkg) |pkg_name| {
        if (b.lazyDependency(pkg_name, .{})) |fff_dep| {
            const app_fff = b.addInstallFileWithDir(
                fff_dep.path("libfff_c.dylib"),
                app_macos,
                "libfff_c.dylib",
            );
            app_fff_step = &app_fff.step;
        }
    }

    const stage_deps = [_]?*std.Build.Step{
        &plist.step,
        &app_gui.step,
        &app_server.step,
        app_fff_step,
    };
    const identity = macos_sign orelse {
        for (stage_deps) |maybe_dep| {
            if (maybe_dep) |dep| macos_app.dependOn(dep);
        }
        return;
    };
    const is_ad_hoc = std.mem.eql(u8, identity, "-");
    var first_sign: ?*std.Build.Step = null;
    var prev: ?*std.Build.Step = null;

    if (app_fff_step != null) {
        prev = add_macos_codesign(
            b,
            identity,
            is_ad_hoc,
            null,
            "Ymir.app/Contents/MacOS/libfff_c.dylib",
            prev,
        );
        first_sign = prev;
    }
    prev = add_macos_codesign(
        b,
        identity,
        is_ad_hoc,
        "packaging/macos/server.entitlements",
        "Ymir.app/Contents/MacOS/ymir-server",
        prev,
    );
    if (first_sign == null) first_sign = prev;
    prev = add_macos_codesign(
        b,
        identity,
        is_ad_hoc,
        "packaging/macos/gui.entitlements",
        "Ymir.app/Contents/MacOS/ymir-gui",
        prev,
    );
    prev = add_macos_codesign(
        b,
        identity,
        is_ad_hoc,
        "packaging/macos/gui.entitlements",
        "Ymir.app",
        prev,
    );
    for (stage_deps) |maybe_dep| {
        if (maybe_dep) |dep| first_sign.?.dependOn(dep);
    }
    macos_app.dependOn(prev.?);
}

fn add_macos_codesign(
    b: *std.Build,
    identity: []const u8,
    is_ad_hoc: bool,
    entitlements: ?[]const u8,
    install_sub_path: []const u8,
    dep: ?*std.Build.Step,
) *std.Build.Step {
    const cmd = b.addSystemCommand(&.{ "/usr/bin/codesign", "--force", "--sign", identity });
    if (!is_ad_hoc) cmd.addArgs(&.{ "--options", "runtime", "--timestamp" });
    if (entitlements) |path| cmd.addArgs(&.{ "--entitlements", path });
    cmd.addFileArg(.{ .relative = .{ .base = .install_prefix, .sub_path = install_sub_path } });
    if (dep) |d| cmd.step.dependOn(d);
    cmd.has_side_effects = true;
    return &cmd.step;
}
fn settings_store(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.OptimizeMode,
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

/// The image scaler of a client: its tests need the client of the test build.
fn add_image_shrink(
    b: *std.Build,
    opt: UiOptions,
    client: *std.Build.Module,
    stb_png: StbPng,
) *std.Build.Module {
    const module = b.createModule(.{
        .root_source_file = b.path("ui/client/image_shrink.zig"),
        .target = opt.target,
        .optimize = opt.optimize,
        .imports = &.{
            .{ .name = "ymir_client", .module = client },
            .{ .name = "stb_png", .module = stb_png.module },
        },
    });
    module.linkLibrary(stb_png.library);
    return module;
}

fn link_app_stb_png(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.OptimizeMode,
) StbPng {
    const module = b.createModule(.{
        .root_source_file = b.path("ui/app/stb_png.zig"),
        .target = target,
        .optimize = optimize,
    });
    const library = c_library(b, target, "app_stb_png");
    library.root_module.addIncludePath(b.path("ui/app/vendor/stb"));
    library.root_module.addCSourceFile(.{
        .file = b.path("ui/app/stb_png.c"),
        .flags = &.{"-std=c11"},
    });
    return .{ .module = module, .library = library };
}

fn io_threaded_module(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.OptimizeMode,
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

const GuiTool = enum { gui_pacing_probe, gui_scroll_probe, gui_idle, icon_glyphs };

fn gui_tool_module(
    b: *std.Build,
    tool: GuiTool,
    safe_root: *std.Build.Module,
) *std.Build.Module {
    const module = b.createModule(.{
        .root_source_file = b.path(b.fmt("tools/{s}.zig", .{@tagName(tool)})),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    switch (tool) {
        .gui_idle => {
            module.addImport("safe_root", safe_root);
            module.link_libc = true;
        },
        .gui_scroll_probe => {
            if (b.graph.host.result.os.tag == .macos) {
                module.linkFramework("ApplicationServices", .{});
            }
        },
        .gui_pacing_probe, .icon_glyphs => {},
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
    "gate",
    "triage",
};

const HostSharedModules = struct {
    safe_root: *std.Build.Module,
    state_paths: *std.Build.Module,
};

fn create_host_shared(b: *std.Build) HostSharedModules {
    const state_paths = b.createModule(.{
        .root_source_file = b.path("shared/state_paths.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const safe_root = b.createModule(.{
        .root_source_file = b.path("shared/safe_root.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
        .link_libc = b.graph.host.result.os.tag != .windows,
        .imports = &.{.{ .name = "state_paths", .module = state_paths }},
    });
    return .{ .safe_root = safe_root, .state_paths = state_paths };
}

fn gate_module(b: *std.Build, name: []const u8) *std.Build.Module {
    const module = b.createModule(.{
        .root_source_file = b.path(b.fmt("tools/gate/{s}.zig", .{name})),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const host_shared = create_host_shared(b);
    module.addImport("safe_root", host_shared.safe_root);
    if (b.graph.host.result.os.tag != .windows) module.link_libc = true;
    if (std.mem.eql(u8, name, "triage") or std.mem.eql(u8, name, "gate")) {
        module.addImport("failure_lines", b.createModule(.{
            .root_source_file = b.path("server/src/harness/failure_lines.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }));
    }
    const smoke = std.mem.eql(u8, name, "smoke");
    // The smoke drives ymir-tui in a pseudo terminal with the clients' terminal model.
    if (smoke) {
        const pty = b.createModule(.{
            .root_source_file = b.path("shared/pty.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
            .link_libc = true,
        });
        if (b.graph.host.result.os.tag != .windows) {
            const vt = b.createModule(.{
                .root_source_file = b.path("shared/vt/root.zig"),
                .target = b.graph.host,
                .optimize = .Debug,
            });
            pty.addImport("vt", vt);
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
    "p0_driver",
    "bench_arm",
    "codemode_bench",
    "hostlink_probe",
    "backend_conformance",
    "diff_lint",
    "repo_lint",
    "run_bin",
    "verify_table",
    "merge_plan",
    "branch_ledger",
    "orchestration_bench",
    "layer_lint",
    "titan_index",
    "compare_scenes",
    "ui_inspect_mcp",
    "package_gui",
    "compile_shaders",
};
const SQLITE_TOOLS = std.StaticStringMap(void).initComptime(.{
    .{ "hostlink_probe", {} },
    .{ "branch_ledger", {} },
    .{ "orchestration_bench", {} },
});
const PNG_TOOLS = std.StaticStringMap(void).initComptime(.{
    .{ "compare_scenes", {} },
});

fn tool_module(b: *std.Build, name: []const u8) *std.Build.Module {
    const module = b.createModule(.{
        .root_source_file = b.path(b.fmt("tools/{s}.zig", .{name})),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    module.addImport("safe_root", create_host_shared(b).safe_root);
    // The scene compare decodes and writes PNG files with the GUI's pure-Zig codec.
    if (PNG_TOOLS.has(name)) {
        module.addAnonymousImport("png", .{ .root_source_file = b.path("ui/gui/png.zig") });
    }
    if (b.graph.host.result.os.tag != .windows) module.link_libc = true;
    // Tools that read project.db share the server's SQLite module.
    if (SQLITE_TOOLS.has(name)) {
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

/// Stages the minimal syntax rule engine sources under one module root for `tools/ast_lint.zig`.
fn create_syntax_rules_module(b: *std.Build, optimize: std.lang.OptimizeMode) *std.Build.Module {
    const wf = b.addWriteFiles();
    _ = wf.addCopyFile(b.path("server/src/syntax/root.zig"), "syntax/root.zig");
    _ = wf.addCopyFile(b.path("server/src/syntax/ast_rules.zig"), "syntax/ast_rules.zig");
    _ = wf.addCopyFile(b.path("server/src/syntax/ast_rules_test.zig"), "syntax/ast_rules_test.zig");
    _ = wf.addCopyFile(b.path("server/src/syntax/ast_query.zig"), "syntax/ast_query.zig");
    _ = wf.addCopyFile(b.path("server/src/syntax/grammars.zig"), "syntax/grammars.zig");
    _ = wf.addCopyFile(b.path("server/src/syntax/cut_text.zig"), "syntax/cut_text.zig");
    _ = wf.addCopyFile(b.path("server/src/syntax/test_blocks.zig"), "syntax/test_blocks.zig");
    _ = wf.addCopyFile(b.path("server/src/syntax/ts.zig"), "syntax/ts.zig");
    _ = wf.addCopyDirectory(b.path("server/src/syntax/queries"), "syntax/queries", .{});
    _ = wf.addCopyFile(b.path("server/src/scout/finder.zig"), "scout/finder.zig");
    _ = wf.addCopyFile(b.path("server/src/search/stop.zig"), "search/stop.zig");
    const entry = wf.add("root.zig", "pub const syntax = @import(\"syntax/root.zig\");\n");
    return b.createModule(.{
        .root_source_file = entry,
        .target = b.graph.host,
        .optimize = optimize,
        .link_libc = true,
    });
}
/// The tool program tools/NAME.zig, built for this machine.
fn tool_exe(b: *std.Build, name: []const u8) *std.Build.Step.Compile {
    return b.addExecutable(.{ .name = name, .root_module = tool_module(b, name) });
}

/// A grammar built into the binary: its build.zig.zon dependency, the folder of its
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
    optimize: std.lang.OptimizeMode,
) StbPng {
    const stb_png = b.createModule(.{
        .root_source_file = b.path("server/src/agent/stb_png.zig"),
        .target = target,
        .optimize = optimize,
    });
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
