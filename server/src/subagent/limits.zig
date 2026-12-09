//! How many runs go at once, in three scopes: `global` (every tree), `session` (one main
//! session's tree) and `tree` (a tree's own limit, set by its agent). These are slot counts
//! only: no cost, token or time budget lives in the core, and quota is data only.
//!
//! Global and session come from the user's settings (kv `limits` in project.db); a change
//! holds at the next step without a restart. A tree limit (kv `trees`) replaces both for its
//! tree, and may go over the global one. It goes when its tree has no live run left (after
//! it had one, or TREE_UNUSED_MS without one) or when its plan ends.

const std = @import("std");
const metric = @import("../metric.zig");
const db_module = @import("db.zig");
const planner = @import("planner.zig");
const actor_module = @import("actor.zig");

const Db = db_module.Db;
const Error = db_module.Error;

pub const Scope = enum { global, session, tree };

pub const LIMIT_DEFAULT: u32 = 4;
pub const LIMIT_MAX: u32 = 64;
/// The most tree limits kept; a set past it replaces nothing and is refused.
pub const TREES_MAX = 64;
/// A tree limit that nothing ran under goes after this.
pub const TREE_UNUSED_MS: i64 = 10 * 60 * 1000;
/// Tree limits' plans are checked at most this often.
pub const PLAN_CHECK_MS: i64 = 10_000;

const KEY_LIMITS = "limits";
const KEY_TREES = "trees";

pub const Limits = struct {
    global: u32 = LIMIT_DEFAULT,
    session: u32 = LIMIT_DEFAULT,

    fn clamped(limits: Limits) Limits {
        return .{ .global = clamp(limits.global), .session = clamp(limits.session) };
    }
};

pub fn clamp(n: u32) u32 {
    return std.math.clamp(n, 1, LIMIT_MAX);
}

pub const TreeLimit = struct {
    /// The session at the top of the tree.
    root: []const u8,
    /// Runs at once in the tree.
    max: u32,
    /// Its plan (0: none): it goes when the plan ends.
    plan: i64 = 0,
    since: i64 = 0,
    /// The tree had a live run since the limit was set.
    seen: bool = false,
};

fn kv_get(db: Db, arena: std.mem.Allocator, key: []const u8) Error!?[]const u8 {
    var statement = try db.prepare("SELECT value FROM kv WHERE key = ?1");
    defer statement.finalize();
    try statement.bind_text(1, key);
    if (!try statement.step()) return null;
    return try arena.dupe(u8, statement.column_text(0));
}

fn kv_put(db: Db, key: []const u8, value: []const u8) Error!void {
    var statement = try db.prepare(
        "INSERT INTO kv (key, value) VALUES (?1, ?2) ON CONFLICT(key) DO UPDATE SET value = ?2",
    );
    defer statement.finalize();
    try statement.bind_text(1, key);
    try statement.bind_text(2, value);
    _ = try statement.step();
}

/// The user's limits; a missing or bad row gives the defaults, a zero field its default.
pub fn read(db: Db, arena: std.mem.Allocator) Error!Limits {
    const text = (try kv_get(db, arena, KEY_LIMITS)) orelse return .{};
    const stored = std.json.parseFromSliceLeaky(
        struct { global: u32 = 0, session: u32 = 0 },
        arena,
        text,
        .{ .ignore_unknown_fields = true },
    ) catch return .{};
    var limits: Limits = .{};
    if (stored.global > 0) limits.global = stored.global;
    if (stored.session > 0) limits.session = stored.session;
    return limits.clamped();
}

pub fn write(db: Db, limits: Limits) Error!void {
    const value = limits.clamped();
    var buffer: [64]u8 = undefined;
    const text = std.mem.print(
        &buffer,
        "{{\"global\":{d},\"session\":{d}}}",
        .{ value.global, value.session },
    ) catch unreachable;
    try kv_put(db, KEY_LIMITS, text);
}

/// Writes `limits` only where no row is yet: the app's first write at its start does not undo
/// a change that another window made.
pub fn write_missing(db: Db, limits: Limits) Error!void {
    {
        var statement = try db.prepare("SELECT 1 FROM kv WHERE key = ?1");
        defer statement.finalize();
        try statement.bind_text(1, KEY_LIMITS);
        if (try statement.step()) return;
    }
    try write(db, limits);
}

/// The tree limits; a bad row reads as none.
pub fn trees_read(db: Db, arena: std.mem.Allocator) Error![]TreeLimit {
    const text = (try kv_get(db, arena, KEY_TREES)) orelse return &.{};
    const trees = std.json.parseFromSliceLeaky(
        []TreeLimit,
        arena,
        text,
        .{ .ignore_unknown_fields = true },
    ) catch return &.{};
    return trees[0..@min(trees.len, TREES_MAX)];
}

