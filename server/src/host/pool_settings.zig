//! `x-ymir/providers/pool`: manages the shared multi-key and multi-subscription
//! `CredentialPool`, failover rules, and `SafetyCap` safety rails in `<state>/global.db`.
//! Runs off the host loop on `h.pool` so SQLite WAL writes never stall client framing.

const std = @import("std");
const Allocator = std.mem.Allocator;
const host = @import("host.zig");
const codec = @import("../wire/codec.zig");
const errors = @import("../wire/errors.zig");
const protocol = @import("../wire/protocol.zig");
const credential_pool = @import("../providers/credential_pool.zig");
const thinking = @import("../agent/thinking.zig");
const env_file = @import("../runner/env_file.zig");

const CredentialPool = credential_pool.CredentialPool;

/// Maximum length of a single `KEY=VAL` entry read from `subagent_env`.
const ENV_ENTRY_MAX: usize = 64 * 1024;

pub const Job = struct {
    arena: std.heap.ArenaAllocator,
    client: host.Ref,
    id: []const u8,
    io: std.Io,
    state_root: []const u8,
    subagent_env: []const []const u8,
    params: protocol.XPoolParams,
    reply: ?Reply = null,
};

const Reply = struct {
    kind: host.ReplyKind,
    json: []const u8,
};

pub const ExecuteError = error{
    OutOfMemory,
    InvalidParams,
    PoolUnavailable,
};

pub fn submit(
    h: *host.Host,
    ref: host.Ref,
    id: []const u8,
    raw: []const u8,
) void {
    if (h.pool_job != null) {
        return host.reply_overloaded(h, ref, id, "a provider pool call is in progress");
    }
    var arena: std.heap.ArenaAllocator = .init(h.gpa);
    const memory = arena.allocator();
    const params = codec.decode(protocol.XPoolParams, memory, raw, null) catch |err| {
        arena.deinit();
        return switch (err) {
            error.OutOfMemory => host.reply_error(h, ref, id, .internal, "out of memory"),
            else => host.reply_error(
                h,
                ref,
                id,
                .invalid_params,
                "invalid x-ymir/providers/pool params",
            ),
        };
    };
    const id_copy = memory.dupe(u8, id) catch {
        arena.deinit();
        return host.reply_error(h, ref, id, .internal, "cannot start provider pool call");
    };
    h.pool_job = .{
        .arena = arena,
        .client = ref,
        .id = id_copy,
        .io = h.io,
        .state_root = h.config.state_root,
        .subagent_env = h.config.subagent_env,
        .params = params,
    };
    h.pool.submit(.{
        .run = run,
        .context = &h.pool_job.?,
        .token = host.token(.pool_settings, 0, 0, 0),
    }) catch {
        release(h);
        return host.reply_overloaded(h, ref, id, "cannot queue provider pool call");
    };
}

fn run(context: *anyopaque) void {
    const job: *Job = @ptrCast(@alignCast(context));
    job.reply = reply_of(job) catch return;
}

fn reply_of(job: *Job) (error{OutOfMemory} || codec.EncodeError)!Reply {
    const arena = job.arena.allocator();
    var out: std.Io.Writer.Allocating = .init(arena);
    var err_msg: []const u8 = "";
    const result = execute(
        arena,
        job.io,
        job.state_root,
        job.subagent_env,
        job.params,
        &err_msg,
    ) catch |err| {
        const rpc_err = switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidParams => errors.rpc_error(
                .invalid_params,
                if (err_msg.len > 0) err_msg else "invalid pool parameters",
            ),
            error.PoolUnavailable => errors.rpc_error(
                .internal,
                if (err_msg.len > 0) err_msg else "cannot open credential pool database",
            ),
        };
        try codec.encode(&out.writer, rpc_err);
        return .{ .kind = .@"error", .json = out.written() };
    };
    try codec.encode(&out.writer, result);
    return .{ .kind = .result, .json = out.written() };
}

