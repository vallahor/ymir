//! Unit tests for the pinned WorkflowOpeningBlock in workflow subagent views.

const std = @import("std");
const titan = @import("titan");
const client = @import("ymir_client");
const App = @import("../../../app.zig").App;
const workflow_opening = @import("workflow_opening.zig");
const subagent_tabs = @import("../subagents/subagent_tabs.zig");

const T = std.testing;
const gpa = T.allocator;
const Testing = titan.testing.Testing;
const Icon = titan.command.Icon;
const Rgba = titan.command.Rgba;

fn drawn_in(ctx: *titan.Context, tag: []const u8, expected: []const u8) !bool {
    const id = ctx.find_tag(tag) orelse return error.TagNotFound;
    const box = ctx.box_of(id) orelse return error.TagNotFound;
    for (ctx.commands.items) |c| {
        if (c.kind != .text) continue;
        if (!std.mem.eql(u8, expected, ctx.event_text(c.kind.text.text))) continue;
        const center: titan.metrics.Point = .{
            .x = c.box.x + c.box.width / 2,
            .y = c.box.y + c.box.height / 2,
        };
        if (box.contains(center)) return true;
    }
    return false;
}

fn drawn_color_in(ctx: *titan.Context, tag: []const u8, expected: []const u8) !?Rgba {
    const id = ctx.find_tag(tag) orelse return error.TagNotFound;
    const box = ctx.box_of(id) orelse return error.TagNotFound;
    for (ctx.commands.items) |c| {
        if (c.kind != .text) continue;
        if (!std.mem.eql(u8, expected, ctx.event_text(c.kind.text.text))) continue;
        const center: titan.metrics.Point = .{
            .x = c.box.x + c.box.width / 2,
            .y = c.box.y + c.box.height / 2,
        };
        if (box.contains(center)) return c.kind.text.color;
    }
    return null;
}

fn active_subagent_id(app: *const App) ?[]const u8 {
    const tab = app.active_subagent_tab() orelse return null;
    return app.subagents.session_id(app.subagents.index_at(tab));
}

fn icons_in(ctx: *titan.Context, tag: []const u8, out: []Icon) ![]Icon {
    const id = ctx.find_tag(tag) orelse return error.TagNotFound;
    const box = ctx.box_of(id) orelse return error.TagNotFound;
    var count: usize = 0;
    for (ctx.commands.items) |c| {
        if (c.kind != .text or c.data == .none) continue;
        const data = ctx.data.items[@backingInt(c.data)];
        if (data.icon == .none) continue;
        const center: titan.metrics.Point = .{
            .x = c.box.x + c.box.width / 2,
            .y = c.box.y + c.box.height / 2,
        };
        if (!box.contains(center)) continue;
        if (count == out.len) return error.TooManyIcons;
        out[count] = data.icon;
        count += 1;
    }
    return out[0..count];
}

fn click_tag(t: *Testing, ctx: *titan.Context, app: *App, tag: []const u8) !void {
    try t.click_tag(ctx, tag);
    _ = try t.settle(ctx, app);
}

fn load_subagent_messages(
    app: *App,
    session_id: []const u8,
    user_body: []const u8,
    agent_body: []const u8,
    has_older: bool,
) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    var u_obj: std.json.ObjectMap = .empty;
    try u_obj.put(alloc, "text", .{ .string = user_body });
    var a_obj: std.json.ObjectMap = .empty;
    try a_obj.put(alloc, "text", .{ .string = agent_body });

    const items = [_]client.wire.Item{
        .{
            .id = "u_1",
            .kind = .user_message,
            .status = .completed,
            .data = .{ .object = u_obj },
        },
        .{
            .id = "a_1",
            .kind = .agent_message,
            .status = .completed,
            .data = .{ .object = a_obj },
        },
    };
    try app.subagent_timeline.load(alloc, .{
        .snapshot_seq = 1,
        .session = .{ .id = session_id, .status = .running, .last_seq = 1 },
        .items = &items,
        .history_cursor = if (has_older) "cursor_page_1" else null,
    });
    app.set_subagent_load(session_id, .ready);
}

