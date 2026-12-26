//! The codemode tool as the agent sees it: one tool, `codemode{code}`, that runs a Lua script
//! over the tool catalog. Each nested call passes the agent's policy gate before it starts; a
//! script cannot ask the user, so a call the policy asks about is refused with the question.
//!
//! The codemode tool over `catalog`, gated by `gate`. Lives as long as the agent uses it;
//! `deinit` ends the streams whose call never ran.

const AgentTool = @This();

const std = @import("std");
const prompt_texts = @import("../prompts/texts.zig");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const types = @import("../providers/types.zig");
const agent_tools = @import("../agent/tools.zig");
const seam = @import("../runner/agent.zig");
const codemode = @import("codemode.zig");
const helpers = @import("helpers.zig");
const capability = @import("capability.zig");
const catalog_module = @import("catalog.zig");
const Stream = @import("stream.zig");
const harness_catalog = @import("../harness/catalog.zig");
const checks_config = @import("checks_config.zig");
const SpecTests = @import("SpecTests.zig");
const tree_print = @import("../agent/tree_print.zig");
const trace_module = @import("trace.zig");
const cap = @import("../harness/cap.zig");
const context_budget = @import("context_budget.zig");
const trim = @import("trim.zig");
const loop_brake = @import("loop_brake.zig");
const path_miss_guard = @import("path_miss_guard.zig");
const secret_mask = @import("../agent/secret_mask.zig");
const spill_file = @import("../harness/spill.zig");
const resume_module = @import("resume.zig");
const explore_module = @import("../harness/explore.zig");
const harness_files = @import("../harness/files.zig");
const outcome_pieces = @import("../harness/outcome_pieces.zig");
const query_session = @import("../runner/query_session.zig");

gpa: Allocator,
io: std.Io,
catalog: catalog_module.Catalog,
gate: seam.Gate = .none,
prerun: ?codemode.Prerun = null,
/// What runs while the arguments stream (setting `codemode_stream`).
mode: Stream.Mode = .on,
/// Says whether a policy layer is set; null: none.
probe: ?Stream.Probe = null,
/// The coordination helpers of the run's caller; null: they raise "not available".
coordination: ?helpers.Coordination = null,
/// Shared session query/grep handle store for cross-call qid composition (`read{paths=r.qid}`).
virtual_handles: ?*query_session.VirtualHandleStore = null,
/// This runner started without a host or project store. Claim still checks current state.
standalone_claims: ?codemode.StandaloneClaimant = null,
/// The test runners and the gate of checks.json; the strings outlive the tool.
checks: checks_config.Config = .{},
/// The folder where a gate runner step writes its log and exit file: the session's spill
/// folder, whose files go after SPILL_DAYS. "": a runner step has no log of its own.
/// The string outlives the tool.
log_dir: []const u8 = "",
/// The secret values masked in a spill file besides the shapes; null: the shapes only.
/// Must outlive the tool.
secrets: ?*secret_mask.Known = null,
/// The runner process environment, before the shell profile filters it.
env: ?std.process.Environ.Map = null,
/// The workspace a run's trace reads; null: the results have no trace.
workspace: ?trace_module.Workspace = null,
/// An edit or write of the session's scripts passed: the pass piece's state.
outcome_changed: std.atomic.Value(bool) = .init(false),
/// The latest request (owned, at most REQUEST_BYTES_MAX) and whether its first search ran;
/// its finder outlives the tool.
explore: codemode.Explore = .{},
/// The calls whose arguments stream. The agent sends the deltas of one answer before it
/// runs the answer's calls, on one thread at a time: no lock.
streams: [STREAMS_MAX]Streaming = @splat(.{}),
/// Orders the streams: the oldest ends first when all are in use.
serial: u32 = 0,
/// Keeps the spill file names of one nanosecond apart.
spill_number: u64 = 0,
/// The session's kept run for a resume{} call (resume.zig). The agent runs one codemode
/// call at a time and folds between batches: no lock.
kept: resume_module.Slot = .{},
/// JSON values shared by all codemode calls in this session, including after a fold.
session_store: codemode.SessionStore = .{},
/// The outcome pieces on (`YMIR_OUTCOME`); without `resume` no run is kept.
outcome: outcome_pieces.Pieces = outcome_pieces.DEFAULT,
/// The session's speculative tests{} (SpecTests.zig). The agent runs one codemode call at a
/// time; the start's thread is joined before the next call and at the end.
spec: SpecTests = .{},
/// The admitted test calls share the harness's session-local result store.
test_harness: ?*@import("../harness/harness.zig") = null,
/// The caller is a consultant run: it never speculates.
consultant: bool = false,
/// The limit of all items of the workflow `context` together.
context_timeout_ms: u32 = CONTEXT_TIMEOUT_MS,

/// The initial preference and the last setting published during the session.
bash_preferred: bool = true,
bash_preferred_next: std.atomic.Value(enum(u8) { initial, off, on }) = .init(.initial),
/// The capabilities the policy and the sandbox network deny, as a `CapabilitySet` mask. A
/// settings swap stores it from any thread; 0 (none) with the policy and the sandbox off.
disabled_caps_now: std.atomic.Value(u8) = .init(0),
/// The capabilities that the session's role does not have, whatever the policy says (a role
/// that cannot edit has no write). Set once, before the first run.
role_caps: codemode.CapabilitySet = .empty,

pub const NAME = @import("tool_names.zig").CODEMODE_NAME;

pub const DESCRIPTION = prompt_texts.embedded(.tools, .codemode);

pub const SCHEMA =
    "{\"type\":\"object\",\"properties\":{\"code\":{\"type\":\"string\"," ++
    "\"description\":\"Lua 5.4 script (tagged raw strings [=tag[...]=tag], " ++
    "never [[...]] or [=[...]=]).\"}},\"required\":[\"code\"]}";

/// The text of a call whose arguments are not `{code}` (with an optional `language` of "lua").
pub const ARGS_ERROR = "codemode takes one argument: code, the Lua source as a string";
/// The text of a call whose arguments (its `params`) nest deeper than trim.DEPTH_MAX.
pub const PARAMS_TOO_DEEP = std.fmt.comptimePrint(
    "codemode params nest too deep: at most {d} levels",
    .{trim.DEPTH_MAX},
);

/// The script languages of a call: Lua only.
const Language = enum { lua };

/// The text of a call whose `language` is not "lua".
pub const LUA_ONLY = "codemode runs Lua only: write the code in Lua";

pub const OUT_OF_MEMORY = "codemode ran out of memory; no more calls ran";

/// Calls whose arguments stream at once at most; past it the oldest stream ends.
pub const STREAMS_MAX: u32 = 8;
/// The longest call id a stream keeps.
const CALL_ID_MAX: u32 = 128;
/// The bytes of a request the explore block reads its names from.
const REQUEST_BYTES_MAX: usize = 16 << 10;
/// The most bytes of a call id in a spill file name.
const SPILL_NAME_MAX: u32 = 64;

const Streaming = struct {
    stream: ?*Stream = null,
    rewind: ?seam.RewindCatalog = null,
    id: [CALL_ID_MAX]u8 = undefined,
    id_len: u32 = 0,
    serial: u32 = 0,
};

const SCHEMAS = [_]types.ToolSchema{.{
    .name = NAME,
    .description = DESCRIPTION,
    .schema = SCHEMA,
}};
const VTABLE: agent_tools.Tools.VTable = .{
    .schemas = schemas,
    .lane = lane,
    .run = run,
    .stream = stream,
    .settle_stream = settle_stream,
    .folded = folded,
    .request = request,
    .tracks_codemode_tree = tracks_codemode_tree,
};

