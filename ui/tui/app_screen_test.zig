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
const wire = ymir_client.wire;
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
/// The messages a test client reads while it waits for one event.
const MESSAGES_MAX = 1000;
/// TIOCSCTTY: the std constants of macOS do not have it.
const SET_CONTROLLING_TERMINAL: u32 = if (builtin.os.tag.isDarwin()) 0x20007461 else 0x540E;
const LEAVE_ALTERNATE_SCREEN = "\x1b[?1049l";

/// What SIGHUP does in ymir-tui: the default (the restore, then the end by the signal), or
/// nothing, as under nohup, so the end of the terminal reaches the program as the end of its
/// input.
const Hangup = enum { default, ignored };
const Folder = union(enum) { project: []const u8, missing: []const u8 };

/// ymir-tui in its own session, with the pseudo terminal as its controlling terminal.
const Tui = struct {
    pid: posix.pid_t,
    ended: bool = false,
    status: u32 = 0,

    /// `tui_path`: the ymir-tui binary; it starts the server next to it when no host listens.
    /// `state_dir`: its YMIR_STATE_DIR, where it looks for the host's socket.
    fn start(pty: *const Pty, fixture: *const Fixture, tui_path: []const u8, state_dir: []const u8, hangup: Hangup) !Tui {
        return start_in(pty, fixture, tui_path, state_dir, hangup, null);
    }

    /// `folder`: the argument FOLDER of ymir-tui; null: none, the project is the working folder.
    fn start_in(
        pty: *const Pty,
        fixture: *const Fixture,
        tui_path: []const u8,
        state_dir: []const u8,
        hangup: Hangup,
        folder: ?Folder,
    ) !Tui {
        // The child gets everything ready before the fork: after it, the child calls only
        // async-signal-safe functions, then exec.
        var tui_buffer: [PATH_BYTES_MAX]u8 = undefined;
        const tui_len = try std.Io.Dir.cwd().realPathFile(testing.io, tui_path, &tui_buffer);
        var program_buffer: [PATH_BYTES_MAX]u8 = undefined;
        const program = try std.mem.printSentinel(&program_buffer, "{s}", .{tui_buffer[0..tui_len]}, 0);
        var project_buffer: [PATH_BYTES_MAX]u8 = undefined;
        const arg = folder orelse Folder{ .project = fixture.project() };
        const folder_path = if (arg == .project) arg.project else arg.missing;
        const child_cwd = if (arg == .project) folder_path else fixture.project();
        const project = try std.mem.printSentinel(&project_buffer, "{s}", .{child_cwd}, 0);
        var home_buffer: [PATH_BYTES_MAX]u8 = undefined;
        const home = try std.mem.printSentinel(&home_buffer, "HOME={s}/h", .{fixture.root()}, 0);
        var state_buffer: [PATH_BYTES_MAX]u8 = undefined;
        const state = try std.mem.printSentinel(&state_buffer, "YMIR_STATE_DIR={s}", .{state_dir}, 0);
        var folder_buffer: [PATH_BYTES_MAX]u8 = undefined;
        const folder_z = try std.mem.printSentinel(&folder_buffer, "{s}", .{folder_path}, 0);
        var tmp_buffer: [PATH_BYTES_MAX]u8 = undefined;
        const tmp = try std.mem.printSentinel(&tmp_buffer, "TMPDIR={s}", .{fixture.root()}, 0);
        var socket_buffer: [PATH_BYTES_MAX]u8 = undefined;
        const socket = try std.mem.print(&socket_buffer, "{s}/run/host/server.sock", .{state_dir});
        const paths: []const []const u8 = &.{ folder_z, home["HOME=".len..], state_dir, socket, tmp["TMPDIR=".len..] };
        try ymir_client.fixture.safe_root.require(testing.allocator, testing.io, .{ .root = fixture.root(), .project = project, .paths = paths });
        const argv = [_:null]?[*:0]const u8{ program.ptr, if (folder != null) folder_z.ptr else null };
        // A host that ymir-tui starts ends with the test process too.
        var harness_buffer: [64]u8 = undefined;
        const harness = try std.mem.printSentinel(&harness_buffer, "{s}={d}", .{
            ymir_client.fixture.HARNESS_ENV,
            ymir_client.fixture.self_pid(),
        }, 0);
        const envp = [_:null]?[*:0]const u8{
            home.ptr,
            state.ptr,
            tmp.ptr,
            harness.ptr,
            "PATH=/usr/bin:/bin",
            "TERM=xterm-256color",
        };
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

/// A one-based screen cell, as SGR mouse reports count.
const Cell = struct { column: u32, row: u32 };

/// The cell of `needle` on the screen line that holds `line_needle`, after `after` on it.
fn cell_after(
    text: []const u8,
    line_needle: []const u8,
    after: []const u8,
    needle: []const u8,
) ?Cell {
    var lines = std.mem.splitScalar(u8, text, '\n');
    var row: u32 = 1;
    while (lines.next()) |line| : (row += 1) {
        const start = std.mem.find(u8, line, line_needle) orelse continue;
        const past = std.mem.findPos(u8, line, start + line_needle.len, after) orelse return null;
        const at = std.mem.findPos(u8, line, past + after.len, needle) orelse return null;
        var column: u32 = 1;
        var view = std.unicode.Utf8View.init(line[0..at]) catch return null;
        var codepoints = view.iterator();
        while (codepoints.nextCodepoint()) |cp| {
            column += @intCast(@max(0, vt.unicode.codepointWidth(cp)));
        }
        return .{ .column = column, .row = row };
    }
    return null;
}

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
    var tui: Tui = try .start(&pty, &fixture, test_options.ymir_tui, fixture.state_dir(), .default);
    defer tui.stop();

    // The sidebar lists the session the test made before the start, by the title of its
    // session/create.
    try screen.wait_for_text(&stream, &pty, &tui, "a titled session");
    // Enter opens it; the turn starts over the test's own client.
    try write_all(pty.master, "\r");
    _ = try client.call(arena, .@"turn/start", .{ .session = created.session.id, .input = .{ .text = "hello" } });
    try screen.wait_for_text(&stream, &pty, &tui, "Done:");
    try screen.wait_for_text(&stream, &pty, &tui, "hello");
    try screen.wait_for_text(&stream, &pty, &tui, "Show Work · 1 tools");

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
    var tui: Tui = try .start(&pty, &fixture, test_options.ymir_tui, fixture.state_dir(), .default);
    defer tui.stop();

    try screen.wait_for_text(&stream, &pty, &tui, created.session.id);
    // Enter opens the session and gives the keys to the composer; the text shows before the
    // send, and Enter sends it.
    try write_all(pty.master, "\r");
    try write_all(pty.master, "hello from the composer");
    try screen.wait_for_text(&stream, &pty, &tui, "hello from the composer");
    try write_all(pty.master, "\r");
    try screen.wait_for_text(&stream, &pty, &tui, "Reply from the fake provider");
    // The text is now the timeline's user message, and the composer is empty. The first row is
    // the title strip: its breadcrumb shows the first prompt as the session title.
    const text = try screen.terminal.plainString(gpa);
    defer gpa.free(text);
    const below_title = text[(std.mem.findScalar(u8, text, '\n') orelse 0)..];
    try testing.expectEqual(1, std.mem.count(u8, below_title, "hello from the composer"));

    try write_all(pty.master, "\x03");
    try screen.wait_end(&stream, &pty, &tui);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, tui.term());
    // While the screen was up the log went to a file in the state folder, not over the frame;
    // only the owner reads it.
    var log_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const log_path = try std.mem.print(&log_buffer, "{s}/run/host/ymir-tui.log", .{fixture.state_dir()});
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
    var tui: Tui = try .start(&pty, &fixture, test_options.ymir_tui, fixture.state_dir(), .ignored);
    defer tui.stop();

    // The loop runs: the timeline's hint shows. Then the terminal's other side goes away.
    try screen.wait_for_text(&stream, &pty, &tui, "Open a session");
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
    const state_dir = try std.mem.print(&state_buffer, "{s}/auto", .{fixture.root()});

    var pty: Pty = undefined;
    try pty.open(COLUMNS, ROWS);
    defer pty.close();
    var screen: Screen = .{ .terminal = try .init(io, gpa, .{ .cols = COLUMNS, .rows = ROWS }) };
    defer screen.terminal.deinit(gpa);
    var stream = screen.terminal.vtStream();
    defer stream.deinit();
    var tui: Tui = try .start(&pty, &fixture, tui_path, state_dir, .default);
    defer tui.stop();
    try screen.wait_for_text(&stream, &pty, &tui, "Open a session");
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

/// The pty screen of one test: the fixture's host, a client of the test, the pseudo terminal
/// and ymir-tui on it.
const Run = struct {
    fixture: Fixture = .{},
    client: Client = undefined,
    arena_state: std.heap.ArenaAllocator = undefined,
    session: []const u8 = "",
    pty: Pty = undefined,
    screen: Screen = undefined,
    stream: @TypeOf(@as(*vt.Terminal, undefined).vtStream()) = undefined,
    tui: Tui = undefined,

    /// The host with the fake provider's `options`, a session made by the test client with
    /// the session settings `settings`, and ymir-tui with the session open.
    fn start(run: *Run, options: []const []const u8, settings: []const [2][]const u8) !void {
        const gpa = testing.allocator;
        const io = testing.io;
        try run.fixture.start(gpa, io, options);
        errdefer run.fixture.stop(io);
        run.client = try .init(gpa, io, .{ .name = "tui-popup-test", .timeout_ms = TIMEOUT_MS });
        errdefer run.client.deinit();
        run.arena_state = .init(gpa);
        errdefer run.arena_state.deinit();
        const arena = run.arena_state.allocator();
        try run.client.connect(run.fixture.host.?.socket_path());
        const hello = try run.client.handshake(arena);
        const project = hello.host.?.projects[0].id;
        const created = try run.client.call(arena, .@"session/create", .{ .project = project });
        run.session = created.session.id;
        for (settings) |setting| {
            _ = try run.client.call(arena, .@"settings/write", .{
                .session = run.session,
                .scope = .session,
                .key = setting[0],
                .value = .{ .string = setting[1] },
            });
        }
        try run.pty.open(COLUMNS, ROWS);
        errdefer run.pty.close();
        run.screen = .{ .terminal = try .init(io, gpa, .{ .cols = COLUMNS, .rows = ROWS }) };
        errdefer run.screen.terminal.deinit(gpa);
        run.stream = run.screen.terminal.vtStream();
        errdefer run.stream.deinit();
        run.tui = try .start(&run.pty, &run.fixture, test_options.ymir_tui, run.fixture.state_dir(), .default);
        // The sidebar lists the session; Enter opens it and gives the keys to the composer.
        try run.wait_for(run.session);
        try write_all(run.pty.master, "\r");
        try run.wait_for("Send a prompt to start");
    }

    fn stop(run: *Run) void {
        const gpa = testing.allocator;
        run.tui.stop();
        run.stream.deinit();
        run.screen.terminal.deinit(gpa);
        run.pty.close();
        run.arena_state.deinit();
        run.client.deinit();
        run.fixture.stop(testing.io);
    }

    fn wait_for(run: *Run, needle: []const u8) !void {
        try run.screen.wait_for_text(&run.stream, &run.pty, &run.tui, needle);
    }

    fn write(run: *Run, bytes: []const u8) !void {
        try write_all(run.pty.master, bytes);
    }

    /// Ctrl+C ends ymir-tui with exit 0.
    fn quit(run: *Run) !void {
        try run.write("\x03");
        try run.screen.wait_end(&run.stream, &run.pty, &run.tui);
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, run.tui.term());
    }
};

