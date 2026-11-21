//! The failure summary of a run that failed after calls ended: the call that failed and its
//! statement's line, the calls that ran, the statements with effects that did not run, and the
//! edits in place, so a retry does not redo them. Read-only calls and statements are counted,
//! not listed.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Ast = @import("../lua/ast.zig").Ast;
const model_text = @import("../harness/model_text.zig");
const prerun = @import("../policy/prerun.zig");
const catalog_module = @import("catalog.zig");
const Helper = @import("helpers.zig").Helper;
const trace_module = @import("trace.zig");

/// The calls the summary lists before it counts the rest.
pub const CALLS_SHOWN: u32 = 16;
/// The statements not run the summary lists before it counts the rest.
pub const NOT_RUN_SHOWN: u32 = 8;
/// The edited files the summary names before it counts the rest.
pub const FILES_SHOWN: u32 = 4;
/// The bytes of a statement's first line the summary quotes.
pub const STMT_TEXT_MAX: u32 = 100;

/// The global helpers that only read: a statement with only these is counted, not listed.
const READS: std.EnumSet(Helper) = .initMany(&.{ .read_lines, .around, .region, .outline, .refs, .where, .read_all, .read_json, .jsonl, .tail, .wait_for, .procs, .stacks, .git, .git_data, .search, .lessons, .query, .me, .parent, .children, .siblings, .db, .transcript, .decisions });

/// What the calls of a statement do. The order matters: a statement takes the largest.
pub const Effect = enum(u8) { none, read, write };

/// A top-level statement of the script.
pub const Stmt = struct {
    line: u32,
    /// Its first line, trimmed and cut to STMT_TEXT_MAX bytes.
    head: []const u8,
    effect: Effect,
};

/// A call that ended.
pub const Call = struct {
    name: []const u8,
    /// What it worked on: "path action step state".
    what: []const u8,
    failed: bool,
    /// A call without effects: counted, not listed.
    read: bool = false,
    /// The index of its top-level statement.
    stmt: u32 = 0,
    /// Its `path` argument; "": none.
    path: []const u8 = "",
};

pub const Failure = struct {
    /// The index + 1 in `calls` of the call whose error ended the run; 0: the script's own error.
    failed: u32,
    calls: []const Call,
    /// The top-level statements with calls after the one the run stopped in.
    not_run: []const Stmt,
    /// The line of the statement the run stopped in.
    stopped: u32,
    /// The files that ok edits changed.
    edited: []const []const u8,
};

/// The top-level statements of `ast` with what their calls do: a call of a catalog tool takes
/// the tool's effect, a helper call its kind. A call belongs to the last statement that starts
/// at or before its line.
pub fn statements(arena: Allocator, ast: *const Ast, catalog: catalog_module.Catalog) Allocator.Error![]const Stmt {
    if (ast.body == 0) return &.{};
    const nodes = ast.nodes.slice();
    const lines = nodes.items(.line);
    const ids = ast.span_ids(nodes.items(.list)[ast.body]);
    const out = try arena.alloc(Stmt, ids.len);
    for (ids, out) |id, *st| st.* = .{ .line = @intCast(@max(lines[id], 0)), .head = "", .effect = .none };
    for (out, 0..) |*st, i| {
        const next = if (i + 1 < out.len) out[i + 1].line else 0;
        st.head = try head(arena, ast.source, st.line, next);
    }
    for (nodes.items(.kind), nodes.items(.a), lines) |kind, callee_id, line| {
        if (kind != .call) continue;
        const callee = prerun.callee_name(ast, callee_id) orelse continue;
        const effect = effect_of(catalog, callee);
        if (effect == .none) continue;
        const at = stmt_at(out, @intCast(@max(line, 0))) orelse continue;
        if (@backingInt(effect) > @backingInt(out[at].effect)) out[at].effect = effect;
    }
    return out;
}

fn effect_of(catalog: catalog_module.Catalog, callee: prerun.Callee) Effect {
    if (callee.native) {
        const tool = catalog.find(callee.name) orelse return .write;
        return if (tool.effect == .read) .read else .write;
    }
    if (std.mem.eql(u8, callee.name, "lsp")) return .read;
    const helper = std.meta.stringToEnum(Helper, callee.name) orelse return .none;
    if (trace_module.ENTRIES.contains(helper)) return .write;
    if (READS.contains(helper)) return .read;
    return .none;
}

