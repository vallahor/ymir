//! The undo of a script's own file changes. `mark{paths?}` names a point in the run and
//! `revert(m)` undoes every change since it, the last first; `e:revert()` on a structured edit or
//! write result undoes that one change. An edit or write keeps the content of its file before the
//! call and the hash of what it left. `mark{paths}` also keeps the named files and the files under
//! the named folders, so a bash or MCP change inside them can be undone. All this within BUDGET
//! bytes of kept content: a change past it is not revertible, never guessed. A file whose content
//! is not what the script left is a conflict and stays as it is. A restore is a write call and a
//! removal a bash rm, so it takes the normal write path with its locks and approval.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const trace = @import("trace.zig");
const LuaFailure = @import("../lua/value.zig").Error;

/// The bytes of file content one run keeps for its reverts.
pub const BUDGET: usize = 4 << 20;
/// The marks of one run.
pub const MARKS_MAX: u32 = 256;
/// The changes one run keeps; past it a change is not revertible.
pub const CHANGES_MAX: u32 = 1 << 16;

pub const MARK_USAGE = "mark{paths={...}}: paths is the only field";
pub const REVERT_USAGE = "revert(m): m is the value of mark{}";

/// A file as the run saw it.
pub const State = struct {
    exists: bool = false,
    /// The content was not read (too large, or no workspace): it equals no other state.
    unknown: bool = false,
    sum: u64 = 0,
    /// The kept content; null: not kept.
    data: ?[]const u8 = null,

    fn same(a: State, b: State) bool {
        if (a.unknown or b.unknown) return false;
        return a.exists == b.exists and (!a.exists or a.sum == b.sum);
    }
};

const Change = struct {
    /// The path as the call named it; "": none.
    path: []const u8,
    pre: State,
    post: State = .{},
    /// The call ended: `post` is what it left.
    done: bool = false,
    reverted: bool = false,

    /// The state before is known and kept: an absent file, or kept content.
    fn revertible(c: *const Change) bool {
        if (c.path.len == 0 or c.pre.unknown) return false;
        return !c.pre.exists or c.pre.data != null;
    }
};

const Mark = struct {
    /// The changes and the other calls with effects before the mark.
    changes: u32,
    others: u32,
    /// The named files and folders that are kept.
    roots: []const []const u8,
    /// Each file of the roots as it was at the mark.
    snap: std.StringArrayHashMapUnmanaged(State) = .empty,
};

/// What a revert restores one file to.
pub const Target = struct {
    path: []const u8,
    want: State,
    /// What this script left.
    expect: State = .{},
    known: bool = false,
    /// The state before is kept.
    ok: bool,
};

/// The files a revert handled, by outcome.
pub const Report = struct {
    reverted: std.ArrayList([]const u8) = .empty,
    removed: std.ArrayList([]const u8) = .empty,
    conflicts: std.ArrayList([]const u8) = .empty,
    not_revertible: std.ArrayList([]const u8) = .empty,
    /// The other calls with effects since the mark, which no snapshot may cover; "": none.
    outside: []const u8 = "",

    pub fn ok(report: *const Report) bool {
        return report.conflicts.items.len == 0 and report.not_revertible.items.len == 0;
    }

    /// "reverted: a.txt; removed: b.txt", or "nothing to revert".
    pub fn text(report: *const Report, arena: Allocator) Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        const groups = [_]struct { label: []const u8, paths: []const []const u8 }{
            .{ .label = "reverted", .paths = report.reverted.items },
            .{ .label = "removed", .paths = report.removed.items },
            .{ .label = "conflict (changed since this script's change; left as it is)", .paths = report.conflicts.items },
            .{ .label = "not revertible (no snapshot)", .paths = report.not_revertible.items },
        };
        for (groups) |group| {
            if (group.paths.len == 0) continue;
            if (out.items.len > 0) try out.appendSlice(arena, "; ");
            try out.appendSlice(arena, group.label);
            try out.appendSlice(arena, ": ");
            for (group.paths, 0..) |path, index| {
                if (index > 0) try out.appendSlice(arena, ", ");
                try out.appendSlice(arena, path);
            }
        }
        if (out.items.len == 0) try out.appendSlice(arena, "nothing to revert");
        if (report.outside.len > 0) try out.print(arena, " ({s})", .{report.outside});
        return out.items;
    }
};

/// Writes `content` to `path`, or removes it when null: "" on success, else the failure.
pub const Restore = struct {
    context: *anyopaque,
    put: *const fn (context: *anyopaque, path: []const u8, content: ?[]const u8) LuaFailure![]const u8,
};

