//! The tool seam of the native agent and the order of a tool batch.
//!
//! The agent asks the `Tools` it was given for the schemas it sends, the lane of each call and
//! the run of one call. Tools are passed in (the server's own tools come later); a test passes
//! its own.
//!
//! The order of one answer's calls: the calls in a tree-changing lane (writes and bash) run in
//! call order, one at a time; reads are held and run together at the end, in parallel. A run of
//! write calls next to each other is one write batch: the `Hooks` get one call before it and
//! one after it, and one at the end of the turn. Results go back to the model in call order
//! whatever the run order was.

const std = @import("std");
const assert = std.debug.assert;
const types = @import("../providers/types.zig");
const catalog = @import("../harness/catalog.zig");
const seam = @import("../runner/agent.zig");
const context_budget = @import("../codemode/context_budget.zig");

/// A call a script made (codemode), for the guide.
pub const Nested = @import("../codemode/catalog.zig").Nested;
/// A failure of a script that its result does not flag (codemode).
pub const Unflagged = @import("../codemode/catalog.zig").Unflagged;
/// Sees each call of a script start and end (codemode).
pub const Observer = @import("../codemode/catalog.zig").Observer;

/// The most calls of one batch.
pub const CALLS_MAX: u32 = 64;

/// The tool set the provider gets (setting `tools_mode`, environment `YMIR_TOOLS`): `all`
/// sends every tool and codemode; `codemode` sends codemode alone, and a direct call of
/// another tool is refused (every tool stays callable in a script).
pub const Mode = enum(u8) { all, codemode };

pub const Lane = @import("../codemode/tool_names.zig").Lane;

pub const Call = struct {
    id: []const u8,
    name: []const u8,
    args_json: []const u8,
    /// Only an eager mention sets this. The synchronous read borrows its prompt budget.
    mention_source_left: ?*u32 = null,
    /// True once a message came for the agent while the call runs: a script stops at its next
    /// call. Null: no steer reaches the call.
    steered: ?*const std.atomic.Value(bool) = null,
    /// Sees each call a script runs inside this call; null: nobody.
    observer: ?Observer = null,
    status: ?@import("../harness/status.zig").Observer = null,
    /// Checkpoint and rewind for a model's codemode call. Streaming may list these tools;
    /// the callback may only run after the outer call is admitted.
    rewind: ?seam.RewindTools = null,
    /// The turn that answers nested asks. A streamed call may ask only after acceptance.
    approval: ?seam.ApprovalWait = null,
    /// Shows a streamed call whose run still runs when its answer ends, before the join.
    /// Null: the call shows with its batch.
    show: ?Show = null,
    /// Optional write target borrowed for the duration of synchronous `run`.
    write_target: ?seam.WriteTarget = null,
    /// `.required`: the policy is on and a native write without `write_target` is refused.
    bound_mode: seam.BoundMode = .optional,
    /// The values known to be secret: a standalone JSON result is masked with them before
    /// its cut (`shaped`). Null: only the key shapes.
    secrets: ?*secret_mask.Known = null,
    /// The inline output budget the call's run scopes on its own thread (a streamed run too).
    /// Null: the caller's scope, or none.
    budget_inputs: ?context_budget.BudgetInputs = null,
    /// True when the active model accepts image tool-result blocks.
    takes_images: bool = true,
};

/// Sends a call's start to the client. False: it did not show.
pub const Show = struct {
    context: *anyopaque,
    show_fn: *const fn (context: *anyopaque, call: Call) bool,
};

pub const Result = struct {
    /// Lives in the arena that `run` got.
    text: []const u8,
    is_error: bool = false,
    /// A script's failure that `is_error` leaves out: the text holds valid output too.
    unflagged: Unflagged = .none,
    /// The policy check refused the whole script before any call ran.
    refused: bool = false,
    /// The tool's result details as JSON, for the session item; empty: none.
    details: []const u8 = "",
    /// This execution ended at the model answer boundary.
    streamed: bool = false,
    /// A script's calls, in run order (in the same arena).
    nested: []const Nested = &.{},
    /// Whether a script ran a mutating native helper without a nested catalog record
    /// (null: unknown/synthetic).
    unrecorded_effect: ?bool = null,
    /// Tree print before the script's first shell/MCP/git-write call, for guide baseline check.
    tree_before: ?@import("tree_print.zig").Print = null,
    /// Tree diff computed by the script across its shell/MCP/git-write calls, reused by guide.
    tree_diff: ?@import("tree_print.zig").Tree.Diff = null,
    /// Tree print after the script's last shell/MCP/git-write call, reused by guide.
    tree_after: ?@import("tree_print.zig").Print = null,
    ops: []const types.NestedOp = &.{},
    ops_dropped: u32 = 0,
    /// Multimodal images attached by the tool (e.g. codemode `img{}`), in order.
    images: []const types.Image = &.{},
};

