//! `ymir-server update --check`: reads the latest release of this build's GitHub repository
//! (the build option `-Drelease_repo`, OWNER/REPO) and says whether it is newer than this build.
//! Both versions follow the calendar scheme of shared/Version.zig (lesson 150); a stable build
//! takes only a release of its own channel (`Version.offers`).
//! The check runs only when a person runs the command; the server never checks by itself. It
//! sends one GET to api.github.com and nothing about the machine or its projects.
//!
//! `--check` only reports. `--install` (update_install.zig) also downloads the release archive
//! for this system and replaces the binaries. The source of both is `Source`: HTTPS with the
//! standard client, or a fake in the tests.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const transport = @import("providers/transport.zig");
const Version = @import("ymir_version");

/// The GitHub API prefix of a repository; the URL adds OWNER/REPO and `/releases/latest`.
pub const API_URL = "https://api.github.com/repos/";
/// The longest wait for GitHub: the connect and the whole exchange.
pub const TIMEOUT_MS: u32 = 30_000;
/// The longest wait for one release file (the archive or SHA256SUMS): the whole download.
pub const ASSET_TIMEOUT_MS: u32 = 600_000;
/// The most redirects that a release file download follows.
pub const REDIRECTS_MAX: u32 = 3;
/// The hosts that serve GitHub's release files: the only hosts a redirect may lead to.
pub const ASSET_HOSTS = [_][]const u8{
    "objects.githubusercontent.com",
    "release-assets.githubusercontent.com",
};
/// The largest answer read: one release object.
pub const RESPONSE_BYTES_MAX: u32 = 1 << 20;
/// Chunk size for streaming release downloads without buffering the whole file in memory.
pub const STREAM_CHUNK_BYTES: usize = 64 * 1024;
/// The longest OWNER/REPO.
pub const REPO_BYTES_MAX: u32 = 200;
/// The longest release tag.
pub const TAG_BYTES_MAX: u32 = 128;
pub const EXIT_FAILED: u8 = 1;
pub const EXIT_USAGE: u8 = 2;
pub const USAGE = "usage: ymir-server update --check|--install\n";

/// The options of `update`.
pub const Option = enum { @"--check", @"--install" };

/// What one fetch reads.
pub const FetchKind = enum {
    /// The release object from api.github.com: TIMEOUT_MS, no redirect.
    api,
    /// A release file: ASSET_TIMEOUT_MS, at most REDIRECTS_MAX redirects to ASSET_HOSTS.
    asset,
};

/// Result of streaming an `Io.Reader` into a `Writer` up to a byte limit.
pub const StreamLimitResult = enum {
    ok,
    too_large,
    read_failed,
    write_failed,
};

/// Streams at most `bytes_max` bytes from `reader` into `out` in `STREAM_CHUNK_BYTES` chunks.
/// Stops without writing any byte past `bytes_max`.
pub fn stream_limited(reader: *std.Io.Reader, out: *Writer, bytes_max: u32) StreamLimitResult {
    var chunk: [STREAM_CHUNK_BYTES]u8 = undefined;
    var total: u64 = 0;
    const limit: u64 = bytes_max;
    // Each non-EOF read consumes at least 1 byte until `total > limit`.
    for (0..limit + 1) |_| {
        const remaining = limit - total;
        const want: usize = @intCast(@min(@as(u64, chunk.len), remaining + 1));
        const count = reader.readSliceShort(chunk[0..want]) catch return .read_failed;
        if (count == 0) return .ok;
        if (total + count > limit) return .too_large;
        out.writeAll(chunk[0..count]) catch return .write_failed;
        total += count;
    }
    unreachable;
}

