//! The ask_user card's questions and the user's draft answers. The runner opens one
//! `request/dialog` select whose title is TITLE and the questions as JSON
//! (server/src/runner/ask_card.zig); one reply answers them all:
//! `{"answers":[{"picked":[0,2],"text":""}, ...]}` (option indexes, or the user's own text).
//! The rules of the card are here; each client draws it. Reference: src/agent/ask.odin at
//! a0301b53d, where the reference GUI keeps the same rules.

const std = @import("std");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const assert = std.debug.assert;

pub const TITLE = "ymir.ask_user ";
/// The options of one question (sections and a filter make many usable).
pub const OPTIONS_MAX = 500;
/// From this many options the card shows a filter field.
pub const FILTER_AT = 12;
/// The refs of one question or option.
pub const REFS_MAX = 6;
/// The quick-pick values of one number question (ask_card.PRESETS_MAX).
pub const PRESETS_MAX = 6;
/// The questions of one card: the server sends at most this many (ask_card.QUESTIONS_MAX).
pub const QUESTIONS_MAX = 20;
/// The bytes of one typed answer.
pub const TEXT_BYTES_MAX = 4096;
/// The question/answer pairs parsed from an `ask_user` tool result.
pub const PAIRS_MAX = QUESTIONS_MAX;

/// One question and its answer, read back from an `ask_user` tool result.
pub const Pair = struct {
    question: []const u8 = "",
    answer: []const u8 = "",
};

const SPACES = " \t\r\n\x0b\x0c";

/// confirm: Yes / No; number: a value in [number_min, number_max]; rank: the options put in
/// order; text: typed only.
pub const Kind = enum { choice, confirm, number, rank, text };

/// How a number is entered: a slider, a typed field, or the two together.
pub const NumberInputMode = enum { slider, input, both };

pub const PreviewKind = enum { none, code, diff, command, text, image };

/// Where a question or an option comes from: a quote of an earlier message or tool output, a
/// file (path or path:line), an image path; note: a few words on what it is.
pub const Ref = struct {
    quote: []const u8 = "",
    file: []const u8 = "",
    image: []const u8 = "",
    note: []const u8 = "",
};

/// What an option shows beside it: code, a diff, a command, text, or an image (path).
pub const Preview = struct {
    kind: PreviewKind = .none,
    text: []const u8 = "",
    lang: []const u8 = "",
    path: []const u8 = "",
};

pub const Option = struct {
    /// One sanitized line.
    label: []const u8,
    description: []const u8 = "",
    refs: []const Ref = &.{},
    /// The model's pick: preselected; its reason is `Question.recommend_why`.
    recommended: bool = false,
    /// A heading the option is listed under ("": none).
    section: []const u8 = "",
    preview: Preview = .{},
};

pub const Question = struct {
    /// The short label above the question; "": none.
    header: []const u8 = "",
    /// Markdown, line breaks kept.
    question: []const u8 = "",
    /// The request's `context`: why the model asks, what it knows ("": none).
    why: []const u8 = "",
    refs: []const Ref = &.{},
    options: []const Option = &.{},
    /// Checkboxes: several options.
    multi: bool = false,
    /// The user may type an answer.
    allow_other: bool = false,
    kind: Kind = .choice,
    /// Why the recommended option ("": none).
    recommend_why: []const u8 = "",
    /// A stable name: "remember" answers the same key by itself next time ("": cannot).
    key: []const u8 = "",
    /// Shown only when this earlier question was answered with one of `show_labels`
    /// (null: always).
    show_if: ?u32 = null,
    show_labels: []const []const u8 = &.{},
    number_min: f64 = 0,
    number_max: f64 = 100,
    number_step: f64 = 1,
    number_default: f64 = 0,
    input: NumberInputMode = .both,
    /// Quick picks of a number, each finite and in [number_min, number_max].
    presets: []const f64 = &.{},
    unit: []const u8 = "",
};

/// What the user has given for one question so far.
pub const Draft = struct {
    /// Per option: picked.
    picked: []bool = &.{},
    /// The typed answer: `text_len` bytes of `text_bytes`.
    text_bytes: []u8 = &.{},
    text_len: u32 = 0,
    number: f64 = 0,
    /// Rank: option indexes, first = most.
    order: []u32 = &.{},
    /// Answer this key by itself next time.
    remember: bool = false,
    /// "You decide": the model chooses.
    delegated: bool = false,

    pub fn text(draft: *const Draft) []const u8 {
        return draft.text_bytes[0..draft.text_len];
    }
};

