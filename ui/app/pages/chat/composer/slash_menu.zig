//! Slash suggestions follow the word after `/`. Arrows wrap among the ranked commands.
//! Enter, Tab, or a row click completes the command without submitting. Escape keeps the
//! editor text and suppresses suggestions until the token ends.
//!
//! A key that follows a typed character in one frame waits for the composer to apply it.

const std = @import("std");
const titan = @import("titan");
const palette_file = @import("../../../layouts/overlays/palette.zig");
const status_file = @import("../../../layouts/status/status.zig");
const mention_file = @import("mention.zig");
const state = @import("../../../state/state.zig");

const elements = titan.elements;
const div = elements.div;
const Context = titan.Context;
const Error = titan.context.Error;
const Palette = palette_file.Palette;
const Row = palette_file.Row;
const Status = status_file.Status;
const assert = std.debug.assert;

const FILTER_BYTES_MAX = palette_file.FILTER_BYTES_MAX;
const ROWS_MAX = palette_file.ROWS_MAX;
/// The rows in view.
pub const ROWS_SHOWN = 8;
/// The keys of one frame that wait for the composer.
pub const PENDING_MAX = 16;
/// The width of the menu in characters, at most; a narrow composer gives less.
const WIDTH_CHARS = 72;
/// The bytes of a cut description: the longest text of an entry and "…".
pub const DETAIL_BYTES_MAX = 160 + "…".len;

/// A key of the menu.
pub const MenuKey = enum(u8) { up, down, escape, tab, enter };

/// What a key of the menu asks of the app.
pub const Choice = union(enum) {
    /// The row's action: a command or a skill goes into the composer; an own row runs.
    row: palette_file.Action,
    /// Deferred Enter when editing has closed the menu: send the text.
    submit,
};

/// What opened the menu: `/` at the start of the text (commands and skills), or a `$`
/// token / mid-prompt `/` token at the caret (skills only).
pub const Trigger = enum(u8) { slash, skill, workflow };

