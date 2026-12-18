//! Collapsible "Credential pool & failover" section embedded at the bottom of
//! `Settings > Providers`. Manages multi-key / multi-subscription slots, explicit
//! failover rules, and `SafetyCap` safety rails over `x-ymir/providers/pool`.
//! Raw secrets are never stored in display state or drawn to the UI buffer.

const std = @import("std");
const titan = @import("titan");
const elements = titan.elements;
const div = elements.div;
const ymir_client = @import("ymir_client");
const controls = @import("settings_controls.zig");
const PageColumn = titan.components.PageColumn;
const SectionHeader = titan.components.SectionHeader;
const SettingsRow = titan.components.SettingsRow;

const wire = ymir_client.wire;
const TextBuffer = titan.TextField.TextBuffer;

pub const Error = titan.context.Error;

pub const SLOTS_MAX: usize = 64;
pub const RULES_MAX: usize = 64;
pub const ID_BYTES_MAX: usize = 128;
pub const PROVIDER_BYTES_MAX: usize = 64;
pub const MODEL_BYTES_MAX: usize = 128;
pub const BATCH_BYTES_MAX: usize = 64;
pub const SECRET_BYTES_MAX: usize = 512;
pub const HINT_BYTES_MAX: usize = 32;
pub const ERR_BYTES_MAX: usize = 160;
pub const MSG_BYTES_MAX: usize = 160;
pub const PRIO_BYTES_MAX: usize = 16;

const FIELD_WIDTH: f32 = 220;
const FIELD_COUNT: usize = 10;

const FAILOVER_NOTE =
    "Unconfigured escalation is off. Nets pick policies by name only and never store raw keys.";
const UNSUPPORTED_NOTE = "Credential pool is not supported by this server.";

pub const Call = union(enum) {
    list,
    add_slot,
    remove_slot: u8,
    clear_auth: u8,
    add_failover,
    remove_failover: u8,
    set_safety_cap,
    import_env,
};

pub const SlotRow = struct {
    id_bytes: [ID_BYTES_MAX]u8 = @splat(0),
    id_len: u8 = 0,
    provider_bytes: [PROVIDER_BYTES_MAX]u8 = @splat(0),
    provider_len: u8 = 0,
    kind: wire.PoolSlotKind = .api_key,
    batch_bytes: [BATCH_BYTES_MAX]u8 = @splat(0),
    batch_len: u8 = 0,
    priority: i32 = 0,
    active_leases: i64 = 0,
    cooldown_until_ms: i64 = 0,
    auth_failed: bool = false,
    hint_bytes: [HINT_BYTES_MAX]u8 = @splat(0),
    hint_len: u8 = 0,
    err_bytes: [ERR_BYTES_MAX]u8 = @splat(0),
    err_len: u8 = 0,

    pub fn id(row: *const SlotRow) []const u8 {
        return row.id_bytes[0..row.id_len];
    }

    pub fn provider(row: *const SlotRow) []const u8 {
        return row.provider_bytes[0..row.provider_len];
    }

    pub fn batch(row: *const SlotRow) []const u8 {
        return row.batch_bytes[0..row.batch_len];
    }

    pub fn hint(row: *const SlotRow) []const u8 {
        return row.hint_bytes[0..row.hint_len];
    }

    pub fn last_error(row: *const SlotRow) []const u8 {
        return row.err_bytes[0..row.err_len];
    }
};

pub const RuleRow = struct {
    scope_kind: wire.PoolScopeKind = .batch,
    scope_key_bytes: [ID_BYTES_MAX]u8 = @splat(0),
    scope_key_len: u8 = 0,
    priority: i32 = 0,
    provider_bytes: [PROVIDER_BYTES_MAX]u8 = @splat(0),
    provider_len: u8 = 0,
    model_bytes: [MODEL_BYTES_MAX]u8 = @splat(0),
    model_len: u8 = 0,
    effort: wire.PoolEffort = .medium,
    batch_bytes: [BATCH_BYTES_MAX]u8 = @splat(0),
    batch_len: u8 = 0,

    pub fn scope_key(row: *const RuleRow) []const u8 {
        return row.scope_key_bytes[0..row.scope_key_len];
    }

    pub fn provider(row: *const RuleRow) []const u8 {
        return row.provider_bytes[0..row.provider_len];
    }

    pub fn model(row: *const RuleRow) []const u8 {
        return row.model_bytes[0..row.model_len];
    }

    pub fn batch(row: *const RuleRow) []const u8 {
        return row.batch_bytes[0..row.batch_len];
    }
};

