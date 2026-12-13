//! The version 1 account usage reply, independent of the token usage event.
const std = @import("std");
const wire = @import("wire.zig");

pub const METHOD: wire.Method = .@"x-ymir/usage";
pub const REPLY_BYTES_MAX = 8192 + 128; // Snapshot and JSON-RPC envelope.
const ROWS_MAX = 8;
pub const RETRY_IN_MS_MAX: u32 = 3_600_000;
const PERIOD_MS_MAX = 366 * std.time.ms_per_day;
const TIME_MS_MAX = 253_402_300_799_999;
const DECODE: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
const DecodeError = error{InvalidSnapshot};

pub const State = enum { fresh, stale, unavailable };
pub const Failure = enum {
    none,
    limited,
    refused,
    no_answer,
    no_login,
    login_expired,
    executable_not_found,
    timed_out,
    cli_failed,
    invalid_response,
};
pub const Kind = enum { quota, balance };
pub const Label = enum { @"5h", wk, monthly, credits, other };
pub const Outcome = union(enum) { snapshot: Snapshot, refused, failed };

fn Text(comptime bytes_max: u8) type {
    return struct {
        bytes: [bytes_max]u8 = undefined,
        len: u8 = 0,

        fn init(input: []const u8) DecodeError!@This() {
            if (input.len == 0 or input.len > bytes_max) return error.InvalidSnapshot;
            if (!std.unicode.utf8ValidateSlice(input)) return error.InvalidSnapshot;
            for (input) |byte| {
                if (byte < 0x20 or byte == 0x7f) return error.InvalidSnapshot;
            }
            var result: @This() = .{ .len = @intCast(input.len) };
            @memcpy(result.bytes[0..input.len], input);
            return result;
        }

        pub fn slice(value: *const @This()) []const u8 {
            return value.bytes[0..value.len];
        }
    };
}

pub const Quota = struct { fraction: f64, reset: ?i64 = null, period: ?i64 = null };
pub const Balance = struct { amount: f64, unit: Text(16) };
pub const Row = struct {
    label: Text(48),
    name: Label,
    data: union(Kind) { quota: Quota, balance: Balance },
};

pub const Snapshot = struct {
    state: State,
    provider: Text(64) = .{},
    updated_at_ms: ?i64 = null,
    retry_in_ms: ?u32 = null,
    failure: Failure = .none,
    err: Text(32) = .{},
    storage: [ROWS_MAX]Row = undefined,
    count: u8 = 0,

    pub fn rows(snapshot: *const Snapshot) []const Row {
        return snapshot.storage[0..snapshot.count];
    }
};

const Input = struct {
    version: u32,
    state: State,
    provider: ?[]const u8 = null,
    updated_at_ms: ?i64 = null,
    retry_in_ms: ?u32 = null,
    failure: ?[]const u8 = null,
    @"error": ?[]const u8 = null,
    windows: ?[]const Window = null,
};

const Window = struct {
    kind: Kind,
    label: []const u8,
    used_fraction: ?f64 = null,
    resets_at_ms: ?i64 = null,
    period_ms: ?i64 = null,
    amount: ?f64 = null,
    unit: ?[]const u8 = null,
};

fn valid_time(time_ms: i64) bool {
    return time_ms >= 0 and time_ms <= TIME_MS_MAX;
}

