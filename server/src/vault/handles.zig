//! Opaque credential handle minting, constant-time lookup, run binding, and revocation.
//!
//! Handles use the wire format `ymir_cred_<32 lowercase hex chars>` backed by 16 CSPRNG bytes.
//! No raw secret bytes are ever stored in handle records or returned by handle queries.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const types = @import("types.zig");

/// Wire prefix for every opaque credential handle.
pub const HANDLE_PREFIX = "ymir_cred_";
/// Cryptographically random bytes minted per handle (128 bits -> 32 lowercase hex chars).
pub const HANDLE_RANDOM_BYTES: usize = types.HANDLE_TOKEN_BYTES / 2;
/// Exact byte length of a formatted opaque handle (`"ymir_cred_"` + 32 hex chars).
pub const HANDLE_TEXT_BYTES: usize = HANDLE_PREFIX.len + types.HANDLE_TOKEN_BYTES;
/// Maximum run identifier length in bytes.
pub const RUN_ID_BYTES_MAX: u32 = 128;
/// Maximum active handles bound to a single run.
pub const HANDLES_PER_RUN_MAX: u32 = types.GRANTS_PER_RUN_MAX;
/// Maximum handle records held in one `HandleTable`.
pub const HANDLES_TOTAL_MAX: u32 = types.CREDENTIALS_MAX;

comptime {
    assert(types.HANDLE_TOKEN_BYTES == 32);
    assert(HANDLE_RANDOM_BYTES * 2 == types.HANDLE_TOKEN_BYTES);
    assert(HANDLE_TEXT_BYTES == 42);
}

/// Closed-set access decision returned by handle lookups.
pub const AccessDecision = types.EgressDecision;

/// Formatted opaque handle text (`ymir_cred_<32 lowercase hex chars>`).
pub const HandleText = struct {
    bytes: [HANDLE_TEXT_BYTES]u8,

    pub fn slice(self: *const HandleText) []const u8 {
        return &self.bytes;
    }

    pub fn token(self: *const HandleText) *const [types.HANDLE_TOKEN_BYTES]u8 {
        return self.bytes[HANDLE_PREFIX.len..][0..types.HANDLE_TOKEN_BYTES];
    }
};

/// In-memory opaque handle record bound strictly to `(run_id, credential_id, lifetime)`.
/// Never stores raw secret bytes or ciphertext.
pub const OpaqueHandle = struct {
    /// 32 lowercase hex characters without the `ymir_cred_` prefix.
    token: [types.HANDLE_TOKEN_BYTES]u8,
    run_id: []u8,
    credential_id: []u8,
    created_at_ms: i64,
    /// 0 means no explicit handle expiry; positive values require `now_ms < expires_at_ms`.
    expires_at_ms: i64 = 0,
    revoked: bool = false,

    pub fn format_text(self: *const OpaqueHandle) HandleText {
        var out: HandleText = .{ .bytes = undefined };
        @memcpy(out.bytes[0..HANDLE_PREFIX.len], HANDLE_PREFIX);
        @memcpy(out.bytes[HANDLE_PREFIX.len..], &self.token);
        return out;
    }

    pub fn deinit(self: *OpaqueHandle, gpa: Allocator) void {
        if (self.run_id.len > 0) gpa.free(self.run_id);
        if (self.credential_id.len > 0) gpa.free(self.credential_id);
        self.* = undefined;
    }
};

/// Parameters for minting a new run-bound opaque handle.
pub const MintInput = struct {
    run_id: []const u8,
    credential_id: []const u8,
    created_at_ms: i64,
    /// 0 means no explicit handle expiry; positive values must be `> created_at_ms`.
    expires_at_ms: i64 = 0,
};

/// Result of resolving an opaque handle for a calling run.
pub const LookupResult = union(enum) {
    ok: *const OpaqueHandle,
    denied: AccessDecision,
};

pub const ParseHandleError = error{
    InvalidHandleSyntax,
};

pub const MintError = Allocator.Error || types.ValidationError || Io.RandomSecureError || error{
    InvalidRunId,
    InvalidExpiry,
    RunHandleLimitExceeded,
    HandleTableFull,
};

