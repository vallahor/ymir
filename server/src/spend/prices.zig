//! Model prices in server.db's `model_price`. Spend owns the table: the server fetches the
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
/// The most priced models one refresh keeps.
pub const ROWS_MAX: u32 = 50_000;
/// The most tiers of one price.
pub const TIERS_MAX: u32 = 8;
/// The largest price list read.
pub const RESPONSE_BYTES_MAX: u32 = 16 << 20;
/// The context size of the list's older `context_over_200k` field.
pub const LEGACY_CONTEXT_THRESHOLD: i64 = 200_000;

pub const CURRENCY = "USD";
pub const UNIT = "per_million_tokens";

pub const Kind = enum { manual, fetched };
pub const State = enum { valid, estimated };

pub const Price = struct {
    provider: []const u8,
    model: []const u8,
    kind: Kind,
    /// Empty for a manual row; the list's URL for a fetched one.
    source_url: []const u8,
    /// Milliseconds since the epoch; a manual row may use 0.
    fetched_at: i64,
    state: State = .valid,
    snapshot: []const u8,
};

/// What one refresh read: the rows, or the one-line reason it read none.
pub const Parsed = union(enum) { rows: []Price, failure: []const u8 };

/// The network side of a refresh: one URL to its bytes, at most `bytes_max`.
pub const Source = struct {
    context: *anyopaque,
    fetch_fn: *const fn (context: *anyopaque, arena: Allocator, url: []const u8, bytes_max: u32) Allocator.Error!Fetched,

    pub const Fetched = union(enum) { data: []const u8, failure: []const u8 };

    pub fn fetch(source: Source, arena: Allocator, url: []const u8, bytes_max: u32) Allocator.Error!Fetched {
        return source.fetch_fn(source.context, arena, url, bytes_max);
    }
};

/// The source over HTTP with the host's client.
pub const HttpSource = struct {
    client: *std.http.Client,

    pub fn source(http: *HttpSource) Source {
        return .{ .context = http, .fetch_fn = fetch };
    }

    fn fetch(context: *anyopaque, arena: Allocator, url: []const u8, bytes_max: u32) Allocator.Error!Source.Fetched {
        const http: *HttpSource = @ptrCast(@alignCast(context));
        var body: std.Io.Writer = .fixed(try arena.alloc(u8, bytes_max));
        const result = http.client.fetch(.{ .location = .{ .url = url }, .response_writer = &body }) catch |err| switch (err) {
            error.WriteFailed => return .{ .failure = "the price list is too large" },
            else => return .{ .failure = try std.fmt.allocPrint(arena, "cannot fetch the price list: {t}", .{err}) },
        };
        if (result.status != .ok) return .{ .failure = try std.fmt.allocPrint(arena, "the price list answered HTTP {d}", .{@backingInt(result.status)}) };
        return .{ .data = body.buffered() };
    }
};

pub const Error = sqlite.Error || Allocator.Error;

/// Fetches the list, parses it and replaces the fetched rows of `SOURCE_URL`. Null on
/// success; else the reason, and the old rows stay.
pub fn refresh(db: Db, arena: Allocator, source: Source, now_ms: i64) Error!?[]const u8 {
    const text = switch (try source.fetch(arena, SOURCE_URL, RESPONSE_BYTES_MAX)) {
        .data => |data| data,
        .failure => |why| return why,
    };
    const rows = switch (try parse(arena, text, now_ms)) {
        .rows => |rows| rows,
        .failure => |why| return why,
    };
    try replace_fetched(db, SOURCE_URL, rows);
    return null;
}

