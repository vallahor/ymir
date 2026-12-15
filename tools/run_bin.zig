//! Dispatches `zig build run -- [gui|tui|server] [args...]` to the installed binary in
//! `zig-out/bin` so GUI, TUI, server, and `libfff_c` always run side by side from one folder.
//! Passing `gui server` (or `server gui`, `tui server`, `server tui`) stops any running host
//! cleanly first so the launched UI connects to the newly compiled `ymir-server`.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Target = enum {
    server,
    tui,
    gui,

    pub fn binary_name(self: Target) []const u8 {
        const ext = if (builtin.os.tag == .windows) ".exe" else "";
        return switch (self) {
            .server => "ymir-server" ++ ext,
            .tui => "ymir" ++ ext,
            .gui => "ymir-gui" ++ ext,
        };
    }
};

pub const Selection = struct {
    target: Target,
    restart_server: bool = false,
    forwarded: []const []const u8,
};

pub fn parse_selection(args: []const []const u8) Selection {
    if (args.len >= 2) {
        const first = std.meta.stringToEnum(Target, args[0]);
        const second = std.meta.stringToEnum(Target, args[1]);
        if (first != null and second != null) {
            if (first.? == .server and second.? != .server) {
                return .{ .target = second.?, .restart_server = true, .forwarded = args[2..] };
            }
            if (second.? == .server and first.? != .server) {
                return .{ .target = first.?, .restart_server = true, .forwarded = args[2..] };
            }
        }
    }
    if (args.len > 0) {
        if (std.meta.stringToEnum(Target, args[0])) |target| {
            return .{ .target = target, .forwarded = args[1..] };
        }
    }
    return .{ .target = .server, .forwarded = args };
}

fn write_stderr(io: Io, msg: []const u8) void {
    var buf: [512]u8 = undefined;
    var w = Io.File.stderr().writer(io, &buf);
    w.interface.writeAll(msg) catch return;
    w.interface.flush() catch return;
}

fn join_bin(arena: Allocator, bin_dir: []const u8, name: []const u8) Allocator.Error![]const u8 {
    const sep: u8 = if (builtin.os.tag == .windows) '\\' else '/';
    const trimmed = std.mem.trimEnd(u8, bin_dir, "/\\");
    return std.fmt.allocPrint(arena, "{s}{c}{s}", .{ trimmed, sep, name });
}

fn host_socket_path(
    arena: Allocator,
    environ_map: *const std.process.Environ.Map,
) Allocator.Error!?[]const u8 {
    if (builtin.os.tag == .windows) return null;
    const state_root = blk: {
        if (environ_map.get("YMIR_STATE_DIR")) |dir| {
            if (dir.len > 0) break :blk dir;
        }
        const home = environ_map.get("HOME") orelse return null;
        if (home.len == 0) return null;
        const trimmed = std.mem.trimEnd(u8, home, "/");
        break :blk try std.fmt.allocPrint(arena, "{s}/.ymir", .{trimmed});
    };
    const trimmed = std.mem.trimEnd(u8, state_root, "/");
    return try std.fmt.allocPrint(arena, "{s}/run/host/server.sock", .{trimmed});
}

const SHUTDOWN_RPC =
    "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\"," ++
    "\"params\":{\"protocol_version\":1}}\n" ++
    "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n" ++
    "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"x-ymir/host/shutdown\"," ++
    "\"params\":{\"close_clients\":false}}\n";

