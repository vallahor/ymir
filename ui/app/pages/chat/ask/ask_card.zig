//! The ask card: the questions of an ask_user select (`ask.TITLE` and the questions as JSON),
//! one at a time. The question, the note on why it is asked, chips naming where it comes from
//! (a quote of an earlier message, a file, an image), Related hits, an optional filter when
//! there are many options, numbered option rows (with sections, option refs, Recommended badge
//! and rank reorder), a multiline growing Other row (accepting dropped paths and pasted images
//! as chips expanded on submit), a preview pane for the active option, and the footer (Remember,
//! Cancel, You decide, Previous, Next/Select/Submit answers). Long questions and tall bodies
//! scroll with edge fades; the header folds the card to one line.
//! Reference: src/gui/app_ask.odin and src/gui/app_ask_refs.odin at a0301b53d.

const std = @import("std");
const titan = @import("titan");
const IconButton = titan.components.IconButton;
const NumberInput = titan.components.NumberInput;
const ymir_client = @import("ymir_client");
const ask = @import("ask.zig");
const ask_refs = @import("ask_refs.zig");
const Images = @import("../../../services/Images.zig");
const markdown = titan.markdown;
const mention = @import("../composer/mention.zig");
const PathCache = @import("../../../state/PathCache.zig");

const SourceTarget = markdown.SourceTarget;
const Timeline = ymir_client.timeline.Timeline;
const RowView = ymir_client.timeline.RowView;
const Context = titan.Context;
/// A draw also asks the path cache and looks quotes up: both allocate.
pub const Error = titan.context.Error || Allocator.Error;
const Allocator = std.mem.Allocator;
const Key = titan.event.Key;
const assert = std.debug.assert;
const elements = titan.elements;
const div = elements.div;

/// A single-choice pick shows on its row before the next question replaces it.
const ADVANCE_MS = 200;
const WIDTH_CHARS = 72;
const DIGITS = "123456789";
const NUMBER_BYTES_MAX = 64;
/// The slider of a number question, and what stands beside it: the step buttons, the field and
/// the gaps. The field alone is wider: it is the whole control.
const NUMBER_SLIDER_POINTS_MIN: f32 = 80;
const NUMBER_SLIDER_POINTS_MAX: f32 = 280;
const NUMBER_SLIDER_COLUMNS: f32 = 20;
const NUMBER_REST_POINTS: f32 = 200;
const NUMBER_FIELD_POINTS: f32 = 110;
const NUMBER_FIELD_COLUMNS: f32 = 12;
/// The steps of Page Up and Page Down.
const NUMBER_PAGE_STEPS = 10;
const FILTER_BYTES_MAX = 256;
const IMAGES_MAX = 64;
const OTHER_LINES_MAX: u16 = 256;
const NOTICE_BYTES_MAX = 256;
const PREVIEW_LINES_MAX = 64;
const WRAP_SCRATCH_BYTES = 8192;

/// The option rows, with Other, that show with no scroll where the column has the room.
const ROWS_SHOWN = 4;
/// Body and question scroll caps in logical pixels (`app_ask.odin:27-28`).
const QUESTION_POINTS_MAX: f32 = 128;
const BODY_POINTS_MAX: f32 = 384;
const FADE_POINTS_MAX: f32 = 24;
const FADE_BANDS: u32 = 4;

/// The texts of the card (src/i18n/i18n.odin, the EN table).
const TEXT_QUESTION = "Choose an option";
const TEXT_NUMBER = "Number";
/// The key of the primary button.
const TEXT_ENTER_KEY = "↵";
const TEXT_RECOMMENDED = "Recommended";
const TEXT_DECIDE = "You decide";
const TEXT_REMEMBER = "Remember";
const TEXT_DECIDE_TIP = "Let the agent choose this one (it says what it chose and why)";
const TEXT_REMEMBER_TIP = "Answer this question the same way by itself next time";
const TEXT_FILTER = "Filter options";
const TEXT_PREVIOUS = "Previous";
const TEXT_NEXT = "Next question";
const TEXT_SUBMIT = "Select";
const TEXT_SUBMIT_ALL = "Submit answers";
const NBSP = "\u{a0}";
const CONTEXT_TABLE = "]{ref,label,bytes,at}:";
const TEXT_OTHER = "Other";
const TEXT_IMAGE = "Image" ++ NBSP ++ "{d}";
const TEXT_CANCEL = "Cancel";
const TEXT_ATTACH_UNREADABLE = "cannot read {s}";
/// The dot's tip; `questions.len` is at most `ask.QUESTIONS_MAX`, so the text fits in 64 bytes.
const TEXT_OF = "Question {d} of {d}";
const TEXT_MOVE_UP = "Move up";
const TEXT_MOVE_DOWN = "Move down";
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
/// Lines of context above and below a file ref's target line in its tooltip.
/// reference: src/gui/app_ask_refs.odin:41 (ASK_EXCERPT_LINES)
pub const ASK_EXCERPT_LINES: u32 = 2;
/// Max bytes per line in a file ref excerpt.
/// reference: src/gui/app_ask_refs.odin:184 (min(len(l), 160))
pub const ASK_EXCERPT_LINE_BYTES: u32 = 160;
const EXCERPTS_MAX = 64;
const EXCERPT_BYTES_MAX = (2 * ASK_EXCERPT_LINES + 1) * (ASK_EXCERPT_LINE_BYTES + 24);
const TIP_BYTES_MAX = QUOTE_TIP_BYTES + EXCERPT_BYTES_MAX + 512;

/// One pending bounded `fs/read` request for a file ref excerpt (`ask_ref_text`).
pub const ExcerptRequest = struct {
    key: []const u8,
    path: []const u8,
    start_line: u32,
    end_line: u32,
    target_line: u32,
};

const ExcerptState = enum(u8) { wanted, asked, ready };

const ExcerptEntry = struct {
    state: ExcerptState = .wanted,
    path: []const u8 = "",
    target_line: u32 = 0,
    text: []const u8 = "",
};

/// What a draw of the card reads besides the card: which paths exist and the session's rows.
/// A click on a file/image chip sets `open`; a click on a quote chip or Related hit sets `goto`.
pub const Sources = struct {
    gpa: Allocator,
    session: ?[]const u8,
    paths: *PathCache,
    timeline: *const Timeline,
    io: ?std.Io = null,
    cwd: []const u8 = "",
    paste_dir: []const u8 = "",
    /// Timezone offset in seconds for `ask_who`; null uses `local_time` when true, else UTC.
    tz_offset_s: ?i64 = null,
    local_time: bool = false,
    open: ?SourceTarget = null,
    goto: ?ask_refs.Hit = null,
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
    hit: ?ask_refs.Hit = null,
};

/// A numbered image token inserted into an Other answer and expanded to `@path` on submit.
const ImageToken = struct {
    chip: []const u8,
    mention: []const u8,
    path: []const u8,
};

pub const Outcome = enum { submit, cancel };

