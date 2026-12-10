//! Fail-closed credential egress evaluation, outbound injection builders, Layer 1 redactor
//! handoff, and human-only approval enforcement.
//!
//! Enforces all seven injection rules from `docs/design/credential-vault.md` Section 4:
//! 1. Run-bound opaque handle resolution (never leaks foreign handles).
//! 2. Credential revocation and handle/grant expiry checks.
//! 3. HTTPS-by-default scheme enforcement and mandatory `redirect_behavior = .unhandled`.
//! 4. Exact `(host, port)` allowlist matching and internal/metadata/DNS-rebinding IP refusal.
//! 5. Placement allowlist enforcement (`.headers_only`, `.basic_auth`, `.query`, `.body_json`)
//!    with CR/LF, NUL, and malformed JSON Pointer guards.
//! 6. `Accept-Encoding` compression hygiene (`identity`, `gzip`, `deflate`, or omitted).
//! 7. Unseal into `SecretBuf`, zeroize on outbound release and `deinit`, and hand off a ready
//!    Layer 1 `redact.StreamRedactor`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const types = @import("types.zig");
const store = @import("store.zig");
const redact = @import("redact.zig");
const handles = @import("handles.zig");

/// Maximum length of a sanitized `Accept-Encoding` header value (`"gzip, deflate, identity"`).
pub const ACCEPT_ENCODING_BYTES_MAX: usize = 32;
/// Maximum HTTP header name length accepted for credential injection.
pub const HEADER_NAME_BYTES_MAX: usize = 128;
/// Maximum query parameter name length accepted for `.query` injection.
pub const QUERY_PARAM_BYTES_MAX: usize = 128;
/// Maximum RFC 6901 JSON Pointer length accepted for `.body_json` injection.
pub const JSON_POINTER_BYTES_MAX: usize = 512;
/// Maximum RFC 6901 JSON Pointer nesting depth.
pub const JSON_POINTER_DEPTH_MAX: usize = 32;

/// Closed-set URL scheme accepted for credentialed egress.
pub const Scheme = enum(u8) {
    https,
    http,
};

/// Closed-set redirect policy for outbound HTTP requests; credentialed requests always use
/// `.unhandled` so upstream 3xx responses cannot forward injected secrets to another host.
pub const RedirectBehavior = enum(u8) {
    unhandled,
    follow,
};

/// Closed-set actor that answered an egress approval prompt.
pub const AnsweredBy = enum(u8) {
    user,
    parent_model,
    auto_full,
    timeout,
    cancelled,
    unattended,
};

/// Closed-set user choice on an egress approval card.
pub const ApprovalChoice = enum(u8) {
    once,
    session,
    project,
    deny,
};

/// Closed-set verdict returned by `evaluate_approval`.
pub const ApprovalVerdict = enum(u8) {
    approved_once,
    approved_session,
    approved_project,
    denied,
};

pub fn parse_answered_by(raw: []const u8) types.ParseEnumError!AnsweredBy {
    return std.meta.stringToEnum(AnsweredBy, raw) orelse error.UnknownEnumValue;
}

pub fn parse_approval_choice(raw: []const u8) types.ParseEnumError!ApprovalChoice {
    return std.meta.stringToEnum(ApprovalChoice, raw) orelse error.UnknownEnumValue;
}

/// Answer submitted to the human-only approval gate.
pub const ApprovalAnswer = struct {
    answered_by: AnsweredBy,
    choice: ApprovalChoice,
};

/// Fail-closed human-only approval gate.
/// ONLY `answered_by == .user` with choice in `{.once, .session, .project}` approves.
/// `.parent_model`, `.auto_full`, `.timeout`, `.cancelled`, `.unattended`, and `.deny` always deny.
pub fn evaluate_approval(answer: ApprovalAnswer) ApprovalVerdict {
    return switch (answer.answered_by) {
        .user => switch (answer.choice) {
            .once => .approved_once,
            .session => .approved_session,
            .project => .approved_project,
            .deny => .denied,
        },
        .parent_model, .auto_full, .timeout, .cancelled, .unattended => .denied,
    };
}

/// Redacted approval card / audit summary metadata; never carries raw secret bytes.
pub const ApprovalCard = struct {
    credential_id: []const u8,
    owner_kind: types.OwnerKind,
    owner_id: []const u8,
    scheme: Scheme,
    host: []const u8,
    port: u16,
    placement: types.FillPlacement,
    caller_chain: []const []const u8,
    decision: types.EgressDecision,
};

fn write_sanitized_audit_field(writer: *Io.Writer, value: []const u8) Io.Writer.Error!void {
    const hex_lower = "0123456789abcdef";
    for (value) |b| {
        if (b == '\\') {
            try writer.writeAll("\\\\");
        } else if (b < 0x21 or b >= 0x7f) {
            const esc = [4]u8{ '\\', 'x', hex_lower[b >> 4], hex_lower[b & 0x0f] };
            try writer.writeAll(&esc);
        } else {
            try writer.writeByte(b);
        }
    }
}

/// Writes a deterministic, redacted audit summary for an egress decision or approval card.
/// Escapes control characters and whitespace in untrusted fields to prevent audit log injection.
pub fn format_audit_summary(card: ApprovalCard, writer: *Io.Writer) Io.Writer.Error!void {
    try writer.writeAll("credential_id=");
    try write_sanitized_audit_field(writer, card.credential_id);
    try writer.print(" owner={s}:", .{@tagName(card.owner_kind)});
    try write_sanitized_audit_field(writer, card.owner_id);
    try writer.print(" target={s}://", .{@tagName(card.scheme)});
    try write_sanitized_audit_field(writer, card.host);
    try writer.print(
        ":{d} placement={s} decision={s} chain=",
        .{ card.port, @tagName(card.placement), @tagName(card.decision) },
    );
    const bounded_len = @min(card.caller_chain.len, types.CHAIN_MAX);
    if (bounded_len == 0) {
        try writer.writeAll("<none>");
    } else {
        for (card.caller_chain[0..bounded_len], 0..) |hop, idx| {
            if (idx > 0) try writer.writeAll("->");
            try write_sanitized_audit_field(writer, hop);
        }
    }
}

pub const AuditSummaryError = Allocator.Error || Io.Writer.Error;

/// Allocates a redacted audit summary string for `card`.
pub fn audit_summary_alloc(
    gpa: Allocator,
    card: ApprovalCard,
) AuditSummaryError![]u8 {
    var aw: Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    try format_audit_summary(card, &aw.writer);
    return try aw.toOwnedSlice();
}

/// Normalized target endpoint parsed from an outbound HTTP/HTTPS URL.
pub const TargetEndpoint = struct {
    scheme: Scheme,
    host_buf: [types.HOST_BYTES_MAX]u8 = undefined,
    host_len: u16 = 0,
    port: u16,
    path_and_query: []const u8,

    pub fn host(self: *const TargetEndpoint) []const u8 {
        assert(self.host_len <= self.host_buf.len);
        return self.host_buf[0..self.host_len];
    }
};

pub const UrlError = error{
    InvalidUrl,
    UnsupportedScheme,
    UserinfoForbidden,
    EmptyHost,
    InvalidHost,
    InvalidPort,
};

/// Parses and normalizes an outbound URL into `(scheme, lowercase host, explicit port, path)`.
/// Rejects userinfo (`@`), fragments (`#`), control characters, empty hosts, and invalid ports.
pub fn parse_target_url(raw_url: []const u8) UrlError!TargetEndpoint {
    if (raw_url.len == 0) return error.InvalidUrl;
    for (raw_url) |byte| {
        if (byte < 0x21 or byte >= 0x7f) return error.InvalidUrl;
        if (byte == '#') return error.InvalidUrl;
    }

    var scheme: Scheme = undefined;
    var default_port: u16 = undefined;
    var rest: []const u8 = undefined;

    if (raw_url.len >= 8 and std.ascii.eqlIgnoreCase(raw_url[0..8], "https://")) {
        scheme = .https;
        default_port = 443;
        rest = raw_url[8..];
    } else if (raw_url.len >= 7 and std.ascii.eqlIgnoreCase(raw_url[0..7], "http://")) {
        scheme = .http;
        default_port = 80;
        rest = raw_url[7..];
    } else {
        return error.UnsupportedScheme;
    }

    const authority_end = std.mem.indexOfAny(u8, rest, "/?") orelse rest.len;
    const authority = rest[0..authority_end];
    const path_and_query = if (authority_end < rest.len) rest[authority_end..] else "/";

    if (authority.len == 0) return error.EmptyHost;
    if (std.mem.indexOfScalar(u8, authority, '@') != null) return error.UserinfoForbidden;

    var host_raw: []const u8 = undefined;
    var port_text: []const u8 = "";

    if (authority[0] == '[') {
        const close = std.mem.indexOfScalar(u8, authority, ']') orelse return error.InvalidHost;
        host_raw = authority[1..close];
        if (host_raw.len == 0) return error.EmptyHost;
        _ = Io.net.IpAddress.parseIp6(host_raw, 0) catch return error.InvalidHost;

        const after = authority[close + 1 ..];
        if (after.len > 0) {
            if (after[0] != ':' or after.len == 1) return error.InvalidPort;
            port_text = after[1..];
        }
    } else {
        if (std.mem.indexOfScalar(u8, authority, ':')) |first_colon| {
            // Multiple colons without brackets is an invalid unbracketed IPv6 literal.
            if (std.mem.lastIndexOfScalar(u8, authority, ':').? != first_colon) {
                return error.InvalidHost;
            }
            host_raw = authority[0..first_colon];
            port_text = authority[first_colon + 1 ..];
            if (port_text.len == 0) return error.InvalidPort;
        } else {
            host_raw = authority;
        }

        if (host_raw.len > 0 and host_raw[host_raw.len - 1] == '.') {
            host_raw = host_raw[0 .. host_raw.len - 1];
        }
        if (host_raw.len == 0) return error.EmptyHost;
        var prev_dot = false;
        for (host_raw) |c| {
            if (c == '.') {
                if (prev_dot) return error.InvalidHost;
                prev_dot = true;
                continue;
            }
            prev_dot = false;
            if (!std.ascii.isAlphanumeric(c) and c != '-') return error.InvalidHost;
        }
    }

    if (host_raw.len == 0 or host_raw.len > types.HOST_BYTES_MAX) return error.InvalidHost;

    var port: u16 = default_port;
    if (port_text.len > 0) {
        port = try parse_strict_port(port_text);
    }

    var endpoint: TargetEndpoint = .{
        .scheme = scheme,
        .port = port,
        .path_and_query = path_and_query,
    };
    for (host_raw, 0..) |c, idx| {
        endpoint.host_buf[idx] = std.ascii.toLower(c);
    }
    endpoint.host_len = @intCast(host_raw.len);
    return endpoint;
}

