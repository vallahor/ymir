//! The account endpoints of public API-key providers. Missing amounts are not zero.
const std = @import("std");
const Snapshot = @import("UsageSnapshot.zig");
const codec = @import("../wire/codec.zig");
const descriptors = @import("descriptor.zig");
const Header = @import("../plugin/service.zig").Header;

/// `anthropic` is a Claude plan (Claude Code's login or a setup token), not an API key.
pub const Provider = enum(u32) { openrouter, deepseek, moonshotai, anthropic };
pub const PROVIDER_COUNT: u32 = std.enums.values(Provider).len;
/// A key from the provider's variable, or the Claude login (its token variable first).
pub const Credential = union(enum) { key_env: []const u8, claude_login };
pub const Endpoint = struct {
    origin: []const u8,
    path: []const u8,
    credential: Credential,
    headers: []const Header = &.{},
};

/// The session provider ids that have an account source. Claude Code and the Claude
/// subscription read the same plan (reference: src/agent/usage_read.odin:38).
const SOURCES: std.StaticStringMap(Provider) = .initComptime(.{
    .{ "openrouter", .openrouter },
    .{ "deepseek", .deepseek },
    .{ "moonshotai", .moonshotai },
    .{ "claude-code", .anthropic },
    .{ "claude-subscription", .anthropic },
});

/// The source of a model's provider ("provider/id" or the provider alone).
pub fn source_of(model: []const u8) ?Provider {
    const id = if (std.mem.findScalar(u8, model, '/')) |slash| model[0..slash] else model;
    return SOURCES.get(id);
}

fn key_env_of(comptime provider: Provider) Credential {
    return .{ .key_env = (comptime descriptors.find(@tagName(provider)).?).key_env };
}

pub fn endpoint(provider: Provider) Endpoint {
    return switch (provider) {
        .openrouter => .{
            .origin = "https://openrouter.ai",
            .path = "/api/v1/credits",
            .credential = key_env_of(.openrouter),
        },
        .deepseek => .{
            .origin = "https://api.deepseek.com",
            .path = "/user/balance",
            .credential = key_env_of(.deepseek),
        },
        .moonshotai => .{
            .origin = "https://api.moonshot.ai",
            .path = "/v1/users/me/balance",
            .credential = key_env_of(.moonshotai),
        },
        .anthropic => .{
            .origin = "https://api.anthropic.com",
            .path = "/api/oauth/usage",
            .credential = .claude_login,
            .headers = &.{.{ .name = "anthropic-beta", .value = "oauth-2025-04-20" }},
        },
    };
}

const Unknown = std.json.Value.null;
const Credits = struct { data: struct {
    total_credits: std.json.Value = Unknown,
    total_usage: std.json.Value = Unknown,
} };
const Balance = struct {
    currency: ?[]const u8 = null,
    total_balance: std.json.Value = Unknown,
};
const Balances = struct { balance_infos: ?[]const Balance = null };
const Moonshot = struct { data: struct { available_balance: std.json.Value = Unknown } };
const Currency = enum { USD, CNY };
const Label = enum { credits, balance, @"USD balance", @"CNY balance" };
pub const MapError = error{InvalidResponse};

/// Encode only the normalized rows. The cache stamps the read time and validates all rows.
pub fn map(
    arena: std.mem.Allocator,
    provider: Provider,
    body: []const u8,
    buffer: *[Snapshot.RESPONSE_BYTES_MAX]u8,
) MapError!u32 {
    if (body.len > Snapshot.RESPONSE_BYTES_MAX) return error.InvalidResponse;
    var storage: [Snapshot.ROWS_MAX]Snapshot.WireRow = undefined;
    var rows = std.ArrayList(Snapshot.WireRow).initBuffer(&storage);
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    switch (provider) {
        .openrouter => {
            const input = std.json.parseFromSliceLeaky(Credits, arena, body, options) catch
                return error.InvalidResponse;
            if (amount(input.data.total_credits)) |total| {
                if (amount(input.data.total_usage)) |used| {
                    rows.appendAssumeCapacity(row(.credits, .USD, @max(0, total - used)));
                }
            }
        },
        .deepseek => {
            const input = std.json.parseFromSliceLeaky(Balances, arena, body, options) catch
                return error.InvalidResponse;
            const balances = input.balance_infos orelse &.{};
            if (balances.len > Snapshot.ROWS_MAX) return error.InvalidResponse;
            var seen: std.EnumSet(Currency) = .empty;
            for (balances) |balance| {
                const currency = std.meta.stringToEnum(Currency, balance.currency orelse "") orelse
                    continue;
                if (seen.contains(currency)) return error.InvalidResponse;
                seen.insert(currency);
                const value = amount(balance.total_balance) orelse continue;
                const label: Label = switch (currency) {
                    .USD => .@"USD balance",
                    .CNY => .@"CNY balance",
                };
                rows.appendAssumeCapacity(row(label, currency, value));
            }
        },
        .moonshotai => {
            const input = std.json.parseFromSliceLeaky(Moonshot, arena, body, options) catch
                return error.InvalidResponse;
            if (amount(input.data.available_balance)) |value| {
                rows.appendAssumeCapacity(row(.balance, .USD, value));
            }
        },
        .anthropic => {
            const input = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch
                return error.InvalidResponse;
            anthropic_rows(arena, input, &rows) catch return error.InvalidResponse;
        },
    }
    var out: std.Io.Writer = .fixed(buffer);
    codec.encode(&out, .{ .version = Snapshot.VERSION, .windows = rows.items }) catch
        return error.InvalidResponse;
    return @intCast(out.end);
}

