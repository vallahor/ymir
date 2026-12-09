//! Chained subagent credential grants, SQLite persistence, monotonic narrowing, and live
//! parent-chain intersection.
//!
//! Implements `docs/design/credential-vault.md` Sections 6 and 7 (V4):
//! - SQLite `credential_grant` table with `UNIQUE(principal_id, credential_id)` so revocation
//!   can never be bypassed by inserting a duplicate active row.
//! - Monotonic narrowing on `delegate_grant` (hosts, `allow_http`, placements, and TTL).
//! - Live, uncached parent-chain intersection (`evaluate_live` / `evaluate_live_baseline`)
//!   with immediate cascading revocation, expiry narrowing, cycle/depth guards, and fail-closed
//!   handling of any SQLite or JSON decode error.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const store = @import("store.zig");
const sqlite = @import("../store/sqlite.zig");

/// Prefix identifying a root human-approved orchestrator session principal (`"sup:<session>"`).
pub const ROOT_PREFIX = "sup:";
/// Prefix of a root project principal (`"sup:project:<hash>"`); a session ID never holds `:`,
/// so a session principal never takes this form.
pub const PROJECT_PRINCIPAL_PREFIX = ROOT_PREFIX ++ "project:";
/// `granted_by` marker for root human-approved session grants.
pub const ROOT_GRANTED_BY = "user";
/// Maximum byte length of a principal identifier (`"sup:<session>"` or subagent `run_id`).
pub const PRINCIPAL_ID_BYTES_MAX: u32 = types.OWNER_ID_BYTES_MAX;
/// Maximum byte length accepted for a JSON column read from SQLite.
pub const JSON_COLUMN_BYTES_MAX: usize = 64 * 1024;

const PLACEMENT_COUNT_MAX: usize = @typeInfo(types.FillPlacement).@"enum".field_names.len;

/// Borrowed view of a single hop's credential grant record.
pub const CredentialGrant = struct {
    grant_id: i64,
    /// Scope owner: `"sup:<session>"` for main, or subagent `run_id`.
    principal_id: []const u8,
    credential_id: []const u8,
    /// Explicit host allowlist for this hop; empty fails closed during evaluation.
    allowed_hosts: []const types.HostRule,
    /// Allowed placements for this hop; defaults to `.headers_only`.
    allowed_placements: types.PlacementSet = types.PlacementSet.initOne(.headers_only),
    /// Wall-clock expiry in ms (`0` = session-scoped until session ends).
    expires_at_ms: i64 = 0,
    /// Non-zero when revoked; immediately invalidates this hop and all descendants.
    revoked_at_ms: i64 = 0,
    /// `"user"` for root human approvals, or parent `principal_id` for delegated narrowing.
    granted_by: []const u8,
};

/// Owned copy of a `credential_grant` row loaded from SQLite.
pub const OwnedGrant = struct {
    grant_id: i64,
    principal_id: []u8,
    credential_id: []u8,
    allowed_hosts: []store.OwnedHostRule,
    allowed_placements: types.PlacementSet,
    expires_at_ms: i64,
    revoked_at_ms: i64,
    granted_by: []u8,
    created_at_ms: i64,

    pub fn deinit(self: *OwnedGrant, gpa: Allocator) void {
        if (self.principal_id.len > 0) gpa.free(self.principal_id);
        if (self.credential_id.len > 0) gpa.free(self.credential_id);
        free_owned_hosts(gpa, self.allowed_hosts);
        if (self.granted_by.len > 0) gpa.free(self.granted_by);
        self.* = undefined;
    }
};

/// Input for inserting a root human-approved session grant (`"sup:<session>"`).
pub const RootGrantInput = struct {
    principal_id: []const u8,
    credential_id: []const u8,
    allowed_hosts: []const types.HostRule,
    allowed_placements: types.PlacementSet = types.PlacementSet.initOne(.headers_only),
    expires_at_ms: i64 = 0,
    granted_by: []const u8 = ROOT_GRANTED_BY,
    now_ms: i64,
};

/// Input for delegating a narrowed grant from a parent principal to a child run.
pub const DelegateGrantInput = struct {
    parent_principal_id: []const u8,
    child_principal_id: []const u8,
    credential_id: []const u8,
    allowed_hosts: []const types.HostRule,
    allowed_placements: types.PlacementSet = types.PlacementSet.initOne(.headers_only),
    expires_at_ms: i64 = 0,
    now_ms: i64,
};

/// Narrowed grant scope consumed directly by `egress.EvaluateInput` and `egress.PrepareInput`.
pub const GrantScope = struct {
    allowed_hosts: []const types.HostRule,
    allowed_placements: types.PlacementSet,
    expires_at_ms: i64,
};

/// Effective grant produced by live parent-chain intersection.
pub const EffectiveGrant = struct {
    credential_id: []u8,
    allowed_hosts: []store.OwnedHostRule,
    host_rules: []types.HostRule,
    allowed_placements: types.PlacementSet,
    expires_at_ms: i64,
    chain_depth: u32,

    /// Returns a borrowed `GrantScope` ready for `egress.EvaluateInput` / `egress.PrepareInput`.
    pub fn as_scope(self: *const EffectiveGrant) GrantScope {
        return .{
            .allowed_hosts = self.host_rules,
            .allowed_placements = self.allowed_placements,
            .expires_at_ms = self.expires_at_ms,
        };
    }

    pub fn deinit(self: *EffectiveGrant, gpa: Allocator) void {
        if (self.credential_id.len > 0) gpa.free(self.credential_id);
        free_owned_hosts(gpa, self.allowed_hosts);
        if (self.host_rules.len > 0) gpa.free(self.host_rules);
        self.* = undefined;
    }
};

/// Fail-closed result of `evaluate_live` / `evaluate_live_baseline`.
pub const EvaluateResult = union(enum) {
    allow: EffectiveGrant,
    deny: types.EgressDecision,

    pub fn deinit(self: *EvaluateResult, gpa: Allocator) void {
        switch (self.*) {
            .allow => |*grant| grant.deinit(gpa),
            .deny => {},
        }
        self.* = undefined;
    }
};

/// Vault-level baseline for a credential, used as the starting intersection bound.
pub const VaultBaseline = struct {
    allowed_hosts: []const types.HostRule,
    allowed_placements: types.PlacementSet,
    revoked_at_ms: i64 = 0,
};

/// Result returned by a `ParentLookup` implementation when resolving one hop's parent.
pub const ParentLookupResult = union(enum) {
    /// Owned by the caller's `gpa`.
    parent: []u8,
    /// Principal has no parent row in the run table.
    none,
    /// Backend read or allocation failure (always treated as fail-closed denial).
    err,
};

/// Abstract parent-lineage lookup interface so `evaluate_live` works with either `project.db`'s
/// `run` table (`RunTableLookup`) or in-memory test/mock topologies.
pub const ParentLookup = struct {
    ctx: *anyopaque,
    resolve_parent_fn: *const fn (
        ctx: *anyopaque,
        gpa: Allocator,
        principal_id: []const u8,
    ) ParentLookupResult,
    is_root_fn: *const fn (ctx: *anyopaque, principal_id: []const u8) bool = default_is_root_fn,

    pub fn resolve_parent(
        self: ParentLookup,
        gpa: Allocator,
        principal_id: []const u8,
    ) ParentLookupResult {
        return self.resolve_parent_fn(self.ctx, gpa, principal_id);
    }

    pub fn is_root(self: ParentLookup, principal_id: []const u8) bool {
        return self.is_root_fn(self.ctx, principal_id);
    }
};

fn default_is_root_fn(_: *anyopaque, principal_id: []const u8) bool {
    return is_root_principal(principal_id);
}

/// Direct SQLite `run` table parent lookup matching `server/src/subagent/db.zig` (`SELECT parent
/// FROM run WHERE id = ?1`), ready for `project.db` integration.
pub const RunTableLookup = struct {
    db: sqlite.Db,

    pub fn lookup(self: *RunTableLookup) ParentLookup {
        return .{
            .ctx = @ptrCast(self),
            .resolve_parent_fn = resolve_from_run_table,
        };
    }

    fn resolve_from_run_table(
        ctx: *anyopaque,
        gpa: Allocator,
        principal_id: []const u8,
    ) ParentLookupResult {
        const self: *RunTableLookup = @ptrCast(@alignCast(ctx));
        var stmt = self.db.prepare("SELECT parent FROM run WHERE id = ?1") catch return .err;
        defer stmt.finalize();
        stmt.bind_text(1, principal_id) catch return .err;
        const has_row = stmt.step() catch return .err;
        if (!has_row) return .none;
        if (stmt.column_type(0) == .null) return .none;
        if (stmt.column_type(0) != .text) return .err;
        const raw = stmt.column_text(0);
        if (raw.len == 0) return .none;
        const owned = gpa.dupe(u8, raw) catch return .err;
        return .{ .parent = owned };
    }
};

pub const GrantError = error{
    InvalidPrincipalId,
    InvalidGrantedBy,
    InvalidTimestamp,
    InvalidExpiry,
    DuplicateHostRule,
    GrantAlreadyExists,
    TooManyGrants,
    ParentGrantNotFound,
    ParentGrantInactive,
    NotDirectParent,
    ParentLookupFailed,
    GrantEscalation,
    GrantCorrupt,
} || types.ValidationError || types.ParseEnumError || sqlite.Error || Allocator.Error;

const WireHostRule = struct {
    host: []const u8,
    port: u16,
    allow_http: bool,
};

/// Returns true iff `principal_id` is a non-empty root orchestrator principal (`"sup:<session>"`).
pub fn is_root_principal(principal_id: []const u8) bool {
    return std.mem.startsWith(u8, principal_id, ROOT_PREFIX) and
        principal_id.len > ROOT_PREFIX.len;
}

