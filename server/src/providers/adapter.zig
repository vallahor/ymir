//! The adapter interface: one request in, the URL, headers and body out; stream frames in,
//! normalized events out; an HTTP failure in, an error class out. Pure: no network, no clock.

const std = @import("std");
const assert = std.debug.assert;
const types = @import("types.zig");
const descriptor_mod = @import("descriptor.zig");
const Framer = @import("sse.zig");
const stream = @import("stream.zig");
const anthropic = @import("anthropic.zig");
const chat = @import("chat.zig");
const responses = @import("responses.zig");
const recover = @import("recover.zig");
const Document = @import("../wire/document.zig");

const Descriptor = descriptor_mod.Descriptor;
const Request = types.Request;
const Event = types.Event;

pub const Header = std.http.Header;

/// The most headers of one request.
pub const HEADERS_MAX: u32 = 12;
/// The most bytes of a URL.
pub const URL_BYTES_MAX: u32 = 2048;

/// The secret that the host resolved for the descriptor's auth: an API key or a login token.
pub const Credential = struct {
    secret: []const u8 = "",
};

/// The most bytes of a credential that a host-managed login renews.
pub const CREDENTIAL_BYTES_MAX: u32 = 8192;

pub const BuildError = anthropic.BuildError || chat.BuildError || responses.BuildError ||
    error{ CustomWire, UrlTooLong };

/// Writes the request body for the descriptor's wire, without the features that the model
/// refused.
pub fn build_body(
    w: *std.Io.Writer,
    scratch: std.mem.Allocator,
    request: *const Request,
    descriptor: *const Descriptor,
    refused: recover.Features,
) BuildError!void {
    switch (descriptor.wire) {
        .anthropic => try anthropic.build_body(
            w,
            scratch,
            request,
            if (descriptor.quirks.claude_code) .claude_code else .api,
            types.Producer.from_parts(descriptor.id, request.model),
            refused,
        ),
        .responses => {
            // The body goes without the key; the session header stays (`headers`).
            var target = descriptor.*;
            if (refused.contains(.prompt_cache_key)) target.quirks.no_cache_key = true;
            if (refused.contains(.fast_mode)) target.quirks.no_fast_mode = true;
            if (refused.contains(.context_management)) target.quirks.no_context_management = true;
            try responses.build_body(w, scratch, request, &target);
        },
        .chat => try chat.build_body(w, scratch, request, descriptor),
        .custom => return error.CustomWire,
    }
}

/// The body as one allocation of `gpa`.
pub fn body_alloc(
    gpa: std.mem.Allocator,
    request: *const Request,
    descriptor: *const Descriptor,
) BuildError![]u8 {
    return body_alloc_refused(gpa, request, descriptor, .empty);
}

/// The body as one allocation of `gpa`, without the features that the model refused.
pub fn body_alloc_refused(
    gpa: std.mem.Allocator,
    request: *const Request,
    descriptor: *const Descriptor,
    refused: recover.Features,
) BuildError![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const w = &out.writer;
    build_body(w, scratch.allocator(), request, descriptor, refused) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => |other| return other,
    };
    return out.toOwnedSlice();
}

/// The endpoint: the base URL and the wire's path.
pub fn url(buffer: []u8, descriptor: *const Descriptor) error{UrlTooLong}![]const u8 {
    return std.mem.print(
        buffer,
        "{s}{s}",
        .{ descriptor.base_url, descriptor_mod.path_of(descriptor.wire) },
    ) catch
        error.UrlTooLong;
}

/// The standalone Responses compaction endpoint (`{base_url}/responses/compact`).
pub fn compact_url(buffer: []u8, descriptor: *const Descriptor) error{UrlTooLong}![]const u8 {
    return std.mem.print(
        buffer,
        "{s}{s}/compact",
        .{ descriptor.base_url, descriptor_mod.path_of(.responses) },
    ) catch error.UrlTooLong;
}

/// The betas of the Claude subscription login: Claude Code's requests and OAuth tokens.
pub const CLAUDE_CODE_BETA = "claude-code-20250219,oauth-2025-04-20";
pub const CLAUDE_CODE_USER_AGENT = "claude-cli/2.1.322";

