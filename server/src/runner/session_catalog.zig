//! The session's production tools. The agent gets the harness tools, the MCP tools and
//! `codemode{code}`. A codemode script calls the harness tools, scout, lsp and the MCP tools
//! through one catalog; codemode checks each nested call with the policy gate on its final
//! arguments before it starts.
//!
//! Definitions come from the tree-sitter finder: a user grammar of the grammar store first,
//! then a built-in grammar, then a pinned grammar downloaded and compiled on its first use;
//! the line finder reads a file with none. The download and the compile are bash calls of the
//! harness: the policy checks each command and the sandbox runs it. The compiler writes into
//! the temporary folder (a sandbox write root), and the library is then copied into the store.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Clock = @import("../clock.zig").Clock;
const types = @import("../providers/types.zig");
const tools_module = @import("../agent/tools.zig");
const seam = @import("agent.zig");
const Harness = @import("../harness/harness.zig").Harness;
const harness_catalog = @import("../harness/catalog.zig");
const files = @import("../harness/files.zig");
const catalog_module = @import("../codemode/catalog.zig");
const agent_tool = @import("../codemode/agent_tool.zig");
const codemode_module = @import("../codemode/codemode.zig");
const CatalogTools = @import("../syntax/catalog_tools.zig").CatalogTools;
const tooling = @import("../codemode/tooling.zig");
const installer = @import("../syntax/installer.zig");
const TreeFinder = @import("../syntax/tree_finder.zig").TreeFinder;
const scout_tool = @import("../scout/tool.zig");
const scout_store = @import("../scout/store.zig");
const DiskTree = @import("../scout/tree.zig").DiskTree;
const lsp_servers = @import("../lsp/servers.zig");
const lsp_client = @import("../lsp/client.zig");
const lsp_tool = @import("../lsp/tool.zig");
const languages = @import("../settings/languages.zig");
const mcp = @import("../mcp/root.zig");
const guard_module = @import("../sandbox/guard.zig");
const profile_module = @import("../sandbox/profile.zig");
const Coordination = @import("coordination.zig").Coordination;
const stream_module = @import("../codemode/stream.zig");
const prerun_module = @import("../policy/prerun.zig");
const PolicyGate = @import("../policy/gate.zig").PolicyGate;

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
    /// The agent's policy gate: nested calls and grammar installs pass it.
    gate: seam.Gate,
    /// The absolute work folder.
    root: []const u8,
    /// The grammar store root (`<state>/grammars`).
    grammar_root: []const u8,
    /// A folder the sandbox may write: downloads and compiles land here first.
    temp: []const u8,
    /// The environment of the language servers.
    env: []const []const u8,
    /// The PATH the language servers are looked for in.
    path_env: []const u8,
    guard: guard_module.Guard,
    /// The sandbox profile of the language servers; null: the sandbox is off.
    profile: ?*const profile_module.Profile,
    session: []const u8,
    /// The coordination tools (start{}, msg, wait and the others), put on top of the catalog
    /// that codemode calls; it outlives the catalog. Null: none.
    coordination: ?*Coordination = null,
    /// What a codemode call runs while its arguments stream (setting `codemode_stream`).
    stream_mode: stream_module.Mode = .on,
    /// The policy of the pre-run check and of the stream's layer probe; null: neither.
    policy: ?*PolicyGate = null,
};