fn row_of(window: Window) DecodeError!Row {
    var row: Row = .{
        .name = std.meta.stringToEnum(Label, window.label) orelse .other,
        .label = try .init(window.label),
        .data = undefined,
    };
    row.data = switch (window.kind) {
        .quota => quota: {
            const fraction = window.used_fraction orelse return error.InvalidSnapshot;
            if (!std.math.isFinite(fraction) or fraction < 0 or fraction > 1)
                return error.InvalidSnapshot;
            if (window.amount != null or window.unit != null) return error.InvalidSnapshot;
            if (window.resets_at_ms) |time| if (!valid_time(time)) return error.InvalidSnapshot;
            if (window.period_ms) |period| {
                if (period <= 0 or period > PERIOD_MS_MAX) return error.InvalidSnapshot;
            }
            break :quota .{ .quota = .{
                .fraction = fraction,
                .reset = window.resets_at_ms,
                .period = window.period_ms,
            } };
        },
        .balance => balance: {
            const amount = window.amount orelse return error.InvalidSnapshot;
            if (!std.math.isFinite(amount) or amount < 0) return error.InvalidSnapshot;
            if (window.used_fraction != null or window.resets_at_ms != null or
                window.period_ms != null) return error.InvalidSnapshot;
            const unit = window.unit orelse return error.InvalidSnapshot;
            break :balance .{ .balance = .{ .amount = amount, .unit = try .init(unit) } };
        },
    };
    return row;
}

fn snapshot_of(input: Input) DecodeError!Snapshot {
    if (input.version != 1) return error.InvalidSnapshot;
    if (input.retry_in_ms) |wait| if (wait > RETRY_IN_MS_MAX) return error.InvalidSnapshot;
    var snapshot: Snapshot = .{
        .state = input.state,
        .updated_at_ms = input.updated_at_ms,
        .retry_in_ms = input.retry_in_ms,
        .failure = if (input.failure) |name|
            std.meta.stringToEnum(Failure, name) orelse .none
        else
            .none,
    };
    if (input.provider) |provider| snapshot.provider = try .init(provider);
    if (input.@"error") |err_text| {
        if (Text(32).init(err_text)) |parsed| {
            snapshot.err = parsed;
        } else |_| {}
    }
    switch (input.state) {
        .unavailable => {
            if (input.windows != null or input.updated_at_ms != null) return error.InvalidSnapshot;
            return snapshot;
        },
        .fresh, .stale => if (input.provider == null) return error.InvalidSnapshot,
    }
    if (input.updated_at_ms) |time| if (!valid_time(time)) return error.InvalidSnapshot;
    const windows = input.windows orelse return error.InvalidSnapshot;
    if (windows.len > ROWS_MAX) return error.InvalidSnapshot;
    for (windows) |window| {
        const row = try row_of(window);
        for (snapshot.rows()) |*previous| {
            if (std.mem.eql(u8, previous.label.slice(), row.label.slice()))
                return error.InvalidSnapshot;
        }
        snapshot.storage[snapshot.count] = row;
        snapshot.count += 1;
    }
    return snapshot;
}

/// The one in-flight request slot. Both the blocking and nonblocking readers use it.
pub const Request = struct {
    id: ?i64 = null,
    outcome: ?Outcome = null,

    pub fn begin(request: *Request, id: i64) void {
        std.debug.assert(request.id == null);
        std.debug.assert(request.outcome == null);
        request.id = id;
    }

    pub fn take(request: *Request) ?Outcome {
        const outcome = request.outcome;
        request.outcome = null;
        return outcome;
    }

    /// The caller has classified the JSON-RPC head. Do not retain the line or its arena.
    pub fn receive(request: *Request, id: ?i64, scratch: std.mem.Allocator, line: []const u8) bool {
        const expected = request.id orelse return false;
        if (id != expected) return false;
        request.id = null;
        request.outcome = decode(scratch, line);
        return true;
    }
};

const Reply = struct {
    result: ?struct { value: Input } = null,
    @"error": ?struct { code: i64, data: ?struct { kind: wire.ErrorKind } = null } = null,
};

