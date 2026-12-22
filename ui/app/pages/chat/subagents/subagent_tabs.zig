//! Subagents belong to the open root session. Only opened subagents occupy the strip.
const std = @import("std");
const client = @import("ymir_client");
const wire = client.wire;
const subagent_activity = @import("subagent_activity.zig");
const ID_MAX = client.client.SESSION_ID_BYTES_MAX;

/// Dynamic roster ceiling for a session's loaded subagents (separate from `state.SUBAGENTS_MAX`
/// concurrency limits). Storage grows on demand via `gpa` rather than reserving fixed slots.
pub const SUBAGENTS_MAX: u32 = 1024;
pub const Subagent = enum(u16) { _ };

pub const State = enum(u8) {
    queued,
    running,
    sleeping,
    done,
    failed,
    cancelled,
    died,

    pub fn is_live(state: State) bool {
        return switch (state) {
            .queued, .running, .sleeping => true,
            .done, .failed, .cancelled, .died => false,
        };
    }

    // A failed row does not say whether the scheduler recorded an end for that run.
    pub fn known_end(state: State) bool {
        return switch (state) {
            .done, .cancelled, .died => true,
            .queued, .running, .sleeping, .failed => false,
        };
    }

    pub fn caption(state: State) []const u8 {
        return switch (state) {
            .queued => "Queued",
            .running => "Running",
            .sleeping => "Waiting",
            .done => "Done",
            .failed => "Failed",
            .cancelled => "Cancelled",
            .died => "Died",
        };
    }

    pub fn color(state: State) @import("titan").command.ColorToken {
        return switch (state) {
            .running => .success,
            .done => .accent,
            .failed, .died => .danger,
            .queued, .sleeping, .cancelled => .faint,
        };
    }
};
pub const Error = error{ TooManySubagents, InvalidSubagent, OutOfMemory };

/// How far the read of a subagent's own timeline came.
pub const Load = enum { loading, ready, failed, missing };

const QUEUED_NOTE = "Queued: at most {d} subagents run at once; it starts when one of them ends";
const QUEUED_SESSION_NOTE = "Queued: this session already has {d} subagents running; " ++
    "it starts when one ends";
const QUEUED_EXTRA_NOTE = "Queued: at most {d} subagents (+{d} extra) run at once; " ++
    "it starts when one ends";
const QUEUED_SESSION_EXTRA_NOTE = "Queued: this session already has {d} subagents " ++
    "(+{d} extra) running; it starts when one ends";
pub const EMPTY_TEXT_BYTES_MAX = QUEUED_SESSION_EXTRA_NOTE.len + 32;

/// Why the timeline of the subagent on screen has no rows; `state` null: no subagent is on screen.
/// The texts are src/i18n/i18n.odin:800-909 (EN).
// reference: src/gui/app_subagents.odin:339 (subagent_empty_text)
pub fn empty_text(
    buffer: *[EMPTY_TEXT_BYTES_MAX]u8,
    state: ?State,
    load: Load,
    subagents_max: i32,
) []const u8 {
    return empty_text_held(buffer, state, load, subagents_max, false, 0);
}

/// Queue-aware variant of `empty_text` when held-slot metadata is known.
pub fn empty_text_held(
    buffer: *[EMPTY_TEXT_BYTES_MAX]u8,
    state: ?State,
    load: Load,
    held_max: i32,
    held_session: bool,
    held_extra: i32,
) []const u8 {
    const subagent = state orelse return "Transcript unavailable";
    if (subagent == .queued) {
        if (held_session and held_extra > 0) {
            return std.mem.print(buffer, QUEUED_SESSION_EXTRA_NOTE, .{ held_max, held_extra }) catch unreachable;
        }
        if (held_session) {
            return std.mem.print(buffer, QUEUED_SESSION_NOTE, .{held_max}) catch unreachable;
        }
        if (held_extra > 0) {
            return std.mem.print(buffer, QUEUED_EXTRA_NOTE, .{ held_max, held_extra }) catch unreachable;
        }
        return std.mem.print(buffer, QUEUED_NOTE, .{held_max}) catch unreachable;
    }
    return switch (load) {
        .loading => "Loading…",
        .missing => switch (subagent) {
            .running, .sleeping => "Starting… its transcript shows once it writes",
            .queued, .done, .failed, .cancelled, .died => "Transcript file not found",
        },
        .failed => "Transcript could not be read",
        .ready => "(empty)",
    };
}

const TITLE_BYTES_MAX = @import("../../../app.zig").TITLE_BYTES_MAX;
const DISPLAY_BYTES_MAX = 96;
/// The host's limit of `display_description` (server/src/subagent/tools.zig: "≤320 bytes").
const DESCRIPTION_BYTES_MAX = 320;
/// Bounded start brief kept per subagent for hover cards and task-only plan popups.
const TASK_BYTES_MAX = 512;
const PLAN_LABEL_BYTES_MAX = "P step ".len + 2 * 19; // Two positive i64 values.
const AGENT_BYTES_MAX = 32;
const NAME_BYTES_MAX = 96;
const MODEL_BYTES_MAX = 64;
const THINKING_BYTES_MAX = 16;
const RESULT_BYTES_MAX = 192;
// The runner sends at most 120 bytes of a call (subagent/wire.zig).
pub const TOOL_CALL_BYTES_MAX = 120;
const PLAN_SUMMARY_BYTES_MAX = 96;
const STEP_TITLE_BYTES_MAX = 96;
const PHASE_NAME_BYTES_MAX = 96;
const HELD_BYTES_MAX = 96;
const WORKFLOW_NAME_BYTES_MAX = 64;
const WORKFLOW_VERB_BYTES_MAX = 32;
const WORKFLOW_REASON_BYTES_MAX = 160;

/// Inline bounded UTF-8 text slot.
fn InlineText(comptime max_bytes: usize) type {
    return struct {
        const Self = @This();
        bytes: [max_bytes]u8 = undefined,
        len: u16 = 0,

        pub fn set(self: *Self, text: []const u8) void {
            const clipped = @import("titan").markdown.clip_utf8(text, max_bytes);
            @memcpy(self.bytes[0..clipped.len], clipped);
            self.len = @intCast(clipped.len);
        }

        pub fn get(self: *const Self) []const u8 {
            return self.bytes[0..self.len];
        }
    };
}

/// S8 wire metadata kept per subagent in the open session's roster.
pub const Meta = struct {
    kind: subagent_activity.SubagentKind = .ymir,
    role: subagent_activity.SubagentRole = .unknown,
    specialty: subagent_activity.SubagentSpecialty = .unknown,
    activity: subagent_activity.Activity = .unknown,
    reason: subagent_activity.Reason = .none,
    cleanup: subagent_activity.CleanupPhase = .none,
    needs_you: bool = false,
    paused: bool = false,
    diff_add: i32 = 0,
    diff_del: i32 = 0,
    diff_files: i32 = 0,
    diff_ready: bool = false,
    diff_pending: bool = false,
    diff_shared: bool = false,
    depth: u8 = 0,
    started_ms: i64 = 0,
    ended_ms: i64 = 0,
    input: i64 = 0,
    output: i64 = 0,
    ctx_tokens: i64 = 0,
    ctx_window: i64 = 0,
    cost: f64 = 0,
    cost_kind: subagent_activity.CostKind = .unknown,
    agent: InlineText(AGENT_BYTES_MAX) = .{},
    model: InlineText(MODEL_BYTES_MAX) = .{},
    thinking: InlineText(THINKING_BYTES_MAX) = .{},
    of: InlineText(ID_MAX) = .{},
    parent_id: InlineText(ID_MAX) = .{},
    task: InlineText(TASK_BYTES_MAX) = .{},
    result: InlineText(RESULT_BYTES_MAX) = .{},
    tool_call: InlineText(TOOL_CALL_BYTES_MAX) = .{},
    tool_since_ms: i64 = 0,
    plan_summary: InlineText(PLAN_SUMMARY_BYTES_MAX) = .{},
    plan_done: u32 = 0,
    plan_total: u32 = 0,
    plan_in_progress: u32 = 0,
    plan_blocked: u32 = 0,
    step: u32 = 0,
    step_title: InlineText(STEP_TITLE_BYTES_MAX) = .{},
    phase_name: InlineText(PHASE_NAME_BYTES_MAX) = .{},
    /// What holds a queued or waiting subagent (`held_reason`); empty: nothing named.
    held: InlineText(HELD_BYTES_MAX) = .{},
    /// The workflow progress of a workflow run; false: none.
    has_workflow: bool = false,
    workflow_step: u32 = 0,
    workflow_state: ?subagent_activity.WorkflowState = null,
    workflow_name: InlineText(WORKFLOW_NAME_BYTES_MAX) = .{},
    workflow_verb: InlineText(WORKFLOW_VERB_BYTES_MAX) = .{},
    workflow_reason: InlineText(WORKFLOW_REASON_BYTES_MAX) = .{},

    pub fn from_wire(data: wire.SubagentInfo) Meta {
        var meta: Meta = .{
            .role = subagent_activity.SubagentRole.parse(data.role),
            .activity = subagent_activity.Activity.parse(data.activity),
            .reason = subagent_activity.Reason.parse(data.reason),
            .cleanup = parse_cleanup_phase(data.phase),
            .needs_you = data.needs_you,
            .paused = data.paused,
            .diff_add = @intCast(std.math.clamp(data.diff_add, std.math.minInt(i32), std.math.maxInt(i32))),
            .diff_del = @intCast(std.math.clamp(data.diff_del, std.math.minInt(i32), std.math.maxInt(i32))),
            .diff_files = @intCast(std.math.clamp(data.diff_files, std.math.minInt(i32), std.math.maxInt(i32))),
            .diff_ready = data.diff_ready,
            .depth = @intCast(@min(@max(data.depth, 0), 255)),
            .started_ms = data.started_ms,
            .ended_ms = data.ended_ms,
        };
        const role_review = subagent_activity.SubagentSpecialty.parse(data.role) == .review;
        const agent_review = subagent_activity.SubagentSpecialty.parse(data.agent) == .review;
        const implicit_review = data.of.len > 0 and meta.role == .unknown and data.agent.len == 0;
        if (role_review or agent_review or implicit_review) {
            if (meta.role == .unknown) meta.role = .subagent;
            meta.specialty = .review;
        }
        if (data.running_tool) |tool| {
            // Older hosts publish the active call without an activity tag.
            if (meta.activity == .unknown) meta.activity = .tool;
            meta.tool_call.set(tool.call);
            meta.tool_since_ms = tool.since_ms;
        }
        if (data.agent.len > 0) meta.agent.set(data.agent);
        if (data.model.len > 0) meta.model.set(data.model);
        if (data.effort) |effort| meta.thinking.set(@tagName(effort));
        if (data.of.len > 0) meta.of.set(data.of);
        if (data.parent_id.len > 0) meta.parent_id.set(data.parent_id);
        if (data.task.len > 0) meta.task.set(data.task);
        if (data.phase.len > 0 and meta.cleanup == .none) meta.phase_name.set(data.phase);
        const held_by = subagent_activity.HeldBy.parse(data.held_by);
        if (held_by != .none and held_by != .user) meta.held.set(data.held_reason);
        if (data.step) |step| meta.step = @intCast(std.math.clamp(step, 0, std.math.maxInt(u32)));
        if (data.workflow) |wf| {
            meta.has_workflow = true;
            meta.workflow_step = wf.step;
            meta.workflow_state = subagent_activity.WorkflowState.parse(wf.state);
            meta.workflow_name.set(wf.name);
            meta.workflow_verb.set(wf.verb);
            meta.workflow_reason.set(wf.reason);
        }
        const body = if (data.@"error".len > 0)
            data.@"error"
        else if (data.result.len > 0)
            data.result
        else if (held_by == .user)
            data.held_reason
        else
            "";
        if (body.len > 0) meta.result.set(body);
        if (data.usage) |u| {
            meta.input = u.input;
            meta.output = u.output;
            meta.cost = u.cost;
            if (u.cost > 0) meta.cost_kind = .reported;
        }
        // The usage fields are sums over every call; the ring shows the last call's context.
        meta.ctx_tokens = data.context_tokens;
        if (data.plan_summary) |ps| {
            meta.step_title.set(ps.step_title);
            meta.plan_done = @intCast(@max(ps.steps_done, 0));
            meta.plan_total = @intCast(@max(ps.steps_total, 0));
            if (ps.steps_total > 0) {
                var ps_buf: [PLAN_SUMMARY_BYTES_MAX]u8 = undefined;
                const formatted = if (ps.title.len > 0)
                    std.mem.print(&ps_buf, "{s}: {d}/{d} done", .{ ps.title, ps.steps_done, ps.steps_total }) catch ""
                else
                    std.mem.print(&ps_buf, "Plan {d}/{d} done", .{ ps.steps_done, ps.steps_total }) catch "";
                if (formatted.len > 0) meta.plan_summary.set(formatted);
            }
        }
        return meta;
    }

    /// Whether `now_facts` produces a non-empty step or workflow detail line.
    pub fn has_now_detail(self: *const Meta) bool {
        return self.step > 0 or self.step_title.len > 0 or self.has_workflow;
    }

    /// What the subagent does now, at the wall clock `wall_ms`, for its row and its tab.
    pub fn now_facts(
        self: *const Meta,
        snap: subagent_activity.Snapshot,
        wall_ms: i64,
    ) subagent_activity.NowFacts {
        const tool = snap.state == .running and self.tool_since_ms > 0 and
            self.tool_call.len > 0;
        const elapsed_ms: u64 = @intCast(@max(0, wall_ms -| self.tool_since_ms));
        return .{
            .snapshot = snap,
            .tool_call = if (tool) self.tool_call.get() else "",
            .tool_elapsed_s = if (tool) elapsed_ms / 1000 else 0,
            .held = self.held.get(),
            .blocked_reason = self.result.get(),
            .step = self.step,
            .step_title = self.step_title.get(),
            .workflow = if (self.has_workflow) .{
                .name = self.workflow_name.get(),
                .step = self.workflow_step,
                .verb = self.workflow_verb.get(),
                .state = self.workflow_state,
                .reason = self.workflow_reason.get(),
            } else null,
        };
    }

    pub fn snapshot(self: *const Meta, state: State) subagent_activity.Snapshot {
        return .{
            .kind = self.kind,
            .state = state,
            .role = self.role,
            .specialty = self.specialty,
            .agent = self.agent.get(),
            .activity = self.activity,
            .reason = self.reason,
            .cleanup = self.cleanup,
            .needs_you = self.needs_you,
            .paused = self.paused,
            .model = self.model.get(),
            .thinking = self.thinking.get(),
            .input = self.input,
            .output = self.output,
            .ctx_tokens = self.ctx_tokens,
            .ctx_window = self.ctx_window,
            .cost = self.cost,
            .cost_kind = self.cost_kind,
        };
    }
};

fn parse_cleanup_phase(phase: []const u8) subagent_activity.CleanupPhase {
    if (phase.len == 0) return .none;
    const WirePhase = enum {
        cleaning,
        cleanup_active,
        cleanup_waiting,
        cleanup_pending,
        awaiting_cleanup,
    };
    const parsed = std.meta.stringToEnum(WirePhase, phase) orelse return .none;
    return switch (parsed) {
        .cleaning, .cleanup_active => .active,
        .cleanup_waiting, .cleanup_pending, .awaiting_cleanup => .waiting,
    };
}

