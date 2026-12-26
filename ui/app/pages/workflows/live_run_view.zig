//! Live Workflow Run Monitor 1:1 with Workbench v2 Prototype Image #4:
//! - Top Live Run Bar (workflow icon + title, status pill, settled count, elapsed, spend, diff,
//!   Pause / Approve Gate / Reject Gate / Cancel Run / Edit .zon in Builder →)
//! - Center interactive dot-grid pan/zoom DAG node-graph canvas (`graph_canvas` in `.run` mode)
//! - Bottom collapsible 2-column Live Stage Drawer (`LIVE CHAT & AGENT COMMUNICATION` +
//!   `ACTIVE EXECUTION STATE · <STAGE>`)
const std = @import("std");
const titan = @import("titan");
const client = @import("ymir_client");
const subagent_tabs = @import("../chat/subagents/subagent_tabs.zig");
const subagent_activity = @import("../chat/subagents/subagent_activity.zig");
const turn_fold = @import("../chat/timeline/turn_fold.zig");
const workflow_opening = @import("../chat/timeline/workflow_opening.zig");
const graph_canvas = @import("graph_canvas.zig");

const elements = titan.elements;
const div = elements.div;
const kit = titan.components;
const Context = titan.Context;
pub const Error = graph_canvas.Error;
const ColorToken = titan.command.ColorToken;
const Tone = titan.badges.Tone;
const Tabs = subagent_tabs.Tabs;
const Meta = subagent_tabs.Meta;
const SubagentState = subagent_tabs.State;
const Timeline = client.timeline.Timeline;
const wire = client.wire;

const ID_MAX = client.client.SESSION_ID_BYTES_MAX;
const DRAWER_HEIGHT_MAX: f32 = 380;
const DRAWER_HEIGHT_MIN: f32 = 160;
const SCRIPT_EXPANDED_LINES_MAX: usize = 64;

pub const ChatFilter = enum(u8) { all, selected, comm };

pub const State = struct {
    run_id: [ID_MAX]u8 = @splat(0),
    run_len: u8 = 0,
    camera: graph_canvas.Camera = .{},
    selected_node: u16 = 0,
    chat_filter: ChatFilter = .all,
    last_member_count: u32 = 0,

    pub fn sync_run(self: *State, run_id: []const u8, member_count: u32) void {
        const same = self.run_len == run_id.len and
            std.mem.eql(u8, self.run_id[0..self.run_len], run_id);
        if (!same) {
            const n = @min(run_id.len, self.run_id.len);
            @memcpy(self.run_id[0..n], run_id[0..n]);
            self.run_len = @intCast(n);
            self.camera = .{};
            self.selected_node = if (member_count > 0) 1 else 0;
            self.chat_filter = .all;
            self.last_member_count = member_count;
            return;
        }
        if (member_count != self.last_member_count) {
            self.last_member_count = member_count;
            self.camera.needs_fit = true;
            if (self.selected_node == 0 and member_count > 0) {
                self.selected_node = 1;
            }
        }
    }
};

pub const Action = union(enum) {
    none,
    open_member: u32,
    edit_in_builder,
    control: wire.WorkflowControlAction,
};

pub const DrawOptions = struct {
    tabs: *const Tabs,
    workflow_index: u32,
    workflow_title: []const u8,
    timeline: ?*const Timeline = null,
    wall_ms: i64,
    width: f32,
    height: f32,
    state: *State,
    opening_state: *workflow_opening.State,
};

