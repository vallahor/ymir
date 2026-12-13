//! The prompt editor: the text, the cursor, the undo steps and the Emacs-style motions and
//! kills. The kill ring is the caller's, so it outlives one prompt.

const std = @import("std");
const event = @import("event.zig");

const assert = std.debug.assert;
const Editor = @This();

/// The longest prompt, in bytes.
pub const BYTES_MAX = 64 << 10;
/// The undo steps kept; the oldest goes first.
pub const UNDO_STEPS_MAX = 128;
/// The text bytes the undo steps keep; the oldest steps go first.
pub const UNDO_BYTES_MAX = 32 << 10;

/// An edit a key makes. Text that a key types goes through `insert`.
pub const Action = enum {
    left,
    right,
    word_left,
    word_right,
    line_start,
    line_end,
    delete_back,
    delete_forward,
    /// Ctrl+W: back to the whitespace before the word.
    kill_to_space,
    /// Alt+Backspace: back to the start of the word.
    kill_word_back,
    /// Alt+D: on to the end of the word.
    kill_word_forward,
    kill_line_start,
    kill_line_end,
    yank,
    yank_pop,
    undo,

    /// The action of `key`, or null: a key that types text or that the app takes.
    pub fn of(key: event.Key) ?Action {
        const mods = key.mods;
        if (mods.super) return null;
        return switch (key.code) {
            .left => if (mods.ctrl or mods.alt) .word_left else .left,
            .right => if (mods.ctrl or mods.alt) .word_right else .right,
            .home => .line_start,
            .end => .line_end,
            .backspace => if (mods.ctrl or mods.alt) .kill_word_back else .delete_back,
            .delete => .delete_forward,
            .codepoint => if (mods.ctrl and !mods.alt) switch (key.codepoint) {
                'a' => .line_start,
                'e' => .line_end,
                'w' => .kill_to_space,
                'u' => .kill_line_start,
                'k' => .kill_line_end,
                'y' => .yank,
                // Terminals send 0x1f for Ctrl+_ and Ctrl+/; the kitty protocol sends the key.
                '_', '/', '-' => .undo,
                else => null,
            } else if (mods.alt and !mods.ctrl) switch (key.codepoint) {
                'b' => .word_left,
                'f' => .word_right,
                'd' => .kill_word_forward,
                'y' => .yank_pop,
                else => null,
            } else null,
            else => null,
        };
    }
};

/// How an insert joins the undo steps: typed text joins the step before it, up to a word.
pub const InsertKind = enum { typed, block };

pub const Direction = enum { up, down };

/// The killed texts, oldest first, packed in one buffer.
pub const KillRing = struct {
    pub const KILLS_MAX = 16;

    bytes: [BYTES_MAX]u8 = undefined,
    lens: [KILLS_MAX]u32 = undefined,
    count: u32 = 0,
    total: u32 = 0,

    /// The kill `back` entries before the newest.
    pub fn entry(ring: *const KillRing, back: u32) []const u8 {
        assert(back < ring.count);
        const index = ring.count - 1 - back;
        var start: u32 = 0;
        for (ring.lens[0..index]) |len| start += len;
        return ring.bytes[start..][0..ring.lens[index]];
    }

    fn push(ring: *KillRing, killed: []const u8) void {
        assert(killed.len <= BYTES_MAX);
        if (killed.len == 0) return;
        for (0..KILLS_MAX + 1) |_| {
            if (ring.count < KILLS_MAX and ring.total + killed.len <= BYTES_MAX) break;
            ring.drop_oldest();
        }
        const size: u32 = @intCast(killed.len);
        @memcpy(ring.bytes[ring.total..][0..size], killed);
        ring.lens[ring.count] = size;
        ring.count += 1;
        ring.total += size;
    }

    /// A kill right after a kill joins the newest entry: in front of it for a kill backward.
    fn extend(ring: *KillRing, killed: []const u8, side: enum { front, back }) void {
        if (killed.len == 0) return;
        for (0..KILLS_MAX) |_| {
            if (ring.count < 2 or ring.total + killed.len <= BYTES_MAX) break;
            ring.drop_oldest();
        }
        if (ring.count == 0 or ring.total + killed.len > BYTES_MAX) return ring.push(killed);
        const size: u32 = @intCast(killed.len);
        const newest = ring.lens[ring.count - 1];
        const start = ring.total - newest;
        switch (side) {
            .back => @memcpy(ring.bytes[ring.total..][0..size], killed),
            .front => {
                @memmove(ring.bytes[start + size ..][0..newest], ring.bytes[start..][0..newest]);
                @memcpy(ring.bytes[start..][0..size], killed);
            },
        }
        ring.lens[ring.count - 1] += size;
        ring.total += size;
    }

    fn drop_oldest(ring: *KillRing) void {
        assert(ring.count > 0);
        const size = ring.lens[0];
        @memmove(ring.bytes[0 .. ring.total - size], ring.bytes[size..ring.total]);
        @memmove(ring.lens[0 .. ring.count - 1], ring.lens[1..ring.count]);
        ring.count -= 1;
        ring.total -= size;
    }
};

