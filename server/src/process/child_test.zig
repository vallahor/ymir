const std = @import("std");
const builtin = @import("builtin");
const Child = @import("child.zig");
const Loop = @import("../loop/loop.zig");
const Event = Loop.Event;
const Options = Child.Options;
const Output = Child.Output;
const End = Child.End;
const StartFailure = Child.StartFailure;
const IS_WINDOWS = builtin.os.tag == .windows;

const testing = std.testing;
const SystemClock = @import("../clock.zig").SystemClock;

fn run_for_test(options: Options, timeout_ns: ?u64) !Output {
    var system: SystemClock = .init(testing.io);
    return Child.run(testing.allocator, testing.io, system.clock(), options, timeout_ns);
}

const TEST_ENV = [_][]const u8{"PATH=/usr/bin:/bin"};

/// A process that is gone answers kill(pid, 0) with ESRCH. An orphan is reaped by init
/// shortly after it dies, so this waits up to 2 s.
fn expect_process_gone(pid: std.c.pid_t) !void {
    var tries: u32 = 0;
    while (tries < 200) : (tries += 1) {
        if (std.c.kill(pid, @fromBackingInt(0)) < 0) return;
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.ProcessStillAlive;
}

fn first_line_pid(text: []const u8) !std.c.pid_t {
    const end = std.mem.findScalar(u8, text, '\n') orelse return error.NoPid;
    return std.fmt.parseInt(std.c.pid_t, text[0..end], 10);
}

// no reference test: the reference starts a session child on the accepting thread.
test "process child: a launched child does not hold an accepted client socket" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    const c = std.c;
    const sockets = @import("../loop/unix_socket.zig");
    const fd = @import("../loop/fd.zig");
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [128]u8 = undefined;
    const path = try std.mem.print(&path_buffer, ".zig-cache/tmp/{s}/s.sock", .{tmp.sub_path});
    const listener = try sockets.listen(path);
    defer fd.close(listener);
    const peer = try sockets.connect(path);
    defer fd.close(peer);
    var accepted = (try sockets.accept(listener)) orelse return error.NoAcceptedSocket;
    defer if (accepted >= 0) fd.close(accepted);
    const flags = c.fcntl(accepted, c.F.GETFD);
    try testing.expect(flags >= 0);
    try testing.expect(flags & c.FD_CLOEXEC != 0);

    const gate = try fd.stream_pair();
    defer fd.close_pair(gate);
    var clock: SystemClock = .init(io);
    var loop = try Loop.init(gpa, io, clock.clock(), .{});
    defer loop.deinit();
    const pid = Child.spawn_stdio(gpa, .{
        .argv = &.{"/bin/cat"},
        .env = &TEST_ENV,
        .stdio = .{ .in_out = gate[1] },
    }) orelse return error.ChildDidNotStart;
    var child: Child = undefined;
    child.adopt_stdio(gpa, &loop, 1, pid);
    defer child.deinit();
    try testing.expect(child.end == null);

    fd.close(accepted);
    accepted = -1;
    const timeout_ms: c_int = 5000;
    var poll_fd: [1]c.pollfd = .{.{ .fd = peer, .events = c.POLL.IN, .revents = 0 }};
    try testing.expectEqual(1, c.poll(&poll_fd, 1, timeout_ms));
    var byte: [1]u8 = undefined;
    try testing.expectEqual(0, c.read(peer, &byte, byte.len));

    // The child still has its own stream, so EOF did not come from its exit.
    try testing.expectEqual(1, c.write(gate[0], "x", 1));
    poll_fd[0] = .{ .fd = gate[0], .events = c.POLL.IN, .revents = 0 };
    try testing.expectEqual(1, c.poll(&poll_fd, 1, timeout_ms));
    try testing.expectEqual(1, c.read(gate[0], &byte, byte.len));
    try testing.expectEqualStrings("x", &byte);
}

