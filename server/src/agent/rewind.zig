//! Checkpoint and rewind. Before an exploration whose details will not matter later, the model
//! marks a checkpoint; when it is done it rewinds with a short report: every message since the
//! checkpoint leaves the context and the report takes their place. The session log keeps every
//! row, so a session read again has the exploration back. A fold after the checkpoint rewrites
//! the history: a rewind then keeps the messages and adds the report only. With `files: true` a
//! rewind also puts back the files changed since the checkpoint (file_undo.zig).
//!
//! A call only records what to do. The agent acts after the batch: a new checkpoint marks the
//! end of the batch's results, and a rewind drops the messages from the mark on.

const std = @import("std");
const assert = std.debug.assert;
const types = @import("../providers/types.zig");
const planner = @import("../workers/planner.zig");
const Allocator = std.mem.Allocator;

/// The two tools. The agent runs them itself; no other tool set has them.
pub const Name = enum { checkpoint, rewind };

pub fn name_of(name: []const u8) ?Name {
    return std.meta.stringToEnum(Name, name);
}

pub const SCHEMAS = [_]types.ToolSchema{
    .{
        .name = "checkpoint",
        .description = "Mark a checkpoint before an exploration whose details you will not need " ++
            "afterwards. Then call rewind with a short report: everything since the " ++
            "checkpoint leaves your context and the report stays. One at a time. It also " ++
            "saves the files' state for rewind's files: true.",
        .schema = "{\"type\":\"object\",\"required\":[\"goal\"],\"properties\":{\"goal\":{\"type" ++
            "\":\"string\",\"description\":\"what the exploration should find out\"}}}",
    },
    .{
        .name = "rewind",
        .description = "End the exploration since the last checkpoint: those messages leave " ++
            "your context and the report replaces them. Put in it all you will need: findings," ++
            " file:line, decisions, what failed.",
        .schema = "{\"type\":\"object\",\"required\":[\"report\"],\"properties\":{\"report\":{\"" ++
            "type\":\"string\",\"description\":\"what the exploration found, compact\"}," ++
            "\"files\":{\"type\":\"boolean\",\"description\":\"also put back the files " ++
            "changed since the checkpoint\"},\"force\":{\"type\":\"boolean\"," ++
            "\"description\":\"files: even over changes made outside ymir\"}}}",
    },
};

comptime {
    for (SCHEMAS, std.enums.values(Name)) |schema, name|
        assert(std.mem.eql(u8, schema.name, @tagName(name)));
}

/// The longest report a rewind keeps.
pub const REPORT_BYTES_MAX: u32 = 32 * 1024;
/// The longest goal the checkpoint's result repeats.
pub const GOAL_BYTES_MAX: u32 = 1024;

/// The files line of a rewind with files when the session takes no snapshots.
pub const FILES_OFF = "Files: file snapshots are off in this session; nothing was restored.";

pub const Result = struct {
    text: []const u8,
    is_error: bool = false,
};

/// Where the exploration starts.
pub const Mark = union(enum) {
    none,
    /// The messages from this index on are the exploration.
    at: u32,
    /// A fold after the checkpoint rewrote the history: a rewind keeps the messages.
    folded,
};

