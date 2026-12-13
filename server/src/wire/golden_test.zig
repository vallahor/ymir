//! The byte-equal check against `testdata/wire_sample.txt`, wire lines that a reference server
//! sent and received (one host run, two clients A and B). Each line the clients read is decoded
//! into its typed message, written again with the event and reply writers, and compared byte
//! for byte. The values come from the line itself, so the fields that differ per run (ids,
//! times, paths, usage) take part with the values of this run.

const std = @import("std");
const testing = std.testing;
const codec = @import("codec.zig");
const members = @import("members.zig");
const protocol = @import("protocol.zig");
const errors = @import("errors.zig");
const event = @import("event.zig");
const methods = @import("methods.zig");

const sample = @embedFile("testdata/wire_sample.txt");

/// The most lines the sample may have.
const LINES_MAX: u32 = 1000;
/// The most open requests the test remembers per client.
const REQUESTS_MAX: u32 = 64;

const Request = struct { client: u8, id: []const u8, method: []const u8 };

fn RoundTrip(comptime Data: type) type {
    return struct {
        fn event_line(w: *std.Io.Writer, arena: std.mem.Allocator, params: []const u8) !void {
            try event.write_event(w, try codec.decode(protocol.EventOf(Data), arena, params, null));
        }
        fn result_line(
            w: *std.Io.Writer,
            arena: std.mem.Allocator,
            id: []const u8,
            result: []const u8,
        ) !void {
            try event.write_result(w, .{ .json = id }, try codec.decode(Data, arena, result, null));
        }
    };
}

fn write_event_line(w: *std.Io.Writer, arena: std.mem.Allocator, params: []const u8) !void {
    var list_buffer: [16]members.Member = undefined;
    const list = try members.members(params, &list_buffer);
    const type_name = try members.string(members.find(list, "type").?, arena);
    const event_type = std.meta.stringToEnum(
        protocol.EventType,
        type_name,
    ) orelse return error.UnknownEvent;
    switch (event_type) {
        .@"presence.updated" => try RoundTrip([]const protocol.Presence).event_line(
            w,
            arena,
            params,
        ),
        .@"queue.updated" => try RoundTrip([]const protocol.QueueEntry).event_line(
            w,
            arena,
            params,
        ),
        .@"turn.started" => try RoundTrip(protocol.Turn).event_line(w, arena, params),
        .@"turn.completed" => try RoundTrip(protocol.TurnCompletedData).event_line(
            w,
            arena,
            params,
        ),
        .@"status.updated" => try RoundTrip(protocol.StatusUpdatedData).event_line(
            w,
            arena,
            params,
        ),
        .@"session.updated" => try RoundTrip(protocol.SessionUpdatedData).event_line(
            w,
            arena,
            params,
        ),
        .@"item.delta" => try RoundTrip(protocol.ItemDeltaData).event_line(w, arena, params),
        .@"item.started", .@"item.completed" => {
            // Route by the item's kind without decoding the item.
            var data_buffer: [16]members.Member = undefined;
            const data = try members.members(members.find(list, "data").?.value, &data_buffer);
            const kind_name = try members.string(members.find(data, "kind").?, arena);
            const kind = std.meta.stringToEnum(
                protocol.ItemKind,
                kind_name,
            ) orelse return error.UnknownKind;
            switch (kind) {
                .user_message => try RoundTrip(
                    protocol.ItemOf(protocol.UserMessageData),
                ).event_line(
                    w,
                    arena,
                    params,
                ),
                .agent_message => try RoundTrip(
                    protocol.ItemOf(protocol.AgentMessageData),
                ).event_line(
                    w,
                    arena,
                    params,
                ),
                .tool_call => try RoundTrip(protocol.ItemOf(protocol.ToolCallData)).event_line(
                    w,
                    arena,
                    params,
                ),
                else => return error.UnknownKind,
            }
        },
        else => return error.UnknownEvent,
    }
}

