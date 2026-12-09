//! A lesson: a note for another model, each one short: the symptom (the text it will see), the
//! cause, the fix or rule, and where (cited paths and symbols). The Markdown files under
//! docs/lessons are the shared copy (committed, pulled); project.db's `lesson` table is what
//! agents query. This file holds the record and its texts: the parse of a Markdown file, the
//! compact file a write renders, the caps, and the blocks a query shows.

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

/// A compact record in all: title, symptom, cause, fix, cites and body.
pub const CAP = 1200;
/// Symptom and cause: one or two lines each, at most this.
pub const LINE_CAP = 300;
pub const LINES_MAX = 2;
pub const TITLE_CAP = 160;
pub const FIX_CAP = 600;
pub const BODY_CAP = 400;
pub const PATHS_MAX = 40;
pub const SYMBOLS_MAX = 30;
/// lessons{id=N, full=true}: the Markdown file, cut here.
pub const FULL_MAX = 32 << 10;
pub const DEFAULT_DIR = "docs/lessons";
const FIX_LINES = 6;
const NOTES_LINES = 4;
/// A file without clear sections: its first lines.
const LOOSE_LINES = 8;
/// The bytes those lines keep at least.
const LOOSE_MIN = 200;
/// A bold label's bytes ("**Cause:**").
const LABEL_MAX = 60;
/// A plain label's bytes ("Fix:").
const PLAIN_LABEL_MAX = 24;
/// A clip ends at a sentence end past this many bytes.
const SENTENCE_MIN = 20;
/// A cited symbol's bytes at least.
pub const SYMBOL_MIN = 3;
/// Fix lines a block shows.
const FIX_SHOWN = 4;
/// Lines a block shows of a lesson without sections.
const TEXT_SHOWN = 3;
/// Paths a cites line names.
const CITES_SHOWN = 3;
const SLUG_MAX = 60;
/// A title made from the symptom.
pub const TITLE_FROM_SYMPTOM = 80;
const MS_PER_DAY = 86_400_000;

const SPACE = " \t\r\n\x0b\x0c";

pub const Lesson = struct {
    id: i64 = 0,
    topic: []const u8 = "",
    slug: []const u8 = "",
    title: []const u8 = "",
    symptom: []const u8 = "",
    cause: []const u8 = "",
    fix: []const u8 = "",
    body: []const u8 = "",
    paths: []const []const u8 = &.{},
    /// "path#Name": a definition the finder found; "path#?Name": a candidate not checked yet.
    symbols: []const []const u8 = &.{},
    /// Milliseconds since the epoch.
    created: i64 = 0,
    updated: i64 = 0,
    verified: []const u8 = "",
    md_path: []const u8 = "",
    md_hash: []const u8 = "",
    /// The Markdown file's bytes.
    md_size: u32 = 0,
    /// When lesson{} last wrote the row (ms); 0: imported only.
    written: i64 = 0,
    /// No clear sections or over the caps: the compact form is the file's first lines.
    needs_trim: bool = false,
    missing_paths: []const []const u8 = &.{},
    missing_symbols: []const []const u8 = &.{},
};

/// A lesson is stale when a cited path or symbol is gone.
pub fn stale(l: Lesson) bool {
    return l.missing_paths.len > 0 or l.missing_symbols.len > 0;
}

/// The compact form's bytes (what a query serves).
pub fn compact_size(l: Lesson) usize {
    var n = l.title.len + l.symptom.len + l.cause.len + l.fix.len + l.body.len;
    for (l.paths) |p| n += p.len + 2;
    return n;
}

/// The content hash of a file: 16 hex digits of FNV-1a 64.
pub fn hash_text(arena: Allocator, data: []const u8) Allocator.Error![]const u8 {
    return arena.print("{x:0>16}", .{std.hash.Fnv1a_64.hash(data)});
}

/// "2026-11-09" of milliseconds since the epoch; "" for 0 or less.
pub fn day(arena: Allocator, ms: i64) Allocator.Error![]const u8 {
    if (ms <= 0) return "";
    const seconds: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@divFloor(ms, 1000)) };
    const year_day = seconds.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    return arena.print(
        "{d:0>4}-{d:0>2}-{d:0>2}",
        .{ year_day.year, month_day.month.numeric(), month_day.day_index + 1 },
    );
}

/// The milliseconds of "2026-11-09" (UTC midnight); 0 when the text is not a date.
pub fn parse_day(text: []const u8) i64 {
    const t = std.mem.trim(u8, text, SPACE);
    if (t.len < 10 or t[4] != '-' or t[7] != '-') return 0;
    const year = digits(t[0..4]) orelse return 0;
    const month = digits(t[5..7]) orelse return 0;
    const d = digits(t[8..10]) orelse return 0;
    if (year < 1970 or month < 1 or month > 12 or d < 1) return 0;
    if (d > days_in_month(year, month)) return 0;
    // Days from the civil date (proleptic Gregorian calendar, March-based years), the algorithm
    // of Howard Hinnant's "chrono-Compatible Low-Level Date Algorithms".
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const year_of_era = y - era * 400;
    const shifted_month = if (month > 2) month - 3 else month + 9;
    const day_of_year = @divFloor(153 * shifted_month + 2, 5) + d - 1;
    const day_of_era = year_of_era * 365 + @divFloor(
        year_of_era,
        4,
    ) - @divFloor(year_of_era, 100) + day_of_year;
    return (era * 146_097 + day_of_era - 719_468) * MS_PER_DAY;
}

fn digits(text: []const u8) ?i64 {
    var n: i64 = 0;
    for (text) |c| {
        if (c < '0' or c > '9') return null;
        n = n * 10 + (c - '0');
    }
    return n;
}

fn days_in_month(year: i64, month: i64) i64 {
    const leap = @mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0);
    return switch (month) {
        2 => if (leap) 29 else 28,
        4, 6, 9, 11 => 30,
        else => 31,
    };
}

