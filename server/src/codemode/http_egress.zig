//! Typed codemode `http{}` egress adapter over `server/src/vault/egress.zig` and
//! `server/src/vault/redact.zig`.
//!
//! Security invariants:
//! 1. Request fields, schemes, methods, URLs, and opaque credential handles are validated
//!    strictly before any vault lookup or secret unseal.
//! 2. Secrets are injected only at egress via `vault.egress.prepare` after handle, host,
//!    scheme, IP, placement, and optional human-only approval checks pass.
//! 3. Credentialed requests always enforce `redirect_behavior = .unhandled` and sanitized
//!    `Accept-Encoding`.
//! 4. Response headers and streamed response bodies are redacted through `vault.redact`
//!    (`StreamRedactor` and `redact_http_headers`) before truncation or return to Lua.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const vault = @import("../vault/root.zig");

/// Default outbound request timeout in milliseconds.
pub const DEFAULT_TIMEOUT_MS: u32 = 30_000;
/// Minimum allowed outbound request timeout in milliseconds.
pub const MIN_TIMEOUT_MS: u32 = 100;
/// Maximum allowed outbound request timeout in milliseconds.
pub const MAX_TIMEOUT_MS: u32 = 120_000;
/// Default maximum response body bytes returned to Lua.
pub const DEFAULT_MAX_RESPONSE_BYTES: usize = 256 * 1024;
/// Hard ceiling on response body bytes returned to Lua.
pub const MAX_RESPONSE_BYTES_CAP: usize = 4 * 1024 * 1024;
/// Hard ceiling on decompressed response bytes scanned by Layer 1 redaction.
pub const MAX_DECOMPRESSED_BYTES: usize = vault.redact.DECOMPRESS_BYTES_MAX_DEFAULT;
/// Maximum URL length accepted by `http{}`.
pub const MAX_URL_BYTES: usize = 8192;
/// Maximum request body bytes accepted by `http{}`.
pub const MAX_BODY_BYTES: usize = 4 * 1024 * 1024;
/// Maximum number of non-secret request headers.
pub const MAX_HEADERS: usize = 64;
/// Maximum number of non-secret query parameters.
pub const MAX_QUERY_PARAMS: usize = 64;
/// Maximum number of credential bindings per request.
pub const MAX_CREDENTIAL_BINDINGS: usize = 4;
/// Maximum number of response headers retained on `HttpResponse`.
pub const MAX_RESPONSE_HEADERS: usize = 128;
/// Maximum byte length of a single raw enum token before parsing.
const MAX_ENUM_TOKEN_BYTES: usize = 16;

/// Closed-set HTTP methods accepted by codemode `http{}`.
pub const HttpMethod = enum(u8) {
    get,
    post,
    put,
    patch,
    delete,
    head,

    pub fn allows_body(self: HttpMethod) bool {
        return switch (self) {
            .get, .head => false,
            .post, .put, .patch, .delete => true,
        };
    }

    pub fn wire_name(self: HttpMethod) []const u8 {
        return switch (self) {
            .get => "GET",
            .post => "POST",
            .put => "PUT",
            .patch => "PATCH",
            .delete => "DELETE",
            .head => "HEAD",
        };
    }
};

/// Closed-set request body encoding kinds.
pub const BodyKind = enum(u8) {
    none,
    text,
    json,
    form,

    pub fn default_content_type(self: BodyKind) ?[]const u8 {
        return switch (self) {
            .none => null,
            .text => "text/plain; charset=utf-8",
            .json => "application/json",
            .form => "application/x-www-form-urlencoded",
        };
    }
};

/// Closed-set credential injection placements exposed to codemode `http{}`.
pub const AuthPlacement = enum(u8) {
    header,
    query,
    body_json,

    /// Maps cleanly onto the vault's `FillPlacement` closed enum.
    pub fn to_fill_placement(self: AuthPlacement) vault.FillPlacement {
        return switch (self) {
            .header => .headers_only,
            .query => .query,
            .body_json => .body_json,
        };
    }
};

pub const ParseEnumError = error{
    UnknownHttpMethod,
    UnknownBodyKind,
    UnknownAuthPlacement,
};

/// Parses a closed-set `HttpMethod` (case-insensitive ASCII, rejecting unknown methods).
pub fn parse_http_method(raw: []const u8) error{UnknownHttpMethod}!HttpMethod {
    if (raw.len == 0 or raw.len > MAX_ENUM_TOKEN_BYTES) return error.UnknownHttpMethod;
    var lower: [MAX_ENUM_TOKEN_BYTES]u8 = undefined;
    for (raw, 0..) |c, i| lower[i] = std.ascii.toLower(c);
    return std.meta.stringToEnum(HttpMethod, lower[0..raw.len]) orelse error.UnknownHttpMethod;
}

/// Parses a closed-set `BodyKind` string (`none`, `text`, `json`, `form`).
pub fn parse_body_kind(raw: []const u8) error{UnknownBodyKind}!BodyKind {
    return std.meta.stringToEnum(BodyKind, raw) orelse error.UnknownBodyKind;
}

/// Parses a closed-set `AuthPlacement` string (`header`, `query`, `body_json`).
pub fn parse_auth_placement(raw: []const u8) error{UnknownAuthPlacement}!AuthPlacement {
    return std.meta.stringToEnum(AuthPlacement, raw) orelse error.UnknownAuthPlacement;
}

/// One HTTP header or query parameter pair.
pub const KeyValue = struct {
    name: []const u8,
    value: []const u8,
};

/// Typed HTTP request body payload.
pub const RequestBody = struct {
    kind: BodyKind = .none,
    content: []const u8 = "",
};

/// Typed credential binding referencing an opaque vault handle (`ymir_cred_<32 hex>`).
pub const CredentialBinding = struct {
    handle: []const u8,
    placement: AuthPlacement = .header,
    /// Header name for `.header`, param name for `.query`, RFC 6901 JSON Pointer for `.body_json`.
    target: []const u8,
    /// Optional prefix for `.header` placement (e.g. `"Bearer "`).
    value_prefix: []const u8 = "",
};

/// Validated codemode `http{}` request.
pub const HttpRequest = struct {
    url: []const u8,
    method: HttpMethod = .get,
    headers: []const KeyValue = &.{},
    query: []const KeyValue = &.{},
    body: RequestBody = .{},
    credential_bindings: []const CredentialBinding = &.{},
    timeout_ms: u32 = DEFAULT_TIMEOUT_MS,
    max_response_bytes: usize = DEFAULT_MAX_RESPONSE_BYTES,
};

/// Raw string-typed binding input from a Lua table edge before closed-enum parsing.
pub const RawCredentialBinding = struct {
    handle: []const u8,
    placement: []const u8 = "header",
    target: []const u8,
    value_prefix: []const u8 = "",
};

/// Raw string-typed HTTP request input from a Lua table edge.
pub const RawHttpRequest = struct {
    url: []const u8,
    method: []const u8 = "get",
    headers: []const KeyValue = &.{},
    query: []const KeyValue = &.{},
    body_kind: []const u8 = "none",
    body_content: []const u8 = "",
    credential_bindings: []const RawCredentialBinding = &.{},
    timeout_ms: u32 = DEFAULT_TIMEOUT_MS,
    max_response_bytes: usize = DEFAULT_MAX_RESPONSE_BYTES,
};