pub const SlashMenu = struct {
    /// Settings > Composer triggers: the symbols of the commands and the skills.
    triggers: state.TriggerTable = state.TRIGGERS_DEFAULT,
    trigger: Trigger = .slash,
    /// The symbol that opened the menu: its rows show it before the name.
    symbol: u21 = '/',
    /// The byte of the trigger symbol (`$` or `/`) of a skill token.
    start: u32 = 0,
    /// The word after `/` or `$` that the rows are for.
    word_bytes: [FILTER_BYTES_MAX]u8 = undefined,
    word_len: u8 = 0,
    /// The text is `/` and a word.
    active: bool = false,
    /// Escape closed the menu for this word.
    dismissed: bool = false,
    cursor: u32 = 0,
    /// The keys of this frame after a typed character, for `take_pending`.
    pending: [PENDING_MAX]MenuKey = undefined,
    pending_len: u8 = 0,

    pub fn word(menu: *const SlashMenu) []const u8 {
        return menu.word_bytes[0..menu.word_len];
    }

    /// Follows the composer's text and caret. True when the menu changed: the frame draws it
    /// again.
    pub fn follow(menu: *SlashMenu, text: []const u8, caret: u32) bool {
        var trigger: Trigger = .slash;
        var start: u32 = 0;
        const triggers = &menu.triggers;
        const wf_or_null = workflow_token(text, caret, triggers);
        const token_or_null = skill_token(text, caret, triggers);
        const typed = if (wf_or_null) |wft| typed: {
            trigger = .workflow;
            start = wft.start;
            break :typed wft.query;
        } else slash_word(text, triggers) orelse if (token_or_null) |token| typed: {
            trigger = .skill;
            start = token.start;
            break :typed token.query;
        } else {
            const was_active = menu.active;
            menu.active = false;
            menu.dismissed = false;
            return was_active;
        };
        const symbol = (first_code_point(text[start..]) orelse unreachable).code_point;
        const same_token = menu.active and menu.trigger == trigger and menu.start == start and
            menu.symbol == symbol;
        if (same_token and std.mem.eql(u8, typed, menu.word())) return false;
        if (!same_token) menu.dismissed = false;
        menu.trigger = trigger;
        menu.start = start;
        menu.symbol = symbol;
        @memcpy(menu.word_bytes[0..typed.len], typed);
        menu.word_len = @intCast(typed.len);
        menu.active = true;
        menu.cursor = 0;
        return true;
    }

    pub fn rows(
        menu: *const SlashMenu,
        palette: *const Palette,
        status: *const Status,
        buffer: *[ROWS_MAX]Row,
    ) []const Row {
        _ = status;
        const ranked = trigger_rows(palette, menu.trigger, menu.word(), buffer);
        return ranked[0..@min(ROWS_SHOWN, ranked.len)];
    }

    /// The menu shows: a word, a row for it, and no Escape.
    pub fn visible(menu: *const SlashMenu, palette: *const Palette, status: *const Status) bool {
        if (!menu.active or menu.dismissed) return false;
        var buffer: [ROWS_MAX]Row = undefined;
        return menu.rows(palette, status, &buffer).len > 0;
    }

    /// The menu's keys, before the composer sees them. A key before any typed character of the
    /// frame acts at once; a later one waits in `pending`. `text` is the composer's text before
    /// the frame's keys.
    pub fn take_keys(
        menu: *SlashMenu,
        ctx: *Context,
        palette: *const Palette,
        status: *const Status,
        text: []const u8,
    ) ?Choice {
        menu.pending_len = 0;
        if (ctx.composing_at_begin or ctx.composition_len > 0) return null;
        var guess: Guess = .init(menu, text);
        var typed = false;
        for (ctx.frame_events()) |*event| {
            if (event.handled) continue;
            const key = switch (event.data) {
                .key => |key| key,
                // A paste changes the text in a way the menu does not follow.
                .paste => return null,
                else => continue,
            };
            const menu_key = menu_key_of(key) orelse {
                if (!typed_key(key)) {
                    // A key that edits the text or moves the caret: the menu leaves the
                    // frame's later keys to the composer.
                    if (edit_key(key)) return null;
                    continue;
                }
                if (key.code == .backspace) {
                    guess.backspace();
                } else {
                    guess.type_text(ctx.event_text(key.text));
                }
                typed = true;
                continue;
            };
            if (!typed) {
                if (!menu.visible(palette, status)) continue;
                ctx.handle(event, @src());
                if (menu.press(menu_key, palette, status)) |choice| return choice;
                continue;
            }
            if (!guess.visible(palette, status)) continue;
            if (menu.pending_len == PENDING_MAX) return null;
            ctx.handle(event, @src());
            menu.pending[menu.pending_len] = menu_key;
            menu.pending_len += 1;
            switch (menu_key) {
                .escape => guess.dismissed = true,
                // The row's choice changes the text: the later keys go to the composer.
                .tab, .enter => return null,
                .up, .down => {},
            }
        }
        return null;
    }

    /// The keys that waited for the composer, on the text it now has (`follow` came first).
    /// Enter with no menu left sends the text, as the composer would.
    pub fn take_pending(
        menu: *SlashMenu,
        palette: *const Palette,
        status: *const Status,
    ) ?Choice {
        const pending = menu.pending[0..menu.pending_len];
        menu.pending_len = 0;
        for (pending) |menu_key| {
            if (!menu.visible(palette, status)) {
                if (menu_key == .enter) return .submit;
                continue;
            }
            if (menu.press(menu_key, palette, status)) |choice| return choice;
        }
        return null;
    }

    fn press(
        menu: *SlashMenu,
        menu_key: MenuKey,
        palette: *const Palette,
        status: *const Status,
    ) ?Choice {
        var buffer: [ROWS_MAX]Row = undefined;
        const listed = menu.rows(palette, status, &buffer);
        assert(listed.len > 0);
        switch (menu_key) {
            .up, .down => menu.cursor = palette_file.step_cursor(
                menu.cursor,
                listed.len,
                menu_key == .up,
            ),
            .escape => menu.dismissed = true,
            .tab, .enter => {
                const row = listed[@min(menu.cursor, listed.len - 1)];

                return .{ .row = row.action };
            },
        }
        return null;
    }

    /// The lines of the menu in the frame flow (the inline style): the rows and the border.
    pub fn frame_lines(menu: *const SlashMenu, palette: *const Palette, status: *const Status) u16 {
        var buffer: [ROWS_MAX]Row = undefined;
        const count = menu.rows(palette, status, &buffer).len;
        return @intCast(@min(count, ROWS_SHOWN) + 2);
    }

    pub fn place(
        menu: *const SlashMenu,
        ctx: *Context,
        palette: *const Palette,
        status: *const Status,
        options: *titan.Overlay,
    ) void {
        const card = ctx.box_of(ctx.find_tag("prompt_card") orelse return) orelse return;
        const owner = ctx.box_of(ctx.caret_owner) orelse return;
        const caret = (ctx.extras.caret orelse return).box;
        var buffer: [ROWS_MAX]Row = undefined;
        const len = menu.rows(palette, status, &buffer).len;
        const count: f32 = @floatFromInt(len);
        const gaps: f32 = @floatFromInt(len -| 1);
        const scale = ctx.metrics.radius(.card) / 8;
        const width = std.math.clamp(card.width, 280 * scale, 560 * scale);
        const height = count * 26 * scale + gaps * ctx.metrics.gap(.menu_row_gap) +
            2 * ctx.metrics.gap(.menu_hover_inset);
        const y = owner.y + caret.y;
        const above = y - 4 * scale - height;
        const right = @max(card.x, card.x + card.width - width);
        options.spec.origin = .{
            .x = std.math.clamp(owner.x + caret.x, card.x, right),
            .y = if (above >= 8 * scale) above else y + caret.height + 4 * scale,
        };
        options.spec.card.width = .{ .fixed = width };
        options.spec.card.radius = .card;
        options.spec.card.fill = .surface;
        options.spec.card.border_color = .focus;
    }

    /// The rows in view: `/` and the command in the code font, the matched characters in the
    /// accent color, then the description, cut with "…" at the menu's width.
    pub fn draw(
        menu: *SlashMenu,
        ctx: *Context,
        palette: *const Palette,
        status: *const Status,
    ) (Error || std.mem.Allocator.Error)!?Choice {
        var buffer: [ROWS_MAX]Row = undefined;
        const listed = menu.rows(palette, status, &buffer);
        if (listed.len == 0) return null;
        menu.cursor = @min(menu.cursor, @as(u32, @intCast(listed.len - 1)));
        const pixel = ctx.metrics.unit == .pixel;
        const scale = ctx.metrics.radius(.card) / 8;
        const pitch = if (pixel) 26 * scale else ctx.metrics.line;
        const width = if (pixel) blk: {
            const id = ctx.find_tag("prompt_card") orelse break :blk menu_width(ctx);
            const card = ctx.box_of(id) orelse break :blk menu_width(ctx);
            break :blk std.math.clamp(card.width, 280 * scale, 560 * scale) - 8 * scale;
        } else menu_width(ctx);
        const pad: f32 = if (pixel) @floatFromInt(ctx.metrics.space(.md)) else 0;
        const gap: titan.metrics.Space = if (pixel) .row_gap else .sm;
        const role: titan.metrics.TextRole = if (pixel) .ui else .mono;
        var choice: ?Choice = null;
        const body = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_col()
            .tag("menu_body").gap(.menu_row_gap).w(.{ .fixed = width }));
        if (pixel) {
            const hdr_title = switch (menu.trigger) {
                .slash => "Commands (/)",
                .skill => if (menu.symbol == '$') "Skills ($)" else "Skills (/skill:)",
                .workflow => "Workflows (/workflow:)",
            };
            var hdr_tree = elements.open(ctx);
            const hdr = try hdr_tree.begin_free(ctx, div().at(@src()).tag("menu_header")
                .w(.grow).px(.md).pb(.xs).items_center().gap(.sm)
                .border(.thin).border_color(.border_variant)
                .border_sides(.{ .left = false, .right = false, .top = false }));
            defer hdr.end(ctx);
            _ = try titan.label(ctx, @src(), hdr_title, .{
                .role = .small,
                .color = .muted,
                .wrap = .none,
            });
            try titan.spacer(ctx, @src(), .none);
            _ = try titan.label(ctx, @src(), "Enter / Tab to select", .{
                .role = .small,
                .color = .faint_text,
                .wrap = .none,
            });
        }
        for (listed, 0..) |row, index| {
            const selected = index == menu.cursor;
            const id = try ctx.make_id(@src(), .{ .number = index });
            const target = ctx.target_of(id);
            const hover = if (target) |hit| ctx.hovered(hit) else false;
            if (target) |hit| {
                if (titan.element.clicked(ctx, @src(), hit)) choice = .{ .row = row.action };
            }
            const line = try elements.open(ctx).begin_and_close(ctx, div().with_id(id)
                .tag(if (selected) "menu_selected" else "").w(.grow).h(.{ .fixed = pitch })
                .items_center().gap(gap).overflow_x_hidden().px(if (pixel) .md else .none)
                .rounded(.round).bg(if (selected) .selection else if (hover) .hover else .none));
            const inner = @max(0, width - 2 * pad);
            var name_buffer: [4 + palette_file.TEXT_BYTES_MAX]u8 = undefined;
            const name = std.mem.print(&name_buffer, "{u}{s}", .{ menu.symbol, row.label }) catch
                unreachable;
            const label_width = ctx.text_size(role, name).width +
                (if (pixel) ctx.metrics.pixel_padding(2) else 0);
            const cap = if (row.detail.len > 0) inner * 0.6 else inner;
            const name_width = @min(label_width, cap);
            const name_box = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
                .w(.{ .fixed = name_width }).overflow_x_hidden());
            const typed_word = menu.word();
            const match_word = if (menu.trigger == .skill and
                std.mem.startsWith(u8, typed_word, palette_file.SKILL_PREFIX))
                typed_word[palette_file.SKILL_PREFIX.len..]
            else if (menu.trigger == .workflow and
                std.mem.startsWith(u8, typed_word, palette_file.WORKFLOW_PREFIX))
                typed_word[palette_file.WORKFLOW_PREFIX.len..]
            else
                typed_word;
            try palette_file.draw_matched(ctx, name, match_word, .text, role);
            name_box.end(ctx);
            var detail_buffer: [DETAIL_BYTES_MAX]u8 = undefined;
            const gap_width: f32 = @floatFromInt(ctx.metrics.space(gap));
            const room = @max(0, inner - name_width - gap_width);
            const detail = fit_text(ctx, first_line(row.detail), room, &detail_buffer);
            {
                var tree = elements.open(ctx);
                defer tree.close();
                try tree.lower(ctx, elements.text(detail).tag("menu_detail").text_role(.small)
                    .text_color(.faint).whitespace_nowrap());
            }
            line.end(ctx);
        }
        body.end(ctx);
        return choice;
    }
};

