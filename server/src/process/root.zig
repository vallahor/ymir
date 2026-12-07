//! Child processes: the one wrapper that every spawn in the server goes through.

pub const Child = @import("child.zig");
pub const command_line = @import("command_line.zig");

test {
    // The process tests skip on Windows at compile time; these references keep the
    // Windows code analyzed by a Windows test build.
    _ = &Child.run;
    _ = &Child.start;
    _ = &Child.handle;
    _ = &Child.cancel;
    _ = &Child.deinit;
    _ = Child;
    _ = command_line;
    _ = @import("child_test.zig");
    _ = @import("command_line_test.zig");
}
