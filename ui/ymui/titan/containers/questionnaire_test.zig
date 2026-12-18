const std = @import("std");
const context = @import("ymui").context;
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
const survey = @import("questionnaire.zig");
const QUESTIONS: []const survey.Question = &.{
    .{ .prompt = "Layout?", .input = .{ .choice = &.{ "List", "Tiles" } } },
    .{ .prompt = "Why?", .input = .text },
    .{ .prompt = "More?", .input = .text, .allow_skip = true },
};

const Screen = struct {
    state: survey.State = .{},
    answers: [QUESTIONS.len]survey.Answer = @splat(.{}),
    submissions: u32 = 0,
    disabled: bool = false,
    validate: ?survey.Validate = null,

    pub fn run(screen: *Screen, ctx: *context.Context) context.Error!void {
        const width = ctx.metrics.line * @as(f32, if (ctx.metrics.unit == .cell) 32 else 14);
        const options: survey.Options = .{
            .tag = "survey",
            .answer_tag = "answer",
            .next_tag = "next",
            .back_tag = "back",
            .skip_tag = "skip",
            .disabled = screen.disabled,
            .width = .{ .fixed = width },
        };
        var questions = QUESTIONS[0..QUESTIONS.len].*;
        questions[1].validate = screen.validate;
        const result = try survey.questionnaire(
            ctx,
            @src(),
            &screen.state,
            &questions,
            &screen.answers,
            options,
        );
        if (result.submitted) screen.submissions += 1;
    }
};

test "ymui wave7 questionnaire: required answers, Back, keyboard submit and skip" {
    for (FRAMES) |frame| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var driver: Testing = .init(gpa, frame);
        defer driver.deinit();
        var screen: Screen = .{};
        _ = try driver.settle(ctx, &screen);
        const pixel = frame.unit == .pixel;
        const box = ctx.box_of(ctx.find_tag("survey").?).?;
        const next = ctx.box_of(ctx.find_tag("next").?).?;
        try equal(if (pixel) @as(f32, 280) else 32, box.width);
        try equal(frame.control_height(.default), next.height);
        try expect(box.contains(next.center()));
        try expect(std.mem.find(u8, driver.recorded(), "radius=card tag=survey") != null);
        try expect(std.mem.find(u8, driver.recorded(), "Question 1 of 3") != null);
        try driver.click_tag(ctx, "next");
        _ = try driver.settle(ctx, &screen);
        try equal(0, screen.state.current);
        try expect(std.mem.find(u8, driver.recorded(), "Answer required") != null);
        try driver.press_key(.tab, .{});
        _ = try driver.settle(ctx, &screen);
        try equal(ctx.find_tag("answer").?, ctx.focus);
        try driver.press_key(.down, .{});
        _ = try driver.settle(ctx, &screen);
        try equal(0, screen.answers[0].choice);
        try driver.click_tag(ctx, "next");
        _ = try driver.settle(ctx, &screen);
        try equal(1, screen.state.current);
        try driver.click_tag(ctx, "answer");
        _ = try driver.settle(ctx, &screen);
        try driver.type_char(' ');
        try driver.press_key(.enter, .{});
        _ = try driver.settle(ctx, &screen);
        try equal(1, screen.state.current);
        try driver.write_text("Faster");
        _ = try driver.settle(ctx, &screen);
        try driver.click_tag(ctx, "back");
        _ = try driver.settle(ctx, &screen);
        try equal(0, screen.state.current);
        try equal(0, screen.answers[0].choice);
        try driver.click_tag(ctx, "next");
        _ = try driver.settle(ctx, &screen);
        try std.testing.expectEqualStrings(" Faster", screen.answers[1].text());
        try driver.click_tag(ctx, "answer");
        _ = try driver.settle(ctx, &screen);
        try driver.press_key(.enter, .{});
        _ = try driver.settle(ctx, &screen);
        try equal(2, screen.state.current);
        screen.disabled = true;
        _ = try driver.settle(ctx, &screen);
        try driver.click_tag(ctx, "skip");
        try driver.press_key(.tab, .{});
        _ = try driver.settle(ctx, &screen);
        try expect(!screen.state.complete);
        try equal(Id.none, ctx.focus);
        screen.disabled = false;
        _ = try driver.settle(ctx, &screen);
        try driver.click_tag(ctx, "skip");
        _ = try driver.settle(ctx, &screen);
        try expect(screen.state.complete);
        try expect(screen.answers[2].skipped);
        try equal(1, screen.submissions);
        try expect(std.mem.find(u8, driver.recorded(), "Complete") != null);
    }
}

test "ymui wave8 questionnaire: custom error blocks both Next and Enter until corrected" {
    for (FRAMES) |frame| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var driver: Testing = .init(gpa, frame);
        defer driver.deinit();
        var screen: Screen = .{ .state = .{ .current = 1 }, .validate = minimum_length };
        _ = try driver.settle(ctx, &screen);
        try expect(std.mem.find(u8, driver.recorded(), "Answer required") != null);
        try driver.click_tag(ctx, "answer");
        try driver.type_char('a');
        try driver.press_key(.enter, .{});
        _ = try driver.settle(ctx, &screen);
        try equal(1, screen.state.current);
        try expect(std.mem.find(u8, driver.recorded(), "Use three letters") != null);
        try driver.click_tag(ctx, "next");
        _ = try driver.settle(ctx, &screen);
        try equal(1, screen.state.current);
        try driver.click_tag(ctx, "answer");
        try driver.write_text("bc");
        try driver.press_key(.enter, .{});
        _ = try driver.settle(ctx, &screen);
        try equal(2, screen.state.current);
        try std.testing.expectEqualStrings("abc", screen.answers[1].text());
        try expect(std.mem.find(u8, driver.recorded(), "Use three letters") == null);
    }
}

fn minimum_length(answer: survey.AnswerValue) ?[]const u8 {
    return switch (answer) {
        .text => |text| if (text.len < 3) "Use three letters" else null,
        .choice => unreachable,
    };
}
