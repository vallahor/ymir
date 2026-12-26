//! Shared closed `ShellCommand` enum, `RedirectTarget` / `Redirect` tagged union, pre-run
//! `sh -c` / `bash -c` / `zsh -c` unwrapper, always-on `~/.ymir/env` floor lock, and pre-run
//! shell redirect guard for `run{}`.
//!
//! Reuses `policy/shell_tokens.zig` and `policy/bash.zig` for shell tokenization, wrapper
//! unwrapping, and path resolution so `run_dispatch.zig`, `policy/gate.zig`, and
//! `harness/shell_hints.zig` share one typed vocabulary.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const shell_tokens = @import("shell_tokens.zig");
const bash = @import("bash.zig");

/// Maximum command length inspected before bailing safely.
pub const COMMAND_BYTES_MAX: usize = 64 * 1024;
/// Maximum nested shell bodies unwrapped in one command.
const SOURCES_MAX: u32 = 32;
/// Maximum nesting depth for `sh -c` / `bash -c` / `env -S` unwrapping.
const DEPTH_MAX: u32 = 8;
/// Maximum leaf segments kept for one command.
const SEGMENTS_MAX: usize = 64;
/// Maximum words inspected per simple command.
const WORDS_MAX: usize = 256;
/// Maximum distinct redirect targets collected for one command.
pub const TARGETS_MAX: usize = std.enums.values(RedirectTarget).len;

/// Closed set of shell commands recognized by the redirect guard and shell hints.
pub const ShellCommand = enum(u8) {
    cat,
    head,
    tail,
    less,
    more,
    wc,
    grep,
    egrep,
    fgrep,
    rg,
    strings,
    find,
    fd,
    ls,
    stat,
    df,
    ps,
    pgrep,
    sleep,
    git,
    curl,
    wget,
    jq,
    sed,
    awk,
    python,
    node,
    ruby,
    perl,
    php,
    lua,
    deno,
    bun,
    rscript,
    echo,
    source,
    dot,
    which,
    command,
    other,

    /// Parses a command word (basename, quotes/parens trimmed, versioned interpreters folded).
    pub fn parse(raw: []const u8) ShellCommand {
        const trimmed = std.mem.trim(u8, raw, "'\"(");
        const name = command_basename(trimmed);
        if (name.len == 0) return .other;
        if (SHELL_COMMANDS.get(name)) |cmd| return cmd;
        if (is_versioned_prefix(name, "python")) return .python;
        if (is_versioned_prefix(name, "ruby")) return .ruby;
        if (is_versioned_prefix(name, "perl")) return .perl;
        if (is_versioned_prefix(name, "lua")) return .lua;
        return .other;
    }
};

const SHELL_COMMANDS = std.StaticStringMap(ShellCommand).initComptime(.{
    .{ "cat", .cat },
    .{ "head", .head },
    .{ "tail", .tail },
    .{ "less", .less },
    .{ "more", .more },
    .{ "wc", .wc },
    .{ "grep", .grep },
    .{ "egrep", .egrep },
    .{ "fgrep", .fgrep },
    .{ "rg", .rg },
    .{ "strings", .strings },
    .{ "find", .find },
    .{ "fd", .fd },
    .{ "ls", .ls },
    .{ "stat", .stat },
    .{ "df", .df },
    .{ "ps", .ps },
    .{ "pgrep", .pgrep },
    .{ "sleep", .sleep },
    .{ "git", .git },
    .{ "curl", .curl },
    .{ "wget", .wget },
    .{ "jq", .jq },
    .{ "sed", .sed },
    .{ "awk", .awk },
    .{ "python", .python },
    .{ "python2", .python },
    .{ "python3", .python },
    .{ "node", .node },
    .{ "nodejs", .node },
    .{ "ruby", .ruby },
    .{ "perl", .perl },
    .{ "php", .php },
    .{ "lua", .lua },
    .{ "deno", .deno },
    .{ "bun", .bun },
    .{ "Rscript", .rscript },
    .{ "echo", .echo },
    .{ "source", .source },
    .{ ".", .dot },
    .{ "which", .which },
    .{ "command", .command },
});

/// Closed set of native codemode helpers that replace redirected shell commands.
pub const RedirectTarget = enum(u8) {
    read,
    grep,
    grep_count,
    grep_binary,
    files,
    git,
    http,
    stat,
    disk_free,
    procs,
    wait,
    lua_inline,
    which,

    pub fn helper(target: RedirectTarget) []const u8 {
        return REDIRECT_HELPERS.get(target);
    }
};

pub const REDIRECT_HELPERS = std.EnumArray(RedirectTarget, []const u8).init(.{
    .read = "read{}",
    .grep = "grep{}",
    .grep_count = "grep{pattern=\"re\", path=\"dir\"}:agg(\"path\", {n=\"count\"})",
    .grep_binary = "grep{pattern=\"re\", path=\"file\", binary=true}",
    .files = "files{}",
    .git = "git{args={...}}",
    .http = "http{}",
    .stat = "stat{}",
    .disk_free = "disk_free{}",
    .procs = "db{from=\"procs\"}",
    .wait = "wait{}",
    .lua_inline = "Lua inline",
    .which = "which{}",
});

/// Tagged union mapping a matched shell command to its exact native codemode helper.
pub const Redirect = union(RedirectTarget) {
    read: ShellCommand,
    grep: ShellCommand,
    grep_count: ShellCommand,
    grep_binary: ShellCommand,
    files: ShellCommand,
    git: ShellCommand,
    http: ShellCommand,
    stat: ShellCommand,
    disk_free: ShellCommand,
    procs: ShellCommand,
    wait: ShellCommand,
    lua_inline: ShellCommand,
    which: ShellCommand,

    pub fn target(self: Redirect) RedirectTarget {
        return std.meta.activeTag(self);
    }

    pub fn command(self: Redirect) ShellCommand {
        return switch (self) {
            inline else => |cmd| cmd,
        };
    }

    pub fn helper(self: Redirect) []const u8 {
        return self.target().helper();
    }
};

/// Closed reason set for the always-on `~/.ymir/env` pre-run security floor lock.
pub const EnvLockReason = enum(u8) {
    source_ymir_env,
    read_ymir_env,
    write_ymir_env,
    reference_ymir_env,
};

pub const ENV_LOCK_RULES = std.EnumArray(EnvLockReason, []const u8).init(.{
    .source_ymir_env = "floor:ymir_env_source",
    .read_ymir_env = "floor:ymir_env_read",
    .write_ymir_env = "floor:ymir_env_write",
    .reference_ymir_env = "floor:ymir_env_reference",
});

pub const ENV_LOCK_NOTES = std.EnumArray(EnvLockReason, []const u8).init(.{
    .source_ymir_env = "env_lock=source_ymir_env",
    .read_ymir_env = "env_lock=read_ymir_env",
    .write_ymir_env = "env_lock=write_ymir_env",
    .reference_ymir_env = "env_lock=reference_ymir_env",
});

pub const ENV_LOCK_WHYS = std.EnumArray(EnvLockReason, []const u8).init(.{
    .source_ymir_env = "Refused pre-run (floor:ymir_env_source): sourcing ~/.ymir/env is locked " ++
        "in run{} to protect credentials.",
    .read_ymir_env = "Refused pre-run (floor:ymir_env_read): reading ~/.ymir/env is locked " ++
        "in run{} to protect credentials.",
    .write_ymir_env = "Refused pre-run (floor:ymir_env_write): modifying ~/.ymir/env is locked " ++
        "in run{} to protect credentials.",
    .reference_ymir_env = "Refused pre-run (floor:ymir_env_reference): accessing ~/.ymir/env " ++
        "is locked in run{} to protect credentials.",
});

pub fn env_lock_rule(reason: EnvLockReason) []const u8 {
    return ENV_LOCK_RULES.get(reason);
}

pub fn env_lock_audit_note(reason: EnvLockReason) []const u8 {
    return ENV_LOCK_NOTES.get(reason);
}

pub fn env_lock_why(reason: EnvLockReason) []const u8 {
    return ENV_LOCK_WHYS.get(reason);
}

/// Result when a command attempts to access `~/.ymir/env*`.
pub const EnvLockHit = struct {
    reason: EnvLockReason,
    command: ShellCommand = .other,
    unwrapped: bool = false,
};

/// Result when a command (or unwrapped `sh -c`/`bash -c` body) consists purely of redirected
/// shell commands.
pub const RedirectHit = struct {
    first: Redirect,
    targets: [TARGETS_MAX]RedirectTarget,
    target_len: u8,
    unwrapped: bool,
    /// The whole call that does the work of the command, "" when only the helper is known.
    call: []const u8 = "",

    pub fn target_slice(self: *const RedirectHit) []const RedirectTarget {
        return self.targets[0..self.target_len];
    }

    pub fn has_target(self: *const RedirectHit, target: RedirectTarget) bool {
        for (self.target_slice()) |item| {
            if (item == target) return true;
        }
        return false;
    }

    /// Formats a crisp pre-run refusal naming the exact native codemode helper(s).
    pub fn format_refusal(self: *const RedirectHit, arena: Allocator) Allocator.Error![]const u8 {
        assert(self.target_len > 0 and self.target_len <= TARGETS_MAX);
        if (self.call.len > 0) {
            return arena.print("Refused pre-run: Use {s} instead of run{{}}.", .{self.call});
        }
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(arena, "Refused pre-run: Use ");
        var shown: u32 = 0;
        for (self.target_slice()) |target| {
            // The search of binary files also covers a text search in the same command.
            if (target == .grep and self.has_target(.grep_binary)) continue;
            if (shown > 0) try out.append(arena, '/');
            try out.appendSlice(arena, target.helper());
            shown += 1;
        }
        try out.appendSlice(arena, " instead of run{}.");
        return out.items;
    }
};

/// Context for resolving relative and variable-expanded paths during `~/.ymir/env` inspection.
pub const GuardContext = struct {
    cwd: []const u8 = "",
    home: []const u8 = "",
    io: ?std.Io = null,
    /// The project folder: a program file below it is the project's own, whatever its name.
    root: []const u8 = "",
};

