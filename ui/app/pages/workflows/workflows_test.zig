//! The Workflows Studio through the ymui testing renderer, and its requests through a fake host.
const std = @import("std");
const builtin = @import("builtin");
const titan = @import("titan");
const ymir_client = @import("ymir_client");
const App = @import("../../app.zig").App;
const link = @import("../../services/link.zig");
const FakeHost = @import("../../services/link_test.zig").FakeHost;
const Studio = @import("Studio.zig");
const visual_graph = @import("visual_graph.zig");
const graph_canvas = @import("graph_canvas.zig");

const wire = ymir_client.wire;
const testing = std.testing;
const gpa = testing.allocator;

const REPLY_ID = 7;
const HOST_TIMEOUT_MS = 5000;

const CATALOG =
    \\{"id":7,"result":{"workflows":[
    \\{"name":"ship","tier":"project","path":".ymir/workflows/ship.zon",
    \\ "description":"Build and ship","when":"a release is due","tags":["release"],
    \\ "inputs":[{"name":"task","description":"What to ship","required":true}],
    \\ "stages_summary":"plan, code, review"},
    \\{"name":"bad","tier":"user","path":"~/.ymir/workflows/bad.zon",
    \\ "parse_error":"line 3: expected a field"},
    \\{"name":"lane","tier":"bundled","path":"lane.zon","description":"One isolated change"}
    \\]}}
;

const LANE =
    \\{"id":7,"result":{"name":"lane","tier":"bundled","path":"lane.zon",
    \\"source":".{ .name = \"lane\" }","graph":{"entry":"code","max_revisions":2,
    \\"stages":[{"id":"code","kind":"agent","role":"coder"},{"id":"accept","kind":"gate"}],
    \\"edges":[{"from":"code","to":"accept","label":"ok"},
    \\{"from":"accept","to":"code","label":"fail"}]}}}
;

const SHIP =
    \\{"id":7,"result":{"name":"ship","tier":"project","path":".ymir/workflows/ship.zon",
    \\"source":".{\n    .name = \"ship\",\n}\n"}}
;

const PROBLEM =
    \\{"id":7,"result":{"ok":false,"diagnostics":[
    \\{"line":2,"col":5,"field":"stages","message":"unknown stage reviwe"}]}}
;

const WARNING =
    \\{"id":7,"result":{"ok":true,"diagnostics":[
    \\{"line":2,"col":5,"field":"when","message":"no when hint"}]}}
;

const stages = [_]wire.WorkflowStageStatus{
    .{ .id = "code", .kind = .agent, .state = .done, .role = "coder", .elapsed_ms = 61_000 },
    .{ .id = "accept", .kind = .gate, .state = .waiting },
    .{ .id = "merge", .kind = .script, .state = .pending },
};
const edges = [_]wire.WorkflowEdge{
    .{ .from = "code", .to = "accept", .label = .ok },
    .{ .from = "accept", .to = "code", .label = .fail },
};

fn waiting_run() wire.SubagentInfo {
    return .{
        .session = "run_1",
        .state = "running",
        .workflow = .{ .name = "ship", .graph = .{
            .run_id = "run_1",
            .workflow_name = "ship",
            .state = .running,
            .active_stage = "accept",
            .iteration = 1,
            .max_revisions = 3,
            .cost_usd = 0.42,
            .elapsed_ms = 90_000,
            .stages = &stages,
            .edges = &edges,
            .pending_gate = .{
                .stage_id = "accept",
                .question = "Merge this change?",
                .options = &.{ "merge", "wait" },
            },
        } },
    };
}

const Screen = struct {
    app: App,
    ctx: *titan.Context,
    t: titan.testing.Testing,
    arena: std.heap.ArenaAllocator,

    fn init(screen: *Screen, width: f32) !void {
        screen.app = .init(gpa);
        errdefer screen.app.deinit();
        screen.ctx = try titan.Context.create(gpa, .{});
        errdefer screen.ctx.destroy(gpa);
        screen.t = .init(gpa, .pixels(.{ .width = width, .height = 800 }, 1));
        errdefer screen.t.deinit();
        screen.arena = .init(gpa);
        errdefer screen.arena.deinit();
        try screen.app.set_sessions(&.{.{ .id = "s_1", .title = "One", .status = .idle }});
        try screen.app.set_current("s_1");
        try screen.settle();
    }

    fn deinit(screen: *Screen) void {
        screen.arena.deinit();
        screen.t.deinit();
        screen.ctx.destroy(gpa);
        screen.app.deinit();
    }

    fn settle(screen: *Screen) !void {
        _ = try screen.t.settle(screen.ctx, &screen.app);
    }

    fn open(screen: *Screen, tab: Studio.StudioTab) !void {
        screen.app.open_workflows(screen.ctx);
        screen.app.workflows.select_tab(tab);
        try screen.settle();
    }

    fn click(screen: *Screen, tag: []const u8) !void {
        try screen.t.click_tag(screen.ctx, tag);
        try screen.settle();
    }

    fn has(screen: *Screen, tag: []const u8) bool {
        return screen.ctx.find_tag(tag) != null;
    }

    fn draws(screen: *Screen, text: []const u8) !void {
        if (std.mem.find(u8, screen.t.recorded(), text) != null) return;
        std.debug.print("not drawn: {s}\n", .{text});
        return error.TextNotDrawn;
    }

    /// The host answers the request `op` with `line`.
    fn answer(screen: *Screen, op: Studio.Op, line: []const u8) !void {
        const studio = &screen.app.workflows;
        studio.wanted.remove(op);
        studio.in_flight.set(op, REPLY_ID);
        try studio.receive(gpa, REPLY_ID, line, screen.app.wall_ms);
        screen.ctx.refresh(@src());
        try screen.settle();
    }

    /// The next request of the studio, which must be `op`.
    fn sent(
        screen: *Screen,
        comptime op: Studio.Op,
    ) !@FieldType(Studio.Call, @tagName(op)) {
        const call = try screen.app.workflows.take_call(screen.arena.allocator(), .{
            .root = "/repo",
            .session = "s_1",
        }) orelse return error.NothingSent;
        try testing.expectEqual(op, std.meta.activeTag(call));
        return @field(call, @tagName(op));
    }
};