/// The fields a heading or a bold label names.
pub const Field = enum(u8) { none, symptom, cause, fix, where, notes };

const FieldOf = struct { field: Field, both: bool = false };

fn has(text: []const u8, word: []const u8) bool {
    return std.ascii.findIgnoreCase(text, word) != null;
}

fn field_of(label: []const u8) FieldOf {
    const symptom = has(label, "symptom") or has(label, "problem");
    const cause = has(label, "cause");
    var fix = has(label, "repair") or has(
        label,
        "fix",
    ) or std.ascii.startsWithIgnoreCase(label, "rule") or has(label, "solution");
    // "Failed fixes", "Rejected solutions": what did not work is no fix.
    if (has(label, "failed") or has(label, "rejected")) fix = false;
    if (symptom) return .{ .field = .symptom, .both = cause };
    if (cause) return .{ .field = .cause };
    if (fix) return .{ .field = .fix };
    if (std.ascii.eqlIgnoreCase(label, "where") or std.ascii.eqlIgnoreCase(label, "cites"))
        return .{ .field = .where };
    if (std.ascii.eqlIgnoreCase(label, "notes")) return .{ .field = .notes };
    return .{ .field = .none };
}

/// The fence byte a line opens or closes a code fence with ("```" or "~~~"), or null.
fn fence_mark(trimmed: []const u8) ?u8 {
    if (std.mem.startsWith(u8, trimmed, "```")) return '`';
    if (std.mem.startsWith(u8, trimmed, "~~~")) return '~';
    return null;
}

/// One paragraph or list item per line: wrapped lines joined; quotes, fences and tables left out.
fn flow(arena: Allocator, lines: []const []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var current: std.ArrayList(u8) = .empty;
    var fence: ?u8 = null;
    for (lines) |raw| {
        const t = std.mem.trim(u8, raw, SPACE);
        if (fence_mark(t)) |mark| {
            if (fence == null) {
                fence = mark;
            } else if (fence.? == mark) {
                fence = null;
            }
            try push(arena, &out, &current);
            continue;
        }
        if (fence != null or std.mem.startsWith(u8, t, ">") or std.mem.startsWith(u8, t, "|"))
            continue;
        if (t.len == 0) {
            try push(arena, &out, &current);
            continue;
        }
        const numbered = t.len > 2 and std.ascii.isDigit(t[0]) and (t[1] == '.' or t[1] == ')');
        if (std.mem.startsWith(u8, t, "- ") or std.mem.startsWith(u8, t, "* ") or numbered)
            try push(arena, &out, &current);
        if (current.items.len > 0) try current.append(arena, ' ');
        try current.appendSlice(arena, t);
    }
    try push(arena, &out, &current);
    return out.items;
}

fn push(
    arena: Allocator,
    out: *std.ArrayList([]const u8),
    current: *std.ArrayList(u8),
) Allocator.Error!void {
    if (current.items.len == 0) return;
    try out.append(arena, try arena.dupe(u8, current.items));
    current.clearRetainingCapacity();
}

const Sentence = struct { first: []const u8, rest: []const u8 };

/// A paragraph's first sentence and the rest ("" when it has one).
fn split_sentence(p: []const u8) Sentence {
    var i: usize = 0;
    while (i + 2 < p.len) : (i += 1) {
        if ((p[i] == '.' or p[i] == ':') and p[i + 1] == ' ' and std.ascii.isUpper(p[i + 2])) {
            return .{ .first = p[0 .. i + 1], .rest = std.mem.trim(u8, p[i + 2 ..], SPACE) };
        }
    }
    return .{ .first = p, .rest = "" };
}

const Label = struct { label: []const u8, rest: []const u8 };

/// A bold or plain label at a paragraph's start ("**Cause:** text", "**Cause**: text",
/// "Fix: text"): the label and the rest.
fn label_of(p: []const u8) ?Label {
    if (std.mem.startsWith(u8, p, "**")) {
        const end = std.mem.find(u8, p[2..], "**") orelse return null;
        if (end > LABEL_MAX) return null;
        const inner = std.mem.trim(u8, p[2 .. 2 + end], SPACE);
        const after = std.mem.trim(u8, p[4 + end ..], SPACE);
        return .{
            .label = std.mem.trim(u8, std.mem.cutSuffix(u8, inner, ":") orelse inner, SPACE),
            .rest = std.mem.trim(u8, std.mem.cutPrefix(u8, after, ":") orelse after, SPACE),
        };
    }
    // A plain label starts the paragraph itself, not a list item.
    const colon = std.mem.findScalar(u8, p, ':') orelse return null;
    if (colon == 0 or colon > PLAIN_LABEL_MAX) return null;
    if (p[0] == '-' or p[0] == '*' or p[0] == ' ') return null;
    for (p[0..colon]) |c| {
        if (!std.ascii.isAlphabetic(c) and c != ' ') return null;
    }
    return .{ .label = p[0..colon], .rest = std.mem.trim(u8, p[colon + 1 ..], SPACE) };
}

/// A list item of the dates and the verified commit ("- Created: 2026-11-09", as `render`
/// writes them), which `label_of` leaves to the list.
fn meta_label(p: []const u8) ?Label {
    const item = std.mem.cutPrefix(u8, p, "- ") orelse return null;
    const label = label_of(item) orelse return null;
    for ([_][]const u8{ "created", "updated", "verified" }) |name| {
        if (std.ascii.eqlIgnoreCase(label.label, name)) return label;
    }
    return null;
}

pub const Clip = struct { text: []const u8, cut: bool };

