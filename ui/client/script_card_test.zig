//! Tests of the words of a script's card.

const std = @import("std");
const testing = std.testing;
const script_card = @import("script_card.zig");
const timeline_file = @import("timeline.zig");
const wire = @import("wire.zig");
const Calls = script_card.Calls;
const Reason = script_card.Reason;
const LINE_BYTES_MAX = script_card.LINE_BYTES_MAX;

/// A call of a script: its tool, its arguments and its status.
const Call = struct {
    tool: []const u8,
    args: []const u8 = "{}",
    status: []const u8 = "completed",
};

const READ: Call = .{ .tool = "read", .args = "{\"path\":\"src/a.zig\"}" };
const EDIT: Call = .{ .tool = "edit", .args = "{\"path\":\"src/a.zig\"}" };
const BASH: Call = .{ .tool = "bash", .args = "{\"command\":\"zig build test\"}" };
const GREP: Call = .{ .tool = "grep" };
const GIT_FAILED: Call = .{ .tool = "git", .status = "failed" };

fn expect_summary(
    expected: []const u8,
    status: []const u8,
    fields: []const u8,
    calls: []const Call,
) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: timeline_file.Timeline = .init(testing.allocator);
    defer timeline.deinit();
    try apply(&timeline, arena, try arena.print(
        "{{\"id\":\"s\",\"kind\":\"tool_call\",\"status\":\"{s}\"," ++
            "\"data\":{{\"tool\":\"codemode\"," ++
            "\"args\":{{\"code\":\"\\n  local a = 1\\nb()\"}}{s}}}}}",
        .{ status, fields },
    ));
    for (calls, 0..) |call, index| try apply(&timeline, arena, try arena.print(
        "{{\"id\":\"c{d}\",\"kind\":\"tool_call\",\"status\":\"{s}\"," ++
            "\"data\":{{\"tool\":\"{s}\",\"parent\":\"s\",\"args\":{s}}}}}",
        .{ index, call.status, call.tool, call.args },
    ));
    var counted: Calls = .{};
    for (0..calls.len) |index| counted.add(timeline.row(@intCast(index + 1)));
    var buffer: [LINE_BYTES_MAX]u8 = undefined;
    const text = script_card.summary(&timeline, timeline.row(0), &counted, &buffer);
    try testing.expectEqualStrings(expected, text);
}

fn apply(
    timeline: *timeline_file.Timeline,
    arena: std.mem.Allocator,
    item: []const u8,
) !void {
    const seq = try arena.print("{d}", .{timeline.rows.len + 1});
    const text = try std.mem.concat(arena, u8, &.{
        "{\"session\":\"s\",\"seq\":", seq, ",\"type\":\"item.completed\",\"data\":", item, "}",
    });
    const event = try std.json.parseFromSliceLeaky(wire.Event, arena, text, .{
        .ignore_unknown_fields = true,
    });
    _ = try timeline.apply(arena, event);
}

test "script card: the line of an ended script names what it did, changes first" {
    const reads: [6]Call = @splat(READ);
    const many = [_]Call{ GREP, EDIT, BASH } ++ reads ++ [_]Call{.{ .tool = "ls" }};
    try expect_summary("1 edit · 1 command · 1 search · 7 more calls", "completed", "", &many);
    try expect_summary("6 reads", "completed", "", &reads);
    // An edit that failed is no edit, and a failed call is always named.
    var failed_edit = EDIT;
    failed_edit.status = "failed";
    const mixed = [_]Call{ EDIT, EDIT, failed_edit, BASH, GREP, READ };
    const text = "2 edits · 1 command · 1 failed call · 2 more calls";
    try expect_summary(text, "completed", "", &mixed);
    try expect_summary("1 failed call · 2 reads", "failed", "", &.{ READ, READ, GIT_FAILED });
    // The result counts calls that have no row.
    const four_calls = ",\"result\":{\"calls\":4}";
    try expect_summary("1 read · 3 more calls", "completed", four_calls, &.{READ});
    try expect_summary("4 calls · local a = 1", "completed", four_calls, &.{});
    try expect_summary("local a = 1", "completed", "", &.{});
    // A call that did not end is not counted as done.
    var stopped = BASH;
    stopped.status = "running";
    try expect_summary("2 calls", "failed", "", &.{ stopped, stopped });
}

test "script card: one call shows its subject, and a script that runs shows its live call" {
    try expect_summary("Read src/a.zig", "completed", "", &.{READ});
    try expect_summary("Ran zig build test", "completed", "", &.{BASH});
    try expect_summary("1 failed call", "failed", "", &.{GIT_FAILED});
    var failed_edit = EDIT;
    failed_edit.status = "failed";
    try expect_summary("Failed to edit src/a.zig", "failed", "", &.{failed_edit});
    var live = READ;
    live.status = "running";
    try expect_summary("Reading src/a.zig", "running", "", &.{ BASH, live, BASH });
    try expect_summary("Read src/a.zig", "running", "", &.{ BASH, READ });
    try expect_summary("local a = 1", "running", "", &.{});
}

