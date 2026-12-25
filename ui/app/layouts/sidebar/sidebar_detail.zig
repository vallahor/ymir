//! Second line of a sidebar subagent row: lifecycle status, plan progress hover, and verified
//! git worktree patch counts (+N -M or "—").
const std = @import("std");
const titan = @import("titan");
const plan_view = @import("../../pages/plan/plan_view.zig");
const subagent_activity = @import("../../pages/chat/subagents/subagent_activity.zig");
const subagent_tabs = @import("../../pages/chat/subagents/subagent_tabs.zig");
const card_associations = @import("card_associations.zig");

const Allocator = std.mem.Allocator;
const Context = titan.Context;
const elements = titan.elements;
const div = elements.div;
const ColorToken = titan.command.ColorToken;
const Snapshot = subagent_activity.Snapshot;

pub const COUNT_TIP =
    "Net Git worktree changes from the merge base, including untracked text files. " ++
    "Not transcript edit totals. Shared worktree counts describe the same tree; " ++
    "do not add parent and child counts. Binary files have no line counts.";

pub const COUNT_BYTES_MAX = 40;
pub const DETAIL_BYTES_MAX = 256;
pub const WAITING_ITEMS_MAX: usize = 32;
pub const WAITING_TEXT_BYTES_MAX: usize = 128;

/// Closed set of live attention kinds unified under the sidebar "Waiting on you" indicator.
pub const WaitingKind = enum(u8) {
    approval,
    ask_user,
    wait_continue,
    mcp_auth,
    failed,

    pub fn label(kind: WaitingKind) []const u8 {
        return switch (kind) {
            .approval => "Approval",
            .ask_user => "Question",
            .wait_continue => "Continue",
            .mcp_auth => "MCP auth",
            .failed => "Error",
        };
    }

    pub fn icon(kind: WaitingKind) titan.command.Icon {
        return switch (kind) {
            .approval => .shield,
            .ask_user => .circle_alert,
            .wait_continue => .clock,
            .mcp_auth => .link,
            .failed => .circle_alert,
        };
    }

    pub fn color(kind: WaitingKind) ColorToken {
        return switch (kind) {
            .approval, .ask_user, .mcp_auth => .warning,
            .wait_continue => .accent,
            .failed => .danger,
        };
    }
};

/// One live actionable item waiting on the user, derived directly from live state.
pub const WaitingItem = struct {
    kind: WaitingKind = .approval,
    session_index: ?u32 = null,
    subagent_index: ?u32 = null,
    title_buf: [WAITING_TEXT_BYTES_MAX]u8 = undefined,
    title_len: u8 = 0,
    detail_buf: [WAITING_TEXT_BYTES_MAX]u8 = undefined,
    detail_len: u8 = 0,

    pub fn title(self: *const WaitingItem) []const u8 {
        return self.title_buf[0..self.title_len];
    }

    pub fn detail(self: *const WaitingItem) []const u8 {
        return self.detail_buf[0..self.detail_len];
    }
};