/// The provider headers, in the reference's order (`provider_meta/headers.odin`
/// `request_headers`). The transport writes Host, Content-Type and Accept before them and
/// Content-Length after them (`transport.wire_headers_of`). Strings that are not constants
/// live in `arena`.
pub fn headers(
    arena: std.mem.Allocator,
    out: *[HEADERS_MAX]Header,
    request: *const Request,
    descriptor: *const Descriptor,
    credential: Credential,
) std.mem.Allocator.Error![]const Header {
    return headers_refused(arena, out, request, descriptor, credential, .empty);
}

/// The provider headers without betas of features that the model refused.
pub fn headers_refused(
    arena: std.mem.Allocator,
    out: *[HEADERS_MAX]Header,
    request: *const Request,
    descriptor: *const Descriptor,
    credential: Credential,
    refused: recover.Features,
) std.mem.Allocator.Error![]const Header {
    var list: std.ArrayList(Header) = .initBuffer(out);
    const secret = credential.secret;
    switch (descriptor.auth) {
        .api_key_header => list.appendAssumeCapacity(.{ .name = "x-api-key", .value = secret }),
        .bearer, .subscription => if (secret.len > 0) {
            const value = try arena.print("Bearer {s}", .{secret});
            list.appendAssumeCapacity(.{ .name = "Authorization", .value = value });
        },
        .none => {},
    }
    if (descriptor.wire == .anthropic) {
        list.appendAssumeCapacity(.{ .name = "anthropic-version", .value = anthropic.VERSION });
    }
    if (descriptor.quirks.router_headers) {
        list.appendAssumeCapacity(
            .{ .name = "HTTP-Referer", .value = "https://github.com/vallahor/ymir" },
        );
        list.appendAssumeCapacity(.{ .name = "X-Title", .value = "ymir" });
    }
    if (descriptor.quirks.codex_headers) {
        list.appendAssumeCapacity(.{ .name = "OpenAI-Beta", .value = "responses=experimental" });
        list.appendAssumeCapacity(.{ .name = "originator", .value = "ymir" });
        const account = try account_of(arena, secret);
        if (account.len > 0)
            list.appendAssumeCapacity(.{ .name = "ChatGPT-Account-Id", .value = account });
    }
    if (descriptor.wire == .anthropic) {
        const beta = try anthropic_beta_header(arena, request, descriptor, refused);
        if (beta.len > 0) {
            list.appendAssumeCapacity(.{ .name = "anthropic-beta", .value = beta });
        }
        if (descriptor.quirks.claude_code) {
            list.appendAssumeCapacity(.{ .name = "x-app", .value = "cli" });
            list.appendAssumeCapacity(.{ .name = "user-agent", .value = CLAUDE_CODE_USER_AGENT });
        }
    }
    if (descriptor.quirks.session_header and request.cache_key.len > 0) {
        list.appendAssumeCapacity(.{ .name = "session_id", .value = request.cache_key });
    }
    return list.items;
}

/// Dynamic `anthropic-beta` tokens required by `request` (excluding `CLAUDE_CODE_BETA`),
/// omitting features in `refused`. Returned slice lives inside `out`.
pub fn dynamic_anthropic_betas(
    out: *[6][]const u8,
    request: *const Request,
    refused: recover.Features,
) []const []const u8 {
    var parts: std.ArrayList([]const u8) = .initBuffer(out);
    if (request.speed == .fast and !refused.contains(.fast_mode) and
        anthropic.fast_needs_beta(request.model))
    {
        parts.appendAssumeCapacity(anthropic.FAST_MODE_BETA);
    }
    if (anthropic.needs_inline_tools_beta(request, refused)) {
        parts.appendAssumeCapacity(anthropic.INLINE_TOOLS_BETA);
    }
    if (anthropic.needs_thinking_updates_beta(request, refused)) {
        parts.appendAssumeCapacity(anthropic.THINKING_UPDATES_BETA);
    }
    if (anthropic.needs_compaction_beta(request, refused)) {
        parts.appendAssumeCapacity(anthropic.COMPACT_BETA);
    }
    if (anthropic.needs_context_management_beta(request, refused)) {
        parts.appendAssumeCapacity(anthropic.CONTEXT_MANAGEMENT_BETA);
    }
    return parts.items;
}

