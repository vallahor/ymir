const std = @import("std");
const context = @import("ymui").context;
const element = @import("ymui").element;
const Metrics = @import("ymui").metrics.Metrics;
const Testing = @import("ymui").testing.Testing;
const Id = @import("ymui").id.Id;
const gpa = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;

const FRAMES: []const Metrics = &.{
    .cells(60, 25),
    .pixels(.{ .width = 640, .height = 480 }, 1),
};
const grid = @import("grid_layout.zig");
const Point = @import("ymui").metrics.Point;

const Screen = struct {
    tiles: [2]grid.Tile = .{ .{}, .{ .column = 2 } },
    disabled: bool = false,
    collision: grid.Collision = .block,
    padded: bool = false,

    pub fn run(screen: *Screen, ctx: *context.Context) context.Error!void {
        const board = try grid.grid_begin(ctx, @src(), .{
            .disabled = screen.disabled,
            .collision = screen.collision,
            .column_units = if (screen.padded) 10 else 6,
            .row_units = if (screen.padded) 5 else 3,
        });
        defer grid.grid_end(ctx);
        {
            _ = try grid.tile_begin(board, ctx, @src(), &screen.tiles, 0, .{
                .tag = "tile",
                .move_tag = "move",
                .resize_tag = "resize",
                .padding = if (screen.padded) .sm else .none,
            });
            defer grid.tile_end(ctx);
            _ = try element.label(ctx, @src(), "A", .{ .tag = "body" });
        }
        _ = try grid.tile_begin(board, ctx, @src(), &screen.tiles, 1, .{ .tag = "other" });
        defer grid.tile_end(ctx);
        _ = try element.label(ctx, @src(), "B", .{});
    }
};

test "ymui wave7 grid: track geometry, capture, collision and keyboard limits" {
    for (FRAMES) |frame| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var driver: Testing = .init(gpa, frame);
        defer driver.deinit();
        var screen: Screen = .{};
        const column = 6 * frame.line;
        const row = 3 * frame.line;
        _ = try driver.settle(ctx, &screen);
        const box = ctx.box_of(ctx.find_tag("tile").?).?;
        const other = ctx.box_of(ctx.find_tag("other").?).?;
        try equal(column - frame.gap(.sm), box.width);
        try equal(row - frame.gap(.sm), box.height);
        try equal(2 * column, other.x - box.x);
        try expect(std.mem.find(u8, driver.recorded(), "radius=card tag=tile") != null);
        try driver.press_key(.tab, .{});
        _ = try driver.settle(ctx, &screen);
        try equal(ctx.find_tag("move").?, ctx.focus);
        try driver.press_key(.right, .{});
        try driver.press_key(.right, .{});
        _ = try driver.settle(ctx, &screen);
        try equal(1, screen.tiles[0].column); // The second step collides with B.
        try equal(box.x + column, ctx.box_of(ctx.find_tag("tile").?).?.x);
        const start = try Testing.center_of(ctx, "move");
        const end: Point = .{ .x = start.x, .y = start.y + row };
        try driver.push(.{ .mouse = .{ .button = .left, .action = .press, .position = start } });
        _ = try driver.settle(ctx, &screen);
        try equal(ctx.find_tag("move").?, ctx.capture);
        try driver.push(.{ .motion = .{ .position = end } });
        _ = try driver.settle(ctx, &screen);
        try equal(1, screen.tiles[0].row);
        try driver.push(.{ .mouse = .{ .button = .left, .action = .release, .position = end } });
        _ = try driver.settle(ctx, &screen);
        try equal(Id.none, ctx.capture);
        try equal(box.y + row, ctx.box_of(ctx.find_tag("tile").?).?.y);
        try driver.press_key(.tab, .{});
        _ = try driver.settle(ctx, &screen);
        try equal(ctx.find_tag("resize").?, ctx.focus);
        try driver.press_key(.right, .{});
        try driver.press_key(.right, .{});
        try driver.press_key(.up, .{});
        _ = try driver.settle(ctx, &screen);
        try equal(2, screen.tiles[0].columns);
        try equal(1, screen.tiles[0].rows);
        try equal(2 * column - frame.gap(.sm), ctx.box_of(ctx.find_tag("tile").?).?.width);
        const corner = try Testing.center_of(ctx, "resize");
        try driver.push(.{ .mouse = .{ .button = .left, .action = .press, .position = corner } });
        try driver.push(.{ .mouse = .{ .button = .left, .action = .release, .position = .{
            .x = corner.x - column,
            .y = corner.y,
        } } });
        _ = try driver.settle(ctx, &screen);
        try equal(1, screen.tiles[0].columns);
        screen.disabled = true;
        _ = try driver.settle(ctx, &screen);
        try driver.press_key(.tab, .{});
        try driver.press_key(.right, .{});
        _ = try driver.settle(ctx, &screen);
        try equal(Id.none, ctx.focus);
        try equal(1, screen.tiles[0].column);
    }
}

