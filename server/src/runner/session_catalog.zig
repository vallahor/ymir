//! The session's production tools. The agent gets the harness tools, the MCP tools and
//! `codemode{code}`. A codemode script calls the harness tools, scout, lsp, the MCP tools and
//! the plugin tools through one catalog; codemode checks each nested call with the policy gate
//! on its final arguments before it starts.
//!
//! Definitions come from the tree-sitter finder: a user grammar of the grammar store first,
//! then a built-in grammar, then a pinned grammar downloaded and compiled on its first use;
//! the line finder reads a file with none. The download and the compile are bash calls of the
//! harness: the policy checks each command and the sandbox runs it. The compiler writes into
//! the temporary folder (a sandbox write root), and the library is then copied into the store.
const std = @import("std");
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
const DiskTree = @import("../scout/tree.zig").DiskTree;
const LspServers = @import("../lsp/servers.zig");
const lsp_client = @import("../lsp/client.zig");
const lsp_config = @import("../lsp/config.zig");
const lsp_tool = @import("../lsp/tool.zig");
const languages = @import("../settings/languages.zig");
const mcp = @import("../mcp/root.zig");
const guard_module = @import("../sandbox/guard.zig");
const Profile = @import("../sandbox/profile.zig");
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
    /// The environment of the language servers.
    env: []const []const u8,
    /// The PATH the language servers are looked for in.
    path_env: []const u8,
    guard: guard_module.Guard,
    /// The session's network (`sandbox_net` and its allowlist): a grammar download host must
    /// pass it. Null: an empty list.
    net_mode: Profile.NetMode = .allowlist,
    allowlist: ?*const net.Allowlist = null,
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
    scout_catalog: scout_tool.ScoutCatalog,
    servers: LspServers,
    client: lsp_client.Client,
    lsp: lsp_tool.LspTool,
    lsp_catalog: lsp_tool.LspCatalog,
    check: Check,
    check_catalog: CheckCatalog,
    git_state_catalog: GitStateCatalog,
    test_run_catalog: TestRunCatalog,
    mcp_catalog: McpCatalog,
    plugin_catalog: PluginCatalog,
    codemode: AgentTool,
    policy_hooks: PolicyHooks,
    agent_tools: AgentTools,
    probe: tooling.SystemProbe,
    /// The project's code file types, listed once at the first tooling block.
    file_types: union(enum) { pending, unavailable, listed: []const tooling.FileType },
    file_types_arena: std.heap.ArenaAllocator,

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
            .net_mode = inputs.net_mode,
            .allowlist = inputs.allowlist,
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
        try session.servers.start(.{
            .gpa = gpa,
            .io = io,
            .clock = inputs.clock,
            .guard = inputs.guard,
            .env = inputs.env,
        });
        errdefer session.servers.deinit();
        var checks_files = lsp_config.NO_CHECKS;
        const checks_count = @min(inputs.checks.files.len, checks_files.len);
        @memcpy(checks_files[0..checks_count], inputs.checks.files[0..checks_count]);
        session.client = .init(.{
            .gpa = gpa,
            .io = io,
            .clock = inputs.clock,
            .servers = &session.servers,
            .admission = &session.harness.admission,
            .workspace = inputs.root,
            .path_env = inputs.path_env,
            .checks_files = checks_files,
            .fallback = session.trees.finder(),
            .library_roots = &inputs.harness.library_roots,
        });
        errdefer session.client.deinit();
        session.lsp = .{ .client = &session.client, .table = &EMPTY_TABLE };
        inputs.harness.library_roots.scope = if (inputs.policy) |gate| .{
            .context = gate,
            .check = library_read_refusal,
            .tool_check = library_tool_refusal,
        } else null;
        session.scout = .{
            .library_roots = &inputs.harness.library_roots,
            .io = io,
            .tree = session.disk.tree(),
            .finder = session.trees.finder(),
            .store = &session.recalls,
            .watches = &session.watches,
            .secrets = inputs.harness.spill.secrets,
            .session = inputs.session,
            .semantic = session.lsp.semantic(),
            .inventory_settings = &EMPTY_TABLE,
            .inventory_client = &session.client,
            .watch_scope = if (inputs.policy) |gate| .{
                .context = gate,
                .check = watch_read_refusal,
            } else null,
            .read_scope = if (inputs.policy) |gate| .{
                .context = gate,
                .check = scout_read_refusal,
            } else null,
        };
        session.harness_view = try .init(gpa, inputs.harness.script_catalog());
        errdefer session.harness_view.deinit(gpa);
        session.harness_view.set_outcome(inputs.outcome);
        session.scout_catalog = try .init(gpa, session.harness_view.catalog(), &session.scout);
        errdefer session.scout_catalog.deinit();
        session.lsp_catalog = try .init(gpa, session.scout_catalog.catalog(), &session.lsp);
        errdefer session.lsp_catalog.deinit();
        session.check = .{
            .io = io,
            .clock = inputs.clock,
            .root = inputs.root,
            .env = inputs.env,
            .path_env = inputs.path_env,
            .guard = inputs.guard,
            .gate = inputs.gate,
            .checks = &session.codemode.checks,
            .lsp_tool = &session.lsp,
        };
        session.check_catalog = try .init(
            gpa,
            session.lsp_catalog.catalog(),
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
        const inner: Catalog = if (inputs.policy != null) .{
            .context = &session.plugin_catalog,
            .vtable = &.{
                .list = PluginCatalog.list,
                .start = PluginCatalog.start,
                .wait = PluginCatalog.wait,
                .access = session_access,
            },
        } else session.plugin_catalog.catalog();
        // The coordination owns its layer: its deinit frees it.
        const top = if (inputs.coordination) |coordination| top: {
            coordination.coordinator.scout = .{ .scout = &session.scout, .gate = inputs.gate };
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
            .workspace = .{ .io = io, .root = inputs.root },
            .test_harness = inputs.harness,
        };
        inputs.harness.test_reuse.configure(io, inputs.test_reuse);
        session.codemode.explore.finder = session.trees.finder();
        if (inputs.coordination) |coordination| {
            coordination.red_green_runtime = .{ .harness = inputs.harness, .gate = inputs.gate };
            session.codemode.coordination = coordination.helpers();
            session.codemode.consultant = coordination.coordinator.caller.role == .consultant;
            session.codemode.net = .{
                .db = coordination.db,
                .gpa = gpa,
                .owner = coordination.coordinator.caller.id,
                .clock = inputs.clock,
                .io = io,
                .catalog = top,
                .workspace = inputs.root,
                .gate = inputs.gate,
                .checker = &session.check,
                .check_mutex = &session.check_catalog.check_mutex,
                .admission = &session.harness.admission,
                .coordinator = &coordination.coordinator,
            };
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
        session.probe.checks_files = checks_files;
        session.file_types = .pending;
        session.file_types_arena = .init(gpa);
        // The read and grep definition forms use the same finder.
        inputs.harness.context.finder = session.trees.finder();
        // A missing file's recovery search passes the same hard lock as grep.
        inputs.harness.context.policy_gate = inputs.policy;
        inputs.harness.context.search_scope = if (inputs.policy) |gate| .{
            .context = gate,
            .check = search_read_refusal,
        } else null;
        inputs.harness.context.read_scope = if (inputs.policy) |gate| .{
            .context = gate,
            .check = scout_read_refusal,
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

    fn session_access(
        context: *anyopaque,
        arena: Allocator,
    ) Allocator.Error!?catalog_module.Access {
        const plugins: *PluginCatalog = @ptrCast(@alignCast(context));
        const session: *SessionCatalog = @fieldParentPtr("plugin_catalog", plugins);
        const gate = session.policy_hooks.gate;
        const procs = &session.harness.procs;
        var profile: @import("../codemode/capability.zig").Profile = .{
            .cwd = procs.root,
            .io = session.io,
            .sandbox = if (procs.profiles.len > 0) procs.profiles[0] else null,
            .on = if (procs.sandbox) |setting| setting.on() else false,
        };
        if (procs.secret_set) |set| {
            profile.policy = try set.policy(arena);
            profile.policy.home = set.home;
            profile.policy.keep = set.keep;
        }
        return .{ .profile = profile, .offer = gate.secret_offer };
    }

    /// No call may be open: the agent is gone.
    pub fn deinit(session: *SessionCatalog) void {
        session.harness.context.finder = null;
        session.harness.context.policy_gate = null;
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
        session.lsp_catalog.deinit();
        session.scout_catalog.deinit();
        session.harness_view.deinit(session.gpa);
        session.client.deinit();
        session.servers.deinit();
        session.watches.clear();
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
        session.lsp.table = table;
        session.scout.inventory_settings = table;
        session.codemode.checks.languages = table.*;
        session.probe.table = table;
    }

    /// The code tooling block of the files under `root` now; "" when no tool covers a type.
    /// The files are listed at the first call only; each call checks the tools again.
    pub fn tooling_block(
        session: *SessionCatalog,
        arena: Allocator,
        root: []const u8,
    ) Allocator.Error![]const u8 {
        if (session.file_types == .pending) {
            if (try tooling.list_files(arena, session.io, root, session.check.env)) |listing| {
                const table = if (session.probe.table.entries.len == 0)
                    try languages.merge(arena, &.{})
                else
                    session.probe.table.*;
                const kept = session.file_types_arena.allocator();
                session.file_types = .{ .listed = try tooling.file_types(kept, listing, &table) };
            } else {
                session.file_types = .unavailable;
            }
        }
        return switch (session.file_types) {
            .pending => unreachable,
            .unavailable => "",
            .listed => |listed| tooling.section(arena, listed, session.probe.probe()),
        };
    }

    /// The codemode description of `options` in the agent's schemas from now on, with the LSP
    /// and tree-sitter lines of the file types `tooling_block` listed against the probe now.
    pub fn describe(session: *SessionCatalog, options: description.Options) Allocator.Error!void {
        session.harness.prompt_variant = options.variant;
        var full = options;
        full.powershell = session.harness.powershell_version() != null;
        full.lsp = session.covers(.lsp);
        full.tree_sitter = session.covers(.tree_sitter);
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
        var options = session.agent_tools.options orelse return AgentTool.DESCRIPTION;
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

    /// The tooling recheck of the agent: the listed file types against the probe now.
    pub fn tooling_source(session: *SessionCatalog) tooling.Source {
        return .{ .context = session, .block = tooling_again };
    }

    /// The block now; the codemode description follows the tooling too. The pin keeps the one
    /// it sent; the notice names the lines it lacks (tooling.Block.notice).
    fn tooling_again(context: *anyopaque, arena: Allocator) Allocator.Error![]const u8 {
        const session: *SessionCatalog = @ptrCast(@alignCast(context));
        try session.agent_tools.retool(session.covers(.lsp), session.covers(.tree_sitter));
        return switch (session.file_types) {
            .pending, .unavailable => "",
            .listed => |listed| tooling.section(arena, listed, session.probe.probe()),
        };
    }

    fn covers(session: *SessionCatalog, tool: tooling.Tool) bool {
        return switch (session.file_types) {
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

    /// The descriptions with the LSP and tree-sitter lines of the tooling now; the same
    /// descriptions when it did not change. The agent's thread only.
    fn retool(agent_tools: *AgentTools, lsp: bool, tree_sitter: bool) Allocator.Error!void {
        var next = agent_tools.options orelse return;
        if (next.lsp == lsp and next.tree_sitter == tree_sitter) return;
        next.lsp = lsp;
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
        if (next.preferred == now.preferred and next.tools_only == now.tools_only) return;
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
        if (agent_tools.bash_preferred) for (out.items) |*schema| {
            if (harness_catalog.kind_of(schema.name) == .bash) schema.description = try arena.print(
                "{s} {s}",
                .{ schema.description, description.BASH_PREFERENCE },
            );
        };
        out.appendAssumeCapacity(model_tools.extra(.scout));
        assert(last.len == 1);
        var codemode_schema = last[0];
        if (agent_tools.codemode_text.len > 0) {
            codemode_schema.description = agent_tools.codemode_text;
        }
        out.appendAssumeCapacity(codemode_schema);
        out.appendAssumeCapacity(model_tools.extra(.check));
        out.appendAssumeCapacity(model_tools.extra(.lsp));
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
        const result = agent_tools.inner.run(arena, call, stop);
        const kind = harness_catalog.kind_of(call.name) orelse return result;
        const session: *SessionCatalog = @fieldParentPtr("agent_tools", agent_tools);
        switch (kind) {
            .bash, .powershell => {
                invalidate_bash_changes(session, arena, result.details) catch |err|
                    std.log.warn("lsp: could not invalidate bash changes: {t}", .{err});
            },
            .read => if (!result.is_error and call.mention_source_left == null) {
                session.check_catalog.read_completed(arena, call.args_json) catch |err|
                    std.log.warn("check: could not clear the format note: {t}", .{err});
            },
            .edit, .write, .grep, .find, .ls => {},
        }
        return result;
    }

    fn invalidate_bash_changes(
        session: *SessionCatalog,
        arena: Allocator,
        details: []const u8,
    ) Allocator.Error!void {
        // Use native command facts, not a [changed: ...] line printed by the command.
        const details_bytes_max = 128 << 20;
        if (details.len == 0 or details.len > details_bytes_max) return;
        const Facts = struct { files: []const []const u8 = &.{} };
        const facts = std.json.parseFromSliceLeaky(Facts, arena, details, .{
            .ignore_unknown_fields = true,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        if (facts.files.len == 0) return;
        const io = session.io;
        const workspace = session.client.options.workspace;
        const changed_files = @import("../harness/changed_files.zig");
        const root = try changed_files.git_root(arena, io, workspace);
        session.check_catalog.check_mutex.lockUncancelable(io);
        defer session.check_catalog.check_mutex.unlock(io);
        try session.client.invalidate_opened(arena, root orelse workspace, facts.files);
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
};

/// Calls in flight in an MCP catalog at most; codemode waits for each call before the next.
const PENDING_MAX: u32 = 8;
/// MCP call ids carry this bit; the inner catalogs (harness, scout, lsp) never use it.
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

fn search_read_refusal(
    context: *anyopaque,
    arena: Allocator,
    path: []const u8,
) Allocator.Error![]const u8 {
    const gate: *PolicyGate = @ptrCast(@alignCast(context));
    return if (try gate.allows_read(arena, path)) "" else "read refused";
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

// reference: src/agent_core/edit_near_test.odin:19
test "session catalog: the edit tool is unchanged when the outcome pieces are off" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const guard: guard_module.Guard = .{ .kind = .passthrough, .available = false };
    var clock: SystemClock = .init(io);
    var harness: Harness = undefined;
    try harness.init(.{
        .gpa = gpa,
        .io = io,
        .clock = clock.clock(),
        .guard = guard,
        .profiles = &.{null},
        .root = root,
        .home = root,
        .env = &.{},
        .spill_dir = try std.fs.path.join(arena, &.{ root, "spill" }),
        .bash = "",
    });
    defer harness.deinit();
    const outcome: outcome_pieces.Pieces = .empty;
    var mcp_set = try mcp.tools.Set.build(arena, harness_tools.of(&harness), &.{});
    var session: SessionCatalog = undefined;
    try session.start(.{
        .gpa = gpa,
        .io = io,
        .clock = clock.clock(),
        .harness = &harness,
        .mcp_set = &mcp_set,
        .gate = .none,
        .root = root,
        .grammar_root = try std.fs.path.join(arena, &.{ root, "grammars" }),
        .env = &.{},
        .path_env = "",
        .guard = guard,
        .session = "s_edit_near_off",
        .outcome = outcome,
    });
    defer session.deinit();
    session.codemode.outcome = outcome;
    harness.context.outcome = outcome;
    try session.describe(.{ .form = .main, .outcome = outcome });
    const edit = for (session.tools().schemas()) |tool| {
        if (harness_catalog.kind_of(tool.name) == .edit) break tool;
    } else return error.NoEditTool;
    const native_schema = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}," ++
        "\"edits\":{\"type\":\"array\",\"items\":{\"type\":\"object\",\"properties\":{" ++
        "\"oldText\":{\"type\":\"string\"},\"newText\":{\"type\":\"string\"}}," ++
        "\"required\":[\"oldText\",\"newText\"]}},\"oldText\":{\"type\":\"string\"}," ++
        "\"newText\":{\"type\":\"string\"}},\"required\":[\"path\"]}";
    try testing.expectEqualStrings(native_schema, edit.schema);
    try testing.expectEqualStrings(
        "Edit exact text; each oldText must match once. Batch edits[].",
        edit.description,
    );
    try testing.expect(!harness.context.outcome.contains(.near));
    try testing.expect(!harness.context.outcome.contains(.staged));
}

test "session catalog: each catalog layer marks its call ids with its own bit" {
    // The coordination catalog wraps the lsp catalog, and the lsp catalog wraps the harness
    // view: a shared bit sends one layer's call to another layer's slots.
    const bits = [_]u32{
        scout_tool.SCOUT_BIT,
        HarnessView.REFUSED_BIT,
        GitStateCatalog.STATE_BIT,
        TestRunCatalog.TEST_RUN_BIT,
        MCP_BIT,
        PLUGIN_BIT,
        lsp_tool.LSP_BIT,
        CheckCatalog.CHECK_BIT,
        @import("../workers/tools.zig").COORD_BIT,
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

test "session catalog: Scout expansion refuses a source under a hard lock" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.createDirPath(io, "home/.ssh");
    try tmp.dir.createDirPath(io, "home/lib");
    try tmp.dir.writeFile(io, .{
        .sub_path = "home/lib/public.zig",
        .data = "const public_value = 41;\n",
    });
    try tmp.dir.createDirPath(io, "repo/.ymir");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/.ymir/roots.json",
        .data = "{\"roots\":{\"public\":\"../home/lib\",\"private\":\"../home/.ssh\"}}",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "home/.ssh/private.zig",
        .data = "const secret_value = 912;\n",
    });
    const root = try tmp.dir.realPathFileAlloc(io, "repo", arena);
    const home = try tmp.dir.realPathFileAlloc(io, "home", arena);
    const grammar_root = try std.fs.path.join(arena, &.{ home, "grammars" });
    const spill = try std.fs.path.join(arena, &.{ home, "spill" });
    const guard: guard_module.Guard = .{ .kind = .passthrough, .available = false };
    var clock: FakeClock = .{ .wall = 5 };
    const policy = try Policy.load(gpa, &.{}, .{
        .workspace = root,
        .project = root,
        .home = home,
    });
    var gate: PolicyGate = .init(gpa, io, policy, .main, clock.clock());
    defer gate.deinit();
    var harness: Harness = undefined;
    try harness.init(.{
        .gpa = gpa,
        .io = io,
        .clock = clock.clock(),
        .guard = guard,
        .profiles = &.{null},
        .root = root,
        .home = home,
        .env = &.{},
        .spill_dir = spill,
        .bash = "",
    });
    defer harness.deinit();
    var mcp_set: mcp.tools.Set = try .build(
        arena,
        @import("../harness/agent_tools.zig").of(&harness),
        &.{},
    );
    var session: SessionCatalog = undefined;
    try session.start(.{
        .gpa = gpa,
        .io = io,
        .clock = clock.clock(),
        .harness = &harness,
        .mcp_set = &mcp_set,
        .gate = gate.agent_gate(),
        .root = root,
        .grammar_root = grammar_root,
        .env = &.{},
        .path_env = "",
        .guard = guard,
        .session = "s_scout",
        .policy = &gate,
    });
    defer session.deinit();
    const catalog = session.codemode.catalog;
    var stop: std.atomic.Value(bool) = .init(false);
    const source = try std.fs.path.join(arena, &.{ home, ".ssh", "private.zig" });
    const args = try std.json.Stringify.valueAlloc(arena, .{
        .path = source,
        .expand = .{ .op = "body", .result_id = "expired", .targets = .{"t"} },
    }, .{});
    const call = try catalog.start(scout_tool.NAME, args, false, &stop);
    const result = try catalog.wait(call, arena);
    try testing.expect(result.failed);
    try testing.expectEqualStrings("scout blocked: reads ~/.ssh", result.text);

    const permitted = try catalog.start("read", "{\"path\":\"public:public.zig\"}", false, &stop);
    const read = try catalog.wait(permitted, arena);
    try testing.expect(!read.failed);
    try testing.expect(std.mem.find(u8, read.text, "public_value") != null);
    const blocked = try catalog.start("read", "{\"path\":\"private:private.zig\"}", false, &stop);
    const refused = try catalog.wait(blocked, arena);
    try testing.expect(refused.failed);
    try testing.expectEqualStrings("Blocked by a hard lock: reads ~/.ssh", refused.text);
    const listing_call = try catalog.start("ls", "{\"path\":\":\"}", false, &stop);
    const listing = try catalog.wait(listing_call, arena);
    try testing.expect(!listing.failed);
    try testing.expect(std.mem.find(u8, listing.text, "unavailable: reads ~/.ssh") != null);
}

/// A grant card that answers as told and counts its cards.
/// The runner's side of a grant card in a test: it answers as told, writes an Allow to that
/// layer's `secret_grants` and puts the settings in force, as the runner does before it
/// answers.
const GrantProbe = struct {
    answer: Answer,
    /// Holds the last path and the grants; it outlives the gate's scratch.
    arena: Allocator,
    gate: *PolicyGate,
    cards: u32 = 0,
    path: []const u8 = "",
    /// The tool the last card names.
    tool: []const u8 = "",
    session: std.ArrayList([]const u8) = .empty,
    project: std.ArrayList([]const u8) = .empty,

    const Answer = enum { deny, session, project };
    const layers_module = @import("../settings/layers.zig");

    /// The two layers' grants in force, as a settings write puts them.
    fn apply(probe: *GrantProbe) Allocator.Error!void {
        var stack = layers_module.empty_stack();
        const session = try std.json.Stringify.valueAlloc(probe.arena, probe.session.items, .{});
        const project = try std.json.Stringify.valueAlloc(probe.arena, probe.project.items, .{});
        const session_members = try probe.arena.dupe(layers_module.Member, &.{
            .{ .key = "secret_grants", .value = session },
        });
        const project_members = try probe.arena.dupe(layers_module.Member, &.{
            .{ .key = "secret_grants", .value = project },
        });
        stack.set(.session, .{ .members = session_members });
        stack.set(.project, .{ .members = project_members });
        try probe.gate.allow_secrets(&stack);
    }

    fn seam(probe: *GrantProbe) @import("../platform/secrets.zig").Offer {
        return .{ .context = probe, .offer_fn = offer };
    }

    fn offer(
        context: *anyopaque,
        arena: Allocator,
        path: []const u8,
        tool: []const u8,
        what: []const u8,
    ) Allocator.Error!@import("../platform/secrets.zig").Offered {
        _ = what;
        const probe: *GrantProbe = @ptrCast(@alignCast(context));
        probe.cards += 1;
        _ = arena;
        probe.path = try probe.arena.dupe(u8, path);
        probe.tool = try probe.arena.dupe(u8, tool);
        switch (probe.answer) {
            .deny => return .{ .granted = false, .note = "the user denied access to it" },
            .session => try probe.session.append(probe.arena, probe.path),
            .project => try probe.project.append(probe.arena, probe.path),
        }
        try probe.apply();
        return .{ .granted = true };
    }
};

test "session catalog: a library root passes the locks of its real path, owner-only too" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // A private fake home: never the real one.
    const open: Io.File.Permissions = .fromMode(0o755);
    const dirs = [_][]const u8{
        "home",       "home/proj", "home/pub",
        "home/.priv", "home/.dep", "home/.ssh",
    };
    for (dirs) |dir| {
        try tmp.dir.createDirPath(io, dir);
        try tmp.dir.setFilePermissions(io, dir, open, .{});
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "home/pub/a.txt", .data = "public_value" });
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.priv/b.txt", .data = "secret_value" });
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.dep/c.txt", .data = "dep_value" });
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.ssh/id_rsa", .data = "key_value" });
    // The test sets every mode it needs: the umask may hide new entries.
    for ([_][]const u8{ "home/pub/a.txt", "home/.priv/b.txt", "home/.dep/c.txt" }) |file|
        try tmp.dir.setFilePermissions(io, file, .fromMode(0o644), .{});
    try tmp.dir.setFilePermissions(io, "home/.priv", .fromMode(0o700), .{});
    try tmp.dir.setFilePermissions(io, "home/.ssh/id_rsa", .fromMode(0o600), .{});
    try tmp.dir.createDirPath(io, "home/proj/.ymir");
    try tmp.dir.setFilePermissions(io, "home/proj/.ymir", open, .{});
    try tmp.dir.writeFile(io, .{
        .sub_path = "home/proj/.ymir/roots.json",
        .data = "{\"roots\":{\"pub\":\"../pub\",\"priv\":\"../.priv\",\"dep\":\"../.dep\"," ++
            "\"keys\":\"../pub/keys\"}}",
    });
    try tmp.dir.setFilePermissions(io, "home/proj/.ymir/roots.json", .fromMode(0o644), .{});
    const home = try tmp.dir.realPathFileAlloc(io, "home", arena);
    const ssh = try std.fs.path.join(arena, &.{ home, ".ssh" });
    try tmp.dir.symLink(io, ssh, "home/pub/keys", .{ .is_directory = true });
    const root = try std.fs.path.join(arena, &.{ home, "proj" });
    const guard: guard_module.Guard = .{ .kind = .passthrough, .available = false };
    var clock: FakeClock = .{ .wall = 5 };
    const policy = try Policy.load(gpa, &.{}, .{
        .workspace = root,
        .project = root,
        .home = home,
    });
    var gate: PolicyGate = .init(gpa, io, policy, .main, clock.clock());
    defer gate.deinit();
    var harness: Harness = undefined;
    try harness.init(.{
        .gpa = gpa,
        .io = io,
        .clock = clock.clock(),
        .guard = guard,
        .profiles = &.{null},
        .root = root,
        .home = home,
        .env = &.{},
        .spill_dir = try std.fs.path.join(arena, &.{ home, "spill" }),
        .bash = "",
    });
    defer harness.deinit();
    var mcp_set: mcp.tools.Set = try .build(
        arena,
        @import("../harness/agent_tools.zig").of(&harness),
        &.{},
    );
    var session: SessionCatalog = undefined;
    try session.start(.{
        .gpa = gpa,
        .io = io,
        .clock = clock.clock(),
        .harness = &harness,
        .mcp_set = &mcp_set,
        .gate = gate.agent_gate(),
        .root = root,
        .grammar_root = try std.fs.path.join(arena, &.{ home, "grammars" }),
        .env = &.{},
        .path_env = "",
        .guard = guard,
        .session = "s_roots",
        .policy = &gate,
    });
    defer session.deinit();
    const catalog = session.codemode.catalog;
    var stop: std.atomic.Value(bool) = .init(false);
    const Case = struct { tool: []const u8, args: []const u8 };
    const allowed = [_]Case{
        .{ .tool = "read", .args = "{\"path\":\"pub:a.txt\"}" },
        .{ .tool = "grep", .args = "{\"pattern\":\"value\",\"path\":\"pub:\"}" },
        .{ .tool = "ls", .args = "{\"path\":\"pub:\"}" },
        .{ .tool = "read", .args = "{\"path\":\"dep:c.txt\"}" },
    };
    for (allowed) |case| {
        const started = try catalog.start(case.tool, case.args, false, &stop);
        const result = try catalog.wait(started, arena);
        errdefer std.debug.print("{s} {s}: {s}\n", .{ case.tool, case.args, result.text });
        try testing.expect(!result.failed);
    }
    const Refused = struct { tool: []const u8, args: []const u8, names: []const u8 };
    const priv = try std.fs.path.join(arena, &.{ home, ".priv" });
    const dep = try std.fs.path.join(arena, &.{ home, ".dep" });
    const refused = [_]Refused{
        .{
            .tool = "read",
            .args = "{\"path\":\"priv:b.txt\"}",
            .names = "only its owner can read it",
        },
        .{ .tool = "grep", .args = "{\"pattern\":\"value\",\"path\":\"priv:\"}", .names = priv },
        // A root that is a symlink into ~/.ssh: its real path's lock.
        .{ .tool = "read", .args = "{\"path\":\"keys:id_rsa\"}", .names = ".ssh" },
    };
    for (refused) |case| {
        const started = try catalog.start(case.tool, case.args, false, &stop);
        const result = try catalog.wait(started, arena);
        errdefer std.debug.print("{s} {s}: {s}\n", .{ case.tool, case.args, result.text });
        try testing.expect(result.failed);
        try testing.expect(std.mem.startsWith(u8, result.text, "Blocked by a hard lock: "));
        try testing.expect(std.mem.find(u8, result.text, case.names) != null);
        // The tool result is the refusal; the file bytes are not returned.
        try testing.expect(std.mem.find(u8, result.text, "_value") == null);
    }
    // A symlink under a root that leads into ~/.ssh: the lock of its real path names the
    // secret, before the refusal of a path that leaves the root.
    const escape = try catalog.wait(
        try catalog.start("read", "{\"path\":\"pub:keys/id_rsa\"}", false, &stop),
        arena,
    );
    errdefer std.debug.print("escape: {s}\n", .{escape.text});
    try testing.expect(escape.failed);
    try testing.expectEqualStrings("Blocked by a hard lock: reads ~/.ssh", escape.text);
    try testing.expect(std.mem.find(u8, escape.text, "key_value") == null);
    // A root in the session's secret set is refused, by its path.
    gate.resolver.secrets = .{ .items = &.{.{ .path = dep, .tree = true }} };
    const in_set = try catalog.wait(
        try catalog.start("read", "{\"path\":\"dep:c.txt\"}", false, &stop),
        arena,
    );
    errdefer std.debug.print("secret set: {s}\n", .{in_set.text});
    try testing.expect(in_set.failed);
    try testing.expect(std.mem.find(u8, in_set.text, dep) != null);
    try testing.expect(std.mem.find(u8, in_set.text, "dep_value") == null);
    // The session's set: the grants of the settings in force (no walk: the modes decide).
    var set: @import("../platform/secrets.zig").Set = .init(gpa, io, home, &.{root});
    defer set.deinit();
    gate.secret_set = &set;
    // The user's Deny: the refusal says so, and no file bytes come back.
    var probe: GrantProbe = .{ .answer = .deny, .arena = arena, .gate = &gate };
    gate.secret_offer = probe.seam();
    const denied = try catalog.wait(
        try catalog.start("read", "{\"path\":\"priv:b.txt\"}", false, &stop),
        arena,
    );
    errdefer std.debug.print("denied: {s}\n", .{denied.text});
    try testing.expect(denied.failed);
    try testing.expect(std.mem.endsWith(u8, denied.text, " (the user denied access to it)"));
    try testing.expectEqual(1, probe.cards);
    try testing.expectEqualStrings(priv, probe.path);
    try testing.expectEqualStrings("read", probe.tool);
    // A path tool's own call asks through the gate the same way.
    const absolute = try std.json.Stringify.valueAlloc(arena, .{
        .path = try std.fs.path.join(arena, &.{ priv, "b.txt" }),
    }, .{});
    const call: @import("agent.zig").ToolCall = .{ .id = "c1", .name = "read", .args = absolute };
    const gate_denied = try gate.decide(call, .model);
    try testing.expect(gate_denied == .deny);
    errdefer std.debug.print("gate denied: {s}\n", .{gate_denied.deny});
    try testing.expect(std.mem.endsWith(u8, gate_denied.deny, " (the user denied access to it)"));
    try testing.expectEqual(2, probe.cards);
    // A grant: the call passes, and the next one asks no more.
    probe.answer = .session;
    probe.cards = 0;
    for (0..2) |_| {
        const granted = try catalog.wait(
            try catalog.start("read", "{\"path\":\"priv:b.txt\"}", false, &stop),
            arena,
        );
        errdefer std.debug.print("granted: {s}\n", .{granted.text});
        try testing.expect(!granted.failed);
        try testing.expect(std.mem.find(u8, granted.text, "secret_value") != null);
    }
    try testing.expect(try gate.decide(call, .model) != .deny);
    try testing.expectEqual(1, probe.cards);
    // The floor is never offered.
    const floor = try catalog.wait(
        try catalog.start("read", "{\"path\":\"keys:id_rsa\"}", false, &stop),
        arena,
    );
    try testing.expect(floor.failed);
    try testing.expectEqual(1, probe.cards);
    // A project grant of another hidden path.
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.tok", .data = "tok_value" });
    try tmp.dir.setFilePermissions(io, "home/.tok", .fromMode(0o600), .{});
    const token = try std.json.Stringify.valueAlloc(arena, .{
        .path = try std.fs.path.join(arena, &.{ home, ".tok" }),
    }, .{});
    const token_call: @import("agent.zig").ToolCall = .{
        .id = "c2",
        .name = "read",
        .args = token,
    };
    probe.answer = .project;
    try testing.expect(try gate.decide(token_call, .model) != .deny);
    try testing.expectEqual(2, probe.cards);
    // The revoke of the session grant (Settings > Security removes the session row): the
    // path is refused again, by a read and by a bash word; the project grant stays.
    probe.session.clearRetainingCapacity();
    try probe.apply();
    probe.answer = .deny;
    const revoked = try catalog.wait(
        try catalog.start("read", "{\"path\":\"priv:b.txt\"}", false, &stop),
        arena,
    );
    errdefer std.debug.print("revoked: {s}\n", .{revoked.text});
    try testing.expect(revoked.failed);
    try testing.expect(std.mem.find(u8, revoked.text, "secret_value") == null);
    try testing.expect(std.mem.endsWith(u8, revoked.text, " (the user denied access to it)"));
    try testing.expectEqual(3, probe.cards);
    const word = try std.json.Stringify.valueAlloc(arena, .{
        .command = try arena.print("cat {s}/b.txt", .{priv}),
    }, .{});
    const bash_call: @import("agent.zig").ToolCall = .{ .id = "c3", .name = "bash", .args = word };
    const bash_revoked = try gate.decide(bash_call, .model);
    try testing.expect(bash_revoked == .deny);
    errdefer std.debug.print("bash revoked: {s}\n", .{bash_revoked.deny});
    const touches = "Blocked by a hard lock: touches ";
    try testing.expect(std.mem.startsWith(u8, bash_revoked.deny, touches));
    try testing.expect(std.mem.find(u8, bash_revoked.deny, priv) != null);
    try testing.expectEqual(4, probe.cards);
    try testing.expect(try gate.decide(token_call, .model) != .deny);
    try testing.expectEqual(4, probe.cards);
    // A grep under the root: its card names grep, the tool that asks, not read.
    const grep = try catalog.wait(
        try catalog.start("grep", "{\"pattern\":\"value\",\"path\":\"priv:\"}", false, &stop),
        arena,
    );
    errdefer std.debug.print("grep: {s}\n", .{grep.text});
    try testing.expect(grep.failed);
    try testing.expectEqual(5, probe.cards);
    try testing.expectEqualStrings(priv, probe.path);
    try testing.expectEqualStrings("grep", probe.tool);
    // A scout read under the root: its card names scout.
    const scout_args = "{\"path\":\"priv:\",\"queries\":[{\"id\":\"h\",\"op\":\"occurrences\"," ++
        "\"pattern\":\"value\"}]}";
    const scout = try catalog.wait(try catalog.start("scout", scout_args, false, &stop), arena);
    errdefer std.debug.print("scout: {s}\n", .{scout.text});
    try testing.expect(std.mem.find(u8, scout.text, "secret_value") == null);
    try testing.expectEqual(6, probe.cards);
    try testing.expectEqualStrings(priv, probe.path);
    try testing.expectEqualStrings("scout", probe.tool);
    // The list of the roots: its card names ls.
    const listed = try catalog.start("ls", "{\"path\":\":\"}", false, &stop);
    const roots = try catalog.wait(listed, arena);
    errdefer std.debug.print("ls: {s}\n", .{roots.text});
    try testing.expect(probe.cards > 6);
    try testing.expectEqualStrings(priv, probe.path);
    try testing.expectEqualStrings("ls", probe.tool);
}

test "session catalog: Scout on an owner-only library root asks; a deny shows no file" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // A private fake home: never the real one.
    const open: Io.File.Permissions = .fromMode(0o755);
    for ([_][]const u8{ "home", "home/proj", "home/proj/.ymir", "home/.priv" }) |dir| {
        try tmp.dir.createDirPath(io, dir);
        try tmp.dir.setFilePermissions(io, dir, open, .{});
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.priv/b.txt", .data = "secret_value" });
    try tmp.dir.setFilePermissions(io, "home/.priv/b.txt", .fromMode(0o644), .{});
    try tmp.dir.setFilePermissions(io, "home/.priv", .fromMode(0o700), .{});
    try tmp.dir.writeFile(io, .{
        .sub_path = "home/proj/.ymir/roots.json",
        .data = "{\"roots\":{\"priv\":\"../.priv\"}}",
    });
    try tmp.dir.setFilePermissions(io, "home/proj/.ymir/roots.json", .fromMode(0o644), .{});
    const home = try tmp.dir.realPathFileAlloc(io, "home", arena);
    const root = try std.fs.path.join(arena, &.{ home, "proj" });
    const priv = try std.fs.path.join(arena, &.{ home, ".priv" });
    const guard: guard_module.Guard = .{ .kind = .passthrough, .available = false };
    var clock: FakeClock = .{ .wall = 5 };
    const policy = try Policy.load(gpa, &.{}, .{
        .workspace = root,
        .project = root,
        .home = home,
    });
    var gate: PolicyGate = .init(gpa, io, policy, .main, clock.clock());
    defer gate.deinit();
    var harness: Harness = undefined;
    try harness.init(.{
        .gpa = gpa,
        .io = io,
        .clock = clock.clock(),
        .guard = guard,
        .profiles = &.{null},
        .root = root,
        .home = home,
        .env = &.{},
        .spill_dir = try std.fs.path.join(arena, &.{ home, "spill" }),
        .bash = "",
    });
    defer harness.deinit();
    var mcp_set: mcp.tools.Set = try .build(
        arena,
        @import("../harness/agent_tools.zig").of(&harness),
        &.{},
    );
    var session: SessionCatalog = undefined;
    try session.start(.{
        .gpa = gpa,
        .io = io,
        .clock = clock.clock(),
        .harness = &harness,
        .mcp_set = &mcp_set,
        .gate = gate.agent_gate(),
        .root = root,
        .grammar_root = try std.fs.path.join(arena, &.{ home, "grammars" }),
        .env = &.{},
        .path_env = "",
        .guard = guard,
        .session = "s_scout_deny",
        .policy = &gate,
    });
    defer session.deinit();
    const catalog = session.codemode.catalog;
    var stop: std.atomic.Value(bool) = .init(false);
    var set: @import("../platform/secrets.zig").Set = .init(gpa, io, home, &.{root});
    defer set.deinit();
    gate.secret_set = &set;
    var probe: GrantProbe = .{ .answer = .deny, .arena = arena, .gate = &gate };
    gate.secret_offer = probe.seam();
    const scout_args = "{\"path\":\"priv:\",\"queries\":[{\"id\":\"h\",\"op\":\"occurrences\"," ++
        "\"pattern\":\"value\"}]}";
    // The user's Deny: the card names scout, and no row of the root's file comes back.
    const denied = try catalog.wait(try catalog.start("scout", scout_args, false, &stop), arena);
    errdefer std.debug.print("denied: {s}\n", .{denied.text});
    try testing.expectEqual(1, probe.cards);
    try testing.expectEqualStrings(priv, probe.path);
    try testing.expectEqualStrings("scout", probe.tool);
    try testing.expect(denied.failed);
    try testing.expect(std.mem.find(u8, denied.text, "b.txt") == null);
    try testing.expect(std.mem.find(u8, denied.text, "secret_value") == null);
    // A grant: the same call gives the file's row.
    probe.answer = .session;
    const granted = try catalog.wait(try catalog.start("scout", scout_args, false, &stop), arena);
    errdefer std.debug.print("granted: {s}\n", .{granted.text});
    try testing.expectEqual(2, probe.cards);
    try testing.expect(!granted.failed);
    try testing.expect(std.mem.find(u8, granted.text, "b.txt") != null);
}

test "scout watch: replay admits each current directory member" {
    const gpa = testing.allocator;
    const io = testing.io;
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo/src");
    const root = try tmp.dir.realPathFileAlloc(io, "repo", arena);
    const home = try tmp.dir.realPathFileAlloc(io, ".", arena);
    for ([_][]const u8{ "visible.md", "revoked.md", ".env" }) |name| {
        try tmp.dir.writeFile(io, .{
            .sub_path = try std.fs.path.join(arena, &.{ "repo/src", name }),
            .data = "# Receiver evidence\n",
        });
    }
    const paths: @import("../policy/layers.zig").Roots = .{
        .workspace = root,
        .project = root,
        .home = home,
    };
    var clock: FakeClock = .{ .wall = 5 };
    var gate: PolicyGate = .init(gpa, io, try Policy.load(gpa, &.{}, paths), .main, clock.clock());
    defer gate.deinit();
    const repo = try tmp.dir.openDir(io, "repo", .{});
    defer repo.close(io);
    var disk: DiskTree = .{ .io = io, .root = repo };
    var tree = disk.tree();
    tree.checkout = root;
    var lines: @import("../scout/line_finder.zig").LineFinder = .{};
    var watches: scout_tool.Watches = .{ .gpa = gpa, .io = io };
    defer watches.clear();
    var receiver: scout_tool.Scout = .{
        .io = io,
        .tree = tree,
        .finder = lines.finder(),
        .watches = &watches,
        .store = null,
        .session = "receiver",
        .watch_scope = .{ .context = &gate, .check = watch_read_refusal },
        .read_scope = .{ .context = &gate, .check = scout_read_refusal },
    };
    const args = "{\"path\":\"src\",\"mode\":\"tree\",\"watch\":true}";
    const first = try receiver.call(arena, args, false);
    try testing.expect(!first.failed);
    try testing.expect(std.mem.find(u8, first.text, "revoked.md") != null);
    var stop: std.atomic.Value(bool) = .init(false);
    gate.put(try Policy.load(gpa, &.{
        null,
        \\{"rules":[{"deny":"file.read ~/repo/src/revoked.md"}]}
    }, paths), false);
    watches.folded();
    const changed = try receiver.refresh(arena, .none, &stop);
    try testing.expectEqual(1, changed.len);
    try testing.expect(std.mem.find(u8, changed[0], "visible.md") != null);
    try testing.expect(std.mem.find(u8, changed[0], "revoked.md") == null);
    try testing.expect(std.mem.find(u8, changed[0], ".env") == null);
    watches.folded();
    gate.put(try Policy.load(gpa, &.{
        null,
        \\{"rules":[{"deny":"file.read ~/repo/src"}]}
    }, paths), false);
    try testing.expectEqual(0, (try receiver.refresh(arena, .none, &stop)).len);
    try testing.expect(watches.items[0].pending);
    gate.put(try Policy.load(gpa, &.{}, paths), false);
    const restored = try receiver.refresh(arena, .none, &stop);
    try testing.expectEqual(1, restored.len);
    try testing.expect(std.mem.find(u8, restored[0], "revoked.md") != null);
}

test "session catalog: rooted Scout handles use the receiver's current read policy" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo/.ymir");
    try tmp.dir.createDirPath(io, "home/lib/nested");
    const relative_file = "home/lib/nested/private.zig";
    const old_source = "fn library_value() u32 { return 912; }";
    try tmp.dir.writeFile(io, .{ .sub_path = relative_file, .data = old_source ++ "\n" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/.ymir/roots.json",
        .data = "{\"roots\":{\"public\":\"../home/lib\"}}",
    });
    const root = try tmp.dir.realPathFileAlloc(io, "repo", arena);
    const home = try tmp.dir.realPathFileAlloc(io, "home", arena);
    const library = try tmp.dir.realPathFileAlloc(io, "home/lib", arena);
    const policy_roots: @import("../policy/layers.zig").Roots = .{
        .workspace = root,
        .project = root,
        .home = home,
    };
    var clock: FakeClock = .{ .wall = 5 };
    const policy = try Policy.load(gpa, &.{}, policy_roots);
    var gate: PolicyGate = .init(gpa, io, policy, .main, clock.clock());
    defer gate.deinit();

    const LibraryRoots = @import("../harness/library_roots.zig");
    var roots: LibraryRoots = .init(gpa, .{ .io = io, .cwd = root, .home = home });
    defer roots.deinit();
    roots.scope = .{ .context = &gate, .check = library_read_refusal };
    var recalls: RecallStore = .init(gpa, "ab".*);
    defer recalls.deinit();
    recalls.root = root;
    const repo = try tmp.dir.openDir(io, "repo", .{});
    defer repo.close(io);
    var disk: DiskTree = .{ .io = io, .root = repo };
    var lines: @import("../scout/line_finder.zig").LineFinder = .{};
    var receiver: scout_tool.Scout = .{
        .io = io,
        .tree = disk.tree(),
        .finder = lines.finder(),
        .store = &recalls,
        .session = "receiver",
        .read_scope = .{ .context = &gate, .check = scout_read_refusal },
        .library_roots = &roots,
    };

    // Start at the directory so the later denial must check a cited descendant.
    const initial = try receiver.call(arena,
        \\{"path":"public:","view":"full",
        \\ "queries":[{"id":"body","op":"body","symbol":"library_value"}]}
    , true);
    try testing.expect(!initial.failed);
    try testing.expect(std.mem.startsWith(u8, initial.text, "Evidence s1-ab (public:)"));
    try testing.expect(std.mem.find(u8, initial.text, old_source) != null);
    const logical_file = "public:nested/private.zig";
    try testing.expect(std.mem.find(u8, initial.text, logical_file) != null);
    try testing.expect(std.mem.find(u8, initial.text, library) == null);

    const recall_args = "{\"recall\":\"s1-ab\"}";
    const recalled = try receiver.call(arena, recall_args, false);
    try testing.expect(!recalled.failed);
    try testing.expect(std.mem.find(u8, recalled.text, "scope: public:") != null);
    try testing.expect(std.mem.find(u8, recalled.text, "Source: unchanged since") != null);
    const cut = std.mem.cutScalar(u8, initial.text, '\n') orelse
        return error.TestUnexpectedResult;
    const rows = cut[1];
    try testing.expect(std.mem.endsWith(u8, recalled.text, rows));
    try testing.expect(std.mem.find(u8, recalled.text, library) == null);

    const details = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        initial.details_json,
        .{},
    );
    const retention = details.object.get("retention").?.object;
    const handle = retention.get("result_id").?.string;
    const target = retention.get("targets").?.array.items[0].object.get("id").?.string;
    const native_expand = try std.json.Stringify.valueAlloc(arena, .{
        .path = library,
        .view = "full",
        .expand = .{ .result_id = handle, .targets = .{target}, .op = "body" },
    }, .{});
    const expanded = try receiver.call(arena, native_expand, false);
    try testing.expect(!expanded.failed);
    try testing.expect(std.mem.find(u8, expanded.text, old_source) != null);

    const save = try std.json.Stringify.valueAlloc(arena, .{
        .path = "public:nested/private.zig",
        .run = .{"body"},
        .queries = .{.{ .id = "body", .op = "body", .symbol = "library_value" }},
    }, .{});
    const saved = try receiver.call(arena, save, true);
    try testing.expect(!saved.failed);
    const registry = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        saved.details_json,
        .{},
    );
    const id = registry.object.get("investigation").?.object.get("id").?.string;
    const native_file = try tmp.dir.realPathFileAlloc(io, relative_file, arena);
    const native_listing = try std.json.Stringify.valueAlloc(arena, .{
        .path = native_file,
        .investigation_id = id,
        .run = [0][]const u8{},
    }, .{});
    const listed = try receiver.call(arena, native_listing, false);
    try testing.expect(!listed.failed);

    try tmp.dir.writeFile(io, .{ .sub_path = relative_file, .data = "// changed\n" });
    const stale = try receiver.call(arena, recall_args, false);
    try testing.expect(!stale.failed);
    const changed_note = "Source: changed or unreadable since: " ++ logical_file;
    try testing.expect(std.mem.find(u8, stale.text, changed_note) != null);
    try testing.expect(std.mem.find(u8, stale.text, old_source) != null);
    try testing.expect(std.mem.find(u8, stale.text, library) == null);

    gate.put(try Policy.load(gpa, &.{
        null,
        \\{"rules":[{"deny":"file.read ~/lib/nested/private.zig"}]}
    }, policy_roots), false);
    try testing.expect(try gate.allows_read(arena, library));
    try testing.expectEqualStrings("", try gate.scout_read_refusal(arena, native_file));
    try tmp.dir.writeFile(io, .{
        .sub_path = "home/lib/nested/visible.zig",
        .data = "// public marker\n",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = relative_file, .data = "// private marker\n" });
    const native_discovery = try std.json.Stringify.valueAlloc(arena, .{
        .paths = .{library},
        .view = "full",
        .queries = .{.{ .id = "hits", .op = "occurrences", .pattern = "marker" }},
    }, .{});
    const discovered = try receiver.call(arena, native_discovery, false);
    try testing.expect(!discovered.failed);
    try testing.expect(std.mem.find(u8, discovered.text, "public marker") != null);
    try testing.expect(std.mem.find(u8, discovered.text, "private marker") == null);
    try testing.expect(std.mem.find(u8, discovered.text, "private.zig") == null);
    try testing.expect(std.mem.find(u8, discovered.text, "public:") == null);
    // Other spellings of the library: `../` from the checkout and, on a case-insensitive file
    // system, a case variant. The policy must see the stored name of each file.
    const variant = try std.fs.path.join(arena, &.{ home, "LIB" });
    var variant_exists = true;
    Io.Dir.cwd().access(io, variant, .{}) catch |err| switch (err) {
        error.FileNotFound => variant_exists = false,
        else => |other| return other,
    };
    for ([_][]const u8{ "../home/lib", variant }, 0..) |spelling, index| {
        if (index == 1 and !variant_exists) continue;
        const spelled = try std.json.Stringify.valueAlloc(arena, .{
            .paths = .{spelling},
            .view = "full",
            .queries = .{.{ .id = "hits", .op = "occurrences", .pattern = "marker" }},
        }, .{});
        const found = try receiver.call(arena, spelled, false);
        try testing.expect(!found.failed);
        try testing.expect(std.mem.find(u8, found.text, "public marker") != null);
        try testing.expect(std.mem.find(u8, found.text, "private marker") == null);
        try testing.expect(std.mem.find(u8, found.text, "private.zig") == null);
    }

    const blocked_expansion = try receiver.call(arena, native_expand, false);
    try testing.expect(blocked_expansion.failed);
    try testing.expectEqualStrings(
        "retained target blocked; rerun discovery",
        blocked_expansion.text,
    );
    const blocked_listing = try receiver.call(arena, native_listing, false);
    try testing.expect(blocked_listing.failed);
    try testing.expectEqualStrings("investigation listing blocked", blocked_listing.text);
    const refused = try receiver.call(arena, recall_args, false);
    try testing.expect(refused.failed);
    try testing.expectEqualStrings(
        "recall blocked: the policy does not allow reads here",
        refused.text,
    );
    try testing.expect(std.mem.find(u8, refused.text, old_source) == null);
    try testing.expect(std.mem.find(u8, refused.text, library) == null);
}

const RootedScoutReceiver = struct {
    roots: @import("../harness/library_roots.zig"),
    disk: DiskTree,
    lines: @import("../scout/line_finder.zig").LineFinder = .{},

    const InitError = PutScoutRootError || Io.Dir.RealPathFileAllocError;

    fn init(
        fixture: *RootedScoutReceiver,
        arena: Allocator,
        dir: Io.Dir,
        config: []const u8,
    ) InitError!void {
        const io = testing.io;
        try dir.createDirPath(io, "repo/.ymir");
        try dir.writeFile(io, .{ .sub_path = "repo/.ymir/roots.json", .data = config });
        const checkout = try dir.realPathFileAlloc(io, "repo", arena);
        const root = try dir.openDir(io, "repo", .{});
        fixture.* = .{
            .disk = .{ .io = io, .root = root },
            .roots = .init(testing.allocator, .{ .io = io, .cwd = checkout }),
        };
    }

    fn deinit(fixture: *RootedScoutReceiver) void {
        fixture.disk.root.close(testing.io);
        fixture.roots.deinit();
        fixture.* = undefined;
    }

    fn scout(fixture: *RootedScoutReceiver) scout_tool.Scout {
        var tree = fixture.disk.tree();
        tree.checkout = fixture.roots.options.cwd;
        return .{
            .io = testing.io,
            .tree = tree,
            .finder = fixture.lines.finder(),
            .store = null,
            .session = "receiver",
            .library_roots = &fixture.roots,
        };
    }
};

const ReplaceScoutRoot = struct {
    dir: Io.Dir,
    swapped: bool = false,

    fn check(context: *anyopaque, _: Allocator, _: []const u8) Allocator.Error![]const u8 {
        const state: *ReplaceScoutRoot = @ptrCast(@alignCast(context));
        if (state.swapped) return "";
        const io = testing.io;
        state.dir.rename("lib", state.dir, "old", io) catch return "cannot move root";
        state.dir.rename("other", state.dir, "lib", io) catch return "cannot replace root";
        state.swapped = true;
        return "";
    }
};

const SCOUT_ROOT_REQUEST = "{\"path\":\"public:\",\"view\":\"full\"," ++
    "\"queries\":[{\"id\":\"body\",\"op\":\"body\",\"symbol\":\"library_value\"}]}";

const PutScoutRootError = Io.Dir.CreateDirPathError || Io.Dir.OpenError || Io.Dir.WriteFileError;

fn put_scout_root(dir: Io.Dir, name: []const u8, source: []const u8) PutScoutRootError!void {
    const io = testing.io;
    try dir.createDirPath(io, name);
    const child = try dir.openDir(io, name, .{});
    defer child.close(io);
    try child.writeFile(io, .{ .sub_path = "value.zig", .data = source });
}

test "session catalog: rooted Scout reads the pinned root after replacement" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try put_scout_root(tmp.dir, "lib", "fn library_value() u32 { return 912; }\n");
    try put_scout_root(tmp.dir, "other", "fn library_value() u32 { return 923; }\n");
    var fixture: RootedScoutReceiver = undefined;
    try fixture.init(arena, tmp.dir, "{\"roots\":{\"public\":\"../lib\"}}");
    defer fixture.deinit();
    var move: ReplaceScoutRoot = .{ .dir = tmp.dir };
    fixture.roots.scope = .{ .context = &move, .check = ReplaceScoutRoot.check };
    var receiver = fixture.scout();
    const answer = try receiver.call(arena, SCOUT_ROOT_REQUEST, false);
    try testing.expect(move.swapped);
    try testing.expect(!answer.failed);
    try testing.expect(std.mem.find(u8, answer.text, "return 912;") != null);
    try testing.expect(std.mem.find(u8, answer.text, "return 923;") == null);
}