pub const AskCard = struct {
    /// Owns the questions, the drafts, notes, quotes, related hits and image tokens.
    arena: ?std.heap.ArenaAllocator = null,
    questions: []const ask.Question = &.{},
    drafts: []ask.Draft = &.{},
    /// Per question: the note under it (`why_text`).
    notes: []const []const u8 = &.{},
    /// The question shown.
    cur: u32 = 0,
    /// Only the header and a one-line question summary show.
    collapsed: bool = false,
    /// The row up and down moved to: an option index, or the option count for the Other row.
    hi: ?u32 = null,
    /// The time the auto-advance is due at; 0: none.
    advance_ms: u64 = 0,
    /// The Other field held the keys after the last frame.
    field_focused: bool = false,
    /// The next frame gives the Other field the keys (true) or takes them back (false).
    focus_field: ?bool = null,
    /// The Other field's element id and caret position from the last frame.
    other_id: titan.Id = .none,
    other_caret: u32 = 0,
    other_caret_to: ?u32 = null,
    /// Filter text for questions with `>= ask.FILTER_AT` options.
    filter_bytes: [FILTER_BYTES_MAX]u8 = undefined,
    filter_len: u32 = 0,
    filter_q: u32 = 0,
    filter_focused: bool = false,
    focus_filter: ?bool = null,
    /// Visible option indexes for the current question (filtered or rank order).
    shown: [ask.OPTIONS_MAX]u32 = undefined,
    shown_len: u32 = 0,
    /// Images inserted into answers in this dialog ("Image 1", "Image 2", ...).
    images_count: u32 = 0,
    image_tokens: std.ArrayList(ImageToken) = .empty,
    /// Error notice for unreadable image pastes (`attach_unreadable`).
    notice_bytes: [NOTICE_BYTES_MAX]u8 = undefined,
    notice_len: u32 = 0,
    /// The typed field of the shown number question, from its last frame (`.none`: no field).
    number_field: titan.id.Id = .none,
    /// The typed text is not a number: the question has no answer to send.
    number_invalid: bool = false,
    /// The next frame draws the field empty, for a number typed over the old one.
    number_blank: bool = false,
    number_submit: NumberSubmit = .none,
    /// Per quote of the refs: where it is in the session, looked up once per card.
    quotes: std.hash_map.String(?ask_refs.Hit) = .empty,
    /// Per file ref (`path:line`): cached excerpt lines read once per card (`ask_ref_text`).
    excerpts: std.hash_map.String(ExcerptEntry) = .empty,
    /// The Related hits of question `related_for`; `related_open`: they show.
    related: []const ask_refs.Hit = &.{},
    related_for: ?u32 = null,
    related_open: bool = false,
    /// Scroll position and wheel remainder for the scrollable card body.
    body_scroll: f32 = 0,
    body_scroll_rem: f32 = 0,
    /// The estimated height and the height cap of the body in the last frame: a change
    /// builds the frame again.
    body_seen: [2]f32 = @splat(0),
    /// Row index to bring into view on the next draw (option row or Other row).
    reveal_row: ?u32 = null,
    /// Last seen Other field caret and length so typing scrolls the caret into view.
    field_caret_seen: u32 = 0,
    field_len_seen: u32 = 0,
    field_scroll_again: bool = false,

    /// Clears all draft, filter, image token and reference state (`app_ask.odin:58`).
    pub fn reset(card: *AskCard) void {
        card.deinit();
    }

    pub fn deinit(card: *AskCard) void {
        if (card.arena) |*arena| arena.deinit();
        card.* = .{};
    }

    pub fn active(card: *const AskCard) bool {
        return card.questions.len > 0;
    }

    /// True when the Other field has keyboard focus (`app_ask.odin:206`, `ask_field_focused`).
    pub fn is_field_focused(card: *const AskCard) bool {
        return card.active() and card.field_focused;
    }

    pub fn filter(card: *const AskCard) []const u8 {
        return card.filter_bytes[0..card.filter_len];
    }

    pub fn notice(card: *const AskCard) []const u8 {
        return card.notice_bytes[0..card.notice_len];
    }

    pub fn shown_slice(card: *const AskCard) []const u32 {
        return card.shown[0..card.shown_len];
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
        card.sync_shown();
    }

    /// Recomputes `shown` from the current question's rank order or filter.
    fn sync_shown(card: *AskCard) void {
        if (!card.active()) {
            card.shown_len = 0;
            return;
        }
        if (card.filter_q != card.cur) {
            card.filter_len = 0;
            card.filter_q = card.cur;
            card.filter_focused = false;
        }
        const q = card.questions[card.cur];
        const draft = &card.drafts[card.cur];
        const use_filter = q.options.len >= ask.FILTER_AT and q.kind != .rank;
        const list = ask.shown_options(
            q,
            draft,
            if (use_filter) card.filter() else "",
            &card.shown,
        );
        card.shown_len = @intCast(list.len);
    }

    /// The select's value: one answer per question, with any image tokens expanded to `@path`.
    /// reference: src/gui/app_ask.odin:190-195 (`ask_primary`)
    pub fn reply(card: *const AskCard, arena: Allocator) Allocator.Error![]const u8 {
        assert(card.active());
        if (card.image_tokens.items.len == 0) {
            return ask.reply(arena, card.questions, card.drafts);
        }
        const expanded = try arena.alloc(ask.Draft, card.drafts.len);
        for (card.drafts, expanded) |draft, *out| {
            out.* = draft;
            const text = draft.text();
            if (text.len == 0) continue;
            const replaced = try card.expand_tokens(arena, text);
            const buf = try arena.alloc(u8, replaced.len);
            @memcpy(buf, replaced);
            out.text_bytes = buf;
            out.text_len = @intCast(buf.len);
        }
        return ask.reply(arena, card.questions, expanded);
    }
    /// Collects any non-empty custom/typed text entered across the card's questions,
    /// joined with newlines, for preserving in the composer draft when cancelled.
    pub fn collect_typed_text(card: *const AskCard, allocator: Allocator) Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        for (card.drafts) |draft| {
            const raw = std.mem.trim(u8, draft.text(), " \t\r\n");
            if (raw.len == 0) continue;
            if (out.items.len > 0) try out.append(allocator, '\n');
            if (card.image_tokens.items.len > 0) {
                var arena: std.heap.ArenaAllocator = .init(allocator);
                defer arena.deinit();
                const expanded = try card.expand_tokens(arena.allocator(), raw);
                try out.appendSlice(allocator, expanded);
            } else {
                try out.appendSlice(allocator, raw);
            }
        }
        return out.toOwnedSlice(allocator);
    }

    /// Replaces image chip tokens in `text` with `[Context #n]` markers and appends the
    /// attached context block referencing each file (`app_tokens.odin:134`).
    fn expand_tokens(
        card: *const AskCard,
        arena: Allocator,
        text: []const u8,
    ) Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var used: [IMAGES_MAX]u32 = undefined;
        var used_len: u32 = 0;
        var starts: [IMAGES_MAX]std.ArrayList(u32) = @splat(.empty);
        var copied: u32 = 0;
        var from: u32 = 0;
        var steps: u32 = 0;
        while (from < text.len and steps <= IMAGES_MAX * 4) : (steps += 1) {
            const range = mention.chip_next(text, from) orelse break;
            from = range.end;
            const tok_idx = card.find_image_token_index(text[range.start..range.end]) orelse
                continue;
            const ref = blk: {
                for (used[0..used_len], 0..) |idx, pos| {
                    if (idx == tok_idx) break :blk pos;
                }
                if (used_len >= IMAGES_MAX) continue;
                const pos = used_len;
                used[pos] = tok_idx;
                used_len += 1;
                break :blk pos;
            };
            try out.appendSlice(arena, text[copied..range.start]);
            try starts[ref].append(arena, @intCast(out.items.len));
            var marker_buf: [32]u8 = undefined;
            const marker = std.mem.print(&marker_buf, "[Context #{d}]", .{ref + 1}) catch
                unreachable;
            try out.appendSlice(arena, marker);
            copied = range.end;
        }
        if (used_len == 0) return text;
        try out.appendSlice(arena, text[copied..]);
        try out.appendSlice(arena, mention.CONTEXT_HEADER);
        var hdr_buf: [32]u8 = undefined;
        const hdr = std.mem.print(&hdr_buf, "context[{d}", .{used_len}) catch unreachable;
        try out.appendSlice(arena, hdr);
        try out.appendSlice(arena, CONTEXT_TABLE ++ "\n");
        for (used[0..used_len], 0..) |tok_idx, ref| {
            const tok = card.image_tokens.items[tok_idx];
            const raw_label = tok.chip[mention.TOK_PAD.len .. tok.chip.len - mention.TOK_END.len];
            const spaced = try std.mem.replaceOwned(u8, arena, raw_label, NBSP, " ");
            var row_buf: [128]u8 = undefined;
            const prefix = std.mem.print(&row_buf, "  {d},{s},{d},", .{
                ref + 1,
                spaced,
                tok.mention.len,
            }) catch unreachable;
            try out.appendSlice(arena, prefix);
            for (starts[ref].items, 0..) |mark, idx| {
                var off_buf: [24]u8 = undefined;
                const off = std.mem.print(&off_buf, "{s}{d}", .{
                    if (idx > 0) " " else "",
                    mark,
                }) catch unreachable;
                try out.appendSlice(arena, off);
            }
            try out.append(arena, '\n');
        }
        for (used[0..used_len], 0..) |tok_idx, ref| {
            const tok = card.image_tokens.items[tok_idx];
            var ref_buf: [32]u8 = undefined;
            const head = std.mem.print(&ref_buf, "ref {d} file ", .{ref + 1}) catch unreachable;
            try out.appendSlice(arena, head);
            try out.appendSlice(arena, tok.path);
            try out.appendSlice(arena, ":\n");
            try out.appendSlice(arena, tok.mention);
            try out.append(arena, '\n');
        }
        return out.items;
    }

    fn find_image_token_index(card: *const AskCard, chip: []const u8) ?u32 {
        for (card.image_tokens.items, 0..) |tok, i| {
            if (std.mem.eql(u8, tok.chip, chip)) return @intCast(i);
        }
        return null;
    }

    /// Inserts `text` at the Other field's caret (with a leading space after non-space) and
    /// clears picked options (`app_ask.odin:258`, `ask_insert`).
    pub fn insert(card: *AskCard, text: []const u8) void {
        if (!card.active() or text.len == 0) return;
        const q = card.questions[card.cur];
        const draft = &card.drafts[card.cur];
        const caret: u32 = @min(card.other_caret, draft.text_len);
        const lead_space = needs_space(draft.text(), caret);
        const need = text.len + @as(usize, @intFromBool(lead_space));
        if (draft.text_len + need > draft.text_bytes.len) return;
        const tail_len = draft.text_len - caret;
        const after: u32 = caret + @as(u32, @intCast(need));
        @memmove(draft.text_bytes[after..][0..tail_len], draft.text_bytes[caret..][0..tail_len]);
        var pos: usize = caret;
        if (lead_space) {
            draft.text_bytes[pos] = ' ';
            pos += 1;
        }
        @memcpy(draft.text_bytes[pos..][0..text.len], text);
        draft.text_len += @intCast(need);
        card.other_caret = after;
        card.other_caret_to = after;
        card.advance_ms = 0;
        ask.typed(q, draft);
    }

    /// Registers a numbered image token ("Image N") linked to `path` and inserts it at the
    /// Other field's caret (`app_ask.odin:248`, `ask_insert_image`).
    pub fn insert_image(card: *AskCard, path: []const u8, cwd: []const u8) Allocator.Error!void {
        const chip = try card.register_image_token(path, cwd) orelse return;
        var with_space: [mention.CHIP_BYTES_MAX + 1]u8 = undefined;
        if (chip.len + 1 > with_space.len) return;
        @memcpy(with_space[0..chip.len], chip);
        with_space[chip.len] = ' ';
        card.insert(with_space[0 .. chip.len + 1]);
    }

    /// Adds a numbered image token into `card.image_tokens` and returns its chip text.
    fn register_image_token(
        card: *AskCard,
        path: []const u8,
        cwd: []const u8,
    ) Allocator.Error!?[]const u8 {
        if (!card.active() or card.image_tokens.items.len >= IMAGES_MAX) return null;
        const arena = card.arena.?.allocator();
        card.images_count += 1;
        var label_buf: [64]u8 = undefined;
        const label = std.mem.print(&label_buf, TEXT_IMAGE, .{card.images_count}) catch unreachable;
        const chip = try arena.print("{s}{s}{s}", .{ mention.TOK_PAD, label, mention.TOK_END });
        const display = relative_to(path, cwd);
        var mention_buf: [mention.INSERT_BYTES_MAX]u8 = undefined;
        const raw_mention = mention.format_path(&mention_buf, display, "", 0);
        const formatted = if (raw_mention) |m| std.mem.trimEnd(u8, m, " ") else display;
        const owned_mention = try arena.dupe(u8, formatted);
        const owned_path = try arena.dupe(u8, path);
        try card.image_tokens.append(arena, .{
            .chip = chip,
            .mention = owned_mention,
            .path = owned_path,
        });
        return chip;
    }

    /// Inserts file mentions or image tokens for newline-separated dropped `paths`
    /// (`app_ask.odin:212`, `ask_attach_paths`).
    pub fn attach_paths(card: *AskCard, paths: []const u8, cwd: []const u8) Allocator.Error!void {
        if (!card.active()) return;
        var lines = std.mem.splitScalar(u8, paths, '\n');
        var count: u32 = 0;
        while (lines.next()) |raw| {
            if (count >= IMAGES_MAX) break;
            const path = std.mem.trim(u8, raw, " \t\r");
            if (path.len == 0) continue;
            count += 1;
            if (Images.path_is_image(path)) {
                try card.insert_image(path, cwd);
            } else {
                const display = relative_to(path, cwd);
                const draft = &card.drafts[card.cur];
                const caret = @min(card.other_caret, draft.text_len);
                var buf: [mention.INSERT_BYTES_MAX]u8 = undefined;
                const formatted = mention.format_path(&buf, display, draft.text(), caret) orelse
                    continue;
                card.insert(formatted);
            }
        }
    }

    /// Saves a pasted clipboard image under `<paste_root>/pastes/<now_ms>/pasted-N.<ext>` and
    /// inserts its numbered image token (`app_ask.odin:226`, `ask_paste_image`).
    pub fn paste_image(
        card: *AskCard,
        io: ?std.Io,
        paste_root: []const u8,
        cwd: []const u8,
        now_ms: i64,
        data: []const u8,
    ) Allocator.Error!bool {
        if (!card.active()) return false;
        const saved = try card.save_pasted_image(io, paste_root, now_ms, data) orelse return false;
        try card.insert_image(saved, cwd);
        return true;
    }

    /// Sniffs and optionally persists a clipboard image, returning its path (in card arena) or
    /// null on invalid image / I/O error (setting `card.notice_bytes` to `attach_unreadable`).
    fn save_pasted_image(
        card: *AskCard,
        io_opt: ?std.Io,
        paste_root: []const u8,
        now_ms: i64,
        data: []const u8,
    ) Allocator.Error!?[]const u8 {
        const ext = sniff_image_ext(data) orelse return null;
        const arena = card.arena.?.allocator();
        const next_num = card.images_count + 1;
        if (io_opt == null or paste_root.len == 0) {
            return try arena.print("pasted-{d}.{s}", .{ next_num, ext });
        }
        const io = io_opt.?;
        const dir_path = try arena.print("{s}/pastes/{d}", .{ paste_root, now_ms });
        const file_path = try arena.print("{s}/pasted-{d}.{s}", .{ dir_path, next_num, ext });
        write_paste_file(io, dir_path, file_path, data) catch {
            card.set_notice(file_path);
            return null;
        };
        return file_path;
    }

    fn set_notice(card: *AskCard, path: []const u8) void {
        var writer: std.Io.Writer = .fixed(&card.notice_bytes);
        writer.print(TEXT_ATTACH_UNREADABLE, .{path}) catch |err| switch (err) {
            error.WriteFailed => {},
        };
        card.notice_len = @intCast(writer.buffered().len);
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

    /// The answer waits for the text of the number field: Enter or the button asked for it, then
    /// the field took its text.
    const NumberSubmit = enum { none, asked, taken };

    /// The shown question can be sent: it has an answer, and no bad text in its number field.
    fn ready(card: *const AskCard) bool {
        const draft = &card.drafts[card.cur];
        if (!ask.answered(card.questions[card.cur], draft)) return false;
        return draft.delegated or !card.number_invalid;
    }

    /// Next question, or the reply after the last; nothing while the shown one is unanswered.
    fn primary(card: *AskCard) ?Outcome {
        card.advance_ms = 0;
        if (!card.ready()) return null;
        const next = card.next_visible(1);
        if (next != card.cur) {
            card.go_to(next);
            return null;
        }
        return .submit;
    }

    fn go_to(card: *AskCard, index: u32) void {
        card.cur = index;
        card.hi = null;
        card.number_field = .none;
        card.number_invalid = false;
        card.number_blank = false;
        card.number_submit = .none;
        card.advance_ms = 0;
        card.body_scroll = 0;
        card.body_scroll_rem = 0;
        card.reveal_row = null;
        card.field_caret_seen = 0;
        card.field_len_seen = 0;
        card.field_scroll_again = false;
        card.body_seen = .{ 0, 0 };
        card.sync_shown();
    }

    /// Option `index` of the shown question: picked or toggled; a radio moves on after a moment.
    fn pick(card: *AskCard, ctx: *Context, index: u32) void {
        card.advance_ms = 0;
        if (ask.toggle(card.questions[card.cur], &card.drafts[card.cur], index)) {
            card.advance_ms = ctx.now_ms + ADVANCE_MS;
            ctx.wake_at(card.advance_ms, @src());
        }
    }

    /// The keys of the card before its elements see them: the Other and Filter fields keep
    /// their own keys except Escape and Tab.
    pub fn take_keys(card: *AskCard, ctx: *Context) ?Outcome {
        assert(card.active());
        card.sync_shown();
        if (!ask.visible(card.questions, card.drafts, card.cur)) {
            const forward = card.next_visible(1);
            card.go_to(if (forward != card.cur) forward else card.next_visible(-1));
        }
        var outcome: ?Outcome = null;
        if (card.advance_ms != 0) {
            if (ctx.now_ms >= card.advance_ms) {
                outcome = card.primary();
            } else ctx.wake_at(card.advance_ms, @src());
        }
        const allow_other = card.questions[card.cur].allow_other;
        if (card.field_focused and !allow_other) {
            card.focus_field = false;
            card.field_focused = false;
        }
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
                if (card.filter_focused) {
                    card.focus_filter = false;
                    card.filter_focused = false;
                } else if (card.number_focused(ctx)) {
                    ctx.focus = .none;
                    if (allow_other) card.focus_field = true;
                    ctx.refresh(@src());
                } else if (card.number_field != .none and !card.collapsed and
                    !card.field_focused)
                {
                    ctx.focus_from_keyboard(card.number_field, @src());
                } else {
                    card.focus_field = !card.field_focused and allow_other;
                }
                continue;
            }
            if (card.field_focused or card.filter_focused) continue;
            if (card.collapsed) continue;
            if (card.number_focused(ctx)) {
                if (key.code == .enter and key.action == .press) card.number_submit = .asked;
                continue;
            }
            if (card.number_field != .none and types_number(key)) {
                ctx.focus = card.number_field;
                card.number_blank = !card.number_invalid;
                continue;
            }
            ctx.handle(event, @src());
            if (outcome != null) continue;
            outcome = card.panel_key(ctx, key);
        }
        return outcome;
    }

    fn number_focused(card: *const AskCard, ctx: *const Context) bool {
        return card.number_field != .none and ctx.focus == card.number_field;
    }

    fn panel_key(card: *AskCard, ctx: *Context, key: Key) ?Outcome {
        const q = card.questions[card.cur];
        const draft = &card.drafts[card.cur];
        const shown = card.shown_slice();
        const shown_count: u32 = @intCast(shown.len);
        const total_opts: u32 = @intCast(q.options.len);
        const rows = shown_count + @intFromBool(q.allow_other);
        if (key.code == .enter) {
            return if (key.action == .press) card.primary() else null;
        }
        if (q.kind == .number) {
            switch (key.code) {
                .up, .right => ask.step(q, draft, 1),
                .down, .left => ask.step(q, draft, -1),
                .page_up => ask.step(q, draft, NUMBER_PAGE_STEPS),
                .page_down => ask.step(q, draft, -NUMBER_PAGE_STEPS),
                .home => draft.number = q.number_min,
                .end => draft.number = q.number_max,
                else => return null,
            }
            draft.delegated = false;
            return null;
        }
        switch (key.code) {
            .codepoint => {
                if (key.action == .repeat) return null;
                if (digit(key.codepoint, rows)) |row| {
                    card.reveal_row = row;
                    if (row == shown_count) {
                        card.hi = total_opts;
                        card.focus_field = true;
                    } else if (q.kind == .rank) {
                        card.hi = shown[row];
                    } else card.pick(ctx, shown[row]);
                } else if (key.codepoint == ' ' and q.kind != .rank) {
                    if (card.hi) |hi| {
                        if (hi < total_opts) _ = ask.toggle(q, draft, hi);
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
        const shown = card.shown_slice();
        const shown_count: u32 = @intCast(shown.len);
        const total_opts: u32 = @intCast(q.options.len);
        const up = key.code == .up;
        var position: ?u32 = null;
        if (card.hi) |hi| {
            if (hi == total_opts and q.allow_other) {
                position = shown_count;
            } else {
                for (shown, 0..) |opt, j| {
                    if (opt == hi) {
                        position = @intCast(j);
                        break;
                    }
                }
            }
        }
        if (q.kind == .rank and key.mods.alt) {
            const at = position orelse return;
            if (at >= shown_count) return;
            const to = if (up) at -| 1 else @min(at + 1, shown_count - 1);
            ask.move(draft, at, to);
            card.sync_shown();
            return;
        }
        if (position == null) {
            for (shown, 0..) |opt, j| {
                if (ask.is_picked(draft, opt)) {
                    position = @intCast(j);
                    break;
                }
            }
        }
        const next: u32 = if (position) |at|
            (if (up) at + rows - 1 else at + 1) % rows
        else if (up) rows - 1 else 0;
        card.reveal_row = next;
        if (next == shown_count) {
            card.hi = total_opts;
            card.focus_field = true;
            return;
        }
        card.hi = shown[next];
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
        card.sync_shown();
        var q = card.questions[card.cur];
        const cells = ctx.metrics.unit == .cell;
        const scale: f32 = if (cells) 1 else ctx.metrics.line / 20;
        const char_width = ctx.text_size(.ui, "x").width;
        const default_width = @min(
            char_width * WIDTH_CHARS,
            ctx.metrics.size.width - 2 * char_width,
        );
        const width = blk: {
            if (!cells) {
                if (ctx.find_tag("composer_area")) |area_id| {
                    if (ctx.box_of(area_id)) |box| {
                        const pad: f32 = @floatFromInt(ctx.metrics.space(.md) * 2 +
                            ctx.metrics.border(.thin) * 2);
                        if (box.width > pad + 1) break :blk box.width - pad;
                    }
                }
            }
            break :blk default_width;
        };
        const card_id = try ctx.make_id(@src(), .{ .text = request_id });
        var card_tree = elements.open(ctx);
        const card_box = try card_tree.begin_free(ctx, div().with_id(card_id).tag("ask_card")
            .flex_col().w(.{ .fixed = width }).gap(.sm).overflow_x_hidden());
        try card.draw_header(ctx, q);
        if (card.collapsed) {
            card_box.end(ctx);
            return null;
        }
        // A click on a dot of the header moves to its question.
        q = card.questions[card.cur];
        const shown = card.cur;
        const head_rule = titan.components.Rule.hairline(ctx);
        if (head_rule > 0) try titan.components.Rule.put_h(ctx, @src(), head_rule);
        const share_cap = body_height_cap(ctx, scale, cells);
        const q_cap = question_height_cap(ctx, share_cap, scale, cells);
        const q_full = estimate_text_height(ctx, .ui, q.question, width);
        const q_h = @min(q_full, q_cap);
        const pv = ask.preview_opt(q, &card.drafts[card.cur], card.hi);
        const arena = card.arena.?.allocator();
        const other_hi = card.hi == @as(u32, @intCast(q.options.len));
        if (q.allow_other and (card.field_focused or other_hi)) {
            const events = ctx.frame_events();
            assert(events.len <= ctx.options.events_max);
            for (events) |*event| {
                if (event.handled) continue;
                switch (event.data) {
                    .drop => |drop| switch (drop.source) {
                        .pointer, .file_picker => {
                            try card.attach_paths(ctx.event_text(drop.path), sources.cwd);
                            ctx.handle(event, @src());
                            ctx.refresh(@src());
                        },
                        .clipboard_image, .clipboard_file => {},
                    },
                    else => {},
                }
            }
        }
        const pv_md = try ask.preview_markdown(arena, q, pv);
        const layout = card.measure_body(ctx, q, width, q_h, pv_md, scale, cells);
        const body_col_id = try ctx.make_id(@src(), .{ .number = card.cur });
        const actual_h = if (ctx.box_of(body_col_id)) |box| box.height else 0;
        // A short list draws all its rows, so its last box is its height, not an estimate.
        const short = !cells and pv_md.len == 0 and layout.row_count <= ROWS_SHOWN;
        const content_h = if (short and actual_h > 0)
            actual_h
        else
            @max(layout.content_h, actual_h);
        const rows_h = layout.rows_height(content_h, pv_md.len > 0);
        const wrap_id = try ctx.make_id(@src(), .{ .number = card.cur });
        const body_cap = if (cells) share_cap else rows_height_cap(
            ctx,
            card_id,
            wrap_id,
            share_cap,
            @min(rows_h, BODY_POINTS_MAX * scale),
        );
        const body_seen: [2]f32 = .{ layout.content_h, body_cap };
        if (!std.mem.eql(f32, &card.body_seen, &body_seen)) {
            card.body_seen = body_seen;
            // The boxes that give the height come from the last build: this build has the old
            // ones, so it must not reach the screen.
            ctx.redo_frame(@src());
        }
        const scrolls = content_h > body_cap;
        const view_h = if (scrolls) body_cap else content_h;
        const max_scroll = @max(0, content_h - view_h);
        const gap: f32 = @floatFromInt(ctx.metrics.space(.sm));
        if (scrolls) {
            card.body_scroll = std.math.clamp(card.body_scroll, 0, max_scroll);
            if (card.reveal_row) |row| {
                if (row < layout.row_count) {
                    const top = layout.row_tops[row];
                    const bottom = top + layout.row_heights[row] + gap;
                    const before = card.body_scroll;
                    card.body_scroll = scroll_into_view(
                        card.body_scroll,
                        top - gap,
                        bottom,
                        body_cap,
                        max_scroll,
                    );
                    if (card.body_scroll != before) ctx.refresh(@src());
                }
                card.reveal_row = null;
            }
        } else {
            card.body_scroll = 0;
            card.body_scroll_rem = 0;
            card.reveal_row = null;
        }
        // Keep one wrapper tree across scroll transitions so the Other field keeps its id
        // and focus as typed text grows past `body_cap`.
        var wrap_tree = elements.open(ctx);
        const wrap = try wrap_tree.begin_free(ctx, div().with_id(wrap_id).tag("ask_body_wrap")
            .flex_col().w(.{ .fixed = width }).h(if (scrolls) .{ .fixed = view_h } else .fit));
        const body_id = try ctx.make_id(@src(), .{ .number = card.cur });
        const body_clip = try open_scroll_clip(
            ctx,
            body_id,
            body_col_id,
            "ask_body",
            width,
            if (scrolls) .{ .fixed = view_h } else .fit,
            scrolls,
            card.body_scroll,
        );
        var outcome = try card.draw_body(
            ctx,
            q,
            width,
            q_full,
            q_h,
            pv_md,
            scale,
            cells,
            sources,
            &layout,
            if (scrolls) card.body_scroll else 0,
            if (scrolls and !short)
                card.body_scroll + body_cap
            else
                @max(layout.content_h, content_h) + 1,
        );
        close_scroll_clip(ctx, body_clip);
        if (scrolls) {
            ctx.record_scroll(.{
                .id = body_clip.clip_id,
                // `wheel_scroll_box` routes the wheel; this entry only tells what a scroll shows.
                .wheel_id = .none,
                .can_up = card.body_scroll > 0,
                .can_down = card.body_scroll < max_scroll,
            });
            if (wheel_scroll_box(
                ctx,
                @src(),
                body_id,
                &card.body_scroll,
                &card.body_scroll_rem,
                max_scroll,
            )) ctx.refresh(@src());
            if (q.allow_other and card.field_focused) {
                const draft = &card.drafts[card.cur];
                const changed = card.other_caret != card.field_caret_seen or
                    draft.text_len != card.field_len_seen;
                if (changed or card.field_scroll_again) {
                    card.field_scroll_again = changed;
                    card.field_caret_seen = card.other_caret;
                    card.field_len_seen = draft.text_len;
                    const text_w = layouts_text_w(width, scale, cells);
                    const ln = caret_line_of(ctx, draft.text(), card.other_caret, text_w);
                    const other_top = blk: {
                        const col_box = ctx.box_of(body_col_id) orelse break :blk layout.other_top;
                        const other_box = ctx.box_of(card.other_id) orelse
                            break :blk layout.other_top;
                        break :blk @max(layout.other_top, other_box.y - col_box.y);
                    };
                    const caret_top = other_top +
                        @as(f32, @floatFromInt(ln)) * ctx.metrics.line;
                    const before = card.body_scroll;
                    card.body_scroll = scroll_into_view(
                        card.body_scroll,
                        caret_top - gap,
                        caret_top + 2 * ctx.metrics.line + 2 * gap,
                        body_cap,
                        max_scroll,
                    );
                    if (card.body_scroll != before) ctx.refresh(@src());
                }
            }
            try draw_fades(ctx, card.body_scroll, body_cap, content_h, width, scale, cells);
        }
        wrap.end(ctx);
        if (try card.draw_footer(ctx, q, width)) |footer| outcome = footer;
        // This frame has the body of the question that an answer or a button left.
        if (card.cur != shown) ctx.refresh(@src());
        card_box.end(ctx);
        return outcome;
    }

    fn draw_body(
        card: *AskCard,
        ctx: *Context,
        q: ask.Question,
        width: f32,
        q_full: f32,
        q_h: f32,
        pv_md: []const u8,
        scale: f32,
        cells: bool,
        sources: *Sources,
        layout: *const BodyLayout,
        vis_top: f32,
        vis_bot: f32,
    ) Error!?Outcome {
        var body_tree = elements.open(ctx);
        const body = try body_tree.begin_free(ctx, div().at(@src()).flex_col()
            .w(.{ .fixed = width }).gap(.sm));
        if (q_full > q_h + 0.5) {
            var wrap_tree = elements.open(ctx);
            const wrap = try wrap_tree.begin_free(ctx, div().key(card.cur).tag("ask_q_wrap")
                .flex_col().w(.{ .fixed = width }).h(.{ .fixed = q_h }));
            const q_view = try titan.ScrollArea.begin(ctx, @src(), .{
                .key = .{ .number = card.cur },
                .tag = "ask_q",
                .width = .{ .fixed = width },
                .height = .{ .fixed = q_h },
                .content_size = .{
                    .width = @max(1, width - titan.ScrollArea.bar_thickness(ctx)),
                    .height = q_full,
                },
            });
            _ = try titan.label(ctx, @src(), q.question, .{
                .tag = "ask_question",
                .role = .bold,
                .color = .strong,
                .wrap = .words,
            });
            titan.ScrollArea.end(ctx);
            try draw_fades(ctx, q_view.offset.y, q_h, q_full, width, scale, cells);
            wrap.end(ctx);
        } else {
            _ = try titan.label(ctx, @src(), q.question, .{
                .tag = "ask_question",
                .role = .bold,
                .color = .strong,
                .wrap = .words,
            });
        }
        const note = card.notes[card.cur];
        if (note.len > 0) {
            const tokens = titan.themes.tokens_of(&ctx.options.theme);
            var why_tree = elements.open(ctx);
            try why_tree.lower(ctx, div().at(@src()).tag("ask_why").flex_row().w(.grow)
                .bg(.bubble).fill_override(tokens.surface_2).rounded(.inner).overflow_x_hidden()
                .child(if (!cells)
                    titan.components.SubagentEventCard.accent_strip(tokens.border_focus)
                else
                    .none)
                .child(div().flex_col().w(.grow).p(.sm)
                .child(elements.text(note).text_color(.muted).wrap(.words))));
            why_tree.close();
        }
        try card.draw_refs(ctx, q, width, sources);
        try card.draw_related(ctx, width, sources);
        if (q.options.len >= ask.FILTER_AT and q.kind != .rank) {
            try card.draw_filter(ctx);
            card.sync_shown();
        }
        const number_outcome = if (q.kind == .number)
            try card.draw_number(ctx, q, width)
        else
            null;
        const outcome = try card.draw_options(
            ctx,
            q,
            width,
            scale,
            cells,
            sources,
            layout,
            vis_top,
            vis_bot,
        );
        if (card.notice_len > 0) {
            if (!cells) {
                const tokens = titan.themes.tokens_of(&ctx.options.theme);
                var ntree = elements.open(ctx);
                defer ntree.close();
                try ntree.lower(ctx, div().at(@src()).tag("ask_notice").w(.grow).px(.md).py(.xs)
                    .rounded(.inner).bg(.hover).fill_override(tokens.badge_danger_bg)
                    .border(.thin).border_color(.danger).border_override(tokens.badge_danger_border)
                    .overlay_border()
                    .child(elements.text(card.notice()).text_role(.small).text_color(.danger)
                    .wrap(.words)));
            } else {
                _ = try titan.label(ctx, @src(), card.notice(), .{
                    .tag = "ask_notice",
                    .role = .small,
                    .color = .danger,
                    .wrap = .words,
                });
            }
        }
        if (pv_md.len > 0) try draw_preview(ctx, pv_md);
        body.end(ctx);
        return number_outcome orelse outcome;
    }

    const BodyLayout = struct {
        content_h: f32 = 0,
        row_tops: [ask.OPTIONS_MAX + 1]f32 = @splat(0),
        row_heights: [ask.OPTIONS_MAX + 1]f32 = @splat(0),
        row_count: u32 = 0,
        other_top: f32 = 0,

        /// The height that shows the first `ROWS_SHOWN` rows; 0 with no rows.
        fn rows_height(layout: *const BodyLayout, content_h: f32, has_preview: bool) f32 {
            const rows = @min(layout.row_count, ROWS_SHOWN);
            if (rows == 0) return 0;
            if (rows == layout.row_count and !has_preview) return content_h;
            return layout.row_tops[rows - 1] + layout.row_heights[rows - 1];
        }
    };

    fn measure_body(
        card: *const AskCard,
        ctx: *const Context,
        q: ask.Question,
        width: f32,
        q_h: f32,
        pv_md: []const u8,
        scale: f32,
        cells: bool,
    ) BodyLayout {
        var layout: BodyLayout = .{};
        const line_h = ctx.metrics.line;
        const gap: f32 = @floatFromInt(ctx.metrics.space(.sm));
        var h: f32 = q_h + gap;
        if (card.notes[card.cur].len > 0) {
            h += estimate_text_height(ctx, .ui, card.notes[card.cur], width) + line_h + gap;
        }
        h += line_h + gap; // refs + Related row
        if (card.related_open and card.related_for == card.cur) {
            h += @as(f32, @floatFromInt(@max(card.related.len, 1))) * line_h + gap;
        }
        if (q.options.len >= ask.FILTER_AT and q.kind != .rank) h += line_h * 1.6 + gap;
        if (q.kind == .number) {
            h += line_h * 2.6 + 2 * gap;
            if (q.presets.len > 0) h += line_h * 1.6 + gap;
        }
        const shown = card.shown_slice();
        const text_w = layouts_text_w(width, scale, cells);
        const opt_inset = if (cells) 0 else ctx.metrics.gap(.menu_hover_inset);
        const opt_gap = if (cells) 0 else ctx.metrics.gap(.menu_row_gap);
        const sep_h = titan.components.Rule.hairline(ctx);
        const row_sep = if (sep_h > 0) opt_gap * 2 + sep_h else opt_gap;
        const has_options = shown.len > 0 or q.allow_other;
        if (has_options) h += opt_inset;
        var prev_sec: []const u8 = "";
        for (shown, 0..) |opt_idx, pos| {
            if (pos > 0) h += row_sep;
            const opt = q.options[opt_idx];
            const new_section = q.kind != .rank and opt.section.len > 0 and
                !std.mem.eql(u8, opt.section, prev_sec);
            const sec_h: f32 = if (new_section) line_h + opt_gap else 0;
            prev_sec = opt.section;
            const row_layout = measure_option_row(ctx, opt, text_w, scale, cells);
            const total_row_h = sec_h + row_layout.height;
            if (layout.row_count < layout.row_tops.len) {
                layout.row_tops[layout.row_count] = h;
                layout.row_heights[layout.row_count] = total_row_h;
                layout.row_count += 1;
            }
            h += total_row_h;
        }
        if (q.allow_other) {
            if (shown.len > 0) h += row_sep;
            const other_lines = field_lines(ctx, card.drafts[card.cur].text(), text_w);
            const extra_line: u32 = if (other_lines > 1) 1 else 0;
            const other_h = @as(f32, @floatFromInt(other_lines + extra_line)) * line_h + 3 * gap;
            layout.other_top = h;
            if (layout.row_count < layout.row_tops.len) {
                layout.row_tops[layout.row_count] = h;
                layout.row_heights[layout.row_count] = other_h;
                layout.row_count += 1;
            }
            h += other_h;
        }
        if (has_options) h += opt_inset;
        if (pv_md.len > 0) {
            h += estimate_text_height(ctx, .mono, pv_md, width) + line_h + gap;
        }
        layout.content_h = h + gap;
        return layout;
    }

    /// The title (or `title · question` when collapsed), question dots, and fold chevron.
    fn draw_header(card: *AskCard, ctx: *Context, q: ask.Question) Error!void {
        const title = if (q.header.len > 0) q.header else TEXT_QUESTION;
        const head = titan.components.SectionHeader.new(title).compact(true).tag("ask_head");
        try head.begin(ctx, @src());
        const head_id = ctx.scope.getLast();
        var dot_clicked = false;
        if (card.collapsed) {
            var one_buf: [256]u8 = undefined;
            var ow: std.Io.Writer = .fixed(&one_buf);
            ask.write_one_line(&ow, q.question) catch |err| switch (err) {
                error.WriteFailed => {},
            };
            var plain_buf: [256]u8 = undefined;
            const summary = ask.plain_slice(ow.buffered(), &plain_buf);
            if (summary.len > 0) {
                var text_buf: [plain_buf.len + " · ".len]u8 = undefined;
                const text = std.mem.print(&text_buf, " · {s}", .{summary}) catch unreachable;
                try titan.components.CutLabel.show(ctx, @src(), text, .{
                    .tag = "ask_collapsed_summary",
                    .role = .small,
                    .color = .muted,
                });
            }
        }
        if (card.questions.len > 1) {
            var step_bytes: [64]u8 = undefined;
            const step = std.mem.print(&step_bytes, TEXT_OF, .{
                card.cur + 1,
                card.questions.len,
            }) catch unreachable;
            _ = try titan.label(ctx, @src(), step, .{
                .tag = "ask_step",
                .role = .small,
                .color = .muted,
                .wrap = .none,
            });
            for (0..card.questions.len) |index| {
                const shown = ask.visible(card.questions, card.drafts, index);
                const answered = index < card.cur and shown;
                const color: titan.command.ColorToken = if (index == card.cur)
                    .accent_text
                else if (answered)
                    .success
                else if (shown) .faint_text else .faint;
                const dot = try titan.label(ctx, @src(), "●", .{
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
                try titan.Tooltip.new(dot).text(tip).side(.above).show(ctx);
                const target = ctx.target_of(dot) orelse continue;
                if (shown and titan.element.clicked(ctx, @src(), target)) {
                    card.go_to(@intCast(index));
                    dot_clicked = true;
                }
            }
        }
        try titan.components.Chevron.put(ctx, @src(), !card.collapsed, .{ .tag = "ask_fold" });
        var fold_clicked = false;
        const fold_target = if (ctx.find_tag("ask_fold")) |id| ctx.target_of(id) else null;
        if (fold_target) |target| {
            if (titan.element.clicked(ctx, @src(), target)) {
                card.collapsed = !card.collapsed;
                ctx.refresh(@src());
                fold_clicked = true;
            }
        }
        if (!dot_clicked and !fold_clicked) {
            if (ctx.target_of(head_id)) |target| {
                if (titan.element.clicked(ctx, @src(), target)) {
                    card.collapsed = !card.collapsed;
                    ctx.refresh(@src());
                }
            }
        }
        try head.end(ctx);
    }

    /// Filter input for questions with `>= ask.FILTER_AT` options (`app_ask.odin:800`).
    fn draw_filter(card: *AskCard, ctx: *Context) Error!void {
        const filter_row = try ctx.make_id(@src(), .none);
        var row_tree = elements.open(ctx);
        const row = try row_tree.begin_free(ctx, div().with_id(filter_row).tag("ask_filter_row")
            .w(.grow).px(.sm).py(.xs).gap(.xs).items_center().border(.thin)
            .border_color(if (card.filter_focused) .focus else .border).rounded(.inner)
            .child(elements.text(titan.command.Icon.oct_search.glyph()).icon(.oct_search)
            .text_color(.faint_text).whitespace_nowrap()));
        var buffer: titan.TextField.TextBuffer = .{
            .bytes = &card.filter_bytes,
            .len = card.filter_len,
        };
        const pressed = box_pressed(ctx, filter_row);
        const want_focus: ?bool = if (card.focus_filter) |f| f else if (pressed) true else null;
        const typed = try titan.TextField.new(.none).value(&buffer)
            .tag("ask_filter")
            .enter(.submit)
            .focus(want_focus)
            .placeholder(TEXT_FILTER)
            .embedded(true)
            .show(ctx, @src());
        row.end(ctx);
        card.focus_filter = null;
        card.filter_len = buffer.len;
        card.filter_focused = typed.focused;
        if (typed.changed) ctx.refresh(@src());
        if (typed.submitted) {
            card.focus_filter = false;
            card.filter_focused = false;
            ctx.refresh(@src());
        }
    }

    /// A number question: the control of its input mode, its unit, its quick picks and its
    /// bounds. The step buttons go with the slider; a field alone takes the typed value.
    fn draw_number(card: *AskCard, ctx: *Context, q: ask.Question, width: f32) Error!?Outcome {
        const draft = &card.drafts[card.cur];
        var number_tree = elements.open(ctx);
        const number = try number_tree.begin_free(ctx, div().at(@src()).tag("ask_number_box")
            .flex_col().gap(.sm));
        const limit = NumberInput.value_abs_max;
        const low = std.math.clamp(q.number_min, -limit, limit);
        const high = std.math.clamp(q.number_max, -limit, limit);
        if (low < high) {
            const cells = ctx.metrics.unit == .cell;
            const scale: f32 = if (cells) 1 else ctx.metrics.line / 20;
            const unit_width = ctx.text_size(.small, q.unit).width;
            const slider_width = if (cells) NUMBER_SLIDER_COLUMNS else std.math.clamp(
                width - unit_width - NUMBER_REST_POINTS * scale,
                NUMBER_SLIDER_POINTS_MIN * scale,
                NUMBER_SLIDER_POINTS_MAX * scale,
            );
            var input = NumberInput.new(.{ .number = card.cur }).value(&draft.number)
                .min(low).max(high)
                .step(if (std.math.isFinite(q.number_step)) q.number_step else 1)
                .decimals(number_decimals(q))
                .suffix(q.unit)
                .presets(q.presets)
                .label(if (q.header.len > 0) q.header else TEXT_NUMBER)
                .tag("ask_number")
                .slider_width(.{ .fixed = slider_width });
            input = switch (q.input) {
                .slider => input.mode(.slider),
                .input => input.mode(.input).steppers(false).width(.{
                    .fixed = if (cells) NUMBER_FIELD_COLUMNS else NUMBER_FIELD_POINTS * scale,
                }),
                .both => input.mode(.both),
            };
            if (card.number_blank) {
                // The key that took the focus starts a new number.
                card.number_blank = false;
                input = input.codec(.{ .print = print_blank, .parse = parse_plain });
                ctx.redo_frame(@src());
            }
            const first_data = ctx.data.items.len;
            if (try input.show(ctx, @src())) {
                draft.delegated = false;
                ctx.refresh(@src());
            }
            card.number_field = ctx.find_tag("ask_number.field") orelse .none;
            const number_id = ctx.find_tag("ask_number") orelse .none;
            card.number_invalid = for (ctx.data.items[first_data..]) |item| {
                if (item.id == number_id) break item.states.invalid;
            } else false;
        }
        var min_buf: [NUMBER_BYTES_MAX]u8 = undefined;
        var min_w: std.Io.Writer = .fixed(&min_buf);
        const min_s = if (ask.number_text(&min_w, q, q.number_min)) min_w.buffered() else |_| "";
        var max_buf: [NUMBER_BYTES_MAX]u8 = undefined;
        var max_w: std.Io.Writer = .fixed(&max_buf);
        const max_s = if (ask.number_text(&max_w, q, q.number_max)) max_w.buffered() else |_| "";
        var rng_buf: [NUMBER_BYTES_MAX * 2 + 8]u8 = undefined;
        const range = std.mem.print(&rng_buf, "{s} – {s}", .{ min_s, max_s }) catch "";
        if (range.len > 0) {
            _ = try titan.label(ctx, @src(), range, .{
                .tag = "ask_number_range",
                .role = .small,
                .color = if (card.number_invalid) .danger else .muted,
                .wrap = .none,
            });
        }
        number.end(ctx);
        switch (card.number_submit) {
            .none => return null,
            .asked => {
                // The field took its text in this frame; the next one shows whether it is valid.
                card.number_submit = .taken;
                ctx.refresh(@src());
                return null;
            },
            .taken => {
                card.number_submit = .none;
                return card.primary();
            },
        }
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
        var refs_tree = elements.open(ctx);
        const refs = try refs_tree.begin_free(ctx, div().at(@src()).tag("ask_refs").flex_col()
            .gap(.xs));
        var line: u32 = 0;
        var row = try chip_row(ctx, line);
        var x: f32 = 0;
        for (q.refs, 0..) |ref, index| {
            var label_bytes: [LABEL_BYTES_MAX]u8 = undefined;
            var tip_bytes: [TIP_BYTES_MAX]u8 = undefined;
            const chip = try card.chip_of(sources, ref, &label_bytes, &tip_bytes);
            const chip_width = @min(chip_width_of(ctx, chip.label), chip_max, width);
            if (x > 0 and x + chip_width > width) {
                row.end(ctx);
                line += 1;
                row = try chip_row(ctx, line);
                x = 0;
            }
            try draw_chip(ctx, chip, @intCast(index), chip_max, sources);
            x += chip_width + gap;
        }
        const related_width = chip_width_of(ctx, TEXT_RELATED);
        if (x > 0 and x + related_width > width) {
            row.end(ctx);
            line += 1;
            row = try chip_row(ctx, line);
        }
        const open = card.related_open and card.related_for == card.cur;
        // A label with an icon draws only the icon, so the word is a label of its own.
        const ink: titan.command.ColorToken = if (open) .strong else .muted;
        var button_tree = elements.open(ctx);
        // The icon's text is what a terminal draws in its place.
        const search = elements.text("⌕").text_role(.small).text_color(.muted)
            .whitespace_nowrap().icon(.search).icon_size(.medium);
        const word = elements.text(TEXT_RELATED).text_role(.small).text_color(ink)
            .whitespace_nowrap();
        const button = try ctx.make_id(@src(), .none);
        // reference: src/gui/app_ask_refs.odin:229 and 239-240: 6 px, the 14 px icon,
        // 5 px, the label, 8 px.
        try button_tree.lower(ctx, div().with_id(button).tag("ask_related").pl(.toolbar_pad)
            .pr(.md).py(.xs).gap(.picker_tail).items_center().bg(if (open) .raised else .none)
            .rounded(.inner).child(search).child(word));
        button_tree.close();
        try titan.Tooltip.new(button).text(TEXT_RELATED_TIP).side(.above).show(ctx);
        if (ctx.target_of(button)) |target| {
            if (titan.element.clicked(ctx, @src(), target)) {
                if (open) {
                    card.related_open = false;
                } else {
                    try card.related_run(q, sources);
                    card.related_open = true;
                }
            }
        }
        row.end(ctx);
        refs.end(ctx);
    }

    /// One row of the flowed ref chips; `line` keys it among the rows of the refs column.
    fn chip_row(ctx: *Context, line: u32) Error!elements.Tree {
        var tree = elements.open(ctx);
        return tree.begin_free(ctx, div().key(line).gap(.xs).items_center());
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

    /// The Related list while it is open: click jumps to the hit, cut snippets show a tooltip.
    /// reference: src/gui/app_ask_refs.odin:273 (`ask_related_list`)
    fn draw_related(
        card: *AskCard,
        ctx: *Context,
        width: f32,
        sources: *Sources,
    ) Error!void {
        if (!card.related_open or card.related_for != card.cur) return;
        if (card.related.len == 0) {
            _ = try titan.label(ctx, @src(), TEXT_RELATED_NONE, .{
                .tag = "ask_related_none",
                .role = .small,
                .color = .faint_text,
                .wrap = .none,
            });
            return;
        }
        const char_w = ctx.text_size(.small, "x").width;
        for (card.related, 0..) |hit, index| {
            const key: titan.id.Key = .{ .number = index };
            const hit_id = try ctx.make_id(@src(), key);
            const hot = if (ctx.target_of(hit_id)) |target| ctx.hovered(target) else false;
            var who_bytes: [LABEL_BYTES_MAX]u8 = undefined;
            const who = who_text(sources.timeline.row(hit.row), sources, &who_bytes);
            var hit_tree = elements.open(ctx);
            try hit_tree.lower(ctx, div().with_id(hit_id).tag("ask_related_hit").w(.grow)
                .px(.sm).gap(.sm).items_center().bg(if (hot) .hover else .none)
                .rounded(.inner).overflow_x_hidden()
                .child(elements.text(who).text_role(.small).text_color(.muted).whitespace_nowrap())
                .child(elements.text(hit.snippet).text_role(.small)
                .text_color(if (hot) .strong else .text).whitespace_nowrap()));
            hit_tree.close();
            const who_w = ctx.text_size(.small, who).width + 5 * char_w;
            const snippet_room = @max(0, width - who_w - 2 * char_w);
            if (ctx.text_size(.small, hit.snippet).width > snippet_room) {
                try titan.Tooltip.new(hit_id).text(hit.snippet).side(.above).show(ctx);
            }
            if (ctx.target_of(hit_id)) |target| {
                if (titan.element.clicked(ctx, @src(), target)) sources.goto = hit;
            }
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

    /// Looks up or queues a bounded line excerpt for a file ref (`path:line`).
    /// reference: src/gui/app_ask_refs.odin:168-191 (ask_ref_text)
    pub fn ref_text(
        card: *AskCard,
        gpa: Allocator,
        ref_file: []const u8,
        path: []const u8,
        target_line: u32,
    ) Allocator.Error![]const u8 {
        if (target_line == 0 or ref_file.len == 0 or path.len == 0) return "";
        if (card.excerpts.get(ref_file)) |entry| {
            return if (entry.state == .ready) entry.text else "";
        }
        if (card.excerpts.count() >= EXCERPTS_MAX) return "";
        if (card.arena == null) card.arena = .init(gpa);
        const arena = card.arena.?.allocator();
        const key_copy = try arena.dupe(u8, ref_file);
        const path_copy = try arena.dupe(u8, path);
        try card.excerpts.put(arena, key_copy, .{
            .state = .wanted,
            .path = path_copy,
            .target_line = target_line,
            .text = "",
        });
        return "";
    }

    /// Returns the next wanted file ref excerpt request (marking it asked), or null when none.
    pub fn take_excerpt_request(card: *AskCard) ?ExcerptRequest {
        var it = card.excerpts.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.state != .wanted) continue;
            entry.value_ptr.state = .asked;
            const at = entry.value_ptr.target_line;
            const start_line = if (at > ASK_EXCERPT_LINES) at - ASK_EXCERPT_LINES else 1;
            const end_line = at +| ASK_EXCERPT_LINES;
            return .{
                .key = entry.key_ptr.*,
                .path = entry.value_ptr.path,
                .start_line = start_line,
                .end_line = end_line,
                .target_line = at,
            };
        }
        return null;
    }

    /// Stores a formatted bounded excerpt from an `fs/read` reply for `key`.
    pub fn receive_excerpt(
        card: *AskCard,
        gpa: Allocator,
        key: []const u8,
        content: []const u8,
        first_line: u32,
        target_line: u32,
    ) Allocator.Error!void {
        if (card.arena == null) card.arena = .init(gpa);
        const arena = card.arena.?.allocator();
        var buf: [EXCERPT_BYTES_MAX]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        format_excerpt(&writer, content, first_line, target_line) catch |err| switch (err) {
            error.WriteFailed => {},
        };
        const trimmed = std.mem.trimEnd(u8, writer.buffered(), " \t\r\n\x0b\x0c");
        const text_copy = try arena.dupe(u8, trimmed);
        if (card.excerpts.getPtr(key)) |entry| {
            entry.state = .ready;
            entry.text = text_copy;
        } else if (card.excerpts.count() < EXCERPTS_MAX) {
            const key_copy = try arena.dupe(u8, key);
            try card.excerpts.put(arena, key_copy, .{
                .state = .ready,
                .path = "",
                .target_line = target_line,
                .text = text_copy,
            });
        }
    }

    /// Marks an asked excerpt unavailable so it is not re-requested for this card.
    pub fn refuse_excerpt(card: *AskCard, key: []const u8) void {
        if (card.excerpts.getPtr(key)) |entry| {
            entry.state = .ready;
            entry.text = "";
        }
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
        var excerpt: []const u8 = "";
        if (ref.quote.len > 0) {
            const hit = try card.quote_hit(sources, ref.quote);
            chip = .{ .kind = .quote, .ok = hit != null, .label = "", .tip = "", .hit = hit };
            if (hit) |found| who = who_text(sources.timeline.row(found.row), sources, &who_bytes);
        } else if (ref.file.len > 0) {
            const target = SourceTarget.parse(ref.file) orelse SourceTarget{ .path = ref.file };
            const ok = try sources.paths.exists(sources.gpa, sources.session, target.path);
            chip = .{ .kind = .file, .ok = ok, .label = "", .tip = "", .target = target };
            if (ok) if (target.line) |line| {
                excerpt = try card.ref_text(sources.gpa, ref.file, target.path, line);
            };
        } else {
            const ok = try sources.paths.exists(sources.gpa, sources.session, ref.image);
            chip = .{ .kind = .image, .ok = ok, .label = "", .tip = "", .target = .{
                .path = ref.image,
            } };
        }
        // A text past its buffer is cut there.
        chip_texts(&label, &tip, ref, chip, who, excerpt) catch |err| switch (err) {
            error.WriteFailed => {},
        };
        chip.label = label.buffered();
        chip.tip = tip.buffered();
        return chip;
    }

    /// The box of options (with section headers), then the Other row with its growing field.
    fn draw_options(
        card: *AskCard,
        ctx: *Context,
        q: ask.Question,
        width: f32,
        scale: f32,
        cells: bool,
        sources: *Sources,
        layout: *const BodyLayout,
        vis_top: f32,
        vis_bot: f32,
    ) Error!?Outcome {
        const shown = card.shown_slice();
        const shown_count: u32 = @intCast(shown.len);
        const rows = shown_count + @intFromBool(q.allow_other);
        if (rows == 0) return null;
        const text_w = layouts_text_w(width, scale, cells);
        var options_tree = elements.open(ctx);
        const options_box = try options_tree.begin_free(ctx, div().at(@src()).tag("ask_options")
            .flex_col().w(.grow).p(.menu_hover_inset).gap(.menu_row_gap).bg(.input)
            .border(.thin).rounded(.inner).overlay_border());
        const sep_h = titan.components.Rule.hairline(ctx);
        var prev_sec: []const u8 = "";
        for (shown, 0..) |index, position| {
            const opt = q.options[index];
            const new_section = q.kind != .rank and opt.section.len > 0 and
                !std.mem.eql(u8, opt.section, prev_sec);
            prev_sec = opt.section;
            if (position > 0 and sep_h > 0) {
                const sep_id = try ctx.make_id(@src(), .{ .number = index });
                var sep_tree = elements.open(ctx);
                try sep_tree.lower(ctx, titan.components.Rule.h(sep_h).with_id(sep_id));
                sep_tree.close();
            }
            if (position < layout.row_count) {
                const top = layout.row_tops[position];
                const rh = layout.row_heights[position];
                if (top + rh <= vis_top + 0.5 or top >= vis_bot - 0.5) {
                    var spacer_tree = elements.open(ctx);
                    try spacer_tree.lower(ctx, div().key(index).w(.grow).h(.{ .fixed = rh }));
                    spacer_tree.close();
                    continue;
                }
            }
            if (new_section) {
                var section_tree = elements.open(ctx);
                try section_tree.lower(ctx, div().key(index).tag("ask_section").w(.grow)
                    .px(.md).py(.xs).child(elements.text(opt.section).text_role(.small)
                    .text_color(.faint_text).whitespace_nowrap()));
                section_tree.close();
            }
            try card.draw_option(ctx, q, @intCast(position), index, text_w, scale, cells, sources);
        }
        var outcome: ?Outcome = null;
        if (q.allow_other) {
            if (shown.len > 0 and sep_h > 0) {
                try titan.components.Rule.put_h(ctx, @src(), sep_h);
            }
            outcome = try card.draw_other(ctx, q, shown_count, text_w, sources);
        }
        options_box.end(ctx);
        return outcome;
    }

    fn draw_option(
        card: *AskCard,
        ctx: *Context,
        q: ask.Question,
        position: u32,
        index: u32,
        text_w: f32,
        scale: f32,
        cells: bool,
        sources: *Sources,
    ) Error!void {
        const draft = &card.drafts[card.cur];
        const option = q.options[index];
        const on = ask.is_picked(draft, index);
        const keyed = card.hi == index;
        const row_key: titan.id.Key = .{ .number = index };
        const row_id = try ctx.make_id(@src(), row_key);
        const hot = if (ctx.target_of(row_id)) |target| ctx.hovered(target) else false;
        const hint = if (position < DIGITS.len)
            DIGITS[position..][0..1]
        else if (q.kind == .rank) "·" else "";
        const opt_layout = measure_option_row(ctx, option, text_w, scale, cells);
        var tree = titan.elements.open(ctx);
        defer tree.close();
        const label = if (option.label.len > 0) option.label else "—";
        var row = try tree.begin(ctx, titan.components.OptionRow.new(.{
            .hint = hint,
            .label = label,
            .description = option.description,
            .one_line = opt_layout.inline_desc,
            .picked = on,
            .keyed = keyed,
            .hot = hot,
            .framed = !cells,
        }).with_id(row_id).tag("ask_option"));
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
            try titan.Badge.draw(ctx, @src(), TEXT_RECOMMENDED, .{
                .key = row_key,
                .tag = "ask_recommended",
                .tone = .success,
            });
            if (q.recommend_why.len > 0) {
                if (ctx.find_tag("ask_recommended")) |badge_id| {
                    try titan.Tooltip.new(badge_id).text(q.recommend_why).side(.above).show(ctx);
                }
            }
        }
        if (q.kind == .rank) {
            if (try IconButton.button(ctx, @src(), .arrow_up, .{
                .key = row_key,
                .tag = "ask_rank_up",
                .size = .compact,
                .tooltip_text = TEXT_MOVE_UP,
                .tooltip_options = .{ .side = .above },
            })) {
                ask.move(draft, position, position -| 1);
                card.hi = index;
                card.sync_shown();
            }
            if (try IconButton.button(ctx, @src(), .arrow_down, .{
                .key = row_key,
                .tag = "ask_rank_down",
                .size = .compact,
                .tooltip_text = TEXT_MOVE_DOWN,
                .tooltip_options = .{ .side = .above },
            })) {
                ask.move(draft, position, @min(position + 1, q.options.len - 1));
                card.hi = index;
                card.sync_shown();
            }
        }
        row.end(ctx);
        // A click only picks: Select or Next goes on.
        const target = ctx.target_of(row_id) orelse return;
        if (titan.element.clicked(ctx, @src(), target)) {
            card.hi = index;
            card.focus_field = false;
            card.focus_filter = false;
            _ = ask.toggle(q, draft, index);
        }
    }

    const DropCtx = struct {
        card: *AskCard,
        sources: *Sources,
        now_ms: i64,
        scratch: [mention.INSERT_BYTES_MAX + 2]u8 = undefined,

        fn format(
            context: *anyopaque,
            source: titan.event.Drop.Source,
            payload: []const u8,
            text: []const u8,
            caret: u32,
        ) ?[]const u8 {
            var path_buf: [std.fs.max_path_bytes]u8 = undefined;
            const data = if (source == .clipboard_file)
                Images.clipboard_file_path(&path_buf, payload) orelse return null
            else
                payload;
            const drop: *DropCtx = @ptrCast(@alignCast(context));
            const card = drop.card;
            const room = ask.TEXT_BYTES_MAX - text.len;
            const out = drop.scratch[0..@min(drop.scratch.len, room)];
            switch (source) {
                .clipboard_image => {
                    const saved = card.save_pasted_image(
                        drop.sources.io,
                        drop.sources.paste_dir,
                        drop.now_ms,
                        data,
                    ) catch return null;
                    const path = saved orelse return null;
                    const chip = (card.register_image_token(path, drop.sources.cwd) catch
                        return null) orelse return null;
                    return format_chip_insert(out, chip, text, caret);
                },
                .pointer, .file_picker, .clipboard_file => {
                    if (Images.path_is_image(data)) {
                        const chip = (card.register_image_token(data, drop.sources.cwd) catch
                            return null) orelse return null;
                        return format_chip_insert(out, chip, text, caret);
                    }
                    const display = relative_to(data, drop.sources.cwd);
                    return mention.format_drop(out, display, text, caret);
                },
            }
        }
    };

    /// The Other row: a growing multiline field accepting typed text, dropped files and pasted
    /// images; typing replaces the picked options (`app_ask.odin:656`, `ask_other_field`).
    fn draw_other(
        card: *AskCard,
        ctx: *Context,
        q: ask.Question,
        count: u32,
        text_w: f32,
        sources: *Sources,
    ) Error!?Outcome {
        const draft = &card.drafts[card.cur];
        const row = try ctx.make_id(@src(), .none);
        var row_tree = elements.open(ctx);
        const row_box = try row_tree.begin_free(ctx, div().with_id(row).tag("ask_other")
            .w(.grow).px(.md).py(.sm).gap(.sm).items_start());
        if (count < DIGITS.len) {
            try titan.components.KeyHint.put(ctx, @src(), DIGITS[count..][0..1], .{
                .picked = draft.text_len > 0,
            });
        }
        const measured_lines = field_lines(ctx, draft.text(), text_w);
        const lines: u16 = if (measured_lines > 1)
            @min(OTHER_LINES_MAX, measured_lines + 1)
        else
            1;
        var buffer: titan.Editor.TextBuffer = .{
            .bytes = draft.text_bytes,
            .len = draft.text_len,
            .caret_to = card.other_caret_to,
        };
        card.other_caret_to = null;
        var drop_ctx: DropCtx = .{
            .card = card,
            .sources = sources,
            .now_ms = @intCast(ctx.now_ms),
        };
        const drop_target = if (card.other_id != .none) card.other_id else row;
        const pressed = box_pressed(ctx, row);
        const want_focus: ?bool = if (card.focus_field) |f| f else if (pressed) true else null;
        const typed = try titan.Editor.new(.none).value(&buffer)
            .tag("ask_answer")
            .wrap_width(text_w)
            .lines(lines)
            .enter(.submit)
            .focus(want_focus)
            .placeholder(TEXT_OTHER)
            .embedded(true)
            .chips(.{ .find = mention.chip_find })
            .drop_hook(.{
                .target_id = drop_target,
                .context = &drop_ctx,
                .format = DropCtx.format,
            })
            .show(ctx, @src());
        row_box.end(ctx);
        card.focus_field = null;
        card.other_id = typed.id;
        card.other_caret = typed.caret;
        card.field_focused = typed.focused;
        draft.text_len = buffer.len;
        if (typed.changed or typed.submitted) {
            card.advance_ms = 0;
            ask.typed(q, draft);
            ctx.refresh(@src());
        }
        return if (typed.submitted) card.primary() else null;
    }

    /// The width of `labels` as wide buttons in one row, with the gap after each.
    fn buttons_width(ctx: *const Context, labels: []const []const u8) f32 {
        const inset = 2 * ctx.metrics.gap(.lg) + ctx.metrics.gap(.sm);
        var width: f32 = 0;
        for (labels) |label| width += ctx.text_size(.ui, label).width + inset;
        return width;
    }

    /// Remember (a question with a key), then Cancel, You decide, Previous and the primary
    /// button, in one row; when `width` is too narrow, the step buttons go in a second row.
    fn draw_footer(card: *AskCard, ctx: *Context, q: ask.Question, width: f32) Error!?Outcome {
        const draft = &card.drafts[card.cur];
        const back = card.next_visible(-1);
        const last = card.next_visible(1) == card.cur;
        const label = if (!last)
            TEXT_NEXT
        else if (card.questions.len > 1) TEXT_SUBMIT_ALL else TEXT_SUBMIT;
        const needed = buttons_width(ctx, &.{ TEXT_CANCEL, TEXT_DECIDE, label }) +
            ctx.text_size(.mono, TEXT_ENTER_KEY).width + 2 * ctx.metrics.gap(.sm) +
            (if (back != card.cur) buttons_width(ctx, &.{TEXT_PREVIOUS}) else 0) +
            // The check box is about one line wide: its inset here covers its gaps.
            (if (q.key.len > 0) buttons_width(ctx, &.{TEXT_REMEMBER}) + ctx.metrics.line else 0);
        const split = needed > width;
        var footer_tree = elements.open(ctx);
        var footer = try footer_tree.begin_free(ctx, div().at(@src()).tag("ask_footer")
            .w(.grow).gap(.sm).items_center());
        if (q.key.len > 0) {
            const remember = &draft.remember;
            _ = try titan.Checkbox.new(.none).label(TEXT_REMEMBER).checked(remember)
                .tag("ask_remember").show(ctx, @src());
            if (ctx.find_tag("ask_remember")) |id| {
                try titan.Tooltip.new(id).text(TEXT_REMEMBER_TIP).side(.above).show(ctx);
            }
        }
        try titan.spacer(ctx, @src(), .none);
        var outcome: ?Outcome = null;
        if (try titan.Button.wide(ctx, @src(), TEXT_CANCEL, .{
            .tag = "ask_cancel",
        })) outcome = .cancel;
        if (try titan.Button.wide(ctx, @src(), TEXT_DECIDE, .{ .tag = "ask_decide" })) {
            draft.delegated = true;
            draft.text_len = 0;
            outcome = card.primary();
        }
        if (ctx.find_tag("ask_decide")) |id| try titan.Tooltip.new(id)
            .text(TEXT_DECIDE_TIP)
            .side(.above)
            .show(ctx);
        if (split) {
            footer.end(ctx);
            var step_tree = elements.open(ctx);
            footer = try step_tree.begin_free(ctx, div().at(@src()).tag("ask_footer_steps")
                .w(.grow).gap(.sm).items_center());
            try titan.spacer(ctx, @src(), .none);
        }
        if (back != card.cur) {
            const options: titan.Button.Options = .{ .tag = "ask_prev" };
            if (try titan.Button.wide(ctx, @src(), TEXT_PREVIOUS, options)) card.go_to(back);
        }
        const primary_options: titan.Button.Options = .{
            .tag = "ask_next",
            .variant = .primary,
            .shortcut = TEXT_ENTER_KEY,
            .disabled = !card.ready(),
        };
        if (try titan.Button.wide(ctx, @src(), label, primary_options)) {
            if (card.number_field != .none) {
                // The button took the focus: the field gives its text in the next frame, and the
                // answer goes after that.
                if (card.number_focused(ctx)) ctx.focus = .none;
                card.number_submit = .asked;
                ctx.refresh(@src());
            } else outcome = card.primary();
        }
        footer.end(ctx);
        return outcome;
    }
};

/// A key that starts a typed number.
fn types_number(key: Key) bool {
    if (key.code != .codepoint or key.mods.ctrl or key.mods.alt or key.mods.super) return false;
    return switch (key.codepoint) {
        '0'...'9', '-', '.' => true,
        else => false,
    };
}

/// The decimals that show the bounds, the step, the default and the quick picks of `q` in full.
fn number_decimals(q: ask.Question) u8 {
    const own = [_]f64{ q.number_min, q.number_max, q.number_step, q.number_default };
    var count: u8 = 0;
    var scale: f64 = 1;
    while (count < NumberInput.decimals_max) : (count += 1) {
        if (all_whole(&own, scale) and all_whole(q.presets, scale)) break;
        scale *= 10;
    }
    return count;
}

fn all_whole(values: []const f64, scale: f64) bool {
    for (values) |value| {
        const scaled = value * scale;
        if (@abs(scaled - @round(scaled)) > 1e-6) return false;
    }
    return true;
}

/// The text of a number field that waits for the first key: the field trims the space.
fn print_blank(bytes: *[NumberInput.text_bytes_max]u8, _: f64) ?u8 {
    bytes[0] = ' ';
    return 1;
}

/// No own form of a number: the field reads the plain one.
fn parse_plain(_: []const u8) ?f64 {
    return null;
}

/// The text width of an option row in a body `inner_w` wide: subtracts row padding and the
/// keycap + gap space (`app_ask.odin:643`, `layouts_text_w`).
pub fn layouts_text_w(inner_w: f32, scale: f32, cells: bool) f32 {
    if (cells) return @max(1, inner_w - 6);
    return @max(1, inner_w - 2 * 12 * scale - 24 * scale);
}

/// Wrapped line count of the Other field at `text_w` (`app_ask.odin:649`, `ask_field_lines`).
pub fn field_lines(ctx: *const Context, text: []const u8, text_w: f32) u16 {
    if (text.len == 0) return 1;
    const count = wrapped_line_count(ctx, .ui, text, @max(1, text_w));
    return @intCast(std.math.clamp(count, 1, OTHER_LINES_MAX));
}

const RowMeasure = struct {
    height: f32,
    inline_desc: bool,
};

/// Measures an option row: inline `"Label  description"` when both fit within `text_w`, else
/// wrapped label above wrapped description (`app_ask.odin:626`, `ask_row`).
fn measure_option_row(
    ctx: *const Context,
    option: ask.Option,
    text_w: f32,
    scale: f32,
    cells: bool,
) RowMeasure {
    const line_h = ctx.metrics.line;
    const base_h = if (cells) line_h else @max(32 * scale, line_h);
    const label_w = ctx.text_size(.ui, option.label).width + 2;
    const desc_w = if (option.description.len > 0)
        ctx.text_size(.small, option.description).width + (if (cells) @as(f32, 2) else 8 * scale)
    else
        0;
    if (label_w + desc_w <= text_w) {
        return .{ .height = base_h, .inline_desc = true };
    }
    const label_lines = wrapped_line_count(ctx, .ui, option.label, @max(1, text_w));
    const desc_lines: u32 = if (option.description.len > 0)
        wrapped_line_count(ctx, .small, option.description, @max(1, text_w))
    else
        0;
    const extra = @as(f32, @floatFromInt(label_lines -| 1)) * line_h +
        @as(f32, @floatFromInt(desc_lines)) * line_h;
    return .{ .height = base_h + extra, .inline_desc = false };
}

fn wrapped_line_count(
    ctx: *const Context,
    role: titan.metrics.TextRole,
    text: []const u8,
    width: f32,
) u32 {
    const measure = ctx.measure orelse {
        return @intCast(std.mem.count(u8, text, "\n") + 1);
    };
    var scratch: [WRAP_SCRATCH_BYTES]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&scratch);
    var total: u32 = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (total >= 256) break;
        fba.reset();
        var pieces: std.ArrayList(titan.text_wrap.Piece) = .empty;
        const runs = [_]titan.text_wrap.Run{.{
            .start = 0,
            .len = @intCast(line.len),
            .role = role,
        }};
        titan.text_wrap.wrap(
            fba.allocator(),
            measure,
            line,
            if (line.len == 0) &.{} else &runs,
            width,
            &pieces,
        ) catch {
            total += 1;
            continue;
        };
        total += @intCast(@max(pieces.items.len, 1));
    }
    return @max(total, 1);
}

fn estimate_text_height(
    ctx: *const Context,
    role: titan.metrics.TextRole,
    text: []const u8,
    width: f32,
) f32 {
    return @as(f32, @floatFromInt(wrapped_line_count(ctx, role, text, @max(1, width)))) *
        ctx.metrics.line;
}

fn body_height_cap(ctx: *const Context, scale: f32, cells: bool) f32 {
    if (cells) return @max(6, @floor(ctx.metrics.size.height * 0.4));
    const col_h = @max(0, ctx.metrics.size.height - 8 * ctx.metrics.line);
    return @max(@min(BODY_POINTS_MAX * scale, col_h * 0.4), 2 * 32 * scale);
}

fn scroll_into_view(offset: f32, top: f32, bottom: f32, view_h: f32, max_scroll: f32) f32 {
    var next = offset;
    const min_off = bottom - view_h;
    if (next < min_off) next = min_off;
    if (next > top) next = top;
    return std.math.clamp(next, 0, max_scroll);
}

fn caret_line_of(ctx: *const Context, text: []const u8, caret: u32, width: f32) u32 {
    const end = @min(@as(usize, caret), text.len);
    if (end == 0) return 0;
    const count = wrapped_line_count(ctx, .ui, text[0..end], @max(1, width));
    return count -| 1;
}

fn open_scroll_clip(
    ctx: *Context,
    id: titan.Id,
    content_id: titan.Id,
    tag: []const u8,
    width: f32,
    height: titan.element.Sizing,
    clip_y: bool,
    offset_y: f32,
) Error!ScrollClip {
    var outer_tree = elements.open(ctx);
    const outer_div = div().with_id(id).tag(tag).w(.{ .fixed = width }).h(height);
    const outer = try outer_tree.begin_free(ctx, if (clip_y)
        outer_div.overflow_hidden()
    else
        outer_div.overflow_x_hidden());
    const clip_id = try ctx.make_id(@src(), .none);
    var clip_tree = elements.open(ctx);
    const clip_div = div().with_id(clip_id).w(.{ .fixed = width }).h(height)
        .child_offset(0, if (clip_y) -offset_y else 0);
    const clip = try clip_tree.begin_free(ctx, if (clip_y)
        clip_div.overflow_hidden()
    else
        clip_div.overflow_x_hidden());
    var content_tree = elements.open(ctx);
    const content = try content_tree.begin_free(ctx, div().with_id(content_id).flex_col()
        .w(.{ .fixed = width }).h(.fit));
    return .{ .outer = outer, .clip = clip, .clip_id = clip_id, .content = content };
}

/// The boxes that `open_scroll_clip` opens: the outer box, the clip box with the scroll
/// offset and the content column.
const ScrollClip = struct {
    outer: elements.Tree,
    clip: elements.Tree,
    clip_id: titan.Id,
    content: elements.Tree,
};

fn close_scroll_clip(ctx: *Context, scroll_clip: ScrollClip) void {
    scroll_clip.content.end(ctx);
    scroll_clip.clip.end(ctx);
    scroll_clip.outer.end(ctx);
}

fn wheel_scroll_box(
    ctx: *Context,
    src: std.lang.SourceLocation,
    id: titan.Id,
    offset: *f32,
    remainder: *f32,
    limit: f32,
) bool {
    if (limit <= 0) return false;
    const target = ctx.target_of(id) orelse return false;
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    var moved = false;
    for (events) |*event| {
        if (event.handled) continue;
        switch (event.data) {
            .wheel => |wheel| {
                if (ctx.match(event, target, src) != .yes) continue;
                const down, _ = titan.scroll.wheel_axes(wheel);
                if (!std.math.isFinite(down) or down == 0) continue;
                if (!titan.scroll.wheel_offset(ctx.metrics, offset, remainder, down, limit)) {
                    if (ctx.wheel_latched(id, wheel.position)) ctx.handle(event, src);
                    continue;
                }
                ctx.latch_wheel(id, wheel.position);
                ctx.handle(event, src);
                moved = true;
            },
            else => {},
        }
    }
    return moved;
}

/// The body cap in pixels: the share of the column, or more where the first rows need it and
/// the card still ends under the top of the timeline.
fn rows_height_cap(
    ctx: *const Context,
    card_id: titan.Id,
    body_id: titan.Id,
    share_cap: f32,
    wanted: f32,
) f32 {
    assert(ctx.metrics.unit == .pixel);
    if (wanted <= share_cap) return share_cap;
    const composer = tag_box(ctx, "composer_area") orelse return share_cap;
    const timeline = tag_box(ctx, "timeline") orelse return share_cap;
    const card = ctx.box_of(card_id) orelse return share_cap;
    const body = ctx.box_of(body_id) orelse return share_cap;
    // The header, the footer and the frame around them keep their height at each body height.
    const frame: f32 = @floatFromInt(ctx.metrics.space(.md) * 2 + ctx.metrics.border(.thin) * 2);
    const room = composer.y - timeline.y - frame - (card.height - body.height);
    return @max(share_cap, @min(wanted, @floor(room)));
}

fn tag_box(ctx: *const Context, tag: []const u8) ?titan.Rect {
    return ctx.box_of(ctx.find_tag(tag) orelse return null);
}

fn question_height_cap(ctx: *const Context, body_cap: f32, scale: f32, cells: bool) f32 {
    if (cells) return @max(3, @floor(body_cap * 0.4));
    return @min(QUESTION_POINTS_MAX * scale, @max(body_cap * 0.4, 2 * ctx.metrics.line));
}

/// Fades the top and/or bottom edges of a scrollable ask region when content extends past the
/// viewport (`app_ask.odin:601`, `ask_fades`). Attaches as floating passthrough overlays to the
/// parent wrapper box.
pub fn draw_fades(
    ctx: *Context,
    offset_y: f32,
    view_h: f32,
    content_h: f32,
    width: f32,
    scale: f32,
    cells: bool,
) Error!void {
    const top_out = offset_y > 0.5;
    const bottom_out = offset_y < content_h - view_h - 0.5;
    if (!top_out and !bottom_out) return;
    const fade_h = if (cells) @as(f32, 1) else @min(FADE_POINTS_MAX * scale, view_h / 3);
    if (fade_h <= 0) return;
    if (top_out) {
        try draw_fade_edge(ctx, @src(), "ask_fade_top", width, fade_h, true, cells);
    }
    if (bottom_out) {
        try draw_fade_edge(ctx, @src(), "ask_fade_bottom", width, fade_h, false, cells);
    }
}

fn draw_fade_edge(
    ctx: *Context,
    src: std.lang.SourceLocation,
    tag: []const u8,
    width: f32,
    fade_h: f32,
    top: bool,
    cells: bool,
) Error!void {
    const id = try ctx.make_id(src, .{ .number = @intFromBool(top) });
    var decl = titan.element.box_declaration(ctx, .{
        .width = .{ .fixed = width },
        .height = .{ .fixed = fade_h },
        .direction = .column,
    });
    decl.floating = .{
        .attach_to = .parent,
        .attach_points = if (top)
            .{ .element = .left_top, .parent = .left_top }
        else
            .{ .element = .left_bottom, .parent = .left_bottom },
        .pointer_capture_mode = .passthrough,
        .clip_to = .attached_parent,
    };
    const tag_span = try ctx.add_tag(id, tag);
    try ctx.open(id, decl, .{ .tag = tag_span });
    defer ctx.close();
    if (cells) {
        _ = try titan.label(ctx, @src(), if (top) "▲" else "▼", .{
            .role = .small,
            .color = .faint_text,
            .wrap = .none,
        });
        return;
    }
    const base = ctx.rgba_of(.surface);
    const band_h = fade_h / @as(f32, @floatFromInt(FADE_BANDS));
    const alphas = [_]u8{ 220, 155, 90, 35 };
    for (0..FADE_BANDS) |i| {
        const alpha = if (top) alphas[i] else alphas[FADE_BANDS - 1 - i];
        const color: titan.command.Rgba = .{
            .r = @intFromFloat(@round(std.math.clamp(base.r, 0, 255))),
            .g = @intFromFloat(@round(std.math.clamp(base.g, 0, 255))),
            .b = @intFromFloat(@round(std.math.clamp(base.b, 0, 255))),
            .a = alpha,
        };
        const band_id = try ctx.make_id(@src(), .{ .number = i });
        const band_decl = titan.element.box_declaration(ctx, .{
            .width = .{ .fixed = width },
            .height = .{ .fixed = band_h },
            .fill = .surface,
        });
        try ctx.open(band_id, band_decl, .{ .color = .surface, .fill_override = color });
        ctx.close();
    }
}

/// Draws the formatted Markdown preview of the active option through `kit.Markdown`.
fn draw_preview(ctx: *Context, preview_md: []const u8) Error!void {
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    var preview_tree = elements.open(ctx);
    const preview = try preview_tree.begin_free(ctx, div().at(@src()).tag("ask_preview")
        .flex_col().w(.grow).p(.sm).gap(.xs).bg(.code).rounded(.card)
        .border(.thin).border_color(.border).border_override(tokens.border).overlay_border());
    defer preview.end(ctx);
    _ = try titan.Markdown.draw(ctx, @src(), preview_md, .{
        .tag = "ask_preview_markdown",
        .fence_copy = false,
        .wrap_lines = true,
        .max_blocks = PREVIEW_LINES_MAX,
    });
}

fn needs_space(text: []const u8, caret: u32) bool {
    if (caret == 0 or caret > text.len) return false;
    return switch (text[caret - 1]) {
        ' ', '\t', '\n', '\r' => false,
        else => true,
    };
}

fn format_chip_insert(out: []u8, chip: []const u8, text: []const u8, caret: u32) ?[]const u8 {
    const lead = needs_space(text, caret);
    const total = chip.len + 1 + @as(usize, @intFromBool(lead));
    if (total > out.len) return null;
    var at: usize = 0;
    if (lead) {
        out[at] = ' ';
        at += 1;
    }
    @memcpy(out[at..][0..chip.len], chip);
    at += chip.len;
    out[at] = ' ';
    return out[0..total];
}

fn box_pressed(ctx: *Context, id: titan.Id) bool {
    const target = ctx.target_of(id) orelse return false;
    for (ctx.frame_events()) |*event| {
        const mouse = switch (event.data) {
            .mouse => |m| m,
            else => continue,
        };
        if (mouse.button != .left or mouse.action != .press) continue;
        if (ctx.match(event, target, @src()) == .yes) return true;
    }
    return false;
}

fn relative_to(path: []const u8, cwd: []const u8) []const u8 {
    if (cwd.len == 0) return path;
    const base = std.mem.trimEnd(u8, cwd, "/");
    if (path.len > base.len + 1 and path[base.len] == '/' and
        std.mem.startsWith(u8, path, base))
    {
        return path[base.len + 1 ..];
    }
    return path;
}

fn sniff_image_ext(data: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, data, "\x89PNG\r\n\x1a\n")) return "png";
    if (std.mem.startsWith(u8, data, "\xff\xd8\xff")) return "jpg";
    if (std.mem.startsWith(u8, data, "GIF8")) return "gif";
    if (data.len >= 12 and std.mem.startsWith(u8, data, "RIFF") and
        std.mem.eql(u8, data[8..12], "WEBP"))
    {
        return "webp";
    }
    return null;
}

fn write_paste_file(
    io: std.Io,
    dir_path: []const u8,
    file_path: []const u8,
    data: []const u8,
) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, dir_path);
    const file = try cwd.createFile(io, file_path, .{ .truncate = true });
    defer file.close(io);
    try file.writeStreamingAll(io, data);
}

