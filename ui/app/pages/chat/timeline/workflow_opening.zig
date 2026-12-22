//! Pinned workflow opening block rendered above the timeline in a workflow subagent view.
//! Shows the workflow header (icon, title, settled/total member counter, status badge),
//! named phase groups with clickable member rows, and a collapsible workflow script preview.

const std = @import("std");
const titan = @import("titan");
const elements = titan.elements;
const div = elements.div;
const kit = titan.components;
const client = @import("ymir_client");
const subagent_tabs = @import("../subagents/subagent_tabs.zig");
const subagent_activity = @import("../subagents/subagent_activity.zig");
const turn_fold = @import("turn_fold.zig");

const Context = titan.Context;
const ColorToken = titan.command.ColorToken;
const DrawError = titan.context.Error;
const Tone = titan.badges.Tone;
const Tabs = subagent_tabs.Tabs;
const Meta = subagent_tabs.Meta;
const SubagentState = subagent_tabs.State;
const Timeline = client.timeline.Timeline;
const SUBAGENTS_MAX = subagent_tabs.SUBAGENTS_MAX;
const PHASES_MAX: u32 = 64;
const PHASE_MEMBERS_MAX: u32 = 64;
const ID_MAX = client.client.SESSION_ID_BYTES_MAX;

/// Fold threshold for the workflow script preview.
pub const SCRIPT_FOLD_LINES: usize = 6;
pub const SCRIPT_FOLD_BYTES: usize = 320;
const SCRIPT_EXPANDED_LINES_MAX: usize = 64;
pub const DETAIL_BYTES_MAX: usize = 120;

/// Per-workflow UI state held on `App`.
pub const State = struct {
    /// Last measured block height in pixels (or cells); null until measured.
    height: ?f32 = null,
    /// Last measured natural content height of the card body.
    content_height: ?f32 = null,
    /// Run id for which `script_expanded` applies.
    expanded_run_id: [ID_MAX]u8 = undefined,
    expanded_run_len: u8 = 0,
    script_expanded: bool = false,

    pub fn is_script_expanded(self: *const State, run_id: []const u8) bool {
        if (!self.script_expanded) return false;
        return std.mem.eql(u8, self.expanded_run_id[0..self.expanded_run_len], run_id);
    }

    pub fn toggle_script(self: *State, run_id: []const u8) void {
        if (std.mem.eql(u8, self.expanded_run_id[0..self.expanded_run_len], run_id)) {
            self.script_expanded = !self.script_expanded;
            return;
        }
        const n = @min(run_id.len, self.expanded_run_id.len);
        @memcpy(self.expanded_run_id[0..n], run_id[0..n]);
        self.expanded_run_len = @intCast(n);
        self.script_expanded = true;
    }

    pub fn reset_if_different(self: *State, run_id: []const u8) void {
        if (self.expanded_run_len == 0) return;
        if (!std.mem.eql(u8, self.expanded_run_id[0..self.expanded_run_len], run_id)) {
            self.expanded_run_len = 0;
            self.script_expanded = false;
            self.content_height = null;
        }
    }
};

/// Result of drawing the opening block for one frame.
pub const Action = union(enum) {
    none,
    open_member: u32,
};

/// Whether a subagent represents a workflow run.
pub fn is_workflow(meta: *const Meta) bool {
    return meta.role == .workflow or meta.has_workflow;
}

/// Whether a member subagent has reached a settled terminal state.
pub fn is_settled(state: SubagentState) bool {
    return switch (state) {
        .done, .failed, .cancelled, .died => true,
        .queued, .running, .sleeping => false,
    };
}

/// A named phase group preserving discovery order.
pub const PhaseGroup = struct {
    title: []const u8 = "",
    members: [PHASE_MEMBERS_MAX]u32 = undefined,
    count: u32 = 0,
    settled: u32 = 0,

    pub fn slice(self: *const PhaseGroup) []const u32 {
        return self.members[0..self.count];
    }
};

