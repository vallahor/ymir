//! The edit tool's search and the texts of a failed edit: where a missing old nearly is,
//! with a filled retry; the candidates of a repeated old; the match near=LINE picks.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

/// File lines a missed edit shows at most, and their bytes.
pub const NEAR_LINES: usize = 40;
pub const NEAR_BYTES: usize = 3000;
/// The largest old + new of the filled retry.
pub const RETRY_BYTES: usize = 2000;
/// The farthest a match picked by near=LINE may start from that line.
pub const PICK_LINES: u64 = 40;
/// The candidates of a repeated old: matches, lines around each, and bytes at most.
pub const AMBIGUITY_CANDIDATES: u32 = 3;
pub const AMBIGUITY_CONTEXT_LINES: u32 = 3;
pub const AMBIGUITY_LINES: u32 = AMBIGUITY_CANDIDATES * AMBIGUITY_CONTEXT_LINES;
pub const AMBIGUITY_BYTES: usize = 2048;
pub const AMBIGUITY_LINE_BYTES: usize = 240;
/// Bytes kept free at the end of the candidates for the partial-output line.
const AMBIGUITY_FOOTER_BYTES: usize = 160;
/// Bytes of a line quoted in a miss hint; a longer one is cut and ends with "…".
const SHORT_BYTES: usize = 100;
/// The shortest common start (indentation ignored) that makes a file line the nearest.
const PREFIX_BYTES_MIN: usize = 4;
/// Fuzzy/line-overlap snippet bounds on missed old: ~10-12 exact numbered lines.
pub const FUZZY_SNIPPET_LINES: usize = 12;
const FUZZY_CONTEXT_BEFORE: usize = 4;
const FUZZY_CONTEXT_AFTER: usize = 6;
const FUZZY_FILE_LINES_MAX: usize = 4096;
const FUZZY_WANT_LINES_MAX: usize = 32;
const FUZZY_TOKENS_MAX: usize = 32;
const FUZZY_SCORE_MIN: u32 = 50;
/// A file or old with more lines gets no miss hint, near text or retry: the search
/// keeps one slice per line.
pub const HINT_LINES_MAX: usize = 1 << 20;

const SPACE = " \t\r\n\x0b\x0c";

/// The last sentence of every failed edit.
pub const NOTHING_WRITTEN = " Nothing from this call was written to the target file.";

pub const MissingOptions = struct {
    /// True for one edit when near is enabled.
    offer_retry: bool,
    /// Set only when a fresh read confirms the original disk bytes.
    exact_span: ?[]const u8,
};

/// The failure of edit `number` whose old is not in the file. `original`: the file on
/// disk; `path`: the path as the call gave it (the retry repeats it).
pub fn missing(
    arena: Allocator,
    original: []const u8,
    old: []const u8,
    new: []const u8,
    number: usize,
    shown_path: []const u8,
    path: []const u8,
    options: MissingOptions,
) Allocator.Error![]const u8 {
    assert(number >= 1);
    assert(old.len > 0);
    const stage = if (number > 1) " after earlier staged edits" else "";
    const clue = if (new.len > 0 and std.mem.find(u8, original, new) != null)
        " new occurs in the original disk text; this may indicate an earlier edit, but does " ++
            "not prove this edit was applied."
    else
        "";
    var hint: []const u8 = "";
    var near: []const u8 = "";
    var retry_text: []const u8 = "";
    const file_lines = try split_lines(arena, original);
    const want_lines = try split_lines(arena, std.mem.trimEnd(u8, old, "\n"));
    if (file_lines) |file| if (want_lines) |want| {
        hint = try miss_hint(arena, file, want);
        if (try near_place(arena, file, want)) |place| {
            near = try near_text(arena, file, want.len, place, shown_path);
            if (options.offer_retry)
                retry_text = try retry(arena, file, want.len, place, old, new, path);
        } else if (fuzzy_place(file, want)) |place| {
            near = try fuzzy_text(arena, file, want.len, place, shown_path);
        }
    };
    const exact = if (options.exact_span) |span|
        try arena.print("\nold (exact file bytes, Lua string): {f}{s}", .{
            Quoted{ .text = span }, if (near.len == 0) "\n" else "",
        })
    else
        "";
    const args = .{ number, shown_path, stage, clue, hint, exact, near, retry_text };
    return arena.print("edit {d}: old not found in {s}{s} (it must match exactly, " ++
        "whitespace included).{s} Original disk context (earlier edits in this batch were not " ++
        "applied): {s}{s}{s}{s}", args);
}

/// Find a short, unique span that differs only in leading spaces or tabs. Keep the disk
/// bytes and the anchor's final newline shape; do not use this search to apply an edit.
pub fn exact_indent_span(original: []const u8, old: []const u8) ?[]const u8 {
    assert(old.len > 0);
    if (old.len > RETRY_BYTES or trim(old).len == 0) return null;
    const final_newline = old[old.len - 1] == '\n';
    const anchor = old[0 .. old.len - @intFromBool(final_newline)];
    var found: ?[]const u8 = null;
    var offset: usize = 0;
    var lines = std.mem.splitScalar(u8, original, '\n');
    while (lines.next()) |line| {
        defer offset += line.len + 1;
        const bytes = indent_match_bytes(original[offset..], anchor, final_newline) orelse
            continue;
        if (found != null) return null;
        found = original[offset..][0..bytes];
    }
    const span = found orelse return null;
    if (span.len > RETRY_BYTES or !std.unicode.utf8ValidateSlice(span)) return null;
    if (std.mem.find(u8, original, old) != null) return null;
    // The edit tool also searches inside lines, not only at their starts.
    const first = std.mem.find(u8, original, span) orelse unreachable;
    if (std.mem.findPos(u8, original, first + 1, span) != null) return null;
    return span;
}

