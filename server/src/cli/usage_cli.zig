//! `ymir-server usage [OPTIONS]`: queries `ymir.db` via `usage_summary` and prints token totals,
//! cost totals, grouped breakdown rows, and provider limits as a table or JSON.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const paths = @import("../platform/paths.zig");
const project = @import("../platform/project.zig");
const runner_mod = @import("../runner/runner.zig");
const clock = @import("../clock.zig");
const store = @import("../store/store.zig");
const ymir_db = @import("../store/ymir_db.zig");
const prices = @import("../spend/prices.zig");
const usage_summary = @import("../spend/usage_summary.zig");
const usage_ledger = @import("../spend/usage_ledger.zig");
const protocol = @import("../wire/protocol.zig");

const USAGE =
    \\usage: ymir-server usage [--window 24h|7d|30d|90d|all]
    \\                         [--group model|day|hour|project|session|provider]
    \\                         [--scope global|project] [--project DIR]
    \\                         [--state DIR] [--json]
    \\
;

const Flag = enum {
    @"--window",
    @"--group",
    @"--scope",
    @"--project",
    @"--state",
    @"--json",
    @"--help",
    @"-h",
};

const WindowArg = enum {
    @"24h",
    @"7d",
    @"30d",
    @"90d",
    all,

    fn to_window(arg: WindowArg) usage_summary.Window {
        return switch (arg) {
            .@"24h" => .h24,
            .@"7d" => .d7,
            .@"30d" => .d30,
            .@"90d" => .d90,
            .all => .all,
        };
    }

    fn label(arg: WindowArg) []const u8 {
        return @tagName(arg);
    }
};

pub const ScopeKind = enum {
    global,
    project,
};

pub const Options = struct {
    window: usage_summary.Window = .d30,
    window_label: []const u8 = "30d",
    group_by: usage_summary.GroupBy = .model,
    scope: ScopeKind = .global,
    project: ?[]const u8 = null,
    state: ?[]const u8 = null,
    json: bool = false,
    help: bool = false,
};

pub const RunError = Allocator.Error || Writer.Error || paths.Error;

/// Parses `ymir-server usage` arguments. Returns `null` after printing diagnostics on usage error.
pub fn parse(args: []const []const u8, err: *Writer) Writer.Error!?Options {
    var options: Options = .{};
    var explicit_scope: ?ScopeKind = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const token = args[i];
        const flag = std.meta.stringToEnum(Flag, token) orelse {
            try err.print("usage: unknown argument '{s}'\n{s}", .{ token, USAGE });
            return null;
        };
        switch (flag) {
            .@"--help", .@"-h" => {
                options.help = true;
                return options;
            },
            .@"--json" => {
                options.json = true;
            },
            .@"--window" => {
                i += 1;
                if (i >= args.len) {
                    try err.print("usage: --window requires a value\n{s}", .{USAGE});
                    return null;
                }
                const parsed = std.meta.stringToEnum(WindowArg, args[i]) orelse {
                    try err.print(
                        "usage: invalid --window '{s}' (expected 24h|7d|30d|90d|all)\n{s}",
                        .{ args[i], USAGE },
                    );
                    return null;
                };
                options.window = parsed.to_window();
                options.window_label = parsed.label();
            },
            .@"--group" => {
                i += 1;
                if (i >= args.len) {
                    try err.print("usage: --group requires a value\n{s}", .{USAGE});
                    return null;
                }
                options.group_by = std.meta.stringToEnum(usage_summary.GroupBy, args[i]) orelse {
                    try err.print(
                        "usage: invalid --group '{s}' " ++
                            "(expected model|day|hour|project|session|provider)\n{s}",
                        .{ args[i], USAGE },
                    );
                    return null;
                };
            },
            .@"--scope" => {
                i += 1;
                if (i >= args.len) {
                    try err.print("usage: --scope requires a value\n{s}", .{USAGE});
                    return null;
                }
                const parsed_scope = std.meta.stringToEnum(ScopeKind, args[i]) orelse {
                    try err.print(
                        "usage: invalid --scope '{s}' (expected global|project)\n{s}",
                        .{ args[i], USAGE },
                    );
                    return null;
                };
                explicit_scope = parsed_scope;
                options.scope = parsed_scope;
            },
            .@"--project" => {
                i += 1;
                if (i >= args.len or args[i].len == 0) {
                    try err.print("usage: --project requires a directory\n{s}", .{USAGE});
                    return null;
                }
                options.project = args[i];
            },
            .@"--state" => {
                i += 1;
                if (i >= args.len or args[i].len == 0) {
                    try err.print("usage: --state requires a directory\n{s}", .{USAGE});
                    return null;
                }
                options.state = args[i];
            },
        }
    }
    if (options.project != null) {
        if (explicit_scope) |scope| {
            if (scope == .global) {
                try err.print(
                    "usage: --project cannot be combined with --scope global\n{s}",
                    .{USAGE},
                );
                return null;
            }
        } else {
            options.scope = .project;
        }
    }
    return options;
}