/// Reads the price list. Unpriced models are left out; one malformed price fails the whole
/// list, so a bad refresh never replaces good rows.
pub fn parse(arena: Allocator, text: []const u8, fetched_at: i64) Allocator.Error!Parsed {
    if (text.len > RESPONSE_BYTES_MAX) return .{ .failure = "the price list is too large" };
    if (fetched_at <= 0) return .{ .failure = "the price list time is invalid" };
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failure = "the price list is not valid JSON" },
    };
    if (root != .object or root.object.count() == 0) return .{ .failure = "the price list has no providers" };
    var rows: std.ArrayList(Price) = .empty;
    var providers = root.object.iterator();
    while (providers.next()) |provider| {
        const models = member(provider.value_ptr.*, "models");
        if (!identity_valid(provider.key_ptr.*) or models == null or models.? != .object) return .{ .failure = "a provider of the price list is invalid" };
        var iterator = models.?.object.iterator();
        while (iterator.next()) |model| {
            if (!identity_valid(model.key_ptr.*) or model.value_ptr.* != .object) return .{ .failure = "a model of the price list is invalid" };
            const cost = member(model.value_ptr.*, "cost") orelse continue;
            const snapshot = try snapshot_of(arena, cost) orelse return .{ .failure = "a price of the list has invalid rates or tiers" };
            if (rows.items.len >= ROWS_MAX) return .{ .failure = "the price list has too many priced models" };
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

fn member(value: std.json.Value, name: []const u8) ?std.json.Value {
    if (value != .object) return null;
    return value.object.get(name);
}

fn identity_valid(text: []const u8) bool {
    return std.mem.trim(u8, text, " \t\r\n").len > 0 and std.mem.findScalar(u8, text, 0) == null;
}

const RATE_NAMES = [_][]const u8{ "input", "output", "cache_read", "cache_write" };
/// The rates the cost reader reads: the list's four and the one-hour cache write.
const COST_RATE_NAMES = RATE_NAMES ++ [_][]const u8{"cache_write_1h"};

/// The provider whose API price a subscription's calls are estimated at, when no row prices
/// the model under its own provider.
const FALLBACK_PROVIDERS = std.StaticStringMap([]const u8).initComptime(.{
    .{ "claude-code", "anthropic" },
    .{ "claude-subscription", "anthropic" },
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
    if (!std.math.isFinite(n) or n < 0) return null;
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

fn price_valid(price: Price) bool {
    if (!identity_valid(price.provider) or !identity_valid(price.model)) return false;
    if (price.fetched_at < 0 or price.snapshot.len == 0) return false;
    return switch (price.kind) {
        .manual => price.source_url.len == 0,
        .fetched => source_valid(price.source_url) and price.fetched_at > 0,
    };
}

/// Replaces the fetched rows of `source_url` with `rows` in one transaction. Rows are checked
/// before the transaction: an empty, invalid or repeated set changes nothing.
pub fn replace_fetched(db: Db, source_url: []const u8, rows: []const Price) Error!void {
    if (!source_valid(source_url) or rows.len == 0 or rows.len > ROWS_MAX) return error.Misuse;
    for (rows, 0..) |row, index| {
        if (row.kind != .fetched or !std.mem.eql(u8, row.source_url, source_url) or !price_valid(row)) return error.Misuse;
        _ = index;
    }
    db.lock();
    defer db.unlock();
    try db.begin_immediate();
    errdefer db.rollback();
    {
        var delete = try db.prepare("DELETE FROM model_price WHERE kind = 'fetched' AND source_url = ?");
        defer delete.finalize();
        try delete.bind_text(1, source_url);
        _ = try delete.step();
    }
    var insert = try db.prepare(INSERT_SQL);
    defer insert.finalize();
    for (rows) |row| {
        insert.reset();
        // A repeated provider and model fails the primary key and rolls the set back.
        try bind_row(insert, row);
        _ = try insert.step();
    }
    try db.commit();
}

const INSERT_SQL = "INSERT INTO model_price (provider, model, kind, source_url, currency, unit, fetched_at, state, snapshot) " ++
    "VALUES (?, ?, ?, ?, '" ++ CURRENCY ++ "', '" ++ UNIT ++ "', ?, ?, ?)";

fn bind_row(statement: sqlite.Statement, row: Price) sqlite.Error!void {
    try statement.bind_text(1, row.provider);
    try statement.bind_text(2, row.model);
    try statement.bind_text(3, @tagName(row.kind));
    try statement.bind_text(4, row.source_url);
    try statement.bind_int(5, row.fetched_at);
    try statement.bind_text(6, @tagName(row.state));
    try statement.bind_text(7, row.snapshot);
}

/// Sets a person's price for a provider and model; it wins over every fetched row.
pub fn put_manual(db: Db, price: Price) Error!void {
    if (price.kind != .manual or !price_valid(price)) return error.Misuse;
    var statement = try db.prepare(INSERT_SQL ++ " ON CONFLICT(provider, model, kind, source_url) DO UPDATE SET " ++
        "fetched_at = excluded.fetched_at, state = excluded.state, snapshot = excluded.snapshot");
    defer statement.finalize();
    try bind_row(statement, price);
    _ = try statement.step();
}

/// The price of `provider` and `model` in `arena`: the manual row, else the newest fetched
/// row (the source URL breaks a tie). Null when none; a row with an unknown kind or state is
/// an error.
pub fn get(db: Db, arena: Allocator, provider: []const u8, model: []const u8) (Error || error{UnknownName})!?Price {
    var statement = try db.prepare("SELECT kind, source_url, fetched_at, state, snapshot FROM model_price WHERE provider = ? AND model = ? " ++
        "ORDER BY CASE kind WHEN 'manual' THEN 0 ELSE 1 END, fetched_at DESC, source_url LIMIT 1");
    defer statement.finalize();
    try statement.bind_text(1, provider);
    try statement.bind_text(2, model);
    if (!try statement.step()) return null;
    return .{
        .provider = try arena.dupe(u8, provider),
        .model = try arena.dupe(u8, model),
        .kind = std.meta.stringToEnum(Kind, statement.column_text(0)) orelse return error.UnknownName,
        .source_url = try arena.dupe(u8, statement.column_text(1)),
        .fetched_at = statement.column_int(2),
        .state = std.meta.stringToEnum(State, statement.column_text(3)) orelse return error.UnknownName,
        .snapshot = try arena.dupe(u8, statement.column_text(4)),
    };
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

/// Prices the tokens of one call whose provider reports no cost. `none` prices nothing.
pub const Pricer = struct {
    context: ?*anyopaque = null,
    cost_fn: ?*const fn (context: ?*anyopaque, provider: []const u8, model: []const u8, tokens: Tokens) ?f64 = null,

    pub const none: Pricer = .{};

    pub fn cost(pricer: Pricer, provider: []const u8, model: []const u8, tokens: Tokens) ?f64 {
        const function = pricer.cost_fn orelse return null;
        return function(pricer.context, provider, model, tokens);
    }
};

/// The pricer over `model_price`: the manual row, else the newest fetched one. The
/// connection must outlive the pricer; it may be called from another thread (full mutex).
pub const DbPricer = struct {
    db: Db,
    gpa: Allocator,

    pub fn pricer(db_pricer: *DbPricer) Pricer {
        return .{ .context = db_pricer, .cost_fn = cost };
    }

    /// Null (the cost stays unknown) when no row prices the model, when a used token class
    /// has no rate, or when the read fails. The model's own provider first, then its fallback.
    fn cost(context: ?*anyopaque, provider: []const u8, model: []const u8, tokens: Tokens) ?f64 {
        const db_pricer: *DbPricer = @ptrCast(@alignCast(context.?));
        var arena: std.heap.ArenaAllocator = .init(db_pricer.gpa);
        defer arena.deinit();
        const own = read(db_pricer.db, arena.allocator(), provider, model) orelse return null;
        const price = own orelse found: {
            const alternative = fallback_provider(provider) orelse return null;
            const second = read(db_pricer.db, arena.allocator(), alternative, model) orelse return null;
            break :found second orelse return null;
        };
        // With no memory for the snapshot the cost is unknown, as for a missing price.
        return cost_of(arena.allocator(), price.snapshot, tokens) catch |err| switch (err) {
            error.OutOfMemory => null,
        };
    }

    /// The row of `provider` and `model` (null inside: no row); null when the read failed.
    fn read(db: Db, arena: Allocator, provider: []const u8, model: []const u8) ??Price {
        return get(db, arena, provider, model) catch |err| {
            std.log.warn("prices: the price of {s}/{s} did not read: {t}", .{ provider, model, err });
            return null;
        };
    }
};

/// The USD cost of `tokens` at `snapshot`, or null when the snapshot is malformed or a used
/// token class has no rate. The tier is chosen by the prompt size (input and cache tokens).
/// One-hour cache writes take `cache_write_1h`, the other cache writes `cache_write`.
pub fn cost_of(arena: Allocator, snapshot: []const u8, tokens: Tokens) Allocator.Error!?f64 {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, snapshot, .{}) catch |err| switch (err) {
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
    const counts = [_]u64{ tokens.input, tokens.output, tokens.cache_read, tokens.cache_write - tokens.cache_write_1h, tokens.cache_write_1h };
    var total: f64 = 0;
    for (COST_RATE_NAMES, counts) |name, count| {
        if (count == 0) continue;
        const rate = number_of(member(rates, name) orelse return null) orelse return null;
        total += rate * @as(f64, @floatFromInt(count)) / 1_000_000.0;
    }
    assert(std.math.isFinite(total));
    return total;
}

const testing = std.testing;
const server_db = @import("../store/server_db.zig");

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

    fn fetch(context: *anyopaque, arena: Allocator, url: []const u8, bytes_max: u32) Allocator.Error!Source.Fetched {
        const fake: *FakeSource = @ptrCast(@alignCast(context));
        fake.fetched += 1;
        fake.url = url;
        if (fake.text.len > bytes_max) return .{ .failure = "too large" };
        return .{ .data = try arena.dupe(u8, fake.text) };
    }
};

test "spend prices: a refresh fetches the list and writes its priced models" {
    var t = try server_db.TestHome.init();
    defer t.deinit();
    var db = try t.open_db();
    defer db.close();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fake: FakeSource = .{ .text = LIST };
    try testing.expectEqual(@as(?[]const u8, null), try refresh(db, arena.allocator(), fake.source(), 1_000));
    try testing.expectEqualStrings(SOURCE_URL, fake.url);
    const claude = (try get(db, arena.allocator(), "anthropic", "claude-x")).?;
    try testing.expectEqual(Kind.fetched, claude.kind);
    try testing.expectEqualStrings("{\"rates\":{\"input\":3,\"output\":15,\"cache_read\":0.3,\"cache_write\":3.75},\"tiers\":[{\"above_tokens\":200000,\"rates\":{\"input\":6,\"output\":22.5}}]}", claude.snapshot);
    const gpt = (try get(db, arena.allocator(), "openai", "gpt-y")).?;
    try testing.expectEqualStrings("{\"rates\":{\"input\":1.25,\"output\":10},\"tiers\":[{\"above_tokens\":272000,\"rates\":{\"input\":2.5,\"output\":20}}]}", gpt.snapshot);
    // An unpriced model is left out.
    try testing.expectEqual(@as(?Price, null), try get(db, arena.allocator(), "anthropic", "free-label"));
}

test "spend prices: a malformed list changes nothing" {
    var t = try server_db.TestHome.init();
    defer t.deinit();
    var db = try t.open_db();
    defer db.close();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var good: FakeSource = .{ .text = LIST };
    _ = try refresh(db, arena.allocator(), good.source(), 1_000);
    var bad: FakeSource = .{ .text = "{\"anthropic\":{\"models\":{\"claude-x\":{\"cost\":{\"input\":-1,\"output\":2}}}}}" };
    const why = (try refresh(db, arena.allocator(), bad.source(), 2_000)).?;
    try testing.expectEqualStrings("a price of the list has invalid rates or tiers", why);
    try testing.expectEqual(@as(i64, 1_000), (try get(db, arena.allocator(), "anthropic", "claude-x")).?.fetched_at);
}

test "spend prices: a manual price wins over the fetched one" {
    var t = try server_db.TestHome.init();
    defer t.deinit();
    var db = try t.open_db();
    defer db.close();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fake: FakeSource = .{ .text = LIST };
    _ = try refresh(db, arena.allocator(), fake.source(), 1_000);
    try put_manual(db, .{ .provider = "anthropic", .model = "claude-x", .kind = .manual, .source_url = "", .fetched_at = 0, .snapshot = "{\"rates\":{\"input\":1,\"output\":2}}" });
    const price = (try get(db, arena.allocator(), "anthropic", "claude-x")).?;
    try testing.expectEqual(Kind.manual, price.kind);
    // A refresh keeps the manual row.
    _ = try refresh(db, arena.allocator(), fake.source(), 3_000);
    try testing.expectEqual(Kind.manual, (try get(db, arena.allocator(), "anthropic", "claude-x")).?.kind);
}

test "spend prices: the cost of a call follows the tier and never prices an unknown rate as free" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const snapshot = "{\"rates\":{\"input\":3,\"output\":15,\"cache_read\":0.3},\"tiers\":[{\"above_tokens\":200000,\"rates\":{\"input\":6,\"output\":22.5,\"cache_read\":0.6}}]}";
    try testing.expectApproxEqAbs(@as(f64, 0.018), (try cost_of(arena.allocator(), snapshot, .{ .input = 1_000, .output = 1_000 })).?, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 0.615), (try cost_of(arena.allocator(), snapshot, .{ .input = 200_000, .output = 1_000 })).?, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 1.8 + 0.0225), (try cost_of(arena.allocator(), snapshot, .{ .input = 300_000, .output = 1_000 })).?, 1e-9);
    try testing.expectEqual(@as(?f64, null), try cost_of(arena.allocator(), snapshot, .{ .input = 10, .cache_write = 10 }));
}

test "spend prices: a price has at most 8 tiers" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(@as(u32, 8), TIERS_MAX);
    var list: std.Io.Writer.Allocating = .init(a);
    try list.writer.writeAll("{\"p\":{\"models\":{\"m\":{\"cost\":{\"input\":1,\"output\":2,\"tiers\":[");
    for (0..TIERS_MAX + 1) |i| {
        if (i > 0) try list.writer.writeByte(',');
        try list.writer.print("{{\"tier\":{{\"type\":\"context\",\"size\":{d}}},\"input\":2,\"output\":4}}", .{(i + 1) * 1000});
    }
    try list.writer.writeAll("]}}}}}");
    // A list price with 9 tiers fails the whole list.
    try testing.expectEqualStrings("a price of the list has invalid rates or tiers", (try parse(a, list.written(), 1_000)).failure);
    // A snapshot with 9 tiers prices nothing.
    var snapshot: std.Io.Writer.Allocating = .init(a);
    try snapshot.writer.writeAll("{\"rates\":{\"input\":1,\"output\":2},\"tiers\":[");
    for (0..TIERS_MAX + 1) |i| {
        if (i > 0) try snapshot.writer.writeByte(',');
        try snapshot.writer.print("{{\"above_tokens\":{d},\"rates\":{{\"input\":2,\"output\":4}}}}", .{(i + 1) * 1000});
    }
    try snapshot.writer.writeAll("]}");
    try testing.expectEqual(@as(?f64, null), try cost_of(a, snapshot.written(), .{ .input = 10 }));
}

