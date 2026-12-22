//! Session Profiler & Audit modal: computes a read-only snapshot from live session state
//! (`timeline`, `subagents`, `status`) and renders KPIs, a turn-range brush strip, zoomable
//! lane timeline with zone detail and context plot, per-tool and per-run statistics, and audit
//! findings.

const std = @import("std");
const ymir_client = @import("ymir_client");
const titan = @import("titan");
const status_file = @import("../../layouts/status/status.zig");
const subagent_tabs = @import("../../pages/chat/subagents/subagent_tabs.zig");
const subagent_activity = @import("../../pages/chat/subagents/subagent_activity.zig");

const Allocator = std.mem.Allocator;
const Timeline = ymir_client.timeline.Timeline;
const Context = titan.Context;
const Error = titan.context.Error;
const elements = titan.elements;
const div = elements.div;
const DialogHeader = titan.components.DialogHeader;
const Rule = titan.components.Rule;

pub const MODAL_MAX_W: f32 = 1040;
pub const MODAL_MAX_H: f32 = 720;
const SUMMARY_BYTES_MAX: usize = 160;
const REPEAT_READ_THRESHOLD: u32 = 3;
const ERROR_BURST_STREAK: u32 = 2;
const ERROR_BURST_TURN: u32 = 3;
const CONTEXT_SPIKE_TOKENS: i64 = 40_000;
const CONTEXT_HIGH_PCT: i64 = 85;

pub const Tab = enum(u8) {
    timeline,
    tools,
    runs,
    audit,

    pub fn label(self: Tab) []const u8 {
        return switch (self) {
            .timeline => "Timeline",
            .tools => "Tools",
            .runs => "Runs",
            .audit => "Audit",
        };
    }

    pub fn tag(self: Tab) []const u8 {
        return switch (self) {
            .timeline => "profiler_tab_timeline",
            .tools => "profiler_tab_tools",
            .runs => "profiler_tab_runs",
            .audit => "profiler_tab_audit",
        };
    }
};

pub const ToolSort = enum(u8) {
    calls,
    errors,
    share,
    name,

    pub fn label(self: ToolSort) []const u8 {
        return switch (self) {
            .calls => "Calls",
            .errors => "Errors",
            .share => "Share",
            .name => "Name",
        };
    }

    pub fn tag(self: ToolSort) []const u8 {
        return switch (self) {
            .calls => "profiler_sort_calls",
            .errors => "profiler_sort_errors",
            .share => "profiler_sort_share",
            .name => "profiler_sort_name",
        };
    }
};

pub const ZoneKind = enum(u8) {
    turn,
    tool,
    command,
    plan,
    compaction,
    subagent,
    notice,

    pub fn label(self: ZoneKind) []const u8 {
        return switch (self) {
            .turn => "Turn",
            .tool => "Tool",
            .command => "Command",
            .plan => "Plan",
            .compaction => "Compaction",
            .subagent => "Subagent",
            .notice => "Notice",
        };
    }

    pub fn fill(self: ZoneKind, status: ZoneStatus) titan.command.ColorToken {
        if (status == .failed) return .danger;
        if (status == .running) return .warning;
        return switch (self) {
            .turn => .raised,
            .tool => .accent,
            .command => .selection,
            .plan => .success,
            .compaction => .warning,
            .subagent => .accent,
            .notice => .danger,
        };
    }
};

pub const ZoneStatus = enum(u8) {
    ok,
    running,
    failed,

    pub fn label(self: ZoneStatus) []const u8 {
        return switch (self) {
            .ok => "OK",
            .running => "Running",
            .failed => "Failed",
        };
    }

    pub fn color(self: ZoneStatus) titan.command.ColorToken {
        return switch (self) {
            .ok => .success,
            .running => .warning,
            .failed => .danger,
        };
    }
};

pub const AuditSeverity = enum(u8) { warn, err };

pub const AuditKind = enum(u8) {
    repeat_read,
    error_burst,
    context_spike,
    zero_progress,

    pub fn label(self: AuditKind) []const u8 {
        return switch (self) {
            .repeat_read => "Repeated read",
            .error_burst => "Error burst",
            .context_spike => "Context spike",
            .zero_progress => "Zero-progress turn",
        };
    }
};

pub const TurnPoint = struct {
    turn_index: u32,
    turn_id: []const u8,
    tool_count: u32 = 0,
    error_count: u32 = 0,
    context_tokens: i64 = 0,
    start_ms: i64 = 0,
    end_ms: i64 = 0,
    has_output: bool = false,
};

pub const Zone = struct {
    id: u32,
    lane_index: u32,
    turn_index: u32,
    kind: ZoneKind,
    status: ZoneStatus,
    name: []const u8,
    seq: u32,
    duration_ms: i64 = 0,
    args_summary: []const u8 = "",
    output_summary: []const u8 = "",
};

pub const Lane = struct {
    id: []const u8,
    label: []const u8,
    is_main: bool,
    state_caption: []const u8,
    status: ZoneStatus,
    depth: u8 = 0,
    tool_count: u32 = 0,
    error_count: u32 = 0,
    tokens: i64 = 0,
    duration_ms: i64 = 0,
};

pub const ToolStat = struct {
    name: []const u8,
    calls: u32 = 0,
    errors: u32 = 0,
    total_ms: i64 = 0,
    share_pct: f32 = 0,
};

pub const AuditFinding = struct {
    kind: AuditKind,
    severity: AuditSeverity,
    title: []const u8,
    detail: []const u8,
    turn_index: ?u32 = null,
};

pub const Source = struct {
    session_id: []const u8 = "",
    model: []const u8 = "",
    timeline: *const Timeline,
    subagents: *const subagent_tabs.Tabs,
    status: *const status_file.Status,
};

pub const Action = union(enum) {
    none,
    closed,
    refresh,
    focus_run: []const u8,
};

pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    session_id: []const u8 = "",
    model: []const u8 = "",
    timeline_rev: u32 = 0,
    subagent_count_seen: u32 = 0,
    total_turns: u32 = 0,
    total_tools: u32 = 0,
    subagent_runs: u32 = 0,
    error_count: u32 = 0,
    context_peak: i64 = 0,
    context_window: i64 = 0,
    total_tokens: i64 = 0,
    elapsed_ms: i64 = 0,
    turns: []const TurnPoint = &.{},
    lanes: []const Lane = &.{},
    zones: []const Zone = &.{},
    tools: []ToolStat = &.{},
    findings: []const AuditFinding = &.{},

    pub fn deinit(self: *Snapshot) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn is_empty(self: *const Snapshot) bool {
        return self.total_turns == 0 and self.total_tools == 0 and self.subagent_runs == 0;
    }
};