fn parse_strict_port(port_text: []const u8) UrlError!u16 {
    if (port_text.len == 0 or port_text.len > 5) return error.InvalidPort;
    var acc: u32 = 0;
    for (port_text) |c| {
        if (c < '0' or c > '9') return error.InvalidPort;
        acc = acc * 10 + @as(u32, c - '0');
    }
    if (acc == 0 or acc > std.math.maxInt(u16)) return error.InvalidPort;
    return @intCast(acc);
}

/// Normalizes a `HostRule.host` string: strips optional IPv6 brackets and trailing dot,
/// lowercases ASCII. Returns null if empty or over `HOST_BYTES_MAX`.
pub fn normalize_host(buf: *[types.HOST_BYTES_MAX]u8, raw: []const u8) ?[]const u8 {
    var text = raw;
    if (text.len >= 2 and text[0] == '[' and text[text.len - 1] == ']') {
        text = text[1 .. text.len - 1];
    }
    if (text.len > 0 and text[text.len - 1] == '.') {
        text = text[0 .. text.len - 1];
    }
    if (text.len == 0 or text.len > types.HOST_BYTES_MAX) return null;
    for (text, 0..) |c, idx| buf[idx] = std.ascii.toLower(c);
    return buf[0..text.len];
}

/// Parses an IPv4 or IPv6 literal (with or without IPv6 brackets) into `Io.net.IpAddress`.
pub fn parse_ip_literal(raw: []const u8) ?Io.net.IpAddress {
    var text = raw;
    if (text.len >= 2 and text[0] == '[' and text[text.len - 1] == ']') {
        text = text[1 .. text.len - 1];
    }
    if (text.len == 0) return null;
    if (Io.net.IpAddress.parseIp4(text, 0)) |ip4| return ip4 else |_| {}
    if (Io.net.IpAddress.parseIp6(text, 0)) |ip6| return ip6 else |_| {}
    return null;
}

fn ip4_mapped_bytes(ip6: [16]u8) ?[4]u8 {
    if (std.mem.allEqual(u8, ip6[0..10], 0) and ip6[10] == 0xff and ip6[11] == 0xff) {
        return ip6[12..16].*;
    }
    return null;
}

/// Compares two IP addresses by canonical bytes, treating IPv4-mapped IPv6 (`::ffff:a.b.c.d`)
/// as equal to IPv4 `a.b.c.d`.
pub fn ip_addresses_equal(a: Io.net.IpAddress, b: Io.net.IpAddress) bool {
    switch (a) {
        .ip4 => |a4| switch (b) {
            .ip4 => |b4| return std.mem.eql(u8, &a4.bytes, &b4.bytes),
            .ip6 => |b6| {
                const mapped = ip4_mapped_bytes(b6.bytes) orelse return false;
                return std.mem.eql(u8, &a4.bytes, &mapped);
            },
        },
        .ip6 => |a6| switch (b) {
            .ip6 => |b6| return std.mem.eql(u8, &a6.bytes, &b6.bytes),
            .ip4 => |b4| {
                const mapped = ip4_mapped_bytes(a6.bytes) orelse return false;
                return std.mem.eql(u8, &mapped, &b4.bytes);
            },
        },
    }
}

fn is_internal4(b: [4]u8) bool {
    if (b[0] == 0 or b[0] == 10 or b[0] == 127) return true;
    if (b[0] == 169 and b[1] == 254) return true;
    if (b[0] == 172 and (b[1] & 0xf0) == 16) return true;
    if (b[0] == 192 and b[1] == 168) return true;
    if (b[0] == 100 and (b[1] & 0xc0) == 64) return true;
    if (b[0] >= 224) return true;
    return false;
}

/// Core internal IP classifier: loopback, RFC1918 private, link-local, unique-local, CGNAT,
/// unspecified, multicast, and IPv4-mapped IPv6 (`::ffff:a.b.c.d`).
fn is_internal(address: Io.net.IpAddress) bool {
    switch (address) {
        .ip4 => |ip4| return is_internal4(ip4.bytes),
        .ip6 => |ip6| {
            const b = ip6.bytes;
            // IPv4-mapped ::ffff:a.b.c.d.
            if (std.mem.allEqual(u8, b[0..10], 0) and b[10] == 0xff and b[11] == 0xff) {
                return is_internal4(b[12..16].*);
            }
            if (std.mem.allEqual(u8, b[0..15], 0) and (b[15] == 0 or b[15] == 1)) return true;
            if (b[0] == 0xfe and (b[1] & 0xc0) == 0x80) return true; // fe80::/10
            if ((b[0] & 0xfe) == 0xfc) return true; // fc00::/7
            if (b[0] == 0xff) return true; // multicast
            return false;
        },
    }
}

/// Returns true if `addr` is loopback, private, link-local, unique-local, CGNAT, unspecified,
/// multicast, IPv4-mapped/compatible internal IPv6, NAT64-wrapped internal IPv4, or cloud
/// metadata (`169.254.169.254`, `fd00:ec2::254`).
pub fn is_internal_ip(addr: Io.net.IpAddress) bool {
    if (is_internal(addr)) return true;
    switch (addr) {
        .ip4 => |ip4| {
            const b = ip4.bytes;
            // IETF protocol assignments (192.0.0.0/24).
            if (b[0] == 192 and b[1] == 0 and b[2] == 0) return true;
            // Benchmarking (198.18.0.0/15).
            if (b[0] == 198 and (b[1] & 0xfe) == 18) return true;
            return false;
        },
        .ip6 => |ip6| {
            const b = ip6.bytes;
            // 6to4 (2002::/16).
            if (b[0] == 0x20 and b[1] == 0x02) return true;
            // Teredo (2001:0000::/32).
            if (b[0] == 0x20 and b[1] == 0x01 and b[2] == 0x00 and b[3] == 0x00) return true;
            // Local-use NAT64 (64:ff9b:1::/48).
            if (b[0] == 0x00 and b[1] == 0x64 and b[2] == 0xff and b[3] == 0x9b and
                b[4] == 0x00 and b[5] == 0x01)
            {
                return true;
            }
            // Deprecated site-local (fec0::/10).
            if (b[0] == 0xfe and (b[1] & 0xc0) == 0xc0) return true;
            // IPv4-mapped IPv6 (::ffff:a.b.c.d) against extended IPv4 ranges.
            if (ip4_mapped_bytes(b)) |mapped| {
                return is_internal_ip(.{ .ip4 = .{ .bytes = mapped, .port = 0 } });
            }
            // Deprecated IPv4-compatible IPv6 (::a.b.c.d).
            if (std.mem.allEqual(u8, b[0..12], 0)) {
                return is_internal_ip(.{ .ip4 = .{ .bytes = b[12..16].*, .port = 0 } });
            }
            // NAT64 well-known prefix (64:ff9b::/96).
            if (b[0] == 0x00 and b[1] == 0x64 and b[2] == 0xff and b[3] == 0x9b and
                std.mem.allEqual(u8, b[4..12], 0))
            {
                return is_internal_ip(.{ .ip4 = .{ .bytes = b[12..16].*, .port = 0 } });
            }
            return false;
        },
    }
}

/// Exact `(host, port)` match between a `HostRule` and normalized `TargetEndpoint` (no wildcards).
pub fn host_rule_matches(rule: types.HostRule, target: *const TargetEndpoint) bool {
    if (rule.port != target.port) return false;
    var norm_buf: [types.HOST_BYTES_MAX]u8 = undefined;
    const rule_host = normalize_host(&norm_buf, rule.host) orelse return false;

    if (parse_ip_literal(rule_host)) |rule_ip| {
        if (parse_ip_literal(target.host())) |target_ip| {
            return ip_addresses_equal(rule_ip, target_ip);
        }
        return false;
    }
    return std.mem.eql(u8, rule_host, target.host());
}

/// Validates every resolved IP address against internal/metadata/DNS-rebinding rules.
/// When `matched_rule.host` is a literal IP, every entry in `resolved_ips` must equal that exact
/// literal IP (pinning both public and explicitly-permitted internal IP targets). Otherwise, any
/// internal/special IP is refused with `.deny_internal_address`.
pub fn validate_resolved_ips(
    matched_rule: types.HostRule,
    resolved_ips: []const Io.net.IpAddress,
) types.EgressDecision {
    if (resolved_ips.len == 0) return .deny_internal_address;
    const rule_literal_ip = parse_ip_literal(matched_rule.host);

    for (resolved_ips) |ip| {
        if (rule_literal_ip) |literal| {
            if (!ip_addresses_equal(literal, ip)) return .deny_internal_address;
        } else if (is_internal_ip(ip)) {
            return .deny_internal_address;
        }
    }
    return .allow;
}

