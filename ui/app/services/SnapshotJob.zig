//! The decode of a sidebar open's subscribe reply and the build of its timeline, off the UI
//! thread: a large session's reply is megabytes of JSON, and the frame that took it froze
//! while it decoded (the reference builds the history on a worker too:
//! src/gui/app_hist.odin:14-70). The reply bytes move into the task; the decoded result and
//! the timeline come back with `finish`. The task sets `wake` when it ends, and the frame loop
//! waits on that handle while the job runs (`link.wait_handle`).
const SnapshotJob = @This();
const std = @import("std");
const ymir_client = @import("ymir_client");
const session_views = @import("../state/session_views.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Timeline = ymir_client.timeline.Timeline;
const Wake = ymir_client.Wake;
const wire = ymir_client.wire;

io: Io,
future: Io.Future(Outcome),
wake: Wake,
/// The `session/subscribe` request; its client slot keeps the reply until the job ends.
request: i64,
session: session_views.Id,

pub const StartError = Allocator.Error || Wake.InitError;
pub const DecodeError = Allocator.Error || ymir_client.timeline.Error;

/// What the task gives back; `deinit` frees it.
pub const Outcome = struct {
    arena: std.heap.ArenaAllocator,
    result: Result,

    pub fn deinit(outcome: *Outcome) void {
        switch (outcome.result) {
            .ready => |*ready| ready.timeline.deinit(),
            .refused, .failed => {},
        }
        outcome.arena.deinit();
        outcome.* = undefined;
    }
};

pub const Result = union(enum) {
    /// The result, with the timeline of its snapshot (empty with no snapshot).
    ready: Ready,
    /// An error reply, or a reply that does not decode: the client's slot reports it.
    refused,
    failed: DecodeError,
};

pub const Ready = struct {
    /// Its slices live in the outcome's arena.
    subscribed: wire.SubscribeResult,
    timeline: Timeline,
};

/// The reply line of a subscribe; the error object stays a value: the client decodes it.
const Reply = struct {
    result: ?wire.SubscribeResult = null,
    @"error": ?std.json.Value = null,
};

const DECODE: std.json.ParseOptions = .{
    .ignore_unknown_fields = true,
    .allocate = .alloc_always,
};

/// Starts the decode of `line`, a copy of the reply of `request` (a subscribe of `session`).
pub fn start(
    gpa: Allocator,
    io: Io,
    line: []const u8,
    request: i64,
    session: []const u8,
) StartError!SnapshotJob {
    var wake: Wake = try .init();
    errdefer wake.deinit();
    const owned = try gpa.dupe(u8, line);
    errdefer comptime unreachable;
    // With no concurrency the task runs here: it ends with its wake set.
    const future = io.concurrent(decode, .{ gpa, owned, wake }) catch |err| switch (err) {
        error.ConcurrencyUnavailable => io.async(decode, .{ gpa, owned, wake }),
    };
    return .{
        .io = io,
        .future = future,
        .wake = wake,
        .request = request,
        .session = .of(session),
    };
}

/// The handle that is ready when the task ended.
pub fn wait_handle(job: *const SnapshotJob) u32 {
    return job.wake.handle();
}

/// The task ended: `finish` does not wait.
pub fn ended(job: *const SnapshotJob) error{SystemResources}!bool {
    return Wake.wait_ready(job.wake.handle(), 0);
}

/// Takes the outcome (the caller frees it) and ends the job.
pub fn finish(job: *SnapshotJob) Outcome {
    const outcome = job.future.await(job.io);
    job.wake.deinit();
    job.* = undefined;
    return outcome;
}

/// Ends the job and frees what it made.
pub fn deinit(job: *SnapshotJob) void {
    var outcome = job.future.cancel(job.io);
    outcome.deinit();
    job.wake.deinit();
    job.* = undefined;
}

/// The task: owns `line` and frees it.
fn decode(gpa: Allocator, line: []u8, wake: Wake) Outcome {
    defer wake.set();
    defer gpa.free(line);
    var outcome: Outcome = .{ .arena = .init(gpa), .result = .refused };
    const arena = outcome.arena.allocator();
    const reply = std.json.parseFromSliceLeaky(Reply, arena, line, DECODE) catch |err| {
        switch (err) {
            error.OutOfMemory => outcome.result = .{ .failed = error.OutOfMemory },
            else => {},
        }
        return outcome;
    };
    if (reply.@"error" != null) return outcome;
    const subscribed = reply.result orelse return outcome;
    var timeline: Timeline = .init(gpa);
    if (subscribed.snapshot) |snapshot| {
        timeline.load(arena, snapshot) catch |err| {
            timeline.deinit();
            outcome.result = .{ .failed = err };
            return outcome;
        };
    }
    outcome.result = .{ .ready = .{ .subscribed = subscribed, .timeline = timeline } };
    return outcome;
}

const testing = std.testing;

test "snapshot job: a reply becomes a result and its timeline off the calling thread" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const line =
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{\"last_seq\":2,\"snapshot\":{" ++
        "\"snapshot_seq\":2,\"session\":{\"id\":\"s_1\",\"status\":\"idle\",\"last_seq\":2}," ++
        "\"items\":[{\"id\":\"i_1\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
        "\"data\":{\"text\":\"Hello\"}}]}}}";
    var job: SnapshotJob = try .start(testing.allocator, testing.io, line, 4, "s_1");
    try testing.expect(try Wake.wait_ready(job.wait_handle(), 10_000));
    try testing.expect(try job.ended());
    var outcome = job.finish();
    defer outcome.deinit();
    const ready = switch (outcome.result) {
        .ready => |*ready| ready,
        .refused, .failed => return error.NotReady,
    };
    try testing.expectEqual(2, ready.subscribed.last_seq);
    try testing.expectEqualStrings("s_1", ready.subscribed.snapshot.?.session.id);
    try testing.expectEqual(1, ready.timeline.rows.len);
    try testing.expectEqualStrings("Hello", ready.timeline.row(0).body);
}

test "snapshot job: an error reply and a broken line are refused" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const lines = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"error\":{\"code\":-32000,\"message\":\"gone\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":",
    };
    for (lines) |line| {
        var job: SnapshotJob = try .start(testing.allocator, testing.io, line, 4, "s_1");
        try testing.expect(try Wake.wait_ready(job.wait_handle(), 10_000));
        var outcome = job.finish();
        defer outcome.deinit();
        try testing.expectEqual(.refused, std.meta.activeTag(outcome.result));
    }
}

test "snapshot job: a job left running is ended and freed" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const line = "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{\"last_seq\":0}}";
    var job: SnapshotJob = try .start(testing.allocator, testing.io, line, 4, "s_1");
    job.deinit();
}
