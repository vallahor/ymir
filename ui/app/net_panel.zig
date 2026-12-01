//! Durable nets viewer panel: run selector, live graph (places, tokens, transitions, open ops),
//! history and replay scrubber, digest-fenced Markdown editor with live refusals, and controls.

const std = @import("std");
const ymui = @import("ymui");
const ymir_client = @import("ymir_client");
const controls = @import("settings_controls.zig");

const wire = ymir_client.wire;
const nets = ymir_client.nets;
const Allocator = std.mem.Allocator;
const Context = ymui.Context;
const Icon = ymui.command.Icon;
const ColorToken = ymui.command.ColorToken;
const BadgeTone = ymui.badges.Tone;
const assert = std.debug.assert;

pub const Error = ymui.context.Error || ymui.editors.Error || Allocator.Error;

pub const TOKEN_PREVIEW_MAX: u32 = 3;
pub const TOKEN_PREVIEW_BYTES_MAX: u32 = 48;
pub const ERROR_BYTES_MAX: u32 = 256;
pub const EDITOR_LINES_PIXEL: u16 = 16;
pub const EDITOR_LINES_CELL: u16 = 8;
pub const EDITOR_DECORATIONS_MAX: u32 = nets.REFUSALS_MAX;

/// Sub-view inside the selected durable net run.
pub const ViewTab = enum(u8) { graph, history, edit };

/// Fixed-size run identifier carried across requests without heap pointers.
pub const RunId = struct {
    bytes: [nets.RUN_ID_BYTES_MAX]u8 = undefined,
    len: u8 = 0,

    pub fn from_slice(src: []const u8) RunId {
        const count: u8 = @intCast(@min(src.len, nets.RUN_ID_BYTES_MAX));
        var out: RunId = .{ .len = count };
        @memcpy(out.bytes[0..count], src[0..count]);
        return out;
    }

    pub fn text(id: *const RunId) []const u8 {
        return id.bytes[0..id.len];
    }

    pub fn empty(id: *const RunId) bool {
        return id.len == 0;
    }
};

/// Fixed-size sha256 hex digest for edit fencing.
pub const Digest = struct {
    bytes: [nets.DIGEST_BYTES_MAX]u8 = undefined,
    len: u8 = 0,

    pub fn from_slice(src: []const u8) Digest {
        const count: u8 = @intCast(@min(src.len, nets.DIGEST_BYTES_MAX));
        var out: Digest = .{ .len = count };
        @memcpy(out.bytes[0..count], src[0..count]);
        return out;
    }

    pub fn text(digest: *const Digest) []const u8 {
        return digest.bytes[0..digest.len];
    }
};

pub const EditRequest = struct {
    run: RunId,
    base: Digest,
};

pub const ControlRequest = struct {
    run: RunId,
    action: wire.NetControlAction,
};

/// Wire request queued by the panel for `link.perform`.
pub const Wanted = union(enum) {
    list: ?wire.NetRunState,
    get: RunId,
    edit: EditRequest,
    control: ControlRequest,
};

const BadgeLook = struct {
    label: []const u8,
    tone: BadgeTone,
};

pub fn state_badge(state: wire.NetRunState) BadgeLook {
    return switch (state) {
        .running => .{ .label = "active", .tone = .success },
        .paused => .{ .label = "paused", .tone = .warning },
        .failed => .{ .label = "failed", .tone = .danger },
        .stopped => .{ .label = "stopped", .tone = .neutral },
        .ended => .{ .label = "done", .tone = .accent },
    };
}

pub fn handler_badge(handler: wire.NetHandler) BadgeLook {
    return switch (handler) {
        .bash => .{ .label = "bash", .tone = .warning },
        .check => .{ .label = "check", .tone = .accent },
        .worker => .{ .label = "worker", .tone = .accent },
        .msg => .{ .label = "msg", .tone = .neutral },
        .ask_user => .{ .label = "ask_user", .tone = .warning },
        .wait => .{ .label = "wait", .tone = .neutral },
        .timer => .{ .label = "timer", .tone = .neutral },
        .lua => .{ .label = "lua", .tone = .success },
    };
}

pub fn event_badge(kind: wire.NetEventKind) BadgeLook {
    return switch (kind) {
        .started => .{ .label = "started", .tone = .success },
        .fired => .{ .label = "fired", .tone = .accent },
        .settled => .{ .label = "settled", .tone = .success },
        .failed => .{ .label = "failed", .tone = .danger },
        .edited => .{ .label = "edited", .tone = .accent },
        .paused => .{ .label = "paused", .tone = .warning },
        .resumed => .{ .label = "resumed", .tone = .success },
        .stopped => .{ .label = "stopped", .tone = .neutral },
        .ended => .{ .label = "ended", .tone = .accent },
        .checkpoint => .{ .label = "checkpoint", .tone = .neutral },
    };
}

pub fn refusal_badge(kind: wire.NetRefusalKind) BadgeLook {
    return switch (kind) {
        .parse => .{ .label = "parse", .tone = .danger },
        .stale => .{ .label = "stale", .tone = .warning },
        .not_live => .{ .label = "not_live", .tone = .danger },
        .in_use => .{ .label = "in_use", .tone = .warning },
        .refused => .{ .label = "refused", .tone = .danger },
    };
}

pub fn progress_badge(progress: wire.NetProgress) BadgeLook {
    return switch (progress) {
        .fired => .{ .label = "step: fired", .tone = .success },
        .idle => .{ .label = "step: idle", .tone = .neutral },
        .ended => .{ .label = "step: ended", .tone = .accent },
        .rate_limited => .{ .label = "step: rate_limited", .tone = .warning },
        .failed => .{ .label = "step: failed", .tone = .danger },
        .not_running => .{ .label = "step: not_running", .tone = .neutral },
    };
}

pub fn can_control(state: wire.NetRunState, action: wire.NetControlAction) bool {
    return switch (action) {
        .pause => state == .running,
        .step => state == .paused,
        .@"resume" => state == .paused or state == .failed,
        .stop => state == .running or state == .paused or state == .failed,
    };
}

