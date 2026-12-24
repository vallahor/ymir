//! Row mutations. A local prompt stays in its slot until the host accepts it. A pending
//! steer stays on the host until cancellation succeeds and its destination is ready.
const std = @import("std");
const client_file = @import("ymir_client");
const wire = client_file.wire;
const app_file = @import("../../../app.zig");
const App = app_file.App;
const queue = @import("queue.zig");
const composer = @import("composer.zig");
const sidebar = @import("../../../layouts/sidebar/sidebar.zig");
const Client = client_file.Client;
const Allocator = std.mem.Allocator;
pub const Error = client_file.client.Error || queue.Error ||
    @import("../../../services/Images.zig").PayloadError || error{ DraftTooLarge, FinishEdit };

/// The host can report an internal error after a runner committed the request and died.
/// Only a known precondition or admission failure proves that no mutation occurred.
fn refused(client: *const Client, err: client_file.client.Error) bool {
    if (err != error.Remote) return false;
    return switch (client.last_error.kind orelse return false) {
        .parse,
        .invalid_request,
        .method_not_found,
        .invalid_params,
        .overloaded,
        .not_initialized,
        .forbidden,
        .unsupported,
        .not_found,
        .unauthorized,
        => true,
        .internal, .cursor_gone, .conflict, .setting_scope => false,
    };
}

/// True when a `turn/start` that could not begin left nothing to check: no byte went to the
/// host, or the host proved that it did nothing.
fn not_taken(client: *const Client, err: client_file.client.Error) bool {
    return switch (err) {
        error.Backlog, error.LineTooLong, error.NotConnected, error.OutOfMemory => true,
        else => refused(client, err),
    };
}

fn is_open(app: *const App, session: []const u8) bool {
    return std.mem.eql(u8, app.current() orelse return false, session);
}

/// Puts a prompt that did not go back where the user types: after the draft when its session is
/// open, else in the recovery of its session, which goes to the draft when that session opens.
fn give_back(
    app: *App,
    q: *queue.Queue,
    session: []const u8,
    body: []const u8,
) Allocator.Error!void {
    try q.recovered.ensureUnusedCapacity(app.gpa, RECOVERED_GAP.len + body.len);
    append_recovered(q, body);
    if (is_open(app, session) and app.composer.editing == .none)
        app.composer.restore(app.gpa, &q.recovered, &q.continuation);
}

/// Keeps the text of an action that failed before it became a prompt: in the draft of the open
/// session, or in the start draft. An uncertain send already has its text in the hold.
pub fn keep_text(app: *App, body: []const u8) void {
    if (body.len == 0) return;
    if (app.current()) |session| {
        if (app.queues.get(app.gpa, session)) |q| {
            if (q.hold.kind == .send and std.mem.eql(u8, q.hold.bytes.items, body)) return;
            return give_back(app, q, session, body) catch |err|
                std.log.err("link: no memory to keep a prompt: {t}", .{err});
        } else |err| std.log.debug("link: a kept prompt has no queue: {t}", .{err});
    }
    app.direct_prompt.appendSlice(app.gpa, body) catch |err|
        return std.log.err("link: no memory to keep a prompt: {t}", .{err});
    var more = false;
    app.composer.restore(app.gpa, &app.direct_prompt, &more);
}

/// The draft gets the text of a prompt that failed. The next prompt from the draft takes the
/// place of that prompt, before the rows that waited behind it, also when the user changed it.
pub fn enqueue(app: *App, session: []const u8, mode: wire.TurnMode) Error!void {
    const q = try app.queues.get(app.gpa, session);
    const body = app.composer.text();
    try q.reserve_prompt(app.gpa, body);
    const first = q.paused == .draft and q.hold.kind == .none;
    const key = if (first) q.push_first(body) else q.push(body);
    q.modes[q.find(key).?] = mode;
    if (first) q.paused = .none else resume_rows(q);
    follow_sent(app, session);
    app.composer.sent();
}

/// Ends a pause, but not while the text of the failed prompt is outside the rows: that prompt
/// goes first.
fn resume_rows(q: *queue.Queue) void {
    if (q.hold.kind == .send) {
        q.pause(.draft);
    } else if (q.paused != .draft) q.paused = .none;
}

/// A steer keeps its mode in the row: it waits there for the prompt in flight.
pub fn enqueue_text(
    app: *App,
    session: []const u8,
    body: []const u8,
    mode: wire.TurnMode,
) Error!void {
    const q = try app.queues.get(app.gpa, session);
    try q.reserve_prompt(app.gpa, body);
    _ = q.push(body);
    q.modes[q.count - 1] = mode;
    resume_rows(q);
    follow_sent(app, session);
}