pub const ProfilerView = struct {
    open: bool = false,
    active_tab: Tab = .timeline,
    tool_sort: ToolSort = .calls,
    highlighted_tool_bytes: [64]u8 = undefined,
    highlighted_tool_len: u8 = 0,
    focused_run_bytes: [96]u8 = undefined,
    focused_run_len: u8 = 0,
    selected_zone: ?u32 = null,
    range_start: u32 = 0,
    range_end: u32 = 0,
    custom_range: bool = false,
    zoom_level: u8 = 1,
    pan_offset: u32 = 0,
    snapshot: ?Snapshot = null,

    pub fn deinit(self: *ProfilerView) void {
        if (self.snapshot) |*snap| snap.deinit();
        self.snapshot = null;
        self.open = false;
    }

    pub fn modal_max_size(metrics: *const titan.metrics.Metrics) titan.metrics.Size {
        const scale = if (metrics.unit == .pixel) metrics.line / 20 else 1;
        return if (metrics.unit == .pixel)
            .{ .width = MODAL_MAX_W * scale, .height = MODAL_MAX_H * scale }
        else
            .{ .width = 110, .height = 38 };
    }

    pub fn open_modal(self: *ProfilerView, gpa: Allocator, source: Source) Allocator.Error!void {
        try self.refresh(gpa, source);
        self.open = true;
        self.active_tab = .timeline;
        self.selected_zone = null;
        self.highlighted_tool_len = 0;
        self.focused_run_len = 0;
        self.fit();
    }

    pub fn close(self: *ProfilerView, ctx: *Context) void {
        self.open = false;
        ctx.refresh(@src());
    }

    pub fn refresh(self: *ProfilerView, gpa: Allocator, source: Source) Allocator.Error!void {
        const next = try compute_snapshot(gpa, source);
        if (self.snapshot) |*old| old.deinit();
        self.snapshot = next;
        self.clamp_range();
    }

    pub fn maybe_live_refresh(
        self: *ProfilerView,
        gpa: Allocator,
        live: bool,
        source: Source,
    ) Allocator.Error!void {
        if (!self.open or !live) return;
        const snap = self.snapshot orelse return self.refresh(gpa, source);
        if (snap.timeline_rev != source.timeline.revision or
            snap.subagent_count_seen != source.subagents.count)
        {
            try self.refresh(gpa, source);
        }
    }

    pub fn fit(self: *ProfilerView) void {
        self.zoom_level = 1;
        self.pan_offset = 0;
        self.range_start = 0;
        self.custom_range = false;
        if (self.snapshot) |*snap| {
            self.range_end = if (snap.turns.len > 0) @intCast(snap.turns.len - 1) else 0;
        } else {
            self.range_end = 0;
        }
    }

    pub fn zoom_in(self: *ProfilerView) void {
        if (self.zoom_level < 4) self.zoom_level += 1;
        self.apply_zoom_window();
    }

    pub fn zoom_out(self: *ProfilerView) void {
        if (self.zoom_level > 1) self.zoom_level -= 1;
        self.apply_zoom_window();
    }

    fn apply_zoom_window(self: *ProfilerView) void {
        const snap = self.snapshot orelse return;
        if (snap.turns.len == 0) return;
        const total: u32 = @intCast(snap.turns.len);
        if (self.zoom_level <= 1 or total <= 1) {
            self.range_start = 0;
            self.range_end = total - 1;
            self.pan_offset = 0;
            self.custom_range = false;
            return;
        }
        const span = @max(1, (total + self.zoom_level - 1) / self.zoom_level);
        const max_start = total -| span;
        self.pan_offset = @min(self.pan_offset, max_start);
        self.range_start = self.pan_offset;
        self.range_end = @min(total - 1, self.range_start + span - 1);
        self.custom_range = true;
    }

    fn clamp_range(self: *ProfilerView) void {
        const snap = self.snapshot orelse {
            self.range_start = 0;
            self.range_end = 0;
            self.custom_range = false;
            self.selected_zone = null;
            return;
        };
        if (snap.turns.len == 0) {
            self.range_start = 0;
            self.range_end = 0;
            self.custom_range = false;
        } else {
            const last: u32 = @intCast(snap.turns.len - 1);
            if (!self.custom_range) {
                self.range_start = 0;
                self.range_end = last;
            } else {
                if (self.range_end > last) self.range_end = last;
                if (self.range_start > self.range_end) self.range_start = self.range_end;
            }
        }
        if (self.selected_zone) |zid| {
            if (zid >= snap.zones.len) self.selected_zone = null;
        }
    }

    fn highlighted_tool(self: *const ProfilerView) []const u8 {
        return self.highlighted_tool_bytes[0..self.highlighted_tool_len];
    }

    fn set_highlighted_tool(self: *ProfilerView, name: []const u8) void {
        if (std.mem.eql(u8, self.highlighted_tool(), name)) {
            self.highlighted_tool_len = 0;
            return;
        }
        const n = @min(name.len, self.highlighted_tool_bytes.len);
        @memcpy(self.highlighted_tool_bytes[0..n], name[0..n]);
        self.highlighted_tool_len = @intCast(n);
    }

    fn focused_run(self: *const ProfilerView) []const u8 {
        return self.focused_run_bytes[0..self.focused_run_len];
    }

    fn set_focused_run(self: *ProfilerView, id: []const u8) void {
        if (std.mem.eql(u8, self.focused_run(), id)) {
            self.focused_run_len = 0;
            return;
        }
        const n = @min(id.len, self.focused_run_bytes.len);
        @memcpy(self.focused_run_bytes[0..n], id[0..n]);
        self.focused_run_len = @intCast(n);
    }

    pub fn draw(
        self: *ProfilerView,
        ctx: *Context,
        gpa: Allocator,
        live: *bool,
        source: Source,
        width: f32,
        height: f32,
    ) (Error || Allocator.Error)!Action {
        try self.maybe_live_refresh(gpa, live.*, source);
        if (self.snapshot == null) try self.refresh(gpa, source);

        const pad = ctx.metrics.gap(.compact_height);
        const inner_w = @max(1, width - 2 * pad);
        const inner: titan.element.Sizing = .{ .fixed = inner_w };
        var action: Action = .none;

        const root = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_col()
            .w(.{ .fixed = width }).h(.{ .fixed = height }).p(.compact_height).gap(.sm));
        defer root.end(ctx);

        if (try DialogHeader.show(ctx, @src(), "Session Profiler & Audit", .{
            .width = inner,
            .title_tag = "profiler_title",
            .close_tag = "profiler_close",
        })) {
            self.close(ctx);
            return .closed;
        }

        // Toolbar: Refresh, Live toggle, Zoom -, Zoom +, Fit
        {
            const bar = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_row()
                .w(inner).items_center().gap(.sm));
            defer bar.end(ctx);
            if (try titan.Button.wide(ctx, @src(), "Refresh", .{
                .tag = "profiler_refresh",
                .variant = .secondary,
            })) {
                try self.refresh(gpa, source);
                action = .refresh;
                ctx.refresh(@src());
            }
            if (try titan.Toggle.draw(ctx, @src(), "Live", live, .{
                .tag = "profiler_live",
            })) {
                if (live.*) try self.refresh(gpa, source);
                ctx.refresh(@src());
            }
            try titan.spacer(ctx, @src(), .none);
            if (try titan.Button.wide(ctx, @src(), "Zoom -", .{
                .tag = "profiler_zoom_out",
                .variant = .subtle,
                .disabled = self.zoom_level <= 1,
            })) {
                self.zoom_out();
                ctx.refresh(@src());
            }
            if (try titan.Button.wide(ctx, @src(), "Zoom +", .{
                .tag = "profiler_zoom_in",
                .variant = .subtle,
                .disabled = self.zoom_level >= 4,
            })) {
                self.zoom_in();
                ctx.refresh(@src());
            }
            if (try titan.Button.wide(ctx, @src(), "Fit", .{
                .tag = "profiler_fit",
                .variant = .subtle,
            })) {
                self.fit();
                ctx.refresh(@src());
            }
        }

        const snap = &(self.snapshot orelse return action);

        // Summary KPI strip
        try self.draw_kpis(ctx, snap, inner);

        // Turn range brush strip (when turns exist)
        if (snap.turns.len > 0) {
            try self.draw_turn_strip(ctx, snap, inner);
        }

        // Tab strip: Timeline | Tools | Runs | Audit
        {
            const tabs = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_row()
                .tag("profiler_tabs").w(inner).items_center().gap(.xs));
            defer tabs.end(ctx);
            inline for (std.enums.values(Tab)) |tab| {
                const selected = self.active_tab == tab;
                var tab_buf: [32]u8 = undefined;
                const label = if (tab == .audit and snap.findings.len > 0)
                    std.mem.print(&tab_buf, "Audit ({d})", .{snap.findings.len}) catch tab.label()
                else
                    tab.label();
                if (try titan.Button.wide(ctx, @src(), label, .{
                    .key = .{ .number = @backingInt(tab) },
                    .tag = tab.tag(),
                    .variant = if (selected) .primary else .subtle,
                })) {
                    self.active_tab = tab;
                    ctx.refresh(@src());
                }
            }
        }

        try Rule.put_h(ctx, @src(), Rule.hairline(ctx));

        // Body area
        if (snap.is_empty()) {
            const empty = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_col()
                .tag("profiler_empty").w(inner).p(.md).gap(.xs).bg(.raised).rounded(.card));
            defer empty.end(ctx);
            _ = try titan.label(ctx, @src(), "No turns or tool calls recorded yet.", .{
                .role = .bold,
                .color = .strong,
            });
            _ = try titan.label(
                ctx,
                @src(),
                "Send a prompt or run a tool, then click Refresh or enable Live.",
                .{ .role = .small, .color = .muted },
            );
            return action;
        }

        const tab_slot: u32 = @backingInt(self.active_tab);
        const scroll_id = try ctx.make_id(@src(), .{ .number = tab_slot });
        const scroll_box = try elements.open(ctx).begin_and_close(
            ctx,
            div().with_id(scroll_id).tag("profiler_scroll").flex_col()
                .w(inner).h(.grow).min_h(0).overflow_y_scroll(),
        );
        defer scroll_box.end(ctx);

        const content_id = try ctx.make_id(@src(), .{ .number = tab_slot });
        const content = try elements.open(ctx).begin_and_close(
            ctx,
            div().with_id(content_id).tag("profiler_body_content").flex_col().w(.grow).min_w(0),
        );
        defer content.end(ctx);

        const content_w = if (ctx.box_of(content_id)) |box|
            @max(1, box.width)
        else
            inner_w;
        const body_sizing: titan.element.Sizing = .grow;
        switch (self.active_tab) {
            .timeline => try self.draw_timeline_tab(ctx, snap, body_sizing, content_w),
            .tools => try self.draw_tools_tab(ctx, snap, body_sizing),
            .runs => {
                if (try self.draw_runs_tab(ctx, snap, body_sizing)) |run_id| {
                    action = .{ .focus_run = run_id };
                }
            },
            .audit => try self.draw_audit_tab(ctx, snap, body_sizing),
        }
        return action;
    }

    fn draw_kpis(
        self: *ProfilerView,
        ctx: *Context,
        snap: *const Snapshot,
        inner: titan.element.Sizing,
    ) Error!void {
        _ = self;
        const row = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_row()
            .tag("profiler_kpis").w(inner).gap(.sm));
        defer row.end(ctx);

        var b0: [24]u8 = undefined;
        var b1: [24]u8 = undefined;
        var b2: [24]u8 = undefined;
        var b3: [32]u8 = undefined;
        var b4: [24]u8 = undefined;
        var b5: [32]u8 = undefined;

        const turns_s = std.mem.print(&b0, "{d}", .{snap.total_turns}) catch "0";
        const tools_s = std.mem.print(&b1, "{d}", .{snap.total_tools}) catch "0";
        const runs_s = std.mem.print(&b2, "{d}", .{snap.subagent_runs}) catch "0";
        const tok_s = format_tokens_compact(&b3, snap.context_peak, snap.total_tokens);
        const err_s = std.mem.print(&b4, "{d}", .{snap.error_count}) catch "0";
        const dur_s = format_duration(&b5, snap.elapsed_ms);

        try draw_kpi_tile(ctx, 0, "profiler_kpi_turns", "Turns", turns_s, .strong);
        try draw_kpi_tile(ctx, 1, "profiler_kpi_tools", "Tools", tools_s, .strong);
        try draw_kpi_tile(ctx, 2, "profiler_kpi_runs", "Subagents", runs_s, .strong);
        try draw_kpi_tile(ctx, 3, "profiler_kpi_tokens", "Tokens / Peak", tok_s, .accent);
        try draw_kpi_tile(
            ctx,
            4,
            "profiler_kpi_errors",
            "Errors",
            err_s,
            if (snap.error_count > 0) .danger else .success,
        );
        try draw_kpi_tile(ctx, 5, "profiler_kpi_elapsed", "Elapsed", dur_s, .strong);
    }

    fn draw_turn_strip(
        self: *ProfilerView,
        ctx: *Context,
        snap: *const Snapshot,
        inner: titan.element.Sizing,
    ) Error!void {
        const strip = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_row()
            .tag("profiler_turn_strip").w(inner).items_center().gap(.xs).p(.xs)
            .bg(.raised).rounded(.inner));
        defer strip.end(ctx);

        var range_buf: [40]u8 = undefined;
        const range_lbl = std.mem.print(
            &range_buf,
            "Turns {d}..{d} / {d}",
            .{ self.range_start + 1, self.range_end + 1, snap.turns.len },
        ) catch "Turns";
        _ = try titan.label(ctx, @src(), range_lbl, .{ .role = .small, .color = .muted });

        const cap: usize = @min(snap.turns.len, 16);
        for (snap.turns[0..cap], 0..) |turn, idx| {
            const i: u32 = @intCast(idx);
            const in_range = i >= self.range_start and i <= self.range_end;
            const id = try ctx.make_id(@src(), .{ .number = idx });
            const hit = try titan.element.interact(ctx, @src(), id, .{});
            if (hit.fired()) {
                if (self.custom_range and self.range_start == i and self.range_end == i) {
                    self.fit();
                } else {
                    self.range_start = i;
                    self.range_end = i;
                    self.zoom_level = 2;
                    self.custom_range = true;
                }
                ctx.refresh(@src());
            }
            var lbl_buf: [16]u8 = undefined;
            const lbl = std.mem.print(&lbl_buf, "T{d}", .{i + 1}) catch "T";
            const bg: titan.command.ColorToken = if (turn.error_count > 0)
                .danger
            else if (in_range)
                .selection
            else
                .surface;
            const pill = try elements.open(ctx).begin_and_close(ctx, div().with_id(id).hit(hit)
                .semantic(.button).accessible_label(lbl).px(.xs).bg(bg).rounded(.pill)
                .child(elements.text(lbl).text_role(.small)
                .text_color(if (in_range) .strong else .muted).whitespace_nowrap()));
            pill.end(ctx);
        }
    }

    fn draw_timeline_tab(
        self: *ProfilerView,
        ctx: *Context,
        snap: *const Snapshot,
        width: titan.element.Sizing,
        width_px: f32,
    ) Error!void {
        const col = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_col()
            .tag("profiler_timeline_body").w(width).gap(.sm));
        defer col.end(ctx);

        const focused = self.focused_run();
        const hl_tool = self.highlighted_tool();

        // Lanes
        for (snap.lanes, 0..) |lane, lane_idx| {
            if (focused.len > 0 and !std.mem.eql(u8, lane.id, focused)) continue;
            const lane_id = try ctx.make_id(@src(), .{ .number = lane_idx });
            const lane_box = try elements.open(ctx).begin_and_close(ctx, div().with_id(lane_id)
                .flex_col().w(width).p(.xs).gap(.xs).bg(.raised).rounded(.inner));
            defer lane_box.end(ctx);

            // Lane header
            {
                const hdr_id = try ctx.make_id(@src(), .{ .number = lane_idx });
                const hdr = try elements.open(ctx).begin_and_close(ctx, div().with_id(hdr_id)
                    .flex_row().w(.grow).items_center().gap(.sm));
                defer hdr.end(ctx);
                _ = try titan.label(ctx, @src(), lane.label, .{
                    .key = .{ .number = lane_idx },
                    .role = .bold,
                    .color = .strong,
                });
                _ = try titan.label(ctx, @src(), lane.state_caption, .{
                    .key = .{ .number = lane_idx },
                    .role = .small,
                    .color = lane.status.color(),
                });
                try titan.spacer(ctx, @src(), .{ .number = lane_idx });
                var meta_buf: [64]u8 = undefined;
                var dur_buf: [24]u8 = undefined;
                const meta_s = std.mem.print(
                    &meta_buf,
                    "{d} tools · {d} err · {s}",
                    .{
                        lane.tool_count,
                        lane.error_count,
                        format_duration(&dur_buf, lane.duration_ms),
                    },
                ) catch "";
                _ = try titan.label(ctx, @src(), meta_s, .{
                    .key = .{ .number = lane_idx },
                    .role = .small,
                    .color = .muted,
                });
            }

            // Lane zones row
            {
                const track_id = try ctx.make_id(@src(), .{ .number = lane_idx });
                const track = try elements.open(ctx).begin_and_close(ctx, div().with_id(track_id)
                    .flex_row().w(.grow).gap(.xs).overflow_x_hidden());
                defer track.end(ctx);
                var shown: u32 = 0;
                for (snap.zones) |zone| {
                    if (zone.lane_index != lane_idx) continue;
                    if (zone.turn_index < self.range_start or zone.turn_index > self.range_end) {
                        continue;
                    }
                    if (shown >= 24) break;
                    shown += 1;
                    const id = try ctx.make_id(@src(), .{ .number = zone.id });
                    const hit = try titan.element.interact(ctx, @src(), id, .{});
                    if (hit.fired()) {
                        self.selected_zone = zone.id;
                        ctx.refresh(@src());
                    }
                    const is_sel = self.selected_zone != null and self.selected_zone.? == zone.id;
                    const is_hl = hl_tool.len > 0 and std.mem.eql(u8, zone.name, hl_tool);
                    const bg = if (is_sel or is_hl)
                        .selection
                    else
                        zone.kind.fill(zone.status);
                    const zone_box = try elements.open(ctx).begin_and_close(
                        ctx,
                        div().with_id(id).hit(hit).semantic(.button).accessible_label(zone.name)
                            .px(.xs).bg(bg).rounded(.pill)
                            .child(elements.text(zone.name).text_role(.small)
                            .text_color(.strong).whitespace_nowrap()),
                    );
                    zone_box.end(ctx);
                }
                if (shown == 0) {
                    _ = try titan.label(ctx, @src(), "No zones in selected turn range", .{
                        .key = .{ .number = lane_idx },
                        .role = .small,
                        .color = .faint,
                    });
                }
            }
        }

        // Context plot strip
        try self.draw_context_plot(ctx, snap, width, width_px);

        // Zone detail pane
        try self.draw_zone_detail(ctx, snap, width);
    }

    fn draw_context_plot(
        self: *ProfilerView,
        ctx: *Context,
        snap: *const Snapshot,
        width: titan.element.Sizing,
        width_px: f32,
    ) Error!void {
        const plot = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_col()
            .tag("profiler_context_plot").w(width).p(.xs).gap(.xs).bg(.raised).rounded(.inner));
        defer plot.end(ctx);

        var hdr_buf: [80]u8 = undefined;
        var pk_buf: [32]u8 = undefined;
        var win_buf: [32]u8 = undefined;
        const hdr_s = if (snap.context_window > 0)
            std.mem.print(
                &hdr_buf,
                "Context plot · peak {s} / {s}",
                .{
                    subagent_activity.fmt_tokens(snap.context_peak, &pk_buf),
                    subagent_activity.fmt_tokens(snap.context_window, &win_buf),
                },
            ) catch "Context plot"
        else
            std.mem.print(
                &hdr_buf,
                "Context plot · peak {s}",
                .{subagent_activity.fmt_tokens(snap.context_peak, &pk_buf)},
            ) catch "Context plot";
        _ = try titan.label(ctx, @src(), hdr_s, .{ .role = .small, .color = .muted });

        const peak_or_win = @max(snap.context_peak, snap.context_window);
        const denom: f32 = @floatFromInt(@max(@as(i64, 1), peak_or_win));
        const max_bar = @max(24.0, width_px - 120.0);
        const start: usize = @min(@as(usize, self.range_start), snap.turns.len);
        const end_excl: usize = @min(@as(usize, self.range_end) + 1, snap.turns.len);
        const visible = if (start < end_excl) snap.turns[start..end_excl] else snap.turns[0..0];
        const cap: usize = @min(visible.len, 12);
        for (visible[0..cap], 0..) |turn, i| {
            const row_id = try ctx.make_id(@src(), .{ .number = i });
            const row = try elements.open(ctx).begin_and_close(ctx, div().with_id(row_id)
                .flex_row().w(.grow).items_center().gap(.xs));
            defer row.end(ctx);
            var t_buf: [16]u8 = undefined;
            const t_lbl = std.mem.print(&t_buf, "T{d}", .{turn.turn_index + 1}) catch "T";
            _ = try titan.label(ctx, @src(), t_lbl, .{
                .key = .{ .number = i },
                .role = .small,
                .color = .muted,
            });
            const tok_f: f32 = @floatFromInt(turn.context_tokens);
            const frac = std.math.clamp(tok_f / denom, 0.02, 1.0);
            const bar_w = @max(4.0, max_bar * frac);
            const bar_id = try ctx.make_id(@src(), .{ .number = i });
            const bar = try elements.open(ctx).begin_and_close(ctx, div().with_id(bar_id)
                .w(.{ .fixed = bar_w }).h(.{ .fixed = @max(6.0, ctx.metrics.line * 0.45) })
                .bg(if (turn.error_count > 0) .danger else .accent).rounded(.pill));
            bar.end(ctx);
            var v_buf: [32]u8 = undefined;
            const v_lbl = subagent_activity.fmt_tokens(turn.context_tokens, &v_buf);
            _ = try titan.label(ctx, @src(), v_lbl, .{
                .key = .{ .number = i },
                .role = .small,
                .color = .faint,
            });
        }
    }

    fn draw_zone_detail(
        self: *ProfilerView,
        ctx: *Context,
        snap: *const Snapshot,
        width: titan.element.Sizing,
    ) Error!void {
        const pane = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_col()
            .tag("profiler_zone_detail").w(width).p(.xs).gap(.xs).bg(.raised).rounded(.inner));
        defer pane.end(ctx);

        const zid = self.selected_zone orelse {
            _ = try titan.label(
                ctx,
                @src(),
                "Zone detail: click any timeline zone to inspect its metadata.",
                .{ .role = .small, .color = .muted },
            );
            return;
        };
        if (zid >= snap.zones.len) return;
        const zone = snap.zones[zid];

        var head_buf: [128]u8 = undefined;
        var dur_buf: [24]u8 = undefined;
        const head = std.mem.print(
            &head_buf,
            "{s} · {s} · seq #{d} · {s} · {s}",
            .{
                zone.name,
                zone.kind.label(),
                zone.seq,
                zone.status.label(),
                format_duration(&dur_buf, zone.duration_ms),
            },
        ) catch zone.name;
        _ = try titan.label(ctx, @src(), head, .{ .role = .bold, .color = .strong });
        if (zone.args_summary.len > 0) {
            _ = try titan.label(ctx, @src(), zone.args_summary, .{
                .role = .small,
                .color = .muted,
                .wrap = .words,
            });
        }
        if (zone.output_summary.len > 0) {
            _ = try titan.label(ctx, @src(), zone.output_summary, .{
                .role = .small,
                .color = .faint,
                .wrap = .words,
            });
        }
    }

    fn draw_tools_tab(
        self: *ProfilerView,
        ctx: *Context,
        snap: *Snapshot,
        width: titan.element.Sizing,
    ) Error!void {
        const col = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_col()
            .tag("profiler_tools_body").w(width).gap(.xs));
        defer col.end(ctx);

        // Sort controls
        {
            const sort_row = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
                .flex_row().w(.grow).items_center().gap(.xs));
            defer sort_row.end(ctx);
            _ = try titan.label(ctx, @src(), "Sort by:", .{ .role = .small, .color = .muted });
            inline for (std.enums.values(ToolSort)) |sort| {
                if (try titan.Button.wide(ctx, @src(), sort.label(), .{
                    .key = .{ .number = @backingInt(sort) },
                    .tag = sort.tag(),
                    .variant = if (self.tool_sort == sort) .secondary else .subtle,
                })) {
                    self.tool_sort = sort;
                    ctx.refresh(@src());
                }
            }
        }

        if (snap.tools.len == 0) {
            _ = try titan.label(ctx, @src(), "No tool calls in this session.", .{
                .role = .small,
                .color = .muted,
            });
            return;
        }

        std.mem.sort(ToolStat, snap.tools, self.tool_sort, tool_stat_less);

        for (snap.tools, 0..) |stat, idx| {
            const id = try ctx.make_id(@src(), .{ .number = idx });
            const hit = try titan.element.interact(ctx, @src(), id, .{});
            if (hit.fired()) {
                self.set_highlighted_tool(stat.name);
                ctx.refresh(@src());
            }
            const highlighted = std.mem.eql(u8, self.highlighted_tool(), stat.name);
            const row = try elements.open(ctx).begin_and_close(ctx, div().with_id(id).hit(hit)
                .semantic(.button).accessible_label(stat.name).flex_row().w(.grow).p(.xs).gap(.sm)
                .bg(if (highlighted) .selection else if (hit.hovered) .hover else .raised)
                .rounded(.inner));
            defer row.end(ctx);

            _ = try titan.label(ctx, @src(), stat.name, .{
                .key = .{ .number = idx },
                .role = .bold,
                .color = .strong,
            });
            try titan.spacer(ctx, @src(), .{ .number = idx });
            var stat_buf: [80]u8 = undefined;
            var dur_buf: [24]u8 = undefined;
            const info = std.mem.print(
                &stat_buf,
                "{d} calls · {d} err · {d:.0}% · {s}",
                .{
                    stat.calls,
                    stat.errors,
                    stat.share_pct,
                    format_duration(&dur_buf, stat.total_ms),
                },
            ) catch "";
            _ = try titan.label(ctx, @src(), info, .{
                .key = .{ .number = idx },
                .role = .small,
                .color = if (stat.errors > 0) .danger else .muted,
            });
        }
    }

    fn draw_runs_tab(
        self: *ProfilerView,
        ctx: *Context,
        snap: *const Snapshot,
        width: titan.element.Sizing,
    ) Error!?[]const u8 {
        const col = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_col()
            .tag("profiler_runs_body").w(width).gap(.xs));
        defer col.end(ctx);

        var focused_out: ?[]const u8 = null;
        for (snap.lanes, 0..) |lane, i| {
            const is_focused = std.mem.eql(u8, self.focused_run(), lane.id);
            const row_id = try ctx.make_id(@src(), .{ .number = i });
            const row = try elements.open(ctx).begin_and_close(ctx, div().with_id(row_id)
                .flex_row().w(.grow).items_center().p(.xs).gap(.sm)
                .bg(if (is_focused) .selection else .raised).rounded(.inner));
            defer row.end(ctx);

            _ = try titan.label(ctx, @src(), lane.label, .{
                .key = .{ .number = i },
                .role = .bold,
                .color = .strong,
            });
            _ = try titan.label(ctx, @src(), lane.state_caption, .{
                .key = .{ .number = i },
                .role = .small,
                .color = lane.status.color(),
            });
            try titan.spacer(ctx, @src(), .{ .number = i });
            var meta_buf: [80]u8 = undefined;
            var tok_buf: [32]u8 = undefined;
            var dur_buf: [24]u8 = undefined;
            const meta = std.mem.print(
                &meta_buf,
                "{d} tools · {s} tok · {s}",
                .{
                    lane.tool_count,
                    subagent_activity.fmt_tokens(lane.tokens, &tok_buf),
                    format_duration(&dur_buf, lane.duration_ms),
                },
            ) catch "";
            _ = try titan.label(ctx, @src(), meta, .{
                .key = .{ .number = i },
                .role = .small,
                .color = .muted,
            });
            if (try titan.Button.wide(ctx, @src(), if (is_focused) "Show all" else "Focus", .{
                .key = .{ .number = i },
                .variant = .subtle,
            })) {
                self.set_focused_run(lane.id);
                self.active_tab = .timeline;
                focused_out = lane.id;
                ctx.refresh(@src());
            }
        }
        return focused_out;
    }

    fn draw_audit_tab(
        self: *ProfilerView,
        ctx: *Context,
        snap: *const Snapshot,
        width: titan.element.Sizing,
    ) Error!void {
        _ = self;
        const col = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_col()
            .tag("profiler_audit_body").w(width).gap(.xs));
        defer col.end(ctx);

        if (snap.findings.len == 0) {
            const clean = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_col()
                .tag("profiler_audit_clean").w(.grow).p(.sm).bg(.raised).rounded(.inner));
            defer clean.end(ctx);
            _ = try titan.label(ctx, @src(), "No audit findings", .{
                .role = .bold,
                .color = .success,
            });
            _ = try titan.label(
                ctx,
                @src(),
                "No repeated file reads, error bursts, context spikes, or zero-progress turns.",
                .{ .role = .small, .color = .muted },
            );
            return;
        }

        for (snap.findings, 0..) |finding, i| {
            const card_id = try ctx.make_id(@src(), .{ .number = i });
            const card = try elements.open(ctx).begin_and_close(ctx, div().with_id(card_id)
                .flex_col().w(.grow).p(.xs).gap(.xs).bg(.raised).rounded(.inner));
            defer card.end(ctx);
            const color: titan.command.ColorToken = switch (finding.severity) {
                .warn => .warning,
                .err => .danger,
            };
            var title_buf: [160]u8 = undefined;
            const title = std.mem.print(
                &title_buf,
                "[{s}] {s}",
                .{ finding.kind.label(), finding.title },
            ) catch finding.title;
            _ = try titan.label(ctx, @src(), title, .{
                .key = .{ .number = i },
                .role = .bold,
                .color = color,
            });
            _ = try titan.label(ctx, @src(), finding.detail, .{
                .key = .{ .number = i },
                .role = .small,
                .color = .muted,
                .wrap = .words,
            });
        }
    }
};

