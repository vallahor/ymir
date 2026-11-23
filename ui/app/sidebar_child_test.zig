//! Exercise the row controls with pointer input, and read worker events on the normal link.
const std = @import("std");
const ymui = @import("ymui");
const client = @import("ymir_client");
const link = @import("link.zig");
const App = @import("app.zig").App;
const T = std.testing;
const gpa = T.allocator;
const Testing = ymui.testing.Testing;

const Screen = struct {
    app: App,
    ctx: *ymui.Context,
    t: Testing,

    fn init() !Screen {
        return .{
            .app = .init(gpa),
            .ctx = try ymui.Context.create(gpa, .{}),
            .t = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1)),
        };
    }

    fn deinit(s: *Screen) void {
        s.t.deinit();
        s.ctx.destroy(gpa);
        s.app.deinit();
    }

    fn frame(s: *Screen) !void {
        _ = try s.t.settle(s.ctx, &s.app);
    }

    fn click(s: *Screen, tag: []const u8) !void {
        try s.t.click_tag(s.ctx, tag);
        try s.frame();
    }

    fn selected(s: *Screen, tag: []const u8) !bool {
        const id = s.ctx.find_tag(tag) orelse return error.TagNotFound;
        const box = s.ctx.box_of(id) orelse return error.TagNotFound;
        for (s.ctx.commands.items) |c| {
            if (c.kind != .rectangle or c.data == .none) continue;
            if (!std.meta.eql(c.box, box)) continue;
            if (s.ctx.data.items[@backingInt(c.data)].color == .selection) return true;
        }
        return false;
    }

    fn owner(s: *Screen) !void {
        try s.app.set_sessions(&.{.{ .id = "root", .status = .idle }});
        try s.app.set_current("root");
        try s.frame();
        try T.expect(s.ctx.find_tag("worker_fold_0") == null);
        try s.app.workers.update(.{ .session = "child", .state = "failed" });
        try s.frame();
    }
};

test "sidebar children: fold and expand without selecting a row" {
    var s = try Screen.init();
    defer s.deinit();
    try s.owner();
    try T.expect(std.mem.find(u8, s.t.recorded(), "▾ 1") != null);
    try s.click("worker_fold_0");
    try T.expect(s.ctx.find_tag("child_0_0") == null);
    try T.expect(s.ctx.find_tag("session_0") != null);
    try T.expectEqual(null, s.app.active_worker_tab());
    try T.expectEqual(.none, s.app.take_intent());
    try s.click("worker_fold_0");
    try T.expect(s.ctx.find_tag("child_0_0") != null);
}

test "sidebar children: a repeated owner cannot replace the session page or repeat a roster" {
    var s = try Screen.init();
    defer s.deinit();
    try s.owner();
    const before = s.app.side.item_count;
    try T.expectError(error.DuplicateSessionId, s.app.set_sessions(&.{
        .{ .id = "root", .title = "First copy", .status = .running },
        .{ .id = "other", .status = .idle },
        .{ .id = "root", .title = "Second copy", .status = .interrupted },
    }));
    try s.frame();
    try T.expectEqual(1, s.app.session_count());
    try T.expectEqualStrings("", s.app.session_title(0));
    try T.expectEqual(.idle, s.app.session_status(0));
    try T.expectEqual(before, s.app.side.item_count);
    try T.expect(s.ctx.find_tag("child_0_0") != null);
    try T.expect(try s.selected("session_0"));
}

test "sidebar children: a worker gets the selection and the owner takes it back" {
    var s = try Screen.init();
    defer s.deinit();
    try s.owner();
    try T.expect(try s.selected("session_0"));
    try T.expect(!try s.selected("child_0_0"));
    try s.click("child_0_0");
    try T.expect(try s.selected("child_0_0"));
    try T.expect(!try s.selected("session_0"));
    try T.expect(s.ctx.find_tag("prompt") == null);
    try s.click("session_0");
    try T.expect(try s.selected("session_0"));
    try T.expect(!try s.selected("child_0_0"));
    try T.expect(s.ctx.find_tag("prompt") != null);
}

test "sidebar children: a modal opening on the same frame consumes the child click" {
    var s = try Screen.init();
    defer s.deinit();
    try s.owner();
    // "/settings" is not a local command: Manage skills opens settings with a key.
    s.app.palette.skill_rows = false;
    try s.app.palette.fill(gpa, .{ .skills = &.{.{ .name = "review" }} }, .{}, &.{});
    try s.frame();
    try s.click("status_more");
    try s.click("status_more_skills");
    try T.expect(s.app.skills.shown);
    try s.t.press_key(.end, .{});
    try s.t.press_key(.enter, .{});
    try s.t.click_tag(s.ctx, "child_0_0");
    try s.frame();
    try T.expect(s.app.palette.shown);
    try T.expectEqual(null, s.app.active_worker_tab());
}