/// The result text of a call that the cancel stopped while it ran.
pub const INTERRUPTED = @import("../codemode/tool_names.zig").INTERRUPTED;

pub const Tools = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// The schemas the request sends, in a fixed order.
        schemas: *const fn (context: *anyopaque) []const types.ToolSchema,
        lane: *const fn (context: *anyopaque, kind: catalog.Kind) Lane,
        /// Runs one call. `stop` turns true on a cancel: a long call ends with INTERRUPTED.
        /// Reads may run on several threads at once.
        run: *const fn (
            context: *anyopaque,
            arena: std.mem.Allocator,
            call: Call,
            stop: *const std.atomic.Value(bool),
        ) Result,
        /// One delta of a call's arguments while the answer streams (`call.args_json` is the
        /// delta). Null: the tool waits for the end. The deltas of one answer come before
        /// any `run` of its calls.
        stream: ?*const fn (context: *anyopaque, call: Call) bool = null,
        /// Join before the answer is saved. `accepted` admits owner calls; a cut takes the
        /// result if work ran. The accepted result stays for `run` to publish in batch order.
        settle_stream: ?*const fn (
            context: *anyopaque,
            arena: std.mem.Allocator,
            call: Call,
            stop: *const std.atomic.Value(bool),
            accepted: bool,
        ) ?Result = null,
        /// A fold dropped calls of the history (codemode drops its kept run). Null: nothing
        /// to do.
        folded: ?*const fn (context: *anyopaque) void = null,
        /// A new request (a user prompt or a subagent's brief) starts: codemode's explore block
        /// follows its first search. Null: nothing to do.
        request: ?*const fn (context: *anyopaque, text: []const u8) void = null,
        /// The path tool's call for a shell command that greps, lists or reads under a
        /// library root (the guide's Root hint). Empty: none. Null: no library roots.
        root_hint: ?*const fn (
            context: *anyopaque,
            arena: std.mem.Allocator,
            command: []const u8,
        ) error{OutOfMemory}![]const u8 = null,
        /// True when codemode calls take and report their own before/after tree prints around
        /// shell/MCP/git-write calls, so the agent may skip an eager pre-batch print for a
        /// single codemode call. Null: not tracked (fail closed and take a batch baseline).
        tracks_codemode_tree: ?*const fn (context: *anyopaque) bool = null,
    };

    pub fn schemas(tools: Tools) []const types.ToolSchema {
        return tools.vtable.schemas(tools.context);
    }

    pub fn lane(tools: Tools, kind: catalog.Kind) Lane {
        return tools.vtable.lane(tools.context, kind);
    }

    pub fn run(
        tools: Tools,
        arena: std.mem.Allocator,
        call: Call,
        stop: *const std.atomic.Value(bool),
    ) Result {
        const result = tools.vtable.run(tools.context, arena, call, stop);
        // Codemode shapes its own result, with its spill path; an eager mention read keeps
        // its own source budget.
        if (std.mem.eql(u8, call.name, codemode.NAME)) return result;
        if (call.mention_source_left != null) return result;
        return shaped(arena, result, call.secrets, "");
    }

    pub fn stream(tools: Tools, call: Call) bool {
        const stream_fn = tools.vtable.stream orelse return false;
        return stream_fn(tools.context, call);
    }

    pub fn settle_stream(
        tools: Tools,
        arena: std.mem.Allocator,
        call: Call,
        stop: *const std.atomic.Value(bool),
        accepted: bool,
    ) ?Result {
        const settle = tools.vtable.settle_stream orelse return null;
        return settle(tools.context, arena, call, stop, accepted);
    }

    pub fn folded(tools: Tools) void {
        if (tools.vtable.folded) |folded_fn| folded_fn(tools.context);
    }

    pub fn request(tools: Tools, text: []const u8) void {
        if (tools.vtable.request) |request_fn| request_fn(tools.context, text);
    }

    pub fn root_hint(
        tools: Tools,
        arena: std.mem.Allocator,
        command: []const u8,
    ) error{OutOfMemory}![]const u8 {
        const hint_fn = tools.vtable.root_hint orelse return "";
        return hint_fn(tools.context, arena, command);
    }

    pub fn tracks_codemode_tree(tools: Tools) bool {
        const tracks_fn = tools.vtable.tracks_codemode_tree orelse return false;
        return tracks_fn(tools.context);
    }

    /// No tools: the request sends none, and a call the model makes anyway gets an error.
    pub const none: Tools = .{
        .context = @ptrCast(@constCast(&NONE_STATE)),
        .vtable = &none_vtable,
    };
};

