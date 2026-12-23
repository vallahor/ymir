//! Unit tests for `usage_ledger` and `usage_summary`.

const std = @import("std");
const testing = std.testing;
const sqlite = @import("../store/sqlite.zig");
const ymir_db = @import("../store/ymir_db.zig");
const prices = @import("prices.zig");
const ledger = @import("usage_ledger.zig");
const summary = @import("usage_summary.zig");

const DAY_MS: i64 = 24 * 3600 * 1000;
const HOUR_MS: i64 = 3600 * 1000;
// 2026-12-08T12:00:00Z in epoch milliseconds (days since 1970-01-01 = 20795).
const BASE_TS: i64 = 20795 * DAY_MS + 12 * HOUR_MS;

fn seed_prices(db: sqlite.Db) !void {
    try prices.put_manual(db, testing.allocator, .{
        .provider = "anthropic",
        .model = "model-alpha",
        .kind = .manual,
        .source_url = "",
        .fetched_at = 0,
        .snapshot = "{\"rates\":{\"input\":3,\"output\":15,\"cache_read\":0.3," ++
            "\"cache_write\":3.75,\"cache_write_1h\":6}," ++
            "\"tiers\":[{\"above_tokens\":200000,\"rates\":{\"input\":6,\"output\":22.5," ++
            "\"cache_read\":0.6,\"cache_write\":7.5}}]}",
    });
    try prices.put_manual(db, testing.allocator, .{
        .provider = "openai",
        .model = "model-beta",
        .kind = .manual,
        .source_url = "",
        .fetched_at = 0,
        .snapshot = "{\"rates\":{\"input\":2,\"output\":8,\"cache_read\":0.5}}",
    });
}

test "spend usage_ledger: record deduplicates by dedupe_key, validates inputs, and prunes" {
    var t = try ymir_db.TestHome.init();
    defer t.deinit();
    var db = try t.open_db();
    defer db.close();

    // First insert succeeds; duplicate dedupe_key is ignored without error.
    try testing.expect(try ledger.record(db, .{
        .ts_ms = BASE_TS,
        .provider = "anthropic",
        .model = "model-alpha",
        .tokens = .{ .input = 1000, .output = 200 },
        .dedupe_key = "turn:1",
    }));
    try testing.expect(!(try ledger.record(db, .{
        .ts_ms = BASE_TS,
        .provider = "anthropic",
        .model = "model-alpha",
        .tokens = .{ .input = 9999, .output = 9999 },
        .dedupe_key = "turn:1",
    })));
    // Null and empty dedupe keys never collide.
    try testing.expect(try ledger.record(db, .{
        .ts_ms = BASE_TS - 10 * DAY_MS,
        .provider = "openai",
        .model = "model-beta",
        .tokens = .{ .input = 500 },
        .dedupe_key = null,
    }));
    try testing.expect(try ledger.record(db, .{
        .ts_ms = BASE_TS - 10 * DAY_MS,
        .provider = "openai",
        .model = "model-beta",
        .tokens = .{ .input = 500 },
        .dedupe_key = "",
    }));

    // Invalid inputs are rejected.
    try testing.expectError(error.BadValue, ledger.record(db, .{
        .ts_ms = BASE_TS,
        .provider = " ",
        .model = "model-alpha",
    }));
    try testing.expectError(error.BadValue, ledger.record(db, .{
        .ts_ms = BASE_TS,
        .provider = "anthropic",
        .model = "model-alpha",
        .tokens = .{ .cache_write = 10, .cache_write_1h = 20 },
    }));
    try testing.expectError(error.BadValue, ledger.record(db, .{
        .ts_ms = BASE_TS,
        .provider = "anthropic",
        .model = "model-alpha",
        .reported_cost_usd = -1.0,
    }));

    const pruned = try ledger.prune_before(db, BASE_TS - DAY_MS);
    try testing.expectEqual(@as(u64, 2), pruned);
}

test "spend usage_summary: global, project, and session scopes with subagent toggle" {
    var t = try ymir_db.TestHome.init();
    defer t.deinit();
    var db = try t.open_db();
    defer db.close();
    try seed_prices(db);

    // Project A root session S1 (conversation).
    _ = try ledger.record(db, .{
        .ts_ms = BASE_TS,
        .project_id = "proj-a",
        .project_path = "/work/proj-a",
        .session_id = "sess-1",
        .root_session_id = "sess-1",
        .provider = "anthropic",
        .model = "model-alpha",
        .tokens = .{ .input = 100_000, .output = 10_000, .cache_read = 50_000 },
    });
    // Project A child subagent of S1.
    _ = try ledger.record(db, .{
        .ts_ms = BASE_TS + HOUR_MS,
        .project_id = "proj-a",
        .project_path = "/work/proj-a",
        .session_id = "sess-1-child",
        .root_session_id = "sess-1",
        .run_id = "run-child-1",
        .provider = "openai",
        .model = "model-beta",
        .tokens = .{ .input = 50_000, .output = 5_000 },
    });
    // Project B unrelated session S2.
    _ = try ledger.record(db, .{
        .ts_ms = BASE_TS + 2 * HOUR_MS,
        .project_id = "proj-b",
        .project_path = "/work/proj-b",
        .session_id = "sess-2",
        .root_session_id = "sess-2",
        .provider = "openai",
        .model = "model-beta",
        .tokens = .{ .input = 200_000, .output = 20_000 },
    });

    var db_pricer: prices.DbPricer = .{ .db = db, .gpa = testing.allocator };
    const pricer = db_pricer.pricer();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const global = try summary.summarize(db, arena, pricer, .{
        .scope = .global,
        .window = .d30,
        .now_ms = BASE_TS + 3 * HOUR_MS,
    });
    try testing.expectEqual(@as(u64, 3), global.totals.records);
    try testing.expectEqual(@as(u64, 3), global.totals.sessions_count);
    try testing.expectEqual(@as(u64, 2), global.totals.projects_count);
    try testing.expectEqual(@as(usize, 2), global.providers.len);
    try testing.expectEqualStrings("anthropic", global.providers[0]);
    try testing.expectEqualStrings("openai", global.providers[1]);

    const proj_a = try summary.summarize(db, arena, pricer, .{
        .scope = .{ .project = "proj-a" },
        .window = .d30,
        .now_ms = BASE_TS + 3 * HOUR_MS,
    });
    try testing.expectEqual(@as(u64, 2), proj_a.totals.records);
    try testing.expectEqual(@as(u64, 2), proj_a.totals.sessions_count);
    try testing.expectEqual(@as(u64, 1), proj_a.totals.projects_count);

    const sess_with_sub = try summary.summarize(db, arena, pricer, .{
        .scope = .{ .session = .{ .session_id = "sess-1", .include_subagents = true } },
        .window = .d30,
        .now_ms = BASE_TS + 3 * HOUR_MS,
    });
    try testing.expectEqual(@as(u64, 2), sess_with_sub.totals.records);
    try testing.expectEqual(@as(u64, 2), sess_with_sub.totals.sessions_count);

    const sess_only = try summary.summarize(db, arena, pricer, .{
        .scope = .{ .session = .{ .session_id = "sess-1", .include_subagents = false } },
        .window = .d30,
        .now_ms = BASE_TS + 3 * HOUR_MS,
    });
    try testing.expectEqual(@as(u64, 1), sess_only.totals.records);
    try testing.expectEqual(@as(u64, 1), sess_only.totals.sessions_count);
    try testing.expectEqual(@as(u64, 160_000), sess_only.totals.total_tokens);
}

