//! The process thread with a real bash: output, exit codes, the warm shell, time limits, cancels,
//! the spill file and background jobs; on macOS also the live sandbox and the network proxy.
//! Each case runs in a private temp folder with a private HOME.

const std = @import("std");
const builtin = @import("builtin");
const metric = @import("../metric.zig");
const testing = std.testing;
const Io = std.Io;
const Procs = @import("procs.zig");
const Child = @import("../process/root.zig").Child;
const guard = @import("../sandbox/guard.zig");
const profile_module = @import("../sandbox/profile.zig");
const Profile = profile_module;
const net = @import("../sandbox/net.zig");
const Proxy = @import("../sandbox/proxy.zig");
const SystemClock = @import("../clock.zig").SystemClock;
const FakeClock = @import("../clock.zig").FakeClock;
const paths = @import("../platform/paths.zig");
const secret_mask = @import("../agent/secret_mask.zig");
const proc_tree = @import("../process/proc_tree.zig");

const WAIT_NS = 20 * std.time.ns_per_s;
const BASH = "/bin/bash";

const Fixture = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    base: []const u8,
    root: []const u8,
    home: []const u8,
    spill: []const u8,
    env: []const []const u8,
    system: SystemClock,
    procs: Procs,
    secrets: ?*secret_mask.Known,
    no_stop: std.atomic.Value(bool) = .init(false),

    fn init(fixture: *Fixture) !void {
        const io = testing.io;
        fixture.system = .init(io);
        fixture.secrets = null;
        fixture.tmp = testing.tmpDir(.{});
        errdefer fixture.tmp.cleanup();
        fixture.arena_state = .init(testing.allocator);
        errdefer fixture.arena_state.deinit();
        const arena = fixture.arena_state.allocator();
        try fixture.tmp.dir.createDirPath(io, "root/locked");
        try fixture.tmp.dir.createDirPath(io, "home");
        fixture.base = try paths.real_path(
            arena,
            io,
            try fixture.tmp.dir.realPathFileAlloc(io, ".", arena),
        );
        fixture.root = try std.fs.path.join(arena, &.{ fixture.base, "root" });
        fixture.home = try std.fs.path.join(arena, &.{ fixture.base, "home" });
        fixture.spill = try std.fs.path.join(arena, &.{ fixture.base, "spill" });
        fixture.env = try arena.dupe(
            []const u8,
            &.{ "PATH=/usr/bin:/bin", try arena.print("HOME={s}", .{fixture.home}) },
        );
    }

    fn start(
        fixture: *Fixture,
        sandbox: guard.Guard,
        profiles: []const ?Profile,
        proxy: ?*Proxy,
    ) !void {
        try fixture.procs.start(.{
            .gpa = testing.allocator,
            .io = testing.io,
            .clock = fixture.system.clock(),
            .guard = sandbox,
            .profiles = profiles,
            .proxy = proxy,
            .root = fixture.root,
            .env = fixture.env,
            .spill_dir = fixture.spill,
            .secrets = fixture.secrets,
            .bash = BASH,
        });
    }

    fn deinit(fixture: *Fixture) void {
        fixture.procs.deinit();
        fixture.arena_state.deinit();
        fixture.tmp.cleanup();
    }

    fn run(fixture: *Fixture, request: Procs.Request) !Procs.Finished {
        const id = try fixture.procs.submit(request);
        try testing.expect(fixture.procs.wait(id, &fixture.no_stop, WAIT_NS, true));
        return fixture.procs.take(id, fixture.arena_state.allocator());
    }

    fn ready_pid(fixture: *Fixture, profile: u8) !i32 {
        for (0..500) |_| {
            fixture.procs.mutex.lockUncancelable(testing.io);
            const pid = for (&fixture.procs.slots) |*slot| {
                if (slot.phase == .warm and slot.profile == profile) break slot.pid.load(.acquire);
            } else 0;
            fixture.procs.mutex.unlock(testing.io);
            if (pid > 1) return pid;
            try testing.io.sleep(.fromMilliseconds(10), .awake);
        }
        return error.TestUnexpectedResult;
    }

    /// Waits until the thread keeps `count` warm shells.
    fn wait_warm(fixture: *Fixture, count: u32) !void {
        for (0..500) |_| {
            if (fixture.procs.warm_count() >= count) return;
            try testing.io.sleep(.fromMilliseconds(10), .awake);
        }
        return error.TestUnexpectedResult;
    }
};

const PLAIN: guard.Guard = .{ .kind = .passthrough, .available = false };

test "harness procs: output, exit code and the warm shell" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    try fixture.start(PLAIN, &.{null}, null);
    defer fixture.deinit();

    try fixture.wait_warm(1);
    const first = try fixture.run(.{ .command = "echo out; echo err >&2; pwd; exit 3" });
    try testing.expectEqual(@as(u32, 3), first.end.exited);
    try testing.expectEqual(Procs.Stop.none, first.stop);
    const expected = try fixture.arena_state.allocator().print("out\nerr\n{s}\n", .{fixture.root});
    try testing.expectEqualStrings(expected, first.output);
    try testing.expect(!first.cut);
    // The thread starts the next warm shell behind the call.
    try fixture.wait_warm(1);
    const second = try fixture.run(.{ .command = "true" });
    try testing.expect(second.end.success());
    try testing.expectEqualStrings("", second.output);
}

test "harness procs: cancel a sandboxed start while its ps setup is pending" {
    // skip: macOS-only test.
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    // Hold publication from the external setup until after the interrupted command ends.
    var pair: [2]i32 = undefined;
    try testing.expectEqual(0, std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &pair));
    defer @import("../loop/fd.zig").close(pair[0]);
    const sb: guard.Guard = .{ .available = true, .kind = .seatbelt, .ps_signal = pair[0] };
    try fixture.start(sb, &.{Profile{ .write_roots = &.{fixture.root} }}, null);
    defer fixture.deinit();
    defer @import("../loop/fd.zig").close(pair[1]);
    const id = try fixture.procs.submit(.{ .command = "echo dispatched > marker" });
    fixture.procs.cancel(id, .interrupt);
    try testing.expect(fixture.procs.wait(id, &fixture.no_stop, std.time.ns_per_s, false));
    const ended = try fixture.procs.take(id, fixture.arena_state.allocator());
    try testing.expectEqual(Procs.Stop.interrupt, ended.stop);
    const marker = fixture.tmp.dir.access(testing.io, "root/marker", .{});
    try testing.expectError(error.FileNotFound, marker);
}

const FakeSwitch = struct {
    on: bool,

    fn read(context: *anyopaque) bool {
        const fake: *FakeSwitch = @ptrCast(@alignCast(context));
        return fake.on;
    }
};

test "harness procs: the sandbox switch is asked at each command; off starts the command with no profile" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    // A profile this guard cannot apply: a sandboxed start is refused.
    var switch_state: FakeSwitch = .{ .on = true };
    try fixture.procs.start(.{
        .gpa = testing.allocator,
        .io = testing.io,
        .clock = fixture.system.clock(),
        .guard = PLAIN,
        .profiles = &.{Profile{ .write_roots = &.{fixture.root} }},
        .root = fixture.root,
        .env = fixture.env,
        .spill_dir = fixture.spill,
        .bash = BASH,
        .warm = false,
        .sandbox = .{ .context = &switch_state, .on_fn = FakeSwitch.read },
    });
    defer fixture.deinit();

    const refused = try fixture.run(.{ .command = "echo ran" });
    try testing.expect(!refused.end.success());
    try testing.expect(refused.missing.contains(.file_write));
    switch_state.on = false;
    const plain = try fixture.run(.{ .command = "echo ran" });
    try testing.expect(plain.end.success());
    try testing.expectEqualStrings("ran\n", plain.output);
    // On again: the next command is refused again.
    switch_state.on = true;
    const again = try fixture.run(.{ .command = "echo ran" });
    try testing.expect(!again.end.success());
}

test "harness procs: a plain slot refills with a profiled warm shell" {
    // skip: macOS-only test.
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const io = testing.io;
    const seatbelt = guard.detect(testing.allocator, io, .seatbelt);
    // skip: macOS Seatbelt sandbox-exec unavailable in this environment.
    if (!seatbelt.available) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.tmp.cleanup();
    defer fixture.arena_state.deinit();
    const profiles: []const ?Profile = &.{.{ .write_roots = &.{fixture.root} }};
    try fixture.start(seatbelt, profiles, null);
    defer fixture.procs.deinit();

    // A pooled shell of the profile is idle while a plain command runs.
    try fixture.wait_warm(1);
    const first = try fixture.run(.{ .command = "true", .streams = .split });
    try testing.expect(first.end.success());
    try fixture.wait_warm(1);
    const command = "printf '%s' plain > ../outside";
    const plain = try fixture.run(.{ .command = command, .plain = true });
    try testing.expect(plain.end.success());
    var bytes: [16]u8 = undefined;
    try testing.expectEqualStrings("plain", try fixture.tmp.dir.readFile(io, "outside", &bytes));
    try fixture.tmp.dir.deleteFile(io, "outside");

    // The environment refresh retires slot one's warm shell. The refill reuses slot zero.
    try fixture.procs.set_env(&.{.{ .name = "YMIR_PROBE", .value = "new" }});
    for (0..500) |_| {
        fixture.procs.mutex.lockUncancelable(io);
        const switched = fixture.procs.env_next == null;
        fixture.procs.mutex.unlock(io);
        if (switched) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.TestUnexpectedResult;
    try fixture.wait_warm(1);
    const confined = try fixture.run(.{ .command = command });
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(io, "outside", .{}));
    try testing.expect(!confined.end.success());
    try testing.expect(std.mem.find(u8, confined.output, "Operation not permitted") != null);
}

test "harness procs: retire a warm shell when the agent link changes" {
    // skip: macOS-only test.
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const io = testing.io;
    const sandbox = guard.detect(testing.allocator, io, .seatbelt);
    try testing.expect(sandbox.available);
    var f: Fixture = undefined;
    try f.init();
    defer f.tmp.cleanup();
    defer f.arena_state.deinit();
    const arena = f.arena_state.allocator();
    try f.tmp.dir.setPermissions(io, .fromMode(0o700));
    try f.tmp.dir.symLink(io, "old", "root/alias", .{});
    const alias = try std.fs.path.join(arena, &.{ f.root, "alias" });
    const profile = try Profile.build(arena, io, .{
        .write = &.{f.root},
        .sockets_deny = &.{alias},
        .net = .{ .mode = .on },
    });
    try f.start(sandbox, &.{profile}, null);
    defer f.procs.deinit();
    try f.wait_warm(1);
    try testing.expect((try f.run(.{ .command = "true" })).end.success());
    try f.wait_warm(1);
    const old_pid = blk: {
        f.procs.mutex.lockUncancelable(io);
        defer f.procs.mutex.unlock(io);
        for (&f.procs.slots) |*slot| {
            if (slot.phase == .warm) break :blk slot.pid.load(.acquire);
        }
        return error.TestUnexpectedResult;
    };
    try testing.expect(old_pid > 0);
    const unix = @import("../loop/unix_socket.zig");
    const path = try arena.print(".zig-cache/tmp/{s}/root/new", .{f.tmp.sub_path});
    const fd = try unix.listen(path);
    defer @import("../loop/fd.zig").close(fd);
    try f.tmp.dir.symLink(io, "new", "root/next", .{});
    try f.tmp.dir.rename("root/next", f.tmp.dir, "root/alias", io);
    const command = try arena.print("echo $$; test $$ != {d} || exit 1; ", .{old_pid});
    const run = try f.run(.{ .command = try std.mem.concat(arena, u8, &.{
        command,
        "/usr/bin/perl -MSocket -e 'socket(S, AF_UNIX, SOCK_STREAM, 0) or die $!; " ++
            "connect(S, sockaddr_un(\"alias\")) and exit 1; exit($!{EPERM} ? 0 : 2)'",
    }) });
    const pid = try std.fmt.parseInt(i32, std.mem.trimEnd(u8, run.output, "\n"), 10);
    try testing.expect(pid != old_pid);
    try testing.expect(run.end.success());
    try testing.expect(try unix.accept(fd) == null);
}

