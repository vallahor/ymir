//! `ymir-server update --check`: reads the latest release of this build's GitHub repository
//! (the build option `-Drelease_repo`, OWNER/REPO) and says whether it is newer than this build.
//! The check runs only when a person runs the command; the server never checks by itself. It
//! sends one GET to api.github.com and nothing about the machine or its projects.
//!
//! The command only reports. It downloads and replaces nothing: get a newer release from the
//! repository's release page (docs/install.md).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const transport = @import("providers/transport.zig");

/// The GitHub API prefix of a repository; the URL adds OWNER/REPO and `/releases/latest`.
pub const API_URL = "https://api.github.com/repos/";
/// The longest wait for GitHub: the connect and the whole exchange.
pub const TIMEOUT_MS: u32 = 30_000;
/// The largest answer read: one release object.
pub const RESPONSE_BYTES_MAX: u32 = 1 << 20;
/// The longest OWNER/REPO.
pub const REPO_BYTES_MAX: u32 = 200;
/// The longest release tag.
pub const TAG_BYTES_MAX: u32 = 128;
pub const EXIT_FAILED: u8 = 1;
pub const EXIT_USAGE: u8 = 2;
pub const USAGE = "usage: ymir-server update --check\n";

/// The options of `update`.
const Option = enum { @"--check" };

/// The network side of a check: one URL to its bytes, at most `bytes_max`.
pub const Source = struct {
    context: *anyopaque,
    fetch_fn: *const fn (
        context: *anyopaque,
        arena: Allocator,
        url: []const u8,
        bytes_max: u32,
    ) Allocator.Error!Fetched,

    pub const Fetched = union(enum) { data: []const u8, failure: []const u8 };

    pub fn fetch(
        source: Source,
        arena: Allocator,
        url: []const u8,
        bytes_max: u32,
    ) Allocator.Error!Fetched {
        return source.fetch_fn(source.context, arena, url, bytes_max);
    }
};

/// The source over HTTPS with the standard client. GitHub refuses a request without a
/// user agent, so the request names ymir-server and its build. TIMEOUT_MS bounds the connect
/// and the whole exchange; a redirect is not followed.
pub const HttpSource = struct {
    client: *std.http.Client,
    /// The connect tasks that a timeout leaves; the owner cancels the group at the end.
    detached: *std.Io.Group,
    lookups: transport.Lookups = .{},
    user_agent: []const u8,

    pub fn source(http: *HttpSource) Source {
        return .{ .context = http, .fetch_fn = fetch };
    }

    fn fetch(
        context: *anyopaque,
        arena: Allocator,
        url: []const u8,
        bytes_max: u32,
    ) Allocator.Error!Source.Fetched {
        const http: *HttpSource = @ptrCast(@alignCast(context));
        const client = http.client;
        const io = client.io;
        var abort: transport.Abort = .{};
        // The deadline of the whole exchange: the watch shuts the socket down. With no
        // concurrency only the connect has its limit.
        var watch_future: ?std.Io.Future(void) = io.concurrent(watch, .{ io, &abort }) catch |err|
            switch (err) {
                error.ConcurrencyUnavailable => null,
            };
        defer if (watch_future) |*future| future.cancel(io);
        const lookups = &http.lookups;
        const detached = http.detached;
        const result = transport.connect(client, detached, lookups, url, &abort, TIMEOUT_MS);
        const connected = result catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return reach_failure(arena, @errorName(err)),
            };
        const connection = switch (connected) {
            .connection => |connection| connection,
            .cancelled => return timed_out,
            .failed => |err| {
                if (err == error.Timeout) return timed_out;
                return reach_failure(arena, @errorName(err));
            },
        };
        const uri = std.Uri.parse(url) catch {
            client.connection_pool.release(connection, io);
            return .{ .failure = "the release URL is not valid" };
        };
        var sent = client.request(.GET, uri, .{
            .redirect_behavior = .unhandled,
            .headers = .{ .user_agent = .{ .override = http.user_agent } },
            .extra_headers = &.{.{ .name = "accept", .value = "application/vnd.github+json" }},
            .connection = connection,
        }) catch |err| {
            client.connection_pool.release(connection, io);
            return reach_failure(arena, @errorName(err));
        };
        abort.attach(io, connection.stream_reader.stream);
        defer {
            abort.detach(io);
            if (abort.is_set()) connection.closing = true;
            sent.deinit();
        }
        sent.accept_encoding = @splat(false);
        sent.accept_encoding[@backingInt(std.http.ContentEncoding.identity)] = true;
        sent.sendBodiless() catch |err| return lost(arena, &abort, @errorName(err));
        var redirect_buffer: [0]u8 = undefined;
        var response = sent.receiveHead(&redirect_buffer) catch |err|
            return lost(arena, &abort, @errorName(err));
        switch (response.head.status) {
            .ok => {},
            .not_found => return .{ .failure = "the repository has no published release" },
            else => |status| {
                const text = "GitHub answered HTTP {d}";
                return .{ .failure = try std.fmt.allocPrint(arena, text, .{@backingInt(status)}) };
            },
        }
        var transfer_buffer: [transport.CHUNK_BYTES]u8 = undefined;
        const reader = response.reader(&transfer_buffer);
        const body = reader.allocRemaining(arena, .limited(bytes_max)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => return .{ .failure = "the release answer is too large" },
            error.ReadFailed => return lost(arena, &abort, @errorName(err)),
        };
        return .{ .data = body };
    }

    const timed_out: Source.Fetched = .{ .failure = "GitHub did not answer in 30 s" };

    /// `why`: the name of the error.
    fn reach_failure(arena: Allocator, why: []const u8) Allocator.Error!Source.Fetched {
        return .{ .failure = try std.fmt.allocPrint(arena, "cannot reach GitHub: {s}", .{why}) };
    }

    /// A failed exchange: the deadline when the watch ended it.
    fn lost(
        arena: Allocator,
        abort: *const transport.Abort,
        why: []const u8,
    ) Allocator.Error!Source.Fetched {
        return if (abort.is_set()) timed_out else reach_failure(arena, why);
    }

    fn watch(io: std.Io, abort: *transport.Abort) void {
        io.sleep(.fromMilliseconds(TIMEOUT_MS), .awake) catch return;
        abort.set(io);
    }
};