test "workflow opening: header title, settled counter, status badge, phases and unphased members" {
    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();

    try app.set_sessions(&.{.{ .id = "root", .status = .idle }});
    try app.set_current("root");
    app.wall_ms = 120_000;

    try app.update_subagent(.{
        .session = "wf_1",
        .state = "running",
        .role = "workflow",
        .workflow = .{
            .name = "release-pipeline",
            .step = 2,
            .verb = "verify",
            .state = "running",
        },
    });
    // Phase "Build": 1 done.
    try app.update_subagent(.{
        .session = "m_build",
        .state = "done",
        .role = "subagent",
        .name = "Build binary",
        .phase = "Build",
        .parent_id = "wf_1",
        .model = "anthropic/claude-sonnet-4",
        .started_ms = 50_000,
        .ended_ms = 95_000,
        .result = "Compiled cleanly",
    });
    // Phase "Verify": 1 running reviewer + 1 failed subagent.
    try app.update_subagent(.{
        .session = "m_rev",
        .state = "running",
        .role = "reviewer",
        .name = "Review diff",
        .phase = "Verify",
        .parent_id = "wf_1",
        .model = "openai/gpt-5.4",
        .started_ms = 100_000,
        .running_tool = .{ .call = "zig build test", .since_ms = 110_000 },
    });
    try app.update_subagent(.{
        .session = "m_lint",
        .state = "failed",
        .role = "subagent",
        .name = "Check lint",
        .phase = "Verify",
        .parent_id = "wf_1",
        .model = "claude-haiku-4",
        .started_ms = 105_000,
        .ended_ms = 112_000,
        .@"error" = "Format mismatch in main.zig",
    });
    // Unphased queued member (cleaning phase tag must not become a named phase).
    try app.update_subagent(.{
        .session = "m_unphased",
        .state = "queued",
        .role = "oracle",
        .name = "Final check",
        .phase = "cleaning",
        .parent_id = "wf_1",
        .task = "Summarize release status",
    });

    app.open_subagent(0);
    _ = try t.settle(ctx, &app);

    // Header: layers_2 icon, title, 2/4 settled counter, Running badge.
    var hdr_icons: [4]Icon = undefined;
    const got_hdr_icons = try icons_in(ctx, "workflow_opening_header", &hdr_icons);
    try T.expectEqualSlices(Icon, &.{.layers_2}, got_hdr_icons);
    try T.expect(try drawn_in(ctx, "workflow_opening_header", "release-pipeline"));
    try T.expect(try drawn_in(ctx, "workflow_opening_count", "2/4"));
    try T.expect(try drawn_in(ctx, "workflow_opening_status", "Running"));
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    try T.expectEqual(
        @as(?Rgba, tokens.badge_accent_fg),
        try drawn_color_in(ctx, "workflow_opening_status", "Running"),
    );

    // Named phases preserve discovery order and show N/M settled counts.
    try T.expect(try drawn_in(ctx, "workflow_phase_0", "Build"));
    try T.expect(try drawn_in(ctx, "workflow_phase_0", "1/1"));
    try T.expect(try drawn_in(ctx, "workflow_phase_1", "Verify"));
    try T.expect(try drawn_in(ctx, "workflow_phase_1", "1/2"));
    // Unphased group appears below named phases; "cleaning" is not treated as a named phase.
    try T.expect(try drawn_in(ctx, "workflow_phase_2", "Other"));
    try T.expect(try drawn_in(ctx, "workflow_phase_2", "0/1"));
    try T.expect(std.mem.find(u8, t.recorded(), "cleaning") == null);

    // Member rows: role icons, status badges, model names, elapsed durations, detail/error.
    var m1_icons: [4]Icon = undefined;
    try T.expectEqualSlices(Icon, &.{.square}, try icons_in(ctx, "workflow_member_1", &m1_icons));
    try T.expect(try drawn_in(ctx, "workflow_member_1", "Done"));
    try T.expect(try drawn_in(ctx, "workflow_member_1", "claude-sonnet-4"));
    try T.expect(try drawn_in(ctx, "workflow_member_1", "45s"));
    try T.expect(try drawn_in(ctx, "workflow_member_1", "Compiled cleanly"));

    var m2_icons: [4]Icon = undefined;
    try T.expectEqualSlices(Icon, &.{.circle}, try icons_in(ctx, "workflow_member_2", &m2_icons));
    try T.expect(try drawn_in(ctx, "workflow_member_2", "Running"));
    try T.expect(try drawn_in(ctx, "workflow_member_2", "gpt-5.4"));
    try T.expect(try drawn_in(ctx, "workflow_member_2", "20s"));
    try T.expect(try drawn_in(ctx, "workflow_member_2", "zig build test"));

    try T.expect(try drawn_in(ctx, "workflow_member_3", "Failed"));
    try T.expect(try drawn_in(ctx, "workflow_member_3", "claude-haiku-4"));
    try T.expect(try drawn_in(ctx, "workflow_member_3", "7s"));
    try T.expectEqual(
        @as(?Rgba, ctx.options.theme.rgba(.danger)),
        try drawn_color_in(ctx, "workflow_member_3", "Format mismatch in main.zig"),
    );

    var m4_icons: [4]Icon = undefined;
    try T.expectEqualSlices(Icon, &.{.triangle}, try icons_in(ctx, "workflow_member_4", &m4_icons));
    try T.expect(try drawn_in(ctx, "workflow_member_4", "Queued"));
    try T.expect(try drawn_in(ctx, "workflow_member_4", "Summarize release status"));

    // Workflow status badge reflects failed state with danger color.
    try app.update_subagent(.{
        .session = "wf_1",
        .state = "failed",
        .role = "workflow",
        .workflow = .{ .name = "release-pipeline", .state = "failed" },
    });
    _ = try t.settle(ctx, &app);
    try T.expect(try drawn_in(ctx, "workflow_opening_status", "Failed"));
    try T.expectEqual(
        @as(?Rgba, tokens.badge_danger_fg),
        try drawn_color_in(ctx, "workflow_opening_status", "Failed"),
    );
}