/// The production catalog of one session. It must not move after `start`.
pub const SessionCatalog = struct {
    gpa: Allocator,
    io: Io,
    harness: *Harness,
    install_gate: InstallGate,
    install: CatalogTools,
    /// The private folder of the downloads and compiles in the temporary folder.
    install_dir: []const u8,
    store: installer.Store,
    trees: TreeFinder,
    root_dir: Io.Dir,
    disk: DiskTree,
    recalls: scout_store.Store,
    harness_view: HarnessView,
    scout: scout_tool.Scout,
    scout_catalog: scout_tool.ScoutCatalog,
    servers: lsp_servers.Servers,
    client: lsp_client.Client,
    lsp: lsp_tool.LspTool,
    lsp_catalog: lsp_tool.LspCatalog,
    mcp_catalog: McpCatalog,
    codemode: agent_tool.AgentTool,
    policy_hooks: PolicyHooks,
    agent_tools: AgentTools,
    probe: tooling.SystemProbe,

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
        // Downloads and compiles go to a folder of this runner in the temporary folder: the
        // sandbox writes there, never in the store.
        session.install_dir = try std.fmt.allocPrint(gpa, "{s}{c}ymir-grammars-{s}", .{ inputs.temp, std.fs.path.sep, &tag });
        errdefer gpa.free(session.install_dir);
        session.install_gate = .{ .gate = inputs.gate };
        session.install = .{
            .io = io,
            .catalog = inputs.harness.tool_catalog(),
            .gate = session.install_gate.codemode_gate(),
            .download_dir = session.install_dir,
            .build_dir = session.install_dir,
        };
        try session.store.init(.{ .gpa = gpa, .io = io, .root = inputs.grammar_root, .network = session.install.network(), .compiler = session.install.compiler() });
        errdefer session.store.deinit();
        session.trees = .{ .io = io, .store = &session.store };
        errdefer session.trees.deinit();
        session.root_dir = try Io.Dir.cwd().openDir(io, inputs.root, .{});
        errdefer session.root_dir.close(io);
        session.disk = .{ .io = io, .root = session.root_dir };
        session.recalls = .init(gpa, tag[0..scout_store.TAG_BYTES].*);
        errdefer session.recalls.deinit();
        try session.servers.start(.{ .gpa = gpa, .io = io, .clock = inputs.clock, .guard = inputs.guard, .profile = inputs.profile, .env = inputs.env });
        errdefer session.servers.deinit();
        session.client = .init(.{
            .gpa = gpa,
            .io = io,
            .clock = inputs.clock,
            .servers = &session.servers,
            .workspace = inputs.root,
            .path_env = inputs.path_env,
            .fallback = session.trees.finder(),
        });
        errdefer session.client.deinit();
        session.lsp = .{ .client = &session.client, .table = &EMPTY_TABLE };
        session.scout = .{
            .io = io,
            .tree = session.disk.tree(),
            .finder = session.trees.finder(),
            .store = &session.recalls,
            .session = inputs.session,
            .semantic = session.lsp.semantic(),
        };
        session.harness_view = try .init(gpa, inputs.harness.tool_catalog());
        errdefer session.harness_view.deinit(gpa);
        session.scout_catalog = try .init(gpa, session.harness_view.catalog(), &session.scout);
        errdefer session.scout_catalog.deinit();
        session.lsp_catalog = try .init(gpa, session.scout_catalog.catalog(), &session.lsp);
        errdefer session.lsp_catalog.deinit();
        session.mcp_catalog = try .init(gpa, session.lsp_catalog.catalog(), inputs.mcp_set);
        errdefer session.mcp_catalog.deinit();
        const inner = session.mcp_catalog.catalog();
        // The coordination owns its layer: its deinit frees it.
        const top = if (inputs.coordination) |coordination| try coordination.catalog(inner) else inner;
        session.codemode = .{ .gpa = gpa, .io = io, .catalog = top, .gate = inputs.gate, .mode = inputs.stream_mode };
        if (inputs.policy) |policy| {
            session.policy_hooks = .{ .gate = policy };
            session.codemode.prerun = session.policy_hooks.prerun();
            session.codemode.probe = session.policy_hooks.probe();
        }
        errdefer session.codemode.deinit();
        session.agent_tools = try .init(gpa, inputs.mcp_set.tools(), &session.codemode);
        errdefer comptime unreachable;
        session.probe = .init(gpa, io, &EMPTY_TABLE, inputs.path_env);
        session.probe.store = &session.store;
        // The read and grep definition forms use the same finder.
        inputs.harness.context.finder = session.trees.finder();
    }

    /// No call may be open: the agent is gone.
    pub fn deinit(session: *SessionCatalog) void {
        session.harness.context.finder = null;
        session.probe.deinit();
        session.agent_tools.deinit(session.gpa);
        session.codemode.deinit();
        session.mcp_catalog.deinit();
        session.lsp_catalog.deinit();
        session.scout_catalog.deinit();
        session.harness_view.deinit(session.gpa);
        session.client.deinit();
        session.servers.deinit();
        session.recalls.deinit();
        session.root_dir.close(session.io);
        session.trees.deinit();
        session.store.deinit();
        Io.Dir.cwd().deleteTree(session.io, session.install_dir) catch {};
        session.gpa.free(session.install_dir);
        session.* = undefined;
    }

    /// The agent's tools: the harness and MCP tools, then codemode.
    pub fn tools(session: *SessionCatalog) Tools {
        return session.agent_tools.tools();
    }

    /// The language table of the session's settings; it must outlive the catalog.
    pub fn set_table(session: *SessionCatalog, table: *const languages.Table) void {
        session.lsp.table = table;
        session.probe.table = table;
    }

    /// The code tooling block of the files under `root` now; "" when no tool covers a type.
    pub fn tooling_block(session: *SessionCatalog, arena: Allocator, root: []const u8) Allocator.Error![]const u8 {
        const walked = try files.walk(arena, session.io, root);
        var listing: std.ArrayList(u8) = .empty;
        for (walked.files.items, 0..) |path, index| {
            if (index == tooling.FILES_MAX) break;
            if (index > 0) try listing.append(arena, 0);
            try listing.appendSlice(arena, path);
        }
        const file_types = try tooling.file_types(arena, listing.items);
        return tooling.section(arena, file_types, session.probe.probe());
    }
};

