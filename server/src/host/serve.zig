//! `ymir-server --host [--listen unix:DIR] [--project ROOT]... [--state DIR]`: the host
//! process. It prints `ready unix:DIR/server.sock` when the socket listens, and stops cleanly
//! (exit 0) on SIGTERM or SIGINT. Without `--listen` the socket folder is `STATE/run/host`.
//! The host outlives the client that started it, so it watches no owner; it stops the same
//! way when a test harness (`lifeline.HARNESS_ENV`) is gone. Its runners end with it: it is
//! their `lifeline.OWNER_ENV`.

const std = @import("std");
const builtin = @import("builtin");
const host = @import("host.zig");
const runners = @import("runners.zig");
const paths = @import("../platform/paths.zig");
const runner_module = @import("../runner/runner.zig");
const project = @import("../platform/project.zig");
const lifeline = @import("../platform/lifeline.zig");
const spill = @import("../harness/spill.zig");
const unix_socket = @import("../loop/root.zig").unix_socket;
const WriterLock = @import("../session/lock.zig").WriterLock;
const SystemClock = @import("../clock.zig").SystemClock;

pub const USAGE =
    "usage: ymir-server --host [--listen unix:DIR] [--project DIR]... [--state DIR] " ++
    "[--runner-bin PATH] [--exit-with-parent] [--exit-when-empty] [--ephemeral]\n";
pub const RUNNER_BIN_ENV = "YMIR_RUNNER_BIN";
const EPHEMERAL_PRUNE_MAX: u32 = 64;
const IDLE_ENV = "YMIR_HOST_RUNNER_IDLE_S";
const OUT_LIMIT_ENV = "YMIR_HOST_OUT_LIMIT";
const ENV_MAX = 4096;

/// The bench's variables: each changes what every session of this host does (tools mode,
/// codemode stream, explore and outcome pieces, fold trigger) or writes bench files. A shell
/// that keeps one set passes it to every server it starts, so the host names them at its start.
const BENCH_ENV = [_][]const u8{
    "YMIR_TOOLS",
    "YMIR_CODEMODE_STREAM",
    "YMIR_EXPLORE",
    "YMIR_OUTCOME",
    "CTX_AT",
    "YMIR_RUN_STATS",
    "YMIR_CALL_BODY",
    "YMIR_HTTP_LOG",
};
/// Bytes of one value the warning shows at most.
const BENCH_VALUE_BYTES_MAX = 80;
const BENCH_HEAD = "ymir-server --host: warning: bench variables set:";
const BENCH_TAIL = "; every session of this host runs with them\n";

/// Writes one warning line that names each bench variable set in `env` with its value (cut at
/// BENCH_VALUE_BYTES_MAX). Nothing when none is set.
fn write_bench_env(
    w: *std.Io.Writer,
    env: *const std.process.Environ.Map,
) std.Io.Writer.Error!void {
    var count: u32 = 0;
    for (BENCH_ENV) |name| {
        const value = env.get(name) orelse continue;
        try w.writeAll(if (count == 0) BENCH_HEAD else ",");
        try w.print(" {s}=", .{name});
        // A control byte would break the one line.
        for (value[0..@min(value.len, BENCH_VALUE_BYTES_MAX)]) |byte| {
            try w.writeByte(if (byte < ' ' or byte == 0x7f) '?' else byte);
        }
        count += 1;
    }
    if (count > 0) try w.writeAll(BENCH_TAIL);
}

const ReadyContext = struct { out: *std.Io.Writer };

fn on_ready(context: ?*anyopaque, socket_path: []const u8) void {
    const ready: *ReadyContext = @ptrCast(@alignCast(context.?));
    // The ready line is the report to the parent: a failed write has nowhere else to go.
    ready.out.print(
        "ready {s}:{s}\n",
        .{ host.transport.scheme, socket_path },
    ) catch |err| switch (err) {
        error.WriteFailed => return,
    };
    ready.out.flush() catch |err| switch (err) {
        error.WriteFailed => {},
    };
}

