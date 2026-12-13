//! The positions of the text edits (words, code words, lines) and the undo history of an input.
//! Pure: no context and no clock; the caller passes the time.
//!
//! Words follow the word boundaries of Unicode text segmentation (UAX #29) on the classes this
//! file knows: "don't", "foo.bar", "3.14" and "bar_baz" are one word, each ideograph is one, and
//! a run of punctuation or of spaces is one word. Code words split more: each punctuation mark is
//! one, and a run of letters and digits splits at Camel|Case and HTTP|Server.

const std = @import("std");

const assert = std.debug.assert;

/// The bytes from `start` to `end` of a text.
pub const Range = struct {
    start: u32,
    end: u32,
};

pub const Direction = enum(i8) { backward = -1, none = 0, forward = 1 };

/// The code word scope at `caret` (an @mention), or null: in it the word keys step code words.
pub const WordScope = *const fn (text: []const u8, caret: u32) ?Range;

/// How word and line editing keys behave in a text field or editor.
pub const WordEditMode = enum(u8) {
    /// Alt/Ctrl steps sub-words (`code_word_target`) across all text; Cmd jumps to line start/end.
    granular,
    /// Standard OS bindings: Alt/Ctrl steps whole words (sub-words inside a word scope);
    /// Cmd jumps to line start/end.
    default,
};

/// The atomic tokens (chips) of a text. A delete takes a chip whole, and the caret does not stop
/// inside one.
pub const Chips = struct {
    /// What `find` reads besides the text (the known tokens); null when it reads nothing else.
    context: ?*const anyopaque = null,
    find: *const fn (context: ?*const anyopaque, text: []const u8, from: u32) ?Range,

    /// The first chip of `text` that starts at or after `from`, or null.
    pub fn next(chips: Chips, text: []const u8, from: u32) ?Range {
        return chips.find(chips.context, text, from);
    }
};

/// The bytes a word step reads on each side of the caret: a longer word ends there.
pub const WORD_WINDOW: u32 = 4096;

pub fn previous_boundary(bytes: []const u8, at: u32) u32 {
    if (at == 0) return 0;
    var index = at - 1;
    for (0..3) |_| {
        if (index == 0) break;
        if (bytes[index] & 0xc0 != 0x80) break;
        index -= 1;
    }
    return index;
}

pub fn next_boundary(bytes: []const u8, at: u32) u32 {
    if (at >= bytes.len) return @intCast(bytes.len);
    const length = std.unicode.utf8ByteSequenceLength(bytes[at]) catch 1;
    return @intCast(@min(bytes.len, at + length));
}

pub fn line_start(bytes: []const u8, at: u32) u32 {
    const found = std.mem.findScalarLast(u8, bytes[0..at], '\n') orelse return 0;
    return @intCast(found + 1);
}

pub fn line_end(bytes: []const u8, at: u32) u32 {
    const found = std.mem.findScalar(u8, bytes[at..], '\n') orelse return @intCast(bytes.len);
    return @intCast(at + found);
}

/// The code point at `at`; U+FFFD for a byte that starts no valid one.
pub fn code_point_at(text: []const u8, at: u32) u21 {
    assert(at < text.len);
    const length = std.unicode.utf8ByteSequenceLength(text[at]) catch return 0xfffd;
    if (at + length > text.len) return 0xfffd;
    return std.unicode.utf8Decode(text[at..][0..length]) catch 0xfffd;
}

pub fn is_space(code_point: u21) bool {
    return switch (code_point) {
        '\t', '\n', 0x0b, 0x0c, '\r', ' ', 0x85, 0xa0, 0x1680, 0x2000...0x200a => true,
        0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => true,
        else => false,
    };
}

/// A combining mark, a joiner or a variation selector: it belongs to the code point before it.
pub fn is_mark(code_point: u21) bool {
    return switch (code_point) {
        0x300...0x36f, 0x483...0x489, 0x591...0x5bd, 0x610...0x61a, 0x64b...0x65f => true,
        0x1ab0...0x1aff, 0x1dc0...0x1dff, 0x200c, 0x200d, 0x20d0...0x20ff => true,
        0xfe00...0xfe0f, 0xfe20...0xfe2f, 0x1f3fb...0x1f3ff, 0xe0020...0xe007f => true,
        0xe0100...0xe01ef => true,
        else => false,
    };
}

fn is_punctuation(code_point: u21) bool {
    return switch (code_point) {
        0x21...0x2f, 0x3a...0x40, 0x5b...0x60, 0x7b...0x7e => true,
        0xaa, 0xb5, 0xba => false,
        0xa1...0xa9, 0xab...0xb4, 0xb6...0xb9, 0xbb...0xbf, 0xd7, 0xf7 => true,
        0x2010...0x206f, 0x20a0...0x20cf, 0x2100...0x2bff, 0x3001...0x303f => true,
        0xfe10...0xfe1f, 0xfe30...0xfe6f, 0xff01...0xff0f, 0xff1a...0xff20 => true,
        0xff3b...0xff40, 0xff5b...0xff65, 0x1f000...0x1faff => true,
        else => false,
    };
}