fn indent_match_bytes(disk: []const u8, anchor: []const u8, final_newline: bool) ?usize {
    var disk_lines = std.mem.splitScalar(u8, disk, '\n');
    var anchor_lines = std.mem.splitScalar(u8, anchor, '\n');
    var bytes: usize = 0;
    while (anchor_lines.next()) |want| {
        const line = disk_lines.next() orelse return null;
        const body = std.mem.trimStart(u8, line, " \t");
        if (!std.mem.eql(u8, body, std.mem.trimStart(u8, want, " \t"))) return null;
        bytes += line.len;
        if (anchor_lines.peek() != null or final_newline) {
            if (bytes == disk.len) return null;
            bytes += 1;
        }
    }
    return bytes;
}

/// The failure of edit `number` whose old matches more than once in `text`. `staged`:
/// `text` holds the earlier edits of the batch.
pub fn repeated(
    arena: Allocator,
    text: []const u8,
    old: []const u8,
    number: usize,
    shown_path: []const u8,
    staged: bool,
) Allocator.Error![]const u8 {
    return arena.print(
        "edit {d}: old is found more than once in {s}. Expand old with exact " ++
            "surrounding context until it is unique.{s}",
        .{ number, shown_path, try ambiguity(arena, text, old, shown_path, staged) },
    );
}

/// The lines of a text split at '\n' (a final line end gives a last empty line); null over
/// HINT_LINES_MAX lines.
fn split_lines(arena: Allocator, text: []const u8) Allocator.Error!?[]const []const u8 {
    const count = std.mem.countScalar(u8, text, '\n') + 1;
    if (count > HINT_LINES_MAX) return null;
    const lines = try arena.alloc([]const u8, count);
    var parts = std.mem.splitScalar(u8, text, '\n');
    for (lines) |*line| line.* = parts.next().?;
    assert(parts.next() == null);
    return lines;
}

fn trim(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, SPACE);
}

fn is_space(c: u8) bool {
    return std.mem.findScalar(u8, SPACE, c) != null;
}

fn code_point_start(c: u8) bool {
    return (c & 0xc0) != 0x80;
}

/// A text as a quoted Lua string: quotes, backslashes and control bytes escaped.
const Quoted = struct {
    text: []const u8,

    pub fn format(quoted: Quoted, w: *Writer) Writer.Error!void {
        try w.writeByte('"');
        for (quoted.text) |c| switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0...8, 11, 12, 14...31, 127 => try w.print("\\x{x:0>2}", .{c}),
            else => try w.writeByte(c),
        };
        try w.writeByte('"');
    }
};

/// A text as a Lua long string whose closing bracket the text does not hold. A first line
/// end is doubled: Lua drops the one that follows the opening bracket.
const Long = struct {
    text: []const u8,

    /// The level: at most the text's length + 1, since each level needs more '=' in the text.
    fn level(long: Long) usize {
        var eq: usize = 1;
        while (eq <= long.text.len and closes_inside(long.text, eq)) eq += 1;
        return eq;
    }

    pub fn format(long: Long, w: *Writer) Writer.Error!void {
        const eq = long.level();
        try w.writeByte('[');
        try w.splatByteAll('=', eq);
        try w.writeByte('[');
        if (long.text.len > 0 and (long.text[0] == '\n' or long.text[0] == '\r'))
            try w.writeByte('\n');
        try w.writeAll(long.text);
        try w.writeByte(']');
        try w.splatByteAll('=', eq);
        try w.writeByte(']');
    }
};

/// The text holds the closing bracket of level eq, or ends with its first part (a "]="
/// before "]=]"), which the closing bracket completes.
fn closes_inside(text: []const u8, eq: usize) bool {
    var at: usize = 0;
    while (std.mem.findScalarPos(u8, text, at, ']')) |close| : (at = close + 1) {
        var n: usize = 0;
        while (close + 1 + n < text.len and text[close + 1 + n] == '=') n += 1;
        if (n != eq) continue;
        if (close + 1 + n == text.len) return true;
        if (text[close + 1 + n] == ']') return true;
    }
    return false;
}

/// A line for a hint: trimmed, cut after SHORT_BYTES at a character start.
fn short(arena: Allocator, line: []const u8) Allocator.Error![]const u8 {
    const t = trim(line);
    if (t.len <= SHORT_BYTES) return t;
    var cut = SHORT_BYTES;
    while (cut > 0 and !code_point_start(t[cut])) cut -= 1;
    return std.mem.concat(arena, u8, &.{ t[0..cut], "…" });
}

/// Where a missing old nearly is, so the next call can fix it without a new read: the
/// lines that match when indentation is ignored, else the longest run of its lines found
/// and the file line where it stops matching.
fn miss_hint(
    arena: Allocator,
    file: []const []const u8,
    want: []const []const u8,
) Allocator.Error![]const u8 {
    var best_at: usize = 0;
    var best_from: usize = 0;
    var best_len: usize = 0;
    for (want, 0..) |w, k| {
        if (trim(w).len == 0) continue;
        for (file, 0..) |f, n| {
            if (!std.mem.eql(u8, trim(f), trim(w))) continue;
            var run: usize = 0;
            while (k + run < want.len and n + run < file.len and
                std.mem.eql(u8, trim(file[n + run]), trim(want[k + run]))) run += 1;
            if (run > best_len) {
                best_at = n;
                best_from = k;
                best_len = run;
            }
        }
        // The earliest of its lines that is in the file.
        if (best_len > 0) break;
    }
    if (best_len == 0) return "No line of old is in the file: read the file again.";
    if (best_from == 0 and best_len == want.len) {
        return arena.print("It matches lines {d}-{d} when indentation is ignored: copy the " ++
            "file's tabs/spaces (read those lines).", .{ best_at + 1, best_at + best_len });
    }
    const end = best_from + best_len;
    if (end < want.len and best_at + best_len < file.len) {
        const theirs = Quoted{ .text = try short(arena, want[end]) };
        const ours = Quoted{ .text = try short(arena, file[best_at + best_len]) };
        return arena.print(
            "Its lines {d}-{d} match file lines {d}-{d} (indentation ignored); its line {d} {f} " ++
                "differs from file line {d} {f}.",
            .{
                best_from + 1,
                end,
                best_at + 1,
                best_at + best_len,
                end + 1,
                theirs,
                best_at + best_len + 1,
                ours,
            },
        );
    }
    if (end < want.len) {
        return arena.print(
            "Its lines {d}-{d} match file lines {d}-{d} (indentation ignored); the file ends " ++
                "there.",
            .{ best_from + 1, end, best_at + 1, best_at + best_len },
        );
    }
    assert(best_from > 0);
    const above = if (best_at > 0)
        try arena.print(
            "file line {d} {f}",
            .{ best_at, Quoted{ .text = try short(arena, file[best_at - 1]) } },
        )
    else
        "the file's start";
    const theirs = Quoted{ .text = try short(arena, want[best_from - 1]) };
    return arena.print(
        "Its lines {d}-{d} match file lines {d}-{d} (indentation ignored); its line {d} {f} " ++
            "differs from {s}.",
        .{ best_from + 1, end, best_at + 1, best_at + best_len, best_from, theirs, above },
    );
}

