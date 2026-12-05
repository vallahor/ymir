const std = @import("std");
const context = @import("context.zig");
const Metrics = @import("metrics.zig").Metrics;
const text_input = @import("kit/text_field.zig");
const tags_input = @import("tags_input.zig");
const Testing = @import("testing.zig").Testing;

const testing = std.testing;
const gpa = testing.allocator;
const Tags = tags_input.Tags;

const Screen = struct {
    tags: Tags = .empty,
    draft: text_input.TextBuffer,
    disabled: bool = false,
    rejection: ?Tags.AddError = null,

    pub fn run(screen: *Screen, ctx: *context.Context) context.Error!void {
        const result = try tags_input.tags_input(ctx, @src(), &screen.tags, &screen.draft, .{
            .tag = "input-group",
            .input_tag = "draft",
            .remove_tags = &.{ "remove-first", "remove-second" },
            .disabled = screen.disabled,
            .count_max = 2,
        });
        if (result.rejection) |err| screen.rejection = err;
    }
};

test "ymui wave7 tags input: submit, reject, remove, and disable in cells and pixels" {
    for ([_]Metrics{ .cells(64, 12), .pixels(.{ .width = 640, .height = 300 }, 1) }) |metrics| {
        const ctx = try context.Context.create(gpa, .{ .reduce_motion = true });
        defer ctx.destroy(gpa);
        var frame: Testing = .init(gpa, metrics);
        defer frame.deinit();
        var draft_bytes: [96]u8 = undefined;
        var screen: Screen = .{ .draft = .init(&draft_bytes) };
        _ = try frame.settle(ctx, &screen);
        try frame.press_key(.tab, .none);
        _ = try frame.settle(ctx, &screen);
        try testing.expectEqual(ctx.find_tag("draft").?, ctx.focus);
        try frame.paste("  alpha  ");
        try frame.press_key(.enter, .none);
        _ = try frame.settle(ctx, &screen);
        try testing.expectEqual(1, screen.tags.count);
        try testing.expectEqualStrings("alpha", screen.tags.at(0));
        try testing.expectEqualStrings("", screen.draft.text());
        const chip = ctx.box_of(ctx.find_tag("remove-first").?).?;
        const draft = ctx.box_of(ctx.find_tag("draft").?).?;
        try testing.expect(chip.width > 0);
        try testing.expect(chip.y < draft.y);
        try testing.expect(std.mem.find(u8, frame.recorded(), "alpha") != null);

        try submit(ctx, &frame, &screen, "alpha");
        try testing.expectEqual(error.DuplicateTag, screen.rejection.?);
        try testing.expectEqual(1, screen.tags.count);
        try testing.expectEqualStrings("alpha", screen.draft.text());
        try submit(ctx, &frame, &screen, "beta");
        try testing.expectEqual(2, screen.tags.count);
        try testing.expectEqualStrings("beta", screen.tags.at(1));
        try submit(ctx, &frame, &screen, "gamma");
        try testing.expectEqual(error.TagsFull, screen.rejection.?);
        try testing.expectEqual(2, screen.tags.count);

        try frame.click_tag(ctx, "remove-first");
        _ = try frame.settle(ctx, &screen);
        try testing.expectEqual(1, screen.tags.count);
        try testing.expectEqualStrings("beta", screen.tags.at(0));
        try testing.expectEqual(ctx.find_tag("draft").?, ctx.focus);

        screen.disabled = true;
        _ = try frame.settle(ctx, &screen);
        try frame.click_tag(ctx, "remove-first");
        try frame.press_key(.enter, .none);
        _ = try frame.settle(ctx, &screen);
        try testing.expectEqual(1, screen.tags.count);
        try testing.expectEqualStrings("gamma", screen.draft.text());

        screen.disabled = false;
        try screen.draft.set("");
        _ = try frame.settle(ctx, &screen);
        try frame.click_tag(ctx, "draft");
        _ = try frame.settle(ctx, &screen);
        try frame.press_key(.backspace, .none);
        _ = try frame.settle(ctx, &screen);
        try testing.expectEqual(0, screen.tags.count);
        try testing.expect(ctx.find_tag("remove-first") == null);
    }
}

fn submit(
    ctx: *context.Context,
    frame: *Testing,
    screen: *Screen,
    value: []const u8,
) !void {
    try screen.draft.set(value);
    try frame.press_key(.enter, .none);
    _ = try frame.settle(ctx, screen);
}

test "ymui wave7 tags input: storage rejects invalid values without adding a tag" {
    var tags: Tags = .empty;
    try testing.expectError(error.EmptyTag, tags.add(""));
    try testing.expectError(error.InvalidUtf8, tags.add("\xff"));
    const long: [Tags.BYTES_MAX + 1]u8 = @splat('a');
    try testing.expectError(error.LongTag, tags.add(&long));
    try testing.expectEqual(0, tags.count);
}

test "ymui wave8 tags input: arrows reach chips across rows and return to the draft" {
    for ([_]Metrics{ .cells(24, 12), .pixels(.{ .width = 220, .height = 300 }, 1) }) |metrics| {
        const ctx = try context.Context.create(gpa, .{ .reduce_motion = true });
        defer ctx.destroy(gpa);
        var frame: Testing = .init(gpa, metrics);
        defer frame.deinit();
        var bytes: [64]u8 = undefined;
        var screen: Screen = .{ .draft = .init(&bytes) };
        try screen.tags.add("long-first-tag");
        try screen.tags.add("long-second-tag");
        _ = try frame.settle(ctx, &screen);
        const first = ctx.find_tag("remove-first").?;
        const second = ctx.find_tag("remove-second").?;
        const draft = ctx.find_tag("draft").?;
        try testing.expect(ctx.box_of(first).?.y < ctx.box_of(second).?.y);
        try frame.click_tag(ctx, "draft");
        _ = try frame.settle(ctx, &screen);
        try frame.press_key(.left, .none);
        _ = try frame.settle(ctx, &screen);
        try testing.expectEqual(second, ctx.focus);
        try frame.press_key(.left, .none);
        _ = try frame.settle(ctx, &screen);
        try testing.expectEqual(first, ctx.focus);
        try frame.press_key(.right, .none);
        try frame.press_key(.right, .none);
        _ = try frame.settle(ctx, &screen);
        try testing.expectEqual(draft, ctx.focus);
        try screen.draft.set("draft");
        try frame.press_key(.left, .none);
        _ = try frame.settle(ctx, &screen);
        try testing.expectEqual(draft, ctx.focus);
    }
}