pub const Pool = struct {
    /// Collapsed by default so existing Providers page layouts stay unchanged.
    expanded: bool = false,
    loaded: bool = false,
    asked: bool = false,
    unsupported: bool = false,
    wanted: ?Call = null,

    slots: [SLOTS_MAX]SlotRow = @splat(.{}),
    slot_count: u8 = 0,
    rules: [RULES_MAX]RuleRow = @splat(.{}),
    rule_count: u8 = 0,

    // Safety rails (SafetyCap)
    max_effort: wire.PoolEffort = .xhigh,
    allow_provider_escalation: bool = false,
    allow_cross_tier_model_escalation: bool = false,

    // Add slot form
    slot_id_bytes: [ID_BYTES_MAX]u8 = @splat(0),
    slot_id_len: u32 = 0,
    slot_provider_bytes: [PROVIDER_BYTES_MAX]u8 = @splat(0),
    slot_provider_len: u32 = 0,
    slot_kind: wire.PoolSlotKind = .api_key,
    slot_batch_bytes: [BATCH_BYTES_MAX]u8 = @splat(0),
    slot_batch_len: u32 = 0,
    slot_prio_bytes: [PRIO_BYTES_MAX]u8 = @splat(0),
    slot_prio_len: u32 = 0,
    slot_secret_bytes: [SECRET_BYTES_MAX + 1]u8 = @splat(0),
    slot_secret_len: u32 = 0,

    // Snapshot of secret submitted to link (wiped right after take)
    pending_secret_bytes: [SECRET_BYTES_MAX]u8 = @splat(0),
    pending_secret_len: u32 = 0,

    // Add failover rule form
    rule_scope: wire.PoolScopeKind = .batch,
    rule_key_bytes: [ID_BYTES_MAX]u8 = @splat(0),
    rule_key_len: u32 = 0,
    rule_prio_bytes: [PRIO_BYTES_MAX]u8 = @splat(0),
    rule_prio_len: u32 = 0,
    rule_provider_bytes: [PROVIDER_BYTES_MAX]u8 = @splat(0),
    rule_provider_len: u32 = 0,
    rule_model_bytes: [MODEL_BYTES_MAX]u8 = @splat(0),
    rule_model_len: u32 = 0,
    rule_effort: wire.PoolEffort = .medium,
    rule_batch_bytes: [BATCH_BYTES_MAX]u8 = @splat(0),
    rule_batch_len: u32 = 0,

    // Status message
    message_bytes: [MSG_BYTES_MAX]u8 = @splat(0),
    message_len: u8 = 0,
    message_is_error: bool = false,

    field_ids: [FIELD_COUNT]titan.Id = @splat(.none),

    pub fn has_focused_field(pool: *const Pool, focus: titan.Id) bool {
        if (!pool.expanded or focus == .none) return false;
        for (pool.field_ids) |fid| {
            if (fid == focus) return true;
        }
        return false;
    }

    pub fn take_call(pool: *Pool) ?Call {
        const next = pool.wanted;
        pool.wanted = null;
        return next;
    }

    pub fn clear_pending_secret(pool: *Pool) void {
        @memset(&pool.pending_secret_bytes, 0);
        pool.pending_secret_len = 0;
    }

    pub fn clear_slot_secret(pool: *Pool) void {
        @memset(&pool.slot_secret_bytes, 0);
        pool.slot_secret_len = 0;
    }

    pub fn slot_id(pool: *const Pool) []const u8 {
        return std.mem.trim(u8, pool.slot_id_bytes[0..pool.slot_id_len], " \t\r\n");
    }

    pub fn slot_provider(pool: *const Pool) []const u8 {
        return std.mem.trim(u8, pool.slot_provider_bytes[0..pool.slot_provider_len], " \t\r\n");
    }

    pub fn slot_batch(pool: *const Pool) []const u8 {
        return std.mem.trim(u8, pool.slot_batch_bytes[0..pool.slot_batch_len], " \t\r\n");
    }

    pub fn slot_priority(pool: *const Pool) i32 {
        const raw = std.mem.trim(u8, pool.slot_prio_bytes[0..pool.slot_prio_len], " \t\r\n");
        if (raw.len == 0) return 0;
        return std.fmt.parseInt(i32, raw, 10) catch 0;
    }

    pub fn pending_secret(pool: *const Pool) []const u8 {
        return pool.pending_secret_bytes[0..pool.pending_secret_len];
    }

    pub fn rule_key(pool: *const Pool) []const u8 {
        return std.mem.trim(u8, pool.rule_key_bytes[0..pool.rule_key_len], " \t\r\n");
    }

    pub fn rule_priority(pool: *const Pool) i32 {
        const raw = std.mem.trim(u8, pool.rule_prio_bytes[0..pool.rule_prio_len], " \t\r\n");
        if (raw.len == 0) return 0;
        return std.fmt.parseInt(i32, raw, 10) catch 0;
    }

    pub fn rule_provider(pool: *const Pool) []const u8 {
        return std.mem.trim(u8, pool.rule_provider_bytes[0..pool.rule_provider_len], " \t\r\n");
    }

    pub fn rule_model(pool: *const Pool) []const u8 {
        return std.mem.trim(u8, pool.rule_model_bytes[0..pool.rule_model_len], " \t\r\n");
    }

    pub fn rule_batch(pool: *const Pool) []const u8 {
        return std.mem.trim(u8, pool.rule_batch_bytes[0..pool.rule_batch_len], " \t\r\n");
    }

    pub fn message(pool: *const Pool) []const u8 {
        return pool.message_bytes[0..pool.message_len];
    }

    pub fn set_unsupported(pool: *Pool) void {
        pool.asked = false;
        pool.loaded = true;
        pool.unsupported = true;
        pool.clear_pending_secret();
        pool.set_message(UNSUPPORTED_NOTE, false);
    }

    pub fn apply_error(pool: *Pool, text: []const u8) void {
        pool.asked = false;
        pool.loaded = true;
        pool.clear_pending_secret();
        pool.set_message(if (text.len > 0) text else "Credential pool request failed", true);
    }

    pub fn apply(pool: *Pool, result: wire.PoolResult) void {
        pool.asked = false;
        pool.loaded = true;
        pool.unsupported = false;
        pool.clear_pending_secret();

        const sc = @min(result.slots.len, SLOTS_MAX);
        pool.slot_count = @intCast(sc);
        for (result.slots[0..sc], 0..) |src, idx| {
            var dst: SlotRow = .{};
            dst.id_len = copy_bounded(&dst.id_bytes, src.id);
            dst.provider_len = copy_bounded(&dst.provider_bytes, src.provider);
            dst.kind = src.kind;
            dst.batch_len = copy_bounded(&dst.batch_bytes, src.batch);
            dst.priority = src.priority;
            dst.active_leases = src.active_leases;
            dst.cooldown_until_ms = src.cooldown_until_ms;
            dst.auth_failed = src.auth_failed;
            dst.hint_len = copy_bounded(&dst.hint_bytes, src.credential_hint);
            dst.err_len = copy_bounded(&dst.err_bytes, src.last_error);
            pool.slots[idx] = dst;
        }

        const rc = @min(result.rules.len, RULES_MAX);
        pool.rule_count = @intCast(rc);
        for (result.rules[0..rc], 0..) |src, idx| {
            var dst: RuleRow = .{};
            dst.scope_kind = src.scope_kind;
            dst.scope_key_len = copy_bounded(&dst.scope_key_bytes, src.scope_key);
            dst.priority = src.priority;
            dst.provider_len = copy_bounded(&dst.provider_bytes, src.provider);
            dst.model_len = copy_bounded(&dst.model_bytes, src.model);
            dst.effort = src.effort;
            dst.batch_len = copy_bounded(&dst.batch_bytes, src.batch);
            pool.rules[idx] = dst;
        }

        pool.max_effort = result.safety_cap.max_effort;
        pool.allow_provider_escalation = result.safety_cap.allow_provider_escalation;
        pool.allow_cross_tier_model_escalation =
            result.safety_cap.allow_cross_tier_model_escalation;

        pool.set_message(result.message, false);
    }

    pub fn ask(pool: *Pool, call: Call) void {
        pool.asked = true;
        pool.wanted = call;
    }

    pub fn request_list(pool: *Pool) void {
        if (!pool.loaded and !pool.asked and !pool.unsupported) {
            pool.ask(.list);
        }
    }

    /// Queues an `add_slot` for a `claude-subscription` OAuth account from Settings.
    pub fn submit_subscription_account(pool: *Pool, label: []const u8, token: []const u8) bool {
        const clean_label = std.mem.trim(u8, label, " \t\r\n");
        const clean_token = std.mem.trim(u8, token, " \t\r\n");
        if (clean_label.len == 0 or clean_token.len == 0) {
            pool.set_message("Account label and OAuth token are required", true);
            return false;
        }
        if (clean_token.len > SECRET_BYTES_MAX) {
            pool.set_message("OAuth token exceeds maximum length", true);
            return false;
        }
        const id_n = @min(clean_label.len, ID_BYTES_MAX);
        @memcpy(pool.slot_id_bytes[0..id_n], clean_label[0..id_n]);
        pool.slot_id_len = @intCast(id_n);
        const prov = "claude-subscription";
        @memcpy(pool.slot_provider_bytes[0..prov.len], prov);
        pool.slot_provider_len = prov.len;
        pool.slot_kind = .oauth_token;
        pool.slot_batch_len = 0;
        pool.slot_prio_len = 0;
        @memcpy(pool.pending_secret_bytes[0..clean_token.len], clean_token);
        pool.pending_secret_len = @intCast(clean_token.len);
        pool.clear_slot_secret();
        pool.ask(.add_slot);
        return true;
    }

    fn set_message(pool: *Pool, text: []const u8, is_error: bool) void {
        pool.message_len = copy_bounded(&pool.message_bytes, text);
        pool.message_is_error = is_error;
    }

    fn submit_add_slot(pool: *Pool) void {
        const secret = std.mem.trim(u8, pool.slot_secret_bytes[0..pool.slot_secret_len], " \t\r\n");
        if (pool.slot_id().len == 0 or pool.slot_provider().len == 0 or secret.len == 0) {
            pool.set_message("Slot ID, Provider, and Secret are required", true);
            return;
        }
        if (secret.len > SECRET_BYTES_MAX) {
            pool.set_message("Secret exceeds maximum length", true);
            return;
        }
        @memcpy(pool.pending_secret_bytes[0..secret.len], secret);
        pool.pending_secret_len = @intCast(secret.len);
        pool.clear_slot_secret();
        pool.ask(.add_slot);
    }

    fn submit_add_failover(pool: *Pool) void {
        if (pool.rule_key().len == 0 or pool.rule_provider().len == 0 or
            pool.rule_model().len == 0)
        {
            pool.set_message("Scope key, Provider, and Model are required", true);
            return;
        }
        pool.ask(.add_failover);
    }
};

