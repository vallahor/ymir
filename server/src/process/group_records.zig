//! A runner's command groups can outlive the runner. Only its host selects the records folder.
const std = @import("std");
const builtin = @import("builtin");
const life = @import("../platform/lifeline.zig");
const Io = std.Io;
const supported = builtin.os.tag == .linux or builtin.os.tag == .macos;
pub const ENV = "YMIR_PROC_RECORDS";
const Kind = enum { g, s };
const MEMBERS_MAX = 512;
const PIDS_MAX = 8192;
const RECORDS_MAX = 4096;
const NAME_MAX = 80;

pub const Record = struct {
    owner: life.Ident,
    leader: life.Ident,
    kind: Kind,

    fn name(r: Record, buf: *[NAME_MAX]u8) []const u8 {
        return std.mem.print(buf, "o{d}.{d}-{t}{d}.{d}", .{
            r.owner.pid, r.owner.start, r.kind, r.leader.pid, r.leader.start,
        }) catch unreachable;
    }

    pub fn remove(r: Record, io: Io, dir: []const u8) void {
        var folder = open(io, dir, false) orelse return;
        defer folder.close(io);
        var buf: [NAME_MAX]u8 = undefined;
        unlink(io, folder, r.name(&buf));
    }
};

fn ident(bytes: []const u8) ?life.Ident {
    const pid, const time = std.mem.cutScalar(u8, bytes, '.') orelse return null;
    const p = std.fmt.parseInt(i32, pid, 10) catch return null;
    const s = std.fmt.parseInt(u64, time, 10) catch return null;
    if (p <= 1 or s == 0) return null;
    return .{ .pid = p, .start = s };
}

fn parse(bytes: []const u8) ?Record {
    if (bytes.len < 2 or bytes[0] != 'o') return null;
    const owner, const group = std.mem.cutScalar(u8, bytes[1..], '-') orelse return null;
    if (group.len < 2) return null;
    return .{
        .owner = ident(owner) orelse return null,
        .kind = std.meta.stringToEnum(Kind, group[0..1]) orelse return null,
        .leader = ident(group[1..]) orelse return null,
    };
}

fn open(io: Io, dir: []const u8, iterate: bool) ?Io.Dir {
    if (!supported or dir.len == 0) return null;
    const folder = Io.Dir.cwd().openDir(io, dir, .{
        .iterate = iterate,
        .follow_symlinks = false,
    }) catch return null;
    // Only this user can insert records. Check the same directory we use below.
    if (!trusted(folder)) {
        folder.close(io);
        return null;
    }
    return folder;
}

fn trusted(folder: Io.Dir) bool {
    const c = std.c;
    switch (builtin.os.tag) {
        .macos => {
            var stat: c.Stat = undefined;
            if (c.fstatat(folder.handle, ".", &stat, 0) != 0) return false;
            return stat.uid == c.getuid() and stat.mode & 0o022 == 0;
        },
        .linux => {
            var stat: std.os.linux.Statx = undefined;
            const mask: std.os.linux.STATX = .{ .MODE = true, .UID = true };
            if (c.statx(folder.handle, ".", 0, mask, &stat) != 0) return false;
            return stat.uid == c.getuid() and stat.mode & 0o022 == 0;
        },
        else => return false,
    }
}

fn unlink(io: Io, folder: Io.Dir, name: []const u8) void {
    folder.deleteFile(io, name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => std.log.warn("group record {s} not removed: {t}", .{ name, err }),
    };
}

pub fn register(io: Io, dir: []const u8, leader: i32) error{RecordUnavailable}!Record {
    return add(io, dir, leader, .g);
}

pub fn session(io: Io, dir: []const u8, leader: i32) error{RecordUnavailable}!Record {
    return add(io, dir, leader, .s);
}

