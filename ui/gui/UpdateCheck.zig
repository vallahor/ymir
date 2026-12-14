//! Opt-in background update checker: performs at most one non-blocking HTTP check per run
//! when enabled and not running a `"dev"` build, exposing a one-shot notice if a newer
//! version is available. Never downloads or installs binaries.
const UpdateCheck = @This();
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const URL_BYTES_MAX: usize = 256;
pub const VERSION_BYTES_MAX: usize = 64;
pub const NOTICE_BYTES_MAX: usize = 256;
pub const RESPONSE_BYTES_MAX: usize = 64 * 1024;

pub const Config = struct {
    enabled: bool = false,
    current_version: []const u8 = "dev",
    update_url: []const u8 = "",
};

pub const FetchError = error{
    FetchFailed,
    OutOfMemory,
};

pub const FetchFn = *const fn (gpa: Allocator, io: Io, url: []const u8) FetchError![]u8;

const JobOutcome = struct {
    latest_buf: [VERSION_BYTES_MAX]u8 = undefined,
    latest_len: u8 = 0,
    has_update: bool = false,
};

started: bool = false,
current_buf: [VERSION_BYTES_MAX]u8 = undefined,
current_len: u8 = 0,
url_buf: [URL_BYTES_MAX]u8 = undefined,
url_len: u16 = 0,
latest_buf: [VERSION_BYTES_MAX]u8 = undefined,
latest_len: u8 = 0,
notice_buf: [NOTICE_BYTES_MAX]u8 = undefined,
notice_len: u16 = 0,
notice_pending: bool = false,
future: ?Io.Future(JobOutcome) = null,
ready: Io.Event = .unset,

pub fn deinit(self: *UpdateCheck, io: Io) void {
    if (self.future) |*fut| {
        _ = fut.await(io);
        self.future = null;
    }
    self.* = .{};
}

/// Returns true for development builds that must skip remote update checks.
pub fn is_dev_version(version: []const u8) bool {
    const trimmed = std.mem.trim(u8, version, " \r\n\t");
    return trimmed.len == 0 or std.ascii.eqlIgnoreCase(trimmed, "dev");
}

/// Starts the single background update check for this run using native `std.http.Client`.
pub fn start(self: *UpdateCheck, gpa: Allocator, io: Io, config: Config) void {
    self.start_with_fetcher(gpa, io, config, fetch_http);
}

/// Starts the single background update check with a custom fetcher (for tests).
pub fn start_with_fetcher(
    self: *UpdateCheck,
    gpa: Allocator,
    io: Io,
    config: Config,
    fetcher: FetchFn,
) void {
    if (self.started) return;
    self.started = true;
    if (!config.enabled) return;
    if (is_dev_version(config.current_version)) return;
    const url = std.mem.trim(u8, config.update_url, " \r\n\t");
    if (url.len == 0 or url.len > URL_BYTES_MAX) return;
    const cur = std.mem.trim(u8, config.current_version, " \r\n\t");
    if (cur.len > VERSION_BYTES_MAX) return;

    @memcpy(self.current_buf[0..cur.len], cur);
    self.current_len = @intCast(cur.len);
    @memcpy(self.url_buf[0..url.len], url);
    self.url_len = @intCast(url.len);
    self.ready = .unset;

    const args = .{ self, gpa, io, fetcher };
    self.future = io.concurrent(run_check, args) catch |err| switch (err) {
        error.ConcurrencyUnavailable => io.async(run_check, args),
    };
}

/// Non-blocking poll: returns the formatted update notice once when a newer version is found.
pub fn poll_notice(self: *UpdateCheck, io: Io) ?[]const u8 {
    self.collect(io);
    if (!self.notice_pending) return null;
    self.notice_pending = false;
    return self.notice_buf[0..self.notice_len];
}

/// Returns the latest version string if a newer version was detected.
pub fn latest_version(self: *const UpdateCheck) ?[]const u8 {
    if (self.latest_len == 0) return null;
    return self.latest_buf[0..self.latest_len];
}

/// Waits for an in-flight background check to finish (primarily for deterministic tests).
pub fn settle(self: *UpdateCheck, io: Io) void {
    if (self.future) |*fut| {
        const outcome = fut.await(io);
        self.future = null;
        self.ready = .unset;
        self.apply_outcome(outcome);
    }
}

fn collect(self: *UpdateCheck, io: Io) void {
    const fut = &(self.future orelse return);
    if (!self.ready.isSet()) return;
    const outcome = fut.await(io);
    self.future = null;
    self.ready = .unset;
    self.apply_outcome(outcome);
}