test "workflows: the palette opens the studio, and Escape closes it" {
    var screen: Screen = undefined;
    try screen.init(1280);
    defer screen.deinit();
    for (0..2) |_| {
        screen.app.palette.open_command();
        screen.ctx.refresh(@src());
        try screen.settle();
        try screen.t.write_text("Workflows Studio");
        try screen.settle();
        try screen.t.press_key(.enter, .{});
        try screen.settle();
        try testing.expect(screen.app.workflows.open);
        try testing.expect(!screen.app.palette.shown);
        try testing.expect(screen.has("workflows_modal"));
        const params = try screen.sent(.catalog);
        try testing.expectEqualStrings("/repo", params.root.?);
        try screen.t.press_key(.escape, .{});
        try screen.settle();
        try testing.expect(!screen.app.workflows.open);
        try testing.expect(!screen.has("workflows_modal"));
    }
}

test "workflows: the studio moves to a page tab and back" {
    var screen: Screen = undefined;
    try screen.init(1280);
    defer screen.deinit();
    try screen.open(.catalog);
    try screen.click("workflows_pop_out");
    try testing.expect(screen.app.workflows.popped);
    try testing.expect(!screen.has("workflows_modal"));
    try testing.expect(screen.has("page_tab_workflows"));
    try screen.draws("Workflow Catalog");
    try screen.click("page_tab_close_workflows");
    try testing.expect(!screen.app.workflows.open);
}

test "workflows: the catalog filters by tier and by text, and marks a broken file" {
    var screen: Screen = undefined;
    try screen.init(1280);
    defer screen.deinit();
    try screen.open(.catalog);
    try screen.answer(.catalog, CATALOG);
    for ([_][]const u8{ "workflows_entry.0", "workflows_entry.1", "workflows_entry.2" }) |tag| {
        try testing.expect(screen.has(tag));
    }
    try testing.expect(screen.has("workflows_broken.1"));
    try testing.expect(!screen.has("workflows_broken.0"));
    try screen.draws("line 3: expected a field");
    try screen.draws("When: a release is due");
    try screen.draws("1 required input · #release");
    try screen.draws("plan, code, review");

    // All, Project, User, Bundled.
    for (1..4) |filter| {
        var buffer: [32]u8 = undefined;
        try screen.click(try std.mem.print(&buffer, "workflows_tier.{d}", .{filter}));
        for (0..3) |index| {
            const tag = try std.mem.print(&buffer, "workflows_entry.{d}", .{index});
            try testing.expectEqual(index + 1 == filter, screen.has(tag));
        }
    }
    try screen.click("workflows_tier.0");
    try screen.click("workflows_search");
    try screen.t.write_text("RELEASE");
    try screen.settle();
    try testing.expect(screen.has("workflows_entry.0"));
    try testing.expect(!screen.has("workflows_entry.1"));
    try testing.expect(!screen.has("workflows_entry.2"));
}

test "workflows: a run needs its required inputs, then sends them" {
    var screen: Screen = undefined;
    try screen.init(1280);
    defer screen.deinit();
    try screen.open(.catalog);
    try screen.answer(.catalog, CATALOG);
    // A broken file has no form.
    try screen.click("workflows_run.1");
    try testing.expect(!screen.has("workflows_form"));
    try screen.click("workflows_run.0");
    try screen.click("workflows_start");
    try testing.expectError(error.NothingSent, screen.sent(.start));
    try screen.draws("Missing required input: task");
    try screen.click("workflows_input.0");
    try screen.t.write_text("v2");
    try screen.settle();
    try screen.click("workflows_model");
    try screen.t.write_text("acme/fast");
    try screen.settle();
    try screen.click("workflows_start");
    const params = try screen.sent(.start);
    try testing.expectEqualStrings("s_1", params.session);
    try testing.expectEqualStrings("ship", params.name);
    try testing.expectEqual(.project, params.tier.?);
    try testing.expectEqualStrings("acme/fast", params.model);
    try testing.expectEqual(null, params.effort);
    try testing.expectEqualStrings("v2", params.args.?.object.get("task").?.string);
    try screen.answer(.start,
        \\{"id":7,"result":{"run_id":"run_9"}}
    );
    try testing.expectEqual(.runs, screen.app.workflows.tab);
    try testing.expectEqualStrings("run_9", (try screen.sent(.run)).run_id);
}

test "workflows: a bundled file is read-only, and a fork saves it to the project" {
    var screen: Screen = undefined;
    try screen.init(1280);
    defer screen.deinit();
    const studio = &screen.app.workflows;
    try screen.open(.catalog);
    try screen.answer(.catalog, CATALOG);
    try screen.click("workflows_edit.2");
    const get = try screen.sent(.open);
    try testing.expectEqualStrings("lane", get.name);
    try testing.expectEqual(.bundled, get.tier.?);
    try screen.answer(.open, LANE);
    try screen.draws("Fork to Project");
    try screen.draws("Fork to User");
    try screen.draws("ok → accept");
    try screen.draws("↺ code");
    try screen.click("workflows_source");
    try screen.t.write_text("x");
    try screen.settle();
    try testing.expect(!studio.builder.dirty());
    studio.request_save(.bundled);
    try testing.expect(!studio.wanted.contains(.save));
    try testing.expect(std.mem.find(u8, studio.notice.text.get(), "fork it") != null);

    try screen.click("workflows_save_project");
    const save = try screen.sent(.save);
    try testing.expectEqual(.project, save.tier);
    try testing.expectEqualStrings("lane", save.name);
    try testing.expectEqualStrings(".{ .name = \"lane\" }", save.source);
    try screen.answer(.save,
        \\{"id":7,"result":{"saved":true,"path":".ymir/workflows/lane.zon"}}
    );
    try testing.expectEqual(.project, studio.builder.tier);
    try screen.draws("Saved .ymir/workflows/lane.zon");
    try screen.draws("Save .zon");
}

test "workflows: a save refuses a bad name, and asks before it replaces another file" {
    var screen: Screen = undefined;
    try screen.init(1280);
    defer screen.deinit();
    const studio = &screen.app.workflows;
    try screen.open(.builder);
    try screen.answer(.catalog, CATALOG);
    studio.request_open("lane", .bundled);
    try screen.answer(.open, LANE);
    for ([_][]const u8{ "", "../up", "-x", "a b" }) |name| {
        studio.builder.name = .of(name);
        try screen.click("workflows_save_project");
        try testing.expect(!studio.wanted.contains(.save));
    }
    studio.builder.name = .of("ship");
    try screen.click("workflows_save_project");
    try testing.expect(!studio.wanted.contains(.save));
    try screen.draws("save again to replace it");
    try screen.click("workflows_save_project");
    try testing.expectEqualStrings("ship", (try screen.sent(.save)).name);
}

