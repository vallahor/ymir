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
const AgentTool = @import("agent_tool.zig");
const context_budget = @import("context_budget.zig");
const agent_tools = @import("../agent/tools.zig");
const secret_mask = @import("../agent/secret_mask.zig");
const cap = @import("../harness/cap.zig");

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
    const got = try trim.fit(state.allocator(), input, .{ .bytes = 100 }, "");
    try testing.expectEqualStrings(input, got.whole);
}

test "codemode trim: a large array keeps the largest prefix of whole items" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const input = try big_array(arena, 1000);
    const max = 2000;
    const got = (try trim.fit_json(arena, input, .{ .bytes = max }, "/spill/x.txt")).?;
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
    const got = try trim.fit(arena, "[\"aaaaaaaaaa\",\"bbbbbbbbbb\"]", .{ .bytes = 10 }, "");
    const object = try envelope_of(arena, got.cut.json);
    try testing.expectEqual(@as(usize, 0), object.get("value").?.array.items.len);
    try testing.expectEqual(@as(usize, 2), int_field(object, "total_items"));
    // No item fits: the note names 0 of N and no slice from item 1 to 0.
    const note = object.get("note").?.string;
    try testing.expect(std.mem.startsWith(u8, note, "kept 0 of 2 items"));
    try testing.expect(std.mem.find(u8, note, "items 1 to") == null);
}

test "codemode trim: every budget gives valid JSON within it" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const input = try big_array(arena, 40);
    var max: usize = 400;
    while (max < input.len) : (max += 97) {
        const got = try trim.fit(arena, input, .{ .bytes = max }, "");
        try testing.expect(got.cut.json.len <= max);
        _ = try envelope_of(arena, got.cut.json);
    }
}

test "codemode trim: a pretty array whose compact form fits is whole, not cut" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const input = "[\n    1,\n    2,\n    3\n]";
    const got = try trim.fit(arena, input, .{ .bytes = 10 }, "");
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
    const got = (try trim.fit_json(arena, input, .{ .bytes = max }, "")).?;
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
        const got = (try trim.fit_json(arena, input, .{ .bytes = max }, "")).?;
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
    try testing.expect(try trim.fit_json(arena, input, .{ .bytes = 100 }, "") == null);
    const digits = "12345678901234567890";
    try testing.expect(try trim.fit_json(arena, digits, .{ .bytes = 5 }, "") == null);
    const max = 400;
    try testing.expect(input.len > max);
    const got = try trim.fit(arena, input, .{ .bytes = max }, "");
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
    const key = loop_brake.canonical_key("text(read{path='a'})");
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
    const key = loop_brake.canonical_key("edit{path='a', old='x', new='y'}");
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
    try testing.expectEqual(discovery.Verdict.full, dedup.lookup(.signature, "read", "T", first));
    // A repeat in the same run stays full: a script may compare the texts.
    try testing.expectEqual(discovery.Verdict.full, dedup.lookup(.signature, "read", "T", first));
    const second = dedup.begin_run();
    try testing.expectEqual(discovery.Verdict.seen, dedup.lookup(.signature, "read", "T", second));
    // signature and contract are separate lookups.
    try testing.expectEqual(discovery.Verdict.full, dedup.lookup(.contract, "read", "T", second));
    dedup.reset_on_fold();
    const third = dedup.begin_run();
    try testing.expectEqual(discovery.Verdict.full, dedup.lookup(.signature, "read", "T", third));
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
    try testing.expect(std.mem.find(u8, full.text, "read{path?:string") != null);
    try testing.expect(std.mem.find(u8, full.text, "\nExample: text(read{") != null);
    const compact = try codemode.run(testing.allocator, arena, Catalog.catalog(), source, options);
    try testing.expect(std.mem.find(u8, compact.text, "signature(\"read\"): unchanged") != null);
    try testing.expect(std.mem.find(u8, compact.text, "read{path?:string") == null);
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
    try testing.expect(std.mem.startsWith(u8, example.text, "text(read{"));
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