/// Bounded, stack-allocated list of live "Waiting on you" items (zero stale state, zero leaks).
pub const WaitingList = struct {
    items: [WAITING_ITEMS_MAX]WaitingItem = undefined,
    len: usize = 0,
    overflow: u32 = 0,

    pub fn clear(self: *WaitingList) void {
        self.len = 0;
        self.overflow = 0;
    }

    pub fn count(self: *const WaitingList) usize {
        return self.len + self.overflow;
    }

    pub fn slice(self: *const WaitingList) []const WaitingItem {
        return self.items[0..self.len];
    }

    pub fn append(
        self: *WaitingList,
        kind: WaitingKind,
        session_index: ?u32,
        subagent_index: ?u32,
        title_text: []const u8,
        detail_text: []const u8,
    ) void {
        if (self.len >= WAITING_ITEMS_MAX) {
            self.overflow += 1;
            return;
        }
        var item: WaitingItem = .{
            .kind = kind,
            .session_index = session_index,
            .subagent_index = subagent_index,
        };
        var strip_buf: [WAITING_TEXT_BYTES_MAX * 2]u8 = undefined;
        const clean_title = std.mem.trim(
            u8,
            card_associations.strip_markdown_links_for_preview(title_text, &strip_buf),
            " \t\r\n",
        );
        const clipped_title = card_associations.clip_grapheme_safe(clean_title, item.title_buf.len);
        @memcpy(item.title_buf[0..clipped_title.len], clipped_title);
        item.title_len = @intCast(clipped_title.len);

        const clean_detail = std.mem.trim(
            u8,
            card_associations.strip_markdown_links_for_preview(detail_text, &strip_buf),
            " \t\r\n",
        );
        const clipped_detail = card_associations.clip_grapheme_safe(
            clean_detail,
            item.detail_buf.len,
        );
        @memcpy(item.detail_buf[0..clipped_detail.len], clipped_detail);
        item.detail_len = @intCast(clipped_detail.len);

        self.items[self.len] = item;
        self.len += 1;
    }

    /// Format `"Waiting on you (N)"` or `""` when empty.
    pub fn format_header(self: *const WaitingList, buf: *[48]u8) []const u8 {
        const total = self.count();
        if (total == 0) return "";
        return std.mem.print(buf, "Waiting on you ({d})", .{total}) catch "Waiting on you";
    }
};

/// Display text for an available subagent plan, or "" when no plan is cached.
pub fn subagent_detail_progress(gpa: Allocator, maybe_plan: ?plan_view.Plan) Allocator.Error![]u8 {
    const p = maybe_plan orelse return gpa.dupe(u8, "");
    return plan_view.progress_text(gpa, p);
}

/// Require a completed plan with all steps done and zero pending or failed reviews.
pub fn subagent_plan_done(maybe_plan: ?plan_view.Plan) bool {
    const p = maybe_plan orelse return false;
    const progress = plan_view.progress(p, 0, "");
    return p.state == .done and progress.state == .complete and
        progress.review_pending == 0 and progress.review_failed == 0;
}

pub const SharedCounts = struct {
    added: []const u8,
    deleted: []const u8,
};

/// Mark shared worktree totals on the first present count ("Shared +N" or "Shared -M").
pub fn subagent_shared_counts(
    shared: bool,
    added: []const u8,
    deleted: []const u8,
    buffer: *[COUNT_BYTES_MAX]u8,
) SharedCounts {
    if (!shared) return .{ .added = added, .deleted = deleted };
    if (added.len > 0) {
        return .{
            .added = std.mem.print(buffer, "Shared {s}", .{added}) catch added,
            .deleted = deleted,
        };
    }
    if (deleted.len > 0) {
        return .{
            .added = added,
            .deleted = std.mem.print(buffer, "Shared {s}", .{deleted}) catch deleted,
        };
    }
    return .{ .added = added, .deleted = deleted };
}

pub const DiffCounts = struct {
    added: i64 = 0,
    deleted: i64 = 0,
    ready: bool = false,
    pending: bool = false,
    shared: bool = false,
};

pub const FormattedDetail = struct {
    status: []const u8,
    full_status: []const u8,
    /// Live compact model + effort badge shown while running (e.g. "Neon High" / "Opus High").
    model_badge: []const u8 = "",
    added: []const u8,
    deleted: []const u8,
    color: ColorToken,
    count_tip_note: []const u8,
};

pub const DetailBuffers = struct {
    status: [subagent_activity.STATUS_BYTES_MAX]u8 = undefined,
    full_status: [DETAIL_BYTES_MAX]u8 = undefined,
    model_badge: [card_associations.MODEL_BADGE_BYTES_MAX]u8 = undefined,
    added: [COUNT_BYTES_MAX]u8 = undefined,
    deleted: [COUNT_BYTES_MAX]u8 = undefined,
    shared: [COUNT_BYTES_MAX]u8 = undefined,
};

