//! Unit tests for the pinned WorkflowOpeningBlock in workflow subagent views.

const std = @import("std");
const ymui = @import("ymui");
const client = @import("ymir_client");
const App = @import("app.zig").App;
const workflow_opening = @import("workflow_opening.zig");
const subagent_tabs = @import("subagent_tabs.zig");

const T = std.testing;
const gpa = T.allocator;
const Testing = ymui.testing.Testing;
const Icon = ymui.command.Icon;
const Rgba = ymui.command.Rgba;

fn drawn_in(ctx: *ymui.Context, tag: []const u8, expected: []const u8) !bool {
    const id = ctx.find_tag(tag) orelse return error.TagNotFound;
    const box = ctx.box_of(id) orelse return error.TagNotFound;
    for (ctx.commands.items) |c| {
        if (c.kind != .text) continue;
        if (!std.mem.eql(u8, expected, ctx.event_text(c.kind.text.text))) continue;
        const center: ymui.metrics.Point = .{
            .x = c.box.x + c.box.width / 2,
            .y = c.box.y + c.box.height / 2,
        };
        if (box.contains(center)) return true;
    }
    return false;
}

fn drawn_color_in(ctx: *ymui.Context, tag: []const u8, expected: []const u8) !?Rgba {
    const id = ctx.find_tag(tag) orelse return error.TagNotFound;
    const box = ctx.box_of(id) orelse return error.TagNotFound;
    for (ctx.commands.items) |c| {
        if (c.kind != .text) continue;
        if (!std.mem.eql(u8, expected, ctx.event_text(c.kind.text.text))) continue;
        const center: ymui.metrics.Point = .{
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

fn icons_in(ctx: *ymui.Context, tag: []const u8, out: []Icon) ![]Icon {
    const id = ctx.find_tag(tag) orelse return error.TagNotFound;
    const box = ctx.box_of(id) orelse return error.TagNotFound;
    var count: usize = 0;
    for (ctx.commands.items) |c| {
        if (c.kind != .text or c.data == .none) continue;
        const data = ctx.data.items[@backingInt(c.data)];
        if (data.icon == .none) continue;
        const center: ymui.metrics.Point = .{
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

fn click_tag(t: *Testing, ctx: *ymui.Context, app: *App, tag: []const u8) !void {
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
    const ctx = try ymui.Context.create(gpa, .{});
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
    try T.expectEqual(
        @as(?Rgba, ctx.options.theme.rgba(.accent)),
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
        @as(?Rgba, ctx.options.theme.rgba(.danger)),
        try drawn_color_in(ctx, "workflow_opening_status", "Failed"),
    );
}

test "workflow opening: clicking a member row opens that subagent thread" {
    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try ymui.Context.create(gpa, .{});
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
    const ctx = try ymui.Context.create(gpa, .{});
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
    const ctx = try ymui.Context.create(gpa, .{});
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
    const cell_ctx = try ymui.Context.create(gpa, .{});
    defer cell_ctx.destroy(gpa);
    var cell_t: Testing = .init(gpa, .cells(120, 40));
    defer cell_t.deinit();
    _ = try cell_t.settle(cell_ctx, &app);
    try T.expect(cell_ctx.find_tag("workflow_opening") != null);
    try T.expect(try drawn_in(cell_ctx, "workflow_opening_header", "pinned-wf"));
}
