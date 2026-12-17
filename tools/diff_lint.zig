//! The diff lint: the faults of the zig-lang "Before handoff" list that a token scan finds, on
//! the Zig lines that a lane added.
//!
//!   diff_lint BASE        the lines that `git diff BASE...HEAD` adds to *.zig files
//!   diff_lint --all DIR   every line of the *.zig files under DIR: the counts only
//!
//! A rule has a level. A `fail` hit is a fault in every case. A `review` hit is a candidate: the
//! lane fixes it or names it with the reason in its report. Comments and string contents give
//! no hit, because the scan reads tokens.
//! Exit 0 with no `fail` hit (always in --all mode), 1 with one, 2 on a usage error.
const std = @import("std");
const text_detect = @import("text_detect.zig");
const Tag = std.zig.Token.Tag;

const Level = enum { fail, review };

const Rule = enum {
    /// H1: a line over 100 bytes.
    line_long,
    /// H2, S5: `catch {}`.
    catch_empty,
    /// H2: `anyerror`.
    any_error,
    /// H2, C12: `anytype`.
    any_type,
    /// H2, S4: a `pub fn` with an inferred error set.
    error_set_inferred,
    /// H4, D6: an `eql` call with a string literal, outside `_test.zig` files.
    text_compare,
    /// T3: `orelse unreachable` in a `_test.zig` file.
    orelse_unreachable,
    /// docs/testing.md: `builtin.is_test` or a test-only name (`_for_test`, `_test_only`,
    /// `ForTest`, `TestOnly`) outside `_test.zig` files.
    test_only_seam,
    /// docs/testing.md: a `test "..."` declaration in a source file over `FILE_LINES_MAX` lines;
    /// new tests go in a sibling `_test.zig` file.
    inline_test_large_file,
    /// Decision #343: stub marker in a comment or a stub `@panic(...)` literal.
    todo_stub,
    /// Decision #343: a newly added `SkipZigTest` error in Zig code.
    skipped_test,
    /// Decision #343: a changed `_test.zig` file removed more `testing.expect*` calls than it
    /// added.
    assertion_removed,
    /// Stale codemode API shape in a string literal (`tools.*`, `read{...offset=`, `edit{...old=`,
    /// or JSON edit fixtures with both `\"old\"` and `\"new\"`).
    stale_codemode_api,
    /// A coordination CLI form that no tool takes any more (`subagent steer`,
    /// `subagent activity id=`, `msg send`, `db{name=`) in a string literal of a server source
    /// file; a `_test.zig` file may name one.
    dead_coordination_cli,
    /// Privacy: a hardcoded local user home path (`/Users/<name>/`, `/home/<name>/`, or
    /// `<drive>:\Users\<name>\`) outside synthetic test placeholders.
    local_path_leak,
    /// Lesson 414: Lua `tostring(` in codemode prompts, examples, scripts, or new test snippets.
    lua_tostring,

    fn level(rule: Rule) Level {
        return switch (rule) {
            .line_long,
            .catch_empty,
            .dead_coordination_cli,
            .local_path_leak,
            .lua_tostring,
            => .fail,
            .any_error,
            .any_type,
            .error_set_inferred,
            .text_compare,
            .orelse_unreachable,
            .test_only_seam,
            .inline_test_large_file,
            .todo_stub,
            .skipped_test,
            .assertion_removed,
            .stale_codemode_api,
            => .review,
        };
    }
};

const Hits = std.EnumSet(Rule);
const Counts = std.enums.EnumArray(Rule, u32);

const LINE_BYTES_MAX = 100;
/// The lines of a source file above which a new inline test is a review hit.
const FILE_LINES_MAX = 2000;
/// The bytes of one line that the token scan reads; a longer line is cut there.
const SCAN_BYTES_MAX = 4096;
const DIFF_BYTES_MAX = 64 * 1024 * 1024;
const SOURCE_BYTES_MAX = 16 * 1024 * 1024;
const ENTRY_COUNT_MAX = 200_000;
const GIT_SECONDS_MAX = 120;
/// The bytes of a hit's source line that the report shows.
const SHOWN_BYTES_MAX = 80;

fn scan_line(line: []const u8) Hits {
    var hits: Hits = .empty;
    if (line.len > LINE_BYTES_MAX) hits.insert(.line_long);
    if (has_local_path_leak(line)) hits.insert(.local_path_leak);
    var buffer: [SCAN_BYTES_MAX + 1]u8 = undefined;
    const len = @min(line.len, SCAN_BYTES_MAX);
    @memcpy(buffer[0..len], line[0..len]);
    buffer[len] = 0;
    var tokenizer: std.zig.Tokenizer = .init(buffer[0..len :0]);
    var before: [2]Tag = .{ .invalid, .invalid };
    var before_is_eql = false;
    var before_is_panic = false;
    var public = false;
    var public_function = false;
    var depth: u32 = 0;
    var compare_depth: ?u32 = null;
    var panic_depth: ?u32 = null;
    var prev_end: usize = 0;
    for (0..SCAN_BYTES_MAX + 1) |_| {
        const token = tokenizer.next();
        const gap = buffer[prev_end..token.loc.start];
        if (std.mem.find(u8, gap, "//")) |idx| {
            if (has_todo_marker(gap[idx + 2 ..])) hits.insert(.todo_stub);
        }
        prev_end = token.loc.end;
        const text = buffer[token.loc.start..token.loc.end];
        switch (token.tag) {
            .eof => break,
            .doc_comment, .container_doc_comment => {
                if (has_todo_marker(text)) hits.insert(.todo_stub);
            },
            .keyword_anytype => hits.insert(.any_type),
            .identifier => {
                // `anyerror` is a primitive type name, not a keyword.
                if (std.mem.eql(u8, text, "anyerror")) hits.insert(.any_error);
                if (is_test_only_name(text, before[1])) hits.insert(.test_only_seam);
                if (SKIP_ZIG_TEST_IDENT.has(text)) hits.insert(.skipped_test);
            },
            .keyword_pub => public = true,
            .keyword_fn => public_function = public,
            .bang => if (public_function and before[1] == .r_paren) {
                hits.insert(.error_set_inferred);
            },
            .r_brace => if (before[0] == .keyword_catch and before[1] == .l_brace) {
                hits.insert(.catch_empty);
            },
            .keyword_unreachable => if (before[1] == .keyword_orelse) {
                hits.insert(.orelse_unreachable);
            },
            .l_paren => {
                if (before_is_eql and compare_depth == null) compare_depth = depth;
                if (before_is_panic and panic_depth == null) panic_depth = depth;
                depth += 1;
            },
            .r_paren => {
                depth -|= 1;
                if (compare_depth == depth) compare_depth = null;
                if (panic_depth == depth) panic_depth = null;
            },
            .string_literal => {
                if (compare_depth != null) hits.insert(.text_compare);
                if (panic_depth != null and is_stub_panic_literal(text)) hits.insert(.todo_stub);
                if (before[1] == .keyword_test) hits.insert(.inline_test_large_file);
                if (has_stale_codemode_api(text)) hits.insert(.stale_codemode_api);
                if (has_dead_coordination_cli(text)) hits.insert(.dead_coordination_cli);
                if (has_lua_tostring(text)) hits.insert(.lua_tostring);
            },
            .multiline_string_literal_line => {
                if (has_dead_coordination_cli(text)) hits.insert(.dead_coordination_cli);
                if (has_lua_tostring(text)) hits.insert(.lua_tostring);
            },
            else => {},
        }
        before_is_eql = token.tag == .identifier and std.mem.eql(u8, text, "eql");
        before_is_panic = token.tag == .builtin and PANIC_BUILTIN.has(text);
        before = .{ before[1], token.tag };
    }
    return hits;
}