fn on_signal(_: std.posix.SIG) callconv(.c) void {
    host.request_stop();
}

fn on_console_signal(_: u32) callconv(host.transport.console_call) c_int {
    host.request_stop();
    return 1;
}

/// The options of `--host`. `--exit-with-parent`, `--exit-when-empty`, and `--ephemeral` take no
/// value.
const Flag = enum {
    @"--listen",
    @"--project",
    @"--state",
    @"--runner-bin",
    @"--exit-with-parent",
    @"--exit-when-empty",
    @"--ephemeral",
};

const Options = struct {
    listen: ?[]const u8,
    state: ?[]const u8,
    runner_bin: ?[]const u8 = null,
    roots: std.ArrayList([]const u8),
    exit_with_parent: bool = false,
    exit_when_empty: bool = false,
    ephemeral: bool = false,
};

pub const ParseError = std.Io.Writer.Error || std.mem.Allocator.Error;

pub fn parse(
    arena: std.mem.Allocator,
    args: []const []const u8,
    err_out: *std.Io.Writer,
) ParseError!?Options {
    var listen: ?[]const u8 = null;
    var state: ?[]const u8 = null;
    var runner_bin: ?[]const u8 = null;
    var roots: std.ArrayList([]const u8) = .empty;
    var exit_with_parent = false;
    var exit_when_empty = false;
    var ephemeral = false;
    var index: usize = 0;
    while (index < args.len) {
        const flag = std.meta.stringToEnum(Flag, args[index]) orelse {
            try err_out.writeAll(USAGE);
            return null;
        };
        if (flag == .@"--exit-with-parent") {
            exit_with_parent = true;
            index += 1;
            continue;
        }
        if (flag == .@"--exit-when-empty") {
            exit_when_empty = true;
            index += 1;
            continue;
        }
        if (flag == .@"--ephemeral") {
            ephemeral = true;
            index += 1;
            continue;
        }
        if (index + 1 >= args.len) {
            try err_out.writeAll(USAGE);
            return null;
        }
        const value = args[index + 1];
        index += 2;
        switch (flag) {
            .@"--exit-with-parent", .@"--exit-when-empty", .@"--ephemeral" => unreachable,
            .@"--listen" => {
                if (!std.mem.startsWith(u8, value, "unix:") or value.len == "unix:".len) {
                    try err_out.writeAll("ymir-server --host: --listen takes unix:DIR\n");
                    return null;
                }
                listen = value["unix:".len..];
            },
            .@"--project" => {
                if (roots.items.len >= host.PROJECTS_MAX) {
                    try err_out.writeAll("ymir-server --host: too many projects\n");
                    return null;
                }
                try roots.append(arena, value);
            },
            .@"--state" => state = value,
            .@"--runner-bin" => {
                if (value.len == 0) {
                    try err_out.writeAll(
                        "ymir-server --host: --runner-bin takes a non-empty path\n",
                    );
                    return null;
                }
                runner_bin = value;
            },
        }
    }

    return .{
        .listen = listen,
        .state = state,
        .runner_bin = runner_bin,
        .roots = roots,
        .exit_with_parent = exit_with_parent,
        .exit_when_empty = exit_when_empty,
        .ephemeral = ephemeral,
    };
}

