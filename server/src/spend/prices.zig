//! Model prices in ymir.db's `model_price`. Spend owns the table: the server fetches the
//! price list from `SOURCE_URL`, replaces the fetched rows of that source as one set, and keeps
//! the rows a person set by hand. A manual row always wins; else the newest fetched row.
//!
//! Prices are USD per million tokens. A row's `snapshot` is JSON: `rates` (`input` and
//! `output`, optional `cache_read` and `cache_write`) and optional `tiers`, each
//! `{"above_tokens":N,"rates":{...}}` in rising order. The cost reader also reads an optional
//! `cache_write_1h` (a person's row may set it; the list has none). An unknown cache rate stays
//! absent: it never counts as free.
//!
//! The price of a call is looked up with the model's own provider first; only when no row is
//! found, with the provider whose API price a subscription is estimated at (`fallback_provider`).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const sqlite = @import("../store/sqlite.zig");

const Db = sqlite.Db;

/// The public price list: provider map, each with a `models` map, each with a `cost` object.
pub const SOURCE_URL = "https://models.dev/api.json";
/// The secondary flat per-token public price catalog.
pub const SECONDARY_SOURCE_URL =
    "https://raw.githubusercontent.com/BerriAI/litellm/main/" ++
    "model_prices_and_context_window.json";
/// Freshness window for fetched price catalogs (24 hours).
pub const REFRESH_TTL_MS: i64 = 24 * 3600 * 1000;
/// Retention window for stale cached price rows (15 days).
pub const STALE_TTL_MS: i64 = 15 * 24 * 3600 * 1000;
/// Maximum accepted rate in USD per million tokens; guards against remote catalog overflow.
pub const MAX_RATE_PER_MILLION: f64 = 1_000_000.0;
/// The most priced models one refresh keeps.
pub const ROWS_MAX: u32 = 50_000;
/// The most tiers of one price.
pub const TIERS_MAX: u32 = 8;
/// The largest price list read.
pub const RESPONSE_BYTES_MAX: u32 = 16 << 20;
/// The context size of the list's older `context_over_200k` field.
pub const LEGACY_CONTEXT_THRESHOLD: i64 = 200_000;

pub const Currency = enum { USD };
pub const Unit = enum { per_million_tokens };
pub const Kind = enum { manual, fetched };
pub const State = enum { valid, estimated };

pub const Price = PriceRow(false);
pub const PriceInput = PriceRow(true);

fn PriceRow(comptime input: bool) type {
    return struct {
        provider: []const u8,
        model: []const u8,
        kind: Kind,
        /// Empty for a manual row; the list's URL for a fetched one.
        source_url: []const u8,
        /// Milliseconds since the epoch; a manual row may use 0.
        fetched_at: i64,
        currency: if (input) []const u8 else Currency = if (input) @tagName(Currency.USD) else .USD,
        unit: if (input) []const u8 else Unit = if (input)
            @tagName(Unit.per_million_tokens)
        else
            .per_million_tokens,
        state: State = .valid,
        snapshot: []const u8,
    };
}

fn decode_price(input: PriceInput) error{BadValue}!Price {
    return .{
        .provider = input.provider,
        .model = input.model,
        .kind = input.kind,
        .source_url = input.source_url,
        .fetched_at = input.fetched_at,
        .state = input.state,
        .snapshot = input.snapshot,
        .currency = std.meta.stringToEnum(Currency, input.currency) orelse return error.BadValue,
        .unit = std.meta.stringToEnum(Unit, input.unit) orelse return error.BadValue,
    };
}

/// What one refresh read: the rows, or the one-line reason it read none.
pub const Parsed = union(enum) { rows: []PriceInput, failure: []const u8 };

/// The network side of a refresh: one URL to its bytes, at most `bytes_max`.
pub const Source = struct {
    context: *anyopaque,
    fetch_fn: *const fn (
        context: *anyopaque,
        arena: Allocator,
        url: []const u8,
        bytes_max: u32,
    ) Allocator.Error!Fetched,

    pub const Fetched = union(enum) { data: []const u8, failure: []const u8 };

    pub fn fetch(
        source: Source,
        arena: Allocator,
        url: []const u8,
        bytes_max: u32,
    ) Allocator.Error!Fetched {
        return source.fetch_fn(source.context, arena, url, bytes_max);
    }
};

/// The source over HTTP with the host's client.
pub const HttpSource = struct {
    client: *std.http.Client,

    pub fn source(http: *HttpSource) Source {
        return .{ .context = http, .fetch_fn = fetch };
    }

    fn fetch(
        context: *anyopaque,
        arena: Allocator,
        url: []const u8,
        bytes_max: u32,
    ) Allocator.Error!Source.Fetched {
        const http: *HttpSource = @ptrCast(@alignCast(context));
        var body: std.Io.Writer = .fixed(try arena.alloc(u8, bytes_max));
        const result = http.client.fetch(
            .{ .location = .{ .url = url }, .response_writer = &body },
        ) catch |err| switch (err) {
            error.WriteFailed => return .{ .failure = "the price list is too large" },
            else => return .{ .failure = try arena.print(
                "cannot fetch the price list: {t}",
                .{err},
            ) },
        };
        if (result.status != .ok) return .{ .failure = try arena.print(
            "the price list answered HTTP {d}",
            .{@backingInt(result.status)},
        ) };
        return .{ .data = body.buffered() };
    }
};

/// `BadValue`: an invalid, empty or repeated price, or a stored row that is not valid.
/// `Cancelled`: the caller's flag was set before the commit; nothing changed.
pub const Error = sqlite.Error || Allocator.Error || error{ BadValue, Cancelled };

/// Outcome of refreshing one fetched price catalog.
pub const SourceRefresh = struct {
    source_url: []const u8,
    rows_written: u32 = 0,
    failure: ?[]const u8 = null,
};

/// Outcome of refreshing both fetched price catalogs independently.
pub const RefreshReport = struct {
    primary: SourceRefresh,
    secondary: SourceRefresh,

    pub fn any_ok(report: RefreshReport) bool {
        return report.primary.failure == null or report.secondary.failure == null;
    }
};

/// Fetches the list, parses it and replaces the fetched rows of `SOURCE_URL`. Null on
/// success; else the reason, and the old rows stay.
pub fn refresh(db: Db, arena: Allocator, source: Source, now_ms: i64) Error!?[]const u8 {
    const outcome = try refresh_source(db, arena, source, SOURCE_URL, parse, now_ms);
    return outcome.failure;
}

/// Refreshes `SOURCE_URL` and `SECONDARY_SOURCE_URL` independently. Any fetch, parse, or
/// validation failure on one source leaves its cached rows intact; manual rows always stay.
pub fn refresh_all(db: Db, arena: Allocator, source: Source, now_ms: i64) Error!RefreshReport {
    return .{
        .primary = try refresh_source(db, arena, source, SOURCE_URL, parse, now_ms),
        .secondary = try refresh_source(
            db,
            arena,
            source,
            SECONDARY_SOURCE_URL,
            parse_secondary_catalog,
            now_ms,
        ),
    };
}

fn refresh_source(
    db: Db,
    arena: Allocator,
    source: Source,
    source_url: []const u8,
    parse_fn: *const fn (Allocator, []const u8, i64) Allocator.Error!Parsed,
    now_ms: i64,
) Error!SourceRefresh {
    const text = switch (try source.fetch(arena, source_url, RESPONSE_BYTES_MAX)) {
        .data => |data| data,
        .failure => |why| return .{ .source_url = source_url, .failure = why },
    };
    const rows = switch (try parse_fn(arena, text, now_ms)) {
        .rows => |rows| rows,
        .failure => |why| return .{ .source_url = source_url, .failure = why },
    };
    replace_fetched(db, arena, source_url, rows, null) catch |err| switch (err) {
        error.BadValue => return .{
            .source_url = source_url,
            .failure = "the price list has an invalid or repeated price",
        },
        else => |rest| return rest,
    };
    return .{ .source_url = source_url, .rows_written = @intCast(rows.len) };
}

/// Newest `fetched_at` timestamp for `source_url`, or null when no fetched rows exist.
pub fn latest_fetched_at(db: Db, source_url: []const u8) sqlite.Error!?i64 {
    var statement = try db.prepare(
        "SELECT MAX(fetched_at) FROM model_price WHERE kind = 'fetched' AND source_url = ?",
    );
    defer statement.finalize();
    try statement.bind_text(1, source_url);
    if (!try statement.step()) return null;
    if (statement.column_type(0) == .null) return null;
    return statement.column_int(0);
}

/// True when `source_url` has no fetched rows or its newest row is at least `REFRESH_TTL_MS` old.
pub fn needs_refresh(db: Db, source_url: []const u8, now_ms: i64) sqlite.Error!bool {
    const latest = (try latest_fetched_at(db, source_url)) orelse return true;
    return now_ms -| latest >= REFRESH_TTL_MS;
}

/// Drops fetched rows older than `STALE_TTL_MS` relative to `now_ms`. Manual rows are never
/// deleted. Returns the number of removed rows.
pub fn prune_stale(db: Db, now_ms: i64) sqlite.Error!u64 {
    const cutoff = now_ms -| STALE_TTL_MS;
    db.lock();
    defer db.unlock();
    var statement = try db.prepare(
        "DELETE FROM model_price WHERE kind = 'fetched' AND fetched_at < ?",
    );
    defer statement.finalize();
    try statement.bind_int(1, cutoff);
    _ = try statement.step();
    return @intCast(@max(@as(i64, 0), db.changes()));
}

/// Reads the price list. Unpriced models are left out; one malformed price fails the whole
/// list, so a bad refresh never replaces good rows.
pub fn parse(arena: Allocator, text: []const u8, fetched_at: i64) Allocator.Error!Parsed {
    if (text.len > RESPONSE_BYTES_MAX) return .{ .failure = "the price list is too large" };
    if (fetched_at <= 0) return .{ .failure = "the price list time is invalid" };
    const root = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        text,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failure = "the price list is not valid JSON" },
    };
    if (root != .object or root.object.count() == 0)
        return .{ .failure = "the price list has no providers" };
    var rows: std.ArrayList(PriceInput) = .empty;
    var providers = root.object.iterator();
    while (providers.next()) |provider| {
        const models = member(provider.value_ptr.*, "models");
        if (!identity_valid(provider.key_ptr.*) or models == null or models.? != .object)
            return .{ .failure = "a provider of the price list is invalid" };
        var iterator = models.?.object.iterator();
        while (iterator.next()) |model| {
            if (!identity_valid(model.key_ptr.*) or model.value_ptr.* != .object)
                return .{ .failure = "a model of the price list is invalid" };
            const cost = member(model.value_ptr.*, "cost") orelse continue;
            const snapshot = try snapshot_of(
                arena,
                cost,
            ) orelse return .{ .failure = "a price of the list has invalid rates or tiers" };
            if (rows.items.len >= ROWS_MAX)
                return .{ .failure = "the price list has too many priced models" };
            try rows.append(arena, .{
                .provider = provider.key_ptr.*,
                .model = model.key_ptr.*,
                .kind = .fetched,
                .source_url = SOURCE_URL,
                .fetched_at = fetched_at,
                .snapshot = snapshot,
            });
        }
    }
    if (rows.items.len == 0) return .{ .failure = "the price list has no priced models" };
    return .{ .rows = rows.items };
}

const SecondaryTierSpec = struct {
    above_tokens: i64,
    input_key: []const u8,
    output_key: []const u8,
    cache_read_key: []const u8,
    cache_write_key: []const u8,
    cache_write_1h_key: []const u8,
};

const SECONDARY_TIERS = [_]SecondaryTierSpec{
    .{
        .above_tokens = 128_000,
        .input_key = "input_cost_per_token_above_128k_tokens",
        .output_key = "output_cost_per_token_above_128k_tokens",
        .cache_read_key = "cache_read_input_token_cost_above_128k_tokens",
        .cache_write_key = "cache_creation_input_token_cost_above_128k_tokens",
        .cache_write_1h_key = "cache_creation_input_token_cost_above_1hr_above_128k_tokens",
    },
    .{
        .above_tokens = 200_000,
        .input_key = "input_cost_per_token_above_200k_tokens",
        .output_key = "output_cost_per_token_above_200k_tokens",
        .cache_read_key = "cache_read_input_token_cost_above_200k_tokens",
        .cache_write_key = "cache_creation_input_token_cost_above_200k_tokens",
        .cache_write_1h_key = "cache_creation_input_token_cost_above_1hr_above_200k_tokens",
    },
};

const RateRead = union(enum) {
    absent,
    invalid,
    ok: f64,
};

const ParsedRates = struct {
    input: f64,
    output: f64,
    cache_read: ?f64 = null,
    cache_write: ?f64 = null,
    cache_write_1h: ?f64 = null,
};

/// Reads the secondary flat per-token JSON price catalog, converting per-token USD rates to
/// USD-per-million-tokens snapshots. Malformed, non-finite, or unpriced entries are skipped.
pub fn parse_secondary_catalog(
    arena: Allocator,
    text: []const u8,
    fetched_at: i64,
) Allocator.Error!Parsed {
    if (text.len > RESPONSE_BYTES_MAX) return .{ .failure = "the price list is too large" };
    if (fetched_at <= 0) return .{ .failure = "the price list time is invalid" };
    const root = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        text,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failure = "the price list is not valid JSON" },
    };
    if (root != .object or root.object.count() == 0)
        return .{ .failure = "the price list has no models" };
    var rows: std.ArrayList(PriceInput) = .empty;
    var seen: std.hash_map.String(void) = .empty;
    var entries = root.object.iterator();
    while (entries.next()) |entry| {
        if (entry.value_ptr.* != .object) continue;
        const obj = entry.value_ptr.*;
        const identity = secondary_identity(entry.key_ptr.*, obj) orelse continue;
        const snapshot = (try secondary_snapshot_of(arena, obj)) orelse continue;
        const dedupe_key = try std.mem.concat(
            arena,
            u8,
            &.{ identity.provider, "\x00", identity.model },
        );
        if ((try seen.getOrPut(arena, dedupe_key)).found_existing) continue;
        if (rows.items.len >= ROWS_MAX)
            return .{ .failure = "the price list has too many priced models" };
        try rows.append(arena, .{
            .provider = identity.provider,
            .model = identity.model,
            .kind = .fetched,
            .source_url = SECONDARY_SOURCE_URL,
            .fetched_at = fetched_at,
            .snapshot = snapshot,
        });
    }
    if (rows.items.len == 0) return .{ .failure = "the price list has no priced models" };
    return .{ .rows = rows.items };
}

const ModelIdentity = struct {
    provider: []const u8,
    model: []const u8,
};

fn secondary_identity(raw_key: []const u8, obj: std.json.Value) ?ModelIdentity {
    const trimmed = std.mem.trim(u8, raw_key, " \t\r\n");
    if (!identity_valid(trimmed)) return null;
    const declared_provider: []const u8 = if (member(obj, "litellm_provider")) |v|
        if (v == .string) std.mem.trim(u8, v.string, " \t\r\n") else ""
    else
        "";
    var provider: []const u8 = "";
    var model: []const u8 = "";
    if (declared_provider.len > 0 and identity_valid(declared_provider)) {
        provider = declared_provider;
        if (std.mem.startsWith(u8, trimmed, declared_provider) and
            trimmed.len > declared_provider.len + 1 and
            trimmed[declared_provider.len] == '/')
        {
            model = trimmed[declared_provider.len + 1 ..];
        } else {
            model = trimmed;
        }
    } else if (std.mem.findScalar(u8, trimmed, '/')) |slash| {
        provider = trimmed[0..slash];
        model = trimmed[slash + 1 ..];
    } else {
        return null;
    }
    if (!identity_valid(provider) or !identity_valid(model)) return null;
    return .{ .provider = provider, .model = model };
}