test "workflow opening: clicking a member row opens that subagent thread" {
    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();

    try app.set_sessions(&.{.{ .id = "root", .status = .idle }});
    try app.set_current("root");

    try app.update_subagent(.{
        .session = "wf_nav",
        .state = "running",
        .role = "workflow",
        .workflow = .{ .name = "deploy", .state = "running" },
    });
    try app.update_subagent(.{
        .session = "m_target",
        .state = "running",
        .role = "reviewer",
        .name = "Target Reviewer",
        .phase = "Audit",
        .parent_id = "wf_nav",
    });

    app.open_subagent(0);
    _ = try t.settle(ctx, &app);
    try T.expectEqualStrings("wf_nav", active_subagent_id(&app).?);

    try click_tag(&t, ctx, &app, "workflow_member_1");
    try T.expectEqualStrings("m_target", active_subagent_id(&app).?);
    // Non-workflow subagent does not render the workflow opening block.
    try T.expect(ctx.find_tag("workflow_opening") == null);
}

test "workflow opening: long script folds and toggles; short script renders inline" {
    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();

    try app.set_sessions(&.{.{ .id = "root", .status = .idle }});
    try app.set_current("root");

    try app.update_subagent(.{
        .session = "wf_long",
        .state = "running",
        .role = "workflow",
        .workflow = .{ .name = "long-script-wf", .state = "running" },
    });
    try app.update_subagent(.{
        .session = "wf_short",
        .state = "done",
        .role = "workflow",
        .task = "step_one()\nstep_two()",
        .workflow = .{ .name = "short-script-wf", .state = "done" },
    });

    const long_user =
        \\Run this workflow:
        \\```lua
        \\local a = step("one")
        \\local b = step("two")
        \\local c = step("three")
        \\local d = step("four")
        \\local e = step("five")
        \\local f = step("six")
        \\local g = step("seven_hidden_when_folded")
        \\return g
        \\```
    ;
    app.open_subagent(0);
    try load_subagent_messages(&app, "wf_long", long_user, "Starting workflow.", false);
    _ = try t.settle(ctx, &app);

    // Folded by default: first 6 lines visible, 7th hidden, toggle button reads "Show full script".
    try T.expect(try drawn_in(ctx, "workflow_script_preview", "local a = step(\"one\")"));
    try T.expect(std.mem.find(u8, t.recorded(), "seven_hidden_when_folded") == null);
    try T.expect(ctx.find_tag("workflow_script_toggle") != null);
    try T.expect(try drawn_in(ctx, "workflow_script_toggle", "Show full script"));

    // Click toggle -> expanded: 7th line visible, button reads "Show less".
    try click_tag(&t, ctx, &app, "workflow_script_toggle");
    try T.expect(std.mem.find(u8, t.recorded(), "seven_hidden_when_folded") != null);
    try T.expect(try drawn_in(ctx, "workflow_script_toggle", "Show less"));

    // Click toggle again -> folded back.
    try click_tag(&t, ctx, &app, "workflow_script_toggle");
    try T.expect(std.mem.find(u8, t.recorded(), "seven_hidden_when_folded") == null);
    try T.expect(try drawn_in(ctx, "workflow_script_toggle", "Show full script"));

    // Expand wf_long, then switch to wf_short: expand state resets cleanly, no toggle.
    try click_tag(&t, ctx, &app, "workflow_script_toggle");
    try T.expect(app.workflow_opening.is_script_expanded("wf_long"));

    app.open_subagent(1);
    _ = try t.settle(ctx, &app);
    try T.expect(!app.workflow_opening.is_script_expanded("wf_long"));
    try T.expect(try drawn_in(ctx, "workflow_script_preview", "step_one()"));
    try T.expect(try drawn_in(ctx, "workflow_script_preview", "step_two()"));
    try T.expect(ctx.find_tag("workflow_script_toggle") == null);
}