fn draw_kpi_tile(
    ctx: *Context,
    key_idx: usize,
    tag: []const u8,
    label: []const u8,
    value: []const u8,
    value_color: titan.command.ColorToken,
) Error!void {
    const tile_id = try ctx.make_id(@src(), .{ .number = key_idx });
    const tile = try elements.open(ctx).begin_and_close(ctx, div().with_id(tile_id)
        .tag(tag).flex_col().w(.grow).p(.xs).gap(.xs).bg(.raised).rounded(.inner)
        .child(elements.text(label).text_role(.small).text_color(.muted))
        .child(elements.text(value).text_role(.bold).text_color(value_color)));
    tile.end(ctx);
}

fn format_tokens_compact(buf: *[32]u8, peak: i64, total: i64) []const u8 {
    var pk_buf: [32]u8 = undefined;
    var tot_buf: [32]u8 = undefined;
    if (peak > 0 and total > 0 and total != peak) {
        return std.mem.print(
            buf,
            "{s} / {s}",
            .{
                subagent_activity.fmt_tokens(total, &tot_buf),
                subagent_activity.fmt_tokens(peak, &pk_buf),
            },
        ) catch "0";
    }
    const v = if (peak > 0) peak else total;
    return std.mem.print(buf, "{s}", .{subagent_activity.fmt_tokens(v, &pk_buf)}) catch "0";
}