pub const Revert = struct {
    /// Holds each read until its hash is taken.
    gpa: Allocator,
    /// The workspace files; null: no change is revertible.
    files: ?trace.Files,
    changes: std.ArrayList(Change) = .empty,
    marks: std.ArrayList(Mark) = .empty,
    /// What this script left in each file it changed or a mark keeps.
    left: std.StringHashMapUnmanaged(State) = .empty,
    /// The paths whose last change is a revert: no edit in place.
    reverted: std.StringHashMapUnmanaged(void) = .empty,
    /// The other calls with effects, and the first name of each (at most CHANGES_MAX).
    others: u32 = 0,
    other_names: std.ArrayList([]const u8) = .empty,
    /// The last call was another call with effects: the mark roots are read again after it.
    other_running: bool = false,
    bytes: usize = 0,
    /// A revert's own calls run: they are no changes.
    busy: bool = false,

    /// A call starts. An edit or write keeps its file: the index of its change; another call
    /// with effects is counted (null).
    pub fn before(rv: *Revert, arena: Allocator, name: []const u8, path: []const u8, read_only: bool) Allocator.Error!?u32 {
        if (rv.busy or read_only) return null;
        const file = std.mem.eql(u8, name, "edit") or std.mem.eql(u8, name, "write");
        if (!file or rv.changes.items.len >= CHANGES_MAX) {
            rv.others += 1;
            if (rv.other_names.items.len < CHANGES_MAX) try rv.other_names.append(arena, try arena.dupe(u8, name));
            rv.other_running = true;
            return null;
        }
        const kept = try arena.dupe(u8, std.mem.trim(u8, path, " \t"));
        const pre: State = if (kept.len > 0) try rv.read(arena, kept, true) else .{ .unknown = true };
        try rv.changes.append(arena, .{ .path = kept, .pre = pre });
        _ = rv.reverted.remove(kept);
        return @intCast(rv.changes.items.len - 1);
    }

    /// The call of `before` ended: an edit or write hashes what it left; another call with
    /// effects reads the files of the marks again.
    pub fn after(rv: *Revert, arena: Allocator, change: ?u32) Allocator.Error!void {
        if (change) |index| {
            const c = &rv.changes.items[index];
            if (c.path.len == 0) return;
            c.post = try rv.read(arena, c.path, false);
            c.done = true;
            try rv.left.put(arena, c.path, c.post);
            return;
        }
        if (!rv.other_running) return;
        rv.other_running = false;
        for (rv.marks.items) |m| {
            for (m.roots) |root| {
                for (try rv.files_of(arena, root) orelse continue) |path| try rv.left.put(arena, path, try rv.read(arena, path, false));
            }
            // A file of the mark that the call removed.
            for (m.snap.keys()) |path| try rv.left.put(arena, path, try rv.read(arena, path, false));
        }
    }

    /// The state of `path` now; `keep`: its content too, while it fits the budget.
    fn read(rv: *Revert, arena: Allocator, path: []const u8, keep: bool) Allocator.Error!State {
        const files = rv.files orelse return .{ .unknown = true };
        var scratch_state: std.heap.ArenaAllocator = .init(rv.gpa);
        defer scratch_state.deinit();
        const snapshot = try files.read(files.context, scratch_state.allocator(), path);
        switch (snapshot) {
            .absent => return .{},
            .too_large => return .{ .exists = true, .unknown = true },
            .content => |content| {
                var state: State = .{ .exists = true, .sum = std.hash.Wyhash.hash(0, content) };
                if (keep and rv.bytes + content.len <= BUDGET) {
                    rv.bytes += content.len;
                    state.data = try arena.dupe(u8, content);
                }
                return state;
            },
        }
    }

    /// The files of a mark root now: the files under a folder, else the root itself; null: a
    /// folder with more files than a listing gives.
    fn files_of(rv: *Revert, arena: Allocator, root: []const u8) Allocator.Error!?[]const []const u8 {
        const files = rv.files orelse return null;
        const list = files.list orelse return try arena.dupe([]const u8, &.{root});
        const listing = try list(files.context, arena, root) orelse return try arena.dupe([]const u8, &.{root});
        if (listing.truncated) return null;
        return listing.paths;
    }

    /// The path as the reports show it.
    pub fn shown(rv: *const Revert, path: []const u8) []const u8 {
        const files = rv.files orelse return path;
        return files.display(files.context, path);
    }

    /// mark{paths}: the mark's number (from 1), the files it keeps and the roots it could not
    /// keep (over the budget, a folder over the listing limit, or no workspace).
    pub fn mark(rv: *Revert, arena: Allocator, paths: []const []const u8) Allocator.Error!struct { number: u32, files: u32, over: []const []const u8 } {
        assert(rv.marks.items.len < MARKS_MAX);
        var m: Mark = .{ .changes = @intCast(rv.changes.items.len), .others = rv.others, .roots = &.{} };
        var roots: std.ArrayList([]const u8) = .empty;
        var over: std.ArrayList([]const u8) = .empty;
        for (paths) |given| {
            const root = std.mem.trim(u8, given, " \t");
            if (root.len == 0) continue;
            const start = rv.bytes;
            const files = if (rv.files != null) try rv.files_of(arena, root) else null;
            const kept = keep: {
                for (files orelse break :keep false) |path| {
                    const state = try rv.read(arena, path, true);
                    if (state.unknown or (state.exists and state.data == null)) break :keep false;
                    try m.snap.put(arena, path, state);
                }
                break :keep true;
            };
            if (!kept) {
                rv.bytes = start;
                for (files orelse &.{}) |path| _ = m.snap.orderedRemove(path);
                try over.append(arena, rv.shown(root));
                continue;
            }
            for (files.?) |path| try rv.left.put(arena, path, m.snap.get(path).?);
            try roots.append(arena, root);
        }
        m.roots = roots.items;
        try rv.marks.append(arena, m);
        return .{ .number = @intCast(rv.marks.items.len), .files = @intCast(m.snap.count()), .over = over.items };
    }

    /// e:revert(): the target of change `index`; null when it was reverted already.
    pub fn change_target(rv: *Revert, index: u32) ?Target {
        const c = &rv.changes.items[index];
        if (c.reverted) return null;
        c.reverted = true;
        return .{ .path = c.path, .want = c.pre, .expect = c.post, .known = c.done, .ok = c.revertible() };
    }

    /// revert(m): the targets of mark `number` (from 1), the last change first, and the text of
    /// the other calls with effects since the mark ("": none).
    pub fn mark_targets(rv: *Revert, arena: Allocator, number: u32) Allocator.Error!struct { targets: []Target, outside: []const u8 } {
        assert(number >= 1 and number <= rv.marks.items.len);
        const m = &rv.marks.items[number - 1];
        var targets: std.ArrayList(Target) = .empty;
        var at: std.StringHashMapUnmanaged(usize) = .empty;
        var index = rv.changes.items.len;
        while (index > m.changes) {
            index -= 1;
            const c = &rv.changes.items[index];
            if (c.reverted) continue;
            c.reverted = true;
            const ok = c.revertible();
            if (at.get(c.path)) |seen| {
                // An earlier change of the same file: its content before wins.
                targets.items[seen].want = c.pre;
                targets.items[seen].ok = targets.items[seen].ok and ok;
                continue;
            }
            try at.put(arena, c.path, targets.items.len);
            const left = rv.left.get(c.path);
            try targets.append(arena, .{ .path = c.path, .want = c.pre, .expect = left orelse .{}, .known = left != null, .ok = ok });
        }
        // A file under a root that the mark did not see: created since, it goes.
        for (m.roots) |root| {
            for (try rv.files_of(arena, root) orelse continue) |path| {
                if (m.snap.contains(path) or at.contains(path)) continue;
                try at.put(arena, path, targets.items.len);
                const left = rv.left.get(path);
                try targets.append(arena, .{ .path = path, .want = .{}, .expect = left orelse .{}, .known = left != null, .ok = true });
            }
        }
        var it = m.snap.iterator();
        while (it.next()) |entry| {
            if (at.get(entry.key_ptr.*)) |seen| {
                targets.items[seen].want = entry.value_ptr.*;
                targets.items[seen].ok = true;
                continue;
            }
            try at.put(arena, entry.key_ptr.*, targets.items.len);
            const left = rv.left.get(entry.key_ptr.*);
            try targets.append(arena, .{ .path = entry.key_ptr.*, .want = entry.value_ptr.*, .expect = left orelse .{}, .known = left != null, .ok = true });
        }
        const others = rv.others - m.others;
        var outside: []const u8 = "";
        if (others > 0) {
            const name = if (m.others < rv.other_names.items.len) rv.other_names.items[m.others] else "other";
            outside = try std.fmt.allocPrint(arena, "{d} {s} call{s} since the mark: only files under its paths are known", .{ others, name, if (others == 1) "" else "s" });
        }
        return .{ .targets = targets.items, .outside = outside };
    }

    /// Restores each target whose file is what this script left; the others are conflicts.
    pub fn apply(rv: *Revert, arena: Allocator, targets: []const Target, restore: Restore, report: *Report) LuaFailure!void {
        for (targets) |t| {
            const path_shown = rv.shown(t.path);
            if (!t.ok) {
                try report.not_revertible.append(arena, path_shown);
                continue;
            }
            const now = try rv.read(arena, t.path, false);
            if (now.same(t.want)) continue;
            if (!t.known or !now.same(t.expect)) {
                try report.conflicts.append(arena, path_shown);
                continue;
            }
            assert(!t.want.exists or t.want.data != null);
            rv.busy = true;
            const failed = restore.put(restore.context, t.path, if (t.want.exists) t.want.data.? else null) catch |e| {
                rv.busy = false;
                return e;
            };
            rv.busy = false;
            if (failed.len > 0) {
                try report.conflicts.append(arena, try std.fmt.allocPrint(arena, "{s} ({s})", .{ path_shown, std.mem.trim(u8, failed, " \t\r\n") }));
                continue;
            }
            // The write tool may format what it writes.
            try rv.left.put(arena, t.path, try rv.read(arena, t.path, false));
            try rv.reverted.put(arena, t.path, {});
            try (if (t.want.exists) &report.reverted else &report.removed).append(arena, path_shown);
        }
    }
};
