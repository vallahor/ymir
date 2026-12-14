//! The hint lines of a bash call's result: the read or grep call a command that reads or
//! searches code files stands for, and a shell habit the result already covers (a log file read
//! back, a pipe into tail that hides the exit, an echo of the exit). A habit gets its line once
//! per kind per harness. The lines go in the result's `nav`: after a direct call's text, and
//! after a script's output for a nested call.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const line_finder = @import("../scout/line_finder.zig");
const checks_config = @import("../codemode/checks_config.zig");
const bash_known = @import("bash_known.zig");
const prompts = @import("../prompts/hints.zig").shell;

/// The files the last bash calls wrote with >, for a later call that reads one back.
pub const LOGS_MAX: u32 = 8;
/// The longest path kept in LOGS_MAX.
pub const LOG_BYTES_MAX: u32 = 256;
/// The segments, pipeline parts and words of one command the hints look at.
const PARTS_MAX: u32 = 256;

const ShellCommand = enum {
    tail,
    head,
    cat,
    grep,
    less,
    wc,
    sed,
    awk,
    echo,
    git,
    find,
    fd,
    rg,
    jq,
    stat,
    df,
    ls,
    ps,
    pgrep,
    sleep,
    other,
};
const SHELL_COMMANDS = std.StaticStringMap(ShellCommand).initComptime(.{
    .{ "find", .find },
    .{ "fd", .fd },
    .{ "rg", .rg },
    .{ "jq", .jq },
    .{ "stat", .stat },
    .{ "df", .df },
    .{ "ls", .ls },
    .{ "ps", .ps },
    .{ "pgrep", .pgrep },
    .{ "sleep", .sleep },
    .{ "tail", .tail },
    .{ "head", .head },
    .{ "cat", .cat },
    .{ "grep", .grep },
    .{ "less", .less },
    .{ "wc", .wc },
    .{ "sed", .sed },
    .{ "awk", .awk },
    .{ "echo", .echo },
    .{ "git", .git },
});

pub const GitRead = prompts.GitRead;

const GIT_READ_COMMANDS = std.StaticStringMap(GitRead).initComptime(.{
    .{ "status", .status },
    .{ "diff", .diff },
    .{ "log", .log },
    .{ "show", .show },
    .{ "blame", .blame },
});

