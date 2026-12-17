//! Checkpoint and rewind. Before an exploration whose details will not matter later, the model
//! marks a checkpoint; when it is done it rewinds with a short report: every message since the
//! checkpoint leaves the context and the report takes their place. The session log keeps every
//! row, so a session read again has the exploration back. A fold after the checkpoint rewrites
//! the history: a rewind then keeps the messages and adds the report only. With `files: true` a
//! rewind also puts back the files changed since the checkpoint (file_undo.zig).
//!
//! A call records what to do with the messages and the files. The agent acts after the batch:
//! a new checkpoint marks the end of the batch's results, and a rewind drops the messages from
//! the mark on. A rewind writes the agent's own active plan step at once: its brief, and its
//! end with `done: true`.

const std = @import("std");
const assert = std.debug.assert;
const types = @import("../providers/types.zig");
const planner = @import("../subagent/planner.zig");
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
            " file:line, decisions, what failed. With an active plan step it also saves the " ++
            "step's brief; done: true ends the step.",
        .schema = "{\"type\":\"object\",\"required\":[\"report\"],\"properties\":{\"report\":{\"" ++
            "type\":\"string\",\"description\":\"what the exploration found, compact\"}," ++
            "\"brief\":{\"type\":\"string\",\"description\":\"for the active plan step: at " ++
            "most 3 lines / 500 chars\"},\"done\":{\"type\":\"boolean\",\"description\":" ++
            "\"also end the active plan step\"}," ++
            "\"files\":{\"type\":\"boolean\",\"description\":\"also put back the files " ++
            "changed since the checkpoint\"},\"force\":{\"type\":\"boolean\"," ++
            "\"description\":\"files: even over changes made outside ymir\"}," ++
            "\"stop_background_jobs\":{\"type\":\"boolean\"," ++
            "\"description\":\"also stop running background jobs (default: false)\"}}}",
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
/// The maximum combined deletes and restores in one file rewind batch.
pub const FILE_BATCH_MAX: usize = 65_536;
const TEMP_RENAME_ATTEMPTS_MAX: u32 = 64;

/// The files line of a rewind with files when the session takes no snapshots.
pub const FILES_OFF = "Files: file snapshots are off in this session; nothing was restored.";

/// What a rewind does with live background and detached processes.
pub const BackgroundJobAction = enum {
    preserve,
    stop,
};

/// Lifecycle state of a tracked background job or dev server.
pub const BackgroundJobState = enum {
    running,
    stopped,
};

/// Policy options for rewind/edit-from-here operations.
/// Defaults restore only tracked workspace files and turn history while
/// preserving live user/agent background processes and dev servers.
pub const RewindOptions = struct {
    /// Restore tracked workspace files changed since the checkpoint.
    restore_files: bool = false,
    /// Overwrite changes made outside ymir when restoring files.
    force_files: bool = false,
    /// Stop live background/detached jobs on rewind. Defaults to false so dev
    /// servers and detached watchers survive edit/rewind.
    stop_background_jobs: bool = false,

    pub fn background_job_action(opts: RewindOptions) BackgroundJobAction {
        return if (opts.stop_background_jobs) .stop else .preserve;
    }
};

/// Applies `opts` to live background job states, returning how many were stopped.
/// Default `RewindOptions` preserves all running jobs and returns 0.
pub fn apply_background_job_policy(
    opts: RewindOptions,
    jobs: []BackgroundJobState,
) usize {
    switch (opts.background_job_action()) {
        .preserve => return 0,
        .stop => {
            var stopped: usize = 0;
            for (jobs) |*job| {
                if (job.* == .running) {
                    job.* = .stopped;
                    stopped += 1;
                }
            }
            return stopped;
        },
    }
}

pub const FileRestoreError = error{
    OutOfMemory,
    InvalidPath,
    BatchTooLarge,
    TempNameExhausted,
    FileSystem,
};

/// One workspace-relative file and its exact pre-checkpoint bytes to restore.
pub const FileRestore = struct {
    path: []const u8,
    content: []const u8,
};

/// A file rewind batch: created paths to delete and tracked files to restore.
pub const FileBatch = struct {
    deletes: []const []const u8 = &.{},
    restores: []const FileRestore = &.{},
};

