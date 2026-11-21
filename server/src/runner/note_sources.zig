//! The note sources of a runner's agent: the project hints of the launch folder and the lesson
//! hint of the project's lessons. The other slots give none.

const std = @import("std");
const Allocator = std.mem.Allocator;
const notes = @import("../agent/notes.zig");
const project_notes = @import("../harness/project_notes.zig");
const lesson_hints = @import("../lessons/hints.zig");
const status_push = @import("../workers/status_push.zig");
const sqlite = @import("../store/sqlite.zig");
const Clock = @import("../clock.zig").Clock;

/// The workers' rows of an agent with coordination: project.db, planner.db and its push state.
pub const Workers = struct {
    gpa: Allocator,
    clock: Clock,
    db: sqlite.Db,
    planner_db: sqlite.Db,
    push: status_push.Push,

    pub fn init(gpa: Allocator, clock: Clock, db: sqlite.Db, planner_db: sqlite.Db, me: []const u8) Workers {
        return .{ .gpa = gpa, .clock = clock, .db = db, .planner_db = planner_db, .push = .{ .gpa = gpa, .me = me } };
    }
};

/// Must not move after `sources`: the agent points at it.
pub const NoteSources = struct {
    project_hints: project_notes.Source,
    lesson_hints: lesson_hints.Hints,
    /// Null: no coordination, so no workers.
    workers: ?Workers = null,

    const VTABLE: notes.Sources.VTable = .{
        .nav = notes.Sources.none.vtable.nav,
        .lesson = lesson,
        .project = project,
        .live_children = live_children,
        .status = status,
        .focus = notes.Sources.none.vtable.focus,
    };

    pub fn deinit(note_sources: *NoteSources) void {
        note_sources.lesson_hints.deinit();
        if (note_sources.workers) |*workers| workers.push.deinit();
    }

    pub fn sources(note_sources: *NoteSources) notes.Sources {
        return .{ .context = note_sources, .vtable = &VTABLE };
    }

    fn from(context: *anyopaque) *NoteSources {
        return @ptrCast(@alignCast(context));
    }

    fn lesson(context: *anyopaque, arena: Allocator, call: notes.Call) Allocator.Error![]const u8 {
        return from(context).lesson_hints.hint(arena, call.name, call.args_json, call.text, call.is_error);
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
        return status_push.live_children(arena.allocator(), workers.db, workers.push.me) catch |err| {
            std.log.warn("notes: the workers were not counted: {t}", .{err});
            return 0;
        };
    }

    /// A failed read pushes no line; the next push compares with the last one that worked.
    fn status(context: *anyopaque, arena: Allocator) Allocator.Error![]const u8 {
        const workers = if (from(context).workers) |*workers| workers else return "";
        return workers.push.lines(arena, workers.db, workers.planner_db, workers.clock.wall_ms()) catch |err| switch (err) {
            error.OutOfMemory => |oom| return oom,
            else => |other| {
                std.log.warn("notes: the worker status was not read: {t}", .{other});
                return "";
            },
        };
    }
};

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
    const sources = note_sources.sources();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try workers_db.run_put(db, testing.allocator, &.{ .id = "yw_1", .parent = "sup:s_1", .state = .running }, "s_1", null);
    try testing.expectEqual(1, sources.vtable.live_children(sources.context));
    try testing.expectEqualStrings("", try sources.vtable.status(sources.context, arena));
    try workers_db.run_put(db, testing.allocator, &.{ .id = "yw_1", .parent = "sup:s_1", .state = .sleeping }, "s_1", null);
    clock.wall += status_push.PUSH_MS;
    try testing.expectEqualStrings("[ymir status] yw_1: sleeping", try sources.vtable.status(sources.context, arena));
}

test "note sources: without coordination no worker counts and no status line" {
    var clock: FakeClock = .{ .wall = 10_000 };
    var note_sources: NoteSources = .{
        .project_hints = .{ .io = testing.io, .root = "/nowhere" },
        .lesson_hints = .init(testing.allocator, testing.io, clock.clock(), null, "/nowhere"),
    };
    defer note_sources.deinit();
    const sources = note_sources.sources();
    try testing.expectEqual(0, sources.vtable.live_children(sources.context));
    try testing.expectEqualStrings("", try sources.vtable.status(sources.context, testing.allocator));
}
