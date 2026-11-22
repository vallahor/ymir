//! The app screen in a pseudo terminal: ymir-tui against a real host (`ymir_client.fixture`)
//! with the fake provider. The test starts ymir-tui in its own session, with the pseudo
//! terminal as its controlling terminal, as a shell does; it reads the screen through the
//! terminal model of libghostty-vt.

const std = @import("std");
const builtin = @import("builtin");
const vt = @import("ghostty-vt");
const ymir_client = @import("ymir_client");
const test_options = @import("test_options");
const tty_test = @import("tty_test.zig");

const testing = std.testing;
const posix = std.posix;
const c = std.c;
const Client = ymir_client.Client;
const Fixture = ymir_client.fixture.Fixture;
const Pty = tty_test.Pty;

const TIMEOUT_MS = ymir_client.fixture.TIMEOUT_MS;
const COLUMNS = 120;
const ROWS = 40;
const POLL_MS = 10;
const POLLS_MAX = TIMEOUT_MS / POLL_MS;
const READ_BYTES_MAX = 64 << 10;
/// The reads of one pump: the program writes less than this many full chunks between polls.
const READS_MAX = 64;
const TAIL_BYTES_MAX = 256;
const PATH_BYTES_MAX = 1024;
/// TIOCSCTTY: the std constants of macOS do not have it.
const SET_CONTROLLING_TERMINAL: u32 = if (builtin.os.tag.isDarwin()) 0x20007461 else 0x540E;
const LEAVE_ALTERNATE_SCREEN = "\x1b[?1049l";

/// What SIGHUP does in ymir-tui: the default (the restore, then the end by the signal), or
/// nothing, as under nohup, so the end of the terminal reaches the program as the end of its
/// input.
const Hangup = enum { default, ignored };

/// ymir-tui in its own session, with the pseudo terminal as its controlling terminal.
const Tui = struct {
    pid: posix.pid_t,
    ended: bool = false,
    status: u32 = 0,

    /// `tui_path`: the ymir-tui binary; it starts the server next to it when no host listens.
    /// `state_dir`: its YMIR_STATE_DIR, where it looks for the host's socket.
    fn start(pty: *const Pty, fixture: *const Fixture, tui_path: []const u8, state_dir: []const u8, hangup: Hangup) !Tui {
        // The child gets everything ready before the fork: after it, the child calls only
        // async-signal-safe functions, then exec.
        var tui_buffer: [PATH_BYTES_MAX]u8 = undefined;
        const tui_len = try std.Io.Dir.cwd().realPathFile(testing.io, tui_path, &tui_buffer);
        var program_buffer: [PATH_BYTES_MAX]u8 = undefined;
        const program = try std.mem.printSentinel(&program_buffer, "{s}", .{tui_buffer[0..tui_len]}, 0);
        var project_buffer: [PATH_BYTES_MAX]u8 = undefined;
        const project = try std.mem.printSentinel(&project_buffer, "{s}", .{fixture.project()}, 0);
        var home_buffer: [PATH_BYTES_MAX]u8 = undefined;
        const home = try std.mem.printSentinel(&home_buffer, "HOME={s}/h", .{fixture.root()}, 0);
        var state_buffer: [PATH_BYTES_MAX]u8 = undefined;
        const state = try std.mem.printSentinel(&state_buffer, "YMIR_STATE_DIR={s}", .{state_dir}, 0);
        const argv = [_:null]?[*:0]const u8{program.ptr};
        const envp = [_:null]?[*:0]const u8{ home.ptr, state.ptr, "PATH=/usr/bin:/bin", "TERM=xterm-256color" };
        const terminal = pty.path();
        const pid = c.fork();
        if (pid < 0) return error.ForkFailed;
        if (pid == 0) run_child(pty, terminal, project, &argv, &envp, hangup);
        return .{ .pid = pid };
    }

    /// True when the program ended; then `term` gives how.
    fn poll_end(tui: *Tui) bool {
        if (tui.ended) return true;
        var status: c_int = 0;
        if (c.waitpid(tui.pid, &status, c.W.NOHANG) != tui.pid) return false;
        tui.status = @bitCast(status);
        tui.ended = true;
        return true;
    }

    fn term(tui: *const Tui) std.process.Child.Term {
        if (c.W.IFEXITED(tui.status)) return .{ .exited = c.W.EXITSTATUS(tui.status) };
        if (c.W.IFSIGNALED(tui.status)) return .{ .signal = c.W.TERMSIG(tui.status) };
        return .{ .unknown = tui.status };
    }

    /// Ends a program the test left running.
    fn stop(tui: *Tui) void {
        if (tui.ended) return;
        _ = c.kill(tui.pid, .KILL);
        var status: c_int = 0;
        _ = c.waitpid(tui.pid, &status, 0);
        tui.ended = true;
    }
};

