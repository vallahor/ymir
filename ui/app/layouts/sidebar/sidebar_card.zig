//! The hover card beside a sidebar subagent or Oracle row: its role, title, identity, usage stats,
//! status, description, plan progress, what it does now or its result, and what a click does.
//! Layout and texts follow src/gui/app_sidebar_card.odin (subagent_card_view, oracle_card_view,
//! side_card_stats, side_card) at a0301b53d.
const std = @import("std");
const titan = @import("titan");
const app_file = @import("../../app.zig");
const subagents = @import("../../pages/chat/subagents/subagent_tabs.zig");
const subagent_activity = @import("../../pages/chat/subagents/subagent_activity.zig");
pub const card_associations = @import("card_associations.zig");

pub const AssociationKind = card_associations.AssociationKind;
pub const AssociationState = card_associations.AssociationState;
pub const Association = card_associations.Association;
pub const AssociationList = card_associations.AssociationList;
pub const MAX_ASSOCIATIONS = card_associations.MAX_ASSOCIATIONS;
pub const CHIP_BYTES_MAX = card_associations.CHIP_BYTES_MAX;
pub const MODEL_BADGE_BYTES_MAX = card_associations.MODEL_BADGE_BYTES_MAX;
pub const strip_markdown_links_for_preview = card_associations.strip_markdown_links_for_preview;
pub const clip_grapheme_safe = card_associations.clip_grapheme_safe;
pub const format_model_effort_badge = card_associations.format_model_effort_badge;

const Context = titan.Context;
const elements = titan.elements;
const Element = elements.Element;
const div = elements.div;
const ColorToken = titan.command.ColorToken;
const Rect = titan.metrics.Rect;
const TextRole = titan.metrics.TextRole;
const Piece = titan.text_wrap.Piece;
const Error = app_file.Error;

/// In logical pixels: WTIP_W (src/gui/app_sidebar.odin:64), the padding, the margin and the
/// narrowest card (src/gui/app_sidebar_card.odin:155-159).
const WIDTH_MAX: f32 = 380;
const WIDTH_MIN: f32 = 180;
const PAD: f32 = 12;
const MARGIN: f32 = 8;
const DESCRIPTION_LINES_MAX = 3;
const TASK_LINES_MAX = 2;
/// "Description: " or a heading, a text of the host's limits, and "…".
const LINE_BYTES_MAX = 512;
/// The wrapped lines of one description or progress block; the bytes of the wrapper's list.
const WRAP_BYTES_MAX = 4096;
/// Bound inline normalization on long terminal results (src/gui/app_sidebar_card.odin:99).
const INLINE_SCAN_MAX = 8192;
/// Maximum packed stats lines in one hover card.
pub const STATS_LINES_MAX = 8;
/// "name · id".
pub const IDENTITY_BYTES_MAX = app_file.TITLE_BYTES_MAX + " · ".len +
    app_file.SESSION_ID_BYTES_MAX;
/// Status line with optional warning prefix, cleanup note and " · 5m ago".
pub const METADATA_BYTES_MAX = subagent_activity.STATUS_BYTES_MAX + 64;
/// Prefix trimmed from a cleanup result: the reference AWAITING_YOU
/// (src/agent/ymir_subagents.odin:83). The server sends the run result without it.
pub const AWAITING_YOU_PREFIX = "awaiting cleanup · needs you: ";

/// Discriminator for a deferred sidebar hover card (src/gui/app_sidebar_card.odin:14).
pub const CardKind = enum(u8) { subagent, oracle, need_you, associations };

/// One waiting subagent entry shown on the "N need you" hover card.
pub const NeedYouItem = struct {
    title: []const u8,
    why: []const u8 = "",
};

const NEED_YOU_ITEMS_MAX: usize = 6;

/// Source of the hover card's summary block: explicit description, start brief, or absent.
pub const DescriptionKind = enum(u8) { none, description, task };

pub const View = struct {
    kind: []const u8,
    /// The role's icon before `kind`, in `status_color`; `.none`: no icon.
    role_icon: titan.command.Icon = .none,
    /// Live compact model + effort badge (e.g. "Neon High" / "Opus High").
    model_badge: []const u8 = "",
    title: []const u8,
    identity: []const u8,
    stats: []const u8 = "",
    metadata: []const u8,
    associations: AssociationList = .{},
    description: []const u8 = "",
    description_kind: DescriptionKind = .description,
    progress: []const u8 = "",
    /// The plan step and the net of the subagent.
    detail: []const u8 = "",
    detail_color: ColorToken = .muted,
    heading: []const u8,
    body: []const u8,
    footer: []const u8,
    status_color: ColorToken,
    body_color: ColorToken,
};

/// Buffers holding formatted slices borrowed by `View` for one frame.
pub const Buffers = struct {
    kind: [subagent_activity.METADATA_BYTES_MAX]u8 = undefined,
    model_badge: [MODEL_BADGE_BYTES_MAX]u8 = undefined,
    identity: [IDENTITY_BYTES_MAX]u8 = undefined,
    stats: [subagent_activity.STATS_BYTES_MAX]u8 = undefined,
    metadata: [METADATA_BYTES_MAX]u8 = undefined,
    activity: [subagent_activity.STATUS_BYTES_MAX]u8 = undefined,
};

pub const Subagent = struct {
    title: []const u8,
    /// It has a display title: its name and its id show under it.
    display: bool = false,
    name: []const u8 = "",
    id: []const u8,
    description: []const u8 = "",
    /// Start brief shown in place of description when no explicit description is set.
    task: []const u8 = "",
    state: subagents.State,
    /// Full lifecycle and usage snapshot when S8 fields are available.
    snapshot: ?subagent_activity.Snapshot = null,
    /// Terminal result or error text.
    result: []const u8 = "",
    /// Cached planner progress summary (not the human objective).
    progress: []const u8 = "",
    /// What it does now, with its plan step and its net.
    now: subagent_activity.Now = .{},
    /// Pre-populated associations (merged with refs extracted from title/description/task).
    associations: AssociationList = .{},
    /// Unix timestamp in seconds when the subagent ended (0 if unknown or still running).
    ended_s: i64 = 0,
    /// Current Unix timestamp in seconds (0 if unknown).
    now_s: i64 = 0,
};

pub const Oracle = struct {
    display_title: []const u8 = "",
    session_name: []const u8 = "",
    session_id: []const u8,
    description: []const u8 = "",
    status: @import("sidebar.zig").RowStatus = .idle,
    failed: bool = false,
    fail_msg: []const u8 = "",
    run_start_s: i64 = 0,
    now_s: i64 = 0,
    input: i64 = 0,
    output: i64 = 0,
    ctx_tokens: i64 = 0,
    ctx_window: i64 = 0,
    cost: f64 = 0,
    cost_kind: subagent_activity.CostKind = .unknown,
};

