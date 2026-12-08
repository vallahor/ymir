//! Settings → Usage through App.run: the KPIs, the charts, the breakdown, the filters that ask
//! for a new summary and the manual price form.
const std = @import("std");
const ymui = @import("ymui");
const ymir_client = @import("ymir_client");
const application = @import("app.zig");
const settings_index = @import("settings_index.zig");
const UsagePage = @import("UsagePage.zig");
const wire = ymir_client.wire;
const testing = std.testing;
const gpa = testing.allocator;
const WIDE: ymui.Metrics = .pixels(.{ .width = 1000, .height = 550 }, 1);
const NARROW: ymui.Metrics = .pixels(.{ .width = 360, .height = 240 }, 1);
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
    \\"rows":[{"key":"m-1","label":"m-1","provider":"prov-a","totals":{"total_tokens":700000,
    \\"model_calls":30},"cost":{"total":0.75},"sessions_count":2},
    \\{"key":"m-3","label":"m-3","provider":"prov-b","totals":{"total_tokens":500000,
    \\"model_calls":12},"cost":{"total":0.5},"sessions_count":1}],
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
    ctx: *ymui.Context,
    renderer: ymui.testing.Testing,

    /// The Usage page open in Settings, with one session.
    fn init(s: *Screen, metrics: ymui.Metrics) !void {
        s.app = .init(gpa);
        errdefer s.app.deinit();
        s.ctx = try ymui.Context.create(gpa, .{});
        errdefer s.ctx.destroy(gpa);
        // The settings gear shows on a wide window; the page then draws at `metrics`.
        s.renderer = .init(gpa, WIDE);
        errdefer s.renderer.deinit();
        try s.app.set_sessions(&.{.{ .id = "s_usage", .title = "Draft", .status = .idle }});
        try s.app.set_current("s_usage");
        try s.settle();
        try s.click("side_settings");
        try testing.expectEqual(.palette_load, s.app.take_intent());
        s.app.settings_window.open_page(.usage);
        s.renderer.frame_metrics = metrics;
        try s.settle();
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

    /// Scrolls the page to `tag`, then clicks it.
    fn press(s: *Screen, tag: []const u8) !void {
        try s.scroll_to(tag);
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

    fn rect(s: *const Screen, tag: []const u8) !ymui.metrics.Rect {
        const id = s.ctx.find_tag(tag) orelse return error.TagNotFound;
        return s.ctx.box_of(id) orelse error.TagNotFound;
    }

    /// Scrolls `settings_rows` until `tag` lies inside its viewport.
    fn scroll_to(s: *Screen, tag: []const u8) !void {
        const margin: f32 = 2;
        for (0..200) |_| {
            const rows = try s.rect("settings_rows");
            const box = try s.rect(tag);
            const top_ok = box.y >= rows.y + margin;
            // A box taller than the viewport only needs its top inside.
            const tall = box.height >= rows.height - 2 * margin;
            const bot_ok = tall or box.y + box.height <= rows.y + rows.height - margin;
            if (top_ok and bot_ok) return;
            // A wheel step can jump over a box that just fits: a top in the
            // upper half of the viewport is enough.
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
        errdefer arena.deinit();
        const summary = try std.json.parseFromSliceLeaky(
            wire.XUsageSummaryResult,
            arena.allocator(),
            json,
            DECODE,
        );
        s.app.usage_page.set_summary(arena, summary, NOW_MS);
        try s.settle();
    }

    fn load_overrides(s: *Screen) !void {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const result = try std.json.parseFromSliceLeaky(
            wire.XUsagePriceOverrideResult,
            arena.allocator(),
            OVERRIDES,
            DECODE,
        );
        s.app.usage_page.set_overrides(arena, result.overrides);
        try s.settle();
    }

    fn query(s: *Screen) !UsagePage.Query {
        return s.app.usage_page.take_fetch() orelse error.NoFetch;
    }

    fn type_into(s: *Screen, tag: []const u8, text: []const u8) !void {
        try s.press(tag);
        try s.renderer.write_text(text);
        try s.settle();
    }
};

test "usage page: KPIs, cache savings, cost by type, chart, rows and unlisted notice" {
    for ([_]ymui.Metrics{ WIDE, NARROW }) |metrics| {
        var s: Screen = undefined;
        try s.init(metrics);
        defer s.deinit();
        try testing.expect(s.has("usage_loading"));
        const first = try s.query();
        try testing.expectEqual(wire.UsageScope.global, first.scope);
        try testing.expectEqual(wire.UsageWindow.d30, first.window);
        try testing.expectEqual(wire.UsageGroupBy.model, first.group_by);
        try testing.expectEqual(@as(?[]const u8, null), first.provider);
        try s.load(SUMMARY);
        try testing.expect(!s.has("usage_loading"));

        try s.scroll_to("usage_kpi_cost");
        try testing.expect(s.shows("$1.25"));
        try testing.expect(s.shows("Reported $0.25"));
        try s.scroll_to("usage_kpi_tokens");
        try testing.expect(s.shows("1.2M"));
        try testing.expect(s.shows("42 model calls"));
        try s.scroll_to("usage_kpi_savings");
        try testing.expect(s.shows("$0.90 saved"));
        try s.scroll_to("usage_unlisted");
        try testing.expect(s.shows("m-2"));
        try testing.expect(s.shows("Manual price"));

        // KPI cards and tab bar have clear breathing room below the KPI section.
        const strip_box = try s.rect("usage_kpi_strip");
        const tab_box = try s.rect("usage_tab");
        try testing.expect(tab_box.y >= strip_box.y + strip_box.height + s.ctx.metrics.gap(.lg));

        try s.scroll_to("usage_cache_bar");
        try s.scroll_to("usage_daily_stats");
        try testing.expect(s.shows("Peak $0.75"));
        try s.scroll_to("usage_daily_chart");
        try s.scroll_to("usage_trend_chart");
        try s.scroll_to("usage_cost_type");
        try testing.expect(s.shows("Cache Read"));
        try testing.expect(s.shows("Other (Tools & summaries)"));
        try s.scroll_to("usage_cache_visual");
        try s.scroll_to("usage_cache_savings_bar");
        try s.scroll_to("usage_row_0");
        try s.scroll_to("usage_row_bar_0");
        try testing.expect(s.shows("m-1"));
        try s.scroll_to("usage_row_1");
        try s.scroll_to("usage_row_bar_1");
        try testing.expect(s.shows("m-3"));
        try testing.expect(s.app.usage_page.take_fetch() == null);
    }
}

test "sidebar footer: Global Usage button opens Usage page on global scope and refreshes" {
    var app = application.App.init(gpa);
    defer app.deinit();
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var renderer: ymui.testing.Testing = .init(gpa, WIDE);
    defer renderer.deinit();
    try app.set_sessions(&.{.{ .id = "s_global", .title = "Draft", .status = .idle }});
    try app.set_current("s_global");
    app.usage_page.scope = .session;
    _ = try renderer.settle(ctx, &app);

    // Global Usage button sits on the right side of the sidebar footer opposite Settings gear.
    const settings_box = ctx.box_of(ctx.find_tag("side_settings").?).?;
    const usage_box = ctx.box_of(ctx.find_tag("side_usage").?).?;
    try testing.expect(usage_box.x > settings_box.x + settings_box.width);

    try renderer.click_tag(ctx, "side_usage");
    _ = try renderer.settle(ctx, &app);
    try testing.expect(app.settings_window.shown);
    try testing.expectEqual(settings_index.Page.usage, app.settings_window.schema_page);
    try testing.expectEqual(wire.UsageScope.global, app.usage_page.scope);
    const q = app.usage_page.take_fetch().?;
    try testing.expectEqual(wire.UsageScope.global, q.scope);

    // Once global summary loads, the sidebar footer displays the compact cost summary.
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const summary = try std.json.parseFromSliceLeaky(
        wire.XUsageSummaryResult,
        arena.allocator(),
        SUMMARY,
        DECODE,
    );
    app.usage_page.set_summary(arena, summary, NOW_MS);
    app.settings_window.close(ctx, &app.palette);
    _ = try renderer.settle(ctx, &app);
    try testing.expect(ctx.find_tag("side_usage") != null);
    try testing.expect(std.mem.find(u8, renderer.recorded(), "$1.25") != null);
}

test "usage page: scope, window, tab and provider switches ask for a summary" {
    var s: Screen = undefined;
    try s.init(WIDE);
    defer s.deinit();
    _ = try s.query();
    try s.load(SUMMARY);

    try testing.expect(!s.has("usage_subagents"));
    try s.press("usage_scope.2");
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

    try s.pick("usage_group", 1);
    try testing.expectEqual(wire.UsageGroupBy.provider, (try s.query()).group_by);

    try s.press("usage_tab.1");
    _ = try s.query();
    try testing.expectEqual(UsagePage.UsageTab.tokens, s.app.usage_page.tab);
    try s.scroll_to("usage_token_type");
    try testing.expect(s.shows("Reasoning"));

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
    // The narrow title wraps, so the check reads its first words.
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

    try s.press("usage_overrides");
    const list = s.app.usage_page.take_override_call().?;
    try testing.expectEqual(wire.XPriceOverrideAction.list, list.action);
    try s.load_overrides();
    try s.scroll_to("usage_override_delete_0");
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
    try s.scroll_to("usage_ov_error");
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
    try s.scroll_to("usage_override_status");
    try testing.expect(s.shows("Saved the price of m-9"));
}

test "usage page: the Settings search finds Usage" {
    var out: [settings_index.STATIC_ENTRIES.len]settings_index.StaticHit = undefined;
    const hits = settings_index.search_static("usage", &out);
    try testing.expect(hits.len >= 1);
    try testing.expectEqual(@as(?settings_index.Page, .usage), hits[0].entry.page);
    try testing.expectEqualStrings("Usage", settings_index.Page.usage.title());
}