const Step = struct {
    kind: enum { insert, erase },
    at: u32,
    len: u32,
    /// The cursor before the step.
    cursor: u32,
    /// Undo takes this step with the one before it.
    joined: bool,
    /// Typed text may join this step.
    typed: bool,
};

/// The edits to take back, oldest first; their text is packed in one buffer.
const Undo = struct {
    steps: [UNDO_STEPS_MAX]Step = undefined,
    count: u32 = 0,
    bytes: [UNDO_BYTES_MAX]u8 = undefined,
    total: u32 = 0,

    fn text(undo: *const Undo, index: u32) []const u8 {
        var start: u32 = 0;
        for (undo.steps[0..index]) |step| start += step.len;
        return undo.bytes[start..][0..undo.steps[index].len];
    }

    fn drop_oldest(undo: *Undo) void {
        assert(undo.count > 0);
        const size = undo.steps[0].len;
        @memmove(undo.bytes[0 .. undo.total - size], undo.bytes[size..undo.total]);
        @memmove(undo.steps[0 .. undo.count - 1], undo.steps[1..undo.count]);
        undo.count -= 1;
        undo.total -= size;
        // The half of a group that stays is a step of its own.
        if (undo.count > 0) undo.steps[0].joined = false;
    }
};

/// What the edit before the next one was: a kill joins the kill before it, Alt+Y needs a yank.
const Last = union(enum) {
    other,
    kill,
    yank: struct { start: u32, end: u32, back: u32 },
};

bytes: [BYTES_MAX]u8 = undefined,
len: u32 = 0,
cursor: u32 = 0,
undo: Undo = .{},
last: Last = .other,

pub fn text(editor: *const Editor) []const u8 {
    return editor.bytes[0..editor.len];
}

/// Inserts `bytes` at the cursor; false when they do not fit.
pub fn insert(editor: *Editor, bytes: []const u8, kind: InsertKind) bool {
    if (bytes.len > BYTES_MAX - editor.len) return false;
    editor.record(.insert, editor.cursor, bytes, .{ .typed = kind == .typed });
    editor.splice_insert(editor.cursor, bytes);
    editor.last = .other;
    return true;
}

/// Replaces the whole text, as one undo step, with cursor at the end; false when `bytes` do
/// not fit.
pub fn replace(editor: *Editor, bytes: []const u8) bool {
    if (bytes.len > BYTES_MAX) return false;
    const had_text = editor.len > 0;
    if (had_text) editor.erase(0, editor.len, .{});
    editor.record(.insert, 0, bytes, .{ .joined = had_text });
    editor.splice_insert(0, bytes);
    editor.cursor = editor.len;
    editor.last = .other;
    return true;
}

/// Loads initial prefilled text into the editor with the cursor at the end and a clean undo
/// history; false when `bytes` do not fit.
pub fn prefill(editor: *Editor, bytes: []const u8) bool {
    if (bytes.len > BYTES_MAX) return false;
    editor.* = .{};
    @memcpy(editor.bytes[0..bytes.len], bytes);
    editor.len = @intCast(bytes.len);
    editor.cursor = editor.len;
    return true;
}
/// Erases `first` to `end` as one undo step: a paste token goes whole.
pub fn erase_span(editor: *Editor, first: u32, end: u32) void {
    editor.erase(first, end, .{});
    editor.cursor = first;
    editor.last = .other;
}

/// Puts the cursor at `at`, the edge of a paste token.
pub fn move_to(editor: *Editor, at: u32) void {
    assert(at <= editor.len);
    editor.cursor = at;
    editor.last = .other;
}

/// Erases the text as one undo step: Ctrl+C on a draft.
pub fn discard(editor: *Editor) void {
    editor.erase(0, editor.len, .{});
    editor.last = .other;
}

