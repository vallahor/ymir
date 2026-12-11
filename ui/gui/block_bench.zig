//! The longest block of the UI thread in three cases: opening a large session, a frame that
//! shows 8 new images read from disk (and the frame that shows them again after their
//! textures were freed), and opening Settings > Storage on a deep folder. Each case runs the
//! frames of the app loop (main.zig `app_loop`) without waiting between them, and times each
//! frame's work on the UI thread until the case is done. A frame with nothing to do is short:
//! the longest frame is the block a user sees as a freeze.
//!
//! zig build bench_block -Doptimize=ReleaseFast
//! The files go to $YMIR_SCRATCH, else $TMPDIR, else /tmp, and are removed at the end.
const std = @import("std");
const gui = @import("gui");
const ymui = @import("ymui");
const ymir_app = @import("ymir_app");
const ymir_client = @import("ymir_client");
const ImageJobs = @import("ImageJobs.zig");
const StorageJob = @import("StorageJob.zig");

const Io = std.Io;
const Renderer = gui.window.Renderer;
const App = ymir_app.App;
const Client = ymir_client.Client;
const Command = ymui.command.Command;
const ImageId = ymui.command.ImageId;

/// Items of the large session: its snapshot stays below `wire.MESSAGE_BYTES_MAX`.
const LARGE_ITEMS = 3000;
const IMAGES = 8;
const IMAGE_WIDTH = 1600;
const IMAGE_HEIGHT = 1200;
/// The Storage tree: `STORAGE_BRANCHES` chains of `STORAGE_DEPTH` folders, each with
/// `STORAGE_FILES` files.
const STORAGE_BRANCHES = 16;
const STORAGE_DEPTH = 12;
const STORAGE_FILES = 90;
/// Frames drawn after a case is done: later frames can still settle work of the case.
const SETTLE_FRAMES = 240;
/// A case that is not done after this many frames fails.
const FRAMES_MAX = 20_000;
const WIDTH = 1440;
const HEIGHT = 900;
const NS_PER_MS = std.time.ns_per_ms;

/// The parts of a frame's work, in the order of the frame.
const Part = enum { host, draw, after };

/// The frames of one case: the longest, its parts, and the sum.
const Block = struct {
    longest_ns: u64 = 0,
    longest_frame: u32 = 0,
    longest_parts: std.EnumArray(Part, u64) = .initFill(0),
    total_ns: u64 = 0,
    frames: u32 = 0,

    fn add(block: *Block, parts: std.EnumArray(Part, u64)) void {
        var ns: u64 = 0;
        for (parts.values) |value| ns += value;
        if (ns > block.longest_ns) {
            block.longest_ns = ns;
            block.longest_frame = block.frames;
            block.longest_parts = parts;
        }
        block.total_ns += ns;
        block.frames += 1;
    }

    fn print(block: Block, out: *Io.Writer, name: []const u8) Io.Writer.Error!void {
        try out.print("{s:<16} longest_ms={d:.2} (host={d:.2} draw={d:.2} after={d:.2})" ++
            " at_frame={d} frames={d} total_ms={d:.2}\n", .{
            name,
            ms(block.longest_ns),
            ms(block.longest_parts.get(.host)),
            ms(block.longest_parts.get(.draw)),
            ms(block.longest_parts.get(.after)),
            block.longest_frame,
            block.frames,
            ms(block.total_ns),
        });
    }
};

