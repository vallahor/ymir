//! Durable workflows on the subagents actor: journal, replay runtime, and `.zon` blueprints.

pub const journal = @import("journal.zig");
pub const runtime = @import("runtime.zig");
pub const cleanup = @import("cleanup.zig");
pub const bundled = @import("bundled.zig");
pub const project_workflows = @import("project_workflows.zig");
pub const zon_workflow = @import("zon_workflow.zig");
pub const return_format = @import("return_format.zig");

/// Actions accepted by the `workflow` coordination tool and codemode helpers.
pub const WorkflowAction = enum { run, start, @"resume", patch, catalog };

test {
    _ = journal;
    _ = runtime;
    _ = bundled;
    _ = project_workflows;
    _ = zon_workflow;
    _ = return_format;
    _ = @import("workflow_test.zig");
    _ = @import("cleanup_test.zig");
}
