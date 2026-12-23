//! Observe the first drawable frame after calls on a real client socket.
const std = @import("std");
const titan = @import("titan");
const Client = @import("ymir_client").Client;
const App = @import("../app.zig").App;
const link = @import("../services/link.zig");
const FakeHost = @import("../services/link_test.zig").FakeHost;
const settle_open_in = @import("../services/link_test.zig").settle_open_in;
const read_host_ready = @import("../services/link_test.zig").read_host_ready;
const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;
const PROJECT: link.Project = .{ .id = "project" };
const DRAFT = "Save this\nexactly";
const PNG = "\x89PNG\r\n\x1a\n";
const HELLO =
    \\{"protocol_version":1,"server_info":{"name":"test","version":"1"},
    \\ "client":{"id":"client","level":"drive"},"capabilities":{"methods":["initialize",
    \\ "project/sessions","session/subscribe","session/read","session/unsubscribe",
    \\ "subagents/list","turn/start"]}}
;
const ROOT = "{\"id\":\"root\",\"status\":\"idle\",\"last_seq\":7}";
const ROOT_READ = "{\"session\":" ++ ROOT ++ "}";
const RUNS =
    \\[ {"session":"run-a","state":"running"} ]
;
const ROSTER = "{\"subagents\":" ++ RUNS ++ "}";
const SNAPSHOT = "{\"last_seq\":7,\"snapshot\":{\"snapshot_seq\":7,\"session\":" ++ ROOT ++
    ",\"subagents\":" ++ RUNS ++ "}}";
const ROOT_8 = "{\"id\":\"root\",\"status\":\"idle\",\"last_seq\":8}";
const SNAPSHOT_8 = "{\"last_seq\":8,\"snapshot\":{\"snapshot_seq\":8,\"session\":" ++ ROOT_8 ++
    ",\"subagents\":" ++ RUNS ++ "}}";
const PAGE =
    \\{"sessions":[{"id":"root","title":"Root work","status":"idle"},
    \\ {"id":"other","title":"Other work","status":"idle"},
    \\ {"id":"run-a","title":"Plan A","status":"idle",
    \\ "parent":{"session":"root","item":"call-a"}}]}
;
const NEW_PAGE =
    \\{"sessions":[{"id":"root","title":"Root work","status":"idle"},
    \\ {"id":"fresh","title":"Fresh work","status":"idle"},
    \\ {"id":"run-a","title":"Plan A","status":"idle",
    \\ "parent":{"session":"root","item":"call-a"}}]}
;
const PARKED_RUNS =
    \\{"subagents":[{"session":"run-b","state":"running"}]}
;
const PeerError = std.Io.Writer.Error;

fn quiet_warnings() std.log.Level {
    const previous = testing.log_level;
    testing.log_level = .err;
    return previous;
}

