//! Durable workflows on the workers actor: journal, replay runtime, and bindings.

pub const journal = @import("journal.zig");
pub const runtime = @import("runtime.zig");

/// Actions accepted by the `workflow` coordination tool and codemode helpers.
pub const WorkflowAction = enum { run, @"resume", patch };

test {
    _ = journal;
    _ = runtime;
    _ = @import("workflow_test.zig");
}