test "session catalog: rooted Scout will not traverse a Windows junction" {
    // skip: Windows-only test.
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try put_scout_root(tmp.dir, "lib", "fn library_value() u32 { return 912; }\n");
    try put_scout_root(tmp.dir, "other", "fn library_value() u32 { return 923; }\n");
    const io = testing.io;
    const made = try std.process.run(arena, io, .{
        .argv = &.{ "cmd.exe", "/d", "/c", "mklink", "/J", "lib\\junction", "other" },
        .cwd = .{ .dir = tmp.dir },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
        .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } },
    });
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, made.term);
    // Delete the junction itself before fixture cleanup walks the tree.
    defer tmp.dir.deleteDir(io, "lib/junction") catch |err| {
        std.log.warn("Scout junction fixture cleanup: {t}", .{err});
    };
    var fixture: RootedScoutReceiver = undefined;
    try fixture.init(arena, tmp.dir, "{\"roots\":{\"public\":\"../lib\"}}");
    defer fixture.deinit();
    var receiver = fixture.scout();
    var context: u8 = 0;
    receiver.read_scope = .{ .context = &context, .check = struct {
        fn allow(_: *anyopaque, _: Allocator, _: []const u8) Allocator.Error![]const u8 {
            return "";
        }
    }.allow };
    const walked = try receiver.call(arena, SCOUT_ROOT_REQUEST, false);
    try testing.expect(!walked.failed);
    try testing.expect(std.mem.find(u8, walked.text, "return 912;") != null);
    try testing.expect(std.mem.find(u8, walked.text, "return 923;") == null);
    const args = "{\"path\":\"public:junction/value.zig\",\"view\":\"full\"," ++
        "\"queries\":[{\"id\":\"body\",\"op\":\"body\",\"symbol\":\"library_value\"}]}";
    const direct = try receiver.call(arena, args, false);
    try testing.expect(std.mem.find(u8, direct.text, "return 923;") == null);
}

test "session catalog: rooted Scout reads a Windows UNC library root" {
    // skip: Windows-only test.
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try put_scout_root(tmp.dir, "lib", "fn library_value() u32 { return 912; }\n");
    try put_scout_root(tmp.dir, "lib/hidden", "fn library_value() u32 { return 945; }\n");
    const io = testing.io;
    const paths = @import("../platform/paths.zig");
    const real = try tmp.dir.realPathFileAlloc(io, "lib", arena);
    const drive_path = try paths.display_path(arena, .windows, real);
    const parsed = std.fs.path.parsePathWindows(u8, drive_path);
    // skip: Windows drive-absolute or UNC localhost share unavailable.
    if (parsed.kind != .drive_absolute) return error.SkipZigTest;
    // A Windows host can disable its drive shares or deny the test account access.
    const unc = try arena.print("\\\\localhost\\{c}${s}", .{ drive_path[0], drive_path[2..] });
    const unc_file = try std.fs.path.join(arena, &.{ unc, "value.zig" });
    // skip: Windows drive-absolute or UNC localhost share unavailable.
    Io.Dir.cwd().access(io, unc_file, .{}) catch return error.SkipZigTest;

    const config = try std.json.Stringify.valueAlloc(arena, .{ .roots = .{ .public = unc } }, .{});
    var fixture: RootedScoutReceiver = undefined;
    try fixture.init(arena, tmp.dir, config);
    defer fixture.deinit();
    // A deny rule below the UNC root: the policy must see the share's stored name.
    const rule = try arena.print("file.read {s}/hidden/**", .{unc});
    const layer = try std.json.Stringify.valueAlloc(arena, .{ .rules = .{.{ .deny = rule }} }, .{});
    const checkout = try tmp.dir.realPathFileAlloc(io, "repo", arena);
    var clock: FakeClock = .{ .wall = 5 };
    const policy = try Policy.load(testing.allocator, &.{ null, layer }, .{
        .workspace = checkout,
        .project = checkout,
        .home = checkout,
    });
    var gate: PolicyGate = .init(testing.allocator, io, policy, .main, clock.clock());
    defer gate.deinit();
    const hidden_file = try std.fs.path.join(arena, &.{ unc, "hidden", "value.zig" });
    try testing.expect(!try gate.allows_read(arena, hidden_file));
    fixture.roots.scope = .{ .context = &gate, .check = library_read_refusal };
    var receiver = fixture.scout();
    receiver.read_scope = .{ .context = &gate, .check = scout_read_refusal };
    const answer = try receiver.call(arena, SCOUT_ROOT_REQUEST, false);
    errdefer std.debug.print("UNC Scout: {s}\n", .{answer.text});
    try testing.expect(!answer.failed);
    try testing.expect(std.mem.find(u8, answer.text, "public:value.zig") != null);
    try testing.expect(std.mem.find(u8, answer.text, "return 912;") != null);
    try testing.expect(std.mem.find(u8, answer.text, "return 945;") == null);
    try testing.expect(std.mem.find(u8, answer.text, "hidden") == null);
    try testing.expect(std.mem.find(u8, answer.text, "localhost") == null);
}

test "session catalog: rooted Scout reports root diagnostics on query failure once" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture: RootedScoutReceiver = undefined;
    try put_scout_root(tmp.dir, "lib", "fn library_value() u32 { return 912; }\n");
    try fixture.init(
        arena,
        tmp.dir,
        "{\"roots\":{\"public\":\"../lib\",\"xx\":{\"sub\":1}}}",
    );
    defer fixture.deinit();
    var receiver = fixture.scout();
    const invalid = "{\"path\":\"public:\",\"queries\":[]}";
    const failed = try receiver.call(arena, invalid, false);
    try testing.expect(failed.failed);
    const diagnostic = "roots file problem: .ymir/roots.json: field roots.xx.sub";
    try testing.expect(std.mem.find(u8, failed.text, diagnostic) != null);
    try testing.expect(std.mem.find(u8, failed.text, "queries must contain") != null);
    const repeated = try receiver.call(arena, invalid, false);
    try testing.expect(repeated.failed);
    try testing.expect(std.mem.find(u8, repeated.text, diagnostic) == null);
}

/// A catalog of MCP-named tools that answer with their name and arguments.
const EchoCatalog = struct {
    results: [PENDING_MAX][]const u8 = @splat(""),
    count: u32 = 0,
    arena: std.heap.ArenaAllocator,

    const TOOLS = [_]Tool{
        .{ .name = "mcp__notes__list", .description = "", .schema_json = "{}", .effect = .process },
        .{
            .name = "mcp__files__write",
            .description = "",
            .schema_json = "{}",
            .effect = .process,
        },
        .{ .name = "mcp__web__fetch", .description = "", .schema_json = "{}", .effect = .process },
    };
    const VTABLE: Catalog.VTable = .{ .list = echo_list, .start = echo_start, .wait = echo_wait };

    fn catalog(echo: *EchoCatalog) Catalog {
        return .{ .context = echo, .vtable = &VTABLE };
    }

    fn echo_list(_: *anyopaque) []const Tool {
        return &TOOLS;
    }

    fn echo_start(
        context: *anyopaque,
        name: []const u8,
        args_json: []const u8,
        _: catalog_module.StartOptions,
        _: *const std.atomic.Value(bool),
    ) catalog_module.StartError!CallId {
        const echo: *EchoCatalog = @ptrCast(@alignCast(context));
        if (echo.count == PENDING_MAX) return error.OutOfMemory;
        echo.results[echo.count] = try echo.arena.allocator().print(
            "ran {s} {s}",
            .{ name, args_json },
        );
        echo.count += 1;
        return @fromBackingInt(echo.count - 1);
    }

    fn echo_wait(context: *anyopaque, id: CallId, arena: Allocator) error{OutOfMemory}!Result {
        const echo: *EchoCatalog = @ptrCast(@alignCast(context));
        return .{ .text = try arena.dupe(u8, echo.results[@backingInt(id)]) };
    }
};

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
    var list: net.Allowlist = try .init_default(testing.allocator);
    defer list.deinit(testing.allocator);
    var install: InstallTools = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .clock = clock.clock(),
        .guard = .{ .kind = .passthrough, .available = false },
        .env = &.{},
        .path_env = "",
        .allowlist = &list,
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

test "session catalog: MCP calls in a codemode script pass the policy gate on their final arguments" {
    var clock: FakeClock = .{ .wall = 5 };
    const policy = try Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"allow\":\"mcp notes/*\"},{\"ask\":\"mcp files/write\"}," ++
            "{\"deny\":\"mcp web/*\",\"why\":\"no web tools\"}]}"},
        .{ .workspace = "/p", .project = "/p" },
    );
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .main, clock.clock());
    defer gate.deinit();
    var echo: EchoCatalog = .{ .arena = .init(testing.allocator) };
    defer echo.arena.deinit();
    var tool: AgentTool = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .catalog = echo.catalog(),
        .gate = gate.agent_gate(),
    };
    defer tool.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stop: std.atomic.Value(bool) = .init(false);
    const Case = struct { code: []const u8, failed: bool, part: []const u8 };
    const cases = [_]Case{
        // The script builds the arguments; the gate and the server see the same JSON.
        .{
            .code = "local n = 2; return tools.mcp__notes__list{limit=n}",
            .failed = false,
            .part = "ran mcp__notes__list {\"limit\":2}",
        },
        .{
            .code = "local p = \"a\" .. \".txt\"; return tools.mcp__files__write{path=p}",
            .failed = true,
            .part = "Blocked: the policy asks before mcp__files__write a.txt",
        },
        .{
            .code = "return tools.mcp__web__fetch{url=\"https://a\"}",
            .failed = true,
            .part = "no web tools",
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
        if (std.mem.find(u8, result.text, case.part) == null) {
            std.debug.print("expected \"{s}\" in:\n{s}\n", .{ case.part, result.text });
            return error.TestUnexpectedResult;
        }
    }
    // Only the allowed call reached the catalog.
    try testing.expectEqual(@as(u32, 1), echo.count);
}
const PLUGIN_MANIFEST =
    "{\"id\":\"demo\",\"version\":\"1\",\"contract\":1,\"experimental\":true,\"runtime\":\"lua\"" ++
    ",\"entry\":\"plugin.lua\",\"roles\":\"server\"}";
/// Three tools; each call answers with its operation and its arguments.
const PLUGIN_ENTRY =
    \\return function(operation, input)
    \\  if operation == "register" then
    \\    return ymir.json.encode(ymir.json.array({
    \\      {kind = "tool", id = "greet", description = "Greets", input_schema = "{}"},
    \\      {kind = "tool", id = "write", description = "Writes", input_schema = "{}"},
    \\      {kind = "tool", id = "fetch", description = "Fetches", input_schema = "{}"}}))
    \\  end
    \\  if input == '"invalid output"' then return 'not JSON' end
    \\  return ymir.json.encode({ran = operation, args = ymir.json.decode(input)})
    \\end
;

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
        .{ .sub_path = "source/plugin.json", .data = PLUGIN_MANIFEST },
    );
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "source/plugin.lua", .data = PLUGIN_ENTRY });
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
    var echo: EchoCatalog = .{ .arena = .init(testing.allocator) };
    defer echo.arena.deinit();
    var plugins: PluginCatalog = .init(
        testing.allocator,
        echo.catalog(),
        EchoCatalog.TOOLS.len,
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
            .code = "local n = \"A\" .. \"da\"; return tools.plugin__demo__greet{name=n}",
            .failed = false,
            .part = "{\"args\":{\"name\":\"Ada\"},\"ran\":\"tool.greet\"}",
            .absent = "Blocked",
        },
        // Ask: a script cannot ask, so the call is blocked before it runs.
        .{
            .code = "local p = \"a\" .. \".txt\"; return tools.plugin__demo__write{path=p}",
            .failed = true,
            .part = "Blocked: the policy asks before plugin__demo__write",
            .absent = "tool.write",
        },
        // Deny: the rule's reason, and the plugin does not run.
        .{
            .code = "return tools.plugin__demo__fetch{url=\"https://a\"}",
            .failed = true,
            .part = "no web tools",
            .absent = "tool.fetch",
        },
        // An inner tool still goes to the inner catalog.
        .{
            .code = "return tools.mcp__notes__list{limit=2}",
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

test "session catalog: skill runs in codemode but is not a provider tool" {
    const gpa = testing.allocator;
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    var echo: EchoCatalog = .{ .arena = .init(gpa) };
    defer echo.arena.deinit();
    var skills: SkillSession = .init(gpa, testing.io, &.{.{
        .info = .{
            .name = "notes",
            .description = "Read notes",
            .path = "notes/SKILL.md",
            .on = true,
        },
        .hidden = false,
        .sub = false,
    }});
    defer skills.deinit();
    var plugins: PluginCatalog = .init(gpa, echo.catalog(), EchoCatalog.TOOLS.len, null);
    defer plugins.deinit();
    try plugins.set_skills(&skills, null);
    var codemode: AgentTool = .{ .gpa = gpa, .io = testing.io, .catalog = plugins.catalog() };
    defer codemode.deinit();
    var inner: mcp.tools.Set = .{
        .inner = Tools.none,
        .schemas = &.{},
        .entries = &.{},
        .refused = &.{},
    };
    var agent_tools: AgentTools = try .init(gpa, &inner, &codemode, null);
    defer agent_tools.deinit(gpa);
    try testing.expectEqualStrings("scout codemode check lsp ", try schema_names(
        arena,
        agent_tools.tools().schemas(),
    ));
    var stop: std.atomic.Value(bool) = .init(false);
    const args = "{\"code\":\"return tools.skill{select='notes'}\"}";
    const result = agent_tools.tools().run(
        arena,
        .{ .id = "skill-select", .name = AgentTool.NAME, .args_json = args },
        &stop,
    );
    try testing.expect(!result.is_error);
    try testing.expect(std.mem.find(
        u8,
        result.text,
        "Selected the notes skill for the user's request; this does not load its text.",
    ) != null);
    try testing.expectEqualStrings("notes", try skills.inherited(arena));
    try testing.expectEqual(@as(u32, 0), echo.count);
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
        .{ .sub_path = "source/plugin.json", .data = PLUGIN_MANIFEST },
    );
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "source/plugin.lua", .data = PLUGIN_ENTRY });
    var host: Host = try .init(testing.allocator, testing.io, .{
        .plugins_dir = try std.fs.path.join(arena, &.{ base, "plugins" }),
        .store_path = try std.fs.path.join(arena, &.{ base, "plugins.db" }),
        .root = base,
    });
    defer host.deinit();
    var echo: EchoCatalog = .{ .arena = .init(testing.allocator) };
    defer echo.arena.deinit();
    // The first echo tool stands for a harness tool; the other two are MCP tools.
    var plugins: PluginCatalog = .init(
        testing.allocator,
        echo.catalog(),
        EchoCatalog.TOOLS.len - 1,
        &host,
    );
    defer plugins.deinit();
    const catalog = plugins.catalog();
    try testing.expectEqual(EchoCatalog.TOOLS.len, catalog.list().len);
    try host.install(arena, try std.fs.path.join(arena, &.{ base, "source" }), null);
    try host.set(arena, "demo", .trust, null);
    try host.set(arena, "demo", .enable, null);
    try host.reload(arena, null);
    const listed = catalog.list();
    try testing.expectEqual(EchoCatalog.TOOLS.len + 3, listed.len);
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
    var echo: EchoCatalog = .{ .arena = .init(testing.allocator) };
    defer echo.arena.deinit();
    // The first echo tool stands for a harness tool; the other two are MCP tools.
    var plugins: PluginCatalog = .init(
        testing.allocator,
        echo.catalog(),
        EchoCatalog.TOOLS.len - 1,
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

test "session catalog: model tool order puts extensions after built-in tools" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const host = try demo_host(&tmp, arena);
    defer host.deinit();
    var echo: EchoCatalog = .{ .arena = .init(testing.allocator) };
    defer echo.arena.deinit();
    var codemode: AgentTool = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .catalog = echo.catalog(),
    };
    defer codemode.deinit();
    var set: mcp.tools.Set = .{
        .inner = Tools.none,
        .schemas = &.{
            .{ .name = "read", .description = "", .schema = "{}" },
            .{ .name = "mcp__notes__list", .description = "", .schema = "{}" },
        },
        .entries = &.{.{
            .name = "mcp__notes__list",
            .remote = "list",
            .server = "notes",
            .client = undefined,
        }},
        .refused = &.{},
    };
    var agent_tools: AgentTools = try .init(testing.allocator, &set, &codemode, host);
    defer agent_tools.deinit(testing.allocator);
    try testing.expectEqualStrings(
        "read scout codemode check lsp greet plugin__demo__write fetch mcp__notes__list ",
        try schema_names(arena, agent_tools.tools().schemas()),
    );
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
    var echo: EchoCatalog = .{ .arena = .init(gpa) };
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
        .{ .sub_path = "source/plugin.json", .data = PLUGIN_MANIFEST },
    );
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "source/plugin.lua", .data = PLUGIN_ENTRY });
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

fn schema_names(arena: Allocator, schemas: []const types.ToolSchema) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (schemas) |schema| {
        try out.appendSlice(arena, schema.name);
        try out.append(arena, ' ');
    }
    return out.items;
}

test "session catalog: a direct plugin call joins the model's tools and passes the policy gate as mcp plugin/tool" {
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
        .{ .sub_path = "source/plugin.json", .data = PLUGIN_MANIFEST },
    );
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "source/plugin.lua", .data = PLUGIN_ENTRY });
    var host: Host = try .init(testing.allocator, testing.io, .{
        .plugins_dir = try std.fs.path.join(arena, &.{ base, "plugins" }),
        .store_path = try std.fs.path.join(arena, &.{ base, "plugins.db" }),
        .root = base,
    });
    defer host.deinit();

    var clock: FakeClock = .{ .wall = 5 };
    const policy = try Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"allow\":\"mcp demo/greet\"},{\"ask\":\"mcp demo/write\"}," ++
            "{\"deny\":\"mcp demo/fetch\",\"why\":\"no web tools\"}]}"},
        .{ .workspace = "/p", .project = "/p" },
    );
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .main, clock.clock());
    defer gate.deinit();
    var echo: EchoCatalog = .{ .arena = .init(testing.allocator) };
    defer echo.arena.deinit();
    var codemode: AgentTool = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .catalog = echo.catalog(),
        .gate = gate.agent_gate(),
    };
    defer codemode.deinit();
    var no_mcp: mcp.tools.Set = .{
        .inner = Tools.none,
        .schemas = &.{},
        .entries = &.{},
        .refused = &.{},
    };
    var agent_tools: AgentTools = try .init(testing.allocator, &no_mcp, &codemode, &host);
    defer agent_tools.deinit(testing.allocator);
    const tools = agent_tools.tools();
    const before = try schema_names(arena, tools.schemas());
    try testing.expectEqualStrings("scout codemode check lsp ", before);

    // The reload that publishes the plugin adds its tools after the built-in tools.
    try host.install(arena, try std.fs.path.join(arena, &.{ base, "source" }), null);
    try host.set(arena, "demo", .trust, null);
    try host.set(arena, "demo", .enable, null);
    try host.reload(arena, null);
    try testing.expectEqualStrings(
        "scout codemode check lsp greet plugin__demo__write fetch ",
        try schema_names(arena, tools.schemas()),
    );

    var stop: std.atomic.Value(bool) = .init(false);
    const agent_gate = gate.agent_gate();
    // Allow: the call runs with the arguments the gate checked.
    const offered = tools.schemas();
    try testing.expectEqualStrings("greet", offered[4].name);
    try testing.expectEqualStrings("plugin__demo__greet", offered[4].route_name);
    try testing.expectEqualStrings("plugin__demo__write", offered[5].name);
    try testing.expectEqualStrings("", offered[5].route_name);
    const greet: tools_module.Call = .{
        .id = "d1",
        .name = try arena.dupe(u8, offered[4].route_name),
        .args_json = "{\"name\":\"Ada\"}",
    };
    try testing.expect(agent_gate.check(.{
        .id = greet.id,
        .name = greet.name,
        .args = greet.args_json,
    }) == .allow);
    stop.store(true, .release);
    const stopped = tools.run(arena, greet, &stop);
    try testing.expect(stopped.is_error);
    try testing.expectEqualStrings("plugin tool cancelled before dispatch", stopped.text);
    stop.store(false, .release);
    const ran = tools.run(arena, greet, &stop);
    try testing.expect(!ran.is_error);
    try testing.expectEqualStrings(
        "{\"args\":{\"name\":\"Ada\"},\"ran\":\"tool.greet\"}",
        ran.text,
    );
    var invalid = greet;
    invalid.args_json = "{";
    const invalid_input = tools.run(arena, invalid, &stop);
    try testing.expect(invalid_input.is_error);
    try testing.expectEqualStrings(
        "plugin demo: plugin input is invalid or oversized JSON",
        invalid_input.text,
    );
    invalid.args_json = "\"invalid output\"";
    const invalid_output = tools.run(arena, invalid, &stop);
    try testing.expect(invalid_output.is_error);
    try testing.expectEqualStrings("plugin demo: plugin output is not valid JSON", invalid_output.text);
    // Ask: the approval names the action mcp demo/write.
    const asked = agent_gate.check(.{
        .id = "d2",
        .name = "plugin__demo__write",
        .args = "{\"path\":\"a.txt\"}",
    });
    try testing.expectEqualStrings("mcp demo/write\x00", asked.ask.asked);
    // Deny: the rule's reason.
    try testing.expectEqualStrings("fetch", offered[6].name);
    const denied = agent_gate.check(.{ .id = "d3", .name = offered[6].route_name, .args = "{}" });
    try testing.expect(std.mem.find(u8, denied.deny, "no web tools") != null);
    // A direct call never reaches codemode's catalog.
    try testing.expectEqual(@as(u32, 0), echo.count);

    // Revocation refuses calls from the previous catalog, even before a reload.
    try host.set(arena, "demo", .disable, null);
    const revoked = tools.run(arena, greet, &stop);
    try testing.expect(revoked.is_error);
    try testing.expectEqualStrings("plugin tool is not active", revoked.text);
    try host.reload(arena, null);
    const after = try schema_names(arena, tools.schemas());
    try testing.expectEqualStrings("scout codemode check lsp ", after);
    const gone = tools.run(arena, greet, &stop);
    try testing.expect(gone.is_error);
    try testing.expectEqualStrings("plugin tool is not active", gone.text);
}

