//! Pure workflow status progress formatting shared by the terminal and desktop clients.
const std = @import("std");
const wire = @import("wire.zig");

/// The state of a workflow step row on `SubagentInfo.workflow`.
pub const WorkflowState = enum {
    pending,
    running,
    done,
    failed,

    pub fn parse(raw: []const u8) ?WorkflowState {
        return std.meta.stringToEnum(WorkflowState, raw);
    }
};

/// The workflow progress of a workflow run, as its row, tab, and TUI line name it.
pub const WorkflowFacts = struct {
    name: []const u8 = "",
    step: u32 = 0,
    verb: []const u8 = "",
    state: ?WorkflowState = null,
    reason: []const u8 = "",
};

pub const NOW_BYTES_MAX = 320;

/// Formats `Workflow NAME step N VERB · STATE: REASON`, dropping empty parts.
pub fn write_workflow_line(w: *std.Io.Writer, wf: WorkflowFacts) std.Io.Writer.Error!void {
    try w.writeAll("Workflow");
    if (wf.name.len > 0) try w.print(" {s}", .{wf.name});
    if (wf.step > 0) try w.print(" step {d}", .{wf.step});
    if (wf.verb.len > 0) try w.print(" {s}", .{wf.verb});
    if (wf.state) |state| {
        try w.print(" · {t}", .{state});
        if (wf.reason.len > 0) try w.print(": {s}", .{wf.reason});
    } else if (wf.reason.len > 0) {
        try w.print(" · {s}", .{wf.reason});
    }
}

/// Formats a workflow progress line into `buffer`, truncating at `NOW_BYTES_MAX`.
pub fn workflow_line(wf: WorkflowFacts, buffer: *[NOW_BYTES_MAX]u8) []const u8 {
    var w: std.Io.Writer = .fixed(buffer);
    write_workflow_line(&w, wf) catch return w.buffered();
    return w.buffered();
}

/// Formats `Workflow NAME · STATE · stage 2/3 ID · revision 1/3 · waits: QUESTION` of a live
/// graph into `buffer`, dropping empty parts and truncating at `NOW_BYTES_MAX`.
pub fn snapshot_line(
    snapshot: *const wire.WorkflowGraphSnapshot,
    buffer: *[NOW_BYTES_MAX]u8,
) []const u8 {
    var w: std.Io.Writer = .fixed(buffer);
    write_snapshot_line(&w, snapshot) catch return w.buffered();
    return w.buffered();
}

fn write_snapshot_line(
    w: *std.Io.Writer,
    snapshot: *const wire.WorkflowGraphSnapshot,
) std.Io.Writer.Error!void {
    try w.writeAll("Workflow");
    if (snapshot.workflow_name.len > 0) try w.print(" {s}", .{snapshot.workflow_name});
    try w.print(" · {t}", .{snapshot.state});
    for (snapshot.stages, 1..) |stage, number| {
        if (!std.mem.eql(u8, stage.id, snapshot.active_stage)) continue;
        try w.print(" · stage {d}/{d} {s}", .{ number, snapshot.stages.len, stage.id });
        break;
    }
    if (snapshot.iteration > 0) try w.print(
        " · revision {d}/{d}",
        .{ snapshot.iteration, snapshot.max_revisions },
    );
    if (snapshot.pending_gate) |gate| try w.print(" · waits: {s}", .{gate.question});
}

test "workflow_status: snapshot_line names the active stage, the revision and the open gate" {
    var buf: [NOW_BYTES_MAX]u8 = undefined;
    try std.testing.expectEqualStrings(
        "Workflow ship · sleeping · stage 2/2 ask · revision 1/3 · waits: Ship it?",
        snapshot_line(&.{
            .run_id = "yw_1",
            .workflow_name = "ship",
            .state = .sleeping,
            .active_stage = "ask",
            .iteration = 1,
            .max_revisions = 3,
            .stages = &.{
                .{ .id = "code", .kind = .agent, .state = .done },
                .{ .id = "ask", .kind = .gate, .state = .waiting },
            },
            .pending_gate = .{ .stage_id = "ask", .question = "Ship it?" },
        }, &buf),
    );
    try std.testing.expectEqualStrings(
        "Workflow · done",
        snapshot_line(&.{ .run_id = "yw_1", .state = .done }, &buf),
    );
}

test "workflow_status: workflow_line formats all fields and omits empty parts" {
    var buf: [NOW_BYTES_MAX]u8 = undefined;
    try std.testing.expectEqualStrings(
        "Workflow deploy step 2 test · running: unit suite",
        workflow_line(.{
            .name = "deploy",
            .step = 2,
            .verb = "test",
            .state = .running,
            .reason = "unit suite",
        }, &buf),
    );
    try std.testing.expectEqualStrings(
        "Workflow step 1 · failed",
        workflow_line(.{ .step = 1, .state = .failed }, &buf),
    );
    try std.testing.expectEqual(WorkflowState.done, WorkflowState.parse("done").?);
    try std.testing.expectEqual(@as(?WorkflowState, null), WorkflowState.parse("unknown"));
}