/// Exit 0 on success, 1 on runtime/storage error, 2 on usage error.
pub fn run(
    init: std.process.Init,
    args: []const []const u8,
    out: *Writer,
    err: *Writer,
) RunError!u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const options = (try parse(args, err)) orelse return 2;
    if (options.help) {
        try out.writeAll(USAGE);
        return 0;
    }
    const current = paths.real_path(arena, io, ".") catch {
        try err.writeAll("usage: cannot resolve current directory\n");
        return 1;
    };
    const folders = try paths.native_folders(arena, init.environ_map);
    const layout = try paths.state_layout(
        arena,
        .native,
        folders,
        paths.state_override(options.state, init.environ_map),
        current,
    );
    const project_dir: []const u8 = if (options.project) |dir|
        paths.real_path(arena, io, dir) catch |failure| {
            try err.print("usage: cannot resolve project directory {s}: {t}\n", .{ dir, failure });
            return 1;
        }
    else
        current;
    var sys_clock = clock.SystemClock.init(io);
    const now_ms = sys_clock.clock().wall_ms();
    return execute(arena, io, &layout, project_dir, options, now_ms, &.{}, out, err);
}
fn resolve_project_scope(
    arena: Allocator,
    io: std.Io,
    project_dir: []const u8,
) Allocator.Error![]const u8 {
    if (project.resolve(arena, io, project_dir, false)) |resolved| {
        var owned = resolved;
        defer owned.deinit(arena);
        return arena.dupe(u8, &owned.id);
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return runner_mod.read_project_id_or_root(arena, io, project_dir),
    }
}

pub fn execute(
    arena: Allocator,
    io: std.Io,
    layout: *const paths.StateLayout,
    project_dir: []const u8,
    options: Options,
    now_ms: i64,
    provider_limits: []const protocol.XUsageLimit,
    out: *Writer,
    err: *Writer,
) (Allocator.Error || Writer.Error)!u8 {
    var refusal: store.Refusal = .{};
    var db = ymir_db.open(io, arena, .native, layout, &refusal) catch |failure| {
        try err.print("usage: cannot open ymir.db: {t}\n", .{failure});
        return 1;
    };
    defer db.close();

    var db_pricer = prices.DbPricer{ .db = db, .gpa = arena };
    const scope: usage_summary.Scope = switch (options.scope) {
        .global => .global,
        .project => .{ .project = try resolve_project_scope(arena, io, project_dir) },
    };
    const summary = usage_summary.summarize(db, arena, db_pricer.pricer(), .{
        .scope = scope,
        .window = options.window,
        .now_ms = now_ms,
        .group_by = options.group_by,
    }) catch |failure| {
        try err.print("usage: failed to summarize usage: {t}\n", .{failure});
        return 1;
    };

    if (options.json) {
        try format_json(arena, summary, provider_limits, out);
    } else {
        try format_table(summary, provider_limits, options, out);
    }
    return 0;
}

