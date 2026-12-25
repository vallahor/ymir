//! The session's production tools. The agent gets the harness tools, the MCP tools and
//! `codemode{code}`. A codemode script calls the harness tools, the MCP tools and
//! the plugin tools through one catalog; codemode checks each nested call with the policy gate
//! on its final arguments before it starts.
//!
//! Definitions come from the tree-sitter finder: a user grammar of the grammar store first,
//! then a built-in grammar, then a pinned grammar downloaded and compiled on its first use;
//! the line finder reads a file with none. The download and the compile are bash calls of the
//! harness: the policy checks each command and the sandbox runs it. The compiler writes into
//! the temporary folder (a sandbox write root), and the library is then copied into the store.
const std = @import("std");
const prompt_texts = @import("../prompts/texts.zig");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Clock = @import("../clock.zig").Clock;
const types = @import("../providers/types.zig");
const tools_module = @import("../agent/tools.zig");
const seam = @import("agent.zig");
const native_agent = @import("../agent/agent.zig");
const Harness = @import("../harness/harness.zig");
const harness_catalog = @import("../harness/catalog.zig");
const catalog_module = @import("../codemode/catalog.zig");
const AgentTool = @import("../codemode/agent_tool.zig");
const DiskCache = @import("../code_ir/disk_cache.zig");
const SpecTests = @import("../codemode/SpecTests.zig");
const codemode_module = @import("../codemode/codemode.zig");
const description = @import("../codemode/description.zig");
const model_tools = @import("model_tools.zig");
const outcome_pieces = @import("../harness/outcome_pieces.zig");
const InstallTools = @import("../syntax/install_tools.zig");
const net = @import("../sandbox/net.zig");
const tooling = @import("../codemode/tooling.zig");
const Store = @import("../syntax/installer.zig");
const TreeFinder = @import("../syntax/tree_finder.zig");
const scout_tool = @import("../scout/tool.zig");
const RecallStore = @import("../scout/store.zig");
const repo_query = @import("../scout/repo_query.zig");
const DiskTree = @import("../scout/tree.zig").DiskTree;
const languages = @import("../settings/languages.zig");
const mcp = @import("../mcp/root.zig");
const guard_module = @import("../sandbox/guard.zig");
const Profile = @import("../sandbox/profile.zig");
const admission = @import("../sandbox/admission.zig");
const SandboxLevel = @import("../sandbox/level.zig").Level;
const capability = @import("../codemode/capability.zig");
const Host = @import("../plugin/host.zig");
const Registry = @import("../plugin/registry.zig");
const Coordination = @import("coordination.zig");
const Stream = @import("../codemode/stream.zig");
const checks_config = @import("../codemode/checks_config.zig");
const Check = @import("../checks/Check.zig");
const CheckCatalog = @import("CheckCatalog.zig");
const GitStateCatalog = @import("../git/StateCatalog.zig");
const TestRunCatalog = @import("../codemode/TestRunCatalog.zig");
const prerun_module = @import("../policy/prerun.zig");
const PolicyGate = @import("../policy/gate.zig");
const ask_card = @import("ask_card.zig");
const harness_tools = @import("../harness/agent_tools.zig");
const platform_paths = @import("../platform/paths.zig");
const SystemClock = @import("../clock.zig").SystemClock;
const prompt = @import("../agent/prompt.zig");
const SkillSession = @import("skill_session.zig");
const reload_slot = @import("reload_slot.zig");
const ReloadSlot = reload_slot.Slot;

const Tools = tools_module.Tools;
const Catalog = catalog_module.Catalog;
const Tool = catalog_module.Tool;
const Result = catalog_module.Result;
const CallId = catalog_module.CallId;

pub const Inputs = struct {
    gpa: Allocator,
    io: Io,
    clock: Clock,
    harness: *Harness,
    /// The harness tools and the session's MCP tools; it outlives the catalog.
    mcp_set: *mcp.tools.Set,
    /// The agent's policy gate: nested calls pass it.
    gate: seam.Gate,
    /// The absolute work folder.
    root: []const u8,
    /// The grammar store root (`<state>/grammars`).
    grammar_root: []const u8,
    /// The environment of project checkers.
    env: []const []const u8,
    /// The PATH project checkers are looked for in.
    path_env: []const u8,
    guard: guard_module.Guard,
    /// The session's network (`sandbox_net` and its allowlist), replaced by a live settings
    /// reload: a grammar download host must pass it. Null: an empty list.
    network: ?*net.Shared = null,
    /// The `auto_download` setting: off, nothing downloads or compiles by itself.
    auto_download: bool = false,
    session: []const u8,
    /// The session's plugins; it outlives the catalog. Null: no plugin tools.
    plugins: ?*Host = null,
    /// The coordination tools (start{}, msg, wait and the others), put on top of the catalog
    /// that codemode calls; it outlives the catalog. Null: none.
    coordination: ?*Coordination = null,
    skills: ?*SkillSession = null,
    /// The slot of reload_settings{}; it outlives the catalog. Null: no such tool.
    reload: ?*ReloadSlot = null,
    /// What a codemode call runs while its arguments stream (setting `codemode_stream`).
    stream_mode: Stream.Mode = .on,
    test_reuse: Harness.TestReuse.Mode = .on,
    /// The policy of the pre-run check and of the stream's layer probe; null: neither.
    policy: ?*PolicyGate = null,
    /// The test runners and the gate of checks.json; the strings outlive the catalog.
    checks: checks_config.Config = .{},
    /// The outcome pieces of the session: the edit tool's text and fields follow them.
    outcome: outcome_pieces.Pieces = outcome_pieces.DEFAULT,
};

