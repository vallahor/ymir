//! Settings operations for the fff library. They use the runner's search paths, not the
//! client's machine or the ymir program updater's release selection.
const std = @import("std");
const builtin = @import("builtin");
const fff = @import("fff.zig");
const transport = @import("../update.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

// The slash is not valid in a plugin manifest ID. This command namespace is native and
// is only reachable through the existing client command method, not through the agent.
pub const COMMAND_NAMESPACE = "x-ymir/fff";
pub const Command = enum { status, check, install, previous };
const RELEASES_URL = "https://api.github.com/repos/dmtrKovalenko/fff/releases?per_page=10";
const DOWNLOAD_PREFIX = "https://github.com/dmtrKovalenko/fff/releases/download/";
const RELEASES_MAX = 10;

pub const Status = struct {
    version: []const u8 = fff.VERSION,
    installed: bool = false,
    loads: bool = false,
};

/// The named version and the load probe answer different questions. A broken installed
/// library can still name the version while the bundled library answers the load probe.
pub fn status(arena: Allocator, io: Io, places: fff.Places) Allocator.Error!Status {
    var out: Status = .{};
    if (places.installed) |folder| {
        const marker = try fff.read_marker(arena, io, folder);
        out.installed = marker.current.len > 0;
        if (out.installed) {
            if (try library_exists(arena, io, folder, marker.current)) out.version = marker.current;
        }
    }
    if (try fff.load_first(arena, io, places)) |loaded| {
        var library = loaded.library;
        library.close();
        out.loads = true;
    }
    return out;
}

fn library_exists(
    arena: Allocator,
    io: Io,
    folder: []const u8,
    tag: []const u8,
) Allocator.Error!bool {
    const path = try std.fs.path.join(arena, &.{ folder, tag, fff.LIBRARY_NAME });
    Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

const ASSET = "c-lib-" ++ (if (builtin.cpu.arch == .aarch64) "aarch64" else "x86_64") ++
    switch (builtin.os.tag) {
        .macos => "-apple-darwin.dylib",
        .windows => "-pc-windows-msvc.dll",
        else => "-unknown-linux-gnu.so",
    };

pub const Release = struct {
    tag: []const u8,
    url: []const u8,
    checksum_url: ?[]const u8 = null,
    nightly: bool = false,
};

pub const Checked = union(enum) { failed, none, release: Release };

pub fn check(arena: Allocator, source: transport.Source) Allocator.Error!Checked {
    return switch (try source.fetch(arena, RELEASES_URL, transport.RESPONSE_BYTES_MAX, .api)) {
        .failure => .failed,
        .data => |data| if (try select(arena, data)) |release| .{ .release = release } else .none,
    };
}

/// GitHub orders this list. Use the first non-draft entry for this machine, even if it
/// is a prerelease or the tag does not compare as a semantic version.
fn select(arena: Allocator, data: []const u8) Allocator.Error!?Release {
    const entries = std.json.parseFromSliceLeaky(std.json.Value, arena, data, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
    if (entries != .array) return null;
    for (entries.array.items[0..@min(entries.array.items.len, RELEASES_MAX)]) |entry| {
        if (entry != .object) continue;
        if (flag(entry, "draft")) continue;
        const assets = entry.object.get("assets") orelse continue;
        if (assets != .array) continue;
        var url: ?[]const u8 = null;
        var checksum: ?[]const u8 = null;
        for (assets.array.items) |asset| {
            const name = string(asset, "name") orelse continue;
            const download = string(asset, "browser_download_url") orelse continue;
            if (std.mem.eql(u8, name, ASSET)) url = download;
            if (std.mem.eql(u8, name, ASSET ++ ".sha256")) checksum = download;
        }
        const download = url orelse continue;
        const tag = string(entry, "tag_name") orelse return null;
        if (!fff.version_name(tag)) return null;
        if (!valid_download(download, tag, ASSET)) return null;
        if (checksum) |hash_url| {
            if (!valid_download(hash_url, tag, ASSET ++ ".sha256")) return null;
        }
        return .{
            .tag = tag,
            .url = download,
            .checksum_url = checksum,
            .nightly = flag(entry, "prerelease"),
        };
    }
    return null;
}

fn valid_download(url: []const u8, tag: []const u8, name: []const u8) bool {
    if (!std.mem.startsWith(u8, url, DOWNLOAD_PREFIX)) return false;
    const suffix = url[DOWNLOAD_PREFIX.len..];
    const version, const filename = std.mem.cutScalar(u8, suffix, '/') orelse return false;
    return std.mem.eql(u8, version, tag) and std.mem.eql(u8, filename, name);
}

fn flag(value: std.json.Value, key: []const u8) bool {
    const item = value.object.get(key) orelse return false;
    return item == .bool and item.bool;
}

fn string(value: std.json.Value, key: []const u8) ?[]const u8 {
    if (value != .object) return null;
    const item = value.object.get(key) orelse return null;
    return if (item == .string) item.string else null;
}

const LIBRARY_BYTES_MAX = 32 << 20;
const CHECKSUM_BYTES_MAX = 4096;

pub const Notice = enum {
    check_failed,
    none_found,
    checked,
    bad_release,
    download_failed,
    checksum_download_failed,
    checksum_mismatch,
    write_failed,
    test_failed,
    no_previous,
    changed,
};

fn install(
    arena: Allocator,
    io: Io,
    places: fff.Places,
    source: transport.Source,
    release: Release,
) !Notice {
    const folder = places.installed orelse return .write_failed;
    const marker = try fff.read_marker(arena, io, folder);
    if (std.mem.eql(u8, marker.current, release.tag)) {
        if (try library_exists(arena, io, folder, release.tag)) return .bad_release;
    }
    const binary = switch (try source.fetch(arena, release.url, LIBRARY_BYTES_MAX, .asset)) {
        .failure => return .download_failed,
        .data => |bytes| bytes,
    };
    if (release.checksum_url) |url| {
        const sums = switch (try source.fetch(arena, url, CHECKSUM_BYTES_MAX, .asset)) {
            .failure => return .checksum_download_failed,
            .data => |bytes| bytes,
        };
        if (!matches_checksum(binary, sums)) return .checksum_mismatch;
    }
    return install_verified(arena, io, folder, release.tag, binary);
}

fn matches_checksum(bytes: []const u8, sums: []const u8) bool {
    var fields = std.mem.tokenizeAny(u8, sums, " \t\r\n");
    const expected = fields.next() orelse return false;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const actual = std.fmt.bytesToHex(digest, .lower);
    return std.ascii.eqlIgnoreCase(expected, &actual);
}

/// Stage beside the installed versions. A failed probe never replaces a live library or marker.
fn install_verified(
    arena: Allocator,
    io: Io,
    folder: []const u8,
    tag: []const u8,
    bytes: []const u8,
) !Notice {
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, folder);
    var nonce: [12]u8 = undefined;
    io.random(&nonce);
    const work = try arena.print("{s}/.probe-{s}", .{ folder, std.fmt.bytesToHex(nonce, .lower) });
    try cwd.createDir(io, work, .default_dir);
    defer cwd.deleteTree(io, work) catch |err| {
        std.log.warn("fff: cannot remove staged download: {t}", .{err});
    };
    const staged = try std.fs.path.join(arena, &.{ work, fff.LIBRARY_NAME });
    try cwd.writeFile(io, .{ .sub_path = staged, .data = bytes });
    if (!try probe(arena, io, work, staged)) return .test_failed;
    return activate(arena, io, folder, tag, staged);
}

/// Called only after a successful probe; the marker changes after the library is in place.
fn activate(
    arena: Allocator,
    io: Io,
    folder: []const u8,
    tag: []const u8,
    staged: []const u8,
) !Notice {
    const cwd = Io.Dir.cwd();
    const marker = try fff.read_marker(arena, io, folder);
    if (std.mem.eql(u8, marker.current, tag)) {
        if (try library_exists(arena, io, folder, tag)) return .bad_release;
    }
    const version_folder = try std.fs.path.join(arena, &.{ folder, tag });
    try cwd.createDirPath(io, version_folder);
    const path = try std.fs.path.join(arena, &.{ version_folder, fff.LIBRARY_NAME });
    try Io.Dir.rename(cwd, staged, cwd, path, io);
    const last = if (marker.current.len == 0) fff.VERSION else marker.current;
    const prior = if (std.mem.eql(u8, last, tag)) "" else last;
    try write_marker(arena, io, folder, .{ .current = tag, .previous = prior });
    return .changed;
}

fn probe(arena: Allocator, io: Io, work: []const u8, path: []const u8) !bool {
    var library = fff.Library.open(arena, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.LibraryOpen, error.SymbolMissing => return false,
    };
    defer library.close();
    const cwd = Io.Dir.cwd();
    const folder = try std.fs.path.join(arena, &.{ work, "search" });
    try cwd.createDir(io, folder, .default_dir);
    const file = try std.fs.path.join(arena, &.{ folder, "probe.txt" });
    try cwd.writeFile(io, .{ .sub_path = file, .data = "ymir fff probe word\n" });
    const root = try cwd.realPathFileAlloc(io, folder, arena);
    var index = fff.Index.open(&library.api, arena, root, .{ .content = true }) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
    defer index.close(&library.api);
    const stop = @import("stop.zig").after_ms(io, null, 10_000);
    index.wait_scan(&library.api, stop) catch return false;
    const hits = index.grep(&library.api, arena, "probe word", .plain, 5, 0, stop) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
    if (hits.total == 0 or hits.hits.len == 0) return false;
    return std.mem.find(u8, hits.hits[0].text, "probe word") != null;
}

fn previous(arena: Allocator, io: Io, places: fff.Places) !Notice {
    const folder = places.installed orelse return .no_previous;
    const marker = try fff.read_marker(arena, io, folder);
    if (marker.current.len == 0) return .no_previous;
    if (marker.previous.len == 0 or std.mem.eql(u8, marker.previous, fff.VERSION)) {
        const path = try std.fs.path.join(arena, &.{ folder, "current" });
        try Io.Dir.cwd().deleteFile(io, path);
    } else {
        if (!try library_exists(arena, io, folder, marker.previous)) return .no_previous;
        try write_marker(arena, io, folder, .{
            .current = marker.previous,
            .previous = marker.current,
        });
    }
    return .changed;
}

fn write_marker(arena: Allocator, io: Io, folder: []const u8, marker: fff.Marker) !void {
    const path = try std.fs.path.join(arena, &.{ folder, "current" });
    const data = try arena.print("{s}\n{s}\n", .{ marker.current, marker.previous });
    var atomic = try Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, data);
    try atomic.replace(io);
}

pub const Reply = struct {
    local: ?Status = null,
    busy: bool = false,
    latest: ?[]const u8 = null,
    nightly: bool = false,
    notice: ?Notice = null,
};

/// One Settings operation at a time. Settings polls `status`; it never waits on HTTPS.
pub const Jobs = struct {
    pending: ?*Job = null,
    /// Owns the most recent checked release, including its server-only download URLs.
    latest_job: ?*Job = null,
    notice: ?Notice = null,

    pub fn deinit(jobs: *Jobs, gpa: Allocator, io: Io) void {
        if (jobs.pending) |job| {
            _ = job.future.cancel(io);
            job.destroy(gpa);
        }
        if (jobs.latest_job) |job| job.destroy(gpa);
        jobs.* = .{};
    }

    pub fn request(
        jobs: *Jobs,
        arena: Allocator,
        gpa: Allocator,
        io: Io,
        places: fff.Places,
        command: Command,
    ) error{ OutOfMemory, ConcurrencyUnavailable, NoRelease }!Reply {
        if (jobs.pending) |job| {
            if (!job.done.isSet()) return .{ .busy = true };
            jobs.finish(gpa, io, job);
        }
        const latest = if (jobs.latest_job) |job| job.release else null;
        if (command != .status) {
            if (command == .install and (jobs.notice == .check_failed or latest == null)) {
                return error.NoRelease;
            }
            const job = try gpa.create(Job);
            errdefer gpa.destroy(job);
            job.* = .{ .arena_state = .init(gpa) };
            job.future = try io.concurrent(Job.run, .{ job, gpa, io, places, command, latest });
            jobs.pending = job;
            return .{ .busy = true };
        }
        return .{
            .local = try status(arena, io, places),
            .latest = if (latest) |release| release.tag else null,
            .nightly = if (latest) |release| release.nightly else false,
            .notice = jobs.notice,
        };
    }

    fn finish(jobs: *Jobs, gpa: Allocator, io: Io, job: *Job) void {
        jobs.notice = job.future.await(io);
        jobs.pending = null;
        if (job.release != null) {
            if (jobs.latest_job) |old| old.destroy(gpa);
            jobs.latest_job = job;
        } else job.destroy(gpa);
    }
};

const Job = struct {
    arena_state: std.heap.ArenaAllocator,
    done: Io.Event = .unset,
    future: Io.Future(Notice) = undefined,
    release: ?Release = null,

    fn destroy(job: *Job, gpa: Allocator) void {
        job.arena_state.deinit();
        gpa.destroy(job);
    }

    fn run(
        job: *Job,
        gpa: Allocator,
        io: Io,
        places: fff.Places,
        command: Command,
        latest: ?Release,
    ) Notice {
        defer job.done.set(io);
        const arena = job.arena_state.allocator();
        var client: std.http.Client = .{ .io = io, .allocator = gpa };
        defer client.deinit();
        var detached: Io.Group = .init;
        defer detached.cancel(io);
        var http: transport.HttpSource = .{
            .client = &client,
            .detached = &detached,
            .user_agent = "ymir",
        };
        return switch (command) {
            .status => unreachable,
            .check => switch (check(arena, http.source()) catch .failed) {
                .failed => .check_failed,
                .none => .none_found,
                .release => |release| result: {
                    job.release = release;
                    break :result .checked;
                },
            },
            .install => install(arena, io, places, http.source(), latest.?) catch |err| failed(err),
            .previous => previous(arena, io, places) catch |err| failed(err),
        };
    }

    fn failed(err: anyerror) Notice {
        std.log.warn("fff: release change failed: {t}", .{err});
        return .write_failed;
    }
};

const testing = std.testing;
const NIGHTLY_URL = DOWNLOAD_PREFIX ++ "nightly/" ++ ASSET;
const STABLE_URL = DOWNLOAD_PREFIX ++ "0.12.0/" ++ ASSET;
const API_ANSWER =
    "[{\"tag_name\":\"draft\",\"draft\":true,\"assets\":[{\"name\":\"" ++ ASSET ++
    "\",\"browser_download_url\":\"" ++ DOWNLOAD_PREFIX ++ "draft/" ++ ASSET ++ "\"}]}," ++
    "{\"tag_name\":\"other\",\"assets\":[" ++
    "{\"name\":\"wrong\",\"browser_download_url\":\"bad\"}]}," ++
    "{\"tag_name\":\"nightly\",\"prerelease\":true,\"assets\":[{\"name\":\"" ++ ASSET ++
    "\",\"browser_download_url\":\"" ++ NIGHTLY_URL ++ "\"},{\"name\":\"" ++ ASSET ++
    ".sha256\",\"browser_download_url\":\"" ++ NIGHTLY_URL ++ ".sha256\"}]}," ++
    "{\"tag_name\":\"0.12.0\",\"assets\":[{\"name\":\"" ++ ASSET ++
    "\",\"browser_download_url\":\"" ++ STABLE_URL ++ "\"}]}]";

const FakeSource = struct {
    answer: ?[]const u8 = API_ANSWER,
    binary: ?[]const u8 = null,
    checksum: ?[]const u8 = null,
    calls: u8 = 0,

    fn source(fake: *FakeSource) transport.Source {
        return .{ .context = fake, .fetch_fn = fetch };
    }

    fn fetch(
        context: *anyopaque,
        _: Allocator,
        url: []const u8,
        bytes_max: u32,
        kind: transport.FetchKind,
    ) Allocator.Error!transport.Source.Fetched {
        const fake: *FakeSource = @ptrCast(@alignCast(context));
        fake.calls += 1;
        const data = switch (kind) {
            .api => if (std.mem.eql(u8, url, RELEASES_URL)) fake.answer else null,
            .asset => if (std.mem.eql(u8, url, NIGHTLY_URL))
                fake.binary
            else if (std.mem.eql(u8, url, NIGHTLY_URL ++ ".sha256"))
                fake.checksum
            else
                null,
        } orelse return .{ .failure = "no fixture response" };
        if (data.len > bytes_max) return .{ .failure = "fixture response too large" };
        return .{ .data = data };
    }
};

test "fff settings: selection checks the first matching non-draft including a nightly" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var fake: FakeSource = .{};
    const found = try check(arena, fake.source());
    try testing.expect(found == .release);
    try testing.expectEqualStrings("nightly", found.release.tag);
    try testing.expectEqualStrings(NIGHTLY_URL, found.release.url);
    try testing.expectEqualStrings(NIGHTLY_URL ++ ".sha256", found.release.checksum_url.?);
    try testing.expect(found.release.nightly);
    try testing.expectEqual(1, fake.calls);
    fake.answer = null;
    try testing.expectEqual(.failed, try check(arena, fake.source()));
    fake.answer = "[]";
    try testing.expectEqual(.none, try check(arena, fake.source()));
    try testing.expect(try select(arena, "not JSON") == null);
    try testing.expect(!valid_download("https://example.com/" ++ ASSET, "nightly", ASSET));
    try testing.expect(!fff.version_name("../escape"));
}