/// The questions of a select title; null when it is a plain select, or the JSON is broken
/// (then it shows as one). The questions live in `arena`.
pub fn parse(arena: Allocator, title: []const u8) Allocator.Error!?[]const Question {
    if (!std.mem.startsWith(u8, title, TITLE)) return null;
    const root = std.json.parseFromSliceLeaky(Value, arena, title[TITLE.len..], .{
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const list = array_of(field(root, "questions"));
    const count = @min(list.len, QUESTIONS_MAX);
    var questions: std.ArrayList(Question) = try .initCapacity(arena, count);
    for (list[0..count]) |value| {
        questions.appendAssumeCapacity(try read_question(arena, value, questions.items.len));
    }
    if (questions.items.len == 0) return null;
    return questions.items;
}

/// One question; `earlier`: the questions before it (a `show_if` names only those).
fn read_question(arena: Allocator, x: Value, earlier: usize) Allocator.Error!Question {
    const question_text = string_of(field(x, "question"));
    var q: Question = .{
        .header = try sanitize_status(arena, string_of(field(x, "header")), false),
        .question = std.mem.trimEnd(u8, try sanitize_text(arena, question_text), SPACES),
        .why = std.mem.trim(u8, try sanitize_text(arena, string_of(field(x, "context"))), SPACES),
        .refs = try read_refs(arena, field(x, "refs")),
        .multi = bool_of(field(x, "multi")),
        .allow_other = bool_of(field(x, "allow_other")),
        .recommend_why = std.mem.trim(
            u8,
            try sanitize_text(arena, string_of(field(x, "recommendation"))),
            SPACES,
        ),
        .key = try sanitize_status(arena, string_of(field(x, "key")), false),
        .unit = try sanitize_status(arena, string_of(field(x, "unit")), false),
    };
    q.kind = std.meta.stringToEnum(Kind, string_of(field(x, "kind"))) orelse .choice;
    if (field(x, "show_if")) |condition| {
        const answered_at = number_of(condition, -1);
        const named_at = number_of(field(condition, "question"), -1);
        if (answered_at >= 0) {
            q.show_if = index_below(answered_at, earlier); // answered at all
        } else if (named_at >= 0) {
            q.show_if = index_below(named_at, earlier);
            const labels = array_of(field(condition, "answers"));
            const shown = try arena.alloc([]const u8, labels.len);
            for (labels, shown) |label, *out| out.* = string_of(label);
            if (q.show_if != null) q.show_labels = shown;
        }
    }
    q.number_min = number_of(field(x, "min"), 0);
    q.number_max = number_of(field(x, "max"), 100);
    q.number_step = number_of(field(x, "step"), 1);
    if (q.number_max < q.number_min) std.mem.swap(f64, &q.number_min, &q.number_max);
    if (q.number_step <= 0) q.number_step = 1;
    // The server refuses an unknown mode; a client that still sees one offers both controls.
    q.input = std.meta.stringToEnum(NumberInputMode, string_of(field(x, "input"))) orelse .both;
    q.presets = try read_presets(arena, x, &q);
    q.number_default = std.math.clamp(
        number_of(field(x, "default"), q.number_min),
        q.number_min,
        q.number_max,
    );
    const values = array_of(field(x, "options"));
    const count = @min(values.len, OPTIONS_MAX);
    var options: std.ArrayList(Option) = try .initCapacity(arena, @max(count, 2));
    for (values[0..count]) |o| {
        const preview = field(o, "preview");
        const raw_label = switch (o) {
            .string => |raw| raw,
            else => string_of(field(o, "label")),
        };
        const clean_label = try sanitize_status(arena, raw_label, false);
        const clean_desc = try sanitize_status(arena, string_of(field(o, "description")), false);
        const label = if (clean_label.len > 0)
            clean_label
        else if (clean_desc.len > 0)
            clean_desc
        else
            "—";
        options.appendAssumeCapacity(.{
            .label = label,
            .description = if (clean_label.len > 0) clean_desc else "",
            .refs = try read_refs(arena, field(o, "refs")),
            .recommended = bool_of(field(o, "recommended")),
            .section = try sanitize_status(arena, string_of(field(o, "section")), false),
            .preview = .{
                .kind = std.meta.stringToEnum(PreviewKind, string_of(field(preview, "kind"))) orelse
                    .none,
                .text = string_of(field(preview, "text")),
                .lang = string_of(field(preview, "lang")),
                .path = string_of(field(preview, "path")),
            },
        });
    }
    switch (q.kind) {
        .confirm => {
            if (options.items.len == 0) {
                options.appendAssumeCapacity(.{ .label = "Yes" });
                options.appendAssumeCapacity(.{ .label = "No" });
            }
            q.multi = false;
        },
        .text => q.allow_other = true,
        .number, .rank, .choice => {},
    }
    if (q.kind == .rank and options.items.len < 2) q.kind = .choice;
    // Nothing to pick: the user's own text is the only answer.
    if (options.items.len == 0 and q.kind != .number) q.allow_other = true;
    if (!q.multi) {
        // A radio: one recommended at most.
        var seen = false;
        for (options.items) |*option| {
            if (!option.recommended) continue;
            if (seen) option.recommended = false;
            seen = true;
        }
    }
    q.options = options.items;
    return q;
}

/// The quick picks of a number question. A bound that the request does not set moves to hold
/// them; a pick outside a set bound is dropped, as the server refuses it.
fn read_presets(arena: Allocator, x: Value, q: *Question) Allocator.Error![]const f64 {
    if (q.kind != .number) return &.{};
    const list = array_of(field(x, "presets"));
    const has_min = is_number(field(x, "min"));
    const has_max = is_number(field(x, "max"));
    var presets: std.ArrayList(f64) = try .initCapacity(arena, @min(list.len, PRESETS_MAX));
    for (list) |value| {
        if (presets.items.len == PRESETS_MAX) break;
        const preset = number_of(value, std.math.nan(f64));
        if (!std.math.isFinite(preset)) continue;
        if (has_min and preset < q.number_min) continue;
        if (has_max and preset > q.number_max) continue;
        q.number_min = @min(q.number_min, preset);
        q.number_max = @max(q.number_max, preset);
        presets.appendAssumeCapacity(preset);
    }
    return presets.items;
}

fn read_refs(arena: Allocator, value: ?Value) Allocator.Error![]const Ref {
    const list = array_of(value);
    const count = @min(list.len, REFS_MAX);
    var refs: std.ArrayList(Ref) = try .initCapacity(arena, count);
    for (list[0..count]) |x| {
        const ref: Ref = .{
            .quote = std.mem.trim(u8, string_of(field(x, "quote")), SPACES),
            .file = try sanitize_status(arena, string_of(field(x, "file")), false),
            .image = try sanitize_status(arena, string_of(field(x, "image")), false),
            .note = try sanitize_status(arena, string_of(field(x, "note")), false),
        };
        if (ref.quote.len == 0 and ref.file.len == 0 and ref.image.len == 0) continue;
        refs.appendAssumeCapacity(ref);
    }
    return refs.items;
}

/// A draft's first state: the recommended options picked, a rank in the given order, a number
/// at its default.
pub fn draft_init(arena: Allocator, q: Question) Allocator.Error!Draft {
    var draft: Draft = .{
        .picked = try arena.alloc(bool, q.options.len),
        .text_bytes = try arena.alloc(u8, TEXT_BYTES_MAX),
    };
    @memset(draft.picked, false);
    switch (q.kind) {
        .rank => {
            draft.order = try arena.alloc(u32, q.options.len);
            for (draft.order, 0..) |*slot, index| slot.* = @intCast(index);
        },
        .number => draft.number = q.number_default,
        .choice, .confirm, .text => for (q.options, draft.picked) |option, *picked| {
            picked.* = option.recommended;
        },
    }
    return draft;
}

pub fn is_picked(draft: *const Draft, index: usize) bool {
    return index < draft.picked.len and draft.picked[index];
}

fn any_picked(draft: *const Draft) bool {
    return std.mem.findScalar(bool, draft.picked, true) != null;
}

/// The user's own text counts only when the question takes one and it is not blank.
pub fn custom(q: Question, draft: *const Draft) []const u8 {
    return if (q.allow_other) std.mem.trim(u8, draft.text(), SPACES) else "";
}

/// Next and Submit are enabled, and Enter moves on, only for an answered question.
pub fn answered(q: Question, draft: *const Draft) bool {
    if (draft.delegated) return true;
    switch (q.kind) {
        // A default value or the given order is an answer.
        .number, .rank => return true,
        .choice, .confirm, .text => {},
    }
    return custom(q, draft).len > 0 or any_picked(draft);
}

/// Question `index` is shown: always, or when the question it depends on (shown itself) got
/// one of its answers. Each step goes to an earlier question, so the walk ends.
pub fn visible(questions: []const Question, drafts: []const Draft, index: usize) bool {
    assert(questions.len == drafts.len);
    var at = index;
    var steps: usize = 0;
    while (steps <= questions.len) : (steps += 1) {
        const q = questions[at];
        const dependency = q.show_if orelse return true;
        if (dependency >= at) return true;
        const draft = &drafts[dependency];
        const asked = questions[dependency];
        if (!answered(asked, draft) or draft.delegated) return false;
        if (q.show_labels.len > 0 and !names_answer(q.show_labels, asked, draft)) return false;
        at = dependency;
    }
    unreachable;
}

/// One of `labels` is a picked option of `asked`, or the typed answer.
fn names_answer(labels: []const []const u8, asked: Question, draft: *const Draft) bool {
    for (asked.options, 0..) |option, index| {
        if (!is_picked(draft, index)) continue;
        for (labels) |label| {
            if (std.ascii.eqlIgnoreCase(label, option.label)) return true;
        }
    }
    const typed_text = custom(asked, draft);
    if (typed_text.len == 0) return false;
    for (labels) |label| {
        if (std.ascii.eqlIgnoreCase(label, typed_text)) return true;
    }
    return false;
}

/// A click or a digit on option `index`: a radio picks it, a checkbox flips it. Either way the
/// typed answer goes. True when a single-select question was answered by it (auto-advance).
pub fn toggle(q: Question, draft: *Draft, index: usize) bool {
    if (index >= q.options.len or q.kind == .rank or q.kind == .number) return false;
    assert(draft.picked.len == q.options.len);
    draft.text_len = 0;
    draft.delegated = false;
    if (q.multi) {
        draft.picked[index] = !draft.picked[index];
        return false;
    }
    @memset(draft.picked, false);
    draft.picked[index] = true;
    return true;
}

/// After the field took text: a typed answer replaces the picked options.
pub fn typed(q: Question, draft: *Draft) void {
    if (custom(q, draft).len == 0) return;
    @memset(draft.picked, false);
    draft.delegated = false;
}

/// Rank: the option at position `from` moves to position `to`.
pub fn move(draft: *Draft, from: usize, to: usize) void {
    if (from >= draft.order.len or to >= draft.order.len or from == to) return;
    const item = draft.order[from];
    if (from < to) {
        @memmove(draft.order[from..to], draft.order[from + 1 .. to + 1]);
    } else {
        @memmove(draft.order[to + 1 .. from + 1], draft.order[to..from]);
    }
    draft.order[to] = item;
}

/// Number: one step up (+1) or down (-1), kept in range.
pub fn step(q: Question, draft: *Draft, direction: i32) void {
    const delta = @as(f64, @floatFromInt(direction)) * q.number_step;
    draft.number = std.math.clamp(draft.number + delta, q.number_min, q.number_max);
}

/// A whole number without decimals, else two; then the unit.
pub fn number_text(w: *std.Io.Writer, q: Question, number: f64) std.Io.Writer.Error!void {
    const whole = @abs(number) < 1e15 and number == @trunc(number);
    if (whole) {
        const integer: i64 = @intFromFloat(number);
        try w.print("{d}", .{integer});
    } else try w.print("{d:.2}", .{number});
    if (q.unit.len > 0) try w.print(" {s}", .{q.unit});
}

/// The answer as text: the typed one, else the picked labels (", " between).
pub fn answer_text(arena: Allocator, q: Question, draft: *const Draft) Allocator.Error![]const u8 {
    if (draft.delegated) return "(left to the agent)";
    const own = custom(q, draft);
    if (own.len > 0) return own;
    var out: std.Io.Writer.Allocating = .init(arena);
    write_answer(&out.writer, q, draft) catch return error.OutOfMemory;
    return out.written();
}

fn write_answer(w: *std.Io.Writer, q: Question, draft: *const Draft) std.Io.Writer.Error!void {
    switch (q.kind) {
        .number => try number_text(w, q, draft.number),
        .rank => for (draft.order, 0..) |option, position| {
            if (position > 0) try w.writeAll(" > ");
            try w.writeAll(q.options[option].label);
        },
        .choice, .confirm, .text => {
            var count: u32 = 0;
            for (q.options, 0..) |option, index| {
                if (!is_picked(draft, index)) continue;
                if (count > 0) try w.writeAll(", ");
                try w.writeAll(option.label);
                count += 1;
            }
        },
    }
}

/// The select's value for the agent: one answer per question.
pub fn reply(
    arena: Allocator,
    questions: []const Question,
    drafts: []const Draft,
) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    write_reply(&out.writer, questions, drafts) catch return error.OutOfMemory;
    return out.written();
}

fn write_reply(
    w: *std.Io.Writer,
    questions: []const Question,
    drafts: []const Draft,
) std.Io.Writer.Error!void {
    try w.writeAll("{\"answers\":[");
    for (questions, drafts, 0..) |q, *draft, index| {
        if (index > 0) try w.writeByte(',');
        if (!visible(questions, drafts, index)) {
            try w.writeAll("{\"picked\":[],\"text\":\"\",\"skipped\":true}");
            continue;
        }
        const own = if (draft.delegated) "" else custom(q, draft);
        try w.writeAll("{\"picked\":[");
        const listed = own.len == 0 and !draft.delegated and
            (q.kind == .choice or q.kind == .confirm or q.kind == .text);
        if (listed) {
            var count: u32 = 0;
            for (0..q.options.len) |option| {
                if (!is_picked(draft, option)) continue;
                if (count > 0) try w.writeByte(',');
                try w.print("{d}", .{option});
                count += 1;
            }
        }
        try w.writeAll("],\"text\":");
        try std.json.Stringify.encodeJsonString(own, .{}, w);
        if (!draft.delegated and own.len == 0) {
            if (q.kind == .number) try w.print(",\"number\":{d}", .{draft.number});
            if (q.kind == .rank) {
                try w.writeAll(",\"order\":[");
                for (draft.order, 0..) |option, position| {
                    if (position > 0) try w.writeByte(',');
                    try w.print("{d}", .{option});
                }
                try w.writeByte(']');
            }
        }
        if (draft.delegated) try w.writeAll(",\"delegated\":true");
        if (draft.remember and q.key.len > 0) try w.writeAll(",\"remember\":true");
        try w.writeByte('}');
    }
    try w.writeAll("]}");
}

/// Strips simple Markdown markers (`**`, `__`, `` ` ``) for plain ask labels.
/// reference: src/gui/app_ask.odin:700 (`ask_plain`)
pub fn plain(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '`') {
            i += 1;
            continue;
        }
        if (i + 1 < text.len and
            ((text[i] == '*' and text[i + 1] == '*') or
                (text[i] == '_' and text[i + 1] == '_')))
        {
            i += 2;
            continue;
        }
        try w.writeByte(text[i]);
        i += 1;
    }
}