/// A catalog of read, edit, write and consult (an untimed wait). A call with fail=true fails;
/// the call named `slow` takes SLOW_MS. The result text is "NAME ARGS".
const Calls = struct {
    gpa: std.mem.Allocator,
    calls: std.ArrayList([]const u8) = .empty,
    slow: []const u8 = "",
    /// The schema of write; a test changes it to change signature('write').
    write_schema: []const u8 =
        "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}}}",
    list_buf: [4]catalog_module.Tool = undefined,

    const SLOW_MS = 1100;

    fn deinit(c: *Calls) void {
        for (c.calls.items) |call| c.gpa.free(call);
        c.calls.deinit(c.gpa);
    }

    fn catalog(c: *Calls) catalog_module.Catalog {
        return .{ .context = c, .vtable = &.{ .list = list, .start = start, .wait = wait } };
    }

    fn count(c: *const Calls, name: []const u8) usize {
        var n: usize = 0;
        for (c.calls.items) |call| {
            if (std.mem.startsWith(u8, call, name) and call.len > name.len and
                call[name.len] == ' ') n += 1;
        }
        return n;
    }

    fn list(context: *anyopaque) []const catalog_module.Tool {
        const c: *Calls = @ptrCast(@alignCast(context));
        c.list_buf = .{
            .{ .name = "read", .description = "", .schema_json = "{}", .effect = .read },
            .{ .name = "edit", .description = "", .schema_json = "{}", .effect = .write },
            .{ .name = "write", .description = "", .schema_json = c.write_schema, .effect = .write },
            .{ .name = "agent", .description = "", .schema_json = "{}", .effect = .read },
        };
        return &c.list_buf;
    }

    fn start(
        context: *anyopaque,
        name: []const u8,
        args_json: []const u8,
        _: catalog_module.StartOptions,
        _: *const std.atomic.Value(bool),
    ) catalog_module.StartError!catalog_module.CallId {
        const c: *Calls = @ptrCast(@alignCast(context));
        const call = try std.fmt.allocPrint(c.gpa, "{s} {s}", .{ name, args_json });
        errdefer c.gpa.free(call);
        try c.calls.append(c.gpa, call);
        return @fromBackingInt(@intCast(c.calls.items.len - 1));
    }

    fn wait(
        context: *anyopaque,
        id: catalog_module.CallId,
        arena: std.mem.Allocator,
    ) error{OutOfMemory}!catalog_module.Result {
        const c: *Calls = @ptrCast(@alignCast(context));
        const call = c.calls.items[@backingInt(id)];
        const name = call[0..std.mem.findScalar(u8, call, ' ').?];
        if (c.slow.len > 0 and std.mem.eql(u8, name, c.slow)) {
            testing.io.sleep(.fromMilliseconds(SLOW_MS), .awake) catch |err| switch (err) {
                error.Canceled => {},
            };
        }
        return .{
            .text = try arena.dupe(u8, call),
            .failed = std.mem.find(u8, call, "\"fail\":true") != null,
        };
    }
};

fn stream_in_pieces(tools: agent_tools.Tools, id: []const u8, args: []const u8) void {
    var index: usize = 0;
    while (index < args.len) : (index += 4) {
        _ = tools.stream(
            .{ .id = id, .name = "codemode", .args_json = args[index..@min(args.len, index + 4)] },
        );
    }
}

test "codemode loop brake: streamed runs count calls and 3rd identical runs nothing" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    var stop: std.atomic.Value(bool) = .init(false);
    var calls: Calls = .{ .gpa = testing.allocator };
    defer calls.deinit();
    var tool: AgentTool = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .catalog = calls.catalog(),
    };
    defer tool.deinit();
    const tools = tool.tools();
    const args = "{\"code\":\"write{path='b.txt', content='x', fail=true}\\nprint(1)\\n\"}";
    const ids = [_][]const u8{ "s1", "s2", "s3" };
    var texts: [3][]const u8 = undefined;
    for (ids, &texts, 0..) |id, *text, i| {
        stream_in_pieces(tools, id, args);
        const result = tools.run(
            state.allocator(),
            .{ .id = id, .name = "codemode", .args_json = args },
            &stop,
        );
        try testing.expect(result.is_error);
        text.* = result.text;
        // The first two calls are the streamed runs; their counts reach the brake.
        if (i < 2) try testing.expect(result.streamed);
    }
    try testing.expectEqualStrings(texts[0], texts[1]);
    try testing.expect(std.mem.find(u8, texts[2], loop_brake.REFUSED_HEAD) != null);
    try testing.expect(std.mem.find(u8, texts[2], "identical_error_loop") != null);
    try testing.expect(std.mem.find(u8, texts[2], "\nNext step: ") != null);
    // The brake armed before the 3rd call streamed: its write did not run early.
    try testing.expectEqual(@as(usize, 2), calls.count("write"));
}

test "codemode trim: a run and a streamed run get the call's own result limit" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var stop: std.atomic.Value(bool) = .init(false);
    var calls: Calls = .{ .gpa = testing.allocator };
    defer calls.deinit();
    var tool: AgentTool = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .catalog = calls.catalog(),
    };
    defer tool.deinit();
    const tools = tool.tools();
    const args = "{\"code\":\"text(string.rep('x', 60 * 1024))\\n\"}";
    // No budget is scoped here: only the call names its window.
    try testing.expectEqual(null, context_budget.active());
    for ([_]u64{ 200_000, 128_000 }) |window| {
        for ([_]bool{ false, true }) |streamed| {
            const call: agent_tools.Call = .{
                .id = try arena.print("{}-{d}", .{ streamed, window }),
                .name = "codemode",
                .args_json = args,
                .budget_inputs = .{ .context_window = window },
            };
            if (streamed) stream_in_pieces(tools, call.id, args);
            const result = tools.run(arena, call, &stop);
            try testing.expect(!result.is_error);
            const whole = std.mem.count(u8, result.text, "x") >= 60 * 1024;
            try testing.expectEqual(window == 200_000, whole);
            try testing.expectEqual(null, context_budget.active());
        }
    }
}