pub fn draw(ctx: *Context, opts: DrawOptions) Error!Action {
    if (opts.workflow_index >= opts.tabs.count or opts.height <= 0 or opts.width <= 0) {
        return .none;
    }

    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    const meta = &opts.tabs.meta[opts.workflow_index];
    const wf_state = opts.tabs.states[opts.workflow_index];
    const run_id = opts.tabs.session_id(opts.workflow_index);
    const generic_title = opts.workflow_title.len == 0 or
        std.mem.eql(u8, opts.workflow_title, "Workflow") or
        std.mem.eql(u8, opts.workflow_title, "Unnamed subagent");
    const resolved_title = if (!generic_title)
        opts.workflow_title
    else if (meta.workflow_name.len > 0)
        meta.workflow_name.get()
    else if (opts.workflow_title.len > 0)
        opts.workflow_title
    else
        run_id;

    opts.opening_state.reset_if_different(run_id);
    const summary = workflow_opening.collect_summary(opts.tabs, opts.workflow_index);
    opts.state.sync_run(run_id, summary.total);

    // Hydrate GraphData from live subagent_tabs children (root + phased parallel columns + unphased).
    var gdata: graph_canvas.GraphData = .{};
    var node_member_idx: [graph_canvas.NODES_MAX]?u32 = @splat(null);
    var title_bufs: [graph_canvas.NODES_MAX][subagent_activity.DISPLAY_TITLE_BUF_MAX]u8 = undefined;
    var badge_bufs: [graph_canvas.NODES_MAX][32]u8 = undefined;
    var detail_bufs: [graph_canvas.NODES_MAX][workflow_opening.DETAIL_BYTES_MAX]u8 = undefined;
    var foot_bufs: [graph_canvas.NODES_MAX][48]u8 = undefined;
    var chip_bufs: [graph_canvas.NODES_MAX][40]u8 = undefined;
    var group_bufs: [graph_canvas.GROUPS_MAX][48]u8 = undefined;

    var total_cost: f64 = meta.cost;
    var total_add: i32 = meta.diff_add;
    var total_del: i32 = meta.diff_del;
    var any_diff = meta.diff_ready;

    // Accumulate aggregate cost/diff from descendant members
    for (summary.phase_slice()) |*ph| {
        for (ph.slice()) |mid| {
            const mm = &opts.tabs.meta[mid];
            total_cost += mm.cost;
            if (mm.diff_ready) {
                total_add += mm.diff_add;
                total_del += mm.diff_del;
                any_diff = true;
            }
        }
    }
    for (summary.unphased_slice()) |mid| {
        const mm = &opts.tabs.meta[mid];
        total_cost += mm.cost;
        if (mm.diff_ready) {
            total_add += mm.diff_add;
            total_del += mm.diff_del;
            any_diff = true;
        }
    }

    var wf_dur_buf: [turn_fold.DURATION_BYTES_MAX]u8 = undefined;
    const wf_elapsed = workflow_opening.format_elapsed(meta, wf_state, opts.wall_ms, &wf_dur_buf);

    const root_foot = format_dur_cost(&foot_bufs[0], wf_elapsed, total_cost);
    const root_chip = std.mem.print(&chip_bufs[0], "{d}/{d} settled", .{ summary.settled, summary.total }) catch "";
    _ = gdata.push_node(.{
        .id = run_id,
        .title = resolved_title,
        .subtitle = if (meta.workflow_name.len > 0) meta.workflow_name.get() else "Live Workflow Run",
        .kind = .defaults,
        .kind_badge = "WorkflowSpec",
        .status = map_status(wf_state),
        .status_badge = status_badge_short(wf_state),
        .model = if (meta.model.len > 0) subagent_activity.short_model_name(meta.model.get()) else "orchestrator",
        .worktree_tag = if (meta.paused) "paused" else "live",
        .skills_label = if (summary.phase_count > 0) "phased" else "stages",
        .effort_tag = if (meta.thinking.len > 0) meta.thinking.get() else ".high",
        .chip1 = root_chip,
        .footer_left = if (root_foot.len > 0) root_foot else "live",
        .footer_right = "root",
    });

    // Previous column node range for connecting forward Bezier wires
    var prev_start: u16 = 0;
    var prev_end: u16 = 0;

    for (summary.phase_slice()) |*ph| {
        const col_start = gdata.node_count;
        var grp: graph_canvas.Group = .{
            .kind = .parallel,
            .label = if (ph.count >= 2 and gdata.group_count < graph_canvas.GROUPS_MAX)
                (std.mem.print(&group_bufs[gdata.group_count], "parallel · {s} ({d}/{d})", .{
                    ph.title,
                    ph.settled,
                    ph.count,
                }) catch ph.title)
            else
                ph.title,
        };
        for (ph.slice()) |mid| {
            const nid = push_member_node(
                &gdata,
                &node_member_idx,
                opts.tabs,
                mid,
                opts.wall_ms,
                ph.title,
                &title_bufs,
                &badge_bufs,
                &detail_bufs,
                &foot_bufs,
                &chip_bufs,
            ) orelse break;
            grp.push_member(nid);
        }
        if (gdata.node_count > col_start) {
            const col_end = gdata.node_count - 1;
            if (grp.member_count >= 2 and gdata.group_count < graph_canvas.GROUPS_MAX) {
                gdata.push_group(grp);
            }
            connect_columns(&gdata, prev_start, prev_end, col_start, col_end, ph.title);
            prev_start = col_start;
            prev_end = col_end;
        }
    }

    if (summary.unphased_count > 0) {
        const col_start = gdata.node_count;
        var grp: graph_canvas.Group = .{
            .kind = .parallel,
            .label = if (gdata.group_count < graph_canvas.GROUPS_MAX)
                (std.mem.print(&group_bufs[gdata.group_count], "parallel · stages ({d}/{d})", .{
                    summary.unphased_settled,
                    summary.unphased_count,
                }) catch "stages")
            else
                "stages",
        };
        for (summary.unphased_slice()) |mid| {
            const nid = push_member_node(
                &gdata,
                &node_member_idx,
                opts.tabs,
                mid,
                opts.wall_ms,
                "Other",
                &title_bufs,
                &badge_bufs,
                &detail_bufs,
                &foot_bufs,
                &chip_bufs,
            ) orelse break;
            grp.push_member(nid);
        }
        if (gdata.node_count > col_start) {
            const col_end = gdata.node_count - 1;
            if (grp.member_count >= 2 and gdata.group_count < graph_canvas.GROUPS_MAX) {
                gdata.push_group(grp);
            }
            connect_columns(&gdata, prev_start, prev_end, col_start, col_end, "ok");
        }
    }

    if (opts.state.selected_node >= gdata.node_count) {
        opts.state.selected_node = if (gdata.node_count > 1) 1 else 0;
    }
    gdata.selected_node = opts.state.selected_node;

    const outer_id = try ctx.make_id(@src(), .none);
    var action: Action = .none;

    var root_tree = elements.open(ctx);
    const root = try root_tree.begin_free(ctx, div().with_id(outer_id)
        .tag("workflow_opening")
        .flex_col().w(.{ .fixed = opts.width }).h(.{ .fixed = opts.height })
        .min_w(0).min_h(0)
        .fill_override(tokens.canvas)
        .overflow_hidden());
    defer root.end(ctx);

    // 1. Top Live Run Bar
    const bar_action = try draw_top_run_bar(
        ctx,
        opts,
        resolved_title,
        meta,
        wf_state,
        &summary,
        wf_elapsed,
        total_cost,
        any_diff,
        total_add,
        total_del,
        tokens,
    );
    if (bar_action != .none) action = bar_action;

    // 2. Center Interactive Dot-Grid Pan/Zoom DAG Canvas (hidden only in ultra-short viewports)
    const compact_h = opts.height < 260;
    if (!compact_h) {
        var canvas_wrap_tree = elements.open(ctx);
        const canvas_wrap = try canvas_wrap_tree.begin_free(ctx, div().at(@src())
            .flex_col().w(.grow).h(.grow).min_w(0).min_h(0)
            .p(.xs));
        defer canvas_wrap.end(ctx);

        const canvas_act = try graph_canvas.draw(ctx, &gdata, &opts.state.camera, .{
            .mode = .run,
            .tag_prefix = "wf_live",
            .show_hud = opts.width >= 520,
            .allow_drag_nodes = false,
        });
        switch (canvas_act) {
            .none => {},
            .select_node => |nid| {
                opts.state.selected_node = nid;
                ctx.refresh(@src());
            },
            .open_stage_chat => |ev| {
                if (ev.member_idx) |mid| {
                    action = .{ .open_member = mid };
                }
            },
            .move_node, .camera_changed, .toggle_detail_collapsed => {},
        }
    }

    // 3. Bottom Collapsible Live Stage Drawer (2-column split matching Prototype Image #4)
    if (!opts.state.camera.detail_collapsed) {
        const drawer_h: f32 = if (compact_h)
            @max(80, opts.height - 44)
        else
            std.math.clamp(opts.height * 0.44, DRAWER_HEIGHT_MIN, DRAWER_HEIGHT_MAX);
        const sel_member: ?u32 = if (opts.state.selected_node < gdata.node_count)
            node_member_idx[opts.state.selected_node]
        else
            null;
        const drawer_act = try draw_live_stage_drawer(
            ctx,
            opts,
            &summary,
            &gdata,
            &node_member_idx,
            sel_member,
            drawer_h,
            tokens,
        );
        if (drawer_act != .none) action = drawer_act;
    }

    opts.opening_state.height = opts.height;
    return action;
}

