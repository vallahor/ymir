//! The usage replies parse from the server's JSON, and the usage params encode to its names.

const std = @import("std");
const wire = @import("wire.zig");

const testing = std.testing;
const DECODE: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always };

fn parse(comptime T: type, arena: std.mem.Allocator, raw: []const u8) !T {
    return std.json.parseFromSliceLeaky(T, arena, raw, DECODE);
}

test "usage wire: usage.summary reply parses totals, daily points, rows and limits" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const raw =
        \\{"totals":{"input_tokens":1000,"cache_read_tokens":400,"cache_write_tokens":50,
        \\"output_tokens":200,"reasoning_tokens":30,"total_tokens":1650,"model_calls":7,
        \\"sessions_count":2,"new_field":1},
        \\"cost":{"total":1.25,"input":0.5,"cache_read":0.1,"cache_write":0.05,"output":0.5,
        \\"other":0.1,"cache_savings":0.9,"provider_reported_usd":0.25,"estimated_usd":1.0},
        \\"daily":[{"day_ymd":"2026-12-01","provider":"prov-a","total_tokens":1650,
        \\"cost_usd":1.25,"cache_savings_usd":0.9,"records":7}],
        \\"rows":[{"key":"m-1","label":"m-1","provider":"prov-a","totals":{"total_tokens":1650},
        \\"cost":{"total":1.25},"records":7,"sessions_count":2}],
        \\"providers":["prov-a","prov-b"],"unlisted_models":["m-2"],
        \\"limits":[{"provider":"prov-a","state":"ok","updated_at_ms":10,
        \\"windows":[{"kind":"session","label":"5h","used_fraction":0.4,"resets_at_ms":99}]}]}
    ;
    const result = try parse(wire.XUsageSummaryResult, arena, raw);
    try testing.expectEqual(@as(u64, 1650), result.totals.total_tokens);
    try testing.expectEqual(@as(u64, 7), result.totals.model_calls);
    try testing.expectEqual(@as(u64, 0), result.totals.projects_count);
    try testing.expectEqual(@as(f64, 1.25), result.cost.total);
    try testing.expectEqual(@as(f64, 0.9), result.cost.cache_savings);
    try testing.expectEqual(@as(usize, 1), result.daily.len);
    try testing.expectEqualStrings("2026-12-01", result.daily[0].day_ymd);
    try testing.expectEqual(@as(usize, 1), result.rows.len);
    try testing.expectEqualStrings("prov-a", result.rows[0].provider);
    try testing.expectEqual(@as(u64, 1650), result.rows[0].totals.total_tokens);
    try testing.expectEqual(@as(usize, 2), result.providers.len);
    try testing.expectEqualStrings("m-2", result.unlisted_models[0]);
    try testing.expectEqual(@as(?f64, 0.4), result.limits[0].windows[0].used_fraction);
    try testing.expectEqual(@as(?i64, 99), result.limits[0].windows[0].resets_at_ms);
    try testing.expectEqual(@as(?[]const u8, null), result.limits[0].@"error");

    const empty = try parse(wire.XUsageSummaryResult, arena, "{}");
    try testing.expectEqual(@as(usize, 0), empty.rows.len);
    try testing.expectEqual(@as(f64, 0), empty.cost.total);
}

test "usage wire: usage.price_override reply parses rows with their rate snapshot" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const raw =
        \\{"action":"list","overrides":[{"provider":"prov-a","model":"m-1","currency":"USD",
        \\"unit":"per_million","fetched_at":1700,
        \\"snapshot":{"rates":{"input":3,"output":15,"cache_read":0.3}}}],"deleted":false}
    ;
    const result = try parse(wire.XUsagePriceOverrideResult, arena, raw);
    try testing.expectEqual(wire.XPriceOverrideAction.list, result.action);
    try testing.expectEqual(@as(usize, 1), result.overrides.len);
    try testing.expectEqualStrings("m-1", result.overrides[0].model);
    try testing.expectEqual(@as(i64, 1700), result.overrides[0].fetched_at);
    const rates = result.overrides[0].snapshot.object.get("rates").?.object;
    try testing.expectEqual(@as(i64, 15), rates.get("output").?.integer);

    const deleted = try parse(wire.XUsagePriceOverrideResult, arena,
        \\{"action":"delete","deleted":true}
    );
    try testing.expectEqual(wire.XPriceOverrideAction.delete, deleted.action);
    try testing.expect(deleted.deleted);
}

test "usage wire: usage.price_refresh reply parses both sources" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const raw =
        \\{"skipped":false,"any_ok":true,"primary":{"source_url":"https://a.test/p.json",
        \\"rows_written":12},"secondary":{"source_url":"https://b.test/p.json",
        \\"rows_written":0,"failure":"timeout"}}
    ;
    const result = try parse(wire.XUsagePriceRefreshResult, arena, raw);
    try testing.expect(result.any_ok);
    try testing.expectEqual(@as(u32, 12), result.primary.?.rows_written);
    try testing.expectEqualStrings("timeout", result.secondary.?.failure.?);
}

test "usage wire: usage params encode the server's names" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const options: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
    const summary: wire.Params(.@"x-ymir/usage.summary") = .{
        .session = "s1",
        .scope = .session,
        .window = .h24,
        .group_by = .day,
        .tz_offset_min = -180,
    };
    try testing.expectEqualStrings(
        "{\"session\":\"s1\",\"scope\":\"session\",\"include_subagents\":true," ++
            "\"window\":\"24h\",\"group_by\":\"day\",\"include_summaries\":true," ++
            "\"tz_offset_min\":-180}",
        try std.json.Stringify.valueAlloc(arena, summary, options),
    );
    const set: wire.Params(.@"x-ymir/usage.price_override") = .{
        .session = "s1",
        .action = .set,
        .provider = "p",
        .model = "m",
        .input = 1.5,
        .output = 2,
    };
    try testing.expectEqualStrings(
        "{\"session\":\"s1\",\"action\":\"set\",\"provider\":\"p\",\"model\":\"m\"," ++
            "\"input\":1.5,\"output\":2}",
        try std.json.Stringify.valueAlloc(arena, set, options),
    );
    const method: wire.Method = .@"x-ymir/usage.summary";
    try testing.expectEqualStrings("x-ymir/usage.summary", @tagName(method));
    try testing.expectEqual(wire.UsageWindow.d90, wire.UsageWindow.of_wire_name("90d").?);
    try testing.expectEqual(@as(?wire.UsageWindow, null), wire.UsageWindow.of_wire_name("1y"));
}
