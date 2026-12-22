//! Subagent activity, lifecycle status text, role metadata, stats formatting, context-window
//! lookup, and symmetric subagent footer layout.
const std = @import("std");
const titan = @import("titan");
const elements = titan.elements;
const div = elements.div;
const kit = titan.components;
const client = @import("ymir_client");
const subagent_tabs = @import("subagent_tabs.zig");
const status_file = @import("../../../layouts/status/status.zig");
const DrawError = @import("../../usage/usage_view.zig").Error;

const Context = titan.Context;
const ColorToken = titan.command.ColorToken;
const Icon = titan.command.Icon;
const Rect = titan.metrics.Rect;
const TextRole = titan.metrics.TextRole;
const wire = client.wire;

/// Closed set of subagent run kinds (Ymir subagent, starter delegate, or provider subagent).
pub const SubagentKind = enum(u8) { ymir, delegate, subagent };

/// Closed set of accepted subagent roles reported on the wire.
pub const SubagentRole = enum(u8) {
    unknown,
    subagent,
    orchestrator,
    workflow,
    reviewer,
    specialist,
    oracle,

    pub fn parse(raw: []const u8) SubagentRole {
        if (raw.len == 0) return .unknown;
        const map = std.StaticStringMap(SubagentRole).initComptime(.{
            .{ "subagent", .subagent },
            .{ "orchestrator", .orchestrator },
            .{ "workflow", .workflow },
            .{ "reviewer", .reviewer },
            .{ "specialist", .specialist },
            .{ "oracle", .oracle },
        });
        return map.get(raw) orelse .unknown;
    }

    pub fn tag(role: SubagentRole) []const u8 {
        return switch (role) {
            .unknown => "",
            .subagent => "subagent",
            .orchestrator => "orchestrator",
            .workflow => "workflow",
            .reviewer => "reviewer",
            .specialist => "specialist",
            .oracle => "oracle",
        };
    }
};

/// Closed set of subagent specialties carried with role metadata.
pub const SubagentSpecialty = enum(u8) {
    unknown,
    scout,
    researcher,
    review,
    planner,

    pub fn parse(raw: []const u8) SubagentSpecialty {
        if (raw.len == 0) return .unknown;
        const map = std.StaticStringMap(SubagentSpecialty).initComptime(.{
            .{ "scout", .scout },
            .{ "researcher", .researcher },
            .{ "review", .review },
            .{ "reviewer", .review },
            .{ "planner", .planner },
        });
        return map.get(raw) orelse .unknown;
    }

    pub fn tag(specialty: SubagentSpecialty) []const u8 {
        return switch (specialty) {
            .unknown => "",
            .scout => "scout",
            .researcher => "researcher",
            .review => "review",
            .planner => "planner",
        };
    }
};

/// Closed set of observed live subagent activities.
pub const Activity = enum(u8) {
    unknown,
    requesting,
    thinking,
    writing,
    tool,
    waiting,
    approval,
    retry,

    pub fn parse(raw: []const u8) Activity {
        if (raw.len == 0) return .unknown;
        const map = std.StaticStringMap(Activity).initComptime(.{
            .{ "requesting", .requesting },
            .{ "thinking", .thinking },
            .{ "writing", .writing },
            .{ "tool", .tool },
            .{ "running_tool", .tool },
            .{ "waiting", .waiting },
            .{ "approval", .approval },
            .{ "retry", .retry },
            .{ "retrying", .retry },
        });
        return map.get(raw) orelse .unknown;
    }
};

/// Closed set of subagent attention/status reasons named after the subagent state.
pub const Reason = enum(u8) {
    none,
    no_report,
    report_nudge,
    waiting_lock,
    waiting_message,
    waiting_reply,
    waiting_subagent,
    waiting_children,
    waiting_timer,
    retrying_provider,
    stalled,
    needs_answer,
    reported_blocked,
    issues,
    provider,
    limit,

    pub fn parse(raw: []const u8) Reason {
        if (raw.len == 0) return .none;
        const map = std.StaticStringMap(Reason).initComptime(.{
            .{ "no_report", .no_report },
            .{ "report_nudge", .report_nudge },
            .{ "waiting_lock", .waiting_lock },
            .{ "waiting_message", .waiting_message },
            .{ "waiting_reply", .waiting_reply },
            .{ "waiting_subagent", .waiting_subagent },
            .{ "waiting_children", .waiting_children },
            .{ "waiting_timer", .waiting_timer },
            .{ "retrying_provider", .retrying_provider },
            .{ "stalled", .stalled },
            .{ "needs_answer", .needs_answer },
            .{ "reported_blocked", .reported_blocked },
            .{ "issues", .issues },
            .{ "provider", .provider },
            .{ "provider_failed", .provider },
            .{ "limit", .limit },
        });
        return map.get(raw) orelse .none;
    }
};

/// Closed set of worktree cleanup lifecycle phases.
pub const CleanupPhase = enum(u8) {
    none,
    pending,
    waiting,
    active,

    pub fn parse(raw: []const u8) CleanupPhase {
        if (raw.len == 0) return .none;
        const map = std.StaticStringMap(CleanupPhase).initComptime(.{
            .{ "cleanup_pending", .pending },
            .{ "cleaning", .pending },
            .{ "cleanup_waiting", .waiting },
            .{ "cleanup_active", .active },
            .{ "cleaning_up", .active },
        });
        return map.get(raw) orelse .none;
    }
};

/// Closed set of what holds a subagent (the wire's `held_by`, server/src/subagent/info.zig:40).
pub const HeldBy = enum(u8) {
    none,
    global,
    session,
    tree,
    orchestrator,
    limit,
    user,
    lock,

    pub fn parse(raw: []const u8) HeldBy {
        if (raw.len == 0) return .none;
        return std.meta.stringToEnum(HeldBy, raw) orelse .none;
    }
};

/// Closed set of cost accounting confidence states for subagent stats.
pub const CostKind = enum(u8) { unknown, reported, estimated };

/// Closed set of reasons a finished subagent stays in the sidebar tree for live dependents.
pub const DependentWait = enum(u8) {
    none,
    review,
    dependent,

    pub fn merge(a: DependentWait, b: DependentWait) DependentWait {
        if (a == .review or b == .review) return .review;
        if (a == .dependent or b == .dependent) return .dependent;
        return .none;
    }

    pub fn caption(wait: DependentWait) []const u8 {
        return switch (wait) {
            .none => "",
            .review => "Waiting for review",
            .dependent => "Waiting on subagent",
        };
    }
};

/// Read-only view of subagent metrics and lifecycle facts for status, activity, detail, and cards.
pub const Snapshot = struct {
    kind: SubagentKind = .ymir,
    state: subagent_tabs.State = .running,
    role: SubagentRole = .unknown,
    specialty: SubagentSpecialty = .unknown,
    agent: []const u8 = "",
    activity: Activity = .unknown,
    reason: Reason = .none,
    cleanup: CleanupPhase = .none,
    dependent_wait: DependentWait = .none,
    needs_you: bool = false,
    paused: bool = false,
    model: []const u8 = "",
    thinking: []const u8 = "",
    input: i64 = 0,
    output: i64 = 0,
    cost: f64 = 0,
    cost_kind: CostKind = .unknown,
    /// The cost's split; all zero when it is not known.
    input_usd: f64 = 0,
    output_usd: f64 = 0,
    cache_read_usd: f64 = 0,
    cache_write_usd: f64 = 0,
    ctx_tokens: i64 = 0,
    ctx_window: i64 = 0,

    pub fn is_cleaning(s: Snapshot) bool {
        return s.cleanup != .none;
    }

    pub fn cleanup_active(s: Snapshot) bool {
        return s.cleanup == .active;
    }

    pub fn cleanup_waiting(s: Snapshot) bool {
        return s.cleanup == .waiting;
    }

    pub fn is_queued(s: Snapshot) bool {
        return s.state == .queued;
    }

    pub fn is_sleeping(s: Snapshot) bool {
        return s.state == .sleeping;
    }

    pub fn is_failed(s: Snapshot) bool {
        return s.state == .failed or s.state == .died;
    }
};

pub const STATUS_BYTES_MAX = 128;
pub const STATS_BYTES_MAX = 256;
pub const METADATA_BYTES_MAX = 128;
pub const TOKEN_BYTES_MAX = 32;
pub const TIP_BYTES_MAX = 512;
pub const MODEL_LABEL_BYTES_MAX = 192;

/// Name the reason a subagent needs attention, or "" for none.
pub fn subagent_reason_text(reason: Reason) []const u8 {
    return switch (reason) {
        .none => "",
        .no_report => "No report",
        .report_nudge => "Asked to report",
        .waiting_lock => "Waiting for a lock",
        .waiting_message => "Waiting on a message",
        .waiting_reply => "Waiting on a reply",
        .waiting_subagent => "Waiting on a subagent",
        .waiting_children => "Waiting on children",
        .waiting_timer => "Waiting on a timer",
        .retrying_provider => "Retrying",
        .stalled => "Stalled",
        .needs_answer => "Needs an answer",
        .reported_blocked => "Reported blocked",
        .issues => "Issues",
        .provider => "Provider failed",
        .limit => "Limit reached",
    };
}

/// Name subagent lifecycle and cleanup state.
pub fn subagent_state_text(snapshot: Snapshot, buffer: *[STATUS_BYTES_MAX]u8) []const u8 {
    const base = snapshot.state.caption();
    const dep_wait = if (!snapshot.state.is_live()) snapshot.dependent_wait else .none;
    if (snapshot.cleanup_active()) {
        return std.mem.print(buffer, "{s} · Cleaning up", .{base}) catch base;
    }
    if (snapshot.cleanup_waiting()) {
        if (snapshot.needs_you) {
            return std.mem.print(
                buffer,
                "{s} · Cleanup pending · Awaiting cleanup",
                .{base},
            ) catch base;
        }
        if (dep_wait != .none) {
            if (snapshot.is_failed()) {
                return std.mem.print(
                    buffer,
                    "{s} · {s} · Cleanup pending",
                    .{ base, dep_wait.caption() },
                ) catch base;
            }
            return std.mem.print(
                buffer,
                "{s} · Cleanup pending",
                .{dep_wait.caption()},
            ) catch dep_wait.caption();
        }
        return std.mem.print(buffer, "{s} · Cleanup pending", .{base}) catch base;
    }
    if (snapshot.paused) return "Paused (app quit)";
    if (snapshot.is_sleeping()) return "Waiting";
    if (snapshot.is_queued()) return "Queued";
    if (snapshot.needs_you) return "Awaiting cleanup";
    if (dep_wait != .none) {
        if (snapshot.is_failed()) {
            return std.mem.print(buffer, "{s} · {s}", .{ base, dep_wait.caption() }) catch base;
        }
        return dep_wait.caption();
    }
    return base;
}