pub fn execute(
    arena: Allocator,
    io: std.Io,
    state_root: []const u8,
    subagent_env: []const []const u8,
    params: protocol.XPoolParams,
    err_out: *[]const u8,
) ExecuteError!protocol.XPoolResult {
    if (state_root.len == 0) {
        err_out.* = "host state_root is not configured";
        return error.PoolUnavailable;
    }
    std.Io.Dir.cwd().createDirPath(io, state_root) catch {
        err_out.* = "cannot create state directory";
        return error.PoolUnavailable;
    };
    const db_path = try credential_pool.pool_path(arena, state_root);
    var pool = CredentialPool.open(db_path) catch {
        err_out.* = "cannot open global.db credential pool";
        return error.PoolUnavailable;
    };
    defer pool.deinit();

    var imported: u32 = 0;
    var message: []const u8 = "";

    switch (params.action) {
        .list => {},
        .add_slot => {
            const id = params.id orelse "";
            const provider = params.provider orelse "";
            const secret = params.secret orelse "";
            if (id.len == 0 or provider.len == 0 or secret.len == 0) {
                err_out.* = "add_slot requires non-empty id, provider, and secret";
                return error.InvalidParams;
            }
            const kind = slot_kind_from_wire(params.kind orelse .api_key);
            pool.upsert_slot(.{
                .id = id,
                .provider = provider,
                .kind = kind,
                .batch = params.batch orelse "",
                .secret_ref = secret,
                .priority = params.priority orelse 0,
            }) catch |err| return map_pool_err(err, err_out);
            message = "Slot saved";
        },
        .remove_slot => {
            const id = params.id orelse "";
            if (id.len == 0) {
                err_out.* = "remove_slot requires non-empty id";
                return error.InvalidParams;
            }
            const removed = pool.remove_slot_checked(id) catch |err|
                return map_pool_err(err, err_out);
            message = if (removed) "Slot removed" else "Slot not found";
        },
        .clear_auth => {
            const id = params.id orelse "";
            const provider = params.provider orelse "";
            if (id.len == 0 and provider.len == 0) {
                err_out.* = "clear_auth requires id or provider";
                return error.InvalidParams;
            }
            if (id.len > 0) {
                pool.clear_auth_failed(id) catch |err| return map_pool_err(err, err_out);
            } else {
                pool.clear_provider_auth_failed(provider) catch |err|
                    return map_pool_err(err, err_out);
            }
            message = "Auth failure cleared";
        },
        .add_failover => {
            const scope_kind = scope_from_wire(params.scope_kind orelse {
                err_out.* = "add_failover requires scope_kind";
                return error.InvalidParams;
            });
            const scope_key = params.scope_key orelse "";
            const provider = params.provider orelse "";
            const model = params.model orelse "";
            if (scope_key.len == 0 or provider.len == 0 or model.len == 0) {
                err_out.* = "add_failover requires scope_key, provider, and model";
                return error.InvalidParams;
            }
            const priority = params.priority orelse 0;
            const effort = effort_from_wire(params.effort orelse .medium);
            pool.upsert_failover_rule(scope_kind, scope_key, priority, .{
                .provider = provider,
                .model = model,
                .effort = effort,
                .batch = params.batch orelse "",
            }) catch |err| return map_pool_err(err, err_out);
            message = "Failover rule saved";
        },
        .remove_failover => {
            const scope_kind = scope_from_wire(params.scope_kind orelse {
                err_out.* = "remove_failover requires scope_kind";
                return error.InvalidParams;
            });
            const scope_key = params.scope_key orelse "";
            if (scope_key.len == 0) {
                err_out.* = "remove_failover requires scope_key";
                return error.InvalidParams;
            }
            const priority = params.priority orelse 0;
            const removed = pool.remove_failover(scope_kind, scope_key, priority) catch |err|
                return map_pool_err(err, err_out);
            message = if (removed) "Failover rule removed" else "Failover rule not found";
        },
        .set_safety_cap => {
            var cap = pool.load_safety_cap() catch |err| return map_pool_err(err, err_out);
            if (params.max_effort) |effort| cap.max_effort = effort_from_wire(effort);
            if (params.allow_provider_escalation) |v| cap.allow_provider_escalation = v;
            if (params.allow_cross_tier_model_escalation) |v| {
                cap.allow_cross_tier_model_escalation = v;
            }
            pool.save_safety_cap(cap) catch |err| return map_pool_err(err, err_out);
            message = "Safety rails saved";
        },
        .import_env => {
            var env_map: std.process.Environ.Map = .init(arena);
            try load_env_sources(arena, io, subagent_env, &env_map);
            imported = pool.import_from_env(&env_map) catch |err|
                return map_pool_err(err, err_out);
            message = try std.fmt.allocPrint(arena, "Imported {d} key(s) from environment", .{
                imported,
            });
        },
    }

    return build_result(arena, &pool, imported, message, err_out);
}

fn load_env_sources(
    arena: Allocator,
    io: std.Io,
    subagent_env: []const []const u8,
    env_map: *std.process.Environ.Map,
) error{OutOfMemory}!void {
    var subagent: std.process.Environ.Map = .init(arena);
    for (subagent_env) |entry| {
        if (entry.len > ENV_ENTRY_MAX) continue;
        const eq = std.mem.findScalar(u8, entry, '=') orelse continue;
        if (eq == 0) continue;
        try subagent.put(entry[0..eq], entry[eq + 1 ..]);
    }
    const env_path = try env_file.file_path(
        arena,
        subagent.get(env_file.PATH_ENV),
        subagent.get("HOME"),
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
                try env_map.put(entry.key_ptr.*, entry.value_ptr.*);
            }
        }
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    }
    var subagent_entries = subagent.iterator();
    while (subagent_entries.next()) |entry| {
        try env_map.put(entry.key_ptr.*, entry.value_ptr.*);
    }
}