/// Opportunistically deletes dead, unlocked ephemeral host directories under `ephemeral_root`.
fn prune_stale_ephemeral_dirs(
    gpa: std.mem.Allocator,
    io: std.Io,
    os: paths.Os,
    ephemeral_root: []const u8,
) void {
    var dir = std.Io.Dir.cwd().openDir(io, ephemeral_root, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    var checked: u32 = 0;
    while (checked < EPHEMERAL_PRUNE_MAX) : (checked += 1) {
        const entry = (it.next(io) catch break) orelse break;
        if (entry.kind != .directory) continue;
        const child = paths.join(gpa, os, &.{ ephemeral_root, entry.name }) catch continue;
        defer gpa.free(child);
        const lock_path = paths.join(gpa, os, &.{ child, host.STATE_LOCK_FILE }) catch continue;
        defer gpa.free(lock_path);
        var lock = WriterLock.acquire_file(gpa, lock_path) catch continue;
        lock.release();
        std.Io.Dir.cwd().deleteTree(io, child) catch |err| {
            std.log.debug("host serve: stale ephemeral dir prune skipped: {t}", .{err});
        };
    }
}

/// Builds a unique per-instance socket folder for `--ephemeral`, falling back to `temp_dir` if
/// `<state>/run/h/<pid>-<hex>/server.sock` would exceed the Unix socket path limit.
fn ephemeral_listen_dir(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    os: paths.Os,
    state_root: []const u8,
    temp_dir: ?[]const u8,
) ![]const u8 {
    const pid: i64 = if (builtin.os.tag == .windows) 0 else std.c.getpid();
    var rand_bytes: [2]u8 = undefined;
    io.random(&rand_bytes);
    const tag = std.mem.readInt(u16, &rand_bytes, .big);
    const leaf = try arena.print("{d}-{x:0>4}", .{ pid, tag });
    const base = try paths.join(arena, os, &.{ state_root, "run", "h" });
    prune_stale_ephemeral_dirs(gpa, io, os, base);
    const primary = try paths.join(arena, os, &.{ base, leaf });
    if (host.transport.is_windows) return primary;
    const primary_sock = try paths.join(arena, os, &.{ primary, host.SOCKET_FILE });
    if (unix_socket.check_path(primary_sock)) |_| {
        return primary;
    } else |_| {}
    const fallback_base = temp_dir orelse "/tmp";
    const fallback_leaf = try arena.print("ymir-h-{s}", .{leaf});
    return try paths.join(arena, os, &.{ fallback_base, fallback_leaf });
}

/// Configured dynamic runner binary path: `--runner-bin` takes precedence over `YMIR_RUNNER_BIN`.
/// Empty or unset returns null (the host falls back to its own executable).
fn configured_runner_bin(
    flag: ?[]const u8,
    env: *const std.process.Environ.Map,
) ?[]const u8 {
    if (flag) |value| if (value.len > 0) return value;
    if (env.get(RUNNER_BIN_ENV)) |value| if (value.len > 0) return value;
    return null;
}

/// Runs the host until a stop signal. `args` follow `--host`. Returns the exit code.
pub fn run(
    init: std.process.Init,
    args: []const []const u8,
    out: *std.Io.Writer,
    err_out: *std.Io.Writer,
) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    const os = paths.Os.native;
    const options = (try parse(arena, args, err_out)) orelse return 2;
    const listen = options.listen;
    const state = options.state;
    const roots = options.roots;

    try write_bench_env(err_out, init.environ_map);
    try err_out.flush();
    const current = paths.real_path(arena, io, ".") catch {
        try err_out.writeAll("ymir-server --host: no working folder\n");
        return 1;
    };
    const folders = paths.native_folders(arena, init.environ_map) catch {
        try err_out.writeAll("ymir-server --host: no home folder\n");
        return 1;
    };
    var layout = paths.state_layout(
        gpa,
        os,
        folders,
        paths.state_override(state, init.environ_map),
        current,
    ) catch |err| {
        const msg = if (err == error.RealUserStateInTest)
            "ymir-server --host: refusing real user state folder under test harness\n"
        else
            "ymir-server --host: no state folder\n";
        try err_out.writeAll(msg);
        return 1;
    };
    defer layout.deinit(gpa);
    const temp_opt: ?[]const u8 =
        paths.temp_folder(arena, os, init.environ_map, folders) catch null;
    const listen_dir = if (listen) |dir|
        try paths.absolute(arena, os, current, dir)
    else if (options.ephemeral)
        try ephemeral_listen_dir(gpa, arena, io, os, layout.root, temp_opt)
    else
        try paths.join(arena, os, &.{ layout.root, "run", "host" });
    const records_dir = try paths.join(arena, os, &.{ listen_dir, "procs" });
    // The spill folders of sessions not used for SPILL_DAYS go. No temp folder: nothing spills.
    if (temp_opt) |temp| {
        const root = try spill.root_of(arena, io, init.environ_map, temp);
        _ = spill.prune(io, root, std.Io.Timestamp.now(io, .real));
    }
    const home_real = paths.real_path(arena, io, folders.home) catch folders.home;
    const state_real = paths.real_path(arena, io, layout.root) catch layout.root;

    var projects: std.ArrayList(host.ProjectRoot) = .empty;
    for (roots.items) |root| {
        const resolved = project.resolve(arena, io, root, true) catch |err| {
            const why = if (err == error.ReadOnly)
                "the project folder is read-only"
            else
                "not a project folder";
            try err_out.print("ymir-server --host: {s}: {s}\n", .{ root, why });
            return 1;
        };
        project.check_root(resolved.root, home_real, state_real) catch |refusal| switch (refusal) {
            error.HomeFolder, error.StateFolder => {
                try err_out.print(
                    "ymir-server --host: {s}: a project may not be the home or state folder\n",
                    .{root},
                );
                return 1;
            },
        };
        try projects.append(
            arena,
            .{ .id = try arena.dupe(u8, &resolved.id), .root = resolved.root },
        );
    }

    const exe = std.process.executablePathAlloc(io, arena) catch {
        try err_out.writeAll("ymir-server --host: cannot find its own executable\n");
        return 1;
    };
    var env: std.ArrayList([]const u8) = .empty;
    var iterator = init.environ_map.iterator();
    while (iterator.next()) |entry| {
        if (env.items.len >= ENV_MAX - 3) break;
        if (std.mem.eql(u8, entry.key_ptr.*, lifeline.OWNER_ENV)) continue;
        if (std.mem.eql(u8, entry.key_ptr.*, host.records.groups.ENV)) continue;
        try env.append(arena, try arena.print("{s}={s}", .{ entry.key_ptr.*, entry.value_ptr.* }));
    }
    try env.append(arena, try arena.print("{s}={s}", .{ host.records.groups.ENV, records_dir }));
    if (try state_db_entry(arena, init.environ_map, layout.root)) |entry|
        try env.append(arena, entry);
    if (lifeline.self(io)) |me| {
        var ident_buffer: [lifeline.IDENT_BYTES_MAX]u8 = undefined;
        try env.append(arena, try arena.print(
            "{s}={s}",
            .{ lifeline.OWNER_ENV, me.write(&ident_buffer) },
        ));
    }
    // Keep any symlink un-resolved so each runner/subagent spawn resolves the latest target.
    const raw_runner_bin = configured_runner_bin(options.runner_bin, init.environ_map);
    const runner_bin: []const u8 = if (raw_runner_bin) |raw|
        try paths.absolute(arena, os, current, raw)
    else
        "";
    var starter: runners.ProcessStarter = .{
        .exe = exe,
        .runner_bin = runner_bin,
        .env = env.items,
        .log_dir = listen_dir,
        .state = if (paths.state_override(state, init.environ_map) != null) layout.root else "",
    };

    var idle_ns: u64 = runners.IDLE_EXIT_NS;
    if (init.environ_map.get(IDLE_ENV)) |text| {
        if (std.fmt.parseInt(u32, text, 10)) |seconds| {
            if (seconds > 0) idle_ns = @as(u64, seconds) * std.time.ns_per_s;
        } else |_| {}
    }
    var out_limit: u32 = host.frame.OUTPUT_BYTES_MAX;
    if (init.environ_map.get(OUT_LIMIT_ENV)) |text| {
        if (std.fmt.parseInt(u32, text, 10)) |bytes| {
            if (bytes > 0) out_limit = bytes;
        } else |_| {}
    }

    host.transport.install_stop(on_signal, on_console_signal) catch {
        try err_out.writeAll("ymir-server --host: cannot install the stop handler\n");
        return 1;
    };
    defer host.transport.remove_stop(on_console_signal);
    lifeline.watch(io, lifeline.owners_of(io, init.environ_map, false), host.request_stop) catch {
        try err_out.writeAll("ymir-server --host: cannot start the lifeline thread\n");
        return 1;
    };
    if (options.exit_with_parent) {
        lifeline.watch_stdin(io, host.request_stop) catch {
            try err_out.writeAll("ymir-server --host: cannot start the lifeline thread\n");
            return 1;
        };
    }
    var system_clock: SystemClock = .init(io);
    var ready: ReadyContext = .{ .out = out };
    return host.run(gpa, io, .{
        .listen_dir = listen_dir,
        .scope = if (options.ephemeral) .ephemeral else .shared,
        .projects = projects.items,
        .starter = starter.starter(),
        .provider_usage = true,
        .clock = system_clock.clock(),
        .build = @import("build_options").build_id,
        .home = home_real,
        .state_root = state_real,
        .settings_file = layout.settings_file,
        .user = init.environ_map.get("USER") orelse "local",
        .out_limit = out_limit,
        .idle_exit_ns = idle_ns,
        .empty_exit_ns = if (options.exit_when_empty) host.EMPTY_EXIT_GRACE_NS else 0,
        .records_dir = records_dir,
        .ready = on_ready,
        .ready_context = &ready,
        .subagent_exe = exe,
        .runner_bin = runner_bin,
        .subagent_env = env.items,
        .state_dir = starter.state,
    });
}

