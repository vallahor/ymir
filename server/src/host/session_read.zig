//! Direct host-side reads for persisted sessions when no live ready runner owns them.
//! Serves `session/read`, `session/stats`, `queue/list`, and session-scoped `settings/read` from
//! the read-only session SQLite database and settings files without spawning a cold runner.

const std = @import("std");
const host = @import("host.zig");
const project_settings = @import("project_settings.zig");
const work = @import("work.zig");
const codec = @import("../wire/codec.zig");
const protocol = @import("../wire/protocol.zig");
const files = @import("../settings/files.zig");
const layers = @import("../settings/layers.zig");
const table = @import("../settings/table.zig");
const session_module = @import("../session/session.zig");
const store = @import("../store/store.zig");
const sqlite = @import("../store/sqlite.zig");
const prices = @import("../spend/prices.zig");
const usage_summary = @import("../spend/usage_summary.zig");
const MessageLog = @import("../runner/message_log.zig");
const oracle_seed = @import("../runner/oracle_seed.zig");
const claude_module = @import("../runner/claude.zig");

const BACKEND_KEY = "backend";

/// Essential session settings bundled in 1-shot `session/subscribe` snapshots so clients render
/// model, mode, thinking level, sandbox, theme, and backend on frame 1 without extra RPCs.
const SNAPSHOT_SETTING_KEYS = [_][]const u8{
    "mode",
    "thinking",
    "tools_mode",
    "policy_enabled",
    "policy_default",
    "sandbox",
    "sandbox_net",
    "sandbox_bash",
    "codemode_stream",
    "codemode_preferred",
    "effort_escalate",
    "fast_mode",
    "thinking_display",
    "search",
    "theme",
    "backend",
    "subagent_bar_bottom",
};

pub const OffLoopExtrasInput = struct {
    io: std.Io,
    root: []const u8,
    session: []const u8,
    global_settings: ?[]const u8 = null,
    subagent_env: []const []const u8 = &.{},
};

pub const OffLoopExtras = struct {
    /// Pre-encoded `,"settings":[...]` fragment (empty when no settings). Owned by `gpa`.
    settings_fragment: []u8 = &.{},
    saved_usage: MessageLog.SavedUsage = .{},
    context_window: i64 = 0,
    has_stats: bool = false,

    pub fn deinit(extras: *OffLoopExtras, gpa: std.mem.Allocator) void {
        gpa.free(extras.settings_fragment);
        extras.* = .{};
    }
};

pub fn serve_read(
    h: *host.Host,
    ref: host.Ref,
    id: []const u8,
    raw: []const u8,
    project_index: u32,
    session: []const u8,
    held_by_host: bool,
) void {
    read_session(h, ref, id, raw, project_index, session, held_by_host) catch
        host.reply_error(h, ref, id, .internal, "session read failed");
}

pub fn serve_settings(
    h: *host.Host,
    ref: host.Ref,
    id: []const u8,
    raw: []const u8,
    project_index: u32,
    session: []const u8,
) void {
    read_settings(h, ref, id, raw, project_index, session) catch
        host.reply_error(h, ref, id, .internal, "session settings failed");
}
pub fn serve_stats(
    h: *host.Host,
    ref: host.Ref,
    id: []const u8,
    raw: []const u8,
    project_index: u32,
    session: []const u8,
) void {
    read_stats(h, ref, id, raw, project_index, session) catch
        host.reply_error(h, ref, id, .internal, "session stats failed");
}

pub fn serve_queue_list(
    h: *host.Host,
    ref: host.Ref,
    id: []const u8,
    raw: []const u8,
    project_index: u32,
    session: []const u8,
) void {
    read_queue_list(h, ref, id, raw, project_index, session) catch
        host.reply_error(h, ref, id, .internal, "queue list failed");
}