test "workflows: typing checks the source once it stops, and a problem moves the caret" {
    var screen: Screen = undefined;
    try screen.init(1280);
    defer screen.deinit();
    const studio = &screen.app.workflows;
    try screen.open(.builder);
    studio.request_open("ship", .project);
    try screen.answer(.open, SHIP);
    try testing.expect(screen.has("workflows_valid"));
    _ = try screen.sent(.catalog);
    try screen.click("workflows_source");
    try screen.t.write_text("x");
    try screen.settle();
    try testing.expect(studio.builder.dirty());
    // The test clock can pass the delay while the frames settle.
    if (!studio.wanted.contains(.validate)) {
        const due_ms = studio.builder.validate_at_ms;
        try testing.expect(due_ms != 0);
        try testing.expectEqual(due_ms, studio.validate_due(due_ms - 1, false).?);
        try testing.expectEqual(null, studio.validate_due(due_ms, false));
    }
    const check = try screen.sent(.validate);
    try testing.expectEqualStrings(studio.builder.source.text(), check.source);

    try screen.answer(.validate, PROBLEM);
    try testing.expect(!screen.has("workflows_valid"));
    try testing.expect(screen.has("workflows_problem.0"));
    try screen.draws("unknown stage reviwe");
    try screen.draws("Line 2, column 5");
    try screen.draws("stages");
    try screen.click("workflows_goto.0");
    const line_start = std.mem.findScalar(u8, studio.builder.source.text(), '\n').? + 1;
    try screen.t.write_text("y");
    try screen.settle();
    try testing.expectEqual('y', studio.builder.source.text()[line_start + 4]);

    try screen.answer(.validate, WARNING);
    try screen.draws("no when hint");
    try testing.expect(studio.builder.result().?.ok);

    // The unsaved text stays when another file is asked for.
    studio.request_open("lane", .bundled);
    try testing.expect(!studio.wanted.contains(.open));
    try testing.expect(studio.builder.dirty());
}

test "workflows: the source editor fills its pane with lines" {
    var screen: Screen = undefined;
    try screen.init(1280);
    defer screen.deinit();
    const studio = &screen.app.workflows;
    try screen.open(.builder);
    studio.request_open("ship", .project);
    try screen.answer(.open, SHIP);
    var source: std.Io.Writer.Allocating = .init(gpa);
    defer source.deinit();
    for (1..41) |line| try source.writer.print("// row {d};\n", .{line});
    try studio.builder.source.set(source.written());
    studio.builder.go_to(15, 1);
    screen.ctx.refresh(@src());
    try screen.settle();
    try screen.draws("// row 1;");
    try screen.draws("// row 15;");
    try screen.draws("// row 20;");
}

test "workflows: a live graph draws its stages, and a stopped run needs a second press" {
    for ([_]f32{ 1280, 700 }) |width| {
        var screen: Screen = undefined;
        try screen.init(width);
        defer screen.deinit();
        try screen.open(.runs);
        _ = try screen.sent(.catalog);
        const running = waiting_run();
        screen.app.note_workflows(&.{ running, .{ .session = "run_2", .state = "running" } });
        try testing.expectEqual(1, screen.app.workflows.runs.items.len);
        screen.ctx.refresh(@src());
        try screen.settle();
        try screen.click("workflows_run_row.0");
        try testing.expectEqualStrings("run_1", (try screen.sent(.run)).run_id);
        screen.app.workflows.in_flight.set(.run, 0);
        for ([_][]const u8{
            "workflows_stage.0", "workflows_stage.1", "workflows_stage.2", "workflows_gate",
        }) |tag| try testing.expect(screen.has(tag));
        try screen.draws("waiting gate");
        try screen.draws("1m 01s");
        try screen.draws("Iteration 1/3");
        try screen.draws("$0.42");
        try screen.draws("Merge this change?");
        // The narrow layout draws the edges below the clip of the detail.
        if (width == 1280) try screen.draws("on ok → accept");

        try screen.click("workflows_pause");
        try testing.expectEqual(.pause, (try screen.sent(.control)).action);
        try screen.click("workflows_cancel");
        try testing.expectError(error.NothingSent, screen.sent(.control));
        try screen.click("workflows_confirm");
        const cancel = try screen.sent(.control);
        try testing.expectEqual(.cancel, cancel.action);
        try testing.expectEqualStrings("run_1", cancel.run_id);
    }
}

test "workflows: a gate sends approve and reject with the note" {
    var screen: Screen = undefined;
    try screen.init(1280);
    defer screen.deinit();
    const studio = &screen.app.workflows;
    try screen.open(.runs);
    _ = try screen.sent(.catalog);
    const running = waiting_run();
    screen.app.note_workflows(&.{running});
    studio.select_run("run_1");
    _ = try screen.sent(.run);
    screen.ctx.refresh(@src());
    try screen.settle();
    try screen.click("workflows_option.1");
    try screen.click("workflows_reject");
    const reject = try screen.sent(.control);
    try testing.expectEqual(.reject_gate, reject.action);
    try testing.expectEqualStrings("run_1", reject.run_id);
    try testing.expectEqualStrings("wait", reject.note);
    // A refusal of the host keeps the note and shows its words.
    try screen.answer(.control,
        \\{"id":7,"error":{"code":-32000,"message":"no gate waits"}}
    );
    try screen.draws("no gate waits");
    try testing.expectEqualStrings("wait", studio.gate_note.get());
    try screen.click("workflows_approve");
    try testing.expectEqual(.approve_gate, (try screen.sent(.control)).action);
    try screen.answer(.control,
        \\{"id":7,"result":{"run_id":"run_1","action":"approve_gate"}}
    );
    try testing.expectEqual(0, studio.gate_note.len);
    _ = try screen.sent(.run);
}

