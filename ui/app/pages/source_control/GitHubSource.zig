//! The loader-side GitHub data path. Fixture sources cannot use curl or the Keychain.
const Source = @This();
const std = @import("std");
const builtin = @import("builtin");
const gh = @import("github.zig");
const diff_patch = @import("../diff/diff_patch.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const TIMEOUT_MS = 2000;
const KEYCHAIN_SERVICE = "ymir-github";
const END = "\n--ymir-end--\n";
const CONTROL_BYTES_MAX = 4096;
const CALLS_MAX = 6;
/// A test build never runs the Keychain tool: no prompt, and no host Keychain state.
const KEYCHAIN = builtin.os.tag == .macos and !builtin.is_test;

mode: Mode,
origin: Origin,
token: gh.Token = .{},
source: gh.TokenSource = .none,

pub const Mode = union(enum) {
    fixtures: Fixture,
    live: *const std.process.Environ.Map,
};
pub const Origin = union(enum) { project: []const u8, value: []const u8 };
pub const Fixture = union(enum) {
    folder: []const u8,
    memory: *const fn ([]const u8) ?[]const u8,
    missing,
};

pub fn deinit(service: *Source) void {
    service.token.clear();
    service.* = undefined;
}

pub fn execute(service: *Source, gpa: Allocator, io: Io, work: *gh.Work) gh.Answer {
    defer if (work.* == .test_token) work.test_token.clear();
    var answer: gh.Answer = .{ .arena = .init(gpa) };
    const arena = answer.arena.allocator();
    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    switch (work.*) {
        .discover => service.discover(io, scratch),
        .remove => {
            answer.settings = if (service.save(io, scratch, "")) |message|
                .{ .failed = message }
            else
                .removed;
        },
        .test_token => |*token| service.test_token(io, arena, scratch, token.value(), &answer),
        .request => |key| {
            answer.payload = service.request(io, arena, scratch, key) catch |err| .{
                .failed = switch (err) {
                    error.NoRemote => gh.NO_REMOTE,
                    error.InvalidAnswer => gh.READ_ERROR,
                    error.OutOfMemory => "Not enough memory to read GitHub",
                },
            };
        },
    }
    answer.source = service.source;
    return answer;
}

fn discover(service: *Source, io: Io, scratch: Allocator) void {
    service.token.clear();
    service.source = .none;
    const env = switch (service.mode) {
        .fixtures => return,
        .live => |env| env,
    };
    if (KEYCHAIN) {
        const result = control(io, scratch, &.{
            "/usr/bin/security", "find-generic-password", "-s", KEYCHAIN_SERVICE, "-w",
        });
        if (result) |run| {
            defer std.crypto.secureZero(u8, run.stdout);
            defer std.crypto.secureZero(u8, run.stderr);
            const value = trim(run.stdout);
            if (run.term == .exited and run.term.exited == 0 and gh.token_ok(value)) {
                service.keep_token(value, .keychain);
                return;
            }
        }
    }
    for ([_][]const u8{ "GITHUB_TOKEN", "GH_TOKEN" }) |key| {
        if (env.get(key)) |raw| {
            const value = trim(raw);
            if (gh.token_ok(value)) {
                service.keep_token(value, .environment);
                return;
            }
        }
    }
}

fn trim(bytes: []const u8) []const u8 {
    return std.mem.trim(u8, bytes, " \r\n\t");
}

fn keep_token(service: *Source, value: []const u8, source: gh.TokenSource) void {
    service.token.clear();
    @memcpy(service.token.bytes[0..value.len], value);
    service.token.len = @intCast(value.len);
    service.source = source;
}

fn save(service: *Source, io: Io, scratch: Allocator, value: []const u8) ?[]const u8 {
    if (service.mode == .fixtures) {
        service.keep_token(value, if (value.len == 0) .none else .keychain);
        return null;
    }
    if (!KEYCHAIN) return "The Keychain did not keep the token";
    if (value.len == 0) {
        if (control(io, scratch, &.{
            "/usr/bin/security", "delete-generic-password", "-s", KEYCHAIN_SERVICE,
        })) |result| {
            std.crypto.secureZero(u8, result.stdout);
            std.crypto.secureZero(u8, result.stderr);
        }
    } else {
        var buffer: [512]u8 = undefined;
        defer std.crypto.secureZero(u8, &buffer);
        const config = std.mem.print(&buffer, "add-generic-password -U -a ymir -s {s} -w {s}\n", .{
            KEYCHAIN_SERVICE, value,
        }) catch unreachable;
        const stdout, const success = pipe_run(
            io,
            scratch,
            &.{ "/usr/bin/security", "-i" },
            config,
            CONTROL_BYTES_MAX,
            TIMEOUT_MS,
        ) catch return "The Keychain refused it";
        std.crypto.secureZero(u8, stdout);
        if (!success) return "The Keychain refused it";
    }
    service.discover(io, scratch);
    if (value.len == 0 and service.source == .keychain) return "The Keychain kept the token";
    if (value.len != 0 and !std.mem.eql(u8, value, service.token.value())) {
        return "The Keychain did not keep the token";
    }
    return null;
}

fn test_token(
    service: *Source,
    io: Io,
    arena: Allocator,
    scratch: Allocator,
    candidate: []const u8,
    answer: *gh.Answer,
) void {
    const value = if (candidate.len != 0) trim(candidate) else service.token.value();
    const result = service.login(io, arena, scratch, value) catch {
        answer.settings = .{ .failed = gh.NO_ANSWER };
        return;
    };
    if (result == .failed) {
        answer.settings = .{ .failed = result.failed };
        return;
    }
    if (candidate.len != 0 and !std.mem.eql(u8, value, service.token.value())) {
        if (service.save(io, scratch, value)) |message| {
            answer.settings = .{ .failed = message };
            return;
        }
    }
    answer.settings = .{ .signed_in = result.name };
}

const Login = union(enum) { name: []const u8, failed: []const u8 };
fn login(
    service: *Source,
    io: Io,
    arena: Allocator,
    scratch: Allocator,
    value: []const u8,
) gh.AError!Login {
    if (value.len == 0) return .{ .failed = "No token to test" };
    if (!gh.token_ok(value)) return .{ .failed = "That is not a GitHub token" };
    const responses = try service.fetch(io, scratch, &.{.{ .path = "user" }}, value);
    if (!responses[0].ok()) return .{ .failed = try gh.api_error(arena, responses[0], true) };
    const user = gh.decode(gh.User, arena, responses[0].body) catch
        return .{ .failed = gh.READ_ERROR };
    return .{ .name = try arena.dupe(u8, user.login) };
}

const RequestError = gh.AError || gh.RemoteError || gh.DecodeError;
fn request(
    service: *Source,
    io: Io,
    arena: Allocator,
    scratch: Allocator,
    request_value: gh.Request,
) RequestError!gh.Payload {
    const repo = try gh.repo_from_origin(try service.read_origin(io, scratch));
    return switch (request_value) {
        .list => |filters| service.list(io, arena, scratch, repo, filters),
        .detail => |number| service.detail(io, arena, scratch, repo, number),
    };
}

fn read_origin(service: *Source, io: Io, scratch: Allocator) gh.RemoteError![]const u8 {
    const root = switch (service.origin) {
        .value => |value| return value,
        .project => |root| root,
    };
    const cmd = std.process.run(scratch, io, .{
        .argv = &.{ "git", "remote", "get-url", "origin" },
        .cwd = .{ .path = root },
        .stdout_limit = .limited(CONTROL_BYTES_MAX),
        .stderr_limit = .limited(CONTROL_BYTES_MAX),
        .timeout = timeout(io, TIMEOUT_MS),
    }) catch return error.NoRemote;
    if (cmd.term != .exited or cmd.term.exited != 0) return error.NoRemote;
    return cmd.stdout;
}

fn list(
    service: *Source,
    io: Io,
    arena: Allocator,
    scratch: Allocator,
    repo: gh.Repo,
    filters: gh.Filters,
) RequestError!gh.Payload {
    if (service.token.len == 0) return .{ .failed = "The list needs a GitHub token" };
    const terms = try gh.search(scratch, repo, filters);
    const responses = try service.fetch(io, scratch, &.{.{
        .path = "graphql",
        .search_terms = terms,
    }}, service.token.value());
    if (!responses[0].ok()) return .{ .failed = try gh.api_error(arena, responses[0], true) };
    const parsed = try gh.decode(gh.SearchAnswer, arena, responses[0].body);
    if (parsed.errors.len > 0) {
        return .{ .failed = try arena.print("GitHub: {s}", .{parsed.errors[0].message}) };
    }
    var rows: gh.List = .empty;
    if (parsed.data) |data| {
        const nodes = data.search.nodes[0..@min(gh.ROWS_MAX, data.search.nodes.len)];
        try rows.ensureTotalCapacity(arena, nodes.len);
        for (nodes) |node| {
            const row = node orelse continue;
            if (row.number != 0 and row.title.len != 0) rows.appendAssumeCapacity(row);
        }
    }
    return .{ .rows = rows };
}

fn detail(
    service: *Source,
    io: Io,
    arena: Allocator,
    scratch: Allocator,
    repo: gh.Repo,
    number: gh.Number,
) RequestError!gh.Payload {
    const authed = service.token.len != 0;
    const base = try scratch.print("repos/{s}/{s}/", .{ repo.owner, repo.name });
    const path = try scratch.print("{s}pulls/{d}", .{ base, @backingInt(number) });
    const first = try service.fetch(io, scratch, &.{.{ .path = path }}, service.token.value());
    if (!first[0].ok()) return .{ .failed = try gh.api_error(arena, first[0], authed) };
    const pull = try gh.decode(gh.Pull, arena, first[0].body);
    if (pull.number != @backingInt(number)) return error.InvalidAnswer;
    const responses = try service.fetch(io, scratch, &.{
        .{ .path = try scratch.print("{s}/files?per_page=100", .{path}) },
        .{ .path = try scratch.print("{s}issues/{d}/comments?per_page=100", .{
            base, pull.number,
        }) },
        .{ .path = try scratch.print("{s}/comments?per_page=100", .{path}) },
        .{ .path = try scratch.print("{s}/reviews?per_page=100", .{path}) },
        .{ .path = try commit_path(scratch, base, pull.head.sha, "check-runs") },
        .{ .path = try commit_path(scratch, base, pull.head.sha, "status") },
    }, service.token.value());
    for (responses[0..4]) |response| {
        if (!response.ok()) return .{ .failed = try gh.api_error(arena, response, authed) };
    }
    var result: gh.Detail = .{
        .repo = .{ .owner = try arena.dupe(u8, repo.owner), .name = try arena.dupe(u8, repo.name) },
        .pull = pull,
    };
    const files = gh.decode([]const gh.File, arena, responses[0].body) catch &.{};
    for (files[0..@min(gh.ROWS_MAX, files.len)]) |file| {
        var counted = file;
        counted.modified = diff_patch.modified_lines(file.patch orelse "");
        try result.files.append(arena, counted);
    }
    try collect_timeline(arena, &result, responses[1..4]);
    try collect_checks(arena, &result, responses[4..6]);
    return .{ .detail = result };
}

fn commit_path(
    scratch: Allocator,
    base: []const u8,
    sha: []const u8,
    endpoint: []const u8,
) RequestError![]const u8 {
    // A commit hash is hexadecimal. Do not pass untrusted URL punctuation to curl.
    if (sha.len == 0 or sha.len > 64) return error.InvalidAnswer;
    for (sha) |byte| if (!std.ascii.isHex(byte)) return error.InvalidAnswer;
    return scratch.print("{s}commits/{s}/{s}?per_page=100", .{ base, sha, endpoint });
}

fn collect_timeline(
    arena: Allocator,
    result: *gh.Detail,
    responses: []const gh.Response,
) gh.AError!void {
    for (responses, 0..) |response, index| {
        const comments = gh.decode([]const gh.Comment, arena, response.body) catch continue;
        for (comments[0..@min(gh.ROWS_MAX, comments.len)]) |comment| {
            if (index == 2 and trim(comment.body orelse "").len == 0) continue;
            try result.timeline.append(arena, comment);
        }
    }
    const Order = struct {
        fn less(comments: std.MultiArrayList(gh.Comment).Slice, a: usize, b: usize) bool {
            return std.mem.order(u8, comments.get(a).time(), comments.get(b).time()) == .lt;
        }
    };
    result.timeline.sort(struct {
        comments: std.MultiArrayList(gh.Comment).Slice,
        pub fn lessThan(ctx: @This(), a: usize, b: usize) bool {
            return Order.less(ctx.comments, a, b);
        }
    }{ .comments = result.timeline.slice() });
}

fn collect_checks(
    arena: Allocator,
    result: *gh.Detail,
    responses: []const gh.Response,
) gh.AError!void {
    if (responses[0].ok()) {
        const runs = gh.decode(gh.Runs, arena, responses[0].body) catch gh.Runs{};
        for (runs.check_runs[0..@min(gh.ROWS_MAX, runs.check_runs.len)]) |run| {
            const state: gh.CheckState = if (run.status == .completed)
                switch (run.conclusion orelse .failure) {
                    .success => .pass,
                    .neutral, .skipped => .skip,
                    else => .fail,
                }
            else
                .pending;
            try result.checks.append(arena, .{ .name = run.name, .state = state });
        }
    }
    if (responses[1].ok()) {
        const statuses = gh.decode(gh.Statuses, arena, responses[1].body) catch gh.Statuses{};
        for (statuses.statuses[0..@min(gh.ROWS_MAX, statuses.statuses.len)]) |status| {
            const state: gh.CheckState = switch (status.state) {
                .success => .pass,
                .failure, .@"error" => .fail,
                .pending, .expected => .pending,
            };
            try result.checks.append(arena, .{ .name = status.context, .state = state });
        }
    }
    const Order = struct {
        states: []const gh.CheckState,
        pub fn lessThan(order: @This(), a: usize, b: usize) bool {
            return @backingInt(order.states[a]) < @backingInt(order.states[b]);
        }
    };
    result.checks.sort(Order{ .states = result.checks.items(.state) });
}

fn fetch(
    service: *const Source,
    io: Io,
    scratch: Allocator,
    calls: []const gh.Call,
    token: []const u8,
) gh.AError![CALLS_MAX]gh.Response {
    std.debug.assert(calls.len > 0 and calls.len <= CALLS_MAX);
    var responses: [CALLS_MAX]gh.Response = @splat(.{});
    switch (service.mode) {
        .fixtures => |fixture| for (calls, responses[0..calls.len]) |call, *response| {
            const name = try gh.fixture_name(scratch, call);
            const raw = try fixture_read(io, scratch, fixture, name);
            response.* = if (raw) |bytes| blk: {
                if (std.mem.startsWith(u8, bytes, "HTTP/")) break :blk gh.parse_response(bytes);
                break :blk .{ .status = 200, .body = bytes };
            } else .{ .status = 404, .body = "{\"message\":\"Not Found\"}" };
        },
        .live => {
            // Unit tests cannot select a live transport, even if a test supplies an env map.
            if (builtin.is_test) return responses;
            try curl(io, scratch, calls, token, responses[0..calls.len]);
        },
    }
    return responses;
}

fn fixture_read(
    io: Io,
    scratch: Allocator,
    fixture: Fixture,
    name: []const u8,
) gh.AError!?[]const u8 {
    return switch (fixture) {
        .missing => null,
        .memory => |read| read(name),
        .folder => |folder| file: {
            const dir = Io.Dir.cwd().openDir(io, folder, .{}) catch break :file null;
            defer dir.close(io);
            break :file dir.readFileAlloc(io, name, scratch, .limited(gh.BYTES_MAX)) catch |err|
                switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => null,
                };
        },
    };
}

