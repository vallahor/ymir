//! Lightweight native CPU and RSS sampling for one process or a process tree, with no
//! subprocesses and no heap allocation: Darwin `proc_pidinfo` on macOS, `/proc/<pid>/stat`
//! and `/proc/<pid>/statm` on Linux, and `K32GetProcessMemoryInfo`, `GetProcessTimes`,
//! `QueryProcessCycleTime` and a Toolhelp snapshot on Windows.
const std = @import("std");
const builtin = @import("builtin");

pub const Sample = struct {
    pid: u32,
    rss_bytes: u64,
    cpu_time_ns: u64,
    process_count: u32 = 1,
    /// CPU cycles of the process tree (Windows `QueryProcessCycleTime`); 0 elsewhere.
    cpu_cycles: u64 = 0,
};

/// One process and its parent: the input of the descendant walk.
pub const ParentLink = struct { pid: u32, ppid: u32 };

/// The processes one descendant walk reads (Linux `/proc`, Windows Toolhelp).
pub const PIDS_MAX: usize = 4096;
/// The processes of one tree, the root included.
pub const DESCENDANTS_MAX: usize = 128;
/// The levels of children below the root that one walk follows.
const TREE_DEPTH_MAX = 4;

pub const Metric = struct {
    rss_bytes: u64,
    cpu_percent: f32,
    process_count: u32,
};

pub const FORMATTED_BYTES_MAX: usize = 64;

const Darwin = if (builtin.os.tag == .macos) struct {
    extern "c" fn proc_pidinfo(
        pid: c_int,
        flavor: c_int,
        arg: u64,
        buffer: ?*anyopaque,
        size: c_int,
    ) c_int;
    extern "c" fn proc_listallpids(buffer: ?*anyopaque, size: c_int) c_int;
    extern "c" fn mach_timebase_info(info: *MachTimebaseInfo) c_int;

    const PROC_PIDTBSDINFO: c_int = 3;
    const PROC_PIDTASKINFO: c_int = 4;

    const MachTimebaseInfo = extern struct {
        numer: u32,
        denom: u32,
    };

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
        std.debug.assert(@sizeOf(BsdInfo) == 136);
        std.debug.assert(@sizeOf(TaskInfo) == 96);
    }

    fn timebase() MachTimebaseInfo {
        var info: MachTimebaseInfo = .{ .numer = 1, .denom = 1 };
        if (mach_timebase_info(&info) != 0 or info.denom == 0) {
            return .{ .numer = 1, .denom = 1 };
        }
        return info;
    }

    fn ticks_to_ns(ticks: u64, tb: MachTimebaseInfo) u64 {
        const wide: u128 = @as(u128, ticks) * @as(u128, tb.numer);
        const ns: u128 = wide / @as(u128, tb.denom);
        return @intCast(@min(ns, std.math.maxInt(u64)));
    }

    fn read_task(pid: c_int, tb: MachTimebaseInfo) ?struct { rss: u64, cpu_ns: u64 } {
        var task: TaskInfo = undefined;
        const size = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &task, @sizeOf(TaskInfo));
        if (size != @sizeOf(TaskInfo)) return null;
        return .{
            .rss = task.resident_size,
            .cpu_ns = ticks_to_ns(task.total_user +| task.total_system, tb),
        };
    }

    fn sample_pid_tree(root_pid: u32) ?Sample {
        if (root_pid == 0 or root_pid > std.math.maxInt(c_int)) return null;
        const tb = timebase();
        const root_task = read_task(@intCast(root_pid), tb) orelse return null;
        var total_rss: u64 = root_task.rss;
        var total_cpu: u64 = root_task.cpu_ns;
        var count: u32 = 1;

        // Collect direct and nested children of root_pid from kernel pid table.
        var all_pids: [PIDS_MAX]c_int = undefined;
        const bytes = proc_listallpids(&all_pids, @intCast(@sizeOf(@TypeOf(all_pids))));
        if (bytes > 0) {
            const total_pids: usize = @min(
                @divFloor(@as(usize, @intCast(bytes)), @sizeOf(c_int)),
                PIDS_MAX,
            );
            var tree: [DESCENDANTS_MAX]u32 = undefined;
            var tree_len: usize = 1;
            tree[0] = root_pid;

            // Single pass per depth level (bounded to 4 levels to stay O(n) and lightweight).
            var level_start: usize = 0;
            for (0..4) |_| {
                const level_end = tree_len;
                if (level_start >= level_end) break;
                for (all_pids[0..total_pids]) |cand| {
                    if (cand <= 1) continue;
                    const cand_u32: u32 = @intCast(cand);
                    if (std.mem.findScalar(u32, tree[0..tree_len], cand_u32) != null) continue;
                    var bsd: BsdInfo = undefined;
                    const bsd_size = proc_pidinfo(
                        cand,
                        PROC_PIDTBSDINFO,
                        0,
                        &bsd,
                        @sizeOf(BsdInfo),
                    );
                    if (bsd_size != @sizeOf(BsdInfo)) continue;
                    if (std.mem.findScalar(u32, tree[level_start..level_end], bsd.ppid) == null) {
                        continue;
                    }
                    if (read_task(cand, tb)) |child_task| {
                        total_rss +|= child_task.rss;
                        total_cpu +|= child_task.cpu_ns;
                        count += 1;
                    }
                    if (tree_len < DESCENDANTS_MAX) {
                        tree[tree_len] = cand_u32;
                        tree_len += 1;
                    }
                }
                level_start = level_end;
            }
        }

        return .{
            .pid = root_pid,
            .rss_bytes = total_rss,
            .cpu_time_ns = total_cpu,
            .process_count = count,
        };
    }
} else struct {};