pub fn tools(tool: *AgentTool) agent_tools.Tools {
    return .{ .context = tool, .vtable = &VTABLE };
}

pub fn deinit(tool: *AgentTool) void {
    for (&tool.streams) |*slot| tool.end_stream(slot);
    tool.kept.deinit();
    tool.session_store.deinit(tool.gpa);
    tool.gpa.free(tool.explore.request);
    // Cancel pending starts before join so teardown never spawns new speculative work.
    tool.spec.cancel(tool.gpa, tool.io);
    tool.spec.join(tool.io);
    tool.spec.deinit(tool.gpa);
}

/// The `<start_evidence>` section of a subagent's start notice for the latest request (its
/// brief); `mapped`: the notice holds a <scout_map>. It takes the request's one block, so the
/// brief's first search gets no second one. "" when there is nothing to say, or when the
/// `handoff` piece is off: the brief's first search then gets the block.
pub fn start_evidence(
    tool: *AgentTool,
    arena: Allocator,
    mapped: bool,
    stop: *const std.atomic.Value(bool),
) Allocator.Error![]const u8 {
    return tool.start_targets(arena, mapped, stop, null);
}

fn start_targets(
    tool: *AgentTool,
    arena: Allocator,
    mapped: bool,
    stop: *const std.atomic.Value(bool),
    targets: ?*[]const explore_module.Found,
) Allocator.Error![]const u8 {
    if (!tool.explore.pieces.contains(.handoff)) return "";
    const folder = tool.root();
    var body: []const u8 = "";
    if (folder.len > 0 and tool.explore.request.len > 0 and !tool.explore.done.swap(
        true,
        .acq_rel,
    )) {
        const context: harness_files.Context = .{
            .io = tool.io,
            .root = folder,
            .finder = tool.explore.finder,
            .searcher = tool.explore.searcher,
        };
        body = try explore_module.handoff_targets(
            arena,
            &context,
            tool.explore.request,
            stop,
            targets,
        );
    }
    return explore_module.start_section(arena, body, mapped);
}

/// Selects the block from the brief, without putting the notice in the brief itself.
pub fn subagent_evidence(
    tool: *AgentTool,
    arena: Allocator,
    brief: []const u8,
    targets: *[]const explore_module.Found,
    mapped: bool,
    stop: *const std.atomic.Value(bool),
) Allocator.Error![]const u8 {
    tool.set_request(brief);
    return tool.start_targets(arena, mapped, stop, targets);
}

/// The time of the whole workflow `context`: the agent starts after the last item.
const CONTEXT_TIMEOUT_MS: u32 = 30_000;

/// Runs one item of the workflow `context` at the start of the agent, as a call of the agent.
pub fn run_context(
    tool: *AgentTool,
    arena: Allocator,
    code: []const u8,
    params_json: []const u8,
    timeout_ms: u32,
    stop: *const std.atomic.Value(bool),
) Allocator.Error!codemode.Result {
    const id = "workflow_context";
    var policy: NestedPolicy = .{
        .gate = tool.gate,
        .io = tool.io,
        .call_id = id,
        .stop = stop,
        .approval = null,
    };
    var gate: ContextGate = .{
        .policy = &policy,
        .inner = tool.coordination,
        .catalog = tool.catalog,
        .root = tool.root(),
    };
    const link: ?helpers.Coordination = if (tool.coordination != null)
        .{ .context = &gate, .call = ContextGate.call }
    else
        null;
    if (tool.coordination) |c| if (c.clear_into_cache) |clr| clr(c.context);
    defer if (tool.coordination) |c| if (c.clear_into_cache) |clr| clr(c.context);
    const guarded = try std.mem.concat(arena, u8, &.{ CONTEXT_ENV, code });
    return codemode.run(tool.gpa, arena, tool.catalog, guarded, .{
        .params = params_json,
        .stop = stop,
        .parent_call_id = id,
        .io = tool.io,
        .timeout_ms = timeout_ms,
        .gate = gate.evaluator_gate(),
        .coordination = link,
        .virtual_handles = tool.virtual_handles,
        .env = tool.env,
        .files = tool.files(),
        .root = tool.root(),
        // No session store: the start text can cut an item, and a later read of the same file
        // must not answer "unchanged".
        .disabled_caps = .full,
    });
}

const READ_ONLY = "workflow context: only files, symbols, grep and read run here";
const OUTSIDE = "workflow context: the path is outside the checkout of this agent";
const UNREADABLE = "workflow context: the policy check could not read the arguments";
const UNCHECKED = "workflow context: files that this agent may not read are in the scope, or " ++
    "the scope is too large to check; give a narrower path=";
/// The files of one scope that the gate checks.
const FILES_MAX: u32 = 1 << 16;
/// The files that the gate leaves out of one query.
const DENIED_MAX: u32 = 64;
/// The only globals of an item.
const CONTEXT_ENV = "local _ENV = {files=files, symbols=symbols, grep=grep, read=read, " ++
    "params=params}\n";