/// One leaf command segment produced by unwrapping `sh -c` / `bash -c` / `zsh -c` / `env -S`.
pub const Segment = struct {
    words: []const []const u8,
    raw_words: []const []const u8 = &.{},
    redirect_targets: []const RedirectWord = &.{},
    dir: []const u8 = "",
    redir_dir: []const u8 = "",
    unwrapped: bool = false,
    has_output_redirect: bool = false,
    has_heredoc: bool = false,
    piped_from_prev: bool = false,
    depth: u32 = 0,
};

pub const RedirectWord = struct {
    word: []const u8,
    is_write: bool,
};

const OuterWord = struct {
    word: []const u8,
    dir: []const u8,
    is_head: bool = false,
    unwrapped: bool = false,
};

const OuterRedirect = struct {
    redir: RedirectWord,
    dir: []const u8,
    unwrapped: bool = false,
};

const NestedScript = struct {
    text: []const u8,
    dir: []const u8,
};

const HeredocDir = struct {
    redirect_start: u32,
    dir: []const u8,
};

const UnwrapResult = struct {
    segments: []const Segment,
    /// Words and redirect targets captured on stripped outer wrappers and leading assignments.
    outer_words: []const OuterWord,
    outer_redirects: []const OuterRedirect,
    /// Here-doc bodies and `$(...)`/backtick bodies with the `dir` active at their segment.
    nested: []const NestedScript = &.{},
    /// True if any wrapper hit `DEPTH_MAX` or `SOURCES_MAX` or `COMMAND_BYTES_MAX`.
    truncated: bool = false,
};

const Source = struct {
    text: []const u8,
    depth: u32,
    unwrapped: bool,
    dir: []const u8 = "",
};

/// `sh`, `bash` or another shell that takes a script after `-c`, by name or by path.
pub fn is_shell(word: []const u8) bool {
    return SHELL_BINS.has(command_basename(word));
}

const ShellBin = enum { sh, bash, zsh, dash, ksh };
const SHELL_BINS = std.StaticStringMap(ShellBin).initComptime(.{
    .{ "sh", .sh },
    .{ "bash", .bash },
    .{ "zsh", .zsh },
    .{ "dash", .dash },
    .{ "ksh", .ksh },
});

const WrapperBin = enum {
    nohup,
    time,
    command,
    exec,
    builtin,
    nice,
    stdbuf,
    caffeinate,
    timeout,
    env,
};
const WRAPPER_BINS = std.StaticStringMap(WrapperBin).initComptime(.{
    .{ "nohup", .nohup },
    .{ "time", .time },
    .{ "command", .command },
    .{ "exec", .exec },
    .{ "builtin", .builtin },
    .{ "nice", .nice },
    .{ "stdbuf", .stdbuf },
    .{ "caffeinate", .caffeinate },
    .{ "timeout", .timeout },
    .{ "env", .env },
});

const ShellKeyword = enum {
    @"{",
    @"}",
    @"!",
    time,
    then,
    do,
    @"else",
    elif,
    @"if",
    @"while",
    until,
    done,
    fi,
    esac,
    function,
};

const EnvOption = enum { @"-S", @"--split-string", @"-C", @"--chdir", @"-u", @"--" };
const ENV_OPTIONS = std.StaticStringMap(EnvOption).initComptime(.{
    .{ "-S", .@"-S" },
    .{ "--split-string", .@"--split-string" },
    .{ "-C", .@"-C" },
    .{ "--chdir", .@"--chdir" },
    .{ "-u", .@"-u" },
    .{ "--", .@"--" },
});

const TimeoutOption = enum { @"-s", @"-k", @"--signal", @"--kill-after" };
const TIMEOUT_OPTIONS = std.StaticStringMap(TimeoutOption).initComptime(.{
    .{ "-s", .@"-s" },
    .{ "-k", .@"-k" },
    .{ "--signal", .@"--signal" },
    .{ "--kill-after", .@"--kill-after" },
});

const GitGlobalFlag = enum { takes_value, standalone };
const GIT_GLOBAL_FLAGS = std.StaticStringMap(GitGlobalFlag).initComptime(.{
    .{ "-C", .takes_value },
    .{ "-c", .takes_value },
    .{ "--git-dir", .takes_value },
    .{ "--work-tree", .takes_value },
    .{ "--namespace", .takes_value },
    .{ "--super-prefix", .takes_value },
    .{ "--attr-source", .takes_value },
    .{ "-p", .standalone },
    .{ "--paginate", .standalone },
    .{ "-P", .standalone },
    .{ "--no-pager", .standalone },
    .{ "--bare", .standalone },
    .{ "--no-replace-objects", .standalone },
    .{ "--no-lazy-fetch", .standalone },
    .{ "--no-optional-locks", .standalone },
    .{ "--no-advice", .standalone },
    .{ "--literal-pathspecs", .standalone },
    .{ "--glob-pathspecs", .standalone },
    .{ "--noglob-pathspecs", .standalone },
    .{ "--icase-pathspecs", .standalone },
});

const GIT_REDIRECT_SUBCMDS = std.StaticStringMap(void).initComptime(.{
    .{ "status", {} },
    .{ "diff", {} },
    .{ "log", {} },
    .{ "show", {} },
    .{ "blame", {} },
    .{ "add", {} },
    .{ "commit", {} },
    .{ "cherry-pick", {} },
    .{ "merge", {} },
    .{ "rebase", {} },
    .{ "switch", {} },
    .{ "branch", {} },
    .{ "tag", {} },
    .{ "stash", {} },
    .{ "restore", {} },
    .{ "reset", {} },
    .{ "fetch", {} },
    .{ "pull", {} },
    .{ "push", {} },
    .{ "rm", {} },
    .{ "mv", {} },
});

const FIND_MUTATING_ACTIONS = std.StaticStringMap(void).initComptime(.{
    .{ "-exec", {} },
    .{ "-execdir", {} },
    .{ "-ok", {} },
    .{ "-okdir", {} },
    .{ "-delete", {} },
    .{ "-fprint", {} },
    .{ "-fprint0", {} },
    .{ "-fprintf", {} },
    .{ "-fls", {} },
});

const FD_EXEC_FLAGS = std.StaticStringMap(void).initComptime(.{
    .{ "-x", {} },
    .{ "--exec", {} },
    .{ "-X", {} },
    .{ "--exec-batch", {} },
});

const STD_DEVICES = std.StaticStringMap(void).initComptime(.{
    .{ "/dev/null", {} },
    .{ "/dev/stdout", {} },
    .{ "/dev/stderr", {} },
});

const WRITER_BINS = std.StaticStringMap(void).initComptime(.{
    .{ "tee", {} },
    .{ "rm", {} },
    .{ "touch", {} },
    .{ "truncate", {} },
    .{ "shred", {} },
    .{ "unlink", {} },
    .{ "chmod", {} },
    .{ "chown", {} },
    .{ "cp", {} },
    .{ "mv", {} },
    .{ "install", {} },
    .{ "ln", {} },
    .{ "dd", {} },
});

/// Joins `argv` into one shell command, each word in single quotes.
pub fn argv_command(arena: Allocator, argv: []const []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (argv, 0..) |arg, i| {
        if (i > 0) try out.append(arena, ' ');
        try out.append(arena, '\'');
        for (arg) |ch| {
            if (ch == '\'') {
                try out.appendSlice(arena, "'\\''");
            } else {
                try out.append(arena, ch);
            }
        }
        try out.append(arena, '\'');
    }
    return out.items;
}

/// Unwraps top-level and nested `sh -c` / `bash -lc` / `zsh -c` / `env ... bash -c` bodies into
/// leaf `Segment`s using `policy/shell_tokens.zig` and `policy/bash.zig`.
pub fn unwrap_segments(arena: Allocator, command: []const u8) Allocator.Error![]const Segment {
    const res = try unwrap_detailed(arena, command, "", "");
    return res.segments;
}

/// Always-on pre-run `~/.ymir/env*` lock: inspects top-level and unwrapped segments as well as
/// `policy/bash.parse` resolved file reads/writes (catching `$HOME`, `${HOME}`, `$PWD`, relative
/// traversal, heredocs, and symlinks). Active even when `policy_enabled=off`.
pub fn check_ymir_env_lock(
    arena: Allocator,
    command: []const u8,
    ctx: GuardContext,
) Allocator.Error!?EnvLockHit {
    return check_env_lock_at(arena, command, ctx, 0);
}