/// Owned redacted HTTP response returned to Lua.
pub const HttpResponse = struct {
    ok: bool,
    status: u16,
    headers: []KeyValue,
    body: []u8,
    truncated: bool,
    redacted: bool,
    text: []u8,

    pub fn deinit(self: *HttpResponse, gpa: Allocator) void {
        for (self.headers) |hdr| {
            if (hdr.name.len > 0) gpa.free(hdr.name);
            if (hdr.value.len > 0) gpa.free(hdr.value);
        }
        if (self.headers.len > 0) gpa.free(self.headers);
        if (self.body.len > 0) gpa.free(self.body);
        if (self.text.len > 0) gpa.free(self.text);
        self.* = undefined;
    }
};

/// Closed-set validation failure codes for `http{}` requests.
pub const ValidationErrorCode = enum(u8) {
    unknown_method,
    unknown_body_kind,
    unknown_auth_placement,
    invalid_url,
    unsupported_scheme,
    userinfo_forbidden,
    body_not_allowed_for_method,
    body_too_large,
    invalid_body,
    invalid_json_body,
    invalid_header,
    invalid_query_param,
    invalid_credential_handle,
    invalid_credential_target,
    duplicate_credential_target,
    too_many_credential_bindings,
    invalid_timeout,
    invalid_max_response_bytes,
};

/// Actionable validation error with `Error: ... / Next step: ...` guidance.
pub const ValidationFailure = struct {
    code: ValidationErrorCode,
    message: []u8,

    pub fn deinit(self: *ValidationFailure, gpa: Allocator) void {
        if (self.message.len > 0) gpa.free(self.message);
        self.* = undefined;
    }
};

/// Owned parsed `HttpRequest` produced from `RawHttpRequest`.
pub const ParsedRequest = struct {
    request: HttpRequest,
    owned_bindings: []CredentialBinding,

    pub fn deinit(self: *ParsedRequest, gpa: Allocator) void {
        if (self.owned_bindings.len > 0) gpa.free(self.owned_bindings);
        self.* = undefined;
    }
};

/// Result of `parse_request`.
pub const ParseOutcome = union(enum) {
    ok: ParsedRequest,
    invalid: ValidationFailure,

    pub fn deinit(self: *ParseOutcome, gpa: Allocator) void {
        switch (self.*) {
            .ok => |*p| p.deinit(gpa),
            .invalid => |*f| f.deinit(gpa),
        }
    }
};

/// Result of `validate_request`.
pub const ValidateOutcome = union(enum) {
    ok: vault.TargetEndpoint,
    invalid: ValidationFailure,

    pub fn deinit(self: *ValidateOutcome, gpa: Allocator) void {
        switch (self.*) {
            .ok => {},
            .invalid => |*f| f.deinit(gpa),
        }
    }
};

fn make_failure(
    gpa: Allocator,
    code: ValidationErrorCode,
    err_detail: []const u8,
    next_step: []const u8,
) Allocator.Error!ValidationFailure {
    const msg = try std.fmt.allocPrint(gpa, "Error: {s}\nNext step: {s}", .{
        err_detail,
        next_step,
    });
    return .{ .code = code, .message = msg };
}

fn is_valid_query_name(name: []const u8) bool {
    if (name.len == 0 or name.len > vault.egress.QUERY_PARAM_BYTES_MAX) return false;
    for (name) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~';
        if (!ok) return false;
    }
    return true;
}

fn is_valid_query_value(val: []const u8) bool {
    for (val) |c| {
        if (c == '\r' or c == '\n' or c == 0) return false;
    }
    return true;
}