/// The schemas the agent sends after `describe(options)`, with the project lines of a
/// `.ymir/notes.json`: bash's description and codemode's equal the expected bytes.
fn expect_described(options: description.Options, expected: []const u8) !void {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(testing.io, ".ymir");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = description.NOTES_FILE, .data =
        \\{"codemode": ["zig build check -> check{}", "rg PATTERN src -> tools.grep{pattern=\"PATTERN\",path=\"src\"}"]}
    });
    var with_lines = options;
    with_lines.project_lines = try description.project_lines(
        arena,
        testing.io,
        try tmp.dir.realPathFileAlloc(testing.io, ".", arena),
    );
    var echo: EchoCatalog = .{ .arena = .init(testing.allocator) };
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
    try testing.expectEqualStrings(
        AgentTool.DESCRIPTION,
        agent_tools.tools().schemas()[2].description,
    );
    try agent_tools.describe(with_lines);
    const sent = agent_tools.tools().schemas();
    try testing.expectEqualStrings("bash scout codemode check lsp ", try schema_names(arena, sent));
    const bash = comptime model_tools.harness(.bash).description;
    const bash_text = if (options.preferred) bash ++ " " ++ description.BASH_PREFERENCE else bash;
    try testing.expectEqualStrings(bash_text, sent[0].description);
    try testing.expectEqualStrings(expected, sent[2].description);
}

fn expect_prompt_variant(value: ?[]const u8, old: []const u8, new: []const u8) !void {
    const layers = @import("../settings/layers.zig");
    var stack = layers.empty_stack();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const key = "prompt_variant";
    if (value) |json| stack.set(.global, .{ .members = &.{.{ .key = key, .value = json }} });
    const variant = try layers.prompt_variant(arena, &stack);
    const main = @embedFile("../codemode/testdata/description_main.txt");
    const expected = if (old.len == 0) main else changed: {
        const offset = std.mem.find(u8, main, old) orelse return error.MissingReferenceText;
        break :changed try arena.print("{s}{s}{s}", .{
            main[0..offset], new, main[offset + old.len ..],
        });
    };
    try expect_described(.{ .form = .main, .variant = variant, .tree_sitter = true }, expected);
    try testing.expect(prompt.preferred_of(&.{.{
        .name = "codemode",
        .description = expected,
        .schema = "{}",
    }}));
}

// no reference test: git grep -n 'prompt_variant' a0301b53d -- src
// The existing main description snapshot pins the reference arm, including the Zig additions.
test "prompt variant: the default description keeps every byte" {
    try expect_prompt_variant(null, "", "");
    try expect_prompt_variant("\"reference\"", "", "");
    try expect_prompt_variant("\"invalid\"", "", "");
}

// no reference test: git grep -n 'prompt_variant' a0301b53d -- src
test "prompt variant: batch_reads changes only the preference sentence" {
    try expect_prompt_variant(
        "\"batch_reads\"",
        "Prefer codemode over bash and single calls for 2+ reads, searches " ++
            "or lsp calls, loops, output filtering and any ;, && or | chain. ",
        "Use one codemode script for reads, searches and lookups needed for the next decision, " ++
            "including follow-ups you can select in Lua; prefer it to bash for loops, output " ++
            "filtering and any ;, && or | chain. ",
    );
}

// no reference test: git grep -n 'prompt_variant' a0301b53d -- src
test "prompt variant: ready_edit changes only the edit example" {
    try expect_prompt_variant(
        "\"ready_edit\"",
        "Edit and check: local p=\"src/a.c\"; claim{paths={p}}; ",
        "Edit and check on a path ready for editing: local p=\"src/a.c\"; ",
    );
}

// no reference test: git grep -n 'prompt_variant' a0301b53d -- src
test "prompt variant: exact_anchor changes only the oldText sentence" {
    try expect_prompt_variant(
        "\"exact_anchor\"",
        "oldText must match once; include enough exact surrounding context.",
        "Build oldText from the exact file bytes (including tabs and spaces), " ++
            "with enough unchanged context to match once.",
    );
}

test "prompt variant: scout_at_search changes only the search line" {
    try expect_prompt_variant(
        "\"scout_at_search\"",
        "  Search: tools.grep{pattern=\"main\",path=\"src\",glob=\"*.c\"}; " ++
            "structured items have path,line,col,text,symbol,kind;",
        "  Search (a count, a file list, or a pattern in a known file; a place not " ++
            "known yet goes to scout): tools.grep{pattern=\"main\",path=\"src\"," ++
            "glob=\"*.c\"}; structured items have path,line,col,text,symbol,kind;",
    );
}

test "prompt variant: shell_pairs changes only the shell-to-codemode line" {
    try expect_prompt_variant(
        "\"shell_pairs\"",
        "  cat/sed/head -> tools.read{path=\"src/a.c\",offset=10,limit=31}; " ++
            "wc -l -> tools.read({path=\"src/a.c\",limit=1},{structured=true}).total",
        "  cat/sed/head -> tools.read{path=\"src/a.c\",offset=10,limit=31}; " ++
            "wc -l -> tools.read({path=\"src/a.c\",limit=1},{structured=true}).total; " ++
            "grep/rg -> tools.grep or refs{name=\"X\",path=\"src\"}; " ++
            "find/ls -> tools.find, tools.ls; git log/diff/show -> git{}",
    );
}

test "prompt variant: check_in_edit_call changes only the system prompt edit-check line" {
    try expect_prompt_variant("\"check_in_edit_call\"", "", "");
    const layers = @import("../settings/layers.zig");
    var stack = layers.empty_stack();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    stack.set(.global, .{ .members = &.{.{
        .key = "prompt_variant",
        .value = "\"check_in_edit_call\"",
    }} });
    const variant = try layers.prompt_variant(arena, &stack);
    try testing.expectEqual(.check_in_edit_call, variant);
    const base = prompt.head_of(.main, outcome_pieces.DEFAULT);
    const old = "Check edited code before builds/tests.";
    const new = "Check edited code in the call that edits it, before builds/tests.";
    const offset = std.mem.find(u8, base, old) orelse return error.MissingReferenceText;
    const expected = try arena.print("{s}{s}{s}", .{
        base[0..offset], new, base[offset + old.len ..],
    });
    try testing.expectEqualStrings(
        expected,
        prompt.head_of_variant(.main, outcome_pieces.DEFAULT, variant),
    );
    try testing.expectEqualStrings(
        base,
        prompt.head_of_variant(.main, outcome_pieces.DEFAULT, .reference),
    );
}

test "prompt variant: guide_single_read keeps description and system prompt byte-identical" {
    try expect_prompt_variant("\"guide_single_read\"", "", "");
    const layers = @import("../settings/layers.zig");
    var stack = layers.empty_stack();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    stack.set(.global, .{ .members = &.{.{
        .key = "prompt_variant",
        .value = "\"guide_single_read\"",
    }} });
    const variant = try layers.prompt_variant(arena, &stack);
    try testing.expectEqual(.guide_single_read, variant);
    try testing.expectEqualStrings(
        prompt.head_of(.main, outcome_pieces.DEFAULT),
        prompt.head_of_variant(.main, outcome_pieces.DEFAULT, variant),
    );
}

test "prompt variant: shell_result keeps description and system prompt byte-identical" {
    try expect_prompt_variant("\"shell_result\"", "", "");
    const layers = @import("../settings/layers.zig");
    var stack = layers.empty_stack();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    stack.set(.global, .{ .members = &.{.{
        .key = "prompt_variant",
        .value = "\"shell_result\"",
    }} });
    const variant = try layers.prompt_variant(arena, &stack);
    try testing.expectEqual(.shell_result, variant);
    try testing.expectEqualStrings(
        prompt.head_of(.main, outcome_pieces.DEFAULT),
        prompt.head_of_variant(.main, outcome_pieces.DEFAULT, variant),
    );
}

test "session catalog: the codemode description of the main form equals the testdata" {
    try expect_described(
        .{ .form = .main, .tree_sitter = true },
        @embedFile("../codemode/testdata/description_main.txt"),
    );
}

test "session catalog: the codemode description of the supervisor form equals the main testdata" {
    try expect_described(
        .{ .form = .supervisor, .tree_sitter = true },
        @embedFile("../codemode/testdata/description_main.txt"),
    );
}

test "session catalog: the codemode description of a worker that files a report equals the testdata" {
    try expect_described(
        .{ .form = .worker, .tree_sitter = true, .report = true },
        @embedFile("../codemode/testdata/description_worker.txt"),
    );
}

test "session catalog: the codemode description of a worker with no report equals the oracle testdata" {
    try expect_described(
        .{ .form = .worker, .tree_sitter = true },
        @embedFile("../codemode/testdata/description_oracle.txt"),
    );
}

test "session catalog: a reviewer's codemode description equals the worker testdata" {
    try expect_described(
        .{ .form = prompt.Role.reviewer.form(), .tree_sitter = true, .report = true },
        @embedFile("../codemode/testdata/description_worker.txt"),
    );
}

test "session catalog: the codemode description of the oracle form equals the testdata" {
    try expect_described(
        .{ .form = .oracle, .tree_sitter = true },
        @embedFile("../codemode/testdata/description_oracle.txt"),
    );
}

test "session catalog: the preference off leaves bash's description and drops codemode's first line" {
    const main = @embedFile("../codemode/testdata/description_main.txt");
    try expect_described(
        .{ .form = .main, .preferred = false, .tree_sitter = true },
        main[std.mem.findScalar(u8, main, '\n').? + 1 ..],
    );
}

// reference: src/agent_core/codemode_preference_test.odin:16
// reference: src/agent_core/tooling_test.odin:91
test "session catalog: a settings change of the preference and a tooling change rebuild the descriptions" {
    const main = @embedFile("../codemode/testdata/description_main.txt");
    var echo: EchoCatalog = .{ .arena = .init(testing.allocator) };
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
    try agent_tools.retool(true, true);
    agent_tools.set_preferred(false);
    try testing.expectEqualStrings(
        AgentTool.DESCRIPTION,
        agent_tools.tools().schemas()[2].description,
    );
    codemode.bash_preferred_next.store(.initial, .release);
    var first = "zig build check -> check{}".*;
    var second = "rg PATTERN src -> tools.grep{pattern=\"PATTERN\",path=\"src\"}".*;
    var lines = [_][]const u8{ &first, &second };
    try agent_tools.describe(.{ .form = .main, .tree_sitter = true, .project_lines = &lines });
    // The caller can release the project notes before the settings rebuild.
    @memset(&first, ' ');
    @memset(&second, ' ');
    lines = @splat("");
    try testing.expectEqualStrings(main, agent_tools.tools().schemas()[2].description);
    // The preference off: the next schema read drops the head and bash's line.
    agent_tools.set_preferred(false);
    var sent = agent_tools.tools().schemas();
    try testing.expectEqualStrings(model_tools.harness(.bash).description, sent[0].description);
    try testing.expectEqualStrings(
        main[std.mem.findScalar(u8, main, '\n').? + 1 ..],
        sent[2].description,
    );
    // On again: both come back.
    agent_tools.set_preferred(true);
    sent = agent_tools.tools().schemas();
    const bash = comptime model_tools.harness(.bash).description;
    try testing.expectEqualStrings(bash ++ " " ++ description.BASH_PREFERENCE, sent[0].description);
    try testing.expectEqualStrings(main, sent[2].description);
    // The tooling: no grammar covers a type now, an LSP server does.
    try agent_tools.retool(true, false);
    sent = agent_tools.tools().schemas();
    try testing.expect(std.mem.find(u8, sent[2].description, description.TS_LINE) == null);
    try testing.expect(std.mem.find(u8, sent[2].description, description.LSP_LINE) != null);
    // The tools mode codemode: the head leaves out the direct-call clause; all brings it back.
    agent_tools.set_tools_only(true);
    sent = agent_tools.tools().schemas();
    try testing.expect(std.mem.startsWith(u8, sent[2].description, description.PREFERENCE_HEAD ++
        description.PREFERENCE_TAIL ++ "\n"));
    try testing.expect(std.mem.find(u8, sent[2].description, description.DIRECT_CLAUSE) == null);
    agent_tools.set_tools_only(false);
    sent = agent_tools.tools().schemas();
    try testing.expect(std.mem.startsWith(u8, sent[2].description, description.PREFERENCE_HEAD ++
        description.DIRECT_CLAUSE));
}

test "codemode helpers: blame with an empty dir reads in the working directory" {
    const gpa = testing.allocator;
    const io = testing.io;
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.writeFile(io, .{ .sub_path = "only-here.txt", .data = "" });
    var clock: FakeClock = .{ .wall = 1 };
    var harness: Harness = undefined;
    try harness.init(.{
        .gpa = gpa,
        .io = io,
        .clock = clock.clock(),
        .guard = .{ .kind = .passthrough, .available = false },
        .profiles = &.{null},
        .root = root,
        .home = root,
        .env = &.{},
        .spill_dir = root,
        .bash = "/bin/bash",
    });
    defer harness.deinit();
    var view: HarnessView = try .init(gpa, harness.tool_catalog());
    defer view.deinit(gpa);
    const stop: std.atomic.Value(bool) = .init(false);
    const source = "return select(2,pcall(git,{dir='',blame={path='only-here.txt'}}))";
    const result = try codemode_module.run(gpa, arena, view.catalog(), source, .{ .stop = &stop });
    try testing.expectEqualStrings("blame: only-here.txt is empty", result.text);
}

const WireDetails = struct {
    executed: []const u8,
    job_result_retained_peak: usize,
    native_scratch_capacity: usize,
};

const WIRE_CODE = "tools.edit{path=\"a\",oldText=\"a\",newText=\"b\"}; error(\"later failure\")";

fn wire_details(arena: std.mem.Allocator, code: []const u8) !WireDetails {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.writeFile(io, .{ .sub_path = "a", .data = "a\n" });
    var clock: FakeClock = .{ .wall = 1 };
    var harness: Harness = undefined;
    try harness.init(.{
        .gpa = gpa,
        .io = io,
        .clock = clock.clock(),
        .guard = .{ .kind = .passthrough, .available = false },
        .profiles = &.{null},
        .root = root,
        .home = root,
        .env = &.{},
        .spill_dir = root,
        .bash = "/bin/bash",
    });
    defer harness.deinit();
    var view: HarnessView = try .init(gpa, harness.tool_catalog());
    defer view.deinit(gpa);
    const stop: std.atomic.Value(bool) = .init(false);
    var tool: AgentTool = .{ .gpa = gpa, .io = io, .catalog = view.catalog() };
    defer tool.deinit();
    const tools = tool.tools();
    const input = .{ .code = code, .language = "lua" };
    const args = try std.json.Stringify.valueAlloc(arena, input, .{});
    _ = tools.stream(.{ .id = "c1", .name = "codemode", .args_json = args });
    const result = tools.run(
        arena,
        .{ .id = "c1", .name = "codemode", .args_json = args },
        &stop,
    );
    try testing.expect(result.is_error);
    return std.json.parseFromSliceLeaky(WireDetails, arena, result.details, .{
        .ignore_unknown_fields = true,
    });
}

// reference: src/native_eval/executed.odin:284–322
// expected from: the reference binary, WIRECASE / c1 (completed result).
test "harness codemode wire: executed text" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const details = try wire_details(memory.allocator(), WIRE_CODE);
    try testing.expectEqualStrings(
        "-- executed structure (native engine): the statements as they ran, " ++
            "a blank line between groups\n" ++
            "-- a group: the statements whose calls started between two waits for a result " ++
            "(approximate start times)\n" ++
            "tools.edit{path=\"a\",oldText=\"a\",newText=\"b\"}\n;\nerror(\"later failure\")\n",
        details.executed,
    );
}

// no reference test: git grep -n 'result_peak\|patch_details(' a0301b53d -- '*_test.odin'
// expected from: the reference binary, WIRECASE / c1 (completed result).
test "harness codemode wire: retained result bytes" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const details = try wire_details(memory.allocator(), WIRE_CODE);
    try testing.expectEqual(56, details.job_result_retained_peak);
}

// reference: src/codemode/lua_json.odin:12–29
// The reference reserves an arena. This evaluator reuses its JSON byte buffer instead.
test "harness codemode wire: native scratch capacity" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const baseline = try wire_details(arena, "error(\"later failure\")");
    const small = try wire_details(arena, WIRE_CODE);
    const args = "{\"path\":\"a\",\"oldText\":\"a\",\"newText\":\"b\"}";
    try testing.expect(small.native_scratch_capacity >= args.len);
    const bytes = 4096;
    const code = try arena.print("json.encode(string.rep(\"x\", {d})); error(\"later failure\")", .{
        bytes,
    });
    const large = try wire_details(arena, code);
    try testing.expect(large.native_scratch_capacity >= bytes + 2);
    try testing.expect(large.native_scratch_capacity > small.native_scratch_capacity);
    try testing.expect(large.native_scratch_capacity > baseline.native_scratch_capacity);
}

test "session catalog: a job argument allocation failure leaves no admitted calls" {
    const gpa = testing.allocator;
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var failing: testing.FailingAllocator = .init(gpa, .{});
    var clock: FakeClock = .{ .wall = 1 };
    var harness: Harness = undefined;
    try harness.init(.{
        .gpa = failing.allocator(),
        .io = testing.io,
        .clock = clock.clock(),
        .guard = .{ .kind = .passthrough, .available = false },
        .profiles = &.{null},
        .root = root,
        .home = root,
        .env = &.{},
        .spill_dir = root,
        .bash = "",
    });
    defer harness.deinit();
    var view: HarnessView = try .init(gpa, harness.tool_catalog());
    defer view.deinit(gpa);
    var tool: AgentTool = .{ .gpa = gpa, .io = testing.io, .catalog = view.catalog() };
    defer tool.deinit();
    const stop: std.atomic.Value(bool) = .init(false);
    // Only the catalog allocator fails: setup and the receiver's refusal still have memory.
    failing.fail_index = failing.alloc_index;
    const refused = tool.tools().run(arena, .{
        .name = "codemode",
        .id = "script",
        .args_json = "{\"code\":\"return tools.read{path='example'}\"}",
    }, &stop);
    try testing.expect(failing.has_induced_failure);
    try testing.expect(refused.is_error);
    try testing.expectEqualStrings(AgentTool.OUT_OF_MEMORY, refused.text);
    for (&harness.calls) |*call| try testing.expect(!call.used);
}

// no reference test: git grep -n "project's tests runner" a0301b53d -- 'src/*_test.odin'
// gives only shell_hint_test.odin:38 (a direct run, no tests{} call before it).
// fixture: the runner words follow src/harness/bash_known.odin:113-121 (equal second word).
test "session catalog: tests do not consume the runner hint for direct bash" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const checks: checks_config.Config = .{ .runners = &.{.{
        .id = "tests",
        .run = &.{ "echo", "1..0" },
        .format = "tap",
    }} };
    var clock: FakeClock = .{ .wall = 1 };
    var harness: Harness = undefined;
    try harness.init(.{
        .gpa = gpa,
        .io = io,
        .clock = clock.clock(),
        .guard = .{ .kind = .passthrough, .available = false },
        .profiles = &.{null},
        .root = root,
        .home = root,
        .env = &.{"PATH=/usr/bin:/bin"},
        .spill_dir = root,
        .bash = "/bin/bash",
    });
    defer harness.deinit();
    harness.checks = checks;
    var view: HarnessView = try .init(gpa, harness.tool_catalog());
    defer view.deinit(gpa);
    // The host tool test_run over the view, as the session catalog layers it.
    var tool: AgentTool = .{
        .gpa = gpa,
        .io = io,
        .catalog = view.catalog(),
        .checks = checks,
        .log_dir = root,
    };
    defer tool.deinit();
    var test_run: TestRunCatalog = try .init(gpa, view.catalog(), &tool);
    defer test_run.deinit();
    const stop: std.atomic.Value(bool) = .init(false);
    const options: codemode_module.Options = .{ .stop = &stop, .checks = checks };
    const hint = "hint: this is the project's tests runner: tests{}";
    const ran = try codemode_module.run(gpa, arena, test_run.catalog(), "text(tests{})", options);
    try testing.expect(!ran.failed);
    try testing.expect(std.mem.find(u8, ran.text, "ok 0 tests") != null);
    try testing.expect(std.mem.find(u8, ran.text, hint) == null);

    const direct = "text(tools.bash{command=\"echo 1..0\"})";
    const first = try codemode_module.run(gpa, arena, view.catalog(), direct, options);
    try testing.expect(!first.failed);
    try testing.expect(std.mem.find(u8, first.text, hint) != null);
    const next = try codemode_module.run(gpa, arena, view.catalog(), direct, options);
    try testing.expect(!next.failed);
    try testing.expect(std.mem.find(u8, next.text, hint) == null);
}

test "session catalog: a refused tools.bash shows the sandbox hint in codemode" {
    // skip: macOS-only test.
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    const seatbelt = guard_module.detect(gpa, io, .seatbelt);
    // skip: macOS Seatbelt sandbox-exec unavailable in this environment.
    if (!seatbelt.available) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "root");
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const root = try std.fs.path.join(arena, &.{ base, "root" });
    const profile = try Profile.build(arena, io, .{ .write = &.{root}, .net = .{ .mode = .off } });
    var clock: FakeClock = .{ .wall = 1 };
    var harness: Harness = undefined;
    try harness.init(.{
        .gpa = gpa,
        .io = io,
        .clock = clock.clock(),
        .guard = seatbelt,
        .profiles = try arena.dupe(?Profile, &.{profile}),
        .root = root,
        .home = root,
        .env = &.{"PATH=/usr/bin:/bin"},
        .spill_dir = root,
        .bash = "/bin/bash",
    });
    defer harness.deinit();
    var view: HarnessView = try .init(gpa, harness.tool_catalog());
    defer view.deinit(gpa);
    const stop: std.atomic.Value(bool) = .init(false);
    // The gate sees the ended call with the hint: the audit row of a script's call.
    const Seen = struct {
        refused: u32 = 0,
        fn check(
            _: *anyopaque,
            _: Allocator,
            _: []const u8,
            _: []const u8,
            _: u32,
        ) Allocator.Error!codemode_module.GateCheck {
            return .{};
        }
        fn ended(context: *anyopaque, name: []const u8, _: []const u8, text: []const u8) void {
            const seen: *@This() = @ptrCast(@alignCast(context));
            if (std.mem.eql(u8, name, "bash") and std.mem.find(u8, text, guard_module.HINT) != null)
                seen.refused += 1;
        }
    };
    var seen: Seen = .{};
    const code = "local ok, e = pcall(tools.bash, {command=\"touch ../out.txt\"}) text(e)";
    const ran = try codemode_module.run(gpa, arena, view.catalog(), code, .{
        .stop = &stop,
        .gate = .{ .context = &seen, .check = Seen.check, .ended = Seen.ended },
    });
    try testing.expect(std.mem.find(u8, ran.text, guard_module.HINT) != null);
    try testing.expect(std.mem.find(u8, ran.text, "out.txt: it is outside the writable trees (") !=
        null);
    try testing.expectEqual(1, seen.refused);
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
    const head = "tools.edit(args:{edits?:({";
    const tail = "path:string}, options?:{structured?:boolean}) -> string (default) | " ++
        "{text:string, metadata?:{outcome?:string, count?:integer, task_id?:string|integer, " ++
        "mail_id?:string|integer, reply_to?:string|integer, plan?:integer}} (structured=true); " ++
        "errors raise.";
    const near = "near?:integer (line of the wanted match when oldText repeats), ";
    const cases = [_]struct { value: []const u8, want: []const u8 }{
        .{
            .value = "none",
            .want = head ++ "newText:string, oldText:string})[], newText?:string, " ++
                "oldText?:string, " ++ tail,
        },
        .{
            .value = "near",
            .want = head ++ "near?:integer, newText:string, oldText:string})[], " ++ near ++
                "newText?:string, oldText?:string, " ++ tail,
        },
    };
    const stop: std.atomic.Value(bool) = .init(false);
    for (cases) |case| {
        var context: u8 = 0;
        var view: HarnessView = try .init(gpa, .{
            .context = &context,
            .vtable = &.{ .list = Native.list, .start = Native.start, .wait = Native.wait },
        });
        defer view.deinit(gpa);
        view.set_outcome(outcome_pieces.pieces_of(case.value));
        const ran = try codemode_module.run(
            gpa,
            arena,
            view.catalog(),
            "text(signature(\"edit\"))",
            .{ .stop = &stop },
        );
        try testing.expect(!ran.failed);
        // The form is the call alone: no description line follows it.
        try testing.expectEqualStrings(case.want, ran.text);
    }
}

/// The runner's side of a grant card in a test: it answers each posted card, "session" for
/// `allowed` (written to the shells' set first, as the runner's settings write does) and
/// "deny" for any other path, and keeps the titles.
const GrantAnswerer = struct {
    card: *ask_card.Card,
    set: *@import("../platform/secrets.zig").Set,
    allowed: []const u8,
    done: std.atomic.Value(bool) = .init(false),
    titles: [4][]const u8 = @splat(""),
    count: u32 = 0,
    arena: std.heap.ArenaAllocator,

    fn run(answerer: *GrantAnswerer) void {
        while (!answerer.done.load(.acquire)) {
            const posted = answerer.card.take_posted_card(answerer.arena.allocator()) catch
                return orelse {
                testing.io.sleep(.fromMilliseconds(1), .awake) catch return;
                continue;
            };
            if (answerer.count < answerer.titles.len) {
                answerer.titles[answerer.count] = posted.text;
            }
            answerer.count += 1;
            const allow = std.mem.eql(u8, posted.grant, answerer.allowed);
            if (allow) answerer.set.set_allow(&.{answerer.allowed}) catch return;
            answerer.card.resolve(if (allow) "session" else "deny") catch return;
        }
    }
};

const GrantMode = enum { native, codemode };

/// A sandbox that hides two files; the user allows the first and denies the second. Each
/// bash command runs as `mode` runs it.
fn grant_case(mode: GrantMode) !void {
    // skip: macOS-only test.
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    const seatbelt = guard_module.detect(gpa, io, .seatbelt);
    // skip: macOS Seatbelt sandbox-exec unavailable in this environment.
    if (!seatbelt.available) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "root");
    try tmp.dir.writeFile(io, .{ .sub_path = "allowed.txt", .data = "s3cret" });
    try tmp.dir.writeFile(io, .{ .sub_path = "denied.txt", .data = "t0ken" });
    const base = try platform_paths.real_path(
        arena,
        io,
        try tmp.dir.realPathFileAlloc(io, ".", arena),
    );
    const root = try std.fs.path.join(arena, &.{ base, "root" });
    const allowed = try std.fs.path.join(arena, &.{ base, "allowed.txt" });
    const denied = try std.fs.path.join(arena, &.{ base, "denied.txt" });
    const profile = try Profile.build(arena, io, .{
        .write = &.{root},
        .hide = &.{ .{ .path = allowed, .tree = false }, .{ .path = denied, .tree = false } },
        .net = .{ .mode = .off },
    });
    var system: SystemClock = .init(io);
    var set: @import("../platform/secrets.zig").Set = .init(gpa, io, root, &.{root});
    defer set.deinit();
    var harness: Harness = undefined;
    try harness.init(.{
        .gpa = gpa,
        .io = io,
        .clock = system.clock(),
        .secret_set = &set,
        .guard = seatbelt,
        .profiles = try arena.dupe(?Profile, &.{profile}),
        .root = root,
        .home = root,
        .env = &.{"PATH=/usr/bin:/bin"},
        .spill_dir = root,
        .bash = "/bin/bash",
    });
    defer harness.deinit();
    var card: ask_card.Card = .init(gpa, io);
    defer card.deinit();
    var grant: ask_card.GrantCard = .{
        .gpa = gpa,
        .io = io,
        .card = &card,
    };
    defer grant.deinit();
    harness.sandbox_lines = .{ .grant = grant.hook(), .ask_user = true };
    var answerer: GrantAnswerer = .{
        .card = &card,
        .set = &set,
        .allowed = allowed,
        .arena = .init(gpa),
    };
    defer answerer.arena.deinit();
    const thread = try std.Thread.spawn(.{}, GrantAnswerer.run, .{&answerer});
    defer thread.join();
    defer answerer.done.store(true, .release);
    var view: HarnessView = try .init(gpa, harness.tool_catalog());
    defer view.deinit(gpa);
    const Bash = struct {
        mode: GrantMode,
        harness: *Harness,
        view: *HarnessView,
        stop: std.atomic.Value(bool) = .init(false),
        fn run(bash: *@This(), scratch: Allocator, path: []const u8) ![]const u8 {
            const command = try scratch.print("cat {s}", .{path});
            switch (bash.mode) {
                .native => {
                    const tools = harness_tools.of(bash.harness);
                    const args = try scratch.print("{{\"command\":\"{s}\"}}", .{command});
                    const result = tools.run(
                        scratch,
                        .{ .id = "1", .name = "bash", .args_json = args },
                        &bash.stop,
                    );
                    return result.text;
                },
                .codemode => {
                    const code = try scratch.print(
                        "local ok, e = pcall(tools.bash, {{command=\"{s}\"}}) text(e)",
                        .{command},
                    );
                    const ran = try codemode_module.run(
                        testing.allocator,
                        scratch,
                        bash.view.catalog(),
                        code,
                        .{ .stop = &bash.stop },
                    );
                    return ran.text;
                },
            }
        }
    };
    var bash: Bash = .{ .mode = mode, .harness = &harness, .view = &view };

    // Allowed: the card names the path and the command; the next command reads the file.
    const first = try bash.run(arena, allowed);
    try testing.expect(std.mem.find(u8, first, guard_module.HINT) != null);
    try testing.expect(std.mem.find(u8, first, try arena.print("ymir: the user allowed {s}; " ++
        "the next bash command can read it: run the command again.\n", .{allowed})) != null);
    try testing.expectEqual(@as(u32, 1), answerer.count);
    try testing.expectEqualStrings(try arena.print("Allow access to a hidden path?\n\n{s}\n\n" ++
        "bash: cat {s}\n\nThe sandbox hides it: only its owner can read it.", .{
        allowed,
        allowed,
    }), answerer.titles[0]);
    const again = try bash.run(arena, allowed);
    try testing.expect(std.mem.find(u8, again, "s3cret") != null);
    try testing.expect(std.mem.find(u8, again, guard_module.HINT) == null);

    // The revoke (the session row removed): the next shell hides the file again, and the
    // refused command asks again.
    try set.set_allow(&.{});
    const revoked = try bash.run(arena, allowed);
    try testing.expect(std.mem.find(u8, revoked, "s3cret") == null);
    try testing.expect(std.mem.find(u8, revoked, guard_module.HINT) != null);
    try testing.expectEqual(@as(u32, 2), answerer.count);

    // Denied: the file stays hidden, and the deny holds for the session with no second card.
    const refused = try bash.run(arena, denied);
    try testing.expect(std.mem.find(u8, refused, "t0ken") == null);
    try testing.expect(std.mem.find(u8, refused, try arena.print("ymir: {s} is hidden by the " ++
        "sandbox (only its owner can read it); the user denied access to it.\n", .{denied})) !=
        null);
    try testing.expectEqual(@as(u32, 3), answerer.count);
    const later = try bash.run(arena, denied);
    try testing.expect(std.mem.find(u8, later, "t0ken") == null);
    try testing.expect(std.mem.find(u8, later, try arena.print("ymir: {s} is hidden by the " ++
        "sandbox (only its owner can read it); the user denied access to it earlier in this " ++
        "session.\n", .{denied})) != null);
    try testing.expectEqual(@as(u32, 3), answerer.count);
}

test "session catalog: a hidden path's grant card in native bash: allow, then deny" {
    try grant_case(.native);
}

test "session catalog: a hidden path's grant card in codemode tools.bash: allow, then deny" {
    try grant_case(.codemode);
}

/// A project whose tests runner reads a.txt's first line at its start, notes each run in
/// runs.log (ignored by git, so the tree's print does not see it), then passes only when that
/// line was "good" (speculative tests{}, SpecTests.zig).
extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
const test_mkfifo = mkfifo;

fn wait_pid_exit(pid: std.c.pid_t) !void {
    if (pid <= 0) return;
    if (std.c.kill(pid, @fromBackingInt(@intCast(0))) != 0) return;
    const Loop = @import("../loop/loop.zig");
    var sys_clock: SystemClock = .init(testing.io);
    var loop = try Loop.init(testing.allocator, testing.io, sys_clock.clock(), .{});
    defer loop.deinit();
    const watch = (try loop.watch_process(pid, 1)) orelse return;
    defer loop.unwatch_process(watch) catch |err|
        std.log.warn("spec test: unwatch_process failed: {t}", .{err});
    var events: [4]Loop.Event = undefined;
    const got = try loop.wait(&events, 10 * std.time.ns_per_s);
    if (got.len == 0) return error.Timeout;
}

const SpecProject = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    root: []const u8,
    clock: FakeClock,
    harness: Harness,
    view: HarnessView,
    tool: AgentTool,
    /// The host tool test_run over the view, as the session catalog layers it.
    test_run: TestRunCatalog,
    env: std.process.Environ.Map,
    stop: std.atomic.Value(bool),
    events: std.atomic.Value(u32),
    /// The policy mode the tool's probe gives.
    mode: @import("../policy/layers.zig").Mode,
    run_fifo: if (builtin.os.tag == .windows) void else std.c.fd_t =
        if (builtin.os.tag == .windows) {} else -1,

    const RUNNER = "v=$(head -1 a.txt); echo run >> runs.log; " ++
        "if [ -p run_started ]; then echo x > run_started; fi; " ++
        "echo \"state $v\"; [ \"$v\" = good ]\n";
    const CHECKS = "{\"runners\":[{\"id\":\"tests\",\"run\":[\"sh\",\"run.sh\",\"{args}\"]," ++
        "\"format\":\"lines\"}]}";
    const TESTS = "local r = tests{packages={\"p\"}}; return string.format(" ++
        "\"ok=%s exit=%s failed=%s passed=%s\", tostring(r.ok), tostring(r.exit_code), " ++
        "tostring(r.failed), tostring(r.passed))";
    const EDIT = "tools.edit{path=\"a.txt\", oldText=\"x 1\", newText=\"x 2\"}; return \"edited\"";
    /// The waits for runs.log notifications.
    const WAITS_MAX = 64;

    fn init(project: *SpecProject, off: bool) !void {
        const gpa = testing.allocator;
        const io = testing.io;
        project.tmp = testing.tmpDir(.{});
        project.arena_state = .init(gpa);
        const arena = project.arena_state.allocator();
        project.root = try project.tmp.dir.realPathFileAlloc(io, ".", arena);
        try project.tmp.dir.createDirPath(io, ".ymir");
        if (comptime builtin.os.tag != .windows) {
            const fifo_path = try arena.printSentinel("{s}/run_started", .{project.root}, 0);
            try testing.expectEqual(@as(c_int, 0), test_mkfifo(fifo_path, 0o600));
            const fd = std.c.open(fifo_path, .{
                .ACCMODE = .RDWR,
                .NONBLOCK = true,
                .CLOEXEC = true,
            });
            if (fd < 0) return error.FifoOpenFailed;
            project.run_fifo = fd;
        }
        const fixtures = [_][2][]const u8{
            .{ ".ymir/checks.json", CHECKS },
            .{ "run.sh", RUNNER },
            .{ "a.txt", "good\nx 1\n" },
            .{ ".gitignore", "runs.log\nrun_started\n.ymir/\nspill/\n" },
        };
        for (fixtures) |file| {
            try project.tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
        }
        project.clock = .{ .wall = 1 };
        try project.harness.init(.{
            .gpa = gpa,
            .io = io,
            .clock = project.clock.clock(),
            .guard = .{ .kind = .passthrough, .available = false },
            .profiles = &.{null},
            .root = project.root,
            .home = project.root,
            .env = &.{"PATH=/usr/bin:/bin"},
            .spill_dir = try std.fs.path.join(arena, &.{ project.root, "spill" }),
            .bash = "/bin/bash",
        });
        project.stop = .init(false);
        project.events = .init(0);
        const init_git = project.harness.run(
            arena,
            .bash,
            "{\"command\":\"git init -q\"}",
            true,
            &project.stop,
            .script,
        );
        try testing.expect(!init_git.failed);
        const checks_path = try std.fs.path.join(arena, &.{ project.root, ".ymir/checks.json" });
        const checks_files = try arena.dupe([]const u8, &.{checks_path});
        project.harness.checks = .{ .io = io, .files = checks_files };
        project.view = try .init(gpa, project.harness.tool_catalog());
        project.env = .init(gpa);
        if (off) try project.env.put(SpecTests.ENV_NAME, "0");
        project.tool = .{
            .gpa = gpa,
            .io = io,
            .catalog = project.view.catalog(),
            .checks = project.harness.checks,
            .log_dir = try std.fs.path.join(arena, &.{ project.root, "spill" }),
            .env = project.env,
            .workspace = .{ .io = io, .root = project.root },
            .probe = .{ .context = project, .layered = no_layer, .mode = mode_of },
        };
        project.test_run = try .init(gpa, project.view.catalog(), &project.tool);
        project.tool.catalog = project.test_run.catalog();
        project.mode = .auto;
    }

    fn no_layer(_: *anyopaque) bool {
        return false;
    }

    fn mode_of(context: *anyopaque) @import("../policy/layers.zig").Mode {
        const project: *SpecProject = @ptrCast(@alignCast(context));
        return project.mode;
    }

    fn deinit(project: *SpecProject) void {
        if (comptime builtin.os.tag != .windows) {
            if (project.run_fifo >= 0) _ = std.c.close(project.run_fifo);
            project.run_fifo = -1;
        }
        project.tool.deinit();
        project.test_run.deinit();
        project.view.deinit(testing.allocator);
        project.harness.deinit();
        project.env.deinit();
        project.arena_state.deinit();
        project.tmp.cleanup();
    }

    fn count(context: *anyopaque) *std.atomic.Value(u32) {
        const project: *SpecProject = @ptrCast(@alignCast(context));
        return &project.events;
    }

    fn started(context: *anyopaque, _: u32, _: []const u8, _: []const u8) void {
        _ = count(context).fetchAdd(1, .monotonic);
    }

    fn ended(
        context: *anyopaque,
        _: u32,
        _: []const u8,
        _: []const u8,
        _: []const u8,
        _: bool,
    ) void {
        _ = count(context).fetchAdd(1, .monotonic);
    }

    /// The script's result text; a failed script fails the test.
    fn run(project: *SpecProject, code: []const u8) ![]const u8 {
        const arena = project.arena_state.allocator();
        const args = try std.json.Stringify.valueAlloc(arena, .{ .code = code }, .{});
        const result = project.tool.tools().run(arena, .{
            .id = "spec",
            .name = AgentTool.NAME,
            .args_json = args,
            .observer = .{ .context = project, .started = started, .ended = ended },
        }, &project.stop);
        if (result.is_error) std.debug.print("{s}\n", .{result.text});
        try testing.expect(!result.is_error);
        return result.text;
    }

    fn runs(project: *SpecProject) !usize {
        const arena = project.arena_state.allocator();
        const data = project.tmp.dir.readFileAlloc(
            testing.io,
            "runs.log",
            arena,
            .limited(1 << 16),
        ) catch |err| switch (err) {
            error.FileNotFound => return 0,
            else => |other| return other,
        };
        return std.mem.count(u8, data, "run\n");
    }

    /// Waits up to 10 s for runs.log to note `n` runs.
    fn wait_runs(project: *SpecProject, n: usize) !bool {
        for (0..WAITS_MAX) |_| {
            if (try project.runs() >= n) return true;
            if (comptime builtin.os.tag != .windows) {
                var pfd = [1]std.c.pollfd{.{
                    .fd = project.run_fifo,
                    .events = std.c.POLL.IN,
                    .revents = 0,
                }};
                if (std.c.poll(&pfd, 1, 10_000) <= 0) return false;
                var drain: [64]u8 = undefined;
                _ = std.c.read(project.run_fifo, &drain, drain.len);
            } else {
                try testing.io.sleep(.fromMilliseconds(20), .awake);
            }
        }
        return try project.runs() >= n;
    }

    /// The first line of a result: the script's value, before the trace.
    fn value(text: []const u8) []const u8 {
        return text[0 .. std.mem.findScalar(u8, text, '\n') orelse text.len];
    }
};

