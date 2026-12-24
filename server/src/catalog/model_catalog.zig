//! The model list of each route, read at run time from the route's own source (lesson 193,
//! `docs/design/dynamic-model-catalogs.md`): the shared types, the edge parsers, the cache
//! file of each route with its lock, the refresh rule and the seed window table. A fixed table
//! is only a seed; it never gates use. No runner or plugin import: each parser is a pure
//! function over bytes, so each source is testable with a fixture.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// Where a list came from. Closed set: one value per parser.
pub const Source = enum {
    /// The `initialize` reply of a Claude Code stream-json child.
    claude_initialize,
    /// `codex app-server` `model/list`.
    codex_app_server,
    /// `chatgpt.com/backend-api/codex/models`.
    codex_http,
    /// `agy models`.
    agy_models,
    /// `<base>/models`, `data[]`.
    openai_models,
    /// `/v1/models` with paging.
    anthropic_models,
    /// `/v1beta/models` with paging.
    google_models,
    /// A plugin's `models.request` and `models.response`.
    plugin_hook,
};

/// How fresh the shown list is: `live` needs no refresh, `cached` waits for one (old, other
/// key, other CLI version), `seed` is the fixed table of a route with no file.
pub const Origin = enum { live, cached, seed };

/// Why the last refresh gave no list. The list stays the last good one.
pub const Failure = enum {
    missing_cli,
    too_old,
    not_logged_in,
    timeout,
    http_status,
    bad_output,
    refused,
};

/// Every effort a route names. A source string outside this set is dropped and counted.
/// `max`, `ultra`, and `persistent` are shown when a route offers them and sent only when picked.
pub const Effort = enum { off, minimal, low, medium, high, xhigh, max, ultra, persistent };
pub const Efforts = std.EnumSet(Effort);

/// Why a route's list needs a refresh.
pub const Due = enum { no_list, key_changed, version_changed, failed, stale };

/// The longest model id (claude-subscription `models.zig` uses the same bound).
pub const ID_BYTES_MAX = 256;
/// The rows one list keeps at most.
pub const LISTED_MAX = 256;
/// The largest source output or cache file (`service.BODY_BYTES_MAX`).
pub const BODY_BYTES_MAX = 1 << 20;
/// The longest route id: it names the cache file.
pub const ROUTE_BYTES_MAX = 64;
pub const KEY_TAG_BYTES = 16;
/// A list older than this is refreshed (setting `models.refresh_hours`, later lane).
pub const REFRESH_INTERVAL_MS: i64 = 6 * std.time.ms_per_hour;
/// A failed refresh is tried again after this long.
pub const RETRY_MS: i64 = 10 * std.time.ms_per_min;
/// A lock file older than this is stale and is taken over.
pub const LOCK_STALE_MS: i64 = 60 * std.time.ms_per_s;
/// The window that `model/list` shows for an entry with window 0.
pub const WINDOW_DEFAULT: u32 = 200_000;
/// The cache folder of the tests; else `<state root>/catalogs`.
pub const CATALOGS_ENV = "YMIR_CATALOGS_DIR";
pub const CATALOGS_FOLDER = "catalogs";
/// The version of the cache file format.
const FILE_FORMAT: u32 = 1;

/// Hex of the first 8 bytes of SHA-256 of the credential or login id: it tells a key change
/// and never gives the key back.
pub const KeyTag = [KEY_TAG_BYTES]u8;

pub const Entry = struct {
    /// What the route takes: the `--model` value, the agy base id, the slug.
    id: []const u8,
    name: []const u8,
    /// 0: unknown, `model/list` shows `WINDOW_DEFAULT`.
    window: u32 = 0,
    efforts: Efforts = .empty,
    default_effort: ?Effort = null,
    /// A Claude alias's full id ("fable" -> "claude-fable-5-2").
    resolved: []const u8 = "",
    /// Codex hidden, Claude overflow: under "more" in the picker.
    hidden: bool = false,
    is_default: bool = false,
};

pub const List = struct {
    /// The provider id (open set: plugins and custom providers).
    route: []const u8,
    source: Source,
    origin: Origin,
    /// Wall time of the last good list; 0: none.
    fetched_ms: i64,
    /// The CLI version of the list; "" for HTTP.
    version: []const u8 = "",
    key_tag: KeyTag,
    failure: ?Failure = null,
    failed_ms: i64 = 0,
    entries: []const Entry,
};

pub const ParseError = error{ OutOfMemory, BadOutput };
pub const ClaudeParseError = ParseError || error{NotLoggedIn};

/// The key tag of a credential or a login id; "" for a route without one.
pub fn key_tag_of(credential: []const u8) KeyTag {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(credential, &digest, .{});
    return std.fmt.bytesToHex(digest[0..8].*, .lower);
}

/// A model id that a route may take: 1 to `ID_BYTES_MAX` bytes, no space, control byte or
/// bracket (claude-subscription `models.zig:33-34`). An id absent from the list still passes.
pub fn id_valid(id: []const u8) bool {
    if (id.len == 0) return false;
    if (id.len > ID_BYTES_MAX) return false;
    for (id) |byte| {
        if (byte <= ' ' or byte == 0x7f) return false;
        if (byte == '[' or byte == ']') return false;
    }
    return true;
}

/// A route id that can name a cache file: lower-case letters, digits, `.`, `_` and `-`, not
/// starting with `.`.
pub fn route_valid(route: []const u8) bool {
    if (route.len == 0) return false;
    if (route.len > ROUTE_BYTES_MAX) return false;
    if (route[0] == '.') return false;
    for (route) |byte| {
        const ok = switch (byte) {
            'a'...'z', '0'...'9', '.', '_', '-' => true,
            else => false,
        };
        if (!ok) return false;
    }
    return true;
}