/// Outcome counts from `apply_file_batch`.
pub const FileBatchReport = struct {
    case_only_renames: usize = 0,
    deleted: usize = 0,
    restored: usize = 0,
    background_jobs: BackgroundJobAction = .preserve,
};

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
    /// What this batch's rewind wrote to the plan step ("": nothing); the note ends with it.
    step_note: std.ArrayList(u8) = .empty,
    /// This batch's rewind puts the files back too; `force`: also over changes outside ymir.
    files: bool = false,
    force: bool = false,
    /// Whether this rewind explicitly opted into stopping live background jobs.
    stop_background_jobs: bool = false,

    pub fn options(state: *const State) RewindOptions {
        return .{
            .restore_files = state.files,
            .force_files = state.force,
            .stop_background_jobs = state.stop_background_jobs,
        };
    }

    pub fn deinit(state: *State, gpa: std.mem.Allocator) void {
        state.report.deinit(gpa);
        state.step_note.deinit(gpa);
        state.* = undefined;
    }

    /// Runs one call: it records what the agent does after the batch, and a rewind writes the
    /// plan step of `plan` (null: no plan step) at `now`. The result text lives in `arena`.
    pub fn call(
        state: *State,
        gpa: std.mem.Allocator,
        arena: std.mem.Allocator,
        name: Name,
        args_json: []const u8,
        plan: ?Plan,
        now: i64,
    ) error{OutOfMemory}!Result {
        const args = try object_of(arena, args_json);
        switch (name) {
            .checkpoint => {
                const goal = string_of(args.get("goal"));
                state.pending = true;
                state.rewound = false;
                const head = try arena.print(
                    "Checkpoint set ({s})",
                    .{goal[0..@min(goal.len, GOAL_BYTES_MAX)]},
                );
                const tail = ". Explore, then call rewind with a report.";
                const source = plan orelse return .{ .text = try arena.print(
                    "{s}{s}",
                    .{ head, tail },
                ) };
                if (try source.own_step_or_none(arena)) |own| return .{ .text = try arena.print(
                    "{s} for P{d} step {d} {f}{s}",
                    .{ head, own.id, own.step.n, std.json.fmt(own.step.title, .{}), tail },
                ) };
                return .{ .text = try arena.print("{s}{s}{s}", .{
                    head, tail, try source.unclear_or_none(arena, false, true),
                }) };
            },
            .rewind => {
                if (state.mark == .none and !state.pending) {
                    // The rewind's own call left the context with the exploration: a model that
                    // did not see it calls it again.
                    if (state.rewound) return .{ .text = "Already rewound: the report is in the " ++
                        "reminder above; go on with the work (checkpoint again for a new " ++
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
                try state.report.ensureTotalCapacity(gpa, report.len);
                state.report.clearRetainingCapacity();
                state.report.appendSliceAssumeCapacity(report);
                state.step_note.clearRetainingCapacity();
                state.files = bool_of(args.get("files"));
                state.force = bool_of(args.get("force"));
                state.stop_background_jobs = bool_of(args.get("stop_background_jobs"));
                const done = bool_of(args.get("done"));
                const text: []const u8 = if (state.files) "Rewound to the checkpoint: the " ++
                    "report replaces the exploration; the files go back after this batch (the " ++
                    "reminder lists them)." else "Rewound to the checkpoint: the report " ++
                    "replaces the exploration.";
                const source = plan orelse return .{ .text = text };
                const own = try source.own_step_or_none(arena) orelse return .{
                    .text = try arena.print("{s}{s}", .{
                        text, try source.unclear_or_none(arena, done, false),
                    }),
                };
                const given = clip_brief(string_of(args.get("brief")));
                const brief = if (given.len == 0) clip_brief(report) else given;
                const step_note = source.save(arena, own, brief, done, now) catch |err|
                    switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => {
                            std.log.warn("rewind: the step brief was not saved: {t}", .{err});
                            return .{ .text = text };
                        },
                    };
                try state.step_note.appendSlice(gpa, step_note);
                return .{ .text = try arena.print("{s} {s}", .{ text, step_note }) };
            },
        }
    }

    /// A fold rewrote the history: the mark's index is gone.
    pub fn folded(state: *State) void {
        if (state.mark == .at) state.mark = .folded;
    }
};

