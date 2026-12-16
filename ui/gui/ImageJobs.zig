//! The reads and decodes of images off the UI thread. A frame that showed new images read
//! each file and decoded it on the UI thread, and a draw decoded again the texture that the
//! store freed after `ImageStore.TEXTURE_IDLE_FRAMES` (the reference loads on a worker too:
//! src/gui/app_img_load.odin:12-42). Now a job reads and decodes one image on a worker. Its
//! input moves into the task, and its pixels come back when the job ends. The draw shows the
//! image's placeholder in its final box until then. A task that ends sets its wake and pushes
//! the renderer's wake event, so the frame loop's wait ends.
const ImageJobs = @This();
const std = @import("std");
const gui = @import("gui");
const ymir_app = @import("ymir_app");
const ymir_client = @import("ymir_client");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const App = ymir_app.App;
const Renderer = gui.window.Renderer;
const ImageStore = gui.ImageStore;
const ImageId = ImageStore.ImageId;
const ImagePipeline = @FieldType(App, "images");
const Timeline = @FieldType(App, "timeline");
const Wake = ymir_client.Wake;
const log = std.log.scoped(.image_jobs);

/// The jobs that run at once; a load or a texture waits for a free slot.
pub const JOBS_MAX = 4;
/// The queued loads that one `pump` takes, as the frame took them before the jobs.
const READS_PER_PUMP_MAX = 4;

slots: [JOBS_MAX]?Job = @splat(null),

const Job = struct {
    future: Io.Future(Outcome),
    wake: Wake,
    target: Target,
};

/// What the outcome of a job goes to.
const Target = union(enum) {
    /// A new image of the pipeline: its source (owned by the job).
    load: []u8,
    /// The texture of a registered image that the store freed.
    texture: ImageId,
};

/// What a task reads; it owns the slice.
const Input = union(enum) {
    /// Encoded bytes read on the UI thread (a `mem:` copy or a sent image).
    bytes: []u8,
    /// The path of a local file.
    file: []u8,
};

/// What a task gives back; the slices are the renderer's gpa.
const Outcome = union(enum) {
    decoded: Decoded,
    failed: ImagePipeline.ReadError,
};

const Decoded = struct { encoded: []u8, image: ImageStore.Decoded };

/// Ends the jobs and frees what they made. `gpa` is the renderer's.
pub fn deinit(jobs: *ImageJobs, gpa: Allocator, io: Io) void {
    for (&jobs.slots) |*slot| {
        const job = &(slot.* orelse continue);
        const outcome = job.future.cancel(io);
        free_outcome(gpa, outcome);
        free_target(gpa, job.target);
        job.wake.deinit();
        slot.* = null;
    }
    jobs.* = undefined;
}

/// The wake handle of a running job; null: none runs.
pub fn wait_handle(jobs: *const ImageJobs) ?u32 {
    for (&jobs.slots) |*slot| {
        if (slot.*) |*job| return job.wake.handle();
    }
    return null;
}

/// Takes the ended jobs into the store and the pipeline, then starts jobs for the textures
/// the last draw wanted and for the queued loads. True when an image changed.
pub fn pump(jobs: *ImageJobs, app: *App, renderer: *Renderer) bool {
    var changed = false;
    for (&jobs.slots) |*slot| {
        const job = &(slot.* orelse continue);
        const ended = Wake.wait_ready(job.wake.handle(), 0) catch |err| {
            log.warn("Could not poll an image job: {t}", .{err});
            continue;
        };
        if (!ended) continue;
        const outcome = job.future.await(renderer.io);
        const target = job.target;
        job.wake.deinit();
        slot.* = null;
        take(app, renderer, target, outcome);
        changed = true;
    }
    jobs.start_textures(renderer);
    if (jobs.start_loads(app, renderer)) changed = true;
    return changed;
}

