//! The lines after a bash command's output: the facts of its run as the model reads them (the
//! exit, the time, how ymir stopped it, the folder it ended in). They stay whole when the output
//! is cut, so the model reads the facts even from a long output.

const std = @import("std");
const assert = std.debug.assert;
const bash_known = @import("bash_known.zig");

/// The exit a stopped command shows: its process group ends by SIGKILL at the latest, so the
/// line reads that end (128 + 9) whichever signal came first in the grace time.
pub const EXIT_KILLED: i64 = 128 + 9;
/// The exit of a command whose code is not known: its shell ended before it gave one.
pub const EXIT_UNKNOWN: i64 = -1;
/// The shell's exit for a command it did not find.
const EXIT_NOT_FOUND: i64 = 127;
/// The limit of a command with no timeout given when promotion is off.
pub const TIMEOUT_S_DEFAULT: u32 = 120;
/// The foreground slice before a command with no timeout promotes to a background job.
pub const PROMOTE_S_DEFAULT: u32 = 45;
/// Past the sleeps of a command with no timeout (`plain_sleeps`): room for what else it runs.
pub const SLEEP_ROOM_S: f64 = 60;
/// The most changed files the `[changed: ...]` line names.
const CHANGED_SHOWN_MAX: usize = 30;
/// A script's call: the lines and bytes of the output's tail in its details.
pub const TAIL_LINES: u32 = 30;
pub const TAIL_BYTES: u32 = 2048;

/// How ymir ended the command before its own end.
pub const Stop = enum { none, timeout, cancel };

/// An exit 1 that is an answer, not a failure: a search with no match, files that differ, a test
/// that is false.
pub const Benign = enum {
    none,
    no_match,
    files_differ,
    false_test,

    fn text(benign: Benign) []const u8 {
        return switch (benign) {
            .none => unreachable,
            .no_match => "no match",
            .files_differ => "the files differ",
            .false_test => "false",
        };
    }
};

/// The shell that ran the command ended in the middle of it, not by a stop of ymir.
pub const ShellEnd = union(enum) {
    none,
    signal: u32,
    /// An end the process layer cannot name (a crash code, a lost process).
    unknown,
};

pub const Facts = struct {
    code: i64,
    ms: u64,
    stop: Stop = .none,
    /// For `stop == .timeout`: the limit in seconds, as the call gave it or the default.
    limit_s: f64 = 0,
    shell_end: ShellEnd = .none,
    /// The folder it ended in as the line shows it; null: none to show.
    ended_in: ?[]const u8 = null,
    /// stdout and stderr are both empty.
    no_output: bool = false,
    benign: Benign = .none,
    /// No timeout was given: `limit_s` is the default.
    default_limit: bool = false,
    /// What ran, as the call gave it.
    command: []const u8 = "",
    /// The command's stderr, for the hint of a codemode call run as a shell command.
    stderr: []const u8 = "",
    /// The files the command changed (`ChangedFiles.since`), sorted.
    files: []const []const u8 = &.{},
    /// The block of a known test or check command (`bash_known.known_block`); "" none.
    known: []const u8 = "",
    /// The error locations of a failed command's whole output (`bash_known.error_lines`).
    errors: []const bash_known.ErrLine = &.{},
    /// A timeout: the stuck process's stack, read before the kill ("" = none or no tool).
    stack: []const u8 = "",

    /// The call failed: an exit that is not 0 and not benign, a stop of ymir or a shell that
    /// ended.
    pub fn failed(facts: Facts) bool {
        if (facts.stop != .none) return true;
        if (facts.shell_end != .none) return true;
        return facts.code != 0 and facts.benign == .none;
    }
};

const SPACE = " \t\r\n\x0b\x0c";