test "codemode loop brake: the same failing edit 3 times refuses the 3rd as an error loop" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    var stop: std.atomic.Value(bool) = .init(false);
    var calls: Calls = .{ .gpa = testing.allocator };
    defer calls.deinit();
    // The run's own result: an edit that failed changed no state.
    const failing = "edit{path='a', line=1, replace='y', fail=true}";
    const ran = try codemode.run(testing.allocator, state.allocator(), calls.catalog(), failing, .{
        .stop = &stop,
    });
    try testing.expect(ran.failed);
    try testing.expect(!ran.state_changed);
    try testing.expectEqual(@as(u32, 1), ran.tool_calls);
    const edited = try codemode.run(
        testing.allocator,
        state.allocator(),
        calls.catalog(),
        "edit{path='a', line=1, replace='y'}",
        .{ .stop = &stop },
    );
    try testing.expect(edited.state_changed);
    // The agent tool: 2 identical failures, then the refusal.
    var tool: AgentTool = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .catalog = calls.catalog(),
        .mode = .off,
    };
    defer tool.deinit();
    const tools = tool.tools();
    const args = "{\"code\":\"edit{path='a', line=1, replace='y', fail=true}\"}";
    const before = calls.count("edit");
    var last: agent_tools.Result = undefined;
    for ([_][]const u8{ "e1", "e2", "e3" }) |id| {
        const call: agent_tools.Call = .{ .id = id, .name = "codemode", .args_json = args };
        last = tools.run(state.allocator(), call, &stop);
        try testing.expect(last.is_error);
    }
    try testing.expect(std.mem.find(u8, last.text, "identical_error_loop") != null);
    try testing.expectEqual(before + 2, calls.count("edit"));
}

test "codemode loop brake: the same read miss with output 3 times is an error loop" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    var stop: std.atomic.Value(bool) = .init(false);
    var calls: Calls = .{ .gpa = testing.allocator };
    defer calls.deinit();
    // The run's own result: the read miss is in the text, not in the error flag.
    const missing = "text(read{path='a'})\ntext(read{path='missing', fail=true})";
    const ran = try codemode.run(testing.allocator, state.allocator(), calls.catalog(), missing, .{
        .stop = &stop,
    });
    try testing.expect(!ran.failed);
    try testing.expectEqual(.read_miss, ran.unflagged);
    try testing.expect(codemode.brake_outcome(ran).failed);
    var tool: AgentTool = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .catalog = calls.catalog(),
        .mode = .off,
    };
    defer tool.deinit();
    const tools = tool.tools();
    const args = "{\"code\":\"text(read{path='a'})\\ntext(read{path='missing', fail=true})\"}";
    var last: agent_tools.Result = undefined;
    for ([_][]const u8{ "m1", "m2", "m3" }) |id| {
        const call: agent_tools.Call = .{ .id = id, .name = "codemode", .args_json = args };
        last = tools.run(state.allocator(), call, &stop);
    }
    // The refusal names the failing call, not "nothing changed".
    try testing.expect(std.mem.find(u8, last.text, loop_brake.REFUSED_HEAD) != null);
    try testing.expect(std.mem.find(u8, last.text, "identical_error_loop") != null);
}

test "codemode timeout: an untimed wait past the deadline is no tool_hop; a timed one is" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    var stop: std.atomic.Value(bool) = .init(false);
    var calls: Calls = .{ .gpa = testing.allocator, .slow = "agent" };
    defer calls.deinit();
    const options: codemode.Options = .{ .stop = &stop, .io = testing.io, .timeout_ms = 1000 };
    // agent waits past the first deadline; the deadline moves by its wait; the Lua loop
    calls.slow = "read";
    const timed = try codemode.run(
        testing.allocator,
        state.allocator(),
        calls.catalog(),
        "read{path='a'}\nwhile true do end",
        options,
    );
    try testing.expect(std.mem.find(u8, timed.text, "(tool_hop)") != null);
}

test "codemode timeout: agent.status past the deadline is a tool_hop" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    var stop: std.atomic.Value(bool) = .init(false);
    var calls: Calls = .{ .gpa = testing.allocator, .slow = "agent" };
    defer calls.deinit();
    const options: codemode.Options = .{ .stop = &stop, .io = testing.io, .timeout_ms = 1000 };
    const sources = [_][]const u8{
        "agent.status{}\nwhile true do end",
    };
    for (sources) |source| {
        const timed = try codemode.run(
            testing.allocator,
            state.allocator(),
            calls.catalog(),
            source,
            options,
        );
        errdefer std.debug.print("{s}\n{s}\n", .{ source, timed.text });
        try testing.expectEqual(1, calls.count("agent"));
        try testing.expect(std.mem.startsWith(u8, timed.text, "[stopped]\ntimed out after 1 s"));
        try testing.expect(std.mem.find(u8, timed.text, "(tool_hop)") != null);
        calls.deinit();
        calls.calls = .empty;
    }
}

test "codemode trim: a secret in a cut JSON string is masked whole and the cut stays JSON" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const secret = "Zq7xK9pLmW3vT8rYb2Nc";
    var known: secret_mask.Known = .{};
    defer known.deinit(testing.allocator);
    try known.add(testing.allocator, secret, "TEST_TOKEN");
    known.sort();
    // One JSON string of many secrets, over the tool limit: any cut lands near one.
    var text: std.ArrayList(u8) = .empty;
    while (text.items.len < 2 * cap.CAP) try text.appendSlice(arena, "x " ++ secret ++ " y\n");
    const input = try std.json.Stringify.valueAlloc(arena, text.items, .{});
    const shown = try AgentTool.fit_shown(arena, input, .standard, &known, "");
    try testing.expect(!shown.complete);
    try testing.expect(shown.text.len <= cap.CAP);
    _ = try envelope_of(arena, shown.text);
    // No part of the secret stays: not the whole, not a prefix at the cut.
    try testing.expect(std.mem.find(u8, shown.text, secret[0..4]) == null);
    // The agent's mask finds nothing more: no count line ends the JSON.
    const again = try secret_mask.mask(arena, shown.text, &known);
    try testing.expectEqual(@as(u32, 0), again.count);
    // An array of such strings keeps whole items, masked.
    var items: std.ArrayList(u8) = .empty;
    try items.append(arena, '[');
    var i: usize = 0;
    while (items.items.len < 2 * cap.CAP) : (i += 1) {
        if (i > 0) try items.append(arena, ',');
        try items.print(arena, "\"{d} {s}\"", .{ i, secret });
    }
    try items.append(arena, ']');
    const array = try AgentTool.fit_shown(arena, items.items, .standard, &known, "");
    try testing.expect(std.mem.find(u8, array.text, secret[0..4]) == null);
    const object = try envelope_of(arena, array.text);
    try testing.expectEqualStrings("array", object.get("kind").?.string);
}

