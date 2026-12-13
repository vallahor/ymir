//! `ymir-tui usage [flags]`: the usage summary of the host with no screen. It connects to the
//! host of the state folder (or starts one for the working folder), routes the call through the
//! newest top-level session of the project, and writes the reply as a table or as JSON.

const std = @import("std");
const ymir_client = @import("ymir_client");

const renderer = @import("renderer.zig");
const Writer = std.Io.Writer;
const Client = ymir_client.Client;
const discover = ymir_client.discover;
const wire = ymir_client.wire;
const format = ymir_client.usage_format;

pub const USAGE = "usage: ymir usage [--scope global|project|session] " ++
    "[--window 24h|7d|30d|90d|all] [--provider NAME] " ++
    "[--group model|day|project|session|provider] [--json]\n" ++
    "  --scope   the records to count (default: global)\n" ++
    "  --window  the time window (default: 30d)\n" ++
    "  --provider  only the records of this provider\n" ++
    "  --group   the key of the breakdown rows (default: model)\n" ++
    "  --json    the reply of the host as JSON\n" ++
    "  --usage is the same command\n";

const NAME = "ymir usage";
const PATH_BYTES_MAX = 4096;
/// The sessions that one list reads to find a top-level session.
const SESSIONS_MAX = 200;
/// The breakdown rows of the table; the JSON has all of them.
const ROWS_MAX = 50;
/// The bytes of a label column.
const LABEL_MAX = 32;
const PROVIDER_MAX = 16;

/// The exit code of a run.
pub const Exit = enum(u8) { done = 0, failed = 1, usage = 2 };

pub const Options = struct {
    scope: wire.UsageScope = .global,
    window: wire.UsageWindow = .d30,
    provider: ?[]const u8 = null,
    group_by: wire.UsageGroupBy = .model,
    json: bool = false,
    help: bool = false,
};

pub const ParseError = error{
    MissingValue,
    BadScope,
    BadWindow,
    BadGroup,
    EmptyProvider,
    UnknownFlag,
};

const Flag = enum {
    @"--scope",
    @"--window",
    @"--provider",
    @"--group",
    @"--json",
    @"--help",
    @"-h",
};

/// True when `args` (without the program name) start with the usage command.
pub fn wanted(args: []const []const u8) bool {
    if (args.len == 0) return false;
    const Command = enum { usage, @"--usage" };
    return std.meta.stringToEnum(Command, args[0]) != null;
}

/// The options of the flags after the command word.
pub fn parse(args: []const []const u8) ParseError!Options {
    var options: Options = .{};
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const flag = std.meta.stringToEnum(Flag, args[index]) orelse return error.UnknownFlag;
        switch (flag) {
            .@"--json" => options.json = true,
            .@"--help", .@"-h" => options.help = true,
            .@"--scope", .@"--window", .@"--provider", .@"--group" => {
                index += 1;
                if (index >= args.len) return error.MissingValue;
                const value = args[index];
                switch (flag) {
                    .@"--scope" => options.scope = std.meta.stringToEnum(
                        wire.UsageScope,
                        value,
                    ) orelse return error.BadScope,
                    .@"--window" => options.window = wire.UsageWindow.of_wire_name(value) orelse
                        return error.BadWindow,
                    .@"--group" => options.group_by = std.meta.stringToEnum(
                        wire.UsageGroupBy,
                        value,
                    ) orelse return error.BadGroup,
                    .@"--provider" => {
                        if (value.len == 0) return error.EmptyProvider;
                        options.provider = value;
                    },
                    .@"--json", .@"--help", .@"-h" => unreachable,
                }
            },
        }
    }
    return options;
}

pub fn describe(err: ParseError) []const u8 {
    return switch (err) {
        error.MissingValue => "a flag without its value",
        error.BadScope => "--scope is global, project or session",
        error.BadWindow => "--window is 24h, 7d, 30d, 90d or all",
        error.BadGroup => "--group is model, day, project, session or provider",
        error.EmptyProvider => "--provider is empty",
        error.UnknownFlag => "unknown flag",
    };
}

