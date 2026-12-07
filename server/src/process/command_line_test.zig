const std = @import("std");
const command_line = @import("command_line.zig");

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
        const line = try command_line.build(gpa, &argv);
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
    const line = try command_line.build(gpa, &.{ "a b", "", "x\\", "q\"", "c\\\\d" });
    defer gpa.free(line);
    try testing.expectEqualStrings("\"a b\" \"\" x\\ \"q\\\"\" c\\\\d", line);
}

test "process command line: batch files and unsafe batch arguments" {
    try testing.expect(command_line.is_batch_file("C:\\x\\run.BAT"));
    try testing.expect(command_line.is_batch_file("npm.cmd"));
    try testing.expect(!command_line.is_batch_file("git.exe"));
    try testing.expect(command_line.batch_argument_is_safe("--flag=value"));
    try testing.expect(!command_line.batch_argument_is_safe("a&calc"));
    try testing.expect(!command_line.batch_argument_is_safe("%PATH%"));
    try testing.expect(!command_line.batch_argument_is_safe("x|y"));
}