test "workflow opening: stays pinned outside timeline pagination and works in cell metrics" {
    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();

    try app.set_sessions(&.{.{ .id = "root", .status = .idle }});
    try app.set_current("root");

    try app.update_subagent(.{
        .session = "wf_pinned",
        .state = "running",
        .role = "workflow",
        .task = "run_pinned_workflow()",
        .workflow = .{ .name = "pinned-wf", .state = "running" },
    });
    try app.update_subagent(.{
        .session = "m_pin",
        .state = "running",
        .role = "subagent",
        .name = "Pinned Member",
        .parent_id = "wf_pinned",
    });

    app.open_subagent(0);
    // Load a timeline with `has_older = true` (paginated history) and scroll down.
    try load_subagent_messages(
        &app,
        "wf_pinned",
        "Later page prompt",
        "Latest workflow output line.",
        true,
    );
    _ = try t.settle(ctx, &app);
    // Scroll the timeline via wheel events; opening block must remain pinned above it.
    if (ctx.find_tag("timeline")) |tl_id| {
        if (ctx.box_of(tl_id)) |tl_box| {
            try t.push(.{ .wheel = .{
                .position = .{
                    .x = tl_box.x + tl_box.width / 2,
                    .y = tl_box.y + tl_box.height / 2,
                },
                .delta = .{ .x = 0, .y = 12 },
            } });
            _ = try t.settle(ctx, &app);
        }
    }

    try T.expect(ctx.find_tag("workflow_opening") != null);
    try T.expect(try drawn_in(ctx, "workflow_opening_header", "pinned-wf"));
    try T.expect(try drawn_in(ctx, "workflow_opening_count", "0/1"));
    try T.expect(std.mem.find(u8, t.recorded(), "Latest workflow output line.") != null);

    // Verify cell metrics layout also renders cleanly without overlap.
    const cell_ctx = try titan.Context.create(gpa, .{});
    defer cell_ctx.destroy(gpa);
    var cell_t: Testing = .init(gpa, .cells(120, 40));
    defer cell_t.deinit();
    _ = try cell_t.settle(cell_ctx, &app);
    try T.expect(cell_ctx.find_tag("workflow_opening") != null);
    try T.expect(try drawn_in(cell_ctx, "workflow_opening_header", "pinned-wf"));
}

