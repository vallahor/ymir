//! Refresh state and presentation shared by the window and terminal.
const ProviderUsage = @This();
const std = @import("std");
const client_file = @import("client.zig");
const wire = @import("provider_usage.zig");

const FRESH_MS = 30_000;
/// Strictly longer than the server's 10 s read deadline so a slow server read still lands.
const REQUEST_MS_MAX = 15_000;
const RETRY_MS_MIN = 1_000;
const RETRY_MS_MAX = 300_000;
const TICK_MS = 1_000;
pub const TEXT_BYTES_MAX = 96;
pub const WEBSITE_LABEL = "View usage in ChatGPT";
pub const WEBSITE_NOTE = "This sign-in shows plan usage in your browser.";
const CHATGPT_USAGE_URL = "https://chatgpt.com/settings/usage";

source: Source = .quota,
model_group: ModelGroup = .any,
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
/// The hours left at the rate so far, for a spend alert the app has not shown yet.
burn_alert: ?f64 = null,
/// The resets of the windows that alerted: one alert per window period.
burn_fired: [BURN_FIRED_MAX]i64 = undefined,
burn_fired_len: u8 = 0,

/// A window this long or longer is weekly.
const WEEK_MS: i64 = 7 * 24 * 60 * 60_000;
const BURN_FIRED_MAX = 8;
pub const BURN_TEXT = "at this rate the weekly limit runs out in {d:.0}h, before it resets";
pub const SPEND_TOAST_MS = 30_000;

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

pub const ModelGroup = enum {
    any,
    gemini,
    claude_gpt,

    pub fn from_model(model: []const u8) ModelGroup {
        const provider, const name = std.mem.cutScalar(u8, model, '/') orelse return .any;
        _ = provider;
        if (std.ascii.startsWithIgnoreCase(name, "gemini")) return .gemini;
        if (std.ascii.startsWithIgnoreCase(name, "claude") or
            std.ascii.startsWithIgnoreCase(name, "gpt")) return .claude_gpt;
        return .any;
    }
};

pub fn set_model(usage: *ProviderUsage, model: []const u8) void {
    usage.model_group = ModelGroup.from_model(model);
}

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
            usage.due = true;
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
        // Keep the last windows stale and retry later instead of turning usage off for
        // the whole connection.
        .refused, .failed => usage.keep_stale(now, null),
        .snapshot => |snapshot| {
            if (snapshot.state == .unavailable and keep_same_provider(usage, &snapshot)) {
                usage.keep_stale(now, snapshot.retry_in_ms);
                return;
            }
            // An unavailable reply with no provider or another provider is authoritative.
            usage.snapshot = snapshot;
            if (snapshot.state == .fresh) usage.watch_burn(&snapshot);
            switch (snapshot.state) {
                .fresh => {
                    usage.fresh_until_ms = now + FRESH_MS;
                    usage.next_ms = usage.fresh_until_ms;
                    usage.retry_ms = RETRY_MS_MIN;
                },
                .stale, .unavailable => usage.defer_retry(now, snapshot.retry_in_ms),
            }
        },
    }
}

fn keep_same_provider(usage: *const ProviderUsage, next: *const wire.Snapshot) bool {
    switch (next.failure) {
        .no_login, .login_expired, .executable_not_found => return false,
        .none, .limited, .refused, .no_answer, .timed_out, .cli_failed, .invalid_response => {},
    }
    const previous = &(usage.snapshot orelse return false);
    if (previous.count == 0 or next.provider.len == 0) return false;
    return std.mem.eql(u8, previous.provider.slice(), next.provider.slice());
}

