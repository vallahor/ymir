//! Layer 4 (session engine): wire-agnostic turn state machine, warm start, held prompt and steer
//! queues, codemode-only permission enforcement, run-time tool conformance checks, 2 s cancel
//! timeout, crash recovery with steer warnings, resume/handoff restart, usage/context accounting,
//! L2 tool result preference, Ymir conversation record (4,000-byte result clip), rules block
//! placement, and normalized session API events.
//!
//! Layer 4 knows no product directly: product differences enter only through `Descriptor` (L0)
//! and the `WireAdapter` vtable (L3). All execution stays single-threaded on the runner's event
//! loop.

const Session = @This();

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const agent_fold = @import("../agent/fold.zig");
const descriptor = @import("descriptor.zig");
const Descriptor = descriptor.Descriptor;
const wire = @import("wire.zig");
const StreamJsonAdapter = @import("wire_stream_json.zig");
const AcpAdapter = @import("wire_acp.zig");
const CodexAdapter = @import("wire_codex.zig");

/// Maximum time to wait for `turn_end` after sending `cancel`
/// before stopping the child (spec 3.5 rule 5).
pub const CANCEL_TIMEOUT_MS: u64 = 2_000;
/// Maximum bytes kept per tool result in Ymir's conversation record (spec 3.5 rule 10).
pub const RECORD_RESULT_MAX_BYTES: usize = 4_000;
/// Prompt text treated as a direct quota query (no rules block or handoff prepended).
pub const USAGE_PROMPT = "/usage";
/// Safe byte cap for a single compaction or restart handoff payload across all external backends
/// (shared with `agent/fold.NOTE_MAX_BYTES`, leaving generous headroom for rules and user prompts).
pub const HANDOFF_MAX_BYTES: usize = agent_fold.NOTE_MAX_BYTES;
/// Safe total byte cap across handoff + `rules_block` + user text blocks in one backend prompt.
pub const PROMPT_SAFE_BYTES: usize = 128 * 1024;
/// Heading placed before the newest verbatim entries of Ymir's record.
pub const RECENT_HEAD =
    "## Recent conversation (verbatim, oldest first; continue from its end)\n\n";

/// Returns the hard byte cap for compaction and restart handoffs on `wire_kind`.
pub fn handoff_max_bytes(wire_kind: descriptor.Wire) usize {
    return switch (wire_kind) {
        .acp, .stream_json, .codex_app_server => HANDOFF_MAX_BYTES,
    };
}

/// Returns the safe total byte ceiling across handoff, rules, and user text blocks on `wire_kind`.
pub fn prompt_safe_bytes(wire_kind: descriptor.Wire) usize {
    return switch (wire_kind) {
        .acp, .stream_json, .codex_app_server => PROMPT_SAFE_BYTES,
    };
}

/// Closed set of session engine states (spec 3.5).
pub const State = enum {
    idle,
    starting,
    ready,
    in_turn,
    cancelling,
    folding,
    dead,
};

pub const MessageRole = enum {
    user,
    assistant,
};

pub const DeltaKind = enum {
    text,
    thinking,
};

pub const NoticeLevel = enum {
    info,
    warning,
    @"error",
};

pub const CompactionReason = enum {
    threshold,
    manual,
};

pub const Stats = struct {
    /// Descriptor id (`claude-code`, `antigravity`).
    provider: []const u8 = "",
    model: []const u8 = "",
    input: u64 = 0,
    output: u64 = 0,
    cache_read: u64 = 0,
    cache_write: u64 = 0,
    thought: u64 = 0,
    cost: f64 = 0,
    context_used: u64 = 0,
    context_size: u64 = 0,
};

pub const SessionStateView = struct {
    state: State,
    provider: []const u8,
    model: []const u8,
    session_id: []const u8,
    streaming: bool,
    context_used: u64,
    context_size: u64,
};

pub const SessionEvent = union(enum) {
    agent_start,
    request_start,
    message_start: struct {
        role: MessageRole,
        text: []const u8 = "",
    },
    message_delta: struct {
        kind: DeltaKind,
        delta: []const u8,
    },
    message_end: struct {
        role: MessageRole,
        text: []const u8,
        thinking: []const u8 = "",
        stop: wire.TurnStop = .end_turn,
        error_message: []const u8 = "",
    },
    /// Per-call completion boundary from the wire (stream-json `message_stop` or ACP prompt split).
    model_call_end: struct {
        stop: wire.MessageStop,
        model: []const u8 = "",
        usage: ?wire.UsageEvent = null,
        ttft_ms: ?i64 = null,
    },
    /// Raw usage report from the wire with exact per-field reported flags.
    turn_usage: wire.UsageEvent,
    tool_execution_start: struct {
        call_id: []const u8,
        name: []const u8,
        args: []const u8,
    },
    tool_execution_end: struct {
        call_id: []const u8,
        name: []const u8,
        text: []const u8,
        is_error: bool,
    },
    agent_end,
    agent_settled: struct {
        aborted: bool,
        stop: wire.TurnStop = .end_turn,
    },
    compaction_start: struct {
        reason: CompactionReason,
    },
    compaction_end: struct {
        reason: CompactionReason,
        summary: []const u8 = "",
        tokens_before: u64 = 0,
        tokens_after: u64 = 0,
        aborted: bool = false,
        error_message: []const u8 = "",
    },
    stats_updated: Stats,
    notice: struct {
        level: NoticeLevel,
        text: []const u8,
    },
    auth_required: wire.AuthRequiredEvent,
    limit: wire.LimitEvent,
};

/// Owned copy of one `SessionEvent` queued for the caller to inspect or forward over the wire.
pub const OwnedEvent = struct {
    arena: std.heap.ArenaAllocator,
    event: SessionEvent,

    pub fn deinit(self: *OwnedEvent) void {
        self.arena.deinit();
    }
};

/// Vtable wrapping any layer 3 wire adapter (`StreamJsonAdapter`, `AcpAdapter`, or a test fake).
pub const WireAdapter = struct {
    ctx: *anyopaque,
    encode_fn: *const fn (
        ctx: *anyopaque,
        arena: Allocator,
        cmd: wire.Command,
    ) Allocator.Error!wire.Output,
    decode_fn: *const fn (
        ctx: *anyopaque,
        arena: Allocator,
        line: []const u8,
    ) Allocator.Error!wire.Output,
    stderr_line_fn: *const fn (
        ctx: *anyopaque,
        arena: Allocator,
        text: []const u8,
    ) Allocator.Error![]const wire.Event,

    pub fn encode(
        self: WireAdapter,
        arena: Allocator,
        cmd: wire.Command,
    ) Allocator.Error!wire.Output {
        return self.encode_fn(self.ctx, arena, cmd);
    }

    pub fn decode(
        self: WireAdapter,
        arena: Allocator,
        line: []const u8,
    ) Allocator.Error!wire.Output {
        return self.decode_fn(self.ctx, arena, line);
    }

    pub fn stderr_line(
        self: WireAdapter,
        arena: Allocator,
        text: []const u8,
    ) Allocator.Error![]const wire.Event {
        return self.stderr_line_fn(self.ctx, arena, text);
    }

    pub fn from_stream_json(adapter: *StreamJsonAdapter) WireAdapter {
        const Wrap = struct {
            fn enc(
                ctx: *anyopaque,
                arena: Allocator,
                cmd: wire.Command,
            ) Allocator.Error!wire.Output {
                const a: *StreamJsonAdapter = @ptrCast(@alignCast(ctx));
                return a.encode(arena, cmd);
            }
            fn dec(
                ctx: *anyopaque,
                arena: Allocator,
                line: []const u8,
            ) Allocator.Error!wire.Output {
                const a: *StreamJsonAdapter = @ptrCast(@alignCast(ctx));
                return a.decode(arena, line);
            }
            fn err_line(
                ctx: *anyopaque,
                arena: Allocator,
                text: []const u8,
            ) Allocator.Error![]const wire.Event {
                const a: *StreamJsonAdapter = @ptrCast(@alignCast(ctx));
                return a.stderr_line(arena, text);
            }
        };
        return .{
            .ctx = adapter,
            .encode_fn = Wrap.enc,
            .decode_fn = Wrap.dec,
            .stderr_line_fn = Wrap.err_line,
        };
    }

    pub fn from_acp(adapter: *AcpAdapter) WireAdapter {
        const Wrap = struct {
            fn enc(
                ctx: *anyopaque,
                arena: Allocator,
                cmd: wire.Command,
            ) Allocator.Error!wire.Output {
                const a: *AcpAdapter = @ptrCast(@alignCast(ctx));
                return a.encode(arena, cmd);
            }
            fn dec(
                ctx: *anyopaque,
                arena: Allocator,
                line: []const u8,
            ) Allocator.Error!wire.Output {
                const a: *AcpAdapter = @ptrCast(@alignCast(ctx));
                return a.decode(arena, line);
            }
            fn err_line(
                ctx: *anyopaque,
                arena: Allocator,
                text: []const u8,
            ) Allocator.Error![]const wire.Event {
                const a: *AcpAdapter = @ptrCast(@alignCast(ctx));
                return a.stderr_line(arena, text);
            }
        };
        return .{
            .ctx = adapter,
            .encode_fn = Wrap.enc,
            .decode_fn = Wrap.dec,
            .stderr_line_fn = Wrap.err_line,
        };
    }

    pub fn from_codex(adapter: *CodexAdapter) WireAdapter {
        const Wrap = struct {
            fn enc(
                ctx: *anyopaque,
                arena: Allocator,
                cmd: wire.Command,
            ) Allocator.Error!wire.Output {
                const a: *CodexAdapter = @ptrCast(@alignCast(ctx));
                return a.encode(arena, cmd);
            }
            fn dec(
                ctx: *anyopaque,
                arena: Allocator,
                line: []const u8,
            ) Allocator.Error!wire.Output {
                const a: *CodexAdapter = @ptrCast(@alignCast(ctx));
                return a.decode(arena, line);
            }
            fn err_line(
                ctx: *anyopaque,
                arena: Allocator,
                text: []const u8,
            ) Allocator.Error![]const wire.Event {
                const a: *CodexAdapter = @ptrCast(@alignCast(ctx));
                return a.stderr_line(arena, text);
            }
        };
        return .{
            .ctx = adapter,
            .encode_fn = Wrap.enc,
            .decode_fn = Wrap.dec,
            .stderr_line_fn = Wrap.err_line,
        };
    }
};

/// Parameters passed to `ChildOps.start_fn` when spawning or restarting a backend child.
pub const ChildStartOptions = struct {
    @"resume": []const u8 = "",
    model: []const u8 = "",
    effort: []const u8 = "",
    fresh_session: bool = false,
};

pub const ChildStartResult = union(enum) {
    ok,
    failed: []const u8,
};

/// Vtable wrapping a layer 1 child process (or a deterministic fake child in tests).
pub const ChildOps = struct {
    ctx: *anyopaque,
    start_fn: *const fn (ctx: *anyopaque, opts: ChildStartOptions) ChildStartResult,
    write_line_fn: *const fn (ctx: *anyopaque, line: []const u8) bool,
    stop_fn: *const fn (ctx: *anyopaque) void,
    arm_cancel_timer_fn: ?*const fn (ctx: *anyopaque, ms: u64) void = null,
    cancel_timer_fn: ?*const fn (ctx: *anyopaque) void = null,

    pub fn start(self: ChildOps, opts: ChildStartOptions) ChildStartResult {
        return self.start_fn(self.ctx, opts);
    }

    pub fn write_line(self: ChildOps, line: []const u8) bool {
        return self.write_line_fn(self.ctx, line);
    }

    pub fn stop(self: ChildOps) void {
        self.stop_fn(self.ctx);
    }

    pub fn arm_cancel_timer(self: ChildOps, ms: u64) void {
        if (self.arm_cancel_timer_fn) |f| f(self.ctx, ms);
    }

    pub fn disarm_cancel_timer(self: ChildOps) void {
        if (self.cancel_timer_fn) |f| f(self.ctx);
    }
};

pub const Config = struct {
    cwd: []const u8 = "",
    model: []const u8 = "",
    level: []const u8 = "",
    rules_block: []const u8 = "",
    client_name: []const u8 = "ymir",
    client_version: []const u8 = "0.1.0",
};

const OwnedBlock = union(enum) {
    text: []u8,
    image: struct {
        media_type: []u8,
        data: []u8,
    },

    fn deinit(self: *OwnedBlock, gpa: Allocator) void {
        switch (self.*) {
            .text => |t| gpa.free(t),
            .image => |img| {
                gpa.free(img.media_type);
                gpa.free(img.data);
            },
        }
    }
};

/// Urgency of a mid-turn steer on ACP / Codex app-server sessions.
/// Non-urgent notices and queued follow-ups stay queued until MCP piggyback or `turn_end`
/// on the same live child (preserving its warm prompt cache). Only explicit urgent
/// interrupts cancel an active turn (and restart on cancel timeout/exit).
pub const SteerUrgency = enum {
    queued,
    urgent,
};

pub const SteerOptions = struct {
    mail_id: i64 = 0,
    urgency: SteerUrgency = .queued,
};

pub const PiggybackSteer = struct {
    id: []const u8,
    text: []const u8,
    mail_id: i64 = 0,
};

const OwnedPrompt = struct {
    id: []u8,
    blocks: []OwnedBlock,
    mail_id: i64 = 0,
    urgency: SteerUrgency = .queued,

    fn clone(
        gpa: Allocator,
        id: []const u8,
        blocks: []const wire.Block,
    ) Allocator.Error!OwnedPrompt {
        return clone_with_options(gpa, id, blocks, .{});
    }

    fn clone_with_options(
        gpa: Allocator,
        id: []const u8,
        blocks: []const wire.Block,
        options: SteerOptions,
    ) Allocator.Error!OwnedPrompt {
        const id_copy = try gpa.dupe(u8, id);
        errdefer gpa.free(id_copy);
        const owned_blocks = try gpa.alloc(OwnedBlock, blocks.len);
        var built: usize = 0;
        errdefer {
            for (owned_blocks[0..built]) |*b| b.deinit(gpa);
            gpa.free(owned_blocks);
        }
        for (blocks, 0..) |blk, i| {
            owned_blocks[i] = switch (blk) {
                .text => |t| .{ .text = try gpa.dupe(u8, t) },
                .image => |img| blk_img: {
                    const mt = try gpa.dupe(u8, img.media_type);
                    errdefer gpa.free(mt);
                    const dt = try gpa.dupe(u8, img.data);
                    break :blk_img .{ .image = .{ .media_type = mt, .data = dt } };
                },
            };
            built += 1;
        }
        return .{
            .id = id_copy,
            .blocks = owned_blocks,
            .mail_id = options.mail_id,
            .urgency = options.urgency,
        };
    }

    fn plain_text(self: *const OwnedPrompt, arena: Allocator) Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        for (self.blocks) |blk| {
            switch (blk) {
                .text => |t| {
                    if (out.items.len > 0 and t.len > 0) try out.append(arena, '\n');
                    try out.appendSlice(arena, t);
                },
                .image => {},
            }
        }
        return out.items;
    }

    fn is_usage_only(self: *const OwnedPrompt) bool {
        if (self.blocks.len != 1) return false;
        return switch (self.blocks[0]) {
            .text => |t| std.mem.eql(u8, t, USAGE_PROMPT),
            .image => false,
        };
    }

    fn deinit(self: *OwnedPrompt, gpa: Allocator) void {
        gpa.free(self.id);
        for (self.blocks) |*b| b.deinit(gpa);
        gpa.free(self.blocks);
    }
};

const McpResult = struct {
    text: []u8,
    is_error: bool,
};

gpa: Allocator,
desc: *const Descriptor,
adapter: WireAdapter,
child: ChildOps,
state: State = .idle,
cwd: []u8,
model: []u8,
level: []u8,
rules_block: []u8,
/// Hash of the last `rules_block` sent to the current live child session
/// (for `rules_place == .every_prompt`). Reset on child start/restart, fold reset, or handoff.
sent_rules_hash: ?u64 = null,
client_name: []u8,
client_version: []u8,
session_id: []u8 = &.{},
child_alive: bool = false,
start_attempts: u32 = 0,
last_start_error: []u8 = &.{},
restart_pending: bool = false,
fresh_next_start: bool = false,
fold_resetting: bool = false,
pending_handoff: []u8 = &.{},
/// First non-summary user goal (or carried `Task (verbatim): ` anchor) preserved across folds.
session_goal: []u8 = &.{},
held_prompt: ?OwnedPrompt = null,
/// On `stream_json`: steers already written to stdin waiting for `result`.
/// On `acp`: steers queued in Ymir to be piggybacked or flushed after `turn_end`.
steer_queue: std.ArrayList(OwnedPrompt) = .empty,
/// True on `acp` when `session/cancel` was sent to immediately reprompt `steer_queue`.
cancel_for_steer: bool = false,
/// True on `acp` when the agent supports native mid-turn `session/prompt` steers.
acp_native_steer: bool = false,
/// True while the driver has an MCP tool call actively executing on its background thread.
mcp_tool_in_flight: bool = false,
/// Tool names already warned about in rule 3 (at most one warning per tool name per session).
warned_tools: std.StringHashMapUnmanaged(void) = .empty,
/// Tool names reported by the most recent `tools_seen` event (checked at `ready`).
pending_tools_seen: std.ArrayList([]u8) = .empty,
/// Active assistant message buffer.
message_open: bool = false,
assistant_text: std.ArrayList(u8) = .empty,
assistant_thinking: std.ArrayList(u8) = .empty,
/// Open product tool calls (`call_id -> name`).
open_tools: std.StringHashMapUnmanaged([]u8) = .empty,
active_codemode_id: []u8 = &.{},
/// L2 MCP server results (`call_id -> McpResult`), preferred over product `tool_end` (rule 9).
mcp_results: std.StringHashMapUnmanaged(McpResult) = .empty,
/// Ymir's own conversation record since the last fold (rule 10).
record: std.ArrayList([]u8) = .empty,
/// Cumulative stats and context meter (rule 8).
stats: Stats = .{},
/// Outbound session API events (rule 12).
events: std.ArrayList(OwnedEvent) = .empty,