fn is_ideograph(code_point: u21) bool {
    return switch (code_point) {
        0x3040...0x309f, 0x3400...0x4dbf, 0x4e00...0x9fff, 0xf900...0xfaff => true,
        0x20000...0x3ffff => true,
        else => false,
    };
}

fn is_digit(code_point: u21) bool {
    return code_point >= '0' and code_point <= '9';
}

fn is_lower(code_point: u21) bool {
    if (code_point >= 'a' and code_point <= 'z') return true;
    return code_point >= 0xdf and code_point <= 0xff and code_point != 0xf7;
}

fn is_upper(code_point: u21) bool {
    if (code_point >= 'A' and code_point <= 'Z') return true;
    return code_point >= 0xc0 and code_point <= 0xde and code_point != 0xd7;
}

/// A letter or a digit: not a space, a mark or punctuation.
pub fn is_alphanumeric(code_point: u21) bool {
    return !is_space(
        code_point,
    ) and !is_mark(code_point) and !is_punctuation(code_point) and code_point >= 0x30;
}

/// A code point of a word: a letter, a digit or '_'.
fn is_word(code_point: u21) bool {
    return code_point == '_' or is_alphanumeric(code_point);
}

fn is_mid_letter(code_point: u21) bool {
    return switch (code_point) {
        ':', 0xb7, 0x387, 0x5f4, 0x2027, 0xfe13, 0xfe55, 0xff1a => true,
        else => false,
    };
}

fn is_mid_number_letter(code_point: u21) bool {
    return switch (code_point) {
        '.', '\'', 0x2018, 0x2019, 0x2024, 0xfe52, 0xff07, 0xff0e => true,
        else => false,
    };
}

fn is_mid_number(code_point: u21) bool {
    return switch (code_point) {
        ',', ';', 0x37e, 0x589, 0x60c, 0x60d, 0x66c, 0x7f8, 0x2044, 0xfe10, 0xfe14 => true,
        0xfe50, 0xfe54, 0xff0c, 0xff1b => true,
        else => false,
    };
}

/// Two word code points next to each other are one word, except at an ideograph.
fn joins(left: u21, right: u21) bool {
    return !is_ideograph(left) and !is_ideograph(right);
}

/// `middle` between two word code points keeps them one word: between letters a mid letter, between
/// digits a mid number, and between either a mid number letter.
fn joins_over(left: u21, middle: u21, right: u21) bool {
    if (!is_word(left) or !is_word(right)) return false;
    if (is_ideograph(left) or is_ideograph(right)) return false;
    if (left == '_' or right == '_') return false;
    if (is_digit(left) and is_digit(right)) {
        return is_mid_number(middle) or is_mid_number_letter(middle);
    }
    if (!is_digit(left) and !is_digit(right)) {
        return is_mid_letter(middle) or is_mid_number_letter(middle);
    }
    return false;
}

/// The first byte at or after `at` that starts a code point, not past `limit`.
fn code_point_start_after(text: []const u8, at: u32, limit: u32) u32 {
    var index = at;
    while (index < limit and text[index] & 0xc0 == 0x80) index += 1;
    return index;
}

/// The start of the word that ends at `end` (the code point before it is a word code point).
fn word_start(text: []const u8, end: u32, floor: u32) u32 {
    var start = end;
    // The leftmost word code point of the word so far.
    var first: ?u21 = null;
    while (start > floor) {
        const before = previous_boundary(text, start);
        const code_point = code_point_at(text, before);
        if (is_mark(code_point)) {
            start = before;
            continue;
        }
        if (is_word(code_point)) {
            if (first) |right| {
                if (!joins(code_point, right)) break;
            }
            start = before;
            first = code_point;
            continue;
        }
        const right = first orelse break;
        if (before <= floor) break;
        const left = code_point_at(text, previous_boundary(text, before));
        if (!joins_over(left, code_point, right)) break;
        start = before;
    }
    return start;
}

/// The end of the word that starts at `start` (its code point is a word code point).
fn word_end(text: []const u8, start: u32, ceiling: u32) u32 {
    var end = start;
    // The rightmost word code point of the word so far.
    var last: ?u21 = null;
    while (end < ceiling) {
        const code_point = code_point_at(text, end);
        const next = next_boundary(text, end);
        if (is_mark(code_point)) {
            end = next;
            continue;
        }
        if (is_word(code_point)) {
            if (last) |left| {
                if (!joins(left, code_point)) break;
            }
            end = next;
            last = code_point;
            continue;
        }
        const left = last orelse break;
        if (next >= ceiling) break;
        if (!joins_over(left, code_point, code_point_at(text, next))) break;
        end = next;
    }
    return end;
}

/// A code point of a run word: punctuation, symbols, a stray mark.
fn is_other(code_point: u21) bool {
    return !is_space(code_point) and !is_word(code_point);
}

