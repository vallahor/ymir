const std = @import("std");
const state_file = @import("state.zig");
const drafts = @import("drafts.zig");

const testing = std.testing;
const gpa = testing.allocator;
const State = state_file.State;

fn new_state() State {
    return state_file.defaults(.{});
}

fn key_name(buffer: []u8, comptime format: []const u8, args: anytype) []const u8 {
    return std.mem.print(buffer, format, args) catch unreachable;
}

test "state drafts: put, get and remove" {
    var s = new_state();
    defer s.deinit(gpa);
    try testing.expect(try drafts.put(gpa, &s, "/s/a.jsonl", "hello", 3, 10));
    var draft = drafts.get(&s, "/s/a.jsonl").?;
    try testing.expectEqualStrings("hello", draft.text);
    try testing.expectEqual(3, draft.caret);
    // Same text and caret: nothing to save.
    try testing.expect(!try drafts.put(gpa, &s, "/s/a.jsonl", "hello", 3, 11));
    try testing.expect(try drafts.put(gpa, &s, "/s/a.jsonl", "hello!", 6, 12));
    draft = drafts.get(&s, "/s/a.jsonl").?;
    try testing.expectEqualStrings("hello!", draft.text);
    try testing.expectEqual(12, draft.at);
    // An empty draft removes the key.
    try testing.expect(try drafts.put(gpa, &s, "/s/a.jsonl", "", 0, 13));
    try testing.expect(drafts.get(&s, "/s/a.jsonl") == null);
    try testing.expectEqual(0, s.drafts.items.len);
    // Blank is empty; nothing was there.
    try testing.expect(!try drafts.put(gpa, &s, "/s/a.jsonl", "  \n ", 0, 14));
    // No key, no draft.
    try testing.expect(!try drafts.put(gpa, &s, "", "x", 0, 15));
    try testing.expectEqual(0, s.drafts.items.len);
}

test "state drafts: the caret is clamped to a code point start" {
    var s = new_state();
    defer s.deinit(gpa);
    _ = try drafts.put(gpa, &s, "k", "ção", 99, 1);
    try testing.expectEqual("ção".len, drafts.get(&s, "k").?.caret);
    // Inside the 2-byte ç: back to a code point start.
    _ = try drafts.put(gpa, &s, "k", "ção", 1, 2);
    try testing.expectEqual(0, drafts.get(&s, "k").?.caret);
    _ = try drafts.put(gpa, &s, "k", "ab", -4, 3);
    try testing.expectEqual(0, drafts.get(&s, "k").?.caret);
}

test "state drafts: a text over the size limit is refused, and the saved draft stays" {
    var s = new_state();
    defer s.deinit(gpa);
    const long = try repeat(gpa, "a", drafts.DRAFT_MAX_BYTES + 1);
    defer gpa.free(long);
    _ = try drafts.put(gpa, &s, "k", long[1..], 0, 1);
    try testing.expectError(error.DraftTooLong, drafts.put(gpa, &s, "k", long, 0, 2));
    try testing.expectEqual(drafts.DRAFT_MAX_BYTES, drafts.get(&s, "k").?.text.len);
}

test "state drafts: at the count limit a new draft is refused and nothing goes" {
    var s = new_state();
    defer s.deinit(gpa);
    var buffer: [16]u8 = undefined;
    try testing.expectEqual(200, drafts.DRAFTS_MAX);
    for (0..drafts.DRAFTS_MAX) |i| {
        _ = try drafts.put(gpa, &s, key_name(&buffer, "k{d}", .{i}), "x", 0, @intCast(100 + i));
    }
    try testing.expectError(error.DraftCountFull, drafts.put(gpa, &s, "new", "z", 0, 501));
    try testing.expectEqual(drafts.DRAFTS_MAX, s.drafts.items.len);
    try testing.expectEqualStrings("x", drafts.get(&s, "k0").?.text);
    // A saved draft still changes, and a discard makes room.
    try testing.expect(try drafts.put(gpa, &s, "k0", "longer", 0, 502));
    try testing.expect(try drafts.put(gpa, &s, "k1", "", 0, 503));
    try testing.expect(try drafts.put(gpa, &s, "new", "z", 0, 504));
    try testing.expectEqual(drafts.DRAFTS_MAX, s.drafts.items.len);
}

