//! Repository lint: enforces language, embed, forbidden-word, and function-naming rules across
//! tracked repository files.
//!
//!   repo_lint [PATH...]           check tracked files (all when PATH is empty)
//!   repo_lint --quiet [PATH...]   print only fail hits (silent on exit 0; used by check steps)
//!
//! Rules:
//! - `script_file` (fail): tracked `*.lua` or `*.sh` outside the explicit allowlist.
//! - `embed_lua` (fail): `@embedFile` of a `.lua` file outside test files and explicit allowlist.
//! - `forbidden_word` (fail): listed words (`common.FORBIDDEN_WORDS`) in Zig comments or skills,
//!   ratcheted against `tools/repo_lint_allow.zon` so no new hit can be added.
//! - `direct_process_spawn` (fail): direct `std.process.spawn`, `std.process.run`, or
//!   `common.run` in `tools/` or `*_test.zig` outside the named allowlist (route through
//!   `shared/safe_root.zig` isolated-spawn helpers).
//! - `lua_tostring` (fail): Lua `tostring(` in `server/src/prompts/`, `.agents/skills/`,
//!   `.ymir/workflows/`, or `examples/` (lesson 414; `"never tostring("` prose is allowed).
//! - `camel_case_fn` (review): camelCase Zig function declarations (non-failing; `extern fn`
//!   foreign ABI declarations are skipped).
//!
//! Exit 0 with no fail hit, 1 with any fail hit, 2 on usage or I/O error.
const std = @import("std");
const common = @import("gate/common.zig");
const Io = std.Io;

pub const Level = enum { fail, review };

pub const Rule = enum {
    script_file,
    embed_lua,
    forbidden_word,
    direct_process_spawn,
    lua_tostring,
    camel_case_fn,

    pub fn level(rule: Rule) Level {
        return switch (rule) {
            .script_file,
            .embed_lua,
            .forbidden_word,
            .direct_process_spawn,
            .lua_tostring,
            => .fail,
            .camel_case_fn => .review,
        };
    }
};

pub const Counts = std.enums.EnumArray(Rule, u32);

pub const AllowEntry = struct {
    path: []const u8,
    forbidden_word: u32 = 0,
};

const FORBIDDEN_ALLOW: []const AllowEntry = @import("repo_lint_allow.zon");

/// Folders where tracked `*.lua` files are permitted (project workflow blueprints, user examples,
/// VM parity/script tests, and test fixtures). Tracked `*.sh` files are forbidden everywhere.
const ALLOWED_LUA_PREFIXES = [_][]const u8{
    ".ymir/workflows/",
    "examples/plugins/",
    "examples/workflows/",
    "server/tests/parity/",
    "server/tests/script/",
    "server/src/codemode/testdata/",
    "server/src/runner/testdata/",
};

/// Exact tracked `*.lua` files permitted outside `ALLOWED_LUA_PREFIXES`.
const ALLOWED_LUA_FILES = [_][]const u8{
    "tools/codemode_bench_chunks.lua",
};

/// Exact non-test Zig files permitted to `@embedFile` a `.lua` file.
const ALLOWED_EMBED_LUA_FILES = [_][]const u8{
    "tools/codemode_bench.zig",
};

/// Sorted allowlist of `tools/` files permitted to invoke `std.process.spawn`, `std.process.run`,
/// or `common.run` directly: `gate.zig` (which sanitizes its cloned build environment), the shared
/// `common.run` wrapper, and pure git/release helpers.
const ALLOWED_DIRECT_PROCESS_FILES = [_][]const u8{
    "tools/backend_conformance.zig",
    "tools/bench_arm.zig",
    "tools/codemode_eval.zig",
    "tools/codemode_eval_oss.zig",
    "tools/compile_shaders.zig",
    "tools/diff_lint.zig",
    "tools/gate/common.zig",
    "tools/gate/gate.zig",
    "tools/gate/headless_check.zig",
    "tools/gate/headless_fixture.zig",
    "tools/gate/triage.zig",
    "tools/gui_idle.zig",
    "tools/gui_pacing_probe.zig",
    "tools/gui_scroll_probe.zig",
    "tools/merge_plan.zig",
    "tools/profile_routes.zig",
    "tools/release/main.zig",
    "tools/repo_lint.zig",
    "tools/run_bin.zig",
    "tools/text_detect.zig",
    "tools/threaded_patch.zig",
    "tools/verify_table.zig",
};
const SKILLS_PREFIX = ".agents/skills/";
const PROMPTS_PREFIX = "server/src/prompts/";
const LUA_TOSTRING_SCRIPT_PREFIXES = [_][]const u8{
    ".ymir/workflows/",
    "examples/",
};
const LUA_TOSTRING_NEEDLE = "to" ++ "string(";
const NEVER_PREFIX = "never ";
const GIT_LIST_BYTES_MAX = 16 * 1024 * 1024;
const SOURCE_BYTES_MAX = 16 * 1024 * 1024;
const TRACKED_FILES_MAX = 200_000;
const GIT_SECONDS_MAX = 120;
const EMBED_FILE_BUILTIN = "@embedFile";
const CliFlag = enum {
    quiet,
    end_flags,

    const MAP = std.StaticStringMap(CliFlag).initComptime(.{
        .{ "--quiet", .quiet },
        .{ "--", .end_flags },
    });
};

