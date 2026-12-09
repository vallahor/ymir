//! The file helpers of a script: replace_all and edit_files. Each reads whole files through the
//! catalog (exact bytes), changes them in memory and writes each changed file once with the
//! catalog's write, after every file was read and every step checked: an error before the
//! writes writes no file. A file helper takes its arguments as one JSON object and gives its
//! result as JSON; codemode.zig turns both to and from Lua tables.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const JsonValue = std.json.Value;
const regex = @import("../regex/regex.zig");
const regex_call = @import("../regex/call.zig");
const languages = @import("../settings/languages.zig");
const value = @import("../lua/value.zig");

pub const Failure = value.Error;

/// The most files of one glob.
pub const FILES_MAX: u32 = 10_000;
/// The file lines of a summary.
pub const SHOWN: u32 = 20;
/// The bytes of a preview line.
pub const PREVIEW: u32 = 120;
/// The most bytes of one pattern call (the text, the pattern and the replacement).
pub const TEXT_MAX: usize = 1_048_000;
/// An insert anchor's statement spans at most these lines.
pub const STATEMENT_LINES: u32 = 200;
/// The most bytes of a file that one helper value holds (read_json, replace_all); read_all
/// takes up to the raw read limit.
pub const READ_WHOLE_MAX: usize = 1 << 20;

/// The refusal of a file over READ_WHOLE_MAX.
pub fn over_whole(arena: Allocator, path: []const u8, size: usize) Allocator.Error![]const u8 {
    return arena.print(
        "{s} is {d} bytes: over the {d} limit of a whole read; page it with " ++
            "tools.read{{path=..., offset=N}}",
        .{ path, size, READ_WHOLE_MAX },
    );
}

pub const REPLACE_USAGE =
    \\replace_all{find="old", with="new", glob="src/**/*.odin" or glob={"src/**/*.odin","docs/**/*.md"} or paths={...}, regex=false, expect=N, dry=false, kinds={"code"} (or "comment", "string")}
;
pub const EDIT_FILES_USAGE =
    \\edit_files{paths={"a.txt","b.txt"} (a structured grep: r.paths) or glob="src/**/*.ts", steps={{find="old(", with="new(", regex=false, kinds={"code"}}, {insert="import new_lib", after="^import ", last=true}, {delete="^import old_lib$"}}, expect=N, dry=false}
;

/// edit_files' refusal of paths with list items and keys, which have no JSON form.
pub const PATHS_MIXED = "edit_files: paths mixes list items and keys: give a list of paths; " ++
    EDIT_FILES_USAGE;

pub const unified_edit = @import("unified_edit.zig");
pub const edit = unified_edit.edit;
pub const edit_structured = unified_edit.edit_structured;
pub const EditMode = unified_edit.EditMode;
pub const EditPlan = unified_edit.EditPlan;
pub const UnifiedEditResult = unified_edit.UnifiedEditResult;
pub const EDIT_USAGE = unified_edit.EDIT_USAGE;

pub const Kind = enum(u2) { code, comment, string };
const KIND_NAMES = [_][]const u8{ "code", "comment", "string" };

/// A file read: its exact bytes, or binary (left as it is), or why it cannot be read.
pub const Read = struct { content: []const u8 = "", binary: bool = false, err: []const u8 = "" };
/// The files of one glob, or why the find failed.
pub const Found = struct {
    paths: []const []const u8 = &.{},
    truncated: bool = false,
    err: []const u8 = "",
};
/// The result of resolving a query `qid` handle to its file paths.
pub const QidLookup = union(enum) {
    found: []const []const u8,
    unknown,
};

/// The catalog calls of the helpers. Each may end the run (a stop, an unread failure).
pub const Files = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        read: *const fn (context: *anyopaque, arena: Allocator, path: []const u8) Failure!Read,
        find: *const fn (
            context: *anyopaque,
            arena: Allocator,
            pattern: []const u8,
            limit: u32,
        ) Failure!Found,
        /// Claim the batch before the first write; "": granted.
        claim: ?*const fn (
            context: *anyopaque,
            arena: Allocator,
            paths: []const []const u8,
        ) Failure![]const u8 = null,
        /// "": written; else why not.
        write: *const fn (
            context: *anyopaque,
            arena: Allocator,
            path: []const u8,
            content: []const u8,
        ) Failure![]const u8,
        /// Resolve a query `qid` handle to its file paths, or `.unknown`.
        resolve_qid: ?*const fn (
            context: *anyopaque,
            arena: Allocator,
            qid: []const u8,
        ) Failure!QidLookup = null,
        /// Optional auto-claim hook invoked by unified `edit{}` before writing target paths.
        /// Falls back to `claim` when null. "": granted; else refusal text.
        auto_claim: ?*const fn (
            context: *anyopaque,
            arena: Allocator,
            paths: []const []const u8,
        ) Failure![]const u8 = null,
    };

    pub fn read(files: Files, arena: Allocator, path: []const u8) Failure!Read {
        return files.vtable.read(files.context, arena, path);
    }
    pub fn find(files: Files, arena: Allocator, pattern: []const u8, limit: u32) Failure!Found {
        return files.vtable.find(files.context, arena, pattern, limit);
    }
    pub fn write(
        files: Files,
        arena: Allocator,
        path: []const u8,
        content: []const u8,
    ) Failure![]const u8 {
        return files.vtable.write(files.context, arena, path, content);
    }
    pub fn resolve_qid(files: Files, arena: Allocator, qid: []const u8) Failure!?QidLookup {
        const resolver = files.vtable.resolve_qid orelse return null;
        return try resolver(files.context, arena, qid);
    }
    pub fn claim_batch(
        files: Files,
        arena: Allocator,
        paths: []const []const u8,
    ) Failure![]const u8 {
        const hook = files.vtable.auto_claim orelse files.vtable.claim orelse return "";
        return try hook(files.context, arena, paths);
    }
};

/// A helper's end: its error (failed), or its result as JSON.
pub const Outcome = struct {
    failed: bool = false,
    read_error: bool = false,
    text: []const u8 = "",
    details_json: []const u8 = "",
};

fn fail(arena: Allocator, comptime format: []const u8, args: anytype) Allocator.Error!Outcome {
    return .{ .failed = true, .text = try arena.print(format, args) };
}

// ---- text work, no files