const USAGE_WEEK_MINS = 7 * 24 * 60;
const SESSION_MINS = 300;
/// Longer labels do not fit a snapshot row; such a window gets the generic label.
const LABEL_BYTES_MAX = 48;
const LimitKind = enum { session, weekly, weekly_all, weekly_scoped };
const WindowTier = enum { primary, scoped };
const Block = struct { key: []const u8, label: []const u8, mins: i64, tier: WindowTier };
const BLOCKS = [_]Block{
    .{ .key = "five_hour", .label = "5h", .mins = SESSION_MINS, .tier = .primary },
    .{ .key = "seven_day", .label = "wk", .mins = USAGE_WEEK_MINS, .tier = .primary },
    .{ .key = "seven_day_opus", .label = "opus", .mins = USAGE_WEEK_MINS, .tier = .scoped },
    .{ .key = "seven_day_sonnet", .label = "sonnet", .mins = USAGE_WEEK_MINS, .tier = .scoped },
};

/// The plan windows of /api/oauth/usage: `limits[]` (session, weekly, weekly_all,
/// weekly_scoped) and the five_hour / seven_day blocks. Primary windows (`5h`, `wk`) come
/// before scoped ones, and `limits[]` wins over a block with the same label via `add_quota`.
/// A missing, null or out-of-range field skips its window.
fn anthropic_rows(
    arena: std.mem.Allocator,
    input: std.json.Value,
    rows: *std.ArrayList(Snapshot.WireRow),
) std.mem.Allocator.Error!void {
    const limits: []const std.json.Value = if (field(input, "limits")) |value|
        if (value == .array) value.array.items else &.{}
    else
        &.{};
    for ([_]WindowTier{ .primary, .scoped }) |tier| {
        try add_limit_rows(arena, limits, rows, tier);
        add_block_rows(input, rows, tier);
    }
}

fn add_limit_rows(
    arena: std.mem.Allocator,
    limits: []const std.json.Value,
    rows: *std.ArrayList(Snapshot.WireRow),
    tier: WindowTier,
) std.mem.Allocator.Error!void {
    for (limits) |limit| {
        const percent = percent_of(field(limit, "percent")) orelse continue;
        const kind_text = text_of(field(limit, "kind"));
        const parsed_kind = std.meta.stringToEnum(LimitKind, kind_text);
        const item_tier: WindowTier = if (parsed_kind) |kind| switch (kind) {
            .session, .weekly, .weekly_all => .primary,
            .weekly_scoped => .scoped,
        } else .scoped;
        if (item_tier != tier) continue;
        var label: []const u8 = if (kind_text.len > 0) kind_text else "limit";
        var mins: i64 = 0;
        if (parsed_kind) |kind| switch (kind) {
            .session => {
                label = "5h";
                mins = SESSION_MINS;
            },
            .weekly, .weekly_all => {
                label = "wk";
                mins = USAGE_WEEK_MINS;
            },
            .weekly_scoped => {
                const model = field(field(limit, "scope") orelse .null, "model") orelse .null;
                const name = text_of(field(model, "display_name"));
                label = if (name.len > 0)
                    try std.ascii.allocLowerString(arena, name)
                else
                    "model wk";
                mins = USAGE_WEEK_MINS;
            },
        } else if (std.mem.startsWith(u8, kind_text, "weekly")) {
            mins = USAGE_WEEK_MINS;
        }
        add_quota(rows, label, percent, field(limit, "resets_at"), mins);
    }
}