fn write_reply_line(
    w: *std.Io.Writer,
    arena: std.mem.Allocator,
    method: []const u8,
    id: []const u8,
    result: []const u8,
) !void {
    const Result = enum {
        initialize,
        @"session/create",
        @"session/subscribe",
        @"turn/start",
        @"session/update",
        @"session/read",
        @"session/close",
        @"files/history",
        @"files/undo",
        @"settings/schema",
    };
    const which = std.meta.stringToEnum(Result, method) orelse return error.UnknownMethod;
    switch (which) {
        .initialize => try RoundTrip(protocol.InitializeResult).result_line(w, arena, id, result),
        .@"session/create" => try RoundTrip(protocol.SessionIdResult).result_line(
            w,
            arena,
            id,
            result,
        ),
        .@"session/subscribe" => try RoundTrip(protocol.SubscribeResult).result_line(
            w,
            arena,
            id,
            result,
        ),
        .@"turn/start" => try RoundTrip(protocol.TurnStartResult).result_line(w, arena, id, result),
        .@"session/update" => try RoundTrip(protocol.SessionUpdateResult).result_line(
            w,
            arena,
            id,
            result,
        ),
        .@"session/read" => try RoundTrip(protocol.SessionReadResult).result_line(
            w,
            arena,
            id,
            result,
        ),
        .@"session/close" => try RoundTrip(protocol.SessionCloseResult).result_line(
            w,
            arena,
            id,
            result,
        ),
        .@"files/history" => try RoundTrip(protocol.FilesHistoryResult).result_line(
            w,
            arena,
            id,
            result,
        ),
        .@"files/undo" => try RoundTrip(protocol.FilesUndoResult).result_line(w, arena, id, result),
        .@"settings/schema" => try RoundTrip(protocol.SettingsSchemaResult).result_line(
            w,
            arena,
            id,
            result,
        ),
    }
}

/// `capabilities.methods` of the `initialize` reply is compared as "present, an array of
/// strings", not by value: the server derives its list from the method table, whose own test
/// checks the contents.
fn expect_methods_strings(arena: std.mem.Allocator, result: []const u8) !void {
    const Capabilities = struct { methods: []const []const u8 };
    _ = try codec.decode(struct { capabilities: Capabilities }, arena, result, null);
}

test "golden: events and replies are byte-equal to the sample" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var requests_buffer: [REQUESTS_MAX]Request = undefined;
    var requests: std.ArrayList(Request) = .initBuffer(&requests_buffer);
    var checked: u32 = 0;
    var events: u32 = 0;
    var line_number: u32 = 0;
    var lines = std.mem.splitScalar(u8, sample, '\n');
    while (lines.next()) |line| {
        line_number += 1;
        try testing.expect(line_number <= LINES_MAX);
        if (line.len == 0 or line[0] == '#') continue;
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        const client = line[0];
        const direction = line[2];
        const json = line[4..];
        var list_buffer: [8]members.Member = undefined;
        const list = try members.members(json, &list_buffer);
        if (direction == '>') {
            const id = members.find(list, "id") orelse continue;
            const method = try members.string(members.find(list, "method").?, arena);
            try requests.appendBounded(.{ .client = client, .id = id.value, .method = method });
            continue;
        }
        try testing.expectEqual(@as(u8, '<'), direction);
        out.clearRetainingCapacity();
        if (members.find(list, "method")) |method| {
            try testing.expectEqualStrings("\"event\"", method.value);
            try write_event_line(&out.writer, arena, members.find(list, "params").?.value);
            events += 1;
        } else {
            const id = members.find(list, "id").?.value;
            const position = for (requests.items, 0..) |request, index| {
                if (request.client == client and std.mem.eql(u8, request.id, id)) break index;
            } else return error.NoRequest;
            const request = requests.swapRemove(position);
            if (members.find(list, "error")) |rpc_error| {
                const value = try codec.decode(errors.RpcError, arena, rpc_error.value, null);
                try testing.expectEqual(
                    errors.ErrorKind.from_code(value.code).?,
                    value.data.?.kind,
                );
                try event.write_error(&out.writer, .{ .json = id }, value);
            } else {
                const method = methods.find(request.method).?;
                try testing.expect(methods.get(method).side == .client);
                const result = members.find(list, "result").?.value;
                if (std.mem.eql(u8, request.method, "initialize"))
                    try expect_methods_strings(arena, result);
                try write_reply_line(&out.writer, arena, request.method, id, result);
            }
        }
        testing.expectEqualStrings(json, out.written()) catch |err| {
            std.debug.print("golden line {d} differs\n", .{line_number});
            return err;
        };
        checked += 1;
    }
    // 46 lines read by the clients, of which 35 are events.
    try testing.expectEqual(@as(u32, 46), checked);
    try testing.expectEqual(@as(u32, 35), events);
    try testing.expectEqual(@as(usize, 0), requests.items.len);
}