/// old line k is nearest to file line at (both from 0).
const Place = struct { k: usize, at: usize };

/// a and b are equal when all their blanks are left out.
fn equal_squashed(a: []const u8, b: []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    // Each pass moves both past one byte: at most a.len + 1 passes.
    while (i <= a.len) {
        while (i < a.len and is_space(a[i])) i += 1;
        while (j < b.len and is_space(b[j])) j += 1;
        if (i == a.len or j == b.len) return i == a.len and j == b.len;
        if (a[i] != b[j]) return false;
        i += 1;
        j += 1;
    }
    unreachable;
}

/// The bytes a and b start with in common, ending at a character start.
fn prefix_length(a: []const u8, b: []const u8) usize {
    var p: usize = 0;
    while (p < a.len and p < b.len and a[p] == b[p]) p += 1;
    while (p > 0 and p < b.len and !code_point_start(b[p])) p -= 1;
    return p;
}

/// Where old first goes wrong: its first line that is no exact file line, found again
/// with all blanks ignored, else as the file line with the longest common start (indentation
/// ignored, PREFIX_BYTES_MIN at least); when every line is in the file, where its first line
/// is. Null when there is no such place.
fn near_place(
    arena: Allocator,
    file: []const []const u8,
    want: []const []const u8,
) Allocator.Error!?Place {
    assert(want.len > 0);
    var exact: std.StringHashMapUnmanaged(void) = .empty;
    try exact.ensureTotalCapacity(arena, @intCast(file.len));
    for (file) |f| exact.putAssumeCapacity(std.mem.trimEnd(u8, f, "\r"), {});
    for (want, 0..) |line, k| {
        const w = std.mem.trimEnd(u8, line, "\r");
        if (exact.contains(w) or trim(w).len == 0) continue;
        for (file, 0..) |f, n| {
            if (equal_squashed(f, w)) return .{ .k = k, .at = n };
        }
        if (want.len >= 2) {
            if (overlap_place(file, want, k)) |aligned| return aligned;
        }
        const tw = std.mem.trimStart(u8, w, SPACE);
        var best: usize = PREFIX_BYTES_MIN - 1;
        var found: ?usize = null;
        for (file, 0..) |f, n| {
            const p = prefix_length(std.mem.trimStart(u8, f, SPACE), tw);
            if (p > best) {
                found = n;
                best = p;
            }
        }
        const at = found orelse return null;
        return .{ .k = k, .at = at };
    }
    const first = std.mem.trimEnd(u8, want[0], "\r");
    if (first.len == 0) return null;
    for (file, 0..) |f, n| {
        if (std.mem.eql(u8, std.mem.trimEnd(u8, f, "\r"), first)) return .{ .k = 0, .at = n };
    }
    return null;
}

/// Best multi-line alignment when at least two non-blank lines of `want` match (ignoring
/// whitespace) at the same offset in `file`, or when a single non-blank line matches and the
/// mismatched line `mismatch_k` has no prefix match of its own.
fn overlap_place(file: []const []const u8, want: []const []const u8, mismatch_k: usize) ?Place {
    if (file.len == 0 or file.len > FUZZY_FILE_LINES_MAX) return null;
    const want_len = @min(want.len, FUZZY_WANT_LINES_MAX);
    var best_hits: usize = 0;
    var best_start: usize = 0;
    for (0..file.len) |start| {
        var hits: usize = 0;
        var j: usize = 0;
        while (j < want_len and start + j < file.len) : (j += 1) {
            const w = trim(want[j]);
            if (w.len == 0) continue;
            if (equal_squashed(file[start + j], w)) hits += 1;
        }
        if (hits > best_hits) {
            best_hits = hits;
            best_start = start;
        }
    }
    if (best_hits == 0) return null;
    // Prefer an existing prefix match when only one line matched without an adjacent miss.
    if (best_hits == 1) {
        const at = best_start + mismatch_k;
        if (at >= file.len) return null;
        const w = std.mem.trimStart(u8, std.mem.trimEnd(u8, want[mismatch_k], "\r"), SPACE);
        const f = std.mem.trimStart(u8, file[at], SPACE);
        if (prefix_length(f, w) < PREFIX_BYTES_MIN) return .{ .k = mismatch_k, .at = at };
        return null;
    }
    const at = @min(best_start + mismatch_k, file.len - 1);
    return .{ .k = mismatch_k, .at = at };
}

fn is_token_byte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// Extracts up to `FUZZY_TOKENS_MAX` identifier/word tokens of length >= 2 from `line`.
fn line_tokens(line: []const u8, out: *[FUZZY_TOKENS_MAX][]const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < line.len and count < FUZZY_TOKENS_MAX) {
        while (i < line.len and !is_token_byte(line[i])) : (i += 1) {}
        const start = i;
        while (i < line.len and is_token_byte(line[i])) : (i += 1) {}
        if (i - start >= 2) {
            out[count] = line[start..i];
            count += 1;
        }
    }
    return count;
}

