//! Fake backend child executable used by `backend_child` (L1) tests.
//! Modes are passed in `argv[1]`:
//! - `echo`: echoes stdin lines to stdout (CRLF if prefixed with `CRLF:`; also writes to stderr if
//!   prefixed with `ERR:`), exits 0 on stdin EOF.
//! - `crash_mid_line`: writes one complete line, then a partial line without LF, then exits 7.
//! - `flood [count]`: writes `count` (default 2000) 1 KiB lines to stdout, then exits 0.
//! - `over_16mib`: writes one short line, then writes > 16 MiB without a newline, then sleeps.
//! - `block_stdin`: prints `ready\n`, then sleeps without reading stdin so writes block.
//! - `ignore_stdin_close_group <pidfile>`: forks a sleeping grandchild in the same process group,
//!   writes the grandchild pid to `<pidfile>`, prints `ready\n`, and ignores stdin EOF.
//! - `dump_env [probe1 probe2 probe3]`: prints every environment entry `KEY=VALUE`, then probes
//!   file creation at up to three optional paths and prints `PROBE_<n>=ok|denied`.
//! - `read_probe [path...]`: prints `CWD:<cwd>`, then reads each path and prints
//!   `READ_<n>=ok|denied`.
//! - `connect_probe [socket...]`: connects to each Unix socket and prints `CONNECT_<n>=ok` or
//!   `CONNECT_<n>=denied:<error name>`.

const std = @import("std");
const builtin = @import("builtin");

const Mode = enum {
    echo,
    crash_mid_line,
    flood,
    over_16mib,
    block_stdin,
    ignore_stdin_close_group,
    dump_env,
    read_probe,
    connect_probe,
};

const ECHO_BUF_MAX: usize = 64 * 1024;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) return 2;
    const mode = std.meta.stringToEnum(Mode, args[1]) orelse return 2;

    return switch (mode) {
        .echo => run_echo(io),
        .crash_mid_line => run_crash_mid_line(io),
        .flood => blk: {
            const count = if (args.len >= 3)
                std.fmt.parseInt(u32, args[2], 10) catch 2000
            else
                2000;
            break :blk run_flood(io, count);
        },
        .over_16mib => run_over_16mib(io),
        .block_stdin => run_block_stdin(io),
        .ignore_stdin_close_group => blk: {
            const pid_file = if (args.len >= 3) args[2] else return 2;
            break :blk run_ignore_stdin_close_group(io, pid_file);
        },
        .dump_env => run_dump_env(io, init.environ_map, args[2..]),
        .read_probe => run_read_probe(io, arena, args[2..]),
        .connect_probe => run_connect_probe(io, args[2..]),
    };
}

fn run_echo(io: std.Io) !u8 {
    var in_buf: [ECHO_BUF_MAX]u8 = undefined;
    var in_file = std.Io.File.stdin().reader(io, &in_buf);
    const in = &in_file.interface;

    var out_buf: [16 * 1024]u8 = undefined;
    var out_file = std.Io.File.stdout().writer(io, &out_buf);
    const out = &out_file.interface;

    var err_buf: [16 * 1024]u8 = undefined;
    var err_file = std.Io.File.stderr().writer(io, &err_buf);
    const err_w = &err_file.interface;

    while (true) {
        const raw = (in.takeDelimiter('\n') catch return 1) orelse return 0;
        const line = if (raw.len > 0 and raw[raw.len - 1] == '\r') raw[0 .. raw.len - 1] else raw;
        if (std.mem.startsWith(u8, line, "CRLF:")) {
            try out.print("echo:{s}\r\n", .{line["CRLF:".len..]});
            try out.flush();
        } else if (std.mem.startsWith(u8, line, "ERR:")) {
            try err_w.print("err:{s}\r\n", .{line["ERR:".len..]});
            try err_w.flush();
            try out.print("echo:{s}\n", .{line});
            try out.flush();
        } else {
            try out.print("echo:{s}\n", .{line});
            try out.flush();
        }
    }
}

fn run_crash_mid_line(io: std.Io) !u8 {
    var out_buf: [4096]u8 = undefined;
    var out_file = std.Io.File.stdout().writer(io, &out_buf);
    const out = &out_file.interface;
    try out.writeAll("before-crash\n");
    try out.writeAll("incomplete-line-no-lf");
    try out.flush();
    return 7;
}

fn run_flood(io: std.Io, count: u32) !u8 {
    var out_buf: [64 * 1024]u8 = undefined;
    var out_file = std.Io.File.stdout().writer(io, &out_buf);
    const out = &out_file.interface;

    var payload: [960]u8 = undefined;
    @memset(&payload, 'x');

    var i: u32 = 0;
    while (i < count) : (i += 1) {
        try out.print("line-{d}:{s}\n", .{ i, payload });
    }
    try out.flush();
    return 0;
}

