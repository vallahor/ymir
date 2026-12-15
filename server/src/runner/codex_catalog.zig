//! Codex's model list (design `dynamic-model-catalogs.md` 1.2):
//! - Source A (`codex app-server`): JSON-RPC over stdio, `initialize` -> `initialized` ->
//!   paged `model/list` (`nextCursor`), skipping notifications between replies.
//! - Source B (HTTP): `GET https://chatgpt.com/backend-api/codex/models?client_version=1.0.0`
//!   when `YMIR_CODEX_ACCESS_TOKEN` is set.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const model_catalog = @import("../catalog/model_catalog.zig");
const api_catalog = @import("api_catalog.zig");
const provider_check = @import("provider_check.zig");
const service = @import("../plugin/service.zig");

/// The route id of the list and the name of its cache file.
pub const ROUTE = "openai-codex";
/// The backend provider id for the Codex CLI route.
pub const CLI_ROUTE = "codex";
/// The flags after the `codex` executable.
pub const ARGS = [_][]const u8{"app-server"};
/// The time the child has to answer.
pub const TIMEOUT_MS: u32 = 30_000;
/// The most pages read from `model/list`.
pub const PAGES_MAX: u32 = 16;
/// The bytes of one read step of the child's stdout.
const READ_STEP_BYTES = 4096;

const INITIALIZE_LINE =
    "{\"id\":0,\"method\":\"initialize\"," ++
    "\"params\":{\"clientInfo\":{\"name\":\"ymir\",\"version\":\"1.0.0\"}}}\n";
const INITIALIZED_LINE = "{\"method\":\"initialized\"}\n";

pub const FetchError = error{ OutOfMemory, SpawnFailed, Timeout, BadOutput };
pub const HttpError = error{ OutOfMemory, Timeout, HttpStatus, BadOutput };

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

/// The inputs of a Codex catalog refresh. When `token` is a non-empty valid secret, Source B
/// (HTTP) is chosen; otherwise Source A (`codex app-server`) is chosen.
pub const Source = struct {
    cli: Cli = .{ .unavailable = .missing_cli },
    token: []const u8 = "",
    transport: ?service.Transport = null,
};

pub const RefreshMode = enum { due, now };

pub const RefreshOptions = struct {
    dir: []const u8,
    /// Wall time for the list's age.
    now_ms: i64,
    /// Real wall time for the lock's age (file times are real).
    lock_now_ms: i64,
    mode: RefreshMode,
    interval_ms: i64 = model_catalog.REFRESH_INTERVAL_MS,
    timeout_ms: u32 = TIMEOUT_MS,
};

/// `model` (`openai-codex/<id>` or `codex/<id>`) passes route and id syntax checks. The list
/// never gates use (lesson 193).
pub fn usable(model: []const u8) bool {
    const bare = std.mem.cutPrefix(u8, model, CLI_ROUTE ++ "/") orelse
        std.mem.cutPrefix(u8, model, ROUTE ++ "/") orelse
        return false;
    return model_catalog.id_valid(bare);
}

/// Runs `exe_path app-server`, sends `initialize`, `initialized` and paged `model/list` calls,
/// skips JSON-RPC notifications between replies, and returns the combined rows.
pub fn fetch_app_server(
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
    defer if (child.stdin) |stdin| stdin.close(io);

    const stdin = child.stdin.?;
    stdin.writeStreamingAll(io, INITIALIZE_LINE) catch return error.BadOutput;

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

    var scanned: usize = 0;
    try wait_init_reply(arena, &multi_reader, reader, &scanned, deadline, 0);
    stdin.writeStreamingAll(io, INITIALIZED_LINE) catch return error.BadOutput;

    var entries: std.ArrayList(model_catalog.Entry) = .empty;
    var dropped: u32 = 0;
    var cursor: ?[]const u8 = null;
    for (0..PAGES_MAX) |page_index| {
        const request_id: u32 = @intCast(page_index + 1);
        const line = try format_list_request(arena, request_id, cursor);
        stdin.writeStreamingAll(io, line) catch return error.BadOutput;
        const page = try wait_list_page(
            arena,
            &multi_reader,
            reader,
            &scanned,
            deadline,
            request_id,
        );
        dropped += page.efforts_dropped;
        for (page.entries) |entry| {
            if (entries.items.len >= model_catalog.LISTED_MAX) break;
            const exists = for (entries.items) |prior| {
                if (std.mem.eql(u8, prior.id, entry.id)) break true;
            } else false;
            if (exists) continue;
            try entries.append(arena, entry);
        }
        if (entries.items.len >= model_catalog.LISTED_MAX) break;
        const next = page.next_cursor orelse break;
        if (page_index + 1 == PAGES_MAX) return error.BadOutput;
        cursor = next;
    }

    stdin.close(io);
    child.stdin = null;
    return .{ .entries = entries.items, .efforts_dropped = dropped };
}

