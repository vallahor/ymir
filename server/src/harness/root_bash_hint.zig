//! Suggest the equivalent read-only path tool for the first eligible shell command.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

/// Resolve one dequoted path word against live roots, without evaluating shell text.
/// A leading active shell expansion is passed through as written. Match its exact provenance
/// and validate the remaining path before returning NAME:REL. Return "" for no match.
/// The input word is borrowed for the call. The result may borrow it or use `arena`.
pub const Scope = struct {
    context: *const anyopaque,
    resolve: *const fn (*const anyopaque, Allocator, []const u8) Allocator.Error![]const u8,
};

const ROOT_TEXT = "If the shell command failed or you look into this library folder again: " ++
    "this call does the same by its root path NAME:REL and needs no shell or absolute path. " ++
    "It only reads.";
const COMMAND_BYTES_MAX = 8 * 1024;
const WORDS_MAX = 128;

const Tool = enum { grep, egrep, fgrep, rg, find, ls, cat };
const Mode = enum { basic, extended, perl, fixed };
const Search = struct {
    pattern: []const u8,
    glob: []const u8,
    ignore_case: bool,
    literal: bool,
};
const Form = union(enum) {
    grep: Search,
    find: []const u8,
    ls,
    read,
};

/// The Root explanation and exact Lua call, or "" when no supported command maps to a root.
/// This parses a bounded list of simple commands. It neither runs Bash nor expands its words.
pub fn hint(arena: Allocator, command: []const u8, scope: Scope) Allocator.Error![]const u8 {
    if (command.len > COMMAND_BYTES_MAX or has_any(command, "\x00")) return "";
    var bytes: [COMMAND_BYTES_MAX]u8 = undefined;
    var words: [WORDS_MAX]Word = undefined;
    var remaining = command;
    while (remaining.len != 0) {
        const segment = scan(&remaining, &bytes, &words) orelse return "";
        if (segment.len < 2 or segment[0].dynamic) continue;
        const exe = std.fs.path.basenamePosix(segment[0].text);
        const tool = std.meta.stringToEnum(Tool, exe) orelse continue;
        const call = switch (tool) {
            .grep, .egrep, .fgrep, .rg => try grep_form(arena, scope, tool, segment[1..]),
            .find, .ls, .cat => try path_form(arena, scope, tool, segment[1..]),
        };
        if (call.len != 0) return call;
    }
    return "";
}

const Word = struct {
    text: []const u8,
    dynamic: bool = false,
    prefix_len: u32 = 0,

    fn path_word(word: Word, end: usize) ?[]const u8 {
        const path = word.text[0..end];
        if (path.len == 0 or has_any(path, "*?[")) return null;
        if (word.dynamic) {
            if (word.prefix_len == 0 or word.prefix_len > path.len) return null;
            if (word.prefix_len < path.len) {
                const separator = path[word.prefix_len];
                if (separator != '/' and separator != '\\') return null;
            }
        } else if (has_any(path, "$`") or std.mem.startsWith(u8, path, "~/")) {
            return null;
        }
        return path;
    }
};

/// Consume one simple command. `bytes` holds dequoted words and never grows under the slices.
/// An empty segment is skipped; null stops on syntax that cannot safely be split.
fn scan(line: *[]const u8, bytes: []u8, words: []Word) ?[]const Word {
    var offset: usize = 0;
    var count: usize = 0;
    var redirect = false;
    while (line.*.len != 0) {
        switch (line.*[0]) {
            ' ', '\t' => line.* = line.*[1..],
            '#' => line.* = line.*[std.mem.findAny(u8, line.*, "\r\n") orelse line.*.len ..],
            '(', ')' => return null,
            '<', '>', '&' => {
                const byte = line.*[0];
                const next = if (line.*.len > 1) line.*[1] else 0;
                if (byte == '&' and next != '>') {
                    line.* = line.*[1..];
                    break;
                }
                // Do not scan a here-document's body or process substitution as commands.
                if ((byte == '<' and next == '<') or next == '(') return null;
                redirect = true;
                line.* = line.*[if (next == '&' or next == '|') @as(usize, 2) else 1..];
            },
            ';', '|', '\r', '\n' => {
                const pipe_both = std.mem.startsWith(u8, line.*, "|&");
                line.* = line.*[if (pipe_both) @as(usize, 2) else 1..];
                break;
            },
            else => {
                if (count == words.len) return null;
                const word = scan_word(line, bytes[offset..]) orelse return null;
                offset += word.text.len;
                words[count] = word;
                count += 1;
            },
        }
    }
    return words[0..if (redirect) 0 else count];
}

