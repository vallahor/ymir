//! Frame-level interaction tests for the timeline minimap rail.

const std = @import("std");
const titan = @import("titan");
const client = @import("ymir_client");
const App = @import("../../../app.zig").App;

const T = std.testing;
const gpa = T.allocator;
const Testing = titan.testing.Testing;

fn build_rail_snapshot(arena: std.mem.Allocator) !client.wire.Snapshot {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(
        arena,
        "{\"session\":{\"id\":\"s_rail\",\"status\":\"idle\",\"last_seq\":36}," ++
            "\"snapshot_seq\":36,\"items\":[",
    );
    for (1..13) |turn| {
        if (turn > 1) try out.append(arena, ',');
        const u_item = try std.fmt.allocPrint(
            arena,
            "{{\"id\":\"u_{d}\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
                "\"data\":{{\"text\":\"question {d} about the rail\"}}}},",
            .{ turn, turn },
        );
        const p_item = try std.fmt.allocPrint(
            arena,
            "{{\"id\":\"p_{d}\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
                "\"data\":{{\"text\":\"Paragraph 1 of answer {d}, padding the timeline so it " ++
                "scrolls.\\n\\nParagraph 2 of answer {d}, padding the timeline so it scrolls." ++
                "\\n\\nParagraph 3 of answer {d}, padding the timeline so it scrolls." ++
                "\\n\\nParagraph 4 of answer {d}, padding the timeline so it scrolls." ++
                "\\n\\nParagraph 5 of answer {d}, padding the timeline so it scrolls." ++
                "\\n\\nParagraph 6 of answer {d}, padding the timeline so it scrolls.\"}}}},",
            .{ turn, turn, turn, turn, turn, turn, turn },
        );
        const a_item = try std.fmt.allocPrint(
            arena,
            "{{\"id\":\"a_{d}\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
                "\"data\":{{\"text\":\"Answer {d}: **done**. Line 1 of reply {d} with enough " ++
                "words to wrap. Line 2 of reply {d} with enough words to wrap. Line 3 of " ++
                "reply {d} with enough words to wrap.\"}}}}",
            .{ turn, turn, turn, turn, turn },
        );
        try out.appendSlice(arena, u_item);
        try out.appendSlice(arena, p_item);
        try out.appendSlice(arena, a_item);
    }
    try out.appendSlice(arena, "]}");
    return std.json.parseFromSliceLeaky(client.wire.Snapshot, arena, out.items, .{});
}

test "timeline rail: hover previews reply, click jumps, Next turn steps, leave clears" {
    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1800, .height = 900 }, 1));
    defer t.deinit();
    try app.set_sessions(&.{.{ .id = "s_rail", .title = "Rail", .status = .idle }});
    try app.set_current("s_rail");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const snap = try build_rail_snapshot(arena.allocator());
    try app.load_current(arena.allocator(), "s_rail", &snap, .existing);
    _ = try t.settle(ctx, &app);
    try T.expect(std.mem.find(u8, t.recorded(), "Answer 12") != null);

    // Hover strip 4 (question 5): card shows flattened reply preview.
    const rail_box = ctx.box_of(ctx.find_tag("rail") orelse return error.NoRail).?;
    const strip_4: titan.metrics.Point = .{
        .x = rail_box.x + 8,
        .y = rail_box.y + 4 + 4 * 8,
    };
    try t.push(.{ .motion = .{ .position = strip_4 } });
    _ = try t.settle(ctx, &app);
    try T.expect(std.mem.find(u8, t.recorded(), "Answer 5: done. Line 1 of reply 5") != null);

    // Click strip 4: jumps timeline to question 5 (question 4 is above the viewport).
    try t.click(strip_4);
    _ = try t.settle(ctx, &app);
    try T.expect(std.mem.find(u8, t.recorded(), "question 5 about the rail") != null);
    try T.expect(std.mem.find(u8, t.recorded(), "question 4 about the rail") == null);

    // Hover the Next turn chevron: shows "Next turn" tooltip and hides the strip preview.
    const next_pos = try Testing.center_of(ctx, "rail_next");
    try t.push(.{ .motion = .{ .position = next_pos } });
    _ = try t.settle(ctx, &app);
    t.clock_ms += 600;
    _ = try t.settle(ctx, &app);
    try T.expect(std.mem.find(u8, t.recorded(), "Next turn") != null);
    try T.expect(std.mem.find(u8, t.recorded(), "Answer 5: done. Line 1 of reply 5") == null);

    // Click Next turn: steps to question 6 and moves question 5 out of view.
    try t.click(next_pos);
    _ = try t.settle(ctx, &app);
    try T.expect(std.mem.find(u8, t.recorded(), "question 6 about the rail") != null);
    try T.expect(std.mem.find(u8, t.recorded(), "question 5 about the rail") == null);

    // Moving the pointer away closes both the tooltip and the preview card.
    try t.push(.{ .motion = .{ .position = .{ .x = 1700, .y = 850 } } });
    _ = try t.settle(ctx, &app);
    try T.expect(std.mem.find(u8, t.recorded(), "Next turn") == null);
    try T.expect(std.mem.find(u8, t.recorded(), "Answer 5: done. Line 1 of reply 5") == null);
}