fn opt_rate(r: RateRead) ??f64 {
    return switch (r) {
        .ok => |v| v,
        .absent => @as(?f64, null),
        .invalid => null,
    };
}

fn rate_or(r: RateRead, fallback: f64) f64 {
    return switch (r) {
        .ok => |v| v,
        else => fallback,
    };
}

fn per_million_opt(obj: std.json.Value, name: []const u8) RateRead {
    const value = member(obj, name) orelse return .absent;
    if (value == .null) return .absent;
    const per_token = number_of(value) orelse return .invalid;
    const scaled = per_token * 1_000_000.0;
    if (!std.math.isFinite(scaled) or scaled < 0.0 or scaled > MAX_RATE_PER_MILLION) {
        return .invalid;
    }
    return .{ .ok = scaled };
}

fn inherit_tier_cache(
    explicit: ?f64,
    base_cache: ?f64,
    base_input: f64,
    tier_input: f64,
) ??f64 {
    if (explicit) |v| return v;
    const bc = base_cache orelse return @as(?f64, null);
    const inherited = if (base_input > 0.0) bc * (tier_input / base_input) else bc;
    if (!std.math.isFinite(inherited) or inherited < 0.0 or inherited > MAX_RATE_PER_MILLION) {
        return null;
    }
    return inherited;
}

fn secondary_snapshot_of(arena: Allocator, obj: std.json.Value) Allocator.Error!?[]const u8 {
    const input = switch (per_million_opt(obj, "input_cost_per_token")) {
        .ok => |v| v,
        .absent, .invalid => return null,
    };
    const output = switch (per_million_opt(obj, "output_cost_per_token")) {
        .ok => |v| v,
        .absent, .invalid => return null,
    };
    const cache_read = opt_rate(per_million_opt(obj, "cache_read_input_token_cost")) orelse
        return null;
    const cache_write = opt_rate(per_million_opt(obj, "cache_creation_input_token_cost")) orelse
        return null;
    const cache_write_1h = opt_rate(
        per_million_opt(obj, "cache_creation_input_token_cost_above_1hr"),
    ) orelse return null;
    const base: ParsedRates = .{
        .input = input,
        .output = output,
        .cache_read = cache_read,
        .cache_write = cache_write,
        .cache_write_1h = cache_write_1h,
    };

    var tiers: [SECONDARY_TIERS.len]ParsedTier = undefined;
    var tier_count: usize = 0;
    for (SECONDARY_TIERS) |spec| {
        const ti = per_million_opt(obj, spec.input_key);
        const to = per_million_opt(obj, spec.output_key);
        const tcr = per_million_opt(obj, spec.cache_read_key);
        const tcw = per_million_opt(obj, spec.cache_write_key);
        const tcw1h = per_million_opt(obj, spec.cache_write_1h_key);
        if (ti == .invalid or to == .invalid or tcr == .invalid or tcw == .invalid or
            tcw1h == .invalid)
        {
            return null;
        }
        if (ti == .absent and to == .absent and tcr == .absent and tcw == .absent and
            tcw1h == .absent)
        {
            continue;
        }
        const tier_input = rate_or(ti, base.input);
        const tier_output = rate_or(to, base.output);
        const tier_cache_read = inherit_tier_cache(
            opt_rate(tcr).?,
            base.cache_read,
            base.input,
            tier_input,
        ) orelse return null;
        const tier_cache_write = inherit_tier_cache(
            opt_rate(tcw).?,
            base.cache_write,
            base.input,
            tier_input,
        ) orelse return null;
        const tier_cache_write_1h = inherit_tier_cache(
            opt_rate(tcw1h).?,
            base.cache_write_1h,
            base.input,
            tier_input,
        ) orelse return null;
        tiers[tier_count] = .{
            .above_tokens = spec.above_tokens,
            .rates = .{
                .input = tier_input,
                .output = tier_output,
                .cache_read = tier_cache_read,
                .cache_write = tier_cache_write,
                .cache_write_1h = tier_cache_write_1h,
            },
        };
        tier_count += 1;
    }

    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    write_secondary_snapshot(w, base, tiers[0..tier_count]) catch return error.OutOfMemory;
    return out.written();
}

const ParsedTier = struct {
    above_tokens: i64,
    rates: ParsedRates,
};

fn write_secondary_snapshot(
    w: *std.Io.Writer,
    base: ParsedRates,
    tiers: []const ParsedTier,
) std.Io.Writer.Error!void {
    try w.writeAll("{\"rates\":");
    try write_parsed_rates(w, base);
    if (tiers.len > 0) {
        try w.writeAll(",\"tiers\":[");
        for (tiers, 0..) |tier, index| {
            if (index > 0) try w.writeByte(',');
            try w.print("{{\"above_tokens\":{d},\"rates\":", .{tier.above_tokens});
            try write_parsed_rates(w, tier.rates);
            try w.writeByte('}');
        }
        try w.writeByte(']');
    }
    try w.writeByte('}');
}

fn write_parsed_rates(w: *std.Io.Writer, rates: ParsedRates) std.Io.Writer.Error!void {
    try w.print("{{\"input\":{d},\"output\":{d}", .{ rates.input, rates.output });
    if (rates.cache_read) |v| try w.print(",\"cache_read\":{d}", .{v});
    if (rates.cache_write) |v| try w.print(",\"cache_write\":{d}", .{v});
    if (rates.cache_write_1h) |v| try w.print(",\"cache_write_1h\":{d}", .{v});
    try w.writeByte('}');
}

fn member(value: std.json.Value, name: []const u8) ?std.json.Value {
    if (value != .object) return null;
    return value.object.get(name);
}

fn identity_valid(text: []const u8) bool {
    return std.mem.trim(u8, text, " \t\r\n").len > 0 and std.mem.findScalar(u8, text, 0) == null;
}

const RATE_NAMES = [_][]const u8{ "input", "output", "cache_read", "cache_write" };

/// The provider whose API price a subscription's calls are estimated at, when no row prices
/// the model under its own provider.
const FALLBACK_PROVIDERS = std.StaticStringMap([]const u8).initComptime(.{
    .{ "claude-code", "anthropic" },
    .{ "claude-subscription", "anthropic" },
    .{ "codex", "openai" },
    .{ "openai-chatgpt", "openai" },
    .{ "openai-codex", "openai" },
    .{ "kimi-coding", "moonshotai" },
    .{ "kimi-code", "moonshotai" },
    .{ "kimi-for-coding", "moonshotai" },
});

/// The provider of the second lookup for `provider`; null: no fallback.
pub fn fallback_provider(provider: []const u8) ?[]const u8 {
    return FALLBACK_PROVIDERS.get(provider);
}

fn number_of(value: std.json.Value) ?f64 {
    const n: f64 = switch (value) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch return null,
        else => return null,
    };
    if (!std.math.isFinite(n) or n < 0 or n > MAX_RATE_PER_MILLION) return null;
    return n;
}

/// Writes `{"input":..,"output":..[,"cache_read":..][,"cache_write":..]}`; false when a
/// required rate is missing or a rate is not a finite non-negative number.
fn write_rates(w: *std.Io.Writer, cost: std.json.Value) std.Io.Writer.Error!bool {
    try w.writeByte('{');
    var written: u32 = 0;
    for (RATE_NAMES, 0..) |name, index| {
        const value = member(cost, name) orelse {
            if (index < 2) return false;
            continue;
        };
        const n = number_of(value) orelse return false;
        if (written > 0) try w.writeByte(',');
        try w.print("\"{s}\":{d}", .{ name, n });
        written += 1;
    }
    try w.writeByte('}');
    return true;
}

/// The snapshot JSON of one `cost` object, or null when it is malformed. Explicit context
/// tiers win over the older 200k field.
fn snapshot_of(arena: Allocator, cost: std.json.Value) Allocator.Error!?[]const u8 {
    if (cost != .object) return null;
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    const ok = snapshot_write(w, cost) catch return error.OutOfMemory;
    if (!ok) return null;
    return out.written();
}

fn snapshot_write(w: *std.Io.Writer, cost: std.json.Value) std.Io.Writer.Error!bool {
    try w.writeAll("{\"rates\":");
    if (!try write_rates(w, cost)) return false;
    if (member(cost, "tiers")) |tiers| {
        if (tiers != .array or tiers.array.items.len > TIERS_MAX) return false;
        try w.writeAll(",\"tiers\":[");
        var previous: i64 = 0;
        for (tiers.array.items, 0..) |item, index| {
            const condition = member(item, "tier") orelse return false;
            const kind = member(condition, "type") orelse return false;
            const size = member(condition, "size") orelse return false;
            if (kind != .string or !std.mem.eql(u8, kind.string, "context")) return false;
            if (size != .integer or size.integer <= previous) return false;
            previous = size.integer;
            if (index > 0) try w.writeByte(',');
            try w.print("{{\"above_tokens\":{d},\"rates\":", .{size.integer});
            if (!try write_rates(w, item)) return false;
            try w.writeByte('}');
        }
        try w.writeByte(']');
    } else if (member(cost, "context_over_200k")) |legacy| {
        if (legacy != .object) return false;
        try w.print(",\"tiers\":[{{\"above_tokens\":{d},\"rates\":", .{LEGACY_CONTEXT_THRESHOLD});
        if (!try write_rates(w, legacy)) return false;
        try w.writeAll("}]");
    }
    try w.writeByte('}');
    return true;
}

fn source_valid(url: []const u8) bool {
    const prefix = "https://";
    if (!std.mem.startsWith(u8, url, prefix) or url.len <= prefix.len) return false;
    if (std.mem.findAny(u8, url, " \t\r\n\x00") != null) return false;
    return switch (url[prefix.len]) {
        '/', '?', '#' => false,
        else => true,
    };
}

fn price_valid(scratch: Allocator, price: Price) Allocator.Error!bool {
    if (!identity_valid(price.provider) or !identity_valid(price.model)) return false;
    if (price.fetched_at < 0) return false;
    const source_ok = switch (price.kind) {
        .manual => price.source_url.len == 0,
        .fetched => source_valid(price.source_url) and price.fetched_at > 0,
    };
    if (!source_ok) return false;
    return snapshot_valid(scratch, price.snapshot);
}

const SnapshotMember = enum { rates, tiers };
const RateName = enum { input, output, cache_read, cache_write, cache_write_1h };
const TierMember = enum { above_tokens, rates };

/// True when `snapshot` is a `rates` object and optional `tiers` with rising `above_tokens`
/// above 0, at most `TIERS_MAX`; no other member, every rate a finite number of at least 0.
fn snapshot_valid(scratch: Allocator, snapshot: []const u8) Allocator.Error!bool {
    var arena: std.heap.ArenaAllocator = .init(scratch);
    defer arena.deinit();
    const root = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena.allocator(),
        snapshot,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    if (root != .object) return false;
    if (!rates_valid(root.object.get("rates") orelse return false)) return false;
    for (root.object.keys()) |key| {
        _ = std.meta.stringToEnum(SnapshotMember, key) orelse return false;
    }
    const tiers = root.object.get("tiers") orelse return true;
    if (tiers != .array or tiers.array.items.len > TIERS_MAX) return false;
    var previous: i64 = 0;
    for (tiers.array.items) |tier| {
        if (tier != .object or tier.object.count() != 2) return false;
        for (tier.object.keys()) |key| {
            _ = std.meta.stringToEnum(TierMember, key) orelse return false;
        }
        if (!rates_valid(tier.object.get("rates").?)) return false;
        const above = tier.object.get("above_tokens").?;
        if (above != .integer or above.integer <= previous) return false;
        previous = above.integer;
    }
    return true;
}

/// An unknown rate name or a missing `input` or `output` is invalid: an unknown cache rate
/// stays absent and is never priced as free.
fn rates_valid(rates: std.json.Value) bool {
    if (rates != .object) return false;
    if (rates.object.get("input") == null or rates.object.get("output") == null) return false;
    var members = rates.object.iterator();
    while (members.next()) |entry| {
        _ = std.meta.stringToEnum(RateName, entry.key_ptr.*) orelse return false;
        switch (entry.value_ptr.*) {
            .integer, .float, .number_string => {},
            else => return false,
        }
        _ = number_of(entry.value_ptr.*) orelse return false;
    }
    return true;
}

/// Replaces the fetched rows of `source_url` with `rows` in one transaction. Rows are checked
/// before the transaction: an empty, invalid or repeated set changes nothing (BadValue). A set
/// `cancel` before the commit rolls back (Cancelled). `scratch` is used for the checks only.
pub fn replace_fetched(
    db: Db,
    scratch: Allocator,
    source_url: []const u8,
    inputs: []const PriceInput,
    cancel: ?*const std.atomic.Value(bool),
) Error!void {
    if (cancelled(cancel)) return error.Cancelled;
    if (!source_valid(source_url)) return error.BadValue;
    if (inputs.len == 0 or inputs.len > ROWS_MAX) return error.BadValue;
    const rows = try scratch.alloc(Price, inputs.len);
    defer scratch.free(rows);
    for (inputs, rows) |input, *row| row.* = try decode_price(input);
    var seen: std.hash_map.String(void) = .empty;
    defer seen.deinit(scratch);
    try seen.ensureTotalCapacity(scratch, @intCast(rows.len));
    var key_bytes: std.ArrayList(u8) = .empty;
    defer key_bytes.deinit(scratch);
    for (rows) |row| {
        if (row.kind != .fetched or !std.mem.eql(u8, row.source_url, source_url)) {
            return error.BadValue;
        }
        if (!try price_valid(scratch, row)) return error.BadValue;
        try key_bytes.ensureTotalCapacity(
            scratch,
            key_bytes.items.len + row.provider.len + row.model.len + 1,
        );
    }
    // The keys live in one buffer that no longer grows; an identity has no NUL byte, so
    // `provider NUL model` is unique per pair.
    for (rows) |row| {
        const start = key_bytes.items.len;
        key_bytes.appendSliceAssumeCapacity(row.provider);
        key_bytes.appendAssumeCapacity(0);
        key_bytes.appendSliceAssumeCapacity(row.model);
        if (seen.getOrPutAssumeCapacity(key_bytes.items[start..]).found_existing) {
            return error.BadValue;
        }
    }
    try db.begin_immediate();
    errdefer db.rollback();
    {
        var delete =
            try db.prepare("DELETE FROM model_price WHERE kind = 'fetched' AND source_url = ?");
        defer delete.finalize();
        try delete.bind_text(1, source_url);
        _ = try delete.step();
    }
    var insert = try db.prepare(INSERT_SQL);
    defer insert.finalize();
    for (rows) |row| {
        if (cancelled(cancel)) return error.Cancelled;
        insert.reset();
        try bind_row(insert, row);
        _ = try insert.step();
    }
    if (cancelled(cancel)) return error.Cancelled;
    try db.commit();
}

fn cancelled(cancel: ?*const std.atomic.Value(bool)) bool {
    const flag = cancel orelse return false;
    return flag.load(.acquire);
}

const INSERT_SQL = "INSERT INTO model_price (provider, model, kind, source_url, currency, unit, " ++
    "fetched_at, state, snapshot) " ++
    "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)";