/// The view goes to the end when the user sends a prompt to the open session. Only the send
/// moves it: a queue that comes with a switch or from the host leaves the place of the user.
pub fn follow_sent(app: *App, session: []const u8) void {
    const current = app.current() orelse return;
    if (!std.mem.eql(u8, current, session)) return;
    app.view.cursor = null;
    app.view.follow_requested = true;
}

pub fn save(app: *App, client: *Client, arena: Allocator) Error!void {
    if (app.remote_edit.active) {
        const session = app.current() orelse return;
        const q = try app.queues.get(app.gpa, session);
        if (q.needs_snapshot) return error.CheckDelivery;
        const body = try arena.dupe(u8, app.composer.text());
        var input = try app.composer.input_for(arena, body);
        input.images = try app.remote_edit.merge_images(arena, input.images);
        const mode = app.remote_edit.mode;
        const before_opt: ?[]const u8 = if (app.remote_edit.before_slice()) |b|
            try arena.dupe(u8, b)
        else
            null;
        if (mode == .queue) try q.reserve_prompt(app.gpa, body);
        try begin_turn_start(
            app,
            client,
            arena,
            session,
            q,
            body,
            input,
            mode,
            true,
            .none,
            before_opt,
        );
        app.remote_edit.clear(app.gpa);
        app.composer.end_edit();
        follow_sent(app, session);
        return;
    }
    const editor = app.composer.editing;
    try save_local(app);
    const running = app.turn_running();
    const key = switch (editor) {
        .none => return,
        .queue, .steer => |key| key,
    };
    const q = app.local_queue() orelse return;
    const index = q.find(key) orelse return;
    // The mode stays in the row when another prompt is in flight: the row goes after it.
    if (editor == .steer and running) q.modes[index] = .steer;
    if (q.modes[index] != .steer) return;
    const mode: wire.TurnMode = if (running) .steer else .queue;
    const session = app.current().?;
    try send(app, client, arena, session, &app.pending, q, index, mode);
    follow_sent(app, session);
}

pub fn save_local(app: *App) Error!void {
    const editor = app.composer.editing;
    const key = switch (editor) {
        .none => return,
        .queue, .steer => |key| key,
    };
    const q = app.local_queue() orelse return;
    const index = q.find(key) orelse return;
    try q.replace(app.gpa, index, app.composer.text());
    app.composer.end_edit();
}

/// The hash of the id of the last prompt of the open session, and if a prompt after the row
/// `since` begins with `text` (the host can add the content of a mention). Zero: not open, or
/// no prompt.
fn last_prompt(app: *const App, session: []const u8, since: u64, text: []const u8) struct {
    row: u64 = 0,
    shown: bool = false,
} {
    const open = app.current() orelse return .{};
    if (!std.mem.eql(u8, open, session)) return .{};
    var last: u64 = 0;
    var left = app.timeline.row_count();
    while (left > 0) {
        left -= 1;
        const row = app.timeline.row(left);
        if (row.kind != .user_message or row.automatic) continue;
        const id = std.hash.Wyhash.hash(0, row.id);
        if (last == 0) last = id;
        if (id == since) break;
        if (std.mem.startsWith(u8, row.body, text)) return .{ .row = last, .shown = true };
    }
    return .{ .row = last };
}

/// Gives a prompt that the user sends again the request id of its first send, unless the
/// history shows that first prompt: then the user wants a second one.
fn keep_request(app: *const App, q: *queue.Queue, session: []const u8, input: wire.Input) void {
    var hasher: std.hash.Wyhash = .init(0);
    hasher.update(input.text);
    for (input.images orelse &.{}) |image| {
        hasher.update("\n");
        hasher.update(image.base64);
    }
    const prompt = hasher.final();
    const since = if (q.sent) |sent| sent.row else 0;
    const last = last_prompt(app, session, since, input.text);
    if (q.sent) |sent| if (sent.prompt == prompt and !last.shown) {
        q.hold.request = sent.request;
        return;
    };
    q.sent = .{ .request = q.hold.request, .prompt = prompt, .row = last.row };
}

