//! The note sources of a runner's agent: the project hints of the launch folder, the lesson
//! hint of the project's lessons, the status of its workers (with coordination) and the focus
//! note of a worker or a reviewer. The navigation slot gives none.
//! Must not move after `sources`: the agent points at it.

const NoteSources = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const notes = @import("../agent/notes.zig");
const project_notes = @import("../harness/project_notes.zig");
const Hints = @import("../lessons/hints.zig");
const Push = @import("../workers/status_push.zig");
const sqlite = @import("../store/sqlite.zig");
const worker_db = @import("../workers/db.zig");
const Clock = @import("../clock.zig").Clock;
const FocusState = @import("../agent/focus.zig");
const worker_wire = @import("../workers/wire.zig");

project_hints: project_notes.Source,
lesson_hints: Hints,
/// Null: no coordination, so no workers.
workers: ?Workers = null,
/// Null: a session or a consultant, which gets no focus note.
focus: ?Focus = null,

/// The focus state of a worker or a reviewer, and the run's folder its paths are relative to.
pub const Focus = struct {
    state: FocusState,
    clock: Clock,
    io: std.Io,
    cwd: []const u8,
    /// The `focus` paths of `<cwd>/.ymir/notes.json` join the note; false: the working tree is
    /// not trusted, so none.
    notes: bool = true,
    /// The drift lines for the host: the agent's thread writes them, the runner's loop sends.
    drift: DriftLines = .{},
};

/// The bytes of drift lines that wait for the runner's loop; past them a line is dropped.
const DRIFT_BYTES_MAX = 16 * 1024;

/// The host's drift lines (`workers/wire.zig`) between the agent's thread and the runner's loop.
pub const DriftLines = struct {
    mutex: std.Io.Mutex = .init,
    bytes: [DRIFT_BYTES_MAX]u8 = undefined,
    len: u32 = 0,

    fn put(lines: *DriftLines, io: std.Io, drifts: []const FocusState.Drift) void {
        lines.mutex.lockUncancelable(io);
        defer lines.mutex.unlock(io);
        for (drifts) |drift| {
            var w: std.Io.Writer = .fixed(lines.bytes[lines.len..]);
            worker_wire.write_drift(&w, .{
                .signal = if (drift.signal) |signal| switch (signal) {
                    .idle => .idle,
                    .off_brief => .off_brief,
                    .reread => .reread,
                    .external => .external,
                } else .none,
                .level = drift.level,
                .text = drift.text,
            }) catch |err| switch (err) {
                error.WriteFailed => {
                    std.log.warn("focus: a drift line was dropped: the lines are full", .{});
                    return;
                },
            };
            lines.len += @intCast(w.buffered().len);
        }
    }

    /// Writes the waiting lines to `out` and flushes it.
    pub fn send(
        lines: *DriftLines,
        io: std.Io,
        out: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        lines.mutex.lockUncancelable(io);
        defer lines.mutex.unlock(io);
        if (lines.len == 0) return;
        try out.writeAll(lines.bytes[0..lines.len]);
        lines.len = 0;
        try out.flush();
    }
};

/// The workers' rows of an agent with coordination: project.db, planner.db and its push state.
pub const Workers = struct {
    gpa: Allocator,
    clock: Clock,
    db: sqlite.Db,
    planner_db: sqlite.Db,
    push: Push,

    pub fn init(
        gpa: Allocator,
        clock: Clock,
        db: sqlite.Db,
        planner_db: sqlite.Db,
        me: []const u8,
    ) Workers {
        return .{
            .gpa = gpa,
            .clock = clock,
            .db = db,
            .planner_db = planner_db,
            .push = .{ .gpa = gpa, .me = me },
        };
    }
};

const VTABLE: notes.Sources.VTable = .{
    .nav = notes.Sources.none.vtable.nav,
    .lesson = lesson,
    .project = project,
    .live_children = live_children,
    .status = status,
    .focus = focus_note,
    .take_steers = take_steers,
    .fold_anchor = fold_anchor,
};

pub fn deinit(note_sources: *NoteSources) void {
    note_sources.lesson_hints.deinit();
    if (note_sources.workers) |*workers| workers.push.deinit();
    if (note_sources.focus) |*focus| focus.state.deinit();
}