/// Exit 1 that is an answer, not a failure: the last pipeline of the command ends with
/// grep or rg (no match) or diff or cmp (the files differ), and stderr is empty. A script's call
/// (`script`) counts test and `[` (false) too, and its stderr may hold text when the last
/// pipeline is the whole command: grep, diff, cmp and test give 2 for an error, not 1. With an
/// `&&` before it, stderr must be empty: an earlier command that failed with 1 says why there.
/// pipefail, `set -e`, a `||` fallback, a background `&` or a `;;` keep the failure.
pub fn exit1_benign(
    command: []const u8,
    code: i64,
    stop: Stop,
    stderr: []const u8,
    script: bool,
) Benign {
    if (code != 1 or stop != .none) return .none;
    const quiet = std.mem.trim(u8, stderr, SPACE).len == 0;
    if (!quiet and !script) return .none;
    const cmd = std.mem.trimEnd(u8, std.mem.trim(u8, command, SPACE), "; \t\n");
    if (std.mem.find(u8, cmd, "pipefail") != null) return .none;
    if (std.mem.find(u8, cmd, "set -e") != null) return .none;
    // The last pipeline: after the last `;` or line end, quotes respected (a regex "a|b" is
    // not a pipe).
    var last: usize = 0;
    var quote: u8 = 0;
    var list = false;
    var i: usize = 0;
    while (i < cmd.len) : (i += 1) {
        const c = cmd[i];
        const next: u8 = if (i + 1 < cmd.len) cmd[i + 1] else 0;
        if (quote != 0) {
            if (c == '\\' and quote == '"') {
                i += 1;
            } else if (c == quote) {
                quote = 0;
            }
        } else if (c == '\\') {
            i += 1;
        } else if (c == '\'' or c == '"') {
            quote = c;
        } else if (c == '|' and next == '|') {
            list = true; // a fallback decides the exit
            i += 1;
        } else if (c == '&' and next == '&') {
            // A condition: an earlier command may have given the 1.
            if (!script or !quiet) list = true;
            last = i + 2;
            i += 1;
        } else if (c == '&') {
            // A background job; `2>&1` and `&>` are redirects.
            if (i == 0) return .none;
            const prev = cmd[i - 1];
            if (prev != '>' and prev != '<' and next != '>') return .none;
        } else if (c == ';' or c == '\n') {
            if (next == ';') return .none; // `;;` of a case
            last = i + 1;
            list = false;
        } else if (c == '|') {
            last = i + 1;
        }
    }
    if (list) return .none;
    var words = std.mem.tokenizeAny(u8, cmd[@min(last, cmd.len)..], SPACE);
    // VAR=x grep, command grep.
    const word = while (words.next()) |word| {
        const assignment = std.mem.findScalar(u8, word, '=') != null and word[0] != '-';
        if (!assignment and !std.mem.eql(u8, word, "command")) break word;
    } else return .none;
    if (std.mem.eql(u8, word, "!")) return .none;
    var name = word[if (std.mem.findScalarLast(u8, word, '/')) |at| at + 1 else 0..];
    if (std.mem.eql(u8, name, "git")) {
        const sub = words.next() orelse return .none;
        if (!std.mem.eql(u8, sub, "grep")) return .none;
        name = "grep";
    }
    const Program = enum { grep, egrep, fgrep, rg, ag, diff, cmp, @"test", @"[", @"[[" };
    const program = std.meta.stringToEnum(Program, name) orelse return .none;
    return switch (program) {
        .grep, .egrep, .fgrep, .rg, .ag => .no_match,
        .diff, .cmp => .files_differ,
        .@"test", .@"[", .@"[[" => if (script) .false_test else .none,
    };
}

/// The trailer: `(no output)` for a silent command, then the facts line.
pub fn write_trailer(writer: *std.Io.Writer, facts: Facts) std.Io.Writer.Error!void {
    if (facts.stop == .timeout) assert(facts.limit_s > 0);
    if (facts.benign != .none) assert(facts.code == 1);
    if (facts.no_output) try writer.writeAll("(no output)\n");
    if (facts.benign != .none) try writer.print("(exit 1: {s})\n", .{facts.benign.text()});
    try writer.print("[exit {d} · ", .{facts.code});
    try write_time(writer, facts.ms);
    switch (facts.stop) {
        .timeout => try writer.print(" · timed out after {d} s", .{facts.limit_s}),
        .cancel => try writer.writeAll(" · cancelled"),
        .none => switch (facts.shell_end) {
            .none => {},
            .signal => |signal| try writer.print(
                " · the shell ended (signal {d}), not a cancel",
                .{signal},
            ),
            .unknown => try writer.writeAll(" · the shell ended (?), not a cancel"),
        },
    }
    if (facts.ended_in) |dir| try writer.print(" · ended in {s}", .{dir});
    try writer.writeAll("]\n");
    // A Lua call (`read{path=x}`) run as a shell command: a `{...}` word bash cannot find.
    if (facts.code == EXIT_NOT_FOUND and std.mem.find(u8, facts.stderr, "{") != null and
        std.mem.find(u8, facts.stderr, "}: command not found") != null)
    {
        try writer.writeAll(
            "hint: NAME{...} is Lua: run it with the codemode tool, not bash.\n",
        );
    }
    if (facts.files.len > 0) {
        try writer.writeAll("[changed: ");
        for (facts.files[0..@min(facts.files.len, CHANGED_SHOWN_MAX)], 0..) |path, index| {
            if (index > 0) try writer.writeAll(", ");
            try writer.writeAll(path);
        }
        try writer.writeAll("]\n");
    }
    try bash_known.write_errors(writer, facts.known, facts.errors);
    if (facts.stop == .timeout) {
        if (facts.default_limit) {
            try writer.print("hint: no timeout was given, so the default of {d} s applied; " ++
                "rerun with timeout=N (seconds) for a longer command, or with " ++
                "background=true to get a job id at once and read its state later with " ++
                "job=ID.\n", .{facts.limit_s});
        } else if (waits(facts.command)) {
            try writer.writeAll("hint: a command that waits (a sleep, a poll loop): rerun it " ++
                "with background=true to get a job id at once, do other work, and read its " ++
                "state and output later with job=ID.\n");
        }
    }
    // Last: tests{} takes it from "stack of " on.
    try writer.writeAll(facts.stack);
}

/// A command that sleeps or polls: its timeout is the wait, not a stuck process.
fn waits(command: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, command, SPACE);
    while (words.next()) |word| {
        const Word = enum { sleep, wait, until, @"while" };
        if (std.meta.stringToEnum(Word, word) != null) return true;
    }
    return false;
}

