const std = @import("std");
const TextField = @import("text_field.zig");
const context = @import("ymui").context;
const metrics = @import("ymui").metrics;
const Testing = @import("ymui").testing.Testing;

const gpa = std.testing.allocator;
const modes = [_]metrics.Metrics{ .cells(60, 30), .pixels(.{ .width = 480, .height = 440 }, 1) };
const InputGroup = @import("input_group.zig");
const renderer = @import("ymui").renderer;
const input = TextField;

const Screen = struct {
    query: input.TextBuffer,
    search: bool = true,
    disabled: bool = false,
    read_only: bool = false,
    clicks: u32 = 0,
    submits: u32 = 0,

    pub fn run(screen: *Screen, ctx: *context.Context) context.Error!void {
        const entry = TextField.new(.none).tag("entry").placeholder("Find")
            .read_only(screen.read_only);
        const group = InputGroup.new(.none).value(&screen.query).tag("group").input(entry)
            .disabled(screen.disabled);
        const result = if (screen.search)
            try group.search().clear_tag("clear").show(ctx, @src())
        else
            try group.prefix(.{ .text = "$" })
                .suffix(.{ .button = .{ .face = .{ .text = "USD" }, .tag = "addon" } })
                .show(ctx, @src());
        if (result.suffix_fired) screen.clicks += 1;
        if (result.input.submitted) screen.submits += 1;
    }
};

test "ymui input_group: lays out addons and keeps the input and button key paths" {
    for (modes) |frame_metrics| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var view: Testing = .init(gpa, frame_metrics);
        defer view.deinit();
        var bytes: [32]u8 = undefined;
        var screen: Screen = .{ .query = .init(&bytes), .search = false };
        _ = try view.settle(ctx, &screen);
        const group = ctx.box_of(ctx.find_tag("group").?).?;
        const entry = ctx.box_of(ctx.find_tag("entry").?).?;
        const addon = ctx.box_of(ctx.find_tag("addon").?).?;
        try std.testing.expect(entry.x > group.x);
        try std.testing.expectEqual(frame_metrics.gap(.xs), addon.x - entry.x - entry.width);
        try std.testing.expectApproxEqAbs(group.center().y, addon.center().y, 0.5);
        try std.testing.expect(std.mem.find(u8, view.recorded(), "\"$\"") != null);
        try view.press_key(.tab, .{});
        _ = try view.settle(ctx, &screen);
        try std.testing.expectEqual(ctx.find_tag("entry").?, ctx.focus);
        try view.type_char('5');
        try view.press_key(.enter, .{});
        _ = try view.settle(ctx, &screen);
        try std.testing.expectEqualStrings("5", screen.query.text());
        try std.testing.expectEqual(1, screen.submits);
        try view.press_key(.tab, .{});
        _ = try view.settle(ctx, &screen);
        try std.testing.expectEqual(ctx.find_tag("addon").?, ctx.focus);
        try view.press_key(.enter, .{});
        _ = try view.settle(ctx, &screen);
        try view.type_char(' ');
        _ = try view.settle(ctx, &screen);
        try view.click_tag(ctx, "addon");
        _ = try view.settle(ctx, &screen);
        try std.testing.expectEqual(3, screen.clicks);
    }
}

test "ymui input_group: the search frame insets its icon, caret, text and clear button" {
    for ([_]f32{ 1, 2 }) |density| {
        const measure: metrics.Metrics = .pixels(.{ .width = 640, .height = 320 }, density);
        const ctx = try context.Context.create(gpa, .{ .reduce_motion = true });
        defer ctx.destroy(gpa);
        var view: Testing = .init(gpa, measure);
        defer view.deinit();
        var bytes: [32]u8 = undefined;
        var screen: Screen = .{ .query = .init(&bytes) };
        try screen.query.set("needle");
        _ = try view.settle(ctx, &screen);
        try view.click_tag(ctx, "entry");
        try view.press_key(.home, .{});
        _ = try view.settle(ctx, &screen);
        const frame = try renderer.run_frame(ctx, &view, &screen);
        const group = ctx.box_of(ctx.find_tag("group").?).?;
        const entry = ctx.box_of(ctx.find_tag("entry").?).?;
        const clear = ctx.box_of(ctx.find_tag("clear").?).?;
        const icon = for (frame.commands) |item| {
            if (item.kind == .text) {
                const data = frame.user_data(&item) orelse continue;
                if (data.icon == .search) break item.box;
            }
        } else return error.NoSearchIcon;
        const gap = measure.gap(.text_pad);
        try std.testing.expectEqual(group.x + measure.gap(.md), icon.x);
        try std.testing.expectEqual(icon.x + icon.width + gap, frame.extras.caret.?.box.x);
        try std.testing.expectEqual(entry.x + entry.width + gap, clear.x);
        const right = group.x + group.width - measure.gap(.md);
        try std.testing.expectEqual(right, clear.x + clear.width);
        try std.testing.expect(icon.y >= group.y + measure.gap(.sm));
        try std.testing.expect(icon.y + icon.height <= group.y + group.height - measure.gap(.sm));
    }
}