fn session_settings_files_of(
    arena: std.mem.Allocator,
    global_settings: ?[]const u8,
    root: []const u8,
    session: []const u8,
) !files.Files {
    const folder = try host.paths.run_file(arena, .native, root, .session, session);
    return .{
        .global = if (global_settings) |p| if (p.len == 0) null else p else null,
        .shared = try host.paths.project_file(arena, .native, root, .shared_settings),
        .local = try host.paths.project_file(arena, .native, root, .local_settings),
        .session = try host.paths.join(arena, .native, &.{ folder, host.paths.SETTINGS_FILE }),
    };
}

fn session_settings_files(
    h: *host.Host,
    arena: std.mem.Allocator,
    root: []const u8,
    session: []const u8,
) !files.Files {
    return session_settings_files_of(arena, h.config.settings_file, root, session);
}

fn read_settings(
    h: *host.Host,
    ref: host.Ref,
    id: []const u8,
    raw: []const u8,
    project_index: u32,
    session: []const u8,
) !void {
    const arena = h.arena.allocator();
    const params = codec.decode(protocol.SettingsReadParams, arena, raw, null) catch
        return host.reply_error(h, ref, id, .invalid_params, "invalid settings/read params");
    const root = h.projects.items[project_index].root;
    const file_paths = try session_settings_files(h, arena, root, session);
    const loaded = try files.load(arena, h.io, .cwd(), file_paths);
    var out: std.ArrayList(protocol.SettingValue) = .empty;
    if (params.scope) |scope| {
        var members: std.ArrayList(layers.Member) = .empty;
        if (scope == .default) {
            for (table.SETTINGS) |setting| {
                if (setting.default.len > 0) try members.append(
                    arena,
                    .{ .key = setting.name, .value = setting.default },
                );
            }
        } else {
            const layer: table.Layer = switch (scope) {
                .default => unreachable,
                .global => .global,
                .project_shared => .project_shared,
                .project => .project,
                .session => .session,
            };
            try members.appendSlice(arena, loaded.stack.get(layer).members);
        }
        std.mem.sort(layers.Member, members.items, {}, struct {
            fn less(_: void, a: layers.Member, b: layers.Member) bool {
                return std.mem.order(u8, a.key, b.key) == .lt;
            }
        }.less);
        for (members.items) |member| {
            if (!wanted(params.keys, member.key)) continue;
            try out.append(
                arena,
                .{ .key = member.key, .value = .{ .json = member.value }, .scope = scope },
            );
        }
    } else {
        const values = try layers.merge_all(arena, &loaded.stack);
        for (values) |value| {
            if (!wanted(params.keys, value.key)) continue;
            var chain: std.ArrayList(protocol.SettingLayerValue) = .empty;
            for (std.enums.values(table.Layer)) |layer| {
                const text = value.chain.get(layer) orelse continue;
                try chain.append(arena, .{
                    .scope = project_settings.setting_layer(layer),
                    .value = .{ .json = text },
                    .refused = value.refused.contains(layer),
                });
            }
            if (value.value == null and chain.items.len == 0) continue;
            try out.append(arena, .{
                .key = value.key,
                .value = .{ .json = value.value orelse "" },
                .scope = project_settings.setting_layer(value.from),
                .chain = chain.items,
            });
        }
    }
    var writer: std.Io.Writer.Allocating = .init(arena);
    try codec.encode(&writer.writer, protocol.SettingsReadResult{ .settings = out.items });
    host.reply_raw(h, ref, id, .result, writer.written());
}

fn wanted(keys: []const []const u8, key: []const u8) bool {
    if (keys.len == 0) return true;
    for (keys) |name| {
        if (std.mem.eql(u8, name, key)) return true;
    }
    return false;
}

const SessionMeta = struct {
    created_ms: i64 = 0,
    title: []const u8 = "",
    last_seq: i64 = 0,
};

fn read_meta(arena: std.mem.Allocator, db: sqlite.Db) !SessionMeta {
    var out: SessionMeta = .{};
    {
        var stmt = try db.prepare("SELECT created, title FROM meta WHERE k = 0");
        defer stmt.finalize();
        if (try stmt.step()) {
            out.created_ms = stmt.column_int(0);
            out.title = try arena.dupe(u8, stmt.column_text(1));
        }
    }
    {
        var stmt = try db.prepare("SELECT COALESCE(MAX(seq), 0) FROM event");
        defer stmt.finalize();
        if (try stmt.step()) out.last_seq = stmt.column_int(0);
    }
    return out;
}