/// Show a subagent state and its attention reason when not in active/waiting cleanup.
pub fn subagent_status_text(snapshot: Snapshot, buffer: *[STATUS_BYTES_MAX]u8) []const u8 {
    var base_buf: [STATUS_BYTES_MAX]u8 = undefined;
    const base = subagent_state_text(snapshot, &base_buf);
    const note = subagent_reason_text(snapshot.reason);
    if (note.len > 0 and !snapshot.cleanup_active() and !snapshot.cleanup_waiting()) {
        if (snapshot.is_sleeping() and std.mem.startsWith(u8, note, "Waiting ")) {
            @memcpy(buffer[0..note.len], note);
            return buffer[0..note.len];
        }
        return std.mem.print(buffer, "{s} · {s}", .{ base, note }) catch base;
    }
    @memcpy(buffer[0..base.len], base);
    return buffer[0..base.len];
}

/// Report current activity with lifecycle overrides
/// (running phase, cleanup, pause, wait, terminal).
pub fn subagent_activity_text(snapshot: Snapshot, buffer: *[STATUS_BYTES_MAX]u8) []const u8 {
    if (snapshot.needs_you or snapshot.is_failed() or snapshot.state == .cancelled) {
        return subagent_status_text(snapshot, buffer);
    }
    if (snapshot.is_cleaning()) {
        return if (snapshot.cleanup_active()) "Cleaning up" else "Cleanup pending";
    }
    if (snapshot.paused) return "Paused (app quit)";
    if (snapshot.is_queued() or snapshot.is_sleeping()) return "Waiting";
    if (snapshot.state != .running) return subagent_status_text(snapshot, buffer);
    return switch (snapshot.activity) {
        .requesting => "Requesting",
        .thinking => "Thinking",
        .writing => "Writing",
        .tool => "Running tool",
        .waiting => "Waiting",
        .approval => "Waiting for approval",
        .retry => "Retrying",
        .unknown => snapshot.state.caption(),
    };
}

/// The state of a workflow step row on `SubagentInfo.workflow`.
pub const WorkflowState = enum {
    pending,
    running,
    done,
    failed,

    pub fn parse(raw: []const u8) ?WorkflowState {
        return std.meta.stringToEnum(WorkflowState, raw);
    }
};

/// The workflow progress of a workflow run, as its row, tab, and TUI line name it.
pub const WorkflowFacts = struct {
    name: []const u8 = "",
    step: u32 = 0,
    verb: []const u8 = "",
    state: ?WorkflowState = null,
    reason: []const u8 = "",
};

/// What a subagent does now: the facts of its "now" line and its detail line.
pub const NowFacts = struct {
    snapshot: Snapshot,
    /// The call of the running tool; "": none.
    tool_call: []const u8 = "",
    tool_elapsed_s: u64 = 0,
    /// What holds a queued or waiting subagent; "": nothing named.
    held: []const u8 = "",
    /// Why a subagent reported blocked; "": none.
    blocked_reason: []const u8 = "",
    step: u32 = 0,
    step_title: []const u8 = "",
    workflow: ?WorkflowFacts = null,
};

pub const NOW_BYTES_MAX = 320;

/// The "now" line (activity or state, with what holds or blocks the subagent) and the detail
/// line (the plan step and the workflow progress).
pub const Now = struct {
    line: []const u8 = "",
    detail: []const u8 = "",
    /// The line names a running tool or what holds/blocks the subagent, not only its state.
    live: bool = false,
    /// True when the subagent's last workflow step is in `failed` state.
    workflow_failed: bool = false,
};

pub const NowBuffers = struct {
    line: [NOW_BYTES_MAX]u8 = undefined,
    call: [NOW_BYTES_MAX]u8 = undefined,
    status: [STATUS_BYTES_MAX]u8 = undefined,
    detail: [NOW_BYTES_MAX]u8 = undefined,
};

/// Formats `Workflow NAME step N VERB · STATE: REASON`, dropping empty parts.
pub fn write_workflow_line(w: *std.Io.Writer, wf: WorkflowFacts) std.Io.Writer.Error!void {
    try w.writeAll("Workflow");
    if (wf.name.len > 0) try w.print(" {s}", .{wf.name});
    if (wf.step > 0) try w.print(" step {d}", .{wf.step});
    if (wf.verb.len > 0) try w.print(" {s}", .{wf.verb});
    if (wf.state) |state| {
        try w.print(" · {t}", .{state});
        if (wf.reason.len > 0) try w.print(": {s}", .{wf.reason});
    } else if (wf.reason.len > 0) {
        try w.print(" · {s}", .{wf.reason});
    }
}

/// Formats `Workflow NAME step N VERB · STATE: REASON` into `buffer`.
pub fn workflow_line(wf: WorkflowFacts, buffer: *[NOW_BYTES_MAX]u8) []const u8 {
    var w: std.Io.Writer = .fixed(buffer);
    write_workflow_line(&w, wf) catch return w.buffered();
    return w.buffered();
}

/// Formats the "now" and detail lines of a subagent.
pub fn subagent_now(facts: NowFacts, buffers: *NowBuffers) Now {
    var now: Now = .{
        .detail = now_detail(facts, &buffers.detail),
        .workflow_failed = if (facts.workflow) |wf| wf.state == .failed else false,
    };
    const snapshot = facts.snapshot;
    if (snapshot.needs_you or snapshot.is_cleaning() or snapshot.paused) {
        now.line = subagent_status_text(snapshot, &buffers.status);
    } else if (snapshot.reason == .reported_blocked and facts.blocked_reason.len > 0) {
        now.live = true;
        now.line = std.mem.print(&buffers.line, "Blocked · {s}", .{
            facts.blocked_reason,
        }) catch "Reported blocked";
    } else if (snapshot.reason != .none) {
        now.line = subagent_status_text(snapshot, &buffers.status);
    } else if (facts.tool_call.len > 0) {
        const call = call_text(facts.tool_call, &buffers.call);
        now.live = true;
        now.line = std.mem.print(&buffers.line, "{d}s · {s}", .{
            facts.tool_elapsed_s, call,
        }) catch call;
    } else if (facts.held.len > 0 and (snapshot.is_queued() or snapshot.is_sleeping())) {
        const base = if (snapshot.is_queued()) "Queued" else "Waiting";
        now.live = true;
        now.line = std.mem.print(&buffers.line, "{s} · {s}", .{ base, facts.held }) catch base;
    } else {
        now.line = subagent_activity_text(snapshot, &buffers.status);
    }
    return now;
}

/// The argument keys whose text names a call, in the order a line prefers them.
const CALL_KEYS = [_][]const u8{
    "command", "cmd", "pattern", "query", "url", "path", "file_path", "code",
};

/// The text of a running call for its line. A call that is a tool's JSON arguments (often cut
/// at its first 120 bytes) shows the first line of its command, pattern, query, url, path or
/// code; with none of them, "Running tool" (the host sends the tool's name only for a tool
/// with no arguments). Any other call (a command line, a tool's name) shows as it is.
pub fn call_text(call: []const u8, buffer: *[NOW_BYTES_MAX]u8) []const u8 {
    const trimmed = std.mem.trim(u8, call, " \t");
    if (trimmed.len == 0 or trimmed[0] != '{') return trimmed;
    for (CALL_KEYS) |key| {
        const value = json_string(trimmed, key, buffer) orelse continue;
        if (value.len > 0) return value;
    }
    return "Running tool";
}

/// The first line of the string value of `key` in the JSON object text `json`, decoded into
/// `buffer`; null when the key has no string value. A value cut short (by the call's byte
/// limit, by its first line end or by `buffer`) ends in "…".
fn json_string(json: []const u8, key: []const u8, buffer: *[NOW_BYTES_MAX]u8) ?[]const u8 {
    var from: usize = 0;
    const start = while (std.mem.findPos(u8, json, from, key)) |at| {
        from = at + 1;
        // The key is a quoted name after `{` or `,`, followed by `:` and a string.
        if (at == 0 or json[at - 1] != '"') continue;
        const before = std.mem.trimEnd(u8, json[0 .. at - 1], " \t");
        if (before.len == 0) continue;
        const opener = before[before.len - 1];
        if (opener != '{' and opener != ',') continue;
        const close = at + key.len;
        if (close >= json.len or json[close] != '"') continue;
        const after = std.mem.trimStart(u8, json[close + 1 ..], " \t");
        if (after.len == 0 or after[0] != ':') continue;
        const value = std.mem.trimStart(u8, after[1..], " \t");
        if (value.len == 0 or value[0] != '"') continue;
        break json.len - value.len + 1;
    } else return null;
    const ELLIPSIS = "…";
    const room = buffer.len - ELLIPSIS.len;
    var len: usize = 0;
    var i = start;
    const whole = while (i < json.len) {
        const byte = json[i];
        if (byte == '"') break true;
        if (len == room) break false;
        if (byte != '\\') {
            buffer[len] = byte;
            len += 1;
            i += 1;
            continue;
        }
        if (i + 1 >= json.len) break false;
        const escaped = json[i + 1];
        i += 2;
        switch (escaped) {
            'n', 'r' => break false,
            't' => buffer[len] = ' ',
            'u' => {
                // A \u escape becomes "?": a line shows no control text, and a cut one stops.
                if (i + 4 > json.len) break false;
                i += 4;
                buffer[len] = '?';
            },
            else => buffer[len] = escaped,
        }
        len += 1;
    } else false;
    // Keep whole characters: a cut can split a multibyte one.
    while (len > 0 and buffer[len - 1] & 0xC0 == 0x80) len -= 1;
    if (len > 0 and buffer[len - 1] & 0x80 != 0 and !whole) len -= 1;
    const text = std.mem.trim(u8, buffer[0..len], " ");
    if (whole) return text;
    const end = @intFromPtr(text.ptr) - @intFromPtr(buffer) + text.len;
    @memcpy(buffer[end..][0..ELLIPSIS.len], ELLIPSIS);
    return buffer[@intFromPtr(text.ptr) - @intFromPtr(buffer) ..][0 .. text.len + ELLIPSIS.len];
}

