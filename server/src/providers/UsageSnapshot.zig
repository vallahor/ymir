//! One validated account snapshot. No part of the input buffer is retained.
const UsageSnapshot = @This();
const std = @import("std");
const codec = @import("../wire/codec.zig");

pub const VERSION = 1;
pub const RESPONSE_BYTES_MAX = 8192;
pub const ROWS_MAX = 8;
const LABEL_BYTES_MAX = 48;
const UNIT_BYTES_MAX = 16;
// UTC milliseconds through the end of year 9999; periods cannot exceed one year.
const TIMESTAMP_MS_MAX = 253_402_300_799_999;
const PERIOD_MS_MAX = 366 * std.time.ms_per_day;
const PACE_TOLERANCE = 0.05;

updated_at_ms: i64,
rows: [ROWS_MAX]Row = undefined,
row_count: u8 = 0,

pub const Kind = enum(u8) { quota, balance };
pub const Pace = enum { ahead, on_pace, under };
pub const Quota = struct {
    used_fraction: f64,
    resets_at_ms: ?i64,
    period_ms: ?i64,

    pub fn reset_in_ms(quota: Quota, now_ms: i64) ?i64 {
        const reset = quota.resets_at_ms orelse return null;
        return @max(0, reset -| now_ms);
    }

    /// The tick is absent after reset or if the source did not supply a period and reset.
    pub fn elapsed_fraction(quota: Quota, now_ms: i64) ?f64 {
        const remaining = quota.reset_in_ms(now_ms) orelse return null;
        const period = quota.period_ms orelse return null;
        if (remaining == 0 or period <= 0) return null;
        const elapsed: f64 = @floatFromInt(period - @min(remaining, period));
        return elapsed / @as(f64, @floatFromInt(period));
    }

    pub fn pace(quota: Quota, now_ms: i64) ?Pace {
        const elapsed = quota.elapsed_fraction(now_ms) orelse return null;
        if (quota.used_fraction > elapsed + PACE_TOLERANCE) return .ahead;
        if (quota.used_fraction < elapsed - PACE_TOLERANCE) return .under;
        return .on_pace;
    }
};

const Text = struct {
    bytes: [LABEL_BYTES_MAX]u8 = undefined,
    len: u8,

    fn init(text: []const u8, limit: u8) DecodeError!Text {
        std.debug.assert(limit <= LABEL_BYTES_MAX);
        if (text.len == 0 or text.len > limit) return error.InvalidSnapshot;
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidSnapshot;
        for (text) |byte| {
            if (byte < 0x20 or byte == 0x7f) return error.InvalidSnapshot;
        }
        var result: Text = .{ .len = @intCast(text.len) };
        @memcpy(result.bytes[0..text.len], text);
        return result;
    }

    fn slice(value: *const Text) []const u8 {
        return value.bytes[0..value.len];
    }
};

pub const Row = struct {
    label: Text,
    data: Data,

    pub const Data = union(Kind) {
        quota: Quota,
        balance: struct { amount: f64, unit: Text },
    };
    comptime {
        std.debug.assert(@sizeOf(Data) == 72);
    }
};

/// The flat row at the JSON boundary; each kind has its own fields.
pub const WireRow = struct {
    kind: Kind,
    label: []const u8,
    used_fraction: ?f64 = null,
    resets_at_ms: ?i64 = null,
    period_ms: ?i64 = null,
    amount: ?f64 = null,
    unit: ?[]const u8 = null,
};

const Input = struct {
    version: u32,
    updated_at_ms: ?i64 = null,
    windows: []const WireRow,
};

pub const DecodeError = codec.DecodeError || error{InvalidSnapshot};

/// Decode and validate the whole snapshot before a caller can publish any row.
pub fn decode(arena: std.mem.Allocator, bytes: []const u8, now_ms: i64) DecodeError!UsageSnapshot {
    if (bytes.len > RESPONSE_BYTES_MAX) return error.InvalidSnapshot;
    const input = try codec.decode(Input, arena, bytes, null);
    if (input.version != VERSION or input.windows.len > ROWS_MAX) return error.InvalidSnapshot;
    const updated_at_ms = input.updated_at_ms orelse now_ms;
    if (!valid_time(updated_at_ms)) return error.InvalidSnapshot;
    var snapshot: UsageSnapshot = .{ .updated_at_ms = updated_at_ms };
    for (input.windows) |window| {
        const row = try row_from(window);
        for (snapshot.rows[0..snapshot.row_count]) |*previous| {
            if (std.mem.eql(u8, previous.label.slice(), row.label.slice()))
                return error.InvalidSnapshot;
        }
        snapshot.rows[snapshot.row_count] = row;
        snapshot.row_count += 1;
    }
    return snapshot;
}