pub const Panel = struct {
    gpa: Allocator,
    state: nets.State,
    replay_arena: std.heap.ArenaAllocator,
    filter: ?wire.NetRunState = null,
    selected: RunId = .{},
    tab: ViewTab = .graph,
    /// Null means live head; otherwise an index into `state.detail.?.log`.
    replay_index: ?u32 = null,
    /// Backing storage for the Markdown editor, allocated lazily when needed.
    editor_bytes: std.ArrayList(u8) = .empty,
    editor_len: u32 = 0,
    editor_typed_prefix: u32 = 0,
    editor_caret_to: ?u32 = null,
    editor_undo_kept: bool = false,
    editor_undo: ymui.text_input.Undo = .{},
    editor_run: RunId = .{},
    editor_base: Digest = .{},
    editor_dirty: bool = false,
    editor_stale_digest: bool = false,
    error_bytes: [ERROR_BYTES_MAX]u8 = undefined,
    error_len: u16 = 0,
    wanted: ?Wanted = null,
    loading_list: bool = false,
    loading_detail: bool = false,

    pub fn init(gpa: Allocator) Panel {
        return .{
            .gpa = gpa,
            .state = .init(gpa),
            .replay_arena = .init(gpa),
        };
    }

    pub fn deinit(panel: *Panel) void {
        panel.state.deinit();
        panel.replay_arena.deinit();
        panel.editor_bytes.deinit(panel.gpa);
        panel.* = undefined;
    }

    pub fn on_session_change(panel: *Panel) void {
        panel.state.clear();
        panel.selected = .{};
        panel.replay_index = null;
        panel.editor_len = 0;
        panel.editor_run = .{};
        panel.editor_base = .{};
        panel.editor_dirty = false;
        panel.editor_stale_digest = false;
        panel.error_len = 0;
        panel.wanted = null;
        panel.loading_list = false;
        panel.loading_detail = false;
    }

    pub fn request_refresh(panel: *Panel) void {
        panel.state.list_stale = true;
        if (!panel.selected.empty()) panel.state.detail_stale = true;
    }

    pub fn take_wanted(panel: *Panel) ?Wanted {
        const next = panel.wanted orelse return null;
        panel.wanted = null;
        return next;
    }

    pub fn editor_text(panel: *const Panel) []const u8 {
        if (panel.editor_bytes.items.len == 0) return "";
        assert(panel.editor_len <= panel.editor_bytes.items.len);
        return panel.editor_bytes.items[0..panel.editor_len];
    }

    pub fn set_editor_text(panel: *Panel, text: []const u8) Allocator.Error!void {
        try panel.ensure_editor_storage();
        const count: u32 = @intCast(@min(text.len, nets.MARKDOWN_BYTES_MAX));
        @memcpy(panel.editor_bytes.items[0..count], text[0..count]);
        panel.editor_len = count;
        panel.editor_caret_to = count;
        panel.editor_typed_prefix = 0;
        panel.editor_dirty = true;
    }

    pub fn set_error(panel: *Panel, message: []const u8) void {
        const count: u16 = @intCast(@min(message.len, ERROR_BYTES_MAX));
        @memcpy(panel.error_bytes[0..count], message[0..count]);
        panel.error_len = count;
        panel.loading_list = false;
        panel.loading_detail = false;
    }

    pub fn clear_error(panel: *Panel) void {
        panel.error_len = 0;
    }

    pub fn error_text(panel: *const Panel) []const u8 {
        return panel.error_bytes[0..panel.error_len];
    }

    pub fn apply_list(panel: *Panel, result: wire.NetListResult) nets.ApplyError!void {
        try panel.state.apply_list(result);
        panel.loading_list = false;
        panel.error_len = 0;
        if (panel.selected.empty() and panel.state.runs.items.len > 0) {
            panel.selected = RunId.from_slice(panel.state.runs.items[0].run);
            panel.state.detail_stale = true;
        }
    }

    pub fn apply_get(
        panel: *Panel,
        scratch: Allocator,
        result: wire.NetGetResult,
    ) nets.ApplyError!void {
        try panel.state.apply_get(scratch, result);
        panel.loading_detail = false;
        panel.error_len = 0;
        panel.selected = RunId.from_slice(result.run);
        if (panel.replay_index) |idx| {
            if (idx >= result.log.len) panel.replay_index = null;
        }
        try panel.sync_editor_from_detail();
    }

    pub fn apply_edit(panel: *Panel, result: wire.NetEditResult) nets.ApplyError!void {
        try panel.state.apply_edit(result);
        panel.error_len = 0;
        if (result.ok) {
            panel.editor_base = Digest.from_slice(result.digest);
            panel.editor_dirty = false;
            panel.editor_stale_digest = false;
        } else {
            // Preserve the user's in-progress Markdown edits on every refusal.
            for (result.refusals) |refusal| {
                if (refusal.kind == .stale) {
                    panel.editor_stale_digest = true;
                    break;
                }
            }
        }
    }

    pub fn apply_control(panel: *Panel, result: wire.NetControlResult) nets.ApplyError!void {
        try panel.state.apply_control(result);
        panel.error_len = 0;
    }

    pub fn apply_updated(panel: *Panel, data: wire.NetUpdatedData) nets.ApplyError!bool {
        const changed = try panel.state.apply_updated(data);
        if (panel.editor_dirty and std.mem.eql(u8, panel.editor_run.text(), data.run)) {
            if (!std.mem.eql(u8, panel.editor_base.text(), data.digest)) {
                panel.editor_stale_digest = true;
            }
        }
        return changed;
    }

    pub fn draw(panel: *Panel, ctx: *Context, width: f32, has_session: bool) Error!void {
        _ = width;
        _ = try ymui.column_begin(ctx, @src(), .{
            .tag = "net_panel",
            .width = .grow,
            .height = .grow,
            .clip_x = true,
            .clip_y = true,
        });
        defer ymui.column_end(ctx);

        if (!has_session) {
            try draw_empty(ctx, .layers, "Open a session to inspect durable nets");
            return;
        }
        panel.queue_due_requests();

        try panel.draw_selector_bar(ctx);
        if (panel.error_len > 0) {
            _ = try ymui.alert(ctx, @src(), .{
                .tag = "net_error",
                .tone = .danger,
                .title = "Net request failed",
                .description = panel.error_text(),
            });
        }
        try panel.draw_run_list(ctx);
        try ymui.divider(ctx, @src(), .{});

        if (panel.state.detail) |*detail| {
            try panel.draw_detail(ctx, detail);
        } else if (panel.loading_list or panel.loading_detail) {
            try draw_empty(ctx, .loader_circle, "Loading durable nets…");
        } else if (panel.state.runs.items.len == 0) {
            try draw_empty(ctx, .layers, "No durable net runs");
        } else {
            try draw_empty(ctx, .layers, "Select a net run to inspect");
        }
    }

    fn queue_due_requests(panel: *Panel) void {
        if (panel.wanted != null) return;
        if (panel.state.list_stale and !panel.loading_list) {
            panel.wanted = .{ .list = panel.filter };
            panel.loading_list = true;
            return;
        }
        if (panel.state.detail_stale and !panel.loading_detail and !panel.selected.empty()) {
            panel.wanted = .{ .get = panel.selected };
            panel.loading_detail = true;
        }
    }

    fn ensure_editor_storage(panel: *Panel) Allocator.Error!void {
        if (panel.editor_bytes.items.len == nets.MARKDOWN_BYTES_MAX) return;
        try panel.editor_bytes.resize(panel.gpa, nets.MARKDOWN_BYTES_MAX);
    }

    fn sync_editor_from_detail(panel: *Panel) Allocator.Error!void {
        const detail = panel.state.detail orelse return;
        const same_run = std.mem.eql(u8, panel.editor_run.text(), detail.run);
        if (same_run and panel.editor_dirty) {
            if (!std.mem.eql(u8, panel.editor_base.text(), detail.digest)) {
                panel.editor_stale_digest = true;
            }
            return;
        }
        try panel.load_editor_from_detail(detail);
    }

    fn load_editor_from_detail(panel: *Panel, detail: nets.RunDetail) Allocator.Error!void {
        try panel.ensure_editor_storage();
        const count: u32 = @intCast(@min(detail.markdown.len, nets.MARKDOWN_BYTES_MAX));
        @memcpy(panel.editor_bytes.items[0..count], detail.markdown[0..count]);
        panel.editor_len = count;
        panel.editor_caret_to = 0;
        panel.editor_typed_prefix = 0;
        panel.editor_undo_kept = false;
        panel.editor_run = RunId.from_slice(detail.run);
        panel.editor_base = Digest.from_slice(detail.digest);
        panel.editor_dirty = false;
        panel.editor_stale_digest = false;
    }

    fn draw_selector_bar(panel: *Panel, ctx: *Context) Error!void {
        _ = try ymui.row_begin(ctx, @src(), .{
            .tag = "net_toolbar",
            .width = .grow,
            .padding = .sm,
            .gap = .xs,
            .fill = .raised,
            .align_y = .center,
            .clip_x = true,
        });
        defer ymui.row_end(ctx);

        const FilterChoice = struct {
            state: ?wire.NetRunState,
            label: []const u8,
            tag: []const u8,
        };
        const filters = [_]FilterChoice{
            .{ .state = null, .label = "All", .tag = "net_filter_all" },
            .{ .state = .running, .label = "Active", .tag = "net_filter_running" },
            .{ .state = .paused, .label = "Paused", .tag = "net_filter_paused" },
            .{ .state = .failed, .label = "Failed", .tag = "net_filter_failed" },
            .{ .state = .ended, .label = "Done", .tag = "net_filter_ended" },
        };
        for (filters, 0..) |choice, idx| {
            if (try ymui.buttons.button(ctx, @src(), choice.label, .{
                .key = .{ .number = idx },
                .tag = choice.tag,
                .variant = .subtle,
                .size = .compact,
                .on = panel.filter == choice.state,
            })) {
                panel.filter = choice.state;
                panel.state.list_stale = true;
                panel.wanted = .{ .list = choice.state };
                panel.loading_list = true;
                ctx.refresh(@src());
            }
        }
        try ymui.spacer(ctx, @src(), .none);
        if (try ymui.buttons.icon_only(ctx, @src(), .refresh, .{
            .tag = "net_refresh",
            .accessible_label = "Refresh nets",
            .tooltip_text = "Refresh nets",
            .disabled = panel.loading_list,
        })) {
            panel.state.list_stale = true;
            panel.wanted = .{ .list = panel.filter };
            panel.loading_list = true;
            ctx.refresh(@src());
        }
    }

    fn draw_run_list(panel: *Panel, ctx: *Context) Error!void {
        if (panel.state.runs.items.len == 0) return;
        _ = try ymui.column_begin(ctx, @src(), .{
            .tag = "net_run_list",
            .width = .grow,
            .padding = .xs,
            .gap = .xs,
        });
        defer ymui.column_end(ctx);

        const visible = @min(panel.state.runs.items.len, 6);
        for (panel.state.runs.items[0..visible], 0..) |run, idx| {
            const is_selected = std.mem.eql(u8, panel.selected.text(), run.run);
            var tag_buf: [24]u8 = undefined;
            const row_tag = std.mem.print(&tag_buf, "net_run_{d}", .{idx}) catch unreachable;
            var label_buf: [160]u8 = undefined;
            const label = std.mem.print(&label_buf, "{s}  {s}", .{ run.run, run.name }) catch
                run.name;

            _ = try ymui.row_begin(ctx, @src(), .{
                .key = .{ .number = idx },
                .width = .grow,
                .gap = .xs,
                .align_y = .center,
            });
            defer ymui.row_end(ctx);

            if (try ymui.buttons.button(ctx, @src(), label, .{
                .key = .{ .number = idx },
                .tag = row_tag,
                .variant = .subtle,
                .size = .compact,
                .on = is_selected,
                .full_width = true,
            })) {
                panel.selected = RunId.from_slice(run.run);
                panel.replay_index = null;
                panel.state.clear_refusals();
                panel.state.detail_stale = true;
                panel.wanted = .{ .get = panel.selected };
                panel.loading_detail = true;
                ctx.refresh(@src());
            }
            const look = state_badge(run.state);
            try ymui.badge(ctx, @src(), look.label, .{
                .key = .{ .number = idx },
                .tone = look.tone,
            });
        }
    }

    fn draw_detail(panel: *Panel, ctx: *Context, detail: *const nets.RunDetail) Error!void {
        try panel.draw_detail_header(ctx, detail);
        try panel.draw_controls_bar(ctx, detail);
        try panel.draw_view_tabs(ctx, detail);

        if (detail.error_text.len > 0) {
            _ = try ymui.alert(ctx, @src(), .{
                .tag = "net_run_error",
                .tone = .danger,
                .title = "Run failure",
                .description = detail.error_text,
            });
        }

        switch (panel.tab) {
            .graph => try panel.draw_graph_tab(ctx, detail),
            .history => try panel.draw_history_tab(ctx, detail),
            .edit => try panel.draw_edit_tab(ctx, detail),
        }
    }

    fn draw_detail_header(panel: *Panel, ctx: *Context, detail: *const nets.RunDetail) Error!void {
        _ = try ymui.row_begin(ctx, @src(), .{
            .tag = "net_header",
            .width = .grow,
            .padding_x = .sm,
            .padding_y = .xs,
            .gap = .sm,
            .align_y = .center,
        });
        defer ymui.row_end(ctx);

        _ = try ymui.label(ctx, @src(), detail.name, .{ .role = .bold, .wrap = .none });
        _ = try ymui.label(ctx, @src(), detail.run, .{
            .role = .mono,
            .color = .muted,
            .wrap = .none,
        });
        const badge = state_badge(detail.state);
        try ymui.badge(ctx, @src(), badge.label, .{ .tag = "net_state_badge", .tone = badge.tone });
        if (panel.state.last_progress) |progress| {
            const p_badge = progress_badge(progress);
            try ymui.badge(ctx, @src(), p_badge.label, .{
                .tag = "net_progress_badge",
                .tone = p_badge.tone,
            });
        }
        try ymui.spacer(ctx, @src(), .none);
        var meta_buf: [64]u8 = undefined;
        const meta = std.mem.print(
            &meta_buf,
            "seq {d} · firings {d}",
            .{ detail.seq, detail.firings },
        ) catch "";
        _ = try ymui.label(ctx, @src(), meta, .{
            .role = .small,
            .color = .muted,
            .wrap = .none,
        });
    }

    fn draw_controls_bar(panel: *Panel, ctx: *Context, detail: *const nets.RunDetail) Error!void {
        _ = try ymui.row_begin(ctx, @src(), .{
            .tag = "net_controls",
            .width = .grow,
            .padding_x = .sm,
            .padding_y = .xs,
            .gap = .xs,
            .align_y = .center,
        });
        defer ymui.row_end(ctx);

        const ControlButton = struct {
            action: wire.NetControlAction,
            label: []const u8,
            tag: []const u8,
            variant: ymui.buttons.Variant,
        };
        const items = [_]ControlButton{
            .{ .action = .pause, .label = "Pause", .tag = "net_pause", .variant = .secondary },
            .{ .action = .step, .label = "Step", .tag = "net_step", .variant = .secondary },
            .{ .action = .@"resume", .label = "Resume", .tag = "net_resume", .variant = .primary },
            .{ .action = .stop, .label = "Stop", .tag = "net_stop", .variant = .danger },
        };
        for (items, 0..) |item, idx| {
            const allowed = can_control(detail.state, item.action);
            if (try ymui.buttons.button(ctx, @src(), item.label, .{
                .key = .{ .number = idx },
                .tag = item.tag,
                .variant = item.variant,
                .size = .compact,
                .disabled = !allowed,
            })) {
                panel.wanted = .{ .control = .{
                    .run = RunId.from_slice(detail.run),
                    .action = item.action,
                } };
                ctx.refresh(@src());
            }
        }
    }

    fn draw_view_tabs(panel: *Panel, ctx: *Context, detail: *const nets.RunDetail) Error!void {
        _ = try ymui.row_begin(ctx, @src(), .{
            .tag = "net_subtabs",
            .width = .grow,
            .padding_x = .sm,
            .padding_y = .xs,
            .gap = .xs,
            .align_y = .center,
        });
        defer ymui.row_end(ctx);

        var history_buf: [32]u8 = undefined;
        const history_label = std.mem.print(
            &history_buf,
            "History ({d})",
            .{detail.log.len},
        ) catch "History";
        const edit_label = if (panel.editor_dirty) "Edit *" else "Edit";
        const specs = [_]struct { tab: ViewTab, label: []const u8, tag: []const u8 }{
            .{ .tab = .graph, .label = "Graph", .tag = "net_tab_graph" },
            .{ .tab = .history, .label = history_label, .tag = "net_tab_history" },
            .{ .tab = .edit, .label = edit_label, .tag = "net_tab_edit" },
        };
        for (specs, 0..) |spec, idx| {
            if (try ymui.buttons.button(ctx, @src(), spec.label, .{
                .key = .{ .number = idx },
                .tag = spec.tag,
                .variant = .subtle,
                .size = .compact,
                .on = panel.tab == spec.tab,
            })) {
                panel.tab = spec.tab;
                ctx.refresh(@src());
            }
        }
    }

    fn draw_graph_tab(panel: *Panel, ctx: *Context, detail: *const nets.RunDetail) Error!void {
        _ = try controls.page_column_begin(ctx, @src(), .{
            .tag = "net_graph_view",
            .key = .{ .text = detail.run },
        });
        defer controls.page_column_end(ctx);

        if (detail.purpose.len > 0) {
            _ = try ymui.label(ctx, @src(), detail.purpose, .{ .color = .muted });
        }

        _ = panel.replay_arena.reset(.retain_capacity);
        const replayed: ?nets.ReplaySnapshot = if (panel.replay_index) |idx|
            nets.replay_at(panel.replay_arena.allocator(), detail, idx) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.OutOfBounds, error.TooManyPlaces, error.TooManyTokens => null,
            }
        else
            null;

        if (replayed) |snap| {
            try panel.draw_replay_banner(ctx, snap);
        }

        _ = try ymui.label(ctx, @src(), "Places", .{ .role = .bold });
        if (replayed) |snap| {
            try draw_replay_places(ctx, detail.places, snap.places);
        } else {
            try draw_live_places(ctx, detail.places);
        }

        _ = try ymui.label(ctx, @src(), "Transitions", .{ .role = .bold });
        try draw_transitions(ctx, detail.transitions, detail.open);

        if (detail.open.len > 0) {
            _ = try ymui.label(ctx, @src(), "Open operations", .{ .role = .bold });
            try draw_open_ops(ctx, detail.open);
        }
    }

    fn draw_replay_banner(panel: *Panel, ctx: *Context, snap: nets.ReplaySnapshot) Error!void {
        var title_buf: [96]u8 = undefined;
        const mode = if (snap.complete) "full" else "partial window";
        const title = std.mem.print(
            &title_buf,
            "Replaying seq {d} ({s})",
            .{ snap.seq, mode },
        ) catch "Replaying";
        const res = try ymui.alert(ctx, @src(), .{
            .tag = "net_replay_banner",
            .tone = .warning,
            .title = title,
            .action = "Live",
            .action_tag = "net_replay_live",
        });
        if (res.action) {
            panel.replay_index = null;
            ctx.refresh(@src());
        }
    }

    fn draw_history_tab(panel: *Panel, ctx: *Context, detail: *const nets.RunDetail) Error!void {
        _ = try controls.page_column_begin(ctx, @src(), .{
            .tag = "net_history_view",
            .key = .{ .text = detail.run },
        });
        defer controls.page_column_end(ctx);

        if (detail.log.len == 0) {
            _ = try ymui.label(ctx, @src(), "No log entries recorded yet.", .{ .color = .muted });
            return;
        }

        const log_count: i32 = @intCast(detail.log.len);
        var scrub_val: i32 = if (panel.replay_index) |idx| @intCast(idx) else log_count;

        _ = try ymui.row_begin(ctx, @src(), .{
            .tag = "net_replay_bar",
            .width = .grow,
            .gap = .xs,
            .align_y = .center,
        });
        if (try ymui.buttons.button(ctx, @src(), "Prev", .{
            .tag = "net_replay_prev",
            .variant = .subtle,
            .size = .compact,
            .disabled = scrub_val <= 0,
        })) {
            panel.replay_index = @intCast(@max(0, scrub_val - 1));
            ctx.refresh(@src());
        }
        if (try ymui.slider_int(ctx, @src(), &scrub_val, .{
            .tag = "net_replay_slider",
            .accessible_label = "Replay scrubber",
            .min = 0,
            .max = log_count,
            .step = 1,
            .width = .grow,
        })) {
            panel.replay_index = if (scrub_val >= log_count) null else @intCast(scrub_val);
            ctx.refresh(@src());
        }
        if (try ymui.buttons.button(ctx, @src(), "Next", .{
            .tag = "net_replay_next",
            .variant = .subtle,
            .size = .compact,
            .disabled = scrub_val >= log_count,
        })) {
            const next_val = scrub_val + 1;
            panel.replay_index = if (next_val >= log_count) null else @intCast(next_val);
            ctx.refresh(@src());
        }
        if (try ymui.buttons.button(ctx, @src(), "Live", .{
            .tag = "net_replay_live",
            .variant = .primary,
            .size = .compact,
            .disabled = panel.replay_index == null,
        })) {
            panel.replay_index = null;
            ctx.refresh(@src());
        }
        ymui.row_end(ctx);

        if (panel.replay_index) |idx| {
            _ = panel.replay_arena.reset(.retain_capacity);
            const maybe_snap: ?nets.ReplaySnapshot = nets.replay_at(
                panel.replay_arena.allocator(),
                detail,
                idx,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.OutOfBounds, error.TooManyPlaces, error.TooManyTokens => null,
            };
            if (maybe_snap) |snap| try draw_replay_card(ctx, snap);
        }

        _ = try ymui.label(ctx, @src(), "Log entries", .{ .role = .bold });
        for (detail.log, 0..) |entry, idx| {
            const is_active = if (panel.replay_index) |sel| sel == idx else false;
            var tag_buf: [24]u8 = undefined;
            const row_tag = std.mem.print(&tag_buf, "net_log_{d}", .{idx}) catch unreachable;
            var summary_buf: [160]u8 = undefined;
            const summary = format_log_summary(&summary_buf, entry);

            _ = try ymui.row_begin(ctx, @src(), .{
                .key = .{ .number = idx },
                .width = .grow,
                .gap = .xs,
                .align_y = .center,
            });
            defer ymui.row_end(ctx);

            const kind_look = event_badge(entry.kind);
            try ymui.badge(ctx, @src(), kind_look.label, .{
                .key = .{ .number = idx },
                .tone = kind_look.tone,
            });
            if (try ymui.buttons.button(ctx, @src(), summary, .{
                .key = .{ .number = idx },
                .tag = row_tag,
                .variant = .subtle,
                .size = .compact,
                .on = is_active,
                .full_width = true,
            })) {
                panel.replay_index = @intCast(idx);
                ctx.refresh(@src());
            }
        }
    }

    fn draw_edit_tab(panel: *Panel, ctx: *Context, detail: *const nets.RunDetail) Error!void {
        try panel.ensure_editor_storage();
        _ = try controls.page_column_begin(ctx, @src(), .{
            .tag = "net_edit_view",
            .key = .{ .text = detail.run },
        });
        defer controls.page_column_end(ctx);

        _ = try ymui.row_begin(ctx, @src(), .{
            .tag = "net_edit_bar",
            .width = .grow,
            .gap = .xs,
            .align_y = .center,
        });
        if (try ymui.buttons.button(ctx, @src(), "Apply edit", .{
            .tag = "net_edit_save",
            .variant = .primary,
            .size = .compact,
            .disabled = !panel.editor_dirty and panel.state.refusals.len == 0,
        })) {
            panel.wanted = .{ .edit = .{
                .run = RunId.from_slice(detail.run),
                .base = panel.editor_base,
            } };
            ctx.refresh(@src());
        }
        if (try ymui.buttons.button(ctx, @src(), "Revert", .{
            .tag = "net_edit_revert",
            .variant = .secondary,
            .size = .compact,
            .disabled = !panel.editor_dirty and !panel.editor_stale_digest,
        })) {
            try panel.load_editor_from_detail(detail.*);
            panel.state.clear_refusals();
            ctx.refresh(@src());
        }
        try ymui.spacer(ctx, @src(), .none);
        const short_digest = panel.editor_base.text()[0..@min(panel.editor_base.len, 12)];
        var dig_buf: [32]u8 = undefined;
        const dig_label = std.mem.print(&dig_buf, "base {s}", .{short_digest}) catch "";
        _ = try ymui.label(ctx, @src(), dig_label, .{
            .role = .mono,
            .color = .muted,
            .wrap = .none,
        });
        ymui.row_end(ctx);

        if (panel.editor_stale_digest) {
            const stale_res = try ymui.alert(ctx, @src(), .{
                .tag = "net_edit_stale",
                .tone = .warning,
                .title = "Net changed on server",
                .description = "Your edits are preserved. Reload to rebase onto latest digest.",
                .action = "Reload",
                .action_tag = "net_edit_reload",
            });
            if (stale_res.action) {
                try panel.load_editor_from_detail(detail.*);
                panel.state.clear_refusals();
                ctx.refresh(@src());
            }
        }

        if (panel.state.refusals.len > 0) {
            try draw_refusals(ctx, panel.state.refusals);
        }

        var decor_buf: [EDITOR_DECORATIONS_MAX]ymui.editors.Decoration = undefined;
        const decorations = build_refusal_decorations(
            panel.editor_text(),
            panel.state.refusals,
            &decor_buf,
        );

        var text_buf: ymui.text_input.TextBuffer = .{
            .bytes = panel.editor_bytes.items,
            .len = panel.editor_len,
            .typed_prefix = panel.editor_typed_prefix,
            .caret_to = panel.editor_caret_to,
            .undo_kept = panel.editor_undo_kept,
        };
        const editor_lines: u16 = if (ctx.metrics.unit == .pixel)
            EDITOR_LINES_PIXEL
        else
            EDITOR_LINES_CELL;
        const res = try ymui.editor(ctx, @src(), &text_buf, null, .{
            .tag = "net_editor",
            .input_tag = "net_editor_input",
            .label = "Net Markdown",
            .lines = editor_lines,
            .line_numbers = true,
            .current_line = true,
            .decorations = decorations,
            .undo = &panel.editor_undo,
        });
        panel.editor_len = text_buf.len;
        panel.editor_typed_prefix = text_buf.typed_prefix;
        panel.editor_caret_to = text_buf.caret_to;
        panel.editor_undo_kept = text_buf.undo_kept;
        if (res.input.changed) {
            panel.editor_dirty = true;
            ctx.refresh(@src());
        }
    }
};