const CliOptions = struct {
    quiet: bool = false,
    paths: []const []const u8 = &.{},
};

fn parse_args(arena: std.mem.Allocator, args: []const []const u8) !CliOptions {
    var quiet = false;
    var flags_done = false;
    var paths: std.ArrayList([]const u8) = .empty;
    for (args[1..]) |arg| {
        if (!flags_done and std.mem.startsWith(u8, arg, "-")) {
            const flag = CliFlag.MAP.get(arg) orelse return error.Usage;
            switch (flag) {
                .quiet => quiet = true,
                .end_flags => flags_done = true,
            }
            continue;
        }
        if (arg.len == 0) return error.Usage;
        try paths.append(arena, arg);
    }
    return .{ .quiet = quiet, .paths = try paths.toOwnedSlice(arena) };
}

fn build_git_argv(arena: std.mem.Allocator, paths: []const []const u8) ![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ "git", "ls-files", "-z" });
    if (paths.len > 0) {
        try argv.append(arena, "--");
        try argv.appendSlice(arena, paths);
    }
    return try argv.toOwnedSlice(arena);
}

const ScriptStatus = enum {
    ok,
    disallowed_lua,
    disallowed_sh,
};

pub const Hit = struct {
    rule: Rule,
    line: u32,
    detail: []const u8,
};

pub const FileScan = struct {
    hits: std.ArrayList(Hit) = .empty,
    forbidden: std.ArrayList(Hit) = .empty,

    pub fn deinit(self: *FileScan, gpa: std.mem.Allocator) void {
        self.hits.deinit(gpa);
        self.forbidden.deinit(gpa);
    }
};

pub const Report = struct {
    counts: Counts = .initFill(0),
    quiet: bool = false,

    pub fn fail_total(self: *const Report) u32 {
        var total: u32 = 0;
        for (std.enums.values(Rule)) |rule| {
            if (rule.level() == .fail) total += self.counts.get(rule);
        }
        return total;
    }

    pub fn review_total(self: *const Report) u32 {
        var total: u32 = 0;
        for (std.enums.values(Rule)) |rule| {
            if (rule.level() == .review) total += self.counts.get(rule);
        }
        return total;
    }

    pub fn emit(
        self: *Report,
        out: ?*Io.Writer,
        path: []const u8,
        rule: Rule,
        line: u32,
        detail: []const u8,
    ) Io.Writer.Error!void {
        self.counts.set(rule, self.counts.get(rule) + 1);
        const writer = out orelse return;
        if (self.quiet and rule.level() != .fail) return;
        if (line > 0) {
            try writer.print("{s}:{d}: {t} ({t}): {s}\n", .{
                path, line, rule, rule.level(), detail,
            });
        } else {
            try writer.print("{s}: {t} ({t}): {s}\n", .{
                path, rule, rule.level(), detail,
            });
        }
    }

    pub fn apply_forbidden(
        self: *Report,
        out: ?*Io.Writer,
        path: []const u8,
        hits: []const Hit,
        allowed: u32,
    ) Io.Writer.Error!void {
        const actual: u32 = @intCast(hits.len);
        if (actual <= allowed) {
            if (!self.quiet and actual < allowed) {
                if (out) |writer| {
                    try writer.print(
                        "{s}: forbidden_word (note): {d} hits < allowlist {d}; " ++
                            "lower tools/repo_lint_allow.zon\n",
                        .{ path, actual, allowed },
                    );
                }
            }
            return;
        }
        const excess = actual - allowed;
        self.counts.set(.forbidden_word, self.counts.get(.forbidden_word) + excess);
        const writer = out orelse return;
        for (hits) |hit| {
            try writer.print("{s}:{d}: forbidden_word (fail): \"{s}\"\n", .{
                path, hit.line, hit.detail,
            });
        }
        if (allowed > 0) {
            try writer.print(
                "{s}: forbidden_word (fail): {d} hits exceed allowlist limit {d}\n",
                .{ path, actual, allowed },
            );
        }
    }

    pub fn write_summary(self: *const Report, out: *Io.Writer) Io.Writer.Error!void {
        if (self.quiet and self.fail_total() == 0) return;
        try out.print(
            "repo_lint: {d} fail, {d} review " ++
                "(script_file={d} embed_lua={d} forbidden_word={d} " ++
                "direct_process_spawn={d} lua_tostring={d} camel_case_fn={d})\n",
            .{
                self.fail_total(),
                self.review_total(),
                self.counts.get(.script_file),
                self.counts.get(.embed_lua),
                self.counts.get(.forbidden_word),
                self.counts.get(.direct_process_spawn),
                self.counts.get(.lua_tostring),
                self.counts.get(.camel_case_fn),
            },
        );
    }
};

fn ends_with_ignore_case(text: []const u8, suffix: []const u8) bool {
    if (text.len < suffix.len) return false;
    return std.ascii.eqlIgnoreCase(text[text.len - suffix.len ..], suffix);
}

fn check_script_path(path: []const u8) ScriptStatus {
    if (ends_with_ignore_case(path, ".sh")) return .disallowed_sh;
    if (!ends_with_ignore_case(path, ".lua")) return .ok;
    for (ALLOWED_LUA_FILES) |allowed| {
        if (std.mem.eql(u8, path, allowed)) return .ok;
    }
    for (ALLOWED_LUA_PREFIXES) |prefix| {
        if (std.mem.startsWith(u8, path, prefix)) return .ok;
    }
    return .disallowed_lua;
}