fn check_env_lock_at(
    arena: Allocator,
    command: []const u8,
    ctx: GuardContext,
    depth: u32,
) Allocator.Error!?EnvLockHit {
    if (command.len == 0) return null;
    if (command.len > COMMAND_BYTES_MAX) {
        if (references_ymir_env(command)) {
            return .{ .reason = .reference_ymir_env };
        }
        return null;
    }

    const unwrapped = try unwrap_detailed(arena, command, ctx.cwd, ctx.home);
    const home_low = if (ctx.home.len > 0) try bash.lock_path(arena, ctx.home) else "";

    for (unwrapped.outer_redirects) |entry| {
        if (references_ymir_env(entry.redir.word) or
            try resolves_to_ymir_env(arena, entry.dir, entry.redir.word, ctx.home, home_low))
        {
            return .{
                .reason = if (entry.redir.is_write) .write_ymir_env else .read_ymir_env,
                .unwrapped = entry.unwrapped,
            };
        }
    }
    for (unwrapped.outer_words) |entry| {
        if (references_ymir_env(entry.word) or
            try word_resolves_to_ymir_env(
                arena,
                entry.dir,
                entry.word,
                ctx.home,
                home_low,
                entry.is_head,
            ))
        {
            return .{ .reason = .reference_ymir_env, .unwrapped = entry.unwrapped };
        }
    }

    var saw_source = false;
    for (unwrapped.segments) |seg| {
        const cmd = if (seg.words.len > 0) ShellCommand.parse(seg.words[0]) else .other;
        if (cmd == .source or cmd == .dot) saw_source = true;
        for (seg.redirect_targets) |redir| {
            const redir_hit = references_ymir_env(redir.word) or
                try resolves_to_ymir_env(arena, seg.redir_dir, redir.word, ctx.home, home_low) or
                (seg.dir.ptr != seg.redir_dir.ptr and
                    try resolves_to_ymir_env(arena, seg.dir, redir.word, ctx.home, home_low));
            if (redir_hit) {
                return .{
                    .reason = if (redir.is_write) .write_ymir_env else .read_ymir_env,
                    .command = cmd,
                    .unwrapped = seg.unwrapped,
                };
            }
        }
        for (seg.raw_words) |word| {
            if (references_ymir_env(word)) {
                return .{
                    .reason = env_lock_reason_for(cmd, seg.words),
                    .command = cmd,
                    .unwrapped = seg.unwrapped,
                };
            }
        }
        for (seg.words, 0..) |word, i| {
            if (try word_resolves_to_ymir_env(
                arena,
                seg.dir,
                word,
                ctx.home,
                home_low,
                i == 0,
            )) {
                return .{
                    .reason = env_lock_reason_for(cmd, seg.words),
                    .command = cmd,
                    .unwrapped = seg.unwrapped,
                };
            }
        }
    }

    // Here-doc bodies (`sh <<'EOF'`) and `$(...)`/backtick bodies run in their segment's `dir`.
    if (depth < DEPTH_MAX) {
        for (unwrapped.nested) |script| {
            const nested_ctx: GuardContext = .{
                .cwd = script.dir,
                .home = ctx.home,
                .io = ctx.io,
            };
            if (try check_env_lock_at(arena, script.text, nested_ctx, depth + 1)) |hit| {
                var nested_hit = hit;
                nested_hit.unwrapped = true;
                return nested_hit;
            }
        }
    }
    // Reuse `policy/bash.parse` to catch variable-expanded (`$HOME`, `${HOME}`, `$PWD`),
    // relative (`../.ymir/env`, `env -C ~ cat .ymir/env`), heredoc, and `eval` forms.
    if (ctx.cwd.len > 0 or ctx.home.len > 0) {
        const parsed = try bash.parse(arena, command, .{
            .cwd = if (ctx.cwd.len > 0) ctx.cwd else "/",
            .home = ctx.home,
            .io = ctx.io,
        });
        for (parsed.actions) |item| {
            if (item.kind != .file_read and item.kind != .file_write) continue;
            const locked = try bash.lock_path(arena, item.target);
            const low = if (locked.len > 0 and locked[0] == '/')
                try normalize_path(arena, locked)
            else
                locked;
            if (resolved_path_is_ymir_env(low, home_low)) {
                const reason: EnvLockReason = if (item.kind == .file_write)
                    .write_ymir_env
                else if (saw_source)
                    .source_ymir_env
                else
                    .read_ymir_env;
                return .{
                    .reason = reason,
                    .command = if (saw_source) .source else .other,
                    .unwrapped = unwrapped_any(unwrapped.segments),
                };
            }
        }
    }
    return null;
}

/// Pre-run shell redirect guard: unwraps `sh -c` / `bash -c` / `zsh -c` / `env ... bash -c`
/// segments and returns a `RedirectHit` iff every leaf segment is a pure redirected shell-out.
///
/// Legitimate build/test/project-script commands (`zig build`, `cargo`, `npm`, `make`,
/// `./zig-out/bin/...`, `./scripts/...`, `go test`, pipelines headed by a build/test binary,
/// or commands with file output redirections) always return `null`.
/// So does a program file of the project named like a system tool (`./target/debug/rg`).
pub fn check_redirect(
    arena: Allocator,
    command: []const u8,
    ctx: GuardContext,
) Allocator.Error!?RedirectHit {
    if (command.len == 0 or command.len > COMMAND_BYTES_MAX) return null;
    const unwrapped = try unwrap_detailed(arena, command, ctx.cwd, ctx.home);
    if (unwrapped.truncated or unwrapped.segments.len == 0) return null;

    var first: ?Redirect = null;
    var targets: [TARGETS_MAX]RedirectTarget = undefined;
    var target_len: u8 = 0;
    var seen: std.EnumSet(RedirectTarget) = .empty;
    var any_unwrapped = false;

    for (unwrapped.segments) |seg| {
        if (seg.unwrapped) any_unwrapped = true;
        const redir = classify_segment_redirect(seg, unwrapped.segments.len) orelse return null;
        if (try is_project_program(arena, seg, ctx)) return null;
        if (first == null) first = redir;
        const tag = redir.target();
        if (!seen.contains(tag)) {
            seen.insert(tag);
            targets[target_len] = tag;
            target_len += 1;
        }
    }

    return .{
        .first = first orelse return null,
        .targets = targets,
        .target_len = target_len,
        .unwrapped = any_unwrapped,
    };
}