/// Collected workflow members grouped into named phases and an unphased group.
pub const Summary = struct {
    phases: [PHASES_MAX]PhaseGroup = undefined,
    phase_count: u32 = 0,
    unphased: [PHASE_MEMBERS_MAX]u32 = undefined,
    unphased_count: u32 = 0,
    unphased_settled: u32 = 0,
    total: u32 = 0,
    settled: u32 = 0,

    pub fn phase_slice(self: *const Summary) []const PhaseGroup {
        return self.phases[0..self.phase_count];
    }

    pub fn unphased_slice(self: *const Summary) []const u32 {
        return self.unphased[0..self.unphased_count];
    }
};

/// Collect all subagents whose parent chain leads to `workflow_index`, grouped by phase.
pub fn collect_summary(tabs: *const Tabs, workflow_index: u32) Summary {
    var summary: Summary = .{};
    if (workflow_index >= tabs.count) return summary;
    const workflow_id = tabs.session_id(workflow_index);
    const n: u32 = @min(tabs.count, SUBAGENTS_MAX);

    for (0..n) |i| {
        const idx: u32 = @intCast(i);
        if (idx == workflow_index) continue;
        if (!is_descendant_of(tabs, idx, workflow_id)) continue;

        const member_settled = is_settled(tabs.states[idx]);
        summary.total += 1;
        if (member_settled) summary.settled += 1;

        const phase_title = member_phase_title(&tabs.meta[idx]);
        if (phase_title.len == 0) {
            if (summary.unphased_count < PHASE_MEMBERS_MAX) {
                summary.unphased[summary.unphased_count] = idx;
                summary.unphased_count += 1;
            }
            if (member_settled) summary.unphased_settled += 1;
            continue;
        }

        var found: ?u32 = null;
        for (0..summary.phase_count) |p| {
            if (std.mem.eql(u8, summary.phases[p].title, phase_title)) {
                found = @intCast(p);
                break;
            }
        }
        const slot = found orelse blk: {
            if (summary.phase_count >= PHASES_MAX) continue;
            const p = summary.phase_count;
            summary.phases[p] = .{ .title = phase_title };
            summary.phase_count += 1;
            break :blk p;
        };
        const group = &summary.phases[slot];
        if (group.count < PHASE_MEMBERS_MAX) {
            group.members[group.count] = idx;
            group.count += 1;
        }
        if (member_settled) group.settled += 1;
    }
    return summary;
}

fn is_descendant_of(tabs: *const Tabs, start_index: u32, ancestor_id: []const u8) bool {
    var cursor = start_index;
    var hops: u32 = 0;
    while (hops < SUBAGENTS_MAX) : (hops += 1) {
        const parent = tabs.meta[cursor].parent_id.get();
        if (parent.len == 0) return false;
        if (std.mem.eql(u8, parent, ancestor_id)) return true;
        const parent_sub = tabs.find(parent) orelse return false;
        const next_idx = @backingInt(parent_sub);
        if (next_idx == cursor) return false;
        cursor = next_idx;
    }
    return false;
}

fn member_phase_title(meta: *const Meta) []const u8 {
    if (meta.phase_name.len > 0) return meta.phase_name.get();
    return meta.step_title.get();
}

/// Semantic workflow status label and badge tone.
pub const StatusBadge = struct {
    label: []const u8,
    tone: Tone,
    icon_color: ColorToken,
};

pub fn workflow_status_badge(meta: *const Meta, state: SubagentState) StatusBadge {
    if (state == .died) {
        return .{ .label = "Died", .tone = .danger, .icon_color = .danger };
    }
    if (state == .failed or meta.workflow_state == .failed) {
        return .{ .label = "Failed", .tone = .danger, .icon_color = .danger };
    }
    if (state == .cancelled) {
        return .{ .label = "Cancelled", .tone = .neutral, .icon_color = .muted };
    }
    if (state == .done or meta.workflow_state == .done) {
        return .{ .label = "Done", .tone = .success, .icon_color = .success };
    }
    if (meta.paused) {
        return .{ .label = "Paused", .tone = .warning, .icon_color = .warning };
    }
    if (state == .sleeping) {
        return .{ .label = "Waiting", .tone = .warning, .icon_color = .warning };
    }
    if (state == .queued or meta.workflow_state == .pending) {
        return .{ .label = "Queued", .tone = .neutral, .icon_color = .muted };
    }
    return .{ .label = "Running", .tone = .accent, .icon_color = .accent };
}