test "tui app: an approval card opens and y answers it; the gear opens settings" {
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var run: Run = .{};
    try run.start(&.{ "--tool", "echo hi", "--text", "Approved and done" }, &.{
        .{ "mode", "ask" },
        .{ "sandbox_bash", "ask" },
    });
    defer run.stop();

    try run.write("list the files");
    try run.wait_for("list the files");
    try run.write("\r");
    // The card traps the keys: a key it does not know is no text and no answer.
    try run.wait_for("Allow this tool call?");
    try run.write("x");
    try run.write("y");
    try run.wait_for("Approved and done");
    const shown = try run.screen.terminal.plainString(testing.allocator);
    defer testing.allocator.free(shown);
    try testing.expect(std.mem.find(u8, shown, "Allow this tool call?") == null);

    // The gear is in the first cell of the last row. SGR mouse coordinates start at one.
    const click_gear = std.fmt.comptimePrint("\x1b[<0;1;{d}M\x1b[<0;1;{d}m", .{ ROWS, ROWS });
    try run.write(click_gear);
    // The gear opens the Settings window. `/` goes to its search; Enter jumps to the first hit.
    try run.wait_for("Search settings");
    try run.write("/search");
    try run.wait_for("Search with");
    try run.write("\r");
    try run.wait_for("What ymir's agent");
    // The row's control is a segmented box on its description line: a click on "ripgrep" writes
    // rg.
    const shown_row = try run.screen.terminal.plainString(testing.allocator);
    defer testing.allocator.free(shown_row);
    const cell = cell_after(shown_row, "What ymir's agent", "│fff", "ripgrep") orelse
        return error.TextNotSeen;
    const close = cell_after(shown_row, "Settings ›", "Restore defaults", "Close") orelse
        return error.TextNotSeen;
    // Each click is followed by reads of the screen: a TUI with a full terminal takes no input.
    var click_buffer: [64]u8 = undefined;
    try run.write(try std.mem.print(&click_buffer, "\x1b[<0;{d};{d}M\x1b[<0;{d};{d}m", .{
        cell.column, cell.row, cell.column, cell.row,
    }));
    // The host's value is the proof of the write.
    const arena = run.arena_state.allocator();
    const written = for (0..POLLS_MAX) |_| {
        run.screen.pump(run.pty.master, &run.stream);
        const read = try run.client.call(arena, .@"settings/read", .{
            .session = run.session,
            .keys = &.{"search"},
        });
        try testing.expectEqual(1, read.settings.len);
        const value = read.settings[0].value;
        if (value == .string and std.mem.eql(u8, value.string, "rg")) break true;
        try testing.io.sleep(.fromMilliseconds(POLL_MS), .awake);
    } else false;
    try testing.expect(written);
    try run.write(try std.mem.print(&click_buffer, "\x1b[<0;{d};{d}M\x1b[<0;{d};{d}m", .{
        close.column, close.row, close.column, close.row,
    }));
    // The write notice is the composer's: it shows when Close gives the workspace back.
    try run.wait_for("search: rg for this session");
    try run.quit();
}