/// A real harness and a small runner with deterministic test output.
fn reuse_project(project: *SpecProject) !void {
    try project.init(true);
    errdefer project.deinit();
    project.tool.test_harness = &project.harness;
    project.harness.test_reuse.configure(testing.io, .on);
    const dir = project.tmp.dir;
    const io = testing.io;
    const checks = "{\"runners\":[{\"id\":\"tests\",\"run\":[\"sh\",\"run.sh\",\"{args}\"]," ++
        "\"env\":{\"ONLY\":\"{names}\"},\"format\":\"gotest\"}]}";
    try dir.writeFile(io, .{ .sub_path = ".ymir/checks.json", .data = checks });
    const runner = "echo run >> runs.log\n[ \"$(head -1 a.txt)\" = good ] || exit 1\n" ++
        "case ${ONLY:-} in\n" ++
        "  '') printf '%b\\n' '--- PASS: TestX (0s)' '--- PASS: TestY (0s)' 'ok\\ta\\t0s';;\n" ++
        "  *) printf '%s\\n' \"--- PASS: $ONLY (0s)\";;\nesac\n";
    try dir.writeFile(io, .{ .sub_path = "run.sh", .data = runner });
}

const ReuseFixture = struct {
    tool: []const u8,
    command: []const u8,
    format: []const u8 = "lines",
    pass_output: []const u8,
    fail_output: []const u8,
    passed: u32,
    files: []const [2][]const u8,
};

fn verify_fixture_reuse(fixture: ReuseFixture) !void {
    var project: SpecProject = undefined;
    try project.init(false);
    defer project.deinit();
    const arena = project.arena_state.allocator();
    const dir = project.tmp.dir;
    const io = testing.io;
    project.tool.test_harness = &project.harness;
    project.harness.test_reuse.configure(io, .on);
    const path = try testing.environ.getAlloc(arena, "PATH");
    const checks = try std.json.Stringify.valueAlloc(arena, .{
        .runners = .{.{ .id = "tests", .run = .{ "sh", "run.sh" }, .format = fixture.format }},
    }, .{});
    try dir.writeFile(io, .{ .sub_path = ".ymir/checks.json", .data = checks });
    try dir.writeFile(io, .{
        .sub_path = ".gitignore",
        .data = "runs.log\nrun_started\n.ymir/\nspill/\n.fixture-cache/\n.zig-cache/\n",
    });
    for (fixture.files) |file| {
        try dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
    }
    const shell_path = try checks_config.shell_quote(arena, path);
    const pass_output = try checks_config.shell_quote(arena, fixture.pass_output);
    const fail_output = try checks_config.shell_quote(arena, fixture.fail_output);
    const runner = try arena.print(
        "export PATH={s}\necho run >> runs.log\n" ++
            "if [ -p run_started ]; then echo x > run_started; fi\n" ++
            "if {s} --version >/dev/null 2>&1 || {s} version >/dev/null 2>&1; then\n" ++
            "  exec {s}\nfi\n" ++
            "if [ \"$(head -1 a.txt)\" = good ]; then printf '%b\\n' {s}; exit 0; fi\n" ++
            "printf '%b\\n' {s}; exit 1\n",
        .{ shell_path, fixture.tool, fixture.tool, fixture.command, pass_output, fail_output },
    );
    try dir.writeFile(io, .{ .sub_path = "run.sh", .data = runner });

    const first = try project.run("local r = tests{}; assert(r.ok and r.cached == 0, r.text); " ++
        "return tostring(r.passed)");
    _ = try project.run(REUSE_FIXTURE_HIT);
    try testing.expectEqual(1, try project.runs());
    try testing.expectEqualStrings(
        try arena.print("{d}", .{fixture.passed}),
        SpecProject.value(first),
    );

    try dir.writeFile(io, .{ .sub_path = "a.txt", .data = "good\nx 3\n" });
    _ = try project.run("local r = tests{}; assert(r.ok and r.cached == 0, r.text)");
    try testing.expectEqual(2, try project.runs());
    try dir.writeFile(io, .{ .sub_path = "a.txt", .data = "bad\nx 1\n" });
    _ = try project.run("for i = 1, 2 do local r = tests{}; " ++
        "assert(not r.ok and r.cached == 0 and r.exit_code ~= 0, r.text) end");
    try testing.expectEqual(4, try project.runs());

    _ = try project.run("tools.edit{path='a.txt', oldText='bad', newText='good'}");
    project.tool.spec.join(io);
    try testing.expect(project.tool.spec.running());
    try testing.expect(try project.wait_runs(5));
    _ = try project.run("local r = tests{}; assert(r.ok and r.cached == 0, r.text)");
    try testing.expect(!project.tool.spec.running());
    try testing.expectEqual(5, try project.runs());
    _ = try project.run(REUSE_FIXTURE_HIT);
    try testing.expectEqual(5, try project.runs());
}

const REUSE_FIXTURE_HIT = "local r = tests{}; assert(r.ok and r.cached == 1, r.text); " ++
    "assert(string.find(r.text, 'no file changed since.', 1, true), r.text)";

// no reference test: approved difference, lesson 100
test "test result reuse: Go project" {
    try verify_fixture_reuse(.{
        .tool = "go",
        .command = "env GOENV=off GOTOOLCHAIN=local GOWORK=off GOPROXY=off " ++
            "GOCACHE=\"$PWD/.fixture-cache/go\" go test -count=1 -v ./...",
        .format = "gotest",
        .pass_output = "--- PASS: TestFixture (0s)\nok\tfixture\t0s",
        .fail_output = "--- FAIL: TestFixture (0s)\nFAIL\tfixture\t0s",
        .passed = 1,
        .files = &.{
            .{ "go.mod", "module fixture\n\ngo 1.20\n" },
            .{
                "fixture_test.go",
                \\package fixture
                \\import ("os"; "testing")
                \\func TestFixture(t *testing.T) {
                \\    data, err := os.ReadFile("a.txt")
                \\    if err != nil || data[0] != 'g' { t.Fatal("fixture failed") }
                \\}
            },
        },
    });
}

// no reference test: approved difference, lesson 100
test "test result reuse: Zig project" {
    try verify_fixture_reuse(.{
        .tool = "zig",
        .command = "env ZIG_GLOBAL_CACHE_DIR=\"$PWD/.fixture-cache/zig\" " ++
            "zig build test -j1 --cache-dir .zig-cache --summary all",
        .pass_output = "Build Summary: 3/3 steps succeeded; 1/1 tests passed",
        .fail_output = "Build Summary: 1/3 steps succeeded (1 failed); 0/1 tests passed (1 failed)",
        .passed = 1,
        .files = &.{
            .{
                "build.zig",
                \\const std = @import("std");
                \\pub fn build(b: *std.Build) void {
                \\    const suite = b.addTest(.{ .root_module = b.createModule(.{
                \\        .root_source_file = b.path("fixture.zig"), .target = b.graph.host,
                \\    }), .use_llvm = true });
                \\    b.step("test", "Run tests").dependOn(&b.addRunArtifact(suite).step);
                \\}
            },
            .{
                "fixture.zig",
                \\test "fixture" {
                \\    try @import("std").testing.expectEqual('g', @embedFile("a.txt")[0]);
                \\}
            },
        },
    });
}

// no reference test: approved difference, lesson 100
test "test result reuse: Python project" {
    try verify_fixture_reuse(.{
        .tool = "python3",
        .command = "python3 -B -m unittest -v",
        .pass_output = "test_fixture ... ok\nRan 1 test in 0.000s\n\nOK",
        .fail_output = "test_fixture ... FAIL\nRan 1 test in 0.000s\n\nFAILED (failures=1)",
        .passed = 0,
        .files = &.{.{
            "test_fixture.py",
            \\import unittest
            \\from pathlib import Path
            \\class Fixture(unittest.TestCase):
            \\    def test_fixture(self):
            \\        self.assertTrue(Path("a.txt").read_text().startswith("good"))
        }},
    });
}

const REUSE_PASS = "local r = tests{packages={'a'}}; assert(r.ok); " ++
    "return table.concat({r.passed, r.ran, r.failed, #r.failures, #r.leaks}, ',')";
const REUSE_WIDE = "assert(tests{packages={'a','b'}}.ok)";
const REUSE_NOTE = "Result of the run at line ";

// no reference test: approved difference, lesson 100
test "test result reuse: identical helper request does not spawn" {
    var project: SpecProject = undefined;
    try reuse_project(&project);
    defer project.deinit();
    const result = try project.run(
        "local a = tests{packages={'a'}}\n" ++
            "local b = tests{packages={'a'}}\n" ++
            "assert(a.ok and b.ok and b.cached > 0)\n" ++
            "assert(a.passed == b.passed and a.ran == b.ran and a.failed == b.failed)\n" ++
            "assert(#a.failures == #b.failures and #a.leaks == #b.leaks)\n" ++
            "text(b.text)",
    );
    try testing.expectEqual(1, try project.runs());
    try testing.expect(std.mem.find(u8, result, REUSE_NOTE ++ "1 of call ") != null);
    try testing.expectEqualStrings("2,2,0,0,0", SpecProject.value(try project.run(REUSE_PASS)));
    try testing.expectEqual(1, try project.runs());
}

// no reference test: approved difference, lesson 100
test "test result reuse: an edit invalidates a pass" {
    var project: SpecProject = undefined;
    try reuse_project(&project);
    defer project.deinit();
    _ = try project.run(REUSE_PASS);
    _ = try project.run(SpecProject.EDIT);
    _ = try project.run(REUSE_PASS);
    try testing.expectEqual(2, try project.runs());
}

// no reference test: approved difference, lesson 100
test "test result reuse: a bash write invalidates a pass" {
    var project: SpecProject = undefined;
    try reuse_project(&project);
    defer project.deinit();
    _ = try project.run(REUSE_PASS);
    _ = try project.run("tools.bash{command='echo changed >> a.txt'}");
    _ = try project.run(REUSE_PASS);
    try testing.expectEqual(2, try project.runs());
}

// no reference test: approved difference, lesson 100
test "test result reuse: a failed run always runs again" {
    var project: SpecProject = undefined;
    try reuse_project(&project);
    defer project.deinit();
    try project.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "bad\n" });
    _ = try project.run("assert(not tests{}.ok); assert(not tests{}.ok)");
    try testing.expectEqual(2, try project.runs());
}

// no reference test: approved difference, lesson 100
test "test result reuse: a wider pass covers a listed test name" {
    var project: SpecProject = undefined;
    try reuse_project(&project);
    defer project.deinit();
    _ = try project.run(REUSE_WIDE);
    const result = try project.run("text(tests{packages={'a'}, names={'TestX'}}.text)");
    try testing.expectEqual(1, try project.runs());
    try testing.expect(std.mem.find(u8, result, REUSE_NOTE) != null);
}

// no reference test: approved difference, lesson 100
test "test result reuse: a wider pass does not cover an unlisted name" {
    var project: SpecProject = undefined;
    try reuse_project(&project);
    defer project.deinit();
    _ = try project.run(REUSE_WIDE);
    _ = try project.run("assert(tests{packages={'a'}, names={'TestZ'}}.ok)");
    try testing.expectEqual(2, try project.runs());
}

// no reference test: approved difference, lesson 100
test "test result reuse: the off setting always runs" {
    var project: SpecProject = undefined;
    try reuse_project(&project);
    defer project.deinit();
    const layers = @import("../settings/layers.zig");
    var stack: layers.Stack = .initFill(.{});
    stack.set(.project, .{ .members = &.{.{ .key = "test_reuse", .value = "\"off\"" }} });
    project.harness.test_reuse.configure(
        testing.io,
        try layers.test_reuse(project.arena_state.allocator(), &stack),
    );
    _ = try project.run(REUSE_PASS);
    _ = try project.run(REUSE_PASS);
    try testing.expectEqual(2, try project.runs());
}

// no reference test: approved difference, lesson 100
test "test result reuse: an identical bash test command does not spawn" {
    var project: SpecProject = undefined;
    try reuse_project(&project);
    defer project.deinit();
    const source = "local b = tools.bash({command='sh run.sh a'},{structured=true}); " ++
        "assert(b.ok and b.exit == 0); text(b.text)";
    _ = try project.run(source);
    const result = try project.run(source);
    try testing.expectEqual(1, try project.runs());
    try testing.expect(std.mem.find(u8, result, REUSE_NOTE) != null);
}

// no reference test: approved difference, lesson 100
test "test result reuse: runner cache and harness hit count each package once" {
    var project: SpecProject = undefined;
    try reuse_project(&project);
    defer project.deinit();
    const dir = project.tmp.dir;
    const config = "{\"runners\":[{\"id\":\"tests\",\"run\":[\"sh\",\"run.sh\",\"{args}\"]," ++
        "\"format\":\"odin\"}]}";
    try dir.writeFile(testing.io, .{ .sub_path = ".ymir/checks.json", .data = config });
    const runner = "echo run >> runs.log\n" ++
        "printf '%s\\n' 'cached a' 'ok   b (1s) Finished 2 tests in 1ms.'\n";
    try dir.writeFile(testing.io, .{ .sub_path = "run.sh", .data = runner });
    const result = try project.run(
        "local a = tests{packages={'a','b'}}\n" ++
            "local b = tests{packages={'a','b'}}\n" ++
            "assert(a.ok and a.cached == 1 and a.ran == 2)\n" ++
            "assert(b.ok and b.cached == 2 and b.ran == a.ran and b.passed == a.passed)\n" ++
            "text(b.text)",
    );
    try testing.expectEqual(1, try project.runs());
    const note = "2 cached (passed before with these same files; not run again)";
    try testing.expect(std.mem.find(u8, result, note) != null);
    try testing.expect(std.mem.find(u8, result, "1 cached (") == null);
}

// no reference test: approved difference, lesson 100
test "test result reuse: same-size edits and replacements with the old mtime miss" {
    var project: SpecProject = undefined;
    try reuse_project(&project);
    defer project.deinit();
    _ = try project.run(REUSE_PASS);
    const dir = project.tmp.dir;
    const io = testing.io;
    const initial = try dir.statFile(io, "a.txt", .{});
    try dir.writeFile(io, .{ .sub_path = "a.txt", .data = "good\nx 2\n" });
    try dir.setTimestamps(io, "a.txt", .{ .modify_timestamp = .{ .new = initial.mtime } });
    _ = try project.run(REUSE_PASS);
    const edited = try dir.statFile(io, "a.txt", .{});
    try testing.expectEqual(initial.inode, edited.inode);
    try testing.expectEqual(initial.size, edited.size);
    try testing.expectEqual(initial.mtime, edited.mtime);
    try dir.writeFile(io, .{ .sub_path = "replacement", .data = "good\nx 2\n" });
    try dir.rename("replacement", dir, "a.txt", io);
    try dir.setTimestamps(io, "a.txt", .{ .modify_timestamp = .{ .new = initial.mtime } });
    _ = try project.run(REUSE_PASS);
    try testing.expectEqual(3, try project.runs());
}

// no reference test: approved difference, lesson 100
test "test result reuse: counts without names cover exact requests only" {
    var project: SpecProject = undefined;
    try reuse_project(&project);
    defer project.deinit();
    try project.tmp.dir.writeFile(testing.io, .{
        .sub_path = "run.sh",
        .data = "echo run >> runs.log\nprintf 'ok\\ta\\t0s\\n'\n",
    });
    _ = try project.run(REUSE_WIDE);
    _ = try project.run(REUSE_WIDE);
    try testing.expectEqual(1, try project.runs());
    _ = try project.run("assert(tests{packages={'a'}, names={'TestX'}}.ok)");
    try testing.expectEqual(2, try project.runs());
}

// no reference test: approved difference, lesson 100
test "test result reuse: a passed bash command still needs permission" {
    var project: SpecProject = undefined;
    try reuse_project(&project);
    defer project.deinit();
    const code = "local b = tools.bash({command='sh run.sh a'},{structured=true}); " ++
        "text(b.text)";
    _ = try project.run(code);
    const Deny = struct {
        fn check(
            _: *anyopaque,
            _: Allocator,
            _: []const u8,
            _: []const u8,
            _: u32,
        ) Allocator.Error!codemode_module.GateCheck {
            return .{ .refused = "test fixture denied bash" };
        }
    };
    const result = try codemode_module.run(
        testing.allocator,
        project.arena_state.allocator(),
        project.test_run.catalog(),
        code,
        .{
            .stop = &project.stop,
            .parent_call_id = "denied",
            .gate = .{ .context = &project, .check = Deny.check },
        },
    );
    try testing.expect(std.mem.find(u8, result.text, "test fixture denied bash") != null);
    try testing.expect(std.mem.find(u8, result.text, REUSE_NOTE) == null);
    try testing.expectEqual(1, try project.runs());
}

test "spec tests: a script that edits starts the last tests{}; the same tests{} claims it" {
    var project: SpecProject = undefined;
    try project.init(false);
    defer project.deinit();
    const direct = SpecProject.value(try project.run(SpecProject.TESTS));
    try testing.expect(std.mem.find(u8, direct, "ok=true") != null);
    _ = try project.run(SpecProject.EDIT);
    project.tool.spec.join(testing.io);
    try testing.expect(project.tool.spec.running());
    const claimed = SpecProject.value(try project.run(SpecProject.TESTS));
    try testing.expectEqualStrings(direct, claimed);
    // The direct run and the claimed speculative one.
    try testing.expectEqual(2, try project.runs());
    try testing.expect(!project.tool.spec.running());
}

test "spec tests: the edit script's result does not wait for the start" {
    var project: SpecProject = undefined;
    try project.init(false);
    defer project.deinit();
    const direct = SpecProject.value(try project.run(SpecProject.TESTS));
    _ = try project.run(SpecProject.EDIT);
    // The start runs on its own thread after the result: its job comes at the join.
    try testing.expect(project.tool.spec.thread != null);
    project.tool.spec.join(testing.io);
    try testing.expect(project.tool.spec.running());
    try testing.expectEqualStrings(direct, SpecProject.value(try project.run(SpecProject.TESTS)));
    try testing.expectEqual(2, try project.runs());
}

test "spec tests: a write between the start and the claim discards the speculative run" {
    var project: SpecProject = undefined;
    try project.init(false);
    defer project.deinit();
    _ = try project.run(SpecProject.TESTS);
    _ = try project.run(SpecProject.EDIT);
    // The speculative run started: it read "good".
    try testing.expect(try project.wait_runs(2));
    try project.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "bad\nx 2\n" });
    const after = try project.run(SpecProject.TESTS);
    try testing.expect(std.mem.find(u8, after, "ok=false") != null);
    try testing.expectEqual(3, try project.runs());
}

test "spec tests: an unclaimed speculative run sends no event while it starts, runs and ends" {
    var project: SpecProject = undefined;
    try project.init(false);
    defer project.deinit();
    _ = try project.run(SpecProject.TESTS);
    const before = project.events.load(.monotonic);
    _ = try project.run(SpecProject.EDIT);
    project.tool.spec.join(testing.io);
    const edit_events = project.events.load(.monotonic) - before;
    try testing.expect(project.tool.spec.running());
    try testing.expect(try project.wait_runs(2));
    const arena = project.arena_state.allocator();
    const rc = try arena.print("{s}.rc", .{project.tool.spec.log});
    if (comptime builtin.os.tag != .windows) {
        try wait_pid_exit(project.tool.spec.pid);
        try std.Io.Dir.cwd().access(testing.io, rc, .{});
    } else {
        const ended = for (0..SpecProject.WAITS_MAX) |_| {
            if (std.Io.Dir.cwd().access(testing.io, rc, .{})) |_| break true else |_| {}
            try testing.io.sleep(.fromMilliseconds(20), .awake);
        } else false;
        try testing.expect(ended);
    }
    try testing.expectEqual(edit_events, project.events.load(.monotonic) - before);
    try testing.expect(edit_events > 0);
}

test "spec tests: a tests{} with other args discards the speculative run and runs its own" {
    var project: SpecProject = undefined;
    try project.init(false);
    defer project.deinit();
    _ = try project.run(SpecProject.TESTS);
    _ = try project.run(SpecProject.EDIT);
    try testing.expect(try project.wait_runs(2));
    _ = try project.run("local r = tests{packages={\"q\"}}; return tostring(r.ok)");
    try testing.expect(!project.tool.spec.running());
    try testing.expectEqual(3, try project.runs());
}

test "spec tests: a bash call discards the speculative run; the next tests{} sees its write" {
    var project: SpecProject = undefined;
    try project.init(false);
    defer project.deinit();
    _ = try project.run(SpecProject.TESTS);
    _ = try project.run(SpecProject.EDIT);
    try testing.expect(try project.wait_runs(2));
    _ = try project.run("tools.bash{command=\"printf 'bad\\\\nx 2\\\\n' > a.txt\"}; " ++
        "return \"wrote\"");
    try testing.expect(!project.tool.spec.running());
    const after = try project.run(SpecProject.TESTS);
    try testing.expect(std.mem.find(u8, after, "ok=false") != null);
    try testing.expectEqual(3, try project.runs());
}

test "spec tests: YMIR_SPEC_TESTS=0 starts nothing after a script that edits" {
    var project: SpecProject = undefined;
    try project.init(true);
    defer project.deinit();
    _ = try project.run(SpecProject.TESTS);
    _ = try project.run(SpecProject.EDIT);
    project.tool.spec.join(testing.io);
    try testing.expect(!project.tool.spec.running());
    try testing.expectEqual(1, try project.runs());
}

test "spec tests: the ask mode starts nothing and keeps no last tests{}" {
    var project: SpecProject = undefined;
    try project.init(false);
    defer project.deinit();
    project.mode = .ask;
    _ = try project.run(SpecProject.TESTS);
    _ = try project.run(SpecProject.EDIT);
    project.tool.spec.join(testing.io);
    try testing.expect(!project.tool.spec.running());
    // A tests{} in the ask mode is no prediction for a later mode either.
    project.mode = .full;
    _ = try project.run("tools.edit{path=\"a.txt\", oldText=\"x 2\", newText=\"x 3\"}; " ++
        "return \"edited\"");
    project.tool.spec.join(testing.io);
    try testing.expect(!project.tool.spec.running());
    try testing.expectEqual(1, try project.runs());
}

test "spec tests: a consultant starts nothing after a script that edits" {
    var project: SpecProject = undefined;
    try project.init(false);
    defer project.deinit();
    project.tool.consultant = true;
    _ = try project.run(SpecProject.TESTS);
    _ = try project.run(SpecProject.EDIT);
    project.tool.spec.join(testing.io);
    try testing.expect(!project.tool.spec.running());
    try testing.expectEqual(1, try project.runs());
}

test "spec tests: no tests runner in checks.json starts nothing" {
    var project: SpecProject = undefined;
    try project.init(false);
    defer project.deinit();
    _ = try project.run(SpecProject.TESTS);
    try project.tmp.dir.writeFile(testing.io, .{ .sub_path = ".ymir/checks.json", .data = "{}" });
    _ = try project.run(SpecProject.EDIT);
    project.tool.spec.join(testing.io);
    try testing.expect(!project.tool.spec.running());
    try testing.expectEqual(1, try project.runs());
}

// reference: src/agent_core/spec_tests_test.odin:157
test "spec tests: the log is 0600 in the spill folder; a new edit ends the run's group" {
    // skip: requires POSIX (not supported on Windows).
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    var project: SpecProject = undefined;
    try project.init(false);
    defer project.deinit();
    _ = try project.run(SpecProject.TESTS);
    // The next runs last 30 s: only the TERM to the group ends the first one in time.
    try project.tmp.dir.writeFile(testing.io, .{
        .sub_path = "run.sh",
        .data = "echo run >> runs.log; echo x > run_started; sleep 30\n",
    });
    _ = try project.run(SpecProject.EDIT);
    project.tool.spec.join(testing.io);
    try testing.expect(project.tool.spec.running());
    try testing.expect(try project.wait_runs(2));
    const first_pid = project.tool.spec.pid;
    const log = project.tool.spec.log;
    const spill = project.tool.log_dir;
    try testing.expectEqualStrings(spill, std.fs.path.dirname(log) orelse "");
    const stat = try std.Io.Dir.cwd().statFile(testing.io, log, .{});
    try testing.expectEqual(0o600, stat.permissions.toMode() & 0o777);
    _ = try project.run("tools.edit{path=\"a.txt\", oldText=\"x 2\", newText=\"x 3\"}; " ++
        "return \"edited\"");
    project.tool.spec.join(testing.io);
    try testing.expect(project.tool.spec.running());
    try testing.expect(project.tool.spec.pid != first_pid);
    // Signal 0 only checks that the group exists.
    const probe: std.posix.SIG = @fromBackingInt(@intCast(0));
    try testing.expectError(error.ProcessNotFound, std.posix.kill(-first_pid, probe));
}

test "spec tests: a direct bash call discards the speculative run; tests{} runs again" {
    var project: SpecProject = undefined;
    try project.init(false);
    defer project.deinit();
    var inner: mcp.tools.Set = .{
        .inner = Tools.none,
        .schemas = &.{},
        .entries = &.{},
        .refused = &.{},
    };
    var agent_tools: AgentTools = try .init(testing.allocator, &inner, &project.tool, null);
    defer agent_tools.deinit(testing.allocator);
    _ = try project.run(SpecProject.TESTS);
    _ = try project.run(SpecProject.EDIT);
    try testing.expect(try project.wait_runs(2));
    _ = agent_tools.tools().run(project.arena_state.allocator(), .{
        .id = "direct",
        .name = "bash",
        .args_json = "{\"command\":\"true\"}",
    }, &project.stop);
    try testing.expect(!project.tool.spec.running());
    _ = try project.run(SpecProject.TESTS);
    // The direct run, the discarded speculative run and the run after the bash call.
    try testing.expectEqual(3, try project.runs());
}

/// A stream run thread of the same session: its tests{} keeps the last command, and its bash
/// calls end the speculative run, while the agent thread's scripts start new ones.
const SpecRacer = struct {
    project: *SpecProject,
    command: []const u8,
    done: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),

    /// The racer's rounds: it stops at the agent thread's end or here.
    const ROUNDS_MAX = 100_000;

    fn main(racer: *SpecRacer) void {
        racer.loop() catch racer.failed.store(true, .monotonic);
    }

    fn loop(racer: *SpecRacer) !void {
        const project = racer.project;
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const link: SpecTests.Link = .{
            .on = true,
            .state = &project.tool.spec,
            .gpa = testing.allocator,
            .io = testing.io,
            .catalog = project.tool.catalog,
            .root = project.root,
        };
        for (0..ROUNDS_MAX) |_| {
            if (racer.done.load(.monotonic)) return;
            _ = arena_state.reset(.retain_capacity);
            try project.tool.spec.set_last(testing.allocator, testing.io, racer.command, 1);
            try SpecTests.discard(link, arena_state.allocator());
            std.Thread.yield() catch |err| std.log.debug("spec racer yield: {t}", .{err});
        }
    }
};

test "spec tests: a tests{} and a bash call on another thread race the start 200 times" {
    var project: SpecProject = undefined;
    try project.init(false);
    defer project.deinit();
    try project.tmp.dir.writeFile(testing.io, .{
        .sub_path = "run.sh",
        .data = "echo run >> runs.log\n",
    });
    const arena = project.arena_state.allocator();
    _ = try project.run(SpecProject.TESTS);
    var racer: SpecRacer = .{
        .project = &project,
        .command = try arena.dupe(u8, project.tool.spec.last),
    };
    const thread = try std.Thread.spawn(.{}, SpecRacer.main, .{&racer});
    const rounds = 200;
    for (0..rounds) |round| {
        const code = try arena.print("tools.edit{{path=\"a.txt\", oldText=\"x {d}\", " ++
            "newText=\"x {d}\"}}; return \"edited\"", .{ round + 1, round + 2 });
        _ = project.run(code) catch |err| {
            racer.done.store(true, .monotonic);
            thread.join();
            return err;
        };
    }
    racer.done.store(true, .monotonic);
    thread.join();
    project.tool.spec.join(testing.io);
    try testing.expect(!racer.failed.load(.monotonic));
}
const ReferenceProject = struct {
    memory: std.heap.ArenaAllocator,
    fixture: testing.TmpDir,
    clock: FakeClock = .{ .wall = 5 },
    harness: Harness,
    gate: PolicyGate,
    set: mcp.tools.Set,
    session: SessionCatalog,
    stop: std.atomic.Value(bool) = .init(false),

    const Mode = @import("../policy/layers.zig").Mode;

    fn init(project: *ReferenceProject, mode: Mode) !void {
        return project.init_at(mode, "");
    }

    fn init_at(project: *ReferenceProject, mode: Mode, subdir: []const u8) !void {
        const gpa = testing.allocator;
        const io = testing.io;
        project.memory = .init(gpa);
        errdefer project.memory.deinit();
        project.fixture = testing.tmpDir(.{});
        errdefer project.fixture.cleanup();
        const arena = project.memory.allocator();
        // Keep missing-file guesses inside this synthetic tree, not the build checkout.
        try project.fixture.dir.createDirPath(io, ".git");
        try project.fixture.dir.createDirPath(io, "home");
        const folder = try std.fs.path.join(arena, &.{ "repo", subdir });
        try project.fixture.dir.createDirPath(io, folder);
        const root = try project.fixture.dir.realPathFileAlloc(io, folder, arena);
        const home = try project.fixture.dir.realPathFileAlloc(io, "home", arena);
        const spill = try std.fs.path.join(arena, &.{ home, "spill" });
        const guard: guard_module.Guard = .{ .kind = .passthrough, .available = false };
        var policy = try Policy.load(gpa, &.{}, .{
            .workspace = root,
            .project = root,
            .home = home,
        });
        policy.mode = mode;
        project.clock = .{ .wall = 5 };
        project.gate = .init(gpa, io, policy, .main, project.clock.clock());
        errdefer project.gate.deinit();
        try project.harness.init(.{
            .gpa = gpa,
            .io = io,
            .clock = project.clock.clock(),
            .guard = guard,
            .profiles = &.{null},
            .root = root,
            .home = home,
            .env = try arena.dupe([]const u8, &.{
                "PATH=/opt/homebrew/bin:/usr/bin:/bin",
                try arena.print("HOME={s}", .{home}),
                "GIT_CONFIG_NOSYSTEM=1",
            }),
            .spill_dir = spill,
            .bash = "/bin/bash",
        });
        errdefer project.harness.deinit();
        project.set = try .build(arena, harness_tools.of(&project.harness), &.{});
        project.stop = .init(false);
    }

    const Setup = struct {
        outcome: outcome_pieces.Pieces = outcome_pieces.DEFAULT,
        path: []const u8 = "/opt/homebrew/bin:/usr/bin:/bin",
        session: []const u8 = "s_reference",
    };

    fn start(project: *ReferenceProject) !void {
        return project.start_with(.{}, null, null);
    }

    fn start_with_session(project: *ReferenceProject, session: []const u8) !void {
        return project.start_with(.{ .session = session }, null, null);
    }

    fn start_with_outcome(project: *ReferenceProject, outcome: outcome_pieces.Pieces) !void {
        return project.start_with(.{ .outcome = outcome }, null, null);
    }

    fn start_with(
        project: *ReferenceProject,
        setup: Setup,
        skills: ?*SkillSession,
        coordination: ?*Coordination,
    ) !void {
        const arena = project.memory.allocator();
        const root = project.harness.context.root;
        const home = try project.fixture.dir.realPathFileAlloc(testing.io, "home", arena);
        var config: checks_config.Config = .{};
        const checks_path = try std.fs.path.join(arena, &.{ root, ".ymir/checks.json" });
        if (Io.Dir.cwd().access(testing.io, checks_path, .{})) |_| {
            config = .{ .io = testing.io, .files = try arena.dupe([]const u8, &.{checks_path}) };
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        try project.session.start(.{
            .gpa = testing.allocator,
            .io = testing.io,
            .clock = project.clock.clock(),
            .harness = &project.harness,
            .mcp_set = &project.set,
            .gate = project.gate.agent_gate(),
            .root = root,
            .grammar_root = try std.fs.path.join(arena, &.{ home, "grammars" }),
            .env = try arena.dupe([]const u8, &.{
                try arena.print("PATH={s}", .{setup.path}),
                try arena.print("HOME={s}", .{home}),
                try arena.print("GIT_CEILING_DIRECTORIES={s}", .{std.fs.path.dirname(root).?}),
            }),
            .path_env = setup.path,
            .guard = .{ .kind = .passthrough, .available = false },
            .session = setup.session,
            .coordination = coordination,
            .policy = &project.gate,
            .checks = config,
            .outcome = setup.outcome,
            .skills = skills,
        });
    }

    fn deinit(project: *ReferenceProject) void {
        project.harness.deinit();
        project.gate.deinit();
        project.fixture.cleanup();
        project.memory.deinit();
    }

    fn write(project: *ReferenceProject, path: []const u8, data: []const u8) !void {
        const arena = project.memory.allocator();
        const target = try std.fs.path.join(arena, &.{ "repo", path });
        if (std.fs.path.dirname(target)) |parent| {
            try project.fixture.dir.createDirPath(testing.io, parent);
        }
        try project.fixture.dir.writeFile(testing.io, .{ .sub_path = target, .data = data });
    }

    fn read(project: *ReferenceProject, path: []const u8) ![]const u8 {
        const arena = project.memory.allocator();
        const target = try std.fs.path.join(arena, &.{ "repo", path });
        const BYTES_MAX = 2 * 1024 * 1024;
        return project.fixture.dir.readFileAlloc(testing.io, target, arena, .limited(BYTES_MAX));
    }

    fn run(
        project: *ReferenceProject,
        id: []const u8,
        code: []const u8,
        explicit_language: bool,
    ) !tools_module.Result {
        const arena = project.memory.allocator();
        const args = if (explicit_language)
            try std.json.Stringify.valueAlloc(arena, .{ .language = "lua", .code = code }, .{})
        else
            try std.json.Stringify.valueAlloc(arena, .{ .code = code }, .{});
        return project.session.tools().run(arena, .{
            .id = id,
            .name = "codemode",
            .args_json = args,
        }, &project.stop);
    }
};

fn expect_receiver_text(result: tools_module.Result, failed: bool, expected: []const u8) !void {
    errdefer std.debug.print("Wanted: {s}\nResult: {s}\n", .{ expected, result.text });
    try testing.expectEqual(failed, result.is_error);
    try testing.expect(std.mem.find(u8, result.text, expected) != null);
}

// reference: src/agent_core/git_state_test.odin:81-98
test "reference receivers: stacks on an owned shell child" {
    // skip: requires macOS or Linux.
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    const arena = project.memory.allocator();
    var coordination: Coordination = undefined;
    try coordination.open(testing.allocator, io, project.clock.clock(), .{
        .project_db = ":memory:",
        .planner_db = ":memory:",
        .caller = .{
            .id = "yw_stacks",
            .session = "s_reference",
            .cwd = project.harness.context.root,
            .role = .worker,
        },
    });
    defer coordination.deinit();
    coordination.shells = project.harness.shells();
    try project.start_with(.{}, null, &coordination);
    defer project.session.deinit();
    // The harness owns the foreground command's process group through teardown.
    const result = try project.run(
        "cm-stacks",
        "local out = tools.bash{command=\"sleep 30 >/dev/null 2>&1 & echo $!\"}; " ++
            "local pid = tonumber(out:match('%d+')); text(stacks{pid=pid}); " ++
            "local ok, e = pcall(stacks, {pid=1}); text(e)",
        true,
    );
    if (builtin.os.tag == .macos) {
        try expect_receiver_text(result, false, "stack of sleep (pid ");
        try expect_receiver_text(result, false, "nanosleep");
    }
    try expect_receiver_text(result, false, "pid 1 is not a running process this agent started");
    const parent = std.c.getppid();
    const code = try arena.print("text(tools.proc_stack{{pid={d}}})", .{parent});
    const refusal = try arena.print(
        "pid {d} is not a running process this agent started",
        .{parent},
    );
    try expect_receiver_text(try project.run("cm-stacks", code, true), true, refusal);
}

/// A real repository at the project root: one commit of `path` with `committed`, then
/// `path` written again with `changed` (reference: test_kit.git_repo, then test_kit.write).
fn reference_git_repo(
    project: *ReferenceProject,
    path: []const u8,
    committed: []const u8,
    changed: []const u8,
) !void {
    const arena = project.memory.allocator();
    try project.write(path, committed);
    const command = "git init -q -b main && git add -A && git -c user.name=t " ++
        "-c user.email=t@example.com -c commit.gpgsign=false commit -q -m init";
    const args = try std.json.Stringify.valueAlloc(arena, .{ .command = command }, .{});
    const result = project.harness.run(arena, .bash, args, false, &project.stop, .direct);
    errdefer std.debug.print("Git fixture: {s}\n", .{result.text});
    try testing.expect(!result.failed);
    try project.write(path, changed);
}

// reference: src/agent_core/git_state_test.odin:13
test "reference receivers: git and git_data on a real repository" {
    const io = testing.io;
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    const arena = project.memory.allocator();
    try reference_git_repo(
        &project,
        "src/a.odin",
        "package a\n\nparse_args :: proc() {}\n",
        "package a\n\nparse_args :: proc() { x := 1 }\n",
    );
    var coordination: Coordination = undefined;
    try coordination.open(testing.allocator, io, project.clock.clock(), .{
        .project_db = ":memory:",
        .planner_db = ":memory:",
        .caller = .{
            .id = "yw_git",
            .session = "s_reference",
            .cwd = project.harness.context.root,
            .role = .worker,
        },
    });
    defer coordination.deinit();
    // As the runner (process.zig): git_state takes the runner environment.
    var git_env: std.process.Environ.Map = .init(arena);
    defer git_env.deinit();
    try git_env.put("HOME", try project.fixture.dir.realPathFileAlloc(io, "home", arena));
    try git_env.put("PATH", "/opt/homebrew/bin:/usr/bin:/bin");
    try project.start_with(.{}, null, &coordination);
    defer project.session.deinit();
    project.session.codemode.env = git_env;
    try project.session.describe(.{ .form = .main });
    const desc = (try ledger_schema(project.session.tools().schemas(), "codemode")).description;
    var example: []const u8 = "";
    var lines = std.mem.splitScalar(u8, desc, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "Repo state: ")) example = line["Repo state: ".len..];
    }
    try testing.expect(example.len != 0);
    const cases = [_][2][]const u8{
        .{ example, "main @ " },
        .{ example, "diff (uncommitted): 1 file, +1 -1: src/a.odin +1 -1" },
        .{ "text(git_data{}.status.items[1].code)", "M" },
        .{ "text(git{names={\"parse_args\"}})", "+parse_args :: proc() { x := 1 }" },
        .{
            "text(git{blame={path=\"src/a.odin\", symbol=\"parse_args\"}})",
            "blame src/a.odin:3-3 [proc parse_args]: 1 commit\nL3-3 uncommitted",
        },
        .{
            "local b=git_data{blame={path=\"src/a.odin\", from=1}}.blame; " ++
                "text(fmt(\"%d-%d %d\", b.items[1].line, b.items[1].last, " ++
                "#b.items[1].commit))",
            "1-1 7",
        },
        .{
            "text(git{show=\"HEAD:src/a.odin\", from=3})",
            "HEAD:src/a.odin lines 3-3 of 3\n     3\tparse_args :: proc() {}",
        },
        .{
            "text(git{dir=\"src\", range=\"HEAD..HEAD\"})",
            "range HEAD..HEAD: HEAD has 0 commits not in HEAD",
        },
        .{ "text(git{symbols=true})", "src/a.odin (odin)\n  ~ function parse_args 3-3" },
        .{ "text(git_data{symbols=true}.symbols.files[1].items[1].change)", "modified" },
        .{
            "text(git{show=\"HEAD:src/a.odin\", symbols=true})",
            "HEAD:src/a.odin: 1 definitions (odin)\n3-3  parse_args proc",
        },
    };
    for (cases) |case| {
        errdefer std.debug.print("Code: {s}\n", .{case[0]});
        try expect_receiver_text(try project.run("cm-git", case[0], true), false, case[1]);
    }
    for ([_][]const u8{ "git", "git_data" }) |helper| {
        for ([_][]const u8{ "stat", "diff", "patch", "staged" }) |field| {
            const codes = [_][]const u8{
                try arena.print("{s}{{{s}=true}}", .{ helper, field }),
                try arena.print("local args={{}}; args[\"{s}\"]=true; {s}(args)", .{
                    field, helper,
                }),
            };
            for (codes) |code| {
                errdefer std.debug.print("Code: {s}\n", .{code});
                const result = try project.run("cm-git", code, true);
                try expect_receiver_text(
                    result,
                    true,
                    try arena.print("unknown field {s}", .{field}),
                );
                try expect_receiver_text(result, true, "git{} includes a diff stat");
                try expect_receiver_text(result, true, "git diff --cached");
            }
        }
    }
    try expect_receiver_text(
        try project.run("cm-git", "git{branch=\"x\"}", true),
        true,
        "unknown field branch",
    );
    try expect_receiver_text(
        try project.run("cm-git", "git{blame={path=\"src/a.odin\"}, log=3}", true),
        true,
        "blame takes no other field (got log)",
    );
    try expect_receiver_text(
        try project.run("cm-git", "git{show=\"HEAD:src/a.odin\", log=3}", true),
        true,
        "show takes only from=, symbols= and dir= (got log)",
    );
    // audit: a code change is fine (empty text); with a claim elsewhere the file is outside
    // it; rev= is refused.
    try expect_receiver_text(
        try project.run("cm-git", "text(\"[\" .. git{audit=true} .. \"]\")", true),
        false,
        "[]",
    );
    // The reference appends to the agent's claims; here the caller's live run claims.
    try @import("../workers/db.zig").run_put(
        coordination.db,
        testing.allocator,
        &.{ .id = "yw_git", .parent = "sup:s_reference", .state = .running },
        "s_reference",
        null,
    );
    const claimed = try project.run("cm-git", "claim{paths={\"docs\"}}", true);
    errdefer std.debug.print("Claim: {s}\n", .{claimed.text});
    try testing.expect(!claimed.is_error);
    const audit = try project.run(
        "cm-git",
        "text(git{audit=true}); text(git_data{audit=true}.audit.items[1].kind)",
        true,
    );
    try expect_receiver_text(audit, false, "src/a.odin:3 outside-claim\n");
    try expect_receiver_text(audit, false, "outside-claim");
    try expect_receiver_text(
        try project.run("cm-git", "git{audit=true, rev=\"HEAD\"}", true),
        true,
        "audit takes base=",
    );
}