fn bind_row(statement: sqlite.Statement, row: Price) sqlite.Error!void {
    try statement.bind_text(1, row.provider);
    try statement.bind_text(2, row.model);
    try statement.bind_text(3, @tagName(row.kind));
    try statement.bind_text(4, row.source_url);
    try statement.bind_text(5, @tagName(row.currency));
    try statement.bind_text(6, @tagName(row.unit));
    try statement.bind_int(7, row.fetched_at);
    try statement.bind_text(8, @tagName(row.state));
    try statement.bind_text(9, row.snapshot);
}

/// Sets a person's price for a provider and model; it wins over every fetched row. `scratch`
/// is used for the check only.
pub fn put_manual(db: Db, scratch: Allocator, input: PriceInput) Error!void {
    const price = try decode_price(input);
    if (price.kind != .manual) return error.BadValue;
    if (!try price_valid(scratch, price)) return error.BadValue;
    var statement = try db.prepare(INSERT_SQL ++
        " ON CONFLICT(provider, model, kind, source_url) DO UPDATE SET " ++
        "fetched_at = excluded.fetched_at, state = excluded.state, snapshot = excluded.snapshot");
    defer statement.finalize();
    try bind_row(statement, price);
    _ = try statement.step();
}

/// Deletes the manual price override for `provider` and `model`. Fetched rows stay intact.
/// Returns true when a manual row was removed.
pub fn delete_manual(db: Db, provider: []const u8, model: []const u8) sqlite.Error!bool {
    db.lock();
    defer db.unlock();
    var statement = try db.prepare(
        "DELETE FROM model_price WHERE provider = ? AND model = ? " ++
            "AND kind = 'manual' AND source_url = ''",
    );
    defer statement.finalize();
    try statement.bind_text(1, provider);
    try statement.bind_text(2, model);
    _ = try statement.step();
    return db.changes() > 0;
}

/// Returns only manual override rows in `arena`, ordered by provider and model.
pub fn list_manual(db: Db, arena: Allocator) Error![]Price {
    var statement = try db.prepare(SELECT_SQL ++
        " WHERE kind = 'manual' ORDER BY provider, model LIMIT " ++
        std.fmt.comptimePrint("{d}", .{LIST_ROWS_MAX}));
    defer statement.finalize();
    var rows: std.ArrayList(Price) = .empty;
    while (try statement.step()) try rows.append(arena, try row_read(statement, arena));
    return rows.items;
}

/// Strips trailing variant suffixes (`:thinking`, `:extended`, `[1m]`, etc.) and surrounding
/// whitespace while preserving any leading `provider/` prefix.
pub fn strip_rate_suffixes(model: []const u8) []const u8 {
    var s = std.mem.trim(u8, model, " \t\r\n");
    while (s.len > 0) {
        const last_slash = std.mem.findScalarLast(u8, s, '/');
        const stem_start: usize = if (last_slash) |idx| idx + 1 else 0;
        if (s[s.len - 1] == ']') {
            const open = std.mem.findScalarLast(u8, s, '[') orelse break;
            if (open <= stem_start) break;
            const inner = s[open + 1 .. s.len - 1];
            if (inner.len == 0 or !is_variant_token(inner)) break;
            s = std.mem.trimEnd(u8, s[0..open], " \t\r\n");
            continue;
        }
        const colon = std.mem.findScalarLast(u8, s, ':') orelse break;
        if (colon <= stem_start) break;
        const suffix = s[colon + 1 ..];
        if (suffix.len == 0 or !is_variant_token(suffix)) break;
        s = std.mem.trimEnd(u8, s[0..colon], " \t\r\n");
    }
    return s;
}

/// Normalizes a model identifier into a bare rate-lookup key: trims whitespace, strips common
/// variant suffixes (`:thinking`, `:extended`, `[1m]`, etc.), and strips any leading
/// `provider/` prefix.
pub fn normalize_rate_key(model: []const u8) []const u8 {
    const stripped = strip_rate_suffixes(model);
    if (std.mem.findScalarLast(u8, stripped, '/')) |slash| {
        const tail = std.mem.trim(u8, stripped[slash + 1 ..], " \t\r\n");
        if (tail.len > 0) return tail;
    }
    return stripped;
}

fn is_variant_token(text: []const u8) bool {
    for (text) |byte| {
        const ok = std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_' or byte == '.';
        if (!ok) return false;
    }
    return true;
}

/// The price of `provider` and `model` in `arena`: the manual row, else the newest fetched
/// row (the source URL breaks a tie). Exact names: no other provider or bare model is tried.
/// Null when none; a stored row that is not valid is BadValue.
pub fn get(db: Db, arena: Allocator, provider: []const u8, model: []const u8) Error!?Price {
    var statement = try db.prepare(SELECT_SQL ++ " WHERE provider = ? AND model = ? " ++
        "ORDER BY CASE kind WHEN 'manual' THEN 0 ELSE 1 END, fetched_at DESC, source_url LIMIT 1");
    defer statement.finalize();
    try statement.bind_text(1, provider);
    try statement.bind_text(2, model);
    if (!try statement.step()) return null;
    return try row_read(statement, arena);
}

/// The best price row for `model` across all providers: manual before fetched, primary
/// `SOURCE_URL` ahead of secondary, newest `fetched_at` first, direct first-party provider
/// IDs (no `-` or `/`) ahead of hyphenated or reseller IDs, then `provider ASC`.
pub fn get_by_model(db: Db, arena: Allocator, model: []const u8) Error!?Price {
    var statement = try db.prepare(SELECT_SQL ++ " WHERE model = ? " ++
        "ORDER BY CASE kind WHEN 'manual' THEN 0 ELSE 1 END, " ++
        "CASE WHEN source_url = ? THEN 0 ELSE 1 END, " ++
        "fetched_at DESC, " ++
        "CASE WHEN instr(provider, '-') = 0 AND instr(provider, '/') = 0 THEN 0 ELSE 1 END, " ++
        "provider ASC LIMIT 1");
    defer statement.finalize();
    try statement.bind_text(1, model);
    try statement.bind_text(2, SOURCE_URL);
    if (!try statement.step()) return null;
    return try row_read(statement, arena);
}

/// Every row in `arena`, the fetched rows that a manual or newer row hides too, by provider,
/// model, kind and source. A stored row that is not valid is BadValue.
pub fn list(db: Db, arena: Allocator) Error![]Price {
    var statement = try db.prepare(SELECT_SQL ++
        " ORDER BY provider, model, kind, source_url LIMIT " ++
        std.fmt.comptimePrint("{d}", .{LIST_ROWS_MAX}));
    defer statement.finalize();
    var rows: std.ArrayList(Price) = .empty;
    while (try statement.step()) try rows.append(arena, try row_read(statement, arena));
    return rows.items;
}

/// Fetched rows of a few sources and the manual rows.
const LIST_ROWS_MAX: u32 = 4 * ROWS_MAX;

const SELECT_SQL = "SELECT provider, model, kind, " ++
    "source_url, fetched_at, state, snapshot, currency, unit FROM model_price";

fn row_read(statement: sqlite.Statement, arena: Allocator) Error!Price {
    const price: Price = .{
        .provider = try arena.dupe(u8, statement.column_text(0)),
        .model = try arena.dupe(u8, statement.column_text(1)),
        .kind = std.meta.stringToEnum(Kind, statement.column_text(2)) orelse return error.BadValue,
        .source_url = try arena.dupe(u8, statement.column_text(3)),
        .fetched_at = statement.column_int(4),
        .state = std.meta.stringToEnum(
            State,
            statement.column_text(5),
        ) orelse return error.BadValue,
        .snapshot = try arena.dupe(u8, statement.column_text(6)),
        .currency = std.meta.stringToEnum(Currency, statement.column_text(7)) orelse
            return error.BadValue,
        .unit = std.meta.stringToEnum(Unit, statement.column_text(8)) orelse return error.BadValue,
    };
    if (!try price_valid(arena, price)) return error.BadValue;
    return price;
}

/// The tokens of one model call.
pub const Tokens = struct {
    input: u64 = 0,
    output: u64 = 0,
    cache_read: u64 = 0,
    cache_write: u64 = 0,
    /// The part of `cache_write` with the one-hour lifetime.
    cache_write_1h: u64 = 0,
};

/// Where a record's dollar total came from.
pub const CostSource = enum { provider_reported, model_priced, unpriced };

/// Inference speed tier recorded with a usage entry.
pub const Speed = enum { standard, fast, ultrafast };

/// Categorized USD breakdown for one usage entry or an aggregated bucket.
pub const CostBreakdown = struct {
    total: f64 = 0,
    input: f64 = 0,
    cache_read: f64 = 0,
    cache_write: f64 = 0,
    output: f64 = 0,
    other: f64 = 0,
    cache_savings: f64 = 0,
    speed_premium: f64 = 0,
    source: CostSource = .unpriced,
};

/// Input to `breakdown_of` and `Pricer.breakdown`.
pub const UsageInput = struct {
    tokens: Tokens,
    model_calls: u32 = 1,
    reported_cost_usd: ?f64 = null,
    speed: Speed = .standard,
    rate_model: ?[]const u8 = null,
};

/// Prices the tokens of one call whose provider reports no cost. `none` prices nothing.
pub const Pricer = struct {
    context: ?*anyopaque = null,
    cost_fn: ?*const fn (
        context: ?*anyopaque,
        provider: []const u8,
        model: []const u8,
        tokens: Tokens,
    ) ?f64 = null,
    breakdown_fn: ?*const fn (
        context: ?*anyopaque,
        provider: []const u8,
        model: []const u8,
        input: UsageInput,
    ) CostBreakdown = null,

    pub const none: Pricer = .{};

    pub fn cost(pricer: Pricer, provider: []const u8, model: []const u8, tokens: Tokens) ?f64 {
        const function = pricer.cost_fn orelse return null;
        return function(pricer.context, provider, model, tokens);
    }

    pub fn breakdown(
        pricer: Pricer,
        provider: []const u8,
        model: []const u8,
        input: UsageInput,
    ) CostBreakdown {
        if (pricer.breakdown_fn) |function| {
            return function(pricer.context, provider, model, input);
        }
        if (valid_reported(input.reported_cost_usd)) |reported| {
            return .{ .total = reported, .other = reported, .source = .provider_reported };
        }
        if (pricer.cost_fn) |function| {
            if (function(pricer.context, provider, model, input.tokens)) |c| {
                if (std.math.isFinite(c) and c >= 0.0) {
                    return .{ .total = c, .other = c, .source = .model_priced };
                }
            }
        }
        return .{ .source = .unpriced };
    }
};

/// The pricer over `model_price`: the manual row, else the newest fetched one. The
/// connection must outlive the pricer; it may be called from another thread (full mutex).
pub const DbPricer = struct {
    db: Db,
    gpa: Allocator,

    pub fn pricer(db_pricer: *DbPricer) Pricer {
        return .{ .context = db_pricer, .cost_fn = cost, .breakdown_fn = breakdown };
    }

    /// Null (the cost stays unknown) when no row prices the model, when a used token class
    /// has no rate, or when the read fails. The model's own provider first, then its fallback.
    fn cost(context: ?*anyopaque, provider: []const u8, model: []const u8, tokens: Tokens) ?f64 {
        const db_pricer: *DbPricer = @ptrCast(@alignCast(context.?));
        var arena: std.heap.ArenaAllocator = .init(db_pricer.gpa);
        defer arena.deinit();
        const price = lookup(db_pricer.db, arena.allocator(), provider, model, null) orelse
            return null;
        // With no memory for the snapshot the cost is unknown, as for a missing price.
        return cost_of(arena.allocator(), price.snapshot, tokens) catch |err| switch (err) {
            error.OutOfMemory => null,
        };
    }

    fn breakdown(
        context: ?*anyopaque,
        provider: []const u8,
        model: []const u8,
        input: UsageInput,
    ) CostBreakdown {
        const db_pricer: *DbPricer = @ptrCast(@alignCast(context.?));
        var arena: std.heap.ArenaAllocator = .init(db_pricer.gpa);
        defer arena.deinit();
        const price = lookup(
            db_pricer.db,
            arena.allocator(),
            provider,
            model,
            input.rate_model,
        ) orelse return fallback_breakdown(valid_reported(input.reported_cost_usd));
        return breakdown_of(arena.allocator(), price.snapshot, input) catch |err| switch (err) {
            error.OutOfMemory => fallback_breakdown(valid_reported(input.reported_cost_usd)),
        };
    }

    fn lookup(
        db: Db,
        arena: Allocator,
        provider: []const u8,
        model: []const u8,
        rate_model: ?[]const u8,
    ) ?Price {
        var candidates: [8][]const u8 = undefined;
        var count: usize = 0;
        if (rate_model) |rm| {
            add_candidate(&candidates, &count, rm);
            add_candidate(&candidates, &count, strip_rate_suffixes(rm));
            const norm_rm = normalize_rate_key(rm);
            add_candidate(&candidates, &count, norm_rm);
            if (rate_model_alias(norm_rm)) |alias| add_candidate(&candidates, &count, alias);
        }
        add_candidate(&candidates, &count, model);
        add_candidate(&candidates, &count, strip_rate_suffixes(model));
        const norm_model = normalize_rate_key(model);
        add_candidate(&candidates, &count, norm_model);
        if (rate_model_alias(norm_model)) |alias| add_candidate(&candidates, &count, alias);
        var providers: [2][]const u8 = undefined;
        var provider_count: usize = 1;
        providers[0] = provider;
        if (fallback_provider(provider)) |alternative| {
            if (!std.mem.eql(u8, alternative, provider)) {
                providers[1] = alternative;
                provider_count = 2;
            }
        }
        // Steps 1 & 2: own provider, then canonical fallback provider.
        // A manual override on any candidate key beats fetched rows on earlier keys.
        var first_fetched: ?Price = null;
        for (providers[0..provider_count]) |prov| {
            for (candidates[0..count]) |key| {
                const found = read(db, arena, prov, key) orelse return null;
                if (found) |price| {
                    if (price.kind == .manual) return price;
                    if (first_fetched == null) first_fetched = price;
                }
            }
        }
        if (first_fetched) |price| return price;

        // Step 3: data-driven cross-provider lookup by model name for multi-vendor and unlisted
        // providers. A manual row on any candidate key beats fetched rows on earlier keys.
        var any_fetched: ?Price = null;
        for (candidates[0..count]) |key| {
            const found = read_by_model(db, arena, key) orelse return null;
            if (found) |price| {
                if (price.kind == .manual) return price;
                if (any_fetched == null) any_fetched = price;
            }
        }
        return any_fetched;
    }

    const RATE_MODEL_ALIASES = std.StaticStringMap([]const u8).initComptime(.{
        .{ "gemini-pro-orchestrator-argon", "gemini-4-argon" },
        .{ "gemini-pro-orchestrator-g1-pro", "gemini-4-argon" },
        .{ "gemini-pro-orchestrator-neon", "gemini-4-neon" },
        .{ "gemini-pro-orchestrator", "gemini-4-carbon" },
        .{ "antigravity-model-1532", "gemini-4-neon" },
        .{ "claude-opus-5.6", "claude-opus-5-6" },
        .{ "claude-opus-5-6", "claude-opus-5.6" },
        .{ "claude-sonnet-5.6", "claude-sonnet-5-6" },
        .{ "claude-sonnet-5-6", "claude-sonnet-5.6" },
    });

    /// Maps Antigravity model variants that share base model rates:
    /// - Orchestrator aliases (`gemini-pro-orchestrator-*`) and numeric runtime ids
    ///   (`antigravity-model-1532`) map to their underlying Gemini models.
    /// - Gemini `-h` / `-b` variants (e.g. `gemini-4-neon-h`, `gemini-4-neon-b`) map to the base
    ///   Gemini model, leaving non-Gemini `-h`/`-b` models (e.g. `glm-4.7-h`) untouched.
    fn rate_model_alias(bare: []const u8) ?[]const u8 {
        if (RATE_MODEL_ALIASES.get(bare)) |mapped| return mapped;
        if (std.mem.startsWith(u8, bare, "gemini-") and
            bare.len > "gemini-".len + 2 and
            (std.mem.endsWith(u8, bare, "-h") or std.mem.endsWith(u8, bare, "-b")))
        {
            return bare[0 .. bare.len - 2];
        }
        return null;
    }

    fn add_candidate(candidates: *[8][]const u8, count: *usize, key: []const u8) void {
        if (key.len == 0 or count.* >= candidates.len) return;
        for (candidates[0..count.*]) |existing| {
            if (std.mem.eql(u8, existing, key)) return;
        }
        candidates[count.*] = key;
        count.* += 1;
    }
    /// The row of `provider` and `model` (null inside: no row); null when the read failed.
    fn read(db: Db, arena: Allocator, provider: []const u8, model: []const u8) ??Price {
        return get(db, arena, provider, model) catch |err| {
            std.log.warn(
                "prices: the price of {s}/{s} did not read: {t}",
                .{ provider, model, err },
            );
            return null;
        };
    }

    /// The best cross-provider row for `model` (null inside: no row); null when the read failed.
    fn read_by_model(db: Db, arena: Allocator, model: []const u8) ??Price {
        return get_by_model(db, arena, model) catch |err| {
            std.log.warn(
                "prices: the cross-provider price of {s} did not read: {t}",
                .{ model, err },
            );
            return null;
        };
    }
};

