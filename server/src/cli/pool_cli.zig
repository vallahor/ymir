//! `ymir-server pool [--state DIR] <action> ...`: CLI management for the shared
//! multi-key / multi-subscription `CredentialPool`, failover rules, and `SafetyCap`
//! stored in `<state>/global.db`. Never prints raw secrets.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const paths = @import("../platform/paths.zig");
const credential_pool = @import("../providers/credential_pool.zig");
const thinking = @import("../agent/thinking.zig");
const env_file = @import("../runner/env_file.zig");

const CredentialPool = credential_pool.CredentialPool;

const USAGE =
    \\usage: ymir-server pool [--state DIR] list
    \\       ymir-server pool [--state DIR] add-slot --id ID --provider P
    \\           --kind api_key|oauth_token|cli_account --secret VAL [--batch B] [--priority N]
    \\       ymir-server pool [--state DIR] remove-slot --id ID
    \\       ymir-server pool [--state DIR] clear-auth (--id ID | --provider P)
    \\       ymir-server pool [--state DIR] add-failover --scope slot|batch|model_effort
    \\           --key K --priority N --provider P --model M --effort E [--batch B]
    \\       ymir-server pool [--state DIR] remove-failover --scope slot|batch|model_effort
    \\           --key K --priority N
    \\       ymir-server pool [--state DIR] set-cap [--max-effort low|medium|high|xhigh]
    \\           [--allow-provider-escalation 0|1] [--allow-cross-tier 0|1]
    \\       ymir-server pool [--state DIR] import-env
    \\
;

pub const Subcommand = enum {
    list,
    @"add-slot",
    @"remove-slot",
    @"clear-auth",
    @"add-failover",
    @"remove-failover",
    @"set-cap",
    @"import-env",
};

const Flag = enum {
    @"--state",
    @"--id",
    @"--provider",
    @"--kind",
    @"--secret",
    @"--batch",
    @"--priority",
    @"--scope",
    @"--key",
    @"--model",
    @"--effort",
    @"--max-effort",
    @"--allow-provider-escalation",
    @"--allow-cross-tier",
};

const KindArg = enum {
    api_key,
    oauth_token,
    cli_account,

    fn to_slot_kind(k: KindArg) credential_pool.SlotKind {
        return switch (k) {
            .api_key => .api_key,
            .oauth_token => .oauth_sub,
            .cli_account => .cli_profile,
        };
    }
};

const CapEffortArg = enum {
    low,
    medium,
    high,
    xhigh,

    fn to_level(e: CapEffortArg) thinking.Level {
        return switch (e) {
            .low => .low,
            .medium => .medium,
            .high => .high,
            .xhigh => .xhigh,
        };
    }
};

const BoolArg = enum {
    @"0",
    @"1",

    fn to_bool(b: BoolArg) bool {
        return switch (b) {
            .@"0" => false,
            .@"1" => true,
        };
    }
};

pub const Options = struct {
    subcommand: Subcommand,
    state: ?[]const u8 = null,
    id: ?[]const u8 = null,
    provider: ?[]const u8 = null,
    kind: ?credential_pool.SlotKind = null,
    secret: ?[]const u8 = null,
    batch: []const u8 = "",
    priority: ?i32 = null,
    scope: ?credential_pool.FailoverScopeKind = null,
    key: ?[]const u8 = null,
    model: ?[]const u8 = null,
    effort: ?thinking.Level = null,
    max_effort: ?thinking.Level = null,
    allow_provider_escalation: ?bool = null,
    allow_cross_tier: ?bool = null,
};

pub const ParseError = Writer.Error;
pub const RunError = Allocator.Error || Writer.Error || paths.Error;

fn usage_err(err: *Writer, msg: []const u8) ParseError!?Options {
    try err.print("pool: {s}\n", .{msg});
    try err.writeAll(USAGE);
    return null;
}