/// Similarity score 0..100 between two trimmed non-blank lines using token and trigram overlap.
fn line_similarity(file_line: []const u8, want_line: []const u8) u32 {
    const f = trim(file_line);
    const w = trim(want_line);
    if (f.len == 0 or w.len == 0) return 0;
    if (std.mem.eql(u8, f, w)) return 100;
    if (equal_squashed(f, w)) return 95;

    var w_toks: [FUZZY_TOKENS_MAX][]const u8 = undefined;
    var f_toks: [FUZZY_TOKENS_MAX][]const u8 = undefined;
    const wn = line_tokens(w, &w_toks);
    const fn_count = line_tokens(f, &f_toks);
    var tok_score: u32 = 0;
    if (wn > 0 and fn_count > 0) {
        var matched_bytes: usize = 0;
        var matched_tokens: usize = 0;
        var total_bytes: usize = 0;
        for (w_toks[0..wn]) |wt| {
            total_bytes += wt.len;
            for (f_toks[0..fn_count]) |ft| {
                if (std.mem.eql(u8, wt, ft)) {
                    matched_bytes += wt.len;
                    matched_tokens += 1;
                    break;
                }
            }
        }
        if ((matched_bytes >= 5 or matched_tokens >= 2) and total_bytes > 0) {
            const denom = @max(total_bytes, f.len / 2);
            tok_score = @intCast(@min(90, (matched_bytes * 90) / denom));
        }
    }

    var tri_score: u32 = 0;
    if (w.len >= 4 and f.len >= 4) {
        const cap_w = @min(w.len, 160);
        var hits: usize = 0;
        var total: usize = 0;
        var i: usize = 0;
        while (i + 3 <= cap_w) : (i += 1) {
            const tri = w[i .. i + 3];
            if (is_space(tri[0]) and is_space(tri[1]) and is_space(tri[2])) continue;
            total += 1;
            if (std.mem.find(u8, f, tri) != null) hits += 1;
        }
        if (hits >= 2 and total > 0) {
            tri_score = @intCast(@min(85, (hits * 85) / total));
        }
    }
    return @max(tok_score, tri_score);
}

/// Best fuzzy/line-overlap candidate when exact, squashed, and prefix matching found none.
fn fuzzy_place(file: []const []const u8, want: []const []const u8) ?Place {
    if (file.len == 0 or want.len == 0 or file.len > FUZZY_FILE_LINES_MAX) return null;
    const want_len = @min(want.len, FUZZY_WANT_LINES_MAX);
    var non_blank: usize = 0;
    var first_k: usize = 0;
    for (want[0..want_len], 0..) |line, k| {
        if (trim(line).len == 0) continue;
        if (non_blank == 0) first_k = k;
        non_blank += 1;
    }
    if (non_blank == 0) return null;

    var best_score: u32 = 0;
    var best_place: ?Place = null;
    for (0..file.len) |start| {
        var sum: u32 = 0;
        var max_line: u32 = 0;
        var best_k: usize = first_k;
        var j: usize = 0;
        while (j < want_len and start + j < file.len) : (j += 1) {
            const s = line_similarity(file[start + j], want[j]);
            sum += s;
            if (s > max_line) {
                max_line = s;
                best_k = j;
            }
        }
        const avg = sum / @as(u32, @intCast(non_blank));
        if (max_line >= FUZZY_SCORE_MIN and (avg >= FUZZY_SCORE_MIN or max_line >= 55)) {
            if (sum > best_score) {
                best_score = sum;
                best_place = .{ .k = best_k, .at = start + best_k };
            }
        }
    }
    return best_place;
}

/// Bounded exact numbered snippet (~10-12 lines) around a fuzzy/line-overlap candidate.
fn fuzzy_text(
    arena: Allocator,
    file: []const []const u8,
    count: usize,
    place: Place,
    shown_path: []const u8,
) Allocator.Error![]const u8 {
    assert(place.k < count);
    assert(place.at < file.len);
    var out: std.ArrayList(u8) = .empty;
    const anchor = place.at -| place.k;
    const from = anchor -| FUZZY_CONTEXT_BEFORE;
    const desired_to = @max(
        anchor + count + FUZZY_CONTEXT_AFTER,
        place.at + FUZZY_CONTEXT_AFTER + 1,
    );
    const to = @min(desired_to, file.len, from + FUZZY_SNIPPET_LINES);
    try out.print(
        arena,
        "\nclosest match near {s}:{d}-{d} (copy exact old from it):",
        .{ shown_path, from + 1, to },
    );
    var size: usize = 0;
    for (from..to) |i| {
        const start = out.items.len;
        try out.print(arena, "\n{d:>6}\t{s}", .{ i + 1, file[i] });
        size += out.items.len - start;
        if (size > NEAR_BYTES and i > place.at) {
            out.shrinkRetainingCapacity(start);
            break;
        }
    }
    return out.items;
}

/// The file where old (of `count` lines) would be: from the line before its first line to
/// 2 lines after its last, numbered as read shows them, NEAR_LINES and NEAR_BYTES at most.
fn near_text(
    arena: Allocator,
    file: []const []const u8,
    count: usize,
    place: Place,
    shown_path: []const u8,
) Allocator.Error![]const u8 {
    assert(place.k < count);
    assert(place.at < file.len);
    var out: std.ArrayList(u8) = .empty;
    try out.print(
        arena,
        "\nnearest to old line {d}: {s}:{d}; the file there now (copy old from it):",
        .{ place.k + 1, shown_path, place.at + 1 },
    );
    const from = if (place.at > place.k) place.at - place.k - 1 else 0;
    const to = @min(
        @max(place.at + count + 2 - place.k, place.at + 3),
        file.len,
        from + NEAR_LINES,
    );
    var size: usize = 0;
    for (from..to) |i| {
        const start = out.items.len;
        try out.print(arena, "\n{d:>6}\t{s}", .{ i + 1, file[i] });
        size += out.items.len - start;
        if (size > NEAR_BYTES and i > place.at) {
            out.shrinkRetainingCapacity(start);
            break;
        }
    }
    return out.items;
}