fn read_backend(arena: std.mem.Allocator, db: sqlite.Db) !claude_module.Backend {
    var stmt = db.prepare("SELECT value FROM setting WHERE key = ?") catch return .ymir;
    defer stmt.finalize();
    stmt.bind_text(1, BACKEND_KEY) catch return .ymir;
    if (!(stmt.step() catch return .ymir)) return .ymir;
    const raw = try arena.dupe(u8, stmt.column_text(0));
    const plain = layers.plain_string(raw) orelse return .ymir;
    return claude_module.backend_of(plain) catch .ymir;
}

fn read_oracle_report(arena: std.mem.Allocator, db: sqlite.Db) error{OutOfMemory}!?[]const u8 {
    const setting = (oracle_seed.setting_of(arena, db) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unreadable => return null,
    }) orelse return null;
    var out: std.Io.Writer.Allocating = .init(arena);
    codec.encode(&out.writer, setting) catch return error.OutOfMemory;
    return out.written();
}

const LastAnswer = struct {
    model: []const u8 = "",
    context_window: i64 = 0,
};

fn has_agent_message_table(db: sqlite.Db) bool {
    var stmt = db.prepare(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'agent_message'",
    ) catch return false;
    defer stmt.finalize();
    return stmt.step() catch false;
}

fn read_last_answer(arena: std.mem.Allocator, db: sqlite.Db) !LastAnswer {
    if (!has_agent_message_table(db)) return .{};
    var stmt = db.prepare(
        \\SELECT json_extract(data, '$.model'), ctx_window FROM agent_message
        \\WHERE instr(data, '"model"') > 0 AND CASE WHEN json_valid(data)
        \\  THEN json_extract(data, '$.role') = 'assistant'
        \\  AND json_type(data, '$.model') = 'text' ELSE 0 END
        \\ORDER BY n DESC LIMIT 1
    ) catch return .{};
    defer stmt.finalize();
    if (!(stmt.step() catch return .{})) return .{};
    return .{
        .model = try arena.dupe(u8, stmt.column_text(0)),
        .context_window = @max(0, stmt.column_int(1)),
    };
}

const ResolvedModel = struct {
    provider: []const u8 = "",
    model: []const u8 = "",
    context_window: i64 = 0,
};

fn resolve_model(
    arena: std.mem.Allocator,
    stack: *const layers.Stack,
    subagent_env: []const []const u8,
    last: LastAnswer,
    backend: claude_module.Backend,
) !ResolvedModel {
    const merged = try layers.merge(arena, stack, "model");
    const from_settings = if (merged.value) |text| layers.plain_string(text) else null;
    const chosen: []const u8 = blk: {
        if (from_settings) |text| if (text.len > 0) break :blk text;
        if (project_settings.env_model(subagent_env)) |text| break :blk text;
        if (last.model.len > 0) break :blk last.model;
        break :blk "";
    };
    if (chosen.len > 0) {
        if (std.mem.findScalar(u8, chosen, '/')) |slash| {
            if (slash > 0 and slash + 1 < chosen.len) {
                const window = if (last.context_window > 0 and std.mem.eql(u8, last.model, chosen))
                    last.context_window
                else
                    0;
                return .{
                    .provider = chosen[0..slash],
                    .model = chosen[slash + 1 ..],
                    .context_window = window,
                };
            }
        }
        return .{};
    }
    if (backend == .@"claude-code") {
        return .{
            .provider = claude_module.PROVIDER,
            .model = claude_module.DEFAULT_MODEL,
        };
    }
    return .{};
}