test "fff settings: the marker names the version and a separate load probe can fall back" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var places: fff.Places = .{ .installed = root };
    const bundled = try status(arena, io, places);
    try testing.expectEqualStrings(fff.VERSION, bundled.version);
    try testing.expect(!bundled.installed and !bundled.loads);
    try write_marker(arena, io, root, .{ .current = "nightly", .previous = fff.VERSION });
    const missing = try status(arena, io, places);
    try testing.expectEqualStrings(fff.VERSION, missing.version);
    try testing.expect(missing.installed and !missing.loads);
    try tmp.dir.createDirPath(io, "nightly");
    try tmp.dir.writeFile(io, .{ .sub_path = "nightly/" ++ fff.LIBRARY_NAME, .data = "broken" });
    places.program = root;
    const fixture = @import("test_options").fake_fff;
    const binary = try Io.Dir.cwd().readFileAlloc(io, fixture, arena, .limited(LIBRARY_BYTES_MAX));
    try tmp.dir.writeFile(io, .{ .sub_path = fff.LIBRARY_NAME, .data = binary });
    const fallback = try status(arena, io, places);
    try testing.expectEqualStrings("nightly", fallback.version);
    try testing.expect(fallback.installed and fallback.loads);
    places.override = try std.fs.path.join(arena, &.{ root, "absent" });
    const override = try status(arena, io, places);
    try testing.expect(!override.loads);
}

