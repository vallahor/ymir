//! Row mutations. A local prompt stays in its slot until the host accepts it. A pending
//! steer stays on the host until cancellation succeeds and its destination is ready.
const std = @import("std");
const client_file = @import("ymir_client");
const wire = client_file.wire;
const App = @import("app.zig").App;
const queue = @import("queue.zig");
const composer = @import("composer.zig");
const Client = client_file.Client;
const Allocator = std.mem.Allocator;
pub const Error = client_file.client.Error || queue.Error || error{ DraftTooLarge, FinishEdit };

pub fn enqueue(app: *App, session: []const u8) Error!void {
    const q = try app.queues.get(app.gpa, session);
    const body = app.composer.text();
    try q.reserve_prompt(app.gpa, body);
    _ = q.push(body);
    app.composer.sent(true);
}

pub fn save(app: *App, client: *Client, arena: Allocator) Error!void {
    const editor = app.composer.editing;
    const key = switch (editor) {
        .none => return,
        .queue, .steer => |key| key,
    };
    const q = app.local_queue() orelse return;
    const index = q.find(key) orelse return;
    try q.replace(app.gpa, index, app.composer.text());
    app.composer.end_edit();
    if (editor == .steer and app.turn_running()) try send(app, client, arena, q, index, .steer);
}

fn send(
    app: *App,
    client: *Client,
    arena: Allocator,
    q: *queue.Queue,
    i: u32,
    mode: wire.TurnMode,
) Error!void {
    // A refusal must not start an automatic retry loop.
    q.due = false;
    const body = q.text(i);
    const text = try app.composer.tokens.expand(arena, body);
    try q.hold.begin(client.io, app.gpa, body.len);
    const started = client.call(arena, .@"turn/start", .{
        .session = app.current().?,
        .input = .{ .text = text },
        .mode = mode,
        .client_request_id = &q.hold.request,
    }) catch |err| {
        if (err != error.Remote) {
            q.hold.kind = .send;
            q.hold.bytes.appendSliceAssumeCapacity(body);
            q.remove(i, .local);
        }
        return err;
    };
    if (mode == .queue and started.queued) {
        // The host became busy after our last event. Do not leave a second local copy.
        try take_raced_prompt(app, client, arena, q, i, started.item);
        return;
    }
    q.remove(i, .local);
}

fn take_raced_prompt(
    app: *App,
    client: *Client,
    arena: Allocator,
    q: *queue.Queue,
    i: u32,
    item: []const u8,
) Error!void {
    const body = q.text(i);
    try q.hold.begin(client.io, app.gpa, body.len);
    const reply = client.call(arena, .@"queue/cancel", .{
        .session = app.current().?,
        .id = item,
        .client_request_id = &q.hold.request,
    }) catch |err| {
        q.hold.kind = .cancel;
        q.hold.bytes.appendSliceAssumeCapacity(body);
        q.remove(i, .local);
        return err;
    };
    app.pending.floor_seq = reply.seq;
}

pub fn submit(app: *App, client: *Client, arena: Allocator, mode: wire.TurnMode) Error!void {
    const q = try app.queues.get(app.gpa, app.current().?);
    const body = app.composer.text();
    const text = try app.composer.send_text(arena);
    // If an ordinary submit races another client's turn, a cancellation ACK returns it here.
    if (mode == .queue) try q.reserve_prompt(app.gpa, body);
    try q.hold.begin(client.io, app.gpa, body.len);
    const started = client.call(arena, .@"turn/start", .{
        .session = app.current().?,
        .input = .{ .text = text },
        .mode = mode,
        .client_request_id = &q.hold.request,
    }) catch |err| {
        if (err == error.Remote) return app.composer.refused(&client.last_error);
        q.hold.kind = .send;
        q.hold.bytes.appendSliceAssumeCapacity(body);
        app.composer.sent(false);
        return err;
    };
    if (mode == .queue and started.queued) {
        _ = q.push(body);
        app.composer.sent(true);
        try take_raced_prompt(app, client, arena, q, q.count - 1, started.item);
    } else app.composer.sent(started.queued);
}

pub fn act(app: *App, client: *Client, arena: Allocator, a: queue.Action) Error!void {
    const session = app.current() orelse return;
    if (app.composer.editing != .none) return error.FinishEdit;
    switch (a.source) {
        .local => {
            const q = app.local_queue() orelse return;
            const i = q.find(a.key) orelse return;
            switch (a.kind) {
                .remove => q.remove(i, .local),
                .send => {
                    const mode: wire.TurnMode = if (app.turn_running()) .steer else .queue;
                    try send(app, client, arena, q, i, mode);
                },
                .edit => {
                    try prepare_edit(app, q.text(i));
                    app.composer.begin_edit(.{ .queue = a.key }, q.text(i));
                    app.focus = .composer;
                    q.all = true;
                },
                .back => return,
            }
        },
        .remote => {
            const q = &app.pending;
            const i = q.find(a.key) orelse return;
            if (a.kind == .send) return;
            const body = q.text(i);
            // No fallible work between cancellation and keeping the withdrawn text.
            const dest = if (a.kind != .remove) blk: {
                if (q.modes[i] != .steer) return;
                if (a.kind == .edit) try prepare_edit(app, body);
                const local = try app.queues.get(app.gpa, session);
                try local.reserve_prompt(app.gpa, body);
                break :blk local;
            } else null;
            const held = try app.queues.get(app.gpa, session);
            try held.hold.begin(client.io, app.gpa, body.len);
            const reply = client.call(arena, .@"queue/cancel", .{
                .session = session,
                .id = q.id(i),
                .client_request_id = &held.hold.request,
            }) catch |err| {
                if (err != error.Remote) {
                    held.hold.kind = .cancel;
                    held.hold.bytes.appendSliceAssumeCapacity(body);
                    q.remove(i, .remote);
                }
                return err;
            };
            if (dest) |local| {
                const key = local.push_first(body);
                if (a.kind == .edit) {
                    app.composer.begin_edit(.{ .steer = key }, body);
                    app.focus = .composer;
                }
            }
            q.floor_seq = reply.seq;
            q.remove(i, .remote);
        },
    }
}

fn prepare_edit(app: *App, body: []const u8) Error!void {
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
    app.composer.restore(&q.recovered, &q.continuation);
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
        if (err != error.Remote) {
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
    app.pending.reset();
    app.pending.floor_seq = cleared.seq;
    recover_local(app, q);
}

pub fn exited(app: *App) Error!void {
    try app.keep_queue_edit();
    const local = app.local_queue();
    if (app.pending.count == 0 and (local == null or local.?.count == 0)) return;
    const q = try reserve_recovery(app, app.pending.bytes.items.len + 2 * queue.ROWS_MAX);
    for (0..app.pending.count) |i| append_recovered(q, app.pending.text(@intCast(i)));
    app.pending.reset();
    recover_local(app, q);
}
