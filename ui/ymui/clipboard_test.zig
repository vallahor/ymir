const std = @import("std");
const context = @import("context.zig");
const metrics = @import("metrics.zig");
const Testing = @import("testing.zig").Testing;

const gpa = std.testing.allocator;
const modes = [_]metrics.Metrics{ .cells(60, 30), .pixels(.{ .width = 480, .height = 440 }, 1) };
const Clipboard = @import("kit/clipboard.zig");
const IconButton = @import("kit/icon_button.zig");
const renderer = @import("renderer.zig");

const Screen = struct {
    value: []const u8 = "alpha",
    disabled: bool = false,
    show_label: bool = false,

    pub fn run(screen: Screen, ctx: *context.Context) context.Error!void {
        _ = try Clipboard.draw(ctx, @src(), screen.value, .{
            .tag = "copy",
            .disabled = screen.disabled,
            .show_label = screen.show_label,
            .label = "Copy path",
        });
    }
};

test "ymui clipboard: click, Enter and Space copy; check feedback expires and re-arms" {
    for (modes) |frame_metrics| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var view: Testing = .init(gpa, frame_metrics);
        defer view.deinit();
        _ = try view.settle(ctx, Screen{});
        const id = ctx.find_tag("copy").?;
        const box = ctx.box_of(id).?;
        try std.testing.expectEqual(IconButton.side_of(&frame_metrics, .default), box.width);
        try std.testing.expectEqual(box.width, box.height);
        try view.click_tag(ctx, "copy");
        view.clock_ms = 100;
        const pressed = try renderer.run_frame(ctx, &view, Screen{});
        try std.testing.expectEqualStrings("alpha", pressed.bytes(pressed.extras.clipboard.?));
        try std.testing.expectEqualStrings("alpha", view.clipboard_text());
        view.clock_ms = 1500;
        _ = try renderer.run_frame(ctx, &view, Screen{});
        try std.testing.expect(std.mem.find(u8, view.recorded(), "icon=check") != null);
        try std.testing.expectEqual(box, ctx.box_of(id).?);
        try view.press_key(.enter, .{});
        _ = try renderer.run_frame(ctx, &view, Screen{ .value = "beta" });
        try std.testing.expectEqualStrings("beta", view.clipboard_text());
        view.clock_ms = 1600;
        _ = try renderer.run_frame(ctx, &view, Screen{});
        try std.testing.expect(std.mem.find(u8, view.recorded(), "icon=check") != null);
        view.clock_ms = 4_000;
        const expired = try renderer.run_frame(ctx, &view, Screen{});
        try std.testing.expect(expired.extras.clipboard == null);
        try std.testing.expect(std.mem.find(u8, view.recorded(), "icon=copy") != null);
        try std.testing.expect(std.mem.find(u8, view.recorded(), "icon=check") == null);
        try view.type_char(' ');
        _ = try view.settle(ctx, Screen{ .value = "gamma" });
        try std.testing.expectEqualStrings("gamma", view.clipboard_text());
        _ = try view.settle(ctx, Screen{ .disabled = true });
        try view.click_tag(ctx, "copy");
        _ = try view.settle(ctx, Screen{ .value = "ignored", .disabled = true });
        try std.testing.expectEqualStrings("gamma", view.clipboard_text());
    }
}

test "ymui clipboard: the visible label follows activation and timeout" {
    for (modes) |frame_metrics| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var view: Testing = .init(gpa, frame_metrics);
        defer view.deinit();
        var screen: Screen = .{ .show_label = true };
        _ = try view.settle(ctx, screen);
        const id = ctx.find_tag("copy").?;
        const box = ctx.box_of(id).?;
        try std.testing.expect(box.width > box.height);
        try std.testing.expect(std.mem.find(u8, view.recorded(), "\"Copy path\"") != null);

        try view.press_key(.tab, .{});
        _ = try view.settle(ctx, screen);
        try std.testing.expectEqual(id, ctx.focus);
        try view.press_key(.enter, .{});
        screen.value = "build.log";
        _ = try view.settle(ctx, screen);
        try std.testing.expectEqualStrings("build.log", view.clipboard_text());
        try std.testing.expectEqual(id, ctx.find_tag("copy").?);
        try std.testing.expect(std.mem.find(u8, view.recorded(), "\"Copied\"") != null);

        view.clock_ms += 1_500;
        _ = try view.settle(ctx, screen);
        try std.testing.expect(std.mem.find(u8, view.recorded(), "\"Copy path\"") != null);
        try std.testing.expect(std.mem.find(u8, view.recorded(), "\"Copied\"") == null);
        try view.click_tag(ctx, "copy");
        screen.value = "other.log";
        _ = try view.settle(ctx, screen);
        try std.testing.expectEqualStrings("other.log", view.clipboard_text());

        screen.disabled = true;
        _ = try view.settle(ctx, screen);
        try view.click_tag(ctx, "copy");
        screen.value = "ignored";
        _ = try view.settle(ctx, screen);
        try std.testing.expectEqualStrings("other.log", view.clipboard_text());
    }
}