test "host serve: a bench variable at the start gives one warning line; none gives nothing" {
    const testing = std.testing;
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try env.put("YMIR_STATE_DIR", "/s");
    try write_bench_env(&out.writer, &env);
    try testing.expectEqualStrings("", out.written());
    try env.put("YMIR_TOOLS", "codemode");
    try write_bench_env(&out.writer, &env);
    const one = BENCH_HEAD ++ " YMIR_TOOLS=codemode" ++ BENCH_TAIL;
    try testing.expectEqualStrings(one, out.written());
    out.clearRetainingCapacity();
    try env.put("CTX_AT", "24\n000");
    const long: [100]u8 = @splat('x');
    const kept: [77]u8 = @splat('x');
    try env.put("YMIR_RUN_STATS", "/w/" ++ long);
    try write_bench_env(&out.writer, &env);
    const line = BENCH_HEAD ++ " YMIR_TOOLS=codemode, CTX_AT=24?000, YMIR_RUN_STATS=/w/" ++
        kept ++ BENCH_TAIL;
    try testing.expectEqualStrings(line, out.written());
}
test "host serve: parse accepts --exit-when-empty and --ephemeral" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var err_buf: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err_buf.deinit();
    const parsed = (try parse(
        arena_state.allocator(),
        &.{ "--exit-when-empty", "--ephemeral", "--state", "/tmp/st" },
        &err_buf.writer,
    )) orelse return error.TestUnexpectedResult;
    try testing.expect(parsed.exit_when_empty);
    try testing.expect(parsed.ephemeral);
    try testing.expectEqualStrings("/tmp/st", parsed.state.?);
}

