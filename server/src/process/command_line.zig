//! Windows command lines. CreateProcessW takes one string, and the child splits it again with
//! the rules of the Microsoft C runtime (`CommandLineToArgvW`); see "Parsing C command-line
//! arguments" in the Microsoft C/C++ documentation. Building it here keeps the quoting exact
//! and lets the rules run in tests on every system.

const std = @import("std");

/// Appends one argument so that the C runtime reads it back unchanged.
pub fn append_argument(
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    argument: []const u8,
) error{OutOfMemory}!void {
    if (argument.len > 0 and std.mem.findAny(u8, argument, " \t\n\x0b\"") == null) {
        try out.appendSlice(gpa, argument);
        return;
    }
    try out.append(gpa, '"');
    var backslashes: usize = 0;
    for (argument) |byte| {
        if (byte == '\\') {
            backslashes += 1;
            continue;
        }
        if (byte == '"') {
            // Each backslash before a quote is doubled, then the quote is escaped.
            try out.appendNTimes(gpa, '\\', backslashes * 2 + 1);
        } else {
            try out.appendNTimes(gpa, '\\', backslashes);
        }
        backslashes = 0;
        try out.append(gpa, byte);
    }
    // Backslashes before the closing quote are doubled, so the quote stays a delimiter.
    try out.appendNTimes(gpa, '\\', backslashes * 2);
    try out.append(gpa, '"');
}

/// The command line for `argv`, UTF-8, arguments separated by one space.
pub fn build(gpa: std.mem.Allocator, argv: []const []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (argv, 0..) |argument, index| {
        if (index > 0) try out.append(gpa, ' ');
        try append_argument(gpa, &out, argument);
    }
    return out.toOwnedSlice(gpa);
}

/// `cmd.exe` reads `%`, `!`, `^`, `&`, `|`, `<`, `>` and quotes with its own rules, so an
/// argument for a batch file that holds one of them could run another command.
pub fn batch_argument_is_safe(argument: []const u8) bool {
    return std.mem.findAny(u8, argument, "%!^&|<>\"\r\n") == null;
}

pub fn is_batch_file(path: []const u8) bool {
    const extension = std.fs.path.extension(path);
    return std.ascii.eqlIgnoreCase(extension, ".bat") or std.ascii.eqlIgnoreCase(extension, ".cmd");
}

const testing = std.testing;

/// The splitting rules of the C runtime for arguments after the first, used to prove that
/// `build` round-trips.
fn split_for_test(gpa: std.mem.Allocator, line: []const u8) ![][]u8 {
    var args: std.ArrayList([]u8) = .empty;
    errdefer {
        for (args.items) |arg| gpa.free(arg);
        args.deinit(gpa);
    }
    var index: usize = 0;
    while (index < line.len) {
        while (index < line.len and (line[index] == ' ' or line[index] == '\t')) index += 1;
        if (index >= line.len) break;
        var current: std.ArrayList(u8) = .empty;
        errdefer current.deinit(gpa);
        var quoted = false;
        while (index < line.len) {
            const byte = line[index];
            if (!quoted and (byte == ' ' or byte == '\t')) break;
            if (byte == '\\') {
                var count: usize = 0;
                while (index < line.len and line[index] == '\\') : (index += 1) count += 1;
                if (index < line.len and line[index] == '"') {
                    try current.appendNTimes(gpa, '\\', count / 2);
                    if (count % 2 == 1) {
                        try current.append(gpa, '"');
                        index += 1;
                    }
                } else {
                    try current.appendNTimes(gpa, '\\', count);
                }
                continue;
            }
            if (byte == '"') {
                if (quoted and index + 1 < line.len and line[index + 1] == '"') {
                    try current.append(gpa, '"');
                    index += 2;
                    continue;
                }
                quoted = !quoted;
                index += 1;
                continue;
            }
            try current.append(gpa, byte);
            index += 1;
        }
        try args.append(gpa, try current.toOwnedSlice(gpa));
    }
    return args.toOwnedSlice(gpa);
}

test "process command line: arguments round-trip through the C runtime rules" {
    const gpa = testing.allocator;
    const cases = [_][]const u8{
        "plain",         "",                     "two words",         "tab\there",
        "quote\"inside", "\"",                   "back\\slash",       "trailing\\",
        "trailing\\\\",  "space trailing\\",     "\\\"",              "\\\\\"",
        "a\\\\b c",      "C:\\Program Files\\x", "end with quote\"",  "new\nline",
        "%PATH%",        "multi  spaces",        "\\\\server\\share", "x\"y\\\"z",
    };
    comptime std.debug.assert(cases.len == 20);
    for (cases) |case| {
        const argv = [_][]const u8{ "prog", case };
        const line = try build(gpa, &argv);
        defer gpa.free(line);
        const split = try split_for_test(gpa, line);
        defer {
            for (split) |arg| gpa.free(arg);
            gpa.free(split);
        }
        try testing.expectEqual(@as(usize, 2), split.len);
        try testing.expectEqualStrings(case, split[1]);
    }
}

test "process command line: exact quoting" {
    const gpa = testing.allocator;
    const line = try build(gpa, &.{ "a b", "", "x\\", "q\"", "c\\\\d" });
    defer gpa.free(line);
    try testing.expectEqualStrings("\"a b\" \"\" x\\ \"q\\\"\" c\\\\d", line);
}

test "process command line: batch files and unsafe batch arguments" {
    try testing.expect(is_batch_file("C:\\x\\run.BAT"));
    try testing.expect(is_batch_file("npm.cmd"));
    try testing.expect(!is_batch_file("git.exe"));
    try testing.expect(batch_argument_is_safe("--flag=value"));
    try testing.expect(!batch_argument_is_safe("a&calc"));
    try testing.expect(!batch_argument_is_safe("%PATH%"));
    try testing.expect(!batch_argument_is_safe("x|y"));
}