/// Compact sidebar metadata for background sessions' subagents.
pub const BackgroundMeta = struct {
    role: subagent_activity.SubagentRole = .unknown,
    specialty: subagent_activity.SubagentSpecialty = .unknown,
    agent: InlineText(AGENT_BYTES_MAX) = .{},
    model: InlineText(MODEL_BYTES_MAX) = .{},
    thinking: InlineText(THINKING_BYTES_MAX) = .{},
    needs_you: bool = false,
    paused: bool = false,
    diff_add: i32 = 0,
    diff_del: i32 = 0,
    diff_files: i32 = 0,
    diff_ready: bool = false,
    started_ms: i64 = 0,
    ended_ms: i64 = 0,
    depth: u8 = 0,
    name: InlineText(NAME_BYTES_MAX) = .{},
    of: InlineText(ID_MAX) = .{},
    parent_id: InlineText(ID_MAX) = .{},
    task: InlineText(DESCRIPTION_BYTES_MAX) = .{},

    pub fn from_wire(entry: wire.SubagentInfo) BackgroundMeta {
        var bg_meta: BackgroundMeta = .{
            .role = subagent_activity.SubagentRole.parse(entry.role),
            .needs_you = entry.needs_you,
            .paused = entry.paused,
            .diff_add = @intCast(
                std.math.clamp(entry.diff_add, std.math.minInt(i32), std.math.maxInt(i32)),
            ),
            .diff_del = @intCast(
                std.math.clamp(entry.diff_del, std.math.minInt(i32), std.math.maxInt(i32)),
            ),
            .diff_files = @intCast(
                std.math.clamp(entry.diff_files, std.math.minInt(i32), std.math.maxInt(i32)),
            ),
            .diff_ready = entry.diff_ready,
            .started_ms = entry.started_ms,
            .ended_ms = entry.ended_ms,
            .depth = @intCast(@min(@max(entry.depth, 0), 255)),
        };
        // A reviewer role, agent, or legacy untyped `of` link maps to review specialty.
        const role_review = subagent_activity.SubagentSpecialty.parse(entry.role) == .review;
        const agent_review = subagent_activity.SubagentSpecialty.parse(entry.agent) == .review;
        const implicit_review = entry.of.len > 0 and bg_meta.role == .unknown and
            entry.agent.len == 0;
        if (role_review or agent_review or implicit_review) {
            if (bg_meta.role == .unknown) bg_meta.role = .subagent;
            bg_meta.specialty = .review;
        }
        if (entry.agent.len > 0) bg_meta.agent.set(entry.agent);
        if (entry.model.len > 0) bg_meta.model.set(entry.model);
        if (entry.effort) |effort| bg_meta.thinking.set(@tagName(effort));
        if (entry.name.len > 0) bg_meta.name.set(entry.name);
        if (entry.of.len > 0) bg_meta.of.set(entry.of);
        if (entry.parent_id.len > 0) bg_meta.parent_id.set(entry.parent_id);
        if (entry.task.len > 0) bg_meta.task.set(entry.task);
        return bg_meta;
    }

    pub fn from_tabs(meta: Meta, identity: Identity) BackgroundMeta {
        var bg_meta: BackgroundMeta = .{
            .role = meta.role,
            .specialty = meta.specialty,
            .agent = meta.agent,
            .model = meta.model,
            .thinking = meta.thinking,
            .needs_you = meta.needs_you,
            .paused = meta.paused,
            .diff_add = meta.diff_add,
            .diff_del = meta.diff_del,
            .diff_files = meta.diff_files,
            .diff_ready = meta.diff_ready,
            .started_ms = meta.started_ms,
            .ended_ms = meta.ended_ms,
            .depth = meta.depth,
            .of = meta.of,
            .parent_id = meta.parent_id,
        };
        if (identity.name_len) |len| {
            if (len > 0) bg_meta.name.set(identity.name[0..len]);
        }
        if (bg_meta.name.len == 0 and identity.display_len > 0) {
            bg_meta.name.set(identity.display[0..identity.display_len]);
        }
        if (meta.task.len > 0) bg_meta.task.set(meta.task.get());
        return bg_meta;
    }

    pub fn to_meta(self: BackgroundMeta) Meta {
        var meta: Meta = .{
            .role = self.role,
            .specialty = self.specialty,
            .agent = self.agent,
            .model = self.model,
            .thinking = self.thinking,
            .needs_you = self.needs_you,
            .paused = self.paused,
            .diff_add = self.diff_add,
            .diff_del = self.diff_del,
            .diff_files = self.diff_files,
            .diff_ready = self.diff_ready,
            .started_ms = self.started_ms,
            .ended_ms = self.ended_ms,
            .depth = self.depth,
            .of = self.of,
            .parent_id = self.parent_id,
        };
        if (self.task.len > 0) meta.task.set(self.task.get());
        return meta;
    }
};

const Identity = struct {
    display: [DISPLAY_BYTES_MAX]u8 = undefined,
    display_len: u8 = 0,
    name: [TITLE_BYTES_MAX]u8 = undefined,
    name_len: ?u16 = null,
    description: [DESCRIPTION_BYTES_MAX]u8 = undefined,
    description_len: u16 = 0,
};

/// The subagent's `display_description` of its state value, cut to its limit at a codepoint;
/// "" for none. Its line breaks stay: the card puts them on one line.
fn description_text(value: wire.Value) []const u8 {
    if (value != .object) return "";
    const field = value.object.get("display_description") orelse return "";
    if (field != .string or !std.unicode.utf8ValidateSlice(field.string)) return "";
    return @import("titan").markdown.clip_utf8(field.string, DESCRIPTION_BYTES_MAX);
}

fn display_text(value: wire.Value) []const u8 {
    if (value != .object) return "";
    const field = value.object.get("display_title") orelse return "";
    if (field != .string or field.string.len > DISPLAY_BYTES_MAX) return "";
    const view = std.unicode.Utf8View.init(field.string) catch return "";
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| switch (cp) {
        0...0x1f,
        0x7f...0x9f,
        0x61c,
        0x200e...0x200f,
        0x2028...0x202e,
        0x2066...0x2069,
        => return "",
        else => {},
    };
    return field.string;
}

pub const RunId = struct {
    bytes: [ID_MAX]u8 = undefined,
    len: u8,

    pub fn from(id: []const u8) Error!RunId {
        if (id.len == 0 or id.len > ID_MAX) return error.InvalidSubagent;
        var result: RunId = .{ .len = @intCast(id.len) };
        @memcpy(result.bytes[0..id.len], id);
        return result;
    }

    pub fn get(id: *const RunId) []const u8 {
        return id.bytes[0..id.len];
    }
};

/// UI state for one owner, keyed by run ID, not by a roster slot.
pub const Dismissals = struct {
    const Phase = enum { held, ended, reopen, closed };
    const Entry = struct { id: RunId, phase: Phase };
    const entries_max = 2 * SUBAGENTS_MAX;
    entries: std.MultiArrayList(Entry) = .empty,

    pub const ReserveError = std.mem.Allocator.Error || error{TooManySubagents};

    pub fn reserve(list: *Dismissals, gpa: std.mem.Allocator, count: u32) ReserveError!void {
        if (list.entries.len + count > entries_max) return error.TooManySubagents;
        try list.entries.ensureUnusedCapacity(gpa, count);
    }

    pub fn deinit(list: *Dismissals, gpa: std.mem.Allocator) void {
        list.entries.deinit(gpa);
    }

    fn find(list: *const Dismissals, id: []const u8) ?usize {
        for (list.entries.items(.id), 0..) |*entry, i| {
            if (std.mem.eql(u8, id, entry.get())) return i;
        }
        return null;
    }

    pub fn hidden(list: *const Dismissals, id: []const u8) bool {
        const i = list.find(id) orelse return false;
        return switch (list.entries.items(.phase)[i]) {
            .held, .ended => true,
            .reopen, .closed => false,
        };
    }

    pub fn blocks_tab(list: *const Dismissals, id: []const u8) bool {
        const i = list.find(id) orelse return false;
        return list.entries.items(.phase)[i] != .reopen;
    }

    pub fn close_tab(list: *Dismissals, id: []const u8) void {
        list.set(id, .closed);
    }

    pub fn hide(list: *Dismissals, id: []const u8, state: State) void {
        list.hide_at(id, state, 0);
    }

    pub fn hide_at(list: *Dismissals, id: []const u8, state: State, ended_ms: i64) void {
        const ended = state.known_end() or (state == .failed and ended_ms != 0);
        list.set(id, if (ended) .ended else .held);
    }

    fn set(list: *Dismissals, id: []const u8, phase: Phase) void {
        if (list.find(id)) |i| {
            list.entries.items(.phase)[i] = phase;
        } else {
            list.entries.appendAssumeCapacity(.{
                .id = RunId.from(id) catch unreachable,
                .phase = phase,
            });
        }
    }

    pub fn show(list: *Dismissals, id: []const u8) void {
        if (list.find(id)) |i| list.entries.swapRemove(i);
    }

    /// A held dismissal survives both an ambiguous failure (ended_ms == 0) and a missing row.
    /// An end counts once recorded (`ended_ms != 0` or `state.known_end()`)
    /// (dismissals_follow_runs, src/gui/app_subagents.odin:696-715).
    fn observe(phase: *Phase, state: State, ended_ms: i64, cleaning: bool) void {
        if (phase.* == .closed) {
            if (state != .running and (state.known_end() or ended_ms != 0)) {
                phase.* = .reopen;
            }
            return;
        }
        if (state.known_end() or (state == .failed and ended_ms != 0)) {
            phase.* = .ended;
        } else if (state == .running and !cleaning and phase.* == .ended) {
            phase.* = .reopen;
        }
    }

    pub fn update(list: *Dismissals, tabs: *Tabs, subagent: Subagent) void {
        const index = @backingInt(subagent);
        const id = tabs.session_id(index);
        const i = list.find(id) orelse return;
        const phase = &list.entries.items(.phase)[i];
        observe(
            phase,
            tabs.states[index],
            tabs.meta[index].ended_ms,
            tabs.meta[index].cleanup != .none,
        );
        if (phase.* != .reopen) return;
        list.entries.swapRemove(i);
    }

    pub fn update_row(list: *Dismissals, row: wire.SubagentInfo) void {
        const i = list.find(row.session) orelse return;
        const state = std.meta.stringToEnum(State, row.state) orelse return;
        const phase = &list.entries.items(.phase)[i];
        observe(phase, state, row.ended_ms, parse_cleanup_phase(row.phase) != .none);
        if (phase.* != .reopen) return;
        list.entries.swapRemove(i);
    }

    /// `rows` is the subagents/list reply that `tabs` loaded: an entry listed there stays, also
    /// when its subagent got no slot.
    pub fn load(
        list: *Dismissals,
        tabs: *Tabs,
        rows: []const wire.SubagentInfo,
        complete: bool,
    ) void {
        var i = list.entries.len;
        while (i > 0) {
            i -= 1;
            const id = list.entries.items(.id)[i].get();
            if (tabs.find(id)) |subagent| {
                list.update(tabs, subagent);
            } else if (complete and list.entries.items(.phase)[i] != .held and
                row_of(rows, id) == null)
            {
                list.entries.swapRemove(i);
            }
        }
    }

    /// `rows` is a background owner's subagents/list reply, with the subagents that got no slot.
    pub fn load_background(list: *Dismissals, rows: []const wire.SubagentInfo) void {
        var i = list.entries.len;
        while (i > 0) {
            i -= 1;
            const id = list.entries.items(.id)[i].get();
            const phase = &list.entries.items(.phase)[i];
            const row = row_of(rows, id) orelse {
                if (phase.* != .held) list.entries.swapRemove(i);
                continue;
            };
            const state = std.meta.stringToEnum(State, row.state) orelse continue;
            observe(phase, state, row.ended_ms, false);
            if (phase.* == .reopen) list.entries.swapRemove(i);
        }
    }
};

pub const Range = struct { start: u32 = 0, count: u32 = 0 };

/// A listed subagent whose cleanup waits for a person. It takes no roster slot: the sidebar
/// counts these subagents in one row, and the cleanup dialog lists the kept ones.
pub const NeedYou = struct {
    id: RunId,
    display: InlineText(DISPLAY_BYTES_MAX) = .{},
    name: InlineText(NAME_BYTES_MAX) = .{},
    result: InlineText(RESULT_BYTES_MAX) = .{},

    fn from_wire(entry: wire.SubagentInfo) Error!NeedYou {
        var need_you: NeedYou = .{ .id = try RunId.from(entry.session) };
        need_you.name.set(entry.name);
        const held_by = subagent_activity.HeldBy.parse(entry.held_by);
        const body = if (entry.@"error".len > 0)
            entry.@"error"
        else if (entry.result.len > 0)
            entry.result
        else if (held_by == .user)
            entry.held_reason
        else
            "";
        if (body.len > 0) need_you.result.set(body);
        return need_you;
    }

    /// Its display title, else its name, else "Unnamed subagent"
    /// (src/gui/app_sidebar_card.odin:22).
    pub fn label(need_you: *const NeedYou) []const u8 {
        if (need_you.display.len > 0) return need_you.display.get();
        if (need_you.name.len > 0) return need_you.name.get();
        return "Unnamed subagent";
    }
};

/// The subagents of an owner that have no row each: the ones past the slots ("+N more") and the
/// ones whose cleanup waits for a person ("N need you"). A dismissed ended subagent whose cleanup
/// needs no person is in neither.
pub const Counts = struct { more: u32 = 0, need_you: u32 = 0 };

/// True when a listed subagent goes to the need-you row, not to a slot: its cleanup waits for
/// a person and it does not run.
pub fn counts_as_need_you(entry: wire.SubagentInfo) bool {
    if (!entry.needs_you) return false;
    const state = std.meta.stringToEnum(State, entry.state) orelse return false;
    return switch (state) {
        .queued, .running, .sleeping => false,
        .done, .failed, .cancelled, .died => true,
    };
}

/// Outcome of picking an ended slot to reuse when a roster is at `SUBAGENTS_MAX`.
const Eviction = union(enum) {
    none,
    /// Evicted an already-dismissed ended slot: must not increment `counts.more`.
    dismissed: u32,
    /// Evicted a visible ended slot: counts in `counts.more` unless swapped with a `past_ids` run.
    listed: u32,
};

fn compute_dependent_wait_at(
    comptime Ctx: type,
    ctx: Ctx,
    n: u32,
    target: u32,
) subagent_activity.DependentWait {
    if (target >= n or ctx.is_live(target)) return .none;
    var wait: subagent_activity.DependentWait = .none;
    for (0..n) |i_usize| {
        const i: u32 = @intCast(i_usize);
        if (!ctx.is_live(i) or !ctx.is_listed(i)) continue;
        var child: u32 = i;
        var fast: ?u32 = i;
        var meet: ?u32 = null;
        var found = false;
        for (0..n) |_| {
            const p = ctx.parent(child) orelse break;
            if (p == target) {
                wait = wait.merge(ctx.edge_wait(child, p));
                if (wait == .review) return .review;
                found = true;
                break;
            }
            child = p;
            if (fast) |f| {
                const step1 = ctx.parent(f);
                fast = if (step1) |s1| ctx.parent(s1) else null;
                if (fast != null and fast.? == child) {
                    meet = child;
                    break;
                }
            }
        }
        if (!found) if (meet) |m| {
            var cur = m;
            for (0..n) |_| {
                const p = ctx.parent(cur) orelse break;
                if (p == target) {
                    wait = wait.merge(ctx.edge_wait(cur, p));
                    if (wait == .review) return .review;
                    break;
                }
                if (p == m) break;
                cur = p;
            }
        };
    }
    return wait;
}

