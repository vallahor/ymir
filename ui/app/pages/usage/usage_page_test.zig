//! Standalone Usage screen through App.run: header controls, 2-column hero with smooth curved
//! area chart, flat Totals strip, slim Cost-by-type pill bar, Breakdown table, Limits tab,
//! sidebar footer 3-bar icon, Escape/close dismissal, and manual price overrides.
const std = @import("std");
const titan = @import("titan");
const ymir_client = @import("ymir_client");
const application = @import("../../app.zig");
const settings_index = @import("../settings/settings_index.zig");
const UsagePage = @import("UsagePage.zig");
const wire = ymir_client.wire;
const testing = std.testing;
const gpa = testing.allocator;
const WIDE: titan.Metrics = .pixels(.{ .width = 1120, .height = 680 }, 1);
const NARROW: titan.Metrics = .pixels(.{ .width = 360, .height = 420 }, 1);
const NOW_MS: i64 = 1_765_000_000_000;
const DECODE: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always };

const SUMMARY =
    \\{"totals":{"input_tokens":700000,"cache_read_tokens":300000,"cache_write_tokens":50000,
    \\"output_tokens":150000,"reasoning_tokens":20000,"total_tokens":1200000,"model_calls":42,
    \\"sessions_count":3},
    \\"cost":{"total":1.25,"input":0.5,"cache_read":0.1,"cache_write":0.05,"output":0.5,
    \\"other":0.1,"cache_savings":0.9,"provider_reported_usd":0.25,"estimated_usd":1.0},
    \\"daily":[{"day_ymd":"2026-12-01","provider":"prov-a","total_tokens":700000,"cost_usd":0.75},
    \\{"day_ymd":"2026-12-02","provider":"prov-b","total_tokens":500000,"cost_usd":0.5},
    \\{"day_ymd":"2026-12-02","provider":"prov-a","total_tokens":0,"cost_usd":0}],
    \\"rows":[{"key":"m-1","label":"m-1","provider":"prov-a","totals":{"input_tokens":400000,
    \\"cache_read_tokens":200000,"total_tokens":700000,"model_calls":30},"cost":{"total":0.75},
    \\"sessions_count":2},
    \\{"key":"m-3","label":"m-3","provider":"prov-b","totals":{"input_tokens":300000,
    \\"cache_read_tokens":100000,"total_tokens":500000,"model_calls":12},"cost":{"total":0.5},
    \\"sessions_count":1}],
    \\"providers":["prov-a","prov-b"],"unlisted_models":["m-2"],
    \\"limits":[{"provider":"prov-a","state":"ok","windows":[{"kind":"session","label":"5h",
    \\"used_fraction":0.4,"resets_at_ms":1765007200000}]}]}
;

const OVERRIDES =
    \\{"action":"list","overrides":[{"provider":"prov-a","model":"m-1","currency":"USD",
    \\"unit":"per_million","fetched_at":1700,
    \\"snapshot":{"rates":{"input":3,"output":15,"cache_read":0.3}}}]}
;

