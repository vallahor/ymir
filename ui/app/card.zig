//! The card of the open session's oldest open request: an approval of a tool call, a command
//! or a file change, or a dialog (select, confirm, input, editor). The card is a trap: while it
//! shows it takes every key. An approval: `y` once, `s` the session, `p` the project, `n` deny,
//! Escape cancel (deny when the request has no cancel). A select: `1` to `9`; a confirm: `y` and
//! `n`; Up, Down and Enter choose in both. An input or an editor: Enter sends the text typed in
//! the card. A dialog's Escape cancels it. The answer waits in the app's intent for
//! `request/respond`; the card hides until the request's `request.resolved` comes.

const std = @import("std");
const ymui = @import("ymui");
const ymir_client = @import("ymir_client");

const wire = ymir_client.wire;
const Context = ymui.Context;
const Error = ymui.context.Error;
const Timeline = ymir_client.timeline.Timeline;
const RowView = ymir_client.timeline.RowView;
const assert = std.debug.assert;
const ask_card = @import("ask_card.zig");
const AskCard = ask_card.AskCard;

/// A longer request id is not shown as a card.
pub const REQUEST_BYTES_MAX = 128;
/// The text of an input or an editor.
pub const INPUT_BYTES_MAX = 4096;
/// The choices one card shows; a select's other options do not show.
pub const CHOICES_MAX = 16;
/// The text lines of an editor's box.
const EDITOR_LINES = 4;
/// The width of the card in characters, at most; a narrow frame gives less.
const WIDTH_CHARS = 72;

pub const Answer = union(enum) {
    decision: wire.ApprovalDecision,
    /// The option at this index of a select.
    option: u32,
    confirm: bool,
    /// The text of the card's input.
    text,
    cancelled,
    /// The ask card's reply: one answer per question.
    ask,
};

pub const Choice = struct {
    label: []const u8,
    /// The key that chooses it; 0: none.
    key: u21,
    answer: Answer,
};

/// The order and the texts of an approval's decisions; cancel is Escape's.
const DECISIONS = [_]Choice{
    .{ .label = "Allow once", .key = 'y', .answer = .{ .decision = .once } },
    .{ .label = "Allow for this session", .key = 's', .answer = .{ .decision = .session } },
    .{ .label = "Allow for this project", .key = 'p', .answer = .{ .decision = .project } },
    .{ .label = "Deny", .key = 'n', .answer = .{ .decision = .deny } },
};

const SELECT_KEYS = "123456789";

test {
    _ = @import("card_arm_test.zig");
    _ = @import("ask_test.zig");
    _ = @import("ask_card_test.zig");
}