const GIT_WRITE_COMMANDS = std.StaticStringMap(void).initComptime(.{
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

const GitDiffFlag = enum { staged, end_options };

const GIT_DIFF_FLAGS = std.StaticStringMap(GitDiffFlag).initComptime(.{
    .{ "--cached", .staged },
    .{ "--staged", .staged },
    .{ "--", .end_options },
});

pub const GIT_READ_TEXT = prompts.GIT_READ_TEXT;
pub const GIT_WRITE_HINT = prompts.GIT_WRITE_HINT;
pub const NativeRead = prompts.NativeRead;

pub const NATIVE_READ_TEXT = prompts.NATIVE_READ_TEXT;

pub const Habit = prompts.Habit;

pub const HABIT_TEXT = prompts.HABIT_TEXT;

/// The habit lines a harness showed and the files its bash calls wrote. Shared by the calls of
/// one harness: the mutex keeps it.
pub const Shell = struct {
    mutex: Io.Mutex = .init,
    logs: [LOGS_MAX][LOG_BYTES_MAX]u8 = undefined,
    lens: [LOGS_MAX]u32 = @splat(0),
    next: u32 = 0,
    shown: std.EnumSet(Habit) = .empty,
    /// Read-only git helper hints already shown in this shell.
    git_read_shown: std.EnumSet(GitRead) = .empty,
    /// Mutating git.<verb>{} hint already shown in this shell.
    git_write_shown: bool = false,
    /// Native helper hints already shown in this shell.
    native_read_shown: std.EnumSet(NativeRead) = .empty,
    /// The runner line was shown.
    runner_shown: bool = false,
    /// The hint lines of bash command `command`, "\n"-joined; "" none. A failed call gets only
    /// its habit line. `checks`: the project's runners, read again for the runner line.
    pub fn hint(
        shell: *Shell,
        io: Io,
        arena: Allocator,
        command: []const u8,
        failed: bool,
        checks: checks_config.Config,
    ) Allocator.Error![]const u8 {
        const hab = try shell.habit_check(io, arena, command);
        var line = hab.line;
        if (failed) return line;
        if (line.len == 0) line = try shell.runner_once(io, arena, command, checks);
        var nav = try bash_nav(arena, command);
        if (nav.len == 0) nav = try shell.git_write_once(io, arena, command);
        if (nav.len == 0) nav = try shell.git_read_once(io, arena, command);
        if (nav.len == 0 and hab.habit != .log_file) {
            nav = try shell.native_read_once(io, arena, command);
        }
        if (line.len == 0) return nav;
        if (nav.len == 0) return line;
        return std.mem.concat(arena, u8, &.{ line, "\n", nav });
    }

    const HabitCheck = struct {
        habit: Habit,
        line: []const u8,
    };

    /// The habit kind and once-per-kind line of `command`; keeps the files it writes.
    fn habit_check(
        shell: *Shell,
        io: Io,
        arena: Allocator,
        command: []const u8,
    ) Allocator.Error!HabitCheck {
        shell.mutex.lockUncancelable(io);
        defer shell.mutex.unlock(io);
        var logs: [LOGS_MAX][]const u8 = undefined;
        var count: u32 = 0;
        for (shell.lens, 0..) |len, i| {
            if (len == 0) continue;
            logs[count] = try arena.dupe(u8, shell.logs[i][0..len]);
            count += 1;
        }
        const found = try habit_of(arena, command, logs[0..count]);
        for (found.written) |file| {
            if (file.len > LOG_BYTES_MAX) continue;
            const known = for (logs[0..count]) |log| {
                if (std.mem.eql(u8, log, file)) break true;
            } else false;
            if (known) continue;
            const slot = shell.next % LOGS_MAX;
            @memcpy(shell.logs[slot][0..file.len], file);
            shell.lens[slot] = @intCast(file.len);
            shell.next +%= 1;
        }
        if (found.habit == .none or shell.shown.contains(found.habit)) {
            return .{ .habit = found.habit, .line = "" };
        }
        shell.shown.insert(found.habit);
        return .{ .habit = found.habit, .line = HABIT_TEXT.get(found.habit) };
    }

    /// The runner line of `command`, once per shell.
    fn runner_once(
        shell: *Shell,
        io: Io,
        arena: Allocator,
        command: []const u8,
        checks: checks_config.Config,
    ) Allocator.Error![]const u8 {
        {
            shell.mutex.lockUncancelable(io);
            defer shell.mutex.unlock(io);
            if (shell.runner_shown) return "";
        }
        if (checks.runners.len == 0 and checks.files.len == 0) return "";
        const config = try checks.reread(arena);
        const line = try runner_line(arena, command, config.runners, &checks.languages);
        if (line.len == 0) return "";
        shell.mutex.lockUncancelable(io);
        defer shell.mutex.unlock(io);
        if (shell.runner_shown) return "";
        shell.runner_shown = true;
        return line;
    }

    /// The mutating git.<verb>{} hint for `command`, at most once per shell.
    fn git_write_once(
        shell: *Shell,
        io: Io,
        arena: Allocator,
        command: []const u8,
    ) Allocator.Error![]const u8 {
        if (!try has_git_write(arena, command)) return "";
        shell.mutex.lockUncancelable(io);
        defer shell.mutex.unlock(io);
        if (shell.git_write_shown) return "";
        shell.git_write_shown = true;
        return GIT_WRITE_HINT;
    }

    /// The read-only git helper hint for `command`, at most once per subcommand per shell.
    fn git_read_once(
        shell: *Shell,
        io: Io,
        arena: Allocator,
        command: []const u8,
    ) Allocator.Error![]const u8 {
        const kind = try git_read_of(arena, command) orelse return "";
        shell.mutex.lockUncancelable(io);
        defer shell.mutex.unlock(io);
        if (shell.git_read_shown.contains(kind)) return "";
        shell.git_read_shown.insert(kind);
        return GIT_READ_TEXT.get(kind);
    }
    /// The native helper hint for `command`, at most once per kind per shell.
    fn native_read_once(
        shell: *Shell,
        io: Io,
        arena: Allocator,
        command: []const u8,
    ) Allocator.Error![]const u8 {
        const kind = try native_read_of(arena, command) orelse return "";
        shell.mutex.lockUncancelable(io);
        defer shell.mutex.unlock(io);
        if (shell.native_read_shown.contains(kind)) return "";
        shell.native_read_shown.insert(kind);
        return NATIVE_READ_TEXT.get(kind);
    }
};

/// The line for a bash run of the project's tests or headless runner (checks.json): the helper
/// that runs it and returns the failures as data, with the command's arguments that are not
/// flags as its packages or scripts (bash_known.known_command). "" none.
pub fn runner_line(
    arena: Allocator,
    command: []const u8,
    runners: []const checks_config.Runner,
    table: *const @import("../settings/languages.zig").Table,
) Allocator.Error![]const u8 {
    const known = try bash_known.known_command(arena, command, table, .{ .runners = runners });
    if (known.kind != .tests) return "";
    const headless = if (known.format) |format| format == .headless else false;
    if (!known.runner and !headless) return "";
    return runner_text(arena, if (headless) .headless else .tests, known.items);
}

/// Where a command segment ends: `end`, `width` bytes long; width 0: the segment ends with the
/// command.
const SegmentEnd = struct { end: usize, width: usize };

/// Where a bash_nav segment ends: at the first `&&`, `||`, `;`, `|` or newline from `start`,
/// quotes or not, as the reference split does (nav_hint.odin:72); width 0: the command ends.
fn split_end(command: []const u8, start: usize) SegmentEnd {
    assert(start <= command.len);
    var i = start;
    while (i < command.len) : (i += 1) {
        const next_same = i + 1 < command.len and command[i + 1] == command[i];
        switch (command[i]) {
            ';', '\n' => return .{ .end = i, .width = 1 },
            '&' => if (next_same) return .{ .end = i, .width = 2 },
            '|' => return .{ .end = i, .width = if (next_same) 2 else 1 },
            else => {},
        }
    }
    return .{ .end = command.len, .width = 0 };
}

fn runner_text(
    arena: Allocator,
    kind: checks_config.Kind,
    items: []const []const u8,
) Allocator.Error![]const u8 {
    const runner_kind: prompts.RunnerKind = switch (kind) {
        .tests => .tests,
        .headless => .headless,
    };
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, prompts.RUNNER_HEAD.get(runner_kind));
    if (items.len > 0) {
        try out.appendSlice(arena, prompts.RUNNER_ITEMS_FIELD.get(runner_kind));
        for (items, 0..) |item, index| {
            if (index > 0) try out.append(arena, ',');
            try out.print(arena, "{f}", .{std.json.fmt(item, .{})});
        }
        try out.append(arena, '}');
    }
    try out.appendSlice(arena, prompts.RUNNER_TAIL);
    return out.items;
}

/// A file the hints name a call for: a language whose definitions the read and grep tools know.
fn code_file(path: []const u8) bool {
    const syntax = line_finder.syntax_of(path) orelse return false;
    return syntax != .markdown;
}

/// The read or grep call a bash command that reads or searches code files stands for: one hint
/// line; "" none.
pub fn bash_nav(arena: Allocator, command: []const u8) Allocator.Error![]const u8 {
    var start: usize = 0;
    var segments: u32 = 0;
    while (segments < PARTS_MAX) : (segments += 1) {
        const segment = split_end(command, start);
        const line = try segment_nav(arena, command[start..segment.end]);
        if (line.len > 0) return line;
        if (segment.width == 0) break;
        start = segment.end + segment.width;
    }
    return "";
}

fn segment_nav(arena: Allocator, segment: []const u8) Allocator.Error![]const u8 {
    const w = try nav_words(arena, segment);
    if (w.len < 2) return "";
    const name = SHELL_COMMANDS.get(w[0]) orelse .other;
    switch (name) {
        .sed => {
            // sed -n A,Bp FILE
            if (w.len != 4 or !std.mem.eql(u8, w[1], "-n") or !std.mem.endsWith(u8, w[2], "p") or
                !code_file(w[3])) return "";
            const range = w[2][0 .. w[2].len - 1];
            const comma = std.mem.findScalar(u8, range, ',');
            const a = std.fmt.parseInt(i64, range[0 .. comma orelse range.len], 10) catch return "";
            const b = if (comma) |at|
                std.fmt.parseInt(i64, range[at + 1 ..], 10) catch return ""
            else
                a;
            if (b < a) return "";
            return arena.print(
                prompts.NAV_SED_FMT,
                .{ std.json.fmt(w[3], .{}), a, b },
            );
        },
        .cat => {
            if (w.len != 2 or !code_file(w[1])) return "";
            return arena.print(prompts.NAV_CAT_FMT, .{std.json.fmt(w[1], .{})});
        },
        .head, .tail => {
            var file: []const u8 = "";
            var n: i64 = 10;
            var k: usize = 1;
            while (k < w.len) : (k += 1) {
                const x = w[k];
                if (std.mem.eql(u8, x, "-n") and k + 1 < w.len) {
                    n = std.fmt.parseInt(i64, std.mem.trimStart(u8, w[k + 1], "+"), 10) catch 0;
                    k += 1;
                } else if (std.mem.startsWith(u8, x, "-n")) {
                    n = std.fmt.parseInt(i64, x[2..], 10) catch 0;
                } else if (std.mem.startsWith(u8, x, "-")) {
                    n = std.fmt.parseInt(i64, x[1..], 10) catch n;
                } else file = x;
            }
            if (file.len == 0 or !code_file(file)) return "";
            if (name == .head) return arena.print(
                prompts.NAV_HEAD_FMT,
                .{ std.json.fmt(file, .{}), @max(n, 1) },
            );
            return arena.print(
                prompts.NAV_TAIL_FMT,
                .{ std.json.fmt(file, .{}), @max(n, 1) },
            );
        },
        .grep => {
            var recursive = false;
            var pattern: []const u8 = "";
            var dir: []const u8 = "";
            var extension: []const u8 = "";
            for (w[1..]) |x| {
                if (std.mem.startsWith(u8, x, "--include=")) {
                    extension = x["--include=".len..];
                } else if (std.mem.startsWith(
                    u8,
                    x,
                    "--",
                )) {} else if (std.mem.startsWith(u8, x, "-")) {
                    if (std.mem.findAny(u8, x, "rR") != null) recursive = true;
                } else if (pattern.len == 0) {
                    pattern = x;
                } else if (dir.len == 0) {
                    dir = x;
                }
            }
            if (!recursive or extension.len == 0 or !code_file(extension)) return "";
            if (dir.len == 0) dir = ".";
            return arena.print(
                prompts.NAV_GREP_FMT,
                .{ std.json.fmt(dir, .{}), std.json.fmt(extension, .{}) },
            );
        },
        .less,
        .wc,
        .awk,
        .echo,
        .git,
        .find,
        .fd,
        .rg,
        .jq,
        .stat,
        .df,
        .ls,
        .ps,
        .pgrep,
        .sleep,
        .other,
        => return "",
    }
}

/// Copy-paste Lua equivalent for a blocked inline Python, jq, sed, or awk command.
/// Returns "" when the command does not match one of those inline wrappers.
pub fn inline_lua_snippet(arena: Allocator, command: []const u8) Allocator.Error![]const u8 {
    var start: usize = 0;
    var segments: u32 = 0;
    while (segments < PARTS_MAX) : (segments += 1) {
        const segment = split_end(command, start);
        const seg = command[start..segment.end];
        const snippet = try segment_inline_lua(arena, seg);
        if (snippet.len > 0) return snippet;
        if (segment.width == 0) break;
        start = segment.end + segment.width;
    }
    return "";
}

const PythonBin = enum { python, python3 };
const PYTHON_BINS = std.StaticStringMap(PythonBin).initComptime(.{
    .{ "python", .python },
    .{ "python3", .python3 },
});

const InlinePyFlag = enum { code, stdin };
const INLINE_PY_FLAGS = std.StaticStringMap(InlinePyFlag).initComptime(.{
    .{ "-c", .code },
    .{ "-", .stdin },
});

const ValueFlag = enum { e, f, big_f, arg };
const VALUE_FLAGS = std.StaticStringMap(ValueFlag).initComptime(.{
    .{ "-e", .e },
    .{ "-f", .f },
    .{ "-F", .big_f },
    .{ "--arg", .arg },
});

const SedFlag = enum { quiet };
const SED_FLAGS = std.StaticStringMap(SedFlag).initComptime(.{
    .{ "-n", .quiet },
});

fn is_python_bin(word: []const u8) bool {
    const base = std.fs.path.basename(word);
    if (PYTHON_BINS.get(base) != null) return true;
    if (!std.mem.startsWith(u8, base, "python3.")) return false;
    const rest = base["python3.".len..];
    if (rest.len == 0) return false;
    for (rest) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

fn is_inline_python_words(w: []const []const u8, seg: []const u8) bool {
    if (w.len == 0 or !is_python_bin(w[0])) return false;
    if (std.mem.find(u8, seg, "<<") != null) return true;
    for (w[1..]) |arg| {
        if (INLINE_PY_FLAGS.get(arg) != null or std.mem.startsWith(u8, arg, "-c")) return true;
    }
    return false;
}

fn first_file_arg(w: []const []const u8, skip_expr: bool) []const u8 {
    var skipped = !skip_expr;
    var i: usize = 1;
    while (i < w.len) : (i += 1) {
        const arg = w[i];
        if (VALUE_FLAGS.get(arg) != null) {
            i += 1;
            continue;
        }
        if (std.mem.startsWith(u8, arg, "-")) continue;
        if (!skipped) {
            skipped = true;
            continue;
        }
        return arg;
    }
    return "";
}

fn segment_inline_lua(arena: Allocator, segment: []const u8) Allocator.Error![]const u8 {
    const w = try nav_words(arena, segment);
    if (w.len == 0) return "";
    if (is_inline_python_words(w, segment)) {
        if (std.mem.find(u8, segment, "json") != null) {
            return prompts.INLINE_PYTHON_TEXT.get(.json);
        }
        if (std.mem.find(u8, segment, "import re") != null or
            std.mem.find(u8, segment, "re.") != null or
            std.mem.find(u8, segment, ".replace(") != null or
            std.mem.find(u8, segment, "re.sub") != null)
        {
            return prompts.INLINE_PYTHON_TEXT.get(.regex);
        }
        if (std.mem.find(u8, segment, "readlines") != null or
            std.mem.find(u8, segment, "splitlines") != null or
            std.mem.find(u8, segment, "open(") != null)
        {
            return prompts.INLINE_PYTHON_TEXT.get(.lines);
        }
        return prompts.INLINE_PYTHON_TEXT.get(.generic);
    }
    const cmd = SHELL_COMMANDS.get(w[0]) orelse .other;
    switch (cmd) {
        .jq => {
            const path = first_file_arg(w, true);
            const target = if (path.len > 0) path else "file.json";
            return arena.print(prompts.INLINE_JQ_FMT, .{std.json.fmt(target, .{})});
        },
        .sed => {
            if (w.len >= 4 and SED_FLAGS.get(w[1]) == .quiet and std.mem.endsWith(u8, w[2], "p")) {
                const range = w[2][0 .. w[2].len - 1];
                const comma = std.mem.findScalar(u8, range, ',');
                const a = std.fmt.parseInt(i64, range[0 .. comma orelse range.len], 10) catch 0;
                const b = if (comma) |at|
                    std.fmt.parseInt(i64, range[at + 1 ..], 10) catch 0
                else
                    a;
                if (a >= 1 and b >= a) {
                    return arena.print(
                        prompts.INLINE_SED_RANGE_FMT,
                        .{ std.json.fmt(w[3], .{}), a, b },
                    );
                }
            }
            const path = first_file_arg(w, true);
            const target = if (path.len > 0) path else "file";
            if (std.mem.find(u8, segment, "s/") != null) {
                return arena.print(prompts.INLINE_SED_SUB_FMT, .{std.json.fmt(target, .{})});
            }
            return arena.print(prompts.INLINE_SED_DEFAULT_FMT, .{std.json.fmt(target, .{})});
        },
        .awk => {
            const path = first_file_arg(w, true);
            const target = if (path.len > 0) path else "file";
            return arena.print(prompts.INLINE_AWK_FMT, .{std.json.fmt(target, .{})});
        },
        else => return "",
    }
}

const HEAD_TAIL_VALUE_FLAGS = std.StaticStringMap(void).initComptime(.{
    .{ "-n", {} },
    .{ "-c", {} },
});

fn has_read_file_arg(cmd: ShellCommand, w: []const []const u8, seg: []const u8) bool {
    if (std.mem.find(u8, seg, "<<") != null) return false;
    switch (cmd) {
        .cat => {
            for (w[1..]) |arg| {
                if (arg.len > 0 and !std.mem.startsWith(u8, arg, "-")) return true;
            }
            return false;
        },
        .head, .tail => {
            var i: usize = 1;
            while (i < w.len) : (i += 1) {
                const arg = w[i];
                if (HEAD_TAIL_VALUE_FLAGS.has(arg) and i + 1 < w.len) {
                    i += 1;
                    continue;
                }
                if (arg.len > 0 and !std.mem.startsWith(u8, arg, "-")) return true;
            }
            return false;
        },
        .sed => {
            return w.len >= 4 and SED_FLAGS.get(w[1]) == .quiet and
                std.mem.endsWith(u8, w[2], "p") and !std.mem.startsWith(u8, w[3], "-");
        },
        else => return false,
    }
}

/// The first shell wrapper in `command` that a native call or helper covers; null: none.
pub fn native_read_of(arena: Allocator, command: []const u8) Allocator.Error!?NativeRead {
    var start: usize = 0;
    var segments: u32 = 0;
    var from_pipe = false;
    while (segments < PARTS_MAX) : (segments += 1) {
        const segment = split_end(command, start);
        const seg = command[start..segment.end];
        const w = try nav_words(arena, seg);
        if (w.len > 0) switch (SHELL_COMMANDS.get(w[0]) orelse .other) {
            .find, .fd => return .find,
            .ls => return .ls,
            .rg => return .grep,
            .grep => if (!from_pipe) return .grep,
            .jq => return .json,
            .stat => return .stat,
            .df => return .disk,
            .ps, .pgrep => return .procs,
            .sleep => return .sleep,
            .cat, .head, .tail, .sed => |c| if (!from_pipe and has_read_file_arg(c, w, seg)) {
                return .read;
            },
            .less, .wc, .awk, .echo, .git, .other => {},
        };
        if (segment.width == 0) break;
        from_pipe = segment.width == 1 and command[segment.end] == '|';
        start = segment.end + segment.width;
    }
    return null;
}

/// True if `command` contains a mutating git subcommand covered by `git.<verb>{}`.
pub fn has_git_write(arena: Allocator, command: []const u8) Allocator.Error!bool {
    var start: usize = 0;
    var segments: u32 = 0;
    while (segments < PARTS_MAX) : (segments += 1) {
        const segment = split_end(command, start);
        if (try git_subcommand_of(arena, command[start..segment.end])) |sub| {
            if (GIT_WRITE_COMMANDS.has(sub.name)) return true;
        }
        if (segment.width == 0) break;
        start = segment.end + segment.width;
    }
    return false;
}

/// The first read-only git subcommand in `command` that codemode's `git{}` helper
/// covers; null for mutating/plumbing git commands and `git diff --cached` / `--staged`.
pub fn git_read_of(arena: Allocator, command: []const u8) Allocator.Error!?GitRead {
    var start: usize = 0;
    var segments: u32 = 0;
    while (segments < PARTS_MAX) : (segments += 1) {
        const segment = split_end(command, start);
        if (try segment_git_read(arena, command[start..segment.end])) |kind| return kind;
        if (segment.width == 0) break;
        start = segment.end + segment.width;
    }
    return null;
}

const GitSubcommand = struct {
    name: []const u8,
    rest: []const []const u8,
};

fn git_subcommand_of(arena: Allocator, segment: []const u8) Allocator.Error!?GitSubcommand {
    const w = try nav_words(arena, segment);
    assert(w.len <= PARTS_MAX);
    if (w.len < 2) return null;
    if ((SHELL_COMMANDS.get(w[0]) orelse .other) != .git) return null;
    var index: usize = 1;
    while (index < w.len and index < PARTS_MAX) : (index += 1) {
        const word = w[index];
        if (GIT_GLOBAL_FLAGS.get(word)) |flag| {
            if (flag == .takes_value) index += 1;
            continue;
        }
        if (std.mem.startsWith(u8, word, "--") and std.mem.findScalar(u8, word, '=') != null) {
            continue;
        }
        if ((std.mem.startsWith(u8, word, "-C") or std.mem.startsWith(u8, word, "-c")) and
            word.len > 2)
        {
            continue;
        }
        if (std.mem.startsWith(u8, word, "-")) return null;
        break;
    }
    if (index >= w.len) return null;
    return .{ .name = w[index], .rest = w[index + 1 ..] };
}

fn segment_git_read(arena: Allocator, segment: []const u8) Allocator.Error!?GitRead {
    const sub = try git_subcommand_of(arena, segment) orelse return null;
    const kind = GIT_READ_COMMANDS.get(sub.name) orelse return null;
    if (kind == .diff) {
        for (sub.rest) |arg| {
            const flag = GIT_DIFF_FLAGS.get(arg) orelse continue;
            switch (flag) {
                .staged => return null,
                .end_options => break,
            }
        }
    }
    return kind;
}

/// A command segment's shell words, quotes removed; redirections and a leading assignment
/// left out. Blanks inside quotes stay in the word. '...' keeps its bytes; "..." keeps them but
/// for a backslash before " \ $ or `, which keeps the next byte; outside quotes a backslash keeps
/// the next byte. A quote that is not closed runs to the segment's end. An empty word is left out.
fn nav_words(arena: Allocator, segment: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    var skip_redir_target = false;
    while (i < segment.len and out.items.len < PARTS_MAX) {
        if (std.mem.findScalar(u8, " \t\r\n", segment[i]) != null) {
            i += 1;
            continue;
        }
        var word: std.ArrayList(u8) = .empty;
        var quote: u8 = 0;
        // An unquoted < or >: a redirection. An unquoted =: an assignment when first.
        var redirect = false;
        var assign = false;
        while (i < segment.len) : (i += 1) {
            const c = segment[i];
            if (quote == '\'') {
                if (c == '\'') quote = 0 else try word.append(arena, c);
                continue;
            }
            if (quote == '"') {
                if (c == '"') {
                    quote = 0;
                } else if (c == '\\' and i + 1 < segment.len and
                    std.mem.findScalar(u8, "\"\\$`", segment[i + 1]) != null)
                {
                    i += 1;
                    try word.append(arena, segment[i]);
                } else {
                    try word.append(arena, c);
                }
                continue;
            }
            switch (c) {
                ' ', '\t', '\r', '\n' => break,
                '\'', '"' => quote = c,
                '\\' => if (i + 1 < segment.len) {
                    i += 1;
                    try word.append(arena, segment[i]);
                },
                else => {
                    if (c == '<' or c == '>') redirect = true;
                    if (c == '=') assign = true;
                    try word.append(arena, c);
                },
            }
        }
        if (redirect) {
            if (word.items.len > 0) {
                const last = word.items[word.items.len - 1];
                if (last == '>' or last == '<') skip_redir_target = true;
            }
            continue;
        }
        if (skip_redir_target) {
            skip_redir_target = false;
            continue;
        }
        if (out.items.len == 0 and assign) continue;
        if (word.items.len > 0) try out.append(arena, word.items);
    }
    return out.items;
}

pub const Found = struct { habit: Habit, written: []const []const u8 };

/// The first '>' of `word` outside quotes. `quote` is the open quote at the word's start (0:
/// none) and at its end after the call: a quoted text can span words.
fn unquoted_gt(word: []const u8, quote: *u8) ?usize {
    var found: ?usize = null;
    for (word, 0..) |c, index| {
        if (quote.* != 0) {
            if (c == quote.*) quote.* = 0;
        } else if (c == '"' or c == '\'') {
            quote.* = c;
        } else if (c == '>' and found == null) {
            found = index;
        }
    }
    return found;
}

/// The habit `command` shows and the files it writes with >. `logs`: files earlier calls wrote,
/// so a read of one in a later call is a log file too. A > to /dev/null or to a stream is no log.
pub fn habit_of(
    arena: Allocator,
    command: []const u8,
    logs: []const []const u8,
) Allocator.Error!Found {
    var written: std.ArrayList([]const u8) = .empty;
    var habit: Habit = .none;
    const flat = try std.mem.replaceOwned(
        u8,
        arena,
        try std.mem.replaceOwned(u8, arena, command, "||", ";"),
        "&&",
        ";",
    );
    var pipelines = std.mem.tokenizeAny(u8, flat, ";\n");
    var pipeline_count: u32 = 0;
    while (pipelines.next()) |pipeline| : (pipeline_count += 1) {
        if (pipeline_count >= PARTS_MAX) break;
        var parts: std.ArrayList([]const u8) = .empty;
        var split = std.mem.splitScalar(u8, pipeline, '|');
        while (split.next()) |part| {
            if (parts.items.len >= PARTS_MAX) break;
            try parts.append(arena, part);
        }
        for (parts.items, 0..) |part, part_index| {
            var words: std.ArrayList([]const u8) = .empty;
            var tokens = std.mem.tokenizeAny(u8, part, " \t\r\n");
            while (tokens.next()) |token| {
                if (words.items.len >= PARTS_MAX) break;
                try words.append(arena, token);
            }
            const w = words.items;
            if (w.len == 0) continue;
            const name = SHELL_COMMANDS.get(std.mem.trim(u8, w[0], "'\"(")) orelse .other;
            const pipe_reader = switch (name) {
                .tail, .head => true,
                else => false,
            };
            // The files read: a read command's arguments that are not flags; grep, sed and awk
            // take the pattern first.
            if (part_index == 0 or !pipe_reader) {
                switch (name) {
                    .tail, .head, .cat, .grep, .less, .wc, .sed, .awk => {
                        var skip: u32 = switch (name) {
                            .grep, .sed, .awk => 1,
                            else => 0,
                        };
                        for (w[1..]) |x| {
                            if (std.mem.startsWith(u8, x, "-")) continue;
                            if (std.mem.findAny(u8, x, "<>") != null) continue;
                            if (skip > 0) {
                                skip -= 1;
                                continue;
                            }
                            const file = std.mem.trim(u8, x, "'\"");
                            for (written.items) |log| {
                                if (std.mem.eql(u8, log, file)) habit = .log_file;
                            }
                            for (logs) |log| {
                                if (std.mem.eql(u8, log, file)) habit = .log_file;
                            }
                        }
                    },
                    .echo,
                    .git,
                    .find,
                    .fd,
                    .rg,
                    .jq,
                    .stat,
                    .df,
                    .ls,
                    .ps,
                    .pgrep,
                    .sleep,
                    .other,
                    => {},
                }
            }
            if (habit == .log_file) continue;
            // cmd 2>&1 | tail -N: the exit is tail's.
            if (part_index > 0 and pipe_reader and std.mem.find(
                u8,
                parts.items[part_index - 1],
                "2>&1",
            ) != null and habit == .none) habit = .pipe_tail;
            if (name == .echo and std.mem.findAny(u8, part, "<>") == null and habit == .none) {
                if (std.mem.find(u8, part, "$?") != null or
                    std.mem.find(u8, part, "PIPESTATUS") != null)
                {
                    habit = .echo_exit;
                }
            }
            // The files written: > F, >> F, &> F, >F, 1>F; not 2>&1, >&2 or /dev/null, and not
            // a '>' in quoted text (echo "a>b").
            var quote: u8 = 0;
            for (w, 0..) |x, i| {
                const gt = unquoted_gt(x, &quote) orelse continue;
                var target = std.mem.trimStart(u8, x[gt..], ">");
                if (std.mem.startsWith(u8, target, "&")) continue;
                if (target.len == 0 and i + 1 < w.len) target = w[i + 1];
                target = std.mem.trim(u8, target, "'\"");
                if (target.len == 0 or std.mem.eql(u8, target, "/dev/null") or
                    std.mem.startsWith(u8, target, "&")) continue;
                try written.append(arena, target);
            }
        }
    }
    return .{ .habit = habit, .written = written.items };
}

const testing = std.testing;

// reference: src/agent_core/shell_hint_test.odin:11
test "codemode reference: shell hints" {
    const io = testing.io;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var fixture = testing.tmpDir(.{});
    defer fixture.cleanup();
    try fixture.dir.createDir(io, ".ymir", .default_dir);
    const path = ".ymir/checks.json";
    try fixture.dir.writeFile(io, .{ .sub_path = path, .data =
        \\{"runners":[{"id":"tests","run":["./t.sh","{items}"],"dirs":["src"]}]}
    });
    const checks: checks_config.Config = .{
        .io = io,
        .files = &.{try fixture.dir.realPathFileAlloc(io, path, arena)},
    };
    var shell: Shell = .{};
    const log = "hint: no log file needed: local r=run({cmd=...},{structured=true}) " ++
        "gives r.exit, r.tail and r.spill (the whole output when cut: for l in " ++
        "lines(r.spill) do ... end); a chain that stops at the first failure: " ++
        "steps{{name, command}, ...}";
    const pipe = "hint: | tail hides the exit (the pipe gives tail's) and drops what is above " ++
        "it: run({cmd=...},{structured=true}) gives r.exit, r.tail (the last " ++
        "30 lines) and r.spill (the whole output when cut)";
    const echo = "hint: echo $? is not needed: the result has the exit ([exit N]; r.exit with " ++
        "run(args,{structured=true})), and steps{{name, command}, ...} " ++
        "names the step that failed";
    const runner_hint = "hint: this is the project's tests runner: tests{packages={\"pk\"}} " ++
        "runs it and returns the failures as data (name, path, line, message) with its exit";
    const cases = [_]struct { command: []const u8, failed: bool = false, want: []const u8 }{
        .{ .command = "make > /tmp/b.log 2>&1", .want = "" },
        .{ .command = "tail -20 /tmp/b.log", .want = log },
        .{ .command = "cmd > x.txt; cat x.txt", .want = "" },
        .{ .command = "make 2>&1 | tail -5", .failed = true, .want = pipe },
        .{ .command = "make; echo $?", .want = echo },
        .{ .command = "./t.sh pk", .failed = true, .want = "" },
        .{ .command = "./t.sh pk", .want = runner_hint },
        .{ .command = "./t.sh pk", .want = "" },
        .{ .command = "git status", .want = GIT_READ_TEXT.get(.status) },
        .{ .command = "git status", .want = "" },
        .{ .command = "git rev-parse HEAD", .want = "" },
    };
    for (cases) |case| {
        const got = try shell.hint(io, arena, case.command, case.failed, checks);
        try testing.expectEqualStrings(case.want, got);
    }
}

// reference: src/harness/nav_hint_test.odin:115
test "reference read and explore: shell navigation hints" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const cases = [_]struct { command: []const u8, want: []const u8 }{
        .{
            .command = "sed -n 3,8p src/a.odin",
            .want = "hint: read{path=\"src/a.odin\", lines={3, 8}}",
        },
        .{
            .command = "sed -n '3,8p' py/b.py 2>/dev/null",
            .want = "read{path=\"py/b.py\", lines={3, 8}}",
        },
        .{ .command = "cat py/b.py", .want = "hint: read{path=\"py/b.py\"}" },
        .{
            .command = "ls src; head -20 src/a.odin",
            .want = "hint: read{path=\"src/a.odin\", lines={1, 20}}",
        },
        .{
            .command = "tail -n 5 py/b.py",
            .want = "hint: read{path=\"py/b.py\", tail=5}",
        },
        .{
            .command = "grep -rn 'foo' src --include=*.odin | head",
            .want = "hint: query{from=\"refs\", path=\"src\", glob=\"*.odin\"",
        },
        .{ .command = "cat notes.txt", .want = "" },
        .{ .command = "head -5 README", .want = "" },
        .{ .command = "grep -rn foo src --include=*.txt", .want = "" },
        .{ .command = "grep -n foo src/a.odin", .want = "" },
        .{ .command = "ls src", .want = "" },
        .{ .command = "cat a.odin b.odin", .want = "" },
    };
    for (cases) |case| {
        const got = try bash_nav(arena, case.command);
        errdefer std.debug.print("{s}: wanted {q}, got {q}\n", .{ case.command, case.want, got });
        if (case.want.len == 0) {
            try testing.expectEqualStrings("", got);
        } else {
            try testing.expect(std.mem.find(u8, got, case.want) != null);
            try testing.expect(std.mem.findScalar(u8, got, '\n') == null);
            try testing.expect(got.len <= 160);
        }
    }
}

test "shell hints: a bash read or search of code files names its read or grep call" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings(
        "hint: read{path=\"src/a.zig\", lines={10, 20}}",
        try bash_nav(arena, "sed -n 10,20p src/a.zig"),
    );
    try testing.expectEqualStrings(
        "hint: read{path=\"src/a.zig\"}",
        try bash_nav(arena, "cd x && cat src/a.zig"),
    );
    try testing.expectEqualStrings(
        "hint: read{path=\"a.go\", lines={1, 40}}",
        try bash_nav(arena, "head -n 40 a.go"),
    );
    try testing.expectEqualStrings(
        "hint: read{path=\"a.go\", tail=10}",
        try bash_nav(arena, "tail a.go"),
    );
    try testing.expectEqualStrings(
        "hint: query{from=\"refs\", path=\"src\", glob=\"*.zig\", where={text={contains=...}}} " ++
            "finds the same without run{}",
        try bash_nav(arena, "grep -rn --include=*.zig foo src"),
    );
    // A grep without -r searches no tree; a file with no definitions gets none.
    try testing.expectEqualStrings("", try bash_nav(arena, "grep -n --include=*.zig foo src"));
    try testing.expectEqualStrings("", try bash_nav(arena, "cat README.md"));
    try testing.expectEqualStrings("", try bash_nav(arena, "cat notes.txt"));
    // A redirection word is no file to read.
    try testing.expectEqualStrings("", try bash_nav(arena, "cat >a.zig"));
}

