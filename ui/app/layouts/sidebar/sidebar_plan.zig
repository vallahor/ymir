//! What the sidebar lists and which rows Cmd+1..9 reach. Pure, so it is tested without a window.

const std = @import("std");
const state_file = @import("../../state/state.zig");

const Allocator = std.mem.Allocator;
const State = state_file.State;
const is_pinned = state_file.is_pinned;
const assert = std.debug.assert;
const StringIndexContext = std.hash_map.StringIndexContext;
const StringIndexAdapter = std.hash_map.StringIndexAdapter;

pub const SidebarSort = state_file.SidebarSort;
pub const SidebarFilter = state_file.SidebarFilter;

/// A project lists its newest sessions; the rest are behind "Show N more".
pub const PROJECT_ROWS: u32 = 5;
/// The key of the No Project folder in Input.toggled and Input.shown.
pub const NO_PROJECT = ":no-project";
/// Stack buffer capacity for normalized path lookups.
pub const PATH_BUF_MAX: usize = 4096;

/// Live session attention status used for sidebar sorting and status filtering.
pub const SessionStatus = enum(u8) { idle, unread, running, waiting, failed };

pub const SessionRef = struct {
    /// The session file.
    path: []const u8,
    /// Unix ms of its creation/update; 0: unknown, and the order falls back to the file name.
    created: i64 = 0,
    /// Live attention/status for sorting and filtering.
    status: SessionStatus = .idle,
    /// True when this session has pending need-you attention (waiting prompt, ask, or child).
    need_you: bool = false,
    /// Explicit manual order rank when `sort == .manual` (`maxInt(u32)` = unranked).
    manual_rank: u32 = std.math.maxInt(u32),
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
    /// Indexes into the project's sessions, in active sort order.
    rows: []const u32,
    /// The sessions left out: "Show N more".
    more: u32,
};

/// "No Project": the sessions of folders that are not a project, in active sort order, in one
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
    /// Ordering of sessions within each project and No Project section.
    sort: SidebarSort = .updated,
    /// Status filter applied to visible sessions.
    filter: SidebarFilter = .all,
    /// Optional explicit session order (paths/ids) honored when `sort == .manual`.
    manual_order: []const []const u8 = &.{},
};

pub const Direction = enum(u8) { previous, next };

/// Normalize a directory or worktree path for O(1) hash indexing: converts `\` to `/`,
/// collapses repeated `/` and `/./` segments, and trims trailing `/` (keeping root `/` or
/// Windows drive root `X:/`). Returns `path` directly when already normalized.
pub fn normalize_path(path: []const u8, buf: []u8) []const u8 {
    if (path.len == 0) return "";
    if (is_normalized(path)) return path;
    if (path.len > buf.len) return trim_trailing_sep(path);

    var out: usize = 0;
    var i: usize = 0;
    while (i < path.len) {
        const ch = if (path[i] == '\\') '/' else path[i];
        if (ch == '/') {
            if (out == 0 or buf[out - 1] != '/') {
                buf[out] = '/';
                out += 1;
            }
            i += 1;
            // Skip redundant `.` segments after a separator (`a/./b` or `a/.`).
            while (i < path.len and path[i] == '.' and
                (i + 1 == path.len or path[i + 1] == '/' or path[i + 1] == '\\'))
            {
                i += 1;
                while (i < path.len and (path[i] == '/' or path[i] == '\\')) i += 1;
            }
            continue;
        }
        buf[out] = ch;
        out += 1;
        i += 1;
    }
    return trim_trailing_sep(buf[0..out]);
}

fn is_normalized(path: []const u8) bool {
    if (path.len == 0) return true;
    const is_drive_root = path.len == 3 and path[1] == ':' and path[2] == '/';
    if (path.len > 1 and !is_drive_root and path[path.len - 1] == '/') return false;
    var prev: u8 = 0;
    for (path, 0..) |ch, i| {
        if (ch == '\\') return false;
        if (ch == '/' and prev == '/') return false;
        if (ch == '.' and prev == '/' and (i + 1 == path.len or path[i + 1] == '/')) return false;
        prev = ch;
    }
    return true;
}