test "spend prices: one-hour cache writes take cache_write_1h; without that rate the cost stays unknown" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const snapshot = "{\"rates\":{\"input\":3,\"output\":15,\"cache_read\":0.3,\"cache_write\":3.75,\"cache_write_1h\":6}}";
    const tokens: Tokens = .{ .cache_write = 1_000, .cache_write_1h = 400 };
    try testing.expectApproxEqAbs(@as(f64, (600.0 * 3.75 + 400.0 * 6.0) / 1_000_000.0), (try cost_of(a, snapshot, tokens)).?, 1e-12);
    const no_1h = "{\"rates\":{\"input\":3,\"output\":15,\"cache_write\":3.75}}";
    try testing.expectEqual(@as(?f64, null), try cost_of(a, no_1h, tokens));
    // Five-minute writes alone need only `cache_write`.
    try testing.expectApproxEqAbs(@as(f64, 0.00375), (try cost_of(a, no_1h, .{ .cache_write = 1_000 })).?, 1e-12);
}

test "spend prices: a call is priced with its own provider first, then the fallback provider" {
    var t = try server_db.TestHome.init();
    defer t.deinit();
    var db = try t.open_db();
    defer db.close();
    try put_manual(db, .{ .provider = "anthropic", .model = "claude-x", .kind = .manual, .source_url = "", .fetched_at = 0, .snapshot = "{\"rates\":{\"input\":3,\"output\":15}}" });
    try put_manual(db, .{ .provider = "openai", .model = "gpt-y", .kind = .manual, .source_url = "", .fetched_at = 0, .snapshot = "{\"rates\":{\"input\":1,\"output\":10}}" });
    var db_pricer: DbPricer = .{ .db = db, .gpa = testing.allocator };
    const pricer = db_pricer.pricer();
    const tokens: Tokens = .{ .input = 1_000_000 };
    // No own row: claude-code and claude-subscription take the anthropic price.
    try testing.expectApproxEqAbs(@as(f64, 3), pricer.cost("claude-code", "claude-x", tokens).?, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 3), pricer.cost("claude-subscription", "claude-x", tokens).?, 1e-12);
    // The other mappings of the source.
    try testing.expectEqualStrings("openai", fallback_provider("openai-codex").?);
    try testing.expectEqualStrings("moonshotai", fallback_provider("kimi-coding").?);
    try testing.expectApproxEqAbs(@as(f64, 1), pricer.cost("openai-chatgpt", "gpt-y", tokens).?, 1e-12);
    // The provider's own row wins over the fallback.
    try put_manual(db, .{ .provider = "claude-code", .model = "claude-x", .kind = .manual, .source_url = "", .fetched_at = 0, .snapshot = "{\"rates\":{\"input\":1,\"output\":1}}" });
    try testing.expectApproxEqAbs(@as(f64, 1), pricer.cost("claude-code", "claude-x", tokens).?, 1e-12);
    // A provider with no fallback and no row stays unknown.
    try testing.expectEqual(@as(?[]const u8, null), fallback_provider("glm"));
    try testing.expectEqual(@as(?f64, null), pricer.cost("glm", "claude-x", tokens));
    // A fallback that has no row stays unknown too.
    try testing.expectEqual(@as(?f64, null), pricer.cost("claude-code", "claude-z", tokens));
}

