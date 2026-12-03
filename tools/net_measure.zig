//! Measures what a durable net could run without the model in stored sessions:
//!
//!   zig build net_measure -- SESSION_DB [MORE_DB...]
//!
//! It reads the agent_message table of each session.db, opened read-only, with no model and no
//! server. It finds the assistant turns whose tool calls only wait, read a status, reread a log,
//! merge after a green result or run again a command of an earlier turn. A durable net fires
//! these steps without a model call, so the tokens of these turns are an upper bound of the
//! gain. The tool prints each rule next to its counts, so a reader can check it. The rules are
//! written as Lua patterns because the RULES text shows them that way; the code below matches
//! the same bytes.
const std = @import("std");
const Io = std.Io;
const sqlite = @import("sqlite");
const common = @import("gate/common.zig");

const USAGE = "usage: zig build net_measure -- SESSION_DB [MORE_DB...]";

/// The categories in priority order: a turn takes the first category of its lines.
const Category = enum { merge, wait, log, status, repeat };
const CATEGORY_COUNT = std.enums.values(Category).len;

/// The result of one bash part: no effect, or a category.
const Part = union(enum) { neutral, category: Category };

/// The tool names that the rules read; every other name is `other`.
const CallKind = enum { codemode, bash, other };

/// The roles of agent_message rows that the measure reads.
const Role = enum { assistant, tool_result, other };
const ROLES = std.StaticStringMap(Role).initComptime(.{
    .{ "assistant", .assistant },
    .{ "toolResult", .tool_result },
});

const GREEN_TEXT = "exit[ =:]*0%f[%D]  %d+ passed  %f[%w]green%f[%W]";
const RED_TEXT = "exit[ =:]*[1-9]  [1-9]%d* failed  %f[%w]fail%f[%W]  %f[%w]error%f[%W]";

const RULES = [_][2][]const u8{
    .{ "turn", "an assistant turn with tool calls counts when each effect line matches a rule;" ++
        " it takes the first category in the order merge, wait, log, status, repeat" },
    .{ "effect", "a statement of the code (split at newlines and ';'; a line with an open" ++
        " bracket takes the next lines up to the closing one; long strings that are not a" ++
        " command and '--' comments removed) that calls tools.X, a harness helper (read_all," ++
        " wait, query, ...) or has a bash command; other tools than codemode and bash count as" ++
        " one effect line" },
    .{ "bash", "a command splits at ';', '&&', '||' and newlines; each part counts by its first" ++
        " program (pipe filters after it are ignored); 'cd' and 'echo' parts are neutral" },
    .{ "merge", "a bash part 'git merge --ff-only' when the tool results just before the turn" ++
        " are not errors, have a GREEN line and no RED line" },
    .{ "wait", "wait{, wait_for{ or job= (a background job poll); a bash part 'sleep N'" },
    .{ "log", "tail{, steps.log or a .log path; a bash part 'tail', or 'cat', 'grep' or 'wc' of" ++
        " a .log file" },
    .{ "status", "query{, worker{ without brief=, model= or cancel=, procs{, plan{}, git{} or" ++
        " git{log=; a bash part 'git log', 'git status', 'git rev-parse'," ++
        " 'git branch --show-current', 'git diff --stat', 'git diff --name-only', 'ps' or" ++
        " 'pgrep'" },
    .{ "repeat", "a line that matches no rule above and, with its strings and spaces" ++
        " collapsed, is a statement of an earlier turn of the session; and each other" ++
        " statement of the turn (also a plain assignment) is one of an earlier turn, so the" ++
        " input is the same" },
    .{ "GREEN", GREEN_TEXT },
    .{ "RED", RED_TEXT },
    .{ "tokens", "context = input + cacheRead + cacheWrite of the turn's usage; output = output;" ++
        " share = of all assistant turns of the session" },
};

const HELPERS = std.StaticStringMap(void).initComptime(.{
    .{"read_all"},   .{"read_lines"},  .{"region"},     .{"refs"},     .{"where"},
    .{"check"},      .{"claim"},       .{"git"},        .{"git_data"}, .{"search"},
    .{"stacks"},     .{"replace_all"}, .{"tail"},       .{"wait_for"}, .{"procs"},
    .{"outline"},    .{"around"},      .{"edit_files"}, .{"steps"},    .{"tests"},
    .{"query"},      .{"wait"},        .{"worker"},     .{"msg"},      .{"plan"},
    .{"start"},      .{"done"},        .{"close"},      .{"review"},   .{"db"},
    .{"transcript"}, .{"lesson"},      .{"lessons"},    .{"consult"},  .{"ask_user"},
    .{"checkpoint"}, .{"rewind"},      .{"scout"},      .{"pick"},
});

const SQL =
    \\SELECT n, json_extract(data, '$.role'), json_extract(data, '$.usage.input'),
    \\  json_extract(data, '$.usage.output'), json_extract(data, '$.usage.cacheRead'),
    \\  json_extract(data, '$.usage.cacheWrite'), json_extract(data, '$.content'),
    \\  json_extract(data, '$.isError') FROM agent_message ORDER BY n
;

/// The rows read from one session.db; past it the measure fails.
const ROWS_MAX = 10_000_000;
const SEQUENCES_SHOWN = 10;

const is_space = common.is_space;
const is_alnum = common.is_alnum;
const is_word = common.is_word;

