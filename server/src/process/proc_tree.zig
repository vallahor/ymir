//! The process tree, read in this process with no tool spawned (a spawn fails under load or at
//! the process limit): which process still holds a pooled shell's output, and the kill of a
//! shell's descendants by their parent links.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

/// The processes one list reads at most.
const PIDS_MAX: u32 = 8192;
/// The descriptors of one process looked at, at most.
const FDS_MAX: u32 = 512;
/// The tree levels a kill follows at most.
const DEPTH_MAX: u32 = 64;
/// Linux: the pids looked at one by one at most; past it the whole of `/proc` is read.
const SPAN_MAX: i32 = 4096;
/// Linux: the entries of `/proc` read at most.
const PROC_ENTRIES_MAX: u32 = 1 << 20;

/// The ends that the shell writes its output to, as this process sees them.
pub const Output = struct {
    /// This process's read end of the shell's stderr pipe; -1: none.
    pipe_read: std.c.fd_t,
    /// The identity of the shell's end of its stdout socket (`socket_id`); 0: none.
    socket: u64,
};

extern "c" fn proc_listallpids(buffer: ?*anyopaque, size: c_int) c_int;
extern "c" fn proc_pidinfo(
    pid: c_int,
    flavor: c_int,
    arg: u64,
    buffer: ?*anyopaque,
    size: c_int,
) c_int;
extern "c" fn proc_pidfdinfo(
    pid: c_int,
    fd: c_int,
    flavor: c_int,
    buffer: ?*anyopaque,
    size: c_int,
) c_int;

const PROC_PIDLISTFDS = 1;
const PROC_PIDTBSDINFO = 3;
const PROC_PIDTASKINFO = 4;
const PROC_PIDFDSOCKETINFO = 3;
const PROC_PIDFDPIPEINFO = 6;
const PROX_FDTYPE_SOCKET = 2;
const PROX_FDTYPE_PIPE = 6;

/// `struct proc_fdinfo` of <sys/proc_info.h>: an entry of PROC_PIDLISTFDS.
const FdEntry = extern struct { fd: i32, kind: u32 };

/// `struct pipe_fdinfo`: a `proc_fileinfo` (24 bytes), then `pipe_info`: a `vinfo_stat`
/// (136 bytes), this end's handle, the other end's handle, the status and a reserved word.
const PipeInfo = extern struct {
    head: [160]u8,
    handle: u64,
    peer: u64,
    status: u32,
    reserved: u32,
};

/// `struct socket_fdinfo` starts with a `proc_fileinfo` (24 bytes), then `socket_info`: a
/// `vinfo_stat` (136 bytes), then `soi_so`, the socket's handle. The kernel fills the whole
/// struct; this buffer is larger than it.
const SocketInfo = extern struct {
    head: [160]u8,
    handle: u64,
    rest: [1024]u8,
};

/// `struct proc_bsdinfo` of <sys/proc_info.h>.
const BsdInfo = extern struct {
    flags: u32,
    status: u32,
    xstatus: u32,
    pid: u32,
    ppid: u32,
    uid: u32,
    gid: u32,
    ruid: u32,
    rgid: u32,
    svuid: u32,
    svgid: u32,
    rfu_1: u32,
    comm: [16]u8,
    name: [32]u8,
    nfiles: u32,
    pgid: u32,
    pjobc: u32,
    tdev: u32,
    tpgid: u32,
    nice: i32,
    start_tvsec: u64,
    start_tvusec: u64,
};

/// `struct proc_taskinfo` of <sys/proc_info.h>: the sizes, the user and system time of the
/// process (Mach time units), then the counters.
const TaskInfo = extern struct {
    virtual_size: u64,
    resident_size: u64,
    total_user: u64,
    total_system: u64,
    threads_user: u64,
    threads_system: u64,
    counters: [12]i32,
};

comptime {
    std.debug.assert(@sizeOf(TaskInfo) == 96);
    std.debug.assert(@sizeOf(PipeInfo) == 184);
    std.debug.assert(@sizeOf(BsdInfo) == 136);
    std.debug.assert(@offsetOf(BsdInfo, "pgid") == 100);
    std.debug.assert(@offsetOf(BsdInfo, "start_tvsec") == 120);
    std.debug.assert(@offsetOf(SocketInfo, "handle") == 160);
}

