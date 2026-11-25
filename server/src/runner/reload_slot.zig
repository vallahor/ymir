//! The agent's reload_settings{} call. The call runs on the agent's thread and waits; the
//! runner's loop owns the settings, the skills, the plugins and the MCP servers. `Slot` is the
//! one place between them: the call posts, the runner reads everything again at its next poll
//! (`Runner.reload_poll`) and puts the summary in the slot, and the call returns it.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const agent_module = @import("agent.zig");
const catalog = @import("../codemode/catalog.zig");
const agent_tools = @import("../agent/tools.zig");

/// Lua-only: codemode calls it, the provider never sees it.
pub const TOOL: catalog.Tool = .{
    .name = "reload_settings",
    .description = "Read the settings files, skills, checks, plugins and MCP servers again " ++
        "now; returns what changed. Codemode only.",
    .schema_json = "{\"type\":\"object\",\"properties\":{}}",
    .effect = .process,
    // The schema names no field: codemode drops each field given, with a note.
    .strict = true,
};

pub const TIMED_OUT = "reload_settings: the runner did not answer within 10 minutes";
/// The longest a call waits for the runner.
pub const WAIT_MS_MAX: i64 = 10 * 60 * 1000;
/// How often the waiting call looks at the slot.
pub const POLL_MS: i64 = 20;
/// The most bytes of one summary.
pub const TEXT_BYTES_MAX = 64 << 10;

pub const State = enum {
    idle,
    /// The call waits; the runner has not taken it yet.
    posted,
    /// The runner reads the files.
    running,
    /// The summary is in `text`.
    done,
    /// The call stopped waiting while the runner read the files: its summary is dropped.
    withdrawn,
};

/// Must not move while the call or the runner holds it.
pub const Slot = struct {
    gpa: Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    state: State = .idle,
    text: std.ArrayList(u8) = .empty,
    /// Wakes the runner's loop after a post; none: the loop's poll finds it.
    wake: agent_module.Wake = .none,

    pub fn init(gpa: Allocator, io: std.Io) Slot {
        return .{ .gpa = gpa, .io = io };
    }

    pub fn deinit(slot: *Slot) void {
        slot.text.deinit(slot.gpa);
        slot.* = undefined;
    }

    /// The call's side: posts the reload and waits for the summary, a stop or `wait_ms_max`.
    /// A reload that an earlier call left still runs: the call posts after it ends.
    pub fn call(
        slot: *Slot,
        arena: Allocator,
        stop: *const std.atomic.Value(bool),
        wait_ms_max: i64,
    ) Allocator.Error!catalog.Result {
        assert(wait_ms_max >= 0);
        const rounds_max: u64 = @intCast(@divFloor(wait_ms_max, POLL_MS) + 1);
        var posted = false;
        var round: u64 = 0;
        while (round < rounds_max) : (round += 1) {
            if (stop.load(.acquire)) return slot.leave(posted, agent_tools.INTERRUPTED);
            if (posted) {
                if (try slot.summary(arena)) |text| return .{ .text = text };
            } else if (slot.post()) {
                posted = true;
                slot.wake.call();
                continue;
            }
            slot.io.sleep(.fromMilliseconds(POLL_MS), .awake) catch |err| switch (err) {
                error.Canceled => return slot.leave(posted, agent_tools.INTERRUPTED),
            };
        }
        return slot.leave(posted, TIMED_OUT);
    }

    /// True when the slot was free and now holds the call.
    fn post(slot: *Slot) bool {
        slot.mutex.lockUncancelable(slot.io);
        defer slot.mutex.unlock(slot.io);
        // One agent thread calls: a call never finds another one posted.
        assert(slot.state == .idle or slot.state == .withdrawn);
        if (slot.state == .withdrawn) return false;
        slot.state = .posted;
        return true;
    }

    /// The summary when the runner gave it; null: the call waits on.
    fn summary(slot: *Slot, arena: Allocator) Allocator.Error!?[]const u8 {
        slot.mutex.lockUncancelable(slot.io);
        defer slot.mutex.unlock(slot.io);
        switch (slot.state) {
            .done => {
                const text = try arena.dupe(u8, slot.text.items);
                slot.state = .idle;
                return text;
            },
            .posted, .running => return null,
            // Only this call leaves posted or running for these.
            .idle, .withdrawn => unreachable,
        }
    }

    /// The call stops waiting: a posted reload never runs, a running one ends unread.
    fn leave(slot: *Slot, posted: bool, text: []const u8) catalog.Result {
        if (!posted) return .{ .text = text, .failed = true };
        slot.mutex.lockUncancelable(slot.io);
        defer slot.mutex.unlock(slot.io);
        slot.state = switch (slot.state) {
            .running => .withdrawn,
            .posted, .done, .idle, .withdrawn => .idle,
        };
        return .{ .text = text, .failed = true };
    }

    /// The runner's side: true once for a posted call, which then runs.
    pub fn take(slot: *Slot) bool {
        slot.mutex.lockUncancelable(slot.io);
        defer slot.mutex.unlock(slot.io);
        if (slot.state != .posted) return false;
        slot.state = .running;
        return true;
    }

    /// The runner's summary of the call it took; a call that left gets none.
    /// (`take` and `finish` run on the runner's thread.)
    pub fn finish(slot: *Slot, text: []const u8) Allocator.Error!void {
        slot.mutex.lockUncancelable(slot.io);
        defer slot.mutex.unlock(slot.io);
        switch (slot.state) {
            .running => {
                slot.text.clearRetainingCapacity();
                const size = @min(text.len, TEXT_BYTES_MAX);
                try slot.text.appendSlice(slot.gpa, text[0..size]);
                slot.state = .done;
            },
            .withdrawn => slot.state = .idle,
            .idle, .posted, .done => unreachable,
        }
    }
};