const SKIP_ZIG_TEST_IDENT = std.StaticStringMap(void).initComptime(.{
    .{ "SkipZigTest", {} },
});
const PANIC_BUILTIN = std.StaticStringMap(void).initComptime(.{
    .{ "@panic", {} },
});
const TESTING_IDENT = std.StaticStringMap(void).initComptime(.{
    .{ "testing", {} },
});

const LEGACY_TOOLS_PREFIXES = [_][]const u8{
    "tools.read{", "tools.edit{",  "tools.write{", "tools.grep{",
    "tools.bash{", "tools.scout{", "tools.query{", "tools.run{",
};

fn has_stale_codemode_api(literal: []const u8) bool {
    for (LEGACY_TOOLS_PREFIXES) |pat| {
        if (std.mem.find(u8, literal, pat) != null) return true;
    }
    if (std.mem.find(u8, literal, "read{") != null and
        std.mem.find(u8, literal, "offset=") != null)
    {
        return true;
    }
    if (std.mem.find(u8, literal, "edit{") != null and
        (std.mem.find(u8, literal, "old=") != null or
            std.mem.find(u8, literal, "near=") != null))
    {
        return true;
    }
    if (std.mem.find(u8, literal, "\\\"old\\\"") != null and
        std.mem.find(u8, literal, "\\\"new\\\"") != null)
    {
        return true;
    }
    return false;
}

/// Coordination CLI forms that no tool takes any more: prose that names one sends a model to a
/// call that fails. `db{{name=` is the form in a format string.
const DEAD_COORDINATION_FORMS = [_][]const u8{
    "subagent steer", "subagent activity id=", "msg send", "db{name=", "db{{name=",
};

/// True when the literal has a dead form that is not a part of a longer word.
fn has_dead_coordination_cli(literal: []const u8) bool {
    for (DEAD_COORDINATION_FORMS) |form| {
        var from: usize = 0;
        while (std.mem.findPos(u8, literal, from, form)) |start| : (from = start + 1) {
            const end = start + form.len;
            const left_ok = start == 0 or !is_word_byte(literal[start - 1]);
            const right_ok = end == literal.len or
                !is_word_byte(form[form.len - 1]) or !is_word_byte(literal[end]);
            if (left_ok and right_ok) return true;
        }
    }
    return false;
}
const LUA_TOSTRING_NEEDLE = "to" ++ "string(";
const NEVER_PREFIX = "never ";

/// True when a Zig string literal holds a Lua `tostring(` call (outside `"never tostring("`).
fn has_lua_tostring(literal: []const u8) bool {
    var from: usize = 0;
    while (std.mem.findPos(u8, literal, from, LUA_TOSTRING_NEEDLE)) |start| : (from = start + 1) {
        const left_ok = start == 0 or !is_word_byte(literal[start - 1]);
        if (!left_ok) continue;
        if (start >= NEVER_PREFIX.len and
            std.ascii.eqlIgnoreCase(literal[start - NEVER_PREFIX.len .. start], NEVER_PREFIX))
        {
            continue;
        }
        return true;
    }
    return false;
}
fn is_word_byte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}
/// Synthetic placeholder usernames allowed in unit tests and docs.
const SAFE_HOME_SEGMENTS = [_][]const u8{
    "a",       "u",       "x",         "me",       "alice",  "alice2",
    "bob",     "dev",     "developer", "user",     "tester", "test",
    "example", "someone", "someuser",  "yourname", ".ymir",  ".ssh",
};

fn is_safe_home_segment(segment: []const u8) bool {
    for (SAFE_HOME_SEGMENTS) |safe| {
        if (std.ascii.eqlIgnoreCase(segment, safe)) return true;
    }
    return false;
}

fn is_home_segment_byte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-' or byte == '.';
}

/// True when `line` holds a hardcoded local user home path with a non-placeholder username.
fn has_local_path_leak(line: []const u8) bool {
    const posix_prefixes = [_][]const u8{ "/Users/", "/home/" };
    for (posix_prefixes) |prefix| {
        if (has_leaked_segment_after(line, prefix, false)) return true;
    }
    const win_prefixes = [_][]const u8{ ":\\\\Users\\\\", ":\\Users\\" };
    for (win_prefixes) |prefix| {
        if (has_leaked_segment_after(line, prefix, true)) return true;
    }
    return false;
}

fn has_leaked_segment_after(line: []const u8, prefix: []const u8, need_drive: bool) bool {
    var from: usize = 0;
    while (std.mem.findPos(u8, line, from, prefix)) |start| : (from = start + 1) {
        if (need_drive) {
            if (start == 0 or !std.ascii.isAlphabetic(line[start - 1])) continue;
        } else {
            if (start > 0 and is_word_byte(line[start - 1])) continue;
        }
        const seg_start = start + prefix.len;
        if (seg_start >= line.len) continue;
        if (!is_home_segment_byte(line[seg_start])) continue;
        var seg_end = seg_start;
        while (seg_end < line.len and is_home_segment_byte(line[seg_end])) : (seg_end += 1) {}
        const segment = line[seg_start..seg_end];
        if (segment.len == 0 or is_safe_home_segment(segment)) continue;
        return true;
    }
    return false;
}

/// True when `comment` contains a standalone uppercase stub marker.
fn has_todo_marker(comment: []const u8) bool {
    const markers = [_][]const u8{ "TODO", "FIXME", "XXX" };
    for (markers) |marker| {
        var pos: usize = 0;
        while (pos < comment.len) {
            const rel = std.mem.find(u8, comment[pos..], marker) orelse break;
            const start = pos + rel;
            const end = start + marker.len;
            const left_ok = start == 0 or !is_word_byte(comment[start - 1]);
            const right_ok = end == comment.len or !is_word_byte(comment[end]);
            if (left_ok and right_ok) return true;
            pos = start + 1;
        }
    }
    return false;
}

fn contains_ascii_icase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    const limit = haystack.len - needle.len;
    while (i <= limit) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

/// True when a `@panic(...)` string literal mentions a stub or unimplemented placeholder.
fn is_stub_panic_literal(literal: []const u8) bool {
    const phrases = [_][]const u8{ "todo", "unimplemented", "not implemented", "stub" };
    for (phrases) |phrase| {
        if (contains_ascii_icase(literal, phrase)) return true;
    }
    return false;
}

/// Counts `testing.expect*(` calls in one Zig line, ignoring comments and string literals.
fn count_testing_expects(line: []const u8) u32 {
    var buffer: [SCAN_BYTES_MAX + 1]u8 = undefined;
    const len = @min(line.len, SCAN_BYTES_MAX);
    @memcpy(buffer[0..len], line[0..len]);
    buffer[len] = 0;
    var tokenizer: std.zig.Tokenizer = .init(buffer[0..len :0]);
    var count: u32 = 0;
    var prev_testing = false;
    var prev_testing_dot = false;
    var prev_testing_expect = false;
    for (0..SCAN_BYTES_MAX + 1) |_| {
        const token = tokenizer.next();
        if (token.tag == .eof) break;
        const text = buffer[token.loc.start..token.loc.end];
        if (token.tag == .l_paren and prev_testing_expect) count += 1;
        const is_expect = prev_testing_dot and
            token.tag == .identifier and
            std.mem.startsWith(u8, text, "expect");
        const is_dot = prev_testing and token.tag == .period;
        const is_testing = token.tag == .identifier and TESTING_IDENT.has(text);
        prev_testing = is_testing;
        prev_testing_dot = is_dot;
        prev_testing_expect = is_expect;
    }
    return count;
}

/// `builtin.is_test` (read as `.is_test`) or a name that marks a test-only seam.
fn is_test_only_name(text: []const u8, before: Tag) bool {
    if (before == .period and std.mem.eql(u8, text, "is_test")) return true;
    if (std.mem.endsWith(u8, text, "_for_test")) return true;
    if (std.mem.endsWith(u8, text, "_test_only")) return true;
    if (std.mem.find(u8, text, "ForTest") != null) return true;
    return std.mem.find(u8, text, "TestOnly") != null;
}

