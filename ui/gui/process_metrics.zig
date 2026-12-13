//! Lightweight native CPU and RSS sampling for the active runner process tree.
//! Uses Darwin `proc_pidinfo` on macOS (zero subprocesses) and safe fallbacks elsewhere.
const std = @import("std");
const builtin = @import("builtin");

pub const Sample = struct {
    pid: u32,
    rss_bytes: u64,
    cpu_time_ns: u64,
    process_count: u32 = 1,
};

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
    const PIDS_MAX: usize = 4096;
    const DESCENDANTS_MAX: usize = 128;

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

/// Samples RSS bytes and cumulative CPU nanoseconds for `pid` (and its runner tree on macOS).
pub fn sample_pid(pid: u32) ?Sample {
    if (pid == 0) return null;
    if (builtin.os.tag == .macos) {
        return Darwin.sample_pid_tree(pid);
    }
    return null;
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
    if (builtin.os.tag == .macos) {
        const self_pid: u32 = @intCast(std.c.getpid());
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