/// The child side of the fork: a new session, the terminal as its controlling terminal and as
/// its standard files, the project as its working folder, then ymir-tui.
fn run_child(
    pty: *const Pty,
    terminal: [:0]const u8,
    project: [:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    hangup: Hangup,
) noreturn {
    // The master side must close in the test alone, or the program never reads the end.
    _ = c.close(pty.master);
    _ = c.close(pty.slave);
    if (c.setsid() < 0) c._exit(120);
    switch (hangup) {
        .default => {},
        .ignored => {
            const action: posix.Sigaction = .{
                .handler = .{ .handler = posix.SIG.IGN },
                .mask = posix.sigemptyset(),
                .flags = 0,
            };
            posix.sigaction(.HUP, &action, null);
        },
    }
    const fd = c.open(terminal, .{ .ACCMODE = .RDWR });
    if (fd < 0) c._exit(121);
    if (c.ioctl(fd, @bitCast(SET_CONTROLLING_TERMINAL), @as(c_int, 0)) != 0) c._exit(122);
    for (0..3) |target| {
        if (c.dup2(fd, @intCast(target)) < 0) c._exit(123);
    }
    if (fd > 2) _ = c.close(fd);
    if (c.chdir(project) != 0) c._exit(124);
    _ = c.execve(argv[0].?, argv, envp);
    c._exit(127);
}

/// The terminal model the program's output goes to, and the last bytes of that output.
const Screen = struct {
    terminal: vt.Terminal,
    tail: [TAIL_BYTES_MAX]u8 = undefined,
    tail_len: usize = 0,

    /// Reads what the program wrote into the model; it keeps the last bytes.
    fn pump(screen: *Screen, master: posix.fd_t, stream: anytype) void {
        var chunk: [READ_BYTES_MAX]u8 = undefined;
        for (0..READS_MAX) |_| {
            const count = c.read(master, &chunk, chunk.len);
            if (count <= 0) return;
            const bytes = chunk[0..@intCast(count)];
            // The leave sequence starts with CAN, which the model logs as a warning: it only
            // ends a sequence a write cut, and ymir-tui's writes end whole.
            var parts = std.mem.splitScalar(u8, bytes, 0x18);
            while (parts.next()) |part| stream.nextSlice(part);
            screen.keep_tail(bytes);
        }
    }

    fn keep_tail(screen: *Screen, bytes: []const u8) void {
        const new_len = @min(bytes.len, TAIL_BYTES_MAX);
        const keep = @min(screen.tail_len, TAIL_BYTES_MAX - new_len);
        @memmove(screen.tail[0..keep], screen.tail[screen.tail_len - keep .. screen.tail_len]);
        @memcpy(screen.tail[keep..][0..new_len], bytes[bytes.len - new_len ..]);
        screen.tail_len = keep + new_len;
    }

    /// Waits until the screen shows `needle`.
    fn wait_for_text(screen: *Screen, stream: anytype, pty: *const Pty, tui: *Tui, needle: []const u8) !void {
        const gpa = testing.allocator;
        for (0..POLLS_MAX) |_| {
            screen.pump(pty.master, stream);
            const text = try screen.terminal.plainString(gpa);
            defer gpa.free(text);
            if (std.mem.find(u8, text, needle) != null) return;
            if (tui.poll_end()) {
                std.debug.print("ymir-tui ended: {any}\n{s}\n", .{ tui.term(), text });
                return error.TuiEnded;
            }
            try testing.io.sleep(.fromMilliseconds(POLL_MS), .awake);
        }
        const text = try screen.terminal.plainString(gpa);
        defer gpa.free(text);
        std.debug.print("not on the screen: {s}\n{s}\n", .{ needle, text });
        return error.TextNotSeen;
    }

    /// Waits for the program's end; it reads the output while the master side is open.
    fn wait_end(screen: *Screen, stream: anytype, pty: *const Pty, tui: *Tui) !void {
        for (0..POLLS_MAX) |_| {
            if (pty.master >= 0) screen.pump(pty.master, stream);
            if (tui.poll_end()) {
                if (pty.master >= 0) screen.pump(pty.master, stream);
                return;
            }
            try testing.io.sleep(.fromMilliseconds(POLL_MS), .awake);
        }
        return error.TuiStillRuns;
    }
};

fn write_all(fd: posix.fd_t, bytes: []const u8) !void {
    const count = c.write(fd, bytes.ptr, bytes.len);
    if (count != bytes.len) return error.WriteFailed;
}

test "tui app: the sidebar lists a session, a turn shows in the timeline, Ctrl+C exits 0 and restores the terminal" {
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture: Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{ "--tool", "echo hi", "--text", "Done:\n```\nhi\n```" });

    var client: Client = try .init(gpa, io, .{ .name = "tui-app-test", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try client.connect(fixture.host.?.socket_path());
    const hello = try client.handshake(arena);
    const created = try client.call(arena, .@"session/create", .{ .project = hello.host.?.projects[0].id, .title = "a titled session" });

    var pty: Pty = undefined;
    try pty.open(COLUMNS, ROWS);
    defer pty.close();
    const before = try posix.tcgetattr(pty.slave);
    var screen: Screen = .{ .terminal = try .init(io, gpa, .{ .cols = COLUMNS, .rows = ROWS }) };
    defer screen.terminal.deinit(gpa);
    var stream = screen.terminal.vtStream();
    defer stream.deinit();
    var tui: Tui = try .start(&pty, &fixture, test_options.ymir_tui, fixture.root(), .default);
    defer tui.stop();

    // The sidebar lists the session the test made before the start, by the title of its
    // session/create.
    try screen.wait_for_text(&stream, &pty, &tui, "a titled session");
    // Enter opens it; the turn starts over the test's own client.
    try write_all(pty.master, "\r");
    _ = try client.call(arena, .@"turn/start", .{ .session = created.session.id, .input = .{ .text = "hello" } });
    try screen.wait_for_text(&stream, &pty, &tui, "Done:");
    try screen.wait_for_text(&stream, &pty, &tui, "hello");
    try screen.wait_for_text(&stream, &pty, &tui, "echo hi");

    try write_all(pty.master, "\x03");
    try screen.wait_end(&stream, &pty, &tui);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, tui.term());
    try testing.expect(std.mem.endsWith(u8, screen.tail[0..screen.tail_len], LEAVE_ALTERNATE_SCREEN));
    // The end of the session leader revokes the descriptors of its terminal (macOS): the
    // termios is read through a new one.
    const reopened = c.open(pty.path(), .{ .ACCMODE = .RDWR, .NOCTTY = true });
    try testing.expect(reopened >= 0);
    defer _ = c.close(reopened);
    const after = try posix.tcgetattr(reopened);
    try testing.expect(before.lflag.ICANON);
    try testing.expectEqual(before.iflag, after.iflag);
    try testing.expectEqual(before.oflag, after.oflag);
    try testing.expectEqual(before.cflag, after.cflag);
    try testing.expectEqual(before.lflag, after.lflag);
    try testing.expectEqualSlices(u8, &before.cc, &after.cc);
}

test "tui app: a prompt typed in the composer and sent with Enter starts a turn that shows" {
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture: Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{ "--text", "Reply from the fake provider" });

    var client: Client = try .init(gpa, io, .{ .name = "tui-prompt-test", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try client.connect(fixture.host.?.socket_path());
    const hello = try client.handshake(arena);
    const created = try client.call(arena, .@"session/create", .{ .project = hello.host.?.projects[0].id });

    var pty: Pty = undefined;
    try pty.open(COLUMNS, ROWS);
    defer pty.close();
    var screen: Screen = .{ .terminal = try .init(io, gpa, .{ .cols = COLUMNS, .rows = ROWS }) };
    defer screen.terminal.deinit(gpa);
    var stream = screen.terminal.vtStream();
    defer stream.deinit();
    var tui: Tui = try .start(&pty, &fixture, test_options.ymir_tui, fixture.root(), .default);
    defer tui.stop();

    try screen.wait_for_text(&stream, &pty, &tui, created.session.id);
    // Enter opens the session and gives the keys to the composer; the text shows before the
    // send, and Enter sends it.
    try write_all(pty.master, "\r");
    try write_all(pty.master, "hello from the composer");
    try screen.wait_for_text(&stream, &pty, &tui, "hello from the composer");
    try write_all(pty.master, "\r");
    try screen.wait_for_text(&stream, &pty, &tui, "Reply from the fake provider");
    // The text is now the timeline's user message, and the composer is empty.
    const text = try screen.terminal.plainString(gpa);
    defer gpa.free(text);
    try testing.expectEqual(1, std.mem.count(u8, text, "hello from the composer"));

    try write_all(pty.master, "\x03");
    try screen.wait_end(&stream, &pty, &tui);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, tui.term());
    // While the screen was up the log went to a file in the state folder, not over the frame;
    // only the owner reads it.
    var log_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const log_path = try std.mem.print(&log_buffer, "{s}/run/host/ymir-tui.log", .{fixture.root()});
    const log_stat = try std.Io.Dir.cwd().statFile(io, log_path, .{});
    try testing.expectEqual(@as(std.posix.mode_t, 0o600), log_stat.permissions.toMode() & 0o777);
}

test "tui app: the end of the terminal ends ymir-tui with exit 0" {
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture: Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{ "--text", "ok" });

    var pty: Pty = undefined;
    try pty.open(COLUMNS, ROWS);
    defer pty.close();
    var screen: Screen = .{ .terminal = try .init(io, gpa, .{ .cols = COLUMNS, .rows = ROWS }) };
    defer screen.terminal.deinit(gpa);
    var stream = screen.terminal.vtStream();
    defer stream.deinit();
    var tui: Tui = try .start(&pty, &fixture, test_options.ymir_tui, fixture.root(), .ignored);
    defer tui.stop();

    // The loop runs: the prompt shows. Then the terminal's other side goes away.
    try screen.wait_for_text(&stream, &pty, &tui, "Prompt");
    pty.close_master();
    try screen.wait_end(&stream, &pty, &tui);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, tui.term());
}