fn model_settings(
    arena: std.mem.Allocator,
    session: []const u8,
    resolved: ResolvedModel,
    loaded: *const files.Loaded,
    oracle_report: ?[]const u8,
) !struct { model: []const u8, state: []const u8 } {
    var model_buf: std.Io.Writer.Allocating = .init(arena);
    const full = try arena.print("{s}/{s}", .{ resolved.provider, resolved.model });
    try codec.write_string(&model_buf.writer, full);

    var state_buf: std.Io.Writer.Allocating = .init(arena);
    const w = &state_buf.writer;
    try w.writeAll("{\"continuation\":{\"accepted\":true,\"cause\":\"None\",\"first\":0,\"genera" ++
        "tion\":1,\"last\":0,\"plan\":0,\"remaining\":0,\"state\":\"Disabled\",\"text\":\"Contin" ++
        "uation: Disabled, cause None, plan 0, steps 0\u{2013}0, remaining 0, generation 1\"}");
    try w.print(",\"display_description\":\"\",\"display_title\":\"\",\"isStreaming\":false," ++
        "\"model\":{{\"contextWindow\":{d},\"id\":", .{resolved.context_window});
    try codec.write_string(w, resolved.model);
    try w.writeAll(",\"name\":");
    try codec.write_string(w, resolved.model);
    try w.writeAll(",\"provider\":");
    try codec.write_string(w, resolved.provider);
    try w.writeAll("},\"oracleImport\":");
    if (oracle_report) |report|
        try w.writeAll(report)
    else
        try codec.encode(w, oracle_seed.Import{});
    try w.writeAll(",\"sessionFile\":");
    try codec.write_string(w, session);
    try w.writeAll(",\"sessionId\":");
    try codec.write_string(w, session);
    const thinking = layers.thinking_in_force(&loaded.stack, null);
    try w.print(
        ",\"thinkingLevel\":\"{t}\",\"thinkingSource\":\"{t}\"," ++
            "\"workspaceTrust\":{{\"root\":\"\",\"trusted\":true}}}}",
        .{ thinking.level, thinking.source },
    );
    return .{ .model = model_buf.written(), .state = state_buf.written() };
}

fn accounting_read(of: protocol.CostAccounting) protocol.CostAccounting {
    const counts_valid = of.known >= 0 and of.estimates >= 0 and of.unknown >= 0 and
        of.known +| of.estimates +| of.unknown > 0;
    const amounts_valid = of.reported >= 0 and std.math.isFinite(of.reported) and
        of.estimated >= 0 and std.math.isFinite(of.estimated);
    if (counts_valid and amounts_valid) return of;
    return .{
        .reported = 0,
        .estimated = 0,
        .known = 0,
        .estimates = 0,
        .unknown = 1,
        .input_usd = 0,
        .output_usd = 0,
        .cache_read_usd = 0,
        .cache_write_usd = 0,
    };
}

fn finite_non_negative(value: f64) f64 {
    return if (std.math.isFinite(value) and value > 0) value else 0;
}

fn compute_tree_cost(
    ymir: ?host.Host.YmirDb,
    session_id: []const u8,
    saved_usage: MessageLog.SavedUsage,
    accounting: ?protocol.CostAccounting,
) ?protocol.TreeCost {
    const local_main = if (accounting) |acc|
        finite_non_negative(acc.reported + acc.estimated)
    else
        0;
    const raw_local_unknown = saved_usage.cost.unknown;
    if (work.Side.of_id(session_id) != .oracle) {
        if (ymir) |y| {
            if (usage_summary.session_tree_cost(y.db, y.pricer, session_id)) |ledger| {
                if (ledger.priced_calls > 0 or ledger.unknown_calls > 0) {
                    const main_usd = @max(finite_non_negative(ledger.main_usd), local_main);
                    const subagents_usd = finite_non_negative(ledger.subagents_usd);
                    const ledger_unknown: i64 = @intCast(@min(
                        ledger.unknown_calls,
                        @as(u64, std.math.maxInt(i64)),
                    ));
                    return .{
                        .main = main_usd,
                        .subagents = subagents_usd,
                        .total = main_usd + subagents_usd,
                        .unknown = @max(ledger_unknown, raw_local_unknown),
                    };
                }
            } else |err| {
                std.log.warn("host: session_tree_cost failed: {t}", .{err});
            }
        }
    }
    const acc = accounting orelse return null;
    return .{
        .main = local_main,
        .subagents = 0,
        .total = local_main,
        .unknown = acc.unknown,
    };
}