fn begin_turn_start(
    app: *App,
    client: *Client,
    arena: Allocator,
    session: []const u8,
    q: *queue.Queue,
    body: []const u8,
    input: wire.Input,
    mode: wire.TurnMode,
    from_composer: bool,
    local_key: queue.Key,
    before: ?[]const u8,
) Error!void {
    if (app.turn_start_blocked(session)) return error.Backlog;
    const slot = app.queues.slot_for(session) orelse return error.InvalidQueue;
    try q.hold.begin(client.io, app.gpa, body.len);
    keep_request(app, q, session, input);

    var pts: app_file.PendingTurnStart = .{
        .session = .of(session),
        .mode = mode,
        .from_composer = from_composer,
        .local_key = local_key,
    };
    errdefer pts.deinit(app.gpa);
    try pts.wire_text.appendSlice(app.gpa, input.text);
    try pts.raw_text.appendSlice(app.gpa, body);

    const req_id = client.begin_async(
        .turn_start,
        .@"turn/start",
        .{
            .session = session,
            .input = input,
            .mode = mode,
            .before = before,
            .client_request_id = &q.hold.request,
        },
        .{ .tag = session },
    ) catch |err| {
        if (!not_taken(client, err)) {
            q.hold.kind = .send;
            q.hold.bytes.appendSliceAssumeCapacity(body);
            if (local_key != .none) {
                if (q.find(local_key)) |idx| q.remove(idx, .local);
            }
            q.pause(.draft);
        }
        return err;
    };
    pts.request_id = req_id;
    slot.turn_start = pts;
    // A send from the draft answers the pause, and a row does when the failed prompt is still a
    // row. While its text is in the draft, Send now sends one row and the others wait.
    if (from_composer or (local_key != .none and q.paused != .draft)) q.paused = .none;
    q.due = false;
    if (app.current()) |cur| {
        if (std.mem.eql(u8, cur, session)) {
            app.prompt_wait = true;
            if (mode == .queue and local_key == .none and !app.turn_running()) {
                app.timeline.set_pending_user(
                    arena,
                    input.text,
                    input.images orelse &.{},
                ) catch |err| {
                    std.log.debug("timeline: pending user skipped: {t}", .{err});
                };
            }
        }
    }
    if (local_key == .none) follow_sent(app, session);
}

pub fn finish_turn_start(
    app: *App,
    client: *Client,
    arena: Allocator,
    view: client_file.client.AsyncSlotView,
) Error!bool {
    const slot = app.queues.turn_start_slot(view.id) orelse {
        client.cancel_async_id(view.id);
        return false;
    };
    var pts = slot.turn_start.?;
    slot.turn_start = null;
    defer pts.deinit(app.gpa);

    const session = pts.session.text();
    const is_current = is_open(app, session);
    if (is_current) app.prompt_wait = false;

    const q = &slot.queue;
    const pending = if (is_current) &app.pending else &slot.pending;
    const started = client.take_async(arena, view.id, .@"turn/start") catch |err| {
        if (is_current and pts.local_key == .none) app.timeline.remove_pending_user();
        if (refused(client, err)) {
            // The rows behind this prompt wait for the user: they must not go before it.
            // The text of a queued row is still in its row.
            const in_row = pts.local_key != .none and q.find(pts.local_key) != null;
            q.pause(if (in_row) .row else .draft);
            if (!in_row) {
                give_back(app, q, session, pts.raw_text.items) catch |oom| switch (oom) {
                    error.OutOfMemory => hold_prompt(app, q, &pts),
                };
            }
            if (is_current) {
                app.composer.set_notice(
                    .failure,
                    "The server refused the prompt. Your text is kept. Reason: {s}",
                    .{client.last_error.message()},
                );
            } else tell_left(app, session, .refused);
            return true;
        }
        hold_prompt(app, q, &pts);
        if (is_current) return err;
        std.log.warn("link: turn/start is not confirmed ({s}): {t}", .{ session, err });
        tell_left(app, session, .unconfirmed);
        if (err == error.Closed or err == error.NotConnected) return err;
        return true;
    };

    q.sent = null;
    const body = pts.raw_text.items;
    if (pts.mode == .queue and started.queued) {
        if (is_current and pts.local_key == .none) app.timeline.remove_pending_user();
        if (!app.queue_update) {
            const row = if (pts.local_key != .none) q.find(pts.local_key) else null;
            const idx: u32 = row orelse blk: {
                try q.reserve_prompt(app.gpa, body);
                break :blk q.find(q.push_pulled(body)).?;
            };
            try take_raced_prompt(app, client, arena, session, pending, q, idx, started.item);
            return true;
        }
    }
    if (is_current and pts.mode == .queue and pts.local_key == .none and !started.queued) {
        app.timeline.confirm_pending_user(started.item) catch |err| {
            std.log.debug("timeline: confirm pending user failed: {t}", .{err});
            app.timeline.remove_pending_user();
        };
    }
    // The row that `mark_late` made; the host's own item shows the steer.
    if (is_current and pts.late and pts.mode == .steer and pts.local_key == .none)
        app.timeline.remove_pending_user();
    if (pts.mode == .steer and started.queued) {
        try record_steer(app, q, pts.wire_text.items, body);
    }
    if (pts.local_key != .none) {
        if (q.find(pts.local_key)) |idx| q.remove(idx, .local);
    }
    if (q.count > 0 and q.paused == .none and q.modes[0] == .steer) q.due = true;
    if (pts.from_composer) app.btw.mark_asked(session, pts.wire_text.items);
    return true;
}

