//! What the sidebar lists and which rows Cmd+1..9 reach. Pure, so it is tested without a window.

const std = @import("std");
const state_file = @import("state.zig");

const Allocator = std.mem.Allocator;
const State = state_file.State;
const is_pinned = state_file.is_pinned;
const assert = std.debug.assert;

/// A project lists its newest sessions; the rest are behind "Show N more".
pub const PROJECT_ROWS: u32 = 5;
/// The key of the No Project folder in Input.toggled and Input.shown.
pub const NO_PROJECT = ":no-project";

pub const SessionRef = struct {
    /// The session file.
    path: []const u8,
    /// Unix ms of its creation; 0: unknown, and the order falls back to the file name.
    created: i64 = 0,
};

pub const Project = struct {
    /// The project as the app keys it (State.projects, the launch folder).
    cwd: []const u8,
    /// Its sessions folder.
    dir: []const u8,
    /// Newest created first: writes do not reorder them.
    sessions: []const SessionRef,
};

/// A session by indexes into the projects it was planned from.
pub const SettledRef = struct {
    project: u32,
    session: u32,
};

pub const ProjectRows = struct {
    project: u32,
    pinned: bool,
    /// Only its header (and the open session, so it is never lost).
    folded: bool,
    /// Indexes into the project's sessions, newest created first.
    rows: []const u32,
    /// The sessions left out: "Show N more".
    more: u32,
};

/// "No Project": the sessions of folders that are not a project, newest created first, in one
/// folder at the end.
pub const LooseRows = struct {
    /// Folded unless the user opened it (the open session is listed anyway).
    folded: bool = true,
    rows: []const SettledRef = &.{},
    /// Its sessions, listed or not (a folded folder's status dot).
    all: []const SettledRef = &.{},
    count: u32 = 0,
    more: u32 = 0,
};

pub const Plan = struct {
    /// The pinned sessions whose file is listed, in pin order.
    pins: []const SettledRef = &.{},
    /// The pinned projects first, then in State.projects' order.
    projects: []const ProjectRows = &.{},
    loose: LooseRows = .{},
};

/// The rows a folder lists after "Show more".
pub const Shown = struct {
    key: []const u8,
    rows: u32,
};

pub const Input = struct {
    /// The open session's file.
    current: []const u8 = "",
    /// Always listed.
    launch_dir: []const u8 = "",
    /// Session files always listed (open in an agent: the running ones among them).
    keep: []const []const u8 = &.{},
    /// Project cwds (or NO_PROJECT) folded the other way than their default.
    toggled: []const []const u8 = &.{},
    /// Rows listed per folder (default PROJECT_ROWS).
    shown: []const Shown = &.{},
    /// Per project: its folder is not a project (No Project); empty: none is.
    loose: []const bool = &.{},
    /// Only the open session and those in keep; a folder without one is left out.
    active_only: bool = false,
};

pub const Direction = enum(u8) { previous, next };

/// Listed in No Project: not a project, not the launch folder, not hidden on purpose.
fn is_loose(state: *const State, input: Input, index: usize, cwd: []const u8) bool {
    if (index >= input.loose.len or !input.loose[index]) return false;
    if (std.mem.eql(u8, cwd, input.launch_dir)) return false;
    return !is_pinned(state.hidden_projects.items, cwd);
}

/// Folded by default: only a project without sessions. The open session never folds one.
fn default_folded(project: Project, launch_dir: []const u8) bool {
    return project.sessions.len == 0 and !std.mem.eql(u8, project.cwd, launch_dir);
}

/// Not listed: hidden on purpose (the open one stays), or not open in an agent while only those
/// are listed.
fn left_out(state: *const State, input: Input, path: []const u8) bool {
    if (std.mem.eql(u8, path, input.current)) return false;
    if (is_pinned(state.hidden_sessions.items, path)) return true;
    return input.active_only and !is_pinned(input.keep, path);
}

fn kept(input: Input, path: []const u8) bool {
    return std.mem.eql(u8, path, input.current) or is_pinned(input.keep, path);
}