/// Lua's [%a_].
fn is_alpha_(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_';
}

fn skip_space(text: []const u8, at: usize) usize {
    var i = at;
    while (i < text.len and is_space(text[i])) i += 1;
    return i;
}

fn trim(text: []const u8) []const u8 {
    var start: usize = 0;
    while (start < text.len and is_space(text[start])) start += 1;
    var end = text.len;
    while (end > start and is_space(text[end - 1])) end -= 1;
    return text[start..end];
}

/// Each run of spaces becomes one space, and the ends are trimmed.
fn collapse(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (is_space(text[i])) {
            try out.append(arena, ' ');
            i = skip_space(text, i);
        } else {
            try out.append(arena, text[i]);
            i += 1;
        }
    }
    return trim(out.items);
}

/// The end of the tokens at text[at..], with spaces allowed between them (`a%s*b`), or null.
fn tokens_at(text: []const u8, at: usize, tokens: []const []const u8) ?usize {
    var i = at;
    for (tokens, 0..) |token, n| {
        if (n > 0) i = skip_space(text, i);
        if (!std.mem.startsWith(u8, text[i..], token)) return null;
        i += token.len;
    }
    return i;
}

/// True when the tokens match somewhere in text; `word`: only where no [%w_] byte is before
/// the start (Lua's %f[%w_]).
fn has_tokens(text: []const u8, tokens: []const []const u8, word: bool) bool {
    var from: usize = 0;
    while (std.mem.findPos(u8, text, from, tokens[0])) |at| : (from = at + 1) {
        if (word and at > 0 and is_word(text[at - 1])) continue;
        if (tokens_at(text, at, tokens) != null) return true;
    }
    return false;
}

/// `%f[%w_]NAME%s*[{(]`.
fn has_call(text: []const u8, name: []const u8) bool {
    return has_tokens(text, &.{ name, "{" }, true) or has_tokens(text, &.{ name, "(" }, true);
}

/// `%f[%w]WORD%f[%W]`.
fn has_word(text: []const u8, word: []const u8) bool {
    var from: usize = 0;
    while (std.mem.findPos(u8, text, from, word)) |at| : (from = at + 1) {
        if (at > 0 and is_alnum(text[at - 1])) continue;
        const end = at + word.len;
        if (end < text.len and is_alnum(text[end])) continue;
        return true;
    }
    return false;
}

/// `^WORD%f[%s]`: text starts with word and a space byte follows it.
fn starts_word_space(text: []const u8, word: []const u8) bool {
    return std.mem.startsWith(u8, text, word) and text.len > word.len and
        is_space(text[word.len]);
}

/// `^WORD%f[%W]`: text starts with word and no alphanumeric byte follows it.
fn starts_word(text: []const u8, word: []const u8) bool {
    return std.mem.startsWith(u8, text, word) and
        (text.len == word.len or !is_alnum(text[word.len]));
}

/// `%.log%f[%W]`.
fn has_log_name(text: []const u8) bool {
    var from: usize = 0;
    while (std.mem.findPos(u8, text, from, ".log")) |at| : (from = at + 1) {
        const end = at + ".log".len;
        if (end == text.len or !is_alnum(text[end])) return true;
    }
    return false;
}

/// `%.log["'%]]`.
fn has_log_quote(line: []const u8) bool {
    var from: usize = 0;
    while (std.mem.findPos(u8, line, from, ".log")) |at| : (from = at + 1) {
        const end = at + ".log".len;
        if (end < line.len and (line[end] == '"' or line[end] == '\'' or line[end] == ']')) {
            return true;
        }
    }
    return false;
}

fn better(a: ?Category, b: ?Category) ?Category {
    const first = a orelse return b;
    const second = b orelse return a;
    return if (@backingInt(first) <= @backingInt(second)) first else second;
}

/// The category of one bash part, neutral, or null when it is not deterministic.
fn part_category(scratch: std.mem.Allocator, part: []const u8, green: bool) !?Part {
    var first = trim(part[0 .. std.mem.findScalar(u8, part, '|') orelse part.len]);
    // `^git %-C %S+ ` becomes `git `.
    const git_dir = "git -C ";
    if (std.mem.startsWith(u8, first, git_dir)) {
        var end: usize = git_dir.len;
        while (end < first.len and !is_space(first[end])) end += 1;
        if (end > git_dir.len and end < first.len and first[end] == ' ') {
            first = try std.mem.concat(scratch, u8, &.{ "git ", first[end + 1 ..] });
        }
    }
    if (first.len == 0 or starts_word_space(first, "cd") or starts_word_space(first, "echo")) {
        return .neutral;
    }
    if (std.mem.startsWith(u8, first, "sleep ") and first.len > "sleep ".len and
        std.ascii.isDigit(first["sleep ".len])) return .{ .category = .wait };
    if (std.mem.startsWith(u8, first, "git merge --ff-only")) {
        return if (green) .{ .category = .merge } else null;
    }
    if (starts_word(first, "git log") or starts_word(first, "git status") or
        starts_word(first, "git rev-parse") or
        std.mem.startsWith(u8, first, "git branch --show-current") or
        std.mem.startsWith(u8, first, "git diff --stat") or
        std.mem.startsWith(u8, first, "git diff --name-only") or
        starts_word(first, "ps") or starts_word(first, "pgrep")) return .{ .category = .status };
    if (starts_word_space(first, "tail")) return .{ .category = .log };
    if ((starts_word_space(first, "cat") or starts_word_space(first, "grep") or
        starts_word_space(first, "wc")) and has_log_name(first)) return .{ .category = .log };
    return null;
}

