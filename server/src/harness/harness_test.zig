//! The harness with a real bash: the bash tool's results, background jobs, a catalog call that
//! an interrupt reaches, the native agent's seam, and one case per state of a check run that
//! did not end on its own (a missing checker, exit 126, a kill, a timeout, an interrupt and a
//! full disk on a small RAM volume). Each case runs in a private temp folder with a private HOME.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const Io = std.Io;
const Harness = @import("harness.zig");
const catalog = @import("catalog.zig");
const outcome = @import("outcome.zig");
const build_gate = @import("build_gate.zig");
const cap_module = @import("cap.zig");
const bash_module = @import("bash.zig");
const agent_tools = @import("agent_tools.zig");
const tools_module = @import("../agent/tools.zig");
const guard = @import("../sandbox/guard.zig");
const Profile = @import("../sandbox/profile.zig");
const Clock = @import("../clock.zig").Clock;
const SystemClock = @import("../clock.zig").SystemClock;
const paths = @import("../platform/paths.zig");
const lifeline = @import("../platform/lifeline.zig");
const languages = @import("../settings/languages.zig");
const TreeFinder = @import("../syntax/tree_finder.zig");

const Fixture = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    root: []const u8,
    system: SystemClock,
    harness: Harness,
    no_stop: std.atomic.Value(bool) = .init(false),

    fn init(fixture: *Fixture) !void {
        return fixture.init_shell("/bin/bash");
    }

    fn init_shell(fixture: *Fixture, bash_path: []const u8) !void {
        return fixture.init_profiles(bash_path, &.{null});
    }

    fn init_profiles(fixture: *Fixture, bash_path: []const u8, profiles: []const ?Profile) !void {
        return fixture.init_with_scratch(bash_path, profiles, "");
    }

    fn init_with_scratch(
        fixture: *Fixture,
        bash_path: []const u8,
        profiles: []const ?Profile,
        scratch_path: []const u8,
    ) !void {
        return fixture.init_at_root(bash_path, profiles, scratch_path, null);
    }

    fn init_with_clock(fixture: *Fixture, clock: Clock) !void {
        return fixture.init_full("/bin/bash", &.{null}, "", null, clock);
    }

    fn init_at_root(
        fixture: *Fixture,
        bash_path: []const u8,
        profiles: []const ?Profile,
        scratch_path: []const u8,
        shared_root: ?[]const u8,
    ) !void {
        return fixture.init_full(bash_path, profiles, scratch_path, shared_root, null);
    }

    fn init_full(
        fixture: *Fixture,
        bash_path: []const u8,
        profiles: []const ?Profile,
        scratch_path: []const u8,
        shared_root: ?[]const u8,
        custom_clock: ?Clock,
    ) !void {
        const io = testing.io;
        fixture.system = .init(io);
        fixture.no_stop = .init(false);
        fixture.tmp = testing.tmpDir(.{});
        errdefer fixture.tmp.cleanup();
        fixture.arena_state = .init(testing.allocator);
        errdefer fixture.arena_state.deinit();
        const arena = fixture.arena_state.allocator();
        try fixture.tmp.dir.createDirPath(io, "root");
        try fixture.tmp.dir.createDirPath(io, "home");
        const base = try paths.real_path(
            arena,
            io,
            try fixture.tmp.dir.realPathFileAlloc(io, ".", arena),
        );
        fixture.root = shared_root orelse try std.fs.path.join(arena, &.{ base, "root" });
        const home = try std.fs.path.join(arena, &.{ base, "home" });
        const env = try arena.dupe(
            []const u8,
            &.{ "PATH=/usr/bin:/bin:/usr/sbin:/sbin", try arena.print("HOME={s}", .{home}) },
        );
        const scratch = if (scratch_path.len > 0) scratch: {
            const relative = try std.fs.path.join(arena, &.{ "root", scratch_path });
            try fixture.tmp.dir.createDirPath(io, relative);
            break :scratch try std.fs.path.join(arena, &.{ fixture.root, scratch_path });
        } else "";
        try fixture.harness.init(.{
            .gpa = testing.allocator,
            .io = io,
            .clock = custom_clock orelse fixture.system.clock(),
            .guard = if (profiles.len > 1)
                @import("../sandbox/guard.zig").detect(arena, io, .seatbelt)
            else
                .{ .kind = .passthrough, .available = false },
            .profiles = profiles,
            .root = fixture.root,
            .env = env,
            .scratch = scratch,
            .spill_dir = try std.fs.path.join(arena, &.{ base, "spill" }),
            .bash = bash_path,
        });
    }

    /// Makes the root a checkout of its own. A missing-path hint looks for the same name in
    /// the checkout that holds the path; without this, that is the live checkout around
    /// .zig-cache, up to 50 000 entries for each miss.
    fn own_checkout(fixture: *Fixture) !void {
        try fixture.tmp.dir.createDirPath(testing.io, "root/.git");
    }

    fn deinit(fixture: *Fixture) void {
        fixture.harness.deinit();
        fixture.arena_state.deinit();
        fixture.tmp.cleanup();
    }

    fn bash(fixture: *Fixture, args_json: []const u8) catalog.Result {
        return fixture.bash_as(args_json, .script);
    }

    fn bash_as(
        fixture: *Fixture,
        args_json: []const u8,
        presentation: bash_module.Presentation,
    ) catalog.Result {
        return fixture.harness.run(
            fixture.arena_state.allocator(),
            .bash,
            args_json,
            true,
            &fixture.no_stop,
            presentation,
        );
    }

    fn check(
        fixture: *Fixture,
        command: []const u8,
        timeout_s: u32,
        stop: *const std.atomic.Value(bool),
    ) !outcome.Outcome {
        return fixture.harness.check(
            fixture.arena_state.allocator(),
            command,
            timeout_s,
            .words,
            stop,
        );
    }
};

fn skip_windows() !void {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
}

// reference: src/harness/status_test.odin:55
test "harness bash tool status: progress is separate from output" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const Seen = struct {
        bytes: ["checks 2/3".len]u8 = undefined,
        length: usize = 0,
        count: u32 = 0,

        fn publish(ptr: *anyopaque, line: []const u8) void {
            const seen: *@This() = @ptrCast(@alignCast(ptr));
            seen.count += 1;
            seen.length = line.len;
            if (line.len <= seen.bytes.len) @memcpy(seen.bytes[0..line.len], line);
        }
    };
    var seen: Seen = .{};
    const args =
        \\{"command":"printf 'checks 1/3\\n' >\"$YMIR_TOOL_STATUS\";
    ++
        \\ printf '%s' \"$YMIR_TOOL_STATUS\"; sleep 0.4;
    ++
        \\ printf 'checks 2/3\\n' >\"$YMIR_TOOL_STATUS\"; sleep 0.4"}
    ;
    const arena = fixture.arena_state.allocator();
    const result = fixture.harness.run_with(
        arena,
        .bash,
        args,
        .{
            .call_id = "progress",
            .structured = true,
            .helper = true,
            .status = .{ .context = &seen, .publish = Seen.publish },
        },
        &fixture.no_stop,
        .direct,
    );
    try testing.expect(!result.failed);
    try testing.expectEqual(seen.bytes.len, seen.length);
    try testing.expectEqualStrings("checks 2/3", &seen.bytes);
    try testing.expectEqual(2, seen.count);
    const details = try std.json.parseFromSliceLeaky(std.json.Value, arena, result.details_json, .{});
    const output = details.object.get("output") orelse return error.TestUnexpectedResult;
    const path = output.string;
    try testing.expect(path.len > 0);
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().access(testing.io, path, .{}));
    try testing.expect(std.mem.find(u8, result.text, "checks 1/3") == null);
}

// no reference test: git -C <reference-repo> grep -n -i -E
// "disk|statfs|free_bytes" a0301b53d -- src finds no disk guard or build slot.
test "harness bash build gate: a build frees its slot when it ends or fails" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const io = testing.io;
    const arena = fixture.arena_state.allocator();
    const base = try fixture.tmp.dir.realPathFileAlloc(io, ".", arena);
    const gate: build_gate.Config = .{
        .slots_dir = try std.fs.path.join(arena, &.{ base, "slots" }),
        .slots = 1,
        .floor_bytes = 0,
    };
    fixture.harness.procs.build_gate = gate;
    const never: std.atomic.Value(bool) = .init(false);
    const failed = fixture.bash(
        \\{"command":"exit 3 # zig build"}
    );
    try testing.expect(failed.failed);
    var after_fail = build_gate.take(io, gate, &never, 0, null).slot;
    after_fail.release(io);
    const passed = fixture.bash(
        \\{"command":"echo built # zig build"}
    );
    try testing.expect(!passed.failed);
    try testing.expectEqualStrings("built\n", passed.text);
    var after_pass = build_gate.take(io, gate, &never, 0, null).slot;
    after_pass.release(io);
}

// no reference test: git grep -i -E "disk|statfs|free_bytes" a0301b53d -- src (none)
test "harness bash build gate: a held slot holds builds, not other commands" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const io = testing.io;
    const arena = fixture.arena_state.allocator();
    const base = try fixture.tmp.dir.realPathFileAlloc(io, ".", arena);
    const gate: build_gate.Config = .{
        .slots_dir = try std.fs.path.join(arena, &.{ base, "slots" }),
        .slots = 1,
        .floor_bytes = 0,
    };
    fixture.harness.procs.build_gate = gate;
    const never: std.atomic.Value(bool) = .init(false);
    var held = build_gate.take(io, gate, &never, 0, null).slot;
    defer held.release(io);
    // Not a build: it runs at once.
    const plain = fixture.bash(
        \\{"command":"echo hi"}
    );
    try testing.expect(!plain.failed);
    try testing.expectEqualStrings("hi\n", plain.text);
    // A build waits for its time limit, then is refused and does not run.
    const held_build = fixture.bash(
        \\{"command":"touch ran # zig build","timeout":1}
    );
    try testing.expect(held_build.failed);
    try testing.expectEqualStrings(
        "Refused: no build slot became free in 1 s (1/1 held). No command ran. " ++
            "Run the build again when another build ends.",
        held_build.text,
    );
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(io, "root/ran", .{}));
}

// no reference test: git grep -i -E "disk|statfs|free_bytes" a0301b53d -- src (none)
test "harness bash build gate: a background build holds its slot until the job ends" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const io = testing.io;
    const arena = fixture.arena_state.allocator();
    const base = try fixture.tmp.dir.realPathFileAlloc(io, ".", arena);
    const gate: build_gate.Config = .{
        .slots_dir = try std.fs.path.join(arena, &.{ base, "slots" }),
        .slots = 1,
        .floor_bytes = 0,
    };
    fixture.harness.procs.build_gate = gate;
    const never: std.atomic.Value(bool) = .init(false);
    const started = fixture.bash(
        \\{"command":"while [ ! -f go ]; do sleep 0.01; done # zig build","background":true}
    );
    try testing.expect(!started.failed);
    // While the job runs, another build finds no free slot.
    const during = build_gate.take(io, gate, &never, 0, null);
    try testing.expect(during == .timed_out);
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "root/go", .data = "" });
    const details = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        started.details_json,
        .{},
    );
    const job = details.object.get("job") orelse return error.TestUnexpectedResult;
    const wait_args = try arena.print("{{\"job\":\"{s}\",\"wait\":10}}", .{job.string});
    const ended = fixture.bash(wait_args);
    try testing.expect(!ended.failed);
    // The job ended: its slot is free.
    var after = switch (build_gate.take(io, gate, &never, 0, null)) {
        .slot => |slot| slot,
        .unlimited, .stopped, .timed_out => return error.TestUnexpectedResult,
    };
    after.release(io);
}

// no reference test: git grep -i -E "disk|statfs|free_bytes" a0301b53d -- src (none)
test "harness bash build gate: free disk under the floor refuses a build and a check" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const io = testing.io;
    // No real volume has this much free: every build is under the floor.
    fixture.harness.procs.build_gate = .{ .floor_bytes = std.math.maxInt(u64) };
    const refused = fixture.bash(
        \\{"command":"touch ran # zig build"}
    );
    try testing.expect(refused.failed);
    try testing.expect(std.mem.startsWith(u8, refused.text, "Refused: the disk has "));
    try testing.expect(std.mem.endsWith(
        u8,
        refused.text,
        " GiB. No command ran. Free disk space first: delete the build folders of ended work " ++
            "(.zig-cache, zig-out), or report the block. Then run the build again.",
    ));
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(io, "root/ran", .{}));
    const check_result = try fixture.check("touch ran # zig build test", 5, &fixture.no_stop);
    try testing.expectEqual(outcome.State.not_started, check_result.state);
    try testing.expect(std.mem.startsWith(u8, check_result.report, "Refused: the disk has "));
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(io, "root/ran", .{}));
    // Not a build: the floor does not apply.
    const plain = fixture.bash(
        \\{"command":"echo hi"}
    );
    try testing.expectEqualStrings("hi\n", plain.text);
}

// Occupy every ordinary slot so the next model call uses a fresh shell.
const StatusProcs = @import("procs.zig");
const STATUS_HOLD_COUNT = StatusProcs.SLOTS_MAX;

fn hold_status_pool(shells: *StatusProcs, held: *[STATUS_HOLD_COUNT]StatusProcs.SlotId) !void {
    const acquire_attempts_max = 200;
    for (held) |*id| {
        for (0..acquire_attempts_max) |_| {
            // A merged call cannot use overflow. Its slot stays owned until take.
            id.* = shells.submit(.{ .command = "true", .streams = .merged }) catch |err|
                switch (err) {
                    error.Busy => {
                        try testing.io.sleep(.fromMilliseconds(10), .awake);
                        continue;
                    },
                    else => return err,
                };
            break;
        } else return error.Busy;
    }
}

// reference: src/harness/status_test.odin:96
test "harness bash tool status: full warm pool publishes fresh progress" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const shells = fixture.harness.shells() orelse return error.TestUnexpectedResult;
    var held: [STATUS_HOLD_COUNT]StatusProcs.SlotId = undefined;
    try hold_status_pool(shells, &held);
    const Fresh = struct {
        fn publish(ptr: *anyopaque, chunk: []const u8) void {
            const count: *u32 = @ptrCast(@alignCast(ptr));
            if (std.mem.eql(u8, chunk, "fresh checks")) count.* += 1;
        }
    };
    var count: u32 = 0;
    const result = fixture.harness.run_with(
        fixture.arena_state.allocator(),
        .bash,
        \\{"command":"printf 'fresh checks\\n' >\"$YMIR_TOOL_STATUS\"; sleep 0.5"}
    ,
        .{ .structured = true, .status = .{ .context = &count, .publish = Fresh.publish } },
        &fixture.no_stop,
        .direct,
    );
    try testing.expect(!result.failed);
    try testing.expect(std.mem.find(u8, result.details_json, "\"warm\":false") != null);
    try testing.expectEqual(1, count);
}

// reference: src/harness/status_test.odin:120
test "harness bash tool status: each warm and fresh call has a new path" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var previous: []const u8 = "";
    const calls_count = 4;
    for (0..calls_count) |index| {
        const shells = fixture.harness.shells() orelse return error.TestUnexpectedResult;
        var held: [STATUS_HOLD_COUNT]StatusProcs.SlotId = undefined;
        if (index == 2) try hold_status_pool(shells, &held);
        const result = fixture.bash_as(
            \\{"command":"/usr/bin/printenv YMIR_TOOL_STATUS"}
        ,
            .direct,
        );
        if (index == 2) {
            try testing.expect(std.mem.find(u8, result.details_json, "\"warm\":false") != null);
            for (held) |id| shells.cancel(id, .interrupt);
            const arena = fixture.arena_state.allocator();
            for (held) |id| {
                try testing.expect(shells.wait(id, &fixture.no_stop, std.time.ns_per_s, true));
                _ = try shells.take(id, arena);
            }
        }
        const split = std.mem.cutScalar(u8, result.text, '\n') orelse
            return error.TestUnexpectedResult;
        const path = split[0];
        try testing.expect(path.len > 0);
        try testing.expect(!std.mem.eql(u8, path, previous));
        try testing.expectError(error.FileNotFound, Io.Dir.cwd().access(testing.io, path, .{}));
        previous = path;
    }
}

// reference: src/harness/status_posix_test.odin:12
test "harness bash tool status: private directories, file and late writer" {
    // skip: requires POSIX (not supported on Windows).
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const format = if (builtin.os.tag == .macos) "stat -f %Lp" else "stat -c %a";
    const script = try arena.print(
        "s=$YMIR_TOOL_STATUS; d=${{s%/*}}; {s} \"${{d%/*}}\" \"$d\" \"$s\"; " ++
            "touch \"$s.leftover\"; printf '%s' \"$s\"",
        .{format},
    );
    const args = try std.json.Stringify.valueAlloc(arena, .{ .command = script }, .{});
    const checked = fixture.bash(args);
    try testing.expect(!checked.failed);
    const modes = "700\n700\n600\n";
    try testing.expect(std.mem.startsWith(u8, checked.text, modes));
    const path = checked.text[modes.len..];
    try testing.expect(std.mem.startsWith(u8, std.fs.path.basename(path), "status-"));
    const dir = std.fs.path.dirname(path).?;
    try testing.expect(std.mem.startsWith(u8, std.fs.path.basename(dir), "call-"));
    const owner = std.fs.path.basename(std.fs.path.dirname(dir).?);
    const prefix = try arena.print("ymir-tool-status-{d}-", .{std.c.getpid()});
    try testing.expect(std.mem.startsWith(u8, owner, prefix));
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().access(testing.io, dir, .{}));
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().access(testing.io, path, .{}));
    const sibling = try arena.print("{s}.leftover", .{path});
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().access(testing.io, sibling, .{}));
}

test "harness bash tool status: a writer that outlives its call cannot restore the file" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const io = testing.io;
    // The writer stays in the command's group. It waits until the receiver has the finished result.
    const command = "(for ((i=0;i<500;i++)); do test -f go && break; sleep .01; done; " ++
        "if ((i == 500)); then echo timeout >done; exit 2; fi; " ++
        "printf late >\"$YMIR_TOOL_STATUS\"; echo $? >done) >/dev/null 2>&1 & " ++
        "printf '%s' \"$YMIR_TOOL_STATUS\"";
    const args = try std.json.Stringify.valueAlloc(fixture.arena_state.allocator(), .{
        .command = command,
    }, .{});
    const result = fixture.bash(args);
    try testing.expect(!result.failed);
    try testing.expect(std.fs.path.isAbsolute(result.text));
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "root/go", .data = "" });
    var buffer: [16]u8 = undefined;
    for (0..500) |_| {
        if (fixture.tmp.dir.readFile(io, "root/done", &buffer)) |data| {
            if (data.len > 0) {
                try testing.expectEqualStrings("1\n", data);
                break;
            }
        } else |err| if (err != error.FileNotFound) return err;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.TestUnexpectedResult;
    const dir = std.fs.path.dirname(result.text).?;
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, dir, .{}));
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, result.text, .{}));
}

test "harness files: a byte read checks its open library root for each call" {
    const files = @import("files.zig");
    const Scope = struct {
        path: []const u8,
        calls: u8 = 0,
        refused: bool = false,
        correct: bool = true,

        fn check(
            ptr: *anyopaque,
            _: std.mem.Allocator,
            path: []const u8,
        ) error{OutOfMemory}![]const u8 {
            const scope: *@This() = @ptrCast(@alignCast(ptr));
            scope.calls += 1;
            scope.correct = scope.correct and std.mem.eql(u8, scope.path, path);
            return if (scope.refused) "denied" else "";
        }
    };
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    var dir = try fixture.tmp.dir.openDir(testing.io, "root", .{});
    defer dir.close(testing.io);
    try dir.writeFile(testing.io, .{ .sub_path = "page", .data = "yes" });
    var scope: Scope = .{ .path = try std.fs.path.join(arena, &.{ fixture.root, "page" }) };
    const context: files.Context = .{
        .root = fixture.root,
        .io = testing.io,
        .library_root = fixture.root,
        .library_handle = dir,
        .library_name = "lib",
        .library_scope = .{ .context = &scope, .check = Scope.check },
    };
    const args = files.Args.parse(arena,
        \\{"path":"page","whole":true,"byte":0,"bytes":true}
    );
    const allowed = try files.read(arena, &context, args, false);
    try testing.expectEqualStrings("3\nyes", allowed.text);
    try testing.expect(!allowed.failed);
    try testing.expectEqual(1, scope.calls);
    scope.refused = true;
    const denied = try files.read(arena, &context, args, false);
    try testing.expect(denied.failed);
    try testing.expectEqualStrings("cannot read lib:page: Permission_Denied", denied.text);
    try testing.expectEqual(2, scope.calls);
    try testing.expect(scope.correct);
}

test "harness bash: output, exit, time limit and structured details" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const ok = fixture.bash(
        \\{"command":"printf 'a\\033[31mred\\033[0m\\n'"}
    );
    try testing.expect(!ok.failed);
    try testing.expectEqualStrings("ared\n", ok.text);
    const details = try std.json.parseFromSlice(
        std.json.Value,
        testing.allocator,
        ok.details_json,
        .{},
    );
    defer details.deinit();
    try testing.expectEqual(@as(i64, 0), details.value.object.get("exit").?.integer);
    try testing.expectEqual(@as(i64, 1), details.value.object.get("lines").?.integer);
    // Only the fields of the reference shape: the text is the output.
    for ([_][]const u8{ "state", "output", "truncated" }) |name| {
        try testing.expect(details.value.object.get(name) == null);
    }

    const failed = fixture.bash(
        \\{"command":"echo no; exit 2"}
    );
    try testing.expect(failed.failed);
    try testing.expect(std.mem.startsWith(u8, failed.text, "no\n[exit 2 · "));
    try testing.expect(std.mem.endsWith(u8, failed.text, " ms]\n"));

    const silent = fixture.bash(
        \\{"command":"exit 3"}
    );
    try testing.expect(silent.failed);
    try testing.expect(std.mem.startsWith(u8, silent.text, "(no output)\n[exit 3 · "));

    const timed = fixture.bash(
        \\{"command":"sleep 30","timeout":1}
    );
    try testing.expect(timed.failed);
    try testing.expect(std.mem.startsWith(u8, timed.text, "(no output)\n[exit 137 · "));
    try testing.expect(std.mem.find(u8, timed.text, " · timed out after 1 s]\n") != null);

    // 100,000 lines (588,895 bytes): the line cap of a direct call keeps 500 lines from the
    // head (1,892 bytes) and 1,500 from the end (9,001 bytes); the cut line names the spill
    // file. A script's call keeps the head only (its own test).
    const long = fixture.bash_as(
        \\{"command":"seq 1 100000"}
    , .direct);
    try testing.expect(!long.failed);
    try testing.expect(std.mem.startsWith(u8, long.text, "1\n2\n3\n"));
    try testing.expect(std.mem.find(u8, long.text, "\n99999\n100000\n[exit 0 · ") != null);
    const note_start = std.mem.find(
        u8,
        long.text,
        "500\n[… 578,002 bytes cut (lines 501–98500); whole output: ",
    ).?;
    try testing.expectEqual(@as(usize, 1892 - 4), note_start);
    const note_end = std.mem.find(u8, long.text, " — read/grep it]\n98501\n").?;
    const spill_path = long.text[std.mem.find(
        u8,
        long.text,
        "whole output: ",
    ).? + "whole output: ".len .. note_end];
    const spilled = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        spill_path,
        testing.allocator,
        .limited(1 << 20),
    );
    defer testing.allocator.free(spilled);
    try testing.expectEqual(@as(usize, 588895), spilled.len);
    // The kept lines, the cut line and the facts line.
    try testing.expectEqual(@as(usize, 2000), std.mem.count(u8, long.text, "\n") - 2);

    const missing = fixture.bash(
        \\{"timeout":5}
    );
    try testing.expect(missing.failed);
    try testing.expectEqualStrings("command is empty", missing.text);
}

test "harness bash: the changed files line and the details of a command in a repository" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const init = fixture.bash(
        \\{"command":"git init -q"}
    );
    // skip: missing git binary on PATH.
    if (init.failed) return error.SkipZigTest;
    const made = fixture.bash(
        \\{"command":"echo hi > made.txt; echo 'k.c:2:1: error: boom' >&2; exit 2"}
    );
    try testing.expect(made.failed);
    try testing.expect(std.mem.find(
        u8,
        made.text,
        "]\n[changed: made.txt]\n[errors: 1]\n  k.c:2:1 error: boom\n",
    ) != null);
    const details = try std.json.parseFromSlice(
        std.json.Value,
        testing.allocator,
        made.details_json,
        .{},
    );
    defer details.deinit();
    const fields = details.value.object;
    try expect_keys(&.{
        "exit",  "ms",   "stdout_bytes", "stderr_bytes", "warm",   "lines",
        "bytes", "tail", "cwd",          "files",        "errors",
    }, fields);
    // The details bytes in the reference shape and order: no other field.
    const cwd = fields.get("cwd").?.string;
    const ms = fields.get("ms").?.integer;
    try testing.expectEqualStrings(try fixture.arena_state.allocator().print(
        "{{\"exit\":2,\"ms\":{d},\"stdout_bytes\":0,\"stderr_bytes\":21,\"warm\":true," ++
            "\"lines\":2,\"bytes\":21,\"tail\":\"[stderr]\\nk.c:2:1: error: boom\"," ++
            "\"cwd\":\"{s}\",\"files\":[\"made.txt\"],\"errors\":[{{\"file\":\"k.c\",\"line\":2," ++
            "\"col\":1,\"text\":\"error: boom\"}}]}}",
        .{ ms, cwd },
    ), made.details_json);
    try testing.expectEqual(@as(i64, 2), fields.get("exit").?.integer);
    try testing.expectEqual(@as(i64, 0), fields.get("stdout_bytes").?.integer);
    try testing.expectEqual(@as(i64, 21), fields.get("stderr_bytes").?.integer);
    try testing.expectEqual(@as(i64, 21), fields.get("bytes").?.integer);
    try testing.expectEqual(@as(i64, 2), fields.get("lines").?.integer);
    try testing.expect(fields.get("warm").?.bool);
    try testing.expectEqualStrings("[stderr]\nk.c:2:1: error: boom", fields.get("tail").?.string);
    try testing.expectEqualStrings("made.txt", fields.get("files").?.array.items[0].string);
    // A command that only looks runs no git status; a direct call has no tail.
    const look = fixture.bash_as(
        \\{"command":"ls"}
    , .direct);
    try testing.expect(std.mem.find(u8, look.text, "[changed: ") == null);
    const looked = try std.json.parseFromSlice(
        std.json.Value,
        testing.allocator,
        look.details_json,
        .{},
    );
    defer looked.deinit();
    try testing.expectEqual(@as(usize, 0), looked.value.object.get("files").?.array.items.len);
    try testing.expect(looked.value.object.get("tail") == null);
    // A timeout names how the command was stopped.
    const timed = fixture.bash(
        \\{"command":"sleep 30","timeout":0.3}
    );
    const timed_details = try std.json.parseFromSlice(
        std.json.Value,
        testing.allocator,
        timed.details_json,
        .{},
    );
    defer timed_details.deinit();
    try testing.expectEqualStrings("timeout", timed_details.value.object.get("killed").?.string);
}