/// The file that the grep of a wait loop reads.
pub const WaitPath = union(enum) {
    /// A word in single quotes with a `$`: the shell keeps the name of the variable as text.
    unexpanded: []const u8,
    /// A plain absolute path that no other word of the command names.
    literal: []const u8,
    /// A plain relative path whose name no other word of the command has.
    relative: Relative,

    pub const Relative = struct {
        /// The folder that a `cd DIR &&` at the start of the command enters, as its text gives
        /// it; "": the command stays in its working folder.
        folder: []const u8,
        /// The path as the grep has it: it starts at `folder`.
        path: []const u8,
    };
};

pub const WAIT_UNEXPANDED = "Error: this wait loop greps '{s}': single quotes keep {s} as " ++
    "text, so no such file exists and the loop cannot end. No command ran.\nNext step: put " ++
    "the path in double quotes, or wait_for{{path=\"<the file>\", match=\"<text>\", seconds=N}}.";
pub const WAIT_MISSING = "Error: this wait loop greps {s}, which does not exist, and no other " ++
    "word of the command names it: the loop cannot end. No command ran.\nNext step: " ++
    "grep{{path=\"<its folder>\"}} lists the files there. When a job makes the file later, " ++
    "wait_for{{path=\"{s}\", match=\"<text>\", seconds=N}} waits with a limit.";

/// The words of a shell command with their quotes; a run of `;`, `|` or `&` is a word.
const ShellWords = struct {
    text: []const u8,
    at: usize = 0,

    fn operator(byte: u8) bool {
        return byte == ';' or byte == '|' or byte == '&';
    }

    fn space(byte: u8) bool {
        return std.mem.findScalar(u8, SPACE, byte) != null;
    }

    /// The next word; null at the end of the text. Each call moves `at` forward: the loops
    /// end at the length of the command.
    fn next(words: *ShellWords) ?[]const u8 {
        const text = words.text;
        while (words.at < text.len and space(text[words.at])) words.at += 1;
        if (words.at == text.len) return null;
        const start = words.at;
        if (operator(text[start])) {
            while (words.at < text.len and operator(text[words.at])) words.at += 1;
            return text[start..words.at];
        }
        var quote: u8 = 0;
        while (words.at < text.len) : (words.at += 1) {
            const byte = text[words.at];
            if (quote != 0) {
                if (byte == quote) quote = 0;
                if (byte == '\\' and quote == '"') words.at += 1;
                continue;
            }
            switch (byte) {
                '\'', '"' => quote = byte,
                '\\' => words.at += 1,
                // `2>&1` is one word.
                '&' => if (text[words.at - 1] != '>') break,
                else => if (operator(byte) or space(byte)) break,
            }
        }
        words.at = @min(words.at, text.len);
        return text[start..words.at];
    }
};

/// The file that the test of a wait loop reads (`until grep TEXT FILE; do sleep N; done`,
/// `while ! grep ...`), when the loop can end only with that file. Null: the command is no such
/// loop, or its text does not give the file or the folder that a relative path starts at.
pub fn wait_path(command: []const u8) ?WaitPath {
    if (plain_sleeps(command) > 0) return null;
    var sleeps = false;
    var all: ShellWords = .{ .text = command };
    while (all.next()) |word| sleeps = sleeps or std.mem.eql(u8, word, "sleep");
    if (!sleeps) return null;
    var words: ShellWords = .{ .text = command };
    while (words.next()) |word| {
        const Loop = enum { until, @"while" };
        const loop = std.meta.stringToEnum(Loop, word) orelse continue;
        var head = words.next() orelse return null;
        switch (loop) {
            .until => {},
            // `while grep` ends when the file is missing: only `while ! grep` waits for it.
            .@"while" => {
                if (!std.mem.eql(u8, head, "!")) continue;
                head = words.next() orelse return null;
            },
        }
        const Grep = enum { grep, egrep, fgrep };
        if (std.meta.stringToEnum(Grep, head) == null) continue;
        return grep_file(command, &words);
    }
    return null;
}

/// A word of a command without its quotes, when the shell takes its text as it is. Null: a
/// variable, a pattern or a quote inside, where the shell makes the text.
fn plain_word(word: []const u8) ?[]const u8 {
    const quoted = word.len >= 2 and (word[0] == '\'' or word[0] == '"') and
        word[word.len - 1] == word[0];
    const inner = if (quoted) word[1 .. word.len - 1] else word;
    if (std.mem.findAny(u8, inner, "'\"$`*?[]{}~\\()!") != null) return null;
    if (!quoted and std.mem.findAny(u8, inner, SPACE) != null) return null;
    return inner;
}

/// The folder in which the words of a command run.
const Start = union(enum) {
    /// No word changes the folder: the working folder of the command.
    base,
    /// The command starts with `cd DIR &&`, and no other word changes the folder.
    folder: []const u8,
    /// A word changes the folder at a place, or to a folder, that the text does not give.
    unknown,
};

fn start_folder(command: []const u8) Start {
    const Move = enum { cd, pushd, popd };
    var words: ShellWords = .{ .text = command };
    var start: Start = .base;
    var first = true;
    while (words.next()) |word| {
        // `(cd DIR; ...)` changes the folder too.
        const name = std.mem.trimStart(u8, word, "({");
        const move = std.meta.stringToEnum(Move, name) orelse {
            first = false;
            continue;
        };
        if (!first or move != .cd or name.len != word.len) return .unknown;
        first = false;
        const folder = plain_word(words.next() orelse return .unknown) orelse return .unknown;
        if (folder.len == 0 or folder[0] == '-' or ShellWords.operator(folder[0])) return .unknown;
        const then = words.next() orelse return .unknown;
        if (!std.mem.eql(u8, then, "&&")) return .unknown;
        start = .{ .folder = folder };
    }
    return start;
}