/// Formats up to `2 * ASK_EXCERPT_LINES + 1` lines around `target_line` from `content`
/// (starting at 1-based `first_line`), marking `target_line` with `"› "` and capping each line
/// at `ASK_EXCERPT_LINE_BYTES` bytes.
/// reference: src/gui/app_ask_refs.odin:179-186 (ask_ref_text)
pub fn format_excerpt(
    writer: *std.Io.Writer,
    content: []const u8,
    first_line: u32,
    target_line: u32,
) std.Io.Writer.Error!void {
    if (target_line == 0 or content.len == 0) return;
    const lo = if (target_line > ASK_EXCERPT_LINES) target_line - ASK_EXCERPT_LINES else 1;
    const hi = target_line +| ASK_EXCERPT_LINES;
    var n: u32 = if (first_line > 0) first_line else 1;
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw_line| : (n += 1) {
        if (n < lo) continue;
        if (n > hi) break;
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        const shown = markdown.clip_utf8(line, ASK_EXCERPT_LINE_BYTES);
        const mark: []const u8 = if (n == target_line) "› " else "  ";
        try writer.print("{s}{d}  {s}\n", .{ mark, n, shown });
    }
}

/// A chip's label and tooltip; `who` names the row a found quote is in; `excerpt` is the
/// bounded lines around a file ref's line.
fn chip_texts(
    label: *std.Io.Writer,
    tip: *std.Io.Writer,
    ref: ask.Ref,
    chip: Chip,
    who: []const u8,
    excerpt: []const u8,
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
            if (excerpt.len > 0) {
                try tip.print("{s}\n\n{s}\n\n{s}", .{ ref.file, excerpt, after });
            } else {
                try tip.print("{s}\n\n{s}", .{ ref.file, after });
            }
        },
        .image => {
            const name = if (ref.note.len > 0) ref.note else std.fs.path.basenamePosix(ref.image);
            try label.writeAll(name);
            try tip.print("{s}\n\n{s}", .{ ref.image, after });
        },
    }
}

