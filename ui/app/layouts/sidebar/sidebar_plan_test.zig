const std = @import("std");
const state_file = @import("../../state/state.zig");
const sidebar_plan = @import("sidebar_plan.zig");

const testing = std.testing;
const gpa = testing.allocator;
const Project = sidebar_plan.Project;
const SettledRef = sidebar_plan.SettledRef;

/// A project whose sessions are "/s/<cwd>/<name>", listed newest first.
fn project(arena: std.mem.Allocator, cwd: []const u8, names: []const []const u8) !Project {
    const sessions = try arena.alloc(sidebar_plan.SessionRef, names.len);
    for (sessions, names) |*session, name| {
        session.* = .{ .path = try std.mem.concat(arena, u8, &.{ "/s/", cwd, "/", name }) };
    }
    return .{
        .cwd = cwd,
        .dir = try std.mem.concat(arena, u8, &.{ "/s/", cwd }),
        .sessions = sessions,
    };
}

fn path(projects: []const Project, ref: SettledRef) []const u8 {
    return projects[ref.project].sessions[ref.session].path;
}

fn expect_rows(expected: []const u32, rows: []const u32) !void {
    try testing.expectEqualSlices(u32, expected, rows);
}

fn jump_of(the_plan: sidebar_plan.Plan, jump: *std.ArrayList(SettledRef)) ![]const SettledRef {
    try sidebar_plan.jump_list(gpa, jump, the_plan);
    return jump.items;
}

test "state sidebar: rows, more and folds" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // a: 8 recent sessions; b: 2 recent; c: old (unfolded like all: only the user folds a
    // project).
    const projects = [_]Project{
        try project(arena, "a", &.{ "x0", "x1", "x2", "x3", "x4", "x5", "x6", "x7" }),
        try project(arena, "b", &.{ "y0", "y1" }),
        try project(arena, "c", &.{"z0"}),
    };
    var s = state_file.defaults(.{});
    defer s.deinit(gpa);
    var p = try sidebar_plan.plan(arena, &s, &projects, .{ .launch_dir = "a" });
    try testing.expectEqual(3, p.projects.len); // every project is listed
    try expect_rows(&.{ 0, 1, 2, 3, 4 }, p.projects[0].rows);
    try testing.expectEqual(3, p.projects[0].more);
    try testing.expectEqual(0, p.projects[1].more);
    try testing.expect(!p.projects[2].folded);
    try testing.expectEqual(1, p.projects[2].rows.len);
    var jump: std.ArrayList(SettledRef) = .empty;
    defer jump.deinit(gpa);
    const listed = try jump_of(p, &jump);
    try testing.expectEqual(8, listed.len);
    try testing.expectEqualStrings("/s/b/y0", path(&projects, listed[5]));

    // An open session past the limit is listed; "Show more" raises the limit; a toggle flips
    // a fold.
    p = try sidebar_plan.plan(arena, &s, &projects, .{
        .launch_dir = "a",
        .keep = &.{"/s/a/x7"},
        .toggled = &.{ "c", "b" },
        .shown = &.{.{ .key = "a", .rows = 6 }},
    });
    try expect_rows(&.{ 0, 1, 2, 3, 4, 5, 7 }, p.projects[0].rows);
    try testing.expectEqual(1, p.projects[0].more);
    try testing.expect(p.projects[1].folded);
    try testing.expect(p.projects[2].folded);
    try testing.expectEqual(0, p.projects[2].rows.len);

    // A folded project still lists the open session; opening another project's session folds
    // nothing.
    p = try sidebar_plan.plan(arena, &s, &projects, .{
        .current = "/s/b/y1",
        .launch_dir = "a",
        .toggled = &.{"b"},
    });
    try expect_rows(&.{1}, p.projects[1].rows);
    try testing.expectEqual(0, p.projects[1].more);
    p = try sidebar_plan.plan(arena, &s, &projects, .{ .current = "/s/c/z0", .launch_dir = "a" });
    for (p.projects) |rows| try testing.expect(!rows.folded);
}

test "state sidebar: only active, and hidden sessions" {
    // "Only active": the sessions open in an agent and the one on screen; projects without one
    // go. Hidden sessions never show, but the one on screen.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const projects = [_]Project{
        try project(arena, "a", &.{ "x0", "x1", "x2" }),
        try project(arena, "b", &.{"y0"}),
        try project(arena, "c", &.{"z0"}),
    };
    var s = state_file.defaults(.{});
    defer s.deinit(gpa);
    try state_file.add_pin(gpa, &s.hidden_sessions, "/s/a/x1");
    try state_file.add_pin(gpa, &s.hidden_sessions, "/s/c/z0");
    var p = try sidebar_plan.plan(arena, &s, &projects, .{ .launch_dir = "a" });
    try expect_rows(&.{ 0, 2 }, p.projects[0].rows);
    try testing.expectEqual(0, p.projects[2].rows.len);
    p = try sidebar_plan.plan(arena, &s, &projects, .{ .current = "/s/c/z0", .launch_dir = "a" });
    try expect_rows(&.{0}, p.projects[2].rows); // on screen: listed anyway
    p = try sidebar_plan.plan(arena, &s, &projects, .{
        .current = "/s/a/x2",
        .launch_dir = "a",
        .keep = &.{ "/s/b/y0", "/s/a/x1" },
        .active_only = true,
    });
    try testing.expectEqual(2, p.projects.len); // c has none open
    try expect_rows(&.{2}, p.projects[0].rows); // x1 is open but hidden
    try testing.expectEqual(0, p.projects[0].more);
    try expect_rows(&.{0}, p.projects[1].rows);
}