/// Rate cache over a `Pricer`. When `inner` is backed by a `DbPricer`, each distinct
/// `(provider, model, rate_model)` tuple reads SQLite and parses its snapshot at most once; other
/// pricers pass through. A cache that outlives one query asks `is_current` before each use.
pub const CachedPricer = struct {
    inner: Pricer,
    db_pricer: ?*DbPricer = null,
    cache_arena: ?std.heap.ArenaAllocator = null,
    row_arena: ?std.heap.ArenaAllocator = null,
    entries: EntryMap = .empty,
    hits: u64 = 0,
    misses: u64 = 0,
    /// A looked-up tuple has no entry (out of memory), so `is_current` cannot check it.
    incomplete: bool = false,

    const Entry = struct {
        /// The text that `rates` was parsed from; null: no price row.
        snapshot: ?[]const u8,
        /// Null: no price row, or a malformed snapshot.
        rates: ?SnapshotRates,
    };

    const CacheKey = struct {
        provider: []const u8,
        model: []const u8,
        rate_model: []const u8,

        const Context = struct {
            pub fn hash(_: Context, key: CacheKey) u64 {
                var h = std.hash.Wyhash.init(0);
                h.update(std.mem.asBytes(&key.provider.len));
                h.update(key.provider);
                h.update(std.mem.asBytes(&key.model.len));
                h.update(key.model);
                h.update(std.mem.asBytes(&key.rate_model.len));
                h.update(key.rate_model);
                return h.final();
            }

            pub fn eql(_: Context, a: CacheKey, b: CacheKey) bool {
                return std.mem.eql(u8, a.provider, b.provider) and
                    std.mem.eql(u8, a.model, b.model) and
                    std.mem.eql(u8, a.rate_model, b.rate_model);
            }
        };
    };

    const EntryMap = std.hash_map.Custom(
        CacheKey,
        Entry,
        CacheKey.Context,
        std.hash_map.default_max_load_percentage,
    );

    pub fn init(inner: Pricer) CachedPricer {
        if (inner.breakdown_fn == &DbPricer.breakdown and inner.context != null) {
            const db_pricer: *DbPricer = @ptrCast(@alignCast(inner.context.?));
            return .{
                .inner = inner,
                .db_pricer = db_pricer,
                .cache_arena = .init(db_pricer.gpa),
                .row_arena = .init(db_pricer.gpa),
            };
        }
        return .{ .inner = inner };
    }

    pub fn deinit(self: *CachedPricer) void {
        if (self.db_pricer) |db_pricer| {
            self.entries.deinit(db_pricer.gpa);
            if (self.row_arena) |*arena| arena.deinit();
            if (self.cache_arena) |*arena| arena.deinit();
        }
        self.* = undefined;
    }

    pub fn pricer(self: *CachedPricer) Pricer {
        return .{
            .context = self,
            .cost_fn = cost_cb,
            .breakdown_fn = breakdown_cb,
        };
    }

    /// Whether every cached rate still is the price of its tuple: one lookup per tuple. False
    /// when that is not known (an inner pricer with its own state, or a tuple with no entry).
    pub fn is_current(self: *CachedPricer) bool {
        const db_pricer = self.db_pricer orelse return self.inner.context == null;
        if (self.incomplete) return false;
        var entries = self.entries.iterator();
        while (entries.next()) |entry| {
            const key = entry.key_ptr.*;
            _ = self.row_arena.?.reset(.retain_capacity);
            const found = DbPricer.lookup(
                db_pricer.db,
                self.row_arena.?.allocator(),
                key.provider,
                key.model,
                if (key.rate_model.len > 0) key.rate_model else null,
            );
            const price = found orelse {
                if (entry.value_ptr.snapshot != null) return false;
                continue;
            };
            const snapshot = entry.value_ptr.snapshot orelse return false;
            if (!std.mem.eql(u8, snapshot, price.snapshot)) return false;
        }
        return true;
    }

    /// The rates of the tuple, valid until the next lookup; null: unpriced.
    fn lookup_rates(
        self: *CachedPricer,
        db_pricer: *DbPricer,
        provider: []const u8,
        model: []const u8,
        rate_model: ?[]const u8,
    ) ?*const SnapshotRates {
        const rate_key = rate_model orelse "";
        const key: CacheKey = .{
            .provider = provider,
            .model = model,
            .rate_model = rate_key,
        };
        if (self.entries.getPtr(key)) |cached| {
            self.hits += 1;
            return if (cached.rates) |*rates| rates else null;
        }
        self.misses += 1;
        return self.read_rates(db_pricer, key) catch |err| switch (err) {
            error.OutOfMemory => {
                self.incomplete = true;
                return null;
            },
        };
    }

    fn read_rates(
        self: *CachedPricer,
        db_pricer: *DbPricer,
        key: CacheKey,
    ) Allocator.Error!?*const SnapshotRates {
        _ = self.row_arena.?.reset(.retain_capacity);
        const found = DbPricer.lookup(
            db_pricer.db,
            self.row_arena.?.allocator(),
            key.provider,
            key.model,
            if (key.rate_model.len > 0) key.rate_model else null,
        );
        const cache_alloc = self.cache_arena.?.allocator();
        var value: Entry = .{ .snapshot = null, .rates = null };
        if (found) |price| {
            value.snapshot = try cache_alloc.dupe(u8, price.snapshot);
            value.rates = try SnapshotRates.parse(self.row_arena.?.allocator(), price.snapshot);
        }
        const owned_key: CacheKey = .{
            .provider = try cache_alloc.dupe(u8, key.provider),
            .model = try cache_alloc.dupe(u8, key.model),
            .rate_model = try cache_alloc.dupe(u8, key.rate_model),
        };
        const slot = try self.entries.getOrPutValue(db_pricer.gpa, owned_key, value);
        return if (slot.value_ptr.rates) |*rates| rates else null;
    }

    pub fn cost(
        self: *CachedPricer,
        provider: []const u8,
        model: []const u8,
        tokens: Tokens,
    ) ?f64 {
        const db_pricer = self.db_pricer orelse return self.inner.cost(provider, model, tokens);
        const rates = self.lookup_rates(db_pricer, provider, model, null) orelse return null;
        return rates.cost(tokens);
    }

    pub fn breakdown(
        self: *CachedPricer,
        provider: []const u8,
        model: []const u8,
        input: UsageInput,
    ) CostBreakdown {
        const db_pricer = self.db_pricer orelse
            return self.inner.breakdown(provider, model, input);
        const rates = self.lookup_rates(db_pricer, provider, model, input.rate_model) orelse
            return fallback_breakdown(valid_reported(input.reported_cost_usd));
        return rates.breakdown(input);
    }

    fn cost_cb(
        context: ?*anyopaque,
        provider: []const u8,
        model: []const u8,
        tokens: Tokens,
    ) ?f64 {
        const self: *CachedPricer = @ptrCast(@alignCast(context.?));
        return self.cost(provider, model, tokens);
    }

    fn breakdown_cb(
        context: ?*anyopaque,
        provider: []const u8,
        model: []const u8,
        input: UsageInput,
    ) CostBreakdown {
        const self: *CachedPricer = @ptrCast(@alignCast(context.?));
        return self.breakdown(provider, model, input);
    }
};

/// One rate of a snapshot. An invalid rate leaves a breakdown unpriced; an absent cache rate
/// does so only when the call has tokens of its class.
const Rate = union(enum) {
    absent,
    invalid,
    usd: f64,

    fn of(rates: std.json.Value, name: []const u8) Rate {
        const value = member(rates, name) orelse return .absent;
        return .{ .usd = number_of(value) orelse return .invalid };
    }

    fn usable(rate: Rate) ?f64 {
        return switch (rate) {
            .absent, .invalid => null,
            .usd => |usd| usd,
        };
    }
};

/// The rates the cost reader reads: the list's four and the one-hour cache write.
const RateSet = struct {
    input: Rate,
    output: Rate,
    cache_read: Rate,
    cache_write: Rate,
    cache_write_1h: Rate,

    fn of(rates: std.json.Value) RateSet {
        return .{
            .input = .of(rates, "input"),
            .output = .of(rates, "output"),
            .cache_read = .of(rates, "cache_read"),
            .cache_write = .of(rates, "cache_write"),
            .cache_write_1h = .of(rates, "cache_write_1h"),
        };
    }
};

