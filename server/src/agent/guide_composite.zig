//! The composites of the guide line: at five signals a filled snippet of a recurring sequence
//! replaces the phase line's "Next ..." part, at most once per signal key:
//!   C1 a compile check failed: mark{}, the fix, the same check, the tests only if it passes; on
//!      a failure the failing lines and revert(m)
//!   C2 a test failed with a frame outside its file: read the assertion, the code under test,
//!      grep the asserted name
//!   C4 a test failed again after a fix in the same file at another line: each try with that
//!      test, revert(m) between
//!   C7 a compile check passed after a change: the named tests, then the changed packages; once
//!      per session, and only when no edit is pending
//!   C9 every changed file is a test file and no tests ran: red with expect="fail", the fix, green
//! C1 and C4 need mark{} and revert(m): without them (`Options.revert` false) they stay off and
//! the loose line shows.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Value = std.json.Value;
const phase_module = @import("guide_phase.zig");
const State = phase_module.State;
const quote = phase_module.quote;
const test_file = @import("guide.zig").test_file;

pub const Composite = enum {
    /// A compile check failed.
    c1,
    /// A test failed with a frame outside the test file.
    c2,
    /// A test failed again after a fix, in the same file at another line.
    c4,
    /// A compile check passed after a change.
    c7,
    /// Every changed file is a test file and no tests ran.
    c9,
};

/// Each composite's introduction; its snippet follows on the next line.
pub const TEXT = std.enums.EnumArray(Composite, []const u8).init(.{
    .c1 = "If the fix is clear from the check output: one call with the fix, the same check, " ++
        "then the tests. On a failed check the script prints the report, reads the failing " ++
        "lines, then revert(m) undoes the fix, so the next call starts from the file as it is " ++
        "now.",
    .c2 = "If this output does not show the cause: one call reads the failing assertion, the " ++
        "code under test (the first frame outside the test file) and the places that set the " ++
        "asserted value. Reads change nothing; the fix comes in the next call.",
    .c4 = "If you have candidate fixes for the same lines: one call tries each with the test " ++
        "that failed and keeps the first that passes; revert(m) puts the file back after a " ++
        "failed try, so if none passes, the file is as it is now.",
    .c7 = "The check passed after the last edit, so it does not run again. One call: the tests " ++
        "the request names, then the packages of the changed files only after those pass. " ++
        "After the last pass, answer.",
    .c9 = "If the new test reproduces a bug that is not fixed yet: one call sees it fail, " ++
        "applies the fix and sees it pass. With expect=\"fail\", a pass before the fix stops " ++
        "the script before the edit.",
});

/// Bytes of a source line filled in as oldText at most.
pub const LINE_BYTES_MAX = 160;
/// The lines C1's read shows around one failing line (5 before, 5 after).
pub const C1_READ = 11;
/// The bytes of a source file C1 reads its lines from at most.
const FILE_BYTES_MAX = 4 * 1024 * 1024;
/// The resume line of a kept run that a failed check stopped.
pub const RESUME_MARK = "resume: run r";

/// What the composites read of the session.
pub const Options = struct {
    io: std.Io,
    /// The working folder: the failure's file is under it. Empty: the process folder.
    cwd: []const u8 = "",
    /// The codemode has mark{} and revert(m): the C1 and C4 snippets use them.
    revert: bool = false,
    /// The codemode takes expect=: the C9 snippet uses it.
    expect: bool = true,
    /// The near outcome piece is on: each C1 edits entry gets near=LINE, and a repeated
    /// failing line stays.
    near: bool = false,
};

/// The composite of the phase's signal (its introduction, a line feed, its filled snippet), or
/// empty: the loose line then. The text lives in `arena`.
pub fn composite(state: *State, arena: Allocator, options: Options) error{OutOfMemory}![]const u8 {
    switch (state.phase) {
        .failed => {
            if (state.verify_call.len == 0) return "";
            if (state.signal == .fail_again) {
                const text = try c4(state, arena, options);
                if (text.len > 0) return text;
            }
            if (std.mem.startsWith(u8, state.verify_call, "check"))
                return c1(state, arena, options);
            if (state.report.len > 0) return c2(state, arena, options);
        },
        .changed, .done => {
            if (state.signal == .compile_pass and std.mem.startsWith(
                u8,
                state.verify_call,
                "check",
            ))
                return c7(state, arena);
            // The red run uses the expect outcome rule.
            const red = state.phase == .changed and state.signal == .edit and !state.tested;
            if (red and options.expect) return c9(state, arena);
        },
        .none, .explore, .hard, .checked => {},
    }
    return "";
}

/// True the first time `key` is asked: a composite shows once per signal key.
fn once(state: *State, key: []const u8) error{OutOfMemory}!bool {
    for (state.shown.items) |shown| if (std.mem.eql(u8, shown, key)) return false;
    if (state.shown.items.len == phase_module.SHOWN_MAX) return false;
    const copy = try state.gpa.dupe(u8, key);
    errdefer state.gpa.free(copy);
    try state.shown.append(state.gpa, copy);
    return true;
}