/// Alt+Left: over spaces (new lines too), then to the start of the word before.
pub fn word_left(text: []const u8, at: u32) u32 {
    var end = @min(at, @as(u32, @intCast(text.len)));
    while (end > 0) {
        const before = previous_boundary(text, end);
        if (!is_space(code_point_at(text, before))) break;
        end = before;
    }
    if (end == 0) return 0;
    const floor = code_point_start_after(
        text,
        @max(line_start(text, end), end -| WORD_WINDOW),
        end,
    );
    var base = previous_boundary(text, end);
    while (base > floor and is_mark(
        code_point_at(text, base),
    )) base = previous_boundary(text, base);
    if (is_word(code_point_at(text, base))) return word_start(text, end, floor);
    // A run of punctuation is one word.
    var start = end;
    while (start > floor) {
        const before = previous_boundary(text, start);
        if (!is_other(code_point_at(text, before))) break;
        start = before;
    }
    return start;
}

/// Alt+Right: over spaces (new lines too), then to the end of the word.
pub fn word_right(text: []const u8, at: u32) u32 {
    const len: u32 = @intCast(text.len);
    var start = @min(at, len);
    while (start < len and is_space(code_point_at(text, start))) start = next_boundary(text, start);
    if (start >= len) return len;
    const line_limit = line_end(text, start);
    var ceiling = @min(line_limit, start + WORD_WINDOW);
    while (ceiling > start and ceiling < len and text[ceiling] & 0xc0 == 0x80) ceiling -= 1;
    if (is_word(code_point_at(text, start))) return word_end(text, start, ceiling);
    var end = start;
    while (end < ceiling and is_other(code_point_at(text, end))) end = next_boundary(text, end);
    return end;
}

/// The word (or space/punctuation run) under `at`, for double-click selection.
pub fn word_range(text: []const u8, at: u32) Range {
    const len: u32 = @intCast(text.len);
    if (len == 0) return .{ .start = 0, .end = 0 };
    var pos = @min(at, len);
    if (pos == len or text[pos] == '\n') {
        if (pos > 0 and text[pos - 1] != '\n') pos = previous_boundary(text, pos);
    }
    if (pos >= len or text[pos] == '\n') return .{ .start = pos, .end = pos };
    const line_floor = line_start(text, pos);
    const line_limit = line_end(text, pos);
    const floor = code_point_start_after(text, @max(line_floor, pos -| WORD_WINDOW), pos);
    var ceiling = @min(line_limit, pos + WORD_WINDOW);
    while (ceiling > pos and ceiling < len and text[ceiling] & 0xc0 == 0x80) ceiling -= 1;
    var base = pos;
    while (base > floor and is_mark(code_point_at(text, base))) {
        base = previous_boundary(text, base);
    }
    const cp = code_point_at(text, base);
    if (is_space(cp)) {
        var start = base;
        while (start > floor) {
            const before = previous_boundary(text, start);
            if (!is_space(code_point_at(text, before))) break;
            start = before;
        }
        var end = next_boundary(text, base);
        while (end < ceiling and is_space(code_point_at(text, end))) {
            end = next_boundary(text, end);
        }
        return .{ .start = start, .end = end };
    }
    if (is_word(cp)) {
        const end = word_end(text, base, ceiling);
        const start = word_start(text, end, floor);
        return .{ .start = start, .end = end };
    }
    var start = base;
    while (start > floor) {
        const before = previous_boundary(text, start);
        if (!is_other(code_point_at(text, before))) break;
        start = before;
    }
    var end = next_boundary(text, base);
    while (end < ceiling and is_other(code_point_at(text, end))) {
        end = next_boundary(text, end);
    }
    return .{ .start = start, .end = end };
}

const CodeClass = enum(u8) { space, alphanumeric, other };

fn code_class(code_point: u21) CodeClass {
    if (is_space(code_point)) return .space;
    if (is_alphanumeric(code_point)) return .alphanumeric;
    return .other;
}

/// The code word edge from `at` in `direction`: each punctuation mark is a word, a run of spaces
/// is one, and a run of letters and digits splits at Camel|Case and HTTP|Server.
pub fn code_word_target(text: []const u8, at: u32, direction: Direction) u32 {
    assert(direction != .none);
    const len: u32 = @intCast(text.len);
    const caret = @min(at, len);
    var left: u32 = 0;
    var position: u32 = 0;
    var previous: u21 = 0;
    var previous_class: ?CodeClass = null;
    while (position < len) {
        const code_point = code_point_at(text, position);
        var next_position = next_boundary(text, position);
        // A mark joins the cluster before it.
        while (next_position < len and is_mark(code_point_at(text, next_position))) {
            next_position = next_boundary(text, next_position);
        }
        const class = code_class(code_point);
        const next: u21 = if (next_position < len) code_point_at(text, next_position) else 0;
        const camel = class == .alphanumeric and
            ((is_lower(previous) and is_upper(code_point)) or
                (is_upper(previous) and is_upper(code_point) and is_lower(next)));
        const boundary = position == 0 or class != previous_class or class == .other or camel;
        if (boundary) {
            if (direction == .backward and position >= caret) return left;
            if (direction == .forward and position > caret) return position;
            left = position;
        }
        previous = code_point;
        previous_class = class;
        position = next_position;
    }
    return if (direction == .backward) left else len;
}

