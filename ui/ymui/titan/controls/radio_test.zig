//! The radio group through whole frames: clicks, the arrows with wrap and disabled items,
//! one tab stop, disabled groups, the ring after Tab only, and its geometry in both units.

const std = @import("std");
const metrics = @import("ymui").metrics;
const context = @import("ymui").context;
const component = @import("ymui").component;
const radio_file = @import("radio.zig");
const RadioGroup = radio_file;
const Id = @import("ymui").id.Id;
const Testing = @import("ymui").testing.Testing;

const Context = context.Context;
const Error = context.Error;
const Metrics = metrics.Metrics;
const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const pixels: Metrics = .pixels(.{ .width = 320, .height = 200 }, 1);
const items: []const []const u8 = &.{ "A", "B", "C", "D" };
const off: []const bool = &.{ false, true, false, false };

const Screen = struct {
    selected: *u32,
    changes: *u32,
    group: RadioGroup,

    pub fn run(screen: Screen, ctx: *Context) Error!void {
        _ = try component.column_begin(ctx, @src(), .{});
        if (try screen.group.items(items).selected(screen.selected).show(ctx, @src())) {
            screen.changes.* += 1;
        }
        component.column_end(ctx);
    }
};

const Probe = struct {
    ctx: *Context,
    t: Testing,
    selected: u32 = 0,
    changes: u32 = 0,
    group: RadioGroup = RadioGroup.new(.none).tag("radio").disabled_items(off),

    fn init(frame_metrics: Metrics) !Probe {
        return .{ .ctx = try Context.create(gpa, .{}), .t = .init(gpa, frame_metrics) };
    }

    fn deinit(probe: *Probe) void {
        probe.t.deinit();
        probe.ctx.destroy(gpa);
    }

    fn settle(probe: *Probe) !void {
        const screen: Screen = .{
            .selected = &probe.selected,
            .changes = &probe.changes,
            .group = probe.group,
        };
        _ = try probe.t.settle(probe.ctx, screen);
    }

    fn key(probe: *Probe, code: @import("ymui").event.KeyCode) !void {
        try probe.t.press_key(code, .{});
        try probe.settle();
    }

    fn id_of(probe: *Probe, tag: []const u8) !Id {
        return probe.ctx.find_tag(tag) orelse error.TagNotFound;
    }

    fn recorded_has(probe: *Probe, part: []const u8) bool {
        return std.mem.indexOf(u8, probe.t.recorded(), part) != null;
    }
};

test "ymui radio: a click selects an item; a disabled item takes no click" {
    var probe: Probe = try .init(.cells(20, 6));
    defer probe.deinit();
    try probe.settle();
    try probe.t.click_tag(probe.ctx, "radio.2");
    try probe.settle();
    try expectEqual(2, probe.selected);
    try probe.t.click_tag(probe.ctx, "radio.1");
    try probe.settle();
    try expectEqual(2, probe.selected);
    try expectEqual(1, probe.changes);
    // The press gave the group the focus, with no ring.
    try expectEqual(try probe.id_of("radio"), probe.ctx.focus);
    try expect(!probe.recorded_has("underline"));
}

test "ymui radio: the arrows move and select, skip disabled items and wrap" {
    var probe: Probe = try .init(.cells(20, 6));
    defer probe.deinit();
    try probe.settle();
    try probe.key(.tab);
    try expectEqual(try probe.id_of("radio"), probe.ctx.focus);
    try probe.key(.down);
    try expectEqual(2, probe.selected);
    try probe.key(.right);
    try expectEqual(3, probe.selected);
    try probe.key(.down);
    try expectEqual(0, probe.selected);
    try probe.key(.up);
    try expectEqual(3, probe.selected);
    try probe.key(.left);
    try expectEqual(2, probe.selected);
    try probe.key(.up);
    try expectEqual(0, probe.selected);
    try expectEqual(6, probe.changes);
}

test "ymui radio: one tab stop for the group, and the ring after Tab only" {
    var probe: Probe = try .init(.cells(20, 6));
    defer probe.deinit();
    try probe.settle();
    try expect(!probe.recorded_has("underline"));
    try probe.key(.tab);
    try expect(probe.recorded_has("\"A\" underline"));
    // The second Tab leaves the only stop and comes back to it: no stop per item.
    try probe.key(.tab);
    try expectEqual(try probe.id_of("radio"), probe.ctx.focus);
    try expectEqual(0, probe.selected);
}

// no reference test: `git grep -il radio a0301b53d -- 'src/*_test.odin'` finds none.
test "ymui radio: a disabled group takes no click, no key and no tab stop" {
    var probe: Probe = try .init(.cells(20, 6));
    defer probe.deinit();
    probe.group = probe.group.disabled(true);
    try probe.settle();
    try probe.t.click_tag(probe.ctx, "radio.2");
    try probe.settle();
    try probe.key(.tab);
    try probe.key(.down);
    try expectEqual(0, probe.selected);
    try expectEqual(Id.none, probe.ctx.focus);
}

test "ymui radio: a value out of range shows no item on; Space or an arrow selects one" {
    var probe: Probe = try .init(.cells(20, 6));
    defer probe.deinit();
    probe.selected = 9;
    try probe.settle();
    try expect(!probe.recorded_has("(•)"));
    try probe.key(.tab);
    try probe.t.type_char(' ');
    try probe.settle();
    try expectEqual(0, probe.selected);
    probe.selected = 9;
    try probe.key(.up);
    try expectEqual(3, probe.selected);
    try expectEqual(null, radio_file.step_to(0, 2, .next, &.{ true, true }));
    try expectEqual(1, radio_file.step_to(0, 2, .next, null));
}

test "ymui radio: the geometry in cells" {
    var probe: Probe = try .init(.cells(20, 6));
    defer probe.deinit();
    try probe.settle();
    try expect(probe.recorded_has("text 0,0 3x1 role=ui color=accent \"(•)\""));
    try expect(probe.recorded_has("text 4,0 1x1 role=ui color=text \"A\""));
    try expect(probe.recorded_has("text 0,1 3x1 role=ui color=faint \"( )\""));
    try expect(probe.recorded_has("color=faint \"B\""));
    const group = probe.ctx.box_of(try probe.id_of("radio")).?;
    try expectEqual(4, group.height);
}

// no reference test: `git grep -il radio a0301b53d -- 'src/*_test.odin'` finds none.
test "ymui radio: the geometry in pixels, vertical and horizontal" {
    var probe: Probe = try .init(pixels);
    defer probe.deinit();
    try probe.settle();
    try expect(probe.recorded_has("rectangle 0,0 16x16 color=surface radius=pill"));
    try expect(probe.recorded_has("rectangle 4,4 8x8 color=accent radius=pill"));
    const first = probe.ctx.box_of(try probe.id_of("radio.0")).?;
    const second = probe.ctx.box_of(try probe.id_of("radio.1")).?;
    // A 16 px row and a 2 px gap.
    try expectEqual(first.y + 18, second.y);
    try expectEqual(first.x, second.x);
    probe.group = probe.group.orientation(.horizontal);
    try probe.settle();
    const left = probe.ctx.box_of(try probe.id_of("radio.0")).?;
    const right = probe.ctx.box_of(try probe.id_of("radio.1")).?;
    // 16 px, a 4 px gap, "A" (8 px), then the 8 px group gap.
    try expectEqual(left.x + 16 + 4 + 8 + 8, right.x);
    try expectEqual(left.y, right.y);
}