fn now_detail(facts: NowFacts, buffer: *[NOW_BYTES_MAX]u8) []const u8 {
    var w: std.Io.Writer = .fixed(buffer);
    if (facts.step > 0) {
        w.print("Step {d}", .{facts.step}) catch return w.buffered();
        if (facts.step_title.len > 0) {
            w.print(": {s}", .{facts.step_title}) catch return w.buffered();
        }
    } else if (facts.step_title.len > 0) {
        w.writeAll(facts.step_title) catch return w.buffered();
    }
    const wf = facts.workflow orelse return w.buffered();
    if (w.buffered().len > 0) w.writeAll(" · ") catch return w.buffered();
    write_workflow_line(&w, wf) catch return w.buffered();
    return w.buffered();
}

/// Show model work only for a running eligible Ymir subagent. Terminal and unknown phases clear it.
pub fn subagent_footer_activity(snapshot: Snapshot, buffer: *[STATUS_BYTES_MAX]u8) []const u8 {
    if (snapshot.kind != .ymir or snapshot.state != .running or snapshot.is_sleeping() or
        snapshot.is_queued() or snapshot.needs_you or snapshot.is_cleaning() or snapshot.paused)
    {
        return "";
    }
    return switch (snapshot.activity) {
        .thinking => "Thinking",
        .writing, .tool => "Working",
        .requesting, .waiting, .approval, .retry => subagent_activity_text(snapshot, buffer),
        .unknown => "",
    };
}

/// Symmetric footer slots: keep activity centered even when usage and model have unequal widths.
pub const FooterSlots = struct {
    usage: Rect,
    activity: Rect,
    model: Rect,
};

pub fn subagent_footer_slots(row: Rect, activity_width: f32, scale: f32) FooterSlots {
    var activity = row;
    activity.width = @min(@max(0, activity_width), row.width * 0.4);
    activity.x = row.x + (row.width - activity.width) / 2;
    const separation = @min(8 * scale, @max(0, (row.width - activity.width) / 4));
    var usage = row;
    usage.width = @max(0, activity.x - row.x - separation);
    var model = row;
    model.x = activity.x + activity.width + separation;
    model.width = @max(0, row.x + row.width - model.x);
    return .{ .usage = usage, .activity = activity, .model = model };
}

/// Logical px between the subagent status row's ink and the edge below it, and between its ink
/// and the end of the timeline above it (src/gui/app_statusrow.odin:141).
pub const WSTATUS_GAP_PX = 10;

/// The subagent status row's vertical band: the space above its line, the line, the space below.
pub const StatusBand = struct {
    above: f32 = 0,
    line: f32 = 0,
    below: f32 = 0,

    pub fn height(band: StatusBand) f32 {
        return band.above + band.line + band.below;
    }
};

/// One gap from the edge below to the row's ink, and one from its ink up to the timeline; a
/// renderer with no ink band uses the line box (src/gui/app_statusrow.odin:95-99, 128).
pub fn subagent_status_band(ctx: *const Context, width: f32) StatusBand {
    const line = ctx.metrics.line;
    const gap = WSTATUS_GAP_PX * line / 20;
    const ink = ctx.cap_ink(.small, .{ .width = width, .height = line }) orelse
        titan.context.InkBand{ .top = 0, .bottom = line };
    return .{
        .above = @max(0, gap - ink.top),
        .line = line,
        .below = @max(0, gap - (line - ink.bottom)),
    };
}

/// The subagent view's status row, read-only, where a session's composer sits: the usage
/// ({ctx} {tokens} {cost}) on the left with its hover, the live activity centered, the model
/// and thinking level on the right, its ellipsis anchored right, with its hover
/// (src/gui/app_statusrow.odin:86-129).
pub fn draw_subagent_status_row(
    ctx: *Context,
    snapshot: Snapshot,
    width: f32,
) DrawError!void {
    const line = ctx.metrics.line;
    var activity_buf: [STATUS_BYTES_MAX]u8 = undefined;
    const activity = subagent_footer_activity(snapshot, &activity_buf);
    const activity_width = if (activity.len > 0) ctx.text_size(.small, activity).width else 0;
    const slots = subagent_footer_slots(
        .{ .width = width, .height = line },
        activity_width,
        line / 20,
    );
    const status = try elements.open(ctx).begin_and_close(
        ctx,
        div().at(@src()).tag("subagent_status")
            .w(.{ .fixed = width }).h(.{ .fixed = line }).items_center(),
    );
    defer status.end(ctx);
    const usage_id = try ctx.make_id(@src(), .none);
    const usage = try elements.open(ctx).begin_and_close(ctx, div().with_id(usage_id)
        .tag("subagent_status_usage").w(.{ .fixed = slots.usage.width }).h(.{ .fixed = line })
        .gap(.sm).items_center().overflow_x_hidden());
    try draw_subagent_usage(ctx, snapshot);
    usage.end(ctx);
    if (slots.usage.width > 0) {
        var tip_buf: [TIP_BYTES_MAX]u8 = undefined;
        try titan.Tooltip.new(usage_id)
            .text(subagent_status_tip(snapshot, &tip_buf))
            .side(.above)
            .show(ctx);
    }
    try kit.Gap.put_w(ctx, @src(), slots.activity.x - slots.usage.width);
    const status_activity = try elements.open(ctx).begin_and_close(
        ctx,
        div().at(@src())
            .tag("subagent_status_activity")
            .w(.{ .fixed = slots.activity.width })
            .h(.{ .fixed = line }),
    );
    const activity_slot: Rect = .{ .width = slots.activity.width, .height = line };
    try subagent_center_label(ctx, activity_slot, activity, .small, .muted);
    status_activity.end(ctx);
    try kit.Gap.put_w(ctx, @src(), slots.model.x - slots.activity.x - slots.activity.width);
    var label_buf: [MODEL_LABEL_BYTES_MAX]u8 = undefined;
    const label = subagent_model_label(snapshot, &label_buf);
    var fit_buf: [MODEL_LABEL_BYTES_MAX + 8]u8 = undefined;
    const fitted = subagent_chrome_fit(ctx, label, .small, slots.model.width, &fit_buf);
    const model_id = try ctx.make_id(@src(), .none);
    const model = try elements.open(ctx).begin_and_close(ctx, div().with_id(model_id)
        .tag("subagent_status_model").w(.{ .fixed = slots.model.width }).h(.{ .fixed = line })
        .justify_end().items_center().overflow_x_hidden());
    if (fitted.len > 0) {
        _ = try titan.label(ctx, @src(), fitted, .{
            .role = .small,
            .color = .muted,
            .wrap = .none,
        });
    }
    model.end(ctx);
    if (slots.model.width > 0 and label.len > 0) try titan.Tooltip.new(model_id)
        .text(label)
        .side(.above)
        .show(ctx);
}

/// The usage fields of a subagent: the context ring and "42% · 84k/200k" when both counts are
/// known, "↑12k" "↓1.1k", then the known cost (src/gui/app_statusrow.odin:178-198).
fn draw_subagent_usage(ctx: *Context, snapshot: Snapshot) DrawError!void {
    const small: titan.element.LabelOptions = .{ .role = .small, .color = .muted, .wrap = .none };
    if (snapshot.ctx_window > 0 and snapshot.ctx_tokens > 0) {
        const tokens: f64 = @floatFromInt(snapshot.ctx_tokens);
        const window: f64 = @floatFromInt(snapshot.ctx_window);
        const share = 100 * tokens / window;
        const percent: i128 = @intFromFloat(@round(share));
        var used_buf: [TOKEN_BYTES_MAX]u8 = undefined;
        var window_buf: [TOKEN_BYTES_MAX]u8 = undefined;
        var text_buf: [3 * TOKEN_BYTES_MAX]u8 = undefined;
        const text = std.mem.print(&text_buf, "{d}% · {s}/{s}", .{
            percent,
            fmt_tokens(snapshot.ctx_tokens, &used_buf),
            fmt_tokens(snapshot.ctx_window, &window_buf),
        }) catch unreachable;
        try status_file.draw_context_ring(ctx, share, text);
    }
    var count_buf: [TOKEN_BYTES_MAX]u8 = undefined;
    var text_buf: [TOKEN_BYTES_MAX + 4]u8 = undefined;
    if (snapshot.input > 0) {
        const count = fmt_tokens(snapshot.input, &count_buf);
        const text = std.mem.print(&text_buf, "↑{s}", .{count}) catch unreachable;
        _ = try titan.label(ctx, @src(), text, small);
    }
    if (snapshot.output > 0) {
        const count = fmt_tokens(snapshot.output, &count_buf);
        const text = std.mem.print(&text_buf, "↓{s}", .{count}) catch unreachable;
        _ = try titan.label(ctx, @src(), text, small);
    }
    const cost = cost_amount(snapshot.cost_kind, snapshot.cost, &count_buf);
    if (cost.len > 0) _ = try titan.label(ctx, @src(), cost, small);
}

/// Fit text inside a bounded width using the shared sidebar ellipsizer.
pub fn subagent_chrome_fit(
    ctx: *const Context,
    text: []const u8,
    role: TextRole,
    width: f32,
    buffer: []u8,
) []const u8 {
    if (width <= 0) return "";
    return @import("../../../layouts/sidebar/sidebar.zig").fit_text(ctx, role, text, width, buffer);
}