/// The code word edge inside the scope at `caret`; null when no scope holds the caret.
pub fn scoped_word_target(
    scope: ?WordScope,
    text: []const u8,
    caret: u32,
    direction: Direction,
) ?u32 {
    const function = scope orelse return null;
    const range = function(text, caret) orelse return null;
    if (range.start > range.end or range.end > text.len) return null;
    if (caret < range.start or caret > range.end) return null;
    const inside = text[range.start..range.end];
    return range.start + code_word_target(inside, caret - range.start, direction);
}

/// `at` moved out of the chip that holds it: to the chip's edge in `direction` (none: the nearer
/// edge). A position outside every chip, or at a chip's edge, stays.
pub fn snap_to_chip(chips: Chips, text: []const u8, at: u32, direction: Direction) u32 {
    var from: u32 = 0;
    // Each pass starts after the chip before it.
    for (0..text.len + 1) |_| {
        const chip = chips.next(text, from) orelse return at;
        assert(chip.start >= from and chip.end > chip.start and chip.end <= text.len);
        if (chip.start >= at) return at;
        if (at < chip.end) {
            return switch (direction) {
                .backward => chip.start,
                .forward => chip.end,
                .none => if (at - chip.start < chip.end - at) chip.start else chip.end,
            };
        }
        from = chip.end;
    }
    return at;
}