/// The width of the rows: the composer's width inside the menu's card (the last frame's), at
/// most `WIDTH_CHARS` characters; before the composer has a box, the frame's width.
pub fn menu_width(ctx: *const Context) f32 {
    const char_width = ctx.text_size(.ui, "x").width;
    const card_inset: f32 = @floatFromInt(2 * titan.element.box_padding(&ctx.metrics, .sm, .thin));
    const most = char_width * WIDTH_CHARS;
    const area_id = ctx.find_tag("composer_area") orelse
        return @min(most, ctx.metrics.size.width - 2 * char_width);
    const area = ctx.box_of(area_id) orelse
        return @min(most, ctx.metrics.size.width - 2 * char_width);
    return @max(char_width, @min(most, area.width - card_inset));
}

/// The text before its first line break: a row shows one line.
fn first_line(text: []const u8) []const u8 {
    const end = std.mem.findScalar(u8, text, '\n') orelse return text;
    return text[0..end];
}

/// The composer's text as the frame's typed characters change it, to know whether the menu
/// shows when a menu key comes.
const Guess = struct {
    triggers: *const state.TriggerTable,
    word_bytes: [FILTER_BYTES_MAX]u8 = undefined,
    word_len: u8 = 0,
    trigger: Trigger = .slash,
    active: bool,
    dismissed: bool,
    /// The text is empty: a typed `/` starts a word.
    empty: bool,
    /// The text is empty or ends with a space: a typed `$` starts a skill token.
    after_space: bool,

    /// The caret is at the end of `text`: the frame's typed characters go there.
    fn init(menu: *const SlashMenu, text: []const u8) Guess {
        var guess: Guess = .{
            .triggers = &menu.triggers,
            .active = false,
            .dismissed = false,
            .empty = text.len == 0,
            .after_space = text.len == 0 or std.ascii.isWhitespace(text[text.len - 1]),
        };
        const end: u32 = @intCast(text.len);
        const triggers = &menu.triggers;
        const wf_or_null = workflow_token(text, end, triggers);
        const token_or_null = skill_token(text, end, triggers);
        const typed = if (wf_or_null) |wft| typed: {
            guess.trigger = .workflow;
            break :typed wft.query;
        } else slash_word(text, triggers) orelse if (token_or_null) |token| typed: {
            guess.trigger = .skill;
            break :typed token.query;
        } else if (menu.active and menu.start < text.len) typed: {
            const first = first_code_point(text[menu.start..]) orelse return guess;
            if (first.code_point != menu.symbol) return guess;
            const query_start = menu.start + first.width;
            const query_end = query_start + menu.word_len;
            if (query_end > text.len) return guess;
            const query = text[query_start..query_end];
            if (!std.mem.eql(u8, query, menu.word())) return guess;
            guess.trigger = menu.trigger;
            break :typed query;
        } else return guess;
        @memcpy(guess.word_bytes[0..typed.len], typed);
        guess.word_len = @intCast(typed.len);
        guess.active = true;
        guess.dismissed = menu.dismissed and menu.active and menu.trigger == guess.trigger;
        return guess;
    }

    fn word(guess: *const Guess) []const u8 {
        return guess.word_bytes[0..guess.word_len];
    }

    fn type_text(guess: *Guess, bytes: []const u8) void {
        if (bytes.len == 0) return;
        const space_after = std.ascii.isWhitespace(bytes[bytes.len - 1]);
        defer guess.after_space = space_after;
        if (!guess.active) {
            const action = symbol_action(guess.triggers, bytes);
            const slash = guess.empty and action == .commands;
            const skill = guess.after_space and
                (action == .skills or (!guess.empty and action == .commands));
            if (slash or skill) {
                guess.trigger = if (slash) .slash else .skill;
                guess.active = true;
                guess.word_len = 0;
                guess.dismissed = false;
            }
            guess.empty = false;
            return;
        }
        const fits = guess.word_len + bytes.len <= FILTER_BYTES_MAX;
        if (!fits or has_space(bytes)) {
            guess.active = false;
            return;
        }
        if (guess.trigger == .skill) {
            const price = guess.word_len == 0 and std.ascii.isDigit(bytes[0]);
            if (price or !name_bytes(bytes)) {
                guess.active = false;
                return;
            }
        }
        @memcpy(guess.word_bytes[guess.word_len..][0..bytes.len], bytes);
        guess.word_len += @intCast(bytes.len);
    }

    fn backspace(guess: *Guess) void {
        if (!guess.active) return;
        if (guess.word_len == 0) {
            guess.active = false;
            guess.empty = guess.trigger == .slash;
            guess.after_space = true;
            return;
        }
        guess.word_len = last_codepoint_start(guess.word());
    }

    fn visible(guess: *const Guess, palette: *const Palette, status: *const Status) bool {
        if (!guess.active or guess.dismissed) return false;
        var buffer: [ROWS_MAX]Row = undefined;
        _ = status;
        return trigger_rows(palette, guess.trigger, guess.word(), &buffer).len > 0;
    }
};

