//! The diagnostics of a check report: each "path:line[:col]: [in KIND NAME[: SIGNATURE]] sev: msg"
//! line is one item, and a section header ("NAME ...: N errors, ...") names
//! the source of the lines under it. Other lines are not items.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const failure_lines = @import("../harness/failure_lines.zig");
const syntax = @import("../syntax/root.zig");
const ast_rules = syntax.ast_rules;

/// The most items one report gives; the lines past it are not read.
pub const ITEMS_MAX = 10_000;
/// The most file paths evaluated against `.ymir/rules/*.zon` in one check call.
pub const AST_RULE_PATHS_MAX: u32 = 256;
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

pub const AstRuleCheck = struct {
    ok: bool = true,
    errors: u32 = 0,
    warnings: u32 = 0,
    report: []const u8 = "",
    items: []const Item = &.{},
    violations: []const ast_rules.Violation = &.{},
};

pub const MergedReport = struct {
    ok: bool,
    report: []const u8,
    items: []const Item,
};

/// Evaluates declarative `.ymir/rules/*.zon` project rules against `paths` under `root`.
/// Returns an empty clean result quickly when `.ymir/rules/` does not exist or has no rules.
pub fn evaluate_ast_rules(
    arena: Allocator,
    io: std.Io,
    root: []const u8,
    paths: []const []const u8,
) Allocator.Error!AstRuleCheck {
    if (root.len == 0 or paths.len == 0) return .{};
    const outcome = try ast_rules.load_from_root(arena, io, root);
    var rule_set = switch (outcome) {
        .ok => |set| set,
        .failed => |issue| {
            const msg = if (issue.rule_id.len > 0)
                try std.fmt.allocPrint(arena, "[{s}] {s}", .{ issue.rule_id, issue.message })
            else
                issue.message;
            const report = try std.fmt.allocPrint(
                arena,
                "ast_rules {s}: 1 errors, 0 warnings\n{s}:1: error: {s}\n",
                .{ ast_rules.RULES_DIR_REL, issue.path, msg },
            );
            const err_items = try arena.alloc(Item, 1);
            err_items[0] = .{
                .path = issue.path,
                .line = 1,
                .severity = "error",
                .message = msg,
                .source = "ast_rules",
            };
            return .{
                .ok = false,
                .errors = 1,
                .warnings = 0,
                .report = report,
                .items = err_items,
            };
        },
    };
    defer rule_set.deinit();
    if (rule_set.is_empty()) return .{};

    var eval: ast_rules.Evaluator = .empty;
    defer eval.deinit();
    var seen_paths: std.StringHashMapUnmanaged(void) = .empty;
    var violations: std.ArrayList(ast_rules.Violation) = .empty;
    var checked: u32 = 0;

    for (paths) |raw_path| {
        if (checked >= AST_RULE_PATHS_MAX) break;
        if (raw_path.len == 0) continue;
        if (seen_paths.contains(raw_path)) continue;
        try seen_paths.put(arena, raw_path, {});
        checked += 1;

        const hits = try ast_rules.evaluate_file(arena, io, root, &rule_set, &eval, raw_path);
        for (hits) |v| {
            if (violations.items.len >= ast_rules.VIOLATIONS_TOTAL_MAX) break;
            try violations.append(arena, v);
        }
        if (violations.items.len >= ast_rules.VIOLATIONS_TOTAL_MAX) break;
    }
    if (violations.items.len == 0) return .{};

    std.mem.sort(ast_rules.Violation, violations.items, {}, ast_rules.violation_less);
    const counts = ast_rules.count_severities(violations.items);
    const report = try ast_rules.format_report(arena, ast_rules.RULES_DIR_REL, violations.items);
    const rule_items = try items_from_violations(arena, violations.items);
    return .{
        .ok = counts.errors == 0,
        .errors = counts.errors,
        .warnings = counts.warnings,
        .report = report,
        .items = rule_items,
        .violations = violations.items,
    };
}