fn compute_dependent_waits(
    comptime Ctx: type,
    ctx: Ctx,
    n: u32,
    out: []subagent_activity.DependentWait,
) void {
    const len = @min(n, @as(u32, @intCast(out.len)));
    @memset(out[0..len], .none);
    for (0..len) |i_usize| {
        const i: u32 = @intCast(i_usize);
        if (!ctx.is_live(i) or !ctx.is_listed(i)) continue;
        var child: u32 = i;
        var fast: ?u32 = i;
        var meet: ?u32 = null;
        for (0..len) |_| {
            const p = ctx.parent(child) orelse break;
            if (p < len and !ctx.is_live(p)) {
                out[p] = out[p].merge(ctx.edge_wait(child, p));
            }
            child = p;
            if (fast) |f| {
                const step1 = ctx.parent(f);
                fast = if (step1) |s1| ctx.parent(s1) else null;
                if (fast != null and fast.? == child) {
                    meet = child;
                    break;
                }
            }
        }
        if (meet) |m| {
            var cur = m;
            for (0..len) |_| {
                const p = ctx.parent(cur) orelse break;
                if (p < len and !ctx.is_live(p)) {
                    out[p] = out[p].merge(ctx.edge_wait(cur, p));
                }
                if (p == m) break;
                cur = p;
            }
        }
    }
}

fn wire_parent_index(list: []const wire.SubagentInfo, cur: usize) ?usize {
    const entry = list[cur];
    if (entry.of.len > 0) {
        for (list, 0..) |cand, j| {
            if (j != cur and std.mem.eql(u8, cand.session, entry.of)) return j;
        }
    }
    if (entry.parent_id.len > 0) {
        for (list, 0..) |cand, j| {
            if (j != cur and std.mem.eql(u8, cand.session, entry.parent_id)) return j;
        }
    }
    return null;
}

/// Marks every entry in `list` that is an ancestor (`of` or `parent_id`) of any live,
/// non-dismissed entry in `list`, cycle-safe in a single pass over live entries.
fn mark_wire_held(
    list: []const wire.SubagentInfo,
    dismissed: *const Dismissals,
    held: []bool,
) void {
    std.debug.assert(held.len == list.len);
    @memset(held, false);
    for (list, 0..) |entry, i| {
        if (counts_as_need_you(entry)) continue;
        const state = std.meta.stringToEnum(State, entry.state) orelse .running;
        if (!state.is_live()) continue;
        if (dismissed.hidden(entry.session)) continue;
        var cur = i;
        var fast: ?usize = i;
        var meet: ?usize = null;
        for (0..list.len) |_| {
            const p = wire_parent_index(list, cur) orelse break;
            held[p] = true;
            cur = p;
            if (fast) |f| {
                const step1 = wire_parent_index(list, f);
                fast = if (step1) |s1| wire_parent_index(list, s1) else null;
                if (fast != null and fast.? == cur) {
                    meet = cur;
                    break;
                }
            }
        }
        if (meet) |m| {
            var c = m;
            for (0..list.len) |_| {
                const p = wire_parent_index(list, c) orelse break;
                held[p] = true;
                if (p == m) break;
                c = p;
            }
        }
    }
}

/// Where a listed subagent goes: the need-you row, a slot, or nowhere.
const Place = enum { need_you, live, held, ended, dismissed };

fn place_of_held(
    entry: wire.SubagentInfo,
    is_held: bool,
    dismissed: *const Dismissals,
) Place {
    if (counts_as_need_you(entry)) return .need_you;
    // An unknown state takes a live slot, where its update fails as an invalid subagent.
    const state = std.meta.stringToEnum(State, entry.state) orelse return .live;
    return switch (state) {
        .queued, .running, .sleeping => .live,
        .done, .failed, .cancelled, .died => if (is_held)
            .held
        else if (dismissed.hidden(entry.session))
            .dismissed
        else
            .ended,
    };
}

/// The subagents of a list that find no slot. subagents/list is in start order, oldest first
/// (server/src/subagent/info.zig LIVE_SQL: ORDER BY created, id), so each kind cuts its oldest.
const Cut = struct {
    live: u32 = 0,
    held: u32 = 0,
    ended: u32 = 0,

    fn more(cut: Cut) u32 {
        return cut.live + cut.held + cut.ended;
    }
};

/// Live subagents take the `free` slots first, then finished subagents held by live dependents,
/// then ended ones newest first. A dismissed ended subagent takes no slot and no count.
fn cut_of_held(
    list: []const wire.SubagentInfo,
    free: u32,
    held_flags: []const bool,
    dismissed: *const Dismissals,
) Cut {
    var live: u32 = 0;
    var held: u32 = 0;
    var ended: u32 = 0;
    for (list, 0..) |entry, index| switch (place_of_held(entry, held_flags[index], dismissed)) {
        .live => live += 1,
        .held => held += 1,
        .ended => ended += 1,
        .need_you, .dismissed => {},
    };
    const live_cut = live -| free;
    const after_live = free - (live - live_cut);
    const held_cut = held -| after_live;
    const ended_free = after_live - (held - held_cut);
    return .{
        .live = live_cut,
        .held = held_cut,
        .ended = ended -| ended_free,
    };
}
fn row_of(rows: []const wire.SubagentInfo, id: []const u8) ?wire.SubagentInfo {
    for (rows) |row| {
        if (std.mem.eql(u8, row.session, id)) return row;
    }
    return null;
}