/// The YMIR_STATE_DB entry of the runners and subagents the host starts: none when the host got
/// one (it passes on), else `{"db":"<state>/ymir.db"}`, the form the reference app gives its
/// sessions (src/gui/app_context_settings.odin:22). A runner without it refuses a global
/// settings/write; the global file stays the state layout's settings.json.
fn state_db_entry(
    arena: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    state_root: []const u8,
) error{OutOfMemory}!?[]const u8 {
    if (environ.get(paths.STATE_DB_ENV)) |value| if (value.len > 0) return null;
    const db = try std.fs.path.join(arena, &.{ state_root, "ymir.db" });
    return try arena.print("{s}={{\"db\":{f}}}", .{ paths.STATE_DB_ENV, std.json.fmt(db, .{}) });
}

// no reference test: git grep -n YMIR_STATE_DB a0301b53d -- src/host (none: the reference
// host passes on its own env; the value form is src/gui/app_context_settings.odin:22)
test "host serve: runners get YMIR_STATE_DB beside the state folder unless the host has one" {
    const testing = std.testing;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    const made = (try state_db_entry(arena, &env, "/s/\"q\"")).?;
    try testing.expectEqualStrings("YMIR_STATE_DB={\"db\":\"/s/\\\"q\\\"/ymir.db\"}", made);
    try testing.expect(try runner_module.names_state_db(arena, made["YMIR_STATE_DB=".len..]));
    try env.put("YMIR_STATE_DB", "{\"db\":\"/app/ymir.db\"}");
    try testing.expectEqual(null, try state_db_entry(arena, &env, "/s"));
}