fn is_embed_lua_allowed(path: []const u8) bool {
    if (std.mem.endsWith(u8, path, "_test.zig")) return true;
    if (std.mem.startsWith(u8, path, "server/tests/")) return true;
    for (ALLOWED_EMBED_LUA_FILES) |allowed| {
        if (std.mem.eql(u8, path, allowed)) return true;
    }
    return false;
}

fn is_lua_tostring_zig_path(path: []const u8) bool {
    return std.mem.startsWith(u8, path, PROMPTS_PREFIX);
}

fn is_lua_tostring_script_path(path: []const u8) bool {
    if (!ends_with_ignore_case(path, ".lua")) return false;
    for (LUA_TOSTRING_SCRIPT_PREFIXES) |prefix| {
        if (std.mem.startsWith(u8, path, prefix)) return true;
    }
    return false;
}

fn has_lua_tostring(text: []const u8) bool {
    var from: usize = 0;
    while (std.mem.findPos(u8, text, from, LUA_TOSTRING_NEEDLE)) |start| : (from = start + 1) {
        const left_ok = start == 0 or !(std.ascii.isAlphanumeric(text[start - 1]) or
            text[start - 1] == '_');
        if (!left_ok) continue;
        if (start >= NEVER_PREFIX.len and
            std.ascii.eqlIgnoreCase(text[start - NEVER_PREFIX.len .. start], NEVER_PREFIX))
        {
            continue;
        }
        return true;
    }
    return false;
}
fn needs_isolated_process_check(path: []const u8) bool {
    const in_scope = std.mem.startsWith(u8, path, "tools/") or
        std.mem.endsWith(u8, path, "_test.zig");
    if (!in_scope) return false;
    var lo: usize = 0;
    var hi: usize = ALLOWED_DIRECT_PROCESS_FILES.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        switch (std.mem.order(u8, path, ALLOWED_DIRECT_PROCESS_FILES[mid])) {
            .eq => return false,
            .lt => hi = mid,
            .gt => lo = mid + 1,
        }
    }
    return true;
}

fn allow_forbidden_budget(path: []const u8) u32 {
    var lo: usize = 0;
    var hi: usize = FORBIDDEN_ALLOW.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        switch (std.mem.order(u8, path, FORBIDDEN_ALLOW[mid].path)) {
            .eq => return FORBIDDEN_ALLOW[mid].forbidden_word,
            .lt => hi = mid,
            .gt => lo = mid + 1,
        }
    }
    return 0;
}

fn is_camel_case(name: []const u8) bool {
    if (name.len < 2 or !std.ascii.isLower(name[0])) return false;
    for (name[1..]) |c| {
        if (std.ascii.isUpper(c)) return true;
    }
    return false;
}

fn strip_quoted_ident(raw: []const u8) []const u8 {
    if (raw.len >= 3 and std.mem.startsWith(u8, raw, "@\"") and raw[raw.len - 1] == '"') {
        return raw[2 .. raw.len - 1];
    }
    return raw;
}

fn unquote_string(raw: []const u8) ?[]const u8 {
    if (raw.len < 2 or raw[0] != '"' or raw[raw.len - 1] != '"') return null;
    return raw[1 .. raw.len - 1];
}

fn count_newlines(slice: []const u8) u32 {
    var n: u32 = 0;
    for (slice) |c| {
        if (c == '\n') n += 1;
    }
    return n;
}

fn check_forbidden_line(
    gpa: std.mem.Allocator,
    scratch: *std.ArrayList(u8),
    out: *std.ArrayList(Hit),
    line_num: u32,
    text: []const u8,
) std.mem.Allocator.Error!void {
    scratch.clearRetainingCapacity();
    try scratch.ensureUnusedCapacity(gpa, text.len);
    for (text) |c| scratch.appendAssumeCapacity(std.ascii.toLower(c));
    const low = scratch.items;
    for (common.FORBIDDEN_WORDS) |word| {
        if (common.find_bounded(low, word, common.is_alnum) != null) {
            try out.append(gpa, .{
                .rule = .forbidden_word,
                .line = line_num,
                .detail = word,
            });
        }
    }
}

/// Scans the inter-token gap (whitespace and `//` line comments) and updates `line`.
fn scan_gap_comments(
    gpa: std.mem.Allocator,
    scratch: *std.ArrayList(u8),
    out: *std.ArrayList(Hit),
    line: *u32,
    gap: []const u8,
) std.mem.Allocator.Error!void {
    var pos: usize = 0;
    while (pos < gap.len) {
        const nl = std.mem.findScalarPos(u8, gap, pos, '\n');
        const seg_end = nl orelse gap.len;
        const seg = gap[pos..seg_end];
        if (std.mem.find(u8, seg, "//")) |cpos| {
            try check_forbidden_line(gpa, scratch, out, line.*, seg[cpos..]);
        }
        if (nl) |idx| {
            line.* += 1;
            pos = idx + 1;
        } else {
            break;
        }
    }
}

const EmbedState = enum { idle, after_builtin, after_lparen };
const FnState = enum { idle, after_extern, after_extern_abi, after_fn };
const SpawnState = enum { idle, after_process, after_process_dot, after_common, after_common_dot };