fn shown_rows(input: Input, key: []const u8) u32 {
    for (input.shown) |entry| {
        if (std.mem.eql(u8, entry.key, key)) return entry.rows;
    }
    return PROJECT_ROWS;
}

fn path_of(projects: []const Project, ref: SettledRef) []const u8 {
    return projects[ref.project].sessions[ref.session].path;
}

fn find(projects: []const Project, path: []const u8) ?SettledRef {
    for (projects, 0..) |project, project_index| {
        for (project.sessions, 0..) |session, session_index| {
            if (std.mem.eql(u8, session.path, path)) {
                return .{ .project = @intCast(project_index), .session = @intCast(session_index) };
            }
        }
    }
    return null;
}

/// Session a was created after session b: by the creation time when both have one, else by
/// the file name.
fn created_after(a: SessionRef, b: SessionRef) bool {
    if (a.created != 0 and b.created != 0 and a.created != b.created) return a.created > b.created;
    return std.mem.lessThan(
        u8,
        std.fs.path.basenamePosix(b.path),
        std.fs.path.basenamePosix(a.path),
    );
}

/// Every slice of the plan is allocated with arena.
pub fn plan(
    arena: Allocator,
    state: *const State,
    projects: []const Project,
    input: Input,
) Allocator.Error!Plan {
    var result: Plan = .{};

    var pins: std.ArrayList(SettledRef) = .empty;
    for (state.pinned_sessions.items) |path| {
        const ref = find(projects, path) orelse continue;
        const cwd = projects[ref.project].cwd;
        if (is_loose(
            state,
            input,
            ref.project,
            cwd,
        ) or !state_file.is_hidden(state, cwd, input.launch_dir)) {
            try pins.append(arena, ref);
        }
    }
    result.pins = pins.items;

    const cwds = try arena.alloc([]const u8, projects.len);
    for (cwds, projects) |*cwd, project| cwd.* = project.cwd;
    const order = try state_file.project_order(arena, state, cwds);
    var out: std.ArrayList(ProjectRows) = .empty;
    for (order) |project_index| {
        const project = projects[project_index];
        const not_a_project = project_index < input.loose.len and input.loose[project_index];
        // In No Project, or hidden.
        if (not_a_project and !std.mem.eql(u8, project.cwd, input.launch_dir)) continue;
        if (state_file.is_hidden(state, project.cwd, input.launch_dir)) continue;
        // The user's own fold wins.
        const folded = state.folded.get(project.cwd) orelse
            (default_folded(project, input.launch_dir) != is_pinned(input.toggled, project.cwd));
        const limit = shown_rows(input, project.cwd);
        var rows: std.ArrayList(u32) = .empty;
        // The sessions this project lists (the pinned ones are in Pinned).
        var count: u32 = 0;
        for (project.sessions, 0..) |session, session_index| {
            if (is_pinned(state.pinned_sessions.items, session.path)) continue;
            if (left_out(state, input, session.path)) continue;
            count += 1;
            const listed = if (folded)
                std.mem.eql(u8, session.path, input.current)
            else
                count <= limit or kept(input, session.path);
            if (listed) try rows.append(arena, @intCast(session_index));
        }
        // Nothing active in it.
        if (input.active_only and count == 0 and !std.mem.eql(u8, project.cwd, input.launch_dir)) {
            continue;
        }
        const listed_count: u32 = @intCast(rows.items.len);
        assert(listed_count <= count);
        try out.append(arena, .{
            .project = project_index,
            .pinned = is_pinned(state.pinned_projects.items, project.cwd),
            .folded = folded,
            .rows = rows.items,
            .more = if (folded) 0 else count - listed_count,
        });
    }
    result.projects = out.items;

    var loose: std.ArrayList(SettledRef) = .empty;
    for (projects, 0..) |project, project_index| {
        if (!is_loose(state, input, project_index, project.cwd)) continue;
        for (project.sessions, 0..) |session, session_index| {
            if (is_pinned(state.pinned_sessions.items, session.path)) continue;
            if (left_out(state, input, session.path)) continue;
            try loose.append(arena, .{
                .project = @intCast(project_index),
                .session = @intCast(session_index),
            });
        }
    }
    // Newest created first, as in a project; writes do not reorder them. The sort is stable.
    const Newest = struct {
        fn first(context: []const Project, a: SettledRef, b: SettledRef) bool {
            return created_after(
                context[a.project].sessions[a.session],
                context[b.project].sessions[b.session],
            );
        }
    };
    std.mem.sort(SettledRef, loose.items, projects, Newest.first);
    const folder = &result.loose;
    folder.all = loose.items;
    folder.count = @intCast(loose.items.len);
    // Folded until the user opens it; never by what is open.
    folder.folded = state.folded.get(NO_PROJECT) orelse !is_pinned(input.toggled, NO_PROJECT);
    const limit = shown_rows(input, NO_PROJECT);
    var rows: std.ArrayList(SettledRef) = .empty;
    for (loose.items, 0..) |ref, index| {
        const path = path_of(projects, ref);
        const listed = if (folder.folded)
            std.mem.eql(u8, path, input.current)
        else
            index < limit or kept(input, path);
        if (listed) try rows.append(arena, ref);
    }
    folder.rows = rows.items;
    if (!folder.folded) folder.more = folder.count - @as(u32, @intCast(rows.items.len));
    return result;
}