/// The first sentences of `s` up to `n` bytes, one line; `cut`: `s` was longer.
pub fn clip(arena: Allocator, s: []const u8, n: usize) Allocator.Error!Clip {
    assert(n > 3);
    const t = std.mem.trim(u8, s, SPACE);
    if (t.len <= n) return .{ .text = t, .cut = false };
    var end: usize = 0;
    var i: usize = 0;
    while (i + 1 < t.len and i < n) : (i += 1) {
        const stop = t[i] == '.' or t[i] == ':' or t[i] == ';';
        if (stop and t[i + 1] == ' ' and i >= SENTENCE_MIN) end = i + 1;
    }
    if (end > 0) return .{ .text = std.mem.trim(u8, t[0..end], SPACE), .cut = true };
    // No sentence end: the last word that fits, and an ellipsis.
    end = n - 3;
    while (end > 0 and t[end] != ' ') end -= 1;
    if (end == 0) end = n - 3;
    while (end > 0 and (t[end] & 0xc0) == 0x80) end -= 1;
    return .{ .text = try arena.print(
        "{s}…",
        .{std.mem.trim(u8, t[0..end], SPACE)},
    ), .cut = true };
}

/// At most `k` lines of at most `n` bytes in all.
fn clip_lines(
    arena: Allocator,
    lines: []const []const u8,
    k: usize,
    n: usize,
) Allocator.Error!Clip {
    var out: std.ArrayList(u8) = .empty;
    var cut = false;
    for (lines, 0..) |line, i| {
        if (i >= k) {
            cut = true;
            break;
        }
        const left = n -| out.items.len -| 1;
        if (left < SENTENCE_MIN) {
            cut = true;
            break;
        }
        const clipped = try clip(arena, line, left);
        if (out.items.len > 0) try out.append(arena, '\n');
        try out.appendSlice(arena, clipped.text);
        if (clipped.cut) {
            cut = true;
            break;
        }
    }
    return .{ .text = out.items, .cut = cut };
}

const Heading = struct { name: []const u8, line: u32, level: u8 };

/// The ATX heading of a line ("## Fix"): its text and level, or null.
fn heading_of(line: []const u8) ?Heading {
    var indent: usize = 0;
    while (indent < line.len and indent < 3 and line[indent] == ' ') indent += 1;
    const rest = line[indent..];
    var level: usize = 0;
    while (level < rest.len and rest[level] == '#') level += 1;
    if (level == 0 or level > 6) return null;
    if (level < rest.len and rest[level] != ' ' and rest[level] != '\t') return null;
    var name = std.mem.trim(u8, rest[level..], SPACE);
    // A closing sequence of '#' after a space is no part of the text.
    const closed = std.mem.trimEnd(u8, name, "#");
    if (closed.len < name.len and (closed.len == 0 or closed[closed.len - 1] == ' '))
        name = std.mem.trim(u8, closed, SPACE);
    return .{ .name = name, .line = 0, .level = @intCast(level) };
}

/// The lines of `md`, line ends cut.
fn split_lines(arena: Allocator, md: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, md, '\n');
    while (it.next()) |line| try out.append(arena, std.mem.trimEnd(u8, line, "\r"));
    return out.items;
}

/// The headings of `lines` outside code fences, in order; line numbers from 1.
fn headings(arena: Allocator, lines: []const []const u8) Allocator.Error![]const Heading {
    var out: std.ArrayList(Heading) = .empty;
    var fence: ?u8 = null;
    for (lines, 1..) |line, n| {
        if (fence_mark(std.mem.trim(u8, line, SPACE))) |mark| {
            if (fence == null) {
                fence = mark;
            } else if (fence.? == mark) {
                fence = null;
            }
            continue;
        }
        if (fence != null) continue;
        var found = heading_of(line) orelse continue;
        if (found.name.len == 0) continue;
        found.line = @intCast(n);
        try out.append(arena, found);
    }
    return out.items;
}

/// The folder of a path ("." for none).
fn parent_dir(path: []const u8) []const u8 {
    const at = std.mem.findLastAny(u8, path, "/\\") orelse return ".";
    return if (at > 0) path[0..at] else ".";
}

/// The last part of a path.
pub fn base_name(path: []const u8) []const u8 {
    const at = std.mem.findLastAny(u8, path, "/\\") orelse return path;
    return path[at + 1 ..];
}

/// A file name without its extension.
pub fn stem(path: []const u8) []const u8 {
    const base = base_name(path);
    const dot = std.mem.findScalarLast(u8, base, '.') orelse return base;
    return if (dot > 0) base[0..dot] else base;
}