/// Format the subagent detail line (compact status, full hover status, color, and diff counts).
pub fn format_detail(
    snapshot: Snapshot,
    diff: DiffCounts,
    base_color: ColorToken,
    bufs: *DetailBuffers,
) FormattedDetail {
    const dep_wait = if (!snapshot.state.is_live()) snapshot.dependent_wait else .none;
    var status_raw = snapshot.state.caption();
    var failed_wait = false;
    if (snapshot.needs_you) {
        status_raw = "Awaiting cleanup";
    } else if (snapshot.is_queued()) {
        status_raw = "Queued";
    } else if (snapshot.paused) {
        status_raw = "Paused (app quit)";
    } else if (snapshot.is_sleeping()) {
        status_raw = "Waiting";
    } else if (dep_wait != .none) {
        if (snapshot.is_failed()) {
            failed_wait = true;
        } else {
            status_raw = dep_wait.caption();
        }
    }
    const reason = subagent_activity.subagent_reason_text(snapshot.reason);
    const status = if (failed_wait) blk: {
        break :blk if (reason.len > 0)
            std.mem.print(&bufs.status, "{s} · {s} · {s}", .{
                status_raw,
                dep_wait.caption(),
                reason,
            }) catch status_raw
        else
            std.mem.print(&bufs.status, "{s} · {s}", .{
                status_raw,
                dep_wait.caption(),
            }) catch status_raw;
    } else if (reason.len > 0 and !snapshot.needs_you)
        if (snapshot.is_sleeping() and std.mem.startsWith(u8, reason, "Waiting "))
            reason
        else
            std.mem.print(&bufs.status, "{s} · {s}", .{ status_raw, reason }) catch status_raw
    else
        status_raw;

    var full_buf: [subagent_activity.STATUS_BYTES_MAX]u8 = undefined;
    const base_full = subagent_activity.subagent_status_text(snapshot, &full_buf);
    const full_status = if (snapshot.cleanup == .pending)
        std.mem.print(&bufs.full_status, "{s} · Cleanup pending", .{base_full}) catch base_full
    else blk: {
        @memcpy(bufs.full_status[0..base_full.len], base_full);
        break :blk bufs.full_status[0..base_full.len];
    };

    const waiting = ((snapshot.cleanup == .waiting or snapshot.cleanup == .pending) and
        !snapshot.cleanup_active()) or dep_wait != .none;
    const color: ColorToken = if (snapshot.is_failed())
        base_color
    else if (snapshot.needs_you)
        .warning
    else if (waiting)
        .muted
    else
        base_color;

    var added: []const u8 = "";
    var deleted: []const u8 = "";
    if (diff.ready) {
        if (diff.added != 0 or diff.deleted != 0) {
            var add_num: [32]u8 = undefined;
            var del_num: [32]u8 = undefined;
            const DiffStat = titan.components.DiffStat;
            const add_s = DiffStat.compact_count(&add_num, @intCast(@max(0, diff.added)));
            const del_s = DiffStat.compact_count(&del_num, @intCast(@max(0, diff.deleted)));
            added = std.mem.print(&bufs.added, "+{s}", .{add_s}) catch "";
            deleted = std.mem.print(&bufs.deleted, "-{s}", .{del_s}) catch "";
            const marked = subagent_shared_counts(diff.shared, added, deleted, &bufs.shared);
            added = marked.added;
            deleted = marked.deleted;
        }
    } else {
        added = "—";
    }

    const note = if (diff.pending and !diff.ready)
        "Waiting"
    else if (diff.pending)
        "Updating: last verified snapshot"
    else if (!diff.ready)
        "Transcript unavailable"
    else
        "";

    const model_badge = if (snapshot.state.is_live() and snapshot.model.len > 0)
        card_associations.format_model_effort_badge(
            snapshot.model,
            snapshot.thinking,
            &bufs.model_badge,
        )
    else
        "";

    return .{
        .status = status,
        .full_status = full_status,
        .model_badge = model_badge,
        .added = added,
        .deleted = deleted,
        .color = color,
        .count_tip_note = note,
    };
}