test "workflow opening: overflowing cell metrics and short terminals do not panic" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{.{ .id = "root", .status = .idle }});
    try app.set_current("root");
    app.wall_ms = 200_000;

    try app.update_subagent(.{
        .session = "wf_tall",
        .state = "running",
        .role = "workflow",
        .task = "step1()\nstep2()\nstep3()\nstep4()\nstep5()\nstep6()\nstep7()\nstep8()",
        .workflow = .{ .name = "tall-workflow", .state = "running" },
    });
    const member_ids = [_][]const u8{
        "m_01", "m_02", "m_03", "m_04", "m_05", "m_06",
        "m_07", "m_08", "m_09", "m_10", "m_11", "m_12",
    };
    for (member_ids, 0..) |id, i| {
        try app.update_subagent(.{
            .session = id,
            .state = if (i % 2 == 0) "done" else "running",
            .role = "subagent",
            .name = id,
            .phase = if (i < 6) "Build" else "Verify",
            .parent_id = "wf_tall",
            .task = "Execute workflow phase task",
        });
    }
    app.open_subagent(0);
    try load_subagent_messages(&app, "wf_tall", "Opening", "Timeline output row.", false);

    // Tall workflow in standard 80x24 cell terminal: natural height overflows timeline_lines on
    // frame 1b before settling; must not panic and must clamp opening height.
    {
        const ctx = try titan.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: Testing = .init(gpa, .cells(80, 24));
        defer t.deinit();
        _ = try t.settle(ctx, &app);

        const open_id = ctx.find_tag("workflow_opening") orelse return error.TagNotFound;
        const open_box = ctx.box_of(open_id) orelse return error.TagNotFound;
        try T.expect(open_box.height > 0);
        try T.expect(open_box.height <= 24);
        try T.expect(ctx.find_tag("timeline") != null);
    }

    // Short terminal (80x8, where 0 < center.timeline_lines < 4): clamped and bounded.
    {
        const ctx = try titan.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: Testing = .init(gpa, .cells(80, 8));
        defer t.deinit();
        _ = try t.settle(ctx, &app);

        const open_id = ctx.find_tag("workflow_opening") orelse return error.TagNotFound;
        const open_box = ctx.box_of(open_id) orelse return error.TagNotFound;
        try T.expect(open_box.height > 0);
        try T.expect(open_box.height <= 8);
    }

    // Extremely short terminal (80x6, where center.timeline_lines may be 0): no panic or overflow.
    {
        const ctx = try titan.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: Testing = .init(gpa, .cells(80, 6));
        defer t.deinit();
        _ = try t.settle(ctx, &app);

        if (ctx.find_tag("workflow_opening")) |open_id| {
            const open_box = ctx.box_of(open_id) orelse return error.TagNotFound;
            try T.expect(open_box.height <= 6);
        }
    }

    // Short pixel viewport (height < 350): timeline keeps usable height.
    {
        const ctx = try titan.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: Testing = .init(gpa, .pixels(.{ .width = 800, .height = 240 }, 1));
        defer t.deinit();
        _ = try t.settle(ctx, &app);

        const tl_id = ctx.find_tag("timeline") orelse return error.TagNotFound;
        const tl_box = ctx.box_of(tl_id) orelse return error.TagNotFound;
        try T.expect(tl_box.height > 0);
    }
}

fn expect_clipped_text_in_card(
    ctx: *titan.Context,
    needle: []const u8,
    viewport_width: f32,
) !void {
    const card_id = ctx.find_tag("workflow_opening_card") orelse return error.TagNotFound;
    const card_box = ctx.box_of(card_id) orelse return error.TagNotFound;
    const script_id = ctx.find_tag("workflow_script_preview") orelse return error.TagNotFound;
    const script_box = ctx.box_of(script_id) orelse return error.TagNotFound;

    try T.expect(card_box.width <= viewport_width + 0.5);
    try T.expect(script_box.x >= card_box.x - 0.5);
    try T.expect(script_box.x + script_box.width <= card_box.x + card_box.width + 0.5);

    var stack: [32]titan.metrics.Rect = undefined;
    var depth: usize = 0;
    var found = false;
    for (ctx.commands.items) |c| {
        switch (c.kind) {
            .scissor_start => {
                if (depth < stack.len) {
                    stack[depth] = c.box;
                    depth += 1;
                }
            },
            .scissor_end => {
                if (depth > 0) depth -= 1;
            },
            .text => |txt| {
                if (!std.mem.eql(u8, needle, ctx.event_text(txt.text))) continue;
                found = true;
                try T.expect(depth > 0);
                var clip_right = viewport_width;
                for (stack[0..depth]) |r| {
                    clip_right = @min(clip_right, r.x + r.width);
                }
                try T.expect(clip_right <= card_box.x + card_box.width + 0.5);
                try T.expect(clip_right <= script_box.x + script_box.width + 0.5);
            },
            else => {},
        }
    }
    try T.expect(found);
}