/// The session rows in the order they are drawn (Cmd+N: the Nth): Pinned, then each project's
/// rows, then No Project's. Replaces what out holds.
pub fn jump_list(
    gpa: Allocator,
    out: *std.ArrayList(SettledRef),
    the_plan: Plan,
) Allocator.Error!void {
    out.clearRetainingCapacity();
    try out.appendSlice(gpa, the_plan.pins);
    for (the_plan.projects) |rows| {
        for (rows.rows) |session| {
            try out.append(gpa, .{ .project = rows.project, .session = session });
        }
    }
    try out.appendSlice(gpa, the_plan.loose.rows);
}

/// Cmd+Shift+[ and Cmd+Shift+]: the index in jump (the drawn order) of the row before or after
/// the open session, wrapping like tabs. The open session not listed (a new one): the first or
/// the last row. Null when jump is empty.
pub fn jump_step(
    jump: []const SettledRef,
    projects: []const Project,
    current: []const u8,
    direction: Direction,
) ?u32 {
    const count: u32 = @intCast(jump.len);
    if (count == 0) return null;
    if (current.len > 0) {
        for (jump, 0..) |ref, index_usize| {
            if (!std.mem.eql(u8, path_of(projects, ref), current)) continue;
            const index: u32 = @intCast(index_usize);
            return switch (direction) {
                .next => (index + 1) % count,
                .previous => (index + count - 1) % count,
            };
        }
    }
    return switch (direction) {
        .next => 0,
        .previous => count - 1,
    };
}

/// Forgets pins and visits of session files that are gone, so state.json does not grow for
/// ever. Only files inside a project folder listed with at least one session are judged: a
/// project outside the filter, or one whose folder could not be read, keeps everything. keep
/// (the open session, whose file may not exist yet) stays. True when something was removed.
pub fn prune(gpa: Allocator, state: *State, projects: []const Project, keep: []const u8) bool {
    var changed = false;
    inline for (.{ &state.pinned_sessions, &state.hidden_sessions, &state.ended_sessions }) |list| {
        var index = list.items.len;
        while (index > 0) {
            index -= 1;
            if (gone(projects, keep, list.items[index])) {
                gpa.free(list.orderedRemove(index));
                changed = true;
            }
        }
    }
    var index = state.last_visited.count();
    while (index > 0) {
        index -= 1;
        const key = state.last_visited.keys()[index];
        if (gone(projects, keep, key)) {
            state.last_visited.orderedRemoveAt(index);
            gpa.free(key);
            changed = true;
        }
    }
    return changed;
}

fn gone(projects: []const Project, keep: []const u8, path: []const u8) bool {
    if (std.mem.eql(u8, path, keep) or find(projects, path) != null) return false;
    for (projects) |project| {
        if (project.sessions.len == 0 or path.len <= project.dir.len) continue;
        if (std.mem.startsWith(u8, path, project.dir) and path[project.dir.len] == '/') return true;
    }
    return false;
}