const Bench = struct {
    gpa: std.mem.Allocator,
    io: Io,
    renderer: *Renderer,
    ctx: *ymui.Context,
    app: *App,
    arena: *std.heap.ArenaAllocator,
    commands: std.ArrayList(Command) = .empty,
    jobs: ImageJobs = .{},
    storage_job: ?StorageJob = null,
    /// The state folder that Storage measures; null outside the Storage case.
    state_dir: ?Io.Dir = null,
    /// The digest of the last frame's commands: the same drawing gives the same digest.
    digest: u64 = 0,

    /// One frame of the app loop: the host lines, the draw with `images` over the app, the
    /// image loads and the Storage sizes, as main.zig `app_loop` orders them.
    fn frame(
        bench: *Bench,
        client: ?*Client,
        images: []const ImageId,
    ) !std.EnumArray(Part, u64) {
        const io = bench.io;
        const app = bench.app;
        const renderer = bench.renderer;
        var parts: std.EnumArray(Part, u64) = .initFill(0);
        var start = Io.Timestamp.now(io, .awake);
        defer _ = bench.arena.reset(.{
            .retain_with_limit = gui.memory_limits.FRAME_ARENA_KEPT_BYTES,
        });
        const arena = bench.arena.allocator();
        if (client) |link_client| {
            _ = try ymir_app.link.read_connected(app, link_client, arena, .{ .root = "/repo" });
        }
        parts.set(.host, lap(io, &start));
        try renderer.begin_frame();
        var frame_value = try ymir_app.frame(app, bench.ctx, .{
            .metrics = renderer.metrics(),
            .measure = .of(renderer),
            .events = renderer.events(),
            .now_ms = renderer.now_ms(),
        });
        if (images.len > 0) {
            bench.commands.clearRetainingCapacity();
            try bench.commands.appendSlice(bench.gpa, frame_value.commands);
            for (images, 0..) |source, index| {
                const column: f32 = @floatFromInt(index % 4);
                const line: f32 = @floatFromInt(index / 4);
                try bench.commands.append(bench.gpa, .{
                    .box = .{
                        .x = 40 + column * 340,
                        .y = 140 + line * 260,
                        .width = 320,
                        .height = 240,
                    },
                    .z = ymui.layer.Layer.toast.z(),
                    .kind = .{ .image = .{ .source = source } },
                });
            }
            frame_value.commands = bench.commands.items;
        }
        bench.digest = digest_of(renderer, &frame_value);
        try renderer.end_frame(&frame_value);
        parts.set(.draw, lap(io, &start));
        _ = bench.jobs.pump(app, renderer);
        _ = StorageJob.pump(&bench.storage_job, io, app, bench.state_dir, renderer.wake_type);
        parts.set(.after, lap(io, &start));
        return parts;
    }
};

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file = Io.File.stdout().writer(io, &stdout_buffer);
    const out = &stdout_file.interface;

    const parent = init.environ_map.get("YMIR_SCRATCH") orelse
        init.environ_map.get("TMPDIR") orelse "/tmp";
    var name_buffer: [32]u8 = undefined;
    var seed: [4]u8 = undefined;
    io.random(&seed);
    const tag = std.mem.readInt(u32, &seed, .little);
    const name = try std.mem.print(&name_buffer, "bench-block-{x}", .{tag});
    var parent_dir = try Io.Dir.cwd().openDir(io, parent, .{});
    defer parent_dir.close(io);
    try parent_dir.createDirPath(io, name);
    defer parent_dir.deleteTree(io, name) catch |err| {
        std.log.warn("cannot remove {s}: {t}", .{ name, err });
    };
    var folder = try parent_dir.openDir(io, name, .{});
    defer folder.close(io);
    const folder_path = try std.fs.path.join(gpa, &.{ parent, name });
    defer gpa.free(folder_path);

    var renderer: Renderer = undefined;
    try renderer.init(gpa, io, .{
        .target = .offscreen,
        .paint_mode = .cached,
        .width = WIDTH,
        .height = HEIGHT,
        .display = .{ .reduce_motion = true },
    });
    defer renderer.deinit();
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{.{ .id = "s_large", .title = "Large session", .status = .idle }});
    app.focus = .composer;
    const ctx = try ymui.Context.create(gpa, renderer.display.context_options());
    defer ctx.destroy(gpa);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var bench: Bench = .{
        .gpa = gpa,
        .io = io,
        .renderer = &renderer,
        .ctx = ctx,
        .app = &app,
        .arena = &arena,
    };
    defer bench.commands.deinit(gpa);
    defer bench.jobs.deinit(renderer.gpa, io);
    defer if (bench.storage_job) |*job| job.deinit(io);
    _ = try bench.frame(null, &.{});

    var json_bytes: usize = 0;
    var digests: [3]u64 = undefined;
    const open = try open_session(&bench, folder_path, &json_bytes);
    digests[0] = bench.digest;
    const images = try show_images(&bench, folder, folder_path);
    digests[1] = bench.digest;
    const storage = try open_storage(&bench, folder);
    digests[2] = bench.digest;

    try out.print("bench_block open_items={d} snapshot_mib={d:.1} images={d}x{d}x{d}" ++
        " storage_entries={d} storage_depth={d}\n", .{
        LARGE_ITEMS,
        @as(f64, @floatFromInt(json_bytes)) / (1024 * 1024),
        IMAGES,
        IMAGE_WIDTH,
        IMAGE_HEIGHT,
        STORAGE_BRANCHES * STORAGE_DEPTH * (STORAGE_FILES + 1),
        STORAGE_DEPTH,
    });
    try open.print(out, "open_session");
    try images.load.print(out, "images_new");
    try images.again.print(out, "images_evicted");
    try storage.print(out, "storage_open");
    try out.print("last_frame_digest open={x} images={x} storage={x}\n", .{
        digests[0],
        digests[1],
        digests[2],
    });
    try out.flush();
    return 0;
}