/// Who wrote the row and when: "You · 14:32", "Assistant · 14:30", "bash · 14:31".
/// reference: src/gui/app_ask_refs.odin:84-93 (ask_who)
pub fn who_text(view: RowView, sources: *const Sources, bytes: *[LABEL_BYTES_MAX]u8) []const u8 {
    const who = switch (view.kind) {
        .user_message => TEXT_REF_YOU,
        .agent_message => TEXT_REF_AGENT,
        else => view.title,
    };
    var writer: std.Io.Writer = .fixed(bytes);
    who_clock(
        &writer,
        who,
        view.at_s,
        sources.tz_offset_s,
        sources.local_time,
    ) catch |err| switch (err) {
        error.WriteFailed => {},
    };
    return writer.buffered();
}

fn who_clock(
    writer: *std.Io.Writer,
    who: []const u8,
    at_s: ?i64,
    tz_offset_s: ?i64,
    local_time: bool,
) std.Io.Writer.Error!void {
    try writer.writeAll(who);
    const seconds = at_s orelse return;
    const offset = tz_offset_s orelse if (local_time)
        ymir_client.time.local_offset_s(seconds)
    else
        0;
    const local_s = seconds + offset;
    const minutes: u16 = @intCast(@mod(@divFloor(local_s, 60), 24 * 60));
    try writer.print(" · {d:0>2}:{d:0>2}", .{ minutes / 60, minutes % 60 });
}

