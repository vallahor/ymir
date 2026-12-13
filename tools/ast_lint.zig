//! Project AST rule linter: evaluates `.ymir/rules/*.zon` against repository files.
//!
//!   zig build ast_lint -- [--root DIR] [--rules-dir DIR] [--quiet] [PATH...]
//!
//! Exit 0 when no `.ymir/rules/` directory exists, no rules match, or no error-severity
//! violations occur (warnings exit 0). Exit 1 on error-severity violations or invalid rules.
//! Exit 2 on usage or I/O error.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const syntax = @import("syntax_rules").syntax;
const ast_rules = syntax.ast_rules;
const grammars = syntax.grammars;

const USAGE =
    "usage: ast_lint [--root DIR] [--rules-dir DIR] [--quiet] [PATH...]\n";

const SCAN_DEPTH_MAX: u32 = 64;
const SCAN_FILES_MAX: u32 = 50_000;
const PATH_TARGETS_MAX: u32 = 4096;

const Flag = enum {
    root,
    rules_dir,
    quiet,
    help,
};

const FLAGS = std.StaticStringMap(Flag).initComptime(.{
    .{ "--root", .root },
    .{ "--rules-dir", .rules_dir },
    .{ "--quiet", .quiet },
    .{ "--help", .help },
    .{ "-h", .help },
});

const SKIP_DIRS = std.StaticStringMap(void).initComptime(.{
    .{ ".git", {} },
    .{ ".jj", {} },
    .{ ".ymir", {} },
    .{ ".zig-cache", {} },
    .{ "zig-out", {} },
    .{ "zig-pkg", {} },
    .{ "node_modules", {} },
    .{ "target", {} },
});

pub const Options = struct {
    root: []const u8 = ".",
    rules_dir: ?[]const u8 = null,
    quiet: bool = false,
    help: bool = false,
    targets: []const []const u8 = &.{},
};

pub const ParseOutcome = union(enum) {
    ok: Options,
    usage_error: []const u8,
};

pub const LintResult = struct {
    exit_code: u8,
    errors: u32 = 0,
    warnings: u32 = 0,
    files_scanned: u32 = 0,
    output: []const u8 = "",
    err_output: []const u8 = "",
};

pub fn parse_args(arena: Allocator, args: []const []const u8) Allocator.Error!ParseOutcome {
    var opts: Options = .{};
    var targets: std.ArrayList([]const u8) = .empty;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (FLAGS.get(arg)) |flag| {
            switch (flag) {
                .root => {
                    if (i + 1 >= args.len) {
                        return .{ .usage_error = "missing value for --root" };
                    }
                    i += 1;
                    opts.root = args[i];
                },
                .rules_dir => {
                    if (i + 1 >= args.len) {
                        return .{ .usage_error = "missing value for --rules-dir" };
                    }
                    i += 1;
                    opts.rules_dir = args[i];
                },
                .quiet => opts.quiet = true,
                .help => opts.help = true,
            }
            continue;
        }
        if (std.mem.startsWith(u8, arg, "-")) {
            return .{ .usage_error = try std.fmt.allocPrint(arena, "unknown option: {s}", .{arg}) };
        }
        if (targets.items.len >= PATH_TARGETS_MAX) {
            return .{ .usage_error = "too many path arguments" };
        }
        try targets.append(arena, arg);
    }
    opts.targets = targets.items;
    return .{ .ok = opts };
}

