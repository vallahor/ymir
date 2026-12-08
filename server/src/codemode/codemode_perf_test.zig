//! The turn-saving shapes of codemode: whole-item trimming (trim.zig), the loop brake
//! (loop_brake.zig), the timeout kinds (hint.zig) and the session's discovery dedup
//! (discovery.zig).

const std = @import("std");
const testing = std.testing;
const trim = @import("trim.zig");
const loop_brake = @import("loop_brake.zig");
const hint = @import("hint.zig");
const discovery = @import("discovery.zig");
const codemode = @import("codemode.zig");
const catalog_module = @import("catalog.zig");

/// The envelope of `json`, parsed: every cut output is valid JSON.
fn envelope_of(arena: std.mem.Allocator, json: []const u8) !std.json.ObjectMap {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
    try testing.expect(v == .object);
    try testing.expect(v.object.get("truncated").?.bool);
    return v.object;
}

fn int_field(object: std.json.ObjectMap, key: []const u8) usize {
    return @intCast(object.get(key).?.integer);
}

const ITEM = "{{\"path\":\"src/file_{d}.zig\",\"line\":{d},\"text\":\"x\"}}";

fn big_array(arena: std.mem.Allocator, n: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '[');
    for (0..n) |i| {
        if (i > 0) try out.append(arena, ',');
        try out.print(arena, ITEM, .{ i, i });
    }
    try out.append(arena, ']');
    return out.items;
}

test "codemode trim: a result that fits stays the same" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const input = "[1,2,3]";
    const got = try trim.fit(state.allocator(), input, 100, "");
    try testing.expectEqualStrings(input, got.whole);
}

test "codemode trim: a large array keeps the largest prefix of whole items" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const input = try big_array(arena, 1000);
    const max = 2000;
    const got = (try trim.fit_json(arena, input, max, "/spill/x.txt")).?;
    const cut = got.cut;
    try testing.expect(cut.json.len <= max);
    try testing.expectEqual(trim.TruncatedKind.array, cut.envelope.kind);
    const object = try envelope_of(arena, cut.json);
    try testing.expectEqualStrings("array", object.get("kind").?.string);
    const kept = object.get("value").?.array.items;
    try testing.expectEqual(cut.envelope.returned_items, kept.len);
    try testing.expectEqual(int_field(object, "returned_items"), kept.len);
    try testing.expectEqual(@as(usize, 1000), int_field(object, "total_items"));
    try testing.expectEqual(input.len, int_field(object, "total_bytes"));
    try testing.expect(kept.len > 0 and kept.len < 1000);
    // Each kept item is whole and in order.
    for (kept, 0..) |item, i| {
        try testing.expectEqual(@as(i64, @intCast(i)), item.object.get("line").?.integer);
    }
    // The largest prefix: one more item does not fit.
    const next = try std.fmt.allocPrint(
        arena,
        "{{\"path\":\"src/file_{d}.zig\",\"line\":{d},\"text\":\"x\"}}",
        .{ kept.len, kept.len },
    );
    try testing.expect(cut.json.len + next.len + 1 > max);
    // The note says how to project in Lua and where the whole output is.
    const note = object.get("note").?.string;
    try testing.expect(std.mem.find(u8, note, "pick(") != null);
    try testing.expect(std.mem.find(u8, note, "Next step:") != null);
    try testing.expect(std.mem.find(u8, note, "/spill/x.txt") != null);
}

test "codemode trim: a small array over a tiny budget keeps 0 items and stays valid JSON" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const got = try trim.fit(arena, "[\"aaaaaaaaaa\",\"bbbbbbbbbb\"]", 10, "");
    const object = try envelope_of(arena, got.cut.json);
    try testing.expectEqual(@as(usize, 0), object.get("value").?.array.items.len);
    try testing.expectEqual(@as(usize, 2), int_field(object, "total_items"));
}