/// The network side of an update: one URL to its bytes, at most `bytes_max`.
pub const Source = struct {
    context: *anyopaque,
    fetch_fn: *const fn (
        context: *anyopaque,
        arena: Allocator,
        url: []const u8,
        bytes_max: u32,
        kind: FetchKind,
    ) Allocator.Error!Fetched,
    stream_fn: ?*const fn (
        context: *anyopaque,
        arena: Allocator,
        url: []const u8,
        bytes_max: u32,
        kind: FetchKind,
        out: *Writer,
    ) Allocator.Error!Streamed = null,

    pub const Fetched = union(enum) { data: []const u8, failure: []const u8 };
    pub const Streamed = union(enum) { ok, failure: []const u8, write_failed };

    pub fn fetch(
        source: Source,
        arena: Allocator,
        url: []const u8,
        bytes_max: u32,
        kind: FetchKind,
    ) Allocator.Error!Fetched {
        return source.fetch_fn(source.context, arena, url, bytes_max, kind);
    }

    /// Streams the response body of `url` directly into `out`, enforcing `bytes_max`.
    /// Falls back to `fetch` when the source implements only `fetch_fn`.
    pub fn stream(
        source: Source,
        arena: Allocator,
        url: []const u8,
        bytes_max: u32,
        kind: FetchKind,
        out: *Writer,
    ) Allocator.Error!Streamed {
        if (source.stream_fn) |stream_fn| {
            return stream_fn(source.context, arena, url, bytes_max, kind, out);
        }
        return switch (try source.fetch(arena, url, bytes_max, kind)) {
            .data => |data| blk: {
                out.writeAll(data) catch break :blk .write_failed;
                break :blk .ok;
            },
            .failure => |why| .{ .failure = why },
        };
    }
};