pub fn run_lint(arena: Allocator, io: Io, opts: Options) Allocator.Error!LintResult {
    const load_outcome = if (opts.rules_dir) |dir|
        try ast_rules.load_from_dir(arena, io, dir)
    else
        try ast_rules.load_from_root(arena, io, opts.root);

    var rule_set = switch (load_outcome) {
        .ok => |set| set,
        .failed => |issue| {
            const msg = if (issue.rule_id.len > 0)
                try std.fmt.allocPrint(
                    arena,
                    "ast_lint: invalid rule `{s}` in {s}: {s}\n",
                    .{ issue.rule_id, issue.path, issue.message },
                )
            else
                try std.fmt.allocPrint(
                    arena,
                    "ast_lint: invalid rule file {s}: {s}\n",
                    .{ issue.path, issue.message },
                );
            return .{ .exit_code = 1, .errors = 1, .err_output = msg };
        },
    };
    defer rule_set.deinit();

    if (rule_set.is_empty()) {
        return .{
            .exit_code = 0,
            .output = if (opts.quiet) "" else "ast_lint: no rules loaded (0 violations)\n",
        };
    }

    var files: std.ArrayList([]const u8) = .empty;
    if (opts.targets.len == 0) {
        try collect_dir_files(arena, io, opts.root, "", &rule_set, &files);
    } else {
        for (opts.targets) |target| {
            try collect_target(arena, io, opts.root, target, &rule_set, &files);
        }
    }
    std.mem.sort([]const u8, files.items, {}, str_less);

    var eval: ast_rules.Evaluator = .empty;
    defer eval.deinit();
    var all_violations: std.ArrayList(ast_rules.Violation) = .empty;
    for (files.items) |rel_path| {
        if (all_violations.items.len >= ast_rules.VIOLATIONS_TOTAL_MAX) break;
        const hits = try ast_rules.evaluate_file(arena, io, opts.root, &rule_set, &eval, rel_path);
        for (hits) |v| {
            if (all_violations.items.len >= ast_rules.VIOLATIONS_TOTAL_MAX) break;
            try all_violations.append(arena, v);
        }
    }

    const counts = ast_rules.count_severities(all_violations.items);
    const exit_code: u8 = if (counts.errors > 0) 1 else 0;
    const files_scanned: u32 = @intCast(files.items.len);
    if (all_violations.items.len == 0) {
        const msg = if (opts.quiet)
            ""
        else
            try std.fmt.allocPrint(
                arena,
                "ast_lint: {d} files scanned, 0 violations\n",
                .{files_scanned},
            );
        return .{ .exit_code = 0, .files_scanned = files_scanned, .output = msg };
    }

    const label = opts.rules_dir orelse ast_rules.RULES_DIR_REL;
    const report = try ast_rules.format_report(arena, label, all_violations.items);
    return .{
        .exit_code = exit_code,
        .errors = counts.errors,
        .warnings = counts.warnings,
        .files_scanned = files_scanned,
        .output = report,
    };
}

fn collect_target(
    arena: Allocator,
    io: Io,
    root: []const u8,
    target: []const u8,
    rule_set: *const ast_rules.RuleSet,
    out: *std.ArrayList([]const u8),
) Allocator.Error!void {
    if (out.items.len >= SCAN_FILES_MAX) return;
    const full = if (std.fs.path.isAbsolute(target) or root.len == 0)
        target
    else
        try std.fs.path.join(arena, &.{ root, target });

    var maybe_dir = Io.Dir.cwd().openDir(io, full, .{ .iterate = true }) catch null;
    if (maybe_dir) |*dir| {
        dir.close(io);
        try collect_dir_files(arena, io, root, target, rule_set, out);
        return;
    }
    if (matches_rule_language(target, rule_set)) {
        try out.append(arena, try arena.dupe(u8, target));
    }
}

const WalkItem = struct {
    rel: []const u8,
    depth: u32,
};

fn collect_dir_files(
    arena: Allocator,
    io: Io,
    root: []const u8,
    start_rel: []const u8,
    rule_set: *const ast_rules.RuleSet,
    out: *std.ArrayList([]const u8),
) Allocator.Error!void {
    var stack: std.ArrayList(WalkItem) = .empty;
    try stack.append(arena, .{ .rel = start_rel, .depth = 0 });

    while (stack.items.len > 0 and out.items.len < SCAN_FILES_MAX) {
        const item = stack.pop().?;
        assert(item.depth <= SCAN_DEPTH_MAX);
        const dir_path = if (item.rel.len == 0)
            root
        else if (std.fs.path.isAbsolute(item.rel) or root.len == 0)
            item.rel
        else
            try std.fs.path.join(arena, &.{ root, item.rel });

        var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var iter = dir.iterate();
        while (iter.next(io) catch null) |entry| {
            if (out.items.len >= SCAN_FILES_MAX) break;
            switch (entry.kind) {
                .directory => {
                    if (SKIP_DIRS.has(entry.name)) continue;
                    if (item.depth + 1 > SCAN_DEPTH_MAX) continue;
                    const child_rel = if (item.rel.len == 0)
                        try arena.dupe(u8, entry.name)
                    else
                        try std.fs.path.join(arena, &.{ item.rel, entry.name });
                    try stack.append(arena, .{ .rel = child_rel, .depth = item.depth + 1 });
                },
                .file => {
                    if (!matches_rule_language(entry.name, rule_set)) continue;
                    const child_rel = if (item.rel.len == 0)
                        try arena.dupe(u8, entry.name)
                    else
                        try std.fs.path.join(arena, &.{ item.rel, entry.name });
                    try out.append(arena, child_rel);
                },
                else => {},
            }
        }
    }
}

fn matches_rule_language(path: []const u8, rule_set: *const ast_rules.RuleSet) bool {
    const known = grammars.known_of_path(path) orelse return false;
    const lang: grammars.Builtin = switch (known) {
        .builtin => |b| b,
        .download => return false,
    };
    return rule_set.has_language(lang);
}