/// A price snapshot as typed rates: parsed once, then used for each call at that price.
pub const SnapshotRates = struct {
    base: RateSet,
    tiers: [TIERS_MAX]Tier,
    tiers_len: u8,

    const Tier = struct {
        above_tokens: i64,
        /// Null: the tier has no `rates`.
        rates: ?RateSet,
    };

    /// Null: the snapshot has no usable form. `arena` holds only the parse.
    pub fn parse(arena: Allocator, snapshot: []const u8) Allocator.Error!?SnapshotRates {
        const root = std.json.parseFromSliceLeaky(
            std.json.Value,
            arena,
            snapshot,
            .{},
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        var out: SnapshotRates = .{
            .base = .of(member(root, "rates") orelse return null),
            .tiers = undefined,
            .tiers_len = 0,
        };
        const tiers = member(root, "tiers") orelse return out;
        if (tiers != .array or tiers.array.items.len > TIERS_MAX) return null;
        for (tiers.array.items) |tier| {
            const above = member(tier, "above_tokens") orelse return null;
            if (above != .integer) return null;
            out.tiers[out.tiers_len] = .{
                .above_tokens = above.integer,
                .rates = if (member(tier, "rates")) |rates| .of(rates) else null,
            };
            out.tiers_len += 1;
        }
        return out;
    }

    /// See `cost_of`.
    pub fn cost(self: *const SnapshotRates, tokens: Tokens) ?f64 {
        var rates = &self.base;
        const prompt = tokens.input + tokens.cache_read + tokens.cache_write;
        for (self.tiers[0..self.tiers_len]) |*tier| {
            if (prompt > tier.above_tokens) {
                rates = if (tier.rates) |*tier_rates| tier_rates else return null;
            }
        }
        if (tokens.cache_write_1h > tokens.cache_write) return null;
        const counts = [_]u64{
            tokens.input,
            tokens.output,
            tokens.cache_read,
            tokens.cache_write - tokens.cache_write_1h,
            tokens.cache_write_1h,
        };
        const used = [counts.len]Rate{
            rates.input,
            rates.output,
            rates.cache_read,
            rates.cache_write,
            rates.cache_write_1h,
        };
        var total: f64 = 0;
        for (used, counts) |rate, count| {
            if (count == 0) continue;
            const usd = rate.usable() orelse return null;
            total += usd * @as(f64, @floatFromInt(count)) / 1_000_000.0;
        }
        if (!std.math.isFinite(total)) return null;
        return total;
    }

    /// See `breakdown_of`.
    pub const breakdown = breakdown_at;
};

/// The USD cost of `tokens` at `snapshot`, or null when the snapshot is malformed or a used
/// token class has no rate. The tier is chosen by the prompt size (input and cache tokens).
/// One-hour cache writes take `cache_write_1h`, the other cache writes `cache_write`.
pub fn cost_of(arena: Allocator, snapshot: []const u8, tokens: Tokens) Allocator.Error!?f64 {
    const rates = try SnapshotRates.parse(arena, snapshot) orelse return null;
    return rates.cost(tokens);
}

fn valid_reported(reported: ?f64) ?f64 {
    const value = reported orelse return null;
    if (!std.math.isFinite(value) or value < 0.0) return null;
    return value;
}

fn fallback_breakdown(reported: ?f64) CostBreakdown {
    if (reported) |rep| {
        return .{ .total = rep, .other = rep, .source = .provider_reported };
    }
    return .{ .source = .unpriced };
}

/// Computes a categorized cost breakdown from `snapshot` and `input`.
/// Selects the highest context tier with `prompt_per_call > above_tokens`, computes cache
/// savings from the selected tier's input and cache-read rates, and proportionally reconciles
/// category costs when `reported_cost_usd` is finite and non-negative.
pub fn breakdown_of(
    arena: Allocator,
    snapshot: []const u8,
    input: UsageInput,
) Allocator.Error!CostBreakdown {
    const rates = try SnapshotRates.parse(arena, snapshot) orelse
        return fallback_breakdown(valid_reported(input.reported_cost_usd));
    return rates.breakdown(input);
}

fn breakdown_at(snapshot_rates: *const SnapshotRates, input: UsageInput) CostBreakdown {
    const reported = valid_reported(input.reported_cost_usd);
    if (input.tokens.cache_write_1h > input.tokens.cache_write) {
        return fallback_breakdown(reported);
    }
    var rates = &snapshot_rates.base;
    const calls: u64 = @max(@as(u64, 1), @as(u64, input.model_calls));
    const prompt_total: u64 = input.tokens.input +| input.tokens.cache_read +|
        input.tokens.cache_write;
    const prompt_per_call: u64 = prompt_total / calls;
    var best_above: i64 = -1;
    for (snapshot_rates.tiers[0..snapshot_rates.tiers_len]) |*tier| {
        const above = tier.above_tokens;
        if (above < 0) return fallback_breakdown(reported);
        const tier_rates = if (tier.rates) |*found| found else return fallback_breakdown(reported);
        if (prompt_per_call > above and above > best_above) {
            best_above = above;
            rates = tier_rates;
        }
    }
    const input_rate = rates.input.usable() orelse return fallback_breakdown(reported);
    const output_rate = rates.output.usable() orelse return fallback_breakdown(reported);
    if (rates.cache_read == .invalid or rates.cache_write == .invalid or
        rates.cache_write_1h == .invalid)
    {
        return fallback_breakdown(reported);
    }
    const cache_read_rate = rates.cache_read.usable();
    const cache_write_rate = rates.cache_write.usable();
    const cache_write_1h_rate = rates.cache_write_1h.usable();

    const cache_write_5m = input.tokens.cache_write - input.tokens.cache_write_1h;
    if (input.tokens.cache_read > 0 and cache_read_rate == null) {
        return fallback_breakdown(reported);
    }
    if (cache_write_5m > 0 and cache_write_rate == null) {
        return fallback_breakdown(reported);
    }
    if (input.tokens.cache_write_1h > 0 and cache_write_1h_rate == null) {
        return fallback_breakdown(reported);
    }

    const input_cost = input_rate * @as(f64, @floatFromInt(input.tokens.input)) / 1_000_000.0;
    const output_cost = output_rate * @as(f64, @floatFromInt(input.tokens.output)) / 1_000_000.0;
    const cache_read_cost = if (input.tokens.cache_read > 0)
        cache_read_rate.? * @as(f64, @floatFromInt(input.tokens.cache_read)) / 1_000_000.0
    else
        0.0;
    const cache_write_cost = (if (cache_write_5m > 0)
        cache_write_rate.? * @as(f64, @floatFromInt(cache_write_5m)) / 1_000_000.0
    else
        0.0) + (if (input.tokens.cache_write_1h > 0)
        cache_write_1h_rate.? * @as(f64, @floatFromInt(input.tokens.cache_write_1h)) / 1_000_000.0
    else
        0.0);
    const cache_savings: f64 = if (cache_read_rate) |cr_rate|
        @max(
            0.0,
            (@as(f64, @floatFromInt(input.tokens.cache_read)) / 1_000_000.0) *
                (input_rate - cr_rate),
        )
    else
        0.0;
    const rate_sum = input_cost + cache_read_cost + cache_write_cost + output_cost;
    if (!std.math.isFinite(input_cost) or !std.math.isFinite(output_cost) or
        !std.math.isFinite(cache_read_cost) or !std.math.isFinite(cache_write_cost) or
        !std.math.isFinite(cache_savings) or !std.math.isFinite(rate_sum))
    {
        return fallback_breakdown(reported);
    }

    if (reported) |rep| {
        if (rate_sum > 0.0) {
            const scale = rep / rate_sum;
            const scaled_input = input_cost * scale;
            const scaled_cache_read = cache_read_cost * scale;
            const scaled_cache_write = cache_write_cost * scale;
            const scaled_output = output_cost * scale;
            if (!std.math.isFinite(scale) or !std.math.isFinite(scaled_input) or
                !std.math.isFinite(scaled_cache_read) or !std.math.isFinite(scaled_cache_write) or
                !std.math.isFinite(scaled_output))
            {
                return fallback_breakdown(reported);
            }
            return .{
                .total = rep,
                .input = scaled_input,
                .cache_read = scaled_cache_read,
                .cache_write = scaled_cache_write,
                .output = scaled_output,
                .other = 0.0,
                .cache_savings = cache_savings,
                .speed_premium = 0.0,
                .source = .provider_reported,
            };
        }
        return .{
            .total = rep,
            .other = rep,
            .cache_savings = cache_savings,
            .source = .provider_reported,
        };
    }
    return .{
        .total = rate_sum,
        .input = input_cost,
        .cache_read = cache_read_cost,
        .cache_write = cache_write_cost,
        .output = output_cost,
        .other = 0.0,
        .cache_savings = cache_savings,
        .speed_premium = 0.0,
        .source = .model_priced,
    };
}

const testing = std.testing;
const ymir_db = @import("../store/ymir_db.zig");
const store = @import("../store/store.zig");
const paths = @import("../platform/paths.zig");

const LIST =
    \\{"anthropic":{"models":{
    \\  "claude-x":{"cost":{"input":3,"output":15,"cache_read":0.3,"cache_write":3.75,"context_over_200k":{"input":6,"output":22.5}}},
    \\  "free-label":{"name":"no cost member"}}},
    \\ "openai":{"models":{"gpt-y":{"cost":{"input":1.25,"output":10,"tiers":[{"tier":{"type":"context","size":272000},"input":2.5,"output":20}]}}}}}
;

const FakeSource = struct {
    text: []const u8,
    fetched: u32 = 0,
    url: []const u8 = "",

    fn source(fake: *FakeSource) Source {
        return .{ .context = fake, .fetch_fn = fetch };
    }

    fn fetch(
        context: *anyopaque,
        arena: Allocator,
        url: []const u8,
        bytes_max: u32,
    ) Allocator.Error!Source.Fetched {
        const fake: *FakeSource = @ptrCast(@alignCast(context));
        fake.fetched += 1;
        fake.url = url;
        if (fake.text.len > bytes_max) return .{ .failure = "too large" };
        return .{ .data = try arena.dupe(u8, fake.text) };
    }
};

test "spend prices: a refresh fetches the list and writes its priced models" {
    var t = try ymir_db.TestHome.init();
    defer t.deinit();
    var db = try t.open_db();
    defer db.close();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fake: FakeSource = .{ .text = LIST };
    try testing.expectEqual(
        @as(?[]const u8, null),
        try refresh(db, arena.allocator(), fake.source(), 1_000),
    );
    try testing.expectEqualStrings(SOURCE_URL, fake.url);
    const claude = (try get(db, arena.allocator(), "anthropic", "claude-x")).?;
    try testing.expectEqual(Kind.fetched, claude.kind);
    try testing.expectEqualStrings("{\"rates\":{\"input\":3,\"output\":15,\"cache_read\":0.3," ++
        "\"cache_write\":3.75},\"tiers\":[{\"above_tokens\":200000,\"rates\":{\"input\":6," ++
        "\"output\":22.5}}]}", claude.snapshot);
    const gpt = (try get(db, arena.allocator(), "openai", "gpt-y")).?;
    try testing.expectEqualStrings("{\"rates\":{\"input\":1.25,\"output\":10},\"tiers\":[{\"abov" ++
        "e_tokens\":272000,\"rates\":{\"input\":2.5,\"output\":20}}]}", gpt.snapshot);
    // An unpriced model is left out.
    try testing.expectEqual(
        @as(?Price, null),
        try get(db, arena.allocator(), "anthropic", "free-label"),
    );
}

test "spend prices: a malformed list changes nothing" {
    var t = try ymir_db.TestHome.init();
    defer t.deinit();
    var db = try t.open_db();
    defer db.close();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var good: FakeSource = .{ .text = LIST };
    _ = try refresh(db, arena.allocator(), good.source(), 1_000);
    var bad: FakeSource = .{
        .text = "{\"anthropic\":{\"models\":{\"claude-x\":{\"cost\":{\"input\":-1," ++
            "\"output\":2}}}}}",
    };
    const why = (try refresh(db, arena.allocator(), bad.source(), 2_000)).?;
    try testing.expectEqualStrings("a price of the list has invalid rates or tiers", why);
    try testing.expectEqual(
        @as(i64, 1_000),
        (try get(db, arena.allocator(), "anthropic", "claude-x")).?.fetched_at,
    );
}

test "spend prices: a manual price wins over the fetched one" {
    var t = try ymir_db.TestHome.init();
    defer t.deinit();
    var db = try t.open_db();
    defer db.close();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fake: FakeSource = .{ .text = LIST };
    _ = try refresh(db, arena.allocator(), fake.source(), 1_000);
    try put_manual(db, testing.allocator, .{
        .provider = "anthropic",
        .model = "claude-x",
        .kind = .manual,
        .source_url = "",
        .fetched_at = 0,
        .snapshot = "{\"rates\":{\"input\":1,\"output\":2}}",
    });
    const price = (try get(db, arena.allocator(), "anthropic", "claude-x")).?;
    try testing.expectEqual(Kind.manual, price.kind);
    // A refresh keeps the manual row.
    _ = try refresh(db, arena.allocator(), fake.source(), 3_000);
    try testing.expectEqual(
        Kind.manual,
        (try get(db, arena.allocator(), "anthropic", "claude-x")).?.kind,
    );
}

test "spend prices: the cost of a call follows the tier and never prices an unknown rate as free" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const snapshot = "{\"rates\":{\"input\":3,\"output\":15,\"cache_read\":0.3}," ++
        "\"tiers\":[{\"above_tokens\":200000,\"rates\":{\"input\":6,\"output\":22.5," ++
        "\"cache_read\":0.6}}]}";
    try testing.expectApproxEqAbs(
        @as(f64, 0.018),
        (try cost_of(arena.allocator(), snapshot, .{ .input = 1_000, .output = 1_000 })).?,
        1e-12,
    );
    try testing.expectApproxEqAbs(
        @as(f64, 0.615),
        (try cost_of(arena.allocator(), snapshot, .{ .input = 200_000, .output = 1_000 })).?,
        1e-9,
    );
    try testing.expectApproxEqAbs(
        @as(f64, 1.8 + 0.0225),
        (try cost_of(arena.allocator(), snapshot, .{ .input = 300_000, .output = 1_000 })).?,
        1e-9,
    );
    try testing.expectEqual(
        @as(?f64, null),
        try cost_of(arena.allocator(), snapshot, .{ .input = 10, .cache_write = 10 }),
    );
}

test "spend prices: a price has at most 8 tiers" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(@as(u32, 8), TIERS_MAX);
    var catalog: std.Io.Writer.Allocating = .init(a);
    try catalog.writer.writeAll(
        "{\"p\":{\"models\":{\"m\":{\"cost\":{\"input\":1,\"output\":2,\"tiers\":[",
    );
    for (0..TIERS_MAX + 1) |i| {
        if (i > 0) try catalog.writer.writeByte(',');
        try catalog.writer.print(
            "{{\"tier\":{{\"type\":\"context\",\"size\":{d}}},\"input\":2,\"output\":4}}",
            .{(i + 1) * 1000},
        );
    }
    try catalog.writer.writeAll("]}}}}}");
    // A list price with 9 tiers fails the whole list.
    try testing.expectEqualStrings(
        "a price of the list has invalid rates or tiers",
        (try parse(a, catalog.written(), 1_000)).failure,
    );
    // A snapshot with 9 tiers prices nothing.
    var snapshot: std.Io.Writer.Allocating = .init(a);
    try snapshot.writer.writeAll("{\"rates\":{\"input\":1,\"output\":2},\"tiers\":[");
    for (0..TIERS_MAX + 1) |i| {
        if (i > 0) try snapshot.writer.writeByte(',');
        try snapshot.writer.print(
            "{{\"above_tokens\":{d},\"rates\":{{\"input\":2,\"output\":4}}}}",
            .{(i + 1) * 1000},
        );
    }
    try snapshot.writer.writeAll("]}");
    try testing.expectEqual(@as(?f64, null), try cost_of(a, snapshot.written(), .{ .input = 10 }));
}

test "spend prices: one-hour cache writes take cache_write_1h; without that rate the cost stays unknown" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const snapshot = "{\"rates\":{\"input\":3,\"output\":15,\"cache_read\":0.3,\"cache_write\":3" ++
        ".75,\"cache_write_1h\":6}}";
    const tokens: Tokens = .{ .cache_write = 1_000, .cache_write_1h = 400 };
    try testing.expectApproxEqAbs(
        @as(f64, (600.0 * 3.75 + 400.0 * 6.0) / 1_000_000.0),
        (try cost_of(a, snapshot, tokens)).?,
        1e-12,
    );
    const no_1h = "{\"rates\":{\"input\":3,\"output\":15,\"cache_write\":3.75}}";
    try testing.expectEqual(@as(?f64, null), try cost_of(a, no_1h, tokens));
    // Five-minute writes alone need only `cache_write`.
    try testing.expectApproxEqAbs(
        @as(f64, 0.00375),
        (try cost_of(a, no_1h, .{ .cache_write = 1_000 })).?,
        1e-12,
    );
}

test "spend prices: a call is priced with its own provider first, then the fallback provider" {
    var t = try ymir_db.TestHome.init();
    defer t.deinit();
    var db = try t.open_db();
    defer db.close();
    try put_manual(db, testing.allocator, .{
        .provider = "anthropic",
        .model = "claude-x",
        .kind = .manual,
        .source_url = "",
        .fetched_at = 0,
        .snapshot = "{\"rates\":{\"input\":3,\"output\":15}}",
    });
    try put_manual(db, testing.allocator, .{
        .provider = "openai",
        .model = "gpt-y",
        .kind = .manual,
        .source_url = "",
        .fetched_at = 0,
        .snapshot = "{\"rates\":{\"input\":1,\"output\":10}}",
    });
    var db_pricer: DbPricer = .{ .db = db, .gpa = testing.allocator };
    const pricer = db_pricer.pricer();
    const tokens: Tokens = .{ .input = 1_000_000 };
    // No own row: claude-code and claude-subscription take the anthropic price.
    try testing.expectApproxEqAbs(
        @as(f64, 3),
        pricer.cost("claude-code", "claude-x", tokens).?,
        1e-12,
    );
    try testing.expectApproxEqAbs(
        @as(f64, 3),
        pricer.cost("claude-subscription", "claude-x", tokens).?,
        1e-12,
    );
    // The other mappings of the source.
    try testing.expectEqualStrings("openai", fallback_provider("openai-codex").?);
    try testing.expectEqualStrings("moonshotai", fallback_provider("kimi-coding").?);
    try testing.expectApproxEqAbs(
        @as(f64, 1),
        pricer.cost("openai-chatgpt", "gpt-y", tokens).?,
        1e-12,
    );
    // The provider's own row wins over the fallback.
    try put_manual(db, testing.allocator, .{
        .provider = "claude-code",
        .model = "claude-x",
        .kind = .manual,
        .source_url = "",
        .fetched_at = 0,
        .snapshot = "{\"rates\":{\"input\":1,\"output\":1}}",
    });
    try testing.expectApproxEqAbs(
        @as(f64, 1),
        pricer.cost("claude-code", "claude-x", tokens).?,
        1e-12,
    );
    // An unlisted provider has no static fallback mapping, yet resolves known models by model
    // name across providers (preferring first-party `anthropic` over hyphenated `claude-code`);
    // a model absent from every provider still stays unknown.
    try testing.expectEqual(@as(?[]const u8, null), fallback_provider("glm"));
    try testing.expectApproxEqAbs(
        @as(f64, 3),
        pricer.cost("glm", "claude-x", tokens).?,
        1e-12,
    );
    try testing.expectEqual(@as(?f64, null), pricer.cost("glm", "claude-z", tokens));
    try testing.expectEqual(@as(?f64, null), pricer.cost("claude-code", "claude-z", tokens));
}

