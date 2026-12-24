//! Pending steers rendered as tail bubbles in the timeline, after the last timeline row and
//! before the "Working" line, sharing the exact geometry of delivered user bubbles.
const std = @import("std");
const titan = @import("titan");
const queue_file = @import("../composer/queue.zig");

const Context = titan.Context;
const Error = titan.context.Error;
const elements = titan.elements;
const div = elements.div;
const Button = titan.components.Button;
const IconButton = titan.components.IconButton;
const Gap = titan.components.Gap;

const BUBBLE_FRACTION: f32 = 0.8;

pub const DrawOptions = struct {
    width: f32,
    editing: queue_file.Key = .none,
    queue_update: bool = false,
    preceded_by_non_user: bool = false,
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

fn bubble_width_for(ctx: *const Context, q: *const queue_file.Queue, i: usize, width: f32) f32 {
    const body = q.text(@intCast(i));
    const range = q.ranges[i];
    var max_line_w: f32 = 0;
    if (range.len > 0 and range.at + range.len <= q.pieces.items.len) {
        for (q.pieces.items[range.at..][0..range.len]) |piece| {
            const slice = body[piece.start..piece.end];
            const w = ctx.metrics.text_width(ctx.label_size(.{}, slice).width);
            if (w > max_line_w) max_line_w = w;
        }
    } else if (body.len > 0) {
        max_line_w = ctx.metrics.text_width(ctx.label_size(.{}, body).width);
    }
    return @min(width * BUBBLE_FRACTION, max_line_w + bubble_padding(ctx));
}

fn line_count_for(q: *const queue_file.Queue, i: usize) u32 {
    const range = q.ranges[i];
    if (range.len > 0 and range.at + range.len <= q.pieces.items.len) return range.len;
    return 1;
}

pub fn measure(ctx: *const Context, q_opt: ?*const queue_file.Queue, opts: DrawOptions) f32 {
    const q = q_opt orelse return 0;
    const total_steers = q.steer_count();
    if (total_steers == 0) return 0;
    const s = ctx.metrics.chat;
    const edge = bubble_edge(ctx);
    var height: f32 = if (opts.preceded_by_non_user) s.message else 0;
    var drawn: u32 = 0;
    for (0..q.count) |i| {
        if (q.modes[i] != .steer) continue;
        const lines_n = line_count_for(q, i);
        height += s.action_line;
        height += 2 * edge + @as(f32, @floatFromInt(lines_n)) * s.body_line;
        drawn += 1;
        if (drawn < total_steers) {
            height += s.own_neighbor;
        } else {
            height += s.action_line + s.footer;
        }
    }
    return height;
}

pub fn draw(
    ctx: *Context,
    q: *queue_file.Queue,
    opts: DrawOptions,
) Error!?queue_file.Action {
    const total_steers = q.steer_count();
    if (total_steers == 0) return null;
    const s = ctx.metrics.chat;
    const border: f32 = @floatFromInt(ctx.metrics.border(.thin));
    const edge = bubble_edge(ctx);
    const inner_pad = @max(0, edge - border);
    var action: ?queue_file.Action = null;

    if (opts.preceded_by_non_user and s.message > 0) {
        try Gap.put_h(ctx, @src(), s.message);
    }

    var drawn: u32 = 0;
    for (0..q.count) |i| {
        if (q.modes[i] != .steer) continue;
        const idx: u32 = @intCast(i);
        const key = q.keys[i];
        const entry_id = q.id(idx);
        const handoff = q.handoffs[i];
        const edited = key != .none and key == opts.editing;
        const bounds = q.mode_bounds(idx);
        const num_key: titan.id.Key = .{ .number = @backingInt(key) };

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
                })) action = .{ .source = .remote, .key = key, .kind = .cancel_edit };
            } else if (handoff != .sent) {
                if (try Button.draw(ctx, @src(), "Back to queue", .{
                    .key = num_key,
                    .tag = "pending_steer_back",
                    .icon = .arrow_down,
                    .variant = .subtle,
                    .size = .compact,
                })) {
                    q.note_focus(entry_id, .back);
                    action = .{ .source = .remote, .key = key, .kind = .back };
                }
                if (try IconButton.button(ctx, @src(), .pencil, .{
                    .key = num_key,
                    .tag = "pending_steer_edit",
                    .accessible_label = "Edit",
                    .tooltip_text = "Edit",
                    .tooltip_options = .{ .side = .above },
                    .icon_size = .small,
                })) {
                    q.note_focus(entry_id, .edit);
                    action = .{ .source = .remote, .key = key, .kind = .edit };
                }
                if (opts.queue_update and bounds.count >= 2) {
                    if (try IconButton.button(ctx, @src(), .chevron_up, .{
                        .key = num_key,
                        .tag = "pending_steer_up",
                        .accessible_label = "Move up",
                        .tooltip_text = "Move up",
                        .tooltip_options = .{ .side = .above },
                        .icon_size = .small,
                        .disabled = bounds.first,
                    })) {
                        q.note_focus(entry_id, .move_up);
                        action = .{ .source = .remote, .key = key, .kind = .move_up };
                    }
                    if (try IconButton.button(ctx, @src(), .chevron_down, .{
                        .key = num_key,
                        .tag = "pending_steer_down",
                        .accessible_label = "Move down",
                        .tooltip_text = "Move down",
                        .tooltip_options = .{ .side = .above },
                        .icon_size = .small,
                        .disabled = bounds.last,
                    })) {
                        q.note_focus(entry_id, .move_down);
                        action = .{ .source = .remote, .key = key, .kind = .move_down };
                    }
                }
            }
            {
                const sp_id = try ctx.make_id(@src(), .{ .number = @backingInt(key) + 2 * queue_file.ROWS_MAX });
                var sp_tree = elements.open(ctx);
                defer sp_tree.close();
                try sp_tree.lower(ctx, div().with_id(sp_id).w(.grow));
            }
            const tag_text = if (handoff == .sent)
                "Steer · sent to the agent"
            else
                "Steer · not read yet";
            {
                const tag_id = try ctx.make_id(@src(), .{ .number = @backingInt(key) + 3 * queue_file.ROWS_MAX });
                var tag_tree = elements.open(ctx);
                defer tag_tree.close();
                try tag_tree.lower(ctx, div().with_id(tag_id).gap(.xs).items_center().tag("pending_steer_tag")
                    .child(elements.text(titan.command.Icon.corner_down_right.glyph())
                        .icon(.corner_down_right).text_role(.small).text_color(.accent_text)
                        .whitespace_nowrap())
                    .child(elements.text(tag_text).text_role(.small).text_color(.accent_text)
                    .whitespace_nowrap()));
            }
            hdr.end(ctx);
        }

        if (action == null and opts.queue_update and handoff != .sent and !edited and
            bounds.count >= 2 and q.focused_matches(entry_id))
        {
            if (queue_file.Queue.take_alt_arrow(ctx, .up)) {
                if (!bounds.first) action = .{ .source = .remote, .key = key, .kind = .move_up };
            } else if (queue_file.Queue.take_alt_arrow(ctx, .down)) {
                if (!bounds.last) action = .{ .source = .remote, .key = key, .kind = .move_down };
            }
        }

        // Bubble: exact same geometry as delivered user_bubble in timeline_view.zig.
        const bubble_w = bubble_width_for(ctx, q, i, opts.width);
        const body = q.text(idx);
        const range = q.ranges[i];
        {
            const group_id = try ctx.make_id(@src(), num_key);
            const group_tree = try elements.open(ctx).begin_and_close(ctx, div().with_id(group_id)
                .flex_col().w(.{ .percent = 1 }).items_end());
            defer group_tree.end(ctx);

            const bubble_id = try ctx.make_id(@src(), .{ .number = @backingInt(key) + queue_file.ROWS_MAX });
            const bubble_tree = try elements.open(ctx).begin_and_close(ctx, div().with_id(bubble_id)
                .flex_col().w(.{ .fixed = bubble_w }).px(.lg).border(.thin)
                .bg(ctx.options.theme.title_fill).rounded(.bubble).tag("pending_steer_bubble"));
            defer bubble_tree.end(ctx);

            if (inner_pad > 0) {
                const tp_id = try ctx.make_id(@src(), .{ .number = @backingInt(key) + 4 * queue_file.ROWS_MAX });
                var tp_tree = elements.open(ctx);
                defer tp_tree.close();
                try tp_tree.lower(ctx, Gap.h(inner_pad).with_id(tp_id));
            }
            if (range.len > 0 and range.at + range.len <= q.pieces.items.len) {
                for (q.pieces.items[range.at..][0..range.len]) |piece| {
                    var line_tree = elements.open(ctx);
                    defer line_tree.close();
                    try line_tree.lower(ctx, div().h(.{ .fixed = s.body_line }).items_center()
                        .child(elements.text(body[piece.start..piece.end]).text_color(.text)
                        .whitespace_nowrap()));
                }
            } else {
                var line_tree = elements.open(ctx);
                defer line_tree.close();
                try line_tree.lower(ctx, div().h(.{ .fixed = s.body_line }).items_center()
                    .child(elements.text(body).text_color(.text).whitespace_nowrap()));
            }
            if (inner_pad > 0) {
                const bp_id = try ctx.make_id(@src(), .{ .number = @backingInt(key) + 5 * queue_file.ROWS_MAX });
                var bp_tree = elements.open(ctx);
                defer bp_tree.close();
                try bp_tree.lower(ctx, Gap.h(inner_pad).with_id(bp_id));
            }
        }

        drawn += 1;
        const after_gap = if (drawn < total_steers) s.own_neighbor else s.action_line + s.footer;
        if (after_gap > 0) {
            const ag_id = try ctx.make_id(@src(), .{ .number = @backingInt(key) + 6 * queue_file.ROWS_MAX });
            var ag_tree = elements.open(ctx);
            defer ag_tree.close();
            try ag_tree.lower(ctx, Gap.h(after_gap).with_id(ag_id));
        }
    }
    return action;
}