test "workflow opening: long single-line script clips within card in narrow pixel and cell" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{.{ .id = "root", .status = .idle }});
    try app.set_current("root");

    const long_line =
        "run_pipeline_step_with_a_very_long_unbroken_identifier_argument_0123456789" ++
        "_abcdefghijklmnopqrstuvwxyz_ABCDEFGHIJKLMNOPQRSTUVWXYZ_end_marker()";
    try app.update_subagent(.{
        .session = "wf_wide",
        .state = "running",
        .role = "workflow",
        .task = long_line,
        .workflow = .{ .name = "narrow-clip", .state = "running" },
    });
    app.open_subagent(0);

    // Narrow pixel viewport.
    {
        const ctx = try titan.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: Testing = .init(gpa, .pixels(.{ .width = 360, .height = 600 }, 1));
        defer t.deinit();
        _ = try t.settle(ctx, &app);
        try expect_clipped_text_in_card(ctx, long_line, 360);
    }

    // Narrow cell viewport.
    {
        const ctx = try titan.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: Testing = .init(gpa, .cells(40, 24));
        defer t.deinit();
        _ = try t.settle(ctx, &app);
        try expect_clipped_text_in_card(ctx, long_line, 40);
    }
}

test "workflow opening: sanitize_single_line clips multi-byte UTF-8 without splitting codepoints" {
    var buf: [workflow_opening.DETAIL_BYTES_MAX]u8 = undefined;

    // 119 ASCII bytes + 2-byte UTF-8 ("é", 0xC3 0xA9) = 121 bytes -> must clip to 119.
    var input_2: [121]u8 = undefined;
    @memset(input_2[0..119], 'a');
    input_2[119] = 0xC3;
    input_2[120] = 0xA9;
    const out_2 = workflow_opening.sanitize_single_line(&input_2, &buf);
    try T.expectEqual(@as(usize, 119), out_2.len);
    try T.expect(std.unicode.utf8ValidateSlice(out_2));

    // 118 ASCII bytes + 4-byte UTF-8 ("🚀", F0 9F 9A 80) = 122 bytes -> must clip to 118.
    var input_4: [122]u8 = undefined;
    @memset(input_4[0..118], 'b');
    @memcpy(input_4[118..122], "🚀");
    const out_4 = workflow_opening.sanitize_single_line(&input_4, &buf);
    try T.expectEqual(@as(usize, 118), out_4.len);
    try T.expect(std.unicode.utf8ValidateSlice(out_4));

    // 116 ASCII bytes + 4-byte UTF-8 = 120 bytes -> fits whole.
    var input_exact: [120]u8 = undefined;
    @memset(input_exact[0..116], 'c');
    @memcpy(input_exact[116..120], "🚀");
    const out_exact = workflow_opening.sanitize_single_line(&input_exact, &buf);
    try T.expectEqual(@as(usize, 120), out_exact.len);
    try T.expect(std.unicode.utf8ValidateSlice(out_exact));
}

test "workflow opening: extract_script prefers fallback task when timeline is paginated" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{.{ .id = "root", .status = .idle }});
    try app.set_current("root");

    // Paginated timeline (has_older = true): fallback_task wins over later-page user message.
    try load_subagent_messages(&app, "wf_page", "Later page user prompt", "Output", true);
    try T.expectEqualStrings(
        "initial_workflow_script()",
        workflow_opening.extract_script(&app.subagent_timeline, "initial_workflow_script()"),
    );

    // Non-paginated timeline (has_older = false): opening user message wins.
    try load_subagent_messages(&app, "wf_page", "Opening user script()", "Output", false);
    try T.expectEqualStrings(
        "Opening user script()",
        workflow_opening.extract_script(&app.subagent_timeline, "initial_workflow_script()"),
    );
}
test "workflow opening: prefers resolved workflow title over generic blueprint name" {
    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();

    try app.set_sessions(&.{.{ .id = "root", .status = .idle }});
    try app.set_current("root");
    try app.update_subagent(.{
        .session = "wf_lane_1",
        .state = "running",
        .role = "workflow",
        .name = "Fix sidebar workers",
        .workflow = .{
            .name = "lane",
            .step = 1,
            .verb = "start",
            .state = "running",
        },
    });
    app.open_subagent(0);
    _ = try t.settle(ctx, &app);
    try T.expect(try drawn_in(ctx, "workflow_opening_header", "Fix sidebar workers"));
}
