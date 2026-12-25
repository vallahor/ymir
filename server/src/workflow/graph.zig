//! The graph of a `.zon` workflow for a client, and the state of that graph in one run.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const Allocator = std.mem.Allocator;

const journal = @import("journal.zig");
const protocol = @import("../wire/protocol.zig");
const run_module = @import("../subagent/run.zig");
const zon_workflow = @import("zon_workflow.zig");

const StageSpec = zon_workflow.StageSpec;
const WorkflowSpec = zon_workflow.WorkflowSpec;

/// The answer that a gate without `approve` and `options` accepts.
const APPROVE_DEFAULT = "approve";
const REJECT_DEFAULT = "reject";

/// The graph of a valid spec; its texts point into `spec`.
pub fn graph_of(
    arena: Allocator,
    spec: *const WorkflowSpec,
) error{OutOfMemory}!protocol.WorkflowGraph {
    assert(spec.stages.len > 0);
    const stages = try arena.alloc(protocol.WorkflowStage, spec.stages.len);
    for (stages, spec.stages) |*out, stage| {
        const branches = try arena.alloc([]const u8, stage.branches.len);
        for (branches, stage.branches) |*id, branch| id.* = branch.id;
        out.* = .{
            .id = stage.id,
            .kind = kind_of(stage.kind),
            .role = role_of(stage),
            .task = stage.task orelse "",
            .of = stage.of orelse "",
            .workflow = stage.workflow orelse "",
            .question = stage.question orelse "",
            .options = stage.options,
            .branches = branches,
        };
    }
    return .{
        .entry = spec.entry orelse spec.stages[0].id,
        .max_revisions = spec.max_revisions,
        .stages = stages,
        .edges = try edges_of(arena, spec),
        .inputs = try inputs_of(arena, spec),
    };
}

pub fn inputs_of(
    arena: Allocator,
    spec: *const WorkflowSpec,
) error{OutOfMemory}![]const protocol.WorkflowInput {
    const inputs = try arena.alloc(protocol.WorkflowInput, spec.inputs.len);
    for (inputs, spec.inputs) |*out, input| out.* = .{
        .name = input.name,
        .description = input.description,
        .required = input.required,
        .default = input.default,
    };
    return inputs;
}

/// `id (kind)` of each stage, in the order of the file.
pub fn summary_of(arena: Allocator, spec: *const WorkflowSpec) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (spec.stages, 0..) |stage, i| {
        try out.print(arena, "{s}{s} ({t})", .{ if (i > 0) ", " else "", stage.id, stage.kind });
    }
    return out.items;
}

fn edges_of(
    arena: Allocator,
    spec: *const WorkflowSpec,
) error{OutOfMemory}![]const protocol.WorkflowEdge {
    const edges = try arena.alloc(protocol.WorkflowEdge, 2 * spec.stages.len);
    for (spec.stages, 0..) |stage, i| {
        edges[2 * i] = .{ .from = stage.id, .to = stage.on_ok, .label = .ok };
        edges[2 * i + 1] = .{ .from = stage.id, .to = stage.on_fail, .label = .fail };
    }
    return edges;
}

fn kind_of(kind: zon_workflow.StageKind) protocol.WorkflowStageKind {
    return switch (kind) {
        inline else => |tag| @field(protocol.WorkflowStageKind, @tagName(tag)),
    };
}

fn role_of(stage: StageSpec) []const u8 {
    return if (stage.role) |role| @tagName(role) else "";
}

