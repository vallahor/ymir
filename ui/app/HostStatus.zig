//! Connection state and controls shown above the composer.
const HostStatus = @This();
const std = @import("std");
const titan = @import("titan");
const elements = titan.elements;
const div = elements.div;

pub const State = enum {
    hidden,
    starting,
    failed,
    retrying,
    online,
    stale,
    incompatible,
    stopping,
    /// Passive read-only SQLite WAL observation of a session held by another window.
    observing,
};
pub const Action = enum { none, retry, restart, fork };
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

fn title(state: State) ?[]const u8 {
    return switch (state) {
        .hidden, .online => null,
        .starting => "Connecting to the session host…",
        .failed => "Could not connect to the session host",
        .retrying => "Session host disconnected. Retrying…",
        .stale => "The session host runs an older build of Ymir",
        .incompatible => "The session host uses an incompatible wire protocol",
        .stopping => "Restarting host…",
        .observing => "Observing session read-only",
    };
}

/// Why a list the host fills stays empty: null while the host serves or is coming.
pub fn unavailable(state: State) ?[]const u8 {
    return switch (state) {
        .failed, .retrying, .incompatible, .stopping => title(state),
        .hidden, .online, .stale, .starting, .observing => null,
    };
}

fn has_button(state: State) bool {
    return switch (state) {
        .failed, .retrying, .stale, .incompatible, .observing => true,
        .hidden, .online, .starting, .stopping => false,
    };
}
/// The height that `draw` takes in a pixel frame, with its space below: the frame takes it
/// from the timeline, so the composer under the strip stays inside the window.
pub fn height(status: *const HostStatus, ctx: *const titan.Context) f32 {
    const metrics = &ctx.metrics;
    if (metrics.unit != .pixel) return 0;
    const heading = title(status.state) orelse return 0;
    var text = ctx.label_size(.{}, heading).height;
    const detail = status.detail[0..status.detail_len];
    if (detail.len > 0) text += ctx.label_size(.{}, detail).height;
    const button = if (has_button(status.state)) metrics.control_height(.medium) else 0;
    return @max(text, button) + 2 * metrics.gap(.xs) + metrics.gap(.sm);
}

pub fn draw(status: *HostStatus, ctx: *titan.Context) titan.context.Error!void {
    const heading = title(status.state) orelse return;
    var tree = elements.open(ctx);
    defer tree.close();
    var column = try tree.begin(ctx, div().at(@src()).flex_col().w(.grow).pb(.sm));
    defer column.end(ctx);
    var row = try column.begin(ctx, div().at(@src()).tag("host_status").w(.grow).bg(.input)
        .border_1().overlay_border().rounded(.inner).p(.xs).gap(.sm).items_center());
    defer row.end(ctx);
    const detail = status.detail[0..status.detail_len];
    const slot = div().at(@src()).flex_col().w(.grow).overflow_x_hidden().pl(.sm)
        .child(elements.text(heading).whitespace_nowrap());
    if (detail.len > 0) {
        _ = slot.child(elements.text(detail).whitespace_nowrap().text_color(.muted));
    }
    const text_slot = try row.lower_id(ctx, slot);
    try titan.Tooltip.new(text_slot)
        .text(if (detail.len > 0) detail else heading)
        .side(.above)
        .show(ctx);
    switch (status.state) {
        .failed, .retrying => if (try titan.Button.wide(ctx, @src(), "Retry", .{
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
            if (try titan.Button.wide(ctx, @src(), label, .{ .tag = "host_restart" })) {
                if (status.confirm) status.action = .restart;
                status.confirm = !status.confirm;
                ctx.refresh(@src());
            }
        },
        .observing => if (try titan.Button.wide(ctx, @src(), "Fork", .{
            .tag = "host_fork",
        })) {
            status.action = .fork;
            ctx.refresh(@src());
        },
        else => {},
    }
}

// reference: src/gui/app_host_restart.odin:31
test "host status: stale strip requires confirm click before requesting restart" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 800, .height = 400 }, 1));
    defer t.deinit();

    var status: HostStatus = .{ .state = .stale };
    const Screen = struct {
        status: *HostStatus,
        pub fn run(self: *@This(), c: *titan.Context) titan.context.Error!void {
            try self.status.draw(c);
        }
    };
    var screen: Screen = .{ .status = &status };
    _ = try t.settle(ctx, &screen);
    try testing.expect(
        std.mem.find(u8, t.recorded(), "The session host runs an older build of Ymir") != null,
    );
    try testing.expect(std.mem.find(u8, t.recorded(), "Restart host") != null);
    try testing.expectEqual(Action.none, status.action);

    // First click asks for confirmation without restarting yet.
    try t.click_tag(ctx, "host_restart");
    _ = try t.settle(ctx, &screen);
    try testing.expect(status.confirm);
    try testing.expectEqual(Action.none, status.action);
    try testing.expect(std.mem.find(u8, t.recorded(), "Restart: its sessions reconnect") != null);

    // Second click confirms and emits the restart action.
    try t.click_tag(ctx, "host_restart");
    _ = try t.settle(ctx, &screen);
    try testing.expectEqual(Action.restart, status.action);
    try testing.expect(!status.confirm);

    // Stopping state shows restarting title with no button.
    status.state = .stopping;
    _ = try t.settle(ctx, &screen);
    try testing.expect(std.mem.find(u8, t.recorded(), "Restarting host…") != null);
    try testing.expect(ctx.find_tag("host_restart") == null);
}

test "host status: observing strip renders Fork button and emits fork action" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 800, .height = 400 }, 1));
    defer t.deinit();

    var status: HostStatus = .{ .state = .observing };
    status.set_detail("Open in another window (pid 4242). Fork to edit a writable copy.");
    const Screen = struct {
        status: *HostStatus,
        pub fn run(self: *@This(), c: *titan.Context) titan.context.Error!void {
            try self.status.draw(c);
        }
    };
    var screen: Screen = .{ .status = &status };
    _ = try t.settle(ctx, &screen);
    try testing.expect(std.mem.find(u8, t.recorded(), "Observing session read-only") != null);
    try testing.expect(ctx.find_tag("host_fork") != null);
    try t.click_tag(ctx, "host_fork");
    _ = try t.settle(ctx, &screen);
    try testing.expectEqual(Action.fork, status.action);
}