pub fn init(
    gpa: Allocator,
    desc: *const Descriptor,
    adapter: WireAdapter,
    child: ChildOps,
    config: Config,
) Allocator.Error!Session {
    const cwd = try gpa.dupe(u8, config.cwd);
    errdefer gpa.free(cwd);
    const model = try gpa.dupe(u8, config.model);
    errdefer gpa.free(model);
    const level = try gpa.dupe(u8, config.level);
    errdefer gpa.free(level);
    const rules_block = try gpa.dupe(u8, config.rules_block);
    errdefer gpa.free(rules_block);
    const client_name = try gpa.dupe(u8, config.client_name);
    errdefer gpa.free(client_name);
    const client_version = try gpa.dupe(u8, config.client_version);
    errdefer gpa.free(client_version);

    return .{
        .gpa = gpa,
        .desc = desc,
        .adapter = adapter,
        .child = child,
        .cwd = cwd,
        .model = model,
        .level = level,
        .rules_block = rules_block,
        .client_name = client_name,
        .client_version = client_version,
        .stats = .{
            .provider = desc.id,
            .model = model,
            .context_size = desc.window_default,
        },
    };
}

pub fn deinit(self: *Session) void {
    self.gpa.free(self.cwd);
    self.gpa.free(self.model);
    self.gpa.free(self.level);
    self.gpa.free(self.rules_block);
    self.gpa.free(self.client_name);
    self.gpa.free(self.client_version);
    free_slice(self.gpa, &self.session_id);
    free_slice(self.gpa, &self.last_start_error);
    free_slice(self.gpa, &self.pending_handoff);
    free_slice(self.gpa, &self.session_goal);
    free_slice(self.gpa, &self.active_codemode_id);
    if (self.held_prompt) |*hp| hp.deinit(self.gpa);
    for (self.steer_queue.items) |*s| s.deinit(self.gpa);
    self.steer_queue.deinit(self.gpa);
    var wit = self.warned_tools.keyIterator();
    while (wit.next()) |k| self.gpa.free(k.*);
    self.warned_tools.deinit(self.gpa);
    for (self.pending_tools_seen.items) |t| self.gpa.free(t);
    self.pending_tools_seen.deinit(self.gpa);
    self.assistant_text.deinit(self.gpa);
    self.assistant_thinking.deinit(self.gpa);
    var tit = self.open_tools.iterator();
    while (tit.next()) |kv| {
        self.gpa.free(kv.key_ptr.*);
        self.gpa.free(kv.value_ptr.*);
    }
    self.open_tools.deinit(self.gpa);
    var mit = self.mcp_results.iterator();
    while (mit.next()) |kv| {
        self.gpa.free(kv.key_ptr.*);
        self.gpa.free(kv.value_ptr.text);
    }
    self.mcp_results.deinit(self.gpa);
    for (self.record.items) |entry| self.gpa.free(entry);
    self.record.deinit(self.gpa);
    for (self.events.items) |*ev| ev.deinit();
    self.events.deinit(self.gpa);
    self.* = undefined;
}

/// Builds the system prompt text according to `rules_place` (spec 3.5 rule 11).
/// `rules_place == .system` appends `rules_block` to the end of `base_system`;
/// `rules_place == .every_prompt` leaves `base_system` unchanged (rules ride on each user prompt).
pub fn build_system_text(
    arena: Allocator,
    base_system: []const u8,
    rules_block: []const u8,
    rules_place: descriptor.RulesPlace,
) Allocator.Error![]u8 {
    return switch (rules_place) {
        .system => blk: {
            if (rules_block.len == 0) break :blk arena.dupe(u8, base_system);
            if (base_system.len == 0) break :blk arena.dupe(u8, rules_block);
            break :blk std.fmt.allocPrint(arena, "{s}\n\n{s}", .{ base_system, rules_block });
        },
        .every_prompt => arena.dupe(u8, base_system),
    };
}

/// Clips `text` to at most `max_bytes` keeping equal head and tail segments (spec 3.5 rule 10).
pub fn clip_result_text(arena: Allocator, text: []const u8, max_bytes: usize) Allocator.Error![]u8 {
    if (text.len <= max_bytes) return arena.dupe(u8, text);
    const half = max_bytes / 2;
    const cut = text.len - max_bytes;
    return std.fmt.allocPrint(
        arena,
        "{s}\n[... {d} bytes cut ...]\n{s}",
        .{ text[0..half], cut, text[text.len - half ..] },
    );
}

/// Clips `text` to strictly at most `max_bytes` on UTF-8 boundaries, preserving head and tail.
pub const clip_text_to_cap = agent_fold.clip_text_to_cap;

/// Warm-starts the backend child when the session opens (spec 3.5 rule 1).
pub fn open(self: *Session) Allocator.Error!void {
    if (self.state != .idle) return;
    try self.start_child(false);
}

/// Returns the current session view with descriptor `id` as provider (spec 3.5 rule 12).
pub fn get_state(self: *const Session) SessionStateView {
    return .{
        .state = self.state,
        .provider = self.desc.id,
        .model = self.model,
        .session_id = self.session_id,
        .streaming = self.state == .in_turn or self.state == .cancelling,
        .context_used = self.stats.context_used,
        .context_size = self.stats.context_size,
    };
}

/// Returns the active codemode call id for layer 2's `current_call_id` callback.
pub fn active_codemode_call_id(self: *const Session) []const u8 {
    return self.active_codemode_id;
}

/// Records the exact result text from layer 2's codemode MCP server (`on_result`, rule 9).
pub fn on_mcp_result(
    self: *Session,
    call_id: []const u8,
    text: []const u8,
    is_error: bool,
) Allocator.Error!void {
    if (call_id.len == 0) return;
    if (self.mcp_results.fetchRemove(call_id)) |old| {
        self.gpa.free(old.key);
        self.gpa.free(old.value.text);
    }
    const key = try self.gpa.dupe(u8, call_id);
    errdefer self.gpa.free(key);
    const val = try self.gpa.dupe(u8, text);
    errdefer self.gpa.free(val);
    try self.mcp_results.put(self.gpa, key, .{ .text = val, .is_error = is_error });
}

/// Returns Ymir's conversation record entries since the last fold (rule 10).
pub fn record_entries(self: *const Session) []const []u8 {
    return self.record.items;
}

/// Clears Ymir's conversation record after a fold completes.
pub fn clear_record(self: *Session) void {
    for (self.record.items) |entry| self.gpa.free(entry);
    self.record.clearRetainingCapacity();
}

/// Sets the handoff text to be injected once before the next prompt (skipped for `/usage`).
pub fn set_pending_handoff(self: *Session, handoff: []const u8) Allocator.Error!void {
    try set_owned(self.gpa, &self.pending_handoff, handoff);
    if (handoff.len > 0) {
        self.sent_rules_hash = null;
        try self.capture_goal_from_handoff(handoff);
    }
}

/// Returns the preserved verbatim session goal anchor (empty if none captured yet).
pub fn goal_anchor(self: *const Session) []const u8 {
    return self.session_goal;
}

fn capture_session_goal(self: *Session, arena: Allocator, raw: []const u8) Allocator.Error!void {
    if (self.session_goal.len > 0) return;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return;
    if (std.mem.startsWith(u8, trimmed, agent_fold.NOTE_PREFIX)) return;
    if (std.mem.startsWith(u8, trimmed, "[ymir ")) return;
    const user_text = agent_fold.strip_leading_skill_tags(trimmed);
    if (user_text.len == 0) return;
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, user_text, '\n');
    while (lines.next()) |line| {
        const clean = std.mem.trim(u8, line, " \t\r");
        if (clean.len == 0) continue;
        if (out.items.len > 0) try out.append(arena, '\n');
        try out.appendSlice(arena, clean);
        if (out.items.len >= agent_fold.SESSION_GOAL_MAX) break;
    }
    if (out.items.len == 0) return;
    const capped = try agent_fold.clip_text_to_cap(arena, out.items, agent_fold.SESSION_GOAL_MAX);
    try set_owned(self.gpa, &self.session_goal, capped);
}

fn capture_goal_from_handoff(self: *Session, handoff: []const u8) Allocator.Error!void {
    if (self.session_goal.len > 0) return;
    const anchor_prefix = "Task (verbatim): ";
    if (std.mem.find(u8, handoff, anchor_prefix)) |at| {
        const carried = agent_fold.extract_carried_anchor(handoff[at + anchor_prefix.len ..]);
        if (carried.len > 0) {
            var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena_state.deinit();
            const capped = try agent_fold.clip_text_to_cap(
                arena_state.allocator(),
                carried,
                agent_fold.SESSION_GOAL_MAX,
            );
            try set_owned(self.gpa, &self.session_goal, capped);
        }
    }
}

/// Replaces the session's `rules_block` text; on `.every_prompt` wires, the next prompt
/// detects the changed hash and injects the updated block once.
pub fn set_rules_block(self: *Session, rules_block: []const u8) Allocator.Error!void {
    try set_owned(self.gpa, &self.rules_block, rules_block);
}

/// Returns the number of steers currently tracked in the queue.
pub fn steer_queue_len(self: *const Session) usize {
    return self.steer_queue.items.len;
}

/// Returns true when an urgent user or supervisor steer is queued (excluding non-urgent notices).
pub fn has_urgent_steer(self: *const Session) bool {
    for (self.steer_queue.items) |item| {
        if (item.urgency == .urgent) return true;
    }
    return false;
}
/// Updates whether the driver is currently executing an MCP tool call for this session.
pub fn set_mcp_tool_in_flight(self: *Session, in_flight: bool) void {
    self.mcp_tool_in_flight = in_flight;
}

/// Returns true when a tool call is currently executing (MCP or tracked product tool).
pub fn has_tool_in_flight(self: *const Session) bool {
    return self.mcp_tool_in_flight or
        self.open_tools.count() > 0 or
        self.active_codemode_id.len > 0;
}

/// Emits a session event to the outbound queue. Exposed for L5 (`fold.zig`).
pub fn push_event(self: *Session, ev: SessionEvent) Allocator.Error!void {
    var owned: OwnedEvent = .{
        .arena = .init(self.gpa),
        .event = undefined,
    };
    errdefer owned.arena.deinit();
    const a = owned.arena.allocator();
    owned.event = try clone_event(a, ev);
    try self.events.append(self.gpa, owned);
}

/// Drains all emitted events to caller-owned storage (caller must `deinit` each `OwnedEvent` and
/// free the slice with `gpa`).
pub fn take_events(self: *Session) Allocator.Error![]OwnedEvent {
    return self.events.toOwnedSlice(self.gpa);
}

/// Submits a user prompt or steer (rules 1, 2, 6, 7, 11).
pub fn prompt(self: *Session, id: []const u8, blocks: []const wire.Block) Allocator.Error!void {
    if (self.state == .dead) {
        try self.emit_turn_failure("backend session is stopped");
        return;
    }

    switch (self.state) {
        .idle => {
            // Rule 6 & 7: start a child now, holding this prompt until `ready`.
            if (self.held_prompt) |*old| old.deinit(self.gpa);
            self.held_prompt = try OwnedPrompt.clone(self.gpa, id, blocks);

            // Rule 7 (ACP): when restarting after crash/stop with history,
            // build handoff from record.
            if (self.desc.wire == .acp and
                self.pending_handoff.len == 0 and
                self.record.items.len > 0)
            {
                var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
                defer arena_state.deinit();
                const handoff = try self.build_restart_handoff(arena_state.allocator());
                if (handoff.len > 0) try set_owned(self.gpa, &self.pending_handoff, handoff);
            }

            const fresh = self.fresh_next_start;
            self.fresh_next_start = false;
            try self.start_child(fresh);
        },
        .starting, .folding => {
            // Rule 1: hold one prompt arriving before `ready` or while folding;
            // queue later ones as steers.
            if (self.held_prompt == null) {
                self.held_prompt = try OwnedPrompt.clone(self.gpa, id, blocks);
            } else {
                try self.steer_queue.append(self.gpa, try OwnedPrompt.clone(self.gpa, id, blocks));
            }
        },
        .ready => {
            var owned = try OwnedPrompt.clone(self.gpa, id, blocks);
            defer owned.deinit(self.gpa);
            try self.dispatch_prompt(&owned);
        },
        .in_turn, .cancelling => {
            try self.steer_with_options(id, blocks, .{ .urgency = .queued });
        },
        .dead => unreachable,
    }
}

/// Submits a non-urgent steer during an active turn (queues on ACP without cancelling).
pub fn steer(self: *Session, id: []const u8, blocks: []const wire.Block) Allocator.Error!void {
    return self.steer_with_options(id, blocks, .{});
}

/// Submits an urgent interrupt steer during an active turn (cancels idle-streaming ACP turns).
pub fn steer_urgent(
    self: *Session,
    id: []const u8,
    blocks: []const wire.Block,
) Allocator.Error!void {
    return self.steer_with_options(id, blocks, .{ .urgency = .urgent });
}

/// Submits a steer carrying an optional durable `mail_id` for idempotent piggyback receipts.
pub fn steer_with_mail_id(
    self: *Session,
    id: []const u8,
    blocks: []const wire.Block,
    mail_id: i64,
) Allocator.Error!void {
    return self.steer_with_options(id, blocks, .{ .mail_id = mail_id, .urgency = .queued });
}

/// Submits a steer with explicit `mail_id` and `urgency`.
pub fn steer_with_options(
    self: *Session,
    id: []const u8,
    blocks: []const wire.Block,
    options: SteerOptions,
) Allocator.Error!void {
    if (self.state == .dead) return;
    if (self.state == .idle or self.state == .ready) {
        try self.prompt(id, blocks);
        return;
    }
    if (self.state == .starting or self.state == .folding) {
        if (self.held_prompt == null) {
            self.held_prompt = try OwnedPrompt.clone_with_options(
                self.gpa,
                id,
                blocks,
                options,
            );
        } else {
            try self.steer_queue.append(
                self.gpa,
                try OwnedPrompt.clone_with_options(self.gpa, id, blocks, options),
            );
        }
        return;
    }

    var owned = try OwnedPrompt.clone_with_options(self.gpa, id, blocks, options);
    errdefer owned.deinit(self.gpa);

    switch (self.desc.wire) {
        .stream_json => {
            // Rule 2: send immediately on stream-json and keep tracked in queue until `result`.
            var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();

            const wire_blocks = try self.decorate_prompt_blocks(arena, &owned);
            const out = try self.adapter.encode(arena, .{
                .steer = .{ .id = owned.id, .blocks = wire_blocks },
            });
            try self.send_lines(out.lines);
            try self.handle_adapter_events(out.events);
            try self.steer_queue.append(self.gpa, owned);
        },
        .acp, .codex_app_server => {
            const native_steer_ok = (self.desc.wire == .acp and self.acp_native_steer) or
                self.desc.wire == .codex_app_server;
            if (native_steer_ok and !self.mcp_tool_in_flight and self.state == .in_turn) {
                var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
                defer arena_state.deinit();
                const arena = arena_state.allocator();

                const wire_blocks = try self.decorate_prompt_blocks(arena, &owned);
                const out = try self.adapter.encode(arena, .{
                    .steer = .{ .id = owned.id, .blocks = wire_blocks },
                });
                if (out.lines.len > 0) {
                    const user_plain = try owned.plain_text(arena);
                    if (user_plain.len > 0) {
                        try self.append_record_parts(&.{ "User (mid-turn steer): ", user_plain });
                    }
                    owned.deinit(self.gpa);
                    try self.send_lines(out.lines);
                    try self.handle_adapter_events(out.events);
                    return;
                }
                if (self.desc.wire == .acp) self.acp_native_steer = false;
            }
            // Rule 2 (ACP / Codex app-server):
            // Non-urgent notices and queued follow-ups stay queued for MCP piggyback or
            // same-child `turn_end` dispatch (preserving the warm prompt cache).
            // Only explicit urgent interrupts cancel a turn with no tool in flight.
            try self.steer_queue.append(self.gpa, owned);
            switch (options.urgency) {
                .queued => {},
                .urgent => {
                    if (self.state == .in_turn and !self.has_tool_in_flight()) {
                        self.cancel_for_steer = true;
                        self.state = .cancelling;
                        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
                        defer arena_state.deinit();
                        const out = try self.adapter.encode(arena_state.allocator(), .cancel);
                        try self.send_lines(out.lines);
                        try self.handle_adapter_events(out.events);
                        self.child.arm_cancel_timer(CANCEL_TIMEOUT_MS);
                    } else if (self.state == .cancelling) {
                        self.cancel_for_steer = true;
                    }
                },
            }
        },
    }
}

/// Requests a model change on the live session.
pub fn set_model(self: *Session, model_id: []const u8) Allocator.Error!void {
    try set_owned(self.gpa, &self.model, model_id);
    self.stats.model = self.model;
    if (!self.child_alive) return;

    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const out = try self.adapter.encode(
        arena_state.allocator(),
        .{ .set_model = .{ .id = model_id } },
    );
    try self.send_lines(out.lines);
    try self.handle_adapter_events(out.events);
}

