//! Live spend alerts for the subagents of the open session: a running subagent that costs far
//! more than the others gets one toast.
//! reference: src/gui/app_spend_watch.odin (spend_watch_scan) and src/spend/spend.odin:229-243
const std = @import("std");
const subagent_tabs = @import("../pages/chat/subagents/subagent_tabs.zig");
const toasts_file = @import("../layouts/shell/toasts.zig");

/// A subagent costing over this many times the median of the current ones...
pub const OUTLIER_X = 3;
/// ...when there are at least this many.
pub const OUTLIER_MIN = 3;
/// reference: src/i18n/i18n.odin:886 (spend_outlier)
pub const OUTLIER_TEXT = "{s} has cost {s}, over 3× the median of the current subagents ({s})";
/// reference: src/gui/app_spend_watch.odin:13 (SPEND_TOAST_MS)
pub const TOAST_MS = 30_000;
const COSTS_MAX = @as(u32, @intCast(@import("state.zig").SUBAGENTS_MAX));
const FIRED_MAX = 2 * COSTS_MAX;
const TEXT_BYTES_MAX = 256;

pub const Outliers = struct {
    median: f64 = 0,
    count: u32 = 0,
    indices: [COSTS_MAX]u32 = undefined,

    pub fn slice(found: *const Outliers) []const u32 {
        return found.indices[0..found.count];
    }
};

/// The indices of `costs` over `OUTLIER_X` times their median. None under `OUTLIER_MIN` costs
/// or with a median of 0.
pub fn outliers(costs: []const f64) Outliers {
    std.debug.assert(costs.len <= COSTS_MAX);
    var found: Outliers = .{};
    if (costs.len < OUTLIER_MIN) return found;
    var sorted_buffer: [COSTS_MAX]f64 = undefined;
    const sorted = sorted_buffer[0..costs.len];
    @memcpy(sorted, costs);
    std.mem.sort(f64, sorted, {}, std.sort.asc(f64));
    const n = sorted.len;
    found.median = if (n % 2 == 1) sorted[n / 2] else (sorted[n / 2 - 1] + sorted[n / 2]) / 2;
    if (found.median <= 0) return found;
    for (costs, 0..) |cost, i| {
        if (cost > OUTLIER_X * found.median) {
            found.indices[found.count] = @intCast(i);
            found.count += 1;
        }
    }
    return found;
}

/// reference: src/agent/subagent_stats.odin:257 (cost_text)
fn cost_text(buffer: []u8, cost: f64) []const u8 {
    if (cost < 0.005) return "<$0.01";
    return std.mem.print(buffer, "${d:.2}", .{cost}) catch unreachable;
}

/// The subagent's name, else its id (reference: src/gui/app_spend_watch.odin:75-77).
fn subagent_label(tabs: *const subagent_tabs.Tabs, index: u32) []const u8 {
    const identity = &tabs.identities[index];
    if (identity.name_len) |len| if (len > 0) return identity.name[0..len];
    return tabs.session_id(index);
}

pub const SpendWatch = struct {
    /// The subagents that alerted: one alert per run.
    fired: [FIRED_MAX]subagent_tabs.RunId = undefined,
    fired_len: u16 = 0,

    pub fn scan(
        watch: *SpendWatch,
        tabs: *const subagent_tabs.Tabs,
        toasts: *toasts_file.Toasts,
        now_ms: u64,
    ) void {
        var costs: [COSTS_MAX]f64 = undefined;
        var who: [COSTS_MAX]u32 = undefined;
        var count: u32 = 0;
        for (0..tabs.count) |i| {
            if (tabs.states[i] != .running) continue;
            const meta = &tabs.meta[i];
            // A partial total cannot establish a comparable outlier.
            if (meta.cost_kind == .unknown or meta.cost <= 0) continue;
            if (count >= COSTS_MAX) break;
            costs[count] = meta.cost;
            who[count] = @intCast(i);
            count += 1;
        }
        const found = outliers(costs[0..count]);
        for (found.slice()) |k| {
            const index = who[k];
            const id = tabs.session_id(index);
            if (watch.fired_once(id)) continue;
            var cost_buffer: [32]u8 = undefined;
            var median_buffer: [32]u8 = undefined;
            var text_buffer: [TEXT_BYTES_MAX]u8 = undefined;
            const text = std.mem.print(&text_buffer, OUTLIER_TEXT, .{
                subagent_label(tabs, index),
                cost_text(&cost_buffer, costs[k]),
                cost_text(&median_buffer, found.median),
            }) catch continue;
            toasts.push(.info, text, now_ms +| TOAST_MS);
        }
    }

    /// True when `id` alerted before; else records it.
    fn fired_once(watch: *SpendWatch, id: []const u8) bool {
        for (watch.fired[0..watch.fired_len]) |*fired| {
            if (std.mem.eql(u8, fired.get(), id)) return true;
        }
        if (watch.fired_len == FIRED_MAX) {
            @memmove(watch.fired[0 .. FIRED_MAX - 1], watch.fired[1..]);
            watch.fired_len -= 1;
        }
        watch.fired[watch.fired_len] = subagent_tabs.RunId.from(id) catch return true;
        watch.fired_len += 1;
        return false;
    }
};

// reference: src/spend/spend_test.odin:191-202 (test_outliers)
test "spend watch: outliers" {
    const found = outliers(&.{ 1, 2, 1.5, 9 });
    try std.testing.expectEqual(1, found.count);
    try std.testing.expectEqual(3, found.indices[0]);
    try std.testing.expectEqual(1.75, found.median);
    // too few to say
    try std.testing.expectEqual(0, outliers(&.{ 1, 10 }).count);
    // a median of 0: not known
    try std.testing.expectEqual(0, outliers(&.{ 0, 0, 0, 5 }).count);
}

// reference: src/gui/app_spend_watch.odin:64-71 (a running subagent over 3× the median: one
// toast per run with its name, its cost and the median, src/agent/subagent_stats.odin:257)
test "spend watch: a costly running subagent alerts once" {
    var tabs: subagent_tabs.Tabs = .init(std.testing.allocator);
    defer tabs.deinit();
    const costs = [_]f64{ 1, 2, 1.5, 9 };
    const ids = [_][]const u8{ "w_a", "w_b", "w_c", "w_d" };
    for (ids, costs) |id, cost| {
        try tabs.update(.{
            .session = id,
            .state = "running",
            .usage = .{ .cost = cost },
            .name = if (cost == 9) "Costly" else "",
        });
    }
    var toasts: toasts_file.Toasts = .{};
    var watch: SpendWatch = .{};
    watch.scan(&tabs, &toasts, 1000);
    try std.testing.expectEqual(1, toasts.count);
    const text = "Costly has cost $9.00, over 3× the median of the current subagents ($1.75)";
    try std.testing.expectEqualStrings(text, toasts.list[0].text());
    try std.testing.expectEqual(.info, toasts.list[0].kind);
    watch.scan(&tabs, &toasts, 2000);
    try std.testing.expectEqual(1, toasts.count);
}