/// The boxes, layers, kinds, texts and image sizes of `frame`'s commands. An image id is not
/// in it: the loads that end first get the first ids.
fn digest_of(renderer: *const Renderer, frame: *const ymui.Frame) u64 {
    var hasher: std.hash.Wyhash = .init(0);
    for (frame.commands) |command| {
        const box = [4]f32{ command.box.x, command.box.y, command.box.width, command.box.height };
        hasher.update(std.mem.asBytes(&box));
        hasher.update(std.mem.asBytes(&command.z));
        hasher.update(@tagName(command.kind));
        switch (command.kind) {
            .text => |text| hasher.update(frame.bytes(text.text)),
            .image => |image| if (image.source) |source| {
                const size = renderer.image_size(source) orelse continue;
                hasher.update(std.mem.asBytes(&[2]f32{ size.width, size.height }));
            },
            else => {},
        }
    }
    return hasher.final();
}

/// The nanoseconds since `start`; `start` moves to now.
fn lap(io: Io, start: *Io.Timestamp) u64 {
    const now = Io.Timestamp.now(io, .awake);
    const ns = start.durationTo(now).toNanoseconds();
    start.* = now;
    return @intCast(@max(ns, 0));
}

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / NS_PER_MS;
}

/// (a) The sidebar opens `s_large`; the host's subscribe reply carries the whole snapshot.
/// Done when the session shows, then `SETTLE_FRAMES` more frames.
fn open_session(bench: *Bench, folder_path: []const u8, json_bytes: *usize) !Block {
    const gpa = bench.gpa;
    const io = bench.io;
    const socket_path = try std.fs.path.join(gpa, &.{ folder_path, "host" });
    defer gpa.free(socket_path);
    const address: Io.net.UnixAddress = try .init(socket_path);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    var client: Client = try .init(gpa, io, .{ .name = "bench-block", .timeout_ms = 60_000 });
    defer client.deinit();
    try client.connect(socket_path);
    var peer = try server.accept(io);
    defer peer.close(io);
    client.served = .empty;
    client.served.insert(.@"session/subscribe");

    var reply: Io.Writer.Allocating = .init(gpa);
    defer reply.deinit();
    try reply.writer.print("{{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{{\"last_seq\":{d}," ++
        "\"snapshot\":", .{LARGE_ITEMS});
    try write_snapshot(&reply.writer, "s_large", LARGE_ITEMS);
    try reply.writer.writeAll("}}\n");
    json_bytes.* = reply.written().len;
    if (json_bytes.* > ymir_client.wire.MESSAGE_BYTES_MAX) return error.SnapshotTooLarge;

    try ymir_app.link.open_sidebar(bench.app, &client, bench.arena.allocator(), "s_large");
    // The reader task of the client takes the line while the writer waits for room.
    var writer = peer.writer(io, &.{});
    try writer.interface.writeAll(reply.written());

    var block: Block = .{};
    var after: u32 = 0;
    for (0..FRAMES_MAX) |_| {
        block.add(try bench.frame(&client, &.{}));
        const shown = if (bench.app.current()) |id| std.mem.eql(u8, id, "s_large") else false;
        if (shown) after += 1;
        if (after > SETTLE_FRAMES) return block;
    }
    return error.NotOpened;
}

const ImageBlocks = struct { load: Block, again: Block };

/// (b) 8 images on disk are asked for in one frame, as a timeline with 8 new image paths
/// asks; done when each has its texture. Then the textures go idle and the 8 images show
/// again: done when each has a texture again.
fn show_images(bench: *Bench, folder: Io.Dir, folder_path: []const u8) !ImageBlocks {
    const gpa = bench.gpa;
    var paths: [IMAGES][]u8 = undefined;
    var made: u32 = 0;
    defer for (paths[0..made]) |path| gpa.free(path);
    for (&paths, 0..) |*path, index| {
        var file_name: [16]u8 = undefined;
        const base = try std.mem.print(&file_name, "image{d}.png", .{index});
        try write_png(gpa, bench.io, folder, base, @intCast(index));
        path.* = try std.fs.path.join(gpa, &.{ folder_path, base });
        made += 1;
    }
    for (paths) |path| _ = try bench.app.images.get(gpa, path, bench.renderer.now_ms());

    var sources: [IMAGES]ImageId = undefined;
    var load: Block = .{};
    for (0..FRAMES_MAX) |_| {
        const ready = ready_sources(bench, &paths, &sources);
        load.add(try bench.frame(null, sources[0..ready]));
        if (ready == IMAGES and textures_ready(bench, &sources)) break;
    } else return error.ImagesNotLoaded;

    // Frames that draw no image: the textures go idle and the store frees them.
    for (0..gui.ImageStore.TEXTURE_IDLE_FRAMES + 1) |_| {
        for (paths) |path| _ = try bench.app.images.get(gpa, path, bench.renderer.now_ms());
        _ = try bench.frame(null, &.{});
    }
    if (textures_ready(bench, &sources)) return error.TexturesKept;
    var again: Block = .{};
    for (0..FRAMES_MAX) |_| {
        again.add(try bench.frame(null, &sources));
        if (textures_ready(bench, &sources)) break;
    } else return error.ImagesNotDecoded;
    return .{ .load = load, .again = again };
}