/// Whether the segment runs a file of the project by its path, after links are followed.
fn is_project_program(arena: Allocator, seg: Segment, ctx: GuardContext) Allocator.Error!bool {
    const word = seg.words[0];
    const io = ctx.io orelse return false;
    if (std.mem.findScalar(u8, word, '/') == null) return false;
    if (!std.fs.path.isAbsolute(ctx.root)) return false;
    if (!std.fs.path.isAbsolute(seg.dir) and !std.fs.path.isAbsolute(word)) return false;
    const path = try std.fs.path.resolveAlloc(arena, &.{ seg.dir, word });
    const cwd = std.Io.Dir.cwd();
    const program = cwd.realPathFileAlloc(io, path, arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false, // No such program: the name decides.
    };
    const root = cwd.realPathFileAlloc(io, ctx.root, arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return program.len > root.len and std.mem.startsWith(u8, program, root) and
        std.fs.path.isSep(program[root.len]);
}

fn unwrapped_any(segments: []const Segment) bool {
    for (segments) |seg| {
        if (seg.unwrapped) return true;
    }
    return false;
}

const UnwrapState = struct {
    arena: Allocator,
    home: []const u8,
    queue: std.ArrayList(Source) = .empty,
    segments: std.ArrayList(Segment) = .empty,
    outer_words: std.ArrayList(OuterWord) = .empty,
    outer_redirects: std.ArrayList(OuterRedirect) = .empty,
    nested: std.ArrayList(NestedScript) = .empty,
    truncated: bool = false,
};

fn unwrap_detailed(
    arena: Allocator,
    command: []const u8,
    initial_dir: []const u8,
    home: []const u8,
) Allocator.Error!UnwrapResult {
    var state: UnwrapState = .{ .arena = arena, .home = home };

    if (command.len > COMMAND_BYTES_MAX) {
        return .{
            .segments = &.{},
            .outer_words = &.{},
            .outer_redirects = &.{},
            .truncated = true,
        };
    }

    try state.queue.append(arena, .{
        .text = command,
        .depth = 0,
        .unwrapped = false,
        .dir = initial_dir,
    });
    var popped: u32 = 0;
    var head: usize = 0;
    while (head < state.queue.items.len) : (head += 1) {
        if (popped >= SOURCES_MAX) {
            state.truncated = true;
            break;
        }
        popped += 1;
        const src = state.queue.items[head];
        const tokens = shell_tokens.lex(arena, src.text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FlowLimit => {
                state.truncated = true;
                break;
            },
        };
        try collect_segments(&state, tokens, src);
    }

    return .{
        .segments = state.segments.items,
        .outer_words = state.outer_words.items,
        .outer_redirects = state.outer_redirects.items,
        .nested = state.nested.items,
        .truncated = state.truncated,
    };
}

const PendingRedirect = enum { read, write, heredoc, dup };

const DirState = struct {
    dir: []const u8,
    prev_dir: []const u8 = "",
    heredocs: std.ArrayList(HeredocDir) = .empty,
};

fn collect_segments(
    state: *UnwrapState,
    tokens: []const shell_tokens.Token,
    src: Source,
) Allocator.Error!void {
    const arena = state.arena;
    var raw: std.ArrayList([]const u8) = .empty;
    var redirs: std.ArrayList(RedirectWord) = .empty;
    var has_output_redirect = false;
    var has_heredoc = false;
    var piped_from_prev = false;
    var pending: ?PendingRedirect = null;
    var dirs: DirState = .{ .dir = src.dir };
    var dir_stack: std.ArrayList([]const u8) = .empty;
    var cmd_heredoc_start: usize = 0;

    for (tokens) |tok| {
        switch (tok.op) {
            .comment => continue,
            .body, .odd_body, .open_body => {
                const start = @min(tok.start, src.text.len);
                const end = @min(@max(tok.end, start), src.text.len);
                const body_dir = heredoc_dir(dirs.heredocs.items, tok.redirect_start) orelse
                    dirs.dir;
                try push_nested(
                    arena,
                    &state.nested,
                    src.text[start..end],
                    body_dir,
                    &state.truncated,
                );
                continue;
            },
            .word => {
                try collect_substitutions(
                    arena,
                    tok.word,
                    dirs.dir,
                    &state.nested,
                    &state.truncated,
                );
                if (pending) |kind| {
                    pending = null;
                    switch (kind) {
                        .write => {
                            try redirs.append(arena, .{ .word = tok.word, .is_write = true });
                            if (!STD_DEVICES.has(tok.word)) has_output_redirect = true;
                        },
                        .read => {
                            try redirs.append(arena, .{ .word = tok.word, .is_write = false });
                        },
                        .heredoc => {
                            has_heredoc = true;
                            try redirs.append(arena, .{ .word = tok.word, .is_write = false });
                        },
                        .dup => {},
                    }
                    continue;
                }
                if (tok.flow == .syntax) continue;
                if (raw.items.len < WORDS_MAX) {
                    try raw.append(arena, tok.word);
                } else {
                    state.truncated = true;
                }
            },
            .read => pending = .read,
            .write, .append, .clobber, .write_all, .append_all, .read_write => pending = .write,
            .heredoc, .heredoc_tabs => {
                has_heredoc = true;
                pending = .heredoc;
                try dirs.heredocs.append(arena, .{ .redirect_start = tok.start, .dir = dirs.dir });
            },
            .herestring => {
                has_heredoc = true;
                pending = .heredoc;
            },
            .write_dup, .read_dup => pending = .dup,
            .pipe, .pipe_all => {
                pending = null;
                try finalize_command(
                    state,
                    raw.items,
                    redirs.items,
                    has_output_redirect,
                    has_heredoc,
                    piped_from_prev,
                    true,
                    src,
                    &dirs,
                    cmd_heredoc_start,
                );
                raw = .empty;
                redirs = .empty;
                has_output_redirect = false;
                has_heredoc = false;
                piped_from_prev = true;
                cmd_heredoc_start = dirs.heredocs.items.len;
            },
            .newline,
            .semicolon,
            .and_and,
            .or_or,
            .background,
            .open,
            .close,
            .group_open,
            .group_close,
            .case_end,
            .process_out,
            .process_in,
            => {
                pending = null;
                try finalize_command(
                    state,
                    raw.items,
                    redirs.items,
                    has_output_redirect,
                    has_heredoc,
                    piped_from_prev,
                    false,
                    src,
                    &dirs,
                    cmd_heredoc_start,
                );
                raw = .empty;
                redirs = .empty;
                has_output_redirect = false;
                has_heredoc = false;
                piped_from_prev = false;
                if (tok.op == .open or tok.op == .process_in or tok.op == .process_out) {
                    try dir_stack.append(arena, dirs.dir);
                } else if (tok.op == .close) {
                    if (dir_stack.pop()) |saved| dirs.dir = saved;
                }
                cmd_heredoc_start = dirs.heredocs.items.len;
            },
        }
    }

    try finalize_command(
        state,
        raw.items,
        redirs.items,
        has_output_redirect,
        has_heredoc,
        piped_from_prev,
        false,
        src,
        &dirs,
        cmd_heredoc_start,
    );
}

fn finalize_command(
    state: *UnwrapState,
    raw: []const []const u8,
    redirs: []const RedirectWord,
    has_output_redirect: bool,
    has_heredoc: bool,
    piped_from_prev: bool,
    piped_to_next: bool,
    src: Source,
    dirs: *DirState,
    cmd_heredoc_start: usize,
) Allocator.Error!void {
    const arena = state.arena;
    const redir_dir = dirs.dir;
    if (raw.len == 0) {
        for (redirs) |redir| {
            try state.outer_redirects.append(arena, .{
                .redir = redir,
                .dir = redir_dir,
                .unwrapped = src.unwrapped,
            });
        }
        return;
    }

    var cmd_dir: []const u8 = dirs.dir;
    var is_head: [WORDS_MAX]bool = @splat(false);
    var at: usize = 0;
    var steps: u32 = 0;
    while (at < raw.len and steps < WORDS_MAX) : (steps += 1) {
        const word = raw[at];
        if (is_assignment(word)) {
            at += 1;
            continue;
        }
        if (std.meta.stringToEnum(ShellKeyword, word)) |kw| {
            if (at < WORDS_MAX) is_head[at] = true;
            at += if (kw == .function) 2 else 1;
            continue;
        }
        const wrapper = WRAPPER_BINS.get(command_basename(word)) orelse break;
        if (wrapper == .command and has_command_probe(raw[at + 1 ..])) break;
        if (at < WORDS_MAX) is_head[at] = true;
        at += 1;
        var split_pushed = false;
        while (at < raw.len and steps < WORDS_MAX) : (steps += 1) {
            const opt = raw[at];
            if (wrapper == .env and is_assignment(opt)) {
                at += 1;
                continue;
            }
            if (opt.len == 0 or opt[0] != '-') {
                if (wrapper == .timeout and opt.len > 0 and std.ascii.isDigit(opt[0])) {
                    at += 1;
                    continue;
                }
                break;
            }
            if (wrapper == .env) {
                if (env_chdir_value(opt, raw[at + 1 ..])) |chdir_val| {
                    cmd_dir = (try resolve_path(arena, cmd_dir, chdir_val, state.home)) orelse "";
                }
                if (!split_pushed) {
                    if (try env_split_string(arena, opt, raw[at + 1 ..])) |split| {
                        split_pushed = true;
                        if (src.depth < DEPTH_MAX) {
                            const skip_idx: usize = if (split.consumed_next) at + 1 else at;
                            for (raw, 0..) |w, idx| {
                                if (idx == skip_idx) continue;
                                try state.outer_words.append(arena, .{
                                    .word = w,
                                    .dir = cmd_dir,
                                    .is_head = idx < WORDS_MAX and is_head[idx],
                                    .unwrapped = src.unwrapped,
                                });
                            }
                            for (redirs) |redir| {
                                try state.outer_redirects.append(arena, .{
                                    .redir = redir,
                                    .dir = redir_dir,
                                    .unwrapped = src.unwrapped,
                                });
                            }
                            update_heredoc_dirs(dirs.heredocs.items[cmd_heredoc_start..], cmd_dir);
                            try state.queue.append(arena, .{
                                .text = split.cmd,
                                .depth = src.depth + 1,
                                .unwrapped = true,
                                .dir = cmd_dir,
                            });
                            return;
                        }
                        state.truncated = true;
                    }
                }
            }
            at += 1;
            if (is_end_opts(opt)) break;
            const takes_val = switch (wrapper) {
                .env => blk: {
                    const eo = ENV_OPTIONS.get(opt) orelse break :blk false;
                    break :blk eo == .@"-C" or eo == .@"--chdir" or eo == .@"-u" or
                        eo == .@"-S" or eo == .@"--split-string";
                },
                .timeout => TIMEOUT_OPTIONS.has(opt),
                .nice => NICE_VALUE_OPTIONS.has(opt),
                .stdbuf => opt.len == 2 and std.mem.findScalar(u8, "ioe", opt[1]) != null,
                else => false,
            };
            if (takes_val and at < raw.len) at += 1;
        }
    }

    update_heredoc_dirs(dirs.heredocs.items[cmd_heredoc_start..], cmd_dir);

    if (at >= raw.len) {
        // Assignment-only or bare-wrapper statement (`env`, `BASH_ENV=env`): inspect outer words.
        for (raw, 0..) |w, idx| {
            try state.outer_words.append(arena, .{
                .word = w,
                .dir = cmd_dir,
                .is_head = idx < WORDS_MAX and is_head[idx],
                .unwrapped = src.unwrapped,
            });
        }
        for (redirs) |redir| {
            try state.outer_redirects.append(arena, .{
                .redir = redir,
                .dir = redir_dir,
                .unwrapped = src.unwrapped,
            });
        }
        return;
    }

    if (at < WORDS_MAX) is_head[at] = true;
    const words = raw[at..];
    const head_name = command_basename(words[0]);
    if (SHELL_BINS.has(head_name)) {
        switch (bash.shell_input(words[1..])) {
            .command => |c| if (c.script) |script| {
                if (src.depth < DEPTH_MAX) {
                    // Keep every outer word but the script: `--rcfile FILE`, `$0`, `$1`, ...
                    // (`bash -c 'source "$1"' _ ~/.ymir/env`, `BASH_ENV=env bash -c true`).
                    for (raw, 0..) |word, idx| {
                        if (word.ptr == script.ptr and word.len == script.len) continue;
                        try state.outer_words.append(arena, .{
                            .word = word,
                            .dir = cmd_dir,
                            .is_head = idx < WORDS_MAX and is_head[idx],
                            .unwrapped = src.unwrapped,
                        });
                    }
                    for (redirs) |redir| {
                        try state.outer_redirects.append(arena, .{
                            .redir = redir,
                            .dir = redir_dir,
                            .unwrapped = src.unwrapped,
                        });
                    }
                    try state.queue.append(arena, .{
                        .text = script,
                        .depth = src.depth + 1,
                        .unwrapped = true,
                        .dir = cmd_dir,
                    });
                    return;
                }
                state.truncated = true;
            },
            .stdin, .operand => {},
        }
    }

    // Preserve stripped leading assignments / wrapper args (e.g. `BASH_ENV=env cat foo`) for lock.
    for (raw[0..at], 0..) |word, idx| {
        try state.outer_words.append(arena, .{
            .word = word,
            .dir = cmd_dir,
            .is_head = idx < WORDS_MAX and is_head[idx],
            .unwrapped = src.unwrapped,
        });
    }

    if (state.segments.items.len >= SEGMENTS_MAX) {
        state.truncated = true;
        return;
    }
    try state.segments.append(arena, .{
        .words = words,
        .raw_words = raw,
        .redirect_targets = redirs,
        .dir = cmd_dir,
        .redir_dir = redir_dir,
        .unwrapped = src.unwrapped,
        .has_output_redirect = has_output_redirect,
        .has_heredoc = has_heredoc,
        .piped_from_prev = piped_from_prev,
        .depth = src.depth,
    });

    if (!piped_from_prev and !piped_to_next) {
        if (dir_change_target(words)) |target| {
            if (is_stdin_dash(target)) {
                const next = dirs.prev_dir;
                dirs.prev_dir = dirs.dir;
                dirs.dir = next;
            } else {
                dirs.prev_dir = dirs.dir;
                dirs.dir = (try resolve_path(arena, cmd_dir, target, state.home)) orelse "";
            }
        }
    }
}

const NICE_VALUE_OPTIONS = std.StaticStringMap(void).initComptime(.{
    .{ "-n", {} },
});

const TAIL_FOLLOW_FLAGS = std.StaticStringMap(void).initComptime(.{
    .{ "--follow", {} },
});

const LS_RECURSIVE_FLAGS = std.StaticStringMap(void).initComptime(.{
    .{ "--recursive", {} },
});

const SED_QUIET_FLAGS = std.StaticStringMap(void).initComptime(.{
    .{ "-n", {} },
    .{ "--quiet", {} },
    .{ "--silent", {} },
});

const PythonFlag = enum { end_opts, module, stdin };
const PYTHON_FLAGS = std.StaticStringMap(PythonFlag).initComptime(.{
    .{ "--", .end_opts },
    .{ "-m", .module },
    .{ "-", .stdin },
});

const NodeFlag = enum { end_opts, eval_inline };
const NODE_FLAGS = std.StaticStringMap(NodeFlag).initComptime(.{
    .{ "--", .end_opts },
    .{ "-e", .eval_inline },
    .{ "--eval", .eval_inline },
    .{ "-p", .eval_inline },
    .{ "--print", .eval_inline },
    .{ "-", .eval_inline },
});

const DENO_INLINE_SUBCMDS = std.StaticStringMap(void).initComptime(.{
    .{ "eval", {} },
});

const DoubleDash = enum { @"--" };
const SingleDash = enum { @"-" };

fn is_end_opts(word: []const u8) bool {
    return std.meta.stringToEnum(DoubleDash, word) == .@"--";
}

fn is_stdin_dash(word: []const u8) bool {
    return std.meta.stringToEnum(SingleDash, word) == .@"-";
}

const EnvSplit = struct {
    cmd: []const u8,
    consumed_next: bool,
};

fn env_split_string(
    arena: Allocator,
    opt: []const u8,
    rest: []const []const u8,
) Allocator.Error!?EnvSplit {
    if (std.mem.startsWith(u8, opt, "--split-string=")) {
        return .{
            .cmd = try arena.dupe(u8, opt["--split-string=".len..]),
            .consumed_next = false,
        };
    }
    if (std.mem.startsWith(u8, opt, "-S") and opt.len > 2) {
        return .{ .cmd = try arena.dupe(u8, opt[2..]), .consumed_next = false };
    }
    if (ENV_OPTIONS.get(opt)) |eo| {
        if ((eo == .@"-S" or eo == .@"--split-string") and rest.len > 0) {
            return .{ .cmd = try arena.dupe(u8, rest[0]), .consumed_next = true };
        }
    }
    return null;
}

fn env_chdir_value(opt: []const u8, rest: []const []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, opt, "--chdir=")) return opt["--chdir=".len..];
    if (std.mem.startsWith(u8, opt, "-C") and opt.len > 2) return opt[2..];
    if (ENV_OPTIONS.get(opt)) |eo| {
        if ((eo == .@"-C" or eo == .@"--chdir") and rest.len > 0) return rest[0];
    }
    return null;
}