/// The undo and redo steps of an input: each holds the whole text before an edit, its caret and
/// its anchor. Typing and deleting close in time join one step; a paste, a cut and an edit of a
/// selection are steps of their own. The memory is taken once (`reserve`); at a limit the
/// oldest steps go.
pub const Undo = struct {
    pub const STEPS_MAX: u32 = 200;
    pub const BYTES_MAX: u32 = 1 << 20;
    /// Typing or deleting this close to the last edit joins its step.
    pub const GROUP_MS: u64 = 500;

    pub const Kind = enum(u8) {
        /// The caret moved, or nothing changed yet: the next edit opens a step.
        none,
        insert,
        delete,
        /// A paste, a cut, a new text: always a step of its own.
        step,
    };

    pub const Snapshot = struct {
        /// The end of its text in the stack's bytes; the text starts at the end of the one
        /// before it.
        end: u32,
        caret: u32,
        anchor: u32,
        typed_prefix: u32,
    };

    /// The text of a step that `undo` or `redo` gives back. It lives in the stack's bytes until
    /// the next push.
    pub const Restore = struct {
        text: []const u8,
        caret: u32,
        anchor: u32,
        typed_prefix: u32 = 0,
    };

    const Stack = struct {
        steps: std.ArrayList(Snapshot) = .empty,
        bytes: std.ArrayList(u8) = .empty,

        fn deinit(stack: *Stack, gpa: std.mem.Allocator) void {
            stack.steps.deinit(gpa);
            stack.bytes.deinit(gpa);
        }

        fn reserve(stack: *Stack, gpa: std.mem.Allocator) std.mem.Allocator.Error!void {
            try stack.steps.ensureTotalCapacity(gpa, STEPS_MAX);
            try stack.bytes.ensureTotalCapacity(gpa, BYTES_MAX);
        }

        fn clear(stack: *Stack) void {
            stack.steps.clearRetainingCapacity();
            stack.bytes.clearRetainingCapacity();
        }

        fn start_of(stack: *const Stack, index: usize) u32 {
            return if (index == 0) 0 else stack.steps.items[index - 1].end;
        }

        fn drop_oldest(stack: *Stack) void {
            assert(stack.steps.items.len > 0);
            const oldest = stack.steps.orderedRemove(0);
            const rest = stack.bytes.items[oldest.end..];
            @memmove(stack.bytes.items[0..rest.len], rest);
            stack.bytes.shrinkRetainingCapacity(rest.len);
            for (stack.steps.items) |*step| step.end -= oldest.end;
        }

        /// Adds a step in the reserved memory; a text larger than it clears the stack.
        fn push(stack: *Stack, state: Restore) void {
            const text = state.text;
            const steps_capacity = @min(stack.steps.capacity, STEPS_MAX);
            const bytes_capacity = @min(stack.bytes.capacity, BYTES_MAX);
            if (steps_capacity == 0 or text.len > bytes_capacity) {
                stack.clear();
                return;
            }
            // Each pass drops one step: at most all of them.
            for (0..STEPS_MAX + 1) |_| {
                const full_steps = stack.steps.items.len >= steps_capacity;
                const full_bytes = stack.bytes.items.len + text.len > bytes_capacity;
                if (!full_steps and !full_bytes) break;
                stack.drop_oldest();
            }
            stack.bytes.appendSliceAssumeCapacity(text);
            const end: u32 = @intCast(stack.bytes.items.len);
            stack.steps.appendAssumeCapacity(.{
                .end = end,
                .caret = state.caret,
                .anchor = state.anchor,
                .typed_prefix = state.typed_prefix,
            });
        }

        /// Takes the newest step off; its text stays in the bytes until the next push.
        fn pop(stack: *Stack) ?Restore {
            const count = stack.steps.items.len;
            if (count == 0) return null;
            const step = stack.steps.items[count - 1];
            const start = stack.start_of(count - 1);
            stack.steps.items.len = count - 1;
            stack.bytes.items.len = start;
            return .{
                .text = stack.bytes.allocatedSlice()[start..step.end],
                .caret = step.caret,
                .anchor = step.anchor,
                .typed_prefix = step.typed_prefix,
            };
        }
    };

    /// Compact owned copy of an undo/redo history (only used steps and bytes, no reserved slack).
    pub const Saved = struct {
        undo_steps: []Snapshot = &.{},
        undo_bytes: []u8 = &.{},
        redo_steps: []Snapshot = &.{},
        redo_bytes: []u8 = &.{},
        kind: Kind = .none,
        kind_ms: u64 = 0,

        pub fn is_empty(saved: Saved) bool {
            return saved.undo_steps.len == 0 and saved.redo_steps.len == 0;
        }

        pub fn deinit(saved: *Saved, gpa: std.mem.Allocator) void {
            if (saved.undo_steps.len != 0) gpa.free(saved.undo_steps);
            if (saved.undo_bytes.len != 0) gpa.free(saved.undo_bytes);
            if (saved.redo_steps.len != 0) gpa.free(saved.redo_steps);
            if (saved.redo_bytes.len != 0) gpa.free(saved.redo_bytes);
            saved.* = .{};
        }
    };

    undo_stack: Stack = .{},
    redo_stack: Stack = .{},
    kind: Kind = .none,
    kind_ms: u64 = 0,

    pub fn deinit(undo: *Undo, gpa: std.mem.Allocator) void {
        undo.undo_stack.deinit(gpa);
        undo.redo_stack.deinit(gpa);
        undo.* = undefined;
    }

    fn save_stack(
        stack: *const Stack,
        gpa: std.mem.Allocator,
        max_bytes: u32,
    ) std.mem.Allocator.Error!struct { steps: []Snapshot, bytes: []u8 } {
        const count = stack.steps.items.len;
        if (count == 0 or max_bytes == 0) return .{ .steps = &.{}, .bytes = &.{} };
        const total = stack.bytes.items.len;
        var first: usize = count;
        while (first > 0) {
            const start = stack.start_of(first - 1);
            if (total - start > max_bytes) break;
            first -= 1;
        }
        if (first == count) return .{ .steps = &.{}, .bytes = &.{} };
        const base = stack.start_of(first);
        const bytes = try gpa.dupe(u8, stack.bytes.items[base..total]);
        errdefer gpa.free(bytes);
        const steps = try gpa.dupe(Snapshot, stack.steps.items[first..count]);
        for (steps) |*step| step.end -= base;
        return .{ .steps = steps, .bytes = bytes };
    }

    /// Saves a compact copy of the newest undo and redo steps within `max_bytes` per stack.
    pub fn save(
        undo: *const Undo,
        gpa: std.mem.Allocator,
        max_bytes: u32,
    ) std.mem.Allocator.Error!Saved {
        const u = try save_stack(&undo.undo_stack, gpa, max_bytes);
        errdefer {
            if (u.steps.len != 0) gpa.free(u.steps);
            if (u.bytes.len != 0) gpa.free(u.bytes);
        }
        const r = try save_stack(&undo.redo_stack, gpa, max_bytes);
        return .{
            .undo_steps = u.steps,
            .undo_bytes = u.bytes,
            .redo_steps = r.steps,
            .redo_bytes = r.bytes,
            .kind = undo.kind,
            .kind_ms = undo.kind_ms,
        };
    }

    /// Replaces this history with a previously saved snapshot.
    pub fn restore(
        undo: *Undo,
        gpa: std.mem.Allocator,
        saved: Saved,
    ) std.mem.Allocator.Error!void {
        undo.clear();
        if (saved.is_empty()) return;
        try undo.reserve(gpa);
        if (saved.undo_steps.len <= STEPS_MAX and saved.undo_bytes.len <= BYTES_MAX) {
            undo.undo_stack.steps.appendSliceAssumeCapacity(saved.undo_steps);
            undo.undo_stack.bytes.appendSliceAssumeCapacity(saved.undo_bytes);
        }
        if (saved.redo_steps.len <= STEPS_MAX and saved.redo_bytes.len <= BYTES_MAX) {
            undo.redo_stack.steps.appendSliceAssumeCapacity(saved.redo_steps);
            undo.redo_stack.bytes.appendSliceAssumeCapacity(saved.redo_bytes);
        }
        undo.kind = saved.kind;
        undo.kind_ms = saved.kind_ms;
    }
    /// Takes the memory of both stacks; later calls take nothing.
    pub fn reserve(undo: *Undo, gpa: std.mem.Allocator) std.mem.Allocator.Error!void {
        try undo.undo_stack.reserve(gpa);
        try undo.redo_stack.reserve(gpa);
    }

    /// A text from outside the input: no step leads back from it.
    pub fn clear(undo: *Undo) void {
        undo.undo_stack.clear();
        undo.redo_stack.clear();
        undo.kind = .none;
    }

    /// The caret moved: the next edit opens a step.
    pub fn moved(undo: *Undo) void {
        undo.kind = .none;
    }

    pub fn undo_count(undo: *const Undo) u32 {
        return @intCast(undo.undo_stack.steps.items.len);
    }

    pub fn redo_count(undo: *const Undo) u32 {
        return @intCast(undo.redo_stack.steps.items.len);
    }

    /// Before an edit of `kind`: a step of `text` as it is now, unless the edit continues the
    /// last one. `force`: always a step.
    pub fn record(
        undo: *Undo,
        state: Restore,
        kind: Kind,
        force: bool,
        now_ms: u64,
    ) void {
        assert(kind != .none);
        const late = now_ms > undo.kind_ms and now_ms - undo.kind_ms > GROUP_MS;
        const empty = undo.undo_stack.steps.items.len == 0;
        if (force or kind != undo.kind or late or empty) {
            undo.redo_stack.clear();
            undo.undo_stack.push(state);
        }
        undo.kind = kind;
        undo.kind_ms = now_ms;
    }

    /// The text before the last step; `text` goes to the redo steps. Null: nothing to undo.
    pub fn undo_step(undo: *Undo, state: Restore) ?Restore {
        if (undo.undo_stack.steps.items.len == 0) return null;
        undo.redo_stack.push(state);
        undo.kind = .none;
        return undo.undo_stack.pop();
    }

    /// The text of the last undone step; `text` goes back to the undo steps.
    pub fn redo_step(undo: *Undo, state: Restore) ?Restore {
        if (undo.redo_stack.steps.items.len == 0) return null;
        undo.undo_stack.push(state);
        undo.kind = .none;
        return undo.redo_stack.pop();
    }
};