test "golden: the sample's error replies come from the error table" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try event.write_error(
        &out.writer,
        .{ .json = "1" },
        errors.rpc_error(.not_initialized, "send initialize and initialized first"),
    );
    try testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":1,"error":{"code":-32002,"message":"send initialize and initialized first","data":{"kind":"not_initialized"}}}
    , out.written());
    out.clearRetainingCapacity();
    try testing.expect(methods.find("nope/never") == null);
    try event.write_error(
        &out.writer,
        .{ .json = "3" },
        errors.rpc_error(.method_not_found, "nope/never"),
    );
    try testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":3,"error":{"code":-32601,"message":"nope/never","data":{"kind":"method_not_found"}}}
    , out.written());
}

test "golden: files/history and files/undo requests, replies, and errors round-trip" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    const history_method = methods.get(methods.find("files/history").?);
    try testing.expectEqual(methods.Level.view, history_method.level);
    try testing.expect(!history_method.flags.mutating);
    try testing.expectEqual(methods.Served.runner, history_method.served);

    const undo_method = methods.get(methods.find("files/undo").?);
    try testing.expectEqual(methods.Level.drive, undo_method.level);
    try testing.expect(undo_method.flags.mutating);
    try testing.expectEqual(methods.Served.runner, undo_method.served);

    // files/history params and replies.
    const hist_params = try codec.decode(
        protocol.FilesHistoryParams,
        arena,
        "{\"session\":\"s_1\",\"limit\":25}",
        null,
    );
    try testing.expectEqualStrings("s_1", hist_params.session);
    try testing.expectEqual(@as(?i64, 25), hist_params.limit);
    try codec.encode(&out.writer, hist_params);
    try testing.expectEqualStrings("{\"session\":\"s_1\",\"limit\":25}", out.written());

    const hist_off = "{\"on\":false,\"entries\":[]}";
    out.clearRetainingCapacity();
    try write_reply_line(&out.writer, arena, "files/history", "10", hist_off);
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":10,\"result\":" ++ hist_off ++ "}",
        out.written(),
    );

    const hist_on =
        "{\"on\":true,\"entries\":[{\"id\":\"1700000000000000000\",\"kind\":\"turn\"," ++
        "\"at\":1700000000000,\"files\":[{\"path\":\"src/main.zig\",\"change\":\"M\"," ++
        "\"uncertain\":false},{\"path\":\"notes.txt\",\"change\":\"A\",\"uncertain\":true}]}," ++
        "{\"id\":\"1700000001000000000\",\"kind\":\"undo\",\"at\":1700000001000," ++
        "\"files\":[{\"path\":\"old.txt\",\"change\":\"D\",\"uncertain\":false}]}]}";
    out.clearRetainingCapacity();
    try write_reply_line(&out.writer, arena, "files/history", "11", hist_on);
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":11,\"result\":" ++ hist_on ++ "}",
        out.written(),
    );

    // files/undo params, reply, and conflict/unsupported errors.
    const undo_params_json = "{\"session\":\"s_1\",\"redo\":true,\"files\":[\"a.zig\"]," ++
        "\"force\":true,\"client_request_id\":\"req-1\"}";
    const undo_params = try codec.decode(protocol.FilesUndoParams, arena, undo_params_json, null);
    try testing.expectEqualStrings("s_1", undo_params.session);
    try testing.expect(undo_params.redo);
    try testing.expect(undo_params.force);
    try testing.expectEqual(@as(usize, 1), undo_params.files.len);
    try testing.expectEqualStrings("a.zig", undo_params.files[0]);
    try testing.expectEqualStrings("req-1", undo_params.client_request_id.?);
    out.clearRetainingCapacity();
    try codec.encode(&out.writer, undo_params);
    try testing.expectEqualStrings(undo_params_json, out.written());

    const undo_result = "{\"restored\":[\"src/main.zig\"],\"left\":[\"notes.txt\"]," ++
        "\"text\":\"Restored 1 file.\",\"seq\":12}";
    out.clearRetainingCapacity();
    try write_reply_line(&out.writer, arena, "files/undo", "12", undo_result);
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":12,\"result\":" ++ undo_result ++ "}",
        out.written(),
    );

    var conflict = errors.rpc_error(.conflict, "files changed outside ymir");
    conflict.data.?.reason = .changed_outside;
    conflict.data.?.files = &.{"src/main.zig"};
    out.clearRetainingCapacity();
    try event.write_error(&out.writer, .{ .json = "13" }, conflict);
    const conflict_expected =
        "{\"jsonrpc\":\"2.0\",\"id\":13,\"error\":{\"code\":-32006," ++
        "\"message\":\"files changed outside ymir\",\"data\":{\"kind\":\"conflict\"," ++
        "\"reason\":\"changed_outside\",\"files\":[\"src/main.zig\"]}}}";
    try testing.expectEqualStrings(conflict_expected, out.written());

    var unsupported = errors.rpc_error(.unsupported, "file snapshots are off in this session");
    unsupported.data.?.capability = "file_undo";
    out.clearRetainingCapacity();
    try event.write_error(&out.writer, .{ .json = "14" }, unsupported);
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":14,\"error\":{\"code\":-32004," ++
            "\"message\":\"file snapshots are off in this session\"," ++
            "\"data\":{\"kind\":\"unsupported\",\"capability\":\"file_undo\"}}}",
        out.written(),
    );
}