/// Selects the active step at rewind time, not the title in the start prompt. A subagent can
/// write a brief only to the step that still names it as the owner.
pub const Plan = struct {
    db: planner.Db,
    target: union(enum) {
        main: struct { cwd: []const u8, session: []const u8 },
        subagent: struct { id: []const u8, plan: i64, step: u32 },
    },

    /// The step a rewind writes, with its open plan.
    pub const Own = struct { id: i64, plan: planner.Plan, step: planner.Step };

    /// `own_step`; a planner read that fails is logged and gives none.
    fn own_step_or_none(source: Plan, arena: Allocator) error{OutOfMemory}!?Own {
        return source.own_step(arena) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                std.log.warn("rewind: the plan step was not read: {t}", .{err});
                return null;
            },
        };
    }

    /// `unclear`; a planner read that fails is logged and gives "".
    fn unclear_or_none(
        source: Plan,
        arena: Allocator,
        done: bool,
        checkpoint: bool,
    ) error{OutOfMemory}![]const u8 {
        return source.unclear(arena, done, checkpoint) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                std.log.warn("rewind: the open plans were not read: {t}", .{err});
                return "";
            },
        };
    }

    /// The agent's own active step; null: none, or more than one open plan of the session.
    pub fn own_step(source: Plan, arena: Allocator) planner.Error!?Own {
        const id = switch (source.target) {
            .main => |main| blk: {
                var rows = try source.db.prepare(
                    "SELECT id FROM plan WHERE cwd = ?1 AND session = ?2 AND state = 0 LIMIT 2",
                );
                defer rows.finalize();
                try rows.bind_text(1, main.cwd);
                try rows.bind_text(2, main.session);
                if (!try rows.step()) return null;
                const found = rows.column_int(0);
                if (try rows.step()) return null;
                break :blk found;
            },
            .subagent => |subagent| subagent.plan,
        };
        if (id == 0) return null;
        const plan = (try planner.load(source.db, arena, id)) orelse return null;
        if (plan.state != .open) return null;
        const step = switch (source.target) {
            .main => main_step(plan.steps) orelse return null,
            .subagent => |subagent| blk: {
                if (subagent.step == 0 or subagent.step > plan.steps.len) return null;
                const step = plan.steps[subagent.step - 1];
                if (step.state != .active or !std.mem.eql(u8, step.who, subagent.id)) return null;
                break :blk step;
            },
        };
        return .{ .id = id, .plan = plan, .step = step };
    }

    /// Writes the step's brief, and its end when `done`; the text says what changed.
    pub fn save(
        source: Plan,
        arena: Allocator,
        own: Own,
        brief: []const u8,
        done: bool,
        now: i64,
    ) planner.Error![]const u8 {
        const result = try planner.set_step(source.db, arena, own.id, own.step.n, .{
            .brief = brief,
            .state = if (done) .done else null,
        }, now);
        const outcome = switch (result) {
            .refused => |why| try step_refused(arena, own.plan, own.step, why),
            .ok => |changed| try step_changed(arena, own.plan, changed),
        };
        return arena.print("P{d} step {d} {f}: brief saved; {s}", .{
            own.id, own.step.n, std.json.fmt(own.step.title, .{}), outcome,
        });
    }

    /// With more than one open plan of the session a rewind saves nothing to a plan: the
    /// text says so with the call that saves it ("": at most one open plan, or a subagent).
    /// `done`: the call ends the step too; `checkpoint`: said before the rewind.
    pub fn unclear(
        source: Plan,
        arena: Allocator,
        done: bool,
        checkpoint: bool,
    ) planner.Error![]const u8 {
        const main = switch (source.target) {
            .main => |main| main,
            .subagent => return "",
        };
        var rows = try source.db.prepare("SELECT id FROM plan WHERE cwd = ?1 AND session = ?2 " ++
            "AND state = 0 ORDER BY id DESC LIMIT " ++ std.fmt.comptimePrint("{d}", .{OPEN_MAX}));
        defer rows.finalize();
        try rows.bind_text(1, main.cwd);
        try rows.bind_text(2, main.session);
        var ids: [OPEN_MAX]i64 = undefined;
        var count: u32 = 0;
        while (count < OPEN_MAX) : (count += 1) {
            if (!try rows.step()) break;
            ids[count] = rows.column_int(0);
        }
        if (count < 2) return "";
        var list: std.Io.Writer.Allocating = .init(arena);
        for (ids[0..count], 0..) |id, index| {
            const gap: []const u8 = if (index > 0) ", " else "";
            list.writer.print("{s}P{d}", .{ gap, id }) catch return error.OutOfMemory;
        }
        const first = try planner.load(source.db, arena, ids[0]);
        const step = if (first) |plan| main_step(plan.steps) else null;
        const number = if (step) |found| try arena.print("{d}", .{found.n}) else "S";
        const done_text: []const u8 = if (done) " state=done" else "";
        const save_call = try arena.print(
            "plan action=step plan={d} step={s} brief=\"...\"{s}",
            .{ ids[0], number, done_text },
        );
        if (checkpoint) return arena.print(" Your session has {d} open plans ({s}), so the " ++
            "rewind will save nothing to a plan; save its brief yourself: {s} (or plan={d}).", .{
            count, list.written(), save_call, ids[1],
        });
        const not_done: []const u8 = if (done) ", not even the done you asked for" else "";
        return arena.print(" Nothing was saved to a plan{s}: your session has {d} open plans " ++
            "({s}). Save it yourself: {s} (or plan={d}).", .{
            not_done, count, list.written(), save_call, ids[1],
        });
    }
};

/// The most open plans of a session that the unclear text names.
const OPEN_MAX = 20;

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
            .redacted_thinking, .image, .tool_addition, .tool_removal => 0,
            .compaction => |comp| comp.content.len,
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

fn is_path_sep(ch: u8) bool {
    return ch == '/' or ch == '\\';
}