/// The compact form of a Markdown lesson: the title (its first heading); symptom, cause and fix
/// by the record format's sections or bold labels; the Created, Updated and Verified lines a
/// lesson{} file has. `needs_trim` when cause or fix is missing or a field is over its cap; then
/// the body holds the file's first lines up to CAP. In the arena (the texts may be slices of `md`).
pub fn parse(arena: Allocator, md: []const u8, rel: []const u8) Allocator.Error!Lesson {
    var l: Lesson = .{
        .md_path = rel,
        .md_hash = try hash_text(arena, md),
        .md_size = @intCast(@min(md.len, std.math.maxInt(u32))),
        .topic = base_name(parent_dir(rel)),
        .slug = stem(rel),
    };
    const lines = try split_lines(arena, md);
    const heads = try headings(arena, lines);
    var title_line: u32 = 0;
    for (heads) |h| {
        if (h.level == 1) {
            l.title = h.name;
            title_line = h.line;
            break;
        }
    }
    if (l.title.len == 0 and heads.len > 0) {
        l.title = heads[0].name;
        title_line = heads[0].line;
    }
    if (l.title.len == 0) l.title = l.slug;

    var texts: std.EnumArray(Field, std.ArrayList([]const u8)) = .initFill(.empty);
    // The intro (before the first section) and every section: labels inside them count too.
    var first: usize = lines.len;
    for (heads) |h| {
        if (h.line > title_line) {
            first = h.line - 1;
            break;
        }
    }
    const intro = try flow(arena, lines[title_line..@max(first, title_line)]);
    for (intro) |p| {
        const label = label_of(p) orelse meta_label(p) orelse continue;
        if (std.ascii.eqlIgnoreCase(label.label, "created")) {
            l.created = parse_day(label.rest);
            continue;
        }
        if (std.ascii.eqlIgnoreCase(label.label, "updated")) {
            l.updated = parse_day(label.rest);
            continue;
        }
        if (std.ascii.eqlIgnoreCase(label.label, "verified")) {
            if (!std.mem.startsWith(u8, label.rest, "not"))
                l.verified = std.mem.trim(u8, label.rest, SPACE);
            continue;
        }
        switch (field_of(label.label).field) {
            .symptom, .cause, .fix => |f| if (label.rest.len > 0)
                try texts.getPtr(f).append(arena, label.rest),
            .none, .where, .notes => {},
        }
    }
    for (heads, 0..) |h, index| {
        if (h.line <= title_line) continue;
        const end: usize = if (index + 1 < heads.len) heads[index + 1].line - 1 else lines.len;
        const body = try flow(arena, lines[h.line..@max(end, h.line)]);
        const named = field_of(h.name);
        if (named.field != .none and texts.get(named.field).items.len == 0) {
            if (named.both and texts.get(.cause).items.len == 0 and body.len > 0) {
                // "Symptoms and cause": the first sentence, then the cause.
                var lead = body[0];
                var rest: []const u8 = "";
                if (body.len == 1) {
                    const split = split_sentence(body[0]);
                    lead = split.first;
                    rest = split.rest;
                }
                try texts.getPtr(.symptom).append(arena, lead);
                if (rest.len > 0) try texts.getPtr(.cause).append(arena, rest);
                for (body[1..]) |p| try texts.getPtr(.cause).append(arena, p);
                continue;
            }
            for (body) |p| try texts.getPtr(named.field).append(arena, p);
            continue;
        }
        for (body) |p| {
            const label = label_of(p) orelse continue;
            if (label.rest.len == 0) continue;
            switch (field_of(label.label).field) {
                .symptom, .cause, .fix => |f| if (texts.get(f).items.len == 0)
                    try texts.getPtr(f).append(arena, label.rest),
                .none, .where, .notes => {},
            }
        }
    }
    // No symptom section: the intro's first plain paragraph.
    if (texts.get(.symptom).items.len == 0) {
        for (intro) |p| {
            if (label_of(p) != null or meta_label(p) != null) continue;
            try texts.getPtr(.symptom).append(arena, p);
            break;
        }
    }
    for (texts.getPtr(.fix).items) |*p| p.* = std.mem.trimStart(u8, p.*, "-* ");

    var trim = texts.get(.cause).items.len == 0 or texts.get(.fix).items.len == 0;
    const title = try clip(arena, l.title, TITLE_CAP);
    l.title = title.text;
    trim = trim or title.cut;
    const symptom = try clip_lines(arena, texts.get(.symptom).items, LINES_MAX, LINE_CAP);
    l.symptom = symptom.text;
    const cause = try clip_lines(arena, texts.get(.cause).items, LINES_MAX, LINE_CAP);
    l.cause = cause.text;
    const fix = try clip_lines(arena, texts.get(.fix).items, FIX_LINES, FIX_CAP);
    l.fix = fix.text;
    trim = trim or symptom.cut or cause.cut or fix.cut;
    if (texts.get(.notes).items.len > 0) {
        const notes = try clip_lines(arena, texts.get(.notes).items, NOTES_LINES, BODY_CAP);
        l.body = notes.text;
        trim = trim or notes.cut;
    }
    if (texts.get(.cause).items.len == 0 and texts.get(.fix).items.len == 0) {
        // No clear sections: the file's first lines up to the cap.
        const all = try flow(arena, lines[title_line..]);
        const used = l.title.len + l.symptom.len + 40;
        const left = if (CAP > used) CAP - used else 0;
        const from = if (texts.get(.symptom).items.len > 0) @min(1, all.len) else 0;
        l.body = (try clip_lines(arena, all[from..], LOOSE_LINES, @max(left, LOOSE_MIN))).text;
    }
    l.needs_trim = trim;
    return l;
}

/// The compact Markdown file of a lesson (lesson{} writes it; `parse` reads it back).
pub fn render(arena: Allocator, l: Lesson) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "# {s}\n\n- Created: {s}\n- Updated: {s}\n- Verified: {s}\n", .{
        l.title,
        try day(arena, l.created),
        try day(arena, l.updated),
        if (l.verified.len > 0) l.verified else "not yet",
    });
    try section(arena, &out, "Symptom", l.symptom);
    try section(arena, &out, "Cause", l.cause);
    var fix = l.fix;
    if (std.mem.findScalar(u8, fix, '\n') != null) {
        var lines: std.ArrayList(u8) = .empty;
        var it = std.mem.splitScalar(u8, fix, '\n');
        while (it.next()) |line| {
            const t = std.mem.trim(u8, line, SPACE);
            if (t.len == 0) continue;
            try lines.print(arena, "{s}{s}\n", .{ if (std.mem.startsWith(u8, t, "- "))
                ""
            else
                "- ", t });
        }
        fix = lines.items;
    }
    try section(arena, &out, "Fix", fix);
    if (l.paths.len > 0) {
        var where: std.ArrayList(u8) = .empty;
        for (l.paths) |p| {
            try where.print(arena, "- `{s}`", .{p});
            var n: u32 = 0;
            for (l.symbols) |s| {
                const split = symbol_split(s);
                if (!std.mem.eql(u8, split.path, p)) continue;
                try where.print(arena, "{s}`{s}`", .{ if (n == 0) ": " else ", ", split.name });
                n += 1;
            }
            try where.append(arena, '\n');
        }
        try section(arena, &out, "Where", where.items);
    }
    try section(arena, &out, "Notes", l.body);
    return out.items;
}