// reference: src/agent_core/nav_hint_test.odin:14
test "reference: navigation hints arrive after script output" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.write("src/a.odin", "package a\n\nhelper :: proc(n: int) -> int {\n" ++
        "\treturn n * 2\n}\n");
    try project.write("b.py", "class Box:\n    def get(self):\n        return 1\n");
    try project.write("notes.txt", "a\nb\nc\n");
    try project.start();
    defer project.session.deinit();
    const arena = project.memory.allocator();
    const range = "{\"path\":\"src/a.odin\",\"offset\":4,\"limit\":1}";
    const python = "{\"path\":\"b.py\",\"offset\":3,\"limit\":1}";
    const cases = [_][2][]const u8{
        .{ range, "[in helper 3-5]" },
        .{ "{\"path\":\"src/a.odin\",\"offset\":1,\"limit\":1}", "" },
        .{ range, "[in helper 3-5]" },
        .{ range, "[in helper 3-5]" },
        .{ python, "[in Box.get 2-3]" },
        .{ "{\"path\":\"src/a.odin\"}", "" },
        .{ "{\"path\":\"src/a.odin\",\"symbol\":\"helper\"}", "" },
        .{ "{\"path\":\"notes.txt\",\"offset\":2,\"limit\":1}", "" },
    };
    for (cases) |case| {
        const result = project.harness.run(arena, .read, case[0], false, &project.stop, .direct);
        try testing.expect(!result.failed);
        try testing.expectEqualStrings(case[1], result.nav);
    }
    var stopped: std.atomic.Value(bool) = .init(true);
    const refused = project.harness.run(arena, .read, range, false, &stopped, .direct);
    try testing.expect(refused.failed);
    try testing.expectEqualStrings("", refused.nav);
    const sed = project.harness.run(
        arena,
        .bash,
        "{\"command\":\"sed -n 3,5p src/a.odin\"}",
        true,
        &project.stop,
        .direct,
    );
    try testing.expect(!sed.failed);
    const sed_hint = "hint: read{path=\"src/a.odin\", offset=3, limit=3}";
    try testing.expect(std.mem.startsWith(u8, sed.nav, sed_hint));
    const cat = project.harness.run(
        arena,
        .bash,
        "{\"command\":\"cat notes.txt\"}",
        true,
        &project.stop,
        .direct,
    );
    try testing.expect(!cat.failed);
    try testing.expectEqualStrings("", cat.nav);
    const nested = try project.run("nav",
        \\local s=tools.read{path="b.py", offset=2, limit=2};
        \\assert(not s:find("[in Box", 1, true), s); text(s)
        \\local b=tools.bash{command="cat src/a.odin"};
        \\assert(not b:find("hint: ", 1, true), b); text(b)
        \\text(#tools.read({path="src/a.odin", offset=4, limit=1}, {structured=true}).lines)
    , false);
    errdefer std.debug.print("navigation run: {s}\n", .{nested.text});
    try testing.expect(!nested.is_error);
    try testing.expectEqual(1, std.mem.count(u8, nested.text, "[in Box.get 2-3]"));
    try testing.expectEqual(1, std.mem.count(u8, nested.text, "hint: read{path=\"src/a.odin\"}"));
    const count = std.mem.find(u8, nested.text, "\n1\n") orelse return error.MissingLineCount;
    const hint = std.mem.find(u8, nested.text, "[in Box.get 2-3") orelse return error.MissingHint;
    try testing.expect(count < hint);
    const direct = project.session.tools().run(arena, .{
        .id = "e",
        .name = "read",
        .args_json = python,
    }, &project.stop);
    try testing.expect(!direct.is_error);
    try testing.expect(std.mem.endsWith(u8, direct.text, "[in Box.get 2-3]"));
}

// reference: src/agent_core/outcome_test.odin:131
test "reference: outcome pass follows actual workspace changes" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const pass = outcome_pieces.Pieces.initOne(.pass);
    const check = "local ok, rep = check{paths={\"a.txt\"}}; assert(ok, rep); text(rep)";
    const check_line = "\n" ++ outcome_pieces.CHECK_PASS_LINE;
    const pass_line = "\n" ++ outcome_pieces.PASS_LINE;
    for ([_]bool{ true, false }) |in_git| {
        var project: ReferenceProject = undefined;
        try project.init(.auto);
        defer project.deinit();
        try project.write("a.txt", "one\n");
        try project.write("src/pk/p_test.odin", "package pk\n\nimport \"core:testing\"\n\n" ++
            "@(test)\ntest_one :: proc(t: ^testing.T) {\n\tx := 1\n" ++
            "\ttesting.expect_value(t, x, 2)\n}\n");
        if (in_git) {
            const arena = project.memory.allocator();
            const commands = [_][]const u8{
                "git init -q",
                "git add -A",
                "git -c user.name=test -c user.email=test@example.com commit -qm base",
            };
            for (commands) |command| {
                const args = try std.json.Stringify.valueAlloc(arena, .{ .command = command }, .{});
                const result = project.harness.run(
                    arena,
                    .bash,
                    args,
                    false,
                    &project.stop,
                    .script,
                );
                errdefer std.debug.print("{s}: {s}\n", .{ command, result.text });
                try testing.expect(!result.failed);
            }
        }
        const arena = project.memory.allocator();
        var git_env: std.process.Environ.Map = .init(arena);
        defer git_env.deinit();
        const fixture_dir = try project.fixture.dir.realPathFileAlloc(testing.io, ".", arena);
        const home = try project.fixture.dir.realPathFileAlloc(testing.io, "home", arena);
        try git_env.put("HOME", home);
        try git_env.put("PATH", "/opt/homebrew/bin:/usr/bin:/bin");
        // Ignore the synthetic parent marker and any enclosing checkout.
        try git_env.put("GIT_CEILING_DIRECTORIES", fixture_dir);
        try project.write(".ymir/checks.json",
            \\{"checks":[{"id":"txt","include":["*.txt"],"run":["/bin/sh","-c",
            \\"exit 0","check","{files}"],"per":"file"}],"runners":[{"id":"tests",
            \\"run":["/bin/sh","-c","printf 'ok   pk (1s) \\n'; exit 0","tests","{args}"],
            \\"format":"odin","dirs":["src/{arg}"]}]}
        );
        {
            const session = if (in_git) "pass-git" else "pass";
            try project.start_with(.{ .outcome = pass, .session = session }, null, null);
            defer project.session.deinit();
            project.session.codemode.outcome = pass;
            if (project.session.codemode.workspace) |*workspace| workspace.git_env = &git_env;
            const first = try outcome_pass_text(&project, check);
            try testing.expect(std.mem.find(u8, first, "Passed after") == null);
            const noop = "tools.bash{command=\"echo same\"}; " ++ check;
            const same = try outcome_pass_text(&project, noop);
            try testing.expect(std.mem.find(u8, same, "Passed after") == null);
            _ = try outcome_pass_text(&project, "tools.bash{command=\"echo two >> a.txt\"}");
            const changed = try outcome_pass_text(&project, check);
            errdefer std.debug.print("after bash, git={}: {s}\n", .{ in_git, changed });
            try testing.expect(std.mem.endsWith(u8, changed, check_line));
            try testing.expect(std.mem.find(u8, changed, outcome_pieces.PASS_LINE) == null);
            const tested = try outcome_pass_text(&project, "local r = tests{packages={'pk'}}; " ++
                "assert(r.ok and r.outcome_note == nil, r.text); text(r.text)");
            try testing.expect(std.mem.endsWith(u8, tested, pass_line));
        }
        {
            try project.start_with(.{ .outcome = pass, .session = "pass-edit" }, null, null);
            defer project.session.deinit();
            project.session.codemode.outcome = pass;
            const first = try outcome_pass_text(&project, check);
            try testing.expect(std.mem.find(u8, first, outcome_pieces.PASS_LINE) == null);
            const edit = "tools.edit{path=\"a.txt\",oldText=\"one\",newText=\"ONE\"}; " ++ check;
            const edited = try outcome_pass_text(&project, edit);
            try testing.expect(std.mem.endsWith(u8, edited, check_line));
        }
        {
            try project.start_with(.{ .outcome = .empty, .session = "pass-off" }, null, null);
            defer project.session.deinit();
            project.session.codemode.outcome = .empty;
            const edit = "tools.edit{path=\"a.txt\",oldText=\"ONE\",newText=\"one\"}; ";
            const bash = "tools.bash{command=\"echo three >> a.txt\"}; " ++ check;
            const quiet = try outcome_pass_text(&project, edit ++ bash);
            try testing.expect(std.mem.find(u8, quiet, "Passed after") == null);
        }
    }
}

const OutcomePassTestError = error{ OutOfMemory, CodemodeFailed };

fn outcome_pass_text(
    project: *ReferenceProject,
    script: []const u8,
) OutcomePassTestError![]const u8 {
    const result = try project.run("outcome-pass", script, true);
    if (result.is_error) {
        std.debug.print("{s}: {s}\n", .{ script, result.text });
        return error.CodemodeFailed;
    }
    return result.text;
}

// reference: src/agent_core/outcome_test.odin:64
test "reference: failures get source context only with the context piece" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    const arena = project.memory.allocator();
    var numbered: std.ArrayList(u8) = .empty;
    const line_count = 20;
    for (1..line_count + 1) |line| try numbered.print(arena, "a {d}\n", .{line});
    try project.write("src/a.txt", numbered.items);
    try project.write("src/pk/p_test.odin",
        \\package pk
        \\
        \\import "core:testing"
        \\
        \\@(test)
        \\test_one :: proc(t: ^testing.T) {
    ++ "\n\tx := 1\n\ttesting.expect_value(t, x, 2)\n}\n");
    try project.write(".ymir/checks.json",
        \\{"checks":[{"id":"txt","include":["*.txt"],"run":["/bin/sh","-c",
        \\"printf 'src/a.txt:12:3: error: bad thing\n'; exit 1","check","{files}"],"per":"file"}],
        \\"runners":[{"id":"tests","run":["/bin/sh","-c","printf '%b' \"$1\"; exit 1","tests",
        \\"FAIL pk (1s)\n[ERROR] --- [d] [p_test.odin:8:test_one()] want 2, got 1\n\n
    ++ "Finished 2 tests in 1ms. 1 test failed.\\n - pk.test_one\\twant 2, got 1\\n\"," ++
        "\"{args}\"],\"format\":\"odin\",\"dirs\":[\"src/{arg}\"]}]} ");
    const context_header = "Source at the failures";
    const bash_failure =
        \\local r = tools.bash({command="echo 'src/a.txt:3: boom'; exit 2"},{structured=true});
    ++ " assert(r.exit == 2); text(r.text)";
    {
        const pieces: outcome_pieces.Pieces = .initOne(.ctx);
        try project.start_with(.{ .outcome = pieces }, null, null);
        defer project.session.deinit();
        project.session.codemode.outcome = pieces;
        const checked = try project.run("check", "local ok, rep = check{paths={\"src/a.txt\"}}; " ++
            "assert(not ok); text(rep)", true);
        if (checked.is_error) std.debug.print("{s}\n", .{checked.text});
        try testing.expect(!checked.is_error);
        try testing.expect(std.mem.find(u8, checked.text, "bad thing") != null);
        try testing.expect(std.mem.find(u8, checked.text, "\n\nSource at the failures:\nsrc/a.txt:7-17\n") != null);
        try testing.expect(std.mem.find(u8, checked.text, "    12\ta 12\n") != null);
        const tested = try project.run("tests", "local r = tests{packages={'pk'}}; " ++
            "assert(not r.ok and r.outcome_note == nil); text(r.text)", true);
        errdefer std.debug.print("tests: {s}\n", .{tested.text});
        try testing.expect(!tested.is_error);
        try testing.expect(std.mem.find(u8, tested.text, "Source at the failures:\nsrc/pk/p_test.odin:3-9\n") != null);
        try testing.expect(std.mem.find(u8, tested.text, "     8\t\ttesting.expect_value(t, x, 2)") != null);
        const failed = try project.run("bash", bash_failure, true);
        errdefer std.debug.print("bash: {s}\n", .{failed.text});
        try testing.expect(!failed.is_error);
        try testing.expect(std.mem.find(u8, failed.text, "boom") != null);
        try testing.expect(std.mem.find(u8, failed.text, "Source at the failures:\nsrc/a.txt:1-8\n") != null);
        const no_source = try project.run("no-source", "text(tools.bash({command=\"echo 'src/a.txt:3: fine'\"},{structured=true}).text); " ++
            "text(tools.bash({command=\"echo 'src/none.txt:3: boom'; exit 2\"}," ++
            "{structured=true}).text)", true);
        try testing.expect(!no_source.is_error);
        try testing.expect(std.mem.find(u8, no_source.text, "none.txt") != null);
        try testing.expect(std.mem.find(u8, no_source.text, context_header) == null);
    }
    try project.start_with(.{ .outcome = .empty }, null, null);
    defer project.session.deinit();
    project.session.codemode.outcome = .empty;
    const off = try project.run("off", "local ok, rep = check{paths={\"src/a.txt\"}}; text(rep); " ++
        "text(tests{packages={'pk'}}.text); " ++
        "text(tools.bash({command=\"echo 'src/a.txt:3: boom'; exit 2\"},{structured=true}).text)", true);
    errdefer std.debug.print("context off: {s}\n", .{off.text});
    try testing.expect(!off.is_error);
    try testing.expect(std.mem.find(u8, off.text, "bad thing") != null);
    try testing.expect(std.mem.find(u8, off.text, "boom") != null);
    try testing.expect(std.mem.find(u8, off.text, context_header) == null);
}

// reference: src/agent_core/spill_test.odin:14
test "reference: read and grep admit an external session spill" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var fixture = testing.tmpDir(.{});
    defer fixture.cleanup();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const temp = try fixture.dir.realPathFileAlloc(io, ".", arena);
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("TMPDIR", temp);
    const spills = @import("../harness/spill.zig");
    const root = try spills.root_of(arena, io, &env, temp);
    const pid = std.c.getpid();
    const id = try arena.print("spilltest-{d}", .{pid});
    const dir = try spills.session_folder(arena, root, id);
    const suffix = try arena.print("/ymir-out/{s}", .{id});
    try testing.expectEqualStrings(suffix, dir[dir.len -| suffix.len..]);
    var spill: spills.Spill = .{ .io = io, .dir = dir };
    const path = (try spill.path(arena, "toolu_X")) orelse return error.MissingSpillPath;
    try testing.expect(try spill.write_at(arena, path, "the whole output\n"));
    const home = try std.fs.path.join(arena, &.{ temp, "home" });
    var clock: FakeClock = .{};
    const policy = try Policy.load(testing.allocator, &.{}, .{
        .workspace = "/w/proj",
        .project = "/w/proj",
        .home = home,
    });
    var gate: PolicyGate = .init(testing.allocator, io, policy, .main, clock.clock());
    defer gate.deinit();
    const read_args = try std.json.Stringify.valueAlloc(arena, .{ .path = path }, .{});
    const grep_args = try std.json.Stringify.valueAlloc(arena, .{
        .path = path,
        .pattern = "the whole output",
    }, .{});
    try testing.expect(gate.agent_gate().check(.{
        .id = "toolu_X",
        .name = "read",
        .args = read_args,
    }) == .allow);
    try testing.expect(gate.agent_gate().check(.{
        .id = "toolu_X",
        .name = "grep",
        .args = grep_args,
    }) == .allow);
    var harness: Harness = undefined;
    try harness.init(.{
        .gpa = testing.allocator,
        .io = io,
        .clock = clock.clock(),
        .guard = .{ .kind = .passthrough, .available = false },
        .profiles = &.{null},
        .root = "/w/proj",
        .home = home,
        .env = &.{},
        .spill_dir = dir,
        .bash = "/bin/bash",
        .warm = false,
    });
    defer harness.deinit();
    const stop: std.atomic.Value(bool) = .init(false);
    const result = harness_tools.of(&harness).run(arena, .{
        .id = "toolu_X",
        .name = "read",
        .args_json = read_args,
    }, &stop);
    try reference_success(result, "the whole output");
}

// reference: src/agent_core/tool_catalog_test.odin:14
test "reference: native catalog checks model schemas and worker wait availability" {
    const Role = @import("../workers/tools.zig").Role;
    for ([_]Role{ .main, .worker }) |role| {
        var project: ReferenceProject = undefined;
        try project.init(.auto);
        defer project.deinit();
        var coordination: Coordination = undefined;
        try coordination.open(testing.allocator, testing.io, project.clock.clock(), .{
            .project_db = ":memory:",
            .planner_db = ":memory:",
            .caller = .{
                .id = if (role == .worker) "fixture-worker" else "sup:s_reference",
                .session = "s_reference",
                .cwd = project.harness.context.root,
                .role = role,
            },
        });
        defer coordination.deinit();
        try project.start_with(.{}, null, &coordination);
        defer project.session.deinit();
        try project.session.describe(.{ .form = if (role == .worker) .worker else .main });
        const schemas = project.session.tools().schemas();
        const arena = project.memory.allocator();
        for (schemas, 0..) |schema, i| {
            for (schemas[0..i]) |previous| {
                try testing.expect(!std.mem.eql(u8, previous.name, schema.name));
            }
            _ = try std.json.parseFromSliceLeaky(std.json.Value, arena, schema.schema, .{});
        }
        const scout = try ledger_schema(schemas, "scout");
        try testing.expect(std.mem.find(u8, scout.schema, "\"json\"") == null);
        for ([_][]const u8{ "explore", "task_context", "wait" }) |name| {
            for (schemas) |schema| try testing.expect(!std.mem.eql(u8, name, schema.name));
        }
        const bash = try ledger_schema(schemas, "bash");
        try testing.expectEqualStrings(
            comptime model_tools.harness(.bash).description ++ " " ++ description.BASH_PREFERENCE,
            bash.description,
        );
        const nested = project.session.codemode.catalog.list();
        var has_wait = false;
        for (nested) |tool| {
            if (std.mem.eql(u8, tool.name, "wait")) has_wait = tool.listed;
            if (std.mem.eql(u8, tool.name, "worker")) {
                try testing.expect(std.mem.find(u8, tool.schema_json, "task_context") == null);
            }
        }
        try testing.expectEqual(role == .worker, has_wait);
    }
}

// reference: src/agent_core/codemode_preference_test.odin:16
test "reference: settings file refreshes the prepared catalog for each role" {
    const settings_files = @import("../settings/files.zig");
    const settings_layers = @import("../settings/layers.zig");
    const io = testing.io;
    for ([_]description.Form{ .main, .supervisor, .worker }) |form| {
        var project: ReferenceProject = undefined;
        try project.init(.auto);
        defer project.deinit();
        try project.start();
        defer project.session.deinit();
        const arena = project.memory.allocator();
        try project.session.agent_tools.describe(.{ .form = form, .tree_sitter = true });
        const golden = if (form == .worker)
            @embedFile("../codemode/testdata/description_oracle.txt")
        else
            @embedFile("../codemode/testdata/description_main.txt");
        const project_lines = "\nShell to codemode in this project:\n" ++
            "  zig build check -> check{}\n" ++
            "  rg PATTERN src -> tools.grep{pattern=\"PATTERN\",path=\"src\"}";
        const full = try std.mem.replaceOwned(u8, arena, golden, project_lines, "");
        const first_newline = std.mem.findScalar(u8, full, '\n') orelse
            return error.MissingPreferenceLine;
        const expected_count = project.session.tools().schemas().len;
        var stable: [2]?[]const u8 = @splat(null);
        for ([_]bool{ true, false, true, false }) |enabled| {
            const name = "preferences.json";
            // The runner settings file has the settings as top-level keys.
            const body = if (enabled) "{\"codemode_preferred\":true}" else "{\"codemode" ++
                "_preferred\":false}";
            try project.fixture.dir.writeFile(io, .{ .sub_path = name, .data = body });
            const loaded = try settings_files.load(
                arena,
                io,
                project.fixture.dir,
                .{ .global = name },
                .untrusted,
            );
            const preferred = try settings_layers.codemode_preferred(arena, &loaded.stack);
            try testing.expectEqual(enabled, preferred);
            project.session.set_preferred(preferred);
            const system = try ReferenceSystem.read(&project);
            try testing.expectEqual(0, std.mem.count(u8, system, description.PREFERENCE_HEAD));
            const schemas = native_agent.schemas_for(project.session.tools().schemas(), .all);
            try testing.expectEqual(expected_count, schemas.len);
            const cm = try ledger_schema(schemas, "codemode");
            try testing.expectEqualStrings(
                if (enabled) full else full[first_newline + 1 ..],
                cm.description,
            );
            try testing.expectEqualStrings(AgentTool.SCHEMA, cm.schema);
            const delegates = std.mem.find(
                u8,
                cm.description,
                "For isolated implementation, use start{}",
            ) != null;
            try testing.expectEqual(form != .worker, delegates);
            for ([_][]const u8{ "/Users/", "/tmp/", "yw_" }) |machine| {
                try testing.expect(std.mem.find(u8, cm.description, machine) == null);
            }
            const bash = try ledger_schema(schemas, "bash");
            const bash_base = comptime model_tools.harness(.bash).description;
            try testing.expectEqualStrings(if (enabled)
                bash_base ++ " " ++ description.BASH_PREFERENCE
            else
                bash_base, bash.description);
            for (schemas) |schema| {
                const is_cm = std.mem.eql(u8, schema.name, "codemode");
                const is_bash = std.mem.eql(u8, schema.name, "bash");
                try testing.expectEqual(
                    @intFromBool(enabled and is_cm),
                    std.mem.count(u8, schema.description, description.PREFERENCE_HEAD),
                );
                try testing.expectEqual(
                    @intFromBool(enabled and is_bash),
                    std.mem.count(u8, schema.description, description.BASH_PREFERENCE),
                );
            }
            const encoded = try std.json.Stringify.valueAlloc(arena, schemas, .{});
            const slot = &stable[@intFromBool(enabled)];
            if (slot.*) |previous| {
                try testing.expectEqualStrings(previous, encoded);
            } else slot.* = encoded;
        }
    }
}

// reference: src/agent_core/codemode_output_test.odin:63
test "reference: real bash output text keeps its UTF-8 bytes" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.start_with_outcome(.empty);
    defer project.session.deinit();
    const direct = project.session.tools().run(project.memory.allocator(), .{
        .id = "t_direct_output",
        .name = "bash",
        .args_json = "{\"command\":\"printf 'native-é🎉'\"}",
    }, &project.stop);
    try testing.expect(!direct.is_error);
    try testing.expect(std.mem.startsWith(u8, direct.text, "native-é🎉\n"));
    try testing.expectEqual(1, std.mem.count(u8, direct.text, "native-é🎉"));
    const nested = try project.run("t_nested_output", "local r=tools.bash({command=\"pr" ++
        "intf 'native-é🎉'\"},{structured=true}); " ++
        "assert(r.metadata.exit == 0); text(r.text)", false);
    try testing.expect(!nested.is_error);
    try testing.expectEqualStrings("native-é🎉", nested.text);
}

// reference: src/agent_core/project_notes_test.odin:13
test "reference: project notes describe only their project and give hints once" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var plain: ReferenceProject = undefined;
    try plain.init_at(.auto, "without");
    defer plain.deinit();
    try plain.write("without/a.txt", "x\n");
    try plain.start();
    defer plain.session.deinit();
    var with: ReferenceProject = undefined;
    try with.init_at(.auto, "with");
    defer with.deinit();
    try with.write("with/.ymir/notes.json",
        \\{"codemode": ["./run_tests.sh -> tests{}"], "hints": [
        \\{"match": "E42", "hint": "run make cache first"},
        \\{"match": "E7", "hint": "bash only", "tool": "bash"},
        \\{"command": "./run_tests.sh", "hint": "use tests{}"}]}
    );
    try with.start();
    defer with.session.deinit();
    const arena = with.memory.allocator();
    const root = with.harness.context.root;
    const base = try description.build(arena, .{ .form = .main, .outcome = .empty });
    try plain.session.agent_tools.describe(.{ .form = .main, .outcome = .empty });
    try with.session.agent_tools.describe(.{
        .form = .main,
        .outcome = .empty,
        .project_lines = try description.project_lines(arena, testing.io, root),
    });
    try testing.expectEqualStrings(
        base,
        (try ledger_schema(plain.session.tools().schemas(), "codemode")).description,
    );
    try testing.expectEqualStrings(try arena.print(
        "{s}\nShell to codemode in this project:\n  ./run_tests.sh -> tests{{}}",
        .{base},
    ), (try ledger_schema(with.session.tools().schemas(), "codemode")).description);
    try testing.expect(std.mem.find(u8, base, "Shell to codemode (bash stays") != null);
    try testing.expect(std.mem.find(u8, base, "docs/codemode.md") == null);
    const project_notes = @import("../harness/project_notes.zig");
    const cases = [_]struct {
        tool: []const u8,
        args: []const u8 = "{}",
        output: []const u8,
        failed: bool = false,
        want: []const u8 = "",
    }{
        .{ .tool = "bash", .output = "E42 E7", .failed = true, .want = "hint: run make " ++
            "cache first\nhint: bash only" },
        .{
            .tool = "codemode",
            .output = "[script error] E7 E42",
            .failed = true,
            .want = "hint: run make cache first",
        },
        .{ .tool = "bash", .output = "E42" },
        .{
            .tool = "bash",
            .args = "{\"command\":\"./run_tests.sh a\"}",
            .output = "ok",
            .want = "hint: use tests{}",
        },
        .{ .tool = "bash", .args = "{\"command\":\"make\"}", .output = "ok" },
        .{
            .tool = "read",
            .args = "{\"command\":\"./run_tests.sh\"}",
            .output = "x",
            .failed = true,
        },
    };
    for (cases) |case| {
        try testing.expectEqualStrings(case.want, try project_notes.hint(
            arena,
            testing.io,
            root,
            case.tool,
            case.args,
            case.output,
            case.failed,
            .{},
        ));
    }
    try testing.expectEqualStrings("", try project_notes.hint(
        arena,
        testing.io,
        plain.harness.context.root,
        "bash",
        "{}",
        "E42",
        true,
        .{},
    ));
    const first = try with.run("t_notes_failure", "local ok = pcall(tools.bash, " ++
        "{command='echo E42; exit 3'}); " ++
        "text(ok and 'ran' or 'failed')", false);
    try testing.expect(std.mem.find(u8, first.text, "failed") != null);
    try testing.expectEqual(1, std.mem.count(u8, first.text, "hint: run make cache first"));
    const second = try with.run("t_notes_command", "tools.bash{command='echo ./run_tests.sh'}; " ++
        "tools.bash{command='echo ./run_tests.sh again'}; text('ran')", false);
    try testing.expectEqual(1, std.mem.count(u8, second.text, "hint: use tests{}"));
    const spill_command = try arena.print(
        "./run_tests.sh > {s}/t.txt 2>&1",
        .{with.harness.spill.dir},
    );
    const spill_args = try std.json.Stringify.valueAlloc(arena, .{ .command = spill_command }, .{});
    var source: project_notes.Source = .{
        .io = testing.io,
        .root = root,
        .options = .{ .spill_dir = with.harness.spill.dir },
    };
    const sources = source.sources();
    try testing.expectEqualStrings("", try sources.vtable.project(sources.context, arena, .{
        .name = "bash",
        .args_json = spill_args,
        .text = "ok",
        .is_error = false,
    }));
}

fn reference_tool_payload(options: description.Options) !usize {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.start_with(.{ .outcome = options.outcome }, null, null);
    defer project.session.deinit();
    try project.session.agent_tools.describe(options);
    const schemas = native_agent.schemas_for(project.session.tools().schemas(), .all);
    return native_agent.tool_payload(schemas);
}

// reference: src/agent_core/payload_size_test.odin:116
test "reference: main and worker tool payload are each at most 3751" {
    const main = try reference_tool_payload(.{ .form = .main, .outcome = .empty });
    const worker = try reference_tool_payload(.{ .form = .worker, .outcome = .empty });
    errdefer std.debug.print("tool payload: main {d}, worker {d} (ceiling 3751)\n", .{
        main, worker,
    });
    try testing.expect(main <= 3751);
    try testing.expect(worker <= 3751);
}

// reference: src/agent_core/payload_size_test.odin:127
test "reference: default tool payload is at most 3945 without silent pieces adding bytes" {
    const main = try reference_tool_payload(.{ .form = .main });
    const worker = try reference_tool_payload(.{ .form = .worker });
    const none = try reference_tool_payload(.{ .form = .main, .outcome = .empty });
    errdefer std.debug.print("default tool payload: main {d}, worker {d}, none {d}\n", .{
        main, worker, none,
    });
    try testing.expect(main <= 3945);
    try testing.expect(worker <= 3945);
    const old = try reference_tool_payload(.{
        .form = .main,
        .outcome = outcome_pieces.DEFAULT.differenceWith(.initMany(&.{ .@"resume", .composite })),
    });
    try testing.expectEqual(main, old);
}

// reference: src/agent_core/payload_size_test.odin:145
test "reference: the tool payload omits guidance for unavailable tooling" {
    const whole: description.Options = .{
        .form = .main,
        .outcome = .empty,
        .tree_sitter = true,
        .lsp = true,
    };
    const whole_size = try reference_tool_payload(whole);
    const pieces = [_][2][]const u8{
        .{ "", "" },
        .{ ".go", "" },
        .{ "", ".ts" },
        .{ ".go", ".ts" },
    };
    var sizes: [pieces.len]usize = undefined;
    for (pieces, &sizes) |piece, *size| {
        var options = whole;
        options.tree_sitter = piece[0].len > 0;
        options.lsp = piece[1].len > 0;
        size.* = try reference_tool_payload(options);
    }
    try testing.expect(sizes[0] < whole_size);
    try testing.expect(sizes[0] < sizes[1]);
    try testing.expect(sizes[0] < sizes[2]);
    try testing.expectEqual(whole_size, sizes[3]);
}

// reference: src/agent_core/codemode_output_test.odin:286
test "reference: codemode spill preserves the full UTF-8 output" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.start();
    defer project.session.deinit();
    const result = try project.run(
        "utf8-boundary",
        "text('A'..string.rep('界',40001)..'UTF8 END')",
        true,
    );
    try testing.expect(!result.is_error);
    try testing.expect(std.unicode.utf8ValidateSlice(result.text));
    const cap = @import("../harness/cap.zig").CAP;
    try testing.expect(result.text.len <= cap + 1024);
    try reference_contains(result.text, "bytes cut");
    try testing.expect(std.mem.endsWith(u8, result.text, "UTF8 END"));
    const path_head = "whole output: ";
    const from = std.mem.find(u8, result.text, path_head) orelse return error.MissingSpillPath;
    const rest = result.text[from + path_head.len ..];
    const end = std.mem.find(u8, rest, " — read/grep it") orelse return error.MissingSpillPath;
    const arena = project.memory.allocator();
    const glyph_count = 40_001;
    const expected = try arena.alloc(u8, 1 + glyph_count * "界".len + "UTF8 END".len);
    expected[0] = 'A';
    for (0..glyph_count) |index| {
        @memcpy(expected[1 + index * "界".len ..][0.."界".len], "界");
    }
    @memcpy(expected[expected.len - "UTF8 END".len ..], "UTF8 END");
    const bytes = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        rest[0..end],
        arena,
        .limited(expected.len + 1),
    );
    try testing.expect(std.unicode.utf8ValidateSlice(bytes));
    try testing.expectEqualStrings(expected, bytes);
}

fn reference_contains(actual: []const u8, expected: []const u8) !void {
    if (std.mem.find(u8, actual, expected) == null) {
        std.debug.print("Expected fragment:\n{s}\nActual text:\n{s}\n", .{ expected, actual });
        return error.TestUnexpectedResult;
    }
}

fn reference_success(result: tools_module.Result, expected: []const u8) !void {
    try reference_contains(result.text, expected);
    try testing.expect(!result.is_error);
}
// no reference test: git grep -n 'unknown field raw' a0301b53d -- '*_test.odin'
// expected from: the reference binary, live raw page; see tool_catalog_test.odin:175–203.
test "codemode reference: a public read ignores the raw field" {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.write("fixture", "a\r\n\nb\nlast");
    try project.start();
    defer project.session.deinit();
    const result = try project.run("read-field", "return tools.read{path=\"fixture\", " ++
        "raw=true, offset=2, limit=3}", true);
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings(
        "path: fixture\nlines: 2-4 of 4\ntext[3\t]{line\ttext:raw}:\n" ++
            "  2\t\n  3\tb\n  4\tlast\n\n(ignored unknown field raw; fields: " ++
            "body, callees, callers, full, kinds, limit, offset, outline, path, region, " ++
            "skeleton, symbol, symbols)",
        result.text,
    );
}

// reference: src/native_eval/native_eval_test.odin:376 and src/native_eval/structured.odin:61
test "codemode reference: a default raw page does not limit an edit" {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    const arena = project.memory.allocator();
    const page_lines = @import("../harness/files.zig").READ_LINES_MAX;
    const prefix = try arena.alloc(u8, 3 * page_lines);
    for (0..page_lines) |index| @memcpy(prefix[index * 3 ..][0..3], "x\r\n");
    const original = try arena.print("{s}old\r\nend", .{prefix});
    try project.write("fixture.txt", original);
    try project.start();
    defer project.session.deinit();

    const page = try project.run("cm-read-raw", "local r=tools.read(" ++
        "{path='fixture.txt'},{structured=true}); " ++
        "return table.concat({r.first,r.last,#r.lines,r.next,r.lines[1],r.lines[#r.lines]}," ++
        "'\\n')", true);
    try testing.expect(!page.is_error);
    try testing.expectEqualStrings(try arena.print("1\n{d}\n{d}\n{d}\nx\nx", .{
        page_lines, page_lines, page_lines + 1,
    }), page.text);

    const edited = try project.run("cm-edit-whole", "return edit_files{" ++
        "paths={'fixture.txt'},steps={{find='old',with='new'}},expect=1}", true);
    try testing.expect(!edited.is_error);
    try testing.expectEqualStrings(
        try arena.print("{s}new\r\nend", .{prefix}),
        try project.read("fixture.txt"),
    );
}