/// Draw the subagent detail line: status left-aligned at `status_indent`, verified patch totals
/// right-aligned with tooltips for both lifecycle+plan and patch counts. A live `now` line (a
/// running tool, what holds the subagent) takes the status's place; its detail (the plan step and
/// the net) joins the status tooltip.
pub fn draw(
    ctx: *Context,
    snapshot: Snapshot,
    diff: DiffCounts,
    progress_text: []const u8,
    now: subagent_activity.Now,
    base_color: ColorToken,
    status_indent: f32,
    gap_run: f32,
    col_width: f32,
) titan.context.Error!void {
    var bufs: DetailBuffers = .{};
    var detail = format_detail(snapshot, diff, base_color, &bufs);
    if (ctx.metrics.unit == .pixel and !diff.ready) detail.added = "";
    const detail_role: titan.elements.TextRole = if (ctx.metrics.unit == .pixel) .small else .mono;
    const counts_w = (if (detail.added.len > 0) ctx.text_size(detail_role, detail.added).width else 0) +
        (if (detail.added.len > 0 and detail.deleted.len > 0) gap_run else 0) +
        (if (detail.deleted.len > 0) ctx.text_size(detail_role, detail.deleted).width else 0);
    const badge_gap: f32 = if (detail.model_badge.len > 0) @max(gap_run, 4) else 0;
    const badge_w: f32 = if (detail.model_badge.len > 0)
        ctx.text_size(detail_role, detail.model_badge).width + badge_gap
    else
        0;
    const base_status_room = @max(0, col_width - status_indent - counts_w);
    const show_badge = detail.model_badge.len > 0 and base_status_room > badge_w + 24;
    const status_room = if (show_badge)
        @max(0, base_status_room - badge_w)
    else
        base_status_room;
    var status_fit_buf: [subagent_activity.NOW_BYTES_MAX + 4]u8 = undefined;
    var detail_fit_buf: [subagent_activity.NOW_BYTES_MAX + 4]u8 = undefined;
    var status_tip_buf: [DETAIL_BYTES_MAX * 2 + subagent_activity.NOW_BYTES_MAX * 2]u8 = undefined;
    var tip: std.Io.Writer = .fixed(&status_tip_buf);
    // The buffer holds every part whole: the writes cannot fail.
    tip.writeAll(detail.full_status) catch unreachable;
    if (detail.model_badge.len > 0) tip.print(" · {s}", .{detail.model_badge}) catch unreachable;
    if (now.live) tip.print("\n{s}", .{now.line}) catch unreachable;
    if (progress_text.len > 0) tip.print("\n{s}", .{progress_text}) catch unreachable;
    if (now.detail.len > 0) tip.print("\n{s}", .{now.detail}) catch unreachable;
    var count_tip_buf: [COUNT_TIP.len + 64]u8 = undefined;
    const detail_room = @max(0, col_width - status_indent);
    const sidebar_mod = @import("sidebar.zig");
    var line: Line = .{
        .detail = detail,
        .ready = diff.ready,
        .show_badge = show_badge,
        .status_indent = status_indent,
        .gap_run = gap_run,
        .status = sidebar_mod.fit_text(
            ctx,
            detail_role,
            if (now.live) now.line else detail.status,
            status_room,
            &status_fit_buf,
        ),
        .now_detail = if (now.detail.len > 0)
            sidebar_mod.fit_text(ctx, detail_role, now.detail, detail_room, &detail_fit_buf)
        else
            "",
        .now_detail_color = if (now.workflow_failed) .danger else .muted,
        .status_tip = tip.buffered(),
        .count_tip = if (detail.count_tip_note.len > 0) std.mem.print(
            &count_tip_buf,
            "{s}\n{s}",
            .{ COUNT_TIP, detail.count_tip_note },
        ) catch COUNT_TIP else COUNT_TIP,
    };
    try elements.mount(ctx, Line, &line, Line.render);
}