const Screen = struct {
    app: application.App,
    ctx: *titan.Context,
    renderer: titan.testing.Testing,

    /// The standalone Usage screen open, with one session.
    fn init(s: *Screen, metrics: titan.Metrics) !void {
        s.app = .init(gpa);
        errdefer s.app.deinit();
        s.ctx = try titan.Context.create(gpa, .{});
        errdefer s.ctx.destroy(gpa);
        s.renderer = .init(gpa, WIDE);
        errdefer s.renderer.deinit();
        try s.app.set_sessions(&.{.{ .id = "s_usage", .title = "Draft", .status = .idle }});
        try s.app.set_current("s_usage");
        try s.settle();
        try s.click("side_usage");
        s.renderer.frame_metrics = metrics;
        try s.settle();
        try testing.expect(s.app.usage_page.shown);
        try testing.expect(!s.app.settings_window.shown);
        try testing.expect(s.has("usage_scope"));
    }

    fn deinit(s: *Screen) void {
        s.renderer.deinit();
        s.ctx.destroy(gpa);
        s.app.deinit();
    }

    fn settle(s: *Screen) !void {
        _ = try s.renderer.settle(s.ctx, &s.app);
    }

    fn click(s: *Screen, tag: []const u8) !void {
        try s.renderer.click_tag(s.ctx, tag);
        try s.settle();
    }

    /// Scrolls the body to `tag` if it sits inside `usage_scroll`, then clicks it.
    fn press(s: *Screen, tag: []const u8) !void {
        const header = try s.rect("usage_header");
        const box = try s.rect(tag);
        if (box.y >= header.y + header.height) try s.scroll_to(tag);
        try s.click(tag);
    }

    /// Opens the select `tag` and picks its item `index` with the keys.
    fn pick(s: *Screen, tag: []const u8, index: u32) !void {
        try s.press(tag);
        try s.renderer.press_key(.home, .{});
        for (0..index) |_| try s.renderer.press_key(.down, .{});
        try s.renderer.press_key(.enter, .{});
        try s.settle();
    }

    fn has(s: *const Screen, tag: []const u8) bool {
        return s.ctx.find_tag(tag) != null;
    }

    fn shows(s: *Screen, text: []const u8) bool {
        return std.mem.find(u8, s.renderer.recorded(), text) != null;
    }

    fn rect(s: *const Screen, tag: []const u8) !titan.metrics.Rect {
        const id = s.ctx.find_tag(tag) orelse return error.TagNotFound;
        return s.ctx.box_of(id) orelse error.TagNotFound;
    }

    /// Scrolls `usage_scroll` until `tag` lies inside its viewport.
    fn scroll_to(s: *Screen, tag: []const u8) !void {
        const margin: f32 = 2;
        for (0..200) |_| {
            const rows = try s.rect("usage_scroll");
            const box = try s.rect(tag);
            const top_ok = box.y >= rows.y + margin;
            const tall = box.height >= rows.height - 2 * margin;
            const bot_ok = tall or box.y + box.height <= rows.y + rows.height - margin;
            if (top_ok and bot_ok) return;
            if (top_ok and box.y < rows.y + rows.height / 2) return;
            const delta: f32 = if (!top_ok) -3 else 3;
            try s.renderer.push(.{ .wheel = .{
                .position = rows.center(),
                .delta = .{ .x = 0, .y = delta },
            } });
            try s.settle();
        }
        return error.TagNotFound;
    }

    fn load(s: *Screen, json: []const u8) !void {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        var owned = true;
        errdefer if (owned) arena.deinit();
        const summary = try std.json.parseFromSliceLeaky(
            wire.XUsageSummaryResult,
            arena.allocator(),
            json,
            DECODE,
        );
        s.app.usage_page.set_summary(arena, summary, NOW_MS);
        owned = false;
        try s.settle();
    }

    fn load_overrides(s: *Screen) !void {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        var owned = true;
        errdefer if (owned) arena.deinit();
        const result = try std.json.parseFromSliceLeaky(
            wire.XUsagePriceOverrideResult,
            arena.allocator(),
            OVERRIDES,
            DECODE,
        );
        s.app.usage_page.set_overrides(arena, result.overrides);
        owned = false;
        try s.settle();
    }

    fn query(s: *Screen) !UsagePage.Query {
        return s.app.usage_page.take_fetch() orelse error.ExpectedFetch;
    }

    fn type_into(s: *Screen, tag: []const u8, text: []const u8) !void {
        try s.press(tag);
        try s.renderer.write_text(text);
        try s.settle();
    }
};

