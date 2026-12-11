//! Session-local passed test results. Missing proof falls back to running the command.

const TestReuse = @This();
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const tree_print = @import("../agent/tree_print.zig");
const Passed = @import("../codemode/test_report.zig").Passed;
const Result = @import("catalog.zig").Result;

pub const Mode = @import("../settings/layers.zig").TestReuseMode;
pub const Key = [32]u8;
pub const Origin = struct { call: []const u8, line: u32 = 0 };
pub const Stamp = struct { files: tree_print.Proof, generation: u64, shells: u64 };
pub const Scope = struct {
    runner: Key,
    packages: []const []const u8,
    names: []const []const u8,
};
pub const Query = struct { key: Key, scope: ?Scope = null };
pub const Kind = enum { helper, bash };

const entries_max = 8;
const bytes_max = 256 * 1024;
const scope_max = 64;
const evidence_max = 1024;

mutex: Io.Mutex = .init,
generation: u64 = 0,
active: u32 = 0,
mode: Mode = .off,
slots: [entries_max]?Slot = @splat(null),
next: u32 = 0,
pending: ?Pending = null,
pending_memory: ?std.heap.ArenaAllocator = null,

const Slot = struct {
    memory: std.heap.ArenaAllocator,
    kind: Kind,
    stamp: Stamp,
    key: Key,
    scope: ?Scope,
    listed: []const Passed,
    cached_count: u32,
    origin: Origin,
    result: Result,
};
pub const Pending = struct {
    log: Key,
    shell: Key,
    key: Key,
    stamp: Stamp,
    print: ?tree_print.Print = null,
    cwd_key: Key = @splat(0),
    spec_job: ?u32 = null,
    hit: ?Hit = null,
    served: bool = false,
};

pub fn key(bytes: []const u8) Key {
    var digest: Key = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return digest;
}

pub fn deinit(cache: *TestReuse) void {
    for (&cache.slots) |*slot| if (slot.*) |*entry| entry.memory.deinit();
    cache.clear_pending();
    cache.* = undefined;
}

pub fn configure(cache: *TestReuse, io: Io, mode: Mode) void {
    cache.mutex.lockUncancelable(io);
    defer cache.mutex.unlock(io);
    cache.clear();
    cache.mode = mode;
}

pub fn invalidate(cache: *TestReuse, io: Io) void {
    cache.mutex.lockUncancelable(io);
    defer cache.mutex.unlock(io);
    cache.clear();
}

fn clear(cache: *TestReuse) void {
    cache.generation += 1;
    cache.clear_pending();
    for (&cache.slots) |*slot| {
        if (slot.*) |*entry| entry.memory.deinit();
        slot.* = null;
    }
}

/// Invalidate results on a call whose effects cannot be proved by the test runner's stamp.
pub fn begin_effect(cache: *TestReuse, io: Io) void {
    cache.begin_run(io, false);
}

/// A single tracked test compares its before and after file proofs. Overlapping effects
/// do not have that guarantee.
pub fn begin_run(cache: *TestReuse, io: Io, known_test: bool) void {
    cache.mutex.lockUncancelable(io);
    defer cache.mutex.unlock(io);
    if (!known_test or cache.active > 0) cache.clear();
    cache.active += 1;
}

pub fn end_effect(cache: *TestReuse, io: Io) void {
    cache.mutex.lockUncancelable(io);
    defer cache.mutex.unlock(io);
    cache.active -= 1;
}

pub fn generation_if_idle(cache: *TestReuse, io: Io) ?u64 {
    cache.mutex.lockUncancelable(io);
    defer cache.mutex.unlock(io);
    return if (cache.mode == .on and cache.active == 0) cache.generation else null;
}

fn clear_pending(cache: *TestReuse) void {
    if (cache.pending_memory) |*memory| memory.deinit();
    cache.pending_memory = null;
    cache.pending = null;
}

/// Only the helper's generated log can supply a test report.
pub fn expect_log(
    cache: *TestReuse,
    gpa: Allocator,
    io: Io,
    pending: Pending,
) Allocator.Error!void {
    cache.mutex.lockUncancelable(io);
    defer cache.mutex.unlock(io);
    cache.clear_pending();
    if (!cache.current(pending.stamp)) return;
    if (pending.hit) |hit| {
        var memory: std.heap.ArenaAllocator = .init(gpa);
        errdefer memory.deinit();
        const copy = try hit.copy(memory.allocator());
        cache.pending = pending;
        cache.pending.?.hit = copy;
        cache.pending_memory = memory;
    } else cache.pending = pending;
}

