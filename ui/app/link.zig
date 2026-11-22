//! What the app asks of the server, through the wire client: the session list, a new session,
//! the open session's subscription and its events into the timeline, a prompt and an
//! interrupt. A client's loop calls `perform` after each frame and `apply` for each message it
//! reads.

const std = @import("std");
const ymir_client = @import("ymir_client");
const app_file = @import("app.zig");

const wire = ymir_client.wire;
const Allocator = std.mem.Allocator;
const Client = ymir_client.Client;
const App = app_file.App;
const Change = ymir_client.timeline.Change;

/// The sessions one `project/sessions` call asks for.
pub const SESSIONS_PAGE: i64 = 200;

pub const Error = ymir_client.client.Error || ymir_client.timeline.Error || app_file.SessionsError ||
    error{NoSnapshot};

comptime {
    std.debug.assert(SESSIONS_PAGE <= app_file.SESSIONS_MAX);
}

/// The first page of the project's sessions, newest first.
pub fn load_sessions(app: *App, client: *Client, arena: Allocator, project: []const u8) Error!void {
    const listed = try client.call(arena, .@"project/sessions", .{ .project = project, .limit = SESSIONS_PAGE });
    try app.set_sessions(listed.sessions);
}

/// Subscribes to `id` with a full snapshot and shows it; the session open before is left.
pub fn open(app: *App, client: *Client, arena: Allocator, id: []const u8) Error!void {
    var before_bytes: [app_file.SESSION_ID_BYTES_MAX]u8 = undefined;
    var before_len: usize = 0;
    if (app.current()) |before| {
        before_len = before.len;
        @memcpy(before_bytes[0..before_len], before);
    }
    const subscribed = try client.subscribe(arena, .{ .session = id, .snapshot = .full });
    const snapshot = subscribed.snapshot orelse return error.NoSnapshot;
    try app.timeline.load(arena, snapshot);
    try app.set_current(id);
    app.set_status(id, snapshot.session.status);
    const before = before_bytes[0..before_len];
    if (before.len > 0 and !std.mem.eql(u8, before, id)) try client.unsubscribe(arena, before);
}

/// Does what the last frame asked: open a session of the list, or make one and open it.
pub fn perform(app: *App, client: *Client, arena: Allocator, project: []const u8) Error!void {
    switch (app.take_intent()) {
        .none => {},
        .open => |index| {
            if (index >= app.session_count()) return;
            const id = try arena.dupe(u8, app.session_id(index));
            try open(app, client, arena, id);
        },
        .create => try create(app, client, arena, project),
        .submit => try submit(app, client, arena, project),
        .interrupt => try interrupt(app, client, arena),
    }
}

fn create(app: *App, client: *Client, arena: Allocator, project: []const u8) Error!void {
    const created = try client.call(arena, .@"session/create", .{ .project = project });
    try load_sessions(app, client, arena, project);
    try open(app, client, arena, created.session.id);
}

/// `turn/start` with the composer's text; while a turn runs the server queues it. With no open
/// session one is made first. A refusal keeps the text and shows the reason.
fn submit(app: *App, client: *Client, arena: Allocator, project: []const u8) Error!void {
    const typed = app.composer.text();
    if (std.mem.trim(u8, typed, " \t\r\n").len == 0) return;
    const text = try arena.dupe(u8, typed);
    if (app.current() == null) try create(app, client, arena, project);
    const session = try arena.dupe(u8, app.current().?);
    const params: wire.Params(.@"turn/start") = .{ .session = session, .input = .{ .text = text } };
    const started = client.call(arena, .@"turn/start", params) catch |err| switch (err) {
        error.Remote => return app.composer.refused(&client.last_error),
        else => |other| return other,
    };
    try app.composer.sent(app.gpa, started.queued);
}

/// `turn/interrupt` of the open session; a refusal (no turn runs) shows its reason.
fn interrupt(app: *App, client: *Client, arena: Allocator) Error!void {
    const session = try arena.dupe(u8, app.current() orelse return);
    _ = client.call(arena, .@"turn/interrupt", .{ .session = session }) catch |err| switch (err) {
        error.Remote => return app.composer.refused(&client.last_error),
        else => |other| return other,
    };
}

/// An event of the open session goes into its timeline; its status goes to the list. On
/// `resync` the caller calls `open` again for a new snapshot.
pub fn apply(app: *App, scratch: Allocator, message: ymir_client.Message) Error!Change {
    const event = switch (message) {
        .event => |event| event,
        .request, .unknown => return .ignored,
    };
    const id = app.current() orelse return .ignored;
    if (!std.mem.eql(u8, event.session, id)) return .ignored;
    const change = try app.timeline.apply(scratch, event);
    if (change == .applied) app.set_status(id, app.timeline.session_status);
    return change;
}
