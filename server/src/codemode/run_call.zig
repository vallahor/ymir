//! The codemode call that does the work of one simple command that `run{}` refuses.
//!
//! A call is given only when each option of the command carries over; for every other form the
//! refusal names the helper.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const ShellCommand = @import("../policy/shell_redirect.zig").ShellCommand;
const run_dispatch = @import("run_dispatch.zig");
const FIND_DEPTH_MAX = run_dispatch.FIND_DEPTH_MAX;
const FIND_FLAGS = run_dispatch.FIND_FLAGS;
const FindTypeWord = run_dispatch.FindTypeWord;

/// The most lines that `read{tail=N}` gives.
const TAIL_LINES_MAX: u32 = 2000;
/// The longest `wait{seconds=N}`.
const WAIT_SECONDS_MAX: u32 = 120;

const Words = []const []const u8;

/// The words of a call. `folder` is where the command runs, "" for the project folder.
const Call = struct {
    arena: Allocator,
    folder: []const u8,
    out: std.ArrayList(u8) = .empty,

    fn add(call: *Call, text: []const u8) Allocator.Error!void {
        try call.out.appendSlice(call.arena, text);
    }

    fn number(call: *Call, name: []const u8, n: u32) Allocator.Error!void {
        try call.out.print(call.arena, ", {s}={d}", .{ name, n });
    }

    /// Text as a Lua string: raw when it has a backslash or a quote.
    fn string(call: *Call, text: []const u8) Allocator.Error!void {
        const special = for (text) |c| {
            if (c == '\\' or c == '"' or c < 0x20) break true;
        } else false;
        if (!special) return call.out.print(call.arena, "\"{s}\"", .{text});
        if (std.mem.find(u8, text, "]=r]") == null and std.mem.findAny(u8, text, "\r\n") == null) {
            return call.out.print(call.arena, "[=r[{s}]=r]", .{text});
        }
        try call.out.print(call.arena, "\"{f}\"", .{std.zig.fmtString(text)});
    }

    fn list(call: *Call, items: Words) Allocator.Error!void {
        try call.add("{");
        for (items, 0..) |item, i| {
            if (i > 0) try call.add(", ");
            try call.string(item);
        }
        try call.add("}");
    }

    fn paths(call: *Call, items: Words) Allocator.Error!void {
        assert(items.len > 0);
        const full = try call.arena.alloc([]const u8, items.len);
        for (items, full) |item, *path| {
            path.* = if (call.folder.len == 0 or std.fs.path.isAbsolute(item))
                item
            else if (std.mem.eql(u8, item, "."))
                call.folder
            else
                try std.fs.path.join(call.arena, &.{ call.folder, item });
        }
        try call.add("path=");
        if (full.len == 1) try call.string(full[0]) else try call.list(full);
    }
};

/// The call for `words`, or null when an option of the command has no form in the helper.
pub fn ready_call(
    arena: Allocator,
    words: Words,
    folder: []const u8,
) Allocator.Error!?[]const u8 {
    if (words.len == 0) return null;
    var call: Call = .{ .arena = arena, .folder = folder };
    const args = words[1..];
    const command = ShellCommand.parse(words[0]);
    const ready = switch (command) {
        .cat, .less, .more => try whole_files(&call, args),
        .head => try part_of_file(&call, args, .head),
        .tail => try part_of_file(&call, args, .tail),
        .sed => try line_range(&call, args),
        .wc => try file_sizes(&call, args),
        .grep, .egrep, .fgrep, .rg => try search(&call, args, command),
        .strings => try binary_text(&call, args),
        .ls => try list_folder(&call, args),
        .find => try find_files(&call, args),
        .stat => try stat_path(&call, args),
        .df => try disk_free(&call, args),
        .sleep => try wait(&call, args),
        .git => try git(&call, args),
        .curl => try fetch(&call, args),
        else => false,
    };
    return if (ready) call.out.items else null;
}

fn is_option(word: []const u8) bool {
    return word.len > 0 and word[0] == '-';
}

/// The words after options that are all letters of `known`; null at any other option.
fn operands(arena: Allocator, args: Words, known: []const u8) Allocator.Error!?Words {
    var out: std.ArrayList([]const u8) = .empty;
    for (args, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, "--")) {
            try out.appendSlice(arena, args[i + 1 ..]);
            break;
        }
        if (!is_option(arg)) {
            try out.append(arena, arg);
            continue;
        }
        if (arg.len == 1) return null;
        for (arg[1..]) |c| if (std.mem.findScalar(u8, known, c) == null) return null;
    }
    return out.items;
}

fn positive(text: []const u8) ?u32 {
    for (text) |c| if (!std.ascii.isDigit(c)) return null;
    const n = std.fmt.parseInt(u32, text, 10) catch return null;
    return if (n > 0) n else null;
}

