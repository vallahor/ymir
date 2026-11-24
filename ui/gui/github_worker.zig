//! Run one GitHub job at a time. Only the window uses the background worker.
const Worker = @This();
const std = @import("std");
const app = @import("ymir_app");
const Source = app.GitHubSource;
const gh = app.github;
const PullRequests = @FieldType(app.App, "pulls");

source: Source,
future: ?std.Io.Future(gh.Answer) = null,
ready: std.Io.Event = .unset,
work: gh.Work = undefined,

pub fn deinit(worker: *Worker, io: std.Io) void {
    if (worker.future) |*future| {
        var answer = future.cancel(io);
        answer.deinit();
    }
    worker.source.deinit();
    worker.* = undefined;
}

pub fn pump(
    worker: *Worker,
    state: *PullRequests,
    gpa: std.mem.Allocator,
    io: std.Io,
    now: u64,
) bool {
    if (worker.future) |*future| {
        if (!worker.ready.isSet()) return false;
        state.receive(future.await(io), now);
        worker.future = null;
        worker.ready = .unset;
        return true;
    }
    if (!state.take(&worker.work)) return false;
    worker.future = io.concurrent(execute, .{ worker, gpa, io }) catch {
        var answer: gh.Answer = .{ .arena = .init(gpa), .source = state.source orelse .none };
        const message = "Could not start the GitHub worker";
        switch (worker.work) {
            .test_token, .remove => answer.settings = .{ .failed = message },
            .request => answer.payload = .{ .failed = message },
            .discover => {},
        }
        if (worker.work == .test_token) worker.work.test_token.clear();
        state.receive(answer, now);
        return true;
    };
    return false;
}

fn execute(worker: *Worker, gpa: std.mem.Allocator, io: std.Io) gh.Answer {
    defer worker.ready.set(io);
    return worker.source.execute(gpa, io, &worker.work);
}