const Loc = struct { path: []const u8 = "", line: u64 = 0 };

/// A location's file and line; an empty path and 0 when it names none.
fn split_loc(loc: []const u8) Loc {
    const colon = std.mem.findScalarLast(u8, loc, ':') orelse return .{};
    const line = std.fmt.parseInt(u64, loc[colon + 1 ..], 10) catch return .{};
    return .{ .path = loc[0..colon], .line = line };
}

/// The failing file: the failure's, else the first changed one.
fn fail_file(state: *const State) Loc {
    var loc = split_loc(state.fail_loc);
    if (loc.path.len == 0 and state.changed.items.len > 0) loc.path = state.changed.items[0];
    return loc;
}

/// The source line at path:line as it is on disk, or empty: too long, blank, missing, or with
/// the long-bracket end.
fn line_at(
    arena: Allocator,
    options: Options,
    path: []const u8,
    number: u64,
) error{OutOfMemory}![]const u8 {
    if (path.len == 0 or number == 0) return "";
    const full = if (options.cwd.len == 0 or std.mem.startsWith(u8, path, "/"))
        path
    else
        try std.fs.path.join(arena, &.{ options.cwd, path });
    const data = std.Io.Dir.cwd().readFileAlloc(
        options.io,
        full,
        arena,
        .limited(FILE_BYTES_MAX),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return "",
    };
    var lines = std.mem.splitScalar(u8, data, '\n');
    var at: u64 = 0;
    while (lines.next()) |raw| {
        at += 1;
        if (at < number) continue;
        const text = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.trim(u8, text, " \t").len == 0 or text.len > LINE_BYTES_MAX or
            std.mem.find(u8, text, "]=]") != null) return "";
        return text;
    }
    return "";
}

/// The tests to run after a check: the done call when it is a tests{} call, else the last
/// tests{} of the session, else the placeholder.
fn named(state: *const State) []const u8 {
    if (std.mem.startsWith(u8, state.done_call, "tests{")) return state.done_call;
    if (state.tests_call.len > 0) return state.tests_call;
    return state.tests_default();
}

const Fill = struct { path: []const u8, edit: []const u8, offset: []const u8, limit: u64 };

/// C1's values: the file, the edit's fields (one oldText, or one edits entry per failing line,
/// with near=LINE when the near piece is on; else a repeated line is left out), the read's
/// offset and limit past the last failing line.
fn c1_fill(state: *const State, arena: Allocator, options: Options) error{OutOfMemory}!Fill {
    const found = fail_file(state);
    const path = if (found.path.len > 0) found.path else "<the failing file>";
    var olds: [phase_module.LOCS_LINES_MAX][]const u8 = undefined;
    var ats: [phase_module.LOCS_LINES_MAX]u64 = undefined;
    var count: usize = 0;
    var rest = std.mem.splitScalar(u8, if (state.fail_locs.len > 0)
        state.fail_locs
    else
        state.fail_loc, '\n');
    while (rest.next()) |loc_text| {
        if (count == olds.len) break;
        const loc = split_loc(loc_text);
        if (!std.mem.eql(u8, loc.path, path) or loc.line == 0) continue;
        const old = try line_at(arena, options, path, loc.line);
        if (old.len == 0) continue;
        if (!options.near) {
            var repeated = false;
            for (olds[0..count]) |seen| repeated = repeated or std.mem.eql(u8, seen, old);
            if (repeated) continue;
        }
        olds[count] = old;
        ats[count] = loc.line;
        count += 1;
    }
    assert(count <= olds.len);
    assert(count <= ats.len);
    var edit: Writer.Allocating = .init(arena);
    const w = &edit.writer;
    switch (count) {
        0 => w.writeAll(
            "oldText=[=[<the lines to fix>]=], newText=[=[<the fix>]=]",
        ) catch return error.OutOfMemory,
        1 => w.print(
            "oldText=[=[{s}]=], newText=[=[<the fix>]=]",
            .{olds[0]},
        ) catch return error.OutOfMemory,
        else => {
            w.writeAll("edits={") catch return error.OutOfMemory;
            for (olds[0..count], 0..) |old, index| {
                w.print(
                    "\n  {{oldText=[=[{s}]=], newText=[=[<the fix>]=]",
                    .{old},
                ) catch return error.OutOfMemory;
                if (options.near)
                    w.print(", near={d}", .{ats[index]}) catch return error.OutOfMemory;
                w.writeAll(if (index + 1 < count) "}," else "}}") catch return error.OutOfMemory;
            }
        },
    }
    var first = found.line;
    var last = found.line;
    if (count > 0) {
        first = std.mem.min(u64, ats[0..count]);
        last = std.mem.max(u64, ats[0..count]);
    }
    assert(first <= last);
    const start = if (first > 5) first - 5 else 1;
    const offset = if (first > 0) try arena.print("{d}", .{start}) else "<first failing line - 5>";
    const limit: u64 = if (first > 0) @max(last - start + 6, C1_READ) else C1_READ;
    return .{ .path = path, .edit = edit.written(), .offset = offset, .limit = limit };
}

