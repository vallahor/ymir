const std = @import("std");
const context = @import("ymui").context;
const metrics = @import("ymui").metrics;
const Testing = @import("ymui").testing.Testing;
const SubagentEventCard = @import("subagent_event_card.zig");
const AgentInboxCard = @import("agent_inbox_card.zig");
const FileSummaryCard = @import("file_summary_card.zig");
const ScriptCard = @import("script_card.zig");
const Fx2Output = @import("fx2_output.zig");
const themes = @import("ymui").themes;

const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const modes = [_]metrics.Metrics{
    .cells(100, 32),
    .pixels(.{ .width = 820, .height = 520 }, 1),
};

test "titan workbench cards: SubagentEventCard renders, toggles, and opens transcript" {
    for (modes) |frame_metrics| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var view: Testing = .init(gpa, frame_metrics);
        defer view.deinit();

        const Screen = struct {
            expanded: bool = false,
            opened: bool = false,
            cited: ?u32 = null,
            pub fn run(self: *@This(), c: *context.Context) context.Error!void {
                const res = try SubagentEventCard.show(c, @src(), .{
                    .title = "judge_review · diff audit",
                    .status = .blocked,
                    .status_label = "1 blocker",
                    .kind = .review,
                    .duration = "14.2s",
                    .tokens_short = "18.4k",
                    .cost_short = "$0.11",
                    .diff_add = 42,
                    .diff_del = 9,
                    .summary = "Found missing border token on hover state.",
                    .run_id = "yw_abc123",
                    .revision = "1095fad63",
                    .findings = &.{
                        .{ .cite = "ui/app/chat.zig:84", .text = "Use semantic border token" },
                    },
                    .next_step = "Apply fix and re-run check_clients",
                    .expanded = self.expanded,
                });
                switch (res.action) {
                    .none => {},
                    .toggle => {
                        self.expanded = !self.expanded;
                        c.refresh(@src());
                    },
                    .open_transcript => {
                        self.opened = true;
                        c.refresh(@src());
                    },
                    .cite => {
                        self.cited = res.cite_index;
                        c.refresh(@src());
                    },
                }
            }
        };

        var screen: Screen = .{};
        _ = try view.settle(ctx, &screen);
        try expect(ctx.find_tag("subagent_event_card") != null);
        try expect(ctx.find_tag("sa_open_transcript") != null);

        try view.click_tag(ctx, "sa_open_transcript");
        _ = try view.settle(ctx, &screen);
        try expect(screen.opened);

        try view.click_tag(ctx, "sa_ev_toggle");
        _ = try view.settle(ctx, &screen);
        try expect(screen.expanded);
        try expect(ctx.find_tag("sa_ev_cite") != null);
    }
}

test "titan workbench cards: AgentInboxCard renders and fires reply/ack/toggle" {
    for (modes) |frame_metrics| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var view: Testing = .init(gpa, frame_metrics);
        defer view.deinit();

        const Screen = struct {
            expanded: bool = false,
            last_action: AgentInboxCard.Action = .none,
            pub fn run(self: *@This(), c: *context.Context) context.Error!void {
                const act = try AgentInboxCard.show(c, @src(), .{
                    .from = "Coordinator",
                    .kind = .rework,
                    .badge = "rework",
                    .commit = "1095fad63",
                    .branch = "ymir/lane-1c",
                    .time = "19:42",
                    .body = "Line 1\nLine 2\nLine 3\nLine 4\nLine 5\nLine 6",
                    .expanded = self.expanded,
                });
                if (act != .none) self.last_action = act;
                if (act == .toggle) self.expanded = !self.expanded;
            }
        };

        var screen: Screen = .{};
        _ = try view.settle(ctx, &screen);
        try expect(ctx.find_tag("agent_inbox_card") != null);

        try view.click_tag(ctx, "inbox_reply");
        _ = try view.settle(ctx, &screen);
        try expectEqual(AgentInboxCard.Action.reply, screen.last_action);

        try view.click_tag(ctx, "inbox_ack");
        _ = try view.settle(ctx, &screen);
        try expectEqual(AgentInboxCard.Action.ack, screen.last_action);
    }
}