fn copy_bounded(dst: []u8, src: []const u8) u8 {
    const n = @min(dst.len, src.len);
    var end = n;
    while (end > 0 and end < src.len and (src[end] & 0xc0) == 0x80) end -= 1;
    @memcpy(dst[0..end], src[0..end]);
    return @intCast(end);
}

/// Draws the collapsible "Credential pool & failover" section at the bottom of Providers.
pub fn draw(ctx: *titan.Context, pool: *Pool) Error!void {
    const toggle_label = if (pool.expanded)
        "Hide credential pool & failover"
    else
        "Manage credential pool & failover";

    const toggle_row = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).gap(.sm)
        .items_center());
    if (try titan.Button.wide(ctx, @src(), toggle_label, .{
        .tag = "pool_toggle",
        .variant = .subtle,
    })) {
        pool.expanded = !pool.expanded;
        if (pool.expanded and !pool.loaded and !pool.asked and !pool.unsupported) {
            pool.ask(.list);
        }
        ctx.refresh(@src());
    }
    toggle_row.end(ctx);

    if (!pool.expanded) return;

    if (!pool.loaded and !pool.asked and !pool.unsupported) {
        pool.ask(.list);
    }

    try SectionHeader.new("Credential pool & failover").tag("pool_section").show(ctx, @src());

    if (pool.unsupported) {
        try controls.note(ctx, @src(), UNSUPPORTED_NOTE, .{
            .tag = "pool_unsupported",
            .color = .muted,
        });
        return;
    }

    if (!pool.loaded) {
        _ = try titan.label(ctx, @src(), "Loading credential pool…", .{
            .tag = "pool_loading",
            .color = .muted,
            .wrap = .none,
        });
        return;
    }

    try draw_slots(ctx, pool);
    try draw_add_slot_form(ctx, pool);
    try draw_failover_rules(ctx, pool);
    try draw_safety_rails(ctx, pool);

    const msg = pool.message();
    if (msg.len > 0) {
        try controls.note(ctx, @src(), msg, .{
            .tag = "pool_message",
            .color = if (pool.message_is_error) .danger else .muted,
        });
    }
}