/// Draw centered fitted subagent text in `slot` and attach an above tooltip when truncated.
pub fn subagent_center_label(
    ctx: *Context,
    slot: Rect,
    text: []const u8,
    role: TextRole,
    color: ColorToken,
) titan.context.Error!void {
    if (slot.width <= 0 or text.len == 0) return;
    var buf: [256]u8 = undefined;
    const fitted = subagent_chrome_fit(ctx, text, role, slot.width, &buf);
    const id = try ctx.make_id(@src(), .none);
    const box = try elements.open(ctx).begin_and_close(ctx, div().with_id(id)
        .w(.{ .fixed = slot.width }).h(if (slot.height > 0) .{ .fixed = slot.height } else .fit)
        .justify_center().items_center().overflow_x_hidden());
    _ = try titan.label(ctx, @src(), fitted, .{
        .role = role,
        .color = color,
        .wrap = .none,
    });
    box.end(ctx);
    if (!std.mem.eql(u8, fitted, text)) {
        try titan.Tooltip.new(id).text(text).side(.above).show(ctx);
    }
}

/// Maximum byte length of a derived subagent display title, matching DISPLAY_TITLE_MAX_BYTES
/// (src/subagent_data/display.odin:8).
pub const DISPLAY_TITLE_BYTES_MAX: usize = 96;
/// Caller buffer size for `derived_display_title`: `DISPLAY_TITLE_BYTES_MAX` plus `"…"`.
pub const DISPLAY_TITLE_BUF_MAX: usize = DISPLAY_TITLE_BYTES_MAX + "…".len;
/// Maximum byte length of a codeless target label in `"review of <TARGET>"`.
const TARGET_REF_BYTES_MAX: usize = 24;
/// Maximum whitespace-delimited tokens scanned while normalizing a reviewer name.
const TITLE_TOKENS_MAX: usize = 32;
/// Maximum input bytes scanned by `normalize_title_name`.
const TITLE_SCAN_BYTES_MAX: usize = 512;

/// Inputs for `derived_display_title`, owned by the client alongside `SubagentRole`.
pub const DisplayTitleInput = struct {
    role: SubagentRole = .unknown,
    specialty: SubagentSpecialty = .unknown,
    /// Validated explicit `display_title` from session metadata; when non-empty it wins.
    display_title: []const u8 = "",
    /// Raw subagent `name` from the wire (never the run id).
    name: []const u8 = "",
    /// Fallback plan step label (e.g. `"P7 step 2"`).
    plan_label: []const u8 = "",
    /// For a reviewer targeting another run (`of` or subagent parent): that target's title/name.
    target_title: []const u8 = "",
};

/// Derive one standardized GUI display title for a run:
/// - Validated explicit `display_title` passes through unchanged.
/// - Whitespace/control runs collapse to one space; leading `CODE: topic` or `CODE-topic`
///   normalizes to `CODE topic`.
/// - Reviewers with a target derive `"review of <TARGET>"`, `"re-review of <TARGET>"`, or
///   `"review of <TARGET> · <topic>"` where `<TARGET>` is the target's lane code (else its
///   short name).
/// - Empty names fall back to `plan_label`, else a role-specific title (`"Orchestrator"`,
///   `"Oracle"`, `"Reviewer"`, `"Unnamed subagent"`).
pub fn derived_display_title(
    input: DisplayTitleInput,
    buffer: *[DISPLAY_TITLE_BUF_MAX]u8,
) []const u8 {
    if (input.display_title.len > 0) return input.display_title;

    var clean_buf: [DISPLAY_TITLE_BUF_MAX * 2]u8 = undefined;
    const clean_name = normalize_title_name(input.name, &clean_buf);

    if (input.specialty == .review and input.target_title.len > 0) {
        var target_buf: [TARGET_REF_BYTES_MAX + "…".len]u8 = undefined;
        const target_ref = extract_target_ref(input.target_title, &target_buf);
        if (target_ref.len > 0) {
            return format_review_title(clean_name, target_ref, buffer);
        }
    }

    if (clean_name.len > 0) return clip_display_title(clean_name, buffer);
    if (input.plan_label.len > 0) return input.plan_label;

    return switch (input.role) {
        .oracle => "Oracle",
        .orchestrator => "Orchestrator",
        .workflow => "Workflow",
        .reviewer => "Reviewer",
        .specialist => "Specialist",
        .subagent, .unknown => if (input.specialty == .review) "Reviewer" else "Unnamed subagent",
    };
}

/// True when `token` is a lane code: 2..5 ASCII alphanumerics starting with `A..Z`, either
/// `[A-Z0-9]+` with at least one uppercase letter and no lowercase (e.g. `DX`, `NM`, `MPK`,
/// `WC2`, `K24`, `PROF1`), or `[A-Z][0-9]+[a-z]` (e.g. `U2b`).
fn is_lane_code(token: []const u8) bool {
    if (token.len < 2 or token.len > 5) return false;
    if (!std.ascii.isUpper(token[0])) return false;
    var digits: usize = 0;
    var lowers: usize = 0;
    for (token[1..]) |byte| {
        if (std.ascii.isUpper(byte)) {
            if (lowers > 0) return false;
        } else if (std.ascii.isDigit(byte)) {
            if (lowers > 0) return false;
            digits += 1;
        } else if (std.ascii.isLower(byte)) {
            lowers += 1;
        } else {
            return false;
        }
    }
    if (lowers == 0) return true;
    return digits > 0 and lowers == 1 and std.ascii.isLower(token[token.len - 1]);
}

/// Collapse whitespace and control characters into single spaces, trim outer spaces, and
/// normalize a leading `CODE: rest` or `CODE-rest` into `CODE rest`.
fn normalize_title_name(raw: []const u8, out: []u8) []const u8 {
    var collapsed_len: usize = 0;
    var pending_space = false;
    var index: usize = 0;
    const scan_end = @min(raw.len, TITLE_SCAN_BYTES_MAX);
    while (index < scan_end and collapsed_len < out.len) {
        const seq = std.unicode.utf8ByteSequenceLength(raw[index]) catch 1;
        const end = @min(raw.len, index + seq);
        const slice = raw[index..end];
        index = end;
        const cp = std.unicode.utf8Decode(slice) catch 0x20;
        const blank = cp <= 0x20 or (cp >= 0x7f and cp <= 0x9f) or
            cp == 0x2028 or cp == 0x2029;
        if (blank) {
            if (collapsed_len > 0) pending_space = true;
            continue;
        }
        if (pending_space) {
            if (collapsed_len + 1 + slice.len > out.len) break;
            out[collapsed_len] = ' ';
            collapsed_len += 1;
            pending_space = false;
        }
        if (collapsed_len + slice.len > out.len) break;
        @memcpy(out[collapsed_len..][0..slice.len], slice);
        collapsed_len += slice.len;
    }
    const text = out[0..collapsed_len];
    if (text.len < 3) return text;

    // Look for a leading lane code followed by ':' or '-' and non-empty text.
    var sep: ?usize = null;
    const scan_limit = @min(text.len, 6);
    for (0..scan_limit) |i| {
        if (text[i] == ' ') break;
        if (text[i] == ':' or text[i] == '-') {
            sep = i;
            break;
        }
    }
    const pos = sep orelse return text;
    if (!is_lane_code(text[0..pos])) return text;
    const rest = std.mem.trimStart(u8, text[pos + 1 ..], " ");
    if (rest.len == 0) return text[0..pos];
    out[pos] = ' ';
    std.mem.copyForwards(u8, out[pos + 1 ..][0..rest.len], rest);
    return out[0 .. pos + 1 + rest.len];
}

/// Extract the target's leading lane code if present, else its normalized name bounded to
/// `TARGET_REF_BYTES_MAX` bytes on a UTF-8 codepoint boundary.
fn extract_target_ref(
    target_title: []const u8,
    out: *[TARGET_REF_BYTES_MAX + "…".len]u8,
) []const u8 {
    var clean_buf: [DISPLAY_TITLE_BUF_MAX * 2]u8 = undefined;
    const clean = normalize_title_name(target_title, &clean_buf);
    if (clean.len == 0) return "";
    const space = std.mem.findScalar(u8, clean, ' ') orelse clean.len;
    const first = clean[0..space];
    if (is_lane_code(first)) {
        @memcpy(out[0..first.len], first);
        return out[0..first.len];
    }
    return clip_utf8_ellipsis(clean, TARGET_REF_BYTES_MAX, out);
}

fn format_review_title(
    clean_name: []const u8,
    target_ref: []const u8,
    buffer: *[DISPLAY_TITLE_BUF_MAX]u8,
) []const u8 {
    if (starts_with_ascii_ci(clean_name, "review of ") or
        starts_with_ascii_ci(clean_name, "re-review of "))
    {
        return clip_display_title(clean_name, buffer);
    }

    var is_rereview = false;
    var topic_buf: [DISPLAY_TITLE_BUF_MAX * 2]u8 = undefined;
    var topic_len: usize = 0;

    var iter = std.mem.tokenizeScalar(u8, clean_name, ' ');
    var token_index: usize = 0;
    while (iter.next()) |tok| : (token_index += 1) {
        if (token_index >= TITLE_TOKENS_MAX) break;
        if (std.ascii.eqlIgnoreCase(tok, "re-review") or
            std.ascii.eqlIgnoreCase(tok, "rereview"))
        {
            is_rereview = true;
            continue;
        }
        if (std.ascii.eqlIgnoreCase(tok, "review") or
            std.ascii.eqlIgnoreCase(tok, "reviewer"))
        {
            continue;
        }
        if (topic_len == 0 and (std.mem.eql(u8, tok, "·") or
            std.mem.eql(u8, tok, "-") or std.mem.eql(u8, tok, ":")))
        {
            continue;
        }
        if (token_index == 0 and matches_target_token(tok, target_ref, &is_rereview)) {
            continue;
        }
        if (topic_len > 0) {
            if (topic_len + 1 + tok.len > topic_buf.len) break;
            topic_buf[topic_len] = ' ';
            topic_len += 1;
        }
        const take = @min(tok.len, topic_buf.len - topic_len);
        @memcpy(topic_buf[topic_len..][0..take], tok[0..take]);
        topic_len += take;
    }

    const topic = topic_buf[0..topic_len];
    const dup_topic = topic.len > 0 and (std.ascii.eqlIgnoreCase(topic, target_ref) or
        (target_ref.len > topic.len and
            std.ascii.endsWithIgnoreCase(target_ref, topic)));
    const prefix = if (is_rereview) "re-review of " else "review of ";
    var assembled: [DISPLAY_TITLE_BUF_MAX * 2]u8 = undefined;
    const text = if (topic.len == 0 or dup_topic)
        std.mem.print(&assembled, "{s}{s}", .{ prefix, target_ref }) catch prefix
    else
        std.mem.print(&assembled, "{s}{s} · {s}", .{
            prefix,
            target_ref,
            topic,
        }) catch prefix;
    return clip_display_title(text, buffer);
}