/// The index of the last statement that starts at or before `line`.
pub fn stmt_at(stmts: []const Stmt, line: u32) ?usize {
    var low: usize = 0;
    var high: usize = stmts.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (stmts[mid].line <= line) low = mid + 1 else high = mid;
    }
    return if (low == 0) null else low - 1;
}

/// The first line of the statement at `line`, up to the next statement's line (0: the end):
/// trimmed, cut at STMT_TEXT_MAX bytes on a character start; "…" marks a cut.
fn head(arena: Allocator, source: []const u8, line: u32, next: u32) Allocator.Error![]const u8 {
    var start: usize = 0;
    var number: u32 = 1;
    while (number < line) : (number += 1) {
        const nl = std.mem.findScalarPos(u8, source, start, '\n') orelse return "";
        start = nl + 1;
    }
    var end = source.len;
    if (next > line) {
        var at = start;
        var n = line;
        while (n < next) : (n += 1) {
            const nl = std.mem.findScalarPos(u8, source, at, '\n') orelse break;
            at = nl + 1;
        }
        end = @max(at, start);
    }
    var text = std.mem.trim(u8, source[start..end], " \t\r\n");
    var cut = false;
    if (std.mem.findScalar(u8, text, '\n')) |nl| {
        text = std.mem.trimEnd(u8, text[0..nl], " \t\r");
        cut = true;
    }
    if (text.len > STMT_TEXT_MAX) {
        var n: usize = STMT_TEXT_MAX;
        while (n > 0 and (text[n] & 0xC0) == 0x80) n -= 1;
        text = text[0..n];
        cut = true;
    }
    if (cut) return std.fmt.allocPrint(arena, "{s}…", .{text});
    return text;
}

fn plural(n: usize, one: []const u8, many: []const u8) []const u8 {
    return if (n == 1) one else many;
}

/// A call the `calls` rows list: one with effects, or a failed read, other than the failed one.
fn listed(f: Failure, i: usize) bool {
    const c = f.calls[i];
    return (!c.read or c.failed) and i + 1 != f.failed;
}

/// The summary line, the calls with effects, the statements with effects not run and the
/// edits in place.
pub fn render(w: *Writer, f: Failure) Writer.Error!void {
    assert(f.failed <= f.calls.len);
    var ok: usize = 0;
    var ok_reads: usize = 0;
    for (f.calls) |c| {
        if (c.failed) continue;
        ok += 1;
        if (c.read) ok_reads += 1;
    }
    var not_run_reads: usize = 0;
    for (f.not_run) |st| {
        if (st.effect != .write) not_run_reads += 1;
    }
    try w.writeAll("summary: ");
    if (f.failed > 0) {
        const c = f.calls[f.failed - 1];
        try w.print("call {d} failed (line {d}): {s}", .{ f.failed, f.stopped, c.name });
        if (c.what.len > 0) {
            try w.writeByte(' ');
            try model_text.raw(w, c.what);
        }
    } else {
        try w.print("the script failed at line {d} after {d} {s}", .{ f.stopped, f.calls.len, plural(f.calls.len, "call", "calls") });
    }
    try w.print("; {d} ok", .{ok});
    if (ok_reads > 0) try w.print(" ({d} read-only)", .{ok_reads});
    try w.print("; {d} not run", .{f.not_run.len});
    if (not_run_reads > 0) try w.print(" ({d} read-only)", .{not_run_reads});
    var rows: usize = 0;
    for (0..f.calls.len) |i| {
        if (listed(f, i)) rows += 1;
    }
    if (rows > 0) {
        const k = @min(rows, CALLS_SHOWN);
        try w.print("\ncalls[{d}]{{n,status,tool,arg:raw}}:", .{k});
        var n: usize = 0;
        for (f.calls, 0..) |c, i| {
            if (!listed(f, i) or n == k) continue;
            n += 1;
            try w.print("\n  {d},", .{i + 1});
            try model_text.cell(w, if (c.failed) "failed" else "ok");
            try w.writeByte(',');
            try model_text.cell(w, c.name);
            try w.writeByte(',');
            try model_text.raw(w, c.what);
        }
        if (k < rows) try w.print("\nshown: {d} of {d} calls with effects", .{ k, rows });
    }
    const effects = f.not_run.len - not_run_reads;
    if (effects > 0) {
        const k = @min(effects, NOT_RUN_SHOWN);
        try w.print("\nnot_run[{d}]{{line,code:raw}}:", .{k});
        var n: usize = 0;
        for (f.not_run) |st| {
            if (st.effect != .write or n == k) continue;
            n += 1;
            try w.print("\n  {d},", .{st.line});
            try model_text.raw(w, st.head);
        }
        if (k < effects) try w.print("\nshown: {d} of {d} statements with effects", .{ k, effects });
    }
    if (f.edited.len > 0) {
        try w.writeAll("\nedits in place: ");
        for (f.edited[0..@min(f.edited.len, FILES_SHOWN)], 0..) |path, i| {
            if (i > 0) try w.writeAll(", ");
            try w.writeAll(path);
        }
        if (f.edited.len > FILES_SHOWN) try w.print(" and {d} more files", .{f.edited.len - FILES_SHOWN});
        try w.writeAll(" (applied: a retry must not redo them)");
    }
}

