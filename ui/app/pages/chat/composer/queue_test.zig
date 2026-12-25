//! Frame input through the live dispatch path. For mutations check the request that left
//! the socket, not just the action returned by a button.
const std = @import("std");
const titan = @import("titan");
const client_file = @import("ymir_client");
const App = @import("../../../app.zig").App;
const link = @import("../../../services/link.zig");
const queue = @import("queue.zig");
const queue_link = @import("queue_link.zig");
const FakeHost = @import("../../../services/link_test.zig").FakeHost;
const settle_open = @import("../../../services/link_test.zig").settle_open;
const wire = client_file.wire;
const t = std.testing;
const mention = @import("mention.zig");
const gpa = t.allocator;
const io = t.io;
const Testing = titan.testing.Testing;

fn quiet_warnings() std.log.Level {
    const previous = t.log_level;
    t.log_level = .err;
    return previous;
}
const Screen = struct {
    app: App,
    ctx: *titan.Context,
    view: Testing,
    arena: std.heap.ArenaAllocator,
    host: FakeHost,
    client: client_file.Client,
    peer: std.Io.net.Stream,

    fn init(s: *Screen) !void {
        return s.init_at(1);
    }

    /// `density`: physical pixels per point (s1, s2).
    fn init_at(s: *Screen, density: f32) !void {
        return s.init_sized(1400, 900, density);
    }

    fn init_sized(s: *Screen, width: f32, height: f32, density: f32) !void {
        // skip: requires POSIX (not supported on Windows).
        if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
        s.host = try .init(io);
        errdefer s.host.deinit(io);
        s.client = try .init(gpa, io, .{ .name = "queue-test", .timeout_ms = 2000 });
        errdefer s.client.deinit();
        try s.client.connect(s.host.path());
        s.peer = try s.host.server.accept(io);
        errdefer s.peer.close(io);
        s.app = .init(gpa);
        errdefer s.app.deinit();
        try s.app.set_current("s_1");
        s.app.timeline.turn_status = .running;
        s.app.focus = .composer;
        s.ctx = try titan.Context.create(gpa, .{});
        errdefer s.ctx.destroy(gpa);
        s.arena = .init(gpa);
        errdefer s.arena.deinit();
        s.view = .init(gpa, .pixels(.{ .width = width, .height = height }, density));
        errdefer s.view.deinit();
        try s.frame();
    }

    fn deinit(s: *Screen) void {
        s.peer.close(io);
        s.client.deinit();
        s.host.deinit(io);
        s.view.deinit();
        s.ctx.destroy(gpa);
        s.app.deinit();
        s.arena.deinit();
    }

    fn frame(s: *Screen) !void {
        _ = try s.view.settle(s.ctx, &s.app);
    }

    fn dispatch(s: *Screen) !void {
        try s.frame();
        try link.perform(&s.app, &s.client, s.arena.allocator(), .{ .id = "p" });
        try s.frame();
    }

    fn click(s: *Screen, tag: []const u8) !void {
        try s.view.click_tag(s.ctx, tag);
        try s.dispatch();
    }

    fn click_row(s: *Screen, tag: []const u8, ordinal: u32) !void {
        var index: u32 = 0;
        for (s.ctx.tags.items) |entry| {
            if (!std.mem.eql(u8, s.ctx.event_text(entry.tag), tag)) continue;
            if (index == ordinal) {
                const rect = s.ctx.box_of(entry.id) orelse return error.TestUnexpectedResult;
                try s.view.click(rect.center());
                return s.dispatch();
            }
            index += 1;
        }
        return error.TestUnexpectedResult;
    }
    fn row_tag_id(s: *Screen, tag: []const u8, ordinal: u32) !titan.Id {
        var index: u32 = 0;
        for (s.ctx.tags.items) |entry| {
            if (!std.mem.eql(u8, s.ctx.event_text(entry.tag), tag)) continue;
            if (index == ordinal) return entry.id;
            index += 1;
        }
        return error.TestUnexpectedResult;
    }

    fn key(s: *Screen, code: titan.event.KeyCode, mods: titan.event.Modifiers) !void {
        try s.view.press_key(code, mods);
        try s.dispatch();
    }

    fn enqueue(s: *Screen, body: []const u8) !void {
        s.app.composer.set_text(body);
        const before = s.client.next_id;
        try s.key(.enter, .{});
        try t.expectEqual(before, s.client.next_id);
        try t.expectEqualStrings("", s.app.composer.text());
    }

    fn reply(s: *Screen, offset: i64, member: []const u8) !void {
        var writer = s.peer.writer(io, &.{});
        try writer.interface.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},{s}}}\n", .{
            s.client.next_id + offset, member,
        });
        try writer.interface.flush();
    }

    fn event(s: *Screen, json: []const u8) !client_file.timeline.Change {
        const arena = s.arena.allocator();
        const parsed = try std.json.parseFromSliceLeaky(wire.Event, arena, json, .{});
        return link.apply(&s.app, arena, .{ .event = parsed });
    }

    fn pending(s: *Screen) !void {
        try t.expectEqual(.applied, try s.event(PENDING));
        try s.frame();
    }

    // Open reads A; B goes on in the background and keeps its subscription (F22).
    fn reopen_a(s: *Screen, items: []const u8) !void {
        // This peer implements the snapshot and session read, not the optional listings.
        s.client.served.remove(.@"queue/list");
        s.client.served.remove(.@"settings/read");
        s.client.served.remove(.@"subagents/list");
        s.client.served.remove(.@"model/list");
        const session = "{\"id\":\"s_1\",\"status\":\"idle\",\"last_seq\":10}";
        try s.reply(0, try s.arena.allocator().print("{s}{s}{s}", .{
            "\"result\":{\"last_seq\":10,\"snapshot\":{\"snapshot_seq\":10,\"session\":" ++
                session ++ ",\"items\":[",
            items,
            "]}}",
        }));
        try s.reply(1, "\"result\":{\"session\":" ++ session ++ "}");
        try link.open(&s.app, &s.client, s.arena.allocator(), "s_1");
        // This peer has no Diff service: skip the vcs/diff load that an open asks for.
        s.app.diff_pending = false;
    }

    fn visible(s: *Screen, body: []const u8) bool {
        return std.mem.find(u8, s.view.recorded(), body) != null;
    }

    fn requests(s: *Screen, expected: []const []const []const u8) !void {
        s.client.close_link();
        var buf: [4096]u8 = undefined;
        var reader = s.peer.reader(io, &buf);
        for (expected) |fields| {
            const line = (try reader.interface.takeDelimiter('\n')) orelse
                return error.TestUnexpectedResult;
            for (fields) |field| try t.expect(std.mem.find(u8, line, field) != null);
        }
        try t.expectEqual(null, try reader.interface.takeDelimiter('\n'));
    }
};
test "link: the sidebar opens history without waiting for a runner reply" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.app.set_sessions(&.{.{ .id = "s_2", .title = "Cold", .status = .idle }});
    const session = "{\"id\":\"s_2\",\"status\":\"idle\",\"last_seq\":10}";
    try s.reply(0, "\"result\":{\"last_seq\":10,\"snapshot\":{\"snapshot_seq\":10,\"session\":" ++
        session ++ ",\"items\":[]}}");
    s.app.intent = .{ .open = 0 };
    try link.perform(&s.app, &s.client, s.arena.allocator(), .{ .id = "p" });
    try settle_open(&s.app, &s.client, s.arena.allocator());
    try t.expectEqualStrings("s_2", s.app.current().?);
    try t.expectEqual(10, s.client.delivered_seq("s_2").?);
    try s.requests(&.{ &.{"session/subscribe"}, &.{"model/list"} });
}

const PENDING =
    \\{"session":"s_1","type":"queue.updated","seq":5,"data":[
    \\{"id":"u_42","mode":"steer","text":"steer text"}]}
;
const END =
    \\{"session":"s_1","type":"turn.completed","seq":9,"data":{"status":"completed"}}
;
const EXIT =
    \\{"session":"s_1","type":"status.updated","data":{"busy":false,"x-ymir/exit":{}}}
;
const REFUSED = "\"error\":{\"code\":-32001,\"message\":\"row refused\"," ++
    "\"data\":{\"kind\":\"overloaded\"}}";
const INTERNAL = "\"error\":{\"code\":-32603,\"message\":\"the session runner exited\"," ++
    "\"data\":{\"kind\":\"internal\"}}";
const ACCEPTED = "\"result\":{\"item\":\"u_7\",\"queued\":true,\"seq\":7}";
const CANCELLED = "\"result\":{\"seq\":6}";

// no reference test: Zig ymui queue controls frame-region retention test
test "queue controls: list fresh pending steers and local prompts without dropping frame regions" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.enqueue("next task");
    try s.pending();
    try t.expect(s.visible("Steer"));
    try t.expect(s.visible("steer text"));
    try t.expect(s.visible("next task"));
    for ([_][]const u8{ "timeline", "prompt", "status", "right_card", "sidebar_card" }) |tag| {
        const box = s.ctx.box_of(s.ctx.find_tag(tag).?).?;
        try t.expect(box.height > 0 and box.width > 0);
    }
    try t.expectEqual(.ignored, try s.event(PENDING));
    try t.expectEqual(.ignored, try s.event(
        \\{"session":"s_other","seq":99,"type":"queue.updated","data":[]}
    ));
    try t.expectEqual(1, s.app.pending.count);
}

test "GUI spacing: the gap between steers takes room from the timeline" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try t.expectEqual(.applied, try s.event(
        \\{"session":"s_1","type":"queue.updated","seq":5,"data":[
        \\{"id":"u_42","mode":"steer","text":"first steer"},
        \\{"id":"u_43","mode":"steer","text":"second steer"}]}
    ));
    try s.frame();
    const list = s.ctx.find_tag("pending_list").?;
    const timeline = s.ctx.find_tag("timeline").?;
    const before = s.ctx.box_of(list).?;
    const timeline_before = s.ctx.box_of(timeline).?;
    s.app.spacing.queue = 20;
    s.app.spacing.scale = 150;
    try s.frame();
    try t.expectEqual(before.height + 18, s.ctx.box_of(list).?.height);
    try t.expectEqual(timeline_before.height - 18, s.ctx.box_of(timeline).?.height);
    try t.expect(s.visible("first steer"));
    try t.expect(s.visible("second steer"));
}

// reference: src/gui/app_queue.odin:342 (layout_queue sticky bottom + Show all/Show fewer)
test "queue controls: unfold the group, scroll its rows and fold again" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    for (0..12) |i| {
        var buf: [16]u8 = undefined;
        try s.enqueue(try std.mem.print(&buf, "waiting {d}", .{i}));
    }
    try t.expect(!s.visible("waiting 11"));
    try s.click("queue_group");
    try t.expect(s.visible("waiting 11"));
    try t.expect(!s.visible("waiting 0"));
    const pos = try Testing.center_of(s.ctx, "queue_list");
    try s.view.push(.{ .wheel = .{ .position = pos, .delta = .{ .x = 0, .y = -200 } } });
    try s.frame();
    try t.expect(s.visible("waiting 0"));
    try s.view.push(.{ .wheel = .{ .position = pos, .delta = .{ .x = 0, .y = 200 } } });
    try s.frame();
    try s.click("queue_group");
    try t.expect(!s.visible("waiting 11"));
}

// reference: src/gui/app_queue.odin:335 (QUEUE_BUBBLE_LINES fold and inner scroll)
test "queue controls: long multiline prompt shows whole, folds to 6 lines and scrolls inside" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.enqueue(
        "Long one\nline 2\nline 3\nline 4\nline 5\nline 6\nline 7\nline 8\nline 9\nLONG_TAIL",
    );
    try t.expect(s.visible("Long one"));
    try t.expect(s.visible("LONG_TAIL"));
    const pos = try Testing.center_of(s.ctx, "queue_list");
    try s.view.push(.{ .wheel = .{ .position = pos, .delta = .{ .x = 0, .y = -40 } } });
    try s.frame();
    try s.click("queue_expand");
    try t.expect(!s.visible("LONG_TAIL"));
    try t.expect(s.visible("line 5"));
    const inner = try Testing.center_of(s.ctx, "queue_bubble_scroll");
    try s.view.push(.{ .wheel = .{ .position = inner, .delta = .{ .x = 0, .y = 40 } } });
    try s.frame();
    try t.expect(s.visible("LONG_TAIL"));
    try s.click("queue_expand");
    try t.expect(s.visible("Long one"));
}