test "spend usage_summary: provider filter, windows, tz_offset_min, and GroupBy modes" {
    var t = try ymir_db.TestHome.init();
    defer t.deinit();
    var db = try t.open_db();
    defer db.close();
    try seed_prices(db);

    // 2026-12-08T23:00:00Z -> UTC: 2026-12-08; UTC+120: 2026-12-09.
    const ts_late = 20795 * DAY_MS + 23 * HOUR_MS;
    const now_ms = ts_late + HOUR_MS; // 2026-12-09T00:00:00Z
    _ = try ledger.record(db, .{
        .ts_ms = ts_late,
        .project_id = "p1",
        .project_path = "/repo/one",
        .session_id = "s1",
        .provider = "anthropic",
        .model = "model-alpha",
        .tokens = .{ .input = 100_000, .output = 10_000 },
    });
    // 5 days ago (inside d7, outside h24).
    _ = try ledger.record(db, .{
        .ts_ms = now_ms - 5 * DAY_MS,
        .project_id = "p2",
        .project_path = "/repo/two",
        .session_id = "s2",
        .provider = "openai",
        .model = "model-beta",
        .tokens = .{ .input = 100_000, .output = 10_000 },
    });
    // 20 days ago (inside d30, outside d7).
    _ = try ledger.record(db, .{
        .ts_ms = now_ms - 20 * DAY_MS,
        .project_id = "p1",
        .project_path = "/repo/one",
        .session_id = "s3",
        .provider = "anthropic",
        .model = "model-alpha",
        .tokens = .{ .input = 50_000, .output = 5_000 },
    });
    // 60 days ago (inside d90, outside d30).
    _ = try ledger.record(db, .{
        .ts_ms = now_ms - 60 * DAY_MS,
        .project_id = "p2",
        .project_path = "/repo/two",
        .session_id = "s4",
        .provider = "openai",
        .model = "model-beta",
        .tokens = .{ .input = 50_000, .output = 5_000 },
    });
    // 120 days ago (only in .all).
    _ = try ledger.record(db, .{
        .ts_ms = now_ms - 120 * DAY_MS,
        .project_id = "p2",
        .project_path = "/repo/two",
        .session_id = "s5",
        .provider = "openai",
        .model = "unlisted-z",
        .tokens = .{ .input = 10_000, .output = 2_000 },
    });

    var db_pricer: prices.DbPricer = .{ .db = db, .gpa = testing.allocator };
    const pricer = db_pricer.pricer();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Time window counts.
    const expectations = [_]struct { w: summary.Window, n: u64 }{
        .{ .w = .h24, .n = 1 },
        .{ .w = .d7, .n = 2 },
        .{ .w = .d30, .n = 3 },
        .{ .w = .d90, .n = 4 },
        .{ .w = .all, .n = 5 },
    };
    for (expectations) |exp| {
        const res = try summary.summarize(db, arena, pricer, .{
            .window = exp.w,
            .now_ms = now_ms,
        });
        try testing.expectEqual(exp.n, res.totals.records);
    }

    // Timezone offset shifts day_ymd across midnight; leap day also formats accurately.
    const utc_day = try summary.summarize(db, arena, pricer, .{
        .window = .h24,
        .now_ms = now_ms,
        .tz_offset_min = 0,
    });
    try testing.expectEqualStrings("2026-12-08", &utc_day.daily[0].day_ymd);
    const shifted = try summary.summarize(db, arena, pricer, .{
        .window = .h24,
        .now_ms = now_ms,
        .tz_offset_min = 120,
    });
    try testing.expectEqualStrings("2026-12-09", &shifted.daily[0].day_ymd);
    // 2024-02-29 is epoch day 19782.
    try testing.expectEqualStrings("2024-02-29", &summary.format_day_ymd(19782 * DAY_MS, 0));

    // Provider filter.
    const anth_only = try summary.summarize(db, arena, pricer, .{
        .window = .all,
        .now_ms = now_ms,
        .provider = "anthropic",
    });
    try testing.expectEqual(@as(u64, 2), anth_only.totals.records);
    try testing.expectEqual(@as(usize, 1), anth_only.providers.len);
    try testing.expectEqualStrings("anthropic", anth_only.providers[0]);

    // All 5 GroupBy modes.
    const by_model = try summary.summarize(db, arena, pricer, .{
        .window = .all,
        .now_ms = now_ms,
        .group_by = .model,
    });
    try testing.expectEqual(@as(usize, 3), by_model.rows.len);
    try testing.expectEqual(@as(usize, 1), by_model.unlisted_models.len);
    try testing.expectEqualStrings("unlisted-z", by_model.unlisted_models[0]);
    try testing.expectEqual(@as(u64, 1), by_model.totals.unpriced_records);
    try testing.expectEqual(@as(u64, 12_000), by_model.totals.unpriced_tokens);

    const by_day = try summary.summarize(db, arena, pricer, .{
        .window = .all,
        .now_ms = now_ms,
        .group_by = .day,
    });
    try testing.expectEqual(@as(usize, 5), by_day.rows.len);

    const by_project = try summary.summarize(db, arena, pricer, .{
        .window = .all,
        .now_ms = now_ms,
        .group_by = .project,
    });
    try testing.expectEqual(@as(usize, 2), by_project.rows.len);

    const by_session = try summary.summarize(db, arena, pricer, .{
        .window = .all,
        .now_ms = now_ms,
        .group_by = .session,
    });
    try testing.expectEqual(@as(usize, 5), by_session.rows.len);

    const by_provider = try summary.summarize(db, arena, pricer, .{
        .window = .all,
        .now_ms = now_ms,
        .group_by = .provider,
    });
    try testing.expectEqual(@as(usize, 2), by_provider.rows.len);
    // anthropic costs more than openai here (0.675 vs 0.42), so anthropic sorts first.
    try testing.expectEqualStrings("anthropic", by_provider.rows[0].key);
    try testing.expectEqualStrings("openai", by_provider.rows[1].key);
}

