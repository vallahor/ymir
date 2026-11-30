//! The ask card: the questions of an ask_user select (`ask.TITLE` and the questions as JSON),
//! one at a time. The question, the note on why it is asked, the options as numbered rows (the
//! model's pick with a Recommended badge), an Other row with its own field when the question
//! takes the user's words, then Cancel, You decide, Previous and the primary button (Next
//! question, Select, Submit answers). One reply goes to the agent after the last question.
//! Keys on the card: a digit picks (a radio moves on after `ADVANCE_MS`; the digit after the
//! options goes to the field), up and down move, Space toggles, Enter goes on (never past an
//! unanswered question), Escape dismisses, Tab goes between the card and the field.
//! Under the question, chips name where it comes from (a quote of an earlier message, a file,
//! an image), and Related lists the earlier messages about it; an option's chips are on its row.
//! Reference: src/gui/app_ask.odin (ask_pre, ask_pick, ask_primary, draw_ask) and
//! src/gui/app_ask_refs.odin at a0301b53d.

const std = @import("std");
const ymui = @import("ymui");
const ymir_client = @import("ymir_client");
const ask = @import("ask.zig");
const ask_refs = @import("ask_refs.zig");
const PathCache = @import("PathCache.zig");
const SourceTarget = @import("markdown.zig").SourceTarget;

const Timeline = ymir_client.timeline.Timeline;
const RowView = ymir_client.timeline.RowView;
const Context = ymui.Context;
/// A draw also asks the path cache and looks quotes up: both allocate.
pub const Error = ymui.context.Error || Allocator.Error;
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
const TEXT_REF_YOU = "You";
const TEXT_REF_AGENT = "Assistant";
const TEXT_REF_GO = "Click to go there";
const TEXT_REF_MISSING = "Not found in this session";
const TEXT_REF_OPEN = "Click to open";
const TEXT_UNREADABLE = "Can't open this image";
const TEXT_RELATED = "Related";
const TEXT_RELATED_TIP = "Find earlier messages about this question";
const TEXT_RELATED_NONE = "Nothing related found in this session";

/// A chip's width at most, in logical pixels: its label is cut past it; an option's chip.
const CHIP_POINTS_MAX = 220;
const OPTION_CHIP_POINTS_MAX = 200;
/// Logical pixels of a terminal cell, to size a chip in cells.
const CELL_POINTS = 8;
/// Bytes of a quote in its chip's tooltip.
const QUOTE_TIP_BYTES = 400;
const LABEL_BYTES_MAX = 512;
const TIP_BYTES_MAX = QUOTE_TIP_BYTES + 1024;

/// What a draw of the card reads besides the card: which paths exist and the session's rows.
/// A click on a chip of a file or an image sets `open`.
pub const Sources = struct {
    gpa: Allocator,
    session: ?[]const u8,
    paths: *PathCache,
    timeline: *const Timeline,
    open: ?SourceTarget = null,
};

const ChipKind = enum { quote, file, image };