/// Formats `summary` and `provider_limits` as a compact JSON object extending
/// `usage_summary.encode_json` with a top-level `provider_limits` array.
pub fn format_json(
    arena: Allocator,
    summary: usage_summary.Summary,
    provider_limits: []const protocol.XUsageLimit,
    out: *Writer,
) (Allocator.Error || Writer.Error)!void {
    var buf: std.Io.Writer.Allocating = .init(arena);
    defer buf.deinit();
    try usage_summary.encode_json(summary, &buf.writer);
    const base = buf.written();
    if (base.len >= 2 and base[base.len - 1] == '}') {
        try out.writeAll(base[0 .. base.len - 1]);
        try out.writeAll(",\"provider_limits\":");
        try write_limits_json(provider_limits, out);
        try out.writeAll("}\n");
    } else {
        try out.writeAll(base);
        try out.writeByte('\n');
    }
}

fn write_limits_json(limits: []const protocol.XUsageLimit, out: *Writer) Writer.Error!void {
    try out.writeByte('[');
    for (limits, 0..) |limit, i| {
        if (i > 0) try out.writeByte(',');
        try out.writeAll("{\"provider\":");
        try write_json_str(out, limit.provider);
        try out.writeAll(",\"state\":");
        try write_json_str(out, limit.state);
        if (limit.updated_at_ms) |ts| {
            try out.print(",\"updated_at_ms\":{d}", .{ts});
        }
        try out.writeAll(",\"windows\":[");
        for (limit.windows, 0..) |win, wi| {
            if (wi > 0) try out.writeByte(',');
            try out.writeAll("{\"kind\":");
            try write_json_str(out, win.kind);
            try out.writeAll(",\"label\":");
            try write_json_str(out, win.label);
            if (win.used_fraction) |frac| {
                try out.print(",\"used_fraction\":{d:.4}", .{frac});
            }
            if (win.resets_at_ms) |ts| {
                try out.print(",\"resets_at_ms\":{d}", .{ts});
            }
            if (win.period_ms) |ms| {
                try out.print(",\"period_ms\":{d}", .{ms});
            }
            if (win.amount) |amt| {
                try out.print(",\"amount\":{d:.4}", .{amt});
            }
            if (win.unit) |u| {
                try out.writeAll(",\"unit\":");
                try write_json_str(out, u);
            }
            try out.writeByte('}');
        }
        try out.writeByte(']');
        if (limit.@"error") |e| {
            try out.writeAll(",\"error\":");
            try write_json_str(out, e);
        }
        if (limit.failure) |f| {
            try out.writeAll(",\"failure\":");
            try write_json_str(out, f);
        }
        try out.writeByte('}');
    }
    try out.writeByte(']');
}

fn write_json_str(out: *Writer, text: []const u8) Writer.Error!void {
    try out.writeByte('"');
    for (text) |c| switch (c) {
        '"' => try out.writeAll("\\\""),
        '\\' => try out.writeAll("\\\\"),
        '\n' => try out.writeAll("\\n"),
        '\r' => try out.writeAll("\\r"),
        '\t' => try out.writeAll("\\t"),
        0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f => try out.print("\\u{x:0>4}", .{c}),
        else => try out.writeByte(c),
    };
    try out.writeByte('"');
}