/// The production catalog of one session. It must not move after `start`.
pub const SessionCatalog = struct {
    gpa: Allocator,
    io: Io,
    harness: *Harness,
    install: InstallTools,
    store: Store,
    trees: TreeFinder,
    root_dir: Io.Dir,
    disk: DiskTree,
    recalls: RecallStore,
    watches: scout_tool.Watches,
    harness_view: HarnessView,
    scout: scout_tool.Scout,
    /// The background CodeIr pre-warm of the checkout; null: none runs.
    code_ir_warm: ?*repo_query.CodeIrBackgroundWarm,
    check: Check,
    check_catalog: CheckCatalog,
    git_state_catalog: GitStateCatalog,
    test_run_catalog: TestRunCatalog,
    mcp_catalog: McpCatalog,
    plugin_catalog: PluginCatalog,
    codemode: AgentTool,
    policy_hooks: PolicyHooks,
    /// The policy whose read rules the in-process path checks use; null: no policy.
    access_policy: ?*PolicyGate,
    agent_tools: AgentTools,
    probe: tooling.SystemProbe,
    /// The project's code file types, listed once by the initial tooling census.
    file_types: FileTypes,
    file_types_arena: std.heap.ArenaAllocator,
    tooling_mutex: Io.Mutex,
    tooling_done: Io.Event,
    tooling_state: ToolingCensusState,
    tooling_root: []u8,
    tooling_census: ?Io.Future(void),

    const FileTypes = union(enum) {
        pending,
        unavailable,
        listed: []const tooling.FileType,
    };

    const ToolingCensusState = enum(u8) { idle, running, ready };

    /// The language table until the runner gives the session's (`set_table`).
    const EMPTY_TABLE: languages.Table = .{};

    pub fn start(session: *SessionCatalog, inputs: Inputs) !void {
        const gpa = inputs.gpa;
        const io = inputs.io;
        var tag: [8]u8 = undefined;
        io.random(&tag);
        for (&tag) |*c| c.* = 'a' + c.* % 26;
        session.gpa = gpa;
        session.io = io;
        session.harness = inputs.harness;
        // The server installs grammars itself: the download host passes the session's network,
        // and the compile runs in the sandbox, writing only the install's `.tmp` folder.
        session.install = .{
            .gpa = gpa,
            .io = io,
            .clock = inputs.clock,
            .guard = inputs.guard,
            .env = inputs.env,
            .path_env = inputs.path_env,
            .shared_net = inputs.network,
            .rules = if (inputs.policy) |gate| .{
                .context = gate,
                .decide = gate_net_rule,
            } else null,
        };
        try session.store.init(.{
            .gpa = gpa,
            .io = io,
            .root = inputs.grammar_root,
            .network = session.install.network(),
            .compiler = .{ .context = session, .vtable = &COMPILER },
            .auto_download = inputs.auto_download,
        });
        errdefer session.store.deinit();
        session.trees = .{ .io = io, .store = &session.store };
        errdefer session.trees.deinit();
        session.root_dir = try Io.Dir.cwd().openDir(io, inputs.root, .{});
        errdefer session.root_dir.close(io);
        session.disk = .{ .io = io, .root = session.root_dir };
        session.recalls = .init(gpa, tag[0..RecallStore.TAG_BYTES].*);
        session.recalls.root = inputs.root;
        session.watches = .{ .gpa = gpa, .io = io };
        errdefer session.recalls.deinit();
        if (session.recalls.ast_cache.code_ir_mode != .off) {
            // A read-only, locked or broken checkout cache is not fatal: the scans lower again.
            session.recalls.disk_cache = DiskCache.open_checkout(
                gpa,
                io,
                session.root_dir,
                .{},
            ) catch |err|
                switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => null,
                };
        }
        errdefer session.close_disk_cache();
        inputs.harness.library_roots.scope = if (inputs.policy) |gate| .{
            .context = gate,
            .check = library_read_refusal,
            .tool_check = library_tool_refusal,
        } else null;
        session.scout = .{
            .library_roots = &inputs.harness.library_roots,
            .searcher = &inputs.harness.search,
            .io = io,
            .tree = session.disk.tree(),
            .finder = session.trees.finder(),
            .store = &session.recalls,
            .watches = &session.watches,
            .secrets = inputs.harness.spill.secrets,
            .session = inputs.session,
            .watch_scope = if (inputs.policy) |gate| .{
                .context = gate,
                .check = watch_read_refusal,
            } else null,
            .read_scope = if (inputs.policy) |gate| .{
                .context = gate,
                .check = scout_read_refusal,
            } else null,
        };
        // The scout and the checkout cache are ready: warm the CodeIr cache in the background.
        session.code_ir_warm = try repo_query.CodeIrBackgroundWarm.start(gpa, &session.scout);
        errdefer if (session.code_ir_warm) |warm| warm.stop();
        session.harness_view = try .init(gpa, inputs.harness.script_catalog());
        errdefer session.harness_view.deinit(gpa);
        session.harness_view.set_outcome(inputs.outcome);
        session.check = .{
            .io = io,
            .clock = inputs.clock,
            .root = inputs.root,
            .env = inputs.env,
            .path_env = inputs.path_env,
            .guard = inputs.guard,
            .gate = inputs.gate,
            .checks = &session.codemode.checks,
            .table = &EMPTY_TABLE,
            .finder = session.trees.finder(),
        };
        session.check_catalog = try .init(
            gpa,
            session.harness_view.catalog(),
            &session.check,
            &session.harness.admission,
        );
        errdefer session.check_catalog.deinit();
        session.git_state_catalog = try .init(
            gpa,
            io,
            session.check_catalog.catalog(),
            inputs.root,
            &session.codemode.env,
        );
        errdefer session.git_state_catalog.deinit();
        session.test_run_catalog = try .init(
            gpa,
            session.git_state_catalog.catalog(),
            &session.codemode,
        );
        errdefer session.test_run_catalog.deinit();
        session.mcp_catalog = try .init(gpa, session.test_run_catalog.catalog(), inputs.mcp_set);
        errdefer session.mcp_catalog.deinit();
        assert(inputs.mcp_set.entries.len <= mcp.tools.TOTAL_TOOLS_MAX);
        const mcp_count: u32 = @intCast(inputs.mcp_set.entries.len);
        session.plugin_catalog = .init(
            gpa,
            session.mcp_catalog.catalog(),
            mcp_count,
            inputs.plugins,
        );
        errdefer session.plugin_catalog.deinit();
        session.plugin_catalog.mcp_set = inputs.mcp_set;
        session.plugin_catalog.mcp_generation = inputs.mcp_set.generation;
        try session.plugin_catalog.set_skills(inputs.skills, inputs.reload);
        session.access_policy = inputs.policy;
        const inner: Catalog = .{
            .context = &session.plugin_catalog,
            .vtable = &.{
                .list = PluginCatalog.list,
                .start = PluginCatalog.start,
                .wait = PluginCatalog.wait,
                .access = session_access,
            },
        };
        // The coordination owns its layer: its deinit frees it.
        const top = if (inputs.coordination) |coordination| top: {
            coordination.scout = &session.scout;
            coordination.coordinator.scout = .{
                .scout = &session.scout,
                .gate = inputs.gate,
                .query_handles = &coordination.query_state.virtual_handles,
            };
            break :top try coordination.catalog(inner);
        } else inner;
        session.codemode = .{
            .gpa = gpa,
            .io = io,
            .catalog = top,
            .gate = inputs.gate,
            .mode = inputs.stream_mode,
            .outcome = inputs.outcome,
            .checks = inputs.checks,
            .log_dir = inputs.harness.spill.dir,
            .secrets = inputs.harness.spill.secrets,
            .workspace = .{ .io = io, .root = inputs.root, .index_cache = &inputs.harness.changed },
            .test_harness = inputs.harness,
        };
        inputs.harness.test_reuse.configure(io, inputs.test_reuse);
        session.codemode.session_store.scout_store = &session.recalls;
        session.codemode.explore.finder = session.trees.finder();
        session.codemode.explore.searcher = &inputs.harness.search;
        if (inputs.coordination) |coordination| {
            coordination.red_green_runtime = .{ .harness = inputs.harness, .gate = inputs.gate };
            session.codemode.coordination = coordination.helpers();
            session.codemode.virtual_handles = &coordination.query_state.virtual_handles;
            session.codemode.consultant = coordination.coordinator.caller.role == .consultant;
        }
        if (inputs.policy) |policy| {
            session.policy_hooks = .{ .gate = policy };
            session.codemode.prerun = session.policy_hooks.prerun();
            session.codemode.probe = session.policy_hooks.probe();
        }
        errdefer session.codemode.deinit();
        session.agent_tools = try .init(gpa, inputs.mcp_set, &session.codemode, inputs.plugins);
        errdefer comptime unreachable;
        session.probe = .init(gpa, io, &EMPTY_TABLE, inputs.path_env);
        session.probe.store = &session.store;
        session.file_types = .pending;
        session.file_types_arena = .init(gpa);
        session.tooling_mutex = .init;
        session.tooling_done = .unset;
        session.tooling_state = .idle;
        session.tooling_root = &.{};
        session.tooling_census = null;
        // The read and grep definition forms use the same finder.
        inputs.harness.context.finder = session.trees.finder();
        // A missing file's recovery search passes the same hard lock as grep.
        // The policy's read rules and, with the sandbox on, its hide list and home secrets.
        // `admission.base` is set with no shells too; `procs` only once they start.
        const scoped = inputs.policy != null or inputs.harness.admission.base != null;
        inputs.harness.context.search_scope = if (scoped) .{
            .context = session,
            .check = search_read_refusal,
        } else null;
        inputs.harness.context.read_scope = if (scoped) .{
            .context = session,
            .check = harness_read_refusal,
        } else null;
    }

    const COMPILER: Store.Compiler.VTable = .{ .found = compiler_found, .run = compile };

    fn compiler_found(ctx: *anyopaque, arena: Allocator, program: []const u8) Allocator.Error!bool {
        const session: *SessionCatalog = @ptrCast(@alignCast(ctx));
        return session.install.found(arena, program);
    }

    fn compile(
        ctx: *anyopaque,
        arena: Allocator,
        argv: []const []const u8,
        writable: []const u8,
        diagnostics: ?*Store.ToolDiagnostics,
    ) Store.ToolCallError!void {
        const session: *SessionCatalog = @ptrCast(@alignCast(ctx));
        const profile = session.harness.admission.select();
        return session.install.run(arena, argv, writable, diagnostics, profile);
    }

    /// Cancels and joins the background tooling census if it is still running.
    /// Call before freeing any table passed to `set_table`.
    pub fn stop_tooling_census(session: *SessionCatalog) void {
        if (session.tooling_census) |*future| {
            future.cancel(session.io);
            session.tooling_census = null;
        }
    }

    /// Writes the queued CodeIr records and closes the checkout cache; no scan may run.
    fn close_disk_cache(session: *SessionCatalog) void {
        const cache = session.recalls.disk_cache orelse return;
        session.recalls.disk_cache = null;
        cache.close();
    }

    /// No call may be open: the agent is gone.
    pub fn deinit(session: *SessionCatalog) void {
        if (session.code_ir_warm) |warm| warm.stop();
        session.stop_tooling_census();
        session.codemode.spec.cancel(session.gpa, session.io);
        session.codemode.spec.join(session.io);
        session.gpa.free(session.tooling_root);
        session.harness.context.finder = null;
        session.harness.context.search_scope = null;
        session.harness.context.read_scope = null;
        session.file_types_arena.deinit();
        session.probe.deinit();
        session.agent_tools.deinit(session.gpa);
        session.codemode.deinit();
        session.plugin_catalog.deinit();
        session.mcp_catalog.deinit();
        session.test_run_catalog.deinit();
        session.git_state_catalog.deinit();
        session.check_catalog.deinit();
        session.harness_view.deinit(session.gpa);
        session.watches.clear();
        session.close_disk_cache();
        session.recalls.deinit();
        session.root_dir.close(session.io);
        session.trees.deinit();
        session.store.deinit();
        session.* = undefined;
    }

    /// The agent's tools: built-in tools, plugin tools, then MCP tools.
    pub fn tools(session: *SessionCatalog) Tools {
        return session.agent_tools.tools();
    }

    /// The language table of the session's settings; it must outlive the catalog.
    pub fn set_table(session: *SessionCatalog, table: *const languages.Table) void {
        session.check.table = table;
        session.codemode.checks.languages = table.*;
        session.probe.table = table;
    }

    /// Starts the initial file-type tooling census off the startup path so runner wiring does
    /// not block on `git ls-files`. Callers of `tooling_block` or `tooling_source` await its
    /// cached result on demand; `deinit` cancels and joins it cleanly.
    pub fn start_tooling_census(
        session: *SessionCatalog,
        root: []const u8,
    ) Allocator.Error!void {
        session.tooling_mutex.lockUncancelable(session.io);
        if (session.tooling_state != .idle or session.file_types != .pending) {
            session.tooling_mutex.unlock(session.io);
            return;
        }
        const owned_root = session.gpa.dupe(u8, root) catch |err| {
            session.tooling_mutex.unlock(session.io);
            return err;
        };
        session.tooling_root = owned_root;
        session.tooling_state = .running;
        session.tooling_done.reset();
        session.tooling_mutex.unlock(session.io);
        // Spawn outside `tooling_mutex`: `io.async` may run inline if the pool is full.
        session.tooling_census = session.io.async(run_tooling_census, .{session});
    }

    fn compute_file_types(
        session: *SessionCatalog,
        scratch: Allocator,
        root: []const u8,
    ) Allocator.Error!FileTypes {
        if (try tooling.list_files(scratch, session.io, root, session.check.env)) |listing| {
            const table = if (session.probe.table.entries.len == 0)
                try languages.merge(scratch, &.{})
            else
                session.probe.table.*;
            const kept = session.file_types_arena.allocator();
            const listed = tooling.file_types(kept, listing, &table) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.ListingTooLarge => return .unavailable,
            };
            return .{ .listed = listed };
        }
        return .unavailable;
    }

    fn run_tooling_census(session: *SessionCatalog) void {
        var scratch_state: std.heap.ArenaAllocator = .init(session.gpa);
        defer scratch_state.deinit();
        const listed = compute_file_types(
            session,
            scratch_state.allocator(),
            session.tooling_root,
        ) catch .unavailable;
        session.tooling_mutex.lockUncancelable(session.io);
        session.file_types = listed;
        session.tooling_state = .ready;
        session.tooling_mutex.unlock(session.io);
        session.tooling_done.set(session.io);
    }

    fn ensure_file_types(
        session: *SessionCatalog,
        arena: Allocator,
        root: ?[]const u8,
    ) Allocator.Error!void {
        session.tooling_mutex.lockUncancelable(session.io);
        switch (session.tooling_state) {
            .ready => {
                session.tooling_mutex.unlock(session.io);
                return;
            },
            .running => {
                session.tooling_mutex.unlock(session.io);
                session.tooling_done.waitUncancelable(session.io);
                return;
            },
            .idle => {
                if (session.file_types != .pending) {
                    session.tooling_state = .ready;
                    session.tooling_mutex.unlock(session.io);
                    return;
                }
                const target = root orelse {
                    session.tooling_mutex.unlock(session.io);
                    return;
                };
                session.tooling_state = .running;
                session.tooling_done.reset();
                session.tooling_mutex.unlock(session.io);
                const listed = compute_file_types(session, arena, target) catch |err| {
                    session.tooling_mutex.lockUncancelable(session.io);
                    session.tooling_state = .idle;
                    session.tooling_mutex.unlock(session.io);
                    session.tooling_done.set(session.io);
                    return err;
                };
                session.tooling_mutex.lockUncancelable(session.io);
                session.file_types = listed;
                session.tooling_state = .ready;
                session.tooling_mutex.unlock(session.io);
                session.tooling_done.set(session.io);
            },
        }
    }

    fn current_file_types(session: *SessionCatalog) FileTypes {
        session.tooling_mutex.lockUncancelable(session.io);
        defer session.tooling_mutex.unlock(session.io);
        return session.file_types;
    }

    /// The code tooling block of the files under `root` now; "" when no tool covers a type.
    /// The files are listed at the first call only; each call checks the tools again.
    pub fn tooling_block(
        session: *SessionCatalog,
        arena: Allocator,
        root: []const u8,
    ) Allocator.Error![]const u8 {
        try session.ensure_file_types(arena, root);
        return switch (session.current_file_types()) {
            .pending => unreachable,
            .unavailable => "",
            .listed => |listed| tooling.section(arena, listed, session.probe.probe()),
        };
    }

    /// The codemode description of `options` in the agent's schemas from now on, with the
    /// tree-sitter line of the file types `tooling_block` listed against the probe now.
    pub fn describe(session: *SessionCatalog, options: description.Options) Allocator.Error!void {
        var full = options;
        full.powershell = session.harness.powershell_version() != null;
        full.tree_sitter = session.covers(.tree_sitter);
        full.disabled_caps.setUnion(session.codemode.disabled_caps());
        {
            var check_scratch: std.heap.ArenaAllocator = .init(session.gpa);
            defer check_scratch.deinit();
            const cs = check_scratch.allocator();
            if (!full.has_check and session.codemode.catalog.find("check") != null) {
                full.has_check = try session.codemode.checks.has_check_tool(cs);
            }
            if (!full.has_tests and session.codemode.catalog.find("test_run") != null) {
                // Read-only / reviewer PolicyGate allows only explicit checks.json runners.
                full.has_tests = if (full.allows_edit())
                    try session.codemode.checks.has_tests_runner(cs)
                else
                    session.codemode.checks.runner("tests") != null;
            }
            if (!full.has_mcp) {
                if (session.plugin_catalog.mcp_set) |ms| full.has_mcp = ms.entries.len > 0;
            }
        }
        if (session.codemode.coordination != null) {
            if (full.subagent_available == null) {
                full.subagent_available = full.form.plans() and
                    session.codemode.catalog.find("subagent") != null;
            }
            if (full.commitment_available == null) {
                full.commitment_available = full.form.plans();
            }
        }
        return session.agent_tools.describe(full);
    }

    /// Codemode's description for a bridge that offers codemode alone (the MCP server of a
    /// Claude Code or Antigravity backend): the text of the last `describe` in its tools-only
    /// form, the one the native agent sends in the tools mode `codemode`. Not described yet:
    /// codemode's own text.
    pub fn codemode_only_description(
        session: *const SessionCatalog,
        arena: Allocator,
    ) Allocator.Error![]const u8 {
        var options = session.agent_tools.options orelse
            return prompt_texts.get(.tools, .codemode);
        options.tools_only = true;
        return description.build(arena, options);
    }

    /// The codemode preference of a settings change: the next request sends the descriptions
    /// built with it, and the pin adopts them. Any thread.
    pub fn set_preferred(session: *SessionCatalog, preferred: bool) void {
        session.agent_tools.set_preferred(preferred);
    }

    /// Codemode is the only tool the agent sends (the tools mode `codemode`): the next request
    /// sends the codemode description without the direct-call clause. Any thread.
    pub fn set_tools_only(session: *SessionCatalog, tools_only: bool) void {
        session.agent_tools.set_tools_only(tools_only);
    }

    /// The capabilities the policy and the sandbox network deny: codemode projects them out
    /// from its next run, and the next request sends the descriptions without them. Any thread.
    pub fn set_disabled_caps(session: *SessionCatalog, caps: codemode_module.CapabilitySet) void {
        session.codemode.set_disabled_caps(caps);
    }

    /// The tooling recheck of the agent: the listed file types against the probe now.
    pub fn tooling_source(session: *SessionCatalog) tooling.Source {
        return .{ .context = session, .block = tooling_again };
    }

    /// The block now; the codemode description follows the tooling too. The pin keeps the one
    /// it sent; the notice names the lines it lacks (tooling.Block.notice).
    fn tooling_again(context: *anyopaque, arena: Allocator) Allocator.Error![]const u8 {
        const session: *SessionCatalog = @ptrCast(@alignCast(context));
        try session.ensure_file_types(arena, null);
        try session.agent_tools.retool(session.covers(.tree_sitter));
        return switch (session.current_file_types()) {
            .pending, .unavailable => "",
            .listed => |listed| tooling.section(arena, listed, session.probe.probe()),
        };
    }

    fn covers(session: *SessionCatalog, tool: tooling.Tool) bool {
        return switch (session.current_file_types()) {
            .pending, .unavailable => true,
            .listed => |listed| tooling.covers_any(listed, session.probe.probe(), tool),
        };
    }
};