fn whole_files(call: *Call, args: Words) Allocator.Error!bool {
    const files = try operands(call.arena, args, "nbu") orelse return false;
    if (files.len == 0) return false;
    try call.add("read{");
    try call.paths(files);
    try call.add("}");
    return true;
}

fn part_of_file(call: *Call, args: Words, end: enum { head, tail }) Allocator.Error!bool {
    var count: u32 = 10;
    var file: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!is_option(arg)) {
            if (file != null) return false;
            file = arg;
            continue;
        }
        var text = std.mem.cutPrefix(u8, arg, "--lines=") orelse
            std.mem.cutPrefix(u8, arg, "-n") orelse arg[1..];
        if (text.len == 0 or std.mem.eql(u8, arg, "--lines")) {
            i += 1;
            if (i == args.len) return false;
            text = args[i];
        }
        count = positive(text) orelse return false;
    }
    const path = file orelse return false;
    if (end == .tail and count > TAIL_LINES_MAX) return false;
    try call.add("read{");
    try call.paths(&.{path});
    switch (end) {
        .head => try call.out.print(call.arena, ", lines={{1, {d}}}}}", .{count}),
        .tail => try call.out.print(call.arena, ", tail={d}}}", .{count}),
    }
    return true;
}

/// `sed -n 'A,Bp' file` and `sed -n 'Ap' file`.
fn line_range(call: *Call, args: Words) Allocator.Error!bool {
    if (args.len != 3 or !std.mem.eql(u8, args[0], "-n") or is_option(args[2])) return false;
    const range = std.mem.cutSuffix(u8, args[1], "p") orelse return false;
    const first_text, const last_text = std.mem.cutScalar(u8, range, ',') orelse .{ range, range };
    const first = positive(first_text) orelse return false;
    const last = positive(last_text) orelse return false;
    if (last < first) return false;
    try call.add("read{");
    try call.paths(args[2..]);
    try call.out.print(call.arena, ", lines={{{d}, {d}}}}}", .{ first, last });
    return true;
}

fn file_sizes(call: *Call, args: Words) Allocator.Error!bool {
    const files = try operands(call.arena, args, "lc") orelse return false;
    if (files.len == 0) return false;
    try call.add("files{");
    try call.paths(files);
    try call.add("}:select{\"path\", \"lines\", \"bytes\"}");
    return true;
}

const Search = struct {
    pattern: ?[]const u8 = null,
    glob: ?[]const u8 = null,
    context: u32 = 0,
    syntax: enum { basic, extended, plain } = .extended,
    recursive: bool = false,
    ignore_case: bool = false,
    extract: bool = false,
    result: enum { rows, paths, counts } = .rows,
};

fn search(call: *Call, args: Words, command: ShellCommand) Allocator.Error!bool {
    const is_rg = command == .rg;
    var spec: Search = .{ .recursive = is_rg };
    if (command == .grep) spec.syntax = .basic;
    if (command == .fgrep) spec.syntax = .plain;
    var rest: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!is_option(arg)) {
            try rest.append(call.arena, arg);
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) {
            try rest.appendSlice(call.arena, args[i + 1 ..]);
            break;
        }
        if (std.mem.cutPrefix(u8, arg, if (is_rg) "--glob=" else "--include=")) |glob| {
            if (spec.glob != null) return false;
            spec.glob = glob;
            continue;
        }
        if (arg.len == 1 or arg[1] == '-') return false;
        for (arg[1..], 2..) |c, after| {
            switch (c) {
                'n', 'H' => continue,
                'r', 'R' => if (is_rg) return false else {
                    spec.recursive = true;
                    continue;
                },
                'h', 's' => if (is_rg) return false else continue,
                'E' => if (is_rg) return false else {
                    spec.syntax = .extended;
                    continue;
                },
                'F' => {
                    spec.syntax = .plain;
                    continue;
                },
                'i' => {
                    spec.ignore_case = true;
                    continue;
                },
                'o' => {
                    spec.extract = true;
                    continue;
                },
                'l' => {
                    spec.result = .paths;
                    continue;
                },
                'c' => {
                    spec.result = .counts;
                    continue;
                },
                'e', 'g', 'A', 'B', 'C' => {},
                else => return false,
            }
            // The value of the option is the rest of the word, or the next word.
            var text = arg[after..];
            if (text.len == 0) {
                i += 1;
                if (i == args.len) return false;
                text = args[i];
            }
            switch (c) {
                'e' => {
                    if (spec.pattern != null) return false;
                    spec.pattern = text;
                },
                'g' => {
                    if (!is_rg or spec.glob != null) return false;
                    spec.glob = text;
                },
                else => spec.context = @max(spec.context, positive(text) orelse return false),
            }
            break;
        }
    }
    var files = rest.items;
    if (spec.pattern == null and files.len > 0) {
        spec.pattern = files[0];
        files = files[1..];
    }
    const pattern = spec.pattern orelse return false;
    if (pattern.len == 0) return false;
    if (files.len == 0 and !spec.recursive) return false;

    try call.add("grep{pattern=");
    try call.string(switch (spec.syntax) {
        .basic => try basic_to_regex(call.arena, pattern) orelse return false,
        .extended, .plain => pattern,
    });
    if (files.len > 0 or call.folder.len > 0) {
        try call.add(", ");
        try call.paths(if (files.len > 0) files else &.{"."});
    }
    if (spec.glob) |glob| {
        try call.add(", glob=");
        try call.string(glob);
    }
    if (spec.syntax == .plain) try call.add(", regex=false");
    if (spec.ignore_case) try call.add(", icase=true");
    if (spec.extract) try call.add(", extract=true");
    if (spec.context > 0 and spec.result == .rows) try call.number("context", spec.context);
    try call.add(switch (spec.result) {
        .rows => "}",
        .paths => "}.paths",
        .counts => "}:agg(\"path\", {n=\"count\"})",
    });
    return true;
}