test "codemode trim: every budget gives valid JSON within it" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const input = try big_array(arena, 40);
    var max: usize = 400;
    while (max < input.len) : (max += 97) {
        const got = try trim.fit(arena, input, max, "");
        try testing.expect(got.cut.json.len <= max);
        _ = try envelope_of(arena, got.cut.json);
    }
}

test "codemode trim: a pretty array whose compact form fits is whole, not cut" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const input = "[\n    1,\n    2,\n    3\n]";
    const got = try trim.fit(arena, input, 10, "");
    try testing.expectEqualStrings("[1,2,3]", got.whole);
}

test "codemode trim: an object keeps whole fields, nested values unchanged" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var long: std.ArrayList(u8) = .empty;
    for (0..200) |_| try long.append(arena, 'c');
    const input = try std.fmt.allocPrint(
        arena,
        "{{\"a\":{{\"deep\":{{\"list\":[1,2,{{\"x\":\"y\"}}]}}}}," ++
            "\"b\":[{{\"n\":1}},{{\"n\":2}}]," ++
            "\"c\":\"{s}\",\"d\":\"{s}\"}}",
        .{ long.items, long.items },
    );
    const max = 420;
    try testing.expect(input.len > max);
    const got = (try trim.fit_json(arena, input, max, "")).?;
    try testing.expect(got.cut.json.len <= max);
    try testing.expectEqual(trim.TruncatedKind.object, got.cut.envelope.kind);
    const object = try envelope_of(arena, got.cut.json);
    const kept = object.get("value").?.object;
    try testing.expect(kept.count() >= 1 and kept.count() < 4);
    try testing.expectEqual(kept.count(), int_field(object, "returned_items"));
    try testing.expectEqual(@as(usize, 4), int_field(object, "total_items"));
    const original = try std.json.parseFromSliceLeaky(std.json.Value, arena, input, .{});
    var it = kept.iterator();
    while (it.next()) |entry| {
        const field = original.object.get(entry.key_ptr.*).?;
        const want = try std.json.Stringify.valueAlloc(arena, field, .{});
        const have = try std.json.Stringify.valueAlloc(arena, entry.value_ptr.*, .{});
        try testing.expectEqualStrings(want, have);
    }
}

test "codemode trim: a string is cut at a character, never inside UTF-8" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var text: std.ArrayList(u8) = .empty;
    for (0..200) |_| try text.appendSlice(arena, "é€😀a");
    const input = try std.json.Stringify.valueAlloc(arena, text.items, .{});
    var max: usize = 380;
    while (max < 420) : (max += 1) {
        const got = (try trim.fit_json(arena, input, max, "")).?;
        try testing.expect(got.cut.json.len <= max);
        try testing.expectEqual(trim.TruncatedKind.string, got.cut.envelope.kind);
        const object = try envelope_of(arena, got.cut.json);
        const kept = object.get("value").?.string;
        try testing.expect(std.unicode.utf8ValidateSlice(kept));
        try testing.expect(std.mem.startsWith(u8, text.items, kept));
        try testing.expectEqual(kept.len, int_field(object, "returned_items"));
    }
}

test "codemode trim: plain text and invalid UTF-8 become a valid text envelope" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var text: std.ArrayList(u8) = .empty;
    for (0..20) |_| try text.appendSlice(arena, "line one\n\xff\xfe broken bytes ");
    const input = text.items;
    // fit_json leaves plain text to the caller; fit cuts it as text.
    try testing.expect(try trim.fit_json(arena, input, 100, "") == null);
    try testing.expect(try trim.fit_json(arena, "12345678901234567890", 5, "") == null);
    const max = 400;
    try testing.expect(input.len > max);
    const got = try trim.fit(arena, input, max, "");
    try testing.expectEqual(trim.TruncatedKind.text, got.cut.envelope.kind);
    try testing.expect(got.cut.json.len <= max);
    const object = try envelope_of(arena, got.cut.json);
    const kept = object.get("value").?.string;
    try testing.expect(kept.len > 0);
    try testing.expect(std.unicode.utf8ValidateSlice(kept));
    try testing.expect(std.mem.startsWith(u8, kept, "line one\n\u{FFFD}\u{FFFD} broken"));
}

