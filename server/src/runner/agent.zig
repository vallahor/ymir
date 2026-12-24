//! The agent seam of the runner. The runner starts a turn with `prompt`, gives a steer at a
//! message boundary with `steer`, and pulls the turn's output one step at a time with `next`:
//! a message starts, its text grows by deltas, it ends, and at last the turn is done. The runner
//! turns each step into session API events. The native agent replaces `FakeAgent` behind the
//! same interface.
//!
//! Every tool call meets the policy through a `Gate` before it runs. An ask in the main session
//! comes out as an `approval`: the runner opens the user's card and gives the answer back with
//! `answer`; the turn waits until then.

const std = @import("std");
const assert = std.debug.assert;
const protocol = @import("../wire/protocol.zig");
const settings_layers = @import("../settings/layers.zig");
const payload_module = @import("../agent/payload.zig");
const provider_types = @import("../providers/types.zig");
const rewind_module = @import("../agent/rewind.zig");
const catalog_module = @import("../codemode/catalog.zig");
pub const WriteTarget = @import("../platform/write_target.zig").WriteTarget;
pub const BoundMode = @import("../platform/write_target.zig").BoundMode;
const guard = @import("../sandbox/guard.zig");
const model_catalog = @import("../catalog/model_catalog.zig");
const PolicyGate = @import("../policy/gate.zig");

pub const Notice = struct {
    text: []const u8,
    skill: ?@import("../providers/types.zig").SkillProvenance = null,
    /// Data from the runner, not user input or a request to read other files.
    literal: bool = false,
};

pub const Note = struct {
    level: protocol.NoticeLevel,
    text: []const u8,
};

pub const UserItem = struct {
    id: []const u8,
    author: protocol.Author,
    mode: protocol.TurnMode,
    input: protocol.Input,
};

pub const Delivery = enum { prompt, steer };

/// The answer to a withdrawal. `withdrawn`: the agent has no copy and will not read one.
/// `taken`: the agent read the steer or reads it now.
pub const Withdrawal = enum { withdrawn, taken };

pub const Output = union(enum) {
    /// The user input as taken into history. Valid until the next call.
    user_item: UserItem,
    /// An agent message starts.
    message_start,
    /// Text to append to the open message; valid until the next call.
    delta: []const u8,
    /// The open message ends with this whole text; valid until the next call.
    message_end: []const u8,
    /// Thinking text of the model call; valid until the next call. The runner shows it as a
    /// reasoning item until the answer or a tool call starts.
    thinking: []const u8,
    /// The turn is done.
    done,
    /// A tool call waits for the user's answer: the runner opens an approval request, then
    /// calls `answer`. The texts are valid until the next call.
    approval: Approval,
    /// No output yet: the agent calls its `Wake` when output comes. The runner waits.
    pending,
    /// A tool call starts; the texts are valid until the next call.
    tool_start: ToolStart,
    /// Throttled live tool-call argument chunk streamed before the tool runs.
    tool_args_delta: ToolArgsDelta,
    tool_status: struct { call_id: []const u8, text: []const u8 },
    /// A tool call ends; the texts are valid until the next call.
    tool_end: ToolEnd,
    /// The model request failed after the retries: the turn ends failed with this text. The
    /// open message, if any, ends failed with it.
    failure: Failure,
    /// The agent's process ended before the turn was done: the turn ends interrupted with this
    /// text, as a failure does.
    ended: []const u8,
    /// The agent's own message in the user role (a policy change): it is in the agent's
    /// history, and the runner stores it as a session item. Valid until the next call.
    notice: []const u8,
    /// A warning for the user: a `notice` item with code `notify`; the turn goes on. Valid
    /// until the next call.
    warning: []const u8,
    /// A note for the user at its level (a login renewal): a `notice` item with code
    /// `notify`; the turn goes on. Valid until the next call.
    note: Note,
    /// The provider call waits, then sends the failed request again; the turn goes on. The
    /// text is valid until the next call.
    retry_start: provider_types.Retry,
    /// The provider call's series of retries ended. The text is valid until the next call.
    retry_end: provider_types.RetryEnd,
    /// A fold completed during the turn. The summary is valid until the next call.
    compaction: Compaction,
};

pub const Compaction = struct {
    summary: []const u8,
    tokens_before: i64,
    tokens_after: i64,
    reduction_kind: protocol.ReductionKind = .history_summary,
};

pub const Compact = union(enum) {
    none,
    changed: Compaction,
    failed: []const u8,
};

pub const FailureKind = enum {
    other,
    step_limit,
};

pub const Failure = struct {
    text: []const u8,
    kind: FailureKind = .other,
    /// A step limit: the turn committed or changed files.
    progress: bool = false,
    provider_end: ?@import("../providers/transport.zig").Ended = null,
};

pub const ToolStart = struct {
    call_id: []const u8,
    name: []const u8,
    /// The arguments as JSON object text.
    args: []const u8,
    /// The call id of the tool call that runs this one (a script's call); empty: none.
    parent: []const u8 = "",
    /// The model asked for the call and it has not started: a start of the same call id
    /// without this flag follows when it runs.
    pending: bool = false,
    /// The first call carries the start of an otherwise empty assistant item.
    opens_message: bool = false,
};

pub const ToolArgsDelta = struct {
    call_id: []const u8,
    name: []const u8,
    /// Byte offset into the raw argument JSON stream where `text` appends.
    offset: usize,
    text: []const u8,
};

pub const ToolEnd = struct {
    call_id: []const u8,
    output: []const u8,
    is_error: bool = false,
    /// The tool's result details as JSON: the item's `result`. Empty: none.
    details: []const u8 = "",
    /// A script's writes and edits with their patches as JSON: the item's `x-ymir/nested`.
    /// Empty: none.
    nested: []const u8 = "",
    /// The first result closes the assistant item before the tool item completes.
    closes_message: bool = false,
};

/// What the runner reports of the agent in `session/read` and `session/stats`. The strings
/// live as long as the agent.
pub const Stats = struct {
    /// Empty: the agent has no model (the fake agent); the runner then sends no model setting.
    provider: []const u8 = "",
    model: []const u8 = "",
    context_window: i64 = 0,
    streaming: bool = false,
    /// The tokens of the last request and its answer; null: no request yet.
    context_tokens: ?i64 = null,
    input: i64 = 0,
    output: i64 = 0,
    cache_read: i64 = 0,
    cache_write: i64 = 0,
    /// US$: the cost the provider reported. An estimate never enters it.
    cost: f64 = 0,
    /// US$: model_price's estimate of the calls with no reported cost.
    estimated: f64 = 0,
    /// US$: model_price's estimate of all priced conversation calls (reported or not).
    cost_estimate: f64 = 0,
    /// Calls whose cost the provider reported, calls that model_price priced, and calls whose
    /// cost is unknown.
    reported: i64 = 0,
    estimates: i64 = 0,
    cost_estimates: i64 = 0,
    unknown: i64 = 0,
};