fn member_status_tone(state: SubagentState) Tone {
    return switch (state) {
        .running => .accent,
        .done => .success,
        .failed, .died => .danger,
        .sleeping => .warning,
        .queued, .cancelled => .neutral,
    };
}

fn member_icon_color(state: SubagentState) ColorToken {
    return switch (state) {
        .running => .accent,
        .done => .success,
        .failed, .died => .danger,
        .sleeping => .warning,
        .queued, .cancelled => .muted,
    };
}

/// Extract the workflow script from the opening user message in `timeline` (preferring an
/// enclosed fenced code block), falling back to `fallback_task`. When `timeline` is paginated
/// (`history_cursor() != null`), prefer a non-empty `fallback_task` over a later-page message.
pub fn extract_script(timeline: ?*const Timeline, fallback_task: []const u8) []const u8 {
    const trimmed_task = std.mem.trim(u8, fallback_task, " \t\r\n");
    if (timeline) |tl| {
        if (tl.history_cursor() == null or trimmed_task.len == 0) {
            const count = tl.row_count();
            for (0..count) |i| {
                const row = tl.row(@intCast(i));
                if (row.kind != .user_message) continue;
                const trimmed = std.mem.trim(u8, row.body, " \t\r\n");
                if (trimmed.len == 0) continue;
                if (extract_fenced_code(trimmed)) |code| return code;
                return trimmed;
            }
        }
    }
    if (trimmed_task.len == 0) return "";
    if (extract_fenced_code(trimmed_task)) |code| return code;
    return trimmed_task;
}

/// Extract the inner body of the first Markdown fenced code block (``` ... ```), if present.
pub fn extract_fenced_code(source: []const u8) ?[]const u8 {
    const open = std.mem.find(u8, source, "```") orelse return null;
    const after_ticks = open + 3;
    const nl = std.mem.findScalarPos(u8, source, after_ticks, '\n') orelse return null;
    const content_start = nl + 1;
    var cursor = content_start;
    while (cursor <= source.len) {
        const next_nl = std.mem.findScalarPos(u8, source, cursor, '\n') orelse source.len;
        const line = std.mem.trim(u8, source[cursor..next_nl], " \t\r");
        if (std.mem.startsWith(u8, line, "```")) {
            const inner = std.mem.trim(u8, source[content_start..cursor], "\r\n");
            return if (inner.len > 0) inner else null;
        }
        if (next_nl >= source.len) break;
        cursor = next_nl + 1;
    }
    return null;
}

/// Whether a script exceeds the inline preview threshold and should fold by default.
pub fn is_long_script(script: []const u8) bool {
    if (script.len > SCRIPT_FOLD_BYTES) return true;
    var lines: usize = 1;
    for (script) |ch| {
        if (ch == '\n') {
            lines += 1;
            if (lines > SCRIPT_FOLD_LINES) return true;
        }
    }
    return false;
}

/// Slice a script to at most `SCRIPT_FOLD_LINES` lines and `SCRIPT_FOLD_BYTES` bytes.
pub fn folded_script_preview(script: []const u8) []const u8 {
    const capped = titan.markdown.clip_utf8(script, SCRIPT_FOLD_BYTES);
    var lines: usize = 1;
    for (capped, 0..) |ch, i| {
        if (ch == '\n') {
            lines += 1;
            if (lines > SCRIPT_FOLD_LINES) {
                return std.mem.trimEnd(u8, capped[0..i], " \t\r");
            }
        }
    }
    return std.mem.trimEnd(u8, capped, " \t\r\n");
}