/// Writes `root` and its descendants (at most `TREE_DEPTH_MAX` levels, `DESCENDANTS_MAX`
/// processes) into `tree` and returns their count. Pid 0 and 1 are never children.
pub fn descendants_of(links: []const ParentLink, root: u32, tree: *[DESCENDANTS_MAX]u32) u32 {
    std.debug.assert(root != 0);
    tree[0] = root;
    var len: u32 = 1;
    var level_start: u32 = 0;
    for (0..TREE_DEPTH_MAX) |_| {
        const level_end = len;
        if (level_start >= level_end) break;
        for (links) |link| {
            if (link.pid <= 1 or link.pid == root) continue;
            if (std.mem.findScalar(u32, tree[level_start..level_end], link.ppid) == null) continue;
            if (std.mem.findScalar(u32, tree[0..len], link.pid) != null) continue;
            if (len >= DESCENDANTS_MAX) return len;
            tree[len] = link.pid;
            len += 1;
        }
        level_start = level_end;
    }
    std.debug.assert(len >= 1 and len <= DESCENDANTS_MAX);
    return len;
}

/// The fields of `/proc/<pid>/stat` that the sampler reads.
pub const ProcStat = struct { ppid: u32, cpu_ticks: u64 };

/// Parses `/proc/<pid>/stat`. The command name is in parentheses and may hold spaces, so the
/// fields count from the last `)`: state, ppid, ..., utime (14th field), stime (15th field).
pub fn parse_proc_stat(text: []const u8) ?ProcStat {
    const close = std.mem.findScalarLast(u8, text, ')') orelse return null;
    var fields = std.mem.tokenizeAny(u8, text[close + 1 ..], " \n");
    var ppid: ?u32 = null;
    var utime: ?u64 = null;
    var index: u32 = 0;
    while (fields.next()) |field| : (index += 1) {
        switch (index) {
            1 => ppid = std.fmt.parseInt(u32, field, 10) catch return null,
            11 => utime = std.fmt.parseInt(u64, field, 10) catch return null,
            12 => {
                const stime = std.fmt.parseInt(u64, field, 10) catch return null;
                const utime_ticks = utime orelse return null;
                return .{ .ppid = ppid orelse return null, .cpu_ticks = utime_ticks +| stime };
            },
            else => {},
        }
    }
    return null;
}

/// Parses the resident pages (the second field) of `/proc/<pid>/statm`.
pub fn parse_proc_statm_resident(text: []const u8) ?u64 {
    var fields = std.mem.tokenizeAny(u8, text, " \n");
    _ = fields.next() orelse return null;
    const resident = fields.next() orelse return null;
    return std.fmt.parseInt(u64, resident, 10) catch null;
}