fn build_stats(
    h: *host.Host,
    session: []const u8,
    saved_usage: MessageLog.SavedUsage,
    context_window: i64,
) protocol.SessionStats {
    const input = saved_usage.input;
    const output = saved_usage.output;
    const cache_read = saved_usage.cache_read;
    const cache_write = saved_usage.cache_write;
    var session_stats: protocol.SessionStats = .{
        .tokens = input +| output +| cache_read +| cache_write,
        .cost = saved_usage.cost.reported,
        .context_tokens = null,
        .context_window = context_window,
        .input = input,
        .output = output,
        .cache_read = cache_read,
        .cache_write = cache_write,
    };
    if (saved_usage.has_answers) {
        session_stats.cost_accounting = accounting_read(.{
            .reported = saved_usage.cost.reported,
            .estimated = saved_usage.cost.estimated,
            .known = saved_usage.cost.known,
            .estimates = saved_usage.cost.estimates,
            .unknown = saved_usage.cost.unknown,
            .input_usd = 0,
            .output_usd = 0,
            .cache_read_usd = 0,
            .cache_write_usd = 0,
        });
    }
    session_stats.tree_cost = compute_tree_cost(
        h.open_ymir_db(),
        session,
        saved_usage,
        session_stats.cost_accounting,
    );
    return session_stats;
}

/// Reads essential session settings and saved usage off the host event loop, reusing an
/// already-open read-only `session.db` connection. Does not touch `Host` or `ymir.db`.
pub fn read_snapshot_extras_on_db(
    gpa: std.mem.Allocator,
    db: sqlite.Db,
    input: OffLoopExtrasInput,
) !OffLoopExtras {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const backend = try read_backend(arena, db);
    const oracle_report = try read_oracle_report(arena, db);
    const last_answer = try read_last_answer(arena, db);
    const saved_usage: MessageLog.SavedUsage = if (backend == .ymir)
        MessageLog.restore_usage(gpa, db) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => .{},
        }
    else
        .{};

    const file_paths = try session_settings_files_of(
        arena,
        input.global_settings,
        input.root,
        input.session,
    );
    const loaded = try files.load(arena, input.io, .cwd(), file_paths);
    const resolved = try resolve_model(
        arena,
        &loaded.stack,
        input.subagent_env,
        last_answer,
        backend,
    );

    var settings_list: std.ArrayList(protocol.SettingValue) = .empty;
    if (resolved.model.len > 0) {
        const values = try model_settings(
            arena,
            input.session,
            resolved,
            &loaded,
            oracle_report,
        );
        try settings_list.append(arena, .{
            .key = "model",
            .value = .{ .json = values.model },
            .scope = .session,
        });
        try settings_list.append(arena, .{
            .key = "x-ymir/state",
            .value = .{ .json = values.state },
            .scope = .session,
        });
    }
    const merged_values = try layers.merge_all(arena, &loaded.stack);
    for (merged_values) |value| {
        if (!wanted(&SNAPSHOT_SETTING_KEYS, value.key)) continue;
        const json_val = value.value orelse continue;
        try settings_list.append(arena, .{
            .key = value.key,
            .value = .{ .json = json_val },
            .scope = project_settings.setting_layer(value.from),
        });
    }

    var settings_fragment: []u8 = &.{};
    if (settings_list.items.len > 0) {
        var out: std.Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        try out.writer.writeAll(",\"settings\":");
        try codec.encode(&out.writer, settings_list.items);
        settings_fragment = try out.toOwnedSlice();
    }

    return .{
        .settings_fragment = settings_fragment,
        .saved_usage = saved_usage,
        .context_window = resolved.context_window,
        .has_stats = true,
    };
}