fn decode(scratch: std.mem.Allocator, line: []const u8) Outcome {
    if (line.len > REPLY_BYTES_MAX) return .failed;
    const reply = std.json.parseFromSliceLeaky(Reply, scratch, line, DECODE) catch return .failed;
    if (reply.@"error") |failure| {
        if (failure.code == -32601) return .refused;
        const info = failure.data orelse return .failed;
        return switch (info.kind) {
            .unauthorized, .forbidden, .unsupported, .method_not_found, .not_found => .refused,
            .parse,
            .invalid_request,
            .invalid_params,
            .internal,
            .overloaded,
            .not_initialized,
            .cursor_gone,
            .conflict,
            .setting_scope,
            => .failed,
        };
    }
    const result = reply.result orelse return .failed;
    return .{ .snapshot = snapshot_of(result.value) catch return .failed };
}

test "provider_usage: retry_in_ms decodes within cap and rejects overflow" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ok =
        \\{"jsonrpc":"2.0","id":1,"result":{"value":{"version":1,"state":"unavailable",
        \\"provider":"claude-code","retry_in_ms":60000}}}
    ;
    const too_long =
        \\{"jsonrpc":"2.0","id":1,"result":{"value":{"version":1,"state":"unavailable",
        \\"provider":"claude-code","retry_in_ms":3600001}}}
    ;
    const parsed = decode(arena.allocator(), ok);
    try std.testing.expectEqual(@as(?u32, 60_000), parsed.snapshot.retry_in_ms);
    try std.testing.expectEqual(Outcome.failed, decode(arena.allocator(), too_long));
}

test "provider_usage: failure and error decode on unavailable snapshots" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const limited =
        \\{"jsonrpc":"2.0","id":1,"result":{"value":{"version":1,"state":"unavailable",
        \\"provider":"claude-subscription","failure":"limited","error":"HTTP 429",
        \\"retry_in_ms":60000}}}
    ;
    const expired =
        \\{"jsonrpc":"2.0","id":1,"result":{"value":{"version":1,"state":"unavailable",
        \\"provider":"claude-subscription","failure":"login_expired"}}}
    ;
    const unknown =
        \\{"jsonrpc":"2.0","id":1,"result":{"value":{"version":1,"state":"unavailable",
        \\"provider":"claude-subscription","failure":"future_reason"}}}
    ;
    const missing_cli =
        \\{"jsonrpc":"2.0","id":1,"result":{"value":{"version":1,"state":"unavailable",
        \\"provider":"antigravity","failure":"executable_not_found"}}}
    ;
    const timed_out =
        \\{"jsonrpc":"2.0","id":1,"result":{"value":{"version":1,"state":"unavailable",
        \\"provider":"antigravity","failure":"timed_out"}}}
    ;
    const cli_failed =
        \\{"jsonrpc":"2.0","id":1,"result":{"value":{"version":1,"state":"unavailable",
        \\"provider":"antigravity","failure":"cli_failed"}}}
    ;
    const invalid_response =
        \\{"jsonrpc":"2.0","id":1,"result":{"value":{"version":1,"state":"unavailable",
        \\"provider":"antigravity","failure":"invalid_response"}}}
    ;
    const a = decode(arena.allocator(), limited);
    try std.testing.expectEqual(Failure.limited, a.snapshot.failure);
    try std.testing.expectEqualStrings("HTTP 429", a.snapshot.err.slice());
    const b = decode(arena.allocator(), expired);
    try std.testing.expectEqual(Failure.login_expired, b.snapshot.failure);
    try std.testing.expectEqualStrings("", b.snapshot.err.slice());
    const c = decode(arena.allocator(), unknown);
    try std.testing.expectEqual(Failure.none, c.snapshot.failure);
    try std.testing.expectEqual(
        Failure.executable_not_found,
        decode(arena.allocator(), missing_cli).snapshot.failure,
    );
    try std.testing.expectEqual(
        Failure.timed_out,
        decode(arena.allocator(), timed_out).snapshot.failure,
    );
    try std.testing.expectEqual(
        Failure.cli_failed,
        decode(arena.allocator(), cli_failed).snapshot.failure,
    );
    try std.testing.expectEqual(
        Failure.invalid_response,
        decode(arena.allocator(), invalid_response).snapshot.failure,
    );
}