const Screen = struct {
    host: FakeHost,
    peer: ?std.Io.net.Stream,
    client: Client,
    app: App,
    ctx: *titan.Context,
    view: titan.testing.Testing,
    arena: std.heap.ArenaAllocator,

    fn init(s: *Screen) !void {
        // skip: requires POSIX (not supported on Windows).
        if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
        s.host = try .init(io);
        errdefer s.host.deinit(io);
        s.client = try .init(gpa, io, .{ .name = "reconnect-test", .timeout_ms = 2000 });
        errdefer s.client.deinit();
        try s.client.connect(s.host.path());
        s.peer = try s.host.server.accept(io);
        errdefer s.disconnect();
        s.app = .init(gpa);
        s.ctx = try titan.Context.create(gpa, .{});
        s.view = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
        s.arena = .init(gpa);
    }

    fn deinit(s: *Screen) void {
        s.disconnect();
        s.client.deinit();
        s.host.deinit(io);
        s.view.deinit();
        s.ctx.destroy(gpa);
        s.app.deinit();
        s.arena.deinit();
    }

    fn disconnect(s: *Screen) void {
        if (s.peer) |peer| peer.close(io);
        s.peer = null;
    }

    fn reply(s: *Screen, offset: i64, result: []const u8) PeerError!void {
        try write_reply(s.peer.?, s.client.next_id + offset, result);
    }

    fn reset(s: *Screen) void {
        _ = s.arena.reset(.free_all);
    }

    fn start(s: *Screen, page: []const u8, rosters: []const []const u8) !void {
        try s.reply(0, HELLO);
        _ = try s.client.handshake(s.arena.allocator());
        try s.reply(0, page);
        for (rosters, 1..) |roster, offset| try s.reply(@intCast(offset), roster);
        try link.start_sessions(&s.app, &s.client, s.arena.allocator(), PROJECT);
        try s.open();
    }

    fn open(s: *Screen) !void {
        try s.reply(0, SNAPSHOT);
        try s.reply(1, ROOT_READ);
        try link.open(&s.app, &s.client, s.arena.allocator(), "root");
        s.reset();
    }

    fn resubscribe(s: *Screen, snapshot: []const u8) !void {
        try send_event(s.peer.?, "{\"session\":\"root\",\"type\":\"resync\"}");
        try s.reply(0, snapshot);
        try s.reply(1, ROOT_READ);
        try testing.expect(try read_host_ready(&s.app, &s.client, s.arena.allocator(), PROJECT));
        s.reset();
    }

    fn reconnect(s: *Screen, page: ?[]const u8) !void {
        s.disconnect();
        var response = try io.concurrent(serve_reconnect, .{
            &s.host.server, s.client.next_id, page,
        });
        const arena = s.arena.allocator();
        const changed = link.read_host(&s.app, &s.client, arena, PROJECT) catch |err| {
            if (response.cancel(io)) |peer| peer.close(io) else |_| {}
            return err;
        };
        s.peer = try response.await(io);
        try testing.expect(changed);
        s.reset();
    }

    fn draft(s: *Screen) ![]u8 {
        s.app.composer.image_io = io;
        s.app.focus = .composer;
        _ = try s.view.settle(s.ctx, &s.app);
        try s.view.paste(DRAFT);
        _ = try s.view.settle(s.ctx, &s.app);
        const bytes = try s.view.script.events.append_text(gpa, PNG);
        try s.view.push(.{ .drop = .{
            .path = bytes,
            .position = .{ .x = 0, .y = 0 },
            .source = .clipboard_image,
        } });
        _ = try s.view.settle(s.ctx, &s.app);
        return gpa.dupe(u8, s.app.composer.text());
    }

    fn expect_draft(s: *Screen, draft_bytes: []const u8) !void {
        defer s.reset();
        const composer = &s.app.composer;
        try testing.expectEqualStrings(draft_bytes, composer.text());
        const input = try composer.input_for(s.arena.allocator(), composer.text());
        try testing.expectEqualStrings(DRAFT ++ " [Image #1]", input.text);
        const images = input.images orelse return error.TestUnexpectedResult;
        try testing.expectEqual(1, images.len);
        try testing.expectEqualStrings("image/png", images[0].mime_type);
        try testing.expectEqualStrings("iVBORw0KGgo=", images[0].base64);
        try testing.expect(s.ctx.find_tag("prompt") != null);
    }

    fn frames(s: *Screen, titles: []const []const u8) !void {
        for (0..titan.testing.settle_frames_max) |_| {
            const frame = try titan.renderer.run_frame(s.ctx, &s.view, &s.app);
            for (titles) |title| try testing.expectEqual(1, s.title_count(title));
            if (frame.refresh == null) return;
        }
        return error.NotSettled;
    }

    fn title_count(s: *const Screen, title: []const u8) u32 {
        const list = s.ctx.find_tag("sessions") orelse return 0;
        const bounds = s.ctx.box_of(list) orelse return 0;
        var count: u32 = 0;
        for (s.ctx.commands.items) |cmd| {
            if (cmd.kind != .text or !bounds.contains(cmd.box.center())) continue;
            if (std.mem.eql(u8, title, s.ctx.event_text(cmd.kind.text.text))) count += 1;
        }
        return count;
    }

    fn status_has(s: *const Screen, label: []const u8) bool {
        const row = s.ctx.find_tag("status") orelse return false;
        const bounds = s.ctx.box_of(row) orelse return false;
        for (s.ctx.commands.items) |cmd| {
            if (cmd.kind != .text or !bounds.contains(cmd.box.center())) continue;
            if (std.mem.eql(u8, label, s.ctx.event_text(cmd.kind.text.text))) return true;
        }
        return false;
    }

    fn expect_run(s: *const Screen, id: []const u8) !void {
        var count: u32 = 0;
        for (s.app.side.lines()) |item| {
            const row = switch (item.line) {
                .session => |root| s.app.session_id(root.index),
                .child => |child| if (s.app.is_current(child.owner))
                    s.app.subagents.session_id(child.index)
                else
                    s.app.side.background.ids[child.index].get(),
                else => continue,
            };
            if (std.mem.eql(u8, id, row)) count += 1;
        }
        try testing.expectEqual(1, count);
    }
};

fn write_reply(peer: std.Io.net.Stream, id: i64, result: []const u8) PeerError!void {
    var writer = peer.writer(io, &.{});
    try writer.interface.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":", .{id});
    try write_body(&writer.interface, result);
}