test "harness procs: a profile switch retires the previous idle shell" {
    // skip: macOS-only test.
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    try fixture.start(PLAIN, &.{ null, null }, null);
    defer fixture.deinit();
    fixture.no_stop = .init(false);
    const first = try fixture.run(.{ .profile = 1, .command = "export PREVIOUS=old; echo $$" });
    try testing.expect(first.end.success());
    const spare = try fixture.ready_pid(1);
    try testing.expect((try fixture.run(.{ .profile = 0, .command = ":" })).end.success());
    for (0..100) |_| {
        if (std.c.errno(std.c.kill(spare, @fromBackingInt(0))) == .SRCH) break;
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    } else return error.TestUnexpectedResult;
    const back = try fixture.run(.{ .profile = 1, .command = "test -z \"$PREVIOUS\" && echo $$" });
    try testing.expect(back.end.success());
    try testing.expect(!std.mem.eql(u8, first.output, back.output));
}

test "harness procs: a pooled shell serves its profile again and never another profile" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    try fixture.start(PLAIN, &.{ null, null }, null);
    defer fixture.deinit();
    const first = try fixture.run(.{ .command = "echo $$", .streams = .split });
    for (0..50) |_| {
        const again = try fixture.run(.{ .command = "echo $$", .streams = .split });
        try testing.expectEqualStrings(first.output, again.output);
    }
    const other = try fixture.run(.{ .profile = 1, .command = "echo $$", .streams = .split });
    try testing.expect(other.end.success());
    try testing.expect(!std.mem.eql(u8, first.output, other.output));
    const back = try fixture.run(.{ .command = "echo $$", .streams = .split });
    try testing.expect(!std.mem.eql(u8, other.output, back.output));
}

test "harness procs: a pooled shell stays after a timeout and goes after a background job" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    try fixture.start(PLAIN, &.{null}, null);
    defer fixture.deinit();
    const first = try fixture.run(.{ .command = "echo $$", .streams = .split });
    const slow = try fixture.run(.{
        .command = "sleep 30",
        .streams = .split,
        .timeout_ns = 300 * std.time.ns_per_ms,
    });
    try testing.expectEqual(Procs.Stop.timeout, slow.stop);
    const kept = try fixture.run(.{ .command = "echo $$", .streams = .split });
    try testing.expectEqualStrings(first.output, kept.output);
    const left = try fixture.run(.{ .command = "sleep 100 & echo $$", .streams = .split });
    try testing.expectEqualStrings(first.output, left.output);
    const next = try fixture.run(.{ .command = "echo $$", .streams = .split });
    try testing.expect(!std.mem.eql(u8, first.output, next.output));
    const sub = try fixture.run(.{ .command = "mkdir -p sub && cd sub && echo $$", .streams = .split });
    try testing.expect(std.mem.endsWith(u8, sub.cwd, "/sub"));
    try testing.expectEqualStrings(next.output, sub.output);
}

test "harness procs: a pooled shell drops only whole setpgid lines of bash in any reads" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const line = "/bin/bash: child setpgid (1 to 1): Operation not permitted";
    const Case = struct { command: []const u8, err: []const u8 };
    const cases = [_]Case{
        // The line comes in two reads.
        .{
            .command = "printf '/bin/bash: child setp' >&2; sleep 0.1; " ++
                "printf 'gid (1 to 1): Operation not permitted\\nreal\\n' >&2",
            .err = "real\n",
        },
        // The first occurrence does not start a line; the next line is whole.
        .{
            .command = "printf 'x " ++ line ++ "\\n" ++ line ++ "\\nreal\\n' >&2",
            .err = "x " ++ line ++ "\nreal\n",
        },
        // A read that starts mid-line.
        .{
            .command = "printf 'x ' >&2; sleep 0.1; printf '" ++ line ++ "\\n' >&2",
            .err = "x " ++ line ++ "\n",
        },
        // The last line has no newline.
        .{ .command = "printf 'a\\n" ++ line ++ "' >&2", .err = "a\n" },
    };
    var fixture: Fixture = undefined;
    try fixture.init();
    try fixture.start(PLAIN, &.{null}, null);
    defer fixture.deinit();
    for (cases) |case| {
        try fixture.wait_warm(1);
        const done = try fixture.run(.{ .command = case.command, .streams = .split });
        try testing.expectEqualStrings(case.err, done.err.output);
    }
}

test "harness procs: a pooled shell that ends with no stderr marker keeps its held stderr" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const note = "/bin/bash: child setpgid (5 to 5): Operation not permitted";
    const Case = struct { command: []const u8, err: []const u8, timeout_ms: u64 = 0 };
    const cases = [_]Case{
        // The shell dies during the command: the line start can still begin a note.
        .{ .command = "printf '/bin/bash: c' >&2; kill -9 $$", .err = "/bin/bash: c" },
        .{ .command = "printf '/bin' >&2; kill -9 $$", .err = "/bin" },
        // A whole note with no newline still goes.
        .{ .command = "printf 'a\\n" ++ note ++ "' >&2; kill -9 $$", .err = "a\n" },
        // No markers within the grace after the timeout: the shell is replaced.
        .{
            .command = "printf '/bin/bash: c' >&2; kill -STOP $$; sleep 30",
            .err = "/bin/bash: c",
            .timeout_ms = 300,
        },
    };
    var fixture: Fixture = undefined;
    try fixture.init();
    try fixture.start(PLAIN, &.{null}, null);
    defer fixture.deinit();
    for (cases) |case| {
        try fixture.wait_warm(1);
        const done = try fixture.run(.{
            .command = case.command,
            .streams = .split,
            .timeout_ns = case.timeout_ms * std.time.ns_per_ms,
        });
        try testing.expectEqualStrings(case.err, done.err.output);
    }
}

/// A child that leaves the shell's session, waits and writes `late` to stdout and stderr.
const SETSID_LATE = "perl -MPOSIX -e 'POSIX::setsid(); sleep 1; " ++
    "print STDOUT \"late\\n\"; print STDERR \"late\\n\"'";

test "harness procs: a writer that left the session retires its pooled shell" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // It holds both streams, then stdout only, then stderr only.
    const commands = [_][]const u8{
        SETSID_LATE ++ " & sleep 0.3; echo $$",
        SETSID_LATE ++ " 2>/dev/null & sleep 0.3; echo $$",
        SETSID_LATE ++ " >/dev/null & sleep 0.3; echo $$",
    };
    for (commands) |command| {
        var fixture: Fixture = undefined;
        try fixture.init();
        try fixture.start(PLAIN, &.{null}, null);
        defer fixture.deinit();
        const first = try fixture.run(.{ .command = "echo $$", .streams = .split });
        const left = try fixture.run(.{ .command = command, .streams = .split });
        try testing.expectEqualStrings(first.output, left.output);
        const next = try fixture.run(.{ .command = "sleep 1.5; echo $$", .streams = .split });
        try testing.expect(!std.mem.eql(u8, first.output, next.output));
        try testing.expect(std.mem.find(u8, next.output, "late") == null);
        try testing.expectEqualStrings("", next.err.output);
    }
}

test "harness procs: a timeout or a cancel kills a writer that left the session" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    for ([_]Procs.Stop{ .timeout, .interrupt }) |stop| {
        var fixture: Fixture = undefined;
        try fixture.init();
        try fixture.start(PLAIN, &.{null}, null);
        defer fixture.deinit();
        const arena = fixture.arena_state.allocator();
        const timeout_ms: u64 = if (stop == .timeout) 600 else 20_000;
        const id = try fixture.procs.submit(.{
            .command = SETSID_LATE ++ " & sleep 0.3; echo ready; sleep 30",
            .streams = .split,
            .timeout_ns = timeout_ms * std.time.ns_per_ms,
        });
        if (stop == .interrupt) {
            for (0..500) |_| {
                const peek = try fixture.procs.peek(id, arena);
                if (std.mem.endsWith(u8, peek.tail, "ready\n")) break;
                try testing.io.sleep(.fromMilliseconds(10), .awake);
            } else return error.TestUnexpectedResult;
            fixture.procs.cancel(id, .interrupt);
        }
        try testing.expect(fixture.procs.wait(id, &fixture.no_stop, WAIT_NS, true));
        const ended = try fixture.procs.take(id, arena);
        try testing.expectEqual(stop, ended.stop);
        const next = try fixture.run(.{ .command = "sleep 1.5; echo next", .streams = .split });
        try testing.expectEqualStrings("next\n", next.output);
        try testing.expectEqualStrings("", next.err.output);
    }
}

test "harness procs: a warm shell cannot grant another profile its write access" {
    // skip: macOS-only test.
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const io = testing.io;
    const seatbelt = guard.detect(testing.allocator, io, .seatbelt);
    // skip: macOS Seatbelt sandbox-exec unavailable in this environment.
    if (!seatbelt.available) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.tmp.cleanup();
    defer fixture.arena_state.deinit();
    try fixture.start(seatbelt, &.{
        .{ .write_roots = &.{fixture.root} },
        .{ .write_roots = &.{fixture.home} },
    }, null);
    defer fixture.procs.deinit();
    var retired = try fixture.ready_pid(0);
    for ([_]u8{ 1, 0, 1 }) |profile| {
        const call = try fixture.run(.{ .profile = profile, .command = "echo ok > probe" });
        const ready = try fixture.ready_pid(profile);
        try testing.expect(ready != retired);
        for (0..500) |_| {
            if (std.c.errno(std.c.kill(retired, @fromBackingInt(0))) == .SRCH) break;
            try io.sleep(.fromMilliseconds(10), .awake);
        } else return error.TestUnexpectedResult;
        retired = ready;
        if (profile == 0) {
            try testing.expect(call.end.success());
            var bytes: [8]u8 = undefined;
            const written = try fixture.tmp.dir.readFile(io, "root/probe", &bytes);
            try testing.expectEqualStrings("ok\n", written);
            try fixture.tmp.dir.deleteFile(io, "root/probe");
        } else {
            try testing.expect(!call.end.success());
            try testing.expect(std.mem.find(u8, call.output, "Operation not permitted") != null);
            try testing.expectError(
                error.FileNotFound,
                fixture.tmp.dir.access(io, "root/probe", .{}),
            );
        }
    }
}

test "harness procs: a new environment reaches the next shell; the warm shell of the old one goes" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    try fixture.start(PLAIN, &.{null}, null);
    defer fixture.deinit();

    try fixture.wait_warm(1);
    try fixture.procs.set_env(
        &.{ .{ .name = "YMIR_PROBE", .value = "a" }, .{ .name = "HOME", .value = null } },
    );
    try testing.expectEqualStrings("a", fixture.procs.env_get("YMIR_PROBE").?);
    try testing.expect(fixture.procs.env_get("HOME") == null);
    const set = try fixture.run(.{ .command = "echo \"$YMIR_PROBE ${HOME-unset}\"" });
    try testing.expectEqualStrings("a unset\n", set.output);
    // A later change keeps the earlier ones; null unsets.
    try fixture.procs.set_env(&.{.{ .name = "YMIR_PROBE", .value = null }});
    const unset = try fixture.run(.{ .command = "echo \"${YMIR_PROBE-unset} ${PATH:+path}\"" });
    try testing.expectEqualStrings("unset path\n", unset.output);
}