/// `ymir-tui usage ...` (`args` without the program name and the command word): the exit code.
pub fn main_run(init: std.process.Init, args: []const []const u8) !u8 {
    const io = init.io;
    var stdout_buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &stdout_buffer);
    const out = &stdout.interface;
    var stderr_buffer: [1024]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(io, &stderr_buffer);
    const err_out = &stderr.interface;

    const options = parse(args) catch |err| {
        try err_out.print(NAME ++ ": {s}\n" ++ USAGE, .{describe(err)});
        try err_out.flush();
        return @backingInt(Exit.usage);
    };
    if (options.help) {
        try out.writeAll(USAGE);
        try out.flush();
        return @backingInt(Exit.done);
    }
    var dir_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const dir = discover.real_folder(io, ".", &dir_buffer) catch |err| {
        var text_buffer: [PATH_BYTES_MAX + 64]u8 = undefined;
        return fail(err_out, "{s}\n", .{discover.folder_error_text(&text_buffer, ".", err)});
    };
    var socket_buffer: [ymir_client.client.SOCKET_PATH_BYTES_MAX]u8 = undefined;
    const found = discover.default_socket_path(&socket_buffer, init.environ_map);
    const socket_path = found catch |err| switch (err) {
        error.NoStateFolder => {
            return fail(err_out, "no state folder: set HOME or YMIR_STATE_DIR\n", .{});
        },
        error.NoSpaceLeft => return fail(err_out, "the host socket path is too long\n", .{}),
        error.RealUserStateInTest => return fail(
            err_out,
            "refusing real user state folder under test harness\n",
            .{},
        ),
    };
    var server_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const server_path = discover.server_next_to_self(io, &server_buffer) catch |err|
        return fail(err_out, "no server next to this program: {t}\n", .{err});
    var child_env = try renderer.child_env_without_resume_token(init.gpa, init.environ_map);
    defer child_env.deinit();
    var client: Client = try .init(init.gpa, io, .{ .name = "ymir" });
    defer client.deinit();
    var started = discover.connect_or_start(&client, io, socket_path, .{
        .environ_map = &child_env,
        .server_path = server_path,
        .args = &.{ "--project", dir },
        .exit_with_parent = true,
    }) catch |err| return fail(err_out, "no host at {s}: {t}\n", .{ socket_path, err });
    defer if (started) |*host| {
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        client.close_link();
        _ = host.stop(io) catch {
            host.child.kill(io);
        };
    };
    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const hello = client.handshake(arena) catch |err|
        return call_failed(&client, err_out, "initialize", err);
    const host = hello.host orelse return fail(err_out, "the server is not a host\n", .{});
    if (!client.serves(.@"x-ymir/usage.summary")) {
        return fail(err_out, "this host does not report usage\n", .{});
    }
    const project_id: ?[]const u8 = if (discover.project_of(io, host.projects, dir)) |project|
        project.id
    else
        null;

    // The host serves usage through a session: the newest top-level one, else a new one.
    var session: ?[]const u8 = null;
    if (client.serves(.@"project/sessions")) {
        const listed = client.call(arena, .@"project/sessions", .{
            .project = project_id,
            .root = if (project_id == null) dir else null,
            .limit = SESSIONS_MAX,
        }) catch |err| return call_failed(&client, err_out, "project/sessions", err);
        for (listed.sessions[0..@min(SESSIONS_MAX, listed.sessions.len)]) |entry| {
            if (entry.parent == null) {
                session = entry.id;
                break;
            }
        }
    }
    var created = false;
    if (session == null) {
        const reply = client.call(arena, .@"session/create", .{
            .project = project_id,
            .root = if (project_id == null) dir else null,
        }) catch |err| return call_failed(&client, err_out, "session/create", err);
        session = reply.session.id;
        created = true;
    }
    const routing = session.?;
    defer if (created) close_session(&client, arena, routing, err_out);

    const now_ms = std.Io.Timestamp.now(io, .real).toMilliseconds();
    const offset_s = ymir_client.time.local_offset_s(@divTrunc(now_ms, 1000));
    const result = client.usage_summary(arena, .{
        .session = routing,
        .scope = options.scope,
        .project_id = switch (options.scope) {
            .project => project_id,
            .global, .session => null,
        },
        .session_id = switch (options.scope) {
            .session => routing,
            .global, .project => null,
        },
        .window = options.window,
        .provider = options.provider,
        .group_by = options.group_by,
        .tz_offset_min = @intCast(std.math.clamp(@divTrunc(offset_s, 60), -840, 840)),
    }) catch |err| return call_failed(&client, err_out, "x-ymir/usage.summary", err);
    if (options.json) {
        try write_json(out, result);
    } else {
        try write_table(out, result, options, now_ms);
    }
    try out.flush();
    return @backingInt(Exit.done);
}

