//! A short, caller-controlled sequence of single-choice and free-text questions.

const std = @import("std");
const context = @import("context.zig");
const element = @import("element.zig");
const radio = @import("radio.zig");
const text_input = @import("text_input.zig");
const Key = @import("id.zig").Key;
const Context = context.Context;
const Error = context.Error;
const SourceLocation = std.lang.SourceLocation;

pub const QUESTIONS_MAX = 16;
pub const CHOICES_MAX = 8;
pub const ANSWER_BYTES_MAX = 128;
pub const NO_CHOICE = std.math.maxInt(u32);

pub const AnswerValue = union(enum) { choice: ?u32, text: []const u8 };

/// Return a display message to block Next or Finish, or null to accept the draft.
/// The widget calls this after processing input. Do not retain the supplied text slice.
pub const Validate = *const fn (AnswerValue) ?[]const u8;

pub const Question = struct {
    prompt: []const u8,
    input: union(enum) { choice: []const []const u8, text },
    required: bool = true,
    allow_skip: bool = false,
    validate: ?Validate = null,
};

pub const Answer = struct {
    choice: u32 = NO_CHOICE,
    bytes: [ANSWER_BYTES_MAX]u8 = undefined,
    len: u32 = 0,
    skipped: bool = false,

    pub fn text(answer: *const Answer) []const u8 {
        return answer.bytes[0..answer.len];
    }
};

pub const State = struct {
    current: u32 = 0,
    complete: bool = false,
};

pub const Options = struct {
    key: Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    width: element.Sizing = .grow,
    title: []const u8 = "Questionnaire",
    answer_tag: []const u8 = "",
    back_tag: []const u8 = "",
    next_tag: []const u8 = "",
    skip_tag: []const u8 = "",
};

pub const Result = struct { changed: bool = false, submitted: bool = false };

/// Draw as a card. For modal use, call inside a dialog. The answer slice has one entry per
/// question. Text Enter requests Next; required questions block Next until answered. Questions
/// marked `allow_skip` may advance without an answer. A skipped entry retains its draft.
pub fn questionnaire(
    ctx: *Context,
    src: SourceLocation,
    state: *State,
    questions: []const Question,
    answers: []Answer,
    options: Options,
) Error!Result {
    std.debug.assert(questions.len <= QUESTIONS_MAX);
    std.debug.assert(answers.len == questions.len);
    if (questions.len > 0) std.debug.assert(state.current < questions.len);
    _ = try element.box_begin(ctx, src, .{
        .key = options.key,
        .tag = options.tag,
        .semantic = .group,
        .accessible_label = options.title,
        .direction = .column,
        .width = options.width,
        .padding = .sm,
        .gap = .xs,
        .fill = .surface,
        .radius = .card,
    });
    defer ctx.close();
    _ = try element.label(ctx, @src(), options.title, .{ .role = .h3 });
    if (questions.len == 0) return .{};
    if (state.complete) {
        _ = try element.label(ctx, @src(), "Complete", .{ .color = .success });
        return .{};
    }
    const question = questions[state.current];
    const answer = &answers[state.current];
    var progress: [24]u8 = undefined; // Two question numbers up to QUESTIONS_MAX.
    const label = std.mem.print(&progress, "Question {d} of {d}", .{
        state.current + 1, questions.len,
    }) catch unreachable;
    _ = try element.label(ctx, @src(), label, .{ .color = .muted });
    _ = try element.label(ctx, @src(), question.prompt, .{ .role = .bold });
    const key: Key = .{ .number = state.current };
    const input = try draw_answer(ctx, key, question, answer, options);
    const missing = question.required and !input.answered;
    const message = if (missing) null else validation_message(question, answer);
    if (missing) _ = try element.label(ctx, @src(), "Answer required", .{ .color = .muted });
    if (message) |failure| _ = try element.label(ctx, @src(), failure, .{ .color = .danger });
    const valid = !missing and message == null;
    const last = state.current + 1 == questions.len;
    const action = try draw_actions(ctx, state.current, last, valid, question.allow_skip, options);
    switch (action) {
        .back => state.current -= 1,
        .next, .skip => {
            answer.skipped = action == .skip;
            if (last) state.complete = true else state.current += 1;
        },
        .none => if (!input.enter or !valid) return .{ .changed = input.changed } else {
            answer.skipped = false;
            if (last) state.complete = true else state.current += 1;
        },
    }
    ctx.refresh(src);
    return .{ .changed = true, .submitted = state.complete };
}

fn validation_message(question: Question, answer: *const Answer) ?[]const u8 {
    const validate = question.validate orelse return null;
    return validate(switch (question.input) {
        .choice => |choices| .{
            .choice = if (answer.choice < choices.len) answer.choice else null,
        },
        .text => .{ .text = answer.text() },
    });
}

const AnswerInput = struct { answered: bool, changed: bool, enter: bool = false };

fn draw_answer(
    ctx: *Context,
    key: Key,
    question: Question,
    answer: *Answer,
    options: Options,
) Error!AnswerInput {
    switch (question.input) {
        .choice => |choices| {
            std.debug.assert(choices.len > 0);
            std.debug.assert(choices.len <= CHOICES_MAX);
            const changed = try radio.radio_group(ctx, @src(), &answer.choice, choices, .{
                .key = key,
                .tag = options.answer_tag,
                .accessible_label = question.prompt,
                .tab_index = options.tab_index,
                .disabled = options.disabled,
            });
            return .{ .answered = answer.choice < choices.len, .changed = changed };
        },
        .text => {
            std.debug.assert(answer.len <= ANSWER_BYTES_MAX);
            var buffer: text_input.TextBuffer = .{ .bytes = &answer.bytes, .len = answer.len };
            defer answer.len = buffer.len;
            const result = try text_input.text_input(ctx, @src(), &buffer, .{
                .key = key,
                .tag = options.answer_tag,
                .accessible_label = question.prompt,
                .enter = .submit,
                .tab_index = options.tab_index,
                .disabled = options.disabled,
            });
            return .{
                .answered = std.mem.trim(u8, buffer.text(), " \t\r\n").len > 0,
                .changed = result.changed,
                .enter = result.submitted,
            };
        },
    }
}

const Action = enum { none, back, next, skip };

fn draw_actions(
    ctx: *Context,
    index: u32,
    last: bool,
    valid: bool,
    allow_skip: bool,
    options: Options,
) Error!Action {
    _ = try element.box_begin(ctx, @src(), .{ .gap = .sm, .align_y = .center });
    defer ctx.close();
    const back = try element.button(ctx, @src(), "Back", .{
        .tag = options.back_tag,
        .disabled = options.disabled or index == 0,
        .tab_index = options.tab_index,
        .size = .default,
    });
    const skip = if (allow_skip) try element.button(ctx, @src(), "Skip", .{
        .tag = options.skip_tag,
        .disabled = options.disabled,
        .tab_index = options.tab_index,
        .size = .default,
    }) else false;
    const next = try element.button(ctx, @src(), if (last) "Finish" else "Next", .{
        .tag = options.next_tag,
        .style = .tinted,
        .disabled = options.disabled or !valid,
        .tab_index = options.tab_index,
        .size = .default,
    });
    if (back) return .back;
    if (skip) return .skip;
    return if (next) .next else .none;
}