/// Comma-joined `anthropic-beta` header values needed by `request`, omitting refused betas.
fn anthropic_beta_header(
    arena: std.mem.Allocator,
    request: *const Request,
    descriptor: *const Descriptor,
    refused: recover.Features,
) std.mem.Allocator.Error![]const u8 {
    var parts_buf: [8][]const u8 = undefined;
    var parts: std.ArrayList([]const u8) = .initBuffer(&parts_buf);
    if (descriptor.quirks.claude_code) parts.appendAssumeCapacity(CLAUDE_CODE_BETA);
    var dyn_buf: [6][]const u8 = undefined;
    for (dynamic_anthropic_betas(&dyn_buf, request, refused)) |beta| {
        parts.appendAssumeCapacity(beta);
    }
    if (parts.items.len == 0) return "";
    if (parts.items.len == 1) return parts.items[0];
    return std.mem.join(arena, ",", parts.items);
}

/// The ChatGPT account id in a login token (a JWT): the payload's
/// `https://api.openai.com/auth`.`chatgpt_account_id`; "" when absent.
pub fn account_of(arena: std.mem.Allocator, token: []const u8) std.mem.Allocator.Error![]const u8 {
    var parts = std.mem.splitScalar(u8, token, '.');
    _ = parts.next() orelse return "";
    const payload = parts.next() orelse return "";
    const signature = parts.next() orelse return "";
    _ = signature;
    if (parts.next() != null) return "";
    const decoder = std.base64.url_safe_no_pad.Decoder;
    const trimmed = std.mem.trimEnd(u8, payload, "=");
    // A payload that does not decode names no account: the request goes without the header.
    const size = decoder.calcSizeForSlice(trimmed) catch |err| switch (err) {
        error.InvalidCharacter, error.InvalidPadding, error.NoSpaceLeft => return "",
    };
    const bytes = try arena.alloc(u8, size);
    decoder.decode(bytes, trimmed) catch |err| switch (err) {
        error.InvalidCharacter, error.InvalidPadding, error.NoSpaceLeft => return "",
    };
    var doc = Document.parse(arena, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return "",
    };
    const auth = stream.get(&doc, .root, "https://api.openai.com/auth");
    return stream.string(&doc, stream.get(&doc, auth, "chatgpt_account_id"));
}

/// Compares a returned provider model id against `requested` using canonical rules.
pub fn check_response_model(requested: []const u8, returned: []const u8) types.ModelComparison {
    return types.compare_model_id(requested, returned);
}

fn anthropic_response_model(doc: *const Document) ?[]const u8 {
    if (doc.tag(.root) != .object) return null;
    const nested = stream.string(doc, stream.get(doc, stream.get(doc, .root, "message"), "model"));
    if (nested.len > 0) return nested;
    const top = stream.string(doc, stream.get(doc, .root, "model"));
    return if (top.len > 0) top else null;
}