/// The checkpoint and the rewind of one agent. The task thread alone uses it.
pub const State = struct {
    mark: Mark = .none,
    /// A checkpoint call ran in this batch: the mark goes after the batch's results.
    pending: bool = false,
    /// The last rewind ended the exploration and no checkpoint came since.
    rewound: bool = false,
    /// The report of this batch's rewind; empty: no rewind. Owned by the agent's allocator.
    report: std.ArrayList(u8) = .empty,
    brief: std.ArrayList(u8) = .empty,
    step_done: bool = false,
    /// This batch's rewind puts the files back too; `force`: also over changes outside ymir.
    files: bool = false,
    force: bool = false,

    pub fn deinit(state: *State, gpa: std.mem.Allocator) void {
        state.report.deinit(gpa);
        state.brief.deinit(gpa);
        state.* = undefined;
    }

    /// Runs one call: it records what the agent does after the batch. The result text lives in
    /// `arena`.
    pub fn call(
        state: *State,
        gpa: std.mem.Allocator,
        arena: std.mem.Allocator,
        name: Name,
        args_json: []const u8,
    ) error{OutOfMemory}!Result {
        const args = try object_of(arena, args_json);
        switch (name) {
            .checkpoint => {
                const goal = string_of(args.get("goal"));
                state.pending = true;
                state.rewound = false;
                return .{ .text = try arena.print(
                    "Checkpoint set ({s}). Explore, then call rewind with a report.",
                    .{goal[0..@min(goal.len, GOAL_BYTES_MAX)]},
                ) };
            },
            .rewind => {
                if (state.mark == .none and !state.pending) {
                    // The rewind's own call left the context with the exploration: a model that
                    // did not see it calls it again.
                    if (state.rewound) return .{ .text = "Already rewound: the report is in the " ++
                        "note above; go on with the work (checkpoint again for a new " ++
                        "exploration)." };
                    return .{
                        .text = "rewind: no checkpoint (call checkpoint first)",
                        .is_error = true,
                    };
                }
                var report = string_of(args.get("report"));
                // A model that names the field otherwise: its one text is the report.
                if (report.len == 0 and args.count() == 1) report = string_of(args.values()[0]);
                if (report.len == 0) return .{
                    .text = "rewind: the report is empty (pass {\"report\": \"...\"})",
                    .is_error = true,
                };
                if (report.len > REPORT_BYTES_MAX) return .{ .text = try arena.print(
                    "rewind: the report has {d} bytes, over the limit of {d}: make it shorter",
                    .{ report.len, REPORT_BYTES_MAX },
                ), .is_error = true };
                const brief = clip_brief(string_of(args.get("brief")));
                try state.report.ensureTotalCapacity(gpa, report.len);
                try state.brief.ensureTotalCapacity(gpa, brief.len);
                state.report.clearRetainingCapacity();
                state.report.appendSliceAssumeCapacity(report);
                state.brief.clearRetainingCapacity();
                state.brief.appendSliceAssumeCapacity(brief);
                state.step_done = bool_of(args.get("done"));
                state.files = bool_of(args.get("files"));
                state.force = bool_of(args.get("force"));
                if (state.files) return .{ .text = "Rewound to the checkpoint: the report " ++
                    "replaces the exploration; the files go back after this batch (the note " ++
                    "lists them)." };
                return .{
                    .text = "Rewound to the checkpoint: the report replaces the exploration.",
                };
            },
        }
    }

    /// A fold rewrote the history: the mark's index is gone.
    pub fn folded(state: *State) void {
        if (state.mark == .at) state.mark = .folded;
    }
};

/// Selects the active step at rewind time, not the title in the start prompt. A worker can
/// write a brief only to the step that still names it as the owner.
pub const Plan = struct {
    db: planner.Db,
    target: union(enum) {
        main: struct { cwd: []const u8, session: []const u8 },
        worker: struct { id: []const u8, plan: i64, step: u32 },
    },

    pub fn apply(
        source: Plan,
        arena: Allocator,
        state: *const State,
        now: i64,
    ) planner.Error![]const u8 {
        const id = switch (source.target) {
            .main => |main| blk: {
                var rows = try source.db.prepare(
                    "SELECT id FROM plan WHERE cwd = ?1 AND session = ?2 AND state = 0 LIMIT 2",
                );
                defer rows.finalize();
                try rows.bind_text(1, main.cwd);
                try rows.bind_text(2, main.session);
                if (!try rows.step()) return "";
                const found = rows.column_int(0);
                if (try rows.step()) return "";
                break :blk found;
            },
            .worker => |worker| worker.plan,
        };
        if (id == 0) return "";
        const plan = (try planner.load(source.db, arena, id)) orelse return "";
        if (plan.state != .open) return "";
        const step = switch (source.target) {
            .main => main_step(plan.steps) orelse return "",
            .worker => |worker| blk: {
                if (worker.step == 0 or worker.step > plan.steps.len) return "";
                const step = plan.steps[worker.step - 1];
                if (step.state != .active or !std.mem.eql(u8, step.who, worker.id)) return "";
                break :blk step;
            },
        };
        const brief = if (state.brief.items.len == 0)
            clip_brief(state.report.items)
        else
            state.brief.items;
        const result = try planner.set_step(source.db, arena, id, step.n, .{
            .brief = brief,
            .state = if (state.step_done) .done else null,
        }, now);
        const outcome = switch (result) {
            .refused => |why| try step_refused(arena, plan, step, why),
            .ok => |changed| try step_changed(arena, plan, changed),
        };
        return arena.print("P{d} step {d} {f}: brief saved; {s}", .{
            id, step.n, std.json.fmt(step.title, .{}), outcome,
        });
    }
};

fn step_changed(arena: Allocator, plan: planner.Plan, changed: planner.Changed) Allocator.Error![]const u8 {
    if (changed.state != .done) return "still active: end it with plan step when its work is done";
    if (changed.next_active != 0) {
        const next = plan.steps[changed.next_active - 1];
        return arena.print("done; next: step {d} {f} is active", .{ next.n, std.json.fmt(next.title, .{}) });
    }
    if (changed.plan_ended) {
        const total = plan.steps.len;
        var count: u32 = 1;
        for (plan.steps) |step| if (step.state == .done) {
            count += 1;
        };
        return arena.print(
            "done; every step ended: P{d} {f} done ({d}/{d} steps) and removed from the planner",
            .{ plan.id, std.json.fmt(plan.title, .{}), count, total },
        );
    }
    return "done";
}