/// Validates a run identifier (non-empty printable ASCII without whitespace).
pub fn validate_run_id(run_id: []const u8) error{InvalidRunId}!void {
    if (run_id.len == 0 or run_id.len > RUN_ID_BYTES_MAX) return error.InvalidRunId;
    for (run_id) |byte| {
        if (byte < 0x21 or byte > 0x7e) return error.InvalidRunId;
    }
}

/// Parses `ymir_cred_<32 lowercase hex chars>` and returns its 32-byte lowercase hex token.
pub fn parse_handle(raw: []const u8) ParseHandleError![types.HANDLE_TOKEN_BYTES]u8 {
    if (raw.len != HANDLE_TEXT_BYTES) return error.InvalidHandleSyntax;
    if (!std.mem.startsWith(u8, raw, HANDLE_PREFIX)) return error.InvalidHandleSyntax;

    const hex_part = raw[HANDLE_PREFIX.len..];
    for (hex_part) |byte| {
        const is_digit = (byte >= '0' and byte <= '9');
        const is_lower_hex = (byte >= 'a' and byte <= 'f');
        if (!is_digit and !is_lower_hex) return error.InvalidHandleSyntax;
    }

    var token: [types.HANDLE_TOKEN_BYTES]u8 = undefined;
    @memcpy(&token, hex_part);
    return token;
}

/// Returns true iff `raw` matches the exact `ymir_cred_<32 lowercase hex chars>` grammar.
pub fn is_handle_syntax(raw: []const u8) bool {
    _ = parse_handle(raw) catch return false;
    return true;
}