/// Validates that `path` is a safe workspace-relative path with no NUL,
/// absolute prefix, Windows drive letter, or `..` traversal component.
pub fn is_valid_rel_path(path: []const u8) bool {
    if (path.len == 0) return false;
    if (is_path_sep(path[0])) return false;
    if (path.len >= 2 and std.ascii.isAlphabetic(path[0]) and path[1] == ':') return false;
    if (std.mem.findScalar(u8, path, 0) != null) return false;
    var i: usize = 0;
    while (i < path.len) {
        while (i < path.len and is_path_sep(path[i])) : (i += 1) {}
        const start = i;
        while (i < path.len and !is_path_sep(path[i])) : (i += 1) {}
        const seg = path[start..i];
        if (seg.len == 2 and seg[0] == '.' and seg[1] == '.') return false;
    }
    return true;
}

const PathCursor = struct {
    path: []const u8,
    pos: usize = 0,
    emit_sep: bool = false,

    fn next_byte(self: *PathCursor) ?u8 {
        if (self.emit_sep) {
            self.emit_sep = false;
            return '/';
        }
        while (self.pos < self.path.len) {
            // Skip redundant separators and `./` prefixes.
            while (self.pos < self.path.len and is_path_sep(self.path[self.pos])) {
                self.pos += 1;
            }
            if (self.pos >= self.path.len) return null;
            if (self.path[self.pos] == '.' and
                (self.pos + 1 == self.path.len or is_path_sep(self.path[self.pos + 1])))
            {
                self.pos += 1;
                continue;
            }
            const b = self.path[self.pos];
            self.pos += 1;
            if (self.pos < self.path.len and is_path_sep(self.path[self.pos])) {
                // Only emit a separator if a real segment follows.
                var look = self.pos;
                while (look < self.path.len) {
                    while (look < self.path.len and is_path_sep(self.path[look])) : (look += 1) {}
                    if (look >= self.path.len) break;
                    if (self.path[look] == '.' and
                        (look + 1 == self.path.len or is_path_sep(self.path[look + 1])))
                    {
                        look += 1;
                        continue;
                    }
                    self.emit_sep = true;
                    break;
                }
            }
            return b;
        }
        return null;
    }
};

fn paths_eql_normalized(a: []const u8, b: []const u8, ignore_case: bool) bool {
    var ca: PathCursor = .{ .path = a };
    var cb: PathCursor = .{ .path = b };
    while (true) {
        const ba = ca.next_byte();
        const bb = cb.next_byte();
        if (ba == null and bb == null) return true;
        if (ba == null or bb == null) return false;
        const left = if (ignore_case) std.ascii.toLower(ba.?) else ba.?;
        const right = if (ignore_case) std.ascii.toLower(bb.?) else bb.?;
        if (left != right) return false;
    }
}

/// True when two workspace-relative paths normalize to the same path ignoring
/// ASCII letter case and `/` vs `\` separators.
pub fn paths_eql_ignore_case(a: []const u8, b: []const u8) bool {
    return paths_eql_normalized(a, b, true);
}

/// True when two workspace-relative paths normalize to the exact same bytes.
pub fn paths_eql_exact(a: []const u8, b: []const u8) bool {
    return paths_eql_normalized(a, b, false);
}

/// True when deleting `delete_path` and restoring `restore_path` represents a
/// case-only rename collision (`Foo.zig` vs `foo.zig`) that would destroy the
/// restored file on case-insensitive filesystems (macOS APFS, Windows NTFS).
pub fn is_case_only_collision(delete_path: []const u8, restore_path: []const u8) bool {
    return paths_eql_ignore_case(delete_path, restore_path) and
        !paths_eql_exact(delete_path, restore_path);
}

fn dir_name_rel(path: []const u8) []const u8 {
    var idx = path.len;
    while (idx > 0) : (idx -= 1) {
        if (is_path_sep(path[idx - 1])) return path[0 .. idx - 1];
    }
    return "";
}

fn make_sibling_temp_path(
    io: std.Io,
    arena: Allocator,
    root: std.Io.Dir,
    delete_path: []const u8,
    restore_path: []const u8,
    seq: *u64,
) FileRestoreError![]const u8 {
    const parent = dir_name_rel(delete_path);
    var rand_bytes: [6]u8 = undefined;
    for (0..TEMP_RENAME_ATTEMPTS_MAX) |_| {
        io.random(&rand_bytes);
        seq.* += 1;
        const leaf = try arena.print(
            ".ymir-rewind-{d}-{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}.tmp",
            .{
                seq.*,
                rand_bytes[0],
                rand_bytes[1],
                rand_bytes[2],
                rand_bytes[3],
                rand_bytes[4],
                rand_bytes[5],
            },
        );
        const candidate = if (parent.len == 0)
            leaf
        else
            try arena.print("{s}/{s}", .{ parent, leaf });
        if (paths_eql_ignore_case(candidate, delete_path) or
            paths_eql_ignore_case(candidate, restore_path)) continue;
        _ = root.statFile(io, candidate, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return candidate,
            else => continue,
        };
    }
    return error.TempNameExhausted;
}