fn format_duration(buf: []u8, ms: i64) []const u8 {
    if (ms <= 0) return "0 ms";
    if (ms < 1000) return std.mem.print(buf, "{d} ms", .{ms}) catch "0 ms";
    const total_s: u64 = @intCast(@divTrunc(ms, 1000));
    if (total_s < 60) {
        const tenths: u64 = @intCast(@divTrunc(@mod(ms, 1000), 100));
        return std.mem.print(buf, "{d}.{d} s", .{ total_s, tenths }) catch "0 s";
    }
    const mins = total_s / 60;
    const secs = total_s % 60;
    return std.mem.print(buf, "{d}m {d}s", .{ mins, secs }) catch "0m";
}

fn tool_stat_less(mode: ToolSort, a: ToolStat, b: ToolStat) bool {
    return switch (mode) {
        .calls => if (a.calls != b.calls)
            a.calls > b.calls
        else
            std.mem.lessThan(u8, a.name, b.name),
        .errors => if (a.errors != b.errors)
            a.errors > b.errors
        else
            std.mem.lessThan(u8, a.name, b.name),
        .share => if (a.share_pct != b.share_pct)
            a.share_pct > b.share_pct
        else
            std.mem.lessThan(u8, a.name, b.name),
        .name => std.mem.lessThan(u8, a.name, b.name),
    };
}