/// Hours until a window at `percent` since its start runs out at the rate so far. Null: it
/// will not before `resets_at_ms`, or it is too early to say (under 5 % or an hour in).
pub fn burn_hours(percent: f64, resets_at_ms: i64, period_ms: i64, now_ms: i64) ?f64 {
    const start = resets_at_ms - period_ms;
    const elapsed_ms = now_ms - start;
    if (percent < 5 or percent >= 100 or elapsed_ms < 3_600_000 or now_ms >= resets_at_ms) {
        return null;
    }
    // The milliseconds to 100 % at this rate.
    const left = (100 - percent) * @as(f64, @floatFromInt(elapsed_ms)) / percent;
    if (now_ms + @as(i64, @intFromFloat(left)) >= resets_at_ms) return null;
    return left / 3_600_000;
}

/// A weekly window whose rate so far runs it out before it resets raises one alert.
fn watch_burn(usage: *ProviderUsage, snapshot: *const wire.Snapshot) void {
    for (snapshot.rows()) |row| {
        const quota = switch (row.data) {
            .quota => |quota| quota,
            .balance => continue,
        };
        const resets_at = quota.reset orelse continue;
        const period = quota.period orelse continue;
        if (period < WEEK_MS) continue;
        const percent = quota.fraction * 100;
        const hours = burn_hours(percent, resets_at, period, usage.now_ms) orelse continue;
        const fired = usage.burn_fired[0..usage.burn_fired_len];
        if (std.mem.findScalar(i64, fired, resets_at) != null) continue;
        if (usage.burn_fired_len == BURN_FIRED_MAX) {
            @memmove(usage.burn_fired[0 .. BURN_FIRED_MAX - 1], usage.burn_fired[1..]);
            usage.burn_fired_len -= 1;
        }
        usage.burn_fired[usage.burn_fired_len] = resets_at;
        usage.burn_fired_len += 1;
        usage.burn_alert = hours;
    }
}

/// The spend alert that a read raised, once.
pub fn take_burn_alert(usage: *ProviderUsage) ?f64 {
    const hours = usage.burn_alert orelse return null;
    usage.burn_alert = null;
    return hours;
}

fn keep_stale(usage: *ProviderUsage, now: i64, hint_ms: ?u32) void {
    if (usage.snapshot) |*previous| {
        if (previous.state == .fresh) previous.state = .stale;
    }
    usage.defer_retry(now, hint_ms);
}

fn defer_retry(usage: *ProviderUsage, now: i64, hint_ms: ?u32) void {
    const delay_ms: i64 = if (hint_ms) |wait|
        @max(RETRY_MS_MIN, @min(wait, wire.RETRY_IN_MS_MAX))
    else
        usage.retry_ms;
    usage.due = true;
    usage.next_ms = now + delay_ms;
    usage.open_ms = usage.next_ms;
    usage.retry_ms = @min(usage.retry_ms * 2, RETRY_MS_MAX);
}

pub const UpdateError = client_file.Error;