fn command_category(scratch: std.mem.Allocator, command: []const u8, green: bool) !?Category {
    // '&&', '||' and ';' end a part, as a newline does.
    var text: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < command.len) {
        const rest = command[i..];
        if (std.mem.startsWith(u8, rest, "&&") or std.mem.startsWith(u8, rest, "||")) {
            try text.append(scratch, '\n');
            i += 2;
        } else {
            try text.append(scratch, if (command[i] == ';') '\n' else command[i]);
            i += 1;
        }
    }
    var best: ?Category = null;
    var parts = std.mem.splitScalar(u8, text.items, '\n');
    while (parts.next()) |part| {
        const result = try part_category(scratch, part, green) orelse return null;
        switch (result) {
            .neutral => {},
            .category => |c| best = better(best, c),
        }
    }
    return best;
}

/// `<CMD%d`.
fn has_command_mark(text: []const u8) bool {
    var from: usize = 0;
    while (std.mem.findPos(u8, text, from, "<CMD")) |at| : (from = at + 1) {
        const next = at + "<CMD".len;
        if (next < text.len and std.ascii.isDigit(text[next])) return true;
    }
    return false;
}

/// A mark `<CMDn>` or `<STRn>` in a line, with n.
const Mark = struct { start: usize, end: usize, index: usize };

/// The next mark `PREFIX(%d+)>` at or after from.
fn next_mark(text: []const u8, from: usize, prefix: []const u8) ?Mark {
    var at_from = from;
    while (std.mem.findPos(u8, text, at_from, prefix)) |at| : (at_from = at + 1) {
        const digits = at + prefix.len;
        var end = digits;
        while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
        if (end == digits or end == text.len or text[end] != '>') continue;
        const index = std.fmt.parseInt(usize, text[digits..end], 10) catch continue;
        return .{ .start = at, .end = end + 1, .index = index };
    }
    return null;
}

fn is_effect(line: []const u8) bool {
    var from: usize = 0;
    while (std.mem.findPos(u8, line, from, "tools.")) |at| : (from = at + 1) {
        const next = at + "tools.".len;
        if (next < line.len and is_alpha_(line[next])) return true;
    }
    if (has_command_mark(line)) return true;
    // Each `([%a_][%w_]*)%s*[{(]` that names a harness helper.
    var i: usize = 0;
    while (i < line.len) {
        if (!is_alpha_(line[i])) {
            i += 1;
            continue;
        }
        var end = i + 1;
        while (end < line.len and is_word(line[end])) end += 1;
        const after = skip_space(line, end);
        if (after < line.len and (line[after] == '{' or line[after] == '(')) {
            if (HELPERS.has(line[i..end])) return true;
            i = after + 1;
        } else {
            i += 1;
        }
    }
    return false;
}

/// The rule category of one effect line, or null.
fn line_category(
    scratch: std.mem.Allocator,
    line: []const u8,
    commands: []const []const u8,
    green: bool,
) !?Category {
    if (has_command_mark(line)) {
        var best: ?Category = null;
        var from: usize = 0;
        while (next_mark(line, from, "<CMD")) |mark| : (from = mark.end) {
            if (mark.index == 0 or mark.index > commands.len) return null;
            const c = try command_category(scratch, commands[mark.index - 1], green) orelse
                return null;
            best = better(best, c);
        }
        return best;
    }
    if (has_call(line, "wait") or has_call(line, "wait_for") or
        has_tokens(line, &.{ "job", "=" }, true)) return .wait;
    if (has_call(line, "tail") or std.mem.find(u8, line, "steps.log") != null or
        has_log_quote(line)) return .log;
    if (has_call(line, "query") or has_call(line, "procs") or
        has_tokens(line, &.{ "plan", "{", "}" }, true) or
        has_tokens(line, &.{ "git", "{", "}" }, true) or
        has_tokens(line, &.{ "git", "{", "log", "=" }, true)) return .status;
    if (has_tokens(line, &.{ "worker", "{" }, true) and
        !has_tokens(line, &.{ "brief", "=" }, false) and
        !has_tokens(line, &.{ "model", "=" }, false) and
        !has_tokens(line, &.{ "cancel", "=" }, false)) return .status;
    return null;
}

/// A quoted string that starts at code[at]: its text (`\n` and `\t` decoded, another escape
/// gives the byte after the backslash) and the index after it.
fn scan_string(arena: std.mem.Allocator, code: []const u8, at: usize) !struct { []u8, usize } {
    const quote = code[at];
    var out: std.ArrayList(u8) = .empty;
    var j = at + 1;
    while (j < code.len) {
        const c = code[j];
        if (c == '\\') {
            if (j + 1 < code.len) {
                try out.append(arena, switch (code[j + 1]) {
                    'n' => '\n',
                    't' => '\t',
                    else => |d| d,
                });
            }
            j += 2;
        } else if (c == quote) {
            return .{ out.items, j + 1 };
        } else {
            try out.append(arena, c);
            j += 1;
        }
    }
    return .{ out.items, j };
}