/// How an agent wakes the runner's loop from its own thread. `none` does nothing.
pub const Wake = struct {
    context: ?*anyopaque = null,
    function: ?*const fn (context: ?*anyopaque) void = null,

    pub const none: Wake = .{};

    pub fn call(wake: Wake) void {
        const function = wake.function orelse return;
        function(wake.context);
    }
};

pub const Approval = struct {
    call_id: []const u8,
    /// The tool's name: the card's title asks for it (empty: no name).
    tool: []const u8 = "",
    /// What runs: the call's `command` argument, else its `path` argument, else its raw JSON
    /// arguments.
    what: []const u8,
    /// The card of a policy rule that asks: `The <source> policy asks: <rule>`. Empty: the
    /// mode asks, and the card offers only once and deny.
    policy: []const u8 = "",
    /// The audit row of the ask (0: none): the runner records the answer there.
    audit_id: i64 = 0,
    /// The identity of the live agent wait, even when no audit row exists.
    nonce: ApprovalNonce = .none,
    /// The asked actions as `<kind> <target>`, each ended by a 0 byte: what a session or
    /// project answer grants.
    asked: []const u8 = "",
    /// The model's text when the answer is deny: the mode's or the rule's refusal. A gate
    /// with no policy keeps the plain text.
    refused: []const u8 = FakeAgent.USER_DENIED,
};

/// Where the user's session and project grants go: the policy check that the next calls
/// meet. `none` keeps nothing, so such an answer allows only the asked call.
pub const GrantSink = struct {
    context: ?*anyopaque = null,
    grant_fn: ?*const fn (context: ?*anyopaque, entry: []const u8) error{OutOfMemory}!void = null,

    pub const none: GrantSink = .{};

    pub fn grant(sink: GrantSink, entry: []const u8) error{OutOfMemory}!void {
        const grant_fn = sink.grant_fn orelse return;
        return grant_fn(sink.context, entry);
    }
};

/// Where the runner sends each new set of settings in force: the policy check builds its
/// policy from it, rules and mode, in the same step as the swap. `none` keeps the policy as
/// it is.
pub const PolicySink = struct {
    context: ?*anyopaque = null,
    swap_fn: ?*const fn (context: ?*anyopaque, stack: *const settings_layers
        .Stack, mode_written: bool) error{OutOfMemory}!void = null,
    roots_file_fn: ?*const fn (
        context: ?*anyopaque,
        arena: std.mem.Allocator,
        path: []const u8,
    ) error{OutOfMemory}!bool = null,
    read_fn: ?*const fn (
        context: ?*anyopaque,
        arena: std.mem.Allocator,
        path: []const u8,
    ) error{OutOfMemory}!bool = null,
    /// Policy gate behind this sink for thread-safe cached-root read checks; outlives the runner
    /// and its background finds. Null for `PolicySink.none`.
    gate: ?*PolicyGate = null,

    pub const none: PolicySink = .{};
    pub const ROOTS_FILE_REFUSAL = "roots_file: the shell sandbox did not protect this file " ++
        "at session start. Use a file in .ymir/roots.d (make that folder before the session " ++
        "starts) or a roots file that the session started with.";

    /// True when a shell started before this call cannot change the roots file at `path`.
    pub fn allows_roots_file(
        sink: PolicySink,
        arena: std.mem.Allocator,
        path: []const u8,
    ) error{OutOfMemory}!bool {
        const roots_file_fn = sink.roots_file_fn orelse return true;
        return roots_file_fn(sink.context, arena, path);
    }

    /// True when the read policy lets a background read see the absolute `path`: no card and
    /// no audit row. `none` has no policy: every path is allowed.
    pub fn allows_read(
        sink: PolicySink,
        arena: std.mem.Allocator,
        path: []const u8,
    ) error{OutOfMemory}!bool {
        const read_fn = sink.read_fn orelse return true;
        return read_fn(sink.context, arena, path);
    }

    /// Builds the policy of `stack` and puts it in force; on failure the old policy stays.
    /// `mode_written`: a settings write named `mode`, so the merged `mode` setting replaces the
    /// mode that the start took from the environment (YMIR_SECURITY).
    pub fn swap(
        sink: PolicySink,
        stack: *const settings_layers.Stack,
        mode_written: bool,
    ) error{OutOfMemory}!void {
        const swap_fn = sink.swap_fn orelse return;
        return swap_fn(sink.context, stack, mode_written);
    }
};

/// Where the runner reads the session's parts outside it again (reload_settings{}): the
/// skills at once, the MCP servers when it calls `mcp` at the start of the next turn. `none`
/// reloads neither.
pub const ReloadSink = struct {
    context: ?*anyopaque = null,
    skills_fn: ?*const fn (
        context: ?*anyopaque,
        work: []const u8,
    ) error{OutOfMemory}!SkillCounts = null,
    mcp_fn: ?*const fn (context: ?*anyopaque) error{OutOfMemory}!void = null,

    pub const none: ReloadSink = .{};

    /// The count of skills before and after a reload.
    pub const SkillCounts = struct { before: u32, after: u32 };

    /// Finds the skills of `work` (empty: none of the tree) and of the home again; the agent
    /// sees the new list from its next request.
    pub fn skills(sink: ReloadSink, work: []const u8) error{OutOfMemory}!SkillCounts {
        const skills_fn = sink.skills_fn orelse return .{ .before = 0, .after = 0 };
        return skills_fn(sink.context, work);
    }

    /// Stops the MCP servers and starts the trusted and enabled ones again; the agent is idle.
    pub fn mcp(sink: ReloadSink) error{OutOfMemory}!void {
        const mcp_fn = sink.mcp_fn orelse return;
        return mcp_fn(sink.context);
    }
};

/// The agent backends of a session (`--backend`, session/create's `backend`); the tags are
/// the wire names.
pub const Backend = enum {
    ymir,
    /// The agent with no model, for tests.
    fake,
    @"claude-code",
    antigravity,
    codex,
};