fn write_restored_file(
    io: std.Io,
    root: std.Io.Dir,
    rel_path: []const u8,
    content: []const u8,
) FileRestoreError!void {
    const parent = dir_name_rel(rel_path);
    if (parent.len > 0) {
        root.createDirPath(io, parent) catch return error.FileSystem;
    }
    var file = root.createFile(io, rel_path, .{ .truncate = true }) catch return error.FileSystem;
    defer file.close(io);
    file.writeStreamingAll(io, content) catch return error.FileSystem;
}

/// Applies a file rewind batch safely on both case-sensitive and
/// case-insensitive (macOS APFS / Windows NTFS) filesystems:
/// 1. Case-only rename pairs (`foo.zig` -> `Foo.zig`) execute via a unique
///    sibling temporary rename before creating the target with exact casing.
/// 2. Plain deletes run only for paths that do not collide case-insensitively
///    with any restore target.
/// 3. Remaining restores run after plain deletes; no delete ever runs after
///    restores complete.
pub fn apply_file_batch(
    io: std.Io,
    gpa: Allocator,
    root: std.Io.Dir,
    batch: FileBatch,
    opts: RewindOptions,
) FileRestoreError!FileBatchReport {
    const total = std.math.add(usize, batch.deletes.len, batch.restores.len) catch
        return error.BatchTooLarge;
    if (total > FILE_BATCH_MAX) return error.BatchTooLarge;
    for (batch.deletes) |path| {
        if (!is_valid_rel_path(path)) return error.InvalidPath;
    }
    for (batch.restores) |item| {
        if (!is_valid_rel_path(item.path)) return error.InvalidPath;
    }

    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();

    const delete_handled = try arena.alloc(bool, batch.deletes.len);
    @memset(delete_handled, false);
    const restore_handled = try arena.alloc(bool, batch.restores.len);
    @memset(restore_handled, false);

    var report: FileBatchReport = .{
        .background_jobs = opts.background_job_action(),
    };
    var temp_seq: u64 = 0;

    const MovedTemp = struct {
        orig: []const u8,
        temp: []const u8,
    };

    // Phase 1: handle case-only rename pairs cleanly via sibling temp rename
    // BEFORE and SEPARATE from plain deletes so target casing + content survive.
    for (batch.restores, 0..) |restore, r_idx| {
        var moved: std.ArrayList(MovedTemp) = .empty;
        var has_case_collision = false;
        for (batch.deletes, 0..) |del_path, d_idx| {
            if (delete_handled[d_idx]) continue;
            if (paths_eql_exact(del_path, restore.path)) {
                delete_handled[d_idx] = true;
                continue;
            }
            if (!is_case_only_collision(del_path, restore.path)) continue;
            has_case_collision = true;
            delete_handled[d_idx] = true;
            const tmp_path = try make_sibling_temp_path(
                io,
                arena,
                root,
                del_path,
                restore.path,
                &temp_seq,
            );
            root.rename(del_path, root, tmp_path, io) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => {
                    for (moved.items) |m| {
                        root.rename(m.temp, root, m.orig, io) catch |rb_err| {
                            std.log.warn("rewind: temp rollback failed: {t}", .{rb_err});
                        };
                    }
                    return error.FileSystem;
                },
            };
            try moved.append(arena, .{ .orig = del_path, .temp = tmp_path });
        }
        if (!has_case_collision) continue;

        write_restored_file(io, root, restore.path, restore.content) catch |err| {
            for (moved.items) |m| {
                root.rename(m.temp, root, m.orig, io) catch |rb_err| {
                    std.log.warn("rewind: temp rollback failed: {t}", .{rb_err});
                };
            }
            return err;
        };
        for (moved.items) |m| {
            root.deleteFile(io, m.temp) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return error.FileSystem,
            };
        }
        restore_handled[r_idx] = true;
        report.case_only_renames += 1;
        report.restored += 1;
    }

    // Phase 2: plain deletes only for paths that never collide with a restore.
    for (batch.deletes, 0..) |del_path, d_idx| {
        if (delete_handled[d_idx]) continue;
        for (batch.restores) |restore| {
            assert(!paths_eql_ignore_case(del_path, restore.path));
        }
        root.deleteFile(io, del_path) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return error.FileSystem,
        };
        report.deleted += 1;
    }

    // Phase 3: remaining restores (no case-only delete collision).
    for (batch.restores, 0..) |restore, r_idx| {
        if (restore_handled[r_idx]) continue;
        try write_restored_file(io, root, restore.path, restore.content);
        report.restored += 1;
    }

    return report;
}

const testing = std.testing;