/// Moves the text of a prompt whose delivery is uncertain to the hold of its session. A hold
/// that already has the text of another action keeps it, first.
fn hold_prompt(app: *App, q: *queue.Queue, pts: *app_file.PendingTurnStart) void {
    if (q.hold.kind == .none) {
        q.hold.bytes.clearRetainingCapacity();
        std.mem.swap(std.ArrayList(u8), &q.hold.bytes, &pts.raw_text);
        q.hold.continuing = false;
        q.hold.kind = .send;
    } else {
        const body = pts.raw_text.items;
        if (q.hold.bytes.ensureUnusedCapacity(app.gpa, RECOVERED_GAP.len + body.len)) {
            if (q.hold.bytes.items.len > 0) q.hold.bytes.appendSliceAssumeCapacity(RECOVERED_GAP);
            q.hold.bytes.appendSliceAssumeCapacity(body);
        } else |err| std.log.err("link: no memory to keep a prompt: {t}", .{err});
    }
    if (pts.local_key != .none) {
        if (q.find(pts.local_key)) |idx| q.remove(idx, .local);
    }
    q.pause(.draft);
}

const Left = enum { refused, unconfirmed };

/// Tells the user about a prompt of a session that is not open. Its text is in that session.
fn tell_left(app: *App, session: []const u8, left: Left) void {
    var title_buf: [sidebar.TEXT_BYTES_MAX]u8 = undefined;
    const title = if (app.find_session(session)) |index|
        sidebar.row_title(app, index, &title_buf)
    else
        "New session";
    var buf: [NOTICE_BYTES_MAX]u8 = undefined;
    const text = switch (left) {
        .refused => std.mem.print(
            &buf,
            "The server did not take a prompt in \"{s}\". Open that session: its text is there.",
            .{title},
        ) catch "The server did not take a prompt in another session. Its text is in that session.",
        .unconfirmed => std.mem.print(
            &buf,
            "The server did not confirm a prompt in \"{s}\". " ++
                "Open that session and check before you send it again.",
            .{title},
        ) catch ("The server did not confirm a prompt in another session. " ++
            "Open that session and check before you send it again."),
    };
    app.toasts.push_error(text, app.toasts.live_ms orelse 0);
}

const NOTICE_BYTES_MAX = 512;

/// The session that opens shows its own prompt in flight, and no prompt that ended meanwhile.
pub fn show_turn_start(app: *App, arena: Allocator) void {
    app.timeline.remove_pending_user();
    const session = app.current() orelse return;
    const slot = app.queues.slot_for(session) orelse return;
    const pts = &(slot.turn_start orelse return);
    app.prompt_wait = !pts.late;
    if (pts.local_key != .none or (pts.mode == .steer and !pts.late)) return;
    const since = if (slot.queue.sent) |sent| sent.row else 0;
    // The host can have the prompt while its reply is late.
    if (last_prompt(app, session, since, pts.wire_text.items).shown) return;
    app.timeline.set_pending_user(arena, pts.wire_text.items, &.{}) catch |err| {
        std.log.debug("timeline: pending user skipped: {t}", .{err});
    };
}

/// The reply of the `turn/start` `id` is past its deadline. The prompt text stays in the
/// timeline, the session is not blocked, and the user can stop the wait.
pub fn mark_late(app: *App, arena: Allocator, id: i64) void {
    const slot = app.queues.turn_start_slot(id) orelse return;
    const pts = &slot.turn_start.?;
    if (pts.late) return;
    pts.late = true;
    if (!is_open(app, pts.session.text())) return;
    app.prompt_wait = false;
    // A steer has no row before the host accepts it.
    if (pts.mode != .steer or pts.local_key != .none) return;
    app.timeline.set_pending_user(arena, pts.wire_text.items, &.{}) catch |err| {
        std.log.debug("timeline: late steer has no row: {t}", .{err});
    };
}