// reference: src/gui/app_queue.odin:510-534 (a folded bubble keeps the bubble's x, width and
// dashed border; only its height is capped)
test "queue controls: a folded long prompt keeps the bordered bubble" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.enqueue(
        "Long one\nline 2\nline 3\nline 4\nline 5\nline 6\nline 7\nline 8\nline 9\nLONG_TAIL",
    );
    const whole = try bubble_box(&s, "queue_bubble");
    const pos = try Testing.center_of(s.ctx, "queue_list");
    try s.view.push(.{ .wheel = .{ .position = pos, .delta = .{ .x = 0, .y = -40 } } });
    try s.frame();
    try s.click("queue_expand");
    try t.expect(!s.visible("LONG_TAIL"));
    const folded = try bubble_box(&s, "queue_bubble");
    const inner = try bubble_box(&s, "queue_bubble_scroll");
    try t.expectEqual(whole.x, folded.x);
    try t.expectEqual(whole.width, folded.width);
    try t.expect(folded.height < whole.height);
    try t.expect(inner.x > folded.x);
    try t.expect(inner.y > folded.y);
    try t.expect(inner.x + inner.width < folded.x + folded.width);
    try t.expect(inner.y + inner.height < folded.y + folded.height);
    var lines = std.mem.splitScalar(u8, s.view.recorded(), '\n');
    var bordered = false;
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "border ")) continue;
        if (std.mem.find(u8, line, "tag=queue_bubble") == null) continue;
        bordered = std.mem.find(u8, line, "width=1,1,1,1") != null;
    }
    try t.expect(bordered);
}

// reference: src/gui/app_queue.odin:481-535 (a queued message: its image tokens are chips, in
// a dashed, unfilled bubble: `paint.fill(..., {}, max(S, 1), edge, dash = 4 * S)`)
test "queue controls: a queued image shows its chip in a dashed bubble" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    var buffer: [mention.CHIP_BYTES_MAX + 2]u8 = undefined;
    const token = try s.app.composer.images.insert(gpa, &buffer, .{
        .source = "dot.png",
        .data = "\x89PNG\r\n\x1a\n",
        .text = "",
        .caret = 0,
    });
    var body: [256]u8 = undefined;
    try s.enqueue(try std.mem.print(&body, "look at {s}please", .{token}));
    try t.expect(s.ctx.find_tag("queue_image_chip") != null);
    try t.expect(s.visible("\"Image 1\""));
    try t.expect(!s.visible("dot.png"));
    var lines = std.mem.splitScalar(u8, s.view.recorded(), '\n');
    var dashed = false;
    var filled = false;
    while (lines.next()) |line| {
        if (!std.mem.endsWith(u8, line, "tag=queue_bubble")) continue;
        if (std.mem.startsWith(u8, line, "rectangle ")) filled = true;
        if (std.mem.startsWith(u8, line, "border ")) {
            dashed = std.mem.find(u8, line, " dash=4,4") != null;
        }
    }
    try t.expect(dashed);
    try t.expect(!filled);
}

// reference: src/gui/app_queue.odin:470-477 (bubble_x: right-aligned, at most 80% of the pane
// wide) and src/gui/app_queue.odin:534 (the dashed edge on the bubble's four sides)
test "queue controls: a long queued line keeps the dashed bubble inside the pane" {
    for ([_]f32{ 1, 2 }) |density| {
        var s: Screen = undefined;
        try s.init_at(density);
        defer s.deinit();
        var body: [600]u8 = undefined;
        for (0..body.len / 6) |k| @memcpy(body[k * 6 ..][0..6], "words ");
        try s.enqueue(body[0 .. body.len - 1]);
        const list = try bubble_box(&s, "queue_list");
        const edge = try recorded_box(&s, "border ", "tag=queue_bubble") orelse
            return error.NoBubbleBorder;
        // The recorded frame is in physical pixels: the edge is max(S, 1) wide, dashes 4 * S.
        var sides: [32]u8 = undefined;
        const widths = try std.mem.print(&sides, "width={d},{d},{d},{d}", .{
            density, density, density, density,
        });
        try t.expect(std.mem.find(u8, edge.line, widths) != null);
        try t.expect(std.mem.find(u8, edge.line, try std.mem.print(&sides, " dash={d},{d}", .{
            4 * density, 4 * density,
        })) != null);
        // The list clips its rows: the whole edge, its right side too, is inside it.
        try t.expect(edge.box.x >= list.x);
        try t.expect(edge.box.x + edge.box.width <= list.x + list.width);
        try t.expect(edge.box.width <= list.width * 0.8 + 0.5);
        // The right edge of the timeline column, which a sent prompt also has.
        const column_right = list.x + list.width - 16 * density;
        try t.expectEqual(column_right, edge.box.x + edge.box.width);
    }
}

// reference: src/gui/app_queue.odin:457-466 (queue_bubble: the images of a queued message go
// right-aligned under its bubble, img_row with QUEUE_THUMB_H)
test "queue controls: a queued image draws its thumbnail under the bubble" {
    for ([_]f32{ 1, 2 }) |density| {
        var s: Screen = undefined;
        try s.init_at(density);
        defer s.deinit();
        var buffer: [mention.CHIP_BYTES_MAX + 2]u8 = undefined;
        const token = try s.app.composer.images.insert(gpa, &buffer, .{
            .source = "dot.png",
            .data = PNG_1X1,
            .text = "",
            .caret = 0,
        });
        var body: [256]u8 = undefined;
        try s.enqueue(try std.mem.print(&body, "look at {s}please", .{token}));
        // The window thread decodes the bytes; here the load completes at once.
        var src_buffer: [24]u8 = undefined;
        const src = try std.mem.print(&src_buffer, "mem:{x}", .{std.hash.Fnv1a_64.hash(PNG_1X1)});
        if (s.app.images.take_load_request()) |request| gpa.free(request);
        try s.app.images.complete_load(gpa, src, .{ .ready = .{
            .source = @fromBackingInt(@as(u32, 1)),
            .width = 40,
            .height = 30,
        } }, 0);
        try s.frame();
        const bubble = (try recorded_box(&s, "border ", "tag=queue_bubble") orelse
            return error.NoBubbleBorder).box;
        const thumb = (try recorded_box(&s, "rectangle ", "tag=img_thumb_box") orelse
            return error.NoThumb).box;
        const image = (try recorded_box(&s, "image ", "") orelse return error.NoImage).box;
        try t.expect(thumb.y >= bubble.y + bubble.height);
        try t.expectEqual(bubble.x + bubble.width, thumb.x + thumb.width);
        // The image is 30 high; the outline goes around it on all four sides, because the
        // native paint puts a fill's border under its children.
        try t.expectEqual(32 * density, thumb.height);
        const outline = try recorded_box(&s, "border ", "tag=img_thumb_box") orelse
            return error.NoThumbBorder;
        var sides: [32]u8 = undefined;
        const widths = try std.mem.print(&sides, "width={d},{d},{d},{d}", .{
            density, density, density, density,
        });
        try t.expect(std.mem.find(u8, outline.line, widths) != null);
        try t.expect(std.mem.find(u8, outline.line, "radius=none") != null);
        try t.expectEqual(thumb, outline.box);
        try t.expectEqual(outline.box.x + density, image.x);
        try t.expectEqual(outline.box.y + density, image.y);
        try t.expectEqual(outline.box.width - 2 * density, image.width);
        try t.expectEqual(outline.box.height - 2 * density, image.height);
        const send = try bubble_box(&s, "queue_send");
        try t.expect(thumb.y + thumb.height <= send.y);
    }
}

// reference: src/gui/app_queue.odin:484-497 (queue_bubble_text: attached images without IMG_MARK draw
// image_chips above the bubble with a 6*S gap; empty text returns h without a bubble) and
// src/gui/app_layout.odin:1138-1152 (image_chips: right-to-left, 6*S apart, stops at left)
test "queue controls: a queued prompt with images shows chips above its bubble" {
    for ([_]f32{ 1, 2 }) |density| {
        var s: Screen = undefined;
        try s.init_at(density);
        defer s.deinit();
        const q = try s.app.queues.get(gpa, "s_1");
        try q.reserve_prompt(gpa, "Check both screenshots");
        _ = q.push("Check both screenshots");
        q.image_counts[0] = 2;
        try s.frame();

        const list = try bubble_box(&s, "queue_list");
        const bubble = (try recorded_box(&s, "border ", "tag=queue_bubble") orelse
            return error.NoBubbleBorder).box;
        var chips: [16]Recorded = undefined;
        const drawn = try recorded_boxes(&s, "rectangle ", "tag=image_chip", &chips);
        try t.expectEqual(@as(usize, 2), drawn.len);
        const first = drawn[0].box;
        const second = drawn[1].box;
        // Order: left-to-right "image 1", "image 2", right-aligned to the timeline column, 6*S
        // apart.
        try t.expect(first.x + first.width < second.x);
        try t.expectApproxEqAbs(6 * density, second.x - (first.x + first.width), 0.5);
        const column_right = list.x + list.width - 16 * density;
        try t.expectApproxEqAbs(column_right, second.x + second.width, 0.5);
        try t.expectApproxEqAbs(bubble.x + bubble.width, second.x + second.width, 0.5);
        try t.expectEqual(first.y, second.y);
        try t.expectEqual(first.height, second.height);
        // Chips sit above the dashed bubble with a 6*S vertical gap.
        try t.expectApproxEqAbs(6 * density, bubble.y - (first.y + first.height), 0.5);
        // Labels "image 1" and "image 2" appear in order; no "2 images" action label.
        const lbl1 = (try recorded_box(&s, "text ", "\"image 1\"") orelse
            return error.NoChipLabel1).box;
        const lbl2 = (try recorded_box(&s, "text ", "\"image 2\"") orelse
            return error.NoChipLabel2).box;
        try t.expect(lbl1.x < lbl2.x);
        try t.expect(!s.visible("\"2 images\""));
        // Single image uses "image", not "image 1".
        q.image_counts[0] = 1;
        try s.frame();
        const single = try recorded_boxes(&s, "rectangle ", "tag=image_chip", &chips);
        try t.expectEqual(@as(usize, 1), single.len);
        try t.expect(s.visible("\"image\""));
        try t.expect(!s.visible("\"image 1\""));
    }
}

// reference: src/gui/app_queue.odin:488-497 (images-only queued prompt draws chips and skips the bubble)
test "queue controls: a queued prompt with images only draws chips and no bubble" {
    for ([_]f32{ 1, 2 }) |density| {
        var s: Screen = undefined;
        try s.init_at(density);
        defer s.deinit();
        const q = try s.app.queues.get(gpa, "s_1");
        try q.reserve_prompt(gpa, "");
        _ = q.push("");
        q.image_counts[0] = 2;
        try s.frame();

        const list = try bubble_box(&s, "queue_list");
        var chips: [16]Recorded = undefined;
        const drawn = try recorded_boxes(&s, "rectangle ", "tag=image_chip", &chips);
        try t.expectEqual(@as(usize, 2), drawn.len);
        const gap = drawn[1].box.x - (drawn[0].box.x + drawn[0].box.width);
        try t.expectApproxEqAbs(6 * density, gap, 0.5);
        const column_right = list.x + list.width - 16 * density;
        try t.expectApproxEqAbs(column_right, drawn[1].box.x + drawn[1].box.width, 0.5);
        try t.expectEqual(null, try recorded_box(&s, "border ", "tag=queue_bubble"));
        try t.expectEqual(null, s.ctx.find_tag("queue_bubble"));
        const send = try bubble_box(&s, "queue_send");
        // 6*S below chips + 4*S before actions = 10*S.
        try t.expect(send.y >= drawn[0].box.y + drawn[0].box.height + 10 * density - 0.5);
        // Second row with text and images shares the queue without duplicate IDs.
        try q.reserve_prompt(gpa, "with text");
        _ = q.push("with text");
        q.image_counts[1] = 2;
        try s.frame();
        const all_chips = try recorded_boxes(&s, "rectangle ", "tag=image_chip", &chips);
        try t.expectEqual(@as(usize, 4), all_chips.len);
        var bubbles: [4]Recorded = undefined;
        const all_bubbles = try recorded_boxes(&s, "border ", "tag=queue_bubble", &bubbles);
        try t.expectEqual(@as(usize, 1), all_bubbles.len);
    }
}