const Report = struct {
    counts: Counts = .initFill(0),
    lines: u32 = 0,

    fn add(
        report: *Report,
        out: ?*std.Io.Writer,
        path: []const u8,
        /// The lines of the whole file; 0 when unknown.
        file_lines: u32,
        number: u32,
        line: []const u8,
    ) std.Io.Writer.Error!void {
        report.lines += 1;
        var found = scan_line(line);
        // A test compares fixture text, and T3 is a rule for test code only.
        const in_test = std.mem.endsWith(u8, path, "_test.zig");
        found.remove(if (in_test) .text_compare else .orelse_unreachable);
        // A test file is the place of test seams and tests.
        if (in_test) found.remove(.test_only_seam);
        if (in_test or file_lines <= FILE_LINES_MAX) found.remove(.inline_test_large_file);
        // A test may name a dead form, and so may a tool that finds one.
        if (in_test or !std.mem.startsWith(u8, path, "server/")) {
            found.remove(.dead_coordination_cli);
        }
        // Only the Lua 5.4 VM core tests standard Lua `tostring()` semantics itself.
        if (std.mem.startsWith(u8, path, "server/src/lua/")) {
            found.remove(.lua_tostring);
        }
        var hits = found.iterator();
        while (hits.next()) |rule| {
            report.counts.getPtr(rule).* += 1;
            const shown = std.mem.trim(u8, line[0..@min(line.len, SHOWN_BYTES_MAX)], " \t");
            if (out) |w| try w.print("{s}:{d}: {t} ({t}): {s}\n", .{
                path, number, rule, rule.level(), shown,
            });
        }
    }

    /// Writes the counts; true when a `fail` rule has a hit.
    fn summary(report: *const Report, out: *std.Io.Writer) std.Io.Writer.Error!bool {
        var totals = std.enums.EnumArray(Level, u32).initFill(0);
        for (std.enums.values(Rule)) |rule| {
            const count = report.counts.get(rule);
            totals.getPtr(rule.level()).* += count;
            if (count != 0) try out.print("{t} ({t}): {d}\n", .{ rule, rule.level(), count });
        }
        try out.print("diff_lint: {d} lines, {d} fail, {d} review\n", .{
            report.lines, totals.get(.fail), totals.get(.review),
        });
        return totals.get(.fail) != 0;
    }
};

fn is_zig(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".zig") and !std.mem.startsWith(u8, path, "zig-pkg/");
}

/// The first new line number of a hunk header `@@ -a,b +c,d @@`.
fn hunk_start(line: []const u8) error{BadDiff}!u32 {
    const at = std.mem.find(u8, line, " +") orelse return error.BadDiff;
    const rest = line[at + 2 ..];
    const end = std.mem.findAny(u8, rest, ", ") orelse return error.BadDiff;
    return std.fmt.parseUnsigned(u32, rest[0..end], 10) catch return error.BadDiff;
}

/// The lines of a file: its newlines, plus one for a last line with no newline.
fn line_count(source: []const u8) u32 {
    const newlines: u32 = @intCast(std.mem.countScalar(u8, source, '\n'));
    const open_end = source.len != 0 and source[source.len - 1] != '\n';
    return newlines + @intFromBool(open_end);
}

/// The lines of the file at `path` under the current folder; 0 for a missing file.
fn file_line_count(gpa: std.mem.Allocator, io: std.Io, path: []const u8) !u32 {
    const source = std.Io.Dir.cwd().readFileAlloc(
        io,
        path,
        gpa,
        .limited(SOURCE_BYTES_MAX),
    ) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => |rest| return rest,
    };
    defer gpa.free(source);
    return line_count(source);
}

/// Where `scan_diff` reads the line counts of the changed files; null gives 0 lines.
const Files = struct { gpa: std.mem.Allocator, io: std.Io };

fn flush_assertion_balance(
    report: *Report,
    out: *std.Io.Writer,
    path: ?[]const u8,
    removed_expects: u32,
    added_expects: u32,
    removed_line: u32,
) std.Io.Writer.Error!void {
    const name = path orelse return;
    if (!is_zig(name) or !std.mem.endsWith(u8, name, "_test.zig")) return;
    if (removed_expects <= added_expects) return;
    report.counts.getPtr(.assertion_removed).* += 1;
    const line_no = if (removed_line > 0) removed_line else 1;
    try out.print(
        "{s}:{d}: assertion_removed (review): removed {d} testing.expect* calls, added {d}\n",
        .{ name, line_no, removed_expects, added_expects },
    );
}

/// Reads a `git diff -U0` text: each added line of a Zig file goes to the report.
fn scan_diff(
    report: *Report,
    out: *std.Io.Writer,
    diff: []const u8,
    files: ?Files,
) !void {
    var path: ?[]const u8 = null;
    var file_lines: u32 = 0;
    var number: u32 = 0;
    var old_header = false;
    var removed_expects: u32 = 0;
    var added_expects: u32 = 0;
    var removed_expect_line: u32 = 0;
    var lines = std.mem.splitScalar(u8, diff, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const header = old_header and std.mem.startsWith(u8, line, "+++ ");
        old_header = std.mem.startsWith(u8, line, "--- ");
        if (header) {
            try flush_assertion_balance(
                report,
                out,
                path,
                removed_expects,
                added_expects,
                removed_expect_line,
            );
            const prefix = "+++ b/";
            path = if (std.mem.startsWith(u8, line, prefix)) line[prefix.len..] else null;
            number = 0;
            file_lines = 0;
            removed_expects = 0;
            added_expects = 0;
            removed_expect_line = 0;
            if (files) |source| if (path) |name| if (is_zig(name)) {
                file_lines = try file_line_count(source.gpa, source.io, name);
            };
        } else if (std.mem.startsWith(u8, line, "@@ ")) {
            number = try hunk_start(line);
        } else if (line.len != 0 and line[0] == '+') {
            if (number == 0) return error.BadDiff;
            if (path) |name| {
                if (is_zig(name)) {
                    try report.add(out, name, file_lines, number, line[1..]);
                    if (std.mem.endsWith(u8, name, "_test.zig")) {
                        added_expects += count_testing_expects(line[1..]);
                    }
                }
            }
            number += 1;
        } else if (!old_header and number > 0 and line.len != 0 and line[0] == '-') {
            if (path) |name| {
                if (is_zig(name) and std.mem.endsWith(u8, name, "_test.zig")) {
                    const removed = count_testing_expects(line[1..]);
                    if (removed > 0) {
                        if (removed_expect_line == 0) removed_expect_line = number;
                        removed_expects += removed;
                    }
                }
            }
        }
    }
    try flush_assertion_balance(
        report,
        out,
        path,
        removed_expects,
        added_expects,
        removed_expect_line,
    );
}

fn git_diff(init: std.process.Init, base: []const u8) ![]u8 {
    const range = try init.arena.allocator().print("{s}...HEAD", .{base});
    const result = try std.process.run(init.gpa, init.io, .{
        .argv = &.{
            "git",             "diff",            "--no-renames", "--no-color", "--no-ext-diff",
            "--src-prefix=a/", "--dst-prefix=b/", "-U0",          range,        "--",
            "*.zig",
        },
        .stdout_limit = .limited(DIFF_BYTES_MAX),
        .stderr_limit = .limited(64 * 1024),
        .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(GIT_SECONDS_MAX) } },
    });
    defer init.gpa.free(result.stderr);
    errdefer init.gpa.free(result.stdout);
    const ok = switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!ok) {
        std.log.err("git diff {s}: {s}", .{ range, std.mem.trimEnd(u8, result.stderr, "\r\n") });
        return error.GitFailed;
    }
    return result.stdout;
}