/// Stops the wait for a late `turn/start` on the user's order. The host can still accept the
/// prompt: the text goes to the hold, and the session sends nothing before a new snapshot
/// shows its history. Gives the session of the prompt, null when no late prompt waits.
pub fn leave_late_prompt(app: *App, client: *Client, arena: Allocator) Error!?[]const u8 {
    const slot = app.queues.late_slot(app.current()) orelse return null;
    const pts = &slot.turn_start.?;
    const session = try arena.dupe(u8, pts.session.text());
    const q = &slot.queue;
    client.cancel_async_id(pts.request_id);
    q.needs_snapshot = true;
    q.due = false;
    freeze_turn_start(app, slot);
    const current = app.current() orelse return session;
    if (std.mem.eql(u8, current, session) and app.composer.editing == .none) {
        app.composer.restore(app.gpa, &q.hold.bytes, &q.hold.continuing);
        if (q.hold.bytes.items.len == 0) q.hold.kind = .none;
    }
    return session;
}

/// Converts each in-flight `turn/start` into an uncertain delivery hold when the link drops.
pub fn freeze_turn_starts(app: *App) void {
    for (app.queues.slots.items) |*slot| {
        const pts = &(slot.turn_start orelse continue);
        const session = pts.session;
        freeze_turn_start(app, slot);
        if (!is_open(app, session.text())) tell_left(app, session.text(), .unconfirmed);
    }
}

fn freeze_turn_start(app: *App, slot: *queue.Sessions.Slot) void {
    var pts = slot.turn_start orelse return;
    slot.turn_start = null;
    defer pts.deinit(app.gpa);
    if (is_open(app, pts.session.text())) {
        app.prompt_wait = false;
        if (pts.local_key == .none) app.timeline.remove_pending_user();
    }
    hold_prompt(app, &slot.queue, &pts);
}

fn send(
    app: *App,
    client: *Client,
    arena: Allocator,
    session: []const u8,
    pending: *queue.Queue,
    q: *queue.Queue,
    i: u32,
    mode: wire.TurnMode,
) Error!void {
    _ = pending;
    // The row stays due: it goes when the prompt in flight ends.
    if (!q.needs_snapshot and app.turn_start_blocked(session)) return;
    // A refusal must not start an automatic retry loop.
    q.due = false;
    if (q.needs_snapshot) return error.CheckDelivery;
    // A steer row goes with no order of the user while the turn runs: only the pause stops it.
    const steer = q.modes[i] == .steer;
    errdefer if (steer) q.pause(.row);
    const body = q.text(i);
    const key = q.keys[i];
    const input = try app.composer.input_for(arena, body);
    try begin_turn_start(app, client, arena, session, q, body, input, mode, false, key, null);
}

/// Sends a queued row on the order of the user: the view goes to the end if the row went.
fn send_now(
    app: *App,
    client: *Client,
    arena: Allocator,
    session: []const u8,
    q: *queue.Queue,
    i: u32,
    mode: wire.TurnMode,
) Error!void {
    const before = client.next_id;
    try send(app, client, arena, session, &app.pending, q, i, mode);
    if (client.next_id != before) follow_sent(app, session);
}

/// Mark a queued steer as awaiting host delivery and retain its image chips for withdrawal.
pub fn record_steer(
    app: *App,
    q: *queue.Queue,
    wire_text: []const u8,
    body: []const u8,
) Allocator.Error!void {
    q.awaiting_steer = true;
    if (app.composer.images.has_chip(body)) {
        _ = app.composer.take_chips_for(body);
        try q.steer_accepted(app.gpa, wire_text, body, app.composer.take_sent());
    }
}

fn take_raced_prompt(
    app: *App,
    client: *Client,
    arena: Allocator,
    session: []const u8,
    pending: *queue.Queue,
    q: *queue.Queue,
    i: u32,
    item: []const u8,
) Error!void {
    const body = q.text(i);
    try q.hold.begin(client.io, app.gpa, body.len);
    const reply = client.call(arena, .@"queue/cancel", .{
        .session = session,
        .id = item,
        .client_request_id = &q.hold.request,
    }) catch |err| {
        q.hold.kind = .cancel;
        q.hold.bytes.appendSliceAssumeCapacity(body);
        q.remove(i, .local);
        q.pause(.draft);
        return err;
    };
    pending.floor_seq = reply.seq;
}