test "usage page: hero, smooth area chart, totals, cost by type, breakdown and unlisted" {
    for ([_]titan.Metrics{ WIDE, NARROW }) |metrics| {
        var s: Screen = undefined;
        try s.init(metrics);
        defer s.deinit();
        try testing.expect(s.has("usage_loading"));
        // Header does not clutter with an "Update prices" button.
        try testing.expect(!s.has("usage_update_prices"));
        try testing.expect(!s.shows("Update prices"));

        const first = try s.query();
        try testing.expectEqual(wire.UsageScope.global, first.scope);
        try testing.expectEqual(wire.UsageWindow.d30, first.window);
        try testing.expectEqual(wire.UsageGroupBy.model, first.group_by);
        try testing.expectEqual(@as(?[]const u8, null), first.provider);
        try s.load(SUMMARY);
        try testing.expect(!s.has("usage_loading"));

        try s.scroll_to("usage_kpi_cost");
        try testing.expect(s.shows("$1.25"));
        try testing.expect(s.shows("3 sessions · API estimate"));
        try s.scroll_to("usage_providers");
        try testing.expect(s.shows("prov-a"));
        try testing.expect(s.shows("2 sessions"));
        try testing.expect(s.shows("60% of cost · 700K tokens"));
        try testing.expect(!s.has("usage_daily_stats"));
        try testing.expect(!s.shows("Peak "));
        try s.scroll_to("usage_daily_chart");
        try testing.expect(s.shows("Daily cost"));
        try testing.expect(s.shows("DEC 2"));
        try testing.expect(s.shows("$0.50"));

        // On wide layout, modal is capped and left hero + right Daily cost sit side-by-side.
        if (metrics.size.width >= 1000) {
            const modal = try s.rect("usage_screen");
            try testing.expect(modal.width <= UsagePage.MODAL_MAX_W + 0.5);
            try testing.expect(modal.height <= UsagePage.MODAL_MAX_H + 0.5);
            const left = try s.rect("usage_hero_left");
            const right = try s.rect("usage_hero_right");
            try testing.expect(right.x >= left.x + left.width);
        }

        try s.scroll_to("usage_totals_strip");
        try testing.expect(s.shows("Input"));
        try testing.expect(s.shows("Cache read"));
        try testing.expect(s.shows("Cache write"));
        try testing.expect(s.shows("Output"));
        try testing.expect(s.shows("Cache savings"));
        try testing.expect(s.shows("700K"));
        try testing.expect(s.shows("300K"));
        try testing.expect(s.shows("50K"));
        try testing.expect(s.shows("150K"));
        try s.scroll_to("usage_kpi_savings");
        try testing.expect(s.shows("$0.90"));

        try s.scroll_to("usage_cost_type");
        try testing.expect(s.shows("Cost by type"));
        try s.scroll_to("usage_type_legend");
        try testing.expect(s.shows("Other"));
        // Hovering a slim cost-by-type segment displays its formatted tooltip.
        try s.renderer.move_to(s.ctx, "usage_type_seg_0");
        try s.settle();
        s.renderer.clock_ms += 600;
        try s.settle();
        try testing.expect(s.shows("Input · $0.50 · 40%"));

        try s.scroll_to("usage_row_0");
        try s.scroll_to("usage_row_bar_0");
        try testing.expect(s.shows("m-1"));
        try testing.expect(s.shows("60%"));
        if (metrics.size.width >= 1000) {
            const row0 = try s.rect("usage_row_0");
            const bar0 = try s.rect("usage_row_bar_0");
            // Thin accent bar (~2 px high) sits under the model name on the left side of the row.
            try testing.expect(bar0.height <= 4);
            try testing.expect(bar0.x < row0.x + row0.width / 2);
        }
        try s.scroll_to("usage_row_1");
        try s.scroll_to("usage_row_bar_1");
        try testing.expect(s.shows("m-3"));
        try testing.expect(!s.app.usage_page.overrides_open);
        try testing.expect(!s.has("usage_ov_save"));

        try s.scroll_to("usage_unlisted");
        try testing.expect(s.shows("m-2"));
        try testing.expect(s.app.usage_page.take_fetch() == null);
    }
}