fn scan_tree(report: *Report, init: std.process.Init, root: []const u8) !void {
    var dir = try std.Io.Dir.cwd().openDir(init.io, root, .{ .iterate = true });
    defer dir.close(init.io);
    var walk = try dir.walk(init.gpa);
    defer walk.deinit(init.io);
    for (0..ENTRY_COUNT_MAX) |_| {
        const entry = try walk.next(init.io) orelse break;
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        const source = try entry.dir.readFileAlloc(
            init.io,
            entry.basename,
            init.gpa,
            .limited(SOURCE_BYTES_MAX),
        );
        defer init.gpa.free(source);
        const file_lines = line_count(source);
        var number: u32 = 1;
        var lines = std.mem.splitScalar(u8, source, '\n');
        while (lines.next()) |line| : (number += 1) {
            const text = std.mem.trimEnd(u8, line, "\r");
            try report.add(null, entry.path, file_lines, number, text);
        }
    } else return error.TooManyEntries;
}

pub fn main(init: std.process.Init) u8 {
    return run(init) catch |err| {
        std.log.err("diff_lint: {t}", .{err});
        return 2;
    };
}

fn run(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    var report: Report = .{};
    var whole_tree = false;
    if (args.len == 3 and std.mem.eql(u8, args[1], "--all")) {
        whole_tree = true;
        try scan_tree(&report, init, args[2]);
    } else if (args.len == 2 and args[1].len != 0 and args[1][0] != '-') {
        const diff = try git_diff(init, args[1]);
        defer init.gpa.free(diff);
        try scan_diff(&report, out, diff, .{ .gpa = init.gpa, .io = init.io });
        const texts = try text_detect.detect_text_changes(
            init.arena.allocator(),
            init.gpa,
            init.io,
            null,
            args[1],
            diff,
        );
        try text_detect.write_texts_section(out, texts);
    } else {
        std.log.err("usage: diff_lint BASE | diff_lint --all DIR", .{});
        return 2;
    }
    const failed = try report.summary(out);
    try out.flush();
    return @intFromBool(failed and !whole_tree);
}

fn expect_hits(line: []const u8, expected: []const Rule) !void {
    try std.testing.expectEqual(Hits.initMany(expected), scan_line(line));
}

test "diff lint: a line over 100 bytes is a hit and a line of 100 bytes is not" {
    const at_limit = "const a = \"" ++ @as([87]u8, @splat('x')) ++ "\";";
    try std.testing.expectEqual(100, at_limit.len);
    try expect_hits(at_limit, &.{});
    try expect_hits(at_limit ++ " ", &.{.line_long});
}

test "diff lint: an empty catch block is a hit and a catch with a body is not" {
    try expect_hits("    file.close(io) catch {};", &.{.catch_empty});
    try expect_hits("    file.close(io) catch |err| return err;", &.{});
    try expect_hits("    run() catch { failed = true; };", &.{});
}

test "diff lint: anytype and anyerror are hits" {
    try expect_hits("fn show(value: anytype) void {", &.{.any_type});
    try expect_hits("    call: *const fn () anyerror!void,", &.{.any_error});
}

test "diff lint: an inferred error set is a hit on a public function only" {
    try expect_hits("pub fn open(io: std.Io) !File {", &.{.error_set_inferred});
    try expect_hits("pub fn open(io: std.Io) OpenError!File {", &.{});
    try expect_hits("fn open(io: std.Io) !File {", &.{});
    try expect_hits("pub fn ready(self: *const T) bool {", &.{});
}

test "diff lint: eql with a string literal is a hit and eql of two values is not" {
    try expect_hits("    if (std.mem.eql(u8, kind, \"subagent\")) return;", &.{.text_compare});
    try expect_hits("    if (std.mem.eql(u8, left, right)) return;", &.{});
    try expect_hits("    if (std.mem.eql(u8, a, b)) log(\"same\");", &.{});
}

test "diff lint: orelse unreachable is a hit and orelse with an error is not" {
    try expect_hits("    const row = map.get(key) orelse unreachable;", &.{.orelse_unreachable});
    try expect_hits("    const row = map.get(key) orelse return error.NoRow;", &.{});
}

test "diff lint: a comment and a string give no token hit" {
    try expect_hits("    // anytype, anyerror and catch {} are named here", &.{});
    try expect_hits("    const text = \"catch {} anytype orelse unreachable\";", &.{});
    try expect_hits("    \\\\pub fn open() !void { x catch {}; }", &.{});
}

const DIFF_SAMPLE =
    \\diff --git a/tools/a.zig b/tools/a.zig
    \\--- a/tools/a.zig
    \\+++ b/tools/a.zig
    \\@@ -11,0 +12,2 @@ fn run() void {
    \\+    const ok = true;
    \\+    close() catch {};
    \\@@ -30 +32 @@
    \\-    old();
    \\+    if (std.mem.eql(u8, kind, "subagent")) return;
    \\diff --git a/docs/a.md b/docs/a.md
    \\--- a/docs/a.md
    \\+++ b/docs/a.md
    \\@@ -1,0 +2 @@
    \\+close() catch {};
    \\diff --git a/zig-pkg/x/y.zig b/zig-pkg/x/y.zig
    \\--- a/zig-pkg/x/y.zig
    \\+++ b/zig-pkg/x/y.zig
    \\@@ -1,0 +2 @@
    \\+close() catch {};
    \\
;

test "diff lint: a diff reports added Zig lines with their new line numbers" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var report: Report = .{};
    try scan_diff(&report, &out.writer, DIFF_SAMPLE, null);
    try std.testing.expectEqualStrings(
        \\tools/a.zig:13: catch_empty (fail): close() catch {};
        \\tools/a.zig:32: text_compare (review): if (std.mem.eql(u8, kind, "subagent")) return;
        \\
    , out.written());
    try std.testing.expectEqual(3, report.lines);
    try std.testing.expectEqual(1, report.counts.get(.catch_empty));
    try std.testing.expectEqual(1, report.counts.get(.text_compare));
    try std.testing.expect(try report.summary(&out.writer));
}

test "diff lint: a test file keeps its text compares and source code keeps its unreachable" {
    const lines = [_][]const u8{
        "    if (std.mem.eql(u8, name, \"bash\")) return;",
        "    const row = map.get(key) orelse unreachable;",
    };
    var in_test: Report = .{};
    var in_source: Report = .{};
    for (lines) |line| {
        try in_test.add(null, "ui/app/a_test.zig", 0, 1, line);
        try in_source.add(null, "ui/app/a.zig", 0, 1, line);
    }
    try std.testing.expectEqual(0, in_test.counts.get(.text_compare));
    try std.testing.expectEqual(1, in_test.counts.get(.orelse_unreachable));
    try std.testing.expectEqual(1, in_source.counts.get(.text_compare));
    try std.testing.expectEqual(0, in_source.counts.get(.orelse_unreachable));
}

test "diff lint: a diff with review hits only does not fail" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var report: Report = .{};
    try scan_diff(&report, &out.writer,
        \\--- a/tools/a.zig
        \\+++ b/tools/a.zig
        \\@@ -1,0 +2 @@
        \\+fn show(value: anytype) void {}
        \\
    , null);
    try std.testing.expect(!try report.summary(&out.writer));
}

test "diff lint: an added line with no hunk header is a bad diff" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var report: Report = .{};
    try std.testing.expectError(error.BadDiff, scan_diff(&report, &out.writer,
        \\--- a/tools/a.zig
        \\+++ b/tools/a.zig
        \\+const a = 1;
        \\
    , null));
    try std.testing.expectError(error.BadDiff, hunk_start("@@ -1 @@"));
}

