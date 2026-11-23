//! Child processes: the one wrapper that every spawn in the server goes through.

pub const child = @import("child.zig");
pub const Child = child;
pub const command_line = @import("command_line.zig");

test {
    // The process tests skip on Windows at compile time; these references keep the
    // Windows code analyzed by a Windows test build.
    _ = &child.run;
    _ = &child.start;
    _ = &child.handle;
    _ = &child.cancel;
    _ = &child.deinit;
    _ = child;
    _ = command_line;
}