/// The filled retry: the same edit with old the file's lines at the near place (as many
/// as old has) and near= their first line, so it applies there as sent. "" when there is
/// no such place, the lines are old, or old + new pass RETRY_BYTES.
fn retry(
    arena: Allocator,
    file: []const []const u8,
    count: usize,
    place: Place,
    old: []const u8,
    new: []const u8,
    path: []const u8,
) Allocator.Error![]const u8 {
    if (place.at < place.k) return "";
    const from = place.at - place.k;
    if (from + count > file.len) return "";
    const joined = try std.mem.join(arena, "\n", file[from..][0..count]);
    const lines = if (std.mem.endsWith(u8, old, "\n"))
        try std.mem.concat(arena, u8, &.{ joined, "\n" })
    else
        joined;
    if (std.mem.eql(u8, lines, old) or lines.len + new.len > RETRY_BYTES) return "";
    return arena.print("\nIf the file lines at {s}:{d} are the ones old meant: this edit " ++
        "replaces them with your new; a failed edit writes nothing.\nedit{{path={f}," ++
        " old={f}, new={f}, near={d}}}", .{
        path,
        from + 1,
        Quoted{ .text = path },
        Long{ .text = lines },
        Long{ .text = new },
        from + 1,
    });
}

/// The first matches of a repeated old with the lines around them, from the bytes: no
/// line array, no count of all matches. Columns are byte columns; overlapping matches count.
fn ambiguity(
    arena: Allocator,
    text: []const u8,
    old: []const u8,
    shown_path: []const u8,
    staged: bool,
) Allocator.Error![]const u8 {
    assert(old.len > 0);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(
        arena,
        "\nCandidate locations (1-based byte columns) and exact line context: ",
    );
    try out.appendSlice(arena, if (staged)
        "staged text after earlier edits, NOT current disk bytes. Read disk and rebuild the " ++
            "full batch for a new call.\n"
    else
        "original disk bytes.\n");
    const room = AMBIGUITY_BYTES - AMBIGUITY_FOOTER_BYTES;
    var from: usize = 0;
    var line: usize = 1;
    var line_start: usize = 0;
    var shown: u32 = 0;
    var lines: u32 = 0;
    var partial = false;
    while (shown < AMBIGUITY_CANDIDATES) {
        const at = std.mem.findPos(u8, text, from, old) orelse break;
        const between = text[from..at];
        line += std.mem.countScalar(u8, between, '\n');
        if (std.mem.findScalarLast(u8, between, '\n')) |nl| line_start = from + nl + 1;
        const header = try arena.print("{s}:{d}:{d}\n", .{ shown_path, line, at - line_start + 1 });
        if (out.items.len + header.len > room) {
            partial = true;
            break;
        }
        try out.appendSlice(arena, header);
        shown += 1;
        var start = line_start;
        var number = line;
        if (start > 0) {
            start = if (std.mem.findScalarLast(u8, text[0 .. start - 1], '\n')) |nl| nl + 1 else 0;
            number -= 1;
        }
        for (0..AMBIGUITY_CONTEXT_LINES) |_| {
            if (start >= text.len) break;
            const end = std.mem.findScalarPos(u8, text, start, '\n') orelse text.len;
            var lo = start;
            if (number == line) lo = @max(start, at -| AMBIGUITY_LINE_BYTES / 3);
            while (lo > start and !code_point_start(text[lo])) lo -= 1;
            var hi = @min(end, lo + AMBIGUITY_LINE_BYTES);
            while (hi > lo and hi < end and !code_point_start(text[hi])) hi -= 1;
            const clipped = lo > start or hi < end;
            const prefix = if (clipped)
                try arena.print("[byte {d}; line clipped] ", .{lo - start + 1})
            else
                "";
            const context_line = try arena.print(
                "{d:>6}\t{s}{s}\n",
                .{ number, prefix, text[lo..hi] },
            );
            if (lines == AMBIGUITY_LINES or out.items.len + context_line.len > room) {
                partial = true;
                break;
            }
            try out.appendSlice(arena, context_line);
            lines += 1;
            partial = partial or clipped;
            start = end + 1;
            number += 1;
        }
        // Overlapping matches count, without a new scan of the bytes before.
        from = at + 1;
        if (text[at] == '\n') {
            line += 1;
            line_start = from;
        }
    }
    // No scan of the rest of the file only to count or rule out more matches.
    if (shown == AMBIGUITY_CANDIDATES or partial) {
        try out.appendSlice(arena, "Partial output: candidate or context limits reached; more " ++
            "matches or context may exist. No exhaustive count was computed.\n");
    }
    return out.items;
}

/// The byte offset of the match of `old` whose first line is closest to `line` (from 1);
/// null on a tie or when the closest one starts more than PICK_LINES lines away. Overlapping
/// matches count.
pub fn pick_near(text: []const u8, old: []const u8, line: u64) ?usize {
    assert(old.len > 0);
    assert(line > 0);
    var best: ?usize = null;
    var best_distance: u64 = std.math.maxInt(u64);
    var tie = false;
    var from: usize = 0;
    var n: u64 = 1;
    while (from < text.len) {
        const at = std.mem.findPos(u8, text, from, old) orelse break;
        n += std.mem.countScalar(u8, text[from..at], '\n');
        const distance = if (n > line) n - line else line - n;
        if (distance < best_distance) {
            best = at;
            best_distance = distance;
            tie = false;
        } else if (distance == best_distance) {
            tie = true;
        }
        from = at + 1;
        if (text[at] == '\n') n += 1;
    }
    if (tie or best_distance > PICK_LINES) return null;
    return best;
}