fn add_block_rows(
    input: std.json.Value,
    rows: *std.ArrayList(Snapshot.WireRow),
    tier: WindowTier,
) void {
    for (BLOCKS) |block| {
        if (block.tier != tier) continue;
        const value = field(input, block.key) orelse continue;
        const percent = percent_of(field(value, "utilization")) orelse continue;
        add_quota(rows, block.label, percent, field(value, "resets_at"), block.mins);
    }
}

/// A snapshot holds at most ROWS_MAX rows with distinct labels: further windows are dropped.
fn add_quota(
    rows: *std.ArrayList(Snapshot.WireRow),
    label_in: []const u8,
    percent: f64,
    reset: ?std.json.Value,
    mins: i64,
) void {
    if (rows.items.len == Snapshot.ROWS_MAX) return;
    const label = if (label_in.len <= LABEL_BYTES_MAX) label_in else "model wk";
    for (rows.items) |previous| {
        if (std.mem.eql(u8, previous.label, label)) return;
    }
    const resets_at_ms = reset_ms(reset orelse .null);
    rows.appendAssumeCapacity(.{
        .kind = .quota,
        .label = label,
        .used_fraction = percent / 100,
        .resets_at_ms = if (resets_at_ms > 0) resets_at_ms else null,
        .period_ms = if (mins > 0) mins * std.time.ms_per_min else null,
    });
}

fn field(value: std.json.Value, name: []const u8) ?std.json.Value {
    return switch (value) {
        .object => |object| object.get(name),
        else => null,
    };
}

fn text_of(value: ?std.json.Value) []const u8 {
    return switch (value orelse .null) {
        .string => |text| text,
        else => "",
    };
}

fn number_of(value: std.json.Value) ?f64 {
    return switch (value) {
        .integer => |integer| @floatFromInt(integer),
        .float => |float| float,
        else => null,
    };
}

/// A whole percent in 0..100; the reference rounds half up.
fn percent_of(value: ?std.json.Value) ?f64 {
    const number = number_of(value orelse .null) orelse return null;
    if (!(number >= 0 and number <= 100)) return null;
    return @floor(number + 0.5);
}

/// An ISO time, unix seconds or unix ms to unix ms; 0: none.
fn reset_ms(value: std.json.Value) i64 {
    switch (value) {
        .string => |text| return iso_ms(text) orelse 0,
        else => {},
    }
    const number = number_of(value) orelse return 0;
    if (!(number > 0 and number < 1e15)) return 0;
    return if (number < 1e11) @intFromFloat(number * 1000) else @intFromFloat(number);
}

/// `YYYY-MM-DDTHH:MM:SS[.fraction](Z|+HH:MM|-HH:MM)` (RFC 3339) to unix ms; null: unreadable
/// or before 1970.
pub fn iso_ms(text: []const u8) ?i64 {
    if (text.len < 20) return null;
    if (text[4] != '-' or text[7] != '-' or text[13] != ':' or text[16] != ':') return null;
    if (text[10] != 'T' and text[10] != 't' and text[10] != ' ') return null;
    const year = digits(text[0..4]) orelse return null;
    const month = digits(text[5..7]) orelse return null;
    const day = digits(text[8..10]) orelse return null;
    const hour = digits(text[11..13]) orelse return null;
    const minute = digits(text[14..16]) orelse return null;
    const second = digits(text[17..19]) orelse return null;
    if (month < 1 or month > 12 or day < 1 or day > 31) return null;
    if (hour > 23 or minute > 59 or second > 60) return null;
    var rest = text[19..];
    var ms: i64 = 0;
    if (rest[0] == '.') {
        var index: usize = 1;
        var scale: i64 = 100;
        while (index < rest.len and std.ascii.isDigit(rest[index])) : (index += 1) {
            ms += (rest[index] - '0') * scale;
            scale = @divFloor(scale, 10);
        }
        if (index == 1) return null;
        rest = rest[index..];
    }
    var offset_min: i64 = 0;
    if (rest.len == 1 and (rest[0] == 'Z' or rest[0] == 'z')) {
        offset_min = 0;
    } else if (rest.len == 6 and (rest[0] == '+' or rest[0] == '-') and rest[3] == ':') {
        const offset_hour = digits(rest[1..3]) orelse return null;
        const offset_minute = digits(rest[4..6]) orelse return null;
        offset_min = offset_hour * 60 + offset_minute;
        if (rest[0] == '-') offset_min = -offset_min;
    } else return null;
    const days = days_from_civil(year, month, day);
    const seconds = days * std.time.s_per_day + hour * 3600 + minute * 60 + second -
        offset_min * 60;
    if (seconds < 0) return null;
    return seconds * 1000 + ms;
}