const DirectProcessIdent = enum {
    process,
    common,
    spawn,
    run,

    const MAP = std.StaticStringMap(DirectProcessIdent).initComptime(.{
        .{ "process", .process },
        .{ "common", .common },
        .{ "spawn", .spawn },
        .{ "run", .run },
    });
};

pub fn scan_zig_source(
    gpa: std.mem.Allocator,
    path: []const u8,
    src: [:0]const u8,
) std.mem.Allocator.Error!FileScan {
    var result: FileScan = .{};
    errdefer result.deinit(gpa);
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(gpa);

    const check_embed = !is_embed_lua_allowed(path);
    const check_spawn = needs_isolated_process_check(path);
    const check_tostring = is_lua_tostring_zig_path(path);
    var tokenizer: std.zig.Tokenizer = .init(src);
    var prev_end: usize = 0;
    var line: u32 = 1;
    var embed_state: EmbedState = .idle;
    var embed_line: u32 = 1;
    var fn_state: FnState = .idle;
    var spawn_state: SpawnState = .idle;

    for (0..src.len + 1) |_| {
        const token = tokenizer.next();
        const gap = src[prev_end..token.loc.start];
        try scan_gap_comments(gpa, &scratch, &result.forbidden, &line, gap);
        const tok_line = line;
        const tok_text = src[token.loc.start..token.loc.end];

        switch (token.tag) {
            .eof => break,
            .doc_comment, .container_doc_comment => {
                try check_forbidden_line(gpa, &scratch, &result.forbidden, tok_line, tok_text);
            },
            .builtin => {
                fn_state = .idle;
                spawn_state = .idle;
                if (check_embed and std.mem.eql(u8, tok_text, EMBED_FILE_BUILTIN)) {
                    embed_state = .after_builtin;
                    embed_line = tok_line;
                } else {
                    embed_state = .idle;
                }
            },
            .l_paren => {
                fn_state = .idle;
                spawn_state = .idle;
                embed_state = if (embed_state == .after_builtin) .after_lparen else .idle;
            },
            .period => {
                embed_state = .idle;
                fn_state = .idle;
                spawn_state = switch (spawn_state) {
                    .after_process => .after_process_dot,
                    .after_common => .after_common_dot,
                    else => .idle,
                };
            },
            .string_literal => {
                if (embed_state == .after_lparen) {
                    if (unquote_string(tok_text)) |inner| {
                        if (ends_with_ignore_case(inner, ".lua")) {
                            try result.hits.append(gpa, .{
                                .rule = .embed_lua,
                                .line = embed_line,
                                .detail = tok_text,
                            });
                        }
                    }
                }
                if (check_tostring and has_lua_tostring(tok_text)) {
                    try result.hits.append(gpa, .{
                        .rule = .lua_tostring,
                        .line = tok_line,
                        .detail = "forbidden Lua tostring call in prompts (lesson 414)",
                    });
                }
                embed_state = .idle;
                spawn_state = .idle;
                fn_state = if (fn_state == .after_extern) .after_extern_abi else .idle;
            },
            .multiline_string_literal_line => {
                if (check_tostring and has_lua_tostring(tok_text)) {
                    try result.hits.append(gpa, .{
                        .rule = .lua_tostring,
                        .line = tok_line,
                        .detail = "forbidden Lua tostring call in prompts (lesson 414)",
                    });
                }
                embed_state = .idle;
                fn_state = .idle;
                spawn_state = .idle;
            },
            .keyword_extern => {
                embed_state = .idle;
                spawn_state = .idle;
                fn_state = .after_extern;
            },
            .keyword_fn => {
                embed_state = .idle;
                spawn_state = .idle;
                fn_state = switch (fn_state) {
                    .after_extern, .after_extern_abi => .idle,
                    else => .after_fn,
                };
            },
            .identifier => {
                embed_state = .idle;
                const name = strip_quoted_ident(tok_text);
                if (fn_state == .after_fn) {
                    if (is_camel_case(name)) {
                        try result.hits.append(gpa, .{
                            .rule = .camel_case_fn,
                            .line = tok_line,
                            .detail = name,
                        });
                    }
                }
                fn_state = .idle;
                if (check_spawn) {
                    const ident = DirectProcessIdent.MAP.get(name);
                    if (spawn_state == .after_process_dot and
                        (ident == .spawn or ident == .run))
                    {
                        try result.hits.append(gpa, .{
                            .rule = .direct_process_spawn,
                            .line = tok_line,
                            .detail = if (ident == .spawn) "process.spawn" else "process.run",
                        });
                        spawn_state = .idle;
                    } else if (spawn_state == .after_common_dot and ident == .run) {
                        try result.hits.append(gpa, .{
                            .rule = .direct_process_spawn,
                            .line = tok_line,
                            .detail = "common.run",
                        });
                        spawn_state = .idle;
                    } else if (ident == .process) {
                        spawn_state = .after_process;
                    } else if (ident == .common) {
                        spawn_state = .after_common;
                    } else {
                        spawn_state = .idle;
                    }
                }
            },
            else => {
                embed_state = .idle;
                fn_state = .idle;
                spawn_state = .idle;
            },
        }

        line += count_newlines(tok_text);
        prev_end = token.loc.end;
    }

    return result;
}