fn add(io: Io, dir: []const u8, leader: i32, kind: Kind) error{RecordUnavailable}!Record {
    if (!supported) return error.RecordUnavailable;
    var folder = open(io, dir, false) orelse return error.RecordUnavailable;
    defer folder.close(io);
    const r: Record = .{
        .owner = life.self(io) orelse return error.RecordUnavailable,
        .leader = life.identify(io, leader) orelse return error.RecordUnavailable,
        .kind = kind,
    };
    if (r.owner.start == 0 or r.leader.start == 0 or leader <= 1) return error.RecordUnavailable;
    var buf: [NAME_MAX]u8 = undefined;
    const file = folder.createFile(io, r.name(&buf), .{
        .exclusive = true,
        .permissions = .fromMode(0o600),
    }) catch return error.RecordUnavailable;
    file.close(io);
    return r;
}

extern "c" fn proc_listallpids(*anyopaque, c_int) c_int;
extern "c" fn getpgid(i32) i32;
extern "c" fn getsid(i32) i32;

fn belongs(r: Record, pid: i32) ?bool {
    if (pid <= 1 or pid == std.c.getpid()) return false;
    const group = switch (r.kind) {
        .s => getsid(pid),
        .g => getpgid(pid),
    };
    if (group < 0) return if (std.posix.errno(-1) == .SRCH) false else null;
    return group == r.leader.pid;
}

/// Ignore a process only if it is outside this group or is known to have gone.
fn collect(io: Io, r: Record, pid: i32, out: []life.Ident, count: *usize) bool {
    if (!(belongs(r, pid) orelse return false)) return true;
    const id = life.identify(io, pid) orelse {
        return std.c.kill(pid, @fromBackingInt(0)) < 0 and std.posix.errno(-1) == .SRCH;
    };
    if (id.start < r.leader.start or count.* == out.len) return false;
    out[count.*] = id;
    count.* += 1;
    return true;
}

fn members(io: Io, r: Record, skip_leader: bool, out: []life.Ident) ?usize {
    var count: usize = 0;
    switch (builtin.os.tag) {
        .macos => {
            var pids: [PIDS_MAX]i32 = undefined;
            const got = proc_listallpids(&pids, @sizeOf(@TypeOf(pids)));
            if (got <= 0 or got >= pids.len) return null;
            for (pids[0..@intCast(got)]) |pid| {
                if (skip_leader and pid == r.leader.pid) continue;
                if (!collect(io, r, pid, out, &count)) return null;
            }
        },
        .linux => {
            var proc = Io.Dir.cwd().openDir(io, "/proc", .{ .iterate = true }) catch return null;
            defer proc.close(io);
            var it = proc.iterate();
            for (0..4 * PIDS_MAX) |_| {
                const item = (it.next(io) catch return null) orelse break;
                const pid = std.fmt.parseInt(i32, item.name, 10) catch continue;
                if (skip_leader and pid == r.leader.pid) continue;
                if (!collect(io, r, pid, out, &count)) return null;
            } else return null;
        },
        else => return null,
    }
    return count;
}

/// The caller still holds the unreaped leader. Save a member while the group number is pinned.
pub fn remember(io: Io, dir: []const u8, r: Record) void {
    var buf: [MEMBERS_MAX]life.Ident = undefined;
    const n = members(io, r, true, &buf) orelse return;
    if (n == 0) return;
    var oldest = buf[0];
    for (buf[1..n]) |id| if (id.start < oldest.start) {
        oldest = id;
    };
    var folder = open(io, dir, false) orelse return;
    defer folder.close(io);
    var name: [NAME_MAX]u8 = undefined;
    var file = folder.createFileAtomic(io, r.name(&name), .{
        .replace = true,
        .permissions = .fromMode(0o600),
    }) catch return;
    defer file.deinit(io);
    var data: [NAME_MAX]u8 = undefined;
    const line = std.mem.print(&data, "{d}.{d}\n", .{ oldest.pid, oldest.start }) catch unreachable;
    file.file.writeStreamingAll(io, line) catch return;
    file.replace(io) catch return;
}

fn recorded_member(io: Io, folder: Io.Dir, name: []const u8) ?life.Ident {
    const file = folder.openFile(io, name, .{ .follow_symlinks = false }) catch return null;
    defer file.close(io);
    var data: [NAME_MAX]u8 = undefined;
    const n = file.readPositionalAll(io, &data, 0) catch return null;
    if (n == 0 or n == data.len or data[n - 1] != '\n') return null;
    return ident(data[0 .. n - 1]);
}