/// Waits for the running jobs and takes them, at most `timeout_ms` for each: a scripted run
/// draws its next frame with the images in. True when an image changed.
pub fn settle(
    jobs: *ImageJobs,
    app: *App,
    renderer: *Renderer,
    timeout_ms: u32,
) error{ SystemResources, Timeout }!bool {
    var changed = false;
    for (0..JOBS_MAX * READS_PER_PUMP_MAX + 1) |_| {
        const handle = jobs.wait_handle() orelse return changed;
        if (!try Wake.wait_ready(handle, timeout_ms)) return error.Timeout;
        if (jobs.pump(app, renderer)) changed = true;
    }
    return changed;
}

fn take(app: *App, renderer: *Renderer, target: Target, outcome: Outcome) void {
    const gpa = renderer.gpa;
    switch (target) {
        .load => |src| {
            defer gpa.free(src);
            const result = register(renderer, outcome);
            app.images.complete_load(app.gpa, src, result, renderer.now_ms()) catch |err|
                log.warn("Image cache error: {t}", .{err});
        },
        .texture => |id| switch (outcome) {
            .decoded => |decoded| {
                gpa.free(decoded.encoded);
                renderer.images.adopt(gpa, id, decoded.image);
            },
            // The next draw wants the texture again.
            .failed => |err| log.warn("Could not decode an image again: {t}", .{err}),
        },
    }
}

/// The load result of a new image's outcome; the store takes the pixels.
fn register(renderer: *Renderer, outcome: Outcome) ImagePipeline.LoadResult {
    const decoded = switch (outcome) {
        .decoded => |decoded| decoded,
        .failed => return .{ .failed = .{ .retryable = false } },
    };
    defer renderer.gpa.free(decoded.encoded);
    const store = &renderer.images;
    const source = store.insert(renderer.gpa, decoded.encoded, decoded.image) catch
        return .{ .failed = .{ .retryable = false } };
    return switch (store.info(source).?) {
        .ready => |dimensions| .{ .ready = .{
            .source = source,
            .width = @max(1, dimensions.width),
            .height = @max(1, dimensions.height),
        } },
        .failed => |reason| .{ .failed = .{ .reason = reason } },
    };
}

/// Starts a decode for the wanted textures while a slot is free.
fn start_textures(jobs: *ImageJobs, renderer: *Renderer) void {
    const store = &renderer.images;
    for (0..ImageStore.ENTRIES_MAX) |_| {
        const index = store.wanted.findFirstSet() orelse return;
        const id: ImageId = @fromBackingInt(@as(u32, @intCast(index)));
        if (jobs.decoding(id)) {
            store.wanted.unset(index);
            continue;
        }
        const slot = jobs.free_slot() orelse return;
        const copy = renderer.gpa.dupe(u8, store.encoded_of(id)) catch |err| {
            log.warn("Could not decode an image again: {t}", .{err});
            return;
        };
        start(slot, renderer, .{ .bytes = copy }, .{ .texture = id }) catch |err| {
            renderer.gpa.free(copy);
            log.warn("Could not decode an image again: {t}", .{err});
            return;
        };
        store.wanted.unset(index);
    }
}

/// Starts a job for the queued loads while a slot is free. True when a load ended in the
/// pipeline (a source that cannot be read, or a sent image not in a timeline yet).
fn start_loads(jobs: *ImageJobs, app: *App, renderer: *Renderer) bool {
    var changed = false;
    const timelines = [_]*const Timeline{ &app.timeline, &app.subagent_timeline };
    for (0..READS_PER_PUMP_MAX) |_| {
        const slot = jobs.free_slot() orelse break;
        const read = (app.images.read_next(app.gpa, &timelines, renderer.now_ms()) catch |err| {
            log.warn("Image load state error: {t}", .{err});
            return true;
        }) orelse break;
        const src, const input: Input = switch (read) {
            .completed => {
                changed = true;
                continue;
            },
            .ready => |loaded| .{ loaded.src, .{ .bytes = loaded.bytes } },
            .file => |path| .{ path, .{ .file = path } },
        };
        defer app.gpa.free(src);
        if (start_load(slot, app, renderer, src, input)) |_| {} else |err| {
            log.warn("Could not start an image load: {t}", .{err});
            const failed: ImagePipeline.LoadResult = .{ .failed = .{ .retryable = false } };
            app.images.complete_load(app.gpa, src, failed, renderer.now_ms()) catch |cache_err|
                log.warn("Image cache error: {t}", .{cache_err});
            changed = true;
        }
    }
    return changed;
}