/// The context window of a model id by prefix, from the providers' published windows:
/// 1 000 000 for the Claude 5 families and Opus 4.6 to 4.8; 0 (unknown) for any other id.
pub fn window_of(id: []const u8) u32 {
    const claude = "claude-";
    if (!std.mem.startsWith(u8, id, claude)) return 0;
    const rest = id[claude.len..];
    const dash = std.mem.findScalar(u8, rest, '-') orelse return 0;
    const family = rest[0..dash];
    const version = rest[dash + 1 ..];
    if (std.mem.startsWith(u8, version, "5")) return 1_000_000;
    if (std.mem.eql(u8, family, "opus")) {
        for ([_][]const u8{ "4-6", "4-7", "4-8" }) |prefix| {
            if (std.mem.startsWith(u8, version, prefix)) return 1_000_000;
        }
    }
    return 0;
}

/// `id` is a row of `list`.
pub fn listed(list: *const List, id: []const u8) bool {
    for (list.entries) |entry| {
        if (std.mem.eql(u8, entry.id, id)) return true;
    }
    return false;
}

/// Why `list` needs a refresh now, or null. A key or CLI version change refreshes at once; a
/// failed refresh waits `RETRY_MS`; `interval_ms` 0 refreshes only on demand.
pub fn refresh_due(
    list: ?*const List,
    now_ms: i64,
    key_tag: KeyTag,
    version: []const u8,
    interval_ms: i64,
) ?Due {
    assert(interval_ms >= 0);
    const shown = list orelse return .no_list;
    if (!std.mem.eql(u8, &shown.key_tag, &key_tag)) return .key_changed;
    if (version.len > 0 and !std.mem.eql(u8, shown.version, version)) return .version_changed;
    if (shown.failure != null) {
        if (now_ms - shown.failed_ms < RETRY_MS) return null;
        return .failed;
    }
    if (interval_ms == 0) return null;
    if (now_ms - shown.fetched_ms >= interval_ms) return .stale;
    return null;
}

/// The warning of an id that is not in the route's latest list: the id is still sent and the
/// route decides (design section 5).
pub fn unlisted_warning(
    arena: Allocator,
    id: []const u8,
    route: []const u8,
    list: ?*const List,
    now_ms: i64,
) error{OutOfMemory}![]const u8 {
    const shown = list orelse return arena.print(
        "{s} is not in {s}'s model list (no list yet); {s} decides",
        .{ id, route, route },
    );
    var age_buffer: [32]u8 = undefined;
    const age = age_text(&age_buffer, now_ms - shown.fetched_ms);
    return arena.print(
        "{s} is not in {s}'s model list ({s} old); {s} decides",
        .{ id, route, age, route },
    );
}

/// An age in the largest whole unit: "40 s", "15 min", "3 h", "2 d".
pub fn age_text(buffer: *[32]u8, age_ms: i64) []const u8 {
    const seconds = @divFloor(@max(age_ms, 0), std.time.ms_per_s);
    const text = if (seconds < 60)
        std.mem.print(buffer, "{d} s", .{seconds})
    else if (seconds < 3600)
        std.mem.print(buffer, "{d} min", .{@divFloor(seconds, 60)})
    else if (seconds < 86_400)
        std.mem.print(buffer, "{d} h", .{@divFloor(seconds, 3600)})
    else
        std.mem.print(buffer, "{d} d", .{@divFloor(seconds, 86_400)});
    return text catch unreachable; // 32 bytes hold any i64 and its unit.
}

// ---------------------------------------------------------------------------
// Claude Code: the `initialize` reply of a stream-json child.
// ---------------------------------------------------------------------------

/// A parsed list of one source: its rows, the CLI version it names, and the effort names it
/// gave that are outside `Effort`.
pub const Parsed = struct {
    version: []const u8 = "",
    entries: []const Entry,
    efforts_dropped: u32 = 0,
};

/// The stream-json line types that the parser reads; any other line is skipped.
const ClaudeLineType = enum { control_response };
const ClaudeSubtype = enum { success, @"error" };

/// The members the parser reads. Only `account.tokenSource` is checked for `"none"` to reject an
/// unauthenticated default list; no account fields are ever stored or logged.
const ClaudeLine = struct {
    type: []const u8 = "",
    response: ?ClaudeResponse = null,
};

const ClaudeResponse = struct {
    subtype: []const u8 = "",
    request_id: []const u8 = "",
    response: ?ClaudeInit = null,
};

const ClaudeAccount = struct {
    tokenSource: ?[]const u8 = null,
    apiKeySource: ?[]const u8 = null,
};

const ClaudeInit = struct {
    claude_code_version: []const u8 = "",
    account: ?ClaudeAccount = null,
    models: []const ClaudeRow = &.{},
};

const ACCOUNT_SOURCE_NONE = "none";

const ClaudeRow = struct {
    value: ?[]const u8 = null,
    displayName: ?[]const u8 = null,
    resolvedModel: ?[]const u8 = null,
    overflow: bool = false,
    supportsEffort: bool = false,
    supportedEffortLevels: []const []const u8 = &.{},
    supportsThinkingOff: bool = false,
};

/// The list of one line of Claude's stdout when it is the `control_response` to
/// `request_id`; null for any other line. An error reply or a reply without `models` is
/// `BadOutput`. A reply whose `account.tokenSource` is `"none"` and whose `account.apiKeySource`
/// is absent or `"none"` is `NotLoggedIn` so an unauthenticated default list never replaces the
/// stored catalog. A row without `value` or with a bad id is dropped, not the list.
pub fn parse_claude_line(
    arena: Allocator,
    line: []const u8,
    request_id: []const u8,
) ClaudeParseError!?Parsed {
    if (line.len > BODY_BYTES_MAX) return error.BadOutput;
    const parsed = std.json.parseFromSliceLeaky(ClaudeLine, arena, line, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const line_type = std.meta.stringToEnum(ClaudeLineType, parsed.type) orelse return null;
    switch (line_type) {
        .control_response => {},
    }
    const response = parsed.response orelse return null;
    if (!std.mem.eql(u8, response.request_id, request_id)) return null;
    const subtype = std.meta.stringToEnum(ClaudeSubtype, response.subtype) orelse
        return error.BadOutput;
    switch (subtype) {
        .success => {},
        .@"error" => return error.BadOutput,
    }
    const init = response.response orelse return error.BadOutput;
    if (init.account) |account| {
        if (account.tokenSource) |source| {
            const no_api_key = if (account.apiKeySource) |key_source|
                std.mem.eql(u8, key_source, ACCOUNT_SOURCE_NONE)
            else
                true;
            if (std.mem.eql(u8, source, ACCOUNT_SOURCE_NONE) and no_api_key) {
                return error.NotLoggedIn;
            }
        }
    }
    return try claude_entries(arena, init);
}

/// The list in Claude's whole stdout: the first `control_response` line to `request_id`.
pub fn parse_claude_initialize(
    arena: Allocator,
    bytes: []const u8,
    request_id: []const u8,
) ClaudeParseError!Parsed {
    if (bytes.len > BODY_BYTES_MAX) return error.BadOutput;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        if (try parse_claude_line(arena, trimmed, request_id)) |found| return found;
    }
    return error.BadOutput;
}