/// Formats `summary` and `provider_limits` as a concise human-readable table.
pub fn format_table(
    summary: usage_summary.Summary,
    provider_limits: []const protocol.XUsageLimit,
    options: Options,
    out: *Writer,
) Writer.Error!void {
    try out.print(
        "Usage ({s}, scope={s}, group={s})\n",
        .{ options.window_label, @tagName(options.scope), @tagName(options.group_by) },
    );
    try out.print(
        "Tokens: total={d} input={d} output={d} cache_read={d} cache_write={d} reasoning={d}\n",
        .{
            summary.totals.total_tokens,
            summary.totals.input_tokens,
            summary.totals.output_tokens,
            summary.totals.cache_read_tokens,
            summary.totals.cache_write_tokens,
            summary.totals.reasoning_tokens,
        },
    );
    try out.print(
        "Cost:   total=${d:.4} (input=${d:.4} output=${d:.4} " ++
            "cache_read=${d:.4} cache_write=${d:.4} other=${d:.4} saved=${d:.4})\n",
        .{
            summary.cost.total,
            summary.cost.input,
            summary.cost.output,
            summary.cost.cache_read,
            summary.cost.cache_write,
            summary.cost.other,
            summary.cost.cache_savings,
        },
    );
    try out.print(
        "Counts: records={d} calls={d} sessions={d} projects={d}\n",
        .{
            summary.totals.records,
            summary.totals.model_calls,
            summary.totals.sessions_count,
            summary.totals.projects_count,
        },
    );

    if (summary.rows.len > 0) {
        try out.writeAll("\nBreakdown:\n");
        try out.print("{s:<32} {s:>12} {s:>10} {s:>8} {s:>8}\n", .{
            @tagName(options.group_by),
            "tokens",
            "cost_usd",
            "records",
            "sessions",
        });
        for (summary.rows) |row| {
            const name = if (row.label.len > 0) row.label else row.key;
            try out.print("{s:<32} {d:>12} {d:>10.4} {d:>8} {d:>8}\n", .{
                name,
                row.totals.total_tokens,
                row.cost.total,
                row.records,
                row.sessions_count,
            });
        }
    } else {
        try out.writeAll("\nBreakdown: (no usage records)\n");
    }

    if (provider_limits.len > 0) {
        try out.writeAll("\nProvider limits:\n");
        for (provider_limits) |limit| {
            try out.print("  {s} ({s})", .{ limit.provider, limit.state });
            for (limit.windows) |win| {
                if (win.used_fraction) |frac| {
                    try out.print("  {s}={d:.1}%", .{ win.label, frac * 100.0 });
                } else if (win.amount) |amt| {
                    try out.print("  {s}={d:.2}{s}", .{ win.label, amt, win.unit orelse "" });
                }
            }
            if (limit.@"error") |e| try out.print("  error={s}", .{e});
            try out.writeByte('\n');
        }
    }
}

const testing = std.testing;

test "usage_cli: parse accepts defaults, all valid flags, and rejects invalid arguments" {
    var err_buf: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err_buf.deinit();

    const defaults = (try parse(&.{}, &err_buf.writer)).?;
    try testing.expectEqual(usage_summary.Window.d30, defaults.window);
    try testing.expectEqual(usage_summary.GroupBy.model, defaults.group_by);
    try testing.expectEqual(ScopeKind.global, defaults.scope);
    try testing.expect(!defaults.json);
    try testing.expectEqual(@as(?[]const u8, null), defaults.project);
    try testing.expectEqual(@as(?[]const u8, null), defaults.state);

    const parsed = (try parse(&.{
        "--window",  "7d",
        "--group",   "provider",
        "--scope",   "project",
        "--project", "/tmp/proj",
        "--state",   "/tmp/state",
        "--json",
    }, &err_buf.writer)).?;
    try testing.expectEqual(usage_summary.Window.d7, parsed.window);
    try testing.expectEqualStrings("7d", parsed.window_label);
    try testing.expectEqual(usage_summary.GroupBy.provider, parsed.group_by);
    try testing.expectEqual(ScopeKind.project, parsed.scope);
    try testing.expectEqualStrings("/tmp/proj", parsed.project.?);
    try testing.expectEqualStrings("/tmp/state", parsed.state.?);
    try testing.expect(parsed.json);

    try testing.expectEqual(
        @as(?Options, null),
        try parse(&.{ "--window", "99d" }, &err_buf.writer),
    );
    try testing.expectEqual(
        @as(?Options, null),
        try parse(&.{ "--group", "unknown" }, &err_buf.writer),
    );
    try testing.expectEqual(
        @as(?Options, null),
        try parse(&.{ "--scope", "session" }, &err_buf.writer),
    );
    try testing.expectEqual(@as(?Options, null), try parse(&.{"--bogus"}, &err_buf.writer));
    try testing.expectEqual(@as(?Options, null), try parse(&.{"--window"}, &err_buf.writer));

    const implied_project = (try parse(&.{ "--project", "/tmp/proj" }, &err_buf.writer)).?;
    try testing.expectEqual(ScopeKind.project, implied_project.scope);
    try testing.expectEqualStrings("/tmp/proj", implied_project.project.?);

    try testing.expectEqual(
        @as(?Options, null),
        try parse(&.{ "--project", "/tmp/proj", "--scope", "global" }, &err_buf.writer),
    );
    try testing.expectEqual(
        @as(?Options, null),
        try parse(&.{ "--scope", "global", "--project", "/tmp/proj" }, &err_buf.writer),
    );
}