/// The comment tokens of a file's language: a line comment and the line starts of block
/// comments. known false: no language, only quotes count.
pub const Comment = struct {
    line: []const u8 = "",
    block: [3][]const u8 = .{ "", "", "" },
    known: bool = false,
};

/// The language table entry of `path` by its extension, or null.
pub fn entry_of(
    arena: Allocator,
    table: *const languages.Table,
    path: []const u8,
) Allocator.Error!?*const languages.Entry {
    const slash = if (std.mem.findScalarLast(u8, path, '/')) |at| at + 1 else 0;
    const dot = std.mem.findScalarLast(u8, path[slash..], '.') orelse return null;
    const ext = path[slash + dot ..];
    if (ext.len > 16) return null;
    var lower: [16]u8 = undefined;
    const quoted = try arena.print("\"{s}\"", .{std.ascii.lowerString(&lower, ext)});
    for (table.entries) |*entry| {
        const exts = entry.get("extensions") orelse continue;
        if (std.mem.find(u8, exts, quoted) != null) return entry;
    }
    return null;
}

/// The comment tokens of `path` by its extension in the language table.
pub fn comment_of(
    arena: Allocator,
    table: *const languages.Table,
    path: []const u8,
) Allocator.Error!Comment {
    const entry = try entry_of(arena, table, path) orelse return .{};
    var comment: Comment = .{ .known = true };
    {
        if (entry.get("comment")) |text| {
            // A value of another type names no token.
            comment.line = std.json.parseFromSliceLeaky(
                []const u8,
                arena,
                text,
                .{},
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => "",
            };
        }
        if (entry.get("block")) |text| {
            const block = std.json.parseFromSliceLeaky(
                []const []const u8,
                arena,
                text,
                .{},
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => &.{},
            };
            for (block[0..@min(block.len, 3)], 0..) |token, i| comment.block[i] = token;
        }
        return comment;
    }
}

/// The kind at byte `column` of `line`: a comment by the language's tokens, a string inside
/// quotes, else code.
pub fn line_kind(comment: Comment, line: []const u8, column: usize) Kind {
    const trimmed = std.mem.trimStart(u8, line, " \t");
    for (comment.block) |token| {
        if (token.len > 0 and std.mem.startsWith(u8, trimmed, token)) return .comment;
    }
    var quote: u8 = 0;
    var i: usize = 0;
    const end = @min(column, line.len);
    while (i < end) : (i += 1) {
        const c = line[i];
        if (quote != 0) {
            if (c == '\\') {
                i += 1;
            } else if (c == quote) quote = 0;
            continue;
        }
        if (comment.line.len > 0 and std.mem.startsWith(
            u8,
            line[i..],
            comment.line,
        )) return .comment;
        if (c == '"' or c == '\'' or c == '`') quote = c;
    }
    return if (quote != 0) .string else .code;
}

pub fn kind_at(comment: Comment, s: []const u8, at: usize) Kind {
    const from = if (std.mem.findScalarLast(u8, s[0..at], '\n')) |n| n + 1 else 0;
    const end = if (std.mem.findScalar(u8, s[at..], '\n')) |n| at + n else s.len;
    return line_kind(comment, s[from..end], at - from);
}

pub const DollarRefs = struct { repl: []const u8 = "", top: u8 = 0, err: []const u8 = "" };

/// with's $N and ${N} (N 0-9) as the replacement's %N, $$ as a $; a $ before anything else
/// stays text. top: the highest group named. Another ${...} is an error: a literal $1 in a
/// written file is never what was meant.
pub fn dollar_refs(arena: Allocator, with: []const u8) Allocator.Error!DollarRefs {
    if (std.mem.findScalar(u8, with, '$') == null) return .{ .repl = with };
    var b: std.ArrayList(u8) = .empty;
    var top: u8 = 0;
    var i: usize = 0;
    while (i < with.len) : (i += 1) {
        const c = with[i];
        const next: u8 = if (i + 1 < with.len) with[i + 1] else 0;
        if (c != '$') {
            try b.append(arena, c);
        } else if (next == '$') {
            try b.append(arena, '$');
            i += 1;
        } else if (next >= '0' and next <= '9') {
            try b.appendSlice(arena, &.{ '%', next });
            top = @max(top, next - '0');
            i += 1;
        } else if (next == '{') {
            const end = std.mem.findScalar(u8, with[i..], '}');
            if (end == null or end.? != 3 or with[i + 2] < '0' or with[i + 2] > '9') {
                const shown = if (end) |e| with[i .. i + e + 1] else with[i..];
                return .{
                    .err = try arena.print(
                        "with has {s}: a capture is $1-$9, ${{1}}-${{9}} or %1-%9 (no named " ++
                            "groups); $$ is a $",
                        .{shown},
                    ),
                };
            }
            try b.appendSlice(arena, &.{ '%', with[i + 2] });
            top = @max(top, with[i + 2] - '0');
            i += 3;
        } else try b.append(arena, c);
    }
    return .{ .repl = b.items, .top = top };
}

pub const Replaced = struct {
    out: []const u8 = "",
    count: u32 = 0,
    first: usize = 0,
    err: []const u8 = "",
};

fn too_big(arena: Allocator, n: usize) Allocator.Error![]const u8 {
    return arena.print(
        "the text is {d} bytes, over the 1 MiB of one pattern call: match per line (for l in " ++
            "string.lines(s) do ... end) or on parts",
        .{n},
    );
}

const TOO_MANY_MATCHES_TEXT = "over 10000 matches; narrow the pattern or the files";

/// Every literal occurrence of `pattern`, as (start, end) pairs.
fn literal_matches(
    arena: Allocator,
    s: []const u8,
    pattern: []const u8,
    ints: *std.ArrayList(i64),
) error{ TooManyMatches, OutOfMemory }!void {
    assert(pattern.len > 0);
    var pos: usize = 0;
    while (std.mem.find(u8, s[pos..], pattern)) |at| {
        if (ints.items.len / 2 >= regex.MATCHES_MAX) return error.TooManyMatches;
        try ints.appendSlice(arena, &.{ @intCast(pos + at), @intCast(pos + at + pattern.len) });
        pos += at + pattern.len;
    }
}