/// A ref as its chip shows it; the texts are in the caller's buffers.
const Chip = struct {
    kind: ChipKind,
    /// Found or existing: a click goes there.
    ok: bool,
    label: []const u8,
    tip: []const u8,
    target: ?SourceTarget = null,
};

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
    /// Per quote of the refs: where it is in the session, looked up once per card.
    quotes: std.StringHashMapUnmanaged(?ask_refs.Hit) = .empty,
    /// The Related hits of question `related_for`; `related_open`: they show.
    related: []const ask_refs.Hit = &.{},
    related_for: ?u32 = null,
    related_open: bool = false,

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
    pub fn draw(
        card: *AskCard,
        ctx: *Context,
        request_id: []const u8,
        sources: *Sources,
    ) Error!?Outcome {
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
        try card.draw_refs(ctx, q, width, sources);
        try card.draw_related(ctx, sources);
        if (q.kind == .number) try card.draw_number(ctx, q);
        var outcome = try card.draw_options(ctx, q, sources);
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

    /// The chips of the question's refs, then the Related button, flowed in rows of `width`.
    fn draw_refs(
        card: *AskCard,
        ctx: *Context,
        q: ask.Question,
        width: f32,
        sources: *Sources,
    ) Error!void {
        const gap = ctx.text_size(.small, "x").width;
        const chip_max = chip_width_max(ctx, CHIP_POINTS_MAX);
        _ = try ymui.column_begin(ctx, @src(), .{ .tag = "ask_refs", .gap = .xs });
        _ = try ymui.row_begin(ctx, @src(), .{ .gap = .xs, .align_y = .center });
        var line: u32 = 0;
        var x: f32 = 0;
        for (q.refs, 0..) |ref, index| {
            var label_bytes: [LABEL_BYTES_MAX]u8 = undefined;
            var tip_bytes: [TIP_BYTES_MAX]u8 = undefined;
            const chip = try card.chip_of(sources, ref, &label_bytes, &tip_bytes);
            const chip_width = @min(chip_width_of(ctx, chip.label), chip_max, width);
            if (x > 0 and x + chip_width > width) {
                ymui.row_end(ctx);
                line += 1;
                _ = try ymui.row_begin(ctx, @src(), .{
                    .key = .{ .number = line },
                    .gap = .xs,
                    .align_y = .center,
                });
                x = 0;
            }
            try draw_chip(ctx, chip, @intCast(index), chip_max, sources);
            x += chip_width + gap;
        }
        const related_width = chip_width_of(ctx, TEXT_RELATED);
        if (x > 0 and x + related_width > width) {
            ymui.row_end(ctx);
            line += 1;
            _ = try ymui.row_begin(ctx, @src(), .{
                .key = .{ .number = line },
                .gap = .xs,
                .align_y = .center,
            });
        }
        const open = card.related_open and card.related_for == card.cur;
        const button = try ymui.row_begin(ctx, @src(), .{
            .tag = "ask_related",
            .padding_x = .sm,
            .padding_y = .xs,
            .gap = .xs,
            .align_y = .center,
            .fill = if (open) .raised else .none,
            .radius = .inner,
        });
        _ = try ymui.label(ctx, @src(), TEXT_RELATED, .{
            .role = .small,
            .color = if (open) .strong else .muted,
            .wrap = .none,
            .icon = .search,
        });
        ymui.row_end(ctx);
        try ymui.tooltip(ctx, button, TEXT_RELATED_TIP, .above);
        if (ctx.target_of(button)) |target| {
            if (ymui.element.clicked(ctx, @src(), target)) {
                if (open) {
                    card.related_open = false;
                } else {
                    try card.related_run(q, sources);
                    card.related_open = true;
                }
            }
        }
        ymui.row_end(ctx);
        ymui.column_end(ctx);
    }

    /// Looks for the question's words, what the model says it knows and the choices.
    fn related_run(card: *AskCard, q: ask.Question, sources: *Sources) Error!void {
        if (card.related_for == card.cur) return;
        const arena = card.arena.?.allocator();
        var words: std.ArrayList(u8) = .empty;
        for ([_][]const u8{ q.header, q.question, q.why }) |part| {
            try words.appendSlice(arena, part);
            try words.append(arena, ' ');
        }
        for (q.options) |option| {
            try words.append(arena, ' ');
            try words.appendSlice(arena, option.label);
        }
        const terms = try ask_refs.terms(arena, words.items);
        card.related = try ask_refs.related(
            arena,
            sources.timeline,
            terms,
            ask_refs.RELATED_MAX,
        );
        card.related_for = card.cur;
    }

    /// The Related list while it is open: one row per hit, the sender and a line around it.
    fn draw_related(card: *AskCard, ctx: *Context, sources: *Sources) Error!void {
        if (!card.related_open or card.related_for != card.cur) return;
        if (card.related.len == 0) {
            _ = try ymui.label(ctx, @src(), TEXT_RELATED_NONE, .{
                .tag = "ask_related_none",
                .role = .small,
                .color = .faint_text,
                .wrap = .none,
            });
            return;
        }
        for (card.related, 0..) |hit, index| {
            const key: ymui.id.Key = .{ .number = index };
            _ = try ymui.row_begin(ctx, @src(), .{
                .key = key,
                .tag = "ask_related_hit",
                .width = .grow,
                .padding_x = .sm,
                .gap = .sm,
                .align_y = .center,
                .clip_x = true,
            });
            var who_bytes: [LABEL_BYTES_MAX]u8 = undefined;
            const who = who_text(sources.timeline.row(hit.row), &who_bytes);
            _ = try ymui.label(ctx, @src(), who, .{
                .key = key,
                .role = .small,
                .color = .muted,
                .wrap = .none,
                .icon = .message_square,
            });
            _ = try ymui.label(ctx, @src(), hit.snippet, .{
                .key = key,
                .role = .small,
                .wrap = .none,
            });
            ymui.row_end(ctx);
        }
    }

    /// Where `quote` is in the session, looked up once per card.
    fn quote_hit(
        card: *AskCard,
        sources: *Sources,
        quote: []const u8,
    ) Error!?ask_refs.Hit {
        const arena = card.arena.?.allocator();
        const slot = try card.quotes.getOrPut(arena, quote);
        if (!slot.found_existing) {
            slot.value_ptr.* = try ask_refs.quote_find(sources.gpa, sources.timeline, quote);
        }
        return slot.value_ptr.*;
    }

    /// The chip of `ref`: its label and tooltip go in the buffers.
    fn chip_of(
        card: *AskCard,
        sources: *Sources,
        ref: ask.Ref,
        label_bytes: *[LABEL_BYTES_MAX]u8,
        tip_bytes: *[TIP_BYTES_MAX]u8,
    ) Error!Chip {
        var label: std.Io.Writer = .fixed(label_bytes);
        var tip: std.Io.Writer = .fixed(tip_bytes);
        var chip: Chip = undefined;
        var who_bytes: [LABEL_BYTES_MAX]u8 = undefined;
        var who: []const u8 = "";
        if (ref.quote.len > 0) {
            const hit = try card.quote_hit(sources, ref.quote);
            chip = .{ .kind = .quote, .ok = hit != null, .label = "", .tip = "" };
            if (hit) |found| who = who_text(sources.timeline.row(found.row), &who_bytes);
        } else if (ref.file.len > 0) {
            const target = SourceTarget.parse(ref.file) orelse SourceTarget{ .path = ref.file };
            const ok = try sources.paths.exists(sources.gpa, sources.session, target.path);
            chip = .{ .kind = .file, .ok = ok, .label = "", .tip = "", .target = target };
        } else {
            const ok = try sources.paths.exists(sources.gpa, sources.session, ref.image);
            chip = .{ .kind = .image, .ok = ok, .label = "", .tip = "", .target = .{
                .path = ref.image,
            } };
        }
        // A text past its buffer is cut there.
        chip_texts(&label, &tip, ref, chip, who) catch |err| switch (err) {
            error.WriteFailed => {},
        };
        chip.label = label.buffered();
        chip.tip = tip.buffered();
        return chip;
    }

    /// The box of options, then the Other row with its field.
    fn draw_options(
        card: *AskCard,
        ctx: *Context,
        q: ask.Question,
        sources: *Sources,
    ) Error!?Outcome {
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
            try card.draw_option(ctx, q, @intCast(position), index, sources);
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
        sources: *Sources,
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
        // What the option is based on, before the badge.
        const chip_max = chip_width_max(ctx, OPTION_CHIP_POINTS_MAX);
        for (option.refs, 0..) |ref, at| {
            var label_bytes: [LABEL_BYTES_MAX]u8 = undefined;
            var tip_bytes: [TIP_BYTES_MAX]u8 = undefined;
            const chip = try card.chip_of(sources, ref, &label_bytes, &tip_bytes);
            const key: u32 = (index + 1) * ask.REFS_MAX + @as(u32, @intCast(at));
            try draw_chip(ctx, chip, key, chip_max, sources);
        }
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

/// A chip's label and tooltip; `who` names the row a found quote is in.
fn chip_texts(
    label: *std.Io.Writer,
    tip: *std.Io.Writer,
    ref: ask.Ref,
    chip: Chip,
    who: []const u8,
) std.Io.Writer.Error!void {
    const after = switch (chip.kind) {
        .quote => if (chip.ok) TEXT_REF_GO else TEXT_REF_MISSING,
        .file, .image => if (chip.ok) TEXT_REF_OPEN else TEXT_UNREADABLE,
    };
    switch (chip.kind) {
        .quote => {
            if (chip.ok) {
                if (ref.note.len > 0) try label.print("{s} · ", .{ref.note});
                try label.writeAll(who);
            } else if (ref.note.len > 0) {
                try label.writeAll(ref.note);
            } else try label.print("“{s}”", .{ref.quote});
            const cut = ref.quote.len > QUOTE_TIP_BYTES;
            var end: usize = @min(ref.quote.len, QUOTE_TIP_BYTES);
            while (cut and end > 0 and ref.quote[end] & 0xC0 == 0x80) end -= 1;
            const ellipsis = if (cut) "…" else "";
            try tip.print("“{s}{s}”\n\n{s}", .{ ref.quote[0..end], ellipsis, after });
        },
        .file => {
            const target = chip.target.?;
            if (ref.note.len > 0) try label.print("{s} · ", .{ref.note});
            try label.writeAll(std.fs.path.basenamePosix(target.path));
            if (target.line) |line| try label.print(":{d}", .{line});
            try tip.print("{s}\n\n{s}", .{ ref.file, after });
        },
        .image => {
            const name = if (ref.note.len > 0) ref.note else std.fs.path.basenamePosix(ref.image);
            try label.writeAll(name);
            try tip.print("{s}\n\n{s}", .{ ref.image, after });
        },
    }
}

/// Who wrote the row and when: "You · 14:32", "Assistant · 14:30", "bash · 14:31".
fn who_text(view: RowView, bytes: *[LABEL_BYTES_MAX]u8) []const u8 {
    const who = switch (view.kind) {
        .user_message => TEXT_REF_YOU,
        .agent_message => TEXT_REF_AGENT,
        else => view.title,
    };
    var writer: std.Io.Writer = .fixed(bytes);
    who_clock(&writer, who, view.at_s) catch |err| switch (err) {
        error.WriteFailed => {},
    };
    return writer.buffered();
}

fn who_clock(writer: *std.Io.Writer, who: []const u8, at_s: ?i64) std.Io.Writer.Error!void {
    try writer.writeAll(who);
    const seconds = at_s orelse return;
    // The clock of the chat's message times (timeline_view.message_time).
    const minutes: u16 = @intCast(@mod(@divFloor(seconds, 60), 24 * 60));
    try writer.print(" · {d:0>2}:{d:0>2}", .{ minutes / 60, minutes % 60 });
}

/// `points` logical pixels in the frame's unit.
fn chip_width_max(ctx: *const Context, points: f32) f32 {
    if (ctx.metrics.unit == .pixel) return points;
    return @floor(points / CELL_POINTS);
}

/// A chip's width for its label: the label, its icon and the chip's insets.
fn chip_width_of(ctx: *const Context, label: []const u8) f32 {
    const char_width = ctx.text_size(.small, "x").width;
    return ctx.text_size(.small, label).width + 5 * char_width;
}

/// One chip: the icon and the label, the ref in its tooltip; a click opens a file or an image.
fn draw_chip(
    ctx: *Context,
    chip: Chip,
    key: u32,
    width_max: f32,
    sources: *Sources,
) Error!void {
    const tag = switch (chip.kind) {
        .quote => "ask_ref_quote",
        .file => "ask_ref_file",
        .image => "ask_ref_image",
    };
    const icon: ymui.command.Icon = switch (chip.kind) {
        .quote => .message_square,
        .file => .file,
        // The icon set has no image icon: an attachment's paperclip stands for it.
        .image => .paperclip,
    };
    const id = try ymui.row_begin(ctx, @src(), .{
        .key = .{ .number = key },
        .tag = tag,
        .width_max = width_max,
        .padding_x = .sm,
        .padding_y = .xs,
        .align_y = .center,
        .fill = .raised,
        .radius = .inner,
        .clip_x = true,
    });
    _ = try ymui.label(ctx, @src(), chip.label, .{
        .key = .{ .number = key },
        .role = .small,
        .color = if (chip.ok) .text else .faint_text,
        .wrap = .none,
        .icon = icon,
    });
    ymui.row_end(ctx);
    try ymui.tooltip(ctx, id, chip.tip, .above);
    if (!chip.ok) return;
    const target = ctx.target_of(id) orelse return;
    if (ymui.element.clicked(ctx, @src(), target)) {
        if (chip.target) |open| sources.open = open;
    }
}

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