/// Where the runner moves a session between backends. `to_ymir_fn` supports the legacy cold
/// claude-code move; `switch_backend_fn` and `target_backend_fn` enable unified on-the-fly
/// backend switching across ymir, antigravity, and claude-code. `none`: the session keeps its
/// backend (for example an oracle).
pub const BackendSink = struct {
    context: ?*anyopaque = null,
    to_ymir_fn: ?*const fn (context: ?*anyopaque) void = null,
    switch_backend_fn: ?*const fn (context: ?*anyopaque, target: Backend) void = null,
    target_backend_fn: ?*const fn (context: ?*anyopaque, model: []const u8) ?Backend = null,
    native_models_fn: ?*const fn (?*anyopaque, std.mem.Allocator) error{OutOfMemory}![]const Model =
        null,

    pub const none: BackendSink = .{};

    pub fn can_move(sink: BackendSink) bool {
        return sink.to_ymir_fn != null;
    }

    /// Whether the session supports unified on-the-fly switching across all backends.
    pub fn can_switch(sink: BackendSink) bool {
        return sink.switch_backend_fn != null and sink.target_backend_fn != null;
    }

    /// Resolves the target backend for `model` (`provider/id`), or null to keep the current one.
    pub fn target_backend(sink: BackendSink, model: []const u8) ?Backend {
        const f = sink.target_backend_fn orelse return null;
        return f(sink.context, model);
    }

    /// Switches the active backend to `target` without recreating the session.
    pub fn switch_backend(sink: BackendSink, target: Backend) void {
        const f = sink.switch_backend_fn.?;
        f(sink.context, target);
    }

    /// The models the runner can offer before leaving the child backend.
    pub fn native_models(
        sink: BackendSink,
        arena: std.mem.Allocator,
    ) error{OutOfMemory}![]const Model {
        const models = sink.native_models_fn orelse return &.{};
        return models(sink.context, arena);
    }

    /// The session's turns run on ymir's agent from now on; the idle claude child ends.
    pub fn to_ymir(sink: BackendSink) void {
        const to_ymir_fn = sink.to_ymir_fn.?;
        to_ymir_fn(sink.context);
    }
};

/// A tool call as the model makes it.
pub const ToolCall = struct {
    id: []const u8,
    name: []const u8,
    /// The arguments as a JSON object.
    args: []const u8,
    /// The stop of the turn that makes the call, valid for the check; null: none. A stop ends
    /// a check that waits for an answer.
    stop: ?*const std.atomic.Value(bool) = null,
    /// A previous ask in this script was denied. Allows and policy denies still apply.
    ask_denied: bool = false,
    /// The call's number in its codemode script (`id` is the script's call): its audit row
    /// names `<id>/<number>`. 0: a direct call.
    number: u32 = 0,
};

/// The agent's checkpoint/rewind engine. A script only schedules the history change.
pub const RewindTools = struct {
    context: *anyopaque,
    call: *const fn (
        context: *anyopaque,
        arena: std.mem.Allocator,
        name: rewind_module.Name,
        args_json: []const u8,
    ) rewind_module.Result,
};

/// Overlays the two agent-owned tools on a single script's catalog. A streamed script can
/// discover these tools early but must wait for admission before touching the agent's state.
pub const RewindCatalog = struct {
    io: std.Io,
    inner: catalog_module.Catalog,
    tools: []const catalog_module.Tool,
    ready: std.Io.Event = .unset,
    admission: ?Admission = null,
    pending: ?Pending = null,

    const Admission = struct {
        owner: RewindTools,
        stop: *const std.atomic.Value(bool),
    };
    const Pending = struct { name: rewind_module.Name, args: []const u8 };
    // Bits 26 through 31 belong to the session catalog layers below this one.
    const OWNER_BIT: u32 = 1 << 25;
    const OWNER_ID: catalog_module.CallId = @fromBackingInt(OWNER_BIT);
    const TOOLS = build: {
        var entries: [rewind_module.SCHEMAS.len]catalog_module.Tool = undefined;
        for (rewind_module.SCHEMAS, &entries) |schema, *tool| tool.* = .{
            .name = schema.name,
            .description = schema.description,
            .schema_json = schema.schema,
            .effect = .agents,
        };
        break :build entries;
    };

    pub fn init(
        gpa: std.mem.Allocator,
        io: std.Io,
        inner: catalog_module.Catalog,
    ) error{OutOfMemory}!RewindCatalog {
        return .{
            .io = io,
            .inner = inner,
            .tools = try std.mem.concat(gpa, catalog_module.Tool, &.{ inner.list(), &TOOLS }),
        };
    }

    pub fn deinit(overlay: *RewindCatalog, gpa: std.mem.Allocator) void {
        assert(overlay.pending == null);
        gpa.free(overlay.tools);
        overlay.* = undefined;
    }

    /// The waiting script may now call the owner. The caller waits for it before using the
    /// rewind state again. Null `owner` wakes a discarded stream without running the tool.
    pub fn admit(
        overlay: *RewindCatalog,
        owner: ?RewindTools,
        stop: *const std.atomic.Value(bool),
    ) void {
        assert(!overlay.ready.isSet());
        if (owner) |binding| overlay.admission = .{ .owner = binding, .stop = stop };
        overlay.ready.set(overlay.io);
    }

    /// Unblock an unadmitted script before joining its thread.
    pub fn discard(overlay: *RewindCatalog) void {
        overlay.ready.set(overlay.io);
    }

    pub fn catalog(overlay: *RewindCatalog) catalog_module.Catalog {
        return .{ .context = overlay, .vtable = &.{
            .list = list,
            .start = start,
            .wait = wait,
            .access = access,
        } };
    }

    fn access(
        context: *anyopaque,
        arena: std.mem.Allocator,
    ) error{OutOfMemory}!?catalog_module.Access {
        const overlay: *RewindCatalog = @ptrCast(@alignCast(context));
        return overlay.inner.access(arena);
    }

    fn list(context: *anyopaque) []const catalog_module.Tool {
        const overlay: *RewindCatalog = @ptrCast(@alignCast(context));
        return overlay.tools;
    }

    fn start(
        context: *anyopaque,
        name: []const u8,
        args: []const u8,
        options: catalog_module.StartOptions,
        stop: *const std.atomic.Value(bool),
    ) catalog_module.StartError!catalog_module.CallId {
        const overlay: *RewindCatalog = @ptrCast(@alignCast(context));
        const tool = rewind_module.name_of(name) orelse {
            const id = try overlay.inner.start_with(name, args, options, stop);
            assert(@backingInt(id) & OWNER_BIT == 0);
            return id;
        };
        assert(overlay.pending == null);
        // Calls with effects take the start/wait path together; they are never prefetched.
        overlay.pending = .{ .name = tool, .args = args };
        return OWNER_ID;
    }

    fn wait(
        context: *anyopaque,
        id: catalog_module.CallId,
        arena: std.mem.Allocator,
    ) error{OutOfMemory}!catalog_module.Result {
        const overlay: *RewindCatalog = @ptrCast(@alignCast(context));
        if (id != OWNER_ID) return overlay.inner.wait(id, arena);
        const pending = overlay.pending.?;
        overlay.pending = null;
        overlay.ready.waitUncancelable(overlay.io);
        const interrupted: catalog_module.Result = .{ .text = "interrupted", .failed = true };
        const admission = overlay.admission orelse return interrupted;
        if (admission.stop.load(.acquire)) return interrupted;
        const owner = admission.owner;
        const result = owner.call(owner.context, arena, pending.name, pending.args);
        return .{ .text = result.text, .failed = result.is_error };
    }
};

/// Sends a nested ask to the owner of the turn, then waits for the answer as for a direct call.
pub const ApprovalWait = struct {
    context: *anyopaque,
    wait: *const fn (context: *anyopaque, approval: Approval) std.mem.Allocator.Error!Outcome,

    pub const Outcome = enum { allow, deny, stopped, unavailable };
};

pub const ApprovalNonce = enum(u64) { none = 0, _ };