/// Format elapsed duration for a member subagent, or empty when `started_ms <= 0`.
pub fn format_elapsed(
    meta: *const Meta,
    state: SubagentState,
    wall_ms: i64,
    buffer: *[turn_fold.DURATION_BYTES_MAX]u8,
) []const u8 {
    if (meta.started_ms <= 0) return "";
    const end_ms = if (!state.is_live() and meta.ended_ms >= meta.started_ms)
        meta.ended_ms
    else
        wall_ms;
    const elapsed_ms = @max(0, end_ms - meta.started_ms);
    return turn_fold.format_duration(buffer, elapsed_ms);
}

/// Build the 1-line detail or error summary for a member row.
pub fn member_detail_line(
    meta: *const Meta,
    snap: subagent_activity.Snapshot,
    buffer: *[DETAIL_BYTES_MAX]u8,
) []const u8 {
    var status_buf: [subagent_activity.STATUS_BYTES_MAX]u8 = undefined;
    const raw: []const u8 = if (!snap.state.is_live()) blk: {
        if (meta.result.len > 0) break :blk meta.result.get();
        if (meta.task.len > 0) break :blk meta.task.get();
        break :blk "";
    } else blk: {
        if (snap.state == .running and meta.tool_call.len > 0) break :blk meta.tool_call.get();
        if (meta.held.len > 0) break :blk meta.held.get();
        if (meta.task.len > 0) break :blk meta.task.get();
        break :blk subagent_activity.subagent_status_text(snap, &status_buf);
    };
    return sanitize_single_line(raw, buffer);
}

pub fn sanitize_single_line(raw: []const u8, buffer: *[DETAIL_BYTES_MAX]u8) []const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return "";
    var scratch: [DETAIL_BYTES_MAX + 4]u8 = undefined;
    var out_len: usize = 0;
    var prev_space = false;
    for (trimmed) |ch| {
        if (out_len >= scratch.len) break;
        if (ch == '\r' or ch == '\n' or ch == '\t' or ch == ' ') {
            if (!prev_space and out_len > 0) {
                scratch[out_len] = ' ';
                out_len += 1;
                prev_space = true;
            }
            continue;
        }
        scratch[out_len] = ch;
        out_len += 1;
        prev_space = false;
    }
    const clipped = titan.markdown.clip_utf8(scratch[0..out_len], buffer.len);
    const final = std.mem.trimEnd(u8, clipped, " ");
    @memcpy(buffer[0..final.len], final);
    return buffer[0..final.len];
}

pub const DrawOptions = struct {
    tabs: *const Tabs,
    workflow_index: u32,
    workflow_title: []const u8,
    timeline: ?*const Timeline,
    wall_ms: i64,
    width: f32,
    max_height: f32,
    state: *State,
};