test "tui app: the prompt takes keys after a send and after Escape closes the / menu" {
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var run: Run = .{};
    try run.start(&.{ "--text", "pong from the host" }, &.{});
    defer run.stop();

    try run.write("oi\r");
    try run.wait_for("pong from the host");
    // After the send the prompt still takes the keys.
    try run.write("zebra");
    try run.wait_for("zebra");
    try run.write("\x7f\x7f\x7f\x7f\x7f");
    // `/` and a word: the menu shows above the prompt; Escape closes it and keeps the text.
    try run.write("/pla");
    try run.wait_for("Show the project's plan");
    try run.write("\x1b");
    // A lone ESC is Escape only after the terminal parser's wait; ESC and a space is Alt+Space.
    try testing.io.sleep(.fromMilliseconds(200), .awake);
    try run.write(" now");
    try run.wait_for("/pla now");
    try run.quit();
}

test "tui app: Escape interrupts a running turn" {
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var run: Run = .{};
    // Eight deltas half a second apart: the turn runs about four seconds.
    const text = "one two three four five six seven eight";
    try run.start(&.{ "--text", text, "--deltas", "8", "--delay", "500" }, &.{});
    defer run.stop();
    const arena = run.arena_state.allocator();
    _ = try run.client.subscribe(arena, .{ .session = run.session, .snapshot = .none });

    try run.write("a slow reply\r");
    // The stop control replaces send while the turn runs.
    try run.wait_for("■");
    try run.write("\x1b");
    // The test's own subscription sees the end of the turn.
    for (0..MESSAGES_MAX) |_| {
        const message = try run.client.next_message(arena);
        const event = switch (message) {
            .event => |event| event,
            .request, .unknown => continue,
        };
        if (event.type != .@"turn.completed") continue;
        const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
        const Data = wire.TurnCompletedData;
        const data = try std.json.parseFromValueLeaky(Data, arena, event.data, options);
        try testing.expectEqual(.interrupted, data.status);
        break;
    } else return error.TurnNotCompleted;
    try run.quit();
}

