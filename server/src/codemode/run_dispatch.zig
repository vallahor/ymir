//! OS-neutral `run{}` command specification and unambiguous native fast-path translator.
//!
//! `run{}` accepts either a shell command string (`cmd` / `command`) or an explicit `argv` slice
//! (avoiding POSIX and PowerShell quoting hazards). Strictly unambiguous read-only commands
//! translate into typed `NativeFastPath` plans; every ambiguous, chained, redirected, dynamic,
//! build, script, or mutating command produces `.shell_fallback` so semantics are never altered.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const shell_redirect = @import("../policy/shell_redirect.zig");

pub const ShellCommand = shell_redirect.ShellCommand;
pub const RedirectTarget = shell_redirect.RedirectTarget;
pub const Redirect = shell_redirect.Redirect;
pub const EnvLockReason = shell_redirect.EnvLockReason;
pub const EnvLockHit = shell_redirect.EnvLockHit;
pub const RedirectHit = shell_redirect.RedirectHit;
pub const GuardContext = shell_redirect.GuardContext;

/// Typed pre-run refusal returned by `pre_run_guard`.
pub const PreRunRefusal = union(enum) {
    ymir_env_lock: EnvLockHit,
    redirect: RedirectHit,
};

/// Outcome of `pre_run_guard`: either `.allow` or a typed `.refuse`.
pub const PreRunVerdict = union(enum) {
    allow,
    refuse: PreRunRefusal,
};

/// Maximum shell command length inspected for native fast-path translation.
pub const COMMAND_BYTES_MAX: usize = 8192;
/// Maximum argument count inspected for native fast-path translation.
pub const ARGS_MAX: usize = 64;
/// Maximum numeric line count accepted for `head` / `tail` / `git log` fast paths.
pub const LINE_LIMIT_MAX: u32 = 100_000;
/// Maximum depth accepted for `find -maxdepth N`.
pub const FIND_DEPTH_MAX: u32 = 128;

/// Input to `run{}`: either a raw command string (`cmd` / `command`) or an explicit `argv` list.
pub const RunInput = union(enum) {
    command: []const u8,
    argv: []const []const u8,
};

/// Fast-path parameters for `cat`, `head`, `tail`, and `wc -l`.
pub const FastRead = struct {
    path: []const u8,
    /// Line limit for `head` / `tail`; null for full `cat` or `wc -l`.
    lines: ?u32 = null,
};

/// Fast-path parameters for unambiguous `rg` / `grep` searches.
pub const FastGrep = struct {
    pattern: []const u8,
    path: []const u8 = ".",
    glob: ?[]const u8 = null,
    fixed_strings: bool = false,
    ignore_case: bool = false,
    files_with_matches: bool = false,
};

/// Fast-path parameters for `ls [flags] [path]` and `find <path> -name <glob>`.
pub const FastFind = struct {
    path: []const u8,
    glob: ?[]const u8 = null,
    max_depth: ?u32 = null,
    entry_type: EntryType = .any,
    show_hidden: bool = false,
    dirs_only: bool = false,

    pub const EntryType = enum { any, file, dir };
};
/// Fast-path parameters for `stat <path>`.
pub const FastStat = struct {
    path: []const u8,
};

/// Fast-path parameters for `df [-h] [path]`.
pub const FastDiskFree = struct {
    path: ?[]const u8 = null,
    human_readable: bool = false,
};

/// Fast-path parameters for read-only `git` commands (`status`, `diff`, `log`, `show`).
pub const FastGitRead = struct {
    op: GitOp,
    path: ?[]const u8 = null,
    rev: ?[]const u8 = null,
    staged: bool = false,
    limit: ?u32 = null,
    compact: bool = false,

    pub const GitOp = enum { status, diff, log, show };
};

/// Unambiguous read-only operation that can execute through native Zig helpers.
pub const NativeFastPath = union(enum) {
    read_file: FastRead,
    read_head: FastRead,
    read_tail: FastRead,
    line_count: FastRead,
    stat: FastStat,
    disk_free: FastDiskFree,
    list_dir: FastFind,
    grep: FastGrep,
    find_files: FastFind,
    git_read: FastGitRead,
};

/// Why a `run{}` input fell back to shell execution rather than a native fast path.
pub const FallbackReason = enum {
    empty,
    too_long,
    too_many_args,
    shell_syntax,
    env_assignment,
    unclosed_quote,
    unsupported_command,
    unsupported_flag,
    missing_operand,
    multiple_operands,
    unsafe_argument,
    outside_root,
};
/// Fallback plan when an input must run via the OS shell or process executor.
pub const ShellFallback = struct {
    input: RunInput,
    reason: FallbackReason,
};

/// Result of classifying a `run{}` input.
pub const DispatchPlan = union(enum) {
    native: NativeFastPath,
    shell_fallback: ShellFallback,
};

const FastBin = enum {
    cat,
    head,
    tail,
    wc,
    stat,
    df,
    ls,
    rg,
    grep,
    find,
    git,
};

const FAST_BINS = std.StaticStringMap(FastBin).initComptime(.{
    .{ "cat", .cat },
    .{ "head", .head },
    .{ "tail", .tail },
    .{ "wc", .wc },
    .{ "stat", .stat },
    .{ "df", .df },
    .{ "ls", .ls },
    .{ "rg", .rg },
    .{ "grep", .grep },
    .{ "find", .find },
    .{ "git", .git },
});

const GitGlobalFlag = enum {
    no_pager,
    no_optional_locks,
};

const GIT_GLOBAL_FLAGS = std.StaticStringMap(GitGlobalFlag).initComptime(.{
    .{ "-P", .no_pager },
    .{ "--no-pager", .no_pager },
    .{ "--no-optional-locks", .no_optional_locks },
});

const GitSubcmd = enum { status, diff, log, show };

const GIT_SUBCMDS = std.StaticStringMap(GitSubcmd).initComptime(.{
    .{ "status", .status },
    .{ "diff", .diff },
    .{ "log", .log },
    .{ "show", .show },
});

const GitStatusFlag = enum { short };

const GIT_STATUS_FLAGS = std.StaticStringMap(GitStatusFlag).initComptime(.{
    .{ "-s", .short },
    .{ "--short", .short },
    .{ "--porcelain", .short },
});

const GitDiffFlag = enum { staged, end_opts };

const GIT_DIFF_FLAGS = std.StaticStringMap(GitDiffFlag).initComptime(.{
    .{ "--cached", .staged },
    .{ "--staged", .staged },
    .{ "--", .end_opts },
});

const GitLogFlag = enum { count_next, oneline };

const GIT_LOG_FLAGS = std.StaticStringMap(GitLogFlag).initComptime(.{
    .{ "-n", .count_next },
    .{ "--max-count", .count_next },
    .{ "--oneline", .oneline },
});

const HeadTailFlag = enum { lines_next, end_opts };

const HEAD_TAIL_FLAGS = std.StaticStringMap(HeadTailFlag).initComptime(.{
    .{ "-n", .lines_next },
    .{ "--lines", .lines_next },
    .{ "--", .end_opts },
});

const WcFlag = enum { lines, end_opts };

const WC_FLAGS = std.StaticStringMap(WcFlag).initComptime(.{
    .{ "-l", .lines },
    .{ "--lines", .lines },
    .{ "--", .end_opts },
});

const DfFlag = enum { human, end_opts };

const DF_FLAGS = std.StaticStringMap(DfFlag).initComptime(.{
    .{ "-h", .human },
    .{ "--human-readable", .human },
    .{ "--", .end_opts },
});

const FindFlag = enum { name, maxdepth, entry_type };

const FIND_FLAGS = std.StaticStringMap(FindFlag).initComptime(.{
    .{ "-name", .name },
    .{ "-maxdepth", .maxdepth },
    .{ "-type", .entry_type },
});

const FindTypeWord = enum { f, d };

const RgLongFlag = enum {
    fixed_strings,
    ignore_case,
    files_with_matches,
    line_number,
    glob_next,
    regexp_next,
    end_opts,
};

const RG_LONG_FLAGS = std.StaticStringMap(RgLongFlag).initComptime(.{
    .{ "-F", .fixed_strings },
    .{ "--fixed-strings", .fixed_strings },
    .{ "-i", .ignore_case },
    .{ "--ignore-case", .ignore_case },
    .{ "-l", .files_with_matches },
    .{ "--files-with-matches", .files_with_matches },
    .{ "-n", .line_number },
    .{ "--line-number", .line_number },
    .{ "-g", .glob_next },
    .{ "--glob", .glob_next },
    .{ "-e", .regexp_next },
    .{ "--regexp", .regexp_next },
    .{ "--", .end_opts },
});