fn claude_entries(arena: Allocator, init: ClaudeInit) error{OutOfMemory}!Parsed {
    var entries: std.ArrayList(Entry) = .empty;
    var dropped: u32 = 0;
    for (init.models) |row| {
        if (entries.items.len >= LISTED_MAX) break;
        const id = row.value orelse continue;
        if (!id_valid(id)) continue;
        const exists = for (entries.items) |prior| {
            if (std.mem.eql(u8, prior.id, id)) break true;
        } else false;
        if (exists) continue;
        var efforts: Efforts = .empty;
        if (row.supportsEffort) {
            for (row.supportedEffortLevels) |name| {
                if (std.meta.stringToEnum(Effort, name)) |effort| {
                    efforts.insert(effort);
                } else dropped += 1;
            }
        }
        if (row.supportsThinkingOff) efforts.insert(.off);
        const resolved = row.resolvedModel orelse "";
        const name = row.displayName orelse id;
        try entries.append(arena, .{
            .id = id,
            .name = name,
            .window = window_of(if (resolved.len > 0) resolved else id),
            .efforts = efforts,
            .resolved = resolved,
            .hidden = row.overflow,
        });
    }
    return .{
        .version = init.claude_code_version,
        .entries = entries.items,
        .efforts_dropped = dropped,
    };
}

pub const CodexInitReply = enum { ignore, ok };

pub const CodexPage = struct {
    entries: []const Entry = &.{},
    next_cursor: ?[]const u8 = null,
    efforts_dropped: u32 = 0,
};

const CodexIdProbe = struct {
    id: ?i64 = null,
    @"error": ?std.json.Value = null,
};

const CodexEffortRow = struct {
    reasoningEffort: ?[]const u8 = null,
};

const CodexRow = struct {
    id: ?[]const u8 = null,
    displayName: ?[]const u8 = null,
    hidden: bool = false,
    isDefault: bool = false,
    defaultReasoningEffort: ?[]const u8 = null,
    supportedReasoningEfforts: []const CodexEffortRow = &.{},
};

const CodexListResult = struct {
    nextCursor: ?[]const u8 = null,
    data: ?[]const CodexRow = null,
};

const CodexListLine = struct {
    id: ?i64 = null,
    result: ?CodexListResult = null,
    @"error": ?std.json.Value = null,
};

/// Reads one stdout line of `codex app-server` waiting for the `initialize` reply with
/// `request_id`. Notifications and other ids are ignored; a JSON-RPC error is `BadOutput`.
pub fn parse_codex_init_line(
    arena: Allocator,
    line: []const u8,
    request_id: u32,
) ParseError!CodexInitReply {
    if (line.len > BODY_BYTES_MAX) return error.BadOutput;
    const probe = std.json.parseFromSliceLeaky(CodexIdProbe, arena, line, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .ignore,
    };
    const id = probe.id orelse return .ignore;
    if (id != request_id) return .ignore;
    if (probe.@"error") |err_val| {
        if (err_val != .null) return error.BadOutput;
    }
    return .ok;
}

/// Reads one stdout line of `codex app-server` waiting for the `model/list` reply with
/// `request_id`. Notifications (no `id`) and other ids return null; a JSON-RPC error or a
/// reply without `result.data` is `BadOutput`.
pub fn parse_codex_line(
    arena: Allocator,
    line: []const u8,
    request_id: u32,
) ParseError!?CodexPage {
    if (line.len > BODY_BYTES_MAX) return error.BadOutput;
    const probe = std.json.parseFromSliceLeaky(CodexIdProbe, arena, line, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const id = probe.id orelse return null;
    if (id != request_id) return null;
    if (probe.@"error") |err_val| {
        if (err_val != .null) return error.BadOutput;
    }
    const parsed = std.json.parseFromSliceLeaky(CodexListLine, arena, line, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadOutput,
    };
    const result = parsed.result orelse return error.BadOutput;
    const data = result.data orelse return error.BadOutput;
    return try codex_page(arena, data, result.nextCursor);
}

/// The `model/list` reply for `request_id` in `bytes`, skipping notifications before it.
pub fn parse_codex_model_list(
    arena: Allocator,
    bytes: []const u8,
    request_id: u32,
) ParseError!CodexPage {
    if (bytes.len > BODY_BYTES_MAX) return error.BadOutput;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        if (try parse_codex_line(arena, trimmed, request_id)) |page| return page;
    }
    return error.BadOutput;
}

fn codex_page(
    arena: Allocator,
    rows: []const CodexRow,
    next_cursor: ?[]const u8,
) error{OutOfMemory}!CodexPage {
    var entries: std.ArrayList(Entry) = .empty;
    var dropped: u32 = 0;
    for (rows) |row| {
        if (entries.items.len >= LISTED_MAX) break;
        const id = row.id orelse continue;
        if (!id_valid(id)) continue;
        const exists = for (entries.items) |prior| {
            if (std.mem.eql(u8, prior.id, id)) break true;
        } else false;
        if (exists) continue;
        var efforts: Efforts = .empty;
        for (row.supportedReasoningEfforts) |item| {
            const label = item.reasoningEffort orelse continue;
            if (std.meta.stringToEnum(Effort, label)) |effort| {
                efforts.insert(effort);
            } else dropped += 1;
        }
        var default_effort: ?Effort = null;
        if (row.defaultReasoningEffort) |label| {
            if (label.len > 0) {
                if (std.meta.stringToEnum(Effort, label)) |effort| {
                    default_effort = effort;
                } else dropped += 1;
            }
        }
        const name = if (row.displayName) |label|
            (if (label.len > 0) label else id)
        else
            id;
        try entries.append(arena, .{
            .id = id,
            .name = name,
            .window = 0,
            .efforts = efforts,
            .default_effort = default_effort,
            .hidden = row.hidden,
            .is_default = row.isDefault,
        });
    }
    const cursor = if (next_cursor) |value|
        (if (value.len > 0) value else null)
    else
        null;
    return .{
        .entries = entries.items,
        .next_cursor = cursor,
        .efforts_dropped = dropped,
    };
}