/// The one file of a grep command whose words follow in `words`.
fn grep_file(command: []const u8, words: *ShellWords) ?WaitPath {
    var pattern_given = false;
    // The next word is the value of an option or the target of a redirect.
    var value_next = false;
    var options = true;
    var file: ?[]const u8 = null;
    while (words.next()) |word| {
        const End = enum { do, done, then };
        if (ShellWords.operator(word[0]) or std.meta.stringToEnum(End, word) != null) break;
        if (value_next) {
            value_next = false;
            continue;
        }
        if (std.mem.findAny(u8, word, "<>") != null and word[0] != '\'' and word[0] != '"') {
            const last = word[word.len - 1];
            value_next = last == '<' or last == '>';
            continue;
        }
        if (options and word.len > 1 and word[0] == '-') {
            if (std.mem.eql(u8, word, "--")) {
                options = false;
                continue;
            }
            // A long option may take the next word: the words after it are not known.
            if (word[1] == '-') return null;
            const flags = word[1..];
            if (std.mem.findAny(u8, flags, "ef") != null) pattern_given = true;
            value_next = std.mem.findScalar(u8, "efmABCdD", flags[flags.len - 1]) != null;
            continue;
        }
        if (!pattern_given) {
            pattern_given = true;
            continue;
        }
        // With two files the loop can end by the other one.
        if (file != null) return null;
        file = word;
    }
    const word = file orelse return null;
    const quoted = word.len >= 2 and (word[0] == '\'' or word[0] == '"') and
        word[word.len - 1] == word[0];
    const inner = if (quoted) word[1 .. word.len - 1] else word;
    if (quoted and word[0] == '\'' and std.mem.findScalar(u8, inner, '\'') == null and
        std.mem.findScalar(u8, inner, '$') != null) return .{ .unexpanded = inner };
    // A variable, a pattern or a quote inside: the shell makes the path, the text does not.
    const path = plain_word(word) orelse return null;
    if (std.fs.path.isAbsolutePosix(path)) {
        // Another word names the file: the command may make it.
        if (std.mem.count(u8, command, path) != 1) return null;
        return .{ .literal = path };
    }
    // A relative path has more than one spelling: another word with the name of the file may
    // make it.
    const name = std.fs.path.basenamePosix(path);
    if (name.len == 0 or std.mem.trimStart(u8, name, ".").len == 0) return null;
    if (std.mem.count(u8, command, name) != 1) return null;
    return switch (start_folder(command)) {
        .unknown => null,
        .base => .{ .relative = .{ .folder = "", .path = path } },
        .folder => |folder| .{ .relative = .{ .folder = folder, .path = path } },
    };
}

/// The seconds of the `sleep N` words of a command outside a loop; 0 in a loop, whose count is
/// not known.
pub fn plain_sleeps(command: []const u8) f64 {
    var words = std.mem.tokenizeAny(u8, command, SPACE);
    var total: f64 = 0;
    while (words.next()) |word| {
        const Loop = enum { @"while", until, @"for" };
        if (std.meta.stringToEnum(Loop, word) != null) return 0;
        if (!std.mem.eql(u8, word, "sleep")) continue;
        const after = words.peek() orelse continue;
        const number = std.mem.trimEnd(u8, std.mem.trimEnd(u8, after, ";&|)"), "s");
        const seconds = std.fmt.parseFloat(f64, number) catch continue;
        if (seconds > 0 and std.math.isFinite(seconds)) total += seconds;
    }
    return total;
}

/// A run time as people read it: `850 ms`, `2.5 s`, `3m 7s`.
pub fn write_time(writer: *std.Io.Writer, ms: u64) std.Io.Writer.Error!void {
    if (ms < std.time.ms_per_s) return writer.print("{d} ms", .{ms});
    if (ms < std.time.ms_per_min)
        return writer.print("{d:.1} s", .{@as(f64, @floatFromInt(ms)) / std.time.ms_per_s});
    return writer.print("{d}m {d}s", .{ ms / std.time.ms_per_min, (ms / std.time.ms_per_s) % 60 });
}

/// The details of a foreground command: what a script's structured call and the app read.
pub const Details = struct {
    facts: Facts,
    stdout_bytes: u64,
    stderr_bytes: u64,
    /// The command ran in a shell of the pool.
    warm: bool,
    /// The lines of the whole output: stdout, a line end, `[stderr]`, stderr.
    lines: u64,
    /// The file with the whole output when the text was cut; "" none.
    spill: []const u8 = "",
    /// A script's call: the end of the whole output (`text_tail`); null none.
    tail: ?[]const u8 = null,
    /// The folder the command ended in; "" unknown.
    cwd: []const u8 = "",
};

