//! Declarative AST project rules loaded from `.ymir/rules/*.zon`.
//!
//! Each rule specifies a language (`grammars.Builtin`), a Tree-sitter S-expression query, a closed
//! severity (`.err` or `.warn`), a diagnostic message, actionable replacement guidance, optional
//! `inside` / `not_inside` scope filters, and optional `ban_shortcuts` companion queries.
//! Inline suppression comments are intentionally unsupported: every matching AST node is reported.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ts = @import("ts.zig");
const grammars = @import("grammars.zig");
const ast_query = @import("ast_query.zig");
const Finder = @import("../scout/finder.zig");

pub const RULES_DIR_REL = ".ymir/rules";
pub const RULE_FILES_MAX: u32 = 256;
pub const RULES_MAX: u32 = 512;
pub const RULE_FILE_BYTES_MAX: u32 = 256 * 1024;
pub const ID_BYTES_MAX: u32 = 128;
pub const QUERY_BYTES_MAX: u32 = 16 * 1024;
pub const MESSAGE_BYTES_MAX: u32 = 1024;
pub const REPLACE_BYTES_MAX: u32 = 2048;
pub const SCOPE_FILTERS_MAX: u32 = 32;
pub const BAN_SHORTCUTS_MAX: u32 = 32;
pub const SOURCE_BYTES_MAX: u32 = 16 * 1024 * 1024;
pub const VIOLATIONS_PER_FILE_MAX: u32 = 256;
pub const VIOLATIONS_TOTAL_MAX: u32 = 4096;

pub const Severity = enum {
    err,
    warn,

    pub fn wire_name(severity: Severity) []const u8 {
        return switch (severity) {
            .err => "error",
            .warn => "warning",
        };
    }
};

pub const MatchKind = enum {
    rule,
    ban_shortcut,
};

/// Typed ZON schema for one declarative AST rule in `.ymir/rules/*.zon`.
pub const RuleSpec = struct {
    id: []const u8,
    lang: grammars.Builtin,
    query: []const u8,
    severity: Severity,
    message: []const u8,
    replace: []const u8,
    inside: []const []const u8 = &.{},
    not_inside: []const []const u8 = &.{},
    ban_shortcuts: []const []const u8 = &.{},
};

pub const CompiledPattern = struct {
    compiled: ast_query.CompiledQuery,
    literals: []const []const u8,
};

pub const CompiledRule = struct {
    id: []const u8,
    lang: grammars.Builtin,
    severity: Severity,
    message: []const u8,
    replace: []const u8,
    inside: []const []const u8,
    not_inside: []const []const u8,
    primary: CompiledPattern,
    shortcuts: []CompiledPattern,

    fn deinit_queries(rule: *CompiledRule) void {
        rule.primary.compiled.deinit();
        for (rule.shortcuts) |*shortcut| shortcut.compiled.deinit();
    }
};

pub const RuleSet = struct {
    rules: []CompiledRule = &.{},
    languages: std.EnumSet(grammars.Builtin) = .empty,

    pub const empty: RuleSet = .{};

    pub fn is_empty(set: *const RuleSet) bool {
        return set.rules.len == 0;
    }

    pub fn has_language(set: *const RuleSet, lang: grammars.Builtin) bool {
        return set.languages.contains(lang);
    }

    pub fn deinit(set: *RuleSet) void {
        for (set.rules) |*rule| rule.deinit_queries();
        set.* = undefined;
    }
};

pub const LoadErrorKind = enum {
    zon_parse,
    invalid_field,
    duplicate_id,
    query_compile,
    no_captures,
    limit_exceeded,
    io_error,
};

pub const LoadIssue = struct {
    path: []const u8,
    rule_id: []const u8 = "",
    kind: LoadErrorKind,
    message: []const u8,
};

pub const LoadOutcome = union(enum) {
    ok: RuleSet,
    failed: LoadIssue,
};

pub const Violation = struct {
    path: []const u8,
    line: u32,
    end_line: u32,
    rule_id: []const u8,
    severity: Severity,
    kind: MatchKind = .rule,
    message: []const u8,
    replace: []const u8,
};

pub const Counts = struct {
    errors: u32 = 0,
    warnings: u32 = 0,
};

pub const EvalOptions = struct {
    defs: []const Finder.Def = &.{},
    violations_max: u32 = VIOLATIONS_PER_FILE_MAX,
};