/// The sidebar rosters of the owners that are not open: one page of owners for each project
/// group, so a group that loads keeps the rows of the others. Only the open owner has tabs
/// and a live subscription. Resolve a background run again after opening the owner: a list
/// index is not an identity.
pub const Background = struct {
    pub const OWNERS_MAX = @import("../../../layouts/sidebar/sidebar.zig").PROJECT_ROWS *
        @import("../../../layouts/sidebar/sidebar.zig").PROJECTS_MAX;

    const BgSlot = struct {
        id: RunId = undefined,
        state: State = .queued,
        meta: BackgroundMeta = .{},
    };

    gpa: std.mem.Allocator,
    owners: [OWNERS_MAX]RunId = undefined,
    ranges: [OWNERS_MAX]Range = undefined,
    owner_count: u32 = 0,
    slots: std.MultiArrayList(BgSlot) = .empty,
    need_you_list: std.ArrayList(NeedYou) = .empty,
    ids: []RunId = &.{},
    states: []State = &.{},
    meta: []BackgroundMeta = &.{},
    count: u32 = 0,
    need_you: []NeedYou = &.{},
    need_you_kept: u32 = 0,
    need_you_ranges: [OWNERS_MAX]Range = undefined,
    counts: [OWNERS_MAX]Counts = undefined,

    pub fn init(gpa: std.mem.Allocator) Background {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Background) void {
        self.slots.deinit(self.gpa);
        self.need_you_list.deinit(self.gpa);
        self.* = .{ .gpa = self.gpa };
    }

    pub fn clear(self: *Background) void {
        self.slots.clearRetainingCapacity();
        self.need_you_list.clearRetainingCapacity();
        self.owner_count = 0;
        self.count = 0;
        self.need_you_kept = 0;
        self.sync_views();
    }

    fn sync_views(self: *Background) void {
        const s = self.slots.slice();
        self.ids = s.items(.id);
        self.states = s.items(.state);
        self.meta = s.items(.meta);
        self.need_you = self.need_you_list.items;
    }

    fn owner_index(self: *const Background, owner: []const u8) ?u32 {
        for (self.owners[0..self.owner_count], 0..) |*id, index| {
            if (std.mem.eql(u8, owner, id.get())) return @intCast(index);
        }
        return null;
    }

    pub fn range(self: *const Background, owner: []const u8) Range {
        const index = self.owner_index(owner) orelse return .{};
        return self.ranges[index];
    }
    /// Returns the background owner session ID that currently holds `run_id`, if any.
    pub fn owner_of_run(self: *const Background, run_id: []const u8) ?[]const u8 {
        if (run_id.len == 0) return null;
        for (0..self.owner_count) |o| {
            const rows = self.ranges[o];
            for (rows.start..rows.start + rows.count) |idx| {
                if (std.mem.eql(u8, self.ids[idx].get(), run_id)) return self.owners[o].get();
            }
        }
        return null;
    }

    pub fn has_live(self: *const Background, owner: []const u8) bool {
        const rows = self.range(owner);
        for (rows.start..rows.start + rows.count) |idx| {
            if (self.states[idx].is_live()) return true;
        }
        return false;
    }

    pub fn find_state(self: *const Background, owner: []const u8, id: []const u8) ?State {
        const rows = self.range(owner);
        for (rows.start..rows.start + rows.count) |idx| {
            if (std.mem.eql(u8, self.ids[idx].get(), id)) return self.states[idx];
        }
        return null;
    }

    pub fn has_row(self: *const Background, owner: []const u8, id: []const u8) bool {
        if (self.find_state(owner, id) != null) return true;
        for (self.need_you_of(owner)) |item| {
            if (std.mem.eql(u8, item.id.get(), id)) return true;
        }
        return false;
    }

    const DependentCtx = struct {
        bg: *const Background,
        rows: Range,
        dismissed: ?*const Dismissals,

        fn is_live(ctx: DependentCtx, offset: u32) bool {
            return ctx.bg.states[ctx.rows.start + offset].is_live();
        }

        fn is_listed(ctx: DependentCtx, offset: u32) bool {
            const d = ctx.dismissed orelse return true;
            return !d.hidden(ctx.bg.ids[ctx.rows.start + offset].get());
        }

        fn find_id(ctx: DependentCtx, id: []const u8) ?u32 {
            if (id.len == 0) return null;
            for (0..ctx.rows.count) |off| {
                const idx = ctx.rows.start + @as(u32, @intCast(off));
                if (std.mem.eql(u8, ctx.bg.ids[idx].get(), id)) return @intCast(off);
            }
            return null;
        }

        fn parent(ctx: DependentCtx, offset: u32) ?u32 {
            const idx = ctx.rows.start + offset;
            if (ctx.find_id(ctx.bg.meta[idx].of.get())) |p| {
                if (p != offset) return p;
            }
            if (ctx.find_id(ctx.bg.meta[idx].parent_id.get())) |p| {
                if (p != offset) return p;
            }
            return null;
        }

        fn edge_wait(ctx: DependentCtx, child: u32, p: u32) subagent_activity.DependentWait {
            const c_idx = ctx.rows.start + child;
            const p_idx = ctx.rows.start + p;
            const m = &ctx.bg.meta[c_idx];
            const of = m.of.get();
            const is_review = (m.role == .reviewer or m.specialty == .review) and
                (of.len == 0 or std.mem.eql(u8, of, ctx.bg.ids[p_idx].get()));
            return if (is_review) .review else .dependent;
        }
    };

    pub fn dependent_wait_at(
        self: *const Background,
        rows: Range,
        dismissed: ?*const Dismissals,
        target_offset: u32,
    ) subagent_activity.DependentWait {
        return compute_dependent_wait_at(
            DependentCtx,
            .{ .bg = self, .rows = rows, .dismissed = dismissed },
            rows.count,
            target_offset,
        );
    }

    pub fn dependent_waits(
        self: *const Background,
        rows: Range,
        dismissed: ?*const Dismissals,
        out: []subagent_activity.DependentWait,
    ) void {
        compute_dependent_waits(
            DependentCtx,
            .{ .bg = self, .rows = rows, .dismissed = dismissed },
            rows.count,
            out,
        );
    }

    pub fn counts_of(self: *const Background, owner: []const u8) Counts {
        const index = self.owner_index(owner) orelse return .{};
        return self.counts[index];
    }

    pub fn need_you_of(self: *const Background, owner: []const u8) []const NeedYou {
        const index = self.owner_index(owner) orelse return &.{};
        const kept = self.need_you_ranges[index];
        return self.need_you[kept.start..][0..kept.count];
    }

    pub fn set_need_you_name(self: *Background, id: []const u8, title: []const u8) void {
        if (title.len == 0) return;
        for (self.need_you[0..self.need_you_kept]) |*run| {
            if (std.mem.eql(u8, run.id.get(), id)) run.name.set(title);
        }
    }

    pub fn set_need_you_display(self: *Background, id: []const u8, value: wire.Value) void {
        const title = display_text(value);
        for (self.need_you[0..self.need_you_kept]) |*run| {
            if (std.mem.eql(u8, run.id.get(), id)) run.display.set(title);
        }
    }

    /// Removes a resolved cleanup run from all background owners and updates their need-you count.
    pub fn remove_need_you(self: *Background, id: []const u8) void {
        var idx: u32 = 0;
        while (idx < self.need_you_kept) {
            if (!std.mem.eql(u8, self.need_you[idx].id.get(), id)) {
                idx += 1;
                continue;
            }
            _ = self.need_you_list.orderedRemove(idx);
            self.need_you_kept -= 1;
            self.sync_views();
            for (0..self.owner_count) |o| {
                const r = &self.need_you_ranges[o];
                if (idx >= r.start and idx < r.start + r.count) {
                    r.count -= 1;
                    self.counts[o].need_you -|= 1;
                } else if (r.start > idx) {
                    r.start -= 1;
                }
            }
        }
    }

    /// Drops `owner` and its rows; the owners after it keep their order and their rows.
    pub fn remove(self: *Background, owner: []const u8) void {
        const index = self.owner_index(owner) orelse return;
        const rows = self.ranges[index];
        const rows_end = rows.start + rows.count;
        std.debug.assert(rows_end <= self.count);
        const tail = self.count - rows_end;
        @memmove(self.ids[rows.start..][0..tail], self.ids[rows_end..self.count]);
        @memmove(self.states[rows.start..][0..tail], self.states[rows_end..self.count]);
        @memmove(self.meta[rows.start..][0..tail], self.meta[rows_end..self.count]);
        self.count -= rows.count;
        self.slots.shrinkRetainingCapacity(self.count);
        const kept = self.need_you_ranges[index];
        const kept_end = kept.start + kept.count;
        std.debug.assert(kept_end <= self.need_you_kept);
        const kept_tail = self.need_you_kept - kept_end;
        @memmove(
            self.need_you[kept.start..][0..kept_tail],
            self.need_you[kept_end..self.need_you_kept],
        );
        self.need_you_kept -= kept.count;
        self.need_you_list.shrinkRetainingCapacity(self.need_you_kept);
        self.sync_views();
        for (index..self.owner_count - 1) |o| {
            self.owners[o] = self.owners[o + 1];
            self.ranges[o] = self.ranges[o + 1];
            self.need_you_ranges[o] = self.need_you_ranges[o + 1];
            self.counts[o] = self.counts[o + 1];
        }
        self.owner_count -= 1;
        for (0..self.owner_count) |o| {
            if (self.ranges[o].start >= rows_end) self.ranges[o].start -= rows.count;
            if (self.need_you_ranges[o].start >= kept_end) {
                self.need_you_ranges[o].start -= kept.count;
            }
        }
    }

    /// The live subagents, then the newest ended ones, take the slots left; the others count in
    /// `counts`. `dismissed` is the owner's dismissals: a dismissed ended subagent gets no slot.
    pub fn append(
        self: *Background,
        owner: []const u8,
        list: []const wire.SubagentInfo,
        dismissed: *const Dismissals,
    ) Error!void {
        self.remove(owner);
        if (list.len == 0) return;
        if (self.owner_count == OWNERS_MAX) return error.TooManySubagents;
        const start = self.count;
        const need_you_start = self.need_you_kept;
        const owner_id = try RunId.from(owner);
        const held_flags = try self.gpa.alloc(bool, list.len);
        defer self.gpa.free(held_flags);
        mark_wire_held(list, dismissed, held_flags);
        errdefer {
            self.slots.shrinkRetainingCapacity(start);
            self.need_you_list.shrinkRetainingCapacity(need_you_start);
            self.count = start;
            self.need_you_kept = need_you_start;
            self.sync_views();
        }
        const cut = cut_of_held(list, SUBAGENTS_MAX - self.count, held_flags, dismissed);
        var live_skipped: u32 = 0;
        var held_skipped: u32 = 0;
        var ended_skipped: u32 = 0;
        var need_you_count: u32 = 0;
        for (list, 0..) |entry, entry_idx| {
            switch (place_of_held(entry, held_flags[entry_idx], dismissed)) {
                .need_you => {
                    need_you_count += 1;
                    if (self.need_you_kept < SUBAGENTS_MAX) {
                        try self.need_you_list.append(self.gpa, try .from_wire(entry));
                        self.need_you_kept += 1;
                    }
                    continue;
                },
                .dismissed => continue,
                .live => if (live_skipped < cut.live) {
                    live_skipped += 1;
                    continue;
                },
                .held => if (held_skipped < cut.held) {
                    held_skipped += 1;
                    continue;
                },
                .ended => if (ended_skipped < cut.ended) {
                    ended_skipped += 1;
                    continue;
                },
            }
            const state = std.meta.stringToEnum(State, entry.state) orelse
                return error.InvalidSubagent;
            try self.slots.append(self.gpa, .{
                .id = try RunId.from(entry.session),
                .state = state,
                .meta = BackgroundMeta.from_wire(entry),
            });
            self.count += 1;
        }
        self.sync_views();
        self.owners[self.owner_count] = owner_id;
        self.ranges[self.owner_count] = .{ .start = start, .count = self.count - start };
        self.need_you_ranges[self.owner_count] = .{
            .start = need_you_start,
            .count = self.need_you_kept - need_you_start,
        };
        self.counts[self.owner_count] = .{ .more = cut.more(), .need_you = need_you_count };
        self.owner_count += 1;
    }

    fn ensure_owner(self: *Background, owner: []const u8) Error!u32 {
        if (self.owner_index(owner)) |existing| return existing;
        if (self.owner_count == OWNERS_MAX) return error.TooManySubagents;
        const owner_id = try RunId.from(owner);
        const idx = self.owner_count;
        self.owners[idx] = owner_id;
        self.ranges[idx] = .{ .start = self.count, .count = 0 };
        self.need_you_ranges[idx] = .{ .start = self.need_you_kept, .count = 0 };
        self.counts[idx] = .{};
        self.owner_count += 1;
        return idx;
    }

    fn remove_row(self: *Background, owner_idx: u32, row_idx: u32) void {
        const tail = self.count - (row_idx + 1);
        @memmove(self.ids[row_idx..][0..tail], self.ids[row_idx + 1 .. self.count]);
        @memmove(self.states[row_idx..][0..tail], self.states[row_idx + 1 .. self.count]);
        @memmove(self.meta[row_idx..][0..tail], self.meta[row_idx + 1 .. self.count]);
        self.count -= 1;
        self.slots.shrinkRetainingCapacity(self.count);
        self.sync_views();
        self.ranges[owner_idx].count -= 1;
        for (0..self.owner_count) |o| {
            if (o != owner_idx and self.ranges[o].start > row_idx) {
                self.ranges[o].start -= 1;
            }
        }
    }

    /// Picks the oldest free ended slot of `owner_idx`, preferring dismissed ended slots first.
    fn evict_ended_slot(
        self: *const Background,
        rows: Range,
        dismissed: *const Dismissals,
    ) Eviction {
        var first_listed: ?u32 = null;
        for (0..rows.count) |offset_usize| {
            const offset: u32 = @intCast(offset_usize);
            const idx = rows.start + offset;
            if (self.states[idx].is_live()) continue;
            if (self.dependent_wait_at(rows, dismissed, offset) != .none) continue;
            if (dismissed.hidden(self.ids[idx].get())) return .{ .dismissed = idx };
            if (first_listed == null) first_listed = idx;
        }
        if (first_listed) |idx| return .{ .listed = idx };
        return .none;
    }

    /// Stashes the active owner's `Tabs` into `Background` without losing live rows, metadata,
    /// need-you entries, or overflow counts.
    pub fn stash(
        self: *Background,
        owner: []const u8,
        tabs: *const Tabs,
        dismissed: *const Dismissals,
    ) Error!void {
        self.remove(owner);
        if (tabs.count == 0 and tabs.need_you_kept == 0 and
            tabs.counts.more == 0 and tabs.counts.need_you == 0)
        {
            return;
        }
        if (self.owner_count == OWNERS_MAX) return error.TooManySubagents;
        const owner_id = try RunId.from(owner);
        const start = self.count;
        const need_you_start = self.need_you_kept;
        errdefer {
            self.slots.shrinkRetainingCapacity(start);
            self.need_you_list.shrinkRetainingCapacity(need_you_start);
            self.count = start;
            self.need_you_kept = need_you_start;
            self.sync_views();
        }
        const waits = try self.gpa.alloc(subagent_activity.DependentWait, tabs.count);
        defer self.gpa.free(waits);
        tabs.dependent_waits(dismissed, waits);

        var extra_more: u32 = 0;
        const passes = [_]enum { live, held, ended }{ .live, .held, .ended };
        for (passes) |pass| {
            for (0..tabs.count) |i_usize| {
                const i: u32 = @intCast(i_usize);
                const state = tabs.states[i];
                const id = tabs.session_id(i);
                const bucket: @TypeOf(pass) = if (state.is_live())
                    .live
                else if (waits[i] != .none)
                    .held
                else if (dismissed.hidden(id))
                    continue
                else
                    .ended;
                if (bucket != pass) continue;
                if (self.count == SUBAGENTS_MAX) {
                    extra_more += 1;
                    continue;
                }
                try self.slots.append(self.gpa, .{
                    .id = try RunId.from(id),
                    .state = state,
                    .meta = BackgroundMeta.from_tabs(
                        tabs.meta[i],
                        tabs.identities[i],
                    ),
                });
                self.count += 1;
            }
        }
        for (tabs.need_you[0..tabs.need_you_kept]) |item| {
            if (self.need_you_kept >= SUBAGENTS_MAX) break;
            try self.need_you_list.append(self.gpa, item);
            self.need_you_kept += 1;
        }
        self.sync_views();
        const total_more = tabs.counts.more + extra_more;
        if (self.count == start and self.need_you_kept == need_you_start and
            total_more == 0 and tabs.counts.need_you == 0)
        {
            return;
        }
        self.owners[self.owner_count] = owner_id;
        self.ranges[self.owner_count] = .{ .start = start, .count = self.count - start };
        self.need_you_ranges[self.owner_count] = .{
            .start = need_you_start,
            .count = self.need_you_kept - need_you_start,
        };
        self.counts[self.owner_count] = .{
            .more = total_more,
            .need_you = tabs.counts.need_you,
        };
        self.owner_count += 1;
    }

    /// Upserts one `subagent.updated` payload into `owner`'s background roster.
    pub fn upsert(
        self: *Background,
        owner: []const u8,
        data: wire.SubagentInfo,
        dismissed: *const Dismissals,
    ) Error!void {
        const state = std.meta.stringToEnum(State, data.state) orelse return error.InvalidSubagent;
        const run_id = try RunId.from(data.session);
        if (counts_as_need_you(data)) {
            const owner_idx = try self.ensure_owner(owner);
            const rows = self.ranges[owner_idx];
            for (rows.start..rows.start + rows.count) |idx| {
                if (std.mem.eql(u8, self.ids[idx].get(), data.session)) {
                    self.remove_row(owner_idx, @intCast(idx));
                    break;
                }
            }
            const kept = self.need_you_ranges[owner_idx];
            var item = try NeedYou.from_wire(data);
            for (kept.start..kept.start + kept.count) |idx| {
                if (!std.mem.eql(u8, self.need_you[idx].id.get(), data.session)) continue;
                if (item.display.len == 0 and self.need_you[idx].display.len > 0) {
                    item.display = self.need_you[idx].display;
                }
                if (item.name.len == 0 and self.need_you[idx].name.len > 0) {
                    item.name = self.need_you[idx].name;
                }
                self.need_you[idx] = item;
                return;
            }
            self.counts[owner_idx].need_you += 1;
            if (self.need_you_kept < SUBAGENTS_MAX) {
                const insert_at = kept.start + kept.count;
                try self.need_you_list.insert(self.gpa, insert_at, item);
                self.need_you_kept += 1;
                self.sync_views();
                self.need_you_ranges[owner_idx].count += 1;
                for (0..self.owner_count) |o| {
                    if (o != owner_idx and self.need_you_ranges[o].start >= insert_at) {
                        self.need_you_ranges[o].start += 1;
                    }
                }
            }
            return;
        }

        self.remove_need_you(data.session);
        if (self.owner_index(owner)) |owner_idx| {
            const rows = self.ranges[owner_idx];
            for (rows.start..rows.start + rows.count) |idx| {
                if (!std.mem.eql(u8, self.ids[idx].get(), data.session)) continue;
                self.states[idx] = state;
                var bg_meta = BackgroundMeta.from_wire(data);
                if (bg_meta.task.len == 0 and self.meta[idx].task.len > 0) {
                    bg_meta.task = self.meta[idx].task;
                }
                if (bg_meta.name.len == 0 and self.meta[idx].name.len > 0) {
                    bg_meta.name = self.meta[idx].name;
                }
                self.meta[idx] = bg_meta;
                return;
            }
            if (!state.is_live() and dismissed.hidden(data.session)) return;
            if (self.count == SUBAGENTS_MAX) {
                if (state.is_live()) {
                    switch (self.evict_ended_slot(rows, dismissed)) {
                        .dismissed => |idx| {
                            self.ids[idx] = run_id;
                            self.states[idx] = state;
                            self.meta[idx] = BackgroundMeta.from_wire(data);
                            return;
                        },
                        .listed => |idx| {
                            self.ids[idx] = run_id;
                            self.states[idx] = state;
                            self.meta[idx] = BackgroundMeta.from_wire(data);
                            self.counts[owner_idx].more += 1;
                            return;
                        },
                        .none => {},
                    }
                }
                self.counts[owner_idx].more += 1;
                return error.TooManySubagents;
            }
            const insert_at = rows.start + rows.count;
            try self.slots.insert(self.gpa, insert_at, .{
                .id = run_id,
                .state = state,
                .meta = BackgroundMeta.from_wire(data),
            });
            self.count += 1;
            self.sync_views();
            self.ranges[owner_idx].count += 1;
            for (0..self.owner_count) |o| {
                if (o != owner_idx and self.ranges[o].start >= insert_at) {
                    self.ranges[o].start += 1;
                }
            }
            return;
        }

        if (!state.is_live() and dismissed.hidden(data.session)) return;
        if (self.count == SUBAGENTS_MAX) return error.TooManySubagents;
        const owner_idx = try self.ensure_owner(owner);
        const insert_at = self.count;
        try self.slots.append(self.gpa, .{
            .id = run_id,
            .state = state,
            .meta = BackgroundMeta.from_wire(data),
        });
        self.count += 1;
        self.sync_views();
        self.ranges[owner_idx] = .{ .start = insert_at, .count = 1 };
    }
};

/// Scheduled auto-cleanup entry for a finished subagent (Wclean, src/gui/app_subagents.odin:769).
pub const Wclean = struct {
    id: RunId,
    at: u64,
    plan: bool = false,
};