const Linux = if (builtin.os.tag == .linux) struct {
    const linux = std.os.linux;
    const STAT_BYTES_MAX = 1024;
    const PATH_BYTES_MAX = 64;
    /// The reads of one small `/proc` file; each read returns at least a byte or the end.
    const READS_MAX = 16;
    /// The `getdents64` calls of one `/proc` listing.
    const LISTINGS_MAX = 4096;
    /// USER_HZ: `/proc` reports CPU times in 1/100 s on every mainstream architecture.
    const TICKS_PER_SECOND: u64 = 100;

    /// Reads a small file into `buffer` with raw syscalls (no `Io`, no allocation).
    pub fn read_file(path: [*:0]const u8, buffer: []u8) ?[]u8 {
        const flags: linux.O = .{ .ACCMODE = .RDONLY, .CLOEXEC = true };
        const rc = linux.openat(linux.AT.FDCWD, path, flags, 0);
        if (linux.errno(rc) != .SUCCESS) return null;
        const fd: linux.fd_t = @intCast(rc);
        defer _ = linux.close(fd);
        var len: usize = 0;
        for (0..READS_MAX) |_| {
            if (len >= buffer.len) break;
            const n = linux.read(fd, buffer[len..].ptr, buffer.len - len);
            if (linux.errno(n) != .SUCCESS) return null;
            if (n == 0) break;
            len += n;
        }
        return buffer[0..len];
    }

    fn read_stat(pid: u32) ?ProcStat {
        var path: [PATH_BYTES_MAX]u8 = undefined;
        const name = std.mem.printSentinel(&path, "/proc/{d}/stat", .{pid}, 0) catch return null;
        var buffer: [STAT_BYTES_MAX]u8 = undefined;
        return parse_proc_stat(read_file(name, &buffer) orelse return null);
    }

    fn sample_one(pid: u32) ?Sample {
        const stat = read_stat(pid) orelse return null;
        var path: [PATH_BYTES_MAX]u8 = undefined;
        const name = std.mem.printSentinel(&path, "/proc/{d}/statm", .{pid}, 0) catch return null;
        var buffer: [STAT_BYTES_MAX]u8 = undefined;
        const pages = parse_proc_statm_resident(read_file(name, &buffer) orelse return null) orelse
            return null;
        const ns_per_tick = std.time.ns_per_s / TICKS_PER_SECOND;
        return .{
            .pid = pid,
            .rss_bytes = pages *| std.heap.pageSize(),
            .cpu_time_ns = stat.cpu_ticks *| ns_per_tick,
        };
    }

    /// Lists the numeric entries of `/proc` with their parents into `links`.
    fn list_links(links: *[PIDS_MAX]ParentLink) u32 {
        const flags: linux.O = .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .DIRECTORY = true };
        const rc = linux.openat(linux.AT.FDCWD, "/proc", flags, 0);
        if (linux.errno(rc) != .SUCCESS) return 0;
        const fd: linux.fd_t = @intCast(rc);
        defer _ = linux.close(fd);
        var count: u32 = 0;
        var buffer: [8192]u8 align(8) = undefined;
        const name_offset = @offsetOf(linux.dirent64, "name");
        for (0..LISTINGS_MAX) |_| {
            const n = linux.getdents64(fd, &buffer, buffer.len);
            if (linux.errno(n) != .SUCCESS or n == 0) break;
            var offset: usize = 0;
            while (offset + name_offset < n) {
                const entry: *align(1) const linux.dirent64 = @ptrCast(&buffer[offset]);
                if (entry.reclen <= name_offset or offset + entry.reclen > n) break;
                const name_ptr: [*:0]const u8 = @ptrCast(&buffer[offset + name_offset]);
                offset += entry.reclen;
                const pid = std.fmt.parseInt(u32, std.mem.sliceTo(name_ptr, 0), 10) catch continue;
                const stat = read_stat(pid) orelse continue;
                if (count >= PIDS_MAX) return count;
                links[count] = .{ .pid = pid, .ppid = stat.ppid };
                count += 1;
            }
        }
        return count;
    }
} else struct {};