/// The details as one JSON object, its keys in a fixed order. `extra`: more members, written
/// as they are before the end (each starts with a comma).
pub fn write_details(
    writer: *std.Io.Writer,
    details: Details,
    extra: []const u8,
) std.Io.Writer.Error!void {
    assert(extra.len == 0 or extra[0] == ',');
    const facts = details.facts;
    const bytes = details.stdout_bytes + details.stderr_bytes;
    try writer.print(
        "{{\"exit\":{d},\"ms\":{d},\"stdout_bytes\":{d},\"stderr_bytes\":{d},\"warm\":{}," ++
            "\"lines\":{d},\"bytes\":{d}",
        .{
            facts.code,   facts.ms,      details.stdout_bytes, details.stderr_bytes,
            details.warm, details.lines, bytes,
        },
    );
    if (details.spill.len > 0) try write_member(writer, "spill", details.spill);
    if (details.tail) |tail| try write_member(writer, "tail", tail);
    if (details.cwd.len > 0) try write_member(writer, "cwd", details.cwd);
    switch (facts.stop) {
        .none => {},
        .timeout => try writer.writeAll(",\"killed\":\"timeout\""),
        .cancel => try writer.writeAll(",\"killed\":\"cancelled\""),
    }
    switch (facts.shell_end) {
        .none => {},
        .signal => |signal| try writer.print(",\"shell_ended\":\"signal {d}\"", .{signal}),
        .unknown => try writer.writeAll(",\"shell_ended\":\"?\""),
    }
    try writer.writeAll(",\"files\":[");
    for (facts.files, 0..) |path, index| {
        if (index > 0) try writer.writeByte(',');
        try write_string(writer, path);
    }
    try writer.writeAll("],\"errors\":[");
    try bash_known.write_errors_json(writer, facts.errors);
    try writer.writeByte(']');
    try writer.writeAll(extra);
    try writer.writeByte('}');
}

fn write_member(writer: *std.Io.Writer, key: []const u8, text: []const u8) !void {
    try writer.print(",\"{s}\":", .{key});
    try write_string(writer, text);
}

/// A JSON string: `"`, `\`, a line end, a tab and a carriage return by their short escapes,
/// another control byte as `\u00XX`, every other byte as it is.
pub fn write_string(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    try writer.writeByte('"');
    for (text) |byte| switch (byte) {
        '"' => try writer.writeAll("\\\""),
        '\\' => try writer.writeAll("\\\\"),
        '\n' => try writer.writeAll("\\n"),
        '\t' => try writer.writeAll("\\t"),
        '\r' => try writer.writeAll("\\r"),
        0...0x08, 0x0b, 0x0c, 0x0e...0x1f => try writer.print("\\u{x:0>4}", .{byte}),
        else => try writer.writeByte(byte),
    };
    try writer.writeByte('"');
}

/// The last `lines_max` lines of `text`, at most `bytes_max` bytes: cut at a line start, or,
/// when the last line alone is longer, at the start of a character. A view of `text`.
pub fn text_tail(text: []const u8, lines_max: u32, bytes_max: u32) []const u8 {
    const body = std.mem.trimEnd(u8, text, "\n");
    var start = body.len;
    var kept: u32 = 0;
    while (kept < lines_max and start > 0) : (kept += 1) {
        const before = if (start < body.len) body[0 .. start - 1] else body;
        const line_end = std.mem.findScalarLast(u8, before, '\n');
        const line_start = if (line_end) |at| at + 1 else 0;
        if (body.len - line_start > bytes_max) break;
        start = line_start;
        if (line_end == null) break;
    }
    if (start == body.len and body.len > 0) {
        start = body.len -| bytes_max;
        while (start < body.len and (body[start] & 0xC0) == 0x80) start += 1;
    }
    return body[start..];
}

fn expect_trailer(expected: []const u8, facts: Facts) !void {
    var buffer: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try write_trailer(&writer, facts);
    try std.testing.expectEqualStrings(expected, writer.buffered());
}

test "bash facts: the facts line on success, exit, timeout, cancel and a shell end" {
    const testing = std.testing;
    try expect_trailer("[exit 0 · 12 ms]\n", .{ .code = 0, .ms = 12 });
    try expect_trailer(
        "(no output)\n[exit 3 · 2.5 s]\n",
        .{ .code = 3, .ms = 2500, .no_output = true },
    );
    try expect_trailer(
        "[exit 137 · 2.0 s · timed out after 2 s]\n",
        .{ .code = 137, .ms = 2000, .stop = .timeout, .limit_s = 2 },
    );
    try expect_trailer(
        "[exit -1 · 1 ms · timed out after 0.2 s]\n",
        .{ .code = -1, .ms = 1, .stop = .timeout, .limit_s = 0.2 },
    );
    try expect_trailer(
        "[exit -1 · 120 ms · timed out after 120 s]\n",
        .{ .code = -1, .ms = 120, .stop = .timeout, .limit_s = 120 },
    );
    try expect_trailer(
        "[exit 137 · 5 ms · cancelled]\n",
        .{ .code = 137, .ms = 5, .stop = .cancel },
    );
    try expect_trailer(
        "[exit -1 · 5 ms · the shell ended (signal 9), not a cancel · ended in sub]\n",
        .{ .code = -1, .ms = 5, .shell_end = .{ .signal = 9 }, .ended_in = "sub" },
    );
    try expect_trailer(
        "[exit 0 · 3m 7s · ended in /x]\n",
        .{ .code = 0, .ms = 187_000, .ended_in = "/x" },
    );
    try testing.expect(!(Facts{ .code = 0, .ms = 1 }).failed());
    try testing.expect((Facts{ .code = 1, .ms = 1 }).failed());
    try testing.expect((Facts{ .code = 0, .ms = 1, .stop = .cancel }).failed());
    try testing.expect((Facts{ .code = -1, .ms = 1, .shell_end = .unknown }).failed());
    try testing.expect(!(Facts{ .code = 1, .ms = 1, .benign = .no_match }).failed());
    try expect_trailer(
        "(no output)\n(exit 1: no match)\n[exit 1 · 1 ms]\n",
        .{ .code = 1, .ms = 1, .no_output = true, .benign = .no_match },
    );
}

