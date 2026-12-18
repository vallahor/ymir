//! The checkbox through whole frames: the pointer, the keys, disabled, the ring after Tab only,
//! the mixed and invalid looks, and its geometry in cells and pixels.

const std = @import("std");
const metrics = @import("ymui").metrics;
const context = @import("ymui").context;
const component = @import("ymui").component;
const Checkbox = @import("checkbox.zig");
const Id = @import("ymui").id.Id;
const Testing = @import("ymui").testing.Testing;
const elements = @import("ymui").elements;

const Context = context.Context;
const Error = context.Error;
const Metrics = metrics.Metrics;
const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const pixels: Metrics = .pixels(.{ .width = 320, .height = 200 }, 1);

const Options = struct {
    tag: []const u8 = "check",
    disabled: bool = false,
    mixed: bool = false,
    invalid: bool = false,
};

const Screen = struct {
    checked: *bool,
    toggles: *u32,
    options: Options = .{},

    pub fn run(screen: Screen, ctx: *Context) Error!void {
        _ = try component.column_begin(ctx, @src(), .{ .tag = "column" });
        const o = screen.options;
        const toggled = try Checkbox.new(.none).label("Label").checked(screen.checked)
            .tag(o.tag).disabled(o.disabled).mixed(o.mixed).invalid(o.invalid)
            .show(ctx, @src());
        if (toggled) screen.toggles.* += 1;
        component.column_end(ctx);
    }
};

const Probe = struct {
    ctx: *Context,
    t: Testing,
    checked: bool = false,
    toggles: u32 = 0,

    fn init(frame_metrics: Metrics) !Probe {
        return .{ .ctx = try Context.create(gpa, .{}), .t = .init(gpa, frame_metrics) };
    }

    fn deinit(probe: *Probe) void {
        probe.t.deinit();
        probe.ctx.destroy(gpa);
    }

    fn settle(probe: *Probe, options: Options) !void {
        const screen: Screen = .{
            .checked = &probe.checked,
            .toggles = &probe.toggles,
            .options = options,
        };
        _ = try probe.t.settle(probe.ctx, screen);
    }

    fn id_of(probe: *Probe, tag: []const u8) !Id {
        return probe.ctx.find_tag(tag) orelse error.TagNotFound;
    }

    fn recorded_has(probe: *Probe, part: []const u8) bool {
        return std.mem.indexOf(u8, probe.t.recorded(), part) != null;
    }
};

test "ymui checkbox: a click on the box or the label toggles it" {
    var probe: Probe = try .init(.cells(30, 5));
    defer probe.deinit();
    try probe.settle(.{ .tag = "check" });
    const box = probe.ctx.box_of(try probe.id_of("check")).?;
    try probe.t.click(.{ .x = box.x, .y = box.y });
    try probe.settle(.{ .tag = "check" });
    try expect(probe.checked);
    try probe.t.click(.{ .x = box.x + box.width - 1, .y = box.y });
    try probe.settle(.{ .tag = "check" });
    try expect(!probe.checked);
    try expectEqual(2, probe.toggles);
}

test "ymui checkbox: Space and Enter toggle after Tab, and the ring shows after Tab only" {
    var probe: Probe = try .init(.cells(30, 5));
    defer probe.deinit();
    try probe.settle(.{ .tag = "check" });
    try probe.t.click_tag(probe.ctx, "check");
    try probe.settle(.{ .tag = "check" });
    try expectEqual(try probe.id_of("check"), probe.ctx.focus);
    try expect(!probe.recorded_has("underline"));
    try probe.t.press_key(.escape, .{});
    try probe.settle(.{ .tag = "check" });
    try probe.t.press_key(.tab, .{});
    try probe.settle(.{ .tag = "check" });
    try expectEqual(try probe.id_of("check"), probe.ctx.focus);
    try expect(probe.recorded_has("underline"));
    try probe.t.type_char(' ');
    try probe.settle(.{ .tag = "check" });
    try expect(!probe.checked);
    try probe.t.press_key(.enter, .{});
    try probe.settle(.{ .tag = "check" });
    try expect(probe.checked);
    try expectEqual(3, probe.toggles);
}