test "codemode loop brake: the 3rd identical call is refused with a next step" {
    var brake: loop_brake.Brake = .{};
    const key = loop_brake.canonical_key("text(tools.read{path='a'})");
    const same: loop_brake.Outcome = .{
        .result = 7,
        .failed = false,
        .effect = false,
        .tool_calls = 1,
    };
    try testing.expectEqual(loop_brake.BrakeVerdict.allow, brake.check(key, 0));
    try testing.expectEqual(loop_brake.BrakeVerdict.allow, brake.record(key, same, 0));
    try testing.expectEqual(loop_brake.BrakeVerdict.allow, brake.check(key, 10));
    const warned = brake.record(key, same, 10);
    try testing.expectEqual(loop_brake.BrakeReason.identical_call_loop, warned.warn.reason);
    const verdict = brake.check(key, 20);
    try testing.expectEqual(loop_brake.BrakeReason.identical_call_loop, verdict.refuse.reason);
    try testing.expectEqual(@as(u32, 2), verdict.refuse.repeats);
    try testing.expectEqual(loop_brake.RETRY_AFTER_MS, verdict.refuse.retry_after_ms);
    const text = try loop_brake.refusal_text(testing.allocator, verdict.refuse);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.startsWith(u8, text, "Error: "));
    try testing.expect(std.mem.find(u8, text, "\nNext step: ") != null);
    try testing.expect(std.mem.find(u8, text, "identical_call_loop") != null);
    try testing.expect(std.mem.find(u8, text, "retry_after_ms=30000") != null);
    // Another script still runs.
    try testing.expectEqual(loop_brake.BrakeVerdict.allow, brake.check(key +% 1, 20));
}

test "codemode loop brake: the same failure twice refuses the 3rd as an error loop" {
    var brake: loop_brake.Brake = .{};
    const key = loop_brake.canonical_key("tools.edit{path='a', oldText='x', newText='y'}");
    const failed: loop_brake.Outcome = .{
        .result = 9,
        .failed = true,
        .effect = false,
        .tool_calls = 1,
    };
    _ = brake.record(key, failed, 0);
    _ = brake.record(key, failed, 0);
    const verdict = brake.check(key, 0);
    try testing.expectEqual(loop_brake.BrakeReason.identical_error_loop, verdict.refuse.reason);
    const text = try loop_brake.refusal_text(testing.allocator, verdict.refuse);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.find(u8, text, "read the error of the last run") != null);
}

test "codemode loop brake: a different call, a new result, an effect, time or a fold reset it" {
    const a = loop_brake.canonical_key("return 1");
    const b = loop_brake.canonical_key("return 2");
    const same: loop_brake.Outcome = .{
        .result = 1,
        .failed = false,
        .effect = false,
        .tool_calls = 1,
    };
    // A different call between.
    var brake: loop_brake.Brake = .{};
    _ = brake.record(a, same, 0);
    _ = brake.record(b, same, 0);
    _ = brake.record(a, same, 0);
    try testing.expectEqual(loop_brake.BrakeVerdict.allow, brake.check(a, 0));
    // A different result: the state changed.
    brake.reset();
    _ = brake.record(a, same, 0);
    _ = brake.record(a, .{ .result = 2, .failed = false, .effect = false, .tool_calls = 1 }, 0);
    try testing.expectEqual(loop_brake.BrakeVerdict.allow, brake.check(a, 0));
    // A call with an effect.
    brake.reset();
    _ = brake.record(a, same, 0);
    try testing.expectEqual(
        loop_brake.BrakeVerdict.allow,
        brake.record(a, .{ .result = 1, .failed = false, .effect = true, .tool_calls = 1 }, 0),
    );
    _ = brake.record(a, same, 0);
    try testing.expectEqual(loop_brake.BrakeVerdict.allow, brake.check(a, 0));
    // A run of no tool call is no loop: it ends the streak and never counts.
    brake.reset();
    const no_call: loop_brake.Outcome = .{
        .result = 1,
        .failed = false,
        .effect = false,
        .tool_calls = 0,
    };
    _ = brake.record(a, same, 0);
    try testing.expectEqual(loop_brake.BrakeVerdict.allow, brake.record(a, no_call, 0));
    try testing.expectEqual(loop_brake.BrakeVerdict.allow, brake.record(a, no_call, 0));
    try testing.expectEqual(loop_brake.BrakeVerdict.allow, brake.check(a, 0));
    // retry_after_ms passed.
    brake.reset();
    _ = brake.record(a, same, 0);
    _ = brake.record(a, same, 0);
    try testing.expect(brake.check(a, loop_brake.RETRY_AFTER_MS - 1) == .refuse);
    const later = brake.check(a, loop_brake.RETRY_AFTER_MS);
    try testing.expectEqual(loop_brake.BrakeVerdict.allow, later);
    // A fold of the session.
    var store: codemode.SessionStore = .{};
    defer store.deinit(testing.allocator);
    _ = store.brake.record(a, same, 0);
    _ = store.brake.record(a, same, 0);
    try testing.expect(store.brake.check(a, 0) == .refuse);
    store.on_fold(testing.io);
    try testing.expectEqual(loop_brake.BrakeVerdict.allow, store.brake.check(a, 0));
}