pub fn scan_skill_source(
    gpa: std.mem.Allocator,
    src: []const u8,
) std.mem.Allocator.Error!std.ArrayList(Hit) {
    var out: std.ArrayList(Hit) = .empty;
    errdefer out.deinit(gpa);
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(gpa);

    var line_num: u32 = 1;
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |raw_line| : (line_num += 1) {
        const clean = std.mem.trimEnd(u8, raw_line, "\r");
        try check_forbidden_line(gpa, &scratch, &out, line_num, clean);
    }
    return out;
}

pub fn scan_text_tostring(
    gpa: std.mem.Allocator,
    src: []const u8,
) std.mem.Allocator.Error!std.ArrayList(Hit) {
    var out: std.ArrayList(Hit) = .empty;
    errdefer out.deinit(gpa);

    var line_num: u32 = 1;
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |raw_line| : (line_num += 1) {
        const clean = std.mem.trimEnd(u8, raw_line, "\r");
        if (has_lua_tostring(clean)) {
            try out.append(gpa, .{
                .rule = .lua_tostring,
                .line = line_num,
                .detail = "forbidden Lua tostring call (lesson 414)",
            });
        }
    }
    return out;
}
fn git_ls_files(init: std.process.Init, paths: []const []const u8) ![]u8 {
    const argv = try build_git_argv(init.arena.allocator(), paths);
    const result = try std.process.run(init.gpa, init.io, .{
        .argv = argv,
        .stdout_limit = .limited(GIT_LIST_BYTES_MAX),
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
        std.log.err("git ls-files: {s}", .{std.mem.trimEnd(u8, result.stderr, "\r\n")});
        return error.GitFailed;
    }
    return result.stdout;
}

fn read_tracked_file_z(init: std.process.Init, path: []const u8) !?[:0]u8 {
    return std.Io.Dir.cwd().readFileAllocOptions(
        init.io,
        path,
        init.gpa,
        .limited(SOURCE_BYTES_MAX),
        .of(u8),
        0,
    ) catch |err| switch (err) {
        error.FileNotFound, error.IsDir => null,
        else => return err,
    };
}

fn lint_tracked_path(
    init: std.process.Init,
    report: *Report,
    out: *Io.Writer,
    path: []const u8,
) !void {
    switch (check_script_path(path)) {
        .ok => {},
        .disallowed_sh => try report.emit(
            out,
            path,
            .script_file,
            0,
            "tracked shell script violates Zig-only rule",
        ),
        .disallowed_lua => try report.emit(
            out,
            path,
            .script_file,
            0,
            "tracked Lua file outside allowed folders",
        ),
    }

    if (std.mem.endsWith(u8, path, ".zig")) {
        const src = try read_tracked_file_z(init, path) orelse return;
        defer init.gpa.free(src);
        var scan = try scan_zig_source(init.gpa, path, src);
        defer scan.deinit(init.gpa);
        for (scan.hits.items) |hit| {
            try report.emit(out, path, hit.rule, hit.line, hit.detail);
        }
        try report.apply_forbidden(
            out,
            path,
            scan.forbidden.items,
            allow_forbidden_budget(path),
        );
        return;
    }

    if (std.mem.startsWith(u8, path, SKILLS_PREFIX)) {
        const src = try read_tracked_file_z(init, path) orelse return;
        defer init.gpa.free(src);
        var hits = try scan_skill_source(init.gpa, src);
        defer hits.deinit(init.gpa);
        try report.apply_forbidden(out, path, hits.items, allow_forbidden_budget(path));
        var ts_hits = try scan_text_tostring(init.gpa, src);
        defer ts_hits.deinit(init.gpa);
        for (ts_hits.items) |hit| {
            try report.emit(out, path, hit.rule, hit.line, hit.detail);
        }
        return;
    }

    if (is_lua_tostring_script_path(path)) {
        const src = try read_tracked_file_z(init, path) orelse return;
        defer init.gpa.free(src);
        var ts_hits = try scan_text_tostring(init.gpa, src);
        defer ts_hits.deinit(init.gpa);
        for (ts_hits.items) |hit| {
            try report.emit(out, path, hit.rule, hit.line, hit.detail);
        }
    }
}

pub fn main(init: std.process.Init) u8 {
    return run(init) catch |err| {
        std.log.err("repo_lint: {t}", .{err});
        return 2;
    };
}

fn run(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const cli = parse_args(arena, args) catch |err| switch (err) {
        error.Usage => {
            std.log.err("usage: repo_lint [--quiet] [PATH...]", .{});
            return 2;
        },
        else => |e| return e,
    };

    const listed = try git_ls_files(init, cli.paths);
    defer init.gpa.free(listed);

    var buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    var report: Report = .{ .quiet = cli.quiet };

    var names = std.mem.splitScalar(u8, listed, 0);
    for (0..TRACKED_FILES_MAX) |_| {
        const path = names.next() orelse break;
        if (path.len == 0) continue;
        try lint_tracked_path(init, &report, out, path);
    } else return error.TooManyTrackedFiles;

    try report.write_summary(out);
    try out.flush();
    return @intFromBool(report.fail_total() > 0);
}

test "repo_lint: tracked lua and sh paths outside the allowlist fail" {
    try std.testing.expectEqual(ScriptStatus.disallowed_lua, check_script_path("tools/helper.lua"));
    try std.testing.expectEqual(ScriptStatus.disallowed_lua, check_script_path("server/src/x.LUA"));
    try std.testing.expectEqual(ScriptStatus.disallowed_sh, check_script_path("scripts/run.sh"));
    try std.testing.expectEqual(
        ScriptStatus.disallowed_sh,
        check_script_path("examples/workflows/setup.sh"),
    );

    try std.testing.expectEqual(
        ScriptStatus.ok,
        check_script_path("examples/plugins/custom_wire_lua/plugin.lua"),
    );
    try std.testing.expectEqual(
        ScriptStatus.ok,
        check_script_path("examples/workflows/simple.lua"),
    );
    try std.testing.expectEqual(
        ScriptStatus.ok,
        check_script_path("server/tests/parity/loops.lua"),
    );
    try std.testing.expectEqual(
        ScriptStatus.ok,
        check_script_path("server/tests/script/sock.lua"),
    );
    try std.testing.expectEqual(
        ScriptStatus.ok,
        check_script_path("server/src/codemode/testdata/match_corpus.lua"),
    );
    try std.testing.expectEqual(
        ScriptStatus.ok,
        check_script_path("server/src/runner/testdata/scout_query/acceptance.lua"),
    );
    try std.testing.expectEqual(
        ScriptStatus.ok,
        check_script_path(".ymir/workflows/code_review.lua"),
    );
    try std.testing.expectEqual(
        ScriptStatus.ok,
        check_script_path("tools/codemode_bench_chunks.lua"),
    );
    try std.testing.expectEqual(ScriptStatus.ok, check_script_path("tools/repo_lint.zig"));
}

test "repo_lint: embedFile of a lua file fails outside tests and allowlist" {
    const gpa = std.testing.allocator;
    const bad =
        \\const a = @embedFile("prelude.lua");
        \\const b = @embedFile(
        \\    "nested/script.LUA",
        \\);
        \\const ok_json = @embedFile("schema.json");
        \\// @embedFile("in_comment.lua")
        \\const ok_str = "@embedFile(\"in_string.lua\")";
        \\
    ;
    var hit_scan = try scan_zig_source(gpa, "server/src/codemode/eval.zig", bad);
    defer hit_scan.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 2), hit_scan.hits.items.len);
    try std.testing.expectEqual(Rule.embed_lua, hit_scan.hits.items[0].rule);
    try std.testing.expectEqual(@as(u32, 1), hit_scan.hits.items[0].line);
    try std.testing.expectEqual(Rule.embed_lua, hit_scan.hits.items[1].rule);
    try std.testing.expectEqual(@as(u32, 2), hit_scan.hits.items[1].line);

    var test_file_scan = try scan_zig_source(gpa, "server/src/runner/example_test.zig", bad);
    defer test_file_scan.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), test_file_scan.hits.items.len);

    var tests_dir_scan = try scan_zig_source(gpa, "server/tests/parity.zig", bad);
    defer tests_dir_scan.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), tests_dir_scan.hits.items.len);

    var bench_scan = try scan_zig_source(gpa, "tools/codemode_bench.zig", bad);
    defer bench_scan.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), bench_scan.hits.items.len);
}

