//! Durable workflows on the workers actor: journal, replay runtime, and bindings.

pub const journal = @import("journal.zig");
pub const runtime = @import("runtime.zig");
pub const cleanup = @import("cleanup.zig");
pub const native = @import("native.zig");

/// Actions accepted by the `workflow` coordination tool and codemode helpers.
pub const WorkflowAction = enum { run, start, @"resume", patch };

test {
    _ = journal;
    _ = runtime;
    _ = native;
    _ = @import("workflow_test.zig");
    _ = @import("cleanup_test.zig");
    _ = @import("native_test.zig");
}