/// Inputs for fail-closed egress evaluation (`evaluate`).
pub const EvaluateInput = struct {
    handle_text: []const u8,
    calling_run_id: []const u8,
    target_url: []const u8,
    resolved_ips: []const Io.net.IpAddress,
    placement: types.FillPlacement,
    now_ms: i64,
    /// Optional run/grant-level host allowlist narrowing (intersected with credential hosts).
    grant_allowed_hosts: ?[]const types.HostRule = null,
    /// Optional run/grant-level placement narrowing (intersected with credential placements).
    grant_allowed_placements: ?types.PlacementSet = null,
    /// Optional run/grant-level expiry timestamp in milliseconds (0 = no extra expiry).
    grant_expires_at_ms: i64 = 0,
};

/// Result of `evaluate`.
pub const EvaluateResult = struct {
    decision: types.EgressDecision,
    credential_id: ?[]const u8 = null,
    target: ?TargetEndpoint = null,
    matched_rule: ?types.HostRule = null,
};

fn find_meta(
    meta_list: []const store.CredentialMeta,
    credential_id: []const u8,
) ?*const store.CredentialMeta {
    for (meta_list) |*meta| {
        if (std.mem.eql(u8, meta.credential_id, credential_id)) return meta;
    }
    return null;
}

fn match_effective_host(
    cred_hosts: []const store.OwnedHostRule,
    grant_hosts: ?[]const types.HostRule,
    target: *const TargetEndpoint,
) ?types.HostRule {
    var cred_match: ?types.HostRule = null;
    for (cred_hosts) |owned| {
        const rule = owned.as_rule();
        if (host_rule_matches(rule, target)) {
            cred_match = rule;
            break;
        }
    }
    const base_rule = cred_match orelse return null;

    if (grant_hosts) |g_hosts| {
        for (g_hosts) |g_rule| {
            if (host_rule_matches(g_rule, target)) {
                return .{
                    .host = base_rule.host,
                    .port = base_rule.port,
                    .allow_http = base_rule.allow_http and g_rule.allow_http,
                };
            }
        }
        return null;
    }
    return base_rule;
}

/// Evaluates rules 1-5 fail-closed without unsealing any secret bytes.
pub fn evaluate(
    handle_table: *const handles.HandleTable,
    meta_list: []const store.CredentialMeta,
    input: EvaluateInput,
) EvaluateResult {
    // Rule 1: Opaque handle resolution and strict run binding.
    const handle = switch (handle_table.lookup(
        input.handle_text,
        input.calling_run_id,
        input.now_ms,
    )) {
        .ok => |entry| entry,
        .denied => |decision| return .{ .decision = decision },
    };

    // Rule 2: Credential metadata, revocation, and grant expiry.
    const meta = find_meta(meta_list, handle.credential_id) orelse {
        return .{ .decision = .deny_no_grant };
    };
    if (meta.revoked_at_ms != 0) {
        return .{ .decision = .deny_revoked, .credential_id = handle.credential_id };
    }
    if (input.grant_expires_at_ms > 0 and input.now_ms >= input.grant_expires_at_ms) {
        return .{ .decision = .deny_expired, .credential_id = handle.credential_id };
    }

    // Rule 3 & 4: Parse target URL, enforce exact host match, scheme, and IP safety.
    const target = parse_target_url(input.target_url) catch |err| switch (err) {
        error.UnsupportedScheme => return .{
            .decision = .deny_insecure_scheme,
            .credential_id = handle.credential_id,
        },
        else => return .{
            .decision = .deny_host_not_allowed,
            .credential_id = handle.credential_id,
        },
    };

    const matched = match_effective_host(
        meta.allowed_hosts,
        input.grant_allowed_hosts,
        &target,
    ) orelse {
        return .{
            .decision = .deny_host_not_allowed,
            .credential_id = handle.credential_id,
            .target = target,
        };
    };

    if (target.scheme == .http and !matched.allow_http) {
        return .{
            .decision = .deny_insecure_scheme,
            .credential_id = handle.credential_id,
            .target = target,
            .matched_rule = matched,
        };
    }

    const ip_decision = validate_resolved_ips(matched, input.resolved_ips);
    if (ip_decision != .allow) {
        return .{
            .decision = ip_decision,
            .credential_id = handle.credential_id,
            .target = target,
            .matched_rule = matched,
        };
    }

    // Rule 5: Placement check against effective placements (default `.headers_only`).
    const effective_placements = if (input.grant_allowed_placements) |gp|
        meta.allowed_placements.intersectWith(gp)
    else
        meta.allowed_placements;
    if (!effective_placements.contains(input.placement)) {
        return .{
            .decision = .deny_placement_not_allowed,
            .credential_id = handle.credential_id,
            .target = target,
            .matched_rule = matched,
        };
    }

    return .{
        .decision = .allow,
        .credential_id = handle.credential_id,
        .target = target,
        .matched_rule = matched,
    };
}

/// Header injection parameters (`.headers_only`).
pub const HeaderInjection = struct {
    name: []const u8,
    /// Optional prefix such as `"Bearer "`.
    value_prefix: []const u8 = "",
};

/// HTTP Basic authentication parameters (`.basic_auth`).
pub const BasicAuthInjection = struct {
    username: []const u8,
    header_name: []const u8 = "Authorization",
};

/// Query parameter injection parameters (`.query`).
pub const QueryInjection = struct {
    param_name: []const u8,
};

/// JSON body pointer injection parameters (`.body_json`).
pub const BodyJsonInjection = struct {
    base_json: []const u8,
    /// Explicit RFC 6901 JSON Pointer (e.g. `"/auth/token"`).
    json_pointer: []const u8,
};

/// Tagged placement-specific injection specification.
pub const InjectionSpec = union(types.FillPlacement) {
    headers_only: HeaderInjection,
    query: QueryInjection,
    body_json: BodyJsonInjection,
    basic_auth: BasicAuthInjection,
};

pub const InjectionError = Allocator.Error || error{
    InvalidHeaderName,
    InvalidHeaderValue,
    InvalidBasicUsername,
    InvalidQueryParamName,
    InvalidJsonDocument,
    InvalidJsonPointer,
    InvalidJsonPointerTarget,
};

/// Returns true iff `name` is a non-empty RFC 9110 HTTP token (`tchar`).
pub fn is_valid_http_token(name: []const u8) bool {
    if (name.len == 0 or name.len > HEADER_NAME_BYTES_MAX) return false;
    for (name) |c| {
        const is_alnum = std.ascii.isAlphanumeric(c);
        const is_sym = switch (c) {
            '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => true,
            else => false,
        };
        if (!is_alnum and !is_sym) return false;
    }
    return true;
}

/// Returns true iff `name` is a hop-by-hop or structural header forbidden as a credential
/// injection target (case-insensitive).
pub fn is_forbidden_injection_header(name: []const u8) bool {
    const denylist = [_][]const u8{
        "host",
        "content-length",
        "transfer-encoding",
        "connection",
        "upgrade",
        "te",
        "trailer",
        "proxy-authorization",
        "cookie",
    };
    for (denylist) |blocked| {
        if (std.ascii.eqlIgnoreCase(name, blocked)) return true;
    }
    return false;
}

/// Returns true iff `value` contains no CR, LF, NUL, or disallowed ASCII control characters.
pub fn is_valid_header_value(value: []const u8) bool {
    for (value) |c| {
        if (c == '\r' or c == '\n' or c == 0) return false;
        if (c < 0x20 and c != '\t') return false;
        if (c == 0x7f) return false;
    }
    return true;
}

fn is_valid_basic_username(username: []const u8) bool {
    for (username) |c| {
        if (c == ':' or c == '\r' or c == '\n' or c == 0) return false;
        if (c < 0x20 or c == 0x7f) return false;
    }
    return true;
}

fn is_valid_query_param_name(name: []const u8) bool {
    if (name.len == 0 or name.len > QUERY_PARAM_BYTES_MAX) return false;
    for (name) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~';
        if (!ok) return false;
    }
    return true;
}

fn is_rfc3986_unreserved(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~';
}

/// Returns true when semicolon-delimited parameters disable a token via `q=0` (e.g. `q=0`,
/// `q=0.0`, `q=0.000`) or an invalid quality value.
fn is_quality_disabled(params: []const u8) bool {
    var iter = std.mem.splitScalar(u8, params, ';');
    while (iter.next()) |raw_param| {
        const param = std.mem.trim(u8, raw_param, " \t");
        if (param.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, param, '=') orelse continue;
        const key = std.mem.trim(u8, param[0..eq], " \t");
        if (!std.ascii.eqlIgnoreCase(key, "q")) continue;
        const val = std.mem.trim(u8, param[eq + 1 ..], " \t");
        if (!is_positive_qvalue(val)) return true;
    }
    return false;
}

fn is_positive_qvalue(val: []const u8) bool {
    if (val.len == 0) return false;
    if (val[0] == '1') {
        if (val.len == 1) return true;
        if (val[1] != '.' or val.len > 5) return false;
        for (val[2..]) |c| {
            if (c != '0') return false;
        }
        return true;
    }
    if (val[0] == '0') {
        if (val.len < 3 or val[1] != '.' or val.len > 5) return false;
        var has_nonzero = false;
        for (val[2..]) |c| {
            if (c < '0' or c > '9') return false;
            if (c != '0') has_nonzero = true;
        }
        return has_nonzero;
    }
    return false;
}