/// The harness catalog as a codemode catalog, plus the recursive call refusal.
/// A call the harness refuses because too many are open ends failed when it is waited for.
const HarnessView = struct {
    inner: harness_catalog.Catalog,
    tools: []Tool,

    const VTABLE: Catalog.VTable = .{ .list = list, .start = start, .wait = wait };
    /// The id bit of a call the harness refused: no harness call has it.
    const REFUSED_BIT: u32 = 1 << 30;
    const REFUSED_TEXT = "too many calls are open; wait for some, then call again";

    fn init(gpa: Allocator, inner: harness_catalog.Catalog) Allocator.Error!HarnessView {
        const listed = inner.list();
        const converted = try gpa.alloc(Tool, listed.len + 1);
        for (listed, converted[0..listed.len]) |tool, *out| out.* = .{
            .name = tool.name,
            .description = tool.description,
            .schema_json = tool.schema_json,
            .effect = switch (tool.effect) {
                .read => .read,
                .write => .write,
                .process => .process,
                .agents => .agents,
            },
            .fields = tool.fields,
            .path_scoped = tool.path_scoped,
            // A native tool's schema lists every field it takes (tool_fields.zig).
            .strict = harness_catalog.kind_of(tool.name) != null,
            .nested_refusal = tool.nested_refusal,
        };
        // The script can inspect its own entry but cannot dispatch it.
        converted[listed.len] = .{
            .name = AgentTool.NAME,
            .description = AgentTool.DESCRIPTION,
            .schema_json = AgentTool.SCHEMA,
            .effect = .process,
            .nested_refusal = "recursive codemode is not supported",
        };
        return .{ .inner = inner, .tools = converted };
    }

    /// The edit tool gets the text and the fields of the outcome pieces, as the agent's edit
    /// tool has. The catalogs above copy the tools, so this runs before they are made.
    fn set_outcome(view: *HarnessView, outcome: outcome_pieces.Pieces) void {
        const edit = model_tools.edit(outcome.contains(.near), outcome.contains(.staged));
        for (view.tools) |*tool| {
            if (harness_catalog.kind_of(tool.name) == .edit) {
                tool.description = edit.description;
                tool.schema_json = edit.schema;
                // Without near, a script's near field is not a field of the tool.
                assert(std.mem.eql(u8, tool.fields[tool.fields.len - 1], "near"));
                if (!outcome.contains(.near)) tool.fields = tool.fields[0 .. tool.fields.len - 1];
            }
        }
    }

    fn deinit(view: *HarnessView, gpa: Allocator) void {
        gpa.free(view.tools);
        view.* = undefined;
    }

    fn catalog(view: *HarnessView) Catalog {
        return .{ .context = view, .vtable = &VTABLE };
    }

    fn list(context: *anyopaque) []const Tool {
        const view: *HarnessView = @ptrCast(@alignCast(context));
        return view.tools;
    }

    fn start(
        context: *anyopaque,
        name: []const u8,
        args_json: []const u8,
        options: catalog_module.StartOptions,
        stop: *const std.atomic.Value(bool),
    ) catalog_module.StartError!CallId {
        const view: *HarnessView = @ptrCast(@alignCast(context));
        if (std.mem.eql(u8, name, AgentTool.NAME)) return error.UnknownTool;
        const id = view.inner.start_with(name, args_json, options, stop) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.UnknownTool => return error.UnknownTool,
            error.TooManyCalls => return @fromBackingInt(@intCast(REFUSED_BIT)),
        };
        assert(@backingInt(id) & REFUSED_BIT == 0);
        return @fromBackingInt(@intCast(@backingInt(id)));
    }

    fn wait(context: *anyopaque, id: CallId, arena: Allocator) error{OutOfMemory}!Result {
        const view: *HarnessView = @ptrCast(@alignCast(context));
        if (@backingInt(id) & REFUSED_BIT != 0) return .{ .text = REFUSED_TEXT, .failed = true };
        const result = try view.inner.wait(@fromBackingInt(@intCast(@backingInt(id))), arena);
        return .{
            .text = result.text,
            .details_json = result.details_json,
            .wire_details = result.wire_details,
            .failed = result.failed,
            .outline_read = result.outline_read,
            .reuse_skipped = result.reuse_skipped,
            .nav = result.nav,
        };
    }
};