fn draw_empty(ctx: *Context, icon: Icon, title: []const u8) Error!void {
    _ = try ymui.column_begin(ctx, @src(), .{
        .width = .grow,
        .height = .grow,
        .align_x = .center,
        .align_y = .center,
        .padding = .lg,
        .gap = .sm,
    });
    defer ymui.column_end(ctx);
    _ = try ymui.label(ctx, @src(), icon.glyph(), .{ .icon = icon, .color = .muted });
    _ = try ymui.label(ctx, @src(), title, .{ .tag = "net_notice", .role = .bold });
}

fn draw_live_places(ctx: *Context, places: []const nets.Place) Error!void {
    if (places.len == 0) {
        _ = try ymui.label(ctx, @src(), "No places", .{ .color = .muted });
        return;
    }
    for (places, 0..) |place, idx| {
        try draw_place_card(ctx, idx, place.name, place.capacity, place.note, place.tokens);
    }
}

fn draw_replay_places(
    ctx: *Context,
    live_places: []const nets.Place,
    replay_places: []const nets.ReplayPlace,
) Error!void {
    for (replay_places, 0..) |place, idx| {
        const note = if (idx < live_places.len) live_places[idx].note else "";
        try draw_place_card(ctx, idx, place.name, place.capacity, note, place.tokens);
    }
}

