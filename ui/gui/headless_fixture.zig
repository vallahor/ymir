//! The fixture of a headless script (`--fixture FILE`): the host's state the script starts from,
//! as the wire lines a host sends, one message per line. A builder writes the file
//! (`tools/gate/headless_fixture.zig`). Each line is an event or a server request of the shared
//! schema, decoded with the client's decoder; the runner keeps it for its session, which the
//! sidebar lists and whose timeline replays the lines when it opens. A reply, a message this
//! client does not know and a line of no session are errors at load: no line is dropped.

const std = @import("std");
const ymir_client = @import("ymir_client");

const Allocator = std.mem.Allocator;
const Message = ymir_client.Message;

/// The largest fixture file.
pub const FILE_BYTES_MAX = 64 << 20;
/// The most lines of one fixture file.
pub const LINES_MAX = 1_000_000;

pub const Error = error{ OutOfMemory, BadMessage, Reply, UnknownMessage, NoSession };

/// One line of a fixture: the session it is for and its message.
pub const Line = struct {
    session: []const u8,
    message: Message,
};

/// Decodes one line. On `error.UnknownMessage`, `unknown` gets the method or the event type.
pub fn decode_line(arena: Allocator, line: []const u8, unknown: *[]const u8) Error!Line {
    const decoded = try ymir_client.client.decode_message(arena, line);
    const message = decoded orelse return error.Reply;
    const session = switch (message) {
        .event => |event| event.session,
        .request => |request| request.request.session,
        .unknown => |name| {
            unknown.* = name;
            return error.UnknownMessage;
        },
    };
    if (session.len == 0) return error.NoSession;
    return .{ .session = session, .message = message };
}

test "headless fixture: an event and a server request are lines of their session" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var unknown: []const u8 = "";
    const event = try decode_line(arena,
        \\{"jsonrpc":"2.0","method":"event","params":{"seq":1,"session":"aaa","type":"session.updated","at":"2026-01-01T10:00:00.001Z","data":{"title":"alpha one"}}}
    , &unknown);
    try std.testing.expectEqualStrings("aaa", event.session);
    try std.testing.expectEqual(.@"session.updated", event.message.event.type);
    const request = try decode_line(arena,
        \\{"jsonrpc":"2.0","id":"h_7","method":"request/approval","params":{"request":"r1","session":"bbb","kind":"command","reason":"rm","available_decisions":["once","deny"]}}
    , &unknown);
    try std.testing.expectEqualStrings("bbb", request.session);
    try std.testing.expectEqual(.@"request/approval", request.message.request.method);
}

test "headless fixture: a reply, an unknown message and a line of no session are errors" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var unknown: []const u8 = "";
    try std.testing.expectError(error.Reply, decode_line(arena,
        \\{"jsonrpc":"2.0","id":3,"result":{"sessions":[]}}
    , &unknown));
    // A fixture-only event type is not in the shared schema.
    try std.testing.expectError(error.UnknownMessage, decode_line(arena,
        \\{"jsonrpc":"2.0","method":"event","params":{"session":"aaa","type":"x-fixture/project","data":{}}}
    , &unknown));
    try std.testing.expectEqualStrings("x-fixture/project", unknown);
    try std.testing.expectError(error.UnknownMessage, decode_line(arena,
        \\{"jsonrpc":"2.0","method":"project/sessions","params":{}}
    , &unknown));
    try std.testing.expectEqualStrings("project/sessions", unknown);
    try std.testing.expectError(error.NoSession, decode_line(arena,
        \\{"jsonrpc":"2.0","method":"event","params":{"session":"","type":"turn.started","data":{}}}
    , &unknown));
    try std.testing.expectError(error.BadMessage, decode_line(arena, "not json", &unknown));
}
