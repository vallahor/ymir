//! Tests of the codemode MCP server through its public request path.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

const AgentTool = @import("../codemode/agent_tool.zig");
const context_budget = @import("../codemode/context_budget.zig");
const McpServer = @import("mcp_server.zig");

const TRANSPORT_MAX: u32 = 9_200;

/// Runs a call as the runner does: `AgentTool.capped` limits the script result under the budget.
const Script = struct {
    result: []const u8,
    window: u64 = 0,

    fn run(
        raw: ?*anyopaque,
        gpa: Allocator,
        _: []const u8,
        _: []const u8,
        _: *const std.atomic.Value(bool),
    ) Allocator.Error!McpServer.CallResult {
        const self: *const Script = @ptrCast(@alignCast(raw.?));
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        var tool: AgentTool = .{ .gpa = gpa, .io = testing.io, .catalog = undefined };
        const guard = context_budget.WindowGuard.enter_with_transport(self.window, TRANSPORT_MAX);
        defer guard.exit();
        const shown = try tool.capped(arena_state.allocator(), "over-transport", self.result);
        return .{ .text = try gpa.dupe(u8, shown.text) };
    }
};

test "backend_mcp: a script result over the transport cap is cut once, from the full text" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const body = try arena.alloc(u8, 20 * 1024);
    for (body, 0..) |*byte, i| {
        byte.* = if (i % 64 == 63) '\n' else 'a' + @as(u8, @intCast(i % 26));
    }
    var script: Script = .{ .result = body };
    var server: McpServer = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .config = .{
            .ctx = &script,
            .run_codemode = Script.run,
            .max_response_bytes = TRANSPORT_MAX,
            .spill_dir = try tmp.dir.realPathFileAlloc(testing.io, ".", arena),
        },
    };
    for ([_]u64{ 0, 128_000, 1_048_576 }) |window| {
        script.window = window;
        const reply = (try server.handle_line(
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\"," ++
                "\"params\":{\"name\":\"codemode\",\"arguments\":{\"code\":\"return 1\"}}}",
        )) orelse return error.NoReply;
        defer testing.allocator.free(reply);
        const parsed = try std.json.parseFromSliceLeaky(struct {
            result: struct { content: []const struct { text: []const u8 } },
        }, arena, reply, .{ .ignore_unknown_fields = true });
        const sent = parsed.result.content[0].text;

        try testing.expect(sent.len <= TRANSPORT_MAX);
        try testing.expectEqual(1, std.mem.count(u8, sent, "[truncated for ACP: "));
        const name = try arena.print("mcp-spill-{d}.txt", .{server.spill_seq.load(.monotonic)});
        try testing.expect(std.mem.find(u8, sent, name) != null);
        const saved = try tmp.dir.readFileAlloc(testing.io, name, arena, .limited(64 * 1024));
        try testing.expectEqualStrings(body, saved);
    }
}
