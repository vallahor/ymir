//! Refresh state and presentation shared by the window and terminal.
const ProviderUsage = @This();
const std = @import("std");
const client = @import("ymir_client");
const wire = client.provider_usage;

const FRESH_MS = 30_000;
const REQUEST_MS_MAX = 3_000;
const RETRY_MS_MIN = 1_000;
const RETRY_MS_MAX = 300_000;
const TICK_MS = 1_000;
pub const TEXT_BYTES_MAX = 96;
pub const WEBSITE_LABEL = "View usage in ChatGPT";
pub const WEBSITE_NOTE = "This sign-in shows plan usage in your browser.";
const CHATGPT_USAGE_URL = "https://chatgpt.com/settings/usage";

source: Source = .quota,
open_website: bool = false,
snapshot: ?wire.Snapshot = null,
enabled: bool = false,
shown: bool = false,
was_shown: bool = false,
due: bool = true,
accept_reply: bool = false,
deadline_ms: ?i64 = null,
next_ms: i64 = 0,
open_ms: i64 = 0,
fresh_until_ms: i64 = 0,
retry_ms: u32 = RETRY_MS_MIN,
now_ms: i64 = 0,

pub const Source = enum {
    quota,
    chatgpt_website,
    chatgpt_unusable,

    pub fn from_model(model: []const u8, usable: bool) Source {
        const provider, const name = std.mem.cutScalar(u8, model, '/') orelse return .quota;
        if (name.len == 0) return .quota;
        const Provider = enum { @"openai-chatgpt" };
        return switch (std.meta.stringToEnum(Provider, provider) orelse return .quota) {
            .@"openai-chatgpt" => if (usable) .chatgpt_website else .chatgpt_unusable,
        };
    }
};

pub fn select(usage: *ProviderUsage, source: Source) void {
    if (usage.source != source) usage.shown = false;
    usage.source = source;
    usage.source_changed();
}

pub fn available(usage: *const ProviderUsage) bool {
    return switch (usage.source) {
        .quota => usage.enabled,
        .chatgpt_website => true,
        .chatgpt_unusable => false,
    };
}

pub fn website(usage: *const ProviderUsage) ?[:0]const u8 {
    return switch (usage.source) {
        .quota, .chatgpt_unusable => null,
        .chatgpt_website => CHATGPT_USAGE_URL,
    };
}

pub fn take_web_url(usage: *ProviderUsage) ?[:0]const u8 {
    if (!usage.open_website) return null;
    usage.open_website = false;
    return usage.website();
}

pub const Clock = struct {
    elapsed_ms: i64,
    unix_ms: i64,

    pub fn read(io: std.Io) Clock {
        return .{
            .elapsed_ms = std.Io.Clock.awake.now(io).toMilliseconds(),
            .unix_ms = std.Io.Clock.real.now(io).toMilliseconds(),
        };
    }
};

/// Do not cancel the slot here: an old source can still have a request on the link.
pub fn source_changed(usage: *ProviderUsage) void {
    usage.snapshot = null;
    usage.open_website = false;
    usage.accept_reply = false;
    usage.due = true;
    usage.retry_ms = RETRY_MS_MIN;
    usage.next_ms = usage.open_ms;
}

pub fn connected(usage: *ProviderUsage, enabled: bool) void {
    usage.source_changed();
    usage.enabled = enabled;
    usage.deadline_ms = null;
    usage.next_ms = 0;
    usage.open_ms = 0;
    if (!enabled) {
        usage.shown = false;
        usage.was_shown = false;
    }
}