fn send_event(peer: std.Io.net.Stream, params: []const u8) PeerError!void {
    var writer = peer.writer(io, &.{});
    try writer.interface.writeAll("{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":");
    try write_body(&writer.interface, params);
}

fn write_body(writer: *std.Io.Writer, body: []const u8) PeerError!void {
    // Zig multiline literals are for readability; the wire requires one JSON value per line.
    var line: [1024]u8 = undefined;
    std.debug.assert(body.len <= line.len);
    for (body, line[0..body.len]) |byte, *out| out.* = if (byte == '\n') ' ' else byte;
    try writer.writeAll(line[0..body.len]);
    try writer.writeAll("}\n");
}

fn serve_reconnect(
    server: *std.Io.net.Server,
    id: i64,
    page: ?[]const u8,
) !std.Io.net.Stream {
    const peer = try server.accept(io);
    errdefer peer.close(io);
    try write_reply(peer, id, HELLO);
    try write_reply(peer, id + 1, "{\"last_seq\":7}");
    if (page) |rows| {
        try write_reply(peer, id + 2, rows);
        try write_reply(peer, id + 3, ROSTER);
        try write_reply(peer, id + 4, "{}");
        try write_reply(peer, id + 5, "{}");
    } else {
        var writer = peer.writer(io, &.{});
        try writer.interface.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":" ++
                "{{\"code\":-32000,\"message\":\"not ready\"}}}}\n",
            .{id + 2},
        );
    }
    return peer;
}

const ROOTS_ONLY =
    \\{"sessions":[{"id":"root","title":"Root work","status":"idle"},
    \\ {"id":"other","title":"Other work","status":"idle"}]}
;

fn name_subagent(s: *Screen, title: []const u8) !void {
    var buffer: [256]u8 = undefined;
    const event = try std.mem.print(&buffer, "{{\"session\":\"run-a\"," ++
        "\"type\":\"session.updated\",\"data\":{{\"title\":\"{s}\"}}}}", .{title});
    try send_event(s.peer.?, event);
    try testing.expect(try read_host_ready(&s.app, &s.client, s.arena.allocator(), PROJECT));
    s.reset();
}

test "reconnect receiver: draft bytes and image survive reconnect and full resubscribe" {
    const prev_log = quiet_warnings();
    defer testing.log_level = prev_log;
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.start(ROOTS_ONLY, &.{ ROSTER, "{}" });
    try name_subagent(&s, "Plan A");
    const draft_bytes = try s.draft();
    defer gpa.free(draft_bytes);
    const titles = &.{ "Root work", "Other work", "Plan A" };
    try s.frames(titles);
    try s.expect_draft(draft_bytes);

    // The new host accepts replay but cannot yet supply a replacement page.
    try s.reconnect(null);
    try s.frames(titles);
    try s.expect_draft(draft_bytes);
    try testing.expectEqual(@as(?i64, 7), s.client.delivered_seq("root"));
    try s.resubscribe(SNAPSHOT);
    try s.frames(titles);
    try s.expect_draft(draft_bytes);
}

// no reference test: GUI tests for roster failure or project/sessions.
test "session browsing: a timed out roster does not suppress root rows" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.start(ROOTS_ONLY, &.{ ROSTER, PARKED_RUNS });
    // The background roster is separate from the live roster. Its run id is not a title.
    try name_subagent(&s, "Plan A");
    const draft_bytes = try s.draft();
    defer gpa.free(draft_bytes);
    const titles = &.{ "Root work", "Other work", "Plan A", "Unnamed subagent" };
    try s.frames(titles);

    s.client.config.timeout_ms = 50;
    const late = s.client.next_id + 2;
    try s.reply(0, NEW_PAGE);
    try s.reply(1, ROSTER);
    // Hold the second roster until the client's own deadline has expired.
    try link.start_sessions(&s.app, &s.client, s.arena.allocator(), PROJECT);
    s.reset();
    try write_reply(s.peer.?, late, "{}");
    try s.frames(&.{ "Root work", "Fresh work", "Plan A" });
    try testing.expectEqual(0, s.title_count("Other work"));
    try s.expect_draft(draft_bytes);

    // The next refresh reads past the late reply and adds the complete rosters.
    s.client.config.timeout_ms = 2000;
    try s.reply(0, NEW_PAGE);
    try s.reply(1, ROSTER);
    try s.reply(2, "{}");
    try s.reply(3, "{}");
    try link.start_sessions(&s.app, &s.client, s.arena.allocator(), PROJECT);
    s.reset();
    try s.frames(&.{ "Root work", "Fresh work", "Plan A" });
    try testing.expectEqual(0, s.title_count("Other work"));
    try testing.expectEqual(0, s.title_count("Unnamed subagent"));
    try s.expect_draft(draft_bytes);
}