fn dupe_trimmed(alloc: Allocator, raw: []const u8, max_len: usize) Allocator.Error![]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0 or max_len == 0) return "";
    var n = @min(trimmed.len, max_len);
    if (n < trimmed.len) {
        while (n > 0 and (trimmed[n] & 0xc0) == 0x80) : (n -= 1) {}
    }
    if (n == 0) return "";
    const out = try alloc.alloc(u8, n);
    for (trimmed[0..n], 0..) |ch, i| {
        out[i] = if (ch == '\n' or ch == '\r' or ch == '\t') ' ' else ch;
    }
    return out;
}

fn extract_json_path(extra: []const u8) ?[]const u8 {
    const needle = "\"path\"";
    const idx = std.mem.indexOf(u8, extra, needle) orelse return null;
    const rest = extra[idx + needle.len ..];
    const colon = std.mem.indexOfScalar(u8, rest, ':') orelse return null;
    const after = std.mem.trimStart(u8, rest[colon + 1 ..], " \t");
    if (after.len < 2 or after[0] != '"') return null;
    const end = std.mem.indexOfScalarPos(u8, after, 1, '"') orelse return null;
    if (end <= 1) return null;
    return after[1..end];
}

const READ_TOOLS = std.StaticStringMap(void).initComptime(.{
    .{ "read", {} },
    .{ "read_file", {} },
    .{ "Read", {} },
});

fn is_read_tool(name: []const u8) bool {
    return READ_TOOLS.has(name);
}

fn is_plan_tool(name: []const u8) bool {
    return std.mem.indexOf(u8, name, "plan") != null or
        std.mem.indexOf(u8, name, "Plan") != null;
}