fn update_heredoc_dirs(entries: []HeredocDir, cmd_dir: []const u8) void {
    for (entries) |*entry| entry.dir = cmd_dir;
}

fn heredoc_dir(entries: []const HeredocDir, redirect_start: u32) ?[]const u8 {
    for (entries) |entry| {
        if (entry.redirect_start == redirect_start) return entry.dir;
    }
    return null;
}

/// Whether a grep command prints counts, not lines: `-c`, `-rc`, `--count`.
fn counts_lines(args: []const []const u8) bool {
    for (args) |arg| {
        if (is_end_opts(arg)) return false;
        if (std.mem.eql(u8, arg, "--count")) return true;
        if (arg.len < 2 or arg[0] != '-' or arg[1] == '-') continue;
        // The letters after a flag that takes a value are the value (`-tc` is a file type).
        const end = std.mem.findAny(u8, arg, "efgmtABCT") orelse arg.len;
        if (std.mem.findScalar(u8, arg[0..end], 'c') != null) return true;
    }
    return false;
}

fn classify_segment_redirect(seg: Segment, total_segments: usize) ?Redirect {
    if (seg.words.len == 0) return null;
    // #1008 guardrail: file output redirections (`>`, `>>`) write artifacts; never refuse.
    if (seg.has_output_redirect) return null;

    const cmd = ShellCommand.parse(seg.words[0]);
    const args = seg.words[1..];
    return switch (cmd) {
        .cat => if (seg.has_heredoc) null else .{ .read = .cat },
        .head => .{ .read = .head },
        .tail => if (has_tail_follow(args)) null else .{ .read = .tail },
        .less, .more, .wc => .{ .read = cmd },
        .grep, .egrep, .fgrep, .rg => switch (binary_search(cmd, args)) {
            .no => if (counts_lines(args)) .{ .grep_count = cmd } else .{ .grep = cmd },
            .yes => .{ .grep_binary = cmd },
            .no_form => null,
        },
        .strings => if (strings_has_no_form(args)) null else .{ .grep_binary = .strings },
        .ls => if (!seg.unwrapped and total_segments == 1 and has_recursive_ls(args))
            null
        else
            .{ .files = .ls },
        .find => if (has_find_mutating_action(args)) null else .{ .files = .find },
        .fd => if (has_fd_exec(args)) null else .{ .files = .fd },
        .stat => .{ .stat = .stat },
        .df => .{ .disk_free = .df },
        .which => .{ .which = .which },
        .command => if (has_command_probe(args)) .{ .which = .command } else null,
        .ps, .pgrep => .{ .procs = cmd },
        .sleep => .{ .wait = .sleep },
        .curl, .wget => .{ .http = cmd },
        .git => if (is_redirected_git(args)) .{ .git = .git } else null,
        .jq, .awk => .{ .lua_inline = cmd },
        .sed => if (is_sed_range_read(args)) .{ .read = .sed } else .{ .lua_inline = .sed },
        .python, .node, .ruby, .perl, .php, .lua, .deno, .bun, .rscript => if (is_inline_code(
            cmd,
            args,
            seg.has_heredoc,
        )) .{ .lua_inline = cmd } else null,
        .echo, .source, .dot, .other => null,
    };
}
fn has_command_probe(args: []const []const u8) bool {
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--")) return false;
        if (std.mem.eql(u8, arg, "-v") or std.mem.eql(u8, arg, "-V")) return true;
    }
    return false;
}

/// What the options of a grep command ask of binary files.
const BinarySearch = enum {
    no,
    /// `-a`, `--text` or `--binary-files=text`: `grep{binary=true}` does it.
    yes,
    /// The same with an option that `grep{binary=true}` cannot do: lines of context, byte
    /// offsets, NUL records or matches over lines.
    no_form,
};

fn binary_search(cmd: ShellCommand, args: []const []const u8) BinarySearch {
    const takes_value: []const u8 = if (cmd == .rg) "efmABCgtTrMjdE" else "efmABCdD";
    const no_form: []const u8 = if (cmd == .rg) "ABCbU0123456789" else "ABCbz0123456789";
    var text = false;
    var other = false;
    var is_value = false;
    for (args) |arg| {
        if (is_value) {
            is_value = false;
            continue;
        }
        if (is_end_opts(arg)) break;
        if (std.mem.startsWith(u8, arg, "--")) {
            const name = arg[0 .. std.mem.findScalar(u8, arg, '=') orelse arg.len];
            text = text or std.mem.eql(u8, arg, "--text") or
                std.mem.eql(u8, arg, "--binary-files=text");
            other = other or BINARY_NO_FORM.has(name);
            is_value = name.len == arg.len and
                (std.mem.eql(u8, name, "--regexp") or std.mem.eql(u8, name, "--file"));
            continue;
        }
        if (arg.len < 2 or arg[0] != '-') continue;
        for (arg[1..], 2..) |flag, next| {
            if (flag == 'a') text = true;
            if (std.mem.findScalar(u8, no_form, flag) != null) other = true;
            if (std.mem.findScalar(u8, takes_value, flag) != null) {
                is_value = next == arg.len;
                break;
            }
        }
    }
    if (!text) return .no;
    return if (other) .no_form else .yes;
}

const BINARY_NO_FORM = std.StaticStringMap(void).initComptime(.{
    .{"--context"},
    .{"--before-context"},
    .{"--after-context"},
    .{"--byte-offset"},
    .{"--null-data"},
    .{"--multiline"},
    .{"--multiline-dotall"},
});

/// The options of `strings` that `grep{binary=true}` cannot do: file offsets (`-t`, `-o`) and
/// the wide encodings (`-e`).
fn strings_has_no_form(args: []const []const u8) bool {
    var is_value = false;
    for (args) |arg| {
        if (is_value) {
            is_value = false;
            continue;
        }
        if (is_end_opts(arg)) break;
        if (std.mem.startsWith(u8, arg, "--radix") or
            std.mem.startsWith(u8, arg, "--encoding")) return true;
        if (arg.len < 2 or arg[0] != '-' or arg[1] == '-') continue;
        for (arg[1..], 2..) |flag, next| {
            if (std.mem.findScalar(u8, "toe", flag) != null) return true;
            if (flag == 'n') {
                is_value = next == arg.len;
                break;
            }
        }
    }
    return false;
}

fn has_tail_follow(args: []const []const u8) bool {
    for (args) |arg| {
        if (is_end_opts(arg)) break;
        if (TAIL_FOLLOW_FLAGS.has(arg) or std.mem.startsWith(u8, arg, "--follow=")) {
            return true;
        }
        if (arg.len >= 2 and arg[0] == '-' and arg[1] != '-') {
            if (std.mem.findAny(u8, arg[1..], "fF") != null) return true;
        }
    }
    return false;
}

fn has_recursive_ls(args: []const []const u8) bool {
    for (args) |arg| {
        if (is_end_opts(arg)) break;
        if (LS_RECURSIVE_FLAGS.has(arg)) return true;
        if (arg.len >= 2 and arg[0] == '-' and arg[1] != '-') {
            if (std.mem.findScalar(u8, arg[1..], 'R') != null) return true;
        }
    }
    return false;
}

fn has_find_mutating_action(args: []const []const u8) bool {
    for (args) |arg| {
        if (FIND_MUTATING_ACTIONS.has(arg)) return true;
    }
    return false;
}

fn has_fd_exec(args: []const []const u8) bool {
    for (args) |arg| {
        if (is_end_opts(arg)) break;
        if (FD_EXEC_FLAGS.has(arg)) return true;
    }
    return false;
}