pub const Card = struct {
    request_bytes: [REQUEST_BYTES_MAX]u8 = undefined,
    request_len: u8 = 0,
    cursor: u32 = 0,
    armed: bool = false,
    /// The request was answered: the card hides until `request.resolved` closes it.
    answered: bool = false,
    input_bytes: [INPUT_BYTES_MAX]u8 = undefined,
    input_len: u32 = 0,
    /// The questions of an ask_user select: the card shows them in place of the options.
    ask: AskCard = .{},

    pub fn deinit(card: *Card) void {
        card.ask.deinit();
    }

    pub fn request(card: *const Card) []const u8 {
        return card.request_bytes[0..card.request_len];
    }

    pub fn input(card: *const Card) []const u8 {
        return card.input_bytes[0..card.input_len];
    }

    /// The row of the request the card shows, or null. A new request starts the card again.
    pub fn sync(
        card: *Card,
        gpa: std.mem.Allocator,
        ctx: *Context,
        timeline: *const Timeline,
        interrupted: bool,
    ) std.mem.Allocator.Error!?u32 {
        const index = open_request(timeline) orelse {
            card.request_len = 0;
            card.ask.deinit();
            return null;
        };
        const id = timeline.row(index).id;
        if (id.len > REQUEST_BYTES_MAX) return null;
        if (!std.mem.eql(u8, id, card.request())) {
            const approval = is_approval(request_kind(timeline.row(index)));
            card.armed = true;
            if (approval) {
                // Input in the opening frame belongs to the previous screen. Do not let a
                // queued Tab arm this request, or Enter activate one of its list items.
                card.armed = !interrupted and card.request_len == 0;
                for (ctx.frame_events()) |*event| switch (event.data) {
                    .key, .paste => {
                        card.armed = false;
                        if (!event.handled) ctx.handle(event, @src());
                    },
                    else => {},
                };
            }
            @memcpy(card.request_bytes[0..id.len], id);
            card.request_len = @intCast(id.len);
            card.cursor = 0;
            card.answered = false;
            card.input_len = 0;
            const view = timeline.row(index);
            if (request_kind(view) == .select) {
                try card.ask.load(gpa, view.title);
            } else card.ask.deinit();
        }
        if (card.answered) return null;
        return index;
    }

    /// The keys of the card, before the frame's elements see them. A choice kind takes every
    /// key; an input takes Escape here, and its box the keys that type.
    pub fn take_keys(card: *Card, ctx: *Context, view: RowView) ?Answer {
        if (card.ask.active()) return ask_answer(card.ask.take_keys(ctx));
        var buffer: [CHOICES_MAX]Choice = undefined;
        const listed = choices(view, &buffer);
        const typed = is_typed(request_kind(view));
        // Arming applies to the next batch, never to a key queued beside Tab.
        const armed = card.armed;
        var answer: ?Answer = null;
        for (ctx.frame_events()) |*event| {
            if (event.handled) continue;
            const key = switch (event.data) {
                .key => |key| key,
                else => continue,
            };
            if (!armed or (is_approval(request_kind(view)) and key.action == .repeat)) {
                ctx.handle(event, @src());
                if (key.code == .tab and key.action == .press and key.mods.is_none()) {
                    card.armed = true;
                }
                continue;
            }
            if (key.code == .escape and key.mods.is_none()) {
                ctx.handle(event, @src());
                if (answer == null) answer = escape_answer(view);
                continue;
            }
            if (typed) continue;
            ctx.handle(event, @src());
            if (answer != null or listed.len == 0) continue;
            if (!key.mods.is_none()) continue;
            switch (key.code) {
                .up => card.cursor -|= 1,
                .down => card.cursor = @min(card.cursor + 1, @as(u32, @intCast(listed.len - 1))),
                .enter => answer = listed[@min(card.cursor, listed.len - 1)].answer,
                .codepoint => for (listed) |choice| {
                    if (choice.key != 0 and choice.key == key.codepoint) answer = choice.answer;
                },
                else => {},
            }
        }
        return answer;
    }

    /// The card's elements: the kind, the reason, the message, then the choices or the input,
    /// and a line of the keys. Returns the answer of a click or of the input's Enter.
    pub fn draw(
        card: *Card,
        ctx: *Context,
        view: RowView,
        sources: *ask_card.Sources,
    ) ask_card.Error!?Answer {
        if (card.ask.active()) {
            return ask_answer(try card.ask.draw(ctx, card.request(), sources));
        }
        const kind = request_kind(view);
        const char_width = ctx.text_size(.ui, "x").width;
        const width = @min(char_width * WIDTH_CHARS, ctx.metrics.size.width - 2 * char_width);
        const body = try ymui.column_begin(ctx, @src(), .{
            .key = .{ .text = card.request() },
            .tag = "card_body",
            .width = .{ .fixed = width },
            .clip_x = true,
        });
        _ = try ymui.label(ctx, @src(), heading(kind), .{
            .role = .bold,
            .color = .warning,
            .wrap = .none,
        });
        if (view.title.len > 0) {
            const options: ymui.element.LabelOptions = .{ .tag = "card_reason", .wrap = .newlines };
            _ = try ymui.label(ctx, @src(), view.title, options);
        }
        if (view.body.len > 0) {
            _ = try ymui.label(ctx, @src(), view.body, .{ .color = .muted, .wrap = .newlines });
        }
        var answer: ?Answer = null;
        if (is_typed(kind)) {
            var buffer: ymui.text_input.TextBuffer = .{
                .bytes = &card.input_bytes,
                .len = card.input_len,
            };
            const typed = try ymui.text_input.text_input(ctx, @src(), &buffer, .{
                .tag = "card_input",
                .fill = if (ctx.metrics.unit == .pixel) ctx.options.theme.title_fill else null,
                .multiline = kind == .editor,
                .enter = .submit,
                .focus = true,
                .lines = if (kind == .editor) EDITOR_LINES else 1,
            });
            card.input_len = buffer.len;
            if (typed.submitted) answer = .text;
        } else {
            var buffer: [CHOICES_MAX]Choice = undefined;
            const listed = choices(view, &buffer);
            for (listed, 0..) |choice, index| {
                var label_buffer: [128]u8 = undefined;
                const keyed = "{u}  {s}";
                const label = if (choice.key != 0)
                    std.mem.print(&label_buffer, keyed, .{ choice.key, choice.label }) catch
                        choice.label
                else
                    choice.label;
                const clicked = try ymui.list_item(ctx, @src(), label, .{
                    .key = .{ .number = @intCast(index) },
                    .selected = index == card.cursor,
                });
                if (clicked and answer == null) answer = choice.answer;
            }
        }
        // A choice handles its own click first. Elsewhere on the card, a click arms the keys.
        if (!card.armed) {
            if (ctx.target_of(body)) |target| {
                if (ymui.element.clicked(ctx, @src(), target)) card.armed = true;
            }
        }
        const keys = if (card.armed) hint(kind) else "Tab or click here to enable keys";
        _ = try ymui.label(ctx, @src(), keys, .{ .color = .faint, .wrap = .none });
        ymui.column_end(ctx);
        return answer;
    }

    /// The lines the card takes in the frame flow (the inline style), with its border.
    pub fn frame_lines(card: *const Card, view: RowView) u16 {
        _ = card;
        const kind = request_kind(view);
        // The border, the heading and the hint.
        var lines: usize = 4;
        if (view.title.len > 0) lines += std.mem.count(u8, view.title, "\n") + 1;
        if (view.body.len > 0) lines += std.mem.count(u8, view.body, "\n") + 1;
        if (is_typed(kind)) {
            lines += if (kind == .editor) EDITOR_LINES + 2 else 3;
        } else {
            var buffer: [CHOICES_MAX]Choice = undefined;
            lines += choices(view, &buffer).len;
        }
        return @intCast(@min(lines, std.math.maxInt(u16)));
    }

    /// The trap: the keys no element of the card took go nowhere else.
    pub fn swallow_keys(card: *const Card, ctx: *Context) void {
        _ = card;
        for (ctx.frame_events()) |*event| {
            if (event.handled) continue;
            switch (event.data) {
                .key, .paste => ctx.handle(event, @src()),
                else => {},
            }
        }
    }
};