fn is_valid_json_document(gpa: Allocator, raw: []const u8) Allocator.Error!bool {
    if (raw.len == 0) return false;
    var parsed = std.json.parseFromSlice(std.json.Value, gpa, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    parsed.deinit();
    return true;
}

fn is_valid_json_pointer_syntax(pointer: []const u8) bool {
    if (pointer.len == 0 or pointer.len > vault.egress.JSON_POINTER_BYTES_MAX) return false;
    if (pointer[0] != '/') return false;
    var depth: usize = 0;
    var i: usize = 1;
    while (i < pointer.len) : (i += 1) {
        if (pointer[i] == '/') {
            depth += 1;
            if (depth >= vault.egress.JSON_POINTER_DEPTH_MAX) return false;
        } else if (pointer[i] == '~') {
            if (i + 1 >= pointer.len) return false;
            const next = pointer[i + 1];
            if (next != '0' and next != '1') return false;
            i += 1;
        }
    }
    return true;
}

fn bindings_conflict(a: CredentialBinding, b: CredentialBinding) bool {
    if (a.placement != b.placement) return false;
    return switch (a.placement) {
        .header => std.ascii.eqlIgnoreCase(a.target, b.target),
        .query, .body_json => std.mem.eql(u8, a.target, b.target),
    };
}

/// Strictly validates a typed `HttpRequest`, returning `TargetEndpoint` or an
/// `Error: ... / Next step: ...` failure. Runs before any vault lookup or network I/O.
pub fn validate_request(gpa: Allocator, req: HttpRequest) Allocator.Error!ValidateOutcome {
    if (req.url.len == 0 or req.url.len > MAX_URL_BYTES) {
        return .{ .invalid = try make_failure(
            gpa,
            .invalid_url,
            "http{} requires a non-empty URL within 8192 bytes.",
            "pass url=\"https://api.example.com/path\" to http{}.",
        ) };
    }

    const endpoint = vault.egress.parse_target_url(req.url) catch |err| switch (err) {
        error.UnsupportedScheme => return .{ .invalid = try make_failure(
            gpa,
            .unsupported_scheme,
            "http{} only supports https:// or http:// URLs.",
            "replace the URL scheme with https:// (plain http:// requires explicit host approval).",
        ) },
        error.UserinfoForbidden => return .{ .invalid = try make_failure(
            gpa,
            .userinfo_forbidden,
            "URL userinfo (user:pass@host) is forbidden in http{}.",
            "remove credentials from the URL and pass an opaque handle in " ++
                "credential_bindings.",
        ) },
        else => return .{ .invalid = try make_failure(
            gpa,
            .invalid_url,
            "http{} received a malformed URL (invalid host, port, fragment, or control byte).",
            "pass a clean URL like \"https://api.example.com/v1/items\" " ++
                "without #fragment or spaces.",
        ) },
    };

    if (req.timeout_ms < MIN_TIMEOUT_MS or req.timeout_ms > MAX_TIMEOUT_MS) {
        return .{ .invalid = try make_failure(
            gpa,
            .invalid_timeout,
            "timeout_ms is out of bounds (must be 100..120000 ms).",
            "set timeout_ms between 100 and 120000, or omit it for the 30000 ms default.",
        ) };
    }

    if (req.max_response_bytes == 0 or req.max_response_bytes > MAX_RESPONSE_BYTES_CAP) {
        return .{ .invalid = try make_failure(
            gpa,
            .invalid_max_response_bytes,
            "max_response_bytes must be between 1 and 4194304 bytes.",
            "omit max_response_bytes for the 262144-byte default or pick a value within the cap.",
        ) };
    }

    if (!req.method.allows_body() and req.body.kind != .none) {
        return .{ .invalid = try make_failure(
            gpa,
            .body_not_allowed_for_method,
            "GET and HEAD requests cannot carry a request body.",
            "use method=\"post\"/\"put\"/\"patch\" for a body, or set body_kind=\"none\".",
        ) };
    }

    if (req.body.content.len > MAX_BODY_BYTES) {
        return .{ .invalid = try make_failure(
            gpa,
            .body_too_large,
            "request body exceeds the 4 MiB limit.",
            "reduce the request payload size below 4194304 bytes.",
        ) };
    }

    if (req.body.kind == .none and req.body.content.len > 0) {
        return .{ .invalid = try make_failure(
            gpa,
            .invalid_body,
            "body content was provided while body kind is 'none'.",
            "set body kind to 'json', 'text', or 'form', or omit body content.",
        ) };
    }

    if (req.body.kind == .json) {
        if (!try is_valid_json_document(gpa, req.body.content)) {
            return .{ .invalid = try make_failure(
                gpa,
                .invalid_json_body,
                "request body is not valid JSON.",
                "pass a valid JSON object/array string when body kind is 'json'.",
            ) };
        }
    }

    if (req.headers.len > MAX_HEADERS) {
        return .{ .invalid = try make_failure(
            gpa,
            .invalid_header,
            "too many request headers (max 64).",
            "keep request headers to at most 64 entries.",
        ) };
    }
    for (req.headers) |hdr| {
        if (!vault.egress.is_valid_http_token(hdr.name) or
            !vault.egress.is_valid_header_value(hdr.value))
        {
            return .{ .invalid = try make_failure(
                gpa,
                .invalid_header,
                "request contains an invalid header name or control characters in a header value.",
                "use RFC 9110 header names without whitespace and values without CR/LF/NUL.",
            ) };
        }
    }

    if (req.query.len > MAX_QUERY_PARAMS) {
        return .{ .invalid = try make_failure(
            gpa,
            .invalid_query_param,
            "too many query parameters (max 64).",
            "keep query parameters to at most 64 entries.",
        ) };
    }
    for (req.query) |qp| {
        if (!is_valid_query_name(qp.name) or !is_valid_query_value(qp.value)) {
            return .{ .invalid = try make_failure(
                gpa,
                .invalid_query_param,
                "invalid query parameter name or control byte in value.",
                "use alphanumeric/._~- query names and values free of CR/LF/NUL.",
            ) };
        }
    }

    if (req.credential_bindings.len > MAX_CREDENTIAL_BINDINGS) {
        return .{ .invalid = try make_failure(
            gpa,
            .too_many_credential_bindings,
            "too many credential_bindings on one http{} request (max 4).",
            "attach at most 4 opaque credential handles per request.",
        ) };
    }

    for (req.credential_bindings, 0..) |binding, idx| {
        _ = vault.handles.parse_handle(binding.handle) catch {
            return .{ .invalid = try make_failure(
                gpa,
                .invalid_credential_handle,
                "invalid credential handle syntax (raw secrets are rejected; " ++
                    "expected ymir_cred_<32 lowercase hex>).",
                "obtain an opaque handle from the vault grant table and pass it in " ++
                    "credential_bindings.",
            ) };
        };

        switch (binding.placement) {
            .header => {
                if (!vault.egress.is_valid_http_token(binding.target) or
                    vault.egress.is_forbidden_injection_header(binding.target) or
                    !vault.egress.is_valid_header_value(binding.value_prefix))
                {
                    return .{ .invalid = try make_failure(
                        gpa,
                        .invalid_credential_target,
                        "invalid or forbidden credential header target or value_prefix.",
                        "target an allowed header such as \"Authorization\" or \"X-API-Key\".",
                    ) };
                }
            },
            .query => {
                if (!is_valid_query_name(binding.target)) {
                    return .{ .invalid = try make_failure(
                        gpa,
                        .invalid_credential_target,
                        "invalid query parameter name for credential binding.",
                        "set target to a valid query parameter name like \"api_key\".",
                    ) };
                }
            },
            .body_json => {
                if (req.body.kind != .json or !is_valid_json_pointer_syntax(binding.target)) {
                    return .{ .invalid = try make_failure(
                        gpa,
                        .invalid_credential_target,
                        "body_json binding requires a JSON body and an RFC 6901 pointer.",
                        "set body kind to 'json' and target to a pointer like \"/auth/token\".",
                    ) };
                }
            },
        }

        for (req.credential_bindings[0..idx]) |prev| {
            if (bindings_conflict(prev, binding)) {
                return .{ .invalid = try make_failure(
                    gpa,
                    .duplicate_credential_target,
                    "two credential_bindings target the same header, query parameter, or pointer.",
                    "remove duplicate targets in credential_bindings.",
                ) };
            }
        }
    }

    return .{ .ok = endpoint };
}

/// Parses raw Lua-edge string fields into closed enums and strictly validates the request.
pub fn parse_request(gpa: Allocator, raw: RawHttpRequest) Allocator.Error!ParseOutcome {
    const method = parse_http_method(raw.method) catch {
        return .{ .invalid = try make_failure(
            gpa,
            .unknown_method,
            "unknown HTTP method (allowed: get, post, put, patch, delete, head).",
            "set method to one of: \"get\", \"post\", \"put\", \"patch\", \"delete\", \"head\".",
        ) };
    };

    const body_kind = parse_body_kind(raw.body_kind) catch {
        return .{ .invalid = try make_failure(
            gpa,
            .unknown_body_kind,
            "unknown request body kind (allowed: none, text, json, form).",
            "set body_kind to one of: \"none\", \"text\", \"json\", \"form\".",
        ) };
    };

    if (raw.credential_bindings.len > MAX_CREDENTIAL_BINDINGS) {
        return .{ .invalid = try make_failure(
            gpa,
            .too_many_credential_bindings,
            "too many credential_bindings on one http{} request (max 4).",
            "attach at most 4 opaque credential handles per request.",
        ) };
    }

    const bindings: []CredentialBinding = if (raw.credential_bindings.len > 0)
        try gpa.alloc(CredentialBinding, raw.credential_bindings.len)
    else
        &.{};
    errdefer if (bindings.len > 0) gpa.free(bindings);

    for (raw.credential_bindings, 0..) |rb, idx| {
        const placement = parse_auth_placement(rb.placement) catch {
            if (bindings.len > 0) gpa.free(bindings);
            return .{ .invalid = try make_failure(
                gpa,
                .unknown_auth_placement,
                "unknown credential placement (allowed: header, query, body_json).",
                "set placement to \"header\", \"query\", or \"body_json\".",
            ) };
        };
        bindings[idx] = .{
            .handle = rb.handle,
            .placement = placement,
            .target = rb.target,
            .value_prefix = rb.value_prefix,
        };
    }

    const typed: HttpRequest = .{
        .url = raw.url,
        .method = method,
        .headers = raw.headers,
        .query = raw.query,
        .body = .{ .kind = body_kind, .content = raw.body_content },
        .credential_bindings = bindings,
        .timeout_ms = raw.timeout_ms,
        .max_response_bytes = raw.max_response_bytes,
    };

    const validated = try validate_request(gpa, typed);
    switch (validated) {
        .ok => return .{ .ok = .{
            .request = typed,
            .owned_bindings = bindings,
        } },
        .invalid => |failure| {
            if (bindings.len > 0) gpa.free(bindings);
            return .{ .invalid = failure };
        },
    }
}

/// One secret-bearing header injected at egress. Value is zeroized on outbound release/deinit.
pub const InjectedHeader = struct {
    name: []u8,
    value: vault.SecretBuf,

    pub fn zeroize(self: *InjectedHeader) void {
        self.value.zeroize();
    }

    pub fn deinit(self: *InjectedHeader, gpa: Allocator) void {
        self.value.deinit(gpa);
        if (self.name.len > 0) gpa.free(self.name);
        self.* = undefined;
    }
};

/// Context supplied by the host runtime for fail-closed vault egress preparation.
pub const EgressContext = struct {
    calling_run_id: []const u8,
    resolved_ips: []const Io.net.IpAddress,
    now_ms: i64,
    /// When true, requires an explicit human-only approval answer (`answered_by == .user`).
    require_approval: bool = false,
    approval_answer: ?vault.ApprovalAnswer = null,
    grant_allowed_hosts: ?[]const vault.HostRule = null,
    grant_allowed_placements: ?vault.PlacementSet = null,
    grant_expires_at_ms: i64 = 0,
};

/// Prepared outbound HTTP request with zeroizing secret buffers and live Layer 1 redactors.
pub const PreparedHttpEgress = struct {
    method: HttpMethod,
    target: vault.TargetEndpoint,
    resolved_ip: ?Io.net.IpAddress,
    redirect_behavior: vault.RedirectBehavior,
    accept_encoding: ?[]u8,
    outbound_url: vault.SecretBuf,
    outbound_body: vault.SecretBuf,
    injected_headers: []InjectedHeader,
    prepared_bindings: []vault.PreparedEgress,
    timeout_ms: u32,
    max_response_bytes: usize,

    /// Zeroizes all outbound secret material immediately after socket transmission while keeping
    /// the Layer 1 redactors alive to scrub the upstream response.
    pub fn zeroize_outbound(self: *PreparedHttpEgress) void {
        self.outbound_url.zeroize();
        self.outbound_body.zeroize();
        for (self.injected_headers) |*hdr| hdr.zeroize();
        for (self.prepared_bindings) |*pb| pb.zeroize_outbound();
    }

    pub fn deinit(self: *PreparedHttpEgress, gpa: Allocator) void {
        self.zeroize_outbound();
        self.outbound_url.deinit(gpa);
        self.outbound_body.deinit(gpa);
        for (self.injected_headers) |*hdr| hdr.deinit(gpa);
        if (self.injected_headers.len > 0) gpa.free(self.injected_headers);
        for (self.prepared_bindings) |*pb| pb.deinit(gpa);
        if (self.prepared_bindings.len > 0) gpa.free(self.prepared_bindings);
        if (self.accept_encoding) |enc| gpa.free(enc);
        self.* = undefined;
    }
};

/// Denial result returned by `prepare_egress` with zero raw secret bytes.
pub const EgressDenial = struct {
    decision: vault.EgressDecision,
    message: []u8,

    pub fn deinit(self: *EgressDenial, gpa: Allocator) void {
        if (self.message.len > 0) gpa.free(self.message);
        self.* = undefined;
    }
};

/// Outcome of `prepare_egress`.
pub const PrepareHttpOutcome = union(enum) {
    prepared: PreparedHttpEgress,
    invalid: ValidationFailure,
    denied: EgressDenial,

    pub fn deinit(self: *PrepareHttpOutcome, gpa: Allocator) void {
        switch (self.*) {
            .prepared => |*p| p.deinit(gpa),
            .invalid => |*f| f.deinit(gpa),
            .denied => |*d| d.deinit(gpa),
        }
    }
};

pub const PrepareHttpError = vault.egress.PrepareError;

fn denial_next_step(decision: vault.EgressDecision) []const u8 {
    return switch (decision) {
        .allow => "retry the request.",
        .ask_user => "request explicit human approval for this credential and host.",
        .deny_no_grant => "mint or delegate a credential handle bound to this run.",
        .deny_revoked => "rotate or replace the revoked credential before retrying.",
        .deny_expired => "renew the expired credential grant before retrying.",
        .deny_host_not_allowed => "verify target host and port are in the allowlist.",
        .deny_placement_not_allowed => "use an allowed placement (default: header).",
        .deny_insecure_scheme => "switch the target URL to https://.",
        .deny_internal_address => "target a public endpoint; internal/metadata IPs are blocked.",
        .deny_chain_depth => "reduce subagent delegation depth before requesting credentials.",
    };
}

fn format_denial(gpa: Allocator, decision: vault.EgressDecision) Allocator.Error!EgressDenial {
    const msg = try std.fmt.allocPrint(
        gpa,
        "Error: vault egress denied ({s}).\nNext step: {s}",
        .{ @tagName(decision), denial_next_step(decision) },
    );
    return .{ .decision = decision, .message = msg };
}

fn append_percent_encoded(
    gpa: Allocator,
    out: *std.ArrayListUnmanaged(u8),
    value: []const u8,
) Allocator.Error!void {
    const hex = "0123456789ABCDEF";
    for (value) |c| {
        const unreserved = std.ascii.isAlphanumeric(c) or
            c == '-' or c == '.' or c == '_' or c == '~';
        if (unreserved) {
            try out.append(gpa, c);
        } else {
            try out.appendSlice(gpa, &.{ '%', hex[c >> 4], hex[c & 0x0f] });
        }
    }
}

fn build_base_url_with_query(
    gpa: Allocator,
    base_url: []const u8,
    query: []const KeyValue,
) Allocator.Error!vault.SecretBuf {
    if (query.len == 0) return try vault.SecretBuf.copy(gpa, base_url);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(gpa);

    try out.appendSlice(gpa, base_url);
    var has_query = std.mem.indexOfScalar(u8, base_url, '?') != null;
    for (query) |qp| {
        if (!has_query) {
            try out.append(gpa, '?');
            has_query = true;
        } else if (out.items[out.items.len - 1] != '?' and out.items[out.items.len - 1] != '&') {
            try out.append(gpa, '&');
        }
        try out.appendSlice(gpa, qp.name);
        try out.append(gpa, '=');
        try append_percent_encoded(gpa, &out, qp.value);
    }

    return try vault.SecretBuf.copy(gpa, out.items);
}

fn find_header_value(headers: []const KeyValue, name: []const u8) ?[]const u8 {
    for (headers) |hdr| {
        if (std.ascii.eqlIgnoreCase(hdr.name, name)) return hdr.value;
    }
    return null;
}

/// Validates `req`, enforces optional human-only approval, and prepares credentialed egress
/// through `vault.egress.prepare` so secrets are injected only at egress.
pub fn prepare_egress(
    gpa: Allocator,
    vault_store: *vault.VaultStore,
    handle_table: *const vault.HandleTable,
    req: HttpRequest,
    ctx: EgressContext,
) PrepareHttpError!PrepareHttpOutcome {
    const validated = try validate_request(gpa, req);
    const target = switch (validated) {
        .ok => |ep| ep,
        .invalid => |fail| return .{ .invalid = fail },
    };

    if (req.credential_bindings.len > 0 and ctx.require_approval) {
        const answer = ctx.approval_answer orelse {
            return .{ .denied = try format_denial(gpa, .ask_user) };
        };
        const verdict = vault.egress.evaluate_approval(answer);
        if (verdict == .denied) {
            return .{ .denied = try format_denial(gpa, .ask_user) };
        }
    }

    const req_accept_enc = find_header_value(req.headers, "Accept-Encoding");
    var accept_buf: [vault.egress.ACCEPT_ENCODING_BYTES_MAX]u8 = undefined;
    const sanitized_enc = try vault.egress.sanitize_accept_encoding(req_accept_enc, &accept_buf);
    const owned_accept_enc: ?[]u8 = if (sanitized_enc) |s| try gpa.dupe(u8, s) else null;
    errdefer if (owned_accept_enc) |s| gpa.free(s);

    var outbound_url = try build_base_url_with_query(gpa, req.url, req.query);
    errdefer outbound_url.deinit(gpa);

    var outbound_body = try vault.SecretBuf.copy(gpa, req.body.content);
    errdefer outbound_body.deinit(gpa);

    var injected_headers: std.ArrayListUnmanaged(InjectedHeader) = .empty;
    errdefer {
        for (injected_headers.items) |*h| h.deinit(gpa);
        injected_headers.deinit(gpa);
    }

    var prepared_bindings: std.ArrayListUnmanaged(vault.PreparedEgress) = .empty;
    errdefer {
        for (prepared_bindings.items) |*pb| pb.deinit(gpa);
        prepared_bindings.deinit(gpa);
    }

    var resolved_ip: ?Io.net.IpAddress = if (ctx.resolved_ips.len > 0)
        ctx.resolved_ips[0]
    else
        null;

    for (req.credential_bindings) |binding| {
        const injection: vault.InjectionSpec = switch (binding.placement) {
            .header => .{ .headers_only = .{
                .name = binding.target,
                .value_prefix = binding.value_prefix,
            } },
            .query => .{ .query = .{ .param_name = binding.target } },
            .body_json => .{ .body_json = .{
                .base_json = outbound_body.slice(),
                .json_pointer = binding.target,
            } },
        };

        const res = try vault.egress.prepare(gpa, vault_store, handle_table, .{
            .handle_text = binding.handle,
            .calling_run_id = ctx.calling_run_id,
            .target_url = outbound_url.slice(),
            .resolved_ips = ctx.resolved_ips,
            .injection = injection,
            .now_ms = ctx.now_ms,
            .accept_encoding = req_accept_enc,
            .grant_allowed_hosts = ctx.grant_allowed_hosts,
            .grant_allowed_placements = ctx.grant_allowed_placements,
            .grant_expires_at_ms = ctx.grant_expires_at_ms,
        });

        var pb = switch (res) {
            .prepared => |val| val,
            .denied => |decision| {
                // Cleanup all accumulated state before returning denial.
                outbound_url.deinit(gpa);
                outbound_body.deinit(gpa);
                for (injected_headers.items) |*h| h.deinit(gpa);
                injected_headers.deinit(gpa);
                for (prepared_bindings.items) |*existing| existing.deinit(gpa);
                prepared_bindings.deinit(gpa);
                if (owned_accept_enc) |s| gpa.free(s);
                return .{ .denied = try format_denial(gpa, decision) };
            },
        };
        errdefer pb.deinit(gpa);

        resolved_ip = pb.resolved_ip;
        switch (binding.placement) {
            .header => {
                const name_copy = try gpa.dupe(u8, pb.injected_header_name);
                errdefer gpa.free(name_copy);
                const val_copy = try vault.SecretBuf.copy(gpa, pb.injected_header_value.slice());
                try injected_headers.append(gpa, .{ .name = name_copy, .value = val_copy });
            },
            .query => {
                const next_url = try vault.SecretBuf.copy(gpa, pb.injected_url.slice());
                outbound_url.deinit(gpa);
                outbound_url = next_url;
            },
            .body_json => {
                const next_body = try vault.SecretBuf.copy(gpa, pb.injected_body.slice());
                outbound_body.deinit(gpa);
                outbound_body = next_body;
            },
        }
        // Zeroize duplicate secret material inside `pb` immediately; keep `pb` redactors alive.
        pb.zeroize_outbound();
        try prepared_bindings.append(gpa, pb);
    }

    const redirect_behavior: vault.RedirectBehavior = if (req.credential_bindings.len > 0)
        .unhandled
    else
        .follow;

    return .{ .prepared = .{
        .method = req.method,
        .target = target,
        .resolved_ip = resolved_ip,
        .redirect_behavior = redirect_behavior,
        .accept_encoding = owned_accept_enc,
        .outbound_url = outbound_url,
        .outbound_body = outbound_body,
        .injected_headers = try injected_headers.toOwnedSlice(gpa),
        .prepared_bindings = try prepared_bindings.toOwnedSlice(gpa),
        .timeout_ms = req.timeout_ms,
        .max_response_bytes = req.max_response_bytes,
    } };
}

/// Raw upstream response fed into `redact_response` (supports streamed chunks for testing/IO).
pub const RawHttpResponse = struct {
    status: u16,
    headers: []const KeyValue = &.{},
    body_chunks: []const []const u8 = &.{},
    content_encoding: ?[]const u8 = null,
};

pub const RedactResponseError = Allocator.Error ||
    Io.Writer.Error ||
    vault.redact.HeaderError ||
    vault.redact.ParseEncodingError ||
    vault.redact.DecodeStreamError;

fn redact_text_through_bindings(
    gpa: Allocator,
    bindings: []const vault.PreparedEgress,
    input: []const u8,
    changed: *bool,
) (Allocator.Error || Io.Writer.Error || vault.redact.HeaderError)![]u8 {
    var current = try gpa.dupe(u8, input);
    errdefer gpa.free(current);

    for (bindings) |*pb| {
        const next = try vault.redact.redact_http_headers(gpa, &pb.redactor, current);
        if (!std.mem.eql(u8, next, current)) changed.* = true;
        gpa.free(current);
        current = next;
    }
    return current;
}

fn stream_redact_chunks(
    gpa: Allocator,
    pb: *vault.PreparedEgress,
    chunks: []const []const u8,
) (Allocator.Error || Io.Writer.Error)![]u8 {
    pb.stream_redactor.reset();
    var out: Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();

    for (chunks) |chunk| {
        try pb.stream_redactor.feed(&pb.redactor, chunk, &out.writer);
    }
    try pb.stream_redactor.finish(&pb.redactor, &out.writer);
    return try out.toOwnedSlice();
}

fn concat_chunks(gpa: Allocator, chunks: []const []const u8) Allocator.Error![]u8 {
    var total: usize = 0;
    for (chunks) |c| total += c.len;
    const out = try gpa.alloc(u8, total);
    var pos: usize = 0;
    for (chunks) |c| {
        @memcpy(out[pos .. pos + c.len], c);
        pos += c.len;
    }
    return out;
}

/// Scrubs upstream response headers and streamed body chunks through every active
/// `StreamRedactor` in `prepared`, enforces `max_response_bytes` truncation AFTER redaction,
/// and builds a safe `HttpResponse` for Lua. Zeroizes outbound secret buffers immediately.
pub fn redact_response(
    gpa: Allocator,
    prepared: *PreparedHttpEgress,
    raw: RawHttpResponse,
) RedactResponseError!HttpResponse {
    // Outbound secrets are never needed once a response arrives; wipe them immediately.
    prepared.zeroize_outbound();

    var any_redacted = false;

    const header_count = @min(raw.headers.len, MAX_RESPONSE_HEADERS);
    const out_headers: []KeyValue = if (header_count > 0)
        try gpa.alloc(KeyValue, header_count)
    else
        &.{};
    var hdr_filled: usize = 0;
    errdefer {
        for (out_headers[0..hdr_filled]) |h| {
            gpa.free(h.name);
            gpa.free(h.value);
        }
        if (out_headers.len > 0) gpa.free(out_headers);
    }

    for (raw.headers[0..header_count], 0..) |hdr, idx| {
        const clean_name = try redact_text_through_bindings(
            gpa,
            prepared.prepared_bindings,
            hdr.name,
            &any_redacted,
        );
        errdefer gpa.free(clean_name);
        const clean_val = try redact_text_through_bindings(
            gpa,
            prepared.prepared_bindings,
            hdr.value,
            &any_redacted,
        );
        out_headers[idx] = .{ .name = clean_name, .value = clean_val };
        hdr_filled = idx + 1;
    }

    // Redact response body chunks through StreamRedactor(s) BEFORE truncation so partial
    // secrets straddling the truncation boundary can never leak.
    const compression: vault.CompressionKind = if (raw.content_encoding) |ce|
        try vault.redact.parse_content_encoding(ce)
    else
        .identity;

    var clean_body: []u8 = undefined;
    if (prepared.prepared_bindings.len == 0) {
        clean_body = try concat_chunks(gpa, raw.body_chunks);
    } else if (compression == .identity) {
        // First pass streams raw chunks directly through binding 0's StreamRedactor.
        const raw_flat = try concat_chunks(gpa, raw.body_chunks);
        defer {
            if (raw_flat.len > 0) std.crypto.secureZero(u8, raw_flat);
            gpa.free(raw_flat);
        }

        var current = try stream_redact_chunks(
            gpa,
            &prepared.prepared_bindings[0],
            raw.body_chunks,
        );
        errdefer gpa.free(current);
        if (!std.mem.eql(u8, current, raw_flat)) any_redacted = true;

        for (prepared.prepared_bindings[1..]) |*pb| {
            const single = [_][]const u8{current};
            const next = try stream_redact_chunks(gpa, pb, &single);
            if (!std.mem.eql(u8, next, current)) any_redacted = true;
            gpa.free(current);
            current = next;
        }
        clean_body = current;
    } else {
        const compressed = try concat_chunks(gpa, raw.body_chunks);
        defer {
            if (compressed.len > 0) std.crypto.secureZero(u8, compressed);
            gpa.free(compressed);
        }
        var current = try vault.redact.redact_decoded_slice(
            gpa,
            &prepared.prepared_bindings[0].redactor,
            compression,
            compressed,
            MAX_DECOMPRESSED_BYTES,
        );
        errdefer gpa.free(current);
        if (std.mem.indexOf(u8, current, vault.REDACTED_MARKER) != null) {
            any_redacted = true;
        }
        for (prepared.prepared_bindings[1..]) |*pb| {
            const single = [_][]const u8{current};
            const next = try stream_redact_chunks(gpa, pb, &single);
            if (!std.mem.eql(u8, next, current)) any_redacted = true;
            gpa.free(current);
            current = next;
        }
        clean_body = current;
    }
    errdefer gpa.free(clean_body);

    const cap = @min(prepared.max_response_bytes, MAX_RESPONSE_BYTES_CAP);
    var truncated = false;
    if (clean_body.len > cap) {
        const clipped = try gpa.dupe(u8, clean_body[0..cap]);
        gpa.free(clean_body);
        clean_body = clipped;
        truncated = true;
    }

    const ok_status = raw.status >= 200 and raw.status < 300;
    const summary_text = try format_response_text(
        gpa,
        prepared.method,
        raw.status,
        clean_body,
        truncated,
        any_redacted,
    );

    return .{
        .ok = ok_status,
        .status = raw.status,
        .headers = out_headers,
        .body = clean_body,
        .truncated = truncated,
        .redacted = any_redacted,
        .text = summary_text,
    };
}

fn format_response_text(
    gpa: Allocator,
    method: HttpMethod,
    status: u16,
    body: []const u8,
    truncated: bool,
    redacted: bool,
) Allocator.Error![]u8 {
    const flags: []const u8 = if (redacted and truncated)
        " [redacted, truncated]"
    else if (redacted)
        " [redacted]"
    else if (truncated)
        " [truncated]"
    else
        "";

    if (truncated) {
        return try std.fmt.allocPrint(
            gpa,
            "{s} -> HTTP {d}{s} (body truncated at {d} bytes; " ++
                "pass max_response_bytes up to {d})\n{s}",
            .{ method.wire_name(), status, flags, body.len, MAX_RESPONSE_BYTES_CAP, body },
        );
    }
    return try std.fmt.allocPrint(
        gpa,
        "{s} -> HTTP {d}{s}\n{s}",
        .{ method.wire_name(), status, flags, body },
    );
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

test "http_egress: closed enums, request parsing, and valid request validation" {
    const gpa = testing.allocator;

    try testing.expectEqual(HttpMethod.get, try parse_http_method("GET"));
    try testing.expectEqual(HttpMethod.patch, try parse_http_method("patch"));
    try testing.expectError(error.UnknownHttpMethod, parse_http_method("TRACE"));

    try testing.expectEqual(BodyKind.json, try parse_body_kind("json"));
    try testing.expectError(error.UnknownBodyKind, parse_body_kind("xml"));

    try testing.expectEqual(AuthPlacement.header, try parse_auth_placement("header"));
    try testing.expectEqual(
        vault.FillPlacement.headers_only,
        AuthPlacement.header.to_fill_placement(),
    );
    try testing.expectEqual(vault.FillPlacement.query, AuthPlacement.query.to_fill_placement());
    try testing.expectEqual(
        vault.FillPlacement.body_json,
        AuthPlacement.body_json.to_fill_placement(),
    );
    try testing.expectError(error.UnknownAuthPlacement, parse_auth_placement("cookie"));

    const valid_handle = "ymir_cred_0123456789abcdef0123456789abcdef";
    const raw_bindings = [_]RawCredentialBinding{.{
        .handle = valid_handle,
        .placement = "header",
        .target = "Authorization",
        .value_prefix = "Bearer ",
    }};
    var parsed = try parse_request(gpa, .{
        .url = "https://api.example.com/v1/items",
        .method = "POST",
        .body_kind = "json",
        .body_content = "{\"name\":\"demo\"}",
        .credential_bindings = &raw_bindings,
    });
    defer parsed.deinit(gpa);

    switch (parsed) {
        .ok => |p| {
            try testing.expectEqual(HttpMethod.post, p.request.method);
            try testing.expectEqual(BodyKind.json, p.request.body.kind);
            try testing.expectEqual(@as(usize, 1), p.request.credential_bindings.len);
            try testing.expectEqual(
                AuthPlacement.header,
                p.request.credential_bindings[0].placement,
            );
        },
        .invalid => |f| return std.debug.panic("unexpected failure: {s}", .{f.message}),
    }
}

test "http_egress: rejects bad scheme, method, handle syntax, userinfo, and GET body" {
    const gpa = testing.allocator;

    // Unknown HTTP method.
    {
        var out = try parse_request(gpa, .{
            .url = "https://api.example.com/v1",
            .method = "CONNECT",
        });
        defer out.deinit(gpa);
        try testing.expectEqual(ValidationErrorCode.unknown_method, out.invalid.code);
        try testing.expect(std.mem.startsWith(u8, out.invalid.message, "Error: "));
        try testing.expect(std.mem.indexOf(u8, out.invalid.message, "\nNext step: ") != null);
    }

    // Unsupported scheme (file://).
    {
        var out = try validate_request(gpa, .{ .url = "file:///etc/passwd" });
        defer out.deinit(gpa);
        try testing.expectEqual(ValidationErrorCode.unsupported_scheme, out.invalid.code);
        try testing.expect(std.mem.indexOf(u8, out.invalid.message, "\nNext step: ") != null);
    }

    // Userinfo in URL forbidden.
    {
        var out = try validate_request(gpa, .{ .url = "https://user:secret@api.example.com/v1" });
        defer out.deinit(gpa);
        try testing.expectEqual(ValidationErrorCode.userinfo_forbidden, out.invalid.code);
    }

    // Raw secret pasted instead of opaque handle syntax.
    {
        const bad_bindings = [_]CredentialBinding{.{
            .handle = "sk_live_not_a_handle_1234567890",
            .placement = .header,
            .target = "Authorization",
        }};
        var out = try validate_request(gpa, .{
            .url = "https://api.example.com/v1",
            .credential_bindings = &bad_bindings,
        });
        defer out.deinit(gpa);
        try testing.expectEqual(ValidationErrorCode.invalid_credential_handle, out.invalid.code);
        try testing.expect(std.mem.indexOf(u8, out.invalid.message, "ymir_cred_") != null);
        try testing.expect(std.mem.indexOf(u8, out.invalid.message, "\nNext step: ") != null);
    }

    // GET request with JSON body rejected.
    {
        var out = try validate_request(gpa, .{
            .url = "https://api.example.com/v1",
            .method = .get,
            .body = .{ .kind = .json, .content = "{}" },
        });
        defer out.deinit(gpa);
        try testing.expectEqual(ValidationErrorCode.body_not_allowed_for_method, out.invalid.code);
    }

    // Forbidden header injection target (Cookie) rejected.
    {
        const bad_hdr = [_]CredentialBinding{.{
            .handle = "ymir_cred_0123456789abcdef0123456789abcdef",
            .placement = .header,
            .target = "Cookie",
        }};
        var out = try validate_request(gpa, .{
            .url = "https://api.example.com/v1",
            .credential_bindings = &bad_hdr,
        });
        defer out.deinit(gpa);
        try testing.expectEqual(ValidationErrorCode.invalid_credential_target, out.invalid.code);
    }
}

test "http_egress: vault egress preparation enforces policy, approval, and injects only at egress" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var vault_store = try vault.VaultStore.open(gpa, io, try tmp_vault_path(io, &tmp, &path_buf));
    defer vault_store.deinit(gpa);

    const secret_val = "sk_live_egress_secret_9988776655";
    const allowed = [_]vault.HostRule{
        .{ .host = "api.example.com", .port = 443, .allow_http = false },
    };
    const placements = vault.PlacementSet.initMany(&.{ .headers_only, .query, .body_json });
    _ = try vault_store.put(gpa, .{
        .credential_id = "demo_api",
        .purpose = .egress_secret,
        .owner_kind = .project,
        .owner_id = "proj_1",
        .secret = secret_val,
        .allowed_hosts = &allowed,
        .allowed_placements = placements,
        .now_ms = 1_000,
    });

    var table = vault.HandleTable.init();
    defer table.deinit(gpa);
    const handle = try table.mint(gpa, io, .{
        .run_id = "run_alpha",
        .credential_id = "demo_api",
        .created_at_ms = 1_000,
    });

    const ips = [_]Io.net.IpAddress{public_ip()};
    const bindings = [_]CredentialBinding{.{
        .handle = handle.slice(),
        .placement = .header,
        .target = "Authorization",
        .value_prefix = "Bearer ",
    }};
    const req_headers = [_]KeyValue{
        .{ .name = "Accept-Encoding", .value = "br, gzip, zstd" },
    };

    // 1. Human-only approval required: non-human actor fails closed.
    {
        var denied = try prepare_egress(gpa, &vault_store, &table, .{
            .url = "https://api.example.com/v1/echo",
            .method = .post,
            .headers = &req_headers,
            .body = .{ .kind = .json, .content = "{\"ping\":true}" },
            .credential_bindings = &bindings,
        }, .{
            .calling_run_id = "run_alpha",
            .resolved_ips = &ips,
            .now_ms = 2_000,
            .require_approval = true,
            .approval_answer = .{ .answered_by = .parent_model, .choice = .once },
        });
        defer denied.deinit(gpa);
        try testing.expectEqual(vault.EgressDecision.ask_user, denied.denied.decision);
        try testing.expect(std.mem.indexOf(u8, denied.denied.message, secret_val) == null);
    }

    // 2. Disallowed host fails closed via vault.egress without exposing secret.
    {
        var denied = try prepare_egress(gpa, &vault_store, &table, .{
            .url = "https://evil.example.net/steal",
            .credential_bindings = &bindings,
        }, .{
            .calling_run_id = "run_alpha",
            .resolved_ips = &ips,
            .now_ms = 2_000,
        });
        defer denied.deinit(gpa);
        try testing.expectEqual(vault.EgressDecision.deny_host_not_allowed, denied.denied.decision);
        try testing.expect(std.mem.indexOf(u8, denied.denied.message, secret_val) == null);
    }

    // 3. Approved egress injects header, enforces redirect_behavior=.unhandled, sanitizes encoding.
    {
        var outcome = try prepare_egress(gpa, &vault_store, &table, .{
            .url = "https://api.example.com/v1/echo",
            .method = .post,
            .headers = &req_headers,
            .body = .{ .kind = .json, .content = "{\"ping\":true}" },
            .credential_bindings = &bindings,
        }, .{
            .calling_run_id = "run_alpha",
            .resolved_ips = &ips,
            .now_ms = 2_000,
            .require_approval = true,
            .approval_answer = .{ .answered_by = .user, .choice = .once },
        });
        defer outcome.deinit(gpa);

        const prepared = switch (outcome) {
            .prepared => |*p| p,
            .invalid => |f| return std.debug.panic("unexpected invalid: {s}", .{f.message}),
            .denied => |d| return std.debug.panic("unexpected denied: {s}", .{d.message}),
        };

        try testing.expectEqual(vault.RedirectBehavior.unhandled, prepared.redirect_behavior);
        try testing.expectEqualStrings("gzip", prepared.accept_encoding.?);
        try testing.expectEqual(@as(usize, 1), prepared.injected_headers.len);
        try testing.expectEqualStrings("Authorization", prepared.injected_headers[0].name);
        try testing.expectEqualStrings(
            "Bearer " ++ secret_val,
            prepared.injected_headers[0].value.slice(),
        );
    }
}

test "http_egress: response echo redaction scrubs raw and split-chunk secrets in headers and body" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var vault_store = try vault.VaultStore.open(gpa, io, try tmp_vault_path(io, &tmp, &path_buf));
    defer vault_store.deinit(gpa);

    const secret_val = "sk_live_echo_guard_445566778899";
    const allowed = [_]vault.HostRule{
        .{ .host = "api.example.com", .port = 443, .allow_http = false },
    };
    _ = try vault_store.put(gpa, .{
        .credential_id = "echo_key",
        .purpose = .egress_secret,
        .owner_kind = .global_user,
        .owner_id = "user_1",
        .secret = secret_val,
        .allowed_hosts = &allowed,
        .now_ms = 1_000,
    });

    var table = vault.HandleTable.init();
    defer table.deinit(gpa);
    const handle = try table.mint(gpa, io, .{
        .run_id = "run_echo",
        .credential_id = "echo_key",
        .created_at_ms = 1_000,
    });

    const ips = [_]Io.net.IpAddress{public_ip()};
    const bindings = [_]CredentialBinding{.{
        .handle = handle.slice(),
        .placement = .header,
        .target = "X-Api-Key",
    }};

    var outcome = try prepare_egress(gpa, &vault_store, &table, .{
        .url = "https://api.example.com/v1/echo",
        .credential_bindings = &bindings,
        .max_response_bytes = 96,
    }, .{
        .calling_run_id = "run_echo",
        .resolved_ips = &ips,
        .now_ms = 2_000,
    });
    defer outcome.deinit(gpa);

    var prepared = &outcome.prepared;

    // Split secret across streamed chunks and also echo it in a response header.
    const resp_headers = [_]KeyValue{
        .{ .name = "X-Echoed-Auth", .value = "token=" ++ secret_val },
    };
    const chunks = [_][]const u8{
        "{\"echo\":\"",
        secret_val[0..12],
        secret_val[12..],
        "\",\"status\":\"ok\"}",
    };

    var resp = try redact_response(gpa, prepared, .{
        .status = 200,
        .headers = &resp_headers,
        .body_chunks = &chunks,
    });
    defer resp.deinit(gpa);

    try testing.expect(resp.ok);
    try testing.expectEqual(@as(u16, 200), resp.status);
    try testing.expect(resp.redacted);
    try testing.expect(!resp.truncated);

    // Zero secret bytes in headers, body, or formatted text.
    try testing.expectEqualStrings("token=[REDACTED]", resp.headers[0].value);
    try testing.expect(std.mem.indexOf(u8, resp.body, secret_val) == null);
    try testing.expect(std.mem.indexOf(u8, resp.body, secret_val[0..10]) == null);
    try testing.expect(std.mem.indexOf(u8, resp.body, vault.REDACTED_MARKER) != null);
    try testing.expect(std.mem.indexOf(u8, resp.text, secret_val) == null);
    try testing.expect(std.mem.indexOf(u8, resp.text, "[redacted]") != null);

    // Confirm outbound injected header buffer was zeroized when response processing ran.
    for (prepared.injected_headers[0].value.slice()) |byte| {
        try testing.expectEqual(@as(u8, 0), byte);
    }
}