fn draw_top_run_bar(
    ctx: *Context,
    opts: DrawOptions,
    title: []const u8,
    meta: *const Meta,
    wf_state: SubagentState,
    summary: *const workflow_opening.Summary,
    wf_elapsed: []const u8,
    total_cost: f64,
    any_diff: bool,
    total_add: i32,
    total_del: i32,
    tokens: titan.themes.SemanticTokens,
) Error!Action {
    var action: Action = .none;
    const badge = workflow_opening.workflow_status_badge(meta, wf_state);

    var bar_tree = elements.open(ctx);
    const bar = try bar_tree.begin_free(ctx, div().at(@src())
        .tag("workflow_opening_header")
        .flex_row().w(.grow).items_center().px(.sm).py(.xs).gap(.sm)
        .border_1().border_sides(.{ .bottom = true })
        .fill_override(tokens.surface_2).border_rgba(tokens.border_soft)
        .overflow_x_hidden());
    defer bar.end(ctx);

    {
        var head_els = elements.open(ctx);
        defer head_els.close();
        try head_els.lower(ctx, kit.Icon.new(.layers_2).text_color(badge.icon_color));
        try head_els.lower(ctx, kit.Label.medium(title).tag("workflow_opening_title").whitespace_nowrap());
        try head_els.lower(ctx, kit.Badge.new(badge.label, badge.tone).tag("workflow_opening_status"));
        if (summary.total > 0) {
            var count_buf: [24]u8 = undefined;
            const count_txt = std.mem.print(&count_buf, "{d}/{d}", .{ summary.settled, summary.total }) catch "";
            if (count_txt.len > 0) {
                try head_els.lower(ctx, kit.Label.small(count_txt)
                    .tag("workflow_opening_count")
                    .text_color(.muted)
                    .whitespace_nowrap());
            }
        }
    }

    if (opts.width >= 600) {
        var stats_buf: [96]u8 = undefined;
        const stats_txt = format_run_stats(&stats_buf, wf_elapsed, total_cost, any_diff, total_add, total_del);
        if (stats_txt.len > 0) {
            _ = try titan.label(ctx, @src(), stats_txt, .{
                .role = .small,
                .ink_override = tokens.muted,
                .wrap = .none,
            });
        }
    }

    try titan.spacer(ctx, @src(), .none);

    if (opts.width >= 660) {
        const is_live = wf_state.is_live();
        if (is_live) {
            const pause_lbl = if (meta.paused) "▶ Resume Run" else "⏸ Pause Run";
            if (try titan.Button.draw(ctx, @src(), pause_lbl, .{
                .tag = "wf_live_pause",
                .variant = .subtle,
                .size = .compact,
                .role = .small,
            })) {
                action = .{ .control = if (meta.paused) .@"resume" else .pause };
            }
            if (opts.width >= 820) {
                if (try titan.Button.draw(ctx, @src(), "✓ Approve Gate", .{
                    .tag = "wf_live_approve",
                    .variant = .subtle,
                    .size = .compact,
                    .role = .small,
                })) {
                    action = .{ .control = .approve_gate };
                }
                if (try titan.Button.draw(ctx, @src(), "✕ Reject Gate", .{
                    .tag = "wf_live_reject",
                    .variant = .subtle,
                    .size = .compact,
                    .role = .small,
                })) {
                    action = .{ .control = .reject_gate };
                }
            }
            if (try titan.Button.draw(ctx, @src(), "Cancel Run", .{
                .tag = "wf_live_cancel",
                .variant = .subtle,
                .size = .compact,
                .role = .small,
            })) {
                action = .{ .control = .cancel };
            }
        }
    }
    if (opts.width >= 480) {
        if (try titan.Button.draw(ctx, @src(), "Edit .zon in Builder →", .{
            .tag = "wf_live_edit_builder",
            .variant = .secondary,
            .size = .compact,
            .role = .small,
        })) {
            action = .edit_in_builder;
        }
    }

    return action;
}

