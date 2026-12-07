//! Closed-set enums, bounded limits, host rules, and zeroized secret buffers for the vault.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Minimum accepted secret length in bytes; shorter secrets are rejected at vault ingest.
pub const SECRET_MIN_BYTES: u32 = 4;
/// Maximum accepted secret length in bytes.
pub const SECRET_MAX_BYTES: u32 = 8192;
/// Alias matching the design document constant name.
pub const SECRET_BYTES_MAX: u32 = SECRET_MAX_BYTES;
/// Maximum credential identifier length in bytes.
pub const CREDENTIAL_ID_BYTES_MAX: u32 = 64;
/// Maximum owner identifier length in bytes.
pub const OWNER_ID_BYTES_MAX: u32 = 128;
/// Maximum credentials stored in one vault file.
pub const CREDENTIALS_MAX: u32 = 256;
/// Length of an opaque handle token (16 random bytes as lowercase hex).
pub const HANDLE_TOKEN_BYTES: u32 = 32;
/// Maximum host allowlist entries per credential or grant.
pub const ALLOWED_HOSTS_MAX: u32 = 32;
/// Maximum ASCII host length in bytes.
pub const HOST_BYTES_MAX: u32 = 255;
/// Maximum grants held by one run.
pub const GRANTS_PER_RUN_MAX: u32 = 64;
/// Maximum subagent lineage depth.
pub const CHAIN_MAX: u32 = 8;
/// Maximum byte length of one expanded redaction needle (worst-case JSON \u00XX expansion).
pub const NEEDLE_BYTES_MAX: u32 = SECRET_MAX_BYTES * 6;
/// Maximum expanded needles generated per active secret.
pub const NEEDLES_PER_SECRET_MAX: u32 = 16;
/// Maximum concurrent active secrets tracked for redaction.
pub const ACTIVE_SECRETS_MAX: u32 = 64;
/// Streaming redactor scan chunk size in bytes.
pub const STREAM_CHUNK_BYTES: u32 = 16 * 1024;
/// Maximum vault persistence file size in bytes.
pub const VAULT_FILE_BYTES_MAX: u32 = 4 * 1024 * 1024;

/// Cryptographic domain separation bound into AES-GCM AAD.
pub const VaultPurpose = enum(u8) {
    egress_secret,
    mcp_secret,
    provider_secret,
    key_wrap,
};

/// Ownership scope bound into AES-GCM AAD so ciphertexts cannot be transplanted.
pub const OwnerKind = enum(u8) {
    global_user,
    project,
    session,
    run,
};

/// Where an injected credential may appear on an outbound HTTP request.
/// Default is always `.headers_only`.
pub const FillPlacement = enum(u8) {
    headers_only,
    query,
    body_json,
    basic_auth,
};

/// Bitmask of approved placements for intersection across parent chains.
pub const PlacementSet = std.enums.EnumSet(FillPlacement);

/// Secret strength class used by Layer 2 weak-secret standalone guards.
pub const SecretStrength = enum(u8) {
    strong,
    weak,
};

/// Egress injection verdict recorded in audit and returned to callers.
pub const EgressDecision = enum(u8) {
    allow,
    ask_user,
    deny_no_grant,
    deny_revoked,
    deny_expired,
    deny_host_not_allowed,
    deny_placement_not_allowed,
    deny_insecure_scheme,
    deny_internal_address,
    deny_chain_depth,
};

/// Encoding class generated for 2-layer redaction needles.
pub const RedactForm = enum(u8) {
    raw,
    url_percent_upper,
    url_percent_lower,
    form_plus,
    json_escaped,
    base64_std,
    base64_url,
};

/// Exact host rule for credential egress allowlists.
pub const HostRule = struct {
    /// Lowercase ASCII host without scheme or path (no `*` wildcard).
    host: []const u8,
    /// Explicit port (default 443 for HTTPS).
    port: u16 = 443,
    /// Plain HTTP is refused unless explicitly approved for a specific host.
    allow_http: bool = false,
};

/// Plaintext secret buffer whose backing memory is zeroized via `secureZero` on `deinit`.
pub const SecretBuf = struct {
    bytes: []u8,

    pub fn alloc(gpa: Allocator, len: usize) Allocator.Error!SecretBuf {
        return .{ .bytes = try gpa.alloc(u8, len) };
    }

    pub fn copy(gpa: Allocator, src: []const u8) Allocator.Error!SecretBuf {
        const buf = try gpa.alloc(u8, src.len);
        @memcpy(buf, src);
        return .{ .bytes = buf };
    }

    /// Wraps a caller-owned stack or scratch slice so `deinit(null)` zeroizes it on scope exit.
    pub fn from_slice(buf: []u8) SecretBuf {
        return .{ .bytes = buf };
    }

    pub fn slice(buf: SecretBuf) []const u8 {
        return buf.bytes;
    }

    /// Zeroizes backing bytes in place via `std.crypto.secureZero`.
    pub fn zeroize(buf: *SecretBuf) void {
        if (buf.bytes.len > 0) std.crypto.secureZero(u8, buf.bytes);
    }

    /// Zeroizes backing bytes via `std.crypto.secureZero` and frees if `gpa` is provided.
    pub fn deinit(buf: *SecretBuf, gpa: ?Allocator) void {
        buf.zeroize();
        if (gpa) |alloc_inst| {
            if (buf.bytes.len > 0) alloc_inst.free(buf.bytes);
        }
        buf.* = undefined;
    }
};

