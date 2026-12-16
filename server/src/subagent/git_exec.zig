//! Bounded git command execution helper shared across subagent and codemode modules.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const assert = std.debug.assert;

const GIT_OUTPUT_MAX = 1 << 20;
const GIT_TIMEOUT_MS = 10_000;
const GIT_ARGS_MAX = 8;

/// The output of one git command in `cwd`; null when it fails, does not start or takes too long.
pub fn git(
    arena: Allocator,
    io: Io,
    cwd: []const u8,
    args: []const []const u8,
) error{OutOfMemory}!?[]const u8 {
    var argv: [GIT_ARGS_MAX + 3][]const u8 = undefined;
    assert(args.len <= GIT_ARGS_MAX);
    argv[0..3].* = .{ "git", "-C", cwd };
    @memcpy(argv[3..][0..args.len], args);
    const timeout: Io.Timeout = .{ .duration = .{
        .raw = .fromMilliseconds(GIT_TIMEOUT_MS),
        .clock = .awake,
    } };
    const result = std.process.run(arena, io, .{
        .argv = argv[0 .. 3 + args.len],
        .stdout_limit = .limited(GIT_OUTPUT_MAX),
        .stderr_limit = .limited(GIT_OUTPUT_MAX),
        .timeout = timeout.toDeadline(io),
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => {
            // Keep the request: the task's next cancelation point sees it too.
            io.recancel();
            return null;
        },
        else => return null,
    };
    return if (result.term.eql(.success)) result.stdout else null;
}