// no reference test: GUI tests for session.updated or first-prompt title refresh.
test "session browsing: a live title event renames the open row" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.start(ROOTS_ONLY, &.{ "{}", "{}" });
    const event =
        \\{"session":"root","seq":8,"type":"session.updated","data":{"title":"Named now"}}
    ;
    try send_event(s.peer.?, event);
    try testing.expect(try read_host_ready(&s.app, &s.client, s.arena.allocator(), PROJECT));
    s.reset();
    try s.frames(&.{ "Named now", "Other work" });
    const stale =
        \\{"session":"root","seq":8,"type":"session.updated","data":{"title":"Stale"}}
    ;
    try send_event(s.peer.?, stale);
    try testing.expect(!try link.read_host(&s.app, &s.client, s.arena.allocator(), PROJECT));
    s.reset();
    try s.frames(&.{ "Named now", "Other work" });
}

// no reference test: GUI tests for first-prompt title refresh over the wire. The untitled row
// reads "New session" before (src/gui/app_sidebar.odin:329-337 row_title).
test "session browsing: the first completed turn reads the server title" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.start("{\"sessions\":[" ++ ROOT ++ "]}", &.{ROSTER});
    try s.frames(&.{"New session"});
    const event =
        \\{"session":"root","seq":8,"type":"turn.completed","data":{"status":"completed"}}
    ;
    try send_event(s.peer.?, event);
    const page_id = s.client.next_id + 1;
    try s.reply(0, ROOT_READ); // The runner did not set a title.
    try testing.expect(try read_host_ready(&s.app, &s.client, s.arena.allocator(), PROJECT));
    try write_reply(s.peer.?, page_id, PAGE); // The project list derives it from the first prompt.
    try testing.expect(try read_host_ready(&s.app, &s.client, s.arena.allocator(), PROJECT));
    s.reset();
    try s.frames(&.{"Root work"});
    try testing.expectEqual(0, s.title_count("root"));
    try testing.expectEqual(0, s.title_count("New session"));
}

// reference: src/gui/main.odin:1216 (a settled run requests get_session_stats again).
test "session stats: the token counters follow each completed turn" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    const hello =
        \\{"protocol_version":1,"server_info":{"name":"test","version":"1"},
        \\ "client":{"id":"client","level":"drive"},"capabilities":{"methods":["initialize",
        \\ "project/sessions","session/subscribe","session/read","session/unsubscribe",
        \\ "subagents/list","session/stats"]}}
    ;
    try s.reply(0, hello);
    _ = try s.client.handshake(s.arena.allocator());
    try s.reply(0, PAGE);
    try s.reply(1, ROSTER);
    try s.reply(2, "{\"subagents\":[]}");
    try link.start_sessions(&s.app, &s.client, s.arena.allocator(), PROJECT);
    try s.open();
    const turns = [_][]const u8{
        \\{"session":"root","seq":8,"type":"turn.completed","data":{"status":"completed",
        \\ "usage":{"input":1200,"output":300}}}
        ,
        \\{"session":"root","seq":9,"type":"turn.completed","data":{"status":"completed",
        \\ "usage":{"input":1300,"output":400}}}
        ,
    };
    const totals = [_][]const u8{
        \\{"input":1200,"output":300,"cache_read":50,"cache_write":10,"context_window":0}
        ,
        \\{"input":2500,"output":700,"cache_read":90,"cache_write":20,"context_window":0}
        ,
    };
    const expected = [_][4]i64{ .{ 1200, 300, 50, 10 }, .{ 2500, 700, 90, 20 } };
    for (turns, totals, expected) |turn, total, want| {
        try send_event(s.peer.?, turn);
        try s.reply(0, total);
        try testing.expect(try read_host_ready(&s.app, &s.client, s.arena.allocator(), PROJECT));
        s.reset();
        const status = &s.app.status;
        const got = [4]i64{ status.input, status.output, status.cache_read, status.cache_write };
        try testing.expectEqual(want, got);
    }
}