test "state drafts: the key is the session file, else new and the project" {
    const file_key = try drafts.key_of(gpa, "/s/a.jsonl", "/p");
    defer gpa.free(file_key);
    try testing.expectEqualStrings("/s/a.jsonl", file_key);
    const new_key = try drafts.key_of(gpa, "", "/p");
    defer gpa.free(new_key);
    try testing.expectEqualStrings("new:/p", new_key);
    try testing.expect(drafts.is_new_key("new:/p"));
    try testing.expect(!drafts.is_new_key("/s/a.jsonl"));
}

test "state drafts: a round trip keeps text, caret and age" {
    var s = new_state();
    defer s.deinit(gpa);
    const text = "line1\nline \"2\" ção 😀\t\\";
    _ = try drafts.put(gpa, &s, "/s/ção 😀.jsonl", text, 7, 1700000000123);
    _ = try drafts.put(gpa, &s, "new:/p", "x", 0, 5);
    const data = try state_file.marshal(gpa, &s);
    defer gpa.free(data);
    var got = try state_file.parse(gpa, data, .{});
    defer got.deinit(gpa);
    try testing.expectEqual(2, got.drafts.items.len);
    const draft = drafts.get(&got, "/s/ção 😀.jsonl").?;
    try testing.expectEqualStrings(text, draft.text);
    try testing.expectEqual(7, draft.caret);
    try testing.expectEqual(1700000000123, draft.at);
}

test "state drafts: a mistyped entry drops that entry only" {
    const source =
        \\{"version":1,"pinned_projects":["/p"],"drafts":[
        \\  {"key":"ok","text":"fine","caret":2,"at":9},
        \\  null, 5,
        \\  {"key":"text_num","text":3,"caret":0,"at":1},
        \\  {"key":"caret_str","text":"a","caret":"x","at":1},
        \\  {"key":"at_null","text":"a","caret":0,"at":null},
        \\  {"key":"frac","text":"a","caret":1.5,"at":1},
        \\  {"key":"empty","text":"","caret":0,"at":1},
        \\  {"key":7,"text":"a","caret":0,"at":1},
        \\  {"text":"a","caret":0,"at":1},
        \\  {"key":"missing","caret":0,"at":1}]}
    ;
    var s = try state_file.parse(gpa, source, .{});
    defer s.deinit(gpa);
    try testing.expectEqual(1, s.pinned_projects.items.len);
    try testing.expectEqual(1, s.drafts.items.len);
    try testing.expectEqualStrings("fine", drafts.get(&s, "ok").?.text);
    for ([_][]const u8{
        \\{"version":1,"drafts":{"a":{"text":"x"}}}
        ,
        \\{"version":1,"drafts":"x"}
        ,
        \\{"version":1,"drafts":null}
        ,
    }) |other| {
        var s2 = try state_file.parse(gpa, other, .{});
        defer s2.deinit(gpa);
        try testing.expectEqual(0, s2.drafts.items.len);
    }
}

test "state drafts: a parse keeps every draft, also over a limit" {
    var text: std.Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    try text.writer.writeAll("{\"version\":1,\"drafts\":[");
    for (0..drafts.DRAFTS_MAX + 10) |i| {
        if (i > 0) try text.writer.writeByte(',');
        try text.writer.print(
            "{{\"key\":\"k{d}\",\"text\":\"x\",\"caret\":99,\"at\":{d}}}",
            .{ i, i + 1 },
        );
    }
    try text.writer.writeAll("]}");
    var s = try state_file.parse(gpa, text.written(), .{});
    defer s.deinit(gpa);
    try testing.expectEqual(drafts.DRAFTS_MAX + 10, s.drafts.items.len);
    var buffer: [16]u8 = undefined;
    try testing.expect(drafts.get(&s, "k0") != null);
    try testing.expect(drafts.get(&s, key_name(&buffer, "k{d}", .{drafts.DRAFTS_MAX + 9})) != null);
    // Clamped to the text.
    try testing.expectEqual(1, drafts.get(&s, "k20").?.caret);
}