/// `points` logical pixels in the frame's unit.
fn chip_width_max(ctx: *const Context, points: f32) f32 {
    if (ctx.metrics.unit == .pixel) return points;
    return @floor(points / CELL_POINTS);
}

/// A chip's width for its label: the label, its icon and the chip's insets.
fn chip_width_of(ctx: *const Context, label: []const u8) f32 {
    const pad = if (ctx.metrics.unit == .pixel) 2 * ctx.metrics.gap(.md) else 0;
    return ctx.text_size(.small, label).width + pad + ctx.metrics.gap(.sm) +
        ctx.metrics.px(titan.Tag.ICON_SIZE.pixels(.image), 1);
}

/// One chip in a box that caps its width and takes its click: it opens a file or an image, or
/// jumps to a quote.
/// reference: src/gui/app_ask_refs.odin:147 (`ask_chip_draw`), :194 (`ask_ref_go`)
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
    const icon: titan.command.Icon = switch (chip.kind) {
        .quote => .message_square,
        .file => .file,
        .image => .image,
    };
    const file_icon: ?titan.command.FileIcon = if (chip.kind == .file)
        titan.command.FileIcon.from_path(chip.target.?.path)
    else
        null;
    const id = try ctx.make_id(@src(), .{ .number = key });
    const hot = chip.ok and if (ctx.target_of(id)) |target| ctx.hovered(target) else false;
    var tree = elements.open(ctx);
    const box = try tree.begin_free(ctx, div().with_id(id).max_w(width_max).overflow_x_hidden());
    _ = try titan.Tag.draw(ctx, @src(), chip.label, .{
        .tag = tag,
        .tone = if (hot) .accent else .neutral,
        .disabled = !chip.ok,
        .removable = false,
        .icon = icon,
        .file_icon = file_icon,
        .cut = true,
        .tooltip_text = chip.tip,
        .tooltip_options = .{ .side = .above },
    });
    box.end(ctx);
    if (!chip.ok) return;
    const target = ctx.target_of(id) orelse return;
    if (titan.element.clicked(ctx, @src(), target)) {
        switch (chip.kind) {
            .quote => if (chip.hit) |hit| {
                sources.goto = hit;
            },
            .file, .image => if (chip.target) |open| {
                sources.open = open;
            },
        }
    }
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
    if (recommended.len == 0 or q.recommend_why.len == 0) return without_bold(arena, q.why);
    // A label stays as its option row shows it.
    const line = try arena.print("{s}: {s} — {s}", .{
        TEXT_RECOMMENDED,
        recommended,
        try without_bold(arena, q.recommend_why),
    });
    if (q.why.len == 0) return line;
    return arena.print("{s}\n\n{s}", .{ try without_bold(arena, q.why), line });
}

