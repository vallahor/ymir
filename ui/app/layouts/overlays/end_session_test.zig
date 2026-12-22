//! The End session confirmation through whole frames.

const std = @import("std");
const titan = @import("titan");
const builtin = @import("builtin");
const ymir_client = @import("ymir_client");
const EndSession = @import("EndSession.zig");
const link = @import("../../services/link.zig");
const App = @import("../../app.zig").App;
const Intent = @import("../../app.zig").Intent;
const FakeHost = @import("../../services/link_test.zig").FakeHost;
const Client = ymir_client.Client;

const Context = titan.Context;
const gpa = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;

const Screen = struct {
    end: EndSession = .{},
    taken: ?EndSession.Taken = null,

    pub fn run(screen: *Screen, ctx: *Context) titan.context.Error!void {
        try screen.end.draw(ctx, "The title");
        if (screen.end.take()) |taken| screen.taken = taken;
    }
};

const Probe = struct {
    ctx: *Context,
    ui: titan.testing.Testing,
    screen: Screen = .{},

    fn init() !Probe {
        const frame: titan.metrics.Metrics = .pixels(.{ .width = 900, .height = 600 }, 1);
        return .{ .ctx = try .create(gpa, .{}), .ui = .init(gpa, frame) };
    }

    fn deinit(probe: *Probe) void {
        probe.ui.deinit();
        probe.ctx.destroy(gpa);
    }

    fn settle(probe: *Probe) !void {
        _ = try probe.ui.settle(probe.ctx, &probe.screen);
    }

    fn shows(probe: *Probe, text: []const u8) bool {
        return std.mem.find(u8, probe.ui.recorded(), text) != null;
    }

    /// The drawn texts in order, one space between them: a wrapped label reads whole.
    fn reads(probe: *Probe, text: []const u8) !bool {
        var joined: std.ArrayList(u8) = .empty;
        defer joined.deinit(gpa);
        var lines = std.mem.splitScalar(u8, probe.ui.recorded(), '\n');
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, "text ")) continue;
            const start = std.mem.findScalar(u8, line, '"') orelse continue;
            const end = std.mem.findScalarLast(u8, line, '"') orelse continue;
            if (end <= start) continue;
            const piece = std.mem.trim(u8, line[start + 1 .. end], " ");
            if (joined.items.len > 0) try joined.append(gpa, ' ');
            try joined.appendSlice(gpa, piece);
        }
        return std.mem.find(u8, joined.items, text) != null;
    }
};

// reference: src/gui/app_end_session.odin:183
test "end session: the dialog shows the title, the name, why it is busy and the note" {
    var probe: Probe = try .init();
    defer probe.deinit();
    try expect(probe.screen.end.ask("s_1", EndSession.why_text(.turn), false));
    try probe.settle();
    try expect(probe.shows("\"End this session?\""));
    try expect(probe.shows("\"The title\""));
    try expect(!probe.shows("\"s_1\""));
    try expect(probe.shows("\"It is busy: a turn runs.\""));
    try expect(try probe.reads("Its running turn stops, its open questions are cancelled and " ++
        "its agent ends. Its history stays."));
    try expect(probe.shows("\"Cancel\""));
    try expect(probe.shows("\"End session\""));
}

// reference: src/gui/app_end_session.odin:183
test "end session: the Trash variant names the Trash" {
    var probe: Probe = try .init();
    defer probe.deinit();
    try expect(probe.screen.end.ask("s_1", "a turn runs", true));
    try probe.settle();
    try expect(probe.shows("\"Move this session to the Trash?\""));
    try expect(probe.shows("\"Move to Trash\""));
}

// reference: src/gui/app_end_session.odin:223
test "end session: Enter is Cancel, the default" {
    var probe: Probe = try .init();
    defer probe.deinit();
    try expect(probe.screen.end.ask("s_1", "a turn runs", false));
    try probe.settle();
    try probe.ui.press_key(.enter, .{});
    try probe.settle();
    try expect(!probe.screen.end.open);
    try equal(null, probe.screen.taken);
}

// reference: src/gui/app_end_session.odin:175
test "end session: Escape closes without an end" {
    var probe: Probe = try .init();
    defer probe.deinit();
    try expect(probe.screen.end.ask("s_1", "a turn runs", false));
    try probe.settle();
    try probe.ui.press_key(.escape, .{});
    try probe.settle();
    try expect(!probe.screen.end.open);
    try equal(null, probe.screen.taken);
}

// reference: src/gui/app_end_session.odin:224
test "end session: End session takes the session and closes the dialog" {
    var probe: Probe = try .init();
    defer probe.deinit();
    try expect(probe.screen.end.ask("s_1", "a turn runs", true));
    try probe.settle();
    try probe.ui.click_tag(probe.ctx, "end_session_end");
    try probe.settle();
    try expect(!probe.screen.end.open);
    const taken = probe.screen.taken orelse return error.NotTaken;
    try std.testing.expectEqualStrings("s_1", taken.session());
    try expect(taken.trash);
}