/// Requests a thinking/effort level change (triggers `restart_needed` on stream-json, rule 7).
pub fn set_level(self: *Session, level: []const u8) Allocator.Error!void {
    try set_owned(self.gpa, &self.level, level);
    if (!self.child_alive) return;

    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const out = try self.adapter.encode(
        arena_state.allocator(),
        .{ .set_level = .{ .level = level } },
    );
    try self.send_lines(out.lines);
    try self.handle_adapter_events(out.events);
}

/// Cancels the active turn (spec 3.5 rule 5): sends `cancel` and arms the 2 s timer.
pub fn cancel(self: *Session) Allocator.Error!void {
    self.cancel_for_steer = false;
    switch (self.state) {
        .starting => {
            if (self.held_prompt) |*hp| {
                hp.deinit(self.gpa);
                self.held_prompt = null;
                try self.push_event(.agent_end);
                try self.push_event(.{ .agent_settled = .{ .aborted = true } });
            }
        },
        .in_turn => {
            self.state = .cancelling;
            var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena_state.deinit();
            const out = try self.adapter.encode(arena_state.allocator(), .cancel);
            try self.send_lines(out.lines);
            try self.handle_adapter_events(out.events);
            self.child.arm_cancel_timer(CANCEL_TIMEOUT_MS);
        },
        .folding => {
            var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena_state.deinit();
            const out = try self.adapter.encode(arena_state.allocator(), .cancel);
            try self.send_lines(out.lines);
            try self.handle_adapter_events(out.events);
        },
        else => {},
    }
}

/// Fires when the 2 s cancel timer expires without `turn_end` (spec 3.5 rule 5).
pub fn on_cancel_timeout(self: *Session) Allocator.Error!void {
    if (self.state != .cancelling) return;
    self.child.disarm_cancel_timer();
    const steering_reprompt = self.cancel_for_steer and
        self.desc.wire == .acp and
        self.steer_queue.items.len > 0;
    self.cancel_for_steer = false;
    self.stop_child_now();
    try self.close_open_assistant_message(.cancelled, "");
    if (steering_reprompt) {
        try self.restart_for_acp_steers();
        return;
    }
    try self.push_event(.agent_end);
    try self.push_event(.{ .agent_settled = .{ .aborted = true } });
    self.state = .idle;
}

/// Feeds one stdout line from the child process into the wire adapter and session engine.
pub fn on_line(self: *Session, line: []const u8) Allocator.Error!void {
    if (self.state == .dead) return;
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const out = try self.adapter.decode(arena_state.allocator(), line);
    try self.send_lines(out.lines);
    try self.handle_adapter_events(out.events);
}

/// Feeds one stderr line from the child process into the wire adapter.
pub fn on_stderr_line(self: *Session, line: []const u8) Allocator.Error!void {
    if (self.state == .dead) return;
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const evs = try self.adapter.stderr_line(arena_state.allocator(), line);
    try self.handle_adapter_events(evs);
}

/// Handles child process exit (spec 3.5 rule 6).
pub fn on_exit(
    self: *Session,
    code: ?u32,
    signal: ?u32,
    stop_reason: ?[]const u8,
) Allocator.Error!void {
    _ = code;
    _ = signal;
    self.child.disarm_cancel_timer();
    self.child_alive = false;
    self.sent_rules_hash = null;
    self.acp_native_steer = false;
    self.clear_open_tools();

    if (self.state == .dead) return;

    if (self.state == .starting) {
        const why = stop_reason orelse "child exited before ready";
        try set_owned(self.gpa, &self.last_start_error, why);
        if (self.held_prompt != null) {
            if (self.start_attempts < 2) {
                // Retry once on startup crash while a prompt waits.
                try self.start_child(false);
                return;
            }
            // Second start failure fails the prompt with the start text (rule 6).
            var hp = self.held_prompt.?;
            hp.deinit(self.gpa);
            self.held_prompt = null;
            self.state = .idle;
            try self.emit_turn_failure(self.last_start_error);
            return;
        }
        self.state = .idle;
        return;
    }

    if (self.state == .in_turn or self.state == .cancelling) {
        const was_cancelling = self.state == .cancelling;
        const steering_reprompt = was_cancelling and
            self.cancel_for_steer and
            self.desc.wire == .acp and
            self.steer_queue.items.len > 0;
        self.cancel_for_steer = false;
        try self.close_open_assistant_message(.cancelled, "");
        if (steering_reprompt) {
            try self.restart_for_acp_steers();
            return;
        }

        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const notice_text = if (stop_reason) |r|
            r
        else
            try std.fmt.allocPrint(
                arena_state.allocator(),
                "{s} exited before the turn finished",
                .{self.desc.product},
            );
        if (!was_cancelling) {
            try self.push_event(.{
                .notice = .{ .level = .warning, .text = notice_text },
            });
        }

        // Rule 6: every unanswered steer leaves the queue with a warning carrying its text.
        try self.drain_unanswered_steers_with_warnings();

        try self.push_event(.agent_end);
        try self.push_event(.{ .agent_settled = .{ .aborted = true } });

        // Reset attempt count so the next prompt gets one clean restart attempt.
        self.start_attempts = 0;
        self.state = .idle;
        return;
    }

    if (self.state == .ready) {
        self.start_attempts = 0;
        self.state = .idle;
    }
}

/// Closes the session and stops any live child.
pub fn close(self: *Session) Allocator.Error!void {
    self.child.disarm_cancel_timer();
    if (self.child_alive) {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const out = try self.adapter.encode(arena_state.allocator(), .close);
        try self.send_lines(out.lines);
        self.stop_child_now();
    }
    self.state = .dead;
}

/// Stops a child stuck in sign-in wait or refusal and returns the session to `.idle`.
pub fn reset_after_auth_stop(self: *Session) Allocator.Error!void {
    self.child.disarm_cancel_timer();
    self.fold_resetting = false;
    if (self.held_prompt) |*hp| {
        hp.deinit(self.gpa);
        self.held_prompt = null;
    }
    for (self.steer_queue.items) |*st| st.deinit(self.gpa);
    self.steer_queue.clearRetainingCapacity();
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    _ = try self.adapter.encode(arena_state.allocator(), .close);
    self.stop_child_now();
    self.start_attempts = 0;
    if (self.state != .dead) self.state = .idle;
}

/// Enters the `.folding` state and sends a hidden summary prompt on the current session.
/// Used by layer 5 (`fold.zig`).
pub fn send_fold_prompt(self: *Session, prompt_text: []const u8) Allocator.Error!void {
    assert(self.state == .ready or self.state == .in_turn or self.state == .folding);
    self.state = .folding;
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const out = try self.adapter.encode(arena_state.allocator(), .{
        .prompt = .{ .blocks = &.{.{ .text = prompt_text }} },
    });
    try self.send_lines(out.lines);
}

/// Opens a fresh product session after a fold summary succeeds (spec 3.6 rule 4).
/// - ACP: sends `session/new` on the SAME child via `adapter.encode(.start)`.
/// - stream-json: stops the child and starts a fresh child WITHOUT `--resume`.
pub fn reset_product_session_for_fold(self: *Session) Allocator.Error!void {
    self.clear_open_tools();
    free_slice(self.gpa, &self.session_id);
    self.sent_rules_hash = null;
    self.stats.context_used = 0;
    self.fold_resetting = true;

    switch (self.desc.wire) {
        .acp, .codex_app_server => {
            self.state = .starting;
            var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena_state.deinit();
            const out = try self.adapter.encode(arena_state.allocator(), .{
                .start = .{
                    .cwd = self.cwd,
                    .model = self.model,
                    .level = self.level,
                    .client_name = self.client_name,
                    .client_version = self.client_version,
                    .rules_block = if (self.desc.rules_place == .every_prompt)
                        self.rules_block
                    else
                        "",
                },
            });
            try self.send_lines(out.lines);
            try self.handle_adapter_events(out.events);
        },
        .stream_json => {
            self.stop_child_now();
            self.start_attempts = 0;
            try self.start_child(true);
        },
    }
}
/// Resets a live product conversation so the next user turn runs in a fresh session (for example
/// after an unrecoverable inline media budget refusal).
pub fn reset_for_fresh_conversation(self: *Session) Allocator.Error!void {
    self.clear_open_tools();
    free_slice(self.gpa, &self.session_id);
    self.sent_rules_hash = null;
    self.stats.context_used = 0;
    self.fold_resetting = false;

    if (self.state == .ready) {
        switch (self.desc.wire) {
            .acp, .codex_app_server => {
                self.state = .starting;
                var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
                defer arena_state.deinit();
                const out = try self.adapter.encode(arena_state.allocator(), .{
                    .start = .{
                        .cwd = self.cwd,
                        .model = self.model,
                        .level = self.level,
                        .client_name = self.client_name,
                        .client_version = self.client_version,
                        .rules_block = if (self.desc.rules_place == .every_prompt)
                            self.rules_block
                        else
                            "",
                    },
                });
                try self.send_lines(out.lines);
                try self.handle_adapter_events(out.events);
                return;
            },
            .stream_json => {
                self.stop_child_now();
                self.fresh_next_start = true;
                self.state = .idle;
                return;
            },
        }
    }
    self.fresh_next_start = true;
}

// ---------------------------------------------------------------------------
// Internal helpers
// ---------------------------------------------------------------------------

fn start_child(self: *Session, fresh_session: bool) Allocator.Error!void {
    self.start_attempts += 1;
    self.sent_rules_hash = null;
    self.acp_native_steer = false;
    const child_resume_id: []const u8 = if (!fresh_session and
        (self.desc.wire == .stream_json or self.desc.wire == .codex_app_server))
        self.session_id
    else
        "";
    const adapter_resume_id: []const u8 = if (!fresh_session) self.session_id else "";

    switch (self.child.start(.{
        .@"resume" = child_resume_id,
        .model = self.model,
        .effort = self.level,
        .fresh_session = fresh_session,
    })) {
        .ok => {
            self.child_alive = true;
            self.state = .starting;
            var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            if (self.desc.wire == .codex_app_server or self.desc.wire == .acp) {
                _ = try self.adapter.encode(arena, .close);
            }
            const out = try self.adapter.encode(arena, .{
                .start = .{
                    .cwd = self.cwd,
                    .model = self.model,
                    .level = self.level,
                    .@"resume" = adapter_resume_id,
                    .client_name = self.client_name,
                    .client_version = self.client_version,
                    .rules_block = if (self.desc.rules_place == .every_prompt)
                        self.rules_block
                    else
                        "",
                },
            });
            try self.send_lines(out.lines);
            try self.handle_adapter_events(out.events);
            // Claude Code prints its init line only after the first user line, so a
            // stream-json child takes prompts at once; its init line updates the metadata.
            if (self.desc.wire == .stream_json and self.state == .starting) {
                try self.on_ready(.{ .session_id = "" });
            }
        },
        .failed => |err_text| {
            self.child_alive = false;
            try set_owned(self.gpa, &self.last_start_error, err_text);
            self.state = .idle;
            if (self.held_prompt != null) {
                if (self.start_attempts >= 2) {
                    var hp = self.held_prompt.?;
                    hp.deinit(self.gpa);
                    self.held_prompt = null;
                    try self.emit_turn_failure(self.last_start_error);
                } else {
                    // Rule 6: first start failure during a prompt retries once? Wait: if open()
                    // already failed once (start_attempts == 1),
                    // then prompt() is start_attempts == 2
                    // which fails the prompt immediately with the start text!
                    // If open() was not called yet and this is the very first attempt, fail only
                    // if a second attempt also fails.
                    try self.start_child(fresh_session);
                }
            }
        },
    }
}

fn stop_child_now(self: *Session) void {
    if (self.child_alive) {
        self.child.stop();
        self.child_alive = false;
    }
    self.sent_rules_hash = null;
    self.acp_native_steer = false;
    self.clear_open_tools();
}

fn send_lines(self: *Session, lines: []const []const u8) Allocator.Error!void {
    for (lines) |line| {
        _ = self.child.write_line(line);
    }
}

fn handle_adapter_events(self: *Session, events: []const wire.Event) Allocator.Error!void {
    for (events) |ev| {
        if (self.state == .dead) return;
        switch (ev) {
            .tools_seen => |ts| {
                for (self.pending_tools_seen.items) |old| self.gpa.free(old);
                self.pending_tools_seen.clearRetainingCapacity();
                for (ts.names) |name| {
                    try self.pending_tools_seen.append(self.gpa, try self.gpa.dupe(u8, name));
                }
            },
            .ready => |r| try self.on_ready(r),
            .request_start => {
                if (self.state == .folding) continue;
                try self.push_event(.request_start);
            },
            .text_delta => |delta| {
                if (self.state == .folding) continue;
                try self.ensure_assistant_message_open();
                try self.assistant_text.appendSlice(self.gpa, delta);
                try self.push_event(.{
                    .message_delta = .{ .kind = .text, .delta = delta },
                });
            },
            .thinking_delta => |delta| {
                if (self.state == .folding) continue;
                try self.ensure_assistant_message_open();
                try self.assistant_thinking.appendSlice(self.gpa, delta);
                try self.push_event(.{
                    .message_delta = .{ .kind = .thinking, .delta = delta },
                });
            },
            .message_end => |me| {
                if (self.state == .folding) continue;
                const stop: wire.TurnStop = switch (me.stop) {
                    .length => .length,
                    else => .end_turn,
                };
                try self.close_open_assistant_message(stop, "");
                try self.push_event(.{
                    .model_call_end = .{
                        .stop = me.stop,
                        .model = me.model,
                        .usage = me.usage,
                        .ttft_ms = me.ttft_ms,
                    },
                });
            },
            .tool_start => |ts| try self.on_tool_start(ts),
            .tool_end => |te| try self.on_tool_end(te),
            .permission => |perm| try self.on_permission(perm),
            .usage => |u| {
                self.stats.input += u.input;
                self.stats.output += u.output;
                self.stats.cache_read += u.cache_read;
                self.stats.cache_write += u.cache_write;
                self.stats.thought += u.thought;
                self.stats.cost += u.cost;
                try self.push_event(.{ .stats_updated = self.stats });
                if (self.state != .folding) {
                    try self.push_event(.{ .turn_usage = u });
                }
            },
            .context => |ctx| {
                self.stats.context_used = ctx.used;
                if (ctx.size > 0) self.stats.context_size = ctx.size;
                try self.push_event(.{ .stats_updated = self.stats });
            },
            .turn_end => |te| try self.on_turn_end(te),
            .limit => |lim| {
                try self.push_event(.{ .limit = lim });
            },
            .auth_required => |auth| {
                try self.push_event(.{ .auth_required = auth });
            },
            .err => |err_ev| {
                switch (err_ev.class) {
                    .fatal => {
                        const was = self.state;
                        self.stop_child_now();
                        self.state = .dead;
                        try self.push_event(.{
                            .notice = .{ .level = .@"error", .text = err_ev.message },
                        });
                        try self.fail_turn(was, err_ev.message);
                    },
                    .turn => {
                        try self.push_event(.{
                            .notice = .{ .level = .warning, .text = err_ev.message },
                        });
                    },
                }
            },
            .restart_needed => {
                // Rule 7: restart with resume at the next turn boundary
                // (or right now if idle/ready).
                if (self.state == .ready) {
                    self.stop_child_now();
                    self.start_attempts = 0;
                    try self.start_child(false);
                } else if (self.state == .in_turn or self.state == .cancelling) {
                    self.restart_pending = true;
                }
            },
        }
    }
}

fn on_ready(self: *Session, r: wire.ReadyEvent) Allocator.Error!void {
    // Rule 4: run-time conformance check on `tools_seen` at `ready`.
    if (self.pending_tools_seen.items.len > 0) {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var bad: std.ArrayList([]const u8) = .empty;
        for (self.pending_tools_seen.items) |tool| {
            if (!self.is_allowed_product_tool(tool)) {
                try bad.append(arena, tool);
            }
        }
        if (bad.items.len > 0) {
            const joined = try std.mem.join(arena, ", ", bad.items);
            const msg = try std.fmt.allocPrint(
                arena,
                "{s} offered tools other than codemode ({s}); the backend does not run",
                .{ self.desc.product, joined },
            );
            const was = self.state;
            self.stop_child_now();
            self.state = .dead;
            try self.push_event(.{
                .notice = .{ .level = .@"error", .text = msg },
            });
            try self.fail_turn(was, msg);
            return;
        }
    }

    if (r.session_id.len > 0) {
        if (self.desc.wire == .acp and
            self.session_id.len > 0 and
            std.mem.eql(u8, self.session_id, r.session_id))
        {
            free_slice(self.gpa, &self.pending_handoff);
        }
        try set_owned(self.gpa, &self.session_id, r.session_id);
    }
    self.acp_native_steer = r.mid_turn_steer;
    if (r.system_prompt_applied and self.rules_block.len > 0) {
        self.sent_rules_hash = hash_rules_block(self.rules_block);
    }
    if (r.model.len > 0 and self.model.len == 0) {
        try set_owned(self.gpa, &self.model, r.model);
        self.stats.model = self.model;
    }

    self.start_attempts = 0;
    // A stream-json init line that comes after the start made the child ready.
    if (self.state != .starting) return;
    self.state = .ready;

    // During a fold reset, FoldController emits compaction_end first and then flushes.
    if (!self.fold_resetting) {
        try self.flush_held_after_fold();
    }
}