fn str_less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}
const MainError = Allocator.Error || Io.Writer.Error || error{Unexpected};

pub fn main(init: std.process.Init) MainError!u8 {
    const io = init.io;
    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var out_buf: [4096]u8 = undefined;
    var err_buf: [1024]u8 = undefined;
    var out_writer = Io.File.stdout().writer(io, &out_buf);
    var err_writer = Io.File.stderr().writer(io, &err_buf);

    const opts = switch (try parse_args(arena, args)) {
        .ok => |o| o,
        .usage_error => |msg| {
            try err_writer.interface.print("ast_lint: {s}\n{s}", .{ msg, USAGE });
            try err_writer.interface.flush();
            return 2;
        },
    };
    if (opts.help) {
        try out_writer.interface.writeAll(USAGE);
        try out_writer.interface.flush();
        return 0;
    }

    const res = try run_lint(arena, io, opts);
    if (res.output.len > 0) {
        try out_writer.interface.writeAll(res.output);
        try out_writer.interface.flush();
    }
    if (res.err_output.len > 0) {
        try err_writer.interface.writeAll(res.err_output);
        try err_writer.interface.flush();
    }
    return res.exit_code;
}

test "ast_lint: parse_args handles flags, targets, and rejects unknown options" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const parsed = switch (try parse_args(arena, &.{
        "ast_lint",
        "--root",
        "sample/repo",
        "--quiet",
        "src/a.zig",
    })) {
        .ok => |o| o,
        .usage_error => return error.TestUnexpectedResult,
    };
    try testing.expectEqualStrings("sample/repo", parsed.root);
    try testing.expectEqualStrings("src/a.zig", parsed.targets[0]);

    switch (try parse_args(arena, &.{ "ast_lint", "--bogus" })) {
        .ok => return error.TestUnexpectedResult,
        .usage_error => {},
    }
    switch (try parse_args(arena, &.{ "ast_lint", "--root" })) {
        .ok => return error.TestUnexpectedResult,
        .usage_error => {},
    }
}

test "ast_lint: exits 0 without .ymir/rules, 1 on errors, 0 on warnings only" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "src/sample.zig",
        .data = "pub fn bad() void {\n    unreachable;\n}\n",
    });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);

    // 1. No .ymir/rules -> exit 0
    const no_rules = try run_lint(arena, testing.io, .{ .root = root });
    try testing.expectEqual(@as(u8, 0), no_rules.exit_code);
    try testing.expectEqual(@as(u32, 0), no_rules.errors);

    // 2. Warning-only rule -> exit 0 with formatted warning
    try tmp.dir.createDirPath(testing.io, ".ymir/rules");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = ".ymir/rules/warn.zon",
        .data =
        \\.{
        \\    .id = "warn-unreachable",
        \\    .lang = .zig,
        \\    .query = "\"unreachable\" @hit",
        \\    .severity = .warn,
        \\    .message = "Avoid unreachable.",
        \\    .replace = "Return an error union.",
        \\}
        ,
    });
    const warn_res = try run_lint(arena, testing.io, .{ .root = root });
    try testing.expectEqual(@as(u8, 0), warn_res.exit_code);
    try testing.expectEqual(@as(u32, 0), warn_res.errors);
    try testing.expectEqual(@as(u32, 1), warn_res.warnings);
    try testing.expect(
        std.mem.find(u8, warn_res.output, "| replace: Return an error union.") != null,
    );

    // 3. Error-severity rule -> exit 1
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = ".ymir/rules/warn.zon",
        .data =
        \\.{
        \\    .id = "err-unreachable",
        \\    .lang = .zig,
        \\    .query = "\"unreachable\" @hit",
        \\    .severity = .err,
        \\    .message = "Avoid unreachable.",
        \\    .replace = "Return an error union.",
        \\}
        ,
    });
    const err_res = try run_lint(arena, testing.io, .{ .root = root });
    try testing.expectEqual(@as(u8, 1), err_res.exit_code);
    try testing.expectEqual(@as(u32, 1), err_res.errors);
    try testing.expect(std.mem.find(u8, err_res.output, "src/sample.zig:2: error:") != null);

    // 4. Invalid rule file -> exit 1 with err_output
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = ".ymir/rules/broken.zon",
        .data = ".{ .id = \"bad\" }",
    });
    const bad_res = try run_lint(arena, testing.io, .{ .root = root });
    try testing.expectEqual(@as(u8, 1), bad_res.exit_code);
    try testing.expect(bad_res.err_output.len > 0);
}