test "spend usage_summary: summary rows roll into cost.other, Tools/summaries, and encode_json" {
    var t = try ymir_db.TestHome.init();
    defer t.deinit();
    var db = try t.open_db();
    defer db.close();
    try seed_prices(db);

    _ = try ledger.record(db, .{
        .ts_ms = BASE_TS,
        .project_id = "p1",
        .project_path = "/work/\"quoted\"",
        .session_id = "s1",
        .provider = "anthropic",
        .model = "model-alpha",
        .kind = .conversation,
        .tokens = .{ .input = 100_000, .output = 10_000, .cache_read = 50_000 },
    });
    _ = try ledger.record(db, .{
        .ts_ms = BASE_TS + 1_000,
        .project_id = "p1",
        .project_path = "/work/\"quoted\"",
        .session_id = "s1",
        .provider = "anthropic",
        .model = "model-alpha",
        .kind = .summary,
        .tokens = .{ .input = 20_000, .output = 2_000 },
    });
    _ = try ledger.record(db, .{
        .ts_ms = BASE_TS + 2_000,
        .project_id = "p1",
        .project_path = "/work/\"quoted\"",
        .session_id = "s1",
        .provider = "openai",
        .model = "tool-runner",
        .kind = .tool,
        .tokens = .{ .input = 1_000 },
        .reported_cost_usd = 0.05,
    });

    var db_pricer: prices.DbPricer = .{ .db = db, .gpa = testing.allocator };
    const pricer = db_pricer.pricer();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // With summaries included: summary + tool costs roll into cost.other and "Tools/summaries".
    const with_sum = try summary.summarize(db, arena, pricer, .{
        .window = .d30,
        .now_ms = BASE_TS + HOUR_MS,
        .include_summaries = true,
        .group_by = .model,
    });
    // Conversation: input=0.3, output=0.15, cache_read=0.015 -> 0.465.
    // Summary: input=0.06, output=0.03 -> 0.09 (rolled into other).
    // Tool: reported=0.05 (rolled into other).
    try testing.expectApproxEqAbs(@as(f64, 0.3), with_sum.cost.input, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.15), with_sum.cost.output, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.015), with_sum.cost.cache_read, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.14), with_sum.cost.other, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.14), with_sum.cost.summary_cost_usd, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.605), with_sum.cost.total, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.05), with_sum.cost.provider_reported_usd, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.555), with_sum.cost.estimated_usd, 1e-9);
    try testing.expectEqual(@as(usize, 2), with_sum.rows.len);
    try testing.expectEqualStrings("model-alpha", with_sum.rows[0].label);
    try testing.expectEqualStrings(summary.SUMMARY_GROUP_LABEL, with_sum.rows[1].key);
    try testing.expectEqualStrings(summary.SUMMARY_GROUP_LABEL, with_sum.rows[1].label);

    // With include_summaries = false: summary row excluded, tool row kept.
    const no_sum = try summary.summarize(db, arena, pricer, .{
        .window = .d30,
        .now_ms = BASE_TS + HOUR_MS,
        .include_summaries = false,
        .group_by = .model,
    });
    try testing.expectEqual(@as(u64, 2), no_sum.totals.records);
    try testing.expectApproxEqAbs(@as(f64, 0.05), no_sum.cost.other, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.515), no_sum.cost.total, 1e-9);

    // encode_json produces valid deterministic JSON that parses back cleanly.
    var out: std.Io.Writer.Allocating = .init(arena);
    try summary.encode_json(with_sum, &out.writer);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, out.written(), .{});
    try testing.expect(parsed == .object);
    const totals_obj = parsed.object.get("totals").?.object;
    try testing.expectEqual(@as(i64, 3), totals_obj.get("records").?.integer);
    const rows_arr = parsed.object.get("rows").?.array;
    try testing.expectEqual(@as(usize, 2), rows_arr.items.len);
    try testing.expectEqualStrings(
        summary.SUMMARY_GROUP_LABEL,
        rows_arr.items[1].object.get("label").?.string,
    );
    const daily_arr = parsed.object.get("daily").?.array;
    try testing.expectEqual(@as(usize, 2), daily_arr.items.len);
}

test "spend prices: freshness TTL, prune_stale keeps manual rows, and 128k tier parsing" {
    var t = try ymir_db.TestHome.init();
    defer t.deinit();
    var db = try t.open_db();
    defer db.close();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const sample_128k =
        \\{"prov/tiered-m":{
        \\  "input_cost_per_token": 0.000001,
        \\  "output_cost_per_token": 0.000004,
        \\  "input_cost_per_token_above_128k_tokens": 0.000002,
        \\  "output_cost_per_token_above_128k_tokens": 0.000008,
        \\  "input_cost_per_token_above_200k_tokens": 0.000003,
        \\  "output_cost_per_token_above_200k_tokens": 0.000012
        \\}}
    ;
    const parsed = try prices.parse_secondary_catalog(arena, sample_128k, 1_000);
    try testing.expectEqual(@as(usize, 1), parsed.rows.len);
    const bd_150k = try prices.breakdown_of(arena, parsed.rows[0].snapshot, .{
        .tokens = .{ .input = 150_000, .output = 10_000 },
    });
    try testing.expectApproxEqAbs(@as(f64, 0.3 + 0.08), bd_150k.total, 1e-9);
    const bd_250k = try prices.breakdown_of(arena, parsed.rows[0].snapshot, .{
        .tokens = .{ .input = 250_000, .output = 10_000 },
    });
    try testing.expectApproxEqAbs(@as(f64, 0.75 + 0.12), bd_250k.total, 1e-9);

    try prices.replace_fetched(db, arena, prices.SECONDARY_SOURCE_URL, parsed.rows, null);
    try prices.put_manual(db, testing.allocator, .{
        .provider = "prov",
        .model = "manual-m",
        .kind = .manual,
        .source_url = "",
        .fetched_at = 0,
        .snapshot = "{\"rates\":{\"input\":5,\"output\":10}}",
    });
    try testing.expect(
        !(try prices.needs_refresh(db, prices.SECONDARY_SOURCE_URL, 1_000 + HOUR_MS)),
    );
    try testing.expect(try prices.needs_refresh(
        db,
        prices.SECONDARY_SOURCE_URL,
        1_000 + prices.REFRESH_TTL_MS,
    ));
    const pruned = try prices.prune_stale(db, 1_000 + prices.STALE_TTL_MS + 1);
    try testing.expectEqual(@as(u64, 1), pruned);
    try testing.expectEqual(
        @as(?prices.Price, null),
        try prices.get(db, arena, "prov", "tiered-m"),
    );
    try testing.expect((try prices.get(db, arena, "prov", "manual-m")) != null);
}