fn draw_place_card(
    ctx: *Context,
    idx: usize,
    name: []const u8,
    capacity: i64,
    note: []const u8,
    tokens: []const []const u8,
) Error!void {
    var tag_buf: [24]u8 = undefined;
    const tag = std.mem.print(&tag_buf, "net_place_{d}", .{idx}) catch unreachable;
    _ = try ymui.column_begin(ctx, @src(), .{
        .key = .{ .number = idx },
        .tag = tag,
        .width = .grow,
        .padding = .sm,
        .gap = .xs,
        .fill = .raised,
        .border = .thin,
        .radius = .round,
    });
    defer ymui.column_end(ctx);

    _ = try ymui.row_begin(ctx, @src(), .{
        .width = .grow,
        .gap = .xs,
        .align_y = .center,
    });
    _ = try ymui.label(ctx, @src(), name, .{ .role = .bold, .wrap = .none });
    var count_buf: [40]u8 = undefined;
    const count_text = if (capacity > 0)
        std.mem.print(&count_buf, "{d}/{d}", .{ tokens.len, capacity }) catch "?"
    else
        std.mem.print(&count_buf, "{d}", .{tokens.len}) catch "?";
    const tone: BadgeTone = if (capacity > 0 and tokens.len >= @as(usize, @intCast(capacity)))
        .warning
    else if (tokens.len > 0)
        .accent
    else
        .neutral;
    try ymui.badge(ctx, @src(), count_text, .{ .tone = tone });
    if (note.len > 0) {
        _ = try ymui.label(ctx, @src(), note, .{ .role = .small, .color = .muted });
    }
    ymui.row_end(ctx);

    if (tokens.len == 0) {
        _ = try ymui.label(ctx, @src(), "(empty)", .{ .role = .small, .color = .muted });
        return;
    }
    const preview = @min(tokens.len, TOKEN_PREVIEW_MAX);
    for (tokens[0..preview], 0..) |tok, tok_idx| {
        var preview_buf: [TOKEN_PREVIEW_BYTES_MAX + 4]u8 = undefined;
        const shown = truncate_preview(&preview_buf, tok);
        _ = try ymui.label(ctx, @src(), shown, .{
            .key = .{ .number = tok_idx },
            .role = .mono,
            .color = .text,
        });
    }
    if (tokens.len > preview) {
        var more_buf: [32]u8 = undefined;
        const more = std.mem.print(&more_buf, "+{d} more", .{tokens.len - preview}) catch "";
        _ = try ymui.label(ctx, @src(), more, .{ .role = .small, .color = .muted });
    }
}