fn scan_word(line: *[]const u8, bytes: []u8) ?Word {
    const input = line.*;
    var quote: u8 = 0;
    var index: usize = 0;
    var size: usize = 0;
    var word: Word = .{ .text = "" };
    while (index < input.len) {
        const byte = input[index];
        const next = if (index + 1 < input.len) input[index + 1] else 0;
        if (quote == 0 and std.mem.findScalar(u8, " \t;|&\r\n<>()", byte) != null) break;
        if (quote != 0 and byte == quote) {
            quote = 0;
        } else if (quote == 0 and (byte == '\'' or byte == '"')) {
            quote = byte;
        } else if (byte == '\\' and quote != '\'' and
            (quote == 0 or std.mem.findScalar(u8, "$`\"\\\n", next) != null))
        {
            if (next == 0) return null;
            if (next != '\n') {
                bytes[size] = next;
                size += 1;
            }
            index += 1;
        } else if (quote != '\'' and (byte == '$' or byte == '`')) {
            const len = expansion_len(input[index..]) orelse return null;
            if (len != 0) {
                word.prefix_len = if (size == 0 and !word.dynamic) @intCast(len) else 0;
                word.dynamic = true;
                @memcpy(bytes[size..][0..len], input[index..][0..len]);
                size += len;
                index += len;
                continue;
            }
            bytes[size] = byte;
            size += 1;
        } else {
            if (index == 0 and quote == 0 and byte == '~' and next == '/') {
                word.dynamic = true;
                word.prefix_len = 1;
            }
            bytes[size] = byte;
            size += 1;
        }
        index += 1;
    }
    if (quote != 0) return null;
    line.* = input[index..];
    word.text = bytes[0..size];
    return word;
}

/// The size of one expansion as written; 0 for a literal dollar, null if not bounded.
fn expansion_len(input: []const u8) ?usize {
    if (input[0] == '`') return delimited_end(input, 1, '`');
    if (input.len < 2) return 0;
    switch (input[1]) {
        '(' => return delimited_end(input, 2, ')'),
        '{' => return delimited_end(input, 2, '}'),
        // ANSI-C and locale quoting are not ordinary quoted words.
        '\'', '"' => return null,
        'a'...'z', 'A'...'Z', '_' => {
            var end: usize = 2;
            while (end < input.len and (std.ascii.isAlphanumeric(input[end]) or
                input[end] == '_')) : (end += 1)
            {}
            return end;
        },
        '0'...'9', '@', '*', '#', '?', '-', '$', '!' => return 2,
        else => return 0,
    }
}

fn delimited_end(input: []const u8, start: usize, close: u8) ?usize {
    var depth: u32 = 1;
    var quote: u8 = 0;
    var index = start;
    while (index < input.len) : (index += 1) {
        const byte = input[index];
        if (byte == '\\' and quote != '\'') {
            if (index + 1 == input.len) return null;
            index += 1;
        } else if (close == '`') {
            if (byte == close) return index + 1;
        } else if (quote != 0) {
            if (byte == quote) quote = 0;
        } else if (byte == close) {
            depth -= 1;
            if (depth == 0) return index + 1;
        } else if (close == ')' and std.mem.findScalar(u8, "#<>\r\n", byte) != null) {
            // Comments and redirection can conceal a delimiter or start a here-document.
            return null;
        } else if ((close == ')' and byte == '(') or (close == '}' and byte == '{')) {
            depth += 1;
        } else if (byte == '\'' or byte == '"' or byte == '`') {
            quote = byte;
        }
    }
    return null;
}

const GrepOption = enum { pattern, glob, context, ignore_case, fixed, extended, perl, display };
const GREP_OPTIONS = std.StaticStringMap(GrepOption).initComptime(.{
    .{ "--regexp", .pattern },           .{ "--include", .glob },
    .{ "--glob", .glob },                .{ "--context", .context },
    .{ "--after-context", .context },    .{ "--before-context", .context },
    .{ "--ignore-case", .ignore_case },  .{ "--fixed-strings", .fixed },
    .{ "--extended-regexp", .extended }, .{ "--perl-regexp", .perl },
    .{ "--recursive", .display },        .{ "--line-number", .display },
    .{ "--with-filename", .display },    .{ "--no-filename", .display },
    .{ "--no-messages", .display },      .{ "--no-heading", .display },
    .{ "--color", .display },            .{ "--colour", .display },
});