const GrepLongFlag = enum {
    fixed_strings,
    ignore_case,
    files_with_matches,
    line_number,
    recursive,
    extended_regexp,
    regexp_next,
    end_opts,
};

const GREP_LONG_FLAGS = std.StaticStringMap(GrepLongFlag).initComptime(.{
    .{ "-F", .fixed_strings },
    .{ "--fixed-strings", .fixed_strings },
    .{ "-i", .ignore_case },
    .{ "--ignore-case", .ignore_case },
    .{ "-l", .files_with_matches },
    .{ "--files-with-matches", .files_with_matches },
    .{ "-n", .line_number },
    .{ "--line-number", .line_number },
    .{ "-r", .recursive },
    .{ "-R", .recursive },
    .{ "--recursive", .recursive },
    .{ "-E", .extended_regexp },
    .{ "--extended-regexp", .extended_regexp },
    .{ "-e", .regexp_next },
    .{ "--regexp", .regexp_next },
    .{ "--", .end_opts },
});

const ParseResult = union(enum) {
    words: []const []const u8,
    fallback: FallbackReason,
};

const BinResult = union(enum) {
    native: NativeFastPath,
    fallback: FallbackReason,
};

/// Classifies `input` into either an unambiguous `NativeFastPath` or `.shell_fallback`.
/// Classifies a `run{}` input without a known project root (absolute `ls` paths fall back).
pub fn classify(arena: Allocator, input: RunInput) Allocator.Error!DispatchPlan {
    return classify_in_root(arena, input, null);
}

/// Classifies a `run{}` input against an optional project `root` so repo-scoped fast paths such
/// as `ls` only run natively when their target resolves inside `root`.
pub fn classify_in_root(
    arena: Allocator,
    input: RunInput,
    root: ?[]const u8,
) Allocator.Error!DispatchPlan {
    const words: []const []const u8 = switch (input) {
        .command => |cmd| switch (try parse_strict_words(arena, cmd)) {
            .words => |w| w,
            .fallback => |reason| return .{ .shell_fallback = .{
                .input = input,
                .reason = reason,
            } },
        },
        .argv => |argv| blk: {
            if (argv.len == 0) {
                return .{ .shell_fallback = .{ .input = input, .reason = .empty } };
            }
            if (argv.len > ARGS_MAX) {
                return .{ .shell_fallback = .{ .input = input, .reason = .too_many_args } };
            }
            for (argv) |arg| {
                if (!is_safe_argv_word(arg)) {
                    return .{ .shell_fallback = .{
                        .input = input,
                        .reason = .unsafe_argument,
                    } };
                }
            }
            break :blk argv;
        },
    };
    assert(words.len > 0 and words.len <= ARGS_MAX);

    if (is_env_assignment(words[0])) {
        return .{ .shell_fallback = .{ .input = input, .reason = .env_assignment } };
    }
    if (names_project_file(words[0], root)) {
        return .{ .shell_fallback = .{ .input = input, .reason = .unsupported_command } };
    }
    const bin = FAST_BINS.get(command_basename(words[0])) orelse {
        return .{ .shell_fallback = .{ .input = input, .reason = .unsupported_command } };
    };
    const result: BinResult = switch (bin) {
        .cat => classify_cat(words),
        .head => classify_head_tail(words, false),
        .tail => classify_head_tail(words, true),
        .wc => classify_wc(words),
        .stat => classify_stat(words),
        .df => classify_df(words),
        .ls => try classify_ls(arena, words, root),
        .rg => classify_rg(words),
        .grep => classify_grep(words),
        .find => classify_find(words),
        .git => classify_git(words),
    };
    return switch (result) {
        .native => |plan| .{ .native = plan },
        .fallback => |reason| .{ .shell_fallback = .{ .input = input, .reason = reason } },
    };
}

/// A program given by a path in the project (`./target/debug/rg`): only its name is a system
/// tool's, so no native helper stands in for it.
fn names_project_file(word: []const u8, root: ?[]const u8) bool {
    if (std.mem.findScalar(u8, word, '/') == null) return false;
    if (!std.fs.path.isAbsolute(word)) return true;
    const folder = root orelse return false;
    return folder.len > 0 and word.len > folder.len and
        std.mem.startsWith(u8, word, folder) and word[folder.len] == '/';
}

/// Always-on `~/.ymir/env*` pre-run security floor lock for `run{}` (`cmd` or `argv`).
pub fn check_env_lock(
    arena: Allocator,
    input: RunInput,
    ctx: GuardContext,
) Allocator.Error!?EnvLockHit {
    const command = try input_to_command(arena, input);
    return shell_redirect.check_ymir_env_lock(arena, command, ctx);
}

/// Pre-run shell redirect guard for a `run{}` shell fallback, unwrapping `sh -c`/`bash -c`
/// and refusing pure shell-outs with the exact native codemode helper redirect. An
/// `.outside_root` fallback (`ls /tmp`) keeps its shell run: the helpers serve the workspace.
pub fn check_shell_redirect(
    arena: Allocator,
    fallback: ShellFallback,
    ctx: GuardContext,
) Allocator.Error!?RedirectHit {
    if (fallback.reason == .outside_root) return null;
    const command = try input_to_command(arena, fallback.input);
    return shell_redirect.check_redirect(arena, command, ctx);
}

/// Combined pre-run guard: checks the always-on `~/.ymir/env*` floor lock first, then the
/// shell redirect guard for unwrapped and top-level pure shell-outs.
pub fn pre_run_guard(
    arena: Allocator,
    input: RunInput,
    ctx: GuardContext,
) Allocator.Error!PreRunVerdict {
    if (try check_env_lock(arena, input, ctx)) |hit| {
        return .{ .refuse = .{ .ymir_env_lock = hit } };
    }
    const command = try input_to_command(arena, input);
    if (try shell_redirect.check_redirect(arena, command, ctx)) |hit| {
        return .{ .refuse = .{ .redirect = hit } };
    }
    return .allow;
}

/// Formats a pre-run refusal into a clear, actionable message naming the floor lock or helpers.
pub fn format_pre_run_refusal(
    arena: Allocator,
    refusal: PreRunRefusal,
) Allocator.Error![]const u8 {
    return switch (refusal) {
        .ymir_env_lock => |hit| shell_redirect.env_lock_why(hit.reason),
        .redirect => |hit| hit.format_refusal(arena),
    };
}

fn input_to_command(arena: Allocator, input: RunInput) Allocator.Error![]const u8 {
    return switch (input) {
        .command => |cmd| cmd,
        .argv => |argv| shell_redirect.argv_command(arena, argv),
    };
}

/// Formats a compact 1-line hint telling the model which native bare-global call to use next.
pub fn format_native_hint(arena: Allocator, path: NativeFastPath) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    write_native_hint(&out.writer, path) catch return error.OutOfMemory;
    return out.written();
}