fn run_over_16mib(io: std.Io) !u8 {
    var out_buf: [64 * 1024]u8 = undefined;
    var out_file = std.Io.File.stdout().writer(io, &out_buf);
    const out = &out_file.interface;
    try out.writeAll("ok-before-huge\n");
    try out.flush();

    var chunk: [64 * 1024]u8 = undefined;
    @memset(&chunk, 'a');
    var sent: usize = 0;
    const target: usize = (16 << 20) + 128 * 1024;
    while (sent < target) {
        out.writeAll(&chunk) catch return 0;
        out.flush() catch return 0;
        sent += chunk.len;
    }
    sleep_seconds(io, 10);
    return 0;
}

fn run_block_stdin(io: std.Io) !u8 {
    var out_buf: [1024]u8 = undefined;
    var out_file = std.Io.File.stdout().writer(io, &out_buf);
    const out = &out_file.interface;
    try out.writeAll("ready\n");
    try out.flush();
    // Never read stdin; wait until the parent stops us.
    sleep_seconds(io, 30);
    return 0;
}

fn run_ignore_stdin_close_group(io: std.Io, pid_file: []const u8) !u8 {
    if (builtin.os.tag == .windows) return 1;
    const c = std.c;
    const child_pid = c.fork();
    if (child_pid < 0) return 1;
    if (child_pid == 0) {
        // Grandchild stays in the same process group, holds no inherited stdout/stderr fds.
        _ = c.close(0);
        _ = c.close(1);
        _ = c.close(2);
        var req: c.timespec = .{ .sec = 30, .nsec = 0 };
        var rem: c.timespec = undefined;
        _ = c.nanosleep(&req, &rem);
        c._exit(0);
    }

    var pid_buf: [32]u8 = undefined;
    const pid_text = std.fmt.bufPrint(&pid_buf, "{d}\n", .{child_pid}) catch return 1;
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = pid_file, .data = pid_text }) catch return 1;

    var out_buf: [1024]u8 = undefined;
    var out_file = std.Io.File.stdout().writer(io, &out_buf);
    const out = &out_file.interface;
    try out.writeAll("ready\n");
    try out.flush();

    // Ignore stdin EOF (never exit on close) until killed by process-group SIGKILL.
    sleep_seconds(io, 30);
    return 0;
}

fn run_dump_env(
    io: std.Io,
    env: *const std.process.Environ.Map,
    probes: []const []const u8,
) !u8 {
    var out_buf: [64 * 1024]u8 = undefined;
    var out_file = std.Io.File.stdout().writer(io, &out_buf);
    const out = &out_file.interface;

    var it = env.iterator();
    while (it.next()) |entry| {
        try out.print("ENV:{s}={s}\n", .{ entry.key_ptr.*, entry.value_ptr.* });
    }
    for (probes, 0..) |path, idx| {
        const ok = blk: {
            const probe = std.Io.Dir.WriteFileOptions{ .sub_path = path, .data = "probe" };
            std.Io.Dir.cwd().writeFile(io, probe) catch break :blk false;
            break :blk true;
        };
        try out.print("PROBE_{d}={s}\n", .{ idx, if (ok) "ok" else "denied" });
    }
    try out.flush();
    return 0;
}

fn run_read_probe(io: std.Io, arena: std.mem.Allocator, probes: []const []const u8) !u8 {
    var out_buf: [4096]u8 = undefined;
    var out_file = std.Io.File.stdout().writer(io, &out_buf);
    const out = &out_file.interface;

    const cwd = std.Io.Dir.cwd().realPathFileAlloc(io, ".", arena) catch "?";
    try out.print("CWD:{s}\n", .{cwd});
    for (probes, 0..) |path, idx| {
        const ok = blk: {
            _ = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(4096)) catch
                break :blk false;
            break :blk true;
        };
        try out.print("READ_{d}={s}\n", .{ idx, if (ok) "ok" else "denied" });
    }
    try out.flush();
    return 0;
}

fn run_connect_probe(io: std.Io, sockets: []const []const u8) !u8 {
    var out_buf: [4096]u8 = undefined;
    var out_file = std.Io.File.stdout().writer(io, &out_buf);
    const out = &out_file.interface;
    for (sockets, 0..) |path, idx| {
        const address = try std.Io.net.UnixAddress.init(path);
        if (address.connect(io)) |stream| {
            stream.close(io);
            try out.print("CONNECT_{d}=ok\n", .{idx});
        } else |err| {
            try out.print("CONNECT_{d}=denied:{t}\n", .{ idx, err });
        }
    }
    try out.flush();
    return 0;
}

fn sleep_seconds(io: std.Io, seconds: i64) void {
    io.sleep(std.Io.Duration.fromSeconds(seconds), .awake) catch {};
}