/// Sanitizes an `Accept-Encoding` header value for credentialed requests (Rule 6).
/// Only `gzip`, `deflate`, and `identity` are permitted so unsupported encodings (such as `br`
/// or `zstd`) cannot bypass Layer 1 decompression-before-redaction.
/// Returns `null` when `requested` is null or empty (omit header); falls back to `"identity"`
/// when `requested` contained only unsupported tokens.
pub fn sanitize_accept_encoding(
    requested: ?[]const u8,
    out_buf: *[ACCEPT_ENCODING_BYTES_MAX]u8,
) error{InvalidHeaderValue}!?[]const u8 {
    const raw = requested orelse return null;
    if (!is_valid_header_value(raw)) return error.InvalidHeaderValue;
    const trimmed_all = std.mem.trim(u8, raw, " \t");
    if (trimmed_all.len == 0) return null;

    var has_gzip = false;
    var has_deflate = false;
    var has_identity = false;

    var iter = std.mem.splitScalar(u8, trimmed_all, ',');
    while (iter.next()) |part| {
        const token_and_q = std.mem.trim(u8, part, " \t");
        if (token_and_q.len == 0) continue;
        const semi = std.mem.indexOfScalar(u8, token_and_q, ';') orelse token_and_q.len;
        const token = std.mem.trim(u8, token_and_q[0..semi], " \t");
        if (semi < token_and_q.len and is_quality_disabled(token_and_q[semi + 1 ..])) {
            continue;
        }
        if (std.ascii.eqlIgnoreCase(token, "gzip")) {
            has_gzip = true;
        } else if (std.ascii.eqlIgnoreCase(token, "deflate")) {
            has_deflate = true;
        } else if (std.ascii.eqlIgnoreCase(token, "identity")) {
            has_identity = true;
        }
    }

    if (!has_gzip and !has_deflate and !has_identity) {
        const fallback = "identity";
        @memcpy(out_buf[0..fallback.len], fallback);
        return out_buf[0..fallback.len];
    }

    var len: usize = 0;
    const ordered = [_]struct { enabled: bool, name: []const u8 }{
        .{ .enabled = has_gzip, .name = "gzip" },
        .{ .enabled = has_deflate, .name = "deflate" },
        .{ .enabled = has_identity, .name = "identity" },
    };
    for (ordered) |item| {
        if (!item.enabled) continue;
        if (len > 0) {
            @memcpy(out_buf[len .. len + 2], ", ");
            len += 2;
        }
        @memcpy(out_buf[len .. len + item.name.len], item.name);
        len += item.name.len;
    }
    return out_buf[0..len];
}

/// Builds a `.headers_only` header value inside a zeroizing `SecretBuf`.
pub fn build_header_value(
    gpa: Allocator,
    spec: HeaderInjection,
    secret: []const u8,
) InjectionError!types.SecretBuf {
    if (!is_valid_http_token(spec.name) or is_forbidden_injection_header(spec.name)) {
        return error.InvalidHeaderName;
    }
    if (!is_valid_header_value(spec.value_prefix)) return error.InvalidHeaderValue;
    if (!is_valid_header_value(secret)) return error.InvalidHeaderValue;

    var out = try types.SecretBuf.alloc(gpa, spec.value_prefix.len + secret.len);
    errdefer out.deinit(gpa);
    @memcpy(out.bytes[0..spec.value_prefix.len], spec.value_prefix);
    @memcpy(out.bytes[spec.value_prefix.len..], secret);
    return out;
}

/// Builds a `.basic_auth` header value (`Basic <base64(username:secret)>`) inside a `SecretBuf`.
pub fn build_basic_auth_value(
    gpa: Allocator,
    spec: BasicAuthInjection,
    secret: []const u8,
) InjectionError!types.SecretBuf {
    if (!is_valid_http_token(spec.header_name) or is_forbidden_injection_header(spec.header_name)) {
        return error.InvalidHeaderName;
    }
    if (!is_valid_basic_username(spec.username)) return error.InvalidBasicUsername;
    if (!is_valid_header_value(secret)) return error.InvalidHeaderValue;

    var combined = try types.SecretBuf.alloc(gpa, spec.username.len + 1 + secret.len);
    defer combined.deinit(gpa);
    @memcpy(combined.bytes[0..spec.username.len], spec.username);
    combined.bytes[spec.username.len] = ':';
    @memcpy(combined.bytes[spec.username.len + 1 ..], secret);

    const prefix = "Basic ";
    const encoded_len = std.base64.standard.Encoder.calcSize(combined.bytes.len);
    var out = try types.SecretBuf.alloc(gpa, prefix.len + encoded_len);
    errdefer out.deinit(gpa);
    @memcpy(out.bytes[0..prefix.len], prefix);
    _ = std.base64.standard.Encoder.encode(out.bytes[prefix.len..], combined.bytes);
    return out;
}

/// RFC 3986 percent-encodes `secret` into a `SecretBuf`.
pub fn percent_encode_secret(gpa: Allocator, secret: []const u8) Allocator.Error!types.SecretBuf {
    var out_len: usize = 0;
    for (secret) |c| {
        out_len += if (is_rfc3986_unreserved(c)) 1 else 3;
    }

    var out = try types.SecretBuf.alloc(gpa, out_len);
    errdefer out.deinit(gpa);

    const hex_upper = "0123456789ABCDEF";
    var pos: usize = 0;
    for (secret) |c| {
        if (is_rfc3986_unreserved(c)) {
            out.bytes[pos] = c;
            pos += 1;
        } else {
            out.bytes[pos] = '%';
            out.bytes[pos + 1] = hex_upper[c >> 4];
            out.bytes[pos + 2] = hex_upper[c & 0x0f];
            pos += 3;
        }
    }
    assert(pos == out_len);
    return out;
}

/// Appends `param_name=<percent_encoded(secret)>` to `raw_url` inside a `SecretBuf`.
pub fn build_query_url(
    gpa: Allocator,
    raw_url: []const u8,
    spec: QueryInjection,
    secret: []const u8,
) InjectionError!types.SecretBuf {
    if (!is_valid_query_param_name(spec.param_name)) return error.InvalidQueryParamName;

    var encoded = try percent_encode_secret(gpa, secret);
    defer encoded.deinit(gpa);

    const sep: u8 = if (std.mem.indexOfScalar(u8, raw_url, '?') != null) '&' else '?';
    const total_len = raw_url.len + 1 + spec.param_name.len + 1 + encoded.bytes.len;
    var out = try types.SecretBuf.alloc(gpa, total_len);
    errdefer out.deinit(gpa);

    var pos: usize = 0;
    @memcpy(out.bytes[pos .. pos + raw_url.len], raw_url);
    pos += raw_url.len;
    out.bytes[pos] = sep;
    pos += 1;
    @memcpy(out.bytes[pos .. pos + spec.param_name.len], spec.param_name);
    pos += spec.param_name.len;
    out.bytes[pos] = '=';
    pos += 1;
    @memcpy(out.bytes[pos .. pos + encoded.bytes.len], encoded.bytes);
    pos += encoded.bytes.len;
    assert(pos == total_len);
    return out;
}

fn decode_json_pointer_token(
    scratch: Allocator,
    raw: []const u8,
) (Allocator.Error || error{InvalidJsonPointer})![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(scratch);
    try out.ensureTotalCapacity(scratch, raw.len);

    var idx: usize = 0;
    while (idx < raw.len) {
        const c = raw[idx];
        if (c == '~') {
            if (idx + 1 >= raw.len) return error.InvalidJsonPointer;
            const next = raw[idx + 1];
            if (next == '0') {
                out.appendAssumeCapacity('~');
            } else if (next == '1') {
                out.appendAssumeCapacity('/');
            } else {
                return error.InvalidJsonPointer;
            }
            idx += 2;
        } else {
            out.appendAssumeCapacity(c);
            idx += 1;
        }
    }
    return try out.toOwnedSlice(scratch);
}

fn parse_canonical_array_index(token: []const u8) ?usize {
    if (token.len == 0) return null;
    if (token.len > 1 and token[0] == '0') return null;
    for (token) |c| {
        if (!std.ascii.isDigit(c)) return null;
    }
    return std.fmt.parseInt(usize, token, 10) catch null;
}