fn build_result(
    arena: Allocator,
    pool: *CredentialPool,
    imported: u32,
    message: []const u8,
    err_out: *[]const u8,
) ExecuteError!protocol.XPoolResult {
    const summaries = pool.list_slot_summaries(arena) catch |err|
        return map_pool_err(err, err_out);
    const rules_raw = pool.list_failover_rules(arena) catch |err|
        return map_pool_err(err, err_out);
    const cap = pool.load_safety_cap() catch |err| return map_pool_err(err, err_out);

    const slots = try arena.alloc(protocol.XPoolSlot, summaries.len);
    for (summaries, 0..) |s, idx| {
        slots[idx] = .{
            .id = s.id,
            .provider = s.provider,
            .kind = slot_kind_to_wire(s.kind),
            .batch = s.batch,
            .priority = s.priority,
            .active_leases = s.active_leases,
            .cooldown_until_ms = s.cooldown_until_ms,
            .auth_failed = s.auth_failed,
            .last_error = s.last_error,
            .credential_hint = s.credential_hint,
        };
    }

    const rules = try arena.alloc(protocol.XPoolFailoverRule, rules_raw.len);
    for (rules_raw, 0..) |r, idx| {
        rules[idx] = .{
            .scope_kind = scope_to_wire(r.scope_kind),
            .scope_key = r.scope_key,
            .priority = r.priority,
            .provider = r.provider,
            .model = r.model,
            .effort = effort_to_wire(r.effort),
            .batch = r.batch,
        };
    }

    return .{
        .slots = slots,
        .rules = rules,
        .safety_cap = .{
            .max_effort = effort_to_wire(cap.max_effort),
            .allow_provider_escalation = cap.allow_provider_escalation,
            .allow_cross_tier_model_escalation = cap.allow_cross_tier_model_escalation,
        },
        .imported = imported,
        .message = message,
    };
}

fn map_pool_err(err: credential_pool.Error, err_out: *[]const u8) ExecuteError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidSlot => {
            err_out.* = "invalid credential slot fields";
            return error.InvalidParams;
        },
        error.InvalidPolicy => {
            err_out.* = "invalid failover rule fields";
            return error.InvalidParams;
        },
        error.TooManySlots => {
            err_out.* = "credential slot limit reached";
            return error.InvalidParams;
        },
        error.TooManyTargets => {
            err_out.* = "failover rule limit reached";
            return error.InvalidParams;
        },
        error.KeyTooLong => {
            err_out.* = "key or identifier exceeds limit";
            return error.InvalidParams;
        },
        error.SlotConflict => {
            err_out.* = "slot id already exists with a different provider or kind";
            return error.InvalidParams;
        },
        else => {
            err_out.* = "credential pool storage error";
            return error.PoolUnavailable;
        },
    };
}

pub fn slot_kind_from_wire(kind: protocol.XPoolSlotKind) credential_pool.SlotKind {
    return switch (kind) {
        .api_key => .api_key,
        .oauth_token => .oauth_sub,
        .cli_account => .cli_profile,
    };
}

pub fn slot_kind_to_wire(kind: credential_pool.SlotKind) protocol.XPoolSlotKind {
    return switch (kind) {
        .api_key => .api_key,
        .oauth_sub => .oauth_token,
        .cli_profile => .cli_account,
    };
}

pub fn scope_from_wire(kind: protocol.XPoolScopeKind) credential_pool.FailoverScopeKind {
    return switch (kind) {
        .slot => .slot,
        .batch => .batch,
        .model_effort => .model_effort,
    };
}

pub fn scope_to_wire(kind: credential_pool.FailoverScopeKind) protocol.XPoolScopeKind {
    return switch (kind) {
        .slot => .slot,
        .batch => .batch,
        .model_effort => .model_effort,
    };
}

pub fn effort_from_wire(effort: protocol.XPoolEffort) thinking.Level {
    return switch (effort) {
        .adaptive => .adaptive,
        .off => .off,
        .low => .low,
        .medium => .medium,
        .high => .high,
        .xhigh => .xhigh,
    };
}

pub fn effort_to_wire(effort: thinking.Level) protocol.XPoolEffort {
    return switch (effort) {
        .adaptive => .adaptive,
        .off => .off,
        .low => .low,
        .medium => .medium,
        .high => .high,
        .xhigh => .xhigh,
    };
}