pub const ParseEnumError = error{
    UnknownEnumValue,
};

pub const SecretError = error{
    SecretTooShort,
    SecretTooLong,
};

pub const ValidationError = error{
    InvalidCredentialId,
    InvalidOwnerId,
    InvalidHostRule,
    TooManyAllowedHosts,
};

pub fn parse_vault_purpose(raw: []const u8) ParseEnumError!VaultPurpose {
    return std.meta.stringToEnum(VaultPurpose, raw) orelse error.UnknownEnumValue;
}

pub fn parse_owner_kind(raw: []const u8) ParseEnumError!OwnerKind {
    return std.meta.stringToEnum(OwnerKind, raw) orelse error.UnknownEnumValue;
}

pub fn parse_fill_placement(raw: []const u8) ParseEnumError!FillPlacement {
    return std.meta.stringToEnum(FillPlacement, raw) orelse error.UnknownEnumValue;
}

pub fn parse_secret_strength(raw: []const u8) ParseEnumError!SecretStrength {
    return std.meta.stringToEnum(SecretStrength, raw) orelse error.UnknownEnumValue;
}

pub fn parse_egress_decision(raw: []const u8) ParseEnumError!EgressDecision {
    return std.meta.stringToEnum(EgressDecision, raw) orelse error.UnknownEnumValue;
}

pub fn parse_redact_form(raw: []const u8) ParseEnumError!RedactForm {
    return std.meta.stringToEnum(RedactForm, raw) orelse error.UnknownEnumValue;
}

/// Classifies secret strength for redaction guards; rejects secrets outside length bounds.
pub fn classify_strength(secret: []const u8) SecretError!SecretStrength {
    if (secret.len < SECRET_MIN_BYTES) return error.SecretTooShort;
    if (secret.len > SECRET_MAX_BYTES) return error.SecretTooLong;
    if (secret.len >= 16) return .strong;

    var has_lower = false;
    var has_upper = false;
    var has_digit = false;
    var has_other = false;
    var counts: [256]u32 = @splat(0);
    defer std.crypto.secureZero(u32, &counts);

    for (secret) |byte| {
        counts[byte] += 1;
        if (byte >= 'a' and byte <= 'z') {
            has_lower = true;
        } else if (byte >= 'A' and byte <= 'Z') {
            has_upper = true;
        } else if (byte >= '0' and byte <= '9') {
            has_digit = true;
        } else {
            has_other = true;
        }
    }

    const classes: u32 = @as(u32, @intFromBool(has_lower)) +
        @as(u32, @intFromBool(has_upper)) +
        @as(u32, @intFromBool(has_digit)) +
        @as(u32, @intFromBool(has_other));
    if (secret.len >= 12 and classes >= 2) return .strong;

    if (secret.len >= 10) {
        const len_f: f64 = @floatFromInt(secret.len);
        var entropy: f64 = 0.0;
        for (counts) |count| {
            if (count == 0) continue;
            const prob: f64 = @as(f64, @floatFromInt(count)) / len_f;
            entropy -= prob * @log2(prob);
        }
        if (entropy >= 3.2) return .strong;
    }

    return .weak;
}

pub fn validate_credential_id(id: []const u8) ValidationError!void {
    if (id.len == 0 or id.len > CREDENTIAL_ID_BYTES_MAX) return error.InvalidCredentialId;
    for (id) |byte| {
        if (byte < 0x21 or byte > 0x7e) return error.InvalidCredentialId;
    }
}

pub fn validate_owner_id(id: []const u8) ValidationError!void {
    if (id.len == 0 or id.len > OWNER_ID_BYTES_MAX) return error.InvalidOwnerId;
    for (id) |byte| {
        if (byte < 0x20 or byte == 0x7f) return error.InvalidOwnerId;
    }
}

pub fn validate_host_rule(rule: HostRule) ValidationError!void {
    if (rule.host.len == 0 or rule.host.len > HOST_BYTES_MAX) return error.InvalidHostRule;
    if (rule.port == 0) return error.InvalidHostRule;
    for (rule.host) |byte| {
        const lower = (byte >= 'a' and byte <= 'z');
        const digit = (byte >= '0' and byte <= '9');
        const punct = (byte == '.' or byte == '-' or byte == ':' or byte == '[' or byte == ']');
        if (!lower and !digit and !punct) return error.InvalidHostRule;
    }
}

pub fn validate_host_rules(rules: []const HostRule) ValidationError!void {
    if (rules.len > ALLOWED_HOSTS_MAX) return error.TooManyAllowedHosts;
    for (rules) |rule| try validate_host_rule(rule);
}

const testing = std.testing;