test "bash facts: a timeout at the default limit says how to rerun; a wait says background" {
    const testing = std.testing;
    try testing.expectEqual(120, TIMEOUT_S_DEFAULT);
    var buffer: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try write_trailer(&writer, .{
        .command = "make",
        .code = EXIT_KILLED,
        .ms = 120_000,
        .stop = .timeout,
        .limit_s = 120,
        .default_limit = true,
    });
    try testing.expectEqualStrings("[exit 137 · 2m 0s · timed out after 120 s]\n" ++
        "hint: no timeout was given, so the default of 120 s applied; rerun with timeout=N " ++
        "(seconds) for a longer command, or with background=true to get a job id at once " ++
        "and read its state later with job=ID.\n", writer.buffered());
    // An explicit timeout: no hint.
    writer = .fixed(&buffer);
    try write_trailer(&writer, .{
        .command = "make",
        .code = EXIT_KILLED,
        .ms = 5,
        .stop = .timeout,
        .limit_s = 300,
    });
    try testing.expect(std.mem.find(u8, writer.buffered(), "background=true") == null);
    // A wait loop: the hint to run it in the background.
    writer = .fixed(&buffer);
    try write_trailer(&writer, .{
        .command = "until test -f x; do sleep 1; done",
        .code = EXIT_KILLED,
        .ms = 5,
        .stop = .timeout,
        .limit_s = 300,
    });
    try testing.expect(std.mem.endsWith(u8, writer.buffered(), "]\nhint: a command that waits " ++
        "(a sleep, a poll loop): rerun it with background=true to get a job id at once, do " ++
        "other work, and read its state and output later with job=ID.\n"));
    // A plain sleep longer than the default sets the limit: its wait, not a kill at 120 s.
    try testing.expectEqual(150, plain_sleeps("cd x && sleep 150; echo ready"));
    try testing.expectEqual(3, plain_sleeps("sleep 1s && sleep 2;"));
    try testing.expectEqual(0, plain_sleeps("while true; do sleep 5; done"));
    try testing.expectEqual(0, plain_sleeps("make"));
    try testing.expectEqual(0, plain_sleeps("sleep"));
    // A codemode call run as a shell command.
    writer = .fixed(&buffer);
    try write_trailer(&writer, .{
        .code = 127,
        .ms = 5,
        .stderr = "bash: line 1: read{path=x}: command not found\n",
    });
    try testing.expectEqualStrings("[exit 127 · 5 ms]\nhint: NAME{...} is Lua: run it " ++
        "with the codemode tool, not bash.\n", writer.buffered());
}

test "bash facts: the changed files line and the details in the reference order" {
    const testing = std.testing;
    var names: [32][]const u8 = undefined;
    for (&names, 0..) |*name, index| name.* = if (index < 2) "a.txt" else "b";
    try expect_trailer(
        "[exit 2 · 5 ms]\n[changed: a.txt, b.txt]\n",
        .{ .code = 2, .ms = 5, .files = &.{ "a.txt", "b.txt" } },
    );
    // At most 30 names.
    var buffer: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try write_trailer(&writer, .{ .code = 0, .ms = 5, .files = &names });
    try testing.expectEqual(29, std.mem.count(u8, writer.buffered(), ", "));

    writer = .fixed(&buffer);
    try write_details(&writer, .{
        .facts = .{ .code = 2, .ms = 7, .files = &.{"made.txt"} },
        .stdout_bytes = 3,
        .stderr_bytes = 4,
        .warm = true,
        .lines = 3,
    }, "");
    const want = "{\"exit\":2,\"ms\":7,\"stdout_bytes\":3,\"stderr_bytes\":4," ++
        "\"warm\":true,\"lines\":3,\"bytes\":7,\"files\":[\"made.txt\"],\"errors\":[]}";
    try testing.expectEqualStrings(want, writer.buffered());
    writer = .fixed(&buffer);
    try write_details(&writer, .{
        .facts = .{ .code = 137, .ms = 1, .stop = .timeout, .shell_end = .{ .signal = 9 } },
        .stdout_bytes = 0,
        .stderr_bytes = 0,
        .warm = false,
        .lines = 0,
        .spill = "/s/x.log",
        .tail = "a\"b\x01",
        .cwd = "/r",
    }, ",\"x\":1");
    try testing.expectEqualStrings("{\"exit\":137,\"ms\":1,\"stdout_bytes\":0," ++
        "\"stderr_bytes\":0,\"warm\":false,\"lines\":0,\"bytes\":0,\"spill\":\"/s/x.log\"," ++
        "\"tail\":\"a\\\"b\\u0001\"," ++
        "\"cwd\":\"/r\",\"killed\":\"timeout\",\"shell_ended\":\"signal 9\",\"files\":[]," ++
        "\"errors\":[],\"x\":1}", writer.buffered());

    try testing.expectEqualStrings("c\nd", text_tail("a\nb\nc\nd\n", 2, 100));
    try testing.expectEqualStrings("a\nb", text_tail("a\nb", 30, 100));
    try testing.expectEqualStrings("d", text_tail("abc\nd", 30, 2));
    try testing.expectEqualStrings("fgh", text_tail("abcdefgh", 30, 3));
    try testing.expectEqualStrings("", text_tail("", 30, 3));
    // A cut inside a character moves to its start.
    try testing.expectEqualStrings("b", text_tail("a\xc3\xa9b", 30, 2));
}

