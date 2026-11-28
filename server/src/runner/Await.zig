//! State of one live wait. The owner can move it between a tool and its handling turn.

const Await = @This();
const std = @import("std");
const db = @import("../workers/db.zig");
const Clock = @import("../clock.zig").Clock;
const Allocator = std.mem.Allocator;

pub const Mode = enum { runs, inbox, reply };
pub const Event = struct {
    kind: db.MailKind,
    run: ?[]const u8,
    status: ?db.EndStatus = null,
    exit: ?i64 = null,
    tip: ?[]const u8 = null,
    verdict: ?db.ReviewVerdict = null,

    pub fn of(mail: *const db.Mail) Event {
        if (mail.child_end) |end| return .{
            .kind = .child_end,
            .run = end.run,
            .status = end.status,
            .exit = end.exit,
            .tip = end.tip,
            .verdict = end.verdict,
        };
        return .{ .kind = mail.kind(), .run = mail.sender };
    }
};

pub const Result = struct {
    woke: bool = true,
    matched: bool,
    status: ?db.EndStatus,
    events: []const Event,
    remaining_ms: u64,
};

memory: std.heap.ArenaAllocator,
mode: Mode,
ids: []const []const u8 = &.{},
targets_json: []const u8 = "[]",
call: i64 = 0,
deadline_ns: u64,
fingerprint: ?db.MailFingerprint = null,
passes: u32 = 0,

pub fn init(gpa: Allocator, clock: Clock, mode: Mode, wait_ms: i64) Await {
    std.debug.assert(wait_ms >= 0);
    const duration_ns = @as(u64, @intCast(wait_ms)) *| std.time.ns_per_ms;
    return .{
        .memory = .init(gpa),
        .mode = mode,
        .deadline_ns = clock.monotonic_ns() +| duration_ns,
    };
}

pub fn deinit(wait: *Await) void {
    wait.memory.deinit();
    wait.* = undefined;
}

pub fn set_ids(wait: *Await, ids: []const []const u8) Allocator.Error!void {
    const arena = wait.memory.allocator();
    const owned = try arena.alloc([]const u8, ids.len);
    for (owned, ids) |*copy, id| copy.* = try arena.dupe(u8, id);
    wait.targets_json = try std.json.Stringify.valueAlloc(arena, owned, .{});
    wait.ids = owned;
}

pub fn remaining_ms(wait: *const Await, clock: Clock) u64 {
    return @divCeil(wait.deadline_ns -| clock.monotonic_ns(), std.time.ns_per_ms);
}

pub fn poll(
    wait: *Await,
    database: db.Db,
    arena: Allocator,
    recipient: []const u8,
    limit: u32,
) db.Error![]db.Mail {
    const current = try db.wait_fingerprint(database, recipient);
    if (wait.fingerprint) |old| {
        if (current.hash == old.hash and current.count == old.count) return &.{};
    }
    const rows = try db.wait_mail_rows(database, arena, recipient, .{
        .targets_json = wait.targets_json,
        .inbox = wait.mode == .inbox,
        .call = wait.call,
        .limit = limit,
    });
    wait.fingerprint = current;
    wait.passes +|= 1;
    return rows;
}

pub fn matches(wait: *const Await, mail: *const db.Mail) bool {
    return switch (wait.mode) {
        .inbox => true,
        .reply => wait.call != 0 and mail.reply_to == wait.call,
        .runs => if (mail.child_end) |end| match: {
            for (wait.ids) |id| if (std.mem.eql(u8, end.run, id)) break :match true;
            break :match false;
        } else false,
    };
}