test "workflows: a gate answer goes over the link and its reply comes back" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var host: FakeHost = try .init(io);
    defer host.deinit(io);
    var client: ymir_client.Client = try .init(gpa, io, .{
        .name = "workflows-test",
        .timeout_ms = HOST_TIMEOUT_MS,
    });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(io);
    defer peer.close(io);
    var app: App = .init(gpa);
    defer app.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const studio = &app.workflows;
    studio.selected_run = .of("run_1");
    studio.gate_note = .of("ship it");
    studio.request_control(.approve_gate);
    try testing.expect(link.has_pending_work(&app));
    try link.perform(&app, &client, arena, .{ .root = "/repo" });
    try testing.expect(!link.has_pending_work(&app));

    var read_buffer: [4096]u8 = undefined;
    var reader = peer.reader(io, &read_buffer);
    const line = try reader.interface.takeDelimiter('\n') orelse return error.NothingSent;
    const Request = struct { id: i64, method: []const u8, params: wire.WorkflowControlParams };
    const request = try std.json.parseFromSliceLeaky(Request, arena, line, .{
        .ignore_unknown_fields = true,
    });
    try testing.expectEqualStrings("workflow/control", request.method);
    try testing.expectEqual(.approve_gate, request.params.action);
    try testing.expectEqualStrings("run_1", request.params.run_id);
    try testing.expectEqualStrings("ship it", request.params.note);
    try testing.expectEqual(request.id, studio.in_flight.get(.control));

    var writer = peer.writer(io, &.{});
    try writer.interface.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":" ++
        "{{\"run_id\":\"run_1\",\"action\":\"approve_gate\"}}}}\n", .{request.id});
    const handle = client.wait_handle() orelse return error.NotConnected;
    _ = try ymir_client.Wake.wait_ready(handle, HOST_TIMEOUT_MS);
    _ = try link.drain_async(&app, &client, arena, .{ .root = "/repo" });
    try testing.expectEqual(0, studio.in_flight.get(.control));
    try testing.expectEqualStrings("Gate approved", studio.notice.text.get());

    // The run is read again; a lost link ends that wait with a notice.
    try link.perform(&app, &client, arena, .{ .root = "/repo" });
    const id = studio.in_flight.get(.run);
    try testing.expect(id != 0);
    client.cancel_async_id(id);
    try link.perform(&app, &client, arena, .{ .root = "/repo" });
    try testing.expect(!studio.busy(.run));
    try testing.expect(std.mem.startsWith(u8, studio.notice.text.get(), "Could not read the run"));
}
test "workflows studio v2: sidebar, creation flow, lanes board, inspector, live zon" {
    var screen: Screen = undefined;
    try screen.init(1280);
    defer screen.deinit();
    const studio = &screen.app.workflows;
    try screen.open(.catalog);
    try screen.answer(.catalog, CATALOG);

    // Workflows sidebar rail + `+ New` creation flow
    try testing.expect(screen.has("workflows_sidebar"));
    try testing.expect(screen.has("workflows_new_btn"));
    try screen.click("workflows_new_btn");
    try testing.expect(studio.visual.create_open);
    try testing.expect(screen.has("workflows_create_panel"));

    // Pick Fanout template and create workflow
    try screen.click("workflows_tpl_fanout");
    try testing.expectEqual(.fanout, studio.visual.create_template);
    try screen.click("workflows_create_submit");
    try testing.expect(!studio.visual.create_open);
    try testing.expectEqual(.builder, studio.tab);
    try testing.expect(studio.builder.loaded);
    try testing.expectEqual(@as(usize, 3), studio.visual.stage_count);

    // Visual board, validation banner, stage inspector, and live .zon pane all render
    try testing.expect(screen.has("workflows_board"));
    try testing.expect(screen.has("workflows_validation_banner"));
    try testing.expect(screen.has("workflows_inspector"));
    try testing.expect(screen.has("workflows_zon_pane"));
    try testing.expect(std.mem.find(u8, studio.builder.source.text(), ".id = \"workers\"") != null);
    try testing.expect(std.mem.find(u8, studio.builder.source.text(), ".kind = .parallel") != null);
    try testing.expect(std.mem.find(u8, studio.builder.source.text(), ".branches = .{") != null);

    // Add a Gate stage and verify live .zon updates
    try screen.click("workflows_add_gate");
    try testing.expectEqual(@as(usize, 4), studio.visual.stage_count);
    try testing.expect(std.mem.find(u8, studio.builder.source.text(), ".kind = .gate") != null);

    // Zoom controls update zoom percentage and reset returns to 100%
    const zoom_before = studio.visual.zoom_pct;
    try screen.click("workflows_zoom_in");
    try testing.expect(studio.visual.zoom_pct > zoom_before);
    try screen.click("workflows_zoom_reset");
    try testing.expectEqual(@as(u16, 100), studio.visual.zoom_pct);
    try screen.click("workflows_zoom_fit");
    try testing.expect(studio.visual.zoom_pct >= 45 and studio.visual.zoom_pct <= 115);
}