fn run_fresh_editor_probe(fixture: *Fixture, command: []const u8) !Procs.Finished {
    try fixture.wait_warm(2);
    var held: [Procs.SLOTS_MAX]Procs.SlotId = undefined;
    var count: u32 = 0;
    defer for (held[0..count]) |id| fixture.procs.cancel(id, .interrupt);
    for (&held) |*id| {
        id.* = try fixture.procs.submit(.{
            .command = "sleep 40",
            .streams = .split,
            .keep_group = true,
        });
        count += 1;
    }
    const result = try fixture.run(.{
        .command = command,
        .timeout_ns = WAIT_NS,
        .streams = .split,
        .keep_group = true,
    });
    const arena = fixture.arena_state.allocator();
    for (held) |id| fixture.procs.cancel(id, .interrupt);
    for (held) |id| {
        try testing.expect(fixture.procs.wait(id, &fixture.no_stop, WAIT_NS, true));
        _ = try fixture.procs.take(id, arena);
    }
    count = 0;
    try testing.expect(result.fresh);
    return result;
}

// reference: src/harness/pool_env_test.odin:14
test "harness procs: warm and fresh shells do not wait for an editor" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var fixture: Fixture = undefined;
    try fixture.init();
    try fixture.start(PLAIN, &.{null}, null);
    defer fixture.deinit();
    const commit = "git init -q . && git -c user.name=t -c user.email=t@t.invalid " ++
        "-c core.editor=vi commit -q --allow-empty; echo code=$?";
    const env = "echo $GIT_EDITOR $EDITOR $VISUAL $PAGER $GIT_PAGER $GIT_TERMINAL_PROMPT; " ++
        "EDITOR=mine; echo $EDITOR";
    const start = Io.Timestamp.now(io, .awake);
    try fixture.wait_warm(1);
    const warm = try fixture.run(.{ .command = commit, .timeout_ns = WAIT_NS, .streams = .split });
    try testing.expect(!warm.fresh);
    try testing.expect(std.mem.find(u8, warm.output, "code=1") != null);
    try testing.expect(std.mem.find(u8, warm.err.output, "empty commit message") != null);
    const fresh = try run_fresh_editor_probe(&fixture, commit);
    try testing.expectEqual(Procs.Stop.none, fresh.stop);
    try testing.expect(std.mem.find(u8, fresh.output, "code=1") != null);
    try testing.expect(std.mem.find(u8, fresh.output, "empty commit message") != null);
    try testing.expect(start.untilNow(io, .awake).toNanoseconds() < 10 * std.time.ns_per_s);
    try fixture.wait_warm(1);
    const warm_env = try fixture.run(.{
        .command = env,
        .timeout_ns = 10 * std.time.ns_per_s,
        .streams = .split,
    });
    try testing.expectEqualStrings("true true true cat cat 0\nmine\n", warm_env.output);
    const fresh_env = try run_fresh_editor_probe(&fixture, env);
    try testing.expectEqualStrings("true true true cat cat 0\nmine\n", fresh_env.output);
}

test "harness procs: a time limit, an interrupt and a missing program" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    try fixture.start(PLAIN, &.{null}, null);
    defer fixture.deinit();

    const timed = try fixture.run(
        .{ .command = "echo before; sleep 30", .timeout_ns = 200 * std.time.ns_per_ms },
    );
    try testing.expectEqual(Procs.Stop.timeout, timed.stop);
    try testing.expect(timed.end == .signaled);
    try testing.expectEqualStrings("before\n", timed.output);

    var stop: std.atomic.Value(bool) = .init(true);
    const id = try fixture.procs.submit(.{ .command = "sleep 30" });
    try testing.expect(fixture.procs.wait(id, &stop, WAIT_NS, true));
    const interrupted = try fixture.procs.take(id, fixture.arena_state.allocator());
    try testing.expectEqual(Procs.Stop.interrupt, interrupted.stop);

    const missing = try fixture.run(.{ .command = "no-such-program-ymir" });
    try testing.expectEqual(@as(u32, 127), missing.end.exited);
}

fn advance_later(fake: *FakeClock, ns: u64) void {
    testing.io.sleep(.fromMilliseconds(100), .awake) catch {};
    fake.advance_ns(ns);
}

test "harness procs: a wait with no limit gives up at WAIT_NS_MAX and kills the command" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    var fake: FakeClock = .{};
    try fixture.procs.start(.{
        .gpa = testing.allocator,
        .io = testing.io,
        .clock = fake.clock(),
        .guard = PLAIN,
        .profiles = &.{null},
        .root = fixture.root,
        .env = fixture.env,
        .spill_dir = fixture.spill,
        .bash = BASH,
    });
    defer fixture.deinit();

    const id = try fixture.procs.submit(.{ .command = "sleep 30" });
    // One nanosecond short of the ceiling the wait goes on; at it, the wait gives up.
    const setter = try std.Thread.spawn(.{}, advance_later, .{ &fake, Procs.WAIT_NS_MAX - 1 });
    const early = fixture.procs.wait(id, &fixture.no_stop, 300 * std.time.ns_per_ms, false);
    setter.join();
    try testing.expect(!early);
    const ceiling = try std.Thread.spawn(.{}, advance_later, .{ &fake, Procs.WAIT_NS_MAX });
    try testing.expect(!fixture.procs.wait(id, &fixture.no_stop, null, true));
    ceiling.join();
    // The ceiling asked a kill: the command ends (the fake clock no longer moves).
    try testing.expect(fixture.procs.wait(id, &fixture.no_stop, null, true));
    const killed = try fixture.procs.take(id, fixture.arena_state.allocator());
    try testing.expectEqual(Procs.Stop.kill, killed.stop);
}

test "harness procs: a long output goes to a spill file with its tail in memory" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    try fixture.start(PLAIN, &.{null}, null);
    defer fixture.deinit();

    const lines = 40_000;
    const result = try fixture.run(.{ .command = std.fmt.comptimePrint("seq 1 {d}", .{lines}) });
    try testing.expect(result.end.success());
    try testing.expect(result.cut);
    try testing.expect(result.total > Procs.HEAD_MAX);
    try testing.expect(std.mem.endsWith(u8, result.output, "39999\n40000\n"));
    try testing.expect(result.spill.len > 0);
    const spilled = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        result.spill,
        testing.allocator,
        .limited(1 << 20),
    );
    defer testing.allocator.free(spilled);
    try testing.expectEqual(result.total, spilled.len);
    try testing.expect(std.mem.startsWith(u8, spilled, "1\n2\n3\n"));
}

test "harness procs: a spill file is open to its owner only (0600)" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    try fixture.start(PLAIN, &.{null}, null);
    defer fixture.deinit();

    const result = try fixture.run(.{ .command = "seq 1 40000" });
    try testing.expect(result.spill.len > 0);
    const stat = try Io.Dir.cwd().statFile(testing.io, result.spill, .{});
    try testing.expectEqual(0o600, stat.permissions.toMode() & 0o777);
}

test "harness procs: the spill file holds the output with its secrets masked, one split between reads too" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var known: secret_mask.Known = .{};
    defer known.deinit(testing.allocator);
    try known.add(testing.allocator, "hunter2" ++ "xyz", "my_key");
    known.sort();
    var fixture: Fixture = undefined;
    try fixture.init();
    fixture.secrets = &known;
    try fixture.start(PLAIN, &.{null}, null);
    defer fixture.deinit();

    // The first secrets go to the head, then to the file when it opens; the last token comes
    // in two writes after the head is full.
    const result = try fixture.run(.{ .command = "printf 'hunter2''xyz ghp''_ab12ab12ab12ab12ab1" ++
        "2\\n'; seq 1 40000; printf 'ghp'; sleep 0.2; printf '_ab12ab12ab12ab12ab12 end\\n'" });
    try testing.expect(result.end.success());
    try testing.expect(result.spill.len > 0);
    const spilled = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        result.spill,
        testing.allocator,
        .limited(1 << 20),
    );
    defer testing.allocator.free(spilled);
    try testing.expect(
        std.mem.startsWith(u8, spilled, "[secret: my_key] [secret: github_token]\n1\n2\n"),
    );
    try testing.expect(std.mem.endsWith(u8, spilled, "40000\n[secret: github_token] end\n"));
}

test "harness procs: a split command's spill file masks stderr's secrets, its last bytes too" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var known: secret_mask.Known = .{};
    defer known.deinit(testing.allocator);
    try known.add(testing.allocator, "hunter2" ++ "xyz", "my_key");
    known.sort();
    var fixture: Fixture = undefined;
    try fixture.init();
    fixture.secrets = &known;
    try fixture.start(PLAIN, &.{null}, null);
    defer fixture.deinit();

    // The secret ends stderr: its mask holds it until the stream ends.
    const result = try fixture.run(
        .{ .command = "echo out; seq 1 30000 >&2; printf 'hunter2''xyz' >&2", .streams = .split },
    );
    try testing.expect(result.err.cut);
    try testing.expect(result.spill.len > 0);
    const spilled = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        result.spill,
        testing.allocator,
        .limited(1 << 20),
    );
    defer testing.allocator.free(spilled);
    try testing.expect(std.mem.startsWith(u8, spilled, "out\n[stderr]\n1\n2\n"));
    try testing.expect(std.mem.endsWith(u8, spilled, "30000\n[secret: my_key]"));
}

test "harness procs: split streams keep stderr apart in order; merged keeps the write order" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    try fixture.start(PLAIN, &.{null}, null);
    defer fixture.deinit();

    const command = "echo out1; echo err1 >&2; echo out2; echo err2 >&2";
    const split = try fixture.run(.{ .command = command, .streams = .split });
    try testing.expectEqualStrings("out1\nout2\n", split.output);
    try testing.expectEqualStrings("err1\nerr2\n", split.err.output);
    try testing.expectEqual(@as(u64, 10), split.err.total);
    try testing.expectEqual(@as(u64, 2), split.err.newlines);
    try testing.expect(!split.cut);
    try testing.expect(!split.err.cut);
    try testing.expectEqualStrings("", split.spill);
    const merged = try fixture.run(.{ .command = command });
    try testing.expectEqualStrings("out1\nerr1\nout2\nerr2\n", merged.output);
    try testing.expectEqual(@as(u64, 0), merged.err.total);
}

test "harness procs: a split command's error names its line as a new reference pool shell" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    try fixture.start(PLAIN, &.{null}, null);
    defer fixture.deinit();

    // One pooled shell counts its stdin lines: line 6, then line 18 for an error on line 3 of
    // three lines, then 24. $LINENO counts the same.
    const one = try fixture.run(.{ .command = "echo x > /ymir-none/f", .streams = .split });
    try testing.expect(std.mem.endsWith(
        u8,
        one.err.output,
        ": line 6: /ymir-none/f: No such file or directory\n",
    ));
    const three = try fixture.run(
        .{ .command = "echo 1\necho 2\necho x > /ymir-none/f", .streams = .split },
    );
    try testing.expectEqualStrings("1\n2\n", three.output);
    try testing.expect(std.mem.endsWith(
        u8,
        three.err.output,
        ": line 18: /ymir-none/f: No such file or directory\n",
    ));
    const line = try fixture.run(.{ .command = "echo $LINENO", .streams = .split });
    try testing.expectEqualStrings("24\n", line.output);
}