/// Reusable Tree-sitter parser across multiple files. Lazily allocates the C parser on the first
/// file that passes language and literal pre-filtering.
pub const Evaluator = struct {
    parser: ?*ts.Parser = null,

    pub const empty: Evaluator = .{};

    pub fn deinit(eval: *Evaluator) void {
        if (eval.parser) |p| ts.ts_parser_delete(p);
        eval.* = undefined;
    }

    /// Evaluates matching rules in `set` against `source`. Returns empty immediately when no rule
    /// targets `lang` or when literal pre-filtering proves no rule can match.
    pub fn evaluate_source(
        eval: *Evaluator,
        arena: Allocator,
        set: *const RuleSet,
        lang: grammars.Builtin,
        path: []const u8,
        source: []const u8,
        options: EvalOptions,
    ) Allocator.Error![]const Violation {
        if (!set.has_language(lang)) return &.{};
        if (source.len == 0 or source.len > SOURCE_BYTES_MAX) return &.{};
        if (options.violations_max == 0) return &.{};
        if (!any_rule_passes_prefilter(set.rules, lang, source)) return &.{};

        const parser = eval.ensure_parser() orelse return &.{};
        const grammar = grammars.builtin_grammar(lang);
        if (!ts.ts_parser_set_language(parser, grammar.language)) return &.{};
        ts.ts_parser_reset(parser);

        const tree = ts.ts_parser_parse_string(
            parser,
            null,
            source.ptr,
            @intCast(source.len),
        ) orelse return &.{};
        defer ts.ts_tree_delete(tree);

        var out: std.ArrayList(Violation) = .empty;
        for (set.rules) |rule| {
            if (rule.lang != lang) continue;
            if (out.items.len >= options.violations_max) break;
            try eval_pattern(
                arena,
                &out,
                rule,
                rule.primary,
                .rule,
                tree,
                source,
                path,
                options,
            );
            for (rule.shortcuts) |shortcut| {
                if (out.items.len >= options.violations_max) break;
                try eval_pattern(
                    arena,
                    &out,
                    rule,
                    shortcut,
                    .ban_shortcut,
                    tree,
                    source,
                    path,
                    options,
                );
            }
        }
        std.mem.sort(Violation, out.items, {}, violation_less);
        return out.items;
    }

    fn ensure_parser(eval: *Evaluator) ?*ts.Parser {
        if (eval.parser) |p| return p;
        eval.parser = ts.ts_parser_new();
        return eval.parser;
    }
};

/// Parses and compiles one `.zon` rule file (single `RuleSpec` or list of `RuleSpec` entries).
pub fn parse_zon(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
) Allocator.Error!LoadOutcome {
    var compiled: std.ArrayList(CompiledRule) = .empty;
    var languages: std.EnumSet(grammars.Builtin) = .empty;
    var seen_ids: std.StringHashMapUnmanaged(void) = .empty;
    if (try parse_and_compile_file(
        arena,
        path,
        source,
        &compiled,
        &languages,
        &seen_ids,
    )) |issue| {
        deinit_rule_list(compiled.items);
        return .{ .failed = issue };
    }
    return .{ .ok = .{ .rules = compiled.items, .languages = languages } };
}

/// Loads and compiles all `*.zon` files from `<root>/.ymir/rules`.
/// Returns an empty `RuleSet` without error when `.ymir/rules` does not exist.
pub fn load_from_root(
    arena: Allocator,
    io: Io,
    root: []const u8,
) Allocator.Error!LoadOutcome {
    if (root.len == 0) return .{ .ok = .empty };
    const dir_path = try std.fs.path.join(arena, &.{ root, RULES_DIR_REL });
    return load_from_dir(arena, io, dir_path);
}