fn matches_target_token(tok: []const u8, target_ref: []const u8, is_rereview: *bool) bool {
    const trimmed = std.mem.trimEnd(u8, tok, ":-");
    if (std.ascii.eqlIgnoreCase(trimmed, target_ref)) return true;
    if (tok.len <= target_ref.len + 1) return false;
    if (!starts_with_ascii_ci(tok, target_ref)) return false;
    const sep = tok[target_ref.len];
    if (sep != '-' and sep != ':') return false;
    const suffix = tok[target_ref.len + 1 ..];
    if (std.ascii.eqlIgnoreCase(suffix, "review") or
        std.ascii.eqlIgnoreCase(suffix, "reviewer"))
    {
        return true;
    }
    if (std.ascii.eqlIgnoreCase(suffix, "rereview") or
        std.ascii.eqlIgnoreCase(suffix, "re-review"))
    {
        is_rereview.* = true;
        return true;
    }
    return false;
}

fn starts_with_ascii_ci(haystack: []const u8, prefix: []const u8) bool {
    if (haystack.len < prefix.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[0..prefix.len], prefix);
}

fn clip_display_title(text: []const u8, buffer: *[DISPLAY_TITLE_BUF_MAX]u8) []const u8 {
    return clip_utf8_ellipsis(text, DISPLAY_TITLE_BYTES_MAX, buffer);
}

fn clip_utf8_ellipsis(text: []const u8, limit: usize, out: []u8) []const u8 {
    std.debug.assert(out.len >= limit + "…".len);
    if (text.len <= limit) {
        @memcpy(out[0..text.len], text);
        return out[0..text.len];
    }
    var cut: usize = 0;
    while (cut < text.len) {
        const seq = std.unicode.utf8ByteSequenceLength(text[cut]) catch 1;
        if (cut + seq > limit) break;
        cut += seq;
    }
    const trimmed = std.mem.trimEnd(u8, text[0..cut], " ");
    const ell = "…";
    @memcpy(out[0..trimmed.len], trimmed);
    @memcpy(out[trimmed.len..][0..ell.len], ell);
    return out[0 .. trimmed.len + ell.len];
}

/// The icon of a subagent's role, in its sidebar row, its card and its tab (lesson 326):
/// orchestrator `diamond`, workflow `layers_2`, subagent `square`, reviewer `circle`, oracle
/// `triangle`. The shape names the role; the status changes only its color.
pub fn subagent_role_icon(role: SubagentRole, specialty: SubagentSpecialty) Icon {
    return switch (role) {
        .orchestrator => .diamond,
        .workflow => .layers_2,
        .reviewer => .circle,
        .oracle => .triangle,
        .subagent, .specialist, .unknown => if (specialty == .review) .circle else .square,
    };
}

/// Build the subagent role / specialty metadata label shown on hover cards and tabs.
pub fn subagent_metadata_label(snapshot: Snapshot, buffer: *[METADATA_BYTES_MAX]u8) []const u8 {
    const is_review = snapshot.specialty == .review or
        (snapshot.role == .unknown and SubagentSpecialty.parse(snapshot.agent) == .review);
    const effective_role = if (snapshot.role != .unknown)
        snapshot.role
    else
        SubagentRole.parse(snapshot.agent);

    const role_label: []const u8 = switch (effective_role) {
        .orchestrator => "Orchestrator",
        .workflow => "Workflow",
        .reviewer => "Reviewer",
        .specialist => "Specialist",
        .oracle => "Oracle",
        .subagent => if (is_review) "Reviewer" else "Subagent",
        .unknown => if (is_review)
            "Reviewer"
        else if (snapshot.agent.len > 0)
            snapshot.agent
        else
            "Subagent",
    };

    const specialty_tag: []const u8 = switch (snapshot.specialty) {
        .unknown => "",
        .review => if (effective_role == .subagent or
            effective_role == .reviewer or
            effective_role == .unknown)
            ""
        else
            snapshot.specialty.tag(),
        .scout, .researcher, .planner => snapshot.specialty.tag(),
    };

    if (specialty_tag.len == 0) return role_label;

    var len: usize = 0;
    const take_role = @min(role_label.len, buffer.len);
    @memcpy(buffer[0..take_role], role_label[0..take_role]);
    len += take_role;
    if (len + " · ".len <= buffer.len) {
        @memcpy(buffer[len..][0.." · ".len], " · ");
        len += " · ".len;
        const take_spec = @min(specialty_tag.len, buffer.len - len);
        @memcpy(buffer[len..][0..take_spec], specialty_tag[0..take_spec]);
        len += take_spec;
    }
    return buffer[0..len];
}

/// Format a token count compactly: "50", "1k", "1.1k", "12k", "1.2M".
pub fn fmt_tokens(count: i64, buffer: *[TOKEN_BYTES_MAX]u8) []const u8 {
    if (count < 0) return "0";
    if (count < 1000) return std.mem.print(buffer, "{d}", .{count}) catch "0";
    if (count < 10_000) {
        const tenths = @divTrunc(count, 100);
        if (@rem(tenths, 10) == 0) {
            return std.mem.print(buffer, "{d}k", .{@divTrunc(tenths, 10)}) catch "0";
        }
        return std.mem.print(
            buffer,
            "{d}.{d}k",
            .{ @divTrunc(tenths, 10), @rem(tenths, 10) },
        ) catch "0";
    }
    if (count < 1_000_000) {
        return std.mem.print(buffer, "{d}k", .{@divTrunc(count, 1000)}) catch "0";
    }
    const tenths = @divTrunc(count, 100_000);
    if (@rem(tenths, 10) == 0) {
        return std.mem.print(buffer, "{d}M", .{@divTrunc(tenths, 10)}) catch "0";
    }
    return std.mem.print(
        buffer,
        "{d}.{d}M",
        .{ @divTrunc(tenths, 10), @rem(tenths, 10) },
    ) catch "0";
}

/// Format a dollar cost with its accounting confidence.
pub fn cost_text(kind: CostKind, amount: f64, buffer: *[TOKEN_BYTES_MAX]u8) []const u8 {
    const prefix = switch (kind) {
        .unknown => return "cost unknown",
        .reported => "reported ",
        .estimated => "estimated ",
    };
    if (amount > 0 and amount < 0.01) {
        return std.mem.print(buffer, "{s}<$0.01", .{prefix}) catch "cost unknown";
    }
    return std.mem.print(buffer, "{s}${d:.2}", .{ prefix, amount }) catch "cost unknown";
}

/// The status row's short cost: the known total alone, "$1.37"; "" when nothing is known
/// (src/spend/cost.odin:54).
pub fn cost_amount(kind: CostKind, amount: f64, buffer: *[TOKEN_BYTES_MAX]u8) []const u8 {
    if (kind == .unknown) return "";
    return usd_text(amount, buffer);
}

fn usd_text(amount: f64, buffer: *[TOKEN_BYTES_MAX]u8) []const u8 {
    if (amount > 0 and amount < 0.005) return "<$0.01";
    return std.mem.print(buffer, "${d:.2}", .{amount}) catch "$?";
}

/// "input $0.01 · output $1.20 · cache read $1.50 · cache write $0.50", the cache parts only
/// when nonzero; "" when the split does not make the whole total (src/spend/cost.odin:62).
fn cost_split_text(snapshot: Snapshot, w: *std.Io.Writer) std.Io.Writer.Error!void {
    const split = snapshot.input_usd + snapshot.output_usd + snapshot.cache_read_usd +
        snapshot.cache_write_usd;
    const total = snapshot.cost;
    if (split <= 0 or @abs(split - total) > 1e-6 * @max(total, 1)) return;
    var a: [TOKEN_BYTES_MAX]u8 = undefined;
    var b: [TOKEN_BYTES_MAX]u8 = undefined;
    try w.print("\ninput {s} · output {s}", .{
        usd_text(snapshot.input_usd, &a),
        usd_text(snapshot.output_usd, &b),
    });
    if (snapshot.cache_read_usd > 0) {
        try w.print(" · cache read {s}", .{usd_text(snapshot.cache_read_usd, &a)});
    }
    if (snapshot.cache_write_usd > 0) {
        try w.print(" · cache write {s}", .{usd_text(snapshot.cache_write_usd, &a)});
    }
}

/// The subagent status row's hover, in the row's order: context, tokens, then the cost's total
/// and its split when known (src/gui/app_statusrow.odin:132-139).
pub fn subagent_status_tip(snapshot: Snapshot, buffer: *[TIP_BYTES_MAX]u8) []const u8 {
    var w: std.Io.Writer = .fixed(buffer);
    write_tip(snapshot, &w) catch {};
    return w.buffered();
}

fn write_tip(snapshot: Snapshot, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.writeAll("Context: ");
    if (snapshot.ctx_tokens > 0) {
        try w.print("{d}", .{snapshot.ctx_tokens});
    } else try w.writeAll("Unknown");
    try w.writeAll(" / ");
    if (snapshot.ctx_window > 0) {
        try w.print("{d}", .{snapshot.ctx_window});
    } else try w.writeAll("Unknown");
    var cost_buf: [TOKEN_BYTES_MAX]u8 = undefined;
    try w.print("\nTokens: {d}\nInput: {d} · Output: {d}\nAnswer cost: {s} " ++
        "(excludes summaries and keepwarm)", .{
        snapshot.input + snapshot.output,
        snapshot.input,
        snapshot.output,
        cost_text(snapshot.cost_kind, snapshot.cost, &cost_buf),
    });
    try cost_split_text(snapshot, w);
}