test "harness bash: a known check or test command gets its block in place of the errors" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const io = testing.io;
    const arena = fixture.arena_state.allocator();
    fixture.harness.checks = .{ .languages = try languages.merge(arena, &.{}) };
    try fixture.tmp.dir.createDirPath(io, "root/src/m");
    const sources = [_][2][]const u8{
        .{ "root/src/m/window.odin", "package m\n\n" ++
            "window_sum :: proc(xs: []int, n: int) -> int {\n\ts := 0\n" ++
            "\tfor i in 0 ..< n - 1 {\n\t\ts += xs[i]\n\t}\n\treturn s\n}\n" },
        .{ "root/out.txt", "[ERROR] --- [2026-11-11 10:53:27] [m_test.odin:7:test_peak()] " ++
            "expected 12, got 3\n\nFinished 3 tests in 88µs. 2 tests failed.\n" ++
            " - m.test_crash \tBounds check failed: 1 is out of range 0..<1\n" ++
            " - m.test_peak  \texpected 12, got 3\n" },
        // A fake odin: "check" prints one error, else the test output; both exit 1.
        .{ "root/odin", "#!/bin/sh\nif [ \"$1\" = check ]; then echo " ++
            "\"$PWD/src/m/window.odin(6:8) Error: Undeclared name: xz\" >&2; " ++
            "else cat out.txt; fi\nexit 1\n" },
    };
    for (sources) |file| {
        try fixture.tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
    }
    try testing.expect(!fixture.bash(
        \\{"command":"chmod +x odin"}
    ).failed);
    for ([_]bash_module.Presentation{ .direct, .script }) |presentation| {
        const check = fixture.bash_as(
            \\{"command":"PATH=$PWD:$PATH odin check src/m -vet"}
        , presentation);
        try testing.expect(check.failed);
        try testing.expect(std.mem.find(u8, check.text, "Undeclared name: xz\n[exit 1") != null);
        try testing.expect(std.mem.find(
            u8,
            check.text,
            "[check · odin check] 1 errors\nsrc/m/window.odin:6:8 in window_sum:",
        ) != null);
        try testing.expect(std.mem.find(u8, check.text, "[errors: ") == null);
        // A piped test run exits 0 (tail's): a direct call still gets the block; a script's
        // call that did not fail gives its output alone.
        const piped = fixture.bash_as(
            \\{"command":"PATH=$PWD:$PATH odin test src/m 2>&1 | tail -3"}
        , presentation);
        try testing.expect(!piped.failed);
        const block = std.mem.find(u8, piped.text, "[tests · odin test] FAIL 2 of 3 tests\n");
        switch (presentation) {
            .direct => {
                try testing.expect(std.mem.find(u8, piped.text, "[exit 0") != null);
                try testing.expect(block != null);
            },
            .script, .user => try testing.expect(block == null),
        }
        const other = fixture.bash_as(
            \\{"command":"PATH=$PWD:$PATH odin version; echo fine"}
        , presentation);
        try testing.expect(std.mem.find(u8, other.text, "[tests ·") == null);
        try testing.expect(std.mem.find(u8, other.text, "[check ·") == null);
    }
}

test "harness bash: a timeout ends with the stack of the stuck process, read before the kill" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    for ([_]bash_module.Presentation{ .direct, .script }) |presentation| {
        const result = fixture.bash_as(
            \\{"command":"sleep 30","timeout":1}
        , presentation);
        try testing.expect(result.failed);
        const at = std.mem.find(u8, result.text, "stack of ") orelse {
            // Only macOS has a stack tool on every machine (sample).
            if (builtin.os.tag != .macos) continue;
            return error.TestUnexpectedResult;
        };
        try testing.expect(std.mem.find(u8, result.text, " · timed out after 1 s]\n") != null);
        try testing.expect(std.mem.endsWith(u8, result.text[0..at], "state and output later " ++
            "with job=ID.\n"));
        try testing.expect(std.mem.startsWith(u8, result.text[at..], "stack of sleep (pid "));
        try testing.expect(std.mem.find(u8, result.text[at..], "):\n") != null);
        try testing.expect(std.mem.endsWith(u8, result.text, "\n"));
        if (builtin.os.tag == .macos) {
            try testing.expect(std.mem.find(u8, result.text[at..], ", via sample):\n") != null);
            try testing.expect(std.mem.find(u8, result.text[at..], "nanosleep") != null);
        }
    }
    // A command that ends in time has no stack.
    const quick = fixture.bash(
        \\{"command":"echo hi","timeout":5}
    );
    try testing.expect(std.mem.find(u8, quick.text, "stack of ") == null);
}

test "harness bash: a script's call past the cap keeps its head and ends with the cut marker" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const io = testing.io;
    const arena = fixture.arena_state.allocator();
    const marker = "[ymir: output cut here; this text is incomplete: ";
    // 6000 lines of 10 bytes and a stderr line: over the line limit, over HEAD_MAX (a spill
    // file of the process thread).
    const lines_command =
        \\{"command":"seq -f 'line %04g' 6000; echo warn >&2","structured":true}
    ;
    const big = fixture.bash_as(lines_command, .script);
    try testing.expect(!big.failed);
    const at = std.mem.find(u8, big.text, marker).?;
    try testing.expectEqual(20_000, at);
    try testing.expect(std.mem.startsWith(u8, big.text, "line 0001\nline 0002\n"));
    try testing.expect(std.mem.endsWith(u8, big.text[0..at], "line 2000\n"));
    const details = try std.json.parseFromSlice(std.json.Value, arena, big.details_json, .{});
    const spill_path = details.value.object.get("spill").?.string;
    try testing.expectEqualStrings(try std.mem.concat(arena, u8, &.{
        marker,
        "20,000 of 60,014 bytes, lines 1–2000 of 6002; whole output: ",
        spill_path,
        "; read that file, not this text]\n",
    }), big.text[at..]);
    try testing.expect(std.mem.find(u8, big.text, "[exit ") == null);
    try testing.expect(std.mem.find(u8, big.text, "bytes cut") == null);
    const whole = try Io.Dir.cwd().readFileAlloc(io, spill_path, arena, .limited(1 << 20));
    try testing.expectEqual(60_014, whole.len);
    try testing.expect(std.mem.endsWith(u8, whole, "line 6000\n[stderr]\nwarn\n"));
    // Past HEAD_MAX the marker counts the clean text, not the raw bytes: each \r is dropped.
    const carriage = fixture.bash_as(
        \\{"command":"seq -f 'line %04g' 6000 | awk '{printf \"%s\\r\\n\", $0}'"}
    , .script);
    const carriage_at = std.mem.find(u8, carriage.text, marker).?;
    try testing.expect(std.mem.startsWith(
        u8,
        carriage.text[carriage_at + marker.len ..],
        "20,000 of 60,000 bytes, lines 1–2000 of 6000; whole output: ",
    ));
    // Under HEAD_MAX with too many lines and a failure: the trailer, then the marker last;
    // the spill file is written here.
    const failed = fixture.bash_as(
        \\{"command":"seq -f 'line %04g' 3000; exit 1"}
    , .script);
    try testing.expect(failed.failed);
    const mark_at = std.mem.find(u8, failed.text, marker).?;
    try testing.expect(std.mem.find(u8, failed.text[20_000..mark_at], "[exit 1 · ") != null);
    try testing.expect(std.mem.find(u8, failed.text[mark_at..], "20,000 of 30,000 bytes, " ++
        "lines 1–2000 of 3000; whole output: ") != null);
    try testing.expect(std.mem.endsWith(u8, failed.text, "; read that file, not this text]\n"));
    // A direct call keeps the middle cut; a small script call is whole.
    const direct = fixture.bash_as(lines_command, .direct);
    try testing.expect(std.mem.find(u8, direct.text, " bytes cut (lines ") != null);
    try testing.expect(std.mem.find(u8, direct.text, marker) == null);
    const small = fixture.bash_as(
        \\{"command":"printf 'a\\nb\\n'"}
    , .script);
    try testing.expectEqualStrings("a\nb\n", small.text);
}

test "harness bash: a change notice reaches the raw spill and the binary count" {
    // skip: macOS-only test.
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    for ([_]bool{ false, true }) |binary| {
        var fixture: Fixture = undefined;
        try fixture.init_profiles("/bin/bash", &.{ null, .{} });
        defer fixture.deinit();
        const shells = fixture.harness.shells().?;
        // skip: macOS Seatbelt sandbox-exec unavailable in this environment.
        if (!shells.guard.available) return error.SkipZigTest;
        const arena = fixture.arena_state.allocator();
        const id = try shells.submit(.{ .command = ":", .profile = 1, .track_sandbox = true });
        try testing.expect(shells.wait(id, &fixture.no_stop, std.time.ns_per_s * 5, false));
        try testing.expect((try shells.take(id, arena)).end.success());
        const result = fixture.bash(if (binary)
            \\{"command":"head -c 52000 /dev/zero >&2"}
        else
            \\{"command":"printf '%051190d' 0 >&2"}
        );
        const obj = (try std.json.parseFromSliceLeaky(
            std.json.Value,
            arena,
            result.details_json,
            .{},
        )).object;
        const file = obj.get("spill") orelse return error.TestUnexpectedResult;
        const raw = try Io.Dir.cwd().readFileAlloc(testing.io, file.string, arena, .limited(53000));
        const notice = "ymir: the OS sandbox changed: off for new commands.\n";
        const n: usize = if (binary) 52000 else 51190;
        try testing.expectEqual(9 + n + notice.len, raw.len);
        try testing.expect(std.mem.startsWith(u8, raw, "[stderr]\n"));
        try testing.expectEqualStrings(notice, raw[9 + n ..]);
        const count: i64 = @intCast(n + notice.len);
        try testing.expectEqual(count, obj.get("stderr_bytes").?.integer);
        if (binary) {
            const note = try arena.print("[binary output: 52,052 bytes; whole output: {s}]", .{
                file.string,
            });
            try testing.expect(std.mem.find(u8, result.text, note) != null);
        }
    }
}

test "harness bash: direct paths shrink before the output cut" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const result = fixture.bash_as(
        \\{"command":"for ((i=0;i<1600;i++)); do printf '%s/x\\n' \"$PWD\"; done"}
    , .direct);
    try testing.expect(!result.failed);
    const end = std.mem.find(u8, result.text, "[exit 0 · ") orelse
        return error.TestUnexpectedResult;
    try testing.expectEqual(3200, end);
    for (0..1600) |i| try testing.expectEqualStrings("x\n", result.text[i * 2 ..][0..2]);
    const obj = (try std.json.parseFromSliceLeaky(
        std.json.Value,
        fixture.arena_state.allocator(),
        result.details_json,
        .{},
    )).object;
    const raw: i64 = @intCast(1600 * (fixture.root.len + 3));
    try testing.expectEqual(raw, obj.get("stdout_bytes").?.integer);
    try testing.expect(obj.get("spill") == null);
}

test "harness bash: a failed spill save keeps the clean counts and names no file" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    // The capture cannot create a log under a regular file.
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "spill", .data = "blocked" });
    const result = fixture.bash(
        \\{"command":"awk 'BEGIN {for (i=0;i<16000;i++) printf \"ab\\r\\n\"}'"}
    );
    try testing.expect(!result.failed);
    const marker = "[ymir: output cut here; this text is incomplete: " ++
        "6,000 of 48,000 bytes, lines 1–2000 of 16000; the whole output was not saved]\n";
    try testing.expectEqual(6000 + marker.len, result.text.len);
    for (0..2000) |i| try testing.expectEqualStrings("ab\n", result.text[i * 3 ..][0..3]);
    try testing.expectEqualStrings(marker, result.text[6000..]);
}

test "harness bash: a short stderr spill keeps the same clean cut" {
    try skip_windows();
    for ([_]bool{ false, true }) |short| {
        var fixture: Fixture = undefined;
        try fixture.init();
        defer fixture.deinit();
        const arena = fixture.arena_state.allocator();
        const command = "awk 'BEGIN {for(i=0;i<15997;i++) printf \"ab\\r\\n\"}' >&2";
        // Replace the source of the final stderr copy with a real one-byte file.
        const source = if (short) command ++
            "; for i in {1..200}; do set -- ../spill/call-*.txt; " ++
            "test -s \"$1\" && break; sleep .01; done; " ++
            "mv \"$1\" \"$1.old\" && printf x >\"$1\"" else command;
        const args = try std.json.Stringify.valueAlloc(arena, .{ .command = source }, .{});
        const result = fixture.bash(args);
        try testing.expect(!result.failed);
        const obj = (try std.json.parseFromSliceLeaky(
            std.json.Value,
            arena,
            result.details_json,
            .{},
        )).object;
        const path = obj.get("spill");
        try testing.expectEqual(!short, path != null);
        const location = if (path) |value| blk: {
            const raw = try Io.Dir.cwd().readFileAlloc(
                testing.io,
                value.string,
                arena,
                .limited(65536),
            );
            try testing.expectEqual(9 + 15997 * 4, raw.len);
            break :blk try arena.print(
                "whole output: {s}; read that file, not this text",
                .{value.string},
            );
        } else "the whole output was not saved";
        const prefix = "[stderr]\n";
        try testing.expectEqualStrings(prefix, result.text[0..prefix.len]);
        for (0..1999) |i| try testing.expectEqualStrings("ab\n", result.text[9 + 3 * i ..][0..3]);
        const marker = try arena.print("[ymir: output cut here; this text is incomplete: " ++
            "6,006 of 48,000 bytes, lines 1–2000 of 15998; {s}]\n", .{location});
        try testing.expectEqualStrings(marker, result.text[6006..]);
    }
}

test "harness bash: the 65th live group reports why its service ended" {
    // skip: macOS-only test.
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const args = "{\"command\":\"sleep 300 & echo $!\"}";
    for (0..64) |_| {
        const kept = fixture.bash(args);
        try testing.expect(!kept.failed);
        const pid = try std.fmt.parseInt(i32, std.mem.trimEnd(u8, kept.text, "\n"), 10);
        try testing.expectEqual(0, std.c.kill(pid, @fromBackingInt(0)));
    }
    for ([_]bash_module.Presentation{ .script, .direct }) |mode| {
        const full = fixture.bash_as(args, mode);
        try testing.expect(full.failed);
        try testing.expectEqualStrings("bash ended the new background processes: " ++
            "this run already keeps 64 live process groups", full.text);
    }
}

test "harness bash: a full shell pool runs a fresh command until EOF" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const shells = fixture.harness.shells().?;
    const arena = fixture.arena_state.allocator();
    // Each request owns its slot until take, even if its command ends early.
    const Procs = @import("procs.zig");
    const status_args = "{\"command\":\"printf %s \\\"$YMIR_TOOL_STATUS\\\"\"}";
    const warm_path = fixture.bash(status_args).text;
    try testing.expect(std.fs.path.isAbsolute(warm_path));
    var held: [Procs.SLOTS_MAX]Procs.SlotId = undefined;
    var count: usize = 0;
    defer {
        for (held[0..count]) |id| shells.cancel(id, .kill);
        for (held[0..count]) |id| {
            if (shells.wait(id, &fixture.no_stop, null, false)) _ = shells.take(id, arena) catch {};
        }
    }
    for (&held) |*id| {
        // A spare can still be starting. Wait until its slot accepts a command.
        for (0..200) |_| {
            id.* = shells.submit(.{ .command = "sleep 20" }) catch |err| switch (err) {
                error.Busy => {
                    try testing.io.sleep(.fromMilliseconds(10), .awake);
                    continue;
                },
                else => return err,
            };
            break;
        } else return error.Busy;
        count += 1;
    }
    const result = fixture.bash(
        \\{"command":"printf one; printf two >&2; (sleep .4; printf three) &"}
    );
    try testing.expectEqualStrings("onetwothree", result.text);
    const obj = (try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        result.details_json,
        .{},
    )).object;
    try testing.expect(!obj.get("warm").?.bool);
    try testing.expectEqual(11, obj.get("stdout_bytes").?.integer);
    try testing.expectEqual(0, obj.get("stderr_bytes").?.integer);
    try testing.expect(obj.get("cwd") == null);
    const fresh_path = fixture.bash(status_args).text;
    try testing.expect(std.fs.path.isAbsolute(fresh_path));
    try testing.expect(!std.mem.eql(u8, warm_path, fresh_path));
    const signalled = fixture.bash("{\"command\":\"kill -TERM $$\"}");
    const signal = (try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        signalled.details_json,
        .{},
    )).object;
    try testing.expect(signalled.failed);
    try testing.expectEqual(15, signal.get("exit").?.integer);
    try testing.expect(signal.get("shell_ended") == null);
    try testing.expect(!signal.get("warm").?.bool);
    const timed = fixture.bash("{\"command\":\"trap 'exit 23' TERM; sleep 20\",\"timeout\":0.5}");
    const timeout = (try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        timed.details_json,
        .{},
    )).object;
    try testing.expect(timed.failed);
    try testing.expectEqual(23, timeout.get("exit").?.integer);
    try testing.expectEqualStrings("timeout", timeout.get("killed").?.string);
    try testing.expect(timeout.get("shell_ended") == null);
    if (builtin.os.tag == .macos) {
        const outside = fixture.bash(
            \\{"command":"set -m; sleep 12 & echo $! >member; exit 4","timeout":0.5}
        );
        const end = (try std.json.parseFromSliceLeaky(
            std.json.Value,
            arena,
            outside.details_json,
            .{},
        )).object;
        try testing.expectEqualStrings("timeout", end.get("killed").?.string);
        try testing.expectEqual(4, end.get("exit").?.integer);
        var buf: [32]u8 = undefined;
        const value = try fixture.tmp.dir.readFile(testing.io, "root/member", &buf);
        const pid = try std.fmt.parseInt(i32, std.mem.trimEnd(u8, value, "\n"), 10);
        try testing.expectEqual(std.c.E.SRCH, std.c.errno(std.c.kill(pid, @fromBackingInt(0))));
    }
}

test "harness bash: an unconfigured shell gives the foreground failure facts" {
    var fixture: Fixture = undefined;
    try fixture.init_shell("");
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    for ([_]bash_module.Presentation{ .direct, .script }) |mode| {
        const result = fixture.bash_as("{\"command\":\"echo unreachable\"}", mode);
        try testing.expect(result.failed);
        const failure = "cannot start bash: ENOENT";
        try testing.expectEqualStrings(failure ++ "\n[exit -1 · 0 ms]\n", result.text);
        const json = result.details_json;
        const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
        const facts = value.object;
        try testing.expectEqual(-1, facts.get("exit").?.integer);
        try testing.expectEqual(@as(i64, failure.len), facts.get("stdout_bytes").?.integer);
        try testing.expect(!facts.get("warm").?.bool);
        if (mode == .script) try testing.expectEqualStrings(failure, facts.get("tail").?.string);
    }
}

test "harness bash: a missing shell reports the spawn error" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init_shell("/no-such-ymir-test-folder/bash");
    defer fixture.deinit();
    const result = fixture.bash("{\"command\":\"printf unreachable\"}");
    try testing.expect(result.failed);
    const arena = fixture.arena_state.allocator();
    const obj = (try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        result.details_json,
        .{},
    )).object;
    const expected = try arena.print("cannot start bash: ENOENT\n[exit -1 · {d} ms]\n", .{
        obj.get("ms").?.integer,
    });
    try testing.expectEqualStrings(expected, result.text);
    try testing.expect(!obj.get("warm").?.bool);
    try testing.expectEqualStrings("cannot start bash: ENOENT", obj.get("tail").?.string);
}

test "harness bash: text and details use the same clean streams" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const Case = struct {
        command: []const u8,
        clean: []const u8,
        raw: usize,
        binary: bool = false,
    };
    const cases = [_]Case{
        .{ .command = "printf 'a\\033]x\\ny\\007b'", .clean = "ab", .raw = 8 },
        .{ .command = "printf '\\000'", .clean = "", .raw = 1, .binary = true },
        .{
            .command = "printf '\\033]'; printf '%060000d' 0; printf '\\007ok'",
            .clean = "ok",
            .raw = 60005,
        },
        .{
            .command = "printf 'start\\033]'; printf '%070000d' 0; printf '\\007end'",
            .clean = "startend",
            .raw = 70011,
        },
    };
    for (cases) |case| {
        const args = try std.json.Stringify.valueAlloc(arena, .{ .command = case.command }, .{});
        for ([_]bash_module.Presentation{ .script, .direct }) |mode| {
            const result = fixture.bash_as(args, mode);
            try testing.expect(!result.failed);
            const value = try std.json.parseFromSliceLeaky(
                std.json.Value,
                arena,
                result.details_json,
                .{},
            );
            const obj = value.object;
            const ms = obj.get("ms").?.integer;
            const path = if (case.binary) obj.get("spill").?.string else "";
            const clean = if (case.binary)
                try arena.print("[binary output: 1 bytes; whole output: {s}]\n", .{path})
            else
                case.clean;
            const text = if (mode == .script) clean else try arena.print(
                "{s}{s}[exit 0 · {d} ms]\n",
                .{ clean, if (case.binary) "" else "\n", ms },
            );
            try testing.expectEqualStrings(text, result.text);
            const spill = if (case.binary) try arena.print(",\"spill\":\"{s}\"", .{path}) else "";
            const tail = if (mode == .script) try arena.print(",\"tail\":\"{s}\"", .{
                std.mem.trimEnd(u8, clean, "\n"),
            }) else "";
            const expected = try arena.print(
                "{{\"exit\":0,\"ms\":{d},\"stdout_bytes\":{d},\"stderr_bytes\":0,\"warm\":true," ++
                    "\"lines\":1,\"bytes\":{d}{s}{s},\"cwd\":\"{s}\",\"files\":[],\"errors\":[]}}",
                .{ ms, case.raw, case.raw, spill, tail, fixture.root },
            );
            try testing.expectEqualStrings(expected, result.details_json);
        }
    }
}

test "harness bash: script details keep the last whole character and the last thirty lines" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const long = fixture.bash(
        \\{"command":"for ((i=0;i<1024;i++)); do printf é; done; echo z"}
    );
    try testing.expect(!long.failed);
    const bytes = try std.json.parseFromSlice(std.json.Value, arena, long.details_json, .{});
    const tail = bytes.value.object.get("tail") orelse return error.MissingTail;
    // The 2048-byte suffix starts inside the first é. Only the next 1023 and the z fit.
    var expected: std.ArrayList(u8) = .empty;
    for (0..1023) |_| try expected.appendSlice(arena, "é");
    try expected.append(arena, 'z');
    try testing.expectEqualStrings(expected.items, tail.string);

    const lines = fixture.bash(
        \\{"command":"seq 32"}
    );
    try testing.expect(!lines.failed);
    const details = try std.json.parseFromSlice(std.json.Value, arena, lines.details_json, .{});
    const last = details.value.object.get("tail") orelse return error.MissingTail;
    const expected_lines = "3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n" ++
        "20\n21\n22\n23\n24\n25\n26\n27\n28\n29\n30\n31\n32";
    try testing.expectEqualStrings(expected_lines, last.string);
}

// reference: src/harness/model_text_test.odin:46
test "reference test_bash_cwd_relative: receiver" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const command =
        \\{"command":"printf '%s/src/a.odin:3:1: Error: x\\n' \"$PWD\"; exit 1","structured":true}
    ;
    const direct = fixture.bash_as(command, .direct);
    try testing.expect(direct.failed);
    try testing.expect(std.mem.startsWith(
        u8,
        direct.text,
        "src/a.odin:3:1: Error: x\n[exit 1 · ",
    ));
    try testing.expect(std.mem.find(u8, direct.text, fixture.root) == null);
    // The details keep the absolute path.
    const absolute = try std.fs.path.join(
        fixture.arena_state.allocator(),
        &.{ fixture.root, "src/a.odin" },
    );
    const details = try std.json.parseFromSlice(
        std.json.Value,
        testing.allocator,
        direct.details_json,
        .{},
    );
    defer details.deinit();
    const errors = details.value.object.get("errors").?.array.items;
    try testing.expectEqual(@as(usize, 1), errors.len);
    try testing.expectEqualStrings(absolute, errors[0].object.get("file").?.string);

    const script = fixture.bash_as(command, .script);
    try testing.expect(std.mem.startsWith(u8, script.text, absolute));
    const success = fixture.bash_as(
        \\{"command":"printf '%s/a\n' \"$PWD\""}
    , .script);
    try testing.expect(!success.failed);
    const expected = try fixture.arena_state.allocator().print("{s}/a\n", .{fixture.root});
    try testing.expectEqualStrings(expected, success.text);
}

test "harness bash: a direct call's cap decides on the relative text, not on the raw bytes" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    // Each stream stays in memory; both raw are over the cap, both relative are far under it.
    const line_bytes = fixture.root.len + "/x\n".len;
    // A typed count: @min with the 900 bound alone infers u10, and 2 * count overflows.
    const count: usize = @min(40_000 / line_bytes, 900);
    try testing.expect(2 * count * line_bytes > 51_200);
    const command = try arena.print(
        "{{\"command\":\"for i in $(seq 1 {d}); do echo \\\"$PWD/x\\\"; " ++
            "echo \\\"$PWD/y\\\" >&2; done\"}}",
        .{count},
    );
    const direct = fixture.bash_as(command, .direct);
    try testing.expect(!direct.failed);
    var want: std.ArrayList(u8) = .empty;
    for (0..count) |_| try want.appendSlice(arena, "x\n");
    try want.appendSlice(arena, "[stderr]\n");
    for (0..count) |_| try want.appendSlice(arena, "y\n");
    try want.appendSlice(arena, "[exit 0 · ");
    if (!std.mem.startsWith(u8, direct.text, want.items)) {
        std.debug.print("got: {s}\n", .{direct.text});
        return error.TestUnexpectedResult;
    }
}