fn apply_outcome(self: *UpdateCheck, outcome: JobOutcome) void {
    if (!outcome.has_update or outcome.latest_len == 0) return;
    const latest = outcome.latest_buf[0..outcome.latest_len];
    @memcpy(self.latest_buf[0..latest.len], latest);
    self.latest_len = outcome.latest_len;
    const current = self.current_buf[0..self.current_len];
    const formatted = std.fmt.bufPrint(
        &self.notice_buf,
        "Update available: {s} (current {s})",
        .{ latest, current },
    ) catch return;
    self.notice_len = @intCast(formatted.len);
    self.notice_pending = true;
}

fn run_check(self: *UpdateCheck, gpa: Allocator, io: Io, fetcher: FetchFn) JobOutcome {
    defer self.ready.set(io);
    const url = self.url_buf[0..self.url_len];
    const current = self.current_buf[0..self.current_len];
    const body = fetcher(gpa, io, url) catch return .{};
    defer gpa.free(body);
    var parsed_buf: [VERSION_BYTES_MAX]u8 = undefined;
    const candidate = parse_version_payload(gpa, body, &parsed_buf) orelse return .{};
    if (!is_newer(current, candidate)) return .{};
    var out: JobOutcome = .{ .has_update = true, .latest_len = @intCast(candidate.len) };
    @memcpy(out.latest_buf[0..candidate.len], candidate);
    return out;
}

pub fn fetch_http(gpa: Allocator, io: Io, url: []const u8) FetchError![]u8 {
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    const buf = try gpa.alloc(u8, RESPONSE_BYTES_MAX);
    defer gpa.free(buf);
    var writer = Io.Writer.fixed(buf);
    const fetched = client.fetch(.{
        .location = .{ .url = url },
        .method = .GET,
        .response_writer = &writer,
    }) catch return error.FetchFailed;
    if (fetched.status != .ok) return error.FetchFailed;
    return try gpa.dupe(u8, writer.buffered());
}

const VersionPayload = struct {
    version: ?[]const u8 = null,
    tag_name: ?[]const u8 = null,
};

/// Extracts a version string from a JSON object (`version` or `tag_name`) or plain-text body.
pub fn parse_version_payload(
    gpa: Allocator,
    body: []const u8,
    out_buf: *[VERSION_BYTES_MAX]u8,
) ?[]const u8 {
    const trimmed = std.mem.trim(u8, body, " \r\n\t");
    if (trimmed.len == 0) return null;
    if (trimmed[0] == '{') {
        const parsed = std.json.parseFromSlice(
            VersionPayload,
            gpa,
            trimmed,
            .{ .ignore_unknown_fields = true },
        ) catch return null;
        defer parsed.deinit();
        const raw = parsed.value.version orelse parsed.value.tag_name orelse return null;
        const clean = std.mem.trim(u8, raw, " \r\n\t");
        if (clean.len == 0 or clean.len > VERSION_BYTES_MAX) return null;
        @memcpy(out_buf[0..clean.len], clean);
        return out_buf[0..clean.len];
    }
    const line_end = std.mem.findAny(u8, trimmed, "\r\n") orelse trimmed.len;
    const clean = std.mem.trim(u8, trimmed[0..line_end], " \t");
    if (clean.len == 0 or clean.len > VERSION_BYTES_MAX) return null;
    @memcpy(out_buf[0..clean.len], clean);
    return out_buf[0..clean.len];
}

const SemVer = struct {
    major: u32,
    minor: u32,
    patch: u32,
    prerelease: bool,
};

fn parse_semver(raw: []const u8) ?SemVer {
    var s = std.mem.trim(u8, raw, " \r\n\t");
    if (s.len == 0) return null;
    if (s[0] == 'v' or s[0] == 'V') s = s[1..];
    if (s.len == 0) return null;
    if (std.mem.findScalar(u8, s, '+')) |plus| s = s[0..plus];
    var prerelease = false;
    if (std.mem.findScalar(u8, s, '-')) |dash| {
        prerelease = dash + 1 < s.len;
        s = s[0..dash];
    }
    var parts = std.mem.splitScalar(u8, s, '.');
    const major_s = parts.next() orelse return null;
    const minor_s = parts.next() orelse return null;
    const patch_s = parts.next() orelse "0";
    if (parts.next() != null) return null;
    return .{
        .major = std.fmt.parseInt(u32, major_s, 10) catch return null,
        .minor = std.fmt.parseInt(u32, minor_s, 10) catch return null,
        .patch = std.fmt.parseInt(u32, patch_s, 10) catch return null,
        .prerelease = prerelease,
    };
}