/// The oldest request of the timeline with no answer.
pub fn open_request(timeline: *const Timeline) ?u32 {
    const details = timeline.rows.items(.detail);
    for (details, 0..) |detail, index| {
        switch (detail) {
            .request => |request| if (request.answer == .open) return @intCast(index),
            else => {},
        }
    }
    return null;
}

fn ask_answer(outcome: ?ask_card.Outcome) ?Answer {
    return switch (outcome orelse return null) {
        .submit => .ask,
        .cancel => .cancelled,
    };
}

fn request_kind(view: RowView) wire.RequestKind {
    return switch (view.detail) {
        .request => |request| request.kind,
        else => unreachable,
    };
}

fn is_approval(kind: wire.RequestKind) bool {
    return switch (kind) {
        .tool, .command, .file_change => true,
        .select, .confirm, .input, .editor => false,
    };
}

fn is_typed(kind: wire.RequestKind) bool {
    return switch (kind) {
        .input, .editor => true,
        .tool, .command, .file_change, .select, .confirm => false,
    };
}

fn heading(kind: wire.RequestKind) []const u8 {
    return switch (kind) {
        .tool => "Allow this tool call?",
        .command => "Allow this command?",
        .file_change => "Allow this file change?",
        .select => "Choose one",
        .confirm => "Confirm",
        .input, .editor => "Answer",
    };
}