// reference: src/harness/model_text_test.odin:13
test "reference test_model_text_sanitized: binary spill" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const command = "{\"command\":\"printf '\\\\000\\\\377\\\\376\\\\001binary\\\\000\\\\002" ++
        "\\\\003'; printf 'warn \\\\033[1mbold\\\\033[0m\\\\n' >&2\",\"structured\":true}";
    for ([_]bash_module.Presentation{ .direct, .script }) |presentation| {
        const result = fixture.bash_as(command, presentation);
        try testing.expect(!result.failed);
        const note = "[binary output: 13 bytes; whole output: ";
        const at = std.mem.find(u8, result.text, note) orelse {
            std.debug.print("got: {s}\n", .{result.text});
            return error.TestUnexpectedResult;
        };
        try testing.expectEqual(@as(usize, 0), at);
        const path_end = std.mem.findScalarPos(u8, result.text, at, ']').?;
        const spill_path = result.text[at + note.len .. path_end];
        try testing.expect(std.mem.startsWith(u8, result.text[path_end..], "]\n[stderr]\n" ++
            "warn bold\n"));
        try testing.expect(std.unicode.utf8ValidateSlice(result.text));
        try testing.expect(std.mem.findAny(u8, result.text, "\x00\x01\x1b") == null);
        const spilled = try Io.Dir.cwd().readFileAlloc(
            testing.io,
            spill_path,
            testing.allocator,
            .limited(1 << 16),
        );
        defer testing.allocator.free(spilled);
        try testing.expectEqualStrings("\x00\xff\xfe\x01binary\x00\x02\x03\n[stderr]\n" ++
            "warn \x1b[1mbold\x1b[0m\n", spilled);
        try testing.expect(std.mem.find(u8, result.details_json, spill_path) != null);
    }
}

/// The time part of a facts line: `N ms`, `N.N s` or `Nm Ns`.
fn expect_facts(text: []const u8, before: []const u8, after: []const u8) !void {
    if (!std.mem.startsWith(u8, text, before) or !std.mem.endsWith(u8, text, after)) {
        std.debug.print("got: {s}\n", .{text});
        return error.TestUnexpectedResult;
    }
    const time = text[before.len .. text.len - after.len];
    try testing.expect(time.len > 0 and time.len < 12);
    try testing.expect(std.mem.endsWith(u8, time, " ms") or std.mem.endsWith(u8, time, " s"));
}

test "harness bash: a test runner call gives both streams in written order" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const command =
        \\{"command":"echo err >&2; echo out"}
    ;
    // The runner's output is one log: stderr and stdout as the command wrote them.
    const runner = fixture.harness.run_with(
        fixture.arena_state.allocator(),
        .bash,
        command,
        .{ .structured = true, .helper = true, .bash_purpose = .test_runner },
        &fixture.no_stop,
        .script,
    );
    try testing.expect(!runner.failed);
    try testing.expectEqualStrings("err\nout\n", runner.text);
    // A model's own call keeps the two streams apart.
    const own = fixture.bash(command);
    try testing.expectEqualStrings("out\n[stderr]\nerr\n", own.text);
}

test "harness bash: the facts line in each presentation, the stop texts and an empty command" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    // A direct call always ends with the facts line, also on exit 0.
    const direct = fixture.bash_as(
        \\{"command":"echo hi; echo err >&2"}
    , .direct);
    try testing.expect(!direct.failed);
    try expect_facts(direct.text, "hi\n[stderr]\nerr\n[exit 0 · ", "]\n");
    const silent = fixture.bash_as(
        \\{"command":"true"}
    , .direct);
    try expect_facts(silent.text, "(no output)\n[exit 0 · ", "]\n");
    // A script's call that ends well gives its output alone, as written.
    const plain = fixture.bash_as(
        \\{"command":"printf abc"}
    , .script);
    try testing.expect(!plain.failed);
    try testing.expectEqualStrings("abc", plain.text);
    const empty = fixture.bash_as(
        \\{"command":"true"}
    , .script);
    try testing.expectEqualStrings("", empty.text);
    // A failure gives the trailer in both.
    for ([_]bash_module.Presentation{ .direct, .script }) |presentation| {
        const failed = fixture.bash_as(
            \\{"command":"exit 3"}
        , presentation);
        try testing.expect(failed.failed);
        try expect_facts(failed.text, "(no output)\n[exit 3 · ", "]\n");
        const moved = fixture.bash_as(
            \\{"command":"mkdir -p sub && cd sub && printf x && exit 4"}
        , presentation);
        try expect_facts(moved.text, "x\n[exit 4 · ", " · ended in sub]\n");
        // A fraction of a second is a limit too.
        const timed = fixture.bash_as(
            \\{"command":"sleep 30","timeout":0.5}
        , presentation);
        try testing.expect(timed.failed);
        // A command that waits: the hint to run it in the background. The stack of the
        // sleep comes last (its own test).
        const stack_at = std.mem.find(u8, timed.text, "stack of ") orelse timed.text.len;
        try expect_facts(timed.text[0..stack_at], "(no output)\n[exit 137 · ", " · timed out " ++
            "after 0.5 s]\n" ++
            "hint: a command that waits (a sleep, a poll loop): rerun it with background=true " ++
            "to get a job id at once, do other work, and read its state and output later with " ++
            "job=ID.\n");
        // The shell itself ended: a signal to it, not a stop of ymir.
        const shell = fixture.bash_as(
            \\{"command":"echo before; kill -9 $$"}
        , presentation);
        try testing.expect(shell.failed);
        try expect_facts(
            shell.text,
            "before\n[exit -1 · ",
            " · the shell ended (signal 9), not a cancel]\n",
        );
    }
    // Exit 1 of a search with no match is an answer: a script's call gets no text and no
    // error; a direct call says why its exit 1 is not a failure.
    const no_match = fixture.bash_as(
        \\{"command":"grep -q needle /dev/null"}
    , .script);
    try testing.expect(!no_match.failed);
    try testing.expectEqualStrings("", no_match.text);
    const test_false = fixture.bash_as(
        \\{"command":"test -f nope"}
    , .script);
    try testing.expect(!test_false.failed);
    try testing.expectEqualStrings("", test_false.text);
    const said = fixture.bash_as(
        \\{"command":"grep -q needle /dev/null"}
    , .direct);
    try testing.expect(!said.failed);
    try expect_facts(said.text, "(no output)\n(exit 1: no match)\n[exit 1 · ", "]\n");
    // A direct call: test exit 1 stays an error.
    const direct_test = fixture.bash_as(
        \\{"command":"test -f nope"}
    , .direct);
    try testing.expect(direct_test.failed);
    try expect_facts(direct_test.text, "(no output)\n[exit 1 · ", "]\n");
    const other = fixture.bash_as(
        \\{"command":"grep -q x /dev/null || exit 1"}
    , .script);
    try testing.expect(other.failed);
    try expect_facts(other.text, "(no output)\n[exit 1 · ", "]\n");
    // A codemode call given to bash: the hint names the codemode tool.
    const lua = fixture.bash_as(
        \\{"command":"read{path=x}"}
    , .direct);
    try testing.expect(lua.failed);
    try testing.expect(std.mem.endsWith(u8, lua.text, "]\nhint: NAME{...} is Lua: run " ++
        "it with the codemode tool, not bash.\n"));
    // A limit that is not a number above 0 is the default, not an error.
    for ([_][]const u8{
        \\{"command":"echo ok","timeout":0}
        ,
        \\{"command":"echo ok","timeout":-3}
        ,
        \\{"command":"echo ok","timeout":"5"}
    }) |args| {
        const result = fixture.bash_as(args, .script);
        try testing.expect(!result.failed);
        try testing.expectEqualStrings("ok\n", result.text);
    }
    // No command, a command that is not a string and a blank one: one error.
    for ([_][]const u8{
        \\{}
        ,
        \\{"command":5}
        ,
        \\{"command":" \t\n"}
        ,
        \\{"command":"","timeout":-1}
    }) |args| {
        for ([_]bash_module.Presentation{ .direct, .script }) |presentation| {
            const result = fixture.bash_as(args, presentation);
            try testing.expect(result.failed);
            try testing.expectEqualStrings("command is empty", result.text);
        }
    }
}

/// The output file a job's start text names.
fn job_file(started: []const u8) ![]const u8 {
    const marker = "; its output goes to ";
    const at = (std.mem.find(u8, started, marker) orelse {
        std.debug.print("got: {s}\n", .{started});
        return error.TestUnexpectedResult;
    }) + marker.len;
    const end = std.mem.findScalarPos(u8, started, at, '\n') orelse return error.NoPath;
    return started[at..end];
}

/// Waits until the job's output file has `want`.
fn wait_file(path: []const u8, want: []const u8) !void {
    var waited: u32 = 0;
    while (waited < 100) : (waited += 1) {
        const so_far = try Io.Dir.cwd().readFileAlloc(
            testing.io,
            path,
            testing.allocator,
            .limited(1024),
        );
        defer testing.allocator.free(so_far);
        if (std.mem.eql(u8, want, so_far)) return;
        try testing.io.sleep(.fromMilliseconds(50), .awake);
    }
    return error.TestUnexpectedResult;
}

test "harness bash: a wait loop that greps a file that cannot be there does not run" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const quoted = fixture.bash(
        \\{"command":"until grep -q DONE '$LOG/out.log'; do sleep 5; done","timeout":1}
    );
    try testing.expect(quoted.failed);
    try testing.expectEqualStrings("Error: this wait loop greps '$LOG/out.log': single quotes " ++
        "keep $LOG/out.log as text, so no such file exists and the loop cannot end. No " ++
        "command ran.\nNext step: put the path in double quotes, or wait_for{path=\"<the " ++
        "file>\", match=\"<text>\", seconds=N}.", quoted.text);
    const missing = fixture.bash(
        \\{"command":"while ! grep -q DONE /nonexistent-ymir/out.log; do sleep 5; done","timeout":1}
    );
    try testing.expect(missing.failed);
    try testing.expectEqualStrings("Error: this wait loop greps /nonexistent-ymir/out.log, " ++
        "which does not exist, and no other word of the command names it: the loop cannot " ++
        "end. No command ran.\nNext step: grep{path=\"<its folder>\"} lists the files there. " ++
        "When a job makes the file later, wait_for{path=\"/nonexistent-ymir/out.log\", " ++
        "match=\"<text>\", seconds=N} waits with a limit.", missing.text);
    // The same command as a job is refused too.
    try testing.expectEqualStrings(missing.text, fixture.bash(
        \\{"command":"while ! grep -q DONE /nonexistent-ymir/out.log; do sleep 5; done",
        \\ "background":true}
    ).text);
    // A file that is there: the loop runs and ends.
    const found = fixture.bash(
        \\{"command":"until grep -q root /etc/passwd; do sleep 5; done; echo ended"}
    );
    try testing.expect(!found.failed);
    try testing.expect(std.mem.startsWith(u8, found.text, "ended\n"));

    // A relative path starts at the working folder of the command.
    try put_file(fixture.root, "build/there.log", "DONE\n");
    const relative = fixture.bash(
        \\{"command":"until grep -q DONE out.log; do sleep 5; done","timeout":1}
    );
    try testing.expect(relative.failed);
    try testing.expectEqualStrings("Error: this wait loop greps out.log, which does not " ++
        "exist, and no other word of the command names it: the loop cannot end. No command " ++
        "ran.\nNext step: grep{path=\"<its folder>\"} lists the files there. When a job makes " ++
        "the file later, wait_for{path=\"out.log\", match=\"<text>\", seconds=N} waits with a " ++
        "limit.", relative.text);
    // A `cd` at the start moves it: the refusal names the path from the working folder.
    const moved = fixture.bash(
        \\{"command":"cd build && while ! grep -q DONE ./out.log; do sleep 5; done","timeout":1}
    );
    try testing.expect(moved.failed);
    try testing.expectEqualStrings("Error: this wait loop greps build/out.log, which does not " ++
        "exist, and no other word of the command names it: the loop cannot end. No command " ++
        "ran.\nNext step: grep{path=\"<its folder>\"} lists the files there. When a job makes " ++
        "the file later, wait_for{path=\"build/out.log\", match=\"<text>\", seconds=N} waits " ++
        "with a limit.", moved.text);
    try testing.expectEqualStrings(moved.text, fixture.bash(
        \\{"command":"cd build && while ! grep -q DONE ./out.log; do sleep 5; done",
        \\ "background":true}
    ).text);
    // A file that is there, in the working folder and in the folder of the `cd`.
    for ([_][]const u8{
        \\{"command":"until grep -q DONE build/there.log; do sleep 5; done; echo ended"}
        ,
        \\{"command":"cd build && until grep -q DONE there.log; do sleep 5; done; echo ended"}
        ,
    }) |args_json| {
        const there = fixture.bash(args_json);
        try testing.expect(!there.failed);
        try testing.expect(std.mem.startsWith(u8, there.text, "ended\n"));
    }
    // With no such folder the cd fails and the loop does not start: the command runs.
    const no_folder = fixture.bash(
        \\{"command":"cd nowhere-ymir && until grep -q DONE out.log; do sleep 5; done"}
    );
    try testing.expectEqual(null, std.mem.find(u8, no_folder.text, "this wait loop"));
    try testing.expect(std.mem.find(u8, no_folder.text, "nowhere-ymir") != null);
}

test "harness bash: a background job is started, read and killed" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();

    const started = fixture.bash(
        \\{"command":"echo one; sleep 30","background":true}
    );
    try testing.expect(!started.failed);
    try testing.expect(std.mem.startsWith(u8, started.text, "started background job b1 (pid "));
    const path = try job_file(started.text);
    try testing.expectEqualStrings(
        "\nrun{job=\"b1\"} gives its state and output tail, run{job=\"b1\", wait=60} waits " ++
            "up to 60 s for its end, run{job=\"b1\", kill=true} ends it. It has no timeout. " ++
            "It ends with the session.\n",
        started.text[std.mem.find(u8, started.text, path).? + path.len ..],
    );
    const started_details = try std.json.parseFromSlice(
        std.json.Value,
        testing.allocator,
        started.details_json,
        .{},
    );
    defer started_details.deinit();
    try expect_keys(
        &.{ "job", "state", "exit", "ms", "lines", "bytes", "tail", "spill" },
        started_details.value.object,
    );
    try testing.expectEqualStrings(path, started_details.value.object.get("spill").?.string);
    try wait_file(path, "one\n");
    const tail_end = try arena.print(" · whole output: {s}]\n", .{path});
    const running = fixture.bash(
        \\{"job":"b1","wait":0.3}
    );
    try testing.expect(!running.failed);
    try expect_facts(running.text, "one\n[job b1 · running · ", tail_end);
    const running_details = try std.json.parseFromSlice(
        std.json.Value,
        testing.allocator,
        running.details_json,
        .{},
    );
    defer running_details.deinit();
    const fields = running_details.value.object;
    try expect_keys(&.{ "job", "state", "exit", "ms", "spill", "bytes", "tail", "lines" }, fields);
    try testing.expectEqual(@as(i64, 4), fields.get("bytes").?.integer);
    try testing.expectEqualStrings("one", fields.get("tail").?.string);
    try testing.expectEqual(@as(i64, 1), fields.get("lines").?.integer);
    const killed = fixture.bash(
        \\{"job":"b1","kill":true}
    );
    try testing.expect(killed.failed);
    try expect_facts(killed.text, "one\n[job b1 · cancelled · ", tail_end);
    const killed_details = try std.json.parseFromSlice(
        std.json.Value,
        testing.allocator,
        killed.details_json,
        .{},
    );
    defer killed_details.deinit();
    try expect_keys(
        &.{ "job", "state", "exit", "ms", "spill", "bytes", "tail", "lines", "killed" },
        killed_details.value.object,
    );
    // A killed job's exit is the signal number of its shell's wait status: TERM ends it first.
    try testing.expectEqual(@as(i64, 15), killed_details.value.object.get("exit").?.integer);
    // The ended job keeps its record: a later read gives the same end.
    const again = fixture.bash(
        \\{"job":"b1"}
    );
    try testing.expect(again.failed);
    try expect_facts(again.text, "one\n[job b1 · cancelled · ", tail_end);
    // A job id is a string: a number names no job, and the call has no command.
    try testing.expectEqualStrings("command is empty", fixture.bash(
        \\{"job":1}
    ).text);
    try testing.expectEqualStrings(
        "no background job \"b9\" in this session (jobs: b1); a job ends with the session",
        fixture.bash(
            \\{"job":"b9"}
        ).text,
    );

    const quick = fixture.bash(
        \\{"command":"echo two","background":true,"timeout":0.5}
    );
    try testing.expect(std.mem.endsWith(u8, quick.text, "ends it. Its timeout is 0.5 s; " ++
        "wait does not extend it. It ends with the session.\n"));
    const done = fixture.bash(
        \\{"job":"b2","wait":10}
    );
    try testing.expect(!done.failed);
    try expect_facts(
        done.text,
        "two\n[job b2 · exit 0 · ",
        try arena.print(" · whole output: {s}]\n", .{try job_file(quick.text)}),
    );
    const bad = fixture.bash(
        \\{"command":"echo bad; exit 3","background":true}
    );
    const bad_end = fixture.bash(
        \\{"job":"b3","wait":10}
    );
    try testing.expect(bad_end.failed);
    try expect_facts(
        bad_end.text,
        "bad\n[job b3 · exit 3 · ",
        try arena.print(" · whole output: {s}]\n", .{try job_file(bad.text)}),
    );
    // A shell that a signal ends: its exit is the signal number, not 128 + N.
    const signaled = fixture.bash(
        \\{"command":"echo sig; kill -KILL $$","background":true}
    );
    const signaled_end = fixture.bash(
        \\{"job":"b4","wait":10}
    );
    try testing.expect(signaled_end.failed);
    try expect_facts(
        signaled_end.text,
        "sig\n[job b4 · exit 9 · ",
        try arena.print(" · whole output: {s}]\n", .{try job_file(signaled.text)}),
    );
}

/// The object has these keys in this order.
fn expect_keys(want: []const []const u8, object: std.json.ObjectMap) !void {
    try testing.expectEqual(want.len, object.count());
    for (want, object.keys()) |key, got| try testing.expectEqualStrings(key, got);
}

// reference: src/harness/bg_test.odin:100
test "harness bash: a background job receives the existing scratch folder" {
    try skip_windows();
    var fixture: Fixture = undefined;
    const relative = ".ymir/local/tmp/w1";
    try fixture.init_with_scratch("/bin/bash", &.{null}, relative);
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const started = fixture.bash_as(
        \\{"command":"printf '[%s]' \"$YMIR_SCRATCH\"","background":true}
    ,
        .direct,
    );
    const id = try background_detail(arena, started, "job");
    const args = try std.json.Stringify.valueAlloc(arena, .{ .job = id, .wait = 10 }, .{});
    const waited = fixture.bash_as(args, .direct);
    const scratch = try std.fs.path.join(arena, &.{ fixture.root, relative });
    try testing.expect(std.mem.find(u8, waited.text, try arena.print("[{s}]", .{scratch})) != null);
}

fn background_detail(
    arena: std.mem.Allocator,
    result: catalog.Result,
    field: []const u8,
) ![]const u8 {
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, result.details_json, .{});
    if (value != .object) return error.TestUnexpectedResult;
    const entry = value.object.get(field) orelse return error.TestUnexpectedResult;
    if (entry != .string) return error.TestUnexpectedResult;
    return entry.string;
}

// reference: src/harness/bg_test.odin:80
test "harness bash: status-only without a job does not run either command" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const marker = try std.fs.path.join(arena, &.{ fixture.root, "must-not-exist" });
    const command = try arena.print("echo touched > {s}", .{marker});
    for ([_]bool{ false, true }) |background| {
        const args = try std.json.Stringify.valueAlloc(arena, .{
            .command = command,
            .background = background,
            .status_only = true,
        }, .{});
        const result = fixture.bash_as(args, .direct);
        try testing.expect(result.failed);
        try testing.expect(std.mem.find(
            u8,
            result.text,
            "status_only requires an owned background job",
        ) != null);
        try testing.expectError(error.FileNotFound, Io.Dir.cwd().access(testing.io, marker, .{}));
        const shells = fixture.harness.shells() orelse return error.TestUnexpectedResult;
        const Procs = @import("procs.zig");
        var numbers: [Procs.JOB_NUMBERS_MAX]u32 = undefined;
        try testing.expectEqual(0, shells.job_numbers(&numbers).len);
    }
}

test "harness bash: status_only needs a job, reads it and keeps it; kill=true still ends it; its fields and file" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const no_job = fixture.bash(
        \\{"command":"echo touched","status_only":true}
    );
    try testing.expect(no_job.failed);
    try testing.expectEqualStrings(
        "status_only requires an owned background job; no command ran",
        no_job.text,
    );
    _ = fixture.bash(
        \\{"command":"echo one; sleep 30","background":true}
    );
    const running = fixture.bash(
        \\{"job":"b1","status_only":true}
    );
    try testing.expect(std.mem.startsWith(u8, running.text, "[job b1 · running · "));
    // The status names the file that has the job's whole output from its start.
    const marker = " · whole output: ";
    const path_at = (std.mem.find(
        u8,
        running.text,
        marker,
    ) orelse return error.TestUnexpectedResult) + marker.len;
    try testing.expect(std.mem.endsWith(u8, running.text, "]\n"));
    const path = running.text[path_at .. running.text.len - "]\n".len];
    const running_details = try std.json.parseFromSlice(
        std.json.Value,
        testing.allocator,
        running.details_json,
        .{},
    );
    defer running_details.deinit();
    const fields = running_details.value.object;
    try expect_keys(&.{ "job", "state", "exit", "ms", "spill" }, fields);
    try testing.expectEqualStrings("b1", fields.get("job").?.string);
    try testing.expectEqualStrings("running", fields.get("state").?.string);
    try testing.expectEqual(@as(i64, -1), fields.get("exit").?.integer);
    try testing.expectEqualStrings(path, fields.get("spill").?.string);
    var waited: u32 = 0;
    while (waited < 100) : (waited += 1) {
        const so_far = try Io.Dir.cwd().readFileAlloc(
            testing.io,
            path,
            testing.allocator,
            .limited(1024),
        );
        defer testing.allocator.free(so_far);
        if (std.mem.eql(u8, "one\n", so_far)) break;
        try testing.io.sleep(.fromMilliseconds(50), .awake);
    } else return error.TestUnexpectedResult;
    const killed = fixture.bash(
        \\{"job":"b1","kill":true,"status_only":true}
    );
    try testing.expect(std.mem.startsWith(u8, killed.text, "[job b1 · cancelled · "));
    const killed_details = try std.json.parseFromSlice(
        std.json.Value,
        testing.allocator,
        killed.details_json,
        .{},
    );
    defer killed_details.deinit();
    try expect_keys(
        &.{ "job", "state", "exit", "ms", "spill", "killed" },
        killed_details.value.object,
    );
    try testing.expectEqualStrings("cancelled", killed_details.value.object.get("state").?.string);
    try testing.expectEqualStrings("cancelled", killed_details.value.object.get("killed").?.string);
    _ = fixture.bash(
        \\{"command":"echo two","background":true}
    );
    const ended = fixture.bash(
        \\{"job":"b2","wait":10,"status_only":true}
    );
    try testing.expect(std.mem.startsWith(u8, ended.text, "[job b2 · exit 0 · "));
    const ended_details = try std.json.parseFromSlice(
        std.json.Value,
        testing.allocator,
        ended.details_json,
        .{},
    );
    defer ended_details.deinit();
    try expect_keys(&.{ "job", "state", "exit", "ms", "spill" }, ended_details.value.object);
    try testing.expectEqualStrings("ended", ended_details.value.object.get("state").?.string);
    try testing.expectEqual(@as(i64, 0), ended_details.value.object.get("exit").?.integer);
    // The status read did not take the job: a plain read still finds it.
    const taken = fixture.bash(
        \\{"job":"b1"}
    );
    try testing.expect(std.mem.startsWith(u8, taken.text, "one\n[job b1 · cancelled · "));
}

test "harness bash: a job read names each end state with the model's word" {
    const words = bash_module.JOB_STATE_WORDS;
    try testing.expectEqualStrings("ended", words.get(.passed));
    try testing.expectEqualStrings("ended", words.get(.failed));
    try testing.expectEqualStrings("ended", words.get(.not_started));
    try testing.expectEqualStrings("cancelled", words.get(.killed));
    try testing.expectEqualStrings("timeout", words.get(.timed_out));
    try testing.expectEqualStrings("cancelled", words.get(.interrupted));
    try testing.expectEqualStrings("ended", words.get(.machine_error));
}

fn set_later(flag: *std.atomic.Value(bool)) void {
    testing.io.sleep(.fromMilliseconds(200), .awake) catch {};
    flag.store(true, .release);
}

test "harness catalog: a call open at an interrupt ends failed with interrupted" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const tools = fixture.harness.tool_catalog();
    try testing.expectEqual(catalog.KIND_COUNT, tools.list().len);

    var stop: std.atomic.Value(bool) = .init(false);
    const id = try tools.start("bash",
        \\{"command":"sleep 30"}
    , false, &stop);
    const setter = try std.Thread.spawn(.{}, set_later, .{&stop});
    const result = try tools.wait(id, fixture.arena_state.allocator());
    setter.join();
    try testing.expect(result.failed);
    try testing.expectEqualStrings(catalog.INTERRUPTED, result.text);

    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "root/a.txt", .data = "x\ny\n" });
    const read_id = try tools.start("read",
        \\{"path":"a.txt"}
    , true, &fixture.no_stop);
    const read = try tools.wait(read_id, fixture.arena_state.allocator());
    try testing.expect(!read.failed);
}

/// Sets `flag` once the file `path` exists (at most 5 s).
fn set_when_written(flag: *std.atomic.Value(bool), path: []const u8) void {
    for (0..500) |_| {
        if (Io.Dir.cwd().statFile(testing.io, path, .{})) |_| break else |_| {}
        testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    flag.store(true, .release);
}

test "harness catalog: a file change made before an interrupt stays and the call ends interrupted" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const tools = fixture.harness.tool_catalog();
    const path = try std.fs.path.join(
        fixture.arena_state.allocator(),
        &.{ fixture.root, "done.txt" },
    );

    var stop: std.atomic.Value(bool) = .init(false);
    const id = try tools.start("bash",
        \\{"command":"echo kept > done.txt; sleep 30"}
    , false, &stop);
    const setter = try std.Thread.spawn(.{}, set_when_written, .{ &stop, path });
    const result = try tools.wait(id, fixture.arena_state.allocator());
    setter.join();
    try testing.expect(result.failed);
    try testing.expectEqualStrings(catalog.INTERRUPTED, result.text);
    const kept = try Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(64));
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings("kept\n", kept);
}

