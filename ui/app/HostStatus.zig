//! Connection state and controls shown above the composer.
const HostStatus = @This();
const std = @import("std");
const ymui = @import("ymui");

pub const State = enum {
    hidden,
    starting,
    failed,
    retrying,
    online,
    stale,
    incompatible,
    stopping,
};
pub const Action = enum { none, retry, restart };

state: State = .hidden,
action: Action = .none,
confirm: bool = false,
detail: [768]u8 = undefined,
detail_len: u32 = 0,

pub fn set_detail(status: *HostStatus, message: []const u8) void {
    const tail = message[message.len -| status.detail.len..];
    // A child can write bytes that are not UTF-8, or terminal control sequences.
    for (status.detail[0..tail.len], tail) |*out, byte| {
        out.* = if (std.ascii.isPrint(byte)) byte else ' ';
    }
    status.detail_len = @intCast(tail.len);
}

pub fn draw(status: *HostStatus, ctx: *ymui.Context) ymui.context.Error!void {
    const title: []const u8 = switch (status.state) {
        .hidden, .online => return,
        .starting => "Connecting to the session host…",
        .failed => "Could not connect to the session host",
        .retrying => "Session host disconnected. Retrying…",
        .stale => "The session host runs an older build of Ymir",
        .incompatible => "The session host uses an incompatible wire protocol",
        .stopping => "Restarting host…",
    };
    _ = try ymui.column_begin(ctx, @src(), .{
        .width = .grow,
        .padding_bottom = .sm,
    });
    defer ymui.column_end(ctx);
    _ = try ymui.row_begin(ctx, @src(), .{
        .tag = "host_status",
        .width = .grow,
        .fill = .input,
        .border = .thin,
        .overlay_border = true,
        .radius = .inner,
        .padding = .xs,
        .gap = .sm,
        .align_y = .center,
    });
    defer ymui.row_end(ctx);
    const text_slot = try ymui.column_begin(ctx, @src(), .{
        .width = .grow,
        .clip_x = true,
        .padding_left = .sm,
    });
    _ = try ymui.label(ctx, @src(), title, .{ .wrap = .none });
    const detail = status.detail[0..status.detail_len];
    if (detail.len > 0) {
        _ = try ymui.label(ctx, @src(), detail, .{ .wrap = .none, .color = .muted });
    }
    ymui.column_end(ctx);
    try ymui.tooltip(ctx, text_slot, if (detail.len > 0) detail else title, .above);
    switch (status.state) {
        .failed, .retrying => if (try ymui.button(ctx, @src(), "Retry", .{
            .tag = "host_retry",
        })) {
            status.action = .retry;
            ctx.refresh(@src());
        },
        .stale, .incompatible => {
            const label = if (status.confirm)
                "Restart: its sessions reconnect"
            else
                "Restart host";
            if (try ymui.button(ctx, @src(), label, .{ .tag = "host_restart" })) {
                if (status.confirm) status.action = .restart;
                status.confirm = !status.confirm;
                ctx.refresh(@src());
            }
        },
        else => {},
    }
}