fn valid_time(value: i64) bool {
    return value >= 0 and value <= TIMESTAMP_MS_MAX;
}

fn row_from(window: WireRow) DecodeError!Row {
    const label = try Text.init(window.label, LABEL_BYTES_MAX);
    const data: Row.Data = switch (window.kind) {
        .quota => blk: {
            const fraction = window.used_fraction orelse return error.InvalidSnapshot;
            if (!std.math.isFinite(fraction) or fraction < 0 or fraction > 1)
                return error.InvalidSnapshot;
            if (window.amount != null or window.unit != null) return error.InvalidSnapshot;
            if (window.resets_at_ms) |reset| {
                if (!valid_time(reset)) return error.InvalidSnapshot;
            }
            if (window.period_ms) |period| {
                if (period <= 0 or period > PERIOD_MS_MAX) return error.InvalidSnapshot;
            }
            break :blk .{ .quota = .{
                .used_fraction = fraction,
                .resets_at_ms = window.resets_at_ms,
                .period_ms = window.period_ms,
            } };
        },
        .balance => blk: {
            const amount = window.amount orelse return error.InvalidSnapshot;
            if (!std.math.isFinite(amount) or amount < 0) return error.InvalidSnapshot;
            if (window.used_fraction != null or window.resets_at_ms != null or
                window.period_ms != null) return error.InvalidSnapshot;
            const unit_text = window.unit orelse return error.InvalidSnapshot;
            const unit = try Text.init(unit_text, UNIT_BYTES_MAX);
            break :blk .{ .balance = .{ .amount = amount, .unit = unit } };
        },
    };
    return .{ .label = label, .data = data };
}

/// The result borrows text from `snapshot` until the reply has been written.
pub fn wire_rows(snapshot: *const UsageSnapshot, buffer: *[ROWS_MAX]WireRow) []const WireRow {
    const rows = snapshot.rows[0..snapshot.row_count];
    for (rows, buffer[0..rows.len]) |*row, *out| {
        out.* = switch (row.data) {
            .quota => |quota| .{
                .kind = .quota,
                .label = row.label.slice(),
                .used_fraction = quota.used_fraction,
                .resets_at_ms = quota.resets_at_ms,
                .period_ms = quota.period_ms,
            },
            .balance => |*balance| .{
                .kind = .balance,
                .label = row.label.slice(),
                .amount = balance.amount,
                .unit = balance.unit.slice(),
            },
        };
    }
    return buffer[0..rows.len];
}

pub fn age_ms(snapshot: *const UsageSnapshot, now_ms: i64) i64 {
    return @max(0, now_ms -| snapshot.updated_at_ms);
}

const testing = std.testing;

test "provider usage: missing rows differ from measured zero quota and balance" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const empty = try decode(arena, "{\"version\":1,\"windows\":[]}", 2000);
    try testing.expectEqual(0, empty.row_count);
    try testing.expectEqual(2000, empty.updated_at_ms);
    const snapshot = try decode(arena,
        \\{"version":1,"updated_at_ms":1000,"windows":[
        \\{"kind":"quota","label":"wk","used_fraction":0},
        \\{"kind":"balance","label":"credits","amount":0,"unit":"USD"}]}
    , 2000);
    var buffer: [ROWS_MAX]WireRow = undefined;
    const rows_on_wire = snapshot.wire_rows(&buffer);
    try testing.expectEqual(2, rows_on_wire.len);
    try testing.expectEqual(@as(?f64, 0), rows_on_wire[0].used_fraction);
    try testing.expectEqual(null, rows_on_wire[0].resets_at_ms);
    try testing.expectEqual(null, rows_on_wire[0].period_ms);
    try testing.expectEqual(@as(?f64, 0), rows_on_wire[1].amount);
    try testing.expectEqualStrings("USD", rows_on_wire[1].unit.?);
    try testing.expectEqual(null, rows_on_wire[1].used_fraction);
    try testing.expectEqual(null, rows_on_wire[1].period_ms);
    try testing.expectEqual(null, rows_on_wire[1].resets_at_ms);
    try testing.expectEqual(1000, snapshot.updated_at_ms);
    try testing.expectEqual(1000, snapshot.age_ms(2000));
    try testing.expectEqual(0, snapshot.age_ms(900));
}

