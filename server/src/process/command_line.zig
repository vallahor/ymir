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
