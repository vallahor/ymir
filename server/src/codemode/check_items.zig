//! The diagnostics of a check report: each "path:line[:col]: [in KIND NAME[: SIGNATURE]] sev: msg"
//! line is one item, and a section header ("lsp NAME: ..." or "NAME ...: N errors, ...") names
//! the source of the lines under it. Other lines are not items.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const failure_lines = @import("../harness/failure_lines.zig");

/// The most items one report gives; the lines past it are not read.
pub const ITEMS_MAX = 10_000;

pub const Item = struct {
    path: []const u8,
    /// Null: the digits do not fit a 64-bit number.
    line: ?i64,
    col: ?i64 = null,
    severity: []const u8 = "",
    message: []const u8 = "",
    symbol: ?[]const u8 = null,
    symbol_kind: []const u8 = "",
    signature: ?[]const u8 = null,
    /// "": no section header before the line.
    source: []const u8 = "",
};

/// Attaches bounded checkout source snippets (`±10` lines) for failing `check` items.
pub fn attach_snippets(
    arena: Allocator,
    io: std.Io,
    root: []const u8,
    report: []const u8,
    items: []const Item,
) Allocator.Error![]const u8 {
    if (root.len == 0) return report;
    if (std.mem.find(u8, report, "Source at the failures:\n") != null) return report;
    var locs: std.ArrayList(failure_lines.FileLine) = .empty;
    // Prioritize error-severity items before warnings and notes.
    for ([_]bool{ true, false }) |errors_only| {
        for (items) |it| {
            if (locs.items.len >= failure_lines.FAILURE_LINES_MAX) break;
            const is_err = std.ascii.eqlIgnoreCase(it.severity, "error");
            if (errors_only != is_err) continue;
            const line_i = it.line orelse continue;
            if (line_i <= 0 or line_i > std.math.maxInt(u32)) continue;
            try locs.append(arena, .{ .path = it.path, .line = @intCast(line_i) });
        }
    }
    const snippets = if (locs.items.len > 0)
        try failure_lines.format_snippets(arena, io, root, locs.items)
    else
        try failure_lines.snippets_of_text(arena, io, root, report);
    if (snippets.len == 0) return report;
    return std.mem.concat(arena, u8, &.{ report, "\n", snippets });
}

/// The items of `text`, in the arena; they point into `text`.
pub fn parse(arena: Allocator, text: []const u8) Allocator.Error![]const Item {
    var items: std.ArrayList(Item) = .empty;
    var source: []const u8 = "";
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        if (items.items.len == ITEMS_MAX) break;
        const l = std.mem.trimEnd(u8, raw, "\r");
        if (source_of(l)) |who| source = who;
        if (item_of(l, source)) |it| try items.append(arena, it);
    }
    assert(items.items.len <= ITEMS_MAX);
    return items.items;
}

fn item_of(l: []const u8, source: []const u8) ?Item {
    const c = std.mem.findScalar(u8, l, ':') orelse return null;
    if (c < 1 or is_space(l[0])) return null;
    const d = digits_at(l, c + 1);
    if (d == 0 or c + 1 + d >= l.len or l[c + 1 + d] != ':') return null;
    var it: Item = .{ .path = l[0..c], .line = number(l[c + 1 .. c + 1 + d]), .source = source };
    var rest = l[c + 2 + d ..];
    const cd = digits_at(rest, 0);
    if (cd > 0 and cd < rest.len and rest[cd] == ':') {
        it.col = number(rest[0..cd]);
        rest = rest[cd + 1 ..];
    }
    if (std.mem.startsWith(u8, rest, " [in ")) rest = symbol_of(rest[5..], rest, &it);
    const sev = severity_of(rest) orelse return null;
    it.severity = sev.severity;
    it.message = sev.message;
    return it;
}

/// "KIND NAME: SIGNATURE] sev: msg" or "KIND NAME] ...": sets the symbol of it and returns
/// the text after the bracket; `rest` when s is neither.
fn symbol_of(s: []const u8, rest: []const u8, it: *Item) []const u8 {
    const e = word_end(s, 0);
    if (e == 0 or e >= s.len or s[e] != ' ') return rest;
    const u = s[e + 1 ..];
    var n: usize = 0;
    while (n < u.len and u[n] != ']' and u[n] != ':') n += 1;
    if (n > 0 and n + 1 < u.len and u[n] == ':' and u[n + 1] == ' ') {
        // The signature may hold brackets: it ends at the first one a severity follows.
        const v = u[n + 2 ..];
        for (v, 0..) |ch, j| {
            if (ch != ']' or severity_of(v[j + 1 ..]) == null) continue;
            it.symbol_kind = s[0..e];
            it.symbol = u[0..n];
            it.signature = v[0..j];
            return v[j + 1 ..];
        }
    }
    const m = std.mem.findScalar(u8, u, ']') orelse return rest;
    if (m == 0) return rest;
    it.symbol_kind = s[0..e];
    it.symbol = u[0..m];
    return u[m + 1 ..];
}

const Severity = struct { severity: []const u8, message: []const u8 };