test "codemode trim: pretty JSON within the bytes but over the lines shows whole and compact" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var pretty: std.ArrayList(u8) = .empty;
    try pretty.appendSlice(arena, "[\n");
    for (0..cap.OUT_LINES + 10) |i| {
        try pretty.print(arena, "{s}{d}\n", .{ if (i > 0) "," else "", i });
    }
    try pretty.append(arena, ']');
    try testing.expect(pretty.items.len < cap.CAP);
    const shown = try AgentTool.fit_shown(arena, pretty.items, .standard, null, "");
    try testing.expect(shown.complete);
    try testing.expect(std.mem.findScalar(u8, shown.text, '\n') == null);
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, shown.text, .{});
    try testing.expectEqual(@as(usize, cap.OUT_LINES + 10), value.array.items.len);
}

test "codemode trim: JSON nested deeper than DEPTH_MAX is cut as text, without a parse" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    for ([_]usize{ trim.DEPTH_MAX + 1, 200, 50_000 }) |depth| {
        const input = try arena.alloc(u8, 2 * depth);
        @memset(input[0..depth], '[');
        @memset(input[depth..], ']');
        try testing.expect(!trim.maybe_json(input));
        try testing.expect(try trim.fit_json(arena, input, .{ .bytes = 1000 }, "") == null);
        const got = try trim.fit(arena, input, .{ .bytes = 1000 }, "");
        switch (got) {
            // A short input fits as it is.
            .whole => |whole| try testing.expectEqualStrings(input, whole),
            .cut => |cut| {
                try testing.expect(input.len > 1000);
                try testing.expectEqual(trim.TruncatedKind.text, cut.envelope.kind);
                try testing.expect(cut.json.len <= 1000);
                _ = try envelope_of(arena, cut.json);
            },
        }
        const shown = try AgentTool.fit_shown(arena, input, .standard, null, "");
        try testing.expect(shown.text.len > 0);
    }
    // At DEPTH_MAX the input is JSON; brackets inside a string do not count.
    const at_max = try arena.alloc(u8, 2 * trim.DEPTH_MAX);
    @memset(at_max[0..trim.DEPTH_MAX], '[');
    @memset(at_max[trim.DEPTH_MAX..], ']');
    try testing.expect(trim.maybe_json(at_max));
    const quoted_brackets =
        "[\"[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[\"]";
    try testing.expect(trim.maybe_json(quoted_brackets));
}

test "codemode discovery: a changed text is full again after fold or schema edit" {
    var dedup: discovery.DiscoveryDedup = .{};
    const first = dedup.begin_run();
    try testing.expectEqual(discovery.Verdict.full, dedup.lookup(.signature, "read", "A", first));
    const second = dedup.begin_run();
    try testing.expectEqual(discovery.Verdict.seen, dedup.lookup(.signature, "read", "A", second));
    // The schema changed: the new text shows in full, then it is the one seen.
    try testing.expectEqual(discovery.Verdict.full, dedup.lookup(.signature, "read", "B", second));
    const third = dedup.begin_run();
    try testing.expectEqual(discovery.Verdict.seen, dedup.lookup(.signature, "read", "B", third));

    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var stop: std.atomic.Value(bool) = .init(false);
    var calls: Calls = .{ .gpa = testing.allocator };
    defer calls.deinit();
    var store: codemode.SessionStore = .{};
    defer store.deinit(testing.allocator);
    const options: codemode.Options = .{
        .stop = &stop,
        .io = testing.io,
        .session_store = &store,
        .store_allocator = testing.allocator,
    };
    const bare_source = "return signature('write')";
    const unchanged_msg = "signature(\"write\"): unchanged";
    const initial = try codemode.run(
        testing.allocator,
        arena,
        calls.catalog(),
        bare_source,
        options,
    );
    try testing.expect(std.mem.find(u8, initial.text, "\nExample: write{") != null);
    const again = try codemode.run(
        testing.allocator,
        arena,
        calls.catalog(),
        bare_source,
        options,
    );
    try testing.expect(std.mem.find(u8, again.text, unchanged_msg) != null);
    store.on_fold(testing.io);
    const bare = try codemode.run(
        testing.allocator,
        arena,
        calls.catalog(),
        bare_source,
        options,
    );
    try testing.expect(std.mem.find(u8, bare.text, "\nExample: write{") != null);
    const after_bare = try codemode.run(
        testing.allocator,
        arena,
        calls.catalog(),
        bare_source,
        options,
    );
    try testing.expect(std.mem.find(u8, after_bare.text, unchanged_msg) != null);

    // The schema changed mid-session: signature() is full again.
    calls.write_schema =
        "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}," ++
        "\"append\":{\"type\":\"string\"}}}";
    const changed = try codemode.run(
        testing.allocator,
        arena,
        calls.catalog(),
        bare_source,
        options,
    );
    try testing.expect(std.mem.find(u8, changed.text, "unchanged") == null);
    try testing.expect(std.mem.find(u8, changed.text, "append") != null);
}

