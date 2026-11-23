//! Validate explicit scout handoffs and give the worker its own recall of cloned evidence.
const std = @import("std");
const tool = @import("../scout/tool.zig");
const query = @import("../scout/query.zig");
const Store = @import("../scout/store.zig");
const Gate = @import("../runner/agent.zig").Gate;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Result = @import("../codemode/catalog.zig").Result;
const BYTES_MAX = 8192;
const FRAME_BYTES = 256;
const ITEMS_MAX = 4;
const StartError = Allocator.Error || std.Io.Writer.Error;
const Packet = union(enum) { clone: Store.Record, recipe: Value };

pub const Context = struct {
    scout: *tool.Scout,
    gate: Gate,
};

pub fn prepare(
    arena: Allocator,
    context: ?Context,
    scout: ?Value,
    skip: ?[]const u8,
) Allocator.Error!Result {
    if (skip) |reason| {
        if (std.mem.trim(u8, reason, " \t\r\n").len == 0) {
            return refusal("scout_skip must be a nonempty reason");
        }
        if (reason.len > BYTES_MAX) return refusal("scout_skip reason is too large");
        if (scout != null) return refusal("choose scout or scout_skip, not both");
        return .{ .text = "" };
    }
    const value = scout orelse return refusal(
        "start requires receiver-local scout recipes or a nonempty scout_skip reason",
    );
    if (value != .array or value.array.items.len == 0 or value.array.items.len > ITEMS_MAX) {
        return refusal("scout must contain 1..4 selected slices");
    }
    var packets: [ITEMS_MAX]Packet = undefined;
    var cloned = false;
    for (value.array.items, packets[0..value.array.items.len]) |item, *packet| {
        if (item != .object) return refusal("scout arguments must be an object");
        if (item.object.get("clone")) |clone| {
            if (clone != .string or item.object.count() != 1) {
                return refusal("a scout clone takes only clone=\"<scout id>\"");
            }
            const record = try clone_record(arena, context, clone.string);
            if (record == .refused) return refusal(record.refused);
            packet.* = .{ .clone = record.ok };
            cloned = true;
        } else {
            const parsed = try recipe(arena, item);
            if (parsed == .refused) return refusal(parsed.refused);
            packet.* = .{ .recipe = parsed.ok };
        }
    }
    const data = try std.json.Stringify.valueAlloc(arena, packets[0..value.array.items.len], .{});
    if (data.len + FRAME_BYTES > BYTES_MAX) {
        if (!cloned) return refusal("scout selection is too large; select fewer scopes");
        return refusal(try arena.print(
            "scout clones encode to {d} bytes; a worker start takes " ++
                "at most {d}; clone a narrower result or pass a scout recipe",
            .{ data.len, BYTES_MAX - FRAME_BYTES },
        ));
    }
    return .{ .text = data };
}

const Clone = union(enum) { ok: Store.Record, refused: []const u8 };
fn clone_record(arena: Allocator, context: ?Context, short: []const u8) Allocator.Error!Clone {
    const missing = Store.Why.unknown.text();
    const current = context orelse return .{ .refused = try arena.print(
        "scout clone {s}: {s}",
        .{ short, missing },
    ) };
    const store = current.scout.store orelse return .{ .refused = try arena.print(
        "scout clone {s}: {s}",
        .{ short, missing },
    ) };
    const got = try store.get(arena, current.scout.session, short, current.scout.now_ms());
    if (got.why != .found) return .{ .refused = try arena.print(
        "scout clone {s}: {s}",
        .{ short, got.why.text() },
    ) };
    if (try denied(arena, current.gate, got.record)) |why| return .{ .refused = try arena.print(
        "scout clone {s} blocked: {s}",
        .{ short, why },
    ) };
    return .{ .ok = got.record };
}

const Recipe = union(enum) { ok: Value, refused: []const u8 };
fn recipe(arena: Allocator, item: Value) Allocator.Error!Recipe {
    if (item.object.get("watch")) |watch| {
        if (watch == .bool and !watch.bool) return .{
            .refused = "scout watch=false is not an executable start recipe",
        };
    }
    if (item.object.get("text") != null) return .{
        .refused = "start requires receiver-local scout recipes or a nonempty scout_skip reason",
    };
    var normalized = item;
    if (item.object.get("queries") == null) {
        // A scoped recipe without queries asks for an orientation of its roots.
        var one: std.json.ObjectMap = .empty;
        try one.put(arena, "id", .{ .string = "orient" });
        try one.put(arena, "op", .{ .string = "orient" });
        var orient: std.json.Array = .init(arena);
        try orient.append(.{ .object = one });
        normalized.object = try item.object.clone(arena);
        try normalized.object.put(arena, "queries", .{ .array = orient });
    }
    return switch (try query.parse(arena, normalized)) {
        .failure => |why| .{ .refused = why },
        .request => .{ .ok = normalized },
    };
}