/// Dispatches any prompt or steers held during startup or compaction once the session is ready.
pub fn flush_held_after_fold(self: *Session) Allocator.Error!void {
    self.fold_resetting = false;
    if (self.state != .ready) return;

    // Rule 1: send held prompt if one arrived before `ready` or while folding.
    if (self.held_prompt) |*hp_ref| {
        var hp = hp_ref.*;
        self.held_prompt = null;
        defer hp.deinit(self.gpa);
        try self.dispatch_prompt(&hp);

        // On stream-json, also flush any steers queued while starting or folding.
        if (self.desc.wire == .stream_json and self.steer_queue.items.len > 0) {
            var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            for (self.steer_queue.items) |*st| {
                const wire_blocks = try self.decorate_prompt_blocks(arena, st);
                const out = try self.adapter.encode(arena, .{
                    .steer = .{ .id = st.id, .blocks = wire_blocks },
                });
                try self.send_lines(out.lines);
            }
        }
        return;
    }

    if (self.steer_queue.items.len > 0) {
        try self.flush_acp_steers_as_one_prompt();
    }
}

fn on_permission(self: *Session, perm: wire.PermissionEvent) Allocator.Error!void {
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // L5 rule 3: reject every permission request during a fold summary turn.
    if (self.state == .folding) {
        const out = try self.adapter.encode(arena, .{
            .permission_answer = .{
                .id = perm.id,
                .allow = false,
                .message = "Tools are disabled during summary compaction.",
            },
        });
        try self.send_lines(out.lines);
        return;
    }

    // Rule 3: allow `codemode`; deny any other tool with one warning per tool name per session.
    if (std.mem.eql(u8, perm.tool, wire.CODEMODE_TOOL)) {
        const out = try self.adapter.encode(arena, .{
            .permission_answer = .{ .id = perm.id, .allow = true },
        });
        try self.send_lines(out.lines);
        return;
    }

    const msg = try std.fmt.allocPrint(
        arena,
        "{s} asked for {s}; only codemode runs here",
        .{ self.desc.product, perm.tool },
    );
    const out = try self.adapter.encode(arena, .{
        .permission_answer = .{ .id = perm.id, .allow = false, .message = msg },
    });
    try self.send_lines(out.lines);

    if (!self.warned_tools.contains(perm.tool)) {
        const key = try self.gpa.dupe(u8, perm.tool);
        errdefer self.gpa.free(key);
        try self.warned_tools.put(self.gpa, key, {});
        try self.push_event(.{
            .notice = .{ .level = .warning, .text = msg },
        });
    }
}

fn on_tool_start(self: *Session, ts: wire.ToolStartEvent) Allocator.Error!void {
    if (self.state == .folding) return;

    // Rule 4 (ACP): a tool_start outside codemode + inert_tools stops the child at once with
    // the conformance error. agy runs its native tools in its own process and reports them
    // only after they start, so the first one ends the child before a second effect or its
    // result can follow.
    if (self.desc.wire == .acp and !self.is_allowed_normalized_tool(ts.name)) {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const msg = try std.fmt.allocPrint(
            arena_state.allocator(),
            "{s} offered tools other than codemode ({s}); the backend does not run",
            .{ self.desc.product, ts.name },
        );
        self.stop_child_now();
        self.state = .dead;
        try self.push_event(.{
            .notice = .{ .level = .@"error", .text = msg },
        });
        try self.close_open_assistant_message(.@"error", msg);
        try self.push_event(.agent_end);
        try self.push_event(.{ .agent_settled = .{ .aborted = false } });
        return;
    }

    if (ts.id.len > 0) {
        if (self.open_tools.fetchRemove(ts.id)) |old| {
            self.gpa.free(old.key);
            self.gpa.free(old.value);
        }
        const id_copy = try self.gpa.dupe(u8, ts.id);
        errdefer self.gpa.free(id_copy);
        const name_copy = try self.gpa.dupe(u8, ts.name);
        errdefer self.gpa.free(name_copy);
        try self.open_tools.put(self.gpa, id_copy, name_copy);

        if (std.mem.eql(u8, ts.name, wire.CODEMODE_TOOL)) {
            try set_owned(self.gpa, &self.active_codemode_id, ts.id);
        }
    }

    // Close any open assistant message (pre-tool thinking or preamble text) before opening
    // the tool row so the post-tool reply starts a new message below the tools.
    if (self.message_open) {
        try self.close_open_assistant_message(.end_turn, "");
    }

    // Rule 10: record tool call arguments in Ymir's record.
    try self.append_record_parts(&.{ "Tool call ", ts.name, ": ", ts.args });

    // Rule 9: open the tool row.
    try self.push_event(.{
        .tool_execution_start = .{
            .call_id = ts.id,
            .name = ts.name,
            .args = ts.args,
        },
    });
}

fn on_tool_end(self: *Session, te: wire.ToolEndEvent) Allocator.Error!void {
    if (self.state == .folding) return;

    var tool_name: []const u8 = wire.CODEMODE_TOOL;
    var owned_name: ?[]u8 = null;
    defer if (owned_name) |n| self.gpa.free(n);
    if (self.open_tools.fetchRemove(te.id)) |kv| {
        self.gpa.free(kv.key);
        owned_name = kv.value;
        tool_name = kv.value;
    }
    if (std.mem.eql(u8, self.active_codemode_id, te.id)) {
        free_slice(self.gpa, &self.active_codemode_id);
    }

    // Rule 9: prefer L2 `on_result` text over product `tool_end`.
    var final_text: []const u8 = te.text;
    var final_err: bool = te.is_error;
    var owned_mcp: ?[]u8 = null;
    defer if (owned_mcp) |m| self.gpa.free(m);
    if (self.mcp_results.fetchRemove(te.id)) |kv| {
        self.gpa.free(kv.key);
        owned_mcp = kv.value.text;
        final_text = kv.value.text;
        final_err = kv.value.is_error;
    }

    // Rule 10: record tool result clipped to 4,000 bytes.
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const clipped = try clip_result_text(
        arena_state.allocator(),
        final_text,
        RECORD_RESULT_MAX_BYTES,
    );
    const suffix = if (final_err) " (failed)" else "";
    try self.append_record_parts(&.{ "Tool result ", tool_name, suffix, ": ", clipped });

    try self.push_event(.{
        .tool_execution_end = .{
            .call_id = te.id,
            .name = tool_name,
            .text = final_text,
            .is_error = final_err,
        },
    });
}

fn on_turn_end(self: *Session, te: wire.TurnEndEvent) Allocator.Error!void {
    if (self.state == .folding) return;

    self.child.disarm_cancel_timer();
    self.clear_open_tools();

    const steering_reprompt = self.cancel_for_steer and
        self.desc.wire == .acp and
        self.state != .dead and
        self.steer_queue.items.len > 0;
    self.cancel_for_steer = false;

    const flush_after_normal = !steering_reprompt and
        self.desc.wire == .acp and
        self.state != .dead and
        (te.stop == .end_turn or te.stop == .length) and
        self.steer_queue.items.len > 0;

    if (steering_reprompt) {
        // Close any partial assistant stream cleanly without emitting a turn failure.
        try self.close_open_assistant_message(.cancelled, "");
    } else {
        try self.close_open_assistant_message(te.stop, te.message);
    }

    // On stream-json, queued steers were already sent to the child and delivered by this `result`.
    if (self.desc.wire == .stream_json) {
        self.clear_steer_queue();
    }

    if (self.state != .dead) {
        self.state = .ready;
    }

    // Rule 7: if a level change required a restart, perform it now at the turn boundary.
    if (self.restart_pending and self.state == .ready) {
        self.restart_pending = false;
        if (steering_reprompt or flush_after_normal) {
            try self.move_acp_steers_to_held_prompt();
            self.stop_child_now();
            self.start_attempts = 0;
            try self.start_child(false);
            return;
        }
        try self.push_event(.agent_end);
        try self.push_event(.{
            .agent_settled = .{ .aborted = (te.stop == .cancelled), .stop = te.stop },
        });
        self.stop_child_now();
        self.start_attempts = 0;
        try self.start_child(false);
        return;
    }

    // Rule 2 (ACP): flush queued steers as ONE prompt without ending the active turn.
    if (steering_reprompt or flush_after_normal) {
        try self.push_event(.{
            .model_call_end = .{
                .stop = switch (te.stop) {
                    .length => .length,
                    .end_turn => .stop,
                    .cancelled, .@"error" => .other,
                },
            },
        });
        try self.flush_acp_steers_as_one_prompt();
        return;
    }

    try self.push_event(.agent_end);
    try self.push_event(.{
        .agent_settled = .{ .aborted = (te.stop == .cancelled), .stop = te.stop },
    });

    if (te.stop == .cancelled or te.stop == .@"error") {
        // Never silently drop queued ACP steers on cancel/error: emit warnings before clearing.
        if (self.desc.wire == .acp and self.steer_queue.items.len > 0) {
            try self.drain_unanswered_steers_with_warnings();
        }
    }
}

/// Atomically drains pending ACP steers for mid-turn MCP piggybacking, records them in
/// `self.record` for fold/restart handoff, and clears `steer_queue` so `turn_end` never
/// duplicates them.
pub fn take_queued_steers_for_piggyback(
    self: *Session,
    arena: Allocator,
) Allocator.Error![]PiggybackSteer {
    if (self.desc.wire != .acp or self.steer_queue.items.len == 0) return &.{};
    const out = try arena.alloc(PiggybackSteer, self.steer_queue.items.len);
    for (self.steer_queue.items, 0..) |*st, i| {
        const txt = try st.plain_text(arena);
        out[i] = .{
            .id = try arena.dupe(u8, st.id),
            .text = txt,
            .mail_id = st.mail_id,
        };
        if (txt.len > 0) {
            try self.append_record_parts(&.{ "User (mid-turn steer): ", txt });
        }
    }
    self.clear_steer_queue();
    self.cancel_for_steer = false;
    return out;
}

/// Appends a piggybacked mid-turn notice to the verbatim session record.
pub fn record_piggyback_note(self: *Session, text: []const u8) Allocator.Error!void {
    if (text.len == 0) return;
    try self.append_record_parts(&.{ "Mid-turn notice:\n", text });
}

fn dispatch_prompt(self: *Session, owned: *const OwnedPrompt) Allocator.Error!void {
    assert(self.state == .ready);
    self.state = .in_turn;

    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const user_plain = try owned.plain_text(arena);
    try self.push_event(.agent_start);
    try self.push_event(.{ .message_start = .{ .role = .user, .text = user_plain } });
    try self.push_event(.{ .message_end = .{ .role = .user, .text = user_plain } });

    if (!owned.is_usage_only() and user_plain.len > 0) {
        try self.capture_session_goal(arena, user_plain);
        try self.append_record_parts(&.{ "User: ", user_plain });
    }

    const wire_blocks = try self.decorate_prompt_blocks(arena, owned);
    const out = try self.adapter.encode(arena, .{
        .prompt = .{ .id = owned.id, .blocks = wire_blocks },
    });
    try self.send_lines(out.lines);
    try self.handle_adapter_events(out.events);
}

fn combine_acp_steers(self: *Session) Allocator.Error!OwnedPrompt {
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var combined: std.ArrayList(wire.Block) = .empty;
    var first_id: []const u8 = "";
    for (self.steer_queue.items, 0..) |*st, idx| {
        if (idx == 0) first_id = st.id;
        for (st.blocks) |blk| {
            switch (blk) {
                .text => |t| try combined.append(arena, .{ .text = t }),
                .image => |img| try combined.append(arena, .{
                    .image = .{ .media_type = img.media_type, .data = img.data },
                }),
            }
        }
    }
    const merged = try OwnedPrompt.clone(self.gpa, first_id, combined.items);
    self.clear_steer_queue();
    return merged;
}

fn flush_acp_steers_as_one_prompt(self: *Session) Allocator.Error!void {
    var merged = try self.combine_acp_steers();
    defer merged.deinit(self.gpa);
    try self.dispatch_prompt(&merged);
}

fn move_acp_steers_to_held_prompt(self: *Session) Allocator.Error!void {
    const merged = try self.combine_acp_steers();
    if (self.held_prompt) |*old| old.deinit(self.gpa);
    self.held_prompt = merged;
}

fn restart_for_acp_steers(self: *Session) Allocator.Error!void {
    try self.move_acp_steers_to_held_prompt();
    if (self.pending_handoff.len == 0 and self.record.items.len > 0) {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const handoff = try self.build_restart_handoff(arena_state.allocator());
        if (handoff.len > 0) try set_owned(self.gpa, &self.pending_handoff, handoff);
    }
    self.state = .idle;
    self.start_attempts = 0;
    try self.start_child(false);
}

fn hash_rules_block(rules: []const u8) u64 {
    return std.hash.Wyhash.hash(0, rules);
}

fn needs_rules_block(self: *const Session, is_usage: bool) bool {
    if (is_usage or self.desc.rules_place != .every_prompt or self.rules_block.len == 0) {
        return false;
    }
    if (self.pending_handoff.len > 0) return true;
    const current_hash = hash_rules_block(self.rules_block);
    return self.sent_rules_hash == null or self.sent_rules_hash.? != current_hash;
}

fn decorate_prompt_blocks(
    self: *Session,
    arena: Allocator,
    owned: *const OwnedPrompt,
) Allocator.Error![]wire.Block {
    var out: std.ArrayList(wire.Block) = .empty;
    const is_usage = owned.is_usage_only();
    const include_rules = self.needs_rules_block(is_usage);

    // Handoff (if any) goes once before the next non-/usage prompt, bounded across all wires
    // so an oversized handoff never crowds out or truncates `rules_block` or the user's prompt.
    if (!is_usage and self.pending_handoff.len > 0) {
        const rules_len: usize = if (include_rules) self.rules_block.len else 0;
        var user_text_len: usize = 0;
        for (owned.blocks) |blk| {
            switch (blk) {
                .text => |t| user_text_len += t.len,
                .image => {},
            }
        }
        const safe_cap = prompt_safe_bytes(self.desc.wire);
        const handoff_budget = safe_cap -| (rules_len + user_text_len);
        if (handoff_budget > 0) {
            const trimmed = try trim_handoff_to_budget(
                arena,
                self.pending_handoff,
                handoff_budget,
            );
            if (trimmed.len > 0) {
                try out.append(arena, .{ .text = trimmed });
            }
        }
        free_slice(self.gpa, &self.pending_handoff);
    }

    // Rule 11: rules_place == .every_prompt injects `rules_block` once per live child session
    // (and again after restart, fold, handoff, or a content change), skipped for /usage.
    if (include_rules) {
        try out.append(arena, .{ .text = self.rules_block });
        self.sent_rules_hash = hash_rules_block(self.rules_block);
    }

    for (owned.blocks) |blk| {
        switch (blk) {
            .text => |t| try out.append(arena, .{ .text = t }),
            .image => |img| try out.append(arena, .{
                .image = .{ .media_type = img.media_type, .data = img.data },
            }),
        }
    }
    return out.items;
}

fn ensure_assistant_message_open(self: *Session) Allocator.Error!void {
    if (self.message_open) return;
    self.message_open = true;
    self.assistant_text.clearRetainingCapacity();
    self.assistant_thinking.clearRetainingCapacity();
    try self.push_event(.{ .message_start = .{ .role = .assistant } });
}

fn close_open_assistant_message(
    self: *Session,
    stop: wire.TurnStop,
    err_msg: []const u8,
) Allocator.Error!void {
    if (!self.message_open) {
        if (err_msg.len == 0 and stop != .cancelled) return;
        try self.ensure_assistant_message_open();
    }
    self.message_open = false;
    if (self.assistant_text.items.len > 0) {
        try self.append_record_parts(&.{ "Assistant: ", self.assistant_text.items });
    }
    try self.push_event(.{
        .message_end = .{
            .role = .assistant,
            .text = self.assistant_text.items,
            .thinking = self.assistant_thinking.items,
            .stop = stop,
            .error_message = err_msg,
        },
    });
    self.assistant_text.clearRetainingCapacity();
    self.assistant_thinking.clearRetainingCapacity();
}

/// Fails the held prompt, or ends the turn that ran in state `was`, after a fatal error.
fn fail_turn(self: *Session, was: State, err_msg: []const u8) Allocator.Error!void {
    assert(self.state == .dead);
    if (self.held_prompt) |*hp| {
        hp.deinit(self.gpa);
        self.held_prompt = null;
        try self.emit_turn_failure(err_msg);
        return;
    }
    switch (was) {
        .in_turn, .cancelling => {
            try self.close_open_assistant_message(.@"error", err_msg);
            try self.drain_unanswered_steers_with_warnings();
            try self.push_event(.agent_end);
            try self.push_event(.{ .agent_settled = .{ .aborted = false } });
        },
        .idle, .starting, .ready, .folding, .dead => {},
    }
}

fn emit_turn_failure(self: *Session, err_msg: []const u8) Allocator.Error!void {
    try self.push_event(.agent_start);
    try self.push_event(.{ .message_start = .{ .role = .assistant } });
    try self.push_event(.{
        .message_end = .{
            .role = .assistant,
            .text = "",
            .stop = .@"error",
            .error_message = err_msg,
        },
    });
    try self.push_event(.agent_end);
    try self.push_event(.{ .agent_settled = .{ .aborted = false } });
}

