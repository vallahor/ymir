//! The check grep runs on a pattern before pike.zig compiles it. Grep takes the regex syntax of
//! ripgrep (the Rust regex crate); pike reads part of it another way or not at all. The check
//! finds the first construct grep refuses and gives its kind and its bytes in the pattern. It
//! writes no text: the caller words the refusal.
const std = @import("std");
const assert = std.debug.assert;

/// The classes, shorthands and escapes one pattern may hold. A case-blind literal search counts
/// each of its characters. The search keeps one table entry for each.
pub const SLOTS_MAX = 0xFFFE;

/// A leading flag group that makes the whole pattern case blind; no other flag is known.
pub const CASE_BLIND_PREFIX = "(?i)";

/// A pattern with none of these bytes and no ignore case is a plain substring: no check.
const META = "\\.+*?()|[]{}^$#";

const CODE_POINT_ERROR: u21 = 0xFFFD;
const BOM: u21 = 0xFEFF;
/// Code points from here are kept in the search's table, as escapes are.
const SLOT_FIRST: u21 = 0x100000;

pub const Kind = enum(u8) {
    /// A \x \u or \U escape with bad digits, a value past U+10FFFF or a surrogate.
    escape_invalid,
    class_unclosed,
    /// A class range whose end is below its start.
    class_range_invalid,
    paren_unmatched,
    /// A { that starts no {n}, {n,} or {n,m}.
    repetition_invalid,
    /// A part that must match NUL (ripgrep refuses it).
    nul,
    /// \b{ or \B{.
    word_boundary_brace,
    /// An escape of a letter, a digit, < > or a code point past ASCII that grep does not know.
    escape_unknown,
    class_nested,
    class_posix_unknown,
    class_range_from_class,
    class_set_operation,
    /// An escape in a class that grep does not know, or a bad \x \u or \U there.
    class_escape,
    /// A group with a flag or a kind other than (?: and a leading (?i).
    group_kind,
    too_many,
    /// A {0} count followed by another repetition.
    zero_count_repeated,

    /// Whether ripgrep refuses the pattern too: a parse error, not only a gap of grep.
    pub fn invalid(kind: Kind) bool {
        return switch (kind) {
            .escape_invalid,
            .class_unclosed,
            .class_range_invalid,
            .paren_unmatched,
            .repetition_invalid,
            .nul,
            => true,
            .word_boundary_brace,
            .escape_unknown,
            .class_nested,
            .class_posix_unknown,
            .class_range_from_class,
            .class_set_operation,
            .class_escape,
            .group_kind,
            .too_many,
            .zero_count_repeated,
            => false,
        };
    }

    /// Whether the refusal comes after the parse: a parse error of the pattern is named first.
    pub fn after_parse(kind: Kind) bool {
        return kind == .nul or kind == .zero_count_repeated;
    }
};

/// The refused construct: kind, and its bytes pattern[start..end].
pub const Refusal = struct { kind: Kind, start: u32, end: u32 };

/// The first construct of pattern grep refuses, or null. A refusal that comes after the parse
/// (Kind.after_parse) is given only when no other refusal comes before the parse.
pub fn check(pattern: []const u8, literal: bool, ignore_case: bool) ?Refusal {
    if (!ignore_case) {
        if (literal) return null;
        if (std.mem.findAny(u8, pattern, META) == null) return null;
    }
    if (pattern.len >= std.math.maxInt(u32)) return refuse(.too_many, 0, 0);
    if (literal) return check_literal(pattern);
    return check_regex(pattern);
}

/// Whether a group of the pattern is (?=, (?!, (?<= or (?<!. An escape or a class holds no group.
pub fn has_lookaround(pattern: []const u8) bool {
    var i: usize = 0;
    var class_start: ?usize = null;
    while (i < pattern.len) : (i += 1) {
        const c = pattern[i];
        if (c == '\\') {
            i += 1;
        } else if (class_start) |start| {
            if (c == ']' and i > start) class_start = null;
        } else if (c == '[') {
            if (i + 1 < pattern.len and pattern[i + 1] == '^') i += 1;
            class_start = i + 1;
        } else if (c == '(') {
            const group = pattern[i + 1 ..];
            for ([_][]const u8{ "?=", "?!", "?<=", "?<!" }) |kind| {
                if (std.mem.startsWith(u8, group, kind)) return true;
            }
        }
    }
    return false;
}