/// The text of group `g` of the match at `base`.
fn group_text(s: []const u8, ints: []const i64, base: usize, g: usize, groups: usize) []const u8 {
    if (g == 0 or (groups == 1 and g == 1)) return s[@intCast(ints[base])..@intCast(
        ints[base + 1],
    )];
    const a = ints[base + 2 * g];
    const b = ints[base + 2 * g + 1];
    if (a < 0 or b < a) return "";
    return s[@intCast(a)..@intCast(b)];
}

/// s with each match of `ints` replaced: raw, or with %0-%9 and %%.
fn substitute(
    arena: Allocator,
    s: []const u8,
    repl: []const u8,
    ints: []const i64,
    groups: usize,
    raw: bool,
) Allocator.Error!Replaced {
    const per = 2 * groups;
    var b: std.ArrayList(u8) = .empty;
    var pos: usize = 0;
    var m: usize = 0;
    while (m + per <= ints.len) : (m += per) {
        const start: usize = @intCast(ints[m]);
        try b.appendSlice(arena, s[pos..start]);
        if (raw) {
            try b.appendSlice(arena, repl);
        } else {
            var i: usize = 0;
            while (i < repl.len) : (i += 1) {
                if (repl[i] != '%') {
                    try b.append(arena, repl[i]);
                    continue;
                }
                i += 1;
                if (i == repl.len) return .{
                    .err = "invalid use of '%' in replacement string (%% is a %)",
                };
                const d = repl[i];
                if (d == '%') {
                    try b.append(arena, '%');
                } else if (d >= '0' and d <= '9') {
                    const g: usize = d - '0';
                    if (g >= groups and !(groups == 1 and g == 1)) {
                        return .{
                            .err = try arena.print(
                                "invalid capture index %{d} in replacement string",
                                .{g},
                            ),
                        };
                    }
                    try b.appendSlice(arena, group_text(s, ints, m, g, groups));
                } else return .{ .err = "invalid use of '%' in replacement string (%% is a %)" };
            }
        }
        pos = @intCast(ints[m + 1]);
    }
    try b.appendSlice(arena, s[pos..]);
    return .{ .out = b.items };
}

/// One replacement in s: the matches whose kind `keep` names (all without a filter)
/// substituted; `skipped` counts the others by kind. count 0: no match.
fn replace_text(
    arena: Allocator,
    comment: Comment,
    s: []const u8,
    pattern: []const u8,
    repl: []const u8,
    is_regex: bool,
    top: u8,
    keep: ?[3]bool,
    skipped: *[3]u32,
) Allocator.Error!Replaced {
    return replace_text_classified(
        arena,
        comment,
        null,
        s,
        pattern,
        repl,
        is_regex,
        top,
        keep,
        skipped,
    );
}

/// Like `replace_text`, classifying match offsets with `classifier` (Tree-sitter + fallback)
/// when non-null.
pub fn replace_text_classified(
    arena: Allocator,
    comment: Comment,
    classifier: ?*const unified_edit.SyntaxClassifier,
    s: []const u8,
    pattern: []const u8,
    repl: []const u8,
    is_regex: bool,
    top: u8,
    keep: ?[3]bool,
    skipped: *[3]u32,
) Allocator.Error!Replaced {
    if (s.len + pattern.len + repl.len > TEXT_MAX) return .{ .err = try too_big(arena, s.len) };
    var out: Replaced = .{};
    var groups: usize = 1;
    if (keep) |kinds| {
        var ints: std.ArrayList(i64) = .empty;
        if (is_regex) {
            groups = regex.exec(
                arena,
                s,
                pattern,
                "",
                0,
                regex.MATCHES_MAX,
                &ints,
                true,
                std.math.maxInt(usize),
                -1,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => |e| return .{ .err = regex_call.describe(e, .{}) },
            };
        } else literal_matches(arena, s, pattern, &ints) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooManyMatches => return .{ .err = TOO_MANY_MATCHES_TEXT },
        };
        const per = 2 * groups;
        var kept: std.ArrayList(i64) = .empty;
        var m: usize = 0;
        while (m + per <= ints.items.len) : (m += per) {
            const at: usize = @intCast(ints.items[m]);
            const kind = if (classifier) |cls| cls.kind_at(s, at) else kind_at(comment, s, at);
            if (kinds[@backingInt(kind)]) {
                try kept.appendSlice(arena, ints.items[m .. m + per]);
            } else skipped[@backingInt(kind)] += 1;
        }
        out.count = @intCast(kept.items.len / per);
        if (out.count > 0) {
            out.first = @intCast(kept.items[0]);
            if (top < groups) {
                const sub = try substitute(arena, s, repl, kept.items, groups, !is_regex);
                if (sub.err.len > 0) return .{ .err = sub.err };
                out.out = sub.out;
            }
        }
    } else {
        var res: regex_call.Result = .{};
        var diagnostics: regex_call.Diagnostics = .{};
        regex_call.run(
            arena,
            .{ .op = if (is_regex) 's' else 'l', .pattern = pattern, .repl = repl, .s = s },
            &res,
            &diagnostics,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |e| return .{ .err = regex_call.describe(e, diagnostics) },
        };
        groups = res.groups;
        out.count = @intCast(res.count);
        if (res.count > 0) out.first = @intCast(res.first);
        out.out = res.out;
    }
    if (out.count > 0 and top >= groups) {
        return .{
            .err = try arena.print(
                "with uses ${d} but find has {d} capture groups",
                .{ top, groups - 1 },
            ),
        };
    }
    return out;
}

const Matches = struct { ints: []const i64 = &.{}, per: usize = 2, err: []const u8 = "" };

/// Every match of a regex in s, ^ and $ at line bounds.
fn line_matches(arena: Allocator, s: []const u8, pattern: []const u8) Allocator.Error!Matches {
    if (s.len + pattern.len > TEXT_MAX) return .{ .err = try too_big(arena, s.len) };
    var ints: std.ArrayList(i64) = .empty;
    const groups = regex.exec(
        arena,
        s,
        pattern,
        "m",
        0,
        regex.MATCHES_MAX,
        &ints,
        true,
        std.math.maxInt(usize),
        -1,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |e| return .{ .err = regex_call.describe(e, .{}) },
    };
    return .{ .ints = ints.items, .per = 2 * groups };
}

pub const Found1 = struct { at: usize = 0, found: bool = false, err: []const u8 = "" };

