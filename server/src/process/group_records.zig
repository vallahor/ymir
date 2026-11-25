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

fn matches(io: Io, r: Record, pid: i32) ?life.Ident {
    if (pid <= 1 or pid == std.c.getpid()) return null;
    const id = life.identify(io, pid) orelse return null;
    if (id.start < r.leader.start) return null;
    const group = switch (r.kind) {
        .s => getsid(pid),
        .g => getpgid(pid),
    };
    return if (group == r.leader.pid) id else null;
}

fn members(io: Io, r: Record, out: *[MEMBERS_MAX]life.Ident) ?usize {
    if (life.identify(io, r.leader.pid)) |leader| {
        if (leader.start != r.leader.start) return 0;
    }
    var count: usize = 0;
    switch (builtin.os.tag) {
        .macos => {
            var pids: [PIDS_MAX]i32 = undefined;
            const got = proc_listallpids(&pids, @sizeOf(@TypeOf(pids)));
            if (got <= 0) return null;
            for (pids[0..@min(@as(usize, @intCast(got)), pids.len)]) |pid| {
                out[count] = matches(io, r, pid) orelse continue;
                count += 1;
                if (count == out.len) break;
            }
            if (count == 0 and got >= PIDS_MAX) return null;
        },
        .linux => {
            var proc = Io.Dir.cwd().openDir(io, "/proc", .{ .iterate = true }) catch return null;
            defer proc.close(io);
            var it = proc.iterate();
            for (0..4 * PIDS_MAX) |_| {
                const item = (it.next(io) catch return null) orelse break;
                const pid = std.fmt.parseInt(i32, item.name, 10) catch continue;
                out[count] = matches(io, r, pid) orelse continue;
                count += 1;
                if (count == out.len) break;
            } else if (count == 0) return null;
        },
        else => return null,
    }
    return count;
}

fn end(io: Io, r: Record) bool {
    // TERM once. Give members two seconds, then retry KILL three times and confirm exit.
    var buf: [MEMBERS_MAX]life.Ident = undefined;
    const start = Io.Timestamp.now(io, .awake);
    var kills: u8 = 0;
    for (0..105) |i| {
        const n = members(io, r, &buf) orelse return false;
        if (n == 0) return true;
        const escalate = start.untilNow(io, .awake).toMilliseconds() >= 2000;
        if (kills == 3) return false;
        if (i == 0 or escalate) {
            if (escalate) kills += 1;
            for (buf[0..n]) |id| {
                const now = matches(io, r, id.pid) orelse continue;
                if (now.start == id.start) _ = std.c.kill(id.pid, if (escalate) .KILL else .TERM);
            }
        }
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
        if (end(io, r)) unlink(io, folder, entry.name);
    }
}

test "group records: a live owner and a reused leader are not signalled" {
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

test "group records: reject missing starts, unsafe pids and old records" {
    for ([_][]const u8{ "o2.0-g3.1", "o2.1-s3.0", "o2.3-g1.5", "2-3", "o2.1-x3.1" }) |bad| {
        try std.testing.expect(parse(bad) == null);
    }
    const r = parse("o21.2-g34.5") orelse return error.MissingRecord;
    var buf: [NAME_MAX]u8 = undefined;
    try std.testing.expectEqualStrings("o21.2-g34.5", r.name(&buf));
}