fn draw_transitions(
    ctx: *Context,
    transitions: []const nets.Transition,
    open_ops: []const nets.OpenOp,
) Error!void {
    if (transitions.len == 0) {
        _ = try ymui.label(ctx, @src(), "No transitions parsed", .{ .color = .muted });
        return;
    }
    for (transitions, 0..) |tr, idx| {
        var tag_buf: [24]u8 = undefined;
        const tag = std.mem.print(&tag_buf, "net_trans_{d}", .{idx}) catch unreachable;
        _ = try ymui.column_begin(ctx, @src(), .{
            .key = .{ .number = idx },
            .tag = tag,
            .width = .grow,
            .padding = .sm,
            .gap = .xs,
            .fill = .raised,
            .border = .thin,
            .radius = .round,
        });
        defer ymui.column_end(ctx);

        _ = try ymui.row_begin(ctx, @src(), .{
            .width = .grow,
            .gap = .xs,
            .align_y = .center,
        });
        _ = try ymui.label(ctx, @src(), tr.name, .{ .role = .bold, .wrap = .none });
        const h_look = handler_badge(tr.handler);
        try ymui.badge(ctx, @src(), h_look.label, .{ .tone = h_look.tone });
        var open_for_tr: u32 = 0;
        for (open_ops) |op| {
            if (std.mem.eql(u8, op.transition, tr.name)) open_for_tr += 1;
        }
        if (open_for_tr > 0) {
            var open_buf: [32]u8 = undefined;
            const open_txt = std.mem.print(&open_buf, "{d} open", .{open_for_tr}) catch "open";
            try ymui.badge(ctx, @src(), open_txt, .{ .tone = .warning });
        }
        ymui.row_end(ctx);

        var arc_buf: [256]u8 = undefined;
        const arcs = format_arcs(&arc_buf, tr);
        _ = try ymui.label(ctx, @src(), arcs, .{ .role = .mono, .color = .muted });
        if (tr.note.len > 0) {
            _ = try ymui.label(ctx, @src(), tr.note, .{ .role = .small, .color = .muted });
        }
    }
}

