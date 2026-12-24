//! Pending steers rendered as tail bubbles in the timeline, after the last timeline row and
//! before the "Working" line, sharing the exact geometry of delivered user bubbles.
const std = @import("std");
const titan = @import("titan");
const queue_file = @import("../composer/queue.zig");
const timeline_layout = @import("timeline_layout.zig");

const Allocator = std.mem.Allocator;
const Context = titan.Context;
const Error = titan.context.Error;
const Piece = titan.text_wrap.Piece;
const elements = titan.elements;
const div = elements.div;
const Button = titan.components.Button;
const Gap = titan.components.Gap;

const BUBBLE_FRACTION: f32 = 0.8;

pub const DrawOptions = struct {
    width: f32,
    editing: queue_file.Key = .none,
    queue_update: bool = false,
    preceded_by_non_user: bool = false,
};
pub const DrawResult = struct {
    action: ?queue_file.Action = null,
    fold_clicked: bool = false,
};

pub fn has_any(q: ?*const queue_file.Queue) bool {
    const queue = q orelse return false;
    return queue.steer_count() > 0;
}

fn bubble_padding(ctx: *const Context) f32 {
    const pad: f32 = @floatFromInt(ctx.metrics.space(.lg));
    return 2 * pad + 2 / @max(1, ctx.metrics.density);
}

fn bubble_edge(ctx: *const Context) f32 {
    const border: f32 = @floatFromInt(ctx.metrics.border(.thin));
    return @max(border, ctx.metrics.chat.bubble_inner);
}

fn rich_scale(ctx: *const Context) f32 {
    return ctx.metrics.line / 20;
}

const WrappedBubble = struct {
    pieces: []const Piece,
    shown_lines: u32,
    bubble_w: f32,
    has_fold: bool,
    can_less: bool,
    can_more: bool,
    can_full: bool,
};

fn wrap_bubble(
    arena: Allocator,
    ctx: *const Context,
    body: []const u8,
    width: f32,
    steer_more: u16,
    steer_open: bool,
) Allocator.Error!WrappedBubble {
    var pieces: std.ArrayList(Piece) = .empty;
    const wrap_w = @max(1, width * BUBBLE_FRACTION - bubble_padding(ctx));
    if (ctx.measure) |measure_fn| {
        var lines = std.mem.splitScalar(u8, body, '\n');
        var base: u32 = 0;
        while (lines.next()) |part| {
            const before = pieces.items.len;
            try titan.text_wrap.wrap_plain(arena, measure_fn, part, wrap_w, &pieces);
            if (pieces.items.len == before) {
                try pieces.append(arena, .{ .start = base, .end = base });
            } else {
                for (pieces.items[before..]) |*p| {
                    p.start += base;
                    p.end += base;
                }
            }
            base += @intCast(part.len + 1);
        }
    } else {
        try pieces.append(arena, .{ .start = 0, .end = @intCast(body.len) });
    }
    if (pieces.items.len == 0) {
        try pieces.append(arena, .{ .start = 0, .end = 0 });
    }

    const s = ctx.metrics.chat;
    const edge = bubble_edge(ctx);
    const scale = rich_scale(ctx);
    var shown_lines: u32 = @intCast(pieces.items.len);
    var can_more = false;
    var can_full = false;
    var can_less = false;
    if (timeline_layout.user_collapses(body) and scale > 0 and shown_lines > 0) {
        const full_h = @as(f32, @floatFromInt(shown_lines)) * s.body_line + 2 * edge;
        const more_h = @as(f32, @floatFromInt(steer_more)) * timeline_layout.USER_MORE_H;
        const max_h = if (steer_open)
            @as(f32, 0)
        else
            (timeline_layout.USER_FOLD_H + more_h) * scale;
        if (max_h > 0 and full_h > max_h) {
            const avail = @max(s.body_line, max_h - 2 * edge);
            const fit: u32 = @intFromFloat(@floor(avail / s.body_line));
            const clamped = @max(@as(u32, 1), fit);
            if (clamped < shown_lines) {
                shown_lines = clamped;
                can_more = true;
                const next_max_h = max_h + timeline_layout.USER_MORE_H * scale;
                can_full = full_h > next_max_h;
            }
        }
        can_less = steer_open or steer_more > 0;
    }
    const has_fold = can_more or can_less;

    var max_line_w: f32 = 0;
    for (pieces.items[0..shown_lines]) |piece| {
        const slice = body[piece.start..piece.end];
        const w = ctx.metrics.text_width(ctx.label_size(.{}, slice).width);
        if (w > max_line_w) max_line_w = w;
    }
    const fold_w: f32 = if (has_fold) blk: {
        const links = timeline_layout.user_fold_width(ctx, can_less, can_more, can_full);
        break :blk if (links > 0) links + bubble_padding(ctx) else 0;
    } else 0;
    const bubble_w = @min(
        width,
        @max(fold_w, @min(width * BUBBLE_FRACTION, max_line_w + bubble_padding(ctx))),
    );

    return .{
        .pieces = pieces.items,
        .shown_lines = shown_lines,
        .bubble_w = bubble_w,
        .has_fold = has_fold,
        .can_less = can_less,
        .can_more = can_more,
        .can_full = can_full,
    };
}