test "workflows studio v2: opening zon hydrates losslessly and locks advanced files" {
    var screen: Screen = undefined;
    try screen.init(1280);
    defer screen.deinit();
    const studio = &screen.app.workflows;
    try screen.open(.catalog);
    try screen.answer(.catalog, CATALOG);

    // 1. Open a standard editable .zon workflow (with inputs, tags, when, task, check .of)
    const standard_reply =
        "{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{" ++
        " \"name\":\"lane\",\"tier\":\"project\",\"path\":\".ymir/workflows/lane.zon\"," ++
        " \"format\":\"zon\"," ++
        " \"source\":\".{\\n .name = \\\"lane\\\",\\n .description = \\\"Ship safely\\\",\\n" ++
        " .when = \\\"Feature change\\\",\\n .tags = .{ \\\"zig\\\", \\\"lane\\\" },\\n" ++
        " .inputs = .{ .{ .name = \\\"task\\\", .required = true } },\\n" ++
        " .entry = \\\"code\\\",\\n .stages = .{\\n" ++
        "  .{ .id = \\\"code\\\", .kind = .agent, .role = .code, .worktree = true," ++
        " .task = \\\"Keep this prompt: {task}\\\", .on_ok = \\\"verify\\\"," ++
        " .on_fail = \\\"block\\\" },\\n" ++
        "  .{ .id = \\\"verify\\\", .kind = .check, .of = \\\"code\\\"," ++
        " .on_ok = \\\"done\\\", .on_fail = \\\"code\\\" },\\n },\\n}\\n\",\n" ++
        \\ "diagnostics":[],
        \\ "graph":{"entry":"code","max_revisions":2,
        \\  "stages":[{"id":"code","kind":"agent","role":"code"},
        \\   {"id":"verify","kind":"check","role":""}],
        \\  "edges":[{"from":"code","to":"verify","label":"ok"},
        \\   {"from":"verify","to":"done","label":"ok"}]}
        \\}}
        ;
    studio.request_open("lane", .project);
    try screen.settle();
    try screen.answer(.open, standard_reply);
    try testing.expect(studio.visual.lossless);
    try testing.expectEqualStrings("Keep this prompt: {task}", studio.visual.stages[0].task.get());
    try testing.expectEqualStrings("code", studio.visual.stages[1].of.get());

    // Visual edit preserves existing task, check .of, tags, when, and inputs
    try screen.click("workflows_add_gate");
    const std_src = studio.builder.source.text();
    try testing.expect(std.mem.find(u8, std_src, "Keep this prompt: {task}") != null);
    try testing.expect(std.mem.find(u8, std_src, ".of = \"code\"") != null);
    try testing.expect(std.mem.find(u8, std_src, ".when = \"Feature change\"") != null);
    try testing.expect(std.mem.find(u8, std_src, ".tags = .{ \"zig\", \"lane\" }") != null);

    // 2. Open an advanced .zon workflow with callbacks: visual board locks to preview-only
    const advanced_reply =
        "{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{" ++
        " \"name\":\"adv\",\"tier\":\"project\",\"path\":\".ymir/workflows/adv.zon\"," ++
        " \"format\":\"zon\"," ++
        " \"source\":\".{\\n .name = \\\"adv\\\",\\n .callbacks = \\\"adv_cb.lua\\\",\\n" ++
        " .entry = \\\"work\\\",\\n .stages = .{\\n" ++
        "  .{ .id = \\\"work\\\", .kind = .agent, .role = .code," ++
        " .task = \\\"Never wipe this\\\" },\\n },\\n}\\n\",\n" ++
        \\ "diagnostics":[],
        \\ "graph":{"entry":"work","max_revisions":2,
        \\  "stages":[{"id":"work","kind":"agent","role":"code"}],
        \\  "edges":[{"from":"work","to":"done","label":"ok"}]}
        \\}}
        ;
    studio.request_open("adv", .project);
    try screen.settle();
    try screen.answer(.open, advanced_reply);
    try testing.expect(!studio.visual.lossless);
    try testing.expect(screen.has("workflows_visual_locked"));
    try testing.expect(!screen.has("workflows_add_gate"));
    const adv_src = studio.builder.source.text();
    try testing.expect(std.mem.find(u8, adv_src, ".callbacks = \"adv_cb.lua\"") != null);
    try testing.expect(std.mem.find(u8, adv_src, "Never wipe this") != null);

    // Duplicating a non-lossless workflow preserves builder.source verbatim
    try studio.duplicate_current(std.testing.allocator);
    const dup_src = studio.builder.source.text();
    try testing.expect(std.mem.find(u8, dup_src, ".callbacks = \"adv_cb.lua\"") != null);
    try testing.expect(std.mem.find(u8, dup_src, "Never wipe this") != null);
}

test "workflows studio v2: manual zon edits after visual edit sync immediately and never wipe" {
    var screen: Screen = undefined;
    try screen.init(1280);
    defer screen.deinit();
    const studio = &screen.app.workflows;
    try screen.open(.catalog);
    try screen.answer(.catalog, CATALOG);

    // Create a lossless workflow and perform a visual edit in Graph mode
    try screen.click("workflows_new_btn");
    try screen.click("workflows_create_submit");
    try testing.expect(studio.visual.lossless);
    try testing.expectEqual(@as(?u64, studio.builder.source.version), studio.visual_source_version);

    studio.visual.split_mode = .graph;
    try screen.settle();
    try screen.click("workflows_add_gate");
    try testing.expectEqual(@as(?u64, studio.builder.source.version), studio.visual_source_version);
    // Graph mode still schedules validation on visual edits
    try testing.expect(studio.builder.validate_at_ms > 0 or studio.wanted.contains(.validate));

    // Switch to Split mode and manually edit .zon with a valid lossless description change
    studio.visual.split_mode = .split;
    try screen.settle();
    const valid_manual =
        ".{\n .name = \"my_workflow\",\n .description = \"Manual edit kept\",\n" ++
        " .entry = \"code\",\n .stages = .{\n" ++
        "  .{ .id = \"code\", .kind = .agent, .role = .code," ++
        " .task = \"Keep manual task\", .on_ok = \"done\" },\n },\n}\n";
    try studio.builder.source.set(valid_manual);
    studio.sync_visual_from_source(std.testing.allocator);
    try testing.expectEqual(@as(?u64, null), studio.visual_source_version);
    try testing.expect(studio.visual.lossless);
    try testing.expectEqualStrings("Manual edit kept", studio.visual.description.get());

    // Clicking a visual control BEFORE VALIDATE_DELAY_MS preserves the manual .zon edit
    try screen.settle();
    try screen.click("workflows_add_gate");
    const after_visual = studio.builder.source.text();
    try testing.expect(std.mem.find(u8, after_visual, "Manual edit kept") != null);
    try testing.expect(std.mem.find(u8, after_visual, "Keep manual task") != null);

    // Manually typing an unparseable edit in the code editor immediately locks visual controls
    try screen.click("workflows_source");
    try screen.t.write_text("broken_syntax");
    try screen.settle();
    try testing.expectEqual(@as(?u64, null), studio.visual_source_version);
    try testing.expect(!studio.visual.lossless);
    try testing.expect(screen.has("workflows_visual_locked"));
    try testing.expect(!screen.has("workflows_add_gate"));

    // Editing .zon to add .callbacks after a visual edit: .validate syncs and keeps lossless=false
    try studio.builder.source.set(valid_manual);
    studio.sync_visual_from_source(std.testing.allocator);
    try screen.settle();
    try screen.click("workflows_add_gate");
    try testing.expectEqual(@as(?u64, studio.builder.source.version), studio.visual_source_version);

    const with_callbacks =
        ".{\n .name = \"my_workflow\",\n .callbacks = \"hooks.lua\",\n" ++
        " .entry = \"code\",\n .stages = .{\n" ++
        "  .{ .id = \"code\", .kind = .agent, .role = .code, .task = \"Keep me\" },\n },\n}\n";
    try studio.builder.source.set(with_callbacks);
    // Even before typed.changed fires, source.version != visual_source_version so .validate syncs
    try testing.expect(studio.visual_source_version != studio.builder.source.version);
    studio.builder.validated_version = studio.builder.source.version;
    studio.in_flight.set(.validate, 77);
    const validate_reply =
        \\{"jsonrpc":"2.0","id":77,"result":{
        \\ "ok":true,"diagnostics":[],
        \\ "graph":{"entry":"code","max_revisions":2,
        \\  "stages":[{"id":"code","kind":"agent","role":"code"}],
        \\  "edges":[{"from":"code","to":"done","label":"ok"}]}
        \\}}
    ;
    try studio.receive(std.testing.allocator, 77, validate_reply, 0);
    try testing.expect(!studio.visual.lossless);
    try screen.settle();
    try testing.expect(screen.has("workflows_visual_locked"));
    const kept = studio.builder.source.text();
    try testing.expect(std.mem.find(u8, kept, ".callbacks = \"hooks.lua\"") != null);
}