test "shell hints: a bash command's words keep quoted blanks; a quoted separator splits" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const grep_hint = "hint: query{{from=\"refs\", path=\"{s}\", glob=\"{s}\", " ++
        "where={{text={{contains=...}}}}}} finds the same without run{{}}";
    // A quoted pattern with a blank is one word: the folder after it is the path.
    try testing.expectEqualStrings(
        try arena.print(grep_hint, .{ ".", "*.odin" }),
        try bash_nav(arena, "grep -rn --include=*.odin -l 'ymir status\\]' ."),
    );
    try testing.expectEqualStrings(
        try arena.print(grep_hint, .{ "src", "*.zig" }),
        try bash_nav(arena, "grep -rn \"a b\" src --include=\"*.zig\""),
    );
    // A separator ends the segment also inside quotes, as the reference split does
    // (nav_hint.odin:72): no segment is a whole recursive grep, so no hint.
    try testing.expectEqualStrings(
        "",
        try bash_nav(arena, "grep -rn 'a|b; c && d' --include=*.zig src"),
    );
    // A leading assignment is left out.
    try testing.expectEqualStrings(
        try arena.print(grep_hint, .{ "src", "*.zig" }),
        try bash_nav(arena, "LC_ALL=\"C x\" grep -rn x --include=*.zig src"),
    );
    // A quoted or escaped blank stays in a file name.
    try testing.expectEqualStrings(
        "hint: read{path=\"my file.zig\"}",
        try bash_nav(arena, "cat 'my file.zig'"),
    );
    try testing.expectEqualStrings(
        "hint: read{path=\"a b.zig\"}",
        try bash_nav(arena, "cat a\\ b.zig"),
    );
    // In double quotes a backslash keeps " and \; in single quotes it is a byte; a quoted >
    // is no redirection; a quote that is not closed runs to the end.
    const words = try nav_words(arena, "grep -e \"x \\\"y\\\" \\n\" 'a>b\\' 2>&1 \"open end");
    const expected = [_][]const u8{ "grep", "-e", "x \"y\" \\n", "a>b\\", "open end" };
    try testing.expectEqual(expected.len, words.len);
    for (expected, words) |want, got| try testing.expectEqualStrings(want, got);
}