fn is_redirected_git(args: []const []const u8) bool {
    var i: usize = 0;
    while (i < args.len and i < WORDS_MAX) : (i += 1) {
        const word = args[i];
        if (GIT_GLOBAL_FLAGS.get(word)) |flag| {
            if (flag == .takes_value) i += 1;
            continue;
        }
        if (std.mem.startsWith(u8, word, "-C") or
            std.mem.startsWith(u8, word, "-c") or
            std.mem.startsWith(u8, word, "--git-dir=") or
            std.mem.startsWith(u8, word, "--work-tree=") or
            std.mem.startsWith(u8, word, "--namespace="))
        {
            continue;
        }
        if (word.len > 0 and word[0] == '-') continue;
        return GIT_REDIRECT_SUBCMDS.has(word);
    }
    return false;
}

fn is_sed_range_read(args: []const []const u8) bool {
    if (args.len < 3) return false;
    if (!SED_QUIET_FLAGS.has(args[0])) return false;
    return std.mem.endsWith(u8, args[1], "p");
}

fn is_inline_code(cmd: ShellCommand, args: []const []const u8, has_heredoc: bool) bool {
    if (args.len == 0) return has_heredoc;
    return switch (cmd) {
        .python => blk: {
            for (args) |arg| {
                if (PYTHON_FLAGS.get(arg)) |flag| switch (flag) {
                    .end_opts => break,
                    .module => break :blk false,
                    .stdin => break :blk true,
                };
                if (arg.len >= 2 and arg[0] == '-' and arg[1] != '-') {
                    if (std.mem.findScalar(u8, arg[1..], 'c') != null) break :blk true;
                    continue;
                }
                if (arg.len > 0 and arg[0] != '-') break :blk false;
            }
            break :blk has_heredoc;
        },
        .node, .bun => blk: {
            for (args) |arg| {
                if (NODE_FLAGS.get(arg)) |flag| switch (flag) {
                    .end_opts => break,
                    .eval_inline => break :blk true,
                };
                if (arg.len > 0 and arg[0] != '-') break :blk false;
            }
            break :blk has_heredoc;
        },
        .deno => DENO_INLINE_SUBCMDS.has(args[0]),
        .ruby, .lua, .rscript => has_short_flag_before_script(args, "e") or has_heredoc,
        .perl => has_short_flag_before_script(args, "eE") or has_heredoc,
        .php => has_short_flag_before_script(args, "r") or has_heredoc,
        else => false,
    };
}

fn has_short_flag_before_script(args: []const []const u8, letters: []const u8) bool {
    for (args) |arg| {
        if (is_end_opts(arg)) break;
        if (is_stdin_dash(arg)) return true;
        if (arg.len >= 2 and arg[0] == '-' and arg[1] != '-') {
            if (std.mem.findAny(u8, arg[1..], letters) != null) return true;
            continue;
        }
        if (arg.len > 0 and arg[0] != '-') return false;
    }
    return false;
}

fn env_lock_reason_for(cmd: ShellCommand, words: []const []const u8) EnvLockReason {
    if (cmd == .source or cmd == .dot) return .source_ymir_env;
    if (words.len > 0 and WRITER_BINS.has(command_basename(words[0]))) return .write_ymir_env;
    return switch (cmd) {
        .cat,
        .head,
        .tail,
        .less,
        .more,
        .wc,
        .grep,
        .egrep,
        .fgrep,
        .rg,
        .strings,
        .sed,
        .awk,
        .jq,
        .python,
        .node,
        .ruby,
        .perl,
        .php,
        .lua,
        .deno,
        .bun,
        .rscript,
        .curl,
        .wget,
        => .read_ymir_env,
        else => .reference_ymir_env,
    };
}

/// Lexical check for `~/.ymir/env*`, `$HOME/.ymir/env*`, `${HOME}/.ymir/env*`, `/.ymir/env*`,
/// or `.ymir/env*` on a path/assignment boundary (case-insensitive, `/` and `\`, with any
/// `//` or `/./` between `.ymir` and `env`).
pub fn references_ymir_env(word: []const u8) bool {
    const stem = ".ymir";
    var from: usize = 0;
    while (from < word.len) {
        const at = std.ascii.findIgnoreCasePos(word, from, stem) orelse break;
        from = at + 1;
        const ok_before = at == 0 or
            std.mem.findScalar(u8, " \t\n\r\x0b\x0c=:~/'\"\\(", word[at - 1]) != null;
        if (ok_before and env_follows(word[at + stem.len ..])) return true;
    }
    return false;
}

/// Whether `rest` (the text after `.ymir`) is one or more separators, with any `.` parts
/// between them, and then `env`.
fn env_follows(rest: []const u8) bool {
    var at: usize = 0;
    var separators: usize = 0;
    while (at < rest.len) {
        const byte = rest[at];
        if (byte == '/' or byte == '\\') {
            separators += 1;
            at += 1;
            continue;
        }
        const dot_part = byte == '.' and separators > 0 and
            (at + 1 == rest.len or rest[at + 1] == '/' or rest[at + 1] == '\\');
        if (!dot_part) break;
        at += 1;
    }
    return separators > 0 and std.ascii.startsWithIgnoreCase(rest[at..], "env");
}

const NESTED_MAX = 32;

fn push_nested(
    arena: Allocator,
    nested: *std.ArrayList(NestedScript),
    text: []const u8,
    dir: []const u8,
    truncated: *bool,
) Allocator.Error!void {
    if (text.len == 0) return;
    if (nested.items.len >= NESTED_MAX) {
        truncated.* = true;
        return;
    }
    try nested.append(arena, .{ .text = text, .dir = dir });
}

/// Appends the bodies of the `$(...)` and backtick substitutions that `word` keeps as written.
fn collect_substitutions(
    arena: Allocator,
    word: []const u8,
    dir: []const u8,
    nested: *std.ArrayList(NestedScript),
    truncated: *bool,
) Allocator.Error!void {
    var at: usize = 0;
    while (at < word.len) {
        const backtick = word[at] == '`';
        const dollar_paren = word[at] == '$' and at + 1 < word.len and word[at + 1] == '(';
        if (!backtick and !dollar_paren) {
            at += 1;
            continue;
        }
        const end = shell_tokens.substitution_end(word, at);
        const open: usize = if (backtick) 1 else 2;
        const close: u8 = if (backtick) '`' else ')';
        const closed = end > at + open and word[end - 1] == close;
        const body_end = if (closed) end - 1 else end;
        if (body_end > at + open) {
            try push_nested(arena, nested, word[at + open .. body_end], dir, truncated);
        }
        at = @max(end, at + 1);
    }
}

const DirCommand = enum { cd, pushd };

/// The folder a `cd`/`pushd` segment moves to (`~` when it names none), else null.
fn dir_change_target(words: []const []const u8) ?[]const u8 {
    if (words.len == 0) return null;
    _ = std.meta.stringToEnum(DirCommand, words[0]) orelse return null;
    var i: usize = 1;
    while (i < words.len) : (i += 1) {
        const word = words[i];
        if (is_end_opts(word)) return if (i + 1 < words.len) words[i + 1] else "~";
        if (word.len > 1 and word[0] == '-') continue;
        return word;
    }
    return "~";
}

/// The length of a leading `~`, `$HOME`, or `${HOME}` that ends the word or a path part.
fn home_prefix_len(word: []const u8) ?usize {
    const prefixes = [_][]const u8{ "${HOME}", "$HOME", "~" };
    for (prefixes) |prefix| {
        if (!std.mem.startsWith(u8, word, prefix)) continue;
        if (word.len == prefix.len or word[prefix.len] == '/') return prefix.len;
    }
    return null;
}

/// Lexically resolves `word` against `base` (an absolute folder) and `home` (`/~` if unknown).
/// Null when the word holds another expansion or no absolute folder is known.
fn resolve_path(
    arena: Allocator,
    base: []const u8,
    word: []const u8,
    home: []const u8,
) Allocator.Error!?[]const u8 {
    if (word.len == 0) return null;
    var root: []const u8 = base;
    var rest: []const u8 = word;
    if (home_prefix_len(word)) |n| {
        root = if (home.len > 0) home else "/~";
        rest = word[n..];
    } else if (word[0] == '/') {
        root = "/";
    }
    if (std.mem.findAny(u8, rest, "$`") != null) return null;
    if (root.len == 0 or root[0] != '/') return null;
    return try normalize_path(arena, try std.mem.concat(arena, u8, &.{ root, "/", rest }));
}

const PathPart = enum { @".", @".." };

/// Collapses `//`, `/./`, and `..` parts of an absolute path.
fn normalize_path(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, path, "/\\");
    while (it.next()) |part| {
        if (std.meta.stringToEnum(PathPart, part)) |dot| switch (dot) {
            .@"." => continue,
            .@".." => {
                _ = parts.pop();
                continue;
            },
        };
        try parts.append(arena, part);
    }
    if (parts.items.len == 0) return "/";
    var out: std.ArrayList(u8) = .empty;
    for (parts.items) |part| {
        try out.append(arena, '/');
        try out.appendSlice(arena, part);
    }
    return out.items;
}

fn word_resolves_to_ymir_env(
    arena: Allocator,
    dir: []const u8,
    word: []const u8,
    home: []const u8,
    home_low: []const u8,
    is_head: bool,
) Allocator.Error!bool {
    if (word.len == 0) return false;
    if (is_head) {
        if (std.mem.findAny(u8, word, "/\\") == null) return false;
        return resolves_to_ymir_env(arena, dir, word, home, home_low);
    }
    if (word[0] == '-') {
        const eq = std.mem.findScalar(u8, word, '=') orelse return false;
        return resolves_to_ymir_env(arena, dir, word[eq + 1 ..], home, home_low);
    }
    if (try resolves_to_ymir_env(arena, dir, word, home, home_low)) return true;
    if (std.mem.findScalar(u8, word, '=')) |eq| {
        if (try resolves_to_ymir_env(arena, dir, word[eq + 1 ..], home, home_low)) return true;
    }
    return false;
}

