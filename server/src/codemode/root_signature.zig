//! The path form that the library tools add to their signatures, not to their contracts.
const catalog = @import("catalog.zig");

pub const HINT = "\npath also takes a library root NAME:REL (read-only, e.g. \"lib:pkg/file\"); " ++
    "results show that form; ls{path=\":\"} lists the roots.";

pub fn of(name: []const u8) []const u8 {
    return switch (catalog.CallName.decode(name)) {
        .builtin => |kind| switch (kind) {
            .read, .grep, .find, .ls => HINT,
            .write, .edit, .bash => "",
        },
        .scout => HINT,
        .mcp, .other => "",
    };
}
