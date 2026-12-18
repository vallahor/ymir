//! A conversation frame, independent of the layout of its body and reactions.
const std = @import("std");
const context = @import("ymui").context;
const element = @import("ymui").element;
const command = @import("ymui").command;
const id_file = @import("ymui").id;

const Context = context.Context;
const Error = context.Error;
const SourceLocation = std.lang.SourceLocation;

pub const Side = enum {
    assistant,
    user,

    pub fn alignment(side: Side) element.Align {
        return if (side == .user) .end else .start;
    }
};

pub const Run = enum {
    single,
    first,
    middle,
    last,

    pub fn starts(run: Run) bool {
        return run == .single or run == .first;
    }

    pub fn ends(run: Run) bool {
        return run == .single or run == .last;
    }
};

pub const Variant = enum { filled, outline, ghost };

pub const BubbleOptions = struct {
    key: id_file.Key = .none,
    tag: []const u8 = "",
    side: Side = .assistant,
    run: Run = .single,
    variant: Variant = .filled,
    tail: bool = false,
    /// The frame's width, not including the small tail below it.
    width: element.Sizing = .fit,
    width_max: f32 = 0,
    disabled: bool = false,
    tab_index: u16 = 0,
};

pub const Frame = struct {
    id: id_file.Id,
    side: Side,
    tail_color: command.ColorToken,
};

/// Open a body slot. Draw arbitrary content and any reactions here, then call `bubble_end`.
pub fn bubble_begin(ctx: *Context, src: SourceLocation, options: BubbleOptions) Error!Frame {
    _ = try element.box_begin(ctx, src, .{
        .key = options.key,
        .width = .grow,
        .direction = .column,
        .align_x = options.side.alignment(),
    });
    errdefer element.box_end(ctx);
    const fill: command.ColorToken = switch (options.variant) {
        .filled => if (options.side == .user) .raised else .surface,
        .outline, .ghost => .none,
    };
    const id = try element.box_begin(ctx, @src(), .{
        .tag = options.tag,
        .width = options.width,
        .width_max = options.width_max,
        .direction = .column,
        .semantic = .group,
        .states = .{ .disabled = options.disabled },
        .padding_x = .md,
        .padding_top = if (options.run.starts()) .sm else .xs,
        .padding_bottom = if (options.run.ends()) .sm else .xs,
        .gap = .xs,
        .clip_x = true,
        .fill = fill,
        .border = if (options.variant == .outline) .thin else .none,
        .radius = if (options.run == .single) .bubble else .inner,
        .square_bottom = !options.run.ends(),
    });
    return .{
        .id = id,
        .side = options.side,
        .tail_color = if (!options.tail or !options.run.ends() or options.variant == .ghost)
            .none
        else if (options.disabled) .faint else if (fill == .none) .border else fill,
    };
}

pub fn bubble_end(ctx: *Context, frame: Frame) Error!void {
    element.box_end(ctx);
    defer element.box_end(ctx);
    if (frame.tail_color == .none) return;
    _ = try element.box_begin(ctx, @src(), .{ .padding_x = .md, .width = .fit });
    defer element.box_end(ctx);
    _ = try element.label(ctx, @src(), if (frame.side == .user) "◢" else "◣", .{
        .role = .small,
        .color = frame.tail_color,
        .wrap = .none,
    });
}