fn draw_open_ops(ctx: *Context, ops: []const nets.OpenOp) Error!void {
    for (ops, 0..) |op, idx| {
        var tag_buf: [24]u8 = undefined;
        const tag = std.mem.print(&tag_buf, "net_op_{d}", .{idx}) catch unreachable;
        _ = try ymui.column_begin(ctx, @src(), .{
            .key = .{ .number = idx },
            .tag = tag,
            .width = .grow,
            .padding = .sm,
            .gap = .xs,
            .fill = .raised,
            .border = .thin,
            .radius = .round,
        });
        defer ymui.column_end(ctx);

        _ = try ymui.row_begin(ctx, @src(), .{
            .width = .grow,
            .gap = .xs,
            .align_y = .center,
        });
        _ = try ymui.label(ctx, @src(), op.id, .{ .role = .mono, .color = .strong, .wrap = .none });
        _ = try ymui.label(ctx, @src(), op.transition, .{ .role = .bold, .wrap = .none });
        const h_look = handler_badge(op.handler);
        try ymui.badge(ctx, @src(), h_look.label, .{ .tone = h_look.tone });
        ymui.row_end(ctx);

        if (op.args.len > 0) {
            var args_buf: [TOKEN_PREVIEW_BYTES_MAX + 4]u8 = undefined;
            _ = try ymui.label(ctx, @src(), truncate_preview(&args_buf, op.args), .{
                .role = .mono,
                .color = .muted,
            });
        }
        if (op.res.len > 0) {
            var res_buf: [TOKEN_PREVIEW_BYTES_MAX + 12]u8 = undefined;
            const res_text = std.mem.print(
                &res_buf,
                "saved res: {s}",
                .{op.res[0..@min(op.res.len, TOKEN_PREVIEW_BYTES_MAX)]},
            ) catch op.res;
            _ = try ymui.label(ctx, @src(), res_text, .{ .role = .small, .color = .warning });
        }
    }
}