/// Injects `secret` as a JSON string at RFC 6901 `spec.json_pointer` inside `spec.base_json`.
/// Rejects malformed JSON, malformed pointers, missing intermediate containers, and
/// non-object/out-of-bounds targets without corrupting JSON. Output is returned in a `SecretBuf`.
pub fn build_body_json(
    gpa: Allocator,
    spec: BodyJsonInjection,
    secret: []const u8,
) InjectionError!types.SecretBuf {
    if (spec.json_pointer.len == 0 or spec.json_pointer.len > JSON_POINTER_BYTES_MAX) {
        return error.InvalidJsonPointer;
    }
    if (spec.json_pointer[0] != '/') return error.InvalidJsonPointer;

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const scratch = arena.allocator();

    var segments: [JSON_POINTER_DEPTH_MAX][]u8 = undefined;
    var seg_count: usize = 0;
    var iter = std.mem.splitScalar(u8, spec.json_pointer[1..], '/');
    while (iter.next()) |raw_seg| {
        if (seg_count >= JSON_POINTER_DEPTH_MAX) return error.InvalidJsonPointer;
        segments[seg_count] = try decode_json_pointer_token(scratch, raw_seg);
        seg_count += 1;
    }
    if (seg_count == 0) return error.InvalidJsonPointer;

    var parsed = std.json.parseFromSlice(std.json.Value, scratch, spec.base_json, .{}) catch {
        return error.InvalidJsonDocument;
    };

    var cursor: *std.json.Value = &parsed.value;
    for (segments[0 .. seg_count - 1]) |seg| {
        switch (cursor.*) {
            .object => |*obj| {
                cursor = obj.getPtr(seg) orelse return error.InvalidJsonPointerTarget;
            },
            .array => |*arr| {
                const idx = parse_canonical_array_index(seg) orelse {
                    return error.InvalidJsonPointerTarget;
                };
                if (idx >= arr.items.len) return error.InvalidJsonPointerTarget;
                cursor = &arr.items[idx];
            },
            else => return error.InvalidJsonPointerTarget,
        }
    }

    const leaf_seg = segments[seg_count - 1];
    switch (cursor.*) {
        .object => |*obj| {
            try obj.put(scratch, leaf_seg, .{ .string = secret });
        },
        .array => |*arr| {
            const idx = parse_canonical_array_index(leaf_seg) orelse {
                return error.InvalidJsonPointerTarget;
            };
            if (idx >= arr.items.len) return error.InvalidJsonPointerTarget;
            arr.items[idx] = .{ .string = secret };
        },
        else => return error.InvalidJsonPointerTarget,
    }

    // Pass 1: measure exact serialized byte length without retaining secret bytes on the heap.
    var discard_buf: [64]u8 = undefined;
    defer std.crypto.secureZero(u8, &discard_buf);
    var discarding: Io.Writer.Discarding = .init(&discard_buf);
    std.json.Stringify.value(parsed.value, .{}, &discarding.writer) catch {
        return error.InvalidJsonDocument;
    };
    const total_len: usize = std.math.cast(usize, discarding.fullCount()) orelse {
        return error.OutOfMemory;
    };

    // Pass 2: serialize directly into an exact-size SecretBuf (zero reallocations).
    var out = try types.SecretBuf.alloc(gpa, total_len);
    errdefer out.deinit(gpa);
    var fixed: Io.Writer = .fixed(out.bytes);
    std.json.Stringify.value(parsed.value, .{}, &fixed) catch {
        return error.InvalidJsonDocument;
    };
    assert(fixed.buffered().len == total_len);
    return out;
}

/// Prepared, fail-closed outbound credentialed request plus its ready Layer 1 response redactor.
pub const PreparedEgress = struct {
    credential_id: []u8,
    target: TargetEndpoint,
    /// First validated IP address to connect to directly (prevents DNS rebinding).
    resolved_ip: Io.net.IpAddress,
    /// Always `.unhandled` on credentialed requests.
    redirect_behavior: RedirectBehavior,
    accept_encoding_buf: [ACCEPT_ENCODING_BYTES_MAX]u8 = undefined,
    accept_encoding_len: u8 = 0,
    placement: types.FillPlacement,
    injected_header_name: []u8 = &.{},
    injected_header_value: types.SecretBuf = .{ .bytes = &.{} },
    injected_url: types.SecretBuf = .{ .bytes = &.{} },
    injected_body: types.SecretBuf = .{ .bytes = &.{} },
    redactor: redact.Redactor,
    stream_redactor: redact.StreamRedactor,

    pub fn accept_encoding(self: *const PreparedEgress) ?[]const u8 {
        if (self.accept_encoding_len == 0) return null;
        return self.accept_encoding_buf[0..self.accept_encoding_len];
    }

    /// Zeroizes outbound injected buffers immediately after socket transmission while keeping
    /// the Layer 1 `redactor` and `stream_redactor` alive for response streaming.
    pub fn zeroize_outbound(self: *PreparedEgress) void {
        self.injected_header_value.zeroize();
        self.injected_url.zeroize();
        self.injected_body.zeroize();
    }

    /// Zeroizes every sensitive buffer (outbound material + redactor state) and frees memory.
    pub fn deinit(self: *PreparedEgress, gpa: Allocator) void {
        self.zeroize_outbound();
        self.injected_header_value.deinit(gpa);
        self.injected_url.deinit(gpa);
        self.injected_body.deinit(gpa);
        if (self.injected_header_name.len > 0) gpa.free(self.injected_header_name);
        if (self.credential_id.len > 0) gpa.free(self.credential_id);
        self.stream_redactor.deinit(gpa);
        self.redactor.deinit(gpa);
        self.* = undefined;
    }
};

/// Inputs to `prepare`, combining policy checks, injection spec, and compression hygiene.
pub const PrepareInput = struct {
    handle_text: []const u8,
    calling_run_id: []const u8,
    target_url: []const u8,
    resolved_ips: []const Io.net.IpAddress,
    injection: InjectionSpec,
    now_ms: i64,
    accept_encoding: ?[]const u8 = null,
    grant_allowed_hosts: ?[]const types.HostRule = null,
    grant_allowed_placements: ?types.PlacementSet = null,
    grant_expires_at_ms: i64 = 0,
};

/// Result of `prepare`: either a ready `PreparedEgress` or a fail-closed `EgressDecision`.
pub const PrepareResult = union(enum) {
    prepared: PreparedEgress,
    denied: types.EgressDecision,
};

pub const PrepareError = store.ListError || store.GetError || redact.InitError || InjectionError;

/// Runs all seven Section 4 rules fail-closed: evaluates handle/grant/scheme/host/IP/placement,
/// unseals the secret into a zeroized `SecretBuf`, builds the injected outbound material,
/// enforces `redirect_behavior = .unhandled` and `Accept-Encoding` hygiene, and returns a ready
/// Layer 1 `redact.StreamRedactor`.
pub fn prepare(
    gpa: Allocator,
    vault_store: *store.VaultStore,
    handle_table: *const handles.HandleTable,
    input: PrepareInput,
) PrepareError!PrepareResult {
    const meta_list = try vault_store.list_meta(gpa);
    defer store.free_meta_list(gpa, meta_list);

    const placement: types.FillPlacement = std.meta.activeTag(input.injection);
    const eval = evaluate(handle_table, meta_list, .{
        .handle_text = input.handle_text,
        .calling_run_id = input.calling_run_id,
        .target_url = input.target_url,
        .resolved_ips = input.resolved_ips,
        .placement = placement,
        .now_ms = input.now_ms,
        .grant_allowed_hosts = input.grant_allowed_hosts,
        .grant_allowed_placements = input.grant_allowed_placements,
        .grant_expires_at_ms = input.grant_expires_at_ms,
    });
    if (eval.decision != .allow) {
        return .{ .denied = eval.decision };
    }

    const cred_id = eval.credential_id.?;
    const target = eval.target.?;
    assert(input.resolved_ips.len > 0);

    var accept_buf: [ACCEPT_ENCODING_BYTES_MAX]u8 = undefined;
    const sanitized_enc = try sanitize_accept_encoding(input.accept_encoding, &accept_buf);

    var secret_buf = try vault_store.get_secret(gpa, cred_id);
    defer secret_buf.deinit(gpa);

    const secret_inputs = [_]redact.SecretInput{
        try redact.secret_input(secret_buf.slice()),
    };
    var redactor = try redact.Redactor.init(gpa, &secret_inputs);
    errdefer redactor.deinit(gpa);

    var stream_redactor = try redact.StreamRedactor.init(gpa, &redactor);
    errdefer stream_redactor.deinit(gpa);

    const cred_id_copy = try gpa.dupe(u8, cred_id);
    errdefer gpa.free(cred_id_copy);

    var prepared: PreparedEgress = .{
        .credential_id = cred_id_copy,
        .target = target,
        .resolved_ip = input.resolved_ips[0],
        .redirect_behavior = .unhandled,
        .placement = placement,
        .redactor = redactor,
        .stream_redactor = stream_redactor,
    };
    if (sanitized_enc) |enc| {
        @memcpy(prepared.accept_encoding_buf[0..enc.len], enc);
        prepared.accept_encoding_len = @intCast(enc.len);
    }

    errdefer {
        prepared.zeroize_outbound();
        prepared.injected_header_value.deinit(gpa);
        prepared.injected_url.deinit(gpa);
        prepared.injected_body.deinit(gpa);
        if (prepared.injected_header_name.len > 0) gpa.free(prepared.injected_header_name);
    }

    switch (input.injection) {
        .headers_only => |spec| {
            prepared.injected_header_value = try build_header_value(gpa, spec, secret_buf.slice());
            prepared.injected_header_name = try gpa.dupe(u8, spec.name);
        },
        .basic_auth => |spec| {
            prepared.injected_header_value = try build_basic_auth_value(
                gpa,
                spec,
                secret_buf.slice(),
            );
            prepared.injected_header_name = try gpa.dupe(u8, spec.header_name);
        },
        .query => |spec| {
            prepared.injected_url = try build_query_url(
                gpa,
                input.target_url,
                spec,
                secret_buf.slice(),
            );
        },
        .body_json => |spec| {
            prepared.injected_body = try build_body_json(gpa, spec, secret_buf.slice());
        },
    }

    return .{ .prepared = prepared };
}

const testing = std.testing;

fn tmp_vault_path(io: Io, tmp: *testing.TmpDir, buf: *[std.fs.max_path_bytes]u8) ![]const u8 {
    const base_len = try tmp.dir.realPath(io, buf);
    const tail = try std.fmt.bufPrint(buf[base_len..], "/vault", .{});
    return buf[0 .. base_len + tail.len];
}

fn public_ip() Io.net.IpAddress {
    return Io.net.IpAddress.parseIp4("93.184.216.34", 443) catch unreachable;
}

