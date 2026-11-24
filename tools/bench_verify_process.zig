//! Unprivileged macOS process queries for the shared bench verifier.
const std = @import("std");

const Query = enum { pgid, start };
const PID_TEXT_BYTES_MAX = 10;
const PROC_PIDTBSDINFO = 3;

// macOS SDK sys/proc_info.h: only the PID and start time are used here.
const ProcessInfo = extern struct {
    prefix: [3]u32,
    pid: u32,
    fields: [8]u32,
    names: [48]u8,
    suffix: [6]u32,
    start_seconds: u64,
    start_microseconds: u64,
};

comptime {
    std.debug.assert(@sizeOf(ProcessInfo) == 136);
    std.debug.assert(@offsetOf(ProcessInfo, "start_seconds") == 120);
}

extern "c" fn getpgid(pid: c_int) c_int;
extern "c" fn proc_pidinfo(pid: c_int, flavor: c_int, arg: u64, buf: *anyopaque, len: c_int) c_int;

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 5) return 2;
    if (!std.mem.eql(u8, args[1], "-o")) return 2;
    if (!std.mem.eql(u8, args[3], "-p")) return 2;
    const formats = std.StaticStringMap(Query).initComptime(.{
        .{ "pgid=", .pgid },
        .{ "lstart=", .start },
    });
    const query = formats.get(args[2]) orelse return 2;
    if (args[4].len > PID_TEXT_BYTES_MAX) return 2;
    for (args[4]) |byte| {
        if (!std.ascii.isDigit(byte)) return 2;
    }
    const pid = std.fmt.parseInt(c_int, args[4], 10) catch return 2;
    if (pid <= 0) return 2;

    var buffer: [64]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const output = &stdout.interface;
    switch (query) {
        .pgid => {
            const group = getpgid(pid);
            if (group <= 0) return 1;
            try output.print("{d}\n", .{group});
        },
        .start => {
            var info: ProcessInfo = undefined;
            const size = @sizeOf(ProcessInfo);
            if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) != size) return 1;
            if (info.pid != @as(u32, @intCast(pid))) return 1;
            if (info.start_seconds == 0) return 1;
            try output.print("{d}:{d}\n", .{ info.start_seconds, info.start_microseconds });
        },
    }
    try output.flush();
    return 0;
}
