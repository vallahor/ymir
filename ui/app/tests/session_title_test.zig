//! The session label in the title strip comes from the open subscription, not the sidebar cursor.
const std = @import("std");
const titan = @import("titan");
const client = @import("ymir_client");
const app_file = @import("../app.zig");
const App = app_file.App;
const link = @import("../services/link.zig");
const testing = std.testing;
const gpa = testing.allocator;

const history =
    \\{"snapshot_seq":3,"session":{"id":"a","status":"idle","last_seq":3},"items":[
    \\ {"id":"n","kind":"agent_message","status":"completed","data":{"text":"Not a prompt"}},
    \\ {"id":"u","kind":"user_message","status":"completed","data":{"text":"First prompt\nMore"}},
    \\ {"id":"v","kind":"user_message","status":"completed","data":{"text":"Later prompt"}}]}
;

const Screen = struct {
    app: App,
    ctx: *titan.Context,
    renderer: titan.testing.Testing,

    fn init(s: *Screen) !void {
        s.app = .init(gpa);
        s.ctx = try titan.Context.create(gpa, .{});
        s.renderer = .init(gpa, .pixels(.{ .width = 1000, .height = 700 }, 1));
    }

    fn deinit(s: *Screen) void {
        s.renderer.deinit();
        s.ctx.destroy(gpa);
        s.app.deinit();
    }

    fn expect_title(s: *Screen, expected: []const u8) !void {
        _ = try s.renderer.settle(s.ctx, &s.app);
        const id = s.ctx.find_tag("crumb_session") orelse return error.MissingCrumb;
        const rect = s.ctx.box_of(id) orelse return error.MissingBox;
        for (s.ctx.commands.items) |cmd| {
            if (cmd.kind != .text or !rect.contains(cmd.box.center())) continue;
            return testing.expectEqualStrings(expected, s.ctx.event_text(cmd.kind.text.text));
        }
        return error.MissingLabel;
    }
};

// reference: src/gui/app_queue.odin:937 (refresh_title: "ymir — " and the project base name).
test "session breadcrumb title: an explicit name takes priority over the first loaded prompt" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    const scratch = arena.allocator();
    try s.app.set_sessions(&.{.{ .id = "a", .status = .idle }});
    var snapshot = try std.json.parseFromSliceLeaky(client.wire.Snapshot, scratch, history, .{});
    try s.app.load_current(scratch, "a", &snapshot, .existing);
    try s.expect_title("First prompt");
    var window: [app_file.WINDOW_TITLE_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings("ymir — ", s.app.window_title(&window));
    snapshot.session.title = "Snapshot name";
    try s.app.load_current(scratch, "a", &snapshot, .existing);
    try s.expect_title("Snapshot name");
    try s.app.set_sessions(&.{.{ .id = "a", .title = "Listed name", .status = .idle }});
    try s.expect_title("Listed name");
}

// reference: src/gui/app_queue.odin:937 (refresh_title: "ymir — project", and " — title" when
// the open session has one).
test "window title: ymir, the project, and the open session's title" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    var window: [app_file.WINDOW_TITLE_BYTES_MAX]u8 = undefined;
    s.app.set_project("repo");
    try testing.expectEqualStrings("ymir — repo", s.app.window_title(&window));
    try s.app.set_sessions(&.{.{ .id = "a", .status = .idle }});
    try s.app.set_current("a");
    try testing.expectEqualStrings("ymir — repo", s.app.window_title(&window));
    try s.app.set_sessions(&.{.{ .id = "a", .title = "Fix the build", .status = .idle }});
    try testing.expectEqualStrings("ymir — repo — Fix the build", s.app.window_title(&window));
    try s.app.leave_session();
    try testing.expectEqualStrings("ymir — repo", s.app.window_title(&window));
}

test "session breadcrumb title: a switch drops the old prompt and ignores foreign input" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const scratch = arena.allocator();
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    const snapshot = try std.json.parseFromSliceLeaky(client.wire.Snapshot, scratch, history, .{});
    try s.app.load_current(scratch, "a", &snapshot, .existing);
    try s.expect_title("First prompt");
    const empty = try std.json.parseFromSliceLeaky(client.wire.Snapshot, scratch,
        \\{"snapshot_seq":1,"session":{"id":"b","status":"idle","last_seq":1},"items":[
        \\ {"id":"n","kind":"notice","status":"completed","data":{"text":"Not a title"}}]}
    , .{});
    try s.app.load_current(scratch, "b", &empty, .existing);
    try testing.expectError(
        error.WrongSession,
        s.app.load_current(scratch, "b", &snapshot, .existing),
    );
    try s.expect_title("New session");
    var event = try std.json.parseFromSliceLeaky(client.wire.Event, scratch,
        \\{"seq":4,"session":"a","type":"item.completed","data":{
        \\ "id":"u","kind":"user_message","status":"completed","data":{"text":"New prompt"}}}
    , .{});
    try testing.expectEqual(.ignored, try link.apply(&s.app, scratch, .{ .event = event }));
    try s.expect_title("New session");
    event.session = "b";
    try testing.expectEqual(.applied, try link.apply(&s.app, scratch, .{ .event = event }));
    try s.expect_title("New prompt");
}