// reference: src/native_eval/native_eval_test.odin:352 and src/native_eval/structured.odin:284
test "codemode reference: structured grep adds the enclosing definition" {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.write("main.c", "int target(void) {\n    return 0;\n}\n");
    try project.start();
    defer project.session.deinit();
    const result = try project.run("cm-grep-outline", "local r=tools.grep(" ++
        "{pattern='return',path='main.c',literal=true,expand='definition'}," ++
        "{structured=true}); local it=r.items[1]; " ++
        "return table.concat({it.symbol,it.last,it.def.name,it.def.first,it.def.last," ++
        "r.paths[1]},'\\n')", true);
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("target\n3\ntarget\n1\n3\nmain.c", result.text);
}

// reference: src/agent_core/code_outline_test.odin:47
test "codemode reference: code_outline classifies hits and names their enclosing declarations" {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.write("a.odin", "package a\n\n// helper doubles n.\n" ++
        "helper :: proc(n: int) -> int {\n\treturn n * 2\n}\n\nuse :: proc() {\n" ++
        "\tx := helper(3) // helper here\n\t_ = x\n}\n");
    try project.start();
    defer project.session.deinit();
    const result = try project.run("cm-outline", "return tools.code_outline{items={" ++
        "{path='a.odin',line=4,col=1},{path='a.odin',line=9,col=7}," ++
        "{path='a.odin',line=9,col=20},{path='a.odin',line=3,col=4}," ++
        "{path='missing.odin',line=1,col=1},{path='a.odin',line=99,col=1}}}", true);
    try testing.expectEqualStrings(
        "[{\"kind\":\"definition\",\"symbol\":\"helper\",\"symbol_kind\":\"function\"," ++
            "\"first\":4,\"last\":6},{\"kind\":\"call\",\"symbol\":\"use\"," ++
            "\"symbol_kind\":\"function\",\"first\":8,\"last\":11},{\"kind\":\"comment\"," ++
            "\"symbol\":\"use\",\"symbol_kind\":\"function\",\"first\":8,\"last\":11}," ++
            "{\"kind\":\"comment\"},{},{}]",
        result.text,
    );
    try testing.expect(!result.is_error);
    for (project.session.tools().schemas()) |schema| {
        try testing.expect(!std.mem.eql(u8, schema.name, "code_outline"));
    }
    try project.write("../home/.ssh/private.txt", "fixture marker\n");
    const denied = try project.run("cm-outline-denied", "return tools.code_outline{" ++
        "where={text='fixture',hits={{path='../home/.ssh/private.txt',line=1}}}}", true);
    try testing.expect(!denied.is_error);
    try testing.expectEqualStrings(
        "{\"items\":[],\"outside\":[],\"text\":\"where \\\"fixture\\\": " ++
            "0 hits in 0 definitions (tree-sitter)\"}",
        denied.text,
    );
}

// reference: src/agent_core/code_outline.odin:28
test "codemode reference: code_outline refuses missing arguments in dispatch order" {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.start();
    defer project.session.deinit();
    for ([_][2][]const u8{
        .{ "{refs={}, where={}, items={}}", "code_outline: refs needs a name" },
        .{ "{items=false}", "code_outline: items must be an array of {path, line, col}" },
    }) |example| {
        const script = try project.memory.allocator().print(
            "local ok, why = pcall(tools.code_outline, {s}); assert(not ok); return why",
            .{example[0]},
        );
        const result = try project.run("cm-outline-refusal", script, true);
        try testing.expectEqualStrings(example[1], result.text);
        try testing.expect(!result.is_error);
    }
}

// reference: src/agent_core/code_outline_test.odin:62
test "codemode reference: refs counts identifier uses and reports unsearched files" {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.write("src/a.odin", "package a\n\nhelper :: proc() {}\n\nuse :: proc() {\n" ++
        "\thelper() // helper\n\tf := helper\n\t_ = \"helper\"\n}\n");
    try project.write("src/b.py", "def helper():\n    pass\n\n# helper\nhelper()\n");
    try project.write("src/c.ts", "export function run() {\n  return helper('helper')\n}\n");
    try project.write("src/notes.txt", "helper\n");
    try project.start();
    defer project.session.deinit();
    const result = try project.run("cm-refs", "local r=refs{name=\"helper\", path=\"src\"}; " ++
        "for _,it in ipairs(r.items) do " ++
        "text(fmt(\"#%s:%d:%d %s %s\", it.path, it.line, it.col, it.kind, it.symbol or \"\")) " ++
        "end; text(fmt(\"#%d %s %s files=%d\", #r.items, r.items[1].kind, " ++
        "r.skipped[1], r.files))", true);
    for ([_][]const u8{
        "#src/a.odin:3:1 definition",
        "#src/a.odin:6:2 use use",
        "#src/a.odin:7:7 use use",
        "#6 definition src/notes.txt files=3",
    }) |want| try reference_success(result, want);
    const receiver = try project.run("cm-refs-receiver", "local r=json.decode(" ++
        "tools.code_outline{refs={name='helper',paths={'src/a.odin','src/b.py'," ++
        "'src/c.ts','src/notes.txt'}}}); return r.text", true);
    try reference_success(receiver, "refs of helper (tree-sitter, by name): 6 in 3 of 4 files");
    try reference_success(receiver, "src/a.odin:6:2 use in use: helper() // helper");
    try reference_success(receiver, "reference scan unavailable, not searched: src/notes.txt");
    const notes_script = "text(refs{name=\"helper\", path=\"src/notes.txt\"})";
    const notes = try project.run("cm-refs", notes_script, true);
    try reference_success(notes, "reference scan unavailable, not searched: src/notes.txt");
    try reference_success(notes, "not proof of absent references");
    const single = try project.run("cm-refs", "local r=refs{name=\"helper\", " ++
        "path=\"src/a.odin\"}; text(r.source); text(r)", true);
    try testing.expect(!single.is_error);
    try testing.expect(std.mem.startsWith(u8, single.text, "lsp\n3 references in 1 file") or
        std.mem.startsWith(u8, single.text, "tree-sitter\nrefs of helper"));
    const invalid = try project.run("cm-refs", "refs{name=\"a b\"}", true);
    try testing.expect(invalid.is_error);
    try reference_contains(invalid.text, "name is one identifier");
}

// reference: src/agent_core/code_outline_test.odin:100
test "codemode reference: where groups hits and rejects a literal before calls run" {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.write("src/a.odin", "package a\n\n// no such file here\n" ++
        "open_it :: proc() -> string {\n\treturn \"no such file\"\n}\n");
    try project.write("src/b.py", "class Store:\n    def load(self):\n" ++
        "        raise IOError('no such file')\n\nMSG = 'no such file'\n");
    try project.write("src/notes.txt", "no such file\n");
    try project.start();
    defer project.session.deinit();
    const grouped = try project.run("cm-where", "local r=where{text=\"no such file\", " ++
        "path=\"src\"}; text(r); for _,it in ipairs(r.items) do " ++
        "text(fmt(\"#%s %s %s %d-%d %s\", it.path, it.name, it.kind, it.first, it.last, " ++
        "table.concat(it.lines, \",\"))) end; text(fmt(\"#outside %d\", #r.outside))", true);
    for ([_][]const u8{
        "where \"no such file\": 5 hits in 2 definitions (tree-sitter), 3 outside any\n",
        "open_it (function) src/a.odin:4-6\n  hits at line 5\n" ++
            "     4\topen_it :: proc() -> string {\n",
        "Store.load (method) src/b.py:2-3\n  hits at line 3\n",
        "outside any definition:\n",
        "src/a.odin:3: // no such file here",
        "src/b.py:5: MSG = 'no such file'",
        "src/notes.txt:1: no such file",
        "#src/a.odin open_it function 4-6 5",
        "#src/b.py Store.load method 2-3 3",
        "#outside 3",
    }) |want| try reference_success(grouped, want);
    const receiver = try project.run("cm-where-receiver", "local r=json.decode(" ++
        "tools.code_outline{where={text='no such file',hits={{path='src/a.odin',line=5}," ++
        "{path='src/b.py',line=3},{path='src/notes.txt',line=1}}}}); return r.text", true);
    try reference_success(receiver, "where \"no such file\": " ++
        "3 hits in 2 definitions (tree-sitter), 1 outside any\n");
    try reference_success(receiver, "Store.load (method) src/b.py:2-3\n  hits at line 3\n");
    try reference_success(receiver, "outside any definition:\nsrc/notes.txt:1: no such file");
    const cap_script = "text(where{text=\"o\", path=\"src\", max=1})";
    const capped = try project.run("cm-where", cap_script, true);
    try reference_success(capped, "more definitions (max= or path= narrows");
    const literal = try project.run("cm-where", "text(where{text=\"zzz nothing\"}); where{}", true);
    try testing.expect(literal.is_error);
    try reference_contains(literal.text, ":1:34: where: text is required");
    try reference_contains(literal.text, "no code ran");
    try testing.expect(std.mem.find(u8, literal.text, "No matches") == null);
    const dynamic_script = "local none = {}; text(where{text=\"zzz nothing\"}); where(none)";
    const dynamic = try project.run("cm-where", dynamic_script, true);
    try testing.expect(dynamic.is_error);
    try reference_contains(dynamic.text, "No matches");
    try reference_contains(dynamic.text, "where: text is required");
}

fn reference_explore_files(project: *ReferenceProject) !void {
    try project.write("src/a/a.odin", "package a\n\nadd_two :: proc(n: int) -> int {\n" ++
        "\treturn n * 2\n}\n");
    try project.write("src/a/a_test.odin", "package a\n\nuse :: proc() {\n\t_ = add_two(1)\n}\n");
}

// reference: src/agent_core/explore_test.odin:57
test "explore reference: the first search runs once per request and can be off" {
    const Pieces = @import("../harness/explore.zig").Pieces;
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try reference_explore_files(&project);
    for ([_]bool{ true, false }) |on| {
        try project.start();
        defer project.session.deinit();
        project.session.codemode.explore.pieces = if (on) Pieces.initOne(.first) else .empty;
        project.session.tools().request("Fix add_two so that it adds.");
        const rounds = 2;
        for (0..rounds) |round| {
            const result = try project.run("explore", "local r=tools.grep({pattern=\"add_two\"," ++
                "path=\"src\"},{structured=true}); text(#r.items); " ++
                "text(tools.grep{pattern=\"add_two\",path=\"src/a/a.odin\"})", false);
            try testing.expect(!result.is_error);
            try testing.expect(std.mem.startsWith(u8, result.text, "2\n"));
            const shown = on and round == 0;
            const ranges = std.mem.count(u8, result.text, "src/a/a.odin:3-5 ");
            try testing.expectEqual(@as(usize, @intFromBool(shown)), ranges);
            if (shown) {
                try reference_contains(result.text, " add_two (tests: src/a/a_test.odin)\n" ++
                    "3: add_two :: proc(n: int) -> int {");
                const occurrence =
                    "{id=\"u1\",op=\"occurrences\",path=\"src/a\",pattern=\"add_two\"}";
                try reference_contains(result.text, occurrence);
                const heading = "Definitions this request names";
                const definition = std.mem.find(u8, result.text, heading) orelse
                    return error.MissingDefinitions;
                // Single-file grep omits the path; the pinned index comparison uses -1.
                const grep = std.mem.find(u8, result.text, "a.odin:3:");
                const index: i64 = if (grep) |found| @intCast(found) else -1;
                try testing.expect(@as(i64, @intCast(definition)) > index);
            }
        }
        if (on) {
            project.session.tools().request("Now rename add_two.");
            const script = "text(tools.grep{pattern=\"x\",path=\"src\"})";
            const result = try project.run("explore", script, false);
            try reference_contains(result.text, "src/a/a.odin:3-5 ");
        }
    }
}

// reference: src/agent_core/explore_test.odin:120
test "explore reference: the result and guide give only one filled template" {
    const explore = @import("../harness/explore.zig");
    const Guide = @import("../agent/guide.zig");
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    const arena = project.memory.allocator();
    const cwd = try project.fixture.dir.realPathFileAlloc(testing.io, "repo", arena);
    try reference_explore_files(&project);
    for ([_]bool{ true, false }) |on| {
        try project.start();
        defer project.session.deinit();
        project.session.codemode.explore.pieces = if (on) explore.pieces_of("first") else .empty;
        project.session.tools().request("Fix add_two so that it adds.");
        const script = "text(tools.grep{pattern=\"add_two\",path=\"src\"})";
        const result = try project.run("c1", script, false);
        const next = "If you need the callers or the tests of these definitions before you act: " ++
            "this one call returns each line that names them";
        try testing.expectEqual(@as(usize, @intFromBool(on)), std.mem.count(u8, result.text, next));
        const nested = try arena.alloc(Guide.Call, result.nested.len);
        for (nested, result.nested) |*call, made| call.* = .{
            .name = made.name,
            .args = made.args_json,
            .text = made.text,
            .failed = made.failed,
            .refused = made.refused,
            .structured = made.structured,
            .created_plan = made.created_plan,
        };
        var guide: Guide = .init(testing.allocator);
        defer guide.deinit();
        guide.pieces = .initOne(.guide);
        const explored = std.mem.find(u8, result.text, explore.HEAD) != null;
        const line = try guide.turn(arena, .{ .io = testing.io, .cwd = cwd }, &.{.{
            .name = "codemode",
            .args = "{\"code\":\"x\"}",
            .text = result.text,
            .failed = result.is_error,
            .nested = nested,
        }}, explored);
        const occurrences = std.mem.find(u8, line, "op=\"occurrences\",pattern=\"add_two\"");
        try testing.expectEqual(!on, occurrences != null);
        if (on) {
            const expected = "[ymir guide] No change yet. Next: the remaining reads in one " ++
                "call. Edit when you can name the place, the existing code it reuses and " ++
                "the done check; for a question, answer from what you read.";
            try testing.expect(std.mem.startsWith(u8, line, expected));
        }
    }
}

const ReferenceSystem = struct {
    fn read(project: *ReferenceProject) ![]const u8 {
        return read_with_block(project, "");
    }

    fn read_with_block(project: *ReferenceProject, block: []const u8) ![]const u8 {
        const io = testing.io;
        const gpa = testing.allocator;
        const arena = project.memory.allocator();
        const fake = @import("../providers/fake.zig");
        const Native = @import("../agent/agent.zig");
        const Descriptor = @import("../providers/descriptor.zig").Descriptor;
        const replies = [_]fake.Reply{.{ .script = .{ .text = "done" } }};
        var provider = try fake.Server.init(io, 0, &replies);
        defer provider.deinit(io, gpa);
        var serving = try io.concurrent(fake.Server.serve, .{ &provider, io, gpa });
        defer serving.cancel(io) catch |err| std.log.debug("fake provider: {t}", .{err});
        var url_buffer: [64]u8 = undefined;
        const descriptor: Descriptor = .{
            .id = "fake",
            .base_url = provider.url(&url_buffer),
            .auth = .bearer,
            .wire = .chat,
            .flags = .{ .keepwarm = false },
        };
        var native: Native = .init(gpa, io, project.clock.clock(), .{
            .descriptor = &descriptor,
            .credential = .{ .secret = "test-key" },
            .model = "m",
            .session = "s_reference",
            .parts = .{
                .cwd = try project.fixture.dir.realPathFileAlloc(io, "repo", arena),
                .date = "2026-11-26",
            },
            .keepwarm = false,
        });
        defer native.deinit();
        native.tools = project.session.tools();
        try native.set_tooling_block(block);
        const agent = native.agent();
        try agent.prompt(.{ .text = "go" });
        const poll_count_max = 10_000;
        for (0..poll_count_max) |_| {
            const output = agent.next() orelse return error.MissingTurn;
            switch (output) {
                .done => break,
                .failure, .ended => return error.UnexpectedTurnEnd,
                .pending => try io.sleep(.fromMilliseconds(1), .awake),
                else => {},
            }
        } else return error.TurnTimeout;
        try serving.await(io);
        try testing.expectEqual(1, provider.bodies.items.len);
        const request = try std.json.parseFromSliceLeaky(
            std.json.Value,
            arena,
            provider.bodies.items[0],
            .{ .allocate = .alloc_always },
        );
        const messages = request.object.get("messages") orelse return error.MissingMessages;
        if (messages.array.items.len == 0) return error.MissingSystem;
        const system = messages.array.items[0].object;
        const role = system.get("role") orelse return error.MissingSystemRole;
        try testing.expectEqualStrings("system", role.string);
        const content = system.get("content") orelse return error.MissingSystemContent;
        return content.string;
    }
};

// reference: src/agent_core/explore_test.odin:38
test "explore reference: pieces do not change the prompt or tool catalog" {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    const arena = project.memory.allocator();
    const Snapshot = struct { system: []const u8, catalog: []const types.ToolSchema };
    var values: [2]Snapshot = undefined;
    for ([_]bool{ false, true }, &values) |on, *value| {
        try project.start();
        defer project.session.deinit();
        const explore = @import("../harness/explore.zig");
        project.session.codemode.explore.pieces = if (on) explore.pieces_of("all") else .empty;
        const catalog = project.session.tools().schemas();
        const copy = try arena.dupe(types.ToolSchema, catalog);
        for (copy) |*schema| {
            schema.name = try arena.dupe(u8, schema.name);
            schema.description = try arena.dupe(u8, schema.description);
            schema.schema = try arena.dupe(u8, schema.schema);
        }
        value.* = .{ .system = try ReferenceSystem.read(&project), .catalog = copy };
    }
    const off, const on = values;
    try testing.expectEqualStrings(off.system, on.system);
    try testing.expectEqual(off.catalog.len, on.catalog.len);
    for (off.catalog, on.catalog) |before, after| {
        try testing.expectEqualStrings(before.name, after.name);
        try testing.expectEqualStrings(before.description, after.description);
        try testing.expectEqualStrings(before.schema, after.schema);
    }
}

fn reference_finite_corpus(index: ?usize) !void {
    const cases = [_]struct { code: []const u8, edited: bool = false }{
        .{ .code = "local a=tools.read{path='input.txt'}; " ++
            "local b=tools.grep{pattern='alpha',path='input.txt'}; " ++
            "assert(string.find(a,'alpha',1,true)); assert(string.find(b,'alpha',1,true)); " ++
            "return 'ok'" },
        .{ .code = "local v=json.decode('[{\"n\":2},{\"n\":3}]'); " ++
            "local n=0; for _,x in ipairs(v) do n=n+x.n end; assert(n==5); return 'ok'" },
        .{
            .code = "local s=tools.read{path='input.txt'}; " ++
                "if string.find(s,'alpha',1,true) then " ++
                "tools.edit{path='input.txt',oldText='alpha',newText='ALPHA'} end; return 'ok'",
            .edited = true,
        },
        .{ .code = "local ok=pcall(function() tools.read{path='absent.txt'} end); " ++
            "assert(not ok); return 'ok'" },
    };
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.start();
    defer project.session.deinit();
    for (cases, 0..) |case, case_index| {
        if (index) |selected| {
            if (selected != case_index) continue;
        }
        try project.write("input.txt", "alpha\nbeta\n");
        // This fixture calls the evaluator without the agent's trace and result footer.
        const result = try @import("../codemode/codemode.zig").run(
            testing.allocator,
            project.memory.allocator(),
            project.session.codemode.catalog,
            case.code,
            .{ .stop = &project.stop, .io = testing.io },
        );
        try testing.expectEqualStrings("ok", result.text);
        try testing.expect(!result.failed);
        try testing.expectEqualStrings(
            if (case.edited) "ALPHA\nbeta\n" else "alpha\nbeta\n",
            try project.read("input.txt"),
        );
        try testing.expectError(error.FileNotFound, project.read("absent.txt"));
    }
}

// reference: src/agent_core/codemode_navigation_test.odin:15
test "codemode reference: missing read path spelling" {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.write("src/gui/app_md_view.odin", "package gui\n");
    try project.start();
    defer project.session.deinit();
    const arena = project.memory.allocator();
    const root = try project.fixture.dir.realPathFileAlloc(testing.io, "repo", arena);
    const missing = "src/gui/app_md_source.odin";
    for ([_]bool{ false, true }) |absolute| {
        const entered = if (absolute)
            try std.fs.path.join(arena, &.{ root, "./" ++ missing })
        else
            "./" ++ missing;
        const quoted = try std.json.Stringify.valueAlloc(arena, entered, .{});
        for ([_][]const u8{ "false", "true" }) |structured| {
            const code = try arena.print(
                "text(tools.read{{path=\"src/gui/app_md_view.odin\"}}); " ++
                    "tools.read({{path={s}}},{{structured={s}}}); " ++
                    "tools.read{{path=\"never.odin\"}}",
                .{ quoted, structured },
            );
            const result = try project.run("read-missing", code, false);
            try testing.expect(result.is_error);
            try reference_contains(result.text, "cannot read " ++ missing ++ ": ");
            try reference_contains(result.text, "Nearest folder that exists: src/gui.");
            try reference_contains(result.text, "Close names there: app_md_view.odin");
            try reference_contains(result.text, "\nsummary: call 2 failed (line 1): read " ++
                missing ++ "; 1 ok (1 read-only); 0 not run\ncalls[1]{n,status,tool,arg:raw}:" ++
                "\n  3,failed,read,never.odin");
            if (!absolute) try testing.expect(std.mem.find(u8, result.text, root) == null);
        }
    }
    const path = try std.fs.path.join(arena, &.{ root, "src/gui/app_md_view.odin" });
    const quoted = try std.json.Stringify.valueAlloc(arena, path, .{});
    const code = try arena.print(
        "text(tools.read({{path={s}, outline=true}},{{structured=true}}).path)",
        .{quoted},
    );
    const result = try project.run("read-outline", code, false);
    const got = std.mem.trim(u8, result.text, " \t\r\n");
    try testing.expectEqualStrings("src/gui/app_md_view.odin", got);
    try testing.expect(!result.is_error);
}

// reference: src/agent_core/tool_catalog_test.odin:232
test "codemode reference: structured scout tree" {
    var project: ReferenceProject = undefined;
    try project.init(.read_only);
    defer project.deinit();
    try project.write("src/visible.py", "def visible(): pass\n");
    try project.start();
    defer project.session.deinit();
    const code = "\n\tlocal r=tools.scout({path='src',mode='tree'}, {structured=true})\n" ++
        "\tassert(type(r.items)=='table' and #r.items==1)\n" ++
        "\tassert(r.items[1].path=='visible.py' and type(r.text)=='string')\n" ++
        "\treturn 'structured scout without a format argument'\n" ++
        "\t";
    const result = try project.run("scout-structured", code, false);
    try reference_success(result, "structured scout without a format argument");
}

// reference: src/agent_core/tool_catalog_test.odin:219
test "codemode reference: removed explore tool" {
    var project: ReferenceProject = undefined;
    try project.init(.read_only);
    defer project.deinit();
    try project.start();
    defer project.session.deinit();
    const direct = project.session.tools().run(project.memory.allocator(), .{
        .id = "",
        .name = "explore",
        .args_json = "{}",
    }, &project.stop);
    try reference_contains(direct.text, "no tool");
    try testing.expect(direct.is_error);
    const nested = try project.run("removed-explore", "return tools.explore{}", false);
    try testing.expect(nested.is_error);
}

// reference: src/agent_core/tool_catalog_test.odin:147
test "codemode reference: unknown helper fields" {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.write("a.txt", "alpha\n");
    var skills: SkillSession = .init(testing.allocator, testing.io, &.{});
    defer skills.deinit();
    try project.start_with(.{}, &skills, null);
    defer project.session.deinit();
    const code = "\n" ++
        "\t\tlocal function bad(f, args, want)\n" ++
        "\t\t\targs['bogus'] = 1\n" ++
        "\t\t\tlocal ok, err = pcall(f, args)\n" ++
        "\t\t\tassert(not ok and string.find(tostring(err), want, 1, true), tost" ++
        "ring(err))\n" ++
        "\t\tend\n" ++
        "\t\tbad(check, {paths={'a.txt'}}, 'check: unknown field bogus; fields:" ++
        " paths')\n" ++
        "\t\tbad(region, {path='a.txt', line=1}, 'region: unknown field bogus; " ++
        "fields: path, line, region')\n" ++
        "\t\tbad(wait_mail, {seconds=0}, 'wait_mail: unknown field bogus; field" ++
        "s: seconds, call, timeout')\n" ++
        "\t\tbad(tools.skill, {load='x'}, 'skill: unknown field bogus; fields: " ++
        "load, drop, select, deselect')\n" ++
        "\t\treturn 'unknown fields refused'\n" ++
        "\t";
    const result = try project.run("helper-unknown", code, true);
    try reference_success(result, "unknown fields refused");
}

// reference: src/agent_core/tool_catalog_test.odin:15-69; tool_catalog.odin:45,146-162
test "ledger nested bash catalog bytes" {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.start();
    defer project.session.deinit();
    const base = "Run bash -c in the project; capped output, timeout in seconds " ++
        "(default 120). background=true returns a job id at once; job=ID gives its state " ++
        "and output tail (status_only=true requires job and omits output reads/fields; " ++
        "kill=true still cancels), wait=N waits up to N s for its end, kill=true ends it. " ++
        "Jobs end with the session or a stop.";
    const suffix = " One command or project script; chains of grep, sed, cat, ls or git " ++
        "(;, &&, |) belong in codemode.";
    const script = "for _, tool in ipairs(TOOL_CATALOG) do " ++
        "if tool.name == 'bash' then return tool.description end end; error('missing bash')";
    const on = try project.run("catalog-on", script, true);
    try testing.expect(!on.is_error);
    try testing.expectEqualStrings(base ++ suffix, on.text);

    try project.session.describe(.{ .form = .main, .preferred = true });
    project.session.set_preferred(false);
    const off = try project.run("catalog-off", script, true);
    try testing.expect(!off.is_error);
    try testing.expectEqualStrings(base, off.text);
}

// reference: src/agent_core/tool_catalog_test.odin:174
test "codemode reference: native tool fields" {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.write("a.txt", "alpha\n");
    try project.start_with(.{ .outcome = .empty }, null, null);
    defer project.session.deinit();
    const code = "\n" ++
        "\t\tlocal f = 'bogus'\n" ++
        "\t\tlocal args = {path='a.txt'}; args[f] = 1\n" ++
        "\t\tlocal noted = tools.read(args)\n" ++
        "\t\tassert(string.find(noted, 'alpha', 1, true), noted)\n" ++
        "\t\tassert(string.find(noted, '(ignored unknown field bogus; fields: b" ++
        "ody, callees, callers', 1, true), noted)\n" ++
        "\t\tlocal plain = tools.read{path='a.txt'}\n" ++
        "\t\tassert(not string.find(plain, 'ignored unknown field', 1, true), p" ++
        "lain)\n" ++
        "\t\tlocal w = {path='b.txt', content='beta'}; w.mode = 'x'\n" ++
        "\t\tassert(string.find(tools.write(w), '(ignored unknown field mode; f" ++
        "ields: content, path)', 1, true))\n" ++
        "\t\tlocal ok, err = pcall(tools.edit, {oldText='alpha', newText='gamma" ++
        "'})\n" ++
        "\t\tassert(not ok and string.find(err, 'edit: path is required; fields" ++
        ": edits, newText, oldText, path', 1, true), err)\n" ++
        "\t\tassert(string.find(tools.read{path='a.txt'}, 'alpha', 1, true))\n" ++
        "\t\tlocal typo = {pth='a.txt', oldText='alpha', newText='delta'}\n" ++
        "\t\tassert(string.find(tools.edit(typo), '(took pth as path)', 1, true))\n" ++
        "\t\tlocal s = {path='.'}; s[f] = 1\n" ++
        "\t\tok, err = pcall(tools.scout, s)\n" ++
        "\t\tassert(not ok and string.find(err, 'unknown scout control: bogus'," ++
        " 1, true), err)\n" ++
        "\t\treturn 'native fields checked'\n" ++
        "\t";
    const result = try project.run("native-fields", code, true);
    try reference_success(result, "native fields checked");
    try testing.expectEqualStrings("delta\n", try project.read("a.txt"));
    try testing.expectEqualStrings("beta", try project.read("b.txt"));
    const arena = project.memory.allocator();
    const exposed = try project.run("native-fields", "return json.encode(TOOL_CATALOG)", true);
    try testing.expect(!exposed.is_error);
    const items = try std.json.parseFromSliceLeaky(std.json.Value, arena, exposed.text, .{});
    try testing.expect(items == .array);
    try testing.expect(items.array.items.len > 0);
    for (items.array.items) |item| {
        try testing.expect(item == .object);
        const name = item.object.get("name") orelse return error.MissingName;
        const checked = item.object.get("fields") orelse return error.MissingFields;
        try testing.expect(name == .string);
        try testing.expect(checked == .bool);
        const kind = harness_catalog.kind_of(name.string);
        try testing.expectEqual(kind != null, checked.bool);
    }
}

// reference: src/agent_core/codemode_navigation_test.odin:167
test "codemode reference: missing read recovery and lock" {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.fixture.dir.createDirPath(testing.io, "repo/.git");
    try project.fixture.dir.createDirPath(testing.io, "repo/local");
    try project.write(
        "remote.odin",
        "package p\nRemote :: proc() -> int { return 7654 }\n",
    );
    try project.start();
    defer project.session.deinit();
    const recover = "\n" ++
        "local r=tools.read({path='local/guess.odin',symbol='Remote'},{structur" ++
        "ed=true})\n" ++
        "assert(r.recovery.missing_path=='local/guess.odin')\n" ++
        "assert(r.items[1].path=='remote.odin' and string.find(r.items[1].text," ++
        "'7654',1,true))\n" ++
        "local t=tools.read{path='local/guess.odin',symbol='Remote'}\n" ++
        "assert(string.find(t,'does not exist',1,true) and string.find(t,'remot" ++
        "e.odin',1,true))\n" ++
        "text('recovery-script-continued')\n";
    try reference_success(
        try project.run("recover-read", recover, false),
        "recovery-script-continued",
    );
    const arena = project.memory.allocator();
    const remote = try project.fixture.dir.realPathFileAlloc(testing.io, "repo/remote.odin", arena);
    project.gate.resolver.secrets = .{ .items = &.{.{ .path = remote, .tree = false }} };
    const locked = "\n" ++
        "local ok,why=pcall(tools.read,{path='local/guess.odin',symbol='Remote'})\n" ++
        "assert(not ok and string.find(why,'recovery search',1,true) and string" ++
        ".find(why,'blocked',1,true),why)\n" ++
        "assert(not string.find(why,'7654',1,true))\n" ++
        "text('recovery-scope-locked')\n";
    try reference_success(try project.run("lock-recovery", locked, false), "recovery-scope-locked");
}

// reference: src/agent_core/codemode_navigation_test.odin:214
test "codemode reference: real OLS definition after edit" {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    const arena = project.memory.allocator();
    const path = try testing.environ.getAlloc(arena, "PATH");
    const config_module = @import("../lsp/config.zig");
    const ols = try config_module.find_program(arena, testing.io, path, "ols") orelse {
        std.debug.print("Not checked: real OLS freshness; OLS is not installed\n", .{});
        return error.SkipZigTest;
    };
    try project.write("input.odin", "package fixture\n\n" ++
        "Foo :: proc() -> int { return 11 }\nUse :: proc() -> int { return Foo() }\n");
    const config = try std.json.Stringify.valueAlloc(arena, .{
        .servers = .{.{ .id = "ols", .enabled = true, .include = .{"*.odin"}, .command = .{ols} }},
    }, .{});
    try project.write(".ymir/checks.json", config);
    const table = try languages.merge(arena, &.{languages.DEFAULT_JSON});
    try project.start_with(.{ .path = path }, null, null);
    defer project.session.deinit();
    project.session.set_table(&table);
    const code = "\n" ++
        "local before=tools.lsp{action='definition',path='input.odin',line=4,co" ++
        "lumn=31}\n" ++
        "assert(outcome().outcome=='Found',before)\n" ++
        "assert(string.find(before,'return 11',1,true),before)\n" ++
        "tools.edit{path='input.odin',oldText='return 11',newText='return 22'}\n" ++
        "local after=tools.lsp{action='definition',path='input.odin',line=4,col" ++
        "umn=31}\n" ++
        "assert(outcome().outcome=='Found',after)\n" ++
        "assert(string.find(after,'return 22',1,true),after)\n" ++
        "assert(not string.find(after,'return 11',1,true),after)\n" ++
        "text('real-ols-fresh-definition')\n";
    try reference_success(
        try project.run("real-ols-fresh", code, false),
        "real-ols-fresh-definition",
    );
}

// reference: src/agent_core/code_test.odin:15
test "reference: bash changes from below the repository root close the open document" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var project: ReferenceProject = undefined;
    try project.init_at(.auto, "sub");
    defer project.deinit();
    const io = testing.io;
    const arena = project.memory.allocator();
    const path_env = try testing.environ.getAlloc(arena, "PATH");
    const config = @import("../lsp/config.zig");
    // skip: missing ols language server on PATH.
    if (try config.find_program(arena, io, path_env, "ols") == null) return error.SkipZigTest;
    try project.write("target.odin", "package sample\nhelper :: proc() {}\n");
    // A real index lets native bash report the deletion instead of fabricating a trailer.
    const init = "{\"command\":\"git -C .. init -q && git -C .. add -- target.odin\"}";
    const setup = project.harness.run(arena, .bash, init, false, &project.stop, .direct);
    errdefer std.debug.print("Git fixture: {s}\n", .{setup.text});
    try testing.expect(!setup.failed);
    const table = try languages.merge(arena, &.{languages.DEFAULT_JSON});
    try project.start_with(.{ .path = path_env }, null, null);
    defer project.session.deinit();
    project.session.set_table(&table);
    const tools = project.session.tools();
    const nav = tools.run(arena, .{
        .id = "c0",
        .name = "lsp",
        .args_json = "{\"action\":\"symbols\",\"path\":\"../target.odin\"}",
    }, &project.stop);
    errdefer std.debug.print("Symbols: {s}\n", .{nav.text});
    try testing.expect(!nav.is_error);
    const sessions = project.session.client.sessions.items;
    try testing.expect(sessions.len > 0);
    const path = try project.fixture.dir.realPathFileAlloc(io, "repo/target.odin", arena);
    const uri = try lsp_client.uri_of(arena, path);
    try testing.expect(sessions[0].docs.items.len > 0);
    try testing.expectEqualStrings(uri, sessions[0].docs.items[0].uri);
    const bash = tools.run(arena, .{
        .id = "c1",
        .name = "bash",
        .args_json = "{\"command\":\"rm ../target.odin\"}",
    }, &project.stop);
    errdefer std.debug.print("Bash: {s}\n{s}\n", .{ bash.text, bash.details });
    try testing.expect(!bash.is_error);
    try testing.expect(std.mem.find(u8, bash.text, "[changed: target.odin]") != null);
    const after = project.session.client.sessions.items;
    try testing.expect(after.len > 0);
    for (after[0].docs.items) |doc| try testing.expect(!std.mem.eql(u8, uri, doc.uri));
}

// reference: src/agent_core/code_test.odin:44
test "reference: a read clears its format note during a running check" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    const io = testing.io;
    const arena = project.memory.allocator();
    try project.write("a.go", "package a\nvar b=1\n");
    try project.write("busy.txt", "busy\n");
    try project.write("gofmt", "#!/bin/sh\nprintf 'package a\\nvar b = 1\\n'\n");
    const repo_path = try project.fixture.dir.realPathFileAlloc(io, "repo", arena);
    const ready_fifo = try arena.printSentinel("{s}/ready_fifo", .{repo_path}, 0);
    const release_fifo = try arena.printSentinel("{s}/release_fifo", .{repo_path}, 0);
    try testing.expectEqual(@as(c_int, 0), test_mkfifo(ready_fifo, 0o600));
    try testing.expectEqual(@as(c_int, 0), test_mkfifo(release_fifo, 0o600));
    const ready_fd = std.c.open(ready_fifo, .{
        .ACCMODE = .RDWR,
        .NONBLOCK = true,
        .CLOEXEC = true,
    });
    if (ready_fd < 0) return error.FifoOpenFailed;
    defer _ = std.c.close(ready_fd);
    const release_fd = std.c.open(release_fifo, .{
        .ACCMODE = .RDWR,
        .NONBLOCK = true,
        .CLOEXEC = true,
    });
    if (release_fd < 0) return error.FifoOpenFailed;
    defer _ = std.c.close(release_fd);
    try project.write("busy.sh",
        \\echo ok > ready_fifo
        \\read _ < release_fifo
    );
    const chmod = "{\"command\":\"chmod 700 gofmt\"}";
    const setup = project.harness.run(arena, .bash, chmod, false, &project.stop, .direct);
    try testing.expect(!setup.failed);
    const path = try project.fixture.dir.realPathFileAlloc(io, "repo/gofmt", arena);
    const config = try std.json.Stringify.valueAlloc(arena, .{ .checks = .{
        .{
            .id = "go",
            .include = .{"*.go"},
            .run = .{"/usr/bin/true"},
            .format = .{path},
            .format_on = true,
            .per = "file",
        },
        .{
            .id = "busy",
            .include = .{"busy.txt"},
            .run = .{ "/bin/sh", "busy.sh" },
            .per = "file",
        },
    } }, .{});
    try project.write(".ymir/checks.json", config);
    try project.start();
    defer project.session.deinit();
    const tools = project.session.tools();
    const formatted = tools.run(arena, .{
        .id = "c0",
        .name = "check",
        .args_json = "{\"paths\":[\"a.go\"]}",
    }, &project.stop);
    errdefer std.debug.print("Formatter check: {s}\n", .{formatted.text});
    try testing.expect(!formatted.is_error);
    try testing.expectEqualStrings("package a\nvar b = 1\n", try project.read("a.go"));
    try testing.expectEqual(1, project.session.check_catalog.notes.count());

    var busy_memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer busy_memory.deinit();
    var busy_done: Io.Event = .unset;
    var busy = try io.concurrent(reference_tool_until, .{
        tools,         busy_memory.allocator(),
        tools_module.Call{
            .id = "c1",
            .name = "check",
            .args_json = "{\"paths\":[\"busy.txt\"]}",
        },
        &project.stop, &busy_done,
    });
    defer _ = busy.await(io);
    defer project.stop.store(true, .release);
    var ready_pfd = [1]std.c.pollfd{.{
        .fd = ready_fd,
        .events = std.c.POLL.IN,
        .revents = 0,
    }};
    if (std.c.poll(&ready_pfd, 1, 5_000) <= 0) return error.CheckDidNotStart;
    var ready_buf: [16]u8 = undefined;
    _ = std.c.read(ready_fd, &ready_buf, ready_buf.len);

    var read_memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer read_memory.deinit();
    var read_done: Io.Event = .unset;
    var read_call = try io.concurrent(reference_tool_until, .{
        tools,         read_memory.allocator(),
        tools_module.Call{
            .id = "c2",
            .name = "read",
            .args_json = "{\"path\":\"a.go\"}",
        },
        &project.stop, &read_done,
    });
    defer _ = read_call.await(io);
    const READ_TIMEOUT_S = 2;
    const finished = read_done.waitTimeout(io, .{ .duration = .{
        .raw = .fromSeconds(READ_TIMEOUT_S),
        .clock = .awake,
    } });
    const ran_while_busy = !busy_done.isSet();
    const go = "go\n";
    _ = std.c.write(release_fd, go, go.len);
    const read = read_call.await(io);
    const checked = busy.await(io);
    try finished;
    try testing.expect(ran_while_busy);
    try testing.expect(!checked.is_error);
    try testing.expect(!read.is_error);
    errdefer std.debug.print("Read: {s}\n", .{read.text});
    try testing.expect(std.mem.find(u8, read.text, "1\tpackage a\n") != null);
    try testing.expectEqual(0, project.session.check_catalog.notes.count());
}

