//! The plugin check a plugin author runs before publishing (docs/plugins.md, "How to test"):
//!
//!   zig build plugin_check -- DIR [--config JSON] [--call OPERATION [--input JSON] [--repeat N]]
//!       [--root DIR] [--state DIR]
//!   plugin_check BIN DIR [--config JSON] [--call OPERATION [--input JSON] [--repeat N]]
//!       [--root DIR] [--state DIR]
//!
//! It runs `BIN plugin-check` on the package in DIR. The server loads the package as it does at a
//! reload, checks that a native entry returns NULL for another ABI major, registers the plugin,
//! publishes its descriptors beside the built-in providers and makes the one call asked for. The
//! result of that call must be JSON text. Exit 0 when the plugin passes, 1 when it fails, 2 on a
//! usage error.
const std = @import("std");
const Io = std.Io;
const common = @import("gate/common.zig");
const safe_root = @import("safe_root");

const USAGE = "usage: plugin_check BIN DIR [--config JSON] [--call OPERATION " ++
    "[--input JSON] [--repeat N]] [--root DIR] [--state DIR]\n";
/// The longest run of `BIN plugin-check`.
const RUN_SECONDS_MAX = 60;

/// The text after "call OPERATION: " on its own line of the check's stdout, or null.
fn call_result(stdout: []const u8, operation: []const u8) ?[]const u8 {
    var at: usize = 0;
    while (std.mem.findPos(u8, stdout, at, "\ncall ")) |start| : (at = start + 1) {
        const rest = stdout[start + "\ncall ".len ..];
        if (!std.mem.startsWith(u8, rest, operation)) continue;
        const after = rest[operation.len..];
        if (!std.mem.startsWith(u8, after, ": ")) continue;
        const value = after[2..];
        const end = std.mem.findScalar(u8, value, '\n') orelse return null;
        return value[0..end];
    }
    return null;
}

/// The operation named after the last `--call`, as the check reads its arguments.
fn operation_of(args: []const []const u8) ?[]const u8 {
    var operation: ?[]const u8 = null;
    for (args[1..], 1..) |a, i| {
        if (std.mem.eql(u8, args[i - 1], "--call")) operation = a;
    }
    return operation;
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var out_buffer: [4096]u8 = undefined;
    var err_buffer: [1024]u8 = undefined;
    var out_file = Io.File.stdout().writer(io, &out_buffer);
    var err_file = Io.File.stderr().writer(io, &err_buffer);
    const output: common.Output = .{ .out = &out_file.interface, .err = &err_file.interface };

    if (args.len < 3) {
        try output.print_err(USAGE, .{});
        return 2;
    }
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ args[1], "plugin-check" });
    try argv.appendSlice(arena, args[2..]);
    const operation = operation_of(args[2..]);

    var isolated = try safe_root.IsolatedRoot.create_private(init.gpa, io);
    defer isolated.deinit(init.gpa, io);
    const r = try common.run_isolated(arena, io, isolated.env(), argv.items, .{
        .timeout_seconds = RUN_SECONDS_MAX,
    });
    try output.print("{s}", .{r.stdout});
    try output.print_err("{s}", .{r.stderr});
    if (!r.started) {
        try output.print_err("plugin_check: {s}\n", .{r.failure orelse "did not start"});
        return 1;
    }
    if (r.exit == 2) return 2;
    if (!r.ok()) {
        try output.print("plugin_check: fail\n", .{});
        return 1;
    }
    if (operation) |op| {
        const valid = if (call_result(r.stdout, op)) |text|
            try std.json.validate(arena, text)
        else
            false;
        if (!valid) {
            try output.print("plugin_check: the result of {s} is not JSON text\n", .{op});
            return 1;
        }
    }
    try output.print("plugin_check: pass\n", .{});
    return 0;
}

test "plugin check finds the call result and the last --call" {
    // no reference test: build tool moved from tools/plugin_check.lua;
    // proof: plugin_check-lua.txt vs plugin_check-zig.txt in the lane's run folder
    const stdout = "publish: ok\ncall tool.greet: {\"text\":\"hello, Ada\"}\nok\n";
    try std.testing.expectEqualStrings(
        "{\"text\":\"hello, Ada\"}",
        call_result(stdout, "tool.greet").?,
    );
    try std.testing.expectEqual(null, call_result(stdout, "tool.gree"));
    try std.testing.expectEqual(null, call_result("x\ncall a.b: {}", "a.b"));
    try std.testing.expectEqualStrings(
        "b",
        operation_of(&.{ "dir", "--call", "a", "--call", "b" }).?,
    );
    try std.testing.expectEqual(null, operation_of(&.{ "dir", "--input", "{}" }));
}
