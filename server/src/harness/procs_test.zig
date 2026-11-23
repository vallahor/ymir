//! The process thread with a real bash: output, exit codes, the warm shell, time limits, cancels,
//! the spill file and background jobs; on macOS also the live sandbox and the network proxy.
//! Each case runs in a private temp folder with a private HOME.

const std = @import("std");
const builtin = @import("builtin");
const metric = @import("../metric.zig");
const testing = std.testing;
const Io = std.Io;
const Procs = @import("procs.zig");
const guard = @import("../sandbox/guard.zig");
const profile_module = @import("../sandbox/profile.zig");
const Profile = profile_module;
const net = @import("../sandbox/net.zig");
const Proxy = @import("../sandbox/proxy.zig");
const SystemClock = @import("../clock.zig").SystemClock;
const FakeClock = @import("../clock.zig").FakeClock;
const paths = @import("../platform/paths.zig");
const secret_mask = @import("../agent/secret_mask.zig");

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

const FakeSwitch = struct {
    on: bool,

    fn read(context: *anyopaque) bool {
        const fake: *FakeSwitch = @ptrCast(@alignCast(context));
        return fake.on;
    }
};

test "harness procs: the sandbox switch is asked at each command; off starts the command with no profile" {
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
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const io = testing.io;
    const seatbelt = guard.detect(testing.allocator, io, .seatbelt);
    if (!seatbelt.available) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.tmp.cleanup();
    defer fixture.arena_state.deinit();
    const profiles: []const ?Profile = &.{.{ .write_roots = &.{fixture.root} }};
    try fixture.start(seatbelt, profiles, null);
    defer fixture.procs.deinit();

    // Consume the first warm shell so slot zero is free and the warm shell is in slot one.
    try fixture.wait_warm(1);
    const first = try fixture.run(.{ .command = "true" });
    try testing.expect(first.end.success());
    for (0..500) |_| {
        fixture.procs.mutex.lockUncancelable(io);
        const free = fixture.procs.slots[0].phase == .free;
        fixture.procs.mutex.unlock(io);
        if (free) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.TestUnexpectedResult;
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

test "harness procs: a new environment reaches the next shell; the warm shell of the old one goes" {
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

test "harness procs: a time limit, an interrupt and a missing program" {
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

test "harness procs: the spill file holds the output with its secrets masked, one split between reads too" {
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

test "harness procs: split streams past HEAD_MAX are cut; the spill file holds stdout, [stderr], stderr" {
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

test "harness procs: a background job runs in its own group and can be ended" {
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
    try testing.expectEqual(@as(?Procs.SlotId, id), fixture.procs.find_job(number));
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
    try testing.expectEqual(@as(?Procs.SlotId, null), fixture.procs.find_job(number));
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
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init();
    const seatbelt = guard.detect(gpa, io, .seatbelt);
    if (!seatbelt.available) {
        fixture.arena_state.deinit();
        fixture.tmp.cleanup();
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
    var proxy = try Proxy.init(io, &list, .{});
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