test "rewind: no checkpoint, a checkpoint, an empty report and a report over the limit" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var state: State = .{};
    defer state.deinit(testing.allocator);
    const none = try state.call(testing.allocator, arena, .rewind, "{\"report\":\"x\"}", null, 0);
    try testing.expect(none.is_error);
    try testing.expectEqualStrings("rewind: no checkpoint (call checkpoint first)", none.text);
    const set = try state.call(
        testing.allocator,
        arena,
        .checkpoint,
        "{\"goal\":\" where is it \"}",
        null,
        0,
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
        null,
        0,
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
        null,
        0,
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
        null,
        0,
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
        null,
        0,
    );
    try testing.expect(std.mem.find(u8, files.text, "the files go back after this batch") != null);
    try testing.expect(state.files and state.force);
    const other = try state.call(
        testing.allocator,
        arena,
        .rewind,
        "{\"what\":\"found it in a.zig:7\"}",
        null,
        0,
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
    const again = try state.call(testing.allocator, arena, .rewind, "{\"report\":\"x\"}", null, 0);
    try testing.expect(!again.is_error);
    try testing.expect(std.mem.startsWith(u8, again.text, "Already rewound"));
    state.mark = .{ .at = 5 };
    state.folded();
    try testing.expect(state.mark == .folded);
    const kept = try state.call(testing.allocator, arena, .rewind, "{\"report\":\"x\"}", null, 0);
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

/// A plan id from `created`, or the test fails.
fn created(result: planner.Result(i64)) !i64 {
    return switch (result) {
        .ok => |id| id,
        .refused => error.TestUnexpectedResult,
    };
}

fn open_planner() !planner.Db {
    const store = @import("../store/store.zig");
    var refusal: store.Refusal = .{};
    return store.open(.planner, ":memory:", .read_write, &refusal);
}

test "rewind: with two open plans nothing is saved; checkpoint and rewind name the call" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var db = try open_planner();
    defer db.close();
    const old_steps: []const planner.StepIn = &.{.{ .title = "A" }};
    const old = try created(try planner.create(db, "/p", "s_1", "Old", "", old_steps, 1));
    _ = try created(try planner.add_entry(db, old, 1, .report, .none, "work", "main", 2));
    const new = try created(try planner.create(db, "/p", "s_1", "New", "", &.{
        .{ .title = "B" },
        .{ .title = "C" },
    }, 3));
    const plan: Plan = .{ .db = db, .target = .{ .main = .{ .cwd = "/p", .session = "s_1" } } };
    var state: State = .{};
    defer state.deinit(testing.allocator);

    const gpa = testing.allocator;
    const set = try state.call(gpa, arena, .checkpoint, "{\"goal\":\"study\"}", plan, 4);
    try testing.expectEqualStrings(try arena.print("Checkpoint set (study). Explore, then call " ++
        "rewind with a report. Your session has 2 open plans (P{d}, P{d}), so the rewind will " ++
        "save nothing to a plan; save its brief yourself: plan action=step plan={d} step=1 " ++
        "brief=\"...\" (or plan={d}).", .{ new, old, new, old }), set.text);
    const done = try state.call(
        testing.allocator,
        arena,
        .rewind,
        "{\"report\":\"found it\",\"done\":true}",
        plan,
        5,
    );
    const expected = try arena.print("Rewound to the checkpoint: the report " ++
        "replaces the exploration. Nothing was saved to a plan, not even the done you asked " ++
        "for: your session has 2 open plans (P{d}, P{d}). Save it yourself: plan action=step " ++
        "plan={d} step=1 brief=\"...\" state=done (or plan={d}).", .{ new, old, new, old });
    try testing.expectEqualStrings(expected, done.text);
    try testing.expectEqual(@as(usize, 0), state.step_note.items.len);
    const again = try state.call(gpa, arena, .rewind, "{\"report\":\"again\"}", plan, 6);
    const unsaved = "Nothing was saved to a plan: your session";
    try testing.expect(std.mem.find(u8, again.text, unsaved) != null);
    try testing.expect(std.mem.find(u8, again.text, "state=done") == null);
    for ([_]i64{ old, new }) |id| {
        const saved = (try planner.load(db, arena, id)).?;
        for (saved.steps) |step| {
            try testing.expectEqualStrings("", step.brief);
            try testing.expect(step.state != .done);
        }
    }
}