/// The source over HTTPS with the standard client. GitHub refuses a request without a
/// user agent, so the request names ymir-server and its build. TIMEOUT_MS bounds each connect;
/// the whole fetch has TIMEOUT_MS for the API and ASSET_TIMEOUT_MS for a release file. The API
/// answer follows no redirect; a release file follows at most REDIRECTS_MAX, each to an HTTPS
/// URL on ASSET_HOSTS.
pub const HttpSource = struct {
    client: *std.http.Client,
    /// The connect tasks that a timeout leaves; the owner cancels the group at the end.
    detached: *std.Io.Group,
    lookups: transport.Lookups = .{},
    user_agent: []const u8,

    pub fn source(http: *HttpSource) Source {
        return .{ .context = http, .fetch_fn = fetch, .stream_fn = stream };
    }

    const Destination = union(enum) {
        memory,
        writer: *Writer,
    };

    const ExchangeResult = union(enum) {
        data: []const u8,
        streamed,
        failure: []const u8,
        write_failed,
    };

    fn fetch(
        context: *anyopaque,
        arena: Allocator,
        url: []const u8,
        bytes_max: u32,
        kind: FetchKind,
    ) Allocator.Error!Source.Fetched {
        const http: *HttpSource = @ptrCast(@alignCast(context));
        return switch (try http.run_hops(arena, url, bytes_max, kind, .memory)) {
            .data => |data| .{ .data = data },
            .failure => |why| .{ .failure = why },
            .streamed, .write_failed => unreachable,
        };
    }

    fn stream(
        context: *anyopaque,
        arena: Allocator,
        url: []const u8,
        bytes_max: u32,
        kind: FetchKind,
        out: *Writer,
    ) Allocator.Error!Source.Streamed {
        const http: *HttpSource = @ptrCast(@alignCast(context));
        return switch (try http.run_hops(arena, url, bytes_max, kind, .{ .writer = out })) {
            .streamed => .ok,
            .failure => |why| .{ .failure = why },
            .write_failed => .write_failed,
            .data => unreachable,
        };
    }

    fn run_hops(
        http: *HttpSource,
        arena: Allocator,
        url: []const u8,
        bytes_max: u32,
        kind: FetchKind,
        destination: Destination,
    ) Allocator.Error!ExchangeResult {
        const io = http.client.io;
        var abort: transport.Abort = .{};
        // The deadline of the whole fetch: the watch shuts the socket down. With no
        // concurrency only each connect has its limit.
        const timeout_ms = switch (kind) {
            .api => TIMEOUT_MS,
            .asset => ASSET_TIMEOUT_MS,
        };
        var watch_future: ?std.Io.Future(void) =
            io.concurrent(watch, .{ io, &abort, timeout_ms }) catch |err| switch (err) {
                error.ConcurrencyUnavailable => null,
            };
        defer if (watch_future) |*future| future.cancel(io);
        var current = url;
        for (0..REDIRECTS_MAX + 1) |_| {
            switch (try http.exchange(arena, current, bytes_max, kind, destination, &abort)) {
                .done => |result| return result,
                .redirect => |location| current = location,
            }
        }
        return .{ .failure = "the download has more than 3 redirects" };
    }

    /// One request: its answer, or the location of a redirect to follow.
    const Hop = union(enum) { done: ExchangeResult, redirect: []const u8 };

    fn exchange(
        http: *HttpSource,
        arena: Allocator,
        url: []const u8,
        bytes_max: u32,
        kind: FetchKind,
        destination: Destination,
        abort: *transport.Abort,
    ) Allocator.Error!Hop {
        const client = http.client;
        const io = client.io;
        const lookups = &http.lookups;
        const detached = http.detached;
        const result = transport.connect(client, detached, lookups, url, abort, TIMEOUT_MS);
        const connected = result catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .{ .done = try reach_failure(arena, @errorName(err)) },
            };
        const connection = switch (connected) {
            .connection => |connection| connection,
            .cancelled => return .{ .done = timed_out(kind) },
            .failed => |err| {
                if (err == error.Timeout) return .{ .done = timed_out(kind) };
                return .{ .done = try reach_failure(arena, @errorName(err)) };
            },
        };
        const uri = std.Uri.parse(url) catch {
            client.connection_pool.release(connection, io);
            return .{ .done = .{ .failure = "the release URL is not valid" } };
        };
        const accept = switch (kind) {
            .api => "application/vnd.github+json",
            .asset => "application/octet-stream",
        };
        var sent = client.request(.GET, uri, .{
            .redirect_behavior = .unhandled,
            .headers = .{
                .user_agent = .{ .override = http.user_agent },
                .accept_encoding = .{ .override = "identity" },
            },
            .extra_headers = &.{.{ .name = "accept", .value = accept }},
            .connection = connection,
        }) catch |err| {
            client.connection_pool.release(connection, io);
            return .{ .done = try reach_failure(arena, @errorName(err)) };
        };
        abort.attach(io, connection.stream_reader.stream);
        defer {
            abort.detach(io);
            if (abort.is_set()) connection.closing = true;
            sent.deinit();
        }
        sent.accept_encoding = @splat(false);
        sent.accept_encoding[@backingInt(std.http.ContentEncoding.identity)] = true;
        sent.sendBodiless() catch |err|
            return .{ .done = try lost(arena, abort, kind, @errorName(err)) };
        var redirect_buffer: [0]u8 = undefined;
        var response = sent.receiveHead(&redirect_buffer) catch |err|
            return .{ .done = try lost(arena, abort, kind, @errorName(err)) };
        const status = response.head.status;
        if (kind == .asset and status.class() == .redirect) {
            // The body of the redirect stays unread, so the connection is not reused.
            connection.closing = true;
            const location = response.head.location orelse
                return .{ .done = .{ .failure = "a redirect of the download names no location" } };
            if (!redirect_allowed(location)) {
                const text = "the download redirects outside GitHub's file hosts: {s}";
                const why = try arena.print(text, .{location});
                return .{ .done = .{ .failure = why } };
            }
            return .{ .redirect = try arena.dupe(u8, location) };
        }
        switch (status) {
            .ok => {},
            .not_found => {
                connection.closing = true;
                return .{ .done = .{ .failure = switch (kind) {
                    .api => "the repository has no published release",
                    .asset => "the release file is not there (HTTP 404)",
                } } };
            },
            else => {
                connection.closing = true;
                const text = "GitHub answered HTTP {d}";
                const why = try arena.print(text, .{@backingInt(status)});
                return .{ .done = .{ .failure = why } };
            },
        }
        var transfer_buffer: [transport.CHUNK_BYTES]u8 = undefined;
        // GET only; only HEAD gets std's const Reader.ending, which a read would write.
        const reader = response.reader(&transfer_buffer);
        switch (destination) {
            .memory => {
                const body = reader.allocRemaining(arena, .limited(bytes_max)) catch |err|
                    switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.StreamTooLong => {
                            connection.closing = true;
                            return .{ .done = .{ .failure = too_large(kind) } };
                        },
                        error.ReadFailed => {
                            connection.closing = true;
                            return .{ .done = try lost(arena, abort, kind, @errorName(err)) };
                        },
                    };
                return .{ .done = .{ .data = body } };
            },
            .writer => |out| {
                if (response.head.content_length) |len| {
                    if (len > bytes_max) {
                        connection.closing = true;
                        return .{ .done = .{ .failure = too_large(kind) } };
                    }
                }
                switch (stream_limited(reader, out, bytes_max)) {
                    .ok => return .{ .done = .streamed },
                    .too_large => {
                        connection.closing = true;
                        return .{ .done = .{ .failure = too_large(kind) } };
                    },
                    .read_failed => {
                        connection.closing = true;
                        return .{
                            .done = try lost(arena, abort, kind, @errorName(error.ReadFailed)),
                        };
                    },
                    .write_failed => {
                        connection.closing = true;
                        return .{ .done = .write_failed };
                    },
                }
            },
        }
    }

    fn too_large(kind: FetchKind) []const u8 {
        return switch (kind) {
            .api => "the release answer is too large",
            .asset => "the release file is larger than its limit",
        };
    }

    fn timed_out(kind: FetchKind) ExchangeResult {
        return .{ .failure = switch (kind) {
            .api => "GitHub did not answer in 30 s",
            .asset => "the download did not end in 600 s",
        } };
    }

    /// `why`: the name of the error.
    fn reach_failure(arena: Allocator, why: []const u8) Allocator.Error!ExchangeResult {
        return .{ .failure = try arena.print("cannot reach GitHub: {s}", .{why}) };
    }

    /// A failed exchange: the deadline when the watch ended it.
    fn lost(
        arena: Allocator,
        abort: *const transport.Abort,
        kind: FetchKind,
        why: []const u8,
    ) Allocator.Error!ExchangeResult {
        return if (abort.is_set()) timed_out(kind) else reach_failure(arena, why);
    }
    fn watch(io: std.Io, abort: *transport.Abort, timeout_ms: u32) void {
        io.sleep(.fromMilliseconds(timeout_ms), .awake) catch return;
        abort.set(io);
    }
};