fn section(
    arena: Allocator,
    out: *std.ArrayList(u8),
    name: []const u8,
    text: []const u8,
) Allocator.Error!void {
    const t = std.mem.trim(u8, text, SPACE);
    if (t.len == 0) return;
    try out.print(arena, "\n## {s}\n\n{s}\n", .{ name, t });
}

pub const Symbol = struct { path: []const u8, name: []const u8 };

/// The parts of "path#Name" or "path#?Name".
pub fn symbol_split(s: []const u8) Symbol {
    const at = std.mem.findScalarLast(
        u8,
        s,
        '#',
    ) orelse return .{ .path = "", .name = std.mem.cutPrefix(u8, s, "?") orelse s };
    const name = s[at + 1 ..];
    return .{ .path = s[0..at], .name = std.mem.cutPrefix(u8, name, "?") orelse name };
}

/// A symbol the finder found, not a candidate of an import.
pub fn symbol_checked(s: []const u8) bool {
    const at = std.mem.findScalarLast(u8, s, '#') orelse return false;
    return !std.mem.startsWith(u8, s[at + 1 ..], "?");
}

fn path_byte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.' or c == '/';
}

/// The repository paths a text names: tokens of path bytes whose first part is a top-level
/// folder of the tree (`server/src/a.zig`, `tools/x.lua:12` as `tools/x.lua`), the lessons
/// folder left out. At most PATHS_MAX.
pub fn cited_paths(
    arena: Allocator,
    text: []const u8,
    tops: []const []const u8,
    lessons_dir: []const u8,
) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < text.len and out.items.len < PATHS_MAX) {
        if (!path_byte(text[i])) {
            i += 1;
            continue;
        }
        var j = i;
        while (j < text.len and path_byte(text[j])) j += 1;
        const token = std.mem.trimEnd(u8, text[i..j], "./-");
        const before: u8 = if (i > 0) text[i - 1] else ' ';
        i = j;
        if (before == ':' or before == '/') continue;
        const slash = std.mem.findScalar(u8, token, '/') orelse continue;
        if (std.mem.find(u8, token, "//") != null) continue;
        if (!contains(tops, token[0..slash])) continue;
        if (lessons_dir.len > 0 and std.mem.startsWith(u8, token, lessons_dir)) continue;
        if (!contains(out.items, token)) try out.append(arena, token);
    }
    return out.items;
}

pub fn contains(list: []const []const u8, item: []const u8) bool {
    for (list) |x| {
        if (std.mem.eql(u8, x, item)) return true;
    }
    return false;
}

/// The names in backticks of a text (and their dotted parts), SYMBOL_MIN bytes or more.
pub fn backtick_words(
    arena: Allocator,
    text: []const u8,
) Allocator.Error!std.StringHashMapUnmanaged(void) {
    var words: std.StringHashMapUnmanaged(void) = .empty;
    var rest = text;
    while (std.mem.findScalar(u8, rest, '`')) |a| {
        const b = std.mem.findScalar(u8, rest[a + 1 ..], '`') orelse break;
        const span = rest[a + 1 .. a + 1 + b];
        rest = rest[a + 2 + b ..];
        var i: usize = 0;
        while (i < span.len) {
            if (!std.ascii.isAlphabetic(span[i]) and span[i] != '_') {
                i += 1;
                continue;
            }
            var j = i;
            while (j < span.len and (std.ascii.isAlphanumeric(span[j]) or span[j] == '_')) j += 1;
            if (j - i >= SYMBOL_MIN) try words.put(arena, span[i..j], {});
            i = j;
        }
    }
    return words;
}

/// The caps of a compact lesson: null when `l` fits, else the text naming the field to cut and
/// its size.
pub fn check_caps(arena: Allocator, l: Lesson) Allocator.Error!?[]const u8 {
    const cut = "a lesson is a note for another model: symptom and cause one or two lines each, " ++
        "at most {d} bytes in all";
    const Cap = struct { name: []const u8, text: []const u8, bytes: usize, lines: usize };
    const caps = [_]Cap{
        .{ .name = "title", .text = l.title, .bytes = TITLE_CAP, .lines = 1 },
        .{ .name = "symptom", .text = l.symptom, .bytes = LINE_CAP, .lines = LINES_MAX },
        .{ .name = "cause", .text = l.cause, .bytes = LINE_CAP, .lines = LINES_MAX },
        .{ .name = "fix", .text = l.fix, .bytes = FIX_CAP, .lines = 8 },
        .{ .name = "body", .text = l.body, .bytes = BODY_CAP, .lines = 6 },
    };
    for (caps) |c| {
        if (c.text.len > c.bytes) return try arena.print(
            "lesson: {s} is {d} bytes, at most {d}: cut {s} (" ++ cut ++ ")",
            .{ c.name, c.text.len, c.bytes, c.name, CAP },
        );
        const n = line_count(c.text);
        if (n > c.lines) return try arena.print(
            "lesson: {s} has {d} lines, at most {d}: cut {s} (" ++ cut ++ ")",
            .{ c.name, n, c.lines, c.name, CAP },
        );
    }
    const n = compact_size(l);
    if (n > CAP) {
        var big: []const u8 = "fix";
        var size = l.fix.len;
        for ([_]Cap{
            .{ .name = "symptom", .text = l.symptom, .bytes = 0, .lines = 0 },
            .{ .name = "cause", .text = l.cause, .bytes = 0, .lines = 0 },
            .{ .name = "body", .text = l.body, .bytes = 0, .lines = 0 },
        }) |c| {
            if (c.text.len > size) {
                big = c.name;
                size = c.text.len;
            }
        }
        return try arena.print(
            "lesson: {d} bytes in all, at most {d}: cut {s} ({d} bytes) (" ++ cut ++ ")",
            .{ n, CAP, big, size, CAP },
        );
    }
    return null;
}

/// The lines of a text that are not blank.
fn line_count(text: []const u8) usize {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, std.mem.trim(u8, text, SPACE), '\n');
    while (it.next()) |line| {
        if (std.mem.trim(u8, line, SPACE).len > 0) n += 1;
    }
    return n;
}