test "shell hints: the habits a result covers" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A log file written and read back in one command, or in a later one.
    const same = try habit_of(arena, "make > build.log 2>&1; tail -20 build.log", &.{});
    try testing.expectEqual(Habit.log_file, same.habit);
    try testing.expectEqualStrings("build.log", same.written[0]);
    try testing.expectEqual(
        Habit.log_file,
        (try habit_of(arena, "grep error build.log", &.{"build.log"})).habit,
    );
    try testing.expectEqual(
        Habit.pipe_tail,
        (try habit_of(arena, "make 2>&1 | tail -5", &.{})).habit,
    );
    try testing.expectEqual(Habit.echo_exit, (try habit_of(arena, "make; echo $?", &.{})).habit);
    // /dev/null and a stream are no logs.
    const quiet = try habit_of(arena, "make >/dev/null 2>&1 >&2", &.{});
    try testing.expectEqual(Habit.none, quiet.habit);
    try testing.expectEqual(@as(usize, 0), quiet.written.len);
}

test "shell hints: the reference's habit cases and the files a command writes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { command: []const u8, logs: []const []const u8, want: Habit };
    const b_log: []const []const u8 = &.{"/tmp/b.log"};
    const cases = [_]Case{
        .{
            .command = "./build.sh > /tmp/b.log 2>&1; tail -30 /tmp/b.log",
            .logs = &.{},
            .want = .log_file,
        },
        .{
            .command = "make >/tmp/m.txt 2>&1 && grep -n error /tmp/m.txt",
            .logs = &.{},
            .want = .log_file,
        },
        .{ .command = "tail -50 /tmp/b.log", .logs = b_log, .want = .log_file },
        .{ .command = "cat \"/tmp/b.log\" | head", .logs = b_log, .want = .log_file },
        .{ .command = "make test 2>&1 | tail -20", .logs = &.{}, .want = .pipe_tail },
        .{ .command = "go test ./... ; echo \"exit=$?\"", .logs = &.{}, .want = .echo_exit },
        .{ .command = "cmd; echo ${PIPESTATUS[0]}", .logs = &.{}, .want = .echo_exit },
        .{ .command = "tail -50 /tmp/other.log", .logs = b_log, .want = .none },
        .{ .command = "make > /dev/null 2>&1; echo done", .logs = &.{}, .want = .none },
        .{ .command = "echo hi >&2", .logs = &.{}, .want = .none },
        .{ .command = "git log | head -5", .logs = &.{}, .want = .none },
        .{ .command = "echo $? > /tmp/rc", .logs = &.{}, .want = .none },
        .{ .command = "grep -rn foo src | tail -3", .logs = &.{}, .want = .none },
    };
    for (cases) |case| {
        const found = try habit_of(arena, case.command, case.logs);
        testing.expectEqual(case.want, found.habit) catch |err| {
            std.debug.print("command: {s}\n", .{case.command});
            return err;
        };
    }
    const mixed_command = "a > /tmp/x.log; b >> out.txt 2>&1; c &>both; d 2>/dev/null";
    const mixed = try habit_of(arena, mixed_command, &.{});
    try testing.expectEqual(3, mixed.written.len);
    try testing.expectEqualStrings("/tmp/x.log", mixed.written[0]);
    try testing.expectEqualStrings("out.txt", mixed.written[1]);
    try testing.expectEqualStrings("both", mixed.written[2]);
}

