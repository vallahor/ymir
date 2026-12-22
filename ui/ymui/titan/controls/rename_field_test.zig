const std = @import("std");
const context = @import("ymui").context;
const element = @import("ymui").element;
const metrics = @import("ymui").metrics;
const Testing = @import("ymui").testing.Testing;

const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const modes = [_]metrics.Metrics{ .cells(60, 30), .pixels(.{ .width = 480, .height = 440 }, 1) };
const RenameField = @import("rename_field.zig");
const TextField = @import("text_field.zig");

const Screen = struct {
    bytes: [32]u8 = undefined,
    len: u32 = 0,
    editing: bool = true,
    commits: u32 = 0,
    cancels: u32 = 0,

    fn reset(screen: *Screen) void {
        const name = "Old";
        @memcpy(screen.bytes[0..name.len], name);
        screen.len = name.len;
        screen.editing = true;
    }

    pub fn run(screen: *Screen, ctx: *context.Context) context.Error!void {
        _ = try element.box_begin(ctx, @src(), .{ .direction = .column, .width = .grow });
        defer element.box_end(ctx);
        if (screen.editing) {
            var name: TextField.TextBuffer = .init(&screen.bytes);
            name.len = screen.len;
            const response = try RenameField.show(ctx, @src(), &name, .{
                .tag = "name",
                .label = "Session name",
            });
            screen.len = name.len;
            switch (response) {
                .editing => {},
                .commit => screen.commits += 1,
                .cancel => screen.cancels += 1,
            }
            if (response != .editing) {
                screen.editing = false;
                ctx.refresh(@src());
            }
        }
    }
};

test "titan rename_field: opens focused with the name selected, commits and cancels once" {
    for (modes) |frame_metrics| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var view: Testing = .init(gpa, frame_metrics);
        defer view.deinit();
        var screen: Screen = .{};
        screen.reset();
        _ = try view.settle(ctx, &screen);
        try expectEqual(ctx.find_tag("name").?, ctx.focus);
        try view.type_char('N');
        _ = try view.settle(ctx, &screen);
        try std.testing.expectEqualStrings("N", screen.bytes[0..screen.len]);
        try expect(screen.editing);
        try view.press_key(.enter, .{});
        _ = try view.settle(ctx, &screen);
        try expectEqual(1, screen.commits);

        // The second rename starts again from the first stage.
        screen.reset();
        _ = try view.settle(ctx, &screen);
        try expect(screen.editing);
        try expectEqual(ctx.find_tag("name").?, ctx.focus);
        try view.press_key(.escape, .{});
        _ = try view.settle(ctx, &screen);
        try expectEqual(1, screen.commits);
        try expectEqual(1, screen.cancels);
    }
}