pub const Match = enum { hit, ticket };

pub fn matches_shell(cache: *TestReuse, io: Io, shell: []const u8, match: Match) bool {
    cache.mutex.lockUncancelable(io);
    defer cache.mutex.unlock(io);
    const pending = cache.pending orelse return false;
    return (match == .ticket or pending.hit != null) and
        !pending.served and cache.current(pending.stamp) and
        std.mem.eql(u8, &pending.shell, &key(shell));
}

/// Returns the tree print captured alongside the pending test stamp when the pending entry
/// still matches `shell` and `cwd`. Avoids a second pre-call git scan before running `bash`.
pub fn pending_print(
    cache: *TestReuse,
    io: Io,
    shell: []const u8,
    cwd: []const u8,
) ?tree_print.Print {
    cache.mutex.lockUncancelable(io);
    defer cache.mutex.unlock(io);
    const pending = cache.pending orelse return null;
    if (pending.served or !cache.current(pending.stamp)) return null;
    if (!std.mem.eql(u8, &pending.shell, &key(shell))) return null;
    if (!std.mem.eql(u8, &pending.cwd_key, &key(cwd))) return null;
    return pending.print;
}

/// Bash calls this only after admission. Do not expose a report before that check.
/// Reuses the file stamp already computed by `test_run_tool.expect_log`, verifying the cache
/// generation is still idle and no shell has started or ended (`epoch`).
pub fn skip_shell(cache: *TestReuse, io: Io, shell: []const u8, epoch: u64) bool {
    cache.mutex.lockUncancelable(io);
    defer cache.mutex.unlock(io);
    const pending = if (cache.pending) |*value| value else return false;
    if (!cache.current(pending.stamp) or pending.stamp.shells != epoch) return false;
    if (pending.hit == null or pending.served) return false;
    if (!std.mem.eql(u8, &pending.shell, &key(shell))) return false;
    pending.served = true;
    return true;
}

pub fn take_log(
    cache: *TestReuse,
    arena: Allocator,
    io: Io,
    log: []const u8,
) Allocator.Error!?Pending {
    cache.mutex.lockUncancelable(io);
    defer cache.mutex.unlock(io);
    var pending = cache.pending orelse return null;
    if (!std.mem.eql(u8, &pending.log, &key(log))) return null;
    defer cache.clear_pending();
    if (!cache.current(pending.stamp)) return null;
    pending.hit = if (pending.served) try pending.hit.?.copy(arena) else null;
    return pending;
}

fn current(cache: *const TestReuse, stamp: Stamp) bool {
    return cache.mode == .on and cache.active == 0 and cache.generation == stamp.generation;
}

pub const Hit = struct {
    result: Result,
    note: []const u8,
    cached_count: u32,

    fn copy(hit: Hit, arena: Allocator) Allocator.Error!Hit {
        return .{
            .result = try copy_result(arena, hit.result),
            .note = try arena.dupe(u8, hit.note),
            .cached_count = hit.cached_count,
        };
    }
};

pub fn lookup(
    cache: *TestReuse,
    arena: Allocator,
    io: Io,
    kind: Kind,
    stamp: Stamp,
    query: Query,
) Allocator.Error!?Hit {
    cache.mutex.lockUncancelable(io);
    defer cache.mutex.unlock(io);
    if (!cache.current(stamp)) return null;
    var covered: ?u32 = null;
    for (0..entries_max) |offset| {
        const index = (cache.next + entries_max - 1 - offset) % entries_max;
        const entry = &cache.slots[index];
        if (entry.*) |*pass| {
            if (pass.kind != kind or !std.meta.eql(pass.stamp, stamp)) continue;
            if (std.mem.eql(u8, &pass.key, &query.key)) return try copy_hit(arena, pass);
            if (covered == null and covers(pass, query.scope)) covered = @intCast(index);
        }
    }
    const index = covered orelse return null;
    return try copy_hit(arena, &cache.slots[index].?);
}

fn covers(pass: *const Slot, scope: ?Scope) bool {
    const wide = pass.scope orelse return false;
    const narrow = scope orelse return false;
    if (wide.names.len != 0 or narrow.names.len == 0 or pass.listed.len == 0) return false;
    if (!std.mem.eql(u8, &wide.runner, &narrow.runner)) return false;
    if (narrow.names.len > scope_max or narrow.packages.len > scope_max) return false;
    const same_packages = same_items(wide.packages, narrow.packages);
    if (!same_packages and narrow.packages.len == 0) return false;
    for (narrow.names) |name| {
        if (name.len == 0 or std.mem.findScalar(u8, name, ',') != null) return false;
        if (narrow.packages.len == 0) {
            if (!listed(pass.listed, name, null)) return false;
        } else for (narrow.packages) |package| {
            if (!has_item(wide.packages, package)) return false;
            if (listed(pass.listed, name, package)) continue;
            if (!same_packages or narrow.packages.len != 1 or
                !listed(pass.listed, name, "")) return false;
        }
    }
    return true;
}