/// Replaces byte range `[start, end)` in `original` with `replacement`.
pub fn splice(
    arena: Allocator,
    original: []const u8,
    start: usize,
    end: usize,
    replacement: []const u8,
) Allocator.Error![]const u8 {
    assert(start <= end and end <= original.len);
    return std.mem.concat(arena, u8, &.{ original[0..start], replacement, original[end..] });
}

/// An applied edit's span [start, end) in the original file and its size in the staged text.
pub const Span = struct { start: usize, end: usize, size: usize };

/// Keeps in `spans` (sorted by start) the original span of the staged range [s, e) that n bytes
/// replace, merged with the spans of earlier edits it touches (an old that quotes their
/// new).
pub fn staged_keep(
    arena: Allocator,
    spans: *std.ArrayList(Span),
    s: usize,
    e: usize,
    n: usize,
) Allocator.Error!void {
    assert(s <= e);
    var delta: isize = 0;
    var pre: isize = 0;
    var first: usize = 0;
    var last: ?usize = null;
    for (spans.items, 0..) |g, j| {
        const at = @as(isize, @intCast(g.start)) + delta;
        const change = @as(isize, @intCast(g.size)) - @as(isize, @intCast(g.end - g.start));
        if (at + @as(isize, @intCast(g.size)) <= @as(isize, @intCast(s))) {
            delta += change;
            pre = delta;
            first = j + 1;
            continue;
        }
        if (at >= @as(isize, @intCast(e))) break;
        delta += change;
        last = j;
    }
    var start: isize = @as(isize, @intCast(s)) - pre;
    var end: isize = @as(isize, @intCast(e)) - delta;
    if (last) |l| {
        assert(l >= first);
        start = @min(start, @as(isize, @intCast(spans.items[first].start)));
        end = @max(end, @as(isize, @intCast(spans.items[l].end)));
        spans.replaceRangeAssumeCapacity(first, l + 1 - first, &.{});
    }
    const size = end + delta - (start + pre) - @as(
        isize,
        @intCast(e - s),
    ) + @as(isize, @intCast(n));
    try spans.insert(
        arena,
        first,
        .{ .start = @intCast(start), .end = @intCast(end), .size = @intCast(size) },
    );
}

/// The staged offset of an old written against the original text: its one match there
/// (near > 0: near's pick among several, counting the original's lines), when that match
/// overlaps no span of the earlier edits; null otherwise.
pub fn staged_at(original: []const u8, old: []const u8, near: u64, spans: []const Span) ?usize {
    assert(old.len > 0);
    var a = std.mem.find(u8, original, old) orelse return null;
    if (std.mem.findPos(u8, original, a + 1, old) != null) {
        if (near == 0) return null;
        a = pick_near(original, old, near) orelse return null;
    }
    var delta: isize = 0;
    for (spans) |g| {
        if (a < g.end and a + old.len > g.start) return null;
        if (g.end <= a)
            delta += @as(isize, @intCast(g.size)) - @as(isize, @intCast(g.end - g.start));
    }
    return @intCast(@as(isize, @intCast(a)) + delta);
}

const testing = std.testing;

fn lines_of(arena: Allocator, text: []const u8) ![]const []const u8 {
    return (try split_lines(arena, text)).?;
}

fn hint_of(arena: Allocator, file: []const u8, old: []const u8) ![]const u8 {
    return miss_hint(
        arena,
        try lines_of(arena, file),
        try lines_of(arena, std.mem.trimEnd(u8, old, "\n")),
    );
}

fn near_of(arena: Allocator, file: []const u8, old: []const u8) ![]const u8 {
    const lines = try lines_of(arena, file);
    const want = try lines_of(arena, std.mem.trimEnd(u8, old, "\n"));
    const place = try near_place(arena, lines, want) orelse return "";
    return near_text(arena, lines, want.len, place, "a.zig");
}

fn repeat(arena: Allocator, text: []const u8, n: usize) ![]const u8 {
    const out = try arena.alloc(u8, text.len * n);
    for (0..n) |i| @memcpy(out[i * text.len ..][0..text.len], text);
    return out;
}

const FILE = "package a\n\nf :: proc() {\n\tx := 1\n\ty := 2\n}\n";

test "harness edit match: the miss hint names where old nearly is" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Equal lines when indentation is ignored.
    try testing.expectEqualStrings(
        "It matches lines 3-4 when indentation is ignored: copy the file's tabs/spaces (read " ++
            "those lines).",
        try hint_of(arena, FILE, "f :: proc() {\n    x := 1\n"),
    );
    // A run that stops before old's end: the next line of each.
    try testing.expectEqualStrings("Its lines 1-1 match file lines 4-4 (indentation ignored); " ++
        "its line 2 \"y := 3\" differs from file line 5 \"y := 2\".", try hint_of(
        arena,
        FILE,
        "\tx := 1\n\ty := 3\n",
    ));
    // A run that starts after old's first line: the line before each.
    try testing.expectEqualStrings("Its lines 2-2 match file lines 4-4 (indentation ignored); " ++
        "its line 1 \"z := 0\" differs from file line 3 \"f :: proc() {\".", try hint_of(
        arena,
        FILE,
        "\tz := 0\n\tx := 1\n",
    ));
    // The same at the file's first line.
    try testing.expectEqualStrings("Its lines 2-2 match file lines 1-1 (indentation ignored); " ++
        "its line 1 \"zz\" differs from the file's start.", try hint_of(
        arena,
        FILE,
        "zz\npackage a\n",
    ));
    // A run that stops at the file's end.
    try testing.expectEqualStrings(
        "Its lines 1-1 match file lines 2-2 (indentation ignored); the file ends there.",
        try hint_of(arena, "a\nb", "b\nc"),
    );
    // No line of old in the file.
    try testing.expectEqualStrings(
        "No line of old is in the file: read the file again.",
        try hint_of(arena, FILE, "nothing here\n"),
    );
    // A quoted line is cut after 100 bytes at a character start.
    try testing.expectEqualStrings(
        try std.mem.concat(arena, u8, &.{ "a", try repeat(arena, "é", 49), "…" }),
        try short(arena, try std.mem.concat(arena, u8, &.{ "  a", try repeat(arena, "é", 60) })),
    );
}