fn c1(state: *State, arena: Allocator, options: Options) error{OutOfMemory}![]const u8 {
    if (!options.revert) return "";
    if (!try once(state, try arena.print("C1 {s}", .{state.verify_call}))) return "";
    const fill = try c1_fill(state, arena, options);
    var out: Writer.Allocating = .init(arena);
    const w = &out.writer;
    write_c1(w, state, fill) catch return error.OutOfMemory;
    return out.written();
}

fn write_c1(w: *Writer, state: *const State, fill: Fill) Writer.Error!void {
    try w.print("{s}\nlocal p = ", .{TEXT.get(.c1)});
    try quote(w, fill.path);
    try w.print("\nlocal m = mark{{}}\ntools.edit{{path=p, {s}}}\nlocal ok, rep = {s}\nif not " ++
        "ok then text(rep); text(tools.read{{path=p, offset={s}, limit={d}}}); revert(m) " ++
        "return end\nlocal r = {s}\nif not r.ok then text(r) end", .{
        fill.edit,
        state.verify_call,
        fill.offset,
        fill.limit,
        named(state),
    });
}

fn c2(state: *State, arena: Allocator, options: Options) error{OutOfMemory}![]const u8 {
    const report = std.json.parseFromSliceLeaky(Value, arena, state.report, .{}) catch return "";
    const failures = array_of(report, "failures");
    if (failures.len == 0) return "";
    const failure = failures[0];
    const frames = array_of(failure, "frames");
    if (frames.len == 0) return "";
    // The failing assertion, then the first frame outside the test file with a symbol: the
    // code under test.
    const path = relative(text_of(failure, "path"), options.cwd);
    const line = int_of(failure, "line");
    if (path.len == 0 or line <= 0) return "";
    var code: []const u8 = "";
    var symbol: []const u8 = "";
    for (frames) |frame| {
        const frame_path = relative(text_of(frame, "path"), options.cwd);
        if (frame_path.len == 0 or std.mem.eql(u8, frame_path, path) or
            text_of(frame, "symbol").len == 0)
            continue;
        code = frame_path;
        symbol = text_of(frame, "symbol");
        break;
    }
    if (code.len == 0) return "";
    if (!try once(
        state,
        try arena.print("C2 {s} {s}", .{ text_of(failure, "pkg"), text_of(failure, "name") }),
    )) return "";
    var out: Writer.Allocating = .init(arena);
    write_c2(&out.writer, path, @max(line - 5, 1), code, symbol) catch return error.OutOfMemory;
    return out.written();
}

fn write_c2(
    w: *Writer,
    path: []const u8,
    offset: i64,
    code: []const u8,
    symbol: []const u8,
) Writer.Error!void {
    try w.print("{s}\ntext(tools.read{{path=", .{TEXT.get(.c2)});
    try quote(w, path);
    try w.print(", offset={d}, limit=11}})\ntext(tools.read{{path=", .{offset});
    try quote(w, code);
    try w.writeAll(", symbol=");
    try quote(w, symbol);
    try w.writeAll("})\ntext(tools.grep{pattern=[=[<the asserted name>]=], path=");
    try quote(w, folder_of(path));
    try w.writeAll(", context=3})");
}

fn c4(state: *State, arena: Allocator, options: Options) error{OutOfMemory}![]const u8 {
    if (!options.revert) return "";
    // Each try runs the test that failed.
    if (!std.mem.startsWith(u8, state.verify_call, "tests{") and
        !std.mem.startsWith(u8, state.verify_call, "headless{")) return "";
    const path = split_loc(state.fail_loc).path;
    if (path.len == 0) return "";
    if (!try once(state, try arena.print("C4 {s}", .{path}))) return "";
    var out: Writer.Allocating = .init(arena);
    write_c4(&out.writer, path, state.verify_call) catch return error.OutOfMemory;
    return out.written();
}

fn write_c4(w: *Writer, path: []const u8, verify_call: []const u8) Writer.Error!void {
    try w.print("{s}\nlocal p, old = ", .{TEXT.get(.c4)});
    try quote(w, path);
    try w.print(", [=[<the lines to replace>]=]\nfor i, new in ipairs{{[=[<fix A>]=], [=[<fix " ++
        "B>]=]}} do\n  local m = mark{{}}\n  tools.edit{{path=p, oldText=old, newText=new}}\n " ++
        " local r = {s}\n  if r.ok then text(\"kept fix \" .. i) break end\n  text(r); " ++
        "revert(m)\nend", .{verify_call});
}

