const std = @import("std");
const palette = @import("command_palette.zig");
const context = @import("ymui").context;
const Button = @import("../controls/kit_button.zig");
const event = @import("ymui").event;
const metrics = @import("ymui").metrics;
const Testing = @import("ymui").testing.Testing;
const equal = std.testing.expectEqual;
const expect = std.testing.expect;
const gpa = std.testing.allocator;

test "ymui command_palette: exact, prefix, word start, subsequence; ties keep input order" {
    const commands: []const palette.Command = &.{
        .{ .label = "n-e-t" },
        .{ .label = "Open net" },
        .{ .label = "Network" },
        .{ .label = "NET" },
        .{ .label = "Net log" },
        .{ .label = "Other" },
        .{ .label = "Net", .parent = 3 },
        .{ .label = "Anet" },
        .{ .label = "New:net" },
    };
    var buffer: [palette.COMMANDS_MAX]u32 = undefined;
    const root = palette.rank(commands, null, "net", &buffer);
    try std.testing.expectEqualSlices(u32, &.{ 3, 2, 4, 1, 8, 0, 7 }, root);
    try std.testing.expectEqualSlices(u32, &.{6}, palette.rank(commands, 3, "net", &buffer));
    const all = palette.rank(commands, null, "", &buffer);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2, 3, 4, 5, 7, 8 }, all);
    try equal(palette.Match.subsequence, palette.match("aé-x-t", "éT").?);
    try equal(null, palette.match("act", "ca"));
}

const COMMANDS: []const palette.Command = &.{
    .{ .label = "Save", .tag = "save", .group = 0, .shortcut = "Ctrl+S" },
    .{ .label = "Skip", .tag = "disabled", .group = 0, .disabled = true },
    .{ .label = "Settings", .tag = "settings", .group = 1, .kind = .level },
    .{ .label = "Font", .tag = "font", .parent = 2 },
    .{ .label = "Theme", .tag = "theme", .parent = 2 },
};

const Screen = struct {
    state: palette.State = .{},
    open: bool = false,
    picked: ?u32 = null,
    opened_level: ?u32 = null,
    backed: bool = false,

    pub fn run(screen: *Screen, ctx: *context.Context) context.Error!void {
        if (try Button.draw(ctx, @src(), "Open", .{ .tag = "open" })) screen.open = true;
        const state = &screen.state;
        const result = try palette.command_palette(ctx, @src(), &screen.open, state, COMMANDS, .{
            .tag = "palette",
            .search_tag = "query",
            .back_tag = "back",
            .rows = 5,
            .width = if (ctx.metrics.unit == .pixel) 260 else 26,
            .groups = &.{ "Files", "Preferences" },
            .open_on_shortcut = true,
        });
        if (result.picked != null) screen.picked = result.picked;
        if (result.opened_level != null) screen.opened_level = result.opened_level;
        screen.backed = screen.backed or result.backed;
    }
};

const Probe = struct {
    ctx: *context.Context,
    runner: Testing,
    screen: Screen = .{},

    fn init(frame: metrics.Metrics) !Probe {
        return .{ .ctx = try .create(gpa, .{}), .runner = .init(gpa, frame) };
    }

    fn deinit(probe: *Probe) void {
        probe.runner.deinit();
        probe.ctx.destroy(gpa);
    }

    fn settle(probe: *Probe) !void {
        _ = try probe.runner.settle(probe.ctx, &probe.screen);
    }

    fn key(probe: *Probe, code: event.KeyCode) !void {
        try probe.runner.press_key(code, .{});
        try probe.settle();
    }

    fn click(probe: *Probe, tag: []const u8) !void {
        try probe.runner.click_tag(probe.ctx, tag);
        try probe.settle();
    }

    fn box(probe: *const Probe, tag: []const u8) metrics.Rect {
        return probe.ctx.box_of(probe.ctx.find_tag(tag).?).?;
    }
};

test "ymui command_palette: cells record groups and kbd; Escape returns focus" {
    var probe: Probe = try .init(.cells(50, 24));
    defer probe.deinit();
    try probe.settle();
    try probe.key(.tab);
    const opener = probe.ctx.find_tag("open").?;
    try equal(opener, probe.ctx.focus);
    try probe.runner.push(.{ .key = .{
        .code = .codepoint,
        .codepoint = 'k',
        .mods = .{ .super = true },
    } });
    try probe.settle();
    try expect(probe.screen.open);
    try equal(26, probe.box("palette").width);
    try equal(12, probe.box("palette").x);
    try equal(probe.ctx.find_tag("query").?, probe.ctx.focus);
    try expect(probe.box("save").y > probe.box("query").y);
    for ([_][]const u8{ "Files", "Preferences", "Ctrl+S" }) |text| {
        try expect(std.mem.find(u8, probe.runner.recorded(), text) != null);
    }
    try probe.click("disabled");
    try equal(null, probe.screen.picked);
    try probe.key(.escape);
    try expect(!probe.screen.open);
    try equal(opener, probe.ctx.focus);
}

test "ymui command_palette: pixels record search, nested back restores query, Enter picks" {
    var probe: Probe = try .init(.pixels(.{ .width = 400, .height = 360 }, 1));
    defer probe.deinit();
    try probe.settle();
    try probe.click("open");
    try equal(260, probe.box("palette").width);
    try equal(70, probe.box("palette").x);
    try expect(std.mem.find(u8, probe.runner.recorded(), "Commands") != null);
    try equal(probe.ctx.find_tag("query").?, probe.ctx.focus);
    try probe.key(.down);
    try equal(2, probe.screen.state.selected.?);
    try probe.key(.up);
    try equal(0, probe.screen.state.selected.?);
    try probe.runner.write_text("sett");
    try probe.settle();
    try expect(std.mem.find(u8, probe.runner.recorded(), "sett") != null);
    try equal(2, probe.screen.state.selected.?);
    try probe.key(.enter);
    try equal(2, probe.screen.opened_level.?);
    try equal(0, probe.screen.state.query().len);
    try equal(28, probe.box("font").height);
    try probe.key(.escape);
    try expect(probe.screen.backed);
    try std.testing.expectEqualStrings("sett", probe.screen.state.query());
    try probe.key(.enter);
    try expect(probe.screen.state.parent != null);
    try probe.click("back");
    try equal(null, probe.screen.state.parent);
    try probe.key(.enter);
    try probe.runner.write_text("zzz");
    try probe.settle();
    try probe.key(.enter);
    try equal(null, probe.screen.picked);
    try expect(probe.screen.open);
    try expect(std.mem.find(u8, probe.runner.recorded(), "No matching commands") != null);
    try probe.key(.backspace);
    try probe.key(.backspace);
    try probe.key(.backspace);
    try probe.key(.down);
    try probe.key(.enter);
    try equal(4, probe.screen.picked.?);
    try expect(!probe.screen.open);
}
