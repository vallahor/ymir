//! Subagent names in the standard form (docs/subagents.md, "Subagent names"). A start never refuses
//! a name: it normalizes the given name, infers one from the task when the given name is missing
//! or unusable, and falls back to `FALLBACK` when the task gives no words either.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// The bytes of a standard name at most: the GUI's display title limit
/// (`DISPLAY_TITLE_BYTES_MAX` in ui/app/subagent_activity.zig).
pub const NAME_BYTES_MAX = 96;
/// The name of a subagent whose name and task give no words.
pub const FALLBACK = "Unnamed subagent";
/// The words of a name inferred from a task at most.
const INFERRED_WORDS_MAX = 6;
/// The bytes of a name inferred from a task at most.
const INFERRED_BYTES_MAX = 48;
/// The bytes of a given name, or of the task's first line, that are read at most.
const SCAN_BYTES_MAX = 512;
/// The bytes that the inference trims from both ends of a word.
const WORD_TRIM = ".,;:!?()[]{}\"'`*#<>";

pub const Source = enum { given, inferred, fallback };

pub const Name = struct { text: []const u8, source: Source };

/// The subagent's name: `given` in the standard form, else a name inferred from `task`, else
/// `FALLBACK`.
pub fn resolve(arena: Allocator, given: []const u8, task: []const u8) Allocator.Error!Name {
    if (try standard(arena, given)) |text| return .{ .text = text, .source = .given };
    if (try infer(arena, task)) |text| return .{ .text = text, .source = .inferred };
    return .{ .text = FALLBACK, .source = .fallback };
}
/// The display name of a workflow run: an explicit label (`args.name`/`title`/`label`) passes
/// through in standard form; else a concise topic inferred from `task` distinguishes parallel
/// runs of the same blueprint (e.g. `"Fix sidebar workers"` instead of `"lane"` or `"workflow"`).
pub fn resolve_workflow(
    arena: Allocator,
    explicit: []const u8,
    kind: []const u8,
    task: []const u8,
) Allocator.Error![]const u8 {
    if (try standard(arena, explicit)) |text| return text;
    const stripped_kind = strip_workflow_ext(kind);
    const clean_kind = try standard(arena, stripped_kind);
    const has_task = task.len > 0 and !std.mem.eql(u8, task, "workflow");
    if (has_task) {
        if (try infer(arena, task)) |topic| return topic;
    }
    if (clean_kind) |k| return k;
    return if (kind.len > 0) kind else "workflow";
}

fn strip_workflow_ext(kind: []const u8) []const u8 {
    if (std.mem.endsWith(u8, kind, ".zon")) return kind[0 .. kind.len - 4];
    if (std.mem.endsWith(u8, kind, ".lua")) return kind[0 .. kind.len - 4];
    return kind;
}

/// True for leading boilerplate skill-loading instructions (e.g. "Load `zig-lang` skill before
/// writing code.") so topic inference advances to the real task description on the next line.
fn is_skill_preamble_line(line: []const u8) bool {
    const trimmed = std.mem.trim(u8, line, " \t#*->`");
    if (trimmed.len < 10) return false;
    const starts_load = std.ascii.startsWithIgnoreCase(trimmed, "load ") or
        std.ascii.startsWithIgnoreCase(trimmed, "use ");
    if (!starts_load) return false;
    var i: usize = 0;
    while (i + 5 <= trimmed.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(trimmed[i .. i + 5], "skill")) return true;
    }
    return false;
}
/// `raw` in the standard form: blank and control runs become one space, the ends are trimmed,
/// and a leading lane code with `:` or `-` (`NM3: topic`, `WC2-topic`) becomes `CODE topic`,
/// as the GUI derives display titles. `raw` itself when it is already standard. Null when no
/// usable name remains: empty, no letter or digit, or more than `NAME_BYTES_MAX` bytes.
pub fn standard(arena: Allocator, raw: []const u8) Allocator.Error!?[]const u8 {
    if (raw.len > SCAN_BYTES_MAX) return null;
    const out = try arena.alloc(u8, raw.len);
    const text = lane_code_form(collapse(raw, out));
    if (text.len == 0 or text.len > NAME_BYTES_MAX) return null;
    if (!has_word_byte(text)) return null;
    if (std.mem.eql(u8, text, raw)) return raw;
    return text;
}

/// The first words of the first nonblank line of `task`, up to the end of its first sentence,
/// in the standard form. Null when the line has no words.
fn infer(arena: Allocator, task: []const u8) Allocator.Error!?[]const u8 {
    var lines = std.mem.tokenizeAny(u8, task, "\r\n");
    var first_nonblank: ?[]const u8 = null;
    const line = while (lines.next()) |item| {
        if (std.mem.trim(u8, item, " \t").len == 0) continue;
        if (first_nonblank == null) first_nonblank = item;
        if (is_skill_preamble_line(item)) continue;
        break item;
    } else first_nonblank orelse return null;
    const scanned = line[0..utf8_cut(line, SCAN_BYTES_MAX)];
    const collapsed = collapse(scanned, try arena.alloc(u8, scanned.len));
    const out = try arena.alloc(u8, INFERRED_BYTES_MAX);
    var len: usize = 0;
    var words: u32 = 0;
    var tokens = std.mem.tokenizeScalar(u8, collapsed, ' ');
    while (tokens.next()) |token| {
        if (words == INFERRED_WORDS_MAX) break;
        const word = std.mem.trim(u8, token, WORD_TRIM);
        if (!has_word_byte(word)) continue;
        const space: usize = @intFromBool(len > 0);
        if (len + space + word.len > out.len) break;
        if (space == 1) out[len] = ' ';
        @memcpy(out[len + space ..][0..word.len], word);
        len += space + word.len;
        words += 1;
        const last = token[token.len - 1];
        if (last == '.' or last == '!' or last == '?') break;
    }
    if (len == 0) return null;
    return try standard(arena, out[0..len]);
}