fn trigger_rows(
    palette: *const Palette,
    trigger: Trigger,
    word: []const u8,
    buffer: *[ROWS_MAX]Row,
) []const Row {
    return switch (trigger) {
        .slash => palette.slash_rows(word, buffer),
        .skill => palette.skill_trigger_rows(word, buffer),
        .workflow => palette.workflow_trigger_rows(word, buffer),
    };
}

/// The word after the commands symbol (`/`) when the text is that symbol and a word with no
/// space. Null: no such word.
pub fn slash_word(text: []const u8, triggers: *const state.TriggerTable) ?[]const u8 {
    const first = first_code_point(text) orelse return null;
    if (action_of(triggers, first.code_point) != .commands) return null;
    const typed = text[first.width..];
    if (typed.len > FILTER_BYTES_MAX) return null;
    if (has_space(typed)) return null;
    return typed;
}

/// The bytes before the caret that a `$` token may have (src/trigger/trigger.odin:28).
const SKILL_SCAN_MAX = 4096;

/// A skill trigger token (`$` anywhere or `/` mid-prompt): `start` is the byte of the
/// trigger symbol and `query` is the filter text typed after it.
pub const SkillToken = struct { start: u32, query: []const u8 };

/// The skill token that the caret ends: a token starting at column 0 or after whitespace/newline
/// with either the skills symbol (`$`) or mid-prompt commands symbol (`/`), followed by name
/// bytes. A leading digit (`$20`, `/20`) or non-name bytes (paths like `src/foo/bar`, URLs like
/// `https://...`, or `/usr/local`) do not match.
pub fn skill_token(text: []const u8, caret: u32, triggers: *const state.TriggerTable) ?SkillToken {
    if (caret > text.len) return null;
    var start = caret;
    while (start > 0 and !std.ascii.isWhitespace(text[start - 1])) {
        if (caret - start == SKILL_SCAN_MAX) return null;
        start -= 1;
    }
    if (start == caret) return null;
    const first = first_code_point(text[start..caret]) orelse return null;
    const query = text[start + first.width .. caret];
    const action = action_of(triggers, first.code_point);
    const allowed = switch (action) {
        .skills => true,
        .commands => start > 0 or std.mem.startsWith(u8, query, palette_file.SKILL_PREFIX),
        .files, .bash, .off => false,
    };
    if (!allowed) return null;
    if (query.len > FILTER_BYTES_MAX) return null;
    if (query.len > 0 and std.ascii.isDigit(query[0])) return null;
    if (!name_bytes(query)) return null;
    return .{ .start = start, .query = query };
}
/// A `/workflow:...` token at column 0 or after whitespace/newline, allowing multiple workflow
/// chips in the same prompt.
pub fn workflow_token(
    text: []const u8,
    caret: u32,
    triggers: *const state.TriggerTable,
) ?SkillToken {
    if (caret > text.len) return null;
    var start = caret;
    while (start > 0 and !std.ascii.isWhitespace(text[start - 1])) {
        if (caret - start == SKILL_SCAN_MAX) return null;
        start -= 1;
    }
    if (start == caret) return null;
    const first = first_code_point(text[start..caret]) orelse return null;
    if (action_of(triggers, first.code_point) != .commands) return null;
    const query = text[start + first.width .. caret];
    if (!std.mem.startsWith(u8, query, palette_file.WORKFLOW_PREFIX)) return null;
    if (query.len > FILTER_BYTES_MAX) return null;
    if (!name_bytes(query)) return null;
    return .{ .start = start, .query = query };
}