/// Writes the compact 1-line native fast-path hint directly into `w`.
pub fn write_native_hint(w: *std.Io.Writer, path: NativeFastPath) std.Io.Writer.Error!void {
    try w.writeAll("hint: ran natively; next time use ");
    switch (path) {
        .read_file => |r| try w.print("read{{path={f}}}", .{std.json.fmt(r.path, .{})}),
        .read_head => |r| try w.print(
            "read{{path={f}, limit={d}}}",
            .{ std.json.fmt(r.path, .{}), r.lines orelse 10 },
        ),
        .read_tail => |r| try w.print(
            "read{{path={f}, tail={d}}}",
            .{ std.json.fmt(r.path, .{}), r.lines orelse 10 },
        ),
        .line_count => |r| try w.print(
            "read{{path={f}, limit=1}}.total",
            .{std.json.fmt(r.path, .{})},
        ),
        .stat => |s| try w.print("stat{{path={f}}}", .{std.json.fmt(s.path, .{})}),
        .disk_free => |d| if (d.path) |p|
            try w.print("disk_free{{path={f}}}", .{std.json.fmt(p, .{})})
        else
            try w.writeAll("disk_free{}"),
        .list_dir => |f| try w.print(
            "files{{path={f}, depth=1}}",
            .{std.json.fmt(f.path, .{})},
        ),
        .grep => |g| {
            try w.print(
                "grep{{pattern={f}, path={f}",
                .{ std.json.fmt(g.pattern, .{}), std.json.fmt(g.path, .{}) },
            );
            if (g.glob) |glob| {
                try w.print(", glob={f}", .{std.json.fmt(glob, .{})});
            }
            if (g.fixed_strings) try w.writeAll(", literal=true");
            if (g.ignore_case) try w.writeAll(", case=\"insensitive\"");
            if (g.files_with_matches) try w.writeAll(", count=true");
            try w.writeByte('}');
        },
        .find_files => |f| {
            if (f.entry_type == .dir) {
                try w.print("files{{path={f}", .{std.json.fmt(f.path, .{})});
                if (f.glob) |glob| {
                    try w.print(", glob={f}", .{std.json.fmt(glob, .{})});
                }
                if (f.max_depth) |depth| {
                    try w.print(", depth={d}, where={{kind=\"dir\"}}", .{depth});
                } else {
                    try w.writeAll(", where={kind=\"dir\"}");
                }
                try w.writeByte('}');
            } else {
                try w.print("grep{{path={f}", .{std.json.fmt(f.path, .{})});
                if (f.glob) |glob| {
                    try w.print(", glob={f}", .{std.json.fmt(glob, .{})});
                }
                if (f.max_depth) |depth| {
                    try w.print(", depth={d}", .{depth});
                }
                try w.writeByte('}');
            }
        },
        .git_read => |g| switch (g.op) {
            .status => try w.writeAll("git{}"),
            .diff => {
                try w.writeAll("git{");
                if (g.staged) try w.writeAll("staged=true, ");
                try w.writeAll("hunks=true");
                if (g.path) |p| {
                    try w.print(", paths={{{f}}}", .{std.json.fmt(p, .{})});
                }
                try w.writeByte('}');
            },
            .log => try w.print("git{{log={d}}}", .{g.limit orelse 10}),
            .show => {
                try w.writeAll("git{show=");
                if (g.rev) |rev| {
                    if (g.path) |p| {
                        try w.writeByte('"');
                        try write_json_escaped(w, rev);
                        try w.writeByte(':');
                        try write_json_escaped(w, p);
                        try w.writeByte('"');
                    } else {
                        try w.print("{f}", .{std.json.fmt(rev, .{})});
                    }
                } else {
                    try w.writeAll("\"HEAD\"");
                }
                try w.writeByte('}');
            },
        },
    }
}

fn write_json_escaped(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    for (text) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            else => try w.writeByte(c),
        }
    }
}

/// Strictly tokenizes a single simple shell command string. Rejects any shell metacharacters,
/// chains, pipes, redirects, variable/command substitutions, unquoted globs, or unclosed quotes.
fn parse_strict_words(arena: Allocator, command: []const u8) Allocator.Error!ParseResult {
    if (command.len > COMMAND_BYTES_MAX) return .{ .fallback = .too_long };
    var words: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < command.len) {
        while (i < command.len and (command[i] == ' ' or command[i] == '\t')) : (i += 1) {}
        if (i >= command.len) break;
        if (words.items.len >= ARGS_MAX) return .{ .fallback = .too_many_args };
        var word: std.ArrayList(u8) = .empty;
        while (i < command.len) {
            const c = command[i];
            if (c == ' ' or c == '\t') break;
            if (c == '\'') {
                i += 1;
                while (i < command.len and command[i] != '\'') : (i += 1) {
                    const q = command[i];
                    if (q == 0 or q == '\n' or q == '\r') return .{ .fallback = .shell_syntax };
                    try word.append(arena, q);
                }
                if (i >= command.len) return .{ .fallback = .unclosed_quote };
                i += 1;
                continue;
            }
            if (c == '"') {
                i += 1;
                while (i < command.len and command[i] != '"') : (i += 1) {
                    const q = command[i];
                    if (q == 0 or q == '\n' or q == '\r') return .{ .fallback = .shell_syntax };
                    if (q == '$' or q == '`') return .{ .fallback = .shell_syntax };
                    if (q == '\\' and i + 1 < command.len) {
                        const next = command[i + 1];
                        if (next == '"' or next == '\\' or next == '$' or next == '`') {
                            try word.append(arena, next);
                            i += 1;
                            continue;
                        }
                    }
                    try word.append(arena, q);
                }
                if (i >= command.len) return .{ .fallback = .unclosed_quote };
                i += 1;
                continue;
            }
            if (c == '\\') {
                // Only accept `\ ` as an unambiguous space escape; other unquoted backslashes
                // differ between POSIX escape semantics and Windows path separators.
                if (i + 1 < command.len and command[i + 1] == ' ') {
                    try word.append(arena, ' ');
                    i += 2;
                    continue;
                }
                return .{ .fallback = .shell_syntax };
            }
            if (is_shell_meta(c)) return .{ .fallback = .shell_syntax };
            if (c < 0x20 or c == 0x7f) return .{ .fallback = .shell_syntax };
            try word.append(arena, c);
            i += 1;
        }
        try words.append(arena, word.items);
    }
    if (words.items.len == 0) return .{ .fallback = .empty };
    return .{ .words = words.items };
}

fn is_shell_meta(c: u8) bool {
    return switch (c) {
        '|', '&', ';', '>', '<', '$', '`', '(', ')', '{', '}' => true,
        '*', '?', '[', ']', '~', '#', '!', '\n', '\r', 0 => true,
        else => false,
    };
}

fn is_safe_argv_word(word: []const u8) bool {
    for (word) |c| {
        if (c == 0 or c == '\n' or c == '\r') return false;
    }
    return true;
}

fn is_valid_path_operand(word: []const u8) bool {
    if (word.len == 0) return false;
    if (word.len == 1 and word[0] == '-') return false;
    return is_safe_argv_word(word);
}

fn is_env_assignment(word: []const u8) bool {
    const eq = std.mem.findScalar(u8, word, '=') orelse return false;
    if (eq == 0) return false;
    const first = word[0];
    if (!(std.ascii.isAlphabetic(first) or first == '_')) return false;
    for (word[1..eq]) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    }
    return true;
}

/// Extracts the command basename across POSIX `/` and Windows `\` paths, stripping `.exe`.
fn command_basename(word: []const u8) []const u8 {
    var base = word;
    if (std.mem.findScalarLast(u8, base, '/')) |at| base = base[at + 1 ..];
    if (std.mem.findScalarLast(u8, base, '\\')) |at| base = base[at + 1 ..];
    if (base.len > 4 and std.ascii.eqlIgnoreCase(base[base.len - 4 ..], ".exe")) {
        return base[0 .. base.len - 4];
    }
    return base;
}

fn parse_strict_positive_u32(text: []const u8, max: u32) ?u32 {
    if (text.len == 0) return null;
    for (text) |c| {
        if (!std.ascii.isDigit(c)) return null;
    }
    const n = std.fmt.parseInt(u32, text, 10) catch return null;
    if (n == 0 or n > max) return null;
    return n;
}

fn classify_cat(words: []const []const u8) BinResult {
    assert(words.len >= 1);
    var path: ?[]const u8 = null;
    var after_sep = false;
    for (words[1..]) |w| {
        if (!after_sep) {
            if (is_double_dash(w)) {
                after_sep = true;
                continue;
            }
            if (is_flag(w)) return .{ .fallback = .unsupported_flag };
        }
        if (path != null) return .{ .fallback = .multiple_operands };
        if (!is_valid_path_operand(w)) return .{ .fallback = .unsafe_argument };
        path = w;
    }
    const target = path orelse return .{ .fallback = .missing_operand };
    return .{ .native = .{ .read_file = .{ .path = target } } };
}