fn refuse(kind: Kind, start: usize, end: usize) Refusal {
    assert(start <= end);
    return .{ .kind = kind, .start = @intCast(start), .end = @intCast(end) };
}

const Decoded = struct { code_point: u21, width: u32 };

/// One code point; a byte that starts no UTF-8 sequence is U+FFFD, one byte wide.
fn decode(text: []const u8) Decoded {
    assert(text.len > 0);
    if (text[0] < 0x80) return .{ .code_point = text[0], .width = 1 };
    const bad: Decoded = .{ .code_point = CODE_POINT_ERROR, .width = 1 };
    const width = std.unicode.utf8ByteSequenceLength(text[0]) catch return bad;
    if (width > text.len) return bad;
    const code_point = std.unicode.utf8Decode(text[0..width]) catch return bad;
    return .{ .code_point = code_point, .width = width };
}

fn is_alnum(c: u8) bool {
    return std.ascii.isAlphanumeric(c);
}

/// A literal search with ignore case keeps each character in the table.
fn check_literal(pattern: []const u8) ?Refusal {
    var count: u32 = 0;
    var i: usize = 0;
    while (i < pattern.len) : (count += 1) {
        if (count >= SLOTS_MAX) return refuse(.too_many, i, i);
        i += decode(pattern[i..]).width;
    }
    return null;
}

fn check_regex(p: []const u8) ?Refusal {
    var i: usize = 0;
    var depth: u32 = 0;
    var count: u32 = 0;
    var later: ?Refusal = null;
    if (std.mem.startsWith(u8, p, CASE_BLIND_PREFIX)) i = CASE_BLIND_PREFIX.len;
    // bounded: each pass takes at least one byte or returns
    while (i < p.len) {
        if (count >= SLOTS_MAX) return refuse(.too_many, i, i);
        switch (p[i]) {
            '\\' => {
                if (i + 1 >= p.len) {
                    i += 1; // the parser names the trailing \
                    continue;
                }
                const n = p[i + 1];
                switch (n) {
                    'b', 'B' => {
                        if (i + 2 < p.len and p[i + 2] == '{') {
                            return refuse(.word_boundary_brace, i, i + 3);
                        }
                        i += 2;
                    },
                    'f', 'n', 'r', 't' => i += 2,
                    'd', 's', 'w', 'D', 'S', 'W' => {
                        count += 1;
                        i += 2;
                    },
                    'x', 'u', 'U', 'a', 'v' => switch (escape(p, i)) {
                        .bad => |end| return refuse(.escape_invalid, i, end),
                        .code_point => |c| {
                            if (c.value == 0 and later == null) later = refuse(.nul, i, c.next);
                            count += 1;
                            i = c.next;
                        },
                    },
                    else => {
                        if (n >= 0x80 or is_alnum(n) or n == '<' or n == '>') {
                            const width = decode(p[i + 1 ..]).width;
                            return refuse(.escape_unknown, i, i + 1 + width);
                        }
                        count += 1;
                        i += 2;
                    },
                }
            },
            '[' => switch (class(p, i)) {
                .refused => |refusal| return refusal,
                .scanned => |c| {
                    if (c.only_nul and later == null) later = refuse(.nul, i, c.next);
                    count += 1;
                    i = c.next;
                },
            },
            '(' => {
                if (std.mem.startsWith(u8, p[i..], "(?:")) {
                    i += 3;
                } else if (i + 1 < p.len and p[i + 1] == '?') {
                    const close = std.mem.findScalar(u8, p[i..], ')');
                    return refuse(.group_kind, i, if (close) |c| i + c + 1 else p.len);
                } else {
                    i += 1;
                }
                depth += 1;
                if (i < p.len and p[i] == ')') count += 1; // an empty group
            },
            ')' => {
                if (depth == 0) return refuse(.paren_unmatched, i, i + 1);
                depth -= 1;
                i += 1;
            },
            '{' => {
                const start = i;
                const repetition = repetition_end(p, i) orelse
                    return refuse(.repetition_invalid, i, p.len);
                if (repetition.zero) count += 1;
                i = repetition.end;
                // A lazy repetition matches the same lines.
                if (i < p.len and p[i] == '?') i += 1;
                if (repetition.zero and later == null and i < p.len) switch (p[i]) {
                    '*', '+', '?', '{' => later = refuse(.zero_count_repeated, start, i),
                    else => {},
                };
            },
            '#', 0 => {
                count += 1;
                i += 1;
            },
            else => {
                const d = decode(p[i..]);
                if (d.code_point >= SLOT_FIRST or d.code_point == BOM) count += 1;
                i += d.width;
            },
        }
    }
    return later;
}