const CodexHttpVisibility = enum { list, hide };

const CodexHttpRow = struct {
    slug: ?[]const u8 = null,
    id: ?[]const u8 = null,
    display_name: ?[]const u8 = null,
    context_window: ?i64 = null,
    visibility: ?[]const u8 = null,
};

const CodexHttpBody = struct {
    models: ?[]const CodexHttpRow = null,
};

fn openai_chat_id(id: []const u8) bool {
    const prefixes = [_][]const u8{ "gpt-", "chatgpt-", "codex-", "o1", "o3", "o4" };
    const chat = for (prefixes) |prefix| {
        if (std.mem.startsWith(u8, id, prefix)) break true;
    } else false;
    if (!chat) return false;
    const other = [_][]const u8{
        "audio", "realtime", "transcribe", "tts", "image", "search", "deep-research",
    };
    for (other) |word| {
        if (std.mem.find(u8, id, word) != null) return false;
    }
    return true;
}

/// Parses `GET https://chatgpt.com/backend-api/codex/models` (`models[]{slug, display_name,
/// context_window, visibility}`). Hidden rows (`visibility: "hide"`), non-chat ids and bad ids
/// are dropped; at most `LISTED_MAX` unique rows.
pub fn parse_codex_http(
    arena: Allocator,
    body: []const u8,
) ParseError!Parsed {
    if (body.len > BODY_BYTES_MAX) return error.BadOutput;
    const parsed = std.json.parseFromSliceLeaky(CodexHttpBody, arena, body, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadOutput,
    };
    const rows = parsed.models orelse return error.BadOutput;
    var entries: std.ArrayList(Entry) = .empty;
    for (rows) |row| {
        if (entries.items.len >= LISTED_MAX) break;
        const raw_id = if (row.slug) |slug|
            (if (slug.len > 0) slug else (row.id orelse ""))
        else
            (row.id orelse "");
        if (!id_valid(raw_id) or !openai_chat_id(raw_id)) continue;
        if (row.visibility) |vis| {
            if (std.meta.stringToEnum(CodexHttpVisibility, vis) == .hide) continue;
        }
        const exists = for (entries.items) |prior| {
            if (std.mem.eql(u8, prior.id, raw_id)) break true;
        } else false;
        if (exists) continue;
        const name = if (row.display_name) |label|
            (if (label.len > 0) label else raw_id)
        else
            raw_id;
        const window: u32 = if (row.context_window) |w|
            std.math.cast(u32, w) orelse 0
        else
            0;
        try entries.append(arena, .{
            .id = raw_id,
            .name = name,
            .window = window,
        });
    }
    return .{ .entries = entries.items };
}

// ---------------------------------------------------------------------------
// The cache file: `<catalogs>/<route>.json`, folder 0700, file 0600.
// ---------------------------------------------------------------------------

/// The file form of an entry: the effort set as a list of names.
const FileEntry = struct {
    id: []const u8,
    name: []const u8,
    window: u32 = 0,
    efforts: []const Effort = &.{},
    default_effort: ?Effort = null,
    resolved: []const u8 = "",
    hidden: bool = false,
    is_default: bool = false,
};

/// The file form of a list. It holds no token, cookie, Authorization value or account:
/// `key_tag` is a one-way hash prefix.
const FileList = struct {
    format: u32 = FILE_FORMAT,
    route: []const u8,
    source: Source,
    fetched_ms: i64 = 0,
    version: []const u8 = "",
    key_tag: []const u8,
    failure: ?Failure = null,
    failed_ms: i64 = 0,
    entries: []const FileEntry = &.{},
};

/// The bytes of the cache file of `list`.
pub fn encode(arena: Allocator, list: *const List) error{OutOfMemory}![]u8 {
    const entries = try arena.alloc(FileEntry, list.entries.len);
    for (list.entries, entries) |entry, *out| {
        var names: std.ArrayList(Effort) = .empty;
        var it = entry.efforts.iterator();
        while (it.next()) |effort| try names.append(arena, effort);
        out.* = .{
            .id = entry.id,
            .name = entry.name,
            .window = entry.window,
            .efforts = names.items,
            .default_effort = entry.default_effort,
            .resolved = entry.resolved,
            .hidden = entry.hidden,
            .is_default = entry.is_default,
        };
    }
    const file: FileList = .{
        .route = list.route,
        .source = list.source,
        .fetched_ms = list.fetched_ms,
        .version = list.version,
        .key_tag = &list.key_tag,
        .failure = list.failure,
        .failed_ms = list.failed_ms,
        .entries = entries,
    };
    return std.json.Stringify.valueAlloc(arena, file, .{});
}

