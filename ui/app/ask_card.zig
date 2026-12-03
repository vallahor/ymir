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
const ymui = @import("ymui");
const ymir_client = @import("ymir_client");
const ask = @import("ask.zig");
const ask_refs = @import("ask_refs.zig");
const Images = @import("Images.zig");
const markdown = @import("markdown.zig");
const mention = @import("mention.zig");
const PathCache = @import("PathCache.zig");

const SourceTarget = markdown.SourceTarget;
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
const FILTER_BYTES_MAX = 256;
const IMAGES_MAX = 64;
const OTHER_LINES_MAX: u16 = 256;
const NOTICE_BYTES_MAX = 256;
const PREVIEW_LINES_MAX = 64;
const PREVIEW_TOKENS_MAX = 256;
const WRAP_SCRATCH_BYTES = 8192;

/// Body and question scroll caps in logical pixels (`app_ask.odin:27-28`).
const QUESTION_POINTS_MAX: f32 = 128;
const BODY_POINTS_MAX: f32 = 384;
const FADE_POINTS_MAX: f32 = 24;
const FADE_BANDS: u32 = 4;

/// The texts of the card (src/i18n/i18n.odin, the EN table).
const TEXT_QUESTION = "Choose an option";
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
    other_id: ymui.Id = .none,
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
    number_bytes: [NUMBER_BYTES_MAX]u8 = undefined,
    /// Per quote of the refs: where it is in the session, looked up once per card.
    quotes: std.StringHashMapUnmanaged(?ask_refs.Hit) = .empty,
    /// Per file ref (`path:line`): cached excerpt lines read once per card (`ask_ref_text`).
    excerpts: std.StringHashMapUnmanaged(ExcerptEntry) = .empty,
    /// The Related hits of question `related_for`; `related_open`: they show.
    related: []const ask_refs.Hit = &.{},
    related_for: ?u32 = null,
    related_open: bool = false,
    /// Scroll position and wheel remainder for the scrollable card body.
    body_scroll: f32 = 0,
    body_scroll_rem: f32 = 0,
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

    /// Next question, or the reply after the last; nothing while the shown one is unanswered.
    fn primary(card: *AskCard) ?Outcome {
        card.advance_ms = 0;
        if (!ask.answered(card.questions[card.cur], &card.drafts[card.cur])) return null;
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
        card.advance_ms = 0;
        card.body_scroll = 0;
        card.body_scroll_rem = 0;
        card.reveal_row = null;
        card.field_caret_seen = 0;
        card.field_len_seen = 0;
        card.field_scroll_again = false;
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
                } else {
                    card.focus_field = !card.field_focused and allow_other;
                }
                continue;
            }
            if (card.field_focused or card.filter_focused) continue;
            if (card.collapsed) continue;
            ctx.handle(event, @src());
            if (outcome != null) continue;
            outcome = card.panel_key(ctx, key);
        }
        return outcome;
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
                else => {},
            }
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
        const q = card.questions[card.cur];
        const cells = ctx.metrics.unit == .cell;
        const scale: f32 = if (cells) 1 else ctx.metrics.line / 20;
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
        if (card.collapsed) {
            ymui.column_end(ctx);
            return null;
        }
        const body_cap = body_height_cap(ctx, scale, cells);
        const q_cap = question_height_cap(ctx, body_cap, scale, cells);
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
                        .clipboard_image => {},
                    },
                    else => {},
                }
            }
        }
        const pv_md = try ask.preview_markdown(arena, q, pv);
        const layout = card.measure_body(ctx, q, width, q_h, pv_md, scale, cells);
        const body_col_id = try ctx.make_id(@src(), .{ .number = card.cur });
        const actual_h = if (ctx.box_of(body_col_id)) |box| box.height else 0;
        const content_h = @max(layout.content_h, actual_h);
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
        _ = try ymui.box_begin(ctx, @src(), .{
            .key = .{ .number = card.cur },
            .tag = "ask_body_wrap",
            .direction = .column,
            .width = .{ .fixed = width },
            .height = if (scrolls) .{ .fixed = view_h } else .fit,
        });
        const body_id = try ctx.make_id(@src(), .{ .number = card.cur });
        try open_scroll_clip(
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
            if (scrolls) card.body_scroll + body_cap else content_h + 1,
        );
        close_scroll_clip(ctx);
        if (scrolls) {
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
        ymui.box_end(ctx);
        if (try card.draw_footer(ctx, q)) |footer| outcome = footer;
        ymui.column_end(ctx);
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
        _ = try ymui.column_begin(ctx, @src(), .{
            .width = .{ .fixed = width },
            .gap = .sm,
        });
        if (q_full > q_h + 0.5) {
            _ = try ymui.box_begin(ctx, @src(), .{
                .key = .{ .number = card.cur },
                .tag = "ask_q_wrap",
                .direction = .column,
                .width = .{ .fixed = width },
                .height = .{ .fixed = q_h },
            });
            const q_view = try ymui.scroll_area.scroll_area_begin(ctx, @src(), .{
                .key = .{ .number = card.cur },
                .tag = "ask_q",
                .width = .{ .fixed = width },
                .height = .{ .fixed = q_h },
                .content_size = .{ .width = width, .height = q_full },
            });
            _ = try ymui.label(ctx, @src(), q.question, .{
                .tag = "ask_question",
                .wrap = .words,
            });
            ymui.scroll_area.scroll_area_end(ctx);
            try draw_fades(ctx, q_view.offset.y, q_h, q_full, width, scale, cells);
            ymui.box_end(ctx);
        } else {
            _ = try ymui.label(ctx, @src(), q.question, .{
                .tag = "ask_question",
                .wrap = .words,
            });
        }
        const note = card.notes[card.cur];
        if (note.len > 0) {
            _ = try ymui.column_begin(ctx, @src(), .{
                .tag = "ask_why",
                .width = .grow,
                .padding = .sm,
                .fill = .raised,
                .radius = .inner,
            });
            _ = try ymui.label(ctx, @src(), note, .{ .color = .muted, .wrap = .words });
            ymui.column_end(ctx);
        }
        try card.draw_refs(ctx, q, width, sources);
        try card.draw_related(ctx, width, sources);
        if (q.options.len >= ask.FILTER_AT and q.kind != .rank) {
            try card.draw_filter(ctx);
            card.sync_shown();
        }
        if (q.kind == .number) try card.draw_number(ctx, q);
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
            _ = try ymui.label(ctx, @src(), card.notice(), .{
                .tag = "ask_notice",
                .role = .small,
                .color = .danger,
                .wrap = .words,
            });
        }
        if (pv_md.len > 0) try draw_preview(ctx, pv_md);
        ymui.column_end(ctx);
        return outcome;
    }

    const BodyLayout = struct {
        content_h: f32 = 0,
        row_tops: [ask.OPTIONS_MAX + 1]f32 = @splat(0),
        row_heights: [ask.OPTIONS_MAX + 1]f32 = @splat(0),
        row_count: u32 = 0,
        other_top: f32 = 0,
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
        if (q.kind == .number) h += line_h * 1.6 + gap;
        const shown = card.shown_slice();
        const text_w = layouts_text_w(width, scale, cells);
        var prev_sec: []const u8 = "";
        for (shown) |opt_idx| {
            const opt = q.options[opt_idx];
            const new_section = q.kind != .rank and opt.section.len > 0 and
                !std.mem.eql(u8, opt.section, prev_sec);
            const sec_h: f32 = if (new_section) line_h else 0;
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
        if (pv_md.len > 0) {
            h += estimate_text_height(ctx, .mono, pv_md, width) + line_h + gap;
        }
        layout.content_h = h + gap;
        return layout;
    }

    /// The title (or `title · question` when collapsed), question dots, and fold chevron.
    fn draw_header(card: *AskCard, ctx: *Context, q: ask.Question) Error!void {
        const head_id = try ymui.row_begin(ctx, @src(), .{
            .tag = "ask_head",
            .width = .grow,
            .gap = .xs,
            .align_y = .center,
        });
        var dot_clicked = false;
        const title = if (q.header.len > 0) q.header else TEXT_QUESTION;
        _ = try ymui.label(ctx, @src(), title, .{ .role = .medium, .wrap = .none });
        if (card.collapsed) {
            var one_buf: [256]u8 = undefined;
            var ow: std.Io.Writer = .fixed(&one_buf);
            ask.write_one_line(&ow, q.question) catch |err| switch (err) {
                error.WriteFailed => {},
            };
            var plain_buf: [256]u8 = undefined;
            const summary = ask.plain_slice(ow.buffered(), &plain_buf);
            if (summary.len > 0) {
                _ = try ymui.label(ctx, @src(), " · ", .{ .color = .muted, .wrap = .none });
                _ = try ymui.label(ctx, @src(), summary, .{
                    .tag = "ask_collapsed_summary",
                    .color = .muted,
                    .wrap = .none,
                });
            }
        }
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
                try ymui.Tooltip.new(dot).text(tip).side(.above).show(ctx);
                const target = ctx.target_of(dot) orelse continue;
                if (shown and ymui.element.clicked(ctx, @src(), target)) {
                    card.go_to(@intCast(index));
                    dot_clicked = true;
                }
            }
        }
        const chev_icon: ymui.command.Icon = if (card.collapsed) .chevron_right else .chevron_down;
        const fold_id = try ymui.label(ctx, @src(), chev_icon.glyph(), .{
            .tag = "ask_fold",
            .icon = chev_icon,
            .color = .muted,
            .wrap = .none,
        });
        var fold_clicked = false;
        if (ctx.target_of(fold_id)) |target| {
            if (ymui.element.clicked(ctx, @src(), target)) {
                card.collapsed = !card.collapsed;
                ctx.refresh(@src());
                fold_clicked = true;
            }
        }
        if (!dot_clicked and !fold_clicked) {
            if (ctx.target_of(head_id)) |target| {
                if (ymui.element.clicked(ctx, @src(), target)) {
                    card.collapsed = !card.collapsed;
                    ctx.refresh(@src());
                }
            }
        }
        ymui.row_end(ctx);
    }

    /// Filter input for questions with `>= ask.FILTER_AT` options (`app_ask.odin:800`).
    fn draw_filter(card: *AskCard, ctx: *Context) Error!void {
        const filter_row = try ymui.row_begin(ctx, @src(), .{
            .tag = "ask_filter_row",
            .width = .grow,
            .padding_x = .sm,
            .padding_y = .xs,
            .gap = .xs,
            .align_y = .center,
            .border = .thin,
            .border_color = if (card.filter_focused) .focus else .border,
            .radius = .inner,
        });
        _ = try ymui.label(ctx, @src(), ymui.command.Icon.oct_search.glyph(), .{
            .icon = .oct_search,
            .color = .faint_text,
            .wrap = .none,
        });
        var buffer: ymui.text_input.TextBuffer = .{
            .bytes = &card.filter_bytes,
            .len = card.filter_len,
        };
        const pressed = box_pressed(ctx, filter_row);
        const want_focus: ?bool = if (card.focus_filter) |f| f else if (pressed) true else null;
        const typed = try ymui.Input.new(.none).value(&buffer)
            .tag("ask_filter")
            .multiline(false)
            .enter(.submit)
            .focus(want_focus)
            .placeholder(TEXT_FILTER)
            .embedded(true)
            .show(ctx, @src());
        ymui.row_end(ctx);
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

    /// A number question: [−] value [+] and its bounds (`app_ask.odin:812`).
    fn draw_number(card: *AskCard, ctx: *Context, q: ask.Question) Error!void {
        const draft = &card.drafts[card.cur];
        _ = try ymui.row_begin(ctx, @src(), .{
            .tag = "ask_number",
            .gap = .sm,
            .align_y = .center,
        });
        const low = draft.number <= q.number_min;
        if (try ymui.Button.wide(ctx, @src(), "−", .{ .disabled = low })) {
            ask.step(q, draft, -1);
            ctx.refresh(@src());
        }
        var writer: std.Io.Writer = .fixed(&card.number_bytes);
        const value = if (ask.number_text(&writer, q, draft.number)) writer.buffered() else |_| "";
        if (value.len > 0) {
            _ = try ymui.label(ctx, @src(), value, .{ .role = .medium, .wrap = .none });
        }
        const high = draft.number >= q.number_max;
        if (try ymui.Button.wide(ctx, @src(), "+", .{ .disabled = high })) {
            ask.step(q, draft, 1);
            ctx.refresh(@src());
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
            _ = try ymui.label(ctx, @src(), range, .{
                .tag = "ask_number_range",
                .role = .small,
                .color = .muted,
                .wrap = .none,
            });
        }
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
            // reference: src/gui/app_ask_refs.odin:229 and 239-240: 6 px, the 14 px icon,
            // 5 px, the label, 8 px.
            .padding_left = .toolbar_pad,
            .padding_right = .md,
            .padding_y = .xs,
            .gap = .picker_tail,
            .align_y = .center,
            .fill = if (open) .raised else .none,
            .radius = .inner,
        });
        // A label with an icon draws only the icon, so the word is a label of its own.
        const ink: ymui.command.ColorToken = if (open) .strong else .muted;
        // The icon's text is what a terminal draws in its place.
        _ = try ymui.label(ctx, @src(), "⌕", .{
            .role = .small,
            .color = .muted,
            .wrap = .none,
            .icon = .search,
            .icon_size = .medium,
        });
        const word: ymui.element.LabelOptions = .{ .role = .small, .color = ink, .wrap = .none };
        _ = try ymui.label(ctx, @src(), TEXT_RELATED, word);
        ymui.row_end(ctx);
        try ymui.Tooltip.new(button).text(TEXT_RELATED_TIP).side(.above).show(ctx);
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
            _ = try ymui.label(ctx, @src(), TEXT_RELATED_NONE, .{
                .tag = "ask_related_none",
                .role = .small,
                .color = .faint_text,
                .wrap = .none,
            });
            return;
        }
        const char_w = ctx.text_size(.small, "x").width;
        for (card.related, 0..) |hit, index| {
            const key: ymui.id.Key = .{ .number = index };
            const hit_id = try ctx.make_id(@src(), key);
            const hot = if (ctx.target_of(hit_id)) |target| ctx.hovered(target) else false;
            try ymui.element.box_open(ctx, hit_id, .{
                .tag = "ask_related_hit",
                .direction = .row,
                .width = .grow,
                .padding_x = .sm,
                .gap = .sm,
                .align_y = .center,
                .fill = if (hot) .hover else .none,
                .radius = .inner,
                .clip_x = true,
            });
            var who_bytes: [LABEL_BYTES_MAX]u8 = undefined;
            const who = who_text(sources.timeline.row(hit.row), sources, &who_bytes);
            _ = try ymui.label(ctx, @src(), who, .{
                .key = key,
                .role = .small,
                .color = .muted,
                .wrap = .none,
            });
            _ = try ymui.label(ctx, @src(), hit.snippet, .{
                .key = key,
                .role = .small,
                .color = if (hot) .strong else .text,
                .wrap = .none,
            });
            ymui.box_end(ctx);
            const who_w = ctx.text_size(.small, who).width + 5 * char_w;
            const snippet_room = @max(0, width - who_w - 2 * char_w);
            if (ctx.text_size(.small, hit.snippet).width > snippet_room) {
                try ymui.Tooltip.new(hit_id).text(hit.snippet).side(.above).show(ctx);
            }
            if (ctx.target_of(hit_id)) |target| {
                if (ymui.element.clicked(ctx, @src(), target)) sources.goto = hit;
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
        _ = try ymui.column_begin(ctx, @src(), .{
            .tag = "ask_options",
            .width = .grow,
            .border = .thin,
            .radius = .inner,
            .overlay_border = true,
        });
        var prev_sec: []const u8 = "";
        for (shown, 0..) |index, position| {
            const opt = q.options[index];
            const new_section = q.kind != .rank and opt.section.len > 0 and
                !std.mem.eql(u8, opt.section, prev_sec);
            prev_sec = opt.section;
            if (position < layout.row_count) {
                const top = layout.row_tops[position];
                const rh = layout.row_heights[position];
                if (top + rh <= vis_top + 0.5 or top >= vis_bot - 0.5) {
                    _ = try ymui.row_begin(ctx, @src(), .{
                        .key = .{ .number = index },
                        .width = .grow,
                        .height = .{ .fixed = rh },
                    });
                    ymui.row_end(ctx);
                    continue;
                }
            }
            if (new_section) {
                _ = try ymui.row_begin(ctx, @src(), .{
                    .key = .{ .number = index },
                    .tag = "ask_section",
                    .width = .grow,
                    .padding_x = .md,
                    .padding_y = .xs,
                });
                _ = try ymui.label(ctx, @src(), opt.section, .{
                    .key = .{ .number = index },
                    .role = .small,
                    .color = .faint_text,
                    .wrap = .none,
                });
                ymui.row_end(ctx);
            }
            try card.draw_option(ctx, q, @intCast(position), index, text_w, scale, cells, sources);
        }
        var outcome: ?Outcome = null;
        if (q.allow_other) {
            outcome = try card.draw_other(ctx, q, shown_count, text_w, sources);
        }
        ymui.column_end(ctx);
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
        const row_key: ymui.id.Key = .{ .number = index };
        const row_id = try ctx.make_id(@src(), row_key);
        const hot = if (ctx.target_of(row_id)) |target| ctx.hovered(target) else false;
        try ymui.element.box_open(ctx, row_id, .{
            .tag = "ask_option",
            .direction = .row,
            .width = .grow,
            .padding_x = .md,
            .padding_y = .sm,
            .gap = .sm,
            .align_y = .center,
            .fill = if (on or keyed) .selection else if (hot) .hover else .none,
        });
        if (position < DIGITS.len or q.kind == .rank) {
            const place = if (position < DIGITS.len) DIGITS[position..][0..1] else "·";
            try ymui.Kbd.draw(ctx, @src(), place, .{ .key = row_key });
        }
        const opt_layout = measure_option_row(ctx, option, text_w, scale, cells);
        const color: ymui.command.ColorToken = if (on or hot) .strong else .text;
        if (opt_layout.inline_desc) {
            _ = try ymui.row_begin(ctx, @src(), .{
                .key = row_key,
                .width = .grow,
                .gap = .sm,
                .align_y = .center,
            });
            _ = try ymui.label(ctx, @src(), option.label, .{
                .key = row_key,
                .color = color,
                .wrap = .none,
            });
            if (option.description.len > 0) {
                _ = try ymui.label(ctx, @src(), option.description, .{
                    .key = row_key,
                    .role = .small,
                    .color = .muted,
                    .wrap = .none,
                });
            }
            ymui.row_end(ctx);
        } else {
            _ = try ymui.column_begin(ctx, @src(), .{ .key = row_key, .width = .grow });
            _ = try ymui.label(ctx, @src(), option.label, .{
                .key = row_key,
                .color = color,
                .wrap = .words,
            });
            if (option.description.len > 0) {
                _ = try ymui.label(ctx, @src(), option.description, .{
                    .key = row_key,
                    .role = .small,
                    .color = .muted,
                    .wrap = .words,
                });
            }
            ymui.column_end(ctx);
        }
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
            try ymui.Badge.draw(ctx, @src(), TEXT_RECOMMENDED, .{
                .key = row_key,
                .tag = "ask_recommended",
                .tone = .accent,
            });
            if (q.recommend_why.len > 0) {
                if (ctx.find_tag("ask_recommended")) |badge_id| {
                    try ymui.Tooltip.new(badge_id).text(q.recommend_why).side(.above).show(ctx);
                }
            }
        }
        if (q.kind == .rank) {
            if (try ymui.Button.wide(ctx, @src(), "↑", .{ .key = row_key, .size = .compact })) {
                ask.move(draft, position, position -| 1);
                card.hi = index;
                card.sync_shown();
            }
            if (try ymui.Button.wide(ctx, @src(), "↓", .{ .key = row_key, .size = .compact })) {
                ask.move(draft, position, @min(position + 1, q.options.len - 1));
                card.hi = index;
                card.sync_shown();
            }
        }
        ymui.box_end(ctx);
        // A click only picks: Select or Next goes on.
        const target = ctx.target_of(row_id) orelse return;
        if (ymui.element.clicked(ctx, @src(), target)) {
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
            source: ymui.event.Drop.Source,
            data: []const u8,
            text: []const u8,
            caret: u32,
        ) ?[]const u8 {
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
                .pointer, .file_picker => {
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
        const row = try ymui.row_begin(ctx, @src(), .{
            .tag = "ask_other",
            .width = .grow,
            .padding_x = .md,
            .padding_y = .sm,
            .gap = .sm,
            .align_y = .start,
        });
        if (count < DIGITS.len) try ymui.Kbd.draw(ctx, @src(), DIGITS[count..][0..1], .{});
        const measured_lines = field_lines(ctx, draft.text(), text_w);
        const lines: u16 = if (measured_lines > 1)
            @min(OTHER_LINES_MAX, measured_lines + 1)
        else
            1;
        var buffer: ymui.text_input.TextBuffer = .{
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
        const typed = try ymui.Input.new(.none).value(&buffer)
            .tag("ask_answer")
            .multiline(true)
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
        ymui.row_end(ctx);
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
            _ = try ymui.Checkbox.new(.none).label(TEXT_REMEMBER).checked(remember)
                .tag("ask_remember").show(ctx, @src());
            if (ctx.find_tag("ask_remember")) |id| {
                try ymui.Tooltip.new(id).text(TEXT_REMEMBER_TIP).side(.above).show(ctx);
            }
        }
        try ymui.spacer(ctx, @src(), .none);
        var outcome: ?Outcome = null;
        if (try ymui.Button.wide(ctx, @src(), TEXT_CANCEL, .{
            .tag = "ask_cancel",
        })) outcome = .cancel;
        if (try ymui.Button.wide(ctx, @src(), TEXT_DECIDE, .{ .tag = "ask_decide" })) {
            draft.delegated = true;
            draft.text_len = 0;
            outcome = card.primary();
        }
        if (ctx.find_tag("ask_decide")) |id| try ymui.Tooltip.new(id)
            .text(TEXT_DECIDE_TIP)
            .side(.above)
            .show(ctx);
        const back = card.next_visible(-1);
        if (back != card.cur) {
            const options: ymui.Button.Options = .{ .tag = "ask_prev" };
            if (try ymui.Button.wide(ctx, @src(), TEXT_PREVIOUS, options)) card.go_to(back);
        }
        const last = card.next_visible(1) == card.cur;
        const label = if (!last)
            TEXT_NEXT
        else if (card.questions.len > 1) TEXT_SUBMIT_ALL else TEXT_SUBMIT;
        const can = ask.answered(q, &card.drafts[card.cur]);
        const primary_options: ymui.Button.Options = .{
            .tag = "ask_next",
            .variant = .secondary,
            .disabled = !can,
        };
        if (try ymui.Button.wide(ctx, @src(), label, primary_options)) outcome = card.primary();
        ymui.row_end(ctx);
        return outcome;
    }
};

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
    role: ymui.metrics.TextRole,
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
        var pieces: std.ArrayList(ymui.text_wrap.Piece) = .empty;
        const runs = [_]ymui.text_wrap.Run{.{
            .start = 0,
            .len = @intCast(line.len),
            .role = role,
        }};
        ymui.text_wrap.wrap(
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
    role: ymui.metrics.TextRole,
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
    id: ymui.Id,
    content_id: ymui.Id,
    tag: []const u8,
    width: f32,
    height: ymui.element.Sizing,
    clip_y: bool,
    offset_y: f32,
) Error!void {
    try ymui.element.box_open(ctx, id, .{
        .tag = tag,
        .width = .{ .fixed = width },
        .height = height,
        .clip_x = true,
        .clip_y = clip_y,
    });
    const clip_id = try ctx.make_id(@src(), .none);
    var clip = ymui.element.box_declaration(ctx, .{
        .width = .{ .fixed = width },
        .height = height,
        .clip_x = true,
        .clip_y = clip_y,
    });
    clip.clip.child_offset = .{ .x = 0, .y = if (clip_y) -offset_y else 0 };
    try ctx.open(clip_id, clip, .{});
    try ymui.element.box_open(ctx, content_id, .{
        .direction = .column,
        .width = .{ .fixed = width },
        .height = .fit,
    });
}

fn close_scroll_clip(ctx: *Context) void {
    ctx.close();
    ctx.close();
    ctx.close();
}

fn wheel_scroll_box(
    ctx: *Context,
    src: std.lang.SourceLocation,
    id: ymui.Id,
    offset: *f32,
    remainder: *f32,
    limit: f32,
) bool {
    if (limit <= 0) return false;
    const target = ctx.target_of(id) orelse return false;
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    const cell = ctx.metrics.unit == .cell;
    var moved = false;
    for (events) |*event| {
        if (event.handled) continue;
        switch (event.data) {
            .wheel => |wheel| {
                if (ctx.match(event, target, src) != .yes) continue;
                const down, _ = ymui.scroll.wheel_axes(wheel);
                if (!std.math.isFinite(down) or down == 0) continue;
                if (down < 0 and offset.* <= 0) continue;
                if (down > 0 and offset.* >= limit) continue;
                const rows: f32 = @floatFromInt(ymui.scroll.wheel_rows(remainder, down));
                const next = offset.* + ctx.metrics.line * rows;
                const clamped = std.math.clamp(if (cell) @round(next) else next, 0, limit);
                if (clamped != next) remainder.* = 0;
                offset.* = clamped;
                ctx.handle(event, src);
                moved = true;
            },
            else => {},
        }
    }
    return moved;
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
    var decl = ymui.element.box_declaration(ctx, .{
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
        _ = try ymui.label(ctx, @src(), if (top) "▲" else "▼", .{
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
        const color: ymui.command.Rgba = .{
            .r = @intFromFloat(@round(std.math.clamp(base.r, 0, 255))),
            .g = @intFromFloat(@round(std.math.clamp(base.g, 0, 255))),
            .b = @intFromFloat(@round(std.math.clamp(base.b, 0, 255))),
            .a = alpha,
        };
        const band_id = try ctx.make_id(@src(), .{ .number = i });
        const band_decl = ymui.element.box_declaration(ctx, .{
            .width = .{ .fixed = width },
            .height = .{ .fixed = band_h },
            .fill = .surface,
        });
        try ctx.open(band_id, band_decl, .{ .color = .surface, .fill_override = color });
        ctx.close();
    }
}

/// Draws the formatted Markdown preview of the active option (`app_ask.odin:542`, `773`).
fn draw_preview(ctx: *Context, preview_md: []const u8) Error!void {
    _ = try ymui.column_begin(ctx, @src(), .{
        .tag = "ask_preview",
        .width = .grow,
        .padding = .sm,
        .gap = .xs,
        .fill = .code,
        .border = .thin,
        .radius = .inner,
    });
    var lines: markdown.Lines = .init(preview_md, true);
    var drawn: u32 = 0;
    var is_diff = false;
    while (lines.next()) |line| {
        if (drawn >= PREVIEW_LINES_MAX) break;
        const bytes = lines.bytes(line);
        switch (line.kind) {
            .fence => {
                const info = std.mem.trim(u8, bytes, "` \t\r");
                is_diff = std.mem.eql(u8, info, "diff");
                continue;
            },
            .code => {
                if (is_diff) {
                    const color: ymui.command.ColorToken = if (bytes.len > 0)
                        switch (bytes[0]) {
                            '+' => .success,
                            '-' => .danger,
                            else => .text,
                        }
                    else
                        .text;
                    _ = try ymui.label(ctx, @src(), bytes, .{
                        .key = .{ .number = drawn },
                        .role = .mono,
                        .color = color,
                        .wrap = .words,
                    });
                } else {
                    try draw_code_tokens(ctx, bytes, drawn);
                }
            },
            else => {
                var plain_buf: [512]u8 = undefined;
                const bold = std.mem.startsWith(u8, bytes, "**") and
                    std.mem.endsWith(u8, bytes, "**") and bytes.len > 4;
                const shown = if (bold) ask.plain_slice(bytes, &plain_buf) else bytes;
                _ = try ymui.label(ctx, @src(), shown, .{
                    .key = .{ .number = drawn },
                    .role = if (bold) .medium else .small,
                    .color = if (bold) .strong else .text,
                    .wrap = .words,
                });
            },
        }
        drawn += 1;
    }
    ymui.column_end(ctx);
}

const PreviewTokenKind = enum { plain, keyword, string, number, comment, punct };
const PreviewToken = struct { end: usize, kind: PreviewTokenKind };

fn draw_code_tokens(ctx: *Context, line: []const u8, line_key: u32) Error!void {
    _ = try ymui.row_begin(ctx, @src(), .{
        .key = .{ .number = line_key },
        .width = .grow,
        .gap = .none,
        .clip_x = true,
    });
    if (line.len == 0) {
        _ = try ymui.label(ctx, @src(), " ", .{ .role = .mono, .wrap = .none });
        ymui.row_end(ctx);
        return;
    }
    var pos: usize = 0;
    var count: u32 = 0;
    while (pos < line.len and count < PREVIEW_TOKENS_MAX) : (count += 1) {
        const tok = next_preview_token(line, pos);
        const color: ymui.command.ColorToken = switch (tok.kind) {
            .keyword => .accent,
            .string => .success,
            .comment, .punct => .muted,
            .number, .plain => .text,
        };
        _ = try ymui.label(ctx, @src(), line[pos..tok.end], .{
            .key = .{ .number = line_key * PREVIEW_TOKENS_MAX + count },
            .role = .mono,
            .color = color,
            .wrap = .none,
        });
        pos = tok.end;
    }
    ymui.row_end(ctx);
}

fn next_preview_token(line: []const u8, start: usize) PreviewToken {
    const b = line[start];
    if (b == ' ' or b == '\t') {
        var i = start + 1;
        while (i < line.len and (line[i] == ' ' or line[i] == '\t')) : (i += 1) {}
        return .{ .end = i, .kind = .plain };
    }
    if ((b == '-' and start + 1 < line.len and line[start + 1] == '-') or
        (b == '/' and start + 1 < line.len and line[start + 1] == '/') or
        b == '#')
    {
        return .{ .end = line.len, .kind = .comment };
    }
    if (b == '\'' or b == '"' or b == '`') {
        var i = start + 1;
        while (i < line.len) : (i += 1) {
            if (line[i] == '\\' and i + 1 < line.len) {
                i += 1;
                continue;
            }
            if (line[i] == b) {
                i += 1;
                break;
            }
        }
        return .{ .end = i, .kind = .string };
    }
    if (std.ascii.isDigit(b)) {
        var i = start + 1;
        while (i < line.len and (std.ascii.isAlphanumeric(line[i]) or line[i] == '_' or
            line[i] == '.')) : (i += 1)
        {}
        return .{ .end = i, .kind = .number };
    }
    if (std.ascii.isAlphabetic(b) or b == '_') {
        var i = start + 1;
        while (i < line.len and (std.ascii.isAlphanumeric(line[i]) or line[i] == '_')) : (i += 1) {}
        const word = line[start..i];
        return .{ .end = i, .kind = if (is_preview_keyword(word)) .keyword else .plain };
    }
    return .{ .end = start + 1, .kind = .punct };
}

const PREVIEW_KEYWORDS = std.StaticStringMap(void).initComptime(.{
    .{ "SELECT", {} },   .{ "FROM", {} },    .{ "WHERE", {} },  .{ "CREATE", {} },
    .{ "TABLE", {} },    .{ "INDEX", {} },   .{ "INSERT", {} }, .{ "INTO", {} },
    .{ "VALUES", {} },   .{ "UPDATE", {} },  .{ "DELETE", {} }, .{ "DROP", {} },
    .{ "ALTER", {} },    .{ "PRIMARY", {} }, .{ "KEY", {} },    .{ "INTEGER", {} },
    .{ "TEXT", {} },     .{ "REAL", {} },    .{ "BLOB", {} },   .{ "NULL", {} },
    .{ "NOT", {} },      .{ "AND", {} },     .{ "OR", {} },     .{ "JOIN", {} },
    .{ "select", {} },   .{ "from", {} },    .{ "where", {} },  .{ "create", {} },
    .{ "table", {} },    .{ "const", {} },   .{ "var", {} },    .{ "fn", {} },
    .{ "pub", {} },      .{ "return", {} },  .{ "if", {} },     .{ "else", {} },
    .{ "for", {} },      .{ "while", {} },   .{ "struct", {} }, .{ "enum", {} },
    .{ "switch", {} },   .{ "def", {} },     .{ "class", {} },  .{ "import", {} },
    .{ "function", {} }, .{ "let", {} },     .{ "true", {} },   .{ "false", {} },
});

fn is_preview_keyword(word: []const u8) bool {
    return PREVIEW_KEYWORDS.has(word);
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

fn box_pressed(ctx: *Context, id: ymui.Id) bool {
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
    const char_width = ctx.text_size(.small, "x").width;
    return ctx.text_size(.small, label).width + 5 * char_width;
}

/// One chip: icon, label, hover fill, tooltip; click opens file/image or jumps to quote.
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
    const icon: ymui.command.Icon = switch (chip.kind) {
        .quote => .message_square,
        .file => .none,
        .image => .image,
    };
    const file_icon: ?ymui.command.FileIcon = if (chip.kind == .file)
        ymui.command.FileIcon.from_path(chip.target.?.path)
    else
        null;
    const id = try ctx.make_id(@src(), .{ .number = key });
    const hot = chip.ok and if (ctx.target_of(id)) |target| ctx.hovered(target) else false;
    try ymui.element.box_open(ctx, id, .{
        .tag = tag,
        .direction = .row,
        .width_max = width_max,
        .padding_x = .sm,
        .padding_y = .xs,
        .gap = if (file_icon != null) .file_icon_gap else .none,
        .align_y = .center,
        .fill = if (hot) .hover else .raised,
        .radius = .inner,
        .clip_x = true,
    });
    if (file_icon) |fi| {
        _ = try ymui.label(ctx, @src(), "", .{
            .key = .{ .number = key + 10_000 },
            .role = .small,
            .color = if (hot) .strong else if (chip.ok) .muted else .faint,
            .wrap = .none,
            .file_icon = fi,
        });
    }
    _ = try ymui.label(ctx, @src(), chip.label, .{
        .key = .{ .number = key },
        .role = .small,
        .color = if (hot) .strong else if (chip.ok) .text else .faint_text,
        .wrap = .none,
        .icon = icon,
    });
    ymui.box_end(ctx);
    try ymui.Tooltip.new(id).text(chip.tip).side(.above).show(ctx);
    if (!chip.ok) return;
    const target = ctx.target_of(id) orelse return;
    if (ymui.element.clicked(ctx, @src(), target)) {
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
    if (recommended.len == 0 or q.recommend_why.len == 0) return q.why;
    const line = try arena.print("**{s}: {s}** — {s}", .{
        TEXT_RECOMMENDED,
        recommended,
        q.recommend_why,
    });
    if (q.why.len == 0) return line;
    return arena.print("{s}\n\n{s}", .{ q.why, line });
}