test "process child: exit code, success and output" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    var output = try run_for_test(
        .{ .argv = &.{ "sh", "-c", "echo out; echo err >&2; exit 3" }, .env = &TEST_ENV },
        null,
    );
    defer output.deinit(testing.allocator);
    try testing.expectEqual(End{ .exited = 3 }, output.end);
    try testing.expect(!output.end.success());
    try testing.expect(!output.killed);
    try testing.expectEqualStrings("out\n", output.stdout);
    try testing.expectEqualStrings("err\n", output.stderr);
}

test "process child: the limits bind the child and what it starts" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    // A write past the file size bound fails (SIGXFSZ ends `head`); a smaller one passes.
    const script =
        "cd \"$1\" && head -c 4096 /dev/zero > small && head -c 2000000 /dev/zero > big; echo $?";
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(testing.io, &path_buffer);
    var output = try run_for_test(.{
        .argv = &.{ "/bin/sh", "-c", script, "sh", path_buffer[0..length] },
        .env = &TEST_ENV,
        .limits = .{ .file_size_bytes = 1 << 20 },
    }, null);
    defer output.deinit(testing.allocator);
    try testing.expect(output.end.success());
    try testing.expect(!std.mem.eql(u8, "0\n", output.stdout));
    const small = try tmp.dir.statFile(testing.io, "small", .{});
    try testing.expectEqual(@as(u64, 4096), small.size);
    const big = try tmp.dir.statFile(testing.io, "big", .{});
    try testing.expect(big.size <= 1 << 20);
}

test "process child: a signal is an end of its own, not an exit code" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    var output = try run_for_test(
        .{ .argv = &.{ "/bin/sh", "-c", "kill -9 $$" }, .env = &TEST_ENV },
        null,
    );
    defer output.deinit(testing.allocator);
    try testing.expectEqual(End{ .signaled = 9 }, output.end);
    try testing.expect(!output.end.success());
}

test "process child: a failed start is never an exit code" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    var missing = try run_for_test(.{ .argv = &.{"/nonexistent/program"}, .env = &TEST_ENV }, null);
    defer missing.deinit(testing.allocator);
    try testing.expectEqual(StartFailure.Reason.not_found, missing.end.failed_start.reason);
    try testing.expect(!missing.end.success());

    var not_in_path = try run_for_test(
        .{ .argv = &.{"ymir-no-such-program"}, .env = &TEST_ENV },
        null,
    );
    defer not_in_path.deinit(testing.allocator);
    try testing.expectEqual(StartFailure.Reason.not_found, not_in_path.end.failed_start.reason);

    var not_executable = try run_for_test(.{ .argv = &.{"/etc/hosts"}, .env = &TEST_ENV }, null);
    defer not_executable.deinit(testing.allocator);
    try testing.expectEqual(
        StartFailure.Reason.access_denied,
        not_executable.end.failed_start.reason,
    );

    var bad_cwd = try run_for_test(
        .{ .argv = &.{"/bin/pwd"}, .env = &TEST_ENV, .cwd = "/nonexistent" },
        null,
    );
    defer bad_cwd.deinit(testing.allocator);
    try testing.expectEqual(StartFailure.Reason.not_found, bad_cwd.end.failed_start.reason);

    var zero_byte = try run_for_test(
        .{ .argv = &.{ "/bin/echo", "a\x00b" }, .env = &TEST_ENV },
        null,
    );
    defer zero_byte.deinit(testing.allocator);
    try testing.expectEqual(StartFailure.Reason.bad_argument, zero_byte.end.failed_start.reason);

    var empty = try run_for_test(.{ .argv = &.{}, .env = &TEST_ENV }, null);
    defer empty.deinit(testing.allocator);
    try testing.expectEqual(StartFailure.Reason.bad_argument, empty.end.failed_start.reason);
}

test "process child: the child gets exactly the given environment and folder" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    var env = try run_for_test(
        .{ .argv = &.{"/usr/bin/env"}, .env = &.{ "A=1", "B=two words" } },
        null,
    );
    defer env.deinit(testing.allocator);
    try testing.expectEqual(End{ .exited = 0 }, env.end);
    try testing.expectEqualStrings("A=1\nB=two words\n", env.stdout);

    var cwd = try run_for_test(.{ .argv = &.{"/bin/pwd"}, .env = &TEST_ENV, .cwd = "/" }, null);
    defer cwd.deinit(testing.allocator);
    try testing.expectEqualStrings("/\n", cwd.stdout);
}