test "shell hints: a '>' in quoted text writes no file, also when the quote spans words" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "echo \"a>b\"", "echo 'a > b'", "grep \"x >\" a.zig" }) |command| {
        try testing.expectEqual(@as(usize, 0), (try habit_of(arena, command, &.{})).written.len);
    }
    const after_quote = try habit_of(arena, "echo \"a>b\" > out.txt", &.{});
    try testing.expectEqual(@as(usize, 1), after_quote.written.len);
    try testing.expectEqualStrings("out.txt", after_quote.written[0]);
}

test "shell hints: each habit line once per shell; a failed call gets no navigation line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var shell: Shell = .{};
    try testing.expectEqualStrings(
        "",
        try shell.hint(testing.io, arena, "make > out.log", false, .{}),
    );
    // The file the earlier call wrote, read back.
    try testing.expectEqualStrings(
        HABIT_TEXT.get(.log_file),
        try shell.hint(testing.io, arena, "cat out.log", false, .{}),
    );
    try testing.expectEqualStrings(
        "",
        try shell.hint(testing.io, arena, "cat out.log", false, .{}),
    );
    try testing.expectEqualStrings(
        comptime HABIT_TEXT.get(.pipe_tail) ++ "\nhint: read{path=\"a.zig\"}",
        try shell.hint(testing.io, arena, "make 2>&1 | tail; cat a.zig", false, .{}),
    );
    try testing.expectEqualStrings("", try shell.hint(testing.io, arena, "cat a.zig", true, .{}));
}