test "vault egress case 1: new credential defaults to empty allowed_hosts and denies egress" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var vault_store = try store.VaultStore.open(gpa, io, try tmp_vault_path(io, &tmp, &path_buf));
    defer vault_store.deinit(gpa);

    _ = try vault_store.put(gpa, .{
        .credential_id = "new_api_key",
        .purpose = .egress_secret,
        .owner_kind = .global_user,
        .owner_id = "user_1",
        .secret = "sk-live-secret-token-1234567890",
        .now_ms = 1_000,
    });

    var table = handles.HandleTable.init();
    defer table.deinit(gpa);
    const handle = try table.mint(gpa, io, .{
        .run_id = "run_1",
        .credential_id = "new_api_key",
        .created_at_ms = 1_000,
    });

    const ips = [_]Io.net.IpAddress{public_ip()};
    const res = try prepare(gpa, &vault_store, &table, .{
        .handle_text = handle.slice(),
        .calling_run_id = "run_1",
        .target_url = "https://api.example.com/v1/data",
        .resolved_ips = &ips,
        .injection = .{ .headers_only = .{ .name = "Authorization", .value_prefix = "Bearer " } },
        .now_ms = 2_000,
    });
    try testing.expectEqual(PrepareResult{ .denied = .deny_host_not_allowed }, res);
}

test "vault egress case 2: query and body_json denied when only headers_only is approved" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var vault_store = try store.VaultStore.open(gpa, io, try tmp_vault_path(io, &tmp, &path_buf));
    defer vault_store.deinit(gpa);

    const allowed = [_]types.HostRule{
        .{ .host = "api.example.com", .port = 443, .allow_http = false },
    };
    _ = try vault_store.put(gpa, .{
        .credential_id = "hdr_only_key",
        .purpose = .egress_secret,
        .owner_kind = .project,
        .owner_id = "proj_1",
        .secret = "tok_headers_only_secret_9999",
        .allowed_hosts = &allowed,
        .now_ms = 1_000,
    });

    var table = handles.HandleTable.init();
    defer table.deinit(gpa);
    const handle = try table.mint(gpa, io, .{
        .run_id = "run_1",
        .credential_id = "hdr_only_key",
        .created_at_ms = 1_000,
    });

    const ips = [_]Io.net.IpAddress{public_ip()};

    const query_res = try prepare(gpa, &vault_store, &table, .{
        .handle_text = handle.slice(),
        .calling_run_id = "run_1",
        .target_url = "https://api.example.com/v1/search",
        .resolved_ips = &ips,
        .injection = .{ .query = .{ .param_name = "api_key" } },
        .now_ms = 2_000,
    });
    try testing.expectEqual(PrepareResult{ .denied = .deny_placement_not_allowed }, query_res);

    const body_res = try prepare(gpa, &vault_store, &table, .{
        .handle_text = handle.slice(),
        .calling_run_id = "run_1",
        .target_url = "https://api.example.com/v1/login",
        .resolved_ips = &ips,
        .injection = .{ .body_json = .{ .base_json = "{}", .json_pointer = "/token" } },
        .now_ms = 2_000,
    });
    try testing.expectEqual(PrepareResult{ .denied = .deny_placement_not_allowed }, body_res);
}

test "vault egress case 3: foreign run handle denied and revocation invalidates immediately" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var vault_store = try store.VaultStore.open(gpa, io, try tmp_vault_path(io, &tmp, &path_buf));
    defer vault_store.deinit(gpa);

    const allowed = [_]types.HostRule{
        .{ .host = "api.example.com", .port = 443 },
    };
    _ = try vault_store.put(gpa, .{
        .credential_id = "run_bound_key",
        .purpose = .egress_secret,
        .owner_kind = .session,
        .owner_id = "sess_1",
        .secret = "secret_bound_to_run_A_only",
        .allowed_hosts = &allowed,
        .now_ms = 1_000,
    });

    var table = handles.HandleTable.init();
    defer table.deinit(gpa);
    const handle = try table.mint(gpa, io, .{
        .run_id = "run_A",
        .credential_id = "run_bound_key",
        .created_at_ms = 1_000,
    });

    const ips = [_]Io.net.IpAddress{public_ip()};
    const foreign = try prepare(gpa, &vault_store, &table, .{
        .handle_text = handle.slice(),
        .calling_run_id = "run_B",
        .target_url = "https://api.example.com/v1",
        .resolved_ips = &ips,
        .injection = .{ .headers_only = .{ .name = "X-Api-Key" } },
        .now_ms = 2_000,
    });
    try testing.expectEqual(PrepareResult{ .denied = .deny_no_grant }, foreign);

    // Revoking in vault store immediately denies on next prepare.
    try vault_store.revoke(gpa, "run_bound_key", 3_000);
    const revoked_store = try prepare(gpa, &vault_store, &table, .{
        .handle_text = handle.slice(),
        .calling_run_id = "run_A",
        .target_url = "https://api.example.com/v1",
        .resolved_ips = &ips,
        .injection = .{ .headers_only = .{ .name = "X-Api-Key" } },
        .now_ms = 3_500,
    });
    try testing.expectEqual(PrepareResult{ .denied = .deny_revoked }, revoked_store);

    // Revoking handle in HandleTable also denies immediately.
    _ = table.revoke_by_run("run_A");
    const revoked_handle = try prepare(gpa, &vault_store, &table, .{
        .handle_text = handle.slice(),
        .calling_run_id = "run_A",
        .target_url = "https://api.example.com/v1",
        .resolved_ips = &ips,
        .injection = .{ .headers_only = .{ .name = "X-Api-Key" } },
        .now_ms = 3_600,
    });
    try testing.expectEqual(PrepareResult{ .denied = .deny_revoked }, revoked_handle);
}

test "vault egress case 4: scheme, internal IPs, redirects, CRLF injection, and Accept-Encoding" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var vault_store = try store.VaultStore.open(gpa, io, try tmp_vault_path(io, &tmp, &path_buf));
    defer vault_store.deinit(gpa);

    const allowed = [_]types.HostRule{
        .{ .host = "api.example.com", .port = 80, .allow_http = false },
        .{ .host = "api.example.com", .port = 443, .allow_http = false },
        .{ .host = "plain.example.com", .port = 80, .allow_http = true },
        .{ .host = "127.0.0.1", .port = 8443, .allow_http = false },
    };
    _ = try vault_store.put(gpa, .{
        .credential_id = "net_guard_key",
        .purpose = .egress_secret,
        .owner_kind = .global_user,
        .owner_id = "user_1",
        .secret = "sk_net_guard_secret_value_42",
        .allowed_hosts = &allowed,
        .now_ms = 1_000,
    });

    var table = handles.HandleTable.init();
    defer table.deinit(gpa);
    const handle = try table.mint(gpa, io, .{
        .run_id = "run_1",
        .credential_id = "net_guard_key",
        .created_at_ms = 1_000,
    });

    const pub_ips = [_]Io.net.IpAddress{public_ip()};

    // Refuses http:// when allow_http = false.
    const http_denied = try prepare(gpa, &vault_store, &table, .{
        .handle_text = handle.slice(),
        .calling_run_id = "run_1",
        .target_url = "http://api.example.com/v1",
        .resolved_ips = &pub_ips,
        .injection = .{ .headers_only = .{ .name = "X-Key" } },
        .now_ms = 2_000,
    });
    try testing.expectEqual(PrepareResult{ .denied = .deny_insecure_scheme }, http_denied);

    // Allows http:// when allow_http = true and enforces redirect_behavior = .unhandled.
    var http_allowed = try prepare(gpa, &vault_store, &table, .{
        .handle_text = handle.slice(),
        .calling_run_id = "run_1",
        .target_url = "http://plain.example.com/v1",
        .resolved_ips = &pub_ips,
        .injection = .{ .headers_only = .{ .name = "X-Key" } },
        .now_ms = 2_000,
        .accept_encoding = "br, zstd, gzip",
    });
    switch (http_allowed) {
        .prepared => |*p| {
            defer p.deinit(gpa);
            try testing.expectEqual(RedirectBehavior.unhandled, p.redirect_behavior);
            try testing.expectEqualStrings("gzip", p.accept_encoding().?);
        },
        .denied => |d| return std.debug.panic("expected allow for allow_http=true, got {t}", .{d}),
    }

    // Refuses loopback, private, link-local/metadata, ULA metadata, and IPv4-mapped IPv6.
    const bad_ips = [_]Io.net.IpAddress{
        try Io.net.IpAddress.parseIp4("127.0.0.1", 443),
        try Io.net.IpAddress.parseIp4("10.0.0.5", 443),
        try Io.net.IpAddress.parseIp4("172.16.0.1", 443),
        try Io.net.IpAddress.parseIp4("192.168.1.10", 443),
        try Io.net.IpAddress.parseIp4("169.254.169.254", 443),
        try Io.net.IpAddress.parseIp6("::1", 443),
        try Io.net.IpAddress.parseIp6("fe80::1", 443),
        try Io.net.IpAddress.parseIp6("fd00:ec2::254", 443),
        try Io.net.IpAddress.parseIp6("::ffff:127.0.0.1", 443),
        try Io.net.IpAddress.parseIp6("::ffff:169.254.169.254", 443),
    };
    for (bad_ips) |bad_ip| {
        const pair = [_]Io.net.IpAddress{ public_ip(), bad_ip };
        const denied_ip = try prepare(gpa, &vault_store, &table, .{
            .handle_text = handle.slice(),
            .calling_run_id = "run_1",
            .target_url = "https://api.example.com/v1",
            .resolved_ips = &pair,
            .injection = .{ .headers_only = .{ .name = "X-Key" } },
            .now_ms = 2_000,
        });
        try testing.expectEqual(PrepareResult{ .denied = .deny_internal_address }, denied_ip);
    }

    // Literal IP HostRule explicitly permits that exact internal IP (and not a different one).
    const loop_ips = [_]Io.net.IpAddress{try Io.net.IpAddress.parseIp4("127.0.0.1", 8443)};
    var lit_ok = try prepare(gpa, &vault_store, &table, .{
        .handle_text = handle.slice(),
        .calling_run_id = "run_1",
        .target_url = "https://127.0.0.1:8443/health",
        .resolved_ips = &loop_ips,
        .injection = .{ .headers_only = .{ .name = "X-Key" } },
        .now_ms = 2_000,
    });
    switch (lit_ok) {
        .prepared => |*p| p.deinit(gpa),
        .denied => |d| return std.debug.panic("expected literal IP allow, got {t}", .{d}),
    }

    // Rejects userinfo in URL.
    try testing.expectError(
        error.UserinfoForbidden,
        parse_target_url("https://user:pass@api.example.com/v1"),
    );

    // Rejects CR/LF/NUL in header name, prefix, and secret.
    try testing.expectError(
        error.InvalidHeaderName,
        build_header_value(gpa, .{ .name = "X-Bad\r\nInject" }, "valid_secret"),
    );
    try testing.expectError(
        error.InvalidHeaderValue,
        build_header_value(gpa, .{ .name = "X-Key", .value_prefix = "Bearer \n" }, "valid_secret"),
    );
    try testing.expectError(
        error.InvalidHeaderValue,
        build_header_value(gpa, .{ .name = "X-Key" }, "secret\r\nEvil: 1"),
    );
    try testing.expectError(
        error.InvalidHeaderValue,
        build_header_value(gpa, .{ .name = "X-Key" }, "secret\x00tail"),
    );

    // Restricts unsupported Accept-Encoding tokens to identity fallback.
    var enc_buf: [ACCEPT_ENCODING_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings(
        "identity",
        (try sanitize_accept_encoding("br, zstd", &enc_buf)).?,
    );
    try testing.expectEqualStrings(
        "gzip, deflate",
        (try sanitize_accept_encoding("br, gzip;q=0.8, deflate", &enc_buf)).?,
    );
    try testing.expectEqual(@as(?[]const u8, null), try sanitize_accept_encoding(null, &enc_buf));
}