test "spend prices: codex fallback and cross-provider model lookup order deterministically" {
    var t = try ymir_db.TestHome.init();
    defer t.deinit();
    var db = try t.open_db();
    defer db.close();

    try replace_fetched(db, testing.allocator, SOURCE_URL, &.{
        .{
            .provider = "openai",
            .model = "gpt-5.4",
            .kind = .fetched,
            .source_url = SOURCE_URL,
            .fetched_at = 10,
            .snapshot = "{\"rates\":{\"input\":2,\"output\":8}}",
        },
        .{
            .provider = "amazon-bedrock",
            .model = "claude-opus-4-6",
            .kind = .fetched,
            .source_url = SOURCE_URL,
            .fetched_at = 10,
            .snapshot = "{\"rates\":{\"input\":6,\"output\":30}}",
        },
        .{
            .provider = "anthropic",
            .model = "claude-opus-4-6",
            .kind = .fetched,
            .source_url = SOURCE_URL,
            .fetched_at = 10,
            .snapshot = "{\"rates\":{\"input\":5,\"output\":25}}",
        },
        .{
            .provider = "google-vertex",
            .model = "gemini-4-neon",
            .kind = .fetched,
            .source_url = SOURCE_URL,
            .fetched_at = 10,
            .snapshot = "{\"rates\":{\"input\":2.5,\"output\":10}}",
        },
        .{
            .provider = "google",
            .model = "gemini-4-neon",
            .kind = .fetched,
            .source_url = SOURCE_URL,
            .fetched_at = 10,
            .snapshot = "{\"rates\":{\"input\":1.5,\"output\":6}}",
        },
        .{
            .provider = "deepseek",
            .model = "deepseek-r1",
            .kind = .fetched,
            .source_url = SOURCE_URL,
            .fetched_at = 10,
            .snapshot = "{\"rates\":{\"input\":0.55,\"output\":2.19}}",
        },
    }, null);
    // Secondary source row with a higher timestamp loses to primary SOURCE_URL.
    try replace_fetched(db, testing.allocator, SECONDARY_SOURCE_URL, &.{
        .{
            .provider = "google",
            .model = "gemini-4-neon",
            .kind = .fetched,
            .source_url = SECONDARY_SOURCE_URL,
            .fetched_at = 999,
            .snapshot = "{\"rates\":{\"input\":99,\"output\":99}}",
        },
    }, null);

    try testing.expectEqualStrings("openai", fallback_provider("codex").?);

    var db_pricer: DbPricer = .{ .db = db, .gpa = testing.allocator };
    const pricer = db_pricer.pricer();
    const tokens: Tokens = .{ .input = 1_000_000 };

    // Static fallback for codex -> openai.
    try testing.expectApproxEqAbs(
        @as(f64, 2),
        pricer.cost("codex", "gpt-5.4", tokens).?,
        1e-12,
    );
    // Data-driven cross-provider lookup for antigravity and unlisted providers:
    // direct first-party IDs (`google`, `anthropic`, `deepseek`) beat hyphenated resellers
    // (`google-vertex`, `amazon-bedrock`) and primary SOURCE_URL beats secondary.
    try testing.expectApproxEqAbs(
        @as(f64, 1.5),
        pricer.cost("antigravity", "gemini-4-neon", tokens).?,
        1e-12,
    );
    try testing.expectApproxEqAbs(
        @as(f64, 5),
        pricer.cost("antigravity", "claude-opus-4-6", tokens).?,
        1e-12,
    );
    try testing.expectApproxEqAbs(
        @as(f64, 0.55),
        pricer.cost("openrouter", "deepseek-r1", tokens).?,
        1e-12,
    );
    try testing.expectApproxEqAbs(
        @as(f64, 2),
        pricer.cost("some-new-provider", "gpt-5.4", tokens).?,
        1e-12,
    );
    // Truly unknown model still returns null.
    try testing.expectEqual(@as(?f64, null), pricer.cost("antigravity", "no-such-model", tokens));

    // Own-provider manual override wins over cross-provider and fallback rows.
    try put_manual(db, testing.allocator, .{
        .provider = "antigravity",
        .model = "gemini-4-neon",
        .kind = .manual,
        .source_url = "",
        .fetched_at = 0,
        .snapshot = "{\"rates\":{\"input\":9,\"output\":18}}",
    });
    try put_manual(db, testing.allocator, .{
        .provider = "codex",
        .model = "gpt-5.4",
        .kind = .manual,
        .source_url = "",
        .fetched_at = 0,
        .snapshot = "{\"rates\":{\"input\":7,\"output\":14}}",
    });
    try testing.expectApproxEqAbs(
        @as(f64, 9),
        pricer.cost("antigravity", "gemini-4-neon", tokens).?,
        1e-12,
    );
    try testing.expectApproxEqAbs(
        @as(f64, 7),
        pricer.cost("codex", "gpt-5.4", tokens).?,
        1e-12,
    );
}
test "spend prices: antigravity Gemini -h variants and orchestrator models resolve base rates" {
    var t = try ymir_db.TestHome.init();
    defer t.deinit();
    var db = try t.open_db();
    defer db.close();

    const rows = [_]PriceInput{
        .{
            .provider = "google",
            .model = "gemini-4-neon",
            .kind = .fetched,
            .source_url = SOURCE_URL,
            .fetched_at = 200,
            .snapshot = "{\"rates\":{\"input\":1.5,\"output\":6}}",
        },
        .{
            .provider = "google",
            .model = "gemini-4-argon",
            .kind = .fetched,
            .source_url = SOURCE_URL,
            .fetched_at = 200,
            .snapshot = "{\"rates\":{\"input\":2.5,\"output\":10}}",
        },
        .{
            .provider = "google",
            .model = "gemini-4-carbon",
            .kind = .fetched,
            .source_url = SOURCE_URL,
            .fetched_at = 200,
            .snapshot = "{\"rates\":{\"input\":0.8,\"output\":3.2}}",
        },
        .{
            .provider = "novita",
            .model = "glm-4.7-h",
            .kind = .fetched,
            .source_url = SOURCE_URL,
            .fetched_at = 200,
            .snapshot = "{\"rates\":{\"input\":0.4,\"output\":1.6}}",
        },
        .{
            .provider = "novita",
            .model = "glm-4.7",
            .kind = .fetched,
            .source_url = SOURCE_URL,
            .fetched_at = 200,
            .snapshot = "{\"rates\":{\"input\":9.9,\"output\":9.9}}",
        },
    };
    try replace_fetched(db, testing.allocator, SOURCE_URL, &rows, null);

    var db_pricer: DbPricer = .{ .db = db, .gpa = testing.allocator };
    const pricer = db_pricer.pricer();
    const tokens: Tokens = .{ .input = 1_000_000 };

    // Gemini -h variant resolves to base gemini-4-neon rate.
    try testing.expectApproxEqAbs(
        @as(f64, 1.5),
        pricer.cost("antigravity", "gemini-4-neon-h", tokens).?,
        1e-12,
    );
    // Gemini -b variant and Antigravity numeric runtime id 1532 resolve to base gemini-4-neon.
    try testing.expectApproxEqAbs(
        @as(f64, 1.5),
        pricer.cost("antigravity", "gemini-4-neon-b", tokens).?,
        1e-12,
    );
    try testing.expectApproxEqAbs(
        @as(f64, 1.5),
        pricer.cost("antigravity", "antigravity-model-1532", tokens).?,
        1e-12,
    );
    // Orchestrator Argon, Neon, and Carbon resolve to their base Gemini rates.
    try testing.expectApproxEqAbs(
        @as(f64, 2.5),
        pricer.cost("antigravity", "gemini-pro-orchestrator-argon", tokens).?,
        1e-12,
    );
    try testing.expectApproxEqAbs(
        @as(f64, 1.5),
        pricer.cost("antigravity", "gemini-pro-orchestrator-neon", tokens).?,
        1e-12,
    );
    try testing.expectApproxEqAbs(
        @as(f64, 0.8),
        pricer.cost("antigravity", "gemini-pro-orchestrator", tokens).?,
        1e-12,
    );
    // Non-Gemini -h model keeps its own rate (does not fall back to glm-4.7).
    try testing.expectApproxEqAbs(
        @as(f64, 0.4),
        pricer.cost("novita", "glm-4.7-h", tokens).?,
        1e-12,
    );
}

test "spend prices: the ymir.db pricer prices each token class from model_price" {
    var t = try ymir_db.TestHome.init();
    defer t.deinit();
    var db = try t.open_db();
    defer db.close();
    try put_manual(db, testing.allocator, .{
        .provider = "anthropic",
        .model = "claude-x",
        .kind = .manual,
        .source_url = "",
        .fetched_at = 0,
        .snapshot = "{\"rates\":{\"input\":3,\"output\":15," ++
            "\"cache_read\":0.3,\"cache_write\":3.75}}",
    });
    var db_pricer: DbPricer = .{ .db = db, .gpa = testing.allocator };
    const pricer = db_pricer.pricer();
    // 1000 tokens of each class: 3 + 15 + 0.3 + 3.75 US$ per million.
    const all: Tokens = .{
        .input = 1_000,
        .output = 1_000,
        .cache_read = 1_000,
        .cache_write = 1_000,
    };
    try testing.expectApproxEqAbs(
        @as(f64, 0.02205),
        pricer.cost("anthropic", "claude-x", all).?,
        1e-12,
    );
    try testing.expectApproxEqAbs(
        @as(f64, 0.0003),
        pricer.cost("anthropic", "claude-x", .{ .cache_read = 1_000 }).?,
        1e-12,
    );
    // A model with no row, and the none pricer, leave the cost unknown.
    try testing.expectEqual(@as(?f64, null), pricer.cost("anthropic", "claude-z", all));
    try testing.expectEqual(@as(?f64, null), Pricer.none.cost("anthropic", "claude-x", all));
}

const CATALOG = "https://prices.example/catalog";

fn fixture(
    model: []const u8,
    kind: Kind,
    source_url: []const u8,
    fetched_at: i64,
    snapshot: []const u8,
) PriceInput {
    return .{
        .provider = "provider",
        .model = model,
        .kind = kind,
        .source_url = source_url,
        .fetched_at = fetched_at,
        .snapshot = snapshot,
    };
}

fn fetched(model: []const u8) PriceInput {
    return fixture(model, .fetched, CATALOG, 1, "{\"rates\":{\"input\":3,\"output\":15}}");
}

fn expect_denominations(db: sqlite.Db) !void {
    var rows = try db.prepare("SELECT DISTINCT currency, unit FROM model_price");
    defer rows.finalize();
    try testing.expect(try rows.step());
    try testing.expectEqualStrings("USD", rows.column_text(0));
    try testing.expectEqualStrings("per_million_tokens", rows.column_text(1));
    try testing.expect(!try rows.step());
}

fn expect_price(expected: PriceInput, actual: Price) !void {
    try testing.expectEqualStrings(expected.provider, actual.provider);
    try testing.expectEqualStrings(expected.model, actual.model);
    try testing.expectEqualStrings(expected.currency, @tagName(actual.currency));
    try testing.expectEqualStrings(expected.unit, @tagName(actual.unit));
    try testing.expectEqual(expected.kind, actual.kind);
    try testing.expectEqualStrings(expected.source_url, actual.source_url);
    try testing.expectEqual(expected.fetched_at, actual.fetched_at);
    try testing.expectEqual(expected.state, actual.state);
    try testing.expectEqualStrings(expected.snapshot, actual.snapshot);
}

test "spend prices: a manual price with tiers reads back whole after a reopen" {
    var t = try ymir_db.TestHome.init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const manual = fixture(
        "m",
        .manual,
        "",
        0,
        "{\"rates\":{\"input\":0,\"output\":0}," ++
            "\"tiers\":[{\"above_tokens\":200000,\"rates\":{\"input\":1,\"output\":2}}]}",
    );
    {
        var db = try t.open_db();
        defer db.close();
        try put_manual(db, testing.allocator, manual);
    }
    var db = try t.open_db();
    defer db.close();
    try expect_denominations(db);
    try expect_price(manual, (try get(db, arena.allocator(), "provider", "m")).?);
    try testing.expectEqual(@as(usize, 1), (try list(db, arena.allocator())).len);
}

test "spend prices: a read-only open of a missing file makes nothing; a read-only connection reads and refuses writes" {
    var t = try ymir_db.TestHome.init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const missing = try t.layout.file(a, paths.Os.native, "missing");
    const missing_file = try std.fs.path.joinZ(a, &.{ missing, ymir_db.FILE_NAME });
    var refusal: store.Refusal = .{};
    try testing.expectError(error.CantOpen, store.open(.ymir, missing_file, .read_only, &refusal));
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().statFile(testing.io, missing, .{}),
    );
    {
        var db = try t.open_db();
        defer db.close();
        try replace_fetched(db, testing.allocator, CATALOG, &.{fetched("m")}, null);
    }
    const path = try t.layout.file(a, paths.Os.native, ymir_db.FILE_NAME);
    var read_only = try store.open(.ymir, try a.dupeSentinel(u8, path, 0), .read_only, &refusal);
    defer read_only.close();
    try testing.expect((try get(read_only, a, "provider", "m")) != null);
    try testing.expectError(
        error.ReadOnly,
        put_manual(
            read_only,
            testing.allocator,
            fixture("m", .manual, "", 1, "{\"rates\":{\"input\":3,\"output\":15}}"),
        ),
    );
    try testing.expectError(
        error.ReadOnly,
        replace_fetched(read_only, testing.allocator, CATALOG, &.{fetched("n")}, null),
    );
    try testing.expectEqual(@as(usize, 1), (try list(read_only, a)).len);
}

test "spend prices: a fetched set replaces only its own source, a manual row wins, and a failed set rolls back" {
    var t = try ymir_db.TestHome.init();
    defer t.deinit();
    var db = try t.open_db();
    defer db.close();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const other = "https://other.example/catalog";
    const snapshot = "{\"rates\":{\"input\":3,\"output\":15}}";
    try replace_fetched(db, testing.allocator, CATALOG, &.{ fetched("m"), fetched("old") }, null);
    try replace_fetched(
        db,
        testing.allocator,
        other,
        &.{fixture("m", .fetched, other, 9, snapshot)},
        null,
    );
    const manual = fixture("m", .manual, "", 0, "{\"rates\":{\"input\":1,\"output\":2}}");
    try put_manual(db, testing.allocator, manual);
    try replace_fetched(
        db,
        testing.allocator,
        CATALOG,
        &.{ fixture("m", .fetched, CATALOG, 10, snapshot), fetched("new") },
        null,
    );
    try expect_denominations(db);
    try expect_price(manual, (try get(db, a, "provider", "m")).?);
    try testing.expectEqual(@as(?Price, null), try get(db, a, "provider", "old"));
    try testing.expectEqual(@as(usize, 4), (try list(db, a)).len);
    // An SQL failure after the delete and after the first insert keeps every old row.
    try db.exec(
        "CREATE TRIGGER fail_price BEFORE INSERT ON model_price WHEN NEW.model='fail' " ++
            "BEGIN SELECT RAISE(ABORT,'fixture failure'); END;",
    );
    try testing.expectError(
        error.Constraint,
        replace_fetched(
            db,
            testing.allocator,
            CATALOG,
            &.{ fetched("partial"), fetched("fail") },
            null,
        ),
    );
    try testing.expectEqual(@as(usize, 4), (try list(db, a)).len);
    try testing.expectEqual(@as(?Price, null), try get(db, a, "provider", "partial"));
    try testing.expect((try get(db, a, "provider", "new")) != null);
    // Exact names: no other provider is tried. Without the manual row the newest fetched row wins.
    try testing.expectEqual(@as(?Price, null), try get(db, a, "other_provider", "m"));
    try db.exec("DELETE FROM model_price WHERE kind='manual'");
    const newest = (try get(db, a, "provider", "m")).?;
    try testing.expectEqualStrings(CATALOG, newest.source_url);
    try testing.expectEqual(@as(i64, 10), newest.fetched_at);
}