fn trim_trailing_sep(path: []const u8) []const u8 {
    var end = path.len;
    while (end > 1 and path[end - 1] == '/') {
        if (end == 3 and path[1] == ':') break;
        end -= 1;
    }
    return path[0..end];
}

/// O(1) normalized directory path -> project/worktree index map backed by a contiguous byte
/// slab (`StringIndexContext`), avoiding per-key allocations and linear scans over projects.
pub const ProjectPathIndex = struct {
    const Map = std.hash_map.Custom(
        u32,
        u32,
        StringIndexContext,
        std.hash_map.default_max_load_percentage,
    );

    bytes: std.ArrayList(u8) = .empty,
    map: Map = .empty,

    pub const empty: ProjectPathIndex = .{};

    pub fn deinit(self: *ProjectPathIndex, gpa: Allocator) void {
        self.map.deinit(gpa);
        self.bytes.deinit(gpa);
        self.* = .empty;
    }

    pub fn clear(self: *ProjectPathIndex) void {
        self.map.clearRetainingCapacity();
        self.bytes.clearRetainingCapacity();
    }

    pub fn count(self: *const ProjectPathIndex) usize {
        return self.map.count();
    }

    /// Insert or update normalized `raw_path` -> `project_index`. Empty paths are ignored.
    pub fn put(
        self: *ProjectPathIndex,
        gpa: Allocator,
        raw_path: []const u8,
        project_index: u32,
    ) Allocator.Error!void {
        var buf: [PATH_BUF_MAX]u8 = undefined;
        const norm = normalize_path(raw_path, &buf);
        if (norm.len == 0 or std.mem.findScalar(u8, norm, 0) != null) return;
        const adapter: StringIndexAdapter = .{ .bytes = &self.bytes };
        if (self.map.getPtrAdapted(norm, adapter)) |slot| {
            slot.* = project_index;
            return;
        }
        const offset: u32 = @intCast(self.bytes.items.len);
        try self.bytes.ensureUnusedCapacity(gpa, norm.len + 1);
        self.bytes.appendSliceAssumeCapacity(norm);
        self.bytes.appendAssumeCapacity(0);
        const ctx: StringIndexContext = .{ .bytes = &self.bytes };
        try self.map.putContext(gpa, offset, project_index, ctx);
    }

    /// O(1) exact lookup of a directory path after normalization (trailing slashes, `//`, `/./`).
    pub fn get_exact(self: *const ProjectPathIndex, raw_path: []const u8) ?u32 {
        if (self.map.count() == 0) return null;
        var buf: [PATH_BUF_MAX]u8 = undefined;
        const norm = normalize_path(raw_path, &buf);
        if (norm.len == 0) return null;
        return self.lookup_normalized(norm);
    }

    /// Resolve a directory, worktree subpath, or file path to its deepest matching indexed
    /// project/worktree entry in O(path depth) hash probes (O(1) in project count).
    pub fn resolve(self: *const ProjectPathIndex, raw_path: []const u8) ?u32 {
        if (self.map.count() == 0) return null;
        var buf: [PATH_BUF_MAX]u8 = undefined;
        var probe = normalize_path(raw_path, &buf);
        if (probe.len == 0) return null;
        while (true) {
            if (self.lookup_normalized(probe)) |idx| return idx;
            const slash = std.mem.findScalarLast(u8, probe, '/') orelse return null;
            if (slash == 0) {
                if (probe.len > 1) return self.lookup_normalized("/");
                return null;
            }
            if (slash == 2 and probe[1] == ':') {
                if (probe.len > 3) return self.lookup_normalized(probe[0..3]);
                return null;
            }
            probe = probe[0..slash];
        }
    }

    fn lookup_normalized(self: *const ProjectPathIndex, norm: []const u8) ?u32 {
        const adapter: StringIndexAdapter = .{ .bytes = &self.bytes };
        return self.map.getAdapted(norm, adapter);
    }
};