/// Computes an owned, read-only profiler snapshot from the live session state.
pub fn compute_snapshot(gpa: Allocator, source: Source) Allocator.Error!Snapshot {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const alloc = arena.allocator();

    var turns: std.ArrayList(TurnPoint) = .empty;
    var lanes: std.ArrayList(Lane) = .empty;
    var zones: std.ArrayList(Zone) = .empty;
    var tool_map: std.array_hash_map.String(ToolStat) = .empty;
    var read_counts: std.array_hash_map.String(u32) = .empty;
    var findings: std.ArrayList(AuditFinding) = .empty;

    const session_id = try alloc.dupe(u8, source.session_id);
    const model = try alloc.dupe(u8, source.model);

    var main_lane: Lane = .{
        .id = if (session_id.len > 0) session_id else "main",
        .label = "Main session",
        .is_main = true,
        .state_caption = if (source.timeline.busy()) "Running" else "Idle",
        .status = if (source.timeline.busy()) .running else .ok,
    };

    var total_tools: u32 = 0;
    var error_count: u32 = 0;
    var elapsed_sum_ms: i64 = 0;
    var min_ts_ms: i64 = 0;
    var max_ts_ms: i64 = 0;
    var cur_turn_id: []const u8 = "";
    var cur_turn_idx: ?u32 = null;
    var running_ctx: i64 = 0;
    var context_peak: i64 = source.status.context_tokens orelse 0;
    var error_streak: u32 = 0;
    var seq: u32 = 0;

    const row_count = source.timeline.row_count();
    for (0..row_count) |ri| {
        const row = source.timeline.row(@intCast(ri));
        const row_ts_ms: i64 = if (row.at_s) |s| s * 1000 else 0;
        if (row_ts_ms > 0) {
            if (min_ts_ms == 0 or row_ts_ms < min_ts_ms) min_ts_ms = row_ts_ms;
            if (row_ts_ms > max_ts_ms) max_ts_ms = row_ts_ms;
        }

        const starts_turn = blk: {
            if (cur_turn_idx == null) break :blk true;
            if (row.turn.len > 0 and !std.mem.eql(u8, row.turn, cur_turn_id)) break :blk true;
            if (row.turn.len == 0 and row.kind == .user_message and !row.steer) break :blk true;
            break :blk false;
        };

        if (starts_turn) {
            const idx: u32 = @intCast(turns.items.len);
            cur_turn_id = if (row.turn.len > 0) try alloc.dupe(u8, row.turn) else "";
            cur_turn_idx = idx;
            try turns.append(alloc, .{
                .turn_index = idx,
                .turn_id = cur_turn_id,
                .context_tokens = running_ctx,
                .start_ms = row_ts_ms,
                .end_ms = row_ts_ms,
            });
            seq += 1;
            var tname_buf: [24]u8 = undefined;
            const tname = std.mem.print(&tname_buf, "Turn {d}", .{idx + 1}) catch "Turn";
            try zones.append(alloc, .{
                .id = @intCast(zones.items.len),
                .lane_index = 0,
                .turn_index = idx,
                .kind = .turn,
                .status = .ok,
                .name = try alloc.dupe(u8, tname),
                .seq = seq,
                .output_summary = try dupe_trimmed(alloc, row.body, SUMMARY_BYTES_MAX),
            });
        }

        const tidx = cur_turn_idx.?;
        const turn_ptr = &turns.items[tidx];
        if (row_ts_ms > 0) {
            if (turn_ptr.start_ms == 0 or row_ts_ms < turn_ptr.start_ms) {
                turn_ptr.start_ms = row_ts_ms;
            }
            if (row_ts_ms > turn_ptr.end_ms) turn_ptr.end_ms = row_ts_ms;
        }

        // Approximate token growth from row bytes (~4 bytes/token) if no exact count yet
        const est_tok: i64 = @intCast((row.body.len + row.extra.len) / 4);
        running_ctx += est_tok;
        if (running_ctx > context_peak) context_peak = running_ctx;
        turn_ptr.context_tokens = running_ctx;

        const is_failed = switch (row.detail) {
            .command => |cmd| row.state == .failed or (cmd.exit != null and cmd.exit.? != 0),
            .notice => |n| n.level == .@"error",
            else => row.state == .failed,
        };
        if (is_failed) {
            error_count += 1;
            main_lane.error_count += 1;
            turn_ptr.error_count += 1;
            error_streak += 1;
            if (error_streak == ERROR_BURST_STREAK) {
                var d_buf: [96]u8 = undefined;
                const detail = std.mem.print(
                    &d_buf,
                    "{d} consecutive failures detected on turn {d}.",
                    .{ error_streak, tidx + 1 },
                ) catch "Consecutive failures detected.";
                try findings.append(alloc, .{
                    .kind = .error_burst,
                    .severity = .err,
                    .title = try alloc.dupe(u8, "Consecutive tool/command failures"),
                    .detail = try alloc.dupe(u8, detail),
                    .turn_index = tidx,
                });
            }
        } else if (row.kind == .tool_call or row.kind == .command) {
            error_streak = 0;
        }

        switch (row.kind) {
            .agent_message => {
                if (std.mem.trim(u8, row.body, " \t\r\n").len > 0) {
                    turn_ptr.has_output = true;
                }
            },
            .tool_call => {
                total_tools += 1;
                main_lane.tool_count += 1;
                turn_ptr.tool_count += 1;
                const tool_name = if (row.title.len > 0)
                    try alloc.dupe(u8, row.title)
                else
                    "tool";
                var dur_ms: i64 = 0;
                if (row.detail == .tool) {
                    const t = row.detail.tool;
                    if (t.duration_ms) |d| {
                        dur_ms = @max(0, d);
                    } else if (t.started_ms > 0 and t.ended_ms > t.started_ms) {
                        dur_ms = t.ended_ms - t.started_ms;
                    }
                    if (t.started_ms > 0 and (min_ts_ms == 0 or t.started_ms < min_ts_ms)) {
                        min_ts_ms = t.started_ms;
                    }
                    if (t.ended_ms > max_ts_ms) max_ts_ms = t.ended_ms;
                }
                elapsed_sum_ms += dur_ms;
                main_lane.duration_ms += dur_ms;

                const gop = try tool_map.getOrPut(alloc, tool_name);
                if (!gop.found_existing) {
                    gop.value_ptr.* = .{ .name = tool_name };
                }
                gop.value_ptr.calls += 1;
                if (is_failed) gop.value_ptr.errors += 1;
                gop.value_ptr.total_ms += dur_ms;

                if (is_read_tool(tool_name)) {
                    if (extract_json_path(row.extra)) |path| {
                        const key = try alloc.dupe(u8, path);
                        const rgop = try read_counts.getOrPut(alloc, key);
                        if (!rgop.found_existing) rgop.value_ptr.* = 0;
                        rgop.value_ptr.* += 1;
                    }
                }

                seq += 1;
                const z_status: ZoneStatus = if (is_failed)
                    .failed
                else if (row.state == .running or row.state == .pending)
                    .running
                else
                    .ok;
                try zones.append(alloc, .{
                    .id = @intCast(zones.items.len),
                    .lane_index = 0,
                    .turn_index = tidx,
                    .kind = if (is_plan_tool(tool_name)) .plan else .tool,
                    .status = z_status,
                    .name = tool_name,
                    .seq = seq,
                    .duration_ms = dur_ms,
                    .args_summary = try dupe_trimmed(alloc, row.extra, SUMMARY_BYTES_MAX),
                    .output_summary = try dupe_trimmed(alloc, row.body, SUMMARY_BYTES_MAX),
                });
            },
            .command => {
                total_tools += 1;
                main_lane.tool_count += 1;
                turn_ptr.tool_count += 1;
                const cmd_name = "command";
                const gop = try tool_map.getOrPut(alloc, cmd_name);
                if (!gop.found_existing) gop.value_ptr.* = .{ .name = cmd_name };
                gop.value_ptr.calls += 1;
                if (is_failed) gop.value_ptr.errors += 1;

                seq += 1;
                try zones.append(alloc, .{
                    .id = @intCast(zones.items.len),
                    .lane_index = 0,
                    .turn_index = tidx,
                    .kind = .command,
                    .status = if (is_failed) .failed else .ok,
                    .name = if (row.title.len > 0)
                        try dupe_trimmed(alloc, row.title, 48)
                    else
                        cmd_name,
                    .seq = seq,
                    .output_summary = try dupe_trimmed(alloc, row.body, SUMMARY_BYTES_MAX),
                });
            },
            .compaction => {
                if (row.detail == .compaction) {
                    const c = row.detail.compaction;
                    if (c.tokens_before > context_peak) context_peak = c.tokens_before;
                    if (c.tokens_after >= 0) {
                        running_ctx = c.tokens_after;
                        turn_ptr.context_tokens = running_ctx;
                    }
                }
                seq += 1;
                try zones.append(alloc, .{
                    .id = @intCast(zones.items.len),
                    .lane_index = 0,
                    .turn_index = tidx,
                    .kind = .compaction,
                    .status = .ok,
                    .name = "compaction",
                    .seq = seq,
                    .output_summary = try dupe_trimmed(alloc, row.body, SUMMARY_BYTES_MAX),
                });
            },
            .notice => {
                if (is_failed) {
                    seq += 1;
                    try zones.append(alloc, .{
                        .id = @intCast(zones.items.len),
                        .lane_index = 0,
                        .turn_index = tidx,
                        .kind = .notice,
                        .status = .failed,
                        .name = if (row.title.len > 0)
                            try dupe_trimmed(alloc, row.title, 48)
                        else
                            "error",
                        .seq = seq,
                        .output_summary = try dupe_trimmed(alloc, row.body, SUMMARY_BYTES_MAX),
                    });
                }
            },
            else => {},
        }
    }

    // Anchor context curve to authoritative status.context_tokens by shifting
    // all turns uniformly with the unmeasured baseline (system prompt / prior history).
    var base_ctx_offset: i64 = 0;
    if (source.status.context_tokens) |ctx_tok| {
        if (ctx_tok > context_peak) context_peak = ctx_tok;
        if (turns.items.len > 0) {
            const last_est = turns.items[turns.items.len - 1].context_tokens;
            if (ctx_tok > last_est) {
                base_ctx_offset = ctx_tok - last_est;
                for (turns.items) |*t| {
                    t.context_tokens += base_ctx_offset;
                    if (t.context_tokens > context_peak) context_peak = t.context_tokens;
                }
            }
        }
    }

    const total_tokens = source.status.input + source.status.output +
        source.status.cache_read + source.status.cache_write;
    main_lane.tokens = if (total_tokens > 0) total_tokens else context_peak;
    const elapsed_ms = if (max_ts_ms > min_ts_ms and min_ts_ms > 0)
        max_ts_ms - min_ts_ms
    else
        elapsed_sum_ms;
    if (main_lane.duration_ms == 0) main_lane.duration_ms = elapsed_ms;

    if (turns.items.len > 0 or total_tools > 0 or source.subagents.count > 0) {
        try lanes.append(alloc, main_lane);
    }

    // Subagent lanes
    const sub_count = source.subagents.count;
    for (0..sub_count) |si| {
        const sid = source.subagents.session_id(@intCast(si));
        const st = source.subagents.states[si];
        const meta = &source.subagents.meta[si];
        const lane_idx: u32 = @intCast(lanes.items.len);
        const sub_dur: i64 = if (meta.started_ms > 0 and meta.ended_ms > meta.started_ms)
            meta.ended_ms - meta.started_ms
        else
            0;
        const raw_label = if (meta.agent.get().len > 0)
            meta.agent.get()
        else if (meta.task.get().len > 0)
            meta.task.get()
        else
            sid;
        const z_status: ZoneStatus = switch (st) {
            .failed, .died => .failed,
            .running, .queued, .sleeping => .running,
            .done, .cancelled => .ok,
        };
        if (z_status == .failed) error_count += 1;
        try lanes.append(alloc, .{
            .id = try alloc.dupe(u8, sid),
            .label = try dupe_trimmed(alloc, raw_label, 48),
            .is_main = false,
            .state_caption = st.caption(),
            .status = z_status,
            .depth = meta.depth,
            .tokens = meta.input + meta.output,
            .error_count = if (z_status == .failed) 1 else 0,
            .duration_ms = sub_dur,
        });
        seq += 1;
        const last_turn: u32 = if (turns.items.len > 0) @intCast(turns.items.len - 1) else 0;
        try zones.append(alloc, .{
            .id = @intCast(zones.items.len),
            .lane_index = lane_idx,
            .turn_index = last_turn,
            .kind = .subagent,
            .status = z_status,
            .name = try dupe_trimmed(alloc, raw_label, 40),
            .seq = seq,
            .duration_ms = sub_dur,
            .args_summary = try dupe_trimmed(alloc, meta.task.get(), SUMMARY_BYTES_MAX),
            .output_summary = try dupe_trimmed(alloc, meta.result.get(), SUMMARY_BYTES_MAX),
        });
    }

    // Audit checks: repeated reads, turn error bursts, context spikes, zero-progress turns.
    var read_it = read_counts.iterator();
    while (read_it.next()) |entry| {
        if (entry.value_ptr.* >= REPEAT_READ_THRESHOLD) {
            var d_buf: [192]u8 = undefined;
            const detail = std.mem.print(
                &d_buf,
                "{s} was read {d} times in this session.",
                .{ entry.key_ptr.*, entry.value_ptr.* },
            ) catch "File read repeatedly.";
            try findings.append(alloc, .{
                .kind = .repeat_read,
                .severity = .warn,
                .title = try alloc.dupe(u8, entry.key_ptr.*),
                .detail = try alloc.dupe(u8, detail),
            });
        }
    }

    var prev_ctx: i64 = base_ctx_offset;
    const ctx_win = source.status.context_window;
    for (turns.items) |turn| {
        if (turn.error_count >= ERROR_BURST_TURN) {
            var d_buf: [96]u8 = undefined;
            const detail = std.mem.print(
                &d_buf,
                "Turn {d} recorded {d} errors.",
                .{ turn.turn_index + 1, turn.error_count },
            ) catch "High error count on turn.";
            try findings.append(alloc, .{
                .kind = .error_burst,
                .severity = .err,
                .title = try alloc.dupe(u8, "Error burst in turn"),
                .detail = try alloc.dupe(u8, detail),
                .turn_index = turn.turn_index,
            });
        }
        const delta = turn.context_tokens - prev_ctx;
        const spike_thresh = if (ctx_win > 0) @divTrunc(ctx_win, 4) else CONTEXT_SPIKE_TOKENS;
        if (delta >= spike_thresh and delta >= CONTEXT_SPIKE_TOKENS) {
            var d_buf: [96]u8 = undefined;
            var tok_buf: [32]u8 = undefined;
            const detail = std.mem.print(
                &d_buf,
                "Turn {d} added +{s} context tokens.",
                .{ turn.turn_index + 1, subagent_activity.fmt_tokens(delta, &tok_buf) },
            ) catch "Large context growth spike.";
            try findings.append(alloc, .{
                .kind = .context_spike,
                .severity = .warn,
                .title = try alloc.dupe(u8, "Context growth spike"),
                .detail = try alloc.dupe(u8, detail),
                .turn_index = turn.turn_index,
            });
        }
        if (turn.tool_count == 0 and !turn.has_output and turn.turn_index + 1 < turns.items.len) {
            var d_buf: [96]u8 = undefined;
            const detail = std.mem.print(
                &d_buf,
                "Turn {d} finished with no tool calls and no assistant reply.",
                .{turn.turn_index + 1},
            ) catch "Zero-progress turn.";
            try findings.append(alloc, .{
                .kind = .zero_progress,
                .severity = .warn,
                .title = try alloc.dupe(u8, "Zero-progress turn"),
                .detail = try alloc.dupe(u8, detail),
                .turn_index = turn.turn_index,
            });
        }
        prev_ctx = turn.context_tokens;
    }

    if (ctx_win > 0 and context_peak * 100 >= ctx_win * CONTEXT_HIGH_PCT) {
        var d_buf: [96]u8 = undefined;
        const pct = @divTrunc(context_peak * 100, ctx_win);
        const detail = std.mem.print(
            &d_buf,
            "Context reached {d}% of the window.",
            .{pct},
        ) catch "Context near window limit.";
        try findings.append(alloc, .{
            .kind = .context_spike,
            .severity = .warn,
            .title = try alloc.dupe(u8, "High context utilization"),
            .detail = try alloc.dupe(u8, detail),
        });
    }

    // Finalize tool stats with share_pct
    var tools: std.ArrayList(ToolStat) = .empty;
    var t_it = tool_map.iterator();
    while (t_it.next()) |entry| {
        var st = entry.value_ptr.*;
        st.share_pct = if (total_tools > 0)
            @as(f32, @floatFromInt(st.calls)) * 100.0 / @as(f32, @floatFromInt(total_tools))
        else
            0;
        try tools.append(alloc, st);
    }

    return .{
        .arena = arena,
        .session_id = session_id,
        .model = model,
        .timeline_rev = source.timeline.revision,
        .subagent_count_seen = sub_count,
        .total_turns = @intCast(turns.items.len),
        .total_tools = total_tools,
        .subagent_runs = sub_count,
        .error_count = error_count,
        .context_peak = context_peak,
        .context_window = ctx_win,
        .total_tokens = total_tokens,
        .elapsed_ms = elapsed_ms,
        .turns = turns.items,
        .lanes = lanes.items,
        .zones = zones.items,
        .tools = tools.items,
        .findings = findings.items,
    };
}