/// Starts the load of `src` with copies in the renderer's gpa; `input` stays the caller's.
fn start_load(
    slot: *?Job,
    app: *App,
    renderer: *Renderer,
    src: []const u8,
    input: Input,
) (Allocator.Error || Wake.InitError)!void {
    const gpa = renderer.gpa;
    const owned_src = try gpa.dupe(u8, src);
    errdefer gpa.free(owned_src);
    const owned: Input = switch (input) {
        .bytes => |bytes| bytes: {
            defer app.gpa.free(bytes);
            break :bytes .{ .bytes = try gpa.dupe(u8, bytes) };
        },
        .file => .{ .file = try gpa.dupe(u8, src) },
    };
    errdefer free_input(gpa, owned);
    try start(slot, renderer, owned, .{ .load = owned_src });
}

/// Starts the task in `slot`; it owns `input` once this returns.
fn start(slot: *?Job, renderer: *Renderer, input: Input, target: Target) Wake.InitError!void {
    std.debug.assert(slot.* == null);
    const wake: Wake = try .init();
    errdefer comptime unreachable;
    const io = renderer.io;
    const limits = renderer.images.limits;
    const arguments = .{ renderer.gpa, io, limits, input, wake, renderer.wake_type };
    // With no concurrency the task runs here: it ends with its wake set.
    const future = io.concurrent(run, arguments) catch |err| switch (err) {
        error.ConcurrencyUnavailable => io.async(run, arguments),
    };
    slot.* = .{ .future = future, .wake = wake, .target = target };
}

/// The task: owns `input` and frees it, or gives its bytes back in the outcome.
fn run(
    gpa: Allocator,
    io: Io,
    limits: ImageStore.Limits,
    input: Input,
    wake: Wake,
    wake_type: u32,
) Outcome {
    defer notify(wake, wake_type);
    const encoded = switch (input) {
        .bytes => |bytes| bytes,
        .file => |path| read: {
            defer gpa.free(path);
            break :read ImagePipeline.read_file(io, gpa, path) catch |err|
                return .{ .failed = err };
        },
    };
    const image = ImageStore.decode(limits, gpa, encoded) catch |err| {
        gpa.free(encoded);
        return .{ .failed = err };
    };
    return .{ .decoded = .{ .encoded = encoded, .image = image } };
}

/// Ends a task's wait: its own wake, and the frame loop's.
fn notify(wake: Wake, wake_type: u32) void {
    wake.set();
    gui.window.push_wake(wake_type);
}

fn decoding(jobs: *const ImageJobs, id: ImageId) bool {
    for (&jobs.slots) |*slot| {
        const job = &(slot.* orelse continue);
        switch (job.target) {
            .texture => |texture| if (texture == id) return true,
            .load => {},
        }
    }
    return false;
}

fn free_slot(jobs: *ImageJobs) ?*?Job {
    for (&jobs.slots) |*slot| {
        if (slot.* == null) return slot;
    }
    return null;
}

fn free_input(gpa: Allocator, input: Input) void {
    switch (input) {
        inline else => |bytes| gpa.free(bytes),
    }
}

fn free_target(gpa: Allocator, target: Target) void {
    switch (target) {
        .load => |src| gpa.free(src),
        .texture => {},
    }
}

fn free_outcome(gpa: Allocator, outcome: Outcome) void {
    switch (outcome) {
        .decoded => |decoded| {
            gpa.free(decoded.encoded);
            decoded.image.deinit(gpa);
        },
        .failed => {},
    }
}