/// Initializes the `credential_grant` table and its index in `db`. Idempotent.
pub fn init_schema(db: sqlite.Db) sqlite.Error!void {
    try db.exec(
        \\CREATE TABLE IF NOT EXISTS credential_grant (
        \\    grant_id INTEGER PRIMARY KEY AUTOINCREMENT,
        \\    principal_id TEXT NOT NULL,
        \\    credential_id TEXT NOT NULL,
        \\    allowed_hosts_json TEXT NOT NULL,
        \\    allowed_placements_json TEXT NOT NULL,
        \\    expires_at_ms INTEGER NOT NULL DEFAULT 0,
        \\    revoked_at_ms INTEGER NOT NULL DEFAULT 0,
        \\    granted_by TEXT NOT NULL,
        \\    created_at_ms INTEGER NOT NULL,
        \\    UNIQUE(principal_id, credential_id)
        \\);
        \\CREATE INDEX IF NOT EXISTS idx_credential_grant_principal
        \\    ON credential_grant (principal_id);
    );
}

/// Inserts a root human-approved session grant (`principal_id` must have `"sup:"` prefix and
/// `granted_by` must equal `"user"`).
pub fn insert_root_grant(
    db: sqlite.Db,
    gpa: Allocator,
    input: RootGrantInput,
) GrantError!i64 {
    try validate_principal_id(input.principal_id);
    if (!is_root_principal(input.principal_id)) return error.InvalidPrincipalId;
    if (!std.mem.eql(u8, input.granted_by, ROOT_GRANTED_BY)) return error.InvalidGrantedBy;
    try types.validate_credential_id(input.credential_id);
    try validate_grant_hosts(input.allowed_hosts);
    if (input.expires_at_ms < 0) return error.InvalidExpiry;
    if (input.now_ms < 0) return error.InvalidTimestamp;

    try db.begin_immediate();
    errdefer db.rollback();

    try enforce_grants_per_run_limit(db, input.principal_id);
    const grant_id = try insert_grant_row(
        db,
        gpa,
        input.principal_id,
        input.credential_id,
        input.allowed_hosts,
        input.allowed_placements,
        input.expires_at_ms,
        input.granted_by,
        input.now_ms,
    );
    try db.commit();
    return grant_id;
}

/// Delegates a monotonically narrowed grant from `parent_principal_id` to `child_principal_id`.
///
/// Verifies via `parent_lookup` that `parent_principal_id` is the exact direct parent of
/// `child_principal_id`, rejects any escalation of hosts, `allow_http`, placements, or TTL,
/// and rejects delegation from a missing, revoked, or expired parent grant.
pub fn delegate_grant(
    db: sqlite.Db,
    gpa: Allocator,
    parent_lookup: ParentLookup,
    input: DelegateGrantInput,
) GrantError!i64 {
    try validate_principal_id(input.parent_principal_id);
    try validate_principal_id(input.child_principal_id);
    if (is_root_principal(input.child_principal_id) or
        parent_lookup.is_root(input.child_principal_id))
    {
        return error.InvalidPrincipalId;
    }
    if (std.mem.eql(u8, input.parent_principal_id, input.child_principal_id)) {
        return error.InvalidPrincipalId;
    }
    try types.validate_credential_id(input.credential_id);
    try validate_grant_hosts(input.allowed_hosts);
    if (input.expires_at_ms < 0) return error.InvalidExpiry;
    if (input.now_ms < 0) return error.InvalidTimestamp;

    try db.begin_immediate();
    errdefer db.rollback();

    switch (parent_lookup.resolve_parent(gpa, input.child_principal_id)) {
        .parent => |actual_parent| {
            defer gpa.free(actual_parent);
            if (actual_parent.len == 0 or
                !std.mem.eql(u8, actual_parent, input.parent_principal_id))
            {
                return error.NotDirectParent;
            }
        },
        .none => return error.NotDirectParent,
        .err => return error.ParentLookupFailed,
    }

    var parent = (try get_grant(db, gpa, input.parent_principal_id, input.credential_id)) orelse {
        return error.ParentGrantNotFound;
    };
    defer parent.deinit(gpa);

    if (parent.revoked_at_ms != 0) return error.ParentGrantInactive;
    if (parent.expires_at_ms != 0 and input.now_ms >= parent.expires_at_ms) {
        return error.ParentGrantInactive;
    }

    // Monotonic narrowing check 1: every child host rule must be permitted by parent without
    // upgrading `allow_http` from false to true.
    for (input.allowed_hosts) |child_rule| {
        const parent_rule = find_owned_host(
            parent.allowed_hosts,
            child_rule.host,
            child_rule.port,
        ) orelse {
            return error.GrantEscalation;
        };
        if (child_rule.allow_http and !parent_rule.allow_http) {
            return error.GrantEscalation;
        }
    }

    // Monotonic narrowing check 2: child placements must be a subset of parent placements.
    if (!input.allowed_placements.subsetOf(parent.allowed_placements)) {
        return error.GrantEscalation;
    }

    // Monotonic narrowing check 3: child TTL cannot extend or clear a non-zero parent TTL.
    if (parent.expires_at_ms != 0) {
        if (input.expires_at_ms == 0 or input.expires_at_ms > parent.expires_at_ms) {
            return error.GrantEscalation;
        }
    }

    try enforce_grants_per_run_limit(db, input.child_principal_id);
    const grant_id = try insert_grant_row(
        db,
        gpa,
        input.child_principal_id,
        input.credential_id,
        input.allowed_hosts,
        input.allowed_placements,
        input.expires_at_ms,
        input.parent_principal_id,
        input.now_ms,
    );
    try db.commit();
    return grant_id;
}

/// Revokes the grant for `(principal_id, credential_id)` by setting `revoked_at_ms = now_ms`.
/// Returns true if an active grant row was updated, false if not found or already revoked.
pub fn revoke_grant(
    db: sqlite.Db,
    principal_id: []const u8,
    credential_id: []const u8,
    now_ms: i64,
) GrantError!bool {
    try validate_principal_id(principal_id);
    try types.validate_credential_id(credential_id);
    if (now_ms <= 0) return error.InvalidTimestamp;

    var stmt = try db.prepare(
        \\UPDATE credential_grant
        \\SET revoked_at_ms = ?1
        \\WHERE principal_id = ?2 AND credential_id = ?3 AND revoked_at_ms = 0
    );
    defer stmt.finalize();
    try stmt.bind_int(1, now_ms);
    try stmt.bind_text(2, principal_id);
    try stmt.bind_text(3, credential_id);
    _ = try stmt.step();
    return db.changes() > 0;
}

/// Revokes every active grant row of `credential_id`, delegated rows too. Returns the count.
pub fn revoke_credential_grants(
    db: sqlite.Db,
    credential_id: []const u8,
    now_ms: i64,
) GrantError!u32 {
    try types.validate_credential_id(credential_id);
    if (now_ms <= 0) return error.InvalidTimestamp;

    var stmt = try db.prepare(
        \\UPDATE credential_grant
        \\SET revoked_at_ms = ?1
        \\WHERE credential_id = ?2 AND revoked_at_ms = 0
    );
    defer stmt.finalize();
    try stmt.bind_int(1, now_ms);
    try stmt.bind_text(2, credential_id);
    _ = try stmt.step();
    return changed_rows(db);
}

/// Deletes every grant row of `credential_id` when the credential leaves the vault.
/// Returns the count of deleted rows.
pub fn delete_credential_grants(db: sqlite.Db, credential_id: []const u8) GrantError!u32 {
    try types.validate_credential_id(credential_id);

    var stmt = try db.prepare("DELETE FROM credential_grant WHERE credential_id = ?1");
    defer stmt.finalize();
    try stmt.bind_text(1, credential_id);
    _ = try stmt.step();
    return changed_rows(db);
}

/// Counts grant rows that are not revoked and not expired at `now_ms`, for `credential_id`
/// or, when null, for all credentials.
pub fn count_active_grants(
    db: sqlite.Db,
    credential_id: ?[]const u8,
    now_ms: i64,
) GrantError!u32 {
    if (now_ms <= 0) return error.InvalidTimestamp;
    const active =
        \\SELECT COUNT(*) FROM credential_grant
        \\WHERE revoked_at_ms = 0 AND (expires_at_ms = 0 OR expires_at_ms > ?1)
    ;
    var stmt = if (credential_id) |id| blk: {
        try types.validate_credential_id(id);
        var by_credential = try db.prepare(active ++ " AND credential_id = ?2");
        errdefer by_credential.finalize();
        try by_credential.bind_text(2, id);
        break :blk by_credential;
    } else try db.prepare(active);
    defer stmt.finalize();
    try stmt.bind_int(1, now_ms);
    if (!try stmt.step()) return 0;
    return std.math.cast(u32, stmt.column_int(0)) orelse error.GrantCorrupt;
}

fn changed_rows(db: sqlite.Db) GrantError!u32 {
    return std.math.cast(u32, db.changes()) orelse error.GrantCorrupt;
}