fn c7(state: *State, arena: Allocator) error{OutOfMemory}![]const u8 {
    // Once per session.
    if (!c7_due(state) or !try once(state, "C7")) return "";
    const tests = named(state);
    var wide: []const u8 = "";
    if (state.declared and state.changed.items.len > 0) {
        wide = try packages(state, arena, "");
        // The named call runs every changed package whole already.
        var covered = std.mem.find(u8, tests, "names=") == null;
        for (state.changed.items) |path| {
            var quoted: Writer.Allocating = .init(arena);
            quote(&quoted.writer, folder_of(path)) catch return error.OutOfMemory;
            covered = covered and std.mem.find(u8, tests, quoted.written()) != null;
        }
        if (covered) wide = "";
    }
    if (wide.len > 0) wide = try arena.print("\nif r.ok then text({s}) end", .{wide});
    return arena.print("{s}\nlocal r = {s}\ntext(r){s}", .{ TEXT.get(.c7), tests, wide });
}

/// No edit is pending when the check passed: the done check passed, the batch only verified
/// after earlier edits, or a test file is among the changed files. A pass in a batch that
/// edited only code files is mid-implementation.
fn c7_due(state: *const State) bool {
    if (state.phase == .done or !state.batch_edit) return true;
    for (state.changed.items) |path| if (test_file(path)) return true;
    return false;
}

fn c9(state: *State, arena: Allocator) error{OutOfMemory}![]const u8 {
    if (state.changed.items.len == 0 or state.unknown) return "";
    for (state.changed.items) |path| if (!test_file(path)) return "";
    var red: []const u8 = undefined;
    var green: []const u8 = undefined;
    const done = state.done_call;
    if (std.mem.startsWith(u8, done, "tests{") and std.mem.endsWith(u8, done, "}")) {
        green = done;
        red = try arena.print("{s}, expect=\"fail\"}}", .{done[0 .. done.len - 1]});
    } else if (state.declared) {
        green = try packages(state, arena, ", names={\"<the new test>\"}");
        red = try arena.print("{s}, expect=\"fail\"}}", .{green[0 .. green.len - 1]});
    } else return "";
    const key = try std.mem.join(arena, " ", state.changed.items);
    if (!try once(state, try arena.print("C9 {s}", .{key}))) return "";
    return arena.print("{s}\n{s}\ntools.edit{{path=\"<the file with the bug>\", oldText=[=[<the " ++
        "buggy lines>]=], newText=[=[<the fix>]=]}}\ntext({s})", .{ TEXT.get(.c9), red, green });
}

/// tests{packages={<the changed files' folders>}<rest>}.
fn packages(state: *const State, arena: Allocator, rest: []const u8) error{OutOfMemory}![]const u8 {
    var out: Writer.Allocating = .init(arena);
    write_packages(&out.writer, state, rest) catch return error.OutOfMemory;
    return out.written();
}

fn write_packages(w: *Writer, state: *const State, rest: []const u8) Writer.Error!void {
    try w.writeAll("tests{packages={");
    const changed = state.changed.items;
    var written: usize = 0;
    for (changed, 0..) |path, index| {
        const folder = folder_of(path);
        var seen = false;
        for (changed[0..index]) |earlier|
            seen = seen or std.mem.eql(u8, folder_of(earlier), folder);
        if (seen) continue;
        if (written > 0) try w.writeAll(", ");
        try quote(w, folder);
        written += 1;
        assert(written <= index + 1);
    }
    try w.print("}}{s}}}", .{rest});
}

/// C1 in a kept run's resume: when the failed check stopped a codemode run that is kept, its
/// resume line takes the C1 fix and the same check as its code, and the guide line keeps its
/// head only. `texts` are the batch's result texts; true when one was rewritten (C1 is then
/// shown for this check).
pub fn c1_resume(
    state: *State,
    arena: Allocator,
    options: Options,
    texts: [][]const u8,
) error{OutOfMemory}!bool {
    if (!options.revert or state.phase != .failed or !std.mem.startsWith(
        u8,
        state.verify_call,
        "check",
    ))
        return false;
    var index = texts.len;
    while (index > 0) {
        index -= 1;
        if (std.mem.find(u8, texts[index], RESUME_MARK) == null) continue;
        const fill = try c1_fill(state, arena, options);
        var code: Writer.Allocating = .init(arena);
        write_resume_code(&code.writer, state, fill) catch return error.OutOfMemory;
        const out = try resume_check_text(arena, texts[index], code.written()) orelse return false;
        if (!try once(state, try arena.print("C1 {s}", .{state.verify_call}))) return false;
        texts[index] = out;
        return true;
    }
    return false;
}

fn write_resume_code(w: *Writer, state: *const State, fill: Fill) Writer.Error!void {
    try w.writeAll("local m = mark{}\ntools.edit{path=");
    try quote(w, fill.path);
    try w.print(
        ", {s}}}\nlocal ok, rep = {s}\nif not ok then text(rep); text(tools.read{{path=",
        .{ fill.edit, state.verify_call },
    );
    try quote(w, fill.path);
    try w.print(", offset={s}, limit={d}}}); revert(m); return end", .{ fill.offset, fill.limit });
}