/// The identity of the socket `fd` of this process (macOS: its handle; Linux: its inode);
/// 0: unknown.
pub fn socket_id(fd: std.c.fd_t) u64 {
    switch (builtin.os.tag) {
        .macos => {
            var info: SocketInfo = undefined;
            const me = std.c.getpid();
            const got = proc_pidfdinfo(me, fd, PROC_PIDFDSOCKETINFO, &info, @sizeOf(SocketInfo));
            if (got < @offsetOf(SocketInfo, "rest")) return 0;
            return info.handle;
        },
        .linux => {
            // Linux C libraries expose `statx`, not `fstat`.
            const linux = std.os.linux;
            var status: linux.Statx = undefined;
            const mask: linux.STATX = .{ .INO = true };
            if (std.c.statx(fd, "", linux.AT.EMPTY_PATH, mask, &status) != 0) return 0;
            if (!status.mask.INO) return 0;
            return status.ino;
        },
        else => return 0,
    }
}

/// Whether a process made at or after the pid `first` (not this process, not `skip`) holds a
/// write end of the shell's output. The session and the group do not matter: a process that
/// called `setsid` is found too. macOS hands pids out in order and wraps after 99999: a process
/// made after a wrap (a pid under `first`) is missed.
pub fn pipe_writer_since(io: Io, output: Output, first: i32, skip: i32) bool {
    if (first <= 1) return false;
    return switch (builtin.os.tag) {
        .macos => writer_since_macos(output, first, skip),
        .linux => writer_since_linux(io, output, first, skip),
        else => false,
    };
}

fn writer_since_macos(output: Output, first: i32, skip: i32) bool {
    const me = std.c.getpid();
    var peer: u64 = 0;
    if (output.pipe_read >= 0) {
        var info: PipeInfo = undefined;
        const fd = output.pipe_read;
        const got = proc_pidfdinfo(me, fd, PROC_PIDFDPIPEINFO, &info, @sizeOf(PipeInfo));
        if (got == @sizeOf(PipeInfo)) peer = info.peer;
    }
    if (peer == 0 and output.socket == 0) return false;
    var pids: [PIDS_MAX]i32 = undefined;
    const got = proc_listallpids(&pids, @sizeOf(@TypeOf(pids)));
    if (got <= 0) return false;
    var fds: [FDS_MAX]FdEntry = undefined;
    for (pids[0..@min(@as(usize, @intCast(got)), pids.len)]) |pid| {
        if (pid < first or pid == me or pid == skip) continue;
        const size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, @sizeOf(@TypeOf(fds)));
        if (size <= 0) continue;
        const count = @divFloor(@as(usize, @intCast(size)), @sizeOf(FdEntry));
        for (fds[0..@min(count, fds.len)]) |entry| {
            switch (entry.kind) {
                PROX_FDTYPE_PIPE => if (peer != 0) {
                    var info: PipeInfo = undefined;
                    const size_pipe = @sizeOf(PipeInfo);
                    const n = proc_pidfdinfo(pid, entry.fd, PROC_PIDFDPIPEINFO, &info, size_pipe);
                    if (n == size_pipe and info.handle == peer) return true;
                },
                PROX_FDTYPE_SOCKET => if (output.socket != 0) {
                    var info: SocketInfo = undefined;
                    const flavor = PROC_PIDFDSOCKETINFO;
                    const n = proc_pidfdinfo(pid, entry.fd, flavor, &info, @sizeOf(SocketInfo));
                    if (n < @offsetOf(SocketInfo, "rest")) continue;
                    if (info.handle == output.socket) return true;
                },
                else => {},
            }
        }
    }
    return false;
}

