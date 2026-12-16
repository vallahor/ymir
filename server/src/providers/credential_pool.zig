//! Multi-key and multi-subscription credential pooling backed by SQLite WAL.
//!
//! Coordinates API keys, OAuth subscriptions, and CLI profiles across the main session and
//! parallel subagents through the shared pool in `<state>/global.db`. Tracks active leases
//! for load spread, short RPM/TPM cooldowns, 5-hour usage window exhaustion, and auth failures
//! requiring re-login. Supports explicit per-slot, per-batch, and per-(model, effort) failover
//! without unconfigured escalation, plus Settings safety caps over workflow routing intent.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const sqlite = @import("sqlite");
const thinking = struct {
    pub const Level = @import("types.zig").ThinkingLevel;
};
const descriptor = @import("descriptor.zig");

/// Returns the owned path of the pool shared by the CLI, Settings and runners.
pub fn pool_path(gpa: Allocator, state_root: []const u8) Allocator.Error![:0]u8 {
    return std.fs.path.joinZ(gpa, &.{ state_root, "global.db" });
}

/// Maximum credential slots held in one pool database.
pub const SLOTS_MAX: u32 = 256;
/// Maximum byte length of a slot identifier.
pub const ID_BYTES_MAX: u32 = 128;
/// Maximum byte length of a provider identifier.
pub const PROVIDER_BYTES_MAX: u32 = 64;
/// Maximum byte length of a model identifier.
pub const MODEL_BYTES_MAX: u32 = 128;
/// Maximum byte length of a batch name.
pub const BATCH_BYTES_MAX: u32 = 64;
/// Maximum byte length of a human-readable slot label.
pub const LABEL_BYTES_MAX: u32 = 128;
/// Maximum byte length of a credential secret or profile reference.
pub const SECRET_BYTES_MAX: u32 = 8192;
/// Maximum byte length stored in `last_error`.
pub const ERROR_BYTES_MAX: u32 = 512;
/// Maximum ordered failover targets per policy scope.
pub const FAILOVER_TARGETS_MAX: u32 = 32;
/// Maximum total failover rule rows stored in one pool database.
pub const FAILOVER_RULES_MAX: u32 = 512;
/// Maximum keys imported per provider from env variables.
pub const IMPORT_KEYS_MAX: u32 = 32;
/// Maximum allowed target rules in a Settings safety cap.
pub const ALLOWED_TARGETS_MAX: u32 = 64;
/// Maximum provider entries in a simple provider fallback chain.
pub const FALLBACK_CHAIN_MAX: u32 = 32;
/// Maximum bytes scanned from an error body during rate-limit classification.
pub const BODY_SCAN_MAX: usize = 4096;
/// Five-hour subscription window duration in milliseconds.
pub const WINDOW_5H_MS: i64 = 5 * 60 * 60 * 1000;
/// Reset horizon above which a rate limit is classified as a 5-hour window exhaustion (15 min).
pub const WINDOW_5H_THRESHOLD_MS: i64 = 15 * 60 * 1000;
/// Default short cooldown after HTTP 429 when no `Retry-After` header is present.
pub const DEFAULT_429_COOLDOWN_MS: i64 = 60_000;
/// Default cooldown for hard quota exhaustion when no reset timestamp is reported.
pub const DEFAULT_QUOTA_COOLDOWN_MS: i64 = 24 * 60 * 60 * 1000;
/// SQLite busy timeout in milliseconds for concurrent main and subagent access.
pub const BUSY_TIMEOUT_MS: u31 = 5_000;
/// Maximum columns inspected when checking additive schema upgrades.
const TABLE_INFO_COLUMNS_MAX: u32 = 64;

pub const Error = sqlite.Error || Allocator.Error || error{
    InvalidSlot,
    InvalidPolicy,
    TooManySlots,
    TooManyTargets,
    KeyTooLong,
    CorruptEnum,
    SlotConflict,
};

/// Backing authentication type of a credential slot.
pub const SlotKind = enum(u8) {
    api_key,
    oauth_sub,
    cli_profile,

    pub fn parse(text: []const u8) ?SlotKind {
        return std.meta.stringToEnum(SlotKind, text);
    }

    pub fn name(kind: SlotKind) []const u8 {
        return @tagName(kind);
    }
};

/// Classification of a provider refusal or rate-limit response.
pub const LimitKind = enum(u8) {
    none,
    short_rpm,
    window_5h,
    quota_exhausted,
    auth_required,
};

/// Scope key category for explicit failover policies.
pub const FailoverScopeKind = enum(u8) {
    slot,
    batch,
    model_effort,

    pub fn parse(text: []const u8) ?FailoverScopeKind {
        return std.meta.stringToEnum(FailoverScopeKind, text);
    }

    pub fn name(kind: FailoverScopeKind) []const u8 {
        return @tagName(kind);
    }
};

/// Input descriptor for creating or updating a credential slot.
pub const SlotInput = struct {
    id: []const u8,
    provider: []const u8,
    kind: SlotKind,
    batch: []const u8 = "",
    label: []const u8 = "",
    secret_ref: []const u8,
    priority: i32 = 0,
    enabled: bool = true,
};

/// Owned snapshot of one `credential_slot` row.
pub const Slot = struct {
    id: []u8,
    provider: []u8,
    kind: SlotKind,
    batch: []u8,
    label: []u8,
    secret_ref: []u8,
    priority: i32,
    enabled: bool,
    auth_failed: bool,
    cooldown_until_ms: i64,
    window_exhausted_until_ms: i64,
    last_used_ms: i64,
    active_leases: i32,
    last_error: []u8,

    pub fn deinit(slot: *Slot, gpa: Allocator) void {
        gpa.free(slot.id);
        gpa.free(slot.provider);
        gpa.free(slot.batch);
        gpa.free(slot.label);
        gpa.free(slot.secret_ref);
        gpa.free(slot.last_error);
        slot.* = undefined;
    }

    /// True when the slot is enabled, authenticated, and past all cooldown timestamps.
    pub fn is_healthy(slot: *const Slot, now_ms: i64) bool {
        if (!slot.enabled or slot.auth_failed) return false;
        return now_ms >= @max(slot.cooldown_until_ms, slot.window_exhausted_until_ms);
    }
};

/// Diagnostics returned when no healthy credential slot is available.
pub const Exhausted = struct {
    /// Earliest Unix ms when a cooling slot recovers; 0 if none exist or all need re-login.
    next_available_ms: i64 = 0,
    /// True when at least one enabled slot was skipped because `auth_failed = true`.
    has_auth_failed: bool = false,
    /// Total enabled slots inspected.
    slots_checked: u32 = 0,

    fn merge(into: *Exhausted, other: Exhausted) void {
        if (other.next_available_ms > 0) {
            if (into.next_available_ms == 0 or other.next_available_ms < into.next_available_ms) {
                into.next_available_ms = other.next_available_ms;
            }
        }
        if (other.has_auth_failed) into.has_auth_failed = true;
        into.slots_checked +|= other.slots_checked;
    }
};

/// Result of acquiring one credential slot.
pub const AcquireResult = union(enum) {
    acquired: Slot,
    all_exhausted: Exhausted,

    pub fn deinit(result: *AcquireResult, gpa: Allocator) void {
        switch (result.*) {
            .acquired => |*slot| slot.deinit(gpa),
            .all_exhausted => {},
        }
    }
};

/// One explicit failover destination. Empty `batch` or `slot_id` leaves that dimension open.
pub const FailoverTarget = struct {
    provider: []const u8,
    model: []const u8,
    effort: thinking.Level,
    batch: []const u8 = "",
    slot_id: []const u8 = "",
};

/// Owned copy of a persisted `FailoverTarget`.
pub const OwnedFailoverTarget = struct {
    provider: []u8,
    model: []u8,
    effort: thinking.Level,
    batch: []u8,
    slot_id: []u8,

    pub fn deinit(target: *OwnedFailoverTarget, gpa: Allocator) void {
        gpa.free(target.provider);
        gpa.free(target.model);
        gpa.free(target.batch);
        gpa.free(target.slot_id);
        target.* = undefined;
    }

    pub fn view(target: *const OwnedFailoverTarget) FailoverTarget {
        return .{
            .provider = target.provider,
            .model = target.model,
            .effort = target.effort,
            .batch = target.batch,
            .slot_id = target.slot_id,
        };
    }
};

/// Ordered failover targets bound to one scope (`slot`, `batch`, or `model_effort`).
pub const FailoverPolicy = struct {
    scope_kind: FailoverScopeKind,
    scope_key: []const u8,
    targets: []const FailoverTarget,
};

/// Scope lookup inputs for `select_with_fallback`.
/// Precedence is strictly: `slot_id` -> `batch` -> `(model, effort)`.
pub const SelectionScope = struct {
    slot_id: []const u8 = "",
    batch: []const u8 = "",
    model: []const u8 = "",
    effort: thinking.Level = .adaptive,
    pinned_slot_id: ?[]const u8 = null,
};

/// Successful selection from a configured failover policy or routing resolution.
pub const SelectedRoute = struct {
    slot: Slot,
    provider: []u8,
    model: []u8,
    effort: thinking.Level,
    batch: []u8,
    matched_scope: FailoverScopeKind,
    target_index: u32,
    reason: []u8,

    pub fn deinit(route: *SelectedRoute, gpa: Allocator) void {
        route.slot.deinit(gpa);
        gpa.free(route.provider);
        gpa.free(route.model);
        gpa.free(route.batch);
        gpa.free(route.reason);
        route.* = undefined;
    }
};

/// Result of selecting a failover route.
pub const FallbackSelection = union(enum) {
    selected: SelectedRoute,
    all_exhausted: Exhausted,

    pub fn deinit(sel: *FallbackSelection, gpa: Allocator) void {
        switch (sel.*) {
            .selected => |*route| route.deinit(gpa),
            .all_exhausted => {},
        }
    }
};

/// Result of walking a simple ordered provider fallback chain.
pub const ProviderChainSelection = union(enum) {
    selected: struct {
        slot: Slot,
        provider_index: u32,
        reason: []u8,

        pub fn deinit(self: *@This(), gpa: Allocator) void {
            self.slot.deinit(gpa);
            gpa.free(self.reason);
            self.* = undefined;
        }
    },
    all_exhausted: Exhausted,

    pub fn deinit(sel: *ProviderChainSelection, gpa: Allocator) void {
        switch (sel.*) {
            .selected => |*item| item.deinit(gpa),
            .all_exhausted => {},
        }
    }
};

/// One target rule permitted by the Settings safety cap.
/// Empty `model` matches any model on `provider`; empty `batch` matches any batch.
pub const AllowedTarget = struct {
    provider: []const u8,
    model: []const u8 = "",
    max_effort: thinking.Level = .xhigh,
    batch: []const u8 = "",
};

/// Hard safety ceiling owned exclusively by the Settings layer.
/// A workflow may narrow or reorder targets within this cap, never bypass or raise it.
pub const SafetyCap = struct {
    /// Global ceiling on effort across all targets.
    max_effort: thinking.Level = .xhigh,
    /// Explicit allow-list of `(provider, model, max_effort, batch)` rules.
    allowed_targets: []const AllowedTarget = &.{},
    /// When true, every target must match an entry in `allowed_targets`.
    require_allowlist: bool = false,
    /// Optional list of permitted batch names; empty allows any batch matched by rules.
    allowed_batches: []const []const u8 = &.{},
    /// Whether failover may cross to a different provider than requested.
    allow_provider_escalation: bool = false,
    /// Whether failover may escalate to a higher model tier than requested.
    allow_cross_tier_model_escalation: bool = false,
};

/// Masked metadata view of a credential slot; never carries raw secrets.
pub const SlotSummary = struct {
    id: []const u8,
    provider: []const u8,
    kind: SlotKind,
    batch: []const u8,
    priority: i32,
    enabled: bool,
    active_leases: i64,
    cooldown_until_ms: i64,
    auth_failed: bool,
    last_error: []const u8,
    credential_hint: []const u8,
};

/// One persisted failover rule row ordered by `(scope_kind, scope_key, priority)`.
pub const FailoverRuleRow = struct {
    scope_kind: FailoverScopeKind,
    scope_key: []const u8,
    priority: i32,
    provider: []const u8,
    model: []const u8,
    effort: thinking.Level,
    batch: []const u8,
    slot_id: []const u8,
};

/// Produces a safe display hint without exposing raw credentials.
pub fn mask_credential_hint(
    arena: Allocator,
    kind: SlotKind,
    secret_ref: []const u8,
) Allocator.Error![]const u8 {
    return switch (kind) {
        .oauth_sub => arena.dupe(u8, "oauth"),
        .cli_profile => arena.dupe(u8, "cli"),
        .api_key => if (secret_ref.len > 4)
            std.fmt.allocPrint(arena, "...{s}", .{secret_ref[secret_ref.len - 4 ..]})
        else
            arena.dupe(u8, "****"),
    };
}

/// Named routing profile defined in Settings so workflows select profiles without naming raw keys.
pub const NamedProfile = struct {
    name: []const u8,
    batch: []const u8 = "",
    targets: []const FailoverTarget = &.{},
};

/// Settings-owned routing configuration (keys/batches live in `CredentialPool`).
pub const SettingsRoutingPolicy = struct {
    safety_cap: SafetyCap = .{},
    default_targets: []const FailoverTarget = &.{},
    profiles: []const NamedProfile = &.{},
};

/// High-level target preference specified by a workflow.
pub const TargetPreference = struct {
    provider: []const u8,
    model: []const u8,
    effort: thinking.Level,
    batch: []const u8 = "",
};