// no reference test: git grep -n 'tags_incomplete' a0301b53d -- '*_test.odin' finds none, and
// read_tags_test.odin:168 has no json=true case with only missing names. Expected bytes: the
// reference binary's tool_call item (handoff of run yw_7998f980f3c4dae0, probe/ref-*.log).
test "harness agent tools: direct read incomplete search and json miss results" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const io = testing.io;
    try fixture.tmp.dir.createDirPath(io, "root/h");
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "root/h/a.foo", .data = "Target here\n" });
    const other = "fn Other() void {}\n";
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "root/z.zig", .data = other });
    const tools = agent_tools.of(&fixture.harness);
    const arena = fixture.arena_state.allocator();
    const incomplete = tools.run(arena, .{ .id = "1", .name = "read", .args_json =
        \\{"path":"h","symbol":"Target"}
    }, &fixture.no_stop);
    const hint = "incomplete symbol search: candidate h/a.foo has only line-based guesses; " ++
        "symbol absence is not established; no usable outline for this file; use text " ++
        "search; line-based guesses do not establish symbol absence; absence is not " ++
        "established; narrow the path or use text search";
    try testing.expect(incomplete.is_error);
    try testing.expectEqualStrings(hint, incomplete.text);
    const details = "{\"hint\":\"" ++ hint ++ "\",\"incomplete\":true}";
    try testing.expectEqualStrings(details, incomplete.details);
    const miss = tools.run(arena, .{ .id = "2", .name = "read", .args_json =
        \\{"path":"z.zig","symbols":["Nope"],"json":true}
    }, &fixture.no_stop);
    try testing.expect(!miss.is_error);
    const answer = "{\"items\":[],\"missing\":[{\"name\":\"Nope\",\"nearest\":[]}]}";
    try testing.expectEqualStrings(answer, miss.text);
    try testing.expectEqualStrings("", miss.details);
}

test "harness agent tools: schemas, lanes and calls through the seam" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const tools = agent_tools.of(&fixture.harness);
    try testing.expectEqual(catalog.KIND_COUNT, tools.schemas().len);
    try testing.expectEqual(tools_module.Lane.read, tools.lane(.grep));
    try testing.expectEqual(tools_module.Lane.write, tools.lane(.edit));
    try testing.expectEqual(tools_module.Lane.bash, tools.lane(.bash));
    const arena = fixture.arena_state.allocator();
    const echo = tools.run(arena, .{ .id = "1", .name = "bash", .args_json =
        \\{"command":"echo hi"}
    }, &fixture.no_stop);
    try testing.expect(!echo.is_error);
    // A direct call ends with the exit trailer.
    try expect_facts(echo.text, "hi\n[exit 0 · ", "]\n");
    // A direct write and edit give their details with the patch; a read gives none.
    const wrote = tools.run(arena, .{ .id = "4", .name = "write", .args_json =
        \\{"path":"p.txt","content":"a\nb\n"}
    }, &fixture.no_stop);
    try testing.expect(!wrote.is_error);
    const wrote_details = "{\"path\":\"p.txt\",\"bytes\":4,\"created\":true," ++
        "\"patch\":\"@@ -0,0 +1,2 @@\\n+a\\n+b\\n\"}";
    try testing.expectEqualStrings(wrote_details, wrote.details);
    const edited = tools.run(arena, .{ .id = "5", .name = "edit", .args_json =
        \\{"path":"p.txt","old":"b","new":"B"}
    }, &fixture.no_stop);
    try testing.expect(!edited.is_error);
    const edited_details = "{\"path\":\"p.txt\",\"edits\":1,\"line\":2," ++
        "\"patch\":\"@@ -1,2 +1,2 @@\\n a\\n-b\\n+B\\n\"}";
    try testing.expectEqualStrings(edited_details, edited.details);
    const read = tools.run(arena, .{ .id = "6", .name = "read", .args_json =
        \\{"path":"p.txt"}
    }, &fixture.no_stop);
    try testing.expect(!read.is_error);
    try testing.expectEqualStrings("", read.details);
    const unknown = tools.run(
        arena,
        .{ .id = "2", .name = "no_such_tool", .args_json = "{}" },
        &fixture.no_stop,
    );
    try testing.expect(unknown.is_error);
    const msg = tools.run(
        arena,
        .{ .id = "7", .name = "mcp__ymir__msg", .args_json = "{\"action\":\"send\"}" },
        &fixture.no_stop,
    );
    try testing.expect(msg.is_error);
    try testing.expectEqualStrings(
        "no tool \"msg\"; Ymir tools (msg, plan, subagent...) run inside " ++
            "codemode as bare globals (NAME{...})",
        msg.text,
    );
    var stop: std.atomic.Value(bool) = .init(true);
    const stopped = tools.run(arena, .{ .id = "3", .name = "ls", .args_json = "{}" }, &stop);
    try testing.expect(stopped.is_error);
    try testing.expectEqualStrings(tools_module.INTERRUPTED, stopped.text);
}

test "harness agent tools: a wide grep gives the hit map as a tool and as a codemode text call" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const io = testing.io;
    const arena = fixture.arena_state.allocator();
    const folder = try std.fs.path.join(arena, &.{ fixture.root, "w" });
    try Io.Dir.cwd().createDirPath(io, folder);
    var body: std.ArrayList(u8) = .empty;
    for (0..30) |_| try body.appendSlice(arena, "hit\nzap\n");
    for ([_][]const u8{ "a.txt", "b.txt" }) |name| try Io.Dir.cwd().writeFile(io, .{
        .sub_path = try std.fs.path.join(arena, &.{ folder, name }),
        .data = body.items,
    });
    const args = "{\"pattern\":\"hit|zap|qux\",\"path\":\"w\"}";
    const head = "[hit map: the first 100 of 120 hit lines (limit) in 2 files, more than 40: " ++
        "per file its hits, each enclosing definition with its lines and hit lines, the first 3 " ++
        "hits. Every hit line: ";
    const tool = agent_tools.of(&fixture.harness).run(
        arena,
        .{ .id = "1", .name = "grep", .args_json = args },
        &fixture.no_stop,
    );
    const text = fixture.harness.run(arena, .grep, args, false, &fixture.no_stop, .script);
    for ([_][]const u8{ tool.text, text.text }) |got| {
        try testing.expectStringStartsWith(got, head);
        const tail = "(read or grep it), or narrow the pattern or path]\n" ++
            "w/a.txt: 60 hits\n  (no definition): ";
        try testing.expect(std.mem.find(u8, got, tail) != null);
        try testing.expect(std.mem.endsWith(u8, got, "w/b.txt: 40 hits\n  (no definition): " ++
            "1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 " ++
            "31 32 33 34 35 36 37 38 39 40\n  1: hit\n  2: zap\n  3: hit\n"));
    }
    const structured = fixture.harness.run(arena, .grep, args, true, &fixture.no_stop, .script);
    try testing.expect(std.mem.find(u8, structured.text, "[hit map") == null);
}

/// The user's answer to a hidden path's grant: allowed, as the runner's card line says it.
const Granted = struct {
    asked: []const u8 = "",
    fn line(
        context: *anyopaque,
        arena: std.mem.Allocator,
        path: []const u8,
        _: []const u8,
        _: *const std.atomic.Value(bool),
    ) error{OutOfMemory}![]const u8 {
        const granted: *Granted = @ptrCast(@alignCast(context));
        granted.asked = try arena.dupe(u8, path);
        return arena.print(
            "ymir: the user allowed {s}; the next bash command can read it: run the " ++
                "command again.\n",
            .{path},
        );
    }
};

test "harness agent tools: a refused bash shows the sandbox hint and the path lines" {
    // skip: macOS-only test.
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const io = testing.io;
    const seatbelt = guard.detect(testing.allocator, io, .seatbelt);
    // skip: macOS Seatbelt sandbox-exec unavailable in this environment.
    if (!seatbelt.available) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(io, "root");
    try tmp.dir.createDirPath(io, "home");
    try tmp.dir.writeFile(io, .{ .sub_path = "secret.txt", .data = "s3cret" });
    const base = try paths.real_path(arena, io, try tmp.dir.realPathFileAlloc(io, ".", arena));
    const root = try std.fs.path.join(arena, &.{ base, "root" });
    const home = try std.fs.path.join(arena, &.{ base, "home" });
    const secret = try std.fs.path.join(arena, &.{ base, "secret.txt" });
    const profile = try Profile.build(arena, io, .{
        .write = &.{root},
        .home = home,
        .hide = &.{.{ .path = secret, .tree = false }},
        .net = .{ .mode = .off },
    });
    var system: SystemClock = .init(io);
    var harness: Harness = undefined;
    try harness.init(.{
        .gpa = testing.allocator,
        .io = io,
        .clock = system.clock(),
        .guard = seatbelt,
        .profiles = try arena.dupe(?Profile, &.{profile}),
        .root = root,
        .env = try arena.dupe([]const u8, &.{
            "PATH=/usr/bin:/bin:/usr/sbin:/sbin",
            try arena.print("HOME={s}", .{home}),
        }),
        .spill_dir = try std.fs.path.join(arena, &.{ base, "spill" }),
        .bash = "/bin/bash",
    });
    defer harness.deinit();
    var granted: Granted = .{};
    harness.sandbox_lines = .{
        .grant = .{ .context = &granted, .line_fn = Granted.line },
        .ask_user = true,
    };
    const tools = agent_tools.of(&harness);
    var no_stop: std.atomic.Value(bool) = .init(false);
    // A write outside the writable trees: the hint, then the line that names the trees.
    const outside = tools.run(arena, .{ .id = "1", .name = "bash", .args_json =
        \\{"command":"touch ../out.txt"}
    }, &no_stop);
    try testing.expect(outside.is_error);
    const outside_lines = try std.mem.concat(arena, u8, &.{
        guard.HINT,
        try arena.print("ymir: the sandbox refused a write to {s}/out.txt: it is outside the " ++
            "writable trees ({s}, the temp dir and tool caches).\n", .{ base, root }),
    });
    try testing.expect(std.mem.find(u8, outside.text, outside_lines) != null);
    // The sandbox lines end stderr: the trailer comes after them.
    try testing.expect(std.mem.find(u8, outside.text, outside_lines).? <
        std.mem.find(u8, outside.text, "\n[exit ").?);
    // A hidden file: the hint, then the grant's answer for that exact path.
    const hidden = tools.run(arena, .{
        .id = "2",
        .name = "bash",
        .args_json = try arena.print("{{\"command\":\"cat {s}\"}}", .{secret}),
    }, &no_stop);
    try testing.expect(hidden.is_error);
    try testing.expectEqualStrings(secret, granted.asked);
    const hidden_lines = try std.mem.concat(arena, u8, &.{
        guard.HINT,
        try arena.print("ymir: the user allowed {s}; the next bash command can read it: run " ++
            "the command again.\n", .{secret}),
    });
    try testing.expect(std.mem.find(u8, hidden.text, hidden_lines) != null);
    // A passing command gets no hint.
    const passed = tools.run(arena, .{ .id = "3", .name = "bash", .args_json =
        \\{"command":"echo ok"}
    }, &no_stop);
    try testing.expectStringStartsWith(passed.text, "ok\n[exit 0 · ");
    try testing.expect(std.mem.find(u8, passed.text, guard.HINT) == null);
}

test "harness check: each state that is not a normal end has its exact report" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const missing = try fixture.check("no-such-checker-ymir --all", 30, &fixture.no_stop);
    try testing.expectEqual(outcome.State.not_started, missing.state);
    try testing.expectEqualStrings("not started: command not found (exit 127)", missing.report);
    try testing.expectEqual(@as(?outcome.Counts, null), missing.counts);
    try testing.expect(
        std.mem.endsWith(u8, missing.last_output, "no-such-checker-ymir: command not found"),
    );

    try fixture.tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "root/checker", .data = "#!/bin/sh\necho 1 passed\n" },
    );
    const not_executable = try fixture.check("./checker", 30, &fixture.no_stop);
    try testing.expectEqual(outcome.State.not_started, not_executable.state);
    try testing.expectEqualStrings(
        "not started: permission denied or not executable (exit 126)",
        not_executable.report,
    );

    // A kill keeps the last NOT_RAN_LINES lines of output, not its counts.
    const killed = try fixture.check("seq 1 12; echo 1 passed; kill -9 $$", 30, &fixture.no_stop);
    try testing.expectEqual(outcome.State.killed, killed.state);
    try testing.expectEqualStrings("killed by signal SIGKILL (exit 137)", killed.report);
    try testing.expectEqual(@as(?outcome.Counts, null), killed.counts);
    try testing.expectEqual(@as(u32, 10), outcome.NOT_RAN_LINES);
    try testing.expectEqualStrings("4\n5\n6\n7\n8\n9\n10\n11\n12\n1 passed", killed.last_output);

    const timed = try fixture.check("sleep 30", 1, &fixture.no_stop);
    try testing.expectEqual(outcome.State.timed_out, timed.state);
    try testing.expectEqualStrings("timed out (the check's time limit passed)", timed.report);

    var stop: std.atomic.Value(bool) = .init(false);
    const setter = try std.Thread.spawn(.{}, set_later, .{&stop});
    const interrupted = try fixture.check("sleep 30", 30, &stop);
    setter.join();
    try testing.expectEqual(outcome.State.interrupted, interrupted.state);
    try testing.expectEqualStrings(
        "interrupted (cancelled by the user or a steer)",
        interrupted.report,
    );

    // After a check that timed out, the next ones are not launched.
    var outcomes: [3]outcome.Outcome = undefined;
    try bash_module.check_all(
        fixture.arena_state.allocator(),
        &fixture.harness.procs,
        &.{ "true", "sleep 30", "touch launched" },
        1,
        .words,
        &fixture.no_stop,
        &outcomes,
    );
    try testing.expectEqual(outcome.State.passed, outcomes[0].state);
    try testing.expectEqualStrings("timed out (the check's time limit passed)", outcomes[1].report);
    try testing.expectEqual(outcome.State.not_started, outcomes[2].state);
    try testing.expectEqualStrings("not started: an earlier check timed out", outcomes[2].report);
    try testing.expectError(
        error.FileNotFound,
        fixture.tmp.dir.statFile(testing.io, "root/launched", .{}),
    );

    const empty = try fixture.check("echo building", 30, &fixture.no_stop);
    try testing.expectEqual(outcome.State.passed, empty.state);
    try testing.expectEqualStrings("passed (exit 0): no results found", empty.report);

    const counted = try fixture.check(
        "echo '3 passed; 1 failed; 2 skipped'; exit 1",
        30,
        &fixture.no_stop,
    );
    try testing.expectEqual(outcome.State.failed, counted.state);
    try testing.expectEqualStrings(
        "failed (exit 1): 3 passed, 1 failed, 2 skipped",
        counted.report,
    );
}

test "harness check: a full disk on a small RAM volume is a machine problem" {
    // skip: macOS-only test.
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    // A 2 MiB RAM disk; the checker writes 8 MiB to it. The volume goes away at the end.
    const script =
        \\dev=$(hdiutil attach -nomount ram://4096 | tr -d ' \t') || exit 99
        \\trap 'hdiutil detach "$dev" -force >/dev/null 2>&1' EXIT
        \\name="ymir-full-$$"
        \\diskutil erasevolume HFS+ "$name" "$dev" >/dev/null 2>&1 || exit 98
        \\dd if=/dev/zero of="/Volumes/$name/fill" bs=1048576 count=8
    ;
    const full = try fixture.check(script, 120, &fixture.no_stop);
    if (full.state == .failed and (std.mem.eql(
        u8,
        full.report,
        "failed (exit 99): no results found",
    ) or
        std.mem.eql(u8, full.report, "failed (exit 98): no results found")))
    {
        // No RAM disk here (a sandbox or a CI machine without the rights).
        return error.SkipZigTest;
    }
    try testing.expectEqual(outcome.State.machine_error, full.state);
    try testing.expectEqualStrings(
        "machine problem: disk full (no space left on device)",
        full.report,
    );
}

test "harness: a script's grep, find or ls past the cap ends with the cut marker" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const io = testing.io;
    const arena = fixture.arena_state.allocator();
    const folder = try std.fs.path.join(arena, &.{ fixture.root, "many" });
    try Io.Dir.cwd().createDirPath(io, folder);
    for (0..2100) |index| {
        // Long names: find lists a folder's names on one line, so its text passes the bytes.
        const name = try arena.print("f{d:0>4}-a-long-name-for-the-byte-cap.txt", .{index});
        try Io.Dir.cwd().writeFile(io, .{
            .sub_path = try std.fs.path.join(arena, &.{ folder, name }),
            .data = "hit\n",
        });
    }
    const stop = &fixture.no_stop;
    const calls = [_]struct { kind: @import("catalog.zig").Kind, args: []const u8 }{
        .{ .kind = .grep, .args = "{\"pattern\":\"hit\",\"path\":\"many\",\"limit\":5000}" },
        .{ .kind = .find, .args = "{\"pattern\":\"many/*.txt\",\"limit\":5000}" },
        .{ .kind = .ls, .args = "{\"path\":\"many\",\"limit\":5000}" },
    };
    const mark = "[ymir: output cut here; this text is incomplete: ";
    for (calls) |call| {
        const got = fixture.harness.run(arena, call.kind, call.args, false, stop, .script);
        try testing.expect(!got.failed);
        try testing.expect(std.mem.endsWith(u8, got.text, "; read that file, not this text]\n"));
        const at = std.mem.find(u8, got.text, mark) orelse return error.TestUnexpectedResult;
        try testing.expect(at > 0 and got.text[at - 1] == '\n');
        try testing.expectEqual(1, std.mem.count(u8, got.text, mark));
        try testing.expect(std.mem.find(u8, got.text[at..], " bytes, lines 1–") != null);
        // The spill file holds the whole text; the kept head is its start.
        const from = (std.mem.find(u8, got.text[at..], "whole output: ") orelse
            return error.TestUnexpectedResult) + at + "whole output: ".len;
        const to = std.mem.find(u8, got.text[from..], "; read that file") orelse
            return error.TestUnexpectedResult;
        const whole = try Io.Dir.cwd().readFileAlloc(
            io,
            got.text[from..][0..to],
            arena,
            .limited(1 << 20),
        );
        try testing.expect(whole.len > at);
        // A head cut inside a line gets a line end of its own.
        try testing.expect(std.mem.startsWith(u8, whole, got.text[0 .. at - 1]));
        // A direct call keeps the head and ends with the cut line, not the script marker.
        const direct = fixture.harness.run(arena, call.kind, call.args, false, stop, .direct);
        try testing.expect(std.mem.find(u8, direct.text, mark) == null);
        try testing.expect(direct.text.len < 50 * 1024 + 300);
        try testing.expect(std.mem.endsWith(u8, direct.text, " — read/grep it]\n"));
    }
    // A text within the cap stays whole.
    const small_args = "{\"path\":\"many\",\"limit\":3}";
    const small = fixture.harness.run(arena, .ls, small_args, false, stop, .script);
    try testing.expect(std.mem.find(u8, small.text, mark) == null);
}

const NAV_ODIN = "package a\n\nFoo :: struct {\n\tx: int,\n}\n\n" ++
    "helper :: proc(n: int) -> int {\n\treturn n * 2\n}\n";
const NAV_PY = "class Box:\n    def get(self):\n        return 1\n\ndef top(a):\n    return a\n";

const GrepCase = struct { args: []const u8, want: []const []const u8, not: []const []const u8 };

test "harness: grep with no expand names each hit's definition; expand turns it on or off" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var trees: TreeFinder = .{ .io = testing.io };
    defer trees.deinit();
    fixture.harness.context.finder = trees.finder();
    const arena = fixture.arena_state.allocator();
    var many: std.ArrayList(u8) = .empty;
    try many.appendSlice(arena, "package many\n\n");
    for (0..8) |index| try many.print(arena, "p{d} :: proc() {{}}\n\n", .{index});
    var d_py: std.ArrayList(u8) = .empty;
    for ("abcdefgh") |name| try d_py.print(arena, "def {c}():\n    pass\n", .{name});
    const files = [_][2][]const u8{
        .{ "src/a.odin", NAV_ODIN },
        .{ "py/b.py", NAV_PY },
        .{ "many/c.odin", many.items },
        .{ "many/d.py", d_py.items },
        .{ "txt/notes.txt", "type foo\nstruct bar\n" },
    };
    for (files) |file| try put_file(fixture.root, file[0], file[1]);
    for (0..25) |index| try put_file(
        fixture.root,
        try arena.print("cap/m{d:0>2}.py", .{index}),
        "def f():\n    hit = 1\n    hit = 2\n    hit = 3\n",
    );
    const where = "hint: codemode grep{pattern=";
    const cases = [_]GrepCase{
        .{ .args = "{\"pattern\":\"helper ::\",\"path\":\"src\"}", .want = &.{
            "helper · src/a.odin:7-9 · 3 lines\n",
            "     7#46\thelper :: proc(n: int) -> int {\n",
        }, .not = &.{} },
        .{ .args = "{\"pattern\":\"helper ::\",\"path\":\"src/a.odin\"}", .want = &.{
            "helper · src/a.odin:7-9 · 3 lines\n",
            "     7#46\thelper :: proc(n: int) -> int {\n",
        }, .not = &.{} },
        .{ .args = "{\"pattern\":\"def \",\"path\":\"py\"}", .want = &.{
            "Box.get · py/b.py:2-3 · 2 lines\n",
            "     2#59\t    def get(self):\n",
            "top · py/b.py:5-6 · 2 lines\n",
            "     5#dd\tdef top(a):\n",
        }, .not = &.{} },
        .{
            .args = "{\"pattern\":\"return\",\"path\":\"py\"}",
            .want = &.{ "     3#c2\t        return 1\n", "     6#b2\t    return a\n" },
            .not = &.{"hint:"},
        },
        .{
            .args = "{\"pattern\":\"return\",\"path\":\"src\"}",
            .want = &.{"     8#04\t\treturn n * 2\n"},
            .not = &.{"hint:"},
        },
        .{ .args = "{\"pattern\":\"return n\",\"path\":\"src\",\"expand\":true}", .want = &.{
            "src/a.odin:8:\treturn n * 2  [in helper 7-9: helper :: proc(n: int) -> int]\n",
        }, .not = &.{} },
        .{
            .args = "{\"pattern\":\"helper ::\",\"path\":\"src\",\"expand\":\"none\"}",
            .want = &.{"src/a.odin:7:helper :: proc(n: int) -> int {\n"},
            .not = &.{"[in "},
        },
        .{
            .args = "{\"pattern\":\"def \",\"path\":\"py\",\"expand\":false}",
            .want = &.{"py/b.py:5:def top(a):\n"},
            .not = &.{"[in "},
        },
        .{
            .args = "{\"pattern\":\"proc\",\"path\":\"many\"}",
            .want = &.{ "\"many/c.odin\"[", ",p0,p0 :: proc() {}\n" },
            .not = &.{"hint:"},
        },
        .{
            .args = "{\"pattern\":\"type|struct\",\"path\":\"txt\"}",
            .want = &.{ "\"txt/notes.txt\"[2]{", ",type foo\n" },
            .not = &.{ "[in ", "hint:" },
        },
        .{
            .args = "{\"pattern\":\"n * 2\",\"path\":\"src\",\"literal\":true}",
            .want = &.{ "helper · src/a.odin:7-9", "     8#04\t\treturn n * 2\n" },
            .not = &.{where},
        },
        .{
            .args = "{\"pattern\":\"return a\",\"path\":\"py\"}",
            .want = &.{ "top · py/b.py:5-6", "     6#b2\t    return a\n" },
            .not = &.{where},
        },
        .{
            .args = "{\"pattern\":\"hit = 1\",\"path\":\"cap\",\"literal\":true}",
            .want = &.{ "\n  2#5d,ref,f,hit = 1\n", where ++ "\"hit = 1\", regex=false}" },
            .not = &.{},
        },
        .{
            .args = "{\"pattern\":\"type foo\",\"path\":\"txt\"}",
            .want = &.{"type foo"},
            .not = &.{where},
        },
        .{ .args = "{\"pattern\":\"hit\",\"path\":\"cap\"}", .want = &.{
            "summary: 75 occurrences of hit in 25 files\nshown: all\n\"cap/m00.py\"[3]" ++
                "{line,role,enclosing,text:raw}:\n  2#5d,ref,f,hit = 1\n",
            "\n\"cap/m24.py\"[3]:\n  2#5d,ref,f,hit = 1\n  3#ee,ref,f,hit = 2\n",
        }, .not = &.{"hint:"} },
    };
    var failed: u32 = 0;
    for (cases) |case| {
        const got = fixture.harness.run(arena, .grep, case.args, false, &fixture.no_stop, .direct);
        var bad = got.failed;
        for (case.want) |want| if (std.mem.find(u8, got.text, want) == null) {
            bad = true;
        };
        for (case.not) |not| if (std.mem.find(u8, got.text, not) != null) {
            bad = true;
        };
        if (bad) {
            failed += 1;
            std.debug.print("CASE {s}\n---\n{s}\n===\n", .{ case.args, got.text });
        }
    }
    try testing.expectEqual(0, failed);
    for ([_]bash_module.Presentation{ .direct, .script }) |presentation| {
        const got = fixture.harness.run(
            arena,
            .grep,
            "{\"pattern\":\"return\",\"path\":\"py\",\"expand\":\"symbol\"}",
            false,
            &fixture.no_stop,
            presentation,
        );
        try testing.expect(got.failed);
        try testing.expectEqualStrings(
            "expand takes \"definition\" or \"none\" (got \"symbol\")",
            got.text,
        );
    }
}

fn put_file(root: []const u8, path: []const u8, data: []const u8) !void {
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const full = try std.mem.print(&buffer, "{s}/{s}", .{ root, path });
    try Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(full).?);
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = full, .data = data });
}