/// The failure of a build with no `-Drelease_repo`.
pub const NO_REPO = "this build names no release repository (build option -Drelease_repo)";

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

/// Reads the latest release of `repo` from `source` and compares its tag with `build_id`.
pub fn check(
    arena: Allocator,
    source: Source,
    repo: []const u8,
    build_id: []const u8,
) Allocator.Error!Outcome {
    if (repo.len == 0) return .{ .failure = NO_REPO };
    const bad_repo = "the release repository of this build is not OWNER/REPO";
    if (!repo_valid(repo)) return .{ .failure = bad_repo };
    const url = try std.mem.concat(arena, u8, &.{ API_URL, repo, "/releases/latest" });
    const text = switch (try source.fetch(arena, url, RESPONSE_BYTES_MAX)) {
        .data => |data| data,
        .failure => |why| return .{ .failure = why },
    };
    const no_tag = "the latest release has no valid tag_name";
    const tag = try tag_of(arena, text) orelse return .{ .failure = no_tag };
    const no_version = "the latest release tag is not vX.Y.Z";
    const latest = version_of(tag) orelse return .{ .failure = no_version };
    const current = version_of(build_id) orelse return .{ .unversioned = tag };
    return switch (latest.order(current)) {
        .gt => .{ .newer = tag },
        .eq, .lt => .{ .current = tag },
    };
}

