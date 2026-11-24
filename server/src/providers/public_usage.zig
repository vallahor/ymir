//! The account endpoints of public API-key providers. Missing amounts are not zero.
const std = @import("std");
const Snapshot = @import("UsageSnapshot.zig");
const codec = @import("../wire/codec.zig");
const descriptors = @import("descriptor.zig");

pub const Provider = enum(u32) { openrouter, deepseek, moonshotai };
pub const PROVIDER_COUNT: u32 = std.enums.values(Provider).len;
pub const Endpoint = struct { origin: []const u8, path: []const u8, key_env: []const u8 };

pub fn endpoint(provider: Provider) Endpoint {
    const key_env = inline for (comptime std.enums.values(Provider)) |item| {
        if (item == provider) break (comptime descriptors.find(@tagName(item)).?).key_env;
    } else unreachable;
    return switch (provider) {
        .openrouter => .{
            .origin = "https://openrouter.ai",
            .path = "/api/v1/credits",
            .key_env = key_env,
        },
        .deepseek => .{
            .origin = "https://api.deepseek.com",
            .path = "/user/balance",
            .key_env = key_env,
        },
        .moonshotai => .{
            .origin = "https://api.moonshot.ai",
            .path = "/v1/users/me/balance",
            .key_env = key_env,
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
    }
    var out: std.Io.Writer = .fixed(buffer);
    codec.encode(&out, .{ .version = Snapshot.VERSION, .windows = rows.items }) catch
        return error.InvalidResponse;
    return @intCast(out.end);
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