/// What a subagent's model is called: its id without the provider; a Ymir run without one runs
/// its agent's default. "" = not known (src/agent/subagent_stats.odin:268).
pub fn subagent_model_text(snapshot: Snapshot) []const u8 {
    if (snapshot.model.len > 0) return short_model_name(snapshot.model);
    return if (snapshot.kind == .ymir) "default" else "";
}

/// Its thinking value when it is not adaptive, "" else (src/agent/subagent_stats.odin:274).
pub fn subagent_thinking_text(snapshot: Snapshot) []const u8 {
    return if (std.mem.eql(u8, snapshot.thinking, "adaptive")) "" else snapshot.thinking;
}

/// "model · thinking", or the part that is known (src/gui/app_statusrow.odin:107-108).
pub fn subagent_model_label(snapshot: Snapshot, buffer: *[MODEL_LABEL_BYTES_MAX]u8) []const u8 {
    const model = subagent_model_text(snapshot);
    const thinking = subagent_thinking_text(snapshot);
    if (thinking.len == 0) return model;
    if (model.len == 0) return thinking;
    return std.mem.print(buffer, "{s} · {s}", .{ model, thinking }) catch model;
}

/// Strip a trailing `:effort` qualifier when it matches a known `wire.SubagentEffort`.
pub fn strip_effort_suffix(id: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, id, ':')) |colon| {
        const suffix = id[colon + 1 ..];
        if (std.meta.stringToEnum(wire.SubagentEffort, suffix) != null) {
            return id[0..colon];
        }
    }
    return id;
}

/// Strip the provider prefix and trailing `:effort` qualifier from `"provider/model-id[:effort]"`.
pub fn short_model_name(model: []const u8) []const u8 {
    const rest = if (std.mem.indexOfScalar(u8, model, '/')) |slash|
        if (slash + 1 < model.len) model[slash + 1 ..] else model
    else
        model;
    return strip_effort_suffix(rest);
}

/// Build the sidebar hover card stats line: "model · cost · ctx 38% · 12k in / 1.1k out".
pub fn subagent_stats_line(snapshot: Snapshot, buffer: *[STATS_BYTES_MAX]u8) []const u8 {
    var len: usize = 0;
    const append_part = struct {
        fn push(out: *[STATS_BYTES_MAX]u8, cur: *usize, part: []const u8) void {
            if (part.len == 0) return;
            if (cur.* > 0) {
                if (cur.* + " · ".len > out.len) return;
                @memcpy(out[cur.*..][0.." · ".len], " · ");
                cur.* += " · ".len;
            }
            const take = @min(part.len, out.len - cur.*);
            @memcpy(out[cur.*..][0..take], part[0..take]);
            cur.* += take;
        }
    }.push;

    const model_text = if (snapshot.model.len > 0)
        short_model_name(snapshot.model)
    else if (snapshot.kind == .ymir)
        "default"
    else
        "";
    append_part(buffer, &len, model_text);

    if (snapshot.thinking.len > 0 and !std.mem.eql(u8, snapshot.thinking, "adaptive")) {
        append_part(buffer, &len, snapshot.thinking);
    }

    // The cost part is always there: "cost unknown" when nothing is known
    // (src/agent/subagent_stats.odin:284).
    var cost_buf: [TOKEN_BYTES_MAX]u8 = undefined;
    const kind: CostKind = if (snapshot.cost_kind != .unknown)
        snapshot.cost_kind
    else if (snapshot.cost > 0)
        .reported
    else
        .unknown;
    append_part(buffer, &len, cost_text(kind, snapshot.cost, &cost_buf));

    if (snapshot.ctx_window > 0 and snapshot.ctx_tokens > 0) {
        var ctx_buf: [TOKEN_BYTES_MAX]u8 = undefined;
        const pct: f64 = @as(f64, @floatFromInt(snapshot.ctx_tokens)) /
            @as(f64, @floatFromInt(snapshot.ctx_window)) * 100.0;
        const ctx_text = std.mem.print(&ctx_buf, "ctx {d:.0}%", .{pct}) catch "";
        append_part(buffer, &len, ctx_text);
    }

    var in_buf: [TOKEN_BYTES_MAX]u8 = undefined;
    var out_buf: [TOKEN_BYTES_MAX]u8 = undefined;
    var tok_buf: [2 * TOKEN_BYTES_MAX + 16]u8 = undefined;
    if (snapshot.input > 0 and snapshot.output > 0) {
        const tok = std.mem.print(&tok_buf, "{s} in / {s} out", .{
            fmt_tokens(snapshot.input, &in_buf),
            fmt_tokens(snapshot.output, &out_buf),
        }) catch "";
        append_part(buffer, &len, tok);
    } else if (snapshot.input > 0) {
        const in_s = fmt_tokens(snapshot.input, &in_buf);
        const tok = std.mem.print(&tok_buf, "{s} in", .{in_s}) catch "";
        append_part(buffer, &len, tok);
    } else if (snapshot.output > 0) {
        const out_s = fmt_tokens(snapshot.output, &out_buf);
        const tok = std.mem.print(&tok_buf, "{s} out", .{out_s}) catch "";
        append_part(buffer, &len, tok);
    }
    return buffer[0..len];
}

/// Compare visible subagent metrics to decide whether cards/status rows changed.
pub fn subagent_stats_same(a: Snapshot, b: Snapshot) bool {
    return std.mem.eql(u8, a.model, b.model) and
        std.mem.eql(u8, a.thinking, b.thinking) and
        a.input == b.input and
        a.output == b.output and
        a.cost == b.cost and
        a.ctx_tokens == b.ctx_tokens and
        a.ctx_window == b.ctx_window;
}

/// Entry in a model catalog consulted by `model_window`.
pub const ModelEntry = struct {
    provider: []const u8,
    id: []const u8,
    ctx_window: i64,
};

/// Built-in fallback windows for known models when no live catalog lists them.
const BUILTIN_WINDOWS = [_]ModelEntry{
    .{ .provider = "anthropic", .id = "claude-opus-5-6", .ctx_window = 1_000_000 },
    .{ .provider = "anthropic", .id = "claude-opus-5-5", .ctx_window = 200_000 },
    .{ .provider = "anthropic", .id = "claude-sonnet-5-5", .ctx_window = 200_000 },
    .{ .provider = "anthropic", .id = "claude-haiku-5-5", .ctx_window = 200_000 },
    .{ .provider = "anthropic", .id = "claude-fable-5-1", .ctx_window = 200_000 },
    .{ .provider = "anthropic", .id = "claude-opus-4-6", .ctx_window = 1_000_000 },
    .{ .provider = "anthropic", .id = "claude-sonnet-4-6", .ctx_window = 1_000_000 },
    .{ .provider = "anthropic", .id = "claude-opus-4-5", .ctx_window = 200_000 },
    .{ .provider = "anthropic", .id = "claude-sonnet-4-5", .ctx_window = 200_000 },
    .{ .provider = "anthropic", .id = "claude-haiku-4-5", .ctx_window = 200_000 },
    .{ .provider = "openai-codex", .id = "gpt-6-luna", .ctx_window = 272_000 },
    .{ .provider = "openai-codex", .id = "gpt-6.1-sol", .ctx_window = 272_000 },
    .{ .provider = "openai-codex", .id = "gpt-6.1-terra", .ctx_window = 272_000 },
    .{ .provider = "openai-codex", .id = "gpt-6-astra", .ctx_window = 272_000 },
    .{ .provider = "openai-chatgpt", .id = "gpt-6.2-astra", .ctx_window = 272_000 },
};

const BuiltinProvider = enum {
    anthropic,
    claude,
    @"claude-code",
    @"claude-subscription",
};

/// Find a model's positive context window by exact provider and model ID inside one catalog.
pub fn find_model_window(models: []const ModelEntry, provider: []const u8, id: []const u8) i64 {
    for (models) |m| {
        const same_prov = std.mem.eql(u8, m.provider, provider);
        if (m.ctx_window > 0 and same_prov and std.mem.eql(u8, m.id, id)) {
            return m.ctx_window;
        }
    }
    return 0;
}

/// Look up the context window of `"provider/id[:effort]"` across caller catalogs, then built-ins.
pub fn model_window(catalogs: []const []const ModelEntry, model: []const u8) i64 {
    const slash = std.mem.indexOfScalar(u8, model, '/') orelse return 0;
    const provider = model[0..slash];
    const id = strip_effort_suffix(model[slash + 1 ..]);
    if (provider.len == 0 or id.len == 0) return 0;
    for (catalogs) |catalog| {
        const n = find_model_window(catalog, provider, id);
        if (n > 0) return n;
    }
    if (std.meta.stringToEnum(BuiltinProvider, provider)) |builtin_provider| {
        switch (builtin_provider) {
            .anthropic => return find_model_window(&BUILTIN_WINDOWS, "anthropic", id),
            .claude => {
                const n = find_model_window(&BUILTIN_WINDOWS, "anthropic", id);
                return if (n > 0) n else 200_000;
            },
            .@"claude-code", .@"claude-subscription" => {
                return find_model_window(&BUILTIN_WINDOWS, "anthropic", id);
            },
        }
    }
    return find_model_window(&BUILTIN_WINDOWS, provider, id);
}
const testing = std.testing;