/// The members of a journal input that name its stage.
const StepInput = struct {
    name: []const u8 = "",
    question: []const u8 = "",
    options: []const []const u8 = &.{},

    fn read(arena: Allocator, step: *const journal.Step) error{OutOfMemory}!StepInput {
        return std.json.parseFromSliceLeaky(StepInput, arena, step.input, .{
            .ignore_unknown_fields = true,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // A script gives a step any value as its name: the step then names no stage.
            else => return .{},
        };
    }
};

/// The open question of a run.
pub const OpenGate = struct {
    /// The mail call that an answer replies to.
    call_id: i64,
    question: []const u8,
    options: []const []const u8,
};

/// The question that the run waits on now; null: none.
pub fn open_gate(arena: Allocator, steps: []const journal.Step) error{OutOfMemory}!?OpenGate {
    if (steps.len == 0) return null;
    const step = &steps[steps.len - 1];
    if (step.verb != .decide or step.state != .running) return null;
    const call_id = std.fmt.parseInt(i64, step.child, 10) catch return null;
    const input = try StepInput.read(arena, step);
    return .{ .call_id = call_id, .question = input.question, .options = input.options };
}

pub const GateAnswer = enum { approve, reject };

/// The exact text that approves `stage`, or a text that rejects it. `stage` null: the run has
/// no definition, and only the options of the question tell the answers.
pub fn gate_answer(
    answer: GateAnswer,
    stage: ?StageSpec,
    options: []const []const u8,
) []const u8 {
    const approve = approve: {
        if (stage) |spec| if (spec.approve) |text| break :approve text;
        break :approve if (options.len > 0) options[0] else APPROVE_DEFAULT;
    };
    return switch (answer) {
        .approve => approve,
        .reject => for (options) |option| {
            if (!std.mem.eql(u8, option, approve)) break option;
        } else REJECT_DEFAULT,
    };
}

const Track = struct {
    visits: u32 = 0,
    state: protocol.WorkflowStageState = .pending,
    run_id: ?[]const u8 = null,
    started: i64 = 0,
    ended: i64 = 0,
};

/// The walk of a run over its stages, from the journal: a step does not hold its stage id.
const Walk = struct {
    stages: []const StageSpec,
    tracks: []Track,
    entry: []const u8,
    active: ?u32 = null,

    fn index_of(walk: *const Walk, id: []const u8) ?u32 {
        for (walk.stages, 0..) |stage, i| {
            if (std.mem.eql(u8, stage.id, id)) return @intCast(i);
        }
        return null;
    }

    /// The stages that can follow now: the entry, or the two ends of the active stage.
    fn next(walk: *const Walk) [2]?u32 {
        const at = walk.active orelse return .{ walk.index_of(walk.entry), null };
        const stage = walk.stages[at];
        return .{ walk.index_of(stage.on_ok), walk.index_of(stage.on_fail) };
    }

    fn stage_of(walk: *const Walk, verb: journal.Verb, input: StepInput) ?u32 {
        if (walk.active) |at| switch (walk.stages[at].kind) {
            .parallel, .loop => if (starts(walk.stages[at], verb, input)) return at,
            .agent, .workflow, .check, .gate, .script => {},
        };
        for (walk.next()) |candidate| {
            const at = candidate orelse continue;
            if (starts(walk.stages[at], verb, input)) return at;
        }
        // The script of an active stage can start any step.
        if (walk.active) |at| {
            if (walk.stages[at].kind == .script) return at;
        }
        for (walk.stages, 0..) |stage, i| {
            if (starts(stage, verb, input)) return @intCast(i);
        }
        for (walk.next()) |candidate| {
            const at = candidate orelse continue;
            if (walk.stages[at].kind == .script) return at;
        }
        return walk.active;
    }

    fn enter(walk: *Walk, at: u32, now: i64) void {
        if (walk.active) |from| walk.leave(from, at, now);
        const track = &walk.tracks[at];
        track.* = .{ .visits = track.visits + 1, .state = .running, .started = now };
        walk.active = at;
    }

    fn leave(walk: *Walk, from: u32, to: u32, now: i64) void {
        const stage = walk.stages[from];
        const id = walk.stages[to].id;
        const failed = std.mem.eql(u8, stage.on_fail, id) and !std.mem.eql(u8, stage.on_ok, id);
        walk.tracks[from].state = if (failed) .failed else .done;
        walk.tracks[from].ended = now;
    }
};

/// True: the first step of `stage` can be a step of this verb and input.
fn starts(stage: StageSpec, verb: journal.Verb, input: StepInput) bool {
    switch (stage.kind) {
        .check => return verb == .check,
        .gate => return verb == .decide,
        .script => return false,
        .agent, .workflow, .loop => {
            if (stage.workflow) |name|
                return verb == .workflow and std.mem.eql(u8, name, input.name);
            return verb != .workflow and names_stage(input.name, stage.id);
        },
        .parallel => for (stage.branches) |branch| {
            if (branch.workflow) |name| {
                if (verb == .workflow and std.mem.eql(u8, name, input.name)) return true;
            } else if (verb != .workflow and names_stage(input.name, branch.id)) return true;
        } else return false,
    }
}

/// The compiled code names a run `ID`, `ID · LABEL`, or `ID-N` in a loop.
fn names_stage(name: []const u8, id: []const u8) bool {
    if (!std.mem.startsWith(u8, name, id)) return false;
    var rest = name[id.len..];
    if (rest.len > 1 and rest[0] == '-' and std.ascii.isDigit(rest[1])) {
        rest = std.mem.trimStart(u8, rest[1..], "0123456789");
    }
    return rest.len == 0 or rest[0] == ' ';
}

/// The state of one workflow run. `cost` includes the runs of the stages. The result points into
/// its arguments.
pub fn snapshot(
    arena: Allocator,
    spec: ?*const WorkflowSpec,
    run: *const run_module.Run,
    steps: []const journal.Step,
    cost: f64,
    now_ms: i64,
) error{OutOfMemory}!protocol.WorkflowGraphSnapshot {
    const end = if (run.ended_ms > 0) run.ended_ms else now_ms;
    var out: protocol.WorkflowGraphSnapshot = .{
        .run_id = run.id,
        .workflow_name = run.workflow_name,
        .state = state_of(run),
        .cost_usd = cost,
        .elapsed_ms = if (run.started_ms > 0) @max(0, end - run.started_ms) else 0,
    };
    const gate = if (run.state.live()) try open_gate(arena, steps) else null;
    const definition = spec orelse {
        if (gate) |open| out.pending_gate = .{
            .stage_id = "",
            .question = open.question,
            .options = open.options,
        };
        return out;
    };
    const walk = try walk_of(arena, definition, steps);
    if (walk.active) |at| {
        const track = &walk.tracks[at];
        track.state = switch (run.state) {
            .queued, .running, .sleeping => if (gate != null) .waiting else .running,
            // The end `block`: the run is done, and its last stage did not pass.
            .done => if (run.report == .blocked) .failed else .done,
            .failed, .died => .failed,
            .cancelled => .cancelled,
        };
        track.ended = end;
        if (run.state.live()) out.active_stage = walk.stages[at].id;
    }
    if (gate) |open| out.pending_gate = .{
        .stage_id = out.active_stage,
        .question = open.question,
        .options = open.options,
    };
    const stages = try arena.alloc(protocol.WorkflowStageStatus, walk.stages.len);
    for (stages, walk.stages, walk.tracks) |*status, stage, track| {
        status.* = .{
            .id = stage.id,
            .kind = kind_of(stage.kind),
            .state = track.state,
            .role = role_of(stage),
            .run_id = track.run_id,
            .elapsed_ms = if (track.visits > 0) @max(0, track.ended - track.started) else null,
        };
        out.iteration = @max(out.iteration, track.visits -| 1);
    }
    out.max_revisions = definition.max_revisions;
    out.stages = stages;
    out.edges = try edges_of(arena, definition);
    return out;
}

/// The stage that the run is in now; null: before the first stage.
pub fn active_stage(
    arena: Allocator,
    spec: *const WorkflowSpec,
    steps: []const journal.Step,
) error{OutOfMemory}!?StageSpec {
    const walk = try walk_of(arena, spec, steps);
    return if (walk.active) |at| walk.stages[at] else null;
}

fn walk_of(
    arena: Allocator,
    spec: *const WorkflowSpec,
    steps: []const journal.Step,
) error{OutOfMemory}!Walk {
    assert(spec.stages.len > 0);
    const tracks = try arena.alloc(Track, spec.stages.len);
    @memset(tracks, .{});
    var walk: Walk = .{
        .stages = spec.stages,
        .tracks = tracks,
        .entry = spec.entry orelse spec.stages[0].id,
    };
    for (steps) |*step| {
        const starts_run = switch (step.verb) {
            .code,
            .fix,
            .investigate,
            .design,
            .docs,
            .review,
            .eval,
            .rework,
            .specialist,
            .start,
            .workflow,
            => true,
            .check, .decide => false,
            // These follow another step of their stage.
            .wait, .sleep, .inspect_tree, .gate, .cleanup, .integrate, .handoff, .msg, .cancel => {
                continue;
            },
        };
        const at = walk.stage_of(step.verb, try StepInput.read(arena, step)) orelse continue;
        const stays = walk.active == at and switch (walk.stages[at].kind) {
            .parallel, .loop, .script => true,
            .agent, .workflow, .check, .gate => false,
        };
        if (!stays) walk.enter(at, step.created);
        if (starts_run and step.child.len > 0) walk.tracks[at].run_id = step.child;
    }
    return walk;
}

fn state_of(run: *const run_module.Run) protocol.WorkflowRunState {
    return switch (run.state) {
        .queued => .queued,
        .running => .running,
        .sleeping => if (run.wait_kind == .paused) .paused else .sleeping,
        .done => .done,
        .failed => .failed,
        .cancelled => .cancelled,
        .died => .died,
    };
}

const TEST_SPEC: WorkflowSpec = .{
    .name = "demo",
    .max_revisions = 3,
    .inputs = &.{.{ .name = "task", .required = true }},
    .stages = &.{
        .{ .id = "code", .kind = .agent, .role = .code, .on_ok = "verify" },
        .{ .id = "verify", .kind = .check, .on_ok = "ask", .on_fail = "code" },
        .{
            .id = "ask",
            .kind = .gate,
            .question = "Ship {task}?",
            .options = &.{ "ship", "stop" },
        },
    },
};

fn test_step(
    n: u32,
    verb: journal.Verb,
    state: journal.State,
    input: []const u8,
    child: []const u8,
) journal.Step {
    return .{
        .run = "yw_1",
        .n = n,
        .verb = verb,
        .args_hash = "",
        .input = input,
        .state = state,
        .child = child,
        .result = null,
        .cause = .none,
        .log = "",
        .attempt = 1,
        .created = 1000 * @as(i64, n),
        .ended = 0,
    };
}

test "workflow graph has the stages, both edges of each stage and the inputs" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const graph = try graph_of(arena, &TEST_SPEC);
    try testing.expectEqualStrings("code", graph.entry);
    try testing.expectEqual(3, graph.max_revisions);
    try testing.expectEqual(3, graph.stages.len);
    try testing.expectEqual(6, graph.edges.len);
    try testing.expectEqualStrings("code", graph.edges[3].to);
    try testing.expectEqual(.fail, graph.edges[3].label);
    try testing.expect(graph.inputs[0].required);
    try testing.expectEqualStrings(
        "code (agent), verify (check), ask (gate)",
        try summary_of(arena, &TEST_SPEC),
    );
}