test "spend usage_summary: empty project or session scope ID returns empty summary" {
    var t = try ymir_db.TestHome.init();
    defer t.deinit();
    var db = try t.open_db();
    defer db.close();
    try seed_prices(db);
    // Insert unattributed row (empty project_id, session_id, root_session_id) and attributed row.
    _ = try ledger.record(db, .{
        .ts_ms = BASE_TS,
        .provider = "anthropic",
        .model = "model-alpha",
        .tokens = .{ .input = 100_000, .output = 10_000 },
    });
    _ = try ledger.record(db, .{
        .ts_ms = BASE_TS,
        .project_id = "proj-a",
        .session_id = "sess-a",
        .root_session_id = "sess-a",
        .provider = "anthropic",
        .model = "model-alpha",
        .tokens = .{ .input = 50_000, .output = 5_000 },
    });

    var db_pricer: prices.DbPricer = .{ .db = db, .gpa = testing.allocator };
    const pricer = db_pricer.pricer();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const empty_proj = try summary.summarize(db, arena, pricer, .{
        .scope = .{ .project = "" },
        .window = .all,
        .now_ms = BASE_TS + HOUR_MS,
    });
    try testing.expectEqual(@as(u64, 0), empty_proj.totals.records);
    try testing.expectEqual(@as(usize, 0), empty_proj.rows.len);
    try testing.expectApproxEqAbs(@as(f64, 0.0), empty_proj.cost.total, 1e-9);

    const empty_sess = try summary.summarize(db, arena, pricer, .{
        .scope = .{ .session = .{ .session_id = "", .include_subagents = false } },
        .window = .all,
        .now_ms = BASE_TS + HOUR_MS,
    });
    try testing.expectEqual(@as(u64, 0), empty_sess.totals.records);
    try testing.expectEqual(@as(usize, 0), empty_sess.rows.len);

    const empty_sess_sub = try summary.summarize(db, arena, pricer, .{
        .scope = .{ .session = .{ .session_id = "", .include_subagents = true } },
        .window = .all,
        .now_ms = BASE_TS + HOUR_MS,
    });
    try testing.expectEqual(@as(u64, 0), empty_sess_sub.totals.records);
    try testing.expectEqual(@as(usize, 0), empty_sess_sub.rows.len);

    // Global scope still includes both the unattributed and attributed rows.
    const global = try summary.summarize(db, arena, pricer, .{
        .scope = .global,
        .window = .all,
        .now_ms = BASE_TS + HOUR_MS,
    });
    try testing.expectEqual(@as(u64, 2), global.totals.records);
}

test "spend usage_ledger: DbUsageRecorder parent and subagent subtree rollup and dedupe" {
    var t = try ymir_db.TestHome.init();
    defer t.deinit();
    var db = try t.open_db();
    defer db.close();
    try seed_prices(db);

    var parent_rec: ledger.DbUsageRecorder = .{
        .db = db,
        .project_id = "proj-tree",
        .project_path = "/work/proj-tree",
        .session_id = "sess-root",
        .root_session_id = "sess-root",
        .run_id = "",
    };
    var child_a: ledger.DbUsageRecorder = .{
        .db = db,
        .project_id = "proj-tree",
        .project_path = "/work/proj-tree",
        .session_id = "w-alpha",
        .root_session_id = "sess-root",
        .run_id = "w-alpha",
    };
    var child_b: ledger.DbUsageRecorder = .{
        .db = db,
        .project_id = "proj-tree",
        .project_path = "/work/proj-tree",
        .session_id = "w-beta",
        .root_session_id = "sess-root",
        .run_id = "w-beta",
    };

    const p_sink = parent_rec.recorder();
    const a_sink = child_a.recorder();
    const b_sink = child_b.recorder();

    // Parent conversation call + duplicate retry (same dedupe_key must not double-count).
    p_sink.record(.{
        .ts_ms = BASE_TS,
        .provider = "anthropic",
        .model = "model-alpha",
        .kind = .conversation,
        .tokens = .{ .input = 100_000, .output = 10_000, .cache_read = 50_000 },
        .dedupe_key = "sess-root::1:1:conversation",
    });
    p_sink.record(.{
        .ts_ms = BASE_TS,
        .provider = "anthropic",
        .model = "model-alpha",
        .kind = .conversation,
        .tokens = .{ .input = 999_999, .output = 999_999 },
        .dedupe_key = "sess-root::1:1:conversation",
    });
    // Invalid provider is gracefully ignored (logs warning, does not fail).
    p_sink.record(.{
        .ts_ms = BASE_TS,
        .provider = "   ",
        .model = "model-alpha",
        .tokens = .{ .input = 500 },
        .dedupe_key = "sess-root::1:bad:conversation",
    });
    // Two child subagents on different providers sharing root_session_id = "sess-root".
    a_sink.record(.{
        .ts_ms = BASE_TS + HOUR_MS,
        .provider = "openai",
        .model = "model-beta",
        .kind = .conversation,
        .tokens = .{ .input = 200_000, .output = 20_000 },
        .dedupe_key = "w-alpha:w-alpha:1:1:conversation",
    });
    b_sink.record(.{
        .ts_ms = BASE_TS + 2 * HOUR_MS,
        .provider = "anthropic",
        .model = "model-alpha",
        .kind = .summary,
        .tokens = .{ .input = 10_000, .output = 1_000 },
        .reported_cost_usd = 0.02,
        .dedupe_key = "w-beta:w-beta:1:1:summary",
    });

    var db_pricer: prices.DbPricer = .{ .db = db, .gpa = testing.allocator };
    const pricer = db_pricer.pricer();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const with_subagents = try summary.summarize(db, arena, pricer, .{
        .scope = .{ .session = .{ .session_id = "sess-root", .include_subagents = true } },
        .window = .all,
        .now_ms = BASE_TS + 3 * HOUR_MS,
    });
    try testing.expectEqual(@as(u64, 3), with_subagents.totals.records);
    try testing.expectEqual(@as(u64, 3), with_subagents.totals.sessions_count);
    try testing.expectEqual(@as(usize, 2), with_subagents.providers.len);
    try testing.expectEqual(@as(u64, 310_000), with_subagents.totals.input_tokens);
    try testing.expectEqual(@as(u64, 31_000), with_subagents.totals.output_tokens);
    try testing.expectApproxEqAbs(@as(f64, 0.02), with_subagents.cost.other, 1e-9);

    const parent_only = try summary.summarize(db, arena, pricer, .{
        .scope = .{ .session = .{ .session_id = "sess-root", .include_subagents = false } },
        .window = .all,
        .now_ms = BASE_TS + 3 * HOUR_MS,
    });
    try testing.expectEqual(@as(u64, 1), parent_only.totals.records);
    try testing.expectEqual(@as(u64, 1), parent_only.totals.sessions_count);
    try testing.expectEqual(@as(u64, 100_000), parent_only.totals.input_tokens);
    try testing.expectEqual(@as(u64, 10_000), parent_only.totals.output_tokens);
}