/// The card of a subagent (src/gui/app_sidebar_card.odin:20-55).
pub fn subagent_view(subagent: Subagent, buffers: *Buffers) View {
    const sidebar_mod = @import("sidebar.zig");
    var snap = subagent.snapshot orelse subagent_activity.Snapshot{
        .state = subagent.state,
    };
    snap.state = subagent.state;

    var identity: []const u8 = "";
    if (subagent.display) {
        identity = subagent.id;
        if (subagent.name.len > 0 and !std.mem.eql(u8, subagent.name, subagent.id)) {
            identity = std.mem.print(&buffers.identity, "{s} · {s}", .{
                subagent.name,
                subagent.id,
            }) catch unreachable;
        }
    }

    const stats = subagent_activity.subagent_stats_line(snap, &buffers.stats);

    const failed = subagent.state == .failed or subagent.state == .died;
    const running = subagent.state == .running;
    const queued = snap.is_queued();

    var status_buf: [subagent_activity.STATUS_BYTES_MAX]u8 = undefined;
    const base_meta = subagent_activity.subagent_status_text(snap, &status_buf);

    var status_color: ColorToken = if (failed)
        .danger
    else if (running and !queued)
        .accent
    else
        .muted;
    var body_color: ColorToken = if (failed) .danger else .text;
    var heading: []const u8 = if (failed) "Why it failed" else "Result";
    var body: []const u8 = subagent.result;
    var footer: []const u8 = "Click to open its transcript";

    var took_buf: [sidebar_mod.TAG_BYTES_MAX + 8]u8 = undefined;
    var took: []const u8 = "";
    if (running) {
        heading = "Now";
        body_color = .muted;
        if (subagent.now.live) {
            body = subagent.now.line;
        } else if (snap.activity != .unknown or snap.paused or snap.is_cleaning() or
            snap.is_queued() or snap.is_sleeping() or snap.reason != .none)
        {
            body = subagent_activity.subagent_activity_text(snap, &buffers.activity);
        } else {
            body = "Starting…";
        }
    } else if (subagent.ended_s > 0 and subagent.now_s > 0) {
        var age_buf: [sidebar_mod.TAG_BYTES_MAX]u8 = undefined;
        const age = sidebar_mod.age_short(subagent.now_s - subagent.ended_s, &age_buf);
        took = std.mem.print(&took_buf, "{s} ago", .{age}) catch "";
    }

    var meta_work: [METADATA_BYTES_MAX]u8 = undefined;
    var metadata: []const u8 = base_meta;
    if (snap.needs_you) {
        heading = "Its cleanup waits for you";
        body = trim_prefix(subagent.result, AWAITING_YOU_PREFIX);
        metadata = std.mem.print(&meta_work, "⚠ {s} · Awaiting cleanup", .{base_meta}) catch base_meta;
        status_color = .warning;
        footer = "Click to keep, retry or discard its files";
    }
    if (took.len > 0) {
        metadata = std.mem.print(&buffers.metadata, "{s} · {s}", .{ metadata, took }) catch metadata;
    } else {
        const take = @min(metadata.len, buffers.metadata.len);
        @memcpy(buffers.metadata[0..take], metadata[0..take]);
        metadata = buffers.metadata[0..take];
    }

    if (body.len == 0) {
        body = if (failed)
            "No error details recorded."
        else if (queued)
            "Waiting for a subagent slot."
        else if (subagent.state == .sleeping)
            "Waiting for input or a wake signal."
        else
            "No summary recorded.";
    }

    const desc = trim_blank(subagent.description);
    const task = trim_blank(subagent.task);
    const summary = if (desc.len > 0) desc else task;
    const summary_kind: DescriptionKind = if (desc.len > 0)
        .description
    else if (task.len > 0)
        .task
    else
        .none;

    const model_badge = format_model_effort_badge(
        snap.model,
        snap.thinking,
        &buffers.model_badge,
    );
    var associations = subagent.associations;
    const assoc_state: AssociationState = switch (subagent.state) {
        .queued, .running, .sleeping => .running,
        .done => .done,
        .failed, .died, .cancelled => .failed,
    };
    associations.extract_from_text(subagent.title, subagent.title, assoc_state);
    associations.extract_from_text(desc, subagent.title, assoc_state);
    associations.extract_from_text(task, subagent.title, assoc_state);

    return .{
        .kind = subagent_activity.subagent_metadata_label(snap, &buffers.kind),
        .role_icon = subagent_activity.subagent_role_icon(snap.role, snap.specialty),
        .model_badge = model_badge,
        .title = subagent.title,
        .identity = identity,
        .stats = stats,
        .metadata = metadata,
        .associations = associations,
        .description = summary,
        .description_kind = summary_kind,
        .progress = subagent.progress,
        .detail = subagent.now.detail,
        .detail_color = if (subagent.now.workflow_failed) .danger else .muted,
        .heading = heading,
        .body = body,
        .footer = footer,
        .status_color = status_color,
        .body_color = body_color,
    };
}