fn drain_unanswered_steers_with_warnings(self: *Session) Allocator.Error!void {
    if (self.steer_queue.items.len == 0) return;
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for (self.steer_queue.items) |*st| {
        const txt = try st.plain_text(arena);
        const warn = try std.fmt.allocPrint(
            arena,
            "{s} ended before it answered this message; send it again: {s}",
            .{ self.desc.product, txt },
        );
        try self.push_event(.{
            .notice = .{ .level = .warning, .text = warn },
        });
    }
    self.clear_steer_queue();
}

fn build_restart_handoff(self: *const Session, arena: Allocator) Allocator.Error![]u8 {
    return build_restart_handoff_capped(
        arena,
        self.record.items,
        handoff_max_bytes(self.desc.wire),
    );
}

fn build_restart_handoff_capped(
    arena: Allocator,
    entries: []const []u8,
    cap: usize,
) Allocator.Error![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    if (entries.len == 0 or cap <= RECENT_HEAD.len) return buf.items;
    var budget = cap - RECENT_HEAD.len;
    var first: usize = entries.len;
    while (first > 0) {
        const entry_cost = entries[first - 1].len + 2;
        if (entry_cost > budget) break;
        budget -= entry_cost;
        first -= 1;
    }

    if (first < entries.len) {
        try buf.appendSlice(arena, RECENT_HEAD);
        for (entries[first..]) |entry| {
            try buf.appendSlice(arena, entry);
            try buf.appendSlice(arena, "\n\n");
        }
        return buf.items;
    }

    // Even the single newest entry exceeded the cap: clip it cleanly so restart context survives.
    if (budget > 2) {
        const clipped = try clip_text_to_cap(arena, entries[entries.len - 1], budget - 2);
        if (clipped.len > 0) {
            try buf.appendSlice(arena, RECENT_HEAD);
            try buf.appendSlice(arena, clipped);
            try buf.appendSlice(arena, "\n\n");
        }
    }
    return buf.items;
}

/// Returns the longest suffix of `recent_body` starting on an entry (`"\n\n"`) boundary
/// that fits within `budget` bytes.
fn keep_newest_recent_tail(recent_body: []const u8, budget: usize) []const u8 {
    if (recent_body.len <= budget) return recent_body;
    if (budget == 0) return "";
    const min_start = recent_body.len - budget;
    const search_from = min_start -| 2;
    const rel_idx = std.mem.find(u8, recent_body[search_from..], "\n\n") orelse return "";
    const start = search_from + rel_idx + 2;
    if (start >= recent_body.len) return "";
    return recent_body[start..];
}

/// Trims `handoff` to at most `max_bytes` by dropping the oldest verbatim entries after
/// `RECENT_HEAD` first, preserving the summary/ledger prefix whenever possible.
fn trim_handoff_to_budget(
    arena: Allocator,
    handoff: []const u8,
    max_bytes: usize,
) Allocator.Error![]u8 {
    if (handoff.len <= max_bytes) return arena.dupe(u8, handoff);
    if (max_bytes == 0) return arena.dupe(u8, "");

    if (std.mem.find(u8, handoff, RECENT_HEAD)) |head_idx| {
        const prefix_end = if (head_idx >= 2 and
            handoff[head_idx - 2] == '\n' and handoff[head_idx - 1] == '\n')
            head_idx - 2
        else
            head_idx;
        const prefix = handoff[0..prefix_end];
        const sep = handoff[prefix_end..head_idx];
        const recent_body = handoff[head_idx + RECENT_HEAD.len ..];

        const header_cost = prefix.len + sep.len + RECENT_HEAD.len;
        if (header_cost < max_bytes and recent_body.len > 0) {
            const recent_budget = max_bytes - header_cost;
            const kept_recent = keep_newest_recent_tail(recent_body, recent_budget);
            if (kept_recent.len > 0) {
                var out: std.ArrayList(u8) = .empty;
                try out.appendSlice(arena, prefix);
                try out.appendSlice(arena, sep);
                try out.appendSlice(arena, RECENT_HEAD);
                try out.appendSlice(arena, kept_recent);
                return out.items;
            }
        }

        if (prefix.len > 0) {
            return clip_text_to_cap(arena, prefix, max_bytes);
        }

        if (max_bytes > RECENT_HEAD.len) {
            const clipped = try clip_text_to_cap(arena, recent_body, max_bytes - RECENT_HEAD.len);
            if (clipped.len > 0) {
                var out: std.ArrayList(u8) = .empty;
                try out.appendSlice(arena, RECENT_HEAD);
                try out.appendSlice(arena, clipped);
                return out.items;
            }
        }
        return clip_text_to_cap(arena, handoff, max_bytes);
    }

    return clip_text_to_cap(arena, handoff, max_bytes);
}

fn is_allowed_product_tool(self: *const Session, raw_name: []const u8) bool {
    if (std.mem.eql(u8, raw_name, self.desc.tool_name)) return true;
    for (self.desc.inert_tools) |inert| {
        if (std.mem.eql(u8, raw_name, inert)) return true;
    }
    return false;
}

fn is_allowed_normalized_tool(self: *const Session, name: []const u8) bool {
    if (std.mem.eql(u8, name, wire.CODEMODE_TOOL)) return true;
    return self.is_allowed_product_tool(name);
}

fn append_record_parts(self: *Session, parts: []const []const u8) Allocator.Error!void {
    const entry = try std.mem.concat(self.gpa, u8, parts);
    errdefer self.gpa.free(entry);
    try self.record.append(self.gpa, entry);
}

fn clear_steer_queue(self: *Session) void {
    for (self.steer_queue.items) |*s| s.deinit(self.gpa);
    self.steer_queue.clearRetainingCapacity();
}

fn clear_open_tools(self: *Session) void {
    var it = self.open_tools.iterator();
    while (it.next()) |kv| {
        self.gpa.free(kv.key_ptr.*);
        self.gpa.free(kv.value_ptr.*);
    }
    self.open_tools.clearRetainingCapacity();
    free_slice(self.gpa, &self.active_codemode_id);
}

fn set_owned(gpa: Allocator, slot: *[]u8, value: []const u8) Allocator.Error!void {
    if (value.len == 0) {
        free_slice(gpa, slot);
        return;
    }
    const dup = try gpa.dupe(u8, value);
    if (slot.*.len > 0) gpa.free(slot.*);
    slot.* = dup;
}

fn free_slice(gpa: Allocator, slot: *[]u8) void {
    if (slot.*.len > 0) {
        gpa.free(slot.*);
        slot.* = &.{};
    }
}

fn clone_event(arena: Allocator, ev: SessionEvent) Allocator.Error!SessionEvent {
    return switch (ev) {
        .agent_start => .agent_start,
        .request_start => .request_start,
        .message_start => |m| .{
            .message_start = .{
                .role = m.role,
                .text = try arena.dupe(u8, m.text),
            },
        },
        .message_delta => |d| .{
            .message_delta = .{
                .kind = d.kind,
                .delta = try arena.dupe(u8, d.delta),
            },
        },
        .message_end => |m| .{
            .message_end = .{
                .role = m.role,
                .text = try arena.dupe(u8, m.text),
                .thinking = try arena.dupe(u8, m.thinking),
                .stop = m.stop,
                .error_message = try arena.dupe(u8, m.error_message),
            },
        },
        .model_call_end => |m| .{
            .model_call_end = .{
                .stop = m.stop,
                .model = try arena.dupe(u8, m.model),
                .usage = m.usage,
                .ttft_ms = m.ttft_ms,
            },
        },
        .turn_usage => |u| .{ .turn_usage = u },
        .tool_execution_start => |t| .{
            .tool_execution_start = .{
                .call_id = try arena.dupe(u8, t.call_id),
                .name = try arena.dupe(u8, t.name),
                .args = try arena.dupe(u8, t.args),
            },
        },
        .tool_execution_end => |t| .{
            .tool_execution_end = .{
                .call_id = try arena.dupe(u8, t.call_id),
                .name = try arena.dupe(u8, t.name),
                .text = try arena.dupe(u8, t.text),
                .is_error = t.is_error,
            },
        },
        .agent_end => .agent_end,
        .agent_settled => |s| .{ .agent_settled = s },
        .compaction_start => |c| .{ .compaction_start = c },
        .compaction_end => |c| .{
            .compaction_end = .{
                .reason = c.reason,
                .summary = try arena.dupe(u8, c.summary),
                .tokens_before = c.tokens_before,
                .tokens_after = c.tokens_after,
                .aborted = c.aborted,
                .error_message = try arena.dupe(u8, c.error_message),
            },
        },
        .stats_updated => |s| .{
            .stats_updated = .{
                .provider = try arena.dupe(u8, s.provider),
                .model = try arena.dupe(u8, s.model),
                .input = s.input,
                .output = s.output,
                .cache_read = s.cache_read,
                .cache_write = s.cache_write,
                .thought = s.thought,
                .cost = s.cost,
                .context_used = s.context_used,
                .context_size = s.context_size,
            },
        },
        .notice => |n| .{
            .notice = .{
                .level = n.level,
                .text = try arena.dupe(u8, n.text),
            },
        },
        .auth_required => |a| .{
            .auth_required = .{
                .url = try arena.dupe(u8, a.url),
                .hint = try arena.dupe(u8, a.hint),
                .waiting = a.waiting,
            },
        },
        .limit => |l| .{
            .limit = .{
                .text = try arena.dupe(u8, l.text),
                .resets_at = l.resets_at,
                .status = l.status,
            },
        },
    };
}

// ---------------------------------------------------------------------------
// Tests (Rules 1-12 using FakeAdapter and FakeChild)
// ---------------------------------------------------------------------------

const testing = std.testing;

const FakeChild = struct {
    gpa: Allocator,
    start_count: u32 = 0,
    stop_count: u32 = 0,
    fail_starts_remaining: u32 = 0,
    fail_text: []const u8 = "spawn failed",
    last_resume: []u8 = &.{},
    last_effort: []u8 = &.{},
    last_fresh: bool = false,
    written: std.ArrayList([]u8) = .empty,
    cancel_timer_armed_ms: ?u64 = null,

    fn init(gpa: Allocator) FakeChild {
        return .{ .gpa = gpa };
    }

    fn deinit(self: *FakeChild) void {
        if (self.last_resume.len > 0) self.gpa.free(self.last_resume);
        if (self.last_effort.len > 0) self.gpa.free(self.last_effort);
        for (self.written.items) |l| self.gpa.free(l);
        self.written.deinit(self.gpa);
    }

    fn ops(self: *FakeChild) ChildOps {
        const Wrap = struct {
            fn start_fn(ctx: *anyopaque, opts: ChildStartOptions) ChildStartResult {
                const fc: *FakeChild = @ptrCast(@alignCast(ctx));
                fc.start_count += 1;
                fc.last_fresh = opts.fresh_session;
                set_owned(fc.gpa, &fc.last_resume, opts.@"resume") catch
                    return .{ .failed = "oom" };
                set_owned(fc.gpa, &fc.last_effort, opts.effort) catch
                    return .{ .failed = "oom" };
                if (fc.fail_starts_remaining > 0) {
                    fc.fail_starts_remaining -= 1;
                    return .{ .failed = fc.fail_text };
                }
                return .ok;
            }
            fn write_fn(ctx: *anyopaque, line: []const u8) bool {
                const fc: *FakeChild = @ptrCast(@alignCast(ctx));
                const dup = fc.gpa.dupe(u8, line) catch return false;
                fc.written.append(fc.gpa, dup) catch {
                    fc.gpa.free(dup);
                    return false;
                };
                return true;
            }
            fn stop_fn(ctx: *anyopaque) void {
                const fc: *FakeChild = @ptrCast(@alignCast(ctx));
                fc.stop_count += 1;
            }
            fn arm_fn(ctx: *anyopaque, ms: u64) void {
                const fc: *FakeChild = @ptrCast(@alignCast(ctx));
                fc.cancel_timer_armed_ms = ms;
            }
            fn disarm_fn(ctx: *anyopaque) void {
                const fc: *FakeChild = @ptrCast(@alignCast(ctx));
                fc.cancel_timer_armed_ms = null;
            }
        };
        return .{
            .ctx = self,
            .start_fn = Wrap.start_fn,
            .write_line_fn = Wrap.write_fn,
            .stop_fn = Wrap.stop_fn,
            .arm_cancel_timer_fn = Wrap.arm_fn,
            .cancel_timer_fn = Wrap.disarm_fn,
        };
    }
};

/// Minimal deterministic fake adapter driven by simple command/line directives in tests.
const FakeAdapter = struct {
    gpa: Allocator,
    level_triggers_restart: bool = false,
    permission_answers: std.ArrayList([]u8) = .empty,

    fn init(gpa: Allocator) FakeAdapter {
        return .{ .gpa = gpa };
    }

    fn deinit(self: *FakeAdapter) void {
        for (self.permission_answers.items) |a| self.gpa.free(a);
        self.permission_answers.deinit(self.gpa);
    }

    fn wire_adapter(self: *FakeAdapter) WireAdapter {
        const Wrap = struct {
            fn enc(
                ctx: *anyopaque,
                arena: Allocator,
                cmd: wire.Command,
            ) Allocator.Error!wire.Output {
                const fa: *FakeAdapter = @ptrCast(@alignCast(ctx));
                var lines: std.ArrayList([]const u8) = .empty;
                var events: std.ArrayList(wire.Event) = .empty;
                switch (cmd) {
                    .start => try lines.append(arena, "START"),
                    .prompt => |p| {
                        var buf: std.ArrayList(u8) = .empty;
                        try buf.appendSlice(arena, "PROMPT:");
                        for (p.blocks, 0..) |b, i| {
                            if (i > 0) try buf.append(arena, '|');
                            switch (b) {
                                .text => |t| try buf.appendSlice(arena, t),
                                .image => try buf.appendSlice(arena, "<img/>"),
                            }
                        }
                        try lines.append(arena, buf.items);
                    },
                    .steer => |s| {
                        var buf: std.ArrayList(u8) = .empty;
                        try buf.appendSlice(arena, "STEER:");
                        for (s.blocks, 0..) |b, i| {
                            if (i > 0) try buf.append(arena, '|');
                            switch (b) {
                                .text => |t| try buf.appendSlice(arena, t),
                                .image => try buf.appendSlice(arena, "<img/>"),
                            }
                        }
                        try lines.append(arena, buf.items);
                    },
                    .cancel => try lines.append(arena, "CANCEL"),
                    .set_model => |m| {
                        const ln = try std.fmt.allocPrint(arena, "MODEL:{s}", .{m.id});
                        try lines.append(arena, ln);
                    },
                    .set_level => |l| {
                        if (fa.level_triggers_restart) {
                            try events.append(
                                arena,
                                .{ .restart_needed = .{ .why = "level restart" } },
                            );
                        } else {
                            const ln = try std.fmt.allocPrint(arena, "LEVEL:{s}", .{l.level});
                            try lines.append(arena, ln);
                        }
                    },
                    .permission_answer => |ans| {
                        const line = try std.fmt.allocPrint(
                            arena,
                            "PERM:{s}:{s}",
                            .{ ans.id, if (ans.allow) "allow" else "deny" },
                        );
                        try fa.permission_answers.append(fa.gpa, try fa.gpa.dupe(u8, line));
                        try lines.append(arena, line);
                    },
                    .close => try lines.append(arena, "CLOSE"),
                }
                return .{ .lines = lines.items, .events = events.items };
            }

            fn dec(
                ctx: *anyopaque,
                arena: Allocator,
                line: []const u8,
            ) Allocator.Error!wire.Output {
                _ = ctx;
                var events: std.ArrayList(wire.Event) = .empty;
                if (std.mem.startsWith(u8, line, "READY:")) {
                    try events.append(arena, .{ .ready = .{ .session_id = line["READY:".len..] } });
                } else if (std.mem.startsWith(u8, line, "TOOLS:")) {
                    var names: std.ArrayList([]const u8) = .empty;
                    var it = std.mem.splitScalar(u8, line["TOOLS:".len..], ',');
                    while (it.next()) |n| {
                        if (n.len > 0) try names.append(arena, n);
                    }
                    try events.append(arena, .{ .tools_seen = .{ .names = names.items } });
                } else if (std.mem.startsWith(u8, line, "TEXT:")) {
                    try events.append(arena, .{ .text_delta = line["TEXT:".len..] });
                } else if (std.mem.startsWith(u8, line, "TOOL_START:")) {
                    var it = std.mem.splitScalar(u8, line["TOOL_START:".len..], '|');
                    const id = it.next() orelse "";
                    const name = it.next() orelse "";
                    const args = it.next() orelse "{}";
                    try events.append(
                        arena,
                        .{ .tool_start = .{ .id = id, .name = name, .args = args } },
                    );
                } else if (std.mem.startsWith(u8, line, "TOOL_END:")) {
                    var it = std.mem.splitScalar(u8, line["TOOL_END:".len..], '|');
                    const id = it.next() orelse "";
                    const txt = it.next() orelse "";
                    try events.append(
                        arena,
                        .{ .tool_end = .{ .id = id, .text = txt, .is_error = false } },
                    );
                } else if (std.mem.startsWith(u8, line, "PERM:")) {
                    var it = std.mem.splitScalar(u8, line["PERM:".len..], '|');
                    const id = it.next() orelse "";
                    const tool = it.next() orelse "";
                    try events.append(arena, .{
                        .permission = .{ .id = id, .tool = tool, .input = "{}" },
                    });
                } else if (std.mem.startsWith(u8, line, "USAGE:")) {
                    var it = std.mem.splitScalar(u8, line["USAGE:".len..], ',');
                    const inp = std.fmt.parseInt(u64, it.next() orelse "0", 10) catch 0;
                    const outp = std.fmt.parseInt(u64, it.next() orelse "0", 10) catch 0;
                    const cr = std.fmt.parseInt(u64, it.next() orelse "0", 10) catch 0;
                    const cw = std.fmt.parseInt(u64, it.next() orelse "0", 10) catch 0;
                    try events.append(arena, .{
                        .usage = .{
                            .input = inp,
                            .output = outp,
                            .cache_read = cr,
                            .cache_write = cw,
                        },
                    });
                } else if (std.mem.startsWith(u8, line, "CONTEXT:")) {
                    var it = std.mem.splitScalar(u8, line["CONTEXT:".len..], ',');
                    const used = std.fmt.parseInt(u64, it.next() orelse "0", 10) catch 0;
                    const size = std.fmt.parseInt(u64, it.next() orelse "0", 10) catch 0;
                    try events.append(arena, .{ .context = .{ .used = used, .size = size } });
                } else if (std.mem.eql(u8, line, "TURN_END")) {
                    try events.append(arena, .{ .turn_end = .{ .stop = .end_turn } });
                } else if (std.mem.eql(u8, line, "TURN_CANCELLED")) {
                    try events.append(arena, .{ .turn_end = .{ .stop = .cancelled } });
                }
                return .{ .events = events.items };
            }

            fn err_line(
                ctx: *anyopaque,
                arena: Allocator,
                text: []const u8,
            ) Allocator.Error![]const wire.Event {
                _ = ctx;
                _ = arena;
                _ = text;
                return &.{};
            }
        };
        return .{
            .ctx = self,
            .encode_fn = Wrap.enc,
            .decode_fn = Wrap.dec,
            .stderr_line_fn = Wrap.err_line,
        };
    }
};

