//! The size walk of Settings > Storage off the UI thread. The walk of a deep state folder took
//! tens of milliseconds on the UI thread (the reference walks on a worker too:
//! src/gui/app_disk.odin:16-92). A job measures the state folder and its pasted texts with
//! `storage_scan.measure`, which bounds the depth (`DEPTH_MAX`) and the entries
//! (`STEPS_MAX`). The job owns its folder handle and closes it. A job that ends sets its wake and pushes the
//! renderer's wake event, so the frame loop's wait ends. The page shows the rows with no size
//! while it measures.
const StorageJob = @This();
const std = @import("std");
const gui = @import("gui");
const ymir_app = @import("ymir_app");
const ymir_client = @import("ymir_client");
const storage_scan = @import("storage_scan.zig");

const Io = std.Io;
const Dir = Io.Dir;
const App = ymir_app.App;
const Wake = ymir_client.Wake;
const Sizes = @FieldType(App, "storage_page").Sizes;
const log = std.log.scoped(.storage_job);

future: Io.Future(Sizes),
wake: Wake,

/// Starts a walk when the page asks for sizes, and gives an ended walk to the page. True when
/// the page changed. `job` is null while no walk runs.
pub fn pump(job: *?StorageJob, io: Io, app: *App, dir: ?Dir, wake_type: u32) bool {
    const page = &app.storage_page;
    const finished = finish(job, io, app);
    if (job.* != null) return false;
    if (page.state != .requested) return finished;
    const root = dir orelse {
        page.state = .{ .ready = .{ .state = .unreadable, .pastes = .unreadable } };
        return true;
    };
    // The walk gets its own handle: the caller may close `root` while it runs.
    const own = root.openDir(io, ".", .{ .iterate = true }) catch |err| {
        log.warn("Could not open the state folder: {t}", .{err});
        page.state = .{ .ready = .{ .state = .unreadable, .pastes = .unreadable } };
        return true;
    };
    const wake: Wake = Wake.init() catch |err| {
        own.close(io);
        log.warn("Could not start the storage walk: {t}", .{err});
        page.state = .{ .ready = .{ .state = .unreadable, .pastes = .unreadable } };
        return true;
    };
    const arguments = .{ io, own, wake, wake_type };
    // With no concurrency the walk runs here: it ends with its wake set.
    const future = io.concurrent(walk, arguments) catch |err| switch (err) {
        error.ConcurrencyUnavailable => io.async(walk, arguments),
    };
    job.* = .{ .future = future, .wake = wake };
    page.state = .measuring;
    return true;
}

/// Waits for a running walk and gives it to the page, at most `timeout_ms`: a scripted run
/// draws its next frame with the sizes in. True when the page changed.
pub fn settle(
    job: *?StorageJob,
    io: Io,
    app: *App,
    timeout_ms: u32,
) error{ SystemResources, Timeout }!bool {
    const running = &(job.* orelse return false);
    if (!try Wake.wait_ready(running.wake.handle(), timeout_ms)) return error.Timeout;
    return finish(job, io, app);
}

/// Gives an ended walk to the page. True when the page changed.
fn finish(job: *?StorageJob, io: Io, app: *App) bool {
    const running = &(job.* orelse return false);
    const ended = Wake.wait_ready(running.wake.handle(), 0) catch |err| {
        log.warn("Could not poll the storage walk: {t}", .{err});
        return false;
    };
    if (!ended) return false;
    const sizes = running.future.await(io);
    running.wake.deinit();
    job.* = null;
    const page = &app.storage_page;
    switch (page.state) {
        // A click on Refresh during the walk: the next pump walks again.
        .idle, .requested, .ready => return false,
        .measuring => page.state = .{ .ready = sizes },
    }
    return true;
}

/// The wake handle of a running walk.
pub fn wait_handle(job: *const StorageJob) u32 {
    return job.wake.handle();
}

/// Ends a running walk.
pub fn deinit(job: *StorageJob, io: Io) void {
    _ = job.future.cancel(io);
    job.wake.deinit();
    job.* = undefined;
}

/// The walk: measures `dir` and closes it.
fn walk(io: Io, dir: Dir, wake: Wake, wake_type: u32) Sizes {
    defer {
        wake.set();
        if (wake_type != 0) gui.window.push_wake(wake_type);
    }
    defer dir.close(io);
    return .{
        .state = storage_scan.measure(io, dir, "."),
        .pastes = storage_scan.measure(io, dir, "pastes"),
    };
}

test "storage job: a refresh measures the sizes off the UI thread without following links" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var app: App = .init(gpa);
    defer app.deinit();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var job: ?StorageJob = null;
    defer if (job) |*running| running.deinit(io);

    app.storage_page.state = .requested;
    try std.testing.expect(pump(&job, io, &app, tmp.dir, 0));
    // The walk does not run on the UI thread.
    try std.testing.expect(app.storage_page.state == .measuring);
    try std.testing.expect(try settle(&job, io, &app, 10_000));
    try std.testing.expect(app.storage_page.state.ready.pastes == .missing);
    try std.testing.expect(!pump(&job, io, &app, tmp.dir, 0));

    const pastes = try tmp.dir.createDirPathOpen(io, "pastes/nested", .{});
    defer pastes.close(io);
    try pastes.writeFile(io, .{ .sub_path = "paste.txt", .data = "four" });
    if (@import("builtin").os.tag != .windows) {
        try pastes.symLink(io, "paste.txt", "not-a-paste", .{});
    }
    app.storage_page.state = .requested;
    try std.testing.expect(pump(&job, io, &app, tmp.dir, 0));
    try std.testing.expect(try settle(&job, io, &app, 10_000));
    try std.testing.expectEqual(4, app.storage_page.state.ready.pastes.bytes);
}

test "storage job: a refresh during a walk walks again" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var app: App = .init(gpa);
    defer app.deinit();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var job: ?StorageJob = null;
    defer if (job) |*running| running.deinit(io);

    app.storage_page.state = .requested;
    try std.testing.expect(pump(&job, io, &app, tmp.dir, 0));
    app.storage_page.state = .requested;
    try std.testing.expect(!try settle(&job, io, &app, 10_000));
    try std.testing.expect(app.storage_page.state == .requested);
    try std.testing.expect(pump(&job, io, &app, tmp.dir, 0));
    try std.testing.expect(app.storage_page.state == .measuring);
    try std.testing.expect(try settle(&job, io, &app, 10_000));
    try std.testing.expect(app.storage_page.state == .ready);
}