fn writer_since_linux(io: Io, output: Output, first: i32, skip: i32) bool {
    var pipe: u64 = 0;
    if (output.pipe_read >= 0) pipe = socket_id(output.pipe_read);
    if (pipe == 0 and output.socket == 0) return false;
    const held: Held = .{ .pipe = pipe, .socket = output.socket };
    const me = std.c.getpid();
    const last = last_pid(io);
    if (last >= first and last - first < SPAN_MAX) {
        var pid = first;
        while (pid <= last) : (pid += 1) {
            if (pid != me and pid != skip and held_by(io, pid, held)) return true;
        }
        return false;
    }
    var dir = Io.Dir.cwd().openDir(io, "/proc", .{ .iterate = true }) catch return false;
    defer dir.close(io);
    var entries = dir.iterate();
    for (0..PROC_ENTRIES_MAX) |_| {
        const item = (entries.next(io) catch break) orelse break;
        const pid = std.fmt.parseInt(i32, item.name, 10) catch continue;
        if (pid <= 1 or pid == me or pid == skip) continue;
        // Older, unless the counter wrapped.
        const wrapped = 0 < last and last < first and pid <= last;
        if (pid < first and !wrapped) continue;
        if (held_by(io, pid, held)) return true;
    }
    return false;
}

/// Linux: the inodes of the shell's stderr pipe and of its end of the stdout socket.
const Held = struct { pipe: u64, socket: u64 };

/// Linux: the last pid handed out (the last field of `/proc/loadavg`); 0: unknown.
fn last_pid(io: Io) i32 {
    var buffer: [128]u8 = undefined;
    const text = Io.Dir.cwd().readFile(io, "/proc/loadavg", &buffer) catch return 0;
    const trimmed = std.mem.trim(u8, text, " \n");
    const space = std.mem.findScalarLast(u8, trimmed, ' ') orelse return 0;
    return std.fmt.parseInt(i32, trimmed[space + 1 ..], 10) catch 0;
}

/// Linux: whether process `pid` has a write end of the pipe or any end of the socket in `held`.
fn held_by(io: Io, pid: i32, held: Held) bool {
    var path_buffer: [32]u8 = undefined;
    // "/proc/" + an i32 (at most 11 bytes) + "/fd" fits in 32 bytes.
    const path = std.mem.print(&path_buffer, "/proc/{d}/fd", .{pid}) catch unreachable;
    var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return false;
    defer dir.close(io);
    var entries = dir.iterate();
    for (0..FDS_MAX) |_| {
        const item = (entries.next(io) catch break) orelse break;
        var link_buffer: [64]u8 = undefined;
        const n = dir.readLink(io, item.name, &link_buffer) catch continue;
        const target = link_buffer[0..n];
        if (link_inode(target, "socket:[")) |inode| {
            if (held.socket != 0 and inode == held.socket) return true;
        } else if (link_inode(target, "pipe:[")) |inode| {
            if (held.pipe == 0 or inode != held.pipe) continue;
            if (fd_writes(io, pid, item.name)) return true;
        }
    }
    return false;
}

/// The inode of a `/proc/PID/fd/N` link `PREFIX<inode>]`; null: another kind.
fn link_inode(target: []const u8, prefix: []const u8) ?u64 {
    if (!std.mem.startsWith(u8, target, prefix) or !std.mem.endsWith(u8, target, "]")) return null;
    return std.fmt.parseInt(u64, target[prefix.len .. target.len - 1], 10) catch null;
}

/// Linux: whether descriptor `name` of process `pid` is open for writing (its fdinfo flags hold
/// O_WRONLY or O_RDWR).
fn fd_writes(io: Io, pid: i32, name: []const u8) bool {
    var path_buffer: [64]u8 = undefined;
    const path = std.mem.print(&path_buffer, "/proc/{d}/fdinfo/{s}", .{ pid, name }) catch
        return false;
    var buffer: [512]u8 = undefined;
    const text = Io.Dir.cwd().readFile(io, path, &buffer) catch return false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "flags:")) continue;
        const flags = std.fmt.parseInt(u32, std.mem.trim(u8, line["flags:".len..], " \t"), 8) catch
            return false;
        const access_mode: u32 = 3; // O_RDONLY 0, O_WRONLY 1, O_RDWR 2
        return flags & access_mode != 0;
    }
    return false;
}

/// One process and its parent.
const Link = struct { pid: i32, parent: i32 };