// reference: src/gui/app_end_session.odin:198
test "end session: the close button closes without an end" {
    var probe: Probe = try .init();
    defer probe.deinit();
    try expect(probe.screen.end.ask("s_1", "a turn runs", false));
    try probe.settle();
    try probe.ui.click_tag(probe.ctx, "end_session_close");
    try probe.settle();
    try expect(!probe.screen.end.open);
    try equal(null, probe.screen.taken);
}

// reference: src/gui/app_end_session.odin:44
test "end session: why an open session is busy" {
    try std.testing.expectEqualStrings("it waits for an answer", EndSession.why_text(
        EndSession.why_open(.{ .waiting = true, .running = true }),
    ));
    try std.testing.expectEqualStrings("a turn runs", EndSession.why_text(
        EndSession.why_open(.{ .waiting = false, .running = true }),
    ));
    try std.testing.expectEqualStrings("it is open in this window", EndSession.why_text(
        EndSession.why_open(.{ .waiting = false, .running = false }),
    ));
}
// reference: src/gui/app_end_session.odin:85
test "end session: the host's busy reason asks first, and the forced end says Session ended" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var host: FakeHost = try .init(io);
    defer host.deinit(io);
    var client: Client = try .init(gpa, io, .{ .name = "end-test", .timeout_ms = 10_000 });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try client.connect(host.path());
    var peer = try host.server.accept(io);
    defer peer.close(io);
    // The host's conflict text (server/src/host/runners.zig Busy.text), then the forced end.
    const replies = "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32000," ++
        "\"message\":\"a turn runs in the session\",\"data\":{\"kind\":\"conflict\"}}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"closed\":true,\"ended\":true}}\n";
    var writer = peer.writer(io, &.{});
    try writer.interface.writeAll(replies);

    var app: App = .init(gpa);
    defer app.deinit();
    try app.append_sessions(&.{.{ .id = "s_2", .status = .running }}, 0);
    app.request_end(0);
    try link.perform(&app, &client, arena, .{ .id = "p_1" });
    try expect(app.end_session.open);

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .cells(100, 30));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try expect(std.mem.find(u8, t.recorded(), "a turn runs in the session.") != null);
    try t.click_tag(ctx, "end_session_end");
    _ = try t.settle(ctx, &app);
    try expect(!app.end_session.open);
    try link.perform(&app, &client, arena, .{ .id = "p_1" });
    const shown = app.toasts.items();
    try equal(1, shown.len);
    try std.testing.expectEqualStrings("Session ended", shown[0].text());
    try equal(.info, shown[0].kind);

    var buffer: [512]u8 = undefined;
    var reader = peer.reader(io, &buffer);
    const first = (try reader.interface.takeDelimiter('\n')) orelse return error.NoRequest;
    try expect(std.mem.find(u8, first, "\"method\":\"session/close\"") != null);
    try expect(std.mem.find(u8, first, "\"session\":\"s_2\"") != null);
    try expect(std.mem.find(u8, first, "\"force\"") == null);
    const second = (try reader.interface.takeDelimiter('\n')) orelse return error.NoRequest;
    try expect(std.mem.find(u8, second, "\"session\":\"s_2\"") != null);
    try expect(std.mem.find(u8, second, "\"force\":true") != null);
}
fn open_row_menu(app: *App, ctx: *Context, t: *titan.testing.Testing, tag: []const u8) !void {
    const position = try titan.testing.Testing.center_of(ctx, tag);
    try t.push(.{ .mouse = .{ .button = .right, .action = .press, .position = position } });
    _ = try t.settle(ctx, app);
}

const row_sessions = [_]ymir_client.wire.SessionSummary{
    .{ .id = "s_open", .title = "Open here", .status = .idle },
    .{ .id = "s_busy", .title = "Busy elsewhere", .status = .running },
    .{ .id = "s_idle", .title = "Idle elsewhere", .status = .idle },
};

// reference: src/gui/app_ctxmenu.odin:203
test "end session: the row menu offers End session for the open and the running session" {
    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 1000, .height = 600 }, 1));
    defer t.deinit();
    try app.set_sessions(&row_sessions);
    try app.set_current("s_open");
    _ = try t.settle(ctx, &app);

    try open_row_menu(&app, ctx, &t, "session_2");
    try expect(ctx.find_tag("session_copy_id") != null);
    try equal(null, ctx.find_tag("session_end"));
    try t.press_key(.escape, .{});
    _ = try t.settle(ctx, &app);

    try open_row_menu(&app, ctx, &t, "session_1");
    try t.click_tag(ctx, "session_end");
    _ = try t.settle(ctx, &app);
    try equal(Intent{ .end_request = 1 }, app.take_intent());
    try expect(!app.end_session.open);

    try open_row_menu(&app, ctx, &t, "session_0");
    try t.click_tag(ctx, "session_end");
    _ = try t.settle(ctx, &app);
    try equal(Intent.none, app.take_intent());
    try expect(app.end_session.open);
    try expect(std.mem.find(u8, t.recorded(), "it is open in this window.") != null);
}