test "harness edit match: the near lines show the file where old goes wrong" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The first line that is no file line, found with all blanks ignored.
    try testing.expectEqualStrings("\nnearest to old line 2: a.zig:4; the file there now " ++
        "(copy old from it):\n     2\t\n     3\tf :: proc() {\n     4\t\tx := 1\n     " ++
        "5\t\ty := 2\n     6\t}", try near_of(arena, FILE, "f :: proc() {\n\tx:=1\n"));
    // Every line is in the file, but not together: where its first line is.
    try testing.expectEqualStrings("\nnearest to old line 1: a.zig:4; the file there now " ++
        "(copy old from it):\n     3\tf :: proc() {\n     4\t\tx := 1\n     5\t\ty := 2\n " ++
        "    6\t}\n     7\t", try near_of(arena, FILE, "\tx := 1\n}\n"));
    // Else the line with the longest common start.
    try testing.expect(std.mem.startsWith(
        u8,
        try near_of(arena, FILE, "f :: proc(a: int) {\n"),
        "\nnearest to old line 1: a.zig:3;",
    ));
    // No close line: no near text.
    try testing.expectEqualStrings("", try near_of(arena, FILE, "zzz\n"));
    // At most NEAR_LINES lines.
    var file: std.ArrayList(u8) = .empty;
    for (1..101) |i| try file.print(arena, "line {d}\n", .{i});
    var old: std.ArrayList(u8) = .empty;
    try old.appendSlice(arena, "line 5x\n");
    for (6..66) |i| try old.print(arena, "line {d}\n", .{i});
    const long = try near_of(arena, file.items, old.items);
    try testing.expectEqual(NEAR_LINES, std.mem.count(u8, long, "\n") - 1);
    try testing.expect(std.mem.find(u8, long, "\n     4\tline 4\n") != null);
    // At most NEAR_BYTES bytes of lines past the near line.
    file.clearRetainingCapacity();
    old.clearRetainingCapacity();
    const xs = try repeat(arena, "x", 500);
    for (0..30) |i| try file.print(arena, "LINE{d:0>3}{s}\n", .{ i, xs });
    try old.print(arena, "LINE001{s}\n", .{try repeat(arena, "y", 500)});
    for (2..21) |i| try old.print(arena, "LINE{d:0>3}{s}\n", .{ i, xs });
    const wide = try near_of(arena, file.items, old.items);
    try testing.expectEqual(5, std.mem.count(u8, wide, "\n") - 1);
}

test "harness edit match: the retry's strings are valid Lua for any text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings(
        "[=[plain]=]",
        try arena.print("{f}", .{Long{ .text = "plain" }}),
    );
    // A text that holds the closing bracket goes one level up.
    try testing.expectEqualStrings(
        "[==[x ]=]]==]",
        try arena.print("{f}", .{Long{ .text = "x ]=]" }}),
    );
    // A text that ends with the closing bracket's first part too.
    try testing.expectEqualStrings("[==[a]=]==]", try arena.print("{f}", .{Long{ .text = "a]=" }}));
    // A first line end is doubled: Lua drops the first one.
    try testing.expectEqualStrings("[=[\n\nb]=]", try arena.print("{f}", .{Long{ .text = "\nb" }}));
    try testing.expectEqualStrings(
        "\"a\\\"b\\\\c\\n\\x01é\"",
        try arena.print("{f}", .{Quoted{ .text = "a\"b\\c\n\x01é" }}),
    );
}

test "harness edit match: the candidates of a repeated old" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("\nCandidate locations (1-based byte columns) and exact line " ++
        "context: original disk bytes.\nfile.txt:2:1\n     1\tleft\n     2\tsame\n     " ++
        "3\tright\nfile.txt:5:1\n     4\tother\n     5\tsame\n     6\tend\n", try ambiguity(
        arena,
        "left\nsame\nright\nother\nsame\nend\n",
        "same",
        "file.txt",
        false,
    ));
    const Case = struct {
        disk: []const u8,
        old: []const u8,
        first: []const u8,
        second: []const u8,
        context: []const u8,
    };
    const cases = [_]Case{
        .{
            .disk = "one\nsame\npair\nend\nother\nsame\npair\nstop\n",
            .old = "same\npair",
            .first = ":2:1",
            .second = ":6:1",
            .context = "     2\tsame\n     3\tpair",
        },
        .{
            .disk = "banana\n",
            .old = "ana",
            .first = ":1:2",
            .second = ":1:4",
            .context = "     1\tbanana",
        },
        .{
            .disk = "é猫é猫\n",
            .old = "猫",
            .first = ":1:3",
            .second = ":1:8",
            .context = "     1\té猫é猫",
        },
        .{
            .disk = "a\na\na\na\na\n",
            .old = "a",
            .first = ":1:1",
            .second = ":3:1",
            .context = "Partial output",
        },
        .{
            .disk = "head\n\nend\n\n",
            .old = "\n",
            .first = ":1:5",
            .second = ":2:1",
            .context = "     2\t\n",
        },
    };
    for (cases) |c| {
        const text = try ambiguity(arena, c.disk, c.old, "file.txt", false);
        try testing.expect(
            std.mem.find(
                u8,
                text,
                try std.mem.concat(arena, u8, &.{ "file.txt", c.first }),
            ) != null,
        );
        try testing.expect(
            std.mem.find(
                u8,
                text,
                try std.mem.concat(arena, u8, &.{ "file.txt", c.second }),
            ) != null,
        );
        try testing.expect(std.mem.find(u8, text, c.context) != null);
    }
    // No count of all matches, also with many overlapping ones.
    const many = try ambiguity(arena, try repeat(arena, "a", 10000), "aa", "file.txt", false);
    try testing.expectEqual(AMBIGUITY_CANDIDATES, std.mem.count(u8, many, "file.txt:"));
    try testing.expect(std.mem.find(u8, many, "file.txt:1:4") == null);
    try testing.expect(std.mem.endsWith(u8, many, "No exhaustive count was computed.\n"));
    // Long lines are clipped around each match, at character starts.
    const huge = try repeat(arena, "é猫", 10000);
    const clipped = try ambiguity(
        arena,
        try std.mem.concat(arena, u8, &.{ huge, "Target", huge, "\n", huge, "Target", huge }),
        "Target",
        "file.txt",
        false,
    );
    try testing.expect(std.unicode.utf8ValidateSlice(clipped));
    try testing.expect(clipped.len <= AMBIGUITY_BYTES);
    try testing.expect(std.mem.find(u8, clipped, "line clipped] ") != null);
    try testing.expect(std.mem.find(u8, clipped, "Target") != null);
    try testing.expect(std.mem.count(u8, clipped, "\t") <= AMBIGUITY_LINES);
    // A long path cannot pass the byte limit either.
    const long_path = try ambiguity(arena, "aa", "a", try repeat(arena, "猫", 2000), false);
    try testing.expect(long_path.len <= AMBIGUITY_BYTES);
    try testing.expect(std.mem.find(u8, long_path, "Partial output") != null);
    // Matches in the staged text are no disk places.
    try testing.expect(std.mem.startsWith(
        u8,
        try ambiguity(arena, "a a", "a", "file.txt", true),
        "\nCandidate locations (1-based byte columns) and exact line context: staged text after " ++
            "earlier edits, NOT current disk bytes. Read disk and rebuild the full batch for " ++
            "a new call.\n",
    ));
}