// reference: src/gui/app_queue.odin:488 (IMG_MARK suppresses above-bubble chips) and
// src/gui/app_layout.odin:1141-1144 (width cap drops earlier chips from the left; count capped)
test "queue controls: queued image chips cap count and width, and skip inline markers" {
    // Inline "[Image #1]" suppresses chips above the bubble.
    {
        var s: Screen = undefined;
        try s.init();
        defer s.deinit();
        const q = try s.app.queues.get(gpa, "s_1");
        try q.reserve_prompt(gpa, "see [Image #1]");
        _ = q.push("see [Image #1]");
        q.image_counts[0] = 1;
        try s.frame();
        try t.expectEqual(null, s.ctx.find_tag("image_chips"));
        try t.expectEqual(null, try recorded_box(&s, "rectangle ", "tag=image_chip"));
    }
    // Count cap: more than Images.COUNT_MAX (8) caps at 8 chips.
    {
        var s: Screen = undefined;
        try s.init_sized(1800, 900, 1);
        defer s.deinit();
        s.app.client_settings.chat_width = .full;
        const q = try s.app.queues.get(gpa, "s_1");
        try q.reserve_prompt(gpa, "many");
        _ = q.push("many");
        q.image_counts[0] = 12;
        try s.frame();
        var chips: [16]Recorded = undefined;
        const drawn = try recorded_boxes(&s, "rectangle ", "tag=image_chip", &chips);
        try t.expectEqual(@as(usize, 8), drawn.len);
        try t.expect(s.visible("\"image 8\""));
        try t.expect(!s.visible("\"image 9\""));
        try t.expect(!s.visible("\"image 12\""));
    }
    // Width cap: narrow pane keeps the rightmost chips and drops earlier ones at left edge.
    {
        var s: Screen = undefined;
        try s.init_sized(520, 900, 1);
        defer s.deinit();
        const q = try s.app.queues.get(gpa, "s_1");
        try q.reserve_prompt(gpa, "tight");
        _ = q.push("tight");
        q.image_counts[0] = 6;
        try s.frame();
        const list = try bubble_box(&s, "queue_list");
        var chips: [16]Recorded = undefined;
        const drawn = try recorded_boxes(&s, "rectangle ", "tag=image_chip", &chips);
        try t.expect(drawn.len > 0 and drawn.len < 6);
        try t.expect(s.visible("\"image 6\""));
        try t.expect(!s.visible("\"image 1\""));
        for (drawn) |chip| {
            try t.expect(chip.box.x >= list.x - 0.5);
            try t.expect(chip.box.x + chip.box.width <= list.x + list.width + 0.5);
        }
    }
}

const PNG_1X1 = "\x89PNG\r\n\x1a\n" ++
    "\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x02\x00\x00\x00\x90wS\xde" ++
    "\x00\x00\x00\x0cIDATx\x9cc\xf8\xcf\xc0\x00\x00\x03\x01\x01\x00\xc9\xfe\x92\xef" ++
    "\x00\x00\x00\x00IEND\xaeB`\x82";

const Recorded = struct { box: titan.metrics.Rect, line: []const u8 };

/// The last recorded command that starts with `head` and has `part`.
fn recorded_box(s: *Screen, head: []const u8, part: []const u8) !?Recorded {
    var lines = std.mem.splitScalar(u8, s.view.recorded(), '\n');
    var found: ?Recorded = null;
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, head)) continue;
        if (std.mem.find(u8, line, part) == null) continue;
        found = .{ .box = try parse_box(line[head.len..]), .line = line };
    }
    return found;
}

/// Every recorded command that starts with `head` and has `part`, in draw order.
fn recorded_boxes(
    s: *Screen,
    head: []const u8,
    part: []const u8,
    out: []Recorded,
) ![]Recorded {
    var lines = std.mem.splitScalar(u8, s.view.recorded(), '\n');
    var n: usize = 0;
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, head)) continue;
        if (std.mem.find(u8, line, part) == null) continue;
        if (n >= out.len) return error.TooManyBoxes;
        out[n] = .{ .box = try parse_box(line[head.len..]), .line = line };
        n += 1;
    }
    return out[0..n];
}

/// "X,Y WxH ..." of a recorded command.
fn parse_box(text: []const u8) !titan.metrics.Rect {
    var words = std.mem.splitScalar(u8, text, ' ');
    const at = words.next() orelse return error.BadRecord;
    const size = words.next() orelse return error.BadRecord;
    const x, const y = std.mem.cutScalar(u8, at, ',') orelse return error.BadRecord;
    const w, const h = std.mem.cutScalar(u8, size, 'x') orelse return error.BadRecord;
    return .{
        .x = try std.fmt.parseFloat(f32, x),
        .y = try std.fmt.parseFloat(f32, y),
        .width = try std.fmt.parseFloat(f32, w),
        .height = try std.fmt.parseFloat(f32, h),
    };
}

fn bubble_box(s: *const Screen, tag: []const u8) !titan.metrics.Rect {
    const id = s.ctx.find_tag(tag) orelse return error.TagNotFound;
    return s.ctx.box_of(id) orelse error.BoxNotFound;
}

test "queue controls: edit a prompt and cancel to the draft and caret" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.enqueue("original");
    s.app.composer.set_text("draft");
    s.app.composer.caret_to = 2;
    try s.frame();
    try s.click("queue_edit");
    try t.expectEqualStrings("original", s.app.composer.text());
    s.app.composer.set_text("discarded");
    try s.key(.escape, .{});
    try t.expectEqualStrings("draft", s.app.composer.text());
    try t.expectEqual(2, s.app.composer.caret);
    try t.expectEqualStrings("original", s.app.local_queue().?.text(0));
    try s.requests(&.{});
}

// reference: src/gui/app_popups_test.odin:59 (.Queue_Edit = {shortcuts = true}) and
// src/gui/app_state.odin:355 (app_keys: keys_blocked turns the session shortcuts off).
test "popup registry: a queue edit turns the session shortcuts off until it ends" {
    const mac = @import("builtin").os.tag == .macos;
    const command: titan.event.Modifiers = .{ .super = mac, .ctrl = !mac };
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.enqueue("original");
    try s.click("queue_edit");
    try t.expect(s.app.composer.editing != .none);
    const left = s.app.panels.shown(.left);
    const right = s.app.panels.shown(.right);
    for ([_]u21{ 'b', 'd', 'f' }) |letter| {
        try s.view.push(.{ .key = .{ .code = .codepoint, .codepoint = letter, .mods = command } });
        try s.dispatch();
    }
    try t.expect(!s.app.view.find.shown);
    try s.view.push(.{ .key = .{ .code = .escape, .mods = .{ .shift = true } } });
    try s.dispatch();
    try t.expectEqual(left, s.app.panels.shown(.left));
    try t.expectEqual(right, s.app.panels.shown(.right));
    try t.expect(!s.app.panel_maxed);
    try t.expectEqualStrings("original", s.app.composer.text());
    try s.key(.escape, .{});
    try t.expect(s.app.composer.editing == .none);
    try s.view.push(.{ .key = .{ .code = .codepoint, .codepoint = 'd', .mods = command } });
    try s.dispatch();
    try t.expectEqual(!right, s.app.panels.shown(.right));
    try s.view.push(.{ .key = .{ .code = .codepoint, .codepoint = 'f', .mods = command } });
    try s.dispatch();
    try t.expect(s.app.view.find.shown);
    try s.requests(&.{});
}

test "queue controls: save in place; an edit holds automatic advance" {
    const prev_log = quiet_warnings();
    defer t.log_level = prev_log;
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.enqueue("one");
    try s.enqueue("two");
    s.app.composer.set_text("draft");
    try s.click("queue_edit");
    try t.expectEqual(.applied, try s.event(END));
    try s.dispatch();
    try t.expectEqual(1, s.client.next_id);
    s.app.composer.set_text("longer edited body");
    try s.key(.enter, .{});
    const q = s.app.local_queue().?;
    try t.expectEqualStrings("longer edited body", q.text(0));
    try t.expectEqualStrings("two", q.text(1));
    try t.expectEqualStrings("draft", s.app.composer.text());
    try s.reply(0, REFUSED);
    try s.dispatch();
    try t.expectEqual(2, q.count);
    try t.expectEqual(.ignored, try s.event(END));
    try s.dispatch();
    try s.requests(&.{&.{ "turn/start", "longer edited body", "\"mode\":\"queue\"" }});
}

test "queue controls: a refused middle row keeps its edit, id and position" {
    const prev_log = quiet_warnings();
    defer t.log_level = prev_log;
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.enqueue("first");
    try s.enqueue("middle");
    try s.enqueue("last");
    const q = s.app.local_queue().?;
    const key = q.keys[1];
    s.app.composer.set_text("draft");
    try s.click_row("queue_edit", 1);
    try t.expectEqualStrings("middle", s.app.composer.text());
    s.app.composer.set_text("new middle");
    try s.key(.enter, .{});
    try t.expectEqualStrings("draft", s.app.composer.text());
    try s.reply(0, REFUSED);
    try s.click_row("queue_send", 1);
    try t.expectEqual(key, q.keys[1]);
    try t.expectEqualStrings("first", q.text(0));
    try t.expectEqualStrings("new middle", q.text(1));
    try t.expectEqualStrings("last", q.text(2));
    try s.requests(&.{&.{ "turn/start", "new middle", "\"mode\":\"steer\"" }});
}

test "queue controls: Alt Up edits the newest item, and remove affects one id" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.enqueue("first");
    try s.enqueue("newest");
    try s.key(.up, .{ .alt = true });
    try t.expectEqualStrings("newest", s.app.composer.text());
    try s.key(.escape, .{});
    try s.click("queue_remove");
    try t.expectEqual(1, s.app.local_queue().?.count);
    try t.expectEqualStrings("newest", s.app.local_queue().?.text(0));
    try s.requests(&.{});
}

// reference: testdata/headless/queue_timeline.txt:18-57 and src/gui/app_queue.odin:360-365: the
// box offset moves only when a row comes, so after ⌥↑ and Cancel the first row's Send now
// still shows and steers the first message.
test "queue controls: Send now after an Alt Up edit and Cancel steers the first row" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    const first = "First queued: please refactor the parser so that every token keeps its byte " ++
        "offsets, and make sure that the error messages quote the line they were found on, " ++
        "because right now they only give the column.\nSecond line of the first message.\n" ++
        "Third line of the first message.";
    try s.enqueue(first);
    try s.enqueue("Second queued message");
    try s.enqueue("Third queued message\nwith two lines");
    try s.enqueue("Fourth queued message, the last one");
    try s.click("queue_group");
    try s.click("queue_group");
    try s.key(.up, .{ .alt = true });
    try t.expectEqualStrings("Fourth queued message, the last one", s.app.composer.text());
    try s.click("queue_cancel_edit");
    try t.expectEqual(.none, std.meta.activeTag(s.app.composer.editing));
    try s.reply(0, ACCEPTED);
    try s.click("queue_send");
    const q = s.app.local_queue().?;
    try t.expectEqual(3, q.count);
    try t.expectEqualStrings("Second queued message", q.text(0));
    const call: []const []const u8 = &.{
        "turn/start", "\"mode\":\"steer\"", "Third line of the first message.",
    };
    try s.requests(&.{call});
}

test "queue controls: send now retains a refused row and steers only after acceptance" {
    const prev_log = quiet_warnings();
    defer t.log_level = prev_log;
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.enqueue("one");
    try s.reply(0, REFUSED);
    try s.click("queue_send");
    try t.expect(s.visible("row refused"));
    try t.expectEqual(1, s.app.local_queue().?.count);
    try s.reply(0, ACCEPTED);
    try s.click("queue_send");
    try t.expectEqual(0, s.app.local_queue().?.count);
    const call: []const []const u8 = &.{ "turn/start", "\"mode\":\"steer\"", "one" };
    try s.requests(&.{ call, call });
}

test "own send: Send now goes to the end; an automatic start or a row in flight does not" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.enqueue("one");
    s.app.composer.set_text("two");
    s.app.view.follow_requested = false;
    try queue_link.enqueue(&s.app, "s_1", .queue);
    try t.expect(s.app.view.follow_requested);
    const q = s.app.local_queue() orelse return error.MissingQueue;
    const first = q.keys[0];
    const second = q.keys[1];
    const Kind = @FieldType(queue.Action, "kind");
    const Step = struct { kind: Kind, key: queue.Key, sends: bool, follows: bool };
    const steps = [_]Step{
        .{ .kind = .start, .key = first, .sends = true, .follows = false },
        .{ .kind = .send, .key = first, .sends = false, .follows = false },
        .{ .kind = .send, .key = second, .sends = true, .follows = true },
        .{ .kind = .send, .key = second, .sends = false, .follows = false },
    };
    for (steps, 0..) |step, index| {
        // The reply of the first row came: the second one can go.
        if (index == 2) {
            try s.reply(-1, ACCEPTED);
            try s.dispatch();
            while (s.app.has_pending_turn_start("s_1")) {
                _ = try link.drain_async(&s.app, &s.client, s.arena.allocator(), .{ .id = "p" });
            }
        }
        s.app.view.follow_requested = false;
        const before = s.client.next_id;
        const action: queue.Action = .{ .source = .local, .key = step.key, .kind = step.kind };
        try queue_link.act(&s.app, &s.client, s.arena.allocator(), action);
        try t.expectEqual(step.sends, s.client.next_id != before);
        try t.expectEqual(step.follows, s.app.view.follow_requested);
    }
}