/// The action of the trigger row with this symbol; `.off` when no row has it. The last row
/// wins, as in src/trigger/trigger.odin:116.
fn action_of(triggers: *const state.TriggerTable, symbol: u21) state.TriggerAction {
    var action: state.TriggerAction = .off;
    for (triggers) |row| {
        if (row.symbol == symbol) action = row.action;
    }
    return action;
}

/// The action of `bytes` when they are one trigger symbol; `.off` else.
fn symbol_action(triggers: *const state.TriggerTable, bytes: []const u8) state.TriggerAction {
    const first = first_code_point(bytes) orelse return .off;
    if (first.width != bytes.len) return .off;
    return action_of(triggers, first.code_point);
}

const CodePoint = struct { code_point: u21, width: u3 };

/// The first code point of `bytes`; null when `bytes` do not start with a whole one.
fn first_code_point(bytes: []const u8) ?CodePoint {
    if (bytes.len == 0) return null;
    const width = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return null;
    if (width > bytes.len) return null;
    const code_point = std.unicode.utf8Decode(bytes[0..width]) catch return null;
    return .{ .code_point = code_point, .width = width };
}

/// Letters, digits and `- _ . :`; a byte of a multibyte character counts as a letter.
fn name_bytes(bytes: []const u8) bool {
    for (bytes) |byte| {
        const punctuation = byte == '-' or byte == '_' or byte == '.' or byte == ':';
        if (!(std.ascii.isAlphanumeric(byte) or punctuation or byte >= 0x80)) return false;
    }
    return true;
}

