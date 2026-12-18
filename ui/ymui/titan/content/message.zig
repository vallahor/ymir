//! A chat message with caller-drawn avatar and body slots, and optional footer actions.
const std = @import("std");
const context = @import("ymui").context;
const element = @import("ymui").element;
const command = @import("ymui").command;
const id_file = @import("ymui").id;
const Button = @import("../controls/kit_button.zig");
const bubble = @import("bubble.zig");
const badge = @import("badges.zig");
const Badge = @import("kit_badge.zig");

const Context = context.Context;
const Error = context.Error;
const SourceLocation = std.lang.SourceLocation;

pub const Status = enum {
    none,
    sending,
    sent,
    failed,

    fn caption(status: Status) []const u8 {
        return switch (status) {
            .none => "",
            .sending => "Sending",
            .sent => "Sent",
            .failed => "Failed",
        };
    }
};

pub const ACTIONS_MAX = 8;
pub const Action = struct {
    label: []const u8,
    tag: []const u8 = "",
    icon: command.Icon = .none,
};

pub const MessageOptions = struct {
    key: id_file.Key = .none,
    tag: []const u8 = "",
    author: []const u8 = "",
    time: []const u8 = "",
    side: bubble.Side = .assistant,
    run: bubble.Run = .single,
    status: Status = .none,
    /// An avatar lane in the frame's unit. Only the first message of a run draws in it.
    avatar_width: ?f32 = null,
    actions: []const Action = &.{},
    disabled: bool = false,
    tab_index: u16 = 0,
};

pub const Frame = struct {
    id: id_file.Id,
    avatar: bool,
    reveal_actions: bool,
    options: MessageOptions,
};

/// Open the message. If `frame.avatar`, draw the avatar now. Then call `message_body`.
/// `disabled` applies to the message chrome; the caller owns interactive body content.
pub fn message_begin(ctx: *Context, src: SourceLocation, options: MessageOptions) Error!Frame {
    std.debug.assert(options.actions.len <= ACTIONS_MAX);
    const id = try ctx.make_id(src, options.key);
    const tab = if (options.actions.len != 0 and !options.disabled)
        try ctx.tab_stop(id, .field, options.tab_index)
    else
        context.TabHit{};
    const over = if (ctx.target_of(id)) |target|
        ctx.pointer_match(target) == .yes
    else
        false;
    try element.box_open(ctx, id, .{
        .tag = options.tag,
        .width = .grow,
        .gap = .md,
        .semantic = .group,
        .accessible_label = options.author,
        .states = .{ .focus = tab.ring, .disabled = options.disabled },
        .border = if (tab.ring) .focus else .none,
        .border_color = .focus,
        .reserve_border = false,
    });
    errdefer element.box_end(ctx);
    if (options.avatar_width) |width| {
        std.debug.assert(std.math.isFinite(width) and width >= 0);
        _ = try element.box_begin(ctx, @src(), .{ .width = .{ .fixed = width } });
        if (!options.run.starts()) element.box_end(ctx);
    }
    return .{
        .id = id,
        .avatar = options.avatar_width != null and options.run.starts(),
        .reveal_actions = over or tab.ring,
        .options = options,
    };
}

/// Close the avatar slot, if any, and draw the message header. Draw the body next.
pub fn message_body(ctx: *Context, frame: Frame) Error!void {
    if (frame.avatar) element.box_end(ctx);
    const options = frame.options;
    _ = try element.box_begin(ctx, @src(), .{
        .width = .grow,
        .direction = .column,
        .align_x = options.side.alignment(),
        .gap = .xs,
    });
    errdefer element.box_end(ctx);
    if (!options.run.starts() or (options.author.len == 0 and options.time.len == 0)) return;
    _ = try element.box_begin(ctx, @src(), .{ .gap = .md, .align_y = .center });
    defer element.box_end(ctx);
    if (options.author.len != 0) _ = try element.label(ctx, @src(), options.author, .{
        .wrap = .none,
        .role = .bold,
        .color = if (options.disabled) .faint else .strong,
    });
    if (options.time.len != 0) _ = try element.label(ctx, @src(), options.time, .{
        .wrap = .none,
        .role = .small,
        .color = if (options.disabled) .faint else .muted,
    });
}

/// Draw the footer and close the message. The result is an index into `options.actions`.
/// The footer reserves its height to avoid moving rows on hover or keyboard focus.
pub fn message_end(ctx: *Context, frame: Frame) Error!?u32 {
    defer element.box_end(ctx);
    defer element.box_end(ctx);
    const options = frame.options;
    const has_actions = options.actions.len != 0 and !options.disabled;
    if (!has_actions and options.status == .none) return null;
    const footer = try element.box_begin(ctx, @src(), .{
        .height = if (has_actions) .{ .fixed = ctx.metrics.control_height(.compact) } else .fit,
        .gap = .sm,
        .align_y = .center,
    });
    defer element.box_end(ctx);
    if (options.status != .none) try Badge.draw(ctx, @src(), options.status.caption(), .{
        .tone = switch (options.status) {
            .none, .sent => .neutral,
            .sending => .accent,
            .failed => .danger,
        },
        .disabled = options.disabled,
    });
    if (!has_actions) return null;
    return footer_actions(ctx, frame, footer);
}

fn footer_actions(ctx: *Context, frame: Frame, footer: id_file.Id) Error!?u32 {
    const actions = frame.options.actions;
    std.debug.assert(actions.len <= ACTIONS_MAX);
    const src = @src();
    var visible = frame.reveal_actions;
    if (!visible and (ctx.focus != .none or ctx.capture != .none)) {
        for (actions, 0..) |_, index| {
            const id = id_file.make(footer, src, .{ .number = index });
            if (ctx.focus != id and ctx.capture != id) continue;
            visible = true;
            break;
        }
    }
    if (!visible) return null;
    var picked: ?u32 = null;
    for (actions, 0..) |action, index| {
        if (try Button.draw(ctx, src, action.label, .{
            .key = .{ .number = index },
            .tag = action.tag,
            .variant = .subtle,
            .size = .compact,
            .icon = action.icon,
            .tab_index = frame.options.tab_index,
        })) picked = @intCast(index);
    }
    return picked;
}
