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