/// Strips simple Markdown markers into `buffer`; a longer string is cut at the buffer end.
pub fn plain_slice(text: []const u8, buffer: []u8) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    plain(&writer, text) catch |err| switch (err) {
        error.WriteFailed => {},
    };
    return writer.buffered();
}

const LEGACY_PREFIXES = [_][]const u8{ "User chose: ", "User answered: " };
const RESULT_HEADER = "The user answered:";

/// The pairs of an `ask_user` result: `"The user answered:"` then `"Q: …"` / `"A: …"` lines,
/// further lines indented by two spaces; older sessions say `"User chose: X"` /
/// `"User answered: X"`. Empty for a dismissal or an error.
/// reference: src/agent/ask.odin:572 (`ask_pairs`)
pub fn parse_pairs(arena: Allocator, output: []const u8) Allocator.Error![]const Pair {
    const trimmed = std.mem.trim(u8, output, SPACES);
    for (LEGACY_PREFIXES) |prefix| {
        if (std.mem.startsWith(u8, trimmed, prefix)) {
            const one = try arena.alloc(Pair, 1);
            one[0] = .{ .question = "", .answer = trimmed[prefix.len..] };
            return one;
        }
    }
    if (!std.mem.startsWith(u8, trimmed, RESULT_HEADER)) return &.{};
    var out: std.ArrayList(Pair) = .empty;
    const Active = enum { none, question, answer };
    var active: Active = .none;
    var lines = std.mem.splitScalar(u8, trimmed, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (std.mem.startsWith(u8, line, "Q: ")) {
            if (out.items.len >= PAIRS_MAX) break;
            try out.append(arena, .{ .question = line[3..], .answer = "" });
            active = .question;
        } else if (std.mem.startsWith(u8, line, "A: ") and out.items.len > 0) {
            out.items[out.items.len - 1].answer = line[3..];
            active = .answer;
        } else if (std.mem.startsWith(u8, line, "  ") and active != .none) {
            const pair = &out.items[out.items.len - 1];
            const dst = switch (active) {
                .question => &pair.question,
                .answer => &pair.answer,
                .none => unreachable,
            };
            dst.* = try arena.print("{s}\n{s}", .{ dst.*, line[2..] });
        }
    }
    return out.items;
}