test "workflows studio v2: interactive DAG graph canvas, loop rework, Full Canvas, skills and externals" {
    var screen: Screen = undefined;
    try screen.init(1280);
    defer screen.deinit();
    const studio = &screen.app.workflows;

    // Opening Workflows Studio lands directly in the Builder shell with no Catalog/Builder/Runs bar
    screen.app.open_workflows(screen.ctx);
    try screen.settle();
    try testing.expectEqual(.builder, studio.tab);
    try testing.expect(!screen.has("workflows_tab"));
    try testing.expect(screen.has("workflows_sidebar"));
    try testing.expect(screen.has("wf_graph_canvas"));
    try screen.draws("Workflow .zon Files");
    try screen.draws("WorkflowSpec");

    // Create Fanout workflow and verify interactive canvas + + Loop rework stage
    try screen.click("workflows_new_btn");
    try screen.click("workflows_tpl_fanout");
    try screen.click("workflows_create_submit");
    try testing.expect(screen.has("wf_graph_canvas"));
    try screen.click("workflows_add_loop");
    try testing.expectEqual(@as(usize, 4), studio.visual.stage_count);
    try testing.expect(std.mem.find(u8, studio.builder.source.text(), ".kind = .check") != null);

    // Full Canvas toggles bottom Stage Inspector drawer cleanly
    try testing.expect(screen.has("workflows_inspector"));
    try screen.click("workflows_full_canvas");
    try testing.expect(studio.visual.camera.detail_collapsed);
    try testing.expect(!screen.has("workflows_inspector"));
    try screen.click("workflows_full_canvas");
    try testing.expect(!studio.visual.camera.detail_collapsed);
    try testing.expect(screen.has("workflows_inspector"));

    // Add a skill via StageSpec inspector and verify .zon serialization
    studio.visual.selected = 0;
    studio.visual.skill_input = .of("zig-lang");
    screen.ctx.refresh(@src());
    try screen.settle();
    try screen.click("workflows_insp_add_skill");
    try testing.expect(std.mem.find(u8, studio.builder.source.text(), ".skills = .{ \"zig-lang\" }") != null);

    // Attach external tool satellite via External Tools tab
    studio.visual.inspector_tab = .externals;
    screen.ctx.refresh(@src());
    try screen.settle();
    try screen.click("workflows_ext_add_search");
    try testing.expectEqual(@as(usize, 1), studio.visual.stages[0].external_count);
}

test "workflows studio v2: live workflow run monitor renders DAG canvas, Chat jump, and Edit in Builder" {
    var screen: Screen = undefined;
    try screen.init(1400);
    defer screen.deinit();

    try screen.app.update_subagent(.{
        .session = "wf_live_1",
        .state = "running",
        .role = "workflow",
        .name = "Ship Workbench v2",
        .workflow = .{ .name = "lane", .state = "running" },
        .started_ms = 1000,
    });
    try screen.app.update_subagent(.{
        .session = "child_a",
        .state = "done",
        .role = "subagent",
        .name = "Worker A",
        .phase = "Parallel",
        .parent_id = "wf_live_1",
        .model = "claude-sonnet-4",
        .started_ms = 1000,
        .ended_ms = 25000,
        .result = "Implemented canvas",
    });
    try screen.app.update_subagent(.{
        .session = "child_b",
        .state = "running",
        .role = "reviewer",
        .name = "Worker B",
        .phase = "Parallel",
        .parent_id = "wf_live_1",
        .model = "gpt-5.4",
        .started_ms = 2000,
        .running_tool = .{ .call = "zig build check_clients", .since_ms = 5000 },
    });
    screen.app.wall_ms = 30000;
    screen.app.open_subagent(0);
    try screen.settle();

    // Renders live run monitor with shared DAG canvas, top bar, and 2-column live drawer (no empty Starting... view)
    try testing.expect(screen.has("wf_graph_canvas"));
    try testing.expect(screen.has("wf_live_edit_builder"));
    try testing.expect(screen.has("wf_live_open_chat"));
    try screen.draws("Ship Workbench v2");
    try screen.draws("LIVE CHAT & AGENT COMMUNICATION");
    try screen.draws("ACTIVE EXECUTION STATE");
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "Starting…") == null);

    // Clicking Open <stage> Chat → jumps straight into the selected child subagent chat
    try screen.click("wf_live_open_chat");
    const active_tab = screen.app.active_subagent_tab().?;
    try testing.expectEqualStrings("child_a", screen.app.subagents.session_id(screen.app.subagents.index_at(active_tab)));

    // Switch back to workflow and click Edit .zon in Builder → to open Workflows Studio directly in Builder
    screen.app.open_subagent(0);
    try screen.settle();
    try screen.click("wf_live_edit_builder");
    try testing.expect(screen.app.workflows.open);
    try testing.expectEqual(.builder, screen.app.workflows.tab);
}

test "workflows studio v2: fresh open populates .zon Code pane and Delete Stage updates .zon" {
    var screen: Screen = undefined;
    try screen.init(1280);
    defer screen.deinit();
    const studio = &screen.app.workflows;

    // Fresh open immediately populates valid .zon source so .zon Code never renders blank
    screen.app.open_workflows(screen.ctx);
    try screen.settle();
    try testing.expect(studio.builder.loaded);
    try testing.expect(std.mem.find(u8, studio.builder.source.text(), ".stages = .{") != null);

    studio.visual.split_mode = .code;
    screen.ctx.refresh(@src());
    try screen.settle();
    try testing.expect(screen.has("workflows_zon_pane"));
    try screen.draws("Copy .zon");

    // Deleting the last stage updates .zon source and does not read a stale stage slot
    studio.visual.split_mode = .graph;
    studio.visual.root_selected = false;
    const count_before = studio.visual.stage_count;
    try testing.expect(count_before >= 2);
    const last_id_copy = studio.visual.stages[count_before - 1].id;
    studio.visual.selected = count_before - 1;
    screen.ctx.refresh(@src());
    try screen.settle();
    try testing.expect(screen.has("workflows_stage_delete"));
    try screen.click("workflows_stage_delete");

    try testing.expectEqual(count_before - 1, studio.visual.stage_count);
    var needle_buf: [64]u8 = undefined;
    const deleted_needle = try std.mem.print(&needle_buf, ".id = \"{s}\"", .{last_id_copy.get()});
    try testing.expect(std.mem.find(u8, studio.builder.source.text(), deleted_needle) == null);
}