test "harness procs: split streams past HEAD_MAX are cut; the spill file holds stdout, [stderr], stderr" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    try fixture.start(PLAIN, &.{null}, null);
    defer fixture.deinit();

    // Both streams past HEAD_MAX: each keeps its head and its tail.
    const both = try fixture.run(
        .{ .command = "seq 1 30000; seq 50001 80000 >&2", .streams = .split },
    );
    try testing.expect(both.cut);
    try testing.expect(both.err.cut);
    try testing.expect(both.total > Procs.HEAD_MAX);
    try testing.expect(both.err.total > Procs.HEAD_MAX);
    try testing.expectEqual(@as(usize, Procs.HEAD_MAX), both.head.len);
    try testing.expectEqual(@as(usize, Procs.HEAD_MAX), both.err.head.len);
    try testing.expect(std.mem.startsWith(u8, both.head, "1\n2\n"));
    try testing.expect(std.mem.endsWith(u8, both.output, "29999\n30000\n"));
    try testing.expect(std.mem.startsWith(u8, both.err.head, "50001\n"));
    try testing.expect(std.mem.endsWith(u8, both.err.output, "79999\n80000\n"));
    try testing.expect(both.output.len <= Procs.TAIL_MAX);
    try testing.expect(both.err.output.len <= Procs.TAIL_MAX);
    try testing.expect(both.spill.len > 0);
    const spilled = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        both.spill,
        testing.allocator,
        .limited(1 << 20),
    );
    defer testing.allocator.free(spilled);
    try testing.expectEqual(both.total + "[stderr]\n".len + both.err.total, spilled.len);
    try testing.expect(std.mem.startsWith(u8, spilled, "1\n2\n"));
    try testing.expect(std.mem.find(u8, spilled, "29999\n30000\n[stderr]\n50001\n") != null);
    try testing.expect(std.mem.endsWith(u8, spilled, "79999\n80000\n"));
    // stderr's own spill file is gone: one file per command.
    var files: u32 = 0;
    var folder = try Io.Dir.cwd().openDir(testing.io, fixture.spill, .{ .iterate = true });
    defer folder.close(testing.io);
    var entries = folder.iterate();
    while (try entries.next(testing.io)) |_| files += 1;
    try testing.expectEqual(@as(u32, 1), files);

    // Only stderr past HEAD_MAX: stdout stays whole, the spill file still starts with it, and a
    // line end comes before [stderr] when stdout has none.
    const err_only = try fixture.run(
        .{ .command = "printf out; seq 1 30000 >&2", .streams = .split },
    );
    try testing.expect(!err_only.cut);
    try testing.expectEqualStrings("out", err_only.output);
    try testing.expect(err_only.err.cut);
    try testing.expect(err_only.spill.len > 0);
    const err_spilled = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        err_only.spill,
        testing.allocator,
        .limited(1 << 20),
    );
    defer testing.allocator.free(err_spilled);
    try testing.expect(std.mem.startsWith(u8, err_spilled, "out\n[stderr]\n1\n2\n"));
    try testing.expectEqual(3 + "\n[stderr]\n".len + err_only.err.total, err_spilled.len);
}

test "harness procs: the shell reports the folder the command ended in" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    try fixture.start(PLAIN, &.{null}, null);
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();

    const stayed = try fixture.run(.{ .command = "true", .streams = .split });
    try testing.expectEqualStrings(fixture.root, stayed.cwd);
    const moved = try fixture.run(.{ .command = "cd locked; exit 3", .streams = .split });
    try testing.expectEqual(@as(u32, 3), moved.end.exited);
    try testing.expectEqualStrings(
        try std.fs.path.join(arena, &.{ fixture.root, "locked" }),
        moved.cwd,
    );
    // The command cannot write the channel: fd 3 is closed for it.
    const forged = try fixture.run(.{ .command = "echo /forged >&3", .streams = .split });
    try testing.expect(!forged.end.success());
    try testing.expectEqualStrings(fixture.root, forged.cwd);
    try testing.expect(std.mem.find(u8, forged.err.output, "Bad file descriptor") != null);
    // A command that removes the exit trap leaves the folder unknown.
    const untrapped = try fixture.run(.{ .command = "trap - EXIT; cd /", .streams = .split });
    try testing.expect(untrapped.end.success());
    try testing.expectEqualStrings("", untrapped.cwd);
}

test "harness procs: a direct job keeps no relative capture" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    try fixture.start(PLAIN, &.{null}, null);
    defer fixture.deinit();
    const result = try fixture.run(.{
        .command = "printf '%0100000d' 0",
        .job = true,
        .direct = true,
    });
    try testing.expect(result.end.success());
    try testing.expectEqual(100000, result.total);
    const clean = result.clean orelse return error.MissingCleanCapture;
    try testing.expect(clean.display == null);
}

test "harness procs: a background job runs in its own group and can be ended" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    try fixture.start(PLAIN, &.{null}, null);
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();

    // Ask the job itself. Field 5 of Linux stat is the process group. The comm field
    // can contain spaces and ')', so start after its last closing parenthesis.
    const facts = switch (builtin.os.tag) {
        .linux =>
        \\read -r -n 4096 stat < /proc/$$/stat || exit 1
        \\read -r state parent group rest <<< "${stat##*) }"
        \\echo "$group"
        ,
        else => "ps -o pgid= -p $$",
    };
    const command = facts ++ "\necho $$; sleep 30";
    const id = try fixture.procs.submit(.{ .command = command, .job = true });
    const number = fixture.procs.job_number(id);
    try testing.expect(number > 0);
    try testing.expectEqual(@as(?Procs.Job, .{ .slot = id }), fixture.procs.find_job(number));
    try testing.expect(!fixture.procs.wait(id, &fixture.no_stop, 300 * std.time.ns_per_ms, false));
    const peek = try fixture.procs.peek(id, arena);
    try testing.expect(peek.running);
    var it = std.mem.tokenizeAny(u8, peek.tail, " \t\n");
    const group = try std.fmt.parseInt(u32, it.next() orelse return error.NoGroup, 10);
    const pid = try std.fmt.parseInt(u32, it.next() orelse return error.NoPid, 10);
    try testing.expect(group > 0);
    try testing.expectEqual(pid, group);
    try testing.expect(it.next() == null);

    fixture.procs.cancel(id, .kill);
    try testing.expect(fixture.procs.wait(id, &fixture.no_stop, WAIT_NS, false));
    const ended = try fixture.procs.take(id, arena);
    try testing.expectEqual(Procs.Stop.kill, ended.stop);
    try testing.expect(ended.end == .signaled);
    try testing.expectEqual(@as(?Procs.Job, null), fixture.procs.find_job(number));
}

test "harness procs: a job's child is in the process list with the job's number" {
    // skip: requires a process list (macOS or Linux).
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    try fixture.start(PLAIN, &.{null}, null);
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    // The job starts a child and prints its own pid, then the child's.
    const id = try fixture.procs.submit(.{ .command = "sleep 47 & echo $$ $!; wait", .job = true });
    const number = fixture.procs.job_number(id);
    var shell: i32 = 0;
    var child: i32 = 0;
    for (0..500) |_| {
        const peek = try fixture.procs.peek(id, arena);
        if (std.mem.endsWith(u8, peek.tail, "\n")) {
            var it = std.mem.tokenizeAny(u8, peek.tail, " \n");
            shell = try std.fmt.parseInt(i32, it.next() orelse return error.NoPid, 10);
            child = try std.fmt.parseInt(i32, it.next() orelse return error.NoPid, 10);
            break;
        }
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    try testing.expect(child > 0);
    var roots_buffer: [Procs.SLOTS_MAX]proc_tree.JobRoot = undefined;
    const roots = fixture.procs.job_roots(&roots_buffer);
    try testing.expectEqual(1, roots.len);
    try testing.expectEqual(proc_tree.JobRoot{ .pid = shell, .job = number }, roots[0]);
    const processes = try proc_tree.snapshot(testing.io, arena);
    const jobs = try proc_tree.tag_jobs(arena, processes, roots);
    var found = false;
    for (processes, jobs) |process, job| {
        if (process.pid == child) {
            try testing.expectEqual(shell, process.parent);
            try testing.expectEqual(@as(?u32, number), job);
            try testing.expect(process.started_s > 0);
            try testing.expect(process.command.len > 0);
            found = true;
        } else if (process.pid == shell) {
            try testing.expectEqual(@as(?u32, number), job);
        } else if (process.pid == std.c.getpid()) {
            try testing.expectEqual(@as(?u32, null), job);
        }
    }
    try testing.expect(found);
    fixture.procs.cancel(id, .kill);
    try testing.expect(fixture.procs.wait(id, &fixture.no_stop, WAIT_NS, false));
    _ = try fixture.procs.take(id, arena);
}

fn start_plain(fixture: *Fixture, warm: bool) !void {
    try fixture.procs.start(.{
        .gpa = testing.allocator,
        .io = testing.io,
        .clock = fixture.system.clock(),
        .guard = PLAIN,
        .profiles = &.{null},
        .root = fixture.root,
        .env = fixture.env,
        .spill_dir = fixture.spill,
        .bash = BASH,
        .warm = warm,
    });
}

/// Whether process `pid` ends within about two seconds, asked through a new command.
fn ends_soon(fixture: *Fixture, pid: u32) !bool {
    return ends_soon_in(&fixture.procs, fixture.arena_state.allocator(), pid);
}

fn ends_soon_in(procs: *Procs, arena: std.mem.Allocator, pid: u32) !bool {
    const probe = try arena.print("kill -0 {d} 2>/dev/null && echo alive || echo gone", .{pid});
    for (0..100) |_| {
        const result = try run_in(procs, arena, probe);
        if (std.mem.eql(u8, result.output, "gone\n")) return true;
        try testing.io.sleep(.fromMilliseconds(20), .awake);
    }
    _ = try run_in(procs, arena, try arena.print("kill -9 {d}", .{pid}));
    return false;
}

fn run_in(procs: *Procs, arena: std.mem.Allocator, command: []const u8) !Procs.Finished {
    var no_stop: std.atomic.Value(bool) = .init(false);
    const id = try procs.submit(.{ .command = command });
    try testing.expect(procs.wait(id, &no_stop, WAIT_NS, true));
    return procs.take(id, arena);
}

/// The pid a job prints first (`echo $$` on its first line).
fn job_pid(procs: *Procs, arena: std.mem.Allocator, id: Procs.SlotId) !u32 {
    for (0..500) |_| {
        const peek = try procs.peek(id, arena);
        if (std.mem.endsWith(u8, peek.tail, "\n"))
            return std.fmt.parseInt(u32, std.mem.trim(u8, peek.tail, " \n"), 10);
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.TestUnexpectedResult;
}

test "harness procs: successive runs reuse the owner only after its job has ended" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.tmp.cleanup();
    defer fixture.arena_state.deinit();
    const arena = fixture.arena_state.allocator();
    var pids: [2]std.c.pid_t = undefined;
    for (&pids, 0..) |*pid, run| {
        // deinit joins this owner's thread before start can reuse the same storage.
        try start_plain(&fixture, false);
        defer fixture.procs.deinit();
        const id = try fixture.procs.submit(.{ .command = "echo $$; exec sleep 600", .job = true });
        pid.* = @intCast(try job_pid(&fixture.procs, arena, id));
        if (run == 1) {
            try testing.expect(pid.* != pids[0]);
            const gone = std.c.kill(pids[0], @fromBackingInt(0));
            try testing.expectEqual(std.posix.E.SRCH, std.posix.errno(gone));
        }
        try testing.expectEqual(0, std.c.kill(pid.*, @fromBackingInt(0)));
    }
    const gone = std.c.kill(pids[1], @fromBackingInt(0));
    try testing.expectEqual(std.posix.E.SRCH, std.posix.errno(gone));
}

test "harness procs: what a command leaves ends with it; one thread's end ends only its jobs" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer {
        fixture.arena_state.deinit();
        fixture.tmp.cleanup();
    }
    const arena = fixture.arena_state.allocator();
    try fixture.start(PLAIN, &.{null}, null);
    var other: Procs = undefined;
    try other.start(.{
        .gpa = testing.allocator,
        .io = testing.io,
        .clock = fixture.system.clock(),
        .guard = PLAIN,
        .profiles = &.{null},
        .root = fixture.root,
        .env = fixture.env,
        .spill_dir = fixture.spill,
        .bash = BASH,
    });
    defer other.deinit();

    // A foreground command's group ends with it: what it left in the background goes too.
    const left = "sleep 600 >/dev/null 2>&1 & echo $!";
    try fixture.wait_warm(1);
    const warm_left = try fixture.run(.{ .command = left });
    const cold_left = try fixture.run(.{ .command = left });
    for ([_][]const u8{ warm_left.output, cold_left.output }) |output| {
        const pid = try std.fmt.parseInt(u32, std.mem.trim(u8, output, " \n"), 10);
        try testing.expect(try ends_soon(&fixture, pid));
    }

    // A job lives until its thread ends; another thread's job stays.
    const job = "echo $$; sleep 600";
    const own_job = try fixture.procs.submit(.{ .command = job, .job = true });
    const other_job = try other.submit(.{ .command = job, .job = true });
    const own_pid = try job_pid(&fixture.procs, arena, own_job);
    const other_pid = try job_pid(&other, arena, other_job);
    fixture.procs.deinit();
    try testing.expect(try ends_soon_in(&other, arena, own_pid));
    const still = try run_in(
        &other,
        arena,
        try arena.print("kill -0 {d} && echo alive", .{other_pid}),
    );
    try testing.expectEqualStrings("alive\n", still.output);
    other.cancel(other_job, .kill);
    var no_stop: std.atomic.Value(bool) = .init(false);
    try testing.expect(other.wait(other_job, &no_stop, WAIT_NS, false));
}