/// Bounded in-memory table of run-bound opaque credential handles.
pub const HandleTable = struct {
    handles: std.ArrayList(OpaqueHandle) = .empty,

    pub fn init() HandleTable {
        return .{};
    }

    pub fn deinit(self: *HandleTable, gpa: Allocator) void {
        for (self.handles.items) |*entry| entry.deinit(gpa);
        self.handles.deinit(gpa);
        self.* = undefined;
    }

    fn is_live(entry: *const OpaqueHandle, now_ms: i64) bool {
        if (entry.revoked) return false;
        if (entry.expires_at_ms > 0 and now_ms >= entry.expires_at_ms) return false;
        return true;
    }

    /// Counts non-revoked handles currently bound to `run_id`.
    pub fn active_count_for_run(self: *const HandleTable, run_id: []const u8) usize {
        var count: usize = 0;
        for (self.handles.items) |entry| {
            if (!entry.revoked and std.mem.eql(u8, entry.run_id, run_id)) {
                count += 1;
            }
        }
        return count;
    }

    /// Counts live (non-revoked, non-expired at `now_ms`) handles bound to `run_id`.
    pub fn live_count_for_run_at(self: *const HandleTable, run_id: []const u8, now_ms: i64) usize {
        var count: usize = 0;
        for (self.handles.items) |*entry| {
            if (is_live(entry, now_ms) and std.mem.eql(u8, entry.run_id, run_id)) {
                count += 1;
            }
        }
        return count;
    }

    /// Counts total live (non-revoked, non-expired at `now_ms`) handles in the table.
    pub fn live_count_at(self: *const HandleTable, now_ms: i64) usize {
        var count: usize = 0;
        for (self.handles.items) |*entry| {
            if (is_live(entry, now_ms)) count += 1;
        }
        return count;
    }

    /// Prunes expired handles at `now_ms`; when `evict_revoked` is true, also removes revoked
    /// handles so table capacity can never be permanently exhausted.
    fn prune_inactive(self: *HandleTable, gpa: Allocator, now_ms: i64, evict_revoked: bool) void {
        var idx: usize = 0;
        while (idx < self.handles.items.len) {
            const entry = &self.handles.items[idx];
            const is_expired = entry.expires_at_ms > 0 and now_ms >= entry.expires_at_ms;
            if (is_expired or (evict_revoked and entry.revoked)) {
                var removed = self.handles.swapRemove(idx);
                removed.deinit(gpa);
            } else {
                idx += 1;
            }
        }
    }

    /// Mints a new CSPRNG-backed opaque handle bound to `(run_id, credential_id)`.
    pub fn mint(
        self: *HandleTable,
        gpa: Allocator,
        io: Io,
        input: MintInput,
    ) MintError!HandleText {
        try validate_run_id(input.run_id);
        try types.validate_credential_id(input.credential_id);
        if (input.expires_at_ms < 0) return error.InvalidExpiry;
        if (input.expires_at_ms > 0 and input.expires_at_ms <= input.created_at_ms) {
            return error.InvalidExpiry;
        }
        if (self.live_count_for_run_at(input.run_id, input.created_at_ms) >= HANDLES_PER_RUN_MAX) {
            return error.RunHandleLimitExceeded;
        }
        if (self.live_count_at(input.created_at_ms) >= HANDLES_TOTAL_MAX) {
            return error.HandleTableFull;
        }
        // Reclaim expired entries eagerly; when at table capacity, also evict revoked records
        // so repeated mint/revoke cycles can never exhaust `HANDLES_TOTAL_MAX`.
        self.prune_inactive(gpa, input.created_at_ms, false);
        if (self.handles.items.len >= HANDLES_TOTAL_MAX) {
            self.prune_inactive(gpa, input.created_at_ms, true);
        }
        assert(self.handles.items.len < HANDLES_TOTAL_MAX);

        var raw_bytes: [HANDLE_RANDOM_BYTES]u8 = undefined;
        defer std.crypto.secureZero(u8, &raw_bytes);
        try io.randomSecure(&raw_bytes);
        const token = std.fmt.bytesToHex(raw_bytes, .lower);

        const run_copy = try gpa.dupe(u8, input.run_id);
        errdefer gpa.free(run_copy);
        const cred_copy = try gpa.dupe(u8, input.credential_id);
        errdefer gpa.free(cred_copy);

        try self.handles.append(gpa, .{
            .token = token,
            .run_id = run_copy,
            .credential_id = cred_copy,
            .created_at_ms = input.created_at_ms,
            .expires_at_ms = input.expires_at_ms,
            .revoked = false,
        });

        const added = &self.handles.items[self.handles.items.len - 1];
        return added.format_text();
    }

    /// Resolves `handle_text` for `calling_run_id` using constant-time token comparison.
    /// Foreign handles (minted for a different run) always return `.deny_no_grant` without
    /// revealing whether the token exists, was revoked, or expired.
    pub fn lookup(
        self: *const HandleTable,
        handle_text: []const u8,
        calling_run_id: []const u8,
        now_ms: i64,
    ) LookupResult {
        const parsed = parse_handle(handle_text) catch {
            return .{ .denied = .deny_no_grant };
        };

        var matched_index: ?usize = null;
        for (self.handles.items, 0..) |entry, idx| {
            if (std.crypto.timing_safe.eql([types.HANDLE_TOKEN_BYTES]u8, entry.token, parsed)) {
                matched_index = idx;
            }
        }

        const idx = matched_index orelse return .{ .denied = .deny_no_grant };
        const entry = &self.handles.items[idx];

        // Strict run-binding check before revealing revocation or expiry.
        if (!std.mem.eql(u8, entry.run_id, calling_run_id)) {
            return .{ .denied = .deny_no_grant };
        }
        if (entry.revoked) {
            return .{ .denied = .deny_revoked };
        }
        if (entry.expires_at_ms > 0 and now_ms >= entry.expires_at_ms) {
            return .{ .denied = .deny_expired };
        }
        return .{ .ok = entry };
    }

    /// Immediately invalidates every handle bound to `run_id`; returns count newly revoked.
    pub fn revoke_by_run(self: *HandleTable, run_id: []const u8) usize {
        var count: usize = 0;
        for (self.handles.items) |*entry| {
            if (!entry.revoked and std.mem.eql(u8, entry.run_id, run_id)) {
                entry.revoked = true;
                count += 1;
            }
        }
        return count;
    }

    /// Immediately invalidates every handle bound to `credential_id`; returns count newly revoked.
    pub fn revoke_by_credential(self: *HandleTable, credential_id: []const u8) usize {
        var count: usize = 0;
        for (self.handles.items) |*entry| {
            if (!entry.revoked and std.mem.eql(u8, entry.credential_id, credential_id)) {
                entry.revoked = true;
                count += 1;
            }
        }
        return count;
    }

    /// Immediately invalidates a single handle by its wire text using constant-time comparison.
    pub fn revoke_handle(self: *HandleTable, handle_text: []const u8) bool {
        const parsed = parse_handle(handle_text) catch return false;
        var matched_index: ?usize = null;
        for (self.handles.items, 0..) |entry, idx| {
            if (std.crypto.timing_safe.eql([types.HANDLE_TOKEN_BYTES]u8, entry.token, parsed)) {
                matched_index = idx;
            }
        }
        const idx = matched_index orelse return false;
        if (self.handles.items[idx].revoked) return false;
        self.handles.items[idx].revoked = true;
        return true;
    }
};