pub fn measure(
    gpa: Allocator,
    ctx: *const Context,
    q_opt: ?*const queue_file.Queue,
    opts: DrawOptions,
) Allocator.Error!f32 {
    const q = q_opt orelse return 0;
    const total_steers = q.steer_count();
    if (total_steers == 0) return 0;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const s = ctx.metrics.chat;
    const edge = bubble_edge(ctx);
    const fold_gap = 4 * rich_scale(ctx);
    var height: f32 = if (opts.preceded_by_non_user) s.message else 0;
    var drawn: u32 = 0;
    for (0..q.count) |i| {
        if (q.modes[i] != .steer) continue;
        const wrapped = try wrap_bubble(
            arena.allocator(),
            ctx,
            q.text(@intCast(i)),
            opts.width,
            q.steer_more[i],
            q.steer_open[i],
        );
        height += s.action_line;
        height += 2 * edge + @as(f32, @floatFromInt(wrapped.shown_lines)) * s.body_line;
        drawn += 1;
        if (wrapped.has_fold) {
            height += fold_gap + s.action_line + s.footer;
        } else if (drawn < total_steers) {
            height += s.own_neighbor;
        } else {
            height += s.action_line + s.footer;
        }
    }
    return height;
}

pub fn draw(
    gpa: Allocator,
    ctx: *Context,
    q: *queue_file.Queue,
    opts: DrawOptions,
) (Allocator.Error || Error)!DrawResult {
    const total_steers = q.steer_count();
    if (total_steers == 0) return .{};
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const s = ctx.metrics.chat;
    const border: f32 = @floatFromInt(ctx.metrics.border(.thin));
    const edge = bubble_edge(ctx);
    const inner_pad = @max(0, edge - border);
    const fold_gap = 4 * rich_scale(ctx);
    var result: DrawResult = .{};
    if (opts.preceded_by_non_user and s.message > 0) {
        try Gap.put_h(ctx, @src(), s.message);
    }

    var drawn: u32 = 0;
    for (0..q.count) |i| {
        if (q.modes[i] != .steer) continue;
        const idx: u32 = @intCast(i);
        const key = q.keys[i];
        const entry_id = q.id(idx);
        const can_act = switch (q.handoffs[i]) {
            .waiting, .offered => true,
        };
        const edited = key != .none and key == opts.editing;
        const bounds = q.mode_bounds(idx);
        const raw_key = @backingInt(key);
        const num_key: titan.id.Key = .{ .number = raw_key };
        var row_has_focus = false;

        // Header / action line: same height as delivered steer_tag (`s.action_line`).
        {
            const hdr_id = try ctx.make_id(@src(), num_key);
            var hdr_tree = elements.open(ctx);
            const hdr = try hdr_tree.begin_free(ctx, div().with_id(hdr_id)
                .tag("pending_steer_header")
                .w(.{ .percent = 1 })
                .h(.{ .fixed = s.action_line })
                .gap(.sm)
                .items_center());
            if (edited) {
                const lbl_id = try ctx.make_id(@src(), num_key);
                var lbl_tree = elements.open(ctx);
                defer lbl_tree.close();
                try lbl_tree.lower(ctx, elements.text("Editing in the composer")
                    .with_id(lbl_id).text_role(.small).text_color(.muted).whitespace_nowrap());
                if (try Button.draw(ctx, @src(), "Cancel", .{
                    .key = num_key,
                    .tag = "pending_steer_cancel_edit",
                    .variant = .subtle,
                    .size = .compact,
                })) result.action = .{ .source = .remote, .key = key, .kind = .cancel_edit };
            } else if (can_act) {
                if (try q.draw_button_action(
                    ctx,
                    @src(),
                    num_key,
                    "Back to queue",
                    entry_id,
                    .back,
                    &row_has_focus,
                    .{
                        .tag = "pending_steer_back",
                        .icon = .arrow_down,
                        .variant = .subtle,
                        .size = .compact,
                    },
                )) result.action = .{ .source = .remote, .key = key, .kind = .back };
                if (try q.draw_icon_action(
                    ctx,
                    @src(),
                    num_key,
                    .pencil,
                    entry_id,
                    .edit,
                    &row_has_focus,
                    .{
                        .tag = "pending_steer_edit",
                        .accessible_label = "Edit",
                        .tooltip_text = "Edit",
                        .tooltip_options = .{ .side = .above },
                        .icon_size = .small,
                    },
                )) result.action = .{ .source = .remote, .key = key, .kind = .edit };
                if (opts.queue_update and bounds.count >= 2) {
                    if (try q.draw_icon_action(
                        ctx,
                        @src(),
                        num_key,
                        .chevron_up,
                        entry_id,
                        .move_up,
                        &row_has_focus,
                        .{
                            .tag = "pending_steer_up",
                            .accessible_label = "Move up",
                            .tooltip_text = "Move up",
                            .tooltip_options = .{ .side = .above },
                            .icon_size = .small,
                            .disabled = bounds.first,
                        },
                    )) result.action = .{ .source = .remote, .key = key, .kind = .move_up };
                    if (try q.draw_icon_action(
                        ctx,
                        @src(),
                        num_key,
                        .chevron_down,
                        entry_id,
                        .move_down,
                        &row_has_focus,
                        .{
                            .tag = "pending_steer_down",
                            .accessible_label = "Move down",
                            .tooltip_text = "Move down",
                            .tooltip_options = .{ .side = .above },
                            .icon_size = .small,
                            .disabled = bounds.last,
                        },
                    )) result.action = .{ .source = .remote, .key = key, .kind = .move_down };
                }
            }
            {
                const sp_key: titan.id.Key = .{ .number = raw_key + 2 * queue_file.ROWS_MAX };
                const sp_id = try ctx.make_id(@src(), sp_key);
                var sp_tree = elements.open(ctx);
                defer sp_tree.close();
                try sp_tree.lower(ctx, div().with_id(sp_id).w(.grow));
            }
            const tag_text = switch (q.handoffs[i]) {
                .waiting, .offered => "Steer · not read yet",
            };
            {
                const tag_key: titan.id.Key = .{ .number = raw_key + 3 * queue_file.ROWS_MAX };
                const tag_id = try ctx.make_id(@src(), tag_key);
                var tag_tree = elements.open(ctx);
                defer tag_tree.close();
                const tag_el = div().with_id(tag_id).gap(.xs).items_center()
                    .tag("pending_steer_tag")
                    .child(elements.text(titan.command.Icon.corner_down_right.glyph())
                        .icon(.corner_down_right).text_role(.small).text_color(.accent_text)
                        .whitespace_nowrap())
                    .child(elements.text(tag_text).text_role(.small).text_color(.accent_text)
                    .whitespace_nowrap());
                try tag_tree.lower(ctx, tag_el);
            }
            hdr.end(ctx);
        }

        if (result.action == null and opts.queue_update and can_act and !edited and
            bounds.count >= 2 and row_has_focus)
        {
            if (queue_file.Queue.take_alt_arrow(ctx, .up)) {
                if (!bounds.first) {
                    result.action = .{ .source = .remote, .key = key, .kind = .move_up };
                }
            } else if (queue_file.Queue.take_alt_arrow(ctx, .down)) {
                if (!bounds.last) {
                    result.action = .{ .source = .remote, .key = key, .kind = .move_down };
                }
            }
        }

        // Bubble: exact same geometry as delivered user_bubble in timeline_view.zig.
        const body = q.text(idx);
        const wrapped = try wrap_bubble(
            arena.allocator(),
            ctx,
            body,
            opts.width,
            q.steer_more[i],
            q.steer_open[i],
        );
        {
            const group_id = try ctx.make_id(@src(), num_key);
            const group_tree = try elements.open(ctx).begin_and_close(ctx, div().with_id(group_id)
                .flex_col().w(.{ .percent = 1 }).items_end());
            defer group_tree.end(ctx);

            const b_key: titan.id.Key = .{ .number = raw_key + queue_file.ROWS_MAX };
            const bubble_id = try ctx.make_id(@src(), b_key);
            const bubble_tree = try elements.open(ctx).begin_and_close(ctx, div().with_id(bubble_id)
                .flex_col().w(.{ .fixed = wrapped.bubble_w }).px(.lg).border(.thin)
                .bg(ctx.options.theme.title_fill).rounded(.bubble).tag("pending_steer_bubble"));
            defer bubble_tree.end(ctx);

            if (inner_pad > 0) {
                const tp_key: titan.id.Key = .{ .number = raw_key + 4 * queue_file.ROWS_MAX };
                const tp_id = try ctx.make_id(@src(), tp_key);
                var tp_tree = elements.open(ctx);
                defer tp_tree.close();
                try tp_tree.lower(ctx, Gap.h(inner_pad).with_id(tp_id));
            }
            for (wrapped.pieces[0..wrapped.shown_lines], 0..) |piece, li| {
                const ln_key: titan.id.Key = .{
                    .number = raw_key * 1024 + @as(u64, @intCast(li)),
                };
                const ln_id = try ctx.make_id(@src(), ln_key);
                var line_tree = elements.open(ctx);
                defer line_tree.close();
                try line_tree.lower(ctx, div().with_id(ln_id).h(.{ .fixed = s.body_line })
                    .items_center()
                    .child(elements.text(body[piece.start..piece.end]).text_color(.text)
                    .whitespace_nowrap()));
            }
            if (inner_pad > 0) {
                const bp_key: titan.id.Key = .{ .number = raw_key + 5 * queue_file.ROWS_MAX };
                const bp_id = try ctx.make_id(@src(), bp_key);
                var bp_tree = elements.open(ctx);
                defer bp_tree.close();
                try bp_tree.lower(ctx, Gap.h(inner_pad).with_id(bp_id));
            }
        }

        drawn += 1;
        if (wrapped.has_fold) {
            if (fold_gap > 0) {
                const fg_key: titan.id.Key = .{ .number = raw_key + 6 * queue_file.ROWS_MAX };
                const fg_id = try ctx.make_id(@src(), fg_key);
                var fg_tree = elements.open(ctx);
                defer fg_tree.close();
                try fg_tree.lower(ctx, Gap.h(fold_gap).with_id(fg_id));
            }
            const fold_action = try timeline_layout.draw_user_fold_buttons(
                ctx,
                0x4000_0000 + @as(u32, @intCast(raw_key)),
                wrapped.can_less,
                wrapped.can_more,
                wrapped.can_full,
                s.action_line,
            );
            if (fold_action != .none) result.fold_clicked = true;
            switch (fold_action) {
                .none => {},
                .more => {
                    q.steer_more[i] +|= 1;
                    ctx.refresh(@src());
                },
                .full => {
                    q.steer_open[i] = true;
                    ctx.refresh(@src());
                },
                .less => {
                    q.steer_more[i] = 0;
                    q.steer_open[i] = false;
                    ctx.refresh(@src());
                },
            }
            if (s.footer > 0) {
                const ft_key: titan.id.Key = .{ .number = raw_key + 7 * queue_file.ROWS_MAX };
                const ft_id = try ctx.make_id(@src(), ft_key);
                var ft_tree = elements.open(ctx);
                defer ft_tree.close();
                try ft_tree.lower(ctx, Gap.h(s.footer).with_id(ft_id));
            }
        } else {
            const after_gap = if (drawn < total_steers)
                s.own_neighbor
            else
                s.action_line + s.footer;
            if (after_gap > 0) {
                const ag_key: titan.id.Key = .{ .number = raw_key + 6 * queue_file.ROWS_MAX };
                const ag_id = try ctx.make_id(@src(), ag_key);
                var ag_tree = elements.open(ctx);
                defer ag_tree.close();
                try ag_tree.lower(ctx, Gap.h(after_gap).with_id(ag_id));
            }
        }
    }
    return result;
}