fn step_refused(
    arena: Allocator,
    plan: planner.Plan,
    step: planner.Step,
    why: planner.Refusal,
) Allocator.Error![]const u8 {
    const reason = switch (why) {
        .unchecked, .failed => blk: {
            for (step.criteria, 1..) |criterion, number| {
                if (criterion.pass == null) break :blk try arena.print("criterion {d} is unchecked.", .{number});
                if (!criterion.pass.?) break :blk if (criterion.note.len == 0)
                    try arena.print("criterion {d} failed.", .{number})
                else
                    try arena.print("criterion {d} failed: {s}.", .{ number, criterion.note });
            }
            break :blk "the step's criteria changed";
        },
        .needs_first => blk: {
            var needed: [planner.PLAN_STEPS_MAX]u32 = undefined;
            const waits = plan.waits_for(step.n);
            var count: u32 = 0;
            for (step.needs) |number| {
                if (waits & (@as(u32, 1) << @intCast(number)) == 0) continue;
                needed[count] = number;
                count += 1;
            }
            break :blk try arena.print("step {d} needs step {f} to end first", .{
                step.n, std.json.fmt(needed[0..count], .{ .whitespace = .minified }),
            });
        },
        else => "planner write failed",
    };
    return arena.print("still active (not done: {s})", .{reason});
}

fn main_step(steps: []const planner.Step) ?planner.Step {
    var only: ?planner.Step = null;
    var count: u32 = 0;
    for (steps) |step| {
        if (step.state != .active) continue;
        if (step.who.len == 0 or std.mem.eql(u8, step.who, "main")) return step;
        only = step;
        count += 1;
    }
    return if (count == 1) only else null;
}

fn clip_brief(report: []const u8) []const u8 {
    var end = @min(report.len, planner.BRIEF_BYTES_MAX);
    if (end < report.len) while (end > 0 and report[end] & 0xc0 == 0x80) {
        end -= 1;
    };
    var lines: u32 = 0;
    for (report[0..end], 0..) |byte, index| {
        if (byte != '\n') continue;
        lines += 1;
        if (lines == 3) return report[0..index];
    }
    return report[0..end];
}

/// The note that replaces the exploration. `dropped`: the messages that left the context; null:
/// a fold came after the checkpoint and they stay. `files`: the files line, or "".
pub fn note(
    arena: std.mem.Allocator,
    dropped: ?usize,
    report: []const u8,
    files: []const u8,
    step: []const u8,
) error{OutOfMemory}![]const u8 {
    const separator: []const u8 = if (files.len > 0) "\n" else "";
    const head = "<system-reminder>Exploration report ";
    const tail = "\n(Rewind done: do not call rewind again.{s}{s}{s})</system-reminder>";
    const step_gap: []const u8 = if (step.len == 0) "" else " ";
    const step_end: []const u8 = if (step.len == 0) "" else ".";
    if (dropped) |count| return arena.print(head ++ "(the {d} messages " ++
        "since the checkpoint left the context):\n{s}{s}{s}" ++
        tail, .{ count, report, separator, files, step_gap, step, step_end });
    return arena.print(head ++ "(kept):\n{s}{s}{s}" ++ tail, .{
        report, separator, files, step_gap, step, step_end,
    });
}

/// The notice for the client after a rewind dropped `messages`: their count and size.
pub fn notice(
    arena: std.mem.Allocator,
    messages: []const types.Message,
) error{OutOfMemory}![]const u8 {
    var chars: usize = 0;
    for (messages) |message| for (message.blocks) |block| {
        chars += switch (block) {
            .text => |text| text.len,
            .skill_text => |skill| skill.text.len,
            .thinking => |thinking| thinking.text.len,
            .redacted_thinking, .image => 0,
            .tool_call => |tool_call| tool_call.args_json.len,
            .tool_result => |result| parts: {
                var sum: usize = 0;
                for (result.parts) |part| sum += switch (part) {
                    .text => |text| text.len,
                    .image => 0,
                };
                break :parts sum;
            },
        };
    };
    // About 4 characters a token.
    return arena.print(
        "Rewound {d} messages (~{d}K tokens) into a report",
        .{ messages.len, chars / 4000 },
    );
}

const EMPTY: std.json.ObjectMap = .empty;

/// The arguments' object; an empty one when they are not a JSON object.
fn object_of(
    arena: std.mem.Allocator,
    args_json: []const u8,
) error{OutOfMemory}!std.json.ObjectMap {
    const value = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        args_json,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return EMPTY,
    };
    return if (value == .object) value.object else EMPTY;
}