fn short_option(byte: u8, rg: bool) ?GrepOption {
    return switch (byte) {
        'e' => .pattern,
        'g' => if (rg) .glob else null,
        'A', 'B', 'C' => .context,
        'i' => .ignore_case,
        'F' => .fixed,
        'E' => if (rg) null else .extended,
        'P' => if (rg) null else .perl,
        'n', 'H', 's' => .display,
        'r', 'R', 'I', 'h' => if (rg) null else .display,
        else => null,
    };
}

const GrepArgs = struct {
    mode: Mode,
    ignore_case: bool = false,
    pattern: ?[]const u8 = null,
    glob: []const u8 = "",
    path: ?Word = null,

    fn apply(args: *GrepArgs, option: GrepOption, value: []const u8, rg: bool) bool {
        switch (option) {
            .pattern => {
                if (args.pattern != null) return false;
                args.pattern = value;
            },
            .glob => {
                if (args.glob.len != 0) return false;
                args.glob = value;
            },
            .ignore_case => args.ignore_case = true,
            .fixed => args.mode = .fixed,
            .extended, .perl => {
                if (rg) return false;
                args.mode = if (option == .extended) .extended else .perl;
            },
            .context, .display => {},
        }
        return true;
    }
};

fn option_value(words: []const Word, index: *usize) ?[]const u8 {
    index.* += 1;
    if (index.* == words.len or words[index.*].dynamic) return null;
    return words[index.*].text;
}

fn takes_value(option: GrepOption) bool {
    return switch (option) {
        .pattern, .glob, .context => true,
        else => false,
    };
}

fn grep_args(tool: Tool, words: []const Word) ?GrepArgs {
    const rg = tool == .rg;
    var args: GrepArgs = .{ .mode = switch (tool) {
        .rg, .egrep => .extended,
        .fgrep => .fixed,
        else => .basic,
    } };
    var plain = false;
    var index: usize = 0;
    while (index < words.len) : (index += 1) {
        const word = words[index];
        const text = word.text;
        if (plain or text.len < 2 or text[0] != '-') {
            if (args.pattern == null) {
                if (word.dynamic) return null;
                args.pattern = text;
            } else {
                if (args.path != null) return null;
                args.path = word;
            }
        } else if (word.dynamic) {
            return null;
        } else if (std.mem.eql(u8, text, "--")) {
            plain = true;
        } else if (text[1] == '-') {
            const equal = std.mem.findScalar(u8, text, '=');
            const option = GREP_OPTIONS.get(text[0 .. equal orelse text.len]) orelse return null;
            const value = if (equal) |at| text[at + 1 ..] else if (takes_value(option))
                option_value(words, &index) orelse return null
            else
                "";
            if (!args.apply(option, value, rg)) return null;
        } else {
            for (text[1..], 2..) |byte, after| {
                const option = short_option(byte, rg) orelse return null;
                if (takes_value(option)) {
                    const value = if (after < text.len)
                        text[after..]
                    else
                        option_value(words, &index) orelse return null;
                    if (!args.apply(option, value, rg)) return null;
                    break;
                }
                if (!args.apply(option, "", rg)) return null;
            }
        }
    }
    return args;
}

fn grep_form(
    arena: Allocator,
    scope: Scope,
    tool: Tool,
    words: []const Word,
) Allocator.Error![]const u8 {
    const args = grep_args(tool, words) orelse return "";
    const pattern = args.pattern orelse return "";
    const word = args.path orelse return "";
    var end = word.text.len;
    var glob = args.glob;
    if (std.mem.findScalarLast(u8, word.text, '/')) |slash| {
        if (slash > 0 and slash >= word.prefix_len and has_any(word.text[slash + 1 ..], "*?[")) {
            if (glob.len != 0) return "";
            end = slash;
            glob = word.text[slash + 1 ..];
        }
    }
    const path = word.path_word(end) orelse return "";
    var buffer: [COMMAND_BYTES_MAX * 2]u8 = undefined;
    const regex = switch (args.mode) {
        .basic => basic_regex(pattern, &buffer) orelse return "",
        .extended, .perl => extended_regex(pattern) orelse return "",
        .fixed => pattern,
    };
    // Lua long strings strip an initial newline and normalize CR. The closing delimiter can
    // also start in the pattern if its last two bytes are `]=`.
    if (regex.len == 0 or regex[0] == '\n' or has_any(regex, "\r") or
        std.mem.find(u8, regex, "]=]") != null or std.mem.endsWith(u8, regex, "]=")) return "";
    return render(arena, scope, path, .{ .grep = .{
        .pattern = regex,
        .glob = glob,
        .ignore_case = args.ignore_case,
        .literal = args.mode == .fixed,
    } });
}