fn codemode_call(id: []const u8, args_json: []const u8) agent_tools.Call {
    return .{ .id = id, .name = "codemode", .args_json = args_json };
}

test "codemode params: the call's params JSON is the Lua global params before the code runs" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var stop: std.atomic.Value(bool) = .init(false);
    var calls: Calls = .{ .gpa = testing.allocator };
    defer calls.deinit();
    var tool: AgentTool = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .catalog = calls.catalog(),
        .mode = .off,
    };
    defer tool.deinit();
    const tools = tool.tools();
    const code =
        \\text(params.o.list[2] .. ' ' .. params.o.inner.name .. ' ' ..
        \\ math.type(params.n) .. ' ' .. params.n .. ' ' .. params.x .. ' ' ..
        \\ params.yes .. ' ' .. params.no .. ' ' .. #params.o.list)
    ;
    const nested = try arena.print(
        "{{\"code\":{f},\"params\":{{\"o\":{{\"list\":[1,\"two\",3]," ++
            "\"inner\":{{\"name\":\"deep\"}}}},\"n\":42,\"x\":1.5,\"yes\":true,\"no\":false}}}}",
        .{std.json.fmt(code, .{})},
    );
    const object = tools.run(arena, codemode_call("p1", nested), &stop);
    try testing.expect(!object.is_error);
    try testing.expectEqualStrings("two deep integer 42 1.5 true false 3", object.text);
    // An array and a string are params too.
    const array_args =
        "{\"code\":\"text(#params .. ' ' .. params[3])\",\"params\":[\"a\",\"b\",7]}";
    const array = tools.run(arena, codemode_call("p2", array_args), &stop);
    try testing.expectEqualStrings("3 7", array.text);
    const text_args = "{\"code\":\"text(params)\",\"params\":\"plain\"}";
    const plain = tools.run(arena, codemode_call("p3", text_args), &stop);
    try testing.expectEqualStrings("plain", plain.text);
    // A code-only call has no params.
    const bare = "{\"code\":\"text(fmt('%s', params))\"}";
    const none = tools.run(arena, codemode_call("p4", bare), &stop);
    try testing.expectEqualStrings("nil", none.text);
}

test "codemode params: params nested past the depth limit are refused before a parse" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var stop: std.atomic.Value(bool) = .init(false);
    var calls: Calls = .{ .gpa = testing.allocator };
    defer calls.deinit();
    var tool: AgentTool = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .catalog = calls.catalog(),
        .mode = .off,
    };
    defer tool.deinit();
    const depth = 50_000;
    var args: std.ArrayList(u8) = .empty;
    try args.appendSlice(arena, "{\"code\":\"text('x')\",\"params\":");
    try args.appendNTimes(arena, '[', depth);
    try args.appendNTimes(arena, ']', depth);
    try args.append(arena, '}');
    const result = tool.tools().run(arena, codemode_call("d1", args.items), &stop);
    try testing.expect(result.is_error);
    try testing.expectEqualStrings(AgentTool.PARAMS_TOO_DEEP, result.text);
    try testing.expectEqual(@as(usize, 0), calls.calls.items.len);
}

test "codemode loop brake: the same script with other params is another call" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var stop: std.atomic.Value(bool) = .init(false);
    var calls: Calls = .{ .gpa = testing.allocator };
    defer calls.deinit();
    var tool: AgentTool = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .catalog = calls.catalog(),
        .mode = .off,
    };
    defer tool.deinit();
    const tools = tool.tools();
    const code = "text(read{path='a'})";
    // The same result 3 times, each with other params: all run.
    for ([_][]const u8{ "1", "2", "3" }) |n| {
        const args = try arena.print("{{\"code\":\"{s}\",\"params\":{{\"i\":{s}}}}}", .{ code, n });
        const result = tools.run(arena, codemode_call("b1", args), &stop);
        try testing.expect(!result.is_error);
    }
    try testing.expectEqual(@as(usize, 3), calls.count("read"));
    // The same script with the same params: the 3rd call is refused and runs nothing.
    const same = "{\"code\":\"" ++ code ++ "\",\"params\":{\"i\":9}}";
    for (0..2) |_| {
        const result = tools.run(arena, codemode_call("b2", same), &stop);
        try testing.expect(!result.is_error);
    }
    const refused = tools.run(arena, codemode_call("b3", same), &stop);
    try testing.expect(refused.is_error);
    try testing.expect(std.mem.startsWith(u8, refused.text, "[" ++ loop_brake.REFUSED_HEAD));
    try testing.expectEqual(@as(usize, 5), calls.count("read"));
}

/// A read gate that refuses every path under `secret/`.
fn gate_secret(
    _: *anyopaque,
    _: std.mem.Allocator,
    _: []const u8,
    args_json: []const u8,
    _: u32,
) std.mem.Allocator.Error!codemode.GateCheck {
    const refused = std.mem.find(u8, args_json, "secret/") != null;
    return .{ .refused = if (refused) "refused by rule \"deny read secret/*\"" else "" };
}