/// The parser of one response stream: bytes in, normalized events out.
pub const Parser = struct {
    wire: descriptor_mod.Wire,
    framer: Framer,
    state: stream.State,
    finished: bool = false,
    response_model_buf: [types.MODEL_ID_BYTES_MAX]u8 = undefined,
    response_model_len: u16 = 0,

    pub const Error = stream.Error || Framer.Error || error{CustomWire};

    pub fn init(gpa: std.mem.Allocator, wire: descriptor_mod.Wire) Parser {
        return .{ .wire = wire, .framer = .init(.sse), .state = .init(gpa) };
    }

    pub fn deinit(parser: *Parser) void {
        parser.framer.deinit(parser.state.gpa);
        parser.state.deinit();
        parser.* = undefined;
    }

    pub fn push(parser: *Parser, bytes: []const u8) Framer.Error!void {
        try parser.framer.push(parser.state.gpa, bytes);
    }

    /// The events of the next frame that produces any; null when the buffered bytes have none
    /// yet. The slice lives until the next `next` or `finish`.
    pub fn next(parser: *Parser) Error!?[]const Event {
        if (parser.state.terminal) return null;
        while (try parser.framer.next(parser.state.gpa)) |data| {
            if (parser.state.terminal) continue;
            try parser.parse_frame(data);
            if (parser.state.events.items.len > 0) return parser.state.events.items;
        }
        return null;
    }

    fn capture_response_model(parser: *Parser, data: []const u8) std.mem.Allocator.Error!void {
        if (parser.wire == .custom) return;
        if (std.mem.find(u8, data, "\"model\"") == null) return;
        const doc = Document.parse(parser.state.arena(), data) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        const found: ?[]const u8 = switch (parser.wire) {
            .chat => chat.response_model(&doc),
            .responses => responses.response_model(&doc),
            .anthropic => anthropic_response_model(&doc),
            .custom => null,
        };
        const model = found orelse return;
        if (model.len == 0 or model.len > parser.response_model_buf.len) return;
        @memcpy(parser.response_model_buf[0..model.len], model);
        parser.response_model_len = @intCast(model.len);
    }

    /// The model id reported by the provider stream, or null if none was seen.
    pub fn response_model(parser: *const Parser) ?[]const u8 {
        if (parser.response_model_len == 0) return null;
        return parser.response_model_buf[0..parser.response_model_len];
    }

    /// Compares the stream's reported model id against `requested` using canonical rules.
    pub fn check_response_model(
        parser: *const Parser,
        requested: []const u8,
    ) types.ModelComparison {
        return types.compare_model_id(requested, parser.response_model() orelse "");
    }

    /// One complete frame's data.
    pub fn parse_frame(parser: *Parser, data: []const u8) Error!void {
        try parser.state.begin();
        if (parser.response_model_len == 0) try parser.capture_response_model(data);
        switch (parser.wire) {
            .anthropic => try anthropic.parse(&parser.state, data),
            .responses => try responses.parse(&parser.state, data),
            .chat => try chat.parse(&parser.state, data),
            .custom => return error.CustomWire,
        }
    }
    /// stream that ends without a stop or an error gets a fatal error.
    pub fn finish(parser: *Parser) Error![]const Event {
        assert(!parser.finished);
        parser.finished = true;
        try parser.state.begin();
        if (parser.wire == .chat) try chat.finish_stop(&parser.state);
        if (!parser.state.terminal) {
            try parser.state.fail(.permanent, "the stream ended without a terminal event");
        }
        return parser.state.events.items;
    }

    /// Ends the stream on the host's cancel: one `stop cancelled`, then nothing.
    pub fn cancel(parser: *Parser) Error![]const Event {
        try parser.state.begin();
        try parser.state.emit(.{ .stop = .cancelled });
        return parser.state.events.items;
    }

    pub fn end_input(parser: *Parser) void {
        parser.framer.end();
    }
};

/// The most bytes of an error body that the host reads.
pub const ERROR_BODY_BYTES_MAX: u32 = 64 * 1024;
/// The most bytes of an error message kept from a body that is not JSON.
pub const MESSAGE_BYTES_MAX: u32 = 400;

/// The message of an error body: `error.message`, `error` as a string or `message`; else the
/// body's first bytes. Lives in `arena` or in `body`.
pub fn message_of(arena: std.mem.Allocator, body: []const u8) std.mem.Allocator.Error![]const u8 {
    const trimmed = std.mem.trim(u8, body, " \t\r\n");
    const fallback = trimmed[0..@min(trimmed.len, MESSAGE_BYTES_MAX)];
    var doc = Document.parse(arena, trimmed) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fallback,
    };
    const failure = stream.get(&doc, .root, "error");
    if (stream.is_string(&doc, failure)) return stream.string(&doc, failure);
    const nested = stream.string(&doc, stream.get(&doc, failure, "message"));
    if (nested.len > 0) return nested;
    const top = stream.string(&doc, stream.get(&doc, .root, "message"));
    if (top.len > 0) return top;
    return fallback;
}