pub fn apply(editor: *Editor, ring: *KillRing, action: Action) void {
    const kill_before = editor.last == .kill;
    const last = editor.last;
    editor.last = .other;
    const at = editor.cursor;
    switch (action) {
        .left => editor.cursor = editor.char_left(at),
        .right => editor.cursor = editor.char_right(at),
        .word_left => editor.cursor = editor.word_left(at),
        .word_right => editor.cursor = editor.word_right(at),
        .line_start => editor.cursor = editor.line_start(at),
        .line_end => editor.cursor = editor.line_end(at),
        .delete_back => editor.erase(editor.char_left(at), at, .{}),
        .delete_forward => editor.erase(at, editor.char_right(at), .{}),
        .kill_to_space => editor.kill(ring, editor.space_left(at), at, .front, kill_before),
        .kill_word_back => editor.kill(ring, editor.word_left(at), at, .front, kill_before),
        .kill_word_forward => editor.kill(ring, at, editor.word_right(at), .back, kill_before),
        .kill_line_start => {
            const start = editor.line_start(at);
            // At the start of a line the kill takes the line break before it.
            const first = if (start == at) at -| 1 else start;
            editor.kill(ring, first, at, .front, kill_before);
        },
        .kill_line_end => {
            const end = editor.line_end(at);
            const last_byte = if (end == at and end < editor.len) end + 1 else end;
            editor.kill(ring, at, last_byte, .back, kill_before);
        },
        .yank => editor.yank(ring, 0, false),
        .yank_pop => switch (last) {
            .yank => |yanked| if (ring.count > 1) {
                editor.erase(yanked.start, yanked.end, .{});
                editor.yank(ring, (yanked.back + 1) % ring.count, true);
            } else {
                editor.last = last;
            },
            .other, .kill => {},
        },
        .undo => editor.take_back(),
    }
}

/// Moves the cursor one line up or down, to the same column in codepoints; false when there
/// is no line there.
pub fn move_line(editor: *Editor, direction: Direction) bool {
    const start = editor.line_start(editor.cursor);
    const column = codepoints(editor.text()[start..editor.cursor]);
    const target = switch (direction) {
        .up => if (start == 0) return false else editor.line_start(start - 1),
        .down => down: {
            const end = editor.line_end(editor.cursor);
            if (end == editor.len) return false;
            break :down end + 1;
        },
    };
    const target_end = editor.line_end(target);
    var at = target;
    for (0..column) |_| {
        if (at == target_end) break;
        at = editor.char_right(at);
    }
    editor.cursor = at;
    editor.last = .other;
    return true;
}

fn kill(
    editor: *Editor,
    ring: *KillRing,
    first: u32,
    end: u32,
    side: enum { front, back },
    join: bool,
) void {
    assert(first <= end);
    if (first == end) {
        if (join) editor.last = .kill;
        return;
    }
    const killed = editor.text()[first..end];
    if (join) switch (side) {
        .front => ring.extend(killed, .front),
        .back => ring.extend(killed, .back),
    } else ring.push(killed);
    editor.erase(first, end, .{});
    editor.last = .kill;
}

fn yank(editor: *Editor, ring: *const KillRing, back: u32, joined: bool) void {
    if (ring.count == 0) return;
    const yanked = ring.entry(back);
    if (yanked.len > BYTES_MAX - editor.len) return;
    const start = editor.cursor;
    editor.record(.insert, start, yanked, .{ .joined = joined });
    editor.splice_insert(start, yanked);
    editor.last = .{ .yank = .{ .start = start, .end = editor.cursor, .back = back } };
}

const RecordOptions = struct { joined: bool = false, typed: bool = false };

fn erase(editor: *Editor, first: u32, end: u32, options: RecordOptions) void {
    assert(first <= end and end <= editor.len);
    if (first == end) return;
    editor.record(.erase, first, editor.text()[first..end], options);
    editor.splice_erase(first, end);
}