const testing = std.testing;

test "vault handles: parse_handle and is_handle_syntax reject malformed tokens" {
    const valid = "ymir_cred_0123456789abcdef0123456789abcdef";
    const parsed = try parse_handle(valid);
    try testing.expectEqualStrings("0123456789abcdef0123456789abcdef", &parsed);
    try testing.expect(is_handle_syntax(valid));

    const invalid_cases = [_][]const u8{
        "",
        "ymir_cred_",
        "ymir_cred_0123456789abcdef0123456789abcde", // 31 hex chars
        "ymir_cred_0123456789abcdef0123456789abcdef0", // 33 hex chars
        "ymir_cred_0123456789ABCDEF0123456789abcdef", // uppercase hex
        "ymir_cred_0123456789abcdef0123456789abcdeg", // non-hex
        "other_pfx_0123456789abcdef0123456789abcdef", // wrong prefix
        " ymir_cred_0123456789abcdef0123456789abcdef", // leading space
        "ymir_cred_0123456789abcdef0123456789abcde\n", // newline
        "ymir_cred_0123456789abcdef0123456789abcde\x00", // NUL
    };
    for (invalid_cases) |bad| {
        try testing.expectError(error.InvalidHandleSyntax, parse_handle(bad));
        try testing.expect(!is_handle_syntax(bad));
    }
}

test "vault handles: minting, run-binding isolation, expiry, and revocation" {
    const gpa = testing.allocator;
    const io = testing.io;
    var table = HandleTable.init();
    defer table.deinit(gpa);

    const h1 = try table.mint(gpa, io, .{
        .run_id = "run_A",
        .credential_id = "github_pat",
        .created_at_ms = 1_000,
        .expires_at_ms = 5_000,
    });
    const h2 = try table.mint(gpa, io, .{
        .run_id = "run_A",
        .credential_id = "github_pat",
        .created_at_ms = 1_000,
        .expires_at_ms = 0,
    });

    try testing.expect(is_handle_syntax(h1.slice()));
    try testing.expect(is_handle_syntax(h2.slice()));
    try testing.expect(!std.mem.eql(u8, h1.slice(), h2.slice()));

    // Owning run resolves before expiry.
    switch (table.lookup(h1.slice(), "run_A", 2_000)) {
        .ok => |entry| {
            try testing.expectEqualStrings("run_A", entry.run_id);
            try testing.expectEqualStrings("github_pat", entry.credential_id);
        },
        .denied => |d| return std.debug.panic("unexpected denial: {t}", .{d}),
    }

    // Foreign run always gets deny_no_grant (even before or after expiry/revocation).
    try testing.expectEqual(
        LookupResult{ .denied = .deny_no_grant },
        table.lookup(h1.slice(), "run_B", 2_000),
    );
    try testing.expectEqual(
        LookupResult{ .denied = .deny_no_grant },
        table.lookup(h1.slice(), "run_B", 9_000),
    );

    // Owning run sees expiry at now_ms >= expires_at_ms.
    try testing.expectEqual(
        LookupResult{ .denied = .deny_expired },
        table.lookup(h1.slice(), "run_A", 5_000),
    );

    // Revoking by credential invalidates all handles for that credential immediately.
    try testing.expectEqual(@as(usize, 2), table.revoke_by_credential("github_pat"));
    try testing.expectEqual(
        LookupResult{ .denied = .deny_revoked },
        table.lookup(h2.slice(), "run_A", 2_000),
    );
    // Foreign run still gets deny_no_grant (never leaks revocation state).
    try testing.expectEqual(
        LookupResult{ .denied = .deny_no_grant },
        table.lookup(h2.slice(), "run_B", 2_000),
    );

    // Revoking by run invalidates only that run's handles.
    const h_run_c = try table.mint(gpa, io, .{
        .run_id = "run_C",
        .credential_id = "stripe_key",
        .created_at_ms = 1_000,
    });
    const h_run_d = try table.mint(gpa, io, .{
        .run_id = "run_D",
        .credential_id = "stripe_key",
        .created_at_ms = 1_000,
    });
    try testing.expectEqual(@as(usize, 1), table.revoke_by_run("run_C"));
    try testing.expectEqual(
        LookupResult{ .denied = .deny_revoked },
        table.lookup(h_run_c.slice(), "run_C", 2_000),
    );
    switch (table.lookup(h_run_d.slice(), "run_D", 2_000)) {
        .ok => |entry| try testing.expectEqualStrings("run_D", entry.run_id),
        .denied => |d| return std.debug.panic("unexpected denial for run_D: {t}", .{d}),
    }
}