// no reference test: `git grep -il checkbox a0301b53d -- 'src/*_test.odin'` finds none.
test "ymui checkbox: a disabled box takes no click and no tab stop" {
    var probe: Probe = try .init(.cells(30, 5));
    defer probe.deinit();
    const options: Options = .{ .tag = "check", .disabled = true };
    try probe.settle(options);
    try probe.t.click_tag(probe.ctx, "check");
    try probe.settle(options);
    try probe.t.press_key(.tab, .{});
    try probe.t.type_char(' ');
    try probe.settle(options);
    try expect(!probe.checked);
    try expectEqual(0, probe.toggles);
    try expectEqual(Id.none, probe.ctx.focus);
    try expect(probe.recorded_has("color=faint \"Label\""));
}

test "ymui checkbox: the cells show on, off and mixed; a toggle from mixed checks it" {
    var probe: Probe = try .init(.cells(30, 5));
    defer probe.deinit();
    try probe.settle(.{ .tag = "check" });
    try expect(probe.recorded_has("\"[ ]\""));
    probe.checked = true;
    try probe.settle(.{ .tag = "check" });
    try expect(probe.recorded_has("\"[x]\""));
    probe.checked = false;
    try probe.settle(.{ .tag = "check", .mixed = true });
    try expect(probe.recorded_has("\"[-]\""));
    try probe.t.click_tag(probe.ctx, "check");
    try probe.settle(.{ .tag = "check", .mixed = true });
    try expect(probe.checked);
    try expectEqual(1, probe.toggles);
}

test "ymui checkbox: an invalid box shows the danger color" {
    var probe: Probe = try .init(.cells(30, 5));
    defer probe.deinit();
    try probe.settle(.{ .tag = "check", .invalid = true });
    try expect(probe.recorded_has("color=danger \"[ ]\""));
    var pixel_probe: Probe = try .init(pixels);
    defer pixel_probe.deinit();
    try pixel_probe.settle(.{ .tag = "check", .invalid = true });
    try expect(pixel_probe.recorded_has("color=danger kind=thin"));
}

test "ymui checkbox: the geometry in cells" {
    var probe: Probe = try .init(.cells(30, 5));
    defer probe.deinit();
    try probe.settle(.{ .tag = "check" });
    const box = probe.ctx.box_of(try probe.id_of("check")).?;
    // "[ ]", a gap of one cell, "Label".
    try expectEqual(3 + 1 + 5, box.width);
    try expectEqual(1, box.height);
    try expect(probe.recorded_has("text 0,0 3x1 role=ui color=strong \"[ ]\""));
    try expect(probe.recorded_has("text 4,0 5x1 role=ui color=text \"Label\""));
}

test "ymui checkbox: the geometry in pixels" {
    var probe: Probe = try .init(pixels);
    defer probe.deinit();
    probe.checked = true;
    try probe.settle(.{ .tag = "check" });
    const box = probe.ctx.box_of(try probe.id_of("check")).?;
    // A 16 px box, a 4 px gap and 5 letters of 8 px.
    try expectEqual(16 + 4 + 40, box.width);
    try expectEqual(16, box.height);
    try expect(probe.recorded_has("rectangle 0,0 16x16 color=accent radius=checkbox"));
    try expect(probe.recorded_has("icon=check"));
}

// no reference test: git grep a0301b53d -- src/ui/ has no gpui-kit Checkbox element builder.
test "ymui checkbox: the element form toggles, runs on_change and draws the same box" {
    const View = struct {
        checked: bool = false,
        changes: u32 = 0,
        pub const Cx = elements.Cx(@This());

        pub fn render(v: *@This(), _: *elements.Window, cx: *Cx) elements.Element {
            return elements.div().flex_col().child(
                Checkbox.new(.none).label("Label").checked(&v.checked).element()
                    .tag("check")
                    .on_change(cx.listener(@This().on_change)),
            );
        }

        fn on_change(v: *@This(), cx: *Cx) void {
            if (cx.event() == .changed) v.changes += 1;
            cx.notify();
        }
    };
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, pixels);
    defer t.deinit();
    var view: View = .{};
    const root: elements.Root(View) = .{ .view = &view };
    _ = try t.settle(ctx, root);
    try t.click_tag(ctx, "check");
    _ = try t.settle(ctx, root);
    try expect(view.checked);
    try expectEqual(1, view.changes);
    try expect(std.mem.indexOf(u8, t.recorded(), "color=accent radius=checkbox") != null);
}