/// Finishes snapshot extras on the host event loop by combining pre-encoded settings with
/// `stats` (including the O(1) main-loop `ymir.db` `tree_cost` lookup).
pub fn encode_snapshot_extras_tail(
    h: *host.Host,
    arena: std.mem.Allocator,
    session: []const u8,
    extras: *const OffLoopExtras,
) []const u8 {
    if (extras.settings_fragment.len == 0 and !extras.has_stats) return "";
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    if (extras.settings_fragment.len > 0) {
        w.writeAll(extras.settings_fragment) catch return "";
    }
    if (extras.has_stats) {
        const stats = build_stats(h, session, extras.saved_usage, extras.context_window);
        w.writeAll(",\"stats\":") catch return "";
        codec.encode(w, stats) catch return "";
    }
    return out.written();
}

fn read_session(
    h: *host.Host,
    ref: host.Ref,
    id: []const u8,
    raw: []const u8,
    project_index: u32,
    session: []const u8,
    held_by_host: bool,
) !void {
    const arena = h.arena.allocator();
    _ = codec.decode(protocol.SessionParams, arena, raw, null) catch
        return host.reply_error(h, ref, id, .invalid_params, "invalid session/read params");
    const root = h.projects.items[project_index].root;
    const db_path = try session_module.db_path(arena, root, session);
    var refusal: store.Refusal = .{};
    var db = store.open(.session, db_path, .read_only, &refusal) catch
        return host.reply_error(h, ref, id, .internal, "the session did not read");
    defer db.close();

    const meta = try read_meta(arena, db);
    const backend = try read_backend(arena, db);
    const oracle_report = try read_oracle_report(arena, db);
    const last_answer = try read_last_answer(arena, db);
    const saved_usage: MessageLog.SavedUsage = if (backend == .ymir)
        MessageLog.restore_usage(h.gpa, db) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => .{},
        }
    else
        .{};

    const file_paths = try session_settings_files(h, arena, root, session);
    const loaded = try files.load(arena, h.io, .cwd(), file_paths);
    const resolved = try resolve_model(
        arena,
        &loaded.stack,
        h.config.subagent_env,
        last_answer,
        backend,
    );

    var settings_out: [2]protocol.SettingValue = undefined;
    var setting_count: usize = 0;
    if (resolved.model.len > 0) {
        const values = try model_settings(
            arena,
            session,
            resolved,
            &loaded,
            oracle_report,
        );
        settings_out[0] = .{
            .key = "model",
            .value = .{ .json = values.model },
            .scope = .session,
        };
        settings_out[1] = .{
            .key = "x-ymir/state",
            .value = .{ .json = values.state },
            .scope = .session,
        };
        setting_count = 2;
    }

    var held = held_by_host;
    var held_outside = false;
    var lock_state: ?protocol.SessionLockState = if (held_by_host) .held else null;
    if (!held_by_host) {
        const is_busy = session_module.lock.probe_busy(arena, h.io, db_path) catch false;
        if (is_busy) {
            held = true;
            held_outside = true;
            lock_state = .held_outside;
        }
    }

    var time_buffer: [24]u8 = undefined;
    const session_info: protocol.Session = .{
        .id = session,
        .project = root,
        .title = meta.title,
        .created_at = session_module.rfc3339_ms(&time_buffer, meta.created_ms),
        .status = .idle,
        .settings_rev = 0,
        .last_seq = meta.last_seq,
        .held = held,
        .held_outside = held_outside,
        .lock = lock_state,
    };

    const session_stats = build_stats(h, session, saved_usage, resolved.context_window);

    var writer: std.Io.Writer.Allocating = .init(arena);
    try codec.encode(&writer.writer, protocol.SessionReadResult{
        .session = session_info,
        .settings = settings_out[0..setting_count],
        .stats = session_stats,
    });
    host.reply_raw(h, ref, id, .result, writer.written());
}
fn read_stats(
    h: *host.Host,
    ref: host.Ref,
    id: []const u8,
    raw: []const u8,
    project_index: u32,
    session: []const u8,
) !void {
    const arena = h.arena.allocator();
    _ = codec.decode(protocol.SessionParams, arena, raw, null) catch
        return host.reply_error(h, ref, id, .invalid_params, "invalid session/stats params");
    const root = h.projects.items[project_index].root;
    const db_path = try session_module.db_path(arena, root, session);
    var refusal: store.Refusal = .{};
    var db = store.open(.session, db_path, .read_only, &refusal) catch
        return host.reply_error(h, ref, id, .internal, "the session did not read");
    defer db.close();

    const backend = try read_backend(arena, db);
    const last_answer = try read_last_answer(arena, db);
    const saved_usage: MessageLog.SavedUsage = if (backend == .ymir)
        MessageLog.restore_usage(h.gpa, db) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => .{},
        }
    else
        .{};

    const file_paths = try session_settings_files(h, arena, root, session);
    const loaded = try files.load(arena, h.io, .cwd(), file_paths);
    const resolved = try resolve_model(
        arena,
        &loaded.stack,
        h.config.subagent_env,
        last_answer,
        backend,
    );

    const session_stats = build_stats(h, session, saved_usage, resolved.context_window);
    var writer: std.Io.Writer.Allocating = .init(arena);
    try codec.encode(&writer.writer, session_stats);
    host.reply_raw(h, ref, id, .result, writer.written());
}