/// Build an Oracle hover card from its own resident session status and usage
/// (src/gui/app_sidebar_card.odin:57-93).
pub fn oracle_view(oracle: Oracle, buffers: *Buffers) View {
    const sidebar_mod = @import("sidebar.zig");
    var title = oracle.session_name;
    var identity: []const u8 = "";
    if (oracle.display_title.len > 0) {
        const legacy = oracle.session_name;
        title = oracle.display_title;
        identity = oracle.session_id;
        if (legacy.len > 0 and !std.mem.eql(u8, legacy, oracle.session_id)) {
            identity = std.mem.print(&buffers.identity, "{s} · {s}", .{
                legacy,
                oracle.session_id,
            }) catch oracle.session_id;
        }
    }
    if (title.len == 0) title = "Unnamed conversation";

    // Resident session usage only: cost, context percentage, token totals (no model prefix).
    var stats_len: usize = 0;
    const push = struct {
        fn add(out: *[subagent_activity.STATS_BYTES_MAX]u8, cur: *usize, part: []const u8) void {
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
    }.add;

    if (oracle.cost_kind != .unknown or oracle.cost > 0) {
        var cost_buf: [subagent_activity.TOKEN_BYTES_MAX]u8 = undefined;
        const ck: subagent_activity.CostKind = if (oracle.cost_kind != .unknown)
            oracle.cost_kind
        else
            .reported;
        push(&buffers.stats, &stats_len, subagent_activity.cost_text(ck, oracle.cost, &cost_buf));
    }
    if (oracle.ctx_window > 0 and oracle.ctx_tokens > 0) {
        var ctx_buf: [subagent_activity.TOKEN_BYTES_MAX]u8 = undefined;
        const pct: f64 = @as(f64, @floatFromInt(oracle.ctx_tokens)) /
            @as(f64, @floatFromInt(oracle.ctx_window)) * 100.0;
        const txt = std.mem.print(&ctx_buf, "ctx {d:.0}%", .{pct}) catch "";
        push(&buffers.stats, &stats_len, txt);
    }
    var in_buf: [subagent_activity.TOKEN_BYTES_MAX]u8 = undefined;
    var out_buf: [subagent_activity.TOKEN_BYTES_MAX]u8 = undefined;
    var tok_buf: [2 * subagent_activity.TOKEN_BYTES_MAX + 16]u8 = undefined;
    if (oracle.input > 0 and oracle.output > 0) {
        const tok = std.mem.print(&tok_buf, "{s} in / {s} out", .{
            subagent_activity.fmt_tokens(oracle.input, &in_buf),
            subagent_activity.fmt_tokens(oracle.output, &out_buf),
        }) catch "";
        push(&buffers.stats, &stats_len, tok);
    } else if (oracle.input > 0) {
        const tok = std.mem.print(&tok_buf, "{s} in", .{
            subagent_activity.fmt_tokens(oracle.input, &in_buf),
        }) catch "";
        push(&buffers.stats, &stats_len, tok);
    } else if (oracle.output > 0) {
        const tok = std.mem.print(&tok_buf, "{s} out", .{
            subagent_activity.fmt_tokens(oracle.output, &out_buf),
        }) catch "";
        push(&buffers.stats, &stats_len, tok);
    }

    const st_label = sidebar_mod.status_label(oracle.status);
    var metadata: []const u8 = st_label;
    if (oracle.run_start_s > 0 and oracle.now_s > 0 and oracle.status == .running) {
        var elapsed_buf: [sidebar_mod.TAG_BYTES_MAX]u8 = undefined;
        const elapsed = sidebar_mod.elapsed_short(oracle.now_s - oracle.run_start_s, &elapsed_buf);
        metadata = std.mem.print(&buffers.metadata, "{s} · {s}", .{
            st_label,
            elapsed,
        }) catch st_label;
    }

    var heading: []const u8 = "Now";
    var body: []const u8 = st_label;
    var body_color: ColorToken = .muted;
    var status_color: ColorToken = if (oracle.status == .running) .accent else .muted;
    if (oracle.failed) {
        heading = "Why it failed";
        body = oracle.fail_msg;
        body_color = .danger;
        status_color = .danger;
    }
    if (body.len == 0) {
        body = if (oracle.failed)
            "No error details recorded."
        else
            "Ready for a question.";
    }

    const desc = trim_blank(oracle.description);
    return .{
        .kind = "Oracle",
        .role_icon = subagent_activity.subagent_role_icon(.oracle, .unknown),
        .title = title,
        .identity = identity,
        .stats = buffers.stats[0..stats_len],
        .metadata = metadata,
        .description = desc,
        .description_kind = if (desc.len > 0) .description else .none,
        .heading = heading,
        .body = body,
        .footer = "Click to open conversation",
        .status_color = status_color,
        .body_color = body_color,
    };
}

/// Packed usage lines produced by `pack_stats` (side_card_stats, src/gui/app_sidebar_card.odin:134).
pub const StatsLines = struct {
    buf: [STATS_LINES_MAX][LINE_BYTES_MAX]u8 = undefined,
    lens: [STATS_LINES_MAX]u16 = @splat(0),
    count: usize = 0,

    pub fn slice(self: *const StatsLines, index: usize) []const u8 {
        return self.buf[index][0..self.lens[index]];
    }
};

/// Pack " · "-separated usage parts into lines without splitting a token count from its unit.
/// An overwide logical part degrades to "…" rather than splitting mid-part
/// (side_card_stats, src/gui/app_sidebar_card.odin:134-150).
pub fn pack_stats(ctx: *const Context, stats: []const u8, width: f32, out: *StatsLines) void {
    out.count = 0;
    if (stats.len == 0) return;
    var it = std.mem.splitSequence(u8, stats, " · ");
    while (it.next()) |raw_part| {
        const part = if (ctx.text_size(.small, raw_part).width > width) "…" else raw_part;
        if (out.count > 0) {
            const cur_idx = out.count - 1;
            const cur = out.slice(cur_idx);
            var joined_buf: [LINE_BYTES_MAX]u8 = undefined;
            if (cur.len + " · ".len + part.len <= joined_buf.len) {
                const candidate = std.mem.print(&joined_buf, "{s} · {s}", .{ cur, part }) catch "";
                if (candidate.len > 0 and ctx.text_size(.small, candidate).width <= width) {
                    @memcpy(out.buf[cur_idx][0..candidate.len], candidate);
                    out.lens[cur_idx] = @intCast(candidate.len);
                    continue;
                }
            }
        }
        if (out.count >= STATS_LINES_MAX) break;
        const take = @min(part.len, LINE_BYTES_MAX);
        @memcpy(out.buf[out.count][0..take], part[0..take]);
        out.lens[out.count] = @intCast(take);
        out.count += 1;
    }
}

/// The card at the right of `row` (src/gui/app_sidebar_card.odin:152-213): none in cells, or
/// when the window has no room for it beside the row.
pub fn draw(ctx: *Context, row: Rect, view: View, gap_run: f32, gap_reply: f32) Error!void {
    if (ctx.metrics.unit != .pixel) return;
    const unit = ctx.metrics.line / 20;
    const frame = ctx.metrics.size;
    const pad = PAD * unit;
    const margin = MARGIN * unit;
    const x = row.x + row.width + margin;
    const width = @min(WIDTH_MAX * unit, frame.width - margin - x);
    // No card may cover its hovered row, even at the narrowest window.
    if (width < WIDTH_MIN * unit) return;
    const inner = width - 2 * pad;
    var stats_lines: StatsLines = .{};
    pack_stats(ctx, view.stats, inner, &stats_lines);

    const small = ctx.label_size(.{ .role = .small }, "H").height;
    const medium = ctx.label_size(.{ .role = .medium }, "H").height;
    const identity_height: f32 = if (view.identity.len > 0) small else 0;
    const assoc_height: f32 = if (view.associations.count() > 0) small else 0;
    const detail_height: f32 = if (view.detail.len > 0) small else 0;
    const chrome = 2 * pad + medium + identity_height + assoc_height +
        @as(f32, @floatFromInt(4 + stats_lines.count)) * small +
        gap_run + gap_reply + detail_height;
    const available = frame.height - 2 * margin - chrome;
    if (available < 0) return;

    var description_buffer: [LINE_BYTES_MAX]u8 = undefined;
    var description: []const u8 = "";
    var wrap_bytes: [WRAP_BYTES_MAX]u8 = undefined;
    var wrap_memory: std.heap.FixedBufferAllocator = .init(&wrap_bytes);
    const scratch = wrap_memory.allocator();
    var pieces: std.ArrayList(Piece) = .empty;
    var count: usize = 0;
    var desc_more = false;
    const has_desc = view.description.len > 0 and view.description_kind != .none;
    if (has_desc and available >= gap_run + small) {
        const desc_avail = available - gap_run;
        const fit_lines: usize = @intFromFloat(@floor(desc_avail / small));
        switch (view.description_kind) {
            .task => {
                const wrapped_task = try wrap_task(
                    scratch,
                    ctx.measure.?,
                    &description_buffer,
                    view.description,
                    inner,
                    &pieces,
                );
                description = wrapped_task.bytes;
                count = @min(pieces.items.len, TASK_LINES_MAX, fit_lines);
                desc_more = wrapped_task.more or count < pieces.items.len;
            },
            .description, .none => {
                description = joined(&description_buffer, "Description", view.description);
                const runs = [_]titan.text_wrap.Run{.{
                    .start = 0,
                    .len = @intCast(description.len),
                    .role = .small,
                }};
                try titan.text_wrap.wrap(
                    scratch,
                    ctx.measure.?,
                    description,
                    &runs,
                    inner,
                    &pieces,
                );
                count = @min(pieces.items.len, DESCRIPTION_LINES_MAX, fit_lines);
                desc_more = count < pieces.items.len;
            },
        }
    }
    const desc_height: f32 = if (count > 0)
        gap_run + @as(f32, @floatFromInt(count)) * small
    else
        0;

    var prog_pieces: std.ArrayList(Piece) = .empty;
    var prog_count: usize = 0;
    if (view.progress.len > 0) {
        const prog_runs = [_]titan.text_wrap.Run{.{
            .start = 0,
            .len = @intCast(view.progress.len),
            .role = .small,
        }};
        titan.text_wrap.wrap(
            scratch,
            ctx.measure.?,
            view.progress,
            &prog_runs,
            inner,
            &prog_pieces,
        ) catch {};
        const remaining = available - desc_height - gap_run;
        if (remaining >= small) {
            const prog_fit: usize = @intFromFloat(@floor(remaining / small));
            prog_count = @min(prog_pieces.items.len, prog_fit);
        }
    }
    const progress_height: f32 = if (prog_count > 0)
        gap_run + @as(f32, @floatFromInt(prog_count)) * small
    else
        0;

    const height = chrome + desc_height + progress_height;
    const y = std.math.clamp(row.y, margin, @max(margin, frame.height - margin - height));
    var card: Card = .{
        .view = view,
        .inner = inner,
        .pad = pad,
        .gap_run = gap_run,
        .gap_reply = gap_reply,
        .stats = &stats_lines,
        .description = description,
        .pieces = pieces.items[0..count],
        .more = desc_more,
        .progress = prog_pieces.items[0..prog_count],
        .progress_more = prog_count < prog_pieces.items.len,
    };
    _ = try draw_overlay(ctx, x, y, width, height, .{ .card = &card });
}

/// Hover card beside the sidebar "N need you" count row listing waiting subagents with
/// "Its cleanup waits for you:" (src/gui/app_sidebar_card.odin:46-51, 152-215).
pub fn draw_need_you(
    ctx: *Context,
    row: Rect,
    items: []const NeedYouItem,
    total: u32,
    gap_run: f32,
    gap_reply: f32,
) Error!void {
    if (ctx.metrics.unit != .pixel or total == 0) return;
    const unit = ctx.metrics.line / 20;
    const frame = ctx.metrics.size;
    const pad = PAD * unit;
    const margin = MARGIN * unit;
    const x = row.x + row.width + margin;
    const width = @min(WIDTH_MAX * unit, frame.width - margin - x);
    if (width < WIDTH_MIN * unit) return;
    const inner = width - 2 * pad;

    const small = ctx.label_size(.{ .role = .small }, "H").height;
    const medium = ctx.label_size(.{ .role = .medium }, "H").height;
    // Header: kind + title + status; body: heading; footer: action hint.
    const chrome = 2 * pad + medium + 4 * small + gap_run + gap_reply;
    const available = frame.height - 2 * margin - chrome;
    if (available < 0) return;

    const max_rows: usize = @intFromFloat(@floor(available / small));
    var shown = @min(items.len, NEED_YOU_ITEMS_MAX, max_rows);
    var has_more = total > shown;
    if (has_more and shown > 0 and shown == max_rows) {
        shown -= 1;
        has_more = total > shown;
    }
    const list_lines = shown + @intFromBool(has_more);
    const height = chrome + @as(f32, @floatFromInt(list_lines)) * small;
    const y = std.math.clamp(row.y, margin, @max(margin, frame.height - margin - height));
    var card: NeedYouCard = .{
        .items = items[0..shown],
        .total = total,
        .has_more = has_more,
        .inner = inner,
        .pad = pad,
        .gap_run = gap_run,
        .gap_reply = gap_reply,
    };
    _ = try draw_overlay(ctx, x, y, width, height, .{ .need_you = &card });
}

pub const AssocPopoverResult = struct {
    overlay_id: titan.Id = .none,
    clicked: ?usize = null,
};

/// Bounded hover popover listing all associated issues, PRs, and subagents for a multi-ref chip.
/// Clamped strictly within the frame so it never overflows or clips under adjacent rows.
pub fn draw_associations_popover(
    ctx: *Context,
    anchor: Rect,
    list: *const AssociationList,
    gap_run: f32,
) Error!AssocPopoverResult {
    if (list.count() == 0) return .{};
    const pixels = ctx.metrics.unit == .pixel;
    const unit: f32 = if (pixels) ctx.metrics.line / 20 else 1;
    const frame = ctx.metrics.size;
    const pad: f32 = if (pixels) 10 * unit else 0;
    const margin: f32 = if (pixels) MARGIN * unit else 1;
    const width_max: f32 = if (pixels) 320 * unit else 36;
    const width_min: f32 = if (pixels) 180 * unit else 16;
    const max_avail_w = @max(0, frame.width - 2 * margin);
    if (max_avail_w < width_min) return .{};
    const width = @min(width_max, max_avail_w);
    const inner = @max(1, width - 2 * pad);

    // Place to the right of the anchor when room exists; else left; always clamped inside frame.
    const right_x = anchor.x + anchor.width + margin;
    const x = if (right_x + width <= frame.width - margin)
        right_x
    else if (anchor.x - margin - width >= margin)
        anchor.x - margin - width
    else
        std.math.clamp(right_x, margin, @max(margin, frame.width - margin - width));

    const small = ctx.label_size(.{ .role = .small }, "H").height;
    const row_h: f32 = if (pixels) @max(small + 6 * unit, 22 * unit) else 1;
    const header_h = small + (if (pixels) 4 * unit else 0);
    const chrome = 2 * pad + header_h + (if (pixels) gap_run else 0);
    const avail_h = frame.height - 2 * margin - chrome;
    if (avail_h < row_h) return .{};

    const max_rows: usize = @intFromFloat(@floor(avail_h / row_h));
    var shown = @min(list.count(), max_rows);
    var has_more = list.total() > shown;
    if (has_more and shown > 0 and shown == max_rows) {
        shown -= 1;
        has_more = list.total() > shown;
    }
    const more_h: f32 = if (has_more) small else 0;
    const height = chrome + @as(f32, @floatFromInt(shown)) * row_h + more_h;
    const y = std.math.clamp(anchor.y, margin, @max(margin, frame.height - margin - height));

    var popover: AssocPopover = .{
        .list = list,
        .shown = shown,
        .has_more = has_more,
        .pixels = pixels,
        .unit = unit,
        .width = width,
        .height = height,
        .inner = inner,
        .pad = pad,
        .header_h = header_h,
        .row_h = row_h,
        .small = small,
        .gap_run = gap_run,
    };
    const overlay_id = try draw_overlay(
        ctx,
        x,
        y,
        width,
        height,
        .{ .associations = &popover },
    );
    return .{ .overlay_id = overlay_id, .clicked = popover.clicked };
}

const AssocPopover = struct {
    list: *const AssociationList,
    shown: usize,
    has_more: bool,
    pixels: bool,
    unit: f32,
    width: f32,
    height: f32,
    inner: f32,
    pad: f32,
    header_h: f32,
    row_h: f32,
    small: f32,
    gap_run: f32,
    clicked: ?usize = null,

    fn draw_rows(pop: *AssocPopover, ctx: *Context) Error!void {
        var tree = elements.open(ctx);
        defer tree.close();
        var box = try tree.begin(ctx, div().at(@src()).flex_col().w(.{ .fixed = pop.width })
            .h(.{ .fixed = pop.height }));
        if (pop.pad > 0) try box.lower(ctx, div().h(.{ .fixed = pop.pad }));
        var content = try box.begin(ctx, div().at(@src()).flex_row().w(.{ .fixed = pop.width }));
        if (pop.pad > 0) try content.lower(ctx, div().w(.{ .fixed = pop.pad }));
        var col = try content.begin(ctx, div().at(@src()).flex_col().w(.{ .fixed = pop.inner }));

        var head_buf: [48]u8 = undefined;
        const head_text = std.mem.print(&head_buf, "Linked ({d})", .{pop.list.total()}) catch
            "Linked";
        try col.lower(
            ctx,
            div().w(.{ .fixed = pop.inner }).h(.{ .fixed = pop.header_h }).items_center()
                .child(elements.fmt_text("{s}", .{head_text}).text_role(.small).text_color(.muted)
                .whitespace_nowrap()),
        );
        if (pop.pixels and pop.gap_run > 0) try col.lower(ctx, div().h(.{ .fixed = pop.gap_run }));

        const dot_w = ctx.text_size(.small, "● ").width;
        const gap_w: f32 = if (pop.pixels) 6 * pop.unit else 1;
        var tag_buf: [32]u8 = undefined;
        var title_fit_buf: [LINE_BYTES_MAX]u8 = undefined;

        for (0..pop.shown) |idx| {
            const item = pop.list.get(idx);
            const row_id = try ctx.make_id(@src(), .{ .number = idx });
            const hit = try titan.element.interact(ctx, @src(), row_id, .{ .tab = null });
            if (hit.clicked) pop.clicked = idx;
            const row_tag = std.mem.print(&tag_buf, "assoc_item_{d}", .{idx}) catch "assoc_item";
            const label_w = ctx.text_size(.small, item.label).width;
            const title_room = @max(0, pop.inner - dot_w - label_w - 2 * gap_w);
            const shown_title = if (item.title.len > 0 and title_room > 0)
                fit_role(ctx, .small, item.title, title_room, &title_fit_buf)
            else
                "";
            var row_el = div().with_id(row_id).tag(row_tag).semantic(.button)
                .flex_row().w(.{ .fixed = pop.inner }).h(.{ .fixed = pop.row_h })
                .items_center().overflow_x_hidden();
            if (hit.hovered) row_el = row_el.bg(.hover).rounded(.round);
            _ = row_el.child(elements.text("●").text_role(.small)
                .text_color(item.state.color()).whitespace_nowrap())
                .child(div().w(.{ .fixed = gap_w }))
                .child(elements.fmt_text("{s}", .{item.label}).text_role(.small)
                .text_color(.strong).whitespace_nowrap());
            if (shown_title.len > 0) {
                _ = row_el.child(div().w(.{ .fixed = gap_w }))
                    .child(elements.fmt_text("{s}", .{shown_title}).text_role(.small)
                    .text_color(.muted).whitespace_nowrap());
            }
            try col.lower(ctx, row_el);
        }

        if (pop.has_more) {
            const extra = pop.list.total() -| pop.shown;
            var more_buf: [32]u8 = undefined;
            const more_text = std.mem.print(&more_buf, "+{d} more", .{extra}) catch "+more";
            try col.lower(
                ctx,
                div().w(.{ .fixed = pop.inner }).h(.{ .fixed = pop.small }).items_center()
                    .child(elements.fmt_text("{s}", .{more_text}).text_role(.small)
                    .text_color(.faint_text).whitespace_nowrap()),
            );
        }

        col.end(ctx);
        if (pop.pad > 0) try content.lower(ctx, div().w(.{ .fixed = pop.pad }));
        content.end(ctx);
        box.end(ctx);
    }
};

const OverlayBody = union(enum) {
    card: *Card,
    need_you: *NeedYouCard,
    associations: *AssocPopover,
};

fn draw_overlay(
    ctx: *Context,
    x: f32,
    y: f32,
    width: f32,
    height: f32,
    body: OverlayBody,
) Error!titan.Id {
    // A sidebar hover card or popover replaces any underlying row tooltip; never draw both.
    ctx.clear_tooltip();
    const tag: []const u8 = switch (body) {
        .card, .need_you => "subagent_card",
        .associations => "assoc_popover",
    };
    const direction: titan.element.Direction = switch (body) {
        .card, .need_you => .row,
        .associations => .column,
    };
    const id = try titan.Overlay.new()
        .origin(.{ .x = x, .y = y })
        .card(.{
            .tag = tag,
            .direction = direction,
            .width = .{ .fixed = width },
            .height = .{ .fixed = height },
            .fill = .surface,
            .border = .thin,
            .border_color = .border_focus,
            .overlay_border = true,
            .radius = .card,
        })
        .begin(ctx, @src());
    defer titan.Overlay.end(ctx);
    switch (body) {
        .card => |card| try elements.mount(ctx, Card, card, Card.render),
        .need_you => |card| try elements.mount(ctx, NeedYouCard, card, NeedYouCard.render),
        .associations => |pop| try pop.draw_rows(ctx),
    }
    return id;
}

fn first_cleanup_line(text: []const u8) []const u8 {
    var trimmed = trim_prefix(text, AWAITING_YOU_PREFIX);
    trimmed = trim_prefix(trimmed, "needs you: ");
    const end = std.mem.indexOfAny(u8, trimmed, "\r\n") orelse trimmed.len;
    return std.mem.trim(u8, trimmed[0..end], " \t");
}

fn trim_prefix(text: []const u8, prefix: []const u8) []const u8 {
    if (std.mem.startsWith(u8, text, prefix)) return text[prefix.len..];
    return text;
}

fn trim_blank(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t\r\n");
}

const WrappedTask = struct {
    bytes: []const u8,
    more: bool,
};

/// Wrap the first 1 or 2 non-empty lines of a subagent start brief as "Task: …", keeping
/// line breaks and marking truncation when more text remains.
fn wrap_task(
    scratch: std.mem.Allocator,
    measure: titan.context.MeasureText,
    buffer: *[LINE_BYTES_MAX]u8,
    task: []const u8,
    inner: f32,
    pieces: *std.ArrayList(Piece),
) std.mem.Allocator.Error!WrappedTask {
    var used: usize = 0;
    var more = false;
    var line_idx: usize = 0;
    var it = std.mem.splitScalar(u8, task, '\n');
    while (it.next()) |raw_line| {
        const trimmed = trim_blank(raw_line);
        if (trimmed.len == 0) continue;
        if (pieces.items.len >= TASK_LINES_MAX) {
            more = true;
            break;
        }
        const start = used;
        if (line_idx == 0) {
            const head = std.mem.print(buffer[used..], "Task: ", .{}) catch break;
            used += head.len;
        }
        const rest = inline_text(buffer[used..], trimmed);
        if (rest.len < trimmed.len) more = true;
        used += rest.len;
        const runs = [_]titan.text_wrap.Run{.{
            .start = @intCast(start),
            .len = @intCast(used - start),
            .role = .small,
        }};
        try titan.text_wrap.wrap(scratch, measure, buffer[0..used], &runs, inner, pieces);
        line_idx += 1;
    }
    return .{ .bytes = buffer[0..used], .more = more };
}

/// The content of one card; the slices live until `mount` returns.
const Card = struct {
    view: View,
    inner: f32,
    pad: f32,
    gap_run: f32,
    gap_reply: f32,
    stats: *const StatsLines,
    description: []const u8,
    pieces: []const Piece,
    more: bool,
    progress: []const Piece,
    progress_more: bool,

    fn render(card: *Card, window: *elements.Window, _: *elements.Cx(Card)) Element {
        const ctx = window.context();
        const view = &card.view;
        const inner = card.inner;
        const column = div().flex_col().w(.{ .fixed = inner })
            .child(space(card.pad))
            .child(role_line(ctx, view, inner))
            .child(line(ctx, view.title, .medium, .strong, true, inner));
        var fit_buffer: [LINE_BYTES_MAX]u8 = undefined;
        if (view.identity.len > 0) {
            var identity_buffer: [LINE_BYTES_MAX]u8 = undefined;
            const identity = inline_text(&identity_buffer, view.identity);
            const shown = fit(ctx, identity, inner, false, &fit_buffer);
            _ = column.child(line(ctx, shown, .small, .faint_text, false, inner));
        }
        for (0..card.stats.count) |index| {
            _ = column.child(line(ctx, card.stats.slice(index), .small, .muted, true, inner));
        }
        _ = column.child(line(ctx, view.metadata, .small, view.status_color, true, inner));
        if (view.associations.count() > 0) {
            var chip_buf: [CHIP_BYTES_MAX]u8 = undefined;
            const chip = view.associations.format_chip(&chip_buf);
            if (chip.len > 0) {
                _ = column.child(line(ctx, chip, .small, .accent, true, inner));
            }
        }
        if (card.pieces.len > 0) {
            _ = column.child(space(card.gap_run));
            wrapped(ctx, column, card.description, card.pieces, card.more, inner);
        }
        if (card.progress.len > 0) {
            _ = column.child(space(card.gap_run));
            wrapped(ctx, column, view.progress, card.progress, card.progress_more, inner);
        }
        var body_buffer: [LINE_BYTES_MAX]u8 = undefined;
        const body_text = joined(&body_buffer, view.heading, view.body);
        const body = fit(ctx, body_text, inner, false, &fit_buffer);
        _ = column.child(space(card.gap_run))
            .child(line(ctx, body, .small, view.body_color, false, inner));
        if (view.detail.len > 0) {
            var detail_buffer: [LINE_BYTES_MAX]u8 = undefined;
            const detail = fit(ctx, view.detail, inner, false, &detail_buffer);
            _ = column.child(line(ctx, detail, .small, view.detail_color, false, inner));
        }
        _ = column.child(space(card.gap_reply))
            .child(line(ctx, view.footer, .small, .faint_text, true, inner));
        return div().child(space(card.pad)).child(column).child(space(card.pad));
    }
};

const NeedYouCard = struct {
    items: []const NeedYouItem,
    total: u32,
    has_more: bool,
    inner: f32,
    pad: f32,
    gap_run: f32,
    gap_reply: f32,

    fn render(card: *NeedYouCard, window: *elements.Window, _: *elements.Cx(NeedYouCard)) Element {
        const ctx = window.context();
        const inner = card.inner;
        const kind_text: []const u8 = if (card.total == 1) "Subagent" else "Subagents";
        var title_buf: [48]u8 = undefined;
        const title_text = std.mem.print(&title_buf, "{d} need you", .{card.total}) catch
            "Need you";
        const column = div().flex_col().w(.{ .fixed = inner })
            .child(space(card.pad))
            .child(line(ctx, kind_text, .small, .muted, true, inner))
            .child(line(ctx, title_text, .medium, .strong, true, inner))
            .child(line(ctx, "⚠ Awaiting cleanup", .small, .warning, true, inner))
            .child(space(card.gap_run))
            .child(line(ctx, "Its cleanup waits for you:", .small, .text, false, inner));

        var fit_buffer: [LINE_BYTES_MAX]u8 = undefined;
        var row_buffer: [LINE_BYTES_MAX]u8 = undefined;
        var why_buffer: [LINE_BYTES_MAX]u8 = undefined;
        for (card.items) |item| {
            const summary = first_cleanup_line(item.why);
            const raw = if (summary.len > 0) blk: {
                const clean_why = inline_text(&why_buffer, summary);
                break :blk std.mem.print(&row_buffer, "{s} — {s}", .{
                    item.title,
                    clean_why,
                }) catch item.title;
            } else item.title;
            const shown = fit(ctx, raw, inner, false, &fit_buffer);
            _ = column.child(line(ctx, shown, .small, .text, false, inner));
        }
        if (card.has_more) {
            const extra = card.total -| @as(u32, @intCast(card.items.len));
            var more_buf: [32]u8 = undefined;
            const more = std.mem.print(&more_buf, "+{d} more", .{extra}) catch "+more";
            _ = column.child(line(ctx, more, .small, .muted, false, inner));
        }
        _ = column.child(space(card.gap_reply))
            .child(line(
            ctx,
            "Click to keep, retry or discard its files",
            .small,
            .faint_text,
            true,
            inner,
        ));
        return div().child(space(card.pad)).child(column).child(space(card.pad));
    }
};

/// The wrapped lines of a block; the last one shown ends with "…" when lines follow it.
fn wrapped(
    ctx: *const Context,
    column: Element,
    bytes: []const u8,
    pieces: []const Piece,
    more: bool,
    width: f32,
) void {
    var buffer: [LINE_BYTES_MAX]u8 = undefined;
    for (pieces, 0..) |piece, index| {
        const last = more and index + 1 == pieces.len;
        const shown = fit(ctx, bytes[piece.start..piece.end], width, last, &buffer);
        _ = column.child(line(ctx, shown, .small, .text, false, width));
    }
}

/// One line of the card: centered lines are cut with "…" like the others. The text is copied
/// into the window, so `bytes` may be a buffer of the caller.
fn line(
    ctx: *const Context,
    bytes: []const u8,
    role: TextRole,
    color: ColorToken,
    center: bool,
    width: f32,
) Element {
    var buffer: [LINE_BYTES_MAX]u8 = undefined;
    const shown = if (center) fit_role(ctx, role, bytes, width, &buffer) else bytes;
    const box = div().w(.{ .fixed = width }).overflow_x_hidden();
    if (center) _ = box.justify_center();
    return box.child(elements.fmt_text("{s}", .{shown}).text_role(role).text_color(color)
        .whitespace_nowrap());
}

/// The kind line: the role's icon, role/agent, and optional live model+effort pill.
fn role_line(ctx: *const Context, view: *const View, width: f32) Element {
    const has_badge = view.model_badge.len > 0;
    const side: f32 = if (view.role_icon == .none) 0 else view.role_icon.side(&ctx.metrics);
    if (!has_badge and view.role_icon == .none) {
        return line(ctx, view.kind, .small, .muted, true, width);
    }
    const badge_gap: f32 = if (has_badge) 6 else 0;
    const badge_pad: f32 = if (has_badge)
        @as(f32, @floatFromInt(ctx.metrics.space(.text_pad) * 2))
    else
        0;
    const badge_w: f32 = if (has_badge)
        ctx.text_size(.small, view.model_badge).width + badge_pad
    else
        0;
    const kind_room = @max(0, width - side - badge_gap - badge_w);
    var buffer: [LINE_BYTES_MAX]u8 = undefined;
    const shown = fit_role(ctx, .small, view.kind, kind_room, &buffer);
    const row = div().w(.{ .fixed = width }).overflow_x_hidden().justify_center().items_center();
    if (view.role_icon != .none) {
        _ = row.child(titan.components.IconTile.new(view.role_icon, side)
            .text_color(view.status_color));
    }
    _ = row.child(elements.fmt_text("{s}", .{shown}).text_role(.small).text_color(.muted)
        .whitespace_nowrap());
    if (has_badge) {
        _ = row.child(space(badge_gap))
            .child(div().tag("card_model_badge").bg(.raised).rounded(.round)
            .px(.text_pad).py(.xs)
            .child(elements.fmt_text("{s}", .{view.model_badge}).text_role(.small)
            .text_color(.accent).whitespace_nowrap()));
    }
    return row;
}

/// An empty room `size` wide in a row, or high in a column; none for a size of 0.
fn space(size: f32) Element {
    if (size <= 0) return .none;
    return div().w(.{ .fixed = size }).h(.{ .fixed = size });
}

/// "label: text" on one line, cut at the buffer.
fn joined(buffer: *[LINE_BYTES_MAX]u8, label: []const u8, text: []const u8) []const u8 {
    const head = std.mem.print(buffer, "{s}: ", .{label}) catch return "";
    const rest = inline_text(buffer[head.len..], text);
    return buffer[0 .. head.len + rest.len];
}

/// `text` on one line: strips Markdown links before truncation so long paths keep verdicts,
/// turns control and separator runes into spaces, and clips on grapheme boundaries.
fn inline_text(out: []u8, text: []const u8) []const u8 {
    if (out.len == 0 or text.len == 0) return "";
    const scan_slice = clip_grapheme_safe(text, INLINE_SCAN_MAX);
    const scan_truncated = scan_slice.len < text.len;
    var stripped_buf: [INLINE_SCAN_MAX]u8 = undefined;
    const stripped = strip_markdown_links_for_preview(scan_slice, &stripped_buf);

    var length: usize = 0;
    const view = std.unicode.Utf8View.init(stripped) catch return "";
    var it = view.iterator();
    while (it.nextCodepointSlice()) |bytes| {
        const cp = std.unicode.utf8Decode(bytes) catch unreachable; // A valid view.
        const blank = cp < 0x20 or (cp >= 0x7f and cp <= 0x9f) or cp == 0x2028 or cp == 0x2029;
        const size = if (blank) 1 else bytes.len;
        if (length + size > out.len) {
            return clip_grapheme_safe(out[0..length], length);
        }
        if (blank) out[length] = ' ' else @memcpy(out[length..][0..bytes.len], bytes);
        length += size;
    }
    if (scan_truncated) {
        const ell = "…";
        if (length + ell.len <= out.len) {
            @memcpy(out[length..][0..ell.len], ell);
            length += ell.len;
        }
    }
    return clip_grapheme_safe(out[0..length], length);
}

/// side_card_line (src/gui/app_sidebar_card.odin:116-121): the text when it fits and no line
/// follows it, else its longest start with "…" that fits.
fn fit(
    ctx: *const Context,
    text: []const u8,
    width: f32,
    more: bool,
    buffer: *[LINE_BYTES_MAX]u8,
) []const u8 {
    if (!more) return fit_role(ctx, .small, text, width, buffer);
    const ellipsis = "…";
    if (text.len + ellipsis.len <= buffer.len) {
        @memcpy(buffer[0..text.len], text);
        @memcpy(buffer[text.len..][0..ellipsis.len], ellipsis);
        const whole = buffer[0 .. text.len + ellipsis.len];
        if (ctx.text_size(.small, whole).width <= width) return whole;
    }
    return @import("sidebar.zig").fit_text(ctx, .small, text, width, buffer);
}

fn fit_role(
    ctx: *const Context,
    role: TextRole,
    text: []const u8,
    width: f32,
    buffer: *[LINE_BYTES_MAX]u8,
) []const u8 {
    return @import("sidebar.zig").fit_text(ctx, role, text, width, buffer);
}

const testing = std.testing;

test {
    _ = card_associations;
}

// reference: src/gui/app_sidebar_card.odin:20 (subagent_card_view)
test "sidebar_card: subagent_view includes stats, activity, cleanup and age" {
    var bufs: Buffers = .{};
    const running = subagent_view(.{
        .title = "Implement parser",
        .display = true,
        .name = "parser",
        .id = "yw_1",
        .description = "Parse wire frames",
        .state = .running,
        .progress = "Plan 2/4",
        .snapshot = .{
            .state = .running,
            .role = .orchestrator,
            .activity = .thinking,
            .model = "anthropic/claude-sonnet-5-5",
            .input = 12_000,
            .output = 1_500,
            .cost = 0.05,
            .cost_kind = .reported,
        },
    }, &bufs);
    try testing.expectEqualStrings("Orchestrator", running.kind);
    try testing.expectEqualStrings("parser · yw_1", running.identity);
    try testing.expectEqualStrings("Now", running.heading);
    try testing.expectEqualStrings("Thinking", running.body);
    try testing.expectEqualStrings("Plan 2/4", running.progress);
    try testing.expect(std.mem.find(u8, running.stats, "claude-sonnet-5-5") != null);

    var bufs2: Buffers = .{};
    const cleanup = subagent_view(.{
        .title = "Cleanup lane",
        .id = "yw_2",
        .state = .done,
        .result = AWAITING_YOU_PREFIX ++ "merge conflict in main.zig",
        .ended_s = 1000,
        .now_s = 1300,
        .snapshot = .{
            .state = .done,
            .needs_you = true,
        },
    }, &bufs2);
    // i18n wtip_cleanup (src/i18n/i18n.odin:932).
    try testing.expectEqualStrings("Its cleanup waits for you", cleanup.heading);
    try testing.expectEqualStrings("merge conflict in main.zig", cleanup.body);
    try testing.expectEqual(.warning, cleanup.status_color);
    try testing.expect(std.mem.find(u8, cleanup.metadata, "⚠") != null);
    try testing.expect(std.mem.find(u8, cleanup.metadata, "5m ago") != null);
}

// reference: src/gui/app_sidebar_card.odin:57 (oracle_card_view)
test "sidebar_card: oracle_view formats resident session status and usage" {
    var bufs: Buffers = .{};
    const view = oracle_view(.{
        .display_title = "Architecture check",
        .session_name = "arch",
        .session_id = "ys_oracle_1",
        .description = "Review design trade-offs",
        .status = .running,
        .run_start_s = 100,
        .now_s = 280,
        .input = 4_000,
        .output = 800,
        .ctx_tokens = 40_000,
        .ctx_window = 200_000,
        .cost = 0.02,
        .cost_kind = .reported,
    }, &bufs);
    try testing.expectEqualStrings("Oracle", view.kind);
    try testing.expectEqualStrings("Architecture check", view.title);
    try testing.expectEqualStrings("arch · ys_oracle_1", view.identity);
    try testing.expectEqualStrings("Running · 3m", view.metadata);
    try testing.expect(std.mem.find(u8, view.stats, "ctx 20%") != null);
    try testing.expect(std.mem.find(u8, view.stats, "4k in / 800 out") != null);
    // i18n wtip_conversation (src/i18n/i18n.odin:927).
    try testing.expectEqualStrings("Click to open conversation", view.footer);
}

// reference: src/gui/app_sidebar_card_test.odin:134 (agent.AWAITING_YOU + "Retained files");
// the prefix is src/agent/ymir_subagents.odin:83.
test "sidebar_card: the cleanup body drops the reference awaiting-you prefix" {
    var bufs: Buffers = .{};
    const v = subagent_view(.{
        .title = "entry-store",
        .id = "yw_1",
        .state = .done,
        .result = "awaiting cleanup · needs you: Retained files",
        .snapshot = .{ .kind = .delegate, .state = .done, .needs_you = true },
    }, &bufs);
    try testing.expectEqualStrings("Retained files", v.body);
}

// reference: src/gui/app_sidebar_card_test.odin:123 (test_side_card_real_adapters); texts: wtip_*,
// wk_role_* in src/i18n/i18n.odin:921-934, 1155-1160. Titles come from the sidebar, not the view.
test "sidebar_card: real adapters give the reference card texts" {
    var bufs: Buffers = .{};
    var w: Subagent = .{
        .title = "entry-store",
        .id = "yw_1",
        .state = .done,
        .result = "Original result",
        .snapshot = .{ .kind = .delegate, .state = .done, .agent = "orchestrator" },
    };
    var v = subagent_view(w, &bufs);
    try testing.expectEqualStrings("Orchestrator", v.kind);
    try testing.expectEqualStrings("", v.description);
    try testing.expectEqual(.none, v.description_kind);
    try testing.expectEqualStrings("Original result", v.body);
    try testing.expectEqualStrings("Result", v.heading);

    w.snapshot.?.needs_you = true;
    w.result = AWAITING_YOU_PREFIX ++ "Retained files";
    v = subagent_view(w, &bufs);
    try testing.expectEqualStrings("Its cleanup waits for you", v.heading);
    try testing.expectEqualStrings("Click to keep, retry or discard its files", v.footer);
    try testing.expectEqualStrings("Retained files", v.body);
    try testing.expectEqual(.warning, v.status_color);

    w.snapshot.?.needs_you = false;
    w.state = .failed;
    w.result = "Storage failed";
    v = subagent_view(w, &bufs);
    try testing.expectEqualStrings("Why it failed", v.heading);
    try testing.expectEqualStrings("Storage failed", v.body);
    try testing.expectEqual(.danger, v.status_color);
    try testing.expectEqual(.danger, v.body_color);

    // The reference Subagent's zero kind is Delegate (src/agent/subagents.odin:22).
    v = subagent_view(.{
        .title = "Unnamed subagent",
        .id = "",
        .state = .queued,
        .snapshot = .{ .kind = .delegate, .state = .queued },
    }, &bufs);
    try testing.expectEqualStrings("Subagent", v.kind);
    try testing.expectEqualStrings("cost unknown", v.stats);
    try testing.expectEqualStrings("", v.description);
    try testing.expectEqual(.none, v.description_kind);
    try testing.expectEqual(.muted, v.status_color);

    var oracle: Oracle = .{
        .session_name = "Oracle's actual name",
        .session_id = "ys_1",
        .input = 12000,
        .output = 1100,
        .cost = 0.004,
        .cost_kind = .estimated,
        .ctx_tokens = 380,
        .ctx_window = 1000,
    };
    v = oracle_view(oracle, &bufs);
    try testing.expectEqualStrings("Oracle", v.kind);
    try testing.expectEqualStrings("Oracle's actual name", v.title);
    try testing.expectEqualStrings("Ready for a question.", v.body);
    try testing.expectEqualStrings("", v.description);
    try testing.expectEqual(.none, v.description_kind);
    try testing.expectEqualStrings("estimated <$0.01 · ctx 38% · 12k in / 1.1k out", v.stats);
    try testing.expectEqualStrings("Click to open conversation", v.footer);
    oracle.failed = true;
    oracle.fail_msg = "Provider failed";
    v = oracle_view(oracle, &bufs);
    try testing.expectEqualStrings("Why it failed", v.heading);
    try testing.expectEqualStrings("Provider failed", v.body);
    try testing.expectEqual(.danger, v.body_color);
    v = oracle_view(.{ .session_id = "" }, &bufs);
    try testing.expectEqualStrings("Unnamed conversation", v.title);
    try testing.expectEqualStrings("", v.stats);
    try testing.expectEqualStrings("Ready for a question.", v.body);
}

// reference: src/gui/app_sidebar_card.odin:134 (side_card_stats)
test "sidebar_card: pack_stats wraps logical parts without splitting numbers from units" {
    const ctx = try Context.create(testing.allocator, .{});
    defer ctx.destroy(testing.allocator);
    ctx.metrics = titan.Metrics.pixels(.{ .width = 1000, .height = 700 }, 1);
    const measure = struct {
        fn width(_: *anyopaque, _: TextRole, text: []const u8) titan.metrics.Size {
            return .{ .width = @as(f32, @floatFromInt(text.len)) * 8, .height = 16 };
        }
    };
    var dummy: u8 = 0;
    ctx.measure = .{ .function = measure.width, .renderer = &dummy };
    ctx.in_frame = true;
    defer ctx.in_frame = false;

    var lines: StatsLines = .{};
    pack_stats(ctx, "sonnet · $0.05 · ctx 20% · 12k in / 1k out", 160, &lines);
    try testing.expect(lines.count >= 2);
    try testing.expectEqualStrings("sonnet · $0.05", lines.slice(0));

    // Overwide logical part degrades to "…".
    pack_stats(ctx, "very-long-model-identifier · $0.05", 64, &lines);
    try testing.expectEqual(@as(usize, 2), lines.count);
    try testing.expectEqualStrings("…", lines.slice(0));
    try testing.expectEqualStrings("$0.05", lines.slice(1));
}

test "sidebar_card: subagent_view falls back to task brief and omits empty description" {
    var bufs: Buffers = .{};
    const from_task = subagent_view(.{
        .title = "Cleanup",
        .id = "yw_task",
        .task = "  Find stale worktrees\nKeep uncommitted edits  ",
        .state = .running,
    }, &bufs);
    try testing.expectEqual(.task, from_task.description_kind);
    try testing.expectEqualStrings(
        "Find stale worktrees\nKeep uncommitted edits",
        from_task.description,
    );

    const explicit = subagent_view(.{
        .title = "Cleanup",
        .id = "yw_desc",
        .description = "Explicit description",
        .task = "Ignored when description is set",
        .state = .running,
    }, &bufs);
    try testing.expectEqual(.description, explicit.description_kind);
    try testing.expectEqualStrings("Explicit description", explicit.description);

    const blank = subagent_view(.{
        .title = "Cleanup",
        .id = "yw_blank",
        .description = "   ",
        .task = "\n\t  ",
        .state = .running,
    }, &bufs);
    try testing.expectEqual(.none, blank.description_kind);
    try testing.expectEqualStrings("", blank.description);
}

test "sidebar_card: running subagent shows loading state, not empty text, in frame" {
    const gpa = testing.allocator;
    const widths = [_]f32{ 520, 960 };
    for (widths) |w| {
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = w, .height = 480 }, 1));
        defer t.deinit();

        const Screen = struct {
            state: subagents.State,
            pub fn run(self: *@This(), c: *Context) Error!void {
                var bufs: Buffers = .{};
                const view = subagent_view(.{
                    .title = "Subagent",
                    .id = "yw_1",
                    .state = self.state,
                }, &bufs);
                try draw(c, .{ .x = 8, .y = 20, .width = 180, .height = 24 }, view, 6, 8);
            }
        };
        var screen: Screen = .{ .state = .running };
        _ = try t.settle(ctx, &screen);
        try testing.expect(ctx.find_tag("subagent_card") != null);
        try testing.expect(std.mem.find(u8, t.recorded(), "Now: Starting…") != null);
        try testing.expect(std.mem.find(u8, t.recorded(), "No current activity.") == null);

        screen.state = .done;
        _ = try t.settle(ctx, &screen);
        try testing.expect(std.mem.find(u8, t.recorded(), "Result: No summary recorded.") != null);

        screen.state = .failed;
        _ = try t.settle(ctx, &screen);
        try testing.expect(
            std.mem.find(u8, t.recorded(), "Why it failed: No error details recorded.") != null,
        );
    }
}