/// Kills the descendants of `root` found by their parent links in one process list: each child
/// of `root` with its process group (a command's job: what of it left the tree for init is
/// still in that group), the deeper ones alone. `root` stays. Returns how many it signalled.
/// A pid listed may exit and be reused before its signal.
pub fn kill_descendants(io: Io, root: i32) u32 {
    if (root <= 1) return 0;
    var links_buffer: [PIDS_MAX]Link = undefined;
    const links = links_buffer[0..list(io, &links_buffer)];
    var level_buffer: [PIDS_MAX]i32 = undefined;
    var next_buffer: [PIDS_MAX]i32 = undefined;
    level_buffer[0] = root;
    var level: []i32 = level_buffer[0..1];
    var count: u32 = 0;
    for (0..DEPTH_MAX) |depth| {
        if (level.len == 0) break;
        var found: usize = 0;
        for (links) |link| {
            if (found == next_buffer.len) break;
            if (std.mem.findScalar(i32, level, link.parent) == null) continue;
            next_buffer[found] = link.pid;
            found += 1;
        }
        for (next_buffer[0..found]) |pid| {
            if (depth == 0) _ = std.c.kill(-pid, .KILL);
            _ = std.c.kill(pid, .KILL);
        }
        count += @intCast(found);
        @memcpy(level_buffer[0..found], next_buffer[0..found]);
        level = level_buffer[0..found];
    }
    return count;
}

/// The CPU time of the descendants of `root` (not `root` itself), summed in the OS's own unit
/// (macOS: Mach time of `proc_taskinfo`; Linux: clock ticks of `/proc/PID/stat`). Only a
/// change between two sums means something. Null: no descendant, or no process list here
/// (Windows). A process that ends between two sums takes its time with it.
pub fn descendants_cpu(io: Io, root: i32) ?u64 {
    if (root <= 1) return null;
    var links_buffer: [PIDS_MAX]Link = undefined;
    const links = links_buffer[0..list(io, &links_buffer)];
    var tree: [PIDS_MAX]i32 = undefined;
    tree[0] = root;
    var count: usize = 1;
    var level_start: usize = 0;
    // Each pass adds the children of the last level.
    for (0..DEPTH_MAX) |_| {
        const level_end = count;
        if (level_start == level_end) break;
        for (links) |link| {
            if (count == tree.len) break;
            const level = tree[level_start..level_end];
            if (std.mem.findScalar(i32, level, link.parent) == null) continue;
            tree[count] = link.pid;
            count += 1;
        }
        level_start = level_end;
    }
    if (count == 1) return null;
    var sum: u64 = 0;
    for (tree[1..count]) |pid| sum +%= cpu_of(io, pid) orelse 0;
    return sum;
}

/// The user and system CPU time of `pid`; null: gone or unknown.
fn cpu_of(io: Io, pid: i32) ?u64 {
    switch (builtin.os.tag) {
        .macos => {
            var info: TaskInfo = undefined;
            const size = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, @sizeOf(TaskInfo));
            if (size != @sizeOf(TaskInfo)) return null;
            return info.total_user +% info.total_system;
        },
        .linux => {
            var path_buffer: [32]u8 = undefined;
            // "/proc/" + an i32 (at most 11 bytes) + "/stat" fits in 32 bytes.
            const path = std.mem.print(&path_buffer, "/proc/{d}/stat", .{pid}) catch unreachable;
            var buffer: [1024]u8 = undefined;
            const text = Io.Dir.cwd().readFile(io, path, &buffer) catch return null;
            const close = std.mem.findScalarLast(u8, text, ')') orelse return null;
            // After the name: state (field 3) ... utime (field 14), stime (field 15).
            var fields = std.mem.tokenizeScalar(u8, text[close + 1 ..], ' ');
            for (0..11) |_| _ = fields.next() orelse return null;
            const user = std.fmt.parseInt(u64, fields.next() orelse return null, 10) catch
                return null;
            const system = std.fmt.parseInt(u64, fields.next() orelse return null, 10) catch
                return null;
            return user +% system;
        },
        else => return null,
    }
}