test "golden: settings/schema replies include choices for closed-set keys and omit them otherwise" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    const schema_result =
        "{\"settings\":[" ++
        "{\"key\":\"mode\",\"type\":\"string\",\"scopes\":[\"global\",\"session\"]," ++
        "\"default\":\"auto\",\"choices\":[\"read-only\",\"ask\",\"auto\",\"full\"]}," ++
        "{\"key\":\"theme\",\"type\":\"string\",\"scopes\":[\"global\",\"session\"]," ++
        "\"choices\":[\"terminal\",\"targino\"]}," ++
        "{\"key\":\"model\",\"type\":\"string\",\"scopes\":[\"global\",\"session\"]}" ++
        "]}";
    try write_reply_line(&out.writer, arena, "settings/schema", "20", schema_result);
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":20,\"result\":" ++ schema_result ++ "}",
        out.written(),
    );

    const decoded = try codec.decode(protocol.SettingsSchemaResult, arena, schema_result, null);
    try testing.expectEqual(@as(usize, 3), decoded.settings.len);
    try testing.expectEqual(@as(usize, 4), decoded.settings[0].choices.len);
    try testing.expectEqualStrings("read-only", decoded.settings[0].choices[0]);
    try testing.expectEqualStrings("full", decoded.settings[0].choices[3]);
    try testing.expectEqual(@as(usize, 2), decoded.settings[1].choices.len);
    try testing.expectEqualStrings("", decoded.settings[1].default.json);
    try testing.expectEqual(@as(usize, 0), decoded.settings[2].choices.len);
}
