//! The ask card: the questions of an ask_user select (`ask.TITLE` and the questions as JSON),
//! one at a time. The question, the note on why it is asked, the options as numbered rows (the
//! model's pick with a Recommended badge), an Other row with its own field when the question
//! takes the user's words, then Cancel, You decide, Previous and the primary button (Next
//! question, Select, Submit answers). One reply goes to the agent after the last question.
//! Keys on the card: a digit picks (a radio moves on after `ADVANCE_MS`; the digit after the
//! options goes to the field), up and down move, Space toggles, Enter goes on (never past an
//! unanswered question), Escape dismisses, Tab goes between the card and the field.
//! Reference: src/gui/app_ask.odin (ask_pre, ask_pick, ask_primary, draw_ask) at a0301b53d.

const std = @import("std");
const ymui = @import("ymui");
const ask = @import("ask.zig");

const Context = ymui.Context;
const Error = ymui.context.Error;
const Allocator = std.mem.Allocator;
const Key = ymui.event.Key;
const assert = std.debug.assert;

/// A single-choice pick shows on its row before the next question replaces it.
const ADVANCE_MS = 200;
const WIDTH_CHARS = 72;
const DIGITS = "123456789";
const NUMBER_BYTES_MAX = 64;

/// The texts of the card (src/i18n/i18n.odin, the EN table).
const TEXT_QUESTION = "Choose an option";
const TEXT_RECOMMENDED = "Recommended";
const TEXT_DECIDE = "You decide";
const TEXT_REMEMBER = "Remember";
const TEXT_DECIDE_TIP = "Let the agent choose this one (it says what it chose and why)";
const TEXT_REMEMBER_TIP = "Answer this question the same way by itself next time";
const TEXT_PREVIOUS = "Previous";
const TEXT_NEXT = "Next question";
const TEXT_SUBMIT = "Select";
const TEXT_SUBMIT_ALL = "Submit answers";
const TEXT_OTHER = "Other";
const TEXT_CANCEL = "Cancel";
/// The dot's tip; `questions.len` is at most `ask.QUESTIONS_MAX`, so the text fits in 64 bytes.
const TEXT_OF = "Question {d} of {d}";

pub const Outcome = enum { submit, cancel };