test "repo_lint: forbidden words in Zig comments fail while code strings stay clean" {
    const gpa = std.testing.allocator;
    const bad_src =
        \\//! Module header: Copied From somewhere else.
        \\/// Doc comment mentioning ODIN behavior.
        \\pub fn run() void {
        \\    // Regular comment: same as before.
        \\    const ignored_str = "translated from // ported from odin";
        \\    const ignored_ml =
        \\        \\// as in the old code
        \\    ;
        \\    _ = ignored_str;
        \\    _ = ignored_ml;
        \\}
        \\
    ;
    var scan = try scan_zig_source(gpa, "tools/sample.zig", bad_src);
    defer scan.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 3), scan.forbidden.items.len);
    try std.testing.expectEqual(@as(u32, 1), scan.forbidden.items[0].line);
    try std.testing.expectEqualStrings("copied from", scan.forbidden.items[0].detail);
    try std.testing.expectEqual(@as(u32, 2), scan.forbidden.items[1].line);
    try std.testing.expectEqualStrings("odin", scan.forbidden.items[1].detail);
    try std.testing.expectEqual(@as(u32, 4), scan.forbidden.items[2].line);
    try std.testing.expectEqualStrings("same as before", scan.forbidden.items[2].detail);

    const clean_src =
        \\//! Describes this module in its own terms.
        \\/// Word boundaries prevent false matches like coding or import of values.
        \\pub fn coding() void {}
        \\
    ;
    var clean = try scan_zig_source(gpa, "tools/clean.zig", clean_src);
    defer clean.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), clean.forbidden.items.len);
}

test "repo_lint: forbidden words in skill files fail and clean skills pass" {
    const gpa = std.testing.allocator;
    var bad = try scan_skill_source(
        gpa,
        "# Skill\n\nFollow the design, Ported From legacy rules.\n",
    );
    defer bad.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), bad.items.len);
    try std.testing.expectEqual(@as(u32, 3), bad.items[0].line);
    try std.testing.expectEqualStrings("ported from", bad.items[0].detail);

    var clean = try scan_skill_source(
        gpa,
        "# Skill\n\nDescribe every module in its own terms.\n",
    );
    defer clean.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), clean.items.len);
}