/// True when `output` parses to at least one question/answer pair (without allocating).
pub fn has_pairs(output: []const u8) bool {
    const trimmed = std.mem.trim(u8, output, SPACES);
    for (LEGACY_PREFIXES) |prefix| {
        if (std.mem.startsWith(u8, trimmed, prefix)) return true;
    }
    if (!std.mem.startsWith(u8, trimmed, RESULT_HEADER)) return false;
    var lines = std.mem.splitScalar(u8, trimmed, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (std.mem.startsWith(u8, line, "Q: ")) return true;
    }
    return false;
}

/// Writes `text` as one line: runs of `\r`, `\n`, `\t`, `' '` become one space, trimmed.
pub fn write_one_line(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    const trimmed = std.mem.trim(u8, text, SPACES);
    var in_space = false;
    for (trimmed) |byte| {
        if (byte == ' ' or byte == '\t' or byte == '\r' or byte == '\n') {
            in_space = true;
            continue;
        }
        if (in_space) {
            try w.writeByte(' ');
            in_space = false;
        }
        try w.writeByte(byte);
    }
}

/// Summarizes the answers of an `ask_user` tool output on the collapsed row, separated by
/// `" · "`. Empty when the output holds no parsed answers.
/// reference: src/gui/app_ask.odin:707 (`ask_row_answer`)
pub fn row_answer(w: *std.Io.Writer, output: []const u8) std.Io.Writer.Error!void {
    const trimmed = std.mem.trim(u8, output, SPACES);
    for (LEGACY_PREFIXES) |prefix| {
        if (std.mem.startsWith(u8, trimmed, prefix)) {
            return write_one_line(w, trimmed[prefix.len..]);
        }
    }
    if (!std.mem.startsWith(u8, trimmed, RESULT_HEADER)) return;
    const Active = enum { none, question, answer };
    var active: Active = .none;
    var pair_count: u32 = 0;
    var wrote_answer = false;
    var lines = std.mem.splitScalar(u8, trimmed, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (std.mem.startsWith(u8, line, "Q: ")) {
            if (pair_count >= PAIRS_MAX) break;
            if (pair_count > 0) try w.writeAll(" · ");
            pair_count += 1;
            active = .question;
            wrote_answer = false;
        } else if (std.mem.startsWith(u8, line, "A: ") and pair_count > 0) {
            active = .answer;
            const part = std.mem.trim(u8, line[3..], SPACES);
            if (part.len > 0) {
                try write_one_line(w, part);
                wrote_answer = true;
            }
        } else if (std.mem.startsWith(u8, line, "  ") and active == .answer) {
            const part = std.mem.trim(u8, line[2..], SPACES);
            if (part.len > 0) {
                if (wrote_answer) try w.writeByte(' ');
                try write_one_line(w, part);
                wrote_answer = true;
            }
        }
    }
}