fn unwind_borrowed_secret(backing: []u8, secret: []const u8) error{SimulatedFailure}!void {
    @memcpy(backing[0..secret.len], secret);
    var buf = SecretBuf.from_slice(backing[0..secret.len]);
    errdefer buf.deinit(null);
    return error.SimulatedFailure;
}

fn unwind_owned_secret(
    gpa: Allocator,
    secret: []const u8,
) error{ OutOfMemory, SimulatedFailure }!void {
    var buf = try SecretBuf.copy(gpa, secret);
    errdefer buf.deinit(gpa);
    return error.SimulatedFailure;
}

test "vault types: enum parsing accepts valid tags and rejects unknown strings" {
    try testing.expectEqual(VaultPurpose.egress_secret, try parse_vault_purpose("egress_secret"));
    try testing.expectEqual(VaultPurpose.key_wrap, try parse_vault_purpose("key_wrap"));
    try testing.expectError(error.UnknownEnumValue, parse_vault_purpose("unknown_purpose"));
    try testing.expectError(error.UnknownEnumValue, parse_vault_purpose(""));

    try testing.expectEqual(OwnerKind.global_user, try parse_owner_kind("global_user"));
    try testing.expectEqual(OwnerKind.run, try parse_owner_kind("run"));
    try testing.expectError(error.UnknownEnumValue, parse_owner_kind("team"));

    try testing.expectEqual(FillPlacement.headers_only, try parse_fill_placement("headers_only"));
    try testing.expectEqual(FillPlacement.body_json, try parse_fill_placement("body_json"));
    try testing.expectError(error.UnknownEnumValue, parse_fill_placement("cookie"));

    try testing.expectEqual(SecretStrength.strong, try parse_secret_strength("strong"));
    try testing.expectEqual(SecretStrength.weak, try parse_secret_strength("weak"));
    try testing.expectError(error.UnknownEnumValue, parse_secret_strength("medium"));

    try testing.expectEqual(EgressDecision.allow, try parse_egress_decision("allow"));
    try testing.expectEqual(
        EgressDecision.deny_chain_depth,
        try parse_egress_decision("deny_chain_depth"),
    );
    try testing.expectError(error.UnknownEnumValue, parse_egress_decision("maybe"));

    try testing.expectEqual(RedactForm.raw, try parse_redact_form("raw"));
    try testing.expectEqual(RedactForm.base64_url, try parse_redact_form("base64_url"));
    try testing.expectError(error.UnknownEnumValue, parse_redact_form("hex"));
}

test "vault types: classify_strength rejects short secrets and separates strong vs weak" {
    try testing.expectError(error.SecretTooShort, classify_strength(""));
    try testing.expectError(error.SecretTooShort, classify_strength("a"));
    try testing.expectError(error.SecretTooShort, classify_strength("abc"));

    var oversized: [SECRET_MAX_BYTES + 1]u8 = @splat('a');
    try testing.expectError(error.SecretTooLong, classify_strength(&oversized));

    try testing.expectEqual(SecretStrength.weak, try classify_strength("dev1"));
    try testing.expectEqual(SecretStrength.weak, try classify_strength("secret"));
    try testing.expectEqual(SecretStrength.weak, try classify_strength("123456"));
    try testing.expectEqual(SecretStrength.weak, try classify_strength("aaaaaaaaaaaa"));

    try testing.expectEqual(SecretStrength.strong, try classify_strength("Abcdefgh1234"));
    try testing.expectEqual(SecretStrength.strong, try classify_strength("sk_live_9f8e7d6c5b4a"));
    try testing.expectEqual(SecretStrength.strong, try classify_strength("aB3$xY9!qW"));
}

test "vault types: SecretBuf.deinit zeroes backing memory on normal return and errdefer" {
    const secret = "top-secret-api-token-987654";

    // Stack/borrowed slice zeroized in place on normal return.
    var backing_normal: [64]u8 = @splat(0x55);
    @memcpy(backing_normal[0..secret.len], secret);
    var borrowed = SecretBuf.from_slice(backing_normal[0..secret.len]);
    try testing.expectEqualStrings(secret, borrowed.slice());
    borrowed.deinit(null);
    for (backing_normal[0..secret.len]) |byte| {
        try testing.expectEqual(@as(u8, 0), byte);
    }

    // Stack/borrowed slice zeroized in place on errdefer unwind.
    var backing_err: [64]u8 = @splat(0x55);
    try testing.expectError(
        error.SimulatedFailure,
        unwind_borrowed_secret(&backing_err, secret),
    );
    for (backing_err[0..secret.len]) |byte| {
        try testing.expectEqual(@as(u8, 0), byte);
    }

    // Heap-owned SecretBuf frees cleanly without leaks on both normal return and errdefer.
    var owned = try SecretBuf.copy(testing.allocator, secret);
    try testing.expectEqualStrings(secret, owned.slice());
    owned.deinit(testing.allocator);
    try testing.expectError(
        error.SimulatedFailure,
        unwind_owned_secret(testing.allocator, secret),
    );
}