/// The texts of one detail block (status + counts, plus an optional step/net detail line);
/// the slices live until `mount` returns.
const Line = struct {
    detail: FormattedDetail,
    ready: bool,
    show_badge: bool = false,
    status_indent: f32,
    gap_run: f32,
    status: []const u8,
    now_detail: []const u8,
    now_detail_color: ColorToken,
    status_tip: []const u8,
    count_tip: []const u8,

    fn render(line: *Line, _: *elements.Window, _: *elements.Cx(Line)) elements.Element {
        const detail = &line.detail;
        const row = div().w_full().items_center();
        if (line.status_indent > 0) _ = row.child(div().w(.{ .fixed = line.status_indent }));
        _ = row.child(div().w_full().overflow_x_hidden()
            .tooltip_with(line.status_tip, .{ .side = .above })
            .child(stat(line.status, detail.color)));
        if (line.show_badge and detail.model_badge.len > 0) {
            if (line.gap_run > 0) _ = row.child(div().w(.{ .fixed = line.gap_run }));
            _ = row.child(div().tag("subagent_model_badge").items_center()
                .tooltip_with(line.status_tip, .{ .side = .above })
                .child(stat(detail.model_badge, .accent)));
            if (detail.added.len > 0 or detail.deleted.len > 0) {
                if (line.gap_run > 0) _ = row.child(div().w(.{ .fixed = line.gap_run }));
            }
        }
        if (detail.added.len > 0 or detail.deleted.len > 0) {
            const counts = div().items_center().tooltip_with(line.count_tip, .{ .side = .above });
            if (detail.added.len > 0) {
                // The add and remove inks (reference THEME.add / THEME.del), not the diff fills.
                _ = counts.child(stat(detail.added, if (line.ready) .success else .muted));
            }
            if (detail.added.len > 0 and detail.deleted.len > 0 and line.gap_run > 0) {
                _ = counts.child(div().w(.{ .fixed = line.gap_run }));
            }
            if (detail.deleted.len > 0) _ = counts.child(stat(detail.deleted, .danger));
            _ = row.child(counts);
        }
        if (line.now_detail.len == 0) return row;
        const extra = div().w_full().items_center();
        if (line.status_indent > 0) _ = extra.child(div().w(.{ .fixed = line.status_indent }));
        _ = extra.child(div().w_full().overflow_x_hidden()
            .tooltip_with(line.status_tip, .{ .side = .above })
            .child(stat(line.now_detail, line.now_detail_color)));
        return div().flex_col().w_full().child(row).child(extra);
    }

    fn stat(bytes: []const u8, color: ColorToken) elements.Element {
        return elements.text(bytes).text_role(.small).type_style(.stat)
            .text_color(color.text_ink()).whitespace_nowrap();
    }
};

const testing = std.testing;

// reference: src/gui/app_sidebar_detail.odin:13
test "subagent_detail_progress and subagent_plan_done: enforce complete plan and clean reviews" {
    const empty = try subagent_detail_progress(testing.allocator, null);
    defer testing.allocator.free(empty);
    try testing.expectEqualStrings("", empty);
    try testing.expect(!subagent_plan_done(null));

    const clean_steps = [_]plan_view.Step{
        .{ .n = 1, .title = "Implement", .state = .done },
    };
    const done_plan: plan_view.Plan = .{
        .id = 1,
        .title = "Sidebar",
        .state = .done,
        .steps = &clean_steps,
    };
    try testing.expect(subagent_plan_done(done_plan));
    const progress_str = try subagent_detail_progress(testing.allocator, done_plan);
    defer testing.allocator.free(progress_str);
    try testing.expect(std.mem.indexOf(u8, progress_str, "Done 1") != null);

    const open_plan: plan_view.Plan = .{
        .id = 1,
        .title = "Sidebar",
        .state = .open,
        .steps = &clean_steps,
    };
    try testing.expect(!subagent_plan_done(open_plan));

    const pending_criteria = [_]plan_view.Criterion{
        .{ .n = 1, .text = "Check passes", .checked = false, .pass = false },
    };
    const unreviewed_steps = [_]plan_view.Step{
        .{ .n = 1, .title = "Implement", .state = .done, .accept = &pending_criteria },
    };
    const unreviewed_plan: plan_view.Plan = .{
        .id = 2,
        .title = "Pending review",
        .state = .done,
        .steps = &unreviewed_steps,
    };
    try testing.expect(!subagent_plan_done(unreviewed_plan));
}