pub const Tabs = struct {
    const Kind = enum { pinned, automatic, preview };

    const Slot = struct {
        id: [ID_MAX]u8 = undefined,
        length: u8 = 0,
        view_key: u64 = 0,
        state: State = .queued,
        cleanup_at: ?u64 = null,
        cleanup_plan: bool = false,
        identity: Identity = .{},
        meta: Meta = .{},
        plan_label: [PLAN_LABEL_BYTES_MAX]u8 = undefined,
        plan_length: u8 = 0,
        plan: i64 = 0,
        plan_step: i64 = 0,
        own_plan: i64 = 0,
        plan_pick: i64 = 0,
        plan_popup: bool = false,
        cached: bool = false,
    };

    const OpenTab = struct {
        subagent: Subagent = @fromBackingInt(0),
        kind: Kind = .preview,
    };

    gpa: std.mem.Allocator,
    slots: std.MultiArrayList(Slot) = .empty,
    open_tabs: std.MultiArrayList(OpenTab) = .empty,
    need_you_list: std.ArrayList(NeedYou) = .empty,
    past_ids_list: std.ArrayList(RunId) = .empty,

    ids: [][ID_MAX]u8 = &.{},
    lengths: []u8 = &.{},
    view_keys: []u64 = &.{},
    states: []State = &.{},
    cleanup_at: []?u64 = &.{},
    cleanup_plan: []bool = &.{},
    identities: []Identity = &.{},
    meta: []Meta = &.{},
    plan_labels: [][PLAN_LABEL_BYTES_MAX]u8 = &.{},
    plan_lengths: []u8 = &.{},
    plans: []i64 = &.{},
    plan_steps: []i64 = &.{},
    own_plans: []i64 = &.{},
    plan_picks: []i64 = &.{},
    plan_popups: []bool = &.{},
    /// The rows that `seed_from_background` read from the roster cache, with no update since.
    /// A subagents/list reply of this open is newer than them, also when it is stale.
    cached: []bool = &.{},
    loading: bool = false,
    count: u16 = 0,
    opened: []Subagent = &.{},
    kinds: []Kind = &.{},
    open_count: u16 = 0,
    active: ?u32 = null,
    /// The listed subagents whose cleanup waits for a person, with no slot each: the first
    /// `need_you_kept` of the last list.
    need_you: []NeedYou = &.{},
    need_you_kept: u16 = 0,
    /// The rows of the last list with no slot each, also the need-you ones past `need_you`.
    counts: Counts = .{},
    /// The live subagents counted in `counts.more`, the first `past_kept` of them: a repeated
    /// event counts once, and an end takes its subagent out of the count.
    past_kept: u16 = 0,

    pub fn init(gpa: std.mem.Allocator) Tabs {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Tabs) void {
        self.slots.deinit(self.gpa);
        self.open_tabs.deinit(self.gpa);
        self.need_you_list.deinit(self.gpa);
        self.past_ids_list.deinit(self.gpa);
        self.* = .{ .gpa = self.gpa };
    }

    pub fn clear(self: *Tabs) void {
        self.slots.clearRetainingCapacity();
        self.open_tabs.clearRetainingCapacity();
        self.need_you_list.clearRetainingCapacity();
        self.past_ids_list.clearRetainingCapacity();
        self.loading = false;
        self.count = 0;
        self.open_count = 0;
        self.active = null;
        self.need_you_kept = 0;
        self.counts = .{};
        self.past_kept = 0;
        self.sync_views();
    }

    fn sync_views(self: *Tabs) void {
        const s = self.slots.slice();
        self.ids = s.items(.id);
        self.lengths = s.items(.length);
        self.view_keys = s.items(.view_key);
        self.states = s.items(.state);
        self.cleanup_at = s.items(.cleanup_at);
        self.cleanup_plan = s.items(.cleanup_plan);
        self.identities = s.items(.identity);
        self.meta = s.items(.meta);
        self.plan_labels = s.items(.plan_label);
        self.plan_lengths = s.items(.plan_length);
        self.plans = s.items(.plan);
        self.plan_steps = s.items(.plan_step);
        self.own_plans = s.items(.own_plan);
        self.plan_picks = s.items(.plan_pick);
        self.plan_popups = s.items(.plan_popup);
        self.cached = s.items(.cached);
        const o = self.open_tabs.slice();
        self.opened = o.items(.subagent);
        self.kinds = o.items(.kind);
        self.need_you = self.need_you_list.items;
    }

    pub fn session_id(self: *const Tabs, index: u32) []const u8 {
        std.debug.assert(index < self.count);
        return self.ids[index][0..self.lengths[index]];
    }

    pub fn has_live(self: *const Tabs) bool {
        if (self.past_kept > 0) return true;
        for (0..self.count) |i| {
            if (self.states[i].is_live()) return true;
        }
        return false;
    }

    /// Seeds `Tabs` from cached `Background` rows for `owner` while an async refresh runs.
    pub fn seed_from_background(
        self: *Tabs,
        background: *const Background,
        owner: []const u8,
    ) void {
        self.clear();
        const rows = background.range(owner);
        const n = @min(rows.count, SUBAGENTS_MAX);
        self.slots.ensureTotalCapacity(self.gpa, n) catch {
            self.counts = background.counts_of(owner);
            self.counts.more +|= n;
            return;
        };
        self.open_tabs.ensureTotalCapacity(self.gpa, n) catch {
            self.counts = background.counts_of(owner);
            self.counts.more +|= n;
            return;
        };
        for (0..n) |offset| {
            const src = rows.start + @as(u32, @intCast(offset));
            const i: u16 = @intCast(offset);
            self.slots.appendAssumeCapacity(.{});
            self.open_tabs.appendAssumeCapacity(.{});
            self.sync_views();
            const id = background.ids[src].get();
            @memcpy(self.ids[i][0..id.len], id);
            self.lengths[i] = @intCast(id.len);
            self.view_keys[i] = std.hash.Wyhash.hash(0, id);
            self.states[i] = background.states[src];
            self.cleanup_at[i] = null;
            self.cleanup_plan[i] = false;
            self.identities[i] = .{};
            self.meta[i] = background.meta[src].to_meta();
            self.plan_lengths[i] = 0;
            self.plans[i] = 0;
            self.plan_steps[i] = 0;
            self.own_plans[i] = 0;
            self.plan_picks[i] = 0;
            self.plan_popups[i] = false;
            self.cached[i] = true;
            self.count += 1;
            if (background.meta[src].name.len > 0) {
                self.set_name(@fromBackingInt(i), background.meta[src].name.get());
            }
        }
        const need_you = background.need_you_of(owner);
        const ny_n = @min(need_you.len, SUBAGENTS_MAX);
        if (self.need_you_list.ensureTotalCapacity(self.gpa, ny_n)) |_| {
            for (0..ny_n) |idx| self.need_you_list.appendAssumeCapacity(need_you[idx]);
            self.need_you_kept = @intCast(ny_n);
        } else |_| {}
        self.sync_views();
        self.counts = background.counts_of(owner);
    }

    pub fn index_at(self: *const Tabs, tab: u32) u32 {
        std.debug.assert(tab < self.open_count);
        return @backingInt(self.opened[tab]);
    }

    pub fn snapshot(self: *const Tabs, index: u32) subagent_activity.Snapshot {
        std.debug.assert(index < self.count);
        return self.meta[index].snapshot(self.states[index]);
    }

    const DependentCtx = struct {
        tabs: *const Tabs,
        dismissed: ?*const Dismissals,

        fn is_live(ctx: DependentCtx, idx: u32) bool {
            return ctx.tabs.states[idx].is_live();
        }

        fn is_listed(ctx: DependentCtx, idx: u32) bool {
            const d = ctx.dismissed orelse return true;
            return !d.hidden(ctx.tabs.session_id(idx));
        }

        fn find_id(ctx: DependentCtx, id: []const u8) ?u32 {
            if (id.len == 0) return null;
            for (0..ctx.tabs.count) |i| {
                const idx: u32 = @intCast(i);
                if (std.mem.eql(u8, ctx.tabs.session_id(idx), id)) return idx;
            }
            return null;
        }

        fn parent(ctx: DependentCtx, idx: u32) ?u32 {
            if (ctx.find_id(ctx.tabs.meta[idx].of.get())) |p| {
                if (p != idx) return p;
            }
            if (ctx.find_id(ctx.tabs.meta[idx].parent_id.get())) |p| {
                if (p != idx) return p;
            }
            return null;
        }

        fn edge_wait(ctx: DependentCtx, child: u32, p: u32) subagent_activity.DependentWait {
            const m = &ctx.tabs.meta[child];
            const of = m.of.get();
            const is_review = (m.role == .reviewer or m.specialty == .review) and
                (of.len == 0 or std.mem.eql(u8, of, ctx.tabs.session_id(p)));
            return if (is_review) .review else .dependent;
        }
    };

    pub fn dependent_wait_at(
        self: *const Tabs,
        dismissed: ?*const Dismissals,
        target: u32,
    ) subagent_activity.DependentWait {
        return compute_dependent_wait_at(
            DependentCtx,
            .{ .tabs = self, .dismissed = dismissed },
            self.count,
            target,
        );
    }

    pub fn dependent_waits(
        self: *const Tabs,
        dismissed: ?*const Dismissals,
        out: []subagent_activity.DependentWait,
    ) void {
        compute_dependent_waits(
            DependentCtx,
            .{ .tabs = self, .dismissed = dismissed },
            self.count,
            out,
        );
    }

    pub fn status(self: *const Tabs, index: u32) []const u8 {
        return switch (self.states[index]) {
            .queued => "Queued",
            .running => "Running",
            .sleeping => "Waiting",
            .done => "Done",
            .failed => "Failed",
            .cancelled => "Cancelled",
            .died => "Died",
        };
    }

    /// True when the active subagent tab is currently running
    /// (subagent_running, src/gui/app_subagents.odin:454).
    pub fn active_running(self: *const Tabs) bool {
        const tab = self.active orelse return false;
        return self.states[self.index_at(tab)] == .running;
    }

    pub fn role_icon(self: *const Tabs, tab: u32) @import("titan").command.Icon {
        const meta = &self.meta[self.index_at(tab)];
        return subagent_activity.subagent_role_icon(meta.role, meta.specialty);
    }

    pub fn icon_color(self: *const Tabs, tab: u32) @import("titan").command.ColorToken {
        const idx = self.index_at(tab);
        if (self.meta[idx].cleanup != .none and self.states[idx] != .failed) return .warning;
        return self.states[idx].color();
    }

    pub fn set_name(self: *Tabs, subagent: Subagent, title: []const u8) void {
        const identity = &self.identities[@backingInt(subagent)];
        const kept = @import("titan").markdown.clip_utf8(title, identity.name.len);
        @memcpy(identity.name[0..kept.len], kept);
        identity.name_len = @intCast(kept.len);
    }

    pub fn set_display(self: *Tabs, subagent: Subagent, value: wire.Value) void {
        const identity = &self.identities[@backingInt(subagent)];
        const title = display_text(value);
        @memcpy(identity.display[0..title.len], title);
        identity.display_len = @intCast(title.len);
        const objective = description_text(value);
        @memcpy(identity.description[0..objective.len], objective);
        identity.description_len = @intCast(objective.len);
    }

    pub fn find_need_you(self: *Tabs, id: []const u8) ?*NeedYou {
        for (self.need_you[0..self.need_you_kept]) |*run| {
            if (std.mem.eql(u8, run.id.get(), id)) return run;
        }
        return null;
    }

    pub fn set_need_you_name(self: *Tabs, id: []const u8, title: []const u8) void {
        if (title.len == 0) return;
        const run = self.find_need_you(id) orelse return;
        run.name.set(title);
    }

    pub fn set_need_you_display(self: *Tabs, id: []const u8, value: wire.Value) void {
        const run = self.find_need_you(id) orelse return;
        run.display.set(display_text(value));
    }

    /// Removes a resolved cleanup run from `need_you` and decrements `counts.need_you`.
    pub fn remove_need_you(self: *Tabs, id: []const u8) void {
        var idx: u16 = 0;
        while (idx < self.need_you_kept) {
            if (!std.mem.eql(u8, self.need_you[idx].id.get(), id)) {
                idx += 1;
                continue;
            }
            _ = self.need_you_list.orderedRemove(idx);
            self.need_you_kept -= 1;
            self.sync_views();
            self.counts.need_you -|= 1;
        }
    }

    /// The subagent's display description; "" for none.
    pub fn description(self: *const Tabs, index: u32) []const u8 {
        std.debug.assert(index < self.count);
        const identity = &self.identities[index];
        return identity.description[0..identity.description_len];
    }

    pub fn find(self: *const Tabs, id: []const u8) ?Subagent {
        for (0..self.count) |i| {
            if (std.mem.eql(u8, self.session_id(@intCast(i)), id)) {
                return @fromBackingInt(@intCast(i));
            }
        }
        return null;
    }

    /// Schedule a finished subagent for automatic cleanup (wclean_add, app_subagents.odin:776).
    pub fn schedule_cleanup(self: *Tabs, index: u32, at: u64, from_plan: bool) void {
        std.debug.assert(index < self.count);
        if (self.cleanup_at[index] != null) {
            self.cleanup_plan[index] = self.cleanup_plan[index] or from_plan;
            return;
        }
        self.cleanup_at[index] = at;
        self.cleanup_plan[index] = from_plan;
    }

    /// A subagent with every slot taken: a live one counts once in `counts.more`. Its end keeps
    /// it there, as an ended subagent with no row, or moves it to `counts.need_you` when its
    /// cleanup waits for a person.
    fn count_past_slots(self: *Tabs, data: wire.SubagentInfo, state: State) Error!void {
        const kept = self.past_ids_list.items;
        const found: ?usize = for (kept, 0..) |*past, index| {
            if (std.mem.eql(u8, past.get(), data.session)) break index;
        } else null;
        switch (state) {
            .queued, .running, .sleeping => {
                if (found != null) return;
                if (self.past_kept == SUBAGENTS_MAX) return error.TooManySubagents;
                try self.past_ids_list.append(self.gpa, try RunId.from(data.session));
                self.past_kept = @intCast(self.past_ids_list.items.len);
                self.counts.more += 1;
            },
            .done, .failed, .cancelled, .died => {
                // An ended subagent that was never counted is not listed.
                const index = found orelse return;
                _ = self.past_ids_list.swapRemove(index);
                self.past_kept = @intCast(self.past_ids_list.items.len);
                if (!counts_as_need_you(data)) return;
                self.counts.more -|= 1;
                self.counts.need_you += 1;
                if (self.need_you_kept < SUBAGENTS_MAX) {
                    try self.need_you_list.append(self.gpa, try .from_wire(data));
                    self.need_you_kept += 1;
                    self.sync_views();
                }
            },
        }
    }
    /// Picks the oldest ended slot with no open tab, no pending cleanup, and no live dependent.
    /// Prefers already-dismissed ended slots so reusing them does not inflate `counts.more`.
    fn evict_ended_slot(self: *const Tabs, dismissed: ?*const Dismissals) Eviction {
        var first_listed: ?u32 = null;
        for (0..self.count) |idx| {
            const i: u32 = @intCast(idx);
            if (self.states[i].is_live()) continue;
            if (self.cleanup_at[i] != null) continue;
            if (self.find_tab(@fromBackingInt(@as(u16, @intCast(i)))) != null) continue;
            if (self.dependent_wait_at(dismissed, i) != .none) continue;
            if (dismissed) |d| {
                if (d.hidden(self.session_id(i))) return .{ .dismissed = i };
            }
            if (first_listed == null) first_listed = i;
        }
        if (first_listed) |i| return .{ .listed = i };
        return .none;
    }

    fn drop_past_id(self: *Tabs, id: []const u8) bool {
        for (self.past_ids_list.items, 0..) |*past, index| {
            if (!std.mem.eql(u8, past.get(), id)) continue;
            _ = self.past_ids_list.swapRemove(index);
            self.past_kept = @intCast(self.past_ids_list.items.len);
            return true;
        }
        return false;
    }

    pub fn update(self: *Tabs, data: wire.SubagentInfo) Error!void {
        return self.update_with_dismissals(data, null);
    }

    pub fn update_with_dismissals(
        self: *Tabs,
        data: wire.SubagentInfo,
        dismissed: ?*const Dismissals,
    ) Error!void {
        const next = std.meta.stringToEnum(State, data.state) orelse return error.InvalidSubagent;
        if (data.session.len == 0 or data.session.len > ID_MAX) return error.InvalidSubagent;
        const subagent = self.find(data.session) orelse add: {
            const i: u16 = if (self.count < SUBAGENTS_MAX) slot: {
                const next_slot = self.count;
                try self.slots.append(self.gpa, .{});
                errdefer _ = self.slots.pop();
                try self.open_tabs.append(self.gpa, .{});
                self.count += 1;
                self.sync_views();
                break :slot next_slot;
            } else if (next.is_live()) slot: {
                switch (self.evict_ended_slot(dismissed)) {
                    .none => return self.count_past_slots(data, next),
                    .dismissed => |evicted| {
                        // A dismissed ended subagent was already hidden from the sidebar, so
                        // freeing its slot must not add a phantom `+N more` count.
                        if (self.drop_past_id(data.session)) self.counts.more -|= 1;
                        break :slot @intCast(evicted);
                    },
                    .listed => |evicted| {
                        // The evicted ended subagent now has no row; count it in `+N more` unless
                        // the incoming subagent was already counted there.
                        if (!self.drop_past_id(data.session)) self.counts.more += 1;
                        break :slot @intCast(evicted);
                    },
                }
            } else {
                if (dismissed) |d| if (d.hidden(data.session)) return;
                return self.count_past_slots(data, next);
            };
            @memcpy(self.ids[i][0..data.session.len], data.session);
            self.lengths[i] = @intCast(data.session.len);
            self.view_keys[i] = std.hash.Wyhash.hash(0, data.session);
            self.identities[i] = .{};
            self.meta[i] = .{};
            self.cleanup_at[i] = null;
            self.cleanup_plan[i] = false;
            self.plans[i] = 0;
            self.plan_steps[i] = 0;
            self.own_plans[i] = 0;
            self.plan_picks[i] = 0;
            self.plan_popups[i] = false;
            self.states[i] = next;
            break :add @as(Subagent, @fromBackingInt(i));
        };
        const i = @backingInt(subagent);
        self.cached[i] = false;
        if (self.states[i] != next) {
            self.cleanup_at[i] = null;
            self.cleanup_plan[i] = false;
        }
        self.states[i] = next;
        const prev_task = self.meta[i].task;
        const incoming_meta = Meta.from_wire(data);
        self.meta[i] = incoming_meta;
        if (self.meta[i].task.len == 0 and prev_task.len > 0) {
            self.meta[i].task = prev_task;
        }
        if (self.meta[i].ctx_window <= 0 and self.meta[i].model.len > 0) {
            self.meta[i].ctx_window =
                subagent_activity.model_window(&.{}, self.meta[i].model.get());
        }
        if (data.name.len > 0 and !std.mem.eql(u8, data.name, data.session)) {
            const cur_len = self.identities[i].name_len orelse 0;
            const cur_name = self.identities[i].name[0..cur_len];
            const replaceable = cur_len == 0 or
                std.mem.eql(u8, cur_name, data.session) or
                (self.meta[i].role == .workflow and
                    (std.ascii.eqlIgnoreCase(cur_name, "workflow") or
                        (self.meta[i].workflow_name.len > 0 and
                            std.ascii.eqlIgnoreCase(
                                cur_name,
                                self.meta[i].workflow_name.get(),
                            ))));
            if (replaceable) self.set_name(subagent, data.name);
        }
        const plan = data.plan orelse 0;
        const step = data.step orelse 0;
        self.plans[i] = plan;
        self.plan_steps[i] = step;
        const label = if (plan > 0 and step > 0)
            std.mem.print(&self.plan_labels[i], "P{d} step {d}", .{ plan, step }) catch unreachable
        else
            "";
        self.plan_lengths[i] = @intCast(label.len);
    }

    /// Rebuild by session id, not snapshot order. An absent subagent loses its tab.
    /// `dismissed` is the owner's dismissals: a dismissed ended subagent gets no slot.
    pub fn load(self: *Tabs, list: []const wire.SubagentInfo, dismissed: *const Dismissals) bool {
        const Saved = struct {
            id: RunId,
            state: State,
            identity: Identity,
            own_plan: i64,
            plan_pick: i64,
            plan_popup: bool,
            cleanup_at: ?u64,
            cleanup_plan: bool,
        };
        const OpenSaved = struct { id: RunId, kind: Kind, active: bool };

        const saved_need_you = self.gpa.dupe(NeedYou, self.need_you[0..self.need_you_kept]) catch
            return true;
        defer self.gpa.free(saved_need_you);

        const saved = self.gpa.alloc(Saved, self.count) catch return true;
        defer self.gpa.free(saved);
        for (0..self.count) |i| {
            saved[i] = .{
                .id = RunId.from(self.session_id(@intCast(i))) catch unreachable,
                .state = self.states[i],
                .identity = self.identities[i],
                .own_plan = self.own_plans[i],
                .plan_pick = self.plan_picks[i],
                .plan_popup = self.plan_popups[i],
                .cleanup_at = self.cleanup_at[i],
                .cleanup_plan = self.cleanup_plan[i],
            };
        }

        const open_saved = self.gpa.alloc(OpenSaved, self.open_count) catch return true;
        defer self.gpa.free(open_saved);
        for (0..self.open_count) |i| {
            open_saved[i] = .{
                .id = RunId.from(self.session_id(self.index_at(@intCast(i)))) catch unreachable,
                .kind = self.kinds[i],
                .active = self.active == @as(u32, @intCast(i)),
            };
        }

        const held_flags = self.gpa.alloc(bool, list.len) catch return true;
        defer self.gpa.free(held_flags);
        mark_wire_held(list, dismissed, held_flags);

        self.slots.clearRetainingCapacity();
        self.open_tabs.clearRetainingCapacity();
        self.need_you_list.clearRetainingCapacity();
        self.past_ids_list.clearRetainingCapacity();
        self.count = 0;
        self.open_count = 0;
        self.active = null;
        self.need_you_kept = 0;
        self.past_kept = 0;
        self.sync_views();

        // The live subagents, then the newest ended ones, take the slots; the others and the
        // ones whose cleanup waits for a person count in `counts`.
        const cut = cut_of_held(list, SUBAGENTS_MAX, held_flags, dismissed);
        self.counts = .{ .more = cut.more() };
        var live_skipped: u32 = 0;
        var held_skipped: u32 = 0;
        var ended_skipped: u32 = 0;
        var partial = cut.more() != 0;
        for (list, 0..) |entry, entry_idx| {
            const place = place_of_held(entry, held_flags[entry_idx], dismissed);
            if (place == .need_you) {
                self.counts.need_you += 1;
                if (self.need_you_kept < SUBAGENTS_MAX) {
                    var item = NeedYou.from_wire(entry) catch {
                        partial = true;
                        continue;
                    };
                    for (saved_need_you) |*old| {
                        if (!std.mem.eql(u8, old.id.get(), entry.session)) continue;
                        if (item.display.len == 0 and old.display.len > 0) {
                            item.display = old.display;
                        }
                        if (item.name.len == 0 and old.name.len > 0) item.name = old.name;
                        break;
                    }
                    self.need_you_list.append(self.gpa, item) catch {
                        partial = true;
                        continue;
                    };
                    self.need_you_kept += 1;
                    self.sync_views();
                }
                continue;
            }
            if (place == .dismissed) continue;
            if (place == .held and held_skipped < cut.held) {
                held_skipped += 1;
                continue;
            }
            if (place == .ended and ended_skipped < cut.ended) {
                ended_skipped += 1;
                continue;
            }
            // Only a live subagent past the slots is kept: its end changes the counts.
            if (place == .live and live_skipped < cut.live) {
                live_skipped += 1;
                if (self.past_kept < SUBAGENTS_MAX) {
                    if (RunId.from(entry.session)) |id| {
                        self.past_ids_list.append(self.gpa, id) catch {
                            partial = true;
                            continue;
                        };
                        self.past_kept = @intCast(self.past_ids_list.items.len);
                    } else |_| {}
                }
                continue;
            }
            self.update_with_dismissals(entry, dismissed) catch {
                partial = true;
                continue;
            };
            const subagent = self.find(entry.session) orelse continue;
            const i = @backingInt(subagent);
            for (saved) |old| {
                if (!std.mem.eql(u8, old.id.get(), entry.session)) continue;
                self.identities[i] = old.identity;
                if (entry.name.len > 0 and !std.mem.eql(u8, entry.name, entry.session)) {
                    const cur_len = self.identities[i].name_len orelse 0;
                    const cur_name = self.identities[i].name[0..cur_len];
                    const replaceable = cur_len == 0 or
                        std.mem.eql(u8, cur_name, entry.session) or
                        (self.meta[i].role == .workflow and
                            (std.ascii.eqlIgnoreCase(cur_name, "workflow") or
                                (self.meta[i].workflow_name.len > 0 and
                                    std.ascii.eqlIgnoreCase(
                                        cur_name,
                                        self.meta[i].workflow_name.get(),
                                    ))));
                    if (replaceable) self.set_name(subagent, entry.name);
                }
                self.own_plans[i] = old.own_plan;
                self.plan_picks[i] = old.plan_pick;
                self.plan_popups[i] = old.plan_popup;
                if (self.states[i] == old.state) {
                    self.cleanup_at[i] = old.cleanup_at;
                    self.cleanup_plan[i] = old.cleanup_plan;
                }
                break;
            }
        }
        for (open_saved) |old_tab| {
            const subagent = self.find(old_tab.id.get()) orelse continue;
            self.opened[self.open_count] = subagent;
            self.kinds[self.open_count] = old_tab.kind;
            if (old_tab.active) self.active = self.open_count;
            self.open_count += 1;
        }
        self.loading = false;
        return partial;
    }

    pub fn restore(self: *Tabs, id: []const u8, pinned: bool) void {
        const subagent = self.find(id) orelse return;
        for (self.opened[0..self.open_count]) |opened| if (opened == subagent) return;
        if (pinned) return self.add_tab(subagent, .pinned);
        if (self.states[@backingInt(subagent)] == .running) {
            return self.add_tab(subagent, .automatic);
        }
        // The saved order records only the pin bit. Only its last unpinned tab is a preview.
        if (self.preview_tab()) |tab| self.kinds[tab] = .automatic;
        self.add_tab(subagent, .preview);
    }

    /// Leaving an unpinned tab closes it (user decision 2026-12-02): only a pinned tab
    /// stays without the user on it. Returns `next` with the closed tab taken out.
    pub fn leave(self: *Tabs, next: ?u32) ?u32 {
        const left = self.active orelse return next;
        if (next) |tab| if (tab == left) return next;
        if (self.kinds[left] == .pinned) return next;
        self.close(left);
        const tab = next orelse return null;
        return if (tab > left) tab - 1 else tab;
    }

    fn preview_tab(self: *const Tabs) ?u32 {
        if (self.open_count == 0) return null;
        const last = self.open_count - 1;
        return if (self.kinds[last] == .preview) last else null;
    }

    fn add_tab(self: *Tabs, subagent: Subagent, kind: Kind) void {
        std.debug.assert(self.open_count < self.count);
        const last = self.open_count;
        const preview = self.preview_tab();
        self.opened[last] = subagent;
        self.kinds[last] = kind;
        self.open_count += 1;
        // A background tab does not replace the preview or take its selection.
        if (preview) |tab| self.move(last, tab);
    }

    pub fn is_pinned(self: *const Tabs, tab: u32) bool {
        return tab < self.open_count and self.kinds[tab] == .pinned;
    }

    pub fn find_tab(self: *const Tabs, subagent: Subagent) ?u32 {
        for (0..self.open_count) |i| {
            if (self.opened[i] == subagent) return @intCast(i);
        }
        return null;
    }

    pub fn open(self: *Tabs, index: u32) void {
        if (index >= self.count) return;
        const subagent: Subagent = @fromBackingInt(@intCast(index));
        for (0..self.open_count) |i| {
            if (self.opened[i] == subagent) {
                self.active = self.leave(@intCast(i));
                return;
            }
        }
        _ = self.leave(null);
        const preview = self.preview_tab();
        const tab = preview orelse self.open_count;
        if (preview == null) self.open_count += 1;
        self.opened[tab] = subagent;
        self.kinds[tab] = .preview;
        self.active = tab;
    }

    pub fn toggle_pin(self: *Tabs, tab: u32) void {
        if (tab >= self.open_count) return;
        if (self.kinds[tab] != .pinned) {
            self.kinds[tab] = .pinned;
            return;
        }
        if (self.preview_tab()) |preview| self.close(preview);
        self.kinds[tab] = .preview;
        self.move(tab, self.open_count - 1);
    }

    /// Convert an insertion slot into a final index. A tab cannot cross the pin boundary.
    pub fn destination(self: *const Tabs, from: u32, slot: u32) u32 {
        std.debug.assert(from < self.open_count);
        std.debug.assert(slot <= self.open_count);
        // Permanent tabs can move within their group. The preview stays last.
        const preview = self.preview_tab();
        if (preview == from) return from;
        const last = self.open_count - 1 - @intFromBool(preview != null);
        return @min(slot -| @intFromBool(from < slot), last);
    }

    pub fn move(self: *Tabs, from: u32, to: u32) void {
        if (from == to) return;
        std.debug.assert(to < self.open_count);
        // Pin changes can move the sole preview to the end of the strip.
        const subagent = self.opened[from];
        const kind = self.kinds[from];
        if (from < to) {
            @memmove(self.opened[from..to], self.opened[from + 1 .. to + 1]);
            @memmove(self.kinds[from..to], self.kinds[from + 1 .. to + 1]);
        } else {
            @memmove(self.opened[to + 1 .. from + 1], self.opened[to..from]);
            @memmove(self.kinds[to + 1 .. from + 1], self.kinds[to..from]);
        }
        self.opened[to] = subagent;
        self.kinds[to] = kind;
        if (self.active) |active| {
            if (active == from) self.active = to else if (active > from and active <= to)
                self.active = active - 1
            else if (active >= to and active < from) self.active = active + 1;
        }
    }

    pub fn close(self: *Tabs, tab: u32) void {
        if (tab >= self.open_count) return;
        self.open_count -= 1;
        const end = self.open_count;
        @memmove(self.opened[tab..end], self.opened[tab + 1 .. end + 1]);
        @memmove(self.kinds[tab..end], self.kinds[tab + 1 .. end + 1]);
        if (self.active) |active| {
            if (active == tab) self.active = null;
            if (active > tab) self.active = active - 1;
        }
    }
};