/// The live processes with their parents, at most `buffer.len`: their count.
fn list(io: Io, buffer: []Link) usize {
    switch (builtin.os.tag) {
        .macos => {
            var pids: [PIDS_MAX]i32 = undefined;
            const got = proc_listallpids(&pids, @sizeOf(@TypeOf(pids)));
            if (got <= 0) return 0;
            var count: usize = 0;
            for (pids[0..@min(@as(usize, @intCast(got)), pids.len)]) |pid| {
                if (pid <= 1 or count == buffer.len) continue;
                var info: BsdInfo = undefined;
                const size = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, @sizeOf(BsdInfo));
                if (size != @sizeOf(BsdInfo)) continue;
                buffer[count] = .{ .pid = pid, .parent = @intCast(info.ppid) };
                count += 1;
            }
            return count;
        },
        .linux => {
            var dir = Io.Dir.cwd().openDir(io, "/proc", .{ .iterate = true }) catch return 0;
            defer dir.close(io);
            var entries = dir.iterate();
            var count: usize = 0;
            for (0..PROC_ENTRIES_MAX) |_| {
                if (count == buffer.len) break;
                const item = (entries.next(io) catch break) orelse break;
                const pid = std.fmt.parseInt(i32, item.name, 10) catch continue;
                if (pid <= 1) continue;
                buffer[count] = .{ .pid = pid, .parent = stat_parent(io, pid) orelse continue };
                count += 1;
            }
            return count;
        },
        else => return 0,
    }
}

/// The longest command line kept for one process; the rest is cut.
const COMMAND_BYTES_MAX: u32 = 4096;
/// macOS: the most bytes of one process's arguments and environment read (`KERN_PROCARGS2`).
const ARGS_BYTES_MAX: u32 = 256 * 1024;
/// Linux: the most bytes of one `/proc/PID/status` or `/proc/PID/cmdline` read.
const PROC_FILE_BYTES_MAX: u32 = 8 * 1024;

/// One live process of this user, as a process list shows it.
pub const Process = struct {
    pid: i32,
    parent: i32,
    group: i32,
    /// The start, in seconds since the Unix epoch; 0: unknown.
    started_s: i64,
    rss_kb: u64,
    /// The command line, cut at `COMMAND_BYTES_MAX`.
    command: []const u8,
};

/// The processes of this user (its real user id) with their command lines, at most
/// `PIDS_MAX`. Empty where there is no process list (Windows). A process can end while it is
/// read: it is left out.
pub fn snapshot(io: Io, arena: std.mem.Allocator) std.mem.Allocator.Error![]Process {
    switch (builtin.os.tag) {
        .macos => return snapshot_macos(arena),
        .linux => return snapshot_linux(io, arena),
        else => return &.{},
    }
}

fn snapshot_macos(arena: std.mem.Allocator) std.mem.Allocator.Error![]Process {
    const pids = try arena.alloc(i32, PIDS_MAX);
    const got = proc_listallpids(pids.ptr, @intCast(pids.len * @sizeOf(i32)));
    if (got <= 0) return &.{};
    const args = try arena.alloc(u8, ARGS_BYTES_MAX);
    const user = std.c.getuid();
    var out: std.ArrayList(Process) = .empty;
    try out.ensureTotalCapacity(arena, @intCast(got));
    for (pids[0..@min(@as(usize, @intCast(got)), pids.len)]) |pid| {
        if (pid <= 1) continue;
        var info: BsdInfo = undefined;
        const size = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, @sizeOf(BsdInfo));
        if (size != @sizeOf(BsdInfo) or info.ruid != user) continue;
        var task: TaskInfo = undefined;
        const task_size = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &task, @sizeOf(TaskInfo));
        const command = args_macos(pid, args) orelse std.mem.sliceTo(&info.comm, 0);
        out.appendAssumeCapacity(.{
            .pid = pid,
            .parent = @intCast(info.ppid),
            .group = @intCast(info.pgid),
            .started_s = @intCast(info.start_tvsec),
            .rss_kb = if (task_size == @sizeOf(TaskInfo)) task.resident_size / 1024 else 0,
            .command = try arena.dupe(u8, command[0..@min(command.len, COMMAND_BYTES_MAX)]),
        });
    }
    return out.items;
}