fn classify_head_tail(words: []const []const u8, is_tail: bool) BinResult {
    assert(words.len >= 1);
    var lines: u32 = 10;
    var path: ?[]const u8 = null;
    var after_sep = false;
    var i: usize = 1;
    while (i < words.len) : (i += 1) {
        const w = words[i];
        if (!after_sep) {
            if (HEAD_TAIL_FLAGS.get(w)) |flag| {
                switch (flag) {
                    .end_opts => {
                        after_sep = true;
                        continue;
                    },
                    .lines_next => {
                        if (i + 1 >= words.len) return .{ .fallback = .missing_operand };
                        i += 1;
                        lines = parse_strict_positive_u32(words[i], LINE_LIMIT_MAX) orelse {
                            return .{ .fallback = .unsupported_flag };
                        };
                        continue;
                    },
                }
            }
            if (std.mem.startsWith(u8, w, "--lines=")) {
                lines = parse_strict_positive_u32(w["--lines=".len..], LINE_LIMIT_MAX) orelse {
                    return .{ .fallback = .unsupported_flag };
                };
                continue;
            }
            if (std.mem.startsWith(u8, w, "-n") and w.len > 2) {
                lines = parse_strict_positive_u32(w[2..], LINE_LIMIT_MAX) orelse {
                    return .{ .fallback = .unsupported_flag };
                };
                continue;
            }
            if (is_flag(w)) {
                lines = parse_strict_positive_u32(w[1..], LINE_LIMIT_MAX) orelse {
                    return .{ .fallback = .unsupported_flag };
                };
                continue;
            }
        }
        if (path != null) return .{ .fallback = .multiple_operands };
        if (!is_valid_path_operand(w)) return .{ .fallback = .unsafe_argument };
        path = w;
    }
    const target = path orelse return .{ .fallback = .missing_operand };
    const read: FastRead = .{ .path = target, .lines = lines };
    return .{ .native = if (is_tail) .{ .read_tail = read } else .{ .read_head = read } };
}

fn classify_wc(words: []const []const u8) BinResult {
    assert(words.len >= 1);
    var lines_flag = false;
    var path: ?[]const u8 = null;
    var after_sep = false;
    for (words[1..]) |w| {
        if (!after_sep) {
            if (WC_FLAGS.get(w)) |flag| {
                switch (flag) {
                    .lines => lines_flag = true,
                    .end_opts => after_sep = true,
                }
                continue;
            }
            if (is_flag(w)) return .{ .fallback = .unsupported_flag };
        }
        if (path != null) return .{ .fallback = .multiple_operands };
        if (!is_valid_path_operand(w)) return .{ .fallback = .unsafe_argument };
        path = w;
    }
    if (!lines_flag) return .{ .fallback = .unsupported_flag };
    const target = path orelse return .{ .fallback = .missing_operand };
    return .{ .native = .{ .line_count = .{ .path = target } } };
}

fn classify_stat(words: []const []const u8) BinResult {
    assert(words.len >= 1);
    var path: ?[]const u8 = null;
    var after_sep = false;
    for (words[1..]) |w| {
        if (!after_sep) {
            if (is_double_dash(w)) {
                after_sep = true;
                continue;
            }
            if (is_flag(w)) return .{ .fallback = .unsupported_flag };
        }
        if (path != null) return .{ .fallback = .multiple_operands };
        if (!is_valid_path_operand(w)) return .{ .fallback = .unsafe_argument };
        path = w;
    }
    const target = path orelse return .{ .fallback = .missing_operand };
    return .{ .native = .{ .stat = .{ .path = target } } };
}

fn classify_df(words: []const []const u8) BinResult {
    assert(words.len >= 1);
    var human = false;
    var path: ?[]const u8 = null;
    var after_sep = false;
    for (words[1..]) |w| {
        if (!after_sep) {
            if (DF_FLAGS.get(w)) |flag| {
                switch (flag) {
                    .human => human = true,
                    .end_opts => after_sep = true,
                }
                continue;
            }
            if (is_flag(w)) return .{ .fallback = .unsupported_flag };
        }
        if (path != null) return .{ .fallback = .multiple_operands };
        if (!is_valid_path_operand(w)) return .{ .fallback = .unsafe_argument };
        path = w;
    }
    return .{ .native = .{ .disk_free = .{ .path = path, .human_readable = human } } };
}
fn is_absolute_operand(path: []const u8) bool {
    if (path.len == 0) return false;
    if (path[0] == '/' or path[0] == '\\') return true;
    return path.len >= 2 and std.ascii.isAlphabetic(path[0]) and path[1] == ':';
}

fn escapes_relative_root(path: []const u8) bool {
    var depth: usize = 0;
    var it = std.mem.tokenizeAny(u8, path, "/\\");
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (depth == 0) return true;
            depth -= 1;
            continue;
        }
        depth += 1;
    }
    return false;
}

/// Resolves `raw` to a repo-relative path if and only if it stays inside `root`.
/// Returns null for absolute paths outside `root` (or when `root` is null) and `..` escapes.
pub fn repo_relative_path(
    arena: Allocator,
    raw: []const u8,
    root: ?[]const u8,
) Allocator.Error!?[]const u8 {
    if (is_absolute_operand(raw)) {
        const r = root orelse return null;
        const root_trim = std.mem.trimEnd(u8, r, "/\\");
        if (root_trim.len == 0) return null;
        if (raw.len < root_trim.len) return null;
        if (!std.mem.eql(u8, raw[0..root_trim.len], root_trim)) return null;
        if (raw.len == root_trim.len) return ".";
        if (raw[root_trim.len] != '/' and raw[root_trim.len] != '\\') return null;
        const rel = std.mem.trim(u8, raw[root_trim.len + 1 ..], "/\\");
        if (rel.len == 0) return ".";
        if (escapes_relative_root(rel)) return null;
        return try arena.dupe(u8, rel);
    }
    if (escapes_relative_root(raw)) return null;
    return raw;
}

fn classify_ls(
    arena: Allocator,
    words: []const []const u8,
    root: ?[]const u8,
) Allocator.Error!BinResult {
    assert(words.len >= 1);
    var path: ?[]const u8 = null;
    var after_sep = false;
    var show_hidden = false;
    var dirs_only = false;
    for (words[1..]) |w| {
        if (!after_sep) {
            if (is_double_dash(w)) {
                after_sep = true;
                continue;
            }
            if (w.len >= 2 and w[0] == '-') {
                if (w[1] == '-') return .{ .fallback = .unsupported_flag };
                for (w[1..]) |ch| {
                    switch (ch) {
                        'a', 'A' => show_hidden = true,
                        'd' => dirs_only = true,
                        'l', '1', 'h', 'F' => {},
                        else => return .{ .fallback = .unsupported_flag },
                    }
                }
                continue;
            }
            if (is_flag(w)) return .{ .fallback = .unsupported_flag };
        }
        if (path != null) return .{ .fallback = .multiple_operands };
        if (!is_valid_path_operand(w)) return .{ .fallback = .unsafe_argument };
        path = w;
    }
    const resolved = if (path) |p|
        (try repo_relative_path(arena, p, root)) orelse return .{ .fallback = .outside_root }
    else
        ".";
    return .{ .native = .{ .list_dir = .{
        .path = resolved,
        .show_hidden = show_hidden,
        .dirs_only = dirs_only,
    } } };
}
fn classify_rg(words: []const []const u8) BinResult {
    assert(words.len >= 1);
    var out: FastGrep = .{ .pattern = "" };
    var has_pattern = false;
    var has_path = false;
    var after_sep = false;
    var i: usize = 1;
    while (i < words.len) : (i += 1) {
        const w = words[i];
        if (!after_sep) {
            if (RG_LONG_FLAGS.get(w)) |flag| {
                switch (flag) {
                    .fixed_strings => out.fixed_strings = true,
                    .ignore_case => out.ignore_case = true,
                    .files_with_matches => out.files_with_matches = true,
                    .line_number => {},
                    .glob_next => {
                        if (out.glob != null) return .{ .fallback = .unsupported_flag };
                        if (i + 1 >= words.len) return .{ .fallback = .missing_operand };
                        i += 1;
                        if (words[i].len == 0 or words[i][0] == '!') {
                            return .{ .fallback = .unsupported_flag };
                        }
                        out.glob = words[i];
                    },
                    .regexp_next => {
                        if (has_pattern) return .{ .fallback = .unsupported_flag };
                        if (i + 1 >= words.len) return .{ .fallback = .missing_operand };
                        i += 1;
                        if (words[i].len == 0) return .{ .fallback = .missing_operand };
                        out.pattern = words[i];
                        has_pattern = true;
                    },
                    .end_opts => after_sep = true,
                }
                continue;
            }
            if (std.mem.startsWith(u8, w, "--glob=")) {
                if (out.glob != null) return .{ .fallback = .unsupported_flag };
                const val = w["--glob=".len..];
                if (val.len == 0 or val[0] == '!') return .{ .fallback = .unsupported_flag };
                out.glob = val;
                continue;
            }
            if (is_short_cluster(w)) {
                for (w[1..]) |ch| {
                    switch (ch) {
                        'F' => out.fixed_strings = true,
                        'i' => out.ignore_case = true,
                        'l' => out.files_with_matches = true,
                        'n' => {},
                        else => return .{ .fallback = .unsupported_flag },
                    }
                }
                continue;
            }
            if (is_flag(w)) return .{ .fallback = .unsupported_flag };
        }
        if (!has_pattern) {
            if (w.len == 0) return .{ .fallback = .missing_operand };
            out.pattern = w;
            has_pattern = true;
        } else if (!has_path) {
            if (!is_valid_path_operand(w)) return .{ .fallback = .unsafe_argument };
            out.path = w;
            has_path = true;
        } else {
            return .{ .fallback = .multiple_operands };
        }
    }
    if (!has_pattern) return .{ .fallback = .missing_operand };
    return .{ .native = .{ .grep = out } };
}