// reference: src/gui/app_subagent_activity.odin:26
test "subagent_footer_activity: reports live model work only for running eligible Ymir subagents" {
    var buf: [STATUS_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings("Thinking", subagent_footer_activity(.{
        .kind = .ymir,
        .state = .running,
        .activity = .thinking,
    }, &buf));
    try testing.expectEqualStrings("Working", subagent_footer_activity(.{
        .kind = .ymir,
        .state = .running,
        .activity = .writing,
    }, &buf));
    try testing.expectEqualStrings("Working", subagent_footer_activity(.{
        .kind = .ymir,
        .state = .running,
        .activity = .tool,
    }, &buf));
    try testing.expectEqualStrings("Requesting", subagent_footer_activity(.{
        .kind = .ymir,
        .state = .running,
        .activity = .requesting,
    }, &buf));
    try testing.expectEqualStrings("Waiting for approval", subagent_footer_activity(.{
        .kind = .ymir,
        .state = .running,
        .activity = .approval,
    }, &buf));
    try testing.expectEqualStrings("Retrying", subagent_footer_activity(.{
        .kind = .ymir,
        .state = .running,
        .activity = .retry,
    }, &buf));
    // Terminal, sleeping, queued, cleanup, needs_you, non-Ymir and unknown phases clear it.
    try testing.expectEqualStrings("", subagent_footer_activity(.{
        .kind = .ymir,
        .state = .running,
        .activity = .unknown,
    }, &buf));
    try testing.expectEqualStrings("", subagent_footer_activity(.{
        .kind = .subagent,
        .state = .running,
        .activity = .thinking,
    }, &buf));
    try testing.expectEqualStrings("", subagent_footer_activity(.{
        .kind = .ymir,
        .state = .done,
        .activity = .thinking,
    }, &buf));
    try testing.expectEqualStrings("", subagent_footer_activity(.{
        .kind = .ymir,
        .state = .running,
        .needs_you = true,
        .activity = .thinking,
    }, &buf));
    try testing.expectEqualStrings("", subagent_footer_activity(.{
        .kind = .ymir,
        .state = .running,
        .cleanup = .active,
        .activity = .thinking,
    }, &buf));
}

// reference: src/gui/app_subagent_activity.odin:38
test "subagent_activity_text: lifecycle overrides outrank observed activity phase" {
    var buf: [STATUS_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings("Cleaning up", subagent_activity_text(.{
        .state = .running,
        .cleanup = .active,
        .activity = .thinking,
    }, &buf));
    try testing.expectEqualStrings("Cleanup pending", subagent_activity_text(.{
        .state = .running,
        .cleanup = .waiting,
        .activity = .thinking,
    }, &buf));
    try testing.expectEqualStrings("Paused (app quit)", subagent_activity_text(.{
        .state = .running,
        .paused = true,
        .activity = .writing,
    }, &buf));
    try testing.expectEqualStrings("Waiting", subagent_activity_text(.{
        .state = .queued,
        .activity = .thinking,
    }, &buf));
    try testing.expectEqualStrings("Running tool", subagent_activity_text(.{
        .state = .running,
        .activity = .tool,
    }, &buf));
    try testing.expectEqualStrings("Running", subagent_activity_text(.{
        .state = .running,
        .activity = .unknown,
    }, &buf));
    try testing.expectEqualStrings("Failed · Provider failed", subagent_activity_text(.{
        .state = .failed,
        .reason = .provider,
        .activity = .tool,
    }, &buf));
}

// no reference test: lesson 206 (sidebar-role-icons), user decisions 2026-12-04.
test "subagent role icon: each role has its own shape" {
    try testing.expectEqual(Icon.diamond, subagent_role_icon(.orchestrator, .unknown));
    try testing.expectEqual(Icon.diamond, subagent_role_icon(.orchestrator, .unknown));
    try testing.expectEqual(Icon.layers_2, subagent_role_icon(.workflow, .unknown));
    try testing.expectEqual(Icon.square, subagent_role_icon(.subagent, .unknown));
    try testing.expectEqual(Icon.square, subagent_role_icon(.unknown, .unknown));
    try testing.expectEqual(Icon.square, subagent_role_icon(.subagent, .scout));
    try testing.expectEqual(Icon.circle, subagent_role_icon(.subagent, .review));
    try testing.expectEqual(Icon.triangle, subagent_role_icon(.oracle, .unknown));
}

test "subagent metadata label: display role once and specialty only when informative" {
    var buf: [METADATA_BYTES_MAX]u8 = undefined;
    try testing.expectEqual(SubagentRole.subagent, SubagentRole.parse("subagent"));
    try testing.expectEqual(SubagentRole.subagent, SubagentRole.parse("subagent"));
    try testing.expectEqualStrings("subagent", SubagentRole.subagent.tag());
    try testing.expectEqualStrings("Subagent", subagent_metadata_label(.{
        .role = .subagent,
        .agent = "subagent",
    }, &buf));
    try testing.expectEqualStrings("Orchestrator", subagent_metadata_label(.{
        .role = .orchestrator,
        .agent = "orchestrator",
    }, &buf));
    try testing.expectEqualStrings("Reviewer", subagent_metadata_label(.{
        .role = .subagent,
        .specialty = .review,
        .agent = "reviewer",
    }, &buf));
    try testing.expectEqual(SubagentRole.workflow, SubagentRole.parse("workflow"));
    try testing.expectEqualStrings("workflow", SubagentRole.workflow.tag());
    try testing.expectEqualStrings("Workflow", subagent_metadata_label(.{
        .role = .workflow,
        .agent = "workflow",
    }, &buf));
    try testing.expectEqualStrings("Workflow", subagent_metadata_label(.{
        .role = .unknown,
        .agent = "workflow",
    }, &buf));
    try testing.expectEqualStrings("Oracle", subagent_metadata_label(.{
        .role = .oracle,
        .agent = "oracle",
    }, &buf));
    try testing.expectEqualStrings("Subagent · scout", subagent_metadata_label(.{
        .role = .subagent,
        .specialty = .scout,
        .agent = "subagent",
    }, &buf));
    try testing.expectEqualStrings("Subagent", subagent_metadata_label(.{
        .role = .unknown,
        .agent = "subagent",
    }, &buf));
    try testing.expectEqualStrings("Subagent", subagent_metadata_label(.{
        .role = .unknown,
        .agent = "subagent",
    }, &buf));
    try testing.expectEqualStrings("Orchestrator", subagent_metadata_label(.{
        .role = .unknown,
        .agent = "orchestrator",
    }, &buf));
    try testing.expectEqualStrings("Reviewer", subagent_metadata_label(.{
        .role = .unknown,
        .agent = "reviewer",
    }, &buf));
    try testing.expectEqualStrings("Subagent", subagent_metadata_label(.{
        .role = .unknown,
        .agent = "",
    }, &buf));
}

test "derived display title: normalizes codes, reviews, long names and fallbacks" {
    var buf: [DISPLAY_TITLE_BUF_MAX]u8 = undefined;

    // Explicit validated display_title always wins.
    try testing.expectEqualStrings("Review the doorbell", derived_display_title(.{
        .role = .subagent,
        .specialty = .review,
        .display_title = "Review the doorbell",
        .name = "doorbell-review",
        .target_title = "Build the doorbell",
    }, &buf));

    // Short code forms normalize ":" and "-" to space; non-codes stay untouched.
    try testing.expectEqualStrings("NM subagent display names", derived_display_title(.{
        .name = "NM subagent display names",
    }, &buf));
    try testing.expectEqualStrings("DX diff budgets", derived_display_title(.{
        .name = "DX: diff budgets",
    }, &buf));
    try testing.expectEqualStrings("K24 elements API gaps", derived_display_title(.{
        .name = "K24-elements API gaps",
    }, &buf));
    try testing.expectEqualStrings("U2b settings caret", derived_display_title(.{
        .name = "  U2b:\t settings\ncaret  ",
    }, &buf));
    try testing.expectEqualStrings("subagent: Waiting", derived_display_title(.{
        .name = "subagent: Waiting",
    }, &buf));
    try testing.expectEqualStrings("entry-store", derived_display_title(.{
        .name = "entry-store",
    }, &buf));

    // Reviewer of a coded target derives "review of <CODE>" or "review of <CODE> · <topic>".
    try testing.expectEqualStrings("review of DX", derived_display_title(.{
        .role = .subagent,
        .specialty = .review,
        .name = "",
        .target_title = "DX: diff budgets and width",
    }, &buf));
    try testing.expectEqualStrings("review of DX", derived_display_title(.{
        .role = .subagent,
        .specialty = .review,
        .name = "DX review",
        .target_title = "DX diff budgets",
    }, &buf));
    try testing.expectEqualStrings("review of DX", derived_display_title(.{
        .role = .subagent,
        .specialty = .review,
        .name = "DX-review",
        .target_title = "DX diff budgets",
    }, &buf));
    try testing.expectEqualStrings("review of DX", derived_display_title(.{
        .role = .subagent,
        .specialty = .review,
        .name = "review of DX",
        .target_title = "DX diff budgets",
    }, &buf));
    try testing.expectEqualStrings("review of DX · sandbox", derived_display_title(.{
        .role = .subagent,
        .specialty = .review,
        .name = "DX sandbox review",
        .target_title = "DX diff budgets",
    }, &buf));
    try testing.expectEqualStrings("re-review of WE2", derived_display_title(.{
        .role = .subagent,
        .specialty = .review,
        .name = "WE2 re-review",
        .target_title = "WE2 purge",
    }, &buf));
    try testing.expectEqualStrings("re-review of WE2 · purge", derived_display_title(.{
        .role = .subagent,
        .specialty = .review,
        .name = "WE2 purge re-review",
        .target_title = "WE2 purge",
    }, &buf));

    // Reviewer of a codeless target uses the target's short name.
    try testing.expectEqualStrings("review of doorbell", derived_display_title(.{
        .role = .subagent,
        .specialty = .review,
        .name = "doorbell-review",
        .target_title = "doorbell",
    }, &buf));
    try testing.expectEqualStrings("re-review of doorbell", derived_display_title(.{
        .role = .subagent,
        .specialty = .review,
        .name = "doorbell-rereview",
        .target_title = "doorbell",
    }, &buf));

    // Long name clips cleanly to DISPLAY_TITLE_BYTES_MAX + ellipsis.
    const long_in = "K24: elements API gaps (dashed border, tab shapes, child_offset scroll," ++
        " paint_inset_y/fill_alpha_max) and their old boxes";
    const long_out = derived_display_title(.{ .name = long_in }, &buf);
    try testing.expect(std.mem.startsWith(u8, long_out, "K24 elements API gaps "));
    try testing.expect(std.mem.endsWith(u8, long_out, "…"));
    try testing.expect(long_out.len <= DISPLAY_TITLE_BUF_MAX);

    // Role-aware empty fallbacks and plan step fallback.
    try testing.expectEqualStrings("Orchestrator", derived_display_title(.{
        .role = .orchestrator,
    }, &buf));
    try testing.expectEqualStrings("Oracle", derived_display_title(.{
        .role = .oracle,
    }, &buf));
    try testing.expectEqualStrings("Reviewer", derived_display_title(.{
        .role = .subagent,
        .specialty = .review,
    }, &buf));
    try testing.expectEqualStrings("P7 step 2", derived_display_title(.{
        .plan_label = "P7 step 2",
    }, &buf));
    try testing.expectEqualStrings("Unnamed subagent", derived_display_title(.{}, &buf));
}

// no reference test: lesson 205 (sidebar-role-icons), user decision 2026-12-04.
test "subagent now: a tool's JSON arguments show as their command, never as JSON" {
    var buffers: NowBuffers = .{};
    const running: Snapshot = .{ .state = .running, .activity = .tool };
    const bash = subagent_now(.{
        .snapshot = running,
        .tool_call = "{\"command\":\"zig build test -Dfilter=sidebar: 2>&1\",\"timeout\":900}",
        .tool_elapsed_s = 73,
    }, &buffers);
    try testing.expectEqualStrings("73s · zig build test -Dfilter=sidebar: 2>&1", bash.line);
    // The host cuts the call at 120 bytes: a cut value ends in "…".
    const cut = subagent_now(.{
        .snapshot = running,
        .tool_call = "{\"command\":\"zig buil",
        .tool_elapsed_s = 73,
    }, &buffers);
    try testing.expectEqualStrings("73s · zig buil…", cut.line);
    // Escapes decode; a second line does not show.
    const escaped = subagent_now(.{
        .snapshot = running,
        .tool_call = "{\"command\":\"echo \\\"hi\\\"\\nls\"}",
        .tool_elapsed_s = 1,
    }, &buffers);
    try testing.expectEqualStrings("1s · echo \"hi\"…", escaped.line);
    const read = subagent_now(.{
        .snapshot = running,
        .tool_call = "{\"path\":\"ui/app/sidebar.zig\",\"offset\":10}",
        .tool_elapsed_s = 2,
    }, &buffers);
    try testing.expectEqualStrings("2s · ui/app/sidebar.zig", read.line);
    // No known key: the tool's arguments do not show.
    const unknown = subagent_now(.{
        .snapshot = running,
        .tool_call = "{\"ids\":[1,2]}",
        .tool_elapsed_s = 3,
    }, &buffers);
    try testing.expectEqualStrings("3s · Running tool", unknown.line);
    // A plain command line and a tool's name show as they are.
    const plain = subagent_now(.{
        .snapshot = running,
        .tool_call = "zig build",
        .tool_elapsed_s = 4,
    }, &buffers);
    try testing.expectEqualStrings("4s · zig build", plain.line);
}

// reference: src/gui/app_subagent_activity.odin:62
test "subagent_footer_slots: centers activity symmetrically and clamps to 40%" {
    const row: Rect = .{ .x = 10, .y = 0, .width = 400, .height = 24 };
    const slots = subagent_footer_slots(row, 80, 1);
    try testing.expectEqual(@as(f32, 80), slots.activity.width);
    try testing.expectEqual(@as(f32, 170), slots.activity.x);
    try testing.expectEqual(@as(f32, 152), slots.usage.width);
    try testing.expectEqual(@as(f32, 152), slots.model.width);

    const wide = subagent_footer_slots(row, 300, 1);
    try testing.expectEqual(@as(f32, 160), wide.activity.width);
    try testing.expectEqual(wide.usage.width, wide.model.width);
}

// reference: src/gui/app_subagents.odin:301
test "subagent_reason_text and subagent_status_text: format every reason and cleanup combination" {
    var buf: [STATUS_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings("No report", subagent_reason_text(.no_report));
    try testing.expectEqualStrings("Asked to report", subagent_reason_text(.report_nudge));
    try testing.expectEqualStrings("Waiting for a lock", subagent_reason_text(.waiting_lock));
    try testing.expectEqualStrings("Retrying", subagent_reason_text(.retrying_provider));
    try testing.expectEqualStrings("Stalled", subagent_reason_text(.stalled));
    try testing.expectEqualStrings("Needs an answer", subagent_reason_text(.needs_answer));
    try testing.expectEqualStrings("Reported blocked", subagent_reason_text(.reported_blocked));
    try testing.expectEqualStrings("Provider failed", subagent_reason_text(.provider));
    try testing.expectEqualStrings("Limit reached", subagent_reason_text(.limit));

    try testing.expectEqualStrings("Done · No report", subagent_status_text(.{
        .state = .done,
        .reason = .no_report,
    }, &buf));
    try testing.expectEqualStrings("Done · Cleaning up", subagent_status_text(.{
        .state = .done,
        .reason = .no_report,
        .cleanup = .active,
    }, &buf));
    try testing.expectEqualStrings(
        "Done · Cleanup pending · Awaiting cleanup",
        subagent_status_text(.{
            .state = .done,
            .cleanup = .waiting,
            .needs_you = true,
        }, &buf),
    );
    try testing.expectEqualStrings("Paused (app quit) · Stalled", subagent_status_text(.{
        .state = .running,
        .paused = true,
        .reason = .stalled,
    }, &buf));
}

// reference: src/gui/app_subagents.odin:269
test "subagent_stats_same and model_window: detect metric changes and resolve context windows" {
    const a: Snapshot = .{
        .model = "anthropic/claude-opus-5-5",
        .thinking = "high",
        .input = 12_000,
        .output = 1_100,
        .cost = 0.42,
        .ctx_tokens = 76_000,
        .ctx_window = 200_000,
    };
    var b = a;
    try testing.expect(subagent_stats_same(a, b));
    b.output = 1_200;
    try testing.expect(!subagent_stats_same(a, b));

    const custom = [_]ModelEntry{
        .{ .provider = "acme", .id = "fast-1", .ctx_window = 128_000 },
    };
    const catalogs = [_][]const ModelEntry{&custom};
    try testing.expectEqual(@as(i64, 128_000), model_window(&catalogs, "acme/fast-1"));
    try testing.expectEqual(
        @as(i64, 200_000),
        model_window(&catalogs, "anthropic/claude-opus-5-5"),
    );
    try testing.expectEqual(@as(i64, 200_000), model_window(&catalogs, "claude/anything"));
    try testing.expectEqual(@as(i64, 0), model_window(&catalogs, "no-slash"));
}

// reference: src/agent/subagent_stats_test.odin:275
test "subagent_stats_line: formats model, cost, context percentage and tokens" {
    var buf: [STATS_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings(
        "claude-opus-4-1 · reported $0.42 · ctx 38% · 12k in / 1.1k out",
        subagent_stats_line(.{
            .model = "anthropic/claude-opus-4-1",
            .cost = 0.42,
            .cost_kind = .reported,
            .ctx_tokens = 38_000,
            .ctx_window = 100_000,
            .input = 12_000,
            .output = 1_100,
        }, &buf),
    );
    try testing.expectEqualStrings(
        "default · cost unknown · 12k in / 1.1k out",
        subagent_stats_line(.{
            .kind = .ymir,
            .input = 12_000,
            .output = 1_100,
        }, &buf),
    );
    try testing.expectEqualStrings(
        "estimated $0.30 · ctx 25% · 1k in / 50 out",
        subagent_stats_line(.{
            .kind = .subagent,
            .cost = 0.30,
            .cost_kind = .estimated,
            .ctx_tokens = 25_000,
            .ctx_window = 100_000,
            .input = 1_000,
            .output = 50,
        }, &buf),
    );
    // reference: src/agent/subagent_stats_test.odin:301-303 (another kind, no usage).
    try testing.expectEqualStrings(
        "cost unknown",
        subagent_stats_line(.{ .kind = .subagent }, &buf),
    );
}

// reference: src/gui/app_statusrow_cost_test.odin:40
test "subagent status tip: context, tokens, then the cost's total and its split" {
    var buf: [TIP_BYTES_MAX]u8 = undefined;
    var snapshot: Snapshot = .{
        .input = 1000,
        .output = 50,
        .ctx_tokens = 500,
        .ctx_window = 2000,
        .cost = 0.3,
        .cost_kind = .estimated,
        .input_usd = 0.1,
        .output_usd = 0.2,
    };
    try testing.expectEqualStrings("Context: 500 / 2000\nTokens: 1050\n" ++
        "Input: 1000 · Output: 50\n" ++
        "Answer cost: estimated $0.30 (excludes summaries and keepwarm)\n" ++
        "input $0.10 · output $0.20", subagent_status_tip(snapshot, &buf));
    // No split saved (older answers): the total only.
    snapshot.output_usd = 0;
    try testing.expect(std.mem.find(u8, subagent_status_tip(snapshot, &buf), "input $") == null);
}

test "subagent_stats: short_model_name strips effort suffix, model_window resolves Claude 4.5/4.6" {
    try testing.expectEqualStrings(
        "claude-sonnet-4-6",
        short_model_name("claude-subscription/claude-sonnet-4-6:high"),
    );
    try testing.expectEqualStrings(
        "claude-haiku-4-5",
        short_model_name("claude-subscription/claude-haiku-4-5"),
    );
    // Non-effort colon tags (e.g. Ollama quantization) are preserved.
    try testing.expectEqualStrings(
        "qwen2.5-coder:7b",
        short_model_name("ollama/qwen2.5-coder:7b"),
    );
    try testing.expectEqual(
        @as(i64, 1_000_000),
        model_window(&.{}, "claude-subscription/claude-sonnet-4-6:high"),
    );
    try testing.expectEqual(
        @as(i64, 200_000),
        model_window(&.{}, "claude-subscription/claude-haiku-4-5"),
    );
    var buf: [STATS_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings(
        "claude-sonnet-4-6 · reported $0.42 · ctx 8% · 12k in / 1.1k out",
        subagent_stats_line(.{
            .model = "claude-subscription/claude-sonnet-4-6:high",
            .cost = 0.42,
            .cost_kind = .reported,
            .ctx_tokens = 76_000,
            .ctx_window = model_window(&.{}, "claude-subscription/claude-sonnet-4-6:high"),
            .input = 12_345,
            .output = 1_100,
        }, &buf),
    );
}