test "spend usage_summary: session_tree_cost handles empty, reported, estimated, subagents" {
    var t = try ymir_db.TestHome.init();
    defer t.deinit();
    var db = try t.open_db();
    defer db.close();
    try seed_prices(db);
    try prices.put_manual(db, testing.allocator, .{
        .provider = "antigravity",
        .model = "gemini-4-neon",
        .kind = .manual,
        .source_url = "",
        .fetched_at = 0,
        .snapshot = "{\"rates\":{\"input\":2,\"output\":10,\"cache_read\":0.2}}",
    });

    var db_pricer: prices.DbPricer = .{ .db = db, .gpa = testing.allocator };
    const pricer = db_pricer.pricer();

    // Empty session id and absent session both return all zeros.
    const blank = try summary.session_tree_cost(db, pricer, "");
    try testing.expectEqual(summary.SessionTreeCost{}, blank);
    const missing = try summary.session_tree_cost(db, pricer, "sess-none");
    try testing.expectEqual(summary.SessionTreeCost{}, missing);

    // Case 1: main-only reported (including legacy row with empty root_session_id).
    try testing.expect(try ledger.record(db, .{
        .ts_ms = BASE_TS,
        .session_id = "sess-reported",
        .root_session_id = "sess-reported",
        .run_id = "",
        .provider = "anthropic",
        .model = "model-alpha",
        .tokens = .{ .input = 10_000, .output = 1_000 },
        .reported_cost_usd = 0.25,
    }));
    try testing.expect(try ledger.record(db, .{
        .ts_ms = BASE_TS + 1,
        .session_id = "sess-reported",
        .root_session_id = "",
        .run_id = "",
        .provider = "anthropic",
        .model = "model-alpha",
        .tokens = .{ .input = 5_000, .output = 500 },
        .reported_cost_usd = 0.10,
    }));
    const rep = try summary.session_tree_cost(db, pricer, "sess-reported");
    try testing.expectApproxEqAbs(@as(f64, 0.35), rep.main_usd, 1e-12);
    try testing.expectEqual(@as(f64, 0), rep.subagents_usd);
    try testing.expectApproxEqAbs(@as(f64, 0.35), rep.total_usd, 1e-12);
    try testing.expectEqual(@as(u64, 2), rep.priced_calls);
    try testing.expectEqual(@as(u64, 0), rep.unknown_calls);

    // Case 2: main-only estimated (Antigravity tokens without reported USD).
    // (100_000*2 + 20_000*10 + 50_000*0.2) / 1e6 = 0.20 + 0.20 + 0.01 = 0.41
    try testing.expect(try ledger.record(db, .{
        .ts_ms = BASE_TS + 2,
        .session_id = "sess-agy",
        .root_session_id = "sess-agy",
        .run_id = "",
        .provider = "antigravity",
        .model = "gemini-4-neon",
        .tokens = .{ .input = 100_000, .output = 20_000, .cache_read = 50_000 },
        .reported_cost_usd = null,
    }));
    const agy = try summary.session_tree_cost(db, pricer, "sess-agy");
    try testing.expectApproxEqAbs(@as(f64, 0.41), agy.main_usd, 1e-12);
    try testing.expectEqual(@as(f64, 0), agy.subagents_usd);
    try testing.expectApproxEqAbs(@as(f64, 0.41), agy.total_usd, 1e-12);
    try testing.expectEqual(@as(u64, 1), agy.priced_calls);
    try testing.expectEqual(@as(u64, 0), agy.unknown_calls);

    // Case 3: main + multiple subagents (mixed providers, reported + estimated + oracle).
    var main_rec: ledger.DbUsageRecorder = .{
        .db = db,
        .session_id = "sess-mix",
        .root_session_id = "sess-mix",
        .run_id = "",
    };
    var subagent_a: ledger.DbUsageRecorder = .{
        .db = db,
        .session_id = "yw-a",
        .root_session_id = "sess-mix",
        .run_id = "yw-a",
    };
    var subagent_b: ledger.DbUsageRecorder = .{
        .db = db,
        .session_id = "yw-b",
        .root_session_id = "sess-mix",
        .run_id = "yw-b",
    };
    var oracle_rec: ledger.DbUsageRecorder = .{
        .db = db,
        .session_id = "sess-oracle",
        .root_session_id = "sess-mix",
        .run_id = "",
    };
    // Main estimated: (50_000*2 + 10_000*10) / 1e6 = 0.20 (plus duplicate dedupe_key ignored).
    main_rec.recorder().record(.{
        .ts_ms = BASE_TS + 10,
        .provider = "antigravity",
        .model = "gemini-4-neon",
        .tokens = .{ .input = 50_000, .output = 10_000 },
        .dedupe_key = "mix:main:1",
    });
    main_rec.recorder().record(.{
        .ts_ms = BASE_TS + 10,
        .provider = "antigravity",
        .model = "gemini-4-neon",
        .tokens = .{ .input = 50_000, .output = 10_000 },
        .dedupe_key = "mix:main:1",
    });
    // Subagent A reported: 0.30.
    subagent_a.recorder().record(.{
        .ts_ms = BASE_TS + 11,
        .provider = "anthropic",
        .model = "model-alpha",
        .tokens = .{ .input = 10_000, .output = 1_000 },
        .reported_cost_usd = 0.30,
        .dedupe_key = "mix:wa:1",
    });
    // Subagent B estimated (openai model-beta): (200_000*2 + 25_000*8) / 1e6 = 0.60.
    subagent_b.recorder().record(.{
        .ts_ms = BASE_TS + 12,
        .provider = "openai",
        .model = "model-beta",
        .tokens = .{ .input = 200_000, .output = 25_000 },
        .dedupe_key = "mix:wb:1",
    });
    // Oracle (empty run_id, different session_id) reported: 0.15 -> classified as subagent.
    oracle_rec.recorder().record(.{
        .ts_ms = BASE_TS + 13,
        .provider = "anthropic",
        .model = "model-alpha",
        .tokens = .{ .input = 5_000, .output = 500 },
        .reported_cost_usd = 0.15,
        .dedupe_key = "mix:oracle:1",
    });
    // Unrelated session must not leak into sess-mix.
    try testing.expect(try ledger.record(db, .{
        .ts_ms = BASE_TS + 14,
        .session_id = "sess-other",
        .root_session_id = "sess-other",
        .run_id = "",
        .provider = "anthropic",
        .model = "model-alpha",
        .tokens = .{ .input = 10_000, .output = 1_000 },
        .reported_cost_usd = 9.99,
    }));
    const mix = try summary.session_tree_cost(db, pricer, "sess-mix");
    try testing.expectApproxEqAbs(@as(f64, 0.20), mix.main_usd, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 1.05), mix.subagents_usd, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 1.25), mix.total_usd, 1e-12);
    try testing.expectEqual(@as(u64, 4), mix.priced_calls);
    try testing.expectEqual(@as(u64, 0), mix.unknown_calls);

    // Case 4: unknown-price model increments unknown_calls without inflating priced_calls or USD.
    try testing.expect(try ledger.record(db, .{
        .ts_ms = BASE_TS + 20,
        .session_id = "sess-unknown",
        .root_session_id = "sess-unknown",
        .run_id = "",
        .provider = "antigravity",
        .model = "unlisted-model-x",
        .model_calls = 2,
        .tokens = .{ .input = 10_000, .output = 5_000 },
        .reported_cost_usd = null,
    }));
    const unk = try summary.session_tree_cost(db, pricer, "sess-unknown");
    try testing.expectEqual(@as(f64, 0), unk.main_usd);
    try testing.expectEqual(@as(f64, 0), unk.subagents_usd);
    try testing.expectEqual(@as(f64, 0), unk.total_usd);
    try testing.expectEqual(@as(u64, 0), unk.priced_calls);
    try testing.expectEqual(@as(u64, 2), unk.unknown_calls);
}