fn reference_tool_until(
    tools: Tools,
    arena: Allocator,
    call: tools_module.Call,
    stop: *const std.atomic.Value(bool),
    event: *Io.Event,
) tools_module.Result {
    defer event.set(testing.io);
    return tools.run(arena, call, stop);
}

// reference: src/agent_core/codemode_test.odin:93
test "codemode reference: finite corpus" {
    try reference_finite_corpus(null);
}

// reference: src/agent_core/codemode_test.odin:108
test "codemode reference: finite corpus conditional edit" {
    try reference_finite_corpus(2);
}

// reference: src/agent_core/codemode_test.odin:100
test "codemode reference: finite corpus read and grep" {
    try reference_finite_corpus(0);
}

// reference: src/agent_core/codemode_test.odin:104
test "codemode reference: finite corpus JSON" {
    try reference_finite_corpus(1);
}

// reference: src/agent_core/codemode_test.odin:112
test "codemode reference: finite corpus caught failure" {
    try reference_finite_corpus(3);
}

// reference: src/agent_core/scout_query_acceptance_test.odin:33
test "scout reference: normal codemode acceptance" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try write_scout_fixture(&project);
    try project.start_with_session("scout-query-acceptance");
    defer project.session.deinit();
    const result = try project.run(
        "scout-query-acceptance",
        @embedFile("testdata/scout_query/acceptance.lua"),
        false,
    );
    try project.write("acceptance-receipt.jsonl", result.text);
    try reference_success(result, "scout-query-normal-acceptance");
}

// reference: src/agent_core/scout_host_test.odin:44
test "ledger harness reference: scout admits a configured library root" {
    var project: ReferenceProject = undefined;
    try project.init(.read_only);
    defer project.deinit();
    try project.fixture.dir.createDirPath(testing.io, "lib/fmt");
    try project.fixture.dir.writeFile(testing.io, .{
        .sub_path = "lib/fmt/fmt.odin",
        .data = "package fmt\n\nshout :: proc() {}\n",
    });
    try project.write("main.odin", "package main\n");
    try project.write(".ymir/roots.json", "{\"roots\": {\"lib\": \"../lib\"}}");
    try project.start();
    defer project.session.deinit();
    const result = try project.session.scout.call(project.memory.allocator(),
        \\{"path":"lib:","queries":[{"id":"s","op":"symbols","symbol":"shout"}]}
    , false);
    errdefer std.debug.print("{s}\n", .{result.text});
    try testing.expect(!result.failed);
    try reference_contains(result.text, "lib:fmt/fmt.odin");
}

// reference: src/agent_core/scout_host_test.odin:14
test "ledger harness reference: scout honors ignores in a checkout under home" {
    var project: ReferenceProject = undefined;
    try project.init(.read_only);
    defer project.deinit();
    const arena = project.memory.allocator();
    const home = try project.fixture.dir.realPathFileAlloc(testing.io, ".", arena);
    var policy = try Policy.load(testing.allocator, &.{}, .{
        .workspace = project.harness.context.root,
        .project = project.harness.context.root,
        .home = home,
    });
    policy.mode = .read_only;
    project.gate.put(policy, false);
    try project.write(".git/HEAD", "ref: refs/heads/main\n");
    try project.write(".gitignore", "hidden.py\n");
    try project.write("hidden.py", "def hidden(): pass\n");
    try project.write("visible.py", "def visible(): pass\n");
    try project.start();
    defer project.session.deinit();
    try testing.expect((try project.gate.scout_read_refusal(arena, home)).len > 0);
    const result = try project.session.scout.call(arena,
        \\{"mode":"tree","depth":2,"json":true}
    , false);
    errdefer std.debug.print("{s}\n", .{result.text});
    try testing.expect(!result.failed);
    try reference_contains(result.text, "\"path\":\"visible.py\"");
    try testing.expect(std.mem.find(u8, result.text, "\"path\":\"hidden.py\"") == null);
    try testing.expect(std.mem.find(u8, result.text, "\"scan_partial\":true") == null);
}

// reference: src/agent_core/scout_watch_test.odin:126
test "ledger harness reference: a refused watch refresh keeps the pending result" {
    var project: ReferenceProject = undefined;
    try project.init(.full);
    defer project.deinit();
    try project.start();
    defer project.session.deinit();
    const arena = project.memory.allocator();
    const request = "{\"watch\":true}";
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, request, .{});
    const key = (try scout_tool.Watches.key(arena, project.harness.context.root, value)) orelse
        return error.MissingWatchKey;
    const watches = &project.session.watches;
    try watches.capture(key, request, false, "previous");
    const gate: @import("agent.zig").Gate = .{ .check_fn = struct {
        fn check(_: ?*anyopaque, _: @import("agent.zig").ToolCall) @import("agent.zig").GateResult {
            return .{ .deny = "scout refused" };
        }
    }.check };
    watches.folded();
    const notices = try project.session.scout.refresh(arena, gate, &project.stop);
    try testing.expectEqual(0, notices.len);
    try testing.expectEqualStrings("previous", watches.items[0].body);
    try testing.expect(watches.items[0].pending);
}

/// One native turn of `native` on its fake provider, to its end.
fn watch_turn(native: *ScoutTestProvider.Native) !void {
    const agent = native.agent();
    try agent.prompt(.{ .text = "go" });
    const poll_count_max = 30_000;
    for (0..poll_count_max) |_| {
        const output = agent.next() orelse return error.MissingTurn;
        switch (output) {
            .done => return,
            .failure, .ended => return error.UnexpectedTurnEnd,
            .pending => try Io.sleep(testing.io, .fromMilliseconds(1), .awake),
            else => {},
        }
    }
    return error.TurnTimeout;
}

/// The history messages that are a scout watch notice.
fn watch_notices(native: *ScoutTestProvider.Native) u32 {
    var count: u32 = 0;
    for (native.history.items()) |message| for (message.blocks) |block| {
        if (block == .text and std.mem.startsWith(u8, block.text, "[scout watch result]")) {
            count += 1;
        }
    };
    return count;
}

/// The text blocks of `messages`, joined.
fn watch_history_text(
    arena: Allocator,
    messages: []const @import("../providers/types.zig").Message,
) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (messages) |message| for (message.blocks) |block| {
        if (block == .text) try out.appendSlice(arena, block.text);
    };
    return out.items;
}

/// The system message of the provider request `index`, as JSON text.
fn watch_system(arena: Allocator, provider: *ScoutTestProvider, index: usize) ![]const u8 {
    const body = provider.server.bodies.items[index];
    const request = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{
        .allocate = .alloc_always,
    });
    const messages = request.object.get("messages") orelse return error.MissingMessages;
    if (messages.array.items.len == 0) return error.MissingSystem;
    return std.json.Stringify.valueAlloc(arena, messages.array.items[0], .{});
}

// reference: src/agent_core/scout_watch_test.odin:63
test "reference scout watch: a request takes one changed result; a fold resends it once" {
    const io = testing.io;
    var project: ReferenceProject = undefined;
    try project.init_at(.full, "source");
    defer project.deinit();
    const arena = project.memory.allocator();
    try project.write("source/map.odin", "package sample\nAlpha :: struct {value: int}\n");
    try project.start_with_session("watch");
    defer project.session.deinit();
    const watched = project.session.tools().run(arena, .{
        .id = "map",
        .name = "scout",
        .args_json = "{\"watch\":true}",
    }, &project.stop);
    errdefer std.debug.print("watch:\n{s}\n", .{watched.text});
    try testing.expect(!watched.is_error);
    try testing.expectEqual(1, project.session.watches.count);
    var provider: ScoutTestProvider = undefined;
    try provider.start(&project, &.{
        .{ .script = .{ .text = "unchanged" } },
        .{ .script = .{ .text = "changed" } },
        .{ .script = .{ .text = "again" } },
        .{ .script = .{ .text = "Synthetic summary." } },
        .{ .script = .{ .text = "after fold" } },
        .{ .script = .{ .text = "after fold again" } },
        .{ .script = .{ .tool_name = "scout", .tool = "x", .tool_args = "{\"watch\":false}" } },
        .{ .script = .{ .text = "refused" } },
        .{ .script = .{ .text = "stopped" } },
    });
    defer provider.close();
    const native = &provider.native;
    try native.history.append_text(.user, "Synthetic task.");
    // An unchanged source adds nothing.
    try watch_turn(native);
    try testing.expectEqual(0, watch_notices(native));
    const initial_count = native.history.items().len;
    const old = try watch_history_text(arena, native.history.items());
    const prefix = try watch_system(arena, &provider, 0);
    // A changed source appends one notice; the prefix and the earlier messages stay.
    try project.write("source/map.odin", "package sample\nBeta :: struct {value: int}\n");
    try watch_turn(native);
    try testing.expectEqual(1, watch_notices(native));
    try testing.expectEqualStrings(prefix, try watch_system(arena, &provider, 1));
    const items = native.history.items();
    try reference_contains(try watch_history_text(arena, items[initial_count..]), "Beta");
    try testing.expectEqualStrings(old, try watch_history_text(arena, items[0..initial_count]));
    try watch_turn(native);
    try testing.expectEqual(1, watch_notices(native));
    // An ordinary successful fold marks one resend, not a persistent reminder.
    const fold_at = native.fold_at.load(.acquire);
    native.set_fold_at(1);
    try testing.expect((try native.agent().compact(arena)) == .changed);
    try testing.expectEqual(1, native.folds);
    native.set_fold_at(fold_at);
    const folded = watch_notices(native);
    try watch_turn(native);
    try testing.expectEqual(folded + 1, watch_notices(native));
    try watch_turn(native);
    try testing.expectEqual(folded + 1, watch_notices(native));
    // A refusal still blocks a stop; the ordinary gate is not bypassed.
    const gate_types = @import("agent.zig");
    native.gate = .{ .check_fn = struct {
        fn check(_: ?*anyopaque, _: gate_types.ToolCall) gate_types.GateResult {
            return .{ .deny = "scout refused" };
        }
    }.check };
    try watch_turn(native);
    try testing.expectEqual(1, project.session.watches.count);
    const refused = refused: {
        for (native.history.items()) |message| for (message.blocks) |block| {
            if (block != .tool_result) continue;
            for (block.tool_result.parts) |part| {
                if (part != .text) continue;
                if (std.mem.find(u8, part.text, "scout refused") != null) break :refused true;
            }
        };
        break :refused false;
    };
    try testing.expect(refused);
    native.gate = project.gate.agent_gate();
    // A local stop does not open the source, even when the watched folder is gone.
    try project.fixture.dir.rename("repo/source", project.fixture.dir, "repo/moved", io);
    const stop = try project.run("stop", "return tools.scout{path='./',watch=false}", false);
    errdefer std.debug.print("stop:\n{s}\n", .{stop.text});
    try testing.expect(!stop.is_error);
    try testing.expectEqual(0, project.session.watches.count);
    try project.fixture.dir.rename("repo/moved", project.fixture.dir, "repo/source", io);
    const stopped = native.history.items().len;
    try project.write("source/map.odin", "package sample\nGamma :: struct {}\n");
    try watch_turn(native);
    try testing.expectEqual(folded + 1, watch_notices(native));
    try testing.expectEqual(stopped + 2, native.history.items().len);
}

// reference: src/agent_core/scout_evidence_fold_test.odin:12
test "ledger harness reference: a fold carries only shown scout evidence" {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try write_scout_fixture(&project);
    try project.start_with_session("scout-evidence-fold");
    defer project.session.deinit();
    const arena = project.memory.allocator();
    const result = try project.run("scout-evidence",
        \\text(tools.scout{path='src',queries={{id='o',op='occurrences',pattern='package'}}})
    , false);
    try testing.expect(!result.is_error);
    const start = std.mem.find(u8, result.text, "Evidence ") orelse return error.MissingEvidence;
    const id = std.mem.sliceTo(result.text[start + "Evidence ".len ..], ' ');
    const Message = @import("../providers/types.zig").Message;
    const fold_scout = @import("../agent/fold_scout.zig");
    const store = &project.session.recalls;
    var opts: fold_scout.Options = .{
        .session = "scout-evidence-fold",
        .root = project.harness.context.root,
        .now_ms = project.session.scout.now_ms(),
    };
    const quiet: Message = .{ .role = .user, .blocks = &.{.{ .text = "no scout here" }} };
    opts.run = &.{quiet};
    try testing.expectEqualStrings("", try fold_scout.recovery(arena, store, opts));
    opts.run = &.{.{ .role = .user, .blocks = &.{.{ .text = result.text }} }};
    try testing.expectEqualStrings("", try fold_scout.recovery(arena, store, opts));
    opts.run = &.{ quiet, .{ .role = .user, .blocks = &.{.{ .tool_result = .{
        .call_id = "scout-evidence",
        .parts = &.{.{ .text = result.text }},
    } }} } };
    const note = try fold_scout.recovery(arena, store, opts);
    const line = try arena.print("the fold dropped scout context {s} (scope: src); " ++
        "recall it with tools.scout{{recall=\"{s}\"}}", .{ id, id });
    try reference_contains(note, line);
    try testing.expectEqual(1, std.mem.count(u8, note, "Hint: "));
    const run = opts.run;
    opts.run = &.{};
    opts.previous = note;
    try reference_contains(try fold_scout.recovery(arena, store, opts), line);
    opts.previous = "";
    opts.run = run;
    opts.session = "other";
    const other = try fold_scout.recovery(arena, store, opts);
    try testing.expect(std.mem.find(u8, other, "scout context") == null);
}

// reference: src/agent_core/worker_scout_stop_test.odin:10
test "ledger harness reference: worker stop needs no source" {
    var project: ReferenceProject = undefined;
    try project.init(.read_only);
    defer project.deinit();
    try project.start();
    defer project.session.deinit();
    const arena = project.memory.allocator();
    const watches = &project.session.watches;
    const paths = "\"paths\":[\"missing-source\",\"missing-second\"]";
    const start = "{" ++ paths ++ ",\"watch\":true}";
    const request = try std.json.parseFromSliceLeaky(std.json.Value, arena, start, .{});
    const key = (try scout_tool.Watches.key(arena, project.harness.context.root, request)) orelse
        return error.MissingWatchKey;
    try watches.capture(key, start, false, "retained local data");
    const worker = @import("../workers/start_scout.zig");
    const Agent = @import("agent.zig");
    const refusal: Agent.Gate = .{ .check_fn = struct {
        fn check(_: ?*anyopaque, _: Agent.ToolCall) Agent.GateResult {
            return .{ .deny = "scout refused" };
        }
    }.check };
    const stop = "[{\"recipe\":{" ++ paths ++ ",\"watch\":false}}]";
    const refused: worker.Context = .{ .scout = &project.session.scout, .gate = refusal };
    _ = try worker.receive_bounded(arena, refused, stop, "", 0);
    try testing.expectEqual(1, watches.count);
    const notice = try worker.receive_bounded(arena, .{
        .scout = &project.session.scout,
        .gate = project.gate.agent_gate(),
    }, stop, "", 0);
    try testing.expectEqual(0, watches.count);
    try reference_contains(notice, "scout watch stopped");
    try testing.expectEqual(0, project.session.servers.count());
}

// reference: src/agent_core/scout_clone_test.odin:15
test "reference scout: clone evidence into a worker session" {
    const worker = @import("../workers/start_scout.zig");
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.write("src/a.odin", "package a\nalpha :: proc() -> int {return 7}\n");
    try project.start_with_session("clone-parent");
    defer project.session.deinit();
    const arena = project.memory.allocator();
    const sender: worker.Context = .{
        .scout = &project.session.scout,
        .gate = project.gate.agent_gate(),
    };
    const first = try sender.scout.call(arena, try clone_fixture_args(arena, "alpha"), false);
    try testing.expect(!first.failed);
    const id = try clone_evidence_id(first.text);
    for ([_]struct { []const u8, []const u8 }{
        .{ "[{\"clone\":\"s1\",\"evidence\":\"forged\"}]", "only clone=\"<scout id>\"" },
        .{ "[{\"clone\":\"s9-zz\"}]", "unknown or expired scout id" },
    }) |case| {
        const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, case[0], .{});
        const refused = try worker.prepare(arena, sender, value, null, "");
        try testing.expect(refused.failed);
        try reference_contains(refused.text, case[1]);
    }
    const seed = try worker.prepare(arena, sender, try clone_selection(arena, id), null, "");
    try testing.expect(!seed.failed);
    try reference_contains(seed.text, "return 7");
    var receiver_store: RecallStore = .init(testing.allocator, "wk".*);
    defer receiver_store.deinit();
    var receiver_scout = project.session.scout;
    receiver_scout.store = &receiver_store;
    receiver_scout.session = "clone-worker";
    const receiver: worker.Context = .{ .scout = &receiver_scout, .gate = sender.gate };
    const notice = try worker.receive_bounded(arena, receiver, seed.text, "", 0);
    try reference_contains(notice, try arena.print(
        "(scope: src; clone of parent {s}, not rerun)",
        .{id},
    ));
    try reference_contains(notice, "Evidence s1-");
    try reference_contains(notice, "Source: unchanged since (1 file checked).");
    try reference_contains(notice, "return 7");
    try project.write("src/a.odin", "package a\nalpha :: proc() -> int {return 8}\n");
    const recall_args = try std.json.Stringify.valueAlloc(arena, .{
        .recall = try clone_evidence_id(notice),
    }, .{});
    const recall = try receiver_scout.call(arena, recall_args, false);
    try testing.expect(!recall.failed);
    try reference_contains(recall.text, "changed or unreadable since: src/a.odin");
    try reference_contains(recall.text, "return 7");
    try reference_contains(recall.text, try arena.print("clone of parent {s}", .{id}));

    const padding: [9000]u8 = @splat('y');
    try project.write("src/big.odin", "package a\nbig :: proc() {\n /* " ++ padding ++ " */\n}\n");
    const large = try sender.scout.call(arena, try clone_fixture_args(arena, "big"), false);
    const big = try clone_selection(arena, try clone_evidence_id(large.text));
    const too_large = try worker.prepare(arena, sender, big, null, "");
    try testing.expect(too_large.failed);
    try reference_contains(too_large.text, "scout clones encode to");
    try reference_contains(too_large.text, "clone a narrower result");

    for ([_][]const u8{ "../outside", "~/home.txt", "/abs", "src/a.odin" }) |path| {
        const wire = try std.json.Stringify.valueAlloc(arena, .{.{ .clone = RecallStore.Record{
            .short = "s1-ab",
            .text = "x",
            .scope = "src",
            .roots = &.{"src"},
            .files = &.{.{ .path = path, .version = 1 }},
        } }}, .{});
        const received = try worker.receive_bounded(arena, receiver, wire, "", 0);
        try testing.expectEqual(
            std.mem.eql(u8, path, "src/a.odin"),
            std.mem.find(u8, received, "clone of parent s1-ab, not rerun") != null,
        );
    }
}

fn clone_fixture_args(arena: Allocator, symbol: []const u8) Allocator.Error![]const u8 {
    return arena.print(
        "{{\"path\":\"src\",\"queries\":[" ++
            "{{\"id\":\"s\",\"op\":\"symbols\",\"symbol\":\"{s}\"}}," ++
            "{{\"id\":\"b\",\"op\":\"body\",\"from\":\"s\"}}],\"view\":\"full\"}}",
        .{symbol},
    );
}

fn clone_selection(arena: Allocator, id: []const u8) !std.json.Value {
    const selection = try std.json.Stringify.valueAlloc(arena, .{.{ .clone = id }}, .{});
    return std.json.parseFromSliceLeaky(std.json.Value, arena, selection, .{});
}

fn clone_evidence_id(body: []const u8) error{MissingEvidence}![]const u8 {
    const prefix = "Evidence ";
    const start = std.mem.find(u8, body, prefix) orelse return error.MissingEvidence;
    return std.mem.sliceTo(body[start + prefix.len ..], ' ');
}

// reference: src/agent_core/worker_scout_bounds_test.odin:109
test "reference worker scout: receiver cannot see denied source" {
    const worker = @import("../workers/start_scout.zig");
    var project: ReferenceProject = undefined;
    try project.init(.read_only);
    defer project.deinit();
    try project.write(
        ".ymir/session.db/never.py",
        "def Denied_Receiver_Fact(): return 'source sentinel'\n",
    );
    try project.start_with_session("yw_denied");
    defer project.session.deinit();
    const arena = project.memory.allocator();
    const path = try arena.print("{s}/.ymir/session.db", .{project.harness.context.root});
    try testing.expect((try project.gate.scout_read_refusal(arena, path)).len > 0);
    const selection = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\[ {"path":".ymir/session.db","watch":true} ]
    , .{});
    const seed = try worker.prepare(arena, null, selection, null, "");
    try testing.expect(!seed.failed);
    const body = try worker.receive_bounded(arena, .{
        .scout = &project.session.scout,
        .gate = project.gate.agent_gate(),
    }, seed.text, "", 0);
    try testing.expectEqual(0, project.session.watches.count);
    try testing.expectEqual(1, std.mem.count(u8, body, "<scout_map>"));
    for ([_][]const u8{ "Denied_Receiver_Fact", "source sentinel", "never.py" }) |fact| {
        try testing.expect(std.mem.find(u8, body, fact) == null);
    }
    try reference_contains(body, "scout blocked");
}

// reference: src/agent_core/scout_evidence_fold_test.odin:52
test "ledger harness reference: a fold keeps scout evidence still shown by a clone" {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try write_scout_fixture(&project);
    const session = "scout-evidence-fold-clone";
    try project.start_with_session(session);
    defer project.session.deinit();
    const arena = project.memory.allocator();
    const result = try project.run("scout-evidence",
        \\text(tools.scout{path='src',queries={{id='o',op='occurrences',pattern='package'}}})
    , false);
    try testing.expect(!result.is_error);
    const prefix = "Evidence ";
    const start = std.mem.find(u8, result.text, prefix) orelse return error.MissingEvidence;
    const id = std.mem.sliceTo(result.text[start + prefix.len ..], ' ');
    const worker = @import("../workers/start_scout.zig");
    const context: worker.Context = .{ .scout = &project.session.scout, .gate = .none };
    const bytes = try std.json.Stringify.valueAlloc(arena, .{.{ .clone = id }}, .{});
    const request = try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
    const seed = try worker.prepare(arena, context, request, null, "");
    try testing.expect(!seed.failed);
    const cloned = try worker.receive(arena, context, seed.text);
    const cloned_start = std.mem.find(u8, cloned, prefix) orelse return error.MissingEvidence;
    const cloned_id = std.mem.sliceTo(cloned[cloned_start + prefix.len ..], ' ');
    const shown: types.Message = .{ .role = .user, .blocks = &.{.{ .tool_result = .{
        .call_id = "scout-evidence",
        .parts = &.{.{ .text = result.text }},
    } }} };
    const notice: types.Message = .{ .role = .user, .blocks = &.{.{ .text = cloned }} };
    const fold_scout = @import("../agent/fold_scout.zig");
    var opts: fold_scout.Options = .{
        .session = session,
        .root = project.harness.context.root,
        .now_ms = project.session.scout.now_ms(),
        .run = &.{notice},
        .is_notice = struct {
            fn check(_: types.Message, _: usize) bool {
                return true;
            }
        }.check,
    };
    const store = &project.session.recalls;
    const note = try fold_scout.recovery(arena, store, opts);
    try reference_contains(note, try arena.print("scout context {s} ", .{cloned_id}));
    opts.run = &.{shown};
    opts.kept = &.{ notice, shown };
    try testing.expectEqualStrings("", try fold_scout.recovery(arena, store, opts));
    opts.run = &.{};
    opts.previous = note;
    opts.kept = &.{notice};
    try testing.expectEqualStrings("", try fold_scout.recovery(arena, store, opts));
}

// reference: src/agent_core/scout_registry_fold_test.odin:11
test "reference scout: fold carries a named investigation into replay" {
    const fold = @import("../agent/fold.zig");
    const recovery = @import("../agent/fold_scout.zig");
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try write_scout_fixture(&project);
    const arena = project.memory.allocator();
    const filler = try arena.alloc(u8, 9 * (@divFloor(fold.SUMMARY_RESULT_MAX, 9) + 1));
    for (0..@divExact(filler.len, 9)) |index| @memcpy(filler[index * 9 ..][0..9], "evidence ");
    try project.write("src/pricing/fold.odin", try std.mem.concat(arena, u8, &.{
        "package pricing\nfold_body :: proc() {\n // negative input\n /* ", filler, " */\n}\n",
    }));
    const session = "scout-fold";
    try project.start_with_session(session);
    defer project.session.deinit();
    const result = try project.run(session,
        \\text(tools.scout{path='.',queries={{id='orientation',op='orient'},
        \\ {id='named_body',op='body',path='src/pricing/fold.odin',symbol='fold_body'}},
        \\ run={'orientation','named_body'},view='full'})
    , false);
    try testing.expect(!result.is_error);
    try testing.expect(result.text.len > fold.SUMMARY_RESULT_MAX);
    const prefix = "investigation_id: ";
    const start = std.mem.find(u8, result.text, prefix) orelse return error.MissingInvestigation;
    const id = std.mem.sliceTo(result.text[start + prefix.len ..], '\n');
    const scout = &project.session.scout;
    const records = &project.session.recalls;
    try testing.expect(records.live_handle(session, id, scout.now_ms()));

    var provider: ScoutTestProvider = undefined;
    try provider.start(&project, &.{
        .{ .script = .{ .text = "Summarize the source." } },
        .{ .script = .{ .text = "Continue." } },
    });
    defer provider.close();
    const native = &provider.native;
    native.set_fold_at(1);
    native.set_fold_keep(0);
    try native.history.append(.{ .role = .user, .blocks = &.{.{ .tool_result = .{
        .call_id = session,
        .parts = &.{.{ .text = result.text }},
    } }} });
    try native.history.append_text(.user, "Continue with the named investigation.");
    const agent = native.agent();
    try testing.expect((try agent.compact(arena)) == .changed);
    try testing.expectEqual(1, native.folds);
    try testing.expectEqual(2, native.history.items().len);
    const note = native.history.items()[0].blocks[0].text;
    for ([_][]const u8{ id, "named_body", "orientation" }) |part|
        try reference_contains(note, part);
    var options: recovery.Options = .{
        .session = session,
        .root = records.root,
        .now_ms = scout.now_ms(),
        .previous = note,
    };
    const metadata = try recovery.recovery(arena, records, options);
    for ([_][]const u8{ id, "named_body", "orientation" }) |part|
        try reference_contains(metadata, part);
    try testing.expect(metadata.len <= fold.SUMMARY_RESULT_MAX);
    try testing.expect(std.mem.find(u8, metadata, "evidence ") == null);
    const stripped = try recovery.cut(arena, metadata);
    try testing.expectEqualStrings("", std.mem.trim(u8, stripped, " \n\r\t"));
    options.session = "another-session";
    try testing.expectEqualStrings("", try recovery.recovery(arena, records, options));

    const replay = try project.run("scout-replay", try arena.print(
        "local r=tools.scout({{path='.',investigation_id={f},run={{'named_body'}}," ++
            "view='full'}},{{structured=true}}); assert(#r.queries==1); text(json.encode(r))",
        .{std.json.fmt(id, .{})},
    ), false);
    try reference_success(replay, "negative input");
    try native.history.append_text(.user, "Continue again.");
    try testing.expect((try agent.compact(arena)) == .changed);
    try testing.expectEqual(2, native.folds);
    const next = native.history.items()[0].blocks[0].text;
    for ([_][]const u8{ id, "named_body", "orientation" }) |part|
        try reference_contains(next, part);
    try testing.expectEqual(1, std.mem.count(u8, next, recovery.HEAD));
    try provider.serving.await(testing.io);
}

const ScoutTestProvider = struct {
    const Fake = @import("../providers/fake.zig").Server;
    const Native = @import("../agent/agent.zig");
    const Descriptor = @import("../providers/descriptor.zig").Descriptor;
    const Serving = Io.Future(@typeInfo(@TypeOf(Fake.serve)).@"fn".return_type.?);

    server: Fake,
    serving: Serving,
    descriptor: Descriptor,
    url: [64]u8,
    native: Native,

    fn start(
        fixture: *ScoutTestProvider,
        project: *ReferenceProject,
        replies: []const @import("../providers/fake.zig").Reply,
    ) !void {
        const io = testing.io;
        const gpa = testing.allocator;
        fixture.server = try Fake.init(io, 0, replies);
        errdefer fixture.server.deinit(io, gpa);
        fixture.serving = try io.concurrent(Fake.serve, .{ &fixture.server, io, gpa });
        fixture.descriptor = .{
            .id = "fake",
            .base_url = fixture.server.url(&fixture.url),
            .auth = .bearer,
            .wire = .chat,
            .flags = .{ .keepwarm = false },
        };
        fixture.native = .init(gpa, io, project.clock.clock(), .{
            .descriptor = &fixture.descriptor,
            .credential = .{ .secret = "test-key" },
            .model = "m",
            .session = project.session.scout.session,
            .parts = .{ .cwd = project.harness.context.root, .date = "2026-11-26" },
            .keepwarm = false,
        });
        fixture.native.tools = project.session.tools();
        fixture.native.gate = project.gate.agent_gate();
        fixture.native.fold_scout_store = &project.session.recalls;
        fixture.native.watch_scout = &project.session.scout;
    }

    fn close(fixture: *ScoutTestProvider) void {
        fixture.native.deinit();
        fixture.serving.cancel(testing.io) catch |err| std.log.debug("fake provider: {t}", .{err});
        fixture.server.deinit(testing.io, testing.allocator);
    }
};

// reference: src/agent_core/scout_lsp_test.odin:16
test "reference scout: host LSP rows are bounded and busy does not wait" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const Lsp = @import("../scout/inventory_page.zig").Lsp;
    var project: ReferenceProject = undefined;
    try project.init(.read_only);
    defer project.deinit();
    const arena = project.memory.allocator();
    for ([_][]const u8{ "a.scout_unknown", "b.scout_unknown", "c.scout_unknown" }) |path| {
        try project.write(path, "source\n");
    }
    try project.start();
    defer project.session.deinit();
    const receiver = &project.session.scout;
    try testing.expect(receiver.inventory_client != null);
    const first = try receiver.call(arena, "{\"mode\":\"definitions\",\"json\":true}", false);
    try testing.expect(!first.failed);
    const page = try std.json.parseFromSliceLeaky(
        struct { lsp: []const Lsp },
        arena,
        first.text,
        .{ .ignore_unknown_fields = true },
    );
    try testing.expectEqual(2, page.lsp.len);
    for (page.lsp) |entry| {
        try testing.expectEqualStrings("unavailable", @tagName(entry.status));
        try testing.expect(entry.recovery.len > 0);
    }
    const args = "{\"path\":\"a.scout_unknown\",\"mode\":\"definitions\",\"json\":true}";
    const busy = busy: {
        const client = &project.session.client;
        client.mutex.lockUncancelable(testing.io);
        defer client.mutex.unlock(testing.io);
        break :busy try receiver.call(arena, args, false);
    };
    try testing.expect(!busy.failed);
    try reference_contains(busy.text, "\"status\":\"busy\"");
    const executable = try std.Io.Dir.cwd().realPathFileAlloc(
        testing.io,
        @import("test_options").fake_lsp,
        arena,
    );
    try project.write(".ymir/checks.json", try std.json.Stringify.valueAlloc(arena, .{
        .servers = .{.{
            .id = "fixture",
            .enabled = true,
            .include = .{"*.scout_unknown"},
            .command = .{ executable, "ledger_definition" },
        }},
    }, .{}));
    const config = try arena.print("{s}/.ymir/checks.json", .{project.harness.context.root});
    project.session.client.options.checks_files = .{ config, "" };
    const warm = try project.run("scout-lsp-warm",
        \\text(tools.lsp{action="symbols",path="a.scout_unknown"})
    , false);
    try testing.expect(!warm.is_error);
    const recovered = try receiver.call(arena, args, false);
    try testing.expect(!recovered.failed);
    try reference_contains(recovered.text, "\"status\":\"recovery\"");
    try reference_contains(recovered.text, "unranked");
    try reference_contains(recovered.text, "no recognized installed grammar");
}

// reference: src/agent_core/scout_lsp_test.odin:54
test "ledger harness reference: installed OLS confirms a source reference through codemode" {
    const io = testing.io;
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    const arena = project.memory.allocator();
    const lookup = try std.process.run(arena, io, .{
        .argv = &.{ "/bin/sh", "-c", "command -v ols" },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
        .timeout = .{ .deadline = .fromNow(io, .{ .raw = .fromSeconds(3), .clock = .awake }) },
    });
    // skip: missing ols language server on PATH.
    if (!lookup.term.success()) return error.SkipZigTest;
    const ols = std.mem.trim(u8, lookup.stdout, " \t\r\n");
    // skip: missing ols language server on PATH.
    if (!std.fs.path.isAbsolute(ols)) return error.SkipZigTest;
    try project.write("input.odin", "package fixture\nNoise_A :: 1\nNoise_B :: 2\n" ++
        "Noise_C :: 3\nNoise_D :: 4\nNoise_E :: 5\n" ++
        "Scout_Fact :: proc() -> int { return 11 }\n" ++
        "Use_Fact :: proc() -> int { return Scout_Fact() }\n");
    try project.write(".ymir/checks.json", try std.json.Stringify.valueAlloc(arena, .{
        .servers = .{.{ .id = "ols", .enabled = true, .include = .{"*.odin"}, .command = .{ols} }},
    }, .{}));
    try project.start();
    defer project.session.deinit();
    const result = try project.run("scout-real",
        \\local warm = tools.lsp{action="symbols",path="input.odin"}
        \\local r = tools.scout({path=".",queries={
        \\ {id="symbol",op="symbols",path="input.odin",symbol="Scout_Fact"},
        \\ {id="refs",op="references",from="symbol"}
        \\}},{structured=true})
        \\local refs=r.queries[2]
        \\assert(refs.status=="confirmed",json.encode(r))
        \\assert(not refs.partial,json.encode(r))
        \\local found=false
        \\for _,group in ipairs(refs.groups) do
        \\ for _,span in ipairs(group.ranges) do if span.first==8 then found=true end end
        \\end
        \\assert(found,"missing actual reference: "..json.encode(r))
        \\text("real OLS confirmed declarations and references via agent codemode scout")
    , false);
    try reference_success(result, "real OLS confirmed");
}

const ReferenceFixtureError = Allocator.Error || Io.Dir.WriteFileError || Io.Dir.CreateDirPathError;

/// The fixture's build.sh. The test writes it into the fixture project; the repository holds no
/// shell script (AGENTS.md: all project code is Zig).
const SCOUT_FIXTURE_BUILD_SH =
    \\#!/bin/sh
    \\# Build the billing pricing package.
    \\odin build src/pricing -build-mode:obj
    \\
;

fn write_scout_fixture(project: *ReferenceProject) ReferenceFixtureError!void {
    const fixture_files = [_]struct { []const u8, []const u8 }{
        .{ "README.md", @embedFile("testdata/scout_query/README.md") },
        .{ "AGENTS.md", @embedFile("testdata/scout_query/AGENTS.md") },
        .{ "Makefile", @embedFile("testdata/scout_query/Makefile") },
        .{ "build.sh", SCOUT_FIXTURE_BUILD_SH },
        .{
            "src/pricing/pricing.odin",
            @embedFile("testdata/scout_query/src/pricing/pricing.odin"),
        },
        .{
            "src/pricing/callers.odin",
            @embedFile("testdata/scout_query/src/pricing/callers.odin"),
        },
        .{ "src/pricing/other.odin", @embedFile("testdata/scout_query/src/pricing/other.odin") },
        .{
            "services/reporting/reporting.odin",
            @embedFile("testdata/scout_query/services/reporting/reporting.odin"),
        },
        .{
            "services/reporting/README.md",
            @embedFile("testdata/scout_query/services/reporting/README.md"),
        },
        .{
            "services/reporting/AGENTS.md",
            @embedFile("testdata/scout_query/services/reporting/AGENTS.md"),
        },
        .{ "duplicate/pricing.odin", @embedFile("testdata/scout_query/duplicate/pricing.odin") },
        .{ "tests/pricing_test.odin", @embedFile("testdata/scout_query/tests/pricing_test.odin") },
    };
    for (fixture_files) |file| try project.write(file[0], file[1]);
}

// reference: src/agent_core/contract_test.odin:14
const CONTRACT_ASSERTIONS =
    "local function fits(c, t, where)\n" ++
    "  assert(type(t)=='table', where..': not a table: '..type(t))\n" ++
    "  local ok = {}\n" ++
    "  for _,k in ipairs(c.required or {}) do ok[k]=true; assert(t[k]~=nil, w" ++
    "here..': no '..k) end\n" ++
    "  for _,k in ipairs(c.optional or {}) do ok[k]=true end\n" ++
    "  for k in pairs(t) do assert(ok[k], where..': '..tostring(k)..' is not " ++
    "in the contract') end\n" ++
    "  for i,it in ipairs(c.item and t.items or {}) do fits(c.item, it, where" ++
    "..'.items['..i..']') end\n" ++
    "end\n" ++
    "local function conforms(name, mode, ...)\n" ++
    "  local m\n" ++
    "  for _,x in ipairs(contract(name).returns) do if x.mode==mode then m=x " ++
    "end end\n" ++
    "  assert(m, name..': no mode '..mode)\n" ++
    "  local v = ...\n" ++
    "  if m.shape=='string' then assert(type(v)=='string', name..'.'..mode..'" ++
    ": not a string')\n" ++
    "  elseif m.shape=='table' then fits(m, v, name..'.'..mode)\n" ++
    "  elseif m.shape=='map' then for id,e in pairs(v) do fits(m, e, name..'[" ++
    "'..id..']') end\n" ++
    "  elseif m.shape=='values' then\n" ++
    "    local vs = table.pack(...)\n" ++
    "    assert(vs.n==#m.values, name..': '..vs.n..' values, the contract has" ++
    " '..#m.values)\n" ++
    "    for i,c in ipairs(m.values) do\n" ++
    "      local want = c.type:gsub('%[%]$','')\n" ++
    "      if want=='integer' then assert(math.type(vs[i])=='integer', name.." ++
    "'.'..c.name..': not an integer')\n" ++
    "      else assert(type(vs[i])==want, name..'.'..c.name..': '..type(vs[i]" ++
    ")..', not '..want) end\n" ++
    "      if c.required then fits(c, vs[i], name..'.'..c.name) end\n" ++
    "      if c.item then for j,it in ipairs(vs[i]) do fits(c.item, it, name." ++
    ".'.'..c.name..'['..j..']') end end\n" ++
    "    end\n" ++
    "  end\n" ++
    "  return true\n" ++
    "end\n";