fn classify_grep(words: []const []const u8) BinResult {
    assert(words.len >= 1);
    var out: FastGrep = .{ .pattern = "" };
    var has_pattern = false;
    var has_path = false;
    var extended = false;
    var after_sep = false;
    var i: usize = 1;
    while (i < words.len) : (i += 1) {
        const w = words[i];
        if (!after_sep) {
            if (GREP_LONG_FLAGS.get(w)) |flag| {
                switch (flag) {
                    .fixed_strings => out.fixed_strings = true,
                    .ignore_case => out.ignore_case = true,
                    .files_with_matches => out.files_with_matches = true,
                    .line_number, .recursive => {},
                    .extended_regexp => extended = true,
                    .regexp_next => {
                        if (has_pattern) return .{ .fallback = .unsupported_flag };
                        if (i + 1 >= words.len) return .{ .fallback = .missing_operand };
                        i += 1;
                        if (words[i].len == 0) return .{ .fallback = .missing_operand };
                        out.pattern = words[i];
                        has_pattern = true;
                    },
                    .end_opts => after_sep = true,
                }
                continue;
            }
            if (is_short_cluster(w)) {
                for (w[1..]) |ch| {
                    switch (ch) {
                        'F' => out.fixed_strings = true,
                        'i' => out.ignore_case = true,
                        'l' => out.files_with_matches = true,
                        'n', 'r', 'R' => {},
                        'E' => extended = true,
                        else => return .{ .fallback = .unsupported_flag },
                    }
                }
                continue;
            }
            if (is_flag(w)) return .{ .fallback = .unsupported_flag };
        }
        if (!has_pattern) {
            if (w.len == 0) return .{ .fallback = .missing_operand };
            out.pattern = w;
            has_pattern = true;
        } else if (!has_path) {
            if (!is_valid_path_operand(w)) return .{ .fallback = .unsafe_argument };
            out.path = w;
            has_path = true;
        } else {
            return .{ .fallback = .multiple_operands };
        }
    }
    // POSIX `grep` without a path reads stdin; never translate that to a workspace search.
    if (!has_pattern or !has_path) return .{ .fallback = .missing_operand };
    // Avoid BRE vs RE2 divergence on unescaped BRE metacharacters when neither -F nor -E is set.
    if (!out.fixed_strings and !extended and has_bre_escape(out.pattern)) {
        return .{ .fallback = .unsupported_flag };
    }
    return .{ .native = .{ .grep = out } };
}

fn has_bre_escape(pattern: []const u8) bool {
    var i: usize = 0;
    while (i + 1 < pattern.len) : (i += 1) {
        if (pattern[i] != '\\') continue;
        switch (pattern[i + 1]) {
            '(', ')', '{', '}', '+', '?', '|', '1'...'9' => return true,
            else => i += 1,
        }
    }
    return false;
}

fn classify_find(words: []const []const u8) BinResult {
    assert(words.len >= 1);
    if (words.len < 2) return .{ .fallback = .missing_operand };
    const target = words[1];
    if (is_flag(target) or !is_valid_path_operand(target)) {
        return .{ .fallback = .missing_operand };
    }
    var out: FastFind = .{ .path = target };
    var i: usize = 2;
    while (i < words.len) : (i += 1) {
        const w = words[i];
        const flag = FIND_FLAGS.get(w) orelse return .{ .fallback = .unsupported_flag };
        if (i + 1 >= words.len) return .{ .fallback = .missing_operand };
        i += 1;
        const val = words[i];
        switch (flag) {
            .name => {
                if (out.glob != null or val.len == 0) return .{ .fallback = .unsupported_flag };
                out.glob = val;
            },
            .maxdepth => {
                if (out.max_depth != null) return .{ .fallback = .unsupported_flag };
                out.max_depth = parse_strict_positive_u32(val, FIND_DEPTH_MAX) orelse {
                    return .{ .fallback = .unsupported_flag };
                };
            },
            .entry_type => {
                if (out.entry_type != .any) return .{ .fallback = .unsupported_flag };
                const kind = std.meta.stringToEnum(FindTypeWord, val) orelse {
                    return .{ .fallback = .unsupported_flag };
                };
                out.entry_type = switch (kind) {
                    .f => .file,
                    .d => .dir,
                };
            },
        }
    }
    if (out.glob == null) return .{ .fallback = .missing_operand };
    return .{ .native = .{ .find_files = out } };
}

fn classify_git(words: []const []const u8) BinResult {
    assert(words.len >= 1);
    var i: usize = 1;
    while (i < words.len) : (i += 1) {
        const w = words[i];
        if (GIT_GLOBAL_FLAGS.get(w) != null) continue;
        if (is_flag(w)) return .{ .fallback = .unsupported_flag };
        break;
    }
    if (i >= words.len) return .{ .fallback = .missing_operand };
    const sub = GIT_SUBCMDS.get(words[i]) orelse return .{ .fallback = .unsupported_command };
    const rest = words[i + 1 ..];
    return switch (sub) {
        .status => classify_git_status(rest),
        .diff => classify_git_diff(rest),
        .log => classify_git_log(rest),
        .show => classify_git_show(rest),
    };
}

fn classify_git_status(args: []const []const u8) BinResult {
    var compact = false;
    for (args) |arg| {
        const flag = GIT_STATUS_FLAGS.get(arg) orelse return .{ .fallback = .unsupported_flag };
        switch (flag) {
            .short => compact = true,
        }
    }
    return .{ .native = .{ .git_read = .{ .op = .status, .compact = compact } } };
}

fn classify_git_diff(args: []const []const u8) BinResult {
    var staged = false;
    var path: ?[]const u8 = null;
    var after_sep = false;
    for (args) |arg| {
        if (!after_sep) {
            if (GIT_DIFF_FLAGS.get(arg)) |flag| {
                switch (flag) {
                    .staged => staged = true,
                    .end_opts => after_sep = true,
                }
                continue;
            }
            if (is_flag(arg)) return .{ .fallback = .unsupported_flag };
            // Without `--`, a positional argument to `git diff` could be a rev or a path.
            return .{ .fallback = .unsupported_flag };
        }
        if (path != null) return .{ .fallback = .multiple_operands };
        if (!is_valid_path_operand(arg)) return .{ .fallback = .unsafe_argument };
        path = arg;
    }
    return .{ .native = .{ .git_read = .{
        .op = .diff,
        .staged = staged,
        .path = path,
    } } };
}

fn classify_git_log(args: []const []const u8) BinResult {
    var limit: ?u32 = null;
    var compact = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (GIT_LOG_FLAGS.get(arg)) |flag| {
            switch (flag) {
                .count_next => {
                    if (i + 1 >= args.len) return .{ .fallback = .missing_operand };
                    i += 1;
                    limit = parse_strict_positive_u32(args[i], LINE_LIMIT_MAX) orelse {
                        return .{ .fallback = .unsupported_flag };
                    };
                },
                .oneline => compact = true,
            }
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--max-count=")) {
            limit = parse_strict_positive_u32(arg["--max-count=".len..], LINE_LIMIT_MAX) orelse {
                return .{ .fallback = .unsupported_flag };
            };
            continue;
        }
        if (std.mem.startsWith(u8, arg, "-n") and arg.len > 2) {
            limit = parse_strict_positive_u32(arg[2..], LINE_LIMIT_MAX) orelse {
                return .{ .fallback = .unsupported_flag };
            };
            continue;
        }
        if (is_flag(arg)) {
            limit = parse_strict_positive_u32(arg[1..], LINE_LIMIT_MAX) orelse {
                return .{ .fallback = .unsupported_flag };
            };
            continue;
        }
        return .{ .fallback = .unsupported_flag };
    }
    return .{ .native = .{ .git_read = .{
        .op = .log,
        .limit = limit,
        .compact = compact,
    } } };
}