/// Loads and compiles all `*.zon` files directly inside `dir_path`.
/// Returns an empty `RuleSet` without error when `dir_path` does not exist.
pub fn load_from_dir(
    arena: Allocator,
    io: Io,
    dir_path: []const u8,
) Allocator.Error!LoadOutcome {
    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return .{ .ok = .empty },
        else => return .{ .failed = .{
            .path = dir_path,
            .kind = .io_error,
            .message = try std.fmt.allocPrint(arena, "cannot open rules dir: {t}", .{err}),
        } },
    };
    defer dir.close(io);

    var names: std.ArrayList([]const u8) = .empty;
    var iter = dir.iterate();
    while (iter.next(io) catch |err| {
        return .{ .failed = .{
            .path = dir_path,
            .kind = .io_error,
            .message = try std.fmt.allocPrint(arena, "cannot read rules dir: {t}", .{err}),
        } };
    }) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".zon")) continue;
        if (names.items.len >= RULE_FILES_MAX) {
            return .{ .failed = .{
                .path = dir_path,
                .kind = .limit_exceeded,
                .message = try std.fmt.allocPrint(
                    arena,
                    "too many rule files (max {d})",
                    .{RULE_FILES_MAX},
                ),
            } };
        }
        try names.append(arena, try arena.dupe(u8, entry.name));
    }
    if (names.items.len == 0) return .{ .ok = .empty };
    std.mem.sort([]const u8, names.items, {}, str_less);

    var compiled: std.ArrayList(CompiledRule) = .empty;
    var languages: std.EnumSet(grammars.Builtin) = .empty;
    var seen_ids: std.StringHashMapUnmanaged(void) = .empty;

    for (names.items) |name| {
        const rel_path = try std.fs.path.join(arena, &.{ RULES_DIR_REL, name });
        const content = dir.readFileAlloc(
            io,
            name,
            arena,
            .limited(RULE_FILE_BYTES_MAX),
        ) catch |err| {
            deinit_rule_list(compiled.items);
            return .{ .failed = .{
                .path = rel_path,
                .kind = if (err == error.StreamTooLong) .limit_exceeded else .io_error,
                .message = try std.fmt.allocPrint(arena, "cannot read rule file: {t}", .{err}),
            } };
        };
        if (try parse_and_compile_file(
            arena,
            rel_path,
            content,
            &compiled,
            &languages,
            &seen_ids,
        )) |issue| {
            deinit_rule_list(compiled.items);
            return .{ .failed = issue };
        }
    }
    return .{ .ok = .{ .rules = compiled.items, .languages = languages } };
}

/// Convenience one-shot evaluation of `source` against `set`.
pub fn evaluate_source(
    arena: Allocator,
    set: *const RuleSet,
    lang: grammars.Builtin,
    path: []const u8,
    source: []const u8,
) Allocator.Error![]const Violation {
    var eval: Evaluator = .empty;
    defer eval.deinit();
    return eval.evaluate_source(arena, set, lang, path, source, .{});
}