/// Sends a clean `x-ymir/host/shutdown` RPC to any host listening at `socket_path` and waits
/// briefly for the socket to close. Returns true when a running host was asked to stop.
fn stop_host_at_socket(io: Io, socket_path: []const u8) bool {
    if (builtin.os.tag == .windows) return false;
    const address = Io.net.UnixAddress.init(socket_path) catch return false;
    const stream = address.connect(io) catch return false;
    var write_buf: [512]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    writer.interface.writeAll(SHUTDOWN_RPC) catch {
        stream.close(io);
        return false;
    };
    writer.interface.flush() catch {
        stream.close(io);
        return false;
    };
    // Read briefly until the host replies/closes or disconnects.
    var read_buf: [256]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    if (reader.interface.peekGreedy(1)) |_| {} else |err| switch (err) {
        error.EndOfStream, error.ReadFailed => {},
    }
    stream.close(io);

    // Wait up to 3s for the old host to stop listening on the socket.
    for (0..120) |_| {
        const probe = address.connect(io) catch return true;
        probe.close(io);
        io.sleep(.fromMilliseconds(25), .awake) catch break;
    }
    return true;
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const raw_args = try init.minimal.args.toSlice(arena);
    if (raw_args.len < 2) {
        write_stderr(io, "run_bin: missing install bin directory\n");
        return 2;
    }

    const bin_dir = raw_args[1];
    const selection = parse_selection(raw_args[2..]);
    const exe_path = try join_bin(arena, bin_dir, selection.target.binary_name());

    Io.Dir.cwd().access(io, exe_path, .{}) catch |err| switch (err) {
        error.FileNotFound => {
            const msg = try std.fmt.allocPrint(
                arena,
                "run_bin: {s} is not installed (check -Dui=tui|gui|both)\n",
                .{exe_path},
            );
            write_stderr(io, msg);
            return 1;
        },
        else => {},
    };

    if (selection.restart_server) {
        const server_path = try join_bin(arena, bin_dir, Target.server.binary_name());
        Io.Dir.cwd().access(io, server_path, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                const msg = try std.fmt.allocPrint(
                    arena,
                    "run_bin: {s} is not installed\n",
                    .{server_path},
                );
                write_stderr(io, msg);
                return 1;
            },
            else => {},
        };
        const HostModeEnv = enum { shared, ephemeral };
        const SharedFlag = enum { @"--shared-host" };
        var want_shared = false;
        if (init.environ_map.get("YMIR_HOST_MODE")) |mode| {
            if (std.meta.stringToEnum(HostModeEnv, mode) == .shared) want_shared = true;
        }
        for (selection.forwarded) |arg| {
            if (std.meta.stringToEnum(SharedFlag, arg) == .@"--shared-host") want_shared = true;
        }
        if (want_shared) {
            if (try host_socket_path(arena, init.environ_map)) |sock| {
                if (stop_host_at_socket(io, sock)) {
                    write_stderr(
                        io,
                        "run_bin: stopped running shared ymir-server host to launch new build\n",
                    );
                }
            }
        }
    }
    const argv = try arena.alloc([]const u8, 1 + selection.forwarded.len);
    argv[0] = exe_path;
    @memcpy(argv[1..], selection.forwarded);

    var child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    }) catch |err| {
        const msg = try std.fmt.allocPrint(
            arena,
            "run_bin: failed to start {s}: {t}\n",
            .{ exe_path, err },
        );
        write_stderr(io, msg);
        return 1;
    };

    const term = child.wait(io) catch |err| {
        const msg = try std.fmt.allocPrint(
            arena,
            "run_bin: wait failed for {s}: {t}\n",
            .{ exe_path, err },
        );
        write_stderr(io, msg);
        return 1;
    };

    return switch (term) {
        .exited => |code| code,
        .signal => |sig| 128 +% @as(u8, @truncate(@backingInt(sig))),
        else => 1,
    };
}