fn trees_write(db: Db, arena: std.mem.Allocator, trees: []const TreeLimit) Error!void {
    const text = try std.json.Stringify.valueAlloc(arena, trees, .{});
    try kv_put(db, KEY_TREES, text);
}

/// The key of `who`'s tree: the session at its top (`who`: a run id, parent or `sup:<session>`).
pub fn tree_root(db: Db, arena: std.mem.Allocator, who: []const u8) Error![]const u8 {
    var cur = strip_session_prefix(who);
    var depth: u32 = 0;
    while (depth < actor_module.DEPTH_MAX) : (depth += 1) {
        const parent = (try db_module.run_parent(db, arena, cur)) orelse return cur;
        if (parent.len == 0) return cur;
        cur = strip_session_prefix(parent);
    }
    return cur;
}

fn strip_session_prefix(who: []const u8) []const u8 {
    if (std.mem.startsWith(u8, who, actor_module.SESSION_PREFIX)) {
        return who[actor_module.SESSION_PREFIX.len..];
    }
    return who;
}

/// The tree limit of `who`'s tree (0: none, the Settings hold).
pub fn tree_limit(db: Db, arena: std.mem.Allocator, who: []const u8) Error!u32 {
    const root = try tree_root(db, arena, who);
    for (try trees_read(db, arena)) |tree| {
        if (std.mem.eql(u8, tree.root, root)) return tree.max;
    }
    return 0;
}

/// Sets the limit of the tree under session `root` (0: back to the settings).
pub fn tree_set(
    db: Db,
    arena: std.mem.Allocator,
    root: []const u8,
    max: u32,
    plan: i64,
    now_ms: i64,
) Error!void {
    const old = try trees_read(db, arena);
    var out: std.ArrayList(TreeLimit) = .empty;
    for (old) |tree| {
        if (!std.mem.eql(u8, tree.root, root)) try out.append(arena, tree);
    }
    if (max > 0) {
        if (out.items.len >= TREES_MAX) return error.Constraint;
        try out.append(
            arena,
            .{ .root = root, .max = @min(max, LIMIT_MAX), .plan = plan, .since = now_ms },
        );
    }
    try trees_write(db, arena, out.items);
}

/// Answers whether a plan ended: true, false, or null when not known (the planner store is
/// busy or closed); an unknown answer keeps the limit until a later step.
pub const PlanEnded = struct {
    context: *anyopaque,
    ended_fn: *const fn (context: *anyopaque, plan: i64) ?bool,

    /// Reads planner.db: a plan that is gone or not open has ended.
    pub fn of_planner(planner_db: *Db) PlanEnded {
        return .{ .context = planner_db, .ended_fn = planner_ended };
    }

    fn planner_ended(context: *anyopaque, plan: i64) ?bool {
        const db: *Db = @ptrCast(@alignCast(context));
        var statement = db.prepare("SELECT state FROM plan WHERE id = ?1") catch return null;
        defer statement.finalize();
        statement.bind_int(1, plan) catch return null;
        if (!(statement.step() catch return null)) return true;
        return statement.column_int(0) != @backingInt(planner.PlanState.open);
    }
};

/// One scheduler step: drops the tree limits whose tree or plan ended and returns the ones
/// that hold, for `Actor.Config.trees`. `live` names the roots that have a live run.
pub fn trees_step(
    db: Db,
    arena: std.mem.Allocator,
    now_ms: i64,
    live: []const []const u8,
    plan_ended: ?PlanEnded,
) Error![]actor_module.TreeSlots {
    const trees = try trees_read(db, arena);
    var keep: std.ArrayList(TreeLimit) = .empty;
    var slots: std.ArrayList(actor_module.TreeSlots) = .empty;
    var changed = false;
    for (trees) |tree_value| {
        var tree = tree_value;
        const is_live = for (live) |root| {
            if (std.mem.eql(u8, root, tree.root)) break true;
        } else false;
        if (is_live and !tree.seen) {
            tree.seen = true;
            changed = true;
        }
        var gone = !is_live and (tree.seen or now_ms - tree.since > TREE_UNUSED_MS);
        if (!gone and tree.plan != 0) {
            if (plan_ended) |p| gone = p.ended_fn(p.context, tree.plan) orelse false;
        }
        if (gone) {
            changed = true;
            continue;
        }
        try keep.append(arena, tree);
        try slots.append(arena, .{ .root = tree.root, .max = tree.max });
    }
    if (changed) try trees_write(db, arena, keep.items);
    return slots.items;
}

const testing = std.testing;