/// Attention urgency rank for `SidebarSort.attention`:
/// `need_you` / `waiting` (4) > `failed` (3) > `running` (2) > `unread` (1) > `idle` (0).
pub fn attention_rank(session: SessionRef) u8 {
    if (session.need_you) return 4;
    return switch (session.status) {
        .waiting => 4,
        .failed => 3,
        .running => 2,
        .unread => 1,
        .idle => 0,
    };
}

/// True when `session` matches the active sidebar status filter.
pub fn matches_filter(filter: SidebarFilter, session: SessionRef) bool {
    return switch (filter) {
        .all => true,
        .running => session.status == .running,
        .waiting => session.status == .waiting or session.need_you,
        .unread => session.status == .unread,
    };
}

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

const Lookup = struct {
    pinned: std.hash_map.String(void) = .empty,
    hidden: std.hash_map.String(void) = .empty,
    keep: std.hash_map.String(void) = .empty,
    toggled: std.hash_map.String(void) = .empty,
    shown: std.hash_map.String(u32) = .empty,
    manual: std.hash_map.String(u32) = .empty,
    sessions: std.hash_map.String(SettledRef) = .empty,

    fn init(
        arena: Allocator,
        state: *const State,
        projects: []const Project,
        input: Input,
    ) Allocator.Error!Lookup {
        var lookup: Lookup = .{};
        for (state.pinned_sessions.items) |path| try lookup.pinned.put(arena, path, {});
        for (state.hidden_sessions.items) |path| try lookup.hidden.put(arena, path, {});
        for (input.keep) |path| try lookup.keep.put(arena, path, {});
        for (input.toggled) |key| try lookup.toggled.put(arena, key, {});
        for (input.shown) |entry| try lookup.shown.put(arena, entry.key, entry.rows);

        var rank: u32 = 0;
        for (input.manual_order) |path| {
            const gop = try lookup.manual.getOrPut(arena, path);
            if (!gop.found_existing) {
                gop.value_ptr.* = rank;
                rank += 1;
            }
        }
        for (state.open_sessions.items) |path| {
            const gop = try lookup.manual.getOrPut(arena, path);
            if (!gop.found_existing) {
                gop.value_ptr.* = rank;
                rank += 1;
            }
        }
        for (projects, 0..) |project, pi| {
            for (project.sessions, 0..) |session, si| {
                const gop = try lookup.sessions.getOrPut(arena, session.path);
                if (!gop.found_existing) {
                    gop.value_ptr.* = .{
                        .project = @intCast(pi),
                        .session = @intCast(si),
                    };
                }
            }
        }
        return lookup;
    }

    fn manual_rank_of(self: *const Lookup, session: SessionRef) u32 {
        if (session.manual_rank != std.math.maxInt(u32)) return session.manual_rank;
        return self.manual.get(session.path) orelse std.math.maxInt(u32);
    }

    fn shown_rows(self: *const Lookup, key: []const u8) u32 {
        return self.shown.get(key) orelse PROJECT_ROWS;
    }

    fn kept(self: *const Lookup, input: Input, path: []const u8) bool {
        return std.mem.eql(u8, path, input.current) or self.keep.contains(path);
    }

    fn left_out(self: *const Lookup, input: Input, session: SessionRef) bool {
        if (input.filter != .all) {
            if (!matches_filter(input.filter, session)) return true;
            if (!std.mem.eql(u8, session.path, input.current) and
                self.hidden.contains(session.path)) return true;
            return false;
        }
        if (std.mem.eql(u8, session.path, input.current)) return false;
        if (self.hidden.contains(session.path)) return true;
        return input.active_only and !self.keep.contains(session.path);
    }
};