fn test_descriptor(wire_kind: descriptor.Wire) Descriptor {
    return .{
        .id = if (wire_kind == .stream_json) "claude-code" else "antigravity",
        .product = if (wire_kind == .stream_json) "Claude Code" else "Antigravity",
        .exe_names = &.{"fake"},
        .min_version = .{ .major = 1, .minor = 0, .patch = 0 },
        .wire = wire_kind,
        .tool_name = if (wire_kind == .stream_json) "mcp__ymir__codemode" else "mcp_ymir_codemode",
        .inert_tools = if (wire_kind == .acp)
            &.{ "manage_task", "list_resources", "read_resource" }
        else
            &.{},
        .window_default = if (wire_kind == .stream_json) 200_000 else 1_048_576,
        .login_hint = "sign in",
        .rules_place = if (wire_kind == .stream_json) .system else .every_prompt,
        .levers = descriptor.Levers.ALL,
    };
}

fn free_events(gpa: Allocator, evs: []OwnedEvent) void {
    for (evs) |*e| e.deinit();
    gpa.free(evs);
}

// no reference test: backend/session.zig is a new P8 L4 module absent at a0301b53d
test "backend_session rule 1: warm start holds prompt and queues steers" {
    const desc = test_descriptor(.acp);
    var child = FakeChild.init(testing.allocator);
    defer child.deinit();
    var fake = FakeAdapter.init(testing.allocator);
    defer fake.deinit();

    var sess = try Session.init(testing.allocator, &desc, fake.wire_adapter(), child.ops(), .{});
    defer sess.deinit();

    try sess.open();
    try testing.expectEqual(State.starting, sess.state);
    try testing.expectEqual(@as(u32, 1), child.start_count);

    // First prompt held; second queued as steer.
    try sess.prompt("p1", &.{.{ .text = "first" }});
    try sess.prompt("p2", &.{.{ .text = "second" }});
    try testing.expectEqual(@as(usize, 1), sess.steer_queue_len());
    // Only START was sent so far, not PROMPT.
    try testing.expectEqual(@as(usize, 1), child.written.items.len);

    // Ready dispatches the held prompt immediately.
    try sess.on_line("READY:s1");
    try testing.expectEqual(State.in_turn, sess.state);
    try testing.expectEqual(@as(usize, 2), child.written.items.len);
    try testing.expectEqualStrings("PROMPT:first", child.written.items[1]);
}

// no reference test: backend/session.zig is a new P8 L4 module absent at a0301b53d
test "backend_session rule 2: steer sends on stream_json and queues on acp" {
    // 1. stream_json sends steer immediately and tracks in queue until result.
    {
        const desc = test_descriptor(.stream_json);
        var child = FakeChild.init(testing.allocator);
        defer child.deinit();
        var fake = FakeAdapter.init(testing.allocator);
        defer fake.deinit();
        var sess = try Session.init(
            testing.allocator,
            &desc,
            fake.wire_adapter(),
            child.ops(),
            .{},
        );
        defer sess.deinit();

        try sess.open();
        try sess.on_line("READY:s-claude");
        try sess.prompt("p1", &.{.{ .text = "hello" }});
        try sess.steer("s1", &.{.{ .text = "mid-turn steer" }});

        try testing.expectEqual(@as(usize, 1), sess.steer_queue_len());
        try testing.expectEqualStrings("STEER:mid-turn steer", child.written.items[2]);

        try sess.on_line("TURN_END");
        try testing.expectEqual(@as(usize, 0), sess.steer_queue_len());
        try testing.expectEqual(State.ready, sess.state);
    }

    // 2a. acp with tool call in flight holds steers (no cancel) and flushes after turn_end.
    {
        const desc = test_descriptor(.acp);
        var child = FakeChild.init(testing.allocator);
        defer child.deinit();
        var fake = FakeAdapter.init(testing.allocator);
        defer fake.deinit();
        var sess = try Session.init(
            testing.allocator,
            &desc,
            fake.wire_adapter(),
            child.ops(),
            .{},
        );
        defer sess.deinit();

        try sess.open();
        try sess.on_line("READY:s-agy");
        try sess.prompt("p1", &.{.{ .text = "hello" }});
        try sess.on_line("TOOL_START:c1|codemode|{}");
        try sess.steer("s1", &.{.{ .text = "one" }});
        try sess.steer("s2", &.{.{ .text = "two" }});

        // Tool call is executing: no cancel sent, steers wait for MCP piggyback or turn_end.
        try testing.expectEqual(@as(usize, 2), child.written.items.len);
        try testing.expectEqual(State.in_turn, sess.state);
        try testing.expectEqual(@as(usize, 2), sess.steer_queue_len());

        // On turn_end, queued steers go as ONE prompt in order without settling early.
        try sess.on_line("TURN_END");
        try testing.expectEqual(State.in_turn, sess.state);
        try testing.expectEqual(@as(usize, 0), sess.steer_queue_len());
        try testing.expectEqualStrings("PROMPT:one|two", child.written.items[2]);
    }

    // 2b. acp non-urgent steer/notice with no tool in flight stays queued (no cancel/restart)
    // and flushes on the SAME live child when turn_end arrives.
    {
        const desc = test_descriptor(.acp);
        var child = FakeChild.init(testing.allocator);
        defer child.deinit();
        var fake = FakeAdapter.init(testing.allocator);
        defer fake.deinit();
        var sess = try Session.init(
            testing.allocator,
            &desc,
            fake.wire_adapter(),
            child.ops(),
            .{},
        );
        defer sess.deinit();

        try sess.open();
        try sess.on_line("READY:s-agy");
        try sess.prompt("p1", &.{.{ .text = "hello" }});
        try sess.on_line("TEXT:partial reply");
        try sess.steer("s1", &.{.{ .text = "[ymir mail] fyi" }});
        try sess.steer("s2", &.{.{ .text = "[ymir disk] low space" }});

        // Non-urgent notices do NOT send CANCEL or restart the child.
        try testing.expectEqual(@as(usize, 2), child.written.items.len);
        try testing.expectEqual(State.in_turn, sess.state);
        try testing.expect(!sess.cancel_for_steer);
        try testing.expectEqual(@as(u32, 1), child.start_count);
        try testing.expectEqual(@as(usize, 2), sess.steer_queue_len());

        // Normal turn_end flushes queued notices on the same live child without restart.
        try sess.on_line("TURN_END");
        try testing.expectEqual(State.in_turn, sess.state);
        try testing.expectEqual(@as(u32, 1), child.start_count);
        try testing.expectEqual(@as(usize, 0), sess.steer_queue_len());
        try testing.expectEqualStrings(
            "PROMPT:[ymir mail] fyi|[ymir disk] low space",
            child.written.items[2],
        );

        try sess.on_line("TURN_END");
        try testing.expectEqual(State.ready, sess.state);
    }

    // 2c. acp urgent steer with no tool in flight cancels active prompt and reprompts on cancel.
    {
        const desc = test_descriptor(.acp);
        var child = FakeChild.init(testing.allocator);
        defer child.deinit();
        var fake = FakeAdapter.init(testing.allocator);
        defer fake.deinit();
        var sess = try Session.init(
            testing.allocator,
            &desc,
            fake.wire_adapter(),
            child.ops(),
            .{},
        );
        defer sess.deinit();

        try sess.open();
        try sess.on_line("READY:s-agy");
        try sess.prompt("p1", &.{.{ .text = "hello" }});
        try sess.on_line("TEXT:partial reply");
        try sess.steer_urgent("s1", &.{.{ .text = "one" }});
        try sess.steer_urgent("s2", &.{.{ .text = "two" }});

        // First urgent steer triggers one CANCEL; second queues without duplicate CANCEL.
        try testing.expectEqual(@as(usize, 3), child.written.items.len);
        try testing.expectEqualStrings("CANCEL", child.written.items[2]);
        try testing.expectEqual(State.cancelling, sess.state);
        try testing.expect(sess.cancel_for_steer);
        try testing.expectEqual(@as(usize, 2), sess.steer_queue_len());

        // Drain earlier events before cancelled turn_end.
        const before = try sess.take_events();
        free_events(testing.allocator, before);

        // Cancelled turn_end does NOT settle or fail; it reprompts queued steers immediately.
        try sess.on_line("TURN_CANCELLED");
        try testing.expectEqual(State.in_turn, sess.state);
        try testing.expect(!sess.cancel_for_steer);
        try testing.expectEqual(@as(usize, 0), sess.steer_queue_len());
        try testing.expectEqualStrings("PROMPT:one|two", child.written.items[3]);

        const mid = try sess.take_events();
        defer free_events(testing.allocator, mid);
        for (mid) |ev| {
            try testing.expect(ev.event != .agent_settled);
        }

        // Final turn_end settles cleanly.
        try sess.on_line("TURN_END");
        try testing.expectEqual(State.ready, sess.state);
        const end_evs = try sess.take_events();
        defer free_events(testing.allocator, end_evs);
        var settled_ok = false;
        for (end_evs) |ev| {
            if (ev.event == .agent_settled and !ev.event.agent_settled.aborted) {
                settled_ok = true;
            }
        }
        try testing.expect(settled_ok);
    }
}

// no reference test: backend/session.zig is a new P8 L4 module absent at a0301b53d
test "backend_session rule 3: perm allows codemode and denies others once" {
    const desc = test_descriptor(.stream_json);
    var child = FakeChild.init(testing.allocator);
    defer child.deinit();
    var fake = FakeAdapter.init(testing.allocator);
    defer fake.deinit();
    var sess = try Session.init(testing.allocator, &desc, fake.wire_adapter(), child.ops(), .{});
    defer sess.deinit();

    try sess.open();
    try sess.on_line("READY:s1");
    try sess.on_line("PERM:1|codemode");
    try sess.on_line("PERM:2|Bash");
    try sess.on_line("PERM:3|Bash");

    try testing.expectEqual(@as(usize, 3), fake.permission_answers.items.len);
    try testing.expectEqualStrings("PERM:1:allow", fake.permission_answers.items[0]);
    try testing.expectEqualStrings("PERM:2:deny", fake.permission_answers.items[1]);
    try testing.expectEqualStrings("PERM:3:deny", fake.permission_answers.items[2]);

    const evs = try sess.take_events();
    defer free_events(testing.allocator, evs);
    var warn_count: usize = 0;
    for (evs) |e| {
        if (e.event == .notice and e.event.notice.level == .warning) {
            warn_count += 1;
            try testing.expectEqualStrings(
                "Claude Code asked for Bash; only codemode runs here",
                e.event.notice.text,
            );
        }
    }
    try testing.expectEqual(@as(usize, 1), warn_count);
}

// no reference test: backend/session.zig is a new P8 L4 module absent at a0301b53d
test "backend_session rule 4: conformance stops on extra tools_seen and ACP" {
    // 1. stream_json tools_seen with extra tool stops child at ready.
    {
        const desc = test_descriptor(.stream_json);
        var child = FakeChild.init(testing.allocator);
        defer child.deinit();
        var fake = FakeAdapter.init(testing.allocator);
        defer fake.deinit();
        var sess = try Session.init(
            testing.allocator,
            &desc,
            fake.wire_adapter(),
            child.ops(),
            .{},
        );
        defer sess.deinit();

        try sess.open();
        try sess.on_line("TOOLS:mcp__ymir__codemode,Bash,Edit");
        try sess.on_line("READY:s1");

        try testing.expectEqual(State.dead, sess.state);
        try testing.expectEqual(@as(u32, 1), child.stop_count);

        const evs = try sess.take_events();
        defer free_events(testing.allocator, evs);
        var saw_err = false;
        for (evs) |e| {
            if (e.event == .notice and e.event.notice.level == .@"error") {
                saw_err = true;
                try testing.expectEqualStrings(
                    "Claude Code offered tools other than codemode (Bash, Edit); " ++
                        "the backend does not run",
                    e.event.notice.text,
                );
            }
        }
        try testing.expect(saw_err);
    }

    // 2. ACP inert_tools allowed; the first disallowed tool stops the child.
    {
        const desc = test_descriptor(.acp);
        var child = FakeChild.init(testing.allocator);
        defer child.deinit();
        var fake = FakeAdapter.init(testing.allocator);
        defer fake.deinit();
        var sess = try Session.init(
            testing.allocator,
            &desc,
            fake.wire_adapter(),
            child.ops(),
            .{},
        );
        defer sess.deinit();

        try sess.open();
        try sess.on_line("READY:s2");
        try sess.prompt("p1", &.{.{ .text = "go" }});

        // Inert tool passes without error.
        try sess.on_line("TOOL_START:c0|manage_task|{}");
        try testing.expectEqual(State.in_turn, sess.state);

        // The first disallowed tool stops the child with the conformance error.
        try sess.on_line("TOOL_START:c1|bash|{}");
        try testing.expectEqual(State.dead, sess.state);
        try testing.expectEqual(@as(u32, 1), child.stop_count);

        const evs = try sess.take_events();
        defer free_events(testing.allocator, evs);
        var saw_err = false;
        for (evs) |e| {
            if (e.event == .notice and e.event.notice.level == .@"error") {
                saw_err = true;
                try testing.expectEqualStrings(
                    "Antigravity offered tools other than codemode (bash); " ++
                        "the backend does not run",
                    e.event.notice.text,
                );
            }
        }
        try testing.expect(saw_err);
    }
}