test "provider usage: reject invalid or duplicate rows, oversize text and too many rows" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const prefix = "{\"version\":1,\"windows\":[";
    const quota = "{\"kind\":\"quota\",\"label\":\"wk\",\"used_fraction\":0}";
    const cases = [_][]const u8{
        "{\"version\":2,\"windows\":[]}",
        "{\"version\":1,\"updated_at_ms\":-1,\"windows\":[]}",
        prefix ++ quota ++ "," ++ quota ++ "]}",
        prefix ++ "{\"kind\":\"quota\",\"label\":\"wk\"}]}",
        prefix ++ "{\"kind\":\"quota\",\"label\":\"wk\",\"used_fraction\":-0.1}]}",
        prefix ++ "{\"kind\":\"quota\",\"label\":\"wk\",\"used_fraction\":1.1}]}",
        prefix ++ "{\"kind\":\"quota\",\"label\":\"wk\",\"used_fraction\":1e999}]}",
        prefix ++ "{\"kind\":\"quota\",\"label\":\"wk\",\"used_fraction\":1,\"period_ms\":0}]}",
        prefix ++ "{\"kind\":\"quota\",\"label\":\"wk\",\"used_fraction\":1,\"resets_at_ms\":-1}]}",
        prefix ++ "{\"kind\":\"quota\",\"label\":\"wk\",\"used_fraction\":1,\"amount\":5}]}",
        prefix ++ "{\"kind\":\"balance\",\"label\":\"credit\",\"amount\":-1,\"unit\":\"USD\"}]}",
        prefix ++ "{\"kind\":\"balance\",\"label\":\"credit\",\"amount\":1}]}",
        prefix ++ "{\"kind\":\"balance\",\"label\":\"credit\",\"amount\":1," ++
            "\"unit\":\"01234567890123456\"}]}",
        prefix ++ "{\"kind\":\"quota\",\"label\":\"0123456789012345678901234567890123456789" ++
            "012345678\",\"used_fraction\":0}]}",
        prefix ++ quota ++ "," ++ quota ++ "," ++ quota ++ "," ++ quota ++ "," ++ quota ++
            "," ++ quota ++ "," ++ quota ++ "," ++ quota ++ "," ++ quota ++ "]}",
    };
    for (cases) |bytes| try testing.expectError(error.InvalidSnapshot, decode(arena, bytes, 1));
    const oversize: [RESPONSE_BYTES_MAX + 1]u8 = @splat(' ');
    try testing.expectError(error.InvalidSnapshot, decode(arena, &oversize, 1));
    try testing.expectError(error.UnknownName, decode(
        arena,
        prefix ++ "{\"kind\":\"other\",\"label\":\"wk\"}]}",
        1,
    ));
}

test "provider usage: pace uses the reset window and never predicts beyond it" {
    var quota: Quota = .{ .used_fraction = 0.55, .resets_at_ms = 2000, .period_ms = 1000 };
    try testing.expectEqual(@as(?i64, 500), quota.reset_in_ms(1500));
    try testing.expectEqual(@as(?f64, 0.5), quota.elapsed_fraction(1500));
    try testing.expectEqual(@as(?Pace, .on_pace), quota.pace(1500));
    quota.used_fraction = 0.56;
    try testing.expectEqual(@as(?Pace, .ahead), quota.pace(1500));
    quota.used_fraction = 0.44;
    try testing.expectEqual(@as(?Pace, .under), quota.pace(1500));
    try testing.expectEqual(@as(?f64, 0), quota.elapsed_fraction(800));
    try testing.expectEqual(@as(?i64, 0), quota.reset_in_ms(2000));
    try testing.expectEqual(null, quota.pace(2000));
    quota.period_ms = null;
    try testing.expectEqual(null, quota.elapsed_fraction(1500));
    quota.resets_at_ms = null;
    try testing.expectEqual(null, quota.reset_in_ms(1500));
}