/// The resume line in the check form, after a failed compile check stopped a kept run.
pub const RESUME_CHECK = "resume: run r{d} kept (the failed check at s{d} stopped it before " ++
    "s{d}). If the fix changes only the lines the check names: one call resume{{run=\"r{d}\", " ++
    "code=[[...]]}} runs the fix and the same check, then {s} with the kept locals; {s}. Each " ++
    "oldText below is one of those lines as it is in the file now, and the same check names " ++
    "any line still left, so no read or search comes first. If the check fails again, the " ++
    "code prints the report and those lines, undoes the fix and ends: {s} do not run. If the " ++
    "fix needs another change, send a whole script{s}.";
/// The long-bracket level a resume code needs at most.
const LEVEL_MAX = 16;

/// A stop report with its insert form's resume line and example in the check form, `code` as
/// the example's resume code; null when `text` holds no insert form.
pub fn resume_check_text(
    arena: Allocator,
    text: []const u8,
    code: []const u8,
) error{OutOfMemory}!?[]const u8 {
    const start = std.mem.find(u8, text, RESUME_MARK) orelse return null;
    var rest = text[start + RESUME_MARK.len ..];
    // The run id, the stopping statement and the next one, each before its separator.
    const separators = [_][]const u8{ " kept (s", "'s outcome stopped it before s", ")" };
    var numbers: [separators.len]u64 = undefined;
    for (separators, &numbers) |separator, *number| {
        var digits: usize = 0;
        while (digits < rest.len and std.ascii.isDigit(rest[digits])) digits += 1;
        if (digits == 0) return null;
        number.* = std.fmt.parseInt(u64, rest[0..digits], 10) catch return null;
        rest = rest[digits..];
        if (!std.mem.startsWith(u8, rest, separator)) return null;
        rest = rest[separator.len..];
    }
    const id = numbers[0];
    const at = numbers[1];
    const next = numbers[2];
    if (next == 0) return null;
    const lets = std.mem.find(u8, rest, "If a fix lets ") orelse return null;
    const unchanged = std.mem.find(u8, rest, " run unchanged") orelse return null;
    if (unchanged < lets) return null;
    const tail = rest[lets + "If a fix lets ".len .. unchanged];
    var end = text.len - rest.len;
    const line_end = std.mem.findScalar(u8, rest, '\n');
    end += line_end orelse rest.len;
    if (line_end != null and std.mem.startsWith(u8, text[end + 1 ..], "resume{run=")) {
        const example_end = std.mem.findScalar(u8, text[end + 1 ..], '\n');
        end = end + 1 + (example_end orelse text.len - end - 1);
    }
    var level: usize = 0;
    var bracket_buffer: [LEVEL_MAX + 2]u8 = undefined;
    while (level < LEVEL_MAX) : (level += 1) {
        bracket_buffer[0] = ']';
        @memset(bracket_buffer[1..][0..level], '=');
        bracket_buffer[level + 1] = ']';
        const close = bracket_buffer[0 .. level + 2];
        if (std.mem.find(
            u8,
            code,
            close,
        ) == null and !std.mem.endsWith(u8, code, close[0 .. level + 1]))
            break;
    } else return null;
    const equals = bracket_buffer[1..][0..level];
    var out: Writer.Allocating = .init(arena);
    const w = &out.writer;
    write_resume(
        w,
        text[0..start],
        id,
        at,
        next,
        tail,
        equals,
        code,
        text[end..],
    ) catch return error.OutOfMemory;
    return out.written();
}

fn write_resume(
    w: *Writer,
    head: []const u8,
    id: u64,
    at: u64,
    next: u64,
    tail: []const u8,
    equals: []const u8,
    code: []const u8,
    rest: []const u8,
) Writer.Error!void {
    try w.writeAll(head);
    var done_buffer: [64]u8 = undefined;
    var before_buffer: [64]u8 = undefined;
    try w.print(RESUME_CHECK, .{ id, at, next, id, tail, resume_done(
        &done_buffer,
        next - 1,
    ), tail, resume_before(&before_buffer, next - 1) });
    try w.print(
        "\nresume{{run=\"r{d}\", code=[{s}[do\n{s}\nend]{s}]}}",
        .{ id, equals, code, equals },
    );
    try w.writeAll(rest);
}

/// The statements before the k-th that ran.
fn resume_done(buffer: []u8, k: u64) []const u8 {
    return switch (k) {
        0 => "no statement before it ran",
        1 => "s1 does not run again and its effects stay",
        else => std.mem.print(
            buffer,
            "s1-s{d} do not run again and their effects stay",
            .{k},
        ) catch unreachable,
    };
}

fn resume_before(buffer: []u8, point: u64) []const u8 {
    return switch (point) {
        0 => "",
        1 => " that does not repeat s1",
        else => std.mem.print(buffer, " that does not repeat s1-s{d}", .{point}) catch unreachable,
    };
}

/// The folder of a path; "." for a file at the top.
fn folder_of(path: []const u8) []const u8 {
    const slash = std.mem.findScalarLast(u8, path, '/') orelse return ".";
    return if (slash > 0) path[0..slash] else ".";
}