fn curl(
    io: Io,
    scratch: Allocator,
    calls: []const gh.Call,
    token: []const u8,
    responses: []gh.Response,
) gh.AError!void {
    var bytes: [8192]u8 = undefined;
    defer std.crypto.secureZero(u8, &bytes);
    var config: Io.Writer = .fixed(&bytes);
    config.writeAll("silent\ninclude\nmax-time = 30\nconnect-timeout = 10\n" ++
        "header = \"Accept: application/vnd.github+json\"\n" ++
        "header = \"X-GitHub-Api-Version: 2022-11-28\"\nuser-agent = \"ymir\"\n" ++
        "write-out = \"\\n--ymir-end--\\n\"\n") catch unreachable;
    if (gh.token_ok(token)) {
        config.print("header = \"Authorization: Bearer {s}\"\n", .{token}) catch unreachable;
    }
    for (calls) |call| {
        config.print("url = \"{s}{s}\"\n", .{ gh.API, call.path }) catch return;
        if (call.search_terms) |terms| {
            const body = try std.json.Stringify.valueAlloc(scratch, .{
                .query = gh.LIST_QUERY,
                .variables = .{ .q = terms },
            }, .{});
            const quoted = try std.json.Stringify.valueAlloc(scratch, body, .{});
            config.writeAll("header = \"Content-Type: application/json\"\n") catch return;
            config.print("data = {s}\n", .{quoted}) catch return;
        }
    }
    // -q blocks curlrc overrides; the only Authorization header is on stdin.
    const limit_ms = 1000 + 30_000 * @as(u32, @intCast(calls.len));
    const output, _ = pipe_run(
        io,
        scratch,
        &.{ "curl", "-q", "--config", "-" },
        config.buffered(),
        gh.BYTES_MAX,
        limit_ms,
    ) catch return;
    if (token.len != 0) {
        var rest: []u8 = output;
        while (std.mem.find(u8, rest, token)) |at| {
            @memset(rest[at..][0..token.len], '*');
            rest = rest[at + token.len ..];
        }
    }
    var rest: []const u8 = output;
    for (responses) |*response| {
        const raw, const tail = std.mem.cut(u8, rest, END) orelse break;
        response.* = gh.parse_response(raw);
        rest = tail;
    }
}