test "host flags: --exit-with-parent parses alongside value flags" {
    const testing = std.testing;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var err_out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err_out.deinit();

    const default_opts = (try parse(arena, &.{ "--project", "/p" }, &err_out.writer)).?;
    try testing.expect(!default_opts.exit_with_parent);
    try testing.expectEqual(@as(usize, 1), default_opts.roots.items.len);

    const bound = (try parse(
        arena,
        &.{ "--exit-with-parent", "--project", "/p", "--state", "/s" },
        &err_out.writer,
    )).?;
    try testing.expect(bound.exit_with_parent);
    try testing.expectEqualStrings("/s", bound.state.?);
    try testing.expectEqual(@as(usize, 1), bound.roots.items.len);
    try testing.expectEqualStrings("", err_out.written());

    try testing.expectEqual(
        null,
        try parse(arena, &.{ "--exit-with-parent", "--project" }, &err_out.writer),
    );
}
test "host flags: --runner-bin parsing and YMIR_RUNNER_BIN precedence" {
    const testing = std.testing;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var err_out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err_out.deinit();

    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();

    // Neither flag nor env: unset (falls back to self.exe).
    const plain = (try parse(arena, &.{ "--project", "/p" }, &err_out.writer)).?;
    try testing.expectEqual(@as(?[]const u8, null), plain.runner_bin);
    try testing.expectEqual(@as(?[]const u8, null), configured_runner_bin(plain.runner_bin, &env));

    // Env alone sets the runner binary.
    try env.put(RUNNER_BIN_ENV, "/cache/current/ymir-server");
    try testing.expectEqualStrings(
        "/cache/current/ymir-server",
        configured_runner_bin(plain.runner_bin, &env).?,
    );

    // Explicit --runner-bin flag takes precedence over YMIR_RUNNER_BIN.
    const with_flag = (try parse(
        arena,
        &.{ "--project", "/p", "--runner-bin", "/override/ymir-server" },
        &err_out.writer,
    )).?;
    try testing.expectEqualStrings("/override/ymir-server", with_flag.runner_bin.?);
    try testing.expectEqualStrings(
        "/override/ymir-server",
        configured_runner_bin(with_flag.runner_bin, &env).?,
    );
    try testing.expectEqualStrings("", err_out.written());

    // Missing value or empty value fails cleanly.
    try testing.expectEqual(null, try parse(arena, &.{"--runner-bin"}, &err_out.writer));
    err_out.clearRetainingCapacity();
    try testing.expectEqual(null, try parse(arena, &.{ "--runner-bin", "" }, &err_out.writer));
    try testing.expect(std.mem.find(u8, err_out.written(), "non-empty") != null);
}