test "process child: the child reads the given stdin bytes, then the end of the stream" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    var output = try run_for_test(
        .{ .argv = &.{"/bin/cat"}, .env = &TEST_ENV, .stdin = "line 1\nline 2\n" },
        null,
    );
    defer output.deinit(testing.allocator);
    try testing.expectEqual(End{ .exited = 0 }, output.end);
    try testing.expectEqualStrings("line 1\nline 2\n", output.stdout);

    const too_big = try testing.allocator.alloc(u8, Child.STDIN_MAX + 1);
    defer testing.allocator.free(too_big);
    @memset(too_big, 'x');
    var refused = try run_for_test(
        .{ .argv = &.{"/bin/cat"}, .env = &TEST_ENV, .stdin = too_big },
        null,
    );
    defer refused.deinit(testing.allocator);
    try testing.expectEqual(StartFailure.Reason.bad_argument, refused.end.failed_start.reason);
}

test "process child: capture stops at its bound and counts the rest" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    var output = try run_for_test(.{
        .argv = &.{ "/bin/dd", "if=/dev/zero", "bs=1000", "count=100" },
        .env = &TEST_ENV,
        .capture_max = 4096,
    }, null);
    defer output.deinit(testing.allocator);
    try testing.expectEqual(End{ .exited = 0 }, output.end);
    try testing.expectEqual(@as(usize, 4096), output.stdout.len);
    try testing.expectEqual(@as(u64, 100_000), output.stdout_total);
}

test "process child: the run timeout kills the group" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    var output = try run_for_test(
        .{ .argv = &.{ "/bin/sleep", "10" }, .env = &TEST_ENV },
        50 * std.time.ns_per_ms,
    );
    defer output.deinit(testing.allocator);
    try testing.expect(output.timed_out);
    try testing.expect(output.killed);
    try testing.expectEqual(End{ .signaled = 9 }, output.end);
}

/// Starts `argv` on a loop, waits for the first stdout line (a pid), then calls `stop`.
fn run_and_stop(
    argv: []const []const u8,
    grace_ns: u64,
) !struct { end: End, killed: bool, grandchild: std.c.pid_t, pid: std.c.pid_t } {
    var system: SystemClock = .init(testing.io);
    var loop = try Loop.init(testing.allocator, testing.io, system.clock(), .{});
    defer loop.deinit();
    var child: Child = undefined;
    child.start(testing.allocator, &loop, .{ .argv = argv, .env = &TEST_ENV }, 10);
    defer child.deinit();
    var events: [8]Event = undefined;
    var cancelled = false;
    var rounds: u32 = 0;
    while (!child.done() and rounds < 1000) : (rounds += 1) {
        for (try loop.wait(&events, 5 * std.time.ns_per_s)) |ev| child.handle(ev);
        if (!cancelled and std.mem.findScalar(u8, child.stdout.data.items, '\n') != null) {
            child.cancel(grace_ns);
            cancelled = true;
        }
    }
    try testing.expect(child.done());
    return .{
        .end = child.end.?,
        .killed = child.killed,
        .grandchild = try first_line_pid(child.stdout.data.items),
        .pid = child.os.pid,
    };
}

test "process child: cancel ends the whole group" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    const result = try run_and_stop(
        &.{ "/bin/sh", "-c", "sleep 100 & echo $!; wait" },
        std.time.ns_per_s,
    );
    try testing.expectEqual(End{ .signaled = 15 }, result.end);
    try testing.expect(result.killed);
    try expect_process_gone(result.grandchild);
}

test "process child: a group that ignores the stop request is killed after the grace" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    const result = try run_and_stop(
        &.{ "/bin/sh", "-c", "trap '' TERM; sleep 100 & echo $!; wait" },
        100 * std.time.ns_per_ms,
    );
    try testing.expectEqual(End{ .signaled = 9 }, result.end);
    try expect_process_gone(result.grandchild);
}