/// The options shown, in order: a rank's current order, else the options matching `filter`
/// (case-insensitive substring over label, description and section; all when `filter` is blank).
/// reference: src/gui/app_ask.odin:743 (`ask_shown_opts`)
pub fn shown_options(
    q: Question,
    draft: *const Draft,
    filter: []const u8,
    out: []u32,
) []u32 {
    assert(out.len >= q.options.len);
    if (q.kind == .rank and draft.order.len == q.options.len) {
        @memcpy(out[0..q.options.len], draft.order);
        return out[0..q.options.len];
    }
    const needle = std.mem.trim(u8, filter, SPACES);
    var count: usize = 0;
    for (q.options, 0..) |option, index| {
        if (needle.len > 0 and !option_matches(option, needle)) continue;
        out[count] = @intCast(index);
        count += 1;
    }
    return out[0..count];
}

/// Case-insensitive match of `needle` inside `"<label> <description> <section>"`.
fn option_matches(option: Option, needle: []const u8) bool {
    const parts = [_][]const u8{ option.label, " ", option.description, " ", option.section };
    var total: usize = 0;
    for (parts) |part| total += part.len;
    if (needle.len > total) return false;
    var start: usize = 0;
    while (start + needle.len <= total) : (start += 1) {
        var matched = true;
        for (needle, 0..) |want, offset| {
            const got = joined_byte(&parts, start + offset);
            if (std.ascii.toLower(got) != std.ascii.toLower(want)) {
                matched = false;
                break;
            }
        }
        if (matched) return true;
    }
    return false;
}