const Escape = union(enum) {
    /// The end of the bad escape's bytes.
    bad: usize,
    code_point: struct { value: u21, next: usize },
};

/// The escape at p[i] (a \ before x u U a or v): \a, \v, \xHH, \uHHHH, \UHHHHHHHH, or one of
/// the last three with {hex}.
fn escape(p: []const u8, i: usize) Escape {
    assert(i + 1 < p.len and p[i] == '\\');
    const n = p[i + 1];
    switch (n) {
        'v' => return .{ .code_point = .{ .value = 0x0B, .next = i + 2 } },
        'a' => return .{ .code_point = .{ .value = 0x07, .next = i + 2 } },
        'x', 'u', 'U' => {},
        else => unreachable,
    }
    var start = i + 2;
    var end = start + @as(usize, switch (n) {
        'x' => 2,
        'u' => 4,
        else => 8,
    });
    var next: usize = 0;
    if (start < p.len and p[start] == '{') {
        const close = std.mem.findScalar(u8, p[start..], '}') orelse return .{ .bad = p.len };
        end = start + close;
        start += 1;
        next = end + 1;
    } else {
        if (end > p.len) return .{ .bad = p.len };
        next = end;
    }
    if (end <= start) return .{ .bad = next };
    var value: u32 = 0;
    for (p[start..end]) |digit| {
        const d = std.fmt.charToDigit(digit, 16) catch return .{ .bad = next };
        value = value * 16 + d;
        if (value > 0x10FFFF) return .{ .bad = next };
    }
    if (value >= 0xD800 and value <= 0xDFFF) return .{ .bad = next };
    return .{ .code_point = .{ .value = @intCast(value), .next = next } };
}

const Repetition = struct { end: usize, zero: bool };

/// The repetition {n}, {n,} or {n,m} at p[i] (a {): the index after it, and whether its count
/// is 0 ({0} or {0,0}). Null: no repetition ({,m} too).
fn repetition_end(p: []const u8, i: usize) ?Repetition {
    assert(p[i] == '{');
    var comma = false;
    var lower: u32 = 0;
    var upper: u32 = 0;
    var lower_digits: u32 = 0;
    var upper_digits: u32 = 0;
    for (p[i + 1 ..], i + 1..) |c, j| switch (c) {
        '0'...'9' => {
            const d = c - '0';
            if (comma) {
                upper = @min(upper * 10 + d, 1 << 20);
                upper_digits += 1;
            } else {
                lower = @min(lower * 10 + d, 1 << 20);
                lower_digits += 1;
            }
        },
        ',' => {
            if (comma) return null;
            comma = true;
        },
        '}' => {
            if (lower_digits == 0) return null;
            const zero = lower == 0 and (!comma or (upper_digits > 0 and upper == 0));
            return .{ .end = j + 1, .zero = zero };
        },
        else => return null,
    };
    return null;
}

const Class = union(enum) {
    refused: Refusal,
    /// next: the index after the class's ]. only_nul: the class matches NUL alone.
    scanned: struct { next: usize, only_nul: bool },
};

const Member = union(enum) {
    refused: Refusal,
    code_point: struct { value: u21, next: usize },
    /// \d \s \w or a negation: its end.
    shorthand: usize,
};

/// A range follows at p[j]: a - that is not the class's last character.
fn range_follows(p: []const u8, j: usize) bool {
    return j + 1 < p.len and p[j] == '-' and p[j + 1] != ']';
}