pub fn submit(app: *App, client: *Client, arena: Allocator, mode: wire.TurnMode) Error!void {
    const session = app.current().?;
    const q = try app.queues.get(app.gpa, session);
    if (q.needs_snapshot) return error.CheckDelivery;
    const body = app.composer.text();
    const input = try app.composer.input_for(arena, body);
    // Reserve space in the local queue so a race cancellation can recover the prompt without
    // losing text, while showing the in-flight send as a normal user bubble (not queued).
    if (mode == .queue) try q.reserve_prompt(app.gpa, body);
    try begin_turn_start(app, client, arena, session, q, body, input, mode, true, .none, null);
    app.composer.sent();
}

/// Submit a standalone prompt text without modifying the composer draft.
pub fn submit_direct(
    app: *App,
    client: *Client,
    arena: Allocator,
    body: []const u8,
    mode: wire.TurnMode,
) Error!void {
    const session = app.current().?;
    const q = try app.queues.get(app.gpa, session);
    if (q.needs_snapshot) return error.CheckDelivery;
    if (mode == .queue) try q.reserve_prompt(app.gpa, body);
    try begin_turn_start(
        app,
        client,
        arena,
        session,
        q,
        body,
        .{ .text = body },
        mode,
        false,
        .none,
        null,
    );
}

pub fn act(app: *App, client: *Client, arena: Allocator, a: queue.Action) Error!void {
    const session = app.current() orelse return;
    if (a.source == .remote and a.kind == .cancel_edit and app.remote_edit.active) {
        const q = try app.queues.get(app.gpa, session);
        if (q.needs_snapshot) return error.CheckDelivery;
        const body = try arena.dupe(u8, app.remote_edit.original.items);
        var input = try app.composer.input_for(arena, body);
        input.images = try app.remote_edit.merge_images(arena, input.images);
        const mode = app.remote_edit.mode;
        const before_opt: ?[]const u8 = if (app.remote_edit.before_slice()) |b|
            try arena.dupe(u8, b)
        else
            null;
        if (mode == .queue) try q.reserve_prompt(app.gpa, body);
        try begin_turn_start(
            app,
            client,
            arena,
            session,
            q,
            body,
            input,
            mode,
            true,
            .none,
            before_opt,
        );
        app.remote_edit.clear(app.gpa);
        app.composer.end_edit();
        return;
    }
    if (app.composer.editing != .none) return error.FinishEdit;
    switch (a.source) {
        .local => {
            const q = app.local_queue() orelse return;
            const i = q.find(a.key) orelse return;
            if (app.queues.slot_for(session)) |slot| {
                if (slot.in_flight_row() == a.key) return;
            }
            switch (a.kind) {
                .remove => q.remove(i, .local),
                .send, .start => {
                    const mode: wire.TurnMode = if (app.turn_running()) .steer else .queue;
                    if (a.kind == .send) {
                        try send_now(app, client, arena, session, q, i, mode);
                    } else try send(app, client, arena, session, &app.pending, q, i, mode);
                },
                .edit => try edit_local(app, q, i),
                .back => q.modes[i] = .queue,
                .cancel_edit, .move_up, .move_down => return,
            }
        },
        .remote => {
            const q = &app.pending;
            const i = q.find(a.key) orelse return;
            if (app.queue_update) {
                switch (a.kind) {
                    .send => {
                        const reply = try client.call(arena, .@"queue/update", .{
                            .session = session,
                            .id = q.id(i),
                            .mode = .steer,
                        });
                        q.floor_seq = @max(q.floor_seq, reply.seq);
                        return;
                    },
                    .back => {
                        const reply = try client.call(arena, .@"queue/update", .{
                            .session = session,
                            .id = q.id(i),
                            .mode = .queue,
                        });
                        q.floor_seq = @max(q.floor_seq, reply.seq);
                        return;
                    },
                    .move_up, .move_down => {
                        const reply = try client.call(arena, .@"queue/update", .{
                            .session = session,
                            .id = q.id(i),
                            .move = if (a.kind == .move_up) .up else .down,
                        });
                        q.floor_seq = @max(q.floor_seq, reply.seq);
                        return;
                    },
                    .edit => {
                        const body = q.text(i);
                        const held = try app.queues.get(app.gpa, session);
                        const raw_len = held.steered_raw_len(body) orelse body.len;
                        if (raw_len > composer.TEXT_BYTES_MAX) return error.DraftTooLarge;
                        try app.composer.stash.ensureTotalCapacity(
                            app.gpa,
                            composer.TEXT_BYTES_MAX,
                        );
                        const before_id: []const u8 = q.wire_next_id(i) orelse "";
                        const mode = q.modes[i];
                        try app.remote_edit.reserve(
                            app.gpa,
                            before_id.len,
                            @max(body.len, raw_len),
                        );
                        try held.hold.begin(client.io, app.gpa, body.len);
                        const reply = client.call(arena, .@"queue/cancel", .{
                            .session = session,
                            .id = q.id(i),
                            .client_request_id = &held.hold.request,
                        }) catch |err| {
                            if (!refused(client, err)) {
                                held.hold.kind = .cancel;
                                held.hold.bytes.appendSliceAssumeCapacity(body);
                                q.remove(i, .remote);
                            }
                            return err;
                        };
                        const restored_opt = held.take_steered_raw(
                            arena,
                            body,
                            &app.composer.images,
                        ) catch null;
                        const restored = restored_opt orelse body;
                        app.remote_edit.begin_reserved(mode, before_id, restored);
                        if (restored_opt == null and reply.images.len > 0) {
                            app.remote_edit.set_images(app.gpa, reply.images) catch |err| {
                                std.log.debug("queue: remote edit images skipped: {t}", .{err});
                            };
                        }
                        const editor: queue.Editor = if (mode == .steer)
                            .{ .steer = .none }
                        else
                            .{ .queue = .none };
                        app.composer.begin_edit(app.gpa, editor, restored);
                        q.clear_focus();
                        app.focus = .composer;
                        q.floor_seq = reply.seq;
                        q.remove(i, .remote);
                        return;
                    },
                    .start, .cancel_edit => return,
                    .remove => {},
                }
            }
            if (a.kind == .send or a.kind == .start or a.kind == .move_up or
                a.kind == .move_down or a.kind == .cancel_edit) return;
            const body = q.text(i);
            const held = try app.queues.get(app.gpa, session);
            const raw_len = held.steered_raw_len(body) orelse body.len;
            // No fallible work between cancellation and keeping the withdrawn text.
            const dest = if (a.kind != .remove) blk: {
                if (q.modes[i] != .steer) return;
                if (a.kind == .edit) {
                    if (raw_len > composer.TEXT_BYTES_MAX) return error.DraftTooLarge;
                    try app.composer.stash.ensureTotalCapacity(app.gpa, composer.TEXT_BYTES_MAX);
                }
                try held.reserve_prompt(app.gpa, if (raw_len > body.len)
                    try arena.alloc(u8, raw_len)
                else
                    body);
                break :blk held;
            } else null;
            try held.hold.begin(client.io, app.gpa, body.len);
            const reply = client.call(arena, .@"queue/cancel", .{
                .session = session,
                .id = q.id(i),
                .client_request_id = &held.hold.request,
            }) catch |err| {
                if (!refused(client, err)) {
                    held.hold.kind = .cancel;
                    held.hold.bytes.appendSliceAssumeCapacity(body);
                    q.remove(i, .remote);
                }
                return err;
            };
            if (dest) |local| {
                const restored = (local.take_steered_raw(
                    arena,
                    body,
                    &app.composer.images,
                ) catch null) orelse body;
                const key = local.push_pulled(restored);
                if (a.kind == .edit) {
                    app.composer.begin_edit(app.gpa, .{ .steer = key }, restored);
                    app.focus = .composer;
                }
            }
            q.floor_seq = reply.seq;
            q.remove(i, .remote);
        },
    }
}