const testing = std.testing;

test "profiler: empty snapshot has zero KPIs and clean empty flag" {
    var tl = Timeline.init(testing.allocator);
    defer tl.deinit();
    var subs = subagent_tabs.Tabs.init(testing.allocator);
    defer subs.deinit();
    const st: status_file.Status = .{};

    var snap = try compute_snapshot(testing.allocator, .{
        .session_id = "s-empty",
        .model = "claude",
        .timeline = &tl,
        .subagents = &subs,
        .status = &st,
    });
    defer snap.deinit();

    try testing.expect(snap.is_empty());
    try testing.expectEqual(@as(u32, 0), snap.total_turns);
    try testing.expectEqual(@as(u32, 0), snap.total_tools);
    try testing.expectEqual(@as(u32, 0), snap.error_count);
    try testing.expectEqual(@as(usize, 0), snap.findings.len);
}

test "profiler: snapshot extracts turns, tools, errors, repeat reads, and zoom/fit" {
    const wire = ymir_client.wire;
    var tl = Timeline.init(testing.allocator);
    defer tl.deinit();
    var subs = subagent_tabs.Tabs.init(testing.allocator);
    defer subs.deinit();
    var st: status_file.Status = .{};
    st.update_stats(.{
        .context_tokens = 180_000,
        .context_window = 200_000,
    });
    st.input = 150_000;
    st.output = 30_000;

    const user1 = try std.json.parseFromSlice(
        wire.Value,
        testing.allocator,
        "{\"text\":\"hi\"}",
        .{},
    );
    defer user1.deinit();
    const tool1 = try std.json.parseFromSlice(
        wire.Value,
        testing.allocator,
        "{\"tool\":\"read\",\"args\":{\"path\":\"src/a.zig\"},\"output\":\"ok\"}",
        .{},
    );
    defer tool1.deinit();
    const user2 = try std.json.parseFromSlice(
        wire.Value,
        testing.allocator,
        "{\"text\":\"next\"}",
        .{},
    );
    defer user2.deinit();

    const items = [_]wire.Item{
        .{
            .id = "i1",
            .turn = "t1",
            .kind = .user_message,
            .status = .completed,
            .data = user1.value,
        },
        .{
            .id = "i2",
            .turn = "t1",
            .kind = .tool_call,
            .status = .completed,
            .data = tool1.value,
        },
        .{
            .id = "i3",
            .turn = "t2",
            .kind = .user_message,
            .status = .completed,
            .data = user2.value,
        },
    };
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    try tl.load(scratch.allocator(), .{
        .snapshot_seq = 1,
        .session = .{ .id = "s-1", .status = .idle, .last_seq = 1 },
        .items = &items,
    });

    var view: ProfilerView = .{};
    defer view.deinit();
    try view.open_modal(testing.allocator, .{
        .session_id = "s-1",
        .model = "m-1",
        .timeline = &tl,
        .subagents = &subs,
        .status = &st,
    });
    const snap = view.snapshot.?;
    try testing.expect(!snap.is_empty());
    try testing.expectEqual(@as(u32, 2), snap.total_turns);
    try testing.expectEqual(@as(u32, 1), snap.total_tools);
    try testing.expectEqual(@as(i64, 180_000), snap.context_peak);
    // High context utilization (>85%) should emit a context_spike finding.
    try testing.expect(snap.findings.len >= 1);

    view.zoom_in();
    try testing.expectEqual(@as(u8, 2), view.zoom_level);
    view.fit();
    try testing.expectEqual(@as(u8, 1), view.zoom_level);
    try testing.expectEqual(@as(u32, 0), view.range_start);
    try testing.expectEqual(@as(u32, 1), view.range_end);
}