test "diff lint: test seams and inline tests in large source files are review hits" {
    const big = FILE_LINES_MAX + 1;
    const seams = [_][]const u8{
        "    if (builtin.is_test) return;",
        "pub fn reset_for_test(a: *A) void {",
        "    hook_test_only: u32 = 0,",
        "const HooksForTest = struct {};",
        "const TestOnlyClock = struct {};",
    };
    for (seams) |line| {
        try expect_count("a.zig", 10, line, .test_only_seam, 1);
        try expect_count("a_test.zig", 10, line, .test_only_seam, 0);
    }
    try expect_count("a.zig", 10, "    const is_test = true;", .test_only_seam, 0);
    try expect_count("a.zig", 10, "    run(a); // builtin.is_test", .test_only_seam, 0);
    const inline_test = "test \"a: one\" {";
    try expect_count("a.zig", big, inline_test, .inline_test_large_file, 1);
    try expect_count("a.zig", FILE_LINES_MAX, inline_test, .inline_test_large_file, 0);
    try expect_count("a_test.zig", big, inline_test, .inline_test_large_file, 0);
    try expect_count("a.zig", big, "    const name = \"test\";", .inline_test_large_file, 0);
    try std.testing.expectEqual(.review, Rule.test_only_seam.level());
    try std.testing.expectEqual(.review, Rule.inline_test_large_file.level());
}

fn expect_count(path: []const u8, file_lines: u32, line: []const u8, rule: Rule, count: u32) !void {
    var report: Report = .{};
    try report.add(null, path, file_lines, 1, line);
    std.testing.expectEqual(count, report.counts.get(rule)) catch |err| {
        std.debug.print("{s} ({d} lines): {s}\n", .{ path, file_lines, line });
        return err;
    };
}

test "diff lint: line_count counts a last line with no newline" {
    try std.testing.expectEqual(0, line_count(""));
    try std.testing.expectEqual(1, line_count("a"));
    try std.testing.expectEqual(2, line_count("a\nb\n"));
    try std.testing.expectEqual(2, line_count("a\nb"));
}

fn fixture_git(
    gpa: std.mem.Allocator,
    io: std.Io,
    repo: []const u8,
    argv: []const []const u8,
) ![]u8 {
    return text_detect.run_git_in(gpa, io, repo, argv, text_detect.DIFF_BYTES_MAX);
}

test "diff lint: texts section lists changed refusal literals with golden status" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try std.fs.path.join(arena, &.{ ".zig-cache", "tmp", &tmp.sub_path, "repo" });
    const src_dir = try std.fs.path.join(arena, &.{ repo, "server", "src", "subagent" });
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, src_dir);

    gpa.free(try fixture_git(gpa, io, repo, &.{ "git", "init", "-b", "main" }));
    gpa.free(try fixture_git(gpa, io, repo, &.{ "git", "config", "user.name", "Test" }));
    gpa.free(try fixture_git(gpa, io, repo, &.{ "git", "config", "user.email", "t@e.com" }));

    const tools_path = try std.fs.path.join(arena, &.{ src_dir, "tools.zig" });
    const test_path = try std.fs.path.join(arena, &.{ src_dir, "tools_test.zig" });
    try cwd.writeFile(io, .{
        .sub_path = tools_path,
        .data =
        \\const std = @import("std");
        \\pub const MSG_A = "subagent requires a valid task";
        \\pub const MSG_B = "subagent cannot cancel finished run";
        \\pub const MSG_C = "internal debug trace message";
        \\pub const SHORT = "hi";
        \\pub const FMT = "{s}: {d}\n";
        \\test "inline test block" {
        \\    const ignored = "test block literal should be skipped";
        \\    _ = ignored;
        \\}
        \\
        ,
    });
    try cwd.writeFile(io, .{
        .sub_path = test_path,
        .data =
        \\const std = @import("std");
        \\test "subagents: refusals match golden" {
        \\    const a = "subagent requires a valid task";
        \\    const b = "subagent cannot cancel finished run";
        \\    try std.testing.expect(a.len > 0 and b.len > 0);
        \\}
        \\
        ,
    });
    gpa.free(try fixture_git(gpa, io, repo, &.{ "git", "add", "." }));
    gpa.free(try fixture_git(gpa, io, repo, &.{ "git", "commit", "-m", "base" }));

    // Branch commit: update MSG_A + its golden, update MSG_B without updating golden,
    // update MSG_C (no golden), plus short/format/@import/test-block changes to skip.
    try cwd.writeFile(io, .{
        .sub_path = tools_path,
        .data =
        \\const std = @import("std");
        \\const other = @import("../other/mod.zig");
        \\pub const MSG_A = "subagent requires a nonempty task";
        \\pub const MSG_B = "subagent cannot cancel an ended run";
        \\pub const MSG_C = "internal debug log message";
        \\pub const SHORT = "bye";
        \\pub const FMT = "{d} -> {s}\n";
        \\test "inline test block" {
        \\    const ignored = "changed test block literal is skipped";
        \\    _ = ignored;
        \\}
        \\
        ,
    });
    try cwd.writeFile(io, .{
        .sub_path = test_path,
        .data =
        \\const std = @import("std");
        \\test "subagents: refusals match golden" {
        \\    const a = "subagent requires a nonempty task";
        \\    const b = "subagent cannot cancel finished run";
        \\    try std.testing.expect(a.len > 0 and b.len > 0);
        \\}
        \\
        ,
    });
    gpa.free(try fixture_git(gpa, io, repo, &.{ "git", "add", "." }));
    gpa.free(try fixture_git(gpa, io, repo, &.{ "git", "commit", "-m", "change refusals" }));

    const diff = try fixture_git(gpa, io, repo, &.{
        "git",             "diff",            "--no-renames", "--no-color",    "--no-ext-diff",
        "--src-prefix=a/", "--dst-prefix=b/", "-U0",          "main~1...HEAD", "--",
        "*.zig",
    });
    defer gpa.free(diff);

    const report = try text_detect.detect_text_changes(arena, gpa, io, repo, "main~1", diff);
    var out: std.Io.Writer.Allocating = .init(arena);
    try text_detect.write_texts_section(&out.writer, report);

    try std.testing.expectEqual(@as(usize, 3), report.items.len);
    const Status = text_detect.GoldenStatus;
    try std.testing.expectEqual(Status.golden_updated, report.items[0].status);
    try std.testing.expectEqual(Status.golden_not_updated, report.items[1].status);
    try std.testing.expectEqual(Status.no_golden, report.items[2].status);
    try std.testing.expect(std.mem.find(u8, out.written(), "texts:\n") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "golden updated") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "golden not updated") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "no golden") != null);
}

test "diff lint: literal display cuts at LITERAL_BYTES_MAX and skips format-only" {
    const alloc = std.testing.allocator;
    const long_lit: [text_detect.LITERAL_BYTES_MAX + 25]u8 = @splat('a');
    const shown = try text_detect.format_literal_display(alloc, &long_lit);
    defer alloc.free(shown);
    try std.testing.expectEqual(text_detect.LITERAL_BYTES_MAX, shown.len);
    try std.testing.expect(std.mem.endsWith(u8, shown, text_detect.TRUNC_MARKER));

    try std.testing.expect(text_detect.is_format_only("{s}"));
    try std.testing.expect(text_detect.is_format_only("\n"));
    try std.testing.expect(text_detect.is_format_only("{s}: {d} -> {s}\n"));
    try std.testing.expect(!text_detect.is_format_only("error: {s}"));
}