test "vault handles: enforces per-run cap and rejects invalid inputs" {
    const gpa = testing.allocator;
    const io = testing.io;
    var table = HandleTable.init();
    defer table.deinit(gpa);

    try testing.expectError(error.InvalidRunId, table.mint(gpa, io, .{
        .run_id = "",
        .credential_id = "cred_1",
        .created_at_ms = 1_000,
    }));
    try testing.expectError(error.InvalidRunId, table.mint(gpa, io, .{
        .run_id = "bad run",
        .credential_id = "cred_1",
        .created_at_ms = 1_000,
    }));
    try testing.expectError(error.InvalidExpiry, table.mint(gpa, io, .{
        .run_id = "run_1",
        .credential_id = "cred_1",
        .created_at_ms = 1_000,
        .expires_at_ms = 1_000,
    }));

    for (0..HANDLES_PER_RUN_MAX) |_| {
        _ = try table.mint(gpa, io, .{
            .run_id = "run_cap",
            .credential_id = "cred_1",
            .created_at_ms = 1_000,
        });
    }
    try testing.expectError(error.RunHandleLimitExceeded, table.mint(gpa, io, .{
        .run_id = "run_cap",
        .credential_id = "cred_1",
        .created_at_ms = 1_000,
    }));
}

test "vault handles: minting past HANDLES_TOTAL_MAX succeeds after revocations and expirations" {
    const gpa = testing.allocator;
    const io = testing.io;
    var table = HandleTable.init();
    defer table.deinit(gpa);

    // Mint > HANDLES_TOTAL_MAX (256) handles across revocations and expirations.
    var run_buf: [32]u8 = undefined;
    const total_cycles: usize = HANDLES_TOTAL_MAX + 64;
    for (0..total_cycles) |i| {
        const run_id = std.fmt.bufPrint(&run_buf, "run_{d}", .{i}) catch unreachable;
        const now_ms: i64 = @intCast(1_000 + i * 10);
        const h = try table.mint(gpa, io, .{
            .run_id = run_id,
            .credential_id = "cred_churn",
            .created_at_ms = now_ms,
            .expires_at_ms = if (i % 2 == 0) now_ms + 5 else 0,
        });
        if (i % 2 == 1) {
            try testing.expect(table.revoke_handle(h.slice()));
        }
    }
    try testing.expect(table.handles.items.len <= HANDLES_TOTAL_MAX);

    // Table still enforces HANDLES_TOTAL_MAX when 256 handles are simultaneously live.
    var full_table = HandleTable.init();
    defer full_table.deinit(gpa);
    for (0..HANDLES_TOTAL_MAX) |i| {
        const run_id = std.fmt.bufPrint(&run_buf, "live_{d}", .{i}) catch unreachable;
        _ = try full_table.mint(gpa, io, .{
            .run_id = run_id,
            .credential_id = "cred_live",
            .created_at_ms = 10_000,
        });
    }
    try testing.expectError(error.HandleTableFull, full_table.mint(gpa, io, .{
        .run_id = "live_overflow",
        .credential_id = "cred_live",
        .created_at_ms = 10_000,
    }));
}