pub fn is_claude_subscription_slot(slot: *const SlotRow) bool {
    const prov = slot.provider();
    if (std.mem.eql(u8, prov, "claude-subscription")) return true;
    return std.mem.eql(u8, prov, "anthropic") and slot.kind == .oauth_token;
}

pub fn kind_label(kind: wire.PoolSlotKind) []const u8 {
    return switch (kind) {
        .api_key => "API key",
        .oauth_token => "OAuth account",
        .cli_account => "CLI account",
    };
}

pub fn format_slot_status(slot: *const SlotRow, now_ms: i64, buf: []u8) []const u8 {
    if (slot.auth_failed) return "Auth required";
    if (slot.cooldown_until_ms > now_ms) {
        const rem_ms = slot.cooldown_until_ms - now_ms;
        if (rem_ms < 60_000) return "Window reopens in <1m";
        const total_min = @divFloor(rem_ms + 59_999, 60_000);
        const hours = @divFloor(total_min, 60);
        const mins = @mod(total_min, 60);
        if (hours > 0) {
            return std.fmt.bufPrint(buf, "Window reopens in {d}h {d}m", .{ hours, mins }) catch
                "Window limit";
        }
        return std.fmt.bufPrint(buf, "Window reopens in {d}m", .{mins}) catch "Window limit";
    }
    if (slot.active_leases > 0) return "Active";
    return "Ready";
}

