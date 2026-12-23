//! The mail that waits for the user in a session, read for a client. Nothing is marked read:
//! only the session's own runner takes its mail, at the next turn.
const std = @import("std");
const host = @import("host.zig");
const runners = @import("runners.zig");
const subagents = @import("subagents.zig");
const paths = @import("../platform/paths.zig");
const store = @import("../store/store.zig");
const subagent_db = @import("../subagent/db.zig");
const SESSION_PREFIX = @import("../subagent/actor.zig").SESSION_PREFIX;
const ids = @import("../wire/ids.zig");
const protocol = @import("../wire/protocol.zig");
const codec = @import("../wire/codec.zig");
const rfc3339_ms = @import("../session/session.zig").rfc3339_ms;

pub const RECIPIENT_BYTES_MAX = SESSION_PREFIX.len + ids.SESSION_ID_BYTES_MAX;
/// The messages of one reply; `count` tells how many wait.
const ITEMS_MAX: u32 = 50;
/// The text of one reply: well below the frame limit, also when each byte is escaped.
const TEXT_BYTES_MAX: usize = 512 * 1024;
const ReadError = store.OpenError || subagent_db.Error || paths.Error || error{OutOfMemory};

/// The address of a session's mail. A listed id is at most SESSION_ID_BYTES_MAX long.
pub fn recipient_of(buffer: *[RECIPIENT_BYTES_MAX]u8, session: []const u8) []const u8 {
    std.debug.assert(session.len <= ids.SESSION_ID_BYTES_MAX);
    return std.mem.print(buffer, SESSION_PREFIX ++ "{s}", .{session}) catch unreachable;
}

/// inbox/list: the text of the held messages, oldest first. A live runner that holds nothing
/// gives its unread mail to the session itself, so nothing waits for the user.
pub fn serve(h: *host.Host, ref: host.Ref, id: []const u8, session: []const u8) void {
    if (!host.valid_session_id(session)) {
        return host.reply_error(h, ref, id, .invalid_params, "session: expected a session id");
    }
    const index = subagents.project_of_session(h, session) orelse
        return host.reply_error(h, ref, id, .not_found, "no such session");
    const arena = h.arena.allocator();
    const held = runners.held_mail_of(h, session) orelse 1;
    const result: protocol.InboxResult = if (held == 0)
        .{}
    else
        read(arena, h.projects.items[index].root, session) catch |err| {
            std.log.warn("host: the held mail of {s} was not read: {t}", .{ session, err });
            return host.reply_error(h, ref, id, .internal, "the held mail was not read");
        };
    var out: std.Io.Writer.Allocating = .init(arena);
    codec.encode(&out.writer, result) catch
        return host.reply_error(h, ref, id, .internal, "the held mail was not encoded");
    host.reply_raw(h, ref, id, .result, out.written());
}

/// The held mail that the listing clients know, by session; a session with none has no entry.
/// One entry for each session of the project with unread mail.
pub const Counts = std.StringHashMapUnmanaged(u32);

pub fn clear(gpa: std.mem.Allocator, counts: *Counts) void {
    var keys = counts.keyIterator();
    while (keys.next()) |key| gpa.free(key.*);
    counts.deinit(gpa);
    counts.* = .empty;
}

/// The held mail of `session` in project `index`, as last told; null: the project is not open.
pub fn count_of(h: *host.Host, index: ?u32, session: []const u8) ?u32 {
    const project = &h.subagents[index orelse return null];
    if (!project.open) return null;
    return project.held.get(session) orelse 0;
}

/// The mail rows of project `index` can have changed: `refresh`, when a client listed its sessions.
pub fn watch(h: *host.Host, index: u32) void {
    for (h.clients) |*entry| {
        if (entry.live and entry.listed.isSet(index)) break;
    } else return;
    var arena: std.heap.ArenaAllocator = .init(h.gpa);
    defer arena.deinit();
    refresh(h, arena.allocator(), index);
}

/// Counts the held mail of each session of project `index` and tells the changes. Mail in a
/// session with no runner wakes nobody, so no runner tells it.
pub fn refresh(h: *host.Host, arena: std.mem.Allocator, index: u32) void {
    const project = &h.subagents[index];
    if (!project.open) return;
    recount(h, arena, index, project) catch |err|
        std.log.warn("host: the held mail of a project was not counted: {t}", .{err});
}