/// A pattern of plain `grep` as a regex: `+ ? | ( ) { }` are operators there only after a
/// backslash. Null for a back reference or a word edge (`\<`).
fn basic_to_regex(arena: Allocator, pattern: []const u8) Allocator.Error!?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var in_set = false;
    while (i < pattern.len) : (i += 1) {
        const c = pattern[i];
        if (in_set) {
            if (c == ']') in_set = false;
            try out.append(arena, c);
            continue;
        }
        switch (c) {
            '[' => {
                in_set = true;
                try out.append(arena, c);
            },
            '+', '?', '|', '(', ')', '{', '}' => try out.appendSlice(arena, &.{ '\\', c }),
            '\\' => {
                i += 1;
                if (i == pattern.len) return null;
                switch (pattern[i]) {
                    '+', '?', '|', '(', ')', '{', '}' => try out.append(arena, pattern[i]),
                    '1'...'9', '<', '>' => return null,
                    else => try out.appendSlice(arena, pattern[i - 1 ..][0..2]),
                }
            },
            else => try out.append(arena, c),
        }
    }
    return out.items;
}

fn binary_text(call: *Call, args: Words) Allocator.Error!bool {
    const files = try operands(call.arena, args, "a") orelse return false;
    if (files.len == 0) return false;
    try call.add("grep{pattern=\"[ -~]{4,}\", ");
    try call.paths(files);
    try call.add(", binary=true}");
    return true;
}

fn list_folder(call: *Call, args: Words) Allocator.Error!bool {
    const folders = try operands(call.arena, args, "laAh1FtrSGp") orelse return false;
    try call.add("files{");
    try call.paths(if (folders.len > 0) folders else &.{"."});
    try call.add(", depth=1}");
    return true;
}

/// Without a depth `files{}` gives only files, so a search that can find a folder has one.
fn find_files(call: *Call, args: Words) Allocator.Error!bool {
    var first_option: usize = 0;
    while (first_option < args.len and !is_option(args[first_option])) first_option += 1;
    const folders = args[0..first_option];
    const options = args[first_option..];
    if (options.len % 2 != 0) return false;
    var glob: ?[]const u8 = null;
    var depth: ?u32 = null;
    var kind: enum { any, file, dir } = .any;
    var i: usize = 0;
    while (i < options.len) : (i += 2) {
        const text = options[i + 1];
        switch (FIND_FLAGS.get(options[i]) orelse return false) {
            .name => {
                if (glob != null) return false;
                glob = text;
            },
            .maxdepth => depth = positive(text) orelse return false,
            .entry_type => {
                if (kind != .any) return false;
                kind = switch (std.meta.stringToEnum(FindTypeWord, text) orelse return false) {
                    .f => .file,
                    .d => .dir,
                };
            },
        }
    }
    try call.add("files{");
    try call.paths(if (folders.len > 0) folders else &.{"."});
    if (glob) |text| {
        try call.add(", glob=");
        try call.string(text);
    }
    if (depth orelse if (kind == .file) null else FIND_DEPTH_MAX) |n| try call.number("depth", n);
    try call.add("}");
    if (depth != null and kind == .file) try call.add(":where{kind=\"file\"}");
    if (kind == .dir) try call.add(":where{kind=\"dir\"}");
    return true;
}

/// `stat{}` gives the size, the time and the kind, so the format of the command is not needed.
fn stat_path(call: *Call, args: Words) Allocator.Error!bool {
    const has_format = args.len > 1 and
        (std.mem.eql(u8, args[0], "-f") or std.mem.eql(u8, args[0], "-c"));
    const files = try operands(call.arena, if (has_format) args[2..] else args, "x") orelse
        return false;
    if (files.len != 1) return false;
    try call.add("stat{");
    try call.paths(files);
    try call.add("}");
    return true;
}