/// The agent's tool seam: built-in tools, then plugin and MCP tools. Plugin tools use a
/// short name when it is unique and does not conflict with a reserved name. The schemas are
/// made again when its generation changes. Only the agent asks for the schemas, before a
/// request, and a reload happens at an idle point, so no request holds the old list.
const AgentTools = struct {
    gpa: Allocator,
    /// The harness tools, then the MCP tools.
    inner: Tools,
    /// The harness tools and the MCP tools; a new generation lists other MCP tools.
    mcp_set: *const mcp.tools.Set,
    /// The set generation `schemas` was made from.
    mcp_generation: u32,
    codemode: *AgentTool,
    /// The session's plugins; null: no plugin tools.
    host: ?*Host,
    schemas: []const types.ToolSchema = &.{},
    /// Holds `schemas` and the plugin tool texts.
    memory: std.heap.ArenaAllocator,
    /// The host generation `schemas` was made from; null: not made from the host yet.
    generation: ?u32 = null,
    /// The codemode description of `describe`; "": codemode's own text.
    codemode_text: []const u8 = "",
    /// Bash's description ends with the preference line (`describe`).
    bash_preferred: bool = false,
    /// The options of the last `describe`; null: not described (codemode's own text).
    options: ?description.Options = null,
    /// The tools-only form a tools mode change asks for (`set_tools_only`): 0 none, 1 off, 2 on.
    tools_only_next: std.atomic.Value(u8) = .init(0),
    /// Holds `codemode_text` and the project lines for later descriptions.
    texts: std.heap.ArenaAllocator,

    const VTABLE: Tools.VTable = .{
        .schemas = schemas_of,
        .lane = lane,
        .run = run,
        .stream = stream,
        .settle_stream = settle_stream,
        .folded = folded,
        .request = request,
        .root_hint = root_hint,
        .tracks_codemode_tree = tracks_codemode_tree,
    };

    fn init(
        gpa: Allocator,
        mcp_set: *mcp.tools.Set,
        codemode: *AgentTool,
        host: ?*Host,
    ) Allocator.Error!AgentTools {
        assert(mcp_set.entries.len <= mcp.tools.TOTAL_TOOLS_MAX);
        var out: AgentTools = .{
            .gpa = gpa,
            .inner = mcp_set.tools(),
            .mcp_set = mcp_set,
            .mcp_generation = mcp_set.generation,
            .codemode = codemode,
            .host = host,
            .memory = .init(gpa),
            .texts = .init(gpa),
        };
        errdefer out.memory.deinit();
        try out.make_schemas(&.{});
        return out;
    }

    fn deinit(agent_tools: *AgentTools, gpa: Allocator) void {
        assert(agent_tools.gpa.ptr == gpa.ptr);
        agent_tools.memory.deinit();
        agent_tools.texts.deinit();
        agent_tools.* = undefined;
    }

    /// The schemas from now on: codemode's description is the one of `options` (docs 03b
    /// section 1), and bash's ends with the preference line when the preference is on.
    fn describe(agent_tools: *AgentTools, options: description.Options) Allocator.Error!void {
        var next: std.heap.ArenaAllocator = .init(agent_tools.gpa);
        errdefer next.deinit();
        const arena = next.allocator();
        var owned = options;
        const lines = try arena.alloc([]const u8, options.project_lines.len);
        for (lines, options.project_lines) |*line, source| line.* = try arena.dupe(u8, source);
        owned.project_lines = lines;
        const previous_text = agent_tools.codemode_text;
        const previous_preferred = agent_tools.bash_preferred;
        agent_tools.codemode_text = try description.build(arena, owned);
        agent_tools.bash_preferred = options.preferred;
        errdefer {
            agent_tools.codemode_text = previous_text;
            agent_tools.bash_preferred = previous_preferred;
        }
        if (agent_tools.host) |host| {
            host.mutex.lockUncancelable(host.io);
            defer host.mutex.unlock(host.io);
            try agent_tools.make_schemas(host.tool_entries());
            agent_tools.generation = host.registry.generation;
        } else try agent_tools.make_schemas(&.{});
        agent_tools.texts.deinit();
        agent_tools.texts = next;
        agent_tools.options = owned;
        agent_tools.codemode.bash_preferred = owned.preferred;
    }

    /// The preference in force from the next request: any thread.
    fn set_preferred(agent_tools: *AgentTools, preferred: bool) void {
        agent_tools.codemode.bash_preferred_next.store(if (preferred) .on else .off, .release);
    }

    /// The tools-only form in force from the next request: any thread.
    fn set_tools_only(agent_tools: *AgentTools, tools_only: bool) void {
        agent_tools.tools_only_next.store(if (tools_only) 2 else 1, .release);
    }

    /// The descriptions with the tree-sitter line of the tooling now; the same
    /// descriptions when it did not change. The agent's thread only.
    fn retool(agent_tools: *AgentTools, tree_sitter: bool) Allocator.Error!void {
        var next = agent_tools.options orelse return;
        if (next.tree_sitter == tree_sitter) return;
        next.tree_sitter = tree_sitter;
        try agent_tools.describe(next);
    }

    /// The descriptions with the preference and the tools-only form a change asked for. Out of
    /// memory keeps the old descriptions: the next request tries again.
    fn follow_settings(agent_tools: *AgentTools) void {
        const now = agent_tools.options orelse return;
        var next = now;
        next.preferred = agent_tools.codemode.bash_preference();
        next.tools_only = asked(agent_tools.tools_only_next.load(.acquire)) orelse now.tools_only;
        next.disabled_caps = agent_tools.codemode.disabled_caps();
        if (next.preferred == now.preferred and next.tools_only == now.tools_only and
            next.disabled_caps.eql(now.disabled_caps)) return;
        agent_tools.describe(next) catch |err| switch (err) {
            error.OutOfMemory => {},
        };
    }

    /// The value a `*_next` field asks for; null: no change asked.
    fn asked(next: u8) ?bool {
        return switch (next) {
            0 => null,
            1 => false,
            else => true,
        };
    }

    /// Built-in schemas first, then plugin tools and MCP schemas.
    /// The pin holds `PIN_TOOLS_MAX` tools at most: plugin tools past it are left out.
    fn make_schemas(
        agent_tools: *AgentTools,
        entries: []const Registry.Entry,
    ) Allocator.Error!void {
        var next: std.heap.ArenaAllocator = .init(agent_tools.gpa);
        errdefer next.deinit();
        const arena = next.allocator();
        const inner = agent_tools.inner.schemas();
        const mcp_count = agent_tools.mcp_set.entries.len;
        assert(mcp_count <= inner.len);
        const mcp_at = inner.len - mcp_count;
        const last = agent_tools.codemode.tools().schemas();
        const base_count = inner.len + last.len + std.enums.values(model_tools.Extra).len;
        const room = @as(usize, prompt.PIN_TOOLS_MAX) -| base_count;
        var out: std.ArrayList(types.ToolSchema) = try .initCapacity(
            arena,
            base_count + @min(entries.len, room),
        );
        assert(mcp_at <= prompt.PIN_TOOLS_MAX);
        const outcome = agent_tools.codemode.outcome;
        for (inner[0..mcp_at]) |schema| {
            const kind = harness_catalog.kind_of(schema.name) orelse {
                out.appendAssumeCapacity(schema);
                continue;
            };
            out.appendAssumeCapacity(switch (kind) {
                // The edit tool's text and fields follow the pieces the edit reads.
                .edit => model_tools.edit(outcome.contains(.near), outcome.contains(.staged)),
                .powershell => schema,
                else => model_tools.harness(kind),
            });
        }
        for (out.items) |*schema| {
            schema.description = try prompt_texts.tool_text(arena, schema.description);
        }
        if (agent_tools.bash_preferred) for (out.items) |*schema| {
            if (harness_catalog.kind_of(schema.name) == .bash) schema.description = try arena.print(
                "{s} {s}",
                .{ schema.description, prompt_texts.get(.tools, .bash_preference) },
            );
        };
        assert(last.len == 1);
        var codemode_schema = last[0];
        if (agent_tools.codemode_text.len > 0) {
            codemode_schema.description = agent_tools.codemode_text;
        } else {
            codemode_schema.description = prompt_texts.get(.tools, .codemode);
        }
        out.appendAssumeCapacity(codemode_schema);
        var check_schema = model_tools.extra(.check);
        check_schema.description = prompt_texts.get(.tools, .check);
        out.appendAssumeCapacity(check_schema);
        var plugin_tools: usize = 0;
        for (entries) |entry| {
            if (entry.descriptor != .tool) continue;
            if (plugin_tools == room) break;
            const tool = entry.descriptor.tool;
            const route = try Registry.tool_name(arena, entry.plugin, tool.id);
            const alias = can_alias(tool.id, entries, inner);
            out.appendAssumeCapacity(.{
                .name = if (alias) try arena.dupe(u8, tool.id) else route,
                .route_name = if (alias) route else "",
                .guide_role = .plugin,
                .description = try arena.dupe(u8, tool.description),
                .schema = try arena.dupe(u8, tool.input_schema),
            });
            plugin_tools += 1;
        }
        out.appendSliceAssumeCapacity(inner[mcp_at..]);
        errdefer comptime unreachable;
        agent_tools.memory.deinit();
        agent_tools.memory = next;
        agent_tools.schemas = out.items;
        agent_tools.mcp_generation = agent_tools.mcp_set.generation;
    }

    fn can_alias(
        name: []const u8,
        entries: []const Registry.Entry,
        inner: []const types.ToolSchema,
    ) bool {
        if (mcp.names.is_mcp(name)) return false;
        if (std.mem.startsWith(u8, name, Registry.TOOL_PREFIX)) return false;
        if (harness_catalog.kind_of(name)) |kind| {
            // The active schema below reserves this fallback name only where it exists.
            if (kind != .powershell) return false;
        }
        if (@import("../agent/rewind.zig").name_of(name) != null) return false;
        if (std.meta.stringToEnum(OwnTool, name) != null) return false;
        if (std.meta.stringToEnum(model_tools.Extra, name) != null) return false;
        for (inner) |schema| if (std.mem.eql(u8, schema.name, name)) return false;
        var found = false;
        for (entries) |entry| {
            if (entry.descriptor != .tool) continue;
            if (!std.mem.eql(u8, entry.descriptor.tool.id, name)) continue;
            if (found) return false;
            found = true;
        }
        return found;
    }

    fn tools(agent_tools: *AgentTools) Tools {
        return .{ .context = agent_tools, .vtable = &VTABLE };
    }

    fn schemas_of(context: *anyopaque) []const types.ToolSchema {
        const agent_tools: *AgentTools = @ptrCast(@alignCast(context));
        agent_tools.follow_settings();
        const mcp_same = agent_tools.mcp_generation == agent_tools.mcp_set.generation;
        const host = agent_tools.host orelse {
            if (mcp_same) return agent_tools.schemas;
            // Out of memory keeps the old list: a call to a tool gone since is refused by name.
            agent_tools.make_schemas(&.{}) catch return agent_tools.schemas;
            return agent_tools.schemas;
        };
        host.mutex.lockUncancelable(host.io);
        defer host.mutex.unlock(host.io);
        // The MCP set changes under this mutex (process.zig McpLive): read it again here.
        const same = agent_tools.mcp_generation == agent_tools.mcp_set.generation;
        if (same and agent_tools.generation == host.registry.generation)
            return agent_tools.schemas;
        // Out of memory keeps the old list: a call to a tool gone since is refused by name.
        agent_tools.make_schemas(host.tool_entries()) catch return agent_tools.schemas;
        agent_tools.generation = host.registry.generation;
        return agent_tools.schemas;
    }

    /// Only harness tools have a kind; the agent gives codemode the bash lane itself.
    fn lane(context: *anyopaque, kind: harness_catalog.Kind) tools_module.Lane {
        const agent_tools: *AgentTools = @ptrCast(@alignCast(context));
        return agent_tools.inner.lane(kind);
    }

    fn run(
        context: *anyopaque,
        arena: Allocator,
        call: tools_module.Call,
        stop: *const std.atomic.Value(bool),
    ) tools_module.Result {
        const agent_tools: *AgentTools = @ptrCast(@alignCast(context));
        if (std.meta.stringToEnum(OwnTool, call.name)) |own| switch (own) {
            .codemode => return agent_tools.codemode.tools().run(arena, call, stop),
        };
        // A direct bash call ends the speculative tests{} run (SpecTests.zig).
        if (harness_catalog.kind_of(call.name)) |kind| switch (kind) {
            .bash, .powershell => agent_tools.codemode.spec_discard(arena) catch {
                return .{ .text = "out of memory", .is_error = true };
            },
            .read, .grep, .find, .ls, .edit, .write => {},
        };
        if (std.meta.stringToEnum(model_tools.Extra, call.name)) |kind| {
            const catalog = agent_tools.codemode.catalog;
            const id = catalog.start(@tagName(kind), call.args_json, false, stop) catch |err|
                return .{ .text = @errorName(err), .is_error = true };
            const result = catalog.wait(id, arena) catch |err|
                return .{ .text = @errorName(err), .is_error = true };
            return .{
                .text = result.text,
                .details = result.details_json,
                .is_error = result.failed,
            };
        }
        if (agent_tools.host) |host| {
            // The agent's gate has checked the call as the action `mcp <plugin>/<tool>`.
            if (Registry.split_tool_name(call.name) != null) {
                const outcome = host.call_tool(arena, call.name, call.args_json, .{
                    .stop = stop,
                }) catch return .{
                    .text = "out of memory",
                    .is_error = true,
                };
                return .{ .text = outcome.text, .is_error = outcome.is_error };
            }
        }
        // A direct file tool meets the sandbox's in-process checks, as codemode's calls do.
        if (harness_catalog.kind_of(call.name)) |kind| {
            const owner: *SessionCatalog = @fieldParentPtr("agent_tools", agent_tools);
            if (access_of(owner)) |access| {
                const refusal = capability.tool_refusal(
                    arena,
                    access.profile,
                    kind,
                    call.args_json,
                ) catch return .{ .text = "out of memory", .is_error = true };
                if (refusal) |line| return .{ .text = line, .is_error = true };
            }
        }
        const result = agent_tools.inner.run(arena, call, stop);
        const kind = harness_catalog.kind_of(call.name) orelse return result;
        const session: *SessionCatalog = @fieldParentPtr("agent_tools", agent_tools);
        switch (kind) {
            .bash, .powershell => {},
            .read => if (!result.is_error and call.mention_source_left == null) {
                session.check_catalog.read_completed(arena, call.args_json) catch |err|
                    std.log.warn("check: could not clear the format note: {t}", .{err});
            },
            .edit, .write, .grep, .find, .ls => {},
        }
        return result;
    }

    /// The tools that `run` sends on itself; another name goes to the plugins or the harness.
    const OwnTool = enum { codemode };
    comptime {
        assert(std.mem.eql(u8, @tagName(OwnTool.codemode), AgentTool.NAME));
    }

    /// Only codemode reads its arguments while they stream; it ignores other names.
    fn stream(context: *anyopaque, call: tools_module.Call) bool {
        const agent_tools: *AgentTools = @ptrCast(@alignCast(context));
        return agent_tools.codemode.tools().stream(call);
    }

    fn settle_stream(
        context: *anyopaque,
        arena: Allocator,
        call: tools_module.Call,
        stop: *const std.atomic.Value(bool),
        accepted: bool,
    ) ?tools_module.Result {
        const agent_tools: *AgentTools = @ptrCast(@alignCast(context));
        return agent_tools.codemode.tools().settle_stream(arena, call, stop, accepted);
    }

    fn folded(context: *anyopaque) void {
        const agent_tools: *AgentTools = @ptrCast(@alignCast(context));
        agent_tools.codemode.tools().folded();
    }

    fn request(context: *anyopaque, text: []const u8) void {
        const agent_tools: *AgentTools = @ptrCast(@alignCast(context));
        agent_tools.codemode.tools().request(text);
    }

    /// The harness's root form of a shell command. The agent's tools are the
    /// `agent_tools` of a SessionCatalog (`SessionCatalog.tools`).
    fn root_hint(
        context: *anyopaque,
        arena: Allocator,
        command: []const u8,
    ) error{OutOfMemory}![]const u8 {
        const agent_tools: *AgentTools = @ptrCast(@alignCast(context));
        const session: *SessionCatalog = @fieldParentPtr("agent_tools", agent_tools);
        return session.harness.root_hint(arena, command);
    }

    fn tracks_codemode_tree(context: *anyopaque) bool {
        const agent_tools: *AgentTools = @ptrCast(@alignCast(context));
        return agent_tools.codemode.tools().tracks_codemode_tree();
    }
};