/// Loads a single `credential_grant` row from SQLite and strictly decodes its JSON columns.
/// Malformed JSON, unknown fields, invalid host rules, or unknown `FillPlacement` tags fail closed
/// with `error.GrantCorrupt` / `error.UnknownEnumValue`.
pub fn get_grant(
    db: sqlite.Db,
    gpa: Allocator,
    principal_id: []const u8,
    credential_id: []const u8,
) GrantError!?OwnedGrant {
    try validate_principal_id(principal_id);
    try types.validate_credential_id(credential_id);

    var stmt = try db.prepare(
        \\SELECT grant_id, principal_id, credential_id, allowed_hosts_json,
        \\       allowed_placements_json, expires_at_ms, revoked_at_ms,
        \\       granted_by, created_at_ms
        \\FROM credential_grant
        \\WHERE principal_id = ?1 AND credential_id = ?2
    );
    defer stmt.finalize();
    try stmt.bind_text(1, principal_id);
    try stmt.bind_text(2, credential_id);

    const has_row = try stmt.step();
    if (!has_row) return null;

    if (stmt.column_type(0) != .integer or
        stmt.column_type(1) != .text or
        stmt.column_type(2) != .text or
        stmt.column_type(3) != .text or
        stmt.column_type(4) != .text or
        stmt.column_type(5) != .integer or
        stmt.column_type(6) != .integer or
        stmt.column_type(7) != .text or
        stmt.column_type(8) != .integer)
    {
        return error.GrantCorrupt;
    }

    const hosts_json = stmt.column_text(3);
    const placements_json = stmt.column_text(4);
    if (hosts_json.len > JSON_COLUMN_BYTES_MAX or placements_json.len > JSON_COLUMN_BYTES_MAX) {
        return error.GrantCorrupt;
    }

    const hosts = try decode_hosts_json(gpa, hosts_json);
    errdefer free_owned_hosts(gpa, hosts);

    const placements = try decode_placements_json(gpa, placements_json);

    const expires_at_ms = stmt.column_int(5);
    const revoked_at_ms = stmt.column_int(6);
    const created_at_ms = stmt.column_int(8);
    if (expires_at_ms < 0 or revoked_at_ms < 0 or created_at_ms < 0) {
        return error.GrantCorrupt;
    }

    const row_principal = stmt.column_text(1);
    const row_cred = stmt.column_text(2);
    const row_granted_by = stmt.column_text(7);
    if (row_principal.len == 0 or row_cred.len == 0 or row_granted_by.len == 0) {
        return error.GrantCorrupt;
    }

    const principal_copy = try gpa.dupe(u8, row_principal);
    errdefer gpa.free(principal_copy);
    const cred_copy = try gpa.dupe(u8, row_cred);
    errdefer gpa.free(cred_copy);
    const granted_by_copy = try gpa.dupe(u8, row_granted_by);
    errdefer gpa.free(granted_by_copy);

    return .{
        .grant_id = stmt.column_int(0),
        .principal_id = principal_copy,
        .credential_id = cred_copy,
        .allowed_hosts = hosts,
        .allowed_placements = placements,
        .expires_at_ms = expires_at_ms,
        .revoked_at_ms = revoked_at_ms,
        .granted_by = granted_by_copy,
        .created_at_ms = created_at_ms,
    };
}

/// Evaluates the live effective grant for `(run_id, credential_id)` using `meta_list` from
/// `VaultStore.list_meta` as the vault baseline. Always fails closed on any error.
pub fn evaluate_live(
    db: sqlite.Db,
    gpa: Allocator,
    parent_lookup: ParentLookup,
    meta_list: []const store.CredentialMeta,
    run_id: []const u8,
    credential_id: []const u8,
    now_ms: i64,
) EvaluateResult {
    const meta = find_meta(meta_list, credential_id) orelse {
        return .{ .deny = .deny_no_grant };
    };
    if (meta.allowed_hosts.len > types.ALLOWED_HOSTS_MAX) {
        return .{ .deny = .deny_host_not_allowed };
    }

    var baseline_hosts: [types.ALLOWED_HOSTS_MAX]types.HostRule = undefined;
    for (meta.allowed_hosts, 0..) |owned, idx| {
        baseline_hosts[idx] = owned.as_rule();
    }

    return evaluate_live_baseline(
        db,
        gpa,
        parent_lookup,
        .{
            .allowed_hosts = baseline_hosts[0..meta.allowed_hosts.len],
            .allowed_placements = meta.allowed_placements,
            .revoked_at_ms = meta.revoked_at_ms,
        },
        run_id,
        credential_id,
        now_ms,
    );
}

/// Evaluates the live effective grant for `(run_id, credential_id)` against an explicit
/// `VaultBaseline`. Never caches grant state across calls and always fails closed on DB,
/// lineage, JSON, or allocation errors.
pub fn evaluate_live_baseline(
    db: sqlite.Db,
    gpa: Allocator,
    parent_lookup: ParentLookup,
    baseline: VaultBaseline,
    run_id: []const u8,
    credential_id: []const u8,
    now_ms: i64,
) EvaluateResult {
    validate_principal_id(run_id) catch return .{ .deny = .deny_no_grant };
    types.validate_credential_id(credential_id) catch return .{ .deny = .deny_no_grant };
    if (now_ms < 0) return .{ .deny = .deny_expired };

    // Step 1: Walk lineage from leaf `run_id` up to root `"sup:<session>"`.
    var chain: [types.CHAIN_MAX][]u8 = undefined;
    var depth: usize = 0;
    defer {
        for (chain[0..depth]) |hop| gpa.free(hop);
    }

    var current_owned = gpa.dupe(u8, run_id) catch return .{ .deny = .deny_no_grant };
    var current_transferred = false;
    defer if (!current_transferred) gpa.free(current_owned);

    while (true) {
        if (depth >= types.CHAIN_MAX) {
            return .{ .deny = .deny_chain_depth };
        }
        // Cycle detection: reject if `current_owned` already appeared in the walked suffix.
        for (chain[0..depth]) |seen| {
            if (std.mem.eql(u8, seen, current_owned)) {
                return .{ .deny = .deny_chain_depth };
            }
        }

        chain[depth] = current_owned;
        depth += 1;
        current_transferred = true;

        const hop = chain[depth - 1];
        if (parent_lookup.is_root(hop)) break;

        switch (parent_lookup.resolve_parent(gpa, hop)) {
            .parent => |next_parent| {
                if (next_parent.len == 0) {
                    gpa.free(next_parent);
                    return .{ .deny = .deny_chain_depth };
                }
                current_owned = next_parent;
                current_transferred = false;
            },
            .none => return .{ .deny = .deny_chain_depth },
            .err => return .{ .deny = .deny_no_grant },
        }
    }

    // Reverse `chain[0..depth]` in place so index 0 is root `u_0` and `depth - 1` is leaf `u_k`.
    std.mem.reverse([]u8, chain[0..depth]);

    // Step 2: Start from vault baseline.
    if (baseline.revoked_at_ms != 0) {
        return .{ .deny = .deny_revoked };
    }
    if (baseline.allowed_hosts.len == 0) {
        return .{ .deny = .deny_host_not_allowed };
    }
    validate_grant_hosts(baseline.allowed_hosts) catch {
        return .{ .deny = .deny_host_not_allowed };
    };
    if (baseline.allowed_placements.count() == 0) {
        return .{ .deny = .deny_placement_not_allowed };
    }

    var eff_hosts = clone_host_rules(gpa, baseline.allowed_hosts) catch {
        return .{ .deny = .deny_no_grant };
    };
    var eff_hosts_owned = true;
    defer if (eff_hosts_owned) free_owned_hosts(gpa, eff_hosts);

    var eff_placements = baseline.allowed_placements;
    var eff_expires_ms: i64 = 0;

    // Step 3: Intersect every hop `u_0 .. u_k` live from SQLite.
    for (chain[0..depth], 0..) |hop, hop_idx| {
        var grant = (get_grant(db, gpa, hop, credential_id) catch {
            // Any SQLite error, corrupt JSON, or unknown placement tag fails closed.
            return .{ .deny = .deny_no_grant };
        }) orelse {
            return .{ .deny = .deny_no_grant };
        };
        defer grant.deinit(gpa);

        const expected_granted_by = if (hop_idx == 0) ROOT_GRANTED_BY else chain[hop_idx - 1];
        if (!std.mem.eql(u8, grant.granted_by, expected_granted_by)) {
            return .{ .deny = .deny_no_grant };
        }

        if (grant.revoked_at_ms != 0) {
            return .{ .deny = .deny_revoked };
        }
        if (grant.expires_at_ms != 0 and now_ms >= grant.expires_at_ms) {
            return .{ .deny = .deny_expired };
        }

        const narrowed_hosts = intersect_owned_hosts(gpa, eff_hosts, grant.allowed_hosts) catch {
            return .{ .deny = .deny_no_grant };
        };
        free_owned_hosts(gpa, eff_hosts);
        eff_hosts = narrowed_hosts;

        if (eff_hosts.len == 0) {
            return .{ .deny = .deny_host_not_allowed };
        }

        eff_placements = eff_placements.intersectWith(grant.allowed_placements);
        if (eff_placements.count() == 0) {
            return .{ .deny = .deny_placement_not_allowed };
        }

        eff_expires_ms = min_nonzero(eff_expires_ms, grant.expires_at_ms);
    }

    // Step 4: Construct `EffectiveGrant` with ready-to-use `GrantScope` host views.
    const cred_copy = gpa.dupe(u8, credential_id) catch return .{ .deny = .deny_no_grant };

    const host_views = gpa.alloc(types.HostRule, eff_hosts.len) catch {
        gpa.free(cred_copy);
        return .{ .deny = .deny_no_grant };
    };
    for (eff_hosts, 0..) |owned, idx| {
        host_views[idx] = owned.as_rule();
    }

    eff_hosts_owned = false;
    return .{
        .allow = .{
            .credential_id = cred_copy,
            .allowed_hosts = eff_hosts,
            .host_rules = host_views,
            .allowed_placements = eff_placements,
            .expires_at_ms = eff_expires_ms,
            .chain_depth = @intCast(depth),
        },
    };
}

fn min_nonzero(a: i64, b: i64) i64 {
    if (a == 0) return b;
    if (b == 0) return a;
    return @min(a, b);
}

fn validate_principal_id(principal_id: []const u8) GrantError!void {
    if (principal_id.len == 0 or principal_id.len > PRINCIPAL_ID_BYTES_MAX) {
        return error.InvalidPrincipalId;
    }
    for (principal_id) |byte| {
        if (byte < 0x21 or byte > 0x7e) return error.InvalidPrincipalId;
    }
}

fn validate_grant_hosts(rules: []const types.HostRule) GrantError!void {
    try types.validate_host_rules(rules);
    for (rules, 0..) |rule, idx| {
        for (rules[0..idx]) |prev| {
            if (prev.port == rule.port and std.ascii.eqlIgnoreCase(prev.host, rule.host)) {
                return error.DuplicateHostRule;
            }
        }
    }
}

fn enforce_grants_per_run_limit(db: sqlite.Db, principal_id: []const u8) GrantError!void {
    var stmt = try db.prepare("SELECT COUNT(*) FROM credential_grant WHERE principal_id = ?1");
    defer stmt.finalize();
    try stmt.bind_text(1, principal_id);
    if (try stmt.step()) {
        const count = stmt.column_int(0);
        if (count >= types.GRANTS_PER_RUN_MAX) return error.TooManyGrants;
    }
}

