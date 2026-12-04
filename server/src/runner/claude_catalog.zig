//! Claude Code's model list (design `dynamic-model-catalogs.md` 1.1): one stream-json child
//! answers the `initialize` control request with the models that `/model` shows for the
//! logged-in account. No user message goes out, so no model tokens are spent. Only `models`
//! is read: the reply's `account` object is never stored or logged.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const model_catalog = @import("../catalog/model_catalog.zig");

/// The route id of the list and the name of its cache file.
pub const ROUTE = "claude-code";
/// The request id of the `initialize` control request.
pub const REQUEST_ID = "ymir_models";
pub const INITIALIZE_LINE = "{\"type\":\"control_request\",\"request_id\":\"" ++ REQUEST_ID ++
    "\",\"request\":{\"subtype\":\"initialize\"}}\n";
/// The flags after the executable: the stream-json form of a turn, without the turn's files.
pub const ARGS = [_][]const u8{
    "-p",
    "--input-format",
    "stream-json",
    "--output-format",
    "stream-json",
    "--verbose",
};
/// The time the child has to answer.
pub const TIMEOUT_MS: u32 = 30_000;
/// The bytes of one read step of the child's stdout.
const READ_STEP_BYTES = 4096;

pub const FetchError = error{ OutOfMemory, SpawnFailed, Timeout, BadOutput };

/// `model` (`claude-code/<id>`) can be sent: the route is Claude Code and the id passes the
/// syntax check. The list never gates use (lesson 193): an unlisted id is sent and Claude
/// decides.
pub fn usable(model: []const u8) bool {
    const prefix = ROUTE ++ "/";
    if (!std.mem.startsWith(u8, model, prefix)) return false;
    return model_catalog.id_valid(model[prefix.len..]);
}