fn draw_live_stage_drawer(
    ctx: *Context,
    opts: DrawOptions,
    summary: *const workflow_opening.Summary,
    gdata: *const graph_canvas.GraphData,
    node_member_idx: *const [graph_canvas.NODES_MAX]?u32,
    sel_member: ?u32,
    drawer_h: f32,
    tokens: titan.themes.SemanticTokens,
) Error!Action {
    var action: Action = .none;
    const sel_node = if (opts.state.selected_node < gdata.node_count)
        &gdata.nodes[opts.state.selected_node]
    else
        &gdata.nodes[0];

    var card_tree = elements.open(ctx);
    const card = try card_tree.begin_free(ctx, div().at(@src())
        .tag("workflow_opening_card")
        .flex_col().w(.grow).h(.{ .fixed = drawer_h }).min_w(0).min_h(0)
        .border_1().border_sides(.{ .top = true })
        .fill_override(tokens.canvas).border_rgba(tokens.border_soft)
        .overflow_hidden());
    defer card.end(ctx);

    // Drawer header bar
    {
        var hdr_tree = elements.open(ctx);
        const hdr = try hdr_tree.begin_free(ctx, div().at(@src())
            .flex_row().w(.grow).items_center().px(.sm).py(.xs).gap(.sm)
            .border_1().border_sides(.{ .bottom = true })
            .fill_override(tokens.surface_2).border_rgba(tokens.border_soft)
            .overflow_x_hidden());
        defer hdr.end(ctx);

        try titan.Badge.draw(ctx, @src(), sel_node.kind_badge, .{
            .tone = if (sel_member != null) .accent else .neutral,
        });
        _ = try titan.label(ctx, @src(), sel_node.title, .{
            .role = .small,
            .ink_override = tokens.strong,
            .wrap = .none,
        });
        if (opts.width >= 600) {
            var info_buf: [96]u8 = undefined;
            const info = std.mem.print(&info_buf, "{s} · {s}", .{
                sel_node.model,
                sel_node.worktree_tag,
            }) catch sel_node.model;
            _ = try titan.label(ctx, @src(), info, .{
                .role = .small,
                .ink_override = tokens.muted,
                .wrap = .none,
            });
        }

        try titan.spacer(ctx, @src(), .none);

        if (sel_member) |mid| {
            var open_buf: [64]u8 = undefined;
            const open_lbl = std.mem.print(&open_buf, "Open {s} Chat →", .{
                titan.markdown.clip_utf8(sel_node.title, 20),
            }) catch "Open Chat →";
            if (try titan.Button.draw(ctx, @src(), open_lbl, .{
                .tag = "wf_live_open_chat",
                .variant = .primary,
                .size = .compact,
                .role = .small,
            })) {
                action = .{ .open_member = mid };
            }
        }
        if (opts.width >= 520) {
            if (try titan.Button.draw(ctx, @src(), "Steer Stage ⌄", .{
                .tag = "wf_live_collapse",
                .variant = .subtle,
                .size = .compact,
                .role = .small,
            })) {
                opts.state.camera.detail_collapsed = true;
                ctx.refresh(@src());
            }
        }
    }

    // Drawer body: side-by-side 2-column when wide (>= 840px), stacked when medium (520..840px)
    const side_by_side = opts.width >= 840;
    const show_exec_panel = opts.width >= 520;
    var body_tree = elements.open(ctx);
    const body = try body_tree.begin_free(ctx, if (side_by_side)
        div().at(@src()).flex_row().w(.grow).h(.grow).min_w(0).min_h(0)
            .p(.sm).gap(.sm).overflow_hidden()
    else
        div().at(@src()).flex_col().w(.grow).h(.grow).min_w(0).min_h(0)
            .p(.sm).gap(.xs).overflow_hidden());
    defer body.end(ctx);
    // Left Column: LIVE CHAT & AGENT COMMUNICATION + phase-grouped member activity + script preview
    {
        var left_tree = elements.open(ctx);
        const left = try left_tree.begin_free(ctx, div().at(@src())
            .flex_col().w(.grow).h(.grow).min_w(0).min_h(0)
            .p(.sm).gap(.xs).rounded(.field).border_1()
            .fill_override(tokens.surface).border_rgba(tokens.border_soft)
            .overflow_y_scroll());
        defer left.end(ctx);

        // Header + Filter tabs
        if (opts.width >= 480) {
            var ch_tree = elements.open(ctx);
            const ch = try ch_tree.begin_free(ctx, div().at(@src())
                .flex_row().w(.grow).items_center().gap(.xs)
                .pb(.xs).border_1().border_sides(.{ .bottom = true })
                .border_rgba(tokens.border_soft)
                .overflow_x_hidden());
            defer ch.end(ctx);

            _ = try titan.label(ctx, @src(), "LIVE CHAT & AGENT COMMUNICATION", .{
                .role = .small,
                .ink_override = tokens.faint,
                .wrap = .none,
            });
            try titan.spacer(ctx, @src(), .none);

            const filter_labels = [_][]const u8{ "All", "Stage", "Handoffs & Mail" };
            var f_idx: u32 = @backingInt(opts.state.chat_filter);
            if (try titan.Segmented.new(&f_idx, &filter_labels)
                .tag("wf_live_chat_filter")
                .accessible_label("Live communication filter")
                .show(ctx, @src()))
            {
                opts.state.chat_filter = @fromBackingInt(@as(u8, @intCast(f_idx)));
                ctx.refresh(@src());
            }
        }

        // Phase-grouped live member activity rows (preserving workflow_phase_N & workflow_member_M tags)
        var phase_tag_idx: u32 = 0;
        for (summary.phase_slice()) |*ph| {
            const clicked = try draw_phase_group(
                ctx,
                opts.tabs,
                ph.title,
                ph.slice(),
                ph.settled,
                phase_tag_idx,
                opts.wall_ms,
                opts.state.chat_filter,
                sel_member,
            );
            if (clicked) |mid| action = .{ .open_member = mid };
            phase_tag_idx += 1;
        }
        if (summary.unphased_count > 0) {
            const clicked = try draw_phase_group(
                ctx,
                opts.tabs,
                "Other",
                summary.unphased_slice(),
                summary.unphased_settled,
                phase_tag_idx,
                opts.wall_ms,
                opts.state.chat_filter,
                sel_member,
            );
            if (clicked) |mid| action = .{ .open_member = mid };
        }

        // Collapsible workflow script preview (matching workflow_opening_test invariants)
        const wf_meta = &opts.tabs.meta[opts.workflow_index];
        const script = workflow_opening.extract_script(opts.timeline, wf_meta.task.get());
        if (script.len > 0) {
            const run_id = opts.tabs.session_id(opts.workflow_index);
            const script_long = workflow_opening.is_long_script(script);
            const expanded = opts.opening_state.is_script_expanded(run_id);
            try draw_script_preview(ctx, script, script_long, expanded, run_id, opts.opening_state);
        }
    }

    // Right Column: ACTIVE EXECUTION STATE · <STAGE>
    if (show_exec_panel) {
        const right_w = @min(ctx.metrics.px(360, 36), opts.width * 0.36);
        const stacked_h = ctx.metrics.px(88, 5);
        var right_tree = elements.open(ctx);
        const right = try right_tree.begin_free(ctx, if (side_by_side)
            div().at(@src())
                .flex_col().w(.{ .fixed = right_w }).h(.grow).min_w(0).min_h(0)
                .p(.sm).gap(.xs).rounded(.field).border_1()
                .fill_override(tokens.surface).border_rgba(tokens.border_soft)
                .overflow_y_scroll()
        else
            div().at(@src())
                .flex_col().w(.grow).h(.{ .fixed = stacked_h }).min_w(0).min_h(0)
                .p(.xs).gap(.xs).rounded(.field).border_1()
                .fill_override(tokens.surface).border_rgba(tokens.border_soft)
                .overflow_y_scroll());
        defer right.end(ctx);

        var hdr_buf: [64]u8 = undefined;
        const hdr_txt = std.mem.print(&hdr_buf, "ACTIVE EXECUTION STATE · {s}", .{
            titan.markdown.clip_utf8(sel_node.title, 24),
        }) catch "ACTIVE EXECUTION STATE";
        _ = try titan.label(ctx, @src(), hdr_txt, .{
            .role = .small,
            .ink_override = tokens.faint,
            .wrap = .none,
        });

        _ = try titan.label(ctx, @src(), if (sel_node.subtitle.len > 0) sel_node.subtitle else "Waiting for stage telemetry…", .{
            .role = .small,
            .ink_override = tokens.strong,
        });

        // Mono active command / tool box
        {
            var cmd_buf: [140]u8 = undefined;
            const raw_cmd = if (sel_member) |mid| blk: {
                const mm = &opts.tabs.meta[mid];
                if (mm.tool_call.len > 0) break :blk mm.tool_call.get();
                if (mm.task.len > 0) break :blk mm.task.get();
                break :blk sel_node.subtitle;
            } else opts.tabs.meta[opts.workflow_index].tool_call.get();
            const cmd_txt = if (raw_cmd.len > 0)
                (std.mem.print(&cmd_buf, "$ {s}", .{titan.markdown.clip_utf8(raw_cmd, 120)}) catch raw_cmd)
            else
                "$ idle";

            var box_tree = elements.open(ctx);
            const cbox = try box_tree.begin_free(ctx, div().at(@src())
                .w(.grow).min_w(0).px(.sm).py(.xs).rounded(.field).border_1()
                .fill_override(tokens.surface_2).border_rgba(tokens.border_soft)
                .overflow_x_hidden());
            defer cbox.end(ctx);
            var cmd_els = elements.open(ctx);
            defer cmd_els.close();
            try cmd_els.lower(ctx, kit.Label.mono(cmd_txt).text_color(.accent_text).whitespace_nowrap());
        }

        // LIVE VERIFICATION CHECKS / Stage summary tiles
        _ = try titan.label(ctx, @src(), "LIVE VERIFICATION CHECKS & STAGES", .{
            .role = .small,
            .ink_override = tokens.faint,
            .wrap = .none,
        });

        for (gdata.node_slice(), 0..) |*nd, ni| {
            if (ni == 0) continue; // skip root
            const is_sel = ni == opts.state.selected_node;
            const tid = try ctx.make_id(@src(), .{ .number = ni });
            const hit = try titan.element.interact(ctx, @src(), tid, .{});
            var row_tree = elements.open(ctx);
            const r = try row_tree.begin_free(ctx, div().at(@src()).with_id(tid)
                .hit(hit).semantic(.button).accessible_label(nd.title)
                .flex_row().w(.grow).items_center().px(.sm).py(.xs).gap(.xs)
                .rounded(.field).border_1()
                .fill_override(if (is_sel) tokens.selection else tokens.surface_2)
                .border_rgba(if (is_sel) tokens.accent else tokens.border_soft)
                .overflow_x_hidden());
            defer r.end(ctx);

            _ = try titan.label(ctx, @src(), nd.title, .{
                .role = .small,
                .ink_override = tokens.strong,
                .wrap = .none,
            });
            try titan.spacer(ctx, @src(), .none);
            _ = try titan.label(ctx, @src(), nd.footer_left, .{
                .role = .small,
                .ink_override = tokens.muted,
                .wrap = .none,
            });
            _ = try titan.label(ctx, @src(), nd.status_badge, .{
                .role = .small,
                .ink_override = switch (nd.status) {
                    .done => tokens.success,
                    .running => tokens.accent,
                    .failed => tokens.danger,
                    .waiting => tokens.warning,
                    .idle => tokens.faint,
                },
                .wrap = .none,
            });

            if (hit.fired()) {
                opts.state.selected_node = @intCast(ni);
                if (node_member_idx[ni]) |_| {}
                ctx.refresh(@src());
            }
        }
    }

    return action;
}