pub fn sources(note_sources: *NoteSources) notes.Sources {
    return .{ .context = note_sources, .vtable = &VTABLE };
}

fn from(context: *anyopaque) *NoteSources {
    return @ptrCast(@alignCast(context));
}

fn lesson(context: *anyopaque, arena: Allocator, call: notes.Call) Allocator.Error![]const u8 {
    return from(context).lesson_hints.hint(
        arena,
        call.name,
        call.args_json,
        call.text,
        call.is_error,
    );
}

fn project(context: *anyopaque, arena: Allocator, call: notes.Call) Allocator.Error![]const u8 {
    const source = from(context).project_hints.sources();
    return source.vtable.project(source.context, arena, call);
}

/// A failed read counts no workers: the sleep hint is advice, not a fact the turn needs.
fn live_children(context: *anyopaque) u32 {
    const workers = if (from(context).workers) |*workers| workers else return 0;
    var arena: std.heap.ArenaAllocator = .init(workers.gpa);
    defer arena.deinit();
    return Push.live_children(arena.allocator(), workers.db, workers.push.me) catch |err| {
        std.log.warn("notes: the workers were not counted: {t}", .{err});
        return 0;
    };
}

const STEERS_MAX = 64;

fn take_steers(context: *anyopaque, arena: Allocator) Allocator.Error![]const []const u8 {
    const owner = from(context);
    const workers = if (owner.workers) |*workers| workers else return &.{};
    const mail = worker_db.steer_take(workers.db, arena, workers.push.me, STEERS_MAX) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |other| {
                std.log.warn("the supervisor steer was not read: {t}", .{other});
                return &.{};
            },
        };
    const texts = try arena.alloc([]const u8, mail.len);
    for (mail, texts) |message, *text| {
        text.* = message.text;
        if (owner.focus) |*focus| {
            const header_end = std.mem.findScalar(u8, message.text, '\n') orelse continue;
            const task = message.text[header_end + 1 ..];
            try focus.state.rebrief(task, focus.clock.wall_ms());
        }
    }
    return texts;
}

fn fold_anchor(context: *anyopaque) []const u8 {
    const focus = if (from(context).focus) |*focus| focus else return "";
    return focus.state.anchor;
}

fn focus_note(
    context: *anyopaque,
    arena: Allocator,
    calls: []const notes.Call,
) Allocator.Error![]const u8 {
    const focus = if (from(context).focus) |*focus| focus else return "";
    const always = if (focus.notes)
        try project_notes.load_focus(arena, focus.io, focus.cwd)
    else
        &.{};
    var drifts: std.ArrayList(FocusState.Drift) = .empty;
    const line = try focus.state.note(
        arena,
        focus.cwd,
        calls,
        always,
        focus.clock.wall_ms(),
        &drifts,
    );
    if (drifts.items.len > 0) focus.drift.put(focus.io, drifts.items);
    return line;
}

/// A failed read pushes no line; the next push compares with the last one that worked.
fn status(context: *anyopaque, arena: Allocator) Allocator.Error![]const u8 {
    const workers = if (from(context).workers) |*workers| workers else return "";
    return workers.push.lines(
        arena,
        workers.db,
        workers.planner_db,
        workers.clock.wall_ms(),
    ) catch |err| switch (err) {
        error.OutOfMemory => |oom| return oom,
        else => |other| {
            std.log.warn("notes: the worker status was not read: {t}", .{other});
            return "";
        },
    };
}

const testing = std.testing;
const store = @import("../store/store.zig");
const workers_db = @import("../workers/db.zig");
const FakeClock = @import("../clock.zig").FakeClock;