/// `%[(=*)%[` at code[at]: the equals signs and the index after the second bracket.
fn long_open(code: []const u8, at: usize) ?struct { equals: []const u8, end: usize } {
    if (at >= code.len or code[at] != '[') return null;
    var i = at + 1;
    while (i < code.len and code[i] == '=') i += 1;
    if (i >= code.len or code[i] != '[') return null;
    return .{ .equals = code[at + 1 .. i], .end = i + 1 };
}

/// `command%s*=%s*` at or after from: its start and its end.
fn find_command(code: []const u8, from: usize) ?struct { start: usize, end: usize } {
    if (from > code.len) return null;
    var at_from = from;
    while (std.mem.findPos(u8, code, at_from, "command")) |at| : (at_from = at + 1) {
        const equals = tokens_at(code, at, &.{ "command", "=" }) orelse continue;
        return .{ .start = at, .end = skip_space(code, equals) };
    }
    return null;
}

const Extracted = struct { code: []const u8, commands: []const []const u8 };

/// Replaces each `command = <string>` by `command=<CMDn>`; returns the code and the commands.
fn extract_commands(arena: std.mem.Allocator, code: []const u8) !Extracted {
    var commands: std.ArrayList([]const u8) = .empty;
    var out: std.ArrayList(u8) = .empty;
    var pos: usize = 0;
    // Each pass moves pos forward, so code.len + 1 passes reach the end.
    for (0..code.len + 1) |_| {
        const found = find_command(code, pos) orelse break;
        var text: ?[]const u8 = null;
        var after: usize = 0;
        if (found.end < code.len and (code[found.end] == '"' or code[found.end] == '\'')) {
            text, after = try scan_string(arena, code, found.end);
        } else if (long_open(code, found.end)) |open| {
            const close = try std.mem.concat(arena, u8, &.{ "]", open.equals, "]" });
            if (std.mem.findPos(u8, code, open.end, close)) |close_start| {
                text = code[open.end..close_start];
                after = close_start + close.len;
            } else {
                text = code[open.end..];
                after = code.len + 1;
            }
        }
        if (text) |command| {
            try commands.append(arena, command);
            try out.appendSlice(arena, code[pos..found.start]);
            try out.print(arena, "command=<CMD{d}>", .{commands.items.len});
            pos = after;
        } else {
            try out.appendSlice(arena, code[pos..found.end]);
            pos = found.end;
        }
    }
    if (pos < code.len) try out.appendSlice(arena, code[pos..]);
    return .{ .code = out.items, .commands = commands.items };
}

/// Lua's `string.format("%q", text)`.
fn lua_quote(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '"');
    for (text, 0..) |c, i| {
        if (c == '"' or c == '\\' or c == '\n') {
            try out.append(arena, '\\');
            try out.append(arena, c);
        } else if (c < 0x20 or c == 0x7f) {
            const digit_next = i + 1 < text.len and std.ascii.isDigit(text[i + 1]);
            if (digit_next) {
                try out.print(arena, "\\{d:0>3}", .{c});
            } else {
                try out.print(arena, "\\{d}", .{c});
            }
        } else {
            try out.append(arena, c);
        }
    }
    try out.append(arena, '"');
    return out.items;
}

/// A JSON value as text, object keys sorted by their bytes as the script library's
/// json.encode does.
fn write_json(arena: std.mem.Allocator, out: *std.ArrayList(u8), v: std.json.Value) !void {
    switch (v) {
        .object => |object| {
            const keys = try arena.dupe([]const u8, object.keys());
            std.mem.sort([]const u8, keys, {}, common.less);
            try out.append(arena, '{');
            for (keys, 0..) |key, i| {
                if (i > 0) try out.append(arena, ',');
                try out.print(arena, "{f}:", .{std.json.fmt(key, .{})});
                try write_json(arena, out, object.get(key).?);
            }
            try out.append(arena, '}');
        },
        .array => |array| {
            try out.append(arena, '[');
            for (array.items, 0..) |item, i| {
                if (i > 0) try out.append(arena, ',');
                try write_json(arena, out, item);
            }
            try out.append(arena, ']');
        },
        else => try out.print(arena, "{f}", .{std.json.fmt(v, .{})}),
    }
}

fn json_text(arena: std.mem.Allocator, v: std.json.Value) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try write_json(arena, &out, v);
    return out.items;
}

fn field(v: std.json.Value, name: []const u8) ?std.json.Value {
    return switch (v) {
        .object => |object| object.get(name),
        else => null,
    };
}

/// The code text of one tool call.
fn call_code(arena: std.mem.Allocator, call: std.json.Value) ![]const u8 {
    const args: std.json.Value = if (field(call, "arguments")) |a| switch (a) {
        .object, .array => a,
        else => .{ .array = .init(arena) },
    } else .{ .array = .init(arena) };
    const name: []const u8 = if (field(call, "name")) |n| switch (n) {
        .string => |s| s,
        else => "nil",
    } else "nil";
    switch (std.meta.stringToEnum(CallKind, name) orelse .other) {
        .codemode => {
            const code = field(args, "code") orelse return "";
            return if (code == .string) code.string else "";
        },
        .bash => {
            const text: []const u8 = if (field(args, "command")) |command| switch (command) {
                .string => |s| s,
                .null => "",
                .bool => |b| if (b) "true" else "",
                else => try json_text(arena, command),
            } else "";
            return std.mem.concat(arena, u8, &.{
                "tools.bash{command=", try lua_quote(arena, text), "}",
            });
        },
        .other => return std.mem.concat(arena, u8, &.{
            "tools.", name, "{", try json_text(arena, args), "}",
        }),
    }
}

