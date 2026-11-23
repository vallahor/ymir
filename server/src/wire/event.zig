//! The one writer of outgoing wire messages: events, replies and error replies. Each function
//! writes one message without its line end; `frame.Outbox.push` adds the LF.

const std = @import("std");
const assert = std.debug.assert;
const codec = @import("codec.zig");
const protocol = @import("protocol.zig");
const errors = @import("errors.zig");

pub const Raw = codec.Raw;

/// Writes the `event` notification. `params` is a `protocol.EventOf(Data)`: a durable event
/// carries its seq, any other event has none.
pub fn write_event(
    w: *std.Io.Writer,
    // TODO: Event payload types vary. Pass Data explicitly with a protocol.EventOf(Data) value.
    params: anytype,
) codec.EncodeError!void {
    assert((params.seq != null) == params.type.durable());
    if (params.seq) |seq| assert(seq > 0);
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":");
    try codec.encode(w, params);
    try w.writeByte('}');
}

/// Writes a reply with `result`. `id` is the request's id as it came (a number or a string).
pub fn write_result(
    w: *std.Io.Writer,
    id: Raw,
    // TODO: Result types vary by method. Use a typed writer keyed by the method.
    result: anytype,
) codec.EncodeError!void {
    assert(id.json.len > 0);
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try w.writeAll(id.json);
    try w.writeAll(",\"result\":");
    try codec.encode(w, result);
    try w.writeByte('}');
}

/// Writes an error reply. A request whose id could not be read gets `null` as its id.
pub fn write_error(w: *std.Io.Writer, id: Raw, rpc_error: errors.RpcError) codec.EncodeError!void {
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try w.writeAll(if (id.json.len == 0) "null" else id.json);
    try w.writeAll(",\"error\":");
    try codec.encode(w, rpc_error);
    try w.writeByte('}');
}

/// Writes a request that the server sends (an ask to a client). `id` is the server's own id.
pub fn write_request(
    w: *std.Io.Writer,
    id: u64,
    method: []const u8,
    // TODO: Request types vary by method. Use a typed writer keyed by the method.
    params: anytype,
) codec.EncodeError!void {
    try w.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":", .{id});
    try codec.write_string(w, method);
    try w.writeAll(",\"params\":");
    try codec.encode(w, params);
    try w.writeByte('}');
}

const testing = std.testing;

test "event: envelopes" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const Status = protocol.EventOf(protocol.StatusUpdatedData);
    try write_event(&out.writer, Status{
        .session = "s_1",
        .type = .@"status.updated",
        .at = "T",
        .data = .{ .busy = true },
    });
    try testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"event","params":{"session":"s_1","type":"status.updated","at":"T","data":{"busy":true}}}
    , out.written());
    out.clearRetainingCapacity();
    try write_event(&out.writer, protocol.Event{
        .seq = 2,
        .session = "s_1",
        .turn = "t1",
        .type = .@"queue.updated",
        .at = "T",
        .data = .{ .json = "[]" },
    });
    try testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"event","params":{"seq":2,"session":"s_1","turn":"t1","type":"queue.updated","at":"T","data":[]}}
    , out.written());
    out.clearRetainingCapacity();
    try write_result(&out.writer, .{ .json = "4" }, protocol.SessionIdResult{ .session = "s_1" });
    try testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":4,"result":{"session":"s_1"}}
    , out.written());
    out.clearRetainingCapacity();
    try write_error(&out.writer, .{}, errors.rpc_error(.parse, "bad JSON"));
    try testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"bad JSON","data":{"kind":"parse"}}}
    , out.written());
    out.clearRetainingCapacity();
    try write_request(
        &out.writer,
        7,
        "request/approval",
        protocol.SessionParams{ .session = "s_1" },
    );
    try testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":7,"method":"request/approval","params":{"session":"s_1"}}
    , out.written());
}
