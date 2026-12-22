//! Test support: the start verbs of a script (`subagent.code{...}`). Codemode gives them to no
//! model: a workflow starts its agents. A test that drives the coordinator from a script puts
//! `PRELUDE` before its source.

const std = @import("std");
const catalog_module = @import("../codemode/catalog.zig");
const codemode = @import("../codemode/codemode.zig");
const Coordinator = @import("tools.zig");
const subagent = @import("subagent.zig");

/// One line with no line end, so that the script keeps its line numbers.
pub const PRELUDE = "subagent = start_verbs; ";

/// `codemode.run` of a script that calls the start verbs of `PRELUDE`.
pub fn run(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    catalog: catalog_module.Catalog,
    source: []const u8,
    options: codemode.Options,
) std.mem.Allocator.Error!codemode.Result {
    const script = try std.mem.concat(arena, u8, &.{ PRELUDE, source });
    return codemode.run(gpa, arena, catalog, script, options);
}

/// The starts that the `agent` tool served before it kept `status` only.
pub const AgentStart = enum { orchestrator, oracle, summarize };

/// Runs one `AgentStart` on the coordinator itself: no tool reaches these paths now.
pub fn agent_start(
    coordinator: *Coordinator,
    arena: std.mem.Allocator,
    start: AgentStart,
    args_json: []const u8,
) error{ Canceled, OutOfMemory }!catalog_module.Result {
    return route(coordinator, arena, start, args_json) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => |rest| return rest,
        error.Refused => .{ .text = coordinator.last_refusal, .failed = true },
        else => .{ .text = try arena.print("agent failed: {t}", .{err}), .failed = true },
    };
}

fn route(
    coordinator: *Coordinator,
    arena: std.mem.Allocator,
    start: AgentStart,
    args_json: []const u8,
) Coordinator.CallError!catalog_module.Result {
    switch (start) {
        .oracle => return coordinator.consult(arena, args_json),
        .orchestrator => switch (try subagent.decode_agent_orchestrator(arena, args_json)) {
            .refused => |why| return .{ .text = why, .failed = true },
            .ok => |payload| return coordinator.call(arena, .subagent, payload),
        },
        .summarize => switch (try subagent.decode_agent_summarize(arena, args_json)) {
            .refused => |why| return .{ .text = why, .failed = true },
            .ok => |decoded| return coordinator.start_with_options(
                arena,
                try std.json.parseFromSliceLeaky(
                    Coordinator.StartArgs,
                    arena,
                    decoded.payload_json,
                    .{ .allocate = .alloc_always },
                ),
                .{
                    .subagent_role = decoded.role,
                    .subagent_specialist = decoded.specialist,
                },
            ),
        },
    }
}