/// A session that this run created ends with the run. A failed close is reported, not fatal.
fn close_session(client: *Client, arena: std.mem.Allocator, id: []const u8, err_out: *Writer) void {
    _ = client.call(arena, .@"session/close", .{ .session = id }) catch |err| {
        err_out.print(NAME ++ ": session/close: {t}\n", .{err}) catch return;
        err_out.flush() catch return;
    };
}

fn fail(err_out: *Writer, comptime text: []const u8, args: anytype) Writer.Error!u8 {
    try err_out.print(NAME ++ ": " ++ text, args);
    try err_out.flush();
    return @backingInt(Exit.failed);
}

fn call_failed(
    client: *const Client,
    err_out: *Writer,
    method: []const u8,
    err: ymir_client.client.Error,
) !u8 {
    switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Remote => {
            try err_out.print(NAME ++ ": {s}: {s}\n", .{ method, client.last_error.message() });
        },
        else => try err_out.print(NAME ++ ": {s}: {t}\n", .{ method, err }),
    }
    try err_out.flush();
    return @backingInt(Exit.failed);
}

/// The reply of the host as one JSON object and a line end.
pub fn write_json(out: *Writer, result: wire.XUsageSummaryResult) Writer.Error!void {
    try std.json.Stringify.value(result, .{ .whitespace = .indent_2 }, out);
    try out.writeByte('\n');
}

