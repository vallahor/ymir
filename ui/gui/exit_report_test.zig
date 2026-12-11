const std = @import("std");
const exit_report = @import("exit_report.zig");

const testing = std.testing;

/// A main that fails the way the app screen fails: an error from its body.
fn main_like() error{HostLost}!u8 {
    return error.HostLost;
}

test "exit report: an error from main writes its name to the given writer and exits 1" {
    var buffer: [1 << 16]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try testing.expectEqual(1, exit_report.exit_code(&writer, main_like(), @errorReturnTrace()));
    const written = writer.buffered();
    const end = std.mem.findScalar(u8, written, '\n') orelse return error.NoLine;
    try testing.expectEqualStrings("ymir: main returned error.HostLost", written[0..end]);
}

test "exit report: a main that returns a code writes nothing" {
    var buffer: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    const result: error{HostLost}!u8 = 2;
    try testing.expectEqual(2, exit_report.exit_code(&writer, result, null));
    try testing.expectEqual(0, writer.buffered().len);
}

test "exit report: a quit writes its reason once" {
    var buffer: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try exit_report.write_quit(&writer, .host_closing);
    try testing.expectEqualStrings("ymir: quit: host_closing\n", writer.buffered());
}