fn repeat(allocator: std.mem.Allocator, unit: []const u8, count: usize) ![]u8 {
    const out = try allocator.alloc(u8, unit.len * count);
    for (0..count) |i| @memcpy(out[i * unit.len ..][0..unit.len], unit);
    return out;
}

// The worst case state.json: the drafts at their cap, whatever the text, stay readable (a file
// over MAX_BYTES is not read on load).
test "state drafts: the total cap keeps the file under its size limit" {
    const max = drafts.DRAFT_MAX_BYTES;
    const units = [_]struct { []const u8, usize }{
        .{ "a", max - 1 },
        // With "z" below: not blank.
        .{ "\n", max - 1 },
        // \u0001: 6 bytes each.
        .{ "\x01", max - 1 },
        .{ "\"", max - 1 },
        .{ "😀", max / 4 - 1 },
        .{ "ç\t", max / 3 },
    };
    for (units, 0..) |unit, n| {
        const body = try repeat(gpa, unit[0], unit[1]);
        defer gpa.free(body);
        const text = try std.mem.concat(gpa, u8, &.{ body, "z" });
        defer gpa.free(text);
        var s = new_state();
        defer s.deinit(gpa);
        // Past the total cap for every text (not all DRAFTS_MAX).
        const count = drafts.DRAFTS_TOTAL_MAX / drafts.DRAFT_MAX_BYTES + 2;
        const refused: ?drafts.PutError = for (0..count) |i| {
            var buffer: [128]u8 = undefined;
            const key = key_name(
                &buffer,
                "/Users/someone/.pi/agent/sessions/--proj--/2026-10-21T10-00-00_{d:0>2}.jsonl",
                .{i},
            );
            _ = drafts.put(gpa, &s, key, text, @intCast(text.len), @intCast(i + 1)) catch |err|
                break err;
        } else null;
        errdefer std.debug.print("text {d}\n", .{n});
        try testing.expect(refused.? == error.DraftBytesFull);
        try testing.expect(drafts.total_cost(&s) <= drafts.DRAFTS_TOTAL_MAX);
        const data = try state_file.marshal(gpa, &s);
        defer gpa.free(data);
        try testing.expect(data.len < state_file.MAX_BYTES);
        var got = try state_file.parse(gpa, data, .{});
        defer got.deinit(gpa);
        try testing.expectEqual(s.drafts.items.len, got.drafts.items.len);
        const newest = s.drafts.items[s.drafts.items.len - 1];
        try testing.expectEqualStrings(newest.text, drafts.get(&got, newest.key).?.text);
    }
}

test "state drafts: at the total size limit a new draft is refused and nothing goes" {
    var s = new_state();
    defer s.deinit(gpa);
    const big = try repeat(gpa, "a", drafts.DRAFT_MAX_BYTES);
    defer gpa.free(big);
    var buffer: [16]u8 = undefined;
    const fit = drafts.DRAFTS_TOTAL_MAX / drafts.DRAFT_MAX_BYTES;
    for (0..fit) |i| {
        _ = try drafts.put(gpa, &s, key_name(&buffer, "k{d}", .{i}), big, 0, @intCast(i + 1));
    }
    try testing.expectError(error.DraftBytesFull, drafts.put(gpa, &s, "new", "z", 0, 98));
    try testing.expectEqual(fit, s.drafts.items.len);
    try testing.expectEqual(big.len, drafts.get(&s, "k0").?.text.len);
    // A saved draft can become smaller, and that makes room.
    _ = try drafts.put(gpa, &s, "k4", "small", 0, 99);
    _ = try drafts.put(gpa, &s, "new", "z", 0, 100);
    try testing.expectEqual(fit + 1, s.drafts.items.len);
}

test "state drafts: 200 usual drafts fit in the size limit" {
    var s = new_state();
    defer s.deinit(gpa);
    const usual = try repeat(gpa, "a", drafts.DRAFT_USUAL_BYTES);
    defer gpa.free(usual);
    var buffer: [16]u8 = undefined;
    for (0..200) |i| {
        _ = try drafts.put(gpa, &s, key_name(&buffer, "k{d}", .{i}), usual, 0, @intCast(i + 1));
    }
    try testing.expectEqual(200, s.drafts.items.len);
}