test "note sources: with workers the sleep hint counts the live children and the status lines come" {
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, ":memory:", .read_write, &refusal);
    defer db.close();
    var planner_db = try store.open(.planner, ":memory:", .read_write, &refusal);
    defer planner_db.close();
    var clock: FakeClock = .{ .wall = 10_000 };
    var note_sources: NoteSources = .{
        .project_hints = .{ .io = testing.io, .root = "/nowhere" },
        .lesson_hints = .init(testing.allocator, testing.io, clock.clock(), null, "/nowhere"),
        .workers = .init(testing.allocator, clock.clock(), db, planner_db, "sup:s_1"),
    };
    defer note_sources.deinit();
    const agent_sources = note_sources.sources();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try workers_db.run_put(
        db,
        testing.allocator,
        &.{ .id = "yw_1", .parent = "sup:s_1", .state = .running },
        "s_1",
        null,
    );
    try testing.expectEqual(1, agent_sources.vtable.live_children(agent_sources.context));
    try testing.expectEqualStrings(
        "",
        try agent_sources.vtable.status(agent_sources.context, arena),
    );
    try workers_db.run_put(
        db,
        testing.allocator,
        &.{ .id = "yw_1", .parent = "sup:s_1", .state = .sleeping },
        "s_1",
        null,
    );
    clock.wall += Push.PUSH_MS;
    try testing.expectEqualStrings(
        "[ymir status] yw_1: sleeping",
        try agent_sources.vtable.status(agent_sources.context, arena),
    );
}

test "note sources: a worker's focus state gives the focus note of a batch; without one none" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    // The project keeps docs/ on every task: its reads are not outside the task.
    try tmp.dir.createDirPath(testing.io, ".ymir");
    try tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = project_notes.FILE, .data = "{\"focus\":[\"docs/\"]}" },
    );
    var clock: FakeClock = .{ .wall = 10_000 };
    var note_sources: NoteSources = .{
        .project_hints = .{ .io = testing.io, .root = cwd },
        .lesson_hints = .init(testing.allocator, testing.io, clock.clock(), null, cwd),
        .focus = .{ .state = .init(
            testing.allocator,
            .worker,
            clock.wall,
        ), .clock = clock.clock(), .io = testing.io, .cwd = cwd },
    };
    defer note_sources.deinit();
    try note_sources.focus.?.state.set_anchor("Fix a.zig.");
    const agent_sources = note_sources.sources();
    const docs: notes.Call = .{
        .name = "grep",
        .args_json = "{\"path\":\"docs/x.md\"}",
        .text = "",
        .is_error = false,
    };
    const other: notes.Call = .{
        .name = "grep",
        .args_json = "{\"path\":\"src/b.zig\"}",
        .text = "",
        .is_error = false,
    };
    for (0..FocusState.NOTE_GAP) |_| try testing.expectEqualStrings(
        "",
        try agent_sources.vtable.focus(agent_sources.context, arena, &.{docs}),
    );
    var line: []const u8 = "";
    for (0..24) |_| line = try agent_sources.vtable.focus(agent_sources.context, arena, &.{other});
    try testing.expectEqualStrings("[ymir focus] 24 reads outside the files your task names " ++
        "since your last edit, test or commit; task: Fix a.zig.", line);
    // The crossed level waits as a drift line for the host, sent once.
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try note_sources.focus.?.drift.send(testing.io, &out.writer);
    try testing.expectEqualStrings("{\"type\":\"ymir_drift\",\"signal\":\"off_brief\",\"level\":1," ++
        "\"text\":\"24 reads outside the files your task names since your last edit, test or " ++
        "commit; task: Fix a.zig..\"}\n", out.written());
    const sent = out.written().len;
    try note_sources.focus.?.drift.send(testing.io, &out.writer);
    try testing.expectEqual(sent, out.written().len);
}

test "note sources: without coordination no worker counts and no status line" {
    var clock: FakeClock = .{ .wall = 10_000 };
    var note_sources: NoteSources = .{
        .project_hints = .{ .io = testing.io, .root = "/nowhere" },
        .lesson_hints = .init(testing.allocator, testing.io, clock.clock(), null, "/nowhere"),
    };
    defer note_sources.deinit();
    const agent_sources = note_sources.sources();
    try testing.expectEqual(0, agent_sources.vtable.live_children(agent_sources.context));
    try testing.expectEqualStrings(
        "",
        try agent_sources.vtable.status(agent_sources.context, testing.allocator),
    );
    try testing.expectEqualStrings(
        "",
        try agent_sources.vtable.focus(agent_sources.context, testing.allocator, &.{}),
    );
}