// no reference test: git grep -n "project's tests runner\|project's headless runner"
// a0301b53d -- 'src/*_test.odin' gives only shell_hint_test.odin:38 (one package).
// expected from: the reference function src/harness/bash_known.odin:102-131, not its binary.
test "shell hints: a run of the project's tests runner names tests{} with its packages; a headless runner names headless{}" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const runners = [_]checks_config.Runner{
        .{ .id = "tests", .run = &.{ "go", "test", "{args}" } },
        .{ .id = "headless", .run = &.{ "./headless.sh", "{args}" } },
        .{ .id = "lint", .run = &.{"golint"} },
    };
    const table: @import("../settings/languages.zig").Table = .{};
    try testing.expectEqualStrings(
        "hint: this is the project's tests runner: tests{packages={\"./a\",\"./b\",\"TestX\"}} " ++
            "runs it " ++
            "and returns the failures as data (name, path, line, message) with its exit",
        try runner_line(arena, "cd x && go test ./a ./b -run TestX", &runners, &table),
    );
    try testing.expectEqualStrings(
        "hint: this is the project's tests runner: tests{} runs it and returns the failures as " ++
            "data (name, path, line, message) with its exit",
        try runner_line(arena, "GOFLAGS=-v go test", &runners, &table),
    );
    try testing.expectEqualStrings(
        "hint: this is the project's headless runner: headless{scripts={\"smoke\"}} runs it and " ++
            "returns the failures as data (name, path, line, message) with its exit",
        try runner_line(arena, "./headless.sh smoke", &runners, &table),
    );
    // Another command, another runner id, a runner without a fixed word: none.
    try testing.expectEqualStrings("", try runner_line(arena, "go build ./...", &runners, &table));
    try testing.expectEqualStrings("", try runner_line(arena, "golint", &runners, &table));
    try testing.expectEqualStrings(
        "",
        try runner_line(arena, "anything", &.{.{ .id = "tests", .run = &.{"{args}"} }}, &table),
    );
}