pub fn parse(args: []const []const u8, err: *Writer) ParseError!?Options {
    var subcommand: ?Subcommand = null;
    var state: ?[]const u8 = null;
    var id: ?[]const u8 = null;
    var provider: ?[]const u8 = null;
    var kind: ?credential_pool.SlotKind = null;
    var secret: ?[]const u8 = null;
    var batch: []const u8 = "";
    var priority: ?i32 = null;
    var scope: ?credential_pool.FailoverScopeKind = null;
    var key: ?[]const u8 = null;
    var model: ?[]const u8 = null;
    var effort: ?thinking.Level = null;
    var max_effort: ?thinking.Level = null;
    var allow_provider_escalation: ?bool = null;
    var allow_cross_tier: ?bool = null;

    var at: usize = 0;
    while (at < args.len) : (at += 1) {
        const arg = args[at];
        if (std.meta.stringToEnum(Flag, arg)) |flag| {
            if (at + 1 == args.len) return usage_err(err, "a flag requires a value");
            at += 1;
            const val = args[at];
            switch (flag) {
                .@"--state" => state = val,
                .@"--id" => id = val,
                .@"--provider" => provider = val,
                .@"--kind" => {
                    const parsed = std.meta.stringToEnum(KindArg, val) orelse
                        return usage_err(
                            err,
                            "invalid --kind (use api_key|oauth_token|cli_account)",
                        );
                    kind = parsed.to_slot_kind();
                },
                .@"--secret" => secret = val,
                .@"--batch" => batch = val,
                .@"--priority" => {
                    priority = std.fmt.parseInt(i32, val, 10) catch
                        return usage_err(err, "invalid --priority integer");
                },
                .@"--scope" => {
                    scope = credential_pool.FailoverScopeKind.parse(val) orelse
                        return usage_err(err, "invalid --scope (use slot|batch|model_effort)");
                },
                .@"--key" => key = val,
                .@"--model" => model = val,
                .@"--effort" => {
                    effort = std.meta.stringToEnum(thinking.Level, val) orelse
                        return usage_err(err, "invalid --effort");
                },
                .@"--max-effort" => {
                    const parsed = std.meta.stringToEnum(CapEffortArg, val) orelse
                        return usage_err(err, "invalid --max-effort (use low|medium|high|xhigh)");
                    max_effort = parsed.to_level();
                },
                .@"--allow-provider-escalation" => {
                    const parsed = std.meta.stringToEnum(BoolArg, val) orelse
                        return usage_err(err, "invalid --allow-provider-escalation (use 0|1)");
                    allow_provider_escalation = parsed.to_bool();
                },
                .@"--allow-cross-tier" => {
                    const parsed = std.meta.stringToEnum(BoolArg, val) orelse
                        return usage_err(err, "invalid --allow-cross-tier (use 0|1)");
                    allow_cross_tier = parsed.to_bool();
                },
            }
            continue;
        }
        if (subcommand == null) {
            subcommand = std.meta.stringToEnum(Subcommand, arg) orelse
                return usage_err(err, "unknown subcommand");
            continue;
        }
        return usage_err(err, "unexpected argument");
    }

    const sub = subcommand orelse return usage_err(err, "missing subcommand");
    switch (sub) {
        .list, .@"import-env" => {},
        .@"add-slot" => {
            if (id == null or provider == null or kind == null or secret == null) {
                return usage_err(
                    err,
                    "add-slot requires --id, --provider, --kind, and --secret",
                );
            }
        },
        .@"remove-slot" => {
            if (id == null) return usage_err(err, "remove-slot requires --id");
        },
        .@"clear-auth" => {
            if ((id == null) == (provider == null)) {
                return usage_err(err, "clear-auth requires exactly one of --id or --provider");
            }
        },
        .@"add-failover" => {
            if (scope == null or key == null or priority == null or
                provider == null or model == null or effort == null)
            {
                return usage_err(
                    err,
                    "add-failover requires --scope, --key, --priority, --provider, " ++
                        "--model, and --effort",
                );
            }
        },
        .@"remove-failover" => {
            if (scope == null or key == null or priority == null) {
                return usage_err(err, "remove-failover requires --scope, --key, and --priority");
            }
        },
        .@"set-cap" => {
            if (max_effort == null and allow_provider_escalation == null and
                allow_cross_tier == null)
            {
                return usage_err(err, "set-cap requires at least one safety cap flag");
            }
        },
    }

    return .{
        .subcommand = sub,
        .state = state,
        .id = id,
        .provider = provider,
        .kind = kind,
        .secret = secret,
        .batch = batch,
        .priority = priority,
        .scope = scope,
        .key = key,
        .model = model,
        .effort = effort,
        .max_effort = max_effort,
        .allow_provider_escalation = allow_provider_escalation,
        .allow_cross_tier = allow_cross_tier,
    };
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
    const current = paths.real_path(arena, io, ".") catch {
        try err.writeAll("pool: cannot resolve current directory\n");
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
    return execute(arena, io, layout.root, init.environ_map, options, out, err);
}

pub fn execute(
    arena: Allocator,
    io: std.Io,
    state_root: []const u8,
    environ: *const std.process.Environ.Map,
    options: Options,
    out: *Writer,
    err: *Writer,
) (Allocator.Error || Writer.Error)!u8 {
    if (options.subcommand == .@"add-slot" and options.secret.?.len == 0) {
        try err.writeAll("pool: the secret is empty\n");
        return 1;
    }
    std.Io.Dir.cwd().createDirPath(io, state_root) catch {
        try err.print("pool: cannot create state directory {s}\n", .{state_root});
        return 1;
    };
    const db_path = try credential_pool.pool_path(arena, state_root);
    var pool = CredentialPool.open(db_path) catch {
        try err.print("pool: cannot open {s}\n", .{db_path});
        return 1;
    };
    defer pool.deinit();

    switch (options.subcommand) {
        .list => {
            const summaries = pool.list_slot_summaries(arena) catch |e|
                return report_pool_error(err, e);
            const rules = pool.list_failover_rules(arena) catch |e|
                return report_pool_error(err, e);
            const cap = pool.load_safety_cap() catch |e| return report_pool_error(err, e);

            try out.print("Slots ({d}):\n", .{summaries.len});
            if (summaries.len == 0) {
                try out.writeAll("  (none)\n");
            } else {
                for (summaries) |s| {
                    const kind_label = kind_display_name(s.kind);
                    const status = if (s.auth_failed)
                        "auth_required"
                    else if (s.cooldown_until_ms > 0)
                        "cooldown"
                    else
                        "ready";
                    try out.print(
                        "  {s}  provider={s}  kind={s}  batch={s}  prio={d}  " ++
                            "hint={s}  status={s}  leases={d}\n",
                        .{
                            s.id,
                            s.provider,
                            kind_label,
                            if (s.batch.len > 0) s.batch else "-",
                            s.priority,
                            s.credential_hint,
                            status,
                            s.active_leases,
                        },
                    );
                }
            }

            try out.print("Failover rules ({d}):\n", .{rules.len});
            if (rules.len == 0) {
                try out.writeAll("  (none)\n");
            } else {
                for (rules) |r| {
                    try out.print(
                        "  {s}:{s} [{d}] -> {s}/{s} ({s}) batch={s}\n",
                        .{
                            r.scope_kind.name(),
                            r.scope_key,
                            r.priority,
                            r.provider,
                            r.model,
                            @tagName(r.effort),
                            if (r.batch.len > 0) r.batch else "-",
                        },
                    );
                }
            }

            try out.print(
                "Safety cap: max_effort={s} allow_provider_escalation={d} " ++
                    "allow_cross_tier_model_escalation={d}\n",
                .{
                    @tagName(cap.max_effort),
                    @intFromBool(cap.allow_provider_escalation),
                    @intFromBool(cap.allow_cross_tier_model_escalation),
                },
            );
            return 0;
        },
        .@"add-slot" => {
            pool.upsert_slot(.{
                .id = options.id.?,
                .provider = options.provider.?,
                .kind = options.kind.?,
                .batch = options.batch,
                .secret_ref = options.secret.?,
                .priority = options.priority orelse 0,
            }) catch |e| return report_pool_error(err, e);
            try out.print("added slot {s}\n", .{options.id.?});
            return 0;
        },
        .@"remove-slot" => {
            const removed = pool.remove_slot_checked(options.id.?) catch |e|
                return report_pool_error(err, e);
            if (removed) {
                try out.print("removed slot {s}\n", .{options.id.?});
            } else {
                try out.print("slot not found: {s}\n", .{options.id.?});
            }
            return 0;
        },
        .@"clear-auth" => {
            if (options.id) |slot_id| {
                pool.clear_auth_failed(slot_id) catch |e| return report_pool_error(err, e);
                try out.print("cleared auth failure for slot {s}\n", .{slot_id});
            } else if (options.provider) |prov| {
                pool.clear_provider_auth_failed(prov) catch |e|
                    return report_pool_error(err, e);
                try out.print("cleared auth failure for provider {s}\n", .{prov});
            }
            return 0;
        },
        .@"add-failover" => {
            pool.upsert_failover_rule(
                options.scope.?,
                options.key.?,
                options.priority.?,
                .{
                    .provider = options.provider.?,
                    .model = options.model.?,
                    .effort = options.effort.?,
                    .batch = options.batch,
                },
            ) catch |e| return report_pool_error(err, e);
            try out.print(
                "saved failover rule {s}:{s} priority={d}\n",
                .{ options.scope.?.name(), options.key.?, options.priority.? },
            );
            return 0;
        },
        .@"remove-failover" => {
            const removed = pool.remove_failover(
                options.scope.?,
                options.key.?,
                options.priority.?,
            ) catch |e| return report_pool_error(err, e);
            if (removed) {
                try out.print(
                    "removed failover rule {s}:{s} priority={d}\n",
                    .{ options.scope.?.name(), options.key.?, options.priority.? },
                );
            } else {
                try out.writeAll("failover rule not found\n");
            }
            return 0;
        },
        .@"set-cap" => {
            var cap = pool.load_safety_cap() catch |e| return report_pool_error(err, e);
            if (options.max_effort) |e| cap.max_effort = e;
            if (options.allow_provider_escalation) |v| cap.allow_provider_escalation = v;
            if (options.allow_cross_tier) |v| cap.allow_cross_tier_model_escalation = v;
            pool.save_safety_cap(cap) catch |e| return report_pool_error(err, e);
            try out.print(
                "safety cap saved: max_effort={s} allow_provider_escalation={d} " ++
                    "allow_cross_tier_model_escalation={d}\n",
                .{
                    @tagName(cap.max_effort),
                    @intFromBool(cap.allow_provider_escalation),
                    @intFromBool(cap.allow_cross_tier_model_escalation),
                },
            );
            return 0;
        },
        .@"import-env" => {
            var merged: std.process.Environ.Map = .init(arena);
            const env_path = try env_file.file_path(
                arena,
                environ.get(env_file.PATH_ENV),
                environ.get("HOME"),
            );
            if (std.Io.Dir.cwd().readFileAlloc(
                io,
                env_path,
                arena,
                .limited(env_file.FILE_BYTES_MAX + 1),
            )) |data| {
                if (data.len <= env_file.FILE_BYTES_MAX) {
                    var parsed = try env_file.parse(arena, data);
                    var it = parsed.iterator();
                    while (it.next()) |entry| {
                        try merged.put(entry.key_ptr.*, entry.value_ptr.*);
                    }
                }
            } else |read_err| switch (read_err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            }
            var env_it = environ.iterator();
            while (env_it.next()) |entry| {
                try merged.put(entry.key_ptr.*, entry.value_ptr.*);
            }
            const count = pool.import_from_env(&merged) catch |e|
                return report_pool_error(err, e);
            try out.print("imported {d} key(s) from environment\n", .{count});
            return 0;
        },
    }
}

fn kind_display_name(kind: credential_pool.SlotKind) []const u8 {
    return switch (kind) {
        .api_key => "api_key",
        .oauth_sub => "oauth_token",
        .cli_profile => "cli_account",
    };
}

fn report_pool_error(err: *Writer, e: credential_pool.Error) Writer.Error!u8 {
    try err.print("pool: {s}\n", .{@errorName(e)});
    return 1;
}

const testing = std.testing;

test "pool_cli: parse and execute full lifecycle without exposing raw secrets" {
    // no reference test: new ymir-server pool CLI subcommand
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const state_root = try tmp.dir.realPathFileAlloc(io, ".", arena);

    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    try env_map.put("OPENAI_API_KEY", "sk-oai-cli-secret-5555");

    var out: std.Io.Writer.Allocating = .init(arena);
    var err_w: std.Io.Writer.Allocating = .init(arena);

    // Invalid subcommand returns null from parse.
    try testing.expectEqual(@as(?Options, null), try parse(&.{"bogus"}, &err_w.writer));

    // add-slot
    const add_opts = (try parse(&.{
        "add-slot",
        "--id",
        "ant-cli-1",
        "--provider",
        "anthropic",
        "--kind",
        "api_key",
        "--secret",
        "sk-ant-never-print-this-8888",
        "--batch",
        "impl-medium",
        "--priority",
        "2",
    }, &err_w.writer)).?;
    try testing.expectEqual(
        @as(u8, 0),
        try execute(arena, io, state_root, &env_map, add_opts, &out.writer, &err_w.writer),
    );

    var empty_secret = add_opts;
    empty_secret.secret = "";
    var refusal: std.Io.Writer.Allocating = .init(arena);
    try testing.expectEqual(1, try execute(
        arena,
        io,
        state_root,
        &env_map,
        empty_secret,
        &out.writer,
        &refusal.writer,
    ));
    try testing.expectEqualStrings("pool: the secret is empty\n", refusal.written());

    // add-failover
    const fo_opts = (try parse(&.{
        "add-failover",
        "--scope",
        "batch",
        "--key",
        "impl-medium",
        "--priority",
        "0",
        "--provider",
        "openai",
        "--model",
        "gpt-5",
        "--effort",
        "medium",
        "--batch",
        "backup",
    }, &err_w.writer)).?;
    try testing.expectEqual(
        @as(u8, 0),
        try execute(arena, io, state_root, &env_map, fo_opts, &out.writer, &err_w.writer),
    );

    // set-cap
    const cap_opts = (try parse(&.{
        "set-cap",
        "--max-effort",
        "high",
        "--allow-provider-escalation",
        "1",
        "--allow-cross-tier",
        "0",
    }, &err_w.writer)).?;
    try testing.expectEqual(
        @as(u8, 0),
        try execute(arena, io, state_root, &env_map, cap_opts, &out.writer, &err_w.writer),
    );

    // import-env
    const imp_opts = (try parse(&.{"import-env"}, &err_w.writer)).?;
    try testing.expectEqual(
        @as(u8, 0),
        try execute(arena, io, state_root, &env_map, imp_opts, &out.writer, &err_w.writer),
    );

    // list: must mask secret and show rules and safety cap.
    var list_out: std.Io.Writer.Allocating = .init(arena);
    const list_opts = (try parse(&.{"list"}, &err_w.writer)).?;
    try testing.expectEqual(
        @as(u8, 0),
        try execute(arena, io, state_root, &env_map, list_opts, &list_out.writer, &err_w.writer),
    );
    const listed = list_out.written();
    try testing.expect(std.mem.find(u8, listed, "never-print-this") == null);
    try testing.expect(std.mem.find(u8, listed, "cli-secret") == null);
    try testing.expect(std.mem.find(u8, listed, "...8888") != null);
    try testing.expect(std.mem.find(u8, listed, "...5555") != null);
    try testing.expect(std.mem.find(u8, listed, "batch:impl-medium [0] -> openai/gpt-5") != null);
    try testing.expect(std.mem.find(u8, listed, "max_effort=high") != null);

    // clear-auth, remove-failover, remove-slot
    const clear_opts = (try parse(&.{ "clear-auth", "--id", "ant-cli-1" }, &err_w.writer)).?;
    try testing.expectEqual(
        @as(u8, 0),
        try execute(arena, io, state_root, &env_map, clear_opts, &out.writer, &err_w.writer),
    );
    const rm_fo = (try parse(&.{
        "remove-failover",
        "--scope",
        "batch",
        "--key",
        "impl-medium",
        "--priority",
        "0",
    }, &err_w.writer)).?;
    try testing.expectEqual(
        @as(u8, 0),
        try execute(arena, io, state_root, &env_map, rm_fo, &out.writer, &err_w.writer),
    );
    const rm_slot = (try parse(&.{ "remove-slot", "--id", "ant-cli-1" }, &err_w.writer)).?;
    try testing.expectEqual(
        @as(u8, 0),
        try execute(arena, io, state_root, &env_map, rm_slot, &out.writer, &err_w.writer),
    );
}