test "ymui input_group: search clears on Escape and button activation only when enabled" {
    for (modes) |frame_metrics| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var view: Testing = .init(gpa, frame_metrics);
        defer view.deinit();
        var bytes: [32]u8 = undefined;
        var screen: Screen = .{ .query = .init(&bytes) };
        try screen.query.set("needle");
        _ = try view.settle(ctx, &screen);
        const clear_id = ctx.find_tag("clear").?;
        const size = frame_metrics.control_height(.compact);
        try std.testing.expectEqual(size, ctx.box_of(clear_id).?.width);
        try std.testing.expect(std.mem.find(u8, view.recorded(), "icon=search") != null);
        try view.press_key(.escape, .{}); // Not focused yet.
        _ = try view.settle(ctx, &screen);
        try std.testing.expectEqualStrings("needle", screen.query.text());
        try view.click_tag(ctx, "entry");
        _ = try view.settle(ctx, &screen);
        try view.press_key(.escape, .{ .ctrl = true });
        _ = try view.settle(ctx, &screen);
        try std.testing.expectEqualStrings("needle", screen.query.text());
        try std.testing.expectEqual(ctx.find_tag("entry").?, ctx.focus);
        try view.press_key(.escape, .{});
        _ = try view.settle(ctx, &screen);
        try std.testing.expectEqualStrings("", screen.query.text());
        try view.press_key(.tab, .{});
        _ = try view.settle(ctx, &screen);
        try std.testing.expect(ctx.focus != clear_id);
        try view.click_tag(ctx, "entry");
        _ = try view.settle(ctx, &screen);
        try view.type_char('a');
        _ = try view.settle(ctx, &screen);
        try view.press_key(.tab, .{});
        _ = try view.settle(ctx, &screen);
        try std.testing.expectEqual(clear_id, ctx.focus);
        try view.press_key(.enter, .{});
        _ = try view.settle(ctx, &screen);
        try std.testing.expectEqualStrings("", screen.query.text());
        try std.testing.expectEqual(ctx.find_tag("entry").?, ctx.focus);
        try view.type_char('b');
        _ = try view.settle(ctx, &screen);
        try view.click_tag(ctx, "clear");
        _ = try view.settle(ctx, &screen);
        try std.testing.expectEqualStrings("", screen.query.text());
        try screen.query.set("keep");
        screen.disabled = true;
        // A disabled text_input with text asks for a refresh even after layout.
        _ = try renderer.run_frame(ctx, &view, &screen);
        try view.click_tag(ctx, "clear");
        try view.press_key(.escape, .{});
        _ = try renderer.run_frame(ctx, &view, &screen);
        try std.testing.expectEqualStrings("keep", screen.query.text());
        screen.disabled = false;
        screen.read_only = true;
        _ = try view.settle(ctx, &screen);
        try view.click_tag(ctx, "clear");
        _ = try view.settle(ctx, &screen);
        try std.testing.expectEqualStrings("keep", screen.query.text());
        try view.click_tag(ctx, "entry");
        try view.press_key(.escape, .{});
        _ = try view.settle(ctx, &screen);
        try std.testing.expectEqualStrings("keep", screen.query.text());
    }
}

// no reference test: `git grep -n "InputGroup" a0301b53d -- src` finds no chained builder.
test "ymui input_group: search replaces the add-ons and keeps the given placeholder" {
    var bytes: [8]u8 = undefined;
    var buffer: input.TextBuffer = .init(&bytes);
    const base = InputGroup.new(.none).value(&buffer).prefix(.{ .text = "$" });
    const search = base.search().clear_label("Clear");
    try std.testing.expect(!base.searching);
    try std.testing.expect(search.searching);
    try std.testing.expectEqualStrings("Clear search", base.clear_button.label);
    try std.testing.expectEqualStrings("Clear", search.clear_button.label);
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var view: Testing = .init(gpa, modes[1]);
    defer view.deinit();
    var screen: Placeholder = .{ .group = search };
    _ = try renderer.run_frame(ctx, &view, &screen);
    try std.testing.expect(std.mem.find(u8, view.recorded(), "\"Search\"") != null);
    try std.testing.expect(std.mem.find(u8, view.recorded(), "\"$\"") == null);
    screen.group = search.input(TextField.new(.none).placeholder("Find"));
    _ = try renderer.run_frame(ctx, &view, &screen);
    try std.testing.expect(std.mem.find(u8, view.recorded(), "\"Find\"") != null);
}

