//! Gallery page for a one-time code and a color field.

const Wave7Fields = @This();
const context = @import("ymui").context;
const command = @import("ymui").command;
const element = @import("ymui").element;
const otp = @import("../controls/otp_input.zig");
const picker = @import("../controls/color_picker.zig");
const Context = context.Context;
const Error = context.Error;

const PALETTE = [_]command.Rgba{
    .{ .r = 55, .g = 121, .b = 168, .a = 255 },
    .{ .r = 58, .g = 143, .b = 118, .a = 255 },
    .{ .r = 210, .g = 158, .b = 76, .a = 255 },
    .{ .r = 204, .g = 96, .b = 96, .a = 255 },
    .{ .r = 156, .g = 112, .b = 185, .a = 255 },
    .{ .r = 98, .g = 115, .b = 131, .a = 128 },
};

code: otp.Code = .{
    .bytes = [_]u8{ '4', '2' } ++ @as([otp.DIGITS_MAX - 2]u8, @splat(0)),
    .len = 2,
},
color: command.Rgba = PALETTE[0],

pub fn draw(page: *Wave7Fields, ctx: *Context) Error!void {
    _ = try element.box_begin(ctx, @src(), .{ .direction = .column, .gap = .md });
    defer ctx.close();
    _ = try element.label(ctx, @src(), "Fields", .{ .role = .h2, .color = .strong });
    _ = try element.label(ctx, @src(), "One-time code", .{ .color = .muted });
    const entry = try otp.otp_input(ctx, @src(), &page.code, .{
        .tag = "wave7_otp_input",
        .group_size = 3,
        .masked = true,
    });
    const status = if (entry.complete) "Code complete" else "Type or paste six digits";
    _ = try element.label(ctx, @src(), status, .{ .role = .small, .color = .muted });
    _ = try element.label(ctx, @src(), "Color", .{ .color = .muted });
    _ = try picker.color_picker(ctx, @src(), &page.color, .{
        .tag = "wave7_color_picker",
        .palette = &PALETTE,
        .featured = PALETTE[0..2],
        .channel_controls = true,
    });
}
