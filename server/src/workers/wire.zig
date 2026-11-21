//! The end line of a worker runner (`ymir-server --run --worker`): the one JSON line it
//! writes on stdout when its turn ends, which the host reads after the process exits.
//! `{"type":"end","status":"completed"|"interrupted"|"failed","text":TEXT,"usage":USAGE}`;
//! USAGE: the turn's model calls, `{input,output,cache_read,cache_write,cost,calls}`.

const std = @import("std");
const codec = @import("../wire/codec.zig");
const run_module = @import("run.zig");

pub const TYPE_END = "end";

pub const Status = enum { completed, interrupted, failed };

pub const End = struct {
    status: Status,
    /// The agent's last text (completed) or the failure text.
    text: []const u8 = "",
    usage: run_module.Usage = .{},
};

pub fn write_end(out: *std.Io.Writer, end: End) std.Io.Writer.Error!void {
    try out.writeAll("{\"type\":\"" ++ TYPE_END ++ "\",\"status\":\"");
    try out.writeAll(@tagName(end.status));
    try out.writeAll("\",\"text\":");
    try codec.write_string(out, end.text);
    const u = end.usage;
    try out.print(",\"usage\":{{\"input\":{d},\"output\":{d},\"cache_read\":{d},\"cache_write\":{d},\"cost\":{d},\"calls\":{d}}}", .{
        u.input, u.output, u.cache_read, u.cache_write, if (std.math.isFinite(u.cost)) u.cost else 0, u.calls,
    });
    try out.writeAll("}\n");
}

/// The last end line in `output`; null: the runner wrote none. Strings live in `arena`.
pub fn find_end(arena: std.mem.Allocator, output: []const u8) ?End {
    const Line = struct { type: []const u8 = "", status: ?Status = null, text: []const u8 = "", usage: run_module.Usage = .{} };
    var found: ?End = null;
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "{\"type\":\"" ++ TYPE_END ++ "\"")) continue;
        const parsed = std.json.parseFromSliceLeaky(Line, arena, line, .{ .ignore_unknown_fields = true }) catch continue;
        found = .{ .status = parsed.status orelse continue, .text = parsed.text, .usage = parsed.usage };
    }
    return found;
}

/// The message of a `runner/failed` line in `output` (an open failure), or null.
pub fn find_failed(arena: std.mem.Allocator, output: []const u8) ?[]const u8 {
    const Params = struct { message: []const u8 = "" };
    const Line = struct { method: []const u8 = "", params: Params = .{} };
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        if (std.mem.find(u8, line, "\"runner/failed\"") == null) continue;
        const parsed = std.json.parseFromSliceLeaky(Line, arena, line, .{ .ignore_unknown_fields = true }) catch continue;
        return parsed.params.message;
    }
    return null;
}

const testing = std.testing;

test "workers wire: the end line goes out and comes back; other lines are skipped" {
    var buffer: std.Io.Writer.Allocating = .init(testing.allocator);
    defer buffer.deinit();
    try buffer.writer.writeAll("noise\n{\"jsonrpc\":\"2.0\",\"method\":\"runner/failed\",\"params\":{\"session\":\"s\",\"message\":\"busy\"}}\n");
    try write_end(&buffer.writer, .{ .status = .completed, .text = "all \"done\"\n", .usage = .{ .input = 7, .output = 2, .cost = 0.25, .calls = 3 } });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const end = find_end(arena.allocator(), buffer.written()).?;
    try testing.expectEqual(Status.completed, end.status);
    try testing.expectEqualStrings("all \"done\"\n", end.text);
    try testing.expectEqual(run_module.Usage{ .input = 7, .output = 2, .cost = 0.25, .calls = 3 }, end.usage);
    try testing.expectEqualStrings("busy", find_failed(arena.allocator(), buffer.written()).?);
    try testing.expect(find_end(arena.allocator(), "{\"type\":\"end\",\"status\":\"odd\"}\n") == null);
}