fn reply(comptime id: u32, comptime result: []const u8) []const u8 {
    return "{\"jsonrpc\":\"2.0\",\"id\":" ++ std.fmt.comptimePrint("{d}", .{id}) ++
        ",\"result\":" ++ result ++ "}\n";
}

test "sidebar children: switch owners by run id and show resumed state from the socket" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = T.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = T.environ.getPosix("YMIR_SCRATCH") orelse ".";
    var random: [4]u8 = undefined;
    io.random(&random);
    const nonce = std.mem.readInt(u32, &random, .little);
    const path = try arena.print("{s}/sidebar-{x}", .{ base, nonce });
    const addr: std.Io.net.UnixAddress = try .init(path);
    var server = try addr.listen(io, .{});
    defer std.Io.Dir.cwd().deleteFile(io, path) catch |err| std.log.warn("socket: {t}", .{err});
    defer server.deinit(io);
    var c: client.Client = try .init(gpa, io, .{ .name = "sidebar", .timeout_ms = 1000 });
    defer c.deinit();
    try c.connect(path);
    var peer = try server.accept(io);
    defer peer.close(io);
    var w = peer.writer(io, &.{});
    const session = "{\"id\":\"b\",\"status\":\"idle\",\"last_seq\":0}";
    const roster = "{\"session\":\"wanted\",\"state\":\"failed\"}";
    const sessions = "{\"sessions\":[{\"id\":\"a\",\"status\":\"idle\"}," ++
        "{\"id\":\"b\",\"status\":\"idle\"},{\"id\":\"c\",\"status\":\"idle\"}]}";
    const vanished = "{\"session\":\"gone\",\"state\":\"done\"}";
    try w.interface.writeAll(comptime reply(1, sessions) ++ reply(2, "{}") ++
        reply(3, "{\"workers\":[" ++ roster ++ "]}") ++
        reply(4, "{\"workers\":[" ++ vanished ++ "]}") ++
        reply(5, "{\"last_seq\":0,\"snapshot\":{\"snapshot_seq\":0,\"session\":" ++ session ++
            ",\"workers\":[{\"session\":\"other\",\"state\":\"done\"}," ++ roster ++ "]}}") ++
        reply(6, "{\"session\":" ++ session ++ "}") ++ reply(7, "{}"));
    // The test peer serves only these calls; do not send a settings or grammar request.
    c.served = .empty;
    inline for (.{
        .@"project/sessions", .@"workers/list",        .@"session/subscribe",
        .@"session/read",     .@"session/unsubscribe",
    }) |method| c.served.insert(method);
    var s = try Screen.init();
    defer s.deinit();
    try s.app.set_current("a");
    s.app.grammars.checked = true;
    const project: link.Project = .{ .id = "p" };
    try link.load_sessions(&s.app, &c, arena, project);
    try s.frame();
    try s.click("child_1_0");
    try link.perform(&s.app, &c, arena, project);
    try s.frame();
    try T.expectEqualStrings("b", s.app.current().?);
    try T.expectEqualStrings("wanted", s.app.worker_tab_id(s.app.active_worker_tab().?));
    try T.expect(try s.selected("child_1_1"));
    try s.click("session_1"); // Only the sidebar draws the state now.
    const states = [_][]const u8{ "queued", "running", "done", "queued", "running" };
    const labels = [_][]const u8{ "Queued", "Running", "Done", "Queued", "Running" };
    for (states, labels, 1..) |state, label, n| {
        try w.interface.print("{{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":" ++
            "{{\"session\":\"b\",\"type\":\"worker.updated\",\"seq\":{d},\"data\":" ++
            "{{\"session\":\"wanted\",\"state\":\"{s}\"}}}}}}\n", .{ n, state });
        try T.expect(try link.read_host(&s.app, &c, arena, project));
        try s.frame();
        try T.expectEqualStrings(state, @tagName(s.app.workers.states[1]));
        try T.expect(std.mem.find(u8, s.t.recorded(), label) != null);
        try T.expectEqual(2, s.app.worker_count());
    }

    // The background row for "gone" still exists. Its owner's fresh roster replaces it.
    const owner = "{\"id\":\"c\",\"status\":\"idle\",\"last_seq\":0}";
    const present = "{\"session\":\"replacement\",\"state\":\"running\"}";
    const snapshot = "{\"last_seq\":0,\"snapshot\":{\"snapshot_seq\":0,\"session\":" ++
        owner ++ ",\"workers\":[" ++ present ++ "]}}";
    try w.interface.writeAll(comptime reply(8, snapshot) ++
        reply(9, "{\"session\":" ++ owner ++ "}") ++ reply(10, "{}"));
    try s.click("child_2_1");
    try link.perform(&s.app, &c, arena, project);
    try s.frame();
    try T.expectEqualStrings("c", s.app.current().?);
    try T.expectEqual(null, s.app.active_worker_tab());
    try T.expect(try s.selected("session_2"));
    try T.expect(!try s.selected("child_2_0"));
}