test "harness: grep names the regex syntax it refuses with the pattern and the reason" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    try put_file(fixture.root, "uni/a.txt", "cafe word_1 end\ncaf! x\nKELVIN\n");
    const Case = struct { pattern: []const u8, want: []const u8 };
    const parse = "search failed: regex parse error in ";
    const unsupported = "search failed: unsupported regex syntax in ";
    const rewrite = "; rewrite the pattern without it";
    const nul = "search failed: pattern contains \"\\0\" but it is impossible to match";
    for ([_]Case{
        .{ .pattern = "\\pL", .want = unsupported ++ "\"\\\\pL\": \\p" ++ rewrite },
        .{
            .pattern = "[\\d-z]",
            .want = unsupported ++ "\"[\\\\d-z]\": a range from a class" ++ rewrite,
        },
        .{ .pattern = "\\x00", .want = nul },
        .{ .pattern = "[\\x00]", .want = nul },
        .{
            .pattern = "^a{,3}$",
            .want = parse ++ "\"^a{,3}$\": an invalid repetition at \"{,3}$\"" ++
                " (a literal { is written \\{)",
        },
        .{
            .pattern = "a{x}",
            .want = parse ++ "\"a{x}\": an invalid repetition at \"{x}\"" ++
                " (a literal { is written \\{)",
        },
        .{
            .pattern = "x{2",
            .want = parse ++ "\"x{2\": an invalid repetition at \"{2\"" ++
                " (a literal { is written \\{)",
        },
        .{ .pattern = "a)", .want = parse ++ "\"a)\": an unmatched )" },
        .{
            .pattern = "f%(",
            .want = parse ++ "\"f%(\": unexpected end (an unclosed [, ( or {, or a trailing \\?)" ++
                "; %( %. %[ are Lua pattern escapes: the search takes a regex, as \\( \\. \\[",
        },
        .{
            .pattern = "a{0}*",
            .want = unsupported ++ "\"a{0}*\": a {0} count on a repetition" ++ rewrite,
        },
    }) |case| {
        const args = try std.json.Stringify.valueAlloc(
            arena,
            .{ .pattern = case.pattern, .path = "uni" },
            .{},
        );
        for ([_]bash_module.Presentation{ .direct, .script }) |presentation| {
            const got = fixture.harness.run(
                arena,
                .grep,
                args,
                false,
                &fixture.no_stop,
                presentation,
            );
            try testing.expect(got.failed);
            try testing.expectEqualStrings(case.want, got.text);
        }
    }
    // A literal search without case keeps each character: past the table it is refused, never cut.
    // The text is past the cap: its spill file keeps the whole refusal.
    const long = try arena.alloc(u8, 0x10000);
    @memset(long, 'a');
    const long_args = try std.json.Stringify.valueAlloc(
        arena,
        .{ .pattern = long, .path = "uni", .literal = true, .ignoreCase = true },
        .{},
    );
    for ([_]bash_module.Presentation{ .direct, .script }) |presentation| {
        const got = fixture.harness.run(
            arena,
            .grep,
            long_args,
            false,
            &fixture.no_stop,
            presentation,
        );
        try testing.expect(got.failed);
        try testing.expectStringStartsWith(got.text, unsupported ++ "\"aaaa");
        // Both calls are cut here: the spill file keeps the whole refusal.
        const note = "whole output: ";
        const at = (std.mem.find(u8, got.text, note) orelse
            return error.TestUnexpectedResult) + note.len;
        const path_end = switch (presentation) {
            .script => std.mem.findPos(u8, got.text, at, "; read that file").?,
            else => std.mem.findPos(u8, got.text, at, " — read/grep it]\n").?,
        };
        const whole = try Io.Dir.cwd().readFileAlloc(
            testing.io,
            got.text[at..path_end],
            arena,
            .limited(1 << 18),
        );
        try testing.expectStringStartsWith(whole, unsupported ++ "\"aaaa");
        try testing.expectStringEndsWith(whole, "\": too many classes and escapes" ++ rewrite);
    }
    // A leading (?i) makes the pattern case blind.
    const blind = fixture.harness.run(
        arena,
        .grep,
        "{\"pattern\":\"(?i)^kelvin$\",\"path\":\"uni\",\"expand\":\"none\"}",
        false,
        &fixture.no_stop,
        .direct,
    );
    try testing.expect(!blind.failed);
    try testing.expect(std.mem.find(u8, blind.text, "KELVIN") != null);
}

test "harness: grep and find keep a spaced scope; a missing root or a file stays an error" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.own_checkout();
    const arena = fixture.arena_state.allocator();
    try put_file(fixture.root, "Case Space/Keep.odin", "syntax.Kind\n.Comment\nsyntax_color\n");
    try put_file(fixture.root, "Case Space/drop.txt", "syntax_color\n");
    try put_file(fixture.root, "Other/Outside.odin", "syntax_color\n");
    const missing = "search path \"missing-root\": Not_Exist; verify the path before searching\n" ++
        "Nearest folder that exists: .. It has: Case Space/, Other/.";
    const Case = struct { tool: catalog.Kind, args: []const u8, failed: bool, want: []const u8 };
    const pattern = "\"pattern\":\"syntax.Kind|\\\\.Comment|syntax_color\",";
    for ([_]Case{
        .{
            .tool = .grep,
            .args = "{" ++ pattern ++ "\"path\":\"Case Space\",\"glob\":\"*.odin\"," ++
                "\"expand\":\"none\"}",
            .failed = false,
            .want = "Case Space/Keep.odin:1:syntax.Kind\nCase Space/Keep.odin:2:.Comment\n" ++
                "Case Space/Keep.odin:3:syntax_color\n",
        },
        // One file: no name per line.
        .{
            .tool = .grep,
            .args = "{" ++ pattern ++ "\"path\":\"Case Space/Keep.odin\",\"glob\":\"*.odin\"," ++
                "\"expand\":\"none\"}",
            .failed = false,
            .want = "1:syntax.Kind\n2:.Comment\n3:syntax_color\n",
        },
        .{
            .tool = .grep,
            .args = "{\"pattern\":\"syntax_color\",\"path\":\"Case Space\",\"glob\":\"*.odin\"," ++
                "\"expand\":\"none\"}",
            .failed = false,
            .want = "Case Space/Keep.odin:3:syntax_color\n",
        },
        .{
            .tool = .grep,
            .args = "{\"pattern\":\"nothing-here\",\"path\":\"Case Space\",\"glob\":\"*.odin\"}",
            .failed = false,
            .want = "No matches",
        },
        .{
            .tool = .grep,
            .args = "{\"pattern\":\"syntax_color\",\"path\":\"Case Space\",\"glob\":\"*.none\"}",
            .failed = false,
            .want = "No matches. No file under Case Space matches glob \"*.none\": widen the " ++
                "glob or drop it.",
        },
        .{
            .tool = .find,
            .args = "{\"pattern\":\"*.none\",\"path\":\"Case Space\"}",
            .failed = false,
            .want = "No files",
        },
        // Paths from the base folder, as grep gives them.
        .{
            .tool = .find,
            .args = "{\"pattern\":\"*.odin\",\"path\":\"Case Space\"}",
            .failed = false,
            .want = "summary: 1 file in 1 folder\n\"Case Space/\"[1]: Keep.odin\n",
        },
        .{
            .tool = .grep,
            .args = "{\"pattern\":\"*\",\"path\":\"missing-root\"}",
            .failed = true,
            .want = missing,
        },
        .{
            .tool = .find,
            .args = "{\"pattern\":\"*\",\"path\":\"missing-root\"}",
            .failed = true,
            .want = missing,
        },
        .{
            .tool = .find,
            .args = "{\"pattern\":\"*.odin\",\"path\":\"Case Space/Keep.odin\"}",
            .failed = true,
            .want = "find path \"Case Space/Keep.odin\" is not a directory; use its parent " ++
                "directory and a filename pattern",
        },
    }) |case| {
        const got = fixture.harness.run(
            arena,
            case.tool,
            case.args,
            false,
            &fixture.no_stop,
            .direct,
        );
        errdefer std.debug.print("CASE {s}\n---\n{s}\n===\n", .{ case.args, got.text });
        try testing.expectEqual(case.failed, got.failed);
        try testing.expectEqualStrings(case.want, got.text);
    }
}

test "harness: grep, find and read recovery fail on a file or folder they cannot read" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const io = testing.io;
    const cwd = Io.Dir.cwd();
    try put_file(fixture.root, "local/unreadable.odin", "package p\n");
    try put_file(fixture.root, "local/unlisted/other.odin", "package p\n");
    try put_file(fixture.root, "local/.ignore", "ignored/\n");
    try put_file(fixture.root, "local/ignored/a.odin", "Absent\n");
    try put_file(fixture.root, "local/.hide/a.odin", "Absent\n");
    const bad_file = try std.fs.path.join(arena, &.{ fixture.root, "local/unreadable.odin" });
    const bad_dir = try std.fs.path.join(arena, &.{ fixture.root, "local/unlisted" });
    const closed = [_][]const u8{ "local/ignored", "local/.hide" };
    for (closed) |path| {
        const full = try std.fs.path.join(arena, &.{ fixture.root, path });
        try cwd.setFilePermissions(io, full, .fromMode(0), .{});
    }
    defer for (closed) |path| {
        const full = std.fs.path.join(arena, &.{ fixture.root, path }) catch continue;
        cwd.setFilePermissions(io, full, .fromMode(0o755), .{}) catch {};
    };
    // A dangling link is skipped, as before.
    try cwd.symLink(
        io,
        "nowhere.odin",
        try std.fs.path.join(arena, &.{ fixture.root, "local/dead.odin" }),
        .{},
    );
    for ([_]bool{ false, true }) |with_hit| {
        if (with_hit) try put_file(fixture.root, "local/hit.odin", "package p\nTarget :: 1\n");
        // Folders the walk does not open (hidden, ignored) give no failure.
        const clean = fixture.harness.run(
            arena,
            .grep,
            "{\"path\":\"local\",\"pattern\":\"Absent\",\"expand\":\"none\"}",
            false,
            &fixture.no_stop,
            .direct,
        );
        try testing.expect(!clean.failed);
        try testing.expectEqualStrings("No matches", clean.text);
        for ([_]bool{ false, true }) |directory| {
            const target = if (directory) bad_dir else bad_file;
            try cwd.setFilePermissions(io, target, .fromMode(0), .{});
            defer cwd.setFilePermissions(
                io,
                target,
                .fromMode(if (directory) 0o755 else 0o644),
                .{},
            ) catch {};
            // A user who reads every file (root) cannot see the failure.
            if (directory) {
                var dir = cwd.openDir(io, target, .{ .iterate = true }) catch null;
                if (dir) |*opened| {
                    opened.close(io);
                    // skip: privileged process ignores chmod 0o000 permissions.
                    return error.SkipZigTest;
                }
            } else if (cwd.openFile(io, target, .{})) |file| {
                file.close(io);
                // skip: privileged process ignores chmod 0o000 permissions.
                return error.SkipZigTest;
            } else |_| {}
            const want = if (directory)
                try arena.print("cannot list {s}: Permission_Denied", .{bad_dir})
            else
                try arena.print("cannot read {s}: Permission_Denied", .{bad_file});
            for ([_][]const u8{ "Absent", "Target" }) |pattern| {
                const args = try arena.print(
                    "{{\"path\":\"local\",\"pattern\":\"{s}\",\"expand\":\"none\"}}",
                    .{pattern},
                );
                const got = fixture.harness.run(
                    arena,
                    .grep,
                    args,
                    false,
                    &fixture.no_stop,
                    .direct,
                );
                errdefer std.debug.print("CASE {s}\n---\n{s}\n===\n", .{ args, got.text });
                try testing.expect(got.failed);
                try testing.expectEqualStrings(want, got.text);
                // A missing file's recovery search fails the same way, with no partial answer.
                const read_args = try arena.print(
                    "{{\"path\":\"local/missing.odin\",\"symbol\":\"{s}\"}}",
                    .{pattern},
                );
                const recovered = fixture.harness.run(
                    arena,
                    .read,
                    read_args,
                    false,
                    &fixture.no_stop,
                    .direct,
                );
                errdefer std.debug.print("CASE {s}\n---\n{s}\n===\n", .{
                    read_args,
                    recovered.text,
                });
                try testing.expect(recovered.failed);
                try testing.expectEqualStrings(
                    try arena.print(
                        "local/missing.odin does not exist; recovery search failed: {s}",
                        .{want},
                    ),
                    recovered.text,
                );
            }
            if (directory) {
                for ([_][]const u8{ "*.none", "*.odin" }) |pattern| {
                    const args = try arena.print(
                        "{{\"path\":\"local\",\"pattern\":\"{s}\"}}",
                        .{pattern},
                    );
                    const got = fixture.harness.run(
                        arena,
                        .find,
                        args,
                        false,
                        &fixture.no_stop,
                        .direct,
                    );
                    errdefer std.debug.print("CASE {s}\n---\n{s}\n===\n", .{ args, got.text });
                    try testing.expect(got.failed);
                    try testing.expectEqualStrings(want, got.text);
                }
            } else {
                const got = fixture.harness.run(
                    arena,
                    .grep,
                    "{\"path\":\"local/unreadable.odin\",\"pattern\":\"Absent\"}",
                    false,
                    &fixture.no_stop,
                    .direct,
                );
                try testing.expect(got.failed);
                try testing.expectEqualStrings("search path \"local/unreadable.odin\": " ++
                    "Permission_Denied; verify the path before searching", got.text);
            }
        }
    }
    // With every file readable again the hit comes back.
    const back = fixture.harness.run(
        arena,
        .grep,
        "{\"path\":\"local\",\"pattern\":\"Target\",\"expand\":\"none\"}",
        false,
        &fixture.no_stop,
        .direct,
    );
    try testing.expect(!back.failed);
    try testing.expectEqualStrings("local/hit.odin:2:Target :: 1\n", back.text);
    const found = fixture.harness.run(
        arena,
        .read,
        "{\"path\":\"local/missing.odin\",\"symbol\":\"Target\"}",
        false,
        &fixture.no_stop,
        .direct,
    );
    errdefer std.debug.print("FOUND\n---\n{s}\n===\n", .{found.text});
    // The folder opens again: the search reaches the file. Without a parser here its answer
    // rests on line-based guesses, which name the file and establish no absence.
    try testing.expect(std.mem.find(u8, found.text, "cannot list") == null);
    try testing.expect(std.mem.find(u8, found.text, "local/hit.odin") != null);
}

// reference: src/harness/display_path_test.odin:11
test "harness: a path inside the root shows relative, a path outside stays absolute" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.own_checkout();
    const arena = fixture.arena_state.allocator();
    const io = testing.io;
    var other_dir = testing.tmpDir(.{});
    defer other_dir.cleanup();
    try other_dir.dir.createDirPath(io, ".git");
    const other = try paths.real_path(
        arena,
        io,
        try other_dir.dir.realPathFileAlloc(io, ".", arena),
    );
    try put_file(fixture.root, "src/a.odin", "package a\n\nalpha :: proc() {}\n");
    try put_file(other, "b.odin", "package b\n\nbeta :: proc() {}\n");
    const root = fixture.root;
    const inside = try arena.print("{s}/src/a.odin", .{root});
    const outside = try arena.print("{s}/b.odin", .{other});
    var trees: TreeFinder = .{ .io = io };
    defer trees.deinit();
    const dir = try Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    var disk: @import("../scout/tree.zig").DiskTree = .{ .io = io, .root = dir };
    var tree = disk.tree();
    tree.checkout = root;
    var scout: @import("../scout/tool.zig").Scout = .{
        .io = io,
        .tree = tree,
        .finder = trees.finder(),
        .store = null,
        .session = "",
    };
    const Case = struct { tool: ?catalog.Kind, args: []const u8, want: []const u8, in_tree: bool };
    const cases = [_]Case{
        .{
            .tool = .read,
            .args = try arena.print("{{\"path\":\"{s}/src/none.odin\"}}", .{root}),
            .want = "cannot read src/none.odin: Not_Exist\nNearest folder that exists: src.",
            .in_tree = true,
        },
        .{
            .tool = .read,
            .args = try arena.print("{{\"path\":\"{s}\",\"symbol\":\"nothing_here\"}}", .{inside}),
            .want = "",
            .in_tree = true,
        },
        .{
            .tool = .grep,
            .args = try arena.print("{{\"pattern\":\"alpha\",\"path\":\"{s}/src\"}}", .{root}),
            .want = "alpha · src/a.odin:3-3",
            .in_tree = true,
        },
        .{
            .tool = .grep,
            .args = try arena.print("{{\"pattern\":\"alpha\",\"path\":\"{s}/gone\"}}", .{root}),
            .want = "search path \"gone\": Not_Exist",
            .in_tree = true,
        },
        .{
            .tool = .ls,
            .args = try arena.print("{{\"path\":\"{s}/gone\"}}", .{root}),
            .want = "cannot list gone: Not_Exist",
            .in_tree = true,
        },
        .{
            .tool = null,
            .args = try arena.print(
                "{{\"path\":\"{s}/src\",\"queries\":[" ++
                    "{{\"id\":\"s\",\"op\":\"occurrences\",\"pattern\":\"alpha\"}}]}}",
                .{root},
            ),
            .want = "src/a.odin",
            .in_tree = true,
        },
        .{
            .tool = .edit,
            .args = try arena.print(
                "{{\"path\":\"{s}\",\"old\":\"zzz\",\"new\":\"y\"}}",
                .{inside},
            ),
            .want = "edit 1: old not found in src/a.odin ",
            .in_tree = true,
        },
        .{
            .tool = .edit,
            .args = try arena.print(
                "{{\"path\":\"{s}\",\"old\":\"alpha\",\"new\":\"alpha2\"}}",
                .{inside},
            ),
            .want = "Edited src/a.odin (1 change)",
            .in_tree = true,
        },
        .{
            .tool = .write,
            .args = try arena.print("{{\"path\":\"{s}/src/c.txt\",\"content\":\"x\\n\"}}", .{root}),
            .want = "Created src/c.txt (1 lines)",
            .in_tree = true,
        },
        .{
            .tool = .read,
            .args = try arena.print("{{\"path\":\"{s}/none.odin\"}}", .{other}),
            .want = try arena.print(
                "cannot read {s}/none.odin: Not_Exist\nNearest folder that exists: {s}.",
                .{ other, other },
            ),
            .in_tree = false,
        },
        .{
            .tool = .edit,
            .args = try arena.print(
                "{{\"path\":\"{s}\",\"old\":\"beta\",\"new\":\"beta2\"}}",
                .{outside},
            ),
            .want = try arena.print("Edited {s} (1 change)", .{outside}),
            .in_tree = false,
        },
        .{
            .tool = .grep,
            .args = try arena.print("{{\"pattern\":\"beta\",\"path\":\"{s}\"}}", .{other}),
            .want = try arena.print("beta2 · {s}/b.odin:3-3", .{other}),
            .in_tree = false,
        },
    };
    var failed: u32 = 0;
    for (cases) |case| {
        const got = if (case.tool) |tool|
            fixture.harness.run(arena, tool, case.args, false, &fixture.no_stop, .direct).text
        else
            (try scout.call(arena, case.args, false)).text;
        var bad = case.want.len > 0 and std.mem.find(u8, got, case.want) == null;
        if (case.in_tree and std.mem.find(u8, got, root) != null) bad = true;
        if (bad) {
            failed += 1;
            std.debug.print("CASE {s}: wanted {q} in {q}\n", .{ case.args, case.want, got });
        }
    }
    try testing.expectEqual(0, failed);
}

test "harness: grep expand=definition names the definition of a match; body=true shows it once" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    // A session reads definitions with the grammars, as the session catalog sets its finder.
    var trees: TreeFinder = .{ .io = testing.io };
    defer trees.deinit();
    fixture.harness.context.finder = trees.finder();
    try put_file(fixture.root, "a.odin", "package p\n\n// Doc of helper.\n" ++
        "helper :: proc(n: int) -> int {\n\treturn n * 2\n}\n\nThing :: struct {\n\tx: int,\n}\n");
    try put_file(fixture.root, "b.odin", "package p\n\n@(private)\n" ++
        "started :: proc(s: int, name: string) -> int {\n\treturn s\n}\n\n" ++
        "ensure :: proc(\n\ts: int,\n\tlast := false,\n) -> int {\n\treturn s\n}\n");
    try put_file(fixture.root, "lib/m.py", "import os\n\n# Doc of top.\ndef top(a):\n" ++
        "    return a\n\n\nclass Box:\n    \"\"\"A box.\"\"\"\n\n    def get(self):\n" ++
        "        return 1\n\n    def put(self, x):\n        pass\n");
    try put_file(fixture.root, "lib/m.ts", "// Doc of add.\n" ++
        "function add(a: number, b: number): number {\n  return a + b;\n}\n\n" ++
        "class Shape {\n  area(): number {\n    return 0;\n  }\n}\n\n" ++
        "interface Named {\n  name: string;\n}\n");
    try put_file(fixture.root, "lib/m.c", "#include <stdio.h>\n\n// Doc of sum.\n" ++
        "int sum(int a, int b) {\n\treturn a + b;\n}\n\nstruct point {\n\tint x;\n};\n\n" ++
        "static void helper(void) {}\n");
    const Case = struct { args: []const u8, failed: bool, want: []const u8 };
    var failures: u32 = 0;
    for ([_]Case{
        .{
            .args = "{\"pattern\":\"return n\",\"path\":\"a.odin\",\"expand\":\"definition\"}",
            .failed = false,
            .want = "5:\treturn n * 2  [in helper 4-6: helper :: proc(n: int) -> int]\n",
        },
        .{
            // The signature takes the attribute line and a header over several lines.
            .args = "{\"pattern\":\"return s\",\"path\":\"b.odin\",\"expand\":\"definition\"}",
            .failed = false,
            .want = "5:\treturn s  [in started 3-6: @(private) started :: proc(s: int, " ++
                "name: string) -> int]\n12:\treturn s  [in ensure 8-13: ensure :: proc( " ++
                "s: int, last := false, ) -> int]\n",
        },
        .{
            .args = "{\"pattern\":\"zzz_none\",\"path\":\"lib\",\"expand\":\"definition\"}",
            .failed = false,
            .want = "No matches",
        },
        .{
            .args = "{\"pattern\":\"return\",\"path\":\"lib\",\"expand\":\"symbol\"}",
            .failed = true,
            .want = "expand takes \"definition\"",
        },
        .{
            .args = "{\"pattern\":\"return\",\"path\":\"lib\",\"body\":true}",
            .failed = false,
            .want = "sum · lib/m.c:4-6",
        },
        .{
            .args = "{\"pattern\":\"return\",\"path\":\"lib\",\"body\":true,\"expand\":\"none\"}",
            .failed = false,
            .want = "lib/m.c:5:\treturn a + b;\n",
        },
        .{
            .args = "{\"pattern\":\"return\",\"path\":\"lib\",\"expand\":\"definition\"}",
            .failed = false,
            .want = "lib/m.c:5:\treturn a + b;  [in sum 4-6: int sum(int a, int b)]\n",
        },
        .{
            .args = "{\"pattern\":\"return\",\"path\":\"lib\",\"expand\":\"definition\"}",
            .failed = false,
            .want = "lib/m.py:5:    return a  [in top 4-5: def top(a):]\n" ++
                "lib/m.py:12:        return 1  [in Box.get 11-12: def get(self):]\n",
        },
        .{
            .args = "{\"pattern\":\"return\",\"path\":\"lib\",\"expand\":\"definition\"}",
            .failed = false,
            .want = "lib/m.ts:3:  return a + b;  [in add 2-4: function add(a: number, b: " ++
                "number): number]\nlib/m.ts:8:    return 0;  [in Shape.area 7-9: area(): number]\n",
        },
        .{
            .args = "{\"pattern\":\"Doc of\",\"path\":\"lib\",\"expand\":\"definition\"}",
            .failed = false,
            .want = "lib/m.c:3:// Doc of sum.  [in sum 4-6: int sum(int a, int b)]\n",
        },
        .{
            .args = "{\"pattern\":\"x\",\"path\":\"lib/m.c\",\"expand\":\"definition\"," ++
                "\"body\":true}",
            .failed = false,
            .want = "point.x · lib/m.c:9-9 · 1 line\n     9#c9\t\tint x;\n",
        },
    }) |case| {
        const got = fixture.harness.run(arena, .grep, case.args, false, &fixture.no_stop, .direct);
        if (case.failed != got.failed or std.mem.find(u8, got.text, case.want) == null) {
            std.debug.print("CASE {s}\n---\n{s}\n===\n", .{ case.args, got.text });
            failures += 1;
        }
    }
    const once = fixture.harness.run(
        arena,
        .grep,
        "{\"pattern\":\"a\",\"path\":\"lib/m.ts\",\"expand\":\"definition\",\"body\":true}",
        false,
        &fixture.no_stop,
        .direct,
    );
    try testing.expectEqual(1, std.mem.count(u8, once.text, "add · lib/m.ts:2-4"));
    // The cases whose texts hold several parts in order.
    const Ordered = struct { args: []const u8, want: []const []const u8 };
    for ([_]Ordered{
        .{
            .args = "{\"pattern\":\"return|import\",\"path\":\"lib\",\"expand\":\"definition\"," ++
                "\"body\":true}",
            .want = &.{
                "sum · lib/m.c:4-6 · 3 lines + 1 doc line\n     3#b9\t// Doc of sum.\n",
                "top · lib/m.py:4-5",
                "Box.get · lib/m.py:11-12",
                "add · lib/m.ts:2-4",
                "Shape.area · lib/m.ts:7-9",
                "[1 matches outside every definition]\nlib/m.py:1:import os\n",
            },
        },
        .{
            .args = "{\"pattern\":\"return\",\"path\":\"lib/m.py\",\"expand\":\"definition\"," ++
                "\"body\":true,\"json\":true}",
            .want = &.{
                "{\"items\":[{\"path\":\"lib/m.py\",\"name\":\"top\"",
                "\"text\":\"# Doc of top.\\ndef top(a):\\n    return a\"",
                "\"name\":\"get\"",
                "\"outside\":[]}",
            },
        },
    }) |case| {
        const got = fixture.harness.run(arena, .grep, case.args, false, &fixture.no_stop, .direct);
        var at: usize = 0;
        var holds = !got.failed;
        for (case.want) |want| {
            if (!holds) break;
            const found = std.mem.find(u8, got.text[at..], want) orelse {
                holds = false;
                break;
            };
            at += found + want.len;
        }
        if (!holds) {
            std.debug.print("CASE {s}\n---\n{s}\n===\n", .{ case.args, got.text });
            failures += 1;
        }
    }
    try testing.expectEqual(0, failures);
}