/// The list of a cache file, as `cached`. A file of another format, with a bad id or an
/// unknown enum name is `BadOutput`.
pub fn decode(arena: Allocator, bytes: []const u8) ParseError!List {
    if (bytes.len > BODY_BYTES_MAX) return error.BadOutput;
    const file = std.json.parseFromSliceLeaky(FileList, arena, bytes, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadOutput,
    };
    if (file.format != FILE_FORMAT) return error.BadOutput;
    if (!route_valid(file.route)) return error.BadOutput;
    if (file.key_tag.len != KEY_TAG_BYTES) return error.BadOutput;
    if (file.entries.len > LISTED_MAX) return error.BadOutput;
    const entries = try arena.alloc(Entry, file.entries.len);
    for (file.entries, entries) |entry, *out| {
        if (!id_valid(entry.id)) return error.BadOutput;
        var efforts: Efforts = .empty;
        for (entry.efforts) |effort| efforts.insert(effort);
        out.* = .{
            .id = entry.id,
            .name = entry.name,
            .window = entry.window,
            .efforts = efforts,
            .default_effort = entry.default_effort,
            .resolved = entry.resolved,
            .hidden = entry.hidden,
            .is_default = entry.is_default,
        };
    }
    return .{
        .route = file.route,
        .source = file.source,
        .origin = .cached,
        .fetched_ms = file.fetched_ms,
        .version = file.version,
        .key_tag = file.key_tag[0..KEY_TAG_BYTES].*,
        .failure = file.failure,
        .failed_ms = file.failed_ms,
        .entries = entries,
    };
}

/// The cache folder: `YMIR_CATALOGS_DIR`, else `<state_root>/catalogs`; "" with neither.
pub fn catalogs_dir(
    arena: Allocator,
    env: *const std.process.Environ.Map,
    state_root: []const u8,
) error{OutOfMemory}![]const u8 {
    if (env.get(CATALOGS_ENV)) |dir| {
        if (dir.len > 0) return dir;
    }
    if (state_root.len == 0) return "";
    return std.fs.path.join(arena, &.{ state_root, CATALOGS_FOLDER });
}

/// A file name of the route in the cache folder.
const FileKind = enum {
    list,
    temp,
    lock,

    fn suffix(kind: FileKind) []const u8 {
        return switch (kind) {
            .list => ".json",
            .temp => ".json.tmp",
            .lock => ".lock",
        };
    }
};

fn file_path(
    buffer: *[std.fs.max_path_bytes]u8,
    dir: []const u8,
    route: []const u8,
    kind: FileKind,
) error{NameTooLong}![]const u8 {
    assert(route_valid(route));
    return std.mem.print(buffer, "{s}/{s}{s}", .{ dir, route, kind.suffix() }) catch
        error.NameTooLong;
}

pub const WriteError = error{ OutOfMemory, NameTooLong, WriteFailed };

const DIR_PERMISSIONS: std.Io.File.Permissions =
    if (builtin.os.tag == .windows) .default_dir else .fromMode(0o700);
const FILE_PERMISSIONS: std.Io.File.Permissions =
    if (builtin.os.tag == .windows) .default_file else .fromMode(0o600);

/// Makes the cache folder (0700) and its parents.
pub fn make_dir(io: std.Io, dir: []const u8) error{WriteFailed}!void {
    assert(dir.len > 0);
    if (std.fs.path.dirname(dir)) |parent| {
        std.Io.Dir.cwd().createDirPath(io, parent) catch return error.WriteFailed;
    }
    std.Io.Dir.cwd().createDir(io, dir, DIR_PERMISSIONS) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return error.WriteFailed,
    };
}

/// Writes the cache file of `list` through a temp file and a rename. The folder is made
/// 0700 and the file 0600. The caller holds the route's lock.
pub fn write(io: std.Io, scratch: Allocator, dir: []const u8, list: *const List) WriteError!void {
    assert(dir.len > 0);
    if (!route_valid(list.route)) return error.WriteFailed;
    const bytes = try encode(scratch, list);
    try make_dir(io, dir);
    var temp_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var list_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const temp = try file_path(&temp_buffer, dir, list.route, .temp);
    const path = try file_path(&list_buffer, dir, list.route, .list);
    std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = temp,
        .data = bytes,
        .flags = .{ .permissions = FILE_PERMISSIONS },
    }) catch return error.WriteFailed;
    std.Io.Dir.cwd().rename(temp, .cwd(), path, io) catch return error.WriteFailed;
}

/// A cache file read: the list and the stamp that tells a newer file.
pub const Read = struct {
    list: List,
    stamp: Stamp,
};

/// The modification time and size of a cache file.
pub const Stamp = struct {
    mtime_ns: i96,
    size: u64,
};

fn stamp_of(io: std.Io, path: []const u8) ?Stamp {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    return .{ .mtime_ns = stat.mtime.nanoseconds, .size = stat.size };
}

/// The route's cache file, or null when there is none or it does not decode.
pub fn read(
    arena: Allocator,
    io: std.Io,
    dir: []const u8,
    route: []const u8,
) error{OutOfMemory}!?Read {
    if (dir.len == 0) return null;
    if (!route_valid(route)) return null;
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = file_path(&buffer, dir, route, .list) catch return null;
    const stamp = stamp_of(io, path) orelse return null;
    const limit: std.Io.Limit = .limited(BODY_BYTES_MAX);
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, arena, limit) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
    const list = decode(arena, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadOutput => return null,
    };
    if (!std.mem.eql(u8, list.route, route)) return null;
    return .{ .list = list, .stamp = stamp };
}

/// Takes the route's refresh lock: an exclusive create of `<route>.lock`. A lock older than
/// `LOCK_STALE_MS` is stale and is taken over once. False: another runner refreshes; use the
/// file as it is.
pub fn lock(io: std.Io, dir: []const u8, route: []const u8, now_ms: i64) bool {
    assert(route_valid(route));
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = file_path(&buffer, dir, route, .lock) catch return false;
    for (0..2) |attempt| {
        const file = std.Io.Dir.cwd().createFile(io, path, .{
            .exclusive = true,
            .permissions = FILE_PERMISSIONS,
        }) catch |err| switch (err) {
            error.PathAlreadyExists => {
                if (attempt > 0) return false;
                const stamp = stamp_of(io, path) orelse continue;
                const mtime_ms: i64 = @intCast(@divFloor(stamp.mtime_ns, std.time.ns_per_ms));
                const age_ms = now_ms - mtime_ms;
                if (age_ms < LOCK_STALE_MS) return false;
                std.Io.Dir.cwd().deleteFile(io, path) catch return false;
                continue;
            },
            else => return false,
        };
        file.close(io);
        return true;
    }
    return false;
}