// ---- Subagent View Cache (wcache_put, wcache_take, src/gui/app_subagents.odin:482-629) ----

/// Maximum cached subagent views retained for fast tab switching.
pub const WCACHE_MAX: usize = 4;
/// Maximum total payload budget across inactive cached subagent views (32 MiB).
pub const WCACHE_BYTES: usize = 32 * 1024 * 1024;

/// Validation stamp identifying an unchanged subagent transcript snapshot.
pub const ViewStamp = struct {
    revision: u64 = 0,
    row_count: usize = 0,
    settled: bool = false,

    pub fn eql(a: ViewStamp, b: ViewStamp) bool {
        return a.revision == b.revision and a.row_count == b.row_count and a.settled == b.settled;
    }
};

/// Expanded tool/thinking block set for a timeline view (expanded, src/gui/app_subagents.odin:449).
pub const ExpandedSet = std.hash_map.Auto(u32, bool);

/// Return the expanded block map for the active view (subagent view vs main session).
pub fn active_expanded(
    viewing_subagent: bool,
    main_expanded: *ExpandedSet,
    subagent_expanded: *ExpandedSet,
) *ExpandedSet {
    return if (viewing_subagent) subagent_expanded else main_expanded;
}

/// Cached inactive subagent view state kept across tab switches.
pub const CachedView = struct {
    kind: subagent_activity.SubagentKind = .ymir,
    id: RunId,
    stamp: ViewStamp = .{},
    weight: usize = 0,
    timeline: client.timeline.Timeline,
    expanded: ExpandedSet = .empty,

    pub fn deinit(self: *CachedView, gpa: std.mem.Allocator) void {
        self.timeline.deinit();
        self.expanded.deinit(gpa);
    }
};