test "codemode loop brake: the canonical key ignores white space, not code" {
    const a = loop_brake.canonical_key("  local x = 1\n\treturn x  ");
    const b = loop_brake.canonical_key("local x = 1 return x");
    const c = loop_brake.canonical_key("local x = 2 return x");
    try testing.expectEqual(a, b);
    try testing.expect(a != c);
}

test "codemode timeout: compute, hop and wall clock give distinct next steps" {
    try testing.expectEqual(
        hint.TimeoutKind.compute_lua,
        hint.timeout_kind(.{ .hop_overran = false, .deadline_moved = false }),
    );
    try testing.expectEqual(
        hint.TimeoutKind.tool_hop,
        hint.timeout_kind(.{ .hop_overran = true, .deadline_moved = true }),
    );
    try testing.expectEqual(
        hint.TimeoutKind.wall_clock,
        hint.timeout_kind(.{ .hop_overran = false, .deadline_moved = true }),
    );
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const compute = try hint.timeout_advice(arena, .compute_lua, 300);
    const hop = try hint.timeout_advice(arena, .tool_hop, 300);
    const wall = try hint.timeout_advice(arena, .wall_clock, 300);
    for ([_][]const u8{ compute, hop, wall }) |text| {
        try testing.expect(std.mem.startsWith(u8, text, "Error: "));
        try testing.expect(std.mem.find(u8, text, "\nNext step: ") != null);
        try testing.expect(std.mem.find(u8, text, "300 s") != null);
    }
    try testing.expect(std.mem.find(u8, compute, "(compute_lua)") != null);
    try testing.expect(std.mem.find(u8, compute, "narrow the loop") != null);
    try testing.expect(std.mem.find(u8, hop, "(tool_hop)") != null);
    try testing.expect(std.mem.find(u8, hop, "timeout=N") != null);
    try testing.expect(std.mem.find(u8, hop, "background=true") != null);
    try testing.expect(std.mem.find(u8, wall, "(wall_clock)") != null);
    try testing.expect(std.mem.find(u8, wall, "split the work") != null);
    try testing.expect(!std.mem.eql(u8, compute, hop) and !std.mem.eql(u8, hop, wall));
}

