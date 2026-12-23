//! The card of the open session's oldest open request: an approval of a tool call, a command
//! or a file change, or a dialog (select, confirm, input, editor). The card is a trap: while it
//! shows it takes every key. An approval: `y` once, `s` the session, `p` the project, `n` deny,
//! Escape cancel (deny when the request has no cancel). A select: `1` to `9`; a confirm: `y` and
//! `n`; Up, Down and Enter choose in both. An input or an editor: Enter sends the text typed in
//! the card. A dialog's Escape cancels it. The answer waits in the app's intent for
//! `request/respond`; the card hides until the request's `request.resolved` comes.

const std = @import("std");
const titan = @import("titan");
const ymir_client = @import("ymir_client");

const wire = ymir_client.wire;
const Context = titan.Context;
const Error = titan.context.Error;
const elements = titan.elements;
const div = elements.div;
const Timeline = ymir_client.timeline.Timeline;
const RowView = ymir_client.timeline.RowView;
const assert = std.debug.assert;
const ask_card = @import("../../pages/chat/ask/ask_card.zig");
const AskCard = ask_card.AskCard;
pub const dialogs = @import("dialogs.zig");
const card_associations = @import("../sidebar/card_associations.zig");
pub const strip_markdown_links_for_preview = card_associations.strip_markdown_links_for_preview;
pub const clip_grapheme_safe = card_associations.clip_grapheme_safe;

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
    _ = @import("../../pages/chat/ask/ask_test.zig");
    _ = @import("../../pages/chat/ask/ask_card_test.zig");
    _ = @import("dialogs_test.zig");
}