pub fn format_slot_description(slot: *const SlotRow, now_ms: i64, buf: []u8) []const u8 {
    var status_buf: [64]u8 = undefined;
    const status_text = format_slot_status(slot, now_ms, &status_buf);
    var writer: std.Io.Writer = .fixed(buf);
    writer.print("{s} · {s} · {s}", .{
        slot.provider(),
        kind_label(slot.kind),
        status_text,
    }) catch return slot.provider();
    if (slot.kind == .api_key and slot.hint().len > 0) {
        writer.print(" · {s}", .{slot.hint()}) catch return writer.buffered();
    }
    if (slot.batch().len > 0) {
        writer.print(" · batch {s}", .{slot.batch()}) catch return writer.buffered();
    }
    if (slot.priority != 0) {
        writer.print(" · prio {d}", .{slot.priority}) catch return writer.buffered();
    }
    return writer.buffered();
}

fn draw_slots(ctx: *titan.Context, pool: *Pool) Error!void {
    _ = try titan.label(ctx, @src(), "Credential slots", .{
        .role = .small,
        .color = .accent,
    });
    if (pool.slot_count == 0) {
        try controls.note(ctx, @src(), "No credential slots configured yet.", .{
            .tag = "pool_slots_empty",
            .color = .muted,
        });
        return;
    }
    const now_ms: i64 = @intCast(ctx.now_ms);
    for (pool.slots[0..pool.slot_count], 0..) |*slot, idx| {
        const slot_idx: u8 = @intCast(idx);
        var desc_buf: [256]u8 = undefined;
        const desc = format_slot_description(slot, now_ms, &desc_buf);

        _ = try SettingsRow.new(slot.id())
            .key(.{ .number = idx })
            .description(desc)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);

        if (slot.auth_failed) {
            if (try titan.Button.wide(ctx, @src(), "Clear auth", .{
                .key = .{ .number = idx },
                .tag = "pool_slot_clear_auth",
                .variant = .subtle,
                .disabled = pool.asked,
            })) {
                pool.ask(.{ .clear_auth = slot_idx });
                ctx.refresh(@src());
            }
        }
        if (try titan.Button.wide(ctx, @src(), "Remove", .{
            .key = .{ .number = idx },
            .tag = "pool_slot_remove",
            .variant = .subtle,
            .disabled = pool.asked,
        })) {
            pool.ask(.{ .remove_slot = slot_idx });
            ctx.refresh(@src());
        }
    }
}

fn draw_add_slot_form(ctx: *titan.Context, pool: *Pool) Error!void {
    _ = try titan.label(ctx, @src(), "Add credential slot", .{
        .role = .small,
        .color = .accent,
    });
    _ = try pool_field(
        ctx,
        pool,
        0,
        "Slot ID",
        "Unique name such as anthropic:work-1",
        "pool_slot_id",
        &pool.slot_id_bytes,
        &pool.slot_id_len,
        "anthropic:key-1",
        false,
    );
    _ = try pool_field(
        ctx,
        pool,
        1,
        "Provider",
        "Provider id (e.g. claude-subscription, anthropic, openai)",
        "pool_slot_provider",
        &pool.slot_provider_bytes,
        &pool.slot_provider_len,
        if (pool.slot_kind == .oauth_token) "claude-subscription" else "anthropic",
        false,
    );
    try draw_slot_kind_selector(ctx, pool);
    _ = try pool_field(
        ctx,
        pool,
        2,
        "Batch",
        "Optional workload batch name (e.g. impl-medium)",
        "pool_slot_batch",
        &pool.slot_batch_bytes,
        &pool.slot_batch_len,
        "impl-medium",
        false,
    );
    _ = try pool_field(
        ctx,
        pool,
        3,
        "Priority",
        "Lower numbers are acquired first (default 0)",
        "pool_slot_priority",
        &pool.slot_prio_bytes,
        &pool.slot_prio_len,
        "0",
        false,
    );
    const secret_submitted = try pool_field(
        ctx,
        pool,
        4,
        "Secret",
        "API key, OAuth token, or CLI profile reference (hidden)",
        "pool_slot_secret",
        &pool.slot_secret_bytes,
        &pool.slot_secret_len,
        "sk-...",
        true,
    );
    if (secret_submitted and !pool.asked) {
        pool.submit_add_slot();
        ctx.refresh(@src());
    }

    const row = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).gap(.sm)
        .items_center());
    defer row.end(ctx);
    if (try titan.Button.wide(ctx, @src(), "Add slot", .{
        .tag = "pool_add_slot",
        .variant = .secondary,
        .disabled = pool.asked,
    })) {
        pool.submit_add_slot();
        ctx.refresh(@src());
    }
    if (try titan.Button.wide(ctx, @src(), "Import env keys", .{
        .tag = "pool_import_env",
        .variant = .subtle,
        .disabled = pool.asked,
    })) {
        pool.ask(.import_env);
        ctx.refresh(@src());
    }
}