test "sidebar_card: markdown link in long result strips URL before truncation so verdict survives" {
    const gpa = testing.allocator;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 760, .height = 480 }, 1));
    defer t.deinit();

    const Screen = struct {
        pub fn run(_: *@This(), c: *Context) Error!void {
            var bufs: Buffers = .{};
            const view = subagent_view(.{
                .title = "Review",
                .id = "yw_link",
                .state = .done,
                .result = "Checked [sidebar.zig](file:///Users/dev/very/deep/worktree/path/" ++
                    "with/lots/of/nested/folders/to/push/verdict/past/truncation/" ++
                    "ui/app/sidebar.zig#L10-L99) — PASS",
            }, &bufs);
            try draw(c, .{ .x = 8, .y = 20, .width = 180, .height = 24 }, view, 6, 8);
        }
    };
    var screen: Screen = .{};
    _ = try t.settle(ctx, &screen);
    try testing.expect(std.mem.find(u8, t.recorded(), "Checked sidebar.zig") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "PASS") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "file:///") == null);
}

test "sidebar_card: running subagent displays live model and effort badge before completion" {
    var bufs: Buffers = .{};
    const neon = subagent_view(.{
        .title = "Implement",
        .id = "yw_neon",
        .state = .running,
        .snapshot = .{
            .state = .running,
            .model = "antigravity/gemini-4-neon",
            .thinking = "high",
        },
    }, &bufs);
    try testing.expectEqualStrings("Neon High", neon.model_badge);

    var bufs2: Buffers = .{};
    const opus = subagent_view(.{
        .title = "Review",
        .id = "yw_opus",
        .state = .running,
        .snapshot = .{
            .state = .running,
            .model = "anthropic/claude-opus-4-6",
            .thinking = "high",
        },
    }, &bufs2);
    try testing.expectEqualStrings("Opus High", opus.model_badge);

    const gpa = testing.allocator;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 760, .height = 480 }, 1));
    defer t.deinit();
    const Screen = struct {
        pub fn run(_: *@This(), c: *Context) Error!void {
            var b: Buffers = .{};
            const view = subagent_view(.{
                .title = "Implement",
                .id = "yw_live",
                .state = .running,
                .snapshot = .{
                    .state = .running,
                    .model = "antigravity/gemini-4-neon",
                    .thinking = "high",
                },
            }, &b);
            try draw(c, .{ .x = 8, .y = 20, .width = 180, .height = 24 }, view, 6, 8);
        }
    };
    var screen: Screen = .{};
    _ = try t.settle(ctx, &screen);
    try testing.expect(ctx.find_tag("card_model_badge") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "Neon High") != null);
}