fn draw_replay_card(ctx: *Context, snap: nets.ReplaySnapshot) Error!void {
    _ = try ymui.column_begin(ctx, @src(), .{
        .tag = "net_replay_snapshot",
        .width = .grow,
        .padding = .sm,
        .gap = .xs,
        .fill = .raised,
        .border = .thin,
        .radius = .round,
    });
    defer ymui.column_end(ctx);

    _ = try ymui.row_begin(ctx, @src(), .{
        .width = .grow,
        .gap = .xs,
        .align_y = .center,
    });
    var head_buf: [64]u8 = undefined;
    const head = std.mem.print(
        &head_buf,
        "seq {d} · firings {d} · open {d}",
        .{ snap.seq, snap.firings, snap.open_count },
    ) catch "";
    _ = try ymui.label(ctx, @src(), head, .{ .role = .bold, .wrap = .none });
    const s_look = state_badge(snap.state);
    try ymui.badge(ctx, @src(), s_look.label, .{ .tone = s_look.tone });
    const k_look = event_badge(snap.kind);
    try ymui.badge(ctx, @src(), k_look.label, .{ .tone = k_look.tone });
    ymui.row_end(ctx);

    for (snap.places, 0..) |place, idx| {
        var row_buf: [96]u8 = undefined;
        const row = if (place.capacity > 0)
            std.mem.print(
                &row_buf,
                "{s}: {d}/{d} tokens",
                .{ place.name, place.tokens.len, place.capacity },
            ) catch place.name
        else
            std.mem.print(&row_buf, "{s}: {d} tokens", .{ place.name, place.tokens.len }) catch
                place.name;
        _ = try ymui.label(ctx, @src(), row, .{
            .key = .{ .number = idx },
            .role = .mono,
            .color = .muted,
        });
    }
}