pub const ApprovalKey = struct {
    call_id: []const u8,
    nonce: ApprovalNonce = .none,
};

/// The most bytes of the user's note on a deny that the model gets.
pub const NOTE_BYTES_MAX = 4096;

/// The policy's answer to a tool call. The texts are valid until the next check.
pub const GateResult = union(enum) {
    allow,
    /// The refusal text for the model.
    deny: []const u8,
    ask: Approval,
};

/// A gate decision paired with the policy-checked write handle when the call is an admitted
/// native file write (`write` or `edit`). The caller owns `write_target` and closes it.
pub const BoundResult = struct {
    result: GateResult,
    write_target: ?WriteTarget = null,
    /// The gate's single resolved target path for single-path file reads (empty otherwise).
    resolved_path: []const u8 = "",

    pub fn deinit(bound: *BoundResult, io: std.Io) void {
        if (bound.write_target) |*target| target.deinit(io);
        bound.write_target = null;
    }
};

/// Result of a nested script/plugin policy check with an optional bound write handle.
pub const NestedCheck = struct {
    refused: []const u8 = "",
    write_target: ?WriteTarget = null,
    /// The gate's single resolved target path for single-path file reads (empty otherwise).
    resolved_path: []const u8 = "",
};

/// A call's answer in a batch: the gate's answer, or a subagent's ask that is posted and that
/// `Gate.settle` waits for.
pub const Posted = union(enum) {
    result: GateResult,
    pending: *anyopaque,
};

/// A batch call's bound answer: either immediate `BoundResult` or a posted subagent ask.
pub const BoundPosted = union(enum) {
    result: BoundResult,
    pending: *anyopaque,
};

/// The policy seam of an agent: one check for every tool call. `none` allows every call.
pub const Gate = struct {
    context: ?*anyopaque = null,
    check_fn: ?*const fn (context: ?*anyopaque, call: ToolCall) GateResult = null,
    /// Check that returns an open `WriteTarget` handle for native file writes.
    check_bound_fn: ?*const fn (
        context: ?*anyopaque,
        arena: std.mem.Allocator,
        call: ToolCall,
    ) BoundResult = null,
    /// The check of a batch's call: a subagent's ask is posted and not waited for, so a batch
    /// posts all its asks before it waits for any. Null: `check`, which waits for each ask.
    post_fn: ?*const fn (
        context: ?*anyopaque,
        arena: std.mem.Allocator,
        call: ToolCall,
    ) Posted = null,
    /// Bound variant of `post_fn`; retains `WriteTarget` until `settle_bound` or `discard_bound`.
    post_bound_fn: ?*const fn (
        context: ?*anyopaque,
        arena: std.mem.Allocator,
        call: ToolCall,
    ) BoundPosted = null,
    /// Waits for the answer to a posted ask. Set with `post_fn`.
    settle_fn: ?*const fn (
        context: ?*anyopaque,
        arena: std.mem.Allocator,
        pending: *anyopaque,
    ) GateResult = null,
    /// Bound variant of `settle_fn`.
    settle_bound_fn: ?*const fn (
        context: ?*anyopaque,
        arena: std.mem.Allocator,
        pending: *anyopaque,
    ) BoundResult = null,
    /// Closes any handle retained in a posted ask when a batch aborts before settling it.
    discard_bound_fn: ?*const fn (context: ?*anyopaque, pending: *anyopaque) void = null,
    /// The outer codemode call needs no argument-dependent check. Nested calls still check policy.
    codemode_stream: bool = false,
    /// Checks without an approval request or an audit row.
    preview_fn: ?*const fn (context: ?*anyopaque, call: ToolCall) bool = null,
    /// Writes the audit row of a call that the OS sandbox refused. Null: no row.
    sandbox_fn: ?*const fn (context: ?*anyopaque, call: ToolCall) void = null,
    /// The live write mode: `.required` while the policy is on. Null: `.optional`.
    bound_mode_fn: ?*const fn (context: ?*anyopaque) BoundMode = null,

    pub fn bound_mode(gate: Gate) BoundMode {
        const mode = gate.bound_mode_fn orelse return .optional;
        return mode(gate.context);
    }

    pub fn allows_codemode_stream(gate: Gate) bool {
        return gate.check_fn == null or gate.codemode_stream;
    }

    pub fn allows_early(gate: Gate, call: ToolCall) bool {
        if (gate.preview_fn) |preview| return preview(gate.context, call);
        return gate.check_fn == null;
    }

    pub fn nested_refusal(
        gate: Gate,
        arena: std.mem.Allocator,
        original: ToolCall,
        waiter: ?ApprovalWait,
        denied: *bool,
    ) std.mem.Allocator.Error![]const u8 {
        var call = original;
        call.ask_denied = denied.*;
        return switch (gate.check(call)) {
            .allow => "",
            .deny => |text| try arena.dupe(u8, text),
            .ask => |approval| ask: {
                // The gate's texts last only until its next check: keep the refusal.
                const refused = try arena.dupe(u8, approval.refused);
                if (denied.*) break :ask refused;
                const owner = waiter orelse break :ask try arena.print(
                    "Blocked: the policy asks before {s} {s}, and a script cannot ask; " ++
                        "make this call directly.",
                    .{ call.name, approval.what },
                );
                break :ask switch (try owner.wait(owner.context, approval)) {
                    .allow => "",
                    .deny => refused: {
                        denied.* = true;
                        break :refused refused;
                    },
                    .stopped => "interrupted",
                    .unavailable => "the approval request could not be shown",
                };
            },
        };
    }

    pub fn nested_check(
        gate: Gate,
        arena: std.mem.Allocator,
        io: std.Io,
        original: ToolCall,
        waiter: ?ApprovalWait,
        denied: *bool,
    ) std.mem.Allocator.Error!NestedCheck {
        var call = original;
        call.ask_denied = denied.*;
        var bound = gate.check_bound(arena, call);
        errdefer bound.deinit(io);
        switch (bound.result) {
            .allow => {
                const target = bound.write_target;
                bound.write_target = null;
                return .{
                    .refused = "",
                    .write_target = target,
                    .resolved_path = bound.resolved_path,
                };
            },
            .deny => |text| {
                bound.deinit(io);
                return .{ .refused = try arena.dupe(u8, text) };
            },
            .ask => |approval| {
                const refused = try arena.dupe(u8, approval.refused);
                if (denied.*) {
                    bound.deinit(io);
                    return .{ .refused = refused };
                }
                const owner = waiter orelse {
                    bound.deinit(io);
                    return .{ .refused = try arena.print(
                        "Blocked: the policy asks before {s} {s}, and a script cannot ask; " ++
                            "make this call directly.",
                        .{ call.name, approval.what },
                    ) };
                };
                return switch (try owner.wait(owner.context, approval)) {
                    .allow => blk: {
                        const target = bound.write_target;
                        bound.write_target = null;
                        break :blk .{
                            .refused = "",
                            .write_target = target,
                            .resolved_path = bound.resolved_path,
                        };
                    },
                    .deny => blk: {
                        bound.deinit(io);
                        denied.* = true;
                        break :blk .{ .refused = refused };
                    },
                    .stopped => blk: {
                        bound.deinit(io);
                        break :blk .{ .refused = "interrupted" };
                    },
                    .unavailable => blk: {
                        bound.deinit(io);
                        break :blk .{ .refused = "the approval request could not be shown" };
                    },
                };
            },
        }
    }

    pub const none: Gate = .{};

    pub fn check(gate: Gate, call: ToolCall) GateResult {
        const check_fn = gate.check_fn orelse return .allow;
        return check_fn(gate.context, call);
    }

    pub fn check_bound(gate: Gate, arena: std.mem.Allocator, call: ToolCall) BoundResult {
        if (gate.check_bound_fn) |f| return f(gate.context, arena, call);
        return .{ .result = gate.check(call) };
    }

    /// The check of one call of a batch; the pending ask's data lives in `arena`.
    pub fn post(gate: Gate, arena: std.mem.Allocator, call: ToolCall) Posted {
        const post_fn = gate.post_fn orelse return .{ .result = gate.check(call) };
        return post_fn(gate.context, arena, call);
    }

    pub fn post_bound(gate: Gate, arena: std.mem.Allocator, call: ToolCall) BoundPosted {
        if (gate.post_bound_fn) |f| return f(gate.context, arena, call);
        if (gate.post_fn) |f| return switch (f(gate.context, arena, call)) {
            .result => |res| .{ .result = .{ .result = res } },
            .pending => |pending| .{ .pending = pending },
        };
        return .{ .result = gate.check_bound(arena, call) };
    }

    pub fn settle(gate: Gate, arena: std.mem.Allocator, pending: *anyopaque) GateResult {
        return gate.settle_fn.?(gate.context, arena, pending);
    }

    pub fn settle_bound(gate: Gate, arena: std.mem.Allocator, pending: *anyopaque) BoundResult {
        if (gate.settle_bound_fn) |f| return f(gate.context, arena, pending);
        return .{ .result = gate.settle(arena, pending) };
    }

    pub fn discard_bound(gate: Gate, pending: *anyopaque) void {
        if (gate.discard_bound_fn) |f| f(gate.context, pending);
    }

    /// A result with the sandbox hint: the OS sandbox refused the call, so the audit log gets
    /// its row. A direct call and a script's call both come here.
    pub fn sandbox_refused(gate: Gate, call: ToolCall, text: []const u8) void {
        const sandbox_fn = gate.sandbox_fn orelse return;
        if (std.mem.find(u8, text, guard.HINT) == null) return;
        sandbox_fn(gate.context, call);
    }
};