fn draw_slot_kind_selector(ctx: *titan.Context, pool: *Pool) Error!void {
    _ = try SettingsRow.new("Kind")
        .key(.{ .text = "pool_slot_kind" })
        .description("Authentication backing type for this slot")
        .begin(ctx, @src());
    defer SettingsRow.end(ctx);

    const kinds = [_]wire.PoolSlotKind{ .api_key, .oauth_token, .cli_account };
    for (kinds, 0..) |kind, idx| {
        const selected = pool.slot_kind == kind;
        if (try titan.Button.wide(ctx, @src(), kind_label(kind), .{
            .key = .{ .number = idx },
            .tag = @tagName(kind),
            .on = selected,
        })) {
            pool.slot_kind = kind;
            ctx.refresh(@src());
        }
    }
}

fn draw_failover_rules(ctx: *titan.Context, pool: *Pool) Error!void {
    _ = try titan.label(ctx, @src(), "Failover rules", .{
        .role = .small,
        .color = .accent,
    });
    try controls.note(ctx, @src(), FAILOVER_NOTE, .{
        .tag = "pool_failover_note",
        .color = .muted,
    });
    if (pool.rule_count == 0) {
        try controls.note(ctx, @src(), "No failover rules configured.", .{
            .tag = "pool_rules_empty",
            .color = .muted,
        });
    } else {
        for (pool.rules[0..pool.rule_count], 0..) |*rule, idx| {
            const rule_idx: u8 = @intCast(idx);
            var title_buf: [200]u8 = undefined;
            const title = std.fmt.bufPrint(
                &title_buf,
                "{s}:{s} (#{d})",
                .{ @tagName(rule.scope_kind), rule.scope_key(), rule.priority },
            ) catch rule.scope_key();
            var desc_buf: [256]u8 = undefined;
            const desc = std.fmt.bufPrint(
                &desc_buf,
                "-> {s}/{s} ({s}) [{s}]",
                .{
                    rule.provider(),
                    rule.model(),
                    @tagName(rule.effort),
                    if (rule.batch().len > 0) rule.batch() else "-",
                },
            ) catch rule.model();

            _ = try SettingsRow.new(title)
                .key(.{ .number = idx })
                .description(desc)
                .begin(ctx, @src());
            defer SettingsRow.end(ctx);

            if (try titan.Button.wide(ctx, @src(), "Remove", .{
                .key = .{ .number = idx },
                .tag = "pool_rule_remove",
                .variant = .subtle,
                .disabled = pool.asked,
            })) {
                pool.ask(.{ .remove_failover = rule_idx });
                ctx.refresh(@src());
            }
        }
    }

    try draw_rule_scope_selector(ctx, pool);
    _ = try pool_field(
        ctx,
        pool,
        5,
        "Scope key",
        "Slot id, batch name, or model:effort key",
        "pool_rule_key",
        &pool.rule_key_bytes,
        &pool.rule_key_len,
        "impl-medium",
        false,
    );
    _ = try pool_field(
        ctx,
        pool,
        6,
        "Rule priority",
        "Order within this scope (0 runs first)",
        "pool_rule_priority",
        &pool.rule_prio_bytes,
        &pool.rule_prio_len,
        "0",
        false,
    );
    _ = try pool_field(
        ctx,
        pool,
        7,
        "Target provider",
        "Fallback provider id",
        "pool_rule_provider",
        &pool.rule_provider_bytes,
        &pool.rule_provider_len,
        "openai",
        false,
    );
    _ = try pool_field(
        ctx,
        pool,
        8,
        "Target model",
        "Fallback model id",
        "pool_rule_model",
        &pool.rule_model_bytes,
        &pool.rule_model_len,
        "gpt-5",
        false,
    );
    try draw_rule_effort_selector(ctx, pool);
    _ = try pool_field(
        ctx,
        pool,
        9,
        "Target batch",
        "Optional target batch name",
        "pool_rule_batch",
        &pool.rule_batch_bytes,
        &pool.rule_batch_len,
        "",
        false,
    );
    const row = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).gap(.sm)
        .items_center());
    defer row.end(ctx);
    if (try titan.Button.wide(ctx, @src(), "Add rule", .{
        .tag = "pool_add_rule",
        .variant = .subtle,
        .disabled = pool.asked,
    })) {
        pool.submit_add_failover();
        ctx.refresh(@src());
    }
}

fn draw_rule_scope_selector(ctx: *titan.Context, pool: *Pool) Error!void {
    _ = try SettingsRow.new("Scope")
        .key(.{ .text = "pool_rule_scope" })
        .description("Rule match level (slot, batch, or model_effort)")
        .begin(ctx, @src());
    defer SettingsRow.end(ctx);

    const scopes = [_]wire.PoolScopeKind{ .slot, .batch, .model_effort };
    for (scopes, 0..) |scope, idx| {
        if (try titan.Button.wide(ctx, @src(), @tagName(scope), .{
            .key = .{ .number = idx },
            .tag = @tagName(scope),
            .on = pool.rule_scope == scope,
        })) {
            pool.rule_scope = scope;
            ctx.refresh(@src());
        }
    }
}