test "state sidebar: pins" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const projects = [_]Project{
        try project(arena, "a", &.{"x0"}),
        try project(arena, "b", &.{"y0"}),
        try project(arena, "c", &.{ "z0", "z1" }),
    };
    var s = state_file.defaults(.{});
    defer s.deinit(gpa);
    _ = try state_file.toggle_pin(gpa, &s.pinned_projects, "c");
    _ = try state_file.toggle_pin(gpa, &s.pinned_sessions, "/s/b/y0");
    _ = try state_file.toggle_pin(gpa, &s.pinned_sessions, "/s/a/x0");
    _ = try state_file.toggle_pin(gpa, &s.pinned_sessions, "/s/gone/q"); // not listed: skipped
    const p = try sidebar_plan.plan(arena, &s, &projects, .{ .launch_dir = "a" });
    // The pinned sessions in pin order, then the pinned project first; pinned sessions also stay
    // in their project groups for nested workflows/subagents while jump_list stays deduplicated.
    try testing.expectEqual(2, p.pins.len);
    try testing.expectEqualStrings("/s/b/y0", path(&projects, p.pins[0]));
    try testing.expectEqualStrings("/s/a/x0", path(&projects, p.pins[1]));
    try testing.expectEqual(2, p.projects[0].project);
    try testing.expect(p.projects[0].pinned);
    try testing.expectEqual(1, p.projects[1].rows.len);
    var jump: std.ArrayList(SettledRef) = .empty;
    defer jump.deinit(gpa);
    const listed = try jump_of(p, &jump);
    try testing.expectEqual(4, listed.len); // Pinned first, then c (no duplicates)
    try testing.expectEqualStrings("/s/b/y0", path(&projects, listed[0]));
}

test "state sidebar: a prune forgets the files that are gone" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const projects = [_]Project{
        try project(arena, "a", &.{"x0"}), // read, one session
        .{
            .cwd = "e",
            .dir = "/s/e",
            .sessions = &.{},
        }, // read but empty (unreadable?): judges nothing
    };
    var s = state_file.defaults(.{});
    defer s.deinit(gpa);
    for ([_][]const u8{ "/s/a/x0", "/s/a/old", "/s/e/f", "/other/proj/f", "/s/a/new" }) |file| {
        _ = try state_file.toggle_pin(gpa, &s.pinned_sessions, file);
        try state_file.mark_visited(gpa, &s, file, 5);
    }
    _ = try state_file.toggle_pin(gpa, &s.pinned_projects, "/p/never-pruned");
    try testing.expect(sidebar_plan.prune(gpa, &s, &projects, "/s/a/new"));
    const expected = [_][]const u8{ "/s/a/x0", "/s/e/f", "/other/proj/f", "/s/a/new" };
    try testing.expectEqual(expected.len, s.pinned_sessions.items.len);
    for (expected, s.pinned_sessions.items) |want, got| try testing.expectEqualStrings(want, got);
    try testing.expectEqual(4, s.last_visited.count());
    try testing.expect(!s.last_visited.contains("/s/a/old"));
    try testing.expectEqual(1, s.pinned_projects.items.len);
    try testing.expect(
        !sidebar_plan.prune(gpa, &s, &projects, "/s/a/new"),
    ); // nothing more to forget
}

test "state sidebar: hidden projects leave the sidebar" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const projects = [_]Project{
        try project(arena, "a", &.{ "x0", "x1" }),
        try project(arena, "b", &.{ "y0", "y1" }),
        try project(arena, "c", &.{ "z0", "z1" }),
    };
    var s = state_file.defaults(.{});
    defer s.deinit(gpa);
    try state_file.add_pin(gpa, &s.hidden_projects, "b");
    try state_file.add_pin(gpa, &s.hidden_projects, "c");
    try state_file.add_pin(gpa, &s.pinned_projects, "c"); // hidden wins over pinned
    // A pinned session of a hidden project is not listed either.
    try state_file.add_pin(gpa, &s.pinned_sessions, "/s/b/y0");
    const p = try sidebar_plan.plan(arena, &s, &projects, .{ .launch_dir = "a" });
    try testing.expectEqual(0, p.pins.len);
    try testing.expectEqual(1, p.projects.len);
    try testing.expectEqual(0, p.projects[0].project);
    var jump: std.ArrayList(SettledRef) = .empty;
    defer jump.deinit(gpa);
    const listed = try jump_of(p, &jump);
    try testing.expectEqual(2, listed.len); // Cmd+N: x0, x1
    for (listed) |ref| try testing.expectEqualStrings("a", projects[ref.project].cwd);

    // The open project is listed even when hidden.
    const p2 = try sidebar_plan.plan(arena, &s, &projects, .{ .launch_dir = "b" });
    try testing.expectEqual(2, p2.projects.len);
    try testing.expectEqual(1, p2.pins.len);
}