pub const Card = struct {
    request_bytes: [REQUEST_BYTES_MAX]u8 = undefined,
    request_len: u8 = 0,
    cursor: u32 = 0,
    nav: dialogs.DialogNav = dialogs.DIALOG_NAV_START,
    armed: bool = false,
    /// Cards answered or dismissed since the queue was last empty (header counter "2/3").
    seen: u32 = 0,
    /// Last frame timestamp when the focused composer received key/paste/text input.
    typed_ms: u64 = 0,
    /// Scroll offsets for overflowing dialog title and confirm code block.
    title_scroll: f32 = 0,
    code_scroll: f32 = 0,
    /// Pending count from the last `sync`, used to render "N/M" when > 1 dialog is queued.
    pending_count: u32 = 0,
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

    /// Focus target tag for the active request (src/gui/app_dialogs.odin:79).
    pub fn widget(card: *const Card, view: RowView) dialogs.FocusTarget {
        return dialogs.dialog_widget(request_kind(view), card.ask.active());
    }

    /// Elapsed ms since last focused composer input (src/gui/app_dialogs.odin:95).
    pub fn since_typed(card: *const Card, now_ms: u64) u64 {
        return dialogs.dialog_since_typed(card.typed_ms, now_ms);
    }

    /// Records composer typing to feed the typing guard (src/gui/app_dialogs.odin:113).
    pub fn note_typing(card: *Card, ctx: *Context, composer_focused: bool) void {
        dialogs.dialog_note_typing(&card.typed_ms, ctx, composer_focused);
    }

    /// Restores composer focus and disarms the card when leaving view
    /// (src/gui/app_dialogs.odin:121).
    pub fn blur(card: *Card, ctx: *Context) void {
        dialogs.dialog_blur(ctx, &card.armed);
    }

    /// Checks whether a drawn dialog may capture composer keys (src/gui/app_dialogs.odin:103).
    pub fn capture(card: *const Card, c: dialogs.CaptureContext) bool {
        var next = c;
        next.typed_ms = card.typed_ms;
        return dialogs.dialog_capture(next);
    }

    /// Checks whether dialog focus or composer capture is active (src/gui/app_dialogs.odin:89).
    pub fn focused(card: *const Card, ctx: *const Context, view: RowView, captured: bool) bool {
        return dialogs.dialog_focused(ctx, card.widget(view), captured);
    }

    /// The row of the request the card shows, or null. A new request starts the card again
    /// (`Dialog.begin`, src/gui/app_dialogs.odin:132).
    pub fn sync(
        card: *Card,
        gpa: std.mem.Allocator,
        ctx: *Context,
        timeline: *const Timeline,
        interrupted: bool,
    ) std.mem.Allocator.Error!?u32 {
        card.pending_count = open_request_count(timeline);
        const index = open_request(timeline) orelse {
            if (card.request_len > 0) card.blur(ctx);
            card.request_len = 0;
            card.seen = 0;
            card.input_len = 0;
            card.title_scroll = 0;
            card.code_scroll = 0;
            card.ask.deinit();
            return null;
        };
        const view = timeline.row(index);
        const id = view.id;
        if (id.len > REQUEST_BYTES_MAX) return null;
        if (!std.mem.eql(u8, id, card.request())) {
            const had_previous = card.request_len > 0;
            if (had_previous) card.seen += 1;
            const kind = request_kind(view);
            const approval = is_approval(kind);
            const recently_typed = card.since_typed(ctx.now_ms) < dialogs.DIALOG_TYPING_GUARD_MS;
            card.armed = true;
            if (approval) {
                // Input in the opening frame belongs to the previous screen. Do not let a
                // queued Tab arm this request, or Enter activate one of its list items.
                card.armed = !interrupted and !had_previous;
                for (ctx.frame_events()) |*event| switch (event.data) {
                    .key, .paste => {
                        card.armed = false;
                        if (!event.handled) ctx.handle(event, @src());
                    },
                    else => {},
                };
            } else if (recently_typed) {
                card.armed = false;
            }
            @memcpy(card.request_bytes[0..id.len], id);
            card.request_len = @intCast(id.len);
            card.cursor = 0;
            card.nav = dialogs.DIALOG_NAV_START;
            card.answered = false;
            card.title_scroll = 0;
            card.code_scroll = 0;
            // Editor dialogs prefill from `default`; other kinds start empty.
            if (kind == .editor and view.default_text.len > 0) {
                const prefill = clip_grapheme_safe(view.default_text, INPUT_BYTES_MAX);
                @memcpy(card.input_bytes[0..prefill.len], prefill);
                card.input_len = @intCast(prefill.len);
            } else {
                card.input_len = 0;
            }
            if (kind == .select) {
                try card.ask.load(gpa, view.title);
            } else card.ask.deinit();
        }
        if (card.answered) return null;
        return index;
    }

    /// The keys of the card, before the frame's elements see them. A choice kind takes every
    /// key; an input takes Escape and Cmd+Enter here, and its box the keys that type.
    pub fn take_keys(card: *Card, ctx: *Context, view: RowView) ?Answer {
        if (card.ask.active()) return ask_answer(card.ask.take_keys(ctx));
        const kind = request_kind(view);
        var buffer: [CHOICES_MAX]Choice = undefined;
        const listed = choices(view, &buffer);
        const typed = is_typed(kind);
        // Arming applies to the next batch, never to a key queued beside Tab.
        const armed = card.armed;
        var answer: ?Answer = null;
        for (ctx.frame_events()) |*event| {
            if (event.handled) continue;
            const key = switch (event.data) {
                .key => |key| key,
                else => continue,
            };
            if (!armed or (is_approval(kind) and key.action == .repeat)) {
                ctx.handle(event, @src());
                if (dialogs.dialog_pressed(key, .tab) and key.action == .press) {
                    card.armed = true;
                }
                continue;
            }
            if (dialogs.dialog_pressed(key, .escape)) {
                ctx.handle(event, @src());
                if (answer == null) answer = escape_answer(view);
                continue;
            }
            if (typed) {
                // Cmd+Enter submits both editor and input dialogs (src/gui/app_dialogs.odin:199).
                if (dialogs.dialog_pressed(key, .cmd_enter) and key.action == .press) {
                    ctx.handle(event, @src());
                    if (answer == null) answer = .text;
                }
                continue;
            }
            ctx.handle(event, @src());
            if (answer != null or listed.len == 0) continue;
            if (!key.mods.is_none()) continue;
            switch (key.code) {
                .up => {
                    card.cursor -|= 1;
                    card.nav.hi = @intCast(card.cursor);
                },
                .down => {
                    card.cursor = @min(card.cursor + 1, @as(u32, @intCast(listed.len - 1)));
                    card.nav.hi = @intCast(card.cursor);
                },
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
        const total = card.seen + @max(card.pending_count, 1);
        const body = try ctx.make_id(@src(), .{ .text = card.request() });
        var tree = elements.open(ctx);
        defer tree.close();
        var column = try tree.begin(ctx, div().with_id(body).flex_col().tag("card_body")
            .w(if (ctx.metrics.unit == .pixel) .grow else .{ .fixed = width })
            .overflow_x_hidden());
        defer column.end(ctx);
        if (total > 1) {
            var counter_buf: [24]u8 = undefined;
            const counter = std.mem.print(&counter_buf, "{d}/{d}", .{ card.seen + 1, total }) catch
                unreachable;
            try column.lower(ctx, div().at(@src()).w(.grow).items_center().gap(.sm)
                .child(elements.text(heading(kind)).text_role(.bold).text_color(.warning)
                    .whitespace_nowrap())
                .child(div().w(.grow).h(.grow))
                .child(elements.text(counter).tag("dlg_counter").text_role(.small)
                .text_color(.accent_text).whitespace_nowrap()));
        } else {
            _ = try titan.label(ctx, @src(), heading(kind), .{
                .role = .bold,
                .color = .warning,
                .wrap = .none,
            });
        }
        if (view.title.len > 0) {
            const title_lines = std.mem.count(u8, view.title, "\n") + 1;
            const max_title_lines = @max(dialogs.DIALOG_CODE_LINES, 3);
            if (title_lines > max_title_lines) {
                const line_h = ctx.text_size(.ui, "X").height;
                const viewport_h = @as(f32, @floatFromInt(max_title_lines)) * line_h;
                const content_h = @as(f32, @floatFromInt(title_lines)) * line_h;
                const options: titan.element.LabelOptions = .{
                    .tag = "card_reason",
                    .wrap = .newlines,
                };
                _ = try titan.label(ctx, @src(), view.title, options);
                _ = try dialogs.draw_more(
                    ctx,
                    &card.title_scroll,
                    viewport_h,
                    content_h,
                    "dlg_title_more",
                );
            } else {
                const options: titan.element.LabelOptions = .{
                    .tag = "card_reason",
                    .wrap = .newlines,
                };
                _ = try titan.label(ctx, @src(), view.title, options);
            }
        }
        if (view.body.len > 0) {
            const body_lines = std.mem.count(u8, view.body, "\n") + 1;
            const is_confirm_code = kind == .confirm and ctx.metrics.unit == .pixel;
            if (is_confirm_code) {
                const code = try column.begin(ctx, div().at(@src()).flex_col().tag("dlg_code")
                    .w(.grow).bg(.raised).border_1().border_color(.border).p(.sm)
                    .rounded(.round));
                defer code.end(ctx);
                _ = try titan.label(ctx, @src(), view.body, .{
                    .role = .mono,
                    .color = .text,
                    .wrap = .newlines,
                });
                if (body_lines > dialogs.DIALOG_CODE_LINES) {
                    const line_h = ctx.text_size(.mono, "X").height;
                    const viewport_h = @as(f32, @floatFromInt(dialogs.DIALOG_CODE_LINES)) * line_h;
                    const content_h = @as(f32, @floatFromInt(body_lines)) * line_h;
                    _ = try dialogs.draw_more(
                        ctx,
                        &card.code_scroll,
                        viewport_h,
                        content_h,
                        "dlg_code_more",
                    );
                }
            } else {
                _ = try titan.label(
                    ctx,
                    @src(),
                    view.body,
                    .{ .color = .muted, .wrap = .newlines },
                );
            }
        }
        var answer: ?Answer = null;
        if (is_typed(kind)) {
            var buffer: titan.TextField.TextBuffer = .{
                .bytes = &card.input_bytes,
                .len = card.input_len,
            };
            const fill_color = if (ctx.metrics.unit == .pixel)
                ctx.options.theme.title_fill
            else
                null;
            const field_tag = dialogs.dialog_widget(kind, false).tag();
            const typed = if (kind == .editor)
                try titan.Editor.new(.none).value(&buffer)
                    .tag(field_tag)
                    .fill(fill_color)
                    .enter(.new_line)
                    .focus(true)
                    .lines(EDITOR_LINES)
                    .show(ctx, @src())
            else
                try titan.TextField.new(.none).value(&buffer)
                    .tag(field_tag)
                    .fill(fill_color)
                    .placeholder(if (view.default_text.len > 0)
                        view.default_text
                    else
                        "Type an answer…")
                    .placeholder_focused(true)
                    .enter(.submit)
                    .focus(true)
                    .show(ctx, @src());
            card.input_len = buffer.len;
            if (typed.submitted) answer = .text;
        } else {
            var list_tree = elements.open(ctx);
            const list_box = try list_tree.begin_free(ctx, div().at(@src()).flex_col().w(.grow)
                .gap(.menu_row_gap));
            defer list_box.end(ctx);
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
                const clicked = try titan.list_item(ctx, @src(), label, .{
                    .key = .{ .number = @intCast(index) },
                    .selected = index == card.cursor,
                });
                if (clicked and answer == null) answer = choice.answer;
            }
        }
        // A choice handles its own click first. Elsewhere on the card, a click arms the keys.
        if (!card.armed) {
            if (ctx.target_of(body)) |target| {
                if (titan.element.clicked(ctx, @src(), target)) card.armed = true;
            }
        }
        const pixel_dialog_footer = ctx.metrics.unit == .pixel and
            (kind == .confirm or kind == .input or kind == .editor);
        if (pixel_dialog_footer) {
            const scale = ctx.metrics.line / 20;
            var footer = try column.begin(ctx, div().at(@src()).tag("dlg_footer").w(.grow)
                .items_center().gap(.sm).pt(.sm));
            defer footer.end(ctx);
            if (kind == .confirm and card.armed) {
                try footer.lower(ctx, elements.text("Waiting for approval").text_role(.small)
                    .text_color(.warning).whitespace_nowrap());
            } else {
                const guarded = !card.armed and
                    card.since_typed(ctx.now_ms) < dialogs.DIALOG_TYPING_GUARD_MS;
                const footer_hint = if (guarded)
                    "Keys wait while you type · Tab to answer"
                else if (!card.armed)
                    "Click or press Tab to answer"
                else
                    hint(kind);
                try footer.lower(ctx, elements.text(footer_hint).text_role(.small)
                    .text_color(if (card.armed) .faint else .accent_text).whitespace_nowrap());
            }
            try footer.lower(ctx, div().w(.grow).h(.grow));
            // Measure right-to-left footer button widths matching src/gui/app_dialogs.odin:456-485.
            var cursor_x = width;
            if (kind == .confirm) {
                const allow_r = dialogs.place_button(
                    ctx,
                    0,
                    28 * scale,
                    &cursor_x,
                    "Approve",
                    "Enter",
                    scale,
                );
                const deny_r = dialogs.place_button(
                    ctx,
                    0,
                    28 * scale,
                    &cursor_x,
                    "Decline",
                    "Esc",
                    scale,
                );
                _ = deny_r;
                _ = allow_r;
                if (try titan.Button.draw(ctx, @src(), "Decline  Esc", .{ .tag = "dlg_deny" })) {
                    if (answer == null) answer = .{ .confirm = false };
                }
                if (try titan.Button.draw(ctx, @src(), "Approve  Enter", .{
                    .tag = "dlg_allow",
                    .variant = .primary,
                })) {
                    if (answer == null) answer = .{ .confirm = true };
                }
            } else {
                const submit_key = if (kind == .editor) "⌘Enter" else "Enter";
                const submit_label = if (kind == .editor) "Submit  ⌘Enter" else "Submit  Enter";
                const ok_r = dialogs.place_button(
                    ctx,
                    0,
                    28 * scale,
                    &cursor_x,
                    "Submit",
                    submit_key,
                    scale,
                );
                const cancel_r = dialogs.place_button(
                    ctx,
                    0,
                    28 * scale,
                    &cursor_x,
                    "Cancel",
                    "Esc",
                    scale,
                );
                _ = ok_r;
                _ = cancel_r;
                if (try titan.Button.draw(ctx, @src(), "Cancel  Esc", .{ .tag = "dlg_cancel" })) {
                    if (answer == null) answer = .cancelled;
                }
                if (try titan.Button.draw(ctx, @src(), submit_label, .{
                    .tag = "dlg_ok",
                    .variant = .primary,
                })) {
                    if (answer == null) answer = .text;
                }
            }
        } else {
            const guarded = !card.armed and
                card.since_typed(ctx.now_ms) < dialogs.DIALOG_TYPING_GUARD_MS and
                (kind == .confirm or kind == .select);
            const keys = if (guarded)
                "Keys wait while you type · Tab to answer"
            else if (card.armed)
                hint(kind)
            else
                "Tab or click here to enable keys";
            _ = try titan.label(ctx, @src(), keys, .{ .color = .faint, .wrap = .none });
        }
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

/// Counts all open requests in the timeline (src/agent/dialogs.odin:36).
pub fn open_request_count(timeline: *const Timeline) u32 {
    var count: u32 = 0;
    const details = timeline.rows.items(.detail);
    for (details) |detail| {
        switch (detail) {
            .request => |request| if (request.answer == .open) {
                count += 1;
            },
            else => {},
        }
    }
    return count;
}

/// Returns the title of the newest open request, or empty string if none.
pub fn newest_open_request_title(timeline: *const Timeline) []const u8 {
    const details = timeline.rows.items(.detail);
    var index = details.len;
    while (index > 0) {
        index -= 1;
        switch (details[index]) {
            .request => |request| if (request.answer == .open) {
                return timeline.row(@intCast(index)).title;
            },
            else => {},
        }
    }
    return "";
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
        .input => "Enter submits · Esc cancels",
        .editor => "⌘Enter submits · Esc cancels",
    };
}

/// Escape: an approval's cancel, or deny when it has no cancel; a confirm's deny; else cancel.
fn escape_answer(view: RowView) Answer {
    const request = view.detail.request;
    return switch (request.kind) {
        .tool, .command, .file_change => .{
            .decision = if (request.decisions.contains(.cancel)) .cancel else .deny,
        },
        .confirm => .{ .confirm = false },
        .select, .input, .editor => .cancelled,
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
            buffer[0] = .{ .label = "Approve", .key = 'y', .answer = .{ .confirm = true } };
            buffer[1] = .{ .label = "Decline", .key = 'n', .answer = .{ .confirm = false } };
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