const NONE_STATE: u8 = 0;
const none_vtable: Tools.VTable = .{ .schemas = none_schemas, .lane = none_lane, .run = none_run };

fn none_schemas(_: *anyopaque) []const types.ToolSchema {
    return &.{};
}

fn none_lane(_: *anyopaque, _: catalog.Kind) Lane {
    return .read;
}

fn none_run(_: *anyopaque, _: std.mem.Allocator, _: Call, _: *const std.atomic.Value(bool)) Result {
    return .{ .text = "no such tool", .is_error = true };
}

/// The codemode tool (codemode/agent_tool.zig): the agent registers `codemode{code}` through
/// `codemode.tools`, which gives its schema, its lane (bash) and its run.
pub const codemode = @import("../codemode/agent_tool.zig");
const secret_mask = @import("secret_mask.zig");

/// `result` with its JSON text over the tool limit fit as a script's result is: a valid
/// envelope of whole items with its secrets masked (`spill_path` names the whole text, ""
/// none). Other text, and JSON that does not fit, keeps its own tool's cut; details (media,
/// images) and flags stay.
pub fn shaped(
    arena: std.mem.Allocator,
    result: Result,
    secrets: ?*secret_mask.Known,
    spill_path: []const u8,
) Result {
    const text = codemode.shape_json(arena, result.text, secrets, spill_path) catch
        return result;
    var out = result;
    out.text = text orelse return result;
    return out;
}

/// The points where later layers (file undo, secret masking) attach. Each gets the calls of
/// its batch; none changes the order. `idle` runs after the turn's end went out, on the turn's
/// thread: its work holds no turn. Its `stop` is set when the next turn starts: a long idle work
/// looks at it between its steps and ends early.
pub const Hooks = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        before_writes: *const fn (context: *anyopaque, calls: []const Call) void,
        after_writes: *const fn (context: *anyopaque, calls: []const Call) void,
        turn_end: *const fn (context: *anyopaque) void,
        idle: *const fn (context: *anyopaque, stop: *const std.atomic.Value(bool)) void,
        /// A checkpoint call ran: a rewind with files goes back to the files of now. Null: no
        /// file snapshots.
        checkpoint: ?*const fn (context: *anyopaque) void = null,
        /// A rewind with files: puts back the files changed since the checkpoint (`force`:
        /// also over changes made outside ymir). Returns the line that says what it did, in
        /// `arena`. Null: no file snapshots.
        rewind_files: ?*const fn (
            context: *anyopaque,
            arena: std.mem.Allocator,
            force: bool,
        ) []const u8 = null,
    };

    pub const none: Hooks = .{
        .context = @ptrCast(@constCast(&NONE_STATE)),
        .vtable = &hooks_none_vtable,
    };
};

const hooks_none_vtable: Hooks.VTable = .{
    .before_writes = hooks_none_calls,
    .after_writes = hooks_none_calls,
    .turn_end = hooks_none_end,
    .idle = hooks_none_idle,
};

fn hooks_none_calls(_: *anyopaque, _: []const Call) void {}
fn hooks_none_end(_: *anyopaque) void {}
fn hooks_none_idle(_: *anyopaque, _: *const std.atomic.Value(bool)) void {}

/// Dependencies on earlier calls. The write lane serializes separately.
pub fn waits_for(current: Lane, earlier: Lane) bool {
    return switch (current) {
        .write => false,
        .read => earlier == .write,
        .bash => earlier != .read,
    };
}

// reference: src/harness/harness_test.odin:276
// The runner keeps the earlier-write barrier without holding reads behind bash.
test "agent tools: only earlier calls in the dependency lanes block a call" {
    const testing = std.testing;
    try testing.expect(!waits_for(.read, .bash));
    try testing.expect(!waits_for(.read, .read));
    try testing.expect(waits_for(.read, .write));
    try testing.expect(!waits_for(.write, .bash));
    try testing.expect(!waits_for(.write, .read));
    try testing.expect(!waits_for(.write, .write));
    try testing.expect(!waits_for(.bash, .read));
    try testing.expect(waits_for(.bash, .write));
    try testing.expect(waits_for(.bash, .bash));
}