test "spend usage_summary: CachedPricer matches uncached pricing and caches SQLite lookups" {
    var t = try ymir_db.TestHome.init();
    defer t.deinit();
    var db = try t.open_db();
    defer db.close();

    // Seed both fetched and manual rows: manual override must beat fetched row.
    try prices.replace_fetched(db, testing.allocator, "https://example.test/prices", &.{
        .{
            .provider = "anthropic",
            .model = "model-override",
            .kind = .fetched,
            .source_url = "https://example.test/prices",
            .fetched_at = 100,
            .snapshot = "{\"rates\":{\"input\":10,\"output\":50,\"cache_read\":1}}",
        },
        .{
            .provider = "openai",
            .model = "model-fetched",
            .kind = .fetched,
            .source_url = "https://example.test/prices",
            .fetched_at = 100,
            .snapshot = "{\"rates\":{\"input\":2,\"output\":8,\"cache_read\":0.5}}",
        },
    }, null);
    try prices.put_manual(db, testing.allocator, .{
        .provider = "anthropic",
        .model = "model-override",
        .kind = .manual,
        .source_url = "",
        .fetched_at = 0,
        .snapshot = "{\"rates\":{\"input\":3,\"output\":15,\"cache_read\":0.3}}",
    });

    var db_pricer: prices.DbPricer = .{ .db = db, .gpa = testing.allocator };
    const uncached = db_pricer.pricer();
    var cached: prices.CachedPricer = .init(uncached);
    defer cached.deinit();

    const Case = struct {
        provider: []const u8,
        model: []const u8,
        input: prices.UsageInput,
    };
    const cases = [_]Case{
        // Tuple 1: (anthropic, model-override, null) - manual override beats fetched, repeated 3x.
        .{
            .provider = "anthropic",
            .model = "model-override",
            .input = .{ .tokens = .{ .input = 100_000, .output = 20_000, .cache_read = 50_000 } },
        },
        .{
            .provider = "anthropic",
            .model = "model-override",
            .input = .{
                .tokens = .{ .input = 200_000, .output = 10_000 },
                .reported_cost_usd = 0.90,
            },
        },
        .{
            .provider = "anthropic",
            .model = "model-override",
            .input = .{ .tokens = .{ .input = 50_000, .output = 5_000 } },
        },
        // Tuple 2: (openai, model-fetched, null) - fetched with fast speed, repeated 2x.
        .{
            .provider = "openai",
            .model = "model-fetched",
            .input = .{
                .tokens = .{ .input = 100_000, .output = 25_000, .cache_read = 40_000 },
                .speed = .fast,
            },
        },
        .{
            .provider = "openai",
            .model = "model-fetched",
            .input = .{
                .tokens = .{ .input = 50_000, .output = 10_000 },
                .speed = .standard,
            },
        },
        // Tuple 3: (openai, alias-model, "model-fetched") - rate_model redirect, repeated 2x.
        .{
            .provider = "openai",
            .model = "alias-model",
            .input = .{
                .tokens = .{ .input = 100_000, .output = 10_000 },
                .rate_model = "model-fetched",
            },
        },
        .{
            .provider = "openai",
            .model = "alias-model",
            .input = .{
                .tokens = .{ .input = 25_000, .output = 5_000 },
                .rate_model = "model-fetched",
            },
        },
        // Tuple 4: (custom, unknown-model, null) - unpriced fallback (2x).
        .{
            .provider = "custom",
            .model = "unknown-model",
            .input = .{ .tokens = .{ .input = 10_000, .output = 5_000 } },
        },
        .{
            .provider = "custom",
            .model = "unknown-model",
            .input = .{
                .tokens = .{ .input = 10_000, .output = 5_000 },
                .reported_cost_usd = 0.42,
            },
        },
    };

    for (cases) |c| {
        const expected = uncached.breakdown(c.provider, c.model, c.input);
        const actual = cached.breakdown(c.provider, c.model, c.input);
        try testing.expectEqual(expected.source, actual.source);
        try testing.expectApproxEqAbs(expected.total, actual.total, 1e-12);
        try testing.expectApproxEqAbs(expected.input, actual.input, 1e-12);
        try testing.expectApproxEqAbs(expected.output, actual.output, 1e-12);
        try testing.expectApproxEqAbs(expected.cache_read, actual.cache_read, 1e-12);
        try testing.expectApproxEqAbs(expected.cache_write, actual.cache_write, 1e-12);
        try testing.expectApproxEqAbs(expected.other, actual.other, 1e-12);
        try testing.expectApproxEqAbs(expected.cache_savings, actual.cache_savings, 1e-12);
        try testing.expectApproxEqAbs(expected.speed_premium, actual.speed_premium, 1e-12);
    }
    // Exactly 4 distinct (provider, model, rate_model) tuples => 4 misses, 5 hits.
    try testing.expectEqual(@as(u64, 4), cached.misses);
    try testing.expectEqual(@as(u64, 5), cached.hits);

    // Also verify summarize and session_tree_cost match expected totals with manual override.
    for (0..4) |i| {
        var dedupe_buf: [32]u8 = undefined;
        const dedupe = try std.fmt.bufPrint(&dedupe_buf, "cached-row-{d}", .{i});
        try testing.expect(try ledger.record(db, .{
            .ts_ms = BASE_TS + @as(i64, @intCast(i)),
            .session_id = "sess-cached",
            .root_session_id = "sess-cached",
            .provider = "anthropic",
            .model = "model-override",
            .model_calls = 1,
            .tokens = .{ .input = 100_000, .output = 10_000 },
            .dedupe_key = dedupe,
        }));
    }
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const sum = try summary.summarize(db, arena_state.allocator(), uncached, .{
        .scope = .{ .session = .{ .session_id = "sess-cached" } },
        .window = .all,
        .now_ms = BASE_TS + 1000,
    });
    // Manual rate: input=3/M, output=15/M -> 0.30 + 0.15 = 0.45 per row * 4 = 1.80.
    try testing.expectApproxEqAbs(@as(f64, 1.80), sum.cost.total, 1e-12);
    const tree = try summary.session_tree_cost(db, uncached, "sess-cached");
    try testing.expectApproxEqAbs(@as(f64, 1.80), tree.main_usd, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 1.80), tree.total_usd, 1e-12);
}