/// Called off the draw pass after the host events have been applied. An old reply cannot
/// publish if a later notification changed the active source, even in the same read pass.
pub fn advance(
    usage: *ProviderUsage,
    request: *wire.Request,
    clock: Clock,
    active: bool,
) Advance {
    const now = clock.elapsed_ms;
    var changed = @divFloor(usage.now_ms, TICK_MS) != @divFloor(clock.unix_ms, TICK_MS) and
        usage.shown;
    usage.now_ms = clock.unix_ms;
    if (!usage.enabled or !active) return .{ .changed = changed };
    if (request.take()) |reply| {
        usage.deadline_ms = null;
        if (usage.accept_reply) {
            usage.publish(reply, now);
            changed = true;
        }
    }
    if (usage.deadline_ms) |deadline| {
        if (now >= deadline) {
            request.* = .{};
            usage.deadline_ms = null;
            if (usage.accept_reply) {
                usage.publish(.failed, now);
                changed = true;
            }
        }
    }
    // Direct ChatGPT grants are not compatible with the quota endpoint. Drain an old slot,
    // but do not start a new read for this selection, even when the website card is open.
    if (usage.source != .quota) return .{};
    if (usage.snapshot) |*snapshot| {
        if (snapshot.state == .fresh and now >= usage.fresh_until_ms) {
            snapshot.state = .stale;
            changed = true;
        }
    }
    if (usage.shown and !usage.was_shown) {
        usage.due = true;
        usage.next_ms = @min(usage.next_ms, usage.open_ms);
    }
    usage.was_shown = usage.shown;
    const start = usage.enabled and usage.deadline_ms == null and now >= usage.next_ms and
        (usage.due or usage.shown);
    return .{ .changed = changed, .start = start };
}

pub const Advance = struct { changed: bool = false, start: bool = false };

pub fn sent(usage: *ProviderUsage, clock: Clock) void {
    usage.due = false;
    usage.accept_reply = true;
    usage.deadline_ms = clock.elapsed_ms + REQUEST_MS_MAX;
    usage.open_ms = clock.elapsed_ms + RETRY_MS_MIN;
}

fn publish(usage: *ProviderUsage, reply: wire.Outcome, now: i64) void {
    switch (reply) {
        .refused => usage.connected(false),
        .failed => usage.keep_stale(now),
        .snapshot => |snapshot| {
            // An unavailable reply is authoritative. Do not show a prior account.
            usage.snapshot = snapshot;
            switch (snapshot.state) {
                .fresh => {
                    usage.fresh_until_ms = now + FRESH_MS;
                    usage.next_ms = usage.fresh_until_ms;
                    usage.retry_ms = RETRY_MS_MIN;
                },
                .stale, .unavailable => usage.defer_retry(now),
            }
        },
    }
}

fn keep_stale(usage: *ProviderUsage, now: i64) void {
    if (usage.snapshot) |*previous| {
        if (previous.state == .fresh) previous.state = .stale;
    }
    usage.defer_retry(now);
}

fn defer_retry(usage: *ProviderUsage, now: i64) void {
    usage.next_ms = now + usage.retry_ms;
    usage.open_ms = usage.next_ms;
    usage.retry_ms = @min(usage.retry_ms * 2, RETRY_MS_MAX);
}

pub const UpdateError = client.client.Error;

pub fn update(
    usage: *ProviderUsage,
    link: *client.Client,
    session: ?[]const u8,
    clock: Clock,
) UpdateError!bool {
    const active = session orelse return false;
    const work = usage.advance(&link.provider_usage, clock, true);
    if (!work.start) return work.changed;
    link.begin_provider_usage(active) catch |err| switch (err) {
        error.Closed, error.NotConnected, error.Canceled => return err,
        else => {
            usage.due = false;
            usage.publish(.failed, clock.elapsed_ms);
            return true;
        },
    };
    usage.sent(clock);
    return work.changed;
}

pub fn wait_ms(usage: *const ProviderUsage, clock: Clock) ?u32 {
    if (!usage.enabled) return null;
    const no_deadline = std.math.maxInt(i64);
    const quota = usage.source == .quota;
    const pull_at = if (quota and (usage.due or usage.shown)) usage.next_ms else no_deadline;
    var next = usage.deadline_ms orelse pull_at;
    if (quota and usage.shown) next = @min(next, clock.elapsed_ms + TICK_MS);
    if (usage.snapshot) |snapshot| {
        if (snapshot.state == .fresh) next = @min(next, usage.fresh_until_ms);
    }
    if (next == std.math.maxInt(i64)) return null;
    return @intCast(@min(RETRY_MS_MAX, @max(0, next -| clock.elapsed_ms)));
}