test "usage_cli: format_table and format_json render summary rows and provider limits" {
    var rows = [_]usage_summary.BreakdownRow{.{
        .key = "claude-opus-5-6",
        .label = "claude-opus-5-6",
        .provider = "anthropic",
        .totals = .{
            .input_tokens = 1000,
            .output_tokens = 500,
            .total_tokens = 1500,
            .records = 2,
        },
        .cost = .{ .total = 0.0525, .input = 0.015, .output = 0.0375 },
        .records = 2,
        .sessions_count = 1,
    }};
    const summary: usage_summary.Summary = .{
        .totals = .{
            .input_tokens = 1000,
            .output_tokens = 500,
            .total_tokens = 1500,
            .model_calls = 2,
            .records = 2,
            .sessions_count = 1,
            .projects_count = 1,
        },
        .cost = .{ .total = 0.0525, .input = 0.015, .output = 0.0375 },
        .rows = &rows,
    };
    const windows = [_]protocol.XUsageLimitWindow{.{
        .kind = "session",
        .label = "5h",
        .used_fraction = 0.42,
    }};
    const limits = [_]protocol.XUsageLimit{.{
        .provider = "anthropic",
        .state = "live",
        .windows = &windows,
    }};

    var table_buf: std.Io.Writer.Allocating = .init(testing.allocator);
    defer table_buf.deinit();
    try format_table(summary, &limits, .{}, &table_buf.writer);
    const table = table_buf.written();
    try testing.expect(std.mem.find(u8, table, "Usage (30d, scope=global, group=model)") != null);
    try testing.expect(std.mem.find(u8, table, "claude-opus-5-6") != null);
    try testing.expect(std.mem.find(u8, table, "0.0525") != null);
    try testing.expect(std.mem.find(u8, table, "Provider limits:") != null);
    try testing.expect(std.mem.find(u8, table, "5h=42.0%") != null);

    var json_buf: std.Io.Writer.Allocating = .init(testing.allocator);
    defer json_buf.deinit();
    try format_json(testing.allocator, summary, &limits, &json_buf.writer);
    const parsed = try std.json.parseFromSlice(
        std.json.Value,
        testing.allocator,
        json_buf.written(),
        .{},
    );
    defer parsed.deinit();
    const totals_obj = parsed.value.object.get("totals").?.object;
    try testing.expectEqual(@as(i64, 1500), totals_obj.get("total_tokens").?.integer);
    const lims = parsed.value.object.get("provider_limits").?.array.items;
    try testing.expectEqual(@as(usize, 1), lims.len);
    try testing.expectEqualStrings("anthropic", lims[0].object.get("provider").?.string);
}