/// Copies `raw` into `out` with each run of blanks, controls and invalid bytes as one space,
/// and no space at either end.
fn collapse(raw: []const u8, out: []u8) []u8 {
    std.debug.assert(out.len >= raw.len);
    var len: usize = 0;
    var pending_space = false;
    var index: usize = 0;
    while (index < raw.len) {
        const sequence = std.unicode.utf8ByteSequenceLength(raw[index]) catch 1;
        const end = @min(raw.len, index + sequence);
        const slice = raw[index..end];
        index = end;
        const point = std.unicode.utf8Decode(slice) catch 0x20;
        const blank = point <= 0x20 or (point >= 0x7f and point <= 0x9f) or
            point == 0x2028 or point == 0x2029;
        if (blank) {
            pending_space = len > 0;
            continue;
        }
        if (pending_space) {
            out[len] = ' ';
            len += 1;
            pending_space = false;
        }
        @memcpy(out[len..][0..slice.len], slice);
        len += slice.len;
    }
    return out[0..len];
}

/// `CODE: rest` or `CODE-rest` as `CODE rest`, in place; other text as it is.
fn lane_code_form(text: []u8) []u8 {
    const separator = std.mem.findAny(u8, text[0..@min(text.len, 6)], ": -") orelse return text;
    if (text[separator] == ' ') return text;
    if (!is_lane_code(text[0..separator])) return text;
    const rest = std.mem.trimStart(u8, text[separator + 1 ..], " ");
    if (rest.len == 0) return text[0..separator];
    text[separator] = ' ';
    @memmove(text[separator + 1 ..][0..rest.len], rest);
    return text[0 .. separator + 1 + rest.len];
}

/// A lane code: 2 to 5 ASCII letters and digits that start with `A..Z`, either upper case and
/// digits (`DX`, `NM3`, `WC2`) or a capital, digits and one last lower case letter (`U2b`).
fn is_lane_code(token: []const u8) bool {
    if (token.len < 2 or token.len > 5) return false;
    if (!std.ascii.isUpper(token[0])) return false;
    var digits: u32 = 0;
    var lowers: u32 = 0;
    for (token[1..]) |byte| {
        if (std.ascii.isUpper(byte) or std.ascii.isDigit(byte)) {
            if (lowers > 0) return false;
            if (std.ascii.isDigit(byte)) digits += 1;
        } else if (std.ascii.isLower(byte)) {
            lowers += 1;
        } else return false;
    }
    if (lowers == 0) return true;
    return digits > 0 and lowers == 1;
}

/// True when `text` has an ASCII letter or digit, or a byte of a non-ASCII character.
fn has_word_byte(text: []const u8) bool {
    for (text) |byte| {
        if (std.ascii.isAlphanumeric(byte) or byte >= 0x80) return true;
    }
    return false;
}

/// The end of the longest prefix of `text` with at most `max` bytes on a character boundary.
fn utf8_cut(text: []const u8, max: usize) usize {
    if (text.len <= max) return text.len;
    var cut = max;
    while (cut > 0 and text[cut] & 0xc0 == 0x80) cut -= 1;
    return cut;
}
test "subagent_name: resolve_workflow distinguishes runs by task while preserving explicit names" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings(
        "custom-lane",
        try resolve_workflow(arena, "custom-lane", "lane", "Fix sidebar workers"),
    );
    try testing.expectEqualStrings(
        "Fix sidebar workers",
        try resolve_workflow(arena, "", "lane", "Fix sidebar workers"),
    );
    try testing.expectEqualStrings(
        "Implement Phase 2C GUI polish",
        try resolve_workflow(
            arena,
            "",
            "lane",
            "Load both `zig-lang` and `titan` skills before writing code.\n" ++
                "Implement **Phase 2C** GUI polish",
        ),
    );
    try testing.expectEqualStrings(
        "Review Phase 3A diff",
        try resolve_workflow(arena, "", "review", "Review Phase 3A diff"),
    );
    try testing.expectEqualStrings(
        "Phase 2C GUI gaps",
        try resolve_workflow(arena, "", "", "Phase 2C: GUI gaps"),
    );
    try testing.expectEqualStrings(
        "deploy",
        try resolve_workflow(arena, "", "deploy.zon", "workflow"),
    );
    try testing.expectEqualStrings(
        "workflow",
        try resolve_workflow(arena, "", "", ""),
    );
}