/// The texts of an expired login token in a failure body (lowercase).
const EXPIRED_TEXTS = [_][]const u8{
    "token is expired", "token has expired", "token expired", "token_expired", "expired_token",
};

/// A failure body that refuses the login's token with another status than 401: an expired
/// token text, or an `invalid_api_key` or `invalid_token` code, or an `authentication_error` or
/// `invalid_token` type (in `error`, else at the top).
pub fn refuses_login(arena: std.mem.Allocator, body: []const u8) std.mem.Allocator.Error!bool {
    const lower = try std.ascii.allocLowerString(arena, body);
    for (EXPIRED_TEXTS) |expired| {
        if (std.mem.find(u8, lower, expired) != null) return true;
    }
    var doc = Document.parse(arena, std.mem.trim(u8, body, " \t\r\n")) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    const failure = stream.get(&doc, .root, "error") orelse .root;
    const code = stream.string(&doc, stream.get(&doc, failure, "code"));
    const kind = stream.string(&doc, stream.get(&doc, failure, "type"));
    for ([_][]const u8{ "invalid_api_key", "invalid_token" }) |refused| {
        if (std.mem.eql(u8, code, refused)) return true;
    }
    for ([_][]const u8{ "authentication_error", "invalid_token" }) |refused| {
        if (std.mem.eql(u8, kind, refused)) return true;
    }
    return false;
}

/// An HTTP failure as a normalized error: its class from the status, the body and the head's
/// limits (`recover.classify`), and a usage limit's reset.
pub fn failure_of(
    arena: std.mem.Allocator,
    status: u16,
    body: []const u8,
    limits: recover.Limits,
    now_ms: i64,
) std.mem.Allocator.Error!types.Failure {
    const message = try message_of(arena, body);
    // This 429 reports a missing entitlement, not a rate limit that a wait can clear.
    const class: types.FailClass = if (status == 429 and
        std.mem.eql(u8, message, types.MODEL_CREDITS_REQUIRED))
        .permanent
    else
        try recover.classify(arena, status, body, limits);
    return .{
        .class = class,
        .message = try arena.print("HTTP {d}: {s}", .{ status, message }),
        .status = status,
        .wait_ms = limits.wait_ms,
        .reset_ms = if (class == .quota)
            recover.quota_reset(arena, body, limits.reset_ms, now_ms)
        else
            0,
    };
}

test "adapter: a login refusal is an expired text or an auth code or type, not other failures" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const refused = [_][]const u8{
        "{\"error\":{\"message\":\"Your Token Has Expired\"}}",
        "token_expired",
        "{\"error\":{\"code\":\"invalid_api_key\"}}",
        "{\"error\":{\"type\":\"authentication_error\"}}",
        "{\"code\":\"invalid_token\"}",
        "{\"type\":\"invalid_token\"}",
    };
    for (refused) |body| try std.testing.expect(try refuses_login(arena, body));
    const other = [_][]const u8{
        "{\"error\":{\"message\":\"rate limited\",\"type\":\"rate_limit_error\"}}",
        "{\"error\":{\"code\":\"model_not_found\"}}",
        "<html>bad gateway</html>",
        "",
    };
    for (other) |body| try std.testing.expect(!try refuses_login(arena, body));
}