/// The class at p[i] (a [): characters, ranges, \d \s \w and negations, POSIX classes; a ]
/// first in it is a member.
fn class(p: []const u8, i: usize) Class {
    assert(p[i] == '[');
    var j = i + 1;
    var negated = false;
    if (j < p.len and p[j] == '^') {
        negated = true;
        j += 1;
    }
    var only_nul = !negated;
    var members: u32 = 0;
    var first = true;
    // bounded: each pass takes at least one byte or returns
    while (true) : (first = false) {
        if (j >= p.len) return .{ .refused = refuse(.class_unclosed, i, p.len) };
        const c = p[j];
        if (c == ']' and !first) break;
        if (c == '[') {
            const end = std.mem.find(u8, p[j..], ":]");
            if (j + 1 >= p.len or p[j + 1] != ':' or end == null) {
                return .{ .refused = refuse(.class_nested, j, j + 1) };
            }
            var name = if (end.? >= 2) p[j + 2 .. j + end.?] else "";
            if (std.mem.startsWith(u8, name, "^")) name = name[1..];
            if (std.meta.stringToEnum(Posix, name) == null) {
                return .{ .refused = refuse(.class_posix_unknown, j, j + end.? + 2) };
            }
            only_nul = false;
            j += end.? + 2;
            if (range_follows(p, j)) {
                return .{ .refused = refuse(.class_range_from_class, j, j + 1) };
            }
            continue;
        }
        if ((c == '&' or c == '-' or c == '~') and j + 1 < p.len and p[j + 1] == c) {
            return .{ .refused = refuse(.class_set_operation, j, j + 2) };
        }
        const low = switch (member(p, j)) {
            .refused => |refusal| return .{ .refused = refusal },
            .shorthand => |next| {
                only_nul = false;
                j = next;
                if (range_follows(p, j)) {
                    return .{ .refused = refuse(.class_range_from_class, j, j + 1) };
                }
                continue;
            },
            .code_point => |code_point| code_point,
        };
        j = low.next;
        var high = low.value;
        if (range_follows(p, j)) {
            const end = switch (member(p, j + 1)) {
                .refused => |refusal| return .{ .refused = refusal },
                .shorthand => return .{ .refused = refuse(.class_range_from_class, j, j + 1) },
                .code_point => |code_point| code_point,
            };
            if (end.value < low.value) {
                return .{ .refused = refuse(.class_range_invalid, j, end.next) };
            }
            high = end.value;
            j = end.next;
        }
        if (low.value != 0 or high != 0) only_nul = false;
        members += 1;
    }
    return .{ .scanned = .{ .next = j + 1, .only_nul = only_nul and members > 0 } };
}

/// The POSIX classes a class may hold, as [:name:] or [:^name:].
const Posix = enum {
    alnum,
    alpha,
    ascii,
    blank,
    cntrl,
    digit,
    graph,
    lower,
    print,
    punct,
    space,
    upper,
    word,
    xdigit,
};

/// One class member at p[j]: a character, or a shorthand (\d \s \w and negations).
fn member(p: []const u8, j: usize) Member {
    if (p[j] != '\\') {
        const d = decode(p[j..]);
        return .{ .code_point = .{ .value = d.code_point, .next = j + d.width } };
    }
    if (j + 1 >= p.len) return .{ .refused = refuse(.class_unclosed, j, p.len) };
    const n = p[j + 1];
    const value: u21 = switch (n) {
        'd', 's', 'w', 'D', 'S', 'W' => return .{ .shorthand = j + 2 },
        'f' => 0x0C,
        'n' => '\n',
        'r' => '\r',
        't' => '\t',
        'x', 'u', 'U', 'v', 'a' => return switch (escape(p, j)) {
            .bad => |end| .{ .refused = refuse(.class_escape, j, end) },
            .code_point => |c| .{ .code_point = .{ .value = c.value, .next = c.next } },
        },
        else => if (n < 0x80 and !is_alnum(n)) n else {
            const width = decode(p[j + 1 ..]).width;
            return .{ .refused = refuse(.class_escape, j, j + 1 + width) };
        },
    };
    return .{ .code_point = .{ .value = value, .next = j + 2 } };
}

const testing = std.testing;

fn expect_refusal(pattern: []const u8, kind: Kind, bytes: []const u8) !void {
    const refusal = check(pattern, false, false) orelse return error.TestExpectedRefusal;
    try testing.expectEqual(kind, refusal.kind);
    try testing.expectEqualStrings(bytes, pattern[refusal.start..refusal.end]);
}