const testing = std.testing;

/// The runner's side in a test: takes the posted call and answers it.
fn answer(slot: *Slot) void {
    var round: u32 = 0;
    while (round < 60_000) : (round += 1) {
        if (slot.take()) {
            slot.finish("settings: no key changed") catch return;
            return;
        }
        slot.io.sleep(.fromMilliseconds(1), .awake) catch return;
    }
}

test "reload slot: a call returns the runner's summary; a stop returns before a post" {
    var slot: Slot = .init(testing.allocator, testing.io);
    defer slot.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var stop: std.atomic.Value(bool) = .init(false);
    const runner = try std.Thread.spawn(.{}, answer, .{&slot});
    const result = try slot.call(arena_state.allocator(), &stop, WAIT_MS_MAX);
    runner.join();
    try testing.expectEqualStrings("settings: no key changed", result.text);
    try testing.expect(!result.failed);
    try testing.expectEqual(State.idle, slot.state);

    stop.store(true, .release);
    const stopped = try slot.call(arena_state.allocator(), &stop, WAIT_MS_MAX);
    try testing.expectEqualStrings(agent_tools.INTERRUPTED, stopped.text);
    try testing.expect(stopped.failed);
    try testing.expectEqual(State.idle, slot.state);
}

test "reload slot: a call waits for a reload an earlier call left; its summary is dropped" {
    var slot: Slot = .init(testing.allocator, testing.io);
    defer slot.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var stop: std.atomic.Value(bool) = .init(false);
    slot.state = .withdrawn;
    const waited = try slot.call(arena_state.allocator(), &stop, 0);
    try testing.expectEqualStrings(TIMED_OUT, waited.text);
    try testing.expect(waited.failed);
    try testing.expectEqual(State.withdrawn, slot.state);
    try slot.finish("dropped");
    try testing.expectEqual(State.idle, slot.state);
    try testing.expectEqual(@as(usize, 0), slot.text.items.len);
}