fn classify_git_show(args: []const []const u8) BinResult {
    if (args.len == 0) return .{ .fallback = .missing_operand };
    if (args.len > 1) return .{ .fallback = .multiple_operands };
    const spec = args[0];
    if (spec.len == 0 or is_flag(spec)) return .{ .fallback = .unsupported_flag };
    if (std.mem.cutScalar(u8, spec, ':')) |parts| {
        const rev = parts[0];
        const path = parts[1];
        if (rev.len == 0 or path.len == 0) return .{ .fallback = .unsafe_argument };
        return .{ .native = .{ .git_read = .{ .op = .show, .rev = rev, .path = path } } };
    }
    return .{ .native = .{ .git_read = .{ .op = .show, .rev = spec } } };
}

fn is_double_dash(w: []const u8) bool {
    return w.len == 2 and w[0] == '-' and w[1] == '-';
}

fn is_flag(w: []const u8) bool {
    return w.len > 1 and w[0] == '-';
}

fn is_short_cluster(w: []const u8) bool {
    return w.len > 2 and w[0] == '-' and w[1] != '-';
}

const testing = std.testing;

test "run_dispatch: file read fast paths (cat, head, tail, wc -l)" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // cat <path>
    const cat_plan = try classify(arena, .{ .command = "cat src/main.zig" });
    try testing.expectEqual(std.meta.Tag(DispatchPlan).native, std.meta.activeTag(cat_plan));
    try testing.expectEqualStrings("src/main.zig", cat_plan.native.read_file.path);
    try testing.expectEqual(@as(?u32, null), cat_plan.native.read_file.lines);
    try testing.expectEqualStrings(
        "hint: ran natively; next time use read{path=\"src/main.zig\"}",
        try format_native_hint(arena, cat_plan.native),
    );

    // head default and explicit -n N / -N
    const head_default = try classify(arena, .{ .command = "head README.md" });
    try testing.expectEqualStrings("README.md", head_default.native.read_head.path);
    try testing.expectEqual(@as(?u32, 10), head_default.native.read_head.lines);

    const head_n = try classify(arena, .{ .command = "head -n 25 src/a.zig" });
    try testing.expectEqualStrings("src/a.zig", head_n.native.read_head.path);
    try testing.expectEqual(@as(?u32, 25), head_n.native.read_head.lines);
    try testing.expectEqualStrings(
        "hint: ran natively; next time use read{path=\"src/a.zig\", limit=25}",
        try format_native_hint(arena, head_n.native),
    );

    // tail default and -n N
    const tail_n = try classify(arena, .{ .command = "tail -n 40 logs/run.log" });
    try testing.expectEqualStrings("logs/run.log", tail_n.native.read_tail.path);
    try testing.expectEqual(@as(?u32, 40), tail_n.native.read_tail.lines);
    try testing.expectEqualStrings(
        "hint: ran natively; next time use read{path=\"logs/run.log\", tail=40}",
        try format_native_hint(arena, tail_n.native),
    );

    // wc -l <path>
    const wc_plan = try classify(arena, .{ .command = "wc -l server/src/root.zig" });
    try testing.expectEqualStrings("server/src/root.zig", wc_plan.native.line_count.path);
    try testing.expectEqualStrings(
        "hint: ran natively; next time use " ++
            "read{path=\"server/src/root.zig\", limit=1}.total",
        try format_native_hint(arena, wc_plan.native),
    );
}

test "run_dispatch: stat, df, ls, rg/grep, and find fast paths" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // stat
    const stat_plan = try classify(arena, .{ .command = "stat build.zig" });
    try testing.expectEqualStrings("build.zig", stat_plan.native.stat.path);
    try testing.expectEqualStrings(
        "hint: ran natively; next time use stat{path=\"build.zig\"}",
        try format_native_hint(arena, stat_plan.native),
    );

    // df [-h] [path]
    const df_bare = try classify(arena, .{ .command = "df" });
    try testing.expectEqual(@as(?[]const u8, null), df_bare.native.disk_free.path);
    try testing.expect(!df_bare.native.disk_free.human_readable);
    try testing.expectEqualStrings(
        "hint: ran natively; next time use disk_free{}",
        try format_native_hint(arena, df_bare.native),
    );

    const df_h = try classify(arena, .{ .command = "df -h /tmp" });
    try testing.expectEqualStrings("/tmp", df_h.native.disk_free.path.?);
    try testing.expect(df_h.native.disk_free.human_readable);
    try testing.expectEqualStrings(
        "hint: ran natively; next time use disk_free{path=\"/tmp\"}",
        try format_native_hint(arena, df_h.native),
    );

    // ls [path]
    const ls_root = try classify(arena, .{ .command = "ls" });
    try testing.expectEqualStrings(".", ls_root.native.list_dir.path);
    try testing.expectEqualStrings(
        "hint: ran natively; next time use files{path=\".\", depth=1}",
        try format_native_hint(arena, ls_root.native),
    );
    const ls_dir = try classify(arena, .{ .command = "ls server/src" });
    try testing.expectEqualStrings("server/src", ls_dir.native.list_dir.path);
    try testing.expect(!ls_dir.native.list_dir.show_hidden);
    try testing.expect(!ls_dir.native.list_dir.dirs_only);
    try testing.expectEqualStrings(
        "hint: ran natively; next time use " ++
            "files{path=\"server/src\", depth=1}",
        try format_native_hint(arena, ls_dir.native),
    );
    const ls_la = try classify(arena, .{ .command = "ls -la server/src" });
    try testing.expectEqualStrings("server/src", ls_la.native.list_dir.path);
    try testing.expect(ls_la.native.list_dir.show_hidden);
    try testing.expect(!ls_la.native.list_dir.dirs_only);
    const ls_alh = try classify(arena, .{ .command = "ls -alh -1F" });
    try testing.expectEqualStrings(".", ls_alh.native.list_dir.path);
    try testing.expect(ls_alh.native.list_dir.show_hidden);
    try testing.expect(!ls_alh.native.list_dir.dirs_only);
    const ls_d = try classify(arena, .{ .command = "ls -Ad server/src" });
    try testing.expectEqualStrings("server/src", ls_d.native.list_dir.path);
    try testing.expect(ls_d.native.list_dir.show_hidden);
    try testing.expect(ls_d.native.list_dir.dirs_only);
    // rg and grep
    const rg_plan = try classify(arena, .{ .command = "rg -i -g '*.zig' classify server/src" });
    try testing.expectEqualStrings("classify", rg_plan.native.grep.pattern);
    try testing.expectEqualStrings("server/src", rg_plan.native.grep.path);
    try testing.expectEqualStrings("*.zig", rg_plan.native.grep.glob.?);
    try testing.expect(rg_plan.native.grep.ignore_case);
    try testing.expectEqualStrings(
        "hint: ran natively; next time use " ++
            "grep{pattern=\"classify\", path=\"server/src\", glob=\"*.zig\", " ++
            "case=\"insensitive\"}",
        try format_native_hint(arena, rg_plan.native),
    );

    const grep_plan = try classify(arena, .{ .command = "grep -rnFl TODO src" });
    try testing.expectEqualStrings("TODO", grep_plan.native.grep.pattern);
    try testing.expectEqualStrings("src", grep_plan.native.grep.path);
    try testing.expect(grep_plan.native.grep.fixed_strings);
    try testing.expect(grep_plan.native.grep.files_with_matches);
    try testing.expectEqualStrings(
        "hint: ran natively; next time use " ++
            "grep{pattern=\"TODO\", path=\"src\", literal=true, count=true}",
        try format_native_hint(arena, grep_plan.native),
    );

    // find <path> -name <glob> [-maxdepth N] [-type d]
    const find_plan = try classify(arena, .{ .command = "find server/src -name '*.zig'" });
    try testing.expectEqualStrings("server/src", find_plan.native.find_files.path);
    try testing.expectEqualStrings("*.zig", find_plan.native.find_files.glob.?);
    try testing.expectEqualStrings(
        "hint: ran natively; next time use grep{path=\"server/src\", glob=\"*.zig\"}",
        try format_native_hint(arena, find_plan.native),
    );
    const find_depth = try classify(
        arena,
        .{ .command = "find server/src -maxdepth 2 -name '*.zig'" },
    );
    try testing.expectEqualStrings(
        "hint: ran natively; next time use grep{path=\"server/src\", glob=\"*.zig\", depth=2}",
        try format_native_hint(arena, find_depth.native),
    );
    const find_dirs = try classify(
        arena,
        .{ .command = "find server/src -maxdepth 1 -type d -name 'code*'" },
    );
    try testing.expectEqualStrings(
        "hint: ran natively; next time use " ++
            "files{path=\"server/src\", glob=\"code*\", " ++
            "depth=1, where={kind=\"dir\"}}",
        try format_native_hint(arena, find_dirs.native),
    );
}