test "state sidebar: No Project" {
    // Folders that are not a project go to No Project, newest first across them; folded until
    // the user opens it.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const projects = [_]Project{
        try project(arena, "a", &.{"x0"}),
        try project(arena, "home", &.{ "h0", "h1" }),
        try project(arena, "tmp", &.{"t0"}),
        try project(arena, "gone", &.{"g0"}),
    };
    var s = state_file.defaults(.{});
    defer s.deinit(gpa);
    try state_file.add_pin(
        gpa,
        &s.projects,
        "a",
    ); // the project list hides the others: not No Project's
    try state_file.add_pin(gpa, &s.hidden_projects, "gone");
    const loose = [_]bool{ false, true, true, true };
    var p = try sidebar_plan.plan(arena, &s, &projects, .{ .launch_dir = "a", .loose = &loose });
    try testing.expectEqual(1, p.projects.len);
    try testing.expect(p.loose.folded);
    try testing.expectEqual(3, p.loose.count); // "gone" is hidden on purpose
    try testing.expectEqual(0, p.loose.rows.len);
    p = try sidebar_plan.plan(arena, &s, &projects, .{
        .launch_dir = "a",
        .loose = &loose,
        .toggled = &.{sidebar_plan.NO_PROJECT},
    });
    try testing.expect(!p.loose.folded);
    try testing.expectEqual(3, p.loose.rows.len);
    // Newest created first: by the file name (the agent's creation time), not the last write.
    try testing.expectEqualStrings("/s/tmp/t0", path(&projects, p.loose.rows[0]));
    try testing.expectEqualStrings("/s/home/h1", path(&projects, p.loose.rows[1]));
    var jump: std.ArrayList(SettledRef) = .empty;
    defer jump.deinit(gpa);
    const listed = try jump_of(p, &jump);
    try testing.expectEqual(4, listed.len);
    p = try sidebar_plan.plan(arena, &s, &projects, .{
        .current = "/s/tmp/t0",
        .launch_dir = "a",
        .loose = &loose,
    });
    // The fold never follows the open session (it is listed anyway).
    try testing.expect(p.loose.folded);
    try testing.expectEqual(1, p.loose.rows.len);
    // The launch folder is a folder of its own even when it is not a project.
    p = try sidebar_plan.plan(arena, &s, &projects, .{ .launch_dir = "home", .loose = &loose });
    try testing.expectEqual(2, p.projects.len);
    try testing.expectEqual(1, p.loose.count);
}

test "state sidebar: the jump step" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const projects = [_]Project{
        try project(arena, "a", &.{ "x0", "x1" }),
        try project(arena, "b", &.{"y0"}),
    };
    const jump = [_]SettledRef{
        .{ .project = 0, .session = 0 },
        .{ .project = 0, .session = 1 },
        .{ .project = 1, .session = 0 },
    };
    try testing.expectEqual(2, sidebar_plan.jump_step(&jump, &projects, "/s/a/x1", .next).?);
    try testing.expectEqual(
        0,
        sidebar_plan.jump_step(&jump, &projects, "/s/b/y0", .next).?,
    ); // it wraps
    try testing.expectEqual(2, sidebar_plan.jump_step(&jump, &projects, "/s/a/x0", .previous).?);
    // A new session: the first row, or the last going back.
    try testing.expectEqual(0, sidebar_plan.jump_step(&jump, &projects, "", .next).?);
    try testing.expectEqual(2, sidebar_plan.jump_step(&jump, &projects, "", .previous).?);
    try testing.expect(sidebar_plan.jump_step(&.{}, &projects, "/s/a/x0", .next) == null);
}

test "state sidebar: the user's folds" {
    // The user's fold beats the default either way.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const projects = [_]Project{
        try project(arena, "a", &.{"x0"}),
        try project(arena, "c", &.{"z0"}),
    };
    var s = state_file.defaults(.{});
    defer s.deinit(gpa);
    try state_file.set_folded(gpa, &s, "a", true);
    try state_file.set_folded(gpa, &s, "c", false);
    const p = try sidebar_plan.plan(arena, &s, &projects, .{ .launch_dir = "a" });
    try testing.expect(p.projects[0].folded);
    try testing.expect(!p.projects[1].folded);
    try testing.expectEqual(1, p.projects[1].rows.len);
}
