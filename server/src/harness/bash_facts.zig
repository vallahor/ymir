//! The lines after a bash command's output: the facts of its run as the model reads them (the
//! exit, the time, how ymir stopped it, the folder it ended in). They stay whole when the output
//! is cut, so the model reads the facts even from a long output.

const std = @import("std");
const assert = std.debug.assert;

/// The exit a stopped command shows: its process group ends by SIGKILL at the latest, so the
/// line reads that end (128 + 9) whichever signal came first in the grace time.
pub const EXIT_KILLED: i64 = 128 + 9;
/// The exit of a command whose code is not known: its shell ended before it gave one.
pub const EXIT_UNKNOWN: i64 = -1;

/// How ymir ended the command before its own end.
pub const Stop = enum { none, timeout, cancel };

/// The shell that ran the command ended in the middle of it, not by a stop of ymir.
pub const ShellEnd = union(enum) {
    none,
    signal: u32,
    /// An end the process layer cannot name (a crash code, a lost process).
    unknown,
};

pub const Facts = struct {
    code: i64,
    ms: u64,
    stop: Stop = .none,
    /// For `stop == .timeout`: the limit in seconds, as the call gave it or the default.
    limit_s: f64 = 0,
    shell_end: ShellEnd = .none,
    /// The folder it ended in as the line shows it; null: none to show.
    ended_in: ?[]const u8 = null,
    /// stdout and stderr are both empty.
    no_output: bool = false,

    /// The call failed: an exit that is not 0, a stop of ymir or a shell that ended.
    pub fn failed(facts: Facts) bool {
        if (facts.stop != .none) return true;
        if (facts.shell_end != .none) return true;
        return facts.code != 0;
    }
};

/// The trailer: `(no output)` for a silent command, then the facts line.
pub fn write_trailer(writer: *std.Io.Writer, facts: Facts) std.Io.Writer.Error!void {
    if (facts.stop == .timeout) assert(facts.limit_s > 0);
    if (facts.no_output) try writer.writeAll("(no output)\n");
    try writer.print("[exit {d} · ", .{facts.code});
    try write_time(writer, facts.ms);
    switch (facts.stop) {
        .timeout => try writer.print(" · timed out after {d} s", .{facts.limit_s}),
        .cancel => try writer.writeAll(" · cancelled"),
        .none => switch (facts.shell_end) {
            .none => {},
            .signal => |signal| try writer.print(
                " · the shell ended (signal {d}), not a cancel",
                .{signal},
            ),
            .unknown => try writer.writeAll(" · the shell ended (?), not a cancel"),
        },
    }
    if (facts.ended_in) |dir| try writer.print(" · ended in {s}", .{dir});
    try writer.writeAll("]\n");
}

/// A run time as people read it: `850 ms`, `2.5 s`, `3m 7s`.
pub fn write_time(writer: *std.Io.Writer, ms: u64) std.Io.Writer.Error!void {
    if (ms < std.time.ms_per_s) return writer.print("{d} ms", .{ms});
    if (ms < std.time.ms_per_min)
        return writer.print("{d:.1} s", .{@as(f64, @floatFromInt(ms)) / std.time.ms_per_s});
    return writer.print("{d}m {d}s", .{ ms / std.time.ms_per_min, ms / std.time.ms_per_s % 60 });
}

fn expect_trailer(expected: []const u8, facts: Facts) !void {
    var buffer: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try write_trailer(&writer, facts);
    try std.testing.expectEqualStrings(expected, writer.buffered());
}

test "bash facts: the facts line on success, exit, timeout, cancel and a shell end" {
    const testing = std.testing;
    try expect_trailer("[exit 0 · 12 ms]\n", .{ .code = 0, .ms = 12 });
    try expect_trailer(
        "(no output)\n[exit 3 · 2.5 s]\n",
        .{ .code = 3, .ms = 2500, .no_output = true },
    );
    try expect_trailer(
        "[exit 137 · 2.0 s · timed out after 2 s]\n",
        .{ .code = 137, .ms = 2000, .stop = .timeout, .limit_s = 2 },
    );
    try expect_trailer(
        "[exit -1 · 1 ms · timed out after 0.2 s]\n",
        .{ .code = -1, .ms = 1, .stop = .timeout, .limit_s = 0.2 },
    );
    try expect_trailer(
        "[exit -1 · 120 ms · timed out after 120 s]\n",
        .{ .code = -1, .ms = 120, .stop = .timeout, .limit_s = 120 },
    );
    try expect_trailer(
        "[exit 137 · 5 ms · cancelled]\n",
        .{ .code = 137, .ms = 5, .stop = .cancel },
    );
    try expect_trailer(
        "[exit -1 · 5 ms · the shell ended (signal 9), not a cancel · ended in sub]\n",
        .{ .code = -1, .ms = 5, .shell_end = .{ .signal = 9 }, .ended_in = "sub" },
    );
    try expect_trailer(
        "[exit 0 · 3m 7s · ended in /x]\n",
        .{ .code = 0, .ms = 187_000, .ended_in = "/x" },
    );
    try testing.expect(!(Facts{ .code = 0, .ms = 1 }).failed());
    try testing.expect((Facts{ .code = 1, .ms = 1 }).failed());
    try testing.expect((Facts{ .code = 0, .ms = 1, .stop = .cancel }).failed());
    try testing.expect((Facts{ .code = -1, .ms = 1, .shell_end = .unknown }).failed());
}