test "spend prices: an invalid, repeated or cancelled set keeps the last rows" {
    var t = try ymir_db.TestHome.init();
    defer t.deinit();
    var db = try t.open_db();
    defer db.close();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const initial = fetched("m");
    try replace_fetched(db, testing.allocator, CATALOG, &.{initial}, null);
    try testing.expectError(
        error.BadValue,
        replace_fetched(db, testing.allocator, CATALOG, &.{}, null),
    );
    var cancel: std.atomic.Value(bool) = .init(true);
    try testing.expectError(
        error.Cancelled,
        replace_fetched(db, testing.allocator, CATALOG, &.{fetched("cancelled")}, &cancel),
    );
    try testing.expectError(
        error.BadValue,
        replace_fetched(db, testing.allocator, CATALOG, &.{ initial, initial }, null),
    );
    const bad_snapshots = [_][]const u8{
        "not JSON",
        "{}",
        "{\"rates\":{\"input\":1}}",
        "{\"rates\":{\"input\":-1,\"output\":2}}",
        "{\"rates\":{\"input\":\"1\",\"output\":2}}",
        "{\"rates\":{\"input\":true,\"output\":2}}",
        "{\"rates\":{\"input\":1e999,\"output\":2}}",
        "{\"rates\":{\"input\":1,\"output\":2,\"cache_read\":null}}",
        "{\"rates\":{\"input\":1,\"output\":2,\"unknown\":0}}",
        "{\"rates\":{\"input\":1,\"output\":2}," ++
            "\"tiers\":{}}",
        "{\"rates\":{\"input\":1,\"output\":2}," ++
            "\"tiers\":[{\"above_tokens\":0,\"rates\":{\"input\":1,\"output\":2}}]}",
        "{\"rates\":{\"input\":1,\"output\":2}," ++
            "\"tiers\":[{\"above_tokens\":5,\"rates\":{\"input\":1,\"output\":2}}," ++
            "{\"above_tokens\":4,\"rates\":{\"input\":1,\"output\":2}}]}",
    };
    for (bad_snapshots) |snapshot| {
        const bad = fixture("new", .fetched, CATALOG, 1, snapshot);
        try testing.expectError(
            error.BadValue,
            replace_fetched(db, testing.allocator, CATALOG, &.{ initial, bad }, null),
        );
    }
    var bad_rows: [8]PriceInput = @splat(initial);
    bad_rows[0].provider = "";
    bad_rows[1].model = " ";
    bad_rows[2].fetched_at = 0;
    bad_rows[3].source_url = "https://different.example/prices";
    bad_rows[4].kind = .manual;
    bad_rows[5].source_url = "http://prices.example/catalog";
    bad_rows[6].currency = "EUR";
    bad_rows[7].unit = "per_token";
    for (bad_rows) |bad| {
        try testing.expectError(
            error.BadValue,
            replace_fetched(db, testing.allocator, CATALOG, &.{bad}, null),
        );
    }
    // The table also refuses a direct insert with a different currency or unit.
    for ([_][:0]const u8{
        "INSERT INTO model_price VALUES ('provider','eur','fetched','" ++ CATALOG ++
            "','EUR','per_million_tokens',1,'valid','{}')",
        "INSERT INTO model_price VALUES ('provider','unit','fetched','" ++ CATALOG ++
            "','USD','per_token',1,'valid','{}')",
    }) |sql| try testing.expectError(error.Constraint, db.exec(sql));
    const rows = try list(db, arena.allocator());
    try testing.expectEqual(@as(usize, 1), rows.len);
    try expect_denominations(db);
    try expect_price(initial, rows[0]);
}

const SECONDARY_SAMPLE =
    \\{
    \\  "sample_spec": {"input_cost_per_token": "docs"},
    \\  "acme/model-a": {
    \\    "litellm_provider": "acme",
    \\    "input_cost_per_token": 0.000003,
    \\    "output_cost_per_token": 0.000015,
    \\    "cache_read_input_token_cost": 0.0000003,
    \\    "cache_creation_input_token_cost": 0.00000375,
    \\    "cache_creation_input_token_cost_above_1hr": 0.000006,
    \\    "input_cost_per_token_above_200k_tokens": 0.000006,
    \\    "output_cost_per_token_above_200k_tokens": 0.0000225,
    \\    "cache_read_input_token_cost_above_200k_tokens": 0.0000006
    \\  },
    \\  "beta/bad-neg": {"input_cost_per_token": -0.001, "output_cost_per_token": 0.002},
    \\  "beta/bad-str": {"input_cost_per_token": "NaN", "output_cost_per_token": 0.002},
    \\  "beta/bad-huge": {"input_cost_per_token": 1e300, "output_cost_per_token": 0.002}
    \\}
;

test "spend prices: parse_secondary_catalog converts rates, 1h cache, tiers and skips bad rows" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = try parse_secondary_catalog(a, SECONDARY_SAMPLE, 5_000);
    try testing.expectEqual(@as(usize, 1), parsed.rows.len);
    const row = parsed.rows[0];
    try testing.expectEqualStrings("acme", row.provider);
    try testing.expectEqualStrings("model-a", row.model);
    try testing.expectEqualStrings(SECONDARY_SOURCE_URL, row.source_url);
    const bd_base = try breakdown_of(a, row.snapshot, .{
        .tokens = .{
            .input = 100_000,
            .output = 10_000,
            .cache_read = 50_000,
            .cache_write = 10_000,
            .cache_write_1h = 4_000,
        },
    });
    try testing.expectEqual(CostSource.model_priced, bd_base.source);
    try testing.expectApproxEqAbs(@as(f64, 0.3), bd_base.input, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.15), bd_base.output, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.015), bd_base.cache_read, 1e-9);
    try testing.expectApproxEqAbs(
        @as(f64, (6_000.0 * 3.75 + 4_000.0 * 6.0) / 1_000_000.0),
        bd_base.cache_write,
        1e-9,
    );
    try testing.expectApproxEqAbs(@as(f64, 0.05 * (3.0 - 0.3)), bd_base.cache_savings, 1e-9);
    // Above 200k per call switches to the 200k tier; split across 2 calls stays in base tier.
    const bd_tier = try breakdown_of(a, row.snapshot, .{
        .tokens = .{ .input = 250_000, .output = 10_000, .cache_read = 50_000 },
        .model_calls = 1,
    });
    try testing.expectApproxEqAbs(@as(f64, 1.5), bd_tier.input, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.225), bd_tier.output, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.03), bd_tier.cache_read, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.05 * (6.0 - 0.6)), bd_tier.cache_savings, 1e-9);
    const bd_split = try breakdown_of(a, row.snapshot, .{
        .tokens = .{ .input = 250_000, .output = 10_000, .cache_read = 50_000 },
        .model_calls = 2,
    });
    try testing.expectApproxEqAbs(@as(f64, 0.75), bd_split.input, 1e-9);
}

test "spend prices: breakdown reconciles reported cost, attributes other and handles unpriced" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const snap = "{\"rates\":{\"input\":2,\"output\":6,\"cache_read\":0.2}}";
    // Rate costs: input=2, output=6 (sum=8). Reported=4 -> scaled by 0.5.
    const reconciled = try breakdown_of(a, snap, .{
        .tokens = .{ .input = 1_000_000, .output = 1_000_000 },
        .reported_cost_usd = 4.0,
    });
    try testing.expectEqual(CostSource.provider_reported, reconciled.source);
    try testing.expectApproxEqAbs(@as(f64, 4.0), reconciled.total, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 1.0), reconciled.input, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 3.0), reconciled.output, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.0), reconciled.other, 1e-9);
    // Reported cost without rates or with zero rate sum lands in `other`.
    const rep_only = try breakdown_of(a, "", .{
        .tokens = .{ .input = 1_000 },
        .reported_cost_usd = 0.42,
    });
    try testing.expectEqual(CostSource.provider_reported, rep_only.source);
    try testing.expectApproxEqAbs(@as(f64, 0.42), rep_only.total, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.42), rep_only.other, 1e-9);
    const unpriced = try breakdown_of(a, "", .{ .tokens = .{ .input = 1_000 } });
    try testing.expectEqual(CostSource.unpriced, unpriced.source);
    try testing.expectApproxEqAbs(@as(f64, 0.0), unpriced.total, 1e-9);
}

test "spend prices: manual override helpers, normalization and refresh_all stale retention" {
    var t = try ymir_db.TestHome.init();
    defer t.deinit();
    var db = try t.open_db();
    defer db.close();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const MultiSource = struct {
        primary: ?[]const u8,
        secondary: ?[]const u8,
        fn src(self: *@This()) Source {
            return .{ .context = self, .fetch_fn = fetch_fn };
        }
        fn fetch_fn(
            ctx: *anyopaque,
            al: Allocator,
            url: []const u8,
            _: u32,
        ) Allocator.Error!Source.Fetched {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const payload = if (std.mem.eql(u8, url, SOURCE_URL)) self.primary else self.secondary;
            if (payload) |p| return .{ .data = try al.dupe(u8, p) };
            return .{ .failure = "offline" };
        }
    };

    var both_ok: MultiSource = .{ .primary = LIST, .secondary = SECONDARY_SAMPLE };
    const rep1 = try refresh_all(db, a, both_ok.src(), 10_000);
    try testing.expect(rep1.primary.failure == null and rep1.secondary.failure == null);
    try testing.expectEqual(@as(u32, 1), rep1.secondary.rows_written);
    // Secondary fetch failure keeps cached secondary rows; primary updates cleanly.
    var sec_fail: MultiSource = .{ .primary = LIST, .secondary = null };
    const rep2 = try refresh_all(db, a, sec_fail.src(), 20_000);
    try testing.expect(rep2.primary.failure == null);
    try testing.expectEqualStrings("offline", rep2.secondary.failure.?);
    try testing.expectEqual(@as(i64, 10_000), (try get(db, a, "acme", "model-a")).?.fetched_at);

    // Manual override wins, lists via list_manual, and removes via delete_manual.
    try put_manual(db, testing.allocator, .{
        .provider = "acme",
        .model = "model-a",
        .kind = .manual,
        .source_url = "",
        .fetched_at = 0,
        .snapshot = "{\"rates\":{\"input\":9,\"output\":18}}",
    });
    const manuals = try list_manual(db, a);
    try testing.expectEqual(@as(usize, 1), manuals.len);
    try testing.expectEqual(Kind.manual, manuals[0].kind);
    try testing.expectEqual(Kind.manual, (try get(db, a, "acme", "model-a")).?.kind);
    try testing.expect(try delete_manual(db, "acme", "model-a"));
    try testing.expect(!(try delete_manual(db, "acme", "model-a")));
    try testing.expectEqual(Kind.fetched, (try get(db, a, "acme", "model-a")).?.kind);

    // Rate key normalization strips whitespace, variant suffixes, and provider prefix.
    try testing.expectEqualStrings("model-a", normalize_rate_key("  acme/model-a:thinking[1m] "));
    var db_pricer: DbPricer = .{ .db = db, .gpa = testing.allocator };
    const bd = db_pricer.pricer().breakdown("acme", "acme/model-a:extended[1m]", .{
        .tokens = .{ .input = 100_000 },
    });
    try testing.expectEqual(CostSource.model_priced, bd.source);
    try testing.expectApproxEqAbs(@as(f64, 0.3), bd.total, 1e-9);
}

test "spend prices: remote rate upper bound and breakdown finite guards prevent overflow crashes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Primary parser rejects rates above MAX_RATE_PER_MILLION.
    const huge_primary =
        \\{"acme":{"models":{"m":{"cost":{"input":1e300,"output":1}}}}}
    ;
    try testing.expect((try parse(a, huge_primary, 1_000)) == .failure);

    // Secondary parser rejects entries whose per-million rate exceeds MAX_RATE_PER_MILLION.
    const huge_secondary =
        \\{"acme/m":{"input_cost_per_token":2.0,"output_cost_per_token":0.001}}
    ;
    try testing.expect((try parse_secondary_catalog(a, huge_secondary, 1_000)) == .failure);

    // breakdown_of never panics on huge rates in a snapshot; falls back cleanly.
    const huge_snap = "{\"rates\":{\"input\":1e300,\"output\":1e300}}";
    const bd_unpriced = try breakdown_of(a, huge_snap, .{
        .tokens = .{ .input = 1_000_000_000, .output = 1_000_000_000 },
    });
    try testing.expectEqual(CostSource.unpriced, bd_unpriced.source);
    try testing.expectApproxEqAbs(@as(f64, 0.0), bd_unpriced.total, 1e-9);

    const bd_reported = try breakdown_of(a, huge_snap, .{
        .tokens = .{ .input = 1_000_000_000, .output = 1_000_000_000 },
        .reported_cost_usd = 2.5,
    });
    try testing.expectEqual(CostSource.provider_reported, bd_reported.source);
    try testing.expectApproxEqAbs(@as(f64, 2.5), bd_reported.total, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 2.5), bd_reported.other, 1e-9);

    // Reconciliation scale overflow (tiny subnormal rate + huge reported cost) falls back safely.
    const tiny_snap = "{\"rates\":{\"input\":1e-320,\"output\":0}}";
    const bd_scale_ovf = try breakdown_of(a, tiny_snap, .{
        .tokens = .{ .input = 1, .output = 0 },
        .reported_cost_usd = 1e100,
    });
    try testing.expectEqual(CostSource.provider_reported, bd_scale_ovf.source);
    try testing.expect(std.math.isFinite(bd_scale_ovf.total));
    try testing.expect(std.math.isFinite(bd_scale_ovf.input));
    try testing.expectApproxEqAbs(@as(f64, 1e100), bd_scale_ovf.other, 1e90);
}

test "spend prices: manual override on normalized or fallback key beats fetched row on raw key" {
    var t = try ymir_db.TestHome.init();
    defer t.deinit();
    var db = try t.open_db();
    defer db.close();

    // Fetched row exists on the exact raw key ("acme/m:thinking").
    try replace_fetched(db, testing.allocator, CATALOG, &.{
        .{
            .provider = "openai-chatgpt",
            .model = "acme/m:thinking",
            .kind = .fetched,
            .source_url = CATALOG,
            .fetched_at = 100,
            .snapshot = "{\"rates\":{\"input\":10,\"output\":20}}",
        },
        .{
            .provider = "acme",
            .model = "acme/m:thinking",
            .kind = .fetched,
            .source_url = CATALOG,
            .fetched_at = 100,
            .snapshot = "{\"rates\":{\"input\":10,\"output\":20}}",
        },
    }, null);

    // Manual override on the normalized bare model key ("m") beats the fetched raw key.
    try put_manual(db, testing.allocator, .{
        .provider = "acme",
        .model = "m",
        .kind = .manual,
        .source_url = "",
        .fetched_at = 0,
        .snapshot = "{\"rates\":{\"input\":2,\"output\":4}}",
    });
    // Manual override on the fallback provider ("openai") + normalized key beats primary fetched.
    try put_manual(db, testing.allocator, .{
        .provider = "openai",
        .model = "m",
        .kind = .manual,
        .source_url = "",
        .fetched_at = 0,
        .snapshot = "{\"rates\":{\"input\":1,\"output\":3}}",
    });

    var db_pricer: DbPricer = .{ .db = db, .gpa = testing.allocator };
    const pricer = db_pricer.pricer();

    const bd_norm = pricer.breakdown("acme", "acme/m:thinking", .{
        .tokens = .{ .input = 1_000_000, .output = 1_000_000 },
    });
    try testing.expectEqual(CostSource.model_priced, bd_norm.source);
    try testing.expectApproxEqAbs(@as(f64, 6.0), bd_norm.total, 1e-9);

    const bd_fb = pricer.breakdown("openai-chatgpt", "acme/m:thinking", .{
        .tokens = .{ .input = 1_000_000, .output = 1_000_000 },
    });
    try testing.expectEqual(CostSource.model_priced, bd_fb.source);
    try testing.expectApproxEqAbs(@as(f64, 4.0), bd_fb.total, 1e-9);
}