/// The harness catalog as a codemode catalog: the same tools and calls. A call the harness
/// refuses because too many are open ends failed, with a note, when it is waited for.
const HarnessView = struct {
    inner: harness_catalog.Catalog,
    tools: []Tool,

    const VTABLE: Catalog.VTable = .{ .list = list, .start = start, .wait = wait };
    /// The id bit of a call the harness refused: no harness call has it.
    const REFUSED_BIT: u32 = 1 << 30;
    const REFUSED_TEXT = "too many calls are open; wait for some, then call again";

    fn init(gpa: Allocator, inner: harness_catalog.Catalog) Allocator.Error!HarnessView {
        const listed = inner.list();
        const converted = try gpa.alloc(Tool, listed.len);
        for (listed, converted) |tool, *out| out.* = .{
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
            .nested_refusal = tool.nested_refusal,
        };
        return .{ .inner = inner, .tools = converted };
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

    fn start(context: *anyopaque, name: []const u8, args_json: []const u8, structured: bool, stop: *const std.atomic.Value(bool)) catalog_module.StartError!CallId {
        const view: *HarnessView = @ptrCast(@alignCast(context));
        const id = view.inner.start(name, args_json, structured, stop) catch |err| switch (err) {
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
        return .{ .text = result.text, .details_json = result.details_json, .failed = result.failed };
    }
};

/// The agent's tool seam: the inner tools, then the codemode tool.
const AgentTools = struct {
    inner: Tools,
    codemode: *agent_tool.AgentTool,
    schemas: []const types.ToolSchema,

    const VTABLE: Tools.VTable = .{ .schemas = schemas_of, .lane = lane, .run = run, .stream = stream };

    fn init(gpa: Allocator, inner: Tools, codemode: *agent_tool.AgentTool) Allocator.Error!AgentTools {
        const schemas = try std.mem.concat(gpa, types.ToolSchema, &.{ inner.schemas(), codemode.tools().schemas() });
        return .{ .inner = inner, .codemode = codemode, .schemas = schemas };
    }

    fn deinit(agent_tools: *AgentTools, gpa: Allocator) void {
        gpa.free(agent_tools.schemas);
        agent_tools.* = undefined;
    }

    fn tools(agent_tools: *AgentTools) Tools {
        return .{ .context = agent_tools, .vtable = &VTABLE };
    }

    fn schemas_of(context: *anyopaque) []const types.ToolSchema {
        const agent_tools: *AgentTools = @ptrCast(@alignCast(context));
        return agent_tools.schemas;
    }

    /// Only harness tools have a kind; the agent gives codemode the bash lane itself.
    fn lane(context: *anyopaque, kind: harness_catalog.Kind) tools_module.Lane {
        const agent_tools: *AgentTools = @ptrCast(@alignCast(context));
        return agent_tools.inner.lane(kind);
    }

    fn run(context: *anyopaque, arena: Allocator, call: tools_module.Call, stop: *const std.atomic.Value(bool)) tools_module.Result {
        const agent_tools: *AgentTools = @ptrCast(@alignCast(context));
        if (std.mem.eql(u8, call.name, agent_tool.NAME)) return agent_tools.codemode.tools().run(arena, call, stop);
        return agent_tools.inner.run(arena, call, stop);
    }

    /// Only codemode reads its arguments while they stream; it ignores other names.
    fn stream(context: *anyopaque, call: tools_module.Call) void {
        const agent_tools: *AgentTools = @ptrCast(@alignCast(context));
        agent_tools.codemode.tools().stream(call);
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
    slots: [PENDING_MAX]Slot,

    const Slot = struct {
        used: bool = false,
        memory: std.heap.ArenaAllocator,
        result: Result = .{ .text = "" },
    };

    const VTABLE: Catalog.VTable = .{ .list = list, .start = start, .wait = wait };

    fn init(gpa: Allocator, inner: Catalog, set: *mcp.tools.Set) Allocator.Error!McpCatalog {
        const inner_tools = inner.list();
        // The set's schemas are its inner tools' and then one per MCP entry, in entry order.
        assert(set.schemas.len >= set.entries.len);
        const remote = set.schemas[set.schemas.len - set.entries.len ..];
        const out_tools = try gpa.alloc(Tool, inner_tools.len + remote.len);
        @memcpy(out_tools[0..inner_tools.len], inner_tools);
        for (remote, out_tools[inner_tools.len..]) |schema, *tool| {
            // A server's tool may change anything: it counts as an effect.
            tool.* = .{ .name = schema.name, .description = schema.description, .schema_json = schema.schema, .effect = .process };
        }
        var out: McpCatalog = .{ .gpa = gpa, .inner = inner, .set = set, .tools = out_tools, .slots = undefined };
        for (&out.slots) |*slot| slot.* = .{ .memory = .init(gpa) };
        return out;
    }

    fn deinit(mcp_catalog: *McpCatalog) void {
        for (&mcp_catalog.slots) |*slot| slot.memory.deinit();
        mcp_catalog.gpa.free(mcp_catalog.tools);
        mcp_catalog.* = undefined;
    }

    fn catalog(mcp_catalog: *McpCatalog) Catalog {
        return .{ .context = mcp_catalog, .vtable = &VTABLE };
    }

    fn list(context: *anyopaque) []const Tool {
        const mcp_catalog: *McpCatalog = @ptrCast(@alignCast(context));
        return mcp_catalog.tools;
    }

    fn start(context: *anyopaque, name: []const u8, args_json: []const u8, structured: bool, stop: *const std.atomic.Value(bool)) catalog_module.StartError!CallId {
        const mcp_catalog: *McpCatalog = @ptrCast(@alignCast(context));
        if (!mcp.names.is_mcp(name)) {
            const id = try mcp_catalog.inner.start(name, args_json, structured, stop);
            assert(@backingInt(id) & MCP_BIT == 0);
            return id;
        }
        for (&mcp_catalog.slots, 0..) |*slot, index| {
            if (slot.used) continue;
            _ = slot.memory.reset(.retain_capacity);
            const ran = mcp_catalog.set.tools().run(slot.memory.allocator(), .{ .id = "", .name = name, .args_json = args_json }, stop);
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

/// The session's policy as codemode's pre-run check and as the stream's layer probe.
const PolicyHooks = struct {
    gate: *PolicyGate,

    /// The call id of the audit rows of a pre-run refusal.
    const CALL_ID = "codemode";

    fn prerun(hooks: *PolicyHooks) codemode_module.Prerun {
        return .{ .context = hooks, .check = prerun_check };
    }

    fn probe(hooks: *PolicyHooks) stream_module.Probe {
        return .{ .context = hooks, .layered = layered };
    }

    fn prerun_check(context: *anyopaque, arena: Allocator, calls: []const prerun_module.LiteralCall) Allocator.Error![]const u8 {
        const hooks: *PolicyHooks = @ptrCast(@alignCast(context));
        return hooks.gate.prerun(arena, calls, CALL_ID);
    }

    fn layered(context: *anyopaque) bool {
        const hooks: *PolicyHooks = @ptrCast(@alignCast(context));
        return hooks.gate.layered();
    }
};

/// The agent's gate as codemode's gate: "" allows the call.
const InstallGate = struct {
    gate: seam.Gate,

    fn codemode_gate(install_gate: *InstallGate) codemode_module.Gate {
        return .{ .context = install_gate, .check = check };
    }

    fn check(context: *anyopaque, arena: Allocator, name: []const u8, args_json: []const u8) Allocator.Error![]const u8 {
        const install_gate: *InstallGate = @ptrCast(@alignCast(context));
        return switch (install_gate.gate.check(.{ .id = "", .name = name, .args = args_json })) {
            .allow => "",
            // The texts of a check live until the next check: copy them.
            .deny => |text| try arena.dupe(u8, text),
            .ask => |approval| try std.fmt.allocPrint(arena, "the policy asks before {s} {s}, and a grammar install cannot ask", .{ name, approval.what }),
        };
    }
};

const testing = std.testing;
const policy_gate = @import("../policy/gate.zig");
const Policy = @import("../policy/layers.zig").Policy;
const FakeClock = @import("../clock.zig").FakeClock;

/// A catalog of MCP-named tools that answer with their name and arguments.
const EchoCatalog = struct {
    results: [PENDING_MAX][]const u8 = @splat(""),
    count: u32 = 0,
    arena: std.heap.ArenaAllocator,

    const TOOLS = [_]Tool{
        .{ .name = "mcp__notes__list", .description = "", .schema_json = "{}", .effect = .process },
        .{ .name = "mcp__files__write", .description = "", .schema_json = "{}", .effect = .process },
        .{ .name = "mcp__web__fetch", .description = "", .schema_json = "{}", .effect = .process },
    };
    const VTABLE: Catalog.VTable = .{ .list = echo_list, .start = echo_start, .wait = echo_wait };

    fn catalog(echo: *EchoCatalog) Catalog {
        return .{ .context = echo, .vtable = &VTABLE };
    }

    fn echo_list(_: *anyopaque) []const Tool {
        return &TOOLS;
    }

    fn echo_start(context: *anyopaque, name: []const u8, args_json: []const u8, _: bool, _: *const std.atomic.Value(bool)) catalog_module.StartError!CallId {
        const echo: *EchoCatalog = @ptrCast(@alignCast(context));
        if (echo.count == PENDING_MAX) return error.OutOfMemory;
        echo.results[echo.count] = try std.fmt.allocPrint(echo.arena.allocator(), "ran {s} {s}", .{ name, args_json });
        echo.count += 1;
        return @fromBackingInt(echo.count - 1);
    }

    fn echo_wait(context: *anyopaque, id: CallId, arena: Allocator) error{OutOfMemory}!Result {
        const echo: *EchoCatalog = @ptrCast(@alignCast(context));
        return .{ .text = try arena.dupe(u8, echo.results[@backingInt(id)]) };
    }
};

test "session catalog: MCP calls in a codemode script pass the policy gate on their final arguments" {
    var clock: FakeClock = .{ .wall = 5 };
    const policy = try Policy.load(testing.allocator, &.{"{\"rules\":[{\"allow\":\"mcp notes/*\"},{\"ask\":\"mcp files/write\"},{\"deny\":\"mcp web/*\",\"why\":\"no web tools\"}]}"}, .{ .workspace = "/p", .project = "/p" });
    var gate: policy_gate.PolicyGate = .init(testing.allocator, testing.io, policy, .main, clock.clock());
    defer gate.deinit();
    var echo: EchoCatalog = .{ .arena = .init(testing.allocator) };
    defer echo.arena.deinit();
    var tool: agent_tool.AgentTool = .{ .gpa = testing.allocator, .io = testing.io, .catalog = echo.catalog(), .gate = gate.agent_gate() };
    defer tool.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stop: std.atomic.Value(bool) = .init(false);
    const Case = struct { code: []const u8, failed: bool, part: []const u8 };
    const cases = [_]Case{
        // The script builds the arguments; the gate and the server see the same JSON.
        .{ .code = "local n = 2; return tools.mcp__notes__list{limit=n}", .failed = false, .part = "ran mcp__notes__list {\"limit\":2}" },
        .{ .code = "local p = \"a\" .. \".txt\"; return tools.mcp__files__write{path=p}", .failed = true, .part = "Blocked: the policy asks before mcp__files__write a.txt" },
        .{ .code = "return tools.mcp__web__fetch{url=\"https://a\"}", .failed = true, .part = "no web tools" },
    };
    for (cases) |case| {
        const args = try std.json.Stringify.valueAlloc(arena, .{ .code = case.code }, .{});
        const result = tool.tools().run(arena, .{ .id = "c1", .name = agent_tool.NAME, .args_json = args }, &stop);
        try testing.expectEqual(case.failed, result.is_error);
        if (std.mem.find(u8, result.text, case.part) == null) {
            std.debug.print("expected \"{s}\" in:\n{s}\n", .{ case.part, result.text });
            return error.TestUnexpectedResult;
        }
    }
    // Only the allowed call reached the catalog.
    try testing.expectEqual(@as(u32, 1), echo.count);
}