/// Calls in flight in an MCP catalog at most; codemode waits for each call before the next.
const PENDING_MAX: u32 = 8;
/// MCP call ids carry this bit; the inner catalogs never use it.
const MCP_BIT: u32 = 1 << 29;

/// A tool catalog plus the session's MCP tools. An MCP call runs when it starts; its result
/// waits in a slot until it is waited for.
const McpCatalog = struct {
    gpa: Allocator,
    inner: Catalog,
    set: *mcp.tools.Set,
    tools: []const Tool,
    /// The set generation `tools` was made from.
    generation: u32,
    slots: [PENDING_MAX]Slot,

    const Slot = struct {
        used: bool = false,
        memory: std.heap.ArenaAllocator,
        result: Result = .{ .text = "" },
    };

    const VTABLE: Catalog.VTable = .{ .list = list, .start = start, .wait = wait };

    fn init(gpa: Allocator, inner: Catalog, set: *mcp.tools.Set) Allocator.Error!McpCatalog {
        var out: McpCatalog = .{
            .gpa = gpa,
            .inner = inner,
            .set = set,
            .tools = try make_tools(gpa, inner, set),
            .generation = set.generation,
            .slots = undefined,
        };
        for (&out.slots) |*slot| slot.* = .{ .memory = .init(gpa) };
        return out;
    }

    /// The inner tools, then one per MCP entry of `set`. The caller frees it with `gpa`.
    fn make_tools(
        gpa: Allocator,
        inner: Catalog,
        set: *const mcp.tools.Set,
    ) Allocator.Error![]Tool {
        const inner_tools = inner.list();
        // The set's schemas are its inner tools' and then one per MCP entry, in entry order.
        assert(set.schemas.len >= set.entries.len);
        const remote = set.schemas[set.schemas.len - set.entries.len ..];
        const out_tools = try gpa.alloc(Tool, inner_tools.len + remote.len);
        @memcpy(out_tools[0..inner_tools.len], inner_tools);
        for (remote, out_tools[inner_tools.len..]) |schema, *tool| {
            // A server's tool may change anything: it counts as an effect.
            tool.* = .{
                .name = schema.name,
                .description = schema.description,
                .schema_json = schema.schema,
                .effect = .process,
            };
        }
        return out_tools;
    }

    fn deinit(mcp_catalog: *McpCatalog) void {
        for (&mcp_catalog.slots) |*slot| slot.memory.deinit();
        mcp_catalog.gpa.free(mcp_catalog.tools);
        mcp_catalog.* = undefined;
    }

    fn catalog(mcp_catalog: *McpCatalog) Catalog {
        return .{ .context = mcp_catalog, .vtable = &VTABLE };
    }

    /// A new set generation lists its tools; the caller holds the lock the set changes under
    /// (the plugins host's mutex).
    fn list(context: *anyopaque) []const Tool {
        const mcp_catalog: *McpCatalog = @ptrCast(@alignCast(context));
        if (mcp_catalog.generation == mcp_catalog.set.generation) return mcp_catalog.tools;
        // Out of memory keeps the old list: a call to a tool gone since is refused by name.
        const next = make_tools(mcp_catalog.gpa, mcp_catalog.inner, mcp_catalog.set) catch
            return mcp_catalog.tools;
        mcp_catalog.gpa.free(mcp_catalog.tools);
        mcp_catalog.tools = next;
        mcp_catalog.generation = mcp_catalog.set.generation;
        return mcp_catalog.tools;
    }

    fn start(
        context: *anyopaque,
        name: []const u8,
        args_json: []const u8,
        options: catalog_module.StartOptions,
        stop: *const std.atomic.Value(bool),
    ) catalog_module.StartError!CallId {
        const mcp_catalog: *McpCatalog = @ptrCast(@alignCast(context));
        if (!mcp.names.is_mcp(name)) {
            const id = try mcp_catalog.inner.start_with(name, args_json, options, stop);
            assert(@backingInt(id) & MCP_BIT == 0);
            return id;
        }
        for (&mcp_catalog.slots, 0..) |*slot, index| {
            if (slot.used) continue;
            _ = slot.memory.reset(.retain_capacity);
            const ran = mcp_catalog.set.tools().run(
                slot.memory.allocator(),
                .{ .id = "", .name = name, .args_json = args_json },
                stop,
            );
            slot.result = .{ .text = ran.text, .failed = ran.is_error };
            slot.used = true;
            return @fromBackingInt(MCP_BIT | @as(u32, @intCast(index)));
        }
        return error.OutOfMemory;
    }

    fn wait(context: *anyopaque, id: CallId, arena: Allocator) error{OutOfMemory}!Result {
        const mcp_catalog: *McpCatalog = @ptrCast(@alignCast(context));
        const raw: u32 = @backingInt(id);
        if (raw & MCP_BIT == 0) return mcp_catalog.inner.wait(id, arena);
        const index = raw & ~MCP_BIT;
        assert(index < PENDING_MAX);
        const slot = &mcp_catalog.slots[index];
        assert(slot.used);
        slot.used = false;
        return .{ .text = try arena.dupe(u8, slot.result.text), .failed = slot.result.failed };
    }
};

/// Plugin call ids carry this bit; the inner catalogs never use it.
const PLUGIN_BIT: u32 = 1 << 28;