test "spend prices: secondary tier omitting cache fields inherits scaled base cache rates" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Base input = $3/M, cache_read = $0.3/M, cache_write = $3.75/M, cache_write_1h = $6/M.
    // >200k tier doubles input ($6/M) and omits all cache fields -> scales cache rates by 2x.
    const sample =
        \\{"acme/tiered-cache":{
        \\  "input_cost_per_token": 0.000003,
        \\  "output_cost_per_token": 0.000015,
        \\  "cache_read_input_token_cost": 0.0000003,
        \\  "cache_creation_input_token_cost": 0.00000375,
        \\  "cache_creation_input_token_cost_above_1hr": 0.000006,
        \\  "input_cost_per_token_above_200k_tokens": 0.000006,
        \\  "output_cost_per_token_above_200k_tokens": 0.0000225
        \\}}
    ;
    const parsed = try parse_secondary_catalog(a, sample, 1_000);
    try testing.expectEqual(@as(usize, 1), parsed.rows.len);
    const bd = try breakdown_of(a, parsed.rows[0].snapshot, .{
        .tokens = .{
            .input = 200_000,
            .output = 10_000,
            .cache_read = 50_000,
            .cache_write = 10_000,
            .cache_write_1h = 4_000,
        },
        .model_calls = 1,
    });
    try testing.expectEqual(CostSource.model_priced, bd.source);
    // Tier rates: input=6, output=22.5, cache_read=0.6, cache_write=7.5, cache_write_1h=12.0.
    try testing.expectApproxEqAbs(@as(f64, 1.2), bd.input, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.225), bd.output, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.03), bd.cache_read, 1e-9);
    try testing.expectApproxEqAbs(
        @as(f64, (6_000.0 * 7.5 + 4_000.0 * 12.0) / 1_000_000.0),
        bd.cache_write,
        1e-9,
    );
    try testing.expectApproxEqAbs(@as(f64, 0.05 * (6.0 - 0.6)), bd.cache_savings, 1e-9);
}
// The reference of `SnapshotRates`: the cost readers over the JSON value of a snapshot.
fn json_cost_of(arena: Allocator, snapshot: []const u8, tokens: Tokens) Allocator.Error!?f64 {
    const root = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        snapshot,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    var rates = member(root, "rates") orelse return null;
    const prompt = tokens.input + tokens.cache_read + tokens.cache_write;
    if (member(root, "tiers")) |tiers| {
        if (tiers != .array or tiers.array.items.len > TIERS_MAX) return null;
        for (tiers.array.items) |tier| {
            const above = member(tier, "above_tokens") orelse return null;
            if (above != .integer) return null;
            if (prompt > above.integer) rates = member(tier, "rates") orelse return null;
        }
    }
    if (tokens.cache_write_1h > tokens.cache_write) return null;
    const counts = [_]u64{
        tokens.input,
        tokens.output,
        tokens.cache_read,
        tokens.cache_write - tokens.cache_write_1h,
        tokens.cache_write_1h,
    };
    var total: f64 = 0;
    for (RATE_NAMES ++ [_][]const u8{"cache_write_1h"}, counts) |name, count| {
        if (count == 0) continue;
        const rate = number_of(member(rates, name) orelse return null) orelse return null;
        total += rate * @as(f64, @floatFromInt(count)) / 1_000_000.0;
    }
    if (!std.math.isFinite(total)) return null;
    return total;
}

fn json_breakdown_of(
    arena: Allocator,
    snapshot: []const u8,
    input: UsageInput,
) Allocator.Error!CostBreakdown {
    const reported = valid_reported(input.reported_cost_usd);
    if (input.tokens.cache_write_1h > input.tokens.cache_write) {
        return fallback_breakdown(reported);
    }
    const root = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        snapshot,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fallback_breakdown(reported),
    };
    var rates = member(root, "rates") orelse return fallback_breakdown(reported);
    const calls: u64 = @max(@as(u64, 1), @as(u64, input.model_calls));
    const prompt_total: u64 = input.tokens.input +| input.tokens.cache_read +|
        input.tokens.cache_write;
    const prompt_per_call: u64 = prompt_total / calls;
    var best_above: i64 = -1;
    if (member(root, "tiers")) |tiers| {
        if (tiers != .array or tiers.array.items.len > TIERS_MAX) {
            return fallback_breakdown(reported);
        }
        for (tiers.array.items) |tier| {
            const above = member(tier, "above_tokens") orelse return fallback_breakdown(reported);
            if (above != .integer or above.integer < 0) return fallback_breakdown(reported);
            const tier_rates = member(tier, "rates") orelse return fallback_breakdown(reported);
            if (prompt_per_call > @as(u64, @intCast(above.integer)) and
                above.integer > best_above)
            {
                best_above = above.integer;
                rates = tier_rates;
            }
        }
    }
    const input_rate = number_of(member(rates, "input") orelse
        return fallback_breakdown(reported)) orelse return fallback_breakdown(reported);
    const output_rate = number_of(member(rates, "output") orelse
        return fallback_breakdown(reported)) orelse return fallback_breakdown(reported);
    const cache_read_rate: ?f64 = if (member(rates, "cache_read")) |v|
        number_of(v) orelse return fallback_breakdown(reported)
    else
        null;
    const cache_write_rate: ?f64 = if (member(rates, "cache_write")) |v|
        number_of(v) orelse return fallback_breakdown(reported)
    else
        null;
    const cache_write_1h_rate: ?f64 = if (member(rates, "cache_write_1h")) |v|
        number_of(v) orelse return fallback_breakdown(reported)
    else
        null;

    const cache_write_5m = input.tokens.cache_write - input.tokens.cache_write_1h;
    if (input.tokens.cache_read > 0 and cache_read_rate == null) {
        return fallback_breakdown(reported);
    }
    if (cache_write_5m > 0 and cache_write_rate == null) {
        return fallback_breakdown(reported);
    }
    if (input.tokens.cache_write_1h > 0 and cache_write_1h_rate == null) {
        return fallback_breakdown(reported);
    }

    const input_cost = input_rate * @as(f64, @floatFromInt(input.tokens.input)) / 1_000_000.0;
    const output_cost = output_rate * @as(f64, @floatFromInt(input.tokens.output)) / 1_000_000.0;
    const cache_read_cost = if (input.tokens.cache_read > 0)
        cache_read_rate.? * @as(f64, @floatFromInt(input.tokens.cache_read)) / 1_000_000.0
    else
        0.0;
    const cache_write_cost = (if (cache_write_5m > 0)
        cache_write_rate.? * @as(f64, @floatFromInt(cache_write_5m)) / 1_000_000.0
    else
        0.0) + (if (input.tokens.cache_write_1h > 0)
        cache_write_1h_rate.? * @as(f64, @floatFromInt(input.tokens.cache_write_1h)) / 1_000_000.0
    else
        0.0);
    const cache_savings: f64 = if (cache_read_rate) |cr_rate|
        @max(
            0.0,
            (@as(f64, @floatFromInt(input.tokens.cache_read)) / 1_000_000.0) *
                (input_rate - cr_rate),
        )
    else
        0.0;
    const rate_sum = input_cost + cache_read_cost + cache_write_cost + output_cost;
    if (!std.math.isFinite(input_cost) or !std.math.isFinite(output_cost) or
        !std.math.isFinite(cache_read_cost) or !std.math.isFinite(cache_write_cost) or
        !std.math.isFinite(cache_savings) or !std.math.isFinite(rate_sum))
    {
        return fallback_breakdown(reported);
    }

    if (reported) |rep| {
        if (rate_sum > 0.0) {
            const scale = rep / rate_sum;
            const scaled_input = input_cost * scale;
            const scaled_cache_read = cache_read_cost * scale;
            const scaled_cache_write = cache_write_cost * scale;
            const scaled_output = output_cost * scale;
            if (!std.math.isFinite(scale) or !std.math.isFinite(scaled_input) or
                !std.math.isFinite(scaled_cache_read) or !std.math.isFinite(scaled_cache_write) or
                !std.math.isFinite(scaled_output))
            {
                return fallback_breakdown(reported);
            }
            return .{
                .total = rep,
                .input = scaled_input,
                .cache_read = scaled_cache_read,
                .cache_write = scaled_cache_write,
                .output = scaled_output,
                .other = 0.0,
                .cache_savings = cache_savings,
                .speed_premium = 0.0,
                .source = .provider_reported,
            };
        }
        return .{
            .total = rep,
            .other = rep,
            .cache_savings = cache_savings,
            .source = .provider_reported,
        };
    }
    return .{
        .total = rate_sum,
        .input = input_cost,
        .cache_read = cache_read_cost,
        .cache_write = cache_write_cost,
        .output = output_cost,
        .other = 0.0,
        .cache_savings = cache_savings,
        .speed_premium = 0.0,
        .source = .model_priced,
    };
}
/// A rate object with absent, invalid and usable rates.
fn write_random_rates(random: std.Random, w: *std.Io.Writer) std.Io.Writer.Error!void {
    const bad = [_][]const u8{ "-1", "\"3\"", "null", "1e999" };
    try w.writeAll("{\"other\":0");
    for (RATE_NAMES ++ [_][]const u8{"cache_write_1h"}) |name| {
        const shape = random.uintLessThan(u32, 40);
        if (shape < 3) continue;
        try w.print(",\"{s}\":", .{name});
        if (shape == 3) {
            try w.writeAll(bad[random.uintLessThan(usize, bad.len)]);
        } else if (shape < 12) {
            try w.print("{d}", .{random.uintLessThan(u32, 30)});
        } else {
            try w.print("{d}", .{random.float(f64) * 30});
        }
    }
    try w.writeByte('}');
}

fn write_random_snapshot(random: std.Random, w: *std.Io.Writer) std.Io.Writer.Error!void {
    if (random.uintLessThan(u32, 50) == 0) return w.writeAll("{\"rates\":");
    if (random.uintLessThan(u32, 50) == 0) return w.writeAll("{\"tiers\":[]}");
    try w.writeAll("{\"rates\":");
    try write_random_rates(random, w);
    const shape = random.uintLessThan(u32, 20);
    if (shape == 0) try w.writeAll(",\"tiers\":null");
    if (shape > 5) {
        try w.writeAll(",\"tiers\":[");
        const tiers_len = if (shape == 6) TIERS_MAX + 1 else random.uintAtMost(u32, 3);
        for (0..tiers_len) |index| {
            if (index > 0) try w.writeByte(',');
            const fault = random.uintLessThan(u32, 60);
            const above = random.uintLessThan(u32, 300_000);
            switch (fault) {
                0 => try w.writeAll("{\"above_tokens\":-5"),
                1 => try w.writeAll("{\"above_tokens\":1.5"),
                2 => try w.writeAll("{\"above\":1"),
                else => try w.print("{{\"above_tokens\":{d}", .{above}),
            }
            if (fault != 3) {
                try w.writeAll(",\"rates\":");
                try write_random_rates(random, w);
            }
            try w.writeByte('}');
        }
        try w.writeByte(']');
    }
    try w.writeByte('}');
}

test "spend prices: typed snapshot rates cost the same as the JSON snapshot" {
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    const random = prng.random();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sources: [std.meta.tags(CostSource).len]u32 = @splat(0);
    var buffer: [8192]u8 = undefined;
    for (0..3000) |_| {
        _ = arena_state.reset(.retain_capacity);
        var w: std.Io.Writer = .fixed(&buffer);
        try write_random_snapshot(random, &w);
        const snapshot = w.buffered();
        errdefer std.debug.print("snapshot: {s}\n", .{snapshot});
        for (0..4) |_| {
            const cache_write = random.uintLessThan(u64, 50_000);
            const tokens: Tokens = .{
                .input = random.uintLessThan(u64, 250_000),
                .output = random.uintLessThan(u64, 20_000),
                .cache_read = if (random.boolean()) random.uintLessThan(u64, 250_000) else 0,
                .cache_write = if (random.boolean()) cache_write else 0,
                .cache_write_1h = random.uintLessThan(u64, 4) * cache_write / 4,
            };
            try testing.expectEqual(
                try json_cost_of(arena, snapshot, tokens),
                try cost_of(arena, snapshot, tokens),
            );
            const input: UsageInput = .{
                .tokens = tokens,
                .model_calls = random.uintLessThan(u32, 4),
                .reported_cost_usd = switch (random.uintLessThan(u32, 8)) {
                    0, 1 => random.float(f64),
                    2 => 0,
                    3 => -1,
                    else => null,
                },
            };
            const expected = try json_breakdown_of(arena, snapshot, input);
            try testing.expectEqual(expected, try breakdown_of(arena, snapshot, input));
            sources[@backingInt(expected.source)] += 1;
        }
    }
    for (sources) |seen| try testing.expect(seen > 100);
}

test "spend prices: claude 5.6 lookup, fallback, suffix stripping, and dot/dash aliases" {
    var t = try ymir_db.TestHome.init();
    defer t.deinit();
    var db = try t.open_db();
    defer db.close();
    try put_manual(db, testing.allocator, .{
        .provider = "anthropic",
        .model = "claude-opus-5-6",
        .kind = .manual,
        .source_url = "",
        .fetched_at = 0,
        .snapshot = "{\"rates\":{\"input\":15,\"output\":75," ++
            "\"cache_read\":1.5,\"cache_write\":18.75}}",
    });
    try put_manual(db, testing.allocator, .{
        .provider = "anthropic",
        .model = "claude-sonnet-5-6",
        .kind = .manual,
        .source_url = "",
        .fetched_at = 0,
        .snapshot = "{\"rates\":{\"input\":3,\"output\":15," ++
            "\"cache_read\":0.3,\"cache_write\":3.75}}",
    });
    var db_pricer = DbPricer{ .db = db, .gpa = testing.allocator };
    const p = db_pricer.pricer();
    const tokens: Tokens = .{ .input = 1_000_000, .output = 1_000_000 };
    try testing.expectApproxEqAbs(
        @as(f64, 90.0),
        p.cost("anthropic", "claude-opus-5-6", tokens).?,
        1e-9,
    );
    try testing.expectApproxEqAbs(
        @as(f64, 90.0),
        p.cost("claude-code", "claude-opus-5-6", tokens).?,
        1e-9,
    );
    try testing.expectApproxEqAbs(
        @as(f64, 18.0),
        p.cost("anthropic", "claude-sonnet-5-6", tokens).?,
        1e-9,
    );
    try testing.expectApproxEqAbs(
        @as(f64, 18.0),
        p.cost("claude-subscription", "claude-sonnet-5-6", tokens).?,
        1e-9,
    );

    // Dot-version alias and variant suffixes.
    try testing.expectApproxEqAbs(
        @as(f64, 90.0),
        p.cost("anthropic", "claude-opus-5.6", tokens).?,
        1e-9,
    );
    try testing.expectApproxEqAbs(
        @as(f64, 90.0),
        p.cost("claude-code", "anthropic/claude-opus-5-6[1m]:thinking", tokens).?,
        1e-9,
    );
    try testing.expectApproxEqAbs(
        @as(f64, 18.0),
        p.cost("anthropic", "claude-sonnet-5.6:extended", tokens).?,
        1e-9,
    );
}