test "profiler: dupe_trimmed clips at UTF-8 codepoint boundary" {
    var raw: [162]u8 = undefined;
    @memset(raw[0..159], 'a');
    // U+2014 em-dash: 3 UTF-8 bytes (0xE2, 0x80, 0x94) starting at index 159.
    raw[159] = 0xE2;
    raw[160] = 0x80;
    raw[161] = 0x94;

    const clipped = try dupe_trimmed(testing.allocator, &raw, 160);
    defer testing.allocator.free(clipped);
    try testing.expectEqual(@as(usize, 159), clipped.len);
    try testing.expect(std.unicode.utf8ValidateSlice(clipped));

    const full = try dupe_trimmed(testing.allocator, &raw, 162);
    defer testing.allocator.free(full);
    try testing.expectEqual(@as(usize, 162), full.len);
    try testing.expect(std.unicode.utf8ValidateSlice(full));
}

test "profiler: anchored status context_tokens does not emit false context_spike" {
    const wire = ymir_client.wire;
    var tl = Timeline.init(testing.allocator);
    defer tl.deinit();
    var subs = subagent_tabs.Tabs.init(testing.allocator);
    defer subs.deinit();
    var st: status_file.Status = .{};
    st.update_stats(.{
        .context_tokens = 100_000,
        .context_window = 200_000,
    });

    const user1 = try std.json.parseFromSlice(
        wire.Value,
        testing.allocator,
        "{\"text\":\"hi\"}",
        .{},
    );
    defer user1.deinit();
    const user2 = try std.json.parseFromSlice(
        wire.Value,
        testing.allocator,
        "{\"text\":\"ok\"}",
        .{},
    );
    defer user2.deinit();
    const items = [_]wire.Item{
        .{
            .id = "i1",
            .turn = "t1",
            .kind = .user_message,
            .status = .completed,
            .data = user1.value,
        },
        .{
            .id = "i2",
            .turn = "t2",
            .kind = .user_message,
            .status = .completed,
            .data = user2.value,
        },
    };
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    try tl.load(scratch.allocator(), .{
        .snapshot_seq = 1,
        .session = .{ .id = "s-ctx", .status = .idle, .last_seq = 1 },
        .items = &items,
    });

    var snap = try compute_snapshot(testing.allocator, .{
        .session_id = "s-ctx",
        .model = "m-1",
        .timeline = &tl,
        .subagents = &subs,
        .status = &st,
    });
    defer snap.deinit();

    for (snap.findings) |f| {
        try testing.expect(f.kind != .context_spike);
    }
    try testing.expectEqual(@as(i64, 100_000), snap.turns[1].context_tokens);
    try testing.expect(snap.turns[0].context_tokens > 99_000);
}

test "profiler: refresh preserves explicit Turn 1 (0..0) selection" {
    const wire = ymir_client.wire;
    var tl = Timeline.init(testing.allocator);
    defer tl.deinit();
    var subs = subagent_tabs.Tabs.init(testing.allocator);
    defer subs.deinit();
    var st: status_file.Status = .{};

    const user1 = try std.json.parseFromSlice(
        wire.Value,
        testing.allocator,
        "{\"text\":\"a\"}",
        .{},
    );
    defer user1.deinit();
    const user2 = try std.json.parseFromSlice(
        wire.Value,
        testing.allocator,
        "{\"text\":\"b\"}",
        .{},
    );
    defer user2.deinit();
    const items = [_]wire.Item{
        .{
            .id = "i1",
            .turn = "t1",
            .kind = .user_message,
            .status = .completed,
            .data = user1.value,
        },
        .{
            .id = "i2",
            .turn = "t2",
            .kind = .user_message,
            .status = .completed,
            .data = user2.value,
        },
    };
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    try tl.load(scratch.allocator(), .{
        .snapshot_seq = 1,
        .session = .{ .id = "s-r", .status = .idle, .last_seq = 1 },
        .items = &items,
    });

    const src: Source = .{
        .session_id = "s-r",
        .model = "m-1",
        .timeline = &tl,
        .subagents = &subs,
        .status = &st,
    };
    var view: ProfilerView = .{};
    defer view.deinit();
    try view.open_modal(testing.allocator, src);
    try testing.expectEqual(@as(u32, 0), view.range_start);
    try testing.expectEqual(@as(u32, 1), view.range_end);

    view.range_start = 0;
    view.range_end = 0;
    view.custom_range = true;
    try view.refresh(testing.allocator, src);
    try testing.expectEqual(@as(u32, 0), view.range_start);
    try testing.expectEqual(@as(u32, 0), view.range_end);
}