/// " sev: msg" with sev a run of letters.
fn severity_of(s: []const u8) ?Severity {
    if (s.len == 0 or s[0] != ' ') return null;
    var j: usize = 1;
    while (j < s.len and std.ascii.isAlphabetic(s[j])) j += 1;
    if (j == 1 or j + 1 >= s.len or s[j] != ':' or s[j + 1] != ' ') return null;
    return .{ .severity = s[1..j], .message = s[j + 2 ..] };
}

/// The checker a section header names: "lsp NAME: ..." or "NAME ...: N errors, ...".
fn source_of(l: []const u8) ?[]const u8 {
    const lsp = "lsp ";
    if (std.mem.startsWith(u8, l, lsp)) {
        const e = word_end(l, lsp.len);
        // A name of at least one byte, then the colon.
        if (e < l.len and l[e] == ' ' and e - lsp.len >= 2 and
            l[e - 1] == ':') return l[lsp.len .. e - 1];
    }
    const e = word_end(l, 0);
    if (e == 0 or e >= l.len or l[e] != ' ') return null;
    const c = e + 1 + (std.mem.findScalar(u8, l[e + 1 ..], ':') orelse return null);
    if (c + 1 >= l.len or l[c + 1] != ' ') return null;
    const d = digits_at(l, c + 2);
    if (d == 0 or !std.mem.startsWith(u8, l[c + 2 + d ..], " errors, ")) return null;
    return l[0..e];
}

fn is_space(ch: u8) bool {
    return std.ascii.isWhitespace(ch);
}

/// The end of the run of non-space bytes at i.
fn word_end(s: []const u8, i: usize) usize {
    var j = i;
    while (j < s.len and !is_space(s[j])) j += 1;
    return j;
}

fn digits_at(s: []const u8, i: usize) usize {
    var j = i;
    while (j < s.len and std.ascii.isDigit(s[j])) j += 1;
    return j - i;
}

fn number(digits: []const u8) ?i64 {
    return std.fmt.parseInt(i64, digits, 10) catch null;
}

test "check_items: items, sources, symbols and the lines that are no item" {
    const text =
        \\odin src/a: 2 errors, 0 warnings
        \\src/a.zig:12:5: [in proc foo: proc(x: int) -> (y: [2]int)] error: bad thing
        \\src/a.zig:13: [in proc bar] warning: other
        \\lsp ruff: 1 errors, 0 warnings
        \\b.py:3:1: error: E1
        \\c.py:x: error: no
        \\ d:4: error: space start
        \\e:5: [in struct S: T] note
        \\h:99999999999999999999: error: big
    ;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const items = try parse(arena.allocator(), text);
    try std.testing.expectEqual(@as(usize, 4), items.len);
    try std.testing.expectEqualStrings("proc(x: int) -> (y: [2]int)", items[0].signature.?);
    try std.testing.expectEqualStrings("foo", items[0].symbol.?);
    try std.testing.expectEqual(@as(?i64, 5), items[0].col);
    try std.testing.expectEqualStrings("odin", items[0].source);
    try std.testing.expectEqualStrings("bar", items[1].symbol.?);
    try std.testing.expectEqual(@as(?[]const u8, null), items[1].signature);
    try std.testing.expectEqualStrings("ruff", items[2].source);
    try std.testing.expectEqual(@as(?i64, null), items[3].line);
    try std.testing.expectEqualStrings("big", items[3].message);
}

test "check_items: attach_snippets appends bounded context for project failures" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "src/bad.zig",
        .data = "const a = 1;\nconst b = broken_ident;\nconst c = 3;\n",
    });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const report = "zig src: 1 errors, 0 warnings\nsrc/bad.zig:2:11: error: undeclared";
    const items = try parse(arena, report);
    const enriched = try attach_snippets(arena, testing.io, root, report, items);
    try testing.expect(std.mem.find(u8, enriched, "--- src/bad.zig:2 (lines 1-3) ---") != null);
    try testing.expect(std.mem.find(u8, enriched, ">    2 | const b = broken_ident;") != null);

    const with_ctx = report ++ "\n\nSource at the failures:\nsrc/bad.zig:1-3\n";
    const unchanged = try attach_snippets(arena, testing.io, root, with_ctx, items);
    try testing.expectEqualStrings(with_ctx, unchanged);
}

test "check_items: attach_snippets renders ±10 lines around failing checkout lines" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var content: std.ArrayList(u8) = .empty;
    for (1..31) |i| try content.print(arena, "const v_{d} = {d};\n", .{ i, i });
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/wide.zig", .data = content.items });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const report = "zig src: 2 errors, 0 warnings\nsrc/wide.zig:15:5: error: bad\n" ++
        "src/wide.zig:18:5: error: nearby";
    const items = try parse(arena, report);
    const enriched = try attach_snippets(arena, testing.io, root, report, items);
    try testing.expect(std.mem.find(u8, enriched, "--- src/wide.zig:15 (lines 5-25) ---") != null);
    try testing.expect(std.mem.find(u8, enriched, "     5 | const v_5 = 5;") != null);
    try testing.expect(std.mem.find(u8, enriched, ">   15 | const v_15 = 15;") != null);
    try testing.expect(std.mem.find(u8, enriched, "    25 | const v_25 = 25;") != null);
    try testing.expect(std.mem.find(u8, enriched, "--- src/wide.zig:18") == null);
}