test "session stats: rendered up/down token counters update across three turns" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    const hello =
        \\{"protocol_version":1,"server_info":{"name":"test","version":"1"},
        \\ "client":{"id":"client","level":"drive"},"capabilities":{"methods":["initialize",
        \\ "project/sessions","session/subscribe","session/read","session/unsubscribe",
        \\ "subagents/list","session/stats"]}}
    ;
    try s.reply(0, hello);
    _ = try s.client.handshake(s.arena.allocator());
    try s.reply(0, PAGE);
    try s.reply(1, ROSTER);
    try s.reply(2, "{\"subagents\":[]}");
    try link.start_sessions(&s.app, &s.client, s.arena.allocator(), PROJECT);
    try s.open();
    _ = try s.view.settle(s.ctx, &s.app);
    try testing.expect(!s.status_has("↑1.2k"));
    try testing.expect(!s.status_has("↓300"));

    const Turn = struct {
        seq_base: u32,
        turn_id: []const u8,
        item_id: []const u8,
        usage: []const u8,
        stats: []const u8,
        want_in: []const u8,
        want_out: []const u8,
        want_pair: []const u8,
        want_counts: [4]i64,
    };
    const turns = [_]Turn{
        .{
            .seq_base = 8,
            .turn_id = "t1",
            .item_id = "m1",
            .usage = "{\"input\":1200,\"output\":300}",
            .stats = "{\"input\":1200,\"output\":300,\"cache_read\":50,\"cache_write\":10," ++
                "\"context_tokens\":1200,\"context_window\":200000,\"cost\":0.01}",
            .want_in = "↑1.2k",
            .want_out = "↓300",
            .want_pair = "↑1.2k ↓300",
            .want_counts = .{ 1200, 300, 50, 10 },
        },
        .{
            .seq_base = 12,
            .turn_id = "t2",
            .item_id = "m2",
            .usage = "{\"input\":1300,\"output\":400}",
            .stats = "{\"input\":2500,\"output\":700,\"cache_read\":90,\"cache_write\":20," ++
                "\"context_tokens\":2500,\"context_window\":200000,\"cost\":0.02}",
            .want_in = "↑2.5k",
            .want_out = "↓700",
            .want_pair = "↑2.5k ↓700",
            .want_counts = .{ 2500, 700, 90, 20 },
        },
        .{
            .seq_base = 16,
            .turn_id = "t3",
            .item_id = "m3",
            .usage = "{\"input\":1600,\"output\":550}",
            .stats = "{\"input\":4100,\"output\":1250,\"cache_read\":140,\"cache_write\":35," ++
                "\"context_tokens\":4100,\"context_window\":200000,\"cost\":0.04}",
            .want_in = "↑4.1k",
            .want_out = "↓1.3k",
            .want_pair = "↑4.1k ↓1.3k",
            .want_counts = .{ 4100, 1250, 140, 35 },
        },
    };
    var prev_in: ?[]const u8 = null;
    var prev_out: ?[]const u8 = null;
    for (turns) |turn| {
        const arena = s.arena.allocator();
        const started = try arena.print(
            "{{\"session\":\"root\",\"seq\":{d},\"type\":\"turn.started\"," ++
                "\"data\":{{\"id\":\"{s}\",\"status\":\"running\"}}}}",
            .{ turn.seq_base, turn.turn_id },
        );
        const item = try arena.print(
            "{{\"session\":\"root\",\"seq\":{d},\"type\":\"item.completed\"," ++
                "\"item\":\"{s}\",\"data\":{{\"id\":\"{s}\",\"kind\":\"agent_message\"," ++
                "\"status\":\"completed\",\"data\":{{\"text\":\"Reply {s}\"}}}}}}",
            .{ turn.seq_base + 1, turn.item_id, turn.item_id, turn.turn_id },
        );
        const completed = try arena.print(
            "{{\"session\":\"root\",\"seq\":{d},\"type\":\"turn.completed\"," ++
                "\"data\":{{\"status\":\"completed\",\"usage\":{s}}}}}",
            .{ turn.seq_base + 2, turn.usage },
        );
        const stats_ev = try arena.print(
            "{{\"session\":\"root\",\"seq\":{d},\"type\":\"stats.updated\"," ++
                "\"data\":{{\"context_tokens\":{d},\"context_window\":200000,\"cost\":0.05}}}}",
            .{ turn.seq_base + 3, turn.want_counts[0] },
        );
        try send_event(s.peer.?, started);
        try send_event(s.peer.?, item);
        try send_event(s.peer.?, completed);
        try s.reply(0, turn.stats);
        try testing.expect(try read_host_ready(&s.app, &s.client, arena, PROJECT));
        try send_event(s.peer.?, stats_ev);
        try testing.expect(try read_host_ready(&s.app, &s.client, arena, PROJECT));
        s.reset();

        const status = &s.app.status;
        const got = [4]i64{ status.input, status.output, status.cache_read, status.cache_write };
        try testing.expectEqual(turn.want_counts, got);

        // Default status row renders updated ↑ and ↓ counters and drops the previous turn's.
        s.app.status_format.restore("");
        _ = try s.view.settle(s.ctx, &s.app);
        try testing.expect(s.status_has(turn.want_in));
        try testing.expect(s.status_has(turn.want_out));
        if (prev_in) |old_in| try testing.expect(!s.status_has(old_in));
        if (prev_out) |old_out| try testing.expect(!s.status_has(old_out));

        // Custom status format with {tokens} also shows the updated pair.
        s.app.status_format.restore("{ctx} {tokens}");
        _ = try s.view.settle(s.ctx, &s.app);
        try testing.expect(s.status_has(turn.want_pair));

        prev_in = turn.want_in;
        prev_out = turn.want_out;
    }
}