test "diff lint: removed-only and added-only literals and missing new golden are reported" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try std.fs.path.join(arena, &.{ ".zig-cache", "tmp", &tmp.sub_path, "repo" });
    const src_dir = try std.fs.path.join(arena, &.{ repo, "server", "src", "runner" });
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, src_dir);

    gpa.free(try fixture_git(gpa, io, repo, &.{ "git", "init", "-b", "main" }));
    gpa.free(try fixture_git(gpa, io, repo, &.{ "git", "config", "user.name", "Test" }));
    gpa.free(try fixture_git(gpa, io, repo, &.{ "git", "config", "user.email", "t@e.com" }));

    const mod_path = try std.fs.path.join(arena, &.{ src_dir, "mod.zig" });
    const test_path = try std.fs.path.join(arena, &.{ src_dir, "mod_test.zig" });
    try cwd.writeFile(io, .{
        .sub_path = mod_path,
        .data =
        \\pub const ONLY_REMOVED = "old removed refusal text";
        \\pub const CHANGED = "old refusal with removed golden";
        \\
        ,
    });
    try cwd.writeFile(io, .{
        .sub_path = test_path,
        .data =
        \\test "runner: golden" {
        \\    const a = "old refusal with removed golden";
        \\    _ = a;
        \\}
        \\
        ,
    });
    gpa.free(try fixture_git(gpa, io, repo, &.{ "git", "add", "." }));
    gpa.free(try fixture_git(gpa, io, repo, &.{ "git", "commit", "-m", "base" }));

    try cwd.writeFile(io, .{
        .sub_path = mod_path,
        .data =
        \\pub const CHANGED = "new refusal missing from tests";
        \\pub const ONLY_ADDED = "brand new added refusal text";
        \\
        ,
    });
    // Old golden removed, but new text is in NO test -> golden_not_updated.
    try cwd.writeFile(io, .{
        .sub_path = test_path,
        .data =
        \\test "runner: golden" {
        \\    const a = "unrelated string value";
        \\    _ = a;
        \\}
        \\
        ,
    });
    gpa.free(try fixture_git(gpa, io, repo, &.{ "git", "add", "." }));
    gpa.free(try fixture_git(gpa, io, repo, &.{ "git", "commit", "-m", "update" }));

    const diff = try fixture_git(gpa, io, repo, &.{
        "git",             "diff",            "--no-renames", "--no-color",    "--no-ext-diff",
        "--src-prefix=a/", "--dst-prefix=b/", "-U0",          "main~1...HEAD", "--",
        "*.zig",
    });
    defer gpa.free(diff);

    const report = try text_detect.detect_text_changes(arena, gpa, io, repo, "main~1", diff);
    try std.testing.expectEqual(@as(usize, 2), report.items.len);
    // Hunk has 2 removed and 2 added -> paired by order:
    // pair 0: ONLY_REMOVED -> CHANGED (no_golden)
    // pair 1: CHANGED -> ONLY_ADDED (old golden gone, new missing -> golden_not_updated)
    const Status = text_detect.GoldenStatus;
    try std.testing.expectEqual(Status.no_golden, report.items[0].status);
    try std.testing.expectEqual(Status.golden_not_updated, report.items[1].status);
}

test "diff lint: -U0 skips test block and test-only const literals" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try std.fs.path.join(arena, &.{ ".zig-cache", "tmp", &tmp.sub_path, "repo" });
    const src_dir = try std.fs.path.join(arena, &.{ repo, "server", "src", "runner" });
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, src_dir);

    gpa.free(try fixture_git(gpa, io, repo, &.{ "git", "init", "-b", "main" }));
    gpa.free(try fixture_git(gpa, io, repo, &.{ "git", "config", "user.name", "Test" }));
    gpa.free(try fixture_git(gpa, io, repo, &.{ "git", "config", "user.email", "t@e.com" }));

    const file_path = try std.fs.path.join(arena, &.{ src_dir, "proc.zig" });
    try cwd.writeFile(io, .{
        .sub_path = file_path,
        .data =
        \\pub fn status_line() []const u8 {
        \\    return "subagent status line unchanged";
        \\}
        \\
        \\test "runner proc: brace in string, char, and comment" {
        \\    // } comment brace must not end the test block
        \\    const s = "} string brace must not end the test block";
        \\    const c: u8 = '}';
        \\    _ = s;
        \\    _ = c;
        \\    const want = "old test block expectation text";
        \\    _ = want;
        \\}
        \\
        \\const TEST_ONLY_NEXT =
        \\    "Next: fix the provider (login, quota, network), then subagent resume\n\n";
        \\
        \\test "runner proc: uses test-only const" {
        \\    const got = TEST_ONLY_NEXT;
        \\    _ = got;
        \\}
        \\
        ,
    });
    gpa.free(try fixture_git(gpa, io, repo, &.{ "git", "add", "." }));
    gpa.free(try fixture_git(gpa, io, repo, &.{ "git", "commit", "-m", "base" }));

    try cwd.writeFile(io, .{
        .sub_path = file_path,
        .data =
        \\pub fn status_line() []const u8 {
        \\    return "subagent status line unchanged";
        \\}
        \\
        \\test "runner proc: brace in string, char, and comment" {
        \\    // } comment brace must not end the test block
        \\    const s = "} string brace must not end the test block";
        \\    const c: u8 = '}';
        \\    _ = s;
        \\    _ = c;
        \\    const want = "new test block expectation text";
        \\    _ = want;
        \\}
        \\
        \\const TEST_ONLY_NEXT =
        \\    "Next: resume it: subagent{action=\"resume\", id=\"yw_provider\"}\n\n";
        \\
        \\test "runner proc: uses test-only const" {
        \\    const got = TEST_ONLY_NEXT;
        \\    _ = got;
        \\}
        \\
        ,
    });
    gpa.free(try fixture_git(gpa, io, repo, &.{ "git", "add", "." }));
    gpa.free(try fixture_git(gpa, io, repo, &.{ "git", "commit", "-m", "update test literals" }));

    const diff = try fixture_git(gpa, io, repo, &.{
        "git",             "diff",            "--no-renames", "--no-color",    "--no-ext-diff",
        "--src-prefix=a/", "--dst-prefix=b/", "-U0",          "main~1...HEAD", "--",
        "*.zig",
    });
    defer gpa.free(diff);

    const report = try text_detect.detect_text_changes(arena, gpa, io, repo, "main~1", diff);
    try std.testing.expectEqual(@as(usize, 0), report.items.len);
}

test "diff lint: golden inside test block of same file marks added literal updated" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try std.fs.path.join(arena, &.{ ".zig-cache", "tmp", &tmp.sub_path, "repo" });
    const src_dir = try std.fs.path.join(arena, &.{ repo, "server", "src", "subagent" });
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, src_dir);

    gpa.free(try fixture_git(gpa, io, repo, &.{ "git", "init", "-b", "main" }));
    gpa.free(try fixture_git(gpa, io, repo, &.{ "git", "config", "user.name", "Test" }));
    gpa.free(try fixture_git(gpa, io, repo, &.{ "git", "config", "user.email", "t@e.com" }));

    const file_path = try std.fs.path.join(arena, &.{ src_dir, "scheduler.zig" });
    try cwd.writeFile(io, .{
        .sub_path = file_path,
        .data =
        \\pub fn next_hint() []const u8 {
        \\    return "default subagent resume hint";
        \\}
        \\
        ,
    });
    gpa.free(try fixture_git(gpa, io, repo, &.{ "git", "add", "." }));
    gpa.free(try fixture_git(gpa, io, repo, &.{ "git", "commit", "-m", "base" }));

    try cwd.writeFile(io, .{
        .sub_path = file_path,
        .data =
        \\pub fn next_hint(quota: bool) []const u8 {
        \\    if (quota) return "wait for the quota reset, then subagent resume";
        \\    return "untested new scheduler fallback text";
        \\}
        \\
        \\test "subagents scheduler: child end mail names deterministic next step" {
        \\    const want = "wait for the quota reset, then subagent resume";
        \\    _ = want;
        \\}
        \\
        ,
    });
    gpa.free(try fixture_git(gpa, io, repo, &.{ "git", "add", "." }));
    gpa.free(try fixture_git(gpa, io, repo, &.{ "git", "commit", "-m", "add next hints" }));

    const diff = try fixture_git(gpa, io, repo, &.{
        "git",             "diff",            "--no-renames", "--no-color",    "--no-ext-diff",
        "--src-prefix=a/", "--dst-prefix=b/", "-U0",          "main~1...HEAD", "--",
        "*.zig",
    });
    defer gpa.free(diff);

    const report = try text_detect.detect_text_changes(arena, gpa, io, repo, "main~1", diff);
    const Status = text_detect.GoldenStatus;
    try std.testing.expectEqual(@as(usize, 2), report.items.len);
    var saw_quota = false;
    var saw_untested = false;
    for (report.items) |item| {
        const raw = item.raw_new orelse continue;
        if (std.mem.eql(u8, raw, "wait for the quota reset, then subagent resume")) {
            try std.testing.expectEqual(Status.golden_updated, item.status);
            saw_quota = true;
        } else if (std.mem.eql(u8, raw, "untested new scheduler fallback text")) {
            try std.testing.expectEqual(Status.no_golden, item.status);
            saw_untested = true;
        }
    }
    try std.testing.expect(saw_quota and saw_untested);
}