const testing = std.testing;

test "ymui text edit: a word step goes over spaces, then over a word" {
    const text = "fix the parser.now";
    // "parser.now" is one word: a dot between letters joins them.
    try testing.expectEqual(8, word_left(text, 18));
    try testing.expectEqual(4, word_left(text, 8));
    try testing.expectEqual(0, word_left(text, 4));
    try testing.expectEqual(0, word_left(text, 2));
    try testing.expectEqual(3, word_right(text, 0));
    try testing.expectEqual(7, word_right(text, 3));
    try testing.expectEqual(18, word_right(text, 7));
}

test "ymui text edit: words keep their mid letters and mid numbers" {
    try testing.expectEqual(0, word_left("don't", 5));
    try testing.expectEqual(0, word_left("3.14", 4));
    try testing.expectEqual(0, word_left("bar_baz", 7));
    try testing.expectEqual(7, word_right("foo.bar", 0));
    // A dot at the end of a word is a word of its own.
    try testing.expectEqual(3, word_right("foo. bar", 0));
    // A run of punctuation is one word.
    try testing.expectEqual(4, word_left("abc !?) x", 7));
    try testing.expectEqual(7, word_right("abc !?) x", 3));
    // Each ideograph is one word; marks stay with their letter.
    try testing.expectEqual(3, word_left("中文", 6));
    try testing.expectEqual(0, word_left("cafe\u{301}", 6));
}

test "ymui text edit: a word step goes over new lines; at the ends it stays" {
    const text = "one\n\ntwo";
    try testing.expectEqual(0, word_left(text, 5));
    try testing.expectEqual(8, word_right(text, 3));
    try testing.expectEqual(0, word_left(text, 0));
    try testing.expectEqual(8, word_right(text, 8));
    try testing.expectEqual(0, word_left("   ", 3));
}

test "ymui text edit: word_range picks words, spaces and punctuation at a byte" {
    const text = "red green_2  !!";
    try testing.expectEqual(Range{ .start = 0, .end = 3 }, word_range(text, 1));
    try testing.expectEqual(Range{ .start = 4, .end = 11 }, word_range(text, 6));
    try testing.expectEqual(Range{ .start = 11, .end = 13 }, word_range(text, 11));
    try testing.expectEqual(Range{ .start = 13, .end = 15 }, word_range(text, 14));
    try testing.expectEqual(Range{ .start = 13, .end = 15 }, word_range(text, 15));
    try testing.expectEqual(Range{ .start = 0, .end = 0 }, word_range("", 0));
}