fn path_of(projects: []const Project, ref: SettledRef) []const u8 {
    return projects[ref.project].sessions[ref.session].path;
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

fn updated_before(a: SessionRef, b: SessionRef, a_pos: u32, b_pos: u32) bool {
    if (a.created != 0 and b.created != 0 and a.created != b.created) return a.created > b.created;
    return a_pos < b_pos;
}

fn sort_project_indices(
    indices: []u32,
    sessions: []const SessionRef,
    lookup: *const Lookup,
    sort: SidebarSort,
) void {
    if (indices.len <= 1) return;
    const Ctx = struct {
        sessions: []const SessionRef,
        lookup: *const Lookup,
        sort: SidebarSort,

        fn less(ctx: @This(), a_idx: u32, b_idx: u32) bool {
            const a = ctx.sessions[a_idx];
            const b = ctx.sessions[b_idx];
            return switch (ctx.sort) {
                .updated => updated_before(a, b, a_idx, b_idx),
                .attention => blk: {
                    const ra = attention_rank(a);
                    const rb = attention_rank(b);
                    if (ra != rb) break :blk ra > rb;
                    break :blk updated_before(a, b, a_idx, b_idx);
                },
                .manual => blk: {
                    const ma = ctx.lookup.manual_rank_of(a);
                    const mb = ctx.lookup.manual_rank_of(b);
                    if (ma != mb) break :blk ma < mb;
                    break :blk a_idx < b_idx;
                },
            };
        }
    };
    std.mem.sort(
        u32,
        indices,
        Ctx{ .sessions = sessions, .lookup = lookup, .sort = sort },
        Ctx.less,
    );
}

fn sort_loose_refs(
    refs: []SettledRef,
    projects: []const Project,
    lookup: *const Lookup,
    sort: SidebarSort,
) void {
    if (refs.len <= 1) return;
    const Ctx = struct {
        projects: []const Project,
        lookup: *const Lookup,
        sort: SidebarSort,

        fn less(ctx: @This(), a_ref: SettledRef, b_ref: SettledRef) bool {
            const a = ctx.projects[a_ref.project].sessions[a_ref.session];
            const b = ctx.projects[b_ref.project].sessions[b_ref.session];
            return switch (ctx.sort) {
                .updated => created_after(a, b),
                .attention => blk: {
                    const ra = attention_rank(a);
                    const rb = attention_rank(b);
                    if (ra != rb) break :blk ra > rb;
                    break :blk created_after(a, b);
                },
                .manual => blk: {
                    const ma = ctx.lookup.manual_rank_of(a);
                    const mb = ctx.lookup.manual_rank_of(b);
                    if (ma != mb) break :blk ma < mb;
                    if (a_ref.project != b_ref.project) break :blk a_ref.project < b_ref.project;
                    break :blk a_ref.session < b_ref.session;
                },
            };
        }
    };
    std.mem.sort(
        SettledRef,
        refs,
        Ctx{ .projects = projects, .lookup = lookup, .sort = sort },
        Ctx.less,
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
    const lookup = try Lookup.init(arena, state, projects, input);

    var pins: std.ArrayList(SettledRef) = .empty;
    for (state.pinned_sessions.items) |path| {
        const ref = lookup.sessions.get(path) orelse continue;
        const session = projects[ref.project].sessions[ref.session];
        if (!matches_filter(input.filter, session)) continue;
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
            (default_folded(project, input.launch_dir) != lookup.toggled.contains(project.cwd));
        const limit = lookup.shown_rows(project.cwd);

        var candidates: std.ArrayList(u32) = .empty;
        for (project.sessions, 0..) |session, session_index| {
            if (lookup.left_out(input, session)) continue;
            try candidates.append(arena, @intCast(session_index));
        }
        sort_project_indices(candidates.items, project.sessions, &lookup, input.sort);

        const count: u32 = @intCast(candidates.items.len);
        // Nothing matching the active filter in this project.
        if (input.filter != .all and count == 0) continue;
        if (input.active_only and count == 0 and !std.mem.eql(u8, project.cwd, input.launch_dir)) {
            continue;
        }
        var rows: std.ArrayList(u32) = .empty;
        for (candidates.items, 0..) |session_index, rank_pos| {
            const path = project.sessions[session_index].path;
            const listed = if (folded)
                std.mem.eql(u8, path, input.current)
            else
                rank_pos < limit or lookup.kept(input, path);
            if (listed) try rows.append(arena, session_index);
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
            if (lookup.left_out(input, session)) continue;
            try loose.append(arena, .{
                .project = @intCast(project_index),
                .session = @intCast(session_index),
            });
        }
    }
    sort_loose_refs(loose.items, projects, &lookup, input.sort);
    const folder = &result.loose;
    folder.all = loose.items;
    folder.count = @intCast(loose.items.len);
    // Folded until the user opens it; never by what is open.
    folder.folded = state.folded.get(NO_PROJECT) orelse !lookup.toggled.contains(NO_PROJECT);
    const limit = lookup.shown_rows(NO_PROJECT);
    var rows: std.ArrayList(SettledRef) = .empty;
    for (loose.items, 0..) |ref, index| {
        const path = path_of(projects, ref);
        const listed = if (folder.folded)
            std.mem.eql(u8, path, input.current)
        else
            index < limit or lookup.kept(input, path);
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
            const ref: SettledRef = .{ .project = rows.project, .session = session };
            const in_pins = for (the_plan.pins) |p| {
                if (p.project == ref.project and p.session == ref.session) break true;
            } else false;
            if (!in_pins) try out.append(gpa, ref);
        }
    }
    for (the_plan.loose.rows) |ref| {
        const in_pins = for (the_plan.pins) |p| {
            if (p.project == ref.project and p.session == ref.session) break true;
        } else false;
        if (!in_pins) try out.append(gpa, ref);
    }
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
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var session_set: std.hash_map.String(void) = .empty;
    var dir_index: ProjectPathIndex = .empty;
    var index_ok = true;
    for (projects, 0..) |project, pi| {
        for (project.sessions) |session| {
            session_set.put(arena, session.path, {}) catch {
                index_ok = false;
            };
        }
        if (project.sessions.len > 0 and project.dir.len > 0) {
            dir_index.put(arena, project.dir, @intCast(pi)) catch {
                index_ok = false;
            };
        }
    }

    var changed = false;
    inline for (.{ &state.pinned_sessions, &state.hidden_sessions, &state.ended_sessions }) |list| {
        var index = list.items.len;
        while (index > 0) {
            index -= 1;
            const is_gone = if (index_ok)
                gone_indexed(&session_set, &dir_index, keep, list.items[index])
            else
                gone(projects, keep, list.items[index]);
            if (is_gone) {
                gpa.free(list.orderedRemove(index));
                changed = true;
            }
        }
    }
    var index = state.last_visited.count();
    while (index > 0) {
        index -= 1;
        const key = state.last_visited.keys()[index];
        const is_gone = if (index_ok)
            gone_indexed(&session_set, &dir_index, keep, key)
        else
            gone(projects, keep, key);
        if (is_gone) {
            state.last_visited.orderedRemoveAt(index);
            gpa.free(key);
            changed = true;
        }
    }
    return changed;
}

fn gone_indexed(
    session_set: *const std.hash_map.String(void),
    dir_index: *const ProjectPathIndex,
    keep: []const u8,
    path: []const u8,
) bool {
    if (std.mem.eql(u8, path, keep) or session_set.contains(path)) return false;
    // Match only files strictly inside an indexed non-empty project session dir.
    const slash = std.mem.findScalarLast(u8, path, '/') orelse return false;
    if (slash == 0) return false;
    return dir_index.resolve(path[0..slash]) != null;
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

fn gone(projects: []const Project, keep: []const u8, path: []const u8) bool {
    if (std.mem.eql(u8, path, keep) or find(projects, path) != null) return false;
    for (projects) |project| {
        if (project.sessions.len == 0 or path.len <= project.dir.len) continue;
        if (std.mem.startsWith(u8, path, project.dir) and path[project.dir.len] == '/') return true;
    }
    return false;
}