/// A redirect of a release file download may go to an HTTPS URL on ASSET_HOSTS only, with no
/// user, no password and no port but 443.
pub fn redirect_allowed(location: []const u8) bool {
    const uri = std.Uri.parse(location) catch return false;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "https")) return false;
    if (uri.user != null or uri.password != null) return false;
    if (uri.port) |port| {
        if (port != 443) return false;
    }
    const host = uri.host orelse return false;
    const name = switch (host) {
        .raw => |raw| raw,
        // A percent-encoded host matches no name of the list.
        .percent_encoded => |encoded| encoded,
    };
    for (ASSET_HOSTS) |allowed| {
        if (std.ascii.eqlIgnoreCase(name, allowed)) return true;
    }
    return false;
}

/// The failure of a build with no `-Drelease_repo`.
pub const NO_REPO = "this build names no release repository (build option -Drelease_repo)";
pub const BAD_REPO = "the release repository of this build is not OWNER/REPO";
pub const NO_VERSION = "the latest release tag is not vYEAR.wWEEK.dDAY.LN-CHANNEL";

/// What one check found. Each text is in the arena of the check.
pub const Outcome = union(enum) {
    /// The latest release (its tag) is not newer than this build.
    current: []const u8,
    /// The latest release (its tag) is newer than this build.
    newer: []const u8,
    /// This build has no version to compare (a development build): the latest tag only.
    unversioned: []const u8,
    /// The one-line reason the check found nothing.
    failure: []const u8,
};

/// Reads the latest release of `repo` from `source` and compares its tag with `version`, the
/// version of this build.
pub fn check(
    arena: Allocator,
    source: Source,
    repo: []const u8,
    version: []const u8,
) Allocator.Error!Outcome {
    if (repo.len == 0) return .{ .failure = NO_REPO };
    if (!repo_valid(repo)) return .{ .failure = BAD_REPO };
    const url = try std.mem.concat(arena, u8, &.{ API_URL, repo, "/releases/latest" });
    const text = switch (try source.fetch(arena, url, RESPONSE_BYTES_MAX, .api)) {
        .data => |data| data,
        .failure => |why| return .{ .failure = why },
    };
    const no_tag = "the latest release has no valid tag_name";
    const tag = try tag_of(arena, text) orelse return .{ .failure = no_tag };
    const latest = version_of(tag) orelse return .{ .failure = NO_VERSION };
    const current = version_of(version) orelse return .{ .unversioned = tag };
    if (current.offers(latest)) return .{ .newer = tag };
    return .{ .current = tag };
}

/// OWNER/REPO: two parts of letters, digits, `.`, `-` and `_`, neither `.` nor `..`.
pub fn repo_valid(repo: []const u8) bool {
    if (repo.len > REPO_BYTES_MAX) return false;
    const owner, const name = std.mem.cutScalar(u8, repo, '/') orelse return false;
    return part_valid(owner) and part_valid(name);
}

