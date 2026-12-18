//! A carousel, a tile grid, and a short questionnaire at the gallery body origin.

const context = @import("ymui").context;
const element = @import("ymui").element;
const carousel = @import("../containers/carousel.zig");
const grid = @import("../containers/grid_layout.zig");
const questionnaire = @import("../containers/questionnaire.zig");
const Wave7Arrangement = @This();
const Context = context.Context;
const Error = context.Error;

slide: u32 = 0,
tiles: [2]grid.Tile = .{ .{ .column = 0 }, .{ .column = 2 } },
questions: questionnaire.State = .{},
answers: [QUESTIONS.len]questionnaire.Answer = @splat(.{}),

const SLIDES = [_][]const u8{ "Plan", "Build", "Review", "Release", "Publish" };
const TILE_NAMES = [_][]const u8{ "Notes", "Tasks" };
const QUESTIONS = [_]questionnaire.Question{
    .{ .prompt = "Which view do you prefer?", .input = .{ .choice = &.{ "List", "Tiles" } } },
    .{
        .prompt = "What would you change?",
        .input = .text,
        .allow_skip = true,
        .validate = validate_feedback,
    },
};

pub fn draw(page: *Wave7Arrangement, ctx: *Context) Error!void {
    const width: element.Sizing = .{ .fixed = ctx.metrics.line *
        @as(f32, if (ctx.metrics.unit == .cell) 32 else 18) };
    _ = try element.box_begin(ctx, @src(), .{ .direction = .column, .gap = .sm });
    defer ctx.close();
    _ = try element.label(ctx, @src(), "Carousel: swipe to turn a page", .{ .role = .h3 });
    try draw_slides(page, ctx, width);
    _ = try element.label(ctx, @src(), "Tile grid: drop over a tile to reflow", .{ .role = .h3 });
    try draw_grid(page, ctx);
    _ = try questionnaire.questionnaire(ctx, @src(), &page.questions, &QUESTIONS, &page.answers, .{
        .title = "Layout feedback",
        .width = width,
    });
}

fn draw_slides(page: *Wave7Arrangement, ctx: *Context, width: element.Sizing) Error!void {
    const view = try carousel.carousel_begin(ctx, @src(), &page.slide, SLIDES.len, .{
        .per_view = 2,
        .loop = true,
        .swipe = true,
        .transition_ms = 180,
        .width = width,
    });
    defer carousel.carousel_end(ctx);
    const cells = ctx.metrics.unit == .cell;
    for (view.start..view.end) |index| {
        _ = try element.box_begin(ctx, @src(), .{
            .key = .{ .number = index },
            .width = .grow,
            .height = .{ .fixed = ctx.metrics.line * @as(f32, if (cells) 3 else 3.5) },
            .padding = if (cells) .sm else .section_pad,
            .fill = .raised,
            .radius = .card,
            .align_x = .center,
            .align_y = .center,
        });
        defer ctx.close();
        _ = try element.label(ctx, @src(), SLIDES[index], .{ .role = .bold, .wrap = .none });
    }
}

fn validate_feedback(answer: questionnaire.AnswerValue) ?[]const u8 {
    return switch (answer) {
        .text => |bytes| if (bytes.len >= 8) null else "Use at least eight bytes or Skip.",
        .choice => unreachable,
    };
}

fn draw_grid(page: *Wave7Arrangement, ctx: *Context) Error!void {
    const cells = ctx.metrics.unit == .cell;
    const board = try grid.grid_begin(ctx, @src(), .{
        .collision = .reflow,
        .column_units = if (cells) 10 else 6,
        .row_units = if (cells) 5 else 4,
    });
    defer grid.grid_end(ctx);
    for (TILE_NAMES, 0..) |name, index| {
        _ = try grid.tile_begin(board, ctx, @src(), &page.tiles, @intCast(index), .{
            .accessible_label = name,
            .padding = if (cells) .sm else .lg,
        });
        defer grid.tile_end(ctx);
        _ = try element.label(ctx, @src(), name, .{ .wrap = .none });
    }
}