fn disk_free(call: *Call, args: Words) Allocator.Error!bool {
    const folders = try operands(call.arena, args, "hHkm") orelse return false;
    if (folders.len > 1) return false;
    try call.add("disk_free{");
    if (folders.len > 0) try call.paths(folders);
    try call.add("}");
    return true;
}

fn wait(call: *Call, args: Words) Allocator.Error!bool {
    if (args.len != 1) return false;
    const seconds = positive(args[0]) orelse return false;
    if (seconds > WAIT_SECONDS_MAX) return false;
    try call.out.print(call.arena, "wait{{seconds={d}}}", .{seconds});
    return true;
}

fn git(call: *Call, args: Words) Allocator.Error!bool {
    if (args.len == 0 or is_option(args[0])) return false;
    try call.add("git{args=");
    try call.list(args);
    if (call.folder.len > 0) {
        try call.add(", dir=");
        try call.string(call.folder);
    }
    try call.add("}");
    return true;
}

fn fetch(call: *Call, args: Words) Allocator.Error!bool {
    const urls = try operands(call.arena, args, "sSLf") orelse return false;
    if (urls.len != 1 or !std.mem.startsWith(u8, urls[0], "https://")) return false;
    try call.add("http{url=");
    try call.string(urls[0]);
    try call.add("}");
    return true;
}

const testing = std.testing;

test "run call: a simple command has the call that does its work" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const Case = struct { []const u8, []const u8, ?[]const u8 };
    for ([_]Case{
        .{ "cat a b", "", "read{path={\"a\", \"b\"}}" },
        .{ "cat -v a", "", null },
        .{ "cat -", "", null },
        .{ "cat a", "sub", "read{path=\"sub/a\"}" },
        .{ "head -5 a", "", "read{path=\"a\", lines={1, 5}}" },
        .{ "tail -n 7 a", "", "read{path=\"a\", tail=7}" },
        .{ "tail -n +7 a", "", null },
        .{ "tail -f a", "", null },
        .{ "sed -n 3p a", "", "read{path=\"a\", lines={3, 3}}" },
        .{ "sed -n 1,$p a", "", null },
        .{ "wc -l a b", "", "files{path={\"a\", \"b\"}}:select{\"path\", \"lines\", \"bytes\"}" },
        .{ "grep x", "", null },
        .{ "grep -rn x", "sub", "grep{pattern=\"x\", path=\"sub\"}" },
        .{ "grep -v x a", "", null },
        .{ "grep -inC 2 x a", "", "grep{pattern=\"x\", path=\"a\", icase=true, context=2}" },
        .{ "grep -l f(x) a", "", "grep{pattern=[=r[f\\(x\\)]=r], path=\"a\"}.paths" },
        .{ "grep a\\|b a", "", "grep{pattern=\"a|b\", path=\"a\"}" },
        .{ "grep -E a+ a", "", "grep{pattern=\"a+\", path=\"a\"}" },
        .{ "rg -r x y", "", null },
        .{ "rg -l -g *.go x", "", "grep{pattern=\"x\", glob=\"*.go\"}.paths" },
        .{ "rg -c x", "", "grep{pattern=\"x\"}:agg(\"path\", {n=\"count\"})" },
        .{ "ls -la", "", "files{path=\".\", depth=1}" },
        .{ "ls -R", "", null },
        .{ "find src -name *.go -type f", "", "files{path=\"src\", glob=\"*.go\"}" },
        .{ "find src -delete", "", null },
        .{ "find -name x", "", "files{path=\".\", glob=\"x\", depth=128}" },
        .{ "find src", "", "files{path=\"src\", depth=128}" },
        .{ "find src -type d", "", "files{path=\"src\", depth=128}:where{kind=\"dir\"}" },
        .{ "find a -type f -maxdepth 2", "", "files{path=\"a\", depth=2}:where{kind=\"file\"}" },
        .{ "find src -type l", "", null },
        .{ "stat -c %s a", "", "stat{path=\"a\"}" },
        .{ "df -h", "", "disk_free{}" },
        .{ "sleep 3", "", "wait{seconds=3}" },
        .{ "git branch -a", "sub", "git{args={\"branch\", \"-a\"}, dir=\"sub\"}" },
        .{ "curl -X POST https://a.b", "", null },
        .{ "awk x a", "", null },
    }) |case| {
        const command, const folder, const want = case;
        errdefer std.debug.print("{s}\n", .{command});
        var words: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeScalar(u8, command, ' ');
        while (it.next()) |word| try words.append(arena, word);
        const got = try ready_call(arena, words.items, folder);
        if (want) |text| {
            try testing.expectEqualStrings(text, got orelse return error.NoCall);
        } else try testing.expectEqual(null, got);
    }
}