/// A model that the agent can run, as `model/list` shows it.
pub const Model = struct {
    provider: []const u8,
    id: []const u8,
    name: []const u8 = "",
    context_window: i64 = 0,
    /// The effort levels the route offers for the model; empty: none or not known.
    efforts: model_catalog.Efforts = .empty,
    /// The route's default effort level for the model; null when none or not known.
    default_effort: ?model_catalog.Effort = null,
    /// True when the route marks the model overflow/hidden (under "more" in the picker).
    hidden: bool = false,
    /// The provider's credential is a subscription or OAuth login, not an API key.
    login: bool = false,
    /// Freshness of the list this row came from; null when unknown.
    origin: ?model_catalog.Origin = null,
    /// True when dynamic catalog discovery for this provider has not settled yet.
    discovery_pending: bool = false,
};

/// Status of one route's dynamic model catalog for `model/list`.
pub const Catalog = struct {
    provider: []const u8,
    origin: model_catalog.Origin,
    age_s: i64 = 0,
    failure: ?model_catalog.Failure = null,
};
/// Controls whether `Agent.models_with_mode` returns immediately from cached/seed data or waits
/// (bounded) for in-flight catalog discovery to settle.
pub const ModelQueryMode = enum {
    cached,
    settled,
};

pub const Agent = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Starts a turn with the user's input. The agent is idle.
        prompt: *const fn (context: *anyopaque, input: protocol.Input) error{OutOfMemory}!void,
        /// Adds input after the last message. False: keep it queued in the runner.
        steer: *const fn (context: *anyopaque, input: protocol.Input) error{OutOfMemory}!bool,
        /// A user steer is queued for the next model request.
        steer_pending: ?*const fn (context: *anyopaque) bool = null,
        /// Delivers a user item. Null: use prompt/steer and publish the raw item instead.
        /// False: the steer stays queued. True: the agent emits the user item when taken. The
        /// item of a prompt is the first output of its turn.
        submit: ?*const fn (
            context: *anyopaque,
            item: UserItem,
            delivery: Delivery,
            model_prefix: []const u8,
        ) error{OutOfMemory}!?bool = null,
        /// Removes the unread steer `id` that `submit` accepted; also after `abort` or the
        /// turn's last output. An agent with `submit` for steers has it.
        withdraw: ?*const fn (context: *anyopaque, id: []const u8) Withdrawal = null,
        /// Exchanges the places of the unread steers `a` and `b` that `submit` accepted. False: one
        /// of them is taken and nothing changes. An agent with `submit` for steers has it.
        swap_steers: ?*const fn (context: *anyopaque, a: []const u8, b: []const u8) bool = null,
        /// Stops the running turn; false: no turn runs.
        abort: *const fn (context: *anyopaque) bool,
        /// The next output of the running turn; null: no turn runs.
        next: *const fn (context: *anyopaque) ?Output,
        /// The user's answer to the open approval of `call_id`. The turn goes on.
        answer: *const fn (context: *anyopaque, key: ApprovalKey, allow: bool) void,
        /// The user's deny of the open approval with a note for the model (1 to
        /// NOTE_BYTES_MAX bytes). Null: the agent shows no note, and `deny` answers no.
        deny_note: ?*const fn (context: *anyopaque, key: ApprovalKey, note: []const u8) void =
            null,
        /// The model, the window and the token counts so far.
        stats: *const fn (context: *anyopaque) Stats,
        /// The model of the next turn: the `model` setting in force as `provider/id`, empty
        /// when none is set. The runner calls it before each `prompt`; null: the agent keeps
        /// its own model.
        select_model: ?*const fn (context: *anyopaque, model: []const u8) error{OutOfMemory}!void =
            null,
        /// The models that the agent lists, in `arena`; null: none.
        models: ?*const fn (context: *anyopaque, arena: std.mem
            .Allocator) error{OutOfMemory}![]const Model = null,
        /// Mode-aware model listing; null falls back to `models`.
        models_with_mode: ?*const fn (
            context: *anyopaque,
            arena: std.mem.Allocator,
            mode: ModelQueryMode,
        ) error{OutOfMemory}![]const Model = null,
        /// Per-route catalog status rows (origin, age, last failure) for `model/list`.
        catalogs: ?*const fn (context: *anyopaque, arena: std.mem
            .Allocator) error{OutOfMemory}![]const Catalog = null,
        /// The agent can run `model` (`provider/id`); null: only a listed model.
        usable: ?*const fn (context: *anyopaque, arena: std.mem
            .Allocator, model: []const u8) error{OutOfMemory}!bool = null,
        /// The model that the agent is set to run (`provider/id`), also one that it cannot
        /// run; empty: none. Null: the model of `stats`.
        selected: ?*const fn (context: *anyopaque) []const u8 = null,
        /// The capture of the last provider request: the newest history row it sent (0:
        /// none). Null: the agent has no such rows, so it has no oracle seed.
        capture: ?*const fn (context: *anyopaque) i64 = null,
        /// The `x-ymir/payload` value of the last request, in `arena`. Null: the agent sends
        /// no requests, so the value says that none went out.
        payload: ?*const fn (context: *anyopaque, arena: std.mem
            .Allocator) error{OutOfMemory}![]const u8 = null,
        /// A hidden text for the model's next request (a skill's text): no turn and no user
        /// item. Null: the agent sends no requests, so it drops the text.
        notice: ?*const fn (context: *anyopaque, value: Notice) error{OutOfMemory}!void = null,
        /// Compacts idle history or schedules a fold during a turn. Text is valid in `arena`.
        compact: ?*const fn (
            context: *anyopaque,
            arena: std.mem.Allocator,
            instructions: []const u8,
        ) error{OutOfMemory}!Compact = null,
    };

    pub fn prompt(agent: Agent, input: protocol.Input) error{OutOfMemory}!void {
        return agent.vtable.prompt(agent.context, input);
    }

    pub fn steer(agent: Agent, input: protocol.Input) error{OutOfMemory}!bool {
        return agent.vtable.steer(agent.context, input);
    }

    pub fn steer_pending(agent: Agent) bool {
        const pending = agent.vtable.steer_pending orelse return false;
        return pending(agent.context);
    }

    pub fn submit(
        agent: Agent,
        item: UserItem,
        delivery: Delivery,
        model_prefix: []const u8,
    ) error{OutOfMemory}!?bool {
        const function = agent.vtable.submit orelse return null;
        return function(agent.context, item, delivery, model_prefix);
    }

    pub fn withdraw(agent: Agent, id: []const u8) Withdrawal {
        // An agent without it holds no unread copy.
        const function = agent.vtable.withdraw orelse return .withdrawn;
        return function(agent.context, id);
    }

    pub fn swap_steers(agent: Agent, a: []const u8, b: []const u8) bool {
        const function = agent.vtable.swap_steers orelse return false;
        return function(agent.context, a, b);
    }

    pub fn abort(agent: Agent) bool {
        return agent.vtable.abort(agent.context);
    }

    pub fn next(agent: Agent) ?Output {
        return agent.vtable.next(agent.context);
    }

    pub fn answer(agent: Agent, key: ApprovalKey, allow: bool) void {
        agent.vtable.answer(agent.context, key, allow);
    }

    /// The user's deny of the open approval, with the note for the model (empty: none).
    pub fn deny(agent: Agent, key: ApprovalKey, note: []const u8) void {
        assert(note.len <= NOTE_BYTES_MAX);
        if (note.len > 0) {
            if (agent.vtable.deny_note) |deny_note| return deny_note(agent.context, key, note);
        }
        agent.vtable.answer(agent.context, key, false);
    }

    pub fn compact(agent: Agent, arena: std.mem.Allocator) error{OutOfMemory}!Compact {
        return agent.compact_with(arena, "");
    }

    pub fn compact_with(
        agent: Agent,
        arena: std.mem.Allocator,
        instructions: []const u8,
    ) error{OutOfMemory}!Compact {
        const compact_fn = agent.vtable.compact orelse return .none;
        return compact_fn(agent.context, arena, instructions);
    }

    pub fn stats(agent: Agent) Stats {
        return agent.vtable.stats(agent.context);
    }

    pub fn select_model(agent: Agent, model: []const u8) error{OutOfMemory}!void {
        const select_fn = agent.vtable.select_model orelse return;
        return select_fn(agent.context, model);
    }

    pub fn models(agent: Agent, arena: std.mem.Allocator) error{OutOfMemory}![]const Model {
        return agent.models_with_mode(arena, .cached);
    }

    pub fn models_with_mode(
        agent: Agent,
        arena: std.mem.Allocator,
        mode: ModelQueryMode,
    ) error{OutOfMemory}![]const Model {
        if (agent.vtable.models_with_mode) |models_fn| {
            return models_fn(agent.context, arena, mode);
        }
        const models_fn = agent.vtable.models orelse return &.{};
        return models_fn(agent.context, arena);
    }

    pub fn catalogs(agent: Agent, arena: std.mem.Allocator) error{OutOfMemory}![]const Catalog {
        const catalogs_fn = agent.vtable.catalogs orelse return &.{};
        return catalogs_fn(agent.context, arena);
    }

    pub fn usable(
        agent: Agent,
        arena: std.mem.Allocator,
        model: []const u8,
    ) error{OutOfMemory}!bool {
        if (agent.vtable.usable) |usable_fn| return usable_fn(agent.context, arena, model);
        return listed(try agent.models(arena), model);
    }

    /// The model that the agent is set to run (`provider/id`), in `arena` when it is made
    /// from `stats`; empty: none.
    pub fn selected(agent: Agent, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        if (agent.vtable.selected) |selected_fn| {
            const model = selected_fn(agent.context);
            if (model.len > 0) return model;
        }
        const of = agent.stats();
        if (of.provider.len == 0 or of.model.len == 0) return "";
        return arena.print("{s}/{s}", .{ of.provider, of.model });
    }

    pub fn capture(agent: Agent) i64 {
        const capture_fn = agent.vtable.capture orelse return 0;
        return capture_fn(agent.context);
    }

    pub fn payload(agent: Agent, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        if (agent.vtable.payload) |payload_fn| return payload_fn(agent.context, arena);
        var out: std.Io.Writer.Allocating = .init(arena);
        payload_module.write(&out.writer, payload_module.NONE) catch return error.OutOfMemory;
        return out.written();
    }

    pub fn notice(agent: Agent, text: []const u8) error{OutOfMemory}!void {
        return agent.send_notice(.{ .text = text });
    }

    pub fn send_notice(agent: Agent, value: Notice) error{OutOfMemory}!void {
        const notice_fn = agent.vtable.notice orelse return;
        return notice_fn(agent.context, value);
    }
};