test "ymui text edit: code words split at case, punctuation and spaces" {
    const text = "parseHTTPServer.run_now  x";
    try testing.expectEqual(5, code_word_target(text, 0, .forward));
    try testing.expectEqual(9, code_word_target(text, 5, .forward));
    try testing.expectEqual(15, code_word_target(text, 9, .forward));
    try testing.expectEqual(16, code_word_target(text, 15, .forward));
    try testing.expectEqual(19, code_word_target(text, 16, .forward));
    try testing.expectEqual(20, code_word_target(text, 19, .forward));
    try testing.expectEqual(23, code_word_target(text, 20, .forward));
    try testing.expectEqual(25, code_word_target(text, 23, .forward));
    try testing.expectEqual(26, code_word_target(text, 25, .forward));
    try testing.expectEqual(23, code_word_target(text, 25, .backward));
    try testing.expectEqual(9, code_word_target(text, 15, .backward));
    try testing.expectEqual(0, code_word_target(text, 5, .backward));
    try testing.expectEqual(0, code_word_target(text, 0, .backward));
}

test "ymui text edit: code words step snake_case, camelCase, acronyms, punctuation, and spaces" {
    // snake_case: foo_bar| -> bar -> _ -> foo (backward and forward).
    const snake = "foo_bar";
    try testing.expectEqual(4, code_word_target(snake, 7, .backward));
    try testing.expectEqual(3, code_word_target(snake, 4, .backward));
    try testing.expectEqual(0, code_word_target(snake, 3, .backward));
    try testing.expectEqual(3, code_word_target(snake, 0, .forward));
    try testing.expectEqual(4, code_word_target(snake, 3, .forward));
    try testing.expectEqual(7, code_word_target(snake, 4, .forward));

    // CamelCase and acronyms in both directions.
    const camel = "CamelCase parseHTTPServer";
    try testing.expectEqual(5, code_word_target(camel, 0, .forward));
    try testing.expectEqual(9, code_word_target(camel, 5, .forward));
    try testing.expectEqual(10, code_word_target(camel, 9, .forward));
    try testing.expectEqual(15, code_word_target(camel, 10, .forward));
    try testing.expectEqual(19, code_word_target(camel, 15, .forward));
    try testing.expectEqual(25, code_word_target(camel, 19, .forward));
    try testing.expectEqual(19, code_word_target(camel, 25, .backward));
    try testing.expectEqual(15, code_word_target(camel, 19, .backward));
    try testing.expectEqual(10, code_word_target(camel, 15, .backward));
    try testing.expectEqual(9, code_word_target(camel, 10, .backward));
    try testing.expectEqual(5, code_word_target(camel, 9, .backward));
    try testing.expectEqual(0, code_word_target(camel, 5, .backward));

    // Each punctuation mark is one step; a run of spaces is one step.
    const punct = "a..b   c";
    try testing.expectEqual(1, code_word_target(punct, 0, .forward));
    try testing.expectEqual(2, code_word_target(punct, 1, .forward));
    try testing.expectEqual(3, code_word_target(punct, 2, .forward));
    try testing.expectEqual(4, code_word_target(punct, 3, .forward));
    try testing.expectEqual(7, code_word_target(punct, 4, .forward));
    try testing.expectEqual(8, code_word_target(punct, 7, .forward));
    try testing.expectEqual(7, code_word_target(punct, 8, .backward));
    try testing.expectEqual(4, code_word_target(punct, 7, .backward));
    try testing.expectEqual(3, code_word_target(punct, 4, .backward));
    try testing.expectEqual(2, code_word_target(punct, 3, .backward));
    try testing.expectEqual(1, code_word_target(punct, 2, .backward));
    try testing.expectEqual(0, code_word_target(punct, 1, .backward));
}

fn mention_scope(text: []const u8, caret: u32) ?Range {
    _ = caret;
    const at = std.mem.findScalar(u8, text, '@') orelse return null;
    const end = std.mem.findScalarPos(u8, text, at, ' ') orelse text.len;
    return .{ .start = @intCast(at), .end = @intCast(end) };
}

test "ymui text edit: a scope steps code words only inside it" {
    const text = "see @src/mainLoop.zig now";
    try testing.expectEqual(13, scoped_word_target(mention_scope, text, 17, .backward).?);
    try testing.expectEqual(17, scoped_word_target(mention_scope, text, 13, .forward).?);
    try testing.expectEqual(null, scoped_word_target(mention_scope, text, 2, .backward));
    try testing.expectEqual(null, scoped_word_target(null, text, 17, .backward));
}