fn string_of(value: ?std.json.Value) []const u8 {
    const got = value orelse return "";
    if (got != .string) return "";
    return std.mem.trim(u8, got.string, " \t\r\n");
}

fn bool_of(value: ?std.json.Value) bool {
    const got = value orelse return false;
    return got == .bool and got.bool;
}

const testing = std.testing;

test "rewind: no checkpoint, a checkpoint, an empty report and a report over the limit" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var state: State = .{};
    defer state.deinit(testing.allocator);
    const none = try state.call(testing.allocator, arena, .rewind, "{\"report\":\"x\"}");
    try testing.expect(none.is_error);
    try testing.expectEqualStrings("rewind: no checkpoint (call checkpoint first)", none.text);
    const set = try state.call(
        testing.allocator,
        arena,
        .checkpoint,
        "{\"goal\":\" where is it \"}",
    );
    try testing.expect(!set.is_error);
    try testing.expectEqualStrings(
        "Checkpoint set (where is it). Explore, then call rewind with a report.",
        set.text,
    );
    try testing.expect(state.pending);
    const empty = try state.call(
        testing.allocator,
        arena,
        .rewind,
        "{\"report\":\"  \",\"files\":true}",
    );
    try testing.expect(empty.is_error);
    try testing.expectEqualStrings(
        "rewind: the report is empty (pass {\"report\": \"...\"})",
        empty.text,
    );
    const long = try arena.alloc(u8, REPORT_BYTES_MAX + 1);
    @memset(long, 'a');
    const over = try state.call(
        testing.allocator,
        arena,
        .rewind,
        try arena.print("{{\"report\":\"{s}\"}}", .{long}),
    );
    try testing.expect(over.is_error);
    try testing.expectEqual(@as(usize, 0), state.report.items.len);
}

test "rewind: the report, its files and force flags, and a field named otherwise" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var state: State = .{ .mark = .{ .at = 3 } };
    defer state.deinit(testing.allocator);
    const plain = try state.call(
        testing.allocator,
        arena,
        .rewind,
        "{\"report\":\"bug at parse.zig:42\"}",
    );
    try testing.expectEqualStrings(
        "Rewound to the checkpoint: the report replaces the exploration.",
        plain.text,
    );
    try testing.expectEqualStrings("bug at parse.zig:42", state.report.items);
    try testing.expect(!state.files and !state.force);
    const files = try state.call(
        testing.allocator,
        arena,
        .rewind,
        "{\"report\":\"it failed\",\"files\":true,\"force\":true}",
    );
    try testing.expect(std.mem.find(u8, files.text, "the files go back after this batch") != null);
    try testing.expect(state.files and state.force);
    const other = try state.call(
        testing.allocator,
        arena,
        .rewind,
        "{\"what\":\"found it in a.zig:7\"}",
    );
    try testing.expect(!other.is_error);
    try testing.expectEqualStrings("found it in a.zig:7", state.report.items);
    try testing.expect(!state.files);
}

test "rewind: after a rewind a second call says it is done; a fold keeps the mark as folded" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var state: State = .{ .rewound = true };
    defer state.deinit(testing.allocator);
    const again = try state.call(testing.allocator, arena, .rewind, "{\"report\":\"x\"}");
    try testing.expect(!again.is_error);
    try testing.expect(std.mem.startsWith(u8, again.text, "Already rewound"));
    state.mark = .{ .at = 5 };
    state.folded();
    try testing.expect(state.mark == .folded);
    const kept = try state.call(testing.allocator, arena, .rewind, "{\"report\":\"x\"}");
    try testing.expect(!kept.is_error);
}

test "rewind: the note says how many messages left, or that they stay; the notice counts them" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings(
        "<system-reminder>Exploration report (the 6 messages since the checkpoint left " ++
            "the context):\nr\nFiles: nothing to restore.\n(Rewind done: do not call rewind " ++
            "again.)</system-reminder>",
        try note(arena, 6, "r", "Files: nothing to restore.", ""),
    );
    try testing.expectEqualStrings(
        "<system-reminder>Exploration report (kept):\nr\n" ++
            "(Rewind done: do not call rewind again.)</system-reminder>",
        try note(arena, null, "r", "", ""),
    );
    const big = try arena.alloc(u8, 8000);
    @memset(big, 'x');
    const messages = [_]types.Message{
        .{ .role = .assistant, .blocks = &.{.{ .text = big }} },
        .{ .role = .user, .blocks = &.{.{ .text = "y" }} },
    };
    try testing.expectEqualStrings(
        "Rewound 2 messages (~2K tokens) into a report",
        try notice(arena, &messages),
    );
}