fn digits(text: []const u8) ?i64 {
    var value: i64 = 0;
    for (text) |byte| {
        if (!std.ascii.isDigit(byte)) return null;
        value = value * 10 + (byte - '0');
    }
    return value;
}

/// Days from 1970-01-01 to a proleptic Gregorian date. The algorithm is Howard Hinnant's
/// days_from_civil (https://howardhinnant.github.io/date_algorithms.html), chosen for its
/// exact integer math with no table.
fn days_from_civil(year_in: i64, month: i64, day: i64) i64 {
    const year = if (month <= 2) year_in - 1 else year_in;
    const era = @divFloor(year, 400);
    const year_of_era = year - era * 400;
    const month_index = if (month > 2) month - 3 else month + 9;
    const day_of_year = @divFloor(153 * month_index + 2, 5) + day - 1;
    const day_of_era = year_of_era * 365 + @divFloor(year_of_era, 4) -
        @divFloor(year_of_era, 100) + day_of_year;
    return era * 146097 + day_of_era - 719468;
}

fn amount(value: std.json.Value) ?f64 {
    const number: f64 = switch (value) {
        .integer => |integer| @floatFromInt(integer),
        .float => |float| float,
        .number_string, .string => |text| std.fmt.parseFloat(f64, text) catch return null,
        .null, .bool, .object, .array => return null,
    };
    return if (std.math.isFinite(number) and number >= 0) number else null;
}

fn row(label: Label, currency: Currency, value: f64) Snapshot.WireRow {
    return .{
        .kind = .balance,
        .label = @tagName(label),
        .amount = value,
        .unit = @tagName(currency),
    };
}

const testing = std.testing;

fn anthropic_windows(arena: std.mem.Allocator, body: []const u8) ![]const Snapshot.WireRow {
    var buffer: [Snapshot.RESPONSE_BYTES_MAX]u8 = undefined;
    const len = try map(arena, .anthropic, body, &buffer);
    const snapshot = try arena.create(Snapshot);
    snapshot.* = try Snapshot.decode(arena, buffer[0..len], 0);
    const rows = try arena.create([Snapshot.ROWS_MAX]Snapshot.WireRow);
    return snapshot.wire_rows(rows);
}

// reference: src/agent/usage_read_test.odin:13 (test_usage_read_parsers, the Anthropic and
// source cases; the server has no OpenAI or Z.ai account source). A percent is a used fraction
// here: 24 % is 0.24.
test "public provider usage: Anthropic plan windows and the sources of model ids" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const week_ms: i64 = USAGE_WEEK_MINS * std.time.ms_per_min;
    var w = try anthropic_windows(arena, "{\"limits\":[{\"kind\":\"session\",\"percent\":23.6," ++
        "\"resets_at\":\"2026-11-03T15:00:00Z\"},{\"kind\":\"weekly_all\",\"percent\":41}," ++
        "{\"kind\":\"weekly_scoped\",\"percent\":7," ++
        "\"scope\":{\"model\":{\"display_name\":\"Opus\"}}}]}");
    try testing.expectEqual(3, w.len);
    try testing.expectEqualStrings("5h", w[0].label);
    try testing.expectEqual(@as(?f64, 0.24), w[0].used_fraction);
    try testing.expectEqual(@as(?i64, 300 * std.time.ms_per_min), w[0].period_ms);
    try testing.expectEqual(@as(?i64, 1793718000000), w[0].resets_at_ms);
    try testing.expectEqualStrings("wk", w[1].label);
    try testing.expectEqual(@as(?i64, week_ms), w[1].period_ms);
    try testing.expectEqualStrings("opus", w[2].label);
    const blocks = "{\"five_hour\":{\"utilization\":12,\"resets_at\":1793718000}," ++
        "\"seven_day\":{\"utilization\":50},\"seven_day_opus\":null}";
    w = try anthropic_windows(arena, blocks);
    try testing.expectEqual(2, w.len);
    try testing.expectEqualStrings("5h", w[0].label);
    try testing.expectEqual(@as(?i64, 1793718000000), w[0].resets_at_ms);
    try testing.expectEqualStrings("wk", w[1].label);
    // the endpoint's answer today: blocks with null ones, an ISO time with microseconds and an
    // offset
    const today = "{\"five_hour\":null,\"seven_day\":{\"utilization\":19.0," ++
        "\"resets_at\":\"2026-11-10T07:59:59.906192+00:00\"},\"seven_day_opus\":null," ++
        "\"iguana_necktie\":{\"utilization\":0.0}}";
    const w1 = try anthropic_windows(arena, today);
    try testing.expectEqual(1, w1.len);
    try testing.expectEqualStrings("wk", w1[0].label);
    try testing.expectEqual(@as(?f64, 0.19), w1[0].used_fraction);
    try testing.expectEqual(1794297599, @divFloor(w1[0].resets_at_ms.?, 1000));
    // The server answers "unavailable" for a body that is not JSON; the reference shows no window.
    try testing.expectError(error.InvalidResponse, anthropic_windows(arena, "not json"));
    // out of range
    w = try anthropic_windows(arena,
        \\{"limits":[{"kind":"session","percent":140}]}
    );
    try testing.expectEqual(0, w.len);

    try testing.expectEqual(@as(?Provider, .anthropic), source_of("claude-code/opus"));
    try testing.expectEqual(@as(?Provider, .anthropic), source_of("claude-subscription"));
    try testing.expectEqual(@as(?Provider, .openrouter), source_of("openrouter/x"));
    try testing.expectEqual(@as(?Provider, null), source_of("groq/llama"));
}