/// Accepting a skill row: replaces only the active trigger token (`start..caret`) with
/// `insert`, preserving all text before and after the cursor. When `insert` ends with a space
/// and the suffix already starts with a space, avoids doubling the space.
pub fn skill_edit(
    text: []const u8,
    start: u32,
    caret: u32,
    insert: []const u8,
) mention_file.Edit {
    assert(start < caret and caret <= text.len);
    assert(insert.len <= mention_file.INSERT_BYTES_MAX);
    const rest = text[caret..];
    const trailing_space = insert.len > 0 and insert[insert.len - 1] == ' ';
    const space_after = rest.len > 0 and rest[0] == ' ';
    const replace_end: u32 = if (trailing_space and space_after) caret + 1 else caret;
    var edit: mention_file.Edit = .{
        .count = 1,
        .caret = @intCast(start + insert.len),
    };
    edit.parts[0] = .{
        .start = start,
        .end = replace_end,
        .len = @intCast(insert.len),
    };
    @memcpy(edit.parts[0].bytes[0..insert.len], insert);
    return edit;
}

fn has_space(bytes: []const u8) bool {
    for (bytes) |byte| {
        if (std.ascii.isWhitespace(byte)) return true;
    }
    return false;
}

/// The start of the last codepoint of `bytes`.
fn last_codepoint_start(bytes: []const u8) u8 {
    assert(bytes.len > 0);
    var len = bytes.len - 1;
    // A continuation byte is part of the codepoint before it.
    while (len > 0 and bytes[len] & 0xC0 == 0x80) len -= 1;
    return @intCast(len);
}

pub fn menu_key_of(key: titan.event.Key) ?MenuKey {
    if (!key.mods.is_none()) return null;
    return switch (key.code) {
        .up => .up,
        .down => .down,
        .escape => .escape,
        .tab => .tab,
        .enter => .enter,
        else => null,
    };
}

/// A key that types into the composer: a character or Backspace.
pub fn typed_key(key: titan.event.Key) bool {
    if (key.mods.ctrl or key.mods.alt or key.mods.super) return false;
    return key.code == .codepoint or key.code == .backspace;
}

/// A key that may edit the text or move the caret in ways the menu does not follow.
pub fn edit_key(key: titan.event.Key) bool {
    return switch (key.code) {
        .codepoint, .backspace => false,
        .up, .down, .escape, .tab, .enter => key.mods.shift or key.mods.alt,
        else => true,
    };
}

/// `text` when it fits in `width`, else its longest start with "…" that fits; whole codepoints.
pub fn fit_text(
    ctx: *const Context,
    text: []const u8,
    width: f32,
    buffer: *[DETAIL_BYTES_MAX]u8,
) []const u8 {
    if (ctx.text_size(.small, text).width <= width) return text;
    const ellipsis = "…";
    const kept_max = @min(text.len, buffer.len - ellipsis.len);
    // The longest start that fits: a binary search over the byte count, at codepoint starts.
    var low: usize = 0;
    var high: usize = kept_max;
    var best: ?[]const u8 = null;
    for (0..64) |_| {
        if (low > high) break;
        var middle = low + (high - low) / 2;
        while (middle > 0 and middle < text.len and text[middle] & 0xC0 == 0x80) middle -= 1;
        @memcpy(buffer[0..middle], text[0..middle]);
        @memcpy(buffer[middle..][0..ellipsis.len], ellipsis);
        const candidate = buffer[0 .. middle + ellipsis.len];
        if (ctx.text_size(.small, candidate).width <= width) {
            best = text[0..middle];
            low = middle + 1;
        } else {
            if (middle == 0) break;
            high = middle - 1;
        }
    }
    const kept = best orelse return "";
    @memcpy(buffer[0..kept.len], kept);
    @memcpy(buffer[kept.len..][0..ellipsis.len], ellipsis);
    return buffer[0 .. kept.len + ellipsis.len];
}