// reference: src/agent_core/shell_hint_test.odin:12
test "shell hints: the habit lines once per kind; the runner line names the packages, once" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".ymir");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".ymir/checks.json",
        .data = "{\"runners\":[{\"id\":\"tests\",\"run\":[\"./t.sh\",\"{items}\"]," ++
            "\"dirs\":[\"src\"]}]}",
    });
    const file = try tmp.dir.realPathFileAlloc(io, ".ymir/checks.json", arena);
    var checks = (try checks_config.load(arena, io, &.{file})).config;
    checks.io = io;
    checks.files = &.{file};
    var shell: Shell = .{};
    try testing.expectEqualStrings(
        "",
        try shell.hint(io, arena, "make > /tmp/b.log 2>&1", false, checks),
    );
    const log = try shell.hint(io, arena, "tail -20 /tmp/b.log", false, checks);
    try testing.expect(std.mem.startsWith(u8, log, "hint: no log file needed"));
    try testing.expect(std.mem.find(u8, log, "structured=true") != null);
    // once per kind
    try testing.expectEqualStrings(
        "",
        try shell.hint(io, arena, "cmd > x.txt; cat x.txt", false, checks),
    );
    // a failed call still gets it
    const pipe = try shell.hint(io, arena, "make 2>&1 | tail -5", true, checks);
    try testing.expect(std.mem.startsWith(u8, pipe, "hint: | tail hides the exit"));
    try testing.expect(std.mem.startsWith(
        u8,
        try shell.hint(io, arena, "make; echo $?", false, checks),
        "hint: echo $? is not needed",
    ));
    // a failed run gets the known block instead
    try testing.expectEqualStrings("", try shell.hint(io, arena, "./t.sh pk", true, checks));
    const run = try shell.hint(io, arena, "./t.sh pk", false, checks);
    try testing.expect(std.mem.startsWith(
        u8,
        run,
        "hint: this is the project's tests runner: tests{packages={\"pk\"}} runs it",
    ));
    try testing.expectEqualStrings("", try shell.hint(io, arena, "./t.sh pk", false, checks));
    try testing.expectEqualStrings(
        GIT_READ_TEXT.get(.status),
        try shell.hint(io, arena, "git status", false, checks),
    );
    try testing.expectEqualStrings("", try shell.hint(io, arena, "git status", false, checks));
    try testing.expectEqualStrings(
        "",
        try shell.hint(io, arena, "git rev-parse HEAD", false, checks),
    );
}

// no reference test: git grep -n "project's tests runner\|project's headless runner"
// a0301b53d -- 'src/*_test.odin' gives only shell_hint_test.odin:38 (one package).
// expected from: the reference function src/harness/bash_known.odin:102-131, not its binary.
test "shell hints: the runner line comes once per shell, for a call that worked and has no habit line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const checks: checks_config.Config = .{
        .runners = &.{.{ .id = "tests", .run = &.{ "zig", "build", "test" } }},
    };
    var shell: Shell = .{};
    try testing.expectEqualStrings(
        "",
        try shell.hint(testing.io, arena, "zig build test", true, checks),
    );
    try testing.expectEqualStrings(
        comptime HABIT_TEXT.get(.pipe_tail),
        try shell.hint(testing.io, arena, "zig build test 2>&1 | tail", false, checks),
    );
    try testing.expectEqualStrings(
        "hint: this is the project's tests runner: tests{} runs it and " ++
            "returns the failures as data (name, path, line, message) with its exit",
        try shell.hint(testing.io, arena, "zig build test", false, checks),
    );
    try testing.expectEqualStrings(
        "",
        try shell.hint(testing.io, arena, "zig build test", false, checks),
    );
}

test "shell hints: find, fd, rg, jq, stat and df name their native call once per kind" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var shell: Shell = .{};
    const cases = [_]struct { command: []const u8, want: []const u8 }{
        .{ .command = "find . -name '*.txt'", .want = NATIVE_READ_TEXT.get(.find) },
        .{ .command = "fd -e txt", .want = "" },
        .{ .command = "rg -n foo docs", .want = NATIVE_READ_TEXT.get(.grep) },
        .{ .command = "rg bar", .want = "" },
        .{ .command = "cd x && jq .name package.json", .want = NATIVE_READ_TEXT.get(.json) },
        .{ .command = "jq -r .a b.json", .want = "" },
        .{ .command = "stat -f %z a.txt", .want = NATIVE_READ_TEXT.get(.stat) },
        .{ .command = "stat a.txt", .want = "" },
        .{ .command = "df -h .", .want = NATIVE_READ_TEXT.get(.disk) },
        .{ .command = "df -k", .want = "" },
        .{ .command = "ls -la src", .want = NATIVE_READ_TEXT.get(.ls) },
        .{ .command = "ls .", .want = "" },
        .{ .command = "ps aux | grep zig", .want = NATIVE_READ_TEXT.get(.procs) },
        .{ .command = "pgrep ymir-server", .want = "" },
        .{ .command = "sleep 5", .want = NATIVE_READ_TEXT.get(.sleep) },
        .{ .command = "sleep 1", .want = "" },
        .{ .command = "cat notes.txt", .want = NATIVE_READ_TEXT.get(.read) },
        .{ .command = "head -n 20 README.md", .want = "" },
        .{ .command = "make build", .want = "" },
    };
    for (cases) |case| {
        const got = try shell.hint(io, arena, case.command, false, .{});
        errdefer std.debug.print("{s}: wanted {q}, got {q}\n", .{ case.command, case.want, got });
        try testing.expectEqualStrings(case.want, got);
    }
    // fd shares the find kind: a fresh shell shows it once for fd.
    var fresh: Shell = .{};
    try testing.expectEqualStrings("", try fresh.hint(io, arena, "fd -e txt", true, .{}));
    try testing.expectEqualStrings(
        NATIVE_READ_TEXT.get(.find),
        try fresh.hint(io, arena, "fd -e txt", false, .{}),
    );
    try testing.expectEqualStrings("", try fresh.hint(io, arena, "find src", false, .{}));
    // Non-piped grep shares the grep kind once per shell; piped stdin grep does not fire.
    var grep_shell: Shell = .{};
    try testing.expectEqualStrings(
        NATIVE_READ_TEXT.get(.grep),
        try grep_shell.hint(io, arena, "grep -rn foo src", false, .{}),
    );
    try testing.expectEqualStrings(
        "",
        try grep_shell.hint(io, arena, "rg foo src", false, .{}),
    );
    try testing.expectEqual(@as(?NativeRead, null), try native_read_of(arena, "make | grep error"));
    try testing.expectEqual(@as(?NativeRead, null), try native_read_of(arena, "make | tail -20"));
    try testing.expectEqual(@as(?NativeRead, null), try native_read_of(arena, "cat > notes.txt"));
    try testing.expectEqual(
        @as(?NativeRead, null),
        try native_read_of(arena, "sed -i 's/a/b/' notes.txt"),
    );
    try testing.expectEqual(
        @as(?NativeRead, .read),
        try native_read_of(arena, "sed -n 1,20p run.sh"),
    );
    try testing.expectEqual(
        @as(?NativeRead, .read),
        try native_read_of(arena, "tail -n 10 app.log"),
    );
    try testing.expectEqual(@as(?NativeRead, .procs), try native_read_of(arena, "pgrep ymir"));
    // A word after the command is no command.
    try testing.expectEqual(
        @as(?NativeRead, null),
        try native_read_of(arena, "echo find rg ls ps sleep"),
    );
}