test "workflows studio v2: non-agent skills/commands lock lossless mode and hide editor controls" {
    var screen: Screen = undefined;
    try screen.init(1280);
    defer screen.deinit();
    const studio = &screen.app.workflows;

    // A non-agent stage with .skills or .commands marks lossless = false so edits cannot drop it
    var g: visual_graph.VisualGraph = .{};
    const check_with_skills =
        \\.{
        \\  .name = "check_sk",
        \\  .entry = "verify",
        \\  .stages = .{
        \\    .{ .id = "verify", .kind = .check, .of = "code", .skills = .{ "zig-lang" } },
        \\  },
        \\}
    ;
    try testing.expect(g.sync_from_zon(gpa, check_with_skills));
    try testing.expect(!g.lossless);

    // Selecting a .check stage in StageSpec inspector hides + Skill / + Cmd controls
    screen.app.open_workflows(screen.ctx);
    try screen.settle();
    studio.visual.root_selected = false;
    studio.visual.selected = 2; // check stage in starter lane template
    try testing.expectEqual(.check, studio.visual.stages[2].kind);
    screen.ctx.refresh(@src());
    try screen.settle();
    try testing.expect(!screen.has("workflows_insp_add_skill"));
    try testing.expect(!screen.has("workflows_insp_add_cmd"));
    try screen.draws("Agent stages only");
}

test "workflows studio v2: live run monitor handles >GROUPS_MAX phases and zero-cost elapsed footer" {
    var screen: Screen = undefined;
    try screen.init(1400);
    defer screen.deinit();

    try screen.app.update_subagent(.{
        .session = "wf_many",
        .state = "running",
        .role = "workflow",
        .name = "Many Phases Run",
        .workflow = .{ .name = "lane", .state = "running" },
        .started_ms = 1000,
    });
    // 9 parallel phases (> graph_canvas.GROUPS_MAX = 8) + 2 unphased stages with cost = 0
    var sid_buf: [24]u8 = undefined;
    var name_buf: [24]u8 = undefined;
    var ph_buf: [24]u8 = undefined;
    for (0..9) |p| {
        const ph = try std.mem.print(&ph_buf, "Phase {d}", .{p + 1});
        for (0..2) |b| {
            const sid = try std.mem.print(&sid_buf, "p{d}_b{d}", .{ p, b });
            const nm = try std.mem.print(&name_buf, "W{d}-{d}", .{ p, b });
            try screen.app.update_subagent(.{
                .session = sid,
                .state = "done",
                .role = "subagent",
                .name = nm,
                .phase = ph,
                .parent_id = "wf_many",
                .started_ms = 1000,
                .ended_ms = 25000,
            });
        }
    }
    try screen.app.update_subagent(.{
        .session = "unphased_1",
        .state = "running",
        .role = "subagent",
        .name = "Unphased 1",
        .parent_id = "wf_many",
        .started_ms = 1000,
    });
    screen.app.wall_ms = 30000;
    screen.app.open_subagent(0);
    try screen.settle();

    try testing.expect(screen.has("wf_graph_canvas"));
    try screen.draws("Many Phases Run");
    try screen.draws("24s");
}

test "workflows studio v2: builder board handles >GROUPS_MAX parallel stages without panicking" {
    var screen: Screen = undefined;
    try screen.init(1400);
    defer screen.deinit();
    const studio = &screen.app.workflows;

    screen.app.open_workflows(screen.ctx);
    try screen.settle();

    studio.visual.stage_count = 0;
    for (0..9) |i| {
        var id_buf: [16]u8 = undefined;
        const id = try std.mem.print(&id_buf, "par_{d}", .{i});
        var st: visual_graph.VisualStage = .{
            .id = .of(id),
            .kind = .parallel,
            .branch_count = 2,
        };
        st.branches[0] = .{ .id = .of("a") };
        st.branches[1] = .{ .id = .of("b") };
        studio.visual.stages[i] = st;
        studio.visual.stage_count += 1;
    }
    screen.ctx.refresh(@src());
    try screen.settle();

    try testing.expect(screen.has("wf_graph_canvas"));
}

test "workflows studio v2: sidebar Delete closes drafts and disk files without queuing .open or re-seeding" {
    var screen: Screen = undefined;
    try screen.init(1280);
    defer screen.deinit();
    const studio = &screen.app.workflows;

    // 1. Fresh unsaved starter draft: clicking Delete must NOT queue .open or re-seed starter template
    screen.app.open_workflows(screen.ctx);
    try screen.settle();
    _ = try screen.sent(.catalog);
    try testing.expect(studio.builder.loaded);
    try testing.expectEqualStrings("", studio.builder.opened.get());

    try screen.click("workflows_sidebar_del");
    try testing.expect(!studio.wanted.contains(.open));
    try testing.expect((try studio.take_call(screen.arena.allocator(), .{
        .root = "/repo",
        .session = "s_1",
    })) == null);
    try testing.expect(!studio.builder.loaded);
    try testing.expectEqual(@as(usize, 0), studio.visual.stage_count);

    // 2. Disk-backed file: clicking Delete closes it without queuing a reopen RPC
    try screen.answer(.catalog, CATALOG);
    studio.request_open("ship", .project);
    _ = try screen.sent(.open);
    try screen.answer(.open, SHIP);
    try testing.expect(studio.builder.loaded);
    try testing.expectEqualStrings("ship", studio.builder.opened.get());

    try screen.click("workflows_sidebar_del");
    try testing.expect(!studio.wanted.contains(.open));
    try testing.expect((try studio.take_call(screen.arena.allocator(), .{
        .root = "/repo",
        .session = "s_1",
    })) == null);
    try testing.expect(!studio.builder.loaded);
    try testing.expectEqual(@as(usize, 0), studio.visual.stage_count);
}