/// High-level routing intent from a workflow.
/// Intersected and clamped against `SettingsRoutingPolicy.safety_cap` by `resolve_routing`.
pub const RoutingIntent = struct {
    /// Optional named profile defined in Settings (e.g. `"impl-medium"`).
    profile: []const u8 = "",
    /// Optional batch restriction (e.g. `"impl-medium"`).
    batch: []const u8 = "",
    /// Optional preferred `(provider, model, effort, batch)` failover order.
    preferred_targets: []const TargetPreference = &.{},
    /// Optional effort cap requested by the workflow (can only lower the Settings cap).
    max_effort: ?thinking.Level = null,
    /// When true, a permitted model whose requested effort exceeds the cap is clamped down to
    /// the cap instead of being dropped. Disallowed models/providers are always dropped.
    clamp_effort: bool = false,
};

/// High-level routing spec inputs (no raw API keys or credential slot IDs).
pub const RoutingSpec = struct {
    profile: []const u8 = "",
    batch: []const u8 = "",
    target_specs: []const []const u8 = &.{},
    max_effort: ?thinking.Level = null,
    clamp_effort: bool = false,
};

pub const RoutingIntentError = Allocator.Error || error{ InvalidPolicy, TooManyTargets };

/// Parses a workflow's high-level routing spec into a `RoutingIntent` for `resolve_routing`.
pub fn routing_intent_from_spec(
    arena: Allocator,
    spec: RoutingSpec,
) RoutingIntentError!RoutingIntent {
    if (spec.target_specs.len > FAILOVER_TARGETS_MAX) {
        return error.TooManyTargets;
    }
    const prefs = try arena.alloc(TargetPreference, spec.target_specs.len);
    for (spec.target_specs, 0..) |raw, i| {
        var pref = try parse_target_spec(raw);
        if (pref.batch.len == 0) pref.batch = spec.batch;
        prefs[i] = pref;
    }
    return .{
        .profile = spec.profile,
        .batch = spec.batch,
        .preferred_targets = prefs,
        .max_effort = spec.max_effort,
        .clamp_effort = spec.clamp_effort,
    };
}

/// Outcome of intersecting `RoutingIntent` with `SettingsRoutingPolicy` and acquiring a slot.
pub const ResolvedRouting = struct {
    selection: FallbackSelection,
    /// Targets dropped because they violated Settings `SafetyCap`.
    dropped_by_cap: u32 = 0,
    /// Targets whose effort was clamped down to Settings `SafetyCap`.
    clamped_by_cap: u32 = 0,
    /// Permitted candidate targets evaluated against the pool.
    candidates_considered: u32 = 0,

    pub fn deinit(res: *ResolvedRouting, gpa: Allocator) void {
        res.selection.deinit(gpa);
        res.* = undefined;
    }
};

/// Formats the canonical `model_effort` scope key `"<model>@<effort>"` into `buf`.
pub fn model_effort_key(
    buf: []u8,
    model: []const u8,
    effort: thinking.Level,
) error{KeyTooLong}![]const u8 {
    return std.fmt.bufPrint(buf, "{s}@{s}", .{ model, @tagName(effort) }) catch
        return error.KeyTooLong;
}

/// Parses `"provider:model@effort"` or `"provider:model@effort#batch"` into a target preference.
/// Accepts no raw keys or secrets.
pub fn parse_target_spec(spec: []const u8) error{InvalidPolicy}!TargetPreference {
    const trimmed = std.mem.trim(u8, spec, " \t\r\n");
    const colon = std.mem.findScalar(u8, trimmed, ':') orelse return error.InvalidPolicy;
    const provider = trimmed[0..colon];
    const rest = trimmed[colon + 1 ..];
    const at = std.mem.findScalar(u8, rest, '@') orelse return error.InvalidPolicy;
    const model = rest[0..at];
    const tail = rest[at + 1 ..];
    const hash = std.mem.findScalar(u8, tail, '#');
    const effort_text = if (hash) |idx| tail[0..idx] else tail;
    const batch = if (hash) |idx| tail[idx + 1 ..] else "";
    const effort = thinking.Level.parse(effort_text) orelse return error.InvalidPolicy;
    if (provider.len == 0 or provider.len > PROVIDER_BYTES_MAX) return error.InvalidPolicy;
    if (model.len == 0 or model.len > MODEL_BYTES_MAX) return error.InvalidPolicy;
    if (batch.len > BATCH_BYTES_MAX) return error.InvalidPolicy;
    return .{
        .provider = provider,
        .model = model,
        .effort = effort,
        .batch = batch,
    };
}

/// Numeric ordering of explicit effort levels (`off` < `low` < `medium` < `high` < `xhigh`).
pub fn effort_rank(level: thinking.Level) u8 {
    return switch (level) {
        .off => 0,
        .low => 1,
        .medium => 2,
        .adaptive => 2,
        .high => 3,
        .xhigh => 4,
    };
}

/// True when `level` exceeds the ceiling `cap`.
pub fn effort_exceeds(level: thinking.Level, cap: thinking.Level) bool {
    if (cap == .adaptive) return false;
    if (level == .adaptive) return cap == .off or cap == .low;
    return effort_rank(level) > effort_rank(cap);
}

/// Returns the stricter (lower) of two effort caps.
pub fn stricter_effort(a: thinking.Level, b: thinking.Level) thinking.Level {
    if (a == .adaptive) return b;
    if (b == .adaptive) return a;
    return if (effort_rank(a) <= effort_rank(b)) a else b;
}

const AUTH_PATTERNS = [_][]const u8{
    "authentication_error", "invalid_api_key",  "invalid x-api-key",
    "invalid_token",        "token is expired", "token has expired",
    "token expired",        "token_expired",    "login has expired",
    "sign-in required",     "sign in required", "google sign-in",
    "re-authenticate",      "oauth token",      "expired credentials",
    "unauthorized",
};

const WINDOW_5H_PATTERNS = [_][]const u8{
    "5-hour",         "5 hour",         "five-hour",
    "five hour",      "5h limit",       "usage cap",
    "usage_limit",    "usage limit",    "session limit",
    "window limit",   "hit your limit", "reached your limit",
    "unified-status",
};

const QUOTA_PATTERNS = [_][]const u8{
    "insufficient_quota", "quota_exceeded", "quota exceeded",
    "current quota",      "credit balance", "billing",
    "spending limit",     "out of credits",
};

const SHORT_RPM_PATTERNS = [_][]const u8{
    "rate_limit", "rate limit",          "too many requests",
    "overloaded", "requests per minute", "tokens per minute",
};