fn joined_byte(parts: *const [5][]const u8, index: usize) u8 {
    var at = index;
    for (parts) |part| {
        if (at < part.len) return part[at];
        at -= part.len;
    }
    unreachable;
}

/// Whether option `index` of `q` carries a preview.
/// reference: src/gui/app_ask.odin:764 (`ask_preview_opt.has`)
pub fn has_preview(q: Question, index: usize) bool {
    return index < q.options.len and q.options[index].preview.kind != .none;
}

/// The option whose preview shows: the highlighted one, else the first picked, else the
/// recommended one; null when none or the chosen option itself has no preview.
/// reference: src/gui/app_ask.odin:763 (`ask_preview_opt`)
pub fn preview_opt(q: Question, draft: *const Draft, hi: ?u32) ?u32 {
    if (hi) |index| {
        if (index < q.options.len) return if (has_preview(q, index)) index else null;
    }
    for (0..q.options.len) |index| {
        if (is_picked(draft, index)) {
            return if (has_preview(q, index)) @intCast(index) else null;
        }
    }
    for (q.options, 0..) |option, index| {
        if (option.recommended and has_preview(q, index)) return @intCast(index);
    }
    return null;
}

/// An option's preview as Markdown: code, diff or command in a fenced block, an image, or text.
/// reference: src/gui/app_ask.odin:773 (`ask_preview_md`)
pub fn preview_markdown(
    arena: Allocator,
    q: Question,
    index: ?u32,
) Allocator.Error![]const u8 {
    const at = index orelse return "";
    if (at >= q.options.len) return "";
    const option = q.options[at];
    const p = option.preview;
    return switch (p.kind) {
        .none => "",
        .image => arena.print("![{s}]({s})", .{
            option.label,
            if (p.path.len > 0) p.path else p.text,
        }),
        .text => p.text,
        .code, .diff, .command => {
            const lang = if (p.lang.len > 0)
                p.lang
            else if (p.kind == .diff)
                "diff"
            else if (p.kind == .command)
                "sh"
            else
                "";
            return arena.print("**{s}**\n```{s}\n{s}\n```", .{
                option.label,
                lang,
                std.mem.trimEnd(u8, p.text, SPACES),
            });
        },
    };
}