test "ymui text edit: undo groups typing, keeps a step per paste, drops the oldest" {
    const gpa = testing.allocator;
    var undo: Undo = .{};
    defer undo.deinit(gpa);
    // No memory yet: nothing is kept.
    undo.record(.{ .text = "a", .caret = 1, .anchor = 1 }, .insert, false, 0);
    try testing.expectEqual(0, undo.undo_count());
    try undo.reserve(gpa);
    undo.record(.{ .text = "", .caret = 0, .anchor = 0 }, .insert, false, 0);
    undo.record(.{ .text = "a", .caret = 1, .anchor = 1 }, .insert, false, 100);
    try testing.expectEqual(1, undo.undo_count());
    // Late typing and another kind open steps; a paste always does.
    undo.record(.{ .text = "ab", .caret = 2, .anchor = 2 }, .insert, false, 700);
    undo.record(.{ .text = "abc", .caret = 3, .anchor = 3 }, .delete, false, 710);
    undo.record(.{ .text = "ab", .caret = 2, .anchor = 2 }, .step, true, 720);
    undo.record(.{ .text = "ab x", .caret = 4, .anchor = 4 }, .step, true, 730);
    try testing.expectEqual(5, undo.undo_count());
    const back = undo.undo_step(.{ .text = "ab xy", .caret = 5, .anchor = 5 }).?;
    try testing.expectEqualStrings("ab x", back.text);
    try testing.expectEqual(1, undo.redo_count());
    const again = undo.redo_step(.{ .text = "ab x", .caret = 4, .anchor = 4 }).?;
    try testing.expectEqualStrings("ab xy", again.text);
    try testing.expectEqual(5, again.caret);
    // A new edit drops the redo steps.
    _ = undo.undo_step(.{ .text = "ab xy", .caret = 5, .anchor = 5 }).?;
    undo.record(.{ .text = "ab x", .caret = 4, .anchor = 4 }, .insert, false, 800);
    try testing.expectEqual(0, undo.redo_count());
    try testing.expectEqual(null, undo.redo_step(.{ .text = "", .caret = 0, .anchor = 0 }));
    // The step limit drops the oldest steps.
    for (0..Undo.STEPS_MAX + 5) |index| {
        undo.record(.{ .text = "x", .caret = @intCast(index), .anchor = 0 }, .step, true, 900);
    }
    try testing.expectEqual(Undo.STEPS_MAX, undo.undo_count());
    // A new text from outside clears both.
    undo.clear();
    try testing.expectEqual(null, undo.undo_step(.{ .text = "", .caret = 0, .anchor = 0 }));
}

test "ymui text edit: undo drops the oldest steps at the byte limit" {
    const gpa = testing.allocator;
    var undo: Undo = .{};
    defer undo.deinit(gpa);
    try undo.reserve(gpa);
    const big = try gpa.alloc(u8, Undo.BYTES_MAX / 2);
    defer gpa.free(big);
    @memset(big, 'b');
    undo.record(.{ .text = "small", .caret = 0, .anchor = 0 }, .step, true, 0);
    undo.record(.{ .text = big, .caret = 0, .anchor = 0 }, .step, true, 0);
    undo.record(.{ .text = big, .caret = 1, .anchor = 0 }, .step, true, 0);
    try testing.expectEqual(2, undo.undo_count());
    try testing.expectEqual(1, undo.undo_step(.{ .text = "", .caret = 0, .anchor = 0 }).?.caret);
}

test "ymui text edit: undo save and restore preserves newest steps compactly" {
    const gpa = testing.allocator;
    var src: Undo = .{};
    defer src.deinit(gpa);
    try src.reserve(gpa);
    src.record(.{ .text = "first", .caret = 5, .anchor = 5 }, .step, true, 100);
    src.record(.{ .text = "second", .caret = 6, .anchor = 2 }, .step, true, 200);
    src.record(.{ .text = "third", .caret = 5, .anchor = 5 }, .step, true, 300);
    _ = src.undo_step(.{ .text = "fourth", .caret = 6, .anchor = 6 }).?;

    var saved = try src.save(gpa, 64);
    defer saved.deinit(gpa);
    try testing.expectEqual(@as(usize, 2), saved.undo_steps.len);
    try testing.expectEqual(@as(usize, 1), saved.redo_steps.len);

    var dst: Undo = .{};
    defer dst.deinit(gpa);
    try dst.restore(gpa, saved);
    try testing.expectEqual(@as(u32, 2), dst.undo_count());
    try testing.expectEqual(@as(u32, 1), dst.redo_count());
    const step = dst.undo_step(.{ .text = "third", .caret = 5, .anchor = 5 }).?;
    try testing.expectEqualStrings("second", step.text);
    try testing.expectEqual(@as(u32, 6), step.caret);
    try testing.expectEqual(@as(u32, 2), step.anchor);
    // Byte bound keeps only the newest steps that fit.
    var small = try src.save(gpa, 6);
    defer small.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), small.undo_steps.len);
    var dst_small: Undo = .{};
    defer dst_small.deinit(gpa);
    try dst_small.restore(gpa, small);
    const small_step = dst_small.undo_step(.{ .text = "x", .caret = 1, .anchor = 1 }).?;
    try testing.expectEqualStrings("second", small_step.text);
}