/// Gives the route's refresh lock back.
pub fn unlock(io: std.Io, dir: []const u8, route: []const u8) void {
    assert(route_valid(route));
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = file_path(&buffer, dir, route, .lock) catch return;
    std.Io.Dir.cwd().deleteFile(io, path) catch |err| {
        std.log.warn("model catalog: lock of {s} not removed: {t}", .{ route, err });
    };
}

/// The parsed cache file of one route in memory, read again only when the file changes.
/// Every runner of the user sees one list.
pub const Shown = struct {
    arena: std.heap.ArenaAllocator,
    list: ?List = null,
    stamp: ?Stamp = null,

    pub fn init(gpa: Allocator) Shown {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(shown: *Shown) void {
        shown.arena.deinit();
        shown.* = undefined;
    }

    /// Reads the route's file again when its stamp changed; no file clears the list.
    pub fn reload(
        shown: *Shown,
        io: std.Io,
        dir: []const u8,
        route: []const u8,
    ) error{OutOfMemory}!void {
        if (dir.len == 0 or !route_valid(route)) return;
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = file_path(&buffer, dir, route, .list) catch return;
        const stamp = stamp_of(io, path);
        if (stamp) |now| {
            if (shown.stamp) |prior| {
                if (prior.mtime_ns == now.mtime_ns and prior.size == now.size) return;
            }
        } else if (shown.stamp == null) return;
        _ = shown.arena.reset(.retain_capacity);
        shown.list = null;
        shown.stamp = null;
        if (stamp == null) return;
        const found = try read(shown.arena.allocator(), io, dir, route) orelse return;
        shown.list = found.list;
        shown.stamp = found.stamp;
    }

    /// The list in memory, or null when the route has no file.
    pub fn get(shown: *const Shown) ?*const List {
        if (shown.list) |*list| return list;
        return null;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn sample_list(entries: []const Entry, fetched_ms: i64) List {
    return .{
        .route = "claude-code",
        .source = .claude_initialize,
        .origin = .live,
        .fetched_ms = fetched_ms,
        .version = "2.1.336",
        .key_tag = key_tag_of(""),
        .entries = entries,
    };
}

fn temp_dir(arena: Allocator, tmp: *testing.TmpDir) ![]const u8 {
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    return std.fs.path.join(arena, &.{ root, CATALOGS_FOLDER });
}

test "model_catalog: claude initialize gives ids, names, efforts and hidden rows" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const models =
        "[{\"value\":\"default\",\"resolvedModel\":\"claude-opus-5-5\"," ++
        "\"displayName\":\"Default (recommended)\",\"supportsEffort\":true," ++
        "\"supportedEffortLevels\":[\"low\",\"medium\",\"high\",\"xhigh\",\"max\",\"turbo\"]," ++
        "\"supportsThinkingOff\":false}," ++
        "{\"value\":\"fable\",\"resolvedModel\":\"claude-fable-5-2\"," ++
        "\"displayName\":\"Fable 5.2\",\"supportsEffort\":true," ++
        "\"supportedEffortLevels\":[\"low\",\"high\"]}," ++
        "{\"value\":\"claude-haiku-4-5-20251001\",\"displayName\":\"Haiku 4.5\"," ++
        "\"overflow\":true,\"supportsThinkingOff\":true}," ++
        "{\"displayName\":\"no value\"},{\"value\":\"bad id\"},{\"value\":\"fable\"}]";
    const bytes =
        "{\"type\":\"system\",\"subtype\":\"hook\"}\n" ++
        "{\"type\":\"control_response\",\"response\":{\"subtype\":\"success\"," ++
        "\"request_id\":\"other\"}}\n" ++
        "{\"type\":\"control_response\",\"response\":{\"subtype\":\"success\"," ++
        "\"request_id\":\"r1\",\"response\":{\"claude_code_version\":\"2.1.336\"," ++
        "\"account\":{\"email\":\"a@b.c\"},\"models\":" ++ models ++ "}}}\n";
    const parsed = try parse_claude_initialize(arena, bytes, "r1");
    try testing.expectEqualStrings("2.1.336", parsed.version);
    try testing.expectEqual(3, parsed.entries.len);
    try testing.expectEqual(1, parsed.efforts_dropped);
    const first = parsed.entries[0];
    try testing.expectEqualStrings("default", first.id);
    try testing.expectEqualStrings("Default (recommended)", first.name);
    try testing.expectEqualStrings("claude-opus-5-5", first.resolved);
    try testing.expectEqual(1_000_000, first.window);
    try testing.expect(first.efforts.contains(.max));
    try testing.expect(first.efforts.contains(.xhigh));
    try testing.expect(!first.efforts.contains(.off));
    try testing.expectEqual(5, first.efforts.count());
    const fable = parsed.entries[1];
    try testing.expectEqualStrings("fable", fable.id);
    try testing.expectEqual(2, fable.efforts.count());
    const haiku = parsed.entries[2];
    try testing.expect(haiku.hidden);
    try testing.expectEqual(0, haiku.window);
    try testing.expect(haiku.efforts.contains(.off));
    try testing.expectEqual(1, haiku.efforts.count());
}

test "model_catalog: an error reply or no reply is bad output" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectError(error.BadOutput, parse_claude_initialize(
        arena,
        "{\"type\":\"control_response\"," ++
            "\"response\":{\"subtype\":\"error\",\"request_id\":\"r1\"}}",
        "r1",
    ));
    try testing.expectError(error.BadOutput, parse_claude_initialize(arena, "not json\n", "r1"));
}

test "model_catalog: claude tokenSource none is NotLoggedIn unless apiKeySource is set" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const none_line =
        "{\"type\":\"control_response\",\"response\":{\"subtype\":\"success\"," ++
        "\"request_id\":\"r1\",\"response\":{\"claude_code_version\":\"2.1.336\"," ++
        "\"account\":{\"tokenSource\":\"none\"}," ++
        "\"models\":[{\"value\":\"fable\",\"displayName\":\"Fable\"}]}}}\n";
    try testing.expectError(error.NotLoggedIn, parse_claude_initialize(arena, none_line, "r1"));

    const both_none_line =
        "{\"type\":\"control_response\",\"response\":{\"subtype\":\"success\"," ++
        "\"request_id\":\"r1\",\"response\":{\"claude_code_version\":\"2.1.336\"," ++
        "\"account\":{\"tokenSource\":\"none\",\"apiKeySource\":\"none\"}," ++
        "\"models\":[{\"value\":\"fable\",\"displayName\":\"Fable\"}]}}}\n";
    try testing.expectError(
        error.NotLoggedIn,
        parse_claude_initialize(arena, both_none_line, "r1"),
    );

    const api_key_line =
        "{\"type\":\"control_response\",\"response\":{\"subtype\":\"success\"," ++
        "\"request_id\":\"r1\",\"response\":{\"claude_code_version\":\"2.1.336\"," ++
        "\"account\":{\"tokenSource\":\"none\",\"apiKeySource\":\"/login managed key\"}," ++
        "\"models\":[{\"value\":\"fable\",\"displayName\":\"Fable\"}]}}}\n";
    const api_key_parsed = try parse_claude_initialize(arena, api_key_line, "r1");
    try testing.expectEqual(@as(usize, 1), api_key_parsed.entries.len);
    try testing.expectEqualStrings("fable", api_key_parsed.entries[0].id);

    const helper_key_line =
        "{\"type\":\"control_response\",\"response\":{\"subtype\":\"success\"," ++
        "\"request_id\":\"r1\",\"response\":{\"claude_code_version\":\"2.1.336\"," ++
        "\"account\":{\"tokenSource\":\"none\",\"apiKeySource\":\"apiKeyHelper\"}," ++
        "\"models\":[{\"value\":\"fable\",\"displayName\":\"Fable\"}]}}}\n";
    const helper_parsed = try parse_claude_initialize(arena, helper_key_line, "r1");
    try testing.expectEqual(@as(usize, 1), helper_parsed.entries.len);
    try testing.expectEqualStrings("fable", helper_parsed.entries[0].id);

    const oauth_line =
        "{\"type\":\"control_response\",\"response\":{\"subtype\":\"success\"," ++
        "\"request_id\":\"r1\",\"response\":{\"claude_code_version\":\"2.1.336\"," ++
        "\"account\":{\"tokenSource\":\"oauth\"}," ++
        "\"models\":[{\"value\":\"fable\",\"displayName\":\"Fable\"}]}}}\n";
    const parsed = try parse_claude_initialize(arena, oauth_line, "r1");
    try testing.expectEqual(@as(usize, 1), parsed.entries.len);
    try testing.expectEqualStrings("fable", parsed.entries[0].id);
}