const testing = std.testing;
const TRIGGERS_DEFAULT = &state.TRIGGERS_DEFAULT;

// reference: src/trigger/trigger_test.odin:106 (a commands symbol of two bytes) and :92 (an off
// row opens nothing)
test "slash menu: the commands and skills rows of the trigger table open the menu" {
    var table = state.TRIGGERS_DEFAULT;
    table[4] = .{ .symbol = 0xBF, .action = .commands };
    try testing.expectEqualStrings("ab", slash_word("¿ab", &table).?);
    table[1].action = .off;
    try testing.expectEqual(null, slash_word("/ab", &table));
    table[2].symbol = '%';
    const token = skill_token("use %pdf", 8, &table).?;
    try testing.expectEqual(4, token.start);
    try testing.expectEqualStrings("pdf", token.query);
    try testing.expectEqual(null, skill_token("use $pdf", 8, &table));
}

test "slash menu: empty query lists builtins once in command order then session commands" {
    var palette: Palette = .{};
    defer palette.deinit(testing.allocator);
    try palette.fill(testing.allocator, .{ .commands = &.{
        .{ .name = "btw" }, .{ .name = "review" }, .{ .name = "compact" },
    } }, .{}, &.{});
    var buffer: [ROWS_MAX]Row = undefined;
    const rows = palette.slash_rows("", &buffer);
    try testing.expectEqual(4, rows.len);
    for (rows, [_][]const u8{ "compact", "btw", "plan", "review" }) |row, name| {
        try testing.expectEqualStrings(name, row.label);
    }
}

// reference: src/trigger/trigger_test.odin:55 (test_detect_commands)
test "slash menu: the word after / at the start of the text, with no space" {
    try testing.expectEqualStrings("", slash_word("/", TRIGGERS_DEFAULT).?);
    try testing.expectEqualStrings("comp", slash_word("/comp", TRIGGERS_DEFAULT).?);
    try testing.expectEqualStrings("skill:zig", slash_word("/skill:zig", TRIGGERS_DEFAULT).?);
    try testing.expectEqual(null, slash_word("", TRIGGERS_DEFAULT));
    try testing.expectEqual(null, slash_word("a/b", TRIGGERS_DEFAULT));
    try testing.expectEqual(null, slash_word("/compact now", TRIGGERS_DEFAULT));
    try testing.expectEqual(null, slash_word("/compact\n", TRIGGERS_DEFAULT));
    try testing.expectEqual(1, last_codepoint_start("aé"));
}

test "slash menu: $ and mid-prompt / skill token detection and negative cases" {
    const brain = skill_token("use $brain", 10, TRIGGERS_DEFAULT).?;
    try testing.expectEqualStrings("brain", brain.query);
    try testing.expectEqual(4, brain.start);
    const empty = skill_token("$", 1, TRIGGERS_DEFAULT).?;
    try testing.expectEqualStrings("", empty.query);
    try testing.expectEqual(0, empty.start);
    const newline_dollar = skill_token("first\n$zig", 10, TRIGGERS_DEFAULT).?;
    try testing.expectEqualStrings("zig", newline_dollar.query);
    try testing.expectEqual(6, newline_dollar.start);

    // Mid-prompt `/` after space or newline triggers skill token (including `/skill:NAME`).
    const mid_slash = skill_token("review this using /zig", 22, TRIGGERS_DEFAULT).?;
    try testing.expectEqualStrings("zig", mid_slash.query);
    try testing.expectEqual(18, mid_slash.start);
    const mid_skill_prefix = skill_token("review this using /skill:zig", 28, TRIGGERS_DEFAULT).?;
    try testing.expectEqualStrings("skill:zig", mid_skill_prefix.query);
    try testing.expectEqual(18, mid_skill_prefix.start);
    const newline_slash = skill_token("first\n/ymir", 11, TRIGGERS_DEFAULT).?;
    try testing.expectEqualStrings("ymir", newline_slash.query);
    try testing.expectEqual(6, newline_slash.start);
    const leading_skill = skill_token("/skill:zig fix this", 10, TRIGGERS_DEFAULT).?;
    try testing.expectEqualStrings("skill:zig", leading_skill.query);
    try testing.expectEqual(0, leading_skill.start);

    // Negative cases: prices, words, paths, URLs, trailing space, start-of-prompt `/cmd`.
    try testing.expectEqual(null, skill_token("it costs $20", 12, TRIGGERS_DEFAULT));
    try testing.expectEqual(null, skill_token("$5", 2, TRIGGERS_DEFAULT));
    try testing.expectEqual(null, skill_token("a$b", 3, TRIGGERS_DEFAULT));
    try testing.expectEqual(null, skill_token("foo$bar", 7, TRIGGERS_DEFAULT));
    try testing.expectEqual(null, skill_token("price$10", 8, TRIGGERS_DEFAULT));
    try testing.expectEqual(null, skill_token("$ ", 2, TRIGGERS_DEFAULT));
    try testing.expectEqual(null, skill_token("use / ", 6, TRIGGERS_DEFAULT));
    try testing.expectEqual(null, skill_token("src/foo/bar", 11, TRIGGERS_DEFAULT));
    try testing.expectEqual(null, skill_token("https://example.com", 19, TRIGGERS_DEFAULT));
    try testing.expectEqual(null, skill_token("see /usr/local/bin", 18, TRIGGERS_DEFAULT));
    try testing.expectEqual(null, skill_token("ratio 1 /2", 10, TRIGGERS_DEFAULT));
    try testing.expectEqual(null, skill_token("/compact now", 8, TRIGGERS_DEFAULT));
}

