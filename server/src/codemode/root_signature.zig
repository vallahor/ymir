//! The signature suffix of the tools whose path takes a library root; contracts do not show it.
const catalog = @import("catalog.zig");

pub const HINT = "\npath also takes a library root NAME:REL (read-only, e.g. \"lib:pkg/file\"); " ++
    "results show that form; ls{path=\":\"} lists the roots.";

pub fn of(name: []const u8) []const u8 {
    return switch (catalog.CallName.decode(name)) {
        .builtin => |kind| switch (kind) {
            .read, .grep, .find, .ls => HINT,
            .write, .edit, .bash, .powershell => "",
        },
        .scout => HINT,
        .mcp, .other => "",
    };
}