fn draw_phase_group(
    ctx: *Context,
    tabs: *const Tabs,
    title: []const u8,
    members: []const u32,
    settled: u32,
    phase_index: u32,
    wall_ms: i64,
    filter: ChatFilter,
    sel_member: ?u32,
) Error!?u32 {
    var tag_buf: [32]u8 = undefined;
    const phase_tag = std.mem.print(&tag_buf, "workflow_phase_{d}", .{phase_index}) catch "";
    var count_buf: [24]u8 = undefined;
    const count_txt = std.mem.print(&count_buf, "{d}/{d}", .{ settled, members.len }) catch "";

    var clicked: ?u32 = null;
    var sec_tree = elements.open(ctx);
    const sec = try sec_tree.begin_free(ctx, div().at(@src())
        .key(phase_index).tag(phase_tag)
        .flex_col().w(.grow).min_w(0).gap(.xs));
    defer sec.end(ctx);

    // Phase header row
    {
        var h_tree = elements.open(ctx);
        const h = try h_tree.begin_free(ctx, div().at(@src()).flex_row().w(.grow).items_center().gap(.xs));
        defer h.end(ctx);
        var ph_els = elements.open(ctx);
        defer ph_els.close();
        try ph_els.lower(ctx, kit.Label.small(title).key(1).text_color(.muted).whitespace_nowrap());
        if (count_txt.len > 0) {
            try ph_els.lower(ctx, kit.Label.small(count_txt).key(2).text_color(.faint).whitespace_nowrap());
        }
    }

    for (members) |mid| {
        if (filter == .selected and sel_member != null and sel_member.? != mid) continue;
        if (filter == .comm) {
            const mm = &tabs.meta[mid];
            if (mm.result.len == 0 and mm.held.len == 0 and mm.of.len == 0) continue;
        }
        if (try draw_member_row(ctx, tabs, mid, wall_ms)) {
            clicked = mid;
        }
    }
    return clicked;
}