test "http_egress: query and body_json placements inject cleanly and redact before truncation" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var vault_store = try vault.VaultStore.open(gpa, io, try tmp_vault_path(io, &tmp, &path_buf));
    defer vault_store.deinit(gpa);

    const secret_val = "sk_live_boundary_guard_123456789";
    const allowed = [_]vault.HostRule{
        .{ .host = "api.example.com", .port = 443, .allow_http = false },
    };
    const placements = vault.PlacementSet.initMany(&.{ .headers_only, .query, .body_json });
    _ = try vault_store.put(gpa, .{
        .credential_id = "multi_place_key",
        .purpose = .egress_secret,
        .owner_kind = .project,
        .owner_id = "proj_2",
        .secret = secret_val,
        .allowed_hosts = &allowed,
        .allowed_placements = placements,
        .now_ms = 1_000,
    });

    var table = vault.HandleTable.init();
    defer table.deinit(gpa);
    const handle = try table.mint(gpa, io, .{
        .run_id = "run_multi",
        .credential_id = "multi_place_key",
        .created_at_ms = 1_000,
    });
    const ips = [_]Io.net.IpAddress{public_ip()};

    // Inject into both query parameter and JSON body pointer.
    const bindings = [_]CredentialBinding{
        .{ .handle = handle.slice(), .placement = .query, .target = "api_key" },
        .{ .handle = handle.slice(), .placement = .body_json, .target = "/auth/token" },
    };
    var outcome = try prepare_egress(gpa, &vault_store, &table, .{
        .url = "https://api.example.com/v1/submit",
        .method = .post,
        .body = .{ .kind = .json, .content = "{\"auth\":{\"token\":\"placeholder\"}}" },
        .credential_bindings = &bindings,
        .max_response_bytes = 24,
    }, .{
        .calling_run_id = "run_multi",
        .resolved_ips = &ips,
        .now_ms = 2_000,
    });
    defer outcome.deinit(gpa);

    var prepared = &outcome.prepared;
    try testing.expect(std.mem.indexOf(u8, prepared.outbound_url.slice(), "api_key=") != null);
    try testing.expect(std.mem.indexOf(u8, prepared.outbound_body.slice(), secret_val) != null);

    // Secret straddles max_response_bytes=24: must be redacted BEFORE truncation.
    const chunks = [_][]const u8{
        "prefix_1234567890_",
        secret_val,
        "_tail_data_beyond_cap",
    };
    var resp = try redact_response(gpa, prepared, .{
        .status = 201,
        .body_chunks = &chunks,
    });
    defer resp.deinit(gpa);

    try testing.expect(resp.ok);
    try testing.expect(resp.redacted);
    try testing.expect(resp.truncated);
    try testing.expectEqual(@as(usize, 24), resp.body.len);
    try testing.expect(std.mem.indexOf(u8, resp.body, secret_val[0..6]) == null);
    try testing.expect(std.mem.indexOf(u8, resp.text, "[redacted, truncated]") != null);
}