/// A path relative to the working folder.
fn relative(path: []const u8, cwd: []const u8) []const u8 {
    if (cwd.len > 0 and std.mem.startsWith(u8, path, cwd) and path.len > cwd.len and
        path[cwd.len] == '/')
        return path[cwd.len + 1 ..];
    return path;
}

fn field(value: Value, name: []const u8) ?Value {
    if (value != .object) return null;
    return value.object.get(name);
}

fn text_of(value: Value, name: []const u8) []const u8 {
    const member = field(value, name) orelse return "";
    return if (member == .string) member.string else "";
}

fn int_of(value: Value, name: []const u8) i64 {
    const member = field(value, name) orelse return 0;
    return switch (member) {
        .integer => |number| number,
        .float => |number| if (std.math.isFinite(number) and @abs(number) < 1e15)
            @intFromFloat(number)
        else
            0,
        else => 0,
    };
}

fn array_of(value: Value, name: []const u8) []const Value {
    const member = field(value, name) orelse return &.{};
    return if (member == .array) member.array.items else &.{};
}

const testing = std.testing;

/// A state after one change of each path.
fn changed_state(arena: Allocator, paths: []const []const u8) !State {
    var state: State = .init(testing.allocator);
    errdefer state.deinit();
    for (paths) |path| try state.step(arena, .{ .kind = .mutation, .path = path });
    return state;
}

test "guide composite: C1 near gives each edits entry near=LINE and keeps a repeated line" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "src/a.zig", .data = "const a = 1;\nconst b = x;\nconst b = x;\n" },
    );
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var state = try changed_state(arena, &.{"src/a.zig"});
    defer state.deinit();
    try state.set(&state.fail_locs, "src/a.zig:2\nsrc/a.zig:3");
    const near = try c1_fill(&state, arena, .{ .io = testing.io, .cwd = cwd, .near = true });
    try testing.expectEqualStrings("edits={\n  {oldText=[=[const b = x;]=], newText=[=[<the " ++
        "fix>]=], near=2},\n  {oldText=[=[const b = x;]=], newText=[=[<the fix>]=], " ++
        "near=3}}", near.edit);
    // Without near the repeated line is left out: one oldText.
    const plain = try c1_fill(&state, arena, .{ .io = testing.io, .cwd = cwd });
    try testing.expectEqualStrings(
        "oldText=[=[const b = x;]=], newText=[=[<the fix>]=]",
        plain.edit,
    );
}

test "guide composite: C1 fills the failing lines of a failed check, once, and needs revert" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "src/a.zig", .data = "const a = 1;\nconst b = x;\nconst c = y;\n" },
    );
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var state = try changed_state(arena, &.{"src/a.zig"});
    defer state.deinit();
    const args = "{\"paths\":[\"src\"]}";
    try testing.expectEqualStrings(
        "check{paths={\"src\"}}",
        try phase_module.check_call(arena, args),
    );
    const found = try phase_module.locations(
        arena,
        testing.io,
        "src/a.zig:2:5: error: x\nsrc/a.zig:3:1: error: y\nsrc/a.zig:2:9: note",
        cwd,
    );
    try testing.expectEqualStrings("src/a.zig:2", found.loc);
    try testing.expectEqualStrings("src/a.zig:2\nsrc/a.zig:3", found.locs);
    try state.step(arena, .{ .kind = .verify, .failed = true, .compile = true, .key = "check " ++
        args, .call = try phase_module.check_call(
        arena,
        args,
    ), .loc = found.loc, .locs = found.locs });
    try testing.expectEqual(phase_module.Signal.fail, state.signal);
    // Without mark{} and revert(m) the loose line shows.
    try testing.expectEqualStrings(
        "",
        try composite(&state, arena, .{ .io = testing.io, .cwd = cwd }),
    );
    const options: Options = .{ .io = testing.io, .cwd = cwd, .revert = true };
    const text = try composite(&state, arena, options);
    try testing.expectEqualStrings(comptime TEXT.get(.c1) ++ "\nlocal p = \"src/a.zig\"\nlocal " ++
        "m = mark{}\ntools.edit{path=p, edits={\n  {oldText=[=[const b = x;]=], " ++
        "newText=[=[<the fix>]=]},\n  {oldText=[=[const c = y;]=], newText=[=[<the " ++
        "fix>]=]}}}\nlocal ok, rep = check{paths={\"src\"}}\nif not ok then text(rep); " ++
        "text(tools.read{path=p, offset=1, limit=11}); revert(m) return end\nlocal r = " ++
        "steps{{\"tests\", \"<the project's test command>\"}}\nif not r.ok then text(r) end", text);
    try testing.expectEqualStrings(
        "The verification failed at src/a.zig:2 after the edits of src/a.zig. " ++
            comptime TEXT.get(
                .c1,
            ) ++ "\nlocal p",
        (try state.line(arena, text))[0 .. ("The verification failed at src/a.zig:2 after the " ++
            "edits of src/a.zig. ").len + TEXT.get(.c1).len + "\nlocal p".len],
    );
    try testing.expect(std.mem.endsWith(
        u8,
        try state.line(arena, text),
        "if not r.ok then text(r) end\n" ++ phase_module.WHY ++ phase_module.WHY_EXPECT ++ ".",
    ));
    // Once per check.
    try testing.expectEqualStrings("", try composite(&state, arena, options));
}