/// The first (or the last) match of a regex in s, ^ and $ at line bounds.
pub fn line_find(
    arena: Allocator,
    s: []const u8,
    pattern: []const u8,
    last: bool,
) Allocator.Error!Found1 {
    const m = try line_matches(arena, s, pattern);
    if (m.err.len > 0) return .{ .err = m.err };
    if (m.ints.len < m.per) return .{};
    const index = if (last) m.ints.len / m.per - 1 else 0;
    return .{ .at = @intCast(m.ints[index * m.per]), .found = true };
}

/// The offset after the line where the statement that starts at `from` ends: ( [ { counted
/// against ) ] } from there, the first line end at depth 0 or below. Null: no such line within
/// STATEMENT_LINES lines.
pub fn statement_end(s: []const u8, from: usize) ?usize {
    var depth: i32 = 0;
    var lines: u32 = 1;
    for (s[from..], from..) |c, i| {
        switch (c) {
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => depth -= 1,
            '\n' => {
                if (depth <= 0) return i + 1;
                lines += 1;
                if (lines > STATEMENT_LINES) return null;
            },
            else => {},
        }
    }
    return if (depth <= 0) s.len else null;
}

pub const Deleted = struct { out: []const u8, n: u32 = 0, err: []const u8 = "" };

/// s without each whole line a regex matches (^ and $ at line bounds).
pub fn delete_lines(arena: Allocator, s: []const u8, pattern: []const u8) Allocator.Error!Deleted {
    const m = try line_matches(arena, s, pattern);
    if (m.err.len > 0) return .{ .out = s, .err = m.err };
    var b: std.ArrayList(u8) = .empty;
    var from: usize = 0;
    var n: u32 = 0;
    var k: usize = 0;
    while (k + m.per <= m.ints.len) : (k += m.per) {
        const at: usize = @intCast(m.ints[k]);
        // The empty text after the final line end is not a line.
        if (at == s.len and at > 0 and s[at - 1] == '\n') continue;
        const start = if (std.mem.findScalarLast(u8, s[0..at], '\n')) |x| x + 1 else 0;
        // A second match on a removed line.
        if (start < from) continue;
        const end = if (std.mem.findScalar(u8, s[at..], '\n')) |x| at + x + 1 else s.len;
        try b.appendSlice(arena, s[from..start]);
        from = end;
        n += 1;
    }
    if (n == 0) return .{ .out = s };
    try b.appendSlice(arena, s[from..]);
    return .{ .out = b.items, .n = n };
}

/// The file has `line` (ending with "\n") as a whole line.
pub fn has_line(arena: Allocator, s: []const u8, line: []const u8) Allocator.Error!bool {
    assert(line.len > 0 and line[line.len - 1] == '\n');
    const body = line[0 .. line.len - 1];
    if (std.mem.startsWith(u8, s, line) or std.mem.eql(u8, s, body)) return true;
    if (std.mem.find(u8, s, try std.mem.concat(arena, u8, &.{ "\n", line })) != null) return true;
    return std.mem.endsWith(u8, s, try std.mem.concat(arena, u8, &.{ "\n", body }));
}

pub const Preview = struct { line: u32, text: []const u8 };

/// The line number and the preview of the line that holds byte `at`.
pub fn preview_of(s: []const u8, at: usize) Preview {
    const start = if (std.mem.findScalarLast(u8, s[0..at], '\n')) |x| x + 1 else 0;
    const end = if (std.mem.findScalar(u8, s[start..], '\n')) |x| start + x else s.len;
    const line: u32 = @intCast(1 + std.mem.count(u8, s[0..at], "\n"));
    return .{
        .line = line,
        .text = std.mem.trimEnd(u8, s[start..@min(end, start + PREVIEW)], "\r"),
    };
}

// ---- arguments

fn get(o: std.json.ObjectMap, key: []const u8) ?JsonValue {
    const v = o.get(key) orelse return null;
    return if (v == .null) null else v;
}

fn truthy(v: ?JsonValue) bool {
    const x = v orelse return false;
    return switch (x) {
        .null => false,
        .bool => |b| b,
        else => true,
    };
}

fn string_of(v: ?JsonValue) ?[]const u8 {
    const x = v orelse return null;
    return if (x == .string) x.string else null;
}

fn text_of(arena: Allocator, v: JsonValue) Allocator.Error![]const u8 {
    return switch (v) {
        .string => |s| s,
        .integer => |i| arena.print("{d}", .{i}),
        .float => |f| arena.print("{d}", .{f}),
        .bool => |b| if (b) "true" else "false",
        .array => "table",
        .object => "table",
        else => "nil",
    };
}

/// The kinds filter: null without one; bad: why the value is refused.
pub fn kinds_of(arena: Allocator, v: ?JsonValue, bad: *[]const u8) Allocator.Error!?[3]bool {
    const x = v orelse return null;
    if (x != .array or x.array.items.len == 0) {
        bad.* = "kinds is a list of \"code\", \"comment\" or \"string\"";
        return null;
    }
    var keep: [3]bool = .{ false, false, false };
    for (x.array.items) |item| {
        const name = if (item == .string) item.string else "";
        const kind = std.meta.stringToEnum(Kind, name) orelse {
            bad.* = try arena.print("unknown kind {s}", .{try text_of(arena, item)});
            return null;
        };
        keep[@backingInt(kind)] = true;
    }
    return keep;
}

/// expect=N against the total: true when absent or equal.
fn expect_ok(v: ?JsonValue, total: u32) bool {
    const x = v orelse return true;
    return switch (x) {
        .integer => |i| i == total,
        .float => |f| f == @as(f64, @floatFromInt(total)),
        else => false,
    };
}

/// A path outside the project: absolute, with a .. part, or with a colon (a drive or a scheme).
pub fn outside(path: []const u8) bool {
    if (path.len > 0 and (path[0] == '/' or path[0] == '\\')) return true;
    if (std.mem.findScalar(u8, path, ':') != null) return true;
    var it = std.mem.tokenizeAny(u8, path, "/\\");
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return true;
    }
    return false;
}

/// The files of a glob (a pattern or a list of them), each pattern by the catalog's find.
fn glob_paths(
    arena: Allocator,
    files: Files,
    glob: JsonValue,
    name: []const u8,
    usage: []const u8,
    list: *std.ArrayList([]const u8),
) Failure!?Outcome {
    const patterns: []const JsonValue = switch (glob) {
        .array => |a| a.items,
        else => &.{glob},
    };
    for (patterns) |pattern| {
        if (pattern != .string) return try fail(arena, "{s}", .{usage});
        const found = try files.find(arena, pattern.string, FILES_MAX);
        if (found.err.len > 0) return try fail(
            arena,
            "{s}: find {s}: {s}",
            .{ name, pattern.string, found.err },
        );
        if (found.truncated) return try fail(
            arena,
            "{s}: glob {s} matches over {d} files; narrow it",
            .{ name, pattern.string, FILES_MAX },
        );
        try list.appendSlice(arena, found.paths);
    }
    return null;
}