/// Bounded LRU-FIFO cache of up to `WCACHE_MAX` subagent views within `WCACHE_BYTES`.
pub const SubagentViewCache = struct {
    entries: std.ArrayList(CachedView) = .empty,

    pub fn deinit(self: *SubagentViewCache, gpa: std.mem.Allocator) void {
        self.clear(gpa);
        self.entries.deinit(gpa);
    }

    pub fn clear(self: *SubagentViewCache, gpa: std.mem.Allocator) void {
        for (self.entries.items) |*entry| entry.deinit(gpa);
        self.entries.clearRetainingCapacity();
    }

    pub fn total_weight(self: *const SubagentViewCache) usize {
        var total: usize = 0;
        for (self.entries.items) |entry| total += entry.weight;
        return total;
    }

    /// Retain `timeline` and `expanded` for `(kind, id)` if within budget, taking ownership.
    /// Rejects oversized views (`weight > WCACHE_BYTES`) and frees them instead
    /// (wcache_put, src/gui/app_subagents.odin:550-585).
    pub fn put(
        self: *SubagentViewCache,
        gpa: std.mem.Allocator,
        kind: subagent_activity.SubagentKind,
        id_str: []const u8,
        stamp: ViewStamp,
        weight: usize,
        timeline: *client.timeline.Timeline,
        expanded: *ExpandedSet,
    ) void {
        const id = RunId.from(id_str) catch {
            timeline.clear();
            expanded.clearRetainingCapacity();
            return;
        };
        if (weight > WCACHE_BYTES) {
            timeline.clear();
            expanded.clearRetainingCapacity();
            return;
        }
        // Replace any older entry for the same subagent first.
        for (self.entries.items, 0..) |*entry, k| {
            if (entry.kind == kind and std.mem.eql(u8, entry.id.get(), id.get())) {
                entry.deinit(gpa);
                _ = self.entries.orderedRemove(k);
                break;
            }
        }
        var used = self.total_weight();
        while (self.entries.items.len > 0 and
            (self.entries.items.len >= WCACHE_MAX or used + weight > WCACHE_BYTES))
        {
            used -= self.entries.items[0].weight;
            self.entries.items[0].deinit(gpa);
            _ = self.entries.orderedRemove(0);
        }
        self.entries.append(gpa, .{
            .kind = kind,
            .id = id,
            .stamp = stamp,
            .weight = weight,
            .timeline = timeline.*,
            .expanded = expanded.*,
        }) catch {
            timeline.clear();
            expanded.clearRetainingCapacity();
            return;
        };
        timeline.* = .init(gpa);
        expanded.* = .empty;
    }

    /// Restore a cached view if its stamp matches `expected_stamp` (or if `expected_stamp == null`).
    /// A mismatched entry is evicted instead of serving stale bytes
    /// (wcache_take, src/gui/app_subagents.odin:603-629).
    pub fn take(
        self: *SubagentViewCache,
        gpa: std.mem.Allocator,
        kind: subagent_activity.SubagentKind,
        id_str: []const u8,
        expected_stamp: ?ViewStamp,
        timeline: *client.timeline.Timeline,
        expanded: *ExpandedSet,
    ) ?ViewStamp {
        for (self.entries.items, 0..) |*entry, k| {
            if (entry.kind != kind or !std.mem.eql(u8, entry.id.get(), id_str)) continue;
            if (expected_stamp) |want| {
                if (!entry.stamp.eql(want)) {
                    entry.deinit(gpa);
                    _ = self.entries.orderedRemove(k);
                    return null;
                }
            }
            const restored = self.entries.orderedRemove(k);
            timeline.deinit();
            expanded.deinit(gpa);
            timeline.* = restored.timeline;
            expanded.* = restored.expanded;
            return restored.stamp;
        }
        return null;
    }
};

// ---- Panel keep per view (open_subagent / close_subagent, app_subagents.odin:465, 837) ----

pub const PanelChoice = struct {
    right_open: bool = false,
    diff_tab: u8 = 0,
};

pub const PanelKeep = struct {
    const Entry = struct {
        key: RunId,
        choice: PanelChoice,
    };
    entries: std.ArrayList(Entry) = .empty,

    pub fn deinit(self: *PanelKeep, gpa: std.mem.Allocator) void {
        self.entries.deinit(gpa);
    }

    pub fn save(self: *PanelKeep, gpa: std.mem.Allocator, id_str: []const u8, choice: PanelChoice) void {
        const key = RunId.from(id_str) catch return;
        for (self.entries.items) |*e| {
            if (std.mem.eql(u8, e.key.get(), key.get())) {
                e.choice = choice;
                return;
            }
        }
        self.entries.append(gpa, .{ .key = key, .choice = choice }) catch {};
    }

    pub fn load(self: *const PanelKeep, id_str: []const u8) ?PanelChoice {
        for (self.entries.items) |e| {
            if (std.mem.eql(u8, e.key.get(), id_str)) return e.choice;
        }
        return null;
    }
};

// ---- Session / Delegate / Poll helpers (src/gui/app_subagents.odin:35-268) ----

/// Poll cadence for refreshing open sessions' subagent rosters (SUBS_MS, app_subagents.odin:59).
pub const SUBS_MS: u64 = 2000;

/// Generation-guarded polling cadence tracker (subs_invalidate, subs_scan, subagent_poll_apply).
pub const PollCadence = struct {
    generation: u64 = 0,
    next_ms: u64 = 0,
    pending: bool = false,

    pub fn invalidate(self: *PollCadence) void {
        self.generation +%= 1;
        self.next_ms = 0;
    }

    /// True when a new roster poll should be issued at `now_ms`.
    pub fn start_scan(self: *PollCadence, now_ms: u64) ?u64 {
        if (self.pending or now_ms < self.next_ms) return null;
        self.next_ms = now_ms +| SUBS_MS;
        self.pending = true;
        return self.generation;
    }

    /// Complete a poll; returns false when the snapshot is from a stale generation.
    pub fn finish_scan(self: *PollCadence, poll_generation: u64) bool {
        self.pending = false;
        if (poll_generation != self.generation) {
            self.next_ms = 0;
            return false;
        }
        return true;
    }
};

/// Open session descriptor for `run_owner` (src/gui/app_subagents.odin:35-46).
pub const OpenSessionRef = struct {
    id: []const u8,
    is_btw: bool = false,
    parent_id: []const u8 = "",
};

/// Assign a subagent run's parent string to its open root session index.
/// Strips the `"sup:"` prefix and resolves `/btw` side sessions to their parent root session
/// (run_owner, src/gui/app_subagents.odin:35-46).
pub fn run_owner(
    open_sessions: []const OpenSessionRef,
    parent: []const u8,
    side_parent_id: []const u8,
) ?usize {
    const file = if (std.mem.startsWith(u8, parent, "sup:")) parent["sup:".len..] else parent;
    if (file.len == 0) return null;
    for (open_sessions, 0..) |sess, i| {
        if (!std.mem.eql(u8, file, sess.id)) continue;
        if (sess.is_btw and sess.parent_id.len > 0) {
            for (open_sessions, 0..) |root, ri| {
                if (!root.is_btw and std.mem.eql(u8, root.id, sess.parent_id)) return ri;
            }
        }
        return i;
    }
    // Closed /btw side session whose parent root session is still open.
    if (side_parent_id.len > 0) {
        for (open_sessions, 0..) |sess, i| {
            if (!sess.is_btw and std.mem.eql(u8, sess.id, side_parent_id)) return i;
        }
    }
    return null;
}

/// Mutable delegate row updated from a matching registry run
/// (delegates_follow_runs, src/gui/app_subagents.odin:191-265).
pub const DelegateRow = struct {
    id: RunId,
    state: State = .running,
    display_title: InlineText(DISPLAY_BYTES_MAX) = .{},
    name: InlineText(TITLE_BYTES_MAX) = .{},
    meta: Meta = .{},
};

/// Synchronize delegate rows with authoritative registry run facts in `runs`.
/// Returns true when any delegate row changed.
pub fn delegates_follow_runs(delegates: []DelegateRow, runs: *const Tabs) bool {
    var changed = false;
    for (delegates) |*d| {
        const w = runs.find(d.id.get()) orelse continue;
        const r_idx = @backingInt(w);
        const r_ident = &runs.identities[r_idx];
        const r_meta = &runs.meta[r_idx];
        const r_state = runs.states[r_idx];

        const r_display = r_ident.display[0..r_ident.display_len];
        if (!std.mem.eql(u8, d.display_title.get(), r_display)) {
            d.display_title.set(r_display);
            changed = true;
        }
        if (r_ident.name_len) |nlen| {
            const r_name = r_ident.name[0..nlen];
            if (!std.mem.eql(u8, d.name.get(), r_name)) {
                d.name.set(r_name);
                changed = true;
            }
        }
        if (d.meta.role != r_meta.role or d.meta.specialty != r_meta.specialty) {
            d.meta.role = r_meta.role;
            d.meta.specialty = r_meta.specialty;
            changed = true;
        }
        if (!std.mem.eql(u8, d.meta.agent.get(), r_meta.agent.get())) {
            d.meta.agent = r_meta.agent;
            changed = true;
        }
        if (d.state != r_state or d.meta.cleanup != r_meta.cleanup or d.meta.needs_you != r_meta.needs_you or
            (r_meta.cleanup != .none and !std.mem.eql(u8, d.meta.result.get(), r_meta.result.get())))
        {
            d.state = r_state;
            d.meta.cleanup = r_meta.cleanup;
            d.meta.needs_you = r_meta.needs_you;
            if (r_meta.result.len > 0) d.meta.result = r_meta.result;
            changed = true;
        }
        if (d.meta.diff_add != r_meta.diff_add or d.meta.diff_del != r_meta.diff_del or
            d.meta.diff_ready != r_meta.diff_ready or d.meta.diff_pending != r_meta.diff_pending)
        {
            d.meta.diff_add = r_meta.diff_add;
            d.meta.diff_del = r_meta.diff_del;
            d.meta.diff_ready = r_meta.diff_ready;
            d.meta.diff_pending = r_meta.diff_pending;
            changed = true;
        }
        if (!subagent_activity.subagent_stats_same(
            d.meta.snapshot(d.state),
            r_meta.snapshot(r_state),
        )) {
            d.meta.model = r_meta.model;
            d.meta.thinking = r_meta.thinking;
            d.meta.input = r_meta.input;
            d.meta.output = r_meta.output;
            d.meta.cost = r_meta.cost;
            d.meta.cost_kind = r_meta.cost_kind;
            d.meta.ctx_tokens = r_meta.ctx_tokens;
            d.meta.ctx_window = r_meta.ctx_window;
            changed = true;
        }
    }
    return changed;
}

const testing = std.testing;

// reference: src/gui/app_subagents.odin:35 (run_owner)
test "subagent_tabs: run_owner strips sup prefix and resolves btw parent" {
    const open = [_]OpenSessionRef{
        .{ .id = "ys_root" },
        .{ .id = "ys_btw", .is_btw = true, .parent_id = "ys_root" },
    };
    try testing.expectEqual(@as(?usize, 0), run_owner(&open, "sup:ys_root", ""));
    try testing.expectEqual(@as(?usize, 0), run_owner(&open, "ys_btw", ""));
    try testing.expectEqual(@as(?usize, 0), run_owner(&open, "ys_closed_btw", "ys_root"));
    try testing.expectEqual(@as(?usize, null), run_owner(&open, "ys_other", ""));
}

// reference: src/gui/app_subagents.odin:191 (delegates_follow_runs)
test "subagent_tabs: delegates_follow_runs syncs metadata, status, diff and stats" {
    var tabs: Tabs = .init(testing.allocator);
    defer tabs.deinit();
    try tabs.update(.{
        .session = "yw_1",
        .state = "done",
        .role = "reviewer",
        .agent = "review-bot",
        .model = "anthropic/claude-sonnet-5-5",
        .diff_add = 12,
        .diff_del = 3,
        .diff_ready = true,
        .usage = .{ .input = 1000, .output = 250, .cost = 0.02 },
    });
    var delegates = [_]DelegateRow{.{ .id = try RunId.from("yw_1"), .state = .running }};
    try testing.expect(delegates_follow_runs(&delegates, &tabs));
    try testing.expectEqual(State.done, delegates[0].state);
    try testing.expectEqual(subagent_activity.SubagentRole.reviewer, delegates[0].meta.role);
    try testing.expectEqual(
        subagent_activity.SubagentSpecialty.review,
        delegates[0].meta.specialty,
    );
    try testing.expectEqual(@as(i32, 12), delegates[0].meta.diff_add);
    try testing.expectEqual(@as(i64, 1000), delegates[0].meta.input);
    // Second sync with unchanged data reports no change.
    try testing.expect(!delegates_follow_runs(&delegates, &tabs));
}

// reference: src/gui/app_subagents.odin:550 (wcache_put), :603 (wcache_take)
test "subagent_tabs: SubagentViewCache respects count and byte limits and validates stamps" {
    var cache: SubagentViewCache = .{};
    defer cache.deinit(testing.allocator);

    // Oversized entry is rejected cleanly.
    var big_tl = client.timeline.Timeline.init(testing.allocator);
    defer big_tl.deinit();
    var big_exp: ExpandedSet = .empty;
    defer big_exp.deinit(testing.allocator);
    cache.put(testing.allocator, .ymir, "yw_big", .{ .revision = 1 }, WCACHE_BYTES + 1, &big_tl, &big_exp);
    try testing.expectEqual(@as(usize, 0), cache.entries.items.len);

    // Put 5 entries -> oldest is evicted to cap at WCACHE_MAX (4).
    const ids = [_][]const u8{ "yw_1", "yw_2", "yw_3", "yw_4", "yw_5" };
    for (ids, 0..) |id, idx| {
        var tl = client.timeline.Timeline.init(testing.allocator);
        var exp: ExpandedSet = .empty;
        try exp.put(testing.allocator, @intCast(idx), true);
        cache.put(testing.allocator, .ymir, id, .{ .revision = idx + 1, .settled = true }, 1024, &tl, &exp);
        tl.deinit();
        exp.deinit(testing.allocator);
    }
    try testing.expectEqual(WCACHE_MAX, cache.entries.items.len);

    var out_tl = client.timeline.Timeline.init(testing.allocator);
    defer out_tl.deinit();
    var out_exp: ExpandedSet = .empty;
    defer out_exp.deinit(testing.allocator);

    // Evicted oldest returns null.
    try testing.expectEqual(@as(?ViewStamp, null), cache.take(testing.allocator, .ymir, "yw_1", null, &out_tl, &out_exp));
    // Mismatched stamp evicts and returns null.
    try testing.expectEqual(@as(?ViewStamp, null), cache.take(testing.allocator, .ymir, "yw_2", .{ .revision = 999 }, &out_tl, &out_exp));
    // Matching stamp restores timeline and expanded map.
    const got = cache.take(testing.allocator, .ymir, "yw_5", .{ .revision = 5, .settled = true }, &out_tl, &out_exp);
    try testing.expect(got != null);
    try testing.expectEqual(@as(?bool, true), out_exp.get(4));
}

// reference: src/gui/app_subagents.odin:63 (subs_scan), :125 (subagent_poll_apply)
test "subagent_tabs: PollCadence enforces SUBS_MS and rejects stale generations" {
    var cadence: PollCadence = .{};
    const gen1 = cadence.start_scan(1000).?;
    try testing.expectEqual(@as(?u64, null), cadence.start_scan(1500));
    cadence.invalidate();
    // Old poll finishes -> rejected and next_ms reset to 0 for immediate rescan.
    try testing.expect(!cadence.finish_scan(gen1));
    const gen2 = cadence.start_scan(1500).?;
    try testing.expect(gen2 != gen1);
    try testing.expect(cadence.finish_scan(gen2));
    try testing.expectEqual(@as(?u64, null), cadence.start_scan(2000));
    try testing.expect(cadence.start_scan(1500 + SUBS_MS) != null);
}