// no reference test: GUI tests for Show More or paging through project/sessions.
test "session browsing: Show More opens access to two older sessions" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    const first =
        \\{"sessions":[{"id":"root","title":"Root work","status":"idle"}],"next":"100:root"}
    ;
    const older =
        \\{"sessions":[{"id":"older-a","title":"Older A","status":"idle"},
        \\ {"id":"older-b","title":"Older B","status":"idle"}]}
    ;
    try s.start(first, &.{ROSTER});
    try s.frames(&.{"Root work"});
    try testing.expect(s.ctx.find_tag("show_more") != null);
    try s.reply(0, older);
    try s.view.click_tag(s.ctx, "show_more");
    _ = try s.view.settle(s.ctx, &s.app);
    _ = try link.poll_sessions(&s.app, &s.client, PROJECT, 0);
    try testing.expect(try read_host_ready(&s.app, &s.client, s.arena.allocator(), PROJECT));
    s.reset();
    try s.frames(&.{ "Root work", "Older A", "Older B" });
    try testing.expect(s.ctx.find_tag("show_more") == null);

    try open_older(&s, "older-a", "Only A");
    s.app.composer.set_text("Draft A");
    try open_older(&s, "older-b", "Only B");
    try testing.expectEqualStrings("", s.app.composer.text());
    s.app.composer.set_text("Draft B");
    try open_older(&s, "older-a", "Only A");
    try testing.expectEqualStrings("Draft A", s.app.composer.text());
    try open_older(&s, "older-b", "Only B");
    try testing.expectEqualStrings("Draft B", s.app.composer.text());
}

fn open_older(s: *Screen, id: []const u8, text: []const u8) !void {
    const index = s.app.find_session(id) orelse return error.MissingOlderSession;
    const arena = s.arena.allocator();
    const session = try arena.print(
        "{{\"id\":\"{s}\",\"status\":\"idle\",\"last_seq\":7}}",
        .{id},
    );
    const snapshot = try arena.print(
        "{{\"last_seq\":7,\"snapshot\":{{\"snapshot_seq\":7,\"session\":{s}," ++
            "\"items\":[{{\"id\":\"prompt\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
            "\"data\":{{\"text\":\"{s}\"}}}}]}}}}",
        .{ session, text },
    );
    try s.reply(0, snapshot);
    // A sidebar switch needs only this snapshot. The previous view stays subscribed.
    s.app.intent = .{ .open = index };
    try link.perform(&s.app, &s.client, arena, PROJECT);
    try settle_open_in(&s.app, &s.client, arena, PROJECT);
    s.reset();
    try testing.expectEqualStrings(id, s.app.current() orelse return error.NotOpen);
    try testing.expectEqual(1, s.app.timeline.rows.len);
    try testing.expectEqualStrings(text, s.app.timeline.row(0).body);
}

test "reconnect receiver: a late prompt reply confirms the message and the queue works again" {
    const prev_log = quiet_warnings();
    defer testing.log_level = prev_log;
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.start(ROOTS_ONLY, &.{ ROSTER, "{}" });
    try name_subagent(&s, "Plan A");
    const draft_bytes = try s.draft();
    defer gpa.free(draft_bytes);
    const titles = &.{ "Root work", "Other work", "Plan A" };
    try s.frames(titles);
    s.client.config.timeout_ms = 50;
    const late = s.client.next_id;
    try s.view.press_key(.enter, .{});
    try s.frames(titles);
    try link.perform(&s.app, &s.client, s.arena.allocator(), PROJECT);
    try testing.expectEqual(late + 1, s.client.next_id);
    try io.sleep(.fromMilliseconds(65), .awake);
    _ = try link.drain_async(&s.app, &s.client, s.arena.allocator(), PROJECT);
    // The prompt stays in the timeline and waits: no reply is not a failure of the send.
    try testing.expectEqualStrings(link.HOST_SILENT, s.app.composer.notice());
    try testing.expect(s.app.has_pending_turn_start("root"));
    const prompt = s.app.timeline.row_count() - 1;
    try testing.expect(std.mem.startsWith(u8, s.app.timeline.row(prompt).body, DRAFT));
    // A second prompt goes to the local queue, not to the host.
    s.app.composer.set_text("next prompt");
    s.app.ask(.{ .submit = .queue });
    try link.perform(&s.app, &s.client, s.arena.allocator(), PROJECT);
    s.reset();
    try testing.expectEqual(late + 1, s.client.next_id);
    const q = s.app.local_queue() orelse return error.MissingQueue;
    try testing.expectEqual(1, q.count);
    // The host answers after the deadline: the same request ends, once.
    s.client.config.timeout_ms = 2000;
    try write_reply(s.peer.?, late, "{\"item\":\"prompt\",\"seq\":8,\"queued\":false}");
    try testing.expect(try read_host_ready(&s.app, &s.client, s.arena.allocator(), PROJECT));
    s.reset();
    try testing.expectEqualStrings("", s.app.composer.notice());
    try testing.expect(!s.app.has_pending_turn_start("root"));
    try testing.expectEqualStrings("prompt", s.app.timeline.row(prompt).id);
    try testing.expectEqual(.none, q.hold.kind);
    // The queue works without a restart.
    const next = s.client.next_id;
    try s.reply(0, "{\"item\":\"second\",\"seq\":9,\"queued\":false}");
    s.app.ask(.{ .queue_action = .{ .source = .local, .key = q.keys[0], .kind = .send } });
    try link.perform(&s.app, &s.client, s.arena.allocator(), PROJECT);
    try testing.expectEqual(next + 1, s.client.next_id);
    try testing.expectEqual(0, q.count);
    try testing.expectEqual(.none, q.hold.kind);
}