test "harness: a missing path names the nearest folder and its close names" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.own_checkout();
    const arena = fixture.arena_state.allocator();
    const root = fixture.root;
    const names =
        [_][]const u8{ "app_tools.odin", "app_plan_popup.odin", "main.odin", "zz_other.odin" };
    for (names) |name| {
        try put_file(root, try arena.print("src/gui/{s}", .{name}), "x\n");
    }
    try Io.Dir.cwd().createDirPath(testing.io, try arena.print("{s}/src/project_db", .{root}));
    const Case = struct {
        tool: catalog.Kind,
        args: []const u8,
        want: []const []const u8,
        not: []const u8 = "",
    };
    var failed: u32 = 0;
    for ([_]Case{
        .{
            .tool = .read,
            .args = "{\"path\":\"src/gui/app_tool.odin\"}",
            .want = &.{"Close names there: app_tools.odin"},
        },
        .{
            .tool = .read,
            .args = "{\"path\":\"src/gui/app_planner.odin\"}",
            .want = &.{"app_plan_popup.odin"},
            .not = "zz_other",
        },
        .{
            .tool = .ls,
            .args = "{\"path\":\"src/guii/widgets\"}",
            .want = &.{"Close names there: gui/"},
        },
        .{
            .tool = .grep,
            .args = "{\"pattern\":\"x\",\"path\":\"src/gui/qqqq\"}",
            .want = &.{ "verify the path", "It has: app_plan_popup.odin, app_tools.odin" },
        },
        .{
            .tool = .ls,
            .args = "{\"path\":\"src/projectdb\"}",
            .want = &.{"Close names there: project_db/"},
        },
    }) |case| {
        const got = fixture.harness.run(
            arena,
            case.tool,
            case.args,
            false,
            &fixture.no_stop,
            .direct,
        );
        var bad = !got.failed;
        for (case.want) |want| if (std.mem.find(u8, got.text, want) == null) {
            bad = true;
        };
        if (case.not.len > 0 and std.mem.find(u8, got.text, case.not) != null) bad = true;
        if (bad) {
            failed += 1;
            std.debug.print("CASE {t} {s}\n---\n{s}\n===\n", .{ case.tool, case.args, got.text });
        }
    }
    try testing.expectEqual(0, failed);
}

test "harness: a missing read shows the path relative in each read mode" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.own_checkout();
    const arena = fixture.arena_state.allocator();
    const root = fixture.root;
    try put_file(root, "src/gui/app_md_view.odin", "package gui\n");
    const Case = struct { path: []const u8, shown: []const u8, near: []const u8, has: []const u8 };
    const read_modes = [_][]const u8{ "", ",\"raw\":true", ",\"outline\":true", ",\"region\":1" };
    var failed: u32 = 0;
    for ([_]Case{
        .{
            .path = "src/gui/app_md_source.odin",
            .shown = "src/gui/app_md_source.odin",
            .near = "src/gui",
            .has = "Close names there: app_md_view.odin",
        },
        .{
            .path = "./src//gui/app_md_source.odin",
            .shown = "src/gui/app_md_source.odin",
            .near = "src/gui",
            .has = "Close names there: app_md_view.odin",
        },
        .{
            .path = "src/guii/widgets/a.odin",
            .shown = "src/guii/widgets/a.odin",
            .near = "src",
            .has = "Close names there: gui/",
        },
        .{
            .path = "src/gui/zzzz",
            .shown = "src/gui/zzzz",
            .near = "src/gui",
            .has = "It has: app_md_view.odin",
        },
        .{ .path = "absent/a.odin", .shown = "absent/a.odin", .near = ".", .has = "It has: src/" },
    }) |case| {
        for ([_]bool{ false, true }) |absolute| {
            const path = if (absolute)
                try arena.print("{s}/{s}", .{ root, case.path })
            else
                case.path;
            for (read_modes) |mode| {
                const args = try arena.print("{{\"path\":\"{s}\"{s}}}", .{ path, mode });
                const got =
                    fixture.harness.run(arena, .read, args, false, &fixture.no_stop, .direct);
                const head = try arena.print("cannot read {s}: Not_Exist", .{case.shown});
                const near = try arena.print("Nearest folder that exists: {s}.", .{case.near});
                if (!got.failed or !std.mem.startsWith(u8, got.text, head) or
                    std.mem.find(u8, got.text, near) == null or
                    std.mem.find(u8, got.text, case.has) == null or
                    std.mem.find(u8, got.text, root) != null)
                {
                    failed += 1;
                    std.debug.print("CASE {s}\n---\n{s}\n===\n", .{ args, got.text });
                }
            }
        }
    }
    try put_file(root, "binary.dat", "a\x00b");
    const whole_modes =
        [_][]const u8{ ",\"whole\":true", ",\"whole\":true,\"byte\":0", ",\"outline\":true" };
    for ([_]bool{ false, true }) |absolute| {
        const binary = if (absolute) try arena.print("{s}/binary.dat", .{root}) else "./binary.dat";
        for (whole_modes) |mode| {
            const args = try arena.print("{{\"path\":\"{s}\"{s}}}", .{ binary, mode });
            const got = fixture.harness.run(arena, .read, args, false, &fixture.no_stop, .direct);
            const want = "binary.dat is a binary file (3 bytes)";
            if (!got.failed or !std.mem.eql(u8, got.text, want)) {
                failed += 1;
                std.debug.print("CASE {s}\n---\n{s}\n===\n", .{ args, got.text });
            }
        }
    }
    try testing.expectEqual(0, failed);
}

test "harness: path guesses do not replace a piece path or name a refused candidate" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.own_checkout();
    const arena = fixture.arena_state.allocator();
    try put_file(fixture.root, "src/only.txt", "unique text\n");
    const piece = fixture.harness.run(arena, .read,
        \\{"path":"only.txt","whole":true,"byte":0,"bytes":true}
    , false, &fixture.no_stop, .direct);
    try testing.expect(piece.failed);
    try testing.expect(std.mem.startsWith(u8, piece.text, "cannot read only.txt: Not_Exist"));
    fixture.harness.context.search_scope = .{ .context = &fixture, .check = struct {
        fn check(
            _: *anyopaque,
            _: std.mem.Allocator,
            path: []const u8,
        ) error{OutOfMemory}![]const u8 {
            return if (std.mem.endsWith(u8, path, "/src/only.txt")) "denied" else "";
        }
    }.check };
    inline for (.{ catalog.Kind.read, .grep, .find, .edit }) |kind| {
        const result = fixture.harness.run(arena, kind,
            \\{"path":"only.txt","pattern":"unique","old":"a","new":"b"}
        , false, &fixture.no_stop, .direct);
        try testing.expect(result.failed);
        try testing.expect(std.mem.find(u8, result.text, "src/only.txt") == null);
        try testing.expect(std.mem.find(u8, result.text, "unique text") == null);
    }
}

// reference: src/harness/natural_forms_test.odin:44
test "reference path_guess_test" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const root = fixture.root;
    const guess = @import("path_guess.zig").guess;
    const Files = @import("files.zig");
    const context: Files.Context = .{ .io = testing.io, .root = root };
    try fixture.tmp.dir.createDirPath(testing.io, "root/.git");
    for ([_][]const u8{ "src/app/main.odin", "src/lib/a/util.odin", "src/lib/b/util.odin" }) |path| {
        try put_file(root, path, "x\n");
    }
    try expect_guess((try guess(arena, &context, "app/main.odin")), "/src/app/main.odin");
    try expect_guess((try guess(arena, &context, "main.odin")), "/src/app/main.odin");
    const ambiguous = try guess(arena, &context, "util.odin");
    try testing.expect(ambiguous == .several);
    try testing.expectEqual(2, ambiguous.several.len);
    try expect_guess((try guess(arena, &context, "a/util.odin")), "/src/lib/a/util.odin");
    try testing.expect((try guess(arena, &context, "nothing.odin")) == .none);

    const base = try fixture.tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const outside = try std.fs.path.join(arena, &.{ base, "ymir_guess_test_out" });
    try fixture.tmp.dir.createDirPath(testing.io, "ymir_guess_test_out");
    try put_file(outside, "leak.odin", "x\n");
    try put_file(root, "src/env", "x\n");
    try fixture.tmp.dir.symLink(testing.io, outside, "root/src/link", .{ .is_directory = true });
    const leak = try std.fs.path.join(arena, &.{ outside, "leak.odin" });
    for ([_][]const u8{
        "../env", "..", "src/../../ymir_guess_test_out/leak.odin", "link/leak.odin", "leak.odin", leak,
    }) |path| {
        errdefer std.debug.print("guess {s}\n", .{path});
        try testing.expect((try guess(arena, &context, path)) == .none);
    }

    try fixture.tmp.dir.createDirPath(testing.io, "ymir_guess_test_git");
    const git = try std.fs.path.join(arena, &.{ base, "ymir_guess_test_git" });
    try put_file(git, ".gitignore", "ignored/\n");
    try put_file(git, "ignored/only.odin", "x\n");
    try put_file(git, "kept/k.odin", "x\n");
    const initialized = try @import("safe_root").run_git(arena, testing.io, .{
        .args = &.{ "init", "-q", git },
        .timeout = (Io.Timeout{ .duration = .{
            .raw = .fromSeconds(10),
            .clock = .awake,
        } }).toDeadline(testing.io),
    });
    try testing.expect(initialized.term.success());
    const git_context: Files.Context = .{ .io = testing.io, .root = git };
    try testing.expect((try guess(arena, &git_context, "only.odin")) == .none);
    try expect_guess((try guess(arena, &git_context, "k.odin")), "/kept/k.odin");
    try expect_guess((try guess(arena, &git_context, "kept")), "/kept");
    const wrong_git = try guess(arena, &git_context, "wrong/k.odin");
    try testing.expect(wrong_git == .several);
    try testing.expectEqual(1, wrong_git.several.len);
    try testing.expectEqualStrings("kept/k.odin", wrong_git.several[0]);

    const misplaced = try guess(arena, &context, "src/wrong/main.odin");
    try testing.expect(misplaced == .several);
    try testing.expectEqual(1, misplaced.several.len);
    try testing.expectEqualStrings("src/app/main.odin", misplaced.several[0]);
    const Case = struct { tool: catalog.Kind, args: []const u8, text: []const u8, failed: bool };
    for ([_]Case{
        .{ .tool = .read, .args = "{\"path\":\"main.odin\"}", .text = "resolved from main.odin", .failed = false },
        .{
            .tool = .edit,
            .args = "{\"path\":\"main.odin\",\"old\":\"x\",\"new\":\"y\"}",
            .text = "path=\"src/app/main.odin\"",
            .failed = true,
        },
        .{ .tool = .read, .args = "{\"path\":\"util.odin\"}", .text = "src/lib/a/util.odin, src/lib/b/util.odin", .failed = true },
        .{ .tool = .read, .args = "{\"path\":\"src/wrong/main.odin\",\"outline\":true}", .text = "src/app/main.odin", .failed = true },
        .{ .tool = .read, .args = "{\"path\":\"src/app/main.odin\",\"offset\":50}", .text = "offset 50 clamped", .failed = false },
    }) |case| {
        const result = fixture.harness.run(arena, case.tool, case.args, false, &fixture.no_stop, .direct);
        errdefer std.debug.print("{s}: {s}\n", .{ case.args, result.text });
        try testing.expectEqual(case.failed, result.failed);
        try testing.expect(std.mem.find(u8, result.text, case.text) != null);
        if (case.failed) try testing.expect(std.mem.find(u8, result.text, "resolved from") == null);
    }
    const original = try fixture.tmp.dir.readFileAlloc(testing.io, "root/src/app/main.odin", arena, .limited(100));
    try testing.expectEqualStrings("x\n", original);
}

fn expect_guess(guess: @import("path_guess.zig").Guess, suffix: []const u8) !void {
    errdefer std.debug.print("expected a guess ending in {s}, got {t}\n", .{ suffix, guess });
    try testing.expect(guess == .found);
    try testing.expect(std.mem.endsWith(u8, guess.found, suffix));
}

test "harness: a moved path lists its candidates, reads its one match and edit names it" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const root = fixture.root;
    // The fixture's own repository: the guess lists its files, not the checkout's around it.
    const init = fixture.bash(
        \\{"command":"git init -q"}
    );
    // skip: missing git binary on PATH.
    if (init.failed) return error.SkipZigTest;
    try put_file(root, "src/one/moved.odin", "package one\n");
    try put_file(root, "src/two/moved.odin", "package two\n");
    try put_file(root, "src/three/only.odin", "package three\n");
    const absolute = try arena.print("{s}/src/gui/moved.odin", .{root});
    const Case = struct { tool: catalog.Kind, args: []const u8, text: []const u8, failed: bool };
    for ([_]Case{
        .{
            .tool = .read,
            .args = "{\"path\":\"src/gui/moved.odin\"}",
            .text = "cannot read src/gui/moved.odin: no such file\nno file src/gui/moved.odin; " ++
                "it may be one of: src/one/moved.odin, src/two/moved.odin (give the full path)",
            .failed = true,
        },
        .{
            .tool = .read,
            .args = try arena.print("{{\"path\":\"{s}\"}}", .{absolute}),
            .text = try arena.print("cannot read src/gui/moved.odin: no such file\nno file {s}; " ++
                "it may be one of: src/one/moved.odin, src/two/moved.odin (give the full path)", .{
                absolute,
            }),
            .failed = true,
        },
        .{
            .tool = .read,
            .args = "{\"path\":\"only.odin\"}",
            .text = "[src/three/only.odin resolved from only.odin]\npath: src/three/only.odin\n" ++
                "lines: 1-1 of 1\ntext[1\t]{line\ttext:raw}:\n  1#30\tpackage three\n",
            .failed = false,
        },
        .{
            .tool = .grep,
            .args = "{\"pattern\":\"package\",\"path\":\"only.odin\"}",
            .text = "[src/three/only.odin resolved from only.odin]\n" ++
                "summary: 1 occurrence of package in 1 file\nshown: all\n" ++
                "\"src/three/only.odin\"[1]{line,role,text:raw}:\n  1#30,ref,package three\n",
            .failed = false,
        },
        .{
            .tool = .edit,
            .args = "{\"path\":\"only.odin\",\"old\":\"three\",\"new\":\"four\"}",
            .text = "cannot read only.odin: no such file; did you mean " ++
                "path=\"src/three/only.odin\"? Resend the edit with that path.",
            .failed = true,
        },
    }) |case| {
        const got =
            fixture.harness.run(arena, case.tool, case.args, false, &fixture.no_stop, .direct);
        errdefer std.debug.print("CASE {t} {s}\n---\n{s}\n===\n", .{
            case.tool,
            case.args,
            got.text,
        });
        try testing.expectEqual(case.failed, got.failed);
        try testing.expectEqualStrings(case.text, got.text);
    }
    // A name with folders and one match by its name alone is not taken: it is listed.
    const nested = fixture.harness.run(
        arena,
        .read,
        "{\"path\":\"gui/only.odin\"}",
        false,
        &fixture.no_stop,
        .direct,
    );
    try testing.expect(nested.failed);
    try testing.expectEqualStrings("cannot read gui/only.odin: no such file\nno file " ++
        "gui/only.odin; it may be one of: src/three/only.odin (give the full path)", nested.text);
}

test "harness: a read of an image names its type and size; the details name the file" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const root = fixture.root;
    try put_file(root, "image.png", "\x89PNG\r\n\x1a\n");
    const want = "image.png is an image (image/png, 8 bytes), not text. Look at a headless " ++
        "frame as text with dump and expect; crop a shot with shot F x y w h (scale <= 1) and " ++
        "compare files with cmp; or ask the user to look.";
    const details = try arena.print("{{\"image\":\"{s}/image.png\",\"mime\":\"image/png\"," ++
        "\"bytes\":8}}", .{root});
    for ([_][]const u8{ "./image.png", try arena.print("{s}/image.png", .{root}) }) |path| {
        const modes =
            [_][]const u8{ "", ",\"raw\":true", ",\"raw\":true,\"offset\":1", ",\"whole\":true" };
        for (modes) |mode| {
            const args = try arena.print("{{\"path\":\"{s}\"{s}}}", .{ path, mode });
            const got = fixture.harness.run(arena, .read, args, false, &fixture.no_stop, .direct);
            errdefer std.debug.print("CASE {s}\n---\n{s}\n{s}\n===\n", .{
                args,
                got.text,
                got.details_json,
            });
            try testing.expect(got.failed);
            try testing.expectEqualStrings(want, got.text);
            try testing.expectEqualStrings(details, got.details_json);
        }
    }
    // read_all's form takes the bytes of any file.
    const whole = fixture.harness.run(
        arena,
        .read,
        "{\"path\":\"image.png\",\"whole\":true,\"byte\":0}",
        false,
        &fixture.no_stop,
        .direct,
    );
    try testing.expect(std.mem.find(u8, whole.text, "is an image") == null);
}

// reference: src/agent_core/read_image_test.odin:17
// The harness part (lines 21-41): the refusal of shot.png, then read_all's whole bytes.
test "reference test_read_image: the refusal, the whole bytes and a binary without bytes" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR";
    try put_file(fixture.root, "shot.png", png);
    const refused = fixture.harness.run(
        arena,
        .read,
        "{\"path\":\"shot.png\"}",
        false,
        &fixture.no_stop,
        .direct,
    );
    errdefer std.debug.print("refused: {s}\n", .{refused.text});
    try testing.expect(refused.failed);
    const image = "is an image (image/png, 16 bytes), not text";
    try testing.expect(std.mem.find(u8, refused.text, image) != null);
    try testing.expect(std.mem.find(u8, refused.text, "shot F x y w h") != null);
    const whole = fixture.harness.run(
        arena,
        .read,
        "{\"path\":\"shot.png\",\"whole\":true,\"byte\":0,\"bytes\":true}",
        false,
        &fixture.no_stop,
        .direct,
    );
    errdefer std.debug.print("whole: {s}\n", .{whole.text});
    try testing.expect(!whole.failed);
    try testing.expectEqualStrings("16\n" ++ png, whole.text);
    const text_only = fixture.harness.run(
        arena,
        .read,
        "{\"path\":\"shot.png\",\"whole\":true,\"byte\":0}",
        false,
        &fixture.no_stop,
        .direct,
    );
    errdefer std.debug.print("text only: {s}\n", .{text_only.text});
    try testing.expect(text_only.failed);
    try testing.expect(std.mem.find(u8, text_only.text, "is a binary file (16 bytes)") != null);
}

test "harness: the scratch folder and ymir's state stay out of find and grep" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const root = fixture.root;
    // With rg installed the default find skips scratch. A builtin positive glob can enter it.
    try fixture.harness.search.configure(.{
        .path_env = try testing.environ.getAlloc(arena, "PATH"),
    });
    // skip: missing rg binary on PATH.
    if (fixture.harness.search.rg == null) return error.SkipZigTest;
    try put_file(root, ".ymir/local/.gitignore", "*\n");
    try put_file(root, ".ymir/local/tmp/w1/copy/a.odin", "package a // scratch_needle\n");
    try put_file(root, "src/a.odin", "package a\n");
    try put_file(root, ".ymir/local/project.json", "{}");
    try testing.expectEqual(.fff, fixture.harness.search.order.load(.acquire));
    const default = fixture.harness.run(
        arena,
        .find,
        "{\"pattern\":\"*\"}",
        false,
        &fixture.no_stop,
        .direct,
    );
    try testing.expectEqualStrings(
        "summary: 1 file in 1 folder\n\"src/\"[1]: a.odin\n",
        default.text,
    );
    try testing.expectEqualStrings("{\"search\":\"rg\"}", default.details_json);
    fixture.harness.search.set_order(.rg);
    const Case = struct { tool: catalog.Kind, args: []const u8 };
    var failed: u32 = 0;
    for ([_]Case{
        .{ .tool = .find, .args = "{\"pattern\":\"*.odin\"}" },
        .{ .tool = .find, .args = "{\"pattern\":\"*\"}" },
        .{ .tool = .grep, .args = "{\"pattern\":\"scratch_needle\"}" },
    }) |case| {
        const got =
            fixture.harness.run(arena, case.tool, case.args, false, &fixture.no_stop, .direct);
        var bad = false;
        for ([_][]const u8{ "copy/a.odin", "scratch_needle", "tmp/w1", "project.json" }) |not| {
            if (std.mem.find(u8, got.text, not) != null) bad = true;
        }
        if (case.tool == .find and std.mem.find(u8, got.text, "a.odin") == null) bad = true;
        if (bad) {
            failed += 1;
            std.debug.print("CASE {t} {s}\n---\n{s}\n===\n", .{ case.tool, case.args, got.text });
        }
    }
    try testing.expectEqual(0, failed);
}

const Searcher = @import("../search/backends.zig");

fn search_receiver_setup(fixture: *Fixture) (std.mem.Allocator.Error ||
    std.process.Environ.GetAllocError || error{ SkipZigTest, MissingSearchProgram })!void {
    const arena = fixture.arena_state.allocator();
    const library = testing.environ.getAlloc(arena, "YMIR_FFF_LIB") catch |err| switch (err) {
        // skip: missing YMIR_FFF_LIB shared library.
        error.EnvironmentVariableMissing => return error.SkipZigTest,
        else => return err,
    };
    try fixture.harness.search.configure(.{
        .path_env = try testing.environ.getAlloc(arena, "PATH"),
        .fff = .{ .override = library },
    });
    if (fixture.harness.search.rg == null) return error.MissingSearchProgram;
}

fn search_receiver_call(fixture: *Fixture, tool: catalog.Kind, args: []const u8) catalog.Result {
    return fixture.harness.run(
        fixture.arena_state.allocator(),
        tool,
        args,
        false,
        &fixture.no_stop,
        .direct,
    );
}

fn expect_no_scratch(text: []const u8) !void {
    for ([_][]const u8{ "copy/a.odin", "scratch_needle", "tmp/w1", "project.json" }) |name| {
        try testing.expect(std.mem.find(u8, text, name) == null);
    }
}

// reference: src/harness/miss_hint_test.odin:72
test "search receiver: scratch stays out of find, grep and scout" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try search_receiver_setup(&fixture);
    const arena = fixture.arena_state.allocator();
    const root = fixture.root;
    try put_file(root, ".ymir/local/.gitignore", "*\n");
    try put_file(root, ".ymir/local/tmp/w1/copy/a.odin", "package a // scratch_needle\n");
    try put_file(root, "src/a.odin", "package a\n");
    try put_file(root, ".ymir/local/project.json", "{}");

    try testing.expectEqual(.fff, fixture.harness.search.order.load(.acquire));
    for ([_]Searcher.Order{ .fff, .rg, .builtin }) |order| {
        fixture.harness.search.set_order(order);
        const listing = if (order == .builtin) "{\"search\":\"odin\"}" else "{\"search\":\"rg\"}";
        // The reference runs these on the default order. fff declines a find glob.
        // An explicit walk is a glob override on both hosts (the H336 ledger note).
        if (order != .builtin) {
            for ([_][]const u8{ "{\"pattern\":\"*.odin\"}", "{\"pattern\":\"*\"}" }) |args| {
                const got = search_receiver_call(&fixture, .find, args);
                errdefer std.debug.print("find {t} {s}: {q}\n", .{ order, args, got.text });
                try testing.expect(!got.failed);
                try expect_no_scratch(got.text);
                try testing.expectEqualStrings(
                    "summary: 1 file in 1 folder\n\"src/\"[1]: a.odin\n",
                    got.text,
                );
                try testing.expectEqualStrings(listing, got.details_json);
            }
        }
        const got = search_receiver_call(&fixture, .grep, "{\"pattern\":\"scratch_needle\"}");
        errdefer std.debug.print("grep {t}: {q}\n", .{ order, got.text });
        try testing.expect(!got.failed);
        try expect_no_scratch(got.text);
        const details = if (order == .fff) "{\"search\":\"fff\"}" else listing;
        try testing.expectEqualStrings(details, got.details_json);
    }

    const dir = try Io.Dir.cwd().openDir(testing.io, root, .{ .iterate = true });
    defer dir.close(testing.io);
    var disk: @import("../scout/tree.zig").DiskTree = .{ .io = testing.io, .root = dir };
    var tree = disk.tree();
    tree.checkout = root;
    var finder: TreeFinder = .{ .io = testing.io };
    defer finder.deinit();
    var scout: @import("../scout/tool.zig").Scout = .{
        .io = testing.io,
        .tree = tree,
        .finder = finder.finder(),
        .store = null,
        .session = "",
    };
    const got = try scout.call(arena, "{\"mode\":\"tree\",\"depth\":6,\"json\":true}", false);
    errdefer std.debug.print("scout: {q}\n", .{got.text});
    try testing.expect(!got.failed);
    try expect_no_scratch(got.text);
    try testing.expect(std.mem.find(u8, got.text, "a.odin") != null);
}

// reference: src/harness/search_regression_test.odin:312
// a0301b53d:src/harness/fff_search.odin:138-172
test "search receiver: fff, rg and walk give all permitted match lines" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try search_receiver_setup(&fixture);
    try put_file(fixture.root, "case.txt", "lower\nLOWER\nSpace WORD\n\n" ++
        "literal.dot\nliteralXdot\n_AZaz09\n");
    try put_file(fixture.root, "second.txt", "other\n");
    // Dotfiles stay skipped without a glob and match under a positive glob on all backends.
    try put_file(fixture.root, "src/.env", "literal\n");
    for ([_]Searcher.Order{ .fff, .rg, .builtin }) |order| {
        fixture.harness.search.set_order(order);
        const cut = search_receiver_call(
            &fixture,
            .grep,
            "{\"pattern\":\"literal\",\"limit\":1,\"expand\":\"none\"}",
        );
        try testing.expect(!cut.failed);
        try testing.expectEqualStrings(
            "[cut: 1 of 2 lines shown; the last line says more]\ncase.txt:5:literal.dot\n" ++
                "[1 more lines: 1 of 2 lines shown (2 matching lines in 1 files); " ++
                "narrow the pattern or the path, or raise limit]\n",
            cut.text,
        );
        const details = switch (order) {
            .fff => "{\"search\":\"fff\"}",
            .rg => "{\"search\":\"rg\"}",
            .builtin => "{\"search\":\"odin\"}",
        };
        try testing.expectEqualStrings(details, cut.details_json);
        const all = search_receiver_call(
            &fixture,
            .grep,
            "{\"pattern\":\"literal\",\"expand\":\"none\"}",
        );
        try testing.expect(!all.failed);
        try testing.expectEqualStrings(
            "case.txt:5:literal.dot\ncase.txt:6:literalXdot\n",
            all.text,
        );
        try testing.expectEqualStrings(details, all.details_json);
        const glob = search_receiver_call(
            &fixture,
            .grep,
            "{\"pattern\":\"literal\",\"glob\":\"*\",\"expand\":\"none\"}",
        );
        try testing.expect(!glob.failed);
        try testing.expectEqualStrings(
            "case.txt:5:literal.dot\ncase.txt:6:literalXdot\nsrc/.env:1:literal\n",
            glob.text,
        );
        try testing.expectEqualStrings(
            if (order == .fff) "{\"search\":\"rg\"}" else details,
            glob.details_json,
        );
    }

    fixture.harness.search.set_order(.fff);
    const written = search_receiver_call(
        &fixture,
        .write,
        "{\"path\":\"new.txt\",\"content\":\"literal\\n\"}",
    );
    try testing.expect(!written.failed);
    // The scan wait can return before the new path is visible. Wait for it before grep
    // checks coverage and caches a verdict for this index.
    const scan_wait_ms_max = 20_000;
    const scan_poll_ms = 10;
    const Stop = @import("../search/stop.zig");
    const scan_stop = Stop.after_ms(testing.io, null, scan_wait_ms_max);
    ready: {
        for (0..scan_wait_ms_max / scan_poll_ms) |attempt| {
            try scan_stop.check();
            if (attempt > 0 and attempt % 25 == 0) fixture.harness.search.note_change();
            var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
            defer scratch.deinit();
            const indexed = try fixture.harness.search.fff_indexed(
                scratch.allocator(),
                fixture.root,
                32,
                scan_stop,
            ) orelse return error.TestUnexpectedResult;
            for (indexed) |file| {
                if (std.mem.eql(u8, file.path, "new.txt")) break :ready;
            }
            try testing.io.sleep(.fromMilliseconds(scan_poll_ms), .awake);
        }
        return error.Timeout;
    }
    const rescanned = search_receiver_call(
        &fixture,
        .grep,
        "{\"pattern\":\"literal\",\"expand\":\"none\"}",
    );
    try testing.expect(!rescanned.failed);
    try testing.expectEqualStrings(
        "case.txt:5:literal.dot\ncase.txt:6:literalXdot\nnew.txt:1:literal\n",
        rescanned.text,
    );
    try testing.expectEqualStrings("{\"search\":\"fff\"}", rescanned.details_json);
}