/// A gate with the lock of a listing: it refuses every `ls`.
fn gate_listing_lock(
    _: *anyopaque,
    _: std.mem.Allocator,
    tool_name: []const u8,
    _: []const u8,
    _: u32,
) std.mem.Allocator.Error!codemode.GateCheck {
    const listing = std.mem.eql(u8, tool_name, "ls");
    return .{ .refused = if (listing) "Blocked by a hard lock: ls on /" else "" };
}

test "codemode facts: disk_free asks the gate for a read of the path, not for a listing" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var stop: std.atomic.Value(bool) = .init(false);
    var calls: Calls = .{ .gpa = testing.allocator };
    defer calls.deinit();
    var context: u8 = 0;
    const free = try codemode.run(
        testing.allocator,
        arena,
        calls.catalog(),
        "text(disk_free{path='/'}.total_bytes > 0)",
        .{
            .stop = &stop,
            .io = testing.io,
            .root = "/",
            .gate = .{ .context = &context, .check = gate_listing_lock },
        },
    );
    errdefer std.debug.print("{s}\n", .{free.text});
    try testing.expect(!free.failed);
    try testing.expectEqualStrings("true", free.text);
}

test "codemode facts: stat of a file, a folder, a missing and a refused path; disk_free" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.createDirPath(testing.io, "secret");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/a.txt", .data = "hello" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "secret/x", .data = "k" });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var stop: std.atomic.Value(bool) = .init(false);
    var calls: Calls = .{ .gpa = testing.allocator };
    defer calls.deinit();
    var context: u8 = 0;
    const options: codemode.Options = .{
        .stop = &stop,
        .io = testing.io,
        .root = root,
        .gate = .{ .context = &context, .check = gate_secret },
    };
    const script =
        \\local f = stat{path='src/a.txt'}
        \\local d = stat('src')
        \\local m = stat{path='src/gone.txt'}
        \\local ok, e = pcall(stat, {path='secret/x'})
        \\text(f.kind, f.size, f.is_file, f.mtime_ns > 0, d.kind, d.is_dir,
        \\  m.exists, m.is_file, f.found, m.found, ok, string.find(e, 'deny read', 1, true) ~= nil)
    ;
    const facts = try codemode.run(testing.allocator, arena, calls.catalog(), script, options);
    try testing.expect(!facts.failed);
    try testing.expectEqualStrings(
        "file 5 true true dir true false false true false false true",
        facts.text,
    );
    const disk =
        \\local df = disk_free{}
        \\local sub = disk_free('src')
        \\text(df.free_bytes > 0, df.total_bytes >= df.free_bytes, sub.total_bytes > 0)
    ;
    const free = try codemode.run(testing.allocator, arena, calls.catalog(), disk, options);
    try testing.expect(!free.failed);
    try testing.expectEqualStrings("true true true", free.text);
    const refused = try codemode.run(
        testing.allocator,
        arena,
        calls.catalog(),
        "disk_free{path='secret/x'}",
        options,
    );
    try testing.expect(refused.failed);
}

test "codemode facts: signature and contract know stat and disk_free" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var stop: std.atomic.Value(bool) = .init(false);
    var calls: Calls = .{ .gpa = testing.allocator };
    defer calls.deinit();
    const script =
        \\local c = contract('disk_free')
        \\text(string.find(signature('stat'), 'mtime_ns', 1, true) ~= nil, c ~= nil)
    ;
    const options: codemode.Options = .{ .stop = &stop, .io = testing.io };
    const result = try codemode.run(testing.allocator, arena, calls.catalog(), script, options);
    try testing.expectEqualStrings("true true", result.text);
}

/// A standalone tool whose result is JSON over the tool limit, with an image in its details.
const BigJson = struct {
    const DETAILS = "{\"images\":[{\"mime\":\"image/png\",\"data\":\"iVBORw0KGgo=\"}]}";

    fn run(
        _: *anyopaque,
        arena: std.mem.Allocator,
        call: agent_tools.Call,
        _: *const std.atomic.Value(bool),
    ) agent_tools.Result {
        if (std.mem.eql(u8, call.name, "plain")) {
            const text = arena.alloc(u8, 2 * cap.CAP) catch return .{ .text = "oom" };
            @memset(text, 'x');
            return .{ .text = text, .details = DETAILS };
        }
        const json = big_array(arena, 2 * cap.CAP / ITEM.len) catch return .{ .text = "oom" };
        return .{ .text = json, .details = DETAILS };
    }
};