pub const AskCard = struct {
    /// Owns the questions, the drafts and the notes of the request on screen.
    arena: ?std.heap.ArenaAllocator = null,
    questions: []const ask.Question = &.{},
    drafts: []ask.Draft = &.{},
    /// Per question: the note under it (`why_text`).
    notes: []const []const u8 = &.{},
    /// The question shown.
    cur: u32 = 0,
    /// The row up and down moved to: an option index, or the option count for the Other row.
    hi: ?u32 = null,
    /// The time the auto-advance is due at; 0: none.
    advance_ms: u64 = 0,
    /// The Other field held the keys after the last frame.
    field_focused: bool = false,
    /// The next frame gives the field the keys (true) or takes them back (false).
    focus_field: ?bool = null,
    number_bytes: [NUMBER_BYTES_MAX]u8 = undefined,

    pub fn deinit(card: *AskCard) void {
        if (card.arena) |*arena| arena.deinit();
        card.* = .{};
    }

    pub fn active(card: *const AskCard) bool {
        return card.questions.len > 0;
    }

    /// A new request: its questions, or none when the title is not an ask (a plain select).
    pub fn load(card: *AskCard, gpa: Allocator, title: []const u8) Allocator.Error!void {
        card.deinit();
        if (!std.mem.startsWith(u8, title, ask.TITLE)) return;
        card.arena = .init(gpa);
        errdefer card.deinit();
        const arena = card.arena.?.allocator();
        const questions = try ask.parse(arena, title) orelse return;
        const drafts = try arena.alloc(ask.Draft, questions.len);
        const notes = try arena.alloc([]const u8, questions.len);
        for (questions, drafts, notes) |q, *draft, *note| {
            draft.* = try ask.draft_init(arena, q);
            note.* = try why_text(arena, q);
        }
        card.questions = questions;
        card.drafts = drafts;
        card.notes = notes;
    }

    /// The select's value: one answer per question.
    pub fn reply(card: *const AskCard, arena: Allocator) Allocator.Error![]const u8 {
        assert(card.active());
        return ask.reply(arena, card.questions, card.drafts);
    }

    /// The next shown question from `cur` in `direction`; `cur` when there is none.
    fn next_visible(card: *const AskCard, direction: i32) u32 {
        var at: i64 = @as(i64, card.cur) + direction;
        while (at >= 0 and at < card.questions.len) : (at += direction) {
            const index: usize = @intCast(at);
            if (ask.visible(card.questions, card.drafts, index)) return @intCast(index);
        }
        return card.cur;
    }

    /// Next question, or the reply after the last; nothing while the shown one is unanswered.
    fn primary(card: *AskCard) ?Outcome {
        card.advance_ms = 0;
        if (!ask.answered(card.questions[card.cur], &card.drafts[card.cur])) return null;
        const next = card.next_visible(1);
        if (next != card.cur) {
            card.cur = next;
            card.hi = null;
            return null;
        }
        return .submit;
    }

    fn go_to(card: *AskCard, index: u32) void {
        card.cur = index;
        card.hi = null;
        card.advance_ms = 0;
    }

    /// Option `index` of the shown question: picked or toggled; a radio moves on after a moment.
    fn pick(card: *AskCard, ctx: *Context, index: u32) void {
        card.advance_ms = 0;
        if (ask.toggle(card.questions[card.cur], &card.drafts[card.cur], index)) {
            card.advance_ms = ctx.now_ms + ADVANCE_MS;
            ctx.wake_at(card.advance_ms, @src());
        }
    }

    /// The keys of the card before its elements see them: the field keeps its own keys but
    /// Escape and Tab.
    pub fn take_keys(card: *AskCard, ctx: *Context) ?Outcome {
        assert(card.active());
        var outcome: ?Outcome = null;
        if (card.advance_ms != 0) {
            if (ctx.now_ms >= card.advance_ms) {
                outcome = card.primary();
            } else ctx.wake_at(card.advance_ms, @src());
        }
        const allow_other = card.questions[card.cur].allow_other;
        for (ctx.frame_events()) |*event| {
            if (event.handled) continue;
            const key = switch (event.data) {
                .key => |key| key,
                else => continue,
            };
            if (key.code == .escape and key.mods.is_none()) {
                ctx.handle(event, @src());
                if (outcome == null) outcome = .cancel;
                continue;
            }
            if (key.code == .tab and key.mods.is_none() and key.action == .press) {
                ctx.handle(event, @src());
                card.focus_field = !card.field_focused and allow_other;
                continue;
            }
            if (card.field_focused) continue;
            ctx.handle(event, @src());
            if (outcome != null) continue;
            outcome = card.panel_key(ctx, key);
        }
        return outcome;
    }

    fn panel_key(card: *AskCard, ctx: *Context, key: Key) ?Outcome {
        const q = card.questions[card.cur];
        const draft = &card.drafts[card.cur];
        const count: u32 = @intCast(q.options.len);
        const rows = count + @intFromBool(q.allow_other);
        if (key.code == .enter) {
            return if (key.action == .press) card.primary() else null;
        }
        if (q.kind == .number) {
            switch (key.code) {
                .up, .right => ask.step(q, draft, 1),
                .down, .left => ask.step(q, draft, -1),
                else => {},
            }
            return null;
        }
        switch (key.code) {
            .codepoint => {
                if (key.action == .repeat) return null;
                if (digit(key.codepoint, rows)) |row| {
                    if (row == count) {
                        card.hi = count;
                        card.focus_field = true;
                    } else if (q.kind == .rank) {
                        card.hi = shown_option(q, draft, row);
                    } else card.pick(ctx, shown_option(q, draft, row));
                } else if (key.codepoint == ' ' and q.kind != .rank) {
                    if (card.hi) |hi| {
                        if (hi < count) _ = ask.toggle(q, draft, hi);
                    }
                }
            },
            .up, .down => if (rows > 0) card.arrow(key, rows),
            else => {},
        }
        return null;
    }

    /// Up or down: the lit row moves (a radio follows it); Alt moves a rank's item.
    fn arrow(card: *AskCard, key: Key, rows: u32) void {
        const q = card.questions[card.cur];
        const draft = &card.drafts[card.cur];
        const count: u32 = @intCast(q.options.len);
        const up = key.code == .up;
        var position: ?u32 = null;
        if (card.hi) |hi| position = if (hi == count) count else shown_position(q, draft, hi);
        if (q.kind == .rank and key.mods.alt) {
            const at = position orelse return;
            if (at >= count) return;
            const to = if (up) at -| 1 else @min(at + 1, count - 1);
            ask.move(draft, at, to);
            return;
        }
        if (position == null) {
            for (0..count) |row| {
                if (ask.is_picked(draft, shown_option(q, draft, @intCast(row)))) {
                    position = @intCast(row);
                    break;
                }
            }
        }
        const next: u32 = if (position) |at|
            (if (up) at + rows - 1 else at + 1) % rows
        else if (up) rows - 1 else 0;
        if (next == count) {
            card.hi = count;
            card.focus_field = true;
            return;
        }
        card.hi = shown_option(q, draft, next);
        if (!q.multi and q.kind != .rank) _ = ask.toggle(q, draft, card.hi.?);
    }

    /// The card's elements. Returns the outcome of a click or of the field's Enter.
    pub fn draw(card: *AskCard, ctx: *Context, request_id: []const u8) Error!?Outcome {
        assert(card.active());
        const q = card.questions[card.cur];
        const char_width = ctx.text_size(.ui, "x").width;
        const width = @min(char_width * WIDTH_CHARS, ctx.metrics.size.width - 2 * char_width);
        _ = try ymui.column_begin(ctx, @src(), .{
            .key = .{ .text = request_id },
            .tag = "ask_card",
            .width = .{ .fixed = width },
            .gap = .sm,
            .clip_x = true,
        });
        try card.draw_header(ctx, q);
        _ = try ymui.label(ctx, @src(), q.question, .{ .tag = "ask_question", .wrap = .newlines });
        const note = card.notes[card.cur];
        if (note.len > 0) {
            _ = try ymui.column_begin(ctx, @src(), .{
                .tag = "ask_why",
                .width = .grow,
                .padding = .sm,
                .fill = .raised,
                .radius = .inner,
            });
            _ = try ymui.label(ctx, @src(), note, .{ .color = .muted, .wrap = .newlines });
            ymui.column_end(ctx);
        }
        if (q.kind == .number) try card.draw_number(ctx, q);
        var outcome = try card.draw_options(ctx, q);
        if (try card.draw_footer(ctx, q)) |footer| outcome = footer;
        ymui.column_end(ctx);
        return outcome;
    }

    /// The title (the question's header), then a dot per question; a click on a dot shows it.
    fn draw_header(card: *AskCard, ctx: *Context, q: ask.Question) Error!void {
        _ = try ymui.row_begin(ctx, @src(), .{ .tag = "ask_head", .width = .grow, .gap = .xs });
        const title = if (q.header.len > 0) q.header else TEXT_QUESTION;
        _ = try ymui.label(ctx, @src(), title, .{ .role = .medium, .wrap = .none });
        try ymui.spacer(ctx, @src(), .none);
        if (card.questions.len > 1) {
            for (0..card.questions.len) |index| {
                const shown = ask.visible(card.questions, card.drafts, index);
                const color: ymui.command.ColorToken = if (index == card.cur)
                    .strong
                else if (shown) .faint_text else .faint;
                const dot = try ymui.label(ctx, @src(), "●", .{
                    .key = .{ .number = index },
                    .tag = "ask_dot",
                    .color = color,
                    .wrap = .none,
                });
                var tip_bytes: [64]u8 = undefined;
                const tip = std.mem.print(&tip_bytes, TEXT_OF, .{
                    index + 1,
                    card.questions.len,
                }) catch unreachable;
                try ymui.tooltip(ctx, dot, tip, .above);
                const target = ctx.target_of(dot) orelse continue;
                if (shown and ymui.element.clicked(ctx, @src(), target)) {
                    card.go_to(@intCast(index));
                }
            }
        }
        ymui.row_end(ctx);
    }

    /// A number question: [−] value [+].
    fn draw_number(card: *AskCard, ctx: *Context, q: ask.Question) Error!void {
        const draft = &card.drafts[card.cur];
        _ = try ymui.row_begin(ctx, @src(), .{
            .tag = "ask_number",
            .gap = .sm,
            .align_y = .center,
        });
        const low = draft.number <= q.number_min;
        if (try ymui.button(ctx, @src(), "−", .{ .disabled = low })) ask.step(q, draft, -1);
        var writer: std.Io.Writer = .fixed(&card.number_bytes);
        const value = if (ask.number_text(&writer, q, draft.number)) writer.buffered() else |_| "";
        if (value.len > 0) {
            _ = try ymui.label(ctx, @src(), value, .{ .role = .medium, .wrap = .none });
        }
        const high = draft.number >= q.number_max;
        if (try ymui.button(ctx, @src(), "+", .{ .disabled = high })) ask.step(q, draft, 1);
        ymui.row_end(ctx);
    }

    /// The box of options, then the Other row with its field.
    fn draw_options(card: *AskCard, ctx: *Context, q: ask.Question) Error!?Outcome {
        const draft = &card.drafts[card.cur];
        const count: u32 = @intCast(q.options.len);
        const rows = count + @intFromBool(q.allow_other);
        if (rows == 0) return null;
        _ = try ymui.column_begin(ctx, @src(), .{
            .tag = "ask_options",
            .width = .grow,
            .border = .thin,
            .radius = .inner,
            .overlay_border = true,
        });
        for (0..count) |position| {
            const index = shown_option(q, draft, @intCast(position));
            try card.draw_option(ctx, q, @intCast(position), index);
        }
        var outcome: ?Outcome = null;
        if (q.allow_other) outcome = try card.draw_other(ctx, q, count);
        ymui.column_end(ctx);
        return outcome;
    }

    fn draw_option(
        card: *AskCard,
        ctx: *Context,
        q: ask.Question,
        position: u32,
        index: u32,
    ) Error!void {
        const draft = &card.drafts[card.cur];
        const option = q.options[index];
        const on = ask.is_picked(draft, index);
        const keyed = card.hi == index;
        const row_key: ymui.id.Key = .{ .number = index };
        const row = try ymui.row_begin(ctx, @src(), .{
            .key = row_key,
            .tag = "ask_option",
            .width = .grow,
            .padding_x = .md,
            .padding_y = .sm,
            .gap = .sm,
            .align_y = .center,
            .fill = if (on or keyed) .selection else .none,
        });
        if (position < DIGITS.len or q.kind == .rank) {
            const place = if (position < DIGITS.len) DIGITS[position..][0..1] else "·";
            try ymui.kbd(ctx, @src(), place, .{ .key = row_key });
        }
        _ = try ymui.column_begin(ctx, @src(), .{ .key = row_key, .width = .grow });
        const color: ymui.command.ColorToken = if (on) .strong else .text;
        _ = try ymui.label(ctx, @src(), option.label, .{ .key = row_key, .color = color });
        if (option.description.len > 0) {
            _ = try ymui.label(ctx, @src(), option.description, .{
                .key = row_key,
                .role = .small,
                .color = .muted,
            });
        }
        ymui.column_end(ctx);
        if (option.recommended) {
            try ymui.badge(ctx, @src(), TEXT_RECOMMENDED, .{
                .key = row_key,
                .tag = "ask_recommended",
                .tone = .accent,
            });
        }
        if (q.kind == .rank) {
            if (try ymui.button(ctx, @src(), "↑", .{ .key = row_key, .size = .compact })) {
                ask.move(draft, position, position -| 1);
                card.hi = index;
            }
            if (try ymui.button(ctx, @src(), "↓", .{ .key = row_key, .size = .compact })) {
                ask.move(draft, position, @min(position + 1, q.options.len - 1));
                card.hi = index;
            }
        }
        ymui.row_end(ctx);
        // A click only picks: Select or Next goes on.
        const target = ctx.target_of(row) orelse return;
        if (ymui.element.clicked(ctx, @src(), target)) {
            card.hi = index;
            card.focus_field = false;
            _ = ask.toggle(q, draft, index);
        }
    }

    /// The Other row: the user's own words; typing there replaces the picked options.
    fn draw_other(card: *AskCard, ctx: *Context, q: ask.Question, count: u32) Error!?Outcome {
        const draft = &card.drafts[card.cur];
        _ = try ymui.row_begin(ctx, @src(), .{
            .tag = "ask_other",
            .width = .grow,
            .padding_x = .md,
            .padding_y = .sm,
            .gap = .sm,
            .align_y = .center,
        });
        if (count < DIGITS.len) try ymui.kbd(ctx, @src(), DIGITS[count..][0..1], .{});
        var buffer: ymui.text_input.TextBuffer = .{
            .bytes = draft.text_bytes,
            .len = draft.text_len,
        };
        const typed = try ymui.text_input.text_input(ctx, @src(), &buffer, .{
            .tag = "ask_answer",
            .enter = .submit,
            .focus = card.focus_field,
            .placeholder = TEXT_OTHER,
            .embedded = true,
        });
        ymui.row_end(ctx);
        card.focus_field = null;
        card.field_focused = typed.focused;
        draft.text_len = buffer.len;
        if (typed.changed or typed.submitted) {
            card.advance_ms = 0;
            ask.typed(q, draft);
        }
        return if (typed.submitted) card.primary() else null;
    }

    /// Remember (a question with a key), then Cancel, You decide, Previous and the primary
    /// button.
    fn draw_footer(card: *AskCard, ctx: *Context, q: ask.Question) Error!?Outcome {
        const draft = &card.drafts[card.cur];
        _ = try ymui.row_begin(ctx, @src(), .{
            .tag = "ask_footer",
            .width = .grow,
            .gap = .sm,
            .align_y = .center,
        });
        if (q.key.len > 0) {
            const remember = &draft.remember;
            _ = try ymui.checkbox(ctx, @src(), TEXT_REMEMBER, remember, .{ .tag = "ask_remember" });
            if (ctx.find_tag("ask_remember")) |id| {
                try ymui.tooltip(ctx, id, TEXT_REMEMBER_TIP, .above);
            }
        }
        try ymui.spacer(ctx, @src(), .none);
        var outcome: ?Outcome = null;
        if (try ymui.button(ctx, @src(), TEXT_CANCEL, .{ .tag = "ask_cancel" })) outcome = .cancel;
        if (try ymui.button(ctx, @src(), TEXT_DECIDE, .{ .tag = "ask_decide" })) {
            draft.delegated = true;
            draft.text_len = 0;
            outcome = card.primary();
        }
        if (ctx.find_tag("ask_decide")) |id| try ymui.tooltip(ctx, id, TEXT_DECIDE_TIP, .above);
        const back = card.next_visible(-1);
        if (back != card.cur) {
            const options: ymui.element.ButtonOptions = .{ .tag = "ask_prev" };
            if (try ymui.button(ctx, @src(), TEXT_PREVIOUS, options)) card.go_to(back);
        }
        const last = card.next_visible(1) == card.cur;
        const label = if (!last)
            TEXT_NEXT
        else if (card.questions.len > 1) TEXT_SUBMIT_ALL else TEXT_SUBMIT;
        const can = ask.answered(q, &card.drafts[card.cur]);
        const primary_options: ymui.element.ButtonOptions = .{
            .tag = "ask_next",
            .style = .filled,
            .disabled = !can,
        };
        if (try ymui.button(ctx, @src(), label, primary_options)) outcome = card.primary();
        ymui.row_end(ctx);
        return outcome;
    }
};