/// The reply as text sections: totals, cost by type, cache savings, breakdown rows, provider
/// limits and unlisted models. `now_ms` is the wall clock for the limit resets.
pub fn write_table(
    out: *Writer,
    result: wire.XUsageSummaryResult,
    options: Options,
    now_ms: i64,
) Writer.Error!void {
    var a: [format.TEXT_MAX]u8 = undefined;
    var b: [format.TEXT_MAX]u8 = undefined;
    var c: [format.TEXT_MAX]u8 = undefined;
    try out.print("Usage: scope {t}, window {s}, {s}\n", .{
        options.scope,
        options.window.wire_name(),
        options.provider orelse "all providers",
    });
    const cost = result.cost;
    const totals = result.totals;
    if (totals.records == 0 and result.rows.len == 0) {
        try out.writeAll("\nNo usage recorded in this window.\n");
    } else {
        try out.writeAll("\nTotals\n");
        try out.print("  {s:<14}{s} (reported {s}, estimated {s})\n", .{
            "Cost",
            format.money(&a, cost.total),
            format.money(&b, cost.provider_reported_usd),
            format.money(&c, cost.estimated_usd),
        });
        try out.print("  {s:<14}{s} in {d} calls\n", .{
            "Tokens",
            format.tokens(&a, totals.total_tokens),
            totals.model_calls,
        });
        try out.print("  {s:<14}{d}\n", .{ "Sessions", totals.sessions_count });

        try out.writeAll("\nCost by type\n");
        const parts = [_]struct { []const u8, f64 }{
            .{ "Input", cost.input },
            .{ "Cache read", cost.cache_read },
            .{ "Cache write", cost.cache_write },
            .{ "Output", cost.output },
            .{ "Other", cost.other },
        };
        for (parts) |part| {
            const fraction = if (cost.total > 0) part[1] / cost.total else 0;
            try out.print("  {s:<14}{s:>10}  {s:>4}\n", .{
                part[0],
                format.money(&a, part[1]),
                format.percent(&b, fraction),
            });
        }
        try out.print("\nCache savings   {s}\n", .{format.money(&a, cost.cache_savings)});

        try out.print("\nBreakdown by {t}\n", .{options.group_by});
        try out.print("  {s:<32} {s:<16} {s:>8} {s:>10} {s:>7}\n", .{
            "Name", "Provider", "Tokens", "Cost", "Calls",
        });
        const shown = @min(result.rows.len, ROWS_MAX);
        for (result.rows[0..shown]) |row| {
            const label = if (row.label.len > 0) row.label else row.key;
            try out.print("  {s:<32} {s:<16} {s:>8} {s:>10} {d:>7}\n", .{
                cut(label, LABEL_MAX),
                cut(row.provider, PROVIDER_MAX),
                format.tokens(&a, row.totals.total_tokens),
                format.money(&b, row.cost.total),
                row.totals.model_calls,
            });
        }
        if (result.rows.len > shown) {
            try out.print("  ({d} more rows: use --json)\n", .{result.rows.len - shown});
        }
    }

    try out.writeAll("\nProvider limits\n");
    if (result.limits.len == 0) try out.writeAll("  No provider limits\n");
    for (result.limits) |limit| {
        if (limit.windows.len == 0) {
            const why = limit.failure orelse limit.@"error" orelse limit.state;
            try out.print("  {s:<16} {s}\n", .{ cut(limit.provider, PROVIDER_MAX), why });
        }
        for (limit.windows) |window| {
            try out.print("  {s:<16} {s:<16}", .{
                cut(limit.provider, PROVIDER_MAX),
                cut(if (window.label.len > 0) window.label else window.kind, PROVIDER_MAX),
            });
            if (window.used_fraction) |used| {
                try out.print(" {s} used", .{format.percent(&a, used)});
            }
            if (window.resets_at_ms) |resets| {
                try out.print(", resets in {s}", .{format.duration(&b, resets - now_ms)});
            }
            try out.writeByte('\n');
        }
    }

    if (result.unlisted_models.len > 0) {
        try out.writeAll("\nUnlisted models (no price; the cost leaves them out)\n");
        for (result.unlisted_models) |model| try out.print("  {s}\n", .{model});
    }
}