fn part_valid(part: []const u8) bool {
    if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    for (part) |byte| {
        const allowed = std.ascii.isAlphanumeric(byte) or byte == '.' or byte == '-' or byte == '_';
        if (!allowed) return false;
    }
    return true;
}

/// The `tag_name` of a release object, or null when the answer has none.
fn tag_of(arena: Allocator, text: []const u8) Allocator.Error!?[]const u8 {
    const Release = struct { tag_name: []const u8 };
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const parsed = std.json.parseFromSliceLeaky(Release, arena, text, options);
    const release = parsed catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (release.tag_name.len == 0 or release.tag_name.len > TAG_BYTES_MAX) return null;
    return release.tag_name;
}

/// A tag or a build's version as a ymir version; a leading `v` is dropped. Null when it is
/// none, as for `dev`, a local build.
pub fn version_of(text: []const u8) ?Version {
    const bare = if (std.mem.startsWith(u8, text, "v")) text[1..] else text;
    return Version.parse(bare) catch null;
}

/// Writes the outcome for a person: the result to `out`, a failure to `err`. Returns the
/// exit code.
pub fn report(
    outcome: Outcome,
    repo: []const u8,
    version: []const u8,
    out: *Writer,
    err: *Writer,
) Writer.Error!u8 {
    switch (outcome) {
        .current => |tag| {
            const text = "ymir-server {s} is up to date (latest release {s})\n";
            try out.print(text, .{ version, tag });
        },
        .newer => |tag| {
            const text = "ymir-server {s} is available (this build: {s}): " ++
                "https://github.com/{s}/releases/tag/{s}\n";
            try out.print(text, .{ tag, version, repo, tag });
        },
        .unversioned => |tag| {
            const text = "the latest release is {s}; this build ({s}) has no version to compare\n";
            try out.print(text, .{ tag, version });
        },
        .failure => |why| {
            try err.print("update: {s}\n", .{why});
            return EXIT_FAILED;
        },
    }
    return 0;
}

/// `ymir-server update --check` and `ymir-server update --install`.
pub fn run(
    init: std.process.Init,
    args: []const []const u8,
    out: *Writer,
    err: *Writer,
    repo: []const u8,
    version: []const u8,
) !u8 {
    const option = if (args.len == 1) std.meta.stringToEnum(Option, args[0]) else null;
    if (option == null) {
        try err.writeAll(USAGE);
        return EXIT_USAGE;
    }
    const arena = init.arena.allocator();
    var client: std.http.Client = .{ .allocator = init.gpa, .io = init.io };
    defer client.deinit();
    var detached: std.Io.Group = .init;
    defer detached.cancel(init.io);
    const user_agent = try std.mem.concat(arena, u8, &.{ "ymir-server/", version });
    var http: HttpSource = .{ .client = &client, .detached = &detached, .user_agent = user_agent };
    switch (option.?) {
        .@"--check" => {
            const outcome = try check(arena, http.source(), repo, version);
            return report(outcome, repo, version, out, err);
        },
        .@"--install" => {
            const install = @import("update_install.zig");
            return install.run(init.io, arena, http.source(), out, err, repo, version);
        },
    }
}

const testing = std.testing;

/// A source with one fixed answer; it keeps the URL it was asked for.
const FakeSource = struct {
    answer: Source.Fetched,
    url: []const u8 = "",
    calls: u32 = 0,

    fn source(fake: *FakeSource) Source {
        return .{ .context = fake, .fetch_fn = fetch };
    }

    fn fetch(
        context: *anyopaque,
        arena: Allocator,
        url: []const u8,
        bytes_max: u32,
        kind: FetchKind,
    ) Allocator.Error!Source.Fetched {
        const fake: *FakeSource = @ptrCast(@alignCast(context));
        std.debug.assert(kind == .api);
        fake.url = try arena.dupe(u8, url);
        fake.calls += 1;
        const large = fake.answer == .data and fake.answer.data.len > bytes_max;
        if (large) return .{ .failure = "too large" };
        return fake.answer;
    }
};

fn check_with(
    arena: Allocator,
    answer: Source.Fetched,
    repo: []const u8,
    version: []const u8,
) !Outcome {
    var fake: FakeSource = .{ .answer = answer };
    return check(arena, fake.source(), repo, version);
}

/// A release answer with the tag `tag`.
fn tagged(comptime tag: []const u8) Source.Fetched {
    return .{ .data = "{\"tag_name\":\"" ++ tag ++ "\"}" };
}