// JSON fields: an absent field, or one of another type, reads as empty.

fn field(value: ?Value, name: []const u8) ?Value {
    const given = value orelse return null;
    if (given != .object) return null;
    return given.object.get(name);
}

fn string_of(value: ?Value) []const u8 {
    const given = value orelse return "";
    return if (given == .string) given.string else "";
}

fn bool_of(value: ?Value) bool {
    const given = value orelse return false;
    return given == .bool and given.bool;
}

fn array_of(value: ?Value) []const Value {
    const given = value orelse return &.{};
    return if (given == .array) given.array.items else &.{};
}

fn number_of(value: ?Value, default: f64) f64 {
    const given = value orelse return default;
    return switch (given) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        else => default,
    };
}

fn is_number(value: ?Value) bool {
    const given = value orelse return false;
    return given == .integer or given == .float;
}

/// The index `number` names when it is below `limit`; null: not an earlier question.
fn index_below(number: f64, limit: usize) ?u32 {
    assert(number >= 0);
    if (number >= @as(f64, @floatFromInt(limit))) return null;
    return @intFromFloat(number);
}

// Text from the model: escape sequences, controls and invisible marks go. Reference:
// sanitize_status and sanitize_text in src/agent/adapter.odin at a0301b53d.

/// One line: every run of white space is one space, trimmed; `keep_space` keeps spaces and
/// makes a tab four spaces (one line of a longer text).
fn sanitize_status(
    arena: Allocator,
    text: []const u8,
    keep_space: bool,
) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = try .initCapacity(arena, text.len);
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == 0x1b) {
            i += 1;
            if (i >= text.len) break;
            switch (text[i]) {
                '[' => i = skip_csi(text, i + 1),
                ']', 'P', 'X', '^', '_' => i = skip_st(text, i + 1),
                0x20...0x2f => {
                    while (i < text.len and text[i] >= 0x20 and text[i] <= 0x2f) i += 1;
                    if (i < text.len and text[i] >= 0x30 and text[i] <= 0x7e) i += 1;
                },
                // The next byte starts its own sequence, or becomes a space.
                0x1b, '\t', '\n', '\r' => {},
                else => i += 1,
            }
            continue;
        }
        const length = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const end = @min(i + length, text.len);
        const codepoint: ?u21 = std.unicode.utf8Decode(text[i..end]) catch null;
        i = if (codepoint == null) i + 1 else end;
        const cp = codepoint orelse continue;
        if (keep_space and cp == ' ') {
            try out.append(arena, ' ');
        } else if (keep_space and cp == '\t') {
            try out.appendSlice(arena, "    ");
        } else if (cp == '\t' or cp == '\n' or cp == '\r' or cp == ' ') {
            if (out.items.len > 0 and out.items[out.items.len - 1] != ' ') {
                try out.append(arena, ' ');
            }
        } else if (cp == 0x9b) {
            i = skip_csi(text, i);
        } else if (!hidden_codepoint(cp)) {
            var bytes: [4]u8 = undefined;
            const count = std.unicode.utf8Encode(cp, &bytes) catch unreachable;
            try out.appendSlice(arena, bytes[0..count]);
        }
    }
    return if (keep_space) out.items else std.mem.trim(u8, out.items, " ");
}