/// macOS: the arguments of `pid` joined by spaces, in `buffer`; null when they are not
/// readable. `KERN_PROCARGS2` gives argc, the executable path, padding, then argc strings.
fn args_macos(pid: i32, buffer: []u8) ?[]const u8 {
    const CTL_KERN = 1;
    const KERN_PROCARGS2 = 49;
    var name = [_]c_int{ CTL_KERN, KERN_PROCARGS2, pid };
    var size: usize = buffer.len;
    if (std.c.sysctl(&name, name.len, buffer.ptr, &size, null, 0) != 0) return null;
    if (size < @sizeOf(c_int)) return null;
    const argc = std.mem.readInt(i32, buffer[0..4], builtin.cpu.arch.endian());
    var at: usize = @sizeOf(c_int);
    while (at < size and buffer[at] != 0) at += 1;
    while (at < size and buffer[at] == 0) at += 1;
    const start = at;
    var count: i32 = 0;
    while (at < size and count < argc) : (at += 1) {
        if (buffer[at] != 0) continue;
        count += 1;
        if (count < argc) buffer[at] = ' ';
    }
    const end = if (count == argc and at > start) at - 1 else at;
    if (end <= start) return null;
    return buffer[start..end];
}

fn snapshot_linux(io: Io, arena: std.mem.Allocator) std.mem.Allocator.Error![]Process {
    const boot_s = boot_time_linux(io) orelse return &.{};
    const user = std.c.getuid();
    var dir = Io.Dir.cwd().openDir(io, "/proc", .{ .iterate = true }) catch return &.{};
    defer dir.close(io);
    var entries = dir.iterate();
    var out: std.ArrayList(Process) = .empty;
    var buffer: [PROC_FILE_BYTES_MAX]u8 = undefined;
    for (0..PROC_ENTRIES_MAX) |_| {
        if (out.items.len == PIDS_MAX) break;
        const item = (entries.next(io) catch break) orelse break;
        const pid = std.fmt.parseInt(i32, item.name, 10) catch continue;
        if (pid <= 1) continue;
        var path_buffer: [40]u8 = undefined;
        // "/proc/" + an i32 (at most 11 bytes) + "/cmdline" fits in 40 bytes.
        const status_path = std.mem.print(&path_buffer, "/proc/{d}/status", .{pid}) catch
            unreachable;
        const status = Io.Dir.cwd().readFile(io, status_path, &buffer) catch continue;
        if (uid_linux(status) != user) continue;
        const stat_path = std.mem.print(&path_buffer, "/proc/{d}/stat", .{pid}) catch
            unreachable;
        const stat = Io.Dir.cwd().readFile(io, stat_path, &buffer) catch continue;
        const close = std.mem.findScalarLast(u8, stat, ')') orelse continue;
        const open = std.mem.findScalar(u8, stat, '(') orelse continue;
        const name = try arena.dupe(u8, stat[open + 1 .. close]);
        // After the name: state (3), ppid (4), pgrp (5) ... rss (24); starttime is field 22.
        var fields = std.mem.tokenizeScalar(u8, stat[close + 1 ..], ' ');
        var values: [22]i64 = @splat(0);
        for (&values) |*field| {
            const text = fields.next() orelse break;
            field.* = std.fmt.parseInt(i64, text, 10) catch 0;
        }
        const cmdline_path = std.mem.print(&path_buffer, "/proc/{d}/cmdline", .{pid}) catch
            unreachable;
        const raw = Io.Dir.cwd().readFile(io, cmdline_path, &buffer) catch "";
        const trimmed = std.mem.trimEnd(u8, raw, "\x00");
        const command = if (trimmed.len == 0) name else try arena.dupe(u8, trimmed);
        for (command) |*byte| {
            if (byte.* == 0) byte.* = ' ';
        }
        // The clock ticks per second of `/proc` (USER_HZ) are 100 on every Linux build.
        try out.append(arena, .{
            .pid = pid,
            .parent = @intCast(values[1]),
            .group = @intCast(values[2]),
            .started_s = boot_s + @divTrunc(values[19], 100),
            .rss_kb = @as(u64, @intCast(@max(0, values[21]))) * (std.heap.pageSize() / 1024),
            .command = command[0..@min(command.len, COMMAND_BYTES_MAX)],
        });
    }
    return out.items;
}