/// Service the retained subscriptions, never using the newly opened session as destination.
/// Only one prompt advances per completion. Refusal leaves it in place without retry.
pub fn advance_parked(app: *App, client: *Client, arena: Allocator) Error!void {
    for (app.queues.slots.items) |*slot| {
        if (!slot.watching or slot.queue.needs_snapshot) continue;
        const q = &slot.queue;
        const running = if (app.find_session(slot.session())) |i| app.turn_runs(i) else false;
        if (q.next_send(running)) |i| if (!app.turn_start_blocked(slot.session())) {
            const mode: wire.TurnMode = if (running) .steer else .queue;
            try send(app, client, arena, slot.session(), &slot.pending, q, i, mode);
        };
        if (q.count == 0 and !q.awaiting_steer and slot.pending.count == 0 and
            slot.turn_start == null)
        {
            if (!app.side.background.has_live(slot.session())) {
                _ = try client.unsubscribe(slot.session());
            }
            slot.watching = false;
        }
    }
}

pub fn recover_parked(gpa: Allocator, slot: *queue.Sessions.Slot) Error!void {
    const q = &slot.queue;
    const pending = &slot.pending;
    q.due = false;
    const need = q.bytes.items.len + pending.bytes.items.len + 4 * queue.ROWS_MAX;
    if (q.recovered.items.len + need > 3 * wire.MESSAGE_BYTES_MAX) return error.QueueTooLarge;
    try q.recovered.ensureUnusedCapacity(gpa, need);
    for (0..pending.count) |i| append_recovered(q, pending.text(@intCast(i)));
    append_rows(q, slot.in_flight_row());
    pending.reset();
    q.reset();
}