fn resolves_to_ymir_env(
    arena: Allocator,
    dir: []const u8,
    word: []const u8,
    home: []const u8,
    home_low: []const u8,
) Allocator.Error!bool {
    const abs = (try resolve_path(arena, dir, word, home)) orelse return false;
    const low = try std.ascii.allocLowerString(arena, abs);
    return resolved_path_is_ymir_env(low, home_low);
}

fn resolved_path_is_ymir_env(low: []const u8, home_low: []const u8) bool {
    if (home_low.len > 0) {
        const trimmed_home = std.mem.trimEnd(u8, home_low, "/");
        if (std.mem.startsWith(u8, low, trimmed_home)) {
            const rest = low[trimmed_home.len..];
            if (std.mem.startsWith(u8, rest, "/.ymir/env")) return true;
        }
    }
    if (std.mem.find(u8, low, "/.ymir/local/worktrees/") != null) return false;
    return std.mem.find(u8, low, "/.ymir/env") != null;
}

fn command_basename(word: []const u8) []const u8 {
    if (word.len == 0) return "";
    if (word.len == 1 and word[0] == '.') return word;
    const slash = std.mem.findLastAny(u8, word, "/\\");
    return if (slash) |idx| word[idx + 1 ..] else word;
}

fn is_assignment(word: []const u8) bool {
    const eq = std.mem.findScalar(u8, word, '=') orelse return false;
    if (eq == 0) return false;
    const name = word[0..eq];
    if (!std.ascii.isAlphabetic(name[0]) and name[0] != '_') return false;
    for (name[1..]) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '_') return false;
    }
    return true;
}

fn is_versioned_prefix(name: []const u8, prefix: []const u8) bool {
    if (!std.mem.startsWith(u8, name, prefix)) return false;
    const tail = name[prefix.len..];
    if (tail.len == 0) return false;
    if (!std.ascii.isDigit(tail[0])) return false;
    for (tail[1..]) |ch| {
        if (!std.ascii.isDigit(ch) and ch != '.') return false;
    }
    return true;
}

const testing = std.testing;

test "shell_redirect: closed ShellCommand parsing and versioned interpreters" {
    try testing.expectEqual(ShellCommand.cat, ShellCommand.parse("cat"));
    try testing.expectEqual(ShellCommand.cat, ShellCommand.parse("/bin/cat"));
    try testing.expectEqual(ShellCommand.grep, ShellCommand.parse("/usr/bin/grep"));
    try testing.expectEqual(ShellCommand.python, ShellCommand.parse("python3"));
    try testing.expectEqual(ShellCommand.python, ShellCommand.parse("python3.12"));
    try testing.expectEqual(ShellCommand.node, ShellCommand.parse("nodejs"));
    try testing.expectEqual(ShellCommand.source, ShellCommand.parse("source"));
    try testing.expectEqual(ShellCommand.dot, ShellCommand.parse("."));
    try testing.expectEqual(ShellCommand.other, ShellCommand.parse("zig"));
    try testing.expectEqual(ShellCommand.other, ShellCommand.parse("./zig-out/bin/ymir-gui"));
}

test "shell_redirect: a search of a binary file names grep{binary=true}" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const form = "Use grep{pattern=\"re\", path=\"file\", binary=true}";
    for ([_][]const u8{
        "grep -a needle app.bin",
        "/usr/bin/grep -a -o 'needle.*' app.bin | head -5",
        "grep -aoE 'x+' app.bin",
        "grep --binary-files=text needle app.bin",
        "rg --text needle app.bin",
        "strings app.bin | grep needle",
    }) |command| {
        const redirect = (try check_redirect(arena, command, .{})) orelse
            return error.TestUnexpectedResult;
        const shown = try redirect.format_refusal(arena);
        testing.expect(std.mem.find(u8, shown, form) != null) catch |err| {
            std.debug.print("{s}: {s}\n", .{ command, shown });
            return err;
        };
        try testing.expect(std.mem.find(u8, shown, "/grep{}") == null);
    }
    // A search at the end of a pipe does not permit the file read before it.
    for ([_][]const u8{ "cat src/foo.zig | grep -a bar", "cat app.bin | strings" }) |command| {
        const redirect = (try check_redirect(arena, command, .{})) orelse
            return error.TestUnexpectedResult;
        try testing.expectEqualStrings(
            "Refused pre-run: Use read{}/grep{pattern=\"re\", path=\"file\", binary=true} " ++
                "instead of run{}.",
            try redirect.format_refusal(arena),
        );
    }
    // `a` in the value of another option is not `-a`.
    const plain = (try check_redirect(arena, "grep -ebar src/foo.zig", .{})).?;
    const shown = try plain.format_refusal(arena);
    try testing.expect(std.mem.find(u8, shown, "binary=true") == null);
    // A build output is not a file search.
    for ([_][]const u8{
        "zig build | strings",                 "zig build | grep -a needle",
        "strings -t x app.bin",                "strings -el app.bin",
        "grep -a -C2 needle app.bin",          "grep -abo needle app.bin",
        "rg --text --multiline 'a\\nb' x.bin",
    }) |cmd| {
        errdefer std.debug.print("refused: {s}\n", .{cmd});
        try testing.expect(try check_redirect(arena, cmd, .{}) == null);
    }
    // `-a` is the pattern here, not an option.
    try testing.expectEqual(BinarySearch.no, binary_search(.grep, &.{ "-e", "-a", "x.txt" }));
    try testing.expectEqual(BinarySearch.yes, binary_search(.grep, &.{ "-e", "x", "-a", "f" }));
}

test "shell_redirect: unwrap nested sh -c, bash -lc, and env wrappers" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const segs1 = try unwrap_segments(arena, "bash -c 'cat src/foo.zig | grep bar'");
    try testing.expectEqual(@as(usize, 2), segs1.len);
    try testing.expect(segs1[0].unwrapped);
    try testing.expectEqualStrings("cat", segs1[0].words[0]);
    try testing.expectEqualStrings("src/foo.zig", segs1[0].words[1]);
    try testing.expect(segs1[1].unwrapped);
    try testing.expect(segs1[1].piped_from_prev);
    try testing.expectEqualStrings("grep", segs1[1].words[0]);

    const segs2 = try unwrap_segments(
        arena,
        "env FOO=1 bash -lc \"sh -c 'curl -s https://example.com'\"",
    );
    try testing.expectEqual(@as(usize, 1), segs2.len);
    try testing.expect(segs2[0].unwrapped);
    try testing.expectEqual(@as(u32, 2), segs2[0].depth);
    try testing.expectEqualStrings("curl", segs2[0].words[0]);
}

test "shell_redirect: always-on ~/.ymir/env lock catches top-level, unwrapped, and relative forms" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const hit1 = (try check_ymir_env_lock(
        arena,
        "sh -c 'source ~/.ymir/env && echo $KEY'",
        .{},
    )).?;
    try testing.expectEqual(EnvLockReason.source_ymir_env, hit1.reason);
    try testing.expect(hit1.unwrapped);

    const hit2 = (try check_ymir_env_lock(arena, ". ~/.ymir/env", .{})).?;
    try testing.expectEqual(EnvLockReason.source_ymir_env, hit2.reason);
    try testing.expect(!hit2.unwrapped);

    const hit3 = (try check_ymir_env_lock(
        arena,
        "bash -lc 'cat \"$HOME/.ymir/env.local\"'",
        .{},
    )).?;
    try testing.expectEqual(EnvLockReason.read_ymir_env, hit3.reason);

    const hit4 = (try check_ymir_env_lock(
        arena,
        "cat ../.ymir/env",
        .{ .cwd = "/home/u/repo", .home = "/home/u" },
    )).?;
    try testing.expectEqual(EnvLockReason.read_ymir_env, hit4.reason);

    // Legitimate commands never trip the env lock.
    try testing.expectEqual(
        @as(?EnvLockHit, null),
        try check_ymir_env_lock(arena, "zig build test -Dfilter=env", .{
            .cwd = "/home/u/repo",
            .home = "/home/u",
        }),
    );
}

test "shell_redirect: redirects pure shell-outs and allows legitimate builds/tests/scripts" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const pipe_hit = (try check_redirect(arena, "bash -c 'cat src/foo.zig | grep bar'", .{})).?;
    try testing.expect(pipe_hit.unwrapped);
    try testing.expect(pipe_hit.has_target(.read));
    try testing.expect(pipe_hit.has_target(.grep));
    try testing.expectEqualStrings(
        "Refused pre-run: Use read{}/grep{} instead of run{}.",
        try pipe_hit.format_refusal(arena),
    );

    const curl_hit = (try check_redirect(arena, "sh -c 'curl -s https://example.com'", .{})).?;
    try testing.expectEqual(RedirectTarget.http, curl_hit.first.target());
    try testing.expectEqualStrings(
        "Refused pre-run: Use http{} instead of run{}.",
        try curl_hit.format_refusal(arena),
    );

    const ls_hit = (try check_redirect(arena, "sh -c 'ls -la'", .{})).?;
    try testing.expectEqual(RedirectTarget.files, ls_hit.first.target());
    try testing.expectEqualStrings(
        "Refused pre-run: Use files{} instead of run{}.",
        try ls_hit.format_refusal(arena),
    );

    const count_hit = (try check_redirect(arena, "grep -rc foo src", .{})).?;
    try testing.expectEqualStrings(
        "Refused pre-run: Use grep{pattern=\"re\", path=\"dir\"}:agg(\"path\", {n=\"count\"}) " ++
            "instead of run{}.",
        try count_hit.format_refusal(arena),
    );

    const git_hit = (try check_redirect(arena, "bash -c 'git status'", .{})).?;
    try testing.expectEqual(RedirectTarget.git, git_hit.first.target());

    const py_hit = (try check_redirect(arena, "sh -c 'python3 -c \"print(1)\"'", .{})).?;
    try testing.expectEqual(RedirectTarget.lua_inline, py_hit.first.target());

    // #1008 guardrail: legitimate builds, tests, binaries, scripts, and build-artifact redirects.
    const allowed = [_][]const u8{
        "zig build test",
        "zig build check -Dui=none",
        "bash -c 'zig build check && ./zig-out/bin/ymir-gui --headless --script a.lua'",
        "odin test src/runner",
        "cargo test --lib",
        "npm run build",
        "make -j4",
        "./scripts/bench.sh",
        "zig build test | grep FAIL",
        "zig build test | tail -n 30",
        "cat build/a.txt > build/out.txt",
        "python3 scripts/run_tests.py",
        "python3 -m pytest tests/",
        "node scripts/gen.mjs",
        "echo hi | wc -c",
        "sleep 6; echo long",
        "tail -f app.log",
        "ls -R",
    };
    for (allowed) |cmd| {
        try testing.expectEqual(@as(?RedirectHit, null), try check_redirect(arena, cmd, .{}));
    }
}