test "own send: the queue starts its first row as no send of the user" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.enqueue("one");
    const q = s.app.local_queue() orelse return error.MissingQueue;
    q.due = true;
    s.app.timeline.turn_status = null;
    s.app.intent = .none;
    try s.frame();
    switch (s.app.intent) {
        .queue_action => |action| {
            try t.expectEqual(.start, action.kind);
            try t.expectEqual(q.keys[0], action.key);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "own send: the save of an edited steer goes to the end" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.pending();
    try s.reply(0, CANCELLED);
    try s.click("steer_edit");
    s.app.composer.set_text("edited steer");
    s.app.view.follow_requested = false;
    const before = s.client.next_id;
    try queue_link.save(&s.app, &s.client, s.arena.allocator());
    try t.expect(s.client.next_id != before);
    try t.expect(s.app.view.follow_requested);
}

test "queue controls: a press in one session cannot send a row in the next session" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.enqueue("stay in A");
    try s.app.set_current("s_2");
    try s.enqueue("stay in B");
    try s.app.set_current("s_1");
    try s.frame();
    const button_a = s.ctx.find_tag("queue_send").?;
    const point = try Testing.center_of(s.ctx, "queue_send");
    try s.view.push(.{ .mouse = .{ .action = .press, .button = .left, .position = point } });
    try s.frame();
    try t.expectEqual(button_a, s.ctx.capture);
    try s.app.set_current("s_2");
    try s.frame();
    try t.expect(s.ctx.find_tag("queue_send").? != button_a);
    try s.view.push(.{ .mouse = .{
        .action = .release,
        .button = .left,
        .position = try Testing.center_of(s.ctx, "queue_send"),
    } });
    try s.dispatch();
    try t.expectEqualStrings("stay in B", s.app.local_queue().?.text(0));
    try s.app.set_current("s_1");
    try t.expectEqualStrings("stay in A", s.app.local_queue().?.text(0));
    try s.requests(&.{});
}

test "queue controls: Review and Restore require a gesture in the owning session" {
    for ([_]bool{ false, true }) |review| {
        var s: Screen = undefined;
        try s.init();
        defer s.deinit();
        const tag = if (review) "queue_review" else "queue_restore";
        const full: [@import("composer.zig").TEXT_BYTES_MAX]u8 = @splat('x');
        for ([_][]const u8{ "s_2", "s_1" }) |id| {
            try s.app.set_current(id);
            const q = s.app.local_queue().?;
            if (review) {
                q.hold.kind = .send;
                try q.hold.bytes.appendSlice(gpa, id);
            } else {
                try q.recovered.appendSlice(gpa, id);
                s.app.composer.set_text(&full);
            }
        }
        try s.frame();
        const button = s.ctx.find_tag(tag).?;
        try s.view.push(.{ .mouse = .{
            .action = .press,
            .button = .left,
            .position = try Testing.center_of(s.ctx, tag),
        } });
        try s.frame();
        try t.expectEqual(button, s.ctx.capture);
        try s.app.set_current("s_2");
        s.app.composer.set_text("B draft");
        try s.frame();
        try t.expect(button != s.ctx.find_tag(tag).?);
        try s.view.push(.{ .mouse = .{
            .action = .release,
            .button = .left,
            .position = try Testing.center_of(s.ctx, tag),
        } });
        try s.dispatch();
        try t.expectEqualStrings("B draft", s.app.composer.text());
        try s.click(tag);
        try t.expectEqualStrings("B draft\n\ns_2", s.app.composer.text());
        const a = s.app.queues.find("s_1").?;
        try t.expectEqualStrings("s_1", if (review) a.hold.bytes.items else a.recovered.items);
        try s.requests(&.{});
    }
}

test "queue controls: Command Shift Enter steers the first item only with an empty draft" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.enqueue("first");
    try s.enqueue("second");
    s.app.composer.set_text("not empty");
    const mods: titan.event.Modifiers = .{ .super = true, .shift = true };
    try s.key(.enter, mods);
    try t.expectEqual(1, s.client.next_id);
    s.app.composer.set_text("");
    try s.reply(0, ACCEPTED);
    try s.key(.enter, mods);
    try t.expectEqualStrings("second", s.app.local_queue().?.text(0));
    try s.requests(&.{&.{ "turn/start", "first", "\"mode\":\"steer\"" }});
}

test "queue controls: paused rows wait for Send now, and a waiting steer can go back" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.enqueue("first");
    try s.enqueue("second");
    const q = s.app.local_queue().?;
    q.pause(.row);
    _ = try s.event(END);
    try s.dispatch();
    try t.expect(q.due);
    try t.expectEqual(1, s.client.next_id);

    // The row of a waiting steer has the look and the way back of a pending steer.
    q.modes[1] = .steer;
    try s.frame();
    try s.click("steer_back");
    try t.expectEqual(.queue, q.modes[1]);
    try t.expectEqualStrings("second", q.text(1));
    try t.expectEqual(1, s.client.next_id);

    try s.reply(0, "\"result\":{\"item\":\"u_7\",\"queued\":false,\"seq\":7}");
    try s.click("queue_send");
    try t.expectEqual(.none, q.paused);
    try t.expectEqual(1, q.count);
    try s.requests(&.{&.{ "turn/start", "first" }});
}

test "queue controls: a paused steer row tells that it waits, and Send now sends it" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.enqueue("steer one");
    const q = s.app.local_queue().?;
    q.modes[0] = .steer;
    try s.frame();
    try t.expect(!s.visible("Waits for you"));
    q.pause(.row);
    try s.frame();
    try t.expect(s.visible("Waits for you"));
    try s.view.move_to(s.ctx, "steer_edit");
    try s.frame();
    s.view.clock_ms += 500;
    try s.frame();
    try t.expect(s.visible("saving sends it"));
    try t.expect(!s.visible("back from the agent"));
    try s.reply(0, "\"result\":{\"item\":\"u_7\",\"queued\":true,\"seq\":7}");
    try s.click("queue_send");
    try t.expectEqual(0, q.count);
    try s.requests(&.{&.{ "turn/start", "steer one", "\"mode\":\"steer\"" }});
}

test "queue controls: save of a paused steer row sends the edited text" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.enqueue("steer one");
    const q = s.app.local_queue().?;
    q.modes[0] = .steer;
    q.pause(.row);
    try s.frame();
    try s.click("steer_edit");
    s.app.composer.set_text("edited steer");
    try s.reply(0, "\"result\":{\"item\":\"u_7\",\"queued\":true,\"seq\":7}");
    try s.key(.enter, .{});
    try t.expectEqual(0, q.count);
    try s.requests(&.{&.{ "turn/start", "edited steer", "\"mode\":\"steer\"" }});
}

test "queue controls: a failed prompt sent again during a turn goes before the paused rows" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.enqueue("two");
    try s.enqueue("three");
    const q = s.app.local_queue().?;
    q.pause(.draft);
    s.app.composer.set_text("one");
    try s.key(.enter, .{});
    for ([_][]const u8{ "one", "two", "three" }, 0..) |text, i|
        try t.expectEqualStrings(text, q.text(@intCast(i)));
    try t.expectEqual(.none, q.paused);
    try t.expectEqual(1, s.client.next_id);
    // A row that failed in its place keeps it: a new prompt goes last.
    q.pause(.row);
    s.app.composer.set_text("four");
    try s.key(.enter, .{});
    try t.expectEqualStrings("one", q.text(0));
    try t.expectEqualStrings("four", q.text(3));
}

test "queue controls: rows behind an unconfirmed prompt wait after the user drops its text" {
    const prev_log = quiet_warnings();
    defer t.log_level = prev_log;
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.enqueue("one");
    try s.reply(0, "\"result\":{}");
    try s.click("queue_send");
    const q = s.app.local_queue().?;
    try t.expectEqual(.send, q.hold.kind);
    // This prompt comes while the first one is uncertain: it waits behind it.
    s.app.composer.set_text("two");
    try s.key(.enter, .{});
    try t.expectEqualStrings("two", q.text(0));
    try s.frame();
    try t.expect(s.visible("Waits for you"));
    try s.view.move_to(s.ctx, "queue_send");
    try s.frame();
    s.view.clock_ms += 500;
    try s.frame();
    try t.expect(s.visible("check that first"));
    try s.click("queue_review");
    try t.expectEqualStrings("one", s.app.composer.text());
    s.app.composer.set_text("");
    _ = try s.event(END);
    try s.dispatch();
    try s.frame();
    try t.expect(s.visible("Waits for you"));
    try t.expectEqual(2, s.client.next_id);
}

test "queue controls: pull a pending steer and retain its edited text on a failed reissue" {
    const prev_log = quiet_warnings();
    defer t.log_level = prev_log;
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.pending();
    s.app.composer.set_text("draft");
    try s.reply(0, CANCELLED);
    try s.click("steer_edit");
    try t.expectEqualStrings("steer text", s.app.composer.text());
    try t.expectEqual(0, s.app.pending.count);
    s.app.composer.set_text("edited steer");
    try s.reply(0, REFUSED);
    try s.key(.enter, .{});
    try t.expectEqualStrings("draft", s.app.composer.text());
    try t.expectEqualStrings("edited steer", s.app.local_queue().?.text(0));
    try s.requests(&.{ &.{ "queue/cancel", "u_42" }, &.{ "turn/start", "edited steer", "steer" } });
}

test "queue controls: return only an acknowledged pending steer to local follow-ups" {
    const prev_log = quiet_warnings();
    defer t.log_level = prev_log;
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.pending();
    try s.view.move_to(s.ctx, "steer_back");
    try s.frame();
    s.view.clock_ms += 500;
    try s.frame();
    try t.expect(s.visible("it waits in the queue for the run to end"));
    try s.reply(0, REFUSED);
    try s.click("steer_back");
    try t.expectEqual(1, s.app.pending.count);
    try t.expectEqual(0, s.app.local_queue().?.count);
    try s.reply(0, CANCELLED);
    try s.click("steer_back");
    try t.expectEqual(0, s.app.pending.count);
    try t.expectEqualStrings("steer text", s.app.local_queue().?.text(0));
    try s.requests(&.{ &.{ "queue/cancel", "u_42" }, &.{ "queue/cancel", "u_42" } });
}

test "queue controls: stop restores acknowledged texts and clears before interrupt" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.enqueue("local");
    s.app.composer.set_text("draft");
    try s.reply(0, "\"result\":{\"seq\":9,\"withdrawn\":[" ++
        "{\"id\":\"u\",\"mode\":\"steer\",\"text\":\"just arrived\"}]}");
    try s.reply(1, "\"result\":{\"seq\":10}");
    try s.key(.escape, .{});
    try t.expectEqualStrings("draft\n\njust arrived\n\nlocal", s.app.composer.text());
    try t.expectEqual(0, s.app.local_queue().?.count);
    try s.requests(&.{ &.{"queue/clear"}, &.{"turn/interrupt"} });
}

test "queue controls: stop keeps local image ownership when it recovers withdrawn text" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    const arena = s.arena.allocator();
    const composer = &s.app.composer;
    const png = "\x89PNG\r\n\x1a\n";
    var scratch: [256]u8 = undefined;
    const chip = try composer.images.insert(gpa, &scratch, .{
        .text = "local ",
        .caret = "local ".len,
        .source = "dot.png",
        .data = png,
    });
    const local = try arena.print("local {s}", .{chip});
    try s.enqueue(local);

    // The remote row has an image, but its numbered text does not identify a local chip.
    try t.expectEqual(.applied, try s.event(
        \\{"session":"s_1","type":"queue.updated","seq":5,"data":[
        \\{"id":"u_42","mode":"steer","text":"remote [Image #1]","image_count":1}]}
    ));
    try s.reply(0, "\"result\":{\"seq\":6,\"withdrawn\":[" ++
        "{\"id\":\"u_42\",\"mode\":\"steer\",\"text\":\"remote [Image #1]\"}]}");
    try s.reply(1, "\"result\":{\"seq\":7}");
    try s.key(.escape, .{});

    const restored = try arena.print("remote [Image #1]\n\n{s}", .{local});
    try t.expectEqualStrings(restored, composer.text());
    const input = try composer.input_for(arena, composer.text());
    try t.expectEqualStrings("remote [Image #1]\n\nlocal [Image #1]", input.text);
    const images = input.images orelse return error.TestUnexpectedResult;
    try t.expectEqual(1, images.len);
    try t.expectEqualStrings("iVBORw0KGgo=", images[0].base64);
    try s.requests(&.{ &.{"queue/clear"}, &.{"turn/interrupt"} });
}