fn draw_rule_effort_selector(ctx: *titan.Context, pool: *Pool) Error!void {
    _ = try SettingsRow.new("Target effort")
        .key(.{ .text = "pool_rule_effort" })
        .description("Effort ceiling for this fallback target")
        .begin(ctx, @src());
    defer SettingsRow.end(ctx);

    const efforts = [_]wire.PoolEffort{ .low, .medium, .high, .xhigh };
    for (efforts, 0..) |effort, idx| {
        if (try titan.Button.wide(ctx, @src(), @tagName(effort), .{
            .key = .{ .number = idx },
            .tag = @tagName(effort),
            .on = pool.rule_effort == effort,
        })) {
            pool.rule_effort = effort;
            ctx.refresh(@src());
        }
    }
}

fn draw_safety_rails(ctx: *titan.Context, pool: *Pool) Error!void {
    _ = try titan.label(ctx, @src(), "Safety rails (SafetyCap)", .{
        .role = .small,
        .color = .accent,
    });

    {
        _ = try SettingsRow.new("Max effort")
            .key(.{ .text = "pool_cap_max_effort" })
            .description("Hard effort ceiling enforced across all failover and Net routing")
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);

        const efforts = [_]wire.PoolEffort{ .low, .medium, .high, .xhigh };
        for (efforts, 0..) |effort, idx| {
            if (try titan.Button.wide(ctx, @src(), @tagName(effort), .{
                .key = .{ .number = idx },
                .tag = @tagName(effort),
                .on = pool.max_effort == effort,
            })) {
                pool.max_effort = effort;
                ctx.refresh(@src());
            }
        }
    }

    {
        _ = try SettingsRow.new("Allow provider escalation")
            .key(.{ .text = "pool_cap_provider_esc" })
            .description("Allow failover to cross to another provider (off by default)")
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);

        const label = if (pool.allow_provider_escalation) "On" else "Off";
        _ = try titan.Toggle.draw(
            ctx,
            @src(),
            label,
            &pool.allow_provider_escalation,
            .{ .tag = "pool_toggle_provider_esc" },
        );
    }

    {
        _ = try SettingsRow.new("Allow cross-tier model escalation")
            .key(.{ .text = "pool_cap_cross_tier" })
            .description("Allow failover to a higher model tier (off by default)")
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);

        const label = if (pool.allow_cross_tier_model_escalation) "On" else "Off";
        _ = try titan.Toggle.draw(
            ctx,
            @src(),
            label,
            &pool.allow_cross_tier_model_escalation,
            .{ .tag = "pool_toggle_cross_tier" },
        );
    }

    const row = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).gap(.sm)
        .items_center());
    defer row.end(ctx);
    if (try titan.Button.wide(ctx, @src(), "Save safety rails", .{
        .tag = "pool_save_cap",
        .variant = .secondary,
        .disabled = pool.asked,
    })) {
        pool.ask(.set_safety_cap);
        ctx.refresh(@src());
    }
}

fn pool_field(
    ctx: *titan.Context,
    pool: *Pool,
    slot: usize,
    title: []const u8,
    note: []const u8,
    tag: []const u8,
    bytes: []u8,
    len: *u32,
    hint: []const u8,
    mask: bool,
) Error!bool {
    _ = try SettingsRow.new(title).key(.{ .text = tag }).description(note).begin(ctx, @src());
    defer SettingsRow.end(ctx);

    var buffer: TextBuffer = .{ .bytes = bytes, .len = len.* };
    const typed = try titan.TextField.new(.{ .text = tag }).value(&buffer)
        .tag(tag)
        .placeholder(hint)
        .presentation(if (mask) .password else .plain)
        .width(.{ .fixed = controls.px(ctx, FIELD_WIDTH, 30) })
        .fill(if (ctx.metrics.unit == .pixel) ctx.options.theme.title_fill else null)
        .show(ctx, @src());
    len.* = buffer.len;
    if (slot < pool.field_ids.len) pool.field_ids[slot] = typed.id;
    return typed.submitted;
}

const testing = std.testing;

const PoolProbe = struct {
    pool: *Pool,

    pub fn run(probe: PoolProbe, ctx: *titan.Context) Error!void {
        _ = try PageColumn.new().max_width(null).begin(ctx, @src());
        defer PageColumn.end(ctx);
        try draw(ctx, probe.pool);
    }
};