test "reconnect receiver: the user leaves the wait for a prompt and the text is not sent again" {
    const prev_log = quiet_warnings();
    defer testing.log_level = prev_log;
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.start(ROOTS_ONLY, &.{ ROSTER, "{}" });
    const arena = s.arena.allocator();
    const draft_bytes = try s.draft();
    defer gpa.free(draft_bytes);
    s.client.config.timeout_ms = 50;
    const late = s.client.next_id;
    try s.view.press_key(.enter, .{});
    _ = try s.view.settle(s.ctx, &s.app);
    try link.perform(&s.app, &s.client, arena, PROJECT);
    try testing.expect(s.ctx.find_tag("prompt_leave_wait") == null);
    const request = (s.app.local_queue() orelse return error.MissingQueue).hold.request;
    try io.sleep(.fromMilliseconds(65), .awake);
    _ = try link.drain_async(&s.app, &s.client, arena, PROJECT);
    s.client.config.timeout_ms = 2000;
    _ = try s.view.settle(s.ctx, &s.app);
    // The host is silent for this prompt only: the user stops the wait.
    try s.view.click_tag(s.ctx, "prompt_leave_wait");
    _ = try s.view.settle(s.ctx, &s.app);
    try link.perform(&s.app, &s.client, arena, PROJECT);
    try testing.expect(!s.app.has_pending_turn_start("root"));
    try testing.expectEqualStrings(draft_bytes, s.app.composer.text());
    // One request went: the read of the history. A send before its reply sends no prompt.
    try testing.expectEqual(late + 2, s.client.next_id);
    s.app.ask(.{ .submit = .steer });
    try link.perform(&s.app, &s.client, arena, PROJECT);
    try testing.expectEqual(late + 2, s.client.next_id);
    try testing.expectEqualStrings(draft_bytes, s.app.composer.text());
    try testing.expectEqualStrings(link.HISTORY_CHECK, s.app.composer.notice());
    // The history arrives: the user sees it and can send.
    try write_reply(s.peer.?, late + 1, "{\"last_seq\":8,\"snapshot\":{\"snapshot_seq\":8," ++
        "\"session\":{\"id\":\"root\",\"status\":\"idle\",\"last_seq\":8},\"items\":[]}}");
    try settle_open_in(&s.app, &s.client, arena, PROJECT);
    const q = s.app.local_queue() orelse return error.MissingQueue;
    try testing.expect(!q.needs_snapshot);
    try testing.expectEqualStrings(draft_bytes, s.app.composer.text());
    try testing.expect(!s.app.has_pending_turn_start("root"));
    s.app.ask(.{ .submit = .steer });
    try link.perform(&s.app, &s.client, arena, PROJECT);
    try testing.expect(s.app.has_pending_turn_start("root"));
    // The host can still accept the first send: the same prompt keeps its request id.
    try testing.expectEqualStrings(&request, &q.hold.request);
    // The history shows the prompt: the same text is then a second prompt.
    s.app.queues.slot_for("root").?.turn_start.?.late = true;
    _ = try s.view.settle(s.ctx, &s.app);
    try s.view.click_tag(s.ctx, "prompt_leave_wait");
    _ = try s.view.settle(s.ctx, &s.app);
    try link.perform(&s.app, &s.client, arena, PROJECT);
    try write_reply(s.peer.?, s.client.next_id - 1, "{\"last_seq\":8,\"snapshot\":" ++
        "{\"snapshot_seq\":8,\"session\":" ++
        "{\"id\":\"root\",\"status\":\"idle\",\"last_seq\":8},\"items\":[]}}");
    try settle_open_in(&s.app, &s.client, arena, PROJECT);
    try s.app.timeline.set_pending_user(arena, DRAFT ++ " [Image #1]", &.{});
    try s.app.timeline.confirm_pending_user("accepted");
    // A later prompt of another client does not hide it.
    try s.app.timeline.set_pending_user(arena, "another prompt", &.{});
    try s.app.timeline.confirm_pending_user("other");
    s.app.ask(.{ .submit = .steer });
    try link.perform(&s.app, &s.client, arena, PROJECT);
    try testing.expect(s.app.has_pending_turn_start("root"));
    try testing.expect(!std.mem.eql(u8, &request, &q.hold.request));

    // A refusal gives the text back with its image.
    const refused = s.client.next_id - 1;
    var writer = s.peer.?.writer(io, &.{});
    try writer.interface.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32602," ++
        "\"message\":\"bad input\",\"data\":{{\"kind\":\"invalid_params\"}}}}}}\n", .{refused});
    try testing.expect(try read_host_ready(&s.app, &s.client, arena, PROJECT));
    try testing.expect(!s.app.has_pending_turn_start("root"));
    _ = try s.view.settle(s.ctx, &s.app);
    try s.expect_draft(draft_bytes);
}