test "codemode discovery: the first lookup is full, a later run's is compact, a fold resets" {
    var dedup: discovery.DiscoveryDedup = .{};
    const first = dedup.begin_run();
    try testing.expectEqual(discovery.Verdict.full, dedup.lookup(.signature, "read", first));
    // A repeat in the same run stays full: a script may compare the texts.
    try testing.expectEqual(discovery.Verdict.full, dedup.lookup(.signature, "read", first));
    const second = dedup.begin_run();
    try testing.expectEqual(discovery.Verdict.seen, dedup.lookup(.signature, "read", second));
    // signature and contract are separate lookups.
    try testing.expectEqual(discovery.Verdict.full, dedup.lookup(.contract, "read", second));
    dedup.reset_on_fold();
    const third = dedup.begin_run();
    try testing.expectEqual(discovery.Verdict.full, dedup.lookup(.signature, "read", third));
    const ref = try discovery.compact_ref(testing.allocator, .signature, "read");
    defer testing.allocator.free(ref);
    try testing.expect(std.mem.find(u8, ref, "{full=true}") != null);
}

/// A catalog with a read tool that no test calls.
const Catalog = struct {
    const TOOLS = [_]catalog_module.Tool{.{
        .name = "read",
        .description = "",
        .schema_json = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}}}",
        .effect = .read,
    }};

    fn catalog() catalog_module.Catalog {
        return .{
            .context = undefined,
            .vtable = &.{ .list = list, .start = start, .wait = wait },
        };
    }

    fn list(_: *anyopaque) []const catalog_module.Tool {
        return &TOOLS;
    }

    fn start(
        _: *anyopaque,
        _: []const u8,
        _: []const u8,
        _: catalog_module.StartOptions,
        _: *const std.atomic.Value(bool),
    ) catalog_module.StartError!catalog_module.CallId {
        return error.UnknownTool;
    }

    fn wait(
        _: *anyopaque,
        _: catalog_module.CallId,
        _: std.mem.Allocator,
    ) error{OutOfMemory}!catalog_module.Result {
        unreachable;
    }
};

test "codemode discovery: signature() of a session is compact in a later run until a fold" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var stop: std.atomic.Value(bool) = .init(false);
    var store: codemode.SessionStore = .{};
    defer store.deinit(testing.allocator);
    const options: codemode.Options = .{
        .stop = &stop,
        .io = testing.io,
        .session_store = &store,
        .store_allocator = testing.allocator,
    };
    const source = "return signature('read')";
    const full = try codemode.run(testing.allocator, arena, Catalog.catalog(), source, options);
    try testing.expect(!full.failed);
    try testing.expect(std.mem.find(u8, full.text, "tools.read(args:") != null);
    try testing.expect(std.mem.find(u8, full.text, "\nExample: text(tools.read{") != null);
    const compact = try codemode.run(testing.allocator, arena, Catalog.catalog(), source, options);
    try testing.expect(std.mem.find(u8, compact.text, "signature(\"read\"): unchanged") != null);
    try testing.expect(std.mem.find(u8, compact.text, "tools.read(args:") == null);
    const asked = try codemode.run(
        testing.allocator,
        arena,
        Catalog.catalog(),
        "return signature('read', {full=true})",
        options,
    );
    try testing.expectEqualStrings(full.text, asked.text);
    store.on_fold(testing.io);
    const after = try codemode.run(testing.allocator, arena, Catalog.catalog(), source, options);
    try testing.expectEqualStrings(full.text, after.text);
    // contract() keeps its data and gives the example as a field.
    const example = try codemode.run(
        testing.allocator,
        arena,
        Catalog.catalog(),
        "return contract('read').example",
        options,
    );
    try testing.expect(std.mem.startsWith(u8, example.text, "text(tools.read{"));
}

test "codemode discovery: a run without a session gives the full signature each time" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var stop: std.atomic.Value(bool) = .init(false);
    const source = "return signature('read')";
    const catalog = Catalog.catalog();
    const one = try codemode.run(testing.allocator, arena, catalog, source, .{ .stop = &stop });
    const two = try codemode.run(testing.allocator, arena, catalog, source, .{ .stop = &stop });
    try testing.expectEqualStrings(one.text, two.text);
    try testing.expect(std.mem.find(u8, one.text, "unchanged") == null);
    // Without a session the recorded text stays: no example line.
    try testing.expect(std.mem.find(u8, one.text, "Example:") == null);
}