test "run_dispatch: git read fast paths (status, diff, log, show)" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const st = try classify(arena, .{ .command = "git status" });
    try testing.expectEqual(FastGitRead.GitOp.status, st.native.git_read.op);
    try testing.expectEqualStrings(
        "hint: ran natively; next time use git{}",
        try format_native_hint(arena, st.native),
    );

    const diff_staged = try classify(arena, .{ .command = "git diff --cached -- src/a.zig" });
    try testing.expectEqual(FastGitRead.GitOp.diff, diff_staged.native.git_read.op);
    try testing.expect(diff_staged.native.git_read.staged);
    try testing.expectEqualStrings("src/a.zig", diff_staged.native.git_read.path.?);
    try testing.expectEqualStrings(
        "hint: ran natively; next time use git{staged=true, hunks=true, paths={\"src/a.zig\"}}",
        try format_native_hint(arena, diff_staged.native),
    );

    const diff_staged_alt = try classify(arena, .{ .command = "git diff --staged" });
    try testing.expect(diff_staged_alt.native.git_read.staged);
    try testing.expectEqual(@as(?[]const u8, null), diff_staged_alt.native.git_read.path);

    const log_plan = try classify(arena, .{ .command = "git --no-pager log -n 5 --oneline" });
    try testing.expectEqual(FastGitRead.GitOp.log, log_plan.native.git_read.op);
    try testing.expectEqual(@as(?u32, 5), log_plan.native.git_read.limit);
    try testing.expect(log_plan.native.git_read.compact);
    try testing.expectEqualStrings(
        "hint: ran natively; next time use git{log=5}",
        try format_native_hint(arena, log_plan.native),
    );

    const show_file = try classify(arena, .{ .command = "git show HEAD:build.zig" });
    try testing.expectEqual(FastGitRead.GitOp.show, show_file.native.git_read.op);
    try testing.expectEqualStrings("HEAD", show_file.native.git_read.rev.?);
    try testing.expectEqualStrings("build.zig", show_file.native.git_read.path.?);
    try testing.expectEqualStrings(
        "hint: ran natively; next time use git{show=\"HEAD:build.zig\"}",
        try format_native_hint(arena, show_file.native),
    );

    const show_rev = try classify(arena, .{ .command = "git show d0ce26e6a" });
    try testing.expectEqualStrings("d0ce26e6a", show_rev.native.git_read.rev.?);
    try testing.expectEqual(@as(?[]const u8, null), show_rev.native.git_read.path);
}

test "run_dispatch: argv mode and cross-platform Windows and Unix paths" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Explicit argv handles spaces, Windows backslashes, and .exe suffixes without shell quoting.
    const win_cat = try classify(arena, .{ .argv = &.{
        "C:\\Tools\\cat.exe",
        "C:\\Users\\alice\\My Project\\app.zig",
    } });
    try testing.expectEqualStrings(
        "C:\\Users\\alice\\My Project\\app.zig",
        win_cat.native.read_file.path,
    );

    // Explicit argv allows literal shell metacharacters in grep patterns safely.
    const argv_rg = try classify(arena, .{ .argv = &.{ "rg", "-F", "a | b > $c", "src" } });
    try testing.expectEqualStrings("a | b > $c", argv_rg.native.grep.pattern);
    try testing.expect(argv_rg.native.grep.fixed_strings);

    // Quoted Windows paths in command strings also stay unambiguous.
    const quoted_win = try classify(arena, .{
        .command = "cat \"C:\\Users\\alice\\notes.txt\"",
    });
    try testing.expectEqualStrings(
        "C:\\Users\\alice\\notes.txt",
        quoted_win.native.read_file.path,
    );

    // Unquoted backslashes in command strings are OS-ambiguous and fall back to shell.
    const unquoted_win = try classify(arena, .{ .command = "cat C:\\Users\\alice\\notes.txt" });
    try testing.expectEqual(FallbackReason.shell_syntax, unquoted_win.shell_fallback.reason);

    // Unix absolute binary paths work too.
    const unix_git = try classify(arena, .{ .argv = &.{ "/usr/bin/git", "status", "-s" } });
    try testing.expectEqual(FastGitRead.GitOp.status, unix_git.native.git_read.op);
    try testing.expect(unix_git.native.git_read.compact);
}

test "run_dispatch: ambiguous, chained, redirected, mutating, and build commands fall back" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Cases = struct { cmd: []const u8, reason: FallbackReason };
    const cases = [_]Cases{
        .{ .cmd = "", .reason = .empty },
        .{ .cmd = "   \t  ", .reason = .empty },
        .{ .cmd = "cat a.txt | grep foo", .reason = .shell_syntax },
        .{ .cmd = "cat a.txt > out.txt", .reason = .shell_syntax },
        .{ .cmd = "cat < a.txt", .reason = .shell_syntax },
        .{ .cmd = "cat a.txt && ls", .reason = .shell_syntax },
        .{ .cmd = "cat a.txt || echo nope", .reason = .shell_syntax },
        .{ .cmd = "ls; pwd", .reason = .shell_syntax },
        .{ .cmd = "cat $(echo a.txt)", .reason = .shell_syntax },
        .{ .cmd = "cat `echo a.txt`", .reason = .shell_syntax },
        .{ .cmd = "cat \"$FILE\"", .reason = .shell_syntax },
        .{ .cmd = "cat src/*.zig", .reason = .shell_syntax },
        .{ .cmd = "cat 'unclosed", .reason = .unclosed_quote },
        .{ .cmd = "FOO=1 cat a.txt", .reason = .env_assignment },
        .{ .cmd = "tail -f app.log", .reason = .unsupported_flag },
        .{ .cmd = "tail --follow app.log", .reason = .unsupported_flag },
        .{ .cmd = "tail -n +5 a.txt", .reason = .unsupported_flag },
        .{ .cmd = "ls -R src", .reason = .unsupported_flag },
        .{ .cmd = "ls -lt src", .reason = .unsupported_flag },
        .{ .cmd = "ls -S src", .reason = .unsupported_flag },
        .{ .cmd = "wc a.txt", .reason = .unsupported_flag },
        .{ .cmd = "wc -c a.txt", .reason = .unsupported_flag },
        .{ .cmd = "stat -c %s a.txt", .reason = .unsupported_flag },
        .{ .cmd = "df -i", .reason = .unsupported_flag },
        .{ .cmd = "cat a.txt b.txt", .reason = .multiple_operands },
        .{ .cmd = "grep foo", .reason = .missing_operand },
        .{ .cmd = "grep -v foo a.txt", .reason = .unsupported_flag },
        .{ .cmd = "rg -A 3 foo src", .reason = .unsupported_flag },
        .{ .cmd = "find src -name '*.zig' -delete", .reason = .unsupported_flag },
        .{ .cmd = "git commit -m 'msg'", .reason = .unsupported_command },
        .{ .cmd = "git push origin main", .reason = .unsupported_command },
        .{ .cmd = "git -C ../other status", .reason = .unsupported_flag },
        .{ .cmd = "git diff --stat", .reason = .unsupported_flag },
        .{ .cmd = "git log -p -n 3", .reason = .unsupported_flag },
        .{ .cmd = "zig build check", .reason = .unsupported_command },
        .{ .cmd = "make test", .reason = .unsupported_command },
        .{ .cmd = "cargo test", .reason = .unsupported_command },
        .{ .cmd = "npm test", .reason = .unsupported_command },
        .{ .cmd = "python3 -c 'print(1)'", .reason = .unsupported_command },
    };
    for (cases) |c| {
        const plan = try classify(arena, .{ .command = c.cmd });
        try testing.expectEqual(
            std.meta.Tag(DispatchPlan).shell_fallback,
            std.meta.activeTag(plan),
        );
        try testing.expectEqual(c.reason, plan.shell_fallback.reason);
    }

    // Over-long command and over-sized argv hit explicit limits.
    const huge = try arena.alloc(u8, COMMAND_BYTES_MAX + 1);
    @memset(huge, 'a');
    const long_plan = try classify(arena, .{ .command = huge });
    try testing.expectEqual(FallbackReason.too_long, long_plan.shell_fallback.reason);

    var many_args: [ARGS_MAX + 1][]const u8 = undefined;
    for (&many_args) |*slot| slot.* = "a";
    const many_plan = try classify(arena, .{ .argv = &many_args });
    try testing.expectEqual(FallbackReason.too_many_args, many_plan.shell_fallback.reason);
}