const Windows = if (builtin.os.tag == .windows) struct {
    const HANDLE = std.os.windows.HANDLE;
    const PROCESS_QUERY_LIMITED_INFORMATION: u32 = 0x1000;
    const PROCESS_VM_READ: u32 = 0x0010;
    const TH32CS_SNAPPROCESS: u32 = 0x2;

    const FileTime = extern struct { low: u32, high: u32 };
    const MemoryCounters = extern struct {
        cb: u32,
        page_fault_count: u32,
        peak_working_set_size: usize,
        working_set_size: usize,
        quota_peak_paged_pool_usage: usize,
        quota_paged_pool_usage: usize,
        quota_peak_non_paged_pool_usage: usize,
        quota_non_paged_pool_usage: usize,
        pagefile_usage: usize,
        peak_pagefile_usage: usize,
    };
    const ProcessEntry = extern struct {
        size: u32,
        usage: u32,
        pid: u32,
        default_heap_id: usize,
        module_id: u32,
        threads: u32,
        ppid: u32,
        priority_base: i32,
        flags: u32,
        exe_file: [260]u16,
    };

    extern "kernel32" fn OpenProcess(
        access: u32,
        inherit: c_int,
        pid: u32,
    ) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn CloseHandle(handle: HANDLE) callconv(.winapi) c_int;
    extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
    extern "kernel32" fn GetProcessTimes(
        handle: HANDLE,
        creation: *FileTime,
        exit: *FileTime,
        kernel: *FileTime,
        user: *FileTime,
    ) callconv(.winapi) c_int;
    extern "kernel32" fn K32GetProcessMemoryInfo(
        handle: HANDLE,
        counters: *MemoryCounters,
        cb: u32,
    ) callconv(.winapi) c_int;
    extern "kernel32" fn QueryProcessCycleTime(
        handle: HANDLE,
        cycles: *u64,
    ) callconv(.winapi) c_int;
    extern "kernel32" fn CreateToolhelp32Snapshot(
        flags: u32,
        pid: u32,
    ) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn Process32FirstW(
        snapshot: HANDLE,
        entry: *ProcessEntry,
    ) callconv(.winapi) c_int;
    extern "kernel32" fn Process32NextW(
        snapshot: HANDLE,
        entry: *ProcessEntry,
    ) callconv(.winapi) c_int;

    fn ticks_of(time: FileTime) u64 {
        return (@as(u64, time.high) << 32) | time.low;
    }

    fn sample_one(pid: u32) ?Sample {
        const access = PROCESS_QUERY_LIMITED_INFORMATION | PROCESS_VM_READ;
        const handle = OpenProcess(access, 0, pid) orelse return null;
        defer _ = CloseHandle(handle);
        var counters: MemoryCounters = undefined;
        counters.cb = @sizeOf(MemoryCounters);
        if (K32GetProcessMemoryInfo(handle, &counters, @sizeOf(MemoryCounters)) == 0) return null;
        var creation: FileTime = undefined;
        var exit: FileTime = undefined;
        var kernel: FileTime = undefined;
        var user: FileTime = undefined;
        if (GetProcessTimes(handle, &creation, &exit, &kernel, &user) == 0) return null;
        var cycles: u64 = 0;
        if (QueryProcessCycleTime(handle, &cycles) == 0) cycles = 0;
        // FILETIME counts 100 ns intervals.
        const cpu_ns = (ticks_of(kernel) +| ticks_of(user)) *| 100;
        return .{
            .pid = pid,
            .rss_bytes = counters.working_set_size,
            .cpu_time_ns = cpu_ns,
            .cpu_cycles = cycles,
        };
    }

    fn list_links(links: *[PIDS_MAX]ParentLink) u32 {
        const snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0) orelse return 0;
        if (@intFromPtr(snapshot) == std.math.maxInt(usize)) return 0;
        defer _ = CloseHandle(snapshot);
        var entry: ProcessEntry = undefined;
        entry.size = @sizeOf(ProcessEntry);
        if (Process32FirstW(snapshot, &entry) == 0) return 0;
        var count: u32 = 0;
        while (count < PIDS_MAX) {
            links[count] = .{ .pid = entry.pid, .ppid = entry.ppid };
            count += 1;
            if (Process32NextW(snapshot, &entry) == 0) break;
        }
        return count;
    }
} else struct {};