/// Controls, private use, and the marks that hide or reorder text.
fn hidden_codepoint(cp: u21) bool {
    return cp < 0x20 or (cp >= 0x7f and cp <= 0x9f) or (cp >= 0xe000 and cp <= 0xf8ff) or
        cp >= 0xf0000 or cp == 0x200b or cp == 0xfeff or (cp >= 0x202a and cp <= 0x202e) or
        (cp >= 0x2066 and cp <= 0x2069) or cp == 0x200e or cp == 0x200f or cp == 0x061c or
        cp == 0x2060 or cp == 0xad or (cp >= 0xe0000 and cp < 0xf0000);
}

/// Just past the CSI introducer: parameters, intermediates, one final byte.
fn skip_csi(text: []const u8, start: usize) usize {
    var i = start;
    while (i < text.len and text[i] >= 0x20 and text[i] <= 0x3f) i += 1;
    if (i < text.len and text[i] >= 0x40 and text[i] <= 0x7e) i += 1;
    return i;
}

/// Up to and including BEL or ESC \ (ST).
fn skip_st(text: []const u8, start: usize) usize {
    var i = start;
    while (i < text.len) : (i += 1) {
        if (text[i] == 0x07) return i + 1;
        if (text[i] == 0x1b and i + 1 < text.len and text[i + 1] == '\\') return i + 2;
    }
    return i;
}

/// Text of many lines: each line goes through `sanitize_status` on its own, so an open escape
/// cannot take the next lines; line breaks and indentation stay. \r\n and \r are line breaks.
fn sanitize_text(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = try .initCapacity(arena, text.len);
    var start: usize = 0;
    var first = true;
    while (start <= text.len) {
        const rest = text[start..];
        const end = std.mem.findAny(u8, rest, "\r\n") orelse rest.len;
        if (!first) try out.append(arena, '\n');
        first = false;
        try out.appendSlice(arena, try sanitize_status(arena, rest[0..end], true));
        if (end == rest.len) break;
        const crlf = rest[end] == '\r' and end + 1 < rest.len and rest[end + 1] == '\n';
        start += end + @as(usize, if (crlf) 2 else 1);
    }
    return out.items;
}

const testing = std.testing;

test "ask: a number question reads its input mode and presets" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const questions = (try parse(arena_state.allocator(), TITLE ++
        \\{"questions":[
        \\{"question":"Rate?","kind":"number"},
        \\{"question":"Rate?","kind":"number","input":"slider","min":0,"max":1,"presets":[0.25,2]},
        \\{"question":"Port?","kind":"number","input":"input","min":1,"presets":[80,8080]},
        \\{"question":"Rate?","kind":"number","input":"both","presets":[1,2,3,4,5,6,7]},
        \\{"question":"Rate?","kind":"number","input":"dial","presets":["1",1e999]},
        \\{"question":"Name?","kind":"text","presets":[1]}]}
    )) orelse return error.NotAsk;
    for ([_]NumberInputMode{ .both, .slider, .input, .both, .both, .both }, questions) |mode, q|
        try testing.expectEqual(mode, q.input);
    const presets = [_][]const f64{
        &.{}, &.{0.25}, &.{ 80, 8080 }, &.{ 1, 2, 3, 4, 5, 6 }, &.{}, &.{},
    };
    for (presets, questions) |expected, q| try testing.expectEqualSlices(f64, expected, q.presets);
    // A preset widens a bound that the call did not set, so that the answer can be the preset.
    try testing.expectEqual(1, questions[2].number_min);
    try testing.expectEqual(8080, questions[2].number_max);
    try testing.expectEqual(1, questions[1].number_max);
}
