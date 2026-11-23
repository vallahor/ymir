//! A host-managed login (the ChatGPT tokens, the Claude Code login), as the agent's request
//! loop uses it: `prepare` before each request gives the credential to send and renews one that
//! ends soon; `renew` after a refused request gives a new one. The agent renews once a request
//! and sends the same body again; the transport only retries.

const Login = @This();

const transport = @import("../providers/transport.zig");
const adapter = @import("../providers/adapter.zig");
const protocol = @import("../wire/protocol.zig");

context: *anyopaque,
/// Before the request: the credential to send. `buffer` (`adapter.CREDENTIAL_BYTES_MAX` bytes)
/// holds a new secret to the end of the request.
prepare_fn: *const fn (
    context: *anyopaque,
    link: transport.Link,
    current: adapter.Credential,
    buffer: []u8,
    note: Note,
) Prepared,
/// After a refused request: a new credential in `buffer`, or null when the renewal failed.
renew_fn: *const fn (
    context: *anyopaque,
    link: transport.Link,
    rejected: adapter.Credential,
    buffer: []u8,
    note: Note,
) ?adapter.Credential,

pub const Prepared = struct {
    credential: adapter.Credential,
    /// The login has no credential: the request fails with this text and sends nothing.
    failure: ?[]const u8 = null,
    /// The login asked for a new credential: the request gets no second renewal.
    renewed: bool = false,
};

/// The level of a note, as the client shows it.
pub const Level = protocol.NoticeLevel;

/// Where a login's notes for the user go, each at the reference's level: info for a renewal
/// that starts, error for one that fails. The text lives during the call only.
pub const Note = struct {
    context: ?*anyopaque = null,
    note_fn: *const fn (context: ?*anyopaque, level: Level, text: []const u8) void = drop,

    /// Drops the notes (tests).
    pub const none: Note = .{};

    pub fn send(note: Note, level: Level, text: []const u8) void {
        note.note_fn(note.context, level, text);
    }

    fn drop(_: ?*anyopaque, _: Level, _: []const u8) void {}
};

pub fn prepare(
    login: Login,
    link: transport.Link,
    current: adapter.Credential,
    buffer: []u8,
    note: Note,
) Prepared {
    return login.prepare_fn(login.context, link, current, buffer, note);
}

pub fn renew(
    login: Login,
    link: transport.Link,
    rejected: adapter.Credential,
    buffer: []u8,
    note: Note,
) ?adapter.Credential {
    return login.renew_fn(login.context, link, rejected, buffer, note);
}