test "queue controls: a lost send reply holds the prompt for review instead of retrying" {
    const prev_log = quiet_warnings();
    defer t.log_level = prev_log;
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.enqueue("check delivery");
    try s.reply(0, "\"result\":{}");
    try s.click("queue_send");
    const q = s.app.local_queue().?;
    try t.expectEqual(.send, q.hold.kind);
    try t.expectEqual(0, q.count);
    try t.expectEqualStrings("check delivery", q.hold.bytes.items);
    _ = try s.event(END);
    try s.dispatch();
    try s.click("queue_review");
    try t.expectEqualStrings("check delivery", s.app.composer.text());
    try s.requests(&.{&.{ "turn/start", "client_request_id", "check delivery" }});
}

test "queue controls: commit followed by host internal error cannot make a prompt runnable" {
    const prev_log = quiet_warnings();
    defer t.log_level = prev_log;
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.enqueue("committed");
    // The client buffers the durable user item while waiting for the call's reply.
    var writer = s.peer.writer(io, &.{});
    try writer.interface.writeAll(
        \\{"jsonrpc":"2.0","method":"event","params":{"session":"s_1","seq":6,
    ++ "\"type\":\"item.completed\",\"item\":\"u\"," ++
        "\"data\":{\"id\":\"u\",\"kind\":\"user_message\"," ++
        "\"status\":\"completed\",\"data\":{\"text\":\"committed\"}}}}\n");
    try writer.interface.flush();
    try s.reply(0, INTERNAL);
    try s.click("queue_send");
    const arena = s.arena.allocator();
    _ = try link.apply(&s.app, arena, try s.client.next_message(arena));
    try t.expect(s.app.timeline.find("u") != null);
    _ = try s.event(END);
    try s.dispatch();
    const q = s.app.local_queue().?;
    try t.expectEqual(0, q.count);
    try t.expectEqual(.send, q.hold.kind);
    try t.expectEqualStrings("committed", q.hold.bytes.items);
    try t.expectEqualStrings("", s.app.composer.text());
    try s.requests(&.{&.{ "turn/start", "client_request_id" }});
}

test "queue controls: unconfirmed cancel and clear never adopt or automatically resend text" {
    const prev_log = quiet_warnings();
    defer t.log_level = prev_log;
    for ([_]bool{ false, true }) |clear| {
        var s: Screen = undefined;
        try s.init();
        defer s.deinit();
        try s.pending();
        try s.reply(0, INTERNAL);
        if (clear) try s.key(.escape, .{}) else try s.click("steer_edit");
        const q = s.app.local_queue().?;
        try t.expect(if (clear) q.hold.kind == .clear else q.hold.kind == .cancel);
        try t.expectEqualStrings("steer text", q.hold.bytes.items);
        try t.expectEqual(0, q.count);
        try t.expectEqual(.none, s.app.composer.editing);
        try s.dispatch();
        if (clear) {
            try t.expect(s.visible("Unseen rows may be missing"));
            try s.click("queue_review");
            try t.expectEqualStrings("steer text", s.app.composer.text());
        }
        const method = if (clear) "queue/clear" else "queue/cancel";
        try s.requests(&.{&.{ method, "client_request_id" }});
    }
}

test "queue controls: item delivery before the shorter list prevents duplicate exit recovery" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.pending();
    _ = try s.event(
        \\{"session":"s_1","seq":6,"type":"item.started","item":"u_42",
        \\"data":{"id":"u_42","kind":"user_message","status":"completed",
        \\"data":{"text":"steer text"}}}
    );
    _ = try s.event(EXIT);
    try t.expect(!s.app.turn_running());
    try t.expectEqual(0, s.app.pending.count);
    try t.expectEqualStrings("", s.app.composer.text());
}

test "queue controls: pulled steer stays first and exit keeps the unsaved edit and draft" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.enqueue("later");
    try s.pending();
    s.app.composer.set_text("draft");
    try s.reply(0, CANCELLED);
    try s.click("steer_edit");
    s.app.composer.set_text("unsaved change");
    _ = try s.event(EXIT);
    try t.expectEqualStrings("draft\n\nunsaved change\n\nlater", s.app.composer.text());
    try s.requests(&.{&.{ "queue/cancel", "u_42" }});
}

test "queue controls: two returned steers keep their order before local follow-ups" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.enqueue("L");
    _ = try s.event(
        \\{"session":"s_1","type":"queue.updated","seq":5,"data":[
        \\{"id":"u1","mode":"steer","text":"S1"},{"id":"u2","mode":"steer","text":"S2"}]}
    );
    try s.frame();
    try s.reply(0, CANCELLED);
    try s.click_row("steer_back", 0);
    try s.reply(0, "\"result\":{\"seq\":7}");
    try s.click_row("steer_back", 0);
    _ = try s.event(EXIT);
    try t.expectEqualStrings("S1\n\nS2\n\nL", s.app.composer.text());
    try s.requests(&.{ &.{ "queue/cancel", "u1" }, &.{ "queue/cancel", "u2" } });
}

test "queue controls: ordinary text stays local while the user's shell command runs" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    s.app.timeline.turn_status = null;
    s.app.set_shell_item("c");
    _ = try s.event(
        \\{"session":"s_1","seq":1,"type":"item.started","item":"c",
        \\"data":{"id":"c","kind":"command","status":"running","data":{"command":"pwd"}}}
    );
    try s.enqueue("after shell");
    try s.requests(&.{});
}

test "queue controls: the reopened shell owner advances only after its command completes" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    s.app.grammars.settle_project(s.app.project_root());
    s.app.set_shell_item("cmd");
    try s.enqueue("after command");
    try s.app.set_current("s_2");
    try t.expectEqualStrings("", s.app.shell_item());
    try s.reopen_a("{\"id\":\"cmd\",\"kind\":\"command\",\"status\":\"running\"," ++
        "\"data\":{\"command\":\"pwd\"}}");
    try t.expect(s.app.command_running());
    const before = s.client.next_id;
    try s.dispatch();
    try t.expectEqual(before, s.client.next_id);
    _ = try s.event(
        \\{"session":"s_1","seq":11,"type":"item.completed","item":"cmd",
        \\"data":{"id":"cmd","kind":"command","status":"completed","data":{"command":"pwd"}}}
    );
    try s.reply(0, "\"result\":{\"item\":\"u\",\"queued\":false,\"seq\":12}");
    try s.dispatch();
    try t.expectEqual(0, s.app.local_queue().?.count);
    try s.requests(&.{
        &.{"session/subscribe"},
        &.{"session/read"},
        &.{ "turn/start", "s_1", "after command" },
    });
}

test "queue controls: compaction holds the queue after a completed turn" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    _ = try s.event(END);
    _ = try s.event(
        \\{"session":"s_1","seq":10,"type":"item.started","item":"fold",
        \\"data":{"id":"fold","kind":"compaction","status":"running","data":{"summary":""}}}
    );
    try s.enqueue("after the fold");
    try t.expect(s.visible("Compacting context"));
    try t.expectEqual(1, s.app.local_queue().?.count);
    _ = try s.event(
        \\{"session":"s_1","seq":11,"type":"item.completed","item":"fold",
        \\"data":{"id":"fold","kind":"compaction","status":"completed","data":{"summary":"Done"}}}
    );
    try s.reply(0, "\"result\":{\"item\":\"u\",\"queued\":false,\"seq\":12}");
    try s.dispatch();
    try t.expect(!s.visible("Compacting context"));
    try t.expectEqual(0, s.app.local_queue().?.count);
    try s.requests(&.{&.{ "turn/start", "s_1", "after the fold" }});
}

test "queue controls: only a newly completed human prompt can take a matching draft" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    const snapshot =
        \\{"session":{"id":"s_1","status":"running","last_seq":1},"snapshot_seq":1,
        \\"turn":{"id":"t_1","status":"running"},"items":[
        \\{"id":"old","kind":"user_message","status":"completed",
        \\"data":{"text":"same prompt"}}]}
    ;
    const arena = s.arena.allocator();
    const parsed = try std.json.parseFromSliceLeaky(wire.Snapshot, arena, snapshot, .{});
    s.app.composer.set_text("same prompt");
    try s.app.load_current(arena, "s_1", &parsed, .existing);
    _ = try s.event(
        \\{"session":"s_1","seq":2,"type":"item.completed","item":"old",
        \\"data":{"id":"old","kind":"user_message","status":"completed",
        \\"data":{"text":"same prompt"}}}
    );
    try t.expectEqualStrings("same prompt", s.app.composer.text());
    _ = try s.event(
        \\{"session":"s_1","seq":3,"type":"item.completed","item":"automatic",
        \\"data":{"id":"automatic","kind":"user_message","status":"completed",
        \\"data":{"text":"same prompt","x-ymir/notice":true}}}
    );
    try t.expectEqualStrings("same prompt", s.app.composer.text());
    _ = try s.event(
        \\{"session":"s_1","seq":4,"type":"item.completed","item":"different",
        \\"data":{"id":"different","kind":"user_message","status":"completed",
        \\"data":{"text":"different prompt"}}}
    );
    try t.expectEqualStrings("same prompt", s.app.composer.text());
    _ = try s.event(
        \\{"session":"s_1","seq":5,"type":"item.completed","item":"accepted",
        \\"data":{"id":"accepted","kind":"user_message","status":"completed",
        \\"data":{"text":"same prompt"}}}
    );
    try t.expectEqualStrings("", s.app.composer.text());
}

test "queue controls: a recovery continuation does not insert a paragraph inside a prompt" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.enqueue("abcdefgh");
    const draft: [@import("composer.zig").TEXT_BYTES_MAX - 6]u8 = @splat('x');
    s.app.composer.set_text(&draft);
    _ = try s.event(EXIT);
    try t.expect(std.mem.endsWith(u8, s.app.composer.text(), "\n\nabcd"));
    // Make room without removing the recovered prefix.
    s.app.composer.set_text("abcd");
    try s.frame();
    try s.click("queue_restore");
    try t.expectEqualStrings("abcdefgh", s.app.composer.text());
}

test "queue controls: an off-screen completion advances in its original session only" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.enqueue("from A");
    try s.enqueue("still waiting");
    try s.app.set_current("s_2");
    s.app.composer.set_text("B draft");
    _ = try s.event(END);
    try s.reply(0, "\"result\":{\"item\":\"u\",\"queued\":false,\"seq\":11}");
    try s.dispatch();
    try t.expectEqualStrings("B draft", s.app.composer.text());
    try t.expectEqualStrings("still waiting", s.app.queues.find("s_1").?.text(0));
    try t.expectEqual(.ignored, try s.event(END));
    try s.dispatch();
    try s.requests(&.{&.{ "turn/start", "s_1", "from A" }});
}

test "queue controls: a parked resync blocks replay until the owner gets a full snapshot" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    s.app.grammars.settle_project(s.app.project_root());
    try s.enqueue("from A");
    try s.app.set_current("s_2");
    s.app.composer.set_text("B draft");
    _ = try s.event(
        \\{"session":"s_1","type":"resync"}
    );
    try t.expectEqual(.ignored, try s.event(END));
    try s.dispatch();
    try t.expectEqual(1, s.client.next_id);
    try t.expectEqualStrings("B draft", s.app.composer.text());
    try s.reply(0, "\"result\":{\"last_seq\":10}");
    try t.expectError(error.NoSnapshot, link.open(&s.app, &s.client, s.arena.allocator(), "s_1"));
    try s.dispatch();
    try t.expectEqualStrings("s_2", s.app.current().?);
    try t.expectEqual(2, s.client.next_id);
    try s.reopen_a("");
    try s.reply(0, "\"result\":{\"item\":\"u\",\"queued\":false,\"seq\":11}");
    try s.dispatch();
    try t.expectEqual(0, s.app.local_queue().?.count);
    try s.requests(&.{
        &.{"session/subscribe"},
        &.{"session/subscribe"},
        &.{"session/read"},
        &.{ "turn/start", "s_1", "from A" },
    });
}

