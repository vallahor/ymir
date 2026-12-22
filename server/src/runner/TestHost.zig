//! A scheduler host for coordination tests: it serves the requests of the scheduler on the
//! project db and rings the bells of the runs. Its runners spawn nothing.

const std = @import("std");
const testing = std.testing;
const db_module = @import("../subagent/db.zig");
const Bell = @import("../subagent/bell.zig");
const requests = @import("../subagent/requests.zig");
const run_module = @import("../subagent/run.zig");
const Scheduler = @import("../subagent/scheduler.zig");

const TestHost = @This();

db: db_module.Db,
bell: Bell,
scheduler: Scheduler = undefined,
context: u8 = 0,
stop: std.atomic.Value(bool) = .init(false),
/// Non-empty: each running consultant ends its turn with this answer.
answer: []const u8 = "",

pub fn spawn(_: *anyopaque, _: *const run_module.Run) void {}
pub fn kill(_: *anyopaque, _: *const run_module.Run) void {}
pub fn begin(_: *anyopaque, _: u32, _: *const run_module.Run) void {}

pub fn ring(context: *anyopaque, who: []const u8) void {
    const host: *TestHost = @ptrCast(@alignCast(context));
    var ports_buffer: [4]u16 = undefined;
    const ports = db_module.bell_ports(host.db, who, &ports_buffer) catch return;
    for (ports) |port| host.bell.ring(testing.io, port);
}

pub fn serve(host: *TestHost) void {
    // The real host always gives its io. The single-threaded fallback has no allocator, so its
    // git calls fail and a workflow start in a folder with no commit gets no reply.
    if (host.scheduler.options.io == null) host.scheduler.options.io = testing.io;
    var round: u32 = 0;
    while (round < 20_000 and !host.stop.load(.acquire)) : (round += 1) {
        if (requests.serve(&host.scheduler)) |_| {} else |err| std.log.debug(
            "test host: serve: {t}",
            .{err},
        );
        if (host.answer.len > 0) {
            for (host.scheduler.actor.entries.items, 0..) |entry, index| {
                if (entry.run.role != .consultant or entry.run.state != .running) continue;
                host.scheduler.send(.{ .turn_ended = .{
                    .run = @intCast(index),
                    .end = .{ .done = host.answer },
                } }) catch |err| std.log.debug("test host: send: {t}", .{err});
            }
        }
        // std rounds the time left down to whole ms: a 1 ms wait polls 0 ms and returns
        // at once, so 20_000 rounds could end in under a second. 2 ms waits at least 1 ms.
        _ = host.bell.wait(testing.io, 2);
    }
}