test "vault egress case 5: human-only approval gate and redacted audit summary" {
    const gpa = testing.allocator;

    // Only answered_by == .user with non-deny choice approves.
    try testing.expectEqual(
        ApprovalVerdict.approved_once,
        evaluate_approval(.{ .answered_by = .user, .choice = .once }),
    );
    try testing.expectEqual(
        ApprovalVerdict.approved_session,
        evaluate_approval(.{ .answered_by = .user, .choice = .session }),
    );
    try testing.expectEqual(
        ApprovalVerdict.approved_project,
        evaluate_approval(.{ .answered_by = .user, .choice = .project }),
    );
    try testing.expectEqual(
        ApprovalVerdict.denied,
        evaluate_approval(.{ .answered_by = .user, .choice = .deny }),
    );

    const non_human_actors = [_]AnsweredBy{
        .parent_model,
        .auto_full,
        .timeout,
        .cancelled,
        .unattended,
    };
    const all_choices = [_]ApprovalChoice{ .once, .session, .project, .deny };
    for (non_human_actors) |actor| {
        for (all_choices) |choice| {
            try testing.expectEqual(
                ApprovalVerdict.denied,
                evaluate_approval(.{ .answered_by = actor, .choice = choice }),
            );
        }
    }

    // Closed-set enum parsing rejects unknown values.
    try testing.expectEqual(AnsweredBy.user, try parse_answered_by("user"));
    try testing.expectError(error.UnknownEnumValue, parse_answered_by("agent"));
    try testing.expectEqual(ApprovalChoice.project, try parse_approval_choice("project"));
    try testing.expectError(error.UnknownEnumValue, parse_approval_choice("always"));

    // Redacted audit summary includes required fields and zero raw secret bytes.
    const raw_secret = "sk-live-never-in-audit-987654321";
    const chain = [_][]const u8{ "main", "orchestrator", "subagent" };
    const summary = try audit_summary_alloc(gpa, .{
        .credential_id = "stripe_live",
        .owner_kind = .project,
        .owner_id = "proj_alpha",
        .scheme = .https,
        .host = "api.stripe.com",
        .port = 443,
        .placement = .headers_only,
        .caller_chain = &chain,
        .decision = .ask_user,
    });
    defer gpa.free(summary);

    try testing.expect(std.mem.indexOf(u8, summary, "credential_id=stripe_live") != null);
    try testing.expect(std.mem.indexOf(u8, summary, "owner=project:proj_alpha") != null);
    try testing.expect(std.mem.indexOf(u8, summary, "target=https://api.stripe.com:443") != null);
    try testing.expect(std.mem.indexOf(u8, summary, "placement=headers_only") != null);
    try testing.expect(std.mem.indexOf(u8, summary, "decision=ask_user") != null);
    try testing.expect(std.mem.indexOf(u8, summary, "chain=main->orchestrator->subagent") != null);
    try testing.expect(std.mem.indexOf(u8, summary, raw_secret) == null);
}

test "vault egress case 6: all four placements, Layer 1 redactor, and buffer zeroize" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var vault_store = try store.VaultStore.open(gpa, io, try tmp_vault_path(io, &tmp, &path_buf));
    defer vault_store.deinit(gpa);

    const secret_val = "s3cr3t+val/with&chars=1234";
    const allowed = [_]types.HostRule{
        .{ .host = "api.example.com", .port = 443 },
    };
    const all_placements = types.PlacementSet.initMany(&.{
        .headers_only,
        .basic_auth,
        .query,
        .body_json,
    });

    _ = try vault_store.put(gpa, .{
        .credential_id = "all_placements_key",
        .purpose = .egress_secret,
        .owner_kind = .global_user,
        .owner_id = "user_1",
        .secret = secret_val,
        .allowed_hosts = &allowed,
        .allowed_placements = all_placements,
        .now_ms = 1_000,
    });

    var table = handles.HandleTable.init();
    defer table.deinit(gpa);
    const handle = try table.mint(gpa, io, .{
        .run_id = "run_1",
        .credential_id = "all_placements_key",
        .created_at_ms = 1_000,
    });
    const ips = [_]Io.net.IpAddress{public_ip()};

    // 1. headers_only + StreamRedactor scrubbing + outbound zeroize verification.
    {
        const res = try prepare(gpa, &vault_store, &table, .{
            .handle_text = handle.slice(),
            .calling_run_id = "run_1",
            .target_url = "https://API.EXAMPLE.COM/v1/items",
            .resolved_ips = &ips,
            .injection = .{
                .headers_only = .{ .name = "Authorization", .value_prefix = "Bearer " },
            },
            .now_ms = 2_000,
        });
        var p = switch (res) {
            .prepared => |val| val,
            .denied => |d| return std.debug.panic("unexpected denial: {t}", .{d}),
        };
        defer p.deinit(gpa);

        try testing.expectEqualStrings("api.example.com", p.target.host());
        try testing.expectEqual(RedirectBehavior.unhandled, p.redirect_behavior);
        try testing.expectEqualStrings("Authorization", p.injected_header_name);
        try testing.expectEqualStrings("Bearer " ++ secret_val, p.injected_header_value.slice());

        // Zeroize outbound request buffer immediately after transmit and verify all zeros.
        p.zeroize_outbound();
        try testing.expect(std.mem.allEqual(u8, p.injected_header_value.slice(), 0));

        // Layer 1 StreamRedactor remains active and scrubs echoed secret bytes.
        var aw: Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        try p.stream_redactor.feed(
            &p.redactor,
            "echoed token: " ++ secret_val ++ " end",
            &aw.writer,
        );
        try p.stream_redactor.finish(&p.redactor, &aw.writer);
        const redacted = aw.written();
        try testing.expect(std.mem.indexOf(u8, redacted, secret_val) == null);
        try testing.expect(std.mem.indexOf(u8, redacted, redact.REDACTED_MARKER) != null);
    }

    // 2. basic_auth round-trip and invalid username rejection.
    {
        const res = try prepare(gpa, &vault_store, &table, .{
            .handle_text = handle.slice(),
            .calling_run_id = "run_1",
            .target_url = "https://api.example.com/v1/basic",
            .resolved_ips = &ips,
            .injection = .{ .basic_auth = .{ .username = "alice" } },
            .now_ms = 2_000,
        });
        var p = switch (res) {
            .prepared => |val| val,
            .denied => |d| return std.debug.panic("unexpected denial: {t}", .{d}),
        };
        defer p.deinit(gpa);

        try testing.expectEqualStrings("Authorization", p.injected_header_name);
        try testing.expect(std.mem.startsWith(u8, p.injected_header_value.slice(), "Basic "));
        const b64 = p.injected_header_value.slice()["Basic ".len..];
        var decoded_buf: [128]u8 = undefined;
        const decoded_len = try std.base64.standard.Decoder.calcSizeForSlice(b64);
        try std.base64.standard.Decoder.decode(decoded_buf[0..decoded_len], b64);
        try testing.expectEqualStrings("alice:" ++ secret_val, decoded_buf[0..decoded_len]);

        p.zeroize_outbound();
        try testing.expect(std.mem.allEqual(u8, p.injected_header_value.slice(), 0));
    }
    try testing.expectError(
        error.InvalidBasicUsername,
        build_basic_auth_value(gpa, .{ .username = "bad:user" }, secret_val),
    );

    // 3. query round-trip with RFC 3986 percent-encoding.
    {
        const res = try prepare(gpa, &vault_store, &table, .{
            .handle_text = handle.slice(),
            .calling_run_id = "run_1",
            .target_url = "https://api.example.com/v1/search?q=hello",
            .resolved_ips = &ips,
            .injection = .{ .query = .{ .param_name = "api_key" } },
            .now_ms = 2_000,
        });
        var p = switch (res) {
            .prepared => |val| val,
            .denied => |d| return std.debug.panic("unexpected denial: {t}", .{d}),
        };
        defer p.deinit(gpa);

        try testing.expectEqualStrings(
            "https://api.example.com/v1/search?q=hello&api_key=s3cr3t%2Bval%2Fwith%26chars%3D1234",
            p.injected_url.slice(),
        );
        p.zeroize_outbound();
        try testing.expect(std.mem.allEqual(u8, p.injected_url.slice(), 0));
    }

    // 4. body_json round-trip with RFC 6901 JSON Pointer and invalid target guards.
    {
        const res = try prepare(gpa, &vault_store, &table, .{
            .handle_text = handle.slice(),
            .calling_run_id = "run_1",
            .target_url = "https://api.example.com/v1/login",
            .resolved_ips = &ips,
            .injection = .{ .body_json = .{
                .base_json = "{\"auth\":{\"user\":\"bot\"},\"mode\":\"live\"}",
                .json_pointer = "/auth/secret",
            } },
            .now_ms = 2_000,
        });
        var p = switch (res) {
            .prepared => |val| val,
            .denied => |d| return std.debug.panic("unexpected denial: {t}", .{d}),
        };
        defer p.deinit(gpa);

        var parsed = try std.json.parseFromSlice(std.json.Value, gpa, p.injected_body.slice(), .{});
        defer parsed.deinit();
        const auth_obj = parsed.value.object.get("auth").?.object;
        try testing.expectEqualStrings("bot", auth_obj.get("user").?.string);
        try testing.expectEqualStrings(secret_val, auth_obj.get("secret").?.string);

        p.zeroize_outbound();
        try testing.expect(std.mem.allEqual(u8, p.injected_body.slice(), 0));
    }

    // Invalid JSON pointer & non-object / out-of-bounds targets fail closed.
    try testing.expectError(
        error.InvalidJsonPointer,
        build_body_json(
            gpa,
            .{ .base_json = "{}", .json_pointer = "no_leading_slash" },
            secret_val,
        ),
    );
    try testing.expectError(
        error.InvalidJsonPointer,
        build_body_json(gpa, .{ .base_json = "{}", .json_pointer = "/bad~2escape" }, secret_val),
    );
    try testing.expectError(
        error.InvalidJsonPointerTarget,
        build_body_json(gpa, .{ .base_json = "{\"a\":42}", .json_pointer = "/a/b" }, secret_val),
    );
    try testing.expectError(
        error.InvalidJsonPointerTarget,
        build_body_json(
            gpa,
            .{ .base_json = "{\"arr\":[1]}", .json_pointer = "/arr/5" },
            secret_val,
        ),
    );
}

