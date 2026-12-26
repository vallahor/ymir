//! The native agent: one model session behind the runner's `Agent` seam.
//!
//! A turn runs on its own thread. The thread builds each request from the pinned prefix and
//! the history, streams the answer through `transport.call`, runs the tool calls of the answer
//! in their lanes, and repeats until the model answers without a tool call. Its output goes into
//! a queue under a mutex; the runner pulls it with `next` and the agent's `Wake` tells the runner
//! when new output came. `next` never blocks: an empty queue gives `pending`.
//!
//! Recovery: the transport retries eligible failures. It reports whether it used its budget.
//! A cancel sets the call's abort and the tools' stop flag, waits for the thread, and leaves a
//! valid history: a call that never ran gets "cancelled before it started", a call that ran
//! gets its own result (a stopped call ends with "interrupted").
//!
//! The cached prefix: the system head is fixed text and the tail holds the per-session parts.
//! The pin keeps the bytes of the adopted prefix; text after the pin (the policy block and the
//! notices in the messages) never enters it. See `prompt.zig`.

const Native = @This();

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const seam = @import("../runner/agent.zig");
const types = @import("../providers/types.zig");
const transport = @import("../providers/transport.zig");
const responses_ws = @import("../providers/responses_ws.zig");
const adapter = @import("../providers/adapter.zig");
pub const Login = @import("login.zig");
const chat = @import("../providers/chat.zig");
const anthropic_wire = @import("../providers/anthropic.zig");
const tool_args = @import("../providers/tool_args.zig");
const protocol = @import("../wire/protocol.zig");
const codec = @import("../wire/codec.zig");
const wire_ids = @import("../wire/ids.zig");
const OwnedInput = @import("../runner/OwnedInput.zig");
const Descriptor = @import("../providers/descriptor.zig").Descriptor;
const clock_module = @import("../clock.zig");
const Clock = clock_module.Clock;
const FakeClock = clock_module.FakeClock;
const ProviderStream = @import("../providers/stream.zig").State;
const responses_wire = @import("../providers/responses.zig");
const Catalog = @import("../codemode/catalog.zig");
const AgentTool = @import("../codemode/agent_tool.zig");
const builtin = @import("builtin");
const FixtureHarness = @import("../harness/harness.zig");
const FixtureGuard = @import("../sandbox/guard.zig").Guard;
const FixtureMcpSet = @import("../mcp/tools.zig").Set;
const fixture_harness_tools = @import("../harness/agent_tools.zig");
const FixtureSessionCatalog = @import("../runner/session_catalog.zig").SessionCatalog;
const History = @import("history.zig");
const fold = @import("fold.zig");
const context_budget = @import("../codemode/context_budget.zig");
const keeper = @import("keeper.zig");
const backlog = @import("../subagent/backlog.zig");
const fold_file = @import("fold_file.zig");
const fold_scout = @import("fold_scout.zig");
const fold_outline = @import("fold_outline.zig");
const fold_regions = @import("fold_regions.zig");
const TreeFinder = @import("../syntax/tree_finder.zig");
const PolicyGate = @import("../policy/gate.zig");
const audit = @import("../policy/audit.zig");
const PluginHost = @import("../plugin/host.zig");
const ScoutStore = @import("../scout/store.zig");
const prompt = @import("prompt.zig");
const prompt_texts = @import("../prompts/texts.zig");
const mention = @import("mention.zig");
const tools_module = @import("tools.zig");
const RetainedPatches = @import("../codemode/RetainedPatches.zig");
const catalog = @import("../harness/catalog.zig");
const Keepwarm = @import("keepwarm.zig");
const cache_watch = @import("cache_watch.zig");
const Guide = @import("guide.zig");
const outcome_pieces = @import("../harness/outcome_pieces.zig");
pub const effort_escalate = @import("effort_escalate.zig");
pub const thinking_module = @import("thinking.zig");
const policy_section = @import("../policy/section.zig");
const tooling_module = @import("../codemode/tooling.zig");
const transcript = @import("transcript.zig");
const prices = @import("../spend/prices.zig");
const usage_ledger = @import("../spend/usage_ledger.zig");
pub const UsageRecorder = usage_ledger.UsageRecorder;
pub const UsageCallEvent = usage_ledger.CallEvent;
const payload_module = @import("payload.zig");
const secret_mask = @import("secret_mask.zig");
const notes_module = @import("notes.zig");
const tree_print = @import("tree_print.zig");
const ChangedFiles = @import("../harness/changed_files.zig");
const notice_nonce = @import("notice.zig");
const read_image_module = @import("read_image.zig");
const explore = @import("../harness/explore.zig");
const rewind_module = @import("rewind.zig");
const rules_module = @import("rules.zig");
const telemetry = @import("../telemetry.zig");

const Tools = tools_module.Tools;
const Hooks = tools_module.Hooks;
const CALLS_MAX = tools_module.CALLS_MAX;

comptime {
    assert(CALLS_MAX <= std.math.maxInt(u8));
}

/// Host-supplied coordination route state for `Guide.Context.route`.
/// `.none` leaves `Guide.Context.route` at its inactive default (`.role = .none`),
/// adding zero cost and zero prompt changes for callers without coordination state.
pub const RouteState = struct {
    context: ?*anyopaque = null,
    snapshot_fn: ?*const fn (
        context: ?*anyopaque,
        arena: Allocator,
        calls: []const Guide.Call,
    ) Allocator.Error!Guide.RouteContext = null,
    on_route_guide_fn: ?*const fn (
        context: ?*anyopaque,
        kind: Guide.Kind,
    ) void = null,

    pub const none: RouteState = .{};

    pub fn snapshot(
        self: RouteState,
        arena: Allocator,
        calls: []const Guide.Call,
    ) Allocator.Error!Guide.RouteContext {
        const read_fn = self.snapshot_fn orelse return .{};
        return read_fn(self.context, arena, calls);
    }

    pub fn on_route_guide(self: RouteState, kind: Guide.Kind) void {
        const cb = self.on_route_guide_fn orelse return;
        cb(self.context, kind);
    }
};

gpa: Allocator,
io: std.Io,
clock: Clock,
config: Config,
tools: Tools = .none,
hooks: Hooks = .none,
/// The notes and live task anchor. Their owner must outlive the native task.
notes: notes_module.Sources = .none,
/// Live coordination route state for `Guide.Context.route`. Owner must outlive the native task.
route_state: RouteState = .none,
gate: seam.Gate = .none,
wake: seam.Wake = .none,
pins: PinStore = .none,
/// Where the history's rows live between processes (session.db `agent_message`).
log: transcript.Log = .none,

client: std.http.Client,
detached: std.Io.Group = .init,
lookups: transport.Lookups = .{},
history: History,
/// The history came from the log, or there is no log to read.
history_loaded: bool = false,
/// The log's first row of each history message (`transcript.KEEP_NONE`: not stored).
message_rows: std.ArrayList(i64) = .empty,
/// The history messages whose rows are in the log, and the blocks of the last of them.
saved_messages: u32 = 0,
saved_blocks: u32 = 0,
pin: ?prompt.Pin = null,
pin_loaded: bool = false,
/// What changed the history since the last request.
rewrite: prompt.Rewrite = .none,
/// The summary of the last fold in bytes.
fold_bytes: u64 = 0,
/// Why the last prefix was fresh; null: the pin went out as it was.
pin_why: ?prompt.Why = null,
/// What the last adoption changed, and whether the pin found the cache cold.
pin_cause: cache_watch.Why = .{},
pin_cold: bool = false,
/// The last use of the provider's cache (wall ms; 0: none) and its life then (0: not known).
cache_used_ms: i64 = 0,
cache_ttl_ms: i64 = 0,
/// The last request's breakpoints lived 1 h (`cache_long_due`), and the run's folds and
/// rewinds then: a change since rewrites the cache.
cache_long: bool = false,
cache_generation: [2]u32 = .{ 0, 0 },
/// The previous request's digests, across runs: what differs from it names the cause.
cache_seen: cache_watch.Seen = .{},
/// The first call of the current batch has already joined its stream.
stream_ready: bool = false,
/// The first call of the current batch showed before its join (`show_streamed`).
stream_shown: bool = false,
/// The next top-level tool start opens an assistant item with no text.
opens_tool_message: bool = false,
stream_answer_ms: ?i64 = null,
skill_fold_floor: ?i64 = null,
skill_last_thinking: ?thinking_module.Level = null,
/// The newest log row that this process wrote (task thread), and the one of the last
/// request: the capture an oracle seed names. Read from the runner's thread.
last_row: i64 = 0,
capture_row: std.atomic.Value(i64) = .init(0),
/// The tokens of the last request and its answer.
context_tokens: u64 = 0,
context_ratio: f64 = 1,
/// Thinking before this index is omitted from the provider view after a fold.
fold_bare: u32 = 0,
/// Last durable row before the fold cache boundary, including separate skill events.
fold_cache_row: ?i64 = null,
keepwarm: Keepwarm = .{},
guide: Guide,
/// The advisory for a manual worktree is sent once per session.
manual_worktree_noted: bool = false,
/// The model request of the running turn, from 1; 0: no turn runs.
turn_step: u32 = 0,
/// The start of the running turn on the monotonic clock.
turn_start_ns: u64 = 0,
effort: effort_escalate.State,
fallback_used: bool = false,
prewalk_used: bool = false,
active_route: ?ModelRoute = null,
/// The thinking level and the tools mode in force: a settings change sets them from the
/// runner's thread; the next request reads them.
thinking_level: std.atomic.Value(thinking_module.Level),
tools_mode: std.atomic.Value(tools_module.Mode),
speed: std.atomic.Value(types.Speed),
thinking_display: std.atomic.Value(types.ThinkingDisplay),
/// Operational notice toggles (cache_misses, cache_warming, compaction_costs, reasoning_drops).
notice_toggles: notice_nonce.Toggles = .{},
/// The fold trigger in force (`Config.fold_at`): a settings change sets it from the
/// runner's thread; the next fold check reads it.
fold_at: std.atomic.Value(u64),
fold_keep: std.atomic.Value(u64),
fold_notice: std.atomic.Value(u64),
fold_noticed: bool = false,
/// A `.deliver_first` threshold fold was put off for one request: the next check folds.
deferred_fold_due: bool = false,
compact_requested: std.atomic.Value(bool) = .init(false),
/// Focus instructions for a deferred compact requested while a turn is running (under `mutex`).
compact_instructions: []u8 = &.{},
/// Highest untriaged `said` id of the last failed threshold keeper pass (avoids retry spins).
keeper_failed_max_id: i64 = 0,
/// Outcome of the most recent keeper triage pass, if any ran.
last_keeper_outcome: ?keeper.Outcome = null,
/// The tools mode of the last request's tool set (task thread): its answer's direct calls
/// are refused in `codemode`.
sent_tools_mode: tools_module.Mode = .codemode,
/// The checkpoint and the rewind the last batch asked for (rewind.zig).
rewind: rewind_module.State = .{},
/// The previous request's one direct call, for the chain hint.
chain: notes_module.Chain = .{},
/// The policy block in force: `set_policy_block` changes it (under `mutex`). The caller
/// keeps the text until the next change.
policy_now: []const u8,
/// The block that goes after the pin: the one in force when the pin adopted. A policy
/// change keeps it, so the cached bytes stay; the model gets a notice instead.
policy_sent: std.ArrayList(u8) = .empty,
/// The block the model knows: the one sent with the pin, or the last notice's.
policy_known: std.ArrayList(u8) = .empty,
/// This process has set `policy_sent` once.
policy_pinned: bool = false,
/// Segmented TOON access block in force (`set_access_block` updates it under `mutex`). Never
/// enters the static system prompt prefix: injected once on turn 1 / on mid-session change as an
/// append-only tail delta and embedded into message 0 on context folds. Empty = 0 bytes.
access_now: []const u8 = "",
/// Last TOON access block delivered to the model (in turn delta or fold handoff note).
access_known: std.ArrayList(u8) = .empty,
/// The code tooling block: kept as the policy block is (under `mutex`).
tooling: tooling_module.Block = .{},
/// Gives the tooling block again at a request, at most every `tooling_module.RECHECK_NS`.
tooling_source: ?tooling_module.Source = null,
tooling_checked_ns: ?u64 = null,
tooling_has_block: bool = false,
/// Active tool catalog known to the model since the last pin adoption (for inline tool deltas).
offered_tools_arena: std.heap.ArenaAllocator,
offered_tools: []types.ToolSchema = &.{},
inline_tools_active: bool = false,
/// The session's live scout records; the tools and the fold use these on the same thread.
/// Persistent OpenAI Responses WebSocket v2 connection for this session (closed on deinit).
ws_session: responses_ws.Session = .{},
fold_scout_store: ?*const ScoutStore = null,
watch_scout: ?*@import("../scout/tool.zig").Scout = null,
/// The session's syntax finder, with the grammars available in this checkout.
fold_trees: ?*TreeFinder = null,
fold_policy: ?*PolicyGate = null,
fold_plugins: ?*PluginHost = null,
/// The last fold's id (0: none).
fold_id: u64 = 0,
folds: u32 = 0,
/// The running turn's telemetry (task thread only).
run_stats: telemetry.RunStats = .{},
/// The stream rules, read at the first run (task thread only).
rules: rules_module.Set,
/// Nanoseconds inside `push`, all threads: the time the runner's queue takes.
emit_ns: std.atomic.Value(u64) = .init(0),
/// Per-instance nonce so resumed or restarted sessions never collide in `dedupe_key`.
usage_nonce: u64 = 0,
/// Monotonic counters for deterministic `usage_ledger` dedupe keys across threads.
usage_turn_seq: std.atomic.Value(u64) = .init(0),
usage_call_seq: std.atomic.Value(u64) = .init(0),

// Shared with the task thread: under `mutex`.
mutex: std.Io.Mutex = .init,
queue: std.ArrayList(Item) = .empty,
queue_reserved: u32 = 0,
steers: std.ArrayList(Steer) = .empty,
accepting_steers: bool = false,
totals: seam.Stats = .{},
/// The breakdown of the last request (`x-ymir/payload`); its texts live in `payload_arena`.
payload: payload_module.Last = .{},
payload_arena: std.heap.ArenaAllocator,
waiting_approval: bool = false,
/// The id of the call whose ask waits (empty: none), owned by `gpa`: only an answer to
/// this call lets the turn go on.
waiting_call: []u8 = &.{},
/// Increases for each approval wait. It is not reset between turns.
approval_nonce: seam.ApprovalNonce = .none,
// Owned by the runner's thread.
current: ?Item = null,
/// The runner's view: a turn runs until `done` or `failure` was pulled, or an abort.
running: bool = false,
task: Task = .none,
thread: ?std.Thread = null,

stop: std.atomic.Value(bool) = .init(false),
/// The user's stop: set by each abort, also when no turn runs; only the next prompt clears
/// it. A summary call that sees it sends nothing (the fold uses the rule summary).
abort: std.atomic.Value(bool) = .init(false),
/// A steer waits for the next request: a running script stops at its next call.
steered: std.atomic.Value(bool) = .init(false),
abort_call: transport.Abort = .{},
/// The arena of the last request: it holds the request kept for keepwarm pings.
request_arena: std.heap.ArenaAllocator,
/// The last answered request, in `request_arena`; valid while `keepwarm.kept`.
kept_request: types.Request = undefined,
/// The tool round's ping timer.
ping_thread: ?std.Thread = null,
/// The round ended: the timer stops.
ping_stop: std.atomic.Value(bool) = .init(false),
/// Wakes the waiting timer at the round's end.
ping_wake: std.Io.Event = .unset,
/// The cut of the ping in flight, guarded by the lock; null: none.
ping_cut: ?*transport.Abort = null,
answer_event: std.Io.Event = .unset,
/// Set when the runner asks for output after the message boundary.
boundary_event: std.Io.Event = .unset,
answer_allow: ?bool = null,
/// The user's note on a deny, guarded by the lock: `answer_note[0..answer_note_len]`.
answer_note: [seam.NOTE_BYTES_MAX]u8 = undefined,
answer_note_len: u32 = 0,

/// The most model requests of one turn.
pub const STEPS_MAX: u32 = 256;
/// From this step of a turn, every `BUDGET_EVERY_LATE` steps show the step budget.
const BUDGET_LATE_FROM: u32 = 224;
const BUDGET_EVERY_LATE: u32 = 8;
/// The step whose budget line also asks the model to commit and write what is left.
const BUDGET_WRAP_STEP: u32 = 240;
comptime {
    assert(STEPS_MAX % 64 == 0);
    assert(BUDGET_LATE_FROM < BUDGET_WRAP_STEP and BUDGET_WRAP_STEP < STEPS_MAX);
    assert(BUDGET_WRAP_STEP % BUDGET_EVERY_LATE == 0);
}
/// The most steers and notices waiting for the next request.
pub const STEERS_MAX: u32 = 64;
const BOUNDARY_WAIT_MS_MAX = 1000;
/// The most outputs waiting for the runner; deltas join, so a turn stays far below it.
pub const QUEUE_MAX: u32 = 65_536;
/// The context window when the model does not say.
pub const WINDOW_DEFAULT: u64 = 200_000;
/// A result whose secret masking ran out of memory: its text is not shown.
pub const MASK_OUT_OF_MEMORY = "the result is not shown: its secret masking ran out of memory";

/// The tool payload ceilings in estimated tokens: the request's tool schemas never grow past
/// them. Main without the outcome pieces (subagent and none share it), and main with the
/// default outcome pieces.
pub const TOOL_PAYLOAD_CEILING: usize = 3748;
pub const TOOL_PAYLOAD_DEFAULT_CEILING: usize = 3942;

/// The result of a direct call while the tools mode is `codemode` (model-facing: it names no
/// setting the model cannot change).
/// The name of the codemode tool.
const CODEMODE_NAME = @import("../codemode/agent_tool.zig").NAME;

pub const CODEMODE_ONLY_REFUSAL = "Direct tool calls are off for this model: {s} did not run. " ++
    "Call codemode and run it in the script: {s}{{...}}.";

/// The schemas the provider gets in `mode`: in `codemode`, the codemode schema alone; all of
/// them when the set has no codemode.
pub fn schemas_for(
    schemas: []const types.ToolSchema,
    mode: tools_module.Mode,
) []const types.ToolSchema {
    switch (mode) {
        .all => return schemas,
        .codemode => for (schemas, 0..) |schema, index| {
            if (std.mem.eql(u8, schema.name, CODEMODE_NAME)) return schemas[index .. index + 1];
        },
    }
    return schemas;
}

/// Filters out `codemode_only` tool schemas before sending tools to a provider wire adapter.
/// Returns `schemas` unchanged (zero allocations) when no tool is marked `codemode_only`.
fn filter_provider_schemas(
    arena: Allocator,
    schemas: []const types.ToolSchema,
) Allocator.Error![]const types.ToolSchema {
    var skipped: usize = 0;
    for (schemas) |schema| {
        if (schema.codemode_only) skipped += 1;
    }
    if (skipped == 0) return schemas;
    const out = try arena.alloc(types.ToolSchema, schemas.len - skipped);
    var at: usize = 0;
    for (schemas) |schema| {
        if (schema.codemode_only) continue;
        out[at] = schema;
        at += 1;
    }
    return out;
}
/// The estimated tokens of a tool set: (name + description + schema) / 4 per tool.
pub fn tool_payload(schemas: []const types.ToolSchema) usize {
    var total: usize = 0;
    for (schemas) |schema|
        total += (schema.name.len + schema.description.len + schema.schema.len) / 4;
    return total;
}

/// Where the pin record lives between processes (kv `prefix_pin:<session id>`). `none`: the
/// pin lives in memory only.
pub const PinStore = struct {
    context: ?*anyopaque = null,
    get_fn: ?*const fn (context: ?*anyopaque, gpa: Allocator, key: []const u8) ?[]u8 = null,
    put_fn: ?*const fn (context: ?*anyopaque, key: []const u8, value: []const u8) void = null,

    pub const none: PinStore = .{};
};

/// One explicitly configured destination. Its credential is for this descriptor only.
pub const ModelRoute = struct {
    descriptor: *const Descriptor,
    credential: adapter.Credential = .{},
    model: []const u8,
    thinking: ?thinking_module.Level = null,
    login: ?Login = null,
    provider: ?provider_hook.Link = null,
};

pub const ModelPick = struct {
    descriptor: *const Descriptor,
    credential: adapter.Credential,
    model: []const u8,
};

pub const ModelControl = struct {
    context: *anyopaque,
    read: *const fn (*anyopaque, *Native) error{OutOfMemory}!void,
};

/// A subagent can sleep or return its filed report at a settled tool boundary.
pub const TurnWait = struct {
    pub const End = enum { none, wait, report };

    context: *anyopaque,
    ending_fn: *const fn (*anyopaque, report_candidate: bool) End,
    /// sleeps false: a user message came meanwhile, so the wait is taken back and the turn
    /// goes on.
    settle_fn: *const fn (*anyopaque, sleeps: bool) void,
};

/// The parts of the system text that each request reads again: the instruction files as they
/// are on disk now and today's date. A changed file adopts a fresh prefix at the next request.
pub const PartsSource = struct {
    context: *anyopaque,
    fresh_fn: *const fn (*anyopaque, Allocator, *prompt.Parts) error{OutOfMemory}!void,
};

/// Optional credential pool hook for multi-key / multi-subscription failover on HTTP 429,
/// 5-hour usage windows, quota exhaustion, or auth failure. Default `.none` keeps the
/// exact single-credential behavior.
pub const CredentialRotator = struct {
    pub const SLOT_BYTES_MAX: u32 = 128;
    pub const ROTATIONS_MAX: u32 = 8;

    pub const Lease = struct {
        slot_id: []const u8 = "",
        credential: adapter.Credential = .{},
    };

    pub const Failure = struct {
        provider: []const u8,
        current_slot: []const u8,
        status: u16,
        body: []const u8,
        retry_after_ms: ?i64 = null,
        reset_ms: ?i64 = null,
        class: types.FailClass,
    };

    pub const AcquireFn = *const fn (
        context: *anyopaque,
        provider: []const u8,
        slot_buf: []u8,
        secret_buf: []u8,
    ) ?Lease;

    pub const RotateFn = *const fn (
        context: *anyopaque,
        failure: Failure,
        slot_buf: []u8,
        secret_buf: []u8,
    ) ?Lease;

    pub const ReleaseFn = *const fn (
        context: *anyopaque,
        slot_id: []const u8,
    ) void;

    context: ?*anyopaque = null,
    acquire_fn: ?AcquireFn = null,
    rotate_fn: ?RotateFn = null,
    release_fn: ?ReleaseFn = null,

    pub const none: CredentialRotator = .{};

    pub fn active(rotator: CredentialRotator) bool {
        return rotator.context != null and rotator.rotate_fn != null;
    }

    pub fn acquire(
        rotator: CredentialRotator,
        provider: []const u8,
        slot_buf: []u8,
        secret_buf: []u8,
    ) ?Lease {
        const ctx = rotator.context orelse return null;
        const func = rotator.acquire_fn orelse return null;
        return func(ctx, provider, slot_buf, secret_buf);
    }

    pub fn rotate(
        rotator: CredentialRotator,
        failure: Failure,
        slot_buf: []u8,
        secret_buf: []u8,
    ) ?Lease {
        const ctx = rotator.context orelse return null;
        const func = rotator.rotate_fn orelse return null;
        return func(ctx, failure, slot_buf, secret_buf);
    }

    pub fn release(rotator: CredentialRotator, slot_id: []const u8) void {
        if (slot_id.len == 0) return;
        const ctx = rotator.context orelse return;
        const func = rotator.release_fn orelse return;
        func(ctx, slot_id);
    }
};

const provider_hook = @import("../plugin/provider_hook.zig");

pub const Config = struct {
    model_control: ?ModelControl = null,
    /// Null: no wait tool ends a turn (not a subagent).
    turn_wait: ?TurnWait = null,
    skills: ?*@import("../runner/skill_session.zig") = null,
    descriptor: *const Descriptor,
    credential: adapter.Credential = .{},
    fallback: ?ModelRoute = null,
    prewalk: ?ModelRoute = null,
    /// The model id without the provider part.
    model: []const u8,
    /// The session id: the cache key and the pin's key.
    session: []const u8,
    parts: prompt.Parts,
    /// Null: `parts` as they are.
    parts_source: ?PartsSource = null,
    head: []const u8 = prompt.HEAD_MAIN,
    /// The policy text (H18): after the pin, at the end of the system tail. Empty: 0 bytes.
    policy_block: []const u8 = "",
    /// Segmented TOON access block (policy + sandbox). Empty when both are off (0 bytes).
    /// Delivered as append-only turn delta and fold handoff note; never mutates system prompt.
    access_block: []const u8 = "",
    window: u64 = WINDOW_DEFAULT,
    /// The fold trigger in tokens (the `context` setting's `at`, or `CTX_AT`); 0: the default
    /// (`fold.trigger`).
    fold_at: u64 = 0,
    /// The `context` setting's keep budget in tokens; 0: the default.
    fold_keep: u64 = 0,
    /// Tokens before the fold trigger at which one pre-fold notice is appended; 0: off.
    fold_notice: u64 = 0,
    /// When a threshold fold runs (`YMIR_FOLD_POLICY` at the runner edge; default
    /// `.deliver_first`).
    fold_policy: fold.FoldPolicy = .deliver_first,
    /// How tool output caps scale (`YMIR_BUDGET_POLICY` at the runner edge; default `.tier`).
    budget_policy: context_budget.BudgetPolicy = .tier,
    /// The outcome pieces on (`YMIR_OUTCOME`): the guide reads them.
    git_env: ?*const std.process.Environ.Map = null,
    /// Optional shared private-index cache for fast git status in guide and turn tree prints.
    index_cache: ?*ChangedFiles = null,
    outcome: outcome_pieces.Pieces = outcome_pieces.DEFAULT,
    transport: transport.Options = .{},
    /// The host-managed login of the model; null: the credential is sent as it is.
    login: ?Login = null,
    /// Optional credential pool rotation hook; `.none`: single credential, no rotation.
    credential_rotator: CredentialRotator = .none,
    /// Cache keepwarm (the descriptor must offer it too).
    keepwarm: bool = true,
    /// Prices a call whose provider reports no cost (ymir.db's model_price).
    pricer: prices.Pricer = .none,
    /// Records every model call (conversation, summary, keepwarm) into `usage_ledger`.
    usage_recorder: UsageRecorder = .none,
    /// Optional subagent run id included in deterministic `usage_ledger` dedupe keys.
    usage_run_id: []const u8 = "",
    /// The values ymir knows to be secret: masked in each tool result with the key shapes.
    secrets: ?*secret_mask.Known = null,
    /// Builds `secrets` again before each batch: a grant or a changed env file counts at once.
    secrets_refresh: secret_mask.Refresh = .none,
    /// The effort escalation after a structured failure (setting `effort_escalate`).
    effort_escalate: effort_escalate.Mode = .off,
    /// Inference output speed tier (setting `fast_mode`, off by default).
    speed: types.Speed = .standard,
    /// How thinking blocks are displayed on supporting providers (setting `thinking_display`).
    thinking_display: types.ThinkingDisplay = .omitted,
    /// `YMIR_RUN_STATS`: a `call_stats` line per request and a `run_stats` line per turn go to
    /// this file. Empty: off.
    run_stats: []const u8 = "",
    /// The session database path for stats, separate from the provider's cache key.
    stats_session_path: ?[]const u8 = null,
    /// The planner of this session, if a rewind can save its brief.
    rewind_plan: ?rewind_module.Plan = null,
    /// The `thinking` setting: what each request sends, in its provider's form.
    thinking: thinking_module.Level = .adaptive,
    /// A copy of a busy main session that answers its subagents' calls for it.
    oracle: bool = false,
    /// The tools mode of the model (`tools_mode`, `tools_mode_models`, `YMIR_TOOLS`).
    tools_mode: tools_module.Mode = .codemode,
    /// The folders of the stream rules, in their order (`rules.zig`). Empty: no rules.
    rules_dirs: []const []const u8 = &.{},
    /// Operational notice category toggles (`notices` setting).
    notices: notice_nonce.Toggles = .{},
};

const Kind = enum {
    user_item,
    message_start,
    delta,
    message_end,
    thinking,
    tool_start,
    tool_args_delta,
    tool_status,
    tool_end,
    approval,
    failure,
    done,
    notice,
    warning,
    note,
    compaction,
    retry_start,
    retry_end,
};

/// One queued output; its texts are owned by the agent's allocator.
/// Initial capacity of a coalesced stream delta buffer in the output queue.
const STREAM_DELTA_INIT_CAP: usize = 256;

/// Retained request-arena capacity across turns so steady-state turns reuse pages without OS
/// page churn while oversized outlier requests release memory back to the OS.
const REQUEST_ARENA_RETAIN_BYTES_MAX: usize = 4 * 1024 * 1024;

const Item = struct {
    kind: Kind,
    a: []u8 = &.{},
    /// Backing capacity for `a` when grown as a coalesced `ArrayList(u8)`; 0: exact slice.
    a_cap: usize = 0,
    b: []u8 = &.{},
    c: []u8 = &.{},
    d: []u8 = &.{},
    e: []u8 = &.{},
    flag: bool = false,
    tool_message_boundary: bool = false,
    offset: usize = 0,
    audit: i64 = 0,
    approval_nonce: seam.ApprovalNonce = .none,
    tokens_after: i64 = 0,
    reduction_kind: protocol.ReductionKind = .history_summary,
    retry: union { start: types.Retry, end: types.RetryEnd } = undefined,
    user_input: ?OwnedInput = null,
    user_mode: protocol.TurnMode = .steer,
    failure_kind: seam.FailureKind = .other,
    /// A step limit failure: the turn committed or changed files.
    failure_progress: bool = false,
    provider_end: ?transport.Ended = null,
    /// The level of a `.note`.
    note_level: Login.Level = .info,
    borrowed: bool = false,

    fn free(item: *Item, gpa: Allocator) void {
        if (item.user_input) |*input| input.deinit(gpa);
        if (!item.borrowed) {
            if (item.a_cap > 0) {
                var buf: std.ArrayList(u8) = .empty;
                buf.items = item.a;
                buf.capacity = item.a_cap;
                buf.deinit(gpa);
            } else {
                gpa.free(item.a);
            }
            gpa.free(item.b);
            gpa.free(item.c);
            gpa.free(item.d);
            gpa.free(item.e);
        }
        item.* = undefined;
    }

    /// An item of `kind` with a copy of each text in `texts`, in field order `a` to `e`. A
    /// failed copy frees the copies made before it.
    fn copy(gpa: Allocator, kind: Kind, texts: []const []const u8) error{OutOfMemory}!Item {
        var item: Item = .{ .kind = kind };
        const fields = [_]*[]u8{ &item.a, &item.b, &item.c, &item.d, &item.e };
        assert(texts.len <= fields.len);
        errdefer for (fields) |field| gpa.free(field.*);
        for (texts, 0..) |text, index| fields[index].* = try gpa.dupe(u8, text);
        return item;
    }

    fn user_header(gpa: Allocator, user: seam.UserItem) Allocator.Error!Item {
        const names = [_][]const u8{ user.id, user.author.id, user.author.name, user.author.via };
        var item = try copy(gpa, .user_item, &names);
        item.user_mode = user.mode;
        return item;
    }

    fn output(item: *const Item) seam.Output {
        return switch (item.kind) {
            .user_item => .{ .user_item = .{
                .id = item.a,
                .author = .{ .id = item.b, .name = item.c, .via = item.d },
                .mode = item.user_mode,
                .input = item.user_input.?.input,
            } },
            .message_start => .message_start,
            .delta => .{ .delta = item.a },
            .message_end => .{ .message_end = item.a },
            .thinking => .{ .thinking = item.a },
            .tool_start => .{ .tool_start = .{
                .call_id = item.a,
                .name = item.b,
                .args = item.c,
                .parent = item.d,
                .pending = item.flag,
                .opens_message = item.tool_message_boundary,
            } },
            .tool_args_delta => .{ .tool_args_delta = .{
                .call_id = item.a,
                .name = item.b,
                .offset = item.offset,
                .text = item.c,
            } },
            .tool_status => .{ .tool_status = .{ .call_id = item.a, .text = item.b } },
            .tool_end => .{ .tool_end = .{
                .call_id = item.a,
                .output = item.b,
                .is_error = item.flag,
                .details = item.c,
                .nested = item.d,
                .closes_message = item.tool_message_boundary,
            } },
            .approval => .{ .approval = .{
                .call_id = item.a,
                .what = item.b,
                .tool = item.c,
                .policy = item.d,
                .asked = item.e,
                .audit_id = item.audit,
                .nonce = item.approval_nonce,
            } },
            .failure => .{ .failure = .{
                .text = item.a,
                .kind = item.failure_kind,
                .progress = item.failure_progress,
                .provider_end = item.provider_end,
            } },
            .done => .done,
            .retry_start => .{ .retry_start = item.retry.start },
            .retry_end => .{ .retry_end = item.retry.end },
            .notice => .{ .notice = item.a },
            .warning => .{ .warning = item.a },
            .note => .{ .note = .{ .level = item.note_level, .text = item.a } },
            .compaction => .{ .compaction = .{
                .summary = item.a,
                .tokens_before = item.audit,
                .tokens_after = item.tokens_after,
                .reduction_kind = item.reduction_kind,
            } },
        };
    }
};

const Task = enum { none, turn };

/// The result with its secrets masked: the text ends with its count line, so the notes of the
/// batch come after it. The details (JSON for the app and the session) and a script's nested
/// call texts (the guide reads them) are masked too, without a count line, so they stay as their
/// readers parse them.
pub fn mask_result(
    arena: std.mem.Allocator,
    result: tools_module.Result,
    known: ?*secret_mask.Known,
) error{OutOfMemory}!tools_module.Result {
    var masked = result;
    masked.text = (try secret_mask.mask(arena, result.text, known)).text;
    if (result.details.len > 0)
        masked.details = (try secret_mask.mask_json(arena, result.details, known)).text;
    if (result.nested.len == 0) return masked;
    const nested = try arena.dupe(tools_module.Nested, result.nested);
    for (nested) |*call| {
        call.text = (try secret_mask.replace(arena, call.text, known)).text;
        call.patch = (try secret_mask.replace(arena, call.patch, known)).text;
    }
    masked.nested = nested;
    return masked;
}

pub fn init(gpa: Allocator, io: std.Io, clock: Clock, config: Config) Native {
    var nonce_bytes: [8]u8 = undefined;
    io.random(&nonce_bytes);
    var native: Native = .{
        .gpa = gpa,
        .io = io,
        .clock = clock,
        .config = config,
        .usage_nonce = std.mem.readInt(u64, &nonce_bytes, .little),
        .policy_now = config.policy_block,
        .access_now = config.access_block,
        .client = .{ .allocator = gpa, .io = io },
        .history = .init(gpa),
        .guide = .init(gpa),
        .effort = .init(config.effort_escalate),
        .thinking_level = .init(config.thinking),
        .tools_mode = .init(config.tools_mode),
        .speed = .init(config.speed),
        .thinking_display = .init(config.thinking_display),
        .sent_tools_mode = config.tools_mode,
        .notice_toggles = config.notices,
        .fold_at = .init(config.fold_at),
        .fold_keep = .init(config.fold_keep),
        .fold_notice = .init(config.fold_notice),
        .payload_arena = .init(gpa),
        .request_arena = .init(gpa),
        .rules = .init(gpa),
        .offered_tools_arena = .init(gpa),
    };
    native.keepwarm.enabled = config.keepwarm and config.descriptor.flags.keepwarm;
    native.guide.pieces = config.outcome;
    native.guide.git_env = config.git_env;
    native.guide.index_cache = config.index_cache;
    native.totals.model = config.model;
    native.totals.provider = config.descriptor.id;
    native.totals.context_window = @intCast(config.window);
    return native;
}

pub fn deinit(native: *Native) void {
    _ = native.end_task();
    native.ws_session.close(&native.client, native.io);
    native.ping_round_end();
    native.detached.cancel(native.io);
    native.client.deinit();
    native.clear_queue();
    native.queue.deinit(native.gpa);
    native.clear_steers();
    native.steers.deinit(native.gpa);
    if (native.current) |*item| item.free(native.gpa);
    if (native.pin) |*pin| pin.deinit();
    native.guide.deinit();
    native.rewind.deinit(native.gpa);
    native.rules.deinit(native.gpa);
    native.history.deinit();
    native.message_rows.deinit(native.gpa);
    native.policy_sent.deinit(native.gpa);
    native.policy_known.deinit(native.gpa);
    native.access_known.deinit(native.gpa);
    native.tooling.deinit(native.gpa);
    native.offered_tools_arena.deinit();
    native.payload_arena.deinit();
    if (native.compact_instructions.len > 0) native.gpa.free(native.compact_instructions);
    native.request_arena.deinit();
    native.* = undefined;
}

pub fn agent(native: *Native) seam.Agent {
    return .{ .context = native, .vtable = &vtable };
}

const vtable: seam.Agent.VTable = .{
    .prompt = vt_prompt,
    .steer = vt_steer,
    .steer_pending = vt_steer_pending,
    .submit = vt_submit,
    .withdraw = vt_withdraw,
    .swap_steers = vt_swap_steers,
    .abort = vt_abort,
    .next = vt_next,
    .answer = vt_answer,
    .deny_note = vt_deny_note,
    .stats = vt_stats,
    .capture = vt_capture,
    .payload = vt_payload,
    .notice = vt_notice,
    .compact = vt_compact,
};

fn vt_compact(
    context: *anyopaque,
    arena: Allocator,
    instructions: []const u8,
) Allocator.Error!seam.Compact {
    const native = from(context);
    if (native.running) {
        native.lock();
        defer native.unlock();
        if (native.compact_instructions.len > 0) {
            native.gpa.free(native.compact_instructions);
            native.compact_instructions = &.{};
        }
        if (instructions.len > 0) {
            native.compact_instructions = try native.gpa.dupe(u8, instructions);
        }
        native.compact_requested.store(true, .release);
        return .none;
    }
    _ = native.end_task();
    native.stop.store(false, .release);
    native.abort_call = .{};
    native.compact_requested.store(false, .release);
    native.load_history(null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.LogFailed => return .{ .failed = "the history could not be read from session.db" },
        error.TooLarge => return .{ .failed = "the history in session.db is too large to load" },
        error.BadRow => return .{
            .failed = "the history in session.db has a row that is not valid",
        },
    };
    var failure: ?[]const u8 = null;
    const result = try native.fold_run(arena, .forced, instructions, &failure);
    if (failure) |reason| return .{ .failed = reason };
    return if (result) |compaction| .{ .changed = compaction } else .none;
}

fn vt_notice(context: *anyopaque, value: seam.Notice) error{OutOfMemory}!void {
    const native = from(context);
    native.lock();
    defer native.unlock();
    if (native.steers.items.len >= STEERS_MAX) return;
    try native.add_steer(.{ .text = value.text }, value.skill, null, value.literal);
}

fn vt_payload(context: *anyopaque, arena: Allocator) error{OutOfMemory}![]const u8 {
    const native = from(context);
    native.lock();
    defer native.unlock();
    var out: Writer.Allocating = .init(arena);
    payload_module.write(&out.writer, native.payload) catch return error.OutOfMemory;
    return out.written();
}

fn vt_capture(context: *anyopaque) i64 {
    return from(context).capture_row.load(.acquire);
}

fn from(context: *anyopaque) *Native {
    return @ptrCast(@alignCast(context));
}

fn lock(native: *Native) void {
    native.mutex.lockUncancelable(native.io);
}

fn unlock(native: *Native) void {
    native.mutex.unlock(native.io);
}

fn stopped(native: *const Native) bool {
    return native.stop.load(.acquire);
}

// The seam

fn vt_submit(
    context: *anyopaque,
    user: seam.UserItem,
    delivery: seam.Delivery,
    model_prefix: []const u8,
) Allocator.Error!?bool {
    const native = from(context);
    switch (delivery) {
        .prompt => {
            try native.start_prompt(user.input, user, model_prefix);
            return true;
        },
        .steer => {
            return try native.queue_steer(user.input, user, model_prefix);
        },
    }
}

fn vt_prompt(context: *anyopaque, input: protocol.Input) Allocator.Error!void {
    return from(context).start_prompt(input, null, "");
}

fn start_prompt(
    native: *Native,
    input: protocol.Input,
    user: ?seam.UserItem,
    model_prefix: []const u8,
) Allocator.Error!void {
    assert(!native.running);
    _ = native.end_task();
    native.abort.store(false, .release);
    if (input.images.len > 0 and !native.takes_images()) {
        try native.push_prompt_item(user, input);
        native.running = true;
        return native.push_text(.failure, "the selected model does not accept images") catch
            error.OutOfMemory;
    }
    var bad_row: transcript.BadRow = undefined;
    native.load_history(&bad_row) catch |err| {
        var why_buffer: [160]u8 = undefined;
        const why = switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.LogFailed => "the history could not be read from session.db",
            error.TooLarge => "the history in session.db is too large to load",
            error.BadRow => std.mem.print(
                &why_buffer,
                "the history row {d} in session.db is not valid: {s}",
                .{ bad_row.n, bad_row.problem.describe() },
            ) catch
                "the history in session.db has a row that is not valid",
        };
        try native.push_prompt_item(user, input);
        native.running = true;
        return native.push_text(.failure, why) catch error.OutOfMemory;
    };
    // The previous turn's stop must not end this prompt's mention reads.
    native.stop.store(false, .release);
    var mention_arena: std.heap.ArenaAllocator = .init(native.gpa);
    defer mention_arena.deinit();
    const arena = mention_arena.allocator();
    var model_input = try native.expand_mentions(arena, input);
    if (model_prefix.len > 0) {
        model_input.text = try std.mem.concat(arena, u8, &.{ model_prefix, model_input.text });
    }
    native.append_prompt(model_input, if (user) |item| item.id else null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.HistoryFull => {
            try native.push_prompt_item(user, input);
            native.running = true;
            return native.push_text(
                .failure,
                "the history is full: fold or start a new session",
            ) catch error.OutOfMemory;
        },
    };
    // The user item keeps the text of the user; only the model gets the mentioned source.
    try native.push_prompt_item(user, input);
    const request_bytes = model_prefix.len + input.text.len;
    native.tools.request(model_input.text[0..request_bytes]);
    native.guide.request();
    native.running = true;
    native.accepting_steers = true;
    native.start_task(.turn) catch {
        native.accepting_steers = false;
        native.push_text(.failure, "the agent thread did not start") catch return error.OutOfMemory;
    };
}

fn push_prompt_item(
    native: *Native,
    user: ?seam.UserItem,
    input: protocol.Input,
) Allocator.Error!void {
    var item = try Item.user_header(native.gpa, user orelse return);
    item.user_input = OwnedInput.init(native.gpa, input) catch |err| {
        item.free(native.gpa);
        return err;
    };
    native.lock();
    defer native.unlock();
    native.enqueue_locked(item) catch |err| switch (err) {
        error.QueueFull, error.OutOfMemory => return error.OutOfMemory,
    };
    // The prompt is the turn's first output, also before a notice of the idle time.
    std.mem.rotate(Item, native.queue.items, native.queue.items.len - 1);
    native.wake.call();
}

fn vt_steer(context: *anyopaque, input: protocol.Input) Allocator.Error!bool {
    return from(context).queue_steer(input, null, "");
}

fn queue_steer(
    native: *Native,
    input: protocol.Input,
    user: ?seam.UserItem,
    model_prefix: []const u8,
) Allocator.Error!bool {
    assert(native.running);
    native.lock();
    defer native.unlock();
    if (!native.accepting_steers) return false;
    if (input.images.len > 0 and !native.takes_images()) return false;
    if (native.steers.items.len >= STEERS_MAX) return false;
    const owned_prefix = try native.gpa.dupe(u8, model_prefix);
    errdefer native.gpa.free(owned_prefix);
    try native.add_steer(input, null, user, false);
    native.steers.items[native.steers.items.len - 1].model_prefix = owned_prefix;
    native.steered.store(true, .release);
    return true;
}

fn takes_images(native: *const Native) bool {
    const descriptor = native.config.descriptor;
    return switch (descriptor.wire) {
        .anthropic, .responses => true,
        .chat => chat.takes_images(descriptor, native.config.model),
        .custom => false,
    };
}

fn vt_steer_pending(context: *anyopaque) bool {
    return from(context).steered.load(.acquire);
}

/// Removes the unread steer `id`. The runner owns the message; this was only the agent's copy.
fn vt_withdraw(context: *anyopaque, id: []const u8) seam.Withdrawal {
    const native = from(context);
    native.lock();
    defer native.unlock();
    native.remove_steer(native.unread_steer(id) orelse return .taken);
    return .withdrawn;
}

fn vt_swap_steers(context: *anyopaque, a: []const u8, b: []const u8) bool {
    const native = from(context);
    native.lock();
    defer native.unlock();
    const first = native.unread_steer(a) orelse return false;
    const second = native.unread_steer(b) orelse return false;
    std.mem.swap(Steer, &native.steers.items[first], &native.steers.items[second]);
    return true;
}

/// The index of the steer `id` that the agent did not take. The caller holds the lock.
fn unread_steer(native: *const Native, id: []const u8) ?usize {
    assert(native.steers.items.len <= STEERS_MAX);
    for (native.steers.items, 0..) |*steer, index| {
        if (steer.taken) continue;
        const user = steer.user orelse continue;
        if (std.mem.eql(u8, user.a, id)) return index;
    }
    return null;
}

fn vt_abort(context: *anyopaque) bool {
    const native = from(context);
    native.abort.store(true, .release);
    if (!native.running) return false;
    _ = native.end_task();
    native.clear_queue();
    native.end_steers();
    // The runner already holds no output of this turn.
    native.running = false;
    return true;
}

fn vt_next(context: *anyopaque) ?seam.Output {
    const native = from(context);
    if (native.current) |*item| item.free(native.gpa);
    native.current = null;
    if (!native.running) return null;
    native.lock();
    if (native.queue.items.len == 0) {
        native.boundary_event.set(native.io);
        native.unlock();
        return .pending;
    }
    native.current = native.queue.orderedRemove(0);
    native.unlock();
    const kind = native.current.?.kind;
    // The turn's thread may still run its idle work (the snapshot prune): the next prompt
    // or model change stops it after its current step and joins it, so the turn's end
    // does not wait for it.
    if (kind == .done or kind == .failure) {
        native.running = false;
        native.end_steers();
    }
    return native.current.?.output();
}

fn vt_answer(context: *anyopaque, key: seam.ApprovalKey, allow: bool) void {
    from(context).answer_with(key, allow, "");
}

fn vt_deny_note(context: *anyopaque, key: seam.ApprovalKey, note: []const u8) void {
    from(context).answer_with(key, false, note);
}

/// The answer to the waiting approval of `key`; a deny may carry the user's note.
fn answer_with(native: *Native, key: seam.ApprovalKey, allow: bool, note: []const u8) void {
    assert(note.len <= seam.NOTE_BYTES_MAX);
    if (allow) assert(note.len == 0);
    native.lock();
    defer native.unlock();
    if (!native.waiting_approval or native.answer_allow != null) return;
    if (key.nonce != native.approval_nonce) return;
    if (!std.mem.eql(u8, native.waiting_call, key.call_id)) return;
    native.answer_allow = allow;
    @memcpy(native.answer_note[0..note.len], note);
    native.answer_note_len = @intCast(note.len);
    native.answer_event.set(native.io);
}

fn vt_stats(context: *anyopaque) seam.Stats {
    const native = from(context);
    native.lock();
    defer native.unlock();
    var stats = native.totals;
    stats.streaming = native.running;
    return stats;
}

/// Stops the running task and waits for its thread; the turn stays open for the runner's
/// abort. After this, the agent's thread calls no wake.
pub fn halt(native: *Native) void {
    _ = native.end_task();
    native.wake = .none;
}

/// The model of the next request; the history stays. A keepwarm ping that runs ends first.
/// `descriptor` and `model` must live until the next change.
pub fn set_model(
    native: *Native,
    descriptor: *const Descriptor,
    credential: adapter.Credential,
    model: []const u8,
) void {
    assert(!native.running);
    _ = native.end_task();
    native.use_model(.{ .descriptor = descriptor, .credential = credential, .model = model });
}

/// Called on the agent thread at its request boundary, or with no task running.
/// The pick's descriptor and strings must outlive all stats snapshots that use them.
pub fn use_model(native: *Native, pick: ModelPick) void {
    const previous = types.Producer.from_parts(native.config.descriptor.id, native.config.model);
    const next = types.Producer.from_parts(pick.descriptor.id, pick.model);
    native.config.descriptor = pick.descriptor;
    native.config.credential = pick.credential;
    native.config.model = pick.model;
    if (previous.matches_target(next) != true) native.history.model_changed();
    if (previous.matches_target(next) != true) native.ws_session.reset_chain();
    native.keepwarm = .{ .enabled = native.config.keepwarm and pick.descriptor.flags.keepwarm };
    native.effort.up = false;
    if (native.rewrite == .none) native.rewrite = .rewind;
    native.active_route = null;
    native.lock();
    defer native.unlock();
    native.totals.model = pick.model;
    native.totals.provider = pick.descriptor.id;
}

const Handoff = enum {
    transient,
    auth,
    prewalk,

    fn cause(reason: Handoff) []const u8 {
        return switch (reason) {
            .transient => "transient recovery exhausted",
            .auth => "login recovery exhausted",
            .prewalk => "planning done; the first edit batch finished",
        };
    }
};

fn same_model(native: *const Native, route: ModelRoute) bool {
    if (!std.mem.eql(u8, native.config.descriptor.id, route.descriptor.id)) return false;
    return std.mem.eql(u8, native.config.model, route.model);
}

fn handoff(native: *Native, route: ModelRoute, reason: Handoff) TurnError!void {
    if (native.stopped()) return;
    var arena_state: std.heap.ArenaAllocator = .init(native.gpa);
    defer arena_state.deinit();
    const note = try arena_state.allocator().print("Model switch: {s}/{s} to {s}/{s} ({s})", .{
        native.config.descriptor.id,
        native.config.model,
        route.descriptor.id,
        route.model,
        reason.cause(),
    });
    try native.push_text(.notice, note);
    native.use_model(.{
        .descriptor = route.descriptor,
        .credential = route.credential,
        .model = route.model,
    });
    native.active_route = route;
}

fn fallback_route(native: *const Native) ?ModelRoute {
    if (native.fallback_used) return null;
    const route = native.config.fallback orelse return null;
    if (native.same_model(route)) return null;
    return route;
}

fn prewalk_after(native: *Native, edited: bool) TurnError!void {
    if (!edited or native.prewalk_used or native.stopped()) return;
    const route = native.config.prewalk orelse return;
    native.prewalk_used = true;
    if (!native.same_model(route)) try native.handoff(route, .prewalk);
}

/// The policy block in force from now on. The next request sends one `[ymir policy]`
/// notice when the model does not know it; the block after the pin changes only when the
/// pin adopts a fresh prefix (a fold, a rewind, a model change, a cold cache). `text` must
/// live until the next call.
pub fn set_policy_block(native: *Native, text: []const u8) void {
    native.lock();
    defer native.unlock();
    native.policy_now = text;
}

/// The segmented TOON access block in force from now on (`policy` + `sandbox`). Never modifies
/// the static system prompt prefix: delivered as an append-only delta only when active on turn 1
/// or when settings change, and preserved in message 0 across context folds. `text` must live
/// until the next call.
pub fn set_access_block(native: *Native, text: []const u8) void {
    native.lock();
    defer native.unlock();
    native.access_now = text;
}
/// The `effort_escalate` setting in force from now on (any thread).
pub fn set_effort_escalate(native: *Native, mode: effort_escalate.Mode) void {
    native.effort.set_mode(mode);
}
/// The `fast_mode` setting in force from the next request (any thread).
pub fn set_speed(native: *Native, speed: types.Speed) void {
    native.speed.store(speed, .release);
}
/// The `thinking_display` setting in force from the next request (any thread).
pub fn set_thinking_display(native: *Native, display: types.ThinkingDisplay) void {
    native.thinking_display.store(display, .release);
}

/// The `thinking` setting in force from the next request (any thread).
pub fn set_thinking(native: *Native, level: thinking_module.Level) void {
    native.thinking_level.store(level, .release);
}

/// The fold trigger in force from the next fold check (any thread); 0: the default.
pub fn set_fold_at(native: *Native, at: u64) void {
    native.fold_at.store(at, .release);
}

/// The `context` setting's keep budget in force from the next fold check (any thread).
pub fn set_fold_keep(native: *Native, keep: u64) void {
    native.fold_keep.store(keep, .release);
}

/// The `context` setting's pre-fold notice margin in tokens (any thread); 0: off.
pub fn set_fold_notice(native: *Native, notice: u64) void {
    native.fold_notice.store(notice, .release);
}

/// The tools mode in force from the next request (any thread). A change sends a fresh
/// prefix: the pin's tools differ.
pub fn set_tools_mode(native: *Native, mode: tools_module.Mode) void {
    native.tools_mode.store(mode, .release);
}

/// Updates operational notice category filters without altering the cached prompt prefix.
pub fn set_notices(native: *Native, toggles: notice_nonce.Toggles) void {
    native.lock();
    defer native.unlock();
    native.notice_toggles = toggles;
}

/// True when operational notice `category` is enabled for this agent.
pub fn notice_enabled(native: *Native, category: notice_nonce.Category) bool {
    native.lock();
    defer native.unlock();
    return native.notice_toggles.enabled(category);
}

fn policy_current(native: *Native, arena: Allocator) error{OutOfMemory}![]const u8 {
    native.lock();
    defer native.unlock();
    return arena.dupe(u8, native.policy_now);
}

/// A policy block the model does not know yet goes into the history as one notice, and to
/// the runner, which stores it as a session item.
fn policy_notice(native: *Native, arena: Allocator) TurnError!void {
    const now = try native.policy_current(arena);
    const change = try policy_section.change_notice(
        arena,
        native.policy_known.items,
        now,
    ) orelse return;
    native.policy_known.clearRetainingCapacity();
    try native.policy_known.appendSlice(native.gpa, now);
    try native.save(false);
    try native.history.append_text(.user, change);
    // The stored notice comes back with the history; a reopened agent knows the block in
    // force from its first request, so the notice is never sent twice.
    try native.save(true);
    try native.push_text(.notice, change);
}

fn access_current(native: *Native, arena: Allocator) error{OutOfMemory}![]const u8 {
    native.lock();
    defer native.unlock();
    return arena.dupe(u8, native.access_now);
}

/// Appends an append-only tail delta ONLY when policy/sandbox is active on turn 1 or when its
/// rendered TOON block changed mid-session. Emits 0 bytes when both are off or unchanged, and
/// never mutates the static system prompt or earlier messages.
fn access_notice(native: *Native, arena: Allocator) TurnError!void {
    const now = try native.access_current(arena);
    if (std.mem.eql(u8, native.access_known.items, now)) return;
    const had_prior = native.access_known.items.len > 0;
    const change = if (now.len == 0)
        "[ymir access] Access controls cleared (policy=off, sandbox=off)."
    else if (!had_prior)
        try std.mem.concat(arena, u8, &.{ "[ymir access]", now })
    else
        try std.mem.concat(arena, u8, &.{ "[ymir access] Access controls updated.", now });
    native.access_known.clearRetainingCapacity();
    try native.access_known.appendSlice(native.gpa, now);
    try native.save(false);
    try native.history.append_text(.user, change);
    try native.save(true);
    try native.push_text(.notice, change);
}
/// The code tooling block in force from now on (codemode/tooling.zig). The next request
/// sends one `[ymir tooling]` notice when the model does not know it.
pub fn set_tooling_block(native: *Native, text: []const u8) error{OutOfMemory}!void {
    native.lock();
    defer native.unlock();
    try native.tooling.set(native.gpa, text);
    native.tooling_has_block = true;
}

/// The per-session parts of the system text from now on: the user trusted the working
/// tree, so its instruction files join. The next request sends the new tail. The slices
/// must live as long as the agent.
pub fn set_parts(native: *Native, parts: prompt.Parts) void {
    native.lock();
    defer native.unlock();
    native.config.parts = parts;
}

/// The source of the tooling recheck; when a block is already loaded it counts as checked now,
/// otherwise the first request loads the deferred initial census before pinning the prompt.
pub fn set_tooling_source(native: *Native, source: tooling_module.Source) void {
    native.tooling_source = source;
    native.tooling_checked_ns = if (native.tooling_has_block)
        native.clock.monotonic_ns()
    else
        null;
}

/// Checks the code tooling again when `tooling_module.RECHECK_NS` passed since the last check,
/// or on the first request when startup deferred the initial census.
fn tooling_recheck(native: *Native, arena: Allocator) error{OutOfMemory}!void {
    const source = native.tooling_source orelse return;
    const now = native.clock.monotonic_ns();
    if (native.tooling_checked_ns) |checked_ns| {
        if (now -| checked_ns < tooling_module.RECHECK_NS) return;
    }
    native.tooling_checked_ns = now;
    try native.set_tooling_block(try source.block(source.context, arena));
}

/// A tooling block the model does not know yet: one notice, stored as the policy's is. The
/// notice names the codemode lines that the pinned codemode description lacks.
fn tooling_notice(native: *Native, arena: Allocator, pin: *const prompt.Pin) TurnError!void {
    var sent: []const u8 = "";
    for (pin.tools) |tool| {
        if (std.mem.eql(u8, tool.name, "codemode")) sent = tool.description;
    }
    const change = change: {
        native.lock();
        defer native.unlock();
        break :change try native.tooling.notice(arena, native.gpa, sent);
    } orelse return;
    try native.save(false);
    try native.append_user_text(change);
    try native.save(true);
    try native.push_text(.notice, change);
}

fn copy_offered_tools(native: *Native, tools: []const types.ToolSchema) error{OutOfMemory}!void {
    _ = native.offered_tools_arena.reset(.retain_capacity);
    const a = native.offered_tools_arena.allocator();
    const out = try a.alloc(types.ToolSchema, tools.len);
    for (tools, out) |tool, *dst| {
        dst.* = .{
            .guide_role = tool.guide_role,
            .name = try a.dupe(u8, tool.name),
            .description = try a.dupe(u8, tool.description),
            .schema = try a.dupe(u8, tool.schema),
            .strict = tool.strict,
            .route_name = try a.dupe(u8, tool.route_name),
            .codemode_only = tool.codemode_only,
        };
    }
    native.offered_tools = out;
}

/// Emits mid-conversation `tool_addition` / `tool_removal` blocks in a `role: "system"` message
/// when the live tool catalog changed while keeping the top-level pinned `tools` frozen.
fn inline_tools_notice(native: *Native, arena: Allocator, pin: *const prompt.Pin) TurnError!void {
    if (!native.inline_tools_active) return;
    if (native.offered_tools.len == 0 and pin.tools.len > 0) {
        try native.copy_offered_tools(pin.tools);
    }
    const offered = native.tools.schemas();
    const mode = native.tools_mode.load(.acquire);
    const fresh = try filter_provider_schemas(arena, schemas_for(offered, mode));
    if (prompt.same_tools(native.offered_tools, fresh)) return;

    var blocks: std.ArrayList(types.Block) = .empty;
    defer blocks.deinit(arena);
    for (fresh) |tool| {
        const prev = for (native.offered_tools) |cand| {
            if (std.mem.eql(u8, cand.name, tool.name)) break cand;
        } else null;
        if (prev == null or
            !std.mem.eql(u8, prev.?.schema, tool.schema) or
            !std.mem.eql(u8, prev.?.description, tool.description))
        {
            try blocks.append(arena, .{ .tool_addition = tool });
        }
    }
    for (native.offered_tools) |prev| {
        const still_present = for (fresh) |tool| {
            if (std.mem.eql(u8, tool.name, prev.name)) break true;
        } else false;
        if (!still_present) {
            try blocks.append(arena, .{ .tool_removal = prev.name });
        }
    }
    try native.copy_offered_tools(fresh);
    if (blocks.items.len == 0) return;
    try native.history.append(.{
        .role = .user,
        .mid_system = true,
        .blocks = blocks.items,
    });
}

// The log

const HistoryError = error{ OutOfMemory, LogFailed, TooLarge, BadRow };

/// Clears the cached in-memory history so the next prompt reloads all rows from `log`.
/// Called when returning to the native agent after another backend wrote turns to session.db.
pub fn invalidate_history(native: *Native) void {
    if (native.log.newest_fn == null) return;
    assert(!native.running);
    native.history.deinit();
    native.history = .init(native.gpa);
    native.message_rows.clearRetainingCapacity();
    native.saved_messages = 0;
    native.saved_blocks = 0;
    native.fold_bare = 0;
    native.fold_cache_row = null;
    native.skill_fold_floor = null;
    native.deferred_fold_due = false;
    native.history_loaded = false;
    native.ws_session.reset_chain();
}

/// Reads the history from the log before the first request. A refusal leaves the history
/// empty; the next prompt tries again. `error.BadRow` leaves the row in `bad_row`.
fn load_history(native: *Native, bad_row: ?*transcript.BadRow) HistoryError!void {
    if (native.history_loaded) return;
    const newest = native.log.newest_fn orelse {
        native.history_loaded = true;
        return;
    };
    // A history made before the log was set stays as it is.
    if (native.history.items().len > 0) {
        native.history_loaded = true;
        return;
    }
    var arena_state: std.heap.ArenaAllocator = .init(native.gpa);
    defer arena_state.deinit();
    var loader: transcript.Loader = .{ .arena = arena_state.allocator() };
    try newest(native.log.context, loader.visit());
    if (loader.failure) |failure| switch (failure) {
        .out_of_memory => return error.OutOfMemory,
        .too_large => return error.TooLarge,
        .bad_row => |bad| {
            if (bad_row) |out| out.* = bad;
            return error.BadRow;
        },
    };
    const loaded = try loader.finish();
    if (loaded.messages.len > History.MESSAGES_MAX) return error.TooLarge;
    errdefer {
        native.history.deinit();
        native.history = .init(native.gpa);
        native.message_rows.clearRetainingCapacity();
    }
    try native.message_rows.appendSlice(native.gpa, loaded.firsts);
    if (loader.note) |note| try native.history.restore_fold_skills(note.row.fold_skills);
    for (loaded.messages) |message| native.history.append(message) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.HistoryFull => unreachable,
    };
    errdefer comptime unreachable;
    const messages = native.history.items();
    native.saved_messages = @intCast(messages.len);
    native.saved_blocks = if (messages.len > 0) @intCast(
        messages[messages.len - 1].blocks.len,
    ) else 0;
    native.context_ratio = loader.context_ratio orelse 1;
    native.history.has_fold = loader.note != null;
    if (loader.note) |note| {
        native.fold_bare = @intCast(@min(note.row.fold_bare, messages.len));
        native.fold_cache_row = note.row.fold_cache_row;
    }
    native.skill_fold_floor = if (loader.note) |note| note.row.fold_keep else null;
    native.deferred_fold_due = false;
    native.history_loaded = true;
}

/// Writes the rows of the history that the log does not hold yet. Best effort: a row the
/// log did not store is missing in the next process. `is_notice`: the rows are ymir's notice.
fn save(native: *Native, is_notice: bool) error{OutOfMemory}!void {
    try native.save_rows(.{ .notice = is_notice });
}

fn save_rows(native: *Native, mark: transcript.Mark) error{OutOfMemory}!void {
    const append = native.log.append_fn orelse return;
    const messages = native.history.items();
    var arena_state: std.heap.ArenaAllocator = .init(native.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const at_ms = mark.at_ms orelse native.clock.wall_ms();
    if (mark.answer != null) {
        assert(native.saved_messages < messages.len);
        assert(messages[messages.len - 1].role == .assistant);
    }
    if (native.saved_messages > 0) {
        // Texts added to the last saved message (a steer, a notice after the results).
        const index = native.saved_messages - 1;
        const message = messages[index];
        if (message.blocks.len > native.saved_blocks) {
            assert(message.role == .user);
            const rest: types.Message = .{
                .role = .user,
                .blocks = message.blocks[native.saved_blocks..],
            };
            const rows = try transcript.rows_of(arena, rest, calls_before(messages, index), .{
                .notice = mark.notice,
            }, at_ms);
            for (rows) |row| native.note_row(append(native.log.context, at_ms, row, 0));
            native.saved_blocks = @intCast(message.blocks.len);
        }
    }
    try native.message_rows.ensureTotalCapacity(native.gpa, messages.len);
    var index: usize = native.saved_messages;
    while (index < messages.len) : (index += 1) {
        const message = messages[index];
        const apart = message.role == .user and index > 0 and messages[index - 1].role == .user;
        const window: u64 = if (message.role == .assistant) native.config.window else 0;
        const rows = try transcript.rows_of(arena, message, calls_before(
            messages,
            index,
        ), .{
            .apart = apart,
            .notice = mark.notice,
            .context_ratio = if (message.role == .assistant) native.context_ratio else null,
            .answer = if (index + 1 == messages.len) mark.answer else null,
            .user_item = if (index + 1 == messages.len) mark.user_item else null,
        }, at_ms);
        var first: i64 = transcript.KEEP_NONE;
        for (rows, 0..) |row, k| {
            const n = append(native.log.context, at_ms, row, window);
            native.note_row(n);
            if (k == 0) first = n orelse transcript.KEEP_NONE;
        }
        native.message_rows.appendAssumeCapacity(first);
        native.saved_messages = @intCast(index + 1);
        native.saved_blocks = @intCast(message.blocks.len);
    }
}

/// Writes the fold's note row after `history.fold(note, keep)`: the history after it is
/// the note and the rows of the kept messages.
fn save_fold(native: *Native, keep: usize, keep_row: i64) error{OutOfMemory}!void {
    const append = native.log.append_fn orelse return;
    const messages = native.history.items();
    const previous_count = native.message_rows.items.len;
    // `save` ran before the fold: each message before it has its row.
    assert(previous_count >= keep);
    assert(messages.len == previous_count - keep + 1);
    try native.message_rows.ensureTotalCapacity(native.gpa, messages.len);
    var arena_state: std.heap.ArenaAllocator = .init(native.gpa);
    defer arena_state.deinit();
    const at_ms = native.clock.wall_ms();
    const note_rows = try transcript.rows_of(arena_state.allocator(), messages[0], null, .{
        .fold_keep = keep_row,
        .context_ratio = native.context_ratio,
        .fold_bare = native.fold_bare,
        .fold_cache_row = native.fold_cache_row,
        .fold_skills = native.history.fold_skills,
    }, at_ms);
    assert(note_rows.len == 1);
    const stored = append(native.log.context, at_ms, note_rows[0], 0);
    native.note_row(stored);
    const n = stored orelse transcript.KEEP_NONE;
    const rows = native.message_rows.allocatedSlice();
    @memmove(rows[1..messages.len], rows[keep..previous_count]);
    rows[0] = n;
    native.message_rows.items.len = messages.len;
    native.saved_messages = @intCast(messages.len);
    native.saved_blocks = @intCast(messages[messages.len - 1].blocks.len);
}

fn note_row(native: *Native, stored: ?i64) void {
    if (stored) |n| native.last_row = @max(native.last_row, n);
}

fn calls_before(messages: []const types.Message, index: usize) ?types.Message {
    if (index == 0 or messages[index - 1].role != .assistant) return null;
    return messages[index - 1];
}

const Steer = struct {
    owned: OwnedInput,
    skill: ?types.SkillProvenance,
    user: ?Item,
    literal: bool,
    /// Text that only the model sees, before the user's text.
    model_prefix: []const u8 = "",
    /// The agent's thread reads it now or has read it: `withdraw` answers `taken`.
    taken: bool = false,

    fn deinit(steer: *Steer, gpa: Allocator) void {
        gpa.free(steer.model_prefix);
        steer.owned.deinit(gpa);
        if (steer.user) |*item| item.free(gpa);
        if (steer.skill) |origin| gpa.free(origin.name);
    }
};

/// The caller holds the lock and checks the queue limit.
fn add_steer(
    native: *Native,
    input: protocol.Input,
    provenance: ?types.SkillProvenance,
    user: ?seam.UserItem,
    literal: bool,
) error{OutOfMemory}!void {
    assert(native.steers.items.len < STEERS_MAX);
    assert(provenance == null or input.images.len == 0);
    var owned: OwnedInput = try .init(native.gpa, input);
    errdefer owned.deinit(native.gpa);
    var skill = provenance;
    if (skill) |*origin| origin.name = try native.gpa.dupe(u8, origin.name);
    errdefer if (skill) |origin| native.gpa.free(origin.name);
    var item: ?Item = if (user) |value| try Item.user_header(native.gpa, value) else null;
    errdefer if (item) |*value| value.free(native.gpa);
    try native.steers.append(native.gpa, .{
        .owned = owned,
        .skill = skill,
        .user = item,
        .literal = literal,
    });
}

fn clear_steers(native: *Native) void {
    for (native.steers.items) |*steer| steer.deinit(native.gpa);
    native.steers.clearRetainingCapacity();
    native.steered.store(false, .release);
}

/// The turn's thread takes no more steers. The runner withdraws each user steer that is left; a
/// notice stays for the next turn, or goes when the turn was stopped.
fn end_steers(native: *Native) void {
    native.lock();
    defer native.unlock();
    const interrupted = native.abort.load(.acquire);
    var index = native.steers.items.len;
    while (index > 0) {
        index -= 1;
        const steer = &native.steers.items[index];
        steer.taken = false;
        if (interrupted and steer.user == null) native.remove_steer(index);
    }
}

/// The caller holds the lock.
fn remove_steer(native: *Native, index: usize) void {
    var steer = native.steers.orderedRemove(index);
    steer.deinit(native.gpa);
    const waits = for (native.steers.items) |*left| {
        if (left.skill == null and !left.literal) break true;
    } else false;
    native.steered.store(waits, .release);
}

/// Marks the first steer taken, so that a withdrawal cannot leave the next request without it.
/// The caller holds the lock. False: no steer waits.
fn claim_steer(native: *Native) bool {
    if (native.steers.items.len == 0) return false;
    native.steers.items[0].taken = true;
    return true;
}

fn clear_queue(native: *Native) void {
    for (native.queue.items) |*item| item.free(native.gpa);
    native.queue.clearRetainingCapacity();
}

// The task thread

fn start_task(native: *Native, task: Task) std.Thread.SpawnError!void {
    assert(native.thread == null);
    native.stop.store(false, .release);
    native.abort_call = .{};
    native.answer_event.reset();
    native.task = task;
    native.thread = std.Thread.spawn(.{}, run_task, .{native}) catch |err| {
        native.task = .none;
        return err;
    };
}

/// Stops the running task, if any, and waits for its thread. Returns the task it was.
fn end_task(native: *Native) Task {
    const thread = native.thread orelse return .none;
    native.stop.store(true, .release);
    native.abort_call.set(native.io);
    native.answer_event.set(native.io);
    native.boundary_event.set(native.io);
    thread.join();
    native.thread = null;
    const task = native.task;
    native.task = .none;
    native.lock();
    native.waiting_approval = false;
    native.unlock();
    return task;
}

fn run_task(native: *Native) void {
    switch (native.task) {
        .none => unreachable,
        .turn => {
            _ = native.usage_turn_seq.fetchAdd(1, .monotonic);
            native.run_stats = .start(native.clock.monotonic_ns());
            defer native.set_queue_reserve(0);
            const turned = native.turn();
            // The idle agent keeps no request for pings.
            native.keepwarm.forget();
            _ = native.request_arena.reset(.{
                .retain_with_limit = REQUEST_ARENA_RETAIN_BYTES_MAX,
            });
            native.lock();
            native.accepting_steers = false;
            native.unlock();
            // The rows of the answer and of a cancel's results; on no memory they go with
            // the next save.
            native.save(false) catch |err| switch (err) {
                error.OutOfMemory => {},
            };
            native.flush_skills() catch |err| std.log.warn(
                "agent: skill history did not save: {t}",
                .{err},
            );
            // Before the turn's end goes out: a reader of the end finds the line.
            telemetry.append_run(
                native.io,
                native.config.run_stats,
                &native.run_stats,
                native.telemetry_meta(),
                native.clock.monotonic_ns(),
            );
            native.hooks.vtable.turn_end(native.hooks.context);
            const result = turned catch |err| {
                if (err != error.FoldFailed and !native.stopped()) native.push_turn_failure(
                    switch (err) {
                        error.OutOfMemory => "the agent ran out of memory",
                        error.HistoryFull => "the history is full: fold or start a new session",
                        error.QueueFull => "the agent's output queue is full",
                        error.ConcurrencyUnavailable => "the tool batch could not start",
                        error.FoldFailed => unreachable,
                    },
                ) catch |push_err| switch (push_err) {
                    error.OutOfMemory, error.QueueFull => std.log.warn(
                        "agent: the turn failure was not queued: {t}",
                        .{push_err},
                    ),
                };
                native.wake.call();
                return;
            };
            if (result == .completed and !native.stopped()) {
                native.push(.{ .kind = .done }) catch |err| switch (err) {
                    error.OutOfMemory, error.QueueFull => std.log.warn(
                        "agent: the turn end was not queued: {t}",
                        .{err},
                    ),
                };
            }
            native.wake.call();
            if (!native.stopped()) native.hooks.vtable.idle(native.hooks.context, &native.stop);
        },
    }
}

const TurnError = error{ OutOfMemory, HistoryFull, QueueFull, FoldFailed, ConcurrencyUnavailable };

const Continuation = enum {
    length,
    empty,
    broken,

    fn reminder(reason: Continuation) []const u8 {
        return switch (reason) {
            .length => "<system-reminder>Your last answer was cut at the output limit. " ++
                "Go on exactly where it stopped; send a tool call that was cut again, " ++
                "whole.</system-reminder>",
            .empty => "<system-reminder>Your last answer had no text and no tool call: " ++
                "the task is not done. Go on with the next tool call, or give the " ++
                "final answer.</system-reminder>",
            .broken => "<system-reminder>Your last tool batch was incomplete and did not run. " ++
                "Send the whole batch again, or give the final answer.</system-reminder>",
        };
    }
};

const Answer = union(enum) {
    ended,
    batch: u8,
    fallback: Handoff,
    continuation: struct { reason: Continuation, progress: bool },
    /// A stream rule cut the answer: the request goes again with the rule's reminder.
    rule_cut,
};

// As in the reference, useful text resets the limit on consecutive unproductive answers.
const EMPTY_CONTINUATIONS_MAX = 2;

const TurnResult = enum { completed, ended };

fn turn(native: *Native) TurnError!TurnResult {
    defer native.opens_tool_message = false;
    defer native.turn_step = 0;
    var step: u32 = 0;
    var empty_continuations: u8 = 0;
    var reminder: ?Continuation = null;
    try native.rules.load(native.gpa, native.io, native.config.rules_dirs);
    native.rules.run_start();
    native.turn_start_ns = native.clock.monotonic_ns();
    // A subagent's step limit tells whether the turn committed or changed files.
    const tree = native.turn_tree();
    const print_before: ?tree_print.Print = if (tree) |t|
        try t.take(native.gpa, .{})
    else
        null;
    while (step < STEPS_MAX) : (step += 1) {
        native.turn_step = step + 1;
        if (native.stopped()) return .ended;
        try native.take_steers();
        _ = try native.take_orchestrator_steers();
        _ = try native.take_mail();
        if (native.config.model_control) |control| try control.read(control.context, native);
        try native.triage_if_due();
        try native.fold_if_due();
        // Steers admitted during the fold stay queued for the following step.
        if (native.stopped()) return .ended;
        const answer = try native.request(reminder);
        reminder = null;
        switch (answer) {
            .ended => return .ended,
            .rule_cut => {},
            .fallback => |cause| {
                const route = native.fallback_route().?;
                native.fallback_used = true;
                native.run_stats.fallbacks += 1;
                try native.handoff(route, cause);
            },
            .continuation => |next| {
                if (next.progress) {
                    empty_continuations = 0;
                } else {
                    if (empty_continuations == EMPTY_CONTINUATIONS_MAX) {
                        if (next.reason == .empty) return .completed;
                        try native.push_text(.failure, "the provider returned no usable answer");
                        return .ended;
                    }
                    empty_continuations += 1;
                }
                switch (next.reason) {
                    .length, .empty => native.run_stats.stops += 1,
                    .broken => {},
                }
                reminder = next.reason;
            },
            .batch => |calls| {
                if (native.stopped() and !native.stream_ready) {
                    try native.close_calls();
                    return .ended;
                }
                empty_continuations = 0;
                if (calls == 0) {
                    const orchestrator_steered = try native.take_orchestrator_steers();
                    native.lock();
                    const skills_pending = if (native.config.skills) |skills|
                        skills.pending()
                    else
                        false;
                    const steered = native.claim_steer();
                    const more = orchestrator_steered or steered or skills_pending;
                    if (!more) native.accepting_steers = false;
                    native.unlock();
                    if (more) continue;
                    return .completed;
                }
                const batch = try native.run_batch();
                try native.prewalk_after(batch.edited);
                if (try native.wait_ends(batch.report_candidate)) return .completed;
            },
        }
    }
    const progress = if (print_before) |before|
        (try tree.?.take(native.gpa, before)).hash != before.hash
    else
        false;
    try native.push(.{
        .kind = .failure,
        .a = try native.gpa.dupe(u8, "the turn reached its step limit"),
        .failure_kind = .step_limit,
        .failure_progress = progress,
    });
    native.wake.call();
    return .ended;
}

/// The work tree of a subagent's turn (it has a wait tool and a folder); null: none.
fn turn_tree(native: *const Native) ?tree_print.Tree {
    if (native.config.turn_wait == null or native.config.parts.cwd.len == 0) return null;
    return .{
        .io = native.io,
        .cwd = native.config.parts.cwd,
        .git_env = native.config.git_env,
        .index_cache = native.config.index_cache,
    };
}

/// The context figures of the budget line, in real tokens: the estimate once the batch's
/// results join the context, and the fold trigger (0: no fold is set).
pub const BudgetContext = struct { tokens: u64, threshold: u64 };

/// Whether the batch of request `step` of the turn gets the budget line: at step 1, at steps
/// 64, 128 and 192, then each 8 steps from 224.
pub fn budget_shows(step: u32) bool {
    assert(step <= STEPS_MAX);
    const early = step > 0 and step < BUDGET_LATE_FROM and step % 64 == 0;
    const late = step >= BUDGET_LATE_FROM and step % BUDGET_EVERY_LATE == 0;
    return step == 1 or early or late;
}

/// The step budget line on the last result of the batch of request `step` of the turn, at the
/// steps of `budget_shows`. Empty at the other steps.
pub fn budget_line(
    arena: Allocator,
    step: u32,
    elapsed_ns: u64,
    context: BudgetContext,
) Allocator.Error![]const u8 {
    if (!budget_shows(step)) return "";
    const minutes = elapsed_ns / std.time.ns_per_min;
    const tail = if (step == 1)
        ". Use the steps the task needs."
    else if (step == BUDGET_WRAP_STEP)
        ". Commit your work and write what is left."
    else
        "";
    if (context.threshold == 0) return arena.print(
        "[ymir budget] step {d} of {d} in this turn, {d} min elapsed (no time limit){s}",
        .{ step, STEPS_MAX, minutes, tail },
    );
    return arena.print(
        "[ymir budget] step {d} of {d} in this turn, {d} min elapsed (no time limit), " ++
            "context {d}k of {d}k tokens before the next fold{s}",
        .{
            step,
            STEPS_MAX,
            minutes,
            @divFloor(context.tokens + 500, 1000),
            @divFloor(context.threshold + 500, 1000),
            tail,
        },
    );
}

/// A wait call of the batch ends the turn unless a user message came meanwhile; then the
/// wait is taken back and the turn goes on (the reference's wait_end).
fn wait_ends(native: *Native, report_candidate: bool) TurnError!bool {
    const hook = native.config.turn_wait orelse return false;
    const end = hook.ending_fn(hook.context, report_candidate);
    const more = switch (end) {
        .none => return false,
        .wait => false,
        .report => try native.take_orchestrator_steers() or try native.take_mail(),
    };
    native.lock();
    const skills_pending = if (native.config.skills) |skills| skills.pending() else false;
    const steered = native.claim_steer();
    const sleeps = !more and !steered and !(end == .report and skills_pending);
    if (sleeps) native.accepting_steers = false;
    native.unlock();
    hook.settle_fn(hook.context, sleeps);
    return sleeps;
}

fn take_orchestrator_steers(native: *Native) TurnError!bool {
    var scratch: std.heap.ArenaAllocator = .init(native.gpa);
    defer scratch.deinit();
    const sources = native.notes;
    const texts = try sources.vtable.take_steers(sources.context, scratch.allocator());
    for (texts) |text| try native.append_user_text(text);
    return texts.len > 0;
}

/// The agent's mail joins the next request: a notice that came while the turn was busy
/// costs no request of its own. At the turn's end it waits for the idle mail watch.
fn take_mail(native: *Native) TurnError!bool {
    var scratch: std.heap.ArenaAllocator = .init(native.gpa);
    defer scratch.deinit();
    const sources = native.notes;
    const texts = try sources.vtable.take_mail(sources.context, scratch.allocator());
    for (texts) |text| try native.append_user_text(text);
    return texts.len > 0;
}

/// Put each queued user steer in its own step before selecting a fold boundary.
fn take_steers(native: *Native) TurnError!void {
    for (0..STEERS_MAX) |_| {
        if (!try native.take_steer()) return;
    }
}

/// Puts the first steer in the history. The lock is free while its mentioned files are read:
/// the claim keeps the steer in place. An error before the history has it gives it back.
fn take_steer(native: *Native) TurnError!bool {
    const steer = claimed: {
        native.lock();
        defer native.unlock();
        if (!native.claim_steer()) return false;
        break :claimed native.steers.items[0];
    };
    const user = native.read_steer(steer) catch |err| {
        native.lock();
        defer native.unlock();
        native.steers.items[0].taken = false;
        return err;
    };
    native.lock();
    defer native.unlock();
    assert(native.steers.items[0].taken);
    if (user) |input| {
        var item = native.steers.items[0].user.?;
        native.steers.items[0].user = null;
        item.user_input = input;
        native.remove_steer(0);
        try native.enqueue_locked(item);
        native.wake.call();
    } else {
        native.remove_steer(0);
    }
    return true;
}

/// Appends a claimed steer to the history. The result is the input of its user item.
fn read_steer(native: *Native, steer: Steer) TurnError!?OwnedInput {
    assert(steer.taken);
    const input = steer.owned.input;
    if (steer.skill) |origin| {
        try native.append_user_block(.{ .skill_text = .{
            .text = input.text,
            .provenance = origin,
        } });
        return null;
    }
    if (steer.literal) {
        try native.save(false);
        try native.append_user_input(input);
        try native.save(true);
        return null;
    }
    var mention_arena: std.heap.ArenaAllocator = .init(native.gpa);
    defer mention_arena.deinit();
    const arena = mention_arena.allocator();
    var model_input = try native.expand_mentions(arena, input);
    model_input.text = try std.mem.concat(arena, u8, &.{ steer.model_prefix, model_input.text });
    var read: ?OwnedInput = if (steer.user == null) null else try .init(native.gpa, input);
    errdefer if (read) |*value| value.deinit(native.gpa);
    // Each steer starts a user step, including a steer with no images.
    try native.append_prompt(model_input, if (steer.user) |item| item.a else null);
    return read;
}

/// The input for the model: `input` with the source that its mentions name, when the result is a
/// valid envelope.
fn expand_mentions(
    native: *Native,
    arena: Allocator,
    input: protocol.Input,
) Allocator.Error!protocol.Input {
    const reader: mention.Reader = .{ .context = native, .read_fn = mention_read };
    const text = (try mention.expand(arena, input.text, reader)) orelse return input;
    const boundary: i64 = @intCast(input.text.len);
    _ = mention.mention_envelope(arena, text, boundary) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UntrustedBoundary,
        error.MissingHeader,
        error.EmptyEnvelope,
        error.InvalidRecord,
        error.InvalidSourceFrame,
        error.UnmatchedMention,
        error.StatusMismatch,
        => return input,
    };
    return .{ .text = text, .images = input.images };
}

const MENTION_CALL_ID = audit.MENTION_CALL_ID;
const MENTION_ASK = "the read needs approval: an eager mention does not ask; source not supplied";

/// A mention's read: the gate first, as for the model's calls, then the read tool.
fn mention_read(
    context: *anyopaque,
    arena: Allocator,
    args_json: []const u8,
    source_left: *u32,
) Allocator.Error!mention.Read {
    const native = from(context);
    if (native.stopped()) return .{ .text = "stopped before mention read", .failed = true };
    switch (native.gate.check(.{
        .id = MENTION_CALL_ID,
        .name = "read",
        .args = args_json,
        .stop = &native.stop,
    })) {
        .allow => {},
        .deny => |why| return .{ .text = try arena.dupe(u8, why), .failed = true },
        .ask => return .{ .text = MENTION_ASK, .failed = true },
    }
    const result = native.tools.run(arena, .{
        .id = MENTION_CALL_ID,
        .name = "read",
        .args_json = args_json,
        .mention_source_left = source_left,
    }, &native.stop);
    return .{ .text = result.text, .failed = result.is_error, .details = result.details };
}

/// Appends the input of the user item `id` and saves it at once with that id. A runner that dies
/// before it publishes the item finds it in the history at the next open.
fn append_prompt(
    native: *Native,
    input: protocol.Input,
    id: ?[]const u8,
) error{ OutOfMemory, HistoryFull }!void {
    const item = id orelse return native.append_user_input(input);
    // The rows before it have no part in the item.
    try native.save(false);
    try native.append_user_input(input);
    native.save_rows(.{
        .user_item = .{ .session = native.config.session, .id = item },
    }) catch |err| switch (err) {
        // The history has it: the next save writes the row, without the id.
        error.OutOfMemory => std.log.warn("agent: the row of a user item was not saved", .{}),
    };
}

fn append_user_input(
    native: *Native,
    input: protocol.Input,
) error{ OutOfMemory, HistoryFull }!void {
    assert(input.images.len <= protocol.INPUT_IMAGES_MAX);
    var blocks: [1 + protocol.INPUT_IMAGES_MAX]types.Block = undefined;
    blocks[0] = .{ .text = input.text };
    for (blocks[1..][0..input.images.len], input.images) |*block, image| {
        block.* = .{ .image = .{ .media_type = image.mime_type, .data = image.base64 } };
    }
    const first: usize = if (input.text.len == 0 and input.images.len > 0) 1 else 0;
    try native.history.append(.{ .role = .user, .blocks = blocks[first .. 1 + input.images.len] });
}

fn append_user_text(native: *Native, text: []const u8) TurnError!void {
    try native.append_user_block(.{ .text = text });
}

/// One more block in the last user message, or a new user message after an answer.
fn append_user_block(native: *Native, block: types.Block) TurnError!void {
    const messages = native.history.items();
    const note: usize = @intFromBool(native.history.has_fold);
    if (messages.len > note and messages[messages.len - 1].role == .user and
        !messages[messages.len - 1].mid_system)
    {
        try native.history.add_to_last(block);
    } else {
        try native.history.append(.{ .role = .user, .blocks = &.{block} });
    }
}

/// Every call of the last answer gets a result (a cancel between the answer and its calls).
fn close_calls(native: *Native) TurnError!void {
    try native.history.close_open_calls();
}

// Requests

/// The system tail after the pin: the pinned tail, then the tooling and policy blocks of
/// the pin.
fn system_of(native: *Native, arena: Allocator, pin: *const prompt.Pin) error{
    OutOfMemory,
}!types.System {
    if (native.policy_sent.items.len == 0 and native.tooling.sent.items.len == 0) return .{
        .head = pin.head,
        .tail = pin.tail,
    };
    return .{ .head = pin.head, .tail = try std.mem.concat(
        arena,
        u8,
        &.{ pin.tail, native.tooling.sent.items, native.policy_sent.items },
    ) };
}

fn pin_key(native: *const Native, buffer: []u8) []const u8 {
    return std.mem.print(buffer, "prefix_pin:{s}", .{native.config.session}) catch "prefix_pin:";
}

/// The prefix this request sends: the pin, or a fresh prefix the pin adopts.
fn prefix(native: *Native, arena: Allocator) error{OutOfMemory}!*const prompt.Pin {
    var key_buffer: [160]u8 = undefined;
    const key = native.pin_key(&key_buffer);
    if (!native.pin_loaded) {
        native.pin_loaded = true;
        if (native.pins.get_fn) |get| {
            if (get(native.pins.context, native.gpa, key)) |text| {
                defer native.gpa.free(text);
                native.pin = try prompt.Pin.of_record(native.gpa, text);
            }
        }
    }
    var parts = native.config.parts;
    if (native.config.parts_source) |source| try source.fresh_fn(source.context, arena, &parts);
    var tail: Writer.Allocating = .init(arena);
    prompt.write_tail(&tail.writer, parts) catch return error.OutOfMemory;
    const offered = native.tools.schemas();
    const mode = native.tools_mode.load(.acquire);
    const own_all = schemas_for(offered, mode);
    const own = try filter_provider_schemas(arena, own_all);
    // A set with no codemode goes out whole, and its direct calls run.
    native.sent_tools_mode = if (own.len == 1 and std.mem.eql(
        u8,
        own[0].name,
        CODEMODE_NAME,
    )) mode else .all;
    const schemas = own;
    const level = native.thinking_now();
    const pol_now = try native.policy_current(arena);
    const tool_now = blk: {
        native.lock();
        defer native.unlock();
        break :blk try arena.dupe(u8, native.tooling.now.items);
    };
    const fresh: prompt.Prefix = .{
        .model = native.config.model,
        .thinking = if (level == .adaptive) "" else @tagName(level),
        .user = prompt.user_digest(parts),
        .parts = prompt.user_parts_of(parts),
        .head = native.config.head,
        .tail = tail.written(),
        .tools = schemas,
        .preferred = prompt.preferred_of(schemas),
        .policy = pol_now,
        .tooling = tool_now,
    };
    const held: ?*const prompt.Pin = if (native.pin) |*pin| pin else null;
    const refused = native.lookups.refused(
        native.io,
        native.config.descriptor.id,
        native.config.model,
    );
    const can_inline_tools = held != null and
        held.?.tools.len > 0 and
        native.config.descriptor.wire == .anthropic and
        anthropic_wire.supports_inline_tools(native.config.model) and
        !refused.contains(.inline_tools);
    const facts: prompt.Facts = .{
        .rewrite = native.rewrite,
        .fold_bytes = native.fold_bytes,
        .cold = native.pin_cold_now(),
        .inline_tools = can_inline_tools,
    };
    native.pin_why = prompt.decide(held, fresh, facts);
    native.pin_cold = facts.cold;
    native.pin_cause = if (native.pin_why) |why|
        prompt.adoption_cause(held, why, fresh, facts)
    else
        .{};
    const adopts = native.pin_why != null;
    native.inline_tools_active = can_inline_tools and !adopts;
    if (adopts) {
        // The fresh block goes out with a fresh prefix; the model knows it from then on.
        native.policy_sent.clearRetainingCapacity();
        try native.policy_sent.appendSlice(native.gpa, pol_now);
        native.policy_known.clearRetainingCapacity();
        try native.policy_known.appendSlice(native.gpa, pol_now);
        native.policy_pinned = true;
        {
            native.lock();
            defer native.unlock();
            try native.tooling.adopt(native.gpa);
        }
        const next = try prompt.Pin.of(native.gpa, fresh);
        if (native.pin) |*pin| pin.deinit();
        native.pin = next;
        try native.copy_offered_tools(native.pin.?.tools);
        if (native.pins.put_fn) |put| {
            var record: Writer.Allocating = .init(arena);
            if (native.pin.?.write_record(&record.writer)) {
                put(native.pins.context, key, record.written());
            } else |_| {}
        }
    } else if (!native.policy_pinned) {
        // Resumed session with a valid stored pin: restore pinned tail blocks so `system.tail`
        // stays byte-identical to the cached prefix; any offline deltas go out as inline notices.
        const pinned = held.?;
        native.policy_sent.clearRetainingCapacity();
        try native.policy_sent.appendSlice(native.gpa, pinned.policy);
        native.policy_known.clearRetainingCapacity();
        try native.policy_known.appendSlice(native.gpa, pinned.policy);
        native.policy_pinned = true;
        {
            native.lock();
            defer native.unlock();
            try native.tooling.restore_sent(native.gpa, pinned.tooling);
        }
        if (native.offered_tools.len == 0 and pinned.tools.len > 0) {
            try native.copy_offered_tools(pinned.tools);
        }
    }
    native.rewrite = .none;
    return &native.pin.?;
}

fn flush_skills(native: *Native) error{OutOfMemory}!void {
    const skills = native.config.skills orelse return;
    var scratch: std.heap.ArenaAllocator = .init(native.gpa);
    defer scratch.deinit();
    native.note_row(try skills.flush(scratch.allocator(), native.log, native.clock.wall_ms()));
}

fn rewrite_skills(native: *Native) error{OutOfMemory}!void {
    const skills = native.config.skills orelse return;
    const level = native.thinking_level.load(.acquire);
    const changed = if (native.skill_last_thinking) |previous| previous != level else false;
    const rewritten = if (native.pin_why) |why| switch (why) {
        .rewrite, .model, .cold, .new => true,
        .user, .tools => false,
    } else false;
    native.skill_last_thinking = level;
    if (!changed and !rewritten) return;
    const messages = native.history.items();
    if (messages.len > 0 and messages[messages.len - 1].role == .assistant) return;
    try skills.rewrite();
}

fn thinking_strip_end(native: *const Native) usize {
    const adaptive = anthropic_wire.adaptive(native.config.model);
    return fold.strip_end(native.history.items(), adaptive);
}

fn context_view(
    native: *Native,
    arena: Allocator,
    sent: bool,
) Allocator.Error![]const types.Message {
    var history = native.history.items();
    const bare = @min(native.fold_bare, native.thinking_strip_end());
    if (bare > 0) history = try fold.strip_thinking(arena, history, bare);
    var firsts: []const i64 = native.message_rows.items;
    const skills = native.config.skills;
    var cache_through: ?i64 = null;
    if (sent and native.config.descriptor.flags.cache_marks == .explicit and native.fold_bare > 0) {
        const index = native.fold_bare - 1;
        if (skills != null) {
            cache_through = native.fold_cache_row orelse if (index == 0)
                (native.skill_fold_floor orelse 1) - 1
            else if (index < firsts.len)
                firsts[index]
            else
                null;
        }
        if (cache_through == null and index < history.len) {
            const marked = try arena.dupe(types.Message, history);
            marked[index].cache = true;
            history = marked;
        }
    }
    history, firsts = try native.history.for_provider(arena, history, firsts);
    const carried = native.history.fold_skills;
    if (carried.len > 0) {
        assert(history.len > 0);
        const messages = try arena.alloc(types.Message, history.len + carried.len);
        const rows = try arena.alloc(i64, messages.len);
        @memset(rows, transcript.KEEP_NONE - 1);
        messages[0] = history[0];
        for (carried, 1..) |*skill, index| {
            messages[index] = .{ .role = .user, .blocks = (&skill.block)[0..1] };
            rows[index] = skill.row;
        }
        @memcpy(messages[1 + carried.len ..], history[1..]);
        if (firsts.len > 1) @memcpy(rows[1 + carried.len ..][0 .. firsts.len - 1], firsts[1..]);
        history = messages;
        firsts = rows;
    }
    const projected = if (skills) |session_skills| try session_skills.project_view(
        arena,
        history,
        firsts,
        native.skill_fold_floor,
        if (sent) .{ .send = cache_through } else .estimate,
    ) else history;
    return fold.skill_view_once(arena, projected);
}

fn request_of(
    native: *Native,
    arena: Allocator,
    pin: *const prompt.Pin,
    reminder: ?Continuation,
) error{OutOfMemory}!types.Request {
    const view = try native.context_view(arena, true);
    // Every call gets its result: a run that stopped mid-call left one without.
    const projected = try fold.pair_calls(arena, view);
    const messages = if (reminder) |reason| messages: {
        const with_reminder = try arena.alloc(types.Message, projected.len + 1);
        @memcpy(with_reminder[0..projected.len], projected);
        const block = try arena.create(types.Block);
        block.* = .{ .text = reason.reminder() };
        with_reminder[projected.len] = .{ .role = .user, .blocks = block[0..1] };
        break :messages with_reminder;
    } else projected;
    const level = native.thinking_now();
    const sent = thinking_module.sent(native.config.descriptor, native.config.model, level);
    return .{
        .model = native.config.model,
        .system = try native.system_of(arena, pin),
        .messages = messages,
        .tools = pin.tools,
        .thinking = sent.thinking,
        .effort = thinking_module.request_effort(
            native.config.descriptor,
            native.config.model,
            level,
            &native.effort,
        ),
        .speed = native.speed.load(.acquire),
        .thinking_display = native.thinking_display.load(.acquire),
        .cache_key = native.config.session,
        .context_management = native.context_management_for(sent.thinking),
    };
}

/// The thinking level the next request sends: the route's, else the configured one.
fn thinking_now(native: *const Native) thinking_module.Level {
    const configured_level = native.thinking_level.load(.acquire);
    const routed_level = if (native.active_route) |route| route.thinking else null;
    return routed_level orelse configured_level;
}

/// Server-side context editing / compaction parameters for `request_of`.
fn context_management_for(
    native: *const Native,
    thinking_mode: types.ThinkingMode,
) types.ContextManagement {
    const window = native.config.window;
    if (window < 100_000) return .{};
    const trigger_tokens = fold.trigger(window, native.fold_at.load(.acquire));
    if (trigger_tokens == 0) return .{};
    return switch (native.config.descriptor.wire) {
        .anthropic => if (anthropic_wire.supports_context_management(native.config.model)) .{
            .clear_tool_uses_trigger = @intCast(@max(@as(u64, 30_000), (trigger_tokens * 7) / 10)),
            .clear_tool_uses_keep = 6,
            .clear_tool_uses_at_least = 5_000,
            .clear_thinking_keep_turns = if (anthropic_wire.adaptive(native.config.model) and
                thinking_mode == .adaptive) 2 else 0,
        } else .{},
        .responses => .{
            .responses_compact_threshold = @intCast(
                @max(@as(u64, 64_000), (trigger_tokens * 85) / 100),
            ),
        },
        .chat, .custom => .{},
    };
}

/// Digests `sent` for the run's cache diagnostics and names why its cached prefix changed.
/// `reminder`: the last message is the request-only continuation reminder.
fn observe_cache(
    native: *Native,
    sent: *const types.Request,
    reminder: bool,
    pin: cache_watch.PinFacts,
) cache_watch.Why {
    const known = native.cache_seen.ready;
    const stats = &native.run_stats;
    assert(sent.messages.len >= @intFromBool(reminder));
    _ = stats.cache.observe(.{
        .provider = native.config.descriptor.id,
        .wire = native.config.descriptor.wire,
        .session = native.config.session,
        .request = sent,
        .messages = sent.messages[0 .. sent.messages.len - @intFromBool(reminder)],
        .generation = .{ stats.folds, stats.rewinds },
    }, &native.cache_seen);
    const why = cache_watch.cause_of(pin, stats.cache.delta, known, sent);
    stats.cache.causes.getPtr(why.cause).* += 1;
    return why;
}

/// The pin sees the cache as cold: its life ran out since its last use.
fn pin_cold_now(native: *const Native) bool {
    const life_ms = if (native.cache_ttl_ms > 0)
        native.cache_ttl_ms
    else
        cache_watch.cache_life_ms(native.config.descriptor.wire);
    return cache_watch.pin_cold(native.clock.wall_ms(), native.cache_used_ms, life_ms);
}

/// A write now is a gap write: the cache life ran out since the cache's last use.
fn gap_cold_now(native: *const Native) bool {
    return cache_watch.gap_cold(native.clock.wall_ms(), native.cache_used_ms, native.cache_ttl_ms);
}

/// The provider's cache was used now: its life follows the request's cache length.
fn cache_touched(native: *Native, long: bool) void {
    native.cache_used_ms = native.clock.wall_ms();
    native.cache_ttl_ms = if (long)
        cache_watch.CACHE_LIFE_LONG_MS
    else
        cache_watch.cache_life_ms(native.config.descriptor.wire);
    native.cache_long = long;
    native.cache_generation = .{ native.run_stats.folds, native.run_stats.rewinds };
}

/// Anthropic's 1 h cache. A session with live subagents waits for their mail longer than the
/// 5 min cache, so its breakpoints live 1 h from the first request with a live subagent. The
/// TTL is part of the cached entry: a request that changes it reads nothing, so 1 h stays
/// until the cache is rewritten anyway (cold, a fold or a rewind). An oracle answers once.
fn cache_long_due(native: *const Native) bool {
    return long_due(.{
        .wire = native.config.descriptor.wire,
        .oracle = native.config.oracle,
        .long = native.cache_long,
        .cold = native.gap_cold_now(),
        .generation = .{ native.run_stats.folds, native.run_stats.rewinds },
        .long_generation = native.cache_generation,
    }, native.notes);
}

/// What `long_due` reads besides the live subagents.
const LongFacts = struct {
    wire: @FieldType(Descriptor, "wire"),
    oracle: bool,
    long: bool,
    cold: bool,
    generation: [2]u32,
    long_generation: [2]u32,
};

/// The live subagents are counted only for an Anthropic request of an agent that is no oracle.
fn long_due(facts: LongFacts, children: notes_module.Sources) bool {
    if (facts.wire != .anthropic or facts.oracle) return false;
    if (children.vtable.live_children(children.context) > 0) return true;
    if (!facts.long) return false;
    const same = std.mem.eql(u32, &facts.generation, &facts.long_generation);
    // Back to 5 min only at a request that rewrites the cache anyway.
    return !(facts.cold or !same);
}

fn options(native: *const Native, mode: transport.Mode) transport.Options {
    var out = native.config.transport;
    out.mode = mode;
    // The retry series and a usage limit's reset text read the agent's clock.
    if (out.clock == null) out.clock = native.clock;
    if (native.active_route) |route| {
        out.base_url = null;
        out.provider = route.provider;
    }
    return out;
}

/// The login of the next request: the active route's, else the model's.
fn login_now(native: *const Native) ?Login {
    if (native.active_route) |route| return route.login;
    return native.config.login;
}

/// A login note during a turn: a `notify` notice at its level, as the reference's `note`
/// notifies the app. A keepwarm ping runs on its round's timer: its notes go to the log.
fn login_note(native: *Native, mode: transport.Mode) Login.Note {
    return switch (mode) {
        .ping => .{ .note_fn = log_note },
        .normal, .probe => .{ .context = native, .note_fn = push_note },
    };
}

fn push_note(context: ?*anyopaque, level: Login.Level, text: []const u8) void {
    const native: *Native = @ptrCast(@alignCast(context.?));
    native.push_level_text(level, text) catch |err| {
        std.log.warn("agent: login note lost ({t}): {s}", .{ err, text });
    };
}

fn push_level_text(
    native: *Native,
    level: Login.Level,
    text: []const u8,
) error{ OutOfMemory, QueueFull }!void {
    try native.push(.{ .kind = .note, .a = try native.gpa.dupe(u8, text), .note_level = level });
    native.wake.call();
}

/// Emits a categorized operational notice only when its category toggle is enabled.
fn push_operational_notice(
    native: *Native,
    category: notice_nonce.Category,
    level: protocol.NoticeLevel,
    text: []const u8,
) error{OutOfMemory}!void {
    if (!native.notice_enabled(category)) return;
    try native.push_level_text(level, text);
}

fn log_note(_: ?*anyopaque, level: Login.Level, text: []const u8) void {
    switch (level) {
        .info => std.log.info("{s}", .{text}),
        .warning, .@"error" => std.log.warn("{s}", .{text}),
    }
}

/// One provider call with the request's login, as the reference's request loop does it
/// (`oauth_prepare`, `oauth_recover`): the login gives the credential before the send, and a
/// refusal renews it once and sends the same body again at once. A login that renewed before
/// the send gets no second renewal; after a renewal (or a failed one) the transport retries a
/// refusal. A login with no credential fails the call before a send.
fn call_with_login(
    native: *Native,
    sent: *const types.Request,
    collect: *Collect,
    mode: transport.Mode,
    abort: *transport.Abort,
) transport.Error!transport.Outcome {
    if (native.config.credential_rotator.active()) {
        return native.call_with_rotation(sent, collect, mode, abort);
    }
    return native.call_via_login(sent, collect, mode, abort);
}

fn call_via_login(
    native: *Native,
    sent: *const types.Request,
    collect: *Collect,
    mode: transport.Mode,
    abort: *transport.Abort,
) transport.Error!transport.Outcome {
    var call_options = native.options(mode);
    const login = native.login_now() orelse
        return native.call_once(sent, collect, native.config.credential, call_options, abort);
    var retained: transport.HookRequest = .{ .arena = collect.arena };
    if (call_options.provider != null) call_options.hook_request = &retained;
    const link: transport.Link = .{
        .client = &native.client,
        .detached = &native.detached,
        .lookups = &native.lookups,
    };
    const note = native.login_note(mode);
    // One buffer for the prepared secret, one for the renewed one: the renewal reads the
    // refused secret while it writes the new one.
    var buffers: [2][adapter.CREDENTIAL_BYTES_MAX]u8 = undefined;
    const prepared = login.prepare(link, native.config.credential, &buffers[0], note);
    if (prepared.failure) |text| {
        collect.failure = try collect.arena.dupe(u8, text);
        return .{ .failed = true, .end = .{ .class = .permanent } };
    }
    return native.send_with_login_renew(
        sent,
        collect,
        &call_options,
        login,
        link,
        note,
        prepared,
        &buffers[1],
        abort,
    );
}

fn send_with_login_renew(
    native: *Native,
    sent: *const types.Request,
    collect: *Collect,
    call_options: *transport.Options,
    login: Login,
    link: transport.Link,
    note: Login.Note,
    prepared: Login.Prepared,
    renew_buf: []u8,
    abort: *transport.Abort,
) transport.Error!transport.Outcome {
    var credential = prepared.credential;
    call_options.renewal = if (prepared.renewed) .spent else .ready;
    const first = try native.call_once(sent, collect, credential, call_options.*, abort);
    if (call_options.renewal == .spent) return first;
    const end = first.end orelse return first;
    if (end.class != .auth or first.first_frame_ns != 0 or native.stopped()) return first;
    if (!collect.retryable()) return first;
    if (login.renew(link, credential, renew_buf, note)) |fresh| credential = fresh;
    // A refusal comes before any frame: the next attempt starts clean.
    collect.end_attempt() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.QueueFull => collect.queue_full = true,
    };
    call_options.renewal = .spent;
    var again = try native.call_once(sent, collect, credential, call_options.*, abort);
    again.attempts += first.attempts;
    return again;
}

fn call_with_rotation(
    native: *Native,
    sent: *const types.Request,
    collect: *Collect,
    mode: transport.Mode,
    abort: *transport.Abort,
) transport.Error!transport.Outcome {
    const rotator = native.config.credential_rotator;
    const call_options = native.options(mode);
    var slot_bufs: [2][CredentialRotator.SLOT_BYTES_MAX]u8 = undefined;
    var secret_bufs: [2][adapter.CREDENTIAL_BYTES_MAX]u8 = undefined;
    var buf_idx: u1 = 0;

    const initial = rotator.acquire(
        native.config.descriptor.id,
        &slot_bufs[0],
        &secret_bufs[0],
    ) orelse {
        // Every pool slot is in its window or unusable: fall back through login prepare/renew,
        // never sending an empty or stale credential.
        if (native.login_now() == null and native.config.descriptor.auth != .none and
            native.config.credential.secret.len == 0)
        {
            collect.failure = try collect.arena.dupe(
                u8,
                "all credential pool slots are unavailable and no fallback credential is set",
            );
            return .{ .failed = true, .end = .{ .class = .quota } };
        }
        return native.call_via_login(sent, collect, mode, abort);
    };
    var current_slot: []const u8 = initial.slot_id;
    var current_cred = initial.credential;
    defer rotator.release(current_slot);

    var total_attempts: u32 = 0;
    var rotations: u32 = 0;
    while (true) : (rotations += 1) {
        const can_rotate = rotations < CredentialRotator.ROTATIONS_MAX;
        collect.suppress_retry = can_rotate;
        collect.suppress_retry_events = can_rotate;
        var outcome = try native.call_once(sent, collect, current_cred, call_options, abort);
        total_attempts += outcome.attempts;
        outcome.attempts = total_attempts;

        if (!outcome.failed or outcome.cancelled or outcome.first_frame_ns != 0 or
            native.stopped())
        {
            collect.suppress_retry = false;
            collect.suppress_retry_events = false;
            return outcome;
        }
        const end = outcome.end orelse {
            collect.suppress_retry = false;
            collect.suppress_retry_events = false;
            return outcome;
        };
        const rotatable = can_rotate and collect.retryable_base() and
            ((end.class == .transient and end.status == 429) or
                end.class == .quota or end.class == .auth);
        if (rotatable) {
            const next_idx: u1 = buf_idx ^ 1;
            const failure: CredentialRotator.Failure = .{
                .provider = native.config.descriptor.id,
                .current_slot = current_slot,
                .status = end.status,
                .body = collect.failure orelse "",
                .retry_after_ms = if (end.wait_ms > 0) @as(i64, end.wait_ms) else null,
                .reset_ms = if (end.reset_ms > 0) end.reset_ms else null,
                .class = end.class,
            };
            if (rotator.rotate(
                failure,
                &slot_bufs[next_idx],
                &secret_bufs[next_idx],
            )) |fresh| {
                rotator.release(current_slot);
                current_slot = fresh.slot_id;
                current_cred = fresh.credential;
                buf_idx = next_idx;
                collect.failure = null;
                collect.deferred_retry_end = null;
                collect.end_attempt() catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.QueueFull => collect.queue_full = true,
                };
                continue;
            }
            // The last pool slot is now exhausted: release it and retry on the shared login
            // when a usable login credential exists.
            rotator.release(current_slot);
            current_slot = "";
            if (native.login_now()) |login| {
                var login_options = native.options(mode);
                var retained: transport.HookRequest = .{ .arena = collect.arena };
                if (login_options.provider != null) login_options.hook_request = &retained;
                const link: transport.Link = .{
                    .client = &native.client,
                    .detached = &native.detached,
                    .lookups = &native.lookups,
                };
                const note = native.login_note(mode);
                var buffers: [2][adapter.CREDENTIAL_BYTES_MAX]u8 = undefined;
                const prepared = login.prepare(link, native.config.credential, &buffers[0], note);
                if (prepared.failure == null) {
                    collect.suppress_retry = false;
                    collect.suppress_retry_events = false;
                    collect.failure = null;
                    collect.deferred_retry_end = null;
                    collect.end_attempt() catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.QueueFull => collect.queue_full = true,
                    };
                    var login_out = try native.send_with_login_renew(
                        sent,
                        collect,
                        &login_options,
                        login,
                        link,
                        note,
                        prepared,
                        &buffers[1],
                        abort,
                    );
                    login_out.attempts += total_attempts;
                    return login_out;
                }
            }
        }
        collect.suppress_retry = false;
        collect.suppress_retry_events = false;
        // Preserve standard transient retries (e.g. HTTP 503) when not a credential limit.
        if (can_rotate and end.class == .transient and end.status != 429 and end.tried == 0 and
            collect.retryable_base())
        {
            collect.failure = null;
            collect.deferred_retry_end = null;
            collect.end_attempt() catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.QueueFull => collect.queue_full = true,
            };
            var retry_out = try native.call_once(
                sent,
                collect,
                current_cred,
                call_options,
                abort,
            );
            retry_out.attempts += total_attempts;
            return retry_out;
        }
        collect.flush_deferred_retry_end() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.QueueFull => collect.queue_full = true,
        };
        return outcome;
    }
}

fn call_once(
    native: *Native,
    sent: *const types.Request,
    collect: *Collect,
    credential: adapter.Credential,
    call_options: transport.Options,
    abort: *transport.Abort,
) transport.Error!transport.Outcome {
    var times: transport.RequestTimes = .{};
    defer {
        const kind: types.RequestKind = if (collect.cut != null)
            .ping
        else if (collect.lines != null) .answer else .fold;
        for (times.items[0..times.len]) |time| {
            native.log.record_request(kind, time);
            collect.last_request = time;
        }
    }
    var effective_opts = call_options;
    if (collect.lines != null and
        native.config.descriptor.wire == .responses and
        native.config.descriptor.flags.responses_websocket and
        effective_opts.responses_ws == null)
    {
        effective_opts.responses_ws = &native.ws_session;
    }
    return transport.call_measured(
        &native.client,
        &native.detached,
        &native.lookups,
        native.gpa,
        sent,
        native.config.descriptor,
        credential,
        abort,
        collect.sink(),
        effective_opts,
        &times,
    );
}

/// One model request of the turn, and its `call_stats` line.
fn request(native: *Native, reminder: ?Continuation) TurnError!Answer {
    var call: telemetry.Call = .{ .build_ns = native.clock.monotonic_ns() };
    var lines: CallLines = .{ .call = &call };
    const result = native.request_answer(&lines, reminder);
    // A cancel in a retry wait sends no other attempt: its line was the last.
    if (lines.open) native.write_call(&call);
    return result;
}

/// The `call_stats` lines of one model request. Each attempt of the transport is a request of
/// its own for the stats: its line, its count and its cache facts.
const CallLines = struct {
    call: *telemetry.Call,
    /// The request the attempts send; null: not built yet.
    sent: ?*const types.Request = null,
    /// The last message is the request-only continuation reminder.
    reminder: bool = false,
    /// Why the current attempt's cached prefix changed.
    why: cache_watch.Why = .{},
    /// The cache life ran out before the attempt.
    gap_cold: bool = false,
    /// The first attempt's call into the transport, before its body is built.
    called_ns: u64 = 0,
    /// An attempt after the first started: its line's send is its start.
    resent: bool = false,
    /// The line of the current attempt is not written yet.
    open: bool = true,
};

/// Appends the line of `call` at its end; the next line measures from here.
fn write_call(native: *Native, call: *telemetry.Call) void {
    call.end_ns = native.clock.monotonic_ns();
    call.emit_at_done = native.emit_ns.load(.monotonic);
    telemetry.append_call(
        native.io,
        native.config.run_stats,
        &native.run_stats.call,
        call,
        native.telemetry_meta(),
    );
    native.run_stats.call.done(call);
}

/// One attempt's usage: the totals, the run's request and its cost, the cache diagnostics and
/// a write after the cache life ran out.
fn account(
    native: *Native,
    call: *telemetry.Call,
    usage: ?types.Usage,
    gap_cold: bool,
) ?telemetry.Cost {
    const cost = native.count(usage);
    if (usage) |got| call.usage = .{
        .input = got.input,
        .output = got.output,
        .cache_read = got.cache_read,
        .cache_write = got.cache_write,
    };
    native.run_stats.request(call.usage, cost);
    const descriptor = native.config.descriptor;
    native.run_stats.cache.report(descriptor.id, descriptor.wire, usage orelse .{});
    if (gap_cold and call.usage.cache_write > 0) {
        native.run_stats.gap_writes += 1;
        native.run_stats.gap_write_tokens += call.usage.cache_write;
    }
    return cost;
}

fn refresh_scout(native: *Native, arena: Allocator) TurnError!void {
    const scout = native.watch_scout orelse return;
    native.config.secrets_refresh.run();
    var batch = try scout.stage(arena, native.gate, &native.stop);
    defer batch.deinit();
    for (batch.changes[0..batch.count]) |*change| {
        try native.save(false);
        const index = native.history.items().len;
        try native.history.append_text(.user, change.notice);
        if (native.log.append_fn) |append| {
            // Roll back the volatile insertion unless its single transcript row commits.
            var stored = false;
            defer if (!stored) {
                native.history.messages.items.len = index;
            };
            const messages = native.history.items();
            const at_ms = native.clock.wall_ms();
            const rows = try transcript.rows_of(arena, messages[index], null, .{
                .notice = true,
                .apart = index > 0 and messages[index - 1].role == .user,
            }, at_ms);
            assert(rows.len == 1);
            try native.message_rows.ensureUnusedCapacity(native.gpa, 1);
            const row = append(native.log.context, at_ms, rows[0], 0) orelse return;
            native.note_row(row);
            native.message_rows.appendAssumeCapacity(row);
            native.saved_messages = @intCast(index + 1);
            native.saved_blocks = 1;
            stored = true;
        }
        batch.commit(change);
        try native.push_text(.notice, change.notice);
    }
}

fn telemetry_meta(native: *const Native) telemetry.Meta {
    return .{
        .ts_ms = native.clock.wall_ms(),
        .provider = native.config.descriptor.id,
        .model = native.config.model,
        .session = native.config.stats_session_path orelse native.config.session,
        .cwd = native.config.parts.cwd,
    };
}

/// Streams text to the runner. Only a complete answer can add tool calls to the history.
fn request_answer(
    native: *Native,
    lines: *CallLines,
    reminder: ?Continuation,
) TurnError!Answer {
    const call = lines.call;
    // The request stays in its arena until the next one: a tool round may ping with it.
    assert(native.ping_thread == null);
    native.keepwarm.forget();
    _ = native.request_arena.reset(.{ .retain_with_limit = REQUEST_ARENA_RETAIN_BYTES_MAX });
    const arena = native.request_arena.allocator();
    try native.refresh_scout(arena);
    try native.tooling_recheck(arena);
    const pin = try native.prefix(arena);
    call.pre_end_ns = native.clock.monotonic_ns();
    try native.save(false);
    try native.rewrite_skills();
    try native.flush_skills();
    native.capture_row.store(native.last_row, .release);
    try native.policy_notice(arena);
    try native.access_notice(arena);
    try native.tooling_notice(arena, pin);
    try native.inline_tools_notice(arena, pin);
    var sent = try native.request_of(arena, pin, reminder);
    sent.cache_long = native.cache_long_due();
    const extra = try native.request_context(arena, &sent);
    if (extra.is_error) {
        call.set_error(extra.text);
        try native.push_text(.failure, extra.text);
        native.wake.call();
        return .ended;
    }
    if (extra.text.len > 0) {
        sent.system.tail = try std.mem.concat(
            arena,
            u8,
            &.{ sent.system.tail, "\n\n", extra.text },
        );
    }
    const estimated = fold.tokens(sent.messages);
    try native.keep_payload(arena, &sent);
    call.prepare_end_ns = native.clock.monotonic_ns();
    const why = native.observe_cache(&sent, reminder != null, .{
        .adopted = native.pin_why,
        .cold = native.pin_cold,
        .cause = native.pin_cause,
    });
    call.cache_why = why.cause.name();
    call.cache_why_bytes = why.bytes;
    call.effort = if (sent.effort) |effort| @tagName(effort) else "";
    lines.sent = &sent;
    lines.reminder = reminder != null;
    lines.why = why;
    lines.gap_cold = native.gap_cold_now();
    var collect: Collect = .{ .native = native, .arena = arena, .stream = true, .lines = lines };
    var appended_answer = false;
    errdefer collect.recover_stream(appended_answer);
    call.emit_at_send = native.emit_ns.load(.monotonic);
    lines.called_ns = native.clock.monotonic_ns();
    const outcome = native.call_with_login(&sent, &collect, .normal, &native.abort_call);
    call.emit_at_end = native.emit_ns.load(.monotonic);
    if (outcome) |result| {
        if (!lines.resent) call.send_ns = lines.called_ns + result.body_ns;
        call.first_frame_ns = result.first_frame_ns;
        call.first_block_ns = result.first_delta_ns;
        call.first_delta_ns = result.first_data_ns;
        call.total_ns = result.total_ns;
        call.status = result.status;
        call.body_bytes = result.body_bytes;
    } else |_| {}
    const answered = if (outcome) |result| !result.failed and !result.cancelled else |_| false;
    if (answered or collect.usage != null) native.cache_touched(sent.cache_long);
    if (collect.oom) return error.OutOfMemory;
    if (collect.queue_full) return error.QueueFull;
    for (collect.partial_text.items) |text| try native.history.append_text(.assistant, text);
    call.text_chars = collect.text.items.len;
    call.thinking_chars = collect.thinking_bytes;
    // A cancel in a retry wait sent no other attempt: nothing more to count.
    const cost = if (lines.open) native.account(call, collect.usage, lines.gap_cold) else null;
    if (collect.rule) |index| {
        // The cut answer has no blocks: its line counts no text.
        call.text_chars = 0;
        call.thinking_chars = 0;
        // The cut was this agent's own: the flag goes before the next request. A stop that
        // came meanwhile set `stop` before the flag, so the check below still sees it.
        native.abort_call.rearm(native.io);
        if (!native.stopped()) return native.rule_cut(&collect, index);
    }
    if (native.stopped()) {
        // The text that came stays in the history; calls without their end go.
        if (collect.text.items.len > 0) try native.history.append_text(
            .assistant,
            collect.text.items,
        );
        _ = try collect.publish_cut_stream();
        try collect.abort_streamed_tools("cancelled");
        return .ended;
    }
    var failure: ?[]const u8 = collect.failure;
    var mapped_blocks: ?[]types.Block = null;
    if (outcome) |result| {
        if (result.failed and failure == null) failure = "the provider call failed";
        if (failure == null) if (native.options(.normal).provider) |link| {
            if (try collect.answer() == .batch) {
                const blocks = try collect.blocks(arena);
                if (provider_hook.response(link, arena, blocks, sent.tools)) {
                    mapped_blocks = blocks;
                    var index: usize = 0;
                    for (blocks) |block| {
                        if (block != .tool_call) continue;
                        collect.calls[index].name = block.tool_call.name;
                        index += 1;
                    }
                } else |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => |refused| failure = try arena.print(
                        "the provider response hook refused: {t}",
                        .{provider_hook.refusal(refused)},
                    ),
                }
            }
        };
    } else |err| {
        failure = try arena.print("the provider call failed: {t}", .{err});
    }
    if (failure) |text| {
        call.set_error(text);
        if (collect.text.items.len > 0) try native.history.append_text(
            .assistant,
            collect.text.items,
        );
        const had_effects = try collect.publish_cut_stream();
        if (outcome) |result| {
            if (result.end) |end| if (!had_effects and end.exhausted and native.fallback_route() != null) {
                switch (end.class) {
                    .transient => {
                        try collect.abort_streamed_tools("cancelled");
                        return .{ .fallback = .transient };
                    },
                    .auth => {
                        try collect.abort_streamed_tools("cancelled");
                        return .{ .fallback = .auth };
                    },
                    .quota, .permanent => {},
                }
            };
        } else |_| {}
        try native.push(.{
            .kind = .failure,
            .a = try native.gpa.dupe(u8, text),
            .provider_end = if (outcome) |result| result.end else |_| null,
        });
        native.wake.call();
        return .ended;
    }
    const answer = try collect.answer();
    if (collect.early) {
        if (answer != .batch or answer.batch == 0) {
            const had_effects = try collect.publish_cut_stream();
            if (had_effects) {
                try collect.abort_streamed_tools("cancelled");
                return .ended;
            }
        }
    }
    const before_answer = native.history.items().len;
    switch (answer) {
        .ended => {
            try collect.abort_streamed_tools("cancelled");
            return .ended;
        },
        .fallback, .rule_cut => unreachable,
        .continuation => |next| {
            try collect.abort_streamed_tools("cancelled");
            if (next.progress) try native.history.append_text(.assistant, collect.text.items);
            if (next.reason == .empty and !collect.started) {
                try native.push(.{ .kind = .message_start });
                collect.started = true;
            }
        },
        .batch => {
            // The hook preserves call order and IDs. Only the mapped name and the final
            // argument bytes can differ from the first call that opened the stream.
            if (collect.early) {
                const first = collect.calls[0];
                if (!std.mem.eql(u8, first.name, CODEMODE_NAME) or collect.mismatch or
                    !std.mem.eql(u8, first.streamed_args, collect.pushed.items))
                {
                    _ = collect.cut_stream();
                }
            }
            const blocks = mapped_blocks orelse try collect.blocks(arena);
            const producer = types.Producer.from_parts(native.config.descriptor.id, sent.model);
            try native.history.append(.{
                .role = .assistant,
                .blocks = blocks,
                .producer = producer,
            });
            appended_answer = true;
            native.opens_tool_message = collect.call_count > 0 and !collect.started;
            if (collect.call_count == 0 and !collect.started) {
                try native.push(.{ .kind = .message_start });
                collect.started = true;
            }
            if (collect.early) {
                // The answer ends after its streamed run, not before its tool batch.
                const args = collect.calls[0].streamed_args;
                var streamed = collect.stream_call(args);
                streamed.show = .{ .context = native, .show_fn = show_streamed };
                // Once the call shows, its nested calls show as they run.
                var script_calls: ScriptCalls = .{ .native = native, .parent = streamed.id };
                streamed.observer = script_calls.observer();
                native.stream_shown = false;
                const settle_start_ns = native.clock.monotonic_ns();
                _ = native.tools.settle_stream(arena, streamed, &native.stop, true);
                call.script_ns += native.clock.monotonic_ns() -| settle_start_ns;
            }
        },
    }
    // Store the measured ratio with this answer so a restart uses the same fold threshold.
    if (collect.usage) |usage| {
        const input = usage.input + usage.cache_read + usage.cache_write;
        native.context_ratio = fold.measure_ratio(input, estimated, native.context_ratio);
    }
    // Save while the model and usage still belong to this answer, before tools or a switch.
    const answer_at = native.clock.wall_ms();
    if (native.history.items().len > before_answer) try native.save_rows(.{
        .at_ms = answer_at,
        .answer = .{
            .model = try arena.print("{s}/{s}", .{ native.config.descriptor.id, sent.model }),
            .usage = collect.usage orelse .{},
            .cost = cost orelse .unknown,
            .stop = collect.stop,
            .cache_why = lines.why,
            .request_time = collect.last_request,
        },
    });
    if (collect.started) {
        try native.push_text(.message_end, collect.text.items);
        // The runner delivers queued steers after it publishes the completed message.
        if (collect.call_count == 0 and !native.stopped()) {
            native.boundary_event.waitTimeout(native.io, .{
                .duration = .{ .raw = .fromMilliseconds(BOUNDARY_WAIT_MS_MAX), .clock = .awake },
            }) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => return .ended,
            };
        }
    }
    if (collect.usage) |usage| {
        const input = usage.input + usage.cache_read + usage.cache_write;
        native.context_tokens = input + usage.output;
        if (answered) {
            // The history's message list may move when it grows; its messages do not.
            native.kept_request = sent;
            native.kept_request.messages = try arena.dupe(types.Message, sent.messages);
            native.keepwarm.remember(
                native.clock.wall_ms(),
                native.cache_used_ms,
                usage,
                sent.cache_long,
            );
        }
    }
    native.stream_ready = collect.early;
    native.stream_answer_ms = if (collect.early) answer_at else null;
    collect.early = false;
    return answer;
}

/// A stream rule cut the answer: what streamed goes, the rule is fired for this run, and its
/// body goes into the context as a reminder for the request that comes again. The client
/// sees the cut answer as an empty message, also when no text came.
fn rule_cut(native: *Native, collect: *Collect, index: u8) TurnError!Answer {
    assert(!collect.early);
    try collect.abort_streamed_tools("cancelled");
    if (!collect.started) try native.push(.{ .kind = .message_start });
    try native.push_text(.message_end, "");
    native.rules.fire(index);
    native.run_stats.rules += 1;
    const rule = &native.rules.rules.items[index];
    try native.append_reminder(try rules_module.reminder(collect.arena, rule));
    try native.push_level_text(.warning, try rules_module.note(collect.arena, rule));
    return .rule_cut;
}

/// The text of the summary message that a fold left first in the history, else empty.
fn fold_note(native: *const Native) []const u8 {
    const messages = native.history.items();
    if (!native.history.has_fold or messages.len == 0) return "";
    const blocks = messages[0].blocks;
    return if (blocks.len == 1 and blocks[0] == .text) blocks[0].text else "";
}

/// Keeps the breakdown of `sent` for `x-ymir/payload`.
fn keep_payload(native: *Native, arena: Allocator, sent: *const types.Request) error{
    OutOfMemory,
}!void {
    const ratio = native.context_ratio;
    // Outside the lock: the skill session has its own.
    const removals: []const payload_module.Removal = if (native.config.skills) |session|
        try session.removals(arena)
    else
        &.{};
    const list = try payload_module.segments(arena, sent, ratio, .{
        .fold = native.fold_note(),
        .removals = removals,
    });
    native.lock();
    defer native.unlock();
    _ = native.payload_arena.reset(.retain_capacity);
    const owned = native.payload_arena.allocator();
    const copy = try owned.alloc(payload_module.Segment, list.len);
    for (list, copy) |segment, *out| {
        out.* = segment;
        out.name = try owned.dupe(u8, segment.name);
    }
    native.payload = .{
        .known = true,
        .why = if (native.pin_why) |why| @tagName(why) else "keep",
        .pinned = native.pin_why == null,
        .ratio = ratio,
        .estimate = payload_module.estimate(list),
        .usage = native.payload.usage,
        .segments = copy,
    };
}

const UsageKind = enum {
    conversation,
    summary,
};

/// Adds the call's tokens and cost to the totals; returns where the cost came from.
fn count(native: *Native, usage: ?types.Usage) ?telemetry.Cost {
    return native.count_usage(usage, .conversation);
}

fn record_usage(
    native: *Native,
    got: types.Usage,
    kind: usage_ledger.RecordKind,
    ts_ms: i64,
) void {
    if (native.config.usage_recorder.record_fn == null) return;
    const turn_seq = native.usage_turn_seq.load(.monotonic);
    const call_seq = native.usage_call_seq.fetchAdd(1, .monotonic) + 1;
    var dedupe_buf: [384]u8 = undefined;
    const id_max: usize = wire_ids.SESSION_ID_BYTES_MAX;
    const session_part = native.config.session[0..@min(native.config.session.len, id_max)];
    const run_part = native.config.usage_run_id[0..@min(native.config.usage_run_id.len, id_max)];
    const dedupe_key: ?[]const u8 = std.fmt.bufPrint(
        &dedupe_buf,
        "{s}:{s}:{x:0>16}:{d}:{d}:{s}",
        .{
            session_part,
            run_part,
            native.usage_nonce,
            turn_seq,
            call_seq,
            @tagName(kind),
        },
    ) catch null;
    native.config.usage_recorder.record(.{
        .ts_ms = ts_ms,
        .provider = native.config.descriptor.id,
        .model = native.config.model,
        .kind = kind,
        .tokens = .{
            .input = got.input,
            .output = got.output,
            .cache_read = got.cache_read,
            .cache_write = got.cache_write,
            .cache_write_1h = @min(got.cache_write_1h, got.cache_write),
        },
        .reported_cost_usd = got.cost,
        .dedupe_key = dedupe_key,
    });
}

fn count_usage(native: *Native, usage: ?types.Usage, kind: UsageKind) ?telemetry.Cost {
    const got = usage orelse return null;
    // Outside the lock: the pricer and ledger recorder access ymir.db. The request keeps its
    // model until it ends. A summary is not priced for turn stats: it counts tokens and reported
    // cost only, while the ledger records all call kinds for unified spend analysis.
    const ledger_kind: usage_ledger.RecordKind = switch (kind) {
        .conversation => .conversation,
        .summary => .summary,
    };
    native.record_usage(got, ledger_kind, native.clock.wall_ms());
    const estimate: ?f64 = if (kind == .conversation)
        native.config.pricer.cost(native.config.descriptor.id, native.config.model, .{
            .input = got.input,
            .output = got.output,
            .cache_read = got.cache_read,
            .cache_write = got.cache_write,
            .cache_write_1h = got.cache_write_1h,
        })
    else
        null;
    native.lock();
    defer native.unlock();
    const t = &native.totals;
    if (kind == .conversation) {
        // A call that reports no tokens keeps the usage of the last one that did.
        if (got.input + got.output + got.cache_read + got.cache_write > 0) {
            native.payload.usage = got;
        }
        t.context_tokens = @intCast(got.input + got.cache_read + got.cache_write + got.output);
    }
    t.input += @intCast(got.input);
    t.output += @intCast(got.output);
    t.cache_read += @intCast(got.cache_read);
    t.cache_write += @intCast(got.cache_write);
    // The cost accounting counts answers only (src/agent_core/context.odin:541-545).
    if (kind == .summary) {
        if (got.cost) |cost| t.cost += cost;
        return null;
    }
    if (estimate) |est| {
        t.cost_estimate += est;
        t.cost_estimates += 1;
    }
    if (got.cost) |cost| {
        t.cost += cost;
        t.reported += 1;
        return .{ .reported = cost };
    } else if (estimate) |cost| {
        // The cost is the provider's only; an estimate goes to the accounting
        // (src/llm/cost.odin:33, src/agent_core/agent_core.odin:1863).
        t.estimated += cost;
        t.estimates += 1;
        return .{ .estimated = cost };
    } else {
        t.unknown += 1;
        return .unknown;
    }
}

/// Clears the measured context size after a fold or a rewind dropped messages.
fn clear_context_tokens(native: *Native) void {
    native.context_tokens = 0;
    native.lock();
    defer native.unlock();
    native.totals.context_tokens = null;
}

// Keeper triage (W1)

fn triage_if_due(native: *Native) Allocator.Error!void {
    const target = native.notes.vtable.keeper_backlog(native.notes.context) orelse return;
    const untriaged = backlog.untriaged_said_count_for_session(
        target.db,
        target.project,
        target.session,
    ) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                std.log.warn("keeper: untriaged count failed: {t}", .{err});
                return;
            },
        };
    if (untriaged < keeper.TRIAGE_THRESHOLD) return;
    var memory: std.heap.ArenaAllocator = .init(native.gpa);
    defer memory.deinit();
    _ = try native.run_keeper(memory.allocator(), .threshold);
}

fn run_keeper(
    native: *Native,
    arena: Allocator,
    trigger: keeper.Trigger,
) Allocator.Error!keeper.Outcome {
    if (native.abort.load(.acquire)) return .nothing_to_do;
    const target = native.notes.vtable.keeper_backlog(native.notes.context) orelse
        return .nothing_to_do;
    const rows = backlog.untriaged_said_for_session(
        target.db,
        arena,
        target.project,
        target.session,
        keeper.BATCH_MAX,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            std.log.warn("keeper: reading untriaged said rows failed: {t}", .{err});
            native.last_keeper_outcome = .store_error;
            return .store_error;
        },
    };
    if (rows.len == 0) return .nothing_to_do;
    const max_id = rows[rows.len - 1].id;
    if (trigger == .threshold) {
        if (rows.len < keeper.TRIAGE_THRESHOLD) return .nothing_to_do;
        if (max_id == native.keeper_failed_max_id) return .nothing_to_do;
    }

    const ask = try keeper.request_text(arena, rows);
    const one = [_]types.Message{.{ .role = .user, .blocks = &.{.{ .text = ask }} }};
    const sent: types.Request = .{
        .model = native.config.model,
        .system = .{ .head = prompt_texts.get(.system, .keeper) },
        .messages = &one,
        .thinking = .off,
        .max_output = keeper.MAX_OUTPUT_TOKENS,
    };
    var collect: Collect = .{ .native = native, .arena = arena, .stream = false };
    const outcome = native.call_with_login(&sent, &collect, .normal, &native.abort_call);
    if (collect.oom) return error.OutOfMemory;
    _ = native.count_usage(collect.usage, .summary);
    if (collect.usage) |usage| {
        native.run_stats.summary_input += usage.input + usage.cache_read + usage.cache_write;
        native.run_stats.summary_output += usage.output;
    }

    const ok = if (outcome) |result| blk: {
        if (result.cancelled) {
            if (native.stopped()) return .nothing_to_do;
            break :blk false;
        }
        break :blk !result.failed;
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => {
            if (native.stopped()) return .nothing_to_do;
            std.log.warn("keeper: triage call canceled", .{});
            native.keeper_failed_max_id = max_id;
            native.last_keeper_outcome = .provider_error;
            return .provider_error;
        },
        else => {
            std.log.warn("keeper: triage call error: {t}", .{err});
            native.keeper_failed_max_id = max_id;
            native.last_keeper_outcome = .provider_error;
            return .provider_error;
        },
    };

    if (!ok or collect.failure != null) {
        const fail_kind: keeper.Outcome = if (keeper.is_timeout_failure(collect.failure))
            .timeout
        else
            .provider_error;
        std.log.warn(
            "keeper: triage failed ({t}): {s}",
            .{ fail_kind, collect.failure orelse "provider failed" },
        );
        native.keeper_failed_max_id = max_id;
        native.last_keeper_outcome = fail_kind;
        return fail_kind;
    }

    const response = std.mem.trim(u8, collect.text.items, " \t\r\n\x0b\x0c");
    const parsed = try keeper.parse_and_validate(arena, response, rows);
    const entries = switch (parsed) {
        .ok => |items| items,
        .failed => |fail_kind| {
            std.log.warn("keeper: triage reply rejected ({t})", .{fail_kind});
            native.keeper_failed_max_id = max_id;
            native.last_keeper_outcome = fail_kind;
            return fail_kind;
        },
    };

    const marked = backlog.apply_triage(
        target.db,
        target.project,
        rows,
        entries,
        native.clock.wall_ms(),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            std.log.warn("keeper: applying triage failed: {t}", .{err});
            native.keeper_failed_max_id = max_id;
            native.last_keeper_outcome = .store_error;
            return .store_error;
        },
    };
    // When coverage skips any input row, keep max_id so threshold triage does not
    // re-call the keeper on the same batch every turn until a new said row arrives.
    native.keeper_failed_max_id = if (marked < rows.len) max_id else 0;
    native.last_keeper_outcome = .ok;
    return .ok;
}

// Folds

fn fold_if_due(native: *Native) TurnError!void {
    const forced = native.compact_requested.swap(false, .acq_rel);
    const reason: FoldRequest = if (forced) .forced else .threshold;
    var deferred_instructions: []u8 = &.{};
    if (forced) {
        native.lock();
        deferred_instructions = native.compact_instructions;
        native.compact_instructions = &.{};
        native.unlock();
    }
    defer if (deferred_instructions.len > 0) native.gpa.free(deferred_instructions);
    var memory: std.heap.ArenaAllocator = .init(native.gpa);
    defer memory.deinit();
    var failure: ?[]const u8 = null;
    const result = try native.fold_run(memory.allocator(), reason, deferred_instructions, &failure);
    if (failure) |text| {
        try native.push_text(.failure, text);
        return error.FoldFailed;
    }
    const changed = result orelse return;
    var item = try Item.copy(native.gpa, .compaction, &.{changed.summary});
    errdefer item.free(native.gpa);
    item.audit = changed.tokens_before;
    item.tokens_after = changed.tokens_after;
    item.reduction_kind = changed.reduction_kind;
    try native.push(item);
}

const FoldRequest = enum { threshold, forced };

/// The newest history message carries a tool result the model has not answered yet.
fn newest_is_tool_result(messages: []const types.Message) bool {
    if (messages.len == 0) return false;
    const newest = messages[messages.len - 1];
    for (newest.blocks) |block| switch (block) {
        .tool_result => return true,
        else => {},
    };
    return false;
}

const FoldCut = struct {
    keep: usize,
    keep_row: i64,
    span: []const types.Message,
    kept: []const types.Message,
    bare: usize,
    cache_row: ?i64,
};

fn fold_cut(
    native: *const Native,
    arena: Allocator,
    start: usize,
    budget: u64,
    forced: bool,
) Allocator.Error!?FoldCut {
    const messages = native.history.items()[start..];
    const saved = native.message_rows.items;
    const rows = saved[@min(start, saved.len)..];
    const view = if (native.config.skills) |skills| try skills.fold_view(
        arena,
        messages,
        rows,
        native.skill_fold_floor,
    ) else @as(@import("../runner/skill_session.zig").FoldView, .{ .messages = messages });
    const index = fold.keep_from(view.messages, 0, budget, forced);
    if (index == 0) return null;
    const adaptive = anthropic_wire.adaptive(native.config.model);
    const strip = fold.strip_end(view.messages, adaptive);
    const keep = if (view.positions.len > 0) view.positions[index].before else index;
    const keep_row = if (view.positions.len > 0) view.positions[index].row else if (index < rows.len) rows[index] else transcript.KEEP_NONE;
    const stripped = if (strip == view.messages.len) messages.len else if (view.positions.len > 0) view.positions[strip].before else strip;
    const bare = @max(start + stripped, native.fold_bare);
    const cache_row = if (bare > start + stripped or view.positions.len == 0)
        if (bare > 0 and bare <= saved.len) saved[bare - 1] else transcript.KEEP_NONE
    else if (strip > 0)
        view.positions[strip - 1].row
    else
        0;
    return .{
        .keep = start + keep,
        .keep_row = keep_row,
        .span = view.messages[0..index],
        .kept = view.messages[index..],
        .bare = bare,
        .cache_row = if (cache_row < transcript.KEEP_NONE) cache_row else null,
    };
}

/// One summary call over the old span, then the history is the note and the kept steps.
fn fold_run(
    native: *Native,
    arena: Allocator,
    reason: FoldRequest,
    instructions: []const u8,
    failure: *?[]const u8,
) Allocator.Error!?seam.Compaction {
    const at = native.fold_at.load(.acquire);
    const window = native.config.window;
    const threshold = fold.trigger(window, at);
    if (reason == .threshold and threshold == 0) return null;
    const messages = native.history.items();
    const ratio = native.context_ratio;
    const current = try native.context_view(arena, false);
    const tokens_before = fold.scale_tokens(fold.tokens(current), ratio);
    switch (reason) {
        .forced => native.deferred_fold_due = false,
        .threshold => switch (fold.decide_threshold(
            native.config.fold_policy,
            window,
            threshold,
            @intCast(@max(tokens_before, 0)),
            0,
            newest_is_tool_result(messages),
            native.deferred_fold_due,
        )) {
            .below_threshold => return null,
            .defer_deliver_first => {
                native.deferred_fold_due = true;
                return null;
            },
            .fold_now => native.deferred_fold_due = false,
        },
    }
    // Save before selecting the cut: the first kept row can be a separate skill event.
    try native.save(false);
    try native.flush_skills();
    const from_index: usize = @intFromBool(native.history.has_fold);
    const rows = native.message_rows.items;
    const budget = fold.keep_budget(window, at, native.fold_keep.load(.acquire), ratio);
    const cut = try native.fold_cut(arena, from_index, budget, reason == .forced) orelse return null;
    const keep = cut.keep;
    const span = cut.span;
    var previous: []const u8 = "";
    if (native.history.has_fold) {
        const blocks = messages[0].blocks;
        if (blocks.len > 0 and blocks[0] == .text) previous = blocks[0].text;
    }
    const span_rows = if (keep <= rows.len) rows[from_index..keep] else &.{};
    const before = try native.fold_hook(arena, .before_fold, "");
    if (before.is_error) {
        failure.* = before.text;
        return null;
    }
    _ = try native.run_keeper(arena, .before_fold);
    const clean_previous = try fold.skill_lines_cut(arena, previous);
    const scout = if (native.fold_scout_store) |store| try fold_scout.recovery(arena, store, .{
        .session = native.config.session,
        .root = store.root,
        .now_ms = std.Io.Timestamp.now(native.io, .awake).toMilliseconds(),
        .run = span,
        .kept = cut.kept,
        .previous = clean_previous,
    }) else "";
    const no_scout = try fold_scout.cut(arena, clean_previous);
    const previous_files = try fold_regions.regions_cut(arena, no_scout);
    const no_outline = (try fold_outline.outline_cut(arena, previous_files)).rest;
    const no_runtime = try fold.runtime_state_cut(arena, no_outline);
    const prior = try fold.codemode_cut(arena, no_runtime);
    var built_in_trees: TreeFinder = .{ .io = native.io };
    defer built_in_trees.deinit();
    const trees = native.fold_trees orelse &built_in_trees;
    const cwd = native.config.parts.cwd;
    native.config.secrets_refresh.run();
    const access: ?fold_file.Access = if (native.fold_policy) |gate|
        .{ .gate = gate, .secrets = native.config.secrets }
    else
        null;
    const regions = if (access) |files| fold_regions.regions_with(
        trees,
        arena,
        cwd,
        span,
        files,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => {
            native.io.recancel();
            return null;
        },
    } else "";
    const outline = if (access) |files| fold_outline.outline_with(
        trees,
        arena,
        cwd,
        span,
        previous_files,
        files,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => {
            native.io.recancel();
            return null;
        },
    } else "";
    const digest = try fold.codemode_digest(arena, span, prior.prev);
    // Try provider-native server-side compaction first when supported (Anthropic signed
    // compaction preserves kept thinking blocks across the fold boundary; Responses uses
    // standalone `/responses/compact`). Falls back seamlessly to client-side summarization.
    if (try native.try_server_compaction(
        arena,
        span,
        keep,
        cut,
        from_index,
        span_rows,
        instructions,
        tokens_before,
        ratio,
        messages,
    )) |server_comp| return server_comp;
    const ask = try fold.request_text(arena, span, prior.rest, before.text, instructions);
    const one = [_]types.Message{.{ .role = .user, .blocks = &.{.{ .text = ask }} }};
    const sent: types.Request = .{
        .model = native.config.model,
        .system = .{ .head = prompt_texts.get(.system, .summary_system) },
        .messages = &one,
        .thinking = .off,
    };
    var collect: Collect = .{ .native = native, .arena = arena, .stream = false };
    // After the user's stop the summary request is not sent: the rule summary follows.
    const ok = if (native.abort.load(.acquire)) false else sent_call: {
        const outcome = native.call_with_login(&sent, &collect, .normal, &native.abort_call);
        if (collect.oom) return error.OutOfMemory;
        _ = native.count_usage(collect.usage, .summary);
        if (collect.usage) |usage| {
            native.run_stats.summary_input += usage.input + usage.cache_read + usage.cache_write;
            native.run_stats.summary_output += usage.output;
        }
        if (native.stopped()) return null;
        break :sent_call if (outcome) |result| status: {
            if (result.cancelled) return null;
            break :status !result.failed;
        } else |err| switch (err) {
            error.Canceled => return null,
            error.OutOfMemory => return error.OutOfMemory,
            else => false,
        };
    };
    const response = std.mem.trim(u8, collect.text.items, " \t\r\n\x0b\x0c");
    const body = if (ok and collect.failure == null and response.len != 0) response else fallback: {
        const rules = try fold.rule_summary(arena, span);
        if (prior.rest.len == 0) break :fallback rules;
        break :fallback try std.mem.concat(arena, u8, &.{ prior.rest, "\n\n", rules });
    };
    const no_regions = try fold_regions.regions_cut(arena, try fold.skill_lines_cut(arena, body));
    const no_recovery = try fold_scout.cut(arena, no_regions);
    const kept = (try fold_outline.outline_cut(arena, no_recovery)).rest;
    const no_access = try fold.runtime_state_cut(arena, try fold.access_cut(arena, kept));
    const no_ledger = try fold.plan_cut(
        arena,
        try fold.ledger_cut(arena, (try fold.codemode_cut(arena, no_access)).rest),
    );
    const sources = native.notes;
    const focus_anchor = sources.vtable.fold_anchor(sources.context);
    const anchor = if (focus_anchor.len > 0)
        focus_anchor
    else
        try fold.session_goal_from_messages(arena, messages);
    const access_raw = try native.access_current(arena);
    const access_block = std.mem.trim(u8, access_raw, "\r\n");
    const plan_block = try sources.vtable.fold_plan(sources.context, arena);
    const ledger = try sources.vtable.fold_ledger(sources.context, arena);
    const runtime_state = try sources.vtable.fold_runtime_state(sources.context, arena);
    const anchored = try fold.note_text(arena, .{
        .body = no_ledger,
        .anchor = anchor,
        .access = access_block,
        .plan = plan_block,
        .ledger = ledger,
        .runtime_state = runtime_state,
        .scout = scout,
        .outline = (try secret_mask.replace(arena, outline, native.config.secrets)).text,
        .digest = digest,
        .regions = (try secret_mask.replace(arena, regions, native.config.secrets)).text,
        .before = before.text,
    });
    const after = try native.fold_hook(arena, .after_fold, anchored);
    if (after.is_error) {
        failure.* = after.text;
        return null;
    }
    const note = if (after.text.len == 0) anchored else try std.mem.concat(arena, u8, &.{ anchored, "\n\n", after.text });
    native.fold_id = try fold.span_id(arena, span);
    const retained = try fold.retain_skills(
        arena,
        native.history.fold_skills,
        messages[from_index..keep],
        span_rows,
    );
    try native.history.fold(note, keep, retained);
    native.ws_session.reset_chain();
    // Message 0 now carries `access_raw` (or 0 bytes when off); keep `access_known` in sync so
    // the post-fold turn stays cached and does not emit a duplicate turn delta.
    native.access_known.clearRetainingCapacity();
    try native.access_known.appendSlice(native.gpa, access_raw);
    native.skill_fold_floor = cut.keep_row;
    native.fold_bare = @intCast(1 + (cut.bare -| keep));
    native.fold_cache_row = cut.cache_row;
    native.tools.folded();
    if (native.watch_scout) |receiver| if (receiver.watches) |w| w.folded();
    native.rewind.folded();
    sources.vtable.folded(sources.context);
    try native.save_fold(keep, cut.keep_row);
    native.folds += 1;
    native.run_stats.folds += 1;
    native.rewrite = .fold;
    native.fold_bytes = note.len;
    native.clear_context_tokens();
    native.fold_noticed = false;
    const tokens_after = fold.scale_tokens(
        fold.tokens(try native.context_view(arena, false)),
        ratio,
    );
    native.run_stats.ctx_freed += @intCast(@max(tokens_before - tokens_after, 0));
    return .{
        .summary = note,
        .tokens_before = tokens_before,
        .tokens_after = tokens_after,
        .reduction_kind = .history_summary,
    };
}

fn try_server_compaction(
    native: *Native,
    arena: Allocator,
    span: []const types.Message,
    keep: usize,
    cut: FoldCut,
    from_index: usize,
    span_rows: []const i64,
    instructions: []const u8,
    tokens_before: i64,
    ratio: f64,
    messages: []const types.Message,
) Allocator.Error!?seam.Compaction {
    if (native.abort.load(.acquire) or span.len == 0) return null;
    const desc = native.config.descriptor;
    const refused = native.lookups.refused(native.io, desc.id, native.config.model);
    if (refused.contains(.compaction)) return null;

    var comp_blocks: []const types.Block = &.{};
    var summary_text: []const u8 = "";
    var preserve_kept_thinking = false;

    if (desc.wire == .anthropic and anthropic_wire.supports_compaction(native.config.model)) {
        const paired = try fold.pair_calls(arena, span);
        const sent: types.Request = .{
            .model = native.config.model,
            .messages = paired,
            .max_output = 4_096,
            .compaction = .{ .instructions = instructions },
        };
        var collect: Collect = .{ .native = native, .arena = arena, .stream = false };
        const outcome = native.call_with_login(&sent, &collect, .normal, &native.abort_call);
        if (collect.oom) return error.OutOfMemory;
        _ = native.count_usage(collect.usage, .summary);
        if (native.stopped()) return null;
        const ok = if (outcome) |result|
            !result.cancelled and !result.failed
        else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => false,
        };
        if (!ok or collect.failure != null) return null;
        try collect.end_compaction();
        if (collect.compactions.items.len == 0) return null;
        comp_blocks = collect.compactions.items;
        summary_text = comp_blocks[0].compaction.content;
        preserve_kept_thinking = true;
    } else return null;

    native.fold_id = try fold.span_id(arena, span);
    const retained = try fold.retain_skills(
        arena,
        native.history.fold_skills,
        messages[from_index..keep],
        span_rows,
    );
    const producer = types.Producer.from_parts(desc.id, native.config.model);
    try native.history.fold_compaction(comp_blocks, producer, keep, retained);
    native.skill_fold_floor = cut.keep_row;
    // Signed Anthropic compaction keeps thinking blocks valid in kept recent turns.
    native.fold_bare = if (preserve_kept_thinking) 0 else @intCast(1 + (cut.bare -| keep));
    native.fold_cache_row = cut.cache_row;
    native.tools.folded();
    if (native.watch_scout) |receiver| if (receiver.watches) |w| w.folded();
    native.rewind.folded();
    native.notes.vtable.folded(native.notes.context);
    try native.save_fold(keep, cut.keep_row);
    native.folds += 1;
    native.run_stats.folds += 1;
    native.rewrite = .fold;
    native.fold_bytes = summary_text.len;
    native.clear_context_tokens();
    native.fold_noticed = false;
    native.ws_session.reset_chain();
    const tokens_after = fold.scale_tokens(
        fold.tokens(try native.context_view(arena, false)),
        ratio,
    );
    native.run_stats.ctx_freed += @intCast(@max(tokens_before - tokens_after, 0));
    return .{
        .summary = summary_text,
        .tokens_before = tokens_before,
        .tokens_after = tokens_after,
        .reduction_kind = .history_summary,
    };
}

fn fold_hook(
    native: *Native,
    arena: Allocator,
    phase: PluginHost.FoldPhase,
    note: []const u8,
) Allocator.Error!@import("../plugin/invoke.zig").Outcome {
    const empty: @import("../plugin/invoke.zig").Outcome = .{ .is_error = false, .text = "" };
    const host = native.fold_plugins orelse return empty;
    if (!host.has_fold_hook(phase)) return empty;
    const messages = native.history.items();
    const text = try fold.hook_text(arena, messages);
    var start = text.len -| PluginHost.CONTEXT_BYTES_MAX;
    while (start < text.len and text[start] & 0xc0 == 0x80) start += 1;
    const input = try std.json.Stringify.valueAlloc(arena, .{
        .hook = @tagName(phase),
        .model = try arena.print("{s}/{s}", .{ native.config.descriptor.id, native.config.model }),
        .message_count = messages.len,
        .fold_count = native.folds,
        .note = note,
        .conversation = text[start..],
    }, .{});
    return host.fold_context(arena, phase, input);
}

fn request_context(
    native: *Native,
    arena: Allocator,
    sent: *const types.Request,
) Allocator.Error!@import("../plugin/invoke.zig").Outcome {
    const empty: @import("../plugin/invoke.zig").Outcome = .{ .is_error = false, .text = "" };
    const host = native.fold_plugins orelse return empty;
    if (!host.has_context_hook(.before_request)) return empty;
    var out: Writer.Allocating = .init(arena);
    native.write_request_context(arena, &out.writer, sent) catch return error.OutOfMemory;
    return host.invoke_context(arena, .before_request, out.written());
}

fn write_request_context(
    native: *Native,
    arena: Allocator,
    w: *Writer,
    sent: *const types.Request,
) (Allocator.Error || Writer.Error)!void {
    const model = try arena.print("{s}/{s}", .{ native.config.descriptor.id, native.config.model });
    try w.writeAll("{\"hook\":\"before_request\",\"model\":");
    try codec.write_string(w, model);
    try w.writeAll(",\"system\":\"");
    try codec.write_string_inner(w, sent.system.head);
    try codec.write_string_inner(w, sent.system.tail);
    try w.writeAll("\",\"messages\":[");
    var first = true;
    for (sent.messages, 0..) |message, index| {
        const before = calls_before(sent.messages, index);
        const rows = try transcript.rows_of(arena, message, before, .{}, 0);
        for (rows) |row| {
            if (!first) try w.writeByte(',');
            first = false;
            try w.writeAll(row);
        }
    }
    try w.print(
        "],\"message_count\":{d},\"fold_count\":{d}}}",
        .{ sent.messages.len, native.folds },
    );
}

// Tool batches

fn call_route(native: *const Native, name: []const u8) []const u8 {
    if (native.pin) |*pin| for (pin.tools) |tool| {
        if (tool.route_name.len > 0 and std.mem.eql(u8, tool.name, name)) return tool.route_name;
    };
    return name;
}

const BatchLane = enum {
    read,
    scout,
    write,
    bash,

    fn dependency_lane(lane: BatchLane) tools_module.Lane {
        return switch (lane) {
            .read, .scout => .read,
            .write => .write,
            .bash => .bash,
        };
    }
};

fn batch_lane(native: *const Native, name: []const u8) BatchLane {
    if (catalog.kind_of(name)) |kind| return switch (native.tools.lane(kind)) {
        .read => .read,
        .write => .write,
        .bash => .bash,
    };
    // scout: the internal scout tool (scout/tool.zig); check: model_tools.Extra.
    const Lane = enum { scout, check };
    return switch (std.meta.stringToEnum(Lane, name) orelse return .bash) {
        .scout => .scout,
        .check => .bash,
    };
}

const Slot = struct {
    call: tools_module.Call,
    route_name: ?[]const u8 = null,
    lane: BatchLane = .read,
    result: tools_module.Result = .{ .text = History.NOT_STARTED, .is_error = true },
    allowed: bool = false,
    /// The gate refused the call: for the guide it ran nothing.
    refused: bool = false,
    /// The policy check refused the call (a deny, or an ask the user did not allow).
    policy_refused: bool = false,
    /// A subagent's ask that the gate posted; the batch waits for its answer after every
    /// call met the gate. Null: none.
    pending: ?*anyopaque = null,
    /// What the answer's assembly decided about the call's arguments; "" when nothing.
    args_note: []const u8 = "",
    /// Why the call's arguments were not JSON: the call does not run; "" when they were.
    args_error: []const u8 = "",
    /// The first call of its answer. Once admitted, its arguments go whole to the tool's
    /// stream, so a codemode call runs and reports as a streamed run, as when it starts while
    /// the answer streams; the later calls of the answer run whole.
    first: bool = false,
    /// The image parts of a read or codemode `img{}` call, for a model that takes images.
    images: []const types.Image = &.{},
    arena: std.heap.ArenaAllocator,
};

const BATCH_PARTS_MAX: usize = 1 + 6;

const BatchResults = struct {
    memory: std.heap.ArenaAllocator,
    blocks: []types.Block,
    parts: [][BATCH_PARTS_MAX]types.ResultPart,

    fn init(gpa: Allocator, call_count: usize) Allocator.Error!BatchResults {
        assert(call_count <= CALLS_MAX);
        var memory: std.heap.ArenaAllocator = .init(gpa);
        errdefer memory.deinit();
        const arena = memory.allocator();
        const blocks = try arena.alloc(types.Block, call_count);
        const parts = try arena.alloc([BATCH_PARTS_MAX]types.ResultPart, call_count);
        return .{ .memory = memory, .blocks = blocks, .parts = parts };
    }

    fn keep(results: *BatchResults, native: *Native, slots: []Slot) void {
        var states: [CALLS_MAX]std.heap.ArenaAllocator.State = undefined;
        for (slots, results.blocks, results.parts, 0..) |*slot, *block, *parts, index| {
            const result = slot.result;
            const img_count = @min(slot.images.len, BATCH_PARTS_MAX - 1);
            parts[0] = .{ .text = result.text };
            for (slot.images[0..img_count], 0..) |image, i| {
                parts[1 + i] = .{ .image = image };
            }
            block.* = .{ .tool_result = .{
                .call_id = slot.call.id,
                .parts = parts[0 .. 1 + img_count],
                .is_error = result.is_error,
                .details = result.details,
                .completed_ms = if (result.streamed) native.stream_answer_ms else null,
                .script_calls = @intCast(result.nested.len),
                .ops = result.ops,
                .ops_dropped = result.ops_dropped,
                .refused = slot.policy_refused,
            } };
            states[index] = slot.arena.state;
            slot.arena.state = .init;
        }
        native.history.keep_results(
            .{ .role = .user, .blocks = results.blocks },
            results.memory.state,
            states[0..slots.len],
        );
        results.memory.state = .init;
    }
};

/// The retained history owns these views until the runner drains the failed turn.
fn publish_raw_batch_ends(native: *Native, slots: []const Slot) void {
    for (slots) |slot| {
        const result = slot.result;
        native.publish_batch_end(slot.call.name, .{
            .kind = .tool_end,
            .a = @constCast(slot.call.id),
            .b = @constCast(result.text),
            .c = @constCast(result.details),
            .flag = result.is_error,
            .tool_message_boundary = slot.first,
            .borrowed = true,
        });
    }
}

/// Collect a script that started during answer streaming, without replaying it.
fn settle_batch_stream(native: *Native, slot: *Slot) void {
    assert(native.stream_ready);
    const arena = slot.arena.allocator();
    if (native.tools.settle_stream(arena, slot.call, &native.stop, false)) |result| {
        slot.result = result;
    }
    native.hooks.vtable.after_writes(native.hooks.context, &.{slot.call});
    native.stream_ready = false;
}

const BatchEnd = struct { edited: bool, report_candidate: bool };

/// Admit the calls, run their dependency lanes, then keep their results in answer order.
fn batch_needs_guide_print(slots: []const Slot, codemode_tracks_tree: bool) bool {
    const Direct = enum { codemode, read, grep, find, ls, edit, write };
    var has_codemode = false;
    for (slots) |slot| {
        if (!slot.allowed) continue;
        const kind = std.meta.stringToEnum(Direct, slot.call.name) orelse return true;
        if (kind == .codemode) has_codemode = true;
    }
    if (!has_codemode) return false;
    return slots.len > 1 or !codemode_tracks_tree;
}

fn run_batch(native: *Native) TurnError!BatchEnd {
    const batch_ns = native.clock.monotonic_ns();
    const messages = native.history.items();
    const last = messages[messages.len - 1];
    assert(last.role == .assistant);
    var slots: [CALLS_MAX]Slot = undefined;
    var count_calls: usize = 0;
    const had_stream = native.stream_ready;
    var saved_results = false;
    // The calls whose start the runner has: an orphaned streamed result still shows its end.
    var shown_calls: usize = 0;
    defer {
        if (native.stream_ready) {
            assert(count_calls > 0);
            native.settle_batch_stream(&slots[0]);
        }
        if (had_stream and !saved_results and count_calls > 0) {
            const slot = &slots[0];
            if (slot.result.streamed) {
                keep_stream_result(native, slot, slot.arena.allocator()) catch |err| {
                    std.log.warn("agent: the streamed result was not kept: {t}", .{err});
                };
                native.publish_orphan(slot, shown_calls > 0 or native.stream_shown);
            }
        }
        native.stream_shown = false;
        native.stream_answer_ms = null;
        for (slots[0..count_calls]) |*slot| {
            if (slot.pending) |pending| native.gate.discard_bound(pending);
            if (slot.call.write_target) |*target| target.deinit(native.io);
            slot.arena.deinit();
        }
    }
    for (last.blocks) |block| {
        if (block != .tool_call or count_calls == CALLS_MAX) continue;
        const call = block.tool_call;
        slots[count_calls] = .{
            .call = .{
                .id = call.id,
                .name = call.name,
                .args_json = if (call.args_json.len > 0) call.args_json else "{}",
            },
            // Only native reads can start without waiting for earlier tree-running calls.
            .lane = native.batch_lane(call.name),
            .route_name = native.call_route(call.name),
            .first = count_calls == 0,
            .arena = .init(native.gpa),
        };
        const slot = &slots[count_calls];
        count_calls += 1;
        slot.args_note = call.args_note;
        slot.args_error = call.args_error;
    }
    native.config.secrets_refresh.run();
    // A streamed script runs already: it shows as running. Each other call shows as asked,
    // in call order, until the batch starts it.
    const streamed_first = native.stream_ready;
    if (streamed_first) {
        if (!native.stream_shown) try native.push_tool_start(&slots[0], false);
        slots[0].allowed = true;
        shown_calls = 1;
    }
    for (slots[shown_calls..count_calls]) |*slot| try native.push_tool_start(slot, true);
    // Each call starts and meets the gate in call order before any call runs.
    for (slots[shown_calls..count_calls]) |*slot| {
        try native.push_tool_start(slot, false);
        shown_calls += 1;
        if (!native.stopped()) slot.allowed = try native.admit(slot);
    }
    // A subagent's asks are all posted: each waits for its answer, in call order. A stop ends
    // each wait at once and closes its row.
    for (slots[0..count_calls]) |*slot| {
        const pending = slot.pending orelse continue;
        slot.pending = null;
        const arena = slot.arena.allocator();
        slot.allowed = try native.admit_result(slot, native.gate.settle_bound(arena, pending));
    }
    // Take or refresh the guide baseline when a direct shell/plugin/MCP call runs, when a
    // multi-call batch includes codemode, or when the tools backend does not report codemode
    // tree prints lazily.
    if (batch_needs_guide_print(slots[0..count_calls], native.tools.tracks_codemode_tree())) {
        try native.guide.ensure_print(native.io, native.config.parts.cwd);
    }
    // A long round keeps the cache warm; its pings end with the round, before its results.
    native.ping_round_start(slots[0..count_calls]);
    defer native.ping_round_end();
    try native.history.reserve_results();
    var raw = try BatchResults.init(native.gpa, count_calls);
    defer raw.memory.deinit();
    try native.reserve_batch_ends(@intCast(count_calls));
    defer native.set_queue_reserve(1);
    var batch: Batch = .{};
    const batch_slots = slots[0..count_calls];
    var after_calls: [CALLS_MAX]tools_module.Call = undefined;
    var after_count = native.execute_batch(batch_slots, &batch, &after_calls) catch |err| failed: {
        // The jobs have joined without running. Keep the settled refusals and the
        // not-started results through the same reserved path as an execution failure.
        if (native.stream_ready) {
            const slot = &batch_slots[0];
            native.settle_batch_stream(slot);
            native.mask(slot) catch {
                slot.result = .{ .text = MASK_OUT_OF_MEMORY, .is_error = true };
            };
        }
        batch.failure = err;
        break :failed 0;
    };
    defer if (after_count > 0) native.hooks.vtable.after_writes(
        native.hooks.context,
        after_calls[0..after_count],
    );
    native.ping_round_end();
    var ends: [CALLS_MAX]Item = undefined;
    const result_ends = ends[0..count_calls];
    var finished_memory: std.heap.ArenaAllocator = .init(native.gpa);
    defer finished_memory.deinit();
    const prepared = native.prepare_finished_batch(
        finished_memory.allocator(),
        last,
        batch_slots,
        result_ends,
        batch.failure,
    ) catch |err| {
        raw.keep(native, batch_slots);
        saved_results = true;
        native.publish_raw_batch_ends(batch_slots);
        return err;
    };
    // The internal barrier already released the dependents. These Ends have the same
    // notes and answer order as the stored results.
    for (batch_slots, result_ends) |slot, item| native.publish_batch_end(slot.call.name, item);
    native.run_stats.call.tool_ns += native.clock.monotonic_ns() -| batch_ns;
    if (after_count > 0) {
        native.hooks.vtable.after_writes(native.hooks.context, after_calls[0..after_count]);
        after_count = 0;
    }
    // The wire has the completed results and their patches even if the history copy fails.
    const history_arena = native.history.arena.allocator();
    const message = History.clone_message(history_arena, prepared.message) catch |err| {
        raw.keep(native, batch_slots);
        saved_results = true;
        return err;
    };
    native.history.messages.appendAssumeCapacity(message);
    saved_results = true;
    // Do not replace a mixed answer, or hide work the model still needs to interpret.
    const only_report = candidate: {
        if (native.config.turn_wait == null or count_calls != 1) break :candidate false;
        const result = slots[0].result;
        if (result.is_error or result.unflagged != .none) break :candidate false;
        if (result.ops.len != 0 or result.ops_dropped != 0) break :candidate false;
        // A native scan (grep{}) has a nested record and no op.
        if (result.nested.len != 0) break :candidate false;
        for (last.blocks) |block| {
            if (block == .text and std.mem.trim(u8, block.text, " \t\r\n").len > 0)
                break :candidate false;
        }
        break :candidate true;
    };
    try native.rewind_after();
    return .{ .edited = prepared.changed, .report_candidate = only_report };
}

const PreparedBatch = struct { message: types.Message, changed: bool };

fn prepare_finished_batch(
    native: *Native,
    arena: Allocator,
    last: types.Message,
    slots: []const Slot,
    ends: []Item,
    failure: ?TurnError,
) TurnError!PreparedBatch {
    if (failure) |err| return err;
    const count_calls = slots.len;
    assert(ends.len == count_calls);
    // The guide line goes after the last result's text.
    var guide_calls: [CALLS_MAX]Guide.Call = undefined;
    for (slots[0..count_calls], 0..) |slot, index| {
        const nested = try arena.alloc(Guide.Call, slot.result.nested.len);
        for (nested, slot.result.nested) |*call, made| call.* = .{
            .name = made.name,
            .args = made.args_json,
            .text = made.text,
            .failed = made.failed,
            .refused = made.refused,
            .structured = made.structured,
            .created_plan = made.created_plan,
        };
        guide_calls[index] = .{
            .name = slot.call.name,
            .args = slot.call.args_json,
            .text = slot.result.text,
            .failed = slot.result.is_error,
            .refused = slot.refused or slot.result.refused,
            .nested = nested,
            .unrecorded_effect = if (std.meta.stringToEnum(
                enum { codemode },
                slot.call.name,
            ) != null)
                slot.result.unrecorded_effect
            else
                null,
            .tree_before = slot.result.tree_before,
            .tree_diff = slot.result.tree_diff,
            .tree_after = slot.result.tree_after,
        };
    }
    var answer: std.ArrayList([]const u8) = .empty;
    for (last.blocks) |block| if (block == .text) try answer.append(arena, block.text);
    const texts = try arena.alloc([]const u8, count_calls);
    for (slots[0..count_calls], texts) |slot, *text| text.* = slot.result.text;
    const guide_schemas = native.tools.schemas();
    const plan_work = native.notes.vtable.plan_work(native.notes.context);
    const route = try native.route_state.snapshot(arena, guide_calls[0..count_calls]);
    const context: Guide.Context = .{
        .schemas = guide_schemas,
        .io = native.io,
        .cwd = native.config.parts.cwd,
        .tools = native.tools,
        .plan = switch (plan_work) {
            .none => 0,
            .open => |open| open.plan,
        },
        .edit_steps = switch (plan_work) {
            .none => 0,
            .open => |open| open.edit_steps,
        },
        .answer = answer.items,
        .revert = offers_revert(guide_schemas),
        .results = texts,
        .route = route,
        .can_edit = !prompt.reads_only(native.config.head),
    };
    // A result with the explore block holds the next script: the guide adds no hint.
    const explored = for (texts) |text| {
        if (std.mem.find(u8, text, explore.HEAD) != null) break true;
    } else false;
    const guide_line = try native.guide.turn(
        arena,
        context,
        guide_calls[0..count_calls],
        explored,
    );
    if (native.guide.last_route_kind) |route_kind| {
        native.route_state.on_route_guide(route_kind);
    }
    native.effort.after(native.guide.outcome);
    var note_calls: [CALLS_MAX]notes_module.Call = undefined;
    for (slots[0..count_calls], note_calls[0..count_calls], texts) |slot, *call, text| call.* = .{
        .name = slot.call.name,
        .args_json = slot.call.args_json,
        .text = text,
        .is_error = slot.result.is_error,
        .unflagged = slot.result.unflagged,
        .nested = slot.result.nested,
    };
    const worktree = if (native.manual_worktree_noted)
        false
    else
        try manual_worktree_in(arena, slots);
    const fold_notice = try native.fold_notice_line(arena, slots, texts);
    const budget = if (budget_shows(native.turn_step)) try budget_line(
        arena,
        native.turn_step,
        native.clock.monotonic_ns() -| native.turn_start_ns,
        .{
            .tokens = @intCast(try native.batch_context_tokens(arena, slots, texts)),
            .threshold = fold.trigger(native.config.window, native.fold_at.load(.acquire)),
        },
    ) else "";
    const guidance = try notes_module.join(arena, &.{
        if (worktree) MANUAL_WORKTREE_HINT else "",
        guide_line,
        fold_notice,
        budget,
    });
    const end_lines = try native.batch_lines(arena, note_calls[0..count_calls], guidance);
    // A result holds text in the form of a ymir notice: the notice heads of the batch's
    // notes get a nonce, and the last result names it.
    var nonce_buffer: [notice_nonce.NONCE_LEN]u8 = undefined;
    const nonce = for (texts) |text| {
        if (notice_nonce.like(text)) break notice_nonce.make(native.io, &nonce_buffer);
    } else "";
    const blocks = try arena.alloc(types.Block, count_calls);
    for (slots, blocks, 0..) |slot, *block, index| {
        const final = index + 1 == count_calls;
        const last_lines = if (final) end_lines else "";
        var notes = try native.result_notes(
            arena,
            note_calls[index],
            count_calls,
            slot.args_note,
            last_lines,
        );
        if (nonce.len > 0) {
            if (notes.len > 0) notes = try notice_nonce.tag(arena, notes, nonce);
            if (final) notes = try notes_module.join(
                arena,
                &.{ notes, try notice_nonce.intro(arena, nonce) },
            );
        }
        var text = texts[index];
        if (notes.len > 0) text = try std.mem.concat(arena, u8, &.{ text, "\n", notes });
        const parts = try arena.alloc(types.ResultPart, 1 + slot.images.len);
        parts[0] = .{ .text = text };
        for (slot.images, 0..) |image, i| parts[1 + i] = .{ .image = image };
        block.* = .{ .tool_result = .{
            .call_id = slot.call.id,
            .parts = parts,
            .is_error = slot.result.is_error,
            .details = slot.result.details,
            .completed_ms = if (slot.result.streamed) native.stream_answer_ms else null,
            .script_calls = @intCast(slot.result.nested.len),
            .ops = slot.result.ops,
            .ops_dropped = slot.result.ops_dropped,
            .file_calls = try script_file_calls(arena, slot.result.nested, native.config.secrets),
            .refused = slot.policy_refused,
        } };
    }
    var copied: u32 = 0;
    errdefer for (ends[0..copied]) |*item| item.free(native.gpa);
    for (slots, blocks, ends) |*slot, block, *item| {
        item.* = try native.copy_tool_end(slot, block.tool_result.parts[0].text);
        copied += 1;
    }
    const changed = changed: {
        for (guide_calls[0..count_calls]) |call| {
            if (file_change(call.name)) break :changed true;
            for (call.nested) |nested| if (file_change(nested.name)) break :changed true;
        }
        break :changed false;
    };
    if (worktree) native.manual_worktree_noted = true;
    if (fold_notice.len > 0) native.fold_noticed = true;
    return .{ .message = .{ .role = .user, .blocks = blocks }, .changed = changed };
}

fn fold_notice_line(
    native: *Native,
    arena: Allocator,
    slots: []const Slot,
    texts: []const []const u8,
) Allocator.Error![]const u8 {
    const notice = native.fold_notice.load(.acquire);
    if (notice == 0 or native.fold_noticed) return "";
    const threshold = fold.trigger(native.config.window, native.fold_at.load(.acquire));
    if (threshold == 0) return "";
    const tokens_now = try native.batch_context_tokens(arena, slots, texts);
    return fold.notice_line(arena, threshold, notice, tokens_now);
}

/// The context estimate in real tokens once the batch's results join it.
fn batch_context_tokens(
    native: *Native,
    arena: Allocator,
    slots: []const Slot,
    texts: []const []const u8,
) Allocator.Error!i64 {
    const current = try native.context_view(arena, false);
    var batch_tokens: u64 = 0;
    for (slots, texts) |slot, text| {
        batch_tokens += fold.result_block_tokens(text.len, slot.images.len);
    }
    const estimate = fold.tokens(current) + @as(i64, @intCast(batch_tokens));
    const tokens_now = fold.scale_tokens(estimate, native.context_ratio);
    assert(tokens_now >= 0);
    return tokens_now;
}

const MANUAL_WORKTREE_HINT = "[ymir worktree] For isolated implementation, prefer " ++
    "subagent.code{task=...}, which creates and tracks a managed " ++
    "worktree and copies configured worktree-include paths. Manual worktrees add placement, " ++
    "status and " ++
    "cleanup work, plus artifact copying. Use the assigned subagent tree. Explicit " ++
    "user-requested Git operations remain allowed; this is advisory only.";

// Check actual calls, including computed nested arguments, not examples in the script text.
fn manual_worktree_in(arena: Allocator, slots: []const Slot) Allocator.Error!bool {
    for (slots) |slot| {
        if (!slot.allowed or slot.refused or slot.result.refused) continue;
        const name = slot.route_name orelse slot.call.name;
        if (catalog.kind_of(name) == .bash) {
            if (try adds_worktree(arena, slot.call.args_json)) return true;
        }
        for (slot.result.nested) |call| {
            if (call.refused or catalog.kind_of(call.name) != .bash) continue;
            if (try adds_worktree(arena, call.args_json)) return true;
        }
    }
    return false;
}

fn adds_worktree(arena: Allocator, args_json: []const u8) Allocator.Error!bool {
    const Args = @import("../harness/files.zig").Args;
    const shell_words = @import("../platform/shell_words.zig");
    const command = Args.parse(arena, args_json).string("command") orelse return false;
    const tokens = try shell_words.lex(arena, command);
    const Prog = enum { git };
    const GitValueFlag = enum {
        @"-C",
        @"-c",
        @"--git-dir",
        @"--work-tree",
        @"--namespace",
        @"--super-prefix",
        @"--config-env",
    };
    const Sub = enum { worktree };
    const Verb = enum { add };
    var i: usize = 0;
    while (i < tokens.len) {
        var words: std.ArrayList([]const u8) = .empty;
        while (i < tokens.len and tokens[i].op != .separator) : (i += 1) {
            const tok = tokens[i];
            if (tok.op == .write_redirect or tok.op == .other_redirect) {
                if (i + 1 < tokens.len and tokens[i + 1].op == .word) i += 1;
                continue;
            }
            if (tok.op == .word) try words.append(arena, tok.word);
        }
        if (i < tokens.len) i += 1;
        var w = words.items;
        while (w.len > 0 and shell_words.is_assignment(w[0])) w = w[1..];
        if (w.len == 0) continue;
        if (std.meta.stringToEnum(Prog, shell_words.basename(w[0])) != .git) continue;
        var j: usize = 1;
        while (j < w.len and w[j].len > 0 and w[j][0] == '-') : (j += 1) {
            if (std.meta.stringToEnum(GitValueFlag, w[j]) != null and j + 1 < w.len) j += 1;
        }
        if (j >= w.len or std.meta.stringToEnum(Sub, w[j]) != .worktree) continue;
        j += 1;
        while (j < w.len and w[j].len > 0 and w[j][0] == '-') : (j += 1) {}
        if (j < w.len and std.meta.stringToEnum(Verb, w[j]) == .add) return true;
    }
    return false;
}

/// A failed output publication must not discard a script that already changed state.
fn keep_stream_result(native: *Native, slot: *Slot, arena: Allocator) TurnError!void {
    const result = try mask_result(arena, slot.result, native.config.secrets);
    const part = [_]types.ResultPart{.{ .text = result.text }};
    const not_started = [_]types.ResultPart{.{ .text = History.NOT_STARTED }};
    var ids: [CALLS_MAX][]const u8 = undefined;
    var blocks: [CALLS_MAX]types.Block = undefined;
    const open = native.history.open_calls(&ids);
    for (open, blocks[0..open.len]) |id, *block| {
        block.* = .{ .tool_result = if (std.mem.eql(u8, id, slot.call.id)) .{
            .call_id = id,
            .parts = &part,
            .is_error = result.is_error,
            .details = result.details,
            .completed_ms = if (result.streamed) native.stream_answer_ms else null,
            .script_calls = @intCast(result.nested.len),
            .ops = result.ops,
            .ops_dropped = result.ops_dropped,
            .file_calls = try script_file_calls(arena, result.nested, native.config.secrets),
            .refused = slot.policy_refused,
        } else .{ .call_id = id, .parts = &not_started, .is_error = true } };
    }
    if (open.len > 0) try native.history.append(.{ .role = .user, .blocks = blocks[0..open.len] });
    try native.rewind_after();
}

fn file_change(name: []const u8) bool {
    return switch (catalog.kind_of(name) orelse return false) {
        .edit, .write => true,
        else => false,
    };
}

fn script_file_calls(
    arena: Allocator,
    calls: []const tools_module.Nested,
    secrets: ?*secret_mask.Known,
) Allocator.Error![]const types.Block {
    var blocks: std.ArrayList(types.Block) = .empty;
    for (calls) |call| {
        if (call.refused) continue;
        const kind = std.meta.stringToEnum(fold_file.Use.Kind, call.name) orelse continue;
        const args = try secret_mask.mask_json(arena, call.args_json, secrets);
        if (args.count != 0) continue;
        try blocks.append(arena, .{ .tool_call = .{
            .id = "",
            .name = @tagName(kind),
            .args_json = args.text,
        } });
    }
    return blocks.items;
}

/// After a batch's results: a rewind drops the messages since the checkpoint and puts its
/// report in their place; a checkpoint of the batch marks the end of its results. The log
/// keeps every row: a session read again has the exploration and the report.
fn rewind_after(native: *Native) TurnError!void {
    const state = &native.rewind;
    if (state.report.items.len > 0) {
        var arena_state: std.heap.ArenaAllocator = .init(native.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var files: []const u8 = "";
        if (state.files) files = if (native.hooks.vtable.rewind_files) |rewind_files| rewind_files(
            native.hooks.context,
            arena,
            state.force,
        ) else rewind_module.FILES_OFF;
        const report = try arena.dupe(u8, state.report.items);
        const step = try arena.dupe(u8, state.step_note.items);
        const mark = state.mark;
        state.report.clearRetainingCapacity();
        state.step_note.clearRetainingCapacity();
        state.mark = .none;
        state.rewound = true;
        state.files = false;
        state.force = false;
        const messages = native.history.items();
        const start: ?usize = switch (mark) {
            .at => |at| if (at > 0 and at <= messages.len) at else null,
            .none, .folded => null,
        };
        if (start) |at| {
            // The exploration's rows go into the log before its messages leave.
            try native.save(false);
            const dropped = messages[at..];
            const said = try rewind_module.notice(arena, dropped);
            const dropped_count = dropped.len;
            const kept_blocks = messages[at - 1].blocks.len;
            // `messages` and `dropped` point into the old arena: no use after this.
            try native.history.truncate(at);
            native.ws_session.reset_chain();
            native.fold_bare = @min(native.fold_bare, @as(u32, @intCast(at)));
            if (native.log.append_fn != null) {
                native.message_rows.shrinkRetainingCapacity(
                    @min(at, native.message_rows.items.len),
                );
                native.saved_messages = @intCast(at);
                native.saved_blocks = @intCast(kept_blocks);
            }
            native.tools.folded();
            if (native.rewrite == .none) native.rewrite = .rewind;
            if (dropped_count > 0) {
                native.clear_context_tokens();
                native.fold_noticed = false;
                native.deferred_fold_due = false;
            }
            try native.append_reminder(
                try rewind_module.note(arena, dropped_count, report, files, step),
            );
            try native.push_text(.notice, said);
            native.run_stats.rewinds += 1;
            native.run_stats.rewound_messages += @intCast(dropped_count);
        } else {
            // No mark, or a fold after the checkpoint: the messages stay, the report too.
            try native.append_reminder(
                try rewind_module.note(arena, null, report, files, step),
            );
        }
    }
    if (state.pending) {
        state.pending = false;
        state.mark = .{ .at = @intCast(native.history.items().len) };
    }
}

/// A reminder (a rewind's report, a stream rule's body) goes to the provider, not to the
/// session log.
fn append_reminder(native: *Native, text: []const u8) TurnError!void {
    const logged = native.log.append_fn != null;
    if (logged) {
        try native.save(false);
        try native.message_rows.ensureUnusedCapacity(native.gpa, 1);
    }
    try native.history.append_text(.user, text);
    if (logged) {
        native.message_rows.appendAssumeCapacity(transcript.KEEP_NONE);
        native.saved_messages += 1;
        native.saved_blocks = 1;
        assert(native.saved_messages == native.history.items().len);
    }
}

/// The bytes of a script call's id: the id of the call that runs the script, "/" and the
/// call's number.
const SCRIPT_CALL_ID_MAX = 256;

const ScriptCalls = struct {
    native: *Native,
    /// The id of the call that runs the script.
    parent: []const u8,
    /// The call events that did not fit; the first one is logged.
    dropped: u32 = 0,

    const DropError = error{ NoSpaceLeft, OutOfMemory, QueueFull };

    /// The items only show the script's progress: an event that does not fit is not shown,
    /// and the client misses that item. The first one of a script is logged.
    fn drop(calls: *ScriptCalls, number: u32, err: DropError) void {
        calls.dropped += 1;
        if (calls.dropped == 1) std.log.warn(
            "agent: the item of script call {s}/{d} is not shown: {t}",
            .{ calls.parent, number, err },
        );
    }

    fn observer(calls: *ScriptCalls) tools_module.Observer {
        return .{ .context = calls, .started = started, .ended = ended, .status = child_status };
    }

    fn child_status(
        context: *anyopaque,
        arena: Allocator,
        number: u32,
    ) ?tools_module.Observer.Status {
        const calls: *ScriptCalls = @ptrCast(@alignCast(context));
        // The catalog job can run on another thread. Bind its id before start, in memory
        // owned until after wait; the job must not retain the stack observer or its buffer.
        const parts = .{ calls.parent, number };
        if (std.fmt.count("{s}/{d}", parts) > SCRIPT_CALL_ID_MAX) return null;
        const id = arena.print("{s}/{d}", parts) catch |err| {
            calls.drop(number, err);
            return null;
        };
        const status = arena.create(ToolStatus) catch |err| {
            calls.drop(number, err);
            return null;
        };
        status.* = .{ .native = calls.native, .call_id = id };
        return .{ .context = status, .publish = ToolStatus.publish };
    }

    fn started(context: *anyopaque, number: u32, name: []const u8, args_json: []const u8) void {
        const calls: *ScriptCalls = @ptrCast(@alignCast(context));
        var id_buffer: [SCRIPT_CALL_ID_MAX]u8 = undefined;
        const id = std.mem.print(
            &id_buffer,
            "{s}/{d}",
            .{ calls.parent, number },
        ) catch |err| return calls.drop(number, err);
        const item = Item.copy(
            calls.native.gpa,
            .tool_start,
            &.{ id, name, args_json, calls.parent },
        ) catch |err| return calls.drop(number, err);
        calls.native.push(item) catch |err| return calls.drop(number, err);
        calls.native.wake.call();
    }

    fn ended(
        context: *anyopaque,
        number: u32,
        name: []const u8,
        text: []const u8,
        details_json: []const u8,
        failed: bool,
    ) void {
        const calls: *ScriptCalls = @ptrCast(@alignCast(context));
        const native = calls.native;
        var id_buffer: [SCRIPT_CALL_ID_MAX]u8 = undefined;
        const id = std.mem.print(
            &id_buffer,
            "{s}/{d}",
            .{ calls.parent, number },
        ) catch |err| return calls.drop(number, err);
        var arena_state: std.heap.ArenaAllocator = .init(native.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        // The item shows the call's result: its secrets are masked as the script's are.
        const masked_text = secret_mask.replace(
            arena,
            text,
            native.config.secrets,
        ) catch |err| return calls.drop(number, err);
        const masked_details = if (details_json.len > 0) masked: {
            const masked = secret_mask.mask_json(
                arena,
                details_json,
                native.config.secrets,
            ) catch |err| return calls.drop(number, err);
            break :masked masked.text;
        } else details_json;
        const shown_details = RetainedPatches.nested_details(
            id,
            name,
            masked_text.text,
            masked_details,
            failed,
            calls.parent,
        ) orelse return;
        var item = Item.copy(
            native.gpa,
            .tool_end,
            &.{ id, masked_text.text, shown_details },
        ) catch |err| return calls.drop(number, err);
        item.flag = failed;
        native.push(item) catch |err| return calls.drop(number, err);
        native.wake.call();
    }
};

const ToolStatus = struct {
    native: *Native,
    call_id: []const u8,

    fn publish(context: *anyopaque, text: []const u8) void {
        const status: *ToolStatus = @ptrCast(@alignCast(context));
        status.enqueue(text) catch |err| std.log.warn("tool status not shown: {t}", .{err});
    }

    fn enqueue(status: *ToolStatus, text: []const u8) !void {
        const native = status.native;
        var scratch: std.heap.ArenaAllocator = .init(native.gpa);
        defer scratch.deinit();
        const masked = try secret_mask.replace(scratch.allocator(), text, native.config.secrets);
        try native.push(try Item.copy(native.gpa, .tool_status, &.{ status.call_id, masked.text }));
        native.wake.call();
    }
};

/// Runs one call: checkpoint and rewind here, any other name with the tools.
fn run_tool(native: *Native, arena: Allocator, call: tools_module.Call) tools_module.Result {
    if (rewind_module.name_of(call.name)) |name| {
        const result = run_rewind(native, arena, name, call.args_json);
        return .{ .text = result.text, .is_error = result.is_error };
    }
    var nested = call;
    var status: ToolStatus = .{ .native = native, .call_id = call.id };
    nested.status = .{ .context = &status, .publish = ToolStatus.publish };
    if (std.mem.eql(u8, call.name, CODEMODE_NAME)) nested.rewind = native.rewind_tools();
    nested.secrets = native.config.secrets;
    nested.takes_images = native.takes_images();
    return native.tools.run(arena, nested, &native.stop);
}

fn rewind_tools(native: *Native) seam.RewindTools {
    return .{ .context = native, .call = run_rewind };
}

fn run_rewind(
    context: *anyopaque,
    arena: Allocator,
    name: rewind_module.Name,
    args_json: []const u8,
) rewind_module.Result {
    const native: *Native = @ptrCast(@alignCast(context));
    const result = native.rewind.call(
        native.gpa,
        arena,
        name,
        args_json,
        native.config.rewind_plan,
        native.clock.wall_ms(),
    ) catch return .{
        .text = "out of memory",
        .is_error = true,
    };
    if (name == .checkpoint) {
        if (native.hooks.vtable.checkpoint) |checkpoint| checkpoint(native.hooks.context);
    }
    return result;
}

/// The lines the last result of a batch ends with: the status lines, the focus note and
/// the guide line.
fn batch_lines(
    native: *Native,
    arena: Allocator,
    calls: []const notes_module.Call,
    guide_line: []const u8,
) error{OutOfMemory}![]const u8 {
    const sources = native.notes;
    const status = try sources.vtable.status(sources.context, arena);
    const focus = try sources.vtable.focus(sources.context, arena, calls);
    return notes_module.join(arena, &.{ status, focus, guide_line });
}

/// The notes after one result, in their order: the argument notes, the chain hint, the
/// navigation hint, the lesson hint, the project hint, the sleep hint for bash, then
/// `last_lines` (the last result only).
fn result_notes(
    native: *Native,
    arena: Allocator,
    call: notes_module.Call,
    calls: usize,
    args_note: []const u8,
    last_lines: []const u8,
) error{OutOfMemory}![]const u8 {
    const sources = native.notes;
    const chain = try native.chain.next(arena, call, calls);
    const nav = try sources.vtable.nav(sources.context, arena, call);
    const lesson = try sources.vtable.lesson(sources.context, arena, call);
    const project = try sources.vtable.project(sources.context, arena, call);
    var sleep: []const u8 = "";
    if (catalog.kind_of(call.name) == .bash) {
        const command = try notes_module.command_of(arena, call.args_json);
        if (notes_module.is_sleep_poll(command)) sleep = try notes_module.sleep_hint(
            arena,
            command,
            sources.vtable.live_children(sources.context),
        );
    }
    return notes_module.join(
        arena,
        &.{ args_note, chain, nav, lesson, project, sleep, last_lines },
    );
}

/// The gate's check of one call; a subagent's ask is posted (`slot.pending`) and the batch waits
/// for it later. False: the call does not run yet and its result says why.
fn admit(native: *Native, slot: *Slot) TurnError!bool {
    const arena = slot.arena.allocator();
    // An old ymir_* name runs nothing: the result names the tool to call.
    if (catalog.new_name(slot.call.name)) |name| {
        slot.result = .{ .text = try arena.print(
            catalog.RENAMED_REFUSAL,
            .{ slot.call.name, name, name },
        ), .is_error = true };
        slot.refused = true;
        return false;
    }
    // Arguments that are not JSON run nothing: the result says why.
    if (slot.args_error.len > 0) {
        slot.result = .{ .text = try arena.dupe(u8, slot.args_error), .is_error = true };
        return false;
    }
    if (native.sent_tools_mode == .codemode and !std.mem.eql(u8, slot.call.name, CODEMODE_NAME)) {
        slot.result = .{ .text = try arena.print(
            CODEMODE_ONLY_REFUSAL,
            .{ slot.call.name, Catalog.shown_name(slot.call.name) },
        ), .is_error = true };
        slot.refused = true;
        return false;
    }
    switch (native.gate.post_bound(arena, .{
        .id = slot.call.id,
        .name = slot.route_name orelse slot.call.name,
        .args = slot.call.args_json,
        .stop = &native.stop,
    })) {
        .result => |bound| return native.admit_result(slot, bound),
        .pending => |pending| {
            slot.pending = pending;
            return false;
        },
    }
}

/// The gate's answer for one call: an ask waits for the user. False: the call does not
/// run and its result says why.
fn admit_result(native: *Native, slot: *Slot, bound: seam.BoundResult) TurnError!bool {
    var owned = bound;
    defer owned.deinit(native.io);
    const arena = slot.arena.allocator();
    switch (owned.result) {
        .allow => {
            slot.call.write_target = owned.write_target;
            slot.call.bound_mode = native.gate.bound_mode();
            owned.write_target = null;
            return true;
        },
        .deny => |why| {
            slot.result = .{ .text = try arena.dupe(u8, why), .is_error = true };
            slot.refused = true;
            slot.policy_refused = true;
            return false;
        },
        .ask => |approval| {
            // The gate's texts last only until its next check: keep the refusal.
            const refused = try arena.dupe(u8, approval.refused);
            // A stop during the wait refuses the call, as a deny: the user did not allow it.
            if (try native.wait_approval(approval)) {
                slot.call.write_target = owned.write_target;
                slot.call.bound_mode = native.gate.bound_mode();
                owned.write_target = null;
                return true;
            }
            const text = try native.refusal_with_note(arena, refused);
            slot.result = .{ .text = text, .is_error = true };
            slot.refused = true;
            slot.policy_refused = true;
            return false;
        },
    }
}

/// The refusal of a denied ask. The user's note, when one came, ends it in place of its
/// last full stop: "Blocked: ... (the rule): note".
fn refusal_with_note(
    native: *Native,
    arena: Allocator,
    refused: []const u8,
) Allocator.Error![]const u8 {
    native.lock();
    defer native.unlock();
    if (native.answer_allow orelse true) return refused;
    const note = native.answer_note[0..native.answer_note_len];
    if (note.len == 0) return refused;
    const head = if (std.mem.endsWith(u8, refused, "."))
        refused[0 .. refused.len - 1]
    else
        refused;
    return arena.print("{s}: {s}", .{ head, note });
}

fn wait_approval(
    native: *Native,
    approval: seam.Approval,
) error{ OutOfMemory, QueueFull }!bool {
    const waiting_call = try native.gpa.dupe(u8, approval.call_id);
    native.lock();
    assert(!native.waiting_approval);
    native.answer_event.reset();
    native.answer_allow = null;
    native.answer_note_len = 0;
    const nonce: seam.ApprovalNonce = @fromBackingInt(@backingInt(native.approval_nonce) + 1);
    native.approval_nonce = nonce;
    native.waiting_approval = true;
    native.waiting_call = waiting_call;
    native.unlock();
    defer {
        native.lock();
        native.waiting_approval = false;
        native.gpa.free(native.waiting_call);
        native.waiting_call = &.{};
        native.unlock();
    }
    // A stop may have set the event before it was reset above.
    if (native.stopped()) return false;
    var item = try Item.copy(native.gpa, .approval, &.{
        approval.call_id,
        approval.what,
        approval.tool,
        approval.policy,
        approval.asked,
    });
    item.audit = approval.audit_id;
    item.approval_nonce = nonce;
    try native.push(item);
    native.wake.call();
    native.answer_event.waitUncancelable(native.io);
    if (native.stopped()) return false;
    native.lock();
    defer native.unlock();
    return native.answer_allow orelse false;
}

fn nested_approval(
    context: *anyopaque,
    approval: seam.Approval,
) Allocator.Error!seam.ApprovalWait.Outcome {
    const native = from(context);
    const allowed = native.wait_approval(approval) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.QueueFull => return .unavailable,
    };
    if (native.stopped()) return .stopped;
    return if (allowed) .allow else .deny;
}

/// The inline output budget inputs for the tools of a batch (`YMIR_BUDGET_POLICY` picks the
/// policy). Null: `.tier` scopes nothing, so the tools keep their default caps. Read on job
/// threads while the turn thread waits for the batch.
fn budget_inputs(native: *Native) ?context_budget.BudgetInputs {
    return switch (native.config.budget_policy) {
        .tier => if (native.config.window > 0) .{
            .context_window = native.config.window,
            .policy = .tier,
        } else null,
        .dynamic_headroom => .{
            .context_window = native.config.window,
            .fold_at = native.fold_at.load(.acquire),
            .ctx_tokens = native.context_tokens,
            .transport_max = 0,
            .policy = .dynamic_headroom,
        },
    };
}
/// Runs one admitted call; its start and its end show with the batch.
fn run_one(native: *Native, slot: *Slot, streamed: bool) TurnError!void {
    if (native.stopped() and !streamed) return;
    // Tools read their inline caps from a thread-local scope: each job thread enters its own.
    const inputs = native.budget_inputs();
    const guard: ?context_budget.WindowGuard = if (inputs) |scoped|
        .enter_with_budget(scoped)
    else
        null;
    defer if (guard) |scope| scope.exit();
    if (slot.allowed) {
        var call = slot.call;
        call.name = slot.route_name orelse call.name;
        call.steered = &native.steered;
        var script_calls: ScriptCalls = .{ .native = native, .parent = call.id };
        call.observer = script_calls.observer();
        call.approval = .{ .context = native, .wait = nested_approval };
        call.budget_inputs = inputs;
        if (slot.first and !streamed and native.config.descriptor.wire != .custom and
            std.mem.eql(u8, call.name, CODEMODE_NAME))
        {
            _ = native.tools.stream(.{
                .id = call.id,
                .name = call.name,
                .args_json = call.args_json,
                .rewind = native.rewind_tools(),
                .approval = call.approval,
                .budget_inputs = inputs,
                .takes_images = native.takes_images(),
            });
        }
        const arena = slot.arena.allocator();
        slot.result = if (try native.sleep_wait(arena, call)) |end| .{
            .text = try notes_module.sleep_text(arena, end),
            .is_error = end.why == .stopped,
        } else native.run_tool(arena, call);
        native.mask(slot) catch |err| {
            // An unmasked result cannot be published, even when the call took effect.
            slot.result = .{ .text = MASK_OUT_OF_MEMORY, .is_error = true };
            return err;
        };
        native.gate.sandbox_refused(
            .{ .id = call.id, .name = call.name, .args = call.args_json },
            slot.result.text,
        );
        try native.read_image(slot);
    }
}

/// A bash call that only sleeps while subagents run waits on the note sources instead: mail or
/// a subagent's end ends it early. Null: the call runs.
fn sleep_wait(
    native: *Native,
    arena: Allocator,
    call: tools_module.Call,
) error{OutOfMemory}!?notes_module.SleepEnd {
    if (catalog.kind_of(call.name) != .bash) return null;
    const sources = native.notes;
    // No live subagent can end the sleep early: the call runs, and its arguments need no parse.
    if (sources.vtable.live_children(sources.context) == 0) return null;
    const Args = struct { command: []const u8 = "", background: bool = false };
    const args = std.json.parseFromSliceLeaky(Args, arena, call.args_json, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    // A background call starts a job and returns at once: it does not wait.
    if (args.background) return null;
    const seconds = notes_module.sleep_only_seconds(args.command) orelse return null;
    const ms_max: f64 = @floatFromInt(notes_module.SLEEP_WAIT_MS_MAX);
    const ms: u32 = @intFromFloat(@min(seconds * std.time.ms_per_s, ms_max));
    const end = sources.vtable.sleep_wait(sources.context, ms, &native.stop);
    if (end.why == .unavailable) return null;
    return end;
}

const Batch = struct {
    start: std.Io.Event = .unset,
    shell_start: std.Io.Event = .unset,
    abandoned: bool = false,
    done: [CALLS_MAX]std.Io.Event = @splat(.unset),
    mutex: std.Io.Mutex = .init,
    failure: ?TurnError = null,

    fn wait(batch: *Batch, io: std.Io, slots: []const Slot, index: u32) void {
        const lane = slots[index].lane.dependency_lane();
        for (slots[0..index], 0..) |*earlier, i| {
            if (tools_module.waits_for(lane, earlier.lane.dependency_lane()))
                batch.done[i].waitUncancelable(io);
        }
    }

    fn finish(batch: *Batch, io: std.Io, index: u32, result: TurnError!void) void {
        batch.mutex.lockUncancelable(io);
        defer batch.mutex.unlock(io);
        assert(!batch.done[index].isSet());
        result catch |err| if (batch.failure == null) {
            batch.failure = err;
        };
        batch.done[index].set(io);
    }
};

const BATCH_READ_THREADS_MAX = 4;
const ReadJob = union(enum) { files: u32, scout };

fn execute_batch(
    native: *Native,
    slots: []Slot,
    batch: *Batch,
    after_calls: *[CALLS_MAX]tools_module.Call,
) std.Io.ConcurrentError!u32 {
    // Track the mutation ranges on the turn thread for the undo hooks.
    var mutations: [CALLS_MAX]u32 = undefined;
    var mutation_count: u32 = 0;
    var read_count: u32 = 0;
    var has_scout = false;
    var last_write: ?u32 = null;
    var first_shell: ?u32 = null;
    for (slots, 0..) |*slot, i| {
        if (!slot.allowed) {
            // A settled call has no work. Its dependents need not wait for a job.
            batch.done[i].set(native.io);
            continue;
        }
        switch (slot.lane) {
            .read => {
                read_count += 1;
                continue;
            },
            .scout => {
                has_scout = true;
                continue;
            },
            .write => last_write = mutation_count,
            .bash => if (first_shell == null) {
                first_shell = mutation_count;
            },
        }
        mutations[mutation_count] = @intCast(i);
        mutation_count += 1;
    }
    var jobs: std.Io.Group = .init;
    // A serial fallback would add waits between independent calls. Start every required
    // job behind the admission barrier, or return the spawn error before opening it.
    defer jobs.await(native.io) catch |err| switch (err) {
        error.Canceled => native.io.recancel(),
    };
    errdefer {
        batch.abandoned = true;
        batch.start.set(native.io);
    }
    // Each job handles one slice of the native reads.
    for (0..@min(read_count, BATCH_READ_THREADS_MAX)) |i| {
        const job: ReadJob = .{ .files = @intCast(i) };
        try jobs.concurrent(native.io, execute_reads, .{ native, slots, batch, job });
    }
    // The Scout job runs tree queries without waiting for a busy file reader.
    if (has_scout) {
        const job: ReadJob = .scout;
        try jobs.concurrent(native.io, execute_reads, .{ native, slots, batch, job });
    }
    const overlap_start = if (first_shell) |first| blk: {
        if (last_write) |last| if (first < last) break :blk first;
        break :blk null;
    } else null;
    if (overlap_start) |first| {
        // The shell job runs beside later edits, after the caller takes the first snapshot.
        const run = mutations[first..mutation_count];
        const streamed = run[0] == 0 and native.stream_ready;
        try jobs.concurrent(native.io, execute_shells, .{ native, slots, batch, run, streamed });
    }
    batch.start.set(native.io);
    var first: u32 = 0;
    var after_count: u32 = 0;
    for (0..mutation_count) |_| {
        if (first == mutation_count) break;
        if (after_count > 0) native.hooks.vtable.after_writes(
            native.hooks.context,
            after_calls[0..after_count],
        );
        const index = mutations[first];
        const lane = slots[index].lane;
        const overlap = overlap_start == first;
        var end = first + 1;
        if (overlap) {
            end = mutation_count;
        } else if (lane == .write) {
            for (mutations[end..mutation_count]) |next| {
                if (slots[next].lane != .write) break;
                end += 1;
            }
        }
        const run = mutations[first..end];
        after_count = @intCast(run.len);
        for (run, after_calls[0..after_count]) |i, *call| call.* = slots[i].call;
        const streamed = index == 0 and native.stream_ready;
        if (!streamed) native.hooks.vtable.before_writes(
            native.hooks.context,
            after_calls[0..after_count],
        );
        if (overlap) {
            // Bash may still run when a later edit starts. One snapshot range covers the
            // overlapping mutations so neither lane attributes the other's changes to a gap.
            batch.shell_start.set(native.io);
            for (run) |i| {
                if (slots[i].lane == .write)
                    batch.finish(native.io, i, native.run_one(&slots[i], false));
            }
        } else {
            for (run) |i|
                batch.finish(native.io, i, native.run_one(&slots[i], streamed and i == index));
        }
        if (streamed) native.stream_ready = false;
        first = end;
    }
    return after_count;
}

fn execute_shells(
    native: *Native,
    slots: []Slot,
    batch: *Batch,
    run: []const u32,
    streamed: bool,
) void {
    batch.shell_start.waitUncancelable(native.io);
    for (run) |i| {
        if (slots[i].lane != .bash) continue;
        batch.wait(native.io, slots, i);
        batch.finish(native.io, i, native.run_one(&slots[i], streamed and i == run[0]));
    }
}

fn execute_reads(native: *Native, slots: []Slot, batch: *Batch, job: ReadJob) void {
    batch.start.waitUncancelable(native.io);
    if (batch.abandoned) return;
    var ordinal: u32 = 0;
    for (slots, 0..) |*slot, index| {
        if (!slot.allowed) continue;
        switch (job) {
            .scout => if (slot.lane != .scout) continue,
            .files => |lane_idx| {
                if (slot.lane != .read) continue;
                defer ordinal += 1;
                if (ordinal % BATCH_READ_THREADS_MAX != lane_idx) continue;
            },
        }
        const i: u32 = @intCast(index);
        batch.wait(native.io, slots, i);
        if (!native.stopped()) native.run_read(slot);
        batch.finish(native.io, i, {});
    }
}

fn run_read(native: *Native, slot: *Slot) void {
    var call = slot.call;
    call.name = slot.route_name orelse call.name;
    var script_calls: ScriptCalls = .{ .native = native, .parent = call.id };
    call.observer = script_calls.observer();
    slot.result = native.run_tool(slot.arena.allocator(), call);
    native.mask(slot) catch {
        slot.result = .{ .text = MASK_OUT_OF_MEMORY, .is_error = true };
        return;
    };
    // Without memory for the image the read keeps its refusal, which names the text ways.
    native.read_image(slot) catch |err| switch (err) {
        error.OutOfMemory => slot.images = &.{},
    };
}

/// Converts image outputs from `"read"` or `"codemode"` (`img{}`) into multimodal parts for
/// models that accept images; on text-only models attaches 0 images without failing.
fn read_image(native: *Native, slot: *Slot) error{OutOfMemory}!void {
    const name = slot.route_name orelse slot.call.name;
    const is_read = std.mem.eql(u8, name, "read");
    const is_codemode = std.mem.eql(u8, name, CODEMODE_NAME);
    if (!is_read and !is_codemode) return;
    if (!native.takes_images()) {
        slot.images = &.{};
        if (slot.result.images.len > 0) {
            slot.result.images = &.{};
            if (std.mem.find(u8, slot.result.text, "does not accept images") == null) {
                const notice = "Active model does not accept images (0 images attached; numeric results returned).";
                const arena = slot.arena.allocator();
                slot.result.text = if (slot.result.text.len > 0)
                    try std.mem.concat(arena, u8, &.{ slot.result.text, "\n", notice })
                else
                    notice;
            }
        }
        return;
    }
    slot.images = try read_image_module.convert_all(slot.arena.allocator(), native.io, &slot.result);
}

/// Masks the secrets in a result before its end event, the history and the session see it.
fn mask(native: *Native, slot: *Slot) error{OutOfMemory}!void {
    slot.result = try mask_result(slot.arena.allocator(), slot.result, native.config.secrets);
}

/// A streamed result that no batch settles: the runner shows it as the history keeps it.
/// The output may be the reason the batch failed: a failure here is only logged.
fn publish_orphan(native: *Native, slot: *Slot, shown: bool) void {
    native.mask(slot) catch {
        slot.result = .{ .text = MASK_OUT_OF_MEMORY, .is_error = true };
    };
    if (!shown) native.push_tool_start(slot, false) catch |err| {
        std.log.warn("agent: the streamed call did not show: {t}", .{err});
        return;
    };
    native.push_tool_end(slot, slot.result.text) catch |err| {
        std.log.warn("agent: the streamed result did not show: {t}", .{err});
    };
}

/// A streamed call whose run outlives its answer shows before the join; its batch does not
/// show it again: one start, one end.
fn show_streamed(context: *anyopaque, call: tools_module.Call) bool {
    const native: *Native = @ptrCast(@alignCast(context));
    assert(!native.stream_shown);
    native.push_call_start(call, false) catch |err| {
        std.log.warn("agent: the running streamed call did not show: {t}", .{err});
        return false;
    };
    native.stream_shown = true;
    return true;
}

/// `pending`: the model asked for the call and it has not started.
fn push_tool_start(native: *Native, slot: *const Slot, pending: bool) TurnError!void {
    return native.push_call_start(slot.call, pending);
}

fn push_call_start(native: *Native, call: tools_module.Call, pending: bool) TurnError!void {
    var item = try Item.copy(native.gpa, .tool_start, &.{ call.id, call.name, call.args_json });
    item.flag = pending;
    item.tool_message_boundary = native.opens_tool_message;
    try native.push(item);
    native.opens_tool_message = false;
    native.wake.call();
}

/// `text`: the result's text as the model gets it.
fn push_tool_end(native: *Native, slot: *const Slot, text: []const u8) TurnError!void {
    native.run_stats.tool(slot.call.name, text.len, slot.result.is_error);
    try native.push(try native.copy_tool_end(slot, text));
    native.wake.call();
}

fn copy_tool_end(native: *Native, slot: *const Slot, text: []const u8) Allocator.Error!Item {
    const texts = [_][]const u8{ slot.call.id, text, slot.result.details };
    var item = try Item.copy(native.gpa, .tool_end, &texts);
    item.flag = slot.result.is_error;
    item.tool_message_boundary = slot.first;
    return item;
}

// The queue

fn reserve_batch_ends(native: *Native, call_count: u32) error{ OutOfMemory, QueueFull }!void {
    assert(call_count <= CALLS_MAX);
    native.lock();
    defer native.unlock();
    const reserve = call_count + 1; // Ends followed by a possible turn failure.
    if (native.queue.items.len > QUEUE_MAX - reserve) return error.QueueFull;
    try native.queue.ensureUnusedCapacity(native.gpa, reserve);
    native.queue_reserved = reserve;
}

fn set_queue_reserve(native: *Native, reserve: u32) void {
    native.lock();
    defer native.unlock();
    assert(reserve <= native.queue_reserved);
    native.queue_reserved = reserve;
}

fn publish_batch_end(native: *Native, name: []const u8, item: Item) void {
    assert(item.kind == .tool_end);
    native.run_stats.tool(name, item.b.len, item.flag);
    native.lock();
    assert(native.queue_reserved > 1);
    native.queue_reserved -= 1;
    native.queue.appendAssumeCapacity(item);
    native.unlock();
    native.wake.call();
}

fn push_turn_failure(native: *Native, text: []const u8) error{ OutOfMemory, QueueFull }!void {
    const item: Item = .{ .kind = .failure, .a = @constCast(text), .borrowed = true };
    native.lock();
    defer native.unlock();
    if (native.queue_reserved > 0) {
        native.queue_reserved -= 1;
        native.queue.appendAssumeCapacity(item);
    } else {
        try native.enqueue_locked(item);
    }
}

fn push_text(native: *Native, kind: Kind, text: []const u8) error{ OutOfMemory, QueueFull }!void {
    // push takes the copy, also when it fails.
    try native.push(.{ .kind = kind, .a = try native.gpa.dupe(u8, text) });
    native.wake.call();
}

/// Coalesces a streamed text or thinking delta directly into the tail queue item without
/// per-delta duplication or redundant wakes when an unread delta of the same kind is already
/// queued. When `open_message` is true, enqueues `.message_start` before `.delta` atomically.
fn push_stream_text(
    native: *Native,
    kind: Kind,
    text: []const u8,
    open_message: bool,
) error{ OutOfMemory, QueueFull }!void {
    assert(kind == .delta or kind == .thinking);
    assert(!open_message or kind == .delta);
    const entered_ns = native.clock.monotonic_ns();
    var should_wake = false;
    {
        native.lock();
        defer native.unlock();
        const queue = &native.queue;
        if (open_message) {
            if (queue.items.len + 2 > QUEUE_MAX - native.queue_reserved) return error.QueueFull;
            try queue.ensureUnusedCapacity(native.gpa, native.queue_reserved + 2);
            var buf: std.ArrayList(u8) = .empty;
            errdefer buf.deinit(native.gpa);
            if (text.len > 0) {
                try buf.ensureTotalCapacity(native.gpa, @max(text.len, STREAM_DELTA_INIT_CAP));
                buf.appendSliceAssumeCapacity(text);
            }
            queue.appendAssumeCapacity(.{ .kind = .message_start });
            queue.appendAssumeCapacity(.{
                .kind = .delta,
                .a = buf.items,
                .a_cap = buf.capacity,
            });
            should_wake = true;
        } else if (queue.items.len > 0 and queue.items[queue.items.len - 1].kind == kind) {
            const last = &queue.items[queue.items.len - 1];
            var buf: std.ArrayList(u8) = .empty;
            buf.items = last.a;
            buf.capacity = if (last.a_cap > 0) last.a_cap else last.a.len;
            try buf.appendSlice(native.gpa, text);
            last.a = buf.items;
            last.a_cap = buf.capacity;
        } else {
            if (queue.items.len >= QUEUE_MAX - native.queue_reserved) return error.QueueFull;
            try queue.ensureUnusedCapacity(native.gpa, native.queue_reserved + 1);
            var buf: std.ArrayList(u8) = .empty;
            errdefer buf.deinit(native.gpa);
            if (text.len > 0) {
                try buf.ensureTotalCapacity(native.gpa, @max(text.len, STREAM_DELTA_INIT_CAP));
                buf.appendSliceAssumeCapacity(text);
            }
            queue.appendAssumeCapacity(.{
                .kind = kind,
                .a = buf.items,
                .a_cap = buf.capacity,
            });
            should_wake = true;
        }
    }
    _ = native.emit_ns.fetchAdd(native.clock.monotonic_ns() -| entered_ns, .monotonic);
    if (should_wake) native.wake.call();
}

/// Takes the item's texts; a delta after a delta joins it.
fn push(native: *Native, item: Item) error{ OutOfMemory, QueueFull }!void {
    const entered_ns = native.clock.monotonic_ns();
    defer _ = native.emit_ns.fetchAdd(native.clock.monotonic_ns() -| entered_ns, .monotonic);
    var owned = item;
    native.lock();
    defer native.unlock();
    const queue = &native.queue;
    const joins = owned.kind == .delta or owned.kind == .thinking;
    if (joins and queue.items.len > 0 and queue.items[queue.items.len - 1].kind == owned.kind) {
        const last = &queue.items[queue.items.len - 1];
        var buf: std.ArrayList(u8) = .empty;
        buf.items = last.a;
        buf.capacity = if (last.a_cap > 0) last.a_cap else last.a.len;
        buf.appendSlice(native.gpa, owned.a) catch |err| {
            owned.free(native.gpa);
            return err;
        };
        last.a = buf.items;
        last.a_cap = buf.capacity;
        owned.free(native.gpa);
        return;
    }
    return native.enqueue_locked(owned);
}

/// Takes the item, even on failure. The caller holds the queue lock.
fn enqueue_locked(native: *Native, item: Item) error{ OutOfMemory, QueueFull }!void {
    var owned = item;
    if (native.queue.items.len >= QUEUE_MAX - native.queue_reserved) {
        owned.free(native.gpa);
        return error.QueueFull;
    }
    native.queue.ensureUnusedCapacity(native.gpa, native.queue_reserved + 1) catch |err| {
        owned.free(native.gpa);
        return err;
    };
    native.queue.appendAssumeCapacity(owned);
    if (owned.kind == .message_end) native.boundary_event.reset();
}

// Keepwarm

/// The top-level calls that wait for a timer or the user: their round sends no pings.
const ROUND_WAITS = std.StaticStringMap(void).initComptime(.{ .{"wait"}, .{"ask_user"} });

/// The most waits of one round: its limit in slices, and some for its pings.
const PING_WAITS_MAX: u32 = @intCast(@divExact(
    Keepwarm.KEEPWARM_LIMIT_MS,
    Keepwarm.KEEPWARM_SLICE_MS,
) + 64);

/// A tool round starts: its ping timer, when the kept request may keep the cache warm.
fn ping_round_start(native: *Native, slots: []const Slot) void {
    assert(native.ping_thread == null);
    for (slots) |slot| if (ROUND_WAITS.has(slot.call.name)) return;
    if (!native.keepwarm.may_start(native.clock.wall_ms())) return;
    native.keepwarm.round = .{};
    native.ping_stop.store(false, .release);
    native.ping_wake.reset();
    native.ping_thread = std.Thread.spawn(.{}, ping_loop, .{native}) catch |err| {
        std.log.warn("agent: the keep-warm timer did not start: {t}", .{err});
        return;
    };
}

/// The round ended: the timer and a ping in flight stop. The round's pings go to the run's
/// stats and the session's usage, and a warm ping moves the cache's last use.
fn ping_round_end(native: *Native) void {
    const thread = native.ping_thread orelse return;
    native.ping_stop.store(true, .release);
    native.lock();
    if (native.ping_cut) |cut| cut.set(native.io);
    native.unlock();
    native.ping_wake.set(native.io);
    thread.join();
    native.ping_thread = null;
    const round = native.keepwarm.round;
    if (round.pings == 0 and round.errors == 0) return;
    // Only the reported cost: a ping is never priced (src/agent_core/keepwarm.odin:155-162).
    const cost = round.cost_reported;
    const stats = &native.run_stats;
    stats.pings += round.pings;
    stats.ping_errors += round.errors;
    stats.ping_input += round.usage.input;
    stats.ping_output += round.usage.output;
    stats.ping_read += round.usage.cache_read;
    stats.ping_write += round.usage.cache_write;
    stats.ping_cost += cost;
    stats.cost += cost;
    if (round.pings > 0) {
        native.cache_used_ms = @max(native.cache_used_ms, native.keepwarm.touched_ms);
    }
    native.lock();
    defer native.unlock();
    const totals = &native.totals;
    totals.input += @intCast(round.usage.input);
    totals.output += @intCast(round.usage.output);
    totals.cache_read += @intCast(round.usage.cache_read);
    totals.cache_write += @intCast(round.usage.cache_write);
    totals.cost += cost;
}

/// The round's timer: it waits for the next ping in slices, so the round's end stops it at
/// once. It ends at the round's end, a stop, an approval wait, the limit, or a failed or cold
/// ping.
fn ping_loop(native: *Native) void {
    var waits: u32 = 0;
    while (waits < PING_WAITS_MAX) : (waits += 1) {
        if (native.ping_stop.load(.acquire) or native.stopped()) return;
        const due = native.keepwarm.next_ms() orelse return;
        const left = due - native.clock.wall_ms();
        if (left > 0) {
            const slice = @min(left, Keepwarm.KEEPWARM_SLICE_MS);
            native.ping_wake.waitTimeout(native.io, .{
                .duration = .{ .raw = .fromMilliseconds(slice), .clock = .awake },
            }) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => return,
            };
            continue;
        }
        // An approval waits: the user is away, no requests on their account.
        native.lock();
        const asking = native.waiting_approval;
        native.unlock();
        if (asking) return;
        if (!native.ping_once()) return;
    }
}

/// One ping of the kept request: one output token, no retry, cut at its first usage.
/// False: the round's pings end.
fn ping_once(native: *Native) bool {
    var arena_state: std.heap.ArenaAllocator = .init(native.gpa);
    defer arena_state.deinit();
    var cut: transport.Abort = .{};
    native.lock();
    native.ping_cut = &cut;
    native.unlock();
    defer {
        native.lock();
        native.ping_cut = null;
        native.unlock();
    }
    // The round's end stores the stop before it looks for the cut: one sees the other.
    if (native.ping_stop.load(.acquire)) return false;
    var collect: Collect = .{
        .native = native,
        .arena = arena_state.allocator(),
        .stream = false,
        .cut = &cut,
    };
    const outcome = native.call_with_login(&native.kept_request, &collect, .ping, &cut);
    const now = native.clock.wall_ms();
    if (collect.usage) |got| {
        native.record_usage(got, .keepwarm, now);
    } else {
        // The round's end or the user's stop cut it: not a failed ping.
        if (native.ping_stop.load(.acquire) or native.stopped()) return false;
        const result = outcome catch return native.keepwarm.pinged(now, null);
        if (result.end) |end| if (end.status == 429) native.keepwarm.quiet(now, end.wait_ms);
    }
    return native.keepwarm.pinged(now, collect.usage);
}

/// The sink of one call: the text, the thinking, the tool calls and the usage.
const Collect = struct {
    last_request: ?types.RequestTime = null,
    native: *Native,
    arena: Allocator,
    /// The text goes to the runner as it comes.
    stream: bool,
    started: bool = false,
    text: std.ArrayList(u8) = .empty,
    partial_text: std.ArrayList([]const u8) = .empty,
    thinking: std.ArrayList(types.Block) = .empty,
    thought: std.ArrayList(u8) = .empty,
    signature: []const u8 = "",
    in_thinking: bool = false,
    compactions: std.ArrayList(types.Block) = .empty,
    compaction_text: std.ArrayList(u8) = .empty,
    compaction_sig: []const u8 = "",
    in_compaction: bool = false,
    /// The bytes of all thinking deltas.
    thinking_bytes: u64 = 0,
    calls: [CALLS_MAX]Pending = undefined,
    call_count: u8 = 0,
    calls_overflow: bool = false,
    early: bool = false,
    mismatch: bool = false,
    cut_result: ?tools_module.Result = null,
    pushed: std.ArrayList(u8) = .empty,
    usage: ?types.Usage = null,
    stop: ?types.StopReason = null,
    failure: ?[]const u8 = null,
    oom: bool = false,
    queue_full: bool = false,
    /// A ping's cut: set at its first usage. A ping is never sent again.
    cut: ?*transport.Abort = null,
    /// The `call_stats` lines of a model request; null: a ping or a summary call.
    lines: ?*CallLines = null,
    /// The stream rule that cut this answer; null: none.
    rule: ?u8 = null,
    /// True while credential rotation handles 429/quota/auth swaps before transport backoff.
    suppress_retry: bool = false,
    /// True while credential rotation buffers `retry_end` until rotation is exhausted.
    suppress_retry_events: bool = false,
    deferred_retry_end: ?types.RetryEnd = null,

    const Pending = struct {
        index: u32,
        id: []const u8,
        name: []const u8,
        args: ?[]const u8 = null,
        args_error: []const u8 = "",
        args_note: []const u8 = "",
        /// The arguments as they streamed: the streamed run's text; `args` is the checked form.
        streamed_args: []const u8 = "",
        /// The argument deltas so far, kept only for the stream rules.
        streamed: std.ArrayList(u8) = .empty,
        /// Bytes of `streamed` already emitted as live `.tool_args_delta` updates.
        emitted_args_len: usize = 0,
        /// Monotonic timestamp of the last emitted `.tool_args_delta` for throttling.
        last_delta_ns: u64 = 0,
    };

    fn answer(collect: *const Collect) error{OutOfMemory}!Answer {
        const progress = std.mem.trim(u8, collect.text.items, " \t\r\n").len > 0;
        switch (collect.stop orelse return .ended) {
            .cancelled => return .ended,
            .length => return .{ .continuation = .{ .reason = .length, .progress = progress } },
            .tool_use, .end_turn => {},
        }
        if (!try collect.complete_batch()) {
            return .{ .continuation = .{ .reason = .broken, .progress = progress } };
        }
        if (collect.call_count == 0 and !progress) {
            // An active provider or context plugin can end with no text.
            // See src/agent_core/agent_core.odin:1313,1716-1717.
            const native = collect.native;
            if (native.fold_plugins) |host| {
                if (host.owns_answer(native.config.descriptor.id)) return .{ .batch = 0 };
            }
            return .{ .continuation = .{ .reason = .empty, .progress = false } };
        }
        return .{ .batch = collect.call_count };
    }

    fn complete_batch(collect: *const Collect) error{OutOfMemory}!bool {
        if (collect.calls_overflow) return false;
        // The arguments are a JSON object already (`tool_args.check` at the call's end).
        for (collect.calls[0..collect.call_count], 0..) |call, index| {
            if (call.id.len == 0 or call.name.len == 0) return false;
            for (collect.calls[0..index]) |earlier| {
                if (std.mem.eql(u8, earlier.id, call.id)) return false;
            }
            if (call.args == null) return false;
        }
        return true;
    }

    fn sink(collect: *Collect) transport.Sink {
        return .{
            .context = collect,
            .function = receive,
            .can_retry = can_retry,
            .attempt_failed = attempt_failed,
            .attempt_again = attempt_again,
        };
    }

    /// A failed attempt that the transport sends again: its own line and request count, before
    /// the retry's event and its wait, as a request of the reference's retry loop ends.
    fn attempt_failed(
        context: *anyopaque,
        outcome: *const transport.Outcome,
        failure: types.Failure,
    ) void {
        const collect: *Collect = @ptrCast(@alignCast(context));
        const lines = collect.lines orelse return;
        const native = collect.native;
        const call = lines.call;
        if (!lines.resent) call.send_ns = lines.called_ns + outcome.body_ns;
        call.emit_at_end = native.emit_ns.load(.monotonic);
        call.first_frame_ns = outcome.first_frame_ns;
        call.first_block_ns = outcome.first_delta_ns;
        call.first_delta_ns = outcome.first_data_ns;
        call.total_ns = outcome.total_ns;
        call.status = outcome.status;
        call.body_bytes = outcome.body_bytes;
        call.set_error(failure.message);
        call.text_chars = collect.text.items.len;
        call.thinking_chars = collect.thinking_bytes;
        collect.thinking_bytes = 0;
        if (collect.usage != null) native.cache_touched(lines.sent.?.cache_long);
        _ = native.account(call, collect.usage, lines.gap_cold);
        native.run_stats.retries += 1;
        native.write_call(call);
        lines.open = false;
    }

    /// The next attempt starts after the wait: a new line from here. The same body goes
    /// again, so nothing is built, and its prefix is observed again as a new request's.
    fn attempt_again(context: *anyopaque) void {
        const collect: *Collect = @ptrCast(@alignCast(context));
        const lines = collect.lines orelse return;
        const native = collect.native;
        const now = native.clock.monotonic_ns();
        const effort = lines.call.effort;
        const why = native.observe_cache(lines.sent.?, lines.reminder, .{
            .cold = native.pin_cold_now(),
        });
        lines.call.* = .{
            .build_ns = now,
            .pre_end_ns = now,
            .prepare_end_ns = now,
            .send_ns = now,
            .emit_at_send = native.emit_ns.load(.monotonic),
            .cache_why = why.cause.name(),
            .cache_why_bytes = why.bytes,
            .effort = effort,
        };
        lines.why = why;
        lines.gap_cold = native.gap_cold_now();
        lines.resent = true;
        lines.open = true;
    }

    fn can_retry(context: *anyopaque, before_reply_loss: bool) bool {
        const collect: *Collect = @ptrCast(@alignCast(context));
        if (before_reply_loss) return collect.retryable_base();
        return collect.retryable();
    }

    fn retryable(collect: *Collect) bool {
        if (collect.suppress_retry) return false;
        return collect.retryable_base();
    }

    fn retryable_base(collect: *Collect) bool {
        // A ping is sent once.
        if (collect.cut != null) return false;
        if (collect.early) collect.cut_result = collect.cut_stream();
        return collect.cut_result == null;
    }

    fn flush_deferred_retry_end(collect: *Collect) error{ OutOfMemory, QueueFull }!void {
        const end = collect.deferred_retry_end orelse return;
        collect.deferred_retry_end = null;
        if (!collect.stream) return;
        const native = collect.native;
        var item = try Item.copy(native.gpa, .retry_end, &.{end.message});
        item.retry = .{ .end = end };
        item.retry.end.message = item.a;
        try native.push(item);
        native.wake.call();
    }

    fn stream_call(collect: *const Collect, args: []const u8) tools_module.Call {
        assert(collect.call_count > 0);
        const first = collect.calls[0];
        return .{
            .id = first.id,
            .name = CODEMODE_NAME,
            .args_json = args,
            .rewind = collect.native.rewind_tools(),
            .steered = &collect.native.steered,
            .approval = .{ .context = collect.native, .wait = nested_approval },
            .budget_inputs = collect.native.budget_inputs(),
            .takes_images = collect.native.takes_images(),
        };
    }

    fn start_stream(collect: *Collect) void {
        const native = collect.native;
        if (!collect.stream or native.config.descriptor.wire == .custom) return;
        if (collect.rule != null) return;
        if (!native.gate.allows_codemode_stream() or native.stopped()) return;
        const lines = collect.lines orelse return;
        const sent = lines.sent orelse return;
        if (!offers_revert(sent.tools)) return;
        const wire_name = collect.calls[0].name;
        // The response hook takes a complete answer, not a start event. The subscription
        // uses the same offered-name mapping here as on its wire (cm_stream.odin:82-84).
        const subscription = native.config.descriptor.auth == .subscription and
            native.config.descriptor.wire == .anthropic and native.options(.normal).provider != null;
        const name = if (subscription)
            @import("../providers/anthropic.zig").tool_name_of_request(
                .claude_code,
                sent,
                wire_name,
            )
        else
            wire_name;
        if (!std.mem.eql(u8, name, CODEMODE_NAME)) return;
        const call = collect.stream_call("");
        // The run may write as soon as it starts: its snapshot comes first, so the run's clock
        // starts after it (cm_stream.odin:110). The batch's own snapshot is then a no-op.
        native.hooks.vtable.before_writes(native.hooks.context, &.{call});
        if (!native.tools.stream(call)) return;
        collect.early = true;
        native.config.secrets_refresh.run();
    }

    fn feed_stream(collect: *Collect, bytes: []const u8) error{OutOfMemory}!void {
        try collect.pushed.appendSlice(collect.arena, bytes);
        _ = collect.native.tools.stream(collect.stream_call(bytes));
    }

    fn cut_stream(collect: *Collect) ?tools_module.Result {
        assert(collect.early);
        collect.early = false;
        const native = collect.native;
        const call = collect.stream_call("{}");
        const settle_start_ns = native.clock.monotonic_ns();
        const result = native.tools.settle_stream(collect.arena, call, &native.stop, false);
        if (collect.lines) |lines| {
            lines.call.script_ns += native.clock.monotonic_ns() -| settle_start_ns;
        }
        native.hooks.vtable.after_writes(native.hooks.context, &.{call});
        return result;
    }

    /// Keep work from a cut answer in the log and in the next request, without a resend.
    fn publish_cut_stream(collect: *Collect) TurnError!bool {
        if (collect.early) collect.cut_result = collect.cut_stream();
        const result = collect.cut_result orelse return false;
        const native = collect.native;
        const call = collect.stream_call("{}");
        var slot: Slot = .{ .call = call, .arena = .init(native.gpa) };
        defer slot.arena.deinit();
        slot.result = try mask_result(slot.arena.allocator(), result, native.config.secrets);
        try native.history.append(.{ .role = .assistant, .blocks = &.{.{ .tool_call = .{
            .id = call.id,
            .name = call.name,
            .args_json = call.args_json,
        } }} });
        collect.cut_result = null;
        try keep_stream_result(native, &slot, collect.arena);
        try native.push_tool_start(&slot, false);
        try native.push_tool_end(&slot, slot.result.text);
        if (collect.call_count > 0) collect.calls[0].emitted_args_len = 0;
        return true;
    }

    fn recover_stream(collect: *Collect, appended_answer: bool) void {
        if (collect.early) collect.cut_result = collect.cut_stream();
        if (!appended_answer) {
            _ = collect.publish_cut_stream() catch |err| {
                std.log.warn("agent: the cut script result was not kept: {t}", .{err});
            };
            collect.abort_streamed_tools("cancelled") catch |err| {
                std.log.warn("agent: pending streamed tools were not closed: {t}", .{err});
            };
            return;
        }
        const result = collect.cut_result orelse return;
        const call = collect.stream_call("{}");
        var slot: Slot = .{ .call = call, .arena = .init(collect.native.gpa), .result = result };
        defer slot.arena.deinit();
        keep_stream_result(collect.native, &slot, collect.arena) catch |err| {
            std.log.warn("agent: the streamed result was not kept: {t}", .{err});
        };
        collect.native.publish_orphan(&slot, false);
    }

    fn receive(context: *anyopaque, event: types.Event) void {
        const collect: *Collect = @ptrCast(@alignCast(context));
        if (collect.oom or collect.queue_full) return;
        collect.take(event) catch |err| switch (err) {
            error.OutOfMemory => collect.oom = true,
            error.QueueFull => collect.queue_full = true,
        };
    }

    const TOOL_ARGS_DELTA_MIN_NS: u64 = 50 * std.time.ns_per_ms;
    const TOOL_ARGS_DELTA_FLUSH_BYTES: usize = 256;

    fn maybe_push_tool_args_delta(
        collect: *Collect,
        call: *Pending,
        force: bool,
    ) error{ OutOfMemory, QueueFull }!void {
        if (collect.watched() or collect.rule != null) return;
        const pending_bytes = call.streamed.items.len - call.emitted_args_len;
        if (pending_bytes == 0) return;
        const now_ns = collect.native.clock.monotonic_ns();
        const due = force or
            call.emitted_args_len == 0 or
            pending_bytes >= TOOL_ARGS_DELTA_FLUSH_BYTES or
            now_ns -| call.last_delta_ns >= TOOL_ARGS_DELTA_MIN_NS;
        if (!due) return;
        const chunk = call.streamed.items[call.emitted_args_len..];
        var item = try Item.copy(
            collect.native.gpa,
            .tool_args_delta,
            &.{ call.id, call.name, chunk },
        );
        item.offset = call.emitted_args_len;
        try collect.native.push(item);
        call.emitted_args_len = call.streamed.items.len;
        call.last_delta_ns = now_ns;
        collect.native.wake.call();
    }

    fn abort_streamed_tools(
        collect: *Collect,
        reason: []const u8,
    ) error{ OutOfMemory, QueueFull }!void {
        var last_streamed: ?usize = null;
        for (collect.calls[0..collect.call_count], 0..) |call, index| {
            if (call.emitted_args_len > 0) last_streamed = index;
        }
        const close_index = last_streamed orelse return;
        for (collect.calls[0..collect.call_count], 0..) |*call, index| {
            if (call.emitted_args_len == 0) continue;
            var item = try Item.copy(collect.native.gpa, .tool_end, &.{ call.id, reason, "{}" });
            item.flag = true;
            if (!collect.started and index == close_index) item.tool_message_boundary = true;
            try collect.native.push(item);
            call.emitted_args_len = 0;
        }
        collect.native.wake.call();
    }

    fn take(collect: *Collect, event: types.Event) error{ OutOfMemory, QueueFull }!void {
        const arena = collect.arena;
        switch (event) {
            .text_delta => |text| {
                try collect.text.appendSlice(arena, text);
                if (!collect.stream) return;
                const native = collect.native;
                const open_message = !collect.started;
                try native.push_stream_text(.delta, text, open_message);
                if (open_message) collect.started = true;
                try collect.watch(collect.text.items, false);
            },
            .thinking_start => {
                try collect.end_compaction();
                try collect.end_thinking();
            },
            .thinking_delta => |text| {
                collect.thinking_bytes += text.len;
                collect.in_thinking = true;
                try collect.thought.appendSlice(arena, text);
                if (!collect.stream) return;
                try collect.native.push_stream_text(.thinking, text, false);
            },
            .signature => |text| {
                if (collect.in_compaction) {
                    collect.compaction_sig = try arena.dupe(u8, text);
                } else {
                    collect.in_thinking = true;
                    collect.signature = try arena.dupe(u8, text);
                }
            },
            .redacted_thinking => |data| try collect.thinking.append(
                arena,
                .{ .redacted_thinking = try arena.dupe(u8, data) },
            ),
            .compaction_start => {
                try collect.end_thinking();
                try collect.end_compaction();
                collect.in_compaction = true;
            },
            .compaction_delta => |text| {
                collect.in_compaction = true;
                try collect.compaction_text.appendSlice(arena, text);
            },
            .compaction_item => |raw_item| try collect.compactions.append(
                arena,
                .{ .compaction = .{ .content = "", .signature = try arena.dupe(u8, raw_item) } },
            ),
            .tool_start => |start| {
                if (collect.call_count == CALLS_MAX) {
                    collect.calls_overflow = true;
                    return;
                }
                collect.calls[collect.call_count] = .{
                    .index = start.index,
                    .id = try arena.dupe(u8, start.id),
                    .name = try arena.dupe(u8, start.name),
                };
                collect.call_count += 1;
                if (collect.call_count == 1) collect.start_stream();
            },
            .tool_args_delta => |delta| {
                if (collect.early and collect.calls[0].index == delta.index) {
                    try collect.feed_stream(delta.text);
                }
                if (!collect.watched() and !collect.stream) return;
                for (collect.calls[0..collect.call_count]) |*call| {
                    if (call.index != delta.index) continue;
                    try call.streamed.appendSlice(arena, delta.text);
                    if (collect.watched()) try collect.watch(call.streamed.items, true);
                    if (collect.stream and call.id.len > 0 and call.name.len > 0) {
                        try collect.maybe_push_tool_args_delta(call, false);
                    }
                }
            },
            .tool_end => |end| {
                for (collect.calls[0..collect.call_count]) |*call| {
                    if (call.index != end.index) continue;
                    if (collect.stream and call.id.len > 0 and call.name.len > 0 and
                        call.emitted_args_len > 0 and
                        call.streamed.items.len > call.emitted_args_len)
                    {
                        try collect.maybe_push_tool_args_delta(call, true);
                    }
                    call.streamed_args = try arena.dupe(u8, end.text);
                    const checked = try tool_args.check(arena, end.text);
                    call.args = checked.args;
                    call.args_error = checked.err;
                    call.args_note = checked.note;
                }
                if (collect.early and collect.calls[0].index == end.index) {
                    const sent = collect.pushed.items;
                    if (std.mem.startsWith(u8, end.text, sent)) {
                        try collect.feed_stream(end.text[sent.len..]);
                    } else collect.mismatch = true;
                }
                try collect.watch(end.text, true);
            },
            .usage => |usage| {
                collect.usage = usage;
                // A ping needs only its first usage.
                if (collect.cut) |cut| cut.set(collect.native.io);
            },
            .stop => |stop| collect.stop = stop,
            .@"error" => |failure| collect.failure = try arena.dupe(u8, failure.message),
            .retry_start => |retry| {
                try collect.end_attempt();
                if (!collect.stream) return;
                const native = collect.native;
                var item = try Item.copy(native.gpa, .retry_start, &.{retry.message});
                item.retry = .{ .start = retry };
                item.retry.start.message = item.a;
                try native.push(item);
                native.wake.call();
            },
            .retry_end => |end| if (collect.stream) {
                if (collect.suppress_retry_events and end.class == .quota) {
                    var copy = end;
                    copy.message = try arena.dupe(u8, end.message);
                    collect.deferred_retry_end = copy;
                    return;
                }
                const native = collect.native;
                var item = try Item.copy(native.gpa, .retry_end, &.{end.message});
                item.retry = .{ .end = end };
                item.retry.end.message = item.a;
                try native.push(item);
                native.wake.call();
            },
        }
    }

    /// Rules can cut this stream: an answer to the user with rules, before a cut, while no
    /// streamed script runs (a script that ran cannot be asked again).
    fn watched(collect: *const Collect) bool {
        if (!collect.stream or collect.rule != null or collect.early) return false;
        return collect.native.rules.count() > 0;
    }

    /// The end of `text` (the answer's text, or a tool call's arguments) against the rules;
    /// a match cuts the stream.
    fn watch(collect: *Collect, text: []const u8, tool: bool) error{OutOfMemory}!void {
        if (!collect.watched()) return;
        const native = collect.native;
        collect.rule = try native.rules.hit(native.gpa, text, tool) orelse return;
        native.abort_call.set(native.io);
    }

    /// Keep visible text separate from the next attempt. A stream that ran work is not retried.
    fn end_attempt(collect: *Collect) error{ OutOfMemory, QueueFull }!void {
        assert(!collect.early and collect.cut_result == null);
        const native = collect.native;
        try collect.abort_streamed_tools("retry");
        if (collect.started) {
            try collect.partial_text.append(collect.arena, collect.text.items);
            try native.push_text(.message_end, collect.text.items);
            collect.started = false;
        }
        collect.text = .empty;
        collect.thinking.clearRetainingCapacity();
        collect.thought.clearRetainingCapacity();
        collect.signature = "";
        collect.in_thinking = false;
        collect.compactions.clearRetainingCapacity();
        collect.compaction_text.clearRetainingCapacity();
        collect.compaction_sig = "";
        collect.in_compaction = false;
        collect.call_count = 0;
        collect.pushed.clearRetainingCapacity();
        collect.mismatch = false;
        collect.calls_overflow = false;
        collect.usage = null;
        collect.stop = null;
        collect.failure = null;
    }

    fn end_thinking(collect: *Collect) error{OutOfMemory}!void {
        if (!collect.in_thinking) return;
        try collect.thinking.append(collect.arena, .{ .thinking = .{ .text = try collect.arena.dupe(
            u8,
            collect.thought.items,
        ), .signature = collect.signature } });
        collect.thought.clearRetainingCapacity();
        collect.signature = "";
        collect.in_thinking = false;
    }

    fn end_compaction(collect: *Collect) error{OutOfMemory}!void {
        if (!collect.in_compaction) return;
        if (collect.compaction_sig.len > 0 or collect.compaction_text.items.len > 0) {
            try collect.compactions.append(collect.arena, .{ .compaction = .{
                .content = try collect.arena.dupe(u8, collect.compaction_text.items),
                .signature = collect.compaction_sig,
            } });
        }
        collect.compaction_text.clearRetainingCapacity();
        collect.compaction_sig = "";
        collect.in_compaction = false;
    }

    /// The answer's blocks: thinking, text, tool calls.
    fn blocks(collect: *Collect, arena: Allocator) error{OutOfMemory}![]types.Block {
        try collect.end_thinking();
        try collect.end_compaction();
        var out: std.ArrayList(types.Block) = .empty;
        for (collect.compactions.items) |block| try out.append(arena, block);
        const keep_thinking = collect.native.config.descriptor.flags.thinking_in_history;
        for (collect.thinking.items) |block| {
            const signed = block == .redacted_thinking or block.thinking.signature.len > 0;
            if (keep_thinking or signed) try out.append(arena, block);
        }
        if (collect.text.items.len > 0) try out.append(arena, .{ .text = collect.text.items });
        for (collect.calls[0..collect.call_count]) |call| {
            try out.append(
                arena,
                .{ .tool_call = .{
                    .id = call.id,
                    .name = call.name,
                    .args_json = call.args.?,
                    .args_error = call.args_error,
                    .args_note = call.args_note,
                } },
            );
        }
        return out.items;
    }
};

fn copy_approval(gpa: Allocator) !void {
    var item = try Item.copy(
        gpa,
        .approval,
        &.{
            "c1",
            "out.txt",
            "write",
            "The global policy asks: ask file.write *",
            "file.write out.txt\x00",
        },
    );
    defer item.free(gpa);
    const approval = item.output().approval;
    try std.testing.expectEqualStrings("out.txt", approval.what);
    try std.testing.expectEqualStrings("file.write out.txt\x00", approval.asked);
}

/// The tools offer codemode, whose scripts have mark{} and revert(m): the guide's C1 and C4
/// composites use them.
fn offers_revert(schemas: []const types.ToolSchema) bool {
    for (schemas) |schema| {
        if (std.mem.eql(u8, schema.name, "codemode")) return true;
    }
    return false;
}

/// Note sources whose live subagent count is the `u32` that `context` points to.
const CountSources = struct {
    fn sources(live: *u32) notes_module.Sources {
        return .{ .context = live, .vtable = &VTABLE };
    }

    const VTABLE: notes_module.Sources.VTable = .{
        .nav = notes_module.Sources.none.vtable.nav,
        .lesson = notes_module.Sources.none.vtable.lesson,
        .project = notes_module.Sources.none.vtable.project,
        .live_children = live_children,
        .status = notes_module.Sources.none.vtable.status,
        .focus = notes_module.Sources.none.vtable.focus,
    };

    fn live_children(context: *anyopaque) u32 {
        const live: *u32 = @ptrCast(@alignCast(context));
        return live.*;
    }
};

fn reference_responses_frame(
    stream: *ProviderStream,
    collect: *Collect,
    frame: []const u8,
) !void {
    try stream.begin();
    try responses_wire.parse(stream, frame);
    for (stream.events.items) |event| try collect.take(event);
}

const ResponsesMarker = struct {
    const COMMAND = "printf x >> marker";

    file: std.Io.File,
    calls: u32 = 0,

    fn catalog(marker: *ResponsesMarker) Catalog.Catalog {
        return .{ .context = marker, .vtable = &.{ .list = list, .start = start, .wait = wait } };
    }

    fn list(_: *anyopaque) []const Catalog.Tool {
        return &.{.{
            .name = "bash",
            .description = "",
            .schema_json = "{}",
            .effect = .process,
        }};
    }

    fn start(
        context: *anyopaque,
        _: []const u8,
        args_json: []const u8,
        _: Catalog.StartOptions,
        _: *const std.atomic.Value(bool),
    ) Catalog.StartError!Catalog.CallId {
        if (!std.mem.eql(u8, args_json, "{\"command\":\"" ++ COMMAND ++ "\"}"))
            return error.UnknownTool;
        const marker: *ResponsesMarker = @ptrCast(@alignCast(context));
        if (marker.calls == CALLS_MAX) return error.UnknownTool;
        const call: Catalog.CallId = @fromBackingInt(marker.calls);
        marker.calls += 1;
        return call;
    }

    fn wait(
        context: *anyopaque,
        call: Catalog.CallId,
        _: Allocator,
    ) Allocator.Error!Catalog.Result {
        const marker: *ResponsesMarker = @ptrCast(@alignCast(context));
        // Only the shell effect is replaced. Run the exact marker append in the fixture file.
        marker.file.writePositionalAll(std.testing.io, "x", @backingInt(call)) catch |err|
            return .{ .text = @errorName(err), .failed = true };
        return .{ .text = "" };
    }
};

// reference: src/agent_core/cm_stream_test.odin:52
test "agent core: Responses keeps one native stream after the repeated tool start" {
    const testing = std.testing;
    const io = testing.io;
    const gpa = testing.allocator;
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    var fixture = testing.tmpDir(.{});
    defer fixture.cleanup();
    var marker: ResponsesMarker = .{ .file = try fixture.dir.createFile(io, "marker", .{}) };
    defer marker.file.close(io);
    var tool: tools_module.codemode = .{
        .gpa = gpa,
        .io = io,
        .catalog = marker.catalog(),
        .mode = .on,
        .outcome = .{},
    };
    defer tool.deinit();
    var clock: FakeClock = .{};
    const root = try fixture.dir.realPathFileAlloc(io, ".", arena);
    var native: Native = .init(gpa, io, clock.clock(), .{
        .descriptor = &.{ .id = "fake", .base_url = "", .wire = .responses, .auth = .none },
        .model = "m",
        .session = "s1",
        .parts = .{ .cwd = root, .date = "" },
    });
    defer native.deinit();
    native.tools = tool.tools();
    const sent: types.Request = .{ .model = "m", .tools = native.tools.schemas() };
    var request_call: telemetry.Call = .{ .build_ns = 0 };
    var lines: CallLines = .{ .call = &request_call, .sent = &sent };
    var collect: Collect = .{ .native = &native, .arena = arena, .stream = true, .lines = &lines };
    var stream: ProviderStream = .init(gpa);
    defer stream.deinit();

    const args = "{\"code\":\"run{cmd='" ++ ResponsesMarker.COMMAND ++ "'}\"}";
    try reference_responses_frame(
        &stream,
        &collect,
        "{\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{" ++
            "\"type\":\"function_call\",\"call_id\":\"call_r\",\"name\":\"codemode\"," ++
            "\"arguments\":\"\"}}",
    );
    try testing.expect(collect.early);
    try testing.expectEqual(1, tool.serial);
    const CHUNK_BYTES = 7;
    var index: usize = 0;
    while (index < args.len) : (index += CHUNK_BYTES) {
        const delta = try std.json.Stringify.valueAlloc(
            arena,
            args[index..@min(index + CHUNK_BYTES, args.len)],
            .{},
        );
        try reference_responses_frame(&stream, &collect, try arena.print(
            "{{\"type\":\"response.function_call_arguments.delta\"," ++
                "\"output_index\":0,\"delta\":{s}}}",
            .{delta},
        ));
    }
    const quoted_args = try std.json.Stringify.valueAlloc(arena, args, .{});
    try reference_responses_frame(&stream, &collect, try arena.print(
        "{{\"type\":\"response.function_call_arguments.done\"," ++
            "\"output_index\":0,\"arguments\":{s}}}",
        .{quoted_args},
    ));
    try reference_responses_frame(&stream, &collect, try arena.print(
        "{{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{{" ++
            "\"type\":\"function_call\",\"call_id\":\"call_r\",\"name\":\"codemode\"," ++
            "\"arguments\":{s}}}}}",
        .{quoted_args},
    ));
    try testing.expectEqual(1, tool.serial);
    try testing.expectEqual(1, collect.call_count);
    try testing.expect(try collect.complete_batch());
    try testing.expectEqualStrings(args, collect.calls[0].streamed_args);
    const call = collect.stream_call(collect.calls[0].streamed_args);
    try testing.expectEqualStrings("call_r", call.id);
    try testing.expectEqual(null, native.tools.settle_stream(arena, call, &native.stop, true));
    const slot = &tool.streams[0];
    const run = slot.stream orelse return error.MissingStream;
    try testing.expectEqualStrings("call_r", slot.id[0..slot.id_len]);
    try testing.expectEqual(1, run.recorded_calls().len);
    const result = native.tools.run(arena, call, &native.stop);
    try testing.expect(!result.is_error);
    const bytes = try fixture.dir.readFileAlloc(io, "marker", arena, .limited(CALLS_MAX));
    try testing.expectEqualStrings("x", bytes);
}

// reference: src/agent_core/stream_args_test.odin:8
test "reference: Responses rules see each call's own argument view" {
    const testing = std.testing;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var clock: FakeClock = .{};
    var native: Native = .init(testing.allocator, testing.io, clock.clock(), .{
        .descriptor = &.{ .id = "fake", .base_url = "", .wire = .responses, .auth = .none },
        .model = "m",
        .session = "s1",
        .parts = .{ .cwd = "", .date = "" },
    });
    defer native.deinit();
    const rule_text = "---\nname: danger\nttsr: danger|dandan\nscope: tool\n---\nStop.";
    const rule = (try rules_module.parse(arena, rule_text, "danger")) orelse
        return error.MissingRule;
    try native.rules.add(testing.allocator, rule);
    var collect: Collect = .{ .native = &native, .arena = arena, .stream = true };
    var stream: ProviderStream = .init(testing.allocator);
    defer stream.deinit();
    try reference_responses_frame(
        &stream,
        &collect,
        "{\"type\":\"response.output_item.added\",\"output_index\":2," ++
            "\"item\":{\"type\":\"function_call\",\"call_id\":\"call_a\",\"name\":\"check\"," ++
            "\"arguments\":\"\"}}",
    );
    try reference_responses_frame(
        &stream,
        &collect,
        "{\"type\":\"response.output_item.added\",\"output_index\":7," ++
            "\"item\":{\"type\":\"function_call\",\"call_id\":\"call_b\",\"name\":\"read\"," ++
            "\"arguments\":\"\"}}",
    );
    try reference_responses_frame(
        &stream,
        &collect,
        "{\"type\":\"response.function_call_arguments.delta\"," ++
            "\"output_index\":2,\"delta\":\"dan\"}",
    );
    try reference_responses_frame(
        &stream,
        &collect,
        "{\"type\":\"response.function_call_arguments.delta\"," ++
            "\"output_index\":7,\"delta\":\"ger\"}",
    );
    try testing.expectEqual(null, collect.rule);
    try reference_responses_frame(
        &stream,
        &collect,
        "{\"type\":\"response.function_call_arguments.delta\"," ++
            "\"output_index\":2,\"delta\":\"ger\"}",
    );
    try testing.expectEqual(@as(?u8, 0), collect.rule);
    try testing.expect(native.abort_call.is_set());
    try reference_responses_frame(
        &stream,
        &collect,
        "{\"type\":\"response.function_call_arguments.done\",\"output_index\":2," ++
            "\"arguments\":\"danger\"}",
    );
    try testing.expectEqual(@as(?u8, 0), collect.rule);
    collect.rule = null;
    native.abort_call.rearm(testing.io);
    try reference_responses_frame(
        &stream,
        &collect,
        "{\"type\":\"response.function_call_arguments.done\",\"output_index\":7," ++
            "\"arguments\":\"danger\"}",
    );
    try testing.expectEqual(@as(?u8, 0), collect.rule);
    try testing.expect(native.abort_call.is_set());
    collect.rule = null;
    native.abort_call.rearm(testing.io);
    for (0..2) |_| {
        try reference_responses_frame(
            &stream,
            &collect,
            "{\"type\":\"response.function_call_arguments.done\",\"output_index\":7," ++
                "\"arguments\":\"dan\"}",
        );
    }
    try testing.expectEqual(null, collect.rule);
    try reference_responses_frame(
        &stream,
        &collect,
        "{\"type\":\"response.output_item.done\",\"output_index\":9," ++
            "\"item\":{\"type\":\"function_call\",\"call_id\":\"call_c\",\"name\":\"check\"," ++
            "\"arguments\":\"danger\"}}",
    );
    try testing.expectEqual(@as(?u8, 0), collect.rule);
    collect.rule = null;
    native.abort_call.rearm(testing.io);
    const tail: [rules_module.WINDOW_BYTES]u8 = @splat('x');
    try collect.watch("danger" ++ tail, true);
    try testing.expectEqual(null, collect.rule);
    try collect.take(.{ .text_delta = "dan" });
    try collect.take(.{ .text_delta = "ger" });
    try testing.expectEqualStrings("danger", collect.text.items);
    try testing.expectEqual(null, collect.rule);
    native.rules.rules.items[0].scope = .text;
    collect.text.clearRetainingCapacity();
    try collect.take(.{ .text_delta = "dan" });
    try collect.take(.{ .text_delta = "ger" });
    try testing.expectEqual(@as(?u8, 0), collect.rule);
    try testing.expect(native.abort_call.is_set());
}

const OutputFixture = struct {
    fixture: std.testing.TmpDir,
    memory: std.heap.ArenaAllocator,
    clock: FakeClock,
    harness: FixtureHarness,
    set: FixtureMcpSet,
    session: FixtureSessionCatalog,
    native: Native,

    fn init(project: *OutputFixture) !void {
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        project.fixture = std.testing.tmpDir(.{});
        errdefer project.fixture.cleanup();
        project.memory = .init(gpa);
        errdefer project.memory.deinit();
        const arena = project.memory.allocator();
        const root = try project.fixture.dir.realPathFileAlloc(io, ".", arena);
        project.clock = .{};
        const guard: FixtureGuard = .{ .kind = .passthrough, .available = false };
        const env = &.{"PATH=/usr/bin:/bin"};
        try project.harness.init(.{
            .gpa = gpa,
            .io = io,
            .clock = project.clock.clock(),
            .guard = guard,
            .profiles = &.{null},
            .root = root,
            .home = root,
            .env = env,
            .spill_dir = root,
            .bash = "/bin/bash",
            .warm = false,
        });
        errdefer project.harness.deinit();
        project.set = try .build(arena, fixture_harness_tools.of(&project.harness), &.{});
        try project.session.start(.{
            .gpa = gpa,
            .io = io,
            .clock = project.clock.clock(),
            .harness = &project.harness,
            .mcp_set = &project.set,
            .gate = .none,
            .root = root,
            .grammar_root = try std.fs.path.join(arena, &.{ root, "grammars" }),
            .env = env,
            .path_env = "/usr/bin:/bin",
            .guard = guard,
            .session = "s_test",
            .stream_mode = .off,
            .outcome = .empty,
        });
        project.native = .init(gpa, io, project.clock.clock(), .{
            .descriptor = &.{ .id = "fake", .base_url = "", .wire = .responses, .auth = .none },
            .model = "m",
            // This agent starts without loading the runtime outcome settings.
            .outcome = .empty,
            .session = "s_test",
            .parts = .{ .cwd = root, .date = "" },
            .tools_mode = .all,
        });
        project.native.tools = project.session.tools();
    }

    fn deinit(project: *OutputFixture) void {
        project.native.deinit();
        project.session.deinit();
        project.harness.deinit();
        project.memory.deinit();
        project.fixture.cleanup();
    }
};

// reference: src/agent_core/payload_test.odin:163
// The fixture adds the facts that the Zig route needs: a skill session supplies the skill
// rows and the removal note (the history holds only the conversation).
test "reference: payload dynamic rows and usage" {
    const testing = std.testing;
    const skills_module = @import("../runner/skills.zig");
    const SkillSession = @import("../runner/skill_session.zig");
    var project: OutputFixture = undefined;
    try project.init();
    defer project.deinit();
    const arena = project.memory.allocator();
    const native = &project.native;
    const io = testing.io;
    const pdf_text: [800]u8 = @splat('p');
    const web_text: [400]u8 = @splat('w');
    const summary: [1200]u8 = @splat('f');
    const result_text: [2000]u8 = @splat('r');
    try project.fixture.dir.writeFile(io, .{ .sub_path = "pdf.md", .data = &pdf_text });
    try project.fixture.dir.writeFile(io, .{ .sub_path = "web.md", .data = &web_text });
    const entries = [_]skills_module.Entry{
        .{
            .info = .{
                .name = "pdf",
                .path = try project.fixture.dir.realPathFileAlloc(io, "pdf.md", arena),
                .on = true,
            },
            .hidden = false,
            .sub = false,
        },
        .{
            .info = .{
                .name = "web",
                .path = try project.fixture.dir.realPathFileAlloc(io, "web.md", arena),
                .on = true,
            },
            .hidden = false,
            .sub = false,
        },
    };
    var session: SkillSession = .init(testing.allocator, io, &entries);
    defer session.deinit();
    native.config.skills = &session;
    defer native.config.skills = null;
    try native.history.fold(&summary, 0, &.{});
    try native.history.append_text(.user, "Synthetic task.");
    try native.history.append(.{ .role = .assistant, .blocks = &.{.{ .tool_call = .{
        .id = "c1",
        .name = "read",
        .args_json = "{}",
    } }} });
    try native.history.append(.{ .role = .user, .blocks = &.{.{ .tool_result = .{
        .call_id = "c1",
        .parts = &.{.{ .text = &result_text }},
    } }} });
    for ([_][]const u8{ "{\"load\":\"pdf\"}", "{\"load\":\"web\"}" }) |call| {
        try testing.expect(!(try session.call(arena, call)).failed);
    }
    var sent = try native.request_of(arena, try native.prefix(arena), null);
    try native.keep_payload(arena, &sent);
    const rows = native.payload.segments;
    const pdf_at = try test_payload_row(native.payload, .skill, "skill: pdf");
    const web_at = try test_payload_row(native.payload, .skill, "skill: web");
    const pdf = rows[pdf_at];
    const web = rows[web_at];
    try testing.expect(pdf.dynamic and web.dynamic);
    try testing.expect(pdf.tokens > web.tokens and web.tokens > 0);
    const fold_row = rows[try test_payload_row(native.payload, .fold, "")];
    try testing.expect(fold_row.dynamic and fold_row.tokens >= 300);
    const result_row = rows[try test_payload_row(native.payload, .tool_result, "")];
    try testing.expect(result_row.dynamic and result_row.tokens >= 500);
    _ = try test_payload_row(native.payload, .conversation, "");
    // skills sort by size inside the group
    try testing.expect(pdf_at < web_at);
    // the usage of the last request, once it reports
    try testing.expectEqual(null, native.payload.usage);
    _ = native.count(.{});
    try testing.expectEqual(null, native.payload.usage);
    _ = native.count(.{ .input = 1000, .output = 50, .cache_read = 8000, .cache_write = 200 });
    const usage = native.payload.usage orelse return error.MissingPayloadUsage;
    try testing.expectEqual(8000, usage.cache_read);
    const json = try native.agent().payload(arena);
    try testing.expect(std.mem.find(u8, json, "\"usage\":{\"known\":true,\"input\":1000," ++
        "\"output\":50,\"cacheRead\":8000,\"cacheWrite\":200}") != null);
    const pdf_row = "\"kind\":\"skill\",\"name\":\"skill: pdf\"";
    try testing.expect(std.mem.find(u8, json, pdf_row) != null);
    try testing.expect(!pdf.pending and std.mem.find(u8, json, "\"pending\":false") != null);
    // Remove: the off note joins the skill's row, which is pending until the next cache rewrite
    try testing.expect(!(try session.call(arena, "{\"drop\":\"web\"}")).failed);
    sent = try native.request_of(arena, try native.prefix(arena), null);
    try native.keep_payload(arena, &sent);
    const web_later = native.payload.segments[
        try test_payload_row(native.payload, .skill, "skill: web")
    ];
    const pdf_later = native.payload.segments[
        try test_payload_row(native.payload, .skill, "skill: pdf")
    ];
    try testing.expect(web_later.pending and !pdf_later.pending);
    try testing.expect(web_later.tokens > web.tokens);
    const later = try native.agent().payload(arena);
    try testing.expect(std.mem.find(u8, later, "\"name\":\"skill: web\",\"tokens\":") != null);
}

// The real route: tooling changes mid-session emit one notice without rewriting the pinned prefix,
// and a fold rewrite updates both the system prompt and codemode description.
test "reference: tooling mid session" {
    const testing = std.testing;
    var project: OutputFixture = undefined;
    try project.init();
    defer project.deinit();
    const arena = project.memory.allocator();
    const native = &project.native;

    const FakeSource = struct {
        covered: bool = false,
        fn block(ctx: *anyopaque, a: Allocator) Allocator.Error![]const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (!self.covered) return "";
            return a.dupe(u8, tooling_module.OPEN ++
                "Tree-sitter covers .hs: outline, symbols, callers, refs and region " ++
                "work on these files.\n" ++
                tooling_module.CLOSE);
        }
        fn source(self: *@This()) tooling_module.Source {
            return .{ .context = self, .block = block };
        }
    };
    var fake: FakeSource = .{};
    try native.set_tooling_block("");
    try project.session.describe(.{ .form = .main });
    native.set_tooling_source(fake.source());
    try native.history.append_text(.user, "Synthetic task.");
    const prepare = struct {
        const Prepared = struct { system: []const u8, codemode: []const u8 };
        fn run(subject: *Native, scratch: Allocator) !Prepared {
            try subject.tooling_recheck(scratch);
            const pin = try subject.prefix(scratch);
            try subject.tooling_notice(scratch, pin);
            const sent = try subject.request_of(scratch, pin, null);
            var codemode: []const u8 = "";
            for (sent.tools) |tool| {
                if (std.mem.eql(u8, tool.name, CODEMODE_NAME)) codemode = tool.description;
            }
            return .{
                .system = try std.mem.concat(scratch, u8, &.{ sent.system.head, sent.system.tail }),
                .codemode = try scratch.dupe(u8, codemode),
            };
        }
    }.run;
    const notices = struct {
        fn count(subject: *Native) usize {
            var total: usize = 0;
            for (subject.history.items()) |message| for (message.blocks) |block| {
                if (block == .text and std.mem.startsWith(u8, block.text, "[ymir tooling]"))
                    total += 1;
            };
            return total;
        }
    }.count;
    const first = try prepare(native, arena);
    try testing.expect(std.mem.find(u8, first.system, "<code_tooling>") == null);
    const ts_line = @import("../codemode/description.zig").TS_LINE;
    try testing.expect(std.mem.find(u8, first.codemode, ts_line) == null);
    try testing.expectEqual(0, notices(native));

    fake.covered = true;
    project.clock.advance_ns(tooling_module.RECHECK_NS);
    const second = try prepare(native, arena);
    try testing.expectEqual(null, native.pin_why);
    try testing.expectEqualStrings(first.system, second.system);
    try testing.expectEqualStrings(first.codemode, second.codemode);
    try testing.expectEqual(1, notices(native));
    const last = native.history.items()[native.history.items().len - 1];
    const text = for (last.blocks) |block| {
        if (block == .text and std.mem.startsWith(u8, block.text, "[ymir tooling]"))
            break block.text;
    } else "";
    try testing.expect(std.mem.find(u8, text, "Tree-sitter covers .hs:") != null);
    _ = try prepare(native, arena);
    try testing.expectEqual(1, notices(native));

    native.rewrite = .fold;
    const folded = try prepare(native, arena);
    try testing.expectEqual(.rewrite, native.pin_why);
    try testing.expect(std.mem.find(u8, folded.system, "Tree-sitter covers .hs:") != null);
    // The tool description holds no tooling line: only the system text changes.
    try testing.expectEqualStrings(first.codemode, folded.codemode);
    _ = try prepare(native, arena);
    try testing.expectEqual(1, notices(native));

    fake.covered = false;
    project.clock.advance_ns(tooling_module.RECHECK_NS);
    _ = try prepare(native, arena);
    try testing.expectEqual(2, notices(native));
    _ = try prepare(native, arena);
    try testing.expectEqual(2, notices(native));
}

/// Runs one call as the model's answer and returns its result, as the history keeps it.
fn test_output_call(
    native: *Native,
    name: []const u8,
    args: []const u8,
    id: []const u8,
) !types.ToolResult {
    try native.history.append(.{ .role = .assistant, .blocks = &.{.{ .tool_call = .{
        .id = id,
        .name = name,
        .args_json = args,
    } }} });
    _ = try native.run_batch();
    const messages = native.history.items();
    const last = messages[messages.len - 1];
    if (last.blocks.len != 1 or last.blocks[0] != .tool_result) return error.MissingResult;
    return last.blocks[0].tool_result;
}

fn test_spill_path(preview: []const u8) ?[]const u8 {
    const head = "; whole output: ";
    const start = (std.mem.find(u8, preview, head) orelse return null) + head.len;
    const end = std.mem.find(u8, preview[start..], " — read/grep it]") orelse return null;
    return preview[start..][0..end];
}

// reference: src/agent_core/codemode_output_test.odin:192
test "reference: codemode output native recovery and outbound projection" {
    const testing = std.testing;
    const cap = @import("../harness/cap.zig");
    for ([_]bool{ false, true }) |fails| {
        var project: OutputFixture = undefined;
        try project.init();
        defer project.deinit();
        const arena = project.memory.allocator();
        const native = &project.native;
        const io = testing.io;
        try project.fixture.dir.writeFile(io, .{
            .sub_path = "child.txt",
            .data = "CHILD_ONLY_NATIVE_OUTPUT_8451\n",
        });
        // The parent marker is computed, not present in the source/history. The child marker
        // exists only in its file and live child result event.
        const base =
            \\local raw=read{path='child.txt'}; assert(#raw>0)
            \\text(string.char(80,65,82,69,78,84,95,80,82,69,86,73,69,87,95,56,52,53,49))
            \\for i=1,2000 do text('ROW '..i..' '..string.rep('界',20)) end
            \\text('SYNTHETIC OUTPUT END')
        ;
        const code = if (fails) base ++ "\nerror('SYNTHETIC ERROR TAIL')" else base;
        const args = try std.json.Stringify.valueAlloc(arena, .{
            .language = "lua",
            .code = code,
        }, .{});
        const result = try test_output_call(native, AgentTool.NAME, args, "output-parent");
        try testing.expectEqual(1, result.parts.len);
        const preview = result.parts[0].text;
        errdefer std.debug.print("preview: {s}\n", .{preview});
        try testing.expectEqual(fails, result.is_error);
        // No nested read result enters history.
        try testing.expectEqual(2, native.history.items().len);
        var nested_starts: usize = 0;
        var child_frames: usize = 0;
        // A nested call's items carry the parent's id: the start in `d`, the end in its own
        // id ("output-parent/1").
        for (native.queue.items) |*item| switch (item.kind) {
            .tool_start => if (item.d.len > 0) {
                nested_starts += 1;
            },
            .tool_end => if (std.mem.startsWith(u8, item.a, "output-parent/")) {
                child_frames += 1;
            },
            else => {},
        };
        try testing.expectEqual(1, nested_starts);
        try testing.expect(child_frames > 0);
        try testing.expect(std.unicode.utf8ValidateSlice(preview));
        // The default 200K window gets the large limit.
        try testing.expect(preview.len > cap.CAP);
        try testing.expect(preview.len <= cap.LARGE_OUT_MAX + 1024);
        try testing.expect(std.mem.find(u8, preview, "bytes cut") != null);
        const tail = if (fails) "SYNTHETIC ERROR TAIL" else "SYNTHETIC OUTPUT END";
        try testing.expect(std.mem.find(u8, preview, tail) != null);
        const path = test_spill_path(preview) orelse return error.MissingSpill;
        const raw = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited);
        try testing.expect(raw.len > cap.LARGE_OUT_MAX and std.unicode.utf8ValidateSlice(raw));
        try testing.expectEqual(40000, std.mem.count(u8, raw, "界"));
        const metadata = try std.json.parseFromSliceLeaky(struct {
            code_bytes: usize,
            output_bytes: usize,
            preview_bytes: usize,
            output_complete: bool,
        }, arena, result.details, .{ .ignore_unknown_fields = true });
        try testing.expectEqual(code.len, metadata.code_bytes);
        try testing.expectEqual(raw.len, metadata.output_bytes);
        try testing.expectEqual(preview.len, metadata.preview_bytes);
        try testing.expect(!metadata.output_complete);
        // This is the actual prepared provider body, not an observation from a model.
        const projected = try fold.pair_calls(arena, try native.context_view(arena, true));
        var projected_bytes: usize = 0;
        for (projected) |message| for (message.blocks) |block| {
            if (block != .tool_result) continue;
            try testing.expectEqualStrings("output-parent", block.tool_result.call_id);
            for (block.tool_result.parts) |part| {
                if (part == .text) projected_bytes += part.text.len;
            }
        };
        try testing.expectEqual(preview.len, projected_bytes);
        const body = try excerpt_request_body(native, arena);
        try testing.expectEqual(0, std.mem.count(u8, body, "code_bytes"));
        try testing.expectEqual(1, std.mem.count(u8, body, "PARENT_PREVIEW_8451"));
        try testing.expectEqual(0, std.mem.count(u8, body, "CHILD_ONLY_NATIVE_OUTPUT_8451"));
        try testing.expectEqual(1, std.mem.count(u8, body, "\"type\":\"tool_result\""));
        try testing.expect(body.len <= cap.LARGE_OUT_MAX + args.len + 4096);
        // Recover every raw line through bounded production read calls. Strip only read's
        // framing (the page head, numbered rows), not content or UTF-8 bytes.
        var recovered: std.ArrayList(u8) = .empty;
        const ends_line = std.mem.endsWith(u8, raw, "\n");
        const lines = std.mem.count(u8, raw, "\n") + @intFromBool(!ends_line);
        var offset: usize = 1;
        while (offset <= lines) : (offset += 200) {
            const page = try test_output_call(native, "read", try arena.print(
                "{{\"path\":{f},\"offset\":{d},\"limit\":200}}",
                .{ std.json.fmt(path, .{}), offset },
            ), try arena.print("recover-{d}", .{offset}));
            const page_text = page.parts[0].text;
            errdefer std.debug.print("page: {s}\n", .{page_text});
            try testing.expect(!page.is_error);
            try testing.expect(page_text.len < 16_384);
            var shown: usize = 0;
            var rows = std.mem.splitScalar(u8, page_text, '\n');
            while (rows.next()) |line| {
                const tab = std.mem.findScalar(u8, line, '\t') orelse continue;
                // the page head and notes are not raw file content
                if (!std.mem.startsWith(u8, line, "  ")) continue;
                if (shown == 0) try testing.expect(std.mem.startsWith(
                    u8,
                    line,
                    try arena.print("  {d}#", .{offset}),
                ));
                try recovered.appendSlice(arena, line[tab + 1 ..]);
                try recovered.append(arena, '\n');
                shown += 1;
            }
            try testing.expectEqual(@min(200, lines - offset + 1), shown);
        }
        var got = recovered.items;
        if (!ends_line and got.len > 0) got = got[0 .. got.len - 1];
        try testing.expectEqualStrings(raw, got);
        const grep = try test_output_call(native, "grep", try arena.print(
            "{{\"path\":{f},\"pattern\":\"ROW 317 \"}}",
            .{std.json.fmt(path, .{})},
        ), "recover-grep");
        try testing.expect(!grep.is_error);
        try testing.expect(std.mem.find(u8, grep.parts[0].text, "ROW 317 ") != null);
        // Stale recovery paths fail. No hidden universal store supplies content.
        try std.Io.Dir.cwd().deleteFile(io, path);
        const missing = try test_output_call(native, "read", try arena.print(
            "{{\"path\":{f},\"offset\":1,\"limit\":2}}",
            .{std.json.fmt(path, .{})},
        ), "recover-stale");
        try testing.expect(missing.is_error);
        try testing.expect(std.mem.find(u8, missing.parts[0].text, "ROW 317 ") == null);
    }
}

fn test_payload_row(
    last: payload_module.Last,
    kind: payload_module.Kind,
    name: []const u8,
) error{MissingPayloadRow}!usize {
    for (last.segments, 0..) |row, index| {
        if (row.kind == kind and std.mem.eql(u8, row.name, name)) return index;
    }
    return error.MissingPayloadRow;
}

// reference: src/agent_core/codemode_output_test.odin:341
test "reference: a selected excerpt stays small in the provider request" {
    const testing = std.testing;
    var project: OutputFixture = undefined;
    try project.init();
    defer project.deinit();
    const arena = project.memory.allocator();
    const native = &project.native;
    const lines_max = 80;
    const filler: [120]u8 = @splat('x');
    var data: std.ArrayList(u8) = .empty;
    for (0..lines_max) |index| {
        try data.appendSlice(arena, if (index == 40)
            "KEEP compact summary\n"
        else
            "BULK_ONLY_9163 " ++ filler ++ "\n");
    }
    try project.fixture.dir.writeFile(testing.io, .{
        .sub_path = "context.txt",
        .data = data.items,
    });
    const code = "local r=read{path=\"context.txt\",offset=1,limit=80}; " ++
        "for line in string.lines(r) do if string.find(line,\"KEEP\",1,true)" ++
        " then text(line) end end";
    const input = .{ .language = "lua", .code = code };
    const args = try std.json.Stringify.valueAlloc(arena, input, .{});
    try native.history.append(.{ .role = .assistant, .blocks = &.{.{ .tool_call = .{
        .id = "selected-excerpt",
        .name = AgentTool.NAME,
        .args_json = args,
    } }} });
    _ = try native.run_batch();
    const messages = native.history.items();
    try testing.expectEqual(2, messages.len);
    try testing.expectEqual(1, messages[1].blocks.len);
    const block = messages[1].blocks[0];
    try testing.expectEqual(.tool_result, std.meta.activeTag(block));
    const result = block.tool_result;
    try testing.expect(!result.is_error);
    try testing.expectEqual(1, result.parts.len);
    const part = result.parts[0];
    try testing.expectEqual(.text, std.meta.activeTag(part));
    const preview = part.text;
    errdefer std.debug.print("Excerpt: {s}\n", .{preview});
    try testing.expect(std.mem.find(u8, preview, "KEEP compact summary") != null);
    try testing.expect(preview.len < 128);
    var nested_starts: usize = 0;
    for (native.queue.items) |*item| {
        if (item.kind == .tool_start and item.d.len > 0) nested_starts += 1;
    }
    try testing.expectEqual(1, nested_starts);
    const metadata = try std.json.parseFromSliceLeaky(
        struct { code_bytes: usize, output_bytes: usize, output_complete: bool },
        arena,
        result.details,
        .{ .ignore_unknown_fields = true },
    );
    try testing.expectEqual(code.len, metadata.code_bytes);
    try testing.expectEqual(preview.len, metadata.output_bytes);
    try testing.expect(metadata.output_complete);
    const body = try excerpt_request_body(native, arena);
    try testing.expect(std.mem.find(u8, body, "BULK_ONLY_9163") == null);
    try testing.expect(std.mem.find(u8, body, "code_bytes") == null);

    // Copy the saved result before resetting history; the tool result borrows history storage.
    const injected = try arena.print("{s}\n{s}", .{ preview, result.details });
    const id = try arena.dupe(u8, result.call_id);
    try native.history.truncate(1);
    try native.history.append(.{ .role = .user, .blocks = &.{.{ .tool_result = .{
        .call_id = id,
        .parts = &.{.{ .text = injected }},
    } }} });
    const injected_body = try excerpt_request_body(native, arena);
    try testing.expect(std.mem.find(u8, injected_body, "code_bytes") != null);
}

fn excerpt_request_body(native: *Native, arena: Allocator) ![]const u8 {
    const sent: types.Request = .{
        .model = "claude-sonnet-4-6",
        .messages = try fold.pair_calls(arena, try native.context_view(arena, true)),
    };
    var out: std.Io.Writer.Allocating = .init(arena);
    const target = types.Producer.from_parts("claude-subscription", sent.model);
    try anthropic_wire.build_body(&out.writer, arena, &sent, .claude_code, target, .empty);
    return out.written();
}

const RewindFixtureCatalog = struct {
    fn list(_: *anyopaque) []const Catalog.Tool {
        return &.{};
    }

    fn start(
        _: *anyopaque,
        _: []const u8,
        _: []const u8,
        _: Catalog.StartOptions,
        _: *const std.atomic.Value(bool),
    ) Catalog.StartError!Catalog.CallId {
        return error.UnknownTool;
    }

    fn wait(_: *anyopaque, _: Catalog.CallId, _: Allocator) error{OutOfMemory}!Catalog.Result {
        unreachable; // Native dispatch never admitted an underlying tool.
    }
};

fn reference_rewind_script(native: *Native, arena: Allocator, code: []const u8) !void {
    var codemode: AgentTool = .{
        .gpa = native.gpa,
        .io = native.io,
        .catalog = .{ .context = native, .vtable = &.{
            .list = RewindFixtureCatalog.list,
            .start = RewindFixtureCatalog.start,
            .wait = RewindFixtureCatalog.wait,
        } },
        .mode = .off,
    };
    defer codemode.deinit();
    const args = try std.json.Stringify.valueAlloc(arena, .{
        .language = "lua",
        .code = code,
    }, .{});
    const result = codemode.tools().run(arena, .{
        .id = "p673",
        .name = CODEMODE_NAME,
        .args_json = args,
        .rewind = native.rewind_tools(),
    }, &native.stop);
    errdefer std.debug.print("{s}\n", .{result.text});
    try std.testing.expect(!result.is_error);
}

fn reference_rewind_result(history: *History, text: []const u8) !void {
    try history.append(.{ .role = .user, .blocks = &.{.{ .tool_result = .{
        .call_id = "",
        .parts = &.{.{ .text = text }},
    } }} });
}

// reference: src/agent_core/lua_owner_test.odin:97
test "reference: Lua checkpoint and rewind apply after the batch" {
    const testing = std.testing;
    var fixture = testing.tmpDir(.{});
    defer fixture.cleanup();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const root = try fixture.dir.realPathFileAlloc(testing.io, ".", arena);
    var clock: FakeClock = .{};
    var native: Native = .init(testing.allocator, testing.io, clock.clock(), .{
        .descriptor = &.{ .id = "fake", .base_url = "", .wire = .chat, .auth = .none },
        .model = "m",
        .session = "s1",
        .parts = .{ .cwd = root, .date = "" },
    });
    defer native.deinit();
    try native.history.append_text(.user, "find the bug");
    try reference_rewind_script(&native, arena, "return checkpoint{goal=\"where is it\"}");
    try native.history.append_text(.assistant, "codemode call");
    try reference_rewind_result(&native.history, "checkpoint set");
    try native.rewind_after();
    try testing.expectEqual(rewind_module.Mark{ .at = 3 }, native.rewind.mark);
    const exploration_steps = 6;
    for (0..exploration_steps) |index| {
        if (index % 2 == 0) {
            try native.history.append_text(.assistant, "a long exploration step");
        } else {
            try reference_rewind_result(&native.history, "a long exploration step");
        }
    }
    const report = "bug at parse.odin:42";
    try reference_rewind_script(&native, arena, "return rewind{report=\"" ++ report ++ "\"}");
    try testing.expectEqualStrings(report, native.rewind.report.items);
    try testing.expectEqual(9, native.history.items().len);
    try native.rewind_after();
    const messages = native.history.items();
    try testing.expectEqual(4, messages.len);
    try testing.expect(std.mem.find(u8, messages[3].blocks[0].text, report) != null);
    try testing.expectEqual(rewind_module.Mark.none, native.rewind.mark);
}

// reference: src/agent_core/run_order_test.odin:14
test "reference: a sibling edit runs before codemode and the read" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture = testing.tmpDir(.{});
    defer fixture.cleanup();
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    const root = try fixture.dir.realPathFileAlloc(io, ".", arena);
    try fixture.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "before\n" });
    var clock: FakeClock = .{};
    var native_tools: FixtureHarness = undefined;
    const guard: FixtureGuard = .{
        .kind = .passthrough,
        .available = false,
    };
    const env = &.{"PATH=/usr/bin:/bin"};
    try native_tools.init(.{
        .gpa = gpa,
        .io = io,
        .clock = clock.clock(),
        .guard = guard,
        .profiles = &.{null},
        .root = root,
        .home = root,
        .env = env,
        .spill_dir = root,
        .bash = "/bin/bash",
        .warm = false,
    });
    defer native_tools.deinit();
    var set = try FixtureMcpSet.build(
        arena,
        fixture_harness_tools.of(&native_tools),
        &.{},
    );
    var tools: FixtureSessionCatalog = undefined;
    try tools.start(.{
        .gpa = gpa,
        .io = io,
        .clock = clock.clock(),
        .harness = &native_tools,
        .mcp_set = &set,
        .gate = .none,
        .root = root,
        .grammar_root = try std.fs.path.join(arena, &.{ root, "grammars" }),
        .env = env,
        .path_env = "/usr/bin:/bin",
        .guard = guard,
        .session = "s_test",
        .stream_mode = .off,
    });
    defer tools.deinit();
    var native: Native = .init(gpa, io, clock.clock(), .{
        .descriptor = &.{ .id = "fake", .base_url = "", .wire = .chat, .auth = .none },
        .model = "m",
        .session = "s_test",
        .parts = .{ .cwd = root, .date = "" },
        .tools_mode = .all,
    });
    defer native.deinit();
    native.tools = tools.tools();
    const calls = [_]types.Block{
        .{ .tool_call = .{
            .id = "e1",
            .name = "edit",
            .args_json = "{\"path\":\"a.txt\",\"old\":\"before\",\"new\":\"after\"}",
        } },
        .{ .tool_call = .{
            .id = "c1",
            .name = "codemode",
            .args_json = "{\"code\":\"return run{cmd='cat a.txt'}\"}",
        } },
        .{ .tool_call = .{
            .id = "r1",
            .name = "read",
            .args_json = "{\"path\":\"a.txt\"}",
        } },
    };
    try native.history.append(.{ .role = .assistant, .blocks = &calls });
    _ = try native.run_batch();
    const messages = native.history.items();
    const results = messages[messages.len - 1].blocks;
    const script = try reference_batch_result(results, "c1");
    errdefer std.debug.print("codemode result: {s}\n", .{script});
    try testing.expect(std.mem.find(u8, script, "after") != null);
    try testing.expect(std.mem.find(u8, script, "before") == null);
    try testing.expectEqual(3, results.len);
    const edit = try reference_batch_result(results, "e1");
    const read = try reference_batch_result(results, "r1");
    errdefer std.debug.print("edit result: {s}\nread result: {s}\n", .{ edit, read });
    try testing.expect(std.mem.find(u8, edit, "after\n") == null);
    try testing.expect(std.mem.find(u8, read, "1\tafter") != null);
}

fn reference_batch_result(blocks: []const types.Block, id: []const u8) ![]const u8 {
    for (blocks) |block| {
        if (block != .tool_result) continue;
        const result = block.tool_result;
        if (!std.mem.eql(u8, result.call_id, id)) continue;
        if (result.parts.len == 0) return error.EmptyToolResult;
        if (result.parts[0] != .text) return error.WrongResultKind;
        return result.parts[0].text;
    }
    return error.MissingToolResult;
}

test "agent core: the 1 h cache: on with a live subagent, kept until a fold, a rewind or cold" {
    var live: u32 = 0;
    const children = CountSources.sources(&live);
    var facts: LongFacts = .{
        .wire = .anthropic,
        .oracle = false,
        .long = false,
        .cold = false,
        .generation = .{ 0, 0 },
        .long_generation = .{ 0, 0 },
    };
    // No subagent.
    try std.testing.expect(!long_due(facts, children));
    // A live subagent: 1 h.
    live = 1;
    try std.testing.expect(long_due(facts, children));
    // OpenAI keeps its own cache an hour.
    var responses = facts;
    responses.wire = .responses;
    try std.testing.expect(!long_due(responses, children));
    // The subagent ended: a switch now would rewrite the cache.
    facts.long = true;
    live = 0;
    try std.testing.expect(long_due(facts, children));
    // A fold rewrites it anyway: back to 5 min.
    facts.generation[0] += 1;
    try std.testing.expect(!long_due(facts, children));
    // A rewind does too.
    facts.long_generation = facts.generation;
    try std.testing.expect(long_due(facts, children));
    facts.generation[1] += 1;
    try std.testing.expect(!long_due(facts, children));
    // Cold: back to 5 min.
    facts.long_generation = facts.generation;
    facts.cold = true;
    try std.testing.expect(!long_due(facts, children));
    // An oracle answers once: never 1 h.
    facts.cold = false;
    facts.oracle = true;
    live = 1;
    try std.testing.expect(!long_due(facts, children));
}

test "agent core: the guide composites C1 and C4 are on when the tools offer codemode" {
    const bash: types.ToolSchema = .{ .name = "bash", .description = "", .schema = "{}" };
    const script: types.ToolSchema = .{ .name = "codemode", .description = "", .schema = "{}" };
    // With codemode the scripts have mark{} and revert(m).
    try std.testing.expect(offers_revert(&.{ bash, script }));
    // Without it the loose line shows.
    try std.testing.expect(!offers_revert(&.{bash}));
}

test "agent core: an approval item copies its five texts and frees them when a copy fails" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, copy_approval, .{});
}

const HeldReads = struct {
    const COUNT = 4;
    const WAIT: std.Io.Timeout = .{
        .duration = .{ .raw = .fromSeconds(2), .clock = .awake },
    };

    started: std.atomic.Value(u32) = .init(0),
    released: std.atomic.Value(u32) = .init(0),
    all_reading: std.Io.Event = .unset,
    scout_started: std.Io.Event = .unset,

    fn run(
        context: *anyopaque,
        _: Allocator,
        call: tools_module.Call,
        _: *const std.atomic.Value(bool),
    ) tools_module.Result {
        const held: *HeldReads = @ptrCast(@alignCast(context));
        const Tool = enum { read, scout };
        switch (std.meta.stringToEnum(Tool, call.name) orelse unreachable) {
            .read => {
                if (held.started.fetchAdd(1, .monotonic) + 1 == COUNT)
                    held.all_reading.set(std.testing.io);
                held.scout_started.waitTimeout(std.testing.io, WAIT) catch
                    return .{ .text = "Scout did not start", .is_error = true };
                _ = held.released.fetchAdd(1, .monotonic);
            },
            .scout => {
                held.all_reading.waitTimeout(std.testing.io, WAIT) catch
                    return .{ .text = "not all reads started", .is_error = true };
                held.scout_started.set(std.testing.io);
            },
        }
        return .{ .text = "" };
    }
};

// no reference test: git grep -nE 'scout.*(batch|lane)|run_batch' -- 'src/*_test.odin'
// The Free jobs in src/harness/exec.odin:164–175 must not wait for another Free job.
test "agent core: Scout starts while four reads are held" {
    const read: types.Block = .{ .tool_call = .{
        .id = "read-1",
        .name = "read",
        .args_json = "{\"path\":\"seen.txt\"}",
    } };
    var calls: [HeldReads.COUNT + 1]types.Block = @splat(read);
    for (calls[0..HeldReads.COUNT], [_][]const u8{ "1", "2", "3", "4" }) |*call, id|
        call.tool_call.id = id;
    calls[HeldReads.COUNT] = .{ .tool_call = .{
        .id = "s",
        .name = "scout",
        .args_json =
        \\{"path":".","queries":[{"id":"h","op":"occurrences","pattern":"HITWORD"}]}
        ,
    } };
    var clock: @import("../clock.zig").FakeClock = .{};
    const gpa = std.testing.allocator;
    var native: Native = .init(gpa, std.testing.io, clock.clock(), BatchFault.config);
    defer native.deinit();
    var held: HeldReads = .{};
    native.tools = .{ .context = &held, .vtable = &.{
        .schemas = BatchFault.schemas,
        .lane = BatchFault.lane,
        .run = HeldReads.run,
    } };
    try BatchFault.seed(&native, &calls);
    _ = try native.run_batch();
    try std.testing.expectEqual(HeldReads.COUNT, held.released.load(.monotonic));
}

const BatchFault = struct {
    const descriptor: Descriptor = .{
        .id = "fake",
        .base_url = "http://127.0.0.1",
        .auth = .bearer,
        .wire = .chat,
    };
    const config: Config = .{
        .descriptor = &descriptor,
        .model = "m",
        .session = "s_test",
        .parts = .{ .cwd = "/p", .date = "2026-11-21" },
        .outcome = .{},
    };

    edits: u32 = 0,
    runs: std.atomic.Value(u32) = .init(0),
    failing: ?std.testing.FailingAllocator = null,

    fn run(
        context: *anyopaque,
        arena: Allocator,
        call: tools_module.Call,
        _: *const std.atomic.Value(bool),
    ) tools_module.Result {
        const fixture: *BatchFault = @ptrCast(@alignCast(context));
        _ = fixture.runs.fetchAdd(1, .monotonic);
        switch (catalog.kind_of(call.name) orelse return .{ .text = "unknown" }) {
            .edit => {
                const text = arena.dupe(u8, "edited") catch return .{ .text = "not edited" };
                fixture.edits += 1;
                if (fixture.failing) |*gpa| gpa.fail_index = gpa.alloc_index;
                return .{ .text = text };
            },
            .bash, .powershell => return .{ .text = "(no output)" },
            .read, .write, .grep, .find, .ls => return .{ .text = "" },
        }
    }

    const tools: Tools.VTable = .{
        .schemas = schemas,
        .lane = lane,
        .run = run,
    };

    fn schemas(_: *anyopaque) []const types.ToolSchema {
        return &catalog.SCHEMAS;
    }

    fn lane(_: *anyopaque, kind: catalog.Kind) tools_module.Lane {
        return catalog.lane_of(kind);
    }

    fn seed(native: *Native, blocks: []const types.Block) TurnError!void {
        native.sent_tools_mode = .all;
        try native.history.append(.{ .role = .assistant, .blocks = blocks });
    }
};

// no reference test: git grep -n -E 'waits_for|run_batch' -- 'src/harness/*_test.odin'
// A task that cannot start must not introduce the waits forbidden by exec.odin:67–77.
test "agent core: a batch spawn failure runs no calls" {
    const calls: []const types.Block = &.{
        .{ .tool_call = .{ .id = "b", .name = "bash", .args_json = "{}" } },
        .{ .tool_call = .{ .id = "r", .name = "read", .args_json = "{}" } },
        .{ .tool_call = .{ .id = "e", .name = "edit", .args_json = "{}" } },
    };
    for ([_]usize{ 0, 1 }) |available| {
        var io: std.Io.Threaded = .init(std.testing.allocator, .{
            .concurrent_limit = .limited(available),
        });
        defer io.deinit();
        var clock: @import("../clock.zig").FakeClock = .{};
        const gpa = std.testing.allocator;
        var native: Native = .init(gpa, io.io(), clock.clock(), BatchFault.config);
        defer native.deinit();
        var fixture: BatchFault = .{};
        native.tools = .{ .context = &fixture, .vtable = &BatchFault.tools };
        try BatchFault.seed(&native, calls);
        const result = native.run_batch();
        try std.testing.expectEqual(0, fixture.runs.load(.monotonic));
        try std.testing.expectError(error.ConcurrencyUnavailable, result);
    }
}

// no reference test: git grep -nE 'run_batch|Refused' -- 'src/*_test.odin'
// The existing gate fixture supplies the refusal; subagent availability must not replace it.
test "agent core: a denied read needs no subagent to publish its refusal" {
    const Deny = struct {
        const TEXT = "Blocked by the test probe";

        fn check(_: ?*anyopaque, _: seam.ToolCall) seam.GateResult {
            return .{ .deny = TEXT };
        }
    };
    const calls: []const types.Block = &.{.{ .tool_call = .{
        .id = "r",
        .name = "read",
        .args_json = "{\"path\":\"a.zig\"}",
    } }};
    var io: std.Io.Threaded = .init(std.testing.allocator, .{
        .concurrent_limit = .limited(0),
    });
    defer io.deinit();
    var clock: @import("../clock.zig").FakeClock = .{};
    var native: Native = .init(std.testing.allocator, io.io(), clock.clock(), BatchFault.config);
    defer native.deinit();
    var fixture: BatchFault = .{};
    native.tools = .{ .context = &fixture, .vtable = &BatchFault.tools };
    native.gate = .{ .check_fn = Deny.check };
    try BatchFault.seed(&native, calls);
    _ = try native.run_batch();
    try std.testing.expectEqual(0, fixture.runs.load(.monotonic));
    try std.testing.expectEqual(2, native.history.items().len);
    const result = native.history.items()[1].blocks[0].tool_result;
    try std.testing.expectEqualStrings(Deny.TEXT, result.parts[0].text);
    native.running = true;
    const wire = native.agent();
    for (0..2) |_| {
        const start = wire.next() orelse return error.TestUnexpectedResult;
        try std.testing.expect(start == .tool_start);
    }
    const end = wire.next() orelse return error.TestUnexpectedResult;
    try std.testing.expect(end == .tool_end);
    try std.testing.expectEqualStrings("r", end.tool_end.call_id);
    try std.testing.expectEqualStrings(Deny.TEXT, end.tool_end.output);
    try std.testing.expect(end.tool_end.is_error);
}

// no reference test: git grep -nE 'run_batch|Refused' -- 'src/*_test.odin'
// End order after the batch joins: src/agent_core/agent_core.odin:2313–2373.
test "agent core: a mixed batch spawn failure keeps the settled refusal" {
    const Gate = struct {
        const DENIED_ID = "denied";
        const REFUSAL = "Blocked by the test probe";

        fn check(_: ?*anyopaque, call: seam.ToolCall) seam.GateResult {
            if (std.mem.eql(u8, call.id, DENIED_ID)) return .{ .deny = REFUSAL };
            return .allow;
        }
    };
    const calls: []const types.Block = &.{
        .{ .tool_call = .{ .id = "r1", .name = "read", .args_json = "{}" } },
        .{ .tool_call = .{ .id = "r2", .name = "read", .args_json = "{}" } },
        .{ .tool_call = .{ .id = Gate.DENIED_ID, .name = "read", .args_json = "{}" } },
        .{ .tool_call = .{ .id = "r3", .name = "read", .args_json = "{}" } },
        .{ .tool_call = .{ .id = "r4", .name = "read", .args_json = "{}" } },
        .{ .tool_call = .{ .id = "s", .name = "scout", .args_json = "{}" } },
    };
    const gpa = std.testing.allocator;
    var io: std.Io.Threaded = .init(gpa, .{ .concurrent_limit = .limited(4) });
    defer io.deinit();
    var clock: @import("../clock.zig").FakeClock = .{};
    var native: Native = .init(gpa, io.io(), clock.clock(), BatchFault.config);
    defer native.deinit();
    var fixture: BatchFault = .{};
    native.tools = .{ .context = &fixture, .vtable = &BatchFault.tools };
    native.gate = .{ .check_fn = Gate.check };
    try BatchFault.seed(&native, calls);

    try std.testing.expectError(error.ConcurrencyUnavailable, native.run_batch());
    try std.testing.expectEqual(0, fixture.runs.load(.monotonic));
    try native.push_turn_failure("the tool batch could not start");
    native.running = true;
    const wire = native.agent();
    for (0..2 * calls.len) |_| {
        const start = wire.next() orelse return error.TestUnexpectedResult;
        try std.testing.expect(start == .tool_start);
    }
    const results = if (native.history.items().len == 2) native.history.items()[1].blocks else &.{};
    for (calls, 0..) |block, index| {
        const end = wire.next() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(.tool_end, std.meta.activeTag(end));
        const id = block.tool_call.id;
        try std.testing.expectEqualStrings(id, end.tool_end.call_id);
        const expected = if (std.mem.eql(u8, id, Gate.DENIED_ID))
            Gate.REFUSAL
        else
            History.NOT_STARTED;
        try std.testing.expectEqualStrings(expected, end.tool_end.output);
        try std.testing.expect(end.tool_end.is_error);
        try std.testing.expectEqual(calls.len, results.len);
        try std.testing.expect(results[index] == .tool_result);
        const result = results[index].tool_result;
        try std.testing.expectEqualStrings(id, result.call_id);
        try std.testing.expectEqualStrings(expected, result.parts[0].text);
        try std.testing.expect(result.is_error);
    }
    const failure = wire.next() orelse return error.TestUnexpectedResult;
    try std.testing.expect(failure == .failure);
}

// no reference test: git grep -n -E 'waits_for|run_batch' -- 'src/harness/*_test.odin'
// The failing allocator rejects every allocation after the edit's result is made.
test "agent core: an allocation failure keeps the completed edit result and end" {
    const calls: []const types.Block = &.{
        .{ .tool_call = .{ .id = "b", .name = "bash", .args_json = "{}" } },
        .{ .tool_call = .{ .id = "e", .name = "edit", .args_json = "{}" } },
    };
    var clock: @import("../clock.zig").FakeClock = .{};
    var fixture: BatchFault = .{ .failing = .init(std.testing.allocator, .{}) };
    const gpa = if (fixture.failing) |*failing| failing.allocator() else unreachable;
    var native: Native = .init(gpa, std.testing.io, clock.clock(), BatchFault.config);
    defer native.deinit();
    native.tools = .{ .context = &fixture, .vtable = &BatchFault.tools };
    try BatchFault.seed(&native, calls);
    try std.testing.expectError(error.OutOfMemory, native.run_batch());
    try std.testing.expectEqual(1, fixture.edits);
    try std.testing.expectEqual(2, fixture.runs.load(.monotonic));
    try std.testing.expect(fixture.failing.?.has_induced_failure);
    try std.testing.expectEqual(2, native.history.items().len);
    const results = native.history.items()[1].blocks;
    try std.testing.expectEqual(calls.len, results.len);
    try std.testing.expectEqualStrings("e", results[1].tool_result.call_id);
    try std.testing.expectEqualStrings("edited", results[1].tool_result.parts[0].text);
    try std.testing.expect(!results[1].tool_result.is_error);
    try native.push_turn_failure("the agent ran out of memory");
    native.running = true;
    const wire = native.agent();
    for (0..2 * calls.len) |_| {
        const start = wire.next() orelse return error.TestUnexpectedResult;
        try std.testing.expect(start == .tool_start);
    }
    for (results) |block| {
        const end = wire.next() orelse return error.TestUnexpectedResult;
        try std.testing.expect(end == .tool_end);
        try std.testing.expectEqualStrings(block.tool_result.call_id, end.tool_end.call_id);
        try std.testing.expectEqualStrings(block.tool_result.parts[0].text, end.tool_end.output);
        try std.testing.expect(!end.tool_end.is_error);
    }
    const failure = wire.next() orelse return error.TestUnexpectedResult;
    try std.testing.expect(failure == .failure);
    try std.testing.expectEqualStrings("the agent ran out of memory", failure.failure.text);
}

// no reference test: git grep -nE 'nested.*(patch|edit)|run_pending' -- 'src/*_test.odin'
// Edit fixture: src/agent_lines/nested_diff_test.odin:22. The live edit builds its hunk
// with the header and line endings from src/harness/tools.odin:1094–1123.
test "agent core: a history copy failure keeps the nested edit patch in the End" {
    const Harness = @import("../harness/harness.zig");
    const Script = @import("../codemode/catalog.zig");
    const Edit = struct {
        fn list(_: *anyopaque) []const Script.Tool {
            const edit = catalog.TOOLS[@backingInt(catalog.Kind.edit)];
            return &.{.{
                .name = edit.name,
                .description = edit.description,
                .schema_json = edit.schema_json,
                .effect = .write,
                .fields = edit.fields,
                .path_scoped = true,
                .strict = true,
            }};
        }

        fn start(
            context: *anyopaque,
            name: []const u8,
            args: []const u8,
            start_options: Script.StartOptions,
            stop: *const std.atomic.Value(bool),
        ) Script.StartError!Script.CallId {
            const harness: *Harness = @ptrCast(@alignCast(context));
            const tools = harness.tool_catalog();
            const id = tools.start_with(name, args, start_options, stop) catch |err|
                switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.UnknownTool, error.TooManyCalls => return error.UnknownTool,
                };
            return @fromBackingInt(@backingInt(id));
        }

        fn wait(
            context: *anyopaque,
            id: Script.CallId,
            arena: Allocator,
        ) Allocator.Error!Script.Result {
            const harness: *Harness = @ptrCast(@alignCast(context));
            const result = try harness.tool_catalog().wait(@fromBackingInt(@backingInt(id)), arena);
            return .{
                .text = result.text,
                .details_json = result.details_json,
                .wire_details = result.wire_details,
                .failed = result.failed,
            };
        }
    };
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.writeFile(io, .{ .sub_path = "owned.txt", .data = "old\n" });
    var clock: @import("../clock.zig").FakeClock = .{};
    var shell: Harness = undefined;
    try shell.init(.{
        .gpa = gpa,
        .io = io,
        .clock = clock.clock(),
        .guard = .{ .kind = .passthrough, .available = false },
        .profiles = &.{null},
        .root = root,
        .env = &.{"PATH=/usr/bin:/bin"},
        .spill_dir = try std.fs.path.join(arena, &.{ root, "spill" }),
        .bash = "/bin/bash",
    });
    defer shell.deinit();
    var script: tools_module.codemode = .{
        .gpa = gpa,
        .io = io,
        .catalog = .{ .context = &shell, .vtable = &.{
            .list = Edit.list,
            .start = Edit.start,
            .wait = Edit.wait,
        } },
        .mode = .off,
        .outcome = .{},
    };
    defer script.deinit();
    var config = BatchFault.config;
    config.parts.cwd = root;
    var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = 0 });
    var native: Native = .init(gpa, io, clock.clock(), config);
    defer native.deinit();
    native.tools = script.tools();
    native.history.arena = .init(failing.allocator());
    // The provider answer is already owned by the caller. The first history-arena
    // allocation will be the finished result copy, not the assistant message.
    const args_note = "The answer assembler kept an argument note.";
    try native.history.messages.append(gpa, .{ .role = .assistant, .blocks = &.{
        .{ .tool_call = .{
            .id = "root/with/slashes",
            .name = "codemode",
            .args_json =
            \\{"code":"edit{path='owned.txt', line=1, replace='new'}"}
            ,
            .args_note = args_note,
        } },
    } });
    try std.testing.expectError(error.OutOfMemory, native.run_batch());
    try std.testing.expect(failing.has_induced_failure);
    const file_bytes_max = 64;
    try std.testing.expectEqualStrings("new\n", try tmp.dir.readFileAlloc(
        io,
        "owned.txt",
        arena,
        .limited(file_bytes_max),
    ));
    try std.testing.expectEqual(2, native.history.items().len);
    const result = native.history.items()[1].blocks[0].tool_result;
    try std.testing.expect(!result.is_error);
    try std.testing.expectEqual(1, result.script_calls);
    native.running = true;
    const wire = native.agent();
    const events_max = 8;
    const end = for (0..events_max) |_| {
        const event = wire.next() orelse return error.TestUnexpectedResult;
        if (event == .tool_end) {
            if (std.mem.eql(u8, event.tool_end.call_id, result.call_id)) {
                try std.testing.expect(!event.tool_end.is_error);
                break event.tool_end;
            }
        }
    } else return error.TestUnexpectedResult;
    const details = end.details;
    const field = "\"nestedCalls\":";
    const start = std.mem.find(u8, details, field) orelse return error.TestUnexpectedResult;
    const nested = details[start + field.len ..];
    const expected =
        \\{"calls":[{"arguments":{"path":"owned.txt"},
    ++
        \\"details":{"patch":"@@ -1,1 +1,1 @@\n-old\n+new\n"},
    ++
        \\"id":"root/with/slashes/1","name":"edit","status":"ok"}],
    ++
        \\"complete":true,"omitted":0}}
    ;
    try std.testing.expectEqualStrings(expected, nested);
    // Both Ends contain the same patch. Only the prepared End has the argument note.
    const note_line = "\n" ++ args_note;
    try std.testing.expect(std.mem.find(u8, result.parts[0].text, note_line) == null);
    try std.testing.expect(std.mem.find(u8, end.output, note_line) != null);
    const next = wire.next() orelse return error.TestUnexpectedResult;
    try std.testing.expect(next == .pending);
}

const RETENTION_DESCRIPTOR: Descriptor = .{
    .id = "fake",
    .base_url = "http://127.0.0.1",
    .auth = .bearer,
    .wire = .chat,
};

fn retention_test_agent(clock: Clock) Native {
    return .init(std.testing.allocator, std.testing.io, clock, .{
        .descriptor = &RETENTION_DESCRIPTOR,
        .model = "m",
        .session = "s_test",
        .parts = .{ .cwd = "/p", .date = "2026-11-21" },
    });
}

const RetentionRunFixture = struct {
    const codemode = @import("../codemode/codemode.zig");
    const api = @import("../codemode/catalog.zig");
    const EDIT: codemode.Tool = .{
        .name = "edit",
        .description = "",
        .schema_json = "{}",
        .effect = .write,
    };
    cancel: std.atomic.Value(bool) = .init(false),
    stop_after_edit: bool,

    fn list(_: *anyopaque) []const codemode.Tool {
        return &.{EDIT};
    }

    fn start(
        _: *anyopaque,
        name: []const u8,
        _: []const u8,
        _: api.StartOptions,
        _: *const std.atomic.Value(bool),
    ) api.StartError!api.CallId {
        if (catalog.kind_of(name) != .edit) return error.UnknownTool;
        return @fromBackingInt(0);
    }

    fn wait(_: *anyopaque, _: api.CallId, _: Allocator) Allocator.Error!codemode.Result {
        return .{
            .text = "child output",
            .details_json = "{\"patch\":\"exact earlier success\"}",
        };
    }

    fn started(_: *anyopaque, _: u32, _: []const u8, _: []const u8) void {}

    fn ended(
        context: *anyopaque,
        _: u32,
        _: []const u8,
        _: []const u8,
        _: []const u8,
        _: bool,
    ) void {
        const fixture: *RetentionRunFixture = @ptrCast(@alignCast(context));
        if (fixture.stop_after_edit) fixture.cancel.store(true, .release);
    }
};

// reference: src/agent_core/codemode_retention_test.odin:258
test "codemode retention: keeps an earlier patch after failure and cancel" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    var clock: @import("../clock.zig").FakeClock = .{};
    var native = retention_test_agent(clock.clock());
    defer native.deinit();
    for ([_]bool{ false, true }) |stop| {
        var fixture: RetentionRunFixture = .{ .stop_after_edit = stop };
        const call = "edit{path=\"a\",line=1,replace=\"b\"}; ";
        const script = if (stop)
            call ++ "while true do end"
        else
            call ++ "error(\"later failure\")";
        const result = try RetentionRunFixture.codemode.run(gpa, arena, .{
            .context = &fixture,
            .vtable = &.{
                .list = RetentionRunFixture.list,
                .start = RetentionRunFixture.start,
                .wait = RetentionRunFixture.wait,
            },
        }, script, .{
            .stop = &fixture.cancel,
            .parent_call_id = "p",
            .observer = .{
                .context = &fixture,
                .started = RetentionRunFixture.started,
                .ended = RetentionRunFixture.ended,
            },
        });
        var slot: Slot = .{
            .arena = .init(gpa),
            .call = .{ .id = "p", .name = "codemode", .args_json = "" },
            .result = .{
                .text = result.text,
                .details = try result.patch_coverage.append_to(
                    arena,
                    "p",
                    result.text,
                    result.details_json,
                    result.failed,
                ),
                .nested = result.nested,
                .is_error = result.failed,
            },
        };
        defer slot.arena.deinit();
        try push_tool_end(&native, &slot, result.text);
        try testing.expectEqual(1, native.queue.items.len);
        const end = native.queue.items[0].output().tool_end;
        try testing.expect(end.is_error);
        const exact_patch = "\"patch\":\"exact earlier success\"";
        try testing.expect(std.mem.find(u8, end.details, exact_patch) != null);
        try testing.expect(std.mem.find(u8, end.details, "\"complete\":true") != null);
        const message = if (stop) "cancelled" else "later failure";
        try testing.expect(std.mem.find(u8, end.output, message) != null);
        native.clear_queue();
    }
}

test "agent G26: stream deltas coalesce without redundant wakes and preserve boundaries" {
    const testing = std.testing;
    var project: OutputFixture = undefined;
    try project.init();
    defer project.deinit();

    const Counter = struct {
        wakes: std.atomic.Value(u32) = .init(0),
        fn wake(ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            _ = self.wakes.fetchAdd(1, .monotonic);
        }
    };
    var counter: Counter = .{};
    const native = &project.native;
    native.wake = .{ .context = &counter, .function = Counter.wake };
    native.running = true;

    var collect_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer collect_arena.deinit();
    var collect: Collect = .{
        .native = native,
        .arena = collect_arena.allocator(),
        .stream = true,
    };

    // Contiguous text deltas coalesce into one queue item with one wake.
    for ([_][]const u8{ "hel", "lo", " ", "wo", "rld", "!" }) |chunk| {
        try collect.take(.{ .text_delta = chunk });
    }
    try testing.expectEqual(@as(u32, 1), counter.wakes.load(.monotonic));
    try testing.expectEqual(@as(usize, 2), native.queue.items.len);
    try testing.expectEqual(Kind.message_start, native.queue.items[0].kind);
    try testing.expectEqual(Kind.delta, native.queue.items[1].kind);
    try testing.expectEqualStrings("hello world!", native.queue.items[1].a);

    // Thinking deltas form a distinct boundary and coalesce with one additional wake.
    for ([_][]const u8{ "step", " ", "1" }) |chunk| {
        try collect.take(.{ .thinking_delta = chunk });
    }
    try testing.expectEqual(@as(u32, 2), counter.wakes.load(.monotonic));
    try testing.expectEqual(@as(usize, 3), native.queue.items.len);
    try testing.expectEqual(Kind.thinking, native.queue.items[2].kind);
    try testing.expectEqualStrings("step 1", native.queue.items[2].a);

    // Resumed text deltas start a new delta item after the thinking boundary.
    for ([_][]const u8{ " next", " part" }) |chunk| {
        try collect.take(.{ .text_delta = chunk });
    }
    try testing.expectEqual(@as(u32, 3), counter.wakes.load(.monotonic));
    try testing.expectEqual(@as(usize, 4), native.queue.items.len);
    try testing.expectEqual(Kind.delta, native.queue.items[3].kind);
    try testing.expectEqualStrings(" next part", native.queue.items[3].a);

    // Drain through vt_next to verify exact ordering and leak-free cleanup.
    try testing.expect(vt_next(native).? == .message_start);
    try testing.expectEqualStrings("hello world!", vt_next(native).?.delta);
    try testing.expectEqualStrings("step 1", vt_next(native).?.thinking);
    try testing.expectEqualStrings(" next part", vt_next(native).?.delta);
    try testing.expect(vt_next(native).? == .pending);
    if (native.current) |*item| item.free(native.gpa);
    native.current = null;
    native.running = false;
}

test "agent G17: request arena retains steady capacity and shrinks oversized outliers" {
    const testing = std.testing;
    var project: OutputFixture = undefined;
    try project.init();
    defer project.deinit();
    const native = &project.native;

    // Steady-state allocation (< 4 MiB) is retained across reset.
    const steady = try native.request_arena.allocator().alloc(u8, 128 * 1024);
    @memset(steady, 0x5a);
    _ = native.request_arena.reset(.{ .retain_with_limit = REQUEST_ARENA_RETAIN_BYTES_MAX });
    const retained = native.request_arena.queryCapacity();
    try testing.expect(retained >= 128 * 1024);
    try testing.expect(retained <= REQUEST_ARENA_RETAIN_BYTES_MAX);

    // Oversized outlier (> 4 MiB) releases excess pages back to the allocator.
    const outlier = try native.request_arena.allocator().alloc(
        u8,
        REQUEST_ARENA_RETAIN_BYTES_MAX + 512 * 1024,
    );
    @memset(outlier, 0xa5);
    _ = native.request_arena.reset(.{ .retain_with_limit = REQUEST_ARENA_RETAIN_BYTES_MAX });
    try testing.expect(native.request_arena.queryCapacity() <= REQUEST_ARENA_RETAIN_BYTES_MAX);
}

test "agent H30: deferred tooling census runs off startup and populates on first request" {
    const testing = std.testing;
    var project: OutputFixture = undefined;
    try project.init();
    defer project.deinit();
    const io = testing.io;
    const arena = project.memory.allocator();
    const root = project.harness.context.root;
    const native = &project.native;

    try project.fixture.dir.writeFile(io, .{ .sub_path = "main.zig", .data = "const x = 1;\n" });
    for ([_][]const []const u8{
        &.{ "git", "-C", root, "init", "-q" },
        &.{ "git", "-C", root, "add", "main.zig" },
    }) |argv| {
        const run = try std.process.run(arena, io, .{ .argv = argv });
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, run.term);
    }

    // Start census asynchronously and wire source without blocking on tooling_block.
    try project.session.start_tooling_census(root);
    native.set_tooling_source(project.session.tooling_source());
    try testing.expect(native.tooling_checked_ns == null);

    // First tooling_recheck awaits/reads the cached census even at monotonic time 0.
    try native.tooling_recheck(arena);
    try testing.expect(native.tooling_checked_ns != null);
    try testing.expect(native.tooling_has_block);
    const block = try project.session.tooling_block(arena, root);
    try testing.expect(std.mem.find(u8, block, ".zig") != null);
}

test "agent H30: slow git census does not block startup and deinit cancels cleanly" {
    const testing = std.testing;
    var project: OutputFixture = undefined;
    try project.init();
    const io = testing.io;
    const arena = project.memory.allocator();

    // Fake slow git binary in a temporary PATH directory.
    try project.fixture.dir.createDirPath(io, "slow_bin");
    try project.fixture.dir.writeFile(io, .{
        .sub_path = "slow_bin/git",
        .data = "#!/bin/sh\nsleep 5\n",
    });
    const root = project.harness.context.root;
    const fake_git = try std.fs.path.join(arena, &.{ root, "slow_bin", "git" });
    const fake_git_z = try std.posix.toPosixPath(fake_git);
    try testing.expectEqual(@as(c_int, 0), std.c.chmod(&fake_git_z, 0o755));
    const path_env = try std.fmt.allocPrint(arena, "PATH={s}/slow_bin:/usr/bin:/bin", .{root});
    const slow_env = [_][]const u8{path_env};
    project.session.check.env = &slow_env;

    var clock = @import("../clock.zig").SystemClock.init(io);
    const started_ns = clock.clock().monotonic_ns();
    try project.session.start_tooling_census(root);
    const elapsed_ms = (clock.clock().monotonic_ns() -| started_ns) / std.time.ns_per_ms;
    // Startup wiring returned without waiting for the 5-second git process.
    try testing.expect(elapsed_ms < 2000);

    // Immediate teardown cancels the running census and frees everything without leaks.
    project.deinit();
}

test "agent: batch_needs_guide_print ensures print for multi-call batches with codemode" {
    const testing = std.testing;
    const make_slot = struct {
        fn s(name: []const u8) Slot {
            return .{
                .call = .{ .id = "c", .name = name, .args_json = "{}" },
                .arena = .init(testing.allocator),
                .allowed = true,
            };
        }
    }.s;
    const single_cm = [_]Slot{make_slot("codemode")};
    try testing.expect(!batch_needs_guide_print(&single_cm, true));
    try testing.expect(batch_needs_guide_print(&single_cm, false));
    const single_read = [_]Slot{make_slot("read")};
    try testing.expect(!batch_needs_guide_print(&single_read, true));
    try testing.expect(!batch_needs_guide_print(&single_read, false));
    const multi_read = [_]Slot{ make_slot("read"), make_slot("grep") };
    try testing.expect(!batch_needs_guide_print(&multi_read, true));
    const cm_and_read = [_]Slot{ make_slot("codemode"), make_slot("read") };
    try testing.expect(batch_needs_guide_print(&cm_and_read, true));
    const two_cm = [_]Slot{ make_slot("codemode"), make_slot("codemode") };
    try testing.expect(batch_needs_guide_print(&two_cm, true));
    const direct_bash = [_]Slot{make_slot("bash")};
    try testing.expect(batch_needs_guide_print(&direct_bash, true));
}

test "agent: resume keeps pinned system tail stable and mid-session tool deltas use inline-tools" {
    const testing = std.testing;
    var project: OutputFixture = undefined;
    try project.init();
    defer project.deinit();
    const arena = project.memory.allocator();
    const native = &project.native;

    // 1. Seed a stored pin (simulating session resume with an earlier policy/tooling tail).
    const base_tools = [_]types.ToolSchema{.{
        .name = "read",
        .description = "Read a file",
        .schema = "{\"type\":\"object\",\"properties\":" ++
            "{\"path\":{\"type\":\"string\"}},\"required\":[\"path\"]}",
    }};
    const parts = native.config.parts;
    var tail: Writer.Allocating = .init(arena);
    try prompt.write_tail(&tail.writer, parts);
    const old_policy = "\n<security_policy>\ndeny exec rm *\n</security_policy>\n";
    const new_policy = "\n<security_policy>\ndeny exec curl *\n</security_policy>\n";
    var saved_pin = try prompt.Pin.of(testing.allocator, .{
        .model = "claude-opus-5-5",
        .thinking = "",
        .user = prompt.user_digest(parts),
        .parts = prompt.user_parts_of(parts),
        .head = native.config.head,
        .tail = tail.written(),
        .tools = &base_tools,
        .preferred = false,
        .policy = old_policy,
        .tooling = "",
    });
    defer saved_pin.deinit();
    var rec: Writer.Allocating = .init(arena);
    try saved_pin.write_record(&rec.writer);
    const Store = struct {
        val: []const u8,
        fn get(ctx: ?*anyopaque, gpa: Allocator, _: []const u8) ?[]u8 {
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            return gpa.dupe(u8, s.val) catch null;
        }
    };
    var store: Store = .{ .val = rec.written() };
    native.pins = .{ .context = &store, .get_fn = Store.get };
    native.config.model = "claude-opus-5-5";
    native.config.descriptor = @import("../providers/descriptor.zig").find("anthropic").?;

    // Offline policy changed before resume, and tool catalog added `db_query`.
    const updated_tools = [_]types.ToolSchema{
        base_tools[0],
        .{
            .name = "db_query",
            .description = "Query DB",
            .schema = "{\"type\":\"object\",\"properties\":" ++
                "{\"sql\":{\"type\":\"string\"}},\"required\":[\"sql\"]}",
        },
    };
    const DynTools = struct {
        list: []const types.ToolSchema,
        fn schemas(ctx: *anyopaque) []const types.ToolSchema {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            return s.list;
        }
        fn lane(_: *anyopaque, _: @import("../harness/catalog.zig").Kind) tools_module.Lane {
            return .read;
        }
        fn run(
            _: *anyopaque,
            _: Allocator,
            _: tools_module.Call,
            _: *const std.atomic.Value(bool),
        ) tools_module.Result {
            return .{ .text = "ok" };
        }
        const vt: Tools.VTable = .{ .schemas = schemas, .lane = lane, .run = run };
    };
    var dyn: DynTools = .{ .list = &updated_tools };
    native.tools = .{ .context = &dyn, .vtable = &DynTools.vt };
    native.set_policy_block(new_policy);
    try native.history.append_text(.user, "Continue work.");

    const pin = try native.prefix(arena);
    // Neither policy change nor tool addition broke the pin on Claude Opus 5.5!
    try testing.expectEqual(@as(?prompt.Why, null), native.pin_why);
    try native.policy_notice(arena);
    try native.inline_tools_notice(arena, pin);
    const req = try native.request_of(arena, pin, null);

    // 3.1: system.tail stays frozen at old_policy, while new_policy arrived as an inline notice.
    try testing.expect(std.mem.find(u8, req.system.tail, "deny exec rm *") != null);
    try testing.expect(std.mem.find(u8, req.system.tail, "deny exec curl *") == null);

    // 3.2: top-level tools stayed frozen at [read], while db_query went out
    // as a mid_system tool_addition.
    try testing.expectEqual(@as(usize, 1), req.tools.len);
    try testing.expectEqualStrings("read", req.tools[0].name);
    var saw_policy_notice = false;
    var saw_tool_addition = false;
    for (req.messages) |m| {
        for (m.blocks) |b| {
            if (b == .text and std.mem.find(u8, b.text, "deny exec curl *") != null)
                saw_policy_notice = true;
            if (m.mid_system and b == .tool_addition and
                std.mem.eql(u8, b.tool_addition.name, "db_query"))
                saw_tool_addition = true;
        }
    }
    try testing.expect(saw_policy_notice);
    try testing.expect(saw_tool_addition);
}

test "agent: Collect throttles and flushes live tool_args_delta before tool_end" {
    const testing = std.testing;
    var project: OutputFixture = undefined;
    try project.init();
    defer project.deinit();
    const arena = project.memory.allocator();
    const native = &project.native;

    var collect: Collect = .{
        .native = native,
        .arena = arena,
        .stream = true,
    };

    try collect.take(.{ .tool_start = .{ .index = 0, .id = "call_1", .name = "edit" } });
    // First small delta emits immediately without opening a premature assistant message.
    try collect.take(.{ .tool_args_delta = .{ .index = 0, .text = "{\"path\":\"a.zig\"," } });
    // Tiny follow-up within the throttle window is buffered instead of flooding the queue.
    try collect.take(.{ .tool_args_delta = .{ .index = 0, .text = "\"replace\":\"x\"" } });
    try testing.expectEqual(@as(usize, 1), native.queue.items.len);

    // Final tool_end flushes the buffered tail.
    try collect.take(.{ .tool_end = .{
        .index = 0,
        .text = "{\"path\":\"a.zig\",\"replace\":\"x\"}",
    } });
    try testing.expectEqual(@as(usize, 2), native.queue.items.len);

    const first = native.queue.items[0].output();
    try testing.expect(first == .tool_args_delta);
    try testing.expectEqualStrings("call_1", first.tool_args_delta.call_id);
    try testing.expectEqualStrings("edit", first.tool_args_delta.name);
    try testing.expectEqual(@as(usize, 0), first.tool_args_delta.offset);
    try testing.expectEqualStrings("{\"path\":\"a.zig\",", first.tool_args_delta.text);

    const second = native.queue.items[1].output();
    try testing.expect(second == .tool_args_delta);
    try testing.expectEqual(@as(usize, "{\"path\":\"a.zig\",".len), second.tool_args_delta.offset);
    try testing.expectEqualStrings("\"replace\":\"x\"", second.tool_args_delta.text);

    // Mid-stream retry (end_attempt) closes pending streamed tool calls cleanly.
    try collect.end_attempt();
    try testing.expectEqual(@as(usize, 3), native.queue.items.len);
    const aborted = native.queue.items[2].output();
    try testing.expect(aborted == .tool_end);
    try testing.expectEqualStrings("call_1", aborted.tool_end.call_id);
    try testing.expect(aborted.tool_end.is_error);
    try testing.expect(aborted.tool_end.closes_message);
}