test "repo_lint: forbidden word allowlist ratchets counts" {
    const hits = [_]Hit{
        .{ .rule = .forbidden_word, .line = 1, .detail = "odin" },
        .{ .rule = .forbidden_word, .line = 5, .detail = "a port" },
    };
    var out: Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    var at_limit: Report = .{};
    try at_limit.apply_forbidden(&out.writer, "tools/a.zig", &hits, 2);
    try std.testing.expectEqual(@as(u32, 0), at_limit.fail_total());

    var over_limit: Report = .{};
    try over_limit.apply_forbidden(&out.writer, "tools/a.zig", &hits, 1);
    try std.testing.expectEqual(@as(u32, 1), over_limit.fail_total());
    try std.testing.expect(std.mem.find(u8, out.written(), "exceed allowlist limit 1") != null);
}

test "repo_lint: camelCase function names are review hits" {
    const gpa = std.testing.allocator;
    const src =
        \\extern fn sel_registerName() void;
        \\extern "c" fn objc_msgSend() void;
        \\pub const Callback = *const fn (x: u32) void;
        \\pub fn ArrayList(comptime T: type) type { return T; }
        \\pub fn parse_value() void {}
        \\fn parseValue() void {}
        \\pub inline fn jsonStringify() void {}
        \\fn @"badName"() void {}
        \\// fn commentedName() void {}
        \\const s = "fn stringName() void {}";
        \\
    ;
    var scan = try scan_zig_source(gpa, "tools/names.zig", src);
    defer scan.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 3), scan.hits.items.len);
    try std.testing.expectEqual(Rule.camel_case_fn, scan.hits.items[0].rule);
    try std.testing.expectEqual(@as(u32, 6), scan.hits.items[0].line);
    try std.testing.expectEqualStrings("parseValue", scan.hits.items[0].detail);
    try std.testing.expectEqual(Rule.camel_case_fn, scan.hits.items[1].rule);
    try std.testing.expectEqual(@as(u32, 7), scan.hits.items[1].line);
    try std.testing.expectEqualStrings("jsonStringify", scan.hits.items[1].detail);
    try std.testing.expectEqual(Rule.camel_case_fn, scan.hits.items[2].rule);
    try std.testing.expectEqual(@as(u32, 8), scan.hits.items[2].line);
    try std.testing.expectEqualStrings("badName", scan.hits.items[2].detail);
    try std.testing.expectEqual(Level.review, Rule.camel_case_fn.level());
}

test "repo_lint: quiet mode suppresses review hits and clean summary" {
    var clean_out: Io.Writer.Allocating = .init(std.testing.allocator);
    defer clean_out.deinit();
    var quiet_clean: Report = .{ .quiet = true };
    try quiet_clean.emit(&clean_out.writer, "tools/a.zig", .camel_case_fn, 10, "parseValue");
    try quiet_clean.write_summary(&clean_out.writer);
    try std.testing.expectEqual(@as(u32, 0), quiet_clean.fail_total());
    try std.testing.expectEqual(@as(u32, 1), quiet_clean.review_total());
    try std.testing.expectEqualStrings("", clean_out.written());

    var fail_out: Io.Writer.Allocating = .init(std.testing.allocator);
    defer fail_out.deinit();
    var quiet_fail: Report = .{ .quiet = true };
    try quiet_fail.emit(&fail_out.writer, "tools/x.sh", .script_file, 0, "disallowed");
    try quiet_fail.write_summary(&fail_out.writer);
    try std.testing.expectEqual(@as(u32, 1), quiet_fail.fail_total());
    try std.testing.expect(std.mem.find(u8, fail_out.written(), "script_file (fail)") != null);
    try std.testing.expect(std.mem.find(u8, fail_out.written(), "repo_lint: 1 fail") != null);
}

test "repo_lint: allowlist entries are sorted, unique, and nonzero" {
    for (FORBIDDEN_ALLOW, 0..) |entry, i| {
        try std.testing.expect(entry.path.len > 0);
        try std.testing.expect(entry.forbidden_word > 0);
        if (i > 0) {
            const order = std.mem.order(u8, FORBIDDEN_ALLOW[i - 1].path, entry.path);
            try std.testing.expectEqual(std.math.Order.lt, order);
        }
    }
}