/// A tool catalog plus the published plugin tools `plugin__<plugin>__<tool>`, listed after the
/// inner harness tools and before the inner MCP tools (08-plugins §5.2). Codemode has
/// passed the policy gate on the final arguments before a call starts; the call runs when it
/// starts, and its result waits in a slot. The list follows the host's published set: a
/// reload happens at an idle point only, so no script holds the old list.
const PluginCatalog = struct {
    gpa: Allocator,
    inner: Catalog,
    /// The count of MCP tools at the end of `inner`'s list when `mcp_set` is null.
    mcp_count: u32,
    /// The session's MCP set: its entries are the MCP tools at the end of `inner`'s list, and
    /// a new generation lists them again. Null: `mcp_count` holds.
    mcp_set: ?*const mcp.tools.Set = null,
    /// The set generation `tools` was made from.
    mcp_generation: u32 = 0,
    host: ?*Host,
    skills: ?*SkillSession = null,
    reload: ?*ReloadSlot = null,
    /// The inner harness tools, the plugin tools of `generation`, then the inner MCP tools.
    tools: []const Tool = &.{},
    /// Holds `tools` and the plugin tool names.
    memory: std.heap.ArenaAllocator,
    /// The host generation `tools` was made from; null: not made yet.
    generation: ?u32 = null,
    slots: [PENDING_MAX]Slot,

    const Slot = struct {
        used: bool = false,
        memory: std.heap.ArenaAllocator,
        result: Result = .{ .text = "" },
    };

    const VTABLE: Catalog.VTable = .{ .list = list, .start = start, .wait = wait };

    fn init(gpa: Allocator, inner: Catalog, mcp_count: u32, host: ?*Host) PluginCatalog {
        var out: PluginCatalog = .{
            .gpa = gpa,
            .inner = inner,
            .mcp_count = mcp_count,
            .host = host,
            .memory = .init(gpa),
            .slots = undefined,
        };
        for (&out.slots) |*slot| slot.* = .{ .memory = .init(gpa) };
        return out;
    }

    /// The Lua-only session tools: skill{} and reload_settings{}.
    fn set_skills(
        plugin_catalog: *PluginCatalog,
        skills: ?*SkillSession,
        reload: ?*ReloadSlot,
    ) Allocator.Error!void {
        plugin_catalog.skills = skills;
        plugin_catalog.reload = reload;
        if (plugin_catalog.own_tools()) plugin_catalog.tools = try plugin_catalog.make_tools(&.{});
    }

    fn own_tools(plugin_catalog: *const PluginCatalog) bool {
        return plugin_catalog.skills != null or plugin_catalog.reload != null;
    }

    fn deinit(plugin_catalog: *PluginCatalog) void {
        for (&plugin_catalog.slots) |*slot| slot.memory.deinit();
        plugin_catalog.memory.deinit();
        plugin_catalog.* = undefined;
    }

    fn catalog(plugin_catalog: *PluginCatalog) Catalog {
        return .{ .context = plugin_catalog, .vtable = &VTABLE };
    }

    fn list(context: *anyopaque) []const Tool {
        const plugin_catalog: *PluginCatalog = @ptrCast(@alignCast(context));
        const host = plugin_catalog.host orelse {
            if (!plugin_catalog.own_tools()) return plugin_catalog.inner.list();
            if (plugin_catalog.mcp_same()) return plugin_catalog.tools;
            // Out of memory keeps the old list: a call to a tool gone since is refused by name.
            plugin_catalog.tools = plugin_catalog.make_tools(&.{}) catch
                return plugin_catalog.tools;
            return plugin_catalog.tools;
        };
        host.mutex.lockUncancelable(host.io);
        defer host.mutex.unlock(host.io);
        if (plugin_catalog.mcp_same() and plugin_catalog.generation == host.registry.generation)
            return plugin_catalog.tools;
        // Out of memory keeps the old list: a call to a tool gone since is refused by name.
        plugin_catalog.tools = plugin_catalog.make_tools(host.tool_entries()) catch
            return plugin_catalog.tools;
        plugin_catalog.generation = host.registry.generation;
        return plugin_catalog.tools;
    }

    fn make_tools(
        plugin_catalog: *PluginCatalog,
        entries: []const Registry.Entry,
    ) Allocator.Error![]const Tool {
        var next: std.heap.ArenaAllocator = .init(plugin_catalog.gpa);
        errdefer next.deinit();
        const arena = next.allocator();
        const inner_tools = plugin_catalog.inner.list();
        const mcp_count = if (plugin_catalog.mcp_set) |set|
            set.entries.len
        else
            plugin_catalog.mcp_count;
        assert(mcp_count <= inner_tools.len);
        const mcp_at = inner_tools.len - mcp_count;
        const own_count: usize = @as(usize, @intFromBool(plugin_catalog.skills != null)) +
            @intFromBool(plugin_catalog.reload != null);
        var out: std.ArrayList(Tool) = try .initCapacity(
            arena,
            inner_tools.len + entries.len + own_count,
        );
        out.appendSliceAssumeCapacity(inner_tools[0..mcp_at]);
        if (plugin_catalog.skills != null) out.appendAssumeCapacity(SkillSession.TOOL);
        if (plugin_catalog.reload != null) out.appendAssumeCapacity(reload_slot.TOOL);
        for (entries) |entry| {
            if (entry.descriptor != .tool) continue;
            const tool = entry.descriptor.tool;
            out.appendAssumeCapacity(.{
                .name = try arena.print(
                    "{s}{s}{s}{s}",
                    .{ Registry.TOOL_PREFIX, entry.plugin, Registry.SEPARATOR, tool.id },
                ),
                .description = try arena.dupe(u8, tool.description),
                .schema_json = try arena.dupe(u8, tool.input_schema),
                // A plugin tool is not read-only: it counts as an effect.
                .effect = .process,
            });
        }
        out.appendSliceAssumeCapacity(inner_tools[mcp_at..]);
        errdefer comptime unreachable;
        plugin_catalog.memory.deinit();
        plugin_catalog.memory = next;
        if (plugin_catalog.mcp_set) |set| plugin_catalog.mcp_generation = set.generation;
        return out.items;
    }

    /// The MCP set did not change since `tools` was made.
    fn mcp_same(plugin_catalog: *const PluginCatalog) bool {
        const set = plugin_catalog.mcp_set orelse return true;
        return plugin_catalog.mcp_generation == set.generation;
    }

    fn start(
        context: *anyopaque,
        name: []const u8,
        args_json: []const u8,
        options: catalog_module.StartOptions,
        stop: *const std.atomic.Value(bool),
    ) catalog_module.StartError!CallId {
        const plugin_catalog: *PluginCatalog = @ptrCast(@alignCast(context));
        const skills = if (std.mem.eql(u8, name, SkillSession.TOOL.name))
            plugin_catalog.skills
        else
            null;
        const reload = if (std.mem.eql(u8, name, reload_slot.TOOL.name))
            plugin_catalog.reload
        else
            null;
        const host = if (Registry.split_tool_name(name) != null) plugin_catalog.host else null;
        if (skills == null and reload == null and host == null) {
            const id = try plugin_catalog.inner.start_with(name, args_json, options, stop);
            assert(@backingInt(id) & PLUGIN_BIT == 0);
            return id;
        }
        for (&plugin_catalog.slots, 0..) |*slot, index| {
            if (slot.used) continue;
            _ = slot.memory.reset(.retain_capacity);
            const arena = slot.memory.allocator();
            if (skills) |skill_session| {
                slot.result = try skill_session.call(arena, args_json);
            } else if (reload) |reload_call| {
                slot.result = try reload_call.call(arena, stop, reload_slot.WAIT_MS_MAX);
            } else {
                const outcome = try host.?.call_tool(arena, name, args_json, .{ .stop = stop });
                slot.result = .{ .text = outcome.text, .failed = outcome.is_error };
            }
            slot.used = true;
            return @fromBackingInt(PLUGIN_BIT | @as(u32, @intCast(index)));
        }
        return error.OutOfMemory;
    }

    fn wait(context: *anyopaque, id: CallId, arena: Allocator) error{OutOfMemory}!Result {
        const plugin_catalog: *PluginCatalog = @ptrCast(@alignCast(context));
        const raw: u32 = @backingInt(id);
        if (raw & PLUGIN_BIT == 0) return plugin_catalog.inner.wait(id, arena);
        const index = raw & ~PLUGIN_BIT;
        assert(index < PENDING_MAX);
        const slot = &plugin_catalog.slots[index];
        assert(slot.used);
        slot.used = false;
        return .{ .text = try arena.dupe(u8, slot.result.text), .failed = slot.result.failed };
    }
};

/// The session's policy as codemode's pre-run check and as the stream's layer probe.
const PolicyHooks = struct {
    gate: *PolicyGate,

    fn prerun(hooks: *PolicyHooks) codemode_module.Prerun {
        return .{ .context = hooks, .check = prerun_check };
    }

    fn probe(hooks: *PolicyHooks) Stream.Probe {
        return .{ .context = hooks, .layered = layered, .mode = mode };
    }

    fn mode(context: *anyopaque) @import("../policy/layers.zig").Mode {
        const hooks: *PolicyHooks = @ptrCast(@alignCast(context));
        return hooks.gate.policy.mode;
    }

    fn prerun_check(
        context: *anyopaque,
        arena: Allocator,
        calls: []const prerun_module.LiteralCall,
        parent_id: []const u8,
    ) Allocator.Error![]const u8 {
        const hooks: *PolicyHooks = @ptrCast(@alignCast(context));
        return hooks.gate.prerun(arena, calls, parent_id);
    }

    fn layered(context: *anyopaque) bool {
        const hooks: *PolicyHooks = @ptrCast(@alignCast(context));
        return hooks.gate.layered();
    }
};

/// The access view of codemode's in-process effects (`access_of`).
fn session_access(context: *anyopaque, arena: Allocator) Allocator.Error!?catalog_module.Access {
    _ = arena;
    const plugins: *PluginCatalog = @ptrCast(@alignCast(context));
    const session: *SessionCatalog = @fieldParentPtr("plugin_catalog", plugins);
    return access_of(session);
}

/// The access view of the session now: null in O(1), with no lock, no file read and no
/// allocation, when the policy and the sandbox are both off.
fn access_of(session: *SessionCatalog) ?catalog_module.Access {
    const harness = session.harness;
    // The harness keeps the base profile with no shells too; `procs` is set only with bash.
    const sandbox = harness.admission.base;
    const sandbox_on = sandbox != null and sandbox_switch_on(harness);
    const gate = session.access_policy;
    const policy_on = if (gate) |g| g.is_enabled() else false;
    if (!sandbox_on and !policy_on) return null;
    return .{
        .profile = .{
            .cwd = harness.context.root,
            .io = session.io,
            .sandbox = sandbox,
            .on = sandbox_on,
            .home = harness.context.home,
        },
        .policy = if (policy_on) .{ .context = gate.?, .allows_fn = policy_allows_read } else null,
    };
}

/// The OS sandbox switch for the native tools: the level the last settings read left (a bash
/// command and a settings swap read the files again), so a native tool call takes no lock and
/// reads no settings file. No live setting: the shells' switch, else on.
fn sandbox_switch_on(harness: *Harness) bool {
    if (harness.admission.setting) |*live| return sandbox_cached_on(live);
    if (!harness.has_bash) return true;
    const switch_ = harness.procs.sandbox orelse return true;
    return switch_.on();
}

/// The cached level of `setting` with no lock: a one-byte atomic load. The writer stores it
/// under the setting's mutex; a reader at worst sees the level from just before a change.
fn sandbox_cached_on(setting: *const admission.Setting) bool {
    return @atomicLoad(SandboxLevel, &setting.level_now, .monotonic) != .off;
}

fn policy_allows_read(
    context: *anyopaque,
    arena: Allocator,
    path: []const u8,
) Allocator.Error!bool {
    const gate: *PolicyGate = @ptrCast(@alignCast(context));
    return gate.allows_read(arena, path);
}
/// The read scope of a search's files: the policy's read rules, then the sandbox's hide list
/// and home secrets while it is on.
fn search_read_refusal(
    context: *anyopaque,
    arena: Allocator,
    path: []const u8,
) Allocator.Error![]const u8 {
    const session: *SessionCatalog = @ptrCast(@alignCast(context));
    if (session.access_policy) |gate| {
        if (!try gate.allows_read(arena, path)) return "read refused";
    }
    const line = try sandbox_read_refusal(session, arena, path);
    return if (line.len > 0) "read refused" else "";
}

/// The read scope of a missing file's recovery search: the policy's hard locks, then the
/// sandbox's hide list and home secrets while it is on.
fn harness_read_refusal(
    context: *anyopaque,
    arena: Allocator,
    path: []const u8,
) Allocator.Error![]const u8 {
    const session: *SessionCatalog = @ptrCast(@alignCast(context));
    if (session.access_policy) |gate| {
        const refusal = try gate.scout_read_refusal(arena, path);
        if (refusal.len > 0) return refusal;
    }
    return sandbox_read_refusal(session, arena, path);
}

/// The sandbox's read check of `path` while it is on: "" or the refusal line.
fn sandbox_read_refusal(
    session: *SessionCatalog,
    arena: Allocator,
    path: []const u8,
) Allocator.Error![]const u8 {
    const access = access_of(session) orelse return "";
    if (!access.profile.on) return "";
    return capability.check(arena, access.profile, .read, path);
}

/// Background replay never opens an approval card for a selected file.
fn watch_read_refusal(
    context: *anyopaque,
    arena: Allocator,
    path: []const u8,
) Allocator.Error![]const u8 {
    const gate: *PolicyGate = @ptrCast(@alignCast(context));
    if (try gate.allows_read(arena, path)) return "";
    return "the policy does not allow reads here";
}

fn scout_read_refusal(
    context: *anyopaque,
    arena: Allocator,
    path: []const u8,
) Allocator.Error![]const u8 {
    const gate: *PolicyGate = @ptrCast(@alignCast(context));
    return gate.scout_read_refusal(arena, path);
}

/// Library dispatch and recall both need the full read policy, not only Scout's hard locks.
fn library_read_refusal(
    context: *anyopaque,
    arena: Allocator,
    path: []const u8,
) Allocator.Error![]const u8 {
    return library_tool_refusal(context, arena, .read, path);
}

/// `library_read_refusal` for a path tool's read: a grant card names that tool.
fn library_tool_refusal(
    context: *anyopaque,
    arena: Allocator,
    reader: @import("../harness/library_roots.zig").ReadScope.Reader,
    path: []const u8,
) Allocator.Error![]const u8 {
    const gate: *PolicyGate = @ptrCast(@alignCast(context));
    const lock = try gate.library_read_refusal(arena, @tagName(reader), path);
    if (lock.len > 0) return lock;
    if (try gate.allows_read(arena, path)) return "";
    return "the policy does not allow reads here";
}