// reference: src/gui/app_sessions.odin:251 (show_open: the session shown until now goes on in
// the background) and src/gui/app_sessions_test.odin:50: no unsubscribe on a switch.
test "queue controls: missing pending text after a resync is for review, not delivery" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    s.app.grammars.settle_project(s.app.project_root());
    try s.pending();
    try s.enqueue("local");
    try s.app.set_current("s_2");
    _ = try s.event(
        \\{"session":"s_1","type":"resync"}
    );
    // The new snapshot has no queue and no committed item for the cached ID.
    try s.reopen_a("");
    try s.dispatch();
    const q = s.app.local_queue().?;
    try t.expectEqual(.gap, q.hold.kind);
    try t.expectEqualStrings("steer text", q.hold.bytes.items);
    try t.expectEqualStrings("local", q.text(0));
    try t.expectEqualStrings("", s.app.composer.text());
    try t.expect(s.visible("Review last known text"));
    try s.requests(&.{ &.{"session/subscribe"}, &.{"session/read"} });
}

/// Second socket, after the runner exited during the disconnect. Replay has no exit event.
fn serve_reconnect(server: *std.Io.net.Server) !void {
    var peer = try server.accept(io);
    defer peer.close(io);
    const session = "{\"id\":\"s_1\",\"status\":\"idle\",\"last_seq\":12}";
    const results = [_][]const u8{
        "{\"protocol_version\":1,\"server_info\":{\"name\":\"test\",\"version\":\"1\"}," ++
            "\"client\":{\"id\":\"c\",\"level\":\"drive\"}," ++
            "\"capabilities\":{\"methods\":" ++
            "[\"initialize\",\"session/subscribe\",\"session/read\"]}}",
        \\{"last_seq":12}
        ,
        "{\"last_seq\":12,\"snapshot\":{\"session\":" ++ session ++ ",\"snapshot_seq\":12," ++
            "\"items\":[{\"id\":\"delivered\",\"kind\":\"user_message\"," ++
            "\"status\":\"completed\",\"data\":{\"text\":\"seen\"}}]," ++
            \\"queue":[{"id":"waiting","mode":"steer","text":"still pending"}]}}
        ,
        "{\"session\":" ++ session ++ "}",
    };
    var writer = peer.writer(io, &.{});
    for (results, 3..) |result, id| {
        const reply = "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}\n";
        try writer.interface.print(reply, .{ id, result });
    }
    try writer.interface.flush();
    var buf: [4096]u8 = undefined;
    var reader = peer.reader(io, &buf);
    const expected = [_][]const u8{
        "\"initialize\"",
        "\"initialized\"",
        "\"snapshot\":\"none\"",
        "\"snapshot\":\"full\"",
        "\"session/read\"",
    };
    for (expected) |field| {
        const line = (try reader.interface.takeDelimiter('\n')) orelse
            return error.TestUnexpectedResult;
        try t.expect(std.mem.find(u8, line, field) != null);
    }
    try t.expectEqual(null, try reader.interface.takeDelimiter('\n'));
}

test "queue controls: active disconnect reviews only the missing steer after reconnect" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    s.app.grammars.settle_project(s.app.project_root());
    const arena = s.arena.allocator();
    try s.reply(0, "\"result\":{\"last_seq\":1}");
    _ = try s.client.subscribe(arena, .{ .session = "s_1", .snapshot = .none });
    s.app.composer.set_text("missing steer");
    try s.reply(0, ACCEPTED);
    try s.key(.enter, .{ .super = true });
    _ = try s.event(
        \\{"session":"s_1","seq":8,"type":"queue.updated","data":[
        \\{"id":"u_7","mode":"steer","text":"missing steer"},
        \\{"id":"delivered","mode":"steer","text":"seen"},
        \\{"id":"waiting","mode":"steer","text":"still pending"}]}
    );
    try s.enqueue("local follow-up");
    try t.expectEqual(3, s.app.pending.count);
    // End the actual connection after checking its mutations. read_host must reconnect,
    // reconcile A without a switch or an exit event, and not retry the missing item.
    try s.requests(&.{ &.{"session/subscribe"}, &.{ "turn/start", "missing steer", "steer" } });
    var responder = try io.concurrent(serve_reconnect, .{&s.host.server});
    errdefer if (responder.cancel(io)) |_| {} else |_| {};
    try t.expect(try link.read_host(&s.app, &s.client, arena, .{ .id = "p" }));
    // This peer has no Diff service: skip the vcs/diff load that reconnect open asks for.
    s.app.diff_pending = false;
    try s.dispatch();
    s.client.close_link();
    try responder.await(io);
    const q = s.app.local_queue().?;
    try t.expect(!q.needs_snapshot);
    try t.expectEqual(.gap, q.hold.kind);
    try t.expectEqualStrings("missing steer", q.hold.bytes.items);
    try t.expectEqualStrings("local follow-up", q.text(0));
    try t.expectEqualStrings("", s.app.composer.text());
    try t.expect(s.app.timeline.find("delivered") != null);
    try t.expectEqual(1, s.app.pending.count);
    try t.expectEqualStrings("waiting", s.app.pending.id(0));
}

test "queue controls: switching preserves the unsaved edit and leaves the draft in its session" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.enqueue("one");
    s.app.composer.set_text("stash");
    try s.click("queue_edit");
    s.app.composer.set_text("unsaved");
    try s.app.set_current("s_2");
    try t.expectEqualStrings("", s.app.composer.text());
    try s.app.set_current("s_1");
    try t.expectEqualStrings("stash", s.app.composer.text());
    try t.expectEqualStrings("unsaved", s.app.local_queue().?.text(0));
    try s.requests(&.{});
}

test "queue controls: a full session store does not end the frame loop or lose exit text" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    for (0..50) |i| {
        var buf: [20]u8 = undefined;
        const id = try std.mem.print(&buf, "full_{d}", .{i});
        const q = try s.app.queues.get(gpa, id);
        try q.reserve_prompt(gpa, "held");
        _ = q.push("held");
    }
    // Fifty pinned queues cannot take the recovery space of the session we open next.
    try s.app.set_current("s_1");
    try s.pending();
    const opened = link.open(&s.app, &s.client, s.arena.allocator(), "s_52");
    try t.expectError(error.QueueSessionsFull, opened);
    try t.expectEqualStrings("s_1", s.app.current().?);
    s.app.composer.set_text("draft");
    _ = try s.event(EXIT);
    try s.frame();
    try t.expectEqual(0, s.app.pending.count);
    try t.expectEqualStrings("draft\n\nsteer text", s.app.composer.text());
    try t.expect(!s.app.turn_running());
    try s.app.set_current("full_0");
    try t.expectEqualStrings("", s.app.composer.text());
    try t.expectEqualStrings("held", s.app.local_queue().?.text(0));
    try s.app.set_current("s_1");
    try t.expectEqualStrings("draft\n\nsteer text", s.app.composer.text());
    try s.requests(&.{});
}

test "queue controls: runner exit recovers once; switching does not mix session queues" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.enqueue("local");
    try s.pending();
    try s.app.set_current("s_2");
    try s.frame();
    try t.expect(s.ctx.find_tag("queue_list") == null);
    try t.expectEqual(.ignored, try s.event(
        \\{"session":"s_1","type":"status.updated","data":{"busy":false}}
    ));
    try t.expectEqual(.applied, try s.event(EXIT));
    try t.expectEqualStrings("", s.app.composer.text());
    try s.app.set_current("s_1");
    try t.expectEqualStrings("steer text\n\nlocal", s.app.composer.text());
    _ = try s.event(EXIT);
    try t.expectEqualStrings("steer text\n\nlocal", s.app.composer.text());
    try s.requests(&.{});
}

fn enqueue_ready_image(s: *Screen, width: u32, height: u32, text_fmt: []const u8) !void {
    var buffer: [mention.CHIP_BYTES_MAX + 2]u8 = undefined;
    const token = try s.app.composer.images.insert(gpa, &buffer, .{
        .source = "dot.png",
        .data = PNG_1X1,
        .text = "",
        .caret = 0,
    });
    var body: [512]u8 = undefined;
    const sep = std.mem.find(u8, text_fmt, "{IMG}") orelse return error.MissingPlaceholder;
    const prompt = try std.mem.print(&body, "{s}{s}{s}", .{
        text_fmt[0..sep], token, text_fmt[sep + 5 ..],
    });
    try s.enqueue(prompt);
    var src_buf: [24]u8 = undefined;
    const src = try std.mem.print(&src_buf, "mem:{x}", .{std.hash.Fnv1a_64.hash(PNG_1X1)});
    if (s.app.images.take_load_request()) |req| gpa.free(req);
    try s.app.images.complete_load(gpa, src, .{ .ready = .{
        .source = @fromBackingInt(@as(u32, 1)),
        .width = width,
        .height = height,
    } }, 0);
    try s.frame();
}

// reference: a0301b53d:src/gui/app_images.odin:567-590 (img_thumb: hide button only on hover,
// top-right of thumbnail; "Hide from chat" tooltip sits above the thumbnail with no overlap)
test "queue bubble: hide button does not overlap thumbnail and no stray x sits under it" {
    for ([_]f32{ 1, 2 }) |density| {
        var s: Screen = undefined;
        try s.init_at(density);
        defer s.deinit();
        try enqueue_ready_image(&s, 160, 96, "look at {IMG}please");
        const thumb = (try recorded_box(&s, "rectangle ", "tag=img_thumb_box") orelse
            return error.NoThumb).box;
        // At rest: no hide button is drawn, no "Hide from chat" tooltip, and no stray x below.
        try t.expectEqual(null, try recorded_box(&s, "rectangle ", "tag=img_hide"));
        try t.expectEqual(null, try recorded_box(&s, "text ", "\"Hide from chat\""));
        var closes: [8]Recorded = undefined;
        const drawn_x = try recorded_boxes(&s, "text ", "\"×\"", &closes);
        for (drawn_x) |item| {
            const below_thumb = item.box.y >= thumb.y + thumb.height;
            const above_actions = item.box.y < (try bubble_box(&s, "queue_send")).y;
            try t.expect(!(below_thumb and above_actions));
        }
        // Hover thumbnail, then hover the revealed hide button and wait for tooltip delay.
        try s.view.move_to(s.ctx, "img_thumb_box");
        try s.frame();
        const hide_box = try bubble_box(&s, "img_hide");
        try s.view.push(.{ .motion = .{ .position = hide_box.center() } });
        try s.frame();
        s.view.clock_ms += 600;
        try s.frame();
        const tip = (try recorded_box(&s, "text ", "\"Hide from chat\"") orelse
            return error.NoHideTooltip).box;
        try t.expect(tip.y + tip.height <= thumb.y);
    }
}

// reference: a0301b53d:src/gui/app_queue.odin:420-436 (Send now with Arrow_Up, Pencil, X)
test "queue bubble: action row draws only the reference Send now, Edit and Remove buttons" {
    for ([_]f32{ 1, 2 }) |density| {
        var s: Screen = undefined;
        try s.init_at(density);
        defer s.deinit();
        try enqueue_ready_image(&s, 160, 96, "look at {IMG}please");
        const list = try bubble_box(&s, "queue_list");
        const send = try bubble_box(&s, "queue_send");
        const edit = try bubble_box(&s, "queue_edit");
        const remove = try bubble_box(&s, "queue_remove");
        const arrow = (try recorded_box(&s, "text ", "\"↑\"") orelse
            return error.NoSendArrow).box;
        const label = (try recorded_box(&s, "text ", "\"Send now\"") orelse
            return error.NoSendLabel).box;
        try t.expect(arrow.x >= send.x and arrow.x + arrow.width <= label.x);
        try t.expect(label.x + label.width <= send.x + send.width);
        try t.expect(send.x + send.width < edit.x);
        try t.expect(edit.x + edit.width < remove.x);
        const column_right = list.x + list.width - 16 * density;
        try t.expectApproxEqAbs(column_right, remove.x + remove.width, 0.5);
        try t.expectEqual(titan.IconButton.side_of(&s.ctx.metrics, .default), edit.height);
        try t.expectEqual(edit.height, remove.height);
        // Only the Remove button draws an X inside the queue list at rest.
        var closes: [8]Recorded = undefined;
        const drawn_x = try recorded_boxes(&s, "text ", "\"×\"", &closes);
        var queue_xs: usize = 0;
        for (drawn_x) |item| {
            if (item.box.y >= list.y and item.box.y <= list.y + list.height) queue_xs += 1;
        }
        try t.expectEqual(@as(usize, 1), queue_xs);
    }
}