test "guide composite: C2 reads the assertion, the code under test and the setters" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var state = try changed_state(arena, &.{"src/a.zig"});
    defer state.deinit();
    const report = "{\"failures\":[{\"path\":\"/p/src/a_test.zig\",\"line\":20,\"pkg\":\"src\"," ++
        "\"name\":\"t\",\"frames\":[{\"path\":\"/p/src/a_test.zig\",\"symbol\":\"t\"}," ++
        "{\"path\":\"/p/src/a.zig\",\"symbol\":\"add\"}]}]}";
    try state.step(arena, .{
        .kind = .verify,
        .failed = true,
        .declared = true,
        .key = "tests",
        .call = "tests{packages={\"src\"}}",
        .report = report,
    });
    const options: Options = .{ .io = testing.io, .cwd = "/p" };
    try testing.expectEqualStrings(comptime TEXT.get(.c2) ++ "\ntext(tools.read{path=\"src/a_tes" ++
        "t.zig\", offset=15, limit=11})\ntext(tools.read{path=\"src/a.zig\", " ++
        "symbol=\"add\"})\ntext(tools.grep{pattern=[=[<the asserted name>]=], path=\"src\", " ++
        "context=3})", try composite(&state, arena, options));
    try testing.expectEqualStrings("tests{packages={\"src\"}}", state.tests_call);
    try testing.expect(state.tested);
    try testing.expectEqualStrings("", try composite(&state, arena, options));
}

test "guide composite: C4 tries each fix after a second failure in the same file at another line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var state = try changed_state(arena, &.{"src/a.zig"});
    defer state.deinit();
    const fail: phase_module.Op = .{
        .kind = .verify,
        .failed = true,
        .declared = true,
        .key = "tests",
        .call = "tests{packages={\"src\"}}",
        .loc = "src/a_test.zig:20",
    };
    try state.step(arena, fail);
    try state.step(arena, .{ .kind = .mutation, .path = "src/a.zig" });
    var again = fail;
    again.loc = "src/a_test.zig:25";
    try state.step(arena, again);
    try testing.expectEqual(phase_module.Signal.fail_again, state.signal);
    try testing.expectEqualStrings("", try composite(&state, arena, .{ .io = testing.io }));
    try testing.expectEqualStrings(comptime TEXT.get(.c4) ++ "\nlocal p, old = \"src/a_test.zig" ++
        "\", [=[<the lines to replace>]=]\nfor i, new in ipairs{[=[<fix A>]=], [=[<fix B>]=]} " ++
        "do\n  local m = mark{}\n  tools.edit{path=p, oldText=old, newText=new}\n  local r = " ++
        "tests{packages={\"src\"}}\n  if r.ok then text(\"kept fix \" .. i) break end\n  " ++
        "text(r); revert(m)\nend", try composite(
        &state,
        arena,
        .{ .io = testing.io, .revert = true },
    ));
}

test "guide composite: C7 runs the named tests, then the changed packages, once a session" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var state = try changed_state(arena, &.{ "src/a.zig", "lib/b.zig" });
    defer state.deinit();
    state.declared = true;
    // A pass in the batch that edited code files: an edit may still be pending.
    state.batch_edit = true;
    try state.step(
        arena,
        .{ .kind = .verify, .compile = true, .key = "check {}", .call = "check{}" },
    );
    try testing.expectEqual(phase_module.Signal.compile_pass, state.signal);
    try testing.expectEqualStrings("", try composite(&state, arena, .{ .io = testing.io }));
    state.batch_edit = false;
    const text = try composite(&state, arena, .{ .io = testing.io });
    try testing.expectEqualStrings(comptime TEXT.get(.c7) ++ "\nlocal r = tests{<the tests that " ++
        "cover the changed files>}\ntext(r)\nif r.ok then text(tests{packages={\"src\", " ++
        "\"lib\"}}) end", text);
    try testing.expect(std.mem.endsWith(u8, try state.line(arena, text), ". " ++
        comptime TEXT.get(.c7) ++
            "\nlocal r = tests{<the tests that cover the changed files>}\ntext(r)\nif r.ok then " ++
            "text(tests{packages={\"src\", \"lib\"}}) end\n" ++ phase_module.WHY ++
            phase_module.WHY_EXPECT ++ "."));
    try testing.expectEqualStrings("", try composite(&state, arena, .{ .io = testing.io }));
}