/// Render the pinned `WorkflowOpeningBlock` above the workflow timeline.
pub fn draw(ctx: *Context, opts: DrawOptions) DrawError!Action {
    if (opts.workflow_index >= opts.tabs.count) return .none;
    if (opts.max_height <= 0) {
        opts.state.height = null;
        opts.state.content_height = null;
        return .none;
    }
    const meta = &opts.tabs.meta[opts.workflow_index];
    const wf_state = opts.tabs.states[opts.workflow_index];
    const run_id = opts.tabs.session_id(opts.workflow_index);
    opts.state.reset_if_different(run_id);

    const summary = collect_summary(opts.tabs, opts.workflow_index);
    const badge = workflow_status_badge(meta, wf_state);
    const generic_title = opts.workflow_title.len == 0 or
        std.mem.eql(u8, opts.workflow_title, "Workflow") or
        std.mem.eql(u8, opts.workflow_title, "Unnamed subagent");
    const title = if (!generic_title)
        opts.workflow_title
    else if (meta.workflow_name.len > 0)
        meta.workflow_name.get()
    else if (opts.workflow_title.len > 0)
        opts.workflow_title
    else
        run_id;
    const script = extract_script(opts.timeline, meta.task.get());
    const script_long = script.len > 0 and is_long_script(script);
    const script_expanded = script_long and opts.state.is_script_expanded(run_id);

    const view_key = opts.tabs.view_keys[opts.workflow_index];
    const outer_id = try ctx.make_id(@src(), .{ .number = view_key });
    const scroll_id = try ctx.make_id(@src(), .{ .number = view_key });
    const content_id = try ctx.make_id(@src(), .{ .number = view_key });

    var action: Action = .none;
    var tree = elements.open(ctx);
    defer tree.close();

    var outer = try tree.begin(
        ctx,
        div().with_id(outer_id).tag("workflow_opening").flex_col()
            .w(.grow).max_w(opts.width).px(.toolbar_pad).pb(.xs),
    );
    defer outer.end(ctx);

    if (ctx.box_of(outer_id)) |box| {
        const last = opts.state.height orelse std.math.inf(f32);
        if (@abs(box.height - last) > 0.01) {
            opts.state.height = box.height;
            ctx.redo_frame(@src());
        }
    }
    if (ctx.box_of(content_id)) |cbox| {
        const last = opts.state.content_height orelse std.math.inf(f32);
        if (@abs(cbox.height - last) > 0.01) {
            opts.state.content_height = cbox.height;
            ctx.redo_frame(@src());
        }
    }

    const border_y = 2 * @as(f32, @floatFromInt(ctx.metrics.border(.thin)));
    const pad_y = 2 * ctx.metrics.gap(.sm) + border_y;
    const natural_h = (opts.state.content_height orelse 0) + pad_y;
    const needs_scroll = opts.max_height > 0 and natural_h > opts.max_height;
    const card_base = div().with_id(scroll_id).tag("workflow_opening_card").flex_col()
        .w(.grow).min_w(0).bg(.raised).border_1().rounded(.card).p(.sm);
    var card_frame = try outer.begin(
        ctx,
        if (needs_scroll)
            card_base.h(.{ .fixed = opts.max_height }).overflow_y_scroll()
        else
            card_base,
    );
    defer card_frame.end(ctx);

    var card = try card_frame.begin(
        ctx,
        div().with_id(content_id).flex_col().w(.grow).min_w(0).gap(.sm),
    );
    defer card.end(ctx);

    // Header: layers_2 icon + title + settled/total counter + status badge.
    {
        var header = try card.begin(
            ctx,
            div().at(@src()).tag("workflow_opening_header").w(.grow).items_center().gap(.sm),
        );
        defer header.end(ctx);

        try header.lower(ctx, kit.Icon.new(.layers_2).text_color(badge.icon_color));
        try header.lower(
            ctx,
            div().at(@src()).w(.grow).min_w(0).overflow_x_hidden().child(
                kit.Label.medium(title).tag("workflow_opening_title").whitespace_nowrap(),
            ),
        );
        if (summary.total > 0) {
            var count_buf: [32]u8 = undefined;
            const count_text = std.mem.print(
                &count_buf,
                "{d}/{d}",
                .{ summary.settled, summary.total },
            ) catch "";
            if (count_text.len > 0) {
                try header.lower(
                    ctx,
                    kit.Label.small(count_text).text_color(.muted)
                        .tag("workflow_opening_count").whitespace_nowrap(),
                );
            }
        }
        try header.lower(
            ctx,
            kit.Badge.new(badge.label, badge.tone).tag("workflow_opening_status"),
        );
    }

    // Named phases.
    for (summary.phase_slice(), 0..) |*phase, phase_idx| {
        const phase_act = try draw_phase_section(
            ctx,
            &card,
            opts.tabs,
            phase.title,
            phase.settled,
            phase.count,
            phase.slice(),
            opts.wall_ms,
            @intCast(phase_idx),
        );
        if (phase_act != .none and action == .none) action = phase_act;
    }

    // Unphased members (directly if no named phases exist, or under "Other" below named phases).
    if (summary.unphased_count > 0) {
        const unphased_title: []const u8 = if (summary.phase_count > 0) "Other" else "";
        const unphased_act = try draw_phase_section(
            ctx,
            &card,
            opts.tabs,
            unphased_title,
            summary.unphased_settled,
            summary.unphased_count,
            summary.unphased_slice(),
            opts.wall_ms,
            summary.phase_count,
        );
        if (unphased_act != .none and action == .none) action = unphased_act;
    }

    // Collapsible workflow script preview.
    if (script.len > 0) {
        try draw_script_preview(
            ctx,
            &card,
            script,
            script_long,
            script_expanded,
            run_id,
            opts.state,
        );
    }

    return action;
}