test "shell hints: read-only git commands suggest query{} helpers once per subcommand" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const status_hint = "hint: query{from=\"status\"} gives repo status without run{}";
    const diff_hint =
        "hint: query{from=\"diff\", base=\"HEAD\"} (or from=\"hunks\") gives diffs without run{}";
    const log_hint = "hint: query{from=\"commits\", limit=20} gives commit history without run{}";
    const show_hint = "hint: query{from=\"commits\", rev=...} or " ++
        "git{show=\"REV:PATH\"} reads commits without run{}";
    const blame_hint =
        "hint: query{from=\"blame\", path=...} gives blame with enclosing symbols without run{}";

    const positives = [_]struct { command: []const u8, want: []const u8 }{
        .{ .command = "git status", .want = status_hint },
        .{ .command = "git status --short", .want = status_hint },
        .{ .command = "git -C repo diff main..HEAD", .want = diff_hint },
        .{ .command = "git --no-pager log -n 10 --oneline", .want = log_hint },
        .{ .command = "git show abc123", .want = show_hint },
        .{ .command = "git blame src/a.zig", .want = blame_hint },
        .{ .command = "git -c color.ui=false --git-dir=/tmp/g status", .want = status_hint },
        .{ .command = "git --git-dir /tmp/g --work-tree /tmp/w status", .want = status_hint },
        .{ .command = "git --work-tree=/tmp/w diff HEAD~1", .want = diff_hint },
        .{ .command = "git log | head -5", .want = log_hint },
    };
    for (positives) |case| {
        var shell: Shell = .{};
        try testing.expectEqualStrings(
            case.want,
            try shell.hint(io, arena, case.command, false, .{}),
        );
    }

    // Mutating git commands covered by git.<verb>{} emit GIT_WRITE_HINT once per shell.
    const write_positives = [_][]const u8{
        "git add -A && git commit -m \"x\"",
        "cd repo && git add a.lua && git commit -q -m \"x\" && git push -q",
        "git mv a b",
        "git cherry-pick abc",
        "git branch -d foo",
        "git switch -c feat",
        "git merge main",
        "git rebase main",
        "git rm a.zig",
        "git fetch origin",
        "git pull",
        "git push origin main",
        "git reset --hard HEAD",
        "git stash",
        "git tag v1",
        "git restore a.zig",
    };
    for (write_positives) |command| {
        var write_shell: Shell = .{};
        try testing.expectEqualStrings(
            GIT_WRITE_HINT,
            try write_shell.hint(io, arena, command, false, .{}),
        );
        // Shown at most once per shell.
        try testing.expectEqualStrings("", try write_shell.hint(io, arena, command, false, .{}));
    }
    // Chained write + read git gets GIT_WRITE_HINT first, then the read hint on repeat.
    {
        var chain_shell: Shell = .{};
        const chained = "cd repo && git add a.lua && git commit -m \"x\" && git push; git log -3";
        try testing.expectEqualStrings(
            GIT_WRITE_HINT,
            try chain_shell.hint(io, arena, chained, false, .{}),
        );
        try testing.expectEqualStrings(
            log_hint,
            try chain_shell.hint(io, arena, chained, false, .{}),
        );
        try testing.expectEqualStrings("", try chain_shell.hint(io, arena, chained, false, .{}));
    }
    const negatives = [_][]const u8{
        "git diff --cached",
        "git diff --staged",
        "git -C repo diff --stat --cached",
        "git worktree remove foo",
        "git rev-parse HEAD",
        "git checkout main",
        "git init",
        "git clone https://example.com/r.git",
        "git merge-base HEAD main",
        "git -C",
        "git",
    };
    var neg_shell: Shell = .{};
    for (negatives) |command| {
        try testing.expectEqualStrings("", try neg_shell.hint(io, arena, command, false, .{}));
    }

    // Failed calls get no git read hint and do not consume the once-per-subcommand slot.
    var shell: Shell = .{};
    try testing.expectEqualStrings("", try shell.hint(io, arena, "git status", true, .{}));
    try testing.expectEqualStrings(
        status_hint,
        try shell.hint(io, arena, "git status", false, .{}),
    );
    try testing.expectEqualStrings(
        "",
        try shell.hint(io, arena, "git status --short", false, .{}),
    );
    // Excluded diff flags do not consume the diff slot; a plain diff fires once.
    try testing.expectEqualStrings("", try shell.hint(io, arena, "git diff --cached", false, .{}));
    try testing.expectEqualStrings("", try shell.hint(io, arena, "git diff --staged", false, .{}));
    try testing.expectEqualStrings(
        diff_hint,
        try shell.hint(io, arena, "git -C repo diff main..HEAD", false, .{}),
    );
    try testing.expectEqualStrings("", try shell.hint(io, arena, "git diff", false, .{}));
    // Other read-only subcommands still fire once each in the same session.
    try testing.expectEqualStrings(log_hint, try shell.hint(io, arena, "git log -n 5", false, .{}));
    try testing.expectEqualStrings("", try shell.hint(io, arena, "git log", false, .{}));
    try testing.expectEqualStrings(
        show_hint,
        try shell.hint(io, arena, "git show HEAD", false, .{}),
    );
    try testing.expectEqualStrings("", try shell.hint(io, arena, "git show abc", false, .{}));
    try testing.expectEqualStrings(
        blame_hint,
        try shell.hint(io, arena, "git blame src/a.zig", false, .{}),
    );
    try testing.expectEqualStrings(
        "",
        try shell.hint(io, arena, "git blame src/b.zig", false, .{}),
    );
}

test "shell hints: inline_lua_snippet gives Lua equivalents for python, jq, sed, awk" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const py_json = try inline_lua_snippet(
        arena,
        "python3 -c 'import json; print(json.load(open(\"a.json\")))'",
    );
    try testing.expect(std.mem.find(u8, py_json, "read{path=\"file.json\", json=true}.data") != null);

    const py_re = try inline_lua_snippet(
        arena,
        "python3 -c 'import re; print(re.sub(\"a\",\"b\",s))'",
    );
    try testing.expect(std.mem.find(u8, py_re, "re.gsub(") != null);

    const py_lines = try inline_lua_snippet(
        arena,
        "python3 - <<EOF\nfor l in open('f').readlines(): pass\nEOF",
    );
    try testing.expect(std.mem.find(u8, py_lines, "string.lines(read{path=\"file\", whole=true}") != null);

    const jq_s = try inline_lua_snippet(arena, "jq -r '.name' package.json");
    try testing.expect(
        std.mem.find(u8, jq_s, "query{from=\"json\", path=\"package.json\"}") != null,
    );

    const sed_r = try inline_lua_snippet(arena, "sed -n '10,20p' src/main.zig");
    try testing.expect(
        std.mem.find(u8, sed_r, "read{path=\"src/main.zig\", lines={10, 20}}") != null,
    );
    const sed_s = try inline_lua_snippet(arena, "sed 's/foo/bar/g' src/a.zig");
    try testing.expect(std.mem.find(u8, sed_s, "re.gsub(s,") != null);

    const awk_s = try inline_lua_snippet(arena, "awk '{print $1}' data.txt");
    try testing.expect(
        std.mem.find(u8, awk_s, "string.lines(read{path=\"data.txt\", whole=true}.content)") !=
            null,
    );

    // Non-inline commands produce no inline snippet.
    try testing.expectEqualStrings("", try inline_lua_snippet(arena, "python3 scripts/check.py"));
    try testing.expectEqualStrings("", try inline_lua_snippet(arena, "zig build test"));
}