pub const Line = struct {
    label: []const u8,
    value: []const u8,
    meter: ?Meter = null,
};

pub const Meter = struct {
    fraction: f32,
    tick: ?f32,
    tone: Tone,
};

pub const Tone = enum { quiet, warning, danger };
pub const Pace = enum { ahead, on_pace, under };

fn reset_in(quota: wire.Quota, now: i64) ?i64 {
    return @max(0, (quota.reset orelse return null) -| now);
}

fn elapsed(quota: wire.Quota, now: i64) ?f64 {
    const remaining = reset_in(quota, now) orelse return null;
    const period = quota.period orelse return null;
    if (remaining == 0) return null;
    const passed: f64 = @floatFromInt(period - @min(remaining, period));
    return passed / @as(f64, @floatFromInt(period));
}

fn pace_of(fraction: f64, tick: f64) Pace {
    if (fraction > tick + 0.05) return .ahead;
    if (fraction < tick - 0.05) return .under;
    return .on_pace;
}

fn balance_text(buffer: *[TEXT_BYTES_MAX]u8, balance: *const wire.Balance) []const u8 {
    const unit = balance.unit.slice();
    const amount = balance.amount;
    if (amount >= 1e12) return std.mem.print(buffer, "{e:.2} {s}", .{ amount, unit }) catch
        unreachable;
    if (std.mem.eql(u8, unit, "USD")) return std.mem.print(buffer, "${d:.2}", .{amount}) catch
        unreachable;
    return std.mem.print(buffer, "{d:.2} {s}", .{ amount, unit }) catch unreachable;
}

pub fn compact(usage: *const ProviderUsage, row: *const wire.Row, buf: *[TEXT_BYTES_MAX]u8) Line {
    return switch (row.data) {
        .quota => |quota| .{
            .label = row.label.slice(),
            .value = percent_text(buf, quota.fraction, false),
            .meter = .{
                .fraction = @floatCast(quota.fraction),
                .tick = if (elapsed(quota, usage.now_ms)) |share| @floatCast(share) else null,
                .tone = if (quota.fraction >= 0.9) .danger else if (quota.fraction >= 0.7)
                    .warning
                else
                    .quiet,
            },
        },
        .balance => |*balance| .{ .label = "", .value = balance_text(buf, balance) },
    };
}

pub fn title(usage: *const ProviderUsage, buf: *[TEXT_BYTES_MAX]u8) []const u8 {
    if (usage.source == .chatgpt_website) return "ChatGPT usage";
    const snapshot = &(usage.snapshot orelse return "Provider usage");
    const provider = snapshot.provider.slice();
    const names = std.StaticStringMap([]const u8).initComptime(.{
        .{ "anthropic", "Claude" },       .{ "antigravity", "Antigravity" },
        .{ "claude-code", "Claude" },     .{ "claude-subscription", "Claude" },
        .{ "openai-chatgpt", "ChatGPT" }, .{ "openrouter", "OpenRouter" },
        .{ "deepseek", "DeepSeek" },      .{ "moonshot", "Moonshot" },
    });
    if (provider.len == 0) return "Provider usage";
    const name = names.get(provider) orelse provider;
    return std.mem.print(buf, "{s} usage", .{name}) catch unreachable;
}

pub fn notice(usage: *const ProviderUsage) ?[]const u8 {
    if (usage.source == .chatgpt_website) return WEBSITE_NOTE;
    const snapshot = usage.snapshot orelse return "Usage unavailable";
    return switch (snapshot.state) {
        .unavailable => "Usage unavailable",
        .stale => "Stale usage",
        .fresh => if (snapshot.count == 0) "No usage rows" else null,
    };
}