/// The process may already be dead while the system waits to reap the orphan.
fn sleep_runs(procs: *Procs, arena: std.mem.Allocator, pid: u32) !bool {
    const check = try arena.print("ps -o stat= -p {d}", .{pid});
    const reply = try run_in(procs, arena, check);
    const state = std.mem.trim(u8, reply.output, " \t\n");
    return state.len != 0 and state[0] != 'Z';
}

fn left_sleep(fixture: *Fixture, hold_pipe: bool) !u32 {
    fixture.no_stop = .init(false);
    const result = try fixture.run(.{
        .command = if (hold_pipe)
            "sleep 60 & sh -c 'printf \"%s \" $PPID'; echo $!; exit 7"
        else
            "sleep 60 >/dev/null 2>&1 & sh -c 'printf \"%s \" $PPID'; echo $!; exit 7",
        .keep_group = true,
        .streams = .split,
    });
    try testing.expectEqual(@as(u32, 7), result.end.exited);
    try testing.expectEqual(Procs.Stop.none, result.stop);
    const line = std.mem.trim(u8, result.output, " \n");
    const leader, const member = std.mem.cutScalar(u8, line, ' ') orelse
        return error.TestUnexpectedResult;
    const pid = try std.fmt.parseInt(u32, member, 10);
    const arena = fixture.arena_state.allocator();
    const check = try run_in(&fixture.procs, arena, try arena.print("ps -o pgid= -p {d}", .{pid}));
    try testing.expectEqualStrings(leader, std.mem.trim(u8, check.output, " \n"));
    return pid;
}

test "harness procs: a child can write after the foreground result" {
    // skip: macOS-only test.
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    try start_plain(&fixture, true);
    defer fixture.deinit();
    fixture.no_stop = .init(false);
    const first = try fixture.run(.{
        .command = "(while ! test -f go; do sleep .01; done; " ++
            "printf late >&2 && touch ack) & echo first",
        .keep_group = true,
        .streams = .split,
    });
    try testing.expectEqualStrings("first\n", first.output);
    const second = try fixture.run(.{
        .command = "touch go; for ((i=0;i<100;i++)); do " ++
            "if test -f ack; then echo second; exit 0; fi; sleep .01; done; exit 1",
    });
    try testing.expect(second.end.success());
    try testing.expectEqualStrings("second\n", second.output);
}

test "harness procs: a writer in another group keeps its reader" {
    // skip: macOS-only test.
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    try start_plain(&fixture, false);
    defer fixture.deinit();
    fixture.no_stop = .init(false);
    const first = try fixture.run(.{
        .command = "set -m; (for ((i=0;i<300;i++)); do test -f go && break; sleep .01; done; " ++
            "printf late >&2 && touch ack) & echo first",
        .keep_group = true,
        .streams = .split,
    });
    try testing.expectEqualStrings("first\n", first.output);
    try testing.expectEqualStrings("", first.err.output);
    const second = try fixture.run(.{
        .command = "touch go; for ((i=0;i<200;i++)); do " ++
            "test -f ack && { echo second; exit 0; }; sleep .01; done; exit 1",
    });
    try testing.expect(second.end.success());
    try testing.expectEqualStrings("second\n", second.output);
}

test "harness procs: orderly end gives a writer time and reaps its leader" {
    // skip: macOS-only test.
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.tmp.cleanup();
    defer fixture.arena_state.deinit();
    try start_plain(&fixture, false);
    fixture.no_stop = .init(false);
    const pid = live: {
        defer fixture.procs.deinit();
        const call = try fixture.run(.{
            .command = "(trap 'sleep .1; echo closed >closed; exit' TERM; " ++
                "touch ready; while :; do sleep .05; done) & " ++
                "(trap '' TERM; exec sleep 300) & echo $$ $!; while ! test -f ready; do :; done",
            .keep_group = true,
        });
        const line = std.mem.trimEnd(u8, call.output, "\n");
        const leader, const ignore = std.mem.cutScalar(u8, line, ' ') orelse
            return error.TestUnexpectedResult;
        break :live [2]i32{
            try std.fmt.parseInt(i32, leader, 10),
            try std.fmt.parseInt(i32, ignore, 10),
        };
    };
    var bytes: [16]u8 = undefined;
    const closed = try fixture.tmp.dir.readFile(testing.io, "root/closed", &bytes);
    try testing.expectEqualStrings("closed\n", closed);
    for (pid) |member| {
        try testing.expectEqual(std.c.E.SRCH, std.c.errno(std.c.kill(member, @fromBackingInt(0))));
    }
}

test "harness procs: a reserved timeout wins when the leader exits during the stack read" {
    // skip: macOS-only test.
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    try start_plain(&fixture, false);
    defer fixture.deinit();
    fixture.no_stop = .init(false);
    const io = testing.io;
    const id = try fixture.procs.submit(.{
        .command = "sleep 300 & echo $!; touch ready; " ++
            "for ((i=0;i<500;i++)); do test -f exit && exit 7; sleep .01; done; exit 8",
        .keep_group = true,
    });
    for (0..500) |_| {
        fixture.tmp.dir.access(io, "root/ready", .{}) catch |err| switch (err) {
            error.FileNotFound => {
                try io.sleep(.fromMilliseconds(10), .awake);
                continue;
            },
            else => return err,
        };
        break;
    } else return error.TestUnexpectedResult;
    try testing.expect(fixture.procs.timeout_stack_pid(id) > 1);
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "root/exit", .data = "" });
    try testing.expect(fixture.procs.wait(id, &fixture.no_stop, WAIT_NS, true));
    fixture.procs.cancel(id, .timeout);
    const call = try fixture.procs.take(id, fixture.arena_state.allocator());
    try testing.expectEqual(.timeout, call.stop);
    try testing.expectEqual(7, call.end.exited);
    const pid = try std.fmt.parseInt(i32, std.mem.trimEnd(u8, call.output, "\n"), 10);
    for (0..200) |_| {
        if (std.c.errno(std.c.kill(pid, @fromBackingInt(0))) == .SRCH) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.TestUnexpectedResult;
}

test "harness procs: the bounded group table reuses an empty group" {
    // skip: macOS-only test.
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    try start_plain(&fixture, false);
    defer fixture.deinit();
    fixture.no_stop = .init(false);
    var pids: [66]i32 = undefined;
    for (&pids, 0..) |*pid, i| {
        if (i == 65) {
            try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "root/go", .data = "" });
            for (0..200) |_| {
                if (std.c.errno(std.c.kill(pids[0], @fromBackingInt(0))) == .SRCH) break;
                try testing.io.sleep(.fromMilliseconds(10), .awake);
            } else return error.TestUnexpectedResult;
        }
        const first = "(while ! test -f go; do sleep .02; done) & echo $!";
        // The last member holds its TERM receipt open during the post-exit orderly end.
        const full = "(trap 'touch claimed; sleep .8; exit' TERM; touch ready; " ++
            "while :; do sleep .02; done) & echo $!; while ! test -f ready; do :; done; exit 7";
        const id = try fixture.procs.submit(.{
            .command = if (i == 0) first else if (i == 64) full else "sleep 300 & echo $!",
            .keep_group = true,
        });
        if (i == 64) {
            for (0..500) |_| {
                fixture.tmp.dir.access(testing.io, "root/claimed", .{}) catch |err| switch (err) {
                    error.FileNotFound => {
                        try testing.io.sleep(.fromMilliseconds(5), .awake);
                        continue;
                    },
                    else => return err,
                };
                break;
            } else return error.TestUnexpectedResult;
            try testing.expectEqual(0, fixture.procs.timeout_stack_pid(id));
        }
        try testing.expect(fixture.procs.wait(id, &fixture.no_stop, WAIT_NS, true));
        const call = try fixture.procs.take(id, fixture.arena_state.allocator());
        if (i == 64) {
            try testing.expectEqual(.none, call.stop);
            try testing.expectEqual(7, call.end.exited);
        }
        pid.* = try std.fmt.parseInt(i32, std.mem.trimEnd(u8, call.output, "\n"), 10);
        const result = std.c.errno(std.c.kill(pid.*, @fromBackingInt(0)));
        try testing.expectEqual(if (i == 64) std.c.E.SRCH else std.c.E.SUCCESS, result);
        if (i == 64) for (pids[0..64]) |other| {
            try testing.expectEqual(0, std.c.kill(other, @fromBackingInt(0)));
        };
    }
}