test "shell_redirect: a program file of the project runs, whatever system tool it is named as" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "root/out");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/out/rg", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "rg", .data = "" });
    const root = try tmp.dir.realPathFileAlloc(io, "root", arena);
    const ctx: GuardContext = .{ .io = io, .root = root, .cwd = root };
    try testing.expect(try check_redirect(arena, "./out/rg --version", ctx) == null);
    try testing.expect(try check_redirect(arena, "cd out && ./rg x", ctx) == null);
    // The system's tool by name, a file outside the project, and a path with no file.
    for ([_][]const u8{ "rg x", "../rg x", "./gone/rg x", "/usr/bin/grep x a" }) |command| {
        try testing.expect(try check_redirect(arena, command, ctx) != null);
    }
    // A link in the project to a program outside it is that program.
    if (builtin.os.tag == .windows) return;
    try tmp.dir.symLink(io, "../../rg", "root/out/grep", .{});
    try testing.expect(try check_redirect(arena, "./out/grep x", ctx) != null);
}

test "shell_redirect: env lock keeps shell operands and outer flags, follows cd, and reads bodies" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const home_ctx: GuardContext = .{ .cwd = "/home/u/repo", .home = "/home/u" };

    const locked = [_][]const u8{
        // Blocker 1: positional operands and outer shell flags.
        "bash -c 'source \"$1\" && env' _ ~/.ymir/env",
        "sh -c '. \"$1\"' _ ~/.ymir/env",
        "bash --rcfile ~/.ymir/env -ic 'env'",
        "bash --init-file ~/.ymir/env -c true",
        // Blocker 2: quote splitting and escapes are removed before the check.
        "source ~/.y''mir/env",
        "cat ~/.y\"\"mir/env",
        "source ~/.ym\\ir/env",
        // Blocker 3: cd across segments, here-doc bodies, substitutions, `//` and `/./`.
        "cd ~/.ymir && source env",
        "cd ~/.ymir && cat env",
        "cd ~ && cd .ymir; cat ./env.local",
        "cd '/home/u/.ymir' && source env",
        "sh <<'EOF'\nsource ~/.ymir/env\nEOF",
        "bash <<EOF\ncat ~/.y''mir/env\nEOF",
        "echo $(cat ~/.y''mir/env)",
        "echo \"`cat ~/.y''mir/env`\"",
        "cat ~/.ymir//env",
        "cat ~/.ymir/./env",
        "cat $HOME/.ymir//./env.local",
    };
    for (locked) |cmd| {
        if (try check_ymir_env_lock(arena, cmd, home_ctx) == null) {
            std.debug.print("not locked (home ctx): {s}\n", .{cmd});
            return error.TestExpectedLocked;
        }
        // Without a known home or cwd the lock still holds.
        if (try check_ymir_env_lock(arena, cmd, .{}) == null) {
            std.debug.print("not locked (empty ctx): {s}\n", .{cmd});
            return error.TestExpectedLocked;
        }
    }

    const src = (try check_ymir_env_lock(arena, "cd ~/.ymir && source env", .{})).?;
    try testing.expectEqual(EnvLockReason.source_ymir_env, src.reason);
    const nested = (try check_ymir_env_lock(arena, "sh <<'EOF'\nsource ~/.ymir/env\nEOF", .{})).?;
    try testing.expect(nested.unwrapped);

    // A `run{cwd=...}` folder resolves later relative words.
    try testing.expect(try check_ymir_env_lock(arena, "source env", .{
        .cwd = "/home/u/.ymir",
        .home = "/home/u",
    }) != null);

    // #1008: no false positives for builds, worktrees, and harmless bodies or substitutions.
    const allowed = [_][]const u8{
        "cd build && zig build test",
        "cd ~/.ymir/local/worktrees/yw_1 && zig build check -Dui=none",
        "cat > notes.md <<EOF\nhello\nEOF",
        "echo $(git rev-parse HEAD)",
        "env | grep PATH",
        "bash -c 'zig build test' _ src",
        "cat ~/.ymir.bak/environment",
    };
    for (allowed) |cmd| {
        if (try check_ymir_env_lock(arena, cmd, home_ctx)) |hit| {
            std.debug.print("false positive {t}: {s}\n", .{ hit.reason, cmd });
            return error.TestUnexpectedLock;
        }
    }
    try testing.expectEqual(
        @as(?EnvLockHit, null),
        try check_ymir_env_lock(arena, "env | grep PATH", .{ .cwd = "/home/u/.ymir" }),
    );
}

test "shell_redirect: references_ymir_env normalizes repeated slashes and dot parts" {
    try testing.expect(references_ymir_env("~/.ymir//env"));
    try testing.expect(references_ymir_env("~/.ymir/./env"));
    try testing.expect(references_ymir_env("/home/u/.ymir/.//env.local"));
    try testing.expect(references_ymir_env("C:\\Users\\u\\.ymir\\\\env"));
    try testing.expect(!references_ymir_env("~/.ymir/.envrc"));
    try testing.expect(!references_ymir_env("~/.ymir/local/worktrees/x"));
    try testing.expect(!references_ymir_env("foo.ymir/env"));
}

test "shell_redirect: env lock resolves outer args, per-segment nested dir, and key=val" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const home_ctx: GuardContext = .{ .cwd = "/home/u/repo", .home = "/home/u" };
    const ymir_ctx: GuardContext = .{ .cwd = "/home/u/.ymir", .home = "/home/u" };

    // Blocker 1: outer words/redirects resolve against active dir and normalize `..`.
    // Blocker 2: nested scripts (heredoc, $(...), backticks) keep their owning segment's dir.
    // Blocker 3: KEY=VAL, --opt=VAL, and leading env assignments resolve against active dir.
    const locked = [_][]const u8{
        "bash -c 'source \"$1\" && env' _ ~/.ymir/local/../env",
        "bash --rcfile ~/.ymir/local/../env -ic 'env'",
        "cd ~/.ymir && bash -c 'source \"$1\" && env' _ env",
        "cd ~/.ymir && bash --rcfile env -ic 'env'",
        "cd ~/.ymir && bash -c 'cat' < env",
        "cd ~/.ymir && echo $(cat env) && cd /tmp",
        "cd ~/.ymir && sh <<'EOF'\nsource env\nEOF\ncd /tmp",
        "cd ~/.ymir && sh <<'EOF' && cd /tmp\nsource env\nEOF",
        "cd ~/.ymir && bash -c 'source env' && cd /tmp",
        "cd ~/.ymir && dd if=env",
        "cd ~/.ymir && BASH_ENV=env bash -c true",
        "cd ~/.ymir && bash --rcfile=env -ic 'env'",
        "cd ~/.ymir && BASH_ENV=env cat foo",
        "cd ~/.ymir && env BASH_ENV=env bash -c true",
        "cd ~/.ymir && ./env",
        "env -C ~/.ymir bash -c 'source \"$1\"' _ env",
    };
    for (locked) |cmd| {
        if (try check_ymir_env_lock(arena, cmd, home_ctx) == null) {
            std.debug.print("not locked (home ctx): {s}\n", .{cmd});
            return error.TestExpectedLocked;
        }
        if (try check_ymir_env_lock(arena, cmd, .{}) == null) {
            std.debug.print("not locked (empty ctx): {s}\n", .{cmd});
            return error.TestExpectedLocked;
        }
    }

    const cwd_locked = [_][]const u8{
        "bash -c 'source \"$1\" && env' _ env",
        "echo $(cat env); cd /tmp",
        "dd if=env",
        "BASH_ENV=env bash -c true",
        "bash --rcfile=env -ic 'env'",
    };
    for (cwd_locked) |cmd| {
        if (try check_ymir_env_lock(arena, cmd, ymir_ctx) == null) {
            std.debug.print("not locked (ymir cwd): {s}\n", .{cmd});
            return error.TestExpectedLocked;
        }
    }

    // Bare command-head `env` and commands after `cd /tmp` must not false-positive.
    const allowed = [_][]const u8{
        "cd ~/.ymir && env | grep PATH",
        "cd ~/.ymir && env bash -c 'echo hi'",
        "cd ~/.ymir && env -S 'echo hi'",
        "cd ~/.ymir && env FOO=1 cat foo",
        "cd ~/.ymir && bash -c 'env'",
        "cd ~/.ymir && cd /tmp && echo $(cat env)",
        "cd ~/.ymir && env -C /tmp cat env",
    };
    for (allowed) |cmd| {
        if (try check_ymir_env_lock(arena, cmd, home_ctx)) |hit| {
            std.debug.print("false positive {t}: {s}\n", .{ hit.reason, cmd });
            return error.TestUnexpectedLock;
        }
    }
}
test "shell_redirect: which and command -v redirect to which{}" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx: GuardContext = .{};

    const h1 = (try check_redirect(arena, "which zig", ctx)) orelse return error.TestExpectedRedirect;
    try testing.expectEqual(RedirectTarget.which, h1.first.target());
    try testing.expect(std.mem.find(u8, try h1.format_refusal(arena), "which{}") != null);

    const h2 = (try check_redirect(arena, "sh -c 'command -v node'", ctx)) orelse
        return error.TestExpectedRedirect;
    try testing.expectEqual(RedirectTarget.which, h2.first.target());

    // `command` without -v/-V is a shell wrapper, not a probe.
    try testing.expect((try check_redirect(arena, "command zig build", ctx)) == null);
}