/// The statements of code: its lines without comments, where a line with an open bracket
/// takes the next lines up to the closing one.
fn statements(arena: std.mem.Allocator, code: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var buffer: std.ArrayList(u8) = .empty;
    var depth: i64 = 0;
    var lines = std.mem.splitScalar(u8, code, '\n');
    while (lines.next()) |raw| {
        const line = trim(raw[0 .. std.mem.find(u8, raw, "--") orelse raw.len]);
        if (line.len == 0) continue;
        if (buffer.items.len > 0) try buffer.append(arena, ' ');
        try buffer.appendSlice(arena, line);
        for (line) |c| switch (c) {
            '{', '(' => depth += 1,
            '}', ')' => depth -= 1,
            else => {},
        };
        if (depth <= 0) {
            try out.append(arena, try arena.dupe(u8, buffer.items));
            buffer.clearRetainingCapacity();
            depth = 0;
        }
    }
    if (buffer.items.len > 0) try out.append(arena, buffer.items);
    return out.items;
}

/// Replaces each mark `PREFIXn>` by values[n - 1]; a mark with no value stays.
fn replace_marks(
    arena: std.mem.Allocator,
    text: []const u8,
    prefix: []const u8,
    values: []const []const u8,
) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var pos: usize = 0;
    while (next_mark(text, pos, prefix)) |mark| {
        try out.appendSlice(arena, text[pos..mark.start]);
        if (mark.index >= 1 and mark.index <= values.len) {
            try out.appendSlice(arena, values[mark.index - 1]);
        } else {
            try out.appendSlice(arena, text[mark.start..mark.end]);
        }
        pos = mark.end;
    }
    try out.appendSlice(arena, text[pos..]);
    return out.items;
}

/// The code with each closed long string as `<STRn>` (the string goes to strings) and each
/// ';' as a newline.
fn hide_strings(
    arena: std.mem.Allocator,
    code: []const u8,
    strings: *std.ArrayList([]const u8),
) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < code.len) {
        if (long_open(code, i)) |open| {
            const close = try std.mem.concat(arena, u8, &.{ "]", open.equals, "]" });
            if (std.mem.findPos(u8, code, open.end, close)) |close_start| {
                const end = close_start + close.len;
                try strings.append(arena, code[i..end]);
                try out.print(arena, "<STR{d}>", .{strings.items.len});
                i = end;
                continue;
            }
        }
        try out.append(arena, if (code[i] == ';') '\n' else code[i]);
        i += 1;
    }
    return out.items;
}

const Seen = std.StringHashMapUnmanaged(void);

/// The category of an assistant turn, or null. Adds its statements to seen.
fn turn_category(
    arena: std.mem.Allocator,
    calls: []const std.json.Value,
    green: bool,
    seen: *Seen,
) !?Category {
    var best: ?Category = null;
    var all = true;
    var fresh = false;
    var repeats: u32 = 0;
    var keys: std.ArrayList([]const u8) = .empty;
    for (calls) |call| {
        const extracted = try extract_commands(arena, try call_code(arena, call));
        var strings: std.ArrayList([]const u8) = .empty;
        const code = try hide_strings(arena, extracted.code, &strings);
        for (try statements(arena, code)) |line| {
            const with_commands = try replace_marks(arena, line, "<CMD", extracted.commands);
            const key = try collapse(
                arena,
                try replace_marks(arena, with_commands, "<STR", strings.items),
            );
            try keys.append(arena, key);
            if (is_effect(line)) {
                var c = try line_category(arena, line, extracted.commands, green);
                if (c == null and seen.contains(key)) {
                    c = .repeat;
                    repeats += 1;
                }
                if (c == null) all = false;
                best = better(best, c);
            } else if (!seen.contains(key)) {
                fresh = true;
            }
        }
    }
    for (keys.items) |key| try seen.put(arena, key, {});
    // A repeated line with new input (a new statement elsewhere in the turn) is no repeat.
    if (repeats > 0 and fresh) return null;
    if (all) return best;
    return null;
}

/// The text of a tool result: a string, or the texts of its parts joined by newlines.
fn result_text(arena: std.mem.Allocator, content: std.json.Value) ![]const u8 {
    switch (content) {
        .string => |s| return s,
        .array => |array| {
            var out: std.ArrayList(u8) = .empty;
            var first = true;
            for (array.items) |part| {
                const text = field(part, "text") orelse continue;
                if (text != .string) continue;
                if (!first) try out.append(arena, '\n');
                first = false;
                try out.appendSlice(arena, text.string);
            }
            return out.items;
        },
        else => return "",
    }
}

/// The index after `exit[ =:]*` at text[at..].
fn exit_prefix(text: []const u8, at: usize) usize {
    var i = at + "exit".len;
    while (i < text.len and (text[i] == ' ' or text[i] == '=' or text[i] == ':')) i += 1;
    return i;
}