// no reference test: edit hint line cap and HINT_LINES_MAX in src/harness/*test.odin
test "harness edit match: a file over HINT_LINES_MAX lines gets no hint" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const file = try arena.alloc(u8, HINT_LINES_MAX);
    @memset(file, '\n');
    try testing.expectEqualStrings("edit 1: old not found in f.txt (it must match exactly, " ++
        "whitespace included). Original disk context (earlier edits in this batch were not " ++
        "applied): ", try missing(arena, file, "x", "y", 1, "f.txt", "f.txt", .{
        .offer_retry = true,
        .exact_span = null,
    }));
}

test "harness edit match: a staged span merges the earlier spans its old touches" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var spans: std.ArrayList(Span) = .empty;
    // "a\nb\n": a -> A, then "A\nb" -> Z covers the first span.
    try staged_keep(arena, &spans, 0, 1, 1);
    try staged_keep(arena, &spans, 0, 3, 1);
    try testing.expectEqualSlices(Span, &.{.{ .start = 0, .end = 3, .size = 1 }}, spans.items);
    // A match after a span that grew moves by its growth.
    spans.clearRetainingCapacity();
    try staged_keep(arena, &spans, 0, 2, 10);
    try testing.expectEqual(10, staged_at("a\nx = 1\nb\n", "x = 1\n", 0, spans.items));
    // A match that overlaps a span is none.
    try testing.expectEqual(null, staged_at("a\nx = 1\nb\n", "a\nx", 0, spans.items));
}

test "harness edit match: fuzzy line-overlap snippet handles changed prefixes and bounds lines" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var file_buf: std.ArrayList(u8) = .empty;
    for (1..41) |i| {
        if (i == 22) {
            try file_buf.appendSlice(arena, "    const result = compute_metric(alpha, beta);\n");
        } else {
            try file_buf.print(arena, "    // filler line {d}\n", .{i});
        }
    }
    const msg = try missing(
        arena,
        file_buf.items,
        "    return compute_metric(alpha, beta);",
        "    return compute_metric(alpha, gamma);",
        1,
        "src/m.zig",
        "src/m.zig",
        .{ .offer_retry = true, .exact_span = null },
    );
    // Fuzzy match finds line 22 even when the line prefix changed ("return" vs "const").
    try testing.expect(std.mem.find(u8, msg, "closest match near src/m.zig:") != null);
    try testing.expect(
        std.mem.find(u8, msg, "22\t    const result = compute_metric(alpha, beta);") != null,
    );
    // Bounded to at most FUZZY_SNIPPET_LINES lines.
    const idx = std.mem.find(u8, msg, "closest match near").?;
    const snippet_lines = std.mem.countScalar(u8, msg[idx..], '\n');
    try testing.expect(snippet_lines >= 8 and snippet_lines <= FUZZY_SNIPPET_LINES);
    // Fuzzy match never offers an automatic filled retry.
    try testing.expect(std.mem.find(u8, msg, "If the file lines at") == null);

    // Multi-line overlap beats an unrelated 4-byte prefix match earlier in the file.
    const multi_file =
        "const unrelated = 0;\n" ++
        "a();\n" ++
        "b();\n" ++
        "var target_x = 1;\n" ++
        "unique_alpha();\n" ++
        "unique_beta();\n";
    const multi_msg = try missing(
        arena,
        multi_file,
        "const target_x = 1;\nunique_alpha();\nunique_beta();",
        "var target_x = 2;\nunique_alpha();\nunique_beta();",
        1,
        "src/t.zig",
        "src/t.zig",
        .{ .offer_retry = false, .exact_span = null },
    );
    try testing.expect(std.mem.find(u8, multi_msg, "src/t.zig:4;") != null);
    try testing.expect(std.mem.find(u8, multi_msg, "4\tvar target_x = 1;") != null);

    // Completely unrelated text produces no misleading snippet.
    const none_msg = try missing(
        arena,
        multi_file,
        "completely_different_xyz_999()",
        "replacement()",
        1,
        "src/t.zig",
        "src/t.zig",
        .{ .offer_retry = false, .exact_span = null },
    );
    try testing.expect(std.mem.find(u8, none_msg, "closest match near") == null);
    try testing.expect(std.mem.find(u8, none_msg, "nearest to old") == null);
}