fn draw_refusals(ctx: *Context, refusals: []const nets.Refusal) Error!void {
    _ = try ymui.column_begin(ctx, @src(), .{
        .tag = "net_refusals",
        .width = .grow,
        .padding = .sm,
        .gap = .xs,
        .fill = .raised,
        .border = .thin,
        .radius = .round,
    });
    defer ymui.column_end(ctx);

    _ = try ymui.label(ctx, @src(), "Validation refusals", .{ .role = .bold, .color = .danger });
    for (refusals, 0..) |refusal, idx| {
        _ = try ymui.row_begin(ctx, @src(), .{
            .key = .{ .number = idx },
            .width = .grow,
            .gap = .xs,
            .align_y = .center,
        });
        defer ymui.row_end(ctx);

        const look = refusal_badge(refusal.kind);
        try ymui.badge(ctx, @src(), look.label, .{ .tone = look.tone });
        var loc_buf: [32]u8 = undefined;
        const loc = if (refusal.line > 0)
            std.mem.print(&loc_buf, "line {d}", .{refusal.line}) catch "line ?"
        else
            "net";
        _ = try ymui.label(ctx, @src(), loc, .{
            .role = .mono,
            .color = .danger,
            .wrap = .none,
        });
        _ = try ymui.label(ctx, @src(), refusal.text, .{ .color = .text });
    }
}

fn build_refusal_decorations(
    source: []const u8,
    refusals: []const nets.Refusal,
    out: *[EDITOR_DECORATIONS_MAX]ymui.editors.Decoration,
) []const ymui.editors.Decoration {
    if (source.len == 0 or refusals.len == 0) return &.{};
    var lines: [EDITOR_DECORATIONS_MAX]u32 = undefined;
    var line_count: usize = 0;
    for (refusals) |refusal| {
        if (refusal.line <= 0) continue;
        if (line_count >= lines.len) break;
        const num: u32 = @intCast(@min(refusal.line, nets.MARKDOWN_LINES_MAX));
        var dup = false;
        for (lines[0..line_count]) |existing| {
            if (existing == num) {
                dup = true;
                break;
            }
        }
        if (!dup) {
            lines[line_count] = num;
            line_count += 1;
        }
    }
    if (line_count == 0) return &.{};
    std.sort.insertion(u32, lines[0..line_count], {}, std.sort.asc(u32));

    var count: usize = 0;
    var current_line: u32 = 1;
    var offset: usize = 0;
    var target_idx: usize = 0;
    while (offset < source.len and
        target_idx < line_count and
        current_line <= nets.MARKDOWN_LINES_MAX)
    {
        const end = std.mem.findScalarPos(u8, source, offset, '\n') orelse source.len;
        if (current_line == lines[target_idx]) {
            if (end > offset and count < out.len) {
                out[count] = .{
                    .range = .{ .start = @intCast(offset), .end = @intCast(end) },
                    .color = .danger,
                };
                count += 1;
            }
            target_idx += 1;
        }
        if (end >= source.len) break;
        offset = end + 1;
        current_line += 1;
    }
    return out[0..count];
}

fn format_arcs(buf: *[256]u8, tr: nets.Transition) []const u8 {
    var writer: std.Io.Writer = .fixed(buf);
    write_arcs(&writer, tr) catch |err| switch (err) {
        error.WriteFailed => return writer.buffered(),
    };
    return writer.buffered();
}

fn write_arcs(writer: *std.Io.Writer, tr: nets.Transition) std.Io.Writer.Error!void {
    if (tr.in_arcs.len == 0) {
        try writer.writeAll("-");
    } else {
        for (tr.in_arcs, 0..) |arc, idx| {
            if (idx > 0) try writer.writeAll(", ");
            if (arc.weight > 1) {
                try writer.print("{s}*{d}", .{ arc.place, arc.weight });
            } else {
                try writer.writeAll(arc.place);
            }
        }
    }
    try writer.writeAll(" → ");
    if (tr.out_places.len == 0) {
        try writer.writeAll("-");
    } else {
        for (tr.out_places, 0..) |place, idx| {
            if (idx > 0) try writer.writeAll(", ");
            try writer.writeAll(place);
        }
    }
}

fn format_log_summary(buf: *[160]u8, entry: nets.LogEntry) []const u8 {
    var writer: std.Io.Writer = .fixed(buf);
    write_log_summary(&writer, entry) catch |err| switch (err) {
        error.WriteFailed => return writer.buffered(),
    };
    return writer.buffered();
}

fn write_log_summary(writer: *std.Io.Writer, entry: nets.LogEntry) std.Io.Writer.Error!void {
    try writer.print("#{d}", .{entry.seq});
    if (entry.transition.len > 0) try writer.print(" {s}", .{entry.transition});
    if (entry.number > 0) try writer.print(" op#{d}", .{entry.number});
    if (entry.author.len > 0) try writer.print(" by {s}", .{entry.author});
    if (entry.message.len > 0) try writer.print(": {s}", .{entry.message});
}

fn truncate_preview(buf: *[TOKEN_PREVIEW_BYTES_MAX + 4]u8, text: []const u8) []const u8 {
    if (text.len <= TOKEN_PREVIEW_BYTES_MAX) return text;
    var cut: usize = TOKEN_PREVIEW_BYTES_MAX;
    for (0..4) |_| {
        if (cut == 0 or (text[cut] & 0xc0) != 0x80) break;
        cut -= 1;
    }
    @memcpy(buf[0..cut], text[0..cut]);
    const ellipsis = "…";
    @memcpy(buf[cut .. cut + ellipsis.len], ellipsis);
    return buf[0 .. cut + ellipsis.len];
}