const testing = std.testing;

fn rendered(f: Failure) ![]const u8 {
    var out: Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    try render(&out.writer, f);
    return out.toOwnedSlice();
}

test "codemode failure: a failed call names its line; ok edits are listed and in place; reads are counted" {
    const calls = [_]Call{
        .{ .name = "read", .what = "a.txt", .failed = false, .read = true },
        .{ .name = "edit", .what = "b.txt", .failed = false, .stmt = 1, .path = "b.txt" },
        .{ .name = "read", .what = "none.txt", .failed = true, .read = true, .stmt = 2 },
    };
    const not_run = [_]Stmt{
        .{ .line = 4, .head = "tools.write{path=\"c.txt\"}", .effect = .write },
        .{ .line = 5, .head = "text(tools.read{path=\"d\"})", .effect = .read },
    };
    const text = try rendered(.{ .failed = 3, .calls = &calls, .not_run = &not_run, .stopped = 3, .edited = &.{"b.txt"} });
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(
        \\summary: call 3 failed (line 3): read none.txt; 2 ok (1 read-only); 2 not run (1 read-only)
        \\calls[1]{n,status,tool,arg:raw}:
        \\  2,ok,edit,b.txt
        \\not_run[1]{line,code:raw}:
        \\  4,tools.write{path="c.txt"}
        \\edits in place: b.txt (applied: a retry must not redo them)
    , text);
}

test "codemode failure: the script's own error names the line and the count of calls" {
    const calls = [_]Call{.{ .name = "bash", .what = "", .failed = false }};
    const text = try rendered(.{ .failed = 0, .calls = &calls, .not_run = &.{}, .stopped = 2, .edited = &.{} });
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(
        \\summary: the script failed at line 2 after 1 call; 1 ok; 0 not run
        \\calls[1]{n,status,tool,arg:raw}:
        \\  1,ok,bash,
    , text);
}

test "codemode failure: past the limits the rows and the files end with a count" {
    var calls: [CALLS_SHOWN + 2]Call = undefined;
    for (&calls) |*c| c.* = .{ .name = "edit", .what = "x", .failed = false };
    calls[calls.len - 1].failed = true;
    var not_run: [NOT_RUN_SHOWN + 1]Stmt = undefined;
    for (&not_run, 0..) |*st, i| st.* = .{ .line = @intCast(10 + i), .head = "w()", .effect = .write };
    const text = try rendered(.{ .failed = calls.len, .calls = &calls, .not_run = &not_run, .stopped = 9, .edited = &.{ "a", "b", "c", "d", "e" } });
    defer testing.allocator.free(text);
    try testing.expect(std.mem.find(u8, text, "\nshown: 16 of 17 calls with effects\n") != null);
    try testing.expect(std.mem.find(u8, text, "\nshown: 8 of 9 statements with effects\n") != null);
    try testing.expect(std.mem.endsWith(u8, text, "edits in place: a, b, c, d and 1 more files (applied: a retry must not redo them)"));
}

test "codemode failure: a statement's head is its first line, cut with a mark" {
    const source = "  x = 1  \ny = f(\n  2)\n\nz = 3";
    try testing.expectEqualStrings("x = 1", try head(testing.allocator, source, 1, 2));
    const two = try head(testing.allocator, source, 2, 5);
    defer testing.allocator.free(two);
    try testing.expectEqualStrings("y = f(…", two);
    try testing.expectEqualStrings("z = 3", try head(testing.allocator, source, 5, 0));
    const long: [STMT_TEXT_MAX + 5]u8 = @splat('a');
    const cut = try head(testing.allocator, &long, 1, 0);
    defer testing.allocator.free(cut);
    try testing.expectEqual(STMT_TEXT_MAX + "…".len, cut.len);
}