test "model_catalog: a failed refresh keeps the last list and its age" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try temp_dir(arena, &tmp);
    const entries = [_]Entry{.{ .id = "fable", .name = "Fable 5.2" }};
    var list = sample_list(&entries, 1_000);
    list.failure = .timeout;
    list.failed_ms = 5_000;
    try write(testing.io, arena, dir, &list);
    const found = (try read(arena, testing.io, dir, "claude-code")).?;
    try testing.expectEqual(.cached, found.list.origin);
    try testing.expectEqual(1_000, found.list.fetched_ms);
    try testing.expectEqual(.timeout, found.list.failure.?);
    try testing.expectEqualStrings("fable", found.list.entries[0].id);
    // The retry waits RETRY_MS after the failure, then the refresh is due again.
    const tag = key_tag_of("");
    const retry_at = 5_000 + RETRY_MS;
    try testing.expectEqual(null, refresh_due(&found.list, retry_at - 1, tag, "2.1.336", 0));
    try testing.expectEqual(.failed, refresh_due(&found.list, retry_at, tag, "2.1.336", 0));
    const later = 1_000 + 3 * std.time.ms_per_hour;
    const warning = try unlisted_warning(arena, "nova", "claude-code", &found.list, later);
    try testing.expectEqualStrings(
        "nova is not in claude-code's model list (3 h old); claude-code decides",
        warning,
    );
}

test "model_catalog: refresh is due without a file, when old, and on a key or version change" {
    const tag = key_tag_of("token-a");
    const entries = [_]Entry{.{ .id = "opus", .name = "Opus" }};
    var list = sample_list(&entries, 0);
    list.key_tag = tag;
    try testing.expectEqual(.no_list, refresh_due(null, 0, tag, "", REFRESH_INTERVAL_MS));
    const every = REFRESH_INTERVAL_MS;
    try testing.expectEqual(null, refresh_due(&list, every - 1, tag, "2.1.336", every));
    try testing.expectEqual(.stale, refresh_due(&list, every, tag, "2.1.336", every));
    try testing.expectEqual(null, refresh_due(&list, REFRESH_INTERVAL_MS, tag, "2.1.336", 0));
    const other = key_tag_of("token-b");
    try testing.expectEqual(.key_changed, refresh_due(&list, 1, other, "2.1.336", 0));
    try testing.expectEqual(.version_changed, refresh_due(&list, 1, tag, "2.1.340", 0));
}

test "model_catalog: another key_tag marks the file cached" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try temp_dir(arena, &tmp);
    const entries = [_]Entry{.{ .id = "opus", .name = "Opus" }};
    var list = sample_list(&entries, 1_000);
    list.key_tag = key_tag_of("token-a");
    try write(testing.io, arena, dir, &list);
    var shown: Shown = .init(testing.allocator);
    defer shown.deinit();
    try shown.reload(testing.io, dir, "claude-code");
    const got = shown.get().?;
    const other = key_tag_of("token-b");
    try testing.expectEqual(.key_changed, refresh_due(got, 1_001, other, "2.1.336", 0));
    try testing.expectEqual(null, refresh_due(got, 1_001, key_tag_of("token-a"), "2.1.336", 0));
}