test "image jobs: a frame with a new image file does not read or decode it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var renderer: Renderer = undefined;
    try renderer.init(gpa, io, .{ .target = .offscreen, .width = 64, .height = 64 });
    defer renderer.deinit();
    var app: App = .init(gpa);
    defer app.deinit();
    var jobs: ImageJobs = .{};
    defer jobs.deinit(renderer.gpa, io);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var sample: gui.png.Image = try .init(gpa, 3, 2);
    defer sample.deinit(gpa);
    var encoded: std.Io.Writer.Allocating = .init(gpa);
    defer encoded.deinit();
    try gui.png.encode(gpa, sample, &encoded.writer);
    try tmp.dir.writeFile(io, .{ .sub_path = "sample.png", .data = encoded.written() });
    const path = try tmp.dir.realPathFileAlloc(io, "sample.png", gpa);
    defer gpa.free(path);

    _ = try app.images.get(gpa, path, 0);
    _ = jobs.pump(&app, &renderer);
    const entry = app.images.cache.get(path) orelse return error.NoEntry;
    try std.testing.expectEqual(null, entry.source);

    try std.testing.expect(try jobs.settle(&app, &renderer, 10_000));
    const loaded = app.images.cache.get(path) orelse return error.NoEntry;
    const source = loaded.source orelse return error.NotLoaded;
    const size = renderer.image_size(source) orelse return error.NotLoaded;
    try std.testing.expectEqual(3, size.width);
    try std.testing.expectEqual(2, size.height);
}

test "image jobs: a draw of an evicted texture decodes it on a job, not in the draw" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var renderer: Renderer = undefined;
    try renderer.init(gpa, io, .{ .target = .offscreen, .width = 64, .height = 64 });
    defer renderer.deinit();
    var app: App = .init(gpa);
    defer app.deinit();
    var jobs: ImageJobs = .{};
    defer jobs.deinit(renderer.gpa, io);
    var sample: gui.png.Image = try .init(gpa, 3, 2);
    defer sample.deinit(gpa);
    var encoded: std.Io.Writer.Allocating = .init(gpa);
    defer encoded.deinit();
    try gui.png.encode(gpa, sample, &encoded.writer);
    const store = &renderer.images;
    const id = try store.register(renderer.gpa, encoded.written());
    for (0..ImageStore.TEXTURE_IDLE_FRAMES + 1) |_| store.begin_frame(renderer.gpa);
    try std.testing.expectEqual(null, store.resolve(id));

    try std.testing.expect(try jobs.settle(&app, &renderer, 10_000) == false);
    try std.testing.expect(jobs.pump(&app, &renderer) == false);
    try std.testing.expect(try jobs.settle(&app, &renderer, 10_000));
    const view = store.resolve(id) orelse return error.NotDecoded;
    try std.testing.expectEqual(3, view.dimensions.width);
}

test "image jobs: a redraw while a texture decodes does not decode it twice" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var renderer: Renderer = undefined;
    try renderer.init(gpa, io, .{ .target = .offscreen, .width = 64, .height = 64 });
    defer renderer.deinit();
    var app: App = .init(gpa);
    defer app.deinit();
    var jobs: ImageJobs = .{};
    defer jobs.deinit(renderer.gpa, io);
    var sample: gui.png.Image = try .init(gpa, 3, 2);
    defer sample.deinit(gpa);
    var encoded: std.Io.Writer.Allocating = .init(gpa);
    defer encoded.deinit();
    try gui.png.encode(gpa, sample, &encoded.writer);
    const store = &renderer.images;
    const id = try store.register(renderer.gpa, encoded.written());
    for (0..ImageStore.TEXTURE_IDLE_FRAMES + 1) |_| store.begin_frame(renderer.gpa);
    try std.testing.expectEqual(null, store.resolve(id));

    try std.testing.expect(jobs.pump(&app, &renderer) == false);
    // A second frame draws the placeholder before the first decode is taken, marking the id again.
    try std.testing.expectEqual(null, store.resolve(id));
    try std.testing.expect(store.wanted.isSet(@backingInt(id)));

    try std.testing.expect(try jobs.settle(&app, &renderer, 10_000));
    try std.testing.expectEqual(null, jobs.wait_handle());
    try std.testing.expect(!store.wanted.isSet(@backingInt(id)));
    const view = store.resolve(id) orelse return error.NotDecoded;
    try std.testing.expectEqual(3, view.dimensions.width);
}