// no reference test: git -C <reference-repo> grep -n 'foreground group' a0301b53d -- src
test "harness procs: a foreground group survives its shell but not its run" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var first: Fixture = undefined;
    try first.init();
    defer first.tmp.cleanup();
    defer first.arena_state.deinit();
    var other: Fixture = undefined;
    try other.init();
    try start_plain(&other, false);
    defer other.deinit();
    const arena = other.arena_state.allocator();
    const other_pid = try left_sleep(&other, false);
    var last: ?u32 = null;
    // Reuse the same owner storage. A stale group from its first run must not
    // affect a child of the next run, or of the other owner that stays live.
    for ([_]bool{ true, false }) |warm| {
        try start_plain(&first, warm);
        const pid = live: {
            defer first.procs.deinit();
            if (warm) try first.wait_warm(1);
            const member = try left_sleep(&first, warm);
            if (last) |old| try testing.expect(member != old);
            try testing.expect(first.procs.owns(@intCast(member)));
            try testing.expect(!other.procs.owns(@intCast(member)));
            try testing.expect(!first.procs.owns(@intCast(other_pid)));
            try testing.expect(try sleep_runs(&other.procs, arena, member));
            break :live member;
        };
        for (0..100) |_| {
            if (!try sleep_runs(&other.procs, arena, pid)) break;
            try testing.io.sleep(.fromMilliseconds(20), .awake);
        } else return error.TestUnexpectedResult;
        try testing.expect(try sleep_runs(&other.procs, arena, other_pid));
        last = pid;
    }
}

test "harness procs: a command has no terminal, reads the end of stdin and has its own group" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    for ([_]bool{ true, false }) |warm| {
        var fixture: Fixture = undefined;
        try fixture.init();
        defer {
            fixture.arena_state.deinit();
            fixture.tmp.cleanup();
        }
        try start_plain(&fixture, warm);
        defer fixture.procs.deinit();
        const arena = fixture.arena_state.allocator();

        if (warm) try fixture.wait_warm(1);
        const start_ns = fixture.system.clock().monotonic_ns();
        const tty = try fixture.run(
            .{ .command = "ps -o tty= -p $$; read x; echo \"got:$x:$?\"", .timeout_ns = WAIT_NS },
        );
        try testing.expect(fixture.system.clock().monotonic_ns() - start_ns < 5 * std.time.ns_per_s);
        try testing.expect(tty.end.success());
        var lines = std.mem.splitScalar(u8, std.mem.trim(u8, tty.output, " \n"), '\n');
        const terminal = std.mem.trim(u8, lines.next().?, " ");
        try testing.expect(std.mem.eql(u8, terminal, "??") or std.mem.eql(u8, terminal, "?"));
        try testing.expectEqualStrings("got::1", lines.next().?);
        try testing.expect(lines.next() == null);

        const no_tty = try fixture.run(
            .{ .command = "(exec 3</dev/tty) 2>/dev/null && echo tty || echo notty" },
        );
        try testing.expectEqualStrings("notty\n", no_tty.output);

        // The job's group is neither the server's group nor empty.
        const groups = try fixture.run(.{ .command = try arena.print(
            "sleep 5 >/dev/null 2>&1 & ps -o pgid= -p $!; ps -o pgid= -p {d}; kill -9 $!",
            .{std.c.getpid()},
        ) });
        var it = std.mem.tokenizeAny(u8, groups.output, " \n");
        const job_group = try std.fmt.parseInt(u32, it.next() orelse return error.NoGroup, 10);
        const own_group = try std.fmt.parseInt(u32, it.next() orelse return error.NoGroup, 10);
        try testing.expect(job_group > 0);
        try testing.expect(job_group != own_group);
    }
}

test "harness procs: a time limit and a cancel end the command's whole group, an orphan too" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    for ([_]bool{ true, false }) |warm| {
        var fixture: Fixture = undefined;
        try fixture.init();
        defer {
            fixture.arena_state.deinit();
            fixture.tmp.cleanup();
        }
        try start_plain(&fixture, warm);
        defer fixture.procs.deinit();
        const arena = fixture.arena_state.allocator();
        const io = testing.io;

        // The orphan's parent (a subshell) is gone: only a group kill reaches it.
        const receipt = try std.fs.path.join(arena, &.{ fixture.base, "orphan" });
        if (warm) try fixture.wait_warm(1);
        const timed = try fixture.run(.{ .command = try arena.print(
            "(sleep 100 >/dev/null 2>&1 & echo $! > '{s}'); sleep 100",
            .{receipt},
        ), .keep_group = true, .timeout_ns = 2 * std.time.ns_per_s });
        try testing.expectEqual(Procs.Stop.timeout, timed.stop);
        var bytes: [32]u8 = undefined;
        const timed_pid = try std.fmt.parseInt(
            u32,
            std.mem.trim(u8, try fixture.tmp.dir.readFile(io, "orphan", &bytes), " \n"),
            10,
        );
        try testing.expect(try ends_soon(&fixture, timed_pid));

        if (warm) try fixture.wait_warm(1);
        const id = try fixture.procs.submit(
            .{ .command = "(sleep 100 >/dev/null 2>&1 & echo $!); sleep 100", .keep_group = true },
        );
        var peek: Procs.Peek = undefined;
        for (0..500) |_| {
            peek = try fixture.procs.peek(id, arena);
            if (std.mem.endsWith(u8, peek.tail, "\n")) break;
            try io.sleep(.fromMilliseconds(10), .awake);
        } else return error.TestUnexpectedResult;
        fixture.procs.cancel(id, .interrupt);
        try testing.expect(fixture.procs.wait(id, &fixture.no_stop, 5 * std.time.ns_per_s, true));
        const cancelled = try fixture.procs.take(id, arena);
        try testing.expectEqual(Procs.Stop.interrupt, cancelled.stop);
        const cancelled_pid = try std.fmt.parseInt(u32, std.mem.trim(u8, peek.tail, " \n"), 10);
        try testing.expect(try ends_soon(&fixture, cancelled_pid));

        // The next call's output holds nothing of the killed command.
        if (warm) try fixture.wait_warm(1);
        const next = try fixture.run(.{ .command = "echo ok", .streams = .split });
        try testing.expectEqualStrings("ok\n", next.output);
        try testing.expectEqualStrings("", next.err.output);
    }
}

test "harness procs: a shell killed by a signal is not a cancel; the next call runs" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    try fixture.start(PLAIN, &.{null}, null);
    defer fixture.deinit();

    try fixture.wait_warm(1);
    const killed = try fixture.run(.{ .command = "echo before; kill -9 $$; echo after" });
    try testing.expectEqual(Child.End{ .signaled = 9 }, killed.end);
    try testing.expectEqual(Procs.Stop.none, killed.stop);
    try testing.expectEqualStrings("before\n", killed.output);
    try fixture.wait_warm(1);
    const next = try fixture.run(.{ .command = "echo next" });
    try testing.expect(next.end.success());
    try testing.expectEqualStrings("next\n", next.output);
}

test "harness procs: a background writer's late output is in no later call's output" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    try fixture.start(PLAIN, &.{null}, null);
    defer fixture.deinit();

    const commands = [_][]const u8{
        "(sleep 0.3; echo LATE-OUT; echo LATE-ERR >&2) & echo first",
        "bash -c 'set -m; (sleep 0.3; echo LATE-OUT; echo LATE-ERR >&2) &'; echo first",
    };
    for (commands) |command| {
        try fixture.wait_warm(1);
        const first = try fixture.run(.{ .command = command, .streams = .split });
        try testing.expectEqualStrings("first", std.mem.trim(u8, first.output, " \n"));
        try fixture.wait_warm(1);
        const second = try fixture.run(.{ .command = "sleep 0.8; echo second", .streams = .split });
        try testing.expectEqualStrings("second\n", second.output);
        try testing.expectEqualStrings("", second.err.output);
    }
}

const Caller = struct {
    fixture: *Fixture,
    number: u32,
    bad: u32 = 0,
    done: u32 = 0,

    const CALLS = 8;

    fn work(caller: *Caller) void {
        caller.calls() catch {
            caller.bad += 1;
        };
    }

    fn calls(caller: *Caller) !void {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const procs = &caller.fixture.procs;
        for (0..CALLS) |call| {
            const id = try arena.print("c{d}-{d}", .{ caller.number, call });
            const late = if (call % 3 == 0)
                try arena.print("(sleep 0.05; echo LATE-{s}; echo LATE-{s} >&2) & ", .{ id, id })
            else
                "";
            const command = try arena.print(
                "{s}echo {s}; echo e{s} >&2; exit {d}",
                .{ late, id, id, call % 4 },
            );
            const slot = for (0..500) |_| {
                break procs.submit(.{ .command = command, .streams = .split }) catch |err|
                    switch (err) {
                        error.Busy => {
                            try testing.io.sleep(.fromMilliseconds(10), .awake);
                            continue;
                        },
                        else => |rest| return rest,
                    };
            } else return error.Busy;
            if (!procs.wait(slot, &caller.fixture.no_stop, WAIT_NS, true)) return error.Timeout;
            const result = try procs.take(slot, arena);
            // The command's own late writer may finish before the shell ends; no other one's.
            const own = try arena.print("LATE-{s}\n", .{id});
            const out = try std.mem.replaceOwned(u8, arena, result.output, own, "");
            const err = try std.mem.replaceOwned(u8, arena, result.err.output, own, "");
            const want_err = try arena.print("e{s}", .{id});
            const good = std.mem.eql(u8, std.mem.trim(u8, out, " \n"), id) and
                std.mem.eql(u8, std.mem.trim(u8, err, " \n"), want_err) and
                std.meta.eql(result.end, Child.End{ .exited = @intCast(call % 4) });
            if (good) caller.done += 1 else caller.bad += 1;
        }
    }
};

test "harness procs: concurrent callers each get their own command's output" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    try fixture.start(PLAIN, &.{null}, null);
    defer fixture.deinit();
    try fixture.wait_warm(1);

    var callers: [8]Caller = undefined;
    var threads: [8]std.Thread = undefined;
    for (&callers, &threads, 0..) |*caller, *thread, number| {
        caller.* = .{ .fixture = &fixture, .number = @intCast(number) };
        thread.* = try std.Thread.spawn(.{}, Caller.work, .{caller});
    }
    for (threads) |thread| thread.join();
    for (callers) |caller| {
        try testing.expectEqual(@as(u32, 0), caller.bad);
        try testing.expectEqual(@as(u32, Caller.CALLS), caller.done);
    }
    // The late writers end before the folder goes.
    try testing.io.sleep(.fromMilliseconds(200), .awake);
}

/// Serves `count` HTTP requests with `ok`.
fn http_serve(server: *Io.net.Server, io: Io, count: u32) void {
    for (0..count) |_| {
        const stream = server.accept(io) catch return;
        defer stream.close(io);
        var in_buffer: [4096]u8 = undefined;
        var out_buffer: [256]u8 = undefined;
        var reader = stream.reader(io, &in_buffer);
        var writer = stream.writer(io, &out_buffer);
        for (0..64) |_| {
            const line = reader.interface.takeDelimiterInclusive('\n') catch return;
            if (std.mem.trimEnd(u8, line, "\r\n").len == 0) break;
        }
        writer.interface.writeAll(
            "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok",
        ) catch return;
        writer.interface.flush() catch return;
    }
}