test "diff lint: format literal golden matches fixed parts in order on one line" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try std.fs.path.join(arena, &.{ ".zig-cache", "tmp", &tmp.sub_path, "repo" });
    const src_dir = try std.fs.path.join(arena, &.{ repo, "server", "src", "runner" });
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, src_dir);

    gpa.free(try fixture_git(gpa, io, repo, &.{ "git", "init", "-b", "main" }));
    gpa.free(try fixture_git(gpa, io, repo, &.{ "git", "config", "user.name", "Test" }));
    gpa.free(try fixture_git(gpa, io, repo, &.{ "git", "config", "user.email", "t@e.com" }));

    const file_path = try std.fs.path.join(arena, &.{ src_dir, "coord.zig" });
    try cwd.writeFile(io, .{
        .sub_path = file_path,
        .data =
        \\pub fn noop() void {}
        \\
        ,
    });
    gpa.free(try fixture_git(gpa, io, repo, &.{ "git", "add", "." }));
    gpa.free(try fixture_git(gpa, io, repo, &.{ "git", "commit", "-m", "base" }));

    try cwd.writeFile(io, .{
        .sub_path = file_path,
        .data =
        \\pub const CAUSE_FMT = " · cause {t}";
        \\pub const RESUME_FMT = "\nNext: resume it: subagent{{action=\"resume\", id=\"{s}\"}}";
        \\pub const ORDER_OK = "subagent {s} stopped after {d} retries";
        \\pub const ORDER_BAD = "subagent {s} halted before {d} timeouts";
        \\
        \\test "runner coord: format goldens" {
        \\    const a = " · cause overload";
        \\    const b = "Next: resume it: subagent{action=\"resume\", id=\"yw_r\"}\n\n";
        \\    const c = "subagent yw_1 stopped after 3 retries";
        \\    const d = " timeouts halted before ";
        \\    _ = .{ a, b, c, d };
        \\}
        \\
        ,
    });
    gpa.free(try fixture_git(gpa, io, repo, &.{ "git", "add", "." }));
    gpa.free(try fixture_git(gpa, io, repo, &.{ "git", "commit", "-m", "add format literals" }));

    const diff = try fixture_git(gpa, io, repo, &.{
        "git",             "diff",            "--no-renames", "--no-color",    "--no-ext-diff",
        "--src-prefix=a/", "--dst-prefix=b/", "-U0",          "main~1...HEAD", "--",
        "*.zig",
    });
    defer gpa.free(diff);

    const report = try text_detect.detect_text_changes(arena, gpa, io, repo, "main~1", diff);
    const Status = text_detect.GoldenStatus;
    try std.testing.expectEqual(@as(usize, 4), report.items.len);
    try std.testing.expectEqual(Status.golden_updated, report.items[0].status);
    try std.testing.expectEqual(Status.golden_updated, report.items[1].status);
    try std.testing.expectEqual(Status.golden_updated, report.items[2].status);
    try std.testing.expectEqual(Status.no_golden, report.items[3].status);
}

test "diff lint: todo_stub flags comment markers and stub panics only" {
    try expect_hits("    // TODO: finish parsing", &.{.todo_stub});
    try expect_hits("    /// FIXME handle empty slice", &.{.todo_stub});
    try expect_hits("    //! XXX temporary shortcut", &.{.todo_stub});
    try expect_hits("    const x = 1; // TODO(acme)", &.{.todo_stub});
    try expect_hits("    @panic(\"TODO: wire handler\");", &.{.todo_stub});
    try expect_hits("    @panic(\"Unimplemented branch\");", &.{.todo_stub});
    try expect_hits("    @panic(\"not implemented yet\");", &.{.todo_stub});
    try expect_hits("    @panic(\"stub response\");", &.{.todo_stub});

    try expect_hits("    const tag = \"TODO\";", &.{});
    try expect_hits("    const note = \"// FIXME inside string\";", &.{});
    try expect_hits("    \\\\TODO inside multiline string", &.{});
    try expect_hits("    @panic(\"buffer capacity exceeded\");", &.{});
    try expect_hits("    // photodox documentation note", &.{});
    try std.testing.expectEqual(.review, Rule.todo_stub.level());
}

test "diff lint: skipped_test flags added SkipZigTest identifiers only" {
    try expect_hits("    return error.SkipZigTest;", &.{.skipped_test});
    try expect_hits("    if (skip) return error.SkipZigTest;", &.{.skipped_test});

    try expect_hits("    // return error.SkipZigTest;", &.{});
    try expect_hits("    const msg = \"error.SkipZigTest\";", &.{});
    try expect_hits("    return error.NotFound;", &.{});
    try std.testing.expectEqual(.review, Rule.skipped_test.level());
}

test "diff lint: assertion_removed flags net assertion loss in _test.zig files only" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var weakened: Report = .{};
    try scan_diff(&weakened, &out.writer,
        \\diff --git a/server/src/widget_test.zig b/server/src/widget_test.zig
        \\--- a/server/src/widget_test.zig
        \\+++ b/server/src/widget_test.zig
        \\@@ -10,2 +10,1 @@
        \\-    try testing.expect(ok);
        \\-    try std.testing.expectEqualStrings("a", got);
        \\+    try testing.expect(ok);
        \\
    , null);
    try std.testing.expectEqual(1, weakened.counts.get(.assertion_removed));
    try std.testing.expect(!try weakened.summary(&out.writer));
    try std.testing.expect(std.mem.find(
        u8,
        out.written(),
        "server/src/widget_test.zig:10: assertion_removed (review): removed 2",
    ) != null);

    var strengthened: Report = .{};
    var out_ok: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out_ok.deinit();
    try scan_diff(&strengthened, &out_ok.writer,
        \\diff --git a/server/src/widget_test.zig b/server/src/widget_test.zig
        \\--- a/server/src/widget_test.zig
        \\+++ b/server/src/widget_test.zig
        \\@@ -10,1 +10,2 @@
        \\-    try testing.expect(ok);
        \\+    try testing.expectEqual(1, count);
        \\+    try testing.expectEqual(true, ok);
        \\diff --git a/server/src/widget.zig b/server/src/widget.zig
        \\--- a/server/src/widget.zig
        \\+++ b/server/src/widget.zig
        \\@@ -20,1 +20,0 @@
        \\-    try testing.expect(ok);
        \\diff --git a/server/src/comment_test.zig b/server/src/comment_test.zig
        \\--- a/server/src/comment_test.zig
        \\+++ b/server/src/comment_test.zig
        \\@@ -5,1 +5,0 @@
        \\-    // try testing.expect(ok);
        \\
    , null);
    try std.testing.expectEqual(0, strengthened.counts.get(.assertion_removed));
    try std.testing.expectEqual(.review, Rule.assertion_removed.level());
}