fn draw_member_row(
    ctx: *Context,
    tabs: *const Tabs,
    member_idx: u32,
    wall_ms: i64,
) Error!bool {
    const meta = &tabs.meta[member_idx];
    const state = tabs.states[member_idx];
    const snap = tabs.snapshot(member_idx);

    var tag_buf: [32]u8 = undefined;
    const row_tag = std.mem.print(&tag_buf, "workflow_member_{d}", .{member_idx}) catch "";

    var title_buf: [subagent_activity.DISPLAY_TITLE_BUF_MAX]u8 = undefined;
    const display_title = member_display_title(tabs, member_idx, &title_buf);

    var dur_buf: [turn_fold.DURATION_BYTES_MAX]u8 = undefined;
    const elapsed = workflow_opening.format_elapsed(meta, state, wall_ms, &dur_buf);

    var detail_buf: [workflow_opening.DETAIL_BYTES_MAX]u8 = undefined;
    const detail = workflow_opening.member_detail_line(meta, snap, &detail_buf);

    const model_raw = meta.model.get();
    const model_text = if (model_raw.len > 0)
        subagent_activity.short_model_name(model_raw)
    else
        "";

    const role_icon = subagent_activity.subagent_role_icon(meta.role, meta.specialty);
    const icon_color = member_icon_color(state);
    const status_tone = member_status_tone(state);
    const failed = state == .failed or state == .died;

    const row = try kit.ListRow.begin(ctx, @src(), .{
        .key = .{ .number = tabs.view_keys[member_idx] },
        .tag = row_tag,
        .lead = .{ .icon = .{ .icon = role_icon, .color = icon_color } },
        .title = display_title,
        .detail = model_text,
        .note = detail,
        .note_color = if (failed) .danger else .muted,
    });
    var trailing = elements.open(ctx);
    try trailing.lower(ctx, kit.Badge.new(state.caption(), status_tone).key(1));
    if (elapsed.len > 0) {
        try trailing.lower(ctx, kit.Label.small(elapsed).key(2).text_color(.faint).whitespace_nowrap());
    }
    trailing.close();
    return kit.ListRow.end(ctx, row);
}