/// Returns true if `candidate` is strictly newer than `current`.
pub fn is_newer(current: []const u8, candidate: []const u8) bool {
    if (is_dev_version(current) or is_dev_version(candidate)) return false;
    const cur = parse_semver(current) orelse return false;
    const cand = parse_semver(candidate) orelse return false;
    if (cand.major != cur.major) return cand.major > cur.major;
    if (cand.minor != cur.minor) return cand.minor > cur.minor;
    if (cand.patch != cur.patch) return cand.patch > cur.patch;
    // A final release is newer than a pre-release of the same core version.
    return cur.prerelease and !cand.prerelease;
}

test "update check: version comparison handles semver, prefixes, prereleases, and dev" {
    try std.testing.expect(is_newer("0.1.0", "0.2.0"));
    try std.testing.expect(is_newer("v0.1.0", "v0.1.1"));
    try std.testing.expect(is_newer("1.2.3", "2.0.0"));
    try std.testing.expect(is_newer("1.2.0-rc.1", "1.2.0"));
    try std.testing.expect(!is_newer("1.2.0", "1.2.0-rc.1"));
    try std.testing.expect(!is_newer("0.2.0", "0.2.0"));
    try std.testing.expect(!is_newer("0.3.0", "0.2.9"));
    try std.testing.expect(!is_newer("dev", "9.9.9"));
    try std.testing.expect(!is_newer("0.1.0", "dev"));
    try std.testing.expect(!is_newer("0.1.0", "not-a-version"));
}

test "update check: dev build and disabled setting skip fetching" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const Counter = struct {
        var calls: std.atomic.Value(usize) = .init(0);
        fn fetch(a: Allocator, _: Io, _: []const u8) FetchError![]u8 {
            _ = calls.fetchAdd(1, .monotonic);
            return try a.dupe(u8, "{\"version\":\"9.9.9\"}");
        }
    };
    Counter.calls.store(0, .monotonic);

    var dev_check: UpdateCheck = .{};
    defer dev_check.deinit(io);
    dev_check.start_with_fetcher(gpa, io, .{
        .enabled = true,
        .current_version = "dev",
        .update_url = "https://example.com/version.json",
    }, Counter.fetch);
    dev_check.settle(io);
    try std.testing.expectEqual(@as(?[]const u8, null), dev_check.poll_notice(io));
    try std.testing.expectEqual(@as(usize, 0), Counter.calls.load(.monotonic));

    var off_check: UpdateCheck = .{};
    defer off_check.deinit(io);
    off_check.start_with_fetcher(gpa, io, .{
        .enabled = false,
        .current_version = "0.1.0",
        .update_url = "https://example.com/version.json",
    }, Counter.fetch);
    off_check.settle(io);
    try std.testing.expectEqual(@as(?[]const u8, null), off_check.poll_notice(io));
    try std.testing.expectEqual(@as(usize, 0), Counter.calls.load(.monotonic));
}

test "update check: newer version payload emits one-shot notice and runs once per instance" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const Mock = struct {
        var calls: std.atomic.Value(usize) = .init(0);
        fn fetch_newer(a: Allocator, _: Io, _: []const u8) FetchError![]u8 {
            _ = calls.fetchAdd(1, .monotonic);
            return try a.dupe(u8, "{\"tag_name\":\"v0.2.0\"}");
        }
        fn fetch_same(a: Allocator, _: Io, _: []const u8) FetchError![]u8 {
            return try a.dupe(u8, "0.1.0\n");
        }
    };
    Mock.calls.store(0, .monotonic);

    var checker: UpdateCheck = .{};
    defer checker.deinit(io);
    checker.start_with_fetcher(gpa, io, .{
        .enabled = true,
        .current_version = "0.1.0",
        .update_url = "https://example.com/releases.json",
    }, Mock.fetch_newer);
    // Second start is a no-op (one check per run).
    checker.start_with_fetcher(gpa, io, .{
        .enabled = true,
        .current_version = "0.1.0",
        .update_url = "https://example.com/releases.json",
    }, Mock.fetch_newer);
    checker.settle(io);

    const notice = checker.poll_notice(io) orelse return error.TestExpectedEqual;
    try std.testing.expect(std.mem.find(u8, notice, "v0.2.0") != null);
    try std.testing.expectEqualStrings("v0.2.0", checker.latest_version().?);
    // One-shot: second poll returns null.
    try std.testing.expectEqual(@as(?[]const u8, null), checker.poll_notice(io));
    try std.testing.expectEqual(@as(usize, 1), Mock.calls.load(.monotonic));

    // Same version produces no notice.
    var same: UpdateCheck = .{};
    defer same.deinit(io);
    same.start_with_fetcher(gpa, io, .{
        .enabled = true,
        .current_version = "0.1.0",
        .update_url = "https://example.com/version.txt",
    }, Mock.fetch_same);
    same.settle(io);
    try std.testing.expectEqual(@as(?[]const u8, null), same.poll_notice(io));
}