/// One ymir-tui on a terminal of its own, against the fixture's host. It does not move after
/// `start`: the stream points into the screen.
const Side = struct {
    pty: Pty = undefined,
    screen: Screen = undefined,
    stream: @TypeOf(@as(*vt.Terminal, undefined).vtStream()) = undefined,
    tui: Tui = undefined,

    fn start(side: *Side, fixture: *const Fixture, folder: ?Folder) !void {
        const gpa = testing.allocator;
        try side.pty.open(COLUMNS, ROWS);
        errdefer side.pty.close();
        side.screen = .{
            .terminal = try .init(testing.io, gpa, .{ .cols = COLUMNS, .rows = ROWS }),
        };
        errdefer side.screen.terminal.deinit(gpa);
        side.stream = side.screen.terminal.vtStream();
        errdefer side.stream.deinit();
        side.tui = try .start_in(
            &side.pty,
            fixture,
            test_options.ymir_tui,
            fixture.state_dir(),
            .default,
            folder,
        );
    }

    fn stop(side: *Side) void {
        side.tui.stop();
        side.stream.deinit();
        side.screen.terminal.deinit(testing.allocator);
        side.pty.close();
    }

    fn wait_for(side: *Side, needle: []const u8) !void {
        try side.screen.wait_for_text(&side.stream, &side.pty, &side.tui, needle);
    }

    fn write(side: *Side, bytes: []const u8) !void {
        try write_all(side.pty.master, bytes);
    }

    /// Waits for the end; the screen keeps what ymir-tui wrote before it.
    fn wait_end(side: *Side) !std.process.Child.Term {
        try side.screen.wait_end(&side.stream, &side.pty, &side.tui);
        return side.tui.term();
    }

    fn shows(side: *Side, needle: []const u8) !bool {
        const text = try side.screen.terminal.plainString(testing.allocator);
        defer testing.allocator.free(text);
        return std.mem.find(u8, text, needle) != null;
    }

    /// Ctrl+C ends ymir-tui with exit 0.
    fn quit(side: *Side) !void {
        try side.write("\x03");
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try side.wait_end());
    }
};