test "usage_cli: execute reads usage_ledger from ymir.db" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const state_root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const settings_file = try paths.join(arena, .native, &.{ state_root, "settings.json" });
    const layout: paths.StateLayout = .{ .root = state_root, .settings_file = settings_file };

    var refusal: store.Refusal = .{};
    var db = try ymir_db.open(io, arena, .native, &layout, &refusal);
    try prices.put_manual(db, arena, .{
        .provider = "anthropic",
        .model = "claude-sonnet-5-6",
        .kind = .manual,
        .source_url = "",
        .fetched_at = 0,
        .snapshot = "{\"rates\":{\"input\":3,\"output\":15}}",
    });
    const now_ms: i64 = 1_750_000_000_000;
    _ = try usage_ledger.record(db, .{
        .dedupe_key = "cli-test-1",
        .ts_ms = now_ms - 1_000,
        .project_id = "/work/demo",
        .project_path = "/work/demo",
        .session_id = "s-1",
        .root_session_id = "s-1",
        .provider = "anthropic",
        .model = "claude-sonnet-5-6",
        .tokens = .{ .input = 1_000_000, .output = 100_000 },
        .model_calls = 1,
    });
    db.close();

    var out_buf: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out_buf.deinit();
    var err_buf: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err_buf.deinit();
    const code = try execute(
        arena,
        io,
        &layout,
        "/work/demo",
        .{ .window = .d7, .window_label = "7d", .scope = .project, .json = true },
        now_ms,
        &.{},
        &out_buf.writer,
        &err_buf.writer,
    );
    try testing.expectEqual(@as(u8, 0), code);
    try testing.expectEqualStrings("", err_buf.written());
    const parsed = try std.json.parseFromSlice(
        std.json.Value,
        testing.allocator,
        out_buf.written(),
        .{},
    );
    defer parsed.deinit();
    const totals_obj = parsed.value.object.get("totals").?.object;
    try testing.expectEqual(@as(i64, 1_100_000), totals_obj.get("total_tokens").?.integer);
    const cost_obj = parsed.value.object.get("cost").?.object;
    try testing.expectApproxEqAbs(@as(f64, 4.5), cost_obj.get("total").?.float, 1e-6);
}
test "usage_cli: project scope resolves project.json id distinct from directory path" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const base_dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const state_root = try paths.join(arena, .native, &.{ base_dir, "state" });
    const repo_dir = try paths.join(arena, .native, &.{ base_dir, "repo" });
    try std.Io.Dir.cwd().createDirPath(io, state_root);
    try std.Io.Dir.cwd().createDirPath(io, repo_dir);
    const proj_id_arr = try project.ensure_id(arena, io, repo_dir);
    const proj_id: []const u8 = &proj_id_arr;
    try testing.expect(!std.mem.eql(u8, proj_id, repo_dir));

    const settings_file = try paths.join(arena, .native, &.{ state_root, "settings.json" });
    const layout: paths.StateLayout = .{ .root = state_root, .settings_file = settings_file };
    var refusal: store.Refusal = .{};
    var db = try ymir_db.open(io, arena, .native, &layout, &refusal);
    try prices.put_manual(db, arena, .{
        .provider = "anthropic",
        .model = "claude-sonnet-5-6",
        .kind = .manual,
        .source_url = "",
        .fetched_at = 0,
        .snapshot = "{\"rates\":{\"input\":3,\"output\":15}}",
    });
    const now_ms: i64 = 1_750_000_000_000;
    _ = try usage_ledger.record(db, .{
        .dedupe_key = "cli-proj-id-1",
        .ts_ms = now_ms - 1_000,
        .project_id = proj_id,
        .project_path = repo_dir,
        .session_id = "s_id",
        .root_session_id = "s_id",
        .provider = "anthropic",
        .model = "claude-sonnet-5-6",
        .tokens = .{ .input = 200_000, .output = 100_000 },
        .model_calls = 1,
    });
    db.close();

    var out_buf: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out_buf.deinit();
    var err_buf: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err_buf.deinit();
    const code = try execute(
        arena,
        io,
        &layout,
        repo_dir,
        .{ .window = .d7, .window_label = "7d", .scope = .project, .json = true },
        now_ms,
        &.{},
        &out_buf.writer,
        &err_buf.writer,
    );
    try testing.expectEqual(@as(u8, 0), code);
    try testing.expectEqualStrings("", err_buf.written());
    const parsed = try std.json.parseFromSlice(
        std.json.Value,
        testing.allocator,
        out_buf.written(),
        .{},
    );
    defer parsed.deinit();
    const totals_obj = parsed.value.object.get("totals").?.object;
    try testing.expectEqual(@as(i64, 300_000), totals_obj.get("total_tokens").?.integer);
}