/// A file name of a title: lowercase words joined by '-', at most SLUG_MAX bytes.
pub fn slug_of(arena: Allocator, title: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var dash = false;
    for (title) |raw| {
        const c = std.ascii.toLower(raw);
        if (std.ascii.isLower(c) or std.ascii.isDigit(c)) {
            if (dash and out.items.len > 0) try out.append(arena, '-');
            try out.append(arena, c);
            dash = false;
        } else {
            dash = true;
        }
        if (out.items.len >= SLUG_MAX) break;
    }
    return if (out.items.len > 0) out.items else "lesson";
}

/// `md` with its "- Verified: X" line set (after the title when it has none).
pub fn stamp_verified(
    arena: Allocator,
    md: []const u8,
    commit: []const u8,
) Allocator.Error![]const u8 {
    const lines = try split_lines(arena, md);
    for (lines, 0..) |line, i| {
        const t = std.mem.trimStart(u8, line, "-* ");
        if (std.mem.startsWith(u8, t, "Verified:") or std.mem.startsWith(u8, t, "**Verified:**")) {
            const changed = try arena.dupe([]const u8, lines);
            changed[i] = try arena.print("- Verified: {s}", .{commit});
            return std.mem.join(arena, "\n", changed);
        }
    }
    for (lines, 0..) |line, i| {
        if (!std.mem.startsWith(u8, line, "# ")) continue;
        const head = try std.mem.join(arena, "\n", lines[0 .. i + 1]);
        const tail = try std.mem.join(arena, "\n", lines[i + 1 ..]);
        return arena.print("{s}\n\n- Verified: {s}\n{s}", .{ head, commit, tail });
    }
    return arena.print("- Verified: {s}\n\n{s}", .{ commit, md });
}

/// "cites 3 files: a, b, c", "cites 3 files, 1 missing: x", "symbol X no longer exists (path)".
pub fn cites_line(arena: Allocator, l: Lesson) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (l.missing_symbols.len > 0) {
        var names: std.ArrayList([]const u8) = .empty;
        for (l.missing_symbols) |s| {
            const split = symbol_split(s);
            try names.append(arena, try arena.print("{s} ({s})", .{ split.name, split.path }));
        }
        if (names.items.len == 1) {
            try out.print(arena, "symbol {s} no longer exists", .{names.items[0]});
        } else {
            try out.print(
                arena,
                "symbols {s} no longer exist",
                .{try std.mem.join(arena, ", ", names.items)},
            );
        }
        try out.appendSlice(arena, "; ");
    }
    const n = l.paths.len;
    const files = if (n == 1) "file" else "files";
    if (n == 0) {
        try out.appendSlice(arena, "cites no files");
    } else if (l.missing_paths.len > 0) {
        try out.print(
            arena,
            "cites {d} {s}, {d} missing: {s}",
            .{ n, files, l.missing_paths.len, try short_list(arena, l.missing_paths) },
        );
    } else {
        try out.print(arena, "cites {d} {s}: {s}", .{ n, files, try short_list(arena, l.paths) });
    }
    return out.items;
}

fn short_list(arena: Allocator, list: []const []const u8) Allocator.Error![]const u8 {
    if (list.len <= CITES_SHOWN) return std.mem.join(arena, ", ", list);
    return arena.print(
        "{s}, … ({d} more)",
        .{ try std.mem.join(arena, ", ", list[0..CITES_SHOWN]), list.len - CITES_SHOWN },
    );
}

fn first_line(s: []const u8) []const u8 {
    const t = std.mem.trim(u8, s, SPACE);
    const nl = std.mem.findScalar(u8, t, '\n') orelse return t;
    return t[0..nl];
}

/// One lesson as a short block: title, topic, dates, verified commit, symptom and cause (one
/// line each), the fix lines, the citations. `whole`: every line of the stored record and its
/// notes (lessons{id=N}).
pub fn block(arena: Allocator, l: Lesson, whole: bool) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "lesson {d} [{s}] {s}\n", .{ l.id, l.topic, l.title });
    const verified = if (l.verified.len > 0)
        try arena.print("verified {s}", .{l.verified})
    else
        "not verified";
    try out.print(
        arena,
        "  created {s} · updated {s} · {s}\n",
        .{ try day(arena, l.created), try day(arena, l.updated), verified },
    );
    try field(arena, &out, "symptom", if (whole) l.symptom else first_line(l.symptom), whole, 1);
    try field(arena, &out, "cause", if (whole) l.cause else first_line(l.cause), whole, 1);
    try field(arena, &out, "fix", l.fix, whole, FIX_SHOWN);
    if (whole) {
        try field(arena, &out, "notes", l.body, whole, 0);
    } else if (l.symptom.len == 0 and l.cause.len == 0 and l.fix.len == 0) {
        try field(arena, &out, "text", l.body, false, TEXT_SHOWN);
    }
    try out.print(arena, "  {s}\n", .{try cites_line(arena, l)});
    if (whole and l.symbols.len > 0) {
        var names: std.ArrayList([]const u8) = .empty;
        for (l.symbols) |s| try names.append(arena, symbol_split(s).name);
        try out.print(arena, "  symbols: {s}\n", .{try std.mem.join(arena, ", ", names.items)});
    }
    if (l.needs_trim) {
        try out.print(arena, "  trimmed: lessons{{id={d}, full=true}}\n", .{l.id});
    } else if (!whole) {
        try out.print(arena, "  more: lessons{{id={d}}}\n", .{l.id});
    }
    return out.items;
}