test "script card: only a stop that its details name is quiet, live and after a load" {
    const cases = [_]struct { details: []const u8, phase: script_card.Phase }{
        .{ .details = "{\"stop_reason\":\"cancelled\"}", .phase = .stopped },
        .{ .details = "{\"stop_reason\":\"steered\"}", .phase = .stopped },
        .{ .details = "{\"stop_reason\":\"turn_failed\"}", .phase = .failed },
        .{ .details = "{\"stop_reason\":\"backend_ended\"}", .phase = .failed },
        .{ .details = "{\"stop_reason\":\"host_ended\"}", .phase = .failed },
        // An older server gave no cause.
        .{ .details = "null", .phase = .failed },
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (cases) |case| for ([_][]const u8{ "failed", "interrupted" }) |turn_status| {
        errdefer std.debug.print("{s} {s}\n", .{ case.details, turn_status });
        const item = try arena.print(
            "{{\"id\":\"s\",\"turn\":\"t_1\",\"kind\":\"tool_call\",\"status\":\"failed\"," ++
                "\"data\":{{\"tool\":\"codemode\",\"args\":{{\"code\":\"a()\"}}," ++
                "\"result\":{s},\"error\":\"interrupted\"}}}}",
            .{case.details},
        );
        var live: timeline_file.Timeline = .init(testing.allocator);
        defer live.deinit();
        try apply(&live, arena, item);
        try testing.expectEqual(case.phase, script_card.Phase.of(live.row(0)));

        const text = try arena.print(
            "{{\"snapshot_seq\":1,\"session\":{{\"id\":\"s\",\"status\":\"idle\"," ++
                "\"last_seq\":1}},\"turn\":{{\"id\":\"t_1\",\"status\":\"{s}\"}}," ++
                "\"items\":[{s}]}}",
            .{ turn_status, item },
        );
        const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena, text, .{
            .ignore_unknown_fields = true,
        });
        var loaded: timeline_file.Timeline = .init(testing.allocator);
        defer loaded.deinit();
        try loaded.load(arena, snapshot);
        try testing.expectEqual(case.phase, script_card.Phase.of(loaded.row(0)));
    };
}

test "script card: the reason follows the last failure head, never the script's own output" {
    const Case = struct {
        text: []const u8,
        reason: []const u8,
        alone: bool = false,
    };
    const cases = [_]Case{
        .{ .text = "[script error]\nline 2: no x", .reason = "line 2: no x", .alone = true },
        .{ .text = "my output\n\n[script error]\nline 2: no x", .reason = "line 2: no x" },
        .{ .text = "[tool error: git]\nbad path\nhint: y", .reason = "git: bad path" },
        .{ .text = "[tool error: git]\n\ngit: bad", .reason = "git: bad", .alone = true },
        .{
            .text = "[stopped]\r\ntimed out after 30 s\r\nran: 2",
            .reason = "timed out after 30 s",
        },
        .{ .text = "[syntax error: no code ran]\nx", .reason = "x", .alone = true },
        // The output of the script can have a line that looks like a head.
        .{ .text = "[script error]\nold\n\n[tool error: run]\nnew", .reason = "run: new" },
        .{
            .text = "[INFO]\ncodemode: line 1: a\ncodemode: line 2: b\nx",
            .reason = "codemode: line 2: b",
        },
        .{ .text = "no such tool", .reason = "no such tool", .alone = true },
        .{ .text = "one\ntwo", .reason = "" },
        .{ .text = "[script error]", .reason = "", .alone = true },
        .{ .text = "", .reason = "", .alone = true },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case.text});
        var buffer: [LINE_BYTES_MAX]u8 = undefined;
        const reason: Reason = .of(case.text);
        try testing.expectEqualStrings(case.reason, reason.write(&buffer));
        try testing.expectEqual(case.alone, reason.alone);
    }
}

test "script card: the accessible name is one sentence with the phase and the time" {
    var buffer: [LINE_BYTES_MAX]u8 = undefined;
    const name = script_card.accessible_name(.failed, "1 failed call · 2 reads", "1.2s", &buffer);
    try testing.expectEqualStrings("Script, failed, 1 failed call, 2 reads, 1.2 s", name);
    const passed = script_card.accessible_name(.passed, "", "", &buffer);
    try testing.expectEqualStrings("Script, passed", passed);
}

test "script card: a long line is cut on a whole character" {
    var buffer: [LINE_BYTES_MAX]u8 = undefined;
    var text: [LINE_BYTES_MAX * 2]u8 = undefined;
    for (0..LINE_BYTES_MAX) |index| text[index * 2 ..][0..2].* = "é".*;
    const reason: Reason = .{ .tool = "gi", .line = &text };
    const shown = reason.write(&buffer);
    try testing.expect(shown.len <= LINE_BYTES_MAX);
    try testing.expect(std.unicode.utf8ValidateSlice(shown));
}

test "script card: the time shows from one second, and in whole seconds while the script runs" {
    var buffer: [script_card.TIME_BYTES_MAX]u8 = undefined;
    const cases = [_]struct { ms: i64, phase: script_card.Phase, text: []const u8 }{
        .{ .ms = -5, .phase = .passed, .text = "" },
        .{ .ms = 999, .phase = .passed, .text = "" },
        .{ .ms = 1200, .phase = .failed, .text = "1.2s" },
        .{ .ms = 3900, .phase = .running, .text = "3s" },
        .{ .ms = 9999, .phase = .passed, .text = "9.9s" },
        .{ .ms = 41_800, .phase = .passed, .text = "41s" },
        .{ .ms = 65_000, .phase = .passed, .text = "1m 5s" },
        .{ .ms = 7_260_000, .phase = .passed, .text = "2h 1m" },
        .{ .ms = std.math.maxInt(i64), .phase = .passed, .text = "2562047788015h 12m" },
    };
    for (cases) |case| {
        const text = script_card.time_text(&buffer, case.ms, case.phase);
        try testing.expectEqualStrings(case.text, text);
    }
}

test "script card: a cut code section has the failed statement in it" {
    try testing.expectEqual(0, script_card.first_code_line(60, 16, null));
    try testing.expectEqual(0, script_card.first_code_line(60, 16, 15));
    try testing.expectEqual(37, script_card.first_code_line(60, 16, 39));
    try testing.expectEqual(44, script_card.first_code_line(60, 16, 59));
    try testing.expectEqual(0, script_card.first_code_line(3, 3, 2));
}