/// GREEN on lower-case text.
fn green_line(text: []const u8) bool {
    var from: usize = 0;
    while (std.mem.findPos(u8, text, from, "exit")) |at| : (from = at + 1) {
        const i = exit_prefix(text, at);
        if (i < text.len and text[i] == '0') {
            if (i + 1 == text.len or !std.ascii.isDigit(text[i + 1])) return true;
        }
    }
    from = 0;
    while (std.mem.findPos(u8, text, from, " passed")) |at| : (from = at + 1) {
        if (at > 0 and std.ascii.isDigit(text[at - 1])) return true;
    }
    return has_word(text, "green");
}

/// RED on lower-case text.
fn red_line(text: []const u8) bool {
    var from: usize = 0;
    while (std.mem.findPos(u8, text, from, "exit")) |at| : (from = at + 1) {
        const i = exit_prefix(text, at);
        if (i < text.len and text[i] >= '1' and text[i] <= '9') return true;
    }
    from = 0;
    while (std.mem.findPos(u8, text, from, " failed")) |at| : (from = at + 1) {
        // A run of digits before " failed" with a nonzero digit in it.
        var i = at;
        while (i > 0 and std.ascii.isDigit(text[i - 1])) {
            i -= 1;
            if (text[i] != '0') return true;
        }
    }
    return has_word(text, "fail") or has_word(text, "error");
}

fn is_green(arena: std.mem.Allocator, texts: []const []const u8, failed: bool) !bool {
    if (failed or texts.len == 0) return false;
    const text = try std.ascii.allocLowerString(arena, try std.mem.join(arena, "\n", texts));
    return green_line(text) and !red_line(text);
}

const Tokens = struct { turns: i64 = 0, context: i64 = 0, output: i64 = 0 };

/// One sequence of counted turns: a range of `Totals.counted`.
const Sequence = struct { first: u32, count: u32, context: i64 = 0, output: i64 = 0 };

const Turn = struct { n: i64, category: Category };

const Totals = struct {
    messages: i64 = 0,
    turns: i64 = 0,
    tool_turns: i64 = 0,
    context: i64 = 0,
    output: i64 = 0,
    categories: [CATEGORY_COUNT]Tokens = @splat(.{}),
    sequences: std.ArrayList(Sequence) = .empty,
    counted: std.ArrayList(Turn) = .empty,

    fn add(sum: *Totals, t: *const Totals) void {
        sum.messages += t.messages;
        sum.turns += t.turns;
        sum.tool_turns += t.tool_turns;
        sum.context += t.context;
        sum.output += t.output;
        for (&sum.categories, t.categories) |*s, c| {
            s.turns += c.turns;
            s.context += c.context;
            s.output += c.output;
        }
    }
};

/// A number column: an integer, a float cut to an integer, or 0 for other values.
fn column_number(statement: sqlite.Statement, index: u32) i64 {
    return switch (statement.column_type(index)) {
        .integer => statement.column_int(index),
        .float => blk: {
            const f = statement.column_float(index);
            if (!(@abs(f) < 9.0e18)) break :blk 0;
            break :blk @intFromFloat(f);
        },
        .text, .blob, .null => 0,
    };
}

fn parse_json(arena: std.mem.Allocator, text: []const u8) ?std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{
        .duplicate_field_behavior = .use_last,
    }) catch null;
}

/// The tool calls of an assistant message's content.
fn tool_calls(arena: std.mem.Allocator, content: ?std.json.Value) ![]const std.json.Value {
    var calls: std.ArrayList(std.json.Value) = .empty;
    const parts = content orelse return calls.items;
    if (parts != .array) return calls.items;
    for (parts.array.items) |part| {
        const kind = field(part, "type") orelse continue;
        if (kind == .string and std.mem.eql(u8, kind.string, "toolCall")) {
            try calls.append(arena, part);
        }
    }
    return calls.items;
}

/// The measure of one session.db, or null with the failure text in why.
fn measure(arena: std.mem.Allocator, file: []const u8, why: *[]const u8) !?Totals {
    const file_z = try arena.dupeSentinel(u8, file, 0);
    var db = sqlite.Db.open(file_z, .read_only) catch |err| {
        why.* = try arena.print("{s}: {t}", .{ file, err });
        return null;
    };
    defer db.close();
    var statement = db.prepare(SQL) catch |err| {
        why.* = try arena.print("{s}: {s} ({t})", .{ file, db.error_message(), err });
        return null;
    };
    defer statement.finalize();

    var t: Totals = .{};
    var seen: Seen = .empty;
    var current: ?usize = null;
    var results: std.ArrayList([]const u8) = .empty;
    var result_error = false;
    var rows: u32 = 0;
    while (statement.step() catch |err| {
        why.* = try arena.print("{s}: {s} ({t})", .{ file, db.error_message(), err });
        return null;
    }) {
        if (rows >= ROWS_MAX) {
            why.* = try arena.print("{s}: more than {d} rows", .{ file, ROWS_MAX });
            return null;
        }
        rows += 1;
        t.messages += 1;
        const n = statement.column_int(0);
        const role: Role = if (statement.column_type(1) == .text)
            ROLES.get(statement.column_text(1)) orelse .other
        else
            .other;
        const content_text: ?[]const u8 = if (statement.column_type(6) == .null)
            null
        else
            try arena.dupe(u8, statement.column_text(6));
        switch (role) {
            .assistant => {
                const context = column_number(statement, 2) + column_number(statement, 4) +
                    column_number(statement, 5);
                const output = column_number(statement, 3);
                t.turns += 1;
                t.context += context;
                t.output += output;
                const calls = try tool_calls(arena, parse_json(arena, content_text orelse "[]"));
                var category: ?Category = null;
                if (calls.len > 0) {
                    t.tool_turns += 1;
                    const green = try is_green(arena, results.items, result_error);
                    category = try turn_category(arena, calls, green, &seen);
                }
                if (category) |c| {
                    const tokens = &t.categories[@backingInt(c)];
                    tokens.turns += 1;
                    tokens.context += context;
                    tokens.output += output;
                    if (current == null) {
                        try t.sequences.append(arena, .{
                            .first = @intCast(t.counted.items.len),
                            .count = 0,
                        });
                        current = t.sequences.items.len - 1;
                    }
                    const s = &t.sequences.items[current.?];
                    try t.counted.append(arena, .{ .n = n, .category = c });
                    s.count += 1;
                    s.context += context;
                    s.output += output;
                } else {
                    current = null;
                }
                results.clearRetainingCapacity();
                result_error = false;
            },
            .tool_result => {
                // A text that is no JSON, JSON null or false counts as the raw column text.
                const raw = content_text orelse "";
                const text: []const u8 = if (parse_json(arena, raw)) |decoded| switch (decoded) {
                    .null => raw,
                    .bool => |b| if (b) "" else raw,
                    else => try result_text(arena, decoded),
                } else raw;
                try results.append(arena, text);
                const failed = switch (statement.column_type(7)) {
                    .integer => statement.column_int(7) == 1,
                    .float => statement.column_float(7) == 1.0,
                    else => false,
                };
                if (failed) result_error = true;
            },
            .other => {
                current = null;
                results.clearRetainingCapacity();
                result_error = false;
            },
        }
    }
    return t;
}