test "repo_lint: direct process spawn/run in tools/ and *_test.zig fails outside allowlist" {
    const gpa = std.testing.allocator;
    const direct_src =
        \\const std = @import("std");
        \\fn bad(io: std.Io, gpa: std.mem.Allocator) !void {
        \\    _ = try std.process.spawn(io, .{ .argv = &.{"ymir-server"} });
        \\    _ = try std.process.run(gpa, io, .{ .argv = &.{"ymir-server"} });
        \\    _ = try common.run(gpa, io, &.{"ymir-server"}, .{});
        \\}
    ;
    var tool_scan = try scan_zig_source(gpa, "tools/new_tool.zig", direct_src);
    defer tool_scan.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 3), tool_scan.hits.items.len);
    for (tool_scan.hits.items) |hit| {
        try std.testing.expectEqual(Rule.direct_process_spawn, hit.rule);
    }

    var test_scan = try scan_zig_source(gpa, "server/src/example_test.zig", direct_src);
    defer test_scan.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 3), test_scan.hits.items.len);

    // Non-test server files and allowlisted tools are permitted.
    var prod_scan = try scan_zig_source(gpa, "server/src/example.zig", direct_src);
    defer prod_scan.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), prod_scan.hits.items.len);
    var allow_scan = try scan_zig_source(gpa, "tools/gate/gate.zig", direct_src);
    defer allow_scan.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), allow_scan.hits.items.len);
    // Isolated helpers and thread spawns are permitted everywhere.
    const safe_src =
        \\fn good(io: std.Io, gpa: std.mem.Allocator, env: anytype) !void {
        \\    _ = try safe_root.spawn_isolated(gpa, io, env, .{ .argv = &.{"ymir-server"} });
        \\    _ = try safe_root.run_isolated(gpa, io, env, .{ .argv = &.{"ymir-server"} });
        \\    _ = try safe_root.run_git(gpa, io, .{ .args = &.{"status"} });
        \\    _ = try common.run_isolated(gpa, io, env, &.{"ymir-server"}, .{});
        \\    _ = try std.Thread.spawn(.{}, good, .{});
        \\}
    ;
    var safe_scan = try scan_zig_source(gpa, "tools/new_tool.zig", safe_src);
    defer safe_scan.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), safe_scan.hits.items.len);

    // Verify allowlist is sorted, unique, and scoped to tools/.
    for (ALLOWED_DIRECT_PROCESS_FILES, 0..) |entry, i| {
        try std.testing.expect(std.mem.startsWith(u8, entry, "tools/"));
        if (i > 0) {
            const order = std.mem.order(u8, ALLOWED_DIRECT_PROCESS_FILES[i - 1], entry);
            try std.testing.expectEqual(std.math.Order.lt, order);
        }
    }
}

test "repo_lint: parse_args and build_git_argv handle flags and optional path scopes" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const full = try parse_args(arena, &.{"repo_lint"});
    try std.testing.expect(!full.quiet);
    try std.testing.expectEqual(@as(usize, 0), full.paths.len);
    const full_argv = try build_git_argv(arena, full.paths);
    try std.testing.expectEqual(@as(usize, 3), full_argv.len);
    try std.testing.expectEqualStrings("-z", full_argv[2]);

    const scoped = try parse_args(arena, &.{ "repo_lint", "--quiet", "server", "shared" });
    try std.testing.expect(scoped.quiet);
    try std.testing.expectEqual(@as(usize, 2), scoped.paths.len);
    try std.testing.expectEqualStrings("server", scoped.paths[0]);
    try std.testing.expectEqualStrings("shared", scoped.paths[1]);
    const scoped_argv = try build_git_argv(arena, scoped.paths);
    try std.testing.expectEqual(@as(usize, 6), scoped_argv.len);
    try std.testing.expectEqualStrings("--", scoped_argv[3]);
    try std.testing.expectEqualStrings("server", scoped_argv[4]);
    try std.testing.expectEqualStrings("shared", scoped_argv[5]);

    const after_sep = try parse_args(arena, &.{ "repo_lint", "--", "-odd" });
    try std.testing.expectEqual(@as(usize, 1), after_sep.paths.len);
    try std.testing.expectEqualStrings("-odd", after_sep.paths[0]);

    try std.testing.expectError(error.Usage, parse_args(arena, &.{ "repo_lint", "--bogus" }));
    try std.testing.expectError(error.Usage, parse_args(arena, &.{ "repo_lint", "" }));
}

test "repo_lint: lua_tostring fails in prompts, skills, and workflow/example Lua" {
    const gpa = std.testing.allocator;
    const prompt_bad = "const s = \"text(" ++ LUA_TOSTRING_NEEDLE ++ "n))\";\n";
    var bad_scan = try scan_zig_source(gpa, "server/src/prompts/hints.zig", prompt_bad);
    defer bad_scan.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), bad_scan.hits.items.len);
    try std.testing.expectEqual(Rule.lua_tostring, bad_scan.hits.items[0].rule);

    // Prohibition prose and non-prompt Zig files stay clean.
    const prompt_ok = "const s = \"never " ++ LUA_TOSTRING_NEEDLE ++ ") or never " ++
        LUA_TOSTRING_NEEDLE ++ "x)\";\n";
    var ok_scan = try scan_zig_source(gpa, "server/src/prompts/codemode.zig", prompt_ok);
    defer ok_scan.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), ok_scan.hits.items.len);

    const zig_fn_ok = "fn f() void { _ = " ++ LUA_TOSTRING_NEEDLE ++ "ev, v); }\n";
    var fn_scan = try scan_zig_source(gpa, "server/src/prompts/codemode.zig", zig_fn_ok);
    defer fn_scan.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), fn_scan.hits.items.len);

    var skill_hits = try scan_text_tostring(
        gpa,
        "never " ++ LUA_TOSTRING_NEEDLE ++ ")\nlocal x = " ++ LUA_TOSTRING_NEEDLE ++ "y)\n",
    );
    defer skill_hits.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), skill_hits.items.len);
    try std.testing.expectEqual(@as(u32, 2), skill_hits.items[0].line);
    try std.testing.expect(is_lua_tostring_script_path("examples/plugins/a/plugin.lua"));
    try std.testing.expect(is_lua_tostring_script_path(".ymir/workflows/lane.lua"));
    try std.testing.expect(!is_lua_tostring_script_path("server/tests/parity/a.lua"));
    try std.testing.expectEqual(Level.fail, Rule.lua_tostring.level());
}