test "public provider usage: Anthropic weekly window survives scoped limits" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const week_ms: i64 = USAGE_WEEK_MINS * std.time.ms_per_min;
    const session_ms: i64 = SESSION_MINS * std.time.ms_per_min;

    // Recorded account reply with a scoped weekly limit in `limits[]`, `seven_day`, and no 5 h
    // window (see docs/design/claude-subscription-fable-429.md).
    const hybrid_ultra =
        "{\"five_hour\":null,\"seven_day\":{\"utilization\":50.0," ++
        "\"resets_at\":\"2026-12-10T07:59:59.906192+00:00\"},\"seven_day_opus\":null," ++
        "\"limits\":[{\"kind\":\"weekly_scoped\",\"percent\":1.4,\"is_active\":false," ++
        "\"scope\":{\"model\":{\"display_name\":\"Fable\"}}}]," ++
        "\"extra_usage\":{\"is_enabled\":false}}";
    var w = try anthropic_windows(arena, hybrid_ultra);
    try testing.expectEqual(2, w.len);
    try testing.expectEqualStrings("wk", w[0].label);
    try testing.expectEqual(@as(?f64, 0.50), w[0].used_fraction);
    try testing.expectEqual(@as(?i64, week_ms), w[0].period_ms);
    try testing.expectEqual(1796889599, @divFloor(w[0].resets_at_ms.?, 1000));
    try testing.expectEqualStrings("fable", w[1].label);
    try testing.expectEqual(@as(?f64, 0.01), w[1].used_fraction);
    try testing.expectEqual(@as(?i64, week_ms), w[1].period_ms);

    // `limits[]` carries session + scoped while `seven_day` carries the overall weekly window.
    const hybrid_pro =
        "{\"five_hour\":{\"utilization\":12},\"seven_day\":{\"utilization\":60}," ++
        "\"limits\":[{\"kind\":\"session\",\"percent\":25}," ++
        "{\"kind\":\"weekly_scoped\",\"percent\":7," ++
        "\"scope\":{\"model\":{\"display_name\":\"Fable\"}}}]}";
    w = try anthropic_windows(arena, hybrid_pro);
    try testing.expectEqual(3, w.len);
    try testing.expectEqualStrings("5h", w[0].label);
    try testing.expectEqual(@as(?f64, 0.25), w[0].used_fraction);
    try testing.expectEqual(@as(?i64, session_ms), w[0].period_ms);
    try testing.expectEqualStrings("wk", w[1].label);
    try testing.expectEqual(@as(?f64, 0.60), w[1].used_fraction);
    try testing.expectEqual(@as(?i64, week_ms), w[1].period_ms);
    try testing.expectEqualStrings("fable", w[2].label);
    try testing.expectEqual(@as(?f64, 0.07), w[2].used_fraction);

    // `kind: "weekly"` in `limits[]` normalizes to `wk`.
    const weekly_kind =
        "{\"limits\":[{\"kind\":\"session\",\"percent\":10}," ++
        "{\"kind\":\"weekly\",\"percent\":41}]}";
    w = try anthropic_windows(arena, weekly_kind);
    try testing.expectEqual(2, w.len);
    try testing.expectEqualStrings("5h", w[0].label);
    try testing.expectEqualStrings("wk", w[1].label);
    try testing.expectEqual(@as(?f64, 0.41), w[1].used_fraction);
    try testing.expectEqual(@as(?i64, week_ms), w[1].period_ms);
}