/// Linux: the boot time in seconds since the epoch, from the "btime" line of `/proc/stat`.
fn boot_time_linux(io: Io) ?i64 {
    var buffer: [PROC_FILE_BYTES_MAX]u8 = undefined;
    const text = Io.Dir.cwd().readFile(io, "/proc/stat", &buffer) catch return null;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const value = std.mem.cutPrefix(u8, line, "btime ") orelse continue;
        return std.fmt.parseInt(i64, std.mem.trim(u8, value, " "), 10) catch null;
    }
    return null;
}

/// Linux: the real user id of a `/proc/PID/status` text; null: no "Uid:" line.
fn uid_linux(status: []const u8) ?u32 {
    var lines = std.mem.tokenizeScalar(u8, status, '\n');
    while (lines.next()) |line| {
        const rest = std.mem.cutPrefix(u8, line, "Uid:") orelse continue;
        var fields = std.mem.tokenizeAny(u8, rest, " \t");
        return std.fmt.parseInt(u32, fields.next() orelse return null, 10) catch null;
    }
    return null;
}

/// A background job's first process and its number.
pub const JobRoot = struct { pid: i32, job: u32 };

/// The job of each process: its own when it is a job's first process, in a job's process
/// group or below one by its parent links (`DEPTH_MAX` levels); null for the others.
pub fn tag_jobs(
    arena: std.mem.Allocator,
    processes: []const Process,
    roots: []const JobRoot,
) std.mem.Allocator.Error![]?u32 {
    const jobs = try arena.alloc(?u32, processes.len);
    @memset(jobs, null);
    if (roots.len == 0) return jobs;
    var by_pid: std.AutoHashMapUnmanaged(i32, u32) = .empty;
    try by_pid.ensureTotalCapacity(arena, @intCast(processes.len));
    for (processes, 0..) |process, index| by_pid.putAssumeCapacity(process.pid, @intCast(index));
    for (processes, jobs) |process, *job| {
        var here = process;
        for (0..DEPTH_MAX) |_| {
            if (root_job(roots, here)) |found| {
                job.* = found;
                break;
            }
            const parent = by_pid.get(here.parent) orelse break;
            here = processes[parent];
        }
    }
    return jobs;
}

fn root_job(roots: []const JobRoot, process: Process) ?u32 {
    for (roots) |root| {
        if (process.pid == root.pid or process.group == root.pid) return root.job;
    }
    return null;
}

/// Linux: the parent of `pid` from `/proc/PID/stat` ("PID (NAME) STATE PPID ..."); null: gone.
fn stat_parent(io: Io, pid: i32) ?i32 {
    var path_buffer: [32]u8 = undefined;
    // "/proc/" + an i32 (at most 11 bytes) + "/stat" fits in 32 bytes.
    const path = std.mem.print(&path_buffer, "/proc/{d}/stat", .{pid}) catch unreachable;
    var buffer: [1024]u8 = undefined;
    const text = Io.Dir.cwd().readFile(io, path, &buffer) catch return null;
    const close = std.mem.findScalarLast(u8, text, ')') orelse return null;
    var fields = std.mem.tokenizeScalar(u8, text[close + 1 ..], ' ');
    _ = fields.next() orelse return null;
    return std.fmt.parseInt(i32, fields.next() orelse return null, 10) catch null;
}

test "proc tree: each end of a socket pair has an identity of its own" {
    // skip: requires macOS or Linux.
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    var pair: [2]std.c.fd_t = undefined;
    const made = std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &pair);
    try std.testing.expectEqual(@as(c_int, 0), made);
    defer for (pair) |fd| {
        _ = std.c.close(fd);
    };
    const id = socket_id(pair[1]);
    try std.testing.expect(id != 0);
    try std.testing.expect(id != socket_id(pair[0]));
}