fn same(a: life.Ident, b: life.Ident) bool {
    return a.pid == b.pid and a.start != 0 and a.start == b.start;
}

const Group = struct {
    const State = Io;

    fn current(io: Io, r: Record, id: life.Ident) bool {
        return life.alive(io, id) and (belongs(r, id.pid) orelse false);
    }

    fn send(_: Io, id: life.Ident, signal: std.c.SIG) void {
        _ = std.c.kill(id.pid, signal);
    }
};

fn accept_census(
    comptime Receiver: type,
    state: Receiver.State,
    r: Record,
    census: []const life.Ident,
    verified: []const life.Ident,
    signal: ?std.c.SIG,
) bool {
    // A verified member that spans this census pins the group number for the new set.
    for (census) |id| {
        const known = same(id, r.leader) or for (verified) |old| {
            if (same(id, old)) break true;
        } else false;
        if (known and Receiver.current(state, r, id)) break;
    } else return false;
    if (signal) |sig| for (census) |id| {
        if (Receiver.current(state, r, id)) Receiver.send(state, id, sig);
    };
    return true;
}

fn end(io: Io, r: Record, witness: ?life.Ident) bool {
    var buf: [MEMBERS_MAX]life.Ident = undefined;
    var verified: [MEMBERS_MAX]life.Ident = undefined;
    verified[0] = witness orelse r.leader;
    var verified_n: usize = 1;
    const start = Io.Timestamp.now(io, .awake);
    var kills: u8 = 0;
    for (0..105) |i| {
        const leader = life.identify(io, r.leader.pid);
        if (leader) |live| {
            if (!same(live, r.leader)) return true;
        } else if (std.c.kill(r.leader.pid, @fromBackingInt(0)) == 0 or
            std.posix.errno(-1) != .SRCH) return false;
        const n = members(io, r, false, &buf) orelse return false;
        if (n == 0) return true;
        const escalate = start.untilNow(io, .awake).toMilliseconds() >= 2000;
        if (kills == 3) return false;
        const signal: ?std.c.SIG = if (escalate) .KILL else if (i == 0) .TERM else null;
        if (!accept_census(Group, io, r, buf[0..n], verified[0..verified_n], signal)) return false;
        @memcpy(verified[0..n], buf[0..n]);
        verified_n = n;
        if (escalate) kills += 1;
        io.sleep(.fromMilliseconds(20), .awake) catch return false;
    }
    return false;
}

/// Reap only orphan groups. Unknown formats (including old PID-only records) are inert.
pub fn sweep(io: Io, dir: []const u8) void {
    if (!supported) return;
    var folder = open(io, dir, true) orelse return;
    defer folder.close(io);
    var it = folder.iterate();
    for (0..RECORDS_MAX) |_| {
        const entry = (it.next(io) catch return) orelse return;
        if (entry.kind != .file) continue;
        const r = parse(entry.name) orelse continue;
        if (life.identify(io, r.owner.pid)) |owner| {
            if (owner.start == r.owner.start) continue;
        } else {
            // A transient identity read failure is not evidence that the owner died.
            if (std.c.kill(r.owner.pid, @fromBackingInt(0)) == 0) continue;
            if (std.posix.errno(-1) != .SRCH) continue;
        }
        if (end(io, r, recorded_member(io, folder, entry.name))) unlink(io, folder, entry.name);
    }
}

test "group records: a live owner and a reused leader are not signalled" {
    // skip: POSIX process group records require macOS or Linux.
    if (!supported) return error.SkipZigTest;
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const dir = path[0..try tmp.dir.realPath(io, &path)];
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sleep", "30" },
        .pgid = 0,
        .environ_map = &env,
        .cwd = .{ .dir = tmp.dir },
    });
    defer child.kill(io);
    const active = try register(io, dir, child.id.?);
    var name: [NAME_MAX]u8 = undefined;
    sweep(io, dir);
    _ = try tmp.dir.statFile(io, active.name(&name), .{});
    try testing.expect(life.alive(io, active.leader));
    // Simulate a record whose owner and leader PIDs were both reused. A comparison
    // with a lower bound alone would admit the new (later) start and kill the sleeper.
    var stale = active;
    stale.owner.start += 1;
    stale.leader.start -= 1;
    const file = try tmp.dir.createFile(io, stale.name(&name), .{ .exclusive = true });
    file.close(io);
    sweep(io, dir);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, stale.name(&name), .{}));
    try testing.expect(life.alive(io, active.leader));
    active.remove(io, dir);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, active.name(&name), .{}));
}