/// Runs `exe_path` once, sends the `initialize` request, and returns the parsed models of the
/// reply. The child is ended when the reply is read, at the timeout, or at the byte limit.
pub fn fetch(
    arena: Allocator,
    io: std.Io,
    exe_path: []const u8,
    env: *const std.process.Environ.Map,
    cwd: []const u8,
    timeout_ms: u32,
) FetchError!model_catalog.Parsed {
    assert(exe_path.len > 0);
    assert(timeout_ms > 0);
    var argv: [ARGS.len + 1][]const u8 = undefined;
    argv[0] = exe_path;
    @memcpy(argv[1..], &ARGS);
    var child = std.process.spawn(io, .{
        .argv = &argv,
        .environ_map = env,
        .cwd = if (cwd.len > 0) .{ .path = cwd } else .inherit,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch return error.SpawnFailed;
    defer child.kill(io);

    const stdin = child.stdin.?;
    stdin.writeStreamingAll(io, INITIALIZE_LINE) catch return error.BadOutput;
    stdin.close(io);
    child.stdin = null;

    var streams_buffer: std.Io.File.MultiReader.Buffer(1) = undefined;
    var multi_reader: std.Io.File.MultiReader = undefined;
    multi_reader.init(arena, io, streams_buffer.toStreams(), &.{child.stdout.?});
    defer multi_reader.deinit();
    const reader = multi_reader.reader(0);
    const duration: std.Io.Timeout = .{ .duration = .{
        .raw = .fromMilliseconds(timeout_ms),
        .clock = .awake,
    } };
    const deadline = duration.toDeadline(io);
    // Each step reads at least one byte, so the byte limit bounds the loop.
    var scanned: usize = 0;
    for (0..model_catalog.BODY_BYTES_MAX) |_| {
        const bytes = reader.buffered();
        while (std.mem.findScalarPos(u8, bytes, scanned, '\n')) |end| {
            const line = std.mem.trim(u8, bytes[scanned..end], " \t\r");
            scanned = end + 1;
            if (line.len == 0) continue;
            if (try model_catalog.parse_claude_line(arena, line, REQUEST_ID)) |found| {
                return found;
            }
        }
        if (bytes.len > model_catalog.BODY_BYTES_MAX) return error.BadOutput;
        multi_reader.fill(READ_STEP_BYTES, deadline) catch |err| switch (err) {
            error.Timeout => return error.Timeout,
            else => return error.BadOutput,
        };
    }
    return error.BadOutput;
}

/// The failure of a fetch error.
pub fn failure_of(err: FetchError) model_catalog.Failure {
    return switch (err) {
        error.OutOfMemory, error.BadOutput => .bad_output,
        error.SpawnFailed => .missing_cli,
        error.Timeout => .timeout,
    };
}

/// What one refresh did.
pub const Outcome = enum {
    /// The list was not due.
    fresh,
    /// A new list was written.
    refreshed,
    /// The source gave no list; the last list stays, with the failure.
    failed,
    /// Another runner refreshes this route.
    locked,
};

/// The CLI side of a refresh: the found executable and its version, or why there is none.
pub const Cli = union(enum) {
    ready: struct {
        exe_path: []const u8,
        version: []const u8,
        env: *const std.process.Environ.Map,
        cwd: []const u8,
    },
    unavailable: model_catalog.Failure,
};

pub const RefreshMode = enum { due, now };

pub const RefreshOptions = struct {
    dir: []const u8,
    key_tag: model_catalog.KeyTag,
    /// Wall time for the list's age.
    now_ms: i64,
    /// Real wall time for the lock's age (file times are real).
    lock_now_ms: i64,
    mode: RefreshMode,
    interval_ms: i64 = model_catalog.REFRESH_INTERVAL_MS,
    timeout_ms: u32 = TIMEOUT_MS,
};

/// Refreshes the cache file of Claude Code when it is due (or now), under the route's lock. A
/// failure keeps the last good rows and records why.
pub fn refresh(
    arena: Allocator,
    io: std.Io,
    cli: Cli,
    options: RefreshOptions,
) error{OutOfMemory}!Outcome {
    assert(options.dir.len > 0);
    const version = switch (cli) {
        .ready => |ready| ready.version,
        .unavailable => "",
    };
    const prior = try model_catalog.read(arena, io, options.dir, ROUTE);
    const prior_list: ?*const model_catalog.List = if (prior) |*found| &found.list else null;
    switch (options.mode) {
        .now => {},
        .due => {
            const due = model_catalog.refresh_due(
                prior_list,
                options.now_ms,
                options.key_tag,
                version,
                options.interval_ms,
            );
            if (due == null) return .fresh;
        },
    }
    model_catalog.make_dir(io, options.dir) catch |err| {
        std.log.warn("model catalog: {s} folder not made: {t}", .{ ROUTE, err });
        return .failed;
    };
    if (!model_catalog.lock(io, options.dir, ROUTE, options.lock_now_ms)) return .locked;
    defer model_catalog.unlock(io, options.dir, ROUTE);

    var list: model_catalog.List = if (prior_list) |found| found.* else .{
        .route = ROUTE,
        .source = .claude_initialize,
        .origin = .cached,
        .fetched_ms = 0,
        .key_tag = options.key_tag,
        .entries = &.{},
    };
    const failure: model_catalog.Failure = switch (cli) {
        .unavailable => |why| why,
        .ready => |ready| if (fetch(
            arena,
            io,
            ready.exe_path,
            ready.env,
            ready.cwd,
            options.timeout_ms,
        )) |parsed| {
            if (parsed.efforts_dropped > 0) {
                std.log.info("model catalog: claude-code named {d} unknown effort levels", .{
                    parsed.efforts_dropped,
                });
            }
            list = .{
                .route = ROUTE,
                .source = .claude_initialize,
                .origin = .live,
                .fetched_ms = options.now_ms,
                .version = ready.version,
                .key_tag = options.key_tag,
                .entries = parsed.entries,
            };
            try write_logged(io, arena, options.dir, &list);
            return .refreshed;
        } else |err| failure_of(err),
    };
    list.failure = failure;
    list.failed_ms = options.now_ms;
    try write_logged(io, arena, options.dir, &list);
    return .failed;
}

fn write_logged(
    io: std.Io,
    scratch: Allocator,
    dir: []const u8,
    list: *const model_catalog.List,
) error{OutOfMemory}!void {
    model_catalog.write(io, scratch, dir, list) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NameTooLong, error.WriteFailed => {
            std.log.warn("model catalog: {s} list not written: {t}", .{ ROUTE, err });
        },
    };
}

const testing = std.testing;

test "claude catalog: usable takes any valid claude-code id" {
    try testing.expect(usable("claude-code/fable"));
    try testing.expect(usable("claude-code/claude-nova-9"));
    try testing.expect(!usable("claude-code/"));
    try testing.expect(!usable("claude-code/a b"));
    try testing.expect(!usable("antigravity/fable"));
}