fn recount(
    h: *host.Host,
    arena: std.mem.Allocator,
    index: u32,
    project: *subagents.Project,
) subagent_db.Error!void {
    const rows = try subagent_db.mail_unread_counts(project.db, arena, SESSION_PREFIX);
    var unread: std.StringHashMapUnmanaged(u32) = .empty;
    for (rows) |row| {
        const session = row.recipient[SESSION_PREFIX.len..];
        if (host.valid_session_id(session)) try unread.put(arena, session, row.count);
    }
    // `set` changes the table that this loop reads: copy the names first.
    var known = project.held.keyIterator();
    while (known.next()) |key| {
        if (!unread.contains(key.*)) try unread.put(arena, try arena.dupe(u8, key.*), 0);
    }
    var sessions = unread.iterator();
    while (sessions.next()) |entry| {
        const session = entry.key_ptr.*;
        const told = project.held.get(session) orelse 0;
        const count = held_now(h, session, entry.value_ptr.*, told);
        if (count == told) continue;
        try set(h.gpa, &project.held, session, count);
        tell(h, index, session, count, .listed_or_subscribed);
    }
}

/// With no runner all unread mail waits for the user. A runner tells what it holds; before that,
/// new mail can go to its next model call, so the told count can only go down.
fn held_now(h: *host.Host, session: []const u8, unread: u32, told: u32) u32 {
    const slot = runners.runner_of(h, session) orelse return unread;
    return h.runners[slot].held_mail orelse @min(told, unread);
}

fn set(
    gpa: std.mem.Allocator,
    counts: *Counts,
    session: []const u8,
    count: u32,
) error{OutOfMemory}!void {
    if (count == 0) {
        if (counts.fetchRemove(session)) |old| gpa.free(old.key);
        return;
    }
    if (counts.getPtr(session)) |value| {
        value.* = count;
        return;
    }
    const key = try gpa.dupe(u8, session);
    errdefer gpa.free(key);
    try counts.put(gpa, key, count);
}

/// The runner of `session` told its count to the subscribers: the other listing clients get it too.
pub fn runner_told(h: *host.Host, index: u32, session: []const u8, count: u32) void {
    const project = &h.subagents[index];
    if (project.open) set(h.gpa, &project.held, session, count) catch |err|
        std.log.warn("host: the held mail of {s} was not kept: {t}", .{ session, err });
    tell(h, index, session, count, .listed_only);
}

/// Sends an inbox.updated with no seq: it is not stored, and the next list gives the same count.
fn tell(
    h: *host.Host,
    index: u32,
    session: []const u8,
    count: u32,
    reach: enum { listed_or_subscribed, listed_only },
) void {
    var out: std.Io.Writer.Allocating = .init(h.gpa);
    defer out.deinit();
    write_event(h, &out.writer, session, count) catch |err| {
        std.log.warn("host: the held mail of {s} was not told: {t}", .{ session, err });
        return;
    };
    for (h.clients, 0..) |*entry, i| {
        if (!entry.live) continue;
        const slot: u32 = @intCast(i);
        const subscribed = host.find_sub(h, slot, session) != null;
        const reached = switch (reach) {
            .listed_or_subscribed => subscribed or entry.listed.isSet(index),
            .listed_only => !subscribed and entry.listed.isSet(index),
        };
        if (reached) _ = host.queue_event(h, slot, session, out.written(), null);
    }
}

fn write_event(
    h: *host.Host,
    w: *std.Io.Writer,
    session: []const u8,
    count: u32,
) std.Io.Writer.Error!void {
    try w.writeAll(host.EVENT_PREFIX ++ "{\"session\":");
    try host.quote(w, session);
    try w.writeAll(",\"type\":\"inbox.updated\",\"at\":");
    try host.write_at(h, w);
    try w.print(",\"data\":{{\"count\":{d}}}}}}}", .{count});
}

fn read(
    arena: std.mem.Allocator,
    root: []const u8,
    session: []const u8,
) ReadError!protocol.InboxResult {
    const path = try paths.project_file(arena, .native, root, .project_db);
    var refusal: store.Refusal = .{};
    var db = try store.open(
        .project,
        try arena.dupeSentinel(u8, path, 0),
        .read_only,
        &refusal,
    );
    defer db.close();
    var buffer: [RECIPIENT_BYTES_MAX]u8 = undefined;
    const recipient = recipient_of(&buffer, session);
    const heads = try subagent_db.mail_unread_heads(db, arena, recipient, ITEMS_MAX);
    var items: std.ArrayList(protocol.MailEntry) = try .initCapacity(arena, heads.len);
    var bytes: usize = 0;
    for (heads) |*mail| {
        bytes += mail.text.len;
        if (bytes > TEXT_BYTES_MAX) break;
        items.appendAssumeCapacity(.{
            .id = try arena.print("{d}", .{mail.id}),
            .from = mail.sender,
            .text = mail.text,
            .at = rfc3339_ms(try arena.create([24]u8), mail.at),
        });
    }
    return .{ .count = try subagent_db.mail_unread(db, recipient), .items = items.items };
}