/// `model` (`provider/id`) is one of `list`.
pub fn listed(list: []const Model, model: []const u8) bool {
    const slash = std.mem.findScalar(u8, model, '/') orelse return false;
    for (list) |entry| {
        if (std.mem.eql(u8, entry.provider, model[0..slash]) and
            std.mem.eql(u8, entry.id, model[slash + 1 ..])) return true;
    }
    return false;
}

/// An agent with no model: each user text gets one reply message, "fake reply: <text>", sent
/// in one delta. With a scripted `tool`, each prompt first makes that call through `gate`: the
/// reply then says whether it ran or why it was refused, and an ask waits for `answer`. With a
/// `guide` (no model can run the session), each prompt ends failed with the guide's text: the
/// user reads what to set up, not an echo.
pub const FakeAgent = struct {
    gpa: std.mem.Allocator,
    /// The tool call that each prompt makes first; null: none.
    tool: ?ToolCall = null,
    gate: Gate = .none,
    state: State = .idle,
    reply: std.ArrayList(u8) = .empty,
    offset: usize = 0,
    /// Steer texts not answered yet, oldest first.
    steers: std.ArrayList([]u8) = .empty,
    /// The model the runner gave for the last turn; it changes no reply.
    model: std.ArrayList(u8) = .empty,
    /// The counts of one model call; null: the agent makes no calls. A prompt's tool call is
    /// one call and each message end is one more.
    call: ?Stats = null,
    totals: Stats = .{},
    /// The capture row that the agent reports (0: none); the fake agent writes no history rows.
    capture_row: i64 = 0,
    /// The failure text of each prompt (owned); empty: the reply echoes the prompt.
    guide: []u8 = &.{},
    /// The thinking text before each reply (not owned); empty: no thinking.
    thought: []const u8 = "",

    pub const REPLY_PREFIX = "fake reply: ";
    pub const RAN_PREFIX = "fake tool ran: ";
    pub const REFUSED_PREFIX = "fake tool refused: ";
    pub const USER_DENIED = "the user denied it";
    /// The most steers waiting in one turn: the runner's queue limit.
    pub const STEERS_MAX = 64;

    const State = enum { idle, tool, waiting, think, start, deltas, ended, finish, guide };

    pub fn init(gpa: std.mem.Allocator) FakeAgent {
        return .{ .gpa = gpa };
    }

    pub fn deinit(fake: *FakeAgent) void {
        fake.clear_steers();
        fake.steers.deinit(fake.gpa);
        fake.reply.deinit(fake.gpa);
        fake.model.deinit(fake.gpa);
        fake.gpa.free(fake.guide);
        fake.* = undefined;
    }

    /// Takes `text` (owned by `gpa`; empty: no guide) as the failure text of the next prompts.
    /// The agent is idle.
    pub fn put_guide(fake: *FakeAgent, text: []u8) void {
        assert(fake.state == .idle);
        fake.gpa.free(fake.guide);
        fake.guide = text;
    }

    pub fn agent(fake: *FakeAgent) Agent {
        return .{ .context = fake, .vtable = &vtable };
    }

    const vtable: Agent.VTable = .{
        .prompt = prompt,
        .steer = steer,
        .abort = abort,
        .next = next,
        .answer = answer,
        .deny_note = deny_note,
        .stats = stats,
        .select_model = select_model,
        .capture = capture,
    };

    fn capture(context: *anyopaque) i64 {
        const fake: *FakeAgent = @ptrCast(@alignCast(context));
        return fake.capture_row;
    }

    fn select_model(context: *anyopaque, model: []const u8) error{OutOfMemory}!void {
        const fake = from(context);
        fake.model.clearRetainingCapacity();
        try fake.model.appendSlice(fake.gpa, model);
    }

    fn stats(context: *anyopaque) Stats {
        return from(context).totals;
    }

    fn count_call(fake: *FakeAgent) void {
        const call = fake.call orelse return;
        const t = &fake.totals;
        t.input += call.input;
        t.output += call.output;
        t.cache_read += call.cache_read;
        t.cache_write += call.cache_write;
        t.cost += call.cost;
        t.estimated += call.estimated;
        t.reported += call.reported;
        t.estimates += call.estimates;
        t.unknown += call.unknown;
    }

    fn from(context: *anyopaque) *FakeAgent {
        return @ptrCast(@alignCast(context));
    }

    fn set_reply(fake: *FakeAgent, text: []const u8) error{OutOfMemory}!void {
        return fake.set_text(REPLY_PREFIX, text);
    }

    fn set_text(fake: *FakeAgent, prefix: []const u8, text: []const u8) error{OutOfMemory}!void {
        fake.reply.clearRetainingCapacity();
        try fake.reply.appendSlice(fake.gpa, prefix);
        try fake.reply.appendSlice(fake.gpa, text);
        fake.offset = 0;
    }

    /// The reply after the scripted call; out of memory ends the turn.
    fn tool_reply(fake: *FakeAgent, prefix: []const u8, text: []const u8) Output {
        fake.set_text(prefix, text) catch return fake.finish_turn();
        fake.state = .deltas;
        return .message_start;
    }

    fn clear_steers(fake: *FakeAgent) void {
        for (fake.steers.items) |text| fake.gpa.free(text);
        fake.steers.clearRetainingCapacity();
    }

    fn prompt(context: *anyopaque, input: protocol.Input) error{OutOfMemory}!void {
        const fake = from(context);
        assert(fake.state == .idle);
        try fake.set_reply(input.text);
        if (fake.guide.len > 0) {
            fake.state = .guide;
            return;
        }
        fake.state = if (fake.tool != null) .tool else if (fake.thought.len > 0) .think else .start;
    }

    fn answer(context: *anyopaque, key: ApprovalKey, allow: bool) void {
        const fake = from(context);
        assert(fake.state == .waiting);
        assert(std.mem.eql(u8, key.call_id, fake.tool.?.id));
        // Out of memory ends the turn without the reply.
        if (allow) {
            fake.set_text(RAN_PREFIX, fake.tool.?.name) catch return fake.fail_answer();
        } else {
            fake.set_text(REFUSED_PREFIX, USER_DENIED) catch return fake.fail_answer();
        }
        fake.state = .start;
    }

    /// A deny with a note: the refusal ends with the note.
    fn deny_note(context: *anyopaque, key: ApprovalKey, note: []const u8) void {
        const fake = from(context);
        answer(context, key, false);
        if (fake.state != .start) return;
        fake.reply.appendSlice(fake.gpa, ": ") catch return fake.fail_answer();
        fake.reply.appendSlice(fake.gpa, note) catch return fake.fail_answer();
    }

    fn fail_answer(fake: *FakeAgent) void {
        fake.state = .finish;
    }

    fn steer(context: *anyopaque, input: protocol.Input) error{OutOfMemory}!bool {
        const fake = from(context);
        assert(fake.state != .idle);
        if (fake.steers.items.len >= STEERS_MAX) return false;
        const copy = try fake.gpa.dupe(u8, input.text);
        errdefer fake.gpa.free(copy);
        try fake.steers.append(fake.gpa, copy);
        return true;
    }

    fn abort(context: *anyopaque) bool {
        const fake = from(context);
        if (fake.state == .idle) return false;
        fake.clear_steers();
        fake.state = .idle;
        return true;
    }

    fn next(context: *anyopaque) ?Output {
        const fake = from(context);
        switch (fake.state) {
            .idle => return null,
            .tool => {
                fake.count_call();
                const call = fake.tool.?;
                switch (fake.gate.check(call)) {
                    .allow => return fake.tool_reply(RAN_PREFIX, call.name),
                    .deny => |why| return fake.tool_reply(REFUSED_PREFIX, why),
                    .ask => |approval| {
                        fake.state = .waiting;
                        return .{ .approval = approval };
                    },
                }
            },
            // The runner does not pull while an approval is open.
            .waiting => return null,
            .think => {
                fake.state = .start;
                return .{ .thinking = fake.thought };
            },
            .start => {
                fake.state = .deltas;
                return .message_start;
            },
            .deltas => {
                if (fake.offset < fake.reply.items.len) {
                    fake.offset = fake.reply.items.len;
                    return .{ .delta = fake.reply.items };
                }
                fake.state = .ended;
                fake.count_call();
                return .{ .message_end = fake.reply.items };
            },
            .ended => {
                if (fake.steers.items.len > 0) {
                    const text = fake.steers.orderedRemove(0);
                    defer fake.gpa.free(text);
                    // Out of memory ends the turn without the steer's reply.
                    fake.set_reply(text) catch {
                        fake.state = .finish;
                        return fake.finish_turn();
                    };
                    fake.state = .deltas;
                    return .message_start;
                }
                return fake.finish_turn();
            },
            .finish => return fake.finish_turn(),
            // The turn ends failed: a steer of it gets no reply either.
            .guide => {
                fake.clear_steers();
                fake.state = .idle;
                return .{ .failure = .{ .text = fake.guide } };
            },
        }
    }

    fn finish_turn(fake: *FakeAgent) Output {
        fake.state = .idle;
        return .done;
    }
};