/// `text` without the `**` around its bold words, because the note draws as plain text. All else
/// stays: code spans, the `**` of a glob or a power, and `__`, which a Python name has.
fn without_bold(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = try .initCapacity(arena, text.len);
    var start: usize = 0;
    while (next_bold(text, start, .open)) |open| {
        const close = next_bold(text, open + 2, .close) orelse break;
        out.appendSliceAssumeCapacity(text[start..open]);
        out.appendSliceAssumeCapacity(text[open + 2 .. close]);
        start = close + 2;
    }
    out.appendSliceAssumeCapacity(text[start..]);
    return out.items;
}

/// The next `**` from `start`, outside the code spans, that can open or close bold words.
fn next_bold(text: []const u8, start: usize, side: enum { open, close }) ?usize {
    var at = start;
    while (at < text.len) : (at += 1) {
        if (text[at] == '`') {
            at = std.mem.findScalarPos(u8, text, at + 1, '`') orelse at;
            continue;
        }
        if (!std.mem.startsWith(u8, text[at..], "**")) continue;
        const before = if (at > 0) text[at - 1] else ' ';
        const after = if (at + 2 < text.len) text[at + 2] else ' ';
        const outer, const inner = switch (side) {
            .open => .{ before, after },
            .close => .{ after, before },
        };
        const in_word = std.ascii.isAlphanumeric(outer) or outer == '/' or outer == '*';
        const at_word = !std.ascii.isWhitespace(inner) and inner != '/' and inner != '*';
        if (at_word and !in_word) return at;
    }
    return null;
}