fn field(
    arena: Allocator,
    out: *std.ArrayList(u8),
    name: []const u8,
    text: []const u8,
    whole: bool,
    lines_max: usize,
) Allocator.Error!void {
    const t = std.mem.trim(u8, text, SPACE);
    if (t.len == 0) return;
    const pad_len = name.len + 4;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, t, '\n');
    while (it.next()) |line| {
        const x = std.mem.trim(u8, line, SPACE);
        if (x.len == 0) continue;
        if (!whole and n >= lines_max) {
            try out.appendNTimes(arena, ' ', pad_len);
            try out.appendSlice(arena, "…\n");
            break;
        }
        if (n == 0) {
            try out.print(arena, "  {s}: {s}\n", .{ name, x });
        } else {
            try out.appendNTimes(arena, ' ', pad_len);
            try out.print(arena, "{s}\n", .{x});
        }
        n += 1;
    }
}

/// One lesson for scripts: the item of lessons{items=true}.
pub const Item = struct {
    id: i64,
    topic: []const u8,
    title: []const u8,
    created: []const u8,
    updated: []const u8,
    verified: []const u8,
    symptom: []const u8,
    cause: []const u8,
    fix: []const u8,
    body: []const u8,
    cites: []const []const u8,
    symbols: []const []const u8,
    missing: []const []const u8,
    missing_symbols: []const []const u8,
    stale: bool,
    needs_trim: bool,
    path: []const u8,
    cites_line: []const u8,
};

pub fn item_of(arena: Allocator, l: Lesson) Allocator.Error!Item {
    const names = try arena.alloc([]const u8, l.symbols.len);
    for (names, l.symbols) |*name, s| name.* = symbol_split(s).name;
    return .{
        .id = l.id,
        .topic = l.topic,
        .title = l.title,
        .created = try day(arena, l.created),
        .updated = try day(arena, l.updated),
        .verified = l.verified,
        .symptom = l.symptom,
        .cause = l.cause,
        .fix = l.fix,
        .body = l.body,
        .cites = l.paths,
        .symbols = names,
        .missing = l.missing_paths,
        .missing_symbols = l.missing_symbols,
        .stale = stale(l),
        .needs_trim = l.needs_trim,
        .path = l.md_path,
        .cites_line = try cites_line(arena, l),
    };
}

const testing = std.testing;

const LESSON_MD =
    \\# Fold loses the brief
    \\
    \\> History: 2026-10-01 first seen.
    \\
    \\## Symptoms and cause
    \\
    \\After a fold the subagent forgets its task.
    \\The fold summary drops the brief: `fold_brief` in src/a.zig is not called.
    \\
    \\## Fix
    \\
    \\- Call `fold_brief` before the summary.
    \\
    \\## Failed approaches
    \\
    \\- A longer summary.
    \\
;

test "lesson: a record's title, symptom, cause and fix come from its sections" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const l = try parse(arena_state.allocator(), LESSON_MD, "docs/lessons/codemode/fold.md");
    try testing.expectEqualStrings("codemode", l.topic);
    try testing.expectEqualStrings("fold", l.slug);
    try testing.expectEqualStrings("Fold loses the brief", l.title);
    try testing.expectEqualStrings("After a fold the subagent forgets its task.", l.symptom);
    try testing.expectEqualStrings(
        "The fold summary drops the brief: `fold_brief` in src/a.zig is not called.",
        l.cause,
    );
    try testing.expectEqualStrings("Call `fold_brief` before the summary.", l.fix);
    try testing.expect(!l.needs_trim);
}

test "lesson: a failed approach is no fix" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const l = try parse(arena_state.allocator(), LESSON_MD, "docs/lessons/codemode/fold.md");
    try testing.expect(std.mem.find(u8, l.fix, "longer summary") == null);
}

test "lesson: headings inside a code fence are no sections" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const md = "# Quokka\r\n\r\n~~~md\r\n## Fix\r\nnot the fix\r\n~~~\r\n\r\n## " ++
        "Symptom\r\n\r\nA leak.\r\n\r\n## Cause\r\n\r\nMissing defer.\r\n\r\n## " ++
        "Fix\r\n\r\nFree the pool.\r\n";
    const l = try parse(arena_state.allocator(), md, "docs/lessons/testing/quokka.md");
    try testing.expectEqualStrings("A leak.", l.symptom);
    try testing.expectEqualStrings("Missing defer.", l.cause);
    try testing.expectEqualStrings("Free the pool.", l.fix);
}

test "lesson: a rendered lesson parses back to the same fields" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const written: Lesson = .{
        .title = "Quokka leaks",
        .symptom = "quokka test leaks 2 allocations",
        .cause = "the arena is not freed",
        .fix = "free the arena\ndefer it",
        .paths = &.{"src/b.zig"},
        .symbols = &.{"src/b.zig#other"},
        .created = parse_day("2026-11-09"),
        .updated = parse_day("2026-11-10"),
        .md_path = "docs/lessons/testing/quokka-leaks.md",
    };
    const md = try render(arena, written);
    try testing.expect(std.mem.find(u8, md, "- Verified: not yet\n") != null);
    try testing.expect(std.mem.find(u8, md, "- `src/b.zig`: `other`\n") != null);
    const l = try parse(arena, md, written.md_path);
    try testing.expectEqualStrings(written.title, l.title);
    try testing.expectEqualStrings(written.symptom, l.symptom);
    try testing.expectEqualStrings(written.cause, l.cause);
    try testing.expectEqualStrings(written.fix, l.fix);
    try testing.expectEqual(written.created, l.created);
    try testing.expectEqual(written.updated, l.updated);
    try testing.expectEqualStrings("", l.verified);
    try testing.expect(!l.needs_trim);
}

test "lesson: a file without clear sections keeps its first lines and needs trimming" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const l = try parse(
        arena_state.allocator(),
        "# Loose note\n\nSome words without sections about quokka.\n\nA second paragraph.\n",
        "docs/lessons/misc/loose.md",
    );
    try testing.expectEqualStrings("Some words without sections about quokka.", l.symptom);
    try testing.expectEqualStrings("A second paragraph.", l.body);
    try testing.expect(l.needs_trim);
}