fn draw_phase_section(
    ctx: *Context,
    parent: *elements.Tree,
    tabs: *const Tabs,
    title: []const u8,
    settled: u32,
    total: u32,
    members: []const u32,
    wall_ms: i64,
    phase_idx: u32,
) DrawError!Action {
    var action: Action = .none;
    var sec_tag_buf: [32]u8 = undefined;
    const sec_tag = std.mem.print(&sec_tag_buf, "workflow_phase_{d}", .{phase_idx}) catch "";

    const sec_id = try ctx.make_id(@src(), .{ .number = phase_idx });
    var section = try parent.begin(
        ctx,
        div().with_id(sec_id).tag(sec_tag).flex_col().w(.grow).gap(.xs),
    );
    defer section.end(ctx);

    if (title.len > 0) {
        var hdr = try section.begin(
            ctx,
            div().at(@src()).w(.grow).items_center().gap(.sm).px(.xs),
        );
        defer hdr.end(ctx);

        try hdr.lower(
            ctx,
            kit.Label.small(title).key(1).text_color(.muted).whitespace_nowrap(),
        );
        var cnt_buf: [32]u8 = undefined;
        const cnt_text = std.mem.print(&cnt_buf, "{d}/{d}", .{ settled, total }) catch "";
        if (cnt_text.len > 0) {
            try hdr.lower(
                ctx,
                kit.Label.small(cnt_text).key(2).text_color(.faint).whitespace_nowrap(),
            );
        }
    }

    for (members) |member_idx| {
        if (try draw_member_row(ctx, &section, tabs, member_idx, wall_ms)) {
            if (action == .none) action = .{ .open_member = member_idx };
        }
    }
    return action;
}

fn draw_member_row(
    ctx: *Context,
    parent: *elements.Tree,
    tabs: *const Tabs,
    member_idx: u32,
    wall_ms: i64,
) DrawError!bool {
    const meta = &tabs.meta[member_idx];
    const state = tabs.states[member_idx];
    const snap = tabs.snapshot(member_idx);

    const row_id = try ctx.make_id(@src(), .{ .number = tabs.view_keys[member_idx] });
    const hit = try titan.element.interact(ctx, @src(), row_id, .{ .click = true });

    var tag_buf: [32]u8 = undefined;
    const row_tag = std.mem.print(&tag_buf, "workflow_member_{d}", .{member_idx}) catch "";

    var title_buf: [subagent_activity.DISPLAY_TITLE_BUF_MAX]u8 = undefined;
    const display_title = member_display_title(tabs, member_idx, &title_buf);

    var dur_buf: [turn_fold.DURATION_BYTES_MAX]u8 = undefined;
    const elapsed = format_elapsed(meta, state, wall_ms, &dur_buf);

    var detail_buf: [DETAIL_BYTES_MAX]u8 = undefined;
    const detail = member_detail_line(meta, snap, &detail_buf);

    const model_raw = meta.model.get();
    const model_text = if (model_raw.len > 0)
        subagent_activity.short_model_name(model_raw)
    else
        "";

    const role_icon = subagent_activity.subagent_role_icon(meta.role, meta.specialty);
    const icon_color = member_icon_color(state);
    const status_tone = member_status_tone(state);
    const failed = state == .failed or state == .died;

    const row_elem = div().with_id(row_id).tag(row_tag).flex_col().w(.grow)
        .px(.sm).py(.xs).rounded(.card).gap(.xs);
    var row = try parent.begin(
        ctx,
        if (hit.hovered) row_elem.bg(.hover) else row_elem.bg(.surface),
    );
    defer row.end(ctx);

    // Top line: role icon + status badge + member title + model + elapsed duration.
    {
        var top = try row.begin(
            ctx,
            div().at(@src()).w(.grow).items_center().gap(.sm),
        );
        defer top.end(ctx);

        try top.lower(ctx, kit.Icon.new(role_icon).key(1).text_color(icon_color));
        try top.lower(ctx, kit.Badge.new(state.caption(), status_tone).key(2));
        try top.lower(
            ctx,
            div().key(3).w(.grow).min_w(0).overflow_x_hidden().child(
                kit.Label.ui(display_title).key(1).whitespace_nowrap(),
            ),
        );
        if (model_text.len > 0) {
            try top.lower(
                ctx,
                kit.Label.small(model_text).key(4).text_color(.muted).whitespace_nowrap(),
            );
        }
        if (elapsed.len > 0) {
            try top.lower(
                ctx,
                kit.Label.small(elapsed).key(5).text_color(.faint).whitespace_nowrap(),
            );
        }
    }

    // Bottom 1-line detail / error.
    if (detail.len > 0) {
        const detail_color: ColorToken = if (failed) .danger else .muted;
        try row.lower(
            ctx,
            div().at(@src()).w(.grow).min_w(0).overflow_x_hidden().child(
                kit.Label.small(detail).key(1).text_color(detail_color).whitespace_nowrap(),
            ),
        );
    }

    return hit.clicked;
}