fn draw_script_preview(
    ctx: *Context,
    script: []const u8,
    script_long: bool,
    expanded: bool,
    run_id: []const u8,
    state: *workflow_opening.State,
) Error!void {
    const shown = if (script_long and !expanded)
        workflow_opening.folded_script_preview(script)
    else
        script;

    _ = try kit.Card.new().tag("workflow_script_preview").padding(.sm).gap(.xs)
        .clip_x(true).begin(ctx, @src());
    defer kit.Card.end(ctx);
    var box = elements.open(ctx);
    defer box.close();

    if (script_long) {
        const toggle_label: []const u8 = if (expanded) "Show less" else "Show full script";
        var toggle_row = try box.begin(ctx, div().at(@src()).w(.grow).items_center().gap(.sm));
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
    const max_lines: u32 = if (expanded) SCRIPT_EXPANDED_LINES_MAX else workflow_opening.SCRIPT_FOLD_LINES;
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

fn push_member_node(
    gdata: *graph_canvas.GraphData,
    node_member_idx: *[graph_canvas.NODES_MAX]?u32,
    tabs: *const Tabs,
    mid: u32,
    wall_ms: i64,
    phase_label: []const u8,
    title_bufs: *[graph_canvas.NODES_MAX][subagent_activity.DISPLAY_TITLE_BUF_MAX]u8,
    badge_bufs: *[graph_canvas.NODES_MAX][32]u8,
    detail_bufs: *[graph_canvas.NODES_MAX][workflow_opening.DETAIL_BYTES_MAX]u8,
    foot_bufs: *[graph_canvas.NODES_MAX][48]u8,
    chip_bufs: *[graph_canvas.NODES_MAX][40]u8,
) ?u16 {
    const nid = gdata.node_count;
    if (nid >= graph_canvas.NODES_MAX) return null;

    const meta = &tabs.meta[mid];
    const st = tabs.states[mid];
    const snap = tabs.snapshot(mid);

    const title = member_display_title(tabs, mid, &title_bufs[nid]);
    const detail = workflow_opening.member_detail_line(meta, snap, &detail_bufs[nid]);
    var dur_buf: [turn_fold.DURATION_BYTES_MAX]u8 = undefined;
    const elapsed = workflow_opening.format_elapsed(meta, st, wall_ms, &dur_buf);

    const role_str = @tagName(meta.role);
    const kind_badge = std.mem.print(&badge_bufs[nid], ".agent · .{s}", .{role_str}) catch ".agent";
    const model_txt = if (meta.model.len > 0)
        subagent_activity.short_model_name(meta.model.get())
    else
        "default";
    const foot_left = format_dur_cost(&foot_bufs[nid], elapsed, meta.cost);
    const chip1 = if (meta.diff_ready)
        (std.mem.print(&chip_bufs[nid], "+{d} -{d}", .{ meta.diff_add, meta.diff_del }) catch phase_label)
    else
        phase_label;

    const pushed = gdata.push_node(.{
        .id = tabs.session_id(mid),
        .title = title,
        .subtitle = if (detail.len > 0) detail else st.caption(),
        .kind = if (meta.role == .reviewer) .check else .agent,
        .kind_badge = kind_badge,
        .status = map_status(st),
        .status_badge = status_badge_short(st),
        .model = model_txt,
        .worktree_tag = if (meta.diff_shared) "inline" else "worktree",
        .skills_label = phase_label,
        .effort_tag = if (meta.thinking.len > 0) meta.thinking.get() else ".high",
        .chip1 = chip1,
        .footer_left = if (foot_left.len > 0) foot_left else st.caption(),
        .footer_right = "Chat →",
        .chat_member_idx = mid,
    }) orelse return null;

    node_member_idx[pushed] = mid;
    return pushed;
}

fn connect_columns(
    gdata: *graph_canvas.GraphData,
    a0: u16,
    a1: u16,
    b0: u16,
    b1: u16,
    label: []const u8,
) void {
    var src = a0;
    while (src <= a1) : (src += 1) {
        var dst = b0;
        while (dst <= b1) : (dst += 1) {
            gdata.push_edge(.{
                .from = src,
                .to = dst,
                .kind = .forward,
                .label = if (src == a0 and dst == b0) label else "",
            });
        }
    }
}

fn map_status(state: SubagentState) graph_canvas.NodeStatus {
    return switch (state) {
        .done => .done,
        .running => .running,
        .queued, .sleeping => .waiting,
        .failed, .died, .cancelled => .failed,
    };
}

fn status_badge_short(state: SubagentState) []const u8 {
    return switch (state) {
        .done => "✓",
        .running => "● live",
        .sleeping => "⏸ wait",
        .queued => "○ queue",
        .failed, .died => "✕ fail",
        .cancelled => "✕ stop",
    };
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

fn format_dur_cost(buf: *[48]u8, elapsed: []const u8, cost: f64) []const u8 {
    if (elapsed.len > 0 and cost > 0.0005) {
        if (std.mem.print(buf, "{s} · ${d:.2}", .{ elapsed, cost })) |formatted| {
            return formatted;
        } else |_| {}
    }
    if (elapsed.len > 0) {
        const n = @min(elapsed.len, buf.len);
        @memcpy(buf[0..n], elapsed[0..n]);
        return buf[0..n];
    }
    if (cost > 0.0005) {
        return std.mem.print(buf, "${d:.2}", .{cost}) catch "";
    }
    return "";
}

fn format_run_stats(
    buf: *[96]u8,
    elapsed: []const u8,
    cost: f64,
    any_diff: bool,
    add: i32,
    del: i32,
) []const u8 {
    var out = std.ArrayList(u8).initBuffer(buf);
    if (elapsed.len > 0) {
        out.appendSliceBounded("Elapsed ") catch return out.items;
        out.appendSliceBounded(elapsed) catch return out.items;
    }
    if (cost > 0.0005) {
        var cb: [24]u8 = undefined;
        const cs = std.mem.print(&cb, "${d:.2}", .{cost}) catch "";
        if (out.items.len > 0) out.appendSliceBounded(" · ") catch return out.items;
        out.appendSliceBounded("Spend ") catch return out.items;
        out.appendSliceBounded(cs) catch return out.items;
    }
    if (any_diff) {
        var db: [32]u8 = undefined;
        const ds = std.mem.print(&db, "+{d} -{d}", .{ add, del }) catch "";
        if (out.items.len > 0) out.appendSliceBounded(" · ") catch return out.items;
        out.appendSliceBounded(ds) catch return out.items;
    }
    return out.items;
}