/// Reads a small `/proc` file into `buffer` on Linux (no `Io`, no allocation); null elsewhere.
pub fn read_proc_file(path: [*:0]const u8, buffer: []u8) ?[]u8 {
    if (builtin.os.tag != .linux) return null;
    return Linux.read_file(path, buffer);
}

/// The pid of this process; 0 on a target with no sampler.
pub fn current_pid() u32 {
    return switch (builtin.os.tag) {
        .macos => @intCast(std.c.getpid()),
        .linux => @intCast(std.os.linux.getpid()),
        .windows => Windows.GetCurrentProcessId(),
        else => 0,
    };
}

/// Samples RSS bytes and cumulative CPU nanoseconds of `pid` alone (no descendants).
pub fn sample_one(pid: u32) ?Sample {
    if (pid == 0) return null;
    switch (builtin.os.tag) {
        .macos => {
            if (pid > std.math.maxInt(c_int)) return null;
            const task = Darwin.read_task(@intCast(pid), Darwin.timebase()) orelse return null;
            return .{ .pid = pid, .rss_bytes = task.rss, .cpu_time_ns = task.cpu_ns };
        },
        .linux => return Linux.sample_one(pid),
        .windows => return Windows.sample_one(pid),
        else => return null,
    }
}

/// Samples RSS bytes and cumulative CPU nanoseconds for `pid` and its descendants.
pub fn sample_pid(pid: u32) ?Sample {
    if (pid == 0) return null;
    switch (builtin.os.tag) {
        .macos => return Darwin.sample_pid_tree(pid),
        .linux => return sample_tree(Linux, pid),
        .windows => return sample_tree(Windows, pid),
        else => return null,
    }
}

fn sample_tree(comptime Os: type, root: u32) ?Sample {
    var total = Os.sample_one(root) orelse return null;
    var links: [PIDS_MAX]ParentLink = undefined;
    const link_count = Os.list_links(&links);
    var tree: [DESCENDANTS_MAX]u32 = undefined;
    const tree_len = descendants_of(links[0..link_count], root, &tree);
    for (tree[1..tree_len]) |child| {
        const part = Os.sample_one(child) orelse continue;
        total.rss_bytes +|= part.rss_bytes;
        total.cpu_time_ns +|= part.cpu_time_ns;
        total.cpu_cycles +|= part.cpu_cycles;
        total.process_count += 1;
    }
    return total;
}

/// Tracks previous sample deltas to compute instantaneous runner CPU utilization.
pub const Sampler = struct {
    last_pid: u32 = 0,
    last_cpu_ns: u64 = 0,
    last_wall_ms: u64 = 0,
    last_metric: ?Metric = null,

    pub fn reset(sampler: *Sampler) void {
        sampler.* = .{};
    }

    pub fn update(sampler: *Sampler, pid: u32, now_ms: u64) ?Metric {
        const snap = sample_pid(pid) orelse {
            sampler.reset();
            return null;
        };
        var cpu_percent: f32 = 0;
        if (sampler.last_pid == pid and now_ms > sampler.last_wall_ms) {
            const wall_ns: u64 = (now_ms - sampler.last_wall_ms) *| std.time.ns_per_ms;
            if (wall_ns > 0 and snap.cpu_time_ns >= sampler.last_cpu_ns) {
                const delta_cpu = snap.cpu_time_ns - sampler.last_cpu_ns;
                cpu_percent = @floatCast((@as(f64, @floatFromInt(delta_cpu)) * 100.0) /
                    @as(f64, @floatFromInt(wall_ns)));
            }
        }
        sampler.last_pid = pid;
        sampler.last_cpu_ns = snap.cpu_time_ns;
        sampler.last_wall_ms = now_ms;
        const metric: Metric = .{
            .rss_bytes = snap.rss_bytes,
            .cpu_percent = cpu_percent,
            .process_count = snap.process_count,
        };
        sampler.last_metric = metric;
        return metric;
    }
};

