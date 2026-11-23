//! The metric lines of the tests: timings that prove a shape, not checks that pass or fail. A
//! line goes to the file that `YMIR_METRIC_FILE` names, else to `zig-out/metrics.log` under
//! the working folder (the repository root for `zig build test`). Never to
//! stderr: the build runner reports test stderr as a failed command. Never to stdout: it
//! carries the protocol of the test runner.
const std = @import("std");
const testing = std.testing;

/// The longest metric line.
const LINE_BYTES_MAX = 1024;
const DEFAULT_PATH = "zig-out/metrics.log";

/// Appends one line to the metric file.
pub fn line(comptime format: []const u8, args: anytype) !void {
    var buffer: [LINE_BYTES_MAX]u8 = undefined;
    const text = std.mem.print(&buffer, format ++ "\n", args) catch return error.MetricTooLong;
    const io = testing.io;
    const configured: ?[]u8 = testing.environ.getAlloc(
        testing.allocator,
        "YMIR_METRIC_FILE",
    ) catch |e| switch (e) {
        error.EnvironmentVariableMissing => null,
        else => return e,
    };
    defer if (configured) |path| testing.allocator.free(path);
    const path = configured orelse DEFAULT_PATH;
    if (std.fs.path.dirname(path)) |folder| try std.Io.Dir.cwd().createDirPath(io, folder);
    const file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false });
    defer file.close(io);
    try file.writePositionalAll(io, text, try file.length(io));
}