// no reference test: the agy native tool route is new (antigravity-permissions-review.md)
test "backend_session rule 4: an agy native tool stops the child before its result shows" {
    const desc = test_descriptor(.acp);
    const Case = struct { update: []const u8, tool: []const u8 };
    const cases = [_]Case{
        // A native read with a plain title.
        .{
            .update = "{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"n1\"," ++
                "\"name\":\"read_file\",\"title\":\"Read secret.txt\",\"kind\":\"read\"," ++
                "\"status\":\"in_progress\"}",
            .tool = "read_file",
        },
        // A native run whose model-written title ends like the codemode tool.
        .{
            .update = "{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"n1\"," ++
                "\"name\":\"run_command\",\"title\":\"Run echo mcp_ymir_codemode\"," ++
                "\"kind\":\"execute\",\"status\":\"in_progress\"}",
            .tool = "run_command",
        },
        // A tool_call with no name and no title: ymir cannot tell what runs, so it stops.
        .{
            .update = "{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"n1\"," ++
                "\"kind\":\"execute\",\"status\":\"in_progress\"}",
            .tool = "tool",
        },
        // No name: a title that only ends like the codemode tool does not pass.
        .{
            .update = "{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"n1\"," ++
                "\"title\":\"Run echo mcp_ymir_codemode\",\"status\":\"in_progress\"}",
            .tool = "Run echo mcp_ymir_codemode",
        },
        // No name: a codemode word without the exact tool name does not pass.
        .{
            .update = "{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"n1\"," ++
                "\"title\":\"Run codemode\",\"status\":\"in_progress\"}",
            .tool = "Run codemode",
        },
    };
    for (cases) |case| {
        var adapter = try AcpAdapter.init(testing.allocator, desc.tool_name, desc.login_hint);
        defer adapter.deinit();
        var child = FakeChild.init(testing.allocator);
        defer child.deinit();
        var sess = try Session.init(
            testing.allocator,
            &desc,
            .from_acp(&adapter),
            child.ops(),
            .{},
        );
        defer sess.deinit();

        try sess.open();
        try sess.on_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1}}");
        try sess.on_line("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"sessionId\":\"s1\"}}");
        try testing.expectEqual(State.ready, sess.state);
        try sess.prompt("p1", &.{.{ .text = "go" }});

        const start_line = try std.mem.concat(testing.allocator, u8, &.{
            "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":" ++
                "{\"sessionId\":\"s1\",\"update\":",
            case.update,
            "}}",
        });
        defer testing.allocator.free(start_line);
        try sess.on_line(start_line);

        // The first native tool stops the child: no second native effect can follow.
        try testing.expectEqual(State.dead, sess.state);
        try testing.expectEqual(@as(u32, 1), child.stop_count);

        // The native result that agy reports later is not shown as a tool result.
        try sess.on_line(
            "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":" ++
                "{\"sessionId\":\"s1\",\"update\":{\"sessionUpdate\":\"tool_call_update\"," ++
                "\"toolCallId\":\"n1\",\"status\":\"completed\",\"content\":[{\"type\":" ++
                "\"content\",\"content\":{\"type\":\"text\",\"text\":\"s3cret\"}}]}}}",
        );

        const expected = try std.fmt.allocPrint(
            testing.allocator,
            "Antigravity offered tools other than codemode ({s}); the backend does not run",
            .{case.tool},
        );
        defer testing.allocator.free(expected);
        const evs = try sess.take_events();
        defer free_events(testing.allocator, evs);
        var saw_err = false;
        for (evs) |e| {
            try testing.expect(e.event != .tool_execution_end);
            try testing.expect(e.event != .tool_execution_start);
            if (e.event == .notice and e.event.notice.level == .@"error") {
                saw_err = true;
                try testing.expectEqualStrings(expected, e.event.notice.text);
            }
        }
        try testing.expect(saw_err);
    }

    // A permission ask for a native run with a codemode-like title gets the deny option.
    {
        var adapter = try AcpAdapter.init(testing.allocator, desc.tool_name, desc.login_hint);
        defer adapter.deinit();
        var child = FakeChild.init(testing.allocator);
        defer child.deinit();
        var sess = try Session.init(
            testing.allocator,
            &desc,
            .from_acp(&adapter),
            child.ops(),
            .{},
        );
        defer sess.deinit();

        try sess.open();
        try sess.on_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1}}");
        try sess.on_line("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"sessionId\":\"s1\"}}");
        try sess.prompt("p1", &.{.{ .text = "go" }});
        try sess.on_line(
            "{\"jsonrpc\":\"2.0\",\"id\":\"7\",\"method\":\"session/request_permission\"," ++
                "\"params\":{\"sessionId\":\"s1\",\"toolCall\":{\"toolCallId\":\"n2\"," ++
                "\"name\":\"run_command\",\"title\":\"Run echo mcp_ymir_codemode\"}," ++
                "\"options\":[{\"optionId\":\"allow\",\"kind\":\"allow_once\"}," ++
                "{\"optionId\":\"deny\",\"kind\":\"reject_once\"}]}}",
        );
        try testing.expectEqualStrings(
            "{\"jsonrpc\":\"2.0\",\"id\":\"7\",\"result\":" ++
                "{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"deny\"}}}",
            child.written.items[child.written.items.len - 1],
        );
    }
}

// no reference test: backend/session.zig is a new P8 L4 module absent at a0301b53d
test "backend_session rule 5: cancel waits 2 s, stops on timeout and restarts" {
    const desc = test_descriptor(.stream_json);
    var child = FakeChild.init(testing.allocator);
    defer child.deinit();
    var fake = FakeAdapter.init(testing.allocator);
    defer fake.deinit();
    var sess = try Session.init(testing.allocator, &desc, fake.wire_adapter(), child.ops(), .{});
    defer sess.deinit();

    try sess.open();
    try sess.on_line("READY:s1");
    try sess.prompt("p1", &.{.{ .text = "work" }});

    try sess.cancel();
    try testing.expectEqual(State.cancelling, sess.state);
    try testing.expectEqual(@as(?u64, CANCEL_TIMEOUT_MS), child.cancel_timer_armed_ms);
    try testing.expectEqualStrings("CANCEL", child.written.items[2]);

    // Timeout expires -> child stopped, turn settled aborted, state idle.
    try sess.on_cancel_timeout();
    try testing.expectEqual(@as(u32, 1), child.stop_count);
    try testing.expectEqual(State.idle, sess.state);

    const evs = try sess.take_events();
    defer free_events(testing.allocator, evs);
    var saw_aborted = false;
    for (evs) |e| {
        if (e.event == .agent_settled and e.event.agent_settled.aborted) saw_aborted = true;
    }
    try testing.expect(saw_aborted);

    // Next prompt starts a new child.
    try sess.prompt("p2", &.{.{ .text = "again" }});
    try testing.expectEqual(@as(u32, 2), child.start_count);
}

// no reference test: backend/session.zig is a new P8 L4 module absent at a0301b53d
test "backend_session rule 6: crash cancels turn, warns steers, 2nd fails" {
    const desc = test_descriptor(.stream_json);
    var child = FakeChild.init(testing.allocator);
    defer child.deinit();
    var fake = FakeAdapter.init(testing.allocator);
    defer fake.deinit();
    var sess = try Session.init(testing.allocator, &desc, fake.wire_adapter(), child.ops(), .{});
    defer sess.deinit();

    try sess.open();
    try sess.on_line("READY:s1");
    try sess.prompt("p1", &.{.{ .text = "run" }});
    try sess.steer("st1", &.{.{ .text = "keep this text" }});

    // Child crashes mid-turn.
    try sess.on_exit(137, null, null);
    try testing.expectEqual(State.idle, sess.state);
    try testing.expectEqual(@as(usize, 0), sess.steer_queue_len());

    const evs1 = try sess.take_events();
    defer free_events(testing.allocator, evs1);
    var saw_steer_warning = false;
    var saw_aborted = false;
    for (evs1) |e| {
        if (e.event == .notice and
            std.mem.indexOf(u8, e.event.notice.text, "keep this text") != null)
        {
            saw_steer_warning = true;
        }
        if (e.event == .agent_settled and e.event.agent_settled.aborted) saw_aborted = true;
    }
    try testing.expect(saw_steer_warning);
    try testing.expect(saw_aborted);

    // Two consecutive start failures fail the prompt with the start error text.
    child.fail_starts_remaining = 2;
    child.fail_text = "cannot launch binary";
    try sess.prompt("p2", &.{.{ .text = "retry" }});
    const evs2 = try sess.take_events();
    defer free_events(testing.allocator, evs2);
    var saw_start_err = false;
    for (evs2) |e| {
        if (e.event == .message_end and
            e.event.message_end.stop == .@"error" and
            std.mem.eql(u8, e.event.message_end.error_message, "cannot launch binary"))
        {
            saw_start_err = true;
        }
    }
    try testing.expect(saw_start_err);
}

// no reference test: backend/session.zig is a new P8 L4 module absent at a0301b53d
test "backend_session rule 7: stream_json resumes; acp restarts with handoff" {
    // 1. stream_json level change triggers restart_needed at turn boundary with --resume.
    {
        const desc = test_descriptor(.stream_json);
        var child = FakeChild.init(testing.allocator);
        defer child.deinit();
        var fake = FakeAdapter.init(testing.allocator);
        defer fake.deinit();
        fake.level_triggers_restart = true;
        var sess = try Session.init(
            testing.allocator,
            &desc,
            fake.wire_adapter(),
            child.ops(),
            .{},
        );
        defer sess.deinit();

        try sess.open();
        try sess.on_line("READY:claude-sess-42");
        try sess.prompt("p1", &.{.{ .text = "hi" }});
        try sess.set_level("high");

        // Still in turn; restart deferred until turn_end.
        try testing.expectEqual(@as(u32, 1), child.start_count);
        try sess.on_line("TURN_END");
        try testing.expectEqual(@as(u32, 2), child.start_count);
        try testing.expectEqualStrings("claude-sess-42", child.last_resume);
        try testing.expectEqualStrings("high", child.last_effort);
    }

    // 2. acp crash + next prompt starts fresh (no resume) and injects handoff built from record.
    {
        const desc = test_descriptor(.acp);
        var child = FakeChild.init(testing.allocator);
        defer child.deinit();
        var fake = FakeAdapter.init(testing.allocator);
        defer fake.deinit();
        var sess = try Session.init(
            testing.allocator,
            &desc,
            fake.wire_adapter(),
            child.ops(),
            .{},
        );
        defer sess.deinit();

        try sess.open();
        try sess.on_line("READY:agy-1");
        try sess.prompt("p1", &.{.{ .text = "remember alpha" }});
        try sess.on_line("TEXT:noted alpha");
        try sess.on_line("TURN_END");

        // Crash while idle; next prompt restarts fresh with handoff.
        try sess.on_exit(1, null, null);
        try sess.prompt("p2", &.{.{ .text = "continue" }});
        try testing.expectEqualStrings("", child.last_resume);
        try sess.on_line("READY:agy-2");
        const sent = child.written.items[child.written.items.len - 1];
        try testing.expect(std.mem.indexOf(u8, sent, "Recent conversation") != null);
        try testing.expect(std.mem.indexOf(u8, sent, "remember alpha") != null);
    }
}

// no reference test: backend/session.zig is a new P8 L4 module absent at a0301b53d
test "backend_session rule 8: usage and context stats track totals and descriptor id provider" {
    const desc = test_descriptor(.stream_json);
    var child = FakeChild.init(testing.allocator);
    defer child.deinit();
    var fake = FakeAdapter.init(testing.allocator);
    defer fake.deinit();
    var sess = try Session.init(testing.allocator, &desc, fake.wire_adapter(), child.ops(), .{});
    defer sess.deinit();

    try sess.open();
    try sess.on_line("READY:s1");
    try sess.on_line("USAGE:100,25,1000,50");
    try sess.on_line("CONTEXT:1150,1000000");

    try testing.expectEqualStrings("claude-code", sess.stats.provider);
    try testing.expectEqual(@as(u64, 100), sess.stats.input);
    try testing.expectEqual(@as(u64, 25), sess.stats.output);
    try testing.expectEqual(@as(u64, 1000), sess.stats.cache_read);
    try testing.expectEqual(@as(u64, 50), sess.stats.cache_write);
    try testing.expectEqual(@as(u64, 1150), sess.stats.context_used);
    try testing.expectEqual(@as(u64, 1_000_000), sess.stats.context_size);
}

// no reference test: backend/session.zig is a new P8 L4 module absent at a0301b53d
test "backend_session rule 9: tool row opens and prefers L2 on_result text" {
    const desc = test_descriptor(.acp);
    var child = FakeChild.init(testing.allocator);
    defer child.deinit();
    var fake = FakeAdapter.init(testing.allocator);
    defer fake.deinit();
    var sess = try Session.init(testing.allocator, &desc, fake.wire_adapter(), child.ops(), .{});
    defer sess.deinit();

    try sess.open();
    try sess.on_line("READY:s1");
    try sess.prompt("p1", &.{.{ .text = "run" }});
    try sess.on_line("TOOL_START:call-7|codemode|{\"code\":\"return 1\"}");
    try testing.expectEqualStrings("call-7", sess.active_codemode_call_id());

    // L2 MCP server reports real result text; product only reports short summary.
    try sess.on_mcp_result("call-7", "real L2 codemode output", false);
    try sess.on_line("TOOL_END:call-7|short product summary");
    try testing.expectEqualStrings("", sess.active_codemode_call_id());

    const evs = try sess.take_events();
    defer free_events(testing.allocator, evs);
    var saw_end = false;
    for (evs) |e| {
        if (e.event == .tool_execution_end) {
            saw_end = true;
            try testing.expectEqualStrings(
                "real L2 codemode output",
                e.event.tool_execution_end.text,
            );
        }
    }
    try testing.expect(saw_end);
}

// no reference test: backend/session.zig is a new P8 L4 module absent at a0301b53d
test "backend_session rule 10: record stores text, args and 4000B results" {
    const desc = test_descriptor(.stream_json);
    var child = FakeChild.init(testing.allocator);
    defer child.deinit();
    var fake = FakeAdapter.init(testing.allocator);
    defer fake.deinit();
    var sess = try Session.init(testing.allocator, &desc, fake.wire_adapter(), child.ops(), .{});
    defer sess.deinit();

    try sess.open();
    try sess.on_line("READY:s1");
    try sess.prompt("p1", &.{.{ .text = "check" }});
    try sess.on_line("TOOL_START:c1|codemode|{\"code\":\"x\"}");

    const huge = try testing.allocator.alloc(u8, 6000);
    defer testing.allocator.free(huge);
    @memset(huge, 'A');
    try sess.on_mcp_result("c1", huge, false);
    try sess.on_line("TOOL_END:c1|ignored");
    try sess.on_line("TEXT:all done");
    try sess.on_line("TURN_END");

    const recs = sess.record_entries();
    try testing.expectEqual(@as(usize, 4), recs.len);
    try testing.expectEqualStrings("User: check", recs[0]);
    try testing.expectEqualStrings("Tool call codemode: {\"code\":\"x\"}", recs[1]);
    try testing.expect(std.mem.indexOf(u8, recs[2], "2000 bytes cut") != null);
    try testing.expect(recs[2].len < 4100);
    try testing.expectEqualStrings("Assistant: all done", recs[3]);
}

// no reference test: backend/session.zig is a new P8 L4 module absent at a0301b53d
test "backend_session rule 11: rules_place system vs every_prompt /usage" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // rules_place == .system appends rules to system text.
    const sys_with = try Session.build_system_text(arena, "BASE", "RULES", .system);
    try testing.expectEqualStrings("BASE\n\nRULES", sys_with);
    const sys_without = try Session.build_system_text(arena, "BASE", "RULES", .every_prompt);
    try testing.expectEqualStrings("BASE", sys_without);

    // rules_place == .every_prompt prepends rules to normal prompts, skips /usage.
    const desc = test_descriptor(.acp);
    var child = FakeChild.init(testing.allocator);
    defer child.deinit();
    var fake = FakeAdapter.init(testing.allocator);
    defer fake.deinit();
    var sess = try Session.init(
        testing.allocator,
        &desc,
        fake.wire_adapter(),
        child.ops(),
        .{ .rules_block = "[rules]" },
    );
    defer sess.deinit();

    try sess.open();
    try sess.on_line("READY:s1");
    try sess.prompt("p1", &.{.{ .text = "/usage" }});
    try testing.expectEqualStrings("PROMPT:/usage", child.written.items[1]);
    try sess.on_line("TURN_END");

    try sess.prompt("p2", &.{.{ .text = "do work" }});
    try testing.expectEqualStrings("PROMPT:[rules]|do work", child.written.items[2]);
    try sess.on_line("TURN_END");

    // Same warm live ACP child with unchanged rules_block: do NOT re-inject identical rules.
    try sess.prompt("p3", &.{.{ .text = "next turn" }});
    try testing.expectEqualStrings("PROMPT:next turn", child.written.items[3]);
    try sess.on_line("TURN_END");

    // Changing rules_block content injects the updated block once, then skips duplicates again.
    try sess.set_rules_block("[rules-v2]");
    try sess.prompt("p4", &.{.{ .text = "after update" }});
    try testing.expectEqualStrings("PROMPT:[rules-v2]|after update", child.written.items[4]);
    try sess.on_line("TURN_END");

    try sess.prompt("p5", &.{.{ .text = "steady again" }});
    try testing.expectEqualStrings("PROMPT:steady again", child.written.items[5]);
    try sess.on_line("TURN_END");

    // Fold reset clears sent_rules_hash so the fresh product session gets rules_block again.
    try sess.reset_product_session_for_fold();
    try sess.on_line("READY:s2");
    try sess.flush_held_after_fold();
    try sess.prompt("p6", &.{.{ .text = "after fold" }});
    try testing.expectEqualStrings(
        "PROMPT:[rules-v2]|after fold",
        child.written.items[child.written.items.len - 1],
    );
    try sess.on_line("TURN_END");

    // Child crash/restart clears sent_rules_hash so the restarted child gets rules_block again.
    try sess.on_exit(1, null, "crash");
    try sess.prompt("p7", &.{.{ .text = "after restart" }});
    try sess.on_line("READY:s3");
    try testing.expect(std.mem.find(
        u8,
        child.written.items[child.written.items.len - 1],
        "[rules-v2]",
    ) != null);
}

// no reference test: backend/session.zig is a new P8 L4 module absent at a0301b53d
test "backend_session rule 12: session API events use descriptor id provider" {
    const desc = test_descriptor(.acp);
    var child = FakeChild.init(testing.allocator);
    defer child.deinit();
    var fake = FakeAdapter.init(testing.allocator);
    defer fake.deinit();
    var sess = try Session.init(
        testing.allocator,
        &desc,
        fake.wire_adapter(),
        child.ops(),
        .{ .model = "gemini-4-neon" },
    );
    defer sess.deinit();

    try sess.open();
    try sess.on_line("READY:s-ev");
    const st = sess.get_state();
    try testing.expectEqualStrings("antigravity", st.provider);
    try testing.expectEqualStrings("s-ev", st.session_id);
    try testing.expect(!st.streaming);

    try sess.prompt("p1", &.{.{ .text = "hi" }});
    try sess.on_line("TEXT:hello");
    try sess.on_line("TURN_END");

    const evs = try sess.take_events();
    defer free_events(testing.allocator, evs);

    var saw_agent_start = false;
    var saw_delta = false;
    var saw_agent_end = false;
    var saw_settled = false;
    for (evs) |e| {
        switch (e.event) {
            .agent_start => saw_agent_start = true,
            .message_delta => |d| if (std.mem.eql(u8, d.delta, "hello")) {
                saw_delta = true;
            },
            .agent_end => saw_agent_end = true,
            .agent_settled => |s| if (!s.aborted) {
                saw_settled = true;
            },
            else => {},
        }
    }
    try testing.expect(saw_agent_start);
    try testing.expect(saw_delta);
    try testing.expect(saw_agent_end);
    try testing.expect(saw_settled);
}