test "process child: no zombie after reap, and nothing left in the group" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    var system: SystemClock = .init(testing.io);
    var loop = try Loop.init(testing.allocator, testing.io, system.clock(), .{});
    defer loop.deinit();
    var child: Child = undefined;
    // The program exits at once and leaves a background child in its group.
    child.start(
        testing.allocator,
        &loop,
        .{ .argv = &.{ "/bin/sh", "-c", "sleep 100 & echo $!" }, .env = &TEST_ENV },
        0,
    );
    defer child.deinit();
    var events: [8]Event = undefined;
    var rounds: u32 = 0;
    while (!child.done() and rounds < 1000) : (rounds += 1) {
        for (try loop.wait(&events, 5 * std.time.ns_per_s)) |ev| child.handle(ev);
    }
    try testing.expectEqual(End{ .exited = 0 }, child.end.?);
    var status: c_int = 0;
    try testing.expectEqual(
        @as(std.c.pid_t, -1),
        std.c.waitpid(child.os.pid, &status, std.c.W.NOHANG),
    );
    try testing.expectEqual(std.c.E.CHILD, std.c.errno(@as(c_int, -1)));
    try expect_process_gone(child.os.pid);
    try expect_process_gone(try first_line_pid(child.stdout.data.items));
}

test "process child: deinit of a running child kills and reaps it" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    var system: SystemClock = .init(testing.io);
    var loop = try Loop.init(testing.allocator, testing.io, system.clock(), .{});
    defer loop.deinit();
    var child: Child = undefined;
    child.start(
        testing.allocator,
        &loop,
        .{ .argv = &.{ "/bin/sleep", "100" }, .env = &TEST_ENV },
        0,
    );
    try testing.expect(child.end == null);
    const pid = child.os.pid;
    child.deinit();
    try expect_process_gone(pid);
}

test "process child: fast spawn starts a new session with exact cwd and fd3" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    const fd = @import("../loop/fd.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);

    // Default launch (no limits -> posix_spawnp fast path on Darwin) creates its own
    // session and process group (pid == pgid) and changes to `cwd`.
    var out = try run_for_test(.{
        .argv = &.{ "/bin/sh", "-c", "pwd; ps -o pid=,pgid= -p $$" },
        .env = &TEST_ENV,
        .cwd = dir,
    }, null);
    defer out.deinit(testing.allocator);
    try testing.expectEqual(End{ .exited = 0 }, out.end);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out.stdout, "\n"), '\n');
    try testing.expectEqualStrings(dir, lines.next().?);
    const ids_line = std.mem.trim(u8, lines.next().?, " \t");
    var cols = std.mem.tokenizeScalar(u8, ids_line, ' ');
    const child_pid = cols.next().?;
    const child_pgid = cols.next().?;
    try testing.expectEqualStrings(child_pid, child_pgid);

    // External stdio with fd 3 also works through the fast spawn path.
    const pair = try fd.stream_pair();
    defer fd.close(pair[0]);
    const extra = try fd.pipe_cloexec();
    defer fd.close(extra[0]);
    var system: SystemClock = .init(testing.io);
    var loop = try Loop.init(testing.allocator, testing.io, system.clock(), .{});
    defer loop.deinit();
    var child: Child = undefined;
    child.start(testing.allocator, &loop, .{
        .argv = &.{ "/bin/sh", "-c", "printf ok >&3" },
        .env = &TEST_ENV,
        .cwd = dir,
        .stdio = .{ .in_out = pair[1], .fd3 = extra[1] },
    }, 0);
    defer child.deinit();
    fd.close(pair[1]);
    fd.close(extra[1]);
    try testing.expect(child.end == null);
    var buf: [16]u8 = undefined;
    const n = std.c.read(extra[0], &buf, buf.len);
    try testing.expectEqual(@as(isize, 2), n);
    try testing.expectEqualStrings("ok", buf[0..2]);
}