fn format_list_request(
    arena: Allocator,
    request_id: u32,
    cursor: ?[]const u8,
) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    out.writer.print(
        "{{\"id\":{d},\"method\":\"model/list\",\"params\":{{\"includeHidden\":false",
        .{request_id},
    ) catch return error.OutOfMemory;
    if (cursor) |value| {
        out.writer.writeAll(",\"cursor\":") catch return error.OutOfMemory;
        std.json.Stringify.encodeJsonString(value, .{}, &out.writer) catch
            return error.OutOfMemory;
    }
    out.writer.writeAll("}}\n") catch return error.OutOfMemory;
    return out.written();
}

fn wait_init_reply(
    arena: Allocator,
    multi_reader: *std.Io.File.MultiReader,
    reader: *std.Io.Reader,
    scanned: *usize,
    deadline: std.Io.Timeout,
    request_id: u32,
) FetchError!void {
    for (0..model_catalog.BODY_BYTES_MAX) |_| {
        const bytes = reader.buffered();
        while (std.mem.findScalarPos(u8, bytes, scanned.*, '\n')) |end| {
            const line = std.mem.trim(u8, bytes[scanned.*..end], " \t\r");
            scanned.* = end + 1;
            if (line.len == 0) continue;
            switch (try model_catalog.parse_codex_init_line(arena, line, request_id)) {
                .ignore => {},
                .ok => return,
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

fn wait_list_page(
    arena: Allocator,
    multi_reader: *std.Io.File.MultiReader,
    reader: *std.Io.Reader,
    scanned: *usize,
    deadline: std.Io.Timeout,
    request_id: u32,
) FetchError!model_catalog.CodexPage {
    for (0..model_catalog.BODY_BYTES_MAX) |_| {
        const bytes = reader.buffered();
        while (std.mem.findScalarPos(u8, bytes, scanned.*, '\n')) |end| {
            const line = std.mem.trim(u8, bytes[scanned.*..end], " \t\r");
            scanned.* = end + 1;
            if (line.len == 0) continue;
            if (try model_catalog.parse_codex_line(arena, line, request_id)) |page| {
                return page;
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

/// Source B: reads `GET https://chatgpt.com/backend-api/codex/models?client_version=1.0.0`
/// with the Codex token and headers.
pub fn fetch_http(
    arena: Allocator,
    transport: ?service.Transport,
    token: []const u8,
) HttpError!model_catalog.Parsed {
    const http = transport orelse return error.HttpStatus;
    const url = api_catalog.Login.codex.url();
    const origin = origin: {
        const after_scheme = (std.mem.find(u8, url, "://") orelse return error.BadOutput) + 3;
        const end = std.mem.findAnyPos(u8, url, after_scheme, "/?") orelse url.len;
        break :origin service.origin_of(url[0..end]) orelse return error.BadOutput;
    };
    const headers = try api_catalog.Login.codex.headers(arena, token);
    const response = http.send(arena, .{
        .method = .GET,
        .origin = origin,
        .url = url,
        .headers = headers,
        .body = null,
        .authorization = try std.mem.concat(arena, u8, &.{ "Bearer ", token }),
        .timeout_ms = service.CATALOG_TIMEOUT_MS,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Timeout => return error.Timeout,
        error.Setup, error.Transport, error.Limit => return error.HttpStatus,
    };
    if (response.status < 200 or response.status > 299) return error.HttpStatus;
    return model_catalog.parse_codex_http(arena, response.body);
}

pub fn failure_of_app_server(err: FetchError) model_catalog.Failure {
    return switch (err) {
        error.OutOfMemory, error.BadOutput => .bad_output,
        error.SpawnFailed => .missing_cli,
        error.Timeout => .timeout,
    };
}

pub fn failure_of_http(err: HttpError) model_catalog.Failure {
    return switch (err) {
        error.OutOfMemory, error.BadOutput => .bad_output,
        error.HttpStatus => .http_status,
        error.Timeout => .timeout,
    };
}

fn use_http_source(token: []const u8) bool {
    return token.len > 0 and provider_check.secret_ok(token);
}

/// Copies `window` from `prior` onto any entry in `entries` whose `window == 0`, so Source A
/// keeps `context_window` learned from a prior Source B HTTP refresh.
fn apply_prior_windows(
    arena: Allocator,
    entries: []const model_catalog.Entry,
    prior: ?*const model_catalog.List,
) error{OutOfMemory}![]const model_catalog.Entry {
    const old = prior orelse return entries;
    if (old.entries.len == 0 or entries.len == 0) return entries;
    const out = try arena.dupe(model_catalog.Entry, entries);
    for (out) |*entry| {
        if (entry.window > 0) continue;
        for (old.entries) |prev| {
            if (prev.window > 0 and std.mem.eql(u8, prev.id, entry.id)) {
                entry.window = prev.window;
                break;
            }
        }
    }
    return out;
}

/// Writes an already-parsed Codex HTTP list (such as from `x-ymir/providers/models` "Refresh
/// models") into the shared `openai-codex` cache under the route's lock.
pub fn save_http_entries(
    arena: Allocator,
    io: std.Io,
    dir: []const u8,
    token: []const u8,
    entries: []const model_catalog.Entry,
    now_ms: i64,
    lock_now_ms: i64,
) error{OutOfMemory}!Outcome {
    assert(dir.len > 0);
    model_catalog.make_dir(io, dir) catch |err| {
        std.log.warn("model catalog: {s} folder not made: {t}", .{ ROUTE, err });
        return .failed;
    };
    if (!model_catalog.lock(io, dir, ROUTE, lock_now_ms)) return .locked;
    defer model_catalog.unlock(io, dir, ROUTE);

    const key_tag = model_catalog.key_tag_of(token);
    if (entries.len > 0) {
        const list: model_catalog.List = .{
            .route = ROUTE,
            .source = .codex_http,
            .origin = .live,
            .fetched_ms = now_ms,
            .key_tag = key_tag,
            .entries = entries,
        };
        try write_logged(io, arena, dir, &list);
        return .refreshed;
    }
    const prior = try model_catalog.read(arena, io, dir, ROUTE);
    var list: model_catalog.List = if (prior) |found| found.list else .{
        .route = ROUTE,
        .source = .codex_http,
        .origin = .cached,
        .fetched_ms = 0,
        .key_tag = key_tag,
        .entries = &.{},
    };
    list.failure = .http_status;
    list.failed_ms = now_ms;
    try write_logged(io, arena, dir, &list);
    return .failed;
}

/// Refreshes the cache file of `openai-codex` when due (or now), under the route's lock. Picks
/// Source B (`codex_http`) when `source.token` is set and Source A (`codex_app_server`)
/// otherwise. A failure keeps the last good rows and records why.
pub fn refresh(
    arena: Allocator,
    io: std.Io,
    source: Source,
    options: RefreshOptions,
) error{OutOfMemory}!Outcome {
    assert(options.dir.len > 0);
    const http_mode = use_http_source(source.token);
    const key_tag = model_catalog.key_tag_of(if (http_mode) source.token else "");
    const version = if (http_mode) "" else switch (source.cli) {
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
                key_tag,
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

    const chosen_source: model_catalog.Source = if (http_mode) .codex_http else .codex_app_server;
    var list: model_catalog.List = if (prior_list) |found| found.* else .{
        .route = ROUTE,
        .source = chosen_source,
        .origin = .cached,
        .fetched_ms = 0,
        .key_tag = key_tag,
        .entries = &.{},
    };

    const http_failure: ?model_catalog.Failure = if (http_mode) blk: {
        if (fetch_http(arena, source.transport, source.token)) |parsed| {
            list = .{
                .route = ROUTE,
                .source = .codex_http,
                .origin = .live,
                .fetched_ms = options.now_ms,
                .version = "",
                .key_tag = key_tag,
                .entries = parsed.entries,
            };
            try write_logged(io, arena, options.dir, &list);
            return .refreshed;
        } else |err| break :blk failure_of_http(err);
    } else null;

    const failure: model_catalog.Failure = switch (source.cli) {
        .unavailable => |why| http_failure orelse why,
        .ready => |ready| if (fetch_app_server(
            arena,
            io,
            ready.exe_path,
            ready.env,
            ready.cwd,
            options.timeout_ms,
        )) |parsed| {
            if (parsed.efforts_dropped > 0) {
                std.log.info(
                    "model catalog: openai-codex named {d} unknown effort levels",
                    .{parsed.efforts_dropped},
                );
            }
            const entries = try apply_prior_windows(arena, parsed.entries, prior_list);
            list = .{
                .route = ROUTE,
                .source = .codex_app_server,
                .origin = .live,
                .fetched_ms = options.now_ms,
                .version = ready.version,
                .key_tag = key_tag,
                .entries = entries,
            };
            try write_logged(io, arena, options.dir, &list);
            return .refreshed;
        } else |err| http_failure orelse failure_of_app_server(err),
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

fn write_fake_exe(
    gpa: Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    name: []const u8,
    body: []const u8,
) ![:0]u8 {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var f = try dir.createFile(io, name, .{ .permissions = .fromMode(0o755) });
    defer f.close(io);
    try f.writeStreamingAll(io, body);
    return dir.realPathFileAlloc(io, name, gpa);
}

const FakeListing = struct {
    status: u16,
    body: []const u8,
    url: []const u8 = "",
    authorization: []const u8 = "",
    headers: []const u8 = "",

    fn transport(fake: *FakeListing) service.Transport {
        return .{ .context = fake, .send_fn = send, .exchange_fn = exchange };
    }

    fn send(
        context: *anyopaque,
        arena: Allocator,
        request: service.Send,
    ) service.Transport.Error!service.Response {
        const fake: *FakeListing = @ptrCast(@alignCast(context));
        if (request.method != .GET) return error.Setup;
        fake.url = try arena.dupe(u8, request.url);
        fake.authorization = try arena.dupe(u8, request.authorization);
        var joined: std.ArrayList(u8) = .empty;
        for (request.headers) |header| {
            try joined.print(arena, "{s}: {s}\n", .{ header.name, header.value });
        }
        fake.headers = joined.items;
        return .{ .status = fake.status, .body = fake.body };
    }

    fn exchange(
        _: *anyopaque,
        _: Allocator,
        _: service.WebSocket,
    ) service.Transport.WebSocketError![]const []const u8 {
        return error.Transport;
    }
};

fn build_two_page_codex_script(arena: Allocator) ![]const u8 {
    const p1 =
        "{\"id\":1,\"result\":{\"nextCursor\":\"p2\",\"data\":[" ++
        "{\"id\":\"gpt-6.2-sol\",\"displayName\":\"GPT-6.2-Sol\",\"isDefault\":true," ++
        "\"defaultReasoningEffort\":\"low\",\"supportedReasoningEfforts\":[" ++
        "{\"reasoningEffort\":\"low\"},{\"reasoningEffort\":\"medium\"}," ++
        "{\"reasoningEffort\":\"high\"},{\"reasoningEffort\":\"xhigh\"}," ++
        "{\"reasoningEffort\":\"max\"},{\"reasoningEffort\":\"ultra\"}," ++
        "{\"reasoningEffort\":\"bogus\"}]}," ++
        "{\"id\":\"gpt-6.2-astra\",\"displayName\":\"GPT-6.2-Astra\"," ++
        "\"defaultReasoningEffort\":\"high\",\"supportedReasoningEfforts\":[" ++
        "{\"reasoningEffort\":\"medium\"},{\"reasoningEffort\":\"high\"}," ++
        "{\"reasoningEffort\":\"xhigh\"},{\"reasoningEffort\":\"max\"}," ++
        "{\"reasoningEffort\":\"ultra\"}]}," ++
        "{\"id\":\"gpt-6.1-terra\",\"displayName\":\"GPT-6.1-Terra\"," ++
        "\"supportedReasoningEfforts\":[{\"reasoningEffort\":\"low\"}," ++
        "{\"reasoningEffort\":\"high\"}]}," ++
        "{\"id\":\"gpt-6.1-sol\",\"displayName\":\"GPT-6.1-Sol\"," ++
        "\"supportedReasoningEfforts\":[{\"reasoningEffort\":\"low\"}," ++
        "{\"reasoningEffort\":\"high\"}]}]}}";
    const p2 =
        "{\"id\":2,\"result\":{\"nextCursor\":null,\"data\":[" ++
        "{\"id\":\"gpt-6-astra\",\"displayName\":\"GPT-6-Astra\"," ++
        "\"defaultReasoningEffort\":\"high\",\"supportedReasoningEfforts\":[" ++
        "{\"reasoningEffort\":\"low\"},{\"reasoningEffort\":\"high\"}," ++
        "{\"reasoningEffort\":\"ultra\"}]}," ++
        "{\"id\":\"gpt-6-sol\",\"displayName\":\"GPT-6-Sol\"," ++
        "\"supportedReasoningEfforts\":[{\"reasoningEffort\":\"low\"}," ++
        "{\"reasoningEffort\":\"medium\"}]}," ++
        "{\"id\":\"gpt-6-luna\",\"displayName\":\"GPT-6-Luna\"," ++
        "\"supportedReasoningEfforts\":[{\"reasoningEffort\":\"low\"}," ++
        "{\"reasoningEffort\":\"high\"}]}," ++
        "{\"id\":\"gpt-5.6-luna\",\"displayName\":\"GPT-5.6-Luna\",\"hidden\":true," ++
        "\"supportedReasoningEfforts\":[{\"reasoningEffort\":\"low\"}]}]}}";
    return std.mem.concat(arena, u8, &.{
        "#!/bin/sh\n",
        "if [ \"$1\" != \"app-server\" ]; then exit 2; fi\n",
        "while IFS= read -r line; do\n",
        "  case \"$line\" in\n",
        "    *'\"method\":\"initialize\"'*)\n",
        "      printf '%s\\n' '{\"method\":\"account/updated\",\"params\":{\"status\":\"ok\"}}'\n",
        "      printf '%s\\n' '{\"id\":0,\"result\":{\"userAgent\":\"codex-cli/0.174.0\"}}'\n",
        "      ;;\n",
        "    *'\"method\":\"model/list\"'*'\"cursor\":\"p2\"'*)\n",
        "      printf '%s\\n' '{\"method\":\"remoteControl/status/changed\",\"params\":{}}'\n",
        "      printf '%s\\n' '",
        p2,
        "'\n",
        "      ;;\n",
        "    *'\"method\":\"model/list\"'*)\n",
        "      printf '%s\\n' '{\"method\":\"account/updated\",\"params\":{}}'\n",
        "      printf '%s\\n' '",
        p1,
        "'\n",
        "      ;;\n",
        "  esac\n",
        "done\n",
    });
}

test "codex catalog: two pages give 8 rows with efforts; notifications between replies are skipped" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const script = try build_two_page_codex_script(arena);
    const exe = try write_fake_exe(gpa, io, tmp.dir, "codex", script);
    defer gpa.free(exe);
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const dir = try std.fs.path.join(arena, &.{ root, model_catalog.CATALOGS_FOLDER });
    var env: std.process.Environ.Map = .init(arena);
    try env.put("PATH", "/usr/bin:/bin");

    const now_ms: i64 = 1_700_000_000_000;
    const outcome = try refresh(arena, io, .{
        .cli = .{ .ready = .{
            .exe_path = exe,
            .version = "0.174.0",
            .env = &env,
            .cwd = root,
        } },
    }, .{
        .dir = dir,
        .now_ms = now_ms,
        .lock_now_ms = std.Io.Clock.real.now(io).toMilliseconds(),
        .mode = .now,
    });
    try testing.expectEqual(Outcome.refreshed, outcome);
    const cached = (try model_catalog.read(arena, io, dir, ROUTE)).?;
    try testing.expectEqual(model_catalog.Source.codex_app_server, cached.list.source);
    try testing.expectEqualStrings("0.174.0", cached.list.version);
    try testing.expectEqual(8, cached.list.entries.len);
    const first = cached.list.entries[0];
    try testing.expectEqualStrings("gpt-6.2-sol", first.id);
    try testing.expectEqualStrings("GPT-6.2-Sol", first.name);
    try testing.expect(first.is_default);
    try testing.expectEqual(@as(?model_catalog.Effort, .low), first.default_effort);
    try testing.expect(first.efforts.contains(.low));
    try testing.expect(first.efforts.contains(.medium));
    try testing.expect(first.efforts.contains(.high));
    try testing.expect(first.efforts.contains(.xhigh));
    try testing.expect(first.efforts.contains(.max));
    try testing.expect(first.efforts.contains(.ultra));
    const luna = cached.list.entries[6];
    try testing.expectEqualStrings("gpt-6-luna", luna.id);
    try testing.expect(!luna.efforts.contains(.ultra));
    const last = cached.list.entries[7];
    try testing.expectEqualStrings("gpt-5.6-luna", last.id);
    try testing.expect(last.hidden);
}

test "codex catalog: a set token picks the HTTP list" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const dir = try std.fs.path.join(arena, &.{ root, model_catalog.CATALOGS_FOLDER });

    const token = "secret-codex-token-fixture";
    var fake: FakeListing = .{
        .status = 200,
        .body = "{\"models\":[{\"slug\":\"gpt-6.2-sol\",\"display_name\":\"GPT-6.2-Sol\"," ++
            "\"context_window\":272000},{\"slug\":\"gpt-hidden\",\"visibility\":\"hide\"}]}",
    };
    const outcome = try refresh(arena, io, .{
        .cli = .{ .unavailable = .missing_cli },
        .token = token,
        .transport = fake.transport(),
    }, .{
        .dir = dir,
        .now_ms = 1_700_000_000_000,
        .lock_now_ms = std.Io.Clock.real.now(io).toMilliseconds(),
        .mode = .now,
    });
    try testing.expectEqual(Outcome.refreshed, outcome);
    try testing.expectEqualStrings(api_catalog.Login.codex.url(), fake.url);
    const cached = (try model_catalog.read(arena, io, dir, ROUTE)).?;
    try testing.expectEqual(model_catalog.Source.codex_http, cached.list.source);
    try testing.expectEqual(1, cached.list.entries.len);
    try testing.expectEqualStrings("gpt-6.2-sol", cached.list.entries[0].id);
    try testing.expectEqual(@as(u32, 272_000), cached.list.entries[0].window);
    // The cache file never holds the token.
    const file_path = try std.fs.path.join(arena, &.{ dir, ROUTE ++ ".json" });
    const raw = try std.Io.Dir.cwd().readFileAlloc(
        io,
        file_path,
        arena,
        .limited(model_catalog.BODY_BYTES_MAX),
    );
    try testing.expect(std.mem.find(u8, raw, token) == null);
}

test "codex catalog: source A keeps context_window from a prior HTTP list" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const dir = try std.fs.path.join(arena, &.{ root, model_catalog.CATALOGS_FOLDER });

    var fake: FakeListing = .{
        .status = 200,
        .body = "{\"models\":[{\"slug\":\"gpt-6.2-sol\",\"display_name\":\"GPT-6.2-Sol\"," ++
            "\"context_window\":400000}]}",
    };
    const lock_now = std.Io.Clock.real.now(io).toMilliseconds();
    try testing.expectEqual(Outcome.refreshed, try refresh(arena, io, .{
        .token = "tok-a",
        .transport = fake.transport(),
    }, .{
        .dir = dir,
        .now_ms = 1_000,
        .lock_now_ms = lock_now,
        .mode = .now,
    }));

    const script = try build_two_page_codex_script(arena);
    const exe = try write_fake_exe(gpa, io, tmp.dir, "codex", script);
    defer gpa.free(exe);
    var env: std.process.Environ.Map = .init(arena);
    try env.put("PATH", "/usr/bin:/bin");

    try testing.expectEqual(Outcome.refreshed, try refresh(arena, io, .{
        .cli = .{ .ready = .{
            .exe_path = exe,
            .version = "0.174.0",
            .env = &env,
            .cwd = root,
        } },
    }, .{
        .dir = dir,
        .now_ms = 2_000,
        .lock_now_ms = lock_now,
        .mode = .now,
    }));
    const cached = (try model_catalog.read(arena, io, dir, ROUTE)).?;
    try testing.expectEqual(model_catalog.Source.codex_app_server, cached.list.source);
    try testing.expectEqual(@as(u32, 400_000), cached.list.entries[0].window);
}

test "codex catalog: a failed refresh keeps the last list and records the failure" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const dir = try std.fs.path.join(arena, &.{ root, model_catalog.CATALOGS_FOLDER });
    const lock_now = std.Io.Clock.real.now(io).toMilliseconds();

    var ok_http: FakeListing = .{
        .status = 200,
        .body = "{\"models\":[{\"slug\":\"gpt-6.2-sol\",\"display_name\":\"GPT-6.2-Sol\"," ++
            "\"context_window\":272000}]}",
    };
    try testing.expectEqual(Outcome.refreshed, try refresh(arena, io, .{
        .token = "tok-keep",
        .transport = ok_http.transport(),
    }, .{
        .dir = dir,
        .now_ms = 1_000,
        .lock_now_ms = lock_now,
        .mode = .now,
    }));

    var fail_http: FakeListing = .{ .status = 503, .body = "unavailable" };
    try testing.expectEqual(Outcome.failed, try refresh(arena, io, .{
        .token = "tok-keep",
        .transport = fail_http.transport(),
    }, .{
        .dir = dir,
        .now_ms = 5_000,
        .lock_now_ms = lock_now,
        .mode = .now,
    }));
    const cached = (try model_catalog.read(arena, io, dir, ROUTE)).?;
    try testing.expectEqual(1, cached.list.entries.len);
    try testing.expectEqualStrings("gpt-6.2-sol", cached.list.entries[0].id);
    try testing.expectEqual(@as(i64, 1_000), cached.list.fetched_ms);
    try testing.expectEqual(@as(?model_catalog.Failure, .http_status), cached.list.failure);
    try testing.expectEqual(@as(i64, 5_000), cached.list.failed_ms);
}

test "codex catalog: usable takes any valid openai-codex id" {
    try testing.expect(usable("openai-codex/gpt-6.2-sol"));
    try testing.expect(usable("openai-codex/gpt-future-9"));
    try testing.expect(!usable("openai-codex/"));
    try testing.expect(!usable("openai-codex/a b"));
    try testing.expect(!usable("openai/gpt-6.2-sol"));
}

test "codex catalog: failed HTTP falls back to app-server when CLI is ready; usable takes codex/" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const dir = try std.fs.path.join(arena, &.{ root, model_catalog.CATALOGS_FOLDER });
    const script = try build_two_page_codex_script(arena);
    const exe = try write_fake_exe(gpa, io, tmp.dir, "codex", script);
    defer gpa.free(exe);
    var env: std.process.Environ.Map = .init(arena);
    try env.put("PATH", "/usr/bin:/bin");
    var fail_http: FakeListing = .{ .status = 401, .body = "expired" };
    const lock_now = std.Io.Clock.real.now(io).toMilliseconds();

    try testing.expectEqual(Outcome.refreshed, try refresh(arena, io, .{
        .cli = .{ .ready = .{
            .exe_path = exe,
            .version = "0.177.4",
            .env = &env,
            .cwd = root,
        } },
        .token = "expired-tok",
        .transport = fail_http.transport(),
    }, .{
        .dir = dir,
        .now_ms = 2_000,
        .lock_now_ms = lock_now,
        .mode = .now,
    }));
    const cached = (try model_catalog.read(arena, io, dir, ROUTE)).?;
    try testing.expectEqual(model_catalog.Source.codex_app_server, cached.list.source);
    try testing.expectEqual(@as(usize, 8), cached.list.entries.len);
    try testing.expect(usable("codex/gpt-6.3-astra"));
    try testing.expect(!usable("codex/"));
}