test "guide composite: C9 sees a new test fail, fixes and sees it pass" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var state = try changed_state(arena, &.{ "src/a.zig", "src/a_test.zig" });
    defer state.deinit();
    try state.set(&state.done_call, "tests{packages={\"src\"}}");
    // A changed file that is not a test file: no C9.
    try testing.expectEqualStrings("", try composite(&state, arena, .{ .io = testing.io }));
    var tests_only = try changed_state(arena, &.{"src/a_test.zig"});
    defer tests_only.deinit();
    try tests_only.set(&tests_only.done_call, "tests{packages={\"src\"}}");
    try testing.expectEqualStrings(comptime TEXT.get(.c9) ++ "\ntests{packages={\"src\"}, " ++
        "expect=\"fail\"}\ntools.edit{path=\"<the file with the bug>\", oldText=[=[<the buggy " ++
        "lines>]=], newText=[=[<the fix>]=]}\ntext(tests{packages={\"src\"}})", try composite(
        &tests_only,
        arena,
        .{ .io = testing.io },
    ));
    // Without a tests{} done call or a declared runner: none.
    var bare = try changed_state(arena, &.{"tests/b.py"});
    defer bare.deinit();
    try testing.expectEqualStrings("", try composite(&bare, arena, .{ .io = testing.io }));
    bare.declared = true;
    try testing.expectEqualStrings(comptime TEXT.get(.c9) ++ "\ntests{packages={\"tests\"}, " ++
        "names={\"<the new test>\"}, expect=\"fail\"}\ntools.edit{path=\"<the file with the " ++
        "bug>\", oldText=[=[<the buggy lines>]=], newText=[=[<the fix>]=]}\ntext(tests{package" ++
        "s={\"tests\"}, names={\"<the new test>\"}})", try composite(
        &bare,
        arena,
        .{ .io = testing.io },
    ));
}

const STOP = "head\nresume: run r1 kept (s2's outcome stopped it before s3). If a fix lets s3 " ++
    "run unchanged: one call resume{run=\"r1\", code=[[...]]} runs your code, then s3 with " ++
    "the kept locals; s1-s2 do not run again and their effects stay. Repeat s2 in the code " ++
    "when it checks the fix.\nresume{run=\"r1\", code=[[local r = check{}]]}\ntail";
const RESUME_LINE = "resume: run r1 kept (the failed check at s2 stopped it before s3). If the " ++
    "fix changes only the lines the check names: one call resume{run=\"r1\", code=[[...]]} " ++
    "runs the fix and the same check, then s3 with the kept locals; s1-s2 do not run again " ++
    "and their effects stay. Each oldText below is one of those lines as it is in the file " ++
    "now, and the same check names any line still left, so no read or search comes first. If " ++
    "the check fails again, the code prints the report and those lines, undoes the fix and " ++
    "ends: s3 do not run. If the fix needs another change, send a whole script that does not " ++
    "repeat s1-s2.";

test "guide composite: the resume line of a stopped run takes the check form and the code" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings(
        "head\n" ++ RESUME_LINE ++ "\nresume{run=\"r1\", code=[[do\nx\nend]]}\ntail",
        (try resume_check_text(arena, STOP, "x")).?,
    );
    // A code with the long-bracket end goes one level up.
    try testing.expect(std.mem.endsWith(
        u8,
        (try resume_check_text(arena, STOP, "a]]b")).?,
        "code=[=[do\na]]b\nend]=]}\ntail",
    ));
    try testing.expectEqual(
        @as(?[]const u8, null),
        try resume_check_text(arena, "no resume here", "x"),
    );
}

test "guide composite: a failed check that stopped a kept run gets C1 in its resume line" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "src/a.zig", .data = "const a = 1;\nconst b = x;\n" },
    );
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var state = try changed_state(arena, &.{"src/a.zig"});
    defer state.deinit();
    try state.step(arena, .{
        .kind = .verify,
        .failed = true,
        .compile = true,
        .key = "check {}",
        .call = "check{}",
        .loc = "src/a.zig:2",
    });
    var texts = [_][]const u8{ "other", STOP };
    const options: Options = .{ .io = testing.io, .cwd = cwd, .revert = true };
    try testing.expect(!try c1_resume(&state, arena, .{ .io = testing.io, .cwd = cwd }, &texts));
    try testing.expect(try c1_resume(&state, arena, options, &texts));
    try testing.expectEqualStrings("other", texts[0]);
    try testing.expectEqualStrings("head\n" ++ RESUME_LINE ++ "\nresume{run=\"r1\", " ++
        "code=[[do\nlocal m = mark{}\ntools.edit{path=\"src/a.zig\", oldText=[=[const b = x;" ++
        "]=], newText=[=[<the fix>]=]}\nlocal ok, rep = check{}\nif not ok then text(rep); " ++
        "text(tools.read{path=\"src/a.zig\", offset=1, limit=11}); revert(m); return " ++
        "end\nend]]}\ntail", texts[1]);
    // C1 is shown for this check now.
    try testing.expectEqualStrings("", try composite(&state, arena, options));
}