fn bracket_end(pattern: []const u8, start: usize) ?usize {
    var index = start + 1;
    if (index < pattern.len and pattern[index] == '^') index += 1;
    if (index < pattern.len and pattern[index] == ']') index += 1;
    while (index < pattern.len) : (index += 1) {
        if (pattern[index] == ']') return index + 1;
        if (std.mem.startsWith(u8, pattern[index..], "[:")) {
            const end = std.mem.find(u8, pattern[index + 2 ..], ":]") orelse return null;
            index += end + 3;
        }
    }
    return null;
}

fn basic_regex(pattern: []const u8, buffer: []u8) ?[]const u8 {
    var index: usize = 0;
    var size: usize = 0;
    while (index < pattern.len) : (index += 1) {
        const byte = pattern[index];
        switch (byte) {
            '\\' => {
                index += 1;
                if (index == pattern.len) return null;
                switch (pattern[index]) {
                    '|', '(', ')', '{', '}', '+', '?', '/' => {},
                    '.', '*', '[', ']', '^', '$', '\\' => {
                        buffer[size] = '\\';
                        size += 1;
                    },
                    else => return null,
                }
                buffer[size] = pattern[index];
                size += 1;
            },
            '|', '(', ')', '{', '}', '+', '?' => {
                buffer[size..][0..2].* = .{ '\\', byte };
                size += 2;
            },
            '[' => {
                const end = bracket_end(pattern, index) orelse return null;
                const bracket = pattern[index..end];
                if (has_any(bracket, "\\")) return null;
                @memcpy(buffer[size..][0..bracket.len], bracket);
                size += bracket.len;
                index = end - 1;
            },
            else => {
                buffer[size] = byte;
                size += 1;
            },
        }
    }
    return buffer[0..size];
}

fn extended_regex(pattern: []const u8) ?[]const u8 {
    var index: usize = 0;
    while (index < pattern.len) : (index += 1) {
        if (pattern[index] != '\\') continue;
        index += 1;
        if (index == pattern.len) return null;
        switch (pattern[index]) {
            '1'...'9', '<', '>' => return null,
            else => {},
        }
    }
    for ([_][]const u8{ "(?=", "(?!", "(?<=", "(?<!" }) |marker| {
        if (std.mem.find(u8, pattern, marker) != null) return null;
    }
    return pattern;
}

const FindOption = enum { @"-name", @"-type", @"-print" };

fn path_form(
    arena: Allocator,
    scope: Scope,
    tool: Tool,
    words: []const Word,
) Allocator.Error![]const u8 {
    var path: ?[]const u8 = null;
    var name: []const u8 = "";
    var index: usize = 0;
    while (index < words.len) : (index += 1) {
        const word = words[index];
        const text = word.text;
        if (text.len < 2 or text[0] != '-') {
            if (path != null) return "";
            path = word.path_word(text.len) orelse return "";
            continue;
        }
        if (word.dynamic) return "";
        switch (tool) {
            .find => switch (std.meta.stringToEnum(FindOption, text) orelse return "") {
                .@"-name" => {
                    if (name.len != 0) return "";
                    name = option_value(words, &index) orelse return "";
                },
                .@"-type" => {
                    const value = option_value(words, &index) orelse return "";
                    if (!std.mem.eql(u8, value, "f")) return "";
                },
                .@"-print" => {},
            },
            .ls => for (text[1..]) |flag| {
                if (std.mem.findScalar(u8, "laAhG1F", flag) == null) return "";
            },
            else => return "",
        }
    }
    const form: Form = switch (tool) {
        .find => .{ .find = if (name.len == 0) "*" else name },
        .ls => .ls,
        .cat => .read,
        else => unreachable,
    };
    return render(arena, scope, path orelse return "", form);
}