test "vault egress: strict ports, extended internal IPs, literal-IP pinning, q=0, header denylist, audit escaping" {
    const gpa = testing.allocator;

    // 3. Strict digits-only port parsing rejects +, _, whitespace, 0, overflow, >5 digits.
    const bad_port_urls = [_][]const u8{
        "https://api.example.com:+443/v1",
        "https://api.example.com:4_43/v1",
        "https://api.example.com:0/v1",
        "https://api.example.com:65536/v1",
        "https://api.example.com:000443/v1",
        "https://api.example.com: 443/v1",
        "https://api.example.com:443 /v1",
        "https://[::1]:+443/v1",
    };
    for (bad_port_urls) |u| {
        const res = parse_target_url(u);
        try testing.expect(std.meta.isError(res));
    }
    const ok_ep = try parse_target_url("https://api.example.com:8443/v1");
    try testing.expectEqual(@as(u16, 8443), ok_ep.port);

    // 4. Extended internal/special IP ranges refused.
    const extra_internal_ips = [_][]const u8{
        "192.0.0.1", // IETF protocol assignments (192.0.0.0/24)
        "198.18.0.1", // Benchmarking (198.18.0.0/15)
        "198.19.255.254", // Benchmarking upper half
        "2002:c000:0201::1", // 6to4 (2002::/16)
        "2001:0000:4136:e378:8000:63bf:3fff:fdd2", // Teredo (2001:0000::/32)
        "64:ff9b:1::1", // Local-use NAT64 (64:ff9b:1::/48)
        "fec0::1", // Deprecated site-local (fec0::/10)
        "feff::1", // Deprecated site-local upper edge
        "::ffff:192.0.0.1", // IPv4-mapped IETF protocol assignment
        "64:ff9b::198.18.0.1", // Well-known NAT64 wrapping benchmarking IPv4
    };
    for (extra_internal_ips) |ip_str| {
        const parsed = parse_ip_literal(ip_str) orelse return error.TestUnexpectedResult;
        try testing.expect(is_internal_ip(parsed));
    }
    // Core loopback, RFC1918, link-local, CGNAT, multicast, and IPv6 internal ranges.
    const core_internal_ips = [_][]const u8{
        "127.0.0.1",
        "10.0.0.1",
        "172.16.0.1",
        "172.31.255.255",
        "192.168.1.1",
        "169.254.169.254",
        "0.0.0.0",
        "100.64.0.1",
        "224.0.0.1",
        "::1",
        "::",
        "fe80::1",
        "fd00::1",
        "::ffff:127.0.0.1",
        "ff02::1",
    };
    for (core_internal_ips) |ip_str| {
        const parsed = parse_ip_literal(ip_str) orelse return error.TestUnexpectedResult;
        try testing.expect(is_internal_ip(parsed));
    }
    // Public IPs remain allowed (including just outside RFC1918 and CGNAT).
    const public_ips = [_][]const u8{
        "93.184.216.34",
        "172.32.0.1",
        "100.128.0.1",
        "2606:4700::1111",
    };
    for (public_ips) |ip_str| {
        const parsed = parse_ip_literal(ip_str) orelse return error.TestUnexpectedResult;
        try testing.expect(!is_internal_ip(parsed));
    }

    // 5. Literal-IP target pinning: resolved_ips must match the exact literal IP.
    const literal_pub_rule: types.HostRule = .{ .host = "93.184.216.34", .port = 443 };
    const matched_ip = [_]Io.net.IpAddress{public_ip()};
    const mismatched_pub = [_]Io.net.IpAddress{Io.net.IpAddress.parseIp4("1.1.1.1", 0) catch unreachable};
    const mixed_pub = [_]Io.net.IpAddress{
        public_ip(),
        Io.net.IpAddress.parseIp4("1.1.1.1", 0) catch unreachable,
    };
    try testing.expectEqual(
        types.EgressDecision.allow,
        validate_resolved_ips(literal_pub_rule, &matched_ip),
    );
    try testing.expectEqual(
        types.EgressDecision.deny_internal_address,
        validate_resolved_ips(literal_pub_rule, &mismatched_pub),
    );
    try testing.expectEqual(
        types.EgressDecision.deny_internal_address,
        validate_resolved_ips(literal_pub_rule, &mixed_pub),
    );

    // 6. Accept-Encoding ;q=0 handling skips disabled tokens.
    var ae_buf: [ACCEPT_ENCODING_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings(
        "deflate",
        (try sanitize_accept_encoding("gzip;q=0, deflate;q=0.5", &ae_buf)).?,
    );
    try testing.expectEqualStrings(
        "identity",
        (try sanitize_accept_encoding("gzip;q=0.000, deflate; q=0.0, br", &ae_buf)).?,
    );
    try testing.expectEqualStrings(
        "gzip",
        (try sanitize_accept_encoding("gzip;q=1.0, deflate;q=0", &ae_buf)).?,
    );

    // 7. Header name denylist refuses hop-by-hop and structural headers (case-insensitive).
    const forbidden_headers = [_][]const u8{
        "Host",
        "host",
        "Content-Length",
        "Transfer-Encoding",
        "Connection",
        "Upgrade",
        "TE",
        "Trailer",
        "Proxy-Authorization",
        "Cookie",
        "cOoKiE",
    };
    for (forbidden_headers) |hdr| {
        try testing.expect(is_forbidden_injection_header(hdr));
        try testing.expectError(
            error.InvalidHeaderName,
            build_header_value(gpa, .{ .name = hdr }, "secret-val"),
        );
        try testing.expectError(
            error.InvalidHeaderName,
            build_basic_auth_value(gpa, .{ .username = "u", .header_name = hdr }, "secret-val"),
        );
    }
    try testing.expect(!is_forbidden_injection_header("Authorization"));

    // 8. Audit summary escapes CR/LF/NUL/control/whitespace to prevent log injection.
    const forged_chain = [_][]const u8{ "main", "evil\nhop\r\ndecision=allow" };
    const audit = try audit_summary_alloc(gpa, .{
        .credential_id = "cred\nid=fake",
        .owner_kind = .project,
        .owner_id = "owner\r\nforged",
        .scheme = .https,
        .host = "api.example.com\x00evil",
        .port = 443,
        .placement = .headers_only,
        .caller_chain = &forged_chain,
        .decision = .deny_host_not_allowed,
    });
    defer gpa.free(audit);

    try testing.expect(std.mem.indexOfScalar(u8, audit, '\n') == null);
    try testing.expect(std.mem.indexOfScalar(u8, audit, '\r') == null);
    try testing.expect(std.mem.indexOfScalar(u8, audit, 0) == null);
    try testing.expect(std.mem.indexOf(u8, audit, "cred\\x0aid=fake") != null);
    try testing.expect(std.mem.indexOf(u8, audit, "owner\\x0d\\x0aforged") != null);
    try testing.expect(std.mem.indexOf(u8, audit, "api.example.com\\x00evil") != null);
    try testing.expect(std.mem.indexOf(u8, audit, "evil\\x0ahop\\x0d\\x0adecision=allow") != null);
}