test "settings_pool: collapsed by default, expands, masks hints, and dispatches CRUD calls" {
    // no reference test: new Settings > Providers credential pool UI section
    var pool: Pool = .{};
    const ctx = try titan.Context.create(testing.allocator, .{});
    defer ctx.destroy(testing.allocator);
    var screen: titan.testing.Testing = .init(testing.allocator, .cells(100, 60));
    defer screen.deinit();
    const probe: PoolProbe = .{ .pool = &pool };

    // Collapsed by default: no RPC call emitted on initial draw.
    _ = try screen.settle(ctx, probe);
    try testing.expect(!pool.expanded);
    try testing.expectEqual(@as(?Call, null), pool.take_call());

    // Clicking the toggle button expands the section and requests `.list`.
    try screen.click_tag(ctx, "pool_toggle");
    _ = try screen.settle(ctx, probe);
    try testing.expect(pool.expanded);
    try testing.expectEqual(@as(?Call, .list), pool.take_call());

    // Apply a server response with masked hint, auth failure, rule, and safety cap.
    pool.apply(.{
        .slots = &.{
            .{
                .id = "ant-1",
                .provider = "anthropic",
                .kind = .api_key,
                .batch = "impl-medium",
                .priority = 1,
                .active_leases = 2,
                .auth_failed = true,
                .credential_hint = "...9876",
            },
        },
        .rules = &.{
            .{
                .scope_kind = .batch,
                .scope_key = "impl-medium",
                .priority = 0,
                .provider = "openai",
                .model = "gpt-5",
                .effort = .medium,
                .batch = "backup",
            },
        },
        .safety_cap = .{
            .max_effort = .high,
            .allow_provider_escalation = false,
            .allow_cross_tier_model_escalation = false,
        },
        .message = "Loaded",
    });

    _ = try screen.settle(ctx, probe);
    try testing.expectEqual(wire.PoolEffort.high, pool.max_effort);
    try testing.expect(std.mem.find(u8, screen.recorded(), "...9876") != null);
    try testing.expect(std.mem.find(u8, screen.recorded(), "Auth required") != null);

    // Clear auth button dispatches `.clear_auth`.
    try screen.click_tag(ctx, "pool_slot_clear_auth");
    _ = try screen.settle(ctx, probe);
    try testing.expectEqual(@as(?Call, .{ .clear_auth = 0 }), pool.take_call());
    pool.asked = false;

    // Submit add_slot clears secret field and queues `.add_slot` with pending_secret.
    @memcpy(pool.slot_id_bytes[0..5], "oai-1");
    pool.slot_id_len = 5;
    @memcpy(pool.slot_provider_bytes[0..6], "openai");
    pool.slot_provider_len = 6;
    @memcpy(pool.slot_secret_bytes[0..14], "sk-secret-1234");
    pool.slot_secret_len = 14;
    pool.submit_add_slot();
    try testing.expectEqual(@as(u32, 0), pool.slot_secret_len);
    try testing.expectEqualStrings("sk-secret-1234", pool.pending_secret());
    try testing.expectEqual(@as(?Call, .add_slot), pool.take_call());
    pool.clear_pending_secret();
    try testing.expectEqual(@as(usize, 0), pool.pending_secret().len);

    // Unsupported server shows muted note cleanly.
    pool.set_unsupported();
    _ = try screen.settle(ctx, probe);
    try testing.expect(pool.unsupported);
    try testing.expectEqualStrings(UNSUPPORTED_NOTE, pool.message());
    try testing.expect(std.mem.find(u8, screen.recorded(), UNSUPPORTED_NOTE) != null);
}

test "settings_pool: slot descriptions show kind, active status, and window reopen time" {
    var buf: [256]u8 = undefined;
    const now_ms: i64 = 1_700_000_000_000;

    var active_slot: SlotRow = .{ .kind = .oauth_token, .active_leases = 1 };
    active_slot.provider_len = copy_bounded(&active_slot.provider_bytes, "claude-subscription");
    try testing.expect(is_claude_subscription_slot(&active_slot));
    try testing.expectEqualStrings(
        "claude-subscription · OAuth account · Active",
        format_slot_description(&active_slot, now_ms, &buf),
    );

    var limited_slot: SlotRow = .{
        .kind = .oauth_token,
        .cooldown_until_ms = now_ms + (3 * 60 + 25) * 60_000,
    };
    limited_slot.provider_len = copy_bounded(&limited_slot.provider_bytes, "anthropic");
    try testing.expect(is_claude_subscription_slot(&limited_slot));
    try testing.expectEqualStrings(
        "anthropic · OAuth account · Window reopens in 3h 25m",
        format_slot_description(&limited_slot, now_ms, &buf),
    );
}

test "settings_pool: refuses OAuth token longer than SECRET_BYTES_MAX" {
    var pool: Pool = .{};
    const long_tok: [SECRET_BYTES_MAX + 8]u8 = @splat('x');
    const ok = pool.submit_subscription_account("claude2", &long_tok);
    try testing.expect(!ok);
    try testing.expect(!pool.asked);
    try testing.expect(pool.message_is_error);
    try testing.expect(pool.message().len > 0);
    try testing.expectEqual(@as(usize, 0), pool.pending_secret().len);
}