/// The start of `text` in at most `max` bytes, cut at a character boundary.
fn cut(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var end = max;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

const testing = std.testing;

fn parse_summary(arena: std.mem.Allocator, json: []const u8) !wire.XUsageSummaryResult {
    return std.json.parseFromSliceLeaky(wire.XUsageSummaryResult, arena, json, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
}

const SUMMARY =
    \\{"totals":{"total_tokens":1200000,"model_calls":42,"records":42,"sessions_count":3},
    \\"cost":{"total":2.5,"input":1.0,"cache_read":0.25,"cache_write":0.25,"output":1.0,
    \\"cache_savings":0.75,"provider_reported_usd":2.0,"estimated_usd":0.5},
    \\"rows":[{"key":"m-1","label":"m-1","provider":"prov-a",
    \\"totals":{"total_tokens":900000,"model_calls":30},"cost":{"total":2.0}}],
    \\"providers":["prov-a"],"unlisted_models":["m-3"],
    \\"limits":[{"provider":"prov-a","state":"ok","windows":[{"kind":"session",
    \\"label":"5 h","used_fraction":0.4,"resets_at_ms":7200000}]}]}
;

test "usage cli: the flags parse, and an unknown value is refused" {
    try testing.expect(wanted(&.{"usage"}));
    try testing.expect(wanted(&.{ "--usage", "--json" }));
    try testing.expect(!wanted(&.{"-p"}));
    try testing.expect(!wanted(&.{}));

    const defaults = try parse(&.{});
    try testing.expectEqual(wire.UsageScope.global, defaults.scope);
    try testing.expectEqual(wire.UsageWindow.d30, defaults.window);
    try testing.expectEqual(wire.UsageGroupBy.model, defaults.group_by);
    try testing.expect(!defaults.json);

    const options = try parse(&.{
        "--scope", "project", "--window", "24h", "--provider", "prov-a",
        "--group", "day",     "--json",
    });
    try testing.expectEqual(wire.UsageScope.project, options.scope);
    try testing.expectEqual(wire.UsageWindow.h24, options.window);
    try testing.expectEqualStrings("prov-a", options.provider.?);
    try testing.expectEqual(wire.UsageGroupBy.day, options.group_by);
    try testing.expect(options.json);

    try testing.expectError(error.BadScope, parse(&.{ "--scope", "world" }));
    try testing.expectError(error.BadWindow, parse(&.{ "--window", "1y" }));
    try testing.expectError(error.BadGroup, parse(&.{ "--group", "color" }));
    try testing.expectError(error.MissingValue, parse(&.{"--window"}));
    try testing.expectError(error.EmptyProvider, parse(&.{ "--provider", "" }));
    try testing.expectError(error.UnknownFlag, parse(&.{"--color"}));
}

test "usage cli: the table has totals, types, savings, rows, limits and unlisted models" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const result = try parse_summary(arena_state.allocator(), SUMMARY);
    var buffer: [4096]u8 = undefined;
    var out: Writer = .fixed(&buffer);
    try write_table(&out, result, .{}, 0);
    const text = out.buffered();
    const expected = [_][]const u8{
        "Usage: scope global, window 30d, all providers",
        "Cost          $2.50 (reported $2.00, estimated $0.50)",
        "Tokens        1.2M in 42 calls",
        "Cache read         $0.25   10%",
        "Cache savings   $0.75",
        "Breakdown by model",
        "m-1",
        "prov-a",
        "900K",
        "5 h",
        "40% used, resets in 2 h 0 min",
        "Unlisted models",
        "  m-3\n",
    };
    for (expected) |part| {
        if (std.mem.find(u8, text, part) == null) {
            std.debug.print("missing {s} in:\n{s}\n", .{ part, text });
            return error.TestUnexpectedResult;
        }
    }
}

test "usage cli: an empty summary says so" {
    var buffer: [1024]u8 = undefined;
    var out: Writer = .fixed(&buffer);
    try write_table(&out, .{}, .{ .window = .h24, .provider = "prov-b" }, 0);
    try testing.expectEqualStrings(
        \\Usage: scope global, window 24h, prov-b
        \\
        \\No usage recorded in this window.
        \\
        \\Provider limits
        \\  No provider limits
        \\
    , out.buffered());
}

test "usage cli: the JSON output parses back to the same summary" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const result = try parse_summary(arena, SUMMARY);
    var buffer: [8192]u8 = undefined;
    var out: Writer = .fixed(&buffer);
    try write_json(&out, result);
    const text = out.buffered();
    try testing.expect(std.mem.endsWith(u8, text, "}\n"));
    const back = try parse_summary(arena, text);
    try testing.expectEqual(@as(u64, 1_200_000), back.totals.total_tokens);
    try testing.expectEqual(@as(f64, 2.5), back.cost.total);
    try testing.expectEqualStrings("m-1", back.rows[0].key);
    try testing.expectEqualStrings("m-3", back.unlisted_models[0]);
    try testing.expectEqual(@as(?f64, 0.4), back.limits[0].windows[0].used_fraction);
}