test "run_dispatch: ls outside project root falls back to shell while inside-root normalizes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Without root or outside root: absolute and parent-escaping paths fall back to shell.
    const outside_cases = [_]RunInput{
        .{ .argv = &.{ "ls", "/Users/example/projects" } },
        .{ .command = "ls /tmp" },
        .{ .command = "ls ../sibling" },
        .{ .command = "ls a/../../outside" },
        .{ .argv = &.{ "ls", "C:\\other\\dir" } },
    };
    for (outside_cases) |inp| {
        const plan = try classify_in_root(arena, inp, "/workspace/repo");
        try testing.expectEqual(
            std.meta.Tag(DispatchPlan).shell_fallback,
            std.meta.activeTag(plan),
        );
        try testing.expectEqual(FallbackReason.outside_root, plan.shell_fallback.reason);
    }

    // Sibling prefix "/workspace/repo-extra" must NOT match "/workspace/repo".
    const sibling = try classify_in_root(
        arena,
        .{ .argv = &.{ "ls", "/workspace/repo-extra" } },
        "/workspace/repo",
    );
    try testing.expectEqual(FallbackReason.outside_root, sibling.shell_fallback.reason);

    // Absolute paths inside root normalize to repo-relative paths and emit query{from="files"...}.
    const at_root = try classify_in_root(
        arena,
        .{ .argv = &.{ "ls", "/workspace/repo" } },
        "/workspace/repo",
    );
    try testing.expectEqualStrings(".", at_root.native.list_dir.path);
    try testing.expectEqualStrings(
        "hint: ran natively; next time use files{path=\".\", depth=1}",
        try format_native_hint(arena, at_root.native),
    );

    const inside = try classify_in_root(
        arena,
        .{ .argv = &.{ "ls", "/workspace/repo/server/src" } },
        "/workspace/repo",
    );
    try testing.expectEqualStrings("server/src", inside.native.list_dir.path);
    try testing.expectEqualStrings(
        "hint: ran natively; next time use " ++
            "files{path=\"server/src\", depth=1}",
        try format_native_hint(arena, inside.native),
    );
}

test "run_dispatch: pre-run guard locks ~/.ymir/env in top-level and unwrapped shells" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const v1 = try pre_run_guard(
        arena,
        .{ .command = "sh -c 'source ~/.ymir/env && echo $KEY'" },
        .{},
    );
    try testing.expectEqual(std.meta.Tag(PreRunVerdict).refuse, std.meta.activeTag(v1));
    try testing.expectEqual(
        std.meta.Tag(PreRunRefusal).ymir_env_lock,
        std.meta.activeTag(v1.refuse),
    );
    try testing.expectEqual(EnvLockReason.source_ymir_env, v1.refuse.ymir_env_lock.reason);
    try testing.expect(v1.refuse.ymir_env_lock.unwrapped);
    const msg1 = try format_pre_run_refusal(arena, v1.refuse);
    try testing.expect(std.mem.find(u8, msg1, "~/.ymir/env") != null);

    const v2 = try pre_run_guard(arena, .{ .command = ". ~/.ymir/env" }, .{});
    try testing.expectEqual(std.meta.Tag(PreRunVerdict).refuse, std.meta.activeTag(v2));
    try testing.expectEqual(EnvLockReason.source_ymir_env, v2.refuse.ymir_env_lock.reason);

    const v3 = try pre_run_guard(
        arena,
        .{ .argv = &.{ "bash", "-c", "cat $HOME/.ymir/env.local" } },
        .{},
    );
    try testing.expectEqual(std.meta.Tag(PreRunVerdict).refuse, std.meta.activeTag(v3));
    try testing.expectEqual(EnvLockReason.read_ymir_env, v3.refuse.ymir_env_lock.reason);

    const v4 = try pre_run_guard(
        arena,
        .{ .command = "cat ../.ymir/env" },
        .{ .cwd = "/home/u/project", .home = "/home/u" },
    );
    try testing.expectEqual(std.meta.Tag(PreRunVerdict).refuse, std.meta.activeTag(v4));
    try testing.expectEqual(EnvLockReason.read_ymir_env, v4.refuse.ymir_env_lock.reason);
}

test "run_dispatch: pre-run guard unwraps sh -c/bash -c redirects and allows builds/tests" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Unwrapped pipeline `bash -c 'cat src/foo.zig | grep bar'` -> read{}/grep{}.
    const pipe_v = try pre_run_guard(
        arena,
        .{ .command = "bash -c 'cat src/foo.zig | grep bar'" },
        .{},
    );
    try testing.expectEqual(std.meta.Tag(PreRunVerdict).refuse, std.meta.activeTag(pipe_v));
    try testing.expect(pipe_v.refuse.redirect.unwrapped);
    try testing.expect(pipe_v.refuse.redirect.has_target(.read));
    try testing.expect(pipe_v.refuse.redirect.has_target(.grep));
    const pipe_msg = try format_pre_run_refusal(arena, pipe_v.refuse);
    try testing.expect(std.mem.find(u8, pipe_msg, "read{}") != null);
    try testing.expect(std.mem.find(u8, pipe_msg, "grep{}") != null);

    // Unwrapped `sh -c 'curl -s https://example.com'` -> http{}.
    const curl_v = try pre_run_guard(
        arena,
        .{ .command = "sh -c 'curl -s https://example.com'" },
        .{},
    );
    try testing.expectEqual(std.meta.Tag(PreRunVerdict).refuse, std.meta.activeTag(curl_v));
    try testing.expectEqual(RedirectTarget.http, curl_v.refuse.redirect.first.target());
    const curl_msg = try format_pre_run_refusal(arena, curl_v.refuse);
    try testing.expect(std.mem.find(u8, curl_msg, "http{}") != null);

    // Unwrapped ls, git, and inline python -> typed redirects.
    const ls_v = try pre_run_guard(arena, .{ .command = "sh -c 'ls -la'" }, .{});
    try testing.expectEqual(RedirectTarget.files, ls_v.refuse.redirect.first.target());

    const git_v = try pre_run_guard(arena, .{ .command = "bash -c 'git status'" }, .{});
    try testing.expectEqual(RedirectTarget.git, git_v.refuse.redirect.first.target());

    const py_v = try pre_run_guard(
        arena,
        .{ .command = "sh -c 'python3 -c \"print(1)\"'" },
        .{},
    );
    try testing.expectEqual(RedirectTarget.lua_inline, py_v.refuse.redirect.first.target());

    // #1008 guardrail: legitimate build, test, binary, and script commands are always allowed.
    const allowed = [_][]const u8{
        "zig build test",
        "bash -c 'zig build check && ./zig-out/bin/ymir-gui --headless --script smoke.lua'",
        "odin test src/runner",
        "cargo test",
        "npm test",
        "make check",
        "./scripts/run_checks.sh",
        "zig build test | grep FAIL",
        "cat a.txt > build/out.txt",
        "python3 scripts/bench.py",
    };
    for (allowed) |cmd| {
        const verdict = try pre_run_guard(arena, .{ .command = cmd }, .{});
        try testing.expectEqual(std.meta.Tag(PreRunVerdict).allow, std.meta.activeTag(verdict));
    }
}

test "run_dispatch: redirect guard skips outside-root fallbacks" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqual(@as(?RedirectHit, null), try check_shell_redirect(arena, .{
        .input = .{ .command = "ls /tmp" },
        .reason = .outside_root,
    }, .{}));
    try std.testing.expect(try check_shell_redirect(arena, .{
        .input = .{ .command = "sh -c 'ls -la'" },
        .reason = .shell_syntax,
    }, .{}) != null);
    try std.testing.expect(try check_shell_redirect(arena, .{
        .input = .{ .argv = &.{ "cat", "src/main.zig" } },
        .reason = .shell_syntax,
    }, .{}) != null);
}