const Placeholder = struct {
    group: InputGroup,

    pub fn run(screen: *Placeholder, ctx: *context.Context) context.Error!void {
        _ = try screen.group.show(ctx, @src());
    }
};

const Ordered = struct {
    value: input.TextBuffer,
    result: InputGroup.Result = undefined,
    read_only: bool = false,
    disabled: bool = false,

    pub fn run(screen: *Ordered, ctx: *context.Context) context.Error!void {
        screen.result = try InputGroup.new(.none).value(&screen.value)
            .disabled(screen.disabled)
            .input(TextField.new(.none).tag("value").read_only(screen.read_only))
            .prefixes(&.{
                .{ .button = .{ .face = .{ .text = "First" }, .tag = "first" } },
                .{ .button = .{ .face = .{ .text = "Second" }, .tag = "second" } },
            })
            .suffixes(&.{
                .{ .custom = counter },
                .{ .button = .{ .face = .{ .text = "Submit" }, .tag = "submit" } },
            }).show(ctx, @src());
    }

    fn counter(ctx: *context.Context, state: InputGroup.AddonState) context.Error!bool {
        const element = @import("ymui").element;
        const label = if (state.value.len == 1) "One" else "Many";
        _ = try element.label(ctx, @src(), label, .{ .tag = "counter" });
        return false;
    }
};

test "ymui input_group: ordered add-ons report only the child that fires" {
    for (modes) |frame_metrics| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var view: Testing = .init(gpa, frame_metrics);
        defer view.deinit();
        var bytes: [16]u8 = undefined;
        var screen: Ordered = .{ .value = .init(&bytes) };
        _ = try view.settle(ctx, &screen);
        const order = [_][]const u8{ "first", "second", "value", "counter", "submit" };
        for (order[0 .. order.len - 1], order[1..]) |left, right| {
            const before = ctx.box_of(ctx.find_tag(left).?).?;
            const after = ctx.box_of(ctx.find_tag(right).?).?;
            try std.testing.expectEqual(before.x + before.width + frame_metrics.gap(.xs), after.x);
        }
        try view.click_tag(ctx, "value");
        try view.type_char('a');
        _ = try renderer.run_frame(ctx, &view, &screen);
        try std.testing.expect(std.mem.find(u8, view.recorded(), "\"One\"") != null);
        try view.press_key(.enter, .{});
        _ = try renderer.run_frame(ctx, &view, &screen);
        try std.testing.expect(screen.result.input.submitted);
        try std.testing.expectEqual(0, screen.result.suffix_actions.count());
        try view.click_tag(ctx, "second");
        _ = try renderer.run_frame(ctx, &view, &screen);
        try std.testing.expect(screen.result.prefix_actions.isSet(1));
        try std.testing.expectEqual(1, screen.result.prefix_actions.count());
        try std.testing.expectEqual(0, screen.result.suffix_actions.count());
        try std.testing.expect(!screen.result.input.submitted);
        try std.testing.expect(!screen.result.prefix_fired);
        screen.read_only = true;
        _ = try view.settle(ctx, &screen);
        try view.click_tag(ctx, "value");
        try view.type_char('b');
        _ = try renderer.run_frame(ctx, &view, &screen);
        try std.testing.expectEqualStrings("a", screen.value.text());
        try view.click_tag(ctx, "submit");
        _ = try renderer.run_frame(ctx, &view, &screen);
        try std.testing.expect(screen.result.suffix_actions.isSet(1));
        try std.testing.expectEqual(1, screen.result.suffix_actions.count());
        try std.testing.expectEqual(0, screen.result.prefix_actions.count());
        screen.disabled = true;
        _ = try view.settle(ctx, &screen);
        try view.click_tag(ctx, "first");
        try view.click_tag(ctx, "submit");
        _ = try renderer.run_frame(ctx, &view, &screen);
        try std.testing.expectEqual(0, screen.result.prefix_actions.count());
        try std.testing.expectEqual(0, screen.result.suffix_actions.count());
    }
}
