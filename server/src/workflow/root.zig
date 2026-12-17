//! Durable workflows on the subagents actor: journal, replay runtime, and bindings.

pub const journal = @import("journal.zig");
pub const runtime = @import("runtime.zig");
pub const cleanup = @import("cleanup.zig");
pub const native = @import("native.zig");
pub const native_lane = @import("native_lane.zig");
pub const native_strategies = @import("native_strategies.zig");
pub const native_integrate = @import("native_integrate.zig");
pub const project_workflows = @import("project_workflows.zig");
pub const zon_workflow = @import("zon_workflow.zig");
pub const return_format = @import("return_format.zig");

/// Actions accepted by the `workflow` coordination tool and codemode helpers.
pub const WorkflowAction = enum { run, start, @"resume", patch };

test {
    _ = journal;
    _ = runtime;
    _ = project_workflows;
    _ = zon_workflow;
    _ = return_format;
    _ = native;
    _ = native_lane;
    _ = native_strategies;
    _ = native_integrate;
    _ = @import("workflow_test.zig");
    _ = @import("cleanup_test.zig");
    _ = @import("native_test.zig");
    _ = @import("native_lane_test.zig");
    _ = @import("native_strategies_test.zig");
    _ = @import("native_integrate_test.zig");
}