test "run_bin: parse_selection routes gui, tui, server, combo pairs, and default flags" {
    const t = std.testing;
    const gui_sel = parse_selection(&.{ "gui", "--help" });
    try t.expectEqual(Target.gui, gui_sel.target);
    try t.expect(!gui_sel.restart_server);
    try t.expectEqual(@as(usize, 1), gui_sel.forwarded.len);
    try t.expectEqualStrings("--help", gui_sel.forwarded[0]);

    const gui_srv = parse_selection(&.{ "gui", "server", "/repo" });
    try t.expectEqual(Target.gui, gui_srv.target);
    try t.expect(gui_srv.restart_server);
    try t.expectEqual(@as(usize, 1), gui_srv.forwarded.len);
    try t.expectEqualStrings("/repo", gui_srv.forwarded[0]);

    const srv_gui = parse_selection(&.{ "server", "gui", "-c" });
    try t.expectEqual(Target.gui, srv_gui.target);
    try t.expect(srv_gui.restart_server);
    try t.expectEqual(@as(usize, 1), srv_gui.forwarded.len);
    try t.expectEqualStrings("-c", srv_gui.forwarded[0]);

    const tui_srv = parse_selection(&.{ "tui", "server" });
    try t.expectEqual(Target.tui, tui_srv.target);
    try t.expect(tui_srv.restart_server);
    try t.expectEqual(@as(usize, 0), tui_srv.forwarded.len);

    const srv_tui = parse_selection(&.{ "server", "tui", "/repo" });
    try t.expectEqual(Target.tui, srv_tui.target);
    try t.expect(srv_tui.restart_server);
    try t.expectEqual(@as(usize, 1), srv_tui.forwarded.len);
    try t.expectEqualStrings("/repo", srv_tui.forwarded[0]);

    const tui_sel = parse_selection(&.{ "tui", "/repo" });
    try t.expectEqual(Target.tui, tui_sel.target);
    try t.expect(!tui_sel.restart_server);
    try t.expectEqual(@as(usize, 1), tui_sel.forwarded.len);
    try t.expectEqualStrings("/repo", tui_sel.forwarded[0]);

    const srv_sel = parse_selection(&.{ "server", "--version" });
    try t.expectEqual(Target.server, srv_sel.target);
    try t.expect(!srv_sel.restart_server);
    try t.expectEqual(@as(usize, 1), srv_sel.forwarded.len);
    try t.expectEqualStrings("--version", srv_sel.forwarded[0]);

    const bare_sel = parse_selection(&.{"--version"});
    try t.expectEqual(Target.server, bare_sel.target);
    try t.expect(!bare_sel.restart_server);
    try t.expectEqual(@as(usize, 1), bare_sel.forwarded.len);
    try t.expectEqualStrings("--version", bare_sel.forwarded[0]);

    const empty_sel = parse_selection(&.{});
    try t.expectEqual(Target.server, empty_sel.target);
    try t.expect(!empty_sel.restart_server);
    try t.expectEqual(@as(usize, 0), empty_sel.forwarded.len);
}

test "run_bin: stop_host_at_socket sends initialize and x-ymir/host/shutdown" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    const io = t.io;
    var random: [4]u8 = undefined;
    io.random(&random);
    var path_buf: [64]u8 = undefined;
    const sock = try std.fmt.bufPrint(
        &path_buf,
        "/tmp/yrb_{x:0>8}.sock",
        .{std.mem.readInt(u32, &random, .little)},
    );
    defer Io.Dir.cwd().deleteFile(io, sock) catch |err| switch (err) {
        error.FileNotFound => {},
        else => std.log.warn("run_bin test socket cleanup: {t}", .{err}),
    };
    const address: Io.net.UnixAddress = try .init(sock);
    var server = try address.listen(io, .{});
    var server_open = true;
    defer if (server_open) server.deinit(io);

    const State = struct {
        server: *Io.net.Server,
        server_open: *bool,
        got_shutdown: bool = false,
        fn accept_and_close(self: *@This(), thread_io: Io) void {
            var peer = self.server.accept(thread_io) catch return;
            defer peer.close(thread_io);
            var buf: [1024]u8 = undefined;
            var reader = peer.reader(thread_io, &buf);
            var total: usize = 0;
            var collected: [1024]u8 = undefined;
            while (total < collected.len) {
                const slice = reader.interface.peekGreedy(1) catch break;
                const take = @min(slice.len, collected.len - total);
                @memcpy(collected[total..][0..take], slice[0..take]);
                total += take;
                reader.interface.toss(take);
                if (std.mem.find(u8, collected[0..total], "x-ymir/host/shutdown") != null) {
                    self.got_shutdown = true;
                    break;
                }
            }
            var wbuf: [128]u8 = undefined;
            var writer = peer.writer(thread_io, &wbuf);
            const reply = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"ok\":true}}\n";
            writer.interface.writeAll(reply) catch |err| {
                std.log.warn("run_bin test reply write: {t}", .{err});
            };
            writer.interface.flush() catch |err| {
                std.log.warn("run_bin test reply flush: {t}", .{err});
            };
            self.server.deinit(thread_io);
            self.server_open.* = false;
        }
    };
    var state: State = .{ .server = &server, .server_open = &server_open };
    const th = try std.Thread.spawn(.{}, State.accept_and_close, .{ &state, io });
    const stopped = stop_host_at_socket(io, sock);
    th.join();
    try t.expect(stopped);
    try t.expect(state.got_shutdown);
}
