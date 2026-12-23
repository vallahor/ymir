//! The shared parts of a script's file edits (unified_edit.zig): comment syntax, text
//! replacement by kind, line steps, previews, path checks and the ordered writes.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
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
/// The most bytes of a file that the caller names in edit{}: the limit of a raw read.
pub const EDIT_BYTES_MAX: usize = 8 << 20;
/// The most bytes of one pattern call (the text, the pattern and the replacement): a file of
/// EDIT_BYTES_MAX, with room for its growth in earlier steps.
pub const TEXT_MAX: usize = EDIT_BYTES_MAX + (1 << 20);
/// An insert anchor's statement spans at most these lines.
pub const STATEMENT_LINES: u32 = 200;
/// The most bytes of a file that one helper value holds (read_json, replace_all); read_all
/// takes up to the raw read limit.
pub const READ_WHOLE_MAX: usize = 1 << 20;

const huge_edit = @import("huge_edit.zig");
pub const unified_edit = @import("unified_edit.zig");
pub const edit = unified_edit.edit;
pub const edit_structured = unified_edit.edit_structured;
pub const EditMode = unified_edit.EditMode;
pub const EditPlan = unified_edit.EditPlan;
pub const UnifiedEditResult = unified_edit.UnifiedEditResult;
pub const EDIT_USAGE = unified_edit.EDIT_USAGE;

pub const Kind = enum(u2) { code, comment, string };
const KIND_NAMES = [_][]const u8{ "code", "comment", "string" };

/// A file read: its exact bytes, or binary (left as it is), or why it cannot be read (`folder`:
/// the path names a folder; `image`: the file is an image).
pub const Read = struct {
    content: []const u8 = "",
    binary: bool = false,
    image: bool = false,
    folder: bool = false,
    /// The size of a file that is too large for `content` (huge_file.zig); `err` is set too.
    huge_bytes: u64 = 0,
    err: []const u8 = "",
};
/// The matches of edit{} in a huge file, with the write that they need.
pub const HugeScan = struct {
    binary: bool = false,
    /// Why there is no count; else `report` and `request` are set.
    err: []const u8 = "",
    report: huge_edit.Report = undefined,
    request: huge_edit.Request = undefined,
};
/// The new content of one file: its text, or the steps that make it from the huge file.
pub const NewContent = union(enum) {
    text: []const u8,
    huge: huge_edit.Request,
};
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
    /// The paths of the call are the rows of a query: a file with no match is no failure.
    searched: bool = false,

    pub const VTable = struct {
        read: *const fn (context: *anyopaque, arena: Allocator, path: []const u8) Failure!Read,
        /// The files that grep{path=folders, glob=globs} searches. `globs` is a comma list;
        /// empty: every file.
        list: *const fn (
            context: *anyopaque,
            arena: Allocator,
            folders: []const []const u8,
            globs: []const u8,
            limit: u32,
        ) Failure!Found,
        /// The files of `list` that hold `text`, a literal of one line; null: not supported.
        list_with: ?*const fn (
            context: *anyopaque,
            arena: Allocator,
            folders: []const []const u8,
            globs: []const u8,
            text: []const u8,
            limit: u32,
        ) Failure!Found = null,
        /// Count the matches of `steps` in a huge file that `read` admitted. Set with `rewrite`
        /// when `read` can give `huge_bytes`.
        scan_huge: ?*const fn (
            context: *anyopaque,
            arena: Allocator,
            path: []const u8,
            steps: []const huge_edit.Step,
            crlf_steps: bool,
        ) Failure!HugeScan = null,
        /// Write a huge file through the counted steps. "": written; else why not.
        rewrite: ?*const fn (
            context: *anyopaque,
            arena: Allocator,
            path: []const u8,
            request: huge_edit.Request,
        ) Failure![]const u8 = null,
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
    pub fn list(
        files: Files,
        arena: Allocator,
        folders: []const []const u8,
        globs: []const u8,
        limit: u32,
    ) Failure!Found {
        return files.vtable.list(files.context, arena, folders, globs, limit);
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
    const ext_lower = lower[0..ext.len];
    std.ascii.lowerString(ext_lower, ext);
    const quoted = try arena.print("\"{s}\"", .{ext_lower});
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
        "the text is {d} bytes, over the {d} MiB of one pattern call: match per line (for l in " ++
            "string.lines(s) do ... end) or on parts",
        .{ n, TEXT_MAX >> 20 },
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
pub fn substitute(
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
                else => |e| return .{
                    .err = try regex_call.describe_with_pattern(arena, e, .{}, pattern),
                },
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
            else => |e| return .{
                .err = try regex_call.describe_with_pattern(arena, e, diagnostics, pattern),
            },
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
        else => |e| return .{
            .err = try regex_call.describe_with_pattern(arena, e, .{}, pattern),
        },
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

/// Writes each file in order. On a failure: the error, the files written and the rest.
pub fn write_all(
    arena: Allocator,
    files: Files,
    name: []const u8,
    paths: []const []const u8,
    contents: []const NewContent,
) Failure!?Outcome {
    assert(paths.len == contents.len);
    for (paths, contents, 0..) |path, content, done| {
        const err = switch (content) {
            .text => |text| try files.write(arena, path, text),
            .huge => |request| try files.vtable.rewrite.?(files.context, arena, path, request),
        };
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

/// An insert's text in one file: placed by a step, already there, or without its anchor.
pub const Insert = struct {
    text: []const u8,
    placed: bool = false,
    there: bool = false,
    lost: bool = false,
};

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