test "reconnect receiver: a small window keeps the control that leaves a late prompt" {
    const View = titan.testing.Testing;
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.start(ROOTS_ONLY, &.{ ROSTER, "{}" });
    const arena = s.arena.allocator();
    try s.app.timeline.set_pending_user(arena, "a late prompt", &.{});
    s.app.composer.set_text("1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12");
    s.app.composer.set_notice(.failure, link.HOST_SILENT, .{});
    _ = try s.app.queues.get(gpa, "root");
    s.app.queues.slot_for("root").?.turn_start = .{
        .session = .of("root"),
        .mode = .queue,
        .from_composer = true,
        .late = true,
    };
    for ([_]View{
        .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1)),
        .init(gpa, .pixels(.{ .width = 1400, .height = 320 }, 1)),
        .init(gpa, .pixels(.{ .width = 900, .height = 200 }, 1)),
        .init(gpa, .cells(100, 30)),
        .init(gpa, .cells(100, 10)),
        .init(gpa, .cells(60, 6)),
    }) |view| {
        s.view.deinit();
        s.view = view;
        _ = try s.view.settle(s.ctx, &s.app);
        const id = s.ctx.find_tag("prompt_leave_wait") orelse return error.NoControl;
        const box = s.ctx.box_of(id) orelse return error.NoBox;
        const size = s.view.frame_metrics.size;
        try testing.expect(box.y >= 0 and box.y + box.height <= size.height);
        s.app.intent = .none;
        try s.view.click_tag(s.ctx, "prompt_leave_wait");
        _ = try s.view.settle(s.ctx, &s.app);
        try testing.expect(s.app.intent == .leave_late_prompt);
    }
    s.app.intent = .none;
}

// no reference test: git grep -Ei 'test.*(host.loss|cold.connect)' a0301b53d -- src/gui
test "reconnect receiver: an absent host leaves the draft drawable" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.start(ROOTS_ONLY, &.{ ROSTER, "{}" });
    const draft_bytes = try s.draft();
    defer gpa.free(draft_bytes);
    try send_event(s.peer.?,
        \\{"type":"request.opened","session":"root","seq":8,"data":{"request":"approval",
        \\"session":"root","kind":"tool","reason":"Run tool?","available_decisions":["deny"]}}
    );
    try testing.expect(try read_host_ready(&s.app, &s.client, s.arena.allocator(), PROJECT));
    s.reset();
    _ = try s.view.settle(s.ctx, &s.app);
    try testing.expectEqualStrings("approval", s.app.card.request());
    try s.host.dir.dir.deleteFile(io, "host");
    s.disconnect();
    try testing.expect(try read_host_ready(&s.app, &s.client, s.arena.allocator(), PROJECT));
    try s.frames(&.{ "Root work", "Other work" });
    try s.expect_draft(draft_bytes);
    try testing.expectEqualStrings("root", s.app.current() orelse "");
    try testing.expectEqualStrings("approval", s.app.card.request());
    try testing.expect(!s.app.card.answered);
}

test "reconnect receiver: the rebuilt session tree keeps exact titles and unique run ids" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.start(PAGE, &.{ ROSTER, "{}", "{}" });
    try s.frames(&.{ "Root work", "Other work", "Plan A" });
    try s.expect_run("run-a");

    try send_event(s.peer.?,
        \\{"session":"root","seq":8,"type":"subagent.updated",
        \\ "data":{"session":"run-a","state":"done"}}
    );
    try name_subagent(&s, "Plan A Δ");
    try s.frames(&.{ "Root work", "Other work", "Plan A Δ" });
    try s.expect_run("run-a");
    try testing.expectEqual(0, s.title_count("Plan A"));

    try s.reconnect(NEW_PAGE);
    try s.frames(&.{ "Root work", "Fresh work", "Plan A Δ" });
    try s.expect_run("run-a");
    try s.resubscribe(SNAPSHOT_8);
    try testing.expectEqualStrings("", s.app.composer.notice());
    try s.frames(&.{ "Root work", "Fresh work", "Plan A Δ" });
    try s.expect_run("run-a");
}
