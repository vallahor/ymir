//! Row mutations. A local prompt stays in its slot until the host accepts it. A pending
//! steer stays on the host until cancellation succeeds and its destination is ready.
const std = @import("std");
const client_file = @import("ymir_client");
const wire = client_file.wire;
const app_file = @import("../../../app.zig");
const App = app_file.App;
const queue = @import("queue.zig");
const composer = @import("composer.zig");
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

pub fn enqueue(app: *App, session: []const u8) Error!void {
    try enqueue_text(app, session, app.composer.text());
    app.composer.sent();
}

pub fn enqueue_text(app: *App, session: []const u8, body: []const u8) Error!void {
    const q = try app.queues.get(app.gpa, session);
    try q.reserve_prompt(app.gpa, body);
    _ = q.push(body);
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
    const editor = app.composer.editing;
    try save_local(app);
    if (editor == .steer and app.turn_running()) {
        const q = app.local_queue() orelse return;
        const index = q.find(editor.steer) orelse return;
        try send_now(app, client, arena, app.current().?, q, index, .steer);
    }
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
) Error!void {
    if (app.pending_turn_start != null) return error.Backlog;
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
            .client_request_id = &q.hold.request,
        },
        .{ .tag = session },
    ) catch |err| {
        if (!refused(client, err)) {
            q.hold.kind = .send;
            q.hold.bytes.appendSliceAssumeCapacity(body);
            if (local_key != .none) {
                if (q.find(local_key)) |idx| q.remove(idx, .local);
            }
        }
        return err;
    };
    pts.request_id = req_id;
    app.pending_turn_start = pts;
    if (app.current()) |cur| {
        if (std.mem.eql(u8, cur, session)) {
            app.prompt_wait = true;
            if (mode == .queue and local_key == .none) {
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
    var pts = app.pending_turn_start orelse {
        client.cancel_async_id(view.id);
        return false;
    };
    if (pts.request_id != view.id) {
        client.cancel_async_id(view.id);
        return false;
    }
    app.pending_turn_start = null;
    defer pts.deinit(app.gpa);

    const session = pts.session.text();
    const is_current = if (app.current()) |cur| std.mem.eql(u8, cur, session) else false;
    if (is_current) app.prompt_wait = false;

    const slot = app.queues.slot_for(session);
    const q: ?*queue.Queue = if (slot) |s| &s.queue else null;
    const pending: ?*queue.Queue = if (is_current)
        &app.pending
    else if (slot) |s|
        &s.pending
    else
        null;
    const started = client.take_async(arena, view.id, .@"turn/start") catch |err| {
        if (is_current and pts.local_key == .none) app.timeline.remove_pending_user();
        const body = pts.raw_text.items;
        if (refused(client, err)) {
            if (is_current) app.composer.refused(&client.last_error);
            if (pts.from_composer) {
                if (is_current and app.composer.text().len == 0) {
                    if (q) |local_q| {
                        if (pts.local_key != .none) {
                            if (local_q.find(pts.local_key)) |idx| local_q.remove(idx, .local);
                        }
                    }
                    app.composer.set_text(body);
                }
            }
            return true;
        }
        if (q) |local_q| {
            local_q.hold.kind = .send;
            local_q.hold.bytes.clearRetainingCapacity();
            local_q.hold.bytes.ensureTotalCapacity(app.gpa, body.len) catch |oom| switch (oom) {
                error.OutOfMemory => {},
            };
            if (local_q.hold.bytes.capacity >= body.len) {
                local_q.hold.bytes.appendSliceAssumeCapacity(body);
            }
            if (pts.local_key != .none) {
                if (local_q.find(pts.local_key)) |idx| local_q.remove(idx, .local);
            }
        }
        return err;
    };

    if (q) |local_q| local_q.sent = null;
    const body = pts.raw_text.items;
    if (pts.mode == .queue and started.queued) {
        if (is_current and pts.local_key == .none) app.timeline.remove_pending_user();
        if (q) |local_q| {
            const idx: u32 = if (pts.local_key != .none)
                local_q.find(pts.local_key) orelse blk: {
                    try local_q.reserve_prompt(app.gpa, body);
                    const key = local_q.push_pulled(body);
                    break :blk local_q.find(key).?;
                }
            else blk: {
                try local_q.reserve_prompt(app.gpa, body);
                const key = local_q.push_pulled(body);
                break :blk local_q.find(key).?;
            };
            if (pending) |pend| {
                try take_raced_prompt(
                    app,
                    client,
                    arena,
                    session,
                    pend,
                    local_q,
                    idx,
                    started.item,
                );
            }
        }
        return true;
    }
    if (is_current and pts.mode == .queue and pts.local_key == .none) {
        app.timeline.confirm_pending_user(started.item) catch |err| {
            std.log.debug("timeline: confirm pending user failed: {t}", .{err});
            app.timeline.remove_pending_user();
        };
    }
    // The row that `mark_late` made; the host's own item shows the steer.
    if (is_current and pts.late and pts.mode == .steer and pts.local_key == .none)
        app.timeline.remove_pending_user();
    if (pts.mode == .steer and started.queued) {
        if (q) |local_q| try record_steer(app, local_q, pts.wire_text.items, body);
    }
    if (q) |local_q| {
        if (pts.local_key != .none) {
            if (local_q.find(pts.local_key)) |idx| local_q.remove(idx, .local);
        }
    }
    if (pts.from_composer) app.btw.mark_asked(session, pts.wire_text.items);
    return true;
}

/// The reply of the `turn/start` in flight is past its deadline. The prompt text stays in the
/// timeline, the session is not blocked, and the user can stop the wait.
pub fn mark_late(app: *App, arena: Allocator) void {
    const pts = &(app.pending_turn_start orelse return);
    if (pts.late) return;
    pts.late = true;
    const current = app.current() orelse return;
    if (!std.mem.eql(u8, current, pts.session.text())) return;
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
    const pts = &(app.pending_turn_start orelse return null);
    if (!pts.late) return null;
    const session = try arena.dupe(u8, pts.session.text());
    const q = try app.queues.get(app.gpa, session);
    try q.hold.bytes.ensureTotalCapacity(app.gpa, pts.raw_text.items.len);
    client.cancel_async_id(pts.request_id);
    q.needs_snapshot = true;
    q.due = false;
    freeze_pending_turn_start(app);
    const current = app.current() orelse return session;
    if (std.mem.eql(u8, current, session) and app.composer.editing == .none) {
        app.composer.restore(app.gpa, &q.hold.bytes, &q.hold.continuing);
        if (q.hold.bytes.items.len == 0) q.hold.kind = .none;
    }
    return session;
}

/// Converts an in-flight async `turn/start` into an uncertain delivery hold when the link drops.
pub fn freeze_pending_turn_start(app: *App) void {
    var pts = app.pending_turn_start orelse return;
    app.pending_turn_start = null;
    defer pts.deinit(app.gpa);
    app.prompt_wait = false;
    const session = pts.session.text();
    const is_current = if (app.current()) |cur| std.mem.eql(u8, cur, session) else false;
    if (is_current and pts.local_key == .none) app.timeline.remove_pending_user();
    if (app.queues.slot_for(session)) |slot| {
        const q = &slot.queue;
        const body = pts.raw_text.items;
        q.hold.kind = .send;
        q.hold.bytes.clearRetainingCapacity();
        q.hold.bytes.ensureTotalCapacity(app.gpa, body.len) catch |oom| switch (oom) {
            error.OutOfMemory => {},
        };
        if (q.hold.bytes.capacity >= body.len) {
            q.hold.bytes.appendSliceAssumeCapacity(body);
        }
        if (pts.local_key != .none) {
            if (q.find(pts.local_key)) |idx| q.remove(idx, .local);
        }
    }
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
    // A refusal must not start an automatic retry loop.
    q.due = false;
    if (q.needs_snapshot) return error.CheckDelivery;
    if (app.pending_turn_start != null) return;
    const body = q.text(i);
    const key = q.keys[i];
    const input = try app.composer.input_for(arena, body);
    try begin_turn_start(app, client, arena, session, q, body, input, mode, false, key);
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
    try begin_turn_start(app, client, arena, session, q, body, input, mode, true, .none);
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
    );
}

pub fn act(app: *App, client: *Client, arena: Allocator, a: queue.Action) Error!void {
    const session = app.current() orelse return;
    if (app.composer.editing != .none) return error.FinishEdit;
    switch (a.source) {
        .local => {
            const q = app.local_queue() orelse return;
            const i = q.find(a.key) orelse return;
            if (app.pending_turn_start) |*pts| {
                if (pts.local_key == a.key and std.mem.eql(u8, pts.session.text(), session)) {
                    return;
                }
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
                .back, .cancel_edit => return,
            }
        },
        .remote => {
            const q = &app.pending;
            const i = q.find(a.key) orelse return;
            if (a.kind == .send or a.kind == .start) return;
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
        if (q.count > 0 and q.due and q.hold.kind == .none and app.pending_turn_start == null) {
            try send(app, client, arena, slot.session(), &slot.pending, q, 0, .queue);
        }
        if (q.count == 0 and !q.awaiting_steer and slot.pending.count == 0) {
            if (!app.side.background.has_live(slot.session())) {
                _ = try client.unsubscribe(slot.session());
            }
            slot.watching = false;
        }
    }
}

pub fn recover_parked(gpa: Allocator, q: *queue.Queue, pending: *queue.Queue) Error!void {
    q.due = false;
    const need = q.bytes.items.len + pending.bytes.items.len + 4 * queue.ROWS_MAX;
    if (q.recovered.items.len + need > 3 * wire.MESSAGE_BYTES_MAX) return error.QueueTooLarge;
    try q.recovered.ensureUnusedCapacity(gpa, need);
    for (0..pending.count) |i| append_recovered(q, pending.text(@intCast(i)));
    for (0..q.count) |i| append_recovered(q, q.text(@intCast(i)));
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

fn append_recovered(q: *queue.Queue, body: []const u8) void {
    if (body.len == 0) return;
    if (q.recovered.items.len > 0) q.recovered.appendSliceAssumeCapacity("\n\n");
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
    for (0..q.count) |i| append_recovered(q, q.text(@intCast(i)));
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