const testing = std.testing;

test "fake agent: one reply in one delta, then a steer's reply, then done" {
    var fake = FakeAgent.init(testing.allocator);
    defer fake.deinit();
    const agent = fake.agent();
    try testing.expect(agent.next() == null);
    try testing.expect(!agent.abort());
    try agent.prompt(.{ .text = "hello there, agent" });
    try testing.expect(agent.next().? == .message_start);
    try testing.expectEqualStrings("fake reply: hello there, agent", agent.next().?.delta);
    try testing.expectEqualStrings("fake reply: hello there, agent", agent.next().?.message_end);
    try testing.expect(try agent.steer(.{ .text = "more" }));
    try testing.expect(agent.next().? == .message_start);
    try testing.expectEqualStrings("fake reply: more", agent.next().?.delta);
    try testing.expectEqualStrings("fake reply: more", agent.next().?.message_end);
    try testing.expect(agent.next().? == .done);
    try testing.expect(agent.next() == null);
}

test "fake agent: with a guide each prompt ends failed with its text and no reply; without, the echo" {
    var fake = FakeAgent.init(testing.allocator);
    defer fake.deinit();
    const agent = fake.agent();
    fake.put_guide(try testing.allocator.dupe(u8, "No model is set."));
    try agent.prompt(.{ .text = "hello" });
    try testing.expect(try agent.steer(.{ .text = "more" }));
    try testing.expectEqualStrings("No model is set.", agent.next().?.failure.text);
    try testing.expect(agent.next() == null);
    try testing.expect(!agent.abort());
    // A second prompt fails again: the agent is idle after each failure.
    try agent.prompt(.{ .text = "again" });
    try testing.expectEqualStrings("No model is set.", agent.next().?.failure.text);
    // No guide: the echo comes back.
    fake.put_guide(&.{});
    try agent.prompt(.{ .text = "hi" });
    try testing.expect(agent.next().? == .message_start);
    try testing.expectEqualStrings("fake reply: hi", agent.next().?.delta);
}