test "ymui grid padding: body and handles leave room inside all tile edges" {
    for (FRAMES) |frame| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var driver: Testing = .init(gpa, frame);
        defer driver.deinit();
        var screen: Screen = .{ .padded = true };
        _ = try driver.settle(ctx, &screen);
        const tile = ctx.box_of(ctx.find_tag("tile").?).?;
        const body = ctx.box_of(ctx.find_tag("body").?).?;
        const move = ctx.box_of(ctx.find_tag("move").?).?;
        const resize = ctx.box_of(ctx.find_tag("resize").?).?;
        const inset = frame.gap(.sm);
        try equal(tile.x + inset, body.x);
        try equal(tile.y + inset, move.y);
        try equal(tile.x + tile.width - inset, resize.x + resize.width);
        try expect(body.y + body.height <= tile.y + tile.height - inset);
    }
}

test "ymui wave8 grid: a drop moves a peer, and resize reflows without shrinking it" {
    for (FRAMES) |frame| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var driver: Testing = .init(gpa, frame);
        defer driver.deinit();
        var screen: Screen = .{ .collision = .reflow, .tiles = .{ .{}, .{ .column = 1 } } };
        _ = try driver.settle(ctx, &screen);
        const start = try Testing.center_of(ctx, "move");
        const over: Point = .{ .x = start.x + 6 * frame.line, .y = start.y };
        try driver.push(.{ .mouse = .{ .button = .left, .action = .press, .position = start } });
        try driver.push(.{ .motion = .{ .position = over } });
        _ = try driver.settle(ctx, &screen);
        try equal(0, screen.tiles[0].column);
        try equal(1, screen.tiles[1].column);
        try driver.push(.{ .mouse = .{ .button = .left, .action = .release, .position = over } });
        _ = try driver.settle(ctx, &screen);
        try equal(1, screen.tiles[0].column);
        try equal(0, screen.tiles[1].column);

        screen.tiles = .{ .{}, .{ .column = 1, .columns = 2 } };
        _ = try driver.settle(ctx, &screen);
        try driver.press_key(.tab, .{});
        _ = try driver.settle(ctx, &screen);
        try equal(ctx.find_tag("resize").?, ctx.focus);
        try driver.press_key(.right, .{});
        _ = try driver.settle(ctx, &screen);
        try equal(2, screen.tiles[0].columns);
        try equal(2, screen.tiles[1].columns);
        try equal(1, screen.tiles[1].row);

        screen.tiles = .{ .{ .rows = 2 }, .{ .column = 1, .columns = 2, .rows = 2 } };
        _ = try driver.settle(ctx, &screen);
        const before = screen.tiles;
        try driver.press_key(.right, .{});
        _ = try driver.settle(ctx, &screen);
        try equal(before, screen.tiles);
    }
}