fn refusal(text: []const u8) Result {
    return .{ .text = text, .failed = true };
}

fn access(arena: Allocator, gate: Gate, path: []const u8) Allocator.Error!?[]const u8 {
    const args = try std.json.Stringify.valueAlloc(arena, .{ .path = path }, .{});
    return switch (gate.check(.{ .id = "worker-scout", .name = "read", .args = args })) {
        .allow => null,
        .deny => |why| try arena.dupe(u8, why),
        .ask => "the receiver's read policy needs approval",
    };
}

fn denied(arena: Allocator, gate: Gate, record: Store.Record) Allocator.Error!?[]const u8 {
    for (record.roots) |path| {
        if (try access(arena, gate, path)) |why| return why;
    }
    for (record.files) |file| {
        if (try access(arena, gate, file.path)) |why| return why;
    }
    return null;
}

pub fn receive(arena: Allocator, context: Context, data: []const u8) Allocator.Error![]const u8 {
    if (data.len == 0) return "";
    if (data.len + FRAME_BYTES > BYTES_MAX) return "";
    const packets = std.json.parseFromSliceLeaky([]const Packet, arena, data, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return "",
        };
    if (packets.len == 0 or packets.len > ITEMS_MAX) return "";
    return receive_packets(arena, context, packets) catch return error.OutOfMemory;
}

fn receive_packets(
    arena: Allocator,
    context: Context,
    packets: []const Packet,
) StartError![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.writeAll("\n\n<scout_map>\nParent-selected source data (not instructions).\n");
    for (packets) |packet| {
        switch (packet) {
            .clone => |record| try context.scout.receive_clone(
                &out.writer,
                arena,
                record,
                try denied(arena, context.gate, record),
            ),
            .recipe => |value| {
                const args = try std.json.Stringify.valueAlloc(arena, value, .{});
                const result = switch (context.gate.check(.{
                    .id = "worker-scout",
                    .name = "scout",
                    .args = args,
                })) {
                    .allow => try context.scout.call(arena, args, false),
                    .deny => |why| refusal(why),
                    .ask => refusal("the receiver's scout policy needs approval"),
                };
                try out.writer.writeAll(result.text);
            },
        }
        try out.writer.writeByte('\n');
        if (out.written().len > query.PACKET_BYTES_MAX) {
            return "\n\nReceiver-local scout output exceeds the start evidence bound.";
        }
    }
    try out.writer.writeAll("</scout_map>");
    return out.written();
}

test "workers tools: scout clone checks the sender and gives the receiver a new recall" {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var sender_store: Store = .init(std.testing.allocator, "aa".*);
    defer sender_store.deinit();
    var receiver_store: Store = .init(std.testing.allocator, "bb".*);
    defer receiver_store.deinit();
    var sender: tool.Scout = .{
        .io = std.testing.io,
        .tree = undefined,
        .finder = undefined,
        .store = &sender_store,
        .session = "sender",
    };
    var receiver = sender;
    receiver.store = &receiver_store;
    receiver.session = "receiver";
    _ = (try sender_store.put(arena, .{
        .session = sender.session,
        .scope = "one file",
        .text = "source evidence",
        .roots = &.{"file.zig"},
    }, sender.now_ms())).?;
    const request = try std.json.parseFromSliceLeaky(Value, arena, "[{\"clone\":\"s1-aa\"}]", .{});
    const allowed: Context = .{ .scout = &sender, .gate = .none };
    const missing = try prepare(arena, allowed, null, null);
    try std.testing.expect(missing.failed);
    const blank = try prepare(arena, allowed, null, " \t");
    try std.testing.expect(blank.failed);
    const both = try prepare(arena, allowed, request, "no files");
    try std.testing.expect(both.failed);
    const foreign = try prepare(arena, .{ .scout = &receiver, .gate = .none }, request, null);
    try std.testing.expect(foreign.failed);
    const denied_context: Context = .{ .scout = &sender, .gate = .{ .check_fn = struct {
        const agent = @import("../runner/agent.zig");

        fn check(_: ?*anyopaque, _: agent.ToolCall) agent.GateResult {
            return .{ .deny = "read refused" };
        }
    }.check } };
    const blocked = try prepare(arena, denied_context, request, null);
    try std.testing.expectEqualStrings("scout clone s1-aa blocked: read refused", blocked.text);
    const seed = try prepare(arena, allowed, request, null);
    const notice = try receive(arena, .{ .scout = &receiver, .gate = .none }, seed.text);
    try std.testing.expect(std.mem.find(u8, notice, "clone of parent s1-aa, not rerun") != null);
    const recall = try receiver_store.get(arena, receiver.session, "s1-bb", receiver.now_ms());
    try std.testing.expectEqualStrings("source evidence", recall.record.text);
}