/// paths: a list in its order, or a set {[path]=true} sorted.
fn listed_paths(
    arena: Allocator,
    paths: JsonValue,
    comptime name: []const u8,
    usage: []const u8,
    list: *std.ArrayList([]const u8),
) Allocator.Error!?Outcome {
    const is_replace = comptime std.mem.eql(u8, name, "replace_all");
    switch (paths) {
        .array => |a| for (a.items, 1..) |item, i| {
            if (is_replace and item != .string) return try fail(
                arena,
                "replace_all: {s} is outside the project (use a relative path inside it)",
                .{try text_of(arena, item)},
            );
            if (item != .string) return try fail(
                arena,
                "{s}: paths item {d} is {s}, not a path; {s}",
                .{ name, i, try text_of(arena, item), usage },
            );
            try list.append(arena, item.string);
        },
        .object => |o| {
            var it = o.iterator();
            while (it.next()) |entry| {
                if (truthy(entry.value_ptr.*)) try list.append(arena, entry.key_ptr.*);
            }
            std.mem.sort([]const u8, list.items, {}, less_than);
        },
        .string => return if (is_replace) try fail(
            arena,
            "{s}",
            .{@import("../lua/lib.zig").IPAIRS_TEXT_ERROR},
        ) else try fail(
            arena,
            "{s}: paths is text, not a list: take tools.grep(args,{{structured=true}}).paths; {s}",
            .{ name, usage },
        ),
        else => return try fail(
            arena,
            "{s}: paths is a list of paths, not {s}; {s}",
            .{ name, lua_type(paths), usage },
        ),
    }
    return null;
}

/// The Lua type name of a decoded argument.
fn lua_type(v: JsonValue) []const u8 {
    return switch (v) {
        .null => "nil",
        .bool => "boolean",
        .integer, .float, .number_string => "number",
        .string => "string",
        .array, .object => "table",
    };
}