fn share(part: i64, whole: i64) f64 {
    if (whole == 0) return 0;
    return 100.0 * @as(f64, @floatFromInt(part)) / @as(f64, @floatFromInt(whole));
}

/// A number as text with no sign for a positive value: Zig adds `+` to a signed number that
/// has a width, and Lua's %d does not.
fn number(buffer: *[24]u8, value: i64) []const u8 {
    return std.mem.print(buffer, "{d}", .{value}) catch unreachable;
}

fn print_row(out: *Io.Writer, name: []const u8, c: Tokens, t: *const Totals) !void {
    var turns: [24]u8 = undefined;
    var context: [24]u8 = undefined;
    var output: [24]u8 = undefined;
    try out.print("  {s:<9} {s:>6} {s:>10} {d:>5.1}% {s:>8} {d:>5.1}%\n", .{
        name,
        number(&turns, c.turns),
        number(&context, c.context),
        share(c.context, t.context),
        number(&output, c.output),
        share(c.output, t.output),
    });
}

fn print_table(out: *Io.Writer, t: *const Totals) !void {
    try out.writeAll("  category    turns    context  share   output  share\n");
    var all: Tokens = .{};
    for (std.enums.values(Category)) |category| {
        const c = t.categories[@backingInt(category)];
        all.turns += c.turns;
        all.context += c.context;
        all.output += c.output;
        try print_row(out, @tagName(category), c, t);
    }
    try print_row(out, "all", all, t);
}

fn sequence_less(t: *const Totals, a: Sequence, b: Sequence) bool {
    if (a.context != b.context) return a.context > b.context;
    return t.counted.items[a.first].n < t.counted.items[b.first].n;
}

fn print_session(
    arena: std.mem.Allocator,
    out: *Io.Writer,
    file: []const u8,
    t: *const Totals,
) !void {
    try out.print("session {s}\n", .{file});
    try out.print("  messages {d}, assistant turns {d} ({d} with tool calls)," ++
        " context tokens {d}, output tokens {d}\n", .{
        t.messages, t.turns, t.tool_turns, t.context, t.output,
    });
    try print_table(out, t);
    const sorted = try arena.dupe(Sequence, t.sequences.items);
    std.mem.sort(Sequence, sorted, t, sequence_less);
    const shown = @min(sorted.len, SEQUENCES_SHOWN);
    try out.print("  sequences {d}; top {d} by context (message number and category):\n", .{
        sorted.len, shown,
    });
    for (sorted[0..shown], 1..) |s, i| {
        try out.print("  {d:>2}. context {d} ({d:.1}%), output {d}, turns {d}: ", .{
            @as(u32, @intCast(i)), s.context, share(s.context, t.context), s.output, s.count,
        });
        for (t.counted.items[s.first..][0..s.count], 0..) |turn, k| {
            if (k > 0) try out.writeAll(", ");
            try out.print("{d} {t}", .{ turn.n, turn.category });
        }
        try out.writeAll("\n");
    }
}

