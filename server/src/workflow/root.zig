//! Durable workflows on the subagents actor: journal, replay runtime, and `.zon` blueprints.

pub const journal = @import("journal.zig");
pub const runtime = @import("runtime.zig");
pub const cleanup = @import("cleanup.zig");
pub const bundled = @import("bundled.zig");
pub const project_workflows = @import("project_workflows.zig");
pub const zon_workflow = @import("zon_workflow.zig");
pub const return_format = @import("return_format.zig");
pub const specializations = @import("specializations.zig");
pub const prompt_chips = @import("prompt_chips.zig");
pub const contract = @import("contract.zig");
pub const check_hook = @import("check_hook.zig");
pub const graph = @import("graph.zig");
pub const library = @import("library.zig");
pub const validate_fuzz = @import("validate_fuzz.zig");
pub const cli = @import("cli.zig");

/// Actions accepted by the `workflow` coordination tool and codemode helpers.
pub const WorkflowAction = enum { run, start, @"resume", patch, catalog };

test {
    _ = journal;
    _ = runtime;
    _ = bundled;
    _ = project_workflows;
    _ = zon_workflow;
    _ = return_format;
    _ = specializations;
    _ = prompt_chips;
    _ = check_hook;
    _ = graph;
    _ = library;
    _ = validate_fuzz;
    _ = cli;
    _ = @import("workflow_test.zig");
    _ = @import("cleanup_test.zig");
}
