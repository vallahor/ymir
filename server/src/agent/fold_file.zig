//! Authorized snapshots and file calls shared by the fold's two file blocks.
const std = @import("std");
const types = @import("../providers/types.zig");
const Message = types.Message;
const Block = types.Block;
const ToolResult = types.ToolResult;
const Args = @import("../harness/files.zig").Args;
const PolicyGate = @import("../policy/gate.zig");
const confine = @import("../search/confine.zig");
const secret_mask = @import("secret_mask.zig");
const Allocator = std.mem.Allocator;
const mem = std.mem;

pub const Error = Allocator.Error || std.Io.Cancelable;
pub const SPACE = " \t\r\n\x0b\x0c";
const FILE_BYTES_MAX = 4 << 20;
const SNIFF_BYTES_MAX = 8000;

pub const Path = struct {
    full: []const u8,
    shown: []const u8,
};

pub fn path(arena: Allocator, cwd: []const u8, raw: []const u8) Allocator.Error!Path {
    const full = if (std.fs.path.isAbsolute(raw))
        try std.fs.path.resolveAlloc(arena, &.{raw})
    else
        try std.fs.path.resolveAlloc(arena, &.{ cwd, raw });
    const relative = try std.fs.path.relativeAlloc(arena, ".", null, cwd, full);
    return .{
        .full = full,
        .shown = if (relative.len == 0 or mem.startsWith(u8, relative, "..") or
            std.fs.path.isAbsolute(relative)) full else relative,
    };
}

pub const Access = struct {
    gate: *PolicyGate,
    secrets: ?*secret_mask.Known = null,
};

pub fn load(
    io: std.Io,
    arena: Allocator,
    full: []const u8,
    access: Access,
) Error!?[]const u8 {
    if (mem.findScalar(u8, full, 0) != null) return null;
    const file = confine.open_regular_path(io, std.Io.Dir.cwd(), full) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return null,
    };
    defer file.close(io);
    const stat = file.stat(io) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return null,
    };
    if (stat.size > FILE_BYTES_MAX) return null;
    var buffer: [8192]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    const data = reader.interface.allocRemaining(arena, .limited(FILE_BYTES_MAX)) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ReadFailed => {
                if (reader.err) |failure| if (failure == error.Canceled) return error.Canceled;
                return null;
            },
            error.StreamTooLong => return null,
        };
    if (mem.findScalar(u8, data[0..@min(data.len, SNIFF_BYTES_MAX)], 0) != null) return null;
    // A slice can hide the context needed to detect a secret. Check the complete snapshot.
    if ((try secret_mask.replace(arena, data, access.secrets)).count != 0) return null;
    return data;
}

pub fn cut_text(
    arena: Allocator,
    before: []const u8,
    after: []const u8,
) Allocator.Error![]const u8 {
    const head = mem.trimEnd(u8, before, SPACE);
    return mem.trim(u8, try mem.concat(arena, u8, &.{ head, after }), SPACE);
}

pub const LineSpan = struct {
    first: usize,
    last: usize,
};

pub const Use = struct {
    kind: Kind,
    path: []const u8 = "",
    olds: std.ArrayList([]const u8) = .empty,
    news: std.ArrayList([]const u8) = .empty,
    ranges: std.ArrayList(LineSpan) = .empty,
    symbol: []const u8 = "",
    offset: i64 = 0,
    limit: i64 = 0,

    pub const Kind = enum { edit, write, read };
};

pub const Purpose = enum { outline, regions };

pub fn uses(
    arena: Allocator,
    span: []const Message,
    purpose: Purpose,
) Allocator.Error![]const Use {
    var list: std.ArrayList(Use) = .empty;
    for (span, 0..) |message, index| {
        if (message.role != .assistant) continue;
        const results = if (index + 1 < span.len) span[index + 1].blocks else &.{};
        for (message.blocks) |block| {
            if (block != .tool_call) continue;
            const call = block.tool_call;
            if (!unique_call(message.blocks, call.id)) continue;
            const result = unique_result(results, call.id) orelse continue;
            // The regions also show where a failed edit was aimed, but not a call that the
            // policy refused.
            const ran = switch (purpose) {
                .outline => !result.is_error,
                .regions => !result.refused,
            };
            if (ran) try add_use(arena, &list, call, purpose);
            for (result.file_calls) |nested| {
                if (nested == .tool_call) try add_use(arena, &list, nested.tool_call, purpose);
            }
        }
    }
    return list.items;
}

// A duplicate id cannot prove which file operation ran.
fn unique_call(blocks: []const Block, id: []const u8) bool {
    var found = false;
    for (blocks) |block| {
        if (block != .tool_call) continue;
        if (!mem.eql(u8, block.tool_call.id, id)) continue;
        if (found) return false;
        found = true;
    }
    return found;
}

fn unique_result(blocks: []const Block, id: []const u8) ?ToolResult {
    var found: ?ToolResult = null;
    for (blocks) |block| {
        if (block != .tool_result) continue;
        if (!mem.eql(u8, block.tool_result.call_id, id)) continue;
        if (found != null) return null;
        found = block.tool_result;
    }
    return found;
}

fn add_use(
    arena: Allocator,
    list: *std.ArrayList(Use),
    call: @import("../providers/types.zig").ToolCall,
    purpose: Purpose,
) Allocator.Error!void {
    const kind = std.meta.stringToEnum(Use.Kind, call.name) orelse return;
    if (!wanted(purpose, kind)) return;
    const args = try parse_args(arena, call.args_json);
    var use: Use = .{ .kind = kind, .path = args.string("path") orelse "" };
    if (use.path.len == 0) return;
    if (purpose == .regions) try read_args(arena, &use, args);
    try list.append(arena, use);
}