// no reference test: git grep -n fff_match_lines a0301b53d -- src
// The pinned receiver returned these lines in fff-probe/harness_fff_coverage@fff.ref.txt.
test "search receiver: fff_match_lines" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try search_receiver_setup(&fixture);
    fixture.harness.search.set_order(.fff);

    // A .gitignore applies only inside a git repository: the root holds its own `.git`, so the
    // result does not depend on whether the checkout around the test folder is a repository.
    try put_file(fixture.root, ".git/info/exclude", "");
    try put_file(fixture.root, "normal/a.txt", "needle first\nother\nneedle third\n");
    try put_file(fixture.root, "normal/.gitignore", "ignored.txt\n");
    try put_file(fixture.root, "normal/ignored.txt", "needle ignored\n");
    try put_file(fixture.root, "normal/binary.txt", "\x00needle binary\n");
    const padding: [12000][6]u8 = @splat("other\n".*);
    const late_bytes = "needle before\n" ++ @as([72000]u8, @bitCast(padding)) ++
        "\x00needle after\n";
    try put_file(fixture.root, "late/a.txt", late_bytes);

    const normal = search_receiver_call(
        &fixture,
        .grep,
        "{\"path\":\"normal\",\"pattern\":\"needle\",\"expand\":\"none\"}",
    );
    try testing.expect(!normal.failed);
    try testing.expectEqualStrings("normal/a.txt:1:needle first\n" ++
        "normal/a.txt:3:needle third\n", normal.text);
    try testing.expectEqualStrings("{\"search\":\"fff\"}", normal.details_json);

    const late = search_receiver_call(
        &fixture,
        .grep,
        "{\"path\":\"late\",\"pattern\":\"needle\",\"expand\":\"none\"}",
    );
    try testing.expect(!late.failed);
    try testing.expectEqualStrings("late/a.txt:1:needle before\n", late.text);
    try testing.expectEqualStrings("{\"search\":\"rg\",\"wanted\":\"fff\"}", late.details_json);
}

const CANCEL_START_POLLS_MAX = 1000;
const CancelStart = (Io.Cancelable || error{RgDidNotStart})!Io.Clock.Timestamp;

fn cancel_after_rg_starts(
    dir: Io.Dir,
    stop: *std.atomic.Value(bool),
    outcome_slot: *CancelStart,
) void {
    defer stop.store(true, .release);
    outcome_slot.* = wait_for_rg(dir);
}

fn wait_for_rg(dir: Io.Dir) CancelStart {
    for (0..CANCEL_START_POLLS_MAX) |_| {
        if (dir.access(testing.io, "root/rg.pid", .{})) {
            try testing.io.sleep(.fromMilliseconds(50), .awake);
            return Io.Clock.Timestamp.now(testing.io, .awake);
        } else |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.FileNotFound => {},
            else => return error.RgDidNotStart,
        }
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.RgDidNotStart;
}

// reference: src/harness/search_cancel_test.odin:24
test "search receiver: cancel does not start rg or leave its started process alive" {
    // skip: requires POSIX (not supported on Windows).
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const io = testing.io;
    const arena = fixture.arena_state.allocator();
    try put_file(fixture.root, "a.txt", "needle\n");
    // exec keeps the sleeping process at the PID the fixture records.
    try fixture.tmp.dir.writeFile(io, .{
        .sub_path = "rg",
        .data = "#!/bin/sh\nprintf '%s\\n' \"$$\" > rg.pid\nexec /bin/sleep 30\n",
        .flags = .{ .permissions = .fromMode(0o700) },
    });
    const rg = try fixture.tmp.dir.realPathFileAlloc(io, "rg", arena);
    try fixture.harness.search.configure(.{ .order = .rg, .rg = rg });
    try testing.expect(fixture.harness.search.rg != null);
    const args = "{\"pattern\":\"needle\"}";
    fixture.no_stop.store(true, .release);
    var started = Io.Clock.Timestamp.now(io, .awake);
    const before = search_receiver_call(&fixture, .grep, args);
    try testing.expect(before.failed);
    try testing.expect(started.untilNow(io).raw.toMilliseconds() < 1000);
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(io, "root/rg.pid", .{}));

    fixture.no_stop.store(false, .release);
    var cancel_start: CancelStart = error.RgDidNotStart;
    const watcher = try std.Thread.spawn(.{}, cancel_after_rg_starts, .{
        fixture.tmp.dir, &fixture.no_stop, &cancel_start,
    });
    started = Io.Clock.Timestamp.now(io, .awake);
    const result = search_receiver_call(&fixture, .grep, args);
    const ended = Io.Clock.Timestamp.now(io, .awake);
    watcher.join();
    const canceled = try cancel_start;
    const raw = try fixture.tmp.dir.readFileAlloc(io, "root/rg.pid", arena, .limited(32));
    const pid = try std.fmt.parseInt(std.c.pid_t, std.mem.trim(u8, raw, "\r\n"), 10);
    try testing.expect(pid > 0);
    try testing.expectEqual(.SRCH, std.c.errno(std.c.kill(pid, @fromBackingInt(0))));
    try testing.expect(result.failed);
    try testing.expectEqualStrings("search cancelled", result.text);
    try testing.expectEqualStrings("search cancelled", before.text);
    const after_ms = canceled.durationTo(ended).raw.toMilliseconds();
    try testing.expect(after_ms >= 0 and after_ms < 1000);
    try testing.expect(started.durationTo(ended).raw.toMilliseconds() < 15_000);

    const read = search_receiver_call(&fixture, .read, "{\"path\":\"a.txt\"}");
    try testing.expect(read.failed);
    try testing.expectEqualStrings("interrupted", read.text);
    const find = search_receiver_call(&fixture, .find, "{\"pattern\":\"*\"}");
    try testing.expect(find.failed);
    try testing.expectEqualStrings("interrupted", find.text);
    const script = fixture.harness.run(arena, .grep, args, false, &fixture.no_stop, .script);
    try testing.expect(script.failed);
    try testing.expectEqualStrings("interrupted", script.text);
}

// reference: src/harness/search_regression_test.odin:86
// reference: src/harness/search_regression_test.odin:87
test "reference test_fff_scope_capability: the receiver preserves fallback arguments" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try search_receiver_setup(&fixture);
    try put_file(fixture.root, "Case/Keep.txt", "lower\nnext\n");
    try put_file(fixture.root, "Case Space/Keep.txt", "lower\n");
    const supported = search_receiver_call(
        &fixture,
        .grep,
        "{\"pattern\":\"lower\",\"path\":\"Case\",\"expand\":\"none\"}",
    );
    try testing.expect(!supported.failed);
    try testing.expectEqualStrings("Case/Keep.txt:1:lower\n", supported.text);
    try testing.expectEqualStrings("{\"search\":\"fff\"}", supported.details_json);
    for ([_][]const u8{
        "{\"pattern\":\"lower\",\"path\":\"Case Space\",\"expand\":\"none\"}",
        "{\"pattern\":\"lower\",\"path\":\"Case\",\"glob\":\"*codemode*\",\"expand\":\"none\"}",
        "{\"pattern\":\"lower\",\"path\":\"Case\",\"ignoreCase\":true,\"expand\":\"none\"}",
        "{\"pattern\":\"lower\",\"path\":\"Case\",\"context\":1,\"expand\":\"none\"}",
    }, 0..) |args, index| {
        fixture.harness.search.set_order(.rg);
        const baseline = search_receiver_call(&fixture, .grep, args);
        fixture.harness.search.set_order(.fff);
        const got = search_receiver_call(&fixture, .grep, args);
        try testing.expect(!baseline.failed);
        try testing.expect(!got.failed);
        try testing.expectEqualStrings(baseline.text, got.text);
        try testing.expectEqualStrings("{\"search\":\"rg\"}", baseline.details_json);
        errdefer std.debug.print("capability fallback {s}: {q}\n", .{ args, got.details_json });
        try testing.expectEqualStrings(
            if (index == 0) "{\"search\":\"rg\",\"wanted\":\"fff\"}" else "{\"search\":\"rg\"}",
            got.details_json,
        );
    }
}

test "harness: a grep past the cap names its spill file; a read stops at the read cap" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    var big: std.Io.Writer.Allocating = .init(arena);
    for (1..5001) |line| try big.writer.print("{d:0>9}\n", .{line});
    try put_file(fixture.root, "big.txt", big.written());
    const args = "{\"pattern\":\"0\",\"path\":\"big.txt\",\"limit\":10000}";
    const ends = [_][]const u8{ " — read/grep it]\n", "; read that file, not this text]\n" };
    for ([_]bash_module.Presentation{ .direct, .script }, ends) |presentation, end| {
        const grep = fixture.harness.run(arena, .grep, args, false, &fixture.no_stop, presentation);
        try testing.expect(!grep.failed);
        try testing.expect(grep.text.len < cap_module.CAP + 300);
        try testing.expect(std.mem.endsWith(u8, grep.text, end));
        const named = std.mem.findLast(u8, grep.text, "whole output: ").?;
        const spill = grep.text[named + "whole output: ".len .. grep.text.len - end.len];
        const whole = try Io.Dir.cwd().readFileAlloc(testing.io, spill, arena, .unlimited);
        try testing.expect(std.mem.count(u8, whole, "\n") >= 5000);
        // The head only: the kept text is the start of the whole text.
        try testing.expect(std.mem.startsWith(u8, whole, grep.text[0..named][0..1000]));
    }
    const read = fixture.harness.run(
        arena,
        .read,
        "{\"path\":\"big.txt\"}",
        false,
        &fixture.no_stop,
        .direct,
    );
    try testing.expect(read.text.len <= cap_module.READ_CAP + 200);
    try testing.expect(std.mem.find(u8, read.text, " of 5000\ntext[") != null);
    const limited = fixture.harness.run(
        arena,
        .read,
        "{\"path\":\"big.txt\",\"limit\":2000}",
        false,
        &fixture.no_stop,
        .direct,
    );
    try testing.expect(limited.text.len <= cap_module.READ_CAP + 200);
    try testing.expect(std.mem.find(u8, limited.text, "\nlines: 1-2000 of 5000\n") != null);
    const last = limited.text[limited.text.len - 100 ..];
    if (std.mem.find(u8, last, "limit") != null) {
        std.debug.print("READ END\n{s}\n", .{last});
        return error.TestUnexpectedResult;
    }
}

/// Lines 1 to `count` of nine digits each: "000000001\n" and on.
fn numbered(arena: std.mem.Allocator, count: u32) ![]const u8 {
    var text: std.Io.Writer.Allocating = .init(arena);
    for (1..count + 1) |line| try text.writer.print("{d:0>9}\n", .{line});
    return text.written();
}

test "harness bash: past the cap a direct call names a spill file that read and grep open" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const result = fixture.bash_as(
        "{\"command\":\"seq -f '%09g' 1 2000; " ++
            "echo 'src/mid.odin:5:1: error: in the middle'; seq -f '%09g' 1 2000; " ++
            "echo 'src/x.odin:12:3: error: boom'; echo 'FAILED 1 test'; " ++
            "yes 'warning line' | head -2000 >&2; exit 1\"}",
        .direct,
    );
    try testing.expect(result.failed);
    try testing.expect(result.text.len < cap_module.CAP + 1000);
    const facts = std.mem.find(u8, result.text, "[exit 1 · ").?;
    // The tail's error lines stay in the text, before the facts line.
    const tail = std.mem.find(u8, result.text, "src/x.odin:12:3: error: boom\nFAILED 1 test\n").?;
    try testing.expect(tail < facts);
    // stderr keeps 125 head lines: line 4004 of the spill file is [stderr].
    try testing.expect(std.mem.find(u8, result.text, "bytes cut (lines 4130–") != null);
    const marker_at = std.mem.find(u8, result.text, "; whole output: ").?;
    const spill_start = marker_at + "; whole output: ".len;
    const spill_end = std.mem.find(u8, result.text[spill_start..], " — read/grep it]").?;
    const spill = result.text[spill_start..][0..spill_end];
    const marker = try arena.print("; whole output: {s} — read/grep it]", .{spill});
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, result.text, marker));
    try testing.expect(std.mem.find(u8, result.text[facts..], "\n[errors: 2]\n" ++
        "  src/mid.odin:5:1 error: in the middle\n  src/x.odin:12:3 error: boom\n") != null);
    const out = try arena.print(
        "{s}src/mid.odin:5:1: error: in the middle\n{s}src/x.odin:12:3: error: boom\n" ++
            "FAILED 1 test\n",
        .{ try numbered(arena, 2000), try numbered(arena, 2000) },
    );
    var errs: std.Io.Writer.Allocating = .init(arena);
    for (0..2000) |_| try errs.writer.writeAll("warning line\n");
    const whole = try Io.Dir.cwd().readFileAlloc(testing.io, spill, arena, .unlimited);
    const want = try arena.print("{s}[stderr]\n{s}", .{ out, errs.written() });
    try testing.expectEqualStrings(want, whole);
    // The spill file is a file the tools open.
    const read = fixture.harness.run(
        arena,
        .read,
        try arena.print("{{\"path\":\"{s}\",\"offset\":4001,\"limit\":3}}", .{spill}),
        false,
        &fixture.no_stop,
        .direct,
    );
    try testing.expect(!read.failed);
    try testing.expect(std.mem.find(u8, read.text, "src/x.odin:12:3: error: boom") != null);
    const grep = fixture.harness.run(
        arena,
        .grep,
        try arena.print("{{\"pattern\":\"error: boom\",\"path\":\"{s}\"}}", .{spill}),
        false,
        &fixture.no_stop,
        .direct,
    );
    try testing.expect(!grep.failed);
    try testing.expect(std.mem.find(u8, grep.text, "4002") != null);
}

test "harness bash: stdout and stderr share one cap; a stream's unused share goes to the other" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    // 4,200 bytes on stderr only.
    var errs: std.Io.Writer.Allocating = .init(arena);
    for (0..200) |_| try errs.writer.writeAll("k.c:2:1: error: boom\n");
    const only_err = fixture.bash_as(
        \\{"command":"for i in $(seq 1 200); do echo 'k.c:2:1: error: boom'; done >&2; exit 1"}
    , .direct);
    const err_head = try arena.print("[stderr]\n{s}[exit 1", .{errs.written()});
    try testing.expect(std.mem.startsWith(u8, only_err.text, err_head));
    // 11,000 bytes in all: nothing is cut.
    const both = fixture.bash_as(
        "{\"command\":\"head -c 10000 /dev/zero | tr '\\\\0' o; " ++
            "head -c 1000 /dev/zero | tr '\\\\0' e >&2\"}",
        .direct,
    );
    const out: [10_000]u8 = @splat('o');
    const small: [1_000]u8 = @splat('e');
    try expect_facts(both.text, &out ++ "\n[stderr]\n" ++ &small ++ "\n[exit 0 · ", "]\n");
    // 61,500 bytes on stderr, nothing on stdout: stderr gets the whole cap.
    const big = fixture.bash_as(
        "{\"command\":\"for i in $(seq 1 1500); " ++
            "do echo e234567890123456789012345678901234567890; done >&2; exit 1\"}",
        .direct,
    );
    try testing.expect(big.text.len > cap_module.CAP - 100);
    try testing.expect(big.text.len < cap_module.CAP + 300);
    // 4,400 lines on stderr: stderr gets all 2,000 lines.
    const lines = fixture.bash_as(
        \\{"command":"seq -f '%09g' 1 4400 >&2; exit 1"}
    , .direct);
    try testing.expect(std.mem.find(u8, lines.text, "000004400\n") != null);
    try testing.expect(std.mem.count(u8, lines.text, "\n") < 2010);
}
// reference: src/harness/harness_test.odin:339
test "harness reference bash: two calls get scratch without changing TMPDIR" {
    try skip_windows();
    const io = testing.io;
    const relative = ".ymir/local/tmp/w1";
    var fixture: Fixture = undefined;
    try fixture.init_with_scratch("/bin/bash", &.{null}, relative);
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const scratch = try std.fs.path.join(arena, &.{ fixture.root, relative });
    try Io.Dir.cwd().deleteDir(io, scratch);
    const not_temp = try arena.print("|{s}", .{scratch});
    const args =
        \\{"command":"printf '%s|%s\n' \"$YMIR_SCRATCH\" \"${TMPDIR:-unset}\""}
    ;
    for (0..2) |_| {
        const result = fixture.bash_as(args, .direct);
        var made = try Io.Dir.cwd().openDir(io, scratch, .{});
        made.close(io);
        try testing.expectStringStartsWith(result.text, ".ymir/local/tmp/w1|");
        try testing.expect(std.mem.find(u8, result.text, not_temp) == null);
    }
}
fn expect_reference_contains(
    haystack: []const u8,
    needle: []const u8,
) error{TestUnexpectedResult}!void {
    if (std.mem.find(u8, haystack, needle) != null) return;
    std.debug.print("expected text to contain {s}\nactual: {s}\n", .{ needle, haystack });
    return error.TestUnexpectedResult;
}

fn reference_bg_start(fixture: *Fixture, args: []const u8, timed: bool) ![]const u8 {
    const result = fixture.bash_as(args, .direct);
    const arena = fixture.arena_state.allocator();
    try testing.expect(!result.failed);
    try expect_reference_contains(result.text, "started background job");
    try testing.expectEqualStrings("running", try background_detail(arena, result, "state"));
    const id = try background_detail(arena, result, "job");
    for ([_][]const u8{ "}", ", wait=60}", ", kill=true}" }) |suffix| {
        const want = try arena.print("run{{job=\"{s}\"{s}", .{ id, suffix });
        try expect_reference_contains(result.text, want);
    }
    try testing.expect(std.mem.find(u8, result.text, "%!(") == null);
    try expect_reference_contains(result.text, if (timed)
        "Its timeout is 0.3 s; wait does not extend it."
    else
        "It has no timeout.");
    return id;
}

fn reference_bg_read(
    fixture: *Fixture,
    id: []const u8,
    options: []const u8,
) !catalog.Result {
    const arena = fixture.arena_state.allocator();
    const args = try arena.print("{{\"job\":\"{s}\"{s}}}", .{ id, options });
    return fixture.bash_as(args, .direct);
}

fn reference_bg_pids(arena: std.mem.Allocator, path: []const u8) ![2]i32 {
    const io = testing.io;
    const polls_max = 250;
    for (0..polls_max) |_| {
        const data = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64)) catch |err|
            switch (err) {
                error.FileNotFound => "",
                else => return err,
            };
        var lines = std.mem.tokenizeScalar(u8, data, '\n');
        const first = lines.next();
        const second = lines.next();
        if (first != null and second != null and std.mem.endsWith(u8, data, "\n")) {
            try testing.expect(lines.next() == null);
            return .{
                try std.fmt.parseInt(i32, first.?, 10),
                try std.fmt.parseInt(i32, second.?, 10),
            };
        }
        try io.sleep(.fromMilliseconds(20), .awake);
    }
    return error.TestUnexpectedResult;
}

// reference: src/harness/bg_test.odin:16
test "harness reference bash: background jobs wait, isolate, stop and end" {
    // skip: requires POSIX (not supported on Windows).
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    var session_ended = false;
    defer if (session_ended) {
        fixture.arena_state.deinit();
        fixture.tmp.cleanup();
    } else fixture.deinit();
    var other: Fixture = undefined;
    try other.init_at_root("/bin/bash", &.{null}, "", fixture.root);
    defer other.deinit();
    const arena = fixture.arena_state.allocator();
    const io = testing.io;
    const shells = fixture.harness.shells() orelse return error.TestUnexpectedResult;
    const start = Io.Timestamp.now(io, .awake);
    const job = try reference_bg_start(&fixture,
        \\{"command":"echo one; sleep 0.3; echo two; exit 3","background":true}
    , false);
    try testing.expect(start.untilNow(io, .awake).toMilliseconds() < 2000);
    const waited = try reference_bg_read(&fixture, job, ",\"wait\":10");
    try testing.expect(waited.failed);
    try expect_reference_contains(waited.text, "one\ntwo\n[job ");
    try expect_reference_contains(waited.text, "exit 3");
    try testing.expectEqualStrings("ended", try background_detail(arena, waited, "state"));
    try testing.expectEqualStrings("one\ntwo", try background_detail(arena, waited, "tail"));
    const unknown = try reference_bg_read(&other, job, "");
    try testing.expect(unknown.failed);
    try expect_reference_contains(unknown.text, "no background job");
    try expect_reference_contains(unknown.text, "jobs: none");

    const path = try std.fs.path.join(arena, &.{ fixture.root, "pids" });
    const command = try arena.print("sleep 600 & echo $! >> {s}; echo $$ >> {s}; wait", .{
        path, path,
    });
    const args = try std.json.Stringify.valueAlloc(arena, .{
        .command = command,
        .background = true,
    }, .{});
    const stopped = try reference_bg_start(&fixture, args, false);
    const pids = try reference_bg_pids(arena, path);
    const running = try reference_bg_read(&fixture, stopped, "");
    try testing.expect(!running.failed);
    try testing.expectEqualStrings("running", try background_detail(arena, running, "state"));
    var numbers: [StatusProcs.SLOTS_MAX]u32 = undefined;
    for (shells.running_job_numbers(&numbers)) |number| {
        const owned = shells.find_job(number) orelse return error.TestUnexpectedResult;
        if (owned != .slot) return error.TestUnexpectedResult;
        shells.cancel(owned.slot, .interrupt);
    }
    const cancelled = try reference_bg_read(&fixture, stopped, ",\"wait\":5");
    try testing.expect(cancelled.failed);
    try testing.expectEqualStrings("cancelled", try background_detail(arena, cancelled, "state"));
    try expect_reference_contains(cancelled.text, "cancelled");
    for (pids) |pid| try expect_reference_pid_ended(pid);

    const killed = try reference_bg_start(&fixture,
        \\{"command":"sleep 600","background":true}
    , false);
    const killed_end = try reference_bg_read(&fixture, killed, ",\"kill\":true");
    try testing.expect(killed_end.failed);
    try testing.expectEqualStrings("cancelled", try background_detail(arena, killed_end, "state"));
    const late = try reference_bg_start(&fixture,
        \\{"command":"sleep 600","background":true,"timeout":0.3}
    , true);
    const timed = try reference_bg_read(&fixture, late, ",\"wait\":10");
    try testing.expect(timed.failed);
    try testing.expectEqualStrings("timeout", try background_detail(arena, timed, "state"));
    try expect_reference_contains(timed.text, "timed out after 0.3 s");

    try Io.Dir.cwd().deleteFile(io, path);
    _ = try reference_bg_start(&fixture, args, false);
    const last_pids = try reference_bg_pids(arena, path);
    var all: [StatusProcs.JOB_NUMBERS_MAX]u32 = undefined;
    try testing.expectEqual(5, shells.job_numbers(&all).len);
    fixture.harness.deinit();
    session_ended = true;
    for (last_pids) |pid| try expect_reference_pid_ended(pid);
}

/// The killed `sleep` is an orphan: it waits as a zombie until init reaps it, and kill(pid, 0)
/// still answers for a zombie. A zombie has ended, so the check reads the process state.
fn expect_reference_pid_ended(pid: i32) !void {
    try testing.expect(lifeline.identify(testing.io, pid) == null);
}

fn reference_fresh_command(fixture: *Fixture, command: []const u8) !@import("procs.zig").Finished {
    const shells = fixture.harness.shells() orelse return error.TestUnexpectedResult;
    const normal_ns = 60 * std.time.ns_per_s;
    const id = try shells.submit(.{ .command = command, .plain = true, .timeout_ns = normal_ns });
    try testing.expect(shells.wait(id, &fixture.no_stop, normal_ns, true));
    return shells.take(id, fixture.arena_state.allocator());
}

// reference: src/harness/harness_test.odin:362
test "harness reference: bash commands use the warm shell" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.writeFile(testing.io, .{
        .sub_path = "root/README.md",
        .data = "one\ntwo\nthree\n",
    });
    _ = try reference_fresh_command(&fixture, "git init -q");
    _ = try reference_fresh_command(&fixture, "git add README.md");
    const commit = "git -c user.name=Test -c user.email=test@example.com " ++
        "-c commit.gpgsign=false commit -qm fixture";
    const committed = try reference_fresh_command(&fixture, commit);
    try testing.expect(committed.end.success());
    const arena = fixture.arena_state.allocator();
    const commands = [_][]const u8{
        "cat README.md", "pwd",   "git log -1", "head -n 2 README.md", "tail -n 1 README.md",
        "ls",            "false",
    };
    for (commands) |command| {
        const expected = try reference_fresh_command(&fixture, command);
        const args = try std.json.Stringify.valueAlloc(arena, .{ .command = command }, .{});
        const result = fixture.bash_as(args, .direct);
        errdefer std.debug.print("command {s}: text {s}; details {s}\n", .{
            command, result.text, result.details_json,
        });
        try testing.expect(std.mem.find(u8, result.details_json, "\"warm\":true") != null);
        try testing.expect(std.mem.find(u8, result.details_json, "\"native\":") == null);
        try testing.expect(std.mem.find(u8, result.details_json, "\"direct\":") == null);
        const output = if (expected.output.len == 0) "(no output)\n" else expected.output;
        const prefix = try arena.print("{s}[exit {d} · ", .{ output, expected.end.exited });
        try testing.expectEqual(@import("procs.zig").Stop.none, expected.stop);
        try testing.expect(std.mem.startsWith(u8, result.text, prefix));
    }
}

fn write_fake_zig(fixture: *Fixture, script_body: []const u8) !void {
    const io = testing.io;
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "root/zig", .data = script_body });
    const f = try fixture.tmp.dir.openFile(io, "root/zig", .{});
    defer f.close(io);
    try f.setPermissions(io, .fromMode(0o755));
}