pub fn complete(h: *host.Host) void {
    const job = if (h.pool_job) |*entry| entry else return;
    defer release(h);
    if (h.client(job.client) == null) return;
    if (job.reply) |reply| {
        host.reply_raw(h, job.client, job.id, reply.kind, reply.json);
    } else {
        host.reply_error(h, job.client, job.id, .internal, "provider pool call failed");
    }
    host.flush(h, job.client.slot);
}

/// On shutdown the pool has stopped, including jobs that did not begin.
pub fn release(h: *host.Host) void {
    if (h.pool_job) |*job| job.arena.deinit();
    h.pool_job = null;
}

const testing = std.testing;

test "pool_settings: CRUD, safety cap, env import, and secret masking" {
    // no reference test: new host RPC x-ymir/providers/pool handler
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const state_root = try tmp.dir.realPathFileAlloc(io, ".", arena);

    var err_msg: []const u8 = "";
    const add_res = try execute(arena, io, state_root, &.{}, .{
        .action = .add_slot,
        .id = "ant-main",
        .provider = "anthropic",
        .kind = .api_key,
        .secret = "sk-ant-top-secret-4321",
        .batch = "impl-medium",
        .priority = 1,
    }, &err_msg);
    try testing.expectEqual(@as(usize, 1), add_res.slots.len);
    try testing.expectEqualStrings("...4321", add_res.slots[0].credential_hint);

    // Encoded wire JSON must never contain the raw secret.
    var encoded: std.Io.Writer.Allocating = .init(arena);
    try codec.encode(&encoded.writer, add_res);
    try testing.expect(std.mem.find(u8, encoded.written(), "top-secret") == null);

    // Add failover rule and save safety cap.
    const rule_res = try execute(arena, io, state_root, &.{}, .{
        .action = .add_failover,
        .scope_kind = .batch,
        .scope_key = "impl-medium",
        .priority = 0,
        .provider = "openai",
        .model = "gpt-5",
        .effort = .medium,
        .batch = "fallback",
    }, &err_msg);
    try testing.expectEqual(@as(usize, 1), rule_res.rules.len);

    const cap_res = try execute(arena, io, state_root, &.{}, .{
        .action = .set_safety_cap,
        .max_effort = .high,
        .allow_provider_escalation = true,
        .allow_cross_tier_model_escalation = false,
    }, &err_msg);
    try testing.expectEqual(protocol.XPoolEffort.high, cap_res.safety_cap.max_effort);
    try testing.expect(cap_res.safety_cap.allow_provider_escalation);
    try testing.expect(!cap_res.safety_cap.allow_cross_tier_model_escalation);

    // Import from subagent_env.
    const env_res = try execute(arena, io, state_root, &.{
        "OPENAI_API_KEY=sk-oai-imported-9999",
    }, .{ .action = .import_env }, &err_msg);
    try testing.expectEqual(@as(u32, 1), env_res.imported);
    try testing.expectEqual(@as(usize, 2), env_res.slots.len);

    // Clear auth and remove rule & slot.
    _ = try execute(arena, io, state_root, &.{}, .{
        .action = .clear_auth,
        .id = "ant-main",
    }, &err_msg);
    const rm_rule = try execute(arena, io, state_root, &.{}, .{
        .action = .remove_failover,
        .scope_kind = .batch,
        .scope_key = "impl-medium",
        .priority = 0,
    }, &err_msg);
    try testing.expectEqual(@as(usize, 0), rm_rule.rules.len);

    const rm_slot = try execute(arena, io, state_root, &.{}, .{
        .action = .remove_slot,
        .id = "ant-main",
    }, &err_msg);
    try testing.expectEqual(@as(usize, 1), rm_slot.slots.len);

    // Missing required fields are refused with InvalidParams.
    try testing.expectError(error.InvalidParams, execute(arena, io, state_root, &.{}, .{
        .action = .add_slot,
        .id = "bad",
    }, &err_msg));

    // Reusing an existing slot id with a different provider or kind is refused.
    _ = try execute(arena, io, state_root, &.{}, .{
        .action = .add_slot,
        .id = "conflict-slot",
        .provider = "openai",
        .kind = .api_key,
        .secret = "sk-fake-openai-1",
    }, &err_msg);
    try testing.expectError(error.InvalidParams, execute(arena, io, state_root, &.{}, .{
        .action = .add_slot,
        .id = "conflict-slot",
        .provider = "claude-subscription",
        .kind = .oauth_token,
        .secret = "sk-fake-claude-1",
    }, &err_msg));
    try testing.expectEqualStrings(
        "slot id already exists with a different provider or kind",
        err_msg,
    );
}