/// Appends per-file `.ymir/rules/*.zon` violations onto an existing compiler/lint check report.
pub fn merge_ast_rules(
    arena: Allocator,
    io: std.Io,
    root: []const u8,
    paths: []const []const u8,
    base_ok: bool,
    base_report: []const u8,
    base_items: []const Item,
) Allocator.Error!MergedReport {
    const ast_res = try evaluate_ast_rules(arena, io, root, paths);
    if (ast_res.items.len == 0) {
        return .{ .ok = base_ok, .report = base_report, .items = base_items };
    }
    const merged_report = if (base_report.len == 0)
        ast_res.report
    else if (std.mem.endsWith(u8, base_report, "\n"))
        try std.mem.concat(arena, u8, &.{ base_report, ast_res.report })
    else
        try std.mem.concat(arena, u8, &.{ base_report, "\n", ast_res.report });

    const total = @min(base_items.len + ast_res.items.len, ITEMS_MAX);
    const merged_items = try arena.alloc(Item, total);
    const keep_base = @min(base_items.len, total);
    @memcpy(merged_items[0..keep_base], base_items[0..keep_base]);
    const keep_ast = total - keep_base;
    @memcpy(merged_items[keep_base..total], ast_res.items[0..keep_ast]);

    return .{
        .ok = base_ok and ast_res.ok,
        .report = merged_report,
        .items = merged_items,
    };
}

fn items_from_violations(
    arena: Allocator,
    violations: []const ast_rules.Violation,
) Allocator.Error![]const Item {
    const count = @min(violations.len, ITEMS_MAX);
    const out = try arena.alloc(Item, count);
    for (violations[0..count], 0..) |v, idx| {
        const tag = switch (v.kind) {
            .rule => "",
            .ban_shortcut => " [banned shortcut]",
        };
        const msg = try std.fmt.allocPrint(
            arena,
            "[{s}] {s}{s} | replace: {s}",
            .{ v.rule_id, v.message, tag, v.replace },
        );
        out[idx] = .{
            .path = v.path,
            .line = @intCast(v.line),
            .severity = v.severity.wire_name(),
            .message = msg,
            .source = "ast_rules",
        };
    }
    return out;
}