test "fff settings: activation publishes the staged library before the new marker" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const staged = try std.fs.path.join(arena, &.{ root, "staged" });
    try testing.expectError(error.FileNotFound, activate(arena, io, root, "nightly", staged));
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "current", .{}));
    try tmp.dir.writeFile(io, .{ .sub_path = "staged", .data = "first verified library" });
    try testing.expectEqual(.changed, try activate(arena, io, root, "nightly", staged));
    const first = try fff.read_marker(arena, io, root);
    try testing.expectEqualStrings("nightly", first.current);
    try testing.expectEqualStrings(fff.VERSION, first.previous);
    try tmp.dir.writeFile(io, .{ .sub_path = "staged", .data = "second verified library" });
    try testing.expectEqual(.changed, try activate(arena, io, root, "0.12.0", staged));
    const second = try fff.read_marker(arena, io, root);
    try testing.expectEqualStrings("0.12.0", second.current);
    try testing.expectEqualStrings("nightly", second.previous);
    const old = try tmp.dir.readFileAlloc(io, "nightly/" ++ fff.LIBRARY_NAME, arena, .limited(64));
    try testing.expectEqualStrings("first verified library", old);
}

test "fff settings: bad downloads keep the marker and Use previous swaps it or removes it" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const places: fff.Places = .{ .installed = root };
    try write_marker(arena, io, root, .{ .current = "0.12.0", .previous = "0.11.1" });
    var fake: FakeSource = .{};
    const release = (try check(arena, fake.source())).release;
    try testing.expectEqual(
        .download_failed,
        try install(arena, io, places, fake.source(), release),
    );
    fake.binary = "not a library";
    try testing.expectEqual(
        .checksum_download_failed,
        try install(arena, io, places, fake.source(), release),
    );
    fake.checksum = "deadbeef";
    try testing.expectEqual(
        .checksum_mismatch,
        try install(arena, io, places, fake.source(), release),
    );
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(fake.binary.?, &digest, .{});
    fake.checksum = try arena.print("{s}  {s}\n", .{ std.fmt.bytesToHex(digest, .upper), ASSET });
    try testing.expectEqual(.test_failed, try install(arena, io, places, fake.source(), release));
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "nightly", .{}));
    const marker = try fff.read_marker(arena, io, root);
    try testing.expectEqualStrings("0.12.0", marker.current);
    try testing.expectEqualStrings("0.11.1", marker.previous);
    try testing.expectEqual(.no_previous, try previous(arena, io, places));
    try tmp.dir.createDirPath(io, "0.11.1");
    try tmp.dir.writeFile(io, .{ .sub_path = "0.11.1/" ++ fff.LIBRARY_NAME, .data = "old" });
    try testing.expectEqual(.changed, try previous(arena, io, places));
    const restored = try fff.read_marker(arena, io, root);
    try testing.expectEqualStrings("0.11.1", restored.current);
    try testing.expectEqualStrings("0.12.0", restored.previous);
    try write_marker(arena, io, root, .{ .current = "0.11.1", .previous = fff.VERSION });
    try testing.expectEqual(.changed, try previous(arena, io, places));
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "current", .{}));
}
