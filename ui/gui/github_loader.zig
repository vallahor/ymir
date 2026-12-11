//! Run one GitHub job at a time. Only the window uses the background loader.
const Loader = @This();
const std = @import("std");
const app = @import("ymir_app");
const Source = app.GitHubSource;
const gh = app.github;
const PullRequests = @FieldType(app.App, "pulls");

source: Source,
future: ?std.Io.Future(gh.Answer) = null,
ready: std.Io.Event = .unset,
work: gh.Work = undefined,

pub fn deinit(loader: *Loader, io: std.Io) void {
    if (loader.future) |*future| {
        var answer = future.cancel(io);
        answer.deinit();
    }
    loader.source.deinit();
    loader.* = undefined;
}

pub fn pump(
    loader: *Loader,
    state: *PullRequests,
    gpa: std.mem.Allocator,
    io: std.Io,
    now: u64,
) bool {
    if (loader.future) |*future| {
        if (!loader.ready.isSet()) return false;
        state.receive(future.await(io), now);
        loader.future = null;
        loader.ready = .unset;
        return true;
    }
    if (!state.take(&loader.work)) return false;
    loader.future = io.concurrent(execute, .{ loader, gpa, io }) catch {
        var answer: gh.Answer = .{ .arena = .init(gpa), .source = state.source orelse .none };
        const message = "Could not start the GitHub loader";
        switch (loader.work) {
            .test_token, .remove => answer.settings = .{ .failed = message },
            .request => answer.payload = .{ .failed = message },
            .discover => {},
        }
        if (loader.work == .test_token) loader.work.test_token.clear();
        state.receive(answer, now);
        return true;
    };
    return false;
}

fn execute(loader: *Loader, gpa: std.mem.Allocator, io: std.Io) gh.Answer {
    defer loader.ready.set(io);
    return loader.source.execute(gpa, io, &loader.work);
}