// no reference test: git grep -n version a0301b53d -- src (the reference uses a different scheme;
// user decision lesson 150)
test "update: a newer, equal or older latest tag against a versioned build" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const release = "{\"tag_name\":\"v2026.w49.d4.a1-stable\",\"name\":\"x\",\"assets\":[]}";
    var fake: FakeSource = .{ .answer = .{ .data = release } };
    const build = "2026.w49.d3.b2-stable";
    const newer = try check(arena, fake.source(), "owner/ymir", build);
    try testing.expectEqualStrings("v2026.w49.d4.a1-stable", newer.newer);
    const url = "https://api.github.com/repos/owner/ymir/releases/latest";
    try testing.expectEqualStrings(url, fake.url);
    const same_tag = "v2026.w49.d3.b2-stable";
    const equal = try check_with(arena, tagged(same_tag), "owner/ymir", build);
    try testing.expectEqualStrings(same_tag, equal.current);
    const older_tag = "v2026.w49.d3.b1-stable";
    const older = try check_with(arena, tagged(older_tag), "owner/ymir", build ++ "+dirty");
    try testing.expectEqualStrings(older_tag, older.current);
    // A later build of the week before is older: the order is by number, not by text.
    const week_10 = "2026.w10.d1.a1-stable";
    const week_9 = try check_with(arena, tagged("v2026.w9.d1.a1-stable"), "o/r", week_10);
    try testing.expectEqualStrings("v2026.w9.d1.a1-stable", week_9.current);
    // A build takes only a release of its own channel (decision update-channels-stay-separate).
    const nightly_tag = "v2026.w49.d4.a1-nightly";
    const stable_build = try check_with(arena, tagged(nightly_tag), "o/r", build);
    try testing.expectEqualStrings(nightly_tag, stable_build.current);
    const nightly = "2026.w49.d3.a1-nightly";
    const nightly_build = try check_with(arena, tagged(nightly_tag), "o/r", nightly);
    try testing.expectEqualStrings(nightly_tag, nightly_build.newer);
    const stable_tag = "v2026.w49.d4.a1-stable";
    const stable_release = try check_with(arena, tagged(stable_tag), "o/r", nightly);
    try testing.expectEqualStrings(stable_tag, stable_release.current);
}

// no reference test: git grep -n "@(test)" a0301b53d -- src/update (newer, parse and fetch only;
// the reference uses a different scheme: user decision lesson 150)
test "update: a build id that is no version gives the latest tag only" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const tag = "v2026.w49.d3.a1-stable";
    const outcome = try check_with(arena_state.allocator(), tagged(tag), "o/r", "dev");
    try testing.expectEqualStrings(tag, outcome.unversioned);
}

// no reference test: git grep -n "@(test)" a0301b53d -- src/update (newer, parse and fetch only;
// the reference uses a different scheme: user decision lesson 150)
test "update: no repository or an invalid one fails before any fetch" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const repos = [_][]const u8{
        "",        "owner",    "owner/",      "/repo",       "a/b/c",
        "../repo", "owner/..", "own er/repo", "owner/rep?o",
    };
    for (repos) |repo| {
        var fake: FakeSource = .{ .answer = tagged("v2026.w49.d3.a1-stable") };
        const outcome = try check(arena, fake.source(), repo, "2026.w49.d3.a1-stable");
        try testing.expect(outcome == .failure);
        try testing.expectEqual(0, fake.calls);
    }
    const long = "o/" ++ @as([REPO_BYTES_MAX]u8, @splat('r'));
    try testing.expect(try check_with(arena, .{ .data = "{}" }, long, "1.0.0") == .failure);
    const none = try check_with(arena, .{ .data = "{}" }, "", "1.0.0");
    try testing.expectEqualStrings(NO_REPO, none.failure);
}

