const std = @import("std");
const Diff = @import("diff.zig");
const context = @import("context.zig");
const Testing = @import("testing.zig").Testing;
const renderer = @import("renderer.zig");
const equal = std.testing.expectEqual;
const expect = std.testing.expect;
const strings = std.testing.expectEqualStrings;
const gpa = std.testing.allocator;

const PATCH = "diff --git a/example b/example\r\nindex 123..456 100644\r\n" ++
    "--- a/example\told stamp\r\n+++ b/example\r\n@@ -8,2 +9,2 @@ title\r\n" ++
    " before\r\n-old\r\n+new\r\n\\ No newline at end of file\r\n@@ -11,0 +13 @@\r\n+last";

test "ymui diff: parse file headers, line kinds, numbers and hunk boundaries" {
    var lines: [4]Diff.Line = undefined;
    var hunks: [2]Diff.Hunk = undefined;
    const model = try Diff.parse(PATCH, &lines, &hunks);
    try strings("a/example", model.old_path);
    try strings("b/example", model.new_path);
    try equal(4, model.lines.len);
    try equal(2, model.hunks.len);
    try equal(Diff.Hunk{ .first = 0, .end = 3 }, model.hunks[0]);
    try equal(Diff.Hunk{ .first = 3, .end = 4 }, model.hunks[1]);
    try equal(.context, lines[0].kind);
    try equal(@as(?u32, 8), lines[0].old);
    try equal(@as(?u32, 9), lines[0].new);
    try equal(.removed, lines[1].kind);
    try equal(@as(?u32, 9), lines[1].old);
    try equal(null, lines[1].new);
    try equal(.added, lines[2].kind);
    try equal(null, lines[2].old);
    try equal(@as(?u32, 10), lines[2].new);
    try strings("new", lines[2].text);
    try equal(@as(?u32, 13), lines[3].new);
    try strings("last", lines[3].text);
}

test "ymui diff: reject malformed ranges, bodies and insufficient output" {
    var lines: [4]Diff.Line = undefined;
    var hunks: [2]Diff.Hunk = undefined;
    const invalid = [_][]const u8{
        "@@ -1 +1 @@\n+a\n",
        "@@ -1 +1 @@\n-w\n-w\n",
        "@@ -0 +1 @@\n w\n",
        "@@ -4294967295,2 +1 @@\n w\n",
        "@@ -1,1_0 +1 @@\n w\n",
        "@@ -1 +1 @@\n+w\n-w\n+w\n",
        "--- old\n@@ -1 +1 @@\n w\n",
    };
    for (invalid) |patch| {
        try std.testing.expectError(error.InvalidPatch, Diff.parse(patch, &lines, &hunks));
    }
    try std.testing.expectError(error.TooManyLines, Diff.parse(PATCH, lines[0..3], &hunks));
    try std.testing.expectError(error.TooManyHunks, Diff.parse(PATCH, &lines, hunks[0..1]));
    try std.testing.expectError(error.MultipleFiles, Diff.parse(
        PATCH ++ "\ndiff --git a/next b/next\n",
        &lines,
        &hunks,
    ));
    const oversized: [Diff.LINE_BYTES_MAX + 1]u8 = @splat('x');
    try std.testing.expectError(error.LineTooLong, Diff.parse(&oversized, &lines, &hunks));
}

const Screen = struct {
    model: Diff.Model,
    selection: ?Diff.Selection = null,
    result: Diff.Result = undefined,
    disabled: bool = false,

    pub fn run(screen: *Screen, ctx: *context.Context) context.Error!void {
        screen.result = try Diff.diff(ctx, @src(), &screen.model, &screen.selection, .{
            .tag = "patch",
            .visible_rows = 3,
            .disabled = screen.disabled,
        });
    }
};

const metrics = @import("metrics.zig");

test "ymui diff: record file paths, gutter markers and rows in cells and pixels" {
    var lines: [4]Diff.Line = undefined;
    var hunks: [2]Diff.Hunk = undefined;
    const model = try Diff.parse(PATCH, &lines, &hunks);
    for ([_]metrics.Metrics{ .cells(60, 12), .pixels(.{ .width = 600, .height = 250 }, 1) }) |m| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var testing: Testing = .init(gpa, m);
        defer testing.deinit();
        var screen: Screen = .{ .model = model };
        _ = try testing.settle(ctx, &screen);
        const first = ctx.box_of(ctx.find_tag("patch.0").?).?;
        const third = ctx.box_of(ctx.find_tag("patch.2").?).?;
        try equal(2 * m.control_height(.compact), third.y - first.y);
        try equal(3 * first.height, ctx.box_of(ctx.find_tag("patch.body").?).?.height);
        for ([_][]const u8{ "a/example", "b/example", "\"8\"", "\"-\"", "\"+\"", "\"new\"" }) |s| {
            try expect(std.mem.find(u8, testing.recorded(), s) != null);
        }
        try expect(ctx.find_tag("patch.3") == null);
    }
}

test "ymui diff: virtual wheel, pointer selection, keyboard extension and copy" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var testing: Testing = .init(gpa, .cells(60, 12));
    defer testing.deinit();
    var lines: [1000]Diff.Line = @splat(.{ .kind = .context, .text = "source" });
    var screen: Screen = .{ .model = .{
        .lines = &lines,
        .hunks = &.{.{ .first = 0, .end = lines.len }},
    } };
    _ = try testing.settle(ctx, &screen);
    try equal(0, screen.result.first);
    try equal(3, screen.result.end);
    const at = ctx.box_of(ctx.find_tag("patch.body").?).?.center();
    try testing.push(.{ .wheel = .{ .position = at, .delta = .{ .x = 0, .y = 1024 } } });
    _ = try testing.settle(ctx, &screen);
    try equal(997, screen.result.first);
    try equal(1000, screen.result.end);
    try expect(ctx.find_tag("patch.0") == null);
    try testing.press_key(.tab, .{});
    _ = try testing.settle(ctx, &screen);
    try testing.press_key(.end, .{});
    _ = try testing.settle(ctx, &screen);
    try equal(999, screen.selection.?.active);
    try testing.click_tag(ctx, "patch.998");
    _ = try testing.settle(ctx, &screen);
    try equal(998, screen.selection.?.anchor);
    try testing.press_key(.up, .{ .shift = true });
    _ = try testing.settle(ctx, &screen);
    try equal(998, screen.selection.?.anchor);
    try equal(997, screen.selection.?.active);
    try testing.push(.{ .key = .{
        .code = .codepoint,
        .codepoint = 'c',
        .mods = .{ .ctrl = true },
    } });
    const frame = try renderer.run_frame(ctx, &testing, &screen);
    try expect(screen.result.copied);
    try strings("source\nsource", frame.bytes(frame.extras.clipboard.?));
    try testing.click_tag(ctx, "patch.copy");
    const clicked = try renderer.run_frame(ctx, &testing, &screen);
    try strings("source\nsource", clicked.bytes(clicked.extras.clipboard.?));
    screen.disabled = true;
    _ = try testing.settle(ctx, &screen);
    try testing.click_tag(ctx, "patch.0");
    try testing.press_key(.home, .{});
    _ = try testing.settle(ctx, &screen);
    try equal(997, screen.selection.?.active);
}