test "sidebar footer: 3-bar chart icon only opens standalone Usage screen and closes via Escape/X" {
    var app = application.App.init(gpa);
    defer app.deinit();
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var renderer: titan.testing.Testing = .init(gpa, WIDE);
    defer renderer.deinit();
    try app.set_sessions(&.{.{ .id = "s_global", .title = "Draft", .status = .idle }});
    try app.set_current("s_global");
    app.usage_page.scope = .session;
    _ = try renderer.settle(ctx, &app);

    // Usage button sits on the right of the sidebar footer opposite Settings gear.
    const settings_box = ctx.box_of(ctx.find_tag("side_settings").?).?;
    const usage_id = ctx.find_tag("side_usage").?;
    const usage_box = ctx.box_of(usage_id).?;
    try testing.expect(usage_box.x > settings_box.x + settings_box.width);

    // Click opens standalone Usage (NOT Settings) and immediately requests a fresh summary.
    try renderer.click_tag(ctx, "side_usage");
    _ = try renderer.settle(ctx, &app);
    try testing.expect(!app.settings_window.shown);
    try testing.expect(app.usage_page.shown);
    try testing.expectEqual(wire.UsageScope.global, app.usage_page.scope);
    const q = app.usage_page.take_fetch().?;
    try testing.expectEqual(wire.UsageScope.global, q.scope);

    // Load global summary, then close via Escape.
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const summary = try std.json.parseFromSliceLeaky(
        wire.XUsageSummaryResult,
        arena.allocator(),
        SUMMARY,
        DECODE,
    );
    app.usage_page.set_summary(arena, summary, NOW_MS);
    _ = try renderer.settle(ctx, &app);

    try renderer.press_key(.escape, .{});
    _ = try renderer.settle(ctx, &app);
    try testing.expect(!app.usage_page.shown);

    // Sidebar footer NEVER displays the "$1.25" cost pill text or stopwatch icon.
    const foot_frame = try titan.renderer.run_frame(ctx, &renderer, &app);
    try testing.expect(std.mem.find(u8, renderer.recorded(), "$1.25") == null);
    var saw_bars = false;
    for (foot_frame.data) |data| {
        if (data.icon == .chart_no_axes_column) saw_bars = true;
    }
    try testing.expect(saw_bars);

    // Reopening Usage always requests a fresh summary on entry, and close button dismisses it.
    try renderer.click_tag(ctx, "side_usage");
    _ = try renderer.settle(ctx, &app);
    try testing.expect(app.usage_page.shown);
    try testing.expect(app.usage_page.take_fetch() != null);
    try renderer.click_tag(ctx, "usage_close");
    _ = try renderer.settle(ctx, &app);
    try testing.expect(!app.usage_page.shown);
}

test "usage page: scope, window, tab, group and provider switches ask for a summary" {
    var s: Screen = undefined;
    try s.init(WIDE);
    defer s.deinit();
    _ = try s.query();
    try s.load(SUMMARY);

    try testing.expect(!s.has("usage_subagents"));
    try s.pick("usage_scope", 2);
    try testing.expectEqual(wire.UsageScope.session, (try s.query()).scope);
    try s.press("usage_subagents");
    const without = try s.query();
    try testing.expect(!without.include_subagents);

    try s.press("usage_window.0");
    try testing.expectEqual(wire.UsageWindow.h24, (try s.query()).window);

    try s.pick("usage_provider", 2);
    const provider = try s.query();
    try testing.expectEqualStrings("prov-b", provider.provider.?);
    try s.pick("usage_provider", 0);
    try testing.expectEqual(@as(?[]const u8, null), (try s.query()).provider);

    // On 24h window, the second breakdown toggle selects Hour.
    try s.press("usage_group.1");
    try testing.expectEqual(wire.UsageGroupBy.hour, (try s.query()).group_by);
    // Switching back to 30d normalizes Hour to Day.
    try s.press("usage_window.2");
    try testing.expectEqual(wire.UsageGroupBy.day, (try s.query()).group_by);

    try s.press("usage_tab.1");
    _ = try s.query();
    try testing.expectEqual(UsagePage.UsageTab.tokens, s.app.usage_page.tab);
    try s.scroll_to("usage_token_type");
    try testing.expect(s.shows("Tokens by type"));
    try testing.expect(s.shows("Cache read"));

    try s.press("usage_tab.2");
    _ = try s.query();
    try s.scroll_to("usage_limit_2");
    try testing.expect(s.shows("40% used"));
    try testing.expect(s.shows("Resets in 2 h 0 min"));
}

test "usage page: limits, no session and failure have their own states" {
    var s: Screen = undefined;
    try s.init(NARROW);
    defer s.deinit();
    _ = try s.query();
    try s.load("{}");
    try s.press("usage_tab.2");
    try s.scroll_to("usage_limits_empty");
    try testing.expect(s.shows("No provider limits"));

    s.app.usage_page.set_failed("usage store is closed");
    try s.settle();
    try s.scroll_to("usage_error");
    try testing.expect(s.shows("usage store is closed"));

    s.app.usage_page.set_no_session();
    try s.settle();
    try s.scroll_to("usage_no_session");
    try testing.expect(s.shows("Open a session"));
}