test "sidebar_card: draw_associations_popover renders bounded rows and routes click" {
    const gpa = testing.allocator;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 640, .height = 400 }, 1));
    defer t.deinit();

    var list: AssociationList = .{};
    list.append(.{
        .kind = .issue,
        .number = 123,
        .title = "Card display polish",
        .state = .open,
    });
    list.append(.{
        .kind = .pr,
        .number = 45,
        .title = "Multi-issue hover popover",
        .state = .merged,
    });
    list.append(.{
        .kind = .issue,
        .number = 200,
        .title = "Waiting on you indicator",
        .state = .open,
    });
    list.append(.{
        .kind = .subagent,
        .label = "reviewer",
        .title = "Review diff",
        .state = .running,
    });

    const Screen = struct {
        list: *const AssociationList,
        last_clicked: ?usize = null,
        pub fn run(self: *@This(), c: *Context) Error!void {
            const res = try draw_associations_popover(
                c,
                .{ .x = 120, .y = 40, .width = 64, .height = 22 },
                self.list,
                6,
            );
            if (res.clicked) |idx| self.last_clicked = idx;
        }
    };
    var screen: Screen = .{ .list = &list };
    _ = try t.settle(ctx, &screen);
    const pop_id = ctx.find_tag("assoc_popover") orelse return error.MissingPopover;
    const box = ctx.box_of(pop_id) orelse return error.MissingPopoverBox;
    try testing.expect(box.x >= 0 and box.y >= 0);
    try testing.expect(box.x + box.width <= 640);
    try testing.expect(box.y + box.height <= 400);
    try testing.expect(std.mem.find(u8, t.recorded(), "Linked (4)") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "#123") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "PR #45") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "#200") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "reviewer") != null);

    try t.click_tag(ctx, "assoc_item_1");
    _ = try t.settle(ctx, &screen);
    try testing.expectEqual(@as(?usize, 1), screen.last_clicked);
}