test "titan workbench cards: FileSummaryCard toggles and opens diff or file" {
    for (modes) |frame_metrics| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var view: Testing = .init(gpa, frame_metrics);
        defer view.deinit();

        const entries = [_]FileSummaryCard.FileEntry{
            .{ .path = "ui/ymui/titan/components.zig", .status = .modified, .add = 12, .del = 2 },
            .{
                .path = "ui/ymui/titan/content/file_summary_card.zig",
                .status = .added,
                .add = 180,
                .del = 0,
            },
            .{
                .path = "ui/app/pages/chat/ask/ask_card.zig",
                .status = .modified,
                .add = 44,
                .del = 15,
            },
            .{
                .path = "ui/app/pages/chat/timeline/timeline_view.zig",
                .status = .modified,
                .add = 90,
                .del = 12,
            },
        };

        const Screen = struct {
            expanded: bool = false,
            opened_diff: bool = false,
            opened_file: ?u32 = null,
            pub fn run(self: *@This(), c: *context.Context) context.Error!void {
                const act = try FileSummaryCard.show(c, @src(), .{
                    .files = &entries,
                    .expanded = self.expanded,
                });
                switch (act) {
                    .none => {},
                    .toggle => {
                        self.expanded = !self.expanded;
                        c.refresh(@src());
                    },
                    .open_diff => {
                        self.opened_diff = true;
                        c.refresh(@src());
                    },
                    .open_file => |idx| {
                        self.opened_file = idx;
                        c.refresh(@src());
                    },
                }
            }
        };

        var screen: Screen = .{};
        _ = try view.settle(ctx, &screen);
        try expect(ctx.find_tag("file_summary_card") != null);

        try view.click_tag(ctx, "open_diff");
        _ = try view.settle(ctx, &screen);
        try expect(screen.opened_diff);

        try view.click_tag(ctx, "file_summary_more");
        _ = try view.settle(ctx, &screen);
        try expect(screen.expanded);
        try expect(ctx.find_tag("file_summary_row") != null);
    }
}

test "titan script_card: Targino Lua syntax token colors match workbench v2 palette" {
    const dark = themes.theme(.targino);
    try expectEqual(comptime themes.hex("#a1495c"), ScriptCard.lua_token_rgba(&dark, .keyword));
    try expectEqual(comptime themes.hex("#c58d5d"), ScriptCard.lua_token_rgba(&dark, .function));
    try expectEqual(comptime themes.hex("#8f5e7b"), ScriptCard.lua_token_rgba(&dark, .type_name));
    try expectEqual(comptime themes.hex("#9b668f"), ScriptCard.lua_token_rgba(&dark, .macro));
    try expectEqual(comptime themes.hex("#b16d8a"), ScriptCard.lua_token_rgba(&dark, .string));
    try expectEqual(comptime themes.hex("#d16d8a"), ScriptCard.lua_token_rgba(&dark, .number));
    try expectEqual(comptime themes.hex("#926c83"), ScriptCard.lua_token_rgba(&dark, .property));
    try expectEqual(comptime themes.hex("#5b725b"), ScriptCard.lua_token_rgba(&dark, .comment));
}

test "titan fx2_output: measure_height matches drawn Levi height with zero pixel drift" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var view: Testing = .init(gpa, .pixels(.{ .width = 820, .height = 600 }, 1));
    defer view.deinit();

    const raw =
        \\ok: true
        \\edits: 3
        \\check_ms: 142
        \\files[2]{path,add,del}:
        \\  ui/a.zig,+12,-3
        \\  ui/b.zig,+4,-1
        \\trace[2]{line,call,outcome,effect:raw}:
        \\  1,edit ui/a.zig,ok,+12 -3
        \\  2,check,ok,0 errors
        \\net: 2 files +16 -4
        \\verified: zig build check_clients
    ;
    const parsed = Fx2Output.parse(raw);

    const Screen = struct {
        parsed: Fx2Output.Parsed,
        measured_h: f32 = 0,
        pub fn run(self: *@This(), c: *context.Context) context.Error!void {
            self.measured_h = Fx2Output.measure_height(c, 700, &self.parsed, 20);
            const id = try c.make_id(@src(), .none);
            const scope = try ScriptCard.begin_output_body(c, id, 700, false, true);
            defer scope.end(c);
            try Fx2Output.draw(c, 700, &self.parsed, 20);
        }
    };

    var screen: Screen = .{ .parsed = parsed };
    _ = try view.settle(ctx, &screen);
    const out_id = ctx.find_tag("tool_output").?;
    const box = ctx.box_of(out_id).?;
    try expectEqual(screen.measured_h, box.height);
}
test "titan workbench cards: AgentInboxCard measure_height matches drawn height on blank lines" {
    const cases = [_][]const u8{
        "Alpha\n   \n\t\nBeta",
        "   \n\t  \r\n",
    };
    for (cases) |body| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var view: Testing = .init(gpa, .pixels(.{ .width = 640, .height = 480 }, 1));
        defer view.deinit();

        const Screen = struct {
            body: []const u8,
            measured_h: f32 = 0,
            pub fn run(self: *@This(), c: *context.Context) context.Error!void {
                const opts: AgentInboxCard.Options = .{
                    .from = "Coordinator",
                    .body = self.body,
                };
                self.measured_h = AgentInboxCard.measure_height(c, opts);
                _ = try AgentInboxCard.show(c, @src(), opts);
            }
        };

        var screen: Screen = .{ .body = body };
        _ = try view.settle(ctx, &screen);
        const card_id = ctx.find_tag("agent_inbox_card").?;
        const box = ctx.box_of(card_id).?;
        try expectEqual(screen.measured_h, box.height);
    }
}