fn hint(kind: wire.RequestKind) []const u8 {
    return switch (kind) {
        .tool, .command, .file_change => "↑↓ Enter choose · Esc cancel",
        .select, .confirm => "↑↓ Enter choose · Esc cancel",
        .input => "Enter send · Esc cancel",
        .editor => "Enter send · Alt+Enter new line · Esc cancel",
    };
}

/// Escape: an approval's cancel, or deny when it has no cancel; a dialog's cancel.
fn escape_answer(view: RowView) Answer {
    const request = view.detail.request;
    return switch (request.kind) {
        .tool, .command, .file_change => .{
            .decision = if (request.decisions.contains(.cancel)) .cancel else .deny,
        },
        .select, .confirm, .input, .editor => .cancelled,
    };
}

/// The choices of a request: an approval's decisions it offers, a confirm's yes and no, or a
/// select's options (one per line of the row's extra).
pub fn choices(view: RowView, buffer: *[CHOICES_MAX]Choice) []const Choice {
    const request = view.detail.request;
    var count: usize = 0;
    switch (request.kind) {
        .tool, .command, .file_change => {
            for (DECISIONS) |choice| {
                // A request that names no decisions takes them all.
                const offered = request.decisions.contains(choice.answer.decision);
                if (request.decisions.count() > 0 and !offered) continue;
                buffer[count] = choice;
                count += 1;
            }
        },
        .confirm => {
            buffer[0] = .{ .label = "Yes", .key = 'y', .answer = .{ .confirm = true } };
            buffer[1] = .{ .label = "No", .key = 'n', .answer = .{ .confirm = false } };
            count = 2;
        },
        .select => {
            var options = std.mem.splitScalar(u8, view.extra, '\n');
            while (options.next()) |option| {
                if (count == CHOICES_MAX) break;
                if (option.len == 0) continue;
                buffer[count] = .{
                    .label = option,
                    .key = if (count < SELECT_KEYS.len) SELECT_KEYS[count] else 0,
                    .answer = .{ .option = @intCast(count) },
                };
                count += 1;
            }
        },
        .input, .editor => {},
    }
    assert(count <= CHOICES_MAX);
    return buffer[0..count];
}

/// The text of a select's option at `index`; empty when it is gone.
pub fn option_text(view: RowView, index: u32) []const u8 {
    var buffer: [CHOICES_MAX]Choice = undefined;
    const listed = choices(view, &buffer);
    if (index >= listed.len) return "";
    return listed[index].label;
}

/// The `decision` of `request/respond` for `answer`: an approval decision's name, or a dialog's
/// `{value}` or `{cancelled: true}`.
pub fn decision_json(
    arena: std.mem.Allocator,
    card: *const Card,
    view: RowView,
    answer: Answer,
) std.mem.Allocator.Error!wire.Value {
    const value: wire.Value = switch (answer) {
        .decision => |decision| return .{ .string = @tagName(decision) },
        .cancelled => {
            var object: std.json.ObjectMap = .empty;
            try object.put(arena, "cancelled", .{ .bool = true });
            return .{ .object = object };
        },
        .option => |index| .{ .string = try arena.dupe(u8, option_text(view, index)) },
        .confirm => |yes| .{ .bool = yes },
        .text => .{ .string = try arena.dupe(u8, card.input()) },
        .ask => .{ .string = try card.ask.reply(arena) },
    };
    var object: std.json.ObjectMap = .empty;
    try object.put(arena, "value", value);
    return .{ .object = object };
}