/// The session policy's verdict on `net host:port` for a grammar download: the rule that
/// decides, or null when only the mode preset does (the proxy's rule input, net.RuleDecision).
fn gate_net_rule(context: *anyopaque, host: []const u8, port: u16) net.RuleDecision {
    const gate: *PolicyGate = @ptrCast(@alignCast(context));
    var buffer: [320]u8 = undefined;
    const target = std.mem.print(&buffer, "{s}:{d}", .{ host, port }) catch return .deny;
    gate.mutex.lockUncancelable(gate.io);
    defer gate.mutex.unlock(gate.io);
    const verdict = gate.policy.decide(.{ .kind = .net, .target = target });
    if (verdict.layer == .mode) return null;
    return switch (verdict.decision) {
        .allow => .allow,
        .ask => .ask,
        .deny => .deny,
    };
}

const testing = std.testing;

test {
    _ = GitStateCatalog;
    _ = TestRunCatalog;
}

const sc_test = @import("session_catalog_test.zig");

test "session catalog: each catalog layer marks its call ids with its own bit" {
    // Each catalog layer wraps the one below it: a shared bit sends one layer's call to
    // another layer's slots.
    const bits = [_]u32{
        HarnessView.REFUSED_BIT,
        GitStateCatalog.STATE_BIT,
        TestRunCatalog.TEST_RUN_BIT,
        MCP_BIT,
        PLUGIN_BIT,
        CheckCatalog.CHECK_BIT,
        @import("../subagent/tools.zig").COORD_BIT,
    };
    var seen: u32 = 0;
    for (bits) |bit| {
        try testing.expect(std.math.isPowerOfTwo(bit));
        try testing.expectEqual(@as(u32, 0), seen & bit);
        seen |= bit;
    }
}
const Policy = @import("../policy/layers.zig").Policy;
const FakeClock = @import("../clock.zig").FakeClock;

test "session catalog: a grammar download host meets the session's net policy rules" {
    var clock: FakeClock = .{ .wall = 5 };
    const policy = try Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"deny\":\"net raw.githubusercontent.com:*\"}," ++
            "{\"allow\":\"net mirror.example:443\"}]}"},
        .{ .workspace = "/p", .project = "/p" },
    );
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .main, clock.clock());
    defer gate.deinit();
    // A deny rule refuses the default download host, though the default list allows it.
    try testing.expectEqual(
        @as(net.RuleDecision, .deny),
        gate_net_rule(&gate, "raw.githubusercontent.com", 443),
    );
    var network: net.Shared = .{ .list = try .init_default(testing.allocator) };
    defer network.list.deinit(testing.allocator);
    var install: InstallTools = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .clock = clock.clock(),
        .guard = .{ .kind = .passthrough, .available = false },
        .env = &.{},
        .path_env = "",
        .shared_net = &network,
        .rules = .{ .context = &gate, .decide = gate_net_rule },
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings(
        "ymir sandbox: raw.githubusercontent.com:443 is refused by a net policy rule.",
        (try install.refusal(
            arena_state.allocator(),
            "https://raw.githubusercontent.com/o/r/v/src/parser.c",
        )).?,
    );
    // An allow rule decides; no rule leaves the mode preset, which is no rule.
    try testing.expectEqual(
        @as(net.RuleDecision, .allow),
        gate_net_rule(&gate, "mirror.example", 443),
    );
    try testing.expectEqual(
        @as(net.RuleDecision, null),
        gate_net_rule(&gate, "other.example", 443),
    );
}

test "session catalog: plugin calls in a codemode script pass the policy gate on their final arguments" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    try tmp.dir.createDirPath(testing.io, "source");
    try tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "source/plugin.json", .data = sc_test.PLUGIN_MANIFEST },
    );
    try tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "source/plugin.lua", .data = sc_test.PLUGIN_ENTRY },
    );
    var host: Host = try .init(testing.allocator, testing.io, .{
        .plugins_dir = try std.fs.path.join(arena, &.{ base, "plugins" }),
        .store_path = try std.fs.path.join(arena, &.{ base, "plugins.db" }),
        .root = base,
    });
    defer host.deinit();
    try host.install(arena, try std.fs.path.join(arena, &.{ base, "source" }), null);
    try host.set(arena, "demo", .trust, null);
    try host.set(arena, "demo", .enable, null);
    try host.reload(arena, null);

    var clock: FakeClock = .{ .wall = 5 };
    const policy = try Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"allow\":\"mcp demo/greet\"},{\"ask\":\"mcp demo/write\"}," ++
            "{\"deny\":\"mcp demo/fetch\",\"why\":\"no web tools\"}]}"},
        .{ .workspace = "/p", .project = "/p" },
    );
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .main, clock.clock());
    defer gate.deinit();
    var echo: sc_test.EchoCatalog = .{ .arena = .init(testing.allocator) };
    defer echo.arena.deinit();
    var plugins: PluginCatalog = .init(
        testing.allocator,
        echo.catalog(),
        sc_test.EchoCatalog.TOOLS.len,
        &host,
    );
    defer plugins.deinit();
    var tool: AgentTool = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .catalog = plugins.catalog(),
        .gate = gate.agent_gate(),
    };
    defer tool.deinit();
    var stop: std.atomic.Value(bool) = .init(false);
    const Case = struct { code: []const u8, failed: bool, part: []const u8, absent: []const u8 };
    const cases = [_]Case{
        // Allow: the script builds the arguments; the gate and the plugin see the same JSON.
        .{
            .code = "local n = \"A\" .. \"da\"; return plugin__demo__greet{name=n}",
            .failed = false,
            .part = "{\"args\":{\"name\":\"Ada\"},\"ran\":\"tool.greet\"}",
            .absent = "Blocked",
        },
        // Ask: a script cannot ask, so the call is blocked before it runs.
        .{
            .code = "local p = \"a\" .. \".txt\"; return plugin__demo__write{path=p}",
            .failed = true,
            .part = "Blocked: the policy asks before plugin__demo__write",
            .absent = "tool.write",
        },
        // Deny: the rule's reason, and the plugin does not run.
        .{
            .code = "return plugin__demo__fetch{url=\"https://a\"}",
            .failed = true,
            .part = "no web tools",
            .absent = "tool.fetch",
        },
        // An inner tool still goes to the inner catalog.
        .{
            .code = "return mcp.notes.list{limit=2}",
            .failed = false,
            .part = "ran mcp__notes__list {\"limit\":2}",
            .absent = "Blocked",
        },
    };
    for (cases) |case| {
        const args = try std.json.Stringify.valueAlloc(arena, .{ .code = case.code }, .{});
        const result = tool.tools().run(
            arena,
            .{ .id = "c1", .name = AgentTool.NAME, .args_json = args },
            &stop,
        );
        try testing.expectEqual(case.failed, result.is_error);
        if (std.mem.find(u8, result.text, case.part) == null or
            std.mem.find(u8, result.text, case.absent) != null)
        {
            std.debug.print(
                "expected \"{s}\" and no \"{s}\" in:\n{s}\n",
                .{ case.part, case.absent, result.text },
            );
            return error.TestUnexpectedResult;
        }
    }
    // The inner catalog got only its own call.
    try testing.expectEqual(@as(u32, 1), echo.count);
}

test "session catalog: the plugin tool list follows a reload" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    try tmp.dir.createDirPath(testing.io, "source");
    try tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "source/plugin.json", .data = sc_test.PLUGIN_MANIFEST },
    );
    try tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "source/plugin.lua", .data = sc_test.PLUGIN_ENTRY },
    );
    var host: Host = try .init(testing.allocator, testing.io, .{
        .plugins_dir = try std.fs.path.join(arena, &.{ base, "plugins" }),
        .store_path = try std.fs.path.join(arena, &.{ base, "plugins.db" }),
        .root = base,
    });
    defer host.deinit();
    var echo: sc_test.EchoCatalog = .{ .arena = .init(testing.allocator) };
    defer echo.arena.deinit();
    // The first echo tool stands for a harness tool; the other two are MCP tools.
    var plugins: PluginCatalog = .init(
        testing.allocator,
        echo.catalog(),
        sc_test.EchoCatalog.TOOLS.len - 1,
        &host,
    );
    defer plugins.deinit();
    const catalog = plugins.catalog();
    try testing.expectEqual(sc_test.EchoCatalog.TOOLS.len, catalog.list().len);
    try host.install(arena, try std.fs.path.join(arena, &.{ base, "source" }), null);
    try host.set(arena, "demo", .trust, null);
    try host.set(arena, "demo", .enable, null);
    try host.reload(arena, null);
    const listed = catalog.list();
    try testing.expectEqual(sc_test.EchoCatalog.TOOLS.len + 3, listed.len);
    try testing.expectEqualStrings("plugin__demo__greet", listed[1].name);
    try testing.expectEqual(catalog_module.Effect.process, listed[1].effect);
}

test "session catalog: tool order: the codemode catalog lists harness, then plugin, then MCP tools" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const host = try demo_host(&tmp, arena);
    defer host.deinit();
    var echo: sc_test.EchoCatalog = .{ .arena = .init(testing.allocator) };
    defer echo.arena.deinit();
    // The first echo tool stands for a harness tool; the other two are MCP tools.
    var plugins: PluginCatalog = .init(
        testing.allocator,
        echo.catalog(),
        sc_test.EchoCatalog.TOOLS.len - 1,
        host,
    );
    defer plugins.deinit();
    var names: std.ArrayList(u8) = .empty;
    for (plugins.catalog().list()) |tool| {
        try names.appendSlice(arena, tool.name);
        try names.append(arena, ' ');
    }
    try testing.expectEqualStrings("mcp__notes__list plugin__demo__greet plugin__demo__write " ++
        "plugin__demo__fetch mcp__files__write mcp__web__fetch ", names.items);
}

// no reference test: git grep -in powershell a0301b53d -- src
test "Windows review: an inactive PowerShell slot leaves the POSIX plugin alias" {
    const entries: []const Registry.Entry = &.{.{
        .plugin = "demo",
        .descriptor = .{ .tool = .{ .id = "powershell", .description = "", .input_schema = "{}" } },
    }};
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var echo: sc_test.EchoCatalog = .{ .arena = .init(gpa) };
    defer echo.arena.deinit();
    var codemode: AgentTool = .{ .gpa = gpa, .io = testing.io, .catalog = echo.catalog() };
    defer codemode.deinit();
    var set: mcp.tools.Set = .{
        .inner = Tools.none,
        .schemas = &harness_catalog.SCHEMAS,
        .entries = &.{},
        .refused = &.{},
    };
    var agent_tools: AgentTools = try .init(gpa, &set, &codemode, null);
    defer agent_tools.deinit(gpa);
    try agent_tools.make_schemas(entries);
    const schemas = agent_tools.tools().schemas();
    const plugin = schemas[schemas.len - 1];
    try testing.expectEqualStrings("powershell", plugin.name);
    try testing.expectEqualStrings("plugin__demo__powershell", plugin.route_name);
    const active = harness_catalog.schemas_for(.v7);
    try testing.expect(!AgentTools.can_alias("powershell", entries, active));
}