test "rewind: the own plan's step is named at the checkpoint and written at the rewind" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var db = try open_planner();
    defer db.close();
    const id = try created(try planner.create(db, "/p", "s_1", "Plan", "", &.{
        .{ .title = "Explore" },
        .{ .title = "Continue", .needs = &.{1} },
    }, 1));
    const plan: Plan = .{ .db = db, .target = .{ .main = .{ .cwd = "/p", .session = "s_1" } } };
    // Another session's agent has no plan of its own: it binds to none.
    const other: Plan = .{ .db = db, .target = .{ .main = .{ .cwd = "/p", .session = "s_2" } } };
    var state: State = .{};
    defer state.deinit(testing.allocator);

    const gpa = testing.allocator;
    const unbound = try state.call(gpa, arena, .checkpoint, "{\"goal\":\"study\"}", other, 2);
    try testing.expectEqualStrings(
        "Checkpoint set (study). Explore, then call rewind with a report.",
        unbound.text,
    );
    _ = try state.call(testing.allocator, arena, .rewind, "{\"report\":\"notes\"}", other, 3);
    try testing.expectEqualStrings("", (try planner.load(db, arena, id)).?.steps[0].brief);

    const set = try state.call(gpa, arena, .checkpoint, "{\"goal\":\"plan\"}", plan, 4);
    try testing.expectEqualStrings(try arena.print("Checkpoint set (plan) for P{d} step 1 " ++
        "\"Explore\". Explore, then call rewind with a report.", .{id}), set.text);
    const kept = try state.call(gpa, arena, .rewind, "{\"report\":\"found it\"}", plan, 5);
    const note_text = try arena.print("P{d} step 1 \"Explore\": brief saved; still active: end " ++
        "it with plan step when its work is done", .{id});
    try testing.expectEqualStrings(try arena.print("Rewound to the checkpoint: the report " ++
        "replaces the exploration. {s}", .{note_text}), kept.text);
    try testing.expectEqualStrings(note_text, state.step_note.items);
    const ended = try state.call(
        testing.allocator,
        arena,
        .rewind,
        "{\"report\":\"all of it\",\"brief\":\"short\",\"done\":true}",
        plan,
        6,
    );
    try testing.expectEqualStrings(try arena.print("Rewound to the checkpoint: the report " ++
        "replaces the exploration. P{d} step 1 \"Explore\": brief saved; done; next: step 2 " ++
        "\"Continue\" is active", .{id}), ended.text);
    const saved = (try planner.load(db, arena, id)).?;
    try testing.expectEqualStrings("short", saved.steps[0].brief);
    try testing.expectEqual(planner.StepState.done, saved.steps[0].state);
}

fn expect_exact_entry_name(
    io: std.Io,
    dir: std.Io.Dir,
    expected_name: []const u8,
) !void {
    var iter = dir.iterate();
    var found_exact = false;
    while (try iter.next(io)) |entry| {
        if (std.mem.eql(u8, entry.name, expected_name)) {
            found_exact = true;
            continue;
        }
        try testing.expect(!paths_eql_ignore_case(entry.name, expected_name));
    }
    try testing.expect(found_exact);
}

test "rewind: case-only collision detection normalizes separators and case" {
    try testing.expect(is_case_only_collision("foo.zig", "Foo.zig"));
    try testing.expect(is_case_only_collision("dir/bar.txt", "dir/Bar.txt"));
    try testing.expect(is_case_only_collision("./dir\\bar.txt", "dir/Bar.txt"));
    try testing.expect(!is_case_only_collision("Foo.zig", "Foo.zig"));
    try testing.expect(!is_case_only_collision("./Foo.zig", "Foo.zig"));
    try testing.expect(!is_case_only_collision("foo.zig", "bar.zig"));

    try testing.expect(is_valid_rel_path("Foo.zig"));
    try testing.expect(is_valid_rel_path("dir/Bar.txt"));
    try testing.expect(!is_valid_rel_path(""));
    try testing.expect(!is_valid_rel_path("/abs/path"));
    try testing.expect(!is_valid_rel_path("C:\\win\\path"));
    try testing.expect(!is_valid_rel_path("../escape.txt"));
    try testing.expect(!is_valid_rel_path("dir/../escape.txt"));
}