/// Keeps the step for undo. Typed text joins a typed step that ends where it starts, until
/// a space follows a word.
fn record(
    editor: *Editor,
    kind: @FieldType(Step, "kind"),
    at: u32,
    bytes: []const u8,
    options: RecordOptions,
) void {
    const undo = &editor.undo;
    if (bytes.len == 0) return;
    if (bytes.len > UNDO_BYTES_MAX) {
        // The steps before it no longer fit the text: none of them can be taken back.
        undo.count = 0;
        undo.total = 0;
        return;
    }
    const size: u32 = @intCast(bytes.len);
    if (options.typed and undo.count > 0 and undo.total + size <= UNDO_BYTES_MAX) {
        const step = &undo.steps[undo.count - 1];
        const before = undo.bytes[undo.total - 1];
        const word_ends = is_space(bytes[0]) and !is_space(before);
        if (step.typed and step.kind == .insert and step.at + step.len == at and !word_ends) {
            @memcpy(undo.bytes[undo.total..][0..size], bytes);
            step.len += size;
            undo.total += size;
            return;
        }
    }
    for (0..UNDO_STEPS_MAX + 1) |_| {
        if (undo.count < UNDO_STEPS_MAX and undo.total + size <= UNDO_BYTES_MAX) break;
        undo.drop_oldest();
    }
    @memcpy(undo.bytes[undo.total..][0..size], bytes);
    undo.steps[undo.count] = .{
        .kind = kind,
        .at = at,
        .len = size,
        .cursor = editor.cursor,
        .joined = options.joined and undo.count > 0,
        .typed = options.typed,
    };
    undo.count += 1;
    undo.total += size;
}

/// Takes back the newest step and the steps joined to it.
fn take_back(editor: *Editor) void {
    const undo = &editor.undo;
    for (0..UNDO_STEPS_MAX) |_| {
        if (undo.count == 0) return;
        const index = undo.count - 1;
        const step = undo.steps[index];
        const bytes = undo.text(index);
        switch (step.kind) {
            .insert => editor.splice_erase(step.at, step.at + step.len),
            .erase => editor.splice_insert(step.at, bytes),
        }
        editor.cursor = step.cursor;
        undo.count -= 1;
        undo.total -= step.len;
        if (!step.joined) return;
    }
}

fn splice_insert(editor: *Editor, at: u32, bytes: []const u8) void {
    assert(bytes.len <= BYTES_MAX - editor.len);
    const size: u32 = @intCast(bytes.len);
    const tail = editor.len - at;
    @memmove(editor.bytes[at + size ..][0..tail], editor.bytes[at..][0..tail]);
    @memcpy(editor.bytes[at..][0..size], bytes);
    editor.len += size;
    editor.cursor = at + size;
}

fn splice_erase(editor: *Editor, first: u32, end: u32) void {
    @memmove(editor.bytes[first..][0 .. editor.len - end], editor.bytes[end..editor.len]);
    editor.len -= end - first;
    editor.cursor = first;
}

pub fn char_left(editor: *const Editor, from: u32) u32 {
    var at = from -| 1;
    for (0..3) |_| {
        if (at == 0 or editor.bytes[at] & 0xc0 != 0x80) break;
        at -= 1;
    }
    return at;
}

pub fn char_right(editor: *const Editor, from: u32) u32 {
    if (from == editor.len) return editor.len;
    var at = from + 1;
    for (0..3) |_| {
        if (at == editor.len or editor.bytes[at] & 0xc0 != 0x80) break;
        at += 1;
    }
    return at;
}

/// A byte of a word: an ASCII letter, digit or `_`, or any byte of a non-ASCII codepoint, so
/// a word edge is always a codepoint edge.
fn is_word(byte: u8) bool {
    return byte >= 0x80 or std.ascii.isAlphanumeric(byte) or byte == '_';
}

fn is_space(byte: u8) bool {
    return std.ascii.isWhitespace(byte);
}

fn word_left(editor: *const Editor, from: u32) u32 {
    var at = from;
    while (at > 0 and !is_word(editor.bytes[at - 1])) at -= 1;
    while (at > 0 and is_word(editor.bytes[at - 1])) at -= 1;
    return at;
}

fn word_right(editor: *const Editor, from: u32) u32 {
    var at = from;
    while (at < editor.len and !is_word(editor.bytes[at])) at += 1;
    while (at < editor.len and is_word(editor.bytes[at])) at += 1;
    return at;
}

fn space_left(editor: *const Editor, from: u32) u32 {
    var at = from;
    while (at > 0 and is_space(editor.bytes[at - 1])) at -= 1;
    while (at > 0 and !is_space(editor.bytes[at - 1])) at -= 1;
    return at;
}

fn line_start(editor: *const Editor, from: u32) u32 {
    const before = std.mem.findScalarLast(u8, editor.bytes[0..from], '\n') orelse return 0;
    return @intCast(before + 1);
}

fn line_end(editor: *const Editor, from: u32) u32 {
    const rest = editor.bytes[from..editor.len];
    return from + @as(u32, @intCast(std.mem.findScalar(u8, rest, '\n') orelse rest.len));
}

fn codepoints(bytes: []const u8) u32 {
    var count: u32 = 0;
    for (bytes) |byte| {
        if (byte & 0xc0 != 0x80) count += 1;
    }
    return count;
}