test "grep syntax: each refused construct gives its kind and its bytes" {
    try expect_refusal("\\pL", .escape_unknown, "\\p");
    try expect_refusal("a\\<", .escape_unknown, "\\<");
    try expect_refusal("\\b{start}", .word_boundary_brace, "\\b{");
    try expect_refusal("\\x4", .escape_invalid, "\\x4");
    try expect_refusal("\\xZZ", .escape_invalid, "\\xZZ");
    try expect_refusal("\\x{110000}", .escape_invalid, "\\x{110000}");
    try expect_refusal("\\u{D800}x", .escape_invalid, "\\u{D800}");
    try expect_refusal("\\x{41", .escape_invalid, "\\x{41");
    try expect_refusal("[a", .class_unclosed, "[a");
    try expect_refusal("[a\\", .class_unclosed, "\\");
    try expect_refusal("[z-a]", .class_range_invalid, "-a");
    try expect_refusal("[\\d-z]", .class_range_from_class, "-");
    try expect_refusal("[a-\\d]", .class_range_from_class, "-");
    try expect_refusal("[[:alpha:]-z]", .class_range_from_class, "-");
    try expect_refusal("[[a]]", .class_nested, "[");
    try expect_refusal("[[:alfa:]]", .class_posix_unknown, "[:alfa:]");
    try expect_refusal("[a&&b]", .class_set_operation, "&&");
    try expect_refusal("[\\q]", .class_escape, "\\q");
    try expect_refusal("[\\xZ]", .class_escape, "\\xZ]");
    try expect_refusal("(?x)a", .group_kind, "(?x)");
    try expect_refusal("a(?i)b", .group_kind, "(?i)");
    try expect_refusal("(?P<n>a", .group_kind, "(?P<n>a");
    try expect_refusal("a)", .paren_unmatched, ")");
    try expect_refusal("^a{,3}$", .repetition_invalid, "{,3}$");
    try expect_refusal("a{x}", .repetition_invalid, "{x}");
    try expect_refusal("x{2", .repetition_invalid, "{2");
    try expect_refusal("a{0}*", .zero_count_repeated, "{0}");
    try expect_refusal("a{0,0}?{2}", .zero_count_repeated, "{0,0}?");
    try expect_refusal("\\x00", .nul, "\\x00");
    try expect_refusal("[\\x00]", .nul, "[\\x00]");
    // A refusal before the parse comes first, wherever it is.
    try expect_refusal("\\x00(?x)", .group_kind, "(?x)");
}

test "grep syntax: valid patterns and plain substrings pass" {
    for ([_][]const u8{
        "(?i)^\\w+ ", "[\\x00a]", "[^\\x00]", "a{0}",   "a{0}?",   "()",  "(?:)",
        "\\{x\\}",    "[]a]",     "[\\]]",    "a{1,2}", "\\x{41}", "\\a", "[[:^alpha:]]",
        "a\\",
        "café|naïve",
        "f%(",
    }) |pattern| {
        try testing.expectEqual(@as(?Refusal, null), check(pattern, false, false));
    }
    // A plain substring and a literal search without ignore case are not read as regexes.
    try testing.expectEqual(@as(?Refusal, null), check("a\\pL", true, false));
    try testing.expectEqual(@as(?Refusal, null), check("abc", false, false));
}

test "grep syntax: a lookaround group is seen outside escapes and classes" {
    for ([_][]const u8{ "a(?=b)", "(?!b)", "(?<=[(])b", "(x(?<!y))", "[]](?=b)" }) |pattern| {
        try testing.expect(has_lookaround(pattern));
    }
    for ([_][]const u8{ "\\(?=b", "[(?=b)]", "(?<name>a)", "(?:a)", "(", "a\\" }) |pattern| {
        try testing.expect(!has_lookaround(pattern));
    }
}

test "grep syntax: past the table's slots the pattern is refused, never cut" {
    var buffer: [2 * (SLOTS_MAX + 1)]u8 = undefined;
    const many = buffer[0 .. SLOTS_MAX + 1];
    @memset(many, 'a');
    // A case-blind literal search keeps each character: one past the slots.
    const literal = check(many, true, true) orelse return error.TestExpectedRefusal;
    try testing.expectEqual(Kind.too_many, literal.kind);
    try testing.expectEqual(@as(?Refusal, null), check(many[0..SLOTS_MAX], true, true));
    // A regex keeps each escape.
    for (0..SLOTS_MAX + 1) |k| buffer[2 * k ..][0..2].* = "\\.".*;
    const escapes = check(&buffer, false, false) orelse return error.TestExpectedRefusal;
    try testing.expectEqual(Kind.too_many, escapes.kind);
    try testing.expectEqual(@as(?Refusal, null), check(buffer[0 .. 2 * SLOTS_MAX], false, false));
}
