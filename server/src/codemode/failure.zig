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
const hint_module = @import("hint.zig");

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
    /// The run of its top-level statement, counted from 0 (a goto runs a statement again).
    run: u32 = 0,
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
/// the tool's effect, a helper call its kind. A call belongs to the statement whose nodes hold
/// it; without the node counts of the parse, to the last statement that starts at or before its
/// line.
pub fn statements(arena: Allocator, ast: *const Ast, catalog: catalog_module.Catalog) Allocator.Error![]const Stmt {
    if (ast.body == 0) return &.{};
    const nodes = ast.nodes.slice();
    const lines = nodes.items(.line);
    const ids = ast.span_ids(ast.get(ast.body, .list));
    const out = try arena.alloc(Stmt, ids.len);
    for (ids, out) |id, *st| st.* = .{ .line = @intCast(@max(lines[id], 0)), .head = "", .effect = .none };
    for (out, 0..) |*st, i| {
        const next = if (i + 1 < out.len) out[i + 1].line else 0;
        st.head = try head(arena, ast.source, st.line, next);
    }
    const nodes_end = ast.top_nodes_end.items;
    const by_node = nodes_end.len == ids.len;
    for (nodes.items(.kind), nodes.items(.data), lines, 0..) |kind, data, line, id| {
        if (kind != .call) continue;
        const callee = prerun.callee_name(ast, data.lhs) orelse continue;
        const effect = effect_of(catalog, callee);
        if (effect == .none) continue;
        const of_node = if (by_node) stmt_of_node(nodes_end, @intCast(id)) else null;
        const at = of_node orelse stmt_at(out, @intCast(@max(line, 0))) orelse continue;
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
    if (std.mem.eql(u8, callee.name, "revert")) return .write;
    const helper = std.meta.stringToEnum(Helper, callee.name) orelse return .none;
    if (trace_module.ENTRIES.contains(helper)) return .write;
    if (READS.contains(helper)) return .read;
    return .none;
}

/// The index of the statement that holds node `id`: the first whose node count is above it.
fn stmt_of_node(nodes_end: []const u32, id: u32) ?usize {
    const at = std.sort.upperBound(u32, nodes_end, id, order_u32);
    return if (at < nodes_end.len) at else null;
}

fn order_u32(id: u32, end: u32) std.math.Order {
    return std.math.order(id, end);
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

/// A tool call as the script wrote it: its tool name and its source text.
pub const Site = struct {
    name: []const u8,
    text: []const u8,
};

/// The longest source text of a site; a longer one keeps its first SITE_TEXT_KEPT bytes and "…".
const SITE_TEXT_MAX: usize = 100;
const SITE_TEXT_KEPT: usize = 97;

/// The helpers that make one call each: a site of their own name.
const ONE_CALL = std.StaticStringMap(void).initComptime(.{ .{"git"}, .{"git_data"}, .{"read_all"}, .{"read_json"} });
/// The words after which the order of the calls cannot be told from the source: a branch, a
/// loop, a function, or a helper that makes many calls.
const MANY = std.StaticStringMap(void).initComptime(.{
    .{"for"},         .{"while"},     .{"repeat"}, .{"function"}, .{"goto"},         .{"if"},         .{"and"},
    .{"or"},          .{"pcall"},     .{"xpcall"}, .{"around"},   .{"replace_all"},  .{"edit_files"}, .{"tests"},
    .{"headless"},    .{"steps"},     .{"gate"},   .{"jsonl"},    .{"wait_workers"}, .{"wait_mail"},  .{"worker_start"},
    .{"plan_create"}, .{"step_done"}, .{"claim"},  .{"check"},
});

fn is_word(c: u8) bool {
    return c == '_' or std.ascii.isAlphanumeric(c);
}

/// The index after the `{...}` or `(...)` at `i` (spaces first); null when none starts there
/// or it does not close.
fn args_end(code: []const u8, i: usize) ?usize {
    var j = i;
    while (j < code.len and (code[j] == ' ' or code[j] == '\t')) j += 1;
    if (j >= code.len or (code[j] != '{' and code[j] != '(')) return null;
    var depth: usize = 0;
    // Each pass moves `j` forward by at least one byte.
    while (j < code.len) {
        const skipped = hint_module.lua_skip(code, j);
        if (skipped != j) {
            j = skipped;
            continue;
        }
        switch (code[j]) {
            '{', '(', '[' => depth += 1,
            '}', ')', ']' => depth -|= 1,
            else => {},
        }
        j += 1;
        if (depth == 0) return j;
    }
    return null;
}

/// The tool calls of a straight-line script in source order, in `arena`. Null when the order of
/// the calls cannot be told from the source: a loop, a function or a helper that makes many calls.
pub fn call_sites(arena: Allocator, code: []const u8) Allocator.Error!?[]const Site {
    var sites: std.ArrayList(Site) = .empty;
    var i: usize = 0;
    // Each pass moves `i` forward by at least one byte.
    while (i < code.len) {
        const skipped = hint_module.lua_skip(code, i);
        if (skipped != i) {
            i = skipped;
            continue;
        }
        if (!is_word(code[i]) or (i > 0 and is_word(code[i - 1]))) {
            i += 1;
            continue;
        }
        const start = i;
        while (i < code.len and is_word(code[i])) i += 1;
        const word = code[start..i];
        const after_dot = start > 0 and (code[start - 1] == '.' or code[start - 1] == ':');
        if (after_dot) continue;
        if (MANY.has(word)) return null;
        var name: []const u8 = "";
        if (std.mem.eql(u8, word, "tools") and i + 1 < code.len and code[i] == '.') {
            var j = i + 1;
            while (j < code.len and is_word(code[j])) j += 1;
            name = code[i + 1 .. j];
            if (std.mem.startsWith(u8, name, "mcp__ymir__")) name = name["mcp__ymir__".len..];
            if (std.mem.startsWith(u8, name, "ymir__")) name = name["ymir__".len..];
            i = j;
        } else if (ONE_CALL.has(word)) {
            name = word;
        }
        if (name.len == 0) continue;
        const end = args_end(code, i) orelse continue;
        const whole = code[start..end];
        var text = whole;
        if (whole.len > SITE_TEXT_MAX) {
            var kept: usize = SITE_TEXT_KEPT;
            while (kept > 0 and (whole[kept] & 0xC0) == 0x80) kept -= 1;
            text = try std.fmt.allocPrint(arena, "{s}…", .{whole[0..kept]});
        }
        try sites.append(arena, .{ .name = name, .text = text });
        i = end;
    }
    return sites.items;
}

/// The error is the argument error of the call `name`, raised before the call was made: after
/// its `[string "codemode"]:N: ` place, it starts with "tools.NAME:" or "NAME:".
fn names_call(err: []const u8, name: []const u8) bool {
    var rest = err;
    if (std.mem.startsWith(u8, rest, "[string ")) {
        const place_end = std.mem.find(u8, rest, ": ") orelse return false;
        rest = rest[place_end + 2 ..];
    }
    if (std.mem.startsWith(u8, rest, "tools.")) rest = rest["tools.".len..];
    return std.mem.startsWith(u8, rest, name) and rest.len > name.len and rest[name.len] == ':';
}

/// "did not run: tools.x{...}; git{}": the calls a straight-line script wrote after the one that
/// failed, so a retry sends only them; "" when that is not known. `started`: the calls the
/// script made; `tool_failed`: the last of them raised the error, else `err` may be one call's
/// argument error raised before it was made. At most `shown` calls, then "; N more".
pub fn not_run_line(arena: Allocator, code: []const u8, err: []const u8, started: usize, tool_failed: bool, shown: usize) Allocator.Error![]const u8 {
    assert(shown > 0);
    const sites = (try call_sites(arena, code)) orelse return "";
    if (started > sites.len) return "";
    var from: usize = 0;
    if (tool_failed and started > 0) {
        from = started;
    } else if (started < sites.len and names_call(err, sites[started].name)) {
        from = started + 1;
    } else return "";
    if (from >= sites.len) return "";
    var w: std.ArrayList(u8) = .empty;
    for (sites[from..], 0..) |site, k| {
        if (k == shown) {
            try w.print(arena, "; {d} more", .{sites.len - from - shown});
            break;
        }
        try w.appendSlice(arena, if (k == 0) "did not run: " else "; ");
        try w.appendSlice(arena, site.text);
    }
    return w.items;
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

test "codemode failure: call sites of a straight-line script; a loop or a helper of many calls gives none" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sites = (try call_sites(a, "local r = tools.read{path='a(b'}\ntext(r)\ntools.mcp__ymir__edit {path='x'} git{}\nx.git(1)")).?;
    try testing.expectEqual(3, sites.len);
    try testing.expectEqualStrings("read", sites[0].name);
    try testing.expectEqualStrings("tools.read{path='a(b'}", sites[0].text);
    try testing.expectEqualStrings("edit", sites[1].name);
    try testing.expectEqualStrings("tools.mcp__ymir__edit {path='x'}", sites[1].text);
    try testing.expectEqualStrings("git{}", sites[2].text);
    try testing.expectEqual(null, try call_sites(a, "for i = 1, 2 do tools.read{path=i} end"));
    try testing.expectEqual(null, try call_sites(a, "tools.read{path='a'} check{}"));
    // A comment or a string that names a call is no site.
    try testing.expectEqual(0, (try call_sites(a, "-- tools.read{path='a'}\nlocal s = 'tools.read{}'")).?.len);
    const xs: [100]u8 = @splat('x');
    const long = (try call_sites(a, "tools.write{content='" ++ xs ++ "'}")).?;
    try testing.expectEqualStrings("tools.write{content='" ++ xs[0..76] ++ "…", long[0].text);
}

test "codemode failure: the did-not-run line after a tool error, after an argument error, and past its limit" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const code = "tools.read{path='a'}\ntools.write{path='b'}\ngit{}";
    try testing.expectEqualStrings("did not run: tools.write{path='b'}; git{}", try not_run_line(a, code, "x", 1, true, 8));
    // The argument error of the next call, with and without its place and its table.
    try testing.expectEqualStrings("did not run: git{}", try not_run_line(a, code, "write: missing required field", 1, false, 8));
    try testing.expectEqualStrings("did not run: git{}", try not_run_line(a, code, "[string \"codemode\"]:2: tools.write: the arguments are a table", 1, false, 8));
    // Another error: the calls after it are not known.
    try testing.expectEqualStrings("", try not_run_line(a, code, "boom", 1, false, 8));
    // The last call failed: nothing after it.
    try testing.expectEqualStrings("", try not_run_line(a, code, "x", 3, true, 8));
    try testing.expectEqualStrings("did not run: tools.write{path='b'}; 1 more", try not_run_line(a, code, "x", 1, true, 1));
    // A loop: the order is not known.
    try testing.expectEqualStrings("", try not_run_line(a, "for i = 1, 2 do tools.read{path=i} end", "x", 1, true, 8));
}