test "harness procs: live sandbox: a denied write fails, the proxy allows only the list" {
    // skip: macOS-only test.
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init();
    const seatbelt = guard.detect(gpa, io, .seatbelt);
    if (!seatbelt.available) {
        fixture.arena_state.deinit();
        fixture.tmp.cleanup();
        // skip: macOS Seatbelt sandbox-exec unavailable in this environment.
        return error.SkipZigTest;
    }
    const arena = fixture.arena_state.allocator();

    var address = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const port = server.socket.address.getPort();
    var serving = try io.concurrent(http_serve, .{ &server, io, 1 });
    defer serving.cancel(io);

    var list: net.Allowlist = .{};
    defer list.deinit(gpa);
    try list.add_texts(gpa, &.{try arena.print("127.0.0.1:{d}", .{port})});
    var network: net.Shared = .{ .list = list };
    var proxy = try Proxy.init(io, &network, .{});
    defer proxy.deinit(io);
    try proxy.start(io);

    const profile = try profile_module.build(arena, io, .{
        .write = &.{fixture.root},
        .home = fixture.home,
        .deny = &.{.{
            .pattern = try std.fs.path.join(arena, &.{ fixture.root, "locked/**" }),
            .read = false,
            .why = "the project policy rule \"deny file.write locked/**\"",
        }},
        .net = .{
            .mode = .allowlist,
            .http_port = proxy.http_port,
            .socks_port = proxy.socks_port,
        },
    });
    const profiles = try arena.dupe(?Profile, &.{profile});
    try fixture.start(seatbelt, profiles, &proxy);
    defer fixture.deinit();

    const denied = try fixture.run(.{ .command = "touch locked/x" });
    try testing.expect(!denied.end.success());
    try testing.expect(std.mem.find(u8, denied.output, "Operation not permitted") != null);
    const allowed = try fixture.run(.{ .command = "touch ok.txt" });
    try testing.expect(allowed.end.success());

    const pass = try fixture.run(.{ .command = try arena.print(
        "curl -sS --max-time 15 --noproxy '' http://127.0.0.1:{d}/",
        .{port},
    ) });
    try testing.expectEqualStrings("ok", pass.output);
    const refused = try fixture.run(.{ .command = try arena.print(
        "curl -s --max-time 15 --noproxy '' -o /dev/null -w '%{{http_code}}' http://127.0.0.1:{d}/",
        .{port +% 1},
    ) });
    try testing.expectEqualStrings("403", refused.output);
}

/// One procs thread under `profiles`: a write in the root passes; a write to a read-only tree
/// or outside the root and a read of a hidden file fail. `warm`: each call takes a warm shell.
fn confined_calls(
    fixture: *Fixture,
    sandbox: guard.Guard,
    profiles: []const ?Profile,
    warm: bool,
) !void {
    const io = testing.io;
    try fixture.procs.start(.{
        .gpa = testing.allocator,
        .io = io,
        .clock = fixture.system.clock(),
        .guard = sandbox,
        .profiles = profiles,
        .root = fixture.root,
        .env = fixture.env,
        .spill_dir = fixture.spill,
        .bash = BASH,
        .warm = warm,
    });
    defer fixture.procs.deinit();
    const refusal = "Operation not permitted";

    if (warm) try fixture.wait_warm(1);
    const read_only = try fixture.run(.{ .command = "touch ro/x" });
    try testing.expect(!read_only.end.success());
    try testing.expect(std.mem.find(u8, read_only.output, refusal) != null);
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(io, "root/ro/x", .{}));

    if (warm) try fixture.wait_warm(1);
    const inside = try fixture.run(.{ .command = "touch in.txt && echo made" });
    try testing.expect(inside.end.success());
    try testing.expectEqualStrings("made\n", inside.output);
    try fixture.tmp.dir.access(io, "root/in.txt", .{});
    try fixture.tmp.dir.deleteFile(io, "root/in.txt");

    if (warm) try fixture.wait_warm(1);
    const outside = try fixture.run(.{ .command = "touch ../out/x" });
    try testing.expect(!outside.end.success());
    try testing.expect(std.mem.find(u8, outside.output, refusal) != null);
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(io, "out/x", .{}));

    if (warm) try fixture.wait_warm(1);
    const secret = try fixture.run(.{ .command = "cat ../secret.txt" });
    try testing.expect(!secret.end.success());
    try testing.expect(std.mem.find(u8, secret.output, "s3cret") == null);
}

test "harness procs: live sandbox: warm and cold shells keep writes in the root and hide a file" {
    // skip: macOS-only test.
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const io = testing.io;
    const seatbelt = guard.detect(testing.allocator, io, .seatbelt);
    // skip: macOS Seatbelt sandbox-exec unavailable in this environment.
    if (!seatbelt.available) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer {
        fixture.arena_state.deinit();
        fixture.tmp.cleanup();
    }
    const arena = fixture.arena_state.allocator();
    try fixture.tmp.dir.createDirPath(io, "root/ro");
    try fixture.tmp.dir.createDirPath(io, "out");
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "secret.txt", .data = "s3cret" });
    const profile = try profile_module.build(arena, io, .{
        .write = &.{fixture.root},
        .home = fixture.home,
        .rules = &.{.{
            .path = try std.fs.path.join(arena, &.{ fixture.root, "ro" }),
            .write = false,
        }},
        .hide = &.{.{
            .path = try std.fs.path.join(arena, &.{ fixture.base, "secret.txt" }),
            .tree = false,
        }},
        .net = .{ .mode = .off },
    });
    const profiles = try arena.dupe(?Profile, &.{profile});
    try confined_calls(&fixture, seatbelt, profiles, true);
    try confined_calls(&fixture, seatbelt, profiles, false);
}

fn call_cost(
    fixture: *Fixture,
    sandbox: guard.Guard,
    profiles: []const ?Profile,
    warm: bool,
    calls: u32,
) !u64 {
    try fixture.procs.start(.{
        .gpa = testing.allocator,
        .io = testing.io,
        .clock = fixture.system.clock(),
        .guard = sandbox,
        .profiles = profiles,
        .root = fixture.root,
        .env = fixture.env,
        .spill_dir = fixture.spill,
        .bash = BASH,
        .warm = warm,
    });
    defer fixture.procs.deinit();
    const clock = fixture.system.clock();
    var total_ns: u64 = 0;
    for (0..calls) |_| {
        if (warm) try fixture.wait_warm(1);
        const start_ns = clock.monotonic_ns();
        const result = try fixture.run(.{ .command = "true" });
        total_ns += clock.monotonic_ns() - start_ns;
        try testing.expect(result.end.success());
    }
    return total_ns / calls;
}

test "harness procs: shell call cost, warm and cold" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const calls = 50;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer {
        fixture.arena_state.deinit();
        fixture.tmp.cleanup();
    }
    const plain = [_]?Profile{null};
    const plain_warm = try call_cost(&fixture, PLAIN, &plain, true, calls);
    const plain_cold = try call_cost(&fixture, PLAIN, &plain, false, calls);
    try metric.line(
        "shell call cost ({d} calls, {s}): no sandbox: warm {d} us, cold {d} us\n",
        .{ calls, @tagName(builtin.mode), plain_warm / 1000, plain_cold / 1000 },
    );
    if (builtin.os.tag != .macos) return;
    const seatbelt = guard.detect(testing.allocator, testing.io, .seatbelt);
    if (!seatbelt.available) return;
    const arena = fixture.arena_state.allocator();
    const profile = try profile_module.build(
        arena,
        testing.io,
        .{ .write = &.{fixture.root}, .home = fixture.home, .net = .{ .mode = .off } },
    );
    const boxed = [_]?Profile{profile};
    const boxed_warm = try call_cost(&fixture, seatbelt, &boxed, true, calls);
    const boxed_cold = try call_cost(&fixture, seatbelt, &boxed, false, calls);
    try metric.line(
        "shell call cost ({d} calls, {s}): seatbelt: warm {d} us, cold {d} us\n",
        .{ calls, @tagName(builtin.mode), boxed_warm / 1000, boxed_cold / 1000 },
    );
}