fn render(arena: Allocator, scope: Scope, path: []const u8, form: Form) Allocator.Error![]const u8 {
    const root = try scope.resolve(scope.context, arena, path);
    if (root.len == 0) return "";
    var out: Writer.Allocating = .init(arena);
    defer out.deinit();
    write_form(&out.writer, root, form) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn write_form(writer: *Writer, root: []const u8, form: Form) Writer.Error!void {
    try writer.writeAll(ROOT_TEXT ++ "\ntext(tools.");
    switch (form) {
        .grep => |search| try writer.print("grep{{pattern=[=[{s}]=], ", .{search.pattern}),
        .find => try writer.writeAll("find{"),
        .ls => try writer.writeAll("ls{"),
        .read => try writer.writeAll("read{"),
    }
    try writer.writeAll("path=");
    try quoted(writer, root);
    switch (form) {
        .grep => |search| {
            if (search.glob.len != 0) {
                try writer.writeAll(", glob=");
                try quoted(writer, search.glob);
            }
            if (search.ignore_case) try writer.writeAll(", ignoreCase=true");
            if (search.literal) try writer.writeAll(", literal=true");
        },
        .find => |name| {
            try writer.writeAll(", pattern=");
            try quoted(writer, name);
        },
        .ls, .read => {},
    }
    try writer.writeAll("})");
}

fn quoted(writer: *Writer, text: []const u8) Writer.Error!void {
    try writer.writeByte('"');
    for (text) |byte| switch (byte) {
        '"', '\\' => try writer.writeAll(&.{ '\\', byte }),
        '\n' => try writer.writeAll("\\n"),
        '\r' => try writer.writeAll("\\r"),
        '\t' => try writer.writeAll("\\t"),
        0...8, 11...12, 14...31, 127 => try writer.print("\\{d:0>3}", .{byte}),
        else => try writer.writeByte(byte),
    };
    try writer.writeByte('"');
}

fn has_any(text: []const u8, needles: []const u8) bool {
    return std.mem.findAny(u8, text, needles) != null;
}

const TEST_ROOTS = std.StaticStringMap([]const u8).initComptime(.{
    .{ "$(tool home)/lib/core/strings", "tc:core/strings" },
    .{ "$(tool home)/lib/core", "tc:core" },
    .{ "`tool home`/lib/core", "tc:core" },
    .{ "$MOD_CACHE/fmt", "mods:fmt" },
    .{ "${MOD_CACHE}", "mods:" },
    .{ "/sdk/pkg", "sdk:pkg" },
    .{ "~/sdk/pkg", "sdk:pkg" },
    .{ "/sdk/pkg/a h", "sdk:pkg/a h" },
    .{ "/sdk/pkg/a\"b", "sdk:pkg/a\"b" },
});

fn test_resolve(
    context: *const anyopaque,
    _: Allocator,
    word: []const u8,
) Allocator.Error![]const u8 {
    const roots: *const std.StaticStringMap([]const u8) = @ptrCast(@alignCast(context));
    return roots.get(word) orelse "";
}

const TEST_SCOPE: Scope = .{ .context = &TEST_ROOTS, .resolve = test_resolve };
const TEST_INTRO = "If the shell command failed or you look into this library folder again: " ++
    "this call does the same by its root path NAME:REL and needs no shell or absolute path. " ++
    "It only reads.\n";

test "root bash hint: exact reference call forms" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_]struct { command: []const u8, call: []const u8 }{
        .{
            .command = "grep -rn \"split_lines ::\" $(tool home)/lib/core/strings",
            .call = "text(tools.grep{pattern=[=[split_lines ::]=], path=\"tc:core/strings\"})",
        },
        .{
            .command = "cd x && rg -g '*.x' Println \"$MOD_CACHE/fmt\" | head -5",
            .call = "text(tools.grep{pattern=[=[Println]=], path=\"mods:fmt\", glob=\"*.x\"})",
        },
        .{
            .command = "grep -r -e Print ${MOD_CACHE}",
            .call = "text(tools.grep{pattern=[=[Print]=], path=\"mods:\"})",
        },
        .{
            .command = "grep -n 'clone_value\\|^Null' $(tool home)/lib/core/strings/*.x | head",
            .call = "text(tools.grep{pattern=[=[clone_value|^Null]=], " ++
                "path=\"tc:core/strings\", glob=\"*.x\"})",
        },
        .{
            .command = "grep -rn 'a+b(c)\\.d[[:alnum:]]' `tool home`/lib/core",
            .call = "text(tools.grep{pattern=[=[a\\+b\\(c\\)\\.d[[:alnum:]]]=], path=\"tc:core\"})",
        },
        .{
            .command = "grep -rniF 'a.b' \"$(tool home)/lib/core\"",
            .call = "text(tools.grep{pattern=[=[a.b]=], path=\"tc:core\", " ++
                "ignoreCase=true, literal=true})",
        },
        .{
            .command = "egrep --after-context=2 --regexp='a+|b$' /sdk/pkg",
            .call = "text(tools.grep{pattern=[=[a+|b$]=], path=\"sdk:pkg\"})",
        },
        .{
            .command = "fgrep -A3 -- -x /sdk/pkg",
            .call = "text(tools.grep{pattern=[=[-x]=], path=\"sdk:pkg\", literal=true})",
        },
        .{
            .command = "find /sdk/pkg -name '*.x' -type f -print",
            .call = "text(tools.find{path=\"sdk:pkg\", pattern=\"*.x\"})",
        },
        .{
            .command = "find /sdk/pkg",
            .call = "text(tools.find{path=\"sdk:pkg\", pattern=\"*\"})",
        },
        .{
            .command = "ls -la ~/sdk/pkg",
            .call = "text(tools.ls{path=\"sdk:pkg\"})",
        },
        .{
            .command = "ls -R /sdk/pkg; /bin/cat '/sdk/pkg/a h'\nfind /sdk/pkg",
            .call = "text(tools.read{path=\"sdk:pkg/a h\"})",
        },
        .{
            .command = "# ls /sdk/pkg; find /sdk/pkg\ncat /sdk/pkg/a\\\"b",
            .call = "text(tools.read{path=\"sdk:pkg/a\\\"b\"})",
        },
    };
    for (cases) |case| {
        errdefer std.debug.print("command: {s}\n", .{case.command});
        const expected = try std.mem.concat(arena.allocator(), u8, &.{ TEST_INTRO, case.call });
        const actual = try hint(arena.allocator(), case.command, TEST_SCOPE);
        try std.testing.expectEqualStrings(expected, actual);
    }
}