// reference: src/gui/app_sidebar_detail.odin:33
test "subagent_shared_counts: marks shared totals on the first present count" {
    var buf: [COUNT_BYTES_MAX]u8 = undefined;
    const unshared = subagent_shared_counts(false, "+12", "-3", &buf);
    try testing.expectEqualStrings("+12", unshared.added);
    try testing.expectEqualStrings("-3", unshared.deleted);

    const shared_both = subagent_shared_counts(true, "+12", "-3", &buf);
    try testing.expectEqualStrings("Shared +12", shared_both.added);
    try testing.expectEqualStrings("-3", shared_both.deleted);

    const shared_del_only = subagent_shared_counts(true, "", "-3", &buf);
    try testing.expectEqualStrings("", shared_del_only.added);
    try testing.expectEqualStrings("Shared -3", shared_del_only.deleted);
}

// reference: src/gui/app_sidebar_detail.odin:40
test "format_detail: renders status, reasons, cleanup, and verified diff counts" {
    var bufs: DetailBuffers = .{};
    const running = format_detail(
        .{ .state = .running, .reason = .waiting_lock },
        .{ .added = 922, .deleted = 89, .ready = true },
        .success,
        &bufs,
    );
    try testing.expectEqualStrings("Running · Waiting for a lock", running.status);
    try testing.expectEqualStrings("+922", running.added);
    try testing.expectEqualStrings("-89", running.deleted);
    try testing.expectEqual(ColorToken.success, running.color);

    const unknown = format_detail(
        .{ .state = .done, .needs_you = true },
        .{ .ready = false },
        .accent,
        &bufs,
    );
    try testing.expectEqualStrings("Awaiting cleanup", unknown.status);
    try testing.expectEqualStrings("—", unknown.added);
    try testing.expectEqualStrings("", unknown.deleted);
    try testing.expectEqual(ColorToken.warning, unknown.color);
    try testing.expectEqualStrings("Transcript unavailable", unknown.count_tip_note);

    const clean_zero = format_detail(
        .{ .state = .done, .cleanup = .pending },
        .{ .added = 0, .deleted = 0, .ready = true },
        .accent,
        &bufs,
    );
    try testing.expectEqualStrings("Done · Cleanup pending", clean_zero.full_status);
    try testing.expectEqualStrings("", clean_zero.added);
    try testing.expectEqualStrings("", clean_zero.deleted);
    try testing.expectEqual(ColorToken.muted, clean_zero.color);

    const waiting_review = format_detail(
        .{ .state = .done, .dependent_wait = .review },
        .{ .added = 5, .deleted = 2, .ready = true },
        .accent,
        &bufs,
    );
    try testing.expectEqualStrings("Waiting for review", waiting_review.status);
    try testing.expectEqualStrings("Waiting for review", waiting_review.full_status);
    try testing.expectEqual(ColorToken.muted, waiting_review.color);

    const waiting_dep = format_detail(
        .{ .state = .done, .dependent_wait = .dependent },
        .{ .ready = true },
        .accent,
        &bufs,
    );
    try testing.expectEqualStrings("Waiting on subagent", waiting_dep.status);
    try testing.expectEqualStrings("Waiting on subagent", waiting_dep.full_status);
    try testing.expectEqual(ColorToken.muted, waiting_dep.color);

    const failed_review = format_detail(
        .{ .state = .failed, .dependent_wait = .review },
        .{ .ready = true },
        .danger,
        &bufs,
    );
    try testing.expectEqualStrings("Failed · Waiting for review", failed_review.status);
    try testing.expectEqualStrings("Failed · Waiting for review", failed_review.full_status);
    try testing.expectEqual(ColorToken.danger, failed_review.color);

    const review_cleanup = format_detail(
        .{ .state = .done, .cleanup = .waiting, .dependent_wait = .review },
        .{ .ready = true },
        .accent,
        &bufs,
    );
    try testing.expectEqualStrings("Waiting for review", review_cleanup.status);
    try testing.expectEqualStrings(
        "Waiting for review · Cleanup pending",
        review_cleanup.full_status,
    );
    try testing.expectEqual(ColorToken.muted, review_cleanup.color);
}