const ByteMeter = struct {
    bytes: std.atomic.Value(usize) = .init(0),
    const Allocator = std.mem.Allocator;
    const backing = testing.allocator;

    fn allocator(meter: *ByteMeter) Allocator {
        return .{ .ptr = meter, .vtable = &.{
            .alloc = allocate,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn add(context: *anyopaque, count: usize) void {
        const meter: *ByteMeter = @ptrCast(@alignCast(context));
        _ = meter.bytes.fetchAdd(count, .monotonic);
    }

    fn allocate(ctx: *anyopaque, len: usize, align_: std.mem.Alignment, ra: usize) ?[*]u8 {
        const memory = backing.rawAlloc(len, align_, ra) orelse return null;
        add(ctx, len);
        return memory;
    }

    fn resize(ctx: *anyopaque, buf: []u8, align_: std.mem.Alignment, len: usize, ra: usize) bool {
        if (!backing.rawResize(buf, align_, len, ra)) return false;
        add(ctx, len -| buf.len);
        return true;
    }

    fn remap(ctx: *anyopaque, buf: []u8, align_: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        const memory = backing.rawRemap(buf, align_, len, ra) orelse return null;
        add(ctx, if (memory == buf.ptr) len -| buf.len else len);
        return memory;
    }

    fn free(_: *anyopaque, buf: []u8, align_: std.mem.Alignment, ra: usize) void {
        backing.rawFree(buf, align_, ra);
    }
};

// reference: src/harness/pool_reply_test.odin:45
test "reference test_warm_shell_large_output_scratch" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.tmp.cleanup();
    defer fixture.arena_state.deinit();
    var meter: ByteMeter = .{};
    try fixture.procs.start(.{
        .gpa = meter.allocator(),
        .io = testing.io,
        .clock = fixture.system.clock(),
        .guard = PLAIN,
        .profiles = &.{null},
        .root = fixture.root,
        .env = fixture.env,
        .spill_dir = fixture.spill,
        .bash = BASH,
    });
    defer fixture.procs.deinit();
    try fixture.wait_warm(1);
    const before = meter.bytes.load(.monotonic);
    const stdout_bytes = 8_000_000;
    const id = try fixture.procs.submit(.{
        .command = "head -c 8000000 /dev/zero | tr '\\0' a; echo; echo tail >&2",
        .timeout_ns = 30 * std.time.ns_per_s,
        .streams = .split,
    });
    try testing.expect(fixture.procs.wait(id, &fixture.no_stop, 30 * std.time.ns_per_s, true));
    var reply: std.heap.ArenaAllocator = .init(meter.allocator());
    defer reply.deinit();
    const result = try fixture.procs.take(id, reply.allocator());
    const allocated = meter.bytes.load(.monotonic) - before;
    errdefer std.debug.print("allocated {d} bytes for {d} stdout bytes\n", .{
        allocated,
        stdout_bytes,
    });
    try testing.expect(result.pooled);
    try testing.expectEqual(0, result.end.exited);
    try testing.expectEqual(stdout_bytes + 1, result.total);
    try testing.expectEqualStrings("tail\n", result.err.output);
    try testing.expect(allocated < 2 * stdout_bytes);
    const suffix = "\n[stderr]\ntail\n";
    // The reference checks the in-memory stdout length. The spill reader needs one
    // more byte of capacity to observe EOF; the asserted length stays exact.
    const whole = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        result.spill,
        fixture.arena_state.allocator(),
        .limited(stdout_bytes + suffix.len + 1),
    );
    try testing.expectEqual(stdout_bytes + suffix.len, whole.len);
    try testing.expect(std.mem.allEqual(u8, whole[0..stdout_bytes], 'a'));
    try testing.expectEqualStrings(suffix, whole[stdout_bytes..]);
}

// reference: src/harness/harness_test.odin:305
test "harness reference: warm shell" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    try fixture.start(PLAIN, &.{null}, null);
    defer fixture.deinit();
    try fixture.tmp.dir.createDirPath(testing.io, "root/sub");
    const normal_ns = 10 * std.time.ns_per_s;
    try fixture.wait_warm(1);
    const first = try fixture.run(.{
        .command = "echo out; echo err >&2; cd sub; exit 4",
        .timeout_ns = normal_ns,
        .streams = .split,
    });
    try testing.expectEqualStrings("out", std.mem.trim(u8, first.output, " \t\r\n"));
    try testing.expectEqualStrings("err", std.mem.trim(u8, first.err.output, " \t\r\n"));
    try testing.expectEqual(4, first.end.exited);
    try testing.expect(std.mem.endsWith(u8, first.cwd, "/sub"));
    try fixture.wait_warm(1);
    const second = try fixture.run(.{
        .command = "pwd; printf 'a\nb'; echo zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz >&2",
        .timeout_ns = normal_ns,
        .streams = .split,
    });
    try testing.expect(std.mem.endsWith(u8, first.cwd, "/sub"));
    const cwd, _ = std.mem.cutScalar(u8, second.output, '\n') orelse
        return error.TestUnexpectedResult;
    const suffix_bytes = 8;
    try testing.expect(std.mem.endsWith(u8, cwd, fixture.root[fixture.root.len - suffix_bytes ..]));
    try testing.expect(std.mem.endsWith(u8, second.output, "a\nb"));
    try fixture.wait_warm(1);
    const id = try fixture.procs.submit(.{
        .command = "echo one; sleep 0.05; echo two",
        .timeout_ns = normal_ns,
        .streams = .split,
    });
    const arena = fixture.arena_state.allocator();
    const stream_polls_max = 1000;
    var got_output = false;
    for (0..stream_polls_max) |_| {
        const peek = try fixture.procs.peek(id, arena);
        if (peek.running and peek.total > 0) got_output = true;
        if (!peek.running) break;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    try testing.expect(fixture.procs.wait(id, &fixture.no_stop, normal_ns, true));
    const streamed = try fixture.procs.take(id, arena);
    try testing.expect(got_output);
    try testing.expect(std.mem.find(u8, streamed.output, "two") != null);

    const started = Io.Timestamp.now(testing.io, .awake);
    const timed = try fixture.run(.{
        .command = "sleep 20",
        .timeout_ns = 100 * std.time.ns_per_ms,
        .streams = .split,
    });
    try testing.expectEqual(Procs.Stop.timeout, timed.stop);
    try testing.expect(started.untilNow(testing.io, .awake).toSeconds() < 20);
}

// reference: src/harness/pool.odin:375
test "harness procs: command_tail shows the model command without status_export" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const subagent_wire = @import("../subagent/wire.zig");
    const Run = @import("../subagent/run.zig").Run;
    const Status = @import("../subagent/status.zig");
    const StatusPush = @import("../subagent/status_push.zig");
    var fixture: Fixture = undefined;
    try fixture.init();
    try fixture.procs.start(.{
        .gpa = testing.allocator,
        .io = testing.io,
        .clock = fixture.system.clock(),
        .guard = PLAIN,
        .profiles = &.{null},
        .root = fixture.root,
        .env = fixture.env,
        .spill_dir = fixture.spill,
        .bash = BASH,
        .subagent_output = true,
    });
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const status_path = "/var/folders/tmp/ymir-tool-status-84904-1";
    const export_prefix =
        "export YMIR_TOOL_STATUS='/var/folders/tmp/ymir-tool-status-84904-1'; " ++
        "export YMIR_SCRATCH='/var/folders/tmp/ymir-scratch-1'; ";
    const model_command =
        "printf '%s' \"$YMIR_TOOL_STATUS\" > status_seen; echo ready; sleep 20";
    try fixture.wait_warm(1);
    const id = try fixture.procs.submit(.{
        .status_export = export_prefix,
        .command = model_command,
        .timeout_ns = WAIT_NS,
        .streams = .split,
    });
    var tail_buf: [subagent_wire.TOOL_TAIL_BYTES_MAX]u8 = undefined;
    var cmd_buf: [4 * subagent_wire.TOOL_CALL_BYTES_MAX]u8 = undefined;
    var seen_call: []const u8 = "";
    const polls_max: u32 = 1000;
    for (0..polls_max) |_| {
        if (fixture.procs.command_tail(&tail_buf, &cmd_buf)) |live| {
            if (std.mem.find(u8, live.output, "ready") != null) {
                seen_call = try arena.dupe(u8, subagent_wire.short_call(live.command));
                break;
            }
        }
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    var stop: std.atomic.Value(bool) = .init(true);
    try testing.expect(fixture.procs.wait(id, &stop, WAIT_NS, true));
    _ = try fixture.procs.take(id, arena);

    try testing.expectEqualStrings(model_command, seen_call);
    const saved = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        try std.fs.path.join(arena, &.{ fixture.root, "status_seen" }),
        arena,
        .limited(256),
    );
    try testing.expectEqualStrings(status_path, saved);

    const run: Run = .{
        .id = "yw_8d42c60000000000",
        .name = "HL headless set green",
        .state = .running,
        .tool_name = "bash",
        .tool_call = seen_call,
        .tool_since_ms = 1_000,
        .long_running = true,
        .long_check = .progress,
    };
    const child = try StatusPush.child_status(arena, &run, null, 0, 1_000 + 5 * 60_000);
    try testing.expectEqualStrings(
        "running · long running · bash (" ++ model_command ++ ") · 5 min · progress",
        child.text,
    );
    var status_buf: [256]u8 = undefined;
    var status_writer: std.Io.Writer = .fixed(&status_buf);
    try Status.write_text(&status_writer, &run, Status.status_of(&run, .{}));
    try testing.expectEqualStrings(
        "running: long_running (bash " ++ model_command ++ " · progress)",
        status_writer.buffered(),
    );

    // A later command without status_export keeps no stale offset from the wrapped one.
    const second_command = "echo second; sleep 20";
    try fixture.wait_warm(1);
    const second_id = try fixture.procs.submit(.{
        .command = second_command,
        .timeout_ns = WAIT_NS,
        .streams = .split,
    });
    var second_call: []const u8 = "";
    for (0..polls_max) |_| {
        if (fixture.procs.command_tail(&tail_buf, &cmd_buf)) |live| {
            if (std.mem.find(u8, live.output, "second") != null) {
                second_call = try arena.dupe(u8, subagent_wire.short_call(live.command));
                break;
            }
        }
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    try testing.expect(fixture.procs.wait(second_id, &stop, WAIT_NS, true));
    _ = try fixture.procs.take(second_id, arena);
    try testing.expectEqualStrings(second_command, second_call);
}

test "harness procs: 9th background job auto-reaps finished job and preserves record" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    try fixture.start(PLAIN, &.{null}, null);
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();

    // Job 1 finishes quickly with a distinct exit code and output; jobs 2..8 stay running.
    const slot1 = try fixture.procs.submit(.{
        .command = "echo job1-done; exit 7",
        .job = true,
    });
    const num1 = fixture.procs.job_number(slot1);
    var running_slots: [Procs.JOBS_MAX]Procs.SlotId = undefined;
    var running_count: usize = 0;
    for (1..Procs.JOBS_MAX) |_| {
        const s = try fixture.procs.submit(.{ .command = "sleep 30", .job = true });
        running_slots[running_count] = s;
        running_count += 1;
    }

    // Wait for job 1 to finish without calling retire(): it occupies an active slot in `.ended`.
    try testing.expect(fixture.procs.wait(slot1, &fixture.no_stop, WAIT_NS, false));

    // Spawning a 9th background job auto-reaps job 1 into records and succeeds!
    const slot9 = try fixture.procs.submit(.{ .command = "sleep 30", .job = true });
    running_slots[running_count] = slot9;
    running_count += 1;
    try testing.expectEqual(@as(usize, Procs.JOBS_MAX), running_count);

    // Job 1 remains readable from records with its exit code and spill output intact.
    const found1 = fixture.procs.find_job(num1) orelse return error.MissingJobRecord;
    try testing.expect(found1 == .record);
    const peek1 = try fixture.procs.peek_job(found1, arena);
    try testing.expect(!peek1.running);
    try testing.expectEqual(@as(u8, 7), peek1.end.?.exited);
    try testing.expect(peek1.spill.len > 0);
    const spill_bytes = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        peek1.spill,
        arena,
        .limited(4096),
    );
    try testing.expect(std.mem.find(u8, spill_bytes, "job1-done") != null);

    // All 8 slots are now genuinely running: a 9th simultaneous job must return TooManyJobs.
    try testing.expectError(
        error.TooManyJobs,
        fixture.procs.submit(.{ .command = "sleep 30", .job = true }),
    );

    // promote_to_job returns .too_many_jobs when all 8 run, and succeeds once one ends.
    const fg_slot = try fixture.procs.submit(.{
        .command = "sleep 30",
        .streams = .split,
    });
    try testing.expectEqual(
        Procs.PromoteResult.too_many_jobs,
        fixture.procs.promote_to_job(fg_slot),
    );
    const killed_slot = running_slots[0];
    const killed_num = fixture.procs.job_number(killed_slot);
    fixture.procs.cancel(killed_slot, .kill);
    try testing.expect(fixture.procs.wait(killed_slot, &fixture.no_stop, WAIT_NS, false));
    const promoted = fixture.procs.promote_to_job(fg_slot);
    try testing.expect(promoted == .promoted);
    const found_killed = fixture.procs.find_job(killed_num) orelse return error.MissingJobRecord;
    try testing.expect(found_killed == .record);

    // Clean up all remaining running jobs.
    fixture.procs.cancel(fg_slot, .kill);
    try testing.expect(fixture.procs.wait(fg_slot, &fixture.no_stop, WAIT_NS, false));
    fixture.procs.retire(fg_slot);
    for (running_slots[1..running_count]) |s| {
        fixture.procs.cancel(s, .kill);
        try testing.expect(fixture.procs.wait(s, &fixture.no_stop, WAIT_NS, false));
        fixture.procs.retire(s);
    }
}

test "harness procs: fresh shell with leaked stdout descendant finishes without timeout" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    try start_plain(&fixture, true);
    defer fixture.deinit();
    try fixture.wait_warm(1);

    var held: [Procs.SLOTS_MAX]Procs.SlotId = undefined;
    var count: u32 = 0;
    defer for (held[0..count]) |id| fixture.procs.cancel(id, .interrupt);
    for (&held) |*id| {
        id.* = try fixture.procs.submit(.{
            .command = "sleep 40",
            .streams = .split,
            .keep_group = true,
        });
        count += 1;
    }

    const started_ns = fixture.procs.clock.monotonic_ns();
    const result = try fixture.run(.{
        .command = "echo done-ok; sleep 30 & echo $! > child.pid; exit 0",
        .timeout_ns = 30 * std.time.ns_per_s,
        .streams = .split,
        .keep_group = true,
    });
    const elapsed_ns = fixture.procs.clock.monotonic_ns() - started_ns;

    const arena = fixture.arena_state.allocator();
    for (held) |id| fixture.procs.cancel(id, .interrupt);
    for (held) |id| {
        try testing.expect(fixture.procs.wait(id, &fixture.no_stop, WAIT_NS, true));
        _ = try fixture.procs.take(id, arena);
    }
    count = 0;

    try testing.expect(result.fresh);
    try testing.expectEqual(Procs.Stop.none, result.stop);
    try testing.expectEqual(Child.End{ .exited = 0 }, result.end);
    try testing.expect(std.mem.find(u8, result.output, "done-ok") != null);
    try testing.expect(elapsed_ns < 5 * std.time.ns_per_s);

    var pid_buf: [32]u8 = undefined;
    const pid_text = try fixture.tmp.dir.readFile(testing.io, "root/child.pid", &pid_buf);
    const child_pid = try std.fmt.parseInt(u32, std.mem.trim(u8, pid_text, " \r\n"), 10);
    try testing.expect(try ends_soon(&fixture, child_pid));
}