fn member_display_title(
    tabs: *const Tabs,
    index: u32,
    buffer: *[subagent_activity.DISPLAY_TITLE_BUF_MAX]u8,
) []const u8 {
    const meta = &tabs.meta[index];
    const identity = &tabs.identities[index];
    const display = identity.display[0..identity.display_len];
    const name = if (identity.name_len) |len| identity.name[0..len] else "";
    const derived = subagent_activity.derived_display_title(.{
        .role = meta.role,
        .specialty = meta.specialty,
        .display_title = display,
        .name = name,
        .plan_label = tabs.plan_labels[index][0..tabs.plan_lengths[index]],
        .target_title = "",
    }, buffer);
    if (derived.len > 0) return derived;
    return tabs.session_id(index);
}

fn draw_script_preview(
    ctx: *Context,
    parent: *elements.Tree,
    script: []const u8,
    script_long: bool,
    expanded: bool,
    run_id: []const u8,
    state: *State,
) DrawError!void {
    const shown = if (script_long and !expanded) folded_script_preview(script) else script;

    var box = try parent.begin(
        ctx,
        div().at(@src()).tag("workflow_script_preview").flex_col().w(.grow)
            .min_w(0).overflow_x_hidden()
            .bg(.surface).border_1().rounded(.card).p(.sm).gap(.xs),
    );
    defer box.end(ctx);

    if (script_long) {
        const toggle_label: []const u8 = if (expanded) "Show less" else "Show full script";
        var toggle_row = try box.begin(
            ctx,
            div().at(@src()).w(.grow).items_center().gap(.sm),
        );
        defer toggle_row.end(ctx);

        try toggle_row.lower(
            ctx,
            kit.Label.small("Workflow script").key(1).text_color(.faint).whitespace_nowrap(),
        );
        try toggle_row.lower(ctx, div().at(@src()).w(.grow));
        if (try titan.Button.draw(ctx, @src(), toggle_label, .{
            .tag = "workflow_script_toggle",
            .variant = .link,
            .size = .compact,
        })) {
            state.toggle_script(run_id);
            ctx.refresh(@src());
        }
    }

    var lines_it = std.mem.splitScalar(u8, shown, '\n');
    var line_no: u32 = 0;
    const max_lines: u32 = if (expanded) SCRIPT_EXPANDED_LINES_MAX else SCRIPT_FOLD_LINES;
    while (lines_it.next()) |line| {
        if (line_no >= max_lines) break;
        const clean = std.mem.trimEnd(u8, line, "\r");
        try box.lower(
            ctx,
            div().key(line_no + 10).w(.grow).min_w(0).overflow_x_hidden().child(
                kit.Label.mono(if (clean.len > 0) clean else " ")
                    .text_color(.muted)
                    .whitespace_nowrap(),
            ),
        );
        line_no += 1;
    }
}