test "codemode trim: a standalone tool's JSON over the limit is a masked envelope; media stay" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var stop: std.atomic.Value(bool) = .init(false);
    var vtable = agent_tools.Tools.none.vtable.*;
    vtable.run = BigJson.run;
    var context: u8 = 0;
    const tools: agent_tools.Tools = .{ .context = &context, .vtable = &vtable };
    const result = tools.run(arena, .{ .id = "t1", .name = "find", .args_json = "{}" }, &stop);
    try testing.expect(result.text.len <= cap.CAP);
    const object = try envelope_of(arena, result.text);
    try testing.expectEqualStrings("array", object.get("kind").?.string);
    try testing.expectEqualStrings(BigJson.DETAILS, result.details);
    try testing.expect(!result.is_error);
    // Plain text keeps its own tool's cut: the shaper leaves it as it is.
    const plain = tools.run(arena, .{ .id = "t2", .name = "plain", .args_json = "{}" }, &stop);
    try testing.expectEqual(@as(usize, 2 * cap.CAP), plain.text.len);
    try testing.expectEqualStrings(BigJson.DETAILS, plain.details);
    // Known secrets are masked whole inside the envelope.
    const secret = "Zq7xK9pLmW3vT8rYb2Nc";
    var known: secret_mask.Known = .{};
    defer known.deinit(testing.allocator);
    try known.add(testing.allocator, secret, "TEST_TOKEN");
    known.sort();
    var items: std.ArrayList(u8) = .empty;
    try items.append(arena, '[');
    var i: usize = 0;
    while (items.items.len < 2 * cap.CAP) : (i += 1) {
        if (i > 0) try items.append(arena, ',');
        try items.print(arena, "\"{d} {s}\"", .{ i, secret });
    }
    try items.append(arena, ']');
    const raw: agent_tools.Result = .{ .text = items.items, .details = BigJson.DETAILS };
    const masked = agent_tools.shaped(arena, raw, &known, "");
    try testing.expect(std.mem.find(u8, masked.text, secret[0..4]) == null);
    _ = try envelope_of(arena, masked.text);
    try testing.expectEqualStrings(BigJson.DETAILS, masked.details);
}

/// Standalone tools for the cut: `straddle` gives one JSON string with a known secret across
/// the tool limit; `info` gives log text that starts with `[`; `codemode` gives big JSON.
const Standalone = struct {
    const SECRET = "Zq7xK9pLmW3vT8rYb2Nc";

    fn run(
        _: *anyopaque,
        arena: std.mem.Allocator,
        call: agent_tools.Call,
        _: *const std.atomic.Value(bool),
    ) agent_tools.Result {
        return .{ .text = text_of(arena, call.name) catch "oom", .details = BigJson.DETAILS };
    }

    fn text_of(arena: std.mem.Allocator, name: []const u8) ![]const u8 {
        if (std.mem.eql(u8, name, "info")) {
            const text = try arena.alloc(u8, 2 * cap.CAP);
            @memset(text, 'x');
            @memcpy(text[0..7], "[INFO] ");
            return text;
        }
        if (std.mem.eql(u8, name, "codemode")) return big_array(arena, 2 * cap.CAP / ITEM.len);
        // ["xx…<secret>…xx"]: the secret starts a few bytes before the tool limit.
        const text = try arena.alloc(u8, 2 * cap.CAP);
        @memset(text, 'x');
        text[0] = '[';
        text[1] = '"';
        @memcpy(text[cap.CAP - 6 ..][0..SECRET.len], SECRET);
        text[text.len - 2] = '"';
        text[text.len - 1] = ']';
        return text;
    }
};

test "codemode trim: a standalone call masks its known secrets whole before the cut" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var stop: std.atomic.Value(bool) = .init(false);
    var vtable = agent_tools.Tools.none.vtable.*;
    vtable.run = Standalone.run;
    var context: u8 = 0;
    const tools: agent_tools.Tools = .{ .context = &context, .vtable = &vtable };
    var known: secret_mask.Known = .{};
    defer known.deinit(testing.allocator);
    try known.add(testing.allocator, Standalone.SECRET, "TEST_TOKEN");
    known.sort();
    const call: agent_tools.Call = .{
        .id = "s1",
        .name = "find",
        .args_json = "{}",
        .secrets = &known,
    };
    const result = tools.run(arena, call, &stop);
    try testing.expect(result.text.len <= cap.CAP);
    try testing.expect(std.mem.find(u8, result.text, Standalone.SECRET[0..4]) == null);
    _ = try envelope_of(arena, result.text);
    try testing.expectEqualStrings(BigJson.DETAILS, result.details);
}

test "codemode trim: standalone text that is no JSON, and codemode's own result, stay as given" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var stop: std.atomic.Value(bool) = .init(false);
    var vtable = agent_tools.Tools.none.vtable.*;
    vtable.run = Standalone.run;
    var context: u8 = 0;
    const tools: agent_tools.Tools = .{ .context = &context, .vtable = &vtable };
    const info = tools.run(arena, .{ .id = "i1", .name = "info", .args_json = "{}" }, &stop);
    try testing.expectEqual(@as(usize, 2 * cap.CAP), info.text.len);
    try testing.expect(std.mem.startsWith(u8, info.text, "[INFO] xxx"));
    const direct = agent_tools.shaped(arena, .{ .text = info.text }, null, "");
    try testing.expectEqualStrings(info.text, direct.text);
    const own = tools.run(arena, .{ .id = "c1", .name = "codemode", .args_json = "{}" }, &stop);
    try testing.expect(own.text.len > cap.CAP);
    try testing.expectEqual('[', own.text[0]);
}

