const std = @import("std");
const plan_popup = @import("plan_popup.zig");

const testing = std.testing;

// no reference test: git grep plan_popup_step_tip a0301b53d -- src (only app_plan_popup.odin:136)
test "plan popup: the step hover card lists state, owner, skills, summary, brief and criteria" {
    const step: plan_popup.Step = .{
        .n = 2,
        .title = "Draw steps",
        .state = .blocked,
        .who = "w_1",
        .skills = &.{ "zig-lang", "ymir-ui" },
        .summary = "Half done.",
        .brief = "Draw each row.",
        .accept = &.{
            .{ .text = "open" },
            .{ .text = "passed", .checked = true, .pass = true },
            .{ .text = "failed", .checked = true },
        },
    };
    const tip = try plan_popup.step_tip(testing.allocator, step);
    defer testing.allocator.free(tip);
    try testing.expectEqualStrings("2. Draw steps\nblocked · w_1\nSkills: zig-lang, ymir-ui\n" ++
        "Half done.\nDraw each row.\n[ ] open\n[x] passed\n[!] failed", tip);
}

// no reference test: git grep plan_popup_step_tip a0301b53d -- src (only app_plan_popup.odin:136)
test "plan popup: a bare step hover card is its number, title and state" {
    const tip = try plan_popup.step_tip(testing.allocator, .{ .n = 1, .title = "Read" });
    defer testing.allocator.free(tip);
    try testing.expectEqualStrings("1. Read\ntodo", tip);
}

// no reference test: git grep plan_popup_skills a0301b53d -- src (only app_plan_popup.odin:130)
test "plan popup: the row skills suffix is empty without skills" {
    const none = try plan_popup.skills_text(testing.allocator, .{ .n = 1, .title = "Read" });
    defer testing.allocator.free(none);
    try testing.expectEqualStrings("", none);
    const step: plan_popup.Step = .{ .n = 1, .title = "Read", .skills = &.{ "a", "b" } };
    const some = try plan_popup.skills_text(testing.allocator, step);
    defer testing.allocator.free(some);
    try testing.expectEqualStrings(" · skills: a, b", some);
}