fn insert_grant_row(
    db: sqlite.Db,
    gpa: Allocator,
    principal_id: []const u8,
    credential_id: []const u8,
    allowed_hosts: []const types.HostRule,
    allowed_placements: types.PlacementSet,
    expires_at_ms: i64,
    granted_by: []const u8,
    now_ms: i64,
) GrantError!i64 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const scratch = arena.allocator();

    const hosts_json = try encode_hosts_json(scratch, allowed_hosts);
    const placements_json = try encode_placements_json(scratch, allowed_placements);

    var stmt = try db.prepare(
        \\INSERT INTO credential_grant (
        \\    principal_id, credential_id, allowed_hosts_json, allowed_placements_json,
        \\    expires_at_ms, revoked_at_ms, granted_by, created_at_ms
        \\) VALUES (?1, ?2, ?3, ?4, ?5, 0, ?6, ?7)
    );
    defer stmt.finalize();
    try stmt.bind_text(1, principal_id);
    try stmt.bind_text(2, credential_id);
    try stmt.bind_text(3, hosts_json);
    try stmt.bind_text(4, placements_json);
    try stmt.bind_int(5, expires_at_ms);
    try stmt.bind_text(6, granted_by);
    try stmt.bind_int(7, now_ms);

    _ = stmt.step() catch |err| switch (err) {
        error.Constraint => return error.GrantAlreadyExists,
        else => return err,
    };
    return db.last_insert_rowid();
}

fn encode_hosts_json(scratch: Allocator, rules: []const types.HostRule) Allocator.Error![]u8 {
    const wire = try scratch.alloc(WireHostRule, rules.len);
    for (rules, 0..) |rule, idx| {
        wire[idx] = .{
            .host = rule.host,
            .port = rule.port,
            .allow_http = rule.allow_http,
        };
    }
    return std.json.Stringify.valueAlloc(scratch, wire, .{});
}

fn encode_placements_json(scratch: Allocator, set: types.PlacementSet) Allocator.Error![]u8 {
    var tags: [PLACEMENT_COUNT_MAX][]const u8 = undefined;
    var count: usize = 0;
    for (std.enums.values(types.FillPlacement)) |tag| {
        if (set.contains(tag)) {
            tags[count] = @tagName(tag);
            count += 1;
        }
    }
    return std.json.Stringify.valueAlloc(scratch, tags[0..count], .{});
}

