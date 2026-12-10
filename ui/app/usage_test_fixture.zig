const std = @import("std");
const Usage = @import("ymir_client").ProviderUsage;
const Request = @import("ymir_client").provider_usage.Request;

pub fn weekly(usage: *Usage, fraction: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var line: [256]u8 = undefined;
    const format = "{{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{{\"value\":{{\"version\":1," ++
        "\"state\":\"fresh\",\"provider\":\"anthropic\",\"windows\":[{{\"kind\":\"quota\"," ++
        "\"label\":\"wk\",\"used_fraction\":{s}}}]}}}}}}";
    const reply = try std.mem.print(&line, format, .{fraction});
    var request: Request = .{};
    const clock: Usage.Clock = .{ .elapsed_ms = 0, .unix_ms = 0 };
    usage.connected(true);
    try std.testing.expect(usage.advance(&request, clock, true).start);
    request.begin(1);
    usage.sent(clock);
    try std.testing.expect(request.receive(1, arena.allocator(), reply));
    try std.testing.expect(usage.advance(&request, clock, true).changed);
}