/// The sources of the loaded images, in the order of `paths`, while each is loaded.
fn ready_sources(bench: *Bench, paths: []const []u8, sources: []ImageId) u32 {
    for (paths, 0..) |path, index| {
        const entry = bench.app.images.cache.get(path) orelse return @intCast(index);
        sources[index] = entry.source orelse return @intCast(index);
    }
    return @intCast(paths.len);
}

fn textures_ready(bench: *const Bench, sources: []const ImageId) bool {
    const store = &bench.renderer.images;
    for (sources) |source| {
        const index = @backingInt(source);
        if (store.entries.items(.tags)[index] != .ready) return false;
        if (store.entries.items(.data)[index].ready.texture == null) return false;
    }
    return true;
}

/// (c) Settings > Storage opens on a state folder of a deep tree; done when the sizes show.
fn open_storage(bench: *Bench, folder: Io.Dir) !Block {
    const io = bench.io;
    var line: [16]u8 = undefined;
    for (0..STORAGE_BRANCHES) |branch| {
        var path: [256]u8 = undefined;
        var length: usize = (try std.mem.print(&path, "state/b{d}", .{branch})).len;
        for (0..STORAGE_DEPTH) |level| {
            if (level > 0) length += (try std.mem.print(path[length..], "/d{d}", .{level})).len;
            try folder.createDirPath(io, path[0..length]);
            var dir = try folder.openDir(io, path[0..length], .{});
            defer dir.close(io);
            for (0..STORAGE_FILES) |index| {
                const file_name = try std.mem.print(&line, "f{d}", .{index});
                try dir.writeFile(io, .{ .sub_path = file_name, .data = "storage" });
            }
        }
    }
    var state = try folder.openDir(io, "state", .{});
    defer state.close(io);
    bench.state_dir = state;
    defer bench.state_dir = null;
    bench.app.storage_page.state = .requested;
    var block: Block = .{};
    for (0..FRAMES_MAX) |_| {
        block.add(try bench.frame(null, &.{}));
        switch (bench.app.storage_page.state) {
            .ready => |sizes| {
                if (sizes.state != .bytes) return error.StorageUnreadable;
                return block;
            },
            .idle, .requested, .measuring => {},
        }
    }
    return error.StorageNotMeasured;
}

fn write_png(gpa: std.mem.Allocator, io: Io, folder: Io.Dir, name: []const u8, seed: u8) !void {
    var sample: gui.png.Image = try .init(gpa, IMAGE_WIDTH, IMAGE_HEIGHT);
    defer sample.deinit(gpa);
    for (0..IMAGE_HEIGHT) |y| {
        for (0..IMAGE_WIDTH) |x| {
            const band: u8 = @truncate(@divFloor(x + 2 * y, 40));
            const red = band *% 31 +% seed;
            sample.pixel(@intCast(x), @intCast(y)).* = .{ red, band *% 7, seed *% 50, 255 };
        }
    }
    var encoded: Io.Writer.Allocating = .init(gpa);
    defer encoded.deinit();
    try gui.png.encode(gpa, sample, &encoded.writer);
    try folder.writeFile(io, .{ .sub_path = name, .data = encoded.written() });
}

/// User prompts and long agent answers with paragraphs, a list and a code fence (the
/// session of bench_memory).
fn write_snapshot(w: *Io.Writer, id: []const u8, items: u32) !void {
    try w.print("{{\"snapshot_seq\":{d},\"session\":{{\"id\":\"{s}\",\"status\":\"idle\"," ++
        "\"last_seq\":{d}}},\"items\":[", .{ items, id, items });
    for (0..items) |i| {
        if (i != 0) try w.writeByte(',');
        if (i % 2 == 0) {
            try w.print("{{\"id\":\"i_{d}\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
                "\"data\":{{\"text\":\"Question {d}: why does the parser stop " ++
                "at line {d}?\"}}}}", .{ i, i, i * 7 });
            continue;
        }
        try w.print("{{\"id\":\"i_{d}\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
            "\"data\":{{\"text\":\"", .{i});
        for (0..8) |part| {
            try w.print("The parser reads **{d} tokens** in part {d} before it stops. " ++
                "The cause is the `skip` call in the loop:\\n\\n- it reads the next byte\\n" ++
                "- it does not check the end\\n\\n```zig\\nwhile (i < n) : (i += 1) {{\\n" ++
                "    if (text[i] == '\\\\n') break;\\n}}\\n```\\n\\n", .{ i * 13, part });
        }
        try w.writeAll("After the fix the parser reads the whole file.\"}}");
    }
    try w.writeAll("]}");
}