test "group records: a leaderless number without a saved member is not proof" {
    // skip: macOS-only test.
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const dir = path[0..try tmp.dir.realPath(io, &path)];
    const script = "(for ((i=0;i<400;i++)); do test -f finish && exit; sleep .02; done) & " ++
        "echo $! >member; for ((i=0;i<400;i++)); do test -f exit && exit 0; sleep .02; done";
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/bash", "-c", script },
        .pgid = 0,
        .environ_map = &env,
        .cwd = .{ .dir = tmp.dir },
    });
    defer child.kill(io);
    const actual = try register(io, dir, child.id.?);
    defer actual.remove(io, dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "exit", .data = "" });
    try testing.expectEqual(0, (try child.wait(io)).exited);
    defer tmp.dir.writeFile(io, .{ .sub_path = "finish", .data = "" }) catch unreachable;
    var buf: [NAME_MAX]u8 = undefined;
    const line = try tmp.dir.readFile(io, "member", &buf);
    const member = try std.fmt.parseInt(i32, std.mem.trimEnd(u8, line, "\n"), 10);
    const live = life.identify(io, member) orelse return error.TestUnexpectedResult;
    var stale = actual;
    stale.owner.start += 1;
    stale.leader.start -= 1;
    const file = try tmp.dir.createFile(io, stale.name(&buf), .{ .exclusive = true });
    file.close(io);
    sweep(io, dir);
    try testing.expect(life.alive(io, live));
    _ = try tmp.dir.statFile(io, stale.name(&buf), .{});
}

// no reference test: proc_tree tests for reap_orphans and overlapping records.
test "group records: a stale first overlap does not shield a live sibling" {
    // skip: requires POSIX (not supported on Windows).
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const Trace = struct {
        const State = *@This();
        const first: life.Ident = .{ .pid = 21, .start = 10 };
        const second: life.Ident = .{ .pid = 22, .start = 11 };
        const other: life.Ident = .{ .pid = 23, .start = 12 };
        first_alive: bool = true,
        signals: [2]?std.c.SIG = @splat(null),
        other_signals: u32 = 0,

        fn current(trace: State, _: Record, id: life.Ident) bool {
            return (same(id, first) and trace.first_alive) or same(id, second);
        }

        fn send(trace: State, id: life.Ident, signal: std.c.SIG) void {
            if (same(id, second)) {
                const index: usize = if (trace.signals[0] == null) 0 else 1;
                trace.signals[index] = signal;
            } else if (same(id, other)) trace.other_signals += 1;
        }
    };
    const r = parse("o19.1-g20.2") orelse return error.MissingRecord;
    var trace: Trace = .{};
    const initial = [_]life.Ident{ Trace.first, Trace.second };
    try std.testing.expect(accept_census(Trace, &trace, r, &initial, initial[0..1], .TERM));
    // The first sibling exits after enumeration. The unrelated process has left the group.
    const later = initial ++ [_]life.Ident{Trace.other};
    trace.first_alive = false;
    try std.testing.expect(accept_census(Trace, &trace, r, &later, &initial, .KILL));
    try std.testing.expectEqual(std.c.SIG.TERM, trace.signals[0]);
    try std.testing.expectEqual(std.c.SIG.KILL, trace.signals[1]);
    try std.testing.expectEqual(0, trace.other_signals);
}

test "group records: reject missing starts, unsafe pids and old records" {
    for ([_][]const u8{ "o2.0-g3.1", "o2.1-s3.0", "o2.3-g1.5", "2-3", "o2.1-x3.1" }) |bad| {
        try std.testing.expect(parse(bad) == null);
    }
    const r = parse("o21.2-g34.5") orelse return error.MissingRecord;
    var buf: [NAME_MAX]u8 = undefined;
    try std.testing.expectEqualStrings("o21.2-g34.5", r.name(&buf));
}