/// The calls of the workflow `context`: the read tools, on paths in the checkout. The evaluator
/// has no policy check for files{} and symbols{}, which give names and source text: here their
/// paths pass the check of a grep{} of the same paths, and a denied file is out of the query.
const ContextGate = struct {
    policy: *NestedPolicy,
    inner: ?helpers.Coordination,
    catalog: catalog_module.Catalog,
    /// The checkout of the agent.
    root: []const u8,

    fn evaluator_gate(gate: *ContextGate) codemode.Gate {
        return .{
            .context = gate,
            .check = check,
            .ended = ended,
            .bound_mode = gate.policy.gate.bound_mode(),
        };
    }

    fn check(
        context: *anyopaque,
        arena: Allocator,
        name: []const u8,
        args_json: []const u8,
        number: u32,
    ) Allocator.Error!codemode.GateCheck {
        const gate: *ContextGate = @ptrCast(@alignCast(context));
        const tool = std.meta.stringToEnum(enum { read, grep }, name);
        if (tool == null) return .{ .refused = READ_ONLY };
        const paths = try paths_of(arena, args_json) orelse return .{ .refused = UNREADABLE };
        for (paths) |path| {
            if (!try gate.inside(arena, path)) return .{ .refused = OUTSIDE };
        }
        return NestedPolicy.check(gate.policy, arena, name, args_json, number);
    }

    fn ended(context: *anyopaque, name: []const u8, args_json: []const u8, text: []const u8) void {
        const gate: *ContextGate = @ptrCast(@alignCast(context));
        NestedPolicy.ended(gate.policy, name, args_json, text);
    }

    fn call(
        context: *anyopaque,
        arena: Allocator,
        helper: helpers.Helper,
        args_json: []const u8,
        stop: *const std.atomic.Value(bool),
        deadline_ms: ?i64,
    ) Allocator.Error!catalog_module.Result {
        const gate: *ContextGate = @ptrCast(@alignCast(context));
        const scoped: Scoped = switch (helper) {
            .files, .symbols => try gate.scoped_args(arena, args_json, stop, deadline_ms),
            else => .{ .refused = READ_ONLY },
        };
        const inner = gate.inner.?;
        return switch (scoped) {
            .refused => |text| .{ .text = text, .failed = true },
            .args => |args| inner.call(inner.context, arena, helper, args, stop, deadline_ms),
        };
    }

    const Scoped = union(enum) { args: []const u8, refused: []const u8 };

    /// The arguments with the files that this agent may not read out of each query, also of a
    /// query in a field: a name can come back in any column or group, so the rows are too late.
    fn scoped_args(
        gate: *ContextGate,
        arena: Allocator,
        args_json: []const u8,
        stop: *const std.atomic.Value(bool),
        deadline_ms: ?i64,
    ) Allocator.Error!Scoped {
        const Json = std.json.Value;
        var top = std.json.parseFromSliceLeaky(Json, arena, args_json, .{}) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .{ .refused = UNREADABLE },
            };
        if (top != .object or !top.object.contains("from")) return .{ .refused = UNREADABLE };
        // The arguments have a limited size, and each value is taken once.
        var left: std.ArrayList(*Json) = .empty;
        try left.append(arena, &top);
        while (left.pop()) |value| switch (value.*) {
            .object => |*object| {
                if (object.contains("from")) {
                    const refused = try gate.narrow(arena, object, stop, deadline_ms);
                    if (refused.len > 0) return .{ .refused = refused };
                }
                for (object.values()) |*held| try left.append(arena, held);
            },
            .array => |array| for (array.items) |*held| try left.append(arena, held),
            else => {},
        };
        return .{ .args = try std.json.Stringify.valueAlloc(arena, top, .{}) };
    }

    /// Takes the denied files out of the `glob` of one query; the text of a refusal, or "".
    fn narrow(
        gate: *ContextGate,
        arena: Allocator,
        query: *std.json.ObjectMap,
        stop: *const std.atomic.Value(bool),
        deadline_ms: ?i64,
    ) Allocator.Error![]const u8 {
        if (query.get("into")) |into| {
            // No glob goes to the files of `into`: this agent must be able to read all of them.
            var scope: std.json.ObjectMap = .empty;
            try scope.put(arena, "path", into);
            const refused = try gate.narrow(arena, &scope, stop, deadline_ms);
            if (refused.len > 0) return refused;
            if (scope.contains("glob")) return UNCHECKED;
        }
        const given = .{
            .path = query.get("path") orelse .null,
            .paths = query.get("paths") orelse .null,
        };
        const scope_json = try std.json.Stringify.valueAlloc(arena, given, .{});
        const paths = try paths_of(arena, scope_json) orelse return UNREADABLE;
        for (paths) |one| {
            const args = try std.json.Stringify.valueAlloc(arena, .{
                .pattern = ".",
                .path = one,
            }, .{});
            const checked = try check(gate, arena, "grep", args, 0);
            if (checked.refused.len > 0) return checked.refused;
        }
        const access = try gate.catalog.access(arena) orelse return "";
        const filter: capability.ReadFilter = try .init(arena, access.profile, access.policy);
        const depth = query.get("depth");
        const all = try gate.denied_files(arena, &filter, .{
            .path = paths,
            .depth = depth,
        }, stop, deadline_ms) orelse return UNCHECKED;
        if (all.len == 0) return "";
        // A folder row of `depth` has no glob.
        if (depth != null or all.len > DENIED_MAX) return UNCHECKED;
        var without: std.ArrayList(u8) = .empty;
        for (all) |path| {
            // A mark in the name makes a pattern.
            if (std.mem.findAny(u8, path, "*?[]{},!\\") != null) return UNCHECKED;
            try without.print(arena, ",!{s}", .{path});
        }
        const given_glob = query.get("glob") orelse .null;
        const glob = switch (given_glob) {
            .string => |text| try std.mem.concat(arena, u8, &.{ text, without.items }),
            // The scan reads only a text here: a list selects each file.
            .null, .array => without.items[1..],
            else => return UNREADABLE,
        };
        // The scan can put the folder of `path` before a glob: prove that no denied file is left.
        const rest = try gate.denied_files(arena, &filter, .{
            .path = paths,
            .glob = glob,
        }, stop, deadline_ms) orelse return UNCHECKED;
        if (rest.len > 0) return UNCHECKED;
        try query.put(arena, "glob", .{ .string = glob });
        return "";
    }

    /// The arguments of the list call; a null field is left out, as a null `depth` matches none.
    const ListArgs = struct {
        from: []const u8 = "files",
        path: []const []const u8,
        glob: ?[]const u8 = null,
        depth: ?std.json.Value = null,
        select: []const []const u8 = &.{"path"},
        _rows_limit: u32 = FILES_MAX,
    };

    /// The files of a scope that this agent may not read; null: the list is not complete.
    fn denied_files(
        gate: *ContextGate,
        arena: Allocator,
        filter: *const capability.ReadFilter,
        list_args: ListArgs,
        stop: *const std.atomic.Value(bool),
        deadline_ms: ?i64,
    ) Allocator.Error!?[]const []const u8 {
        const inner = gate.inner.?;
        const args = try std.json.Stringify.valueAlloc(arena, list_args, .{
            .emit_null_optional_fields = false,
        });
        const listed = try inner.call(inner.context, arena, .files, args, stop, deadline_ms);
        const List = struct {
            total: u64,
            partial: bool,
            rows: []const struct { path: []const u8 },
        };
        if (listed.failed) return null;
        const list = std.json.parseFromSliceLeaky(List, arena, listed.details_json, .{
            .ignore_unknown_fields = true,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        if (list.partial or list.rows.len != list.total) return null;
        var denied: std.ArrayList([]const u8) = .empty;
        for (list.rows) |row| {
            const full = try std.fs.path.resolveAlloc(arena, &.{ gate.root, row.path });
            if (!try filter.allows(arena, full)) try denied.append(arena, row.path);
        }
        return denied.items;
    }

    /// The paths of a call, or the whole checkout; null: they have no known form.
    fn paths_of(arena: Allocator, args_json: []const u8) Allocator.Error!?[]const []const u8 {
        const Scope = struct { path: std.json.Value = .null, paths: std.json.Value = .null };
        const scope = std.json.parseFromSliceLeaky(Scope, arena, args_json, .{
            .ignore_unknown_fields = true,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        var paths: std.ArrayList([]const u8) = .empty;
        for ([_]std.json.Value{ scope.path, scope.paths }) |value| switch (value) {
            .null => {},
            .string => |path| try paths.append(arena, path),
            .array => |array| for (array.items) |item| {
                if (item != .string) return null;
                try paths.append(arena, item.string);
            },
            else => return null,
        };
        if (paths.items.len == 0) try paths.append(arena, ".");
        return paths.items;
    }

    /// `path` is in the checkout, by its text and by the file that its links reach.
    fn inside(gate: *const ContextGate, arena: Allocator, path: []const u8) Allocator.Error!bool {
        if (gate.root.len == 0 or std.mem.startsWith(u8, path, "~")) return false;
        const io = gate.policy.io.?;
        const cwd = std.Io.Dir.cwd();
        const top = try std.fs.path.resolveAlloc(arena, &.{gate.root});
        const real_top = cwd.realPathFileAlloc(io, top, arena) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        const full = try std.fs.path.resolveAlloc(arena, &.{ top, path });
        if (!is_below(full, top) and !is_below(full, real_top)) return false;
        const joined = if (std.fs.path.isAbsolute(path))
            path
        else
            try std.fs.path.join(arena, &.{ top, path });
        const real = cwd.realPathFileAlloc(io, joined, arena) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // The tool says that the path is missing; any other fault proves nothing.
            error.FileNotFound => return true,
            else => return false,
        };
        return is_below(real, real_top);
    }

    fn is_below(path: []const u8, top: []const u8) bool {
        if (!std.mem.startsWith(u8, path, top)) return false;
        return path.len == top.len or std.fs.path.isSep(path[top.len]);
    }
};

/// A subagent's start notice: `prompt` (its brief and mail), its `scout_map` (the parent's
/// selection read in this checkout, "" for none) and, after one blank line, its
/// `<start_evidence>` section. The brief alone selects the block. The notice becomes the
/// latest request with its block shown: when the agent sends it, the brief's first search
/// gets no second block.
pub fn start_notice(
    tool: *AgentTool,
    arena: Allocator,
    prompt: []const u8,
    scout_map: []const u8,
    stop: *const std.atomic.Value(bool),
) Allocator.Error![]const u8 {
    tool.set_request(prompt);
    const section = try tool.start_evidence(arena, scout_map.len > 0, stop);
    const head = try std.mem.concat(arena, u8, &.{ prompt, scout_map });
    if (section.len == 0) {
        if (scout_map.len > 0) tool.set_request(head);
        return head;
    }
    const gap = if (head.len == 0 or std.mem.endsWith(u8, head, "\n\n")) "" else "\n\n";
    const notice = try std.mem.concat(arena, u8, &.{ head, gap, section });
    tool.set_request(notice);
    tool.explore.done.store(true, .release);
    return notice;
}

/// A new request: its first grep or scout gets the explore block. The same text again
/// (a start notice that `start_notice` made) keeps its state. No memory: no block.
fn request(context: *anyopaque, text: []const u8) void {
    const tool: *AgentTool = @ptrCast(@alignCast(context));
    const kept = text[0..@min(text.len, REQUEST_BYTES_MAX)];
    if (std.mem.eql(u8, kept, tool.explore.request)) return;
    tool.set_request(kept);
}

fn set_request(tool: *AgentTool, text: []const u8) void {
    tool.gpa.free(tool.explore.request);
    tool.explore.request = tool.gpa.dupe(u8, text[0..@min(text.len, REQUEST_BYTES_MAX)]) catch "";
    tool.explore.done.store(false, .release);
}

/// A fold dropped the calls of the history: the kept run goes with them.
fn folded(context: *anyopaque) void {
    const tool: *AgentTool = @ptrCast(@alignCast(context));
    tool.on_fold();
}

/// Drops kept runs, resets discovery/read dedup, and invalidates cached test passes after a fold.
pub fn on_fold(tool: *AgentTool) void {
    tool.kept.drop(.fold);
    tool.session_store.on_fold(tool.io);
    tool.invalidate_tests();
}

/// Rolls back `read{}` dedup entries recorded during the latest call after output truncation/spill.
pub fn invalidate_latest_read_dedup(tool: *AgentTool) void {
    tool.session_store.invalidate_latest_read_dedup(tool.io);
}
fn tracks_codemode_tree(context: *anyopaque) bool {
    const tool: *const AgentTool = @ptrCast(@alignCast(context));
    const workspace = tool.workspace orelse return false;
    return workspace.root.len > 0 and tool.outcome.contains(.guide);
}

fn end_stream(tool: *AgentTool, slot: *Streaming) void {
    if (slot.rewind) |*rewind| {
        if (slot.stream) |s| s.stop.store(true, .release);
        rewind.discard();
    }
    if (slot.stream) |s| s.destroy();
    if (slot.rewind) |*rewind| rewind.deinit(tool.gpa);
    slot.* = .{};
}

fn find_stream(tool: *AgentTool, id: []const u8) ?*Streaming {
    for (&tool.streams) |*slot| {
        if (slot.stream != null and std.mem.eql(u8, slot.id[0..slot.id_len], id)) return slot;
    }
    return null;
}

/// A delta of a codemode call's arguments: its statements or its reads start early
/// (stream.zig).
fn stream(context: *anyopaque, call: agent_tools.Call) bool {
    const tool: *AgentTool = @ptrCast(@alignCast(context));
    if (tool.mode == .off) return false;
    if (!std.mem.eql(u8, call.name, NAME) or call.id.len > CALL_ID_MAX) return false;
    const slot = tool.find_stream(call.id) orelse tool.open_stream(call) orelse return false;
    slot.stream.?.feed(call.args_json) catch |err| switch (err) {
        // The stream stopped; keep the work it did instead of running it again.
        error.OutOfMemory => {},
    };
    return true;
}

const ArgsSource = enum { direct, streamed };
const ArgsDecodeError = std.json.ParseError(std.json.Scanner);

// The accepted stream's final arguments supply only the code, even when the evaluator
// declines to run incrementally. Reference: src/agent_core/cm_stream.odin:180–192.
const StreamArgs = struct {
    code: []const u8,
    params: ?std.json.Value = null,

    fn decode(arena: Allocator, json: []const u8) ArgsDecodeError!StreamArgs {
        // A deep `params` could exhaust the parser's stack.
        if (!trim.depth_within(json)) return error.SyntaxError;
        return std.json.parseFromSliceLeaky(StreamArgs, arena, json, .{
            .ignore_unknown_fields = true,
        });
    }
};

const Args = struct {
    code: []const u8,
    language: std.json.Value = .{ .string = @tagName(Language.lua) },
    /// Data for the script: the Lua global `params` (codemode.Options.params). Null: none.
    params: ?std.json.Value = null,

    fn decode(arena: Allocator, json: []const u8, source: ArgsSource) ArgsDecodeError!Args {
        return switch (source) {
            .direct => direct: {
                // A deep `params` could exhaust the parser's stack.
                if (!trim.depth_within(json)) return error.SyntaxError;
                break :direct std.json.parseFromSliceLeaky(Args, arena, json, .{});
            },
            .streamed => streamed: {
                const s = try StreamArgs.decode(arena, json);
                break :streamed .{ .code = s.code, .params = s.params };
            },
        };
    }

    /// The `params` value as compact JSON text; "": none.
    fn params_json(args: Args, arena: Allocator) Allocator.Error![]const u8 {
        const params = args.params orelse return "";
        return std.json.Stringify.valueAlloc(arena, params, .{});
    }

    fn selected_language(args: Args) ?Language {
        return switch (args.language) {
            .string => |name| std.meta.stringToEnum(Language, name),
            .null, .bool, .integer, .float, .number_string, .array, .object => null,
        };
    }
};

fn settle_stream(
    context: *anyopaque,
    arena: Allocator,
    call: agent_tools.Call,
    stop: *const std.atomic.Value(bool),
    accepted: bool,
) ?agent_tools.Result {
    const tool: *AgentTool = @ptrCast(@alignCast(context));
    const slot = tool.find_stream(call.id) orelse return null;
    const s = slot.stream.?;
    if (accepted) {
        if (s.config.mode == .on) {
            const args = StreamArgs.decode(arena, call.args_json) catch null;
            const same = if (args) |parsed|
                !resume_module.is_resume(parsed.code) and s.matches(parsed.code) and
                    !waits_params(parsed.params != null, parsed.code)
            else
                false;
            admit_owner(slot, call, same, stop);
            // A run that outlives its answer shows now, not after the join: the client
            // sees a running call.
            if (call.show) |show| {
                if (same and !stop.load(.acquire) and s.running()) {
                    // Its nested calls show from now on as they come.
                    if (show.show_fn(show.context, call)) s.show_live(call.observer);
                }
            }
            s.join(same, stop);
            s.show_live(null);
        }
        return null;
    }
    defer tool.end_stream(slot);
    if (s.config.mode != .on) return null;
    admit_owner(slot, call, false, stop);
    const result = s.finish(arena, null, stop) catch return .{
        .text = OUT_OF_MEMORY,
        .is_error = true,
    };
    return tool.stream_result(arena, call, s, result orelse return null);
}

fn admit_owner(
    slot: *Streaming,
    call: agent_tools.Call,
    same: bool,
    stop: *const std.atomic.Value(bool),
) void {
    if (slot.rewind) |*rewind| {
        if (!rewind.ready.isSet()) rewind.admit(if (same) call.rewind else null, stop);
    }
}

fn open_stream(tool: *AgentTool, call: agent_tools.Call) ?*Streaming {
    const id = call.id;
    var pick = &tool.streams[0];
    for (&tool.streams) |*slot| {
        if (slot.stream == null) {
            pick = slot;
            break;
        }
        if (slot.serial < pick.serial) pick = slot;
    }
    tool.end_stream(pick);
    @memcpy(pick.id[0..id.len], id);
    const config: Stream.Config = .{
        .env = tool.env,
        .mode = tool.stream_mode(),
        .steered = call.steered,
        .gate = tool.gate,
        .call_id = pick.id[0..id.len],
        .approval = call.approval,
        .prerun = codemode.Prerun.bind(tool.prerun, pick.id[0..id.len]),
        .probe = tool.probe,
        .coordination = tool.coordination,
        .virtual_handles = tool.virtual_handles,
        .standalone_claims = tool.standalone_claims,
        .checks = tool.checks,
        .log_dir = tool.log_dir,
        .spec = tool.spec_link(),
        .files = tool.files(),
        .root = tool.root(),
        .notes = true,
        .outcome_changed = &tool.outcome_changed,
        .session_store = &tool.session_store,
        .explore = &tool.explore,
        .outcome = tool.outcome,
        .bash_preferred = tool.bash_preference(),
        .loop_notes = true,
        .reject_loops = true,
        .kept = if (tool.outcome.contains(.@"resume")) &tool.kept else null,
        .budget_inputs = call.budget_inputs,
        .takes_images = call.takes_images,
    };
    if (config.mode == .on and call.rewind != null) {
        pick.rewind = seam.RewindCatalog.init(tool.gpa, tool.io, tool.catalog) catch return null;
    }
    const catalog = if (pick.rewind) |*rewind| rewind.catalog() else tool.catalog;
    // No memory for the early reads: the call still runs whole at its end.
    pick.stream = Stream.create(tool.gpa, tool.io, catalog, config) catch |err| switch (err) {
        error.OutOfMemory => {
            tool.end_stream(pick);
            return null;
        },
    };
    pick.id_len = @intCast(id.len);
    tool.serial += 1;
    pick.serial = tool.serial;
    return pick;
}

/// The mode of a new stream: `on` gives way to `reads` while the session's loop brake is
/// armed, so no statement runs before the brake has seen the whole script.
fn stream_mode(tool: *AgentTool) Stream.Mode {
    if (tool.mode != .on) return tool.mode;
    const store = &tool.session_store;
    store.mutex.lockUncancelable(tool.io);
    defer store.mutex.unlock(tool.io);
    return if (store.brake.armed(now_ms(tool.io)) or store.path_guard.locked) .reads else .on;
}

fn files(tool: *AgentTool) ?trace_module.Files {
    if (tool.workspace) |*workspace| return workspace.files();
    return null;
}

/// The workspace folder: its `.ymir/notes.json` gives the hint lines; "": none.
pub fn root(tool: *const AgentTool) []const u8 {
    if (tool.workspace) |workspace| return workspace.root;
    return "";
}

fn schemas(_: *anyopaque) []const types.ToolSchema {
    return &SCHEMAS;
}

/// A script may write and run commands: it runs alone, in call order. The agent gives
/// "codemode", a name outside the harness catalog, the bash lane without this call.
fn lane(_: *anyopaque, _: harness_catalog.Kind) agent_tools.Lane {
    return .bash;
}

fn run(
    context: *anyopaque,
    arena: Allocator,
    call: agent_tools.Call,
    stop: *const std.atomic.Value(bool),
) agent_tools.Result {
    const tool: *AgentTool = @ptrCast(@alignCast(context));
    if (!std.mem.eql(u8, call.name, NAME)) return .{ .text = "no such tool", .is_error = true };
    const result = run_script(tool, arena, call, stop);
    // A script that ended with edits and no later tests{}: the predicted tests{} starts on
    // its own thread, so this result does not wait for it.
    const edits = tool.spec.take_edits(tool.gpa, tool.io);
    if (edits.len > 0) tool.spec.start(tool.gpa, tool.io, spec_start, tool, edits);
    return result;
}

/// Whether the session speculates: not turned off by `YMIR_SPEC_TESTS=0`, the policy mode is
/// auto or full (no approval card can ask), and the caller is not a consultant.
fn spec_on(tool: *const AgentTool) bool {
    if (SpecTests.off(tool.env)) return false;
    if (tool.consultant) return false;
    const probe = tool.probe orelse return false;
    const mode_of = probe.mode orelse return false;
    return switch (mode_of(probe.context)) {
        .auto, .full => true,
        .read_only, .ask => false,
    };
}

/// The speculation of this session for one script; `on` from `spec_on`.
pub fn spec_link(tool: *AgentTool) SpecTests.Link {
    return .{
        .on = tool.spec_on(),
        .state = &tool.spec,
        .gpa = tool.gpa,
        .io = tool.io,
        .catalog = tool.catalog,
        .root = tool.root(),
        .git_env = if (tool.workspace) |w| w.git_env else null,
        .index_cache = if (tool.test_harness) |h| &h.changed else null,
    };
}

/// History loss, or a call outside the tracked harness, invalidates stored passes.
pub fn invalidate_tests(tool: *AgentTool) void {
    if (tool.test_harness) |harness| harness.test_reuse.invalidate(tool.io);
}

/// Ends the session's speculative run before a direct bash call: the call can change what the
/// tree's print does not see (a build output).
pub fn spec_discard(tool: *AgentTool, arena: Allocator) Allocator.Error!void {
    try SpecTests.discard(tool.spec_link(), arena);
}

/// The start's thread: the predicted tests{}, then the script's edits go.
fn spec_start(context: *anyopaque, edits: SpecTests.Edits, gen: u64) void {
    const tool: *AgentTool = @ptrCast(@alignCast(context));
    var owned = edits;
    defer owned.deinit(tool.gpa);
    // No memory: no speculation; the next tests{} runs itself.
    spec_start_run(tool, owned.slice(), gen) catch |err| switch (err) {
        error.OutOfMemory => {},
    };
}

/// Starts the predicted tests{} as a background bash job: the session's last tests{} runner
/// command, else the packages of the edited files. Nothing starts with no tests runner,
/// no log folder, no git tree, or a policy that does not allow it.
fn spec_start_run(tool: *AgentTool, edits: []const []const u8, gen: u64) Allocator.Error!void {
    const link = tool.spec_link();
    if (!link.on) return;
    var arena_state: std.heap.ArenaAllocator = .init(tool.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Held to the record: a stream run thread's tests{} and bash calls wait for it.
    tool.spec.lock(tool.io);
    defer tool.spec.unlock(tool.io);
    try SpecTests.drop_locked(link, arena);
    if (tool.spec.is_superseded(gen)) return;
    if (tool.log_dir.len == 0 or link.root.len == 0) return;
    const config = try tool.checks.reread(arena);
    const r = config.runner(@tagName(checks_config.Kind.tests)) orelse return;
    var command: []const u8 = tool.spec.last;
    var timeout_s = tool.spec.last_timeout_s;
    if (command.len == 0) {
        const items = try SpecTests.items_of(arena, r, link.root, edits);
        if (items.len == 0) return;
        command = try checks_config.words(arena, r, items, &.{});
        timeout_s = if (r.timeout_s > 0) r.timeout_s else helpers.TESTS_TIMEOUT_S;
    }
    var random: [8]u8 = undefined;
    tool.io.random(&random);
    const log = try arena.print("{s}{c}{s}-{x}.txt", .{
        tool.log_dir,
        std.fs.path.sep,
        SpecTests.LOG_NAME,
        std.mem.readInt(u64, &random, .little),
    });
    const script = try arena.print(
        "umask 077; mkdir -p -m 700 {s} || exit 1; {s} > {s} 2>&1; echo $? > {s}",
        .{
            try checks_config.shell_quote(arena, tool.log_dir),
            command,
            try checks_config.shell_quote(arena, log),
            try checks_config.shell_quote(arena, try arena.print("{s}.rc", .{log})),
        },
    );
    const args_json = try std.json.Stringify.valueAlloc(
        arena,
        .{ .command = script, .background = true, .timeout = timeout_s },
        .{},
    );
    // The same policy as a direct tests{}; a call that would ask is refused: nobody sees it.
    var denied = false;
    const refused = try tool.gate.nested_refusal(arena, .{
        .id = "spec-tests",
        .name = "bash",
        .args = args_json,
        .stop = SpecTests.never(),
    }, null, &denied);
    if (refused.len > 0) return;
    if (tool.spec.is_superseded(gen)) return;
    const both = if (tool.test_harness) |harness|
        try harness.test_stamp_and_print(arena, link.root)
    else blk: {
        const tree: tree_print.Tree = .{
            .io = tool.io,
            .cwd = link.root,
            .git_env = link.git_env,
        };
        break :blk @import("../harness/harness.zig").PrintAndStamp{
            .print = try tree.take(tool.gpa, .{}),
        };
    };
    const print = both.print;
    if (!print.git) return;
    if (tool.spec.is_superseded(gen)) return;
    const reuse_stamp = both.stamp;
    const id = tool.catalog.start_with("bash", args_json, .{
        .structured = true,
        .script = true,
        .helper = true,
        .bash_purpose = if (reuse_stamp != null) .spec_test else .test_runner,
    }, SpecTests.never()) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnknownTool => return,
    };
    const result = try tool.catalog.wait(id, arena);
    if (result.failed) return;
    const Details = struct { job: []const u8 = "" };
    const details = std.json.parseFromSliceLeaky(Details, arena, result.details_json, .{
        .ignore_unknown_fields = true,
    }) catch return;
    // Its shell's pid (the start text "(pid N)"): the claim's wait checks that it lives, a
    // discard sends its group TERM first.
    const pid: i32 = blk: {
        const at = std.mem.find(u8, result.text, "(pid ") orelse break :blk 0;
        const rest = result.text[at + "(pid ".len ..];
        const end = std.mem.findScalar(u8, rest, ')') orelse break :blk 0;
        break :blk std.fmt.parseInt(i32, rest[0..end], 10) catch 0;
    };
    if (tool.spec.is_superseded(gen)) {
        try SpecTests.kill_job(link, arena, details.job, pid);
        return;
    }
    if (pid <= 0) return;
    try tool.spec.started(tool.gpa, .{
        .job = details.job,
        .pid = pid,
        .key = command,
        .log = log,
        .print = print,
        .reuse_stamp = reuse_stamp,
        .gen = gen,
    });
}

/// The capabilities codemode projects out from the next run (any thread).
pub fn set_disabled_caps(tool: *AgentTool, caps: codemode.CapabilitySet) void {
    comptime assert(@bitSizeOf(@FieldType(codemode.CapabilitySet, "bits")) <= 8);
    tool.disabled_caps_now.store(caps.bits.mask, .release);
}

/// The capabilities in force: one atomic load, no lock.
pub fn disabled_caps(tool: *const AgentTool) codemode.CapabilitySet {
    const now: codemode.CapabilitySet = .{
        .bits = .{ .mask = @intCast(tool.disabled_caps_now.load(.acquire)) },
    };
    return now.unionWith(tool.role_caps);
}

/// Whether this tool belongs to an edit-capable session (false for consultants, read-only roles
/// like reviewer/eval/oracle/summarize, and read-only policy mode).
pub fn can_edit(tool: *const AgentTool) bool {
    return !tool.consultant and !tool.disabled_caps().contains(.write);
}

pub fn bash_preference(tool: *const AgentTool) bool {
    return switch (tool.bash_preferred_next.load(.acquire)) {
        .initial => tool.bash_preferred,
        .off => false,
        .on => true,
    };
}

fn run_script(
    tool: *AgentTool,
    arena: Allocator,
    call: agent_tools.Call,
    stop: *const std.atomic.Value(bool),
) agent_tools.Result {
    const streamed = tool.find_stream(call.id);
    defer if (streamed) |slot| tool.end_stream(slot);
    const args_source: ArgsSource = if (streamed == null) .direct else .streamed;
    const args = Args.decode(arena, call.args_json, args_source) catch |e| switch (e) {
        error.OutOfMemory => return .{ .text = OUT_OF_MEMORY, .is_error = true },
        else => {
            if (streamed) |slot| {
                const s = slot.stream.?;
                if (s.config.mode == .on) {
                    admit_owner(slot, call, false, stop);
                    const cut = s.finish(arena, null, stop) catch return .{
                        .text = OUT_OF_MEMORY,
                        .is_error = true,
                    };
                    if (cut) |result| return tool.stream_result(arena, call, s, result);
                }
            }
            const deep = !trim.depth_within(call.args_json);
            return .{ .text = if (deep) PARAMS_TOO_DEEP else ARGS_ERROR, .is_error = true };
        },
    };
    const params = args.params_json(arena) catch return .{
        .text = OUT_OF_MEMORY,
        .is_error = true,
    };
    const brake_key = brake_key_of(args.code, params);
    const braked = tool.brake_refusal(arena, brake_key) catch return .{
        .text = OUT_OF_MEMORY,
        .is_error = true,
    };
    // A resume call never runs while it streams (stream.zig): it runs whole here.
    if (streamed) |slot| {
        const s = slot.stream.?;
        // The brake armed while this call streamed: drop the streamed run; the effects that
        // already ran show, else the refusal.
        if (braked) |refused| {
            if (s.config.mode != .on) return refused;
            admit_owner(slot, call, false, stop);
            const cut = s.finish(arena, null, stop) catch return .{
                .text = OUT_OF_MEMORY,
                .is_error = true,
            };
            const result = cut orelse return refused;
            const noted = tool.note_run(arena, brake_key, result) catch return .{
                .text = OUT_OF_MEMORY,
                .is_error = true,
            };
            return tool.stream_result(arena, call, s, noted);
        }
        // `on` mode: the statements ran while the arguments streamed; take that run.
        if (s.config.mode == .on) {
            // A different final script must not admit the streamed script's owner calls. The
            // streamed run has no `params`: a script that names them runs whole.
            const whole = resume_module.is_resume(args.code) or
                waits_params(args.params != null, args.code);
            const source = if (whole) null else args.code;
            admit_owner(slot, call, if (source) |code| s.matches(code) else false, stop);
            const done = s.finish(arena, source, stop) catch return .{
                .text = OUT_OF_MEMORY,
                .is_error = true,
            };
            if (done) |result| {
                const noted = tool.note_run(arena, brake_key, result) catch return .{
                    .text = OUT_OF_MEMORY,
                    .is_error = true,
                };
                return tool.stream_result(arena, call, s, noted);
            }
        }
    }
    // Only the direct entry selects a language from the arguments.
    _ = args.selected_language() orelse return .{ .text = LUA_ONLY, .is_error = true };
    if (braked) |refused| return refused;
    if (tool.path_guard_refusal(arena, args.code) catch return .{
        .text = OUT_OF_MEMORY,
        .is_error = true,
    }) |refused| return refused;
    var rewind: seam.RewindCatalog = undefined;
    const catalog = if (call.rewind) |owner| joined: {
        rewind = seam.RewindCatalog.init(tool.gpa, tool.io, tool.catalog) catch return .{
            .text = OUT_OF_MEMORY,
            .is_error = true,
        };
        rewind.admit(owner, stop);
        break :joined rewind.catalog();
    } else tool.catalog;
    defer if (call.rewind != null) rewind.deinit(tool.gpa);
    var policy: NestedPolicy = .{
        .gate = tool.gate,
        .io = tool.io,
        .call_id = call.id,
        .stop = stop,
        .approval = call.approval,
    };
    if (tool.coordination) |c| if (c.clear_into_cache) |clr| clr(c.context);
    defer if (tool.coordination) |c| if (c.clear_into_cache) |clr| clr(c.context);
    const started = std.Io.Timestamp.now(tool.io, .awake);
    const result = codemode.run(tool.gpa, arena, catalog, args.code, .{
        .params = params,
        .stop = stop,
        .steered = call.steered,
        .observer = call.observer,
        .parent_call_id = call.id,
        .budget_inputs = call.budget_inputs,
        .io = tool.io,
        .prerun = codemode.Prerun.bind(tool.prerun, call.id),
        .gate = policy.evaluator_gate(),
        .coordination = tool.coordination,
        .virtual_handles = tool.virtual_handles,
        .standalone_claims = tool.standalone_claims,
        .checks = tool.checks,
        .log_dir = tool.log_dir,
        .spec = tool.spec_link(),
        .test_reuse = if (tool.test_harness) |harness| &harness.test_reuse else null,
        .prefetched = if (streamed) |slot| slot.stream.?.reads() else &.{},
        .prerun_known = if (streamed) |slot| slot.stream.?.prerun_refused(args.code) else null,
        .env = tool.env,
        .files = tool.files(),
        .root = tool.root(),
        .notes = true,
        .outcome_changed = &tool.outcome_changed,
        .session_store = &tool.session_store,
        .store_allocator = tool.gpa,
        .kept = if (tool.outcome.contains(.@"resume")) &tool.kept else null,
        .explore = &tool.explore,
        .outcome = tool.outcome,
        .bash_preferred = tool.bash_preference(),
        .loop_notes = true,
        .reject_loops = true,
        .disabled_caps = tool.disabled_caps(),
        .takes_images = call.takes_images,
    }) catch return .{ .text = OUT_OF_MEMORY, .is_error = true };
    const noted = tool.note_run(arena, brake_key, result) catch return .{
        .text = OUT_OF_MEMORY,
        .is_error = true,
    };
    return tool.result_with_details(
        arena,
        call,
        noted,
        started.untilNow(tool.io, .awake).toMilliseconds(),
    ) catch .{ .text = OUT_OF_MEMORY, .is_error = true };
}

/// The loop brake key of a call: its canonical script, and its `params` JSON when it has one, so
/// the same script with other params is another call.
fn brake_key_of(code: []const u8, params: []const u8) u64 {
    const key = loop_brake.canonical_key(code);
    if (params.len == 0) return key;
    return std.hash.Wyhash.hash(key, params);
}

/// A call with `params` whose script names them: its streamed run (which has no params) must
/// not run it; the call runs whole at its end.
fn waits_params(has_params: bool, code: []const u8) bool {
    return has_params and Stream.names_params(code);
}

/// The refusal of a script that the session's loop brake stops (loop_brake.zig); null: the
/// script runs.
fn brake_refusal(
    tool: *AgentTool,
    arena: Allocator,
    key: u64,
) Allocator.Error!?agent_tools.Result {
    const store = &tool.session_store;
    const verdict = verdict: {
        store.mutex.lockUncancelable(tool.io);
        defer store.mutex.unlock(tool.io);
        break :verdict store.brake.check(key, now_ms(tool.io));
    };
    return switch (verdict) {
        .allow, .warn => null,
        .refuse => |info| .{
            .text = try arena.print(
                "[{s}]\n{s}",
                .{ loop_brake.REFUSED_HEAD, try loop_brake.refusal_text(arena, info) },
            ),
            .is_error = true,
        },
    };
}

/// Upfront refusal when the session's path-miss guard is locked and `code` guesses another
/// literal nonexistent path without running a discovery query.
fn path_guard_refusal(
    tool: *AgentTool,
    arena: Allocator,
    code: []const u8,
) Allocator.Error!?agent_tools.Result {
    const store = &tool.session_store;
    const blocked = blk: {
        store.mutex.lockUncancelable(tool.io);
        defer store.mutex.unlock(tool.io);
        break :blk store.path_guard.check_locked(tool.io, tool.root(), code);
    };
    const info = blocked orelse return null;
    return .{
        .text = try path_miss_guard.blocked_text(arena, tool.io, tool.root(), info),
        .is_error = true,
    };
}

/// Notes a finished run in the session's loop brake and path-miss guard. When repeated missing-path
/// guesses cross WARN_AT or LOCK_AT, appends an enforcement note with the folder's real entries.
fn note_run(
    tool: *AgentTool,
    arena: Allocator,
    key: u64,
    result: codemode.Result,
) Allocator.Error!codemode.Result {
    const store = &tool.session_store;
    const verdict = blk: {
        store.mutex.lockUncancelable(tool.io);
        defer store.mutex.unlock(tool.io);
        _ = store.brake.record(key, codemode.brake_outcome(result), now_ms(tool.io));
        break :blk store.path_guard.record(result.failed, result.text);
    };
    if (verdict == .none) return result;
    const note = try path_miss_guard.enforcement_note(arena, tool.io, tool.root(), verdict);
    if (note.len == 0) return result;
    var updated = result;
    updated.text = try std.mem.concat(arena, u8, &.{ result.text, note });
    return updated;
}
fn now_ms(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .awake).toMilliseconds();
}

fn stream_result(
    tool: *AgentTool,
    arena: Allocator,
    call: agent_tools.Call,
    s: *Stream,
    result: codemode.Result,
) agent_tools.Result {
    // The run's report (Stream.finish) dropped the kept run and kept this one when it pays.
    // Publish the held nested rows once, under the outer call.
    if (call.observer) |observer| for (s.recorded_calls()) |recorded| {
        if (!recorded.shown_start) observer.started(
            observer.context,
            recorded.number,
            recorded.name,
            recorded.args_json,
        );
        if (recorded.ended and !recorded.shown_end) observer.ended(
            observer.context,
            recorded.number,
            recorded.name,
            recorded.text,
            recorded.details_json,
            recorded.failed,
        );
    };
    var out: agent_tools.Result = tool.result_with_details(arena, call, result, s.run_ms) catch .{
        .text = OUT_OF_MEMORY,
        .is_error = true,
    };
    out.streamed = true;
    return out;
}

fn result_with_details(
    tool: *AgentTool,
    arena: Allocator,
    call: agent_tools.Call,
    result: codemode.Result,
    ms: i64,
) Allocator.Error!agent_tools.Result {
    const id = call.id;
    // A streamed run can settle outside the caller's scope: the result limit is the call's own.
    const guard: ?context_budget.WindowGuard = if (call.budget_inputs) |inputs|
        .enter_with_budget(inputs)
    else
        null;
    defer if (guard) |scope| scope.exit();
    const shown = try tool.capped(arena, id, result.text);
    if (!shown.complete) tool.invalidate_latest_read_dedup();
    const text = shown.text;
    const base = result.details_json;
    const details = if (base.len >= 2 and base[base.len - 1] == '}') try arena.print(
        "{s},\"ms\":{d},\"preview_bytes\":{d},\"output_complete\":{s}}}",
        .{ base[0 .. base.len - 1], ms, text.len, if (shown.complete) "true" else "false" },
    ) else base;
    return .{
        .text = text,
        .is_error = result.failed,
        .unflagged = result.unflagged,
        .refused = result.refused,
        .details = try result.patch_coverage.append_to(arena, id, text, details, result.failed),
        .nested = result.nested,
        .unrecorded_effect = result.unrecorded_effect,
        .tree_before = result.tree_before,
        .tree_diff = result.tree_diff,
        .tree_after = result.tree_after,
        .ops = result.ops,
        .ops_dropped = result.ops_dropped,
        .images = result.images,
    };
}

/// The result text cut to the limit of the active `ContextBudget` (cap.zig): a quarter from
/// the head, the rest from the end. The whole text, its secrets masked, goes to a spill file
/// in `log_dir`, which the cut line names; with no folder or a failed write the line names no
/// file. The cut text itself is masked with the other results, by the agent.
pub fn capped(
    tool: *AgentTool,
    arena: Allocator,
    id: []const u8,
    text: []const u8,
) Allocator.Error!Shown {
    const limits: cap.Limits = if (context_budget.active()) |active|
        active.result_max
    else
        .standard;
    if (!limits.exceeded_by(text)) return .{ .text = text, .complete = true };
    const path = try tool.write_spill(arena, id, text);
    return fit_shown(arena, text, limits, tool.secrets, path);
}

/// The text a result shows.
pub const Shown = struct {
    text: []const u8,
    /// The text holds all of the result: as it is, or as compact JSON.
    complete: bool,
};

/// `text`, over `limits`, fit to them; `spill_path` names the whole text ("" none). A JSON
/// result keeps whole items in a valid envelope (trim.zig), or shows whole as compact JSON.
/// Its secrets are masked inside its strings first: a cut never keeps part of a secret, and
/// the agent's mask finds nothing to add a line to, which would end the JSON. Other text is
/// cut by cap.zig.
pub fn fit_shown(
    arena: Allocator,
    text: []const u8,
    limits: cap.Limits,
    secrets: ?*secret_mask.Known,
    spill_path: []const u8,
) Allocator.Error!Shown {
    const budget: trim.Budget = .{ .bytes = limits.bytes, .lines = limits.lines };
    if (trim.maybe_json(text)) {
        const masked = try secret_mask.mask_json(arena, text, secrets);
        if (try trim.fit_json(arena, masked.text, budget, spill_path)) |trimmed| switch (trimmed) {
            .whole => |whole| if (!limits.exceeded_by(whole)) {
                return .{ .text = whole, .complete = true };
            },
            .cut => |cut| return .{ .text = cut.json, .complete = false },
        };
    }
    if (try trim.fit_sections(arena, text, budget, spill_path)) |sectioned| {
        return .{ .text = sectioned, .complete = false };
    }
    return .{
        .text = try cap.cap_text_to(arena, text, limits, spill_path),
        .complete = false,
    };
}

/// A standalone tool's result text over the tool limit, fit as a script's JSON result is: a
/// valid envelope of whole items, or the whole compact JSON, with its secrets masked
/// (`spill_path` names the whole text, "" none). Null: the text fits, or it is no JSON that
/// fits; the tool's own cut stays (agent/tools.zig).
pub fn shape_json(
    arena: Allocator,
    text: []const u8,
    secrets: ?*secret_mask.Known,
    spill_path: []const u8,
) Allocator.Error!?[]const u8 {
    if (!cap.over(.of_text(text), cap.CAP, cap.OUT_LINES)) return null;
    if (!trim.maybe_json(text)) return null;
    const masked = try secret_mask.mask_json(arena, text, secrets);
    const budget: trim.Budget = .{ .bytes = cap.CAP, .lines = cap.OUT_LINES };
    const trimmed = try trim.fit_json(arena, masked.text, budget, spill_path) orelse return null;
    return switch (trimmed) {
        .whole => |whole| if (cap.over(.of_text(whole), cap.CAP, cap.OUT_LINES)) null else whole,
        .cut => |cut| cut.json,
    };
}

/// Writes `text` to `<log_dir>/<call id>-<hex>.txt`. The path, in `arena`; "" when there is
/// no folder or the write failed. The file is open to its owner only: it can hold secrets.
fn write_spill(
    tool: *AgentTool,
    arena: Allocator,
    id: []const u8,
    text: []const u8,
) Allocator.Error![]const u8 {
    if (tool.log_dir.len == 0) return "";
    var name: std.ArrayList(u8) = .empty;
    for (id) |byte| {
        if (name.items.len >= SPILL_NAME_MAX) break;
        const keep = std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-';
        try name.append(arena, if (keep) byte else '_');
    }
    if (name.items.len == 0) try name.appendSlice(arena, "call");
    tool.spill_number += 1;
    const now: u64 = @intCast(@max(0, std.Io.Timestamp.now(tool.io, .real).nanoseconds));
    const path = try arena.print(
        "{s}{c}{s}-{x}.txt",
        .{ tool.log_dir, std.fs.path.sep, name.items, now +% tool.spill_number },
    );
    std.Io.Dir.cwd().createDirPath(tool.io, tool.log_dir) catch return "";
    const masked = try secret_mask.replace(arena, text, tool.secrets);
    std.Io.Dir.cwd().writeFile(tool.io, .{
        .sub_path = path,
        .data = masked.text,
        .flags = .{ .permissions = spill_file.FILE_PERMISSIONS },
    }) catch return "";
    return path;
}

/// The evaluator's policy check of a script's calls: the nested refusal of the session gate.
pub const NestedPolicy = struct {
    gate: seam.Gate,
    io: ?std.Io = null,
    call_id: []const u8,
    stop: *const std.atomic.Value(bool),
    approval: ?seam.ApprovalWait,
    approval_denied: bool = false,

    /// The check as the evaluator takes it (`codemode.Options.gate`).
    pub fn evaluator_gate(policy: *NestedPolicy) codemode.Gate {
        return .{
            .context = policy,
            .check = check,
            .ended = ended,
            .bound_mode = policy.gate.bound_mode(),
        };
    }

    fn check(
        context: *anyopaque,
        arena: Allocator,
        name: []const u8,
        args_json: []const u8,
        number: u32,
    ) Allocator.Error!codemode.GateCheck {
        const policy: *NestedPolicy = @ptrCast(@alignCast(context));
        const call: seam.ToolCall = .{
            .id = policy.call_id,
            .name = name,
            .args = args_json,
            .stop = policy.stop,
            .number = number,
        };
        if (policy.io) |io| {
            const checked = try policy.gate.nested_check(
                arena,
                io,
                call,
                policy.approval,
                &policy.approval_denied,
            );
            return .{
                .refused = checked.refused,
                .write_target = checked.write_target,
                .resolved_path = checked.resolved_path,
            };
        }
        return .{ .refused = try policy.gate.nested_refusal(
            arena,
            call,
            policy.approval,
            &policy.approval_denied,
        ) };
    }

    fn ended(context: *anyopaque, name: []const u8, args_json: []const u8, text: []const u8) void {
        const policy: *NestedPolicy = @ptrCast(@alignCast(context));
        policy.gate.sandbox_refused(.{
            .id = policy.call_id,
            .name = name,
            .args = args_json,
            .stop = policy.stop,
        }, text);
    }
};

comptime {
    assert(std.mem.eql(u8, AgentTool.SCHEMAS[0].name, NAME));
}