fn same_items(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!std.mem.eql(u8, x, y)) return false;
    return true;
}

fn has_item(items: []const []const u8, item: []const u8) bool {
    for (items) |value| if (std.mem.eql(u8, value, item)) return true;
    return false;
}

fn listed(passes: []const Passed, name: []const u8, package: ?[]const u8) bool {
    for (passes) |pass| {
        if (!std.mem.eql(u8, pass.name, name)) continue;
        if (package) |p| if (!std.mem.eql(u8, pass.package, p)) continue;
        return true;
    }
    return false;
}

fn copy_hit(arena: Allocator, pass: *const Slot) Allocator.Error!Hit {
    return .{
        .result = try copy_result(arena, pass.result),
        .cached_count = pass.cached_count,
        .note = if (pass.origin.line > 0) try arena.print(
            "Result of the run at line {d} of call {s}: no file changed since.",
            .{ pass.origin.line, pass.origin.call },
        ) else try arena.print(
            "Result of call {s}: no file changed since.",
            .{pass.origin.call},
        ),
    };
}

pub const Save = struct {
    kind: Kind,
    stamp: Stamp,
    query: Query,
    origin: Origin,
    result: Result,
    passed: []const Passed = &.{},
    cached_count: u32 = 0,
};

pub fn save(cache: *TestReuse, gpa: Allocator, io: Io, data: Save) Allocator.Error!void {
    if (data.result.failed or data.origin.call.len == 0) return;
    if (data.result.text.len + data.result.details_json.len > bytes_max) return;
    cache.mutex.lockUncancelable(io);
    defer cache.mutex.unlock(io);
    if (!cache.current(data.stamp)) return;
    var memory: std.heap.ArenaAllocator = .init(gpa);
    errdefer memory.deinit();
    const arena = memory.allocator();
    const entry: Slot = .{
        .memory = undefined,
        .kind = data.kind,
        .stamp = data.stamp,
        .key = data.query.key,
        .scope = try copy_scope(arena, data.query.scope),
        .listed = try copy_passes(arena, data.passed),
        .cached_count = data.cached_count,
        .origin = .{ .call = try arena.dupe(u8, data.origin.call), .line = data.origin.line },
        .result = try copy_result(arena, data.result),
    };
    const slot = &cache.slots[cache.next];
    if (slot.*) |*old| old.memory.deinit();
    slot.* = entry;
    slot.*.?.memory = memory;
    cache.next = (cache.next + 1) % entries_max;
}

fn copy_scope(arena: Allocator, opt: ?Scope) Allocator.Error!?Scope {
    const scope = opt orelse return null;
    if (scope.packages.len > scope_max or scope.names.len != 0) return null;
    const packages = try arena.alloc([]const u8, scope.packages.len);
    for (scope.packages, packages) |item, *out| {
        if (item.len > 1024) return null;
        out.* = try arena.dupe(u8, item);
    }
    return .{ .runner = scope.runner, .packages = packages, .names = &.{} };
}

fn copy_passes(arena: Allocator, passes: []const Passed) Allocator.Error![]const Passed {
    if (passes.len > evidence_max) return &.{};
    const out = try arena.alloc(Passed, passes.len);
    for (out, passes) |*dest, pass| {
        if (pass.name.len + pass.package.len > 256) return &.{};
        dest.* = .{
            .name = try arena.dupe(u8, pass.name),
            .package = try arena.dupe(u8, pass.package),
        };
    }
    return out;
}

pub fn append_note(
    arena: Allocator,
    body: []const u8,
    note: []const u8,
) Allocator.Error![]const u8 {
    const separator = if (body.len > 0 and !std.mem.endsWith(u8, body, "\n")) "\n" else "";
    return std.mem.concat(arena, u8, &.{ body, separator, note });
}

fn copy_result(arena: Allocator, result: Result) Allocator.Error!Result {
    return .{
        .text = try arena.dupe(u8, result.text),
        .details_json = try arena.dupe(u8, result.details_json),
    };
}