pub fn age(usage: *const ProviderUsage, buf: *[TEXT_BYTES_MAX]u8) ?[]const u8 {
    const snapshot = usage.snapshot orelse return null;
    const updated = snapshot.updated_at_ms orelse return null;
    const ms = @max(0, usage.now_ms -| updated);
    var duration: [TEXT_BYTES_MAX]u8 = undefined;
    return std.mem.print(buf, "updated {s} ago", .{duration_text(&duration, ms)}) catch
        unreachable;
}

pub fn row_title(row: *const wire.Row) []const u8 {
    return switch (row.name) {
        .@"5h" => "5-hour limit",
        .wk => "Weekly limit",
        .monthly => "Monthly limit",
        .credits => "Credits left",
        .other => row.label.slice(),
    };
}

pub fn detail(row: *const wire.Row, buf: *[TEXT_BYTES_MAX]u8) []const u8 {
    return switch (row.data) {
        .quota => |quota| percent_text(buf, quota.fraction, true),
        .balance => |*balance| balance_text(buf, balance),
    };
}

pub fn pace_of_row(usage: *const ProviderUsage, row: *const wire.Row) ?Pace {
    if (row.data != .quota) return null;
    const quota = row.data.quota;
    const tick = elapsed(quota, usage.now_ms) orelse return null;
    return pace_of(quota.fraction, tick);
}

pub fn pace_text(value: Pace) []const u8 {
    return switch (value) {
        .ahead => "Ahead of pace",
        .on_pace => "On pace",
        .under => "Under pace",
    };
}

pub fn pace(usage: *const ProviderUsage, row: *const wire.Row) ?[]const u8 {
    return pace_text(usage.pace_of_row(row) orelse return null);
}

pub fn reset(
    usage: *const ProviderUsage,
    row: *const wire.Row,
    buf: *[TEXT_BYTES_MAX]u8,
) ?[]const u8 {
    if (row.data != .quota) return null;
    const ms = reset_in(row.data.quota, usage.now_ms) orelse return null;
    if (ms == 0) return "resets in 0 s";
    var duration: [TEXT_BYTES_MAX]u8 = undefined;
    return std.mem.print(buf, "resets in {s}", .{duration_text(&duration, ms)}) catch unreachable;
}

fn percent_text(buf: *[TEXT_BYTES_MAX]u8, fraction: f64, used: bool) []const u8 {
    const percent: u8 = @intFromFloat(@round(fraction * 100));
    return std.mem.print(buf, "{d}%{s}", .{ percent, if (used) " used" else "" }) catch
        unreachable;
}

fn duration_text(buf: *[TEXT_BYTES_MAX]u8, ms: i64) []const u8 {
    const seconds = @divFloor(ms, std.time.ms_per_s);
    const minutes = @divFloor(seconds, 60);
    const hours = @divFloor(minutes, 60);
    if (hours >= 24) return std.mem.print(buf, "{d}d {d}h", .{
        @divFloor(hours, 24), @mod(hours, 24),
    }) catch unreachable;
    if (hours > 0) return std.mem.print(buf, "{d}h {d}m", .{ hours, @mod(minutes, 60) }) catch
        unreachable;
    if (minutes > 0) return std.mem.print(buf, "{d}m", .{minutes}) catch unreachable;
    return std.mem.print(buf, "{d} s", .{seconds}) catch unreachable;
}

// no reference test: Zig GUI ProviderUsage title formats Antigravity alongside Claude Code
test "ProviderUsage: title formats antigravity and claude-code providers" {
    var usage: ProviderUsage = .{};
    var snap: wire.Snapshot = .{ .state = .fresh };
    @memcpy(snap.provider.bytes[0.."antigravity".len], "antigravity");
    snap.provider.len = "antigravity".len;
    usage.snapshot = snap;
    var buf: [TEXT_BYTES_MAX]u8 = undefined;
    try std.testing.expectEqualStrings("Antigravity usage", usage.title(&buf));

    @memcpy(snap.provider.bytes[0.."claude-code".len], "claude-code");
    snap.provider.len = "claude-code".len;
    usage.snapshot = snap;
    try std.testing.expectEqualStrings("Claude usage", usage.title(&buf));
}