test "adapter: the Claude subscription speaks as Claude Code; Anthropic does not" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request: Request = .{ .model = "claude-opus-4-7" };
    var buffer: [HEADERS_MAX]Header = undefined;
    const subscription = &descriptor_mod.test_claude_subscription;
    const all = try headers(arena, &buffer, &request, subscription, .{ .secret = "tok" });
    const expected = [_][2][]const u8{
        .{ "Authorization", "Bearer tok" },
        .{ "anthropic-version", anthropic.VERSION },
        .{ "anthropic-beta", "claude-code-20250219,oauth-2025-04-20" },
        .{ "x-app", "cli" },
        .{ "user-agent", "claude-cli/2.1.322" },
    };
    for (expected) |pair| {
        var found = false;
        for (all) |header| {
            if (std.mem.eql(u8, header.name, pair[0])) {
                try std.testing.expectEqualStrings(pair[1], header.value);
                found = true;
            }
        }
        try std.testing.expect(found);
    }
    const api = descriptor_mod.find("anthropic").?;
    for (try headers(arena, &buffer, &request, api, .{ .secret = "key" })) |header| {
        try std.testing.expect(!std.mem.eql(u8, header.name, "anthropic-beta"));
        try std.testing.expect(!std.mem.eql(u8, header.name, "x-app"));
        try std.testing.expect(!std.mem.eql(u8, header.name, "user-agent"));
    }
}

test "adapter: a Claude Code tool name maps back only to a tool that the request offered" {
    const tools = [_]types.ToolSchema{
        .{ .name = "bash", .description = "", .schema = "{}" },
        .{ .name = "mcp__other__x", .description = "", .schema = "{}" },
    };
    const code: anthropic.Identity = .claude_code;
    const own = anthropic.tool_name_of(code, &tools, "mcp__ymir__bash");
    try std.testing.expectEqualStrings("bash", own);
    // A name with the MCP prefix goes as it is, both ways.
    const other = anthropic.tool_name_of(code, &tools, "mcp__other__x");
    try std.testing.expectEqualStrings("mcp__other__x", other);
    // Not offered, or not prefixed: the name stays.
    const unknown = anthropic.tool_name_of(code, &tools, "mcp__ymir__read");
    try std.testing.expectEqualStrings("mcp__ymir__read", unknown);
    try std.testing.expectEqualStrings("bash", anthropic.tool_name_of(code, &tools, "bash"));
    const prefixed_other = anthropic.tool_name_of(code, &tools, "mcp__ymir__mcp__other__x");
    try std.testing.expectEqualStrings("mcp__ymir__mcp__other__x", prefixed_other);
    // The API identity renames nothing.
    const api = anthropic.tool_name_of(.api, &tools, "mcp__ymir__bash");
    try std.testing.expectEqualStrings("mcp__ymir__bash", api);
}

test "adapter: Parser captures response model and compares canonically across wires" {
    // Anthropic: `message_start` carries `message.model`.
    var anth: Parser = .init(std.testing.allocator, .anthropic);
    defer anth.deinit();
    try anth.parse_frame(
        "{\"type\":\"message_start\",\"message\":{\"model\":\"claude-opus-5-5\",\"usage\":{}}}",
    );
    try std.testing.expectEqualStrings("claude-opus-5-5", anth.response_model().?);
    try std.testing.expect(anth.check_response_model("claude-opus-5.5") == .canonical);
    try std.testing.expect(!anth.check_response_model("claude-opus-5.5").is_mismatch());
    try std.testing.expect(anth.check_response_model("claude-sonnet-5.5").is_mismatch());

    // Chat: chunk carries top-level `model`.
    var chat_parser: Parser = .init(std.testing.allocator, .chat);
    defer chat_parser.deinit();
    try chat_parser.parse_frame(
        "{\"id\":\"c1\",\"model\":\"qwen-3-5-32b\",\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}",
    );
    try std.testing.expectEqualStrings("qwen-3-5-32b", chat_parser.response_model().?);
    try std.testing.expect(chat_parser.check_response_model("qwen-3.5-32b") == .canonical);

    // Responses: event carries `response.model`.
    var resp: Parser = .init(std.testing.allocator, .responses);
    defer resp.deinit();
    try resp.parse_frame(
        "{\"type\":\"response.created\",\"response\":{\"id\":\"r1\",\"model\":\"gpt-6-3-astra\"}}",
    );
    try std.testing.expectEqualStrings("gpt-6-3-astra", resp.response_model().?);
    try std.testing.expect(resp.check_response_model("gpt-6.3-astra") == .canonical);
    try std.testing.expect(resp.check_response_model("gpt-6.2-astra").is_mismatch());
}