test "model_catalog: the file holds no credential and is 0600 in a 0700 folder" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try temp_dir(arena, &tmp);
    const efforts: Efforts = .initMany(&.{ .low, .max });
    const entries = [_]Entry{.{ .id = "opus", .name = "Opus", .efforts = efforts }};
    var list = sample_list(&entries, 1_000);
    const secret = "sk-ant-oat01-secret-value";
    list.key_tag = key_tag_of(secret);
    try write(testing.io, arena, dir, &list);
    const path = try std.fs.path.join(arena, &.{ dir, "claude-code.json" });
    const limit: std.Io.Limit = .limited(BODY_BYTES_MAX);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, arena, limit);
    try testing.expect(std.mem.find(u8, bytes, secret) == null);
    try testing.expect(std.mem.find(u8, bytes, "\"efforts\":[\"low\",\"max\"]") != null);
    if (builtin.os.tag != .windows) {
        const file_stat = try std.Io.Dir.cwd().statFile(testing.io, path, .{});
        try testing.expectEqual(0o600, file_stat.permissions.toMode() & 0o777);
        const dir_stat = try std.Io.Dir.cwd().statFile(testing.io, dir, .{});
        try testing.expectEqual(0o700, dir_stat.permissions.toMode() & 0o777);
    }
    const back = (try read(arena, testing.io, dir, "claude-code")).?;
    try testing.expect(back.list.entries[0].efforts.contains(.max));
    try testing.expectEqualSlices(u8, &list.key_tag, &back.list.key_tag);
}

test "model_catalog: a seed shows only without a file" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try temp_dir(arena, &tmp);
    var shown: Shown = .init(testing.allocator);
    defer shown.deinit();
    try shown.reload(testing.io, dir, "claude-code");
    try testing.expectEqual(null, shown.get());
    const entries = [_]Entry{.{ .id = "fable", .name = "Fable" }};
    const list = sample_list(&entries, 1_000);
    try write(testing.io, arena, dir, &list);
    try shown.reload(testing.io, dir, "claude-code");
    try testing.expectEqualStrings("fable", shown.get().?.entries[0].id);
    const path = try std.fs.path.join(arena, &.{ dir, "claude-code.json" });
    try std.Io.Dir.cwd().deleteFile(testing.io, path);
    try shown.reload(testing.io, dir, "claude-code");
    try testing.expectEqual(null, shown.get());
}

test "model_catalog: one refresh lock per route; a stale lock is taken over" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try temp_dir(arena, &tmp);
    try std.Io.Dir.cwd().createDirPath(testing.io, dir);
    const now_ms = std.Io.Clock.real.now(testing.io).toMilliseconds();
    try testing.expect(lock(testing.io, dir, "claude-code", now_ms));
    try testing.expect(!lock(testing.io, dir, "claude-code", now_ms));
    try testing.expect(lock(testing.io, dir, "claude-code", now_ms + LOCK_STALE_MS + 1_000));
    unlock(testing.io, dir, "claude-code");
    try testing.expect(lock(testing.io, dir, "claude-code", now_ms));
    unlock(testing.io, dir, "claude-code");
}

test "model_catalog: ids, routes and windows" {
    try testing.expect(id_valid("claude-fable-5-2"));
    try testing.expect(!id_valid(""));
    try testing.expect(!id_valid("a b"));
    try testing.expect(!id_valid("opus[1m]"));
    const long: [ID_BYTES_MAX + 1]u8 = @splat('x');
    try testing.expect(!id_valid(&long));
    try testing.expect(route_valid("claude-code"));
    try testing.expect(!route_valid("../x"));
    try testing.expect(!route_valid("Claude"));
    try testing.expectEqual(1_000_000, window_of("claude-sonnet-5"));
    try testing.expectEqual(1_000_000, window_of("claude-opus-4-7"));
    try testing.expectEqual(0, window_of("claude-opus-4-5"));
    try testing.expectEqual(0, window_of("gpt-6"));
}

test "model_catalog: claude 5.6 models resolve with 1M context window" {
    try testing.expect(id_valid("claude-opus-5-6"));
    try testing.expect(id_valid("claude-sonnet-5-6"));
    try testing.expectEqual(@as(u32, 1_000_000), window_of("claude-opus-5-6"));
    try testing.expectEqual(@as(u32, 1_000_000), window_of("claude-sonnet-5-6"));
    try testing.expectEqual(@as(u32, 1_000_000), window_of("claude-opus-5.6"));
    try testing.expectEqual(@as(u32, 1_000_000), window_of("claude-sonnet-5.6"));

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const models =
        "[{\"value\":\"opus\",\"resolvedModel\":\"claude-opus-5-6\"," ++
        "\"displayName\":\"Opus 5.6\",\"supportsEffort\":true," ++
        "\"supportedEffortLevels\":[\"low\",\"medium\",\"high\",\"max\"]}," ++
        "{\"value\":\"sonnet\",\"resolvedModel\":\"claude-sonnet-5-6\"," ++
        "\"displayName\":\"Sonnet 5.6\",\"supportsEffort\":true," ++
        "\"supportedEffortLevels\":[\"low\",\"medium\",\"high\"]}," ++
        "{\"value\":\"claude-opus-5-6\",\"displayName\":\"Claude Opus 5.6\"}," ++
        "{\"value\":\"claude-sonnet-5-6\",\"displayName\":\"Claude Sonnet 5.6\"}]";
    const line =
        "{\"type\":\"control_response\",\"response\":{\"subtype\":\"success\"," ++
        "\"request_id\":\"r56\",\"response\":{\"claude_code_version\":\"2.1.9\"," ++
        "\"models\":" ++ models ++ "}}}";
    const parsed = try parse_claude_initialize(arena, line, "r56");
    try testing.expectEqual(@as(usize, 4), parsed.entries.len);
    try testing.expectEqualStrings("claude-opus-5-6", parsed.entries[0].resolved);
    try testing.expectEqual(@as(u32, 1_000_000), parsed.entries[0].window);
    try testing.expectEqualStrings("claude-sonnet-5-6", parsed.entries[1].resolved);
    try testing.expectEqual(@as(u32, 1_000_000), parsed.entries[1].window);
    try testing.expectEqual(@as(u32, 1_000_000), parsed.entries[2].window);
    try testing.expectEqual(@as(u32, 1_000_000), parsed.entries[3].window);
}