test "root bash hint: no exact read-only form" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_][]const u8{
        "grep -rn x src",
        "grep -rn x $MOD_CACHE_OTHER/fmt",
        "grep -rn x '$MOD_CACHE/fmt'",
        "grep -rn x \\$MOD_CACHE/fmt",
        "grep -rn x $(tool home)/other",
        "grep -rn x $MOD_CACHE/fmt/$OTHER",
        "grep -rn \"$PATTERN\" /sdk/pkg",
        "grep -rn '\\<split' /sdk/pkg",
        "grep -rn 'a\\w' /sdk/pkg",
        "grep -rE '(a)\\1' /sdk/pkg",
        "grep -P '(?=b)' /sdk/pkg",
        "grep -F 'a]=]b' /sdk/pkg",
        "grep -F 'a]=' /sdk/pkg",
        "grep -rw split /sdk/pkg",
        "grep -rv split /sdk/pkg",
        "grep -e x -e y /sdk/pkg",
        "grep -n x /sdk/*/s.x",
        "grep -rn x /sdk/pkg /sdk/pkg",
        "grep -rn --include='*.y' x /sdk/pkg/*.x",
        "grep '' /sdk/pkg",
        "ls /sdk/pkg/*.x",
        "ls '~/sdk/pkg'",
        "cat /sdk/pkg/*.x",
        "sed -n 1p /sdk/pkg",
        "find /sdk/pkg -maxdepth 1 -name '*.h'",
        "find /sdk/pkg -delete",
        "find /sdk/pkg -exec sh {} ;",
        "cat '/sdk/pkg/a h' >output",
        "echo >& cat '/sdk/pkg/a h'",
        "cat <<END\nls /sdk/pkg\nEND",
        "echo $(# )\nls /sdk/pkg\n)",
        "cat '/sdk/pkg/a h",
    };
    for (cases) |command| {
        errdefer std.debug.print("command: {s}\n", .{command});
        try std.testing.expectEqualStrings("", try hint(arena.allocator(), command, TEST_SCOPE));
    }
}

test "root bash hint: byte and word limits do not emit a partial call" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var long: [COMMAND_BYTES_MAX + 1]u8 = @splat(' ');
    const command = "ls /sdk/pkg;";
    @memcpy(long[0..command.len], command);
    try std.testing.expectEqualStrings("", try hint(arena.allocator(), &long, TEST_SCOPE));
    const count = WORDS_MAX + 1;
    var words: [count * 2 + command.len]u8 = undefined;
    for (0..count) |index| words[index * 2 ..][0..2].* = .{ 'x', ' ' };
    @memcpy(words[count * 2 ..], ";ls /sdk/pkg");
    try std.testing.expectEqualStrings("", try hint(arena.allocator(), &words, TEST_SCOPE));
}