// reference: a0301b53d:src/gui/app_queue.odin:476-535 (80% max width, 12/8 padding, 16 radius,
// dashed border on all four sides including right edge)
test "queue bubble: dashed border keeps all four sides including right edge unclipped" {
    for ([_]f32{ 1, 2 }) |density| {
        var s: Screen = undefined;
        try s.init_at(density);
        defer s.deinit();
        var buf1: [mention.CHIP_BYTES_MAX + 2]u8 = undefined;
        const tok1 = try s.app.composer.images.insert(gpa, &buf1, .{
            .source = "a.png",
            .data = PNG_1X1,
            .text = "",
            .caret = 0,
        });
        var buf2: [mention.CHIP_BYTES_MAX + 2]u8 = undefined;
        const tok2 = try s.app.composer.images.insert(gpa, &buf2, .{
            .source = "b.png",
            .data = PNG_1X1,
            .text = "",
            .caret = 0,
        });
        var body: [512]u8 = undefined;
        try s.enqueue(try std.mem.print(
            &body,
            "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa {s} {s}",
            .{ tok1, tok2 },
        ));
        const list = try bubble_box(&s, "queue_list");
        const edge = try recorded_box(&s, "border ", "tag=queue_bubble") orelse
            return error.NoBubbleBorder;
        var want: [32]u8 = undefined;
        try t.expect(std.mem.find(u8, edge.line, try std.mem.print(
            &want,
            "width={d},{d},{d},{d}",
            .{ density, density, density, density },
        )) != null);
        try t.expect(std.mem.find(u8, edge.line, try std.mem.print(
            &want,
            " dash={d},{d}",
            .{ 4 * density, 4 * density },
        )) != null);
        try t.expect(std.mem.find(u8, edge.line, "radius=pill") != null);
        try t.expect(edge.box.x >= list.x);
        try t.expect(edge.box.x + edge.box.width <= list.x + list.width + 0.5);
        try t.expect(edge.box.width <= list.width * 0.8 + 0.5);
    }
}

// reference: a0301b53d:src/gui/app_queue.odin:457-466, app_images.odin:527-563 (thumbnail image
// command drawn under the bubble with IMG_GAP above and 4*S below before the action row)
test "queue bubble: queued image draws a thumbnail image command with reference gaps" {
    for ([_]f32{ 1, 2 }) |density| {
        var s: Screen = undefined;
        try s.init_at(density);
        defer s.deinit();
        try enqueue_ready_image(&s, 160, 96, "look at {IMG}please");
        const bubble = (try recorded_box(&s, "border ", "tag=queue_bubble") orelse
            return error.NoBubbleBorder).box;
        const thumb = (try recorded_box(&s, "rectangle ", "tag=img_thumb_box") orelse
            return error.NoThumb).box;
        const img = (try recorded_box(&s, "image ", "") orelse return error.NoImage).box;
        const send = try bubble_box(&s, "queue_send");
        // Image command fills the interior of the thumbnail box.
        try t.expectEqual(thumb.x + density, img.x);
        try t.expectEqual(thumb.y + density, img.y);
        try t.expectEqual(thumb.width - 2 * density, img.width);
        try t.expectEqual(thumb.height - 2 * density, img.height);
        // Exact IMG_GAP (6 * density) between bubble bottom and thumbnail top.
        try t.expectApproxEqAbs(6 * density, thumb.y - (bubble.y + bubble.height), 0.5);
        // Action row sits below the thumbnail with 4 * density row gap (no stray hide row).
        try t.expectApproxEqAbs(4 * density, send.y - (thumb.y + thumb.height), 2 * density);
    }
}

test "queue stop: Stopping waits 5s then re-enables Stop and clears on end" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try t.expect(s.visible("Working for"));
    try s.reply(0, "\"result\":{\"seq\":2}");
    try s.reply(1, "\"result\":{\"seq\":3}");
    try s.click("stop");
    try t.expect(s.visible("Stopping…"));
    _ = try s.event(END);
    try s.frame();
    try t.expect(!s.visible("Stopping…"));

    // A second run that does not end within STOP_WAIT_MS (5 s) re-enables Stop.
    s.app.composer.set_text("again");
    try s.reply(0, "\"result\":{\"item\":\"u_2\",\"queued\":false,\"seq\":10}");
    try s.key(.enter, .{});
    _ = try s.event(
        \\{"session":"s_1","seq":11,"type":"turn.started","data":{"id":"t_2","status":"running"}}
    );
    try s.frame();
    try t.expect(s.visible("Working for"));
    try s.reply(0, "\"result\":{\"seq\":12}");
    try s.reply(1, "\"result\":{\"seq\":13}");
    try s.click("stop");
    try t.expect(s.visible("Stopping…"));
    s.view.clock_ms += 5500;
    try s.frame();
    try t.expect(!s.visible("Stopping…"));
    try t.expect(s.visible("Working for"));
    try s.reply(0, "\"result\":{\"seq\":14}");
    try s.reply(1, "\"result\":{\"seq\":15}");
    try s.click("stop");
    _ = try s.event(
        \\{"session":"s_1","seq":16,"type":"turn.completed","data":{"status":"completed"}}
    );
    try s.frame();
    try t.expect(!s.visible("Stopping…"));
    try t.expect(!s.visible("Working for"));
    try s.requests(&.{
        &.{"queue/clear"},
        &.{"turn/interrupt"},
        &.{ "turn/start", "again" },
        &.{"queue/clear"},
        &.{"turn/interrupt"},
        &.{"queue/clear"},
        &.{"turn/interrupt"},
    });
}

test "queue compacting: queues during compaction and drops duplicate composer prompt" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    _ = try s.event(END);
    _ = try s.event(
        \\{"session":"s_1","seq":10,"type":"item.started","item":"fold",
        \\"data":{"id":"fold","kind":"compaction","status":"running","data":{"summary":""}}}
    );
    try s.frame();
    try t.expect(s.visible("Compacting context"));
    try s.enqueue("second prompt");
    try t.expectEqual(1, s.app.local_queue().?.count);
    _ = try s.event(
        \\{"session":"s_1","seq":11,"type":"item.completed","item":"fold",
        \\"data":{"id":"fold","kind":"compaction","status":"completed","data":{"summary":"s"}}}
    );
    try s.reply(0, "\"result\":{\"item\":\"u_2\",\"queued\":false,\"seq\":12}");
    try s.dispatch();
    try t.expectEqual(0, s.app.local_queue().?.count);

    // A prompt accepted into the timeline while still in the composer clears the composer.
    s.app.composer.set_text("third prompt");
    _ = try s.event(
        \\{"session":"s_1","seq":13,"type":"turn.started","data":{"id":"t_2","status":"running"}}
    );
    _ = try s.event(
        \\{"session":"s_1","seq":14,"type":"item.completed","item":"u_3",
        \\"data":{"id":"u_3","kind":"user_message","status":"completed",
        \\"data":{"text":"third prompt"}}}
    );
    try s.frame();
    try t.expectEqualStrings("", s.app.composer.text());
    try s.key(.enter, .{});
    _ = try s.event(
        \\{"session":"s_1","seq":15,"type":"turn.completed","data":{"status":"completed"}}
    );
    try s.dispatch();
    try s.requests(&.{&.{ "turn/start", "s_1", "second prompt" }});
}

test "queue: delivery_order, wire_next_id, handoff shift, and focus tracking" {
    var q: queue.Queue = .{};
    defer q.deinit(gpa);

    try q.load(gpa, &.{
        .{ .id = "q_1", .text = "queued one", .mode = .queue },
        .{ .id = "s_1", .text = "steer one", .mode = .steer },
        .{ .id = "q_2", .text = "queued two", .mode = .queue },
        .{ .id = "s_2", .text = "steer two", .mode = .steer, .handoff = .offered },
    });
    // Steers first, then queued, preserving relative order within each mode.
    try t.expectEqual(@as(u32, 4), q.count);
    try t.expectEqualStrings("s_1", q.id(0));
    try t.expectEqualStrings("s_2", q.id(1));
    try t.expectEqualStrings("q_1", q.id(2));
    try t.expectEqualStrings("q_2", q.id(3));
    try t.expectEqual(queue.Handoff.waiting, q.handoffs[0]);
    try t.expectEqual(queue.Handoff.offered, q.handoffs[1]);
    // wire_next_id follows server/wire order (q_1 -> s_1 -> q_2 -> s_2 -> null), not display order.
    try t.expectEqualStrings("q_2", q.wire_next_id(0).?);
    try t.expectEqual(@as(?[]const u8, null), q.wire_next_id(1));
    try t.expectEqualStrings("s_1", q.wire_next_id(2).?);
    try t.expectEqualStrings("s_2", q.wire_next_id(3).?);
    // remove() shifts handoffs and wire_pos alongside parallel arrays.
    q.remove(0, .remote);
    try t.expectEqualStrings("s_2", q.id(0));
    try t.expectEqual(queue.Handoff.offered, q.handoffs[0]);
    try t.expectEqualStrings("q_2", q.wire_next_id(1).?);
    // Focus q_2 on move_up, then move q_2 to first queued slot -> flips to move_down.
    q.note_focus("q_2", .move_up);
    try q.load(gpa, &.{
        .{ .id = "s_1", .text = "steer one", .mode = .steer },
        .{ .id = "s_2", .text = "steer two", .mode = .steer },
        .{ .id = "q_2", .text = "queued two", .mode = .queue },
        .{ .id = "q_1", .text = "queued one", .mode = .queue },
    });
    try t.expectEqualStrings("q_2", q.focused_id_slice());
    try t.expectEqual(queue.FocusControl.move_down, q.focused_control);

    // Removing q_2 moves focus to next row (q_1).
    try q.load(gpa, &.{
        .{ .id = "s_1", .text = "steer one", .mode = .steer },
        .{ .id = "s_2", .text = "steer two", .mode = .steer },
        .{ .id = "q_1", .text = "queued one", .mode = .queue },
    });
    try t.expectEqualStrings("q_1", q.focused_id_slice());
    try t.expect(!q.take_focus_lost_to_composer());

    // Emptying queue returns focus to composer.
    try q.load(gpa, &.{});
    try t.expectEqualStrings("", q.focused_id_slice());
    try t.expect(q.take_focus_lost_to_composer());
}

test "queue: queue/update sends mode/move, handles conflict notice, and guards Alt+Up/Down focus" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    s.app.queue_update = true;
    s.client.served.insert(.@"queue/update");
    try s.app.pending.load(gpa, &.{
        .{ .id = "st_1", .text = "steer one", .mode = .steer },
        .{ .id = "q_1", .text = "queued one", .mode = .queue },
        .{ .id = "q_2", .text = "queued two", .mode = .queue },
    });
    try s.frame();

    // While composer holds focus, Alt+Up must NOT trigger a remote queue/update move.
    s.app.focus = .composer;
    try s.frame();
    const id_before_alt = s.client.next_id;
    try s.key(.up, .{ .alt = true });
    try s.dispatch();
    try t.expectEqual(id_before_alt, s.client.next_id);

    // Move q_2 up via queue/update button click -> sends queue/update move=up.
    try s.reply(0, "\"result\":{\"seq\":20,\"changed\":true}");
    try s.click_row("queue_move_up", 1);
    try s.dispatch();

    // Send now on q_1 -> sends queue/update mode=steer.
    try s.reply(0, "\"result\":{\"seq\":21,\"changed\":true}");
    try s.click_row("queue_send", 0);
    try s.dispatch();

    // Back to queue on st_1 -> sends queue/update mode=queue.
    try s.reply(0, "\"result\":{\"seq\":22,\"changed\":true}");
    try s.click("steer_back");
    try s.dispatch();

    // Conflict error from queue/update shows notice to user.
    try s.reply(
        0,
        "\"error\":{\"code\":-32009,\"message\":\"Already sent to the agent\"," ++
            "\"data\":{\"kind\":\"conflict\"}}",
    );
    try s.click_row("queue_move_up", 1);
    try s.dispatch();
    try t.expect(std.mem.find(u8, s.app.composer.notice(), "Already sent to the agent") != null);

    try s.requests(&.{
        &.{ "queue/update", "s_1", "q_2", "up" },
        &.{ "queue/update", "s_1", "q_1", "steer" },
        &.{ "queue/update", "s_1", "st_1", "queue" },
        &.{ "queue/update", "s_1", "q_2", "up" },
    });
}
test "queue: focused row keeps focus across composer draw, Alt+Up/Down moves, and focus follows" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    s.app.queue_update = true;
    s.client.served.insert(.@"queue/update");
    s.app.focus = .composer;
    try s.app.pending.load(gpa, &.{
        .{ .id = "q_1", .text = "queued one", .mode = .queue },
        .{ .id = "q_2", .text = "queued two", .mode = .queue },
    });
    try s.frame();

    // Simulate Tab focus landing on q_2's Move up button while app.focus == .composer.
    const up_id = try s.row_tag_id("queue_move_up", 1);
    s.ctx.focus = up_id;
    try s.frame();
    // Composer must NOT steal ctx.focus while a queue row control holds focus.
    try t.expectEqual(up_id, s.ctx.focus);
    try t.expect(s.app.pending.focus_seen);
    try t.expectEqualStrings("q_2", s.app.pending.focused_id_slice());

    // Pressing Alt+Up while q_2's control holds focus triggers queue/update move=up.
    try s.reply(0, "\"result\":{\"seq\":30,\"changed\":true}");
    try s.key(.up, .{ .alt = true });

    // Server replies with q_2 now first (Move up disabled) -> focus follows q_2 to Move down
    // and survives composer.draw.
    try s.app.pending.load(gpa, &.{
        .{ .id = "q_2", .text = "queued two", .mode = .queue },
        .{ .id = "q_1", .text = "queued one", .mode = .queue },
    });
    try t.expectEqualStrings("q_2", s.app.pending.focused_id_slice());
    try t.expectEqual(queue.FocusControl.move_down, s.app.pending.focused_control);
    try t.expect(s.app.pending.refocus_pending);
    try s.frame();
    try t.expect(!s.app.pending.refocus_pending);
    const moved_down_id = try s.row_tag_id("queue_move_down", 0);
    try t.expectEqual(moved_down_id, s.ctx.focus);
    try t.expectEqualStrings("q_2", s.app.pending.focused_id_slice());
    try t.expectEqual(queue.FocusControl.move_down, s.app.pending.focused_control);
    try s.requests(&.{&.{ "queue/update", "s_1", "q_2", "up" }});
}