test "spend prices: the server.db pricer prices each token class from model_price" {
    var t = try server_db.TestHome.init();
    defer t.deinit();
    var db = try t.open_db();
    defer db.close();
    try put_manual(db, .{ .provider = "anthropic", .model = "claude-x", .kind = .manual, .source_url = "", .fetched_at = 0, .snapshot = "{\"rates\":{\"input\":3,\"output\":15,\"cache_read\":0.3,\"cache_write\":3.75}}" });
    var db_pricer: DbPricer = .{ .db = db, .gpa = testing.allocator };
    const pricer = db_pricer.pricer();
    // 1000 tokens of each class: 3 + 15 + 0.3 + 3.75 US$ per million.
    const all: Tokens = .{ .input = 1_000, .output = 1_000, .cache_read = 1_000, .cache_write = 1_000 };
    try testing.expectApproxEqAbs(@as(f64, 0.02205), pricer.cost("anthropic", "claude-x", all).?, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 0.0003), pricer.cost("anthropic", "claude-x", .{ .cache_read = 1_000 }).?, 1e-12);
    // A model with no row, and the none pricer, leave the cost unknown.
    try testing.expectEqual(@as(?f64, null), pricer.cost("anthropic", "claude-z", all));
    try testing.expectEqual(@as(?f64, null), Pricer.none.cost("anthropic", "claude-x", all));
}