test "subagents limits: settings limits read back clamped; missing or bad rows give the defaults" {
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(Limits{}, try read(t.db, arena.allocator()));
    try write(t.db, .{ .global = 200, .session = 0 });
    try testing.expectEqual(
        Limits{ .global = LIMIT_MAX, .session = 1 },
        try read(t.db, arena.allocator()),
    );
    try kv_put(t.db, KEY_LIMITS, "not json");
    try testing.expectEqual(Limits{}, try read(t.db, arena.allocator()));
    try kv_put(t.db, KEY_LIMITS, "{\"global\":6}");
    try testing.expectEqual(
        Limits{ .global = 6, .session = LIMIT_DEFAULT },
        try read(t.db, arena.allocator()),
    );
}

const Plans = struct {
    ended: ?bool,
    fn ended_fn(context: *anyopaque, _: i64) ?bool {
        const plans: *Plans = @ptrCast(@alignCast(context));
        return plans.ended;
    }
};

test "subagents limits: a tree limit goes when its tree ends, when unused, or when its plan ends" {
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tree_set(t.db, a, "s1", 10, 0, 0);
    try tree_set(t.db, a, "s2", 3, 0, 0);
    try tree_set(t.db, a, "s3", 5, 7, 0);
    try tree_set(t.db, a, "s2", 2, 0, 0);
    try testing.expectEqual(@as(usize, 3), (try trees_read(t.db, a)).len);

    var plans: Plans = .{ .ended = null };
    const p: PlanEnded = .{ .context = &plans, .ended_fn = Plans.ended_fn };
    // s1 runs; s2 and s3 have not run yet, within TREE_UNUSED_MS; s3's plan is not known.
    var slots = try trees_step(t.db, a, 1_000, &.{ "s1", "s3" }, p);
    try testing.expectEqual(@as(usize, 3), slots.len);
    // s1's tree ended after it ran; s2 was never used past the window.
    slots = try trees_step(t.db, a, TREE_UNUSED_MS + 1, &.{"s3"}, p);
    try testing.expectEqual(@as(usize, 1), slots.len);
    try testing.expectEqualStrings("s3", slots[0].root);
    try testing.expectEqual(@as(u32, 5), slots[0].max);
    // The plan ended: the settings hold again.
    plans.ended = true;
    slots = try trees_step(t.db, a, TREE_UNUSED_MS + 2, &.{"s3"}, p);
    try testing.expectEqual(@as(usize, 0), slots.len);
    try testing.expectEqual(@as(usize, 0), (try trees_read(t.db, a)).len);
    // Zero removes a tree limit.
    try tree_set(t.db, a, "s4", 2, 0, 0);
    try tree_set(t.db, a, "s4", 0, 0, 0);
    try testing.expectEqual(@as(usize, 0), (try trees_read(t.db, a)).len);
}

test "subagents limits: tree_root and tree_limit resolve session and nested runs" {
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const run_module = @import("run.zig");
    try db_module.run_put(t.db, testing.allocator, &run_module.Run{
        .id = "yw_parent",
        .parent = "sup:s1",
    }, "s1", null);
    try db_module.run_put(t.db, testing.allocator, &run_module.Run{
        .id = "yw_child",
        .parent = "yw_parent",
    }, "s1", null);
    try testing.expectEqualStrings("s1", try tree_root(t.db, a, "sup:s1"));
    try testing.expectEqualStrings("s1", try tree_root(t.db, a, "yw_parent"));
    try testing.expectEqualStrings("s1", try tree_root(t.db, a, "yw_child"));
    try testing.expectEqual(@as(u32, 0), try tree_limit(t.db, a, "sup:s1"));
    try tree_set(t.db, a, "s1", 6, 0, 0);
    try testing.expectEqual(@as(u32, 6), try tree_limit(t.db, a, "sup:s1"));
    try testing.expectEqual(@as(u32, 6), try tree_limit(t.db, a, "yw_child"));
}

test "subagents limits: the persisted limit round trip (Debug timing)" {
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const ROUNDS = 200;
    var samples: [ROUNDS]u64 = undefined;
    for (&samples, 0..) |*sample, i| {
        const start = std.Io.Clock.awake.now(testing.io);
        try write(t.db, .{ .global = @intCast(1 + i % 8), .session = 2 });
        const back = try read(t.db, arena.allocator());
        sample.* = @intCast(start.durationTo(std.Io.Clock.awake.now(testing.io)).nanoseconds);
        try testing.expectEqual(@as(u32, @intCast(1 + i % 8)), back.global);
        _ = arena.reset(.retain_capacity);
    }
    std.mem.sort(u64, &samples, {}, std.sort.asc(u64));
    try metric.line("[metric] limit round trip p50 {d:.3} us, p99 {d:.3} us, max {d:.3} us", .{
        @as(f64, @floatFromInt(samples[ROUNDS / 2])) / 1000.0,
        @as(f64, @floatFromInt(samples[ROUNDS * 99 / 100])) / 1000.0,
        @as(f64, @floatFromInt(samples[ROUNDS - 1])) / 1000.0,
    });
}