/// Evaluates one file under `root`. Skips I/O completely when `set` has no rules for the file's
/// grammar.
pub fn evaluate_file(
    arena: Allocator,
    io: Io,
    root: []const u8,
    set: *const RuleSet,
    eval: *Evaluator,
    rel_path: []const u8,
) Allocator.Error![]const Violation {
    if (set.is_empty()) return &.{};
    const known = grammars.known_of_path(rel_path) orelse return &.{};
    const lang: grammars.Builtin = switch (known) {
        .builtin => |b| b,
        .download => return &.{},
    };
    if (!set.has_language(lang)) return &.{};

    const full_path = if (std.fs.path.isAbsolute(rel_path) or root.len == 0)
        rel_path
    else
        try std.fs.path.join(arena, &.{ root, rel_path });
    const source = Io.Dir.cwd().readFileAlloc(
        io,
        full_path,
        arena,
        .limited(SOURCE_BYTES_MAX),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    return eval.evaluate_source(arena, set, lang, rel_path, source, .{});
}

pub fn count_severities(violations: []const Violation) Counts {
    var counts: Counts = .{};
    for (violations) |v| {
        switch (v.severity) {
            .err => counts.errors += 1,
            .warn => counts.warnings += 1,
        }
    }
    return counts;
}

/// Formats one violation as a single diagnostic line with actionable replacement guidance.
pub fn format_violation(arena: Allocator, v: Violation) Allocator.Error![]const u8 {
    assert(v.line > 0);
    const tag = switch (v.kind) {
        .rule => "",
        .ban_shortcut => " [banned shortcut]",
    };
    return std.fmt.allocPrint(
        arena,
        "{s}:{d}: {s}: [{s}] {s}{s} | replace: {s}",
        .{ v.path, v.line, v.severity.wire_name(), v.rule_id, v.message, tag, v.replace },
    );
}

/// Formats a section report matching `check_items.parse` ("ast_rules LABEL: N errors, M warnings").
/// Returns empty when `violations` is empty.
pub fn format_report(
    arena: Allocator,
    label: []const u8,
    violations: []const Violation,
) Allocator.Error![]const u8 {
    if (violations.len == 0) return "";
    const sorted = try arena.dupe(Violation, violations);
    std.mem.sort(Violation, sorted, {}, violation_less);
    const counts = count_severities(sorted);

    var out: std.ArrayList(u8) = .empty;
    try out.print(
        arena,
        "ast_rules {s}: {d} errors, {d} warnings\n",
        .{ label, counts.errors, counts.warnings },
    );
    for (sorted) |v| {
        const line = try format_violation(arena, v);
        try out.appendSlice(arena, line);
        try out.append(arena, '\n');
    }
    return out.items;
}

fn parse_and_compile_file(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    compiled: *std.ArrayList(CompiledRule),
    languages: *std.EnumSet(grammars.Builtin),
    seen_ids: *std.StringHashMapUnmanaged(void),
) Allocator.Error!?LoadIssue {
    if (source.len > RULE_FILE_BYTES_MAX) {
        return .{
            .path = path,
            .kind = .limit_exceeded,
            .message = try std.fmt.allocPrint(
                arena,
                "rule file exceeds {d} bytes",
                .{RULE_FILE_BYTES_MAX},
            ),
        };
    }
    const source_z = try arena.dupeSentinel(u8, source, 0);
    const specs: []const RuleSpec = if (zon_is_list(source_z)) blk: {
        var diag: std.zon.parse.Diagnostics = undefined;
        break :blk std.zon.parse.fromSlice([]const RuleSpec, .{
            .gpa = arena,
            .arena = arena,
            .source = source_z,
            .diagnostics = &diag,
            .ignore_unknown_fields = false,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ParseZon => return .{
                .path = path,
                .kind = .zon_parse,
                .message = try std.fmt.allocPrint(arena, "{f}", .{diag.fmt(path)}),
            },
        };
    } else blk: {
        var diag: std.zon.parse.Diagnostics = undefined;
        const single = std.zon.parse.fromSlice(RuleSpec, .{
            .gpa = arena,
            .arena = arena,
            .source = source_z,
            .diagnostics = &diag,
            .ignore_unknown_fields = false,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ParseZon => return .{
                .path = path,
                .kind = .zon_parse,
                .message = try std.fmt.allocPrint(arena, "{f}", .{diag.fmt(path)}),
            },
        };
        const slice = try arena.alloc(RuleSpec, 1);
        slice[0] = single;
        break :blk slice;
    };

    for (specs) |spec| {
        if (compiled.items.len >= RULES_MAX) {
            return .{
                .path = path,
                .rule_id = spec.id,
                .kind = .limit_exceeded,
                .message = try std.fmt.allocPrint(
                    arena,
                    "too many rules (max {d})",
                    .{RULES_MAX},
                ),
            };
        }
        if (try validate_spec(arena, path, spec, seen_ids)) |issue| return issue;
        const rule_or_issue = try compile_spec(arena, path, spec);
        switch (rule_or_issue) {
            .ok => |rule| {
                try seen_ids.put(arena, rule.id, {});
                languages.insert(rule.lang);
                try compiled.append(arena, rule);
            },
            .failed => |issue| return issue,
        }
    }
    return null;
}

/// Detects whether a ZON file starts with a list of structs (`.{}` or `.{ .{ ... } }`) rather
/// than a single rule struct (`.{ .id = ... }`).
fn zon_is_list(source_z: [:0]const u8) bool {
    var tok: std.zig.Tokenizer = .init(source_z);
    if (tok.next().tag != .period) return false;
    if (tok.next().tag != .l_brace) return false;
    const third = tok.next().tag;
    if (third == .r_brace) return true;
    if (third != .period) return false;
    return tok.next().tag == .l_brace;
}

fn validate_spec(
    arena: Allocator,
    path: []const u8,
    spec: RuleSpec,
    seen_ids: *const std.StringHashMapUnmanaged(void),
) Allocator.Error!?LoadIssue {
    const id = std.mem.trim(u8, spec.id, &std.ascii.whitespace);
    if (id.len == 0 or id.len != spec.id.len or id.len > ID_BYTES_MAX) {
        return .{
            .path = path,
            .rule_id = spec.id,
            .kind = .invalid_field,
            .message = "rule `id` must be nonempty without leading/trailing whitespace",
        };
    }
    for (id) |ch| {
        if (std.ascii.isWhitespace(ch)) {
            return .{
                .path = path,
                .rule_id = spec.id,
                .kind = .invalid_field,
                .message = "rule `id` must not contain whitespace",
            };
        }
    }
    if (seen_ids.contains(id)) {
        return .{
            .path = path,
            .rule_id = id,
            .kind = .duplicate_id,
            .message = try std.fmt.allocPrint(arena, "duplicate rule id `{s}`", .{id}),
        };
    }
    if (trimmed_empty(spec.query) or spec.query.len > QUERY_BYTES_MAX) {
        return .{
            .path = path,
            .rule_id = id,
            .kind = .invalid_field,
            .message = "rule `query` must be a nonempty Tree-sitter S-expression",
        };
    }
    if (trimmed_empty(spec.message) or spec.message.len > MESSAGE_BYTES_MAX) {
        return .{
            .path = path,
            .rule_id = id,
            .kind = .invalid_field,
            .message = "rule `message` must be nonempty",
        };
    }
    if (trimmed_empty(spec.replace) or spec.replace.len > REPLACE_BYTES_MAX) {
        return .{
            .path = path,
            .rule_id = id,
            .kind = .invalid_field,
            .message = "rule `replace` must provide actionable replacement guidance",
        };
    }
    if (spec.inside.len > SCOPE_FILTERS_MAX or spec.not_inside.len > SCOPE_FILTERS_MAX) {
        return .{
            .path = path,
            .rule_id = id,
            .kind = .limit_exceeded,
            .message = try std.fmt.allocPrint(
                arena,
                "scope filter list exceeds max {d}",
                .{SCOPE_FILTERS_MAX},
            ),
        };
    }
    for (spec.inside) |entry| {
        if (trimmed_empty(entry)) {
            return .{
                .path = path,
                .rule_id = id,
                .kind = .invalid_field,
                .message = "rule `inside` filter entries must be nonempty",
            };
        }
    }
    for (spec.not_inside) |entry| {
        if (trimmed_empty(entry)) {
            return .{
                .path = path,
                .rule_id = id,
                .kind = .invalid_field,
                .message = "rule `not_inside` filter entries must be nonempty",
            };
        }
    }
    if (spec.ban_shortcuts.len > BAN_SHORTCUTS_MAX) {
        return .{
            .path = path,
            .rule_id = id,
            .kind = .limit_exceeded,
            .message = try std.fmt.allocPrint(
                arena,
                "rule `ban_shortcuts` exceeds max {d}",
                .{BAN_SHORTCUTS_MAX},
            ),
        };
    }
    for (spec.ban_shortcuts) |entry| {
        if (trimmed_empty(entry) or entry.len > QUERY_BYTES_MAX) {
            return .{
                .path = path,
                .rule_id = id,
                .kind = .invalid_field,
                .message = "rule `ban_shortcuts` entries must be nonempty S-expressions",
            };
        }
    }
    return null;
}

const CompileRuleOutcome = union(enum) {
    ok: CompiledRule,
    failed: LoadIssue,
};

fn compile_spec(
    arena: Allocator,
    path: []const u8,
    spec: RuleSpec,
) Allocator.Error!CompileRuleOutcome {
    const language = grammars.builtin_grammar(spec.lang).language;
    var primary = switch (try compile_pattern(arena, path, spec.id, language, spec.query)) {
        .ok => |p| p,
        .failed => |issue| return .{ .failed = issue },
    };
    errdefer primary.compiled.deinit();

    const shortcuts = try arena.alloc(CompiledPattern, spec.ban_shortcuts.len);
    var built: usize = 0;
    errdefer {
        for (shortcuts[0..built]) |*s| s.compiled.deinit();
    }
    for (spec.ban_shortcuts, 0..) |shortcut_src, idx| {
        switch (try compile_pattern(arena, path, spec.id, language, shortcut_src)) {
            .ok => |p| {
                shortcuts[idx] = p;
                built += 1;
            },
            .failed => |issue| {
                for (shortcuts[0..built]) |*s| s.compiled.deinit();
                primary.compiled.deinit();
                return .{ .failed = issue };
            },
        }
    }
    return .{ .ok = .{
        .id = spec.id,
        .lang = spec.lang,
        .severity = spec.severity,
        .message = spec.message,
        .replace = spec.replace,
        .inside = spec.inside,
        .not_inside = spec.not_inside,
        .primary = primary,
        .shortcuts = shortcuts,
    } };
}

const CompilePatternOutcome = union(enum) {
    ok: CompiledPattern,
    failed: LoadIssue,
};

fn compile_pattern(
    arena: Allocator,
    path: []const u8,
    rule_id: []const u8,
    language: *const ts.Language,
    source: []const u8,
) Allocator.Error!CompilePatternOutcome {
    switch (try ast_query.compile(arena, language, source)) {
        .ok => |compiled_val| {
            var compiled = compiled_val;
            if (compiled.capture_names.len == 0) {
                compiled.deinit();
                return .{ .failed = .{
                    .path = path,
                    .rule_id = rule_id,
                    .kind = .no_captures,
                    .message = "AST rule query must define at least one @capture",
                } };
            }
            const literals = try ast_query.extract_literals(arena, source);
            return .{ .ok = .{ .compiled = compiled, .literals = literals } };
        },
        .failed => |failure| return .{ .failed = .{
            .path = path,
            .rule_id = rule_id,
            .kind = .query_compile,
            .message = failure.message,
        } },
    }
}

fn any_rule_passes_prefilter(
    rules: []const CompiledRule,
    lang: grammars.Builtin,
    source: []const u8,
) bool {
    for (rules) |rule| {
        if (rule.lang != lang) continue;
        if (ast_query.file_passes_prefilter(source, rule.primary.literals)) return true;
        for (rule.shortcuts) |shortcut| {
            if (ast_query.file_passes_prefilter(source, shortcut.literals)) return true;
        }
    }
    return false;
}

fn eval_pattern(
    arena: Allocator,
    out: *std.ArrayList(Violation),
    rule: CompiledRule,
    pattern: CompiledPattern,
    kind: MatchKind,
    tree: *const ts.Tree,
    source: []const u8,
    path: []const u8,
    options: EvalOptions,
) Allocator.Error!void {
    if (!ast_query.file_passes_prefilter(source, pattern.literals)) return;
    assert(out.items.len <= options.violations_max);
    const remaining: u32 = options.violations_max - @as(u32, @intCast(out.items.len));
    if (remaining == 0) return;

    const matches = try ast_query.execute(
        arena,
        pattern.compiled,
        tree,
        source,
        path,
        options.defs,
        .{
            .inside = rule.inside,
            .not_inside = rule.not_inside,
            .matches_max = remaining,
        },
    );
    for (matches) |m| {
        if (out.items.len >= options.violations_max) break;
        if (has_duplicate_violation(out.items, path, m.line, rule.id, kind)) continue;
        try out.append(arena, .{
            .path = path,
            .line = m.line,
            .end_line = m.end_line,
            .rule_id = rule.id,
            .severity = rule.severity,
            .kind = kind,
            .message = rule.message,
            .replace = rule.replace,
        });
    }
}

fn has_duplicate_violation(
    existing: []const Violation,
    path: []const u8,
    line: u32,
    rule_id: []const u8,
    kind: MatchKind,
) bool {
    for (existing) |v| {
        if (v.line == line and v.kind == kind and
            std.mem.eql(u8, v.rule_id, rule_id) and std.mem.eql(u8, v.path, path))
        {
            return true;
        }
    }
    return false;
}

fn deinit_rule_list(rules: []CompiledRule) void {
    for (rules) |*rule| rule.deinit_queries();
}

fn trimmed_empty(s: []const u8) bool {
    return std.mem.trim(u8, s, &std.ascii.whitespace).len == 0;
}

fn str_less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

pub fn violation_less(_: void, a: Violation, b: Violation) bool {
    const path_ord = std.mem.order(u8, a.path, b.path);
    if (path_ord != .eq) return path_ord == .lt;
    if (a.line != b.line) return a.line < b.line;
    if (a.end_line != b.end_line) return a.end_line < b.end_line;
    const id_ord = std.mem.order(u8, a.rule_id, b.rule_id);
    if (id_ord != .eq) return id_ord == .lt;
    return @backingInt(a.kind) < @backingInt(b.kind);
}