/// Formats a concise human-readable metric string for status or diagnostics (e.g. `42 MB · 1.5%`).
pub fn format_metric(metric: Metric, buf: *[FORMATTED_BYTES_MAX]u8) []const u8 {
    const mib: f64 = @as(f64, @floatFromInt(metric.rss_bytes)) / (1024.0 * 1024.0);
    if (mib >= 1024.0) {
        const gib = mib / 1024.0;
        return std.fmt.bufPrint(buf, "{d:.1} GB · {d:.0}%", .{ gib, metric.cpu_percent }) catch "";
    }
    if (mib >= 10.0) {
        return std.fmt.bufPrint(buf, "{d:.0} MB · {d:.0}%", .{ mib, metric.cpu_percent }) catch "";
    }
    return std.fmt.bufPrint(buf, "{d:.1} MB · {d:.0}%", .{ mib, metric.cpu_percent }) catch "";
}

const testing = std.testing;

test "process_metrics: samples current process PID and formats RSS and CPU" {
    const sampled = switch (builtin.os.tag) {
        .macos, .linux, .windows => true,
        else => false,
    };
    if (sampled) {
        const self_pid = current_pid();
        const snap = sample_pid(self_pid) orelse return error.TestExpectedSample;
        try testing.expectEqual(self_pid, snap.pid);
        try testing.expect(snap.rss_bytes > 0);
        try testing.expect(snap.process_count >= 1);

        var sampler: Sampler = .{};
        const first = sampler.update(self_pid, 1000) orelse return error.TestExpectedMetric;
        try testing.expect(first.rss_bytes > 0);
        try testing.expectEqual(@as(f32, 0), first.cpu_percent);

        const second = sampler.update(self_pid, 2000) orelse return error.TestExpectedMetric;
        try testing.expect(second.rss_bytes > 0);
        try testing.expect(second.cpu_percent >= 0);

        var buf: [FORMATTED_BYTES_MAX]u8 = undefined;
        const text = format_metric(second, &buf);
        try testing.expect(text.len > 0);
        try testing.expect(std.mem.find(u8, text, "MB") != null or
            std.mem.find(u8, text, "GB") != null);
        try testing.expect(std.mem.find(u8, text, "%") != null);
    } else {
        // Non-macOS fallback compiles and formats safely.
        var buf: [FORMATTED_BYTES_MAX]u8 = undefined;
        const text = format_metric(.{
            .rss_bytes = 64 * 1024 * 1024,
            .cpu_percent = 12.4,
            .process_count = 1,
        }, &buf);
        try testing.expectEqualStrings("64 MB · 12%", text);
    }
}
test "process_metrics: descendants_of walks bounded levels and skips pid 0 and 1" {
    const links = [_]ParentLink{
        .{ .pid = 1, .ppid = 0 },
        .{ .pid = 10, .ppid = 1 },
        .{ .pid = 11, .ppid = 10 },
        .{ .pid = 12, .ppid = 11 },
        .{ .pid = 20, .ppid = 1 },
        .{ .pid = 13, .ppid = 12 },
        .{ .pid = 14, .ppid = 13 },
        .{ .pid = 15, .ppid = 14 },
    };
    var tree: [DESCENDANTS_MAX]u32 = undefined;
    const len = descendants_of(&links, 10, &tree);
    // Four levels below the root: 11, 12, 13, 14; 15 is the fifth level.
    try testing.expectEqualSlices(u32, &.{ 10, 11, 12, 13, 14 }, tree[0..len]);
}

test "process_metrics: parses /proc stat with spaces in the name and statm" {
    const stat = "4242 (my (odd) name) S 77 4242 4242 0 -1 4194560 100 0 0 0 " ++
        "250 50 0 0 20 0 1 0 100 1000 300 18446744073709551615\n";
    const parsed = parse_proc_stat(stat) orelse return error.TestExpectedStat;
    try testing.expectEqual(77, parsed.ppid);
    try testing.expectEqual(300, parsed.cpu_ticks);
    try testing.expectEqual(null, parse_proc_stat("12 (x) S"));
    try testing.expectEqual(1234, parse_proc_statm_resident("9000 1234 300 10 0 800 0\n"));
    try testing.expectEqual(null, parse_proc_statm_resident("9000"));
}

test "process_metrics: samples this process alone on a supported target" {
    switch (builtin.os.tag) {
        .macos, .linux, .windows => {},
        else => return error.SkipZigTest,
    }
    const pid = current_pid();
    try testing.expect(pid != 0);
    const one = sample_one(pid) orelse return error.TestExpectedSample;
    try testing.expect(one.rss_bytes > 0);
    try testing.expectEqual(1, one.process_count);
}