fn decode_hosts_json(gpa: Allocator, raw: []const u8) GrantError![]store.OwnedHostRule {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const scratch = arena.allocator();

    const wire = std.json.parseFromSliceLeaky([]const WireHostRule, scratch, raw, .{
        .ignore_unknown_fields = false,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.GrantCorrupt,
    };

    if (wire.len > types.ALLOWED_HOSTS_MAX) return error.GrantCorrupt;

    const hosts = try gpa.alloc(store.OwnedHostRule, wire.len);
    var built: usize = 0;
    errdefer {
        for (hosts[0..built]) |*rule| rule.deinit(gpa);
        gpa.free(hosts);
    }

    for (wire) |item| {
        const rule: types.HostRule = .{
            .host = item.host,
            .port = item.port,
            .allow_http = item.allow_http,
        };
        types.validate_host_rule(rule) catch return error.GrantCorrupt;
        if (find_owned_host(hosts[0..built], rule.host, rule.port) != null) {
            return error.GrantCorrupt;
        }
        hosts[built] = .{
            .host = try gpa.dupe(u8, rule.host),
            .port = rule.port,
            .allow_http = rule.allow_http,
        };
        built += 1;
    }
    return hosts;
}

fn decode_placements_json(gpa: Allocator, raw: []const u8) GrantError!types.PlacementSet {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const scratch = arena.allocator();

    const wire = std.json.parseFromSliceLeaky([]const []const u8, scratch, raw, .{
        .ignore_unknown_fields = false,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.GrantCorrupt,
    };

    if (wire.len > PLACEMENT_COUNT_MAX) return error.GrantCorrupt;

    var set: types.PlacementSet = .empty;
    for (wire) |raw_tag| {
        const place = try types.parse_fill_placement(raw_tag);
        set.insert(place);
    }
    return set;
}

fn find_owned_host(
    hosts: []const store.OwnedHostRule,
    host: []const u8,
    port: u16,
) ?store.OwnedHostRule {
    for (hosts) |rule| {
        if (rule.port == port and std.ascii.eqlIgnoreCase(rule.host, host)) {
            return rule;
        }
    }
    return null;
}

fn clone_host_rules(
    gpa: Allocator,
    rules: []const types.HostRule,
) Allocator.Error![]store.OwnedHostRule {
    const out = try gpa.alloc(store.OwnedHostRule, rules.len);
    var built: usize = 0;
    errdefer {
        for (out[0..built]) |*rule| rule.deinit(gpa);
        gpa.free(out);
    }
    for (rules) |rule| {
        out[built] = .{
            .host = try gpa.dupe(u8, rule.host),
            .port = rule.port,
            .allow_http = rule.allow_http,
        };
        built += 1;
    }
    return out;
}

fn intersect_owned_hosts(
    gpa: Allocator,
    a: []const store.OwnedHostRule,
    b: []const store.OwnedHostRule,
) Allocator.Error![]store.OwnedHostRule {
    const max_len = @min(a.len, b.len);
    if (max_len == 0) return &.{};

    var out = try gpa.alloc(store.OwnedHostRule, max_len);
    var count: usize = 0;
    errdefer {
        for (out[0..count]) |*rule| rule.deinit(gpa);
        gpa.free(out);
    }

    for (a) |ra| {
        if (find_owned_host(b, ra.host, ra.port)) |rb| {
            if (find_owned_host(out[0..count], ra.host, ra.port) != null) continue;
            out[count] = .{
                .host = try gpa.dupe(u8, ra.host),
                .port = ra.port,
                .allow_http = ra.allow_http and rb.allow_http,
            };
            count += 1;
        }
    }

    if (count == 0) {
        gpa.free(out);
        return &.{};
    }
    if (count < out.len) {
        out = try gpa.realloc(out, count);
    }
    return out;
}

fn find_meta(
    meta_list: []const store.CredentialMeta,
    credential_id: []const u8,
) ?*const store.CredentialMeta {
    for (meta_list) |*meta| {
        if (std.mem.eql(u8, meta.credential_id, credential_id)) return meta;
    }
    return null;
}

fn free_owned_hosts(gpa: Allocator, hosts: []store.OwnedHostRule) void {
    for (hosts) |*rule| rule.deinit(gpa);
    if (hosts.len > 0) gpa.free(hosts);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;
const handles = @import("handles.zig");
const egress = @import("egress.zig");

const Edge = struct {
    child: []const u8,
    parent: []const u8,
};

const MapLookup = struct {
    edges: []const Edge,

    fn lookup(self: *MapLookup) ParentLookup {
        return .{
            .ctx = @ptrCast(self),
            .resolve_parent_fn = resolve,
        };
    }

    fn resolve(ctx: *anyopaque, gpa: Allocator, principal_id: []const u8) ParentLookupResult {
        const self: *MapLookup = @ptrCast(@alignCast(ctx));
        for (self.edges) |edge| {
            if (std.mem.eql(u8, edge.child, principal_id)) {
                const owned = gpa.dupe(u8, edge.parent) catch return .err;
                return .{ .parent = owned };
            }
        }
        return .none;
    }
};

fn open_test_db() !sqlite.Db {
    var db = try sqlite.Db.open(":memory:", .read_write_create);
    errdefer db.close();
    try init_schema(db);
    try db.exec("CREATE TABLE run (id TEXT PRIMARY KEY, parent TEXT NOT NULL)");
    return db;
}

fn insert_run_edge(db: sqlite.Db, id: []const u8, parent: []const u8) !void {
    var stmt = try db.prepare("INSERT INTO run (id, parent) VALUES (?1, ?2)");
    defer stmt.finalize();
    try stmt.bind_text(1, id);
    try stmt.bind_text(2, parent);
    _ = try stmt.step();
}

test "vault grants case 1: 4-hop intersection sup:s1 -> orch -> wf -> subagent" {
    const gpa = testing.allocator;
    var db = try open_test_db();
    defer db.close();

    try insert_run_edge(db, "yw_orch", "sup:s1");
    try insert_run_edge(db, "yw_wf", "yw_orch");
    try insert_run_edge(db, "yw_subagent", "yw_wf");

    var run_lookup: RunTableLookup = .{ .db = db };

    // Vault baseline allows api.github.com:443 (https), uploads.github.com:443 (http+https),
    // and legacy.github.com:80 (http+https), with headers_only + query + body_json.
    const baseline: VaultBaseline = .{
        .allowed_hosts = &.{
            .{ .host = "api.github.com", .port = 443, .allow_http = false },
            .{ .host = "uploads.github.com", .port = 443, .allow_http = true },
            .{ .host = "legacy.github.com", .port = 80, .allow_http = true },
        },
        .allowed_placements = types.PlacementSet.initMany(&.{ .headers_only, .query, .body_json }),
    };

    // Hop 0: root sup:s1 drops legacy.github.com, keeps api + uploads,
    // headers_only + query, TTL 10000.
    _ = try insert_root_grant(db, gpa, .{
        .principal_id = "sup:s1",
        .credential_id = "gh_token",
        .allowed_hosts = &.{
            .{ .host = "api.github.com", .port = 443, .allow_http = false },
            .{ .host = "uploads.github.com", .port = 443, .allow_http = true },
        },
        .allowed_placements = types.PlacementSet.initMany(&.{ .headers_only, .query }),
        .expires_at_ms = 10_000,
        .now_ms = 1_000,
    });

    // Hop 1: orch narrows uploads.github.com allow_http=false, TTL 8000.
    _ = try delegate_grant(db, gpa, run_lookup.lookup(), .{
        .parent_principal_id = "sup:s1",
        .child_principal_id = "yw_orch",
        .credential_id = "gh_token",
        .allowed_hosts = &.{
            .{ .host = "api.github.com", .port = 443, .allow_http = false },
            .{ .host = "uploads.github.com", .port = 443, .allow_http = false },
        },
        .allowed_placements = types.PlacementSet.initMany(&.{ .headers_only, .query }),
        .expires_at_ms = 8_000,
        .now_ms = 1_100,
    });

    // Hop 2: wf narrows placements to headers_only only, TTL 6000.
    _ = try delegate_grant(db, gpa, run_lookup.lookup(), .{
        .parent_principal_id = "yw_orch",
        .child_principal_id = "yw_wf",
        .credential_id = "gh_token",
        .allowed_hosts = &.{
            .{ .host = "api.github.com", .port = 443, .allow_http = false },
            .{ .host = "uploads.github.com", .port = 443, .allow_http = false },
        },
        .allowed_placements = types.PlacementSet.initOne(.headers_only),
        .expires_at_ms = 6_000,
        .now_ms = 1_200,
    });

    // Hop 3: subagent keeps only uploads.github.com (allow_http=false), headers_only, TTL 5000.
    _ = try delegate_grant(db, gpa, run_lookup.lookup(), .{
        .parent_principal_id = "yw_wf",
        .child_principal_id = "yw_subagent",
        .credential_id = "gh_token",
        .allowed_hosts = &.{
            .{ .host = "uploads.github.com", .port = 443, .allow_http = false },
        },
        .allowed_placements = types.PlacementSet.initOne(.headers_only),
        .expires_at_ms = 5_000,
        .now_ms = 1_300,
    });

    var res = evaluate_live_baseline(
        db,
        gpa,
        run_lookup.lookup(),
        baseline,
        "yw_subagent",
        "gh_token",
        2_000,
    );
    defer res.deinit(gpa);

    switch (res) {
        .allow => |eff| {
            try testing.expectEqual(@as(u32, 4), eff.chain_depth);
            try testing.expectEqual(@as(i64, 5_000), eff.expires_at_ms);
            try testing.expectEqual(@as(usize, 1), eff.host_rules.len);
            try testing.expectEqualStrings("uploads.github.com", eff.host_rules[0].host);
            try testing.expectEqual(@as(u16, 443), eff.host_rules[0].port);
            try testing.expect(!eff.host_rules[0].allow_http);
            try testing.expect(eff.allowed_placements.contains(.headers_only));
            try testing.expect(!eff.allowed_placements.contains(.query));
            try testing.expect(!eff.allowed_placements.contains(.body_json));
        },
        .deny => |d| {
            std.debug.print("unexpected deny: {s}\n", .{@tagName(d)});
            return error.TestUnexpectedResult;
        },
    }

    // If vault baseline narrows out uploads.github.com, subagent fails closed.
    const narrow_baseline: VaultBaseline = .{
        .allowed_hosts = &.{
            .{ .host = "api.github.com", .port = 443, .allow_http = false },
        },
        .allowed_placements = types.PlacementSet.initOne(.headers_only),
    };
    var denied_host = evaluate_live_baseline(
        db,
        gpa,
        run_lookup.lookup(),
        narrow_baseline,
        "yw_subagent",
        "gh_token",
        2_000,
    );
    defer denied_host.deinit(gpa);
    try testing.expectEqual(EvaluateResult{ .deny = .deny_host_not_allowed }, denied_host);

    // If vault baseline only allows .query while subagent chain requires .headers_only,
    // fail closed.
    const query_only_baseline: VaultBaseline = .{
        .allowed_hosts = &.{
            .{ .host = "uploads.github.com", .port = 443, .allow_http = false },
        },
        .allowed_placements = types.PlacementSet.initOne(.query),
    };
    var denied_place = evaluate_live_baseline(
        db,
        gpa,
        run_lookup.lookup(),
        query_only_baseline,
        "yw_subagent",
        "gh_token",
        2_000,
    );
    defer denied_place.deinit(gpa);
    try testing.expectEqual(EvaluateResult{ .deny = .deny_placement_not_allowed }, denied_place);
}

test "vault grants case 2: live cascading revocation on orchestrator, root, and vault baseline" {
    const gpa = testing.allocator;
    var db = try open_test_db();
    defer db.close();

    var map: MapLookup = .{
        .edges = &.{
            .{ .child = "yw_orch", .parent = "sup:s1" },
            .{ .child = "yw_wf", .parent = "yw_orch" },
            .{ .child = "yw_subagent", .parent = "yw_wf" },
        },
    };

    const hosts: []const types.HostRule = &.{
        .{ .host = "api.example.com", .port = 443, .allow_http = false },
    };
    const baseline: VaultBaseline = .{
        .allowed_hosts = hosts,
        .allowed_placements = types.PlacementSet.initOne(.headers_only),
    };

    _ = try insert_root_grant(db, gpa, .{
        .principal_id = "sup:s1",
        .credential_id = "cred_a",
        .allowed_hosts = hosts,
        .now_ms = 100,
    });
    _ = try delegate_grant(db, gpa, map.lookup(), .{
        .parent_principal_id = "sup:s1",
        .child_principal_id = "yw_orch",
        .credential_id = "cred_a",
        .allowed_hosts = hosts,
        .now_ms = 110,
    });
    _ = try delegate_grant(db, gpa, map.lookup(), .{
        .parent_principal_id = "yw_orch",
        .child_principal_id = "yw_wf",
        .credential_id = "cred_a",
        .allowed_hosts = hosts,
        .now_ms = 120,
    });
    _ = try delegate_grant(db, gpa, map.lookup(), .{
        .parent_principal_id = "yw_wf",
        .child_principal_id = "yw_subagent",
        .credential_id = "cred_a",
        .allowed_hosts = hosts,
        .now_ms = 130,
    });

    // Initially allowed.
    {
        var ok = evaluate_live_baseline(
            db,
            gpa,
            map.lookup(),
            baseline,
            "yw_subagent",
            "cred_a",
            200,
        );
        defer ok.deinit(gpa);
        try testing.expect(ok == .allow);
    }

    // Revoke orchestrator: leaf subagent is immediately denied on the very next call.
    try testing.expect(try revoke_grant(db, "yw_orch", "cred_a", 250));
    // Re-revoking returns false (already revoked).
    try testing.expect(!try revoke_grant(db, "yw_orch", "cred_a", 260));
    // Inserting a duplicate active row after revocation fails with GrantAlreadyExists.
    try testing.expectError(error.GrantAlreadyExists, delegate_grant(db, gpa, map.lookup(), .{
        .parent_principal_id = "sup:s1",
        .child_principal_id = "yw_orch",
        .credential_id = "cred_a",
        .allowed_hosts = hosts,
        .now_ms = 270,
    }));

    var after_orch_revoke = evaluate_live_baseline(
        db,
        gpa,
        map.lookup(),
        baseline,
        "yw_subagent",
        "cred_a",
        300,
    );
    defer after_orch_revoke.deinit(gpa);
    try testing.expectEqual(EvaluateResult{ .deny = .deny_revoked }, after_orch_revoke);

    // Separate credential: test revoking root session grant.
    _ = try insert_root_grant(db, gpa, .{
        .principal_id = "sup:s1",
        .credential_id = "cred_b",
        .allowed_hosts = hosts,
        .now_ms = 100,
    });
    _ = try delegate_grant(db, gpa, map.lookup(), .{
        .parent_principal_id = "sup:s1",
        .child_principal_id = "yw_orch",
        .credential_id = "cred_b",
        .allowed_hosts = hosts,
        .now_ms = 110,
    });
    try testing.expect(try revoke_grant(db, "sup:s1", "cred_b", 350));
    var after_root_revoke = evaluate_live_baseline(
        db,
        gpa,
        map.lookup(),
        baseline,
        "yw_orch",
        "cred_b",
        400,
    );
    defer after_root_revoke.deinit(gpa);
    try testing.expectEqual(EvaluateResult{ .deny = .deny_revoked }, after_root_revoke);

    // Revoked vault credential fails closed even when all SQLite grant rows are active.
    _ = try insert_root_grant(db, gpa, .{
        .principal_id = "sup:s1",
        .credential_id = "cred_c",
        .allowed_hosts = hosts,
        .now_ms = 100,
    });
    const revoked_baseline: VaultBaseline = .{
        .allowed_hosts = hosts,
        .allowed_placements = types.PlacementSet.initOne(.headers_only),
        .revoked_at_ms = 150,
    };
    var after_vault_revoke = evaluate_live_baseline(
        db,
        gpa,
        map.lookup(),
        revoked_baseline,
        "sup:s1",
        "cred_c",
        200,
    );
    defer after_vault_revoke.deinit(gpa);
    try testing.expectEqual(EvaluateResult{ .deny = .deny_revoked }, after_vault_revoke);
}

test "vault grants case 3: live expiry of ancestor denies leaf even if leaf TTL is later" {
    const gpa = testing.allocator;
    var db = try open_test_db();
    defer db.close();

    var map: MapLookup = .{
        .edges = &.{
            .{ .child = "yw_orch", .parent = "sup:s1" },
            .{ .child = "yw_subagent", .parent = "yw_orch" },
        },
    };
    const hosts: []const types.HostRule = &.{
        .{ .host = "api.example.com", .port = 443, .allow_http = false },
    };
    const baseline: VaultBaseline = .{
        .allowed_hosts = hosts,
        .allowed_placements = types.PlacementSet.initOne(.headers_only),
    };

    _ = try insert_root_grant(db, gpa, .{
        .principal_id = "sup:s1",
        .credential_id = "cred_ttl",
        .allowed_hosts = hosts,
        .expires_at_ms = 5_000,
        .now_ms = 1_000,
    });
    _ = try delegate_grant(db, gpa, map.lookup(), .{
        .parent_principal_id = "sup:s1",
        .child_principal_id = "yw_orch",
        .credential_id = "cred_ttl",
        .allowed_hosts = hosts,
        .expires_at_ms = 3_000,
        .now_ms = 1_100,
    });
    _ = try delegate_grant(db, gpa, map.lookup(), .{
        .parent_principal_id = "yw_orch",
        .child_principal_id = "yw_subagent",
        .credential_id = "cred_ttl",
        .allowed_hosts = hosts,
        .expires_at_ms = 3_000,
        .now_ms = 1_200,
    });

    // Simulate ancestor TTL shortened in DB (2500 while leaf is 3000).
    try db.exec("UPDATE credential_grant SET expires_at_ms = 2500 WHERE principal_id = 'yw_orch'");

    // Before ancestor expiry: allowed, effective expiry narrowed to 2500.
    {
        var ok = evaluate_live_baseline(
            db,
            gpa,
            map.lookup(),
            baseline,
            "yw_subagent",
            "cred_ttl",
            2_499,
        );
        defer ok.deinit(gpa);
        try testing.expect(ok == .allow);
        try testing.expectEqual(@as(i64, 2_500), ok.allow.expires_at_ms);
    }

    // At ancestor expiry (2500 < leaf's 3000): immediately denied with deny_expired.
    var expired = evaluate_live_baseline(
        db,
        gpa,
        map.lookup(),
        baseline,
        "yw_subagent",
        "cred_ttl",
        2_500,
    );
    defer expired.deinit(gpa);
    try testing.expectEqual(EvaluateResult{ .deny = .deny_expired }, expired);
}

test "vault grants case 4: chain integrity (missing parent, cycles, depth > CHAIN_MAX)" {
    const gpa = testing.allocator;
    var db = try open_test_db();
    defer db.close();

    const hosts: []const types.HostRule = &.{
        .{ .host = "api.example.com", .port = 443, .allow_http = false },
    };
    const baseline: VaultBaseline = .{
        .allowed_hosts = hosts,
        .allowed_placements = types.PlacementSet.initOne(.headers_only),
    };

    // 4a. Missing parent before reaching sup: root.
    var missing_map: MapLookup = .{
        .edges = &.{
            .{ .child = "yw_leaf", .parent = "yw_orphan" },
        },
    };
    var missing_res = evaluate_live_baseline(
        db,
        gpa,
        missing_map.lookup(),
        baseline,
        "yw_leaf",
        "c1",
        100,
    );
    defer missing_res.deinit(gpa);
    try testing.expectEqual(EvaluateResult{ .deny = .deny_chain_depth }, missing_res);

    // 4b. 2-node cycle: a -> b -> a.
    var cycle_map: MapLookup = .{
        .edges = &.{
            .{ .child = "yw_a", .parent = "yw_b" },
            .{ .child = "yw_b", .parent = "yw_a" },
        },
    };
    var cycle_res = evaluate_live_baseline(
        db,
        gpa,
        cycle_map.lookup(),
        baseline,
        "yw_a",
        "c1",
        100,
    );
    defer cycle_res.deinit(gpa);
    try testing.expectEqual(EvaluateResult{ .deny = .deny_chain_depth }, cycle_res);

    // 4c. Self-cycle: a -> a.
    var self_cycle_map: MapLookup = .{
        .edges = &.{
            .{ .child = "yw_self", .parent = "yw_self" },
        },
    };
    var self_cycle_res = evaluate_live_baseline(
        db,
        gpa,
        self_cycle_map.lookup(),
        baseline,
        "yw_self",
        "c1",
        100,
    );
    defer self_cycle_res.deinit(gpa);
    try testing.expectEqual(EvaluateResult{ .deny = .deny_chain_depth }, self_cycle_res);

    // 4d. Depth == CHAIN_MAX (8 hops: sup:s1 -> r1 -> r2 -> r3 -> r4 -> r5 -> r6 -> r7) succeeds,
    //     while depth == CHAIN_MAX + 1 (9 hops: -> r8) fails closed with deny_chain_depth.
    const chain_names = [_][]const u8{ "sup:s1", "r1", "r2", "r3", "r4", "r5", "r6", "r7", "r8" };
    try testing.expectEqual(@as(usize, types.CHAIN_MAX + 1), chain_names.len);

    _ = try insert_root_grant(db, gpa, .{
        .principal_id = chain_names[0],
        .credential_id = "c_depth",
        .allowed_hosts = hosts,
        .now_ms = 100,
    });
    var run_lookup: RunTableLookup = .{ .db = db };
    for (1..chain_names.len) |idx| {
        try insert_run_edge(db, chain_names[idx], chain_names[idx - 1]);
        _ = try delegate_grant(db, gpa, run_lookup.lookup(), .{
            .parent_principal_id = chain_names[idx - 1],
            .child_principal_id = chain_names[idx],
            .credential_id = "c_depth",
            .allowed_hosts = hosts,
            .now_ms = 100 + @as(i64, @intCast(idx)),
        });
    }
    // 8 hops (r7) is allowed.
    var depth8 = evaluate_live_baseline(
        db,
        gpa,
        run_lookup.lookup(),
        baseline,
        "r7",
        "c_depth",
        200,
    );
    defer depth8.deinit(gpa);
    try testing.expect(depth8 == .allow);
    try testing.expectEqual(@as(u32, types.CHAIN_MAX), depth8.allow.chain_depth);

    // 9 hops (r8) exceeds CHAIN_MAX and is denied.
    var depth9 = evaluate_live_baseline(
        db,
        gpa,
        run_lookup.lookup(),
        baseline,
        "r8",
        "c_depth",
        200,
    );
    defer depth9.deinit(gpa);
    try testing.expectEqual(EvaluateResult{ .deny = .deny_chain_depth }, depth9);
}

test "vault grants case 5: delegate_grant rejects all escalation attempts and enforces bounds" {
    const gpa = testing.allocator;
    var db = try open_test_db();
    defer db.close();

    var map: MapLookup = .{
        .edges = &.{
            .{ .child = "yw_1", .parent = "sup:s1" },
        },
    };

    _ = try insert_root_grant(db, gpa, .{
        .principal_id = "sup:s1",
        .credential_id = "c1",
        .allowed_hosts = &.{
            .{ .host = "api.example.com", .port = 443, .allow_http = false },
        },
        .allowed_placements = types.PlacementSet.initOne(.headers_only),
        .expires_at_ms = 5_000,
        .now_ms = 1_000,
    });

    // 5a. Adding a host absent from parent -> GrantEscalation.
    try testing.expectError(error.GrantEscalation, delegate_grant(db, gpa, map.lookup(), .{
        .parent_principal_id = "sup:s1",
        .child_principal_id = "yw_1",
        .credential_id = "c1",
        .allowed_hosts = &.{
            .{ .host = "api.example.com", .port = 443, .allow_http = false },
            .{ .host = "evil.example.com", .port = 443, .allow_http = false },
        },
        .expires_at_ms = 4_000,
        .now_ms = 1_100,
    }));

    // 5b. Changing port on same host -> GrantEscalation.
    try testing.expectError(error.GrantEscalation, delegate_grant(db, gpa, map.lookup(), .{
        .parent_principal_id = "sup:s1",
        .child_principal_id = "yw_1",
        .credential_id = "c1",
        .allowed_hosts = &.{
            .{ .host = "api.example.com", .port = 8443, .allow_http = false },
        },
        .expires_at_ms = 4_000,
        .now_ms = 1_100,
    }));

    // 5c. Upgrading allow_http from false to true -> GrantEscalation.
    try testing.expectError(error.GrantEscalation, delegate_grant(db, gpa, map.lookup(), .{
        .parent_principal_id = "sup:s1",
        .child_principal_id = "yw_1",
        .credential_id = "c1",
        .allowed_hosts = &.{
            .{ .host = "api.example.com", .port = 443, .allow_http = true },
        },
        .expires_at_ms = 4_000,
        .now_ms = 1_100,
    }));

    // 5d. Upgrading .headers_only to .query or .body_json -> GrantEscalation.
    try testing.expectError(error.GrantEscalation, delegate_grant(db, gpa, map.lookup(), .{
        .parent_principal_id = "sup:s1",
        .child_principal_id = "yw_1",
        .credential_id = "c1",
        .allowed_hosts = &.{
            .{ .host = "api.example.com", .port = 443, .allow_http = false },
        },
        .allowed_placements = types.PlacementSet.initMany(&.{ .headers_only, .query }),
        .expires_at_ms = 4_000,
        .now_ms = 1_100,
    }));
    try testing.expectError(error.GrantEscalation, delegate_grant(db, gpa, map.lookup(), .{
        .parent_principal_id = "sup:s1",
        .child_principal_id = "yw_1",
        .credential_id = "c1",
        .allowed_hosts = &.{
            .{ .host = "api.example.com", .port = 443, .allow_http = false },
        },
        .allowed_placements = types.PlacementSet.initOne(.body_json),
        .expires_at_ms = 4_000,
        .now_ms = 1_100,
    }));

    // 5e. Extending TTL beyond parent or clearing TTL to 0 -> GrantEscalation.
    try testing.expectError(error.GrantEscalation, delegate_grant(db, gpa, map.lookup(), .{
        .parent_principal_id = "sup:s1",
        .child_principal_id = "yw_1",
        .credential_id = "c1",
        .allowed_hosts = &.{
            .{ .host = "api.example.com", .port = 443, .allow_http = false },
        },
        .expires_at_ms = 5_001,
        .now_ms = 1_100,
    }));
    try testing.expectError(error.GrantEscalation, delegate_grant(db, gpa, map.lookup(), .{
        .parent_principal_id = "sup:s1",
        .child_principal_id = "yw_1",
        .credential_id = "c1",
        .allowed_hosts = &.{
            .{ .host = "api.example.com", .port = 443, .allow_http = false },
        },
        .expires_at_ms = 0,
        .now_ms = 1_100,
    }));

    // 5f. Delegating from an expired parent -> ParentGrantInactive.
    try testing.expectError(error.ParentGrantInactive, delegate_grant(db, gpa, map.lookup(), .{
        .parent_principal_id = "sup:s1",
        .child_principal_id = "yw_1",
        .credential_id = "c1",
        .allowed_hosts = &.{
            .{ .host = "api.example.com", .port = 443, .allow_http = false },
        },
        .expires_at_ms = 5_000,
        .now_ms = 5_000,
    }));

    // 5g. Delegating from a revoked parent -> ParentGrantInactive.
    try testing.expect(try revoke_grant(db, "sup:s1", "c1", 2_000));
    try testing.expectError(error.ParentGrantInactive, delegate_grant(db, gpa, map.lookup(), .{
        .parent_principal_id = "sup:s1",
        .child_principal_id = "yw_1",
        .credential_id = "c1",
        .allowed_hosts = &.{
            .{ .host = "api.example.com", .port = 443, .allow_http = false },
        },
        .expires_at_ms = 4_000,
        .now_ms = 2_100,
    }));

    // 5h. Enforces ALLOWED_HOSTS_MAX.
    var too_many_hosts: [types.ALLOWED_HOSTS_MAX + 1]types.HostRule = undefined;
    var host_names: [types.ALLOWED_HOSTS_MAX + 1][24]u8 = undefined;
    for (0..too_many_hosts.len) |idx| {
        const name = std.fmt.bufPrint(
            &host_names[idx],
            "h{d}.example.com",
            .{idx},
        ) catch unreachable;
        too_many_hosts[idx] = .{ .host = name, .port = 443, .allow_http = false };
    }
    try testing.expectError(error.TooManyAllowedHosts, insert_root_grant(db, gpa, .{
        .principal_id = "sup:s2",
        .credential_id = "c_many_hosts",
        .allowed_hosts = &too_many_hosts,
        .now_ms = 100,
    }));

    // 5i. Enforces GRANTS_PER_RUN_MAX.
    var cred_buf: [32]u8 = undefined;
    const single_host: []const types.HostRule = &.{
        .{ .host = "api.example.com", .port = 443, .allow_http = false },
    };
    for (0..types.GRANTS_PER_RUN_MAX) |idx| {
        const cid = std.fmt.bufPrint(&cred_buf, "cred_{d}", .{idx}) catch unreachable;
        _ = try insert_root_grant(db, gpa, .{
            .principal_id = "sup:s_limit",
            .credential_id = cid,
            .allowed_hosts = single_host,
            .now_ms = 100,
        });
    }
    try testing.expectError(error.TooManyGrants, insert_root_grant(db, gpa, .{
        .principal_id = "sup:s_limit",
        .credential_id = "cred_overflow",
        .allowed_hosts = single_host,
        .now_ms = 100,
    }));
}

test "vault grants case 6: corrupted DB JSON or unknown placement enum fails closed" {
    const gpa = testing.allocator;
    var db = try open_test_db();
    defer db.close();

    var map: MapLookup = .{ .edges = &.{} };
    const baseline: VaultBaseline = .{
        .allowed_hosts = &.{
            .{ .host = "api.example.com", .port = 443, .allow_http = false },
        },
        .allowed_placements = types.PlacementSet.initOne(.headers_only),
    };

    // 6a. Malformed allowed_hosts_json.
    try db.exec(
        \\INSERT INTO credential_grant (
        \\    principal_id, credential_id, allowed_hosts_json, allowed_placements_json,
        \\    expires_at_ms, revoked_at_ms, granted_by, created_at_ms
        \\) VALUES ('sup:s1', 'bad_hosts', '{not-an-array', '["headers_only"]', 0, 0, 'user', 100)
    );
    try testing.expectError(error.GrantCorrupt, get_grant(db, gpa, "sup:s1", "bad_hosts"));
    var r1 = evaluate_live_baseline(db, gpa, map.lookup(), baseline, "sup:s1", "bad_hosts", 200);
    defer r1.deinit(gpa);
    try testing.expectEqual(EvaluateResult{ .deny = .deny_no_grant }, r1);

    // 6b. Unknown field in allowed_hosts_json (ignore_unknown_fields = false).
    try db.exec(
        \\INSERT INTO credential_grant (
        \\    principal_id, credential_id, allowed_hosts_json, allowed_placements_json,
        \\    expires_at_ms, revoked_at_ms, granted_by, created_at_ms
        \\) VALUES (
        \\    'sup:s1', 'extra_field',
        \\    '[{"host":"api.example.com","port":443,"allow_http":false,"wildcard":true}]',
        \\    '["headers_only"]', 0, 0, 'user', 100
        \\)
    );
    try testing.expectError(error.GrantCorrupt, get_grant(db, gpa, "sup:s1", "extra_field"));
    var r2 = evaluate_live_baseline(db, gpa, map.lookup(), baseline, "sup:s1", "extra_field", 200);
    defer r2.deinit(gpa);
    try testing.expectEqual(EvaluateResult{ .deny = .deny_no_grant }, r2);

    // 6c. Unknown enum string in allowed_placements_json.
    try db.exec(
        \\INSERT INTO credential_grant (
        \\    principal_id, credential_id, allowed_hosts_json, allowed_placements_json,
        \\    expires_at_ms, revoked_at_ms, granted_by, created_at_ms
        \\) VALUES (
        \\    'sup:s1', 'bad_place',
        \\    '[{"host":"api.example.com","port":443,"allow_http":false}]',
        \\    '["headers_only","cookie_jar"]', 0, 0, 'user', 100
        \\)
    );
    try testing.expectError(error.UnknownEnumValue, get_grant(db, gpa, "sup:s1", "bad_place"));
    var r3 = evaluate_live_baseline(db, gpa, map.lookup(), baseline, "sup:s1", "bad_place", 200);
    defer r3.deinit(gpa);
    try testing.expectEqual(EvaluateResult{ .deny = .deny_no_grant }, r3);

    // 6d. Text-corrupted revoked_at_ms must fail closed (never coerce to 0 = active).
    try db.exec(
        \\INSERT INTO credential_grant (
        \\    principal_id, credential_id, allowed_hosts_json, allowed_placements_json,
        \\    expires_at_ms, revoked_at_ms, granted_by, created_at_ms
        \\) VALUES (
        \\    'sup:s1', 'bad_revoked_type',
        \\    '[{"host":"api.example.com","port":443,"allow_http":false}]',
        \\    '["headers_only"]', 0, 'revoked', 'user', 100
        \\)
    );
    try testing.expectError(error.GrantCorrupt, get_grant(db, gpa, "sup:s1", "bad_revoked_type"));
    var r4 = evaluate_live_baseline(
        db,
        gpa,
        map.lookup(),
        baseline,
        "sup:s1",
        "bad_revoked_type",
        200,
    );
    defer r4.deinit(gpa);
    try testing.expectEqual(EvaluateResult{ .deny = .deny_no_grant }, r4);

    // 6e. Text-corrupted expires_at_ms must fail closed (never coerce to 0 = no expiry).
    try db.exec(
        \\INSERT INTO credential_grant (
        \\    principal_id, credential_id, allowed_hosts_json, allowed_placements_json,
        \\    expires_at_ms, revoked_at_ms, granted_by, created_at_ms
        \\) VALUES (
        \\    'sup:s1', 'bad_expires_type',
        \\    '[{"host":"api.example.com","port":443,"allow_http":false}]',
        \\    '["headers_only"]', 'never', 0, 'user', 100
        \\)
    );
    try testing.expectError(error.GrantCorrupt, get_grant(db, gpa, "sup:s1", "bad_expires_type"));
    var r5 = evaluate_live_baseline(
        db,
        gpa,
        map.lookup(),
        baseline,
        "sup:s1",
        "bad_expires_type",
        200,
    );
    defer r5.deinit(gpa);
    try testing.expectEqual(EvaluateResult{ .deny = .deny_no_grant }, r5);
}

test "vault grants case 7: EffectiveGrant.as_scope bridges cleanly into egress.evaluate" {
    const gpa = testing.allocator;
    var db = try open_test_db();
    defer db.close();

    try insert_run_edge(db, "yw_subagent", "sup:s1");
    var run_lookup: RunTableLookup = .{ .db = db };

    // Vault CredentialMeta allows two hosts and two placements.
    const meta_hosts = try gpa.alloc(store.OwnedHostRule, 2);
    meta_hosts[0] = .{
        .host = try gpa.dupe(u8, "api.github.com"),
        .port = 443,
        .allow_http = false,
    };
    meta_hosts[1] = .{
        .host = try gpa.dupe(u8, "uploads.github.com"),
        .port = 443,
        .allow_http = true,
    };
    var meta_list = [_]store.CredentialMeta{.{
        .credential_id = try gpa.dupe(u8, "gh_pat"),
        .purpose = .egress_secret,
        .owner_kind = .project,
        .owner_id = try gpa.dupe(u8, "proj_1"),
        .version = 1,
        .key_version = 1,
        .allowed_hosts = meta_hosts,
        .allowed_placements = types.PlacementSet.initMany(&.{ .headers_only, .query }),
        .strength = .strong,
        .revoked_at_ms = 0,
        .created_at_ms = 100,
        .updated_at_ms = 100,
    }};
    defer meta_list[0].deinit(gpa);

    _ = try insert_root_grant(db, gpa, .{
        .principal_id = "sup:s1",
        .credential_id = "gh_pat",
        .allowed_hosts = &.{
            .{ .host = "api.github.com", .port = 443, .allow_http = false },
            .{ .host = "uploads.github.com", .port = 443, .allow_http = false },
        },
        .allowed_placements = types.PlacementSet.initMany(&.{ .headers_only, .query }),
        .expires_at_ms = 9_000,
        .now_ms = 100,
    });
    _ = try delegate_grant(db, gpa, run_lookup.lookup(), .{
        .parent_principal_id = "sup:s1",
        .child_principal_id = "yw_subagent",
        .credential_id = "gh_pat",
        .allowed_hosts = &.{
            .{ .host = "api.github.com", .port = 443, .allow_http = false },
        },
        .allowed_placements = types.PlacementSet.initOne(.headers_only),
        .expires_at_ms = 5_000,
        .now_ms = 150,
    });

    var eff_res = evaluate_live(
        db,
        gpa,
        run_lookup.lookup(),
        &meta_list,
        "yw_subagent",
        "gh_pat",
        1_000,
    );
    defer eff_res.deinit(gpa);
    try testing.expect(eff_res == .allow);
    const scope = eff_res.allow.as_scope();

    var table: handles.HandleTable = .{};
    defer table.deinit(gpa);
    const handle_text = try table.mint(gpa, testing.io, .{
        .run_id = "yw_subagent",
        .credential_id = "gh_pat",
        .created_at_ms = 1_000,
        .expires_at_ms = 10_000,
    });

    const public_ips = [_]std.Io.net.IpAddress{
        .{ .ip4 = .{ .bytes = .{ 140, 82, 121, 6 }, .port = 0 } },
    };

    // Allowed host + allowed placement -> allow.
    const allowed = egress.evaluate(&table, &meta_list, .{
        .handle_text = handle_text.slice(),
        .calling_run_id = "yw_subagent",
        .target_url = "https://api.github.com/user",
        .resolved_ips = &public_ips,
        .placement = .headers_only,
        .now_ms = 2_000,
        .grant_allowed_hosts = scope.allowed_hosts,
        .grant_allowed_placements = scope.allowed_placements,
        .grant_expires_at_ms = scope.expires_at_ms,
    });
    try testing.expectEqual(types.EgressDecision.allow, allowed.decision);

    // Host allowed in vault baseline but narrowed out by subagent grant -> deny_host_not_allowed.
    const narrowed_host = egress.evaluate(&table, &meta_list, .{
        .handle_text = handle_text.slice(),
        .calling_run_id = "yw_subagent",
        .target_url = "https://uploads.github.com/releases",
        .resolved_ips = &public_ips,
        .placement = .headers_only,
        .now_ms = 2_000,
        .grant_allowed_hosts = scope.allowed_hosts,
        .grant_allowed_placements = scope.allowed_placements,
        .grant_expires_at_ms = scope.expires_at_ms,
    });
    try testing.expectEqual(types.EgressDecision.deny_host_not_allowed, narrowed_host.decision);

    // Placement allowed in baseline (.query) but narrowed out -> deny_placement_not_allowed.
    const narrowed_place = egress.evaluate(&table, &meta_list, .{
        .handle_text = handle_text.slice(),
        .calling_run_id = "yw_subagent",
        .target_url = "https://api.github.com/user",
        .resolved_ips = &public_ips,
        .placement = .query,
        .now_ms = 2_000,
        .grant_allowed_hosts = scope.allowed_hosts,
        .grant_allowed_placements = scope.allowed_placements,
        .grant_expires_at_ms = scope.expires_at_ms,
    });
    try testing.expectEqual(
        types.EgressDecision.deny_placement_not_allowed,
        narrowed_place.decision,
    );

    // Past narrowed grant expiry -> deny_expired even though handle expires at 10_000.
    const expired = egress.evaluate(&table, &meta_list, .{
        .handle_text = handle_text.slice(),
        .calling_run_id = "yw_subagent",
        .target_url = "https://api.github.com/user",
        .resolved_ips = &public_ips,
        .placement = .headers_only,
        .now_ms = 5_000,
        .grant_allowed_hosts = scope.allowed_hosts,
        .grant_allowed_placements = scope.allowed_placements,
        .grant_expires_at_ms = scope.expires_at_ms,
    });
    try testing.expectEqual(types.EgressDecision.deny_expired, expired.decision);
}

test "vault grants case 8: granted_by lineage verification and sibling delegation rejection" {
    const gpa = testing.allocator;
    var db = try open_test_db();
    defer db.close();

    try insert_run_edge(db, "yw_orch", "sup:s1");
    try insert_run_edge(db, "yw_sibling", "sup:s1");
    try insert_run_edge(db, "yw_subagent", "yw_orch");

    var run_lookup: RunTableLookup = .{ .db = db };
    const hosts: []const types.HostRule = &.{
        .{ .host = "api.example.com", .port = 443, .allow_http = false },
    };
    const baseline: VaultBaseline = .{
        .allowed_hosts = hosts,
        .allowed_placements = types.PlacementSet.initOne(.headers_only),
    };

    _ = try insert_root_grant(db, gpa, .{
        .principal_id = "sup:s1",
        .credential_id = "c_auth",
        .allowed_hosts = hosts,
        .now_ms = 100,
    });
    _ = try delegate_grant(db, gpa, run_lookup.lookup(), .{
        .parent_principal_id = "sup:s1",
        .child_principal_id = "yw_orch",
        .credential_id = "c_auth",
        .allowed_hosts = hosts,
        .now_ms = 110,
    });
    _ = try delegate_grant(db, gpa, run_lookup.lookup(), .{
        .parent_principal_id = "sup:s1",
        .child_principal_id = "yw_sibling",
        .credential_id = "c_auth",
        .allowed_hosts = hosts,
        .now_ms = 115,
    });

    // 8a. Sibling attempting to delegate to non-child yw_subagent is rejected before inserting any
    // row (cannot steal the UNIQUE(principal_id, credential_id) slot).
    try testing.expectError(error.NotDirectParent, delegate_grant(db, gpa, run_lookup.lookup(), .{
        .parent_principal_id = "yw_sibling",
        .child_principal_id = "yw_subagent",
        .credential_id = "c_auth",
        .allowed_hosts = hosts,
        .now_ms = 120,
    }));
    try testing.expect((try get_grant(db, gpa, "yw_subagent", "c_auth")) == null);

    // 8b. Delegating to an unknown run with no parent row is rejected with NotDirectParent.
    try testing.expectError(error.NotDirectParent, delegate_grant(db, gpa, run_lookup.lookup(), .{
        .parent_principal_id = "yw_orch",
        .child_principal_id = "yw_unknown",
        .credential_id = "c_auth",
        .allowed_hosts = hosts,
        .now_ms = 121,
    }));

    // 8c. Legitimate direct parent yw_orch can still delegate to yw_subagent cleanly.
    _ = try delegate_grant(db, gpa, run_lookup.lookup(), .{
        .parent_principal_id = "yw_orch",
        .child_principal_id = "yw_subagent",
        .credential_id = "c_auth",
        .allowed_hosts = hosts,
        .now_ms = 125,
    });
    {
        var ok = evaluate_live_baseline(
            db,
            gpa,
            run_lookup.lookup(),
            baseline,
            "yw_subagent",
            "c_auth",
            200,
        );
        defer ok.deinit(gpa);
        try testing.expect(ok == .allow);
    }

    // 8d. Tampering with descendant granted_by in SQLite (sibling instead of direct parent yw_orch)
    // fails closed with deny_no_grant.
    try db.exec(
        \\UPDATE credential_grant
        \\SET granted_by = 'yw_sibling'
        \\WHERE principal_id = 'yw_subagent' AND credential_id = 'c_auth'
    );
    {
        var forged_child = evaluate_live_baseline(
            db,
            gpa,
            run_lookup.lookup(),
            baseline,
            "yw_subagent",
            "c_auth",
            200,
        );
        defer forged_child.deinit(gpa);
        try testing.expectEqual(EvaluateResult{ .deny = .deny_no_grant }, forged_child);
    }

    // Restore valid descendant granted_by, then tamper with root granted_by (non-"user").
    try db.exec(
        \\UPDATE credential_grant
        \\SET granted_by = 'yw_orch'
        \\WHERE principal_id = 'yw_subagent' AND credential_id = 'c_auth'
    );
    try db.exec(
        \\UPDATE credential_grant
        \\SET granted_by = 'yw_sibling'
        \\WHERE principal_id = 'sup:s1' AND credential_id = 'c_auth'
    );
    {
        var forged_root = evaluate_live_baseline(
            db,
            gpa,
            run_lookup.lookup(),
            baseline,
            "yw_subagent",
            "c_auth",
            200,
        );
        defer forged_root.deinit(gpa);
        try testing.expectEqual(EvaluateResult{ .deny = .deny_no_grant }, forged_root);
    }
}

test "vault grants case 9: credential-wide revoke, delete and active count" {
    const gpa = testing.allocator;
    var db = try open_test_db();
    defer db.close();
    var map: MapLookup = .{ .edges = &.{.{ .child = "yw_orch", .parent = "sup:s1" }} };
    const hosts: []const types.HostRule = &.{.{ .host = "api.example.com" }};

    _ = try insert_root_grant(db, gpa, .{
        .principal_id = "sup:s1",
        .credential_id = "cred_a",
        .allowed_hosts = hosts,
        .now_ms = 100,
    });
    _ = try delegate_grant(db, gpa, map.lookup(), .{
        .parent_principal_id = "sup:s1",
        .child_principal_id = "yw_orch",
        .credential_id = "cred_a",
        .allowed_hosts = hosts,
        .now_ms = 110,
    });
    _ = try insert_root_grant(db, gpa, .{
        .principal_id = "sup:s2",
        .credential_id = "cred_a",
        .allowed_hosts = hosts,
        .expires_at_ms = 500,
        .now_ms = 120,
    });
    _ = try insert_root_grant(db, gpa, .{
        .principal_id = "sup:s1",
        .credential_id = "cred_b",
        .allowed_hosts = hosts,
        .now_ms = 130,
    });

    // The time must be positive and the credential ID valid.
    try testing.expectError(error.InvalidTimestamp, count_active_grants(db, null, 0));
    try testing.expectError(error.InvalidTimestamp, count_active_grants(db, "cred_a", -1));
    try testing.expectError(error.InvalidCredentialId, count_active_grants(db, "", 100));
    try testing.expectError(error.InvalidTimestamp, revoke_credential_grants(db, "cred_a", 0));
    try testing.expectError(error.InvalidCredentialId, revoke_credential_grants(db, "a b", 9));
    try testing.expectError(error.InvalidCredentialId, delete_credential_grants(db, ""));

    // The delegated row counts; a grant is not active at its exact expiry time.
    try testing.expectEqual(3, try count_active_grants(db, "cred_a", 499));
    try testing.expectEqual(2, try count_active_grants(db, "cred_a", 500));
    try testing.expectEqual(3, try count_active_grants(db, null, 500));
    try testing.expectEqual(0, try count_active_grants(db, "cred_none", 500));

    // Revoke marks every unrevoked row of the credential, the expired and delegated rows too.
    try testing.expectEqual(3, try revoke_credential_grants(db, "cred_a", 600));
    try testing.expectEqual(0, try revoke_credential_grants(db, "cred_a", 700));
    try testing.expectEqual(0, try count_active_grants(db, "cred_a", 600));
    try testing.expectEqual(1, try count_active_grants(db, "cred_b", 600));
    var revoked = (try get_grant(db, gpa, "yw_orch", "cred_a")).?;
    defer revoked.deinit(gpa);
    try testing.expectEqual(600, revoked.revoked_at_ms);

    // Delete removes every row of the credential and leaves the other credentials.
    try testing.expectEqual(3, try delete_credential_grants(db, "cred_a"));
    try testing.expectEqual(0, try delete_credential_grants(db, "cred_a"));
    try testing.expect((try get_grant(db, gpa, "yw_orch", "cred_a")) == null);
    try testing.expectEqual(1, try count_active_grants(db, null, 600));
}