const TestGate = struct {
    result: GateResult,
    calls: u32 = 0,

    fn check(context: ?*anyopaque, call: ToolCall) GateResult {
        const gate: *TestGate = @ptrCast(@alignCast(context.?));
        assert(std.mem.eql(u8, call.name, "write"));
        gate.calls += 1;
        return gate.result;
    }

    fn of(gate: *TestGate) Gate {
        return .{ .context = gate, .check_fn = check };
    }
};

test "gate: a denied nested ask refuses later asks without a wait" {
    const mode_refused = "Blocked by ymir's ask mode (the user did not allow it).";
    var gate: TestGate = .{ .result = .{ .ask = .{
        .call_id = "c1",
        .what = "out.txt",
        .refused = mode_refused,
    } } };
    const Waiter = struct {
        waits: u32 = 0,

        fn wait(context: *anyopaque, _: Approval) std.mem.Allocator.Error!ApprovalWait.Outcome {
            const waiter: *@This() = @ptrCast(@alignCast(context));
            waiter.waits += 1;
            return .deny;
        }
    };
    var waiter: Waiter = .{};
    var denied = false;
    const owner: ApprovalWait = .{ .context = &waiter, .wait = Waiter.wait };
    const call: ToolCall = .{ .id = "c1", .name = "write", .args = "{}" };
    for (0..3) |_| {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const refused = try gate.of().nested_refusal(arena_state.allocator(), call, owner, &denied);
        try testing.expectEqualStrings(mode_refused, refused);
    }
    try testing.expectEqual(1, waiter.waits);
    try testing.expectEqual(3, gate.calls);
    try testing.expect(denied);
}

test "fake agent: the scripted tool call meets the gate" {
    var fake = FakeAgent.init(testing.allocator);
    defer fake.deinit();
    fake.tool = .{ .id = "c1", .name = "write", .args = "{\"path\":\"out.txt\"}" };
    const agent = fake.agent();
    var gate: TestGate = .{ .result = .{ .deny = "deny file.write out.txt" } };
    fake.gate = gate.of();
    try agent.prompt(.{ .text = "go" });
    try testing.expect(agent.next().? == .message_start);
    try testing.expectEqualStrings(
        "fake tool refused: deny file.write out.txt",
        agent.next().?.delta,
    );
    _ = agent.next();
    try testing.expect(agent.next().? == .done);

    gate.result = .{ .ask = .{ .call_id = "c1", .what = "out.txt", .audit_id = 3 } };
    try agent.prompt(.{ .text = "go" });
    const approval = agent.next().?.approval;
    try testing.expectEqualStrings("c1", approval.call_id);
    try testing.expectEqual(@as(i64, 3), approval.audit_id);
    try testing.expect(agent.next() == null);
    agent.answer(.{ .call_id = "c1" }, true);
    try testing.expect(agent.next().? == .message_start);
    try testing.expectEqualStrings("fake tool ran: write", agent.next().?.delta);
    _ = agent.next();
    try testing.expect(agent.next().? == .done);

    try agent.prompt(.{ .text = "go" });
    _ = agent.next().?.approval;
    agent.answer(.{ .call_id = "c1" }, false);
    _ = agent.next();
    try testing.expectEqualStrings("fake tool refused: the user denied it", agent.next().?.delta);
    try testing.expect(agent.abort());
    try testing.expectEqual(@as(u32, 3), gate.calls);
}