test "usage page: overrides expand, list, validate, submit and delete" {
    var s: Screen = undefined;
    try s.init(WIDE);
    defer s.deinit();
    _ = try s.query();
    try s.load(SUMMARY);
    try testing.expect(s.app.usage_page.take_override_call() == null);
    try testing.expect(!s.has("usage_ov_save"));

    // Open Model prices from the Scope menu (index 3).
    try s.pick("usage_scope", 3);
    const list = s.app.usage_page.take_override_call().?;
    try testing.expectEqual(wire.XPriceOverrideAction.list, list.action);
    try s.load_overrides();
    try testing.expect(s.has("usage_override_delete_0"));
    try testing.expect(s.shows("prov-a · m-1"));
    try testing.expect(s.shows("Input $3.00"));
    try testing.expect(s.shows("Output $15.00"));

    try s.press("usage_override_delete_0");
    const delete = s.app.usage_page.take_override_call().?;
    try testing.expectEqual(wire.XPriceOverrideAction.delete, delete.action);
    try testing.expectEqualStrings("prov-a", delete.provider.?);
    try testing.expectEqualStrings("m-1", delete.model.?);

    try s.press("usage_ov_save");
    try testing.expect(s.app.usage_page.take_override_call() == null);
    try testing.expect(s.has("usage_ov_error"));
    try testing.expect(s.shows("Enter a provider and a model"));

    try s.type_into("usage_ov_provider", "prov-b");
    try s.type_into("usage_ov_model", "m-9");
    try s.type_into("usage_ov_input", "2.5");
    try s.type_into("usage_ov_output", "abc");
    try s.press("usage_ov_save");
    try testing.expect(s.app.usage_page.take_override_call() == null);
    try testing.expect(s.shows("Output $/M: enter a number of 0 or more"));

    s.app.usage_page.form[@backingInt(UsagePage.Field.output)].len = 0;
    try s.settle();
    try s.type_into("usage_ov_output", "10");
    try s.type_into("usage_ov_cache_read", "0.25");
    try s.press("usage_ov_save");
    const set = s.app.usage_page.take_override_call().?;
    try testing.expectEqual(wire.XPriceOverrideAction.set, set.action);
    try testing.expectEqualStrings("prov-b", set.provider.?);
    try testing.expectEqualStrings("m-9", set.model.?);
    try testing.expectEqual(@as(?f64, 2.5), set.input);
    try testing.expectEqual(@as(?f64, 10), set.output);
    try testing.expectEqual(@as(?f64, 0.25), set.cache_read);
    try testing.expectEqual(@as(?f64, null), set.cache_write);

    s.app.usage_page.override_done(.set, false);
    try s.settle();
    const again = s.app.usage_page.take_override_call().?;
    try testing.expectEqual(wire.XPriceOverrideAction.list, again.action);
    try testing.expect(s.app.usage_page.take_fetch() != null);
    const model = s.app.usage_page.form[@backingInt(UsagePage.Field.model)];
    try testing.expectEqual(@as(u16, 0), model.len);
    try testing.expect(s.shows("Saved the price of m-9"));
}

test "usage page: Usage is removed from Settings and opens from Cmd+Shift+U" {
    var out: [settings_index.STATIC_ENTRIES.len]settings_index.StaticHit = undefined;
    const hits = settings_index.search_static("usage", &out);
    try testing.expectEqual(@as(usize, 0), hits.len);

    var app = application.App.init(gpa);
    defer app.deinit();
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var renderer: titan.testing.Testing = .init(gpa, WIDE);
    defer renderer.deinit();
    try app.set_sessions(&.{.{ .id = "s_key", .title = "Draft", .status = .idle }});
    try app.set_current("s_key");
    _ = try renderer.settle(ctx, &app);

    try renderer.push(.{ .key = .{
        .action = .press,
        .code = .codepoint,
        .codepoint = 'u',
        .mods = .{ .super = true, .shift = true },
    } });
    _ = try renderer.settle(ctx, &app);
    try testing.expect(app.usage_page.shown);
    try testing.expect(!app.settings_window.shown);
    try testing.expect(app.usage_page.take_fetch() != null);
}