test "slash menu: accepting a skill replaces only the active token and preserves text around it" {
    const Case = struct {
        text: []const u8,
        caret: u32,
        insert: []const u8,
        out: []const u8,
        at: u32,
    };
    const cases = [_]Case{
        .{
            .text = "fix the bug $brai",
            .caret = 17,
            .insert = "/skill:brainstorm ",
            .out = "fix the bug /skill:brainstorm ",
            .at = 30,
        },
        .{
            .text = "$br please",
            .caret = 3,
            .insert = "/skill:brainstorm ",
            .out = "/skill:brainstorm please",
            .at = 18,
        },
        .{ .text = "a $s b", .caret = 4, .insert = "/skill:x ", .out = "a /skill:x b", .at = 11 },
        .{
            .text = "audit layout with /ymir now",
            .caret = 23,
            .insert = "/skill:ymir-ui ",
            .out = "audit layout with /skill:ymir-ui now",
            .at = 33,
        },
        .{
            .text = "line1\n/zig\nline2",
            .caret = 10,
            .insert = "/skill:zig-lang ",
            .out = "line1\n/skill:zig-lang \nline2",
            .at = 22,
        },
    };
    for (cases) |case| {
        const token = skill_token(case.text, case.caret, TRIGGERS_DEFAULT).?;
        const edit = skill_edit(case.text, token.start, case.caret, case.insert);
        var bytes: [64]u8 = undefined;
        var len: usize = case.text.len;
        @memcpy(bytes[0..len], case.text);
        var index = edit.count;
        while (index > 0) {
            index -= 1;
            const part = &edit.parts[index];
            const tail = bytes[part.end..len];
            var moved: [64]u8 = undefined;
            @memcpy(moved[0..tail.len], tail);
            @memcpy(bytes[part.start..][0..part.len], part.text());
            @memcpy(bytes[part.start + part.len ..][0..tail.len], moved[0..tail.len]);
            len = part.start + part.len + tail.len;
        }
        try testing.expectEqualStrings(case.out, bytes[0..len]);
        try testing.expectEqual(case.at, edit.caret);
    }
}

// reference: src/trigger/trigger_test.odin:235 (test_menu_state_helpers: same_token)
test "slash menu: a query change resets selection but keeps dismissal until the token ends" {
    var menu: SlashMenu = .{};
    try testing.expect(menu.follow("/co", 3));
    try testing.expect(!menu.follow("/co", 3));
    menu.cursor = 2;
    menu.dismissed = true;
    try testing.expect(!menu.follow("/co", 3));
    try testing.expect(menu.dismissed);
    try testing.expect(menu.follow("/com", 4));
    try testing.expectEqual(0, menu.cursor);
    try testing.expect(menu.dismissed);
    try testing.expect(menu.follow("/com x", 6));
    try testing.expect(!menu.dismissed);
    try testing.expect(!menu.active);
}

test "slash menu: /workflow: triggers at start and mid-prompt for multi-chip composition" {
    const leading = workflow_token("/workflow:adv", 13, TRIGGERS_DEFAULT).?;
    try testing.expectEqual(@as(u32, 0), leading.start);
    try testing.expectEqualStrings("workflow:adv", leading.query);

    const second = workflow_token("/workflow:adversarial /workflow:rev", 35, TRIGGERS_DEFAULT).?;
    try testing.expectEqual(@as(u32, 22), second.start);
    try testing.expectEqualStrings("workflow:rev", second.query);

    var menu: SlashMenu = .{};
    try testing.expect(menu.follow("/workflow:adversarial /workflow:rev", 35));
    try testing.expectEqual(Trigger.workflow, menu.trigger);
    try testing.expectEqual(@as(u32, 22), menu.start);
}