test "spend usage_summary: 24h window buckets by local hour and supports model filter" {
    var t = try ymir_db.TestHome.init();
    defer t.deinit();
    var db = try t.open_db();
    defer db.close();

    const hour_ms: i64 = 3600 * 1000;
    const h0: i64 = 1_765_152_000_000; // 2025-12-08T00:00:00Z
    try testing.expect(try ledger.record(db, .{
        .ts_ms = h0 + 2 * hour_ms + 10_000,
        .session_id = "s-h1",
        .root_session_id = "s-h1",
        .provider = "antigravity",
        .model = "gemini-2.5-pro",
        .model_calls = 1,
        .tokens = .{ .input = 100_000, .output = 20_000 },
        .reported_cost_usd = 0.50,
        .dedupe_key = "h24-1",
    }));
    try testing.expect(try ledger.record(db, .{
        .ts_ms = h0 + 5 * hour_ms + 20_000,
        .session_id = "s-h2",
        .root_session_id = "s-h2",
        .provider = "claude",
        .model = "claude-sonnet-4",
        .model_calls = 1,
        .tokens = .{ .input = 200_000, .output = 40_000 },
        .reported_cost_usd = 1.25,
        .dedupe_key = "h24-2",
    }));

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();

    const h24 = try summary.summarize(db, arena_state.allocator(), .none, .{
        .window = .h24,
        .now_ms = h0 + 10 * hour_ms,
        .group_by = .hour,
        .tz_offset_min = 0,
    });
    try testing.expectEqual(summary.Resolution.hour, h24.resolution);
    try testing.expectEqual(@as(usize, 2), h24.hourly.len);
    try testing.expectEqualStrings("2025-12-08T02:00", &h24.hourly[0].hour_iso);
    try testing.expectEqualStrings("antigravity", h24.hourly[0].provider);
    try testing.expectEqualStrings("2025-12-08T05:00", &h24.hourly[1].hour_iso);
    try testing.expectEqualStrings("claude", h24.hourly[1].provider);
    try testing.expectEqual(@as(usize, 2), h24.rows.len);

    const only_model = try summary.summarize(db, arena_state.allocator(), .none, .{
        .window = .h24,
        .now_ms = h0 + 10 * hour_ms,
        .model = "claude-sonnet-4",
        .tz_offset_min = 0,
    });
    try testing.expectEqual(@as(usize, 1), only_model.hourly.len);
    try testing.expectEqualStrings("claude", only_model.hourly[0].provider);
    try testing.expectApproxEqAbs(@as(f64, 1.25), only_model.cost.total, 1e-12);
}

/// The tree cost by the definition: each row of the ledger, priced alone with no cache.
fn reference_tree_cost(
    db: sqlite.Db,
    pricer: prices.Pricer,
    root: []const u8,
) !summary.SessionTreeCost {
    var statement = try db.prepare("SELECT session_id, run_id, provider, model, rate_model, " ++
        "speed, model_calls, input_tokens, cache_read_tokens, cache_write_tokens, " ++
        "cache_write_1h_tokens, output_tokens, reported_cost_usd, root_session_id " ++
        "FROM usage_ledger ORDER BY id");
    defer statement.finalize();
    var out: summary.SessionTreeCost = .{};
    while (try statement.step()) {
        const session = statement.column_text(0);
        const row_root = statement.column_text(13);
        const owner = if (row_root.len > 0) row_root else session;
        if (!std.mem.eql(u8, owner, root)) continue;
        const rate_model = statement.column_text(4);
        const cost = pricer.breakdown(statement.column_text(2), statement.column_text(3), .{
            .tokens = .{
                .input = @intCast(statement.column_int(7)),
                .cache_read = @intCast(statement.column_int(8)),
                .cache_write = @intCast(statement.column_int(9)),
                .cache_write_1h = @intCast(statement.column_int(10)),
                .output = @intCast(statement.column_int(11)),
            },
            .model_calls = @intCast(statement.column_int(6)),
            .reported_cost_usd = if (statement.column_type(12) == .null)
                null
            else
                statement.column_float(12),
            .speed = std.meta.stringToEnum(prices.Speed, statement.column_text(5)) orelse
                return error.BadValue,
            .rate_model = if (rate_model.len > 0) rate_model else null,
        });
        const calls: u64 = @intCast(statement.column_int(6));
        if (cost.source == .unpriced) {
            out.unknown_calls += calls;
            continue;
        }
        out.priced_calls += calls;
        if (statement.column_text(1).len == 0 and std.mem.eql(u8, session, root)) {
            out.main_usd += cost.total;
        } else {
            out.subagents_usd += cost.total;
        }
    }
    out.total_usd = out.main_usd + out.subagents_usd;
    return out;
}