// no reference test: git grep -n "@(test)" a0301b53d -- src/update (newer, parse and fetch only;
// the reference uses a different scheme: user decision lesson 150)
test "update: a fetch failure, bad JSON, no tag or a tag that is no version fails" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const forbidden = "GitHub answered HTTP 403";
    const fetch_failed = try check_with(arena, .{ .failure = forbidden }, "o/r", "1.0.0");
    try testing.expectEqualStrings(forbidden, fetch_failed.failure);
    const bodies = [_][]const u8{
        "not json", "[]", "{}", "{\"tag_name\":\"\"}", "{\"tag_name\":7}",
    };
    for (bodies) |body| {
        const outcome = try check_with(arena, .{ .data = body }, "o/r", "1.0.0");
        try testing.expectEqualStrings("the latest release has no valid tag_name", outcome.failure);
    }
    const no_versions = [_][]const u8{ "nightly", "v1.3.0", "v2026.w1.d1.a1-stable" };
    for (no_versions) |no_version| {
        const body = try std.mem.concat(arena, u8, &.{ "{\"tag_name\":\"", no_version, "\"}" });
        const outcome = try check_with(arena, .{ .data = body }, "o/r", "1.0.0");
        const text = "the latest release tag is not vYEAR.wWEEK.dDAY.LN-CHANNEL";
        try testing.expectEqualStrings(text, outcome.failure);
    }
    const long_tag = "{\"tag_name\":\"v1.0.0-" ++ @as([TAG_BYTES_MAX]u8, @splat('a')) ++ "\"}";
    try testing.expect(try check_with(arena, .{ .data = long_tag }, "o/r", "1.0.0") == .failure);
}

test "update: the report lines and exit codes" {
    var out_buffer: [512]u8 = undefined;
    var err_buffer: [512]u8 = undefined;
    var out: Writer = .fixed(&out_buffer);
    var err: Writer = .fixed(&err_buffer);
    try testing.expectEqual(0, try report(.{ .current = "v1.0.0" }, "o/r", "1.0.0", &out, &err));
    try testing.expectEqual(0, try report(.{ .newer = "v1.1.0" }, "o/r", "1.0.0", &out, &err));
    try testing.expectEqual(0, try report(.{ .unversioned = "v1.1.0" }, "o/r", "dev", &out, &err));
    try testing.expectEqualStrings(
        "ymir-server 1.0.0 is up to date (latest release v1.0.0)\n" ++
            "ymir-server v1.1.0 is available (this build: 1.0.0): " ++
            "https://github.com/o/r/releases/tag/v1.1.0\n" ++
            "the latest release is v1.1.0; this build (dev) has no version to compare\n",
        out.buffered(),
    );
    const failed = try report(.{ .failure = "no net" }, "o/r", "1.0.0", &out, &err);
    try testing.expectEqual(EXIT_FAILED, failed);
    try testing.expectEqualStrings("update: no net\n", err.buffered());
}

test "update: a release file redirect goes only to GitHub's file hosts over HTTPS" {
    const allowed = [_][]const u8{
        "https://objects.githubusercontent.com/github-production-release-asset/1/2?x=1",
        "https://release-assets.githubusercontent.com/a/b",
        "https://Release-Assets.GitHubUserContent.com:443/a",
    };
    for (allowed) |location| try testing.expect(redirect_allowed(location));
    const refused = [_][]const u8{
        "http://objects.githubusercontent.com/a",
        "https://objects.githubusercontent.com:8443/a",
        "https://user@objects.githubusercontent.com/a",
        "https://objects.githubusercontent.com.example.com/a",
        "https://example.com/objects.githubusercontent.com",
        "https://github.com/o/r/releases/download/v1/x.zip",
        "/relative/path",
        "not a url",
    };
    for (refused) |location| try testing.expect(!redirect_allowed(location));
}

test "update: stream_limited copies across chunk boundaries and rejects oversize" {
    const total: usize = STREAM_CHUNK_BYTES * 2 + 123;
    const payload = try testing.allocator.alloc(u8, total);
    defer testing.allocator.free(payload);
    for (payload, 0..) |*byte, index| byte.* = @truncate(index *% 31 +% 7);

    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var reader: std.Io.Reader = .fixed(payload);
    try testing.expectEqual(.ok, stream_limited(&reader, &out.writer, total));
    try testing.expectEqualSlices(u8, payload, out.written());

    var capped: Writer.Allocating = .init(testing.allocator);
    defer capped.deinit();
    var over_reader: std.Io.Reader = .fixed(payload);
    try testing.expectEqual(.too_large, stream_limited(&over_reader, &capped.writer, total - 1));
    try testing.expect(capped.written().len <= total - 1);

    var tiny_buf: [8]u8 = undefined;
    var tiny_out: Writer = .fixed(&tiny_buf);
    var small_reader: std.Io.Reader = .fixed(payload[0..16]);
    try testing.expectEqual(.write_failed, stream_limited(&small_reader, &tiny_out, 16));
}
