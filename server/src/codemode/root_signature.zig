//! The signature suffix of the tools whose path takes a library root; contracts do not show it.
const std = @import("std");
const catalog = @import("catalog.zig");

pub const HINT = "\npath also takes a library root NAME:REL (read-only, e.g. \"lib:pkg/file\"); " ++
    "results show that form; grep{path=\":\"} lists the roots.";

pub fn of(name: []const u8) []const u8 {
    return switch (catalog.CallName.decode(name)) {
        .builtin => |kind| switch (kind) {
            .read, .grep => HINT,
            .find, .ls, .write, .edit, .bash, .powershell => "",
        },
        .other => |other_name| if (std.mem.eql(u8, other_name, "query")) HINT else "",
        .mcp => "",
    };
}