pub fn update(
    usage: *ProviderUsage,
    link: *client_file.Client,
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

pub const CompactEntry = struct {
    row_index: u8,
    label_override: ?[]const u8 = null,
};

pub const CompactSelection = struct {
    storage: [8]CompactEntry = undefined,
    count: u8 = 0,

    pub fn items(selection: *const CompactSelection) []const CompactEntry {
        return selection.storage[0..selection.count];
    }

    fn append(selection: *CompactSelection, entry: CompactEntry) void {
        if (selection.count >= selection.storage.len) return;
        selection.storage[selection.count] = entry;
        selection.count += 1;
    }
};

fn is_five_hour(row: *const wire.Row) bool {
    if (row.name == .@"5h") return true;
    const label = row.label.slice();
    if (std.mem.endsWith(u8, label, " 5h")) return true;
    return switch (row.data) {
        .quota => |quota| quota.period == 5 * std.time.ms_per_hour,
        .balance => false,
    };
}

fn is_weekly(row: *const wire.Row) bool {
    if (row.name == .wk) return true;
    const label = row.label.slice();
    if (std.mem.endsWith(u8, label, " weekly") or std.mem.endsWith(u8, label, " wk")) return true;
    return switch (row.data) {
        .quota => |quota| if (quota.period) |period| period >= WEEK_MS else false,
        .balance => false,
    };
}

fn matches_group(row: *const wire.Row, group: ModelGroup) bool {
    const label = row.label.slice();
    return switch (group) {
        .gemini => std.ascii.startsWithIgnoreCase(label, "gemini"),
        .claude_gpt => std.ascii.startsWithIgnoreCase(label, "claude") or
            std.ascii.startsWithIgnoreCase(label, "gpt"),
        .any => true,
    };
}

/// Picks the compact status-row meters: 5h and weekly for the active model group, or all balance
/// rows. The popover still shows every row from the snapshot.
pub fn compact_selection(usage: *const ProviderUsage) CompactSelection {
    var out: CompactSelection = .{};
    const snapshot = &(usage.snapshot orelse return out);
    const rows = snapshot.rows();
    if (rows.len == 0) return out;
    var has_quota = false;
    for (rows) |*row| {
        if (row.data == .quota) {
            has_quota = true;
            break;
        }
    }
    if (!has_quota) {
        for (0..rows.len) |i| out.append(.{ .row_index = @intCast(i) });
        return out;
    }
    // Prefer explicit `5h` and `wk` rows first.
    var five_h: ?u8 = null;
    var weekly: ?u8 = null;
    for (rows, 0..) |*row, i| {
        if (row.data != .quota) continue;
        if (row.name == .@"5h" and five_h == null) five_h = @intCast(i);
        if (row.name == .wk and weekly == null) weekly = @intCast(i);
    }
    if (five_h != null or weekly != null) {
        if (five_h) |idx| out.append(.{ .row_index = idx, .label_override = "5h" });
        if (weekly) |idx| out.append(.{ .row_index = idx, .label_override = "wk" });
        return out;
    }
    // Grouped quota rows (such as Antigravity): pick the active model group's 5h and weekly rows.
    for (rows, 0..) |*row, i| {
        if (row.data != .quota or !matches_group(row, usage.model_group)) continue;
        if (is_five_hour(row) and five_h == null) five_h = @intCast(i);
        if (is_weekly(row) and weekly == null) weekly = @intCast(i);
    }
    if (five_h == null and weekly == null and usage.model_group != .any) {
        for (rows, 0..) |*row, i| {
            if (row.data != .quota) continue;
            if (is_five_hour(row) and five_h == null) five_h = @intCast(i);
            if (is_weekly(row) and weekly == null) weekly = @intCast(i);
        }
    }
    if (five_h != null or weekly != null) {
        if (five_h) |idx| out.append(.{ .row_index = idx, .label_override = "5h" });
        if (weekly) |idx| out.append(.{ .row_index = idx, .label_override = "wk" });
        return out;
    }
    for (rows, 0..) |_, i| {
        out.append(.{ .row_index = @intCast(i) });
        if (out.count == 2) break;
    }
    return out;
}

pub fn compact(usage: *const ProviderUsage, row: *const wire.Row, buf: *[TEXT_BYTES_MAX]u8) Line {
    return usage.compact_labeled(row, null, buf);
}

pub fn compact_labeled(
    usage: *const ProviderUsage,
    row: *const wire.Row,
    label_override: ?[]const u8,
    buf: *[TEXT_BYTES_MAX]u8,
) Line {
    return switch (row.data) {
        .quota => |quota| .{
            .label = label_override orelse row.label.slice(),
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

const ProviderKind = enum {
    claude,
    antigravity,
    other,

    fn from_name(provider: []const u8) ProviderKind {
        const map = std.StaticStringMap(ProviderKind).initComptime(.{
            .{ "anthropic", .claude },
            .{ "claude-code", .claude },
            .{ "claude-subscription", .claude },
            .{ "antigravity", .antigravity },
        });
        return map.get(provider) orelse .other;
    }
};

pub fn failure_label(usage: *const ProviderUsage) ?[]const u8 {
    if (usage.source != .quota) return null;
    const snapshot = &(usage.snapshot orelse return null);
    if (snapshot.state != .unavailable or snapshot.count != 0) return null;
    return switch (snapshot.failure) {
        .none => null,
        .limited => "Usage limited",
        .refused => "Usage refused",
        .no_answer => "Usage offline",
        .no_login => "Usage: sign in",
        .login_expired => "Usage: login expired",
        .executable_not_found => "Usage: CLI missing",
        .timed_out => "Usage timed out",
        .cli_failed => "Usage failed",
        .invalid_response => "Usage unreadable",
    };
}

pub fn failure_text(provider: []const u8, failure: wire.Failure) []const u8 {
    return switch (failure) {
        .none => "Usage unavailable",
        .limited => "Usage rate limited",
        .refused => "Usage request refused",
        .no_answer => "Usage endpoint unreachable",
        .no_login => switch (ProviderKind.from_name(provider)) {
            .claude => "Sign in with Claude Code to show plan usage",
            .antigravity => "Antigravity CLI is not signed in; run agy to sign in",
            .other => "Sign in to show plan usage",
        },
        .login_expired => switch (ProviderKind.from_name(provider)) {
            .claude => "Claude Code login expired; open Claude Code to renew",
            .antigravity => "Antigravity sign-in expired; run agy to sign in",
            .other => "Provider login expired; sign in to renew",
        },
        .executable_not_found => switch (ProviderKind.from_name(provider)) {
            .antigravity => "Antigravity CLI (agy) not found",
            .claude, .other => "Usage CLI executable not found",
        },
        .timed_out => "Usage request timed out",
        .cli_failed => switch (ProviderKind.from_name(provider)) {
            .antigravity => "Antigravity usage command failed",
            .claude, .other => "Usage command failed",
        },
        .invalid_response => "Usage response could not be parsed",
    };
}

pub fn notice(usage: *const ProviderUsage, buf: *[TEXT_BYTES_MAX]u8) ?[]const u8 {
    if (usage.source == .chatgpt_website) return WEBSITE_NOTE;
    const snapshot = &(usage.snapshot orelse return "Usage unavailable");
    return switch (snapshot.state) {
        .unavailable => switch (snapshot.failure) {
            .limited => if (snapshot.err.len > 0)
                std.mem.print(buf, "Usage rate limited ({s})", .{snapshot.err.slice()}) catch
                    "Usage rate limited"
            else
                "Usage rate limited",
            .refused => if (snapshot.err.len > 0)
                std.mem.print(buf, "Usage refused ({s})", .{snapshot.err.slice()}) catch
                    "Usage request refused"
            else
                "Usage request refused",
            else => failure_text(snapshot.provider.slice(), snapshot.failure),
        },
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

test "ProviderUsage: burn_hours" {
    const hour: i64 = 3_600_000;
    const week: i64 = 7 * 24 * 60 * 60_000;
    const start: i64 = 1793790000000;
    // 50 % in 24 h: 100 % in 24 more, long before the reset (6 days on)
    const hours = burn_hours(50, start + 7 * 24 * hour, week, start + 24 * hour) orelse
        return error.TestUnexpectedResult;
    try std.testing.expect(@abs(hours - 24) < 1e-9);
    const resets_at = start + 7 * 24 * hour;
    // 10 % in 3 days: the week ends first
    try std.testing.expectEqual(null, burn_hours(10, resets_at, week, start + 72 * hour));
    // too early to say
    try std.testing.expectEqual(null, burn_hours(3, resets_at, week, start + 2 * hour));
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

fn deliver_reply(
    usage: *ProviderUsage,
    request: *wire.Request,
    id: i64,
    clock: Clock,
    reply: []const u8,
) !Advance {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expect(request.receive(id, arena.allocator(), reply));
    return usage.advance(request, clock, true);
}

test "ProviderUsage: refused once keeps usage enabled and retries until ok" {
    const refused =
        \\{"jsonrpc":"2.0","id":2,"error":{"code":-32000,"message":"no such session",
        \\"data":{"kind":"not_found"}}}
    ;
    const ok =
        \\{"jsonrpc":"2.0","id":3,"result":{"value":{"version":1,"state":"fresh",
        \\"provider":"claude-subscription","updated_at_ms":1795435200000,"windows":[
        \\{"kind":"quota","label":"5h","used_fraction":0.25},
        \\{"kind":"quota","label":"wk","used_fraction":0.60}]}}}
    ;
    const refused_later =
        \\{"jsonrpc":"2.0","id":4,"error":{"code":-32000,"message":"forbidden",
        \\"data":{"kind":"forbidden"}}}
    ;
    var usage: ProviderUsage = .{};
    var request: wire.Request = .{};
    var clock: Clock = .{ .elapsed_ms = 0, .unix_ms = 1_795_435_200_000 };
    usage.connected(true);
    try std.testing.expect(usage.advance(&request, clock, true).start);
    request.begin(2);
    usage.sent(clock);

    clock.elapsed_ms = 100;
    const after_refused = try deliver_reply(&usage, &request, 2, clock, refused);
    try std.testing.expect(after_refused.changed);
    try std.testing.expect(usage.enabled);
    try std.testing.expect(usage.available());
    try std.testing.expectEqual(@as(?u32, RETRY_MS_MIN), usage.wait_ms(clock));

    clock.elapsed_ms = 100 + RETRY_MS_MIN;
    try std.testing.expect(usage.advance(&request, clock, true).start);
    request.begin(3);
    usage.sent(clock);

    clock.elapsed_ms += 50;
    _ = try deliver_reply(&usage, &request, 3, clock, ok);
    try std.testing.expectEqual(wire.State.fresh, usage.snapshot.?.state);
    try std.testing.expectEqual(@as(u8, 2), usage.snapshot.?.count);

    // A later refusal keeps the last windows stale and schedules another retry.
    clock.elapsed_ms += FRESH_MS;
    try std.testing.expect(usage.advance(&request, clock, true).start);
    request.begin(4);
    usage.sent(clock);
    clock.elapsed_ms += 50;
    _ = try deliver_reply(&usage, &request, 4, clock, refused_later);
    try std.testing.expect(usage.enabled);
    try std.testing.expectEqual(wire.State.stale, usage.snapshot.?.state);
    try std.testing.expectEqual(@as(u8, 2), usage.snapshot.?.count);
    try std.testing.expectEqual(@as(?u32, RETRY_MS_MIN), usage.wait_ms(clock));
}

test "ProviderUsage: 429 hold keeps last windows and retries after hold" {
    const fresh =
        \\{"jsonrpc":"2.0","id":2,"result":{"value":{"version":1,"state":"fresh",
        \\"provider":"claude-code","updated_at_ms":1795435200000,"windows":[
        \\{"kind":"quota","label":"5h","used_fraction":0.25},
        \\{"kind":"quota","label":"wk","used_fraction":0.60}]}}}
    ;
    const stale_hold =
        \\{"jsonrpc":"2.0","id":3,"result":{"value":{"version":1,"state":"stale",
        \\"provider":"claude-code","updated_at_ms":1795435200000,"retry_in_ms":60000,
        \\"windows":[{"kind":"quota","label":"5h","used_fraction":0.25},
        \\{"kind":"quota","label":"wk","used_fraction":0.60}]}}}
    ;
    const same_unavail =
        \\{"jsonrpc":"2.0","id":4,"result":{"value":{"version":1,"state":"unavailable",
        \\"provider":"claude-code","retry_in_ms":60000}}}
    ;
    const no_provider =
        \\{"jsonrpc":"2.0","id":5,"result":{"value":{"version":1,"state":"unavailable"}}}
    ;
    var usage: ProviderUsage = .{};
    var request: wire.Request = .{};
    var clock: Clock = .{ .elapsed_ms = 0, .unix_ms = 1_795_435_200_000 };
    usage.connected(true);
    try std.testing.expect(usage.advance(&request, clock, true).start);
    request.begin(2);
    usage.sent(clock);
    _ = try deliver_reply(&usage, &request, 2, clock, fresh);
    try std.testing.expectEqual(@as(u8, 2), usage.snapshot.?.count);

    clock.elapsed_ms = FRESH_MS;
    try std.testing.expect(usage.advance(&request, clock, true).start);
    request.begin(3);
    usage.sent(clock);
    _ = try deliver_reply(&usage, &request, 3, clock, stale_hold);
    try std.testing.expectEqual(wire.State.stale, usage.snapshot.?.state);
    try std.testing.expectEqual(@as(u8, 2), usage.snapshot.?.count);
    try std.testing.expectEqual(@as(?u32, 60_000), usage.wait_ms(clock));

    // Wait until the hold expires; the next read starts even with the popover closed.
    clock.elapsed_ms += 59_999;
    try std.testing.expect(!usage.advance(&request, clock, true).start);
    clock.elapsed_ms += 1;
    try std.testing.expect(usage.advance(&request, clock, true).start);
    request.begin(4);
    usage.sent(clock);

    // An unavailable reply for the same authorized provider keeps the last windows stale.
    _ = try deliver_reply(&usage, &request, 4, clock, same_unavail);
    try std.testing.expectEqual(wire.State.stale, usage.snapshot.?.state);
    try std.testing.expectEqual(@as(u8, 2), usage.snapshot.?.count);
    clock.elapsed_ms += 60_000;
    try std.testing.expect(usage.advance(&request, clock, true).start);
    request.begin(5);
    usage.sent(clock);

    // An unavailable reply with no provider clears prior windows (authoritative logout/none).
    _ = try deliver_reply(&usage, &request, 5, clock, no_provider);
    try std.testing.expectEqual(wire.State.unavailable, usage.snapshot.?.state);
    try std.testing.expectEqual(@as(u8, 0), usage.snapshot.?.count);
}

test "ProviderUsage: a read slower than 3 s still lands" {
    const ok =
        \\{"jsonrpc":"2.0","id":2,"result":{"value":{"version":1,"state":"fresh",
        \\"provider":"claude-subscription","updated_at_ms":1795435200000,"windows":[
        \\{"kind":"quota","label":"5h","used_fraction":0.30},
        \\{"kind":"quota","label":"wk","used_fraction":0.65}]}}}
    ;
    var usage: ProviderUsage = .{};
    var request: wire.Request = .{};
    var clock: Clock = .{ .elapsed_ms = 0, .unix_ms = 1_795_435_200_000 };
    usage.connected(true);
    try std.testing.expect(usage.advance(&request, clock, true).start);
    request.begin(2);
    usage.sent(clock);

    clock.elapsed_ms = 4_000;
    try std.testing.expect(!usage.advance(&request, clock, true).start);
    try std.testing.expectEqual(@as(?i64, 2), request.id);

    clock.elapsed_ms = 4_500;
    _ = try deliver_reply(&usage, &request, 2, clock, ok);
    try std.testing.expectEqual(wire.State.fresh, usage.snapshot.?.state);
    try std.testing.expectEqual(@as(u8, 2), usage.snapshot.?.count);

    // A hung read past REQUEST_MS_MAX still times out, keeps stale windows, and retries.
    clock.elapsed_ms += FRESH_MS;
    try std.testing.expect(usage.advance(&request, clock, true).start);
    request.begin(3);
    usage.sent(clock);
    clock.elapsed_ms += REQUEST_MS_MAX;
    try std.testing.expect(usage.advance(&request, clock, true).changed);
    try std.testing.expectEqual(@as(?i64, null), request.id);
    try std.testing.expectEqual(wire.State.stale, usage.snapshot.?.state);
    try std.testing.expectEqual(@as(u8, 2), usage.snapshot.?.count);
    clock.elapsed_ms += RETRY_MS_MIN;
    try std.testing.expect(usage.advance(&request, clock, true).start);
}

test "ProviderUsage: distinct Antigravity and Claude failure labels and notices" {
    const Case = struct {
        provider: []const u8,
        failure: wire.Failure,
        label: []const u8,
        note: []const u8,
    };
    const cases = [_]Case{
        .{
            .provider = "antigravity",
            .failure = .executable_not_found,
            .label = "Usage: CLI missing",
            .note = "Antigravity CLI (agy) not found",
        },
        .{
            .provider = "antigravity",
            .failure = .no_login,
            .label = "Usage: sign in",
            .note = "Antigravity CLI is not signed in; run agy to sign in",
        },
        .{
            .provider = "antigravity",
            .failure = .timed_out,
            .label = "Usage timed out",
            .note = "Usage request timed out",
        },
        .{
            .provider = "antigravity",
            .failure = .cli_failed,
            .label = "Usage failed",
            .note = "Antigravity usage command failed",
        },
        .{
            .provider = "antigravity",
            .failure = .invalid_response,
            .label = "Usage unreadable",
            .note = "Usage response could not be parsed",
        },
        .{
            .provider = "antigravity",
            .failure = .no_answer,
            .label = "Usage offline",
            .note = "Usage endpoint unreachable",
        },
        .{
            .provider = "claude-subscription",
            .failure = .no_login,
            .label = "Usage: sign in",
            .note = "Sign in with Claude Code to show plan usage",
        },
        .{
            .provider = "claude-subscription",
            .failure = .login_expired,
            .label = "Usage: login expired",
            .note = "Claude Code login expired; open Claude Code to renew",
        },
    };
    for (cases) |case| {
        var usage: ProviderUsage = .{};
        var snap: wire.Snapshot = .{ .state = .unavailable, .failure = case.failure };
        @memcpy(snap.provider.bytes[0..case.provider.len], case.provider);
        snap.provider.len = @intCast(case.provider.len);
        usage.snapshot = snap;
        try std.testing.expectEqualStrings(case.label, usage.failure_label().?);
        var buf: [TEXT_BYTES_MAX]u8 = undefined;
        try std.testing.expectEqualStrings(case.note, usage.notice(&buf).?);
    }

    // Missing executable replaces stale Antigravity windows rather than masking the error.
    const fresh_agy =
        \\{"jsonrpc":"2.0","id":2,"result":{"value":{"version":1,"state":"fresh",
        \\"provider":"antigravity","updated_at_ms":1797200000000,"windows":[
        \\{"kind":"quota","label":"Gemini Models weekly","used_fraction":0.14,
        \\"period_ms":604800000},
        \\{"kind":"quota","label":"Gemini Models 5h","used_fraction":0.02,"period_ms":18000000}]}}}
    ;
    const missing_agy =
        \\{"jsonrpc":"2.0","id":3,"result":{"value":{"version":1,"state":"unavailable",
        \\"provider":"antigravity","failure":"executable_not_found","retry_in_ms":60000}}}
    ;
    var usage: ProviderUsage = .{};
    var request: wire.Request = .{};
    var clock: Clock = .{ .elapsed_ms = 0, .unix_ms = 1_797_200_000_000 };
    usage.connected(true);
    usage.set_model("antigravity/gemini-4-neon");
    try std.testing.expect(usage.advance(&request, clock, true).start);
    request.begin(2);
    usage.sent(clock);
    _ = try deliver_reply(&usage, &request, 2, clock, fresh_agy);
    try std.testing.expectEqual(wire.State.fresh, usage.snapshot.?.state);
    try std.testing.expectEqual(@as(u8, 2), usage.compact_selection().count);

    clock.elapsed_ms += FRESH_MS;
    try std.testing.expect(usage.advance(&request, clock, true).start);
    request.begin(3);
    usage.sent(clock);
    _ = try deliver_reply(&usage, &request, 3, clock, missing_agy);
    try std.testing.expectEqual(wire.State.unavailable, usage.snapshot.?.state);
    try std.testing.expectEqual(wire.Failure.executable_not_found, usage.snapshot.?.failure);
    try std.testing.expectEqualStrings("Usage: CLI missing", usage.failure_label().?);
}