fn wanted(purpose: Purpose, kind: Use.Kind) bool {
    return switch (purpose) {
        .outline => kind != .read,
        .regions => kind != .write,
    };
}

fn parse_args(arena: Allocator, json: []const u8) Allocator.Error!Args {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .object = null }, // A malformed tool call contributes nothing.
        };
    return .{ .object = if (value == .object) value.object else null };
}

fn edit_span(args: Args) ?LineSpan {
    if (args.get("lines")) |lines| {
        if (lines == .array and lines.array.items.len >= 2 and
            lines.array.items[0] == .integer and lines.array.items[1] == .integer)
        {
            const a = lines.array.items[0].integer;
            const b = lines.array.items[1].integer;
            if (a > 0 and b >= a) return .{ .first = @intCast(a), .last = @intCast(b) };
        }
    }
    if (args.int("line")) |line| {
        if (line > 0) {
            const first: usize = @intCast(line);
            const last = if (args.int("last")) |l|
                (if (l >= line) @as(usize, @intCast(l)) else first)
            else
                first;
            return .{ .first = first, .last = last };
        }
    }
    return null;
}

fn append_edit_item(arena: Allocator, use: *Use, item: Args) Allocator.Error!void {
    const old = item.string("old") orelse item.string("find") orelse "";
    const new = item.string("new") orelse
        item.string("replace") orelse
        item.string("before") orelse
        item.string("after") orelse
        item.string("with") orelse
        "";
    const span = edit_span(item);
    if (old.len > 0 or new.len > 0) {
        try use.olds.append(arena, old);
        try use.news.append(arena, new);
    }
    if (span) |s| try use.ranges.append(arena, s);
}

fn read_args(arena: Allocator, use: *Use, args: Args) Allocator.Error!void {
    use.symbol = args.string("symbol") orelse "";
    use.offset = args.int("offset") orelse 0;
    use.limit = args.int("limit") orelse 0;
    if (args.get("edits")) |edits| {
        if (edits == .array) {
            for (edits.array.items) |item| {
                const edit: Args = .{ .object = if (item == .object) item.object else null };
                try append_edit_item(arena, use, edit);
            }
            return;
        }
    }
    try append_edit_item(arena, use, args);
}

test "fold file calls reject ambiguous ids" {
    const testing = std.testing;
    const call: Block = .{ .tool_call = .{
        .id = "same",
        .name = "edit",
        .args_json = "{\"path\":\"a\"}",
    } };
    const success: Block = .{ .tool_result = .{ .call_id = "same", .parts = &.{} } };
    const refused: Block = .{ .tool_result = .{
        .call_id = "same",
        .parts = &.{},
        .is_error = true,
    } };
    for ([_][]const Block{ &.{ call, call }, &.{call} }) |calls| {
        const messages: []const Message = &.{
            .{ .role = .assistant, .blocks = calls },
            .{ .role = .user, .blocks = &.{ success, refused } },
        };
        try testing.expectEqual(0, (try uses(testing.allocator, messages, .outline)).len);
    }
    const messages: []const Message = &.{
        .{ .role = .assistant, .blocks = &.{ call, call } },
        .{ .role = .user, .blocks = &.{success} },
    };
    try testing.expectEqual(0, (try uses(testing.allocator, messages, .outline)).len);
}

test "fold snapshot checks secrets before extracting text" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const Policy = @import("../policy/layers.zig").Policy;
    var clock: @import("../clock.zig").FakeClock = .{};
    const policy = try Policy.load(testing.allocator, &.{}, .{ .workspace = cwd, .project = cwd });
    var gate: PolicyGate = .init(testing.allocator, io, policy, .main, clock.clock());
    defer gate.deinit();
    const access: Access = .{ .gate = &gate };
    const safe = "fn foo() void {}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "plain.zig", .data = safe });
    try tmp.dir.writeFile(io, .{ .sub_path = "key.txt", .data =
        \\-----BEGIN PRIVATE KEY-----
        \\sensitive text that can escape a partial read
        \\-----END PRIVATE KEY-----
    });
    const plain = try path(arena, cwd, "plain.zig");
    const key = try path(arena, cwd, "key.txt");
    try testing.expectEqualStrings(safe, (try load(io, arena, plain.full, access)).?);
    try testing.expectEqual(null, try load(io, arena, key.full, access));
}

test "fold file edit tracks find and with arguments" {
    const testing = std.testing;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const call: Block = .{ .tool_call = .{
        .id = "bulk",
        .name = "edit",
        .args_json = "{\"path\":\"src/a.zig\",\"find\":\"old_name\",\"with\":\"new_name\"}",
    } };
    const ok: Block = .{ .tool_result = .{ .call_id = "bulk", .parts = &.{} } };
    const messages: []const Message = &.{
        .{ .role = .assistant, .blocks = &.{call} },
        .{ .role = .user, .blocks = &.{ok} },
    };
    const found = try uses(memory.allocator(), messages, .regions);
    try testing.expectEqual(1, found.len);
    try testing.expectEqual(1, found[0].olds.items.len);
    try testing.expectEqual(1, found[0].news.items.len);
    try testing.expectEqualStrings("old_name", found[0].olds.items[0]);
    try testing.expectEqualStrings("new_name", found[0].news.items[0]);
}