/// The option shown at `position`: a rank in its order, else the options in turn.
fn shown_option(q: ask.Question, draft: *const ask.Draft, position: u32) u32 {
    if (q.kind == .rank and draft.order.len == q.options.len) return draft.order[position];
    return position;
}

fn shown_position(q: ask.Question, draft: *const ask.Draft, index: u32) ?u32 {
    for (0..q.options.len) |position| {
        if (shown_option(q, draft, @intCast(position)) == index) return @intCast(position);
    }
    return null;
}

/// The row a digit key picks: '1' is the first; null past the rows or for another key.
fn digit(codepoint: u21, rows: u32) ?u32 {
    if (codepoint < '1' or codepoint > '9') return null;
    const row: u32 = codepoint - '1';
    return if (row < rows) row else null;
}

/// The note under the question: why the model asks, then what it recommends and why.
fn why_text(arena: Allocator, q: ask.Question) Allocator.Error![]const u8 {
    var picks: std.Io.Writer.Allocating = .init(arena);
    for (q.options) |option| {
        if (!option.recommended) continue;
        if (picks.written().len > 0) picks.writer.writeAll(", ") catch return error.OutOfMemory;
        picks.writer.writeAll(option.label) catch return error.OutOfMemory;
    }
    const recommended = picks.written();
    if (recommended.len == 0 or q.recommend_why.len == 0) return q.why;
    const line = try arena.print("**{s}: {s}** — {s}", .{
        TEXT_RECOMMENDED,
        recommended,
        q.recommend_why,
    });
    if (q.why.len == 0) return line;
    return arena.print("{s}\n\n{s}", .{ q.why, line });
}
