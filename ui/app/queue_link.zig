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
    if (editor == .steer) try send(app, client, arena, q, index, .steer);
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
    const text = try app.composer.tokens.expand(arena, q.text(i));
    _ = try client.call(arena, .@"turn/start", .{
        .session = app.current().?,
        .input = .{ .text = text },
        .mode = mode,
    });
    q.remove(i, .local);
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
                .send => try send(app, client, arena, q, i, if (app.turn_running()) .steer else .queue),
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
            const reply = try client.call(arena, .@"queue/cancel", .{
                .session = session,
                .id = q.id(i),
            });
            if (dest) |local| {
                const key = local.push(body);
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
    app.composer.end_edit();
    for (0..q.count) |i| append_recovered(q, q.text(@intCast(i)));
    q.reset();
    app.composer.restore(&q.recovered);
}

pub fn clear(app: *App, client: *Client, arena: Allocator) Error!void {
    const session = app.current() orelse return;
    // The host's reply, not the last rendered list, owns the withdrawn texts. Their JSON
    // overhead exceeds the two separator bytes per entry.
    const q = try reserve_recovery(app, wire.MESSAGE_BYTES_MAX);
    const cleared = try client.call(arena, .@"queue/clear", .{ .session = session });
    for (cleared.withdrawn) |row| append_recovered(q, row.text);
    app.pending.reset();
    app.pending.floor_seq = cleared.seq;
    recover_local(app, q);
}

pub fn exited(app: *App) Error!void {
    const local = app.local_queue();
    if (app.pending.count == 0 and (local == null or local.?.count == 0)) return;
    const q = try reserve_recovery(app, app.pending.bytes.items.len + 2 * queue.ROWS_MAX);
    for (0..app.pending.count) |i| append_recovered(q, app.pending.text(@intCast(i)));
    app.pending.reset();
    recover_local(app, q);
}