/// The run on the files: the exit code (0; 1 on a failed file; 2 on a usage error).
fn run(arena: std.mem.Allocator, files: []const []const u8, output: common.Output) !u8 {
    if (files.len < 1) {
        try output.print_err(USAGE ++ "\n", .{});
        return 2;
    }
    const out = output.out;
    try out.writeAll("rules:\n");
    for (RULES) |rule| try out.print("  {s:<7} {s}\n", .{ rule[0], rule[1] });
    var sum: Totals = .{};
    for (files) |file| {
        var why: []const u8 = "";
        const t = try measure(arena, file, &why) orelse {
            try output.print_err("net_measure: {s}\n", .{why});
            return 1;
        };
        try print_session(arena, out, file, &t);
        sum.add(&t);
    }
    if (files.len > 1) {
        try out.print("all {d} files: messages {d}, assistant turns {d}, context tokens {d}," ++
            " output tokens {d}\n", .{
            files.len, sum.messages, sum.turns, sum.context, sum.output,
        });
        try print_table(out, &sum);
    }
    try out.flush();
    return 0;
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var out_buffer: [16 << 10]u8 = undefined;
    var err_buffer: [4096]u8 = undefined;
    var out_file = Io.File.stdout().writer(io, &out_buffer);
    var err_file = Io.File.stderr().writer(io, &err_buffer);
    const output: common.Output = .{ .out = &out_file.interface, .err = &err_file.interface };
    const files = try arena.alloc([]const u8, args.len - 1);
    for (files, args[1..]) |*file, arg| file.* = arg;
    return run(arena, files, output);
}

/// The output with the spaces of each line collapsed, as the checks below compare it.
fn collapse_lines(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try out.append(arena, '\n');
        first = false;
        var i: usize = 0;
        while (i < line.len) {
            if (is_space(line[i])) {
                try out.append(arena, ' ');
                i = skip_space(line, i);
            } else {
                try out.append(arena, line[i]);
                i += 1;
            }
        }
    }
    return out.items;
}

fn expect_has(text: []const u8, want: []const u8) !void {
    if (std.mem.find(u8, text, want) == null) {
        std.debug.print("missing: {s}\n--- output:\n{s}\n", .{ want, text });
        return error.TestExpectedText;
    }
}

const Captured = struct { code: u8, out: []const u8, err: []const u8 };

fn run_captured(arena: std.mem.Allocator, files: []const []const u8) !Captured {
    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    const code = try run(arena, files, .{ .out = &out.writer, .err = &err.writer });
    return .{ .code = code, .out = out.written(), .err = err.written() };
}

test "net measure counts the deterministic turns of a session" {
    // no reference test: build tool moved from tools/net_measure.lua and
    // tools/net_measure_test.lua; proof: net_measure-lua.txt vs net_measure-zig.txt
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const db_path = try std.mem.concat(arena, u8, &.{
        ".zig-cache/tmp/", &tmp.sub_path, "/session.db",
    });
    {
        var db = try sqlite.Db.open(try arena.dupeSentinel(u8, db_path, 0), .read_write_create);
        defer db.close();
        const fixture = @embedFile("net_measure_test.sql");
        try db.exec(try arena.dupeSentinel(u8, fixture, 0));
    }

    const one = try run_captured(arena, &.{db_path});
    try std.testing.expectEqual(0, one.code);
    var out = try collapse_lines(arena, one.out);
    // the rules print
    try expect_has(out, " merge a bash part 'git merge --ff-only' when");
    try expect_has(out, " wait wait{, wait_for{ or job=");
    // the session totals: context 10+25+40+50+60+70+80+90+100+110 + 5*5 = 660;
    // output 1+2+...+10 + 5 = 60
    try expect_has(out, " messages 32, assistant turns 15 (14 with tool calls)," ++
        " context tokens 660, output tokens 60");
    // the categories, with the negative cases left out
    try expect_has(out, "\n merge 1 60 9.1% 5 8.3%\n"); // 10; not 17 (red result)
    try expect_has(out, "\n wait 2 140 21.2% 12 20.0%\n"); // 6 and 19
    try expect_has(out, "\n log 1 50 7.6% 4 6.7%\n"); // 8
    try expect_has(out, "\n status 1 5 0.8% 1 1.7%\n"); // 31; 19 takes wait first
    try expect_has(out, "\n repeat 1 70 10.6% 6 10.0%\n"); // 13; not 25 and 29
    try expect_has(out, "\n all 6 325 49.2% 28 46.7%\n"); // not 2, 4, 15, 17, 21, 23, 25, 27, 29
    // the sequences end at a user message and sort by context
    try expect_has(out, " sequences 4; top 4 by context");
    try expect_has(out, " 1. context 150 (22.7%), output 12, turns 3: 6 wait, 8 log, 10 merge\n");
    try expect_has(out, " 2. context 100 (15.2%), output 9, turns 1: 19 wait\n");
    try expect_has(out, " 3. context 70 (10.6%), output 6, turns 1: 13 repeat\n");
    try expect_has(out, " 4. context 5 (0.8%), output 1, turns 1: 31 status");

    // two files add up
    const two = try run_captured(arena, &.{ db_path, db_path });
    try std.testing.expectEqual(0, two.code);
    out = try collapse_lines(arena, two.out);
    try expect_has(out, "all 2 files: messages 64, assistant turns 30, context tokens 1320," ++
        " output tokens 120");
    try expect_has(out, "\n all 12 650 49.2% 56 46.7%");

    // no argument gives the usage; a missing file fails
    const none = try run_captured(arena, &.{});
    try std.testing.expectEqual(2, none.code);
    try expect_has(none.err, "usage: zig build net_measure");
    const missing_path = try std.mem.concat(arena, u8, &.{
        ".zig-cache/tmp/", &tmp.sub_path, "/no.db",
    });
    const missing = try run_captured(arena, &.{missing_path});
    try std.testing.expectEqual(1, missing.code);
    try expect_has(missing.err, "net_measure: ");
}