/// Attaches bounded checkout source snippets (`±10` lines) and any `.ymir/rules/*.zon` violations
/// for failing `check` items.
pub fn attach_snippets(
    arena: Allocator,
    io: std.Io,
    root: []const u8,
    report: []const u8,
    items: []const Item,
) Allocator.Error![]const u8 {
    if (root.len == 0) return report;
    if (std.mem.find(u8, report, "Source at the failures:\n") != null) return report;

    var combined_report = report;
    var combined_items = items;
    if (items.len > 0 and std.mem.find(u8, report, "ast_rules ") == null) {
        var check_paths: std.ArrayList([]const u8) = .empty;
        for (items) |it| {
            if (check_paths.items.len >= AST_RULE_PATHS_MAX) break;
            try check_paths.append(arena, it.path);
        }
        const merged = try merge_ast_rules(
            arena,
            io,
            root,
            check_paths.items,
            false,
            report,
            items,
        );
        combined_report = merged.report;
        combined_items = merged.items;
    }

    var locs: std.ArrayList(failure_lines.FileLine) = .empty;
    // Prioritize error-severity items before warnings and notes.
    for ([_]bool{ true, false }) |errors_only| {
        for (combined_items) |it| {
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
        try failure_lines.snippets_of_text(arena, io, root, combined_report);
    if (snippets.len == 0) return combined_report;
    return std.mem.concat(arena, u8, &.{ combined_report, "\n", snippets });
}

/// The items of `text`, in the arena; they point into `text`.
const ItemKey = struct {
    path: []const u8,
    line: ?i64,
    col: ?i64,
    severity: []const u8,
    message: []const u8,
};

const ItemKeyContext = struct {
    pub fn hash(_: ItemKeyContext, key: ItemKey) u64 {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(key.path);
        hasher.update(&[_]u8{0});
        const line_tag: u8 = @intFromBool(key.line != null);
        const line_val: i64 = key.line orelse 0;
        const col_tag: u8 = @intFromBool(key.col != null);
        const col_val: i64 = key.col orelse 0;
        hasher.update(&[_]u8{ line_tag, col_tag });
        hasher.update(std.mem.asBytes(&line_val));
        hasher.update(std.mem.asBytes(&col_val));
        hasher.update(key.severity);
        hasher.update(&[_]u8{0});
        hasher.update(key.message);
        return hasher.final();
    }

    pub fn eql(_: ItemKeyContext, a: ItemKey, b: ItemKey) bool {
        return a.line == b.line and
            a.col == b.col and
            std.mem.eql(u8, a.path, b.path) and
            std.mem.eql(u8, a.severity, b.severity) and
            std.mem.eql(u8, a.message, b.message);
    }
};

pub fn parse(arena: Allocator, text: []const u8) Allocator.Error![]const Item {
    var items: std.ArrayList(Item) = .empty;
    var seen: std.HashMapUnmanaged(ItemKey, void, ItemKeyContext, 80) = .empty;
    var source: []const u8 = "";
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        if (items.items.len == ITEMS_MAX) break;
        const l = std.mem.trimEnd(u8, raw, "\r");
        if (source_of(l)) |who| source = who;
        if (item_of(l, source)) |it| {
            const key: ItemKey = .{
                .path = it.path,
                .line = it.line,
                .col = it.col,
                .severity = it.severity,
                .message = it.message,
            };
            const entry = try seen.getOrPut(arena, key);
            if (entry.found_existing) continue;
            try items.append(arena, it);
        }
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

/// The checker a section header names: "NAME ...: N errors, ...".
fn source_of(l: []const u8) ?[]const u8 {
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
        \\ruff b.py: 1 errors, 0 warnings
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

test "check_items: parse deduplicates repeated diagnostics across units" {
    const text =
        \\zig a: 1 errors, 0 warnings
        \\src/a.zig:12:5: [in fn run] error: undeclared 'x'
        \\zig b: 1 errors, 0 warnings
        \\src/a.zig:12:5: [in fn run] error: undeclared 'x'
        \\src/a.zig:14:1: error: distinct
    ;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const items = try parse(arena.allocator(), text);
    try std.testing.expectEqual(@as(usize, 2), items.len);
    try std.testing.expectEqual(@as(?i64, 12), items[0].line);
    try std.testing.expectEqual(@as(?i64, 14), items[1].line);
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

test "check_items: evaluate_ast_rules and merge_ast_rules surface .ymir/rules violations" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "src/a.zig",
        .data = "pub fn run() void {\n    unreachable;\n}\n",
    });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);

    // Without .ymir/rules: clean no-op
    const clean = try evaluate_ast_rules(arena, testing.io, root, &.{"src/a.zig"});
    try testing.expect(clean.ok);
    try testing.expectEqual(@as(usize, 0), clean.items.len);
    try testing.expectEqualStrings("", clean.report);

    // With .ymir/rules/*.zon: violation surfaces in items, report, parse, and attach_snippets
    try tmp.dir.createDirPath(testing.io, ".ymir/rules");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = ".ymir/rules/no_unreachable.zon",
        .data =
        \\.{
        \\    .id = "no-unreachable",
        \\    .lang = .zig,
        \\    .query = "\"unreachable\" @hit",
        \\    .severity = .err,
        \\    .message = "Avoid bare unreachable.",
        \\    .replace = "Return a typed error.",
        \\}
        ,
    });

    const eval_res = try evaluate_ast_rules(arena, testing.io, root, &.{"src/a.zig"});
    try testing.expect(!eval_res.ok);
    try testing.expectEqual(@as(u32, 1), eval_res.errors);
    try testing.expectEqual(@as(usize, 1), eval_res.items.len);
    try testing.expectEqualStrings("ast_rules", eval_res.items[0].source);
    try testing.expectEqualStrings("error", eval_res.items[0].severity);
    try testing.expectEqual(@as(?i64, 2), eval_res.items[0].line);
    try testing.expect(
        std.mem.find(u8, eval_res.items[0].message, "Return a typed error.") != null,
    );
    // Round-trip through check_items.parse
    const reparsed = try parse(arena, eval_res.report);
    try testing.expectEqual(@as(usize, 1), reparsed.len);
    try testing.expectEqualStrings("ast_rules", reparsed[0].source);
    try testing.expectEqual(@as(?i64, 2), reparsed[0].line);

    // Merge alongside compiler diagnostics and verify attach_snippets includes AST rule lines
    const base_report = "zig src: 1 errors, 0 warnings\nsrc/a.zig:1:1: error: sample error";
    const base_items = try parse(arena, base_report);
    const merged = try merge_ast_rules(
        arena,
        testing.io,
        root,
        &.{"src/a.zig"},
        false,
        base_report,
        base_items,
    );
    try testing.expect(!merged.ok);
    try testing.expectEqual(@as(usize, 2), merged.items.len);
    try testing.expectEqualStrings("zig", merged.items[0].source);
    try testing.expectEqualStrings("ast_rules", merged.items[1].source);

    const enriched = try attach_snippets(arena, testing.io, root, base_report, base_items);
    try testing.expect(std.mem.find(u8, enriched, "ast_rules .ymir/rules: 1 errors") != null);
    try testing.expect(std.mem.find(u8, enriched, "[no-unreachable]") != null);
}

test {
    _ = syntax;
}