test "usage page: compact modal cap, single-day chart, zero segments and overrides reset" {
    const DESKTOP: titan.Metrics = .pixels(.{ .width = 1440, .height = 900 }, 1);
    var s: Screen = undefined;
    try s.init(DESKTOP);
    defer s.deinit();
    _ = try s.query();

    const modal = try s.rect("usage_screen");
    try testing.expectApproxEqAbs(UsagePage.MODAL_MAX_W, modal.width, 0.5);
    try testing.expectApproxEqAbs(UsagePage.MODAL_MAX_H, modal.height, 0.5);
    try testing.expect(modal.x > 0 and modal.y > 0);

    const SINGLE_DAY =
        \\{"totals":{"input_tokens":100000,"cache_read_tokens":50000,"cache_write_tokens":0,
        \\"output_tokens":25000,"total_tokens":175000,"model_calls":5,"sessions_count":1},
        \\"cost":{"total":0.75,"input":0.4,"cache_read":0.05,"cache_write":0,"output":0.3,
        \\"other":0,"cache_savings":0.15},
        \\"daily":[{"day_ymd":"2026-12-08","provider":"prov-a",
        \\"total_tokens":175000,"cost_usd":0.75}],
        \\"rows":[{"key":"m-1","label":"m-1","provider":"prov-a",
        \\"totals":{"input_tokens":100000,"cache_read_tokens":50000,
        \\"total_tokens":175000,"model_calls":5},
        \\"cost":{"total":0.75},"sessions_count":1}],
        \\"providers":["prov-a"]}
    ;
    try s.load(SINGLE_DAY);

    try s.scroll_to("usage_kpi_cost");
    try testing.expect(s.shows("1 session · API estimate"));
    try s.scroll_to("usage_daily_chart");
    try testing.expect(s.shows("DEC 8"));
    try testing.expect(s.shows("$0.50"));
    try testing.expect(s.shows("$1.00"));

    // Zero segments are omitted from the Cost by type bar (only Input, Cache read, Output).
    try s.scroll_to("usage_type_legend");
    try testing.expect(s.has("usage_type_seg_0"));
    try testing.expect(s.has("usage_type_seg_1"));
    try testing.expect(s.has("usage_type_seg_2"));
    try testing.expect(!s.has("usage_type_seg_3"));

    // Model prices opens from the Scope menu and resets when Usage is reopened.
    try testing.expect(!s.app.usage_page.overrides_open);
    try testing.expect(!s.has("usage_ov_save"));
    try s.pick("usage_scope", 3);
    try testing.expect(s.app.usage_page.overrides_open);
    try testing.expect(s.has("usage_ov_save"));
    _ = s.app.usage_page.take_override_call();

    try s.press("usage_overrides_close");
    try testing.expect(!s.app.usage_page.overrides_open);
    try s.renderer.press_key(.escape, .{});
    try s.settle();
    try testing.expect(!s.app.usage_page.shown);

    try s.click("side_usage");
    try testing.expect(s.app.usage_page.shown);
    try testing.expect(!s.app.usage_page.overrides_open);
    try testing.expect(!s.has("usage_ov_save"));
}