test "codemode discovery: contract dedup, alias dedup, synthesized MCP example, and snippet caps" {
    const McpCatalog = struct {
        const TOOLS = [_]catalog_module.Tool{
            .{
                .name = "read",
                .description = "",
                .schema_json = "{\"type\":\"object\",\"properties\":" ++
                    "{\"path\":{\"type\":\"string\"}},\"required\":[\"path\"]}",
                .effect = .read,
            },
            .{
                .name = "mcp_issue_create",
                .description = "",
                .schema_json = "{\"type\":\"object\",\"properties\":" ++
                    "{\"title\":{\"type\":\"string\"},\"priority\":{\"type\":\"integer\"}}," ++
                    "\"required\":[\"title\",\"priority\"]}",
                .effect = .write,
            },
        };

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

    const help = @import("help.zig");
    for (help.EXAMPLES.values()) |ex| {
        try testing.expect(ex.len > 0 and ex.len <= 160);
    }

    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var stop: std.atomic.Value(bool) = .init(false);
    var store: codemode.SessionStore = .{};
    defer store.deinit(testing.allocator);
    const opts: codemode.Options = .{
        .stop = &stop,
        .io = testing.io,
        .session_store = &store,
        .store_allocator = testing.allocator,
    };

    // contract() deduplicates across runs and supports {full=true} and fold reset.
    const c1 = try codemode.run(
        testing.allocator,
        arena,
        McpCatalog.catalog(),
        "text(contract('read'))",
        opts,
    );
    try testing.expect(std.mem.find(u8, c1.text, "Example: text(read{") != null);
    const c2 = try codemode.run(
        testing.allocator,
        arena,
        McpCatalog.catalog(),
        "text(contract('read'))",
        opts,
    );
    try testing.expect(std.mem.find(u8, c2.text, "contract(\"read\"): unchanged") != null);
    const c_full = try codemode.run(
        testing.allocator,
        arena,
        McpCatalog.catalog(),
        "text(contract('read', {full=true}))",
        opts,
    );
    try testing.expectEqualStrings(c1.text, c_full.text);

    // SIGNATURE_ALIAS shares one dedup slot (re.find -> re).
    const r1 = try codemode.run(
        testing.allocator,
        arena,
        McpCatalog.catalog(),
        "return signature('re.find')",
        opts,
    );
    try testing.expect(std.mem.find(u8, r1.text, "\nExample: local m = re.match(") != null);
    const r2 = try codemode.run(
        testing.allocator,
        arena,
        McpCatalog.catalog(),
        "return signature('re')",
        opts,
    );
    try testing.expect(std.mem.find(u8, r2.text, "signature(\"re\"): unchanged") != null);

    // MCP / catalog tools not in help.EXAMPLES get a synthesized Example from required fields.
    const mcp_sig = try codemode.run(
        testing.allocator,
        arena,
        McpCatalog.catalog(),
        "return signature('mcp_issue_create')",
        opts,
    );
    try testing.expect(mcp_sig.text.len <= 500);
    try testing.expect(
        std.mem.find(
            u8,
            mcp_sig.text,
            "Example: text(mcp_issue_create{title=\"...\", priority=1})",
        ) != null,
    );

    // Core helpers stay concise (<= 500 chars) with copy-paste examples in a session.
    const helpers_list = [_][]const u8{
        "stat", "disk_free", "lines", "procs",
    };
    for (helpers_list) |hname| {
        const script = try arena.print("return signature('{s}')", .{hname});
        const sig = try codemode.run(testing.allocator, arena, McpCatalog.catalog(), script, opts);
        try testing.expect(!sig.failed);
        try testing.expect(sig.text.len <= 500);
        try testing.expect(std.mem.find(u8, sig.text, "\nExample: ") != null);
    }
}

test "codemode error-as-prompt: syntax, session compute_lua timeout, and plain trim" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var stop: std.atomic.Value(bool) = .init(false);
    var store: codemode.SessionStore = .{};
    defer store.deinit(testing.allocator);
    const opts: codemode.Options = .{
        .stop = &stop,
        .io = testing.io,
        .session_store = &store,
        .store_allocator = testing.allocator,
        .timeout_ms = 1000,
    };

    const syn = try codemode.run(
        testing.allocator,
        arena,
        Catalog.catalog(),
        "const x = 1\nreturn x",
        opts,
    );
    try testing.expect(syn.failed);
    try testing.expect(std.mem.find(u8, syn.text, "Error: Lua syntax error") != null);
    try testing.expect(
        std.mem.find(u8, syn.text, "Next step: declare variables with local") != null,
    );

    // Session compute_lua timeout includes Error: and Next step: lines.
    const timed = try codemode.run(
        testing.allocator,
        arena,
        Catalog.catalog(),
        "while true do end",
        opts,
    );
    try testing.expect(timed.failed);
    try testing.expect(std.mem.find(u8, timed.text, "Error: the script's own Lua") != null);
    try testing.expect(std.mem.find(u8, timed.text, "(compute_lua)") != null);
    try testing.expect(std.mem.find(u8, timed.text, "\nNext step: ") != null);

    // Plain-text window truncation includes Next step Lua slicing/filtering guidance within budget.
    var raw: std.ArrayList(u8) = .empty;
    while (raw.items.len < 20 * 1024) {
        try raw.appendSlice(arena, "log line 0123456789abcdef0123456789abcdef\n");
    }
    const with_spill = try trim.fit_for_window(arena, raw.items, 32_768, .raw, "/spill/out.txt");
    try testing.expect(with_spill == .cut);
    try testing.expect(std.mem.find(u8, with_spill.cut.json, "Next step: filter in Lua") != null);
    try testing.expect(std.mem.find(u8, with_spill.cut.json, "/spill/out.txt") != null);

    const no_spill = try trim.fit_for_window(arena, raw.items, 32_768, .raw, "");
    try testing.expect(no_spill == .cut);
    try testing.expect(
        std.mem.find(u8, no_spill.cut.json, "Next step: filter or project in Lua") != null,
    );
}