test "rewind: case-only rename restores exact casing and content on disk" {
    const io = testing.io;
    const gpa = testing.allocator;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    // Simulate a turn that renamed Foo.zig -> foo.zig and dir/Bar.txt -> dir/bar.txt,
    // modified their bytes, created extra.txt, and edited keep.txt.
    try tmp.dir.createDirPath(io, "dir");
    {
        var f1 = try tmp.dir.createFile(io, "foo.zig", .{ .truncate = true });
        defer f1.close(io);
        try f1.writeStreamingAll(io, "modified lowercase foo\n");

        var f2 = try tmp.dir.createFile(io, "dir/bar.txt", .{ .truncate = true });
        defer f2.close(io);
        try f2.writeStreamingAll(io, "modified lowercase bar\n");

        var f3 = try tmp.dir.createFile(io, "extra.txt", .{ .truncate = true });
        defer f3.close(io);
        try f3.writeStreamingAll(io, "delete me\n");

        var f4 = try tmp.dir.createFile(io, "keep.txt", .{ .truncate = true });
        defer f4.close(io);
        try f4.writeStreamingAll(io, "edited keep\n");
    }

    const report = try apply_file_batch(io, gpa, tmp.dir, .{
        .deletes = &.{ "foo.zig", "dir/bar.txt", "extra.txt" },
        .restores = &.{
            .{ .path = "Foo.zig", .content = "original Foo.zig content\n" },
            .{ .path = "dir/Bar.txt", .content = "original Bar.txt content\n" },
            .{ .path = "keep.txt", .content = "original keep\n" },
        },
    }, .{});

    try testing.expectEqual(@as(usize, 2), report.case_only_renames);
    try testing.expectEqual(@as(usize, 1), report.deleted);
    try testing.expectEqual(@as(usize, 3), report.restored);
    try testing.expectEqual(BackgroundJobAction.preserve, report.background_jobs);

    // Exact directory entry casing must survive even on case-insensitive macOS APFS / NTFS.
    try expect_exact_entry_name(io, tmp.dir, "Foo.zig");
    var sub = try tmp.dir.openDir(io, "dir", .{ .iterate = true });
    defer sub.close(io);
    try expect_exact_entry_name(io, sub, "Bar.txt");

    // Exact original content must survive and plain deletes must be removed.
    const foo_bytes = try tmp.dir.readFileAlloc(io, "Foo.zig", gpa, .limited(4096));
    defer gpa.free(foo_bytes);
    try testing.expectEqualStrings("original Foo.zig content\n", foo_bytes);

    const bar_bytes = try tmp.dir.readFileAlloc(io, "dir/Bar.txt", gpa, .limited(4096));
    defer gpa.free(bar_bytes);
    try testing.expectEqualStrings("original Bar.txt content\n", bar_bytes);

    const keep_bytes = try tmp.dir.readFileAlloc(io, "keep.txt", gpa, .limited(4096));
    defer gpa.free(keep_bytes);
    try testing.expectEqualStrings("original keep\n", keep_bytes);

    try testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(io, "extra.txt", .{ .follow_symlinks = false }),
    );

    // Verify no sibling temporary files remain in root or subdir.
    var root_iter = tmp.dir.iterate();
    while (try root_iter.next(io)) |entry| {
        try testing.expect(!std.mem.startsWith(u8, entry.name, ".ymir-rewind-"));
    }
    var sub_iter = sub.iterate();
    while (try sub_iter.next(io)) |entry| {
        try testing.expect(!std.mem.startsWith(u8, entry.name, ".ymir-rewind-"));
    }

    // Invalid paths are rejected before modifying disk state.
    try testing.expectError(
        error.InvalidPath,
        apply_file_batch(io, gpa, tmp.dir, .{
            .deletes = &.{"../outside.txt"},
        }, .{}),
    );
}

test "rewind: default RewindOptions preserves background jobs and opt-in stops them" {
    const default_opts: RewindOptions = .{};
    try testing.expect(!default_opts.stop_background_jobs);
    try testing.expectEqual(BackgroundJobAction.preserve, default_opts.background_job_action());

    var jobs = [_]BackgroundJobState{ .running, .running, .stopped };
    try testing.expectEqual(@as(usize, 0), apply_background_job_policy(default_opts, &jobs));
    try testing.expectEqual(BackgroundJobState.running, jobs[0]);
    try testing.expectEqual(BackgroundJobState.running, jobs[1]);
    try testing.expectEqual(BackgroundJobState.stopped, jobs[2]);

    const opt_in: RewindOptions = .{ .stop_background_jobs = true };
    try testing.expectEqual(BackgroundJobAction.stop, opt_in.background_job_action());
    try testing.expectEqual(@as(usize, 2), apply_background_job_policy(opt_in, &jobs));
    try testing.expectEqual(BackgroundJobState.stopped, jobs[0]);
    try testing.expectEqual(BackgroundJobState.stopped, jobs[1]);

    // State.call defaults to preserving background jobs and supports explicit opt-in.
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var state: State = .{ .mark = .{ .at = 2 } };
    defer state.deinit(testing.allocator);

    const preserved = try state.call(
        testing.allocator,
        arena,
        .rewind,
        "{\"report\":\"checked\",\"files\":true}",
        null,
        0,
    );
    try testing.expect(!preserved.is_error);
    try testing.expect(!state.options().stop_background_jobs);
    try testing.expectEqual(BackgroundJobAction.preserve, state.options().background_job_action());

    const stopped = try state.call(
        testing.allocator,
        arena,
        .rewind,
        "{\"report\":\"reset\",\"files\":true,\"stop_background_jobs\":true}",
        null,
        0,
    );
    try testing.expect(!stopped.is_error);
    try testing.expect(state.options().stop_background_jobs);
    try testing.expectEqual(BackgroundJobAction.stop, state.options().background_job_action());

    // A later rewind without the flag resets back to preserving background jobs.
    const reset_default = try state.call(
        testing.allocator,
        arena,
        .rewind,
        "{\"report\":\"again\"}",
        null,
        0,
    );
    try testing.expect(!reset_default.is_error);
    try testing.expect(!state.options().stop_background_jobs);
}
