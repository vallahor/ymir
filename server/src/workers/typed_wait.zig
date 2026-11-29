//! Data shared by the inline wait and the scheduler's saved wait.

const std = @import("std");
const db = @import("db.zig");
const Allocator = std.mem.Allocator;

/// Encoded in the sleeping run's wait argument. Its deadline is the run's wait_until.
pub const Targets = struct {
    targets: []const []const u8,
    handled_id: i64 = 0,
    end_marker: ?db.SavedEndMarker = null,
    delivery_call_id: i64 = 0,
};

pub const Event = struct {
    kind: db.MailKind,
    run: []const u8,
    status: ?db.EndStatus = null,
    exit: ?i64 = null,
    tip: ?[]const u8 = null,
    verdict: ?db.ReviewVerdict = null,

    pub fn from_row(row: *const db.Mail) Event {
        const ended = row.child_end orelse return .{ .kind = row.kind(), .run = row.sender };
        return .{
            .kind = .child_end,
            .run = ended.run,
            .status = ended.status,
            .exit = ended.exit,
            .tip = ended.tip,
            .verdict = ended.verdict,
        };
    }
};

pub const Result = struct {
    woke: bool,
    matched: bool,
    status: ?db.EndStatus,
    events: []const Event,
    remaining_ms: i64,

    pub fn init(events: []const Event, matched: bool, left_ms: i64) Result {
        std.debug.assert(events.len <= 1);
        if (matched) std.debug.assert(events.len == 1);
        return .{
            .woke = events.len != 0,
            .matched = matched,
            .status = if (events.len != 0) events[0].status else null,
            .events = events,
            .remaining_ms = left_ms,
        };
    }

    pub fn wake_text(result: Result, arena: Allocator) Allocator.Error![]const u8 {
        const prefix = @import("actor.zig").WAKE_PREFIX;
        const reason = if (result.matched)
            try arena.print(prefix ++ "{s} ended", .{result.events[0].run})
        else if (result.woke)
            prefix ++ "a message came"
        else
            prefix ++ "waited until the time limit";
        const data = try std.json.Stringify.valueAlloc(arena, result, .{});
        return arena.print("{s}\n{s}", .{ reason, data });
    }
};