// reference: src/harness/natural_forms_test.odin:10
test "reference exit1_benign_test: exit 1 classifies the last command" {
    const testing = std.testing;
    const Case = struct { command: []const u8, want: Benign };
    const cases = [_]Case{
        .{ .command = "grep -rn foo src", .want = .no_match },
        .{ .command = "cat x | grep \"a|b\"", .want = .no_match },
        .{ .command = "cd src && rg needle", .want = .none },
        .{ .command = "make; grep x log", .want = .no_match },
        .{ .command = "false\ngrep x y", .want = .no_match },
        .{ .command = "cd src && make; grep -n x log | head", .want = .none },
        .{ .command = "cd src && make; grep -n x log 2>&1", .want = .no_match },
        .{ .command = "a && b; cat x | grep y", .want = .no_match },
        .{ .command = "cd src; a && grep y", .want = .none },
        .{ .command = "for f in a b; do grep x $f; done", .want = .none },
        .{ .command = "grep x y; ", .want = .no_match },
        .{ .command = "set -e; grep x y", .want = .none },
        .{ .command = "sleep 1 & grep x y", .want = .none },
        .{ .command = "grep foo src\n", .want = .no_match },
        .{ .command = "cat x | sort | grep y", .want = .no_match },
        .{ .command = "git grep foo", .want = .no_match },
        .{ .command = "diff a b", .want = .files_differ },
        .{ .command = "grep foo x || echo none", .want = .none },
        .{ .command = "set -o pipefail; cat x | grep y", .want = .none },
        .{ .command = "grep foo x | wc -l", .want = .none },
        .{ .command = "make", .want = .none },
        .{ .command = "test -f nope", .want = .none },
    };
    for (cases) |c| {
        const got = exit1_benign(c.command, 1, .none, "", false);
        if (got != c.want) std.debug.print("{s}: got {t}\n", .{ c.command, got });
        try testing.expectEqual(c.want, got);
        const expected = switch (c.want) {
            .none => "",
            .no_match => "no match",
            .files_differ => "the files differ",
            .false_test => return error.TestUnexpectedResult,
        };
        try testing.expectEqualStrings(expected, if (got == .none) "" else got.text());
    }
    const nofile = "grep: nofile: No such file";
    try testing.expectEqual(.none, exit1_benign("grep foo nofile", 1, .none, nofile, false));
    try testing.expectEqual(.none, exit1_benign("grep x", 2, .none, "", false));
    try testing.expectEqual(.none, exit1_benign("grep x", 1, .timeout, "", true));
    // A script's call: test and [ count, and stderr may hold text for a whole command.
    const ScriptCase = struct { command: []const u8, stderr: []const u8, want: Benign };
    const script_cases = [_]ScriptCase{
        .{ .command = "grep -n x a.txt", .stderr = "", .want = .no_match },
        .{ .command = "cat a | grep x", .stderr = "", .want = .no_match },
        .{ .command = "test -f nope", .stderr = "", .want = .false_test },
        .{ .command = "[ -f nope ]", .stderr = "", .want = .false_test },
        .{ .command = "cd src && grep x a", .stderr = "", .want = .no_match },
        .{
            .command = "grep x nope.txt",
            .stderr = "grep: nope.txt: No such file\n",
            .want = .no_match,
        },
        .{ .command = "cd src && grep x a", .stderr = "cd: no\n", .want = .none },
        .{ .command = "make", .stderr = "", .want = .none },
        .{ .command = "grep x a || echo none", .stderr = "", .want = .none },
    };
    for (script_cases) |c| {
        try testing.expectEqual(c.want, exit1_benign(c.command, 1, .none, c.stderr, true));
    }
}