fn less_than(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn known_fields(
    arena: Allocator,
    o: std.json.ObjectMap,
    known: []const []const u8,
    name: []const u8,
    usage: []const u8,
) Allocator.Error!?Outcome {
    for (o.keys()) |key| {
        for (known) |field| {
            if (std.mem.eql(u8, field, key)) break;
        } else return try fail(arena, "{s}: unknown field {s}; {s}", .{ name, key, usage });
    }
    return null;
}

/// Writes each file in order. On a failure: the error, the files written and the rest.
pub fn write_all(
    arena: Allocator,
    files: Files,
    name: []const u8,
    paths: []const []const u8,
    contents: []const []const u8,
) Failure!?Outcome {
    assert(paths.len == contents.len);
    for (paths, contents, 0..) |path, content, done| {
        const err = try files.write(arena, path, content);
        if (err.len == 0) continue;
        if (done == 0) return try fail(arena, "{s}: {s}\nNo file was written.", .{ name, err });
        const written = try std.mem.join(arena, ", ", paths[0..done]);
        const rest = try std.mem.join(arena, ", ", paths[done..]);
        return try fail(
            arena,
            "{s}: {s}\nwritten: {s}; not written: {s}",
            .{ name, err, written, rest },
        );
    }
    return null;
}

pub fn skipped_line(
    w: *std.ArrayList(u8),
    arena: Allocator,
    skipped: [3]u32,
) Allocator.Error!void {
    try w.print(arena, "\nskipped by kind: {d}", .{skipped[0] + skipped[1] + skipped[2]});
    var sep: []const u8 = " (";
    for (skipped, KIND_NAMES) |n, kind| {
        if (n == 0) continue;
        try w.print(arena, "{s}{s} {d}", .{ sep, kind, n });
        sep = ", ";
    }
    if (sep.len == 2 and sep[0] == ',') try w.append(arena, ')');
}

// ---- replace_all

const ReplaceFile = struct { path: []const u8, count: u32, line: u32, preview: []const u8 };

/// replace_all{find, with, glob|paths, regex, expect, dry, kinds}: one substitution across
/// files. The result: {total, files={{path, count, line, preview}}, written, text}.
pub fn replace_all(arena: Allocator, files: Files, args: JsonValue) Failure!Outcome {
    if (args != .object) return fail(arena, "{s}", .{REPLACE_USAGE});
    const o = args.object;
    const find = string_of(get(o, "find")) orelse "";
    const with = string_of(get(o, "with"));
    const glob = get(o, "glob");
    const paths = get(o, "paths");
    if (find.len == 0 or with == null or (glob == null) == (paths == null)) return fail(
        arena,
        "{s}",
        .{REPLACE_USAGE},
    );
    const fields = [_][]const u8{
        "find",
        "with",
        "glob",
        "paths",
        "regex",
        "expect",
        "dry",
        "kinds",
    };
    if (try known_fields(arena, o, &fields, "replace_all", REPLACE_USAGE)) |refused| return refused;
    var bad: []const u8 = "";
    const keep = try kinds_of(arena, get(o, "kinds"), &bad);
    if (bad.len > 0) return fail(arena, "replace_all: {s}; {s}", .{ bad, REPLACE_USAGE });
    var list: std.ArrayList([]const u8) = .empty;
    if (glob) |g| {
        if (try glob_paths(
            arena,
            files,
            g,
            "replace_all",
            REPLACE_USAGE,
            &list,
        )) |refused| return refused;
    } else if (try listed_paths(
        arena,
        paths.?,
        "replace_all",
        REPLACE_USAGE,
        &list,
    )) |refused| return refused;
    const is_regex = truthy(get(o, "regex"));
    var refs: DollarRefs = .{ .repl = with.? };
    if (is_regex) refs = try dollar_refs(arena, with.?);
    if (refs.err.len > 0) return fail(arena, "replace_all: {s}\nNo file was written.", .{refs.err});
    const table = try languages.merge(arena, &.{});
    var changed: std.ArrayList(ReplaceFile) = .empty;
    var contents: std.ArrayList([]const u8) = .empty;
    var skipped: [3]u32 = .{ 0, 0, 0 };
    var total: u32 = 0;
    for (list.items) |path| {
        if (path.len == 0) return fail(arena, "replace_all: a path string is required", .{});
        if (outside(path)) return fail(
            arena,
            "replace_all: {s} is outside the project (use a relative path inside it)",
            .{path},
        );
        const read = try files.read(arena, path);
        if (read.binary) continue;
        if (read.err.len > 0) return .{
            .failed = true,
            .read_error = true,
            .text = try arena.print("replace_all: {s}", .{read.err}),
        };
        if (read.content.len > READ_WHOLE_MAX) return fail(
            arena,
            "replace_all: {s}",
            .{try over_whole(arena, path, read.content.len)},
        );
        const comment = if (keep != null) try comment_of(arena, &table, path) else Comment{};
        const res = try replace_text(
            arena,
            comment,
            read.content,
            find,
            refs.repl,
            is_regex,
            refs.top,
            keep,
            &skipped,
        );
        if (res.err.len > 0) return fail(
            arena,
            "replace_all: {s}\nNo file was written.",
            .{res.err},
        );
        if (res.count == 0) continue;
        const shown = preview_of(read.content, res.first);
        try changed.append(
            arena,
            .{ .path = path, .count = res.count, .line = shown.line, .preview = shown.text },
        );
        try contents.append(arena, res.out);
        total += res.count;
    }
    const dry = truthy(get(o, "dry"));
    var w: std.ArrayList(u8) = .empty;
    try w.print(arena, "{d} replacements in {d} files", .{ total, changed.items.len });
    if (keep != null) try skipped_line(&w, arena, skipped);
    for (changed.items[0..@min(changed.items.len, SHOWN)]) |f| {
        try w.print(arena, "\n{s}: {d} (line {d}: {s})", .{ f.path, f.count, f.line, f.preview });
    }
    if (!expect_ok(get(o, "expect"), total)) {
        return fail(
            arena,
            "replace_all: expected {s} replacements, found {s}\nNo file was written.",
            .{ try text_of(arena, get(o, "expect").?), w.items },
        );
    }
    if (!dry and changed.items.len > 0) {
        const names = try arena.alloc([]const u8, changed.items.len);
        for (changed.items, names) |f, *name| name.* = f.path;
        if (files.vtable.claim) |claim| {
            const why = try claim(files.context, arena, names);
            if (why.len > 0) return fail(arena, "replace_all: {s}\nNo file was written.", .{why});
        }
        if (try write_all(
            arena,
            files,
            "replace_all",
            names,
            contents.items,
        )) |refused| return refused;
    }
    const text = if (dry) try std.mem.concat(arena, u8, &.{ "dry run: ", w.items }) else w.items;
    const details = try std.json.Stringify.valueAlloc(
        arena,
        .{ .total = total, .files = changed.items, .written = !dry, .text = text },
        .{},
    );
    return .{ .text = text, .details_json = details };
}

// ---- edit_files

/// One step: a replacement (find), an insert (insert, anchored after or before a line) or a
/// line delete (delete).
pub const Step = struct {
    find: []const u8 = "",
    repl: []const u8 = "",
    insert: []const u8 = "",
    anchor: []const u8 = "",
    unless: []const u8 = "",
    delete: []const u8 = "",
    is_regex: bool = false,
    before: bool = false,
    last: bool = false,
    top: u8 = 0,
    keep: ?[3]bool = null,
};

const EditFile = struct {
    path: []const u8,
    replaced: u32,
    inserted: u32,
    deleted: u32,
    line: u32,
    preview: []const u8,
};

/// An insert's text in one file: placed by a step, already there, or without its anchor.
pub const Insert = struct {
    text: []const u8,
    placed: bool = false,
    there: bool = false,
    lost: bool = false,
};

/// The steps of edit_files, checked; an Outcome when one is refused.
fn parse_steps(arena: Allocator, steps: []const JsonValue, plan: []Step) Allocator.Error!?Outcome {
    for (steps, plan, 1..) |item, *step, n| {
        if (item != .object) return try fail(
            arena,
            "edit_files: step {d} is not a table of fields; {s}",
            .{ n, EDIT_FILES_USAGE },
        );
        const s = item.object;
        const find = get(s, "find");
        const insert = get(s, "insert");
        const delete = get(s, "delete");
        const forms = @as(u8, @intFromBool(find != null)) + @intFromBool(
            insert != null,
        ) + @intFromBool(delete != null);
        if (forms != 1) return try fail(
            arena,
            "edit_files: step {d} takes find (a replacement), insert or delete, one of them; {s}",
            .{ n, EDIT_FILES_USAGE },
        );
        const allowed: []const []const u8 = if (find != null)
            &.{ "find", "with", "regex", "kinds" }
        else if (delete != null)
            &.{"delete"}
        else
            &.{ "insert", "after", "before", "last", "unless" };
        for (s.keys()) |key| {
            for (allowed) |field| {
                if (std.mem.eql(u8, field, key)) break;
            } else return try fail(
                arena,
                "edit_files: step {d}: unknown field {s}; fields: {s}",
                .{ n, key, try std.mem.join(arena, ", ", allowed) },
            );
        }
        if (delete) |d| {
            if (d != .string or d.string.len == 0) return try fail(
                arena,
                "edit_files: step {d}: delete is a regex of the lines to remove (not empty); {s}",
                .{ n, EDIT_FILES_USAGE },
            );
            step.* = .{ .delete = d.string };
            continue;
        }
        if (find) |f| {
            const with = string_of(get(s, "with"));
            if (f != .string or f.string.len == 0 or with == null) return try fail(
                arena,
                "edit_files: step {d}: find (not empty) and with are strings; {s}",
                .{ n, EDIT_FILES_USAGE },
            );
            step.* = .{ .find = f.string, .repl = with.?, .is_regex = truthy(get(s, "regex")) };
            if (step.is_regex) {
                const refs = try dollar_refs(arena, with.?);
                if (refs.err.len > 0) return try fail(
                    arena,
                    "edit_files: step {d}: {s}\nNo file was written.",
                    .{ n, refs.err },
                );
                step.repl = refs.repl;
                step.top = refs.top;
            }
            var bad: []const u8 = "";
            step.keep = try kinds_of(arena, get(s, "kinds"), &bad);
            if (bad.len > 0) return try fail(
                arena,
                "edit_files: step {d}: {s}; {s}",
                .{ n, bad, EDIT_FILES_USAGE },
            );
            continue;
        }
        const after = get(s, "after");
        const before = get(s, "before");
        const unless = get(s, "unless");
        const text = string_of(insert) orelse "";
        const wrong = text.len == 0 or (after != null and before != null) or
            (after != null and after.? != .string) or (before != null and before.? != .string) or
            (unless != null and unless.? != .string);
        if (wrong) return try fail(
            arena,
            "edit_files: step {d}: insert is a text (not empty); after or before (one of them) " ++
                "and unless are regex strings; {s}",
            .{ n, EDIT_FILES_USAGE },
        );
        step.* = .{
            .insert = if (std.mem.endsWith(u8, text, "\n")) text else try std.mem.concat(
                arena,
                u8,
                &.{ text, "\n" },
            ),
            .anchor = if (after) |a| a.string else if (before) |b| b.string else "",
            .before = before != null,
            .unless = if (unless) |u| u.string else "",
            .last = truthy(get(s, "last")),
        };
    }
    return null;
}

/// edit_files{paths|glob, steps, expect, dry}: several steps per file, in order, in memory:
/// replacements as replace_all's, line inserts and line deletes. One read and at most one write
/// per file. An insert runs only where a find step replaced (when the call has one), not when
/// the file has its line already; a file whose insert finds no anchor is not changed (missing).
/// The result: {total, files={{path, replaced, inserted, deleted, line, preview}}, missing,
/// steps, written, text}.
pub fn edit_files(arena: Allocator, files: Files, args: JsonValue) Failure!Outcome {
    if (args != .object) return fail(arena, "{s}", .{EDIT_FILES_USAGE});
    const o = args.object;
    const paths = get(o, "paths");
    const glob = get(o, "glob");
    const steps = get(o, "steps");
    if (steps == null or steps.? != .array or steps.?.array.items.len == 0 or
        (paths != null and glob != null))
    {
        return fail(arena, "{s}", .{EDIT_FILES_USAGE});
    }
    if (paths == null and glob == null) return fail(
        arena,
        "edit_files: no paths and no glob; {s}",
        .{EDIT_FILES_USAGE},
    );
    const fields = [_][]const u8{ "paths", "glob", "steps", "expect", "dry" };
    if (try known_fields(
        arena,
        o,
        &fields,
        "edit_files",
        EDIT_FILES_USAGE,
    )) |refused| return refused;
    const plan = try arena.alloc(Step, steps.?.array.items.len);
    if (try parse_steps(arena, steps.?.array.items, plan)) |refused| return refused;
    var has_find = false;
    var filter = false;
    var extra: usize = 0;
    for (plan) |step| {
        has_find = has_find or step.find.len > 0;
        filter = filter or step.keep != null;
        extra += step.find.len + step.repl.len + step.insert.len + step.anchor.len +
            step.unless.len + step.delete.len;
    }
    var list: std.ArrayList([]const u8) = .empty;
    if (glob) |g| {
        if (try glob_paths(
            arena,
            files,
            g,
            "edit_files",
            EDIT_FILES_USAGE,
            &list,
        )) |refused| return refused;
    } else if (try listed_paths(
        arena,
        paths.?,
        "edit_files",
        EDIT_FILES_USAGE,
        &list,
    )) |refused| return refused;
    const table = try languages.merge(arena, &.{});
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var changed: std.ArrayList(EditFile) = .empty;
    var contents: std.ArrayList([]const u8) = .empty;
    var writes: std.ArrayList(bool) = .empty;
    var missing: std.ArrayList([]const u8) = .empty;
    var present: std.ArrayList([]const u8) = .empty;
    var big: std.ArrayList([]const u8) = .empty;
    const counts = try arena.alloc(u32, plan.len);
    @memset(counts, 0);
    const per = try arena.alloc(u32, plan.len);
    var skipped: [3]u32 = .{ 0, 0, 0 };
    var total: u32 = 0;
    var read_count: u32 = 0;
    for (list.items) |listed| {
        var path = listed;
        while (std.mem.startsWith(u8, path, "./")) path = path[2..];
        if ((try seen.getOrPut(arena, path)).found_existing) continue;
        if (path.len == 0) return fail(arena, "edit_files: a path string is required", .{});
        if (outside(path)) return fail(
            arena,
            "edit_files: {s} is outside the project (use a relative path inside it)",
            .{path},
        );
        const read = try files.read(arena, path);
        if (read.binary) continue;
        if (read.err.len > 0) return fail(
            arena,
            "edit_files: {s}\nNo file was written.",
            .{read.err},
        );
        read_count += 1;
        // Offsets and line endings belong to the whole input, not a page of its text.
        const original = read.content;
        if (original.len + extra > TEXT_MAX) {
            try big.append(arena, path);
            continue;
        }
        // CRLF: the steps see "\n" line ends; the file keeps its own.
        const crlf_count = std.mem.count(u8, original, "\r\n");
        const crlf = crlf_count > 0 and crlf_count == std.mem.count(u8, original, "\n");
        var s = original;
        if (crlf) s = try std.mem.replaceOwned(u8, arena, original, "\r\n", "\n");
        const comment = if (filter) try comment_of(arena, &table, path) else Comment{};
        var replaced: u32 = 0;
        var inserted: u32 = 0;
        var deleted: u32 = 0;
        @memset(per, 0);
        var inserts: std.ArrayList(Insert) = .empty;
        var had = false;
        for (plan, 0..) |step, i| {
            if (step.find.len > 0) {
                const res = try replace_text(
                    arena,
                    comment,
                    s,
                    step.find,
                    step.repl,
                    step.is_regex,
                    step.top,
                    step.keep,
                    &skipped,
                );
                if (res.err.len > 0) return fail(
                    arena,
                    "edit_files: step {d}: {s}\nNo file was written.",
                    .{ i + 1, res.err },
                );
                if (res.count > 0) {
                    s = res.out;
                    replaced += res.count;
                    per[i] += res.count;
                }
                continue;
            }
            if (step.delete.len > 0) {
                const res = try delete_lines(arena, s, step.delete);
                if (res.err.len > 0) return fail(
                    arena,
                    "edit_files: step {d} delete: {s}\nNo file was written.",
                    .{ i + 1, res.err },
                );
                s = res.out;
                deleted += res.n;
                per[i] += res.n;
                continue;
            }
            // The import of a change this file did not get.
            if (has_find and replaced == 0) continue;
            const x = for (inserts.items) |*item| {
                if (std.mem.eql(u8, item.text, step.insert)) break item;
            } else blk: {
                try inserts.append(arena, .{ .text = step.insert });
                break :blk &inserts.items[inserts.items.len - 1];
            };
            // An earlier step with the same text: this one is its fallback.
            if (x.placed or x.there) continue;
            var there = false;
            if (step.unless.len > 0) {
                const res = try line_find(arena, s, step.unless, false);
                if (res.err.len > 0) return fail(
                    arena,
                    "edit_files: step {d} unless: {s}\nNo file was written.",
                    .{ i + 1, res.err },
                );
                there = res.found;
            } else there = try has_line(arena, s, step.insert);
            if (there) {
                x.there = true;
                if (inserted == 0) had = true;
                continue;
            }
            var at: usize = 0;
            var text = step.insert;
            if (step.anchor.len > 0) {
                const res = try line_find(arena, s, step.anchor, step.last);
                if (res.err.len > 0) return fail(
                    arena,
                    "edit_files: step {d} anchor: {s}\nNo file was written.",
                    .{ i + 1, res.err },
                );
                if (!res.found) {
                    x.lost = true;
                    continue;
                }
                at = if (std.mem.findScalarLast(u8, s[0..res.at], '\n')) |nl| nl + 1 else 0;
                if (!step.before) {
                    at = statement_end(s, at) orelse {
                        x.lost = true;
                        continue;
                    };
                    if (at == s.len and s.len > 0 and s[s.len - 1] != '\n') text =
                        try std.mem.concat(arena, u8, &.{ "\n", text });
                }
            }
            s = try std.mem.concat(arena, u8, &.{ s[0..at], text, s[at..] });
            inserted += 1;
            per[i] += 1;
            x.placed = true;
        }
        const lost = for (inserts.items) |item| {
            if (item.lost and !item.placed and !item.there) break true;
        } else false;
        if (lost) {
            try missing.append(arena, path);
            continue;
        }
        if (had) try present.append(arena, path);
        for (per, counts) |n, *count| count.* += n;
        if (crlf) s = try std.mem.replaceOwned(u8, arena, s, "\n", "\r\n");
        if (std.mem.eql(u8, s, original) and replaced == 0) continue;
        var q: usize = 0;
        while (q < s.len and q < original.len and s[q] == original[q]) q += 1;
        const shown = preview_of(s, q);
        try changed.append(
            arena,
            .{
                .path = path,
                .replaced = replaced,
                .inserted = inserted,
                .deleted = deleted,
                .line = shown.line,
                .preview = shown.text,
            },
        );
        try contents.append(arena, s);
        try writes.append(arena, !std.mem.eql(u8, s, original));
        total += replaced;
    }
    const dry = truthy(get(o, "dry"));
    var inserted_all: u32 = 0;
    var deleted_all: u32 = 0;
    for (changed.items) |f| {
        inserted_all += f.inserted;
        deleted_all += f.deleted;
    }
    var w: std.ArrayList(u8) = .empty;
    try w.print(
        arena,
        "{d} replacements, {d} inserts and {d} deleted lines in {d} files",
        .{ total, inserted_all, deleted_all, changed.items.len },
    );
    for (counts, plan, 1..) |n, step, i| {
        if (n > 0) continue;
        var what: []const u8 = "find";
        var text = step.find;
        if (step.insert.len > 0) {
            what = "insert";
            text = std.mem.trimEnd(u8, step.insert, "\n");
        } else if (step.delete.len > 0) {
            what = "delete";
            text = step.delete;
        }
        if (text.len > PREVIEW / 2) text = text[0 .. PREVIEW / 2];
        try w.print(
            arena,
            "\nstep {d} ({s} \"{s}\"): 0 changes in {d} files",
            .{ i, what, text, read_count },
        );
    }
    if (filter and skipped[0] + skipped[1] + skipped[2] > 0) try skipped_line(&w, arena, skipped);
    try paths_line(&w, arena, "no anchor (file not changed)", missing.items);
    try paths_line(&w, arena, "over 1 MiB (file not changed)", big.items);
    try paths_line(&w, arena, "insert already there", present.items);
    for (changed.items[0..@min(changed.items.len, SHOWN)]) |f| {
        try w.print(
            arena,
            "\n{s}: {d} replaced, {d} inserted, {d} deleted (line {d}: {s})",
            .{ f.path, f.replaced, f.inserted, f.deleted, f.line, f.preview },
        );
    }
    if (!expect_ok(get(o, "expect"), total)) {
        return fail(
            arena,
            "edit_files: expected {s} replacements, found {s}\nNo file was written.",
            .{ try text_of(arena, get(o, "expect").?), w.items },
        );
    }
    if (!dry) {
        var names: std.ArrayList([]const u8) = .empty;
        var texts: std.ArrayList([]const u8) = .empty;
        for (changed.items, contents.items, writes.items) |f, content, write| {
            if (!write) continue;
            try names.append(arena, f.path);
            try texts.append(arena, content);
        }
        if (try write_all(
            arena,
            files,
            "edit_files",
            names.items,
            texts.items,
        )) |refused| return refused;
    }
    const text = if (dry) try std.mem.concat(arena, u8, &.{ "dry run: ", w.items }) else w.items;
    const details = try std.json.Stringify.valueAlloc(arena, .{
        .total = total,
        .files = changed.items,
        .missing = missing.items,
        .steps = counts,
        .written = !dry,
        .text = text,
    }, .{});
    return .{ .text = text, .details_json = details };
}

/// "\nlabel: N files: a, b" (nothing when no path).
pub fn paths_line(
    w: *std.ArrayList(u8),
    arena: Allocator,
    label: []const u8,
    paths: []const []const u8,
) Allocator.Error!void {
    if (paths.len == 0) return;
    try w.print(arena, "\n{s}: {d} files: ", .{ label, paths.len });
    for (paths, 0..) |path, i| {
        if (i == SHOWN) {
            try w.appendSlice(arena, ", ...");
            break;
        }
        if (i > 0) try w.appendSlice(arena, ", ");
        try w.appendSlice(arena, path);
    }
}