test "tui app: the host that ymir-tui starts outlives the end of its terminal" {
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture: Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{ "--text", "ok" });
    // No host listens: ymir-tui starts the server next to it, so both go into one folder.
    var fixture_host = fixture.host.?;
    fixture.host = null;
    _ = try fixture_host.stop(io);
    const cwd = std.Io.Dir.cwd();
    var path_buffer: [PATH_BYTES_MAX]u8 = undefined;
    try cwd.copyFile(fixture.server_path(), cwd, try std.mem.print(&path_buffer, "{s}/bin/ymir-server", .{fixture.root()}), io, .{ .make_path = true });
    var tui_path_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const tui_path = try std.mem.print(&tui_path_buffer, "{s}/bin/ymir-tui", .{fixture.root()});
    try cwd.copyFile(test_options.ymir_tui, cwd, tui_path, io, .{});
    // The state folder may not hold the project: it is a folder of its own.
    var state_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const state_dir = try std.mem.print(&state_buffer, "{s}/s", .{fixture.root()});

    var pty: Pty = undefined;
    try pty.open(COLUMNS, ROWS);
    defer pty.close();
    var screen: Screen = .{ .terminal = try .init(io, gpa, .{ .cols = COLUMNS, .rows = ROWS }) };
    defer screen.terminal.deinit(gpa);
    var stream = screen.terminal.vtStream();
    defer stream.deinit();
    var tui: Tui = try .start(&pty, &fixture, tui_path, state_dir, .default);
    defer tui.stop();
    try screen.wait_for_text(&stream, &pty, &tui, "Prompt");
    // The terminal goes away: the hang-up ends ymir-tui, which leads the terminal's session.
    pty.close_master();
    try screen.wait_end(&stream, &pty, &tui);

    // The host it started still answers on the socket of the state folder.
    var environ_map: std.process.Environ.Map = .init(gpa);
    defer environ_map.deinit();
    try environ_map.put("YMIR_STATE_DIR", state_dir);
    var socket_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const socket_path = try ymir_client.discover.default_socket_path(&socket_buffer, &environ_map);
    var client: Client = try .init(gpa, io, .{ .name = "tui-host-test", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    try client.connect(socket_path);
    const hello = try client.handshake(arena_state.allocator());
    try testing.expect(hello.host != null);
    const pid: posix.pid_t = @intCast(hello.server_info.pid);
    try testing.expect(pid > 0);
    // The test stops it (SIGTERM) and waits until it is gone, before the root goes.
    try testing.expectEqual(0, c.kill(pid, .TERM));
    for (0..POLLS_MAX) |_| {
        if (c.kill(pid, @fromBackingInt(@intCast(0))) != 0) break;
        try testing.io.sleep(.fromMilliseconds(POLL_MS), .awake);
    } else return error.HostStillRuns;
}