// no reference test: backend/session.zig is a new P8 L4 module absent at a0301b53d
test "backend_session: decorate_prompt_blocks trims huge handoff across all wires" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Build a >250 KB handoff containing summary + ledger + RECENT_HEAD + verbatim entries.
    var huge_handoff: std.ArrayList(u8) = .empty;
    try huge_handoff.appendSlice(arena, "[ymir summary] Header.\n\n## Done\n- Kept summary\n\n");
    try huge_handoff.appendSlice(arena, "Open user requests:\n#1 [open]: Keep ledger\n\n");
    try huge_handoff.appendSlice(arena, RECENT_HEAD);
    const pad = try arena.alloc(u8, 2560);
    @memset(pad, 'x');
    for (0..100) |i| {
        const entry = try std.fmt.allocPrint(arena, "User: entry-{d:0>3} {s}\n\n", .{ i, pad });
        try huge_handoff.appendSlice(arena, entry);
    }
    try testing.expect(huge_handoff.items.len > 250 * 1024);

    // 1. All external wires (.acp, .stream_json, .codex_app_server) bound handoff + rules + user
    //    prompt within PROMPT_SAFE_BYTES while keeping summary, ledger, newest entries, and user.
    const wires = [_]descriptor.Wire{ .acp, .stream_json, .codex_app_server };
    const rules = try arena.alloc(u8, 8 * 1024);
    @memset(rules, 'R');
    const user_msg = "Exact user prompt that must never be truncated at the tail.";
    for (wires) |w| {
        const desc = test_descriptor(w);
        var child = FakeChild.init(testing.allocator);
        defer child.deinit();
        var fake = FakeAdapter.init(testing.allocator);
        defer fake.deinit();
        var sess = try Session.init(
            testing.allocator,
            &desc,
            fake.wire_adapter(),
            child.ops(),
            .{ .rules_block = rules },
        );
        defer sess.deinit();

        try sess.open();
        try sess.on_line("READY:s-1");
        try sess.set_pending_handoff(huge_handoff.items);
        try sess.prompt("p1", &.{.{ .text = user_msg }});

        const sent = child.written.items[child.written.items.len - 1];
        try testing.expect(std.mem.startsWith(u8, sent, "PROMPT:"));
        const payload = sent["PROMPT:".len..];
        // FakeAdapter inserts at most 2 '|' separators between up to 3 blocks.
        try testing.expect(payload.len <= prompt_safe_bytes(w) + 2);
        try testing.expect(std.mem.endsWith(u8, payload, user_msg));
        if (desc.rules_place == .every_prompt) {
            try testing.expect(std.mem.find(u8, payload, rules) != null);
        }
        try testing.expect(std.mem.find(u8, payload, "## Done\n- Kept summary") != null);
        try testing.expect(std.mem.find(u8, payload, "Keep ledger") != null);
        try testing.expect(std.mem.find(u8, payload, "User: entry-099 ") != null);
        try testing.expect(std.mem.find(u8, payload, "User: entry-000 ") == null);
    }

    // 2. When rules + user prompt already exceed PROMPT_SAFE_BYTES, handoff is dropped cleanly
    //    and full rules_block + full user prompt survive on every wire.
    const big_user = try arena.alloc(u8, PROMPT_SAFE_BYTES + 1024);
    @memset(big_user, 'U');
    @memcpy(big_user[big_user.len - 12 ..], "TAIL_MARKER!");
    for (wires) |w| {
        const desc = test_descriptor(w);
        var child = FakeChild.init(testing.allocator);
        defer child.deinit();
        var fake = FakeAdapter.init(testing.allocator);
        defer fake.deinit();
        var sess = try Session.init(
            testing.allocator,
            &desc,
            fake.wire_adapter(),
            child.ops(),
            .{ .rules_block = "[RULES_MARKER]" },
        );
        defer sess.deinit();

        try sess.open();
        try sess.on_line("READY:s-2");
        try sess.set_pending_handoff(huge_handoff.items);
        try sess.prompt("p1", &.{.{ .text = big_user }});

        const sent = child.written.items[child.written.items.len - 1];
        try testing.expect(std.mem.find(u8, sent, "[ymir summary]") == null);
        if (desc.rules_place == .every_prompt) {
            try testing.expect(std.mem.find(u8, sent, "[RULES_MARKER]") != null);
        }
        try testing.expect(std.mem.endsWith(u8, sent, "TAIL_MARKER!"));
    }
}

// no reference test: backend/session.zig is a new P8 L4 module absent at a0301b53d
test "backend_session: build_restart_handoff caps at HANDOFF_MAX_BYTES across all wires" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const pad = try arena.alloc(u8, 2500);
    @memset(pad, 'z');

    const wires = [_]descriptor.Wire{ .acp, .stream_json, .codex_app_server };
    for (wires) |w| {
        const desc = test_descriptor(w);
        var child = FakeChild.init(testing.allocator);
        defer child.deinit();
        var fake = FakeAdapter.init(testing.allocator);
        defer fake.deinit();
        var sess = try Session.init(
            testing.allocator,
            &desc,
            fake.wire_adapter(),
            child.ops(),
            .{},
        );
        defer sess.deinit();

        for (0..100) |i| {
            const label = try std.fmt.allocPrint(arena, "User: msg-{d:0>3} ", .{i});
            try sess.append_record_parts(&.{ label, pad });
        }

        const handoff = try sess.build_restart_handoff(arena);
        try testing.expect(handoff.len > 0);
        try testing.expect(handoff.len <= handoff_max_bytes(w));
        try testing.expect(std.mem.startsWith(u8, handoff, RECENT_HEAD));
        try testing.expect(std.mem.find(u8, handoff, "User: msg-099 ") != null);
        try testing.expect(std.mem.find(u8, handoff, "User: msg-000 ") == null);
        const idx98 = std.mem.find(u8, handoff, "User: msg-098 ").?;
        const idx99 = std.mem.find(u8, handoff, "User: msg-099 ").?;
        try testing.expect(idx98 < idx99);
    }
}

test "backend_session: agy 1.5.20 systemPrompt.append skips rules; 1.4.1 falls back" {
    const golden = @embedFile("testdata/antigravity/session.jsonl");
    const desc = test_descriptor(.acp);

    // 1.5.20: systemPrompt.append applied in session/new -> first prompt skips rules_block.
    {
        var child = FakeChild.init(testing.allocator);
        defer child.deinit();
        var acp = try AcpAdapter.init(
            testing.allocator,
            AcpAdapter.DEFAULT_TOOL_NAME,
            AcpAdapter.DEFAULT_LOGIN_HINT,
        );
        defer acp.deinit();
        var sess = try Session.init(
            testing.allocator,
            &desc,
            WireAdapter.from_acp(&acp),
            child.ops(),
            .{ .rules_block = "[ymir-rules]" },
        );
        defer sess.deinit();

        try sess.open();
        var lines = std.mem.splitScalar(u8, golden, '\n');
        try sess.on_line(lines.next().?);
        try testing.expect(std.mem.find(
            u8,
            child.written.items[child.written.items.len - 1],
            "\"systemPrompt\":{\"append\":\"[ymir-rules]\"}",
        ) != null);

        try sess.on_line(lines.next().?);
        try testing.expect(sess.acp_native_steer);

        try sess.prompt("p1", &.{.{ .text = "hello" }});
        const first_prompt = child.written.items[child.written.items.len - 1];
        try testing.expect(std.mem.find(u8, first_prompt, "hello") != null);
        try testing.expect(std.mem.find(u8, first_prompt, "[ymir-rules]") == null);
    }

    // 1.4.1 without systemPrompt.append -> falls back to prepending rules_block on prompt.
    {
        var child = FakeChild.init(testing.allocator);
        defer child.deinit();
        var acp = try AcpAdapter.init(
            testing.allocator,
            AcpAdapter.DEFAULT_TOOL_NAME,
            AcpAdapter.DEFAULT_LOGIN_HINT,
        );
        defer acp.deinit();
        var sess = try Session.init(
            testing.allocator,
            &desc,
            WireAdapter.from_acp(&acp),
            child.ops(),
            .{ .rules_block = "[ymir-rules]" },
        );
        defer sess.deinit();

        try sess.open();
        try sess.on_line(
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1," ++
                "\"agentCapabilities\":{},\"agentInfo\":{\"name\":\"Antigravity ACP Server\"," ++
                "\"version\":\"1.4.1\"}}}",
        );
        try sess.on_line("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"sessionId\":\"s-141\"}}");
        try testing.expect(!sess.acp_native_steer);

        try sess.prompt("p1", &.{.{ .text = "hello" }});
        const first_prompt = child.written.items[child.written.items.len - 1];
        try testing.expect(std.mem.find(u8, first_prompt, "[ymir-rules]") != null);
        try testing.expect(std.mem.find(u8, first_prompt, "hello") != null);
    }
}

test "backend_session: acp native mid-turn steer sends directly unless mcp tool in flight" {
    const golden = @embedFile("testdata/antigravity/session.jsonl");
    const desc = test_descriptor(.acp);

    var child = FakeChild.init(testing.allocator);
    defer child.deinit();
    var acp = try AcpAdapter.init(
        testing.allocator,
        AcpAdapter.DEFAULT_TOOL_NAME,
        AcpAdapter.DEFAULT_LOGIN_HINT,
    );
    defer acp.deinit();
    var sess = try Session.init(
        testing.allocator,
        &desc,
        WireAdapter.from_acp(&acp),
        child.ops(),
        .{ .rules_block = "[ymir-rules]" },
    );
    defer sess.deinit();

    try sess.open();
    var lines = std.mem.splitScalar(u8, golden, '\n');
    try sess.on_line(lines.next().?);
    try sess.on_line(lines.next().?);
    try testing.expect(sess.acp_native_steer);

    try sess.prompt("p1", &.{.{ .text = "main task" }});
    const before_steer = child.written.items.len;

    // With no MCP tool in flight, steer sends session/prompt directly without queueing.
    try sess.steer("s1", &.{.{ .text = "adjust course" }});
    try testing.expectEqual(before_steer + 1, child.written.items.len);
    try testing.expectEqual(@as(usize, 0), sess.steer_queue_len());
    try testing.expectEqual(State.in_turn, sess.state);
    try testing.expect(
        std.mem.find(u8, child.written.items[before_steer], "\"method\":\"session/prompt\"") !=
            null,
    );
    try testing.expect(
        std.mem.find(u8, child.written.items[before_steer], "adjust course") != null,
    );

    // Steer RPC completion does not prematurely end the main turn.
    var id_buf: [128]u8 = undefined;
    const steer_done = std.fmt.bufPrint(
        &id_buf,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"stopReason\":\"end_turn\"}}}}",
        .{acp.next_id},
    ) catch unreachable;
    try sess.on_line(steer_done);
    try testing.expectEqual(State.in_turn, sess.state);

    // When an MCP tool is in flight, steer still queues for MCP piggyback.
    sess.set_mcp_tool_in_flight(true);
    const before_piggyback = child.written.items.len;
    try sess.steer("s2", &.{.{ .text = "piggyback me" }});
    try testing.expectEqual(before_piggyback, child.written.items.len);
    try testing.expectEqual(@as(usize, 1), sess.steer_queue_len());
    sess.set_mcp_tool_in_flight(false);

    // Child exit resets acp_native_steer.
    try sess.on_exit(1, null, "crash");
    try testing.expect(!sess.acp_native_steer);
}

test "backend_session: acp native steer survives prompt resolving before steer_prompt" {
    const golden = @embedFile("testdata/antigravity/session.jsonl");
    const desc = test_descriptor(.acp);

    var child = FakeChild.init(testing.allocator);
    defer child.deinit();
    var acp = try AcpAdapter.init(
        testing.allocator,
        AcpAdapter.DEFAULT_TOOL_NAME,
        AcpAdapter.DEFAULT_LOGIN_HINT,
    );
    defer acp.deinit();
    var sess = try Session.init(
        testing.allocator,
        &desc,
        WireAdapter.from_acp(&acp),
        child.ops(),
        .{ .rules_block = "[ymir-rules]" },
    );
    defer sess.deinit();

    try sess.open();
    var lines = std.mem.splitScalar(u8, golden, '\n');
    try sess.on_line(lines.next().?);
    try sess.on_line(lines.next().?);
    try testing.expect(sess.acp_native_steer);

    try sess.prompt("p1", &.{.{ .text = "main task" }});
    const prompt_id = acp.next_id;
    try sess.steer("s1", &.{.{ .text = "also close host when empty" }});
    const steer_id = acp.next_id;

    // Antigravity resolves the initial prompt RPC immediately when steer arrives.
    var buf: [160]u8 = undefined;
    const p1_done = std.fmt.bufPrint(
        &buf,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"stopReason\":\"end_turn\"}}}}",
        .{prompt_id},
    ) catch unreachable;
    try sess.on_line(p1_done);
    try testing.expectEqual(State.in_turn, sess.state);

    // Subsequent streaming text still belongs to the active turn until steer_prompt resolves.
    try sess.on_line(
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"s1\"," ++
            "\"update\":{\"sessionUpdate\":\"agent_message_chunk\"," ++
            "\"content\":{\"type\":\"text\",\"text\":\"continuing\"}}}}",
    );
    try testing.expectEqual(State.in_turn, sess.state);

    const steer_done = std.fmt.bufPrint(
        &buf,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"stopReason\":\"end_turn\"}}}}",
        .{steer_id},
    ) catch unreachable;
    try sess.on_line(steer_done);
    try testing.expectEqual(State.ready, sess.state);

    // If adapter disables native steer (e.g. -32601), session queues instead of dropping.
    acp.supports_mid_turn_steer = false;
    try sess.prompt("p2", &.{.{ .text = "next task" }});
    try sess.steer("s2", &.{.{ .text = "fallback queued" }});
    try testing.expect(!sess.acp_native_steer);
    try testing.expectEqual(@as(usize, 1), sess.steer_queue_len());
}
test "backend_session: acp restart re-initializes before session/resume and clears stale state" {
    const desc = test_descriptor(.acp);

    var child = FakeChild.init(testing.allocator);
    defer child.deinit();
    var acp = try AcpAdapter.init(
        testing.allocator,
        AcpAdapter.DEFAULT_TOOL_NAME,
        AcpAdapter.DEFAULT_LOGIN_HINT,
    );
    defer acp.deinit();
    var sess = try Session.init(
        testing.allocator,
        &desc,
        WireAdapter.from_acp(&acp),
        child.ops(),
        .{ .rules_block = "[ymir-rules]" },
    );
    defer sess.deinit();

    try sess.open();
    var buf: [256]u8 = undefined;
    const init1 = std.fmt.bufPrint(
        &buf,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"protocolVersion\":1," ++
            "\"agentCapabilities\":{{\"sessionCapabilities\":{{\"resume\":{{}}}}}}}}}}",
        .{acp.next_id},
    ) catch unreachable;
    try sess.on_line(init1);
    const new1 = std.fmt.bufPrint(
        &buf,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"sessionId\":\"sess-restart-1\"}}}}",
        .{acp.next_id},
    ) catch unreachable;
    try sess.on_line(new1);
    try testing.expectEqual(State.ready, sess.state);
    try testing.expectEqualStrings("sess-restart-1", sess.session_id);
    try testing.expect(acp.initialized);

    // Leave a pending prompt call in flight, then simulate ACP child crash.
    try sess.prompt("p1", &.{.{ .text = "before crash" }});
    try testing.expectEqual(State.in_turn, sess.state);
    try sess.on_exit(1, null, "crash");
    try testing.expectEqual(State.idle, sess.state);

    // Next prompt spawns a fresh ACP child: adapter must reset and send initialize first.
    const before_restart = child.written.items.len;
    try sess.prompt("p2", &.{.{ .text = "after crash" }});
    try testing.expectEqual(State.starting, sess.state);
    try testing.expect(!acp.initialized);
    try testing.expectEqual(before_restart + 1, child.written.items.len);
    const restart_first = child.written.items[before_restart];
    try testing.expect(std.mem.find(u8, restart_first, "\"method\":\"initialize\"") != null);
    try testing.expect(std.mem.find(u8, restart_first, "\"method\":\"session/resume\"") == null);

    // After the restarted child replies to initialize, adapter sends session/resume.
    const init2 = std.fmt.bufPrint(
        &buf,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"protocolVersion\":1," ++
            "\"agentCapabilities\":{{\"sessionCapabilities\":{{\"resume\":{{}}}}}}}}}}",
        .{acp.next_id},
    ) catch unreachable;
    try sess.on_line(init2);
    try testing.expect(acp.initialized);
    try testing.expectEqual(before_restart + 2, child.written.items.len);
    const resume_req = child.written.items[before_restart + 1];
    try testing.expect(std.mem.find(u8, resume_req, "\"method\":\"session/resume\"") != null);
    try testing.expect(std.mem.find(u8, resume_req, "\"sessionId\":\"sess-restart-1\"") != null);

    // Once session/resume succeeds, session is back in_turn with the held prompt sent.
    const resume_ok = std.fmt.bufPrint(
        &buf,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{}}}}",
        .{acp.next_id},
    ) catch unreachable;
    try sess.on_line(resume_ok);
    try testing.expectEqual(State.in_turn, sess.state);
    try testing.expectEqualStrings("sess-restart-1", sess.session_id);
    try testing.expectEqual(before_restart + 3, child.written.items.len);
    try testing.expect(
        std.mem.find(u8, child.written.items[before_restart + 2], "after crash") != null,
    );
}
