const std = @import("std");
const context = @import("context.zig");
const element = @import("element.zig");
const Field = @import("field.zig");
const metrics = @import("metrics.zig");
const renderer = @import("renderer.zig");
const Testing = @import("testing.zig").Testing;

const Context = context.Context;
const Error = context.Error;
const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expect_equal = std.testing.expectEqual;
const expect_string = std.testing.expectEqualStrings;

const Screen = struct {
    invalid: bool = false,
    disabled: bool = false,
    fired: bool = false,
    result: Field.Opened = undefined,

    pub fn run(screen: *Screen, ctx: *Context) Error!void {
        screen.result = try Field.new(.{ .number = 1 }).tag("field").label("Name")
            .required(true).description("Public name")
            .error_text(if (screen.invalid) "Enter a name" else "")
            .disabled(screen.disabled).begin(ctx, @src());
        defer Field.end(ctx);
        // Use a wrapper to check that the label reaches the control itself.
        _ = try element.box_begin(ctx, @src(), .{});
        defer ctx.close();
        const id = try ctx.make_id(@src(), .none);
        const hit = try element.interact(ctx, @src(), id, .{ .disabled = screen.disabled });
        screen.fired = hit.fired();
        var states = hit.states(false, screen.disabled);
        states.invalid = screen.result.invalid;
        const look = element.resolve(ctx, .input, .xs, states);
        try element.styled_open(ctx, id, look, .{
            .tag = "control",
            .semantic = .text_field,
            .accessible_label = "Placeholder",
            .width = .{ .fixed = if (ctx.metrics.unit == .pixel) 120 else 12 },
            .height = .{ .fixed = ctx.metrics.control_height(.medium) },
            .overlay_border = true,
        });
        ctx.close();
    }
};

fn has(recorded: []const u8, part: []const u8) !void {
    if (std.mem.find(u8, recorded, part) != null) return;
    std.debug.print("Missing {s} in:\n{s}", .{ part, recorded });
    return error.MissingCommand;
}

fn expect_geometry(frame_metrics: metrics.Metrics) !void {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var testing: Testing = .init(gpa, frame_metrics);
    defer testing.deinit();
    var screen: Screen = .{ .invalid = true };
    const frame = try renderer.run_frame(ctx, &testing, &screen);
    try expect(screen.result.invalid);
    try expect_equal(screen.result.id, ctx.find_tag("field").?);
    const recorded = testing.recorded();
    switch (frame_metrics.unit) {
        .cell => {
            try has(recorded, "text 0,0 4x1 role=ui color=text \"Name\"");
            try has(recorded, "text 4,0 2x1 role=ui color=danger \" *\"");
            try has(recorded, "rectangle 0,1 12x1 color=input radius=field tag=control");
            try has(recorded, "text 0,2 11x1 role=small color=muted \"Public name\"");
            try has(recorded, "text 1,3 12x1 role=small color=danger \"Enter a name\"");
        },
        .pixel => {
            try has(recorded, "text 0,0 32x16 role=ui color=text \"Name\"");
            try has(recorded, "text 32,0 16x16 role=ui color=danger \" *\"");
            try has(recorded, "rectangle 0,18 120x28 color=input radius=field tag=control");
            try has(recorded, "text 0,48 77x14 role=small color=muted \"Public name\"");
            try has(recorded, "text 14,64 84x14 role=small color=danger \"Enter a name\"");
            try has(recorded, "border 0,18 120x28 color=danger kind=hairline");
        },
    }
    try has(recorded, "icon=circle_alert");
    var named = false;
    var announced = false;
    std.debug.assert(frame.data.len <= ctx.options.elements_max);
    for (frame.data) |data| switch (data.semantic) {
        .text_field => {
            try expect_string("Name", frame.bytes(data.label));
            try expect(data.states.invalid);
            named = true;
        },
        .status => {
            try expect_string("Enter a name", frame.bytes(data.label));
            announced = true;
        },
        else => {},
    };
    try expect(named);
    try expect(announced);
}

// no reference test: `git grep -n "Field.new" a0301b53d -- src` finds no chained builder.
test "ymui field: each builder returns a changed copy" {
    const base = Field.new(.none).label("Name");
    const checked = base.required(true).error_text("Enter a name").tag("name");
    try expect(!base.look.required);
    try expect_string("", base.look.error_text);
    try expect_string("", base.look.tag);
    try expect(checked.look.required);
    try expect_string("Name", checked.look.label);
    try expect_string("Enter a name", checked.look.error_text);
    try expect_string("name", checked.look.tag);
}

test "ymui field: record the required label, control and notes in cells" {
    try expect_geometry(.cells(40, 10));
}

test "ymui field: record the required label, control and notes in pixels" {
    try expect_geometry(.pixels(.{ .width = 320, .height = 120 }, 1));
}

test "ymui field: clearing the error clears invalid and removes the status" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var testing: Testing = .init(gpa, .pixels(.{ .width = 320, .height = 120 }, 1));
    defer testing.deinit();
    var screen: Screen = .{ .invalid = true };
    _ = try renderer.run_frame(ctx, &testing, &screen);
    try expect(screen.result.invalid);
    screen.invalid = false;
    const frame = try renderer.run_frame(ctx, &testing, &screen);
    try expect(!screen.result.invalid);
    try expect(std.mem.find(u8, testing.recorded(), "icon=circle_alert") == null);
    try expect(std.mem.find(u8, testing.recorded(), "Enter a name") == null);
    try has(testing.recorded(), "border 0,18 120x28 color=border kind=hairline");
    std.debug.assert(frame.data.len <= ctx.options.elements_max);
    for (frame.data) |data| try expect(data.semantic != .status);
}

test "ymui field: a disabled label is muted and the disabled control cannot fire" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var testing: Testing = .init(gpa, .cells(40, 10));
    defer testing.deinit();
    var screen: Screen = .{ .disabled = true };
    _ = try renderer.run_frame(ctx, &testing, &screen);
    try has(testing.recorded(), "role=ui color=muted \"Name\"");
    try testing.click_tag(ctx, "control");
    try testing.press_key(.tab, .{});
    try testing.press_key(.enter, .{});
    _ = try renderer.run_frame(ctx, &testing, &screen);
    try expect(!screen.fired);
    try expect_equal(.none, ctx.focus);
}