fn contains_ascii_ci(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    const limit = haystack.len - needle.len + 1;
    for (0..limit) |i| {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn contains_any_ci(body: []const u8, patterns: []const []const u8) bool {
    const slice = body[0..@min(body.len, BODY_SCAN_MAX)];
    for (patterns) |pattern| {
        if (contains_ascii_ci(slice, pattern)) return true;
    }
    return false;
}

/// Classifies an HTTP status, error body, and reset headers into a `LimitKind`.
pub fn classify_rate_limit(
    status: u16,
    body: []const u8,
    retry_after_ms: ?i64,
    resets_at_ms: ?i64,
    now_ms: i64,
) LimitKind {
    if (status > 0 and status < 400) return .none;
    if (status == 401) return .auth_required;
    if ((status == 403 or status == 400 or status == 0) and
        contains_any_ci(body, &AUTH_PATTERNS))
    {
        return .auth_required;
    }
    if (resets_at_ms) |resets| {
        if (resets - now_ms > WINDOW_5H_THRESHOLD_MS) return .window_5h;
    }
    if (retry_after_ms) |wait| {
        if (wait > WINDOW_5H_THRESHOLD_MS) return .window_5h;
    }
    if (contains_any_ci(body, &WINDOW_5H_PATTERNS)) return .window_5h;
    if (contains_any_ci(body, &QUOTA_PATTERNS)) return .quota_exhausted;
    if (status == 429 or status == 529) return .short_rpm;
    if (contains_any_ci(body, &SHORT_RPM_PATTERNS)) return .short_rpm;
    return .none;
}

const CREATE_SLOT_TABLE_SQL: [:0]const u8 =
    \\CREATE TABLE IF NOT EXISTS credential_slot (
    \\ id TEXT PRIMARY KEY,
    \\ provider TEXT NOT NULL,
    \\ kind TEXT NOT NULL CHECK(kind IN ('api_key','oauth_sub','cli_profile')),
    \\ batch TEXT NOT NULL DEFAULT '',
    \\ label TEXT NOT NULL DEFAULT '',
    \\ secret_ref TEXT NOT NULL,
    \\ priority INTEGER NOT NULL DEFAULT 0,
    \\ enabled INTEGER NOT NULL DEFAULT 1,
    \\ auth_failed INTEGER NOT NULL DEFAULT 0,
    \\ cooldown_until_ms INTEGER NOT NULL DEFAULT 0,
    \\ window_exhausted_until_ms INTEGER NOT NULL DEFAULT 0,
    \\ last_used_ms INTEGER NOT NULL DEFAULT 0,
    \\ active_leases INTEGER NOT NULL DEFAULT 0,
    \\ last_error TEXT NOT NULL DEFAULT '')
;

const CREATE_SLOT_PROVIDER_IDX_SQL: [:0]const u8 =
    \\CREATE INDEX IF NOT EXISTS credential_slot_provider_idx
    \\ ON credential_slot (provider, enabled, priority)
;

const CREATE_SLOT_BATCH_IDX_SQL: [:0]const u8 =
    \\CREATE INDEX IF NOT EXISTS credential_slot_batch_idx
    \\ ON credential_slot (batch, provider, enabled)
;

const CREATE_FAILOVER_TABLE_SQL: [:0]const u8 =
    \\CREATE TABLE IF NOT EXISTS credential_failover (
    \\ scope_kind TEXT NOT NULL CHECK(scope_kind IN ('slot','batch','model_effort')),
    \\ scope_key TEXT NOT NULL,
    \\ ord INTEGER NOT NULL,
    \\ provider TEXT NOT NULL,
    \\ model TEXT NOT NULL,
    \\ effort TEXT NOT NULL CHECK(effort IN ('adaptive','off','low','medium','high','xhigh')),
    \\ batch TEXT NOT NULL DEFAULT '',
    \\ slot_id TEXT NOT NULL DEFAULT '',
    \\ PRIMARY KEY (scope_kind, scope_key, ord))
;

const CREATE_SETTINGS_TABLE_SQL: [:0]const u8 =
    \\CREATE TABLE IF NOT EXISTS credential_settings (
    \\ id INTEGER PRIMARY KEY CHECK(id = 1),
    \\ max_effort TEXT NOT NULL
    \\   CHECK(max_effort IN ('adaptive','off','low','medium','high','xhigh')),
    \\ allow_provider_escalation INTEGER NOT NULL DEFAULT 0,
    \\ allow_cross_tier_model_escalation INTEGER NOT NULL DEFAULT 0)
;

const SLOT_SELECT_COLS =
    "id, provider, kind, batch, label, secret_ref, priority, enabled, auth_failed, " ++
    "cooldown_until_ms, window_exhausted_until_ms, last_used_ms, active_leases, last_error";

/// Shared SQLite-backed credential pool safe across concurrent `main` and subagent processes.
pub const CredentialPool = struct {
    db: sqlite.Db,
    owns_db: bool,

    /// Opens or creates a SQLite database at `path` in WAL mode and ensures the pool schema.
    pub fn open(path: [:0]const u8) Error!CredentialPool {
        var db = try sqlite.Db.open(path, .read_write_create);
        errdefer db.close();
        try configure_db(db);
        try init_schema(db);
        return .{ .db = db, .owns_db = true };
    }

    /// Opens an isolated in-memory pool database for tests.
    pub fn open_memory() Error!CredentialPool {
        var db = try sqlite.Db.open(":memory:", .read_write_create);
        errdefer db.close();
        try db.busy_timeout(BUSY_TIMEOUT_MS);
        try init_schema(db);
        return .{ .db = db, .owns_db = true };
    }

    /// Attaches to an already-open connection without owning it.
    pub fn attach(db: sqlite.Db) Error!CredentialPool {
        try init_schema(db);
        return .{ .db = db, .owns_db = false };
    }

    pub fn deinit(pool: *CredentialPool) void {
        if (pool.owns_db) pool.db.close();
        pool.* = undefined;
    }

    /// Inserts or updates a credential slot while preserving runtime cooldown/lease columns.
    pub fn upsert_slot(pool: *CredentialPool, input: SlotInput) Error!void {
        try validate_slot_input(input);
        try pool.db.begin_immediate();
        errdefer pool.db.rollback();

        if (try existing_slot_identity(pool.db, input.id)) |existing| {
            if (!std.mem.eql(u8, existing.provider(), input.provider) or
                existing.kind != input.kind)
            {
                return error.SlotConflict;
            }
        } else {
            const count = try count_slots(pool.db);
            if (count >= SLOTS_MAX) return error.TooManySlots;
        }

        var stmt = try pool.db.prepare(
            "INSERT INTO credential_slot " ++
                "(id, provider, kind, batch, label, secret_ref, priority, enabled) " ++
                "VALUES (?, ?, ?, ?, ?, ?, ?, ?) " ++
                "ON CONFLICT(id) DO UPDATE SET " ++
                "provider = excluded.provider, " ++
                "kind = excluded.kind, " ++
                "batch = excluded.batch, " ++
                "label = excluded.label, " ++
                "secret_ref = excluded.secret_ref, " ++
                "priority = excluded.priority, " ++
                "enabled = excluded.enabled",
        );
        defer stmt.finalize();
        try stmt.bind_text(1, input.id);
        try stmt.bind_text(2, input.provider);
        try stmt.bind_text(3, input.kind.name());
        try stmt.bind_text(4, input.batch);
        try stmt.bind_text(5, input.label);
        try stmt.bind_text(6, input.secret_ref);
        try stmt.bind_int(7, input.priority);
        try stmt.bind_int(8, @intFromBool(input.enabled));
        _ = try stmt.step();
        try pool.db.commit();
    }

    /// Removes one slot by id.
    pub fn remove_slot(pool: *CredentialPool, slot_id: []const u8) Error!void {
        var stmt = try pool.db.prepare("DELETE FROM credential_slot WHERE id = ?");
        defer stmt.finalize();
        try stmt.bind_text(1, slot_id);
        _ = try stmt.step();
    }

    /// Removes one slot by id and reports whether a row was deleted.
    pub fn remove_slot_checked(pool: *CredentialPool, slot_id: []const u8) Error!bool {
        if (slot_id.len == 0 or slot_id.len > ID_BYTES_MAX) return error.InvalidSlot;
        var stmt = try pool.db.prepare("DELETE FROM credential_slot WHERE id = ?");
        defer stmt.finalize();
        try stmt.bind_text(1, slot_id);
        _ = try stmt.step();
        return pool.db.changes() > 0;
    }

    /// Loads the persisted `SafetyCap` from `credential_settings`, or returns defaults.
    pub fn load_safety_cap(pool: *CredentialPool) Error!SafetyCap {
        var stmt = try pool.db.prepare(
            "SELECT max_effort, allow_provider_escalation, " ++
                "allow_cross_tier_model_escalation FROM credential_settings WHERE id = 1",
        );
        defer stmt.finalize();
        if (!try stmt.step()) return .{};
        const max_effort = std.meta.stringToEnum(thinking.Level, stmt.column_text(0)) orelse
            return error.CorruptEnum;
        return .{
            .max_effort = max_effort,
            .allow_provider_escalation = stmt.column_int(1) != 0,
            .allow_cross_tier_model_escalation = stmt.column_int(2) != 0,
        };
    }

    /// Persists the `SafetyCap` fields into `credential_settings`.
    pub fn save_safety_cap(pool: *CredentialPool, cap: SafetyCap) Error!void {
        var stmt = try pool.db.prepare(
            "INSERT INTO credential_settings " ++
                "(id, max_effort, allow_provider_escalation, allow_cross_tier_model_escalation) " ++
                "VALUES (1, ?, ?, ?) " ++
                "ON CONFLICT(id) DO UPDATE SET " ++
                "max_effort = excluded.max_effort, " ++
                "allow_provider_escalation = excluded.allow_provider_escalation, " ++
                "allow_cross_tier_model_escalation = excluded.allow_cross_tier_model_escalation",
        );
        defer stmt.finalize();
        try stmt.bind_text(1, @tagName(cap.max_effort));
        try stmt.bind_int(2, @intFromBool(cap.allow_provider_escalation));
        try stmt.bind_int(3, @intFromBool(cap.allow_cross_tier_model_escalation));
        _ = try stmt.step();
    }

    /// Lists all slots as masked `SlotSummary` items owned by `arena`; never exposes raw secrets.
    pub fn list_slot_summaries(
        pool: *CredentialPool,
        arena: Allocator,
    ) Error![]SlotSummary {
        var list: std.ArrayList(SlotSummary) = .empty;
        var stmt = try pool.db.prepare(
            "SELECT " ++ SLOT_SELECT_COLS ++
                " FROM credential_slot ORDER BY provider ASC, priority ASC, id ASC",
        );
        defer stmt.finalize();
        var count: u32 = 0;
        while (try stmt.step()) : (count += 1) {
            if (count >= SLOTS_MAX) break;
            const kind = SlotKind.parse(stmt.column_text(2)) orelse return error.CorruptEnum;
            const secret_ref = stmt.column_text(5);
            const cooldown = @max(stmt.column_int(9), stmt.column_int(10));
            try list.append(arena, .{
                .id = try arena.dupe(u8, stmt.column_text(0)),
                .provider = try arena.dupe(u8, stmt.column_text(1)),
                .kind = kind,
                .batch = try arena.dupe(u8, stmt.column_text(3)),
                .priority = @intCast(stmt.column_int(6)),
                .enabled = stmt.column_int(7) != 0,
                .active_leases = stmt.column_int(12),
                .cooldown_until_ms = cooldown,
                .auth_failed = stmt.column_int(8) != 0,
                .last_error = try arena.dupe(u8, stmt.column_text(13)),
                .credential_hint = try mask_credential_hint(arena, kind, secret_ref),
            });
        }
        return try list.toOwnedSlice(arena);
    }

    /// Lists all persisted failover rules owned by `arena`.
    pub fn list_failover_rules(
        pool: *CredentialPool,
        arena: Allocator,
    ) Error![]FailoverRuleRow {
        var list: std.ArrayList(FailoverRuleRow) = .empty;
        var stmt = try pool.db.prepare(
            "SELECT scope_kind, scope_key, ord, provider, model, effort, batch, slot_id " ++
                "FROM credential_failover ORDER BY scope_kind ASC, scope_key ASC, ord ASC",
        );
        defer stmt.finalize();
        var count: u32 = 0;
        while (try stmt.step()) : (count += 1) {
            if (count >= FAILOVER_RULES_MAX) break;
            const scope_kind = FailoverScopeKind.parse(stmt.column_text(0)) orelse
                return error.CorruptEnum;
            const effort = std.meta.stringToEnum(thinking.Level, stmt.column_text(5)) orelse
                return error.CorruptEnum;
            try list.append(arena, .{
                .scope_kind = scope_kind,
                .scope_key = try arena.dupe(u8, stmt.column_text(1)),
                .priority = @intCast(stmt.column_int(2)),
                .provider = try arena.dupe(u8, stmt.column_text(3)),
                .model = try arena.dupe(u8, stmt.column_text(4)),
                .effort = effort,
                .batch = try arena.dupe(u8, stmt.column_text(6)),
                .slot_id = try arena.dupe(u8, stmt.column_text(7)),
            });
        }
        return try list.toOwnedSlice(arena);
    }

    /// Inserts or updates a single failover rule at `(scope_kind, scope_key, priority)`.
    pub fn upsert_failover_rule(
        pool: *CredentialPool,
        scope_kind: FailoverScopeKind,
        scope_key: []const u8,
        priority: i32,
        target: FailoverTarget,
    ) Error!void {
        if (scope_key.len == 0 or scope_key.len > ID_BYTES_MAX or priority < 0) {
            return error.InvalidPolicy;
        }
        try validate_failover_target(target);
        try pool.db.begin_immediate();
        errdefer pool.db.rollback();

        if (!try failover_rule_exists(pool.db, scope_kind, scope_key, priority)) {
            const total = try count_failover_rules(pool.db);
            if (total >= FAILOVER_RULES_MAX) return error.TooManyTargets;
        }
        var stmt = try pool.db.prepare(
            "INSERT INTO credential_failover " ++
                "(scope_kind, scope_key, ord, provider, model, effort, batch, slot_id) " ++
                "VALUES (?, ?, ?, ?, ?, ?, ?, ?) " ++
                "ON CONFLICT(scope_kind, scope_key, ord) DO UPDATE SET " ++
                "provider = excluded.provider, " ++
                "model = excluded.model, " ++
                "effort = excluded.effort, " ++
                "batch = excluded.batch, " ++
                "slot_id = excluded.slot_id",
        );
        defer stmt.finalize();
        try stmt.bind_text(1, scope_kind.name());
        try stmt.bind_text(2, scope_key);
        try stmt.bind_int(3, priority);
        try stmt.bind_text(4, target.provider);
        try stmt.bind_text(5, target.model);
        try stmt.bind_text(6, @tagName(target.effort));
        try stmt.bind_text(7, target.batch);
        try stmt.bind_text(8, target.slot_id);
        _ = try stmt.step();
        try pool.db.commit();
    }

    /// Removes one failover rule by `(scope_kind, scope_key, priority)`.
    pub fn remove_failover(
        pool: *CredentialPool,
        scope_kind: FailoverScopeKind,
        scope_key: []const u8,
        priority: i32,
    ) Error!bool {
        if (scope_key.len == 0 or scope_key.len > ID_BYTES_MAX or priority < 0) {
            return error.InvalidPolicy;
        }
        var stmt = try pool.db.prepare(
            "DELETE FROM credential_failover " ++
                "WHERE scope_kind = ? AND scope_key = ? AND ord = ?",
        );
        defer stmt.finalize();
        try stmt.bind_text(1, scope_kind.name());
        try stmt.bind_text(2, scope_key);
        try stmt.bind_int(3, priority);
        _ = try stmt.step();
        return pool.db.changes() > 0;
    }

    /// Imports built-in provider API keys from `env` into `pool` (single, `_KEYS`, `_KEY_N`).
    pub fn import_from_env(
        pool: *CredentialPool,
        env: *const std.process.Environ.Map,
    ) Error!u32 {
        var total: u32 = 0;
        for (descriptor.BUILT_IN) |desc| {
            if (desc.key_env.len == 0) continue;
            total += try import_provider_env(pool, env, desc.id, desc.key_env);
        }
        return total;
    }

    /// Enables or disables one slot by id.
    pub fn set_enabled(pool: *CredentialPool, slot_id: []const u8, enabled: bool) Error!void {
        var stmt = try pool.db.prepare("UPDATE credential_slot SET enabled = ? WHERE id = ?");
        defer stmt.finalize();
        try stmt.bind_int(1, @intFromBool(enabled));
        try stmt.bind_text(2, slot_id);
        _ = try stmt.step();
    }

    /// Reads one slot snapshot by id, or null if missing.
    pub fn get_slot(pool: *CredentialPool, gpa: Allocator, slot_id: []const u8) Error!?Slot {
        var stmt = try pool.db.prepare(
            "SELECT " ++ SLOT_SELECT_COLS ++ " FROM credential_slot WHERE id = ?",
        );
        defer stmt.finalize();
        try stmt.bind_text(1, slot_id);
        if (!try stmt.step()) return null;
        return try read_slot_row(gpa, &stmt);
    }

    /// Lists all slots (or only slots matching `provider_filter`) ordered by priority and id.
    pub fn list_slots(
        pool: *CredentialPool,
        gpa: Allocator,
        provider_filter: ?[]const u8,
    ) Error![]Slot {
        var list: std.ArrayList(Slot) = .empty;
        errdefer {
            for (list.items) |*slot| slot.deinit(gpa);
            list.deinit(gpa);
        }
        var stmt = if (provider_filter != null)
            try pool.db.prepare(
                "SELECT " ++ SLOT_SELECT_COLS ++
                    " FROM credential_slot WHERE " ++ PROVIDER_MATCH_SQL ++
                    " ORDER BY priority ASC, id ASC",
            )
        else
            try pool.db.prepare(
                "SELECT " ++ SLOT_SELECT_COLS ++
                    " FROM credential_slot ORDER BY provider ASC, priority ASC, id ASC",
            );
        defer stmt.finalize();
        if (provider_filter) |provider| try stmt.bind_text(1, provider);
        var count: u32 = 0;
        while (try stmt.step()) : (count += 1) {
            if (count >= SLOTS_MAX) break;
            try list.append(gpa, try read_slot_row(gpa, &stmt));
        }
        return try list.toOwnedSlice(gpa);
    }

    /// Acquires a healthy slot for `provider`, preferring `pinned_slot_id` when healthy,
    /// otherwise spreading across lowest `(active_leases, priority, last_used_ms)`.
    pub fn acquire(
        pool: *CredentialPool,
        gpa: Allocator,
        provider: []const u8,
        pinned_slot_id: ?[]const u8,
        now_ms: i64,
    ) Error!AcquireResult {
        return pool.acquire_filtered(gpa, provider, "", pinned_slot_id, false, now_ms);
    }

    /// Acquires a healthy slot for `provider` restricted to `batch` (empty matches any batch).
    pub fn acquire_in_batch(
        pool: *CredentialPool,
        gpa: Allocator,
        provider: []const u8,
        batch: []const u8,
        pinned_slot_id: ?[]const u8,
        now_ms: i64,
    ) Error!AcquireResult {
        return pool.acquire_filtered(gpa, provider, batch, pinned_slot_id, false, now_ms);
    }

    /// Acquires ONLY the exact `slot_id` for `provider` (never substitutes another slot).
    pub fn acquire_exact_slot(
        pool: *CredentialPool,
        gpa: Allocator,
        provider: []const u8,
        slot_id: []const u8,
        now_ms: i64,
    ) Error!AcquireResult {
        return pool.acquire_filtered(gpa, provider, "", slot_id, true, now_ms);
    }

    fn acquire_filtered(
        pool: *CredentialPool,
        gpa: Allocator,
        provider: []const u8,
        batch: []const u8,
        pinned_slot_id: ?[]const u8,
        exact_only: bool,
        now_ms: i64,
    ) Error!AcquireResult {
        try pool.db.begin_immediate();
        errdefer pool.db.rollback();

        if (pinned_slot_id) |pinned| {
            if (pinned.len > 0) {
                if (try find_healthy_pinned(pool.db, gpa, provider, batch, pinned, now_ms)) |slot| {
                    try mark_acquired(pool.db, slot.id, now_ms);
                    try pool.db.commit();
                    var acquired = slot;
                    acquired.active_leases += 1;
                    acquired.last_used_ms = now_ms;
                    return .{ .acquired = acquired };
                }
                if (exact_only) {
                    const ex = try compute_exhausted(pool.db, provider, batch, pinned);
                    try pool.db.commit();
                    return .{ .all_exhausted = ex };
                }
            }
        }

        if (try find_best_healthy(pool.db, gpa, provider, batch, now_ms)) |slot| {
            try mark_acquired(pool.db, slot.id, now_ms);
            try pool.db.commit();
            var acquired = slot;
            acquired.active_leases += 1;
            acquired.last_used_ms = now_ms;
            return .{ .acquired = acquired };
        }

        const ex = try compute_exhausted(pool.db, provider, batch, null);
        try pool.db.commit();
        return .{ .all_exhausted = ex };
    }

    /// Decrements `active_leases` for `slot_id`, clamped at 0.
    pub fn release(pool: *CredentialPool, slot_id: []const u8) Error!void {
        if (slot_id.len == 0) return;
        var stmt = try pool.db.prepare(
            "UPDATE credential_slot SET active_leases = " ++
                "CASE WHEN active_leases > 0 THEN active_leases - 1 ELSE 0 END WHERE id = ?",
        );
        defer stmt.finalize();
        try stmt.bind_text(1, slot_id);
        _ = try stmt.step();
    }

    /// Records a rate-limit, 5-hour window exhaustion, quota depletion, or auth failure in SQLite.
    pub fn report_limit(
        pool: *CredentialPool,
        slot_id: []const u8,
        kind: LimitKind,
        until_ms: ?i64,
        now_ms: i64,
        reason: []const u8,
    ) Error!void {
        if (slot_id.len == 0 or kind == .none) return;
        const err_text = reason[0..@min(reason.len, ERROR_BYTES_MAX)];
        try pool.db.begin_immediate();
        errdefer pool.db.rollback();
        switch (kind) {
            .none => unreachable,
            .auth_required => {
                var stmt = try pool.db.prepare(
                    "UPDATE credential_slot SET auth_failed = 1, last_error = ? WHERE id = ?",
                );
                defer stmt.finalize();
                try stmt.bind_text(1, err_text);
                try stmt.bind_text(2, slot_id);
                _ = try stmt.step();
            },
            .short_rpm => {
                const target = until_ms orelse (now_ms + DEFAULT_429_COOLDOWN_MS);
                var stmt = try pool.db.prepare(
                    "UPDATE credential_slot SET " ++
                        "cooldown_until_ms = MAX(cooldown_until_ms, ?), " ++
                        "last_error = ? WHERE id = ?",
                );
                defer stmt.finalize();
                try stmt.bind_int(1, target);
                try stmt.bind_text(2, err_text);
                try stmt.bind_text(3, slot_id);
                _ = try stmt.step();
            },
            .window_5h => {
                const target = until_ms orelse (now_ms + WINDOW_5H_MS);
                var stmt = try pool.db.prepare(
                    "UPDATE credential_slot SET " ++
                        "window_exhausted_until_ms = MAX(window_exhausted_until_ms, ?), " ++
                        "last_error = ? WHERE id = ?",
                );
                defer stmt.finalize();
                try stmt.bind_int(1, target);
                try stmt.bind_text(2, err_text);
                try stmt.bind_text(3, slot_id);
                _ = try stmt.step();
            },
            .quota_exhausted => {
                const target = until_ms orelse (now_ms + DEFAULT_QUOTA_COOLDOWN_MS);
                var stmt = try pool.db.prepare(
                    "UPDATE credential_slot SET " ++
                        "window_exhausted_until_ms = MAX(window_exhausted_until_ms, ?), " ++
                        "last_error = ? WHERE id = ?",
                );
                defer stmt.finalize();
                try stmt.bind_int(1, target);
                try stmt.bind_text(2, err_text);
                try stmt.bind_text(3, slot_id);
                _ = try stmt.step();
            },
        }
        try pool.db.commit();
    }

    /// Clears `auth_failed` on one slot after the user re-authenticates.
    pub fn clear_auth_failed(pool: *CredentialPool, slot_id: []const u8) Error!void {
        var stmt = try pool.db.prepare(
            "UPDATE credential_slot SET auth_failed = 0, last_error = '' WHERE id = ?",
        );
        defer stmt.finalize();
        try stmt.bind_text(1, slot_id);
        _ = try stmt.step();
    }

    /// Clears `auth_failed` on all slots for `provider` after a provider-wide login succeeds.
    pub fn clear_provider_auth_failed(pool: *CredentialPool, provider: []const u8) Error!void {
        var stmt = try pool.db.prepare(
            "UPDATE credential_slot SET auth_failed = 0, last_error = '' WHERE " ++
                PROVIDER_MATCH_SQL,
        );
        defer stmt.finalize();
        try stmt.bind_text(1, provider);
        _ = try stmt.step();
    }

    /// Persists the ordered failover target list for one `(scope_kind, scope_key)` pair.
    pub fn set_failover_policy(pool: *CredentialPool, policy: FailoverPolicy) Error!void {
        if (policy.scope_key.len == 0 or policy.scope_key.len > ID_BYTES_MAX) {
            return error.InvalidPolicy;
        }
        if (policy.targets.len > FAILOVER_TARGETS_MAX) return error.TooManyTargets;
        for (policy.targets) |target| {
            try validate_failover_target(target);
        }

        try pool.db.begin_immediate();
        errdefer pool.db.rollback();

        var del = try pool.db.prepare(
            "DELETE FROM credential_failover WHERE scope_kind = ? AND scope_key = ?",
        );
        defer del.finalize();
        try del.bind_text(1, policy.scope_kind.name());
        try del.bind_text(2, policy.scope_key);
        _ = try del.step();

        var ins = try pool.db.prepare(
            "INSERT INTO credential_failover " ++
                "(scope_kind, scope_key, ord, provider, model, effort, batch, slot_id) " ++
                "VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
        );
        defer ins.finalize();
        for (policy.targets, 0..) |target, idx| {
            ins.reset();
            ins.clear_bindings();
            try ins.bind_text(1, policy.scope_kind.name());
            try ins.bind_text(2, policy.scope_key);
            try ins.bind_int(3, @intCast(idx));
            try ins.bind_text(4, target.provider);
            try ins.bind_text(5, target.model);
            try ins.bind_text(6, @tagName(target.effort));
            try ins.bind_text(7, target.batch);
            try ins.bind_text(8, target.slot_id);
            _ = try ins.step();
        }
        try pool.db.commit();
    }

    /// Deletes all failover targets for one `(scope_kind, scope_key)` pair.
    pub fn clear_failover_policy(
        pool: *CredentialPool,
        scope_kind: FailoverScopeKind,
        scope_key: []const u8,
    ) Error!void {
        var del = try pool.db.prepare(
            "DELETE FROM credential_failover WHERE scope_kind = ? AND scope_key = ?",
        );
        defer del.finalize();
        try del.bind_text(1, scope_kind.name());
        try del.bind_text(2, scope_key);
        _ = try del.step();
    }

    /// Reads the ordered failover target list for `(scope_kind, scope_key)`.
    pub fn get_failover_targets(
        pool: *CredentialPool,
        gpa: Allocator,
        scope_kind: FailoverScopeKind,
        scope_key: []const u8,
    ) Error![]OwnedFailoverTarget {
        var list: std.ArrayList(OwnedFailoverTarget) = .empty;
        errdefer free_owned_targets(gpa, list.items);
        var stmt = try pool.db.prepare(
            "SELECT provider, model, effort, batch, slot_id FROM credential_failover " ++
                "WHERE scope_kind = ? AND scope_key = ? ORDER BY ord ASC",
        );
        defer stmt.finalize();
        try stmt.bind_text(1, scope_kind.name());
        try stmt.bind_text(2, scope_key);
        var count: u32 = 0;
        while (try stmt.step()) : (count += 1) {
            if (count >= FAILOVER_TARGETS_MAX) break;
            const effort = thinking.Level.parse(stmt.column_text(2)) orelse
                return error.CorruptEnum;
            const provider = try gpa.dupe(u8, stmt.column_text(0));
            errdefer gpa.free(provider);
            const model = try gpa.dupe(u8, stmt.column_text(1));
            errdefer gpa.free(model);
            const batch = try gpa.dupe(u8, stmt.column_text(3));
            errdefer gpa.free(batch);
            const slot_id = try gpa.dupe(u8, stmt.column_text(4));
            errdefer gpa.free(slot_id);
            try list.append(gpa, .{
                .provider = provider,
                .model = model,
                .effort = effort,
                .batch = batch,
                .slot_id = slot_id,
            });
        }
        return try list.toOwnedSlice(gpa);
    }

    /// Selects the first healthy configured failover target using strict precedence:
    /// per-slot -> per-batch -> per-`(model, effort)`.
    /// Never falls back to an unconfigured model or escalates effort outside the policy list.
    pub fn select_with_fallback(
        pool: *CredentialPool,
        gpa: Allocator,
        scope: SelectionScope,
        now_ms: i64,
    ) Error!FallbackSelection {
        var matched_scope: FailoverScopeKind = .slot;
        var owned_targets: []OwnedFailoverTarget = &.{};
        defer free_owned_targets(gpa, owned_targets);

        if (scope.slot_id.len > 0) {
            owned_targets = try pool.get_failover_targets(gpa, .slot, scope.slot_id);
            matched_scope = .slot;
        }
        if (owned_targets.len == 0 and scope.batch.len > 0) {
            owned_targets = try pool.get_failover_targets(gpa, .batch, scope.batch);
            matched_scope = .batch;
        }
        if (owned_targets.len == 0 and scope.model.len > 0) {
            var key_buf: [MODEL_BYTES_MAX + 16]u8 = undefined;
            const key = try model_effort_key(&key_buf, scope.model, scope.effort);
            owned_targets = try pool.get_failover_targets(gpa, .model_effort, key);
            matched_scope = .model_effort;
        }
        if (owned_targets.len == 0) {
            return .{ .all_exhausted = .{} };
        }

        var views: [FAILOVER_TARGETS_MAX]FailoverTarget = undefined;
        const count = @min(owned_targets.len, FAILOVER_TARGETS_MAX);
        for (owned_targets[0..count], 0..) |*item, i| {
            views[i] = item.view();
        }
        return pool.select_from_targets(
            gpa,
            views[0..count],
            matched_scope,
            scope.pinned_slot_id,
            now_ms,
        );
    }

    /// Walks an ordered slice of `FailoverTarget` entries and acquires the first healthy slot.
    pub fn select_from_targets(
        pool: *CredentialPool,
        gpa: Allocator,
        targets: []const FailoverTarget,
        matched_scope: FailoverScopeKind,
        pinned_slot_id: ?[]const u8,
        now_ms: i64,
    ) Error!FallbackSelection {
        if (targets.len > FAILOVER_TARGETS_MAX) return error.TooManyTargets;
        var merged: Exhausted = .{};
        for (targets, 0..) |target, idx| {
            const pinned = if (idx == 0) pinned_slot_id else null;
            const res = if (target.slot_id.len > 0)
                try pool.acquire_exact_slot(gpa, target.provider, target.slot_id, now_ms)
            else
                try pool.acquire_in_batch(gpa, target.provider, target.batch, pinned, now_ms);
            switch (res) {
                .acquired => |slot| {
                    errdefer {
                        var copy = slot;
                        copy.deinit(gpa);
                    }
                    const provider = try gpa.dupe(u8, target.provider);
                    errdefer gpa.free(provider);
                    const model = try gpa.dupe(u8, target.model);
                    errdefer gpa.free(model);
                    const batch = try gpa.dupe(u8, target.batch);
                    errdefer gpa.free(batch);
                    const reason = if (idx == 0)
                        try std.fmt.allocPrint(
                            gpa,
                            "primary {s} target {s}:{s}@{s} (slot {s})",
                            .{
                                matched_scope.name(),
                                target.provider,
                                target.model,
                                @tagName(target.effort),
                                slot.id,
                            },
                        )
                    else
                        try std.fmt.allocPrint(
                            gpa,
                            "failover #{d} via {s} to {s}:{s}@{s} (slot {s})",
                            .{
                                idx,
                                matched_scope.name(),
                                target.provider,
                                target.model,
                                @tagName(target.effort),
                                slot.id,
                            },
                        );
                    return .{ .selected = .{
                        .slot = slot,
                        .provider = provider,
                        .model = model,
                        .effort = target.effort,
                        .batch = batch,
                        .matched_scope = matched_scope,
                        .target_index = @intCast(idx),
                        .reason = reason,
                    } };
                },
                .all_exhausted => |ex| merged.merge(ex),
            }
        }
        return .{ .all_exhausted = merged };
    }

    /// Walks an ordered list of providers (for example `antigravity` -> `claude-subscription` ->
    /// `openai-chatgpt`) and returns the first provider with a healthy slot.
    pub fn select_provider_chain(
        pool: *CredentialPool,
        gpa: Allocator,
        chain: []const []const u8,
        now_ms: i64,
    ) Error!ProviderChainSelection {
        if (chain.len > FALLBACK_CHAIN_MAX) return error.TooManyTargets;
        var merged: Exhausted = .{};
        for (chain, 0..) |provider, idx| {
            const res = try pool.acquire(gpa, provider, null, now_ms);
            switch (res) {
                .acquired => |slot| {
                    errdefer {
                        var copy = slot;
                        copy.deinit(gpa);
                    }
                    const reason = if (idx == 0)
                        try std.fmt.allocPrint(
                            gpa,
                            "selected primary provider {s} (slot {s})",
                            .{ provider, slot.id },
                        )
                    else
                        try std.fmt.allocPrint(
                            gpa,
                            "rotated from {s} to fallback provider {s} (slot {s})",
                            .{ chain[0], provider, slot.id },
                        );
                    return .{ .selected = .{
                        .slot = slot,
                        .provider_index = @intCast(idx),
                        .reason = reason,
                    } };
                },
                .all_exhausted => |ex| merged.merge(ex),
            }
        }
        return .{ .all_exhausted = merged };
    }
};

/// Resolves a workflow's high-level routing intent against Settings safety caps and acquires a
/// healthy slot from `pool`.
///
/// Settings owns the hard safety ceiling (`SafetyCap`) and all keys/batches. A workflow can choose
/// a named profile, restrict to a batch, or reorder allowed targets, and can never escalate above
/// Settings `max_effort` or select a disallowed `(provider, model, batch)` or raw `slot_id`.
pub fn resolve_routing(
    settings_policy: *const SettingsRoutingPolicy,
    routing_intent: ?*const RoutingIntent,
    pool: *CredentialPool,
    gpa: Allocator,
    now_ms: i64,
) Error!ResolvedRouting {
    const cap = settings_policy.safety_cap;
    if (cap.allowed_targets.len > ALLOWED_TARGETS_MAX) return error.TooManyTargets;

    const effective_global_cap = if (routing_intent) |intent|
        if (intent.max_effort) |intent_cap|
            stricter_effort(cap.max_effort, intent_cap)
        else
            cap.max_effort
    else
        cap.max_effort;

    var raw_targets: [FAILOVER_TARGETS_MAX]FailoverTarget = undefined;
    var raw_len: usize = 0;
    var matched_scope: FailoverScopeKind = .model_effort;
    var db_targets: []OwnedFailoverTarget = &.{};
    defer free_owned_targets(gpa, db_targets);

    if (routing_intent) |intent| {
        if (intent.preferred_targets.len > FAILOVER_TARGETS_MAX) return error.TooManyTargets;
        if (intent.preferred_targets.len > 0) {
            for (intent.preferred_targets) |pref| {
                const eff_batch = if (pref.batch.len > 0) pref.batch else intent.batch;
                raw_targets[raw_len] = .{
                    .provider = pref.provider,
                    .model = pref.model,
                    .effort = pref.effort,
                    .batch = eff_batch,
                    .slot_id = "",
                };
                raw_len += 1;
            }
            matched_scope = if (intent.batch.len > 0) .batch else .model_effort;
        } else if (intent.profile.len > 0) {
            if (find_profile(settings_policy.profiles, intent.profile)) |profile| {
                if (profile.targets.len > FAILOVER_TARGETS_MAX) return error.TooManyTargets;
                for (profile.targets) |target| {
                    const eff_batch = if (intent.batch.len > 0)
                        intent.batch
                    else if (target.batch.len > 0)
                        target.batch
                    else
                        profile.batch;
                    raw_targets[raw_len] = .{
                        .provider = target.provider,
                        .model = target.model,
                        .effort = target.effort,
                        .batch = eff_batch,
                        .slot_id = "",
                    };
                    raw_len += 1;
                }
                matched_scope = .batch;
            }
        } else if (intent.batch.len > 0) {
            db_targets = try pool.get_failover_targets(gpa, .batch, intent.batch);
            if (db_targets.len > 0) {
                for (db_targets) |*item| {
                    raw_targets[raw_len] = .{
                        .provider = item.provider,
                        .model = item.model,
                        .effort = item.effort,
                        .batch = if (item.batch.len > 0) item.batch else intent.batch,
                        .slot_id = "",
                    };
                    raw_len += 1;
                }
            } else {
                for (settings_policy.default_targets) |target| {
                    if (raw_len >= FAILOVER_TARGETS_MAX) return error.TooManyTargets;
                    if (target.batch.len == 0 or std.mem.eql(u8, target.batch, intent.batch)) {
                        raw_targets[raw_len] = .{
                            .provider = target.provider,
                            .model = target.model,
                            .effort = target.effort,
                            .batch = intent.batch,
                            .slot_id = "",
                        };
                        raw_len += 1;
                    }
                }
            }
            matched_scope = .batch;
        } else {
            if (settings_policy.default_targets.len > FAILOVER_TARGETS_MAX) {
                return error.TooManyTargets;
            }
            for (settings_policy.default_targets) |target| {
                raw_targets[raw_len] = target;
                raw_targets[raw_len].slot_id = "";
                raw_len += 1;
            }
        }
    } else {
        if (settings_policy.default_targets.len > FAILOVER_TARGETS_MAX) {
            return error.TooManyTargets;
        }
        for (settings_policy.default_targets) |target| {
            raw_targets[raw_len] = target;
            raw_len += 1;
        }
    }

    const clamp_effort = if (routing_intent) |intent| intent.clamp_effort else false;
    var permitted: [FAILOVER_TARGETS_MAX]FailoverTarget = undefined;
    var permitted_len: usize = 0;
    var dropped_by_cap: u32 = 0;
    var clamped_by_cap: u32 = 0;

    for (raw_targets[0..raw_len]) |candidate| {
        if (!batch_permitted(cap.allowed_batches, candidate.batch)) {
            dropped_by_cap += 1;
            continue;
        }
        var target_cap = effective_global_cap;
        if (cap.allowed_targets.len > 0 or cap.require_allowlist) {
            const rule = find_allowed_rule(cap.allowed_targets, candidate) orelse {
                dropped_by_cap += 1;
                continue;
            };
            target_cap = stricter_effort(target_cap, rule.max_effort);
        }
        var adjusted = candidate;
        if (effort_exceeds(adjusted.effort, target_cap)) {
            if (clamp_effort) {
                adjusted.effort = target_cap;
                clamped_by_cap += 1;
            } else {
                dropped_by_cap += 1;
                continue;
            }
        }
        permitted[permitted_len] = adjusted;
        permitted_len += 1;
    }

    const selection = try pool.select_from_targets(
        gpa,
        permitted[0..permitted_len],
        matched_scope,
        null,
        now_ms,
    );
    return .{
        .selection = selection,
        .dropped_by_cap = dropped_by_cap,
        .clamped_by_cap = clamped_by_cap,
        .candidates_considered = @intCast(permitted_len),
    };
}

fn find_profile(profiles: []const NamedProfile, name: []const u8) ?*const NamedProfile {
    for (profiles) |*profile| {
        if (std.mem.eql(u8, profile.name, name)) return profile;
    }
    return null;
}

fn batch_permitted(allowed_batches: []const []const u8, batch: []const u8) bool {
    if (allowed_batches.len == 0) return true;
    if (batch.len == 0) return false;
    for (allowed_batches) |allowed| {
        if (std.mem.eql(u8, allowed, batch)) return true;
    }
    return false;
}

fn find_allowed_rule(
    rules: []const AllowedTarget,
    candidate: FailoverTarget,
) ?*const AllowedTarget {
    for (rules) |*rule| {
        if (!std.mem.eql(u8, rule.provider, candidate.provider)) continue;
        if (rule.model.len > 0 and !std.mem.eql(u8, rule.model, candidate.model)) continue;
        if (rule.batch.len > 0 and !std.mem.eql(u8, rule.batch, candidate.batch)) continue;
        return rule;
    }
    return null;
}

fn configure_db(db: sqlite.Db) sqlite.Error!void {
    try db.busy_timeout(BUSY_TIMEOUT_MS);
    try db.exec("PRAGMA journal_mode = WAL");
    try db.exec("PRAGMA synchronous = NORMAL");
}

/// Creates pool tables and indexes idempotently, adding newer columns if an older table exists.
pub fn init_schema(db: sqlite.Db) sqlite.Error!void {
    try db.exec(CREATE_SLOT_TABLE_SQL);
    try ensure_slot_columns(db);
    try db.exec(CREATE_SLOT_PROVIDER_IDX_SQL);
    try db.exec(CREATE_SLOT_BATCH_IDX_SQL);
    try db.exec(CREATE_FAILOVER_TABLE_SQL);
    try db.exec(CREATE_SETTINGS_TABLE_SQL);
}

fn ensure_slot_columns(db: sqlite.Db) sqlite.Error!void {
    var has_batch = false;
    var has_auth_failed = false;
    var stmt = try db.prepare("PRAGMA table_info(credential_slot)");
    defer stmt.finalize();
    var count: u32 = 0;
    while (try stmt.step()) : (count += 1) {
        if (count >= TABLE_INFO_COLUMNS_MAX) break;
        const col_name = stmt.column_text(1);
        if (std.mem.eql(u8, col_name, "batch")) has_batch = true;
        if (std.mem.eql(u8, col_name, "auth_failed")) has_auth_failed = true;
    }
    if (!has_batch) {
        try db.exec("ALTER TABLE credential_slot ADD COLUMN batch TEXT NOT NULL DEFAULT ''");
    }
    if (!has_auth_failed) {
        try db.exec(
            "ALTER TABLE credential_slot ADD COLUMN auth_failed INTEGER NOT NULL DEFAULT 0",
        );
    }
}

fn validate_slot_input(input: SlotInput) error{InvalidSlot}!void {
    if (input.id.len == 0 or input.id.len > ID_BYTES_MAX) return error.InvalidSlot;
    if (input.provider.len == 0 or input.provider.len > PROVIDER_BYTES_MAX) {
        return error.InvalidSlot;
    }
    if (input.batch.len > BATCH_BYTES_MAX) return error.InvalidSlot;
    if (input.label.len > LABEL_BYTES_MAX) return error.InvalidSlot;
    if (input.secret_ref.len == 0 or input.secret_ref.len > SECRET_BYTES_MAX) {
        return error.InvalidSlot;
    }
}

fn validate_failover_target(target: FailoverTarget) error{InvalidPolicy}!void {
    if (target.provider.len == 0 or target.provider.len > PROVIDER_BYTES_MAX) {
        return error.InvalidPolicy;
    }
    if (target.model.len == 0 or target.model.len > MODEL_BYTES_MAX) return error.InvalidPolicy;
    if (target.batch.len > BATCH_BYTES_MAX) return error.InvalidPolicy;
    if (target.slot_id.len > ID_BYTES_MAX) return error.InvalidPolicy;
}

fn slot_exists(db: sqlite.Db, slot_id: []const u8) sqlite.Error!bool {
    var stmt = try db.prepare("SELECT 1 FROM credential_slot WHERE id = ?");
    defer stmt.finalize();
    try stmt.bind_text(1, slot_id);
    return try stmt.step();
}

fn count_slots(db: sqlite.Db) sqlite.Error!u32 {
    var stmt = try db.prepare("SELECT COUNT(*) FROM credential_slot");
    defer stmt.finalize();
    const has_row = try stmt.step();
    assert(has_row);
    const total = stmt.column_int(0);
    return if (total <= 0) 0 else @intCast(total);
}

fn failover_rule_exists(
    db: sqlite.Db,
    scope_kind: FailoverScopeKind,
    scope_key: []const u8,
    priority: i32,
) sqlite.Error!bool {
    var stmt = try db.prepare(
        "SELECT 1 FROM credential_failover WHERE scope_kind = ? AND scope_key = ? AND ord = ?",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, scope_kind.name());
    try stmt.bind_text(2, scope_key);
    try stmt.bind_int(3, priority);
    return try stmt.step();
}

fn count_failover_rules(db: sqlite.Db) sqlite.Error!u32 {
    var stmt = try db.prepare("SELECT COUNT(*) FROM credential_failover");
    defer stmt.finalize();
    const has_row = try stmt.step();
    assert(has_row);
    const total = stmt.column_int(0);
    return if (total <= 0) 0 else @intCast(total);
}

fn import_provider_env(
    pool: *CredentialPool,
    env: *const std.process.Environ.Map,
    provider: []const u8,
    key_env: []const u8,
) Error!u32 {
    var seen: [IMPORT_KEYS_MAX][]const u8 = undefined;
    var seen_len: usize = 0;
    var imported: u32 = 0;
    var id_buf: [ID_BYTES_MAX]u8 = undefined;
    var label_buf: [LABEL_BYTES_MAX]u8 = undefined;
    var name_buf: [128]u8 = undefined;

    if (env.get(key_env)) |raw| {
        const key = std.mem.trim(u8, raw, " \t\r\n");
        if (valid_env_secret(key)) {
            const slot_id = std.fmt.bufPrint(&id_buf, "{s}:default", .{provider}) catch
                return error.KeyTooLong;
            try pool.upsert_slot(.{
                .id = slot_id,
                .provider = provider,
                .kind = .api_key,
                .label = "default",
                .secret_ref = key,
                .priority = @intCast(imported),
            });
            seen[seen_len] = key;
            seen_len += 1;
            imported += 1;
        }
    }

    const multi_name = std.fmt.bufPrint(&name_buf, "{s}S", .{key_env}) catch
        return error.KeyTooLong;
    if (env.get(multi_name)) |raw| {
        var it = std.mem.splitScalar(u8, raw, ',');
        var idx: u32 = 1;
        while (it.next()) |part| : (idx += 1) {
            if (seen_len >= IMPORT_KEYS_MAX) break;
            const key = std.mem.trim(u8, part, " \t\r\n");
            if (!valid_env_secret(key)) continue;
            if (slice_contains_secret(seen[0..seen_len], key)) continue;
            const slot_id = std.fmt.bufPrint(&id_buf, "{s}:key-{d}", .{ provider, idx }) catch
                return error.KeyTooLong;
            const label = std.fmt.bufPrint(&label_buf, "key-{d}", .{idx}) catch
                return error.KeyTooLong;
            try pool.upsert_slot(.{
                .id = slot_id,
                .provider = provider,
                .kind = .api_key,
                .label = label,
                .secret_ref = key,
                .priority = @intCast(imported),
            });
            seen[seen_len] = key;
            seen_len += 1;
            imported += 1;
        }
    }

    var idx: u32 = 1;
    while (idx <= IMPORT_KEYS_MAX) : (idx += 1) {
        if (seen_len >= IMPORT_KEYS_MAX) break;
        const env_name = std.fmt.bufPrint(&name_buf, "{s}_{d}", .{ key_env, idx }) catch
            return error.KeyTooLong;
        const raw = env.get(env_name) orelse continue;
        const key = std.mem.trim(u8, raw, " \t\r\n");
        if (!valid_env_secret(key)) continue;
        if (slice_contains_secret(seen[0..seen_len], key)) continue;
        const slot_id = std.fmt.bufPrint(&id_buf, "{s}:num-{d}", .{ provider, idx }) catch
            return error.KeyTooLong;
        const label = std.fmt.bufPrint(&label_buf, "num-{d}", .{idx}) catch
            return error.KeyTooLong;
        try pool.upsert_slot(.{
            .id = slot_id,
            .provider = provider,
            .kind = .api_key,
            .label = label,
            .secret_ref = key,
            .priority = @intCast(imported),
        });
        seen[seen_len] = key;
        seen_len += 1;
        imported += 1;
    }

    return imported;
}

fn valid_env_secret(key: []const u8) bool {
    if (key.len == 0 or key.len > SECRET_BYTES_MAX) return false;
    for (key) |ch| switch (ch) {
        '!', '#'...'&', '('...'~' => {},
        else => return false,
    };
    return true;
}

fn slice_contains_secret(items: []const []const u8, needle: []const u8) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

const ExistingIdentity = struct {
    provider_bytes: [PROVIDER_BYTES_MAX]u8 = undefined,
    provider_len: u8 = 0,
    kind: SlotKind,

    fn provider(self: *const ExistingIdentity) []const u8 {
        return self.provider_bytes[0..self.provider_len];
    }
};

fn existing_slot_identity(db: sqlite.Db, id: []const u8) Error!?ExistingIdentity {
    var stmt = try db.prepare("SELECT provider, kind FROM credential_slot WHERE id = ?1 LIMIT 1");
    defer stmt.finalize();
    try stmt.bind_text(1, id);
    if (!try stmt.step()) return null;
    const prov = stmt.column_text(0);
    if (prov.len > PROVIDER_BYTES_MAX) return error.InvalidSlot;
    const kind = SlotKind.parse(stmt.column_text(1)) orelse return error.CorruptEnum;
    var out: ExistingIdentity = .{ .kind = kind };
    @memcpy(out.provider_bytes[0..prov.len], prov);
    out.provider_len = @intCast(prov.len);
    return out;
}

/// Built-in provider routes not in `descriptor.BUILT_IN` (subscription plugins and CLI runners).
pub const BuiltinRouteProvider = enum(u8) {
    claude_subscription,
    claude_code,
    openai_chatgpt,
    openai_codex,
    antigravity,

    const BY_ID: std.StaticStringMap(BuiltinRouteProvider) = .initComptime(.{
        .{ "claude-subscription", .claude_subscription },
        .{ "claude-code", .claude_code },
        .{ "openai-chatgpt", .openai_chatgpt },
        .{ "openai-codex", .openai_codex },
        .{ "antigravity", .antigravity },
    });

    pub fn parse(id: []const u8) ?BuiltinRouteProvider {
        return BY_ID.get(id);
    }
};

/// True when `id` names a known built-in provider (descriptor or built-in route).
pub fn is_known_provider(id: []const u8) bool {
    return descriptor.find(id) != null or BuiltinRouteProvider.parse(id) != null;
}

/// Matches rows for `?1`: `claude-subscription` also reads `anthropic` `oauth_sub` slots
/// (added via Settings with the default provider), while `anthropic` excludes `oauth_sub`
/// so subscription tokens never go out as API keys. Other providers match `provider = ?1`.
const PROVIDER_MATCH_SQL =
    "((?1 = 'claude-subscription' AND (provider = 'claude-subscription' " ++
    "OR (provider = 'anthropic' AND kind = 'oauth_sub'))) " ++
    "OR (?1 = 'anthropic' AND provider = 'anthropic' AND kind != 'oauth_sub') " ++
    "OR (?1 != 'claude-subscription' AND ?1 != 'anthropic' AND provider = ?1))";

pub const SlotProviderHint = struct {
    provider: []const u8,
    kind: SlotKind,
};

/// Opens `<state_root>/global.db` read-only without following a final symlink.
/// Returns null when the file is missing or cannot be opened; never creates the file.
pub fn open_read_only_pool(
    arena: Allocator,
    state_root: []const u8,
) Allocator.Error!?sqlite.Db {
    if (state_root.len == 0) return null;
    const db_path = try pool_path(arena, state_root);
    return sqlite.Db.open_read_only_no_follow(db_path) catch null;
}

/// Looks up a slot's `(provider, kind)` by label on an already-open read-only pool database.
pub fn slot_provider_from_db(
    arena: Allocator,
    db: sqlite.Db,
    slot_id: []const u8,
) Allocator.Error!?SlotProviderHint {
    if (slot_id.len == 0) return null;
    var stmt = db.prepare(
        "SELECT provider, kind FROM credential_slot WHERE id = ?1 LIMIT 1",
    ) catch return null;
    defer stmt.finalize();
    stmt.bind_text(1, slot_id) catch return null;
    if (!(stmt.step() catch return null)) return null;
    const kind = SlotKind.parse(stmt.column_text(1)) orelse return null;
    return .{
        .provider = try arena.dupe(u8, stmt.column_text(0)),
        .kind = kind,
    };
}

/// Read-only lookup of a slot's `(provider, kind)` by label in `<state_root>/global.db`.
/// Returns null if the database or slot does not exist; never creates the file or reads secrets.
pub fn slot_provider_for_label(
    arena: Allocator,
    state_root: []const u8,
    slot_id: []const u8,
) Allocator.Error!?SlotProviderHint {
    var db = (try open_read_only_pool(arena, state_root)) orelse return null;
    defer db.close();
    return slot_provider_from_db(arena, db, slot_id);
}

fn find_healthy_pinned(
    db: sqlite.Db,
    gpa: Allocator,
    provider: []const u8,
    batch: []const u8,
    pinned_slot_id: []const u8,
    now_ms: i64,
) Error!?Slot {
    var stmt = try db.prepare(
        "SELECT " ++ SLOT_SELECT_COLS ++ " FROM credential_slot " ++
            "WHERE " ++ PROVIDER_MATCH_SQL ++ " AND id = ?2 AND (?3 = '' OR batch = ?3) " ++
            "AND enabled = 1 AND auth_failed = 0 " ++
            "AND cooldown_until_ms <= ?4 AND window_exhausted_until_ms <= ?4",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, provider);
    try stmt.bind_text(2, pinned_slot_id);
    try stmt.bind_text(3, batch);
    try stmt.bind_int(4, now_ms);
    if (!try stmt.step()) return null;
    return try read_slot_row(gpa, &stmt);
}

fn find_best_healthy(
    db: sqlite.Db,
    gpa: Allocator,
    provider: []const u8,
    batch: []const u8,
    now_ms: i64,
) Error!?Slot {
    var stmt = try db.prepare(
        "SELECT " ++ SLOT_SELECT_COLS ++ " FROM credential_slot " ++
            "WHERE " ++ PROVIDER_MATCH_SQL ++ " AND (?2 = '' OR batch = ?2) " ++
            "AND enabled = 1 AND auth_failed = 0 " ++
            "AND cooldown_until_ms <= ?3 AND window_exhausted_until_ms <= ?3 " ++
            "ORDER BY active_leases ASC, priority ASC, last_used_ms ASC, id ASC LIMIT 1",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, provider);
    try stmt.bind_text(2, batch);
    try stmt.bind_int(3, now_ms);
    if (!try stmt.step()) return null;
    return try read_slot_row(gpa, &stmt);
}

fn mark_acquired(db: sqlite.Db, slot_id: []const u8, now_ms: i64) sqlite.Error!void {
    var stmt = try db.prepare(
        "UPDATE credential_slot SET active_leases = active_leases + 1, last_used_ms = ? " ++
            "WHERE id = ?",
    );
    defer stmt.finalize();
    try stmt.bind_int(1, now_ms);
    try stmt.bind_text(2, slot_id);
    _ = try stmt.step();
}

fn compute_exhausted(
    db: sqlite.Db,
    provider: []const u8,
    batch: []const u8,
    exact_slot_id: ?[]const u8,
) sqlite.Error!Exhausted {
    var stmt = if (exact_slot_id != null)
        try db.prepare(
            "SELECT auth_failed, cooldown_until_ms, window_exhausted_until_ms " ++
                "FROM credential_slot WHERE " ++ PROVIDER_MATCH_SQL ++
                " AND id = ?2 AND enabled = 1",
        )
    else
        try db.prepare(
            "SELECT auth_failed, cooldown_until_ms, window_exhausted_until_ms " ++
                "FROM credential_slot WHERE " ++ PROVIDER_MATCH_SQL ++
                " AND (?2 = '' OR batch = ?2) AND enabled = 1",
        );
    defer stmt.finalize();
    if (exact_slot_id) |slot_id| {
        try stmt.bind_text(1, provider);
        try stmt.bind_text(2, slot_id);
    } else {
        try stmt.bind_text(1, provider);
        try stmt.bind_text(2, batch);
    }
    var ex: Exhausted = .{};
    var count: u32 = 0;
    while (try stmt.step()) : (count += 1) {
        if (count >= SLOTS_MAX) break;
        ex.slots_checked += 1;
        if (stmt.column_int(0) != 0) {
            ex.has_auth_failed = true;
            continue;
        }
        const avail = @max(stmt.column_int(1), stmt.column_int(2));
        if (avail > 0 and (ex.next_available_ms == 0 or avail < ex.next_available_ms)) {
            ex.next_available_ms = avail;
        }
    }
    return ex;
}

fn read_slot_row(gpa: Allocator, stmt: *sqlite.Statement) Error!Slot {
    const kind = SlotKind.parse(stmt.column_text(2)) orelse return error.CorruptEnum;
    const id = try gpa.dupe(u8, stmt.column_text(0));
    errdefer gpa.free(id);
    const provider = try gpa.dupe(u8, stmt.column_text(1));
    errdefer gpa.free(provider);
    const batch = try gpa.dupe(u8, stmt.column_text(3));
    errdefer gpa.free(batch);
    const label = try gpa.dupe(u8, stmt.column_text(4));
    errdefer gpa.free(label);
    const secret_ref = try gpa.dupe(u8, stmt.column_text(5));
    errdefer gpa.free(secret_ref);
    const last_error = try gpa.dupe(u8, stmt.column_text(13));
    errdefer gpa.free(last_error);
    return .{
        .id = id,
        .provider = provider,
        .kind = kind,
        .batch = batch,
        .label = label,
        .secret_ref = secret_ref,
        .priority = @intCast(stmt.column_int(6)),
        .enabled = stmt.column_int(7) != 0,
        .auth_failed = stmt.column_int(8) != 0,
        .cooldown_until_ms = stmt.column_int(9),
        .window_exhausted_until_ms = stmt.column_int(10),
        .last_used_ms = stmt.column_int(11),
        .active_leases = @intCast(stmt.column_int(12)),
        .last_error = last_error,
    };
}

pub fn free_slots(gpa: Allocator, slots: []Slot) void {
    for (slots) |*slot| slot.deinit(gpa);
    gpa.free(slots);
}

pub fn free_owned_targets(gpa: Allocator, targets: []OwnedFailoverTarget) void {
    for (targets) |*target| target.deinit(gpa);
    gpa.free(targets);
}

const testing = std.testing;

test "credential_pool: concurrent WAL spread across 4 slots, pinned slot, and release clamp" {
    // no reference test: new multi-key and 5h-window rotation feature
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const db_path = try pool_path(gpa, base);
    defer gpa.free(db_path);

    var main_pool: CredentialPool = try .open(db_path);
    defer main_pool.deinit();
    var subagent_pool: CredentialPool = try .open(db_path);
    defer subagent_pool.deinit();

    const inputs = [_]SlotInput{
        .{
            .id = "anthropic:k1",
            .provider = "anthropic",
            .kind = .api_key,
            .secret_ref = "sk-1",
            .priority = 1,
        },
        .{
            .id = "anthropic:k2",
            .provider = "anthropic",
            .kind = .api_key,
            .secret_ref = "sk-2",
            .priority = 2,
        },
        .{
            .id = "anthropic:k3",
            .provider = "anthropic",
            .kind = .api_key,
            .secret_ref = "sk-3",
            .priority = 3,
        },
        .{
            .id = "anthropic:k4",
            .provider = "anthropic",
            .kind = .api_key,
            .secret_ref = "sk-4",
            .priority = 4,
        },
    };
    for (inputs) |inp| try main_pool.upsert_slot(inp);

    // Alternating main and subagent connections spread across all 4 slots cleanly.
    var s1 = try main_pool.acquire(gpa, "anthropic", null, 1_000);
    defer s1.deinit(gpa);
    var s2 = try subagent_pool.acquire(gpa, "anthropic", null, 1_001);
    defer s2.deinit(gpa);
    var s3 = try main_pool.acquire(gpa, "anthropic", null, 1_002);
    defer s3.deinit(gpa);
    var s4 = try subagent_pool.acquire(gpa, "anthropic", null, 1_003);
    defer s4.deinit(gpa);

    try testing.expectEqualStrings("anthropic:k1", s1.acquired.id);
    try testing.expectEqualStrings("anthropic:k2", s2.acquired.id);
    try testing.expectEqualStrings("anthropic:k3", s3.acquired.id);
    try testing.expectEqualStrings("anthropic:k4", s4.acquired.id);

    // Pinned slot is preferred even when active_leases == 1.
    var pinned = try subagent_pool.acquire(gpa, "anthropic", "anthropic:k3", 1_010);
    defer pinned.deinit(gpa);
    try testing.expectEqualStrings("anthropic:k3", pinned.acquired.id);
    try testing.expectEqual(@as(i32, 2), pinned.acquired.active_leases);

    // Release decrements and clamps at 0.
    try main_pool.release("anthropic:k1");
    try main_pool.release("anthropic:k1");
    var after = (try subagent_pool.get_slot(gpa, "anthropic:k1")).?;
    defer after.deinit(gpa);
    try testing.expectEqual(@as(i32, 0), after.active_leases);
}

test "credential_pool: classify_rate_limit detects 5h window, short 429, quota, and auth" {
    // no reference test: new multi-key and 5h-window rotation feature
    const now: i64 = 1_700_000_000_000;
    try testing.expectEqual(
        LimitKind.none,
        classify_rate_limit(200, "ok", null, null, now),
    );
    try testing.expectEqual(
        LimitKind.short_rpm,
        classify_rate_limit(429, "rate limit exceeded", 15_000, null, now),
    );
    try testing.expectEqual(
        LimitKind.window_5h,
        classify_rate_limit(429, "You hit your 5-hour limit", null, null, now),
    );
    try testing.expectEqual(
        LimitKind.window_5h,
        classify_rate_limit(429, "slow down", null, now + 20 * 60 * 1000, now),
    );
    try testing.expectEqual(
        LimitKind.quota_exhausted,
        classify_rate_limit(429, "insufficient_quota on billing account", null, null, now),
    );
    try testing.expectEqual(
        LimitKind.auth_required,
        classify_rate_limit(401, "invalid_api_key", null, null, now),
    );
    try testing.expectEqual(
        LimitKind.auth_required,
        classify_rate_limit(403, "Google sign-in required: OAuth token expired", null, null, now),
    );
}

test "credential_pool: 5h window rotation and cross-subagent auth_required failover" {
    // no reference test: new multi-key and 5h-window rotation feature
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const db_path = try pool_path(gpa, base);
    defer gpa.free(db_path);

    var subagent_a: CredentialPool = try .open(db_path);
    defer subagent_a.deinit();
    var subagent_b: CredentialPool = try .open(db_path);
    defer subagent_b.deinit();

    try subagent_a.upsert_slot(.{
        .id = "antigravity:acc1",
        .provider = "antigravity",
        .kind = .oauth_sub,
        .secret_ref = "ag-tok-1",
    });
    try subagent_a.upsert_slot(.{
        .id = "claude-sub:acc1",
        .provider = "claude-subscription",
        .kind = .oauth_sub,
        .secret_ref = "cl-tok-1",
    });
    try subagent_a.upsert_slot(.{
        .id = "openai-chatgpt:acc1",
        .provider = "openai-chatgpt",
        .kind = .oauth_sub,
        .secret_ref = "oa-tok-1",
    });

    const now: i64 = 10_000_000;
    // Subagent A hits expired Google sign-in on antigravity -> marks auth_failed in SQLite.
    try subagent_a.report_limit(
        "antigravity:acc1",
        .auth_required,
        null,
        now,
        "Google sign-in expired",
    );

    // Subagent B immediately skips antigravity and lands on claude-subscription.
    const chain = [_][]const u8{ "antigravity", "claude-subscription", "openai-chatgpt" };
    var first = try subagent_b.select_provider_chain(gpa, &chain, now);
    defer first.deinit(gpa);
    try testing.expectEqualStrings("claude-sub:acc1", first.selected.slot.id);
    try testing.expectEqual(@as(u32, 1), first.selected.provider_index);

    // Subagent B hits 5-hour window on claude-subscription -> rotates to openai-chatgpt.
    try subagent_b.report_limit(
        "claude-sub:acc1",
        .window_5h,
        now + WINDOW_5H_MS,
        now,
        "5-hour usage limit reached",
    );
    var second = try subagent_a.select_provider_chain(gpa, &chain, now + 1_000);
    defer second.deinit(gpa);
    try testing.expectEqualStrings("openai-chatgpt:acc1", second.selected.slot.id);
    try testing.expectEqual(@as(u32, 2), second.selected.provider_index);

    // Exhausting openai-chatgpt with short RPM returns earliest next_available_ms + auth flag.
    try subagent_a.report_limit(
        "openai-chatgpt:acc1",
        .short_rpm,
        now + 45_000,
        now + 1_000,
        "429 rpm",
    );
    var none = try subagent_b.select_provider_chain(gpa, &chain, now + 2_000);
    defer none.deinit(gpa);
    try testing.expect(none == .all_exhausted);
    try testing.expectEqual(now + 45_000, none.all_exhausted.next_available_ms);
    try testing.expect(none.all_exhausted.has_auth_failed);

    // User logs back into antigravity -> clear_provider_auth_failed restores it immediately.
    try subagent_a.clear_provider_auth_failed("antigravity");
    var restored = try subagent_b.select_provider_chain(gpa, &chain, now + 3_000);
    defer restored.deinit(gpa);
    try testing.expectEqualStrings("antigravity:acc1", restored.selected.slot.id);
}

test "credential_pool: impl-medium batch never escalates to unconfigured review-high slot" {
    // no reference test: new multi-key and 5h-window rotation feature
    const gpa = testing.allocator;
    var pool: CredentialPool = try .open_memory();
    defer pool.deinit();

    // Medium-tier implementation batch slots.
    try pool.upsert_slot(.{
        .id = "openai-chatgpt:impl-1",
        .provider = "openai-chatgpt",
        .kind = .oauth_sub,
        .batch = "impl-medium",
        .secret_ref = "tok-impl-1",
        .priority = 1,
    });
    try pool.upsert_slot(.{
        .id = "claude-sub:impl-2",
        .provider = "claude-subscription",
        .kind = .oauth_sub,
        .batch = "impl-medium",
        .secret_ref = "tok-impl-2",
        .priority = 2,
    });
    // Expensive review-high slot that MUST NOT be selected by impl-medium failover.
    try pool.upsert_slot(.{
        .id = "openai-chatgpt:review-astra",
        .provider = "openai-chatgpt",
        .kind = .oauth_sub,
        .batch = "review-high",
        .secret_ref = "tok-astra-high",
        .priority = 0,
    });

    // Configure batch failover for "impl-medium" using only medium-tier targets.
    try pool.set_failover_policy(.{
        .scope_kind = .batch,
        .scope_key = "impl-medium",
        .targets = &.{
            .{
                .provider = "openai-chatgpt",
                .model = "gpt-6.2-sol",
                .effort = .medium,
                .batch = "impl-medium",
            },
            .{
                .provider = "claude-subscription",
                .model = "claude-sonnet-4-6",
                .effort = .medium,
                .batch = "impl-medium",
            },
        },
    });

    const now: i64 = 50_000_000;
    // Primary impl-medium slot fails with 5h window.
    try pool.report_limit(
        "openai-chatgpt:impl-1",
        .window_5h,
        now + WINDOW_5H_MS,
        now,
        "5h limit",
    );

    var rotated = try pool.select_with_fallback(gpa, .{
        .slot_id = "openai-chatgpt:impl-1",
        .batch = "impl-medium",
        .model = "gpt-6.2-sol",
        .effort = .medium,
    }, now);
    defer rotated.deinit(gpa);
    try testing.expect(rotated == .selected);
    try testing.expectEqualStrings("claude-sub:impl-2", rotated.selected.slot.id);
    try testing.expectEqualStrings("claude-sonnet-4-6", rotated.selected.model);
    try testing.expectEqual(thinking.Level.medium, rotated.selected.effort);
    try testing.expectEqual(FailoverScopeKind.batch, rotated.selected.matched_scope);

    // Second impl-medium slot fails with auth_required -> MUST return all_exhausted, NEVER
    // pick the healthy "review-high" / astra-high slot!
    try pool.report_limit(
        "claude-sub:impl-2",
        .auth_required,
        null,
        now,
        "oauth expired",
    );
    var exhausted = try pool.select_with_fallback(gpa, .{
        .batch = "impl-medium",
        .model = "gpt-6.2-sol",
        .effort = .medium,
    }, now);
    defer exhausted.deinit(gpa);
    try testing.expect(exhausted == .all_exhausted);
    try testing.expectEqual(now + WINDOW_5H_MS, exhausted.all_exhausted.next_available_ms);
    try testing.expect(exhausted.all_exhausted.has_auth_failed);
}

test "credential_pool: select_with_fallback obeys slot -> batch -> model_effort precedence" {
    // no reference test: new multi-key and 5h-window rotation feature
    const gpa = testing.allocator;
    var pool: CredentialPool = try .open_memory();
    defer pool.deinit();

    try pool.upsert_slot(.{
        .id = "p:slot-target",
        .provider = "prov-a",
        .kind = .api_key,
        .batch = "b1",
        .secret_ref = "sk-a",
    });
    try pool.upsert_slot(.{
        .id = "p:batch-target",
        .provider = "prov-b",
        .kind = .api_key,
        .batch = "b1",
        .secret_ref = "sk-b",
    });
    try pool.upsert_slot(.{
        .id = "p:me-target",
        .provider = "prov-c",
        .kind = .api_key,
        .secret_ref = "sk-c",
    });

    try pool.set_failover_policy(.{
        .scope_kind = .slot,
        .scope_key = "origin-slot",
        .targets = &.{.{ .provider = "prov-a", .model = "m-slot", .effort = .low }},
    });
    try pool.set_failover_policy(.{
        .scope_kind = .batch,
        .scope_key = "b1",
        .targets = &.{.{ .provider = "prov-b", .model = "m-batch", .effort = .medium }},
    });
    var key_buf: [64]u8 = undefined;
    const me_key = try model_effort_key(&key_buf, "m-origin", .medium);
    try pool.set_failover_policy(.{
        .scope_kind = .model_effort,
        .scope_key = me_key,
        .targets = &.{.{ .provider = "prov-c", .model = "m-me", .effort = .medium }},
    });

    const now: i64 = 10_000;
    // 1. Slot policy wins over batch and model_effort.
    var r1 = try pool.select_with_fallback(gpa, .{
        .slot_id = "origin-slot",
        .batch = "b1",
        .model = "m-origin",
        .effort = .medium,
    }, now);
    defer r1.deinit(gpa);
    try testing.expectEqual(FailoverScopeKind.slot, r1.selected.matched_scope);
    try testing.expectEqualStrings("m-slot", r1.selected.model);

    // 2. Unknown slot falls back to batch policy.
    var r2 = try pool.select_with_fallback(gpa, .{
        .slot_id = "other-slot",
        .batch = "b1",
        .model = "m-origin",
        .effort = .medium,
    }, now);
    defer r2.deinit(gpa);
    try testing.expectEqual(FailoverScopeKind.batch, r2.selected.matched_scope);
    try testing.expectEqualStrings("m-batch", r2.selected.model);

    // 3. Unknown slot and batch fall back to model_effort policy.
    var r3 = try pool.select_with_fallback(gpa, .{
        .batch = "other-batch",
        .model = "m-origin",
        .effort = .medium,
    }, now);
    defer r3.deinit(gpa);
    try testing.expectEqual(FailoverScopeKind.model_effort, r3.selected.matched_scope);
    try testing.expectEqualStrings("m-me", r3.selected.model);
}

test "credential_pool: RoutingIntent customizes order while Settings SafetyCap clamps" {
    // no reference test: new multi-key and 5h-window rotation feature
    const gpa = testing.allocator;
    var pool: CredentialPool = try .open_memory();
    defer pool.deinit();

    try pool.upsert_slot(.{
        .id = "openai-chatgpt:sol-1",
        .provider = "openai-chatgpt",
        .kind = .oauth_sub,
        .batch = "impl-medium",
        .secret_ref = "tok-sol-1",
    });
    try pool.upsert_slot(.{
        .id = "claude-sub:sonnet-1",
        .provider = "claude-subscription",
        .kind = .oauth_sub,
        .batch = "impl-medium",
        .secret_ref = "tok-sonnet-1",
    });
    try pool.upsert_slot(.{
        .id = "openai-chatgpt:astra-high",
        .provider = "openai-chatgpt",
        .kind = .oauth_sub,
        .batch = "review-high",
        .secret_ref = "tok-astra-secret",
    });

    // Settings layer defines hard safety cap: max effort medium, only sol/sonnet in impl-medium.
    const settings_policy: SettingsRoutingPolicy = .{
        .safety_cap = .{
            .max_effort = .medium,
            .require_allowlist = true,
            .allowed_batches = &.{"impl-medium"},
            .allowed_targets = &.{
                .{
                    .provider = "openai-chatgpt",
                    .model = "gpt-6.2-sol",
                    .max_effort = .medium,
                    .batch = "impl-medium",
                },
                .{
                    .provider = "claude-subscription",
                    .model = "claude-sonnet-4-6",
                    .max_effort = .medium,
                    .batch = "impl-medium",
                },
            },
        },
        .profiles = &.{.{
            .name = "impl-default",
            .batch = "impl-medium",
            .targets = &.{.{
                .provider = "openai-chatgpt",
                .model = "gpt-6.2-sol",
                .effort = .medium,
                .batch = "impl-medium",
            }},
        }},
    };

    const now: i64 = 90_000;
    // Case A: Workflow tries to load gpt-6.2-astra high (disallowed model + batch + effort) first,
    // then prefers claude-sonnet-4-6 medium over gpt-6.2-sol medium.
    // SafetyCap drops the disallowed astra target and honors the allowed preference order.
    const routing_intent: RoutingIntent = .{
        .batch = "impl-medium",
        .max_effort = .high, // Attempt to raise cap above Settings medium -> ignored!
        .preferred_targets = &.{
            .{
                .provider = "openai-chatgpt",
                .model = "gpt-6.2-astra",
                .effort = .high,
                .batch = "review-high",
            },
            .{
                .provider = "claude-subscription",
                .model = "claude-sonnet-4-6",
                .effort = .medium,
            },
            .{
                .provider = "openai-chatgpt",
                .model = "gpt-6.2-sol",
                .effort = .medium,
            },
        },
    };
    var resolved = try resolve_routing(&settings_policy, &routing_intent, &pool, gpa, now);
    defer resolved.deinit(gpa);
    try testing.expectEqual(@as(u32, 1), resolved.dropped_by_cap);
    try testing.expectEqual(@as(u32, 2), resolved.candidates_considered);
    try testing.expect(resolved.selection == .selected);
    try testing.expectEqualStrings("claude-sub:sonnet-1", resolved.selection.selected.slot.id);
    try testing.expectEqualStrings("claude-sonnet-4-6", resolved.selection.selected.model);
    try testing.expectEqual(thinking.Level.medium, resolved.selection.selected.effort);

    // Case B: Workflow requests an allowed model at high effort with clamp_effort = true -> clamped
    // down to Settings max_effort (.medium).
    const clamp_intent: RoutingIntent = .{
        .batch = "impl-medium",
        .clamp_effort = true,
        .preferred_targets = &.{.{
            .provider = "openai-chatgpt",
            .model = "gpt-6.2-sol",
            .effort = .high,
        }},
    };
    var clamped = try resolve_routing(&settings_policy, &clamp_intent, &pool, gpa, now);
    defer clamped.deinit(gpa);
    try testing.expectEqual(@as(u32, 1), clamped.clamped_by_cap);
    try testing.expect(clamped.selection == .selected);
    try testing.expectEqualStrings("gpt-6.2-sol", clamped.selection.selected.model);
    try testing.expectEqual(thinking.Level.medium, clamped.selection.selected.effort);

    // Case C: Workflow selects named profile without seeing raw keys, and narrows effort to .low.
    const profile_intent: RoutingIntent = .{
        .profile = "impl-default",
        .max_effort = .low,
        .clamp_effort = true,
    };
    var prof = try resolve_routing(&settings_policy, &profile_intent, &pool, gpa, now);
    defer prof.deinit(gpa);
    try testing.expectEqual(@as(u32, 1), prof.clamped_by_cap);
    try testing.expectEqual(thinking.Level.low, prof.selection.selected.effort);

    // Case D: Spec parser works cleanly for workflow routing specs.
    const parsed = try parse_target_spec("openai-chatgpt:gpt-6.2-sol@medium#impl-medium");
    try testing.expectEqualStrings("openai-chatgpt", parsed.provider);
    try testing.expectEqualStrings("gpt-6.2-sol", parsed.model);
    try testing.expectEqual(thinking.Level.medium, parsed.effort);
    try testing.expectEqualStrings("impl-medium", parsed.batch);
}

test "credential_pool: SafetyCap persistence, masked summaries, failover CRUD, and env import" {
    // no reference test: new credential pool settings CRUD, masking, and env import
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var pool: CredentialPool = try .open_memory();
    defer pool.deinit();

    // Default SafetyCap when no row exists yet.
    const def_cap = try pool.load_safety_cap();
    try testing.expectEqual(thinking.Level.xhigh, def_cap.max_effort);
    try testing.expect(!def_cap.allow_provider_escalation);
    try testing.expect(!def_cap.allow_cross_tier_model_escalation);

    // Save and reload SafetyCap.
    try pool.save_safety_cap(.{
        .max_effort = .medium,
        .allow_provider_escalation = true,
        .allow_cross_tier_model_escalation = false,
    });
    const saved_cap = try pool.load_safety_cap();
    try testing.expectEqual(thinking.Level.medium, saved_cap.max_effort);
    try testing.expect(saved_cap.allow_provider_escalation);
    try testing.expect(!saved_cap.allow_cross_tier_model_escalation);

    // Masked slot summaries must never expose raw secrets.
    try pool.upsert_slot(.{
        .id = "ant-1",
        .provider = "anthropic",
        .kind = .api_key,
        .batch = "impl-medium",
        .secret_ref = "sk-ant-super-secret-9876",
        .priority = 1,
    });
    try pool.upsert_slot(.{
        .id = "ant-short",
        .provider = "anthropic",
        .kind = .api_key,
        .secret_ref = "abcd",
        .priority = 2,
    });
    try pool.upsert_slot(.{
        .id = "oa-sub",
        .provider = "openai-chatgpt",
        .kind = .oauth_sub,
        .secret_ref = "oauth-raw-refresh-token",
        .priority = 0,
    });
    try pool.upsert_slot(.{
        .id = "cc-cli",
        .provider = "claude-code",
        .kind = .cli_profile,
        .secret_ref = "profile-secret-path",
        .priority = 0,
    });

    const summaries = try pool.list_slot_summaries(arena);
    try testing.expectEqual(@as(usize, 4), summaries.len);
    for (summaries) |s| {
        try testing.expect(std.mem.find(u8, s.credential_hint, "super-secret") == null);
        try testing.expect(std.mem.find(u8, s.credential_hint, "refresh-token") == null);
    }
    try testing.expectEqualStrings("ant-1", summaries[0].id);
    try testing.expectEqualStrings("...9876", summaries[0].credential_hint);
    try testing.expectEqualStrings("ant-short", summaries[1].id);
    try testing.expectEqualStrings("****", summaries[1].credential_hint);
    try testing.expectEqualStrings("cc-cli", summaries[2].id);
    try testing.expectEqualStrings("cli", summaries[2].credential_hint);
    try testing.expectEqualStrings("oa-sub", summaries[3].id);
    try testing.expectEqualStrings("oauth", summaries[3].credential_hint);

    // Checked slot removal returns true once, then false.
    try testing.expect(try pool.remove_slot_checked("ant-short"));
    try testing.expect(!try pool.remove_slot_checked("ant-short"));

    // Failover rule CRUD.
    try pool.upsert_failover_rule(.batch, "impl-medium", 0, .{
        .provider = "openai",
        .model = "gpt-5",
        .effort = .medium,
        .batch = "fallback-batch",
    });
    const rules = try pool.list_failover_rules(arena);
    try testing.expectEqual(@as(usize, 1), rules.len);
    try testing.expectEqual(FailoverScopeKind.batch, rules[0].scope_kind);
    try testing.expectEqualStrings("impl-medium", rules[0].scope_key);
    try testing.expectEqual(@as(i32, 0), rules[0].priority);
    try testing.expectEqualStrings("openai", rules[0].provider);
    try testing.expectEqualStrings("gpt-5", rules[0].model);
    try testing.expectEqual(thinking.Level.medium, rules[0].effort);
    try testing.expectEqualStrings("fallback-batch", rules[0].batch);

    try testing.expect(try pool.remove_failover(.batch, "impl-medium", 0));
    try testing.expect(!try pool.remove_failover(.batch, "impl-medium", 0));

    // Import from env map (single + multi + numbered, deduplicated).
    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    try env_map.put("ANTHROPIC_API_KEY", "sk-ant-env-1111");
    try env_map.put("ANTHROPIC_API_KEYS", "sk-ant-env-1111, sk-ant-env-2222");
    try env_map.put("OPENAI_API_KEY_1", "sk-oai-env-3333");
    const imported = try pool.import_from_env(&env_map);
    try testing.expectEqual(@as(u32, 3), imported);
}

test "credential_pool: claude-subscription rotates oauth_sub accounts across 5h window" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const db_path = try pool_path(arena, root);
    var pool: CredentialPool = try .open(db_path);
    defer pool.deinit();

    // claude1 is stored under anthropic + oauth_sub (Settings default);
    // claude2 is stored under claude-subscription.
    try pool.upsert_slot(.{
        .id = "claude1",
        .provider = "anthropic",
        .kind = .oauth_sub,
        .secret_ref = "sk-ant-oat01-fake-1",
        .priority = 0,
    });
    try pool.upsert_slot(.{
        .id = "claude2",
        .provider = "claude-subscription",
        .kind = .oauth_sub,
        .secret_ref = "sk-ant-oat01-fake-2",
        .priority = 1,
    });

    // Both accounts appear under claude-subscription (including anthropic oauth_sub).
    const sub_slots = try pool.list_slots(gpa, "claude-subscription");
    defer free_slots(gpa, sub_slots);
    try testing.expectEqual(@as(usize, 2), sub_slots.len);

    const now: i64 = 1_700_000_000_000;
    var first = try pool.acquire(gpa, "claude-subscription", null, now);
    defer first.deinit(gpa);
    try testing.expectEqualStrings("claude1", first.acquired.id);
    try testing.expectEqualStrings("sk-ant-oat01-fake-1", first.acquired.secret_ref);
    try pool.release("claude1");

    // 5h window limit on claude1 -> next request uses claude2.
    try pool.report_limit(
        "claude1",
        .window_5h,
        now + WINDOW_5H_MS,
        now,
        "5-hour usage limit reached",
    );
    var second = try pool.acquire(gpa, "claude-subscription", null, now + 1_000);
    defer second.deinit(gpa);
    try testing.expectEqualStrings("claude2", second.acquired.id);
    try testing.expectEqualStrings("sk-ant-oat01-fake-2", second.acquired.secret_ref);
    try pool.release("claude2");

    // Window reset brings claude1 back (higher priority 0 < 1).
    const after_reset = now + WINDOW_5H_MS + 1_000;
    var third = try pool.acquire(gpa, "claude-subscription", null, after_reset);
    defer third.deinit(gpa);
    try testing.expectEqualStrings("claude1", third.acquired.id);
    try pool.release("claude1");

    // auth_required on claude1 skips it and uses claude2.
    try pool.report_limit("claude1", .auth_required, null, after_reset + 1_000, "401 unauthorized");
    var fourth = try pool.acquire(gpa, "claude-subscription", null, after_reset + 2_000);
    defer fourth.deinit(gpa);
    try testing.expectEqualStrings("claude2", fourth.acquired.id);
    try pool.release("claude2");
}

test "credential_pool: anthropic API-key route excludes oauth_sub slots" {
    const gpa = testing.allocator;
    var pool: CredentialPool = try .open_memory();
    defer pool.deinit();

    try pool.upsert_slot(.{
        .id = "claude1",
        .provider = "anthropic",
        .kind = .oauth_sub,
        .secret_ref = "sk-ant-oat01-fake-1",
        .priority = 0,
    });
    try pool.upsert_slot(.{
        .id = "claude2",
        .provider = "anthropic",
        .kind = .oauth_sub,
        .secret_ref = "sk-ant-oat01-fake-2",
        .priority = 1,
    });
    try pool.upsert_slot(.{
        .id = "api1",
        .provider = "anthropic",
        .kind = .api_key,
        .secret_ref = "sk-ant-api03-fake-1",
        .priority = 2,
    });

    const api_slots = try pool.list_slots(gpa, "anthropic");
    defer free_slots(gpa, api_slots);
    try testing.expectEqual(@as(usize, 1), api_slots.len);
    try testing.expectEqualStrings("api1", api_slots[0].id);

    const now: i64 = 1_700_000_000_000;
    var first = try pool.acquire(gpa, "anthropic", null, now);
    defer first.deinit(gpa);
    try testing.expectEqualStrings("api1", first.acquired.id);
    try pool.release("api1");

    try pool.report_limit("api1", .window_5h, now + WINDOW_5H_MS, now, "rate limit");
    var second = try pool.acquire(gpa, "anthropic", null, now + 1_000);
    defer second.deinit(gpa);
    try testing.expect(second == .all_exhausted);

    // Subscription slots stay healthy and available on claude-subscription.
    var sub = try pool.acquire(gpa, "claude-subscription", null, now + 1_000);
    defer sub.deinit(gpa);
    try testing.expectEqualStrings("claude1", sub.acquired.id);
    try testing.expect(!sub.acquired.auth_failed);
    try pool.release("claude1");
}

test "credential_pool: upsert_slot refuses id conflict with different provider or kind" {
    const gpa = testing.allocator;
    var pool: CredentialPool = try .open_memory();
    defer pool.deinit();

    try pool.upsert_slot(.{
        .id = "shared-id",
        .provider = "openai",
        .kind = .api_key,
        .secret_ref = "sk-fake-openai",
    });

    try testing.expectError(error.SlotConflict, pool.upsert_slot(.{
        .id = "shared-id",
        .provider = "claude-subscription",
        .kind = .oauth_sub,
        .secret_ref = "sk-fake-claude",
    }));

    try testing.expectError(error.SlotConflict, pool.upsert_slot(.{
        .id = "shared-id",
        .provider = "openai",
        .kind = .oauth_sub,
        .secret_ref = "sk-fake-oauth",
    }));

    var kept = (try pool.get_slot(gpa, "shared-id")).?;
    defer kept.deinit(gpa);
    try testing.expectEqualStrings("openai", kept.provider);
    try testing.expectEqual(SlotKind.api_key, kept.kind);
    try testing.expectEqualStrings("sk-fake-openai", kept.secret_ref);

    // Updating the same id with matching provider and kind still succeeds.
    try pool.upsert_slot(.{
        .id = "shared-id",
        .provider = "openai",
        .kind = .api_key,
        .secret_ref = "sk-fake-openai-rotated",
    });
    var updated = (try pool.get_slot(gpa, "shared-id")).?;
    defer updated.deinit(gpa);
    try testing.expectEqualStrings("sk-fake-openai-rotated", updated.secret_ref);
}