// reference: src/harness/harness_test.odin:184
test "bash facts: the file of a wait loop's grep" {
    const testing = std.testing;
    const Case = struct { command: []const u8, path: ?WaitPath };
    const cases = [_]Case{
        .{
            .command = "until grep -q DONE '$LOG'; do sleep 5; done",
            .path = .{ .unexpanded = "$LOG" },
        },
        .{
            .command = "while ! grep -qE \"a b|c\" -- \"/tmp/x y.log\" 2>/dev/null; do sleep 1; " ++
                "done",
            .path = .{ .literal = "/tmp/x y.log" },
        },
        .{
            .command = "cd x && until grep -m 1 -e DONE /a/b.log >/dev/null 2>&1; do sleep 2; " ++
                "done",
            .path = .{ .literal = "/a/b.log" },
        },
        // The command makes the file.
        .{
            .command = "make >/a/b.log 2>&1 & until grep -q ok /a/b.log; do sleep 1; done",
            .path = null,
        },
        // A relative path starts at the working folder, or at the folder of a first `cd`.
        .{
            .command = "until grep -q ok out.log; do sleep 1; done",
            .path = .{ .relative = .{ .folder = "", .path = "out.log" } },
        },
        .{
            .command = "cd build && until grep -q ok ./logs/out.log; do sleep 1; done",
            .path = .{ .relative = .{ .folder = "build", .path = "./logs/out.log" } },
        },
        .{
            .command = "cd \"/a/b c\" && while ! grep -q ok ../out.log; do sleep 1; done",
            .path = .{ .relative = .{ .folder = "/a/b c", .path = "../out.log" } },
        },
        // Another word has the name of the file, in another spelling of its path.
        .{
            .command = "make >out.log 2>&1 & until grep -q ok ./out.log; do sleep 1; done",
            .path = null,
        },
        .{
            .command = "cd build && make >../out.log & until grep -q ok out.log; do sleep 1; done",
            .path = null,
        },
        // A folder the text does not give: a variable, a second change, one that is not first.
        .{ .command = "cd \"$DIR\" && until grep -q ok out.log; do sleep 1; done", .path = null },
        .{ .command = "cd - && until grep -q ok out.log; do sleep 1; done", .path = null },
        .{ .command = "cd build; until grep -q ok out.log; do sleep 1; done", .path = null },
        .{ .command = "cd a && cd b && until grep -q ok out.log; do sleep 1; done", .path = null },
        .{ .command = "pushd a && until grep -q ok out.log; do sleep 1; done", .path = null },
        .{ .command = "(cd a && make); until grep -q ok out.log; do sleep 1; done", .path = null },
        // A path the text does not give: a variable, a pattern, the home folder, two files.
        .{ .command = "until grep -q ok \"$LOG\"; do sleep 1; done", .path = null },
        .{ .command = "until grep -q ok $LOG/out.log; do sleep 1; done", .path = null },
        .{ .command = "until grep -q ok /a/*.log; do sleep 1; done", .path = null },
        .{ .command = "until grep -q ok *.log; do sleep 1; done", .path = null },
        .{ .command = "until grep -q ok ~/out.log; do sleep 1; done", .path = null },
        .{ .command = "until grep -q ok ..; do sleep 1; done", .path = null },
        .{ .command = "until grep -q ok /a/b.log /a/c.log; do sleep 1; done", .path = null },
        .{ .command = "until grep -q ok b.log c.log; do sleep 1; done", .path = null },
        // `while grep` ends when the file is missing; a loop with no sleep is no wait.
        .{ .command = "while grep -q busy /a/b.log; do sleep 1; done", .path = null },
        .{ .command = "until grep -q ok /a/b.log; do make; done", .path = null },
        .{ .command = "grep -q ok /a/b.log", .path = null },
        .{ .command = "until grep --max-count 1 ok /a/b.log; do sleep 1; done", .path = null },
        .{ .command = "until grep -q 'unclosed /a/b.log; do sleep 1; done", .path = null },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case.command});
        const found = wait_path(case.command);
        const expected = case.path orelse {
            try testing.expectEqual(null, found);
            continue;
        };
        const path = found orelse return error.TestExpectedPath;
        try testing.expectEqual(std.meta.activeTag(expected), std.meta.activeTag(path));
        switch (expected) {
            .unexpanded => |text| try testing.expectEqualStrings(text, path.unexpanded),
            .literal => |text| try testing.expectEqualStrings(text, path.literal),
            .relative => |from| {
                try testing.expectEqualStrings(from.folder, path.relative.folder);
                try testing.expectEqualStrings(from.path, path.relative.path);
            },
        }
    }
}

test "harness reference: bash default timeout hint" {
    const testing = std.testing;
    try testing.expectEqual(120, TIMEOUT_S_DEFAULT);
    const output_bytes_max = 1024;
    var buffer: [output_bytes_max]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    var facts: Facts = .{
        .command = "make",
        .code = -1,
        .ms = 0,
        .stop = .timeout,
        .limit_s = TIMEOUT_S_DEFAULT,
        .default_limit = true,
    };
    try write_trailer(&writer, facts);
    try testing.expect(facts.failed());
    try testing.expect(std.mem.find(u8, writer.buffered(), "timed out after 120 s") != null);
    try testing.expect(std.mem.find(u8, writer.buffered(), "timeout=N") != null);
    try testing.expect(std.mem.find(u8, writer.buffered(), "background=true") != null);

    facts.limit_s = 300;
    facts.default_limit = false;
    writer = .fixed(&buffer);
    try write_trailer(&writer, facts);
    try testing.expect(std.mem.find(u8, writer.buffered(), "background=true") == null);

    try testing.expectEqual(150, plain_sleeps("cd x && sleep 150; echo ready"));
    try testing.expectEqual(3, plain_sleeps("sleep 1s && sleep 2;"));
    try testing.expectEqual(0, plain_sleeps("while true; do sleep 5; done"));
    try testing.expectEqual(0, plain_sleeps("make"));

    facts.command = "until test -f x; do sleep 1; done";
    writer = .fixed(&buffer);
    try write_trailer(&writer, facts);
    try testing.expect(std.mem.find(u8, writer.buffered(), "background=true") != null);
}