test "queue: remote edit preserves before slot, images, Escape via late_keys, and keep_queue_edit" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    s.app.queue_update = true;
    s.client.served.insert(.@"queue/update");
    try s.app.pending.load(gpa, &.{
        .{ .id = "s_1", .text = "steer one", .mode = .steer },
        .{ .id = "q_1", .text = "queued one", .mode = .queue },
    });
    try s.frame();

    // 1. Remote Edit on s_1 withdraws via queue/cancel with an image, then Save sends before=q_1.
    try s.reply(
        0,
        "\"result\":{\"seq\":40,\"text\":\"steer one\"," ++
            "\"images\":[{\"mime_type\":\"image/png\",\"base64\":\"AAAA\",\"name\":\"a.png\"}]}",
    );
    try s.click("steer_edit");
    try t.expect(s.app.remote_edit.active);
    try t.expectEqualStrings("q_1", s.app.remote_edit.before_slice().?);
    try t.expectEqual(@as(usize, 1), s.app.remote_edit.images.items.len);
    s.app.composer.set_text("steer edited");
    try s.reply(0, "\"result\":{\"item\":\"u_edit\",\"queued\":true,\"seq\":41}");
    try s.key(.enter, .{});
    try t.expect(!s.app.remote_edit.active);
    try t.expectEqual(queue.Editor.none, s.app.composer.editing);

    // 2. Remote Edit + Escape while focus is on timeline (late_keys) must re-send original.
    try s.app.pending.load(gpa, &.{
        .{ .id = "s_2", .text = "steer two", .mode = .steer },
        .{ .id = "q_2", .text = "queued two", .mode = .queue },
    });
    try s.frame();
    try s.reply(
        0,
        "\"result\":{\"seq\":42,\"text\":\"steer two\"," ++
            "\"images\":[{\"mime_type\":\"image/png\",\"base64\":\"BBBB\",\"name\":\"b.png\"}]}",
    );
    try s.click("steer_edit");
    try t.expect(s.app.remote_edit.active);
    s.app.focus = .timeline;
    try s.reply(0, "\"result\":{\"item\":\"u_cancel\",\"queued\":true,\"seq\":43}");
    try s.key(.escape, .{});
    try t.expect(!s.app.remote_edit.active);
    try t.expectEqual(queue.Editor.none, s.app.composer.editing);
    // 3. keep_queue_edit during an active remote edit saves text into local queue without error.
    try s.app.pending.load(gpa, &.{
        .{ .id = "s_3", .text = "steer three", .mode = .steer },
    });
    try s.frame();
    try s.reply(0, "\"result\":{\"seq\":44,\"text\":\"steer three\"}");
    try s.click("steer_edit");
    try t.expect(s.app.remote_edit.active);
    s.app.composer.set_text("steer three edited");
    try s.app.keep_queue_edit();
    try t.expect(!s.app.remote_edit.active);
    try t.expectEqual(queue.Editor.none, s.app.composer.editing);
    const local_q = s.app.local_queue().?;
    try t.expectEqual(@as(u32, 1), local_q.count);
    try t.expectEqualStrings("steer three edited", local_q.text(0));
    try t.expectEqual(wire.TurnMode.steer, local_q.modes[0]);

    try s.requests(&.{
        &.{ "queue/cancel", "s_1", "s_1" },
        &.{ "turn/start", "s_1", "steer edited", "\"before\":\"q_1\"", "\"base64\":\"AAAA\"" },
        &.{ "queue/cancel", "s_1", "s_2" },
        &.{ "turn/start", "s_1", "steer two", "\"before\":\"q_2\"", "\"base64\":\"BBBB\"" },
        &.{ "queue/cancel", "s_1", "s_3" },
    });
}

test "queue: Send now and Back to queue clear refocus_pending and return typing to composer" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    s.app.queue_update = true;
    s.client.served.insert(.@"queue/update");
    s.app.focus = .composer;
    try s.app.pending.load(gpa, &.{
        .{ .id = "q_1", .text = "queued one", .mode = .queue },
    });
    try s.frame();

    // Click Send now on q_1 -> server reloads q_1 as steer.
    try s.reply(0, "\"result\":{\"seq\":50,\"changed\":true}");
    try s.click_row("queue_send", 0);
    try s.app.pending.load(gpa, &.{
        .{ .id = "q_1", .text = "queued one", .mode = .steer },
    });
    try s.frame();
    try t.expect(!s.app.pending.refocus_pending);
    try s.view.type_char('a');
    try s.frame();
    try t.expectEqualStrings("a", s.app.composer.text());

    // Click Back to queue on q_1 -> server reloads q_1 as queued.
    try s.reply(0, "\"result\":{\"seq\":51,\"changed\":true}");
    try s.click("steer_back");
    try s.app.pending.load(gpa, &.{
        .{ .id = "q_1", .text = "queued one", .mode = .queue },
    });
    try s.frame();
    try t.expect(!s.app.pending.refocus_pending);
    try s.view.type_char('b');
    try s.frame();
    try t.expectEqualStrings("ab", s.app.composer.text());

    try s.requests(&.{
        &.{ "queue/update", "s_1", "q_1", "steer" },
        &.{ "queue/update", "s_1", "q_1", "queue" },
    });
}

test "queue: pending steer header draws above dashed bubble and below timeline working row" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    s.app.queue_update = true;
    try s.app.pending.load(gpa, &.{
        .{ .id = "st_1", .text = "Use the old parser", .mode = .steer },
        .{ .id = "q_1", .text = "Follow-up queued first", .mode = .queue },
    });
    try s.frame();
    try s.frame();

    const hdr_id = s.ctx.find_tag("steer_header") orelse return error.NoSteerHeader;
    const back_id = s.ctx.find_tag("steer_back") orelse return error.NoSteerBack;
    const edit_id = s.ctx.find_tag("steer_edit") orelse return error.NoSteerEdit;
    const tag_id = s.ctx.find_tag("steer_tag") orelse return error.NoSteerTag;
    const send_id = s.ctx.find_tag("queue_send") orelse return error.NoQueueSend;
    const list_id = s.ctx.find_tag("queue_list") orelse return error.NoQueueList;
    const tl_id = s.ctx.find_tag("timeline") orelse return error.NoTimeline;

    const hdr_box = s.ctx.box_of(hdr_id).?;
    const back_box = s.ctx.box_of(back_id).?;
    const edit_box = s.ctx.box_of(edit_id).?;
    const tag_box = s.ctx.box_of(tag_id).?;
    const send_box = s.ctx.box_of(send_id).?;
    const list_box = s.ctx.box_of(list_id).?;
    const tl_box = s.ctx.box_of(tl_id).?;

    // Queue block sits below the timeline (and its Working indicator).
    try t.expect(list_box.y >= tl_box.y + tl_box.height - 1);
    // Steer header sits above queued actions: Back to queue left, Edit + Steer right.
    try t.expect(hdr_box.y < send_box.y);
    try t.expect(back_box.x < edit_box.x);
    try t.expect(edit_box.x < tag_box.x);
    try t.expect(s.ctx.find_tag("queue_remove") != null);
}

test "queue: a steer header and its bubble share both edges, for a short and a long text" {
    const texts = [_][]const u8{
        "ok",
        "Use the old parser for the tab fixtures and keep the new one for all the other files",
    };
    for (texts) |text| {
        var s: Screen = undefined;
        try s.init();
        defer s.deinit();
        s.app.queue_update = true;
        try s.app.pending.load(gpa, &.{.{ .id = "st_1", .text = text, .mode = .steer }});
        try s.frame();
        try s.frame();
        const bubble = s.ctx.box_of(s.ctx.find_tag("queue_bubble") orelse
            return error.NoBubble).?;
        const back = s.ctx.box_of(s.ctx.find_tag("steer_back") orelse return error.NoBack).?;
        const steer = s.ctx.box_of(s.ctx.find_tag("steer_tag") orelse return error.NoTag).?;
        try t.expectEqual(bubble.x, back.x);
        try t.expectEqual(bubble.x + bubble.width, steer.x + steer.width);
    }
}

test "queue: draw_with renders working row when queue is empty and respects max_pixel_height" {
    const Images = @import("../../../services/Images.zig");
    const ImagePipeline = @import("../../../services/ImagePipeline.zig");
    const ImagePreview = @import("../../../layouts/overlays/ImagePreview.zig");
    const Host = struct {
        q: queue.Queue = .{},
        images: Images = .{},
        pipeline: ImagePipeline = .{},
        preview: ImagePreview = .{},
        budget: u16 = 0,
        max_h: ?f32 = null,
        pub fn run(self: *@This(), ctx: *titan.Context) ImagePreview.DrawError!void {
            const root = try titan.elements.open(ctx).begin_and_close(
                ctx,
                titan.elements.div().flex_col().tag("queue_host").w(.{ .fixed = 520 }),
            );
            defer root.end(ctx);
            _ = try self.q.draw_with(
                ctx,
                @src(),
                "s_test",
                .local,
                self.q.count,
                self.budget,
                0,
                .none,
                &self.images,
                &self.preview,
                .{ .gpa = gpa, .pipeline = &self.pipeline, .images_folded = false },
                self.max_h,
                .{ .working = .{ .phase = "Thinking", .elapsed_s = 12 } },
            );
        }
    };
    var host: Host = .{};
    defer host.q.deinit(gpa);
    defer host.images.deinit(gpa);
    defer host.pipeline.deinit(gpa);
    var ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var view = Testing.init(gpa, .pixels(.{ .width = 640, .height = 480 }, 1));
    defer view.deinit();

    // Case 1: empty queue (budget == 0) still draws working_row with pulsing pixel dot.
    _ = try titan.renderer.run_frame(ctx, &view, &host);
    const work_id = ctx.find_tag("working_row") orelse return error.NoWorkingRow;
    const work_box = ctx.box_of(work_id).?;
    try t.expectApproxEqAbs(queue.working_row_height(ctx), work_box.height, 0.5);
    try t.expect(ctx.find_tag("working_dot") != null);
    try t.expect(std.mem.find(u8, view.recorded(), "Thinking") != null);

    // Case 2: queued items + tight max_pixel_height subtracts working_row_height from cap.
    try host.q.load(gpa, &.{
        .{ .id = "q_1", .text = "First queued follow-up message", .mode = .queue },
        .{ .id = "q_2", .text = "Second queued follow-up message", .mode = .queue },
        .{ .id = "q_3", .text = "Third queued follow-up message", .mode = .queue },
    });
    host.budget = 6;
    const limit: f32 = 120;
    host.max_h = limit;
    _ = try titan.renderer.run_frame(ctx, &view, &host);
    const host_box = ctx.box_of(ctx.find_tag("queue_host").?).?;
    try t.expect(ctx.find_tag("working_row") != null);
    try t.expect(ctx.find_tag("queue_list") != null);
    try t.expect(host_box.height <= limit + 0.5);
}