fn parse_log_path(text: []const u8) ?[]const u8 {
    const marker = "; log ";
    const start = (std.mem.find(u8, text, marker) orelse return null) + marker.len;
    const rest = text[start..];
    const end = std.mem.find(u8, rest, " (") orelse return null;
    return rest[0..end];
}

test "bash: a failed build puts the first error lines and their notes before the tail" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    fixture.harness.prompt_variant = .shell_result;

    try write_fake_zig(
        &fixture,
        "#!/bin/sh\n" ++
            "cat <<'EOF' >&2\n" ++
            "ui/ymui/kit/menu.zig:412:17: error: expected type 'u32', found 'usize'\n" ++
            "    const x: u32 = len;\n" ++
            "                   ^~~\n" ++
            "ui/ymui/kit/menu.zig:412:17: note: unsigned 64-bit int cannot represent " ++
            "all possible unsigned 32-bit values\n" ++
            "ui/ymui/kit/menu.zig:455:9: error: unused local constant\n" ++
            "FAIL kit: Menu type-ahead\n" ++
            "Build Summary: 0/2 steps succeeded; 1 failed\n" ++
            "tail-summary-noise-line\n" ++
            "EOF\n" ++
            "exit 1\n",
    );
    const res = fixture.bash(
        \\{"command":"PATH=\"$PWD:$PATH\" zig build test"}
    );
    errdefer std.debug.print("got:\n{s}\n", .{res.text});
    try testing.expect(res.failed);
    try testing.expect(std.mem.startsWith(u8, res.text, "exit 1, "));
    try testing.expect(std.mem.find(u8, res.text, "; 2 errors, 1 test failed; log ") != null);
    const expected_body =
        "ui/ymui/kit/menu.zig:412:17: error: expected type 'u32', found 'usize'\n" ++
        "  note: unsigned 64-bit int cannot represent all possible unsigned 32-bit values\n" ++
        "ui/ymui/kit/menu.zig:455:9: error: unused local constant\n" ++
        "FAIL kit: Menu type-ahead\n";
    try testing.expect(std.mem.endsWith(u8, res.text, expected_body));
    try testing.expect(std.mem.find(u8, res.text, "tail-summary-noise-line") == null);
    try testing.expect(std.mem.find(u8, res.text, "Build Summary:") == null);

    // Finished background job also starts with the failure block.
    const started = fixture.bash(
        \\{"command":"PATH=\"$PWD:$PATH\" zig build test","background":true}
    );
    try testing.expect(!started.failed);
    const sd = try std.json.parseFromSlice(
        std.json.Value,
        testing.allocator,
        started.details_json,
        .{},
    );
    defer sd.deinit();
    const job_id = sd.value.object.get("job").?.string;
    const wait_args = try fixture.arena_state.allocator().print(
        "{{\"job\":\"{s}\",\"wait\":10}}",
        .{job_id},
    );
    const ended = fixture.bash(wait_args);
    errdefer std.debug.print("job got:\n{s}\n", .{ended.text});
    try testing.expect(std.mem.startsWith(u8, ended.text, "exit 1, "));
    try testing.expect(std.mem.find(u8, ended.text, "; 2 errors, 1 test failed; log ") != null);
    try testing.expect(std.mem.endsWith(u8, ended.text, expected_body));
    try testing.expect(std.mem.find(u8, ended.text, "tail-summary-noise-line") == null);
}

test "bash: a failed build keeps the whole output and names the log" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    fixture.harness.prompt_variant = .shell_result;

    try write_fake_zig(
        &fixture,
        "#!/bin/sh\n" ++
            "echo 'small-stdout-header'\n" ++
            "echo 'src/a.zig:10:5: error: undeclared identifier' >&2\n" ++
            "echo 'src/a.zig:10:5: note: declared nowhere' >&2\n" ++
            "echo 'Build Summary: 0/1 steps succeeded; 1 failed' >&2\n" ++
            "exit 1\n",
    );
    const res = fixture.bash(
        \\{"command":"PATH=\"$PWD:$PATH\" zig build check"}
    );
    errdefer std.debug.print("got:\n{s}\n", .{res.text});
    try testing.expect(res.failed);
    const log_path = parse_log_path(res.text) orelse return error.MissingLogPath;
    try testing.expect(log_path.len > 0);
    const details = try std.json.parseFromSlice(
        std.json.Value,
        testing.allocator,
        res.details_json,
        .{},
    );
    defer details.deinit();
    try testing.expectEqualStrings(log_path, details.value.object.get("spill").?.string);

    const saved = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        log_path,
        fixture.arena_state.allocator(),
        .limited(64 * 1024),
    );
    try testing.expect(std.mem.find(u8, saved, "small-stdout-header") != null);
    try testing.expect(
        std.mem.find(u8, saved, "src/a.zig:10:5: error: undeclared identifier") != null,
    );
    try testing.expect(
        std.mem.find(u8, saved, "Build Summary: 0/1 steps succeeded; 1 failed") != null,
    );
}

test "bash: a passed command is unchanged" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    fixture.harness.prompt_variant = .reference;
    const ref_res = fixture.bash(
        \\{"command":"printf 'hello\\nworld\\n'"}
    );
    fixture.harness.prompt_variant = .shell_result;
    const sr_res = fixture.bash(
        \\{"command":"printf 'hello\\nworld\\n'"}
    );
    try testing.expect(!ref_res.failed);
    try testing.expect(!sr_res.failed);
    try testing.expectEqualStrings(ref_res.text, sr_res.text);
    try testing.expect(std.mem.find(u8, sr_res.text, "; log ") == null);
    try testing.expect(std.mem.find(u8, sr_res.text, "[filtered output:") == null);
}

test "bash: a build piped to grep gets the filtered line" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    fixture.harness.prompt_variant = .shell_result;

    try write_fake_zig(
        &fixture,
        "#!/bin/sh\n" ++
            "echo 'src/a.zig:10:5: error: boom' >&2\n" ++
            "echo 'other-line' >&2\n" ++
            "exit 1\n",
    );
    const want_note = "[filtered output: run the build without the pipe; " ++
        "a failure shows its first errors and keeps the log]";

    const piped_grep = fixture.bash(
        \\{"command":"PATH=\"$PWD:$PATH\" zig build check 2>&1 | grep error"}
    );
    errdefer std.debug.print("grep got:\n{s}\n", .{piped_grep.text});
    try testing.expect(std.mem.find(u8, piped_grep.text, "src/a.zig:10:5: error: boom") != null);
    try testing.expect(std.mem.find(u8, piped_grep.text, want_note) != null);

    const piped_tail = fixture.bash(
        \\{"command":"PATH=\"$PWD:$PATH\" zig build check 2>&1 | tail -n 1"}
    );
    try testing.expect(std.mem.find(u8, piped_tail.text, "other-line") != null);
    try testing.expect(std.mem.find(u8, piped_tail.text, want_note) != null);

    const piped_head = fixture.bash(
        \\{"command":"PATH=\"$PWD:$PATH\" zig build check 2>&1 | head -n 1"}
    );
    try testing.expect(std.mem.find(u8, piped_head.text, "src/a.zig:10:5: error: boom") != null);
    try testing.expect(std.mem.find(u8, piped_head.text, want_note) != null);

    // Non-heavy commands piped to grep do not get the filtered line.
    const non_heavy = fixture.bash(
        \\{"command":"printf 'alpha\\nbeta\\n' | grep alpha"}
    );
    try testing.expect(std.mem.find(u8, non_heavy.text, want_note) == null);

    // Under reference, a piped build does not get the filtered line.
    fixture.harness.prompt_variant = .reference;
    const ref_piped = fixture.bash(
        \\{"command":"PATH=\"$PWD:$PATH\" zig build check 2>&1 | grep error"}
    );
    try testing.expect(std.mem.find(u8, ref_piped.text, want_note) == null);
}

test "bash: the variant reference gives the old text" {
    try skip_windows();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try write_fake_zig(
        &fixture,
        "#!/bin/sh\n" ++
            "cat <<'EOF' >&2\n" ++
            "src/a.zig:10:5: error: expected 'u32'\n" ++
            "src/a.zig:10:5: note: found 'usize'\n" ++
            "Build Summary: 0/1 steps succeeded; 1 failed\n" ++
            "EOF\n" ++
            "exit 1\n",
    );

    // Default variant is reference.
    try testing.expectEqual(.reference, fixture.harness.prompt_variant);
    const ref_res = fixture.bash(
        \\{"command":"PATH=\"$PWD:$PATH\" zig build check"}
    );
    errdefer std.debug.print("ref got:\n{s}\n", .{ref_res.text});
    try testing.expect(ref_res.failed);
    try testing.expect(!std.mem.startsWith(u8, ref_res.text, "exit 1, "));
    try testing.expect(std.mem.find(u8, ref_res.text, "[exit 1 · ") != null);
    try testing.expect(std.mem.find(u8, ref_res.text, "[errors: 2]") != null);
    try testing.expect(std.mem.find(u8, ref_res.text, "Build Summary:") != null);
    try testing.expect(std.mem.find(u8, ref_res.text, "; log ") == null);

    // Under shell_result, the same command uses the new failure block.
    fixture.harness.prompt_variant = .shell_result;
    const sr_res = fixture.bash(
        \\{"command":"PATH=\"$PWD:$PATH\" zig build check"}
    );
    try testing.expect(sr_res.failed);
    try testing.expect(std.mem.startsWith(u8, sr_res.text, "exit 1, "));
    try testing.expect(std.mem.find(u8, sr_res.text, "; 1 error; log ") != null);
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

const FifoGate = struct {
    fd: std.c.fd_t,

    fn create_in(
        arena: std.mem.Allocator,
        dir: []const u8,
        name: []const u8,
        nonblock: bool,
    ) !FifoGate {
        const joined = try std.fs.path.join(arena, &.{ dir, name });
        const path = try arena.allocSentinel(u8, joined.len, 0);
        @memcpy(path, joined);
        return create(path, nonblock);
    }

    fn create(path: [:0]const u8, nonblock: bool) !FifoGate {
        if (mkfifo(path.ptr, 0o600) != 0) return error.MkfifoFailed;
        var flags: std.c.O = .{ .ACCMODE = .RDWR };
        if (nonblock) flags.NONBLOCK = true;
        const fd = std.c.open(path.ptr, flags);
        if (fd < 0) return error.OpenFifoFailed;
        return .{ .fd = fd };
    }

    fn close(gate: *FifoGate) void {
        if (gate.fd >= 0) {
            _ = std.c.close(gate.fd);
            gate.fd = -1;
        }
    }

    fn signal(gate: *const FifoGate) void {
        if (gate.fd < 0) return;
        const msg = "go\n";
        _ = std.c.write(gate.fd, msg.ptr, msg.len);
    }

    fn wait_ready(gate: *const FifoGate) !void {
        var byte: [1]u8 = undefined;
        while (true) {
            const n = std.c.read(gate.fd, &byte, 1);
            if (n > 0) return;
            if (n < 0 and std.c.errno(n) == .INTR) continue;
            return error.ReadFifoFailed;
        }
    }

    fn poll_ready(gate: *const FifoGate) bool {
        var byte: [1]u8 = undefined;
        const n = std.c.read(gate.fd, &byte, 1);
        return n > 0;
    }
};

/// Thread-safe virtual clock driven by `Procs.wait_status` checks: zero real sleeps or test polls.
const StepClock = struct {
    const Step = struct {
        at_ns: u64,
        signal_gate: ?*const FifoGate = null,
    };

    now_ns: std.atomic.Value(u64) = .init(0),
    armed: std.atomic.Value(bool) = .init(false),
    wait_thread: std.Thread.Id = 0,
    deadline_read: bool = false,
    ready_gate: ?*const FifoGate = null,
    ready_seen: bool = false,
    ready_settled: bool = false,
    steps: []const Step = &.{},
    step_index: usize = 0,

    fn clock(self: *StepClock) Clock {
        return .{ .context = self, .vtable = &vtable };
    }

    fn set_s(self: *StepClock, seconds: u64) void {
        self.now_ns.store(seconds * std.time.ns_per_s, .release);
    }

    fn arm(self: *StepClock, ready_gate: ?*const FifoGate, steps: []const Step) void {
        self.wait_thread = std.Thread.getCurrentId();
        self.deadline_read = false;
        self.ready_gate = ready_gate;
        self.ready_seen = ready_gate == null;
        self.ready_settled = ready_gate == null;
        self.steps = steps;
        self.step_index = 0;
        self.armed.store(true, .release);
    }

    fn disarm(self: *StepClock) void {
        self.armed.store(false, .release);
    }

    const vtable: Clock.VTable = .{
        .monotonic_ns = read_monotonic_ns,
        .wall_ms = read_wall_ms,
    };

    fn read_monotonic_ns(context: *anyopaque) u64 {
        const self: *StepClock = @ptrCast(@alignCast(context));
        if (self.armed.load(.acquire) and std.Thread.getCurrentId() == self.wait_thread) {
            if (!self.deadline_read) {
                self.deadline_read = true;
                return self.now_ns.load(.acquire);
            }
            if (!self.ready_seen) {
                if (self.ready_gate) |gate| {
                    if (gate.poll_ready()) self.ready_seen = true;
                }
                return self.now_ns.load(.acquire);
            }
            if (!self.ready_settled) {
                // One Procs poll tick after ready lets the loop thread drain output into the slot.
                self.ready_settled = true;
                return self.now_ns.load(.acquire);
            }
            if (self.step_index < self.steps.len) {
                const step = self.steps[self.step_index];
                self.step_index += 1;
                self.now_ns.store(step.at_ns, .release);
                if (step.signal_gate) |gate| gate.signal();
                return step.at_ns;
            }
        }
        return self.now_ns.load(.acquire);
    }

    fn read_wall_ms(context: *anyopaque) i64 {
        const self: *StepClock = @ptrCast(@alignCast(context));
        return @intCast(@divFloor(self.now_ns.load(.acquire), std.time.ns_per_ms));
    }
};

test "bash job: one wait of 270 s gets the end of a 200 s job" {
    try skip_windows();
    var step_clock: StepClock = .{};
    var fixture: Fixture = undefined;
    try fixture.init_with_clock(step_clock.clock());
    defer fixture.deinit();
    fixture.harness.prompt_variant = .shell_result;
    const arena = fixture.arena_state.allocator();

    var ready = try FifoGate.create_in(arena, fixture.root, "ready", false);
    defer ready.close();
    var go = try FifoGate.create_in(arena, fixture.root, "go", false);
    defer go.close();
    defer go.signal();

    const start_args = try std.json.Stringify.valueAlloc(arena, .{
        .command = "printf 'started\\n'; printf 'r' > ready; read _ < go; printf 'finished\\n'",
        .background = true,
    }, .{});
    const started = fixture.bash(start_args);
    try testing.expect(!started.failed);
    const job_id = try background_detail(arena, started, "job");
    try ready.wait_ready();

    // Advance past the old 120 s cap first (150 s), then finish at 200 s inside one 270 s wait.
    step_clock.arm(null, &.{
        .{ .at_ns = 150 * std.time.ns_per_s },
        .{ .at_ns = 200 * std.time.ns_per_s, .signal_gate = &go },
    });
    defer step_clock.disarm();
    const wait_args = try arena.print("{{\"job\":\"{s}\",\"wait\":270}}", .{job_id});
    const ended = fixture.bash(wait_args);
    errdefer std.debug.print("ended:\n{s}\ndetails:\n{s}\n", .{ ended.text, ended.details_json });
    try testing.expect(!ended.failed);
    try testing.expectEqualStrings("ended", try background_detail(arena, ended, "state"));
    try testing.expectEqualStrings("b1 exit 0, 200 s\nstarted\nfinished\n", ended.text);

    // Another session cannot read this session's job.
    var other: Fixture = undefined;
    try other.init_at_root("/bin/bash", &.{null}, "", fixture.root);
    defer other.deinit();
    other.harness.prompt_variant = .shell_result;
    const isolated = other.bash(wait_args);
    try testing.expect(isolated.failed);
    try testing.expect(std.mem.find(u8, isolated.text, "no background job") != null);
}

test "bash: a foreground command past the default limit goes on as a job" {
    try skip_windows();
    var step_clock: StepClock = .{};
    var fixture: Fixture = undefined;
    try fixture.init_with_clock(step_clock.clock());
    defer fixture.deinit();
    fixture.harness.prompt_variant = .shell_result;
    const arena = fixture.arena_state.allocator();

    var ready = try FifoGate.create_in(arena, fixture.root, "ready", true);
    defer ready.close();
    var go = try FifoGate.create_in(arena, fixture.root, "go", false);
    defer go.close();
    defer go.signal();

    step_clock.arm(&ready, &.{
        .{ .at_ns = 45 * std.time.ns_per_s },
    });
    const fg = fixture.bash(
        \\{"command":"printf 'step 1\\nstep 2\\n[112/340] kit: Menu scroll\\n' >&2; printf 'r' > ready; read _ < go; printf 'all done\\n'"}
    );
    step_clock.disarm();
    errdefer std.debug.print("fg:\n{s}\ndetails:\n{s}\n", .{ fg.text, fg.details_json });
    try testing.expect(!fg.failed);
    try testing.expectEqualStrings(
        "running after 45 s: job b1, 3 lines, last: [112/340] kit: Menu scroll\n",
        fg.text,
    );
    try testing.expectEqualStrings("b1", try background_detail(arena, fg, "job"));
    try testing.expectEqualStrings("running", try background_detail(arena, fg, "state"));

    // The promoted job counts in Procs.JOB_NUMBERS_MAX and finishes on a wait.
    const shells = fixture.harness.shells() orelse return error.TestUnexpectedResult;
    var numbers: [@import("procs.zig").JOB_NUMBERS_MAX]u32 = undefined;
    try testing.expectEqualSlices(u32, &.{1}, shells.job_numbers(&numbers));

    step_clock.arm(null, &.{
        .{ .at_ns = 180 * std.time.ns_per_s, .signal_gate = &go },
    });
    defer step_clock.disarm();
    const ended = fixture.bash(
        \\{"job":"b1","wait":270}
    );
    errdefer std.debug.print("ended:\n{s}\n", .{ended.text});
    try testing.expect(!ended.failed);
    try testing.expectEqualStrings("ended", try background_detail(arena, ended, "state"));
    try testing.expect(std.mem.startsWith(u8, ended.text, "b1 exit 0, 180 s\n"));
    try testing.expect(std.mem.find(u8, ended.text, "all done") != null);

    // Under reference, a foreground command past the default limit also promotes to a job.
    fixture.harness.prompt_variant = .reference;
    var ready2 = try FifoGate.create_in(arena, fixture.root, "ready2", true);
    defer ready2.close();
    var go2 = try FifoGate.create_in(arena, fixture.root, "go2", false);
    defer go2.close();
    defer go2.signal();

    step_clock.set_s(0);
    step_clock.arm(&ready2, &.{
        .{ .at_ns = 45 * std.time.ns_per_s },
    });
    const ref_fg = fixture.bash(
        \\{"command":"printf 'r' > ready2; read _ < go2"}
    );
    step_clock.disarm();
    errdefer std.debug.print("ref_fg:\n{s}\n", .{ref_fg.text});
    try testing.expect(!ref_fg.failed);
    try testing.expectEqualStrings("running after 45 s: job b2, 0 lines\n", ref_fg.text);
    try testing.expectEqualStrings("b2", try background_detail(arena, ref_fg, "job"));
    try testing.expectEqualStrings("running", try background_detail(arena, ref_fg, "state"));
    go2.signal();
    const ref_ended = fixture.bash(
        \\{"job":"b2","wait":5}
    );
    try testing.expect(!ref_ended.failed);
}

test "bash: default-timeout foreground command promotes to a job under direct variant" {
    try skip_windows();
    var step_clock: StepClock = .{};
    var fixture: Fixture = undefined;
    try fixture.init_with_clock(step_clock.clock());
    defer fixture.deinit();
    fixture.harness.prompt_variant = .direct;
    const arena = fixture.arena_state.allocator();

    var ready = try FifoGate.create_in(arena, fixture.root, "ready", true);
    defer ready.close();
    var go = try FifoGate.create_in(arena, fixture.root, "go", false);
    defer go.close();
    defer go.signal();

    step_clock.arm(&ready, &.{
        .{ .at_ns = 45 * std.time.ns_per_s },
    });
    const fg = fixture.bash(
        "{\"command\":\"printf 'step 1\\n[5/10] compiling\\n'; " ++
            "printf 'r' > ready; read _ < go; printf 'all done\\n'\"}",
    );
    step_clock.disarm();
    errdefer std.debug.print("fg:\n{s}\ndetails:\n{s}\n", .{ fg.text, fg.details_json });
    try testing.expect(!fg.failed);
    try testing.expectEqualStrings(
        "running after 45 s: job b1, 2 lines, last: [5/10] compiling\n",
        fg.text,
    );
    try testing.expectEqualStrings("b1", try background_detail(arena, fg, "job"));
    try testing.expectEqualStrings("running", try background_detail(arena, fg, "state"));

    step_clock.arm(null, &.{
        .{ .at_ns = 60 * std.time.ns_per_s, .signal_gate = &go },
    });
    defer step_clock.disarm();
    const ended = fixture.bash(
        \\{"job":"b1","wait":60}
    );
    errdefer std.debug.print("ended:\n{s}\n", .{ended.text});
    try testing.expect(!ended.failed);
    try testing.expectEqualStrings("ended", try background_detail(arena, ended, "state"));
    try testing.expect(std.mem.find(u8, ended.text, "all done") != null);

    // Explicit timeout=N still hard-kills under direct variant.
    var ready2 = try FifoGate.create_in(arena, fixture.root, "ready2", true);
    defer ready2.close();
    var go2 = try FifoGate.create_in(arena, fixture.root, "go2", false);
    defer go2.close();
    defer go2.signal();

    step_clock.set_s(0);
    step_clock.arm(&ready2, &.{
        .{ .at_ns = 10 * std.time.ns_per_s },
    });
    const timed = fixture.bash(
        \\{"command":"printf 'r' > ready2; read _ < go2","timeout":10}
    );
    step_clock.disarm();
    errdefer std.debug.print("timed:\n{s}\n", .{timed.text});
    try testing.expect(timed.failed);
    try testing.expect(std.mem.find(u8, timed.text, "timed out after 10 s") != null);
    try testing.expect(std.mem.find(u8, timed.text, "running after ") == null);
}
test "bash: timeout=N still ends the command" {
    try skip_windows();
    var step_clock: StepClock = .{};
    var fixture: Fixture = undefined;
    try fixture.init_with_clock(step_clock.clock());
    defer fixture.deinit();
    fixture.harness.prompt_variant = .shell_result;
    const arena = fixture.arena_state.allocator();

    var ready = try FifoGate.create_in(arena, fixture.root, "ready", true);
    defer ready.close();
    var go = try FifoGate.create_in(arena, fixture.root, "go", false);
    defer go.close();
    defer go.signal();

    step_clock.arm(&ready, &.{
        .{ .at_ns = 10 * std.time.ns_per_s },
    });
    const res = fixture.bash(
        \\{"command":"printf 'r' > ready; read _ < go","timeout":10}
    );
    step_clock.disarm();
    errdefer std.debug.print("timeout res:\n{s}\ndetails:\n{s}\n", .{ res.text, res.details_json });
    try testing.expect(res.failed);
    try testing.expect(std.mem.find(u8, res.text, "timed out after 10 s") != null);
    try testing.expect(std.mem.find(u8, res.text, "running after ") == null);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, res.details_json, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("timeout", parsed.value.object.get("killed").?.string);
    try testing.expect(parsed.value.object.get("job") == null);
    const shells = fixture.harness.shells() orelse return error.TestUnexpectedResult;
    var numbers: [@import("procs.zig").JOB_NUMBERS_MAX]u32 = undefined;
    try testing.expectEqual(@as(usize, 0), shells.job_numbers(&numbers).len);
}

test "bash job: a read of a running job is one line" {
    try skip_windows();
    var step_clock: StepClock = .{};
    var fixture: Fixture = undefined;
    try fixture.init_with_clock(step_clock.clock());
    defer fixture.deinit();
    fixture.harness.prompt_variant = .shell_result;
    const arena = fixture.arena_state.allocator();

    var ready = try FifoGate.create_in(arena, fixture.root, "ready", true);
    defer ready.close();
    var go = try FifoGate.create_in(arena, fixture.root, "go", false);
    defer go.close();
    defer go.signal();

    const started = fixture.bash(
        \\{"command":"printf 'line 1\\nline 2\\n[301/340] kit: TextField caret\\n'; printf 'r' > ready; read _ < go","background":true}
    );
    try testing.expect(!started.failed);

    // A wait past WAIT_S_MAX (300 > 270) that ends while running still produces strictly one line.
    step_clock.arm(&ready, &.{
        .{ .at_ns = 271 * std.time.ns_per_s },
    });
    const running = fixture.bash(
        \\{"job":"b1","wait":300}
    );
    step_clock.disarm();
    errdefer std.debug.print("running:\n{s}\ndetails:\n{s}\n", .{ running.text, running.details_json });
    try testing.expect(!running.failed);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, running.text, "\n"));
    try testing.expectEqualStrings(
        "b1 running 271 s, 3 lines, last: [301/340] kit: TextField caret\n",
        running.text,
    );
    try testing.expect(std.mem.find(u8, running.text, "line 1") == null);
    try testing.expect(std.mem.find(u8, running.text, "at most") == null);
    try testing.expectEqualStrings("running", try background_detail(arena, running, "state"));

    // Under reference, reading a running job keeps the tail, facts line, and cap notice (with 270 s).
    fixture.harness.prompt_variant = .reference;
    step_clock.set_s(0);
    step_clock.arm(null, &.{
        .{ .at_ns = 271 * std.time.ns_per_s },
    });
    const ref_running = fixture.bash(
        \\{"job":"b1","wait":300}
    );
    step_clock.disarm();
    errdefer std.debug.print("ref_running:\n{s}\n", .{ref_running.text});
    try testing.expect(!ref_running.failed);
    try testing.expect(std.mem.find(u8, ref_running.text, "line 1\nline 2\n") != null);
    try testing.expect(std.mem.find(u8, ref_running.text, "[job b1 · running · ") != null);
    try testing.expect(std.mem.find(
        u8,
        ref_running.text,
        "[a call waits at most 270 s: call run{job=\"b1\", wait=N} again]\n",
    ) != null);

    // End the job cleanly.
    go.signal();
    _ = fixture.bash(
        \\{"job":"b1","wait":5}
    );
}