fn record_random_row(db: sqlite.Db, random: std.Random) !void {
    const Owner = struct { session: []const u8, root: []const u8, run: []const u8 };
    const owners = [_]Owner{
        .{ .session = "tree", .root = "tree", .run = "" },
        .{ .session = "tree", .root = "", .run = "" },
        .{ .session = "yw_1", .root = "tree", .run = "yw_1" },
        .{ .session = "yw_2", .root = "tree", .run = "yw_2" },
        .{ .session = "other", .root = "other", .run = "" },
        .{ .session = "other", .root = "", .run = "" },
    };
    const Model = struct { provider: []const u8, model: []const u8, rate_model: []const u8 = "" };
    const models = [_]Model{
        .{ .provider = "anthropic", .model = "model-alpha" },
        .{ .provider = "openai", .model = "model-beta" },
        .{ .provider = "openai", .model = "alias", .rate_model = "model-beta" },
        .{ .provider = "openai", .model = "not-listed" },
    };
    const owner = owners[random.uintLessThan(usize, owners.len)];
    const model = models[random.uintLessThan(usize, models.len)];
    const cache_write = if (random.boolean()) random.uintLessThan(u64, 40_000) else 0;
    _ = try ledger.record(db, .{
        .ts_ms = BASE_TS + random.uintLessThan(u32, 1_000_000),
        .session_id = owner.session,
        .root_session_id = owner.root,
        .run_id = owner.run,
        .provider = model.provider,
        .model = model.model,
        .rate_model = model.rate_model,
        .speed = random.enumValue(prices.Speed),
        .model_calls = 1 + random.uintLessThan(u32, 3),
        .tokens = .{
            .input = random.uintLessThan(u64, 500_000),
            .output = random.uintLessThan(u64, 20_000),
            .cache_read = random.uintLessThan(u64, 200_000),
            .cache_write = cache_write,
            .cache_write_1h = if (random.boolean()) 0 else cache_write / 2,
        },
        .reported_cost_usd = if (random.uintLessThan(u32, 4) == 0) random.float(f64) else null,
    });
}

test "spend usage_summary: a running tree cost equals the cost of its rows after each change" {
    var t = try ymir_db.TestHome.init();
    defer t.deinit();
    var db = try t.open_db();
    defer db.close();
    try seed_prices(db);
    var db_pricer: prices.DbPricer = .{ .db = db, .gpa = testing.allocator };
    const pricer = db_pricer.pricer();
    var reader: summary.TreeCostReader = .init(pricer, "tree");
    defer reader.deinit();
    var other: summary.TreeCostReader = .init(pricer, "other");
    defer other.deinit();
    try testing.expectEqual(summary.SessionTreeCost{}, try reader.read(db));

    var prng: std.Random.DefaultPrng = .init(0x7ee);
    const random = prng.random();
    for (0..24) |round| {
        for (0..random.uintLessThan(u32, 40)) |_| try record_random_row(db, random);
        switch (round) {
            // A price gets another value, then a model with no price gets one.
            5, 6 => try prices.put_manual(db, testing.allocator, .{
                .provider = "openai",
                .model = if (round == 5) "model-beta" else "not-listed",
                .kind = .manual,
                .source_url = "",
                .fetched_at = 0,
                .snapshot = "{\"rates\":{\"input\":1.7,\"output\":9.1,\"cache_read\":0.2," ++
                    "\"cache_write\":2.3}}",
            }),
            10 => try testing.expect(try ledger.prune_before(db, BASE_TS + 300_000) > 0),
            // The purge takes all rows, and SQLite gives their ids again.
            15 => {
                _ = try ledger.prune_before(db, std.math.maxInt(i64));
                for (0..500) |_| try record_random_row(db, random);
            },
            else => {},
        }
        errdefer std.debug.print("round {d}\n", .{round});
        const expected = try reference_tree_cost(db, pricer, "tree");
        try testing.expectEqual(expected, try reader.read(db));
        try testing.expectEqual(expected, try reader.read(db));
        try testing.expectEqual(expected, try summary.session_tree_cost(db, pricer, "tree"));
        const expected_other = try reference_tree_cost(db, pricer, "other");
        try testing.expectEqual(expected_other, try other.read(db));
    }
}

test "spend usage_summary: a running tree cost passes the row limit and comes back after a purge" {
    var t = try ymir_db.TestHome.init();
    defer t.deinit();
    var db = try t.open_db();
    defer db.close();
    var reader: summary.TreeCostReader = .init(.none, "tree");
    defer reader.deinit();
    const insert = "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n " ++
        "WHERE i < 50000) INSERT INTO usage_ledger (ts_ms, session_id, root_session_id, " ++
        "provider, model, kind, reported_cost_usd) " ++
        "SELECT i, 'tree', 'tree', 'p', 'm', 'conversation', 0.5 FROM n";
    try db.exec(insert);
    try testing.expectEqual(25_000.0, (try reader.read(db)).total_usd);
    try testing.expect(try ledger.record(db, .{
        .ts_ms = 60_000,
        .session_id = "tree",
        .root_session_id = "tree",
        .provider = "p",
        .model = "m",
        .reported_cost_usd = 0.25,
    }));
    for (0..2) |_| try testing.expectError(error.TooManyRows, reader.read(db));
    try testing.expectEqual(49_990, try ledger.prune_before(db, 49_991));
    try testing.expectEqual(5.25, (try reader.read(db)).total_usd);
}