fn control(io: Io, scratch: Allocator, argv: []const []const u8) ?std.process.RunResult {
    var clean: std.process.Environ.Map = .init(scratch);
    defer clean.deinit();
    return std.process.run(scratch, io, .{
        .argv = argv,
        .environ_map = &clean,
        .stdout_limit = .limited(CONTROL_BYTES_MAX),
        .stderr_limit = .limited(CONTROL_BYTES_MAX),
        .timeout = timeout(io, TIMEOUT_MS),
    }) catch null;
}

const PipeError = error{ ProcessFailed, OutputTooLarge };
fn pipe_run(
    io: Io,
    scratch: Allocator,
    argv: []const []const u8,
    input: []const u8,
    limit: usize,
    limit_ms: u32,
) PipeError!struct { []u8, bool } {
    var clean: std.process.Environ.Map = .init(scratch);
    defer clean.deinit();
    var child = std.process.spawn(io, .{
        .argv = argv,
        .environ_map = &clean,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch return error.ProcessFailed;
    defer child.kill(io);
    child.stdin.?.writeStreamingAll(io, input) catch return error.ProcessFailed;
    child.stdin.?.close(io);
    child.stdin = null;
    var buffer: Io.File.MultiReader.Buffer(1) = undefined;
    var reader: Io.File.MultiReader = undefined;
    reader.init(scratch, io, buffer.toStreams(), &.{child.stdout.?});
    defer reader.deinit();
    const deadline = timeout(io, limit_ms);
    while (reader.fill(4096, deadline)) |_| {
        if (reader.reader(0).buffered().len > limit) return error.OutputTooLarge;
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => return error.ProcessFailed,
    }
    reader.checkAnyError() catch return error.ProcessFailed;
    const term = child.wait(io) catch return error.ProcessFailed;
    const bytes = reader.toOwnedSlice(0) catch return error.ProcessFailed;
    if (bytes.len > limit) return error.OutputTooLarge;
    return .{ bytes, term == .exited and term.exited == 0 };
}

fn timeout(io: Io, ms: u32) Io.Timeout {
    return .{ .deadline = .{
        .clock = .awake,
        .raw = Io.Timestamp.now(io, .awake).addDuration(.fromMilliseconds(ms)),
    } };
}

test "GitHubSource: a live source in a test build reads no Keychain and writes none" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const value = "ghp_aaaaaaaaaaaaaaaaaaaaaaaa";
    try env.put("GITHUB_TOKEN", value);
    var service: Source = .{ .mode = .{ .live = &env }, .origin = .{ .value = "" } };
    defer service.deinit();

    // Discover skips the Keychain and finds the token in the environment.
    var discover_work: gh.Work = .discover;
    var found = service.execute(gpa, io, &discover_work);
    defer found.deinit();
    try std.testing.expectEqual(gh.TokenSource.environment, found.source);
    try std.testing.expectEqualStrings(value, service.token.value());

    // A remove does not run the Keychain tool: it fails, and the token stays.
    var remove_work: gh.Work = .remove;
    var removed = service.execute(gpa, io, &remove_work);
    defer removed.deinit();
    const failed = removed.settings.?.failed;
    try std.testing.expectEqualStrings("The Keychain did not keep the token", failed);
    try std.testing.expectEqual(gh.TokenSource.environment, removed.source);

    // A save does not run the Keychain tool: it fails, and the token stays.
    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();
    const refused = service.save(io, scratch_state.allocator(), "ghp_bbbbbbbbbbbbbbbbbbbbbbbb");
    try std.testing.expectEqualStrings("The Keychain did not keep the token", refused.?);
    try std.testing.expectEqualStrings(value, service.token.value());
}