pub fn edit_local(app: *App, q: *queue.Queue, index: u32) Error!void {
    if (app.composer.editing != .none) return error.FinishEdit;
    const body = q.text(index);
    try prepare_edit(app, body);
    app.composer.begin_edit(app.gpa, .{ .queue = q.keys[index] }, body);
    app.focus = .composer;
    q.all = true;
}

pub fn prepare_edit(app: *App, body: []const u8) Error!void {
    if (body.len > composer.TEXT_BYTES_MAX) return error.DraftTooLarge;
    try app.composer.stash.ensureTotalCapacity(app.gpa, composer.TEXT_BYTES_MAX);
}

/// The row `in_flight` stays with its request: the draft would send it a second time.
fn append_rows(q: *queue.Queue, in_flight: queue.Key) void {
    for (0..q.count) |i| {
        if (q.keys[i] != in_flight) append_recovered(q, q.text(@intCast(i)));
    }
}

const RECOVERED_GAP = "\n\n";

fn append_recovered(q: *queue.Queue, body: []const u8) void {
    if (body.len == 0) return;
    if (q.recovered.items.len > 0) q.recovered.appendSliceAssumeCapacity(RECOVERED_GAP);
    q.recovered.appendSliceAssumeCapacity(body);
}

fn reserve_recovery(app: *App, remote_bytes: usize) Error!*queue.Queue {
    const q = try app.queues.get(app.gpa, app.current().?);
    const need = q.bytes.items.len + 2 * queue.ROWS_MAX + remote_bytes;
    if (q.recovered.items.len + need > 3 * wire.MESSAGE_BYTES_MAX) return error.QueueTooLarge;
    try q.recovered.ensureUnusedCapacity(app.gpa, need);
    return q;
}

fn recover_local(app: *App, q: *queue.Queue) void {
    const slot = app.queues.slot_for(app.current() orelse "");
    append_rows(q, if (slot) |own| own.in_flight_row() else .none);
    q.reset();
    app.composer.restore(app.gpa, &q.recovered, &q.continuation);
}

pub fn clear(app: *App, client: *Client, arena: Allocator) Error!void {
    const session = app.current() orelse return;
    // The host's reply, not the last rendered list, owns the withdrawn texts. Their JSON
    // overhead exceeds the two separator bytes per entry.
    try app.keep_queue_edit();
    const q = try reserve_recovery(app, wire.MESSAGE_BYTES_MAX);
    try q.hold.begin(client.io, app.gpa, app.pending.bytes.items.len + 2 * queue.ROWS_MAX);
    const cleared = client.call(arena, .@"queue/clear", .{
        .session = session,
        .client_request_id = &q.hold.request,
    }) catch |err| {
        if (!refused(client, err)) {
            q.hold.kind = .clear;
            for (0..app.pending.count) |i| {
                if (i != 0) q.hold.bytes.appendSliceAssumeCapacity("\n\n");
                q.hold.bytes.appendSliceAssumeCapacity(app.pending.text(@intCast(i)));
            }
            app.pending.reset();
        }
        return err;
    };
    for (cleared.withdrawn) |row| append_recovered(q, row.text);
    restore_steered_recovered(app, q);
    q.steered_clear();
    app.pending.reset();
    app.pending.floor_seq = cleared.seq;
    recover_local(app, q);
}

pub fn exited(app: *App) Error!void {
    try app.keep_queue_edit();
    const local = app.local_queue();
    if (local) |q| q.awaiting_steer = false;
    if (app.pending.count == 0 and (local == null or local.?.count == 0)) return;
    const q = try reserve_recovery(app, app.pending.bytes.items.len + 2 * queue.ROWS_MAX);
    for (0..app.pending.count) |i| append_recovered(q, app.pending.text(@intCast(i)));
    restore_steered_recovered(app, q);
    q.steered_clear();
    app.pending.reset();
    recover_local(app, q);
}

fn restore_steered_recovered(app: *App, q: *queue.Queue) void {
    if (q.steered_count == 0 or q.recovered.items.len == 0) return;
    const rewritten = q.restore_steered(
        app.gpa,
        &app.composer.images,
        q.recovered.items,
    ) catch return;
    defer app.gpa.free(rewritten);
    q.recovered.clearRetainingCapacity();
    q.recovered.appendSlice(app.gpa, rewritten) catch return;
}