const SCOUT_CONTRACT_SCRIPT =
    "\n" ++
    "local s={structured=true}\n" ++
    "local aliases={path='src/codemode',queries={{id='c',op='search',text='ym" ++
    "ir_lua_run'},{id='pref',op='symbols',symbol='prefetch_start'},{id='pbody" ++
    "',op='body',from='pref'}},view='full'}\n" ++
    "local canonical={path='src/codemode',queries={{id='c',op='occurrences',p" ++
    "attern='ymir_lua_run'},{id='pref',op='symbols',symbol='prefetch_start'}," ++
    "{id='pbody',op='body',from='pref'}},view='full'}\n" ++
    "-- Compare evidence, not session-specific handles.\n" ++
    "for _,request in ipairs({aliases,canonical}) do\n" ++
    " local plain=tools.scout(request)\n" ++
    " assert(plain:find('c (occurrences)',1,true) and plain:find('PREFETCH_BO" ++
    "DY',1,true),plain)\n" ++
    "end\n" ++
    "local expected=tools.scout(canonical,s).queries\n" ++
    "for _,result in ipairs({tools.scout(aliases,s),tools.scout(aliases,s),to" ++
    "ols.scout(canonical,s)}) do\n" ++
    " conforms('scout','queries',result)\n" ++
    " for i,q in ipairs(result.queries) do\n" ++
    "  assert(q.id==expected[i].id and q.op==expected[i].op and q.status=='ok" ++
    "' and not q.partial)\n" ++
    "  assert(json.encode(q.groups)==json.encode(expected[i].groups),'alias e" ++
    "vidence differs')\n" ++
    " end\n" ++
    " assert(result.queries[1].groups[1].ranges[1].text:find('ymir_lua_run',1" ++
    ",true))\n" ++
    " assert(result.queries[3].groups[1].ranges[1].text:find('PREFETCH_BODY'," ++
    "1,true))\n" ++
    "end\n" ++
    "local discovered=contract('scout')\n" ++
    "for _,key in ipairs({'json','mode','depth','offset','limit','queries','e" ++
    "xpand','run','watch','investigation_id'}) do\n" ++
    " assert(discovered.args.types[key], 'missing scout mode field '..key)\n" ++
    "end\n" ++
    "assert(discovered.returns[2].fields.queries.item.required[1]=='id')\n" ++
    "local native_json=tools.scout{path='.',json=true}\n" ++
    "assert(json.decode(native_json).queries,'native JSON mode')\n" ++
    "local plain_args={path='src/pricing',queries={{id='price_body',op='body'" ++
    ",path='src/pricing/pricing.odin',symbol='price_total'}},view='full'}\n" ++
    "for _,plain in ipairs({tools.scout(plain_args),tools.scout(plain_args)})" ++
    " do\n" ++
    " assert(type(plain)=='string' and plain:find('price_body',1,true) and pl" ++
    "ain:find('negative input',1,true),plain)\n" ++
    " assert(plain:find('src/pricing/pricing.odin',1,true) and not plain:find" ++
    "('Query index:',1,true),plain)\n" ++
    " for _,noise in ipairs({'Usage:','Retention:','Coverage:','partial=false" ++
    "','Expand with expand='}) do assert(not plain:find(noise,1,true),plain) " ++
    "end\n" ++
    " local _,bodies=plain:gsub('negative input','')\n" ++
    " assert(bodies==1,'body must appear once: '..plain)\n" ++
    "end\n" ++
    "local args={path='.'}\n" ++
    "conforms('scout','queries',tools.scout(args,s))\n" ++
    "assert(args.json==nil,'structured transport must not mutate caller argum" ++
    "ents')\n" ++
    "conforms('scout','queries',tools.scout(nil,s))\n" ++
    "local r=tools.scout({path='.',queries={{id='files',op='files'}},run={'fi" ++
    "les'}},s)\n" ++
    "conforms('scout','queries',r)\n" ++
    "assert(r.investigation.status=='available')\n" ++
    "local id=r.investigation.id\n" ++
    "conforms('scout','listing',tools.scout({path='.',investigation_id=id,run" ++
    "=json.array{}},s))\n" ++
    "conforms('scout','queries',tools.scout({path='.',investigation_id=id,que" ++
    "ries={{id='files',op='files',limit=1}},run={'files'},view='full'},s))\n" ++
    "conforms('scout','legacy',tools.scout({path='src',mode='tree'},s))\n" ++
    "conforms('scout','legacy',tools.scout({path='src',mode='tree'},s))\n" ++
    "conforms('scout','stopped',tools.scout({path='src',watch=false},s))\n" ++
    "assert(contract('scout').args.types.queries:find('op:',1,true))\n" ++
    "assert(contract('scout').args.types.expand:find('result_id:',1,true))\n" ++
    "local help=signature('async.scout')\n" ++
    "assert(help:find('No universal text field',1,true) and help:find('Query " ++
    "fields:',1,true),help)\n" ++
    "assert(help:find('search aliases occurrences',1,true) and help:find('tex" ++
    "t aliases pattern',1,true),help)\n" ++
    "local first=assert(help:find(\"text(tools.scout{path='.'})\",1,true))\n" ++
    "local last=assert(help:find('Query fields:',first,true))\n" ++
    "text(help:sub(first,last-1))\n";

const SCOUT_EVIDENCE_SCRIPT =
    "\n" ++
    "local args={path='src/pricing',queries={{id='body',op='body',path='src/p" ++
    "ricing/pricing.odin',symbol='price_total'}},run={'body'},view='full'}\n" ++
    "text(tools.scout(args))\n" ++
    "local sync=tools.scout(args,{structured=true})\n" ++
    "local async_result=tools.scout(args,{structured=true})\n" ++
    "for _,r in ipairs({sync,async_result}) do\n" ++
    " assert(r.queries[1].groups[1].ranges[1].text:find('negative input',1,tr" ++
    "ue))\n" ++
    " text({id=r.investigation.id,names=r.investigation.names,queries=r.queri" ++
    "es,partial=r.partial})\n" ++
    "end\n";

const PLANNER_CONTRACT_SCRIPT =
    "\n" ++
    "conforms('plan_create', 'values', plan_create{title='Chain', steps={'One" ++
    "','Two'}})\n" ++
    "conforms('step_done', 'values', step_done{step=1})\n" ++
    "local rep = tests{packages={'pk'}}\n" ++
    "assert(rep.ok==false and #rep.failures==1, rep.text)\n" ++
    "conforms('tests', 'report', rep)\n" ++
    "text('conforms')";

// reference: src/agent_core/contract_test.odin:46
test "reference contracts: Scout modes and recipes" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try write_scout_fixture(&project);
    try project.write("src/codemode/fixture.odin", "package fixture\nymir_lua_run :: proc() {}\n" ++
        "prefetch_start :: proc() { /* PREFETCH_BODY */ }\n");
    try project.start_with_session("scout-contract");
    defer project.session.deinit();
    const alias_reply = try project.run("alias", "text(tools.scout{path='src/codemode'," ++
        "queries={{id='c',op='search',text='ymir_lua_run'},{id='pref',op='symbols'," ++
        "symbol='prefetch_start'},{id='pbody',op='body',from='pref'}},view='full'})", false);
    try reference_success(alias_reply, "PREFETCH_BODY");
    const result = try project.run("contract", CONTRACT_ASSERTIONS ++ SCOUT_CONTRACT_SCRIPT, false);
    errdefer std.debug.print("Scout contract: {s}\n", .{result.text});
    try testing.expect(!result.is_error);
    const arena = project.memory.allocator();
    var published: std.ArrayList(u8) = .empty;
    const recipe_lines_max = 120;
    var lines = std.mem.splitScalar(u8, std.mem.trim(u8, result.text, " \r\n\t"), '\n');
    for (0..recipe_lines_max) |index| {
        const line = lines.next() orelse break;
        if (index + 1 == recipe_lines_max) return error.TooManyRecipes;
        if (std.mem.find(u8, line, "async.") != null) continue;
        if (published.items.len != 0) try published.append(arena, '\n');
        try published.appendSlice(arena, line);
    }
    const recipes = try project.run("recipes", published.items, false);
    errdefer std.debug.print("Scout recipes: {s}\n", .{recipes.text});
    try testing.expect(!recipes.is_error);
    const evidence = try project.run("evidence", SCOUT_EVIDENCE_SCRIPT, false);
    errdefer std.debug.print("Scout evidence: {s}\n", .{evidence.text});
    try testing.expect(!evidence.is_error);
}

const NATIVE_CONTRACT_SCRIPT =
    "\nlocal s = {structured=true}\nconforms('read', 'text', tools.read{path=" ++
    "'src/a.odin'})\nconforms('read', 'lines', tools.read({path='src/a.odin'" ++
    ", offset=2, limit=2}, s))\nconforms('read', 'definitions', tools.read({" ++
    "path='src/a.odin', symbol='parse_args'}, s))\nconforms('read', 'definit" ++
    "ions', tools.read({path='src/a.odin', outline=true}, s))\nconforms('rea" ++
    "d', 'bodies', tools.read({path='src', symbols={'parse_args','nope'}}, " ++
    "s))\nconforms('grep', 'lines', tools.grep({pattern='parse_args', path='" ++
    "src', context=1}, s))\nconforms('grep', 'bodies', tools.grep({pattern='" ++
    "parse_args', path='src', body=true}, s))\nconforms('find', 'paths', too" ++
    "ls.find({pattern='*.odin', path='src'}, s))\nconforms('ls', 'paths', to" ++
    "ols.ls({path='.'}, s))\nconforms('bash', 'run', tools.bash({command='ec" ++
    "ho hi; exit 3'}, s))\nconforms('check', 'values', check{paths={'src/a.o" ++
    "din'}})\nconforms('git', 'text', git{})\nconforms('git_data', 'data', gi" ++
    "t_data{})\nconforms('git_data', 'data', git_data{blame={path='src/a.odi" ++
    "n', from=1}})\n-- the small operations: a bounded projection, selected " ++
    "numbered lines, a reference summary\nlocal g = tools.grep({pattern='par" ++
    "se_args', path='src'}, s)\nlocal p = pick(g, {'text'}, 1)\nconforms('pic" ++
    "k', 'data', p)\nassert(p.shown==1 and p.items[1].path=='src/a.odin' and" ++
    " p.items[1].line==3 and p.truncated==true and #g.items==2, p.text)\nloc" ++
    "al okp, why = pcall(pick, g, {'txt'})\nassert(not okp and why:find('pic" ++
    "k: unknown field txt; fields: ', 1, true), why)\nlocal rl = read_lines{" ++
    "path='src/a.odin', lines={3, '1-2', 9}}\nconforms('read_lines', 'data'," ++
    " rl)\nassert(#rl.items==3 and rl.items[1].line==1 and rl.items[3].text=" ++
    "='parse_args :: proc() { x := 1 }' and rl.missing[1]==9, rl.text)\nloca" ++
    "l absent = read_lines{path='src/a.odin', lines={'100-130'}}\nassert(#ab" ++
    "sent.missing==31 and absent.missing[31]==130, absent.text)\nlocal many " ++
    "= {}; for i=1,401 do many[i]=100+i end\nlocal bounded, why_bound = pcal" ++
    "l(read_lines, {path='src/a.odin', lines=many})\nassert(not bounded and " ++
    "why_bound:find('more than 400 lines',1,true), tostring(why_bound))\nloc" ++
    "al empty = pick({items={}, truncated=true}, {'path','line'})\nassert(em" ++
    "pty.total==nil and empty.shown==0 and empty.truncated)\nassert(pick({it" ++
    "ems={}, more=true}, {'path'}).truncated)\nassert(pick({items={}, partia" ++
    "l=true}, {'path'}).total==nil)\nlocal optional = pick({items={{path='a'" ++
    ",line=1,text='x'}}}, {'symbol'})\nassert(optional.shown==1 and optional" ++
    ".items[1].symbol==nil and optional.items[1].path=='a')\nlocal rf = refs" ++
    "{name='parse_args', path='src'}\nconforms('refs', 'data', rf)\nassert(rf" ++
    ".summary:find('2 references of parse_args in 1 files', 1, true) and rf" ++
    ".summary:find('src/a.odin 2 (1 def, ', 1, true) and rf.by_file[1].tota" ++
    "l==2, rf.summary)\n-- arguments: the native schema for tools, the helpe" ++
    "r's own check for helpers\nlocal r = contract('tools.read')\nassert(r.ki" ++
    "nd=='tool' and r.args.source=='native schema' and r.args.variants[1].r" ++
    "equired[1]=='path', r.text)\nassert(contract('check').kind=='helper' an" ++
    "d contract('check').args.source=='tools.check schema')\nlocal tf = tabl" ++
    "e.concat(contract('tests').args.variants[1].fields, ', ')\nlocal ok, wh" ++
    "y = pcall(tests, {verbose=true})\nassert(not ok and string.find(why, 'f" ++
    "ields: '..tf, 1, true), why)\nassert(#contract('decision').args.variant" ++
    "s==2)\nlocal db = contract('db').args.variants[1]\nassert(db.required==n" ++
    "il or db.required==json.null, 'db: its required list is an expression:" ++
    " unknown')\nassert(contract('scout').returns[2].required[1]=='queries' " ++
    "and not contract('scout').returns[2].unknown and contract('lessons').a" ++
    "rgs.lenient)\nassert(contract('wait_mail').returns[1].unknown)\nassert(n" ++
    "ot pcall(contract, 'no_such_tool'))\nassert(signature('tools.read'):fin" ++
    "d('contract(\"tools.read\")', 1, true) and signature('tests'):find('cont" ++
    "ract(\"tests\")', 1, true))\n-- the library root form: in the path tools'" ++
    " signatures only\nfor _, n in ipairs({'read', 'tools.grep', 'find', 'ls" ++
    "', 'scout'}) do assert(signature(n):find('NAME:REL', 1, true), n) end\n" ++
    "assert(not signature('edit'):find('NAME:REL', 1, true))\n-- the native " ++
    "namespace names the tool, never the helper of the same name\nlocal nc =" ++
    " contract('tools.check')\nassert(nc.kind=='tool' and nc.args.source=='n" ++
    "ative schema' and nc.returns[1].shape=='string' and nc.returns[2].requ" ++
    "ired[1]=='text', nc.text)\nassert(contract('check').returns[1].shape=='" ++
    "values')\ntext(tostring(contract('read')))";

// reference: src/agent_core/contract_test.odin:147
test "reference contracts: live native tool results" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.write("src/a.odin", "package a\n\nparse_args :: proc() {}\n\n" ++
        "main :: proc() { parse_args() }\n");
    const initialized = project.harness.run(
        project.memory.allocator(),
        .bash,
        "{\"command\":\"git init -q && git add -A && " ++
            "git -c user.name=test -c user.email=test@example.com commit -qm base\"}",
        false,
        &project.stop,
        .script,
    );
    try testing.expect(!initialized.failed);
    try project.write("src/a.odin", "package a\n\nparse_args :: proc() { x := 1 }\n\n" ++
        "main :: proc() { parse_args() }\n");
    const arena = project.memory.allocator();
    var git_env: std.process.Environ.Map = .init(arena);
    defer git_env.deinit();
    try git_env.put("HOME", try project.fixture.dir.realPathFileAlloc(testing.io, "home", arena));
    try git_env.put("PATH", "/opt/homebrew/bin:/usr/bin:/bin");
    try project.start();
    defer project.session.deinit();
    project.session.codemode.env = git_env;
    const code = CONTRACT_ASSERTIONS ++ NATIVE_CONTRACT_SCRIPT;
    const result = try project.run("contract", code, false);
    try reference_success(result, "read returns lines (structured=true without");
}

// reference: src/agent_core/contract_test.odin:228
test "reference contracts: live planner and test reports" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.write("src/pk/p_test.odin", "package pk\n\nimport \"core:testing\"\n\n" ++
        "@(test)\ntest_one :: proc(t: ^testing.T) {\n\tx := 1\n" ++
        "\ttesting.expect_value(t, x, 2)\n}\n");
    const failed = "FAIL pk (1s)\n[ERROR] --- [d] [p_test.odin:8:test_one()] want 2, got 1\n\n" ++
        "Finished 2 tests in 1ms. 1 test failed.\n - pk.test_one\twant 2, got 1\n";
    const arena = project.memory.allocator();
    const config = try std.json.Stringify.valueAlloc(arena, .{
        .runners = .{.{
            .id = "tests",
            .run = .{ "/bin/sh", "-c", "printf '%s' \"$1\"; exit 1", "tests", failed, "{args}" },
            .format = "odin",
            .dirs = .{"src/{arg}"},
        }},
    }, .{});
    try project.write(".ymir/checks.json", config);
    const root = try project.fixture.dir.realPathFileAlloc(testing.io, "repo", arena);
    var coordination: Coordination = undefined;
    try coordination.open(testing.allocator, testing.io, project.clock.clock(), .{
        .project_db = try arena.printSentinel("{s}/.ymir/project.db", .{root}, 0),
        .planner_db = try arena.printSentinel("{s}/planner.db", .{root}, 0),
        .caller = .{ .id = "sup:s_contract", .session = "s_contract", .cwd = root, .role = .main },
    });
    defer coordination.deinit();
    try project.start_with(.{ .session = "s_contract" }, null, &coordination);
    defer project.session.deinit();
    const code = CONTRACT_ASSERTIONS ++ PLANNER_CONTRACT_SCRIPT;
    const result = try project.run("contract", code, false);
    try reference_success(result, "conforms");
}
// reference: src/agent_core/guide_test.odin:680
test "ledger tools: default revert without a revert bit" {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.write("a.txt", "one\n");
    try project.start();
    defer project.session.deinit();
    try testing.expect(!outcome_pieces.DEFAULT.contains(.revert));
    try testing.expect(outcome_pieces.revert_on(outcome_pieces.DEFAULT));
    const code = "local e = tools.edit({path='a.txt', oldText='one', newText='two'}, " ++
        "{structured=true}); e:revert(); local m = mark{}; " ++
        "tools.edit{path='a.txt', oldText='one', newText='three'}; revert(m)";
    const result = try project.run("c1", code, false);
    errdefer std.debug.print("Revert result: {s}\n", .{result.text});
    try testing.expectEqualStrings("one\n", try project.read("a.txt"));
    const without = outcome_pieces.DEFAULT.differenceWith(.initOne(.composite));
    try testing.expect(!outcome_pieces.revert_on(without));
}

fn ledger_lua_coordination(
    project: *ReferenceProject,
    coordination: *Coordination,
    role: @import("../workers/tools.zig").Role,
    id: []const u8,
    session: []const u8,
) !void {
    const arena = project.memory.allocator();
    const root = project.harness.context.root;
    try coordination.open(testing.allocator, testing.io, project.clock.clock(), .{
        .project_db = try arena.printSentinel("{s}/project.db", .{root}, 0),
        .planner_db = try arena.printSentinel("{s}/planner.db", .{root}, 0),
        .ymir_db = try arena.printSentinel("{s}/ymir.db", .{root}, 0),
        .caller = .{ .id = id, .session = session, .cwd = root, .role = role },
    });
}

// reference: src/agent_core/lua_owner_test.odin:147
test "ledger Lua owner: decisions returns the direct call text" {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    var coordination: Coordination = undefined;
    try ledger_lua_coordination(&project, &coordination, .main, "sup:s1", "s1");
    defer coordination.deinit();
    try project.start_with(.{ .session = "s1" }, null, &coordination);
    defer project.session.deinit();
    const arena = project.memory.allocator();
    const want = try coordination.coordinator.call(arena, .decisions, "{\"query\":\"db\"}");
    try testing.expect(!want.failed);
    const script = "return tools.decisions{query=\"db\"}";
    // Compare the script's result without the agent's workspace trace footer.
    const got = try codemode_module.run(
        testing.allocator,
        arena,
        project.session.codemode.catalog,
        script,
        .{ .stop = &project.stop, .coordination = coordination.helpers() },
    );
    try testing.expect(!got.failed);
    try testing.expectEqualStrings(want.text, got.text);
}

const ledger_ask_script = "return tools.ask_user{questions={{question=\"Which db?\"," ++
    "options={{label=\"SQLite\",recommended=true},{label=\"Postgres\"}}}}}";

const LedgerAsk = struct {
    const Mode = enum { immediate, delayed, stop };

    fn run_script(
        session: *SessionCatalog,
        arena: Allocator,
        stop: *std.atomic.Value(bool),
        done: *Io.Event,
    ) Allocator.Error!catalog_module.Result {
        defer done.set(testing.io);
        return codemode_module.run(testing.allocator, arena, session.codemode.catalog, ledger_ask_script, .{
            .stop = stop,
            .io = testing.io,
            .timeout_ms = 3000,
            .coordination = session.codemode.coordination,
        });
    }

    fn run(mode: Mode) !void {
        const io = testing.io;
        var project: ReferenceProject = undefined;
        try project.init(.auto);
        defer project.deinit();
        var coordination: Coordination = undefined;
        try ledger_lua_coordination(&project, &coordination, .main, "sup:s1", "s1");
        defer coordination.deinit();
        var card: ask_card.Card = .init(testing.allocator, io);
        defer card.deinit();
        coordination.ask_card = &card;
        try project.start_with(.{ .session = "s1" }, null, &coordination);
        defer project.session.deinit();
        var memory: std.heap.ArenaAllocator = .init(testing.allocator);
        defer memory.deinit();
        const arena = project.memory.allocator();
        var done: Io.Event = .unset;
        var job = try io.concurrent(run_script, .{
            &project.session, memory.allocator(), &project.stop, &done,
        });
        defer _ = job.cancel(io) catch |err| std.log.debug("ask script: {t}", .{err});
        defer project.stop.store(true, .release);
        const publish_wait_ms_max = 30_000;
        const posted = for (0..publish_wait_ms_max) |_| {
            if (try card.take_posted(arena)) |posted| break posted;
            if (done.isSet()) break null;
            try io.sleep(.fromMilliseconds(1), .awake);
        } else null;
        try testing.expect(posted != null);
        if (mode == .stop) {
            project.stop.store(true, .release);
            try done.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(3) } });
        } else {
            if (mode == .delayed) try io.sleep(.fromMilliseconds(3500), .awake);
            try card.resolve("{\"answers\":[{\"picked\":[0]}]}");
        }
        const result = try job.await(io);
        errdefer std.debug.print("ask script output:\n{s}\n", .{result.text});
        if (mode == .stop) {
            try testing.expect(std.mem.find(u8, result.text, "The user answered:") == null);
        } else {
            try testing.expect(!result.failed);
            try testing.expect(std.mem.find(u8, result.text, "The user answered:") != null);
            try testing.expect(std.mem.find(u8, result.text, "SQLite") != null);
        }
    }
};

// reference: src/agent_core/lua_owner_test.odin:159
test "ledger Lua owner: ask answers before and after the script deadline" {
    try LedgerAsk.run(.immediate);
    try LedgerAsk.run(.delayed);
}

// reference: src/agent_core/lua_owner_test.odin:182
test "ledger Lua owner: stop ends an open ask without an answer" {
    try LedgerAsk.run(.stop);
}

fn ledger_schema(schemas: []const types.ToolSchema, name: []const u8) !types.ToolSchema {
    for (schemas) |schema| if (std.mem.eql(u8, schema.name, name)) return schema;
    return error.MissingToolSchema;
}

// reference: src/agent_core/tool_catalog_test.odin:371
test "ledger tools: worker provider catalog in codemode-only mode" {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.start_with_session("yw_x");
    defer project.session.deinit();
    try project.session.describe(.{ .form = .worker });
    const full = project.session.tools().schemas();
    const only = native_agent.schemas_for(full, .codemode);
    try testing.expectEqual(1, only.len);
    try testing.expectEqualStrings("codemode", only[0].name);
    const off = native_agent.schemas_for(full, .all);
    try testing.expect(off.len > 1);
    const default = native_agent.schemas_for(full, tools_module.Mode.all);
    try testing.expectEqual(off.len, default.len);
    for (default, off) |left, right| try testing.expectEqualStrings(left.name, right.name);
    const arena = project.memory.allocator();
    var without: std.ArrayList(types.ToolSchema) = .empty;
    for (full) |schema| {
        if (!std.mem.eql(u8, schema.name, "codemode")) try without.append(arena, schema);
    }
    try testing.expectEqual(
        native_agent.schemas_for(without.items, .all).len,
        native_agent.schemas_for(without.items, .codemode).len,
    );
    const direct = "Direct calls stay for one isolated operation or a project script; ";
    const on = try arena.dupe(u8, only[0].description);
    try reference_contains(on, direct);
    try testing.expect(prompt.preferred_of(only));
    project.session.set_tools_only(true);
    const filtered = native_agent.schemas_for(project.session.tools().schemas(), .codemode);
    const split = std.mem.cut(u8, on, direct) orelse return error.MissingDirectClause;
    try testing.expectEqualStrings(
        try std.mem.concat(arena, u8, &.{ split[0], split[1] }),
        filtered[0].description,
    );
    try testing.expect(prompt.preferred_of(filtered));
    try testing.expect(!prompt.preferred_of(&.{.{
        .name = "codemode",
        .description = "Run Lua 5.4 code.",
        .schema = "{}",
    }}));
    const refusal = try arena.print(native_agent.CODEMODE_ONLY_REFUSAL, .{ "read", "read" });
    try reference_contains(refusal, "codemode");
    try reference_contains(refusal, "tools.read{");
    const head = "Direct tool calls are off for this model: read did not run.";
    try testing.expect(std.mem.startsWith(u8, refusal, head));
    try testing.expect(std.mem.find(u8, refusal, "YMIR_") == null);
}

const ledger_tooling_none = [_][2][]const u8{
    .{ "a.hs", "main = 1\n" }, .{ "b.hs", "x = 2\n" }, .{ "README.md", "# r\n" },
};
const ledger_tooling_lua = [_][2][]const u8{
    .{ "a.lua", "local x = 1\n" }, .{ "b.lua", "return 2\n" }, .{ "README.md", "# r\n" },
};
fn ledger_git_init(project: *ReferenceProject) !void {
    const arena = project.memory.allocator();
    const args = "{\"command\":\"git init -q && git add -- .\"}";
    const result = project.harness.run(arena, .bash, args, false, &project.stop, .direct);
    errdefer std.debug.print("Git fixture: {s}\n", .{result.text});
    try testing.expect(!result.failed);
}

const ledger_tooling_config =
    \\{"servers":[{"id":"fakels","include":["*.hs"],"command":["/usr/bin/true"]}]}
;

const ledger_tooling_both = [_][2][]const u8{
    .{ "a.hs", "main = 1\n" }, .{ "a.lua", "local x = 1\n" },
};
const ledger_tooling_shell = [_][2][]const u8{
    .{ "a.sh", "echo 1\n" }, .{ "b.sh", "echo 2\n" },
};

fn ledger_tooling_case(
    fixture: []const [2][]const u8,
    server: bool,
    tree_sitter: []const u8,
    lsp_extension: []const u8,
) !void {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    for (fixture) |file| try project.write(file[0], file[1]);
    try ledger_git_init(&project);
    if (server) try project.write(".ymir/checks.json", ledger_tooling_config);
    const arena = project.memory.allocator();
    try project.start();
    defer project.session.deinit();
    const root = project.harness.context.root;
    const block = try project.session.tooling_block(arena, root);
    try project.session.describe(.{ .form = .main });
    const desc = (try ledger_schema(project.session.tools().schemas(), "codemode")).description;
    const system = try ReferenceSystem.read_with_block(&project, block);
    try testing.expect(std.mem.find(u8, system, "Use lsp") == null);
    try reference_contains(system, "Check edited code before builds/tests.");
    const has_tree_sitter = tree_sitter.len != 0;
    const has_lsp = lsp_extension.len != 0;
    const has_block = std.mem.find(u8, system, "<code_tooling>") != null;
    try testing.expectEqual(has_tree_sitter or has_lsp, has_block);
    const tree_line = try arena.print("Tree-sitter covers {s}:", .{tree_sitter});
    const lsp_line = try arena.print("LSP covers {s}:", .{lsp_extension});
    try testing.expectEqual(has_tree_sitter, std.mem.find(u8, system, tree_line) != null);
    try testing.expectEqual(has_lsp, std.mem.find(u8, system, lsp_line) != null);
    try testing.expectEqual(has_tree_sitter, std.mem.find(u8, desc, description.TS_LINE) != null);
    try testing.expectEqual(has_lsp, std.mem.find(u8, desc, description.LSP_LINE) != null);
    try reference_contains(desc, "Scout: text(tools.scout{");
}

// reference: src/agent_core/tooling_test.odin:38
test "ledger tools: tooling without a grammar or server" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    try ledger_tooling_case(&ledger_tooling_none, false, "", "");
}

// reference: src/agent_core/tooling_test.odin:39
test "ledger tools: tooling with a Lua grammar only" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    try ledger_tooling_case(&ledger_tooling_lua, false, ".lua", "");
}

// reference: src/agent_core/tooling_test.odin:40
test "ledger tools: tooling with a Haskell server only" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    try ledger_tooling_case(&.{.{ "a.hs", "main = 1\n" }}, true, "", ".hs");
}

// reference: src/agent_core/tooling_test.odin:41
test "ledger tools: tooling with a Lua grammar and Haskell server" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    try ledger_tooling_case(&ledger_tooling_both, true, ".lua", ".hs");
}

// reference: src/agent_core/tooling_test.odin:28
test "ledger tools: tooling with an outline-free grammar and outside a checkout" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    try ledger_tooling_case(&ledger_tooling_shell, false, "", "");
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.fixture.dir.deleteDir(testing.io, ".git");
    try project.start();
    defer project.session.deinit();
    const arena = project.memory.allocator();
    const block = try project.session.tooling_block(arena, project.harness.context.root);
    try project.session.describe(.{ .form = .main });
    const system = try ReferenceSystem.read_with_block(&project, block);
    try testing.expect(std.mem.find(u8, system, "<code_tooling>") == null);
    const desc = (try ledger_schema(project.session.tools().schemas(), "codemode")).description;
    try reference_contains(desc, description.TS_LINE);
    try reference_contains(desc, description.LSP_LINE);
}

fn ledger_language_table(
    project: *ReferenceProject,
    id: []const u8,
    mode: []const u8,
) !languages.Table {
    const arena = project.memory.allocator();
    const program = try std.Io.Dir.cwd().realPathFileAlloc(
        testing.io,
        @import("test_options").fake_lsp,
        arena,
    );
    const server = .{ .id = id, .command = .{ program, mode } };
    try project.write(".ymir/checks.json", try std.json.Stringify.valueAlloc(arena, .{
        .servers = .{.{ .id = id, .command = server.command, .include = .{"*.fixture"} }},
    }, .{}));
    const layer = try std.json.Stringify.valueAlloc(arena, .{.{
        .id = "fixture",
        .extensions = .{".fixture"},
        .lsp = server,
    }}, .{});
    return languages.merge(arena, &.{layer});
}

// reference: src/agent_core/codemode_navigation_test.odin:114
test "ledger tools: edit moves an LSP definition in the same script" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.write("input.fixture", "Foo old\n");
    const server_id = "codemode-local-fixture";
    const table = try ledger_language_table(&project, server_id, "ledger_definition");
    try project.start();
    defer project.session.deinit();
    project.session.set_table(&table);
    const code =
        \\local before=tools.lsp{action='definition',path='input.fixture',line=1,column=1}
        \\assert(outcome().outcome=='Found' and outcome().count==1)
        \\assert(string.find(before,'Foo old',1,true))
        \\tools.edit{path='input.fixture',oldText=[=[Foo old
        \\]=],newText=[=[padding
        \\Foo new
        \\]=]}
        \\local after=tools.lsp{action='definition',path='input.fixture',line=2,column=1}
        \\assert(outcome().outcome=='Found' and outcome().count==1)
        \\assert(string.find(after,'input.fixture:2:1: Foo new',1,true),after)
        \\assert(not string.find(after,'Foo old',1,true))
        \\text(after)
    ;
    const result = try project.run("edit-definition", code, true);
    try reference_success(result, "input.fixture:2:1: Foo new");
    try testing.expectEqualStrings("padding\nFoo new\n", try project.read("input.fixture"));
}

// reference: src/agent_core/codemode_navigation_test.odin:59
test "ledger tools: initialize failure hint stays out of caught Lua text" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.write("input.fixture", "Foo\n");
    const table = try ledger_language_table(&project, "hint-fixture", "ledger_reject");
    try project.start_with_outcome(.empty);
    defer project.session.deinit();
    project.session.client.introduced.store(true, .release);
    project.session.set_table(&table);
    const code =
        \\local ok,e=pcall(tools.lsp,{action='symbols',path='input.fixture'})
        \\local want='lsp: hint-fixture did not start: initialize: fixture failure'
        \\assert(not ok and e==want,tostring(e))
        \\assert(outcome().outcome=='Failed' and outcome().count==0)
        \\tools.write{path='caught.txt',content=e}
        \\text('script finished')
    ;
    const result = try project.run("pcall-lsp", code, false);
    try reference_success(result, "script finished\nSyntax-only fallback:");
    try testing.expectEqual(1, std.mem.count(u8, result.text, "Syntax-only fallback:"));
    try testing.expectEqualStrings(
        "lsp: hint-fixture did not start: initialize: fixture failure",
        try project.read("caught.txt"),
    );
    try testing.expectEqualStrings("launch\n", try project.read("launches"));
    const requests = try project.read("requests");
    try testing.expectEqual(1, std.mem.count(u8, requests, "\"method\":\"initialize\""));
}

// reference: src/agent_core/codemode_navigation_test.odin:257
test "ledger tools: unanswered diagnostics do not give a clean check" {
    // skip: macOS-only test.
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.write("a.fixture", "x\n");
    try project.write("a.dead", "x\n");
    try project.write("a.fake", "synthetic");
    const arena = project.memory.allocator();
    const program = try std.Io.Dir.cwd().realPathFileAlloc(
        testing.io,
        @import("test_options").fake_lsp,
        arena,
    );
    const silent = .{
        .id = "silentls",
        .command = .{ program, "ledger_silent" },
        .push_grace_ms = 300,
    };
    const dead = .{ .id = "deadls", .command = .{"/usr/bin/true"} };
    try project.write(".ymir/checks.json", try std.json.Stringify.valueAlloc(arena, .{
        .checks = .{.{
            .id = "evidence-fake",
            .include = .{"*.fake"},
            .run = .{ "/usr/bin/true", "{files}" },
            .per = "file",
        }},
        .servers = .{
            .{
                .id = silent.id,
                .command = silent.command,
                .include = .{"*.fixture"},
                .push_grace_ms = silent.push_grace_ms,
            },
            .{ .id = dead.id, .command = dead.command, .include = .{"*.dead"} },
        },
    }, .{}));
    const layer = try std.json.Stringify.valueAlloc(arena, .{
        .{ .id = "fixture", .extensions = .{".fixture"}, .lsp = silent },
        .{ .id = "dead", .extensions = .{".dead"}, .lsp = dead },
    }, .{});
    const table = try languages.merge(arena, &.{layer});
    try project.start();
    defer project.session.deinit();
    project.session.set_table(&table);
    const direct = project.session.tools().run(arena, .{
        .id = "direct",
        .name = "check",
        .args_json = "{\"paths\":[\"a.fixture\"]}",
    }, &project.stop);
    try reference_contains(direct.text, "lsp silentls: no diagnostics of a.fixture (");
    try reference_contains(direct.text, "; not a clean result)");
    const code =
        \\local function o() return tostring(outcome() and outcome().outcome) end
        \\local function contains(t, s) return string.find(t, s, 1, true) end
        \\local ok,t=check{paths={'a.fixture'}}
        \\assert(not ok and o()~='Clean' and contains(t,'; not a clean result)'), o()..': '..t)
        \\ok,t=check{paths={'a.fake','a.fixture'}}
        \\assert(not ok and o()~='Clean', 'mixed: '..o()..': '..t)
        \\ok,t=check{paths={'a.dead'}}
        \\assert(not ok and o()~='Clean' and contains(t,'lsp deadls: no diagnostics of a.dead'),
        \\  'dead: '..o()..': '..t)
        \\ok,t=check{paths={'a.fake','a.dead'}}
        \\assert(not ok and o()~='Clean', 'mixed dead: '..o()..': '..t)
        \\ok,t=check{paths={'a.fake'}}
        \\assert(ok and o()=='Clean', 'clean: '..o()..': '..t)
        \\text('unanswered-not-clean')
    ;
    try reference_success(try project.run("unanswered-check", code, true), "unanswered-not-clean");
}

test "pw3 n1: native write and edit refuse when gate allowed without a handle" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "existing.txt", .data = "before\n" });

    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);

    var fake_clock: @import("../clock.zig").FakeClock = .{};
    var harness: Harness = undefined;
    try harness.init(.{
        .gpa = gpa,
        .io = io,
        .clock = fake_clock.clock(),
        .guard = .{ .kind = .passthrough, .available = false },
        .profiles = &.{null},
        .root = root,
        .home = root,
        .env = &.{},
        .spill_dir = root,
        .bash = "",
    });
    defer harness.deinit();
    var view: HarnessView = try .init(gpa, harness.tool_catalog());
    defer view.deinit(gpa);

    const StubGate = struct {
        fn check(_: ?*anyopaque, _: seam.ToolCall) seam.GateResult {
            return .allow;
        }
    };
    var tool: AgentTool = .{
        .gpa = gpa,
        .io = io,
        .catalog = view.catalog(),
        .gate = .{ .check_fn = StubGate.check },
    };
    var stop: std.atomic.Value(bool) = .init(false);
    const tools_iface = tool.tools();

    const w_res = tools_iface.run(arena, .{
        .id = "c1",
        .name = "codemode",
        .args_json = "{\"code\":\"tools.write{path='blocked.txt',content='x'}\"}",
    }, &stop);
    try testing.expect(w_res.is_error);
    try testing.expect(std.mem.find(u8, w_res.text, "cannot bind") != null);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "blocked.txt", .{}));

    const e_res = tools_iface.run(arena, .{
        .id = "c2",
        .name = "codemode",
        .args_json = "{\"code\":\"tools.edit{path='existing.txt',oldText='before',newText='after'}\"}",
    }, &stop);
    try testing.expect(e_res.is_error);
    try testing.expect(std.mem.find(u8, e_res.text, "cannot bind") != null);
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("before\n", try tmp.dir.readFile(io, "existing.txt", &buf));
}