fn read_queue_list(
    h: *host.Host,
    ref: host.Ref,
    id: []const u8,
    raw: []const u8,
    project_index: u32,
    session: []const u8,
) !void {
    const arena = h.arena.allocator();
    _ = codec.decode(protocol.SessionParams, arena, raw, null) catch
        return host.reply_error(h, ref, id, .invalid_params, "invalid queue/list params");
    const root = h.projects.items[project_index].root;
    const db_path = try session_module.db_path(arena, root, session);
    var refusal: store.Refusal = .{};
    var db = store.open(.session, db_path, .read_only, &refusal) catch
        return host.reply_error(h, ref, id, .internal, "the session did not read");
    defer db.close();

    var queue: std.ArrayList(protocol.QueueEntry) = .empty;
    {
        var statement = try db.prepare("SELECT author, text, mode, at, " ++
            "CASE WHEN json_valid(images) THEN json_array_length(images) ELSE 0 END, " ++
            "length(CAST(author AS BLOB)) + length(CAST(text AS BLOB)) FROM " ++
            "(SELECT *, CASE WHEN json_valid(author) THEN json_extract(author, '$.item') END " ++
            "AS item_id FROM queue) AS saved WHERE item_id <> '' AND NOT EXISTS " ++
            "(SELECT 1 FROM item WHERE item.id = saved.item_id) ORDER BY pos, id LIMIT ?");
        defer statement.finalize();
        try statement.bind_int(1, protocol.QUEUE_MAX);
        var size: i64 = 0;
        while (try statement.step()) {
            size += statement.column_int(5);
            if (size > session_module.SNAPSHOT_BYTES) {
                return host.reply_error(h, ref, id, .internal, "queue exceeds message limit");
            }
            const author = try arena.dupe(u8, statement.column_text(0));
            const saved = codec.decode(session_module.QueueAuthor, arena, author, null) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
            const mode = std.meta.stringToEnum(protocol.TurnMode, statement.column_text(2)) orelse
                continue;
            var time_buffer: [24]u8 = undefined;
            try queue.append(arena, .{
                .id = saved.item,
                .author = saved.author,
                .text = try arena.dupe(u8, statement.column_text(1)),
                .mode = mode,
                .at = try arena.dupe(u8, session_module.rfc3339_ms(&time_buffer, statement.column_int(3))),
                .image_count = std.math.cast(u8, statement.column_int(4)) orelse continue,
            });
        }
    }

    var writer: std.Io.Writer.Allocating = .init(arena);
    try codec.encode(&writer.writer, protocol.QueueResult{ .queue = queue.items });
    host.reply_raw(h, ref, id, .result, writer.written());
}