/// OWNER/REPO: two parts of letters, digits, `.`, `-` and `_`, neither `.` nor `..`.
fn repo_valid(repo: []const u8) bool {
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

/// A tag or build id as a semantic version; a leading `v` is dropped. Null when it is none.
fn version_of(text: []const u8) ?std.SemanticVersion {
    const bare = if (std.mem.startsWith(u8, text, "v")) text[1..] else text;
    return std.SemanticVersion.parse(bare) catch null;
}

/// Writes the outcome for a person: the result to `out`, a failure to `err`. Returns the
/// exit code.
pub fn report(
    outcome: Outcome,
    repo: []const u8,
    build_id: []const u8,
    out: *Writer,
    err: *Writer,
) Writer.Error!u8 {
    switch (outcome) {
        .current => |tag| {
            const text = "ymir-server {s} is up to date (latest release {s})\n";
            try out.print(text, .{ build_id, tag });
        },
        .newer => |tag| {
            const text = "ymir-server {s} is available (this build: {s}): " ++
                "https://github.com/{s}/releases/tag/{s}\n";
            try out.print(text, .{ tag, build_id, repo, tag });
        },
        .unversioned => |tag| {
            const text = "the latest release is {s}; this build ({s}) has no version to compare\n";
            try out.print(text, .{ tag, build_id });
        },
        .failure => |why| {
            try err.print("update: {s}\n", .{why});
            return EXIT_FAILED;
        },
    }
    return 0;
}

/// `ymir-server update --check`.
pub fn run(
    init: std.process.Init,
    args: []const []const u8,
    out: *Writer,
    err: *Writer,
    repo: []const u8,
    build_id: []const u8,
) !u8 {
    const option = if (args.len == 1) std.meta.stringToEnum(Option, args[0]) else null;
    if (option == null) {
        try err.writeAll(USAGE);
        return EXIT_USAGE;
    }
    switch (option.?) {
        .@"--check" => {},
    }
    const arena = init.arena.allocator();
    var client: std.http.Client = .{ .allocator = init.gpa, .io = init.io };
    defer client.deinit();
    var detached: std.Io.Group = .init;
    defer detached.cancel(init.io);
    const user_agent = try std.mem.concat(arena, u8, &.{ "ymir-server/", build_id });
    var http: HttpSource = .{ .client = &client, .detached = &detached, .user_agent = user_agent };
    const outcome = try check(arena, http.source(), repo, build_id);
    return report(outcome, repo, build_id, out, err);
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
    ) Allocator.Error!Source.Fetched {
        const fake: *FakeSource = @ptrCast(@alignCast(context));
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
    build_id: []const u8,
) !Outcome {
    var fake: FakeSource = .{ .answer = answer };
    return check(arena, fake.source(), repo, build_id);
}

/// A release answer with the tag `tag`.
fn tagged(comptime tag: []const u8) Source.Fetched {
    return .{ .data = "{\"tag_name\":\"" ++ tag ++ "\"}" };
}

test "update: a newer, equal or older latest tag against a versioned build" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const release = "{\"tag_name\":\"v1.3.0\",\"name\":\"x\",\"assets\":[]}";
    var fake: FakeSource = .{ .answer = .{ .data = release } };
    const newer = try check(arena, fake.source(), "owner/ymir", "1.2.9");
    try testing.expectEqualStrings("v1.3.0", newer.newer);
    const url = "https://api.github.com/repos/owner/ymir/releases/latest";
    try testing.expectEqualStrings(url, fake.url);
    const equal = try check_with(arena, tagged("v1.2.9"), "owner/ymir", "1.2.9");
    try testing.expectEqualStrings("v1.2.9", equal.current);
    const older = try check_with(arena, tagged("v1.2.8"), "owner/ymir", "1.2.9+dirty");
    try testing.expectEqualStrings("v1.2.8", older.current);
    // A development build from release.lua is 0.0.0-dev: every release is newer.
    const dev_build = "0.0.0-dev+abc1234.dirty";
    const dev = try check_with(arena, tagged("v0.1.0"), "owner/ymir", dev_build);
    try testing.expectEqualStrings("v0.1.0", dev.newer);
}

test "update: a build id that is no version gives the latest tag only" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const outcome = try check_with(arena_state.allocator(), tagged("v2.0.0"), "o/r", "dev");
    try testing.expectEqualStrings("v2.0.0", outcome.unversioned);
}

test "update: no repository or an invalid one fails before any fetch" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const repos = [_][]const u8{
        "",        "owner",    "owner/",      "/repo",       "a/b/c",
        "../repo", "owner/..", "own er/repo", "owner/rep?o",
    };
    for (repos) |repo| {
        var fake: FakeSource = .{ .answer = tagged("v1.0.0") };
        const outcome = try check(arena, fake.source(), repo, "1.0.0");
        try testing.expect(outcome == .failure);
        try testing.expectEqual(0, fake.calls);
    }
    const long = "o/" ++ @as([REPO_BYTES_MAX]u8, @splat('r'));
    try testing.expect(try check_with(arena, .{ .data = "{}" }, long, "1.0.0") == .failure);
    const none = try check_with(arena, .{ .data = "{}" }, "", "1.0.0");
    try testing.expectEqualStrings(NO_REPO, none.failure);
}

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
    const nightly = try check_with(arena, tagged("nightly"), "o/r", "1.0.0");
    try testing.expectEqualStrings("the latest release tag is not vX.Y.Z", nightly.failure);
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