/// A host with the demo plugin installed, trusted, enabled and published.
fn demo_host(tmp: *std.testing.TmpDir, arena: Allocator) !*Host {
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    try tmp.dir.createDirPath(testing.io, "source");
    try tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "source/plugin.json", .data = sc_test.PLUGIN_MANIFEST },
    );
    try tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "source/plugin.lua", .data = sc_test.PLUGIN_ENTRY },
    );
    const host = try arena.create(Host);
    host.* = try .init(testing.allocator, testing.io, .{
        .plugins_dir = try std.fs.path.join(arena, &.{ base, "plugins" }),
        .store_path = try std.fs.path.join(arena, &.{ base, "plugins.db" }),
        .root = base,
    });
    errdefer host.deinit();
    try host.install(arena, try std.fs.path.join(arena, &.{ base, "source" }), null);
    try host.set(arena, "demo", .trust, null);
    try host.set(arena, "demo", .enable, null);
    try host.reload(arena, null);
    return host;
}

test "session catalog: preference and tooling changes rebuild the descriptions" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var echo: sc_test.EchoCatalog = .{ .arena = .init(testing.allocator) };
    defer echo.arena.deinit();
    var codemode: AgentTool = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .catalog = echo.catalog(),
    };
    defer codemode.deinit();
    var set: mcp.tools.Set = .{ .inner = Tools.none, .schemas = &.{.{
        .name = "bash",
        .description = "Runs a command.",
        .schema = "{}",
    }}, .entries = &.{}, .refused = &.{} };
    var agent_tools: AgentTools = try .init(testing.allocator, &set, &codemode, null);
    defer agent_tools.deinit(testing.allocator);
    // Not described yet: a retool and a preference change keep codemode's own text.
    try agent_tools.retool(true);
    agent_tools.set_preferred(false);
    try testing.expectEqualStrings(
        AgentTool.DESCRIPTION,
        agent_tools.tools().schemas()[1].description,
    );
    codemode.bash_preferred_next.store(.initial, .release);
    var first = "zig build check -> check{}".*;
    var second = "rg PATTERN src -> grep{pattern=\"PATTERN\",path=\"src\"}".*;
    var lines = [_][]const u8{ &first, &second };
    try agent_tools.describe(.{ .form = .main, .tree_sitter = true, .project_lines = &lines });
    const main = try arena.dupe(u8, agent_tools.tools().schemas()[1].description);
    try testing.expect(std.mem.startsWith(u8, main, description.INTRO));
    try testing.expect(std.mem.find(u8, main, "workflow.start") != null);
    try testing.expect(std.mem.find(u8, main, description.PROJECT_HEAD) != null);
    try testing.expect(std.mem.find(u8, main, "zig build check -> check{}") != null);
    // The caller can release the project notes before the settings rebuild.
    @memset(&first, ' ');
    @memset(&second, ' ');
    lines = @splat("");
    // The preference off: the next schema read drops bash's line and keeps the codemode text.
    agent_tools.set_preferred(false);
    var sent = agent_tools.tools().schemas();
    try testing.expectEqualStrings(model_tools.harness(.bash).description, sent[0].description);
    try testing.expectEqualStrings(main, sent[1].description);
    // On again: bash's line comes back, keeping the owned project lines.
    agent_tools.set_preferred(true);
    sent = agent_tools.tools().schemas();
    const bash = comptime model_tools.harness(.bash).description;
    try testing.expectEqualStrings(bash ++ " " ++ description.BASH_PREFERENCE, sent[0].description);
    try testing.expectEqualStrings(main, sent[1].description);
    // The tooling and the tools mode codemode keep the same codemode text.
    try agent_tools.retool(false);
    sent = agent_tools.tools().schemas();
    try testing.expectEqualStrings(main, sent[1].description);
    agent_tools.set_tools_only(true);
    sent = agent_tools.tools().schemas();
    try testing.expectEqualStrings(main, sent[1].description);
    agent_tools.set_tools_only(false);
}

test "session catalog: every native tool is a fields tool; another tool is not" {
    const Native = struct {
        const LISTED = harness_catalog.TOOLS ++ [_]harness_catalog.Tool{.{
            .name = "mcp__notes__list",
            .description = "",
            .schema_json = "{}",
            .effect = .process,
        }};
        fn list(_: *anyopaque) []const harness_catalog.Tool {
            return &LISTED;
        }
        fn start(
            _: *anyopaque,
            _: []const u8,
            _: []const u8,
            _: harness_catalog.StartOptions,
            _: *const std.atomic.Value(bool),
        ) harness_catalog.StartError!harness_catalog.CallId {
            return error.UnknownTool;
        }
        fn wait(
            _: *anyopaque,
            _: harness_catalog.CallId,
            _: Allocator,
        ) error{OutOfMemory}!harness_catalog.Result {
            return .{ .text = "" };
        }
    };
    var context: u8 = 0;
    var view: HarnessView = try .init(testing.allocator, .{
        .context = &context,
        .vtable = &.{ .list = Native.list, .start = Native.start, .wait = Native.wait },
    });
    defer view.deinit(testing.allocator);
    for (view.tools) |tool| try testing.expectEqual(
        harness_catalog.kind_of(tool.name) != null,
        tool.strict,
    );
    try testing.expect(view.tools[0].strict);
    try testing.expect(!view.tools[view.tools.len - 1].strict);
}

test "session catalog: the codemode edit tool has the fields of the outcome pieces" {
    const gpa = testing.allocator;
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    const Native = struct {
        fn list(_: *anyopaque) []const harness_catalog.Tool {
            return &harness_catalog.TOOLS;
        }
        fn start(
            _: *anyopaque,
            _: []const u8,
            _: []const u8,
            _: harness_catalog.StartOptions,
            _: *const std.atomic.Value(bool),
        ) harness_catalog.StartError!harness_catalog.CallId {
            return error.UnknownTool;
        }
        fn wait(
            _: *anyopaque,
            _: harness_catalog.CallId,
            _: Allocator,
        ) error{OutOfMemory}!harness_catalog.Result {
            return .{ .text = "" };
        }
    };
    const cases = [_]struct { value: []const u8, has_near: bool }{
        .{ .value = "none", .has_near = false },
        .{ .value = "near", .has_near = true },
    };
    _ = arena;
    for (cases) |case| {
        var context: u8 = 0;
        var view: HarnessView = try .init(gpa, .{
            .context = &context,
            .vtable = &.{ .list = Native.list, .start = Native.start, .wait = Native.wait },
        });
        defer view.deinit(gpa);
        view.set_outcome(outcome_pieces.pieces_of(case.value));
        var edit_tool: ?catalog_module.Tool = null;
        for (view.catalog().list()) |tool| {
            if (std.mem.eql(u8, tool.name, "edit")) edit_tool = tool;
        }
        const tool = edit_tool orelse return error.MissingEditTool;
        try testing.expectEqual(case.has_near, std.mem.find(u8, tool.schema_json, "\"near\"") != null);
        var field_has_near = false;
        for (tool.fields) |f| if (std.mem.eql(u8, f, "near")) {
            field_has_near = true;
        };
        try testing.expectEqual(case.has_near, field_has_near);
    }
}

test "session catalog: a native tool reads the cached sandbox level, never the settings files" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{\"sandbox\":\"off\"}" });
    const path = try tmp.dir.realPathFileAlloc(io, "settings.json", arena);
    // The file turns the sandbox off; its stamps were never read, so the cache still says on.
    var setting: admission.Setting = .{
        .gpa = testing.allocator,
        .io = io,
        .files = .{ .global = path },
        .stamps = .initFill(.{}),
        .level_now = .standard,
    };
    // The cached read takes no lock and opens no file: it still sees the old level.
    try testing.expect(sandbox_cached_on(&setting));
    try testing.expect(setting.stamps.get(.global).eql(.{}));
    // The live read (a bash command) reads the file, and the cache follows it.
    try testing.expect(!setting.on());
    try testing.expect(!sandbox_cached_on(&setting));
}

test "session catalog: disabled_caps follow the live policy gate, none with the policy off" {
    const gpa = testing.allocator;
    const toon = @import("../policy/toon_context.zig");
    const stack_layers = @import("../settings/layers.zig");
    const rules_layers = @import("../policy/layers.zig");
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var echo: sc_test.EchoCatalog = .{ .arena = .init(gpa) };
    defer echo.arena.deinit();
    var codemode: AgentTool = .{ .gpa = gpa, .io = testing.io, .catalog = echo.catalog() };
    defer codemode.deinit();
    var set: mcp.tools.Set = .{ .inner = Tools.none, .schemas = &.{.{
        .name = "bash",
        .description = "Runs a command.",
        .schema = "{}",
    }}, .entries = &.{}, .refused = &.{} };
    var agent_tools: AgentTools = try .init(gpa, &set, &codemode, null);
    defer agent_tools.deinit(gpa);
    const roots: rules_layers.Roots = .{ .workspace = "/repo" };
    var base = try rules_layers.Policy.load(gpa, &.{}, roots);
    base.enabled = .off;
    var clock: FakeClock = .{ .wall = 100 };
    var gate = PolicyGate.init(gpa, testing.io, base, .main, clock.clock());
    defer gate.deinit();
    gate.roots = roots;
    // The policy off holds deny_caps: with the sandbox off too, none reach codemode.
    var off_stack = stack_layers.empty_stack();
    off_stack.set(.session, .{ .members = &.{
        .{ .key = "policy", .value = "{\"deny_caps\":[\"subagent\",\"git\"]}" },
    } });
    try gate.swap_settings(&off_stack, false);
    try testing.expect(!gate.is_enabled());
    codemode.set_disabled_caps(toon.disabled_caps_of(&gate.policy, .off));
    try testing.expectEqual(0, codemode.disabled_caps().count());
    try agent_tools.describe(.{ .form = .main });
    const plain = try description.build(arena, .{ .form = .main });
    try testing.expectEqualStrings(plain, agent_tools.tools().schemas()[1].description);
    // The policy on: its deny_caps reach codemode and the next request's description.
    var on_stack = stack_layers.empty_stack();
    on_stack.set(.session, .{ .members = &.{
        .{ .key = "policy_enabled", .value = "\"on\"" },
        .{ .key = "mode", .value = "\"auto\"" },
        .{ .key = "policy", .value = "{\"deny_caps\":[\"subagent\",\"git\"]}" },
    } });
    try gate.swap_settings(&on_stack, false);
    const denied = toon.disabled_caps_of(&gate.policy, .off);
    try testing.expect(denied.contains(.subagent));
    try testing.expect(denied.contains(.git));
    try testing.expect(!denied.contains(.http));
    codemode.set_disabled_caps(denied);
    try testing.expect(codemode.disabled_caps().eql(denied));
    const projected = try description.build(arena, .{ .form = .main, .disabled_caps = denied });
    try testing.expect(!std.mem.eql(u8, plain, projected));
    try testing.expectEqualStrings(projected, agent_tools.tools().schemas()[1].description);
    // The policy off again: none, and the next request sends the plain description.
    gate.set_enabled(.off);
    codemode.set_disabled_caps(toon.disabled_caps_of(&gate.policy, .off));
    try testing.expectEqual(0, codemode.disabled_caps().count());
    try testing.expectEqualStrings(plain, agent_tools.tools().schemas()[1].description);
}