test "diff lint: stale_codemode_api flags legacy codemode call shapes in literals" {
    try expect_hits(
        "    const a = \"{\\\"path\\\":\\\"a.zig\\\",\\\"old\\\":\\\"a\\\"," ++
            "\\\"new\\\":\\\"b\\\"}\";",
        &.{.stale_codemode_api},
    );
    try expect_hits(
        "    const h = \"hint: read{path=\\\"a.zig\\\", offset=1, limit=50}\";",
        &.{.stale_codemode_api},
    );
    try expect_hits(
        "    const e = \"edit{path=\\\"a.zig\\\", old=\\\"x\\\", new=\\\"y\\\"}\";",
        &.{.stale_codemode_api},
    );
    try expect_hits(
        "    const t = \"tools.read{path=\\\"a.zig\\\"}\";",
        &.{.stale_codemode_api},
    );
    // Current positional/range shapes and query{offset=} stay clean.
    try expect_hits(
        "    const ok1 = \"{\\\"path\\\":\\\"a.zig\\\",\\\"lines\\\":[1,1]," ++
            "\\\"replace\\\":\\\"b\\\"}\";",
        &.{},
    );
    try expect_hits(
        "    const ok2 = \"hint: read{path=\\\"a.zig\\\", lines={1, 50}}\";",
        &.{},
    );
    try expect_hits(
        "    const ok3 = \"query{from=\\\"files\\\", limit=20, offset=0}\";",
        &.{},
    );
    try std.testing.expectEqual(.review, Rule.stale_codemode_api.level());
}

test "diff lint: dead_coordination_cli fails on a dead CLI form in a server source literal" {
    try expect_hits(
        "    const a = \"Next step: subagent steer id=w1\";",
        &.{.dead_coordination_cli},
    );
    try expect_hits(
        "        \\\\  subagent activity id=w1 shows the last calls",
        &.{.dead_coordination_cli},
    );
    try expect_hits("    const c = \"use msg send, then wait\";", &.{.dead_coordination_cli});
    try expect_hits("    const d = \"db{name=\\\"planner\\\"}\";", &.{.dead_coordination_cli});
    try expect_hits("    const e = \"db{{name=\\\"{s}\\\"}}\";", &.{.dead_coordination_cli});
    // A comment, a longer word and the calls that tools take stay clean.
    try expect_hits("    // msg send and subagent steer are gone", &.{});
    try expect_hits("    const f = \"the msg sender; subagent steering; mydb{name=1}\";", &.{});
    try expect_hits("    const g = \"msg{to=\\\"parent\\\", text=\\\"done\\\"}\";", &.{});
    try std.testing.expectEqual(.fail, Rule.dead_coordination_cli.level());

    // Only a server source file that is not a test file gives the hit.
    var report: Report = .{};
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try scan_diff(&report, &out.writer,
        \\diff --git a/server/src/prompts/topics.zig b/server/src/prompts/topics.zig
        \\--- a/server/src/prompts/topics.zig
        \\+++ b/server/src/prompts/topics.zig
        \\@@ -10,0 +11,1 @@
        \\+    const hint = "msg send to=parent";
        \\diff --git a/server/src/prompts/topics_test.zig b/server/src/prompts/topics_test.zig
        \\--- a/server/src/prompts/topics_test.zig
        \\+++ b/server/src/prompts/topics_test.zig
        \\@@ -10,0 +11,1 @@
        \\+    const hint = "msg send to=parent";
        \\diff --git a/tools/widget.zig b/tools/widget.zig
        \\--- a/tools/widget.zig
        \\+++ b/tools/widget.zig
        \\@@ -10,0 +11,1 @@
        \\+    const hint = "msg send to=parent";
        \\
    , null);
    try std.testing.expectEqual(1, report.counts.get(.dead_coordination_cli));
    try std.testing.expectEqualStrings(
        "server/src/prompts/topics.zig:11: dead_coordination_cli (fail): " ++
            "const hint = \"msg send to=parent\";\n",
        out.written(),
    );
}
test "diff lint: local_path_leak fails on hardcoded user home paths" {
    try expect_hits(
        "    const dump = \"/Users" ++ "/jdoe/projects/app/.ymir/local/runs/r1/out.txt\";",
        &.{.local_path_leak},
    );
    try expect_hits(
        "    const home = \"/home" ++ "/jdoe/work/file.zig\";",
        &.{.local_path_leak},
    );
    try expect_hits(
        "    const win = \"C:\\\\" ++ "Users\\\\jdoe\\\\repo\\\\a.zig\";",
        &.{.local_path_leak},
    );
    try expect_hits(
        "    // debug path: /Users" ++ "/jdoe/tmp/dump.txt",
        &.{.local_path_leak},
    );
    // Synthetic test placeholders and format/env templates stay clean.
    try expect_hits("    const cwd = \"/Users/dev/project\";", &.{});
    try expect_hits("    const test_home = \"/home/u/repo\";", &.{});
    try expect_hits("    const win_ok = \"C:\\\\Users\\\\alice\\\\repo\";", &.{});
    try expect_hits("    const fmt_ok = \"/Users/{s}/project\";", &.{});
    try expect_hits("    const env_ok = \"/home/$USER/project\";", &.{});
    try std.testing.expectEqual(.fail, Rule.local_path_leak.level());
}
test "diff lint: lua_tostring fails on newly added Lua tostring calls in string literals" {
    try expect_hits("    const s = \"return " ++ LUA_TOSTRING_NEEDLE ++ "x)\";", &.{.lua_tostring});
    try expect_hits("        \\\\text(" ++ LUA_TOSTRING_NEEDLE ++ "n))", &.{.lua_tostring});
    // Zig function calls, prohibition prose, and comments stay clean.
    try expect_hits("    const s = try " ++ LUA_TOSTRING_NEEDLE ++ "ev, val);", &.{});
    try expect_hits("    const p = \"never " ++ LUA_TOSTRING_NEEDLE ++ ")\";", &.{});
    try expect_hits("    const p2 = \"never " ++ LUA_TOSTRING_NEEDLE ++ "x)\";", &.{});
    try expect_hits("    // do not call " ++ LUA_TOSTRING_NEEDLE ++ "x)", &.{});
    try std.testing.expectEqual(.fail, Rule.lua_tostring.level());

    var report: Report = .{};
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try scan_diff(&report, &out.writer, "diff --git a/server/src/codemode/foo_test.zig " ++
        "b/server/src/codemode/foo_test.zig\n" ++
        "--- a/server/src/codemode/foo_test.zig\n" ++
        "+++ b/server/src/codemode/foo_test.zig\n" ++
        "@@ -1,0 +2,1 @@\n" ++
        "+    const code = \"return " ++ LUA_TOSTRING_NEEDLE ++ "1)\";\n" ++
        "diff --git a/server/src/lua/lib_test.zig b/server/src/lua/lib_test.zig\n" ++
        "--- a/server/src/lua/lib_test.zig\n" ++
        "+++ b/server/src/lua/lib_test.zig\n" ++
        "@@ -1,0 +2,1 @@\n" ++
        "+    const code = \"return " ++ LUA_TOSTRING_NEEDLE ++ "1)\";\n", null);
    try std.testing.expectEqual(1, report.counts.get(.lua_tostring));
    try std.testing.expect(std.mem.find(u8, out.written(), "foo_test.zig:2: lua_tostring") != null);
}