test "tui app: two ymir-tui for two folders on one host; FOLDER that the host does not list gets n and a prompt" {
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture: Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{ "--text", "Reply in the second folder" });
    var folder_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const folder = try std.mem.print(&folder_buffer, "{s}/q", .{fixture.root()});
    try ymir_client.fixture.init_project(gpa, io, fixture.root(), folder);

    // The second folder: the host lists no project for it, so ymir-tui names it by its root.
    var second: Side = .{};
    try second.start(&fixture, .{ .project = folder });
    defer second.stop();
    try second.wait_for("Search");
    try second.write("n");
    try second.wait_for("Send a prompt to start");
    // The new session's row shows with its status icon.
    try testing.expect(try second.shows("△"));
    try testing.expect(!try second.shows("failed"));
    // The new session is open and the composer has the keys.
    try second.write("hello from the second folder");
    try second.wait_for("hello from the second folder");
    try second.write("\r");
    try second.wait_for("Reply in the second folder");

    // The first folder, at the same time: its list does not have the second folder's session.
    var first: Side = .{};
    try first.start(&fixture, null);
    defer first.stop();
    try first.wait_for("Search");
    try first.write("n");
    try first.wait_for("Send a prompt to start");

    // The host lists the second folder now, with its one session.
    var client: Client = try .init(gpa, io, .{
        .name = "tui-folders-test",
        .timeout_ms = TIMEOUT_MS,
    });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try client.connect(fixture.host.?.socket_path());
    const hello = try client.handshake(arena);
    try testing.expectEqual(2, hello.host.?.projects.len);
    var real_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const real = try ymir_client.discover.real_folder(io, folder, &real_buffer);
    const found = ymir_client.discover.project_of(io, hello.host.?.projects, real) orelse
        return error.FolderNotListed;
    const listed = try client.call(arena, .@"project/sessions", .{ .project = found.id });
    try testing.expectEqual(1, listed.sessions.len);
    try first.quit();
    try second.quit();
}

test "tui app: a folder the host refuses gives notices and the app goes on; a missing folder stops ymir-tui" {
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture: Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{ "--text", "ok" });

    // The server refuses projects under its state directory.
    var refused_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const refused_project = try std.mem.print(&refused_buffer, "{s}/refused", .{fixture.state_dir()});
    try ymir_client.fixture.init_project(gpa, io, fixture.root(), refused_project);
    var refused: Side = .{};
    try refused.start(&fixture, .{ .project = refused_project });
    defer refused.stop();
    try refused.wait_for("project/sessions failed: ");
    try refused.wait_for("Search");
    try refused.write("n");
    try refused.wait_for("session/create failed: ");
    try refused.write("typed after the failure");
    try refused.wait_for("typed after the failure");
    try refused.quit();

    var missing_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const missing = try std.mem.print(&missing_buffer, "{s}/nope", .{fixture.root()});
    var gone: Side = .{};
    try gone.start(&fixture, .{ .missing = missing });
    defer gone.stop();
    try testing.expectEqual(std.process.Child.Term{ .exited = 1 }, try gone.wait_end());
    var line_buffer: [PATH_BYTES_MAX + 64]u8 = undefined;
    const gone_line = try std.mem.print(&line_buffer, "ymir-tui: no such folder: {s}", .{missing});
    try testing.expect(try gone.shows(gone_line));
}