test "workflows studio v2: dragging parallel branch node persists position and loop box covers all branches" {
    var screen: Screen = undefined;
    try screen.init(1400);
    defer screen.deinit();
    const studio = &screen.app.workflows;

    screen.app.open_workflows(screen.ctx);
    try screen.settle();

    const parallel_loop_zon =
        \\.{
        \\  .name = "par_loop",
        \\  .entry = "fanout",
        \\  .stages = .{
        \\    .{
        \\      .id = "fanout",
        \\      .kind = .parallel,
        \\      .policy = .all_ok,
        \\      .branches = .{
        \\        .{ .id = "worker_a", .role = .code, .task = "Branch A" },
        \\        .{ .id = "worker_b", .role = .review, .task = "Branch B" },
        \\      },
        \\      .on_ok = "verify",
        \\    },
        \\    .{ .id = "verify", .kind = .check, .of = "fanout", .on_ok = "done", .on_fail = "fanout" },
        \\  },
        \\}
    ;
    try testing.expect(studio.visual.sync_from_zon(gpa, parallel_loop_zon));
    studio.builder.name = .of("par_loop");
    try studio.apply_visual_to_source(gpa);
    studio.visual.split_mode = .graph;
    studio.visual.camera.needs_fit = true;
    screen.ctx.refresh(@src());
    try screen.settle();

    // Compute exact screen position of branch 1 (worker_b: col 1, row 1 -> node idx 2)
    const canvas_id = screen.ctx.find_tag("wf_graph_canvas").?;
    const area = screen.ctx.box_of(canvas_id).?;
    const cam = &studio.visual.camera;
    const br1_world_x = 28 + 1 * graph_canvas.COL_STEP;
    const br1_world_y = 88 + 1 * graph_canvas.ROW_STEP;
    const start_x = area.x + br1_world_x * cam.zoom + cam.pan_x + 40;
    const start_y = area.y + br1_world_y * cam.zoom + cam.pan_y + 40;

    // Drag branch 1 by (+50, +35) screen px and settle an extra frame to prove it does not snap back
    try screen.t.push(.{ .mouse = .{
        .button = .left,
        .action = .press,
        .position = .{ .x = start_x, .y = start_y },
    } });
    try screen.settle();
    try screen.t.push(.{ .motion = .{ .position = .{ .x = start_x + 50, .y = start_y + 35 } } });
    try screen.settle();
    try screen.t.push(.{ .mouse = .{
        .button = .left,
        .action = .release,
        .position = .{ .x = start_x + 50, .y = start_y + 35 },
    } });
    try screen.settle();
    screen.ctx.refresh(@src());
    try screen.settle();

    const par_stage = &studio.visual.stages[0];
    try testing.expectEqual(.parallel, par_stage.kind);
    try testing.expect(!par_stage.branches[0].has_pos);
    try testing.expect(par_stage.branches[1].has_pos);
    try testing.expect(par_stage.branches[1].pos_x > br1_world_x + 10);
    try testing.expect(par_stage.branches[1].pos_y > br1_world_y + 10);

    // Loop group label must be drawn and clear_positions must reset branch positions too
    try screen.draws("loop · verify");
    studio.visual.clear_positions();
    try testing.expect(!studio.visual.stages[0].branches[1].has_pos);
}

test "workflows studio v2: graph_canvas propagates OutOfMemory fail-closed" {
    var ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 800, .height = 600 }, 1));
    defer t.deinit();

    var gdata: graph_canvas.GraphData = .{};
    _ = gdata.push_node(.{ .id = "root", .title = "root.zon", .kind = .defaults });
    var cam: graph_canvas.Camera = .{};

    const Harness = struct {
        gdata: *graph_canvas.GraphData,
        cam: *graph_canvas.Camera,
        pub fn run(self: *@This(), c: *titan.Context) graph_canvas.Error!void {
            _ = try graph_canvas.draw(c, self.gdata, self.cam, .{});
        }
    };
    var h: Harness = .{ .gdata = &gdata, .cam = &cam };

    // 1. OOM inside canvas_begin propagates fail-closed with clean canvas state.
    {
        var failing = testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
        const orig_gpa = ctx.canvas.gpa;
        ctx.canvas.gpa = failing.allocator();
        defer ctx.canvas.gpa = orig_gpa;
        try testing.expectError(error.OutOfMemory, t.settle(ctx, &h));
        try testing.expect(ctx.canvas.active == null);
    }

    // 2. Settle one real frame so canvas.rect() is non-null and recordings has capacity,
    //    then free ops and trigger OOM inside paint_scene: defer Canvas.canvas_end must clean up.
    _ = try t.settle(ctx, &h);
    ctx.canvas.ops.clearAndFree(ctx.canvas.gpa);
    ctx.refresh(@src());
    {
        var failing = testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
        const orig_gpa = ctx.canvas.gpa;
        ctx.canvas.gpa = failing.allocator();
        defer ctx.canvas.gpa = orig_gpa;
        try testing.expectError(error.OutOfMemory, t.settle(ctx, &h));
        try testing.expect(ctx.canvas.active == null);
    }

    // 3. Subsequent frame with real allocator succeeds without active-canvas assert failure.
    ctx.refresh(@src());
    _ = try t.settle(ctx, &h);
    try testing.expect(ctx.canvas.active == null);
}

test "workflows studio v2: Edit .zon in Builder resolves pending open after catalog reply" {
    var screen: Screen = undefined;
    try screen.init(1400);
    defer screen.deinit();
    const studio = &screen.app.workflows;

    try screen.app.update_subagent(.{
        .session = "wf_pending_1",
        .state = "running",
        .role = "workflow",
        .name = "Ship Release",
        .workflow = .{ .name = "ship", .state = "running" },
        .started_ms = 1000,
    });
    screen.app.wall_ms = 5000;
    screen.app.open_subagent(0);
    try screen.settle();

    // Catalog has not been loaded yet in this session
    try testing.expect(studio.catalog == null);
    try screen.click("wf_live_edit_builder");

    // Must NOT seed default lane template while waiting for catalog + open of "ship"
    try testing.expect(studio.open);
    try testing.expectEqual(.builder, studio.tab);
    try testing.expectEqualStrings("ship", studio.pending_open.get());
    try testing.expect(!studio.builder.loaded);
    _ = try screen.sent(.catalog);

    // Catalog reply resolves pending_open and queues .open for "ship" (.project tier)
    try screen.answer(.catalog, CATALOG);
    try testing.expectEqualStrings("", studio.pending_open.get());
    const open_call = try screen.sent(.open);
    try testing.expectEqualStrings("ship", open_call.name);
    try testing.expectEqual(.project, open_call.tier);

    // Completing .open loads "ship" directly in the builder
    try screen.answer(.open, SHIP);
    try testing.expect(studio.builder.loaded);
    try testing.expectEqualStrings("ship", studio.builder.name.get());
}