// reference: src/gui/app_subagents.odin:696 (dismissals_follow_runs)
test "subagent_tabs: dismissals clear held state when failed run records ended_ms" {
    var tabs: Tabs = .init(testing.allocator);
    defer tabs.deinit();
    try tabs.update(.{ .session = "yw_fail", .state = "running" });
    var dismissals: Dismissals = .{};
    defer dismissals.deinit(testing.allocator);
    try dismissals.reserve(testing.allocator, 1);
    dismissals.hide("yw_fail", .running);
    try testing.expect(dismissals.hidden("yw_fail"));

    // Ambiguous failure without ended_ms keeps held dismissal.
    try tabs.update(.{ .session = "yw_fail", .state = "failed", .ended_ms = 0 });
    dismissals.load(&tabs, &.{}, true);
    try testing.expect(dismissals.hidden("yw_fail"));

    // Recorded ended_ms transitions held -> ended so a later resume reopens it.
    try tabs.update(.{ .session = "yw_fail", .state = "failed", .ended_ms = 123456 });
    dismissals.load(&tabs, &.{}, true);
    try testing.expect(dismissals.hidden("yw_fail"));
    try tabs.update(.{ .session = "yw_fail", .state = "running" });
    dismissals.update(&tabs, tabs.find("yw_fail").?);
    try testing.expect(!dismissals.hidden("yw_fail"));
}

// reference: ymir_subagents.odin:165 (a run whose cleanup waits for a person shows its why
// as its result); the host sends that why as held_by "user" (server/src/subagent/info.zig:49).
test "subagent_tabs: a subagent held by the user keeps its cleanup why as its result" {
    const why = "- /nowhere/yr-1 (branch b1) has uncommitted changes\n- and a second line of why";
    const held = Meta.from_wire(.{
        .session = "yr_1",
        .state = "done",
        .needs_you = true,
        .held_by = "user",
        .held_reason = why,
    });
    try testing.expectEqualStrings(why, held.result.get());
    const done = Meta.from_wire(.{
        .session = "yr_2",
        .state = "done",
        .result = "All tests pass",
        .held_by = "user",
        .held_reason = why,
    });
    try testing.expectEqualStrings("All tests pass", done.result.get());

    const waiting = try NeedYou.from_wire(.{
        .session = "yr_1",
        .state = "done",
        .needs_you = true,
        .held_by = "user",
        .held_reason = why,
    });
    try testing.expectEqualStrings(why, waiting.result.get());
    try testing.expectEqualStrings("Unnamed subagent", waiting.label());
}

test "subagent_tabs: the context ring is the last model call, not the run's token sums" {
    // 42 calls summed: 605k input and 6.6M cache reads; the last call held 62k.
    const sums = Meta.from_wire(.{
        .session = "yw_sum",
        .state = "running",
        .usage = .{ .input = 605_656, .output = 25_938, .cache_read = 6_602_240, .cache_write = 0, .cost = 0 },
    });
    try testing.expectEqual(@as(i64, 0), sums.ctx_tokens);
    try testing.expectEqual(@as(i64, 605_656), sums.input);
    const last = Meta.from_wire(.{ .session = "yw_last", .state = "running", .context_tokens = 63_144 });
    try testing.expectEqual(@as(i64, 63_144), last.ctx_tokens);
}

test "subagent_tabs: snapshot carries the wire agent for role metadata labels" {
    var buf: [subagent_activity.METADATA_BYTES_MAX]u8 = undefined;
    const subagent_meta = Meta.from_wire(.{
        .session = "yw_s",
        .state = "running",
        .agent = "subagent",
    });
    const subagent_snap = subagent_meta.snapshot(.running);
    try testing.expectEqualStrings("subagent", subagent_snap.agent);
    try testing.expectEqualStrings(
        "Subagent",
        subagent_activity.subagent_metadata_label(subagent_snap, &buf),
    );
    const sup_meta = Meta.from_wire(.{
        .session = "yw_t",
        .state = "running",
        .agent = "orchestrator",
    });
    const sup_snap = sup_meta.snapshot(.running);
    try testing.expectEqualStrings("orchestrator", sup_snap.agent);
    try testing.expectEqualStrings(
        "Orchestrator",
        subagent_activity.subagent_metadata_label(sup_snap, &buf),
    );
}

/// A roster in start order: `running` live subagents first, then ended ones. The shots of
/// 2026-12-05: long-running subagents that started before many short ones ended.
fn roster_live_first(rows: []wire.SubagentInfo, ids: [][16]u8, running: u32) !void {
    for (rows, ids, 0..) |*row, *bytes, i| {
        const live = i < running;
        const prefix = if (live) "run" else "done";
        row.* = .{
            .session = try std.mem.print(bytes, "{s}_{d}", .{ prefix, i }),
            .state = if (live) "running" else "done",
        };
    }
}

fn has_id(ids: []const RunId, id: []const u8) bool {
    for (ids) |*kept| {
        if (std.mem.eql(u8, kept.get(), id)) return true;
    }
    return false;
}

// no reference test: long sessions with >64 subagents load all non-dismissed runs cleanly.
test "subagent_tabs: >64 subagents load without artificial 64-run truncation" {
    var rows: [76]wire.SubagentInfo = undefined;
    var ids: [rows.len][16]u8 = undefined;
    try roster_live_first(&rows, &ids, 6);
    var tabs: Tabs = .init(testing.allocator);
    defer tabs.deinit();
    try testing.expect(!tabs.load(&rows, &.{}));
    try testing.expectEqual(@as(u16, 76), tabs.count);
    for (rows) |row| try testing.expect(tabs.find(row.session) != null);
    try testing.expectEqual(@as(u32, 0), tabs.counts.more);

    var background: Background = .init(testing.allocator);
    defer background.deinit();
    try background.append("owner", &rows, &.{});
    try testing.expectEqual(@as(u32, 76), background.range("owner").count);
    try testing.expectEqual(@as(u32, 0), background.counts_of("owner").more);
}

// no reference test: the reference cut the roster with no "+N more" row (user shots
//   2026-12-05: "+6 more" and no row while 6 subagents ran).
test "subagent_tabs: running subagents take the slots before ended ones past roster ceiling" {
    const rows = try testing.allocator.alloc(wire.SubagentInfo, SUBAGENTS_MAX + 12);
    defer testing.allocator.free(rows);
    const ids = try testing.allocator.alloc([16]u8, rows.len);
    defer testing.allocator.free(ids);
    try roster_live_first(rows, ids, 6);
    var tabs: Tabs = .init(testing.allocator);
    defer tabs.deinit();
    try testing.expect(tabs.load(rows, &.{}));
    try testing.expectEqual(SUBAGENTS_MAX, tabs.count);
    for (rows[0..6]) |row| try testing.expect(tabs.find(row.session) != null);
    // The newest ended subagents take the slots left; the 12 oldest have no row.
    for (rows[6..18]) |row| try testing.expect(tabs.find(row.session) == null);
    for (rows[18..]) |row| try testing.expect(tabs.find(row.session) != null);
    try testing.expectEqual(@as(u32, 12), tabs.counts.more);
}

// no reference test: the reference cut the roster with no "+N more" row (user shots
test "subagent_tabs: background running subagents take slots before ended past ceiling" {
    const rows = try testing.allocator.alloc(wire.SubagentInfo, SUBAGENTS_MAX + 12);
    defer testing.allocator.free(rows);
    const ids = try testing.allocator.alloc([16]u8, rows.len);
    defer testing.allocator.free(ids);
    try roster_live_first(rows, ids, 6);
    var background: Background = .init(testing.allocator);
    defer background.deinit();
    try background.append("owner", rows, &.{});
    const range = background.range("owner");
    try testing.expectEqual(SUBAGENTS_MAX, range.count);
    const kept = background.ids[range.start..][0..range.count];
    for (rows[0..6]) |row| try testing.expect(has_id(kept, row.session));
    for (rows[6..18]) |row| try testing.expect(!has_id(kept, row.session));
    for (rows[18..]) |row| try testing.expect(has_id(kept, row.session));
    try testing.expectEqual(@as(u32, 12), background.counts_of("owner").more);
}

// no reference test: user shots 2026-12-05 (a dismissed ended subagent took a running one's slot).
test "subagent_tabs: a background owner's dismissed ended subagent takes no slot or count" {
    const rows = try testing.allocator.alloc(wire.SubagentInfo, SUBAGENTS_MAX + 1);
    defer testing.allocator.free(rows);
    const ids = try testing.allocator.alloc([16]u8, rows.len);
    defer testing.allocator.free(ids);
    try roster_live_first(rows, ids, 6);
    var dismissed: Dismissals = .{};
    defer dismissed.deinit(testing.allocator);
    try dismissed.reserve(testing.allocator, 1);
    const last = rows[rows.len - 1].session;
    dismissed.hide(last, .done);
    var background: Background = .init(testing.allocator);
    defer background.deinit();
    try background.append("owner", rows, &dismissed);
    const range = background.range("owner");
    try testing.expectEqual(SUBAGENTS_MAX, range.count);
    const kept = background.ids[range.start..][0..range.count];
    for (rows[0 .. rows.len - 1]) |row| try testing.expect(has_id(kept, row.session));
    try testing.expect(!has_id(kept, last));
    try testing.expectEqual(@as(u32, 0), background.counts_of("owner").more);
    // The reply lists it: its dismissal stays for the next roster.
    dismissed.load_background(rows);
    try testing.expect(dismissed.hidden(last));
}

test "subagent_tabs: a live update evicts the oldest free ended slot when full" {
    const rows = try testing.allocator.alloc(wire.SubagentInfo, SUBAGENTS_MAX);
    defer testing.allocator.free(rows);
    const ids = try testing.allocator.alloc([16]u8, rows.len);
    defer testing.allocator.free(ids);
    try roster_live_first(rows, ids, 0);
    var tabs: Tabs = .init(testing.allocator);
    defer tabs.deinit();
    try testing.expect(!tabs.load(rows, &.{}));
    try testing.expectEqual(SUBAGENTS_MAX, tabs.count);
    try testing.expectEqual(@as(u32, 0), tabs.counts.more);

    try tabs.update(.{ .session = "run_new", .state = "running", .name = "New subagent" });
    try testing.expectEqual(SUBAGENTS_MAX, tabs.count);
    const added = tabs.find("run_new") orelse return error.TestExpectedEqual;
    try testing.expectEqual(0, @backingInt(added));
    try testing.expectEqual(@as(u32, 1), tabs.counts.more);
    try testing.expect(tabs.find(rows[0].session) == null);
    try testing.expect(tabs.find(rows[1].session) != null);

    // An ended subagent with pending cleanup stays; the next free ended slot is evicted.
    tabs.schedule_cleanup(1, 5000, false);
    try tabs.update(.{ .session = "run_second", .state = "queued" });
    try testing.expectEqual(@as(u32, 2), tabs.counts.more);
    try testing.expect(tabs.find("run_second") != null);
    try testing.expect(tabs.find(rows[1].session) != null);
    try testing.expect(tabs.find(rows[2].session) == null);
}

test "subagent_tabs: evicting a dismissed ended slot does not increment counts.more" {
    const rows = try testing.allocator.alloc(wire.SubagentInfo, SUBAGENTS_MAX);
    defer testing.allocator.free(rows);
    const ids = try testing.allocator.alloc([16]u8, rows.len);
    defer testing.allocator.free(ids);
    try roster_live_first(rows, ids, 0);
    var tabs: Tabs = .init(testing.allocator);
    defer tabs.deinit();
    try testing.expect(!tabs.load(rows, &.{}));
    var dismissed: Dismissals = .{};
    defer dismissed.deinit(testing.allocator);
    try dismissed.reserve(testing.allocator, 2);
    // Dismiss two non-first ended slots to verify dismissed slots are preferred over listed ones.
    dismissed.hide(rows[5].session, .done);
    dismissed.hide(rows[9].session, .done);

    try tabs.update_with_dismissals(.{ .session = "live_a", .state = "running" }, &dismissed);
    try testing.expectEqual(@as(u32, 0), tabs.counts.more);
    try testing.expect(tabs.find("live_a") != null);
    try testing.expect(tabs.find(rows[5].session) == null);
    try testing.expect(tabs.find(rows[0].session) != null);

    try tabs.update_with_dismissals(.{ .session = "live_b", .state = "running" }, &dismissed);
    try testing.expectEqual(@as(u32, 0), tabs.counts.more);
    try testing.expect(tabs.find("live_b") != null);
    try testing.expect(tabs.find(rows[9].session) == null);

    // Next live update has no dismissed slot left, so it evicts listed rows[0] and counts 1 more.
    try tabs.update_with_dismissals(.{ .session = "live_c", .state = "running" }, &dismissed);
    try testing.expectEqual(@as(u32, 1), tabs.counts.more);
    try testing.expect(tabs.find(rows[0].session) == null);

    // Same invariant holds for Background.upsert.
    var bg: Background = .init(testing.allocator);
    defer bg.deinit();
    try bg.append("owner", rows, &.{});
    try bg.upsert("owner", .{ .session = "bg_live", .state = "running" }, &dismissed);
    try testing.expectEqual(@as(u32, 0), bg.counts_of("owner").more);
    try testing.expectEqual(State.running, bg.find_state("owner", "bg_live").?);
}

test "subagent_tabs: a live update falls back to +N more when every ended slot is open" {
    const rows = try testing.allocator.alloc(wire.SubagentInfo, SUBAGENTS_MAX);
    defer testing.allocator.free(rows);
    const ids = try testing.allocator.alloc([16]u8, rows.len);
    defer testing.allocator.free(ids);
    try roster_live_first(rows, ids, 0);
    var tabs: Tabs = .init(testing.allocator);
    defer tabs.deinit();
    try testing.expect(!tabs.load(rows, &.{}));
    for (rows) |row| tabs.restore(row.session, true);
    try testing.expectEqual(SUBAGENTS_MAX, tabs.open_count);

    try tabs.update(.{ .session = "run_new", .state = "running" });
    try testing.expect(tabs.find("run_new") == null);
    try testing.expectEqual(@as(u32, 1), tabs.counts.more);
    try testing.expect(tabs.find(rows[0].session) != null);
}

test "subagent_tabs: a removed background owner leaves the other owners their rows" {
    const first = [_]wire.SubagentInfo{
        .{ .session = "w_1", .state = "running" },
        .{ .session = "w_2", .state = "done", .needs_you = true },
    };
    const second = [_]wire.SubagentInfo{
        .{ .session = "w_3", .state = "running" },
        .{ .session = "w_4", .state = "failed", .needs_you = true },
    };
    var background: Background = .init(testing.allocator);
    defer background.deinit();
    try background.append("first", &first, &.{});
    try background.append("second", &second, &.{});
    background.remove("first");
    try testing.expectEqual(1, background.owner_count);
    const range = background.range("second");
    try testing.expectEqual(0, range.start);
    try testing.expectEqual(1, range.count);
    try testing.expectEqual(1, background.count);
    try testing.expectEqualStrings("w_3", background.ids[range.start].get());
    const need_you = background.need_you_of("second");
    try testing.expectEqual(1, need_you.len);
    try testing.expectEqualStrings("w_4", need_you[0].id.get());
    try testing.expectEqual(1, background.counts_of("second").need_you);
    // An owner that is not listed changes nothing.
    background.remove("first");
    try testing.expectEqual(1, background.owner_count);
}