test "usage page: brand labels, 24h hourly curve, and clicking a model opens UsageModelDialog" {
    var s: Screen = undefined;
    try s.init(WIDE);
    defer s.deinit();
    _ = try s.query();

    const MULTI =
        \\{"totals":{"input_tokens":500000,"cache_read_tokens":400000,"cache_write_tokens":100000,
        \\"output_tokens":200000,"total_tokens":1200000,"model_calls":18,"sessions_count":4},
        \\"cost":{"total":2.40,"input":0.80,"cache_read":0.20,"cache_write":0.30,"output":1.10,
        \\"other":0,"cache_savings":1.20},
        \\"resolution":"hour",
        \\"hourly":[
        \\{"hour_iso":"2026-12-08T10:00","provider":"antigravity",
        \\"total_tokens":400000,"cost_usd":0.80},
        \\{"hour_iso":"2026-12-08T12:00","provider":"claude","total_tokens":600000,"cost_usd":1.20},
        \\{"hour_iso":"2026-12-08T14:00","provider":"pi","total_tokens":200000,"cost_usd":0.40}
        \\],
        \\"rows":[
        \\{"key":"claude/claude-sonnet-4","label":"claude-sonnet-4","provider":"claude",
        \\"totals":{"input_tokens":250000,"cache_read_tokens":200000,"cache_write_tokens":50000,
        \\"output_tokens":100000,"total_tokens":600000,"model_calls":10},
        \\"cost":{"total":1.20,"input":0.40,"cache_read":0.10,"cache_write":0.15,"output":0.55},
        \\"sessions_count":2},
        \\{"key":"antigravity/gemini-2.5-pro","label":"gemini-2.5-pro","provider":"antigravity",
        \\"totals":{"input_tokens":150000,"cache_read_tokens":150000,"cache_write_tokens":50000,
        \\"output_tokens":50000,"total_tokens":400000,"model_calls":5},
        \\"cost":{"total":0.80,"input":0.25,"cache_read":0.07,"cache_write":0.10,"output":0.38},
        \\"sessions_count":1},
        \\{"key":"pi/pi-fast","label":"pi-fast","provider":"pi",
        \\"totals":{"input_tokens":100000,"cache_read_tokens":50000,"cache_write_tokens":0,
        \\"output_tokens":50000,"total_tokens":200000,"model_calls":3},
        \\"cost":{"total":0.40,"input":0.15,"cache_read":0.03,"cache_write":0.05,"output":0.17},
        \\"sessions_count":1}
        \\],
        \\"providers":["antigravity","claude","pi"]}
    ;
    s.app.usage_page.window = .h24;
    try s.load(MULTI);

    try testing.expect(s.shows("Antigravity"));
    try testing.expect(s.shows("Claude Code"));
    try testing.expect(s.shows("Pi"));
    try testing.expect(s.shows("Hourly cost"));

    // Click first Breakdown model row -> opens UsageModelDialog and requests per-model summary.
    try s.scroll_to("usage_row_0");
    try s.press("usage_row_0");
    try testing.expect(s.has("usage_model_dialog"));
    try testing.expect(s.shows("claude-sonnet-4"));
    try testing.expect(s.shows("Per 1M tokens"));
    try testing.expect(s.shows("Cache hit"));
    const mq = s.app.usage_page.take_model_fetch().?;
    try testing.expectEqualStrings("claude-sonnet-4", mq.model);
    try testing.expectEqualStrings("claude", mq.provider.?);

    try s.press("usage_model_dialog_close");
    try testing.expect(!s.has("usage_model_dialog"));
}

test "usage page: SurfaceMode, Targino chart toggle, and flat editorial layout" {
    var s: Screen = undefined;
    try s.init(WIDE);
    defer s.deinit();
    _ = try s.query();
    try s.load(SUMMARY);

    try testing.expectEqual(UsagePage.SurfaceMode.modal, s.app.usage_page.surface_mode());
    s.app.usage_page.set_surface_mode(.center_tab);
    try testing.expectEqual(UsagePage.SurfaceMode.center_tab, s.app.usage_page.surface_mode());
    try testing.expect(s.app.usage_page.popped);
    s.app.usage_page.set_surface_mode(.modal);
    try testing.expectEqual(UsagePage.SurfaceMode.modal, s.app.usage_page.surface_mode());

    // Default chart style is stacked bars; switching to Area updates chart_style cleanly.
    try testing.expectEqual(UsagePage.ChartStyle.bars, s.app.usage_page.chart_style);
    try s.press("usage_chart_style.1");
    try testing.expectEqual(UsagePage.ChartStyle.area, s.app.usage_page.chart_style);

    // Cross-jump Profiler pill records .open_profiler surface action for Wave 3 host wiring.
    try testing.expect(s.has("usage_open_profiler"));
    try s.press("usage_open_profiler");
    const first_act = s.app.usage_page.take_surface_action();
    try testing.expectEqual(UsagePage.SurfaceAction.open_profiler, first_act);
    const next_act = s.app.usage_page.take_surface_action();
    try testing.expectEqual(UsagePage.SurfaceAction.none, next_act);
}