test "workflow snapshot follows a revision to the gate that waits" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const steps = [_]journal.Step{
        test_step(1, .code, .done, "{\"name\":\"code \u{b7} fix it\"}", "yw_a"),
        test_step(2, .wait, .done, "{}", ""),
        test_step(3, .check, .done, "{}", ""),
        test_step(4, .code, .done, "{\"name\":\"code \u{b7} fix it\"}", "yw_b"),
        test_step(5, .wait, .done, "{}", ""),
        test_step(6, .check, .done, "{}", ""),
        test_step(
            7,
            .decide,
            .running,
            "{\"question\":\"Ship it?\",\"options\":[\"ship\",\"stop\"]}",
            "42",
        ),
    };
    var run: run_module.Run = .{
        .id = "yw_1",
        .role = .workflow,
        .state = .sleeping,
        .workflow_name = "demo",
        .started_ms = 500,
    };
    const live = try snapshot(arena, &TEST_SPEC, &run, &steps, 1.5, 9000);
    try testing.expectEqual(.sleeping, live.state);
    try testing.expectEqualStrings("ask", live.active_stage);
    try testing.expectEqual(1, live.iteration);
    try testing.expectEqual(8500, live.elapsed_ms);
    try testing.expectEqual(.done, live.stages[0].state);
    try testing.expectEqualStrings("yw_b", live.stages[0].run_id.?);
    try testing.expectEqual(2000, live.stages[0].elapsed_ms.?);
    try testing.expectEqual(.done, live.stages[1].state);
    try testing.expectEqual(.waiting, live.stages[2].state);
    try testing.expectEqualStrings("ask", live.pending_gate.?.stage_id);
    try testing.expectEqualStrings("Ship it?", live.pending_gate.?.question);
    try testing.expectEqual(42, (try open_gate(arena, &steps)).?.call_id);

    const failed = try snapshot(arena, &TEST_SPEC, &run, steps[0..4], 0, 9000);
    try testing.expectEqual(.failed, failed.stages[1].state);
    try testing.expectEqual(.running, failed.stages[0].state);
    try testing.expect(failed.pending_gate == null);

    run.state = .cancelled;
    run.ended_ms = 9500;
    const ended = try snapshot(arena, &TEST_SPEC, &run, &steps, 0, 99000);
    try testing.expectEqual(.cancelled, ended.stages[2].state);
    try testing.expectEqual(9000, ended.elapsed_ms);
    try testing.expectEqualStrings("", ended.active_stage);
    try testing.expect(ended.pending_gate == null);

    const no_definition = try snapshot(arena, null, &run, &steps, 0, 99000);
    try testing.expectEqual(0, no_definition.stages.len);
}

test "workflow gate answers are the texts that the compiled gate compares" {
    const gate = TEST_SPEC.stages[2];
    try testing.expectEqualStrings("ship", gate_answer(.approve, gate, gate.options));
    try testing.expectEqualStrings("stop", gate_answer(.reject, gate, gate.options));
    var named = gate;
    named.approve = "stop";
    try testing.expectEqualStrings("stop", gate_answer(.approve, named, gate.options));
    try testing.expectEqualStrings("ship", gate_answer(.reject, named, gate.options));
    try testing.expectEqualStrings("approve", gate_answer(.approve, null, &.{}));
    try testing.expectEqualStrings("reject", gate_answer(.reject, null, &.{}));
}

test "workflow run names give the stage id" {
    try testing.expect(names_stage("code", "code"));
    try testing.expect(names_stage("code \u{b7} label", "code"));
    try testing.expect(names_stage("code-12 \u{b7} label", "code"));
    try testing.expect(!names_stage("code_two", "code"));
    try testing.expect(!names_stage("code-two", "code"));
}