test "lesson: bold and plain labels name fields; dates and the verified commit are read" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const md = "# T\n\n- Created: 2026-11-01\n\n**Symptom:** it hangs.\n\n**Cause**: a " ++
        "lock.\n\nFix: drop the lock.\n\nVerified: abc12345\n\n- Note: a plain list item\n";
    const l = try parse(arena_state.allocator(), md, "docs/lessons/t.md");
    try testing.expectEqualStrings("it hangs.", l.symptom);
    try testing.expectEqualStrings("a lock.", l.cause);
    try testing.expectEqualStrings("drop the lock.", l.fix);
    try testing.expectEqualStrings("abc12345", l.verified);
    try testing.expectEqual(parse_day("2026-11-01"), l.created);
}

test "lesson: a list item is no label unless it holds a date or the verified commit" {
    try testing.expect(meta_label("- Note: a plain list item") == null);
    try testing.expect(label_of("- Fix: a list item") == null);
    try testing.expectEqualStrings("Updated", meta_label("- Updated: 2026-11-02").?.label);
}

test "lesson: a day is read and written as YYYY-MM-DD in UTC" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const ms = parse_day("2026-11-09");
    try testing.expectEqual(1_794_182_400_000, ms);
    try testing.expectEqualStrings("2026-11-09", try day(arena_state.allocator(), ms));
    try testing.expectEqual(0, parse_day("2026-02-30"));
    try testing.expectEqual(0, parse_day("not a day"));
    try testing.expectEqualStrings("", try day(arena_state.allocator(), 0));
}

test "lesson: a long clip ends at a sentence end, else at a word with an ellipsis" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const at_sentence = try clip(
        arena,
        "The first sentence is here. The second one is long enough.",
        40,
    );
    try testing.expectEqualStrings("The first sentence is here.", at_sentence.text);
    try testing.expect(at_sentence.cut);
    const at_word = try clip(arena, "one two three four five six seven", 20);
    try testing.expectEqualStrings("one two three…", at_word.text);
}

test "lesson: the caps name the field to cut" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const long: [400]u8 = @splat('x');
    const over = (try check_caps(
        arena,
        .{ .title = "t", .symptom = &long, .cause = "c", .fix = "f" },
    )).?;
    try testing.expect(
        std.mem.startsWith(u8, over, "lesson: symptom is 400 bytes, at most 300: cut symptom ("),
    );
    const lines = (try check_caps(
        arena,
        .{ .title = "t", .symptom = "a\nb\nc", .cause = "c", .fix = "f" },
    )).?;
    try testing.expect(
        std.mem.startsWith(u8, lines, "lesson: symptom has 3 lines, at most 2: cut symptom ("),
    );
    try testing.expectEqual(
        null,
        try check_caps(arena, .{ .title = "t", .symptom = "s", .cause = "c", .fix = "f" }),
    );
}

test "lesson: a slug is the title's lowercase words joined by dashes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings(
        "quokka-leaks-2-times",
        try slug_of(arena, "Quokka leaks: 2 times!"),
    );
    try testing.expectEqualStrings("lesson", try slug_of(arena, "!!"));
}

test "lesson: the verified line is set in place, or added after the title" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings(
        "# T\n- Verified: abc\nx",
        try stamp_verified(arena, "# T\n- Verified: not yet\nx", "abc"),
    );
    try testing.expectEqualStrings(
        "# T\n\n- Verified: abc\nbody",
        try stamp_verified(arena, "# T\nbody", "abc"),
    );
    try testing.expectEqualStrings(
        "- Verified: abc\n\nbody",
        try stamp_verified(arena, "body", "abc"),
    );
}

test "lesson: cited paths start with a top folder; the lessons folder and nested tokens are left out" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const text =
        "See src/a.zig:12, `src/b.zig`, docs/lessons/x.md, http://src/c.zig, other/d.zig and " ++
        "src/a.zig.";
    const found = try cited_paths(
        arena_state.allocator(),
        text,
        &.{ "src", "docs" },
        "docs/lessons",
    );
    try testing.expectEqual(2, found.len);
    try testing.expectEqualStrings("src/a.zig", found[0]);
    try testing.expectEqualStrings("src/b.zig", found[1]);
}

test "lesson: the cites line names missing paths and symbols" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("cites no files", try cites_line(arena, .{}));
    try testing.expectEqualStrings(
        "cites 1 file: src/a.zig",
        try cites_line(arena, .{ .paths = &.{"src/a.zig"} }),
    );
    try testing.expectEqualStrings(
        "symbol fold_brief (src/a.zig) no longer exists; cites 1 file, 1 missing: src/a.zig",
        try cites_line(arena, .{
            .paths = &.{"src/a.zig"},
            .missing_paths = &.{"src/a.zig"},
            .missing_symbols = &.{"src/a.zig#fold_brief"},
        }),
    );
    try testing.expectEqualStrings(
        "cites 4 files: a/1, a/2, a/3, … (1 more)",
        try cites_line(arena, .{ .paths = &.{ "a/1", "a/2", "a/3", "a/4" } }),
    );
}

test "lesson: a block shows the first lines and points to the whole lesson" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const l: Lesson = .{
        .id = 3,
        .topic = "testing",
        .title = "Quokka",
        .symptom = "it leaks\nmore",
        .cause = "no defer",
        .fix = "a\nb\nc\nd\ne",
        .created = parse_day("2026-11-09"),
        .updated = parse_day("2026-11-10"),
    };
    const expected =
        \\lesson 3 [testing] Quokka
        \\  created 2026-11-09 · updated 2026-11-10 · not verified
        \\  symptom: it leaks
        \\  cause: no defer
        \\  fix: a
        \\       b
        \\       c
        \\       d
        \\       …
        \\  cites no files
        \\  more: lessons{id=3}
        \\
    ;
    try testing.expectEqualStrings(expected, try block(arena_state.allocator(), l, false));
}
