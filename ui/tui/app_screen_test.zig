//! Drive the TUI in a pseudo terminal against a scripted wire peer.

const std = @import("std");
const builtin = @import("builtin");
const vt = @import("vt");
const ymir_client = @import("ymir_client");
const test_options = @import("test_options");
const graphics_test = @import("graphics_test.zig");
const tty_test = @import("tty_test.zig");

const testing = std.testing;
const posix = std.posix;
const c = std.c;
const discover = ymir_client.discover;
const wire = ymir_client.wire;
const Fixture = ymir_client.fixture.Fixture;
const Pty = tty_test.Pty;

const TIMEOUT_MS = ymir_client.fixture.TIMEOUT_MS;
const POLL_MS = 10;
const POLLS_MAX = TIMEOUT_MS / POLL_MS;
const READ_BYTES_MAX = 64 << 10;
/// The reads of one pump: the program writes less than this many full chunks between polls.
const READS_MAX = 64;
const TAIL_BYTES_MAX = 256;
/// The bytes of an OSC 52 sequence a test keeps.
const CLIPBOARD_SEEN_BYTES_MAX = 1024;
/// The bytes of the OSC 0 and OSC 9 sequences and the lone BELs a test keeps.
const SIGNALS_SEEN_BYTES_MAX = 4096;
const PATH_BYTES_MAX = 1024;
/// TIOCSCTTY: the std constants of macOS do not have it.
const SET_CONTROLLING_TERMINAL: u32 = if (builtin.os.tag.isDarwin()) 0x20007461 else 0x540E;

/// What SIGHUP does in ymir-tui: the default (the restore, then the end by the signal), or
/// nothing, as under nohup, so the end of the terminal reaches the program as the end of its
/// input.
const Hangup = enum { default, ignored };

/// ymir-tui in its own session, with the pseudo terminal as its controlling terminal.
const Tui = struct {
    pid: posix.pid_t,
    ended: bool = false,
    status: u32 = 0,

    fn start(
        pty: *const Pty,
        root: []const u8,
        project_path: []const u8,
        state_dir: []const u8,
        hangup: Hangup,
    ) !Tui {
        return start_args(pty, root, project_path, project_path, state_dir, hangup, &.{});
    }

    fn start_args(
        pty: *const Pty,
        root: []const u8,
        project_path: []const u8,
        cwd_path: []const u8,
        state_dir: []const u8,
        hangup: Hangup,
        extra_args: []const [:0]const u8,
    ) !Tui {
        return start_env(pty, root, project_path, cwd_path, state_dir, hangup, extra_args, &.{});
    }

    fn start_env(
        pty: *const Pty,
        root: []const u8,
        project_path: []const u8,
        cwd_path: []const u8,
        state_dir: []const u8,
        hangup: Hangup,
        extra_args: []const [:0]const u8,
        extra_env: []const [:0]const u8,
    ) !Tui {
        const tui_path = test_options.ymir_tui;
        // The child gets everything ready before the fork: after it, the child calls only
        // async-signal-safe functions, then exec.
        var tui_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const tui_len = try std.Io.Dir.cwd().realPathFile(testing.io, tui_path, &tui_buffer);
        var program_buffer: [PATH_BYTES_MAX]u8 = undefined;
        const program = try std.mem.printSentinel(
            &program_buffer,
            "{s}",
            .{tui_buffer[0..tui_len]},
            0,
        );
        var cwd_buffer: [PATH_BYTES_MAX]u8 = undefined;
        const work_dir = try std.mem.printSentinel(&cwd_buffer, "{s}", .{cwd_path}, 0);
        var home_buffer: [PATH_BYTES_MAX]u8 = undefined;
        const home = try std.mem.printSentinel(&home_buffer, "HOME={s}/h", .{root}, 0);
        var state_buffer: [PATH_BYTES_MAX]u8 = undefined;
        const state = try std.mem.printSentinel(&state_buffer, "YMIR_STATE_DIR={s}", .{state_dir}, 0);
        var tmp_buffer: [PATH_BYTES_MAX]u8 = undefined;
        const tmp = try std.mem.printSentinel(&tmp_buffer, "TMPDIR={s}", .{root}, 0);
        var socket_buffer: [PATH_BYTES_MAX]u8 = undefined;
        const socket = try std.mem.print(&socket_buffer, "{s}/run/host/server.sock", .{state_dir});
        const paths: []const []const u8 = &.{ cwd_path, home["HOME=".len..], state_dir, socket };
        try ymir_client.fixture.safe_root.require(testing.allocator, testing.io, .{
            .root = root,
            .project = project_path,
            .paths = paths,
        });
        std.debug.assert(extra_args.len <= 8);
        std.debug.assert(extra_env.len <= 8);
        var argv: [10:null]?[*:0]const u8 = @splat(null);
        argv[0] = program.ptr;
        for (extra_args, 0..) |arg, idx| argv[idx + 1] = arg.ptr;
        // A host that ymir-tui starts ends with the test process too.
        var harness_buffer: [64]u8 = undefined;
        const harness = try std.mem.printSentinel(&harness_buffer, "{s}={d}", .{
            ymir_client.fixture.HARNESS_ENV,
            ymir_client.fixture.self_pid(),
        }, 0);
        var envp: [16:null]?[*:0]const u8 = @splat(null);
        envp[0] = home.ptr;
        envp[1] = state.ptr;
        envp[2] = tmp.ptr;
        envp[3] = harness.ptr;
        envp[4] = "PATH=/usr/bin:/bin";
        envp[5] = "TERM=xterm-256color";
        envp[6] = "YMIR_HOST_MODE=shared";
        for (extra_env, 0..) |entry, idx| envp[7 + idx] = entry.ptr;
        const terminal = pty.path();
        const pid = c.fork();
        if (pid < 0) return error.ForkFailed;
        if (pid == 0) run_child(pty, terminal, work_dir, &argv, &envp, hangup);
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
    fn stop(tui: *Tui, pty: *Pty) void {
        if (tui.ended) return;
        pty.kill_and_reap(tui.pid);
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
    /// Every byte the program wrote so far.
    bytes_read: u64 = 0,
    /// The last OSC 52 sequence the program wrote, whole, up to its ST.
    clipboard_bytes: [CLIPBOARD_SEEN_BYTES_MAX]u8 = undefined,
    clipboard_len: usize = 0,
    /// The OSC 0 (title) and OSC 9 (notice, progress) sequences and the BELs outside an OSC
    /// sequence, in the order the program wrote them; a test sets `signals_len` to 0.
    signals_bytes: [SIGNALS_SEEN_BYTES_MAX]u8 = undefined,
    signals_len: usize = 0,
    placed: u32 = 0,
    /// The bytes of a placement command that came so far.
    placed_match: u8 = 0,
    /// The image id of the last placement command.
    placed_id: u32 = 0,
    placed_id_open: bool = false,

    /// Counts the kitty graphics commands that put an image on the screen.
    fn count_placed(screen: *Screen, bytes: []const u8) void {
        const COMMAND = "\x1b_Ga=p,i=";
        for (bytes) |byte| {
            screen.placed_id_open = screen.placed_id_open and std.ascii.isDigit(byte);
            if (screen.placed_id_open) {
                screen.placed_id = screen.placed_id *| 10 +| (byte - '0');
                continue;
            }
            if (byte != COMMAND[screen.placed_match]) {
                screen.placed_match = @intFromBool(byte == COMMAND[0]);
                continue;
            }
            screen.placed_match += 1;
            if (screen.placed_match < COMMAND.len) continue;
            screen.placed_match = 0;
            screen.placed_id = 0;
            screen.placed_id_open = true;
            screen.placed += 1;
        }
    }

    /// Reads what the program wrote into the model; it keeps the last bytes.
    fn pump(screen: *Screen, master: posix.fd_t, stream: *Stream) void {
        var chunk: [READ_BYTES_MAX]u8 = undefined;
        for (0..READS_MAX) |_| {
            const count = c.read(master, &chunk, chunk.len);
            if (count <= 0) return;
            const bytes = chunk[0..@intCast(count)];
            screen.bytes_read += bytes.len;
            // The leave sequence starts with CAN, which the model logs as a warning: it only
            // ends a sequence a write cut, and ymir-tui's writes end whole.
            var parts = std.mem.splitScalar(u8, bytes, 0x18);
            while (parts.next()) |part| stream.nextSlice(part);
            screen.count_placed(bytes);
            screen.keep_tail(bytes);
            screen.keep_clipboard(bytes);
            screen.keep_signals(bytes);
        }
    }

    /// Keeps the title, notice and progress sequences of `bytes` and each lone BEL; other OSC
    /// sequences are skipped whole, so a BEL that ends one does not count.
    fn keep_signals(screen: *Screen, bytes: []const u8) void {
        var at: usize = 0;
        while (at < bytes.len) {
            if (bytes[at] == 0x07) {
                screen.keep_signal(bytes[at..][0..1]);
                at += 1;
                continue;
            }
            if (!std.mem.startsWith(u8, bytes[at..], "\x1b]")) {
                at += 1;
                continue;
            }
            const st = std.mem.findPos(u8, bytes, at, "\x1b\\");
            const bel = std.mem.findScalarPos(u8, bytes, at, 0x07);
            const end = if (st) |st_at|
                (if (bel) |bel_at| (if (bel_at < st_at) bel_at + 1 else st_at + 2) else st_at + 2)
            else if (bel) |bel_at| bel_at + 1 else bytes.len;
            const sequence = bytes[at..end];
            const kept = std.mem.startsWith(u8, sequence, "\x1b]0;") or
                std.mem.startsWith(u8, sequence, "\x1b]9;");
            if (kept) screen.keep_signal(sequence);
            at = end;
        }
    }

    fn keep_signal(screen: *Screen, sequence: []const u8) void {
        const length = @min(sequence.len, SIGNALS_SEEN_BYTES_MAX - screen.signals_len);
        @memcpy(screen.signals_bytes[screen.signals_len..][0..length], sequence[0..length]);
        screen.signals_len += length;
    }

    fn signals(screen: *const Screen) []const u8 {
        return screen.signals_bytes[0..screen.signals_len];
    }

    /// Keeps an OSC 52 sequence of `bytes`: the frame that follows it may leave the tail.
    fn keep_clipboard(screen: *Screen, bytes: []const u8) void {
        const start = std.mem.find(u8, bytes, "\x1b]52;") orelse return;
        const end = if (std.mem.findPos(u8, bytes, start, "\x1b\\")) |at| at + 2 else bytes.len;
        const length = @min(end - start, CLIPBOARD_SEEN_BYTES_MAX);
        @memcpy(screen.clipboard_bytes[0..length], bytes[start..][0..length]);
        screen.clipboard_len = length;
    }

    fn clipboard(screen: *const Screen) []const u8 {
        return screen.clipboard_bytes[0..screen.clipboard_len];
    }

    fn keep_tail(screen: *Screen, bytes: []const u8) void {
        const new_len = @min(bytes.len, TAIL_BYTES_MAX);
        const keep = @min(screen.tail_len, TAIL_BYTES_MAX - new_len);
        @memmove(screen.tail[0..keep], screen.tail[screen.tail_len - keep .. screen.tail_len]);
        @memcpy(screen.tail[keep..][0..new_len], bytes[bytes.len - new_len ..]);
        screen.tail_len = keep + new_len;
    }

    /// Waits until the screen shows `needle`.
    fn wait_for_text(
        screen: *Screen,
        stream: *Stream,
        pty: *const Pty,
        tui: *Tui,
        needle: []const u8,
    ) !void {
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
    fn wait_end(screen: *Screen, stream: *Stream, pty: *const Pty, tui: *Tui) !void {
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

const METHOD_TIMEOUT_MS = 5000;
const SOCKET_SUFFIX = "/run/host/server.sock";
const INIT =
    \\{"protocol_version":1,"server_info":{"name":"test host","version":"1"},
    \\ "client":{"id":"c","level":"drive"},"host":{"id":"h"},"capabilities":{"methods":[
    \\ "project/sessions","session/create","session/subscribe","session/read",
    \\ "turn/start","turn/interrupt","settings/read","settings/write","model/list","session/stats"
;
const SNAPSHOT =
    \\{"last_seq":6,"snapshot":{"snapshot_seq":6,
    \\ "session":{"id":"s","title":"Demo","status":"idle","last_seq":6},"items":[
    \\ {"id":"u","kind":"user_message","status":"completed","data":{"text":"hello\u0020
    \\The chat leaves its last column free and keeps each word on the same l
    \\ine when the word fits on the next line."}},
    \\ {"id":"a","kind":"agent_message","status":"completed","data":{"text":"
    \\**Bold** and `code`. This reply has several words so the screen space stops a\u0020
    \\time**line** at a space and starts again under the label.\n
    \\12345678901234567890123456789012345678901234567890123456789012345678901234567890
    \\1234567890123456789012345678901234567890end\n```zig\nconst x = 1;\n```"}},
    \\ {"id":"t","kind":"tool_call","status":"completed","data":{"tool":"read","args":{"path":"
    \\src/abcdefghijabcdefghijabcdefghijabcdefghijabcdefghijabcdefghijabcdefghijabcdefghija
    \\bcdefghijabcdefghijabcdefghijabcdefghij.zig"}}},
    \\ {"id":"b","kind":"tool_call","status":"completed",
    \\  "data":{"tool":"bash","args":{"command":"zig build test\necho not shown"}}},
    \\ {"id":"f","kind":"tool_call","status":"failed","data":{"tool":"edit"}},
    \\ {"id":"n","kind":"notice","status":"completed","data":{"text":"All done"}}]}}
;
const SETTINGS =
    \\{"settings":[{"key":"model","value":"fake/alpha"},{"key":"thinking","value":"medium"},
    \\ {"key":"mode","value":"ask"}]}
;
const SESSION =
    \\{"session":{"id":"s","title":"Demo","status":"idle","last_seq":6},
    \\ "settings":[{"key":"model","value":"fake/alpha"},{"key":"thinking","value":"medium"},
    \\ {"key":"mode","value":"ask"}],
    \\ "stats":
;
const STATS = "{\"context_tokens\":85000,\"context_window\":1000000,\"cost\":0.126}";
const NO_CONTEXT =
    \\{"context_window":1000000,"cost":0,"cost_accounting":{"unknown":0}}
;
const FOOTER_2_STATS = "$0.13  9%/1.0M";
const FOOTER_2_NO_CTX = "$0.00";

const GRID_80 =
    "▎ hello The chat leaves its last column free and keeps each word on the same\n" ++
    "▎ line when the word fits on the next line.\n" ++
    "\n" ++
    "  Bold and code. This reply has several words so the screen space stops a\n" ++
    "  timeline at a space and starts again under the label.\n" ++
    "  12345678901234567890123456789012345678901234567890123456789012345678901234567\n" ++
    "  8901234567890123456789012345678901234567890end\n" ++
    "\n" ++
    "╭─ zig " ++ RULE_20 ++ RULE_20 ++ RULE_20 ++
    "────────────\n" ++
    "│ const x = 1;\n" ++
    "╰" ++ RULE_20 ++ RULE_20 ++ RULE_20 ++
    "──────────────────\n" ++
    "\n" ++
    "✓ read src/abcdefghijabcdefghijabcdefghija…jabcdefghijabcdefghijabcdefghij.zig\n" ++
    "\n" ++
    "✓ bash zig build test\n" ++
    "\n" ++
    "✗ edit\n" ++
    "\n" ++
    "── Notice " ++
    "───────────────────────" ++
    "───────────────────────" ++
    "───────────────────────\n" ++
    "  All done\n";

const GRID_120 =
    "▎ hello The chat leaves its last column free and keeps each word on the same " ++
    "line when the word fits on the next line.\n" ++
    "\n" ++
    "  Bold and code. This reply has several words so the screen space stops a " ++
    "timeline at a space and starts again under\n" ++
    "  the label.\n" ++
    "  123456789012345678901234567890123456789012345678901234567890" ++
    "123456789012345678901234567890123456789012345678901234567\n" ++
    "  890end\n" ++
    "\n" ++
    "╭─ zig " ++ RULE_20 ++ RULE_20 ++ RULE_20 ++ RULE_20 ++ RULE_20 ++
    "────────────\n" ++
    "│ const x = 1;\n" ++
    "╰" ++ RULE_20 ++ RULE_20 ++ RULE_20 ++ RULE_20 ++ RULE_20 ++
    "──────────────────\n" ++
    "\n" ++
    "✓ read src/abcdefghijabcdefghijabcdefghijabcdefghijabcdefghija…jabcdefghijabcdefghij" ++
    "abcdefghijabcdefghijabcdefghij.zig\n" ++
    "\n" ++
    "✓ bash zig build test\n" ++
    "\n" ++
    "✗ edit\n" ++
    "\n" ++
    "── Notice " ++
    "──────────────────────" ++
    "──────────────────────" ++
    "──────────────────────" ++
    "──────────────────────" ++
    "─────────────────────\n" ++
    "  All done\n";
const Request = struct {
    id: i64,
    method: wire.Method,
    params: wire.Value,
};

fn readable(fd: posix.fd_t) !void {
    var wait_fd: c.pollfd = .{ .fd = fd, .events = c.POLL.IN, .revents = 0 };
    if (c.poll(@ptrCast(&wait_fd), 1, METHOD_TIMEOUT_MS) != 1) return error.WireTimeout;
}

fn request(peer: std.Io.net.Stream, arena: std.mem.Allocator, method: wire.Method) !Request {
    const message = try request_any(peer, arena);
    try testing.expectEqual(method, message.method);
    return message;
}

/// Reads the next call of the client, whatever its method.
fn request_any(peer: std.Io.net.Stream, arena: std.mem.Allocator) !Request {
    // The client may send more requests before a reply: the read takes one byte at a time, so
    // the bytes after the line stay on the socket for the next call.
    var buffer: [16 << 10]u8 = undefined;
    var len: usize = 0;
    const line = for (0..buffer.len) |_| {
        try readable(peer.socket.handle);
        const count = c.read(peer.socket.handle, buffer[len..].ptr, 1);
        if (count != 1) return error.EndOfStream;
        if (buffer[len] == '\n') break buffer[0..len];
        len += 1;
    } else return error.LineTooLong;
    return std.json.parseFromSliceLeaky(Request, arena, line, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
}

fn send(peer: std.Io.net.Stream, bytes: []const u8) !void {
    var writer = peer.writer(testing.io, &.{});
    try writer.interface.writeAll(bytes);
}

fn respond(peer: std.Io.net.Stream, id: i64, result: []const u8) !void {
    var buffer: [4096]u8 = undefined;
    // RPC uses one line. The test data uses line breaks only for source readability.
    var writer: std.Io.Writer = .fixed(&buffer);
    try writer.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":", .{id});
    var lines = std.mem.splitScalar(u8, result, '\n');
    for (0..result.len) |_| try writer.writeAll(lines.next() orelse break);
    try writer.writeAll("}\n");
    try send(peer, writer.buffered());
}

fn exchange(
    peer: std.Io.net.Stream,
    arena: std.mem.Allocator,
    method: wire.Method,
    result: []const u8,
) !void {
    const message = try request(peer, arena, method);
    try respond(peer, message.id, result);
}

fn expect_grid(screen: *Screen, columns: u16, rows: u16, footer_line2_left: []const u8) !void {
    const gpa = testing.allocator;
    const shown_raw = try screen.terminal.plainString(gpa);
    defer gpa.free(shown_raw);
    var shown_lines: std.ArrayList([]const u8) = .empty;
    defer shown_lines.deinit(gpa);
    var line_it = std.mem.splitScalar(u8, shown_raw, '\n');
    for (0..rows + 2) |_| {
        const line = line_it.next() orelse break;
        try shown_lines.append(gpa, std.mem.trimEnd(u8, line, " "));
    }
    try testing.expectEqual(@as(usize, rows), shown_lines.items.len);

    // Verify chat + framed editor + hint line.
    var expected_top: std.Io.Writer.Allocating = .init(gpa);
    defer expected_top.deinit();
    const chat = if (columns == 80) GRID_80 else GRID_120;
    const chat_rows = rows - 7;
    const chat_lines = std.mem.count(u8, chat, "\n");
    if (chat_lines > chat_rows) {
        var skip = chat_lines - chat_rows;
        var pos: usize = 0;
        while (skip > 0) : (skip -= 1) {
            pos = (std.mem.findScalarPos(u8, chat, pos, '\n') orelse chat.len) + 1;
        }
        try expected_top.writer.writeAll(chat[pos..]);
    } else {
        try expected_top.writer.writeAll(chat);
        try expected_top.writer.splatByteAll('\n', chat_rows - chat_lines);
    }
    try expected_top.writer.writeByte('\n');
    for (0..columns) |_| try expected_top.writer.writeAll("─");
    try expected_top.writer.writeAll("\n > Ask anything… (/ for commands)\n");
    for (0..columns) |_| try expected_top.writer.writeAll("─");
    try expected_top.writer.print("\n {s}", .{U1_HINT_LINE});
    var actual_top: std.Io.Writer.Allocating = .init(gpa);
    defer actual_top.deinit();
    for (shown_lines.items[0 .. rows - 2], 0..) |line, idx| {
        if (idx > 0) try actual_top.writer.writeByte('\n');
        try actual_top.writer.writeAll(line);
    }
    try testing.expectEqualStrings(expected_top.written(), actual_top.written());

    // Verify two-line footer: Line 1 has cwd/title/mode, Line 2 has cost/ctx + model.
    const f1 = shown_lines.items[rows - 2];
    const f2 = shown_lines.items[rows - 1];
    try testing.expect(std.mem.find(u8, f1, "Demo") != null);
    try testing.expect(std.mem.find(u8, f1, "ask") != null);
    try testing.expect(std.mem.find(u8, f2, footer_line2_left) != null);
    try testing.expect(std.mem.find(u8, f2, "(fake) alpha · medium") != null);
}

const Exercise = enum { keys, usage, none };

fn drive(columns: u16, rows: u16, exercise: Exercise, hangup: Hangup) !void {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    const cwd = std.Io.Dir.cwd();
    const root = try ymir_client.fixture.safe_root.create(gpa, io, null);
    defer gpa.free(root);
    defer cwd.deleteTree(io, root) catch |err|
        std.log.warn("tui test: {s} stays: {t}", .{ root, err });
    var project_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const project = try std.mem.print(&project_buffer, "{s}/p", .{root});
    try ymir_client.fixture.init_project(gpa, io, root, project);
    var state_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const state_dir = try std.mem.print(&state_buffer, "{s}/s", .{root});
    var host_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const host_dir = try std.mem.print(&host_buffer, "{s}/run/host", .{state_dir});
    var home_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const home = try std.mem.print(&home_buffer, "{s}/h", .{root});
    var socket_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const socket = try std.mem.print(&socket_buffer, "{s}" ++ SOCKET_SUFFIX, .{state_dir});
    try ymir_client.fixture.safe_root.require(gpa, io, .{
        .root = root,
        .project = project,
        .paths = &.{ host_dir, home, socket },
    });
    try cwd.createDirPath(io, host_dir);
    try cwd.createDir(io, home, .default_dir);
    const address = try std.Io.net.UnixAddress.init(socket);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);

    var pty: Pty = undefined;
    try pty.open(columns, rows);
    defer pty.close();
    var screen: Screen = .{ .terminal = try .init(io, gpa, .{ .cols = columns, .rows = rows }) };
    defer screen.terminal.deinit(gpa);
    var stream = screen.terminal.vtStream();
    defer stream.deinit();
    var tui = try Tui.start(&pty, root, project, state_dir, hangup);
    defer tui.stop(&pty);
    try readable(listener.socket.handle);
    const peer = try listener.accept(io);
    defer peer.close(io);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const init = switch (exercise) {
        .keys => INIT ++ ",\"context/compact\"]}}",
        .usage => INIT ++ ",\"x-ymir/usage\"]}}",
        .none => INIT ++ "]}}",
    };
    try exchange(peer, arena, .initialize, init);
    const notification = "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}\n";
    var initialized: [notification.len]u8 = undefined;
    // Read only this notification. The next request may already be in the socket.
    try readable(peer.socket.handle);
    var reader = peer.reader(io, &.{});
    try reader.interface.readSliceAll(&initialized);
    try testing.expectEqualStrings(notification, &initialized);
    const created = "{\"session\":{\"id\":\"s\",\"title\":\"Demo\",\"status\":\"idle\"}}";
    try exchange(peer, arena, .@"session/create", created);
    try exchange(peer, arena, .@"session/subscribe", SNAPSHOT);
    const session = if (exercise == .keys)
        SESSION ++ STATS ++ "}"
    else
        SESSION ++ NO_CONTEXT ++ "}";
    const footer = if (exercise == .keys) FOOTER_2_STATS else FOOTER_2_NO_CTX;
    try exchange(peer, arena, .@"session/read", session);
    try exchange(peer, arena, .@"settings/read", SETTINGS);
    if (exercise != .usage) {
        try screen.wait_for_text(&stream, &pty, &tui, "(fake) alpha · medium");
        try expect_grid(&screen, columns, rows, footer);
    }
    if (exercise == .usage) {
        try drive_usage(&screen, &stream, &pty, &tui, peer, arena);
    } else if (exercise == .keys) {
        try drive_keys(&screen, &stream, &pty, &tui, peer, arena);
    } else if (hangup == .default) {
        try write_all(pty.master, "/compact\r");
        try screen.wait_for_text(&stream, &pty, &tui, "This host does not support /compact");
    }
    if (hangup == .ignored) {
        pty.close_master();
    } else try write_all(pty.master, "/quit\r");
    try screen.wait_end(&stream, &pty, &tui);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, tui.term());
}

const Stream = @TypeOf(@as(*vt.Terminal, undefined).vtStream());

fn drive_usage(
    screen: *Screen,
    stream: *Stream,
    pty: *Pty,
    tui: *Tui,
    peer: std.Io.net.Stream,
    arena: std.mem.Allocator,
) !void {
    const usage = try request(peer, arena, .@"x-ymir/usage");
    try testing.expectEqualStrings("s", usage.params.object.get("session").?.string);
    try respond(peer, usage.id, "{\"value\":{\"version\":1,\"state\":\"fresh\"," ++
        "\"provider\":\"anthropic\",\"windows\":[" ++
        "{\"kind\":\"quota\",\"label\":\"wk\",\"used_fraction\":0.9}]}}");
    try screen.wait_for_text(stream, pty, tui, "wk 90%");
    try write_all(pty.master, "keep\x1bOR");
    try screen.wait_for_text(stream, pty, tui, "Claude usage");
    try screen.wait_for_text(stream, pty, tui, "Esc: close");
    try screen.wait_for_text(stream, pty, tui, "Weekly limit");
    try screen.wait_for_text(stream, pty, tui, "90% used");
    try write_all(pty.master, "ignored\x1b");
    try screen.wait_for_text(stream, pty, tui, "> keep");
    const shown = try screen.terminal.plainString(testing.allocator);
    defer testing.allocator.free(shown);
    try testing.expect(std.mem.find(u8, shown, "Claude usage") == null);
    try testing.expect(std.mem.find(u8, shown, "ignored") == null);
    try write_all(pty.master, "\x7f\x7f\x7f\x7f");
}

test "tui: provider usage" {
    try drive(20, 12, .usage, .default);
}

fn drive_keys(
    screen: *Screen,
    stream: *Stream,
    pty: *Pty,
    tui: *Tui,
    peer: std.Io.net.Stream,
    arena: std.mem.Allocator,
) !void {
    try write_all(pty.master, "\x1b[A");
    try screen.wait_for_text(stream, pty, tui, "> hello");
    try write_all(pty.master, "\x1b[Bfirst\x1b\rsecond\x1b[13;2uthird\r");
    const started = try request(peer, arena, .@"turn/start");
    try testing.expectEqualStrings("s", started.params.object.get("session").?.string);
    const input = started.params.object.get("input").?.object;
    try testing.expectEqualStrings("first\nsecond\nthird", input.get("text").?.string);
    try respond(peer, started.id, "{\"item\":\"next\",\"queued\":false,\"seq\":7}");
    try screen.wait_for_text(stream, pty, tui, "Working");
    try write_all(pty.master, "\x1b");
    const canceled = try request(peer, arena, .@"turn/interrupt");
    try testing.expectEqualStrings("s", canceled.params.object.get("session").?.string);
    try respond(peer, canceled.id, "{\"seq\":8}");
    try send(peer, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{" ++
        "\"session\":\"s\",\"seq\":7,\"type\":\"status.updated\",\"data\":{\"busy\":true}}}\n");
    try send(peer, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{" ++
        "\"session\":\"s\",\"seq\":8,\"type\":\"turn.completed\"," ++
        "\"data\":{\"status\":\"interrupted\"}}}\n");
    const stats = try request(peer, arena, .@"session/stats");
    try testing.expectEqualStrings("s", stats.params.object.get("session").?.string);
    const totals = "{\"context_tokens\":200000,\"context_window\":1000000,\"cost\":0.21}";
    try respond(peer, stats.id, totals);
    try screen.wait_for_text(stream, pty, tui, "$0.21  20%/1.0M");

    try write_all(pty.master, "/compact\r");
    const compact = try request(peer, arena, .@"context/compact");
    try testing.expectEqualStrings("s", compact.params.object.get("session").?.string);
    try respond(peer, compact.id, "{\"item\":\"\",\"seq\":8}");
    try exchange(peer, arena, .@"session/stats", STATS);
    try screen.wait_for_text(stream, pty, tui, FOOTER_2_STATS);

    try write_all(pty.master, "/settings\r");
    try exchange(peer, arena, .@"settings/read", SETTINGS);
    try screen.wait_for_text(stream, pty, tui, "[1 General]");
    try write_all(pty.master, "2");
    try screen.wait_for_text(stream, pty, tui, "[2 Model]");
    try write_all(pty.master, "\r");
    const models = "{\"models\":[{\"provider\":\"fake\",\"id\":\"alpha\"}," ++
        "{\"provider\":\"fake\",\"id\":\"beta\"}]}";
    try exchange(peer, arena, .@"model/list", models);
    try screen.wait_for_text(stream, pty, tui, "Models");
    try write_all(pty.master, "\x1b[B\r");
    const settings = try request(peer, arena, .@"settings/write");
    const params = settings.params.object;
    try testing.expectEqualStrings("s", params.get("session").?.string);
    try testing.expectEqualStrings("model", params.get("key").?.string);
    try testing.expectEqualStrings("session", params.get("scope").?.string);
    try testing.expectEqualStrings("fake/beta", params.get("value").?.string);
    try respond(peer, settings.id, "{\"rev\":2,\"seq\":8}");
    try screen.wait_for_text(stream, pty, tui, "(fake) beta · medium");
}

fn write_all(fd: posix.fd_t, bytes: []const u8) !void {
    const count = c.write(fd, bytes.ptr, bytes.len);
    if (count != bytes.len) return error.WriteFailed;
}

test "tui app: 80x24 chat grid, prompt, interrupt and model setting" {
    try drive(80, 24, .keys, .default);
}

test "tui app: 120x40 chat grid and quit" {
    try drive(120, 40, .none, .default);
}

test "tui app: the end of the terminal ends ymir-tui with exit 0" {
    try drive(80, 24, .none, .ignored);
}

fn respond_error(peer: std.Io.net.Stream, id: i64, kind: []const u8, message: []const u8) !void {
    var buffer: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writer.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32000," ++
            "\"message\":\"{s}\",\"data\":{{\"kind\":\"{s}\"}}}}}}\n",
        .{ id, message, kind },
    );
    try send(peer, writer.buffered());
}

fn wait_for_text_event(
    screen: *Screen,
    stream: *Stream,
    pty: *const Pty,
    tui: *Tui,
    needle: []const u8,
) !void {
    const gpa = testing.allocator;
    const deadline_ms = std.Io.Timestamp.now(testing.io, .awake).toMilliseconds() + TIMEOUT_MS;
    for (0..POLLS_MAX * 2) |_| {
        screen.pump(pty.master, stream);
        const text = try screen.terminal.plainString(gpa);
        defer gpa.free(text);
        if (std.mem.find(u8, text, needle) != null) return;
        if (tui.poll_end()) {
            std.debug.print("ymir-tui ended: {any}\n{s}\n", .{ tui.term(), text });
            return error.TuiEnded;
        }
        const remaining = deadline_ms - std.Io.Timestamp.now(testing.io, .awake).toMilliseconds();
        if (remaining <= 0) {
            std.debug.print("not on the screen: {s}\n{s}\n", .{ needle, text });
            return error.TextNotSeen;
        }
        var pfd = [1]c.pollfd{.{ .fd = pty.master, .events = c.POLL.IN, .revents = 0 }};
        _ = c.poll(&pfd, 1, @intCast(@min(remaining, 100)));
    }
    return error.TextNotSeen;
}

fn wait_end_event(screen: *Screen, stream: *Stream, pty: *const Pty, tui: *Tui) !void {
    const deadline_ms = std.Io.Timestamp.now(testing.io, .awake).toMilliseconds() + TIMEOUT_MS;
    for (0..POLLS_MAX * 2) |_| {
        if (pty.master >= 0) screen.pump(pty.master, stream);
        if (tui.poll_end()) {
            if (pty.master >= 0) screen.pump(pty.master, stream);
            return;
        }
        const remaining = deadline_ms - std.Io.Timestamp.now(testing.io, .awake).toMilliseconds();
        if (remaining <= 0) return error.TuiStillRuns;
        var pfd = [1]c.pollfd{.{ .fd = pty.master, .events = c.POLL.IN, .revents = 0 }};
        _ = c.poll(&pfd, 1, @intCast(@min(remaining, 100)));
    }
    return error.TuiStillRuns;
}

const SESSION_INIT_METHODS =
    \\ "project/sessions","session/create","session/subscribe","session/unsubscribe",
    \\ "session/read","session/update","x-ymir/session/trash","turn/start","turn/interrupt",
    \\ "settings/read","settings/write","model/list","session/stats"
;

const TestHarness = struct {
    root: []u8,
    project: [PATH_BYTES_MAX]u8 = undefined,
    project_len: usize = 0,
    home: [PATH_BYTES_MAX]u8 = undefined,
    home_len: usize = 0,
    state_dir: [PATH_BYTES_MAX]u8 = undefined,
    state_len: usize = 0,
    listener: std.Io.net.Server,

    fn init() !TestHarness {
        const io = testing.io;
        const gpa = testing.allocator;
        const cwd = std.Io.Dir.cwd();
        const root = try ymir_client.fixture.safe_root.create(gpa, io, null);
        errdefer gpa.free(root);
        errdefer cwd.deleteTree(io, root) catch |err|
            std.log.warn("tui test: {s} stays: {t}", .{ root, err });
        var self: TestHarness = .{
            .root = root,
            .listener = undefined,
        };
        const project = try std.mem.print(&self.project, "{s}/p", .{root});
        self.project_len = project.len;
        try ymir_client.fixture.init_project(gpa, io, root, project);
        const state_dir = try std.mem.print(&self.state_dir, "{s}/s", .{root});
        self.state_len = state_dir.len;
        var host_buffer: [PATH_BYTES_MAX]u8 = undefined;
        const host_dir = try std.mem.print(&host_buffer, "{s}/run/host", .{state_dir});
        const home = try std.mem.print(&self.home, "{s}/h", .{root});
        self.home_len = home.len;
        var socket_buffer: [PATH_BYTES_MAX]u8 = undefined;
        const socket = try std.mem.print(&socket_buffer, "{s}" ++ SOCKET_SUFFIX, .{state_dir});
        try ymir_client.fixture.safe_root.require(gpa, io, .{
            .root = root,
            .project = project,
            .paths = &.{ host_dir, home, socket },
        });
        try cwd.createDirPath(io, host_dir);
        try cwd.createDir(io, home, .default_dir);
        const address = try std.Io.net.UnixAddress.init(socket);
        self.listener = try address.listen(io, .{});
        return self;
    }

    fn deinit(self: *TestHarness) void {
        self.listener.deinit(testing.io);
        std.Io.Dir.cwd().deleteTree(testing.io, self.root) catch |err|
            std.log.warn("tui test: {s} stays: {t}", .{ self.root, err });
        testing.allocator.free(self.root);
    }

    fn project_path(self: *const TestHarness) []const u8 {
        return self.project[0..self.project_len];
    }

    fn home_path(self: *const TestHarness) []const u8 {
        return self.home[0..self.home_len];
    }

    fn state_path(self: *const TestHarness) []const u8 {
        return self.state_dir[0..self.state_len];
    }
};

fn handshake_peer(
    peer: std.Io.net.Stream,
    arena: std.mem.Allocator,
    host_projects_json: []const u8,
) !void {
    const init_reply = try std.fmt.allocPrint(
        arena,
        "{{\"protocol_version\":1,\"server_info\":{{\"name\":\"test host\",\"version\":\"1\"}}," ++
            "\"client\":{{\"id\":\"c\",\"level\":\"drive\"}}," ++
            "\"host\":{{\"id\":\"h\",\"projects\":{s}}}," ++
            "\"capabilities\":{{\"methods\":[" ++ SESSION_INIT_METHODS ++ "]}}}}",
        .{host_projects_json},
    );
    try exchange(peer, arena, .initialize, init_reply);
    const notification = "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}\n";
    var initialized: [notification.len]u8 = undefined;
    try readable(peer.socket.handle);
    var reader = peer.reader(testing.io, &.{});
    try reader.interface.readSliceAll(&initialized);
    try testing.expectEqualStrings(notification, &initialized);
}

fn empty_snapshot_json(arena: std.mem.Allocator, id: []const u8, title: []const u8) ![]const u8 {
    return std.fmt.allocPrint(
        arena,
        "{{\"last_seq\":1,\"snapshot\":{{\"snapshot_seq\":1,\"session\":{{" ++
            "\"id\":\"{s}\",\"title\":\"{s}\",\"status\":\"idle\",\"last_seq\":1}}," ++
            "\"items\":[]}}}}",
        .{ id, title },
    );
}

fn empty_read_json(arena: std.mem.Allocator, id: []const u8, title: []const u8) ![]const u8 {
    return std.fmt.allocPrint(
        arena,
        "{{\"session\":{{\"id\":\"{s}\",\"title\":\"{s}\",\"status\":\"idle\",\"last_seq\":1}}," ++
            "\"settings\":[{{\"key\":\"model\",\"value\":\"fake/alpha\"}}," ++
            "{{\"key\":\"thinking\",\"value\":\"medium\"}}," ++
            "{{\"key\":\"mode\",\"value\":\"ask\"}}],\"stats\":{s}}}",
        .{ id, title, NO_CONTEXT },
    );
}

test "tui session: default creates new session and subfolder shares git root" {
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    var h = try TestHarness.init();
    defer h.deinit();

    // Create subfolder inside the project (which has .git/ or acts as root).
    var sub_buf: [PATH_BYTES_MAX]u8 = undefined;
    const sub = try std.mem.print(&sub_buf, "{s}/pkg/sub", .{h.project_path()});
    try std.Io.Dir.cwd().createDirPath(io, sub);
    var sub_real_buf: [PATH_BYTES_MAX]u8 = undefined;
    const sub_real = try discover.real_folder(io, sub, &sub_real_buf);
    var proj_real_buf: [PATH_BYTES_MAX]u8 = undefined;
    const proj_real = try discover.real_folder(io, h.project_path(), &proj_real_buf);

    var pty: Pty = undefined;
    try pty.open(80, 24);
    defer pty.close();
    var screen: Screen = .{ .terminal = try .init(io, gpa, .{ .cols = 80, .rows = 24 }) };
    defer screen.terminal.deinit(gpa);
    var stream = screen.terminal.vtStream();
    defer stream.deinit();

    var tui = try Tui.start_args(
        &pty,
        h.root,
        h.project_path(),
        sub_real,
        h.state_path(),
        .default,
        &.{},
    );
    defer tui.stop(&pty);
    try readable(h.listener.socket.handle);
    const peer = try h.listener.accept(io);
    defer peer.close(io);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const projects_json = try std.fmt.allocPrint(
        arena,
        "[{{\"id\":\"p_git\",\"root\":\"{s}\"}}]",
        .{proj_real},
    );
    try handshake_peer(peer, arena, projects_json);

    // Default launch creates a fresh session under the git root project with subfolder cwd.
    const create_req = try request(peer, arena, .@"session/create");
    const params = create_req.params.object;
    try testing.expectEqualStrings("p_git", params.get("project").?.string);
    try testing.expectEqualStrings(sub_real, params.get("cwd").?.string);
    try respond(
        peer,
        create_req.id,
        "{\"session\":{\"id\":\"s_fresh\",\"title\":\"\",\"status\":\"idle\"}}",
    );
    try exchange(
        peer,
        arena,
        .@"session/subscribe",
        try empty_snapshot_json(arena, "s_fresh", ""),
    );
    try exchange(peer, arena, .@"session/read", try empty_read_json(arena, "s_fresh", ""));
    try exchange(peer, arena, .@"settings/read", SETTINGS);

    try wait_for_text_event(&screen, &stream, &pty, &tui, "/sub");
    try wait_for_text_event(&screen, &stream, &pty, &tui, "(fake) alpha · medium");
    try write_all(pty.master, "/quit\r");
    try wait_end_event(&screen, &stream, &pty, &tui);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, tui.term());
}

test "tui session: -c continues newest non-empty session and creates new when none" {
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    var h = try TestHarness.init();
    defer h.deinit();

    // Part A: skips 0-turn and child sessions, opens newest non-empty top-level session.
    {
        var pty: Pty = undefined;
        try pty.open(80, 24);
        defer pty.close();
        var screen: Screen = .{ .terminal = try .init(io, gpa, .{ .cols = 80, .rows = 24 }) };
        defer screen.terminal.deinit(gpa);
        var stream = screen.terminal.vtStream();
        defer stream.deinit();

        var tui = try Tui.start_args(
            &pty,
            h.root,
            h.project_path(),
            h.project_path(),
            h.state_path(),
            .default,
            &.{"-c"},
        );
        defer tui.stop(&pty);
        try readable(h.listener.socket.handle);
        const peer = try h.listener.accept(io);
        defer peer.close(io);

        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        try handshake_peer(peer, arena, "[]");

        const list_req = try request(peer, arena, .@"project/sessions");
        try respond(
            peer,
            list_req.id,
            "{\"sessions\":[" ++
                "{\"id\":\"s_zero\",\"title\":\"\",\"status\":\"idle\",\"events\":0}," ++
                "{\"id\":\"s_child\",\"title\":\"Sub\"," ++
                "\"parent\":{\"session\":\"s_prev\",\"item\":\"\"}," ++
                "\"status\":\"idle\",\"events\":5}," ++
                "{\"id\":\"s_prev\",\"title\":\"Previous\",\"status\":\"idle\",\"events\":4}" ++
                "]}",
        );
        const sub_req = try request(peer, arena, .@"session/subscribe");
        try testing.expectEqualStrings("s_prev", sub_req.params.object.get("session").?.string);
        try respond(peer, sub_req.id, try empty_snapshot_json(arena, "s_prev", "Previous"));
        try exchange(
            peer,
            arena,
            .@"session/read",
            try empty_read_json(arena, "s_prev", "Previous"),
        );
        try exchange(peer, arena, .@"settings/read", SETTINGS);

        try wait_for_text_event(&screen, &stream, &pty, &tui, "Previous");
        try wait_for_text_event(&screen, &stream, &pty, &tui, "(fake) alpha · medium");
        try write_all(pty.master, "/quit\r");
        try wait_end_event(&screen, &stream, &pty, &tui);
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, tui.term());
    }

    // Part B: only 0-turn sessions exist -> creates new session with notice.
    {
        var pty: Pty = undefined;
        try pty.open(80, 24);
        defer pty.close();
        var screen: Screen = .{ .terminal = try .init(io, gpa, .{ .cols = 80, .rows = 24 }) };
        defer screen.terminal.deinit(gpa);
        var stream = screen.terminal.vtStream();
        defer stream.deinit();

        var tui = try Tui.start_args(
            &pty,
            h.root,
            h.project_path(),
            h.project_path(),
            h.state_path(),
            .default,
            &.{"--continue"},
        );
        defer tui.stop(&pty);
        try readable(h.listener.socket.handle);
        const peer = try h.listener.accept(io);
        defer peer.close(io);

        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        try handshake_peer(peer, arena, "[]");

        const only_empty = "{\"sessions\":[{\"id\":\"s_empty\",\"status\":\"idle\",\"events\":0}]}";
        try exchange(peer, arena, .@"project/sessions", only_empty);
        const created_new = "{\"session\":{\"id\":\"s_new\",\"title\":\"\",\"status\":\"idle\"}}";
        try exchange(peer, arena, .@"session/create", created_new);
        try exchange(
            peer,
            arena,
            .@"session/subscribe",
            try empty_snapshot_json(arena, "s_new", ""),
        );
        try exchange(peer, arena, .@"session/read", try empty_read_json(arena, "s_new", ""));
        try exchange(peer, arena, .@"settings/read", SETTINGS);

        const notice_text = "No previous session; started new session";
        try wait_for_text_event(&screen, &stream, &pty, &tui, notice_text);
        try write_all(pty.master, "/quit\r");
        try wait_end_event(&screen, &stream, &pty, &tui);
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, tui.term());
    }
}

test "tui session: --session attaches directly and exits non-zero on not_found" {
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    var h = try TestHarness.init();
    defer h.deinit();
    var proj_real_buf: [PATH_BYTES_MAX]u8 = undefined;
    const proj_real = try discover.real_folder(io, h.project_path(), &proj_real_buf);

    // Part A: attaches directly passing root when project is unregistered.
    {
        var pty: Pty = undefined;
        try pty.open(80, 24);
        defer pty.close();
        var screen: Screen = .{ .terminal = try .init(io, gpa, .{ .cols = 80, .rows = 24 }) };
        defer screen.terminal.deinit(gpa);
        var stream = screen.terminal.vtStream();
        defer stream.deinit();

        var tui = try Tui.start_args(
            &pty,
            h.root,
            h.project_path(),
            h.project_path(),
            h.state_path(),
            .default,
            &.{ "--session", "s_direct" },
        );
        defer tui.stop(&pty);
        try readable(h.listener.socket.handle);
        const peer = try h.listener.accept(io);
        defer peer.close(io);

        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        try handshake_peer(peer, arena, "[]");

        const sub_req = try request(peer, arena, .@"session/subscribe");
        const params = sub_req.params.object;
        try testing.expectEqualStrings("s_direct", params.get("session").?.string);
        try testing.expectEqualStrings(proj_real, params.get("root").?.string);
        try testing.expectEqualStrings("full", params.get("snapshot").?.string);
        try respond(peer, sub_req.id, try empty_snapshot_json(arena, "s_direct", "Direct"));
        try exchange(
            peer,
            arena,
            .@"session/read",
            try empty_read_json(arena, "s_direct", "Direct"),
        );
        try exchange(peer, arena, .@"settings/read", SETTINGS);

        try wait_for_text_event(&screen, &stream, &pty, &tui, "Direct");
        try wait_for_text_event(&screen, &stream, &pty, &tui, "(fake) alpha · medium");
        try write_all(pty.master, "/quit\r");
        try wait_end_event(&screen, &stream, &pty, &tui);
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, tui.term());
    }

    // Part B: not_found exits non-zero with error message.
    {
        var pty: Pty = undefined;
        try pty.open(80, 24);
        defer pty.close();
        var screen: Screen = .{ .terminal = try .init(io, gpa, .{ .cols = 80, .rows = 24 }) };
        defer screen.terminal.deinit(gpa);
        var stream = screen.terminal.vtStream();
        defer stream.deinit();

        var tui = try Tui.start_args(
            &pty,
            h.root,
            h.project_path(),
            h.project_path(),
            h.state_path(),
            .default,
            &.{ "--session", "s_missing" },
        );
        defer tui.stop(&pty);
        try readable(h.listener.socket.handle);
        const peer = try h.listener.accept(io);
        defer peer.close(io);

        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        try handshake_peer(peer, arena, "[]");

        const sub_req = try request(peer, arena, .@"session/subscribe");
        try respond_error(peer, sub_req.id, "not_found", "no such session");
        try wait_end_event(&screen, &stream, &pty, &tui);
        try testing.expectEqual(std.process.Child.Term{ .exited = 1 }, tui.term());
        const shown = try screen.terminal.plainString(gpa);
        defer gpa.free(shown);
        try testing.expect(std.mem.find(u8, shown, "no such session") != null);
    }
}

test "tui session: /resume picker hides 0-turn rows, filters, renames, trashes, and switches" {
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    var h = try TestHarness.init();
    defer h.deinit();

    var pty: Pty = undefined;
    try pty.open(80, 24);
    defer pty.close();
    var screen: Screen = .{ .terminal = try .init(io, gpa, .{ .cols = 80, .rows = 24 }) };
    defer screen.terminal.deinit(gpa);
    var stream = screen.terminal.vtStream();
    defer stream.deinit();

    var tui = try Tui.start_args(
        &pty,
        h.root,
        h.project_path(),
        h.project_path(),
        h.state_path(),
        .default,
        &.{},
    );
    defer tui.stop(&pty);
    try readable(h.listener.socket.handle);
    const peer = try h.listener.accept(io);
    defer peer.close(io);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try handshake_peer(peer, arena, "[]");

    const init_created = "{\"session\":{\"id\":\"s_1\",\"title\":\"Initial\",\"status\":\"idle\"}}";
    try exchange(peer, arena, .@"session/create", init_created);
    try exchange(
        peer,
        arena,
        .@"session/subscribe",
        try empty_snapshot_json(arena, "s_1", "Initial"),
    );
    try exchange(peer, arena, .@"session/read", try empty_read_json(arena, "s_1", "Initial"));
    try exchange(peer, arena, .@"settings/read", SETTINGS);
    try wait_for_text_event(&screen, &stream, &pty, &tui, "Initial");
    try wait_for_text_event(&screen, &stream, &pty, &tui, "(fake) alpha · medium");

    // Open /resume picker.
    try write_all(pty.master, "/resume\r");
    const list_req = try request(peer, arena, .@"project/sessions");
    try respond(
        peer,
        list_req.id,
        "{\"sessions\":[" ++
            "{\"id\":\"s_zero\",\"title\":\"ZeroTurn\"," ++
            "\"last_active\":\"2025-02-01T10:00:00.000Z\",\"status\":\"idle\"," ++
            "\"size_bytes\":4096,\"events\":0}," ++
            "{\"id\":\"s_child\",\"title\":\"ChildSub\"," ++
            "\"parent\":{\"session\":\"s_new\",\"item\":\"\"}," ++
            "\"last_active\":\"2025-01-20T10:00:00.000Z\",\"status\":\"idle\"," ++
            "\"size_bytes\":8192,\"events\":5}," ++
            "{\"id\":\"s_new\",\"title\":\"Fix auth\"," ++
            "\"last_active\":\"2025-01-15T12:00:00.000Z\",\"status\":\"running\"," ++
            "\"size_bytes\":49152,\"events\":12}," ++
            "{\"id\":\"s_old\",\"title\":\"Refactor db\"," ++
            "\"last_active\":\"2024-12-01T08:00:00.000Z\",\"status\":\"idle\"," ++
            "\"held_outside\":true,\"size_bytes\":1572864,\"events\":8}" ++
            "]}",
    );
    try wait_for_text_event(&screen, &stream, &pty, &tui, "1.5 MB");
    {
        const shown = try screen.terminal.plainString(gpa);
        defer gpa.free(shown);
        try testing.expect(std.mem.find(u8, shown, "ZeroTurn") == null);
        try testing.expect(std.mem.find(u8, shown, "ChildSub") == null);
        const pos_new = std.mem.find(u8, shown, "● Fix auth") orelse return error.MissingNewRow;
        const pos_old = std.mem.find(u8, shown, "lock Refactor db") orelse
            return error.MissingOldRow;
        try testing.expect(pos_new < pos_old);
        try testing.expect(std.mem.find(u8, shown, "2025-01-15") != null);
        try testing.expect(std.mem.find(u8, shown, "48 KB") != null);
        try testing.expect(std.mem.find(u8, shown, "2024-12-01") != null);
        try testing.expect(std.mem.find(u8, shown, "1.5 MB") != null);
    }

    // Filter client-side.
    try write_all(pty.master, "ref");
    try wait_for_text_event(&screen, &stream, &pty, &tui, "/ref");
    {
        const shown = try screen.terminal.plainString(gpa);
        defer gpa.free(shown);
        try testing.expect(std.mem.find(u8, shown, "Refactor db") != null);
        try testing.expect(std.mem.find(u8, shown, "Fix auth") == null);
    }
    // Clear filter with 3 backspaces.
    try write_all(pty.master, "\x7f\x7f\x7f");
    try wait_for_text_event(&screen, &stream, &pty, &tui, "Fix auth");

    // Rename selected row (Fix auth) via Ctrl+R.
    try write_all(pty.master, "\x12");
    try wait_for_text_event(&screen, &stream, &pty, &tui, "Rename: Fix auth");
    try write_all(pty.master, " v2\r");
    const upd_req = try request(peer, arena, .@"session/update");
    try testing.expectEqualStrings("s_new", upd_req.params.object.get("session").?.string);
    try testing.expectEqualStrings("Fix auth v2", upd_req.params.object.get("title").?.string);
    const upd_reply = "{\"session\":{\"id\":\"s_new\",\"title\":\"Fix auth v2\"," ++
        "\"status\":\"running\",\"last_seq\":13},\"seq\":13}";
    try respond(peer, upd_req.id, upd_reply);
    try wait_for_text_event(&screen, &stream, &pty, &tui, "Fix auth v2");

    // Move down to Refactor db, press Ctrl+D, confirm with y.
    try write_all(pty.master, "\x1b[B\x04");
    try wait_for_text_event(&screen, &stream, &pty, &tui, "(y/n)");
    try write_all(pty.master, "y");
    const trash_req = try request(peer, arena, .@"x-ymir/session/trash");
    try testing.expectEqualStrings("s_old", trash_req.params.object.get("session").?.string);
    try respond(peer, trash_req.id, "{\"trashed\":true}");
    try wait_for_text_event(&screen, &stream, &pty, &tui, "Enter: open");
    {
        const shown = try screen.terminal.plainString(gpa);
        defer gpa.free(shown);
        try testing.expect(std.mem.find(u8, shown, "Refactor db") == null);
    }

    // Press Enter to switch to s_new: must unsubscribe s_1 then subscribe s_new. The subscribe
    // does not wait for the unsubscribe reply: both requests can come in one read.
    try write_all(pty.master, "\r");
    const unsub_req = try request(peer, arena, .@"session/unsubscribe");
    try testing.expectEqualStrings("s_1", unsub_req.params.object.get("session").?.string);
    const sub_req = try request(peer, arena, .@"session/subscribe");
    try respond(peer, unsub_req.id, "{}");
    try testing.expectEqualStrings("s_new", sub_req.params.object.get("session").?.string);
    try respond(peer, sub_req.id, try empty_snapshot_json(arena, "s_new", "Fix auth v2"));
    try exchange(
        peer,
        arena,
        .@"session/read",
        try empty_read_json(arena, "s_new", "Fix auth v2"),
    );
    try exchange(peer, arena, .@"settings/read", SETTINGS);
    try wait_for_text_event(&screen, &stream, &pty, &tui, "Fix auth v2");
    try wait_for_text_event(&screen, &stream, &pty, &tui, "(fake) alpha · medium");

    try write_all(pty.master, "/quit\r");
    try wait_end_event(&screen, &stream, &pty, &tui);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, tui.term());
}

test "tui session: -r opens picker without creating session; Esc exits 0 and n starts new" {
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    var h = try TestHarness.init();
    defer h.deinit();

    // Part A: -r + Esc exits 0 without ever calling session/create.
    {
        var pty: Pty = undefined;
        try pty.open(80, 24);
        defer pty.close();
        var screen: Screen = .{ .terminal = try .init(io, gpa, .{ .cols = 80, .rows = 24 }) };
        defer screen.terminal.deinit(gpa);
        var stream = screen.terminal.vtStream();
        defer stream.deinit();

        var tui = try Tui.start_args(
            &pty,
            h.root,
            h.project_path(),
            h.project_path(),
            h.state_path(),
            .default,
            &.{"-r"},
        );
        defer tui.stop(&pty);
        try readable(h.listener.socket.handle);
        const peer = try h.listener.accept(io);
        defer peer.close(io);

        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        try handshake_peer(peer, arena, "[]");

        try exchange(
            peer,
            arena,
            .@"project/sessions",
            "{\"sessions\":[{\"id\":\"s_a\",\"title\":\"Alpha\"," ++
                "\"last_active\":\"2025-01-10T00:00:00.000Z\",\"status\":\"idle\"," ++
                "\"size_bytes\":2048,\"events\":3}]}",
        );
        try wait_for_text_event(&screen, &stream, &pty, &tui, "Alpha");
        try write_all(pty.master, "\x1b");
        try wait_end_event(&screen, &stream, &pty, &tui);
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, tui.term());
    }

    // Part B: --resume + n starts a new session via session/create.
    {
        var pty: Pty = undefined;
        try pty.open(80, 24);
        defer pty.close();
        var screen: Screen = .{ .terminal = try .init(io, gpa, .{ .cols = 80, .rows = 24 }) };
        defer screen.terminal.deinit(gpa);
        var stream = screen.terminal.vtStream();
        defer stream.deinit();

        var tui = try Tui.start_args(
            &pty,
            h.root,
            h.project_path(),
            h.project_path(),
            h.state_path(),
            .default,
            &.{"--resume"},
        );
        defer tui.stop(&pty);
        try readable(h.listener.socket.handle);
        const peer = try h.listener.accept(io);
        defer peer.close(io);

        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        try handshake_peer(peer, arena, "[]");

        try exchange(peer, arena, .@"project/sessions", "{\"sessions\":[]}");
        try wait_for_text_event(&screen, &stream, &pty, &tui, "No sessions");
        try write_all(pty.master, "n");
        const created_r = "{\"session\":{\"id\":\"s_created\",\"title\":\"\",\"status\":\"idle\"}}";
        try exchange(peer, arena, .@"session/create", created_r);
        try exchange(
            peer,
            arena,
            .@"session/subscribe",
            try empty_snapshot_json(arena, "s_created", ""),
        );
        try exchange(peer, arena, .@"session/read", try empty_read_json(arena, "s_created", ""));
        try exchange(peer, arena, .@"settings/read", SETTINGS);
        try wait_for_text_event(&screen, &stream, &pty, &tui, "(fake) alpha · medium");
        try write_all(pty.master, "/quit\r");
        try wait_end_event(&screen, &stream, &pty, &tui);
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, tui.term());
    }
}

test "tui session: starting in HOME is refused with a hint" {
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    var h = try TestHarness.init();
    defer h.deinit();

    var pty: Pty = undefined;
    try pty.open(80, 24);
    defer pty.close();
    var screen: Screen = .{ .terminal = try .init(io, gpa, .{ .cols = 80, .rows = 24 }) };
    defer screen.terminal.deinit(gpa);
    var stream = screen.terminal.vtStream();
    defer stream.deinit();

    var tui = try Tui.start_args(
        &pty,
        h.root,
        h.project_path(),
        h.home_path(),
        h.state_path(),
        .default,
        &.{},
    );
    defer tui.stop(&pty);
    try wait_end_event(&screen, &stream, &pty, &tui);
    try testing.expectEqual(std.process.Child.Term{ .exited = 1 }, tui.term());
    const shown = try screen.terminal.plainString(gpa);
    defer gpa.free(shown);
    try testing.expect(std.mem.find(u8, shown, "home") != null);
    try testing.expect(std.mem.find(u8, shown, "project folder") != null);
}

const U1_INIT_METHODS = SESSION_INIT_METHODS ++ ",\"commands/list\",\"skills/set\"";
const U1_HINT_LINE =
    "/ commands · ? help · Ctrl+O tools · Ctrl+L model · Ctrl+S subagents · F3 usage";
const U1_COMMANDS_LIST =
    \\{"commands":[
    \\  {"name":"ymir-mode","description":"switch security mode","source":"extension"},
    \\  {"name":"ymir-trust","description":"trust this working tree","source":"extension"},
    \\  {"name":"reload_settings","description":"read settings and skills again",
    \\   "source":"extension"},
    \\  {"name":"extra-one","description":"first extra server command","source":"extension"},
    \\  {"name":"extra-two","description":"second extra server command","source":"extension"}
    \\],"skills":[
    \\  {"name":"zig-lang","description":"Zig 0.17.1 rules and APIs","on":false}
    \\]}
;

fn handshake_u1(peer: std.Io.net.Stream, arena: std.mem.Allocator) !void {
    const init_reply =
        "{\"protocol_version\":1,\"server_info\":{\"name\":\"test host\",\"version\":\"1\"}," ++
        "\"client\":{\"id\":\"c\",\"level\":\"drive\"}," ++
        "\"host\":{\"id\":\"h\",\"projects\":[]}," ++
        "\"capabilities\":{\"methods\":[" ++ U1_INIT_METHODS ++ "]}}";
    try exchange(peer, arena, .initialize, init_reply);
    const notification = "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}\n";
    var initialized: [notification.len]u8 = undefined;
    try readable(peer.socket.handle);
    var reader = peer.reader(testing.io, &.{});
    try reader.interface.readSliceAll(&initialized);
    try testing.expectEqualStrings(notification, &initialized);
}

fn wait_for_text_absent_event(
    screen: *Screen,
    stream: *Stream,
    pty: *const Pty,
    tui: *Tui,
    needle: []const u8,
) !void {
    const gpa = testing.allocator;
    const deadline_ms = std.Io.Timestamp.now(testing.io, .awake).toMilliseconds() + TIMEOUT_MS;
    for (0..POLLS_MAX * 2) |_| {
        screen.pump(pty.master, stream);
        const text = try screen.terminal.plainString(gpa);
        defer gpa.free(text);
        if (std.mem.find(u8, text, needle) == null) return;
        if (tui.poll_end()) {
            std.debug.print("ymir-tui ended: {any}\n{s}\n", .{ tui.term(), text });
            return error.TuiEnded;
        }
        const remaining = deadline_ms - std.Io.Timestamp.now(testing.io, .awake).toMilliseconds();
        if (remaining <= 0) {
            std.debug.print("still on the screen: {s}\n{s}\n", .{ needle, text });
            return error.TextStillSeen;
        }
        var pfd = [1]c.pollfd{.{ .fd = pty.master, .events = c.POLL.IN, .revents = 0 }};
        _ = c.poll(&pfd, 1, @intCast(@min(remaining, 100)));
    }
    return error.TextStillSeen;
}

test "tui u1: 80x24 hint line, / fuzzy popup, and /help overlay" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    var h = try TestHarness.init();
    defer h.deinit();

    var pty: Pty = undefined;
    try pty.open(80, 24);
    defer pty.close();
    var screen: Screen = .{ .terminal = try .init(io, gpa, .{ .cols = 80, .rows = 24 }) };
    defer screen.terminal.deinit(gpa);
    var stream = screen.terminal.vtStream();
    defer stream.deinit();

    var tui = try Tui.start_args(
        &pty,
        h.root,
        h.project_path(),
        h.project_path(),
        h.state_path(),
        .default,
        &.{},
    );
    defer tui.stop(&pty);
    try readable(h.listener.socket.handle);
    const peer = try h.listener.accept(io);
    defer peer.close(io);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try handshake_u1(peer, arena);

    const created = "{\"session\":{\"id\":\"s_u1\",\"title\":\"U1\",\"status\":\"idle\"}}";
    try exchange(peer, arena, .@"session/create", created);
    try exchange(
        peer,
        arena,
        .@"session/subscribe",
        try empty_snapshot_json(arena, "s_u1", "U1"),
    );
    try exchange(peer, arena, .@"session/read", try empty_read_json(arena, "s_u1", "U1"));

    // Verify settings/read requests thinking, mode, and theme (no stale tools_mode).
    const settings_req = try request(peer, arena, .@"settings/read");
    const keys = settings_req.params.object.get("keys").?.array.items;
    var asked_theme = false;
    for (keys) |item| {
        if (std.mem.eql(u8, item.string, "theme")) asked_theme = true;
        try testing.expect(!std.mem.eql(u8, item.string, "tools_mode"));
    }
    try testing.expect(asked_theme);
    try respond(
        peer,
        settings_req.id,
        "{\"settings\":[{\"key\":\"model\",\"value\":\"fake/alpha\"}," ++
            "{\"key\":\"thinking\",\"value\":\"medium\"}," ++
            "{\"key\":\"mode\",\"value\":\"ask\"}]}",
    );

    // Hydrate server commands + skills via commands/list.
    try exchange(peer, arena, .@"commands/list", U1_COMMANDS_LIST);

    // Idle screen shows the persistent key hint line.
    try wait_for_text_event(&screen, &stream, &pty, &tui, U1_HINT_LINE);

    // Typing / opens the fuzzy popup with built-ins, server commands, and scroll indicator.
    try write_all(pty.master, "/");
    try wait_for_text_event(&screen, &stream, &pty, &tui, "/help");
    try wait_for_text_event(&screen, &stream, &pty, &tui, "Show key bindings");
    try wait_for_text_event(&screen, &stream, &pty, &tui, "of 22");
    // Typing "he" fuzzy-filters to /help; Enter opens the keymap overlay.
    try write_all(pty.master, "he");
    try wait_for_text_absent_event(&screen, &stream, &pty, &tui, "/quit");
    try wait_for_text_event(&screen, &stream, &pty, &tui, "/help");
    try write_all(pty.master, "\r");
    try wait_for_text_event(&screen, &stream, &pty, &tui, "Keymap");
    try wait_for_text_event(&screen, &stream, &pty, &tui, "Editor");
    try wait_for_text_event(&screen, &stream, &pty, &tui, "Navigation");

    // Scroll down to verify the Overlays and Session groups, then Esc closes overlay.
    try write_all(pty.master, "\x1b[6~");
    try wait_for_text_event(&screen, &stream, &pty, &tui, "Overlays");
    try write_all(pty.master, "\x1b[6~");
    try wait_for_text_event(&screen, &stream, &pty, &tui, "Session");
    try write_all(pty.master, "\x1b");
    try wait_for_text_absent_event(&screen, &stream, &pty, &tui, "Keymap");
    try wait_for_text_event(&screen, &stream, &pty, &tui, U1_HINT_LINE);

    // '?' on empty prompt opens keymap overlay; 'q' closes it.
    try write_all(pty.master, "?");
    try wait_for_text_event(&screen, &stream, &pty, &tui, "Keymap");
    try write_all(pty.master, "q");
    try wait_for_text_absent_event(&screen, &stream, &pty, &tui, "Keymap");

    // Tab completes selected command into editor; Esc dismisses popup.
    try write_all(pty.master, "/relo\t");
    try wait_for_text_event(&screen, &stream, &pty, &tui, "> /reload_settings");
    try wait_for_text_absent_event(&screen, &stream, &pty, &tui, "read settings and skills again");
    // Clear editor (16 backspaces).
    try write_all(pty.master, "\x7f\x7f\x7f\x7f\x7f\x7f\x7f\x7f\x7f\x7f\x7f\x7f\x7f\x7f\x7f\x7f");
    try write_all(pty.master, "/quit\r");
    try wait_end_event(&screen, &stream, &pty, &tui);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, tui.term());
}

test "tui u1: 120x40 / fuzzy popup, skill entry, and ? keymap overlay" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    var h = try TestHarness.init();
    defer h.deinit();

    var pty: Pty = undefined;
    try pty.open(120, 40);
    defer pty.close();
    var screen: Screen = .{ .terminal = try .init(io, gpa, .{ .cols = 120, .rows = 40 }) };
    defer screen.terminal.deinit(gpa);
    var stream = screen.terminal.vtStream();
    defer stream.deinit();

    var tui = try Tui.start_args(
        &pty,
        h.root,
        h.project_path(),
        h.project_path(),
        h.state_path(),
        .default,
        &.{},
    );
    defer tui.stop(&pty);
    try readable(h.listener.socket.handle);
    const peer = try h.listener.accept(io);
    defer peer.close(io);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try handshake_u1(peer, arena);

    const created = "{\"session\":{\"id\":\"s_u1_wide\",\"title\":\"Wide\",\"status\":\"idle\"}}";
    try exchange(peer, arena, .@"session/create", created);
    try exchange(
        peer,
        arena,
        .@"session/subscribe",
        try empty_snapshot_json(arena, "s_u1_wide", "Wide"),
    );
    try exchange(peer, arena, .@"session/read", try empty_read_json(arena, "s_u1_wide", "Wide"));
    try exchange(
        peer,
        arena,
        .@"settings/read",
        "{\"settings\":[{\"key\":\"model\",\"value\":\"fake/alpha\"}," ++
            "{\"key\":\"thinking\",\"value\":\"medium\"}," ++
            "{\"key\":\"mode\",\"value\":\"ask\"}]}",
    );
    try exchange(peer, arena, .@"commands/list", U1_COMMANDS_LIST);

    // Hint line is shown on idle.
    try wait_for_text_event(&screen, &stream, &pty, &tui, U1_HINT_LINE);
    // Typing /zig fuzzy-matches /skill:zig-lang with its description; Esc dismisses popup.
    try write_all(pty.master, "/zig");
    try wait_for_text_event(&screen, &stream, &pty, &tui, "/skill:zig-lang");
    try wait_for_text_event(&screen, &stream, &pty, &tui, "Zig 0.17.1 rules and APIs");
    try write_all(pty.master, "\x1b");
    try wait_for_text_absent_event(&screen, &stream, &pty, &tui, "Zig 0.17.1 rules and APIs");

    // Clear /zig, press ? on empty prompt -> Editor/Navigation/Overlays, PgDn reveals Session.
    try write_all(pty.master, "\x7f\x7f\x7f\x7f?");
    try wait_for_text_event(&screen, &stream, &pty, &tui, "Editor");
    try wait_for_text_event(&screen, &stream, &pty, &tui, "Navigation");
    try wait_for_text_event(&screen, &stream, &pty, &tui, "Overlays");
    try write_all(pty.master, "\x1b[6~");
    try wait_for_text_event(&screen, &stream, &pty, &tui, "Session");
    try write_all(pty.master, "\x1b");
    try wait_for_text_absent_event(&screen, &stream, &pty, &tui, "Keymap");

    try write_all(pty.master, "/quit\r");
    try wait_end_event(&screen, &stream, &pty, &tui);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, tui.term());
}

const CellPos = struct { x: u16, y: u16 };

fn vt_cell_style(terminal: *vt.Terminal, x: u16, y: u16) vt.Style {
    const pages = &terminal.screens.active.pages;
    return pages.getCell(.{ .active = .{ .x = x, .y = y } }).?.style();
}

fn vt_find_ascii(terminal: *vt.Terminal, needle: []const u8) ?CellPos {
    const pages = &terminal.screens.active.pages;
    for (0..terminal.rows) |row_idx| {
        const y: u16 = @intCast(row_idx);
        var col: usize = 0;
        while (col + needle.len <= terminal.cols) : (col += 1) {
            var matched = true;
            for (needle, 0..) |ch, i| {
                const got = pages.getCell(.{ .active = .{ .x = @intCast(col + i), .y = y } }).?;
                const cp = got.cell.content.codepoint.data;
                if (cp != ch) {
                    matched = false;
                    break;
                }
            }
            if (matched) return .{ .x = @intCast(col), .y = y };
        }
    }
    return null;
}

fn vt_find_codepoint(terminal: *vt.Terminal, cp: u21) ?CellPos {
    const pages = &terminal.screens.active.pages;
    for (0..terminal.rows) |row_idx| {
        const y: u16 = @intCast(row_idx);
        for (0..terminal.cols) |col_idx| {
            const x: u16 = @intCast(col_idx);
            const got = pages.getCell(.{ .active = .{ .x = x, .y = y } }).?;
            if (got.cell.content.codepoint.data == cp) return .{ .x = x, .y = y };
        }
    }
    return null;
}

fn vt_expect_fg_rgb(terminal: *vt.Terminal, x: u16, y: u16, r: u8, g: u8, b: u8) !void {
    const style = vt_cell_style(terminal, x, y);
    switch (style.fg_color.value()) {
        .rgb => |rgb| {
            try testing.expectEqual(r, rgb.r);
            try testing.expectEqual(g, rgb.g);
            try testing.expectEqual(b, rgb.b);
        },
        else => |other| {
            std.debug.print(
                "expected fg rgb({d},{d},{d}) at ({d},{d}), got {any}\n",
                .{ r, g, b, x, y, other },
            );
            return error.TestExpectedEqual;
        },
    }
}

fn vt_expect_bg_rgb(terminal: *vt.Terminal, x: u16, y: u16, r: u8, g: u8, b: u8) !void {
    const style = vt_cell_style(terminal, x, y);
    switch (style.bg_color.value()) {
        .rgb => |rgb| {
            try testing.expectEqual(r, rgb.r);
            try testing.expectEqual(g, rgb.g);
            try testing.expectEqual(b, rgb.b);
        },
        else => |other| {
            std.debug.print(
                "expected bg rgb({d},{d},{d}) at ({d},{d}), got {any}\n",
                .{ r, g, b, x, y, other },
            );
            return error.TestExpectedEqual;
        },
    }
}

fn vt_count_ascii(terminal: *vt.Terminal, needle: []const u8) usize {
    const pages = &terminal.screens.active.pages;
    var hits: usize = 0;
    for (0..terminal.rows) |row_idx| {
        const y: u16 = @intCast(row_idx);
        var col: usize = 0;
        while (col + needle.len <= terminal.cols) : (col += 1) {
            var matched = true;
            for (needle, 0..) |ch, i| {
                const got = pages.getCell(.{ .active = .{ .x = @intCast(col + i), .y = y } }).?;
                if (got.cell.content.codepoint.data != ch) {
                    matched = false;
                    break;
                }
            }
            if (matched) hits += 1;
        }
    }
    return hits;
}

fn vt_expect_no_inverse(terminal: *vt.Terminal, max_row: u16) !void {
    const pages = &terminal.screens.active.pages;
    const rows = @min(max_row, terminal.rows);
    for (0..rows) |row_idx| {
        const y: u16 = @intCast(row_idx);
        for (0..terminal.cols) |col_idx| {
            const x: u16 = @intCast(col_idx);
            const style = pages.getCell(.{ .active = .{ .x = x, .y = y } }).?.style();
            try testing.expect(!style.flags.inverse);
        }
    }
}

fn vt_expect_no_rgb(terminal: *vt.Terminal) !void {
    const pages = &terminal.screens.active.pages;
    for (0..terminal.rows) |row_idx| {
        const y: u16 = @intCast(row_idx);
        for (0..terminal.cols) |col_idx| {
            const x: u16 = @intCast(col_idx);
            const style = pages.getCell(.{ .active = .{ .x = x, .y = y } }).?.style();
            try testing.expect(style.fg_color.value() == .none);
            try testing.expect(style.bg_color.value() == .none);
        }
    }
}

test "tui u2 theme: 80x24 framed editor borders, busy indicator, and NO_COLOR stripping" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;

    // Part 1: truecolor Targino framed editor borders + busy status in top rule.
    {
        var h = try TestHarness.init();
        defer h.deinit();

        var pty: Pty = undefined;
        try pty.open(80, 24);
        defer pty.close();
        var screen: Screen = .{ .terminal = try .init(io, gpa, .{ .cols = 80, .rows = 24 }) };
        defer screen.terminal.deinit(gpa);
        var stream = screen.terminal.vtStream();
        defer stream.deinit();

        var tui = try Tui.start_env(
            &pty,
            h.root,
            h.project_path(),
            h.project_path(),
            h.state_path(),
            .default,
            &.{},
            &.{"COLORTERM=truecolor"},
        );
        defer tui.stop(&pty);
        try readable(h.listener.socket.handle);
        const peer = try h.listener.accept(io);
        defer peer.close(io);

        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        try handshake_u1(peer, arena);
        try exchange(
            peer,
            arena,
            .@"session/create",
            "{\"session\":{\"id\":\"s_u2_t\",\"title\":\"Theme\",\"status\":\"idle\"}}",
        );
        try exchange(
            peer,
            arena,
            .@"session/subscribe",
            try empty_snapshot_json(arena, "s_u2_t", "Theme"),
        );
        try exchange(peer, arena, .@"session/read", try empty_read_json(arena, "s_u2_t", "Theme"));
        const settings_req = try request(peer, arena, .@"settings/read");
        const keys = settings_req.params.object.get("keys").?.array.items;
        var asked_theme = false;
        for (keys) |item| {
            if (std.mem.eql(u8, item.string, "theme")) asked_theme = true;
        }
        try testing.expect(asked_theme);
        try respond(
            peer,
            settings_req.id,
            "{\"settings\":[{\"key\":\"model\",\"value\":\"fake/alpha\"}," ++
                "{\"key\":\"thinking\",\"value\":\"medium\"}," ++
                "{\"key\":\"mode\",\"value\":\"ask\"}," ++
                "{\"key\":\"tools_mode\",\"value\":\"codemode\"}," ++
                "{\"key\":\"theme\",\"value\":\"targino\"}]}",
        );
        try exchange(peer, arena, .@"commands/list", U1_COMMANDS_LIST);

        // Expect ─ (U+2500) framing the prompt box in Targino border_focus (#715569).
        try wait_for_text_event(&screen, &stream, &pty, &tui, "────");
        const rule_pos = vt_find_codepoint(&screen.terminal, 0x2500) orelse
            return error.MissingBorder;
        try vt_expect_fg_rgb(&screen.terminal, rule_pos.x, rule_pos.y, 0x71, 0x55, 0x69);

        // Emit status.updated busy=true -> top border embeds busy indicator.
        try send(
            peer,
            "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"session\":\"s_u2_t\"," ++
                "\"seq\":2,\"type\":\"status.updated\",\"data\":{\"busy\":true}}}\n",
        );
        try wait_for_text_event(&screen, &stream, &pty, &tui, "Working");

        try write_all(pty.master, "/quit\r");
        try wait_end_event(&screen, &stream, &pty, &tui);
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, tui.term());
    }

    // Part 2: NO_COLOR=1 strips all RGB/palette colors while keeping bold/dim structure.
    {
        var h = try TestHarness.init();
        defer h.deinit();

        var pty: Pty = undefined;
        try pty.open(80, 24);
        defer pty.close();
        var screen: Screen = .{ .terminal = try .init(io, gpa, .{ .cols = 80, .rows = 24 }) };
        defer screen.terminal.deinit(gpa);
        var stream = screen.terminal.vtStream();
        defer stream.deinit();

        var tui = try Tui.start_env(
            &pty,
            h.root,
            h.project_path(),
            h.project_path(),
            h.state_path(),
            .default,
            &.{},
            &.{ "COLORTERM=truecolor", "NO_COLOR=1" },
        );
        defer tui.stop(&pty);
        try readable(h.listener.socket.handle);
        const peer = try h.listener.accept(io);
        defer peer.close(io);

        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        try handshake_u1(peer, arena);
        try exchange(
            peer,
            arena,
            .@"session/create",
            "{\"session\":{\"id\":\"s_u2_nc\",\"title\":\"NoColor\",\"status\":\"idle\"}}",
        );
        try exchange(
            peer,
            arena,
            .@"session/subscribe",
            try empty_snapshot_json(arena, "s_u2_nc", "NoColor"),
        );
        try exchange(
            peer,
            arena,
            .@"session/read",
            try empty_read_json(arena, "s_u2_nc", "NoColor"),
        );
        try exchange(
            peer,
            arena,
            .@"settings/read",
            "{\"settings\":[{\"key\":\"model\",\"value\":\"fake/alpha\"}," ++
                "{\"key\":\"thinking\",\"value\":\"medium\"}," ++
                "{\"key\":\"mode\",\"value\":\"ask\"}," ++
                "{\"key\":\"tools_mode\",\"value\":\"codemode\"}," ++
                "{\"key\":\"theme\",\"value\":\"targino\"}]}",
        );
        try exchange(peer, arena, .@"commands/list", U1_COMMANDS_LIST);

        try wait_for_text_event(&screen, &stream, &pty, &tui, "────");
        try vt_expect_no_rgb(&screen.terminal);

        // Hint line keeps dim (faint) attribute even with NO_COLOR=1.
        const hint_pos = vt_find_ascii(&screen.terminal, "/ commands") orelse
            return error.MissingHint;
        try testing.expect(vt_cell_style(&screen.terminal, hint_pos.x, hint_pos.y).flags.faint);

        try write_all(pty.master, "/quit\r");
        try wait_end_event(&screen, &stream, &pty, &tui);
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, tui.term());
    }
}

test "tui u2 blocks: 120x40 user card, markdown, inline code, fenced highlights, notices" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    var h = try TestHarness.init();
    defer h.deinit();

    var pty: Pty = undefined;
    try pty.open(120, 40);
    defer pty.close();
    var screen: Screen = .{ .terminal = try .init(io, gpa, .{ .cols = 120, .rows = 40 }) };
    defer screen.terminal.deinit(gpa);
    var stream = screen.terminal.vtStream();
    defer stream.deinit();

    var tui = try Tui.start_env(
        &pty,
        h.root,
        h.project_path(),
        h.project_path(),
        h.state_path(),
        .default,
        &.{},
        &.{"COLORTERM=truecolor"},
    );
    defer tui.stop(&pty);
    try readable(h.listener.socket.handle);
    const peer = try h.listener.accept(io);
    defer peer.close(io);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try handshake_u1(peer, arena);
    try exchange(
        peer,
        arena,
        .@"session/create",
        "{\"session\":{\"id\":\"s_u2_b\",\"title\":\"Blocks\",\"status\":\"idle\"}}",
    );

    // Byte offsets in the agent markdown text below:
    // "# Plan\n" (7) + "See `build.zig` and [docs](https://example.com).\n" (49) -> 56
    // "- [x] Done\n" (11) -> 67, "- [ ] Todo\n" (11) -> 78, "> Note line\n" (12) -> 90
    // table lines (17+10+15=42) -> 132, "```zig\n" (7) -> 139
    // "const" at 139 len 5 (role 1 = keyword #a1495c); "\"hi\"" at 151 len 4 (role 8 = string).
    const snap =
        "{\"last_seq\":5,\"snapshot\":{\"snapshot_seq\":5," ++
        "\"session\":{\"id\":\"s_u2_b\",\"title\":\"Blocks\",\"status\":\"idle\"," ++
        "\"last_seq\":5}," ++
        "\"items\":[" ++
        "{\"id\":\"u1\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
        "\"data\":{\"text\":\"Check the build\"}}," ++
        "{\"id\":\"a1\",\"kind\":\"agent_message\",\"status\":\"completed\",\"data\":{" ++
        "\"text\":\"# Plan\\nSee `build.zig` and [docs](https://example.com).\\n" ++
        "- [x] Done\\n- [ ] Todo\\n> Note line\\n| Step | State |\\n|---|---|\\n" ++
        "| Check | ok |\\n```zig\\nconst msg = \\\"hi\\\";\\n```\"," ++
        "\"x-ymir/highlight\":[{\"field\":\"text\",\"spans\":[[139,5,1],[151,4,8]]}]}}," ++
        "{\"id\":\"n1\",\"kind\":\"notice\",\"status\":\"completed\"," ++
        "\"data\":{\"level\":\"warning\",\"code\":\"interrupted\",\"text\":\"Interrupted\"}}," ++
        "{\"id\":\"n2\",\"kind\":\"notice\",\"status\":\"completed\"," ++
        "\"data\":{\"level\":\"error\",\"text\":\"Provider failed\"}}," ++
        "{\"id\":\"n3\",\"kind\":\"notice\",\"status\":\"completed\"," ++
        "\"data\":{\"level\":\"info\",\"text\":\"Saved state\"}}]}}";
    try exchange(peer, arena, .@"session/subscribe", snap);
    try exchange(peer, arena, .@"session/read", try empty_read_json(arena, "s_u2_b", "Blocks"));
    try exchange(
        peer,
        arena,
        .@"settings/read",
        "{\"settings\":[{\"key\":\"model\",\"value\":\"fake/alpha\"}," ++
            "{\"key\":\"thinking\",\"value\":\"medium\"}," ++
            "{\"key\":\"mode\",\"value\":\"ask\"}," ++
            "{\"key\":\"tools_mode\",\"value\":\"codemode\"}," ++
            "{\"key\":\"theme\",\"value\":\"targino\"}]}",
    );
    try exchange(peer, arena, .@"commands/list", U1_COMMANDS_LIST);

    try wait_for_text_event(&screen, &stream, &pty, &tui, "Saved state");

    // 1. User card: #191319 bg + left accent bar ▎ (#995464).
    const bar_pos = vt_find_codepoint(&screen.terminal, 0x258E) orelse return error.MissingUserBar;
    try vt_expect_fg_rgb(&screen.terminal, bar_pos.x, bar_pos.y, 0x99, 0x54, 0x64);
    try vt_expect_bg_rgb(&screen.terminal, bar_pos.x, bar_pos.y, 0x19, 0x13, 0x19);
    const user_pos = vt_find_ascii(&screen.terminal, "Check the build") orelse
        return error.MissingUserText;
    try vt_expect_bg_rgb(&screen.terminal, user_pos.x, user_pos.y, 0x19, 0x13, 0x19);

    // 2. Assistant prose aligns on the 2-col left rail, default bg, zero inverse SGR.
    try vt_expect_no_inverse(&screen.terminal, 34);
    const see_pos = vt_find_ascii(&screen.terminal, "See ") orelse return error.MissingProse;
    try testing.expectEqual(@as(u16, 2), see_pos.x);
    const see_style = vt_cell_style(&screen.terminal, see_pos.x, see_pos.y);
    try testing.expect(see_style.bg_color.value() == .none);
    const code_pos = vt_find_ascii(&screen.terminal, "build.zig") orelse
        return error.MissingInlineCode;
    const code_style = vt_cell_style(&screen.terminal, code_pos.x, code_pos.y);
    try testing.expect(!code_style.flags.inverse);
    try vt_expect_fg_rgb(&screen.terminal, code_pos.x, code_pos.y, 0xc5, 0x8d, 0x5d);

    // 3. Markdown structures: heading, task list on 2-col rail, quote, table, OSC 8 link.
    const head_pos = vt_find_ascii(&screen.terminal, "Plan") orelse return error.MissingHeading;
    try testing.expectEqual(@as(u16, 2), head_pos.x);
    try testing.expect(vt_cell_style(&screen.terminal, head_pos.x, head_pos.y).flags.bold);
    const done_pos = vt_find_codepoint(&screen.terminal, 0x2611) orelse return error.MissingDone;
    try testing.expectEqual(@as(u16, 2), done_pos.x);
    try testing.expect(vt_find_codepoint(&screen.terminal, 0x2610) != null); // ☐
    try testing.expect(vt_find_ascii(&screen.terminal, "Note line") != null);
    try testing.expect(vt_find_ascii(&screen.terminal, "Check") != null);
    const link_pos = vt_find_ascii(&screen.terminal, "docs") orelse return error.MissingLink;
    const link_style = vt_cell_style(&screen.terminal, link_pos.x, link_pos.y);
    try testing.expect(link_style.flags.underline != .none);
    try vt_expect_fg_rgb(&screen.terminal, link_pos.x, link_pos.y, 0x99, 0x54, 0x64);
    const link_pages = &screen.terminal.screens.active.pages;
    const link_cell = link_pages.getCell(.{ .active = .{ .x = link_pos.x, .y = link_pos.y } }).?;
    try testing.expect(link_cell.cell.hyperlink);

    // 4. Fenced code block on #191319 surface with HighlightRole RGB spans.
    const kw_pos = vt_find_ascii(&screen.terminal, "const") orelse return error.MissingFenceKw;
    try vt_expect_bg_rgb(&screen.terminal, kw_pos.x, kw_pos.y, 0x19, 0x13, 0x19);
    try vt_expect_fg_rgb(&screen.terminal, kw_pos.x, kw_pos.y, 0xa1, 0x49, 0x5c);
    const str_pos = vt_find_ascii(&screen.terminal, "\"hi\"") orelse return error.MissingFenceStr;
    try vt_expect_bg_rgb(&screen.terminal, str_pos.x, str_pos.y, 0x19, 0x13, 0x19);
    try vt_expect_fg_rgb(&screen.terminal, str_pos.x, str_pos.y, 0xb1, 0x6d, 0x8a);

    // 5. Notices: warning (#af7c55) + hint, error (#d98592 / danger_text), info box.
    const warn_pos = vt_find_ascii(&screen.terminal, "Interrupted") orelse
        return error.MissingWarnNotice;
    try vt_expect_fg_rgb(&screen.terminal, warn_pos.x, warn_pos.y, 0xaf, 0x7c, 0x55);
    try testing.expect(vt_find_ascii(&screen.terminal, "Send a message or /resume") != null);
    const err_title = vt_find_ascii(&screen.terminal, "Error") orelse return error.MissingErrTitle;
    try vt_expect_fg_rgb(&screen.terminal, err_title.x, err_title.y, 0xd9, 0x85, 0x92);
    const err_body = vt_find_ascii(&screen.terminal, "Provider failed") orelse
        return error.MissingErrBody;
    try testing.expectEqual(@as(u16, 2), err_body.x);
    try vt_expect_fg_rgb(&screen.terminal, err_body.x, err_body.y, 171, 131, 134);

    try write_all(pty.master, "/quit\r");
    try wait_end_event(&screen, &stream, &pty, &tui);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, tui.term());
}

test "tui u2 tools: 120x40 codemode nesting, highlights, read, diff, command, Ctrl+O" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    var h = try TestHarness.init();
    defer h.deinit();

    var pty: Pty = undefined;
    try pty.open(120, 60);
    defer pty.close();
    var screen: Screen = .{ .terminal = try .init(io, gpa, .{ .cols = 120, .rows = 60 }) };
    defer screen.terminal.deinit(gpa);
    var stream = screen.terminal.vtStream();
    defer stream.deinit();

    var tui = try Tui.start_env(
        &pty,
        h.root,
        h.project_path(),
        h.project_path(),
        h.state_path(),
        .default,
        &.{},
        &.{"COLORTERM=truecolor"},
    );
    defer tui.stop(&pty);
    try readable(h.listener.socket.handle);
    const peer = try h.listener.accept(io);
    defer peer.close(io);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try handshake_u1(peer, arena);
    try exchange(
        peer,
        arena,
        .@"session/create",
        "{\"session\":{\"id\":\"s_u2_tools\",\"title\":\"Tools\",\"status\":\"idle\"}}",
    );

    // Lua: "local" [0,5] role 1 (#a1495c), "\"src/a.zig\"" [20,11] role 8 (#b16d8a).
    // Read: "pub" [0,3] role 1 (#a1495c).
    // Patch: "const" at 19 & 39 (role 1), "2" at 55 (role 10 = number #d16d8a).
    const snap =
        "{\"last_seq\":7,\"snapshot\":{\"snapshot_seq\":7," ++
        "\"session\":{\"id\":\"s_u2_tools\",\"title\":\"Tools\",\"status\":\"idle\"," ++
        "\"last_seq\":7},\"items\":[" ++
        "{\"id\":\"cm1\",\"kind\":\"tool_call\",\"status\":\"completed\",\"data\":{" ++
        "\"tool\":\"codemode\",\"duration_ms\":142," ++
        "\"args\":{\"code\":\"local a = read{path=\\\"src/a.zig\\\"}\\n" ++
        "local b = edit{path=\\\"src/a.zig\\\"}\\nlocal c = run{cmd=\\\"zig build\\\"}\\n" ++
        "local d = \\\"line4\\\"\\nlocal e = \\\"line5\\\"\\nlocal f = \\\"line6\\\"\"}," ++
        "\"x-ymir/highlight\":[{\"field\":\"args.code\",\"spans\":[[0,5,1],[20,11,8]]}]}}," ++
        "{\"id\":\"c1\",\"kind\":\"tool_call\",\"status\":\"completed\",\"data\":{" ++
        "\"tool\":\"read\",\"parent\":\"cm1\",\"duration_ms\":12," ++
        "\"args\":{\"path\":\"src/a.zig\"}}}," ++
        "{\"id\":\"c2\",\"kind\":\"tool_call\",\"status\":\"completed\",\"data\":{" ++
        "\"tool\":\"edit\",\"parent\":\"cm1\",\"duration_ms\":18," ++
        "\"args\":{\"path\":\"src/a.zig\"}}}," ++
        "{\"id\":\"c3\",\"kind\":\"tool_call\",\"status\":\"failed\",\"data\":{" ++
        "\"tool\":\"bash\",\"parent\":\"cm1\",\"duration_ms\":85," ++
        "\"args\":{\"command\":\"zig build\"},\"error\":\"compile failed\"}}," ++
        "{\"id\":\"rd1\",\"kind\":\"tool_call\",\"status\":\"completed\",\"data\":{" ++
        "\"tool\":\"read\",\"duration_ms\":8,\"args\":{\"path\":\"src/lib.zig\"}," ++
        "\"output\":\"pub const r_line1 = 1;\\nr_line2\\nr_line3\\nr_line4\\n" ++
        "r_line5\\nr_line6\\nr_line7\\nr_line8\"," ++
        "\"x-ymir/highlight\":[{\"field\":\"output\",\"spans\":[[0,3,1]]}]}}," ++
        "{\"id\":\"ed1\",\"kind\":\"tool_call\",\"status\":\"completed\",\"data\":{" ++
        "\"tool\":\"edit\",\"duration_ms\":21,\"args\":{\"path\":\"src/app.zig\"}," ++
        "\"result\":{\"patch\":\"@@ -10,2 +10,2 @@\\n-const old_val = 1;\\n" ++
        "+const new_val = 2;\\n return ok;\\n\"}," ++
        "\"x-ymir/highlight\":[{\"field\":\"result.patch\"," ++
        "\"spans\":[[19,5,1],[39,5,1],[55,1,10]]}]}}," ++
        "{\"id\":\"cmd1\",\"kind\":\"command\",\"status\":\"failed\",\"data\":{" ++
        "\"command\":\"zig test\",\"exit\":2," ++
        "\"output\":\"err1\\nerr2\\nerr3\\nerr4\\nerr5\\nerr6\\nerr7\\nerr8\"}}]}}";
    try exchange(peer, arena, .@"session/subscribe", snap);
    try exchange(peer, arena, .@"session/read", try empty_read_json(arena, "s_u2_tools", "Tools"));
    try exchange(
        peer,
        arena,
        .@"settings/read",
        "{\"settings\":[{\"key\":\"model\",\"value\":\"fake/alpha\"}," ++
            "{\"key\":\"thinking\",\"value\":\"medium\"}," ++
            "{\"key\":\"mode\",\"value\":\"ask\"}," ++
            "{\"key\":\"tools_mode\",\"value\":\"codemode\"}," ++
            "{\"key\":\"theme\",\"value\":\"targino\"}]}",
    );
    try exchange(peer, arena, .@"commands/list", U1_COMMANDS_LIST);

    // Wait for the command tail at the bottom of the transcript to render.
    try wait_for_text_event(&screen, &stream, &pty, &tui, "err8");
    try vt_expect_no_inverse(&screen.terminal, 34);

    // 1. The closed script card says what the script did, with no code and no calls.
    try testing.expect(vt_find_ascii(&screen.terminal, "Script") != null);
    try testing.expect(vt_find_ascii(&screen.terminal, "1 edit") != null);
    try testing.expect(vt_find_ascii(&screen.terminal, "1 failed call") != null);
    try testing.expect(vt_find_ascii(&screen.terminal, "1 read") != null);
    try testing.expect(vt_find_ascii(&screen.terminal, "local b") == null);
    try testing.expect(vt_find_codepoint(&screen.terminal, 0x2514) == null);
    try testing.expect(vt_find_ascii(&screen.terminal, "Ctrl+O to expand") != null);

    // 2. Standalone read output: collapsed to 6 lines + output highlight span.
    const rd_kw = vt_find_ascii(&screen.terminal, "pub") orelse return error.MissingReadKw;
    try vt_expect_bg_rgb(&screen.terminal, rd_kw.x, rd_kw.y, 0x19, 0x13, 0x19);
    try vt_expect_fg_rgb(&screen.terminal, rd_kw.x, rd_kw.y, 0xa1, 0x49, 0x5c);
    try testing.expect(vt_find_ascii(&screen.terminal, "r_line6") != null);
    try testing.expect(vt_find_ascii(&screen.terminal, "r_line7") == null);

    // 3. Edit unified diff: line numbers (#493441), remove bg (#2e151b) + patch_code fg (#a1495c),
    //    add bg (#14221d) + patch_code fg (#a1495c).
    const old_pos = vt_find_ascii(&screen.terminal, "const old_val") orelse
        return error.MissingDiffOld;
    try vt_expect_bg_rgb(&screen.terminal, old_pos.x, old_pos.y, 0x2e, 0x15, 0x1b);
    try vt_expect_fg_rgb(&screen.terminal, old_pos.x, old_pos.y, 0xa1, 0x49, 0x5c);
    const new_pos = vt_find_ascii(&screen.terminal, "const new_val") orelse
        return error.MissingDiffNew;
    try vt_expect_bg_rgb(&screen.terminal, new_pos.x, new_pos.y, 0x14, 0x22, 0x1d);
    try vt_expect_fg_rgb(&screen.terminal, new_pos.x, new_pos.y, 0xa1, 0x49, 0x5c);
    // Gutter line number 10 (#493441), - (#9d2640), + (#1a563f).
    try vt_expect_fg_rgb(&screen.terminal, 4, old_pos.y, 0x49, 0x34, 0x41);
    try vt_expect_fg_rgb(&screen.terminal, old_pos.x - 2, old_pos.y, 0x9d, 0x26, 0x40);
    try vt_expect_fg_rgb(&screen.terminal, new_pos.x - 2, new_pos.y, 0x1a, 0x56, 0x3f);

    // 4. Failed command: exit 2 + ✗ in danger (#d98592), 6-line tail in danger_text.
    const exit_pos = vt_find_ascii(&screen.terminal, "exit 2") orelse return error.MissingExitBadge;
    try vt_expect_fg_rgb(&screen.terminal, exit_pos.x, exit_pos.y, 0xd9, 0x85, 0x92);
    try testing.expect(vt_find_ascii(&screen.terminal, "err3") != null);
    try testing.expect(vt_find_ascii(&screen.terminal, "err1") == null);
    const err_line = vt_find_ascii(&screen.terminal, "err8") orelse return error.MissingErrTail;
    try vt_expect_fg_rgb(&screen.terminal, err_line.x, err_line.y, 171, 131, 134);

    // 5. Ctrl+O expands collapsed scripts/outputs; pressing Ctrl+O again collapses them.
    try write_all(pty.master, "\x0f");
    try wait_for_text_event(&screen, &stream, &pty, &tui, "err1");
    try testing.expect(vt_find_ascii(&screen.terminal, "r_line8") != null);
    // The open script card has the formatted Lua with its colors, then its calls as a tree
    // (├─ U+251C, └─ U+2514).
    const lua_kw = vt_find_ascii(&screen.terminal, "local b") orelse return error.MissingLuaKw;
    const lua_path = vt_find_ascii(&screen.terminal, "path = ") orelse return error.MissingLua;
    try testing.expectEqual(lua_path.y + 1, lua_kw.y);
    try vt_expect_bg_rgb(&screen.terminal, lua_kw.x, lua_kw.y, 0x12, 0x11, 0x12);
    try vt_expect_fg_rgb(&screen.terminal, lua_kw.x, lua_kw.y, 0xa1, 0x49, 0x5c);
    try testing.expect(vt_find_ascii(&screen.terminal, "\"line4\"") != null);
    try testing.expect(vt_find_codepoint(&screen.terminal, 0x251C) != null);
    try testing.expect(vt_find_codepoint(&screen.terminal, 0x2514) != null);
    try write_all(pty.master, "\x0f");
    try wait_for_text_absent_event(&screen, &stream, &pty, &tui, "err1");

    try write_all(pty.master, "/quit\r");
    try wait_end_event(&screen, &stream, &pty, &tui);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, tui.term());
}

test "tui u2 tools: 80x24 single-child codemode dedup and failed codemode error" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    var h = try TestHarness.init();
    defer h.deinit();

    var pty: Pty = undefined;
    try pty.open(80, 24);
    defer pty.close();
    var screen: Screen = .{ .terminal = try .init(io, gpa, .{ .cols = 80, .rows = 24 }) };
    defer screen.terminal.deinit(gpa);
    var stream = screen.terminal.vtStream();
    defer stream.deinit();

    var tui = try Tui.start_env(
        &pty,
        h.root,
        h.project_path(),
        h.project_path(),
        h.state_path(),
        .default,
        &.{},
        &.{"COLORTERM=truecolor"},
    );
    defer tui.stop(&pty);
    try readable(h.listener.socket.handle);
    const peer = try h.listener.accept(io);
    defer peer.close(io);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try handshake_u1(peer, arena);
    try exchange(
        peer,
        arena,
        .@"session/create",
        "{\"session\":{\"id\":\"s_u2_t80\",\"title\":\"Tools80\",\"status\":\"idle\"}}",
    );
    const snap =
        "{\"last_seq\":3,\"snapshot\":{\"snapshot_seq\":3," ++
        "\"session\":{\"id\":\"s_u2_t80\",\"title\":\"Tools80\",\"status\":\"idle\"," ++
        "\"last_seq\":3},\"items\":[" ++
        "{\"id\":\"cm_one\",\"kind\":\"tool_call\",\"status\":\"completed\",\"data\":{" ++
        "\"tool\":\"codemode\",\"duration_ms\":15," ++
        "\"args\":{\"code\":\"local a=run({cmd=\\\"asdf current\\\"})\"}}}," ++
        "{\"id\":\"c_only\",\"kind\":\"tool_call\",\"status\":\"completed\",\"data\":{" ++
        "\"tool\":\"bash\",\"parent\":\"cm_one\",\"duration_ms\":10," ++
        "\"args\":{\"command\":\"asdf current\"}}}," ++
        "{\"id\":\"cm_err\",\"kind\":\"tool_call\",\"status\":\"failed\",\"data\":{" ++
        "\"tool\":\"codemode\",\"duration_ms\":9," ++
        "\"args\":{\"code\":\"bad()\"}," ++
        "\"error\":\"[script error]\\nattempt to call nil\\nstack 2\\nstack 3\\nstack 4\\n" ++
        "stack 5\\nstack 6\\nstack 7\\nstack 8\"}}]}}";
    try exchange(peer, arena, .@"session/subscribe", snap);
    try exchange(peer, arena, .@"session/read", try empty_read_json(arena, "s_u2_t80", "Tools80"));
    try exchange(
        peer,
        arena,
        .@"settings/read",
        "{\"settings\":[{\"key\":\"model\",\"value\":\"fake/alpha\"}," ++
            "{\"key\":\"thinking\",\"value\":\"medium\"}," ++
            "{\"key\":\"mode\",\"value\":\"ask\"}," ++
            "{\"key\":\"tools_mode\",\"value\":\"codemode\"}," ++
            "{\"key\":\"theme\",\"value\":\"targino\"}]}",
    );
    try exchange(peer, arena, .@"commands/list", U1_COMMANDS_LIST);

    try wait_for_text_event(&screen, &stream, &pty, &tui, "attempt to call nil");
    try vt_expect_no_inverse(&screen.terminal, 18);

    // The closed line of a script with one call has the command, and no row repeats it.
    try testing.expectEqual(@as(usize, 1), vt_count_ascii(&screen.terminal, "asdf current"));
    try testing.expect(vt_find_codepoint(&screen.terminal, 0x2514) == null); // └─

    // Failed codemode displays the first line of the error in danger_text (#ab8386).
    const err_pos = vt_find_ascii(&screen.terminal, "attempt to call nil") orelse
        return error.MissingCodemodeErr;
    try vt_expect_fg_rgb(&screen.terminal, err_pos.x, err_pos.y, 171, 131, 134);
    const x_pos = vt_find_codepoint(&screen.terminal, 0x2717) orelse return error.MissingX;
    try vt_expect_fg_rgb(&screen.terminal, x_pos.x, x_pos.y, 0xd9, 0x85, 0x92);

    try write_all(pty.master, "/quit\r");
    try wait_end_event(&screen, &stream, &pty, &tui);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, tui.term());
}

const U2_FOOTER_METHODS =
    U1_INIT_METHODS ++ ",\"vcs/status\",\"x-ymir/usage\"";

fn handshake_u2_footer(peer: std.Io.net.Stream, arena: std.mem.Allocator) !void {
    const init_reply =
        "{\"protocol_version\":1,\"server_info\":{\"name\":\"test host\",\"version\":\"1\"}," ++
        "\"client\":{\"id\":\"c\",\"level\":\"drive\"}," ++
        "\"host\":{\"id\":\"h\",\"projects\":[]}," ++
        "\"capabilities\":{\"methods\":[" ++ U2_FOOTER_METHODS ++ "]}}";
    try exchange(peer, arena, .initialize, init_reply);
    const notification = "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}\n";
    var initialized: [notification.len]u8 = undefined;
    try readable(peer.socket.handle);
    var reader = peer.reader(testing.io, &.{});
    try reader.interface.readSliceAll(&initialized);
    try testing.expectEqualStrings(notification, &initialized);
}

test "tui u2 footer: 120x40 and 80x24 two-line footer, vcs branch, cost, sub, usage" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    var h = try TestHarness.init();
    defer h.deinit();

    // Create a project inside HOME ($root/h/proj) so ~ contraction produces ~/proj.
    var home_proj_buf: [PATH_BYTES_MAX]u8 = undefined;
    const home_proj = try std.mem.print(&home_proj_buf, "{s}/h/proj", .{h.root});
    try std.Io.Dir.cwd().createDirPath(io, home_proj);

    var pty: Pty = undefined;
    try pty.open(120, 40);
    defer pty.close();
    var screen: Screen = .{ .terminal = try .init(io, gpa, .{ .cols = 120, .rows = 40 }) };
    defer screen.terminal.deinit(gpa);
    var stream = screen.terminal.vtStream();
    defer stream.deinit();

    var tui = try Tui.start_env(
        &pty,
        h.root,
        h.project_path(),
        home_proj,
        h.state_path(),
        .default,
        &.{},
        &.{"COLORTERM=truecolor"},
    );
    defer tui.stop(&pty);
    try readable(h.listener.socket.handle);
    const peer = try h.listener.accept(io);
    defer peer.close(io);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try handshake_u2_footer(peer, arena);
    try exchange(
        peer,
        arena,
        .@"session/create",
        "{\"session\":{\"id\":\"s_u2_f\",\"title\":\"Footer\",\"status\":\"idle\"}}",
    );
    try exchange(
        peer,
        arena,
        .@"session/subscribe",
        try empty_snapshot_json(arena, "s_u2_f", "Footer"),
    );
    try exchange(
        peer,
        arena,
        .@"session/read",
        "{\"session\":{\"id\":\"s_u2_f\",\"title\":\"Footer\",\"status\":\"idle\"," ++
            "\"last_seq\":1}," ++
            "\"settings\":[{\"key\":\"model\",\"value\":\"anthropic/claude-opus-4-6\"}," ++
            "{\"key\":\"thinking\",\"value\":\"high\"},{\"key\":\"mode\",\"value\":\"auto\"}]," ++
            "\"stats\":{\"input\":12500,\"output\":1400,\"cache_read\":8000," ++
            "\"context_tokens\":750000,\"context_window\":1000000,\"cost\":0.13," ++
            "\"cost_accounting\":{\"unknown\":0},\"turns\":1}}",
    );
    try exchange(
        peer,
        arena,
        .@"settings/read",
        "{\"settings\":[{\"key\":\"model\",\"value\":\"anthropic/claude-opus-4-6\"}," ++
            "{\"key\":\"thinking\",\"value\":\"high\"},{\"key\":\"mode\",\"value\":\"auto\"}," ++
            "{\"key\":\"tools_mode\",\"value\":\"codemode\"}," ++
            "{\"key\":\"theme\",\"value\":\"targino\"}]}",
    );
    try exchange(peer, arena, .@"commands/list", U1_COMMANDS_LIST);
    try exchange(peer, arena, .@"vcs/status", "{\"kind\":\"git\",\"branch\":\"feat/u2\"}");
    try exchange(
        peer,
        arena,
        .@"x-ymir/usage",
        "{\"value\":{\"version\":1,\"state\":\"fresh\",\"provider\":\"anthropic\"," ++
            "\"windows\":[{\"kind\":\"quota\",\"label\":\"wk\",\"used_fraction\":0.26}]}}",
    );

    try wait_for_text_event(&screen, &stream, &pty, &tui, "wk 26%");

    // Line 1: ~/proj (feat/u2) + auto chip on #191319 footer surface.
    const cwd_pos = vt_find_ascii(&screen.terminal, "~/proj") orelse return error.MissingCwd;
    try vt_expect_bg_rgb(&screen.terminal, cwd_pos.x, cwd_pos.y, 0x19, 0x13, 0x19);
    const branch_pos = vt_find_ascii(&screen.terminal, "(feat/u2)") orelse
        return error.MissingBranch;
    try vt_expect_fg_rgb(&screen.terminal, branch_pos.x, branch_pos.y, 0x99, 0x54, 0x64);
    try vt_expect_bg_rgb(&screen.terminal, branch_pos.x, branch_pos.y, 0x19, 0x13, 0x19);

    // Line 2: tokens, $0.13, 75%/1.0M warning (#af7c55), wk 26%, (provider) model · effort.
    try testing.expect(vt_find_ascii(&screen.terminal, "12.5K") != null);
    try testing.expect(vt_find_ascii(&screen.terminal, "1.4K") != null);
    try testing.expect(vt_find_ascii(&screen.terminal, "R8.0K") != null);
    try testing.expect(vt_find_ascii(&screen.terminal, "$0.13") != null);
    const ctx_pos = vt_find_ascii(&screen.terminal, "75%/1.0M") orelse return error.MissingCtx;
    try vt_expect_fg_rgb(&screen.terminal, ctx_pos.x, ctx_pos.y, 0xaf, 0x7c, 0x55);
    try vt_expect_bg_rgb(&screen.terminal, ctx_pos.x, ctx_pos.y, 0x19, 0x13, 0x19);
    try testing.expect(vt_find_ascii(&screen.terminal, "(anthropic) claude-opus-4-6") != null);

    // Turn completed refreshes session/stats + vcs/status: >90% danger + (sub) cost (never $?).
    try send(
        peer,
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"session\":\"s_u2_f\"," ++
            "\"seq\":2,\"type\":\"turn.completed\",\"data\":{\"status\":\"completed\"}}}\n",
    );
    try exchange(
        peer,
        arena,
        .@"session/stats",
        "{\"input\":20000,\"output\":3000,\"context_tokens\":920000,\"context_window\":1000000," ++
            "\"cost\":null,\"cost_accounting\":{\"unknown\":2},\"turns\":2}",
    );
    try exchange(peer, arena, .@"vcs/status", "{\"kind\":\"git\",\"branch\":\"main\"}");
    try wait_for_text_event(&screen, &stream, &pty, &tui, "(sub)");
    try testing.expect(vt_find_ascii(&screen.terminal, "$?") == null);
    try testing.expect(vt_find_ascii(&screen.terminal, "(main)") != null);
    const danger_ctx = vt_find_ascii(&screen.terminal, "92%/1.0M") orelse
        return error.MissingDangerCtx;
    try vt_expect_fg_rgb(&screen.terminal, danger_ctx.x, danger_ctx.y, 0xd9, 0x85, 0x92);

    try write_all(pty.master, "/quit\r");
    try wait_end_event(&screen, &stream, &pty, &tui);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, tui.term());

    // Part 2: 80x24 theme = "terminal" uses plain ANSI-16 (no RGB) and $0.00 before first turn.
    {
        var pty80: Pty = undefined;
        try pty80.open(80, 24);
        defer pty80.close();
        var screen80: Screen = .{ .terminal = try .init(io, gpa, .{ .cols = 80, .rows = 24 }) };
        defer screen80.terminal.deinit(gpa);
        var stream80 = screen80.terminal.vtStream();
        defer stream80.deinit();

        var tui80 = try Tui.start_env(
            &pty80,
            h.root,
            h.project_path(),
            home_proj,
            h.state_path(),
            .default,
            &.{},
            &.{"COLORTERM=truecolor"},
        );
        defer tui80.stop(&pty80);
        try readable(h.listener.socket.handle);
        const peer80 = try h.listener.accept(io);
        defer peer80.close(io);

        try handshake_u2_footer(peer80, arena);
        try exchange(
            peer80,
            arena,
            .@"session/create",
            "{\"session\":{\"id\":\"s_u2_term\",\"title\":\"Term\",\"status\":\"idle\"}}",
        );
        try exchange(
            peer80,
            arena,
            .@"session/subscribe",
            try empty_snapshot_json(arena, "s_u2_term", "Term"),
        );
        try exchange(
            peer80,
            arena,
            .@"session/read",
            try empty_read_json(arena, "s_u2_term", "Term"),
        );
        try exchange(
            peer80,
            arena,
            .@"settings/read",
            "{\"settings\":[{\"key\":\"model\",\"value\":\"fake/alpha\"}," ++
                "{\"key\":\"thinking\",\"value\":\"medium\"}," ++
                "{\"key\":\"mode\",\"value\":\"ask\"}," ++
                "{\"key\":\"tools_mode\",\"value\":\"codemode\"}," ++
                "{\"key\":\"theme\",\"value\":\"terminal\"}]}",
        );
        try exchange(peer80, arena, .@"commands/list", U1_COMMANDS_LIST);
        try exchange(peer80, arena, .@"vcs/status", "{\"kind\":\"git\",\"branch\":\"main\"}");
        try exchange(
            peer80,
            arena,
            .@"x-ymir/usage",
            "{\"value\":{\"version\":1,\"state\":\"fresh\",\"windows\":[]}}",
        );

        try wait_for_text_event(&screen80, &stream80, &pty80, &tui80, "(main)");
        try testing.expect(vt_find_ascii(&screen80.terminal, "$0.00") != null);
        try testing.expect(vt_find_ascii(&screen80.terminal, "$?") == null);
        const b80 = vt_find_ascii(&screen80.terminal, "(main)") orelse
            return error.MissingTermBranch;
        // Terminal theme keeps default bg and ANSI-16 palette index (never truecolor RGB).
        const b80_style = vt_cell_style(&screen80.terminal, b80.x, b80.y);
        try testing.expect(b80_style.bg_color.value() == .none);
        try testing.expect(b80_style.fg_color.value() == .palette);

        try write_all(pty80.master, "/quit\r");
        try wait_end_event(&screen80, &stream80, &pty80, &tui80);
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, tui80.term());
    }
}

const REQUEST_METHODS = U1_INIT_METHODS ++
    ",\"request/respond\",\"subagents/list\",\"session/items\"";
const REQUEST_SESSION = "s_req";
const REQUEST_SETTINGS =
    "{\"settings\":[{\"key\":\"model\",\"value\":\"fake/alpha\"}," ++
    "{\"key\":\"thinking\",\"value\":\"medium\"}," ++
    "{\"key\":\"mode\",\"value\":\"ask\"}," ++
    "{\"key\":\"tools_mode\",\"value\":\"codemode\"}," ++
    "{\"key\":\"theme\",\"value\":\"targino\"}]}";
const REQUEST_ROWS = 24;
const REQUEST_COLUMNS = 80;

/// The answer a `request/respond` call must carry.
const Answer = union(enum) {
    decision: []const u8,
    text: []const u8,
    flag: bool,
    cancelled,
};

/// ymir-tui at 80x24 on an open, empty session of a scripted host that serves
/// `request/respond`. It holds the terminal model the stream points into: it never moves.
const RequestRig = struct {
    h: TestHarness,
    pty: Pty,
    screen: Screen,
    stream: Stream,
    tui: Tui,
    peer: std.Io.net.Stream,
    arena_state: std.heap.ArenaAllocator,
    seq: i64 = 1,
    /// More methods the host serves, after `REQUEST_METHODS`.
    extra_methods: []const u8 = "",
    cancel_images: bool = false,

    /// What a rig starts with beyond the defaults.
    const Options = struct {
        /// Extra command-line arguments for the TUI binary.
        args: []const [:0]const u8 = &.{},
        /// More variables in the program's environment.
        env: []const [:0]const u8 = &.{},
        /// More quoted method names, each after a comma.
        methods: []const u8 = "",
        /// The host says that `queue/cancel` returns the images.
        cancel_images: bool = false,
        /// Terminal dimensions (defaults to 80x24).
        cols: u16 = REQUEST_COLUMNS,
        rows: u16 = REQUEST_ROWS,
    };

    /// A reply to a call that the rig answers in any order.
    const Reply = struct { method: wire.Method, result: []const u8 };

    fn start(rig: *RequestRig) !void {
        try rig.start_with(.{});
    }

    fn start_with(rig: *RequestRig, options: Options) !void {
        try rig.connect_with(options);
        const arena = rig.arena_state.allocator();
        try exchange(
            rig.peer,
            arena,
            .@"session/subscribe",
            try empty_snapshot_json(arena, REQUEST_SESSION, "Asks"),
        );
        try exchange(
            rig.peer,
            arena,
            .@"session/read",
            try empty_read_json(arena, REQUEST_SESSION, "Asks"),
        );
        try exchange(rig.peer, arena, .@"settings/read", REQUEST_SETTINGS);
        try exchange(rig.peer, arena, .@"commands/list", U1_COMMANDS_LIST);
        try rig.wait_for("Asks");
    }

    /// Starts ymir-tui and answers the calls up to `session/create`.
    fn connect(rig: *RequestRig) !void {
        try rig.connect_with(.{});
    }

    fn connect_with(rig: *RequestRig, options: Options) !void {
        const extra_env = options.env;
        rig.extra_methods = options.methods;
        rig.cancel_images = options.cancel_images;
        const io = testing.io;
        var env_buffer: [8][:0]const u8 = undefined;
        std.debug.assert(extra_env.len < env_buffer.len);
        env_buffer[0] = "COLORTERM=truecolor";
        @memcpy(env_buffer[1..][0..extra_env.len], extra_env);
        const gpa = testing.allocator;
        rig.h = try TestHarness.init();
        errdefer rig.h.deinit();
        try rig.pty.open(options.cols, options.rows);
        errdefer rig.pty.close();
        rig.screen = .{ .terminal = try .init(io, gpa, .{
            .cols = options.cols,
            .rows = options.rows,
        }) };
        errdefer rig.screen.terminal.deinit(gpa);
        rig.stream = rig.screen.terminal.vtStream();
        errdefer rig.stream.deinit();
        rig.tui = try Tui.start_env(
            &rig.pty,
            rig.h.root,
            rig.h.project_path(),
            rig.h.project_path(),
            rig.h.state_path(),
            .default,
            options.args,
            env_buffer[0 .. extra_env.len + 1],
        );
        errdefer rig.tui.stop(&rig.pty);
        try readable(rig.h.listener.socket.handle);
        rig.peer = try rig.h.listener.accept(io);
        errdefer rig.peer.close(io);
        rig.arena_state = .init(gpa);
        errdefer rig.arena_state.deinit();
        rig.seq = 1;
        const arena = rig.arena_state.allocator();
        try rig.initialize();
        try exchange(
            rig.peer,
            arena,
            .@"session/create",
            "{\"session\":{\"id\":\"" ++ REQUEST_SESSION ++
                "\",\"title\":\"Asks\",\"status\":\"idle\"}}",
        );
    }

    /// Answers `initialize` and reads `initialized` on the link.
    fn initialize(rig: *RequestRig) !void {
        const arena = rig.arena_state.allocator();
        const init_reply = try std.fmt.allocPrint(
            arena,
            "{{\"protocol_version\":1,\"server_info\":{{\"name\":\"test host\"," ++
                "\"version\":\"1\"}},\"client\":{{\"id\":\"c\",\"level\":\"drive\"}}," ++
                "\"host\":{{\"id\":\"h\",\"projects\":[]}}," ++
                "\"capabilities\":{{\"methods\":[" ++ REQUEST_METHODS ++
                "{s}],\"queue_cancel_images\":{}}}}}",
            .{ rig.extra_methods, rig.cancel_images },
        );
        try exchange(rig.peer, arena, .initialize, init_reply);
        const notification = "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}\n";
        var initialized: [notification.len]u8 = undefined;
        try readable(rig.peer.socket.handle);
        var reader = rig.peer.reader(testing.io, &.{});
        try reader.interface.readSliceAll(&initialized);
        try testing.expectEqualStrings(notification, &initialized);
    }

    fn deinit(rig: *RequestRig) void {
        const gpa = testing.allocator;
        rig.arena_state.deinit();
        rig.peer.close(testing.io);
        rig.tui.stop(&rig.pty);
        rig.stream.deinit();
        rig.screen.terminal.deinit(gpa);
        rig.pty.close();
        rig.h.deinit();
    }

    fn wait_for(rig: *RequestRig, needle: []const u8) !void {
        try wait_for_text_event(&rig.screen, &rig.stream, &rig.pty, &rig.tui, needle);
    }

    /// Waits until `needle` leaves the screen.
    fn wait_gone(rig: *RequestRig, needle: []const u8) !void {
        const gpa = testing.allocator;
        const deadline_ms = std.Io.Timestamp.now(testing.io, .awake).toMilliseconds() + TIMEOUT_MS;
        for (0..POLLS_MAX * 2) |_| {
            rig.screen.pump(rig.pty.master, &rig.stream);
            const text = try rig.screen.terminal.plainString(gpa);
            defer gpa.free(text);
            if (std.mem.find(u8, text, needle) == null) return;
            if (rig.tui.poll_end()) return error.TuiEnded;
            const remaining =
                deadline_ms - std.Io.Timestamp.now(testing.io, .awake).toMilliseconds();
            if (remaining <= 0) {
                std.debug.print("still on the screen: {s}\n{s}\n", .{ needle, text });
                return error.TextStays;
            }
            var pfd = [1]c.pollfd{.{ .fd = rig.pty.master, .events = c.POLL.IN, .revents = 0 }};
            _ = c.poll(&pfd, 1, @intCast(@min(remaining, 100)));
        }
        return error.TextStays;
    }

    /// Sends a `request/approval` or `request/dialog` with `fields` after the ids.
    fn ask(rig: *RequestRig, method: []const u8, id: []const u8, fields: []const u8) !void {
        var buffer: [2048]u8 = undefined;
        const line = try std.mem.print(
            &buffer,
            "{{\"jsonrpc\":\"2.0\",\"id\":\"srv_{s}\",\"method\":\"{s}\",\"params\":{{" ++
                "\"request\":\"{s}\",\"session\":\"" ++ REQUEST_SESSION ++ "\",{s}}}}}\n",
            .{ id, method, id, fields },
        );
        try send(rig.peer, line);
    }

    /// Sends the next event of the session.
    fn event(rig: *RequestRig, kind: []const u8, data: []const u8) !void {
        rig.seq += 1;
        try send(rig.peer, try rig.arena_state.allocator().print(
            "{{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{{\"session\":\"" ++
                REQUEST_SESSION ++ "\",\"seq\":{d},\"type\":\"{s}\",\"data\":{s}}}}}\n",
            .{ rig.seq, kind, data },
        ));
    }

    /// The host goes away: its socket is not in the folder any more, and the link ends.
    fn host_away(rig: *RequestRig) !void {
        const arena = rig.arena_state.allocator();
        const cwd = std.Io.Dir.cwd();
        const folder = try arena.print("{s}/run/host", .{rig.h.state_path()});
        const away = try arena.print("{s}/run/away", .{rig.h.state_path()});
        try cwd.rename(folder, cwd, away, testing.io);
        try testing.expectEqual(0, c.shutdown(rig.peer.socket.handle, c.SHUT.RDWR));
    }

    /// The link ends and the host is there: the client links again at once.
    fn link_again(rig: *RequestRig) !void {
        try testing.expectEqual(0, c.shutdown(rig.peer.socket.handle, c.SHUT.RDWR));
        try readable(rig.h.listener.socket.handle);
        const peer = try rig.h.listener.accept(testing.io);
        rig.peer.close(testing.io);
        rig.peer = peer;
        try rig.initialize();
    }

    /// Reads the `request/respond` call for `id`, checks its answer and replies.
    fn expect_respond(rig: *RequestRig, id: []const u8, answer: Answer) !void {
        const arena = rig.arena_state.allocator();
        const message = try request(rig.peer, arena, .@"request/respond");
        const params = message.params.object;
        try testing.expectEqualStrings(REQUEST_SESSION, params.get("session").?.string);
        try testing.expectEqualStrings(id, params.get("request").?.string);
        const decision = params.get("decision") orelse return error.MissingDecision;
        switch (answer) {
            .decision => |name| try testing.expectEqualStrings(name, decision.string),
            .text => |text| {
                const value = decision.object.get("value") orelse return error.MissingValue;
                try testing.expectEqualStrings(text, value.string);
                try testing.expectEqual(1, decision.object.count());
            },
            .flag => |flag| {
                const value = decision.object.get("value") orelse return error.MissingValue;
                try testing.expectEqual(flag, value.bool);
                try testing.expectEqual(1, decision.object.count());
            },
            .cancelled => {
                const value = decision.object.get("cancelled") orelse return error.MissingValue;
                try testing.expect(value.bool);
                try testing.expectEqual(1, decision.object.count());
            },
        }
        rig.seq += 1;
        const reply = try std.fmt.allocPrint(arena, "{{\"seq\":{d}}}", .{rig.seq});
        try respond(rig.peer, message.id, reply);
    }

    /// Answers the next `replies.len` calls, each method once, in the order they come.
    fn answer_each(rig: *RequestRig, replies: []const Reply) !void {
        const arena = rig.arena_state.allocator();
        var answered: [8]bool = @splat(false);
        std.debug.assert(replies.len <= answered.len);
        for (replies) |_| {
            const message = try request_any(rig.peer, arena);
            const index = for (replies, answered[0..replies.len], 0..) |reply, done, at| {
                if (reply.method == message.method and !done) break at;
            } else {
                std.debug.print("unexpected call: {t}\n", .{message.method});
                return error.UnexpectedCall;
            };
            answered[index] = true;
            try respond(rig.peer, message.id, replies[index].result);
        }
    }

    /// Reads a `turn/start` call, checks its text and mode, and replies that it was queued.
    fn expect_turn(rig: *RequestRig, text: []const u8, mode: []const u8) !void {
        const arena = rig.arena_state.allocator();
        const message = try request(rig.peer, arena, .@"turn/start");
        const params = message.params.object;
        try testing.expectEqualStrings(REQUEST_SESSION, params.get("session").?.string);
        const input = params.get("input") orelse return error.MissingInput;
        try testing.expectEqualStrings(text, input.object.get("text").?.string);
        const sent = params.get("mode") orelse return error.MissingMode;
        try testing.expectEqualStrings(mode, sent.string);
        rig.seq += 1;
        const reply = try std.fmt.allocPrint(
            arena,
            "{{\"item\":\"u_{d}\",\"queued\":true,\"seq\":{d}}}",
            .{ rig.seq, rig.seq },
        );
        try respond(rig.peer, message.id, reply);
    }

    fn quit(rig: *RequestRig) !void {
        try write_all(rig.pty.master, "/quit\r");
        try wait_end_event(&rig.screen, &rig.stream, &rig.pty, &rig.tui);
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, rig.tui.term());
    }

    /// The rows above the framed editor, with trailing spaces cut.
    fn card_rows(rig: *RequestRig, first: u16, last: u16) ![]const u8 {
        const gpa = testing.allocator;
        const arena = rig.arena_state.allocator();
        const shown = try rig.screen.terminal.plainString(gpa);
        defer gpa.free(shown);
        var out: std.Io.Writer.Allocating = .init(arena);
        var lines = std.mem.splitScalar(u8, shown, '\n');
        for (0..REQUEST_ROWS) |row| {
            const line = lines.next() orelse break;
            if (row < first or row > last) continue;
            try out.writer.writeAll(std.mem.trimEnd(u8, line, " "));
            try out.writer.writeByte('\n');
        }
        return out.written();
    }
};

const REQUEST_APPROVAL_FIELDS =
    "\"kind\":\"command\",\"title\":\"Run zig build\"," ++
    "\"reason\":\"The agent runs a build\"," ++
    "\"available_decisions\":[\"once\",\"deny\",\"cancel\"]";

/// Rows 12 to 21 of the 80x24 screen while the approval card is open: the card sits above
/// the breathing row and framed editor, and the server's set has no "session" or "project".
const REQUEST_APPROVAL_GRID =
    "── Approve command ─" ++ RULE_20 ++ RULE_20 ++ RULE_20 ++ "\n" ++
    "  Run zig build\n" ++
    "  The agent runs a build\n" ++
    "▸ [y] Allow once    [n] Deny    [Esc] Cancel\n" ++
    "  Enter: choose  Left/Right: move  Esc: cancel\n" ++
    "\n" ++
    RULE_20 ++ RULE_20 ++ RULE_20 ++ RULE_20 ++ "\n" ++
    " > Ask anything… (/ for commands)\n" ++
    RULE_20 ++ RULE_20 ++ RULE_20 ++ RULE_20 ++ "\n" ++
    " " ++ U1_HINT_LINE ++ "\n";
/// 20 columns of a rule.
const RULE_20 = "────────────────────";

test "tui request approval: 80x24 card shows only available decisions; y, n, Esc respond" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.start();
    defer rig.deinit();

    try rig.ask("request/approval", "r1", REQUEST_APPROVAL_FIELDS);
    try rig.wait_for("[y] Allow once");
    try testing.expectEqual(0, vt_count_ascii(&rig.screen.terminal, "Allow session"));
    try testing.expectEqual(0, vt_count_ascii(&rig.screen.terminal, "Allow project"));
    try testing.expectEqualStrings(REQUEST_APPROVAL_GRID, try rig.card_rows(12, 21));
    // "s" is not in the server's set: it sends nothing, so the first answer is "once".
    try write_all(rig.pty.master, "sy");
    try rig.expect_respond("r1", .{ .decision = "once" });
    try rig.wait_gone("Allow once");

    try rig.ask("request/approval", "r2", REQUEST_APPROVAL_FIELDS);
    try rig.wait_for("[y] Allow once");
    try write_all(rig.pty.master, "n");
    try rig.expect_respond("r2", .{ .decision = "deny" });
    try rig.wait_gone("Allow once");

    try rig.ask("request/approval", "r3", REQUEST_APPROVAL_FIELDS);
    try rig.wait_for("[y] Allow once");
    try write_all(rig.pty.master, "\x1b");
    try rig.expect_respond("r3", .{ .decision = "cancel" });
    try rig.wait_gone("Allow once");
    try rig.quit();
}

test "tui request dialog select: arrows and Enter choose, Esc cancels" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.start();
    defer rig.deinit();

    const fields =
        "\"kind\":\"select\",\"title\":\"Pick a color\"," ++
        "\"options\":[\"red\",\"green\",\"blue\"],\"default\":\"green\"";
    try rig.ask("request/dialog", "d1", fields);
    try rig.wait_for("▸ green");
    try write_all(rig.pty.master, "\x1b[B");
    try rig.wait_for("▸ blue");
    try write_all(rig.pty.master, "\r");
    try rig.expect_respond("d1", .{ .text = "blue" });
    try rig.wait_gone("Pick a color");

    try rig.ask("request/dialog", "d2", fields);
    try rig.wait_for("▸ green");
    try write_all(rig.pty.master, "\x1b[A");
    try rig.wait_for("▸ red");
    try write_all(rig.pty.master, "\x1b");
    try rig.expect_respond("d2", .cancelled);
    try rig.wait_gone("Pick a color");
    try rig.quit();
}

test "tui request dialog confirm: y answers yes, Right and Enter answer no" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.start();
    defer rig.deinit();

    const fields = "\"kind\":\"confirm\",\"title\":\"Delete the cache?\"";
    try rig.ask("request/dialog", "c1", fields);
    try rig.wait_for("Delete the cache?");
    try testing.expect(vt_find_ascii(&rig.screen.terminal, "[y] Yes") != null);
    try testing.expect(vt_find_ascii(&rig.screen.terminal, "[n] No") != null);
    try write_all(rig.pty.master, "y");
    try rig.expect_respond("c1", .{ .flag = true });
    try rig.wait_gone("Delete the cache?");

    try rig.ask("request/dialog", "c2", fields);
    try rig.wait_for("Delete the cache?");
    try write_all(rig.pty.master, "\x1b[C\r");
    try rig.expect_respond("c2", .{ .flag = false });
    try rig.wait_gone("Delete the cache?");
    try rig.quit();
}

test "tui request dialog input: typed text and Enter answer, default text kept" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.start();
    defer rig.deinit();

    try rig.ask("request/dialog", "i1", "\"kind\":\"input\",\"title\":\"Branch name\"," ++
        "\"default\":\"feat/\"");
    try rig.wait_for("> feat/");
    try write_all(rig.pty.master, "cards");
    try rig.wait_for("> feat/cards");
    try write_all(rig.pty.master, "\r");
    try rig.expect_respond("i1", .{ .text = "feat/cards" });
    try rig.wait_gone("Branch name");
    try rig.quit();
}

/// A `write` call that waits for its approval, and the request that names its path.
const WRITE_ITEM_EVENT =
    \\{"jsonrpc":"2.0","method":"event","params":{"session":"
++ REQUEST_SESSION ++
    \\","seq":2,"type":"item.started","data":{"id":"t_w","kind":"tool_call","status":"running",
++
    \\"data":{"tool":"write","args":{"path":"docs/notes.txt",
++
    \\"content":"line one\nline two\n\tline three\nline four\nline five\nline six\nline seven\n
++
    \\line eight\n"},"x-ymir/pending":true,"x-ymir/call_id":"c1"}}}}
++ "\n";
const WRITE_REQUEST_EVENT =
    \\{"jsonrpc":"2.0","method":"event","params":{"session":"
++ REQUEST_SESSION ++
    \\","seq":3,"type":"request.opened","data":{"request":"w1","session":"
++ REQUEST_SESSION ++
    \\","kind":"file_change","title":"Allow write?","reason":"docs/notes.txt",
++
    \\"message":"docs/notes.txt","available_decisions":["once","session","deny","cancel"]}}}
++ "\n";

test "tui request write approval: one path row, the first content lines, a marked choice" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    for ([_][2]u16{ .{ 80, 24 }, .{ 120, 40 } }) |size| {
        var rig: RequestRig = undefined;
        try rig.start_with(.{ .cols = size[0], .rows = size[1] });
        defer rig.deinit();
        const terminal = &rig.screen.terminal;

        try send(rig.peer, WRITE_ITEM_EVENT);
        try send(rig.peer, WRITE_REQUEST_EVENT);
        try rig.wait_for("[y] Allow once");
        try testing.expectEqual(1, vt_count_ascii(terminal, "docs/notes.txt"));
        for ([_][]const u8{ "line one", "line two", "line three", "line six" }) |line| {
            try testing.expectEqual(1, vt_count_ascii(terminal, line));
        }
        try testing.expectEqual(0, vt_count_ascii(terminal, "line seven"));
        try rig.wait_for("2 more lines");
        try rig.wait_for("▸ [y] Allow once");
        try testing.expect(vt_find_ascii(terminal, "[n] Deny") != null);
        try write_all(rig.pty.master, "\x1b[C\x1b[C");
        try rig.wait_for("▸ [n] Deny");
        try write_all(rig.pty.master, "\r");
        try rig.expect_respond("w1", .{ .decision = "deny" });
        try rig.wait_gone("[n] Deny");
        try rig.quit();
    }
}

test "tui request write approval: the card of a policy rule shows the same content" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.start();
    defer rig.deinit();
    const terminal = &rig.screen.terminal;

    try send(rig.peer, WRITE_ITEM_EVENT);
    try rig.wait_for("docs/notes.txt");
    try rig.ask(
        "request/dialog",
        "w2",
        \\"kind":"select","title":"Allow write?\n\ndocs/notes.txt\n\nrule: ask for writes",
        ++
            \\"options":["Allow once","Allow for this session","Always in this project","Deny"]
        ,
    );
    try rig.wait_for("▸ Allow once");
    try testing.expectEqual(1, vt_count_ascii(terminal, "docs/notes.txt"));
    try testing.expectEqual(1, vt_count_ascii(terminal, "line one"));
    try write_all(rig.pty.master, "\x1b[B\x1b[B\x1b[B\r");
    try rig.expect_respond("w2", .{ .text = "Deny" });
    try rig.wait_gone("Allow once");
    try rig.wait_for("docs/notes.txt");
    try rig.quit();
}

test "tui request question: a title that is no valid question shows as it is" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.start();
    defer rig.deinit();

    try rig.ask(
        "request/dialog",
        "q3",
        \\"kind":"select","options":["yes","no"],"title":"ymir.ask_user not a question"
        ,
    );
    try rig.wait_for("ymir.ask_user not a question");
    try rig.wait_for("▸ yes");
    try write_all(rig.pty.master, "\x1b[B\r");
    try rig.expect_respond("q3", .{ .text = "no" });
    try rig.wait_gone("ymir.ask_user");
    try rig.quit();
}

test "tui notice: the access control block of the model is not drawn" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    for ([_][2]u16{ .{ 80, 24 }, .{ 120, 40 } }) |size| {
        var rig: RequestRig = undefined;
        try rig.start_with(.{ .cols = size[0], .rows = size[1] });
        defer rig.deinit();
        try send(rig.peer,
            \\{"jsonrpc":"2.0","method":"event","params":{"session":"
        ++ REQUEST_SESSION ++
            \\","seq":2,"type":"item.completed","data":{"id":"n_a","kind":"notice",
        ++
            \\"status":"completed","data":{"level":"info",
        ++
            \\"text":"[ymir access]\n<access_control>\naccess{policy,default}:\n  on,
        ++
            \\ask\n</access_control>\n"}}}}
        ++ "\n");
        try rig.wait_for("[ymir access]");
        try testing.expectEqual(0, vt_count_ascii(&rig.screen.terminal, "access_control"));
        try testing.expectEqual(0, vt_count_ascii(&rig.screen.terminal, "on,ask"));
        try rig.wait_for("Access controls are on. /access shows them.");
        try rig.quit();
    }
}

/// Three questions of one `ask_user` call: options, several options, a typed answer.
const ASK_FIELDS =
    \\"kind":"select","options":[],"title":"ymir.ask_user {\"questions\":[{\"header\":\"Store\",
++
    \\\"question\":\"Which store?\",\"options\":[{\"label\":\"SQLite\",
++
    \\\"description\":\"One file\"},{\"label\":\"Postgres\",\"description\":\"A server\"},
++
    \\{\"label\":\"Memory\"}]},{\"question\":\"Which checks?\",\"multi\":true,\"options\":[\"unit\",
++
    \\\"smoke\"]},{\"question\":\"Any note?\",\"kind\":\"text\"}]}"
;

test "tui request question: one card for each question, one reply for all" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    for ([_][2]u16{ .{ 80, 24 }, .{ 120, 40 } }) |size| {
        var rig: RequestRig = undefined;
        try rig.start_with(.{ .cols = size[0], .rows = size[1] });
        defer rig.deinit();
        const terminal = &rig.screen.terminal;

        try rig.ask("request/dialog", "q1", ASK_FIELDS);
        try rig.wait_for("SQLite");
        try testing.expectEqual(0, vt_count_ascii(terminal, "ymir.ask_user"));
        try testing.expectEqual(0, vt_count_ascii(terminal, "{"));
        try rig.wait_for("Question 1 of 3");
        try rig.wait_for("▸ ( ) SQLite  One file");
        const first = vt_find_ascii(terminal, "SQLite").?;
        for ([_][]const u8{ "Postgres", "Memory" }, 1..) |label, below| {
            const at = vt_find_ascii(terminal, label) orelse return error.MissingOption;
            try testing.expectEqual(first.x, at.x);
            try testing.expectEqual(first.y + below, at.y);
        }

        // Enter picks the marked option and opens the next question.
        try write_all(rig.pty.master, "\x1b[B\r");
        try rig.wait_for("Question 2 of 3");
        // Space checks an option; Enter goes on.
        try write_all(rig.pty.master, " \x1b[B ");
        try rig.wait_for("▸ [x] smoke");
        try write_all(rig.pty.master, "\r");
        try rig.wait_for("Question 3 of 3");
        try write_all(rig.pty.master, "keep it");
        try rig.wait_for("keep it");
        // Shift+Tab goes back, Tab goes forward, and the answers stay.
        try write_all(rig.pty.master, "\x1b[Z\x1b[Z");
        try rig.wait_for("▸ (x) Postgres");
        try write_all(rig.pty.master, "\t\t");
        try rig.wait_for("keep it");
        try write_all(rig.pty.master, "\r");
        try rig.expect_respond("q1", .{ .text = "{\"answers\":[" ++
            "{\"picked\":[1],\"text\":\"\"},{\"picked\":[0,1],\"text\":\"\"}," ++
            "{\"picked\":[],\"text\":\"keep it\"}]}" });
        try rig.wait_gone("Question 3 of 3");

        try rig.ask("request/dialog", "q2", ASK_FIELDS);
        try rig.wait_for("Question 1 of 3");
        try write_all(rig.pty.master, "\x1b");
        try rig.expect_respond("q2", .cancelled);
        try rig.wait_gone("Question 1 of 3");
        try rig.quit();
    }
}

/// A question of 3 options whose texts are `question` and `context`.
fn ask_long(rig: *RequestRig, question: []const u8, context: []const u8) !void {
    var buffer: [2048]u8 = undefined;
    const fields = try std.mem.print(
        &buffer,
        \\"kind":"select","options":[],"title":"ymir.ask_user {{\"questions\":[{{
    ++
        \\\"question\":\"{s}\",\"context\":\"{s}\",
    ++
        \\\"options\":[\"SQLite\",\"Postgres\",\"Memory\"]}}]}}"
    ,
        .{ question, context },
    );
    try rig.ask("request/dialog", "q1", fields);
}

test "tui request question: a long text gives way to the answers and the keys" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    const long_ascii: [1000]u8 = @splat('w');
    const wide_glyphs: [500][3]u8 = @splat("漢".*);
    const long_wide: []const u8 = @ptrCast(&wide_glyphs);
    const Case = struct {
        rows: u16,
        question: []const u8,
        context: []const u8 = "",
        /// The rows between the rule of the card and its first answer.
        text_rows: u16,
        /// The end of a text that was cut.
        cut: ?[]const u8,
    };
    const cases = [_]Case{
        .{
            .rows = 24,
            .question = "Which store?",
            .context = &long_ascii,
            .text_rows = 1 + 3,
            .cut = "w…",
        },
        .{ .rows = 15, .question = long_ascii[0..240], .text_rows = 2, .cut = "w…" },
        .{ .rows = 24, .question = long_wide, .text_rows = 11, .cut = "漢…" },
        // Two full rows of 78 columns: nothing to cut.
        .{ .rows = 15, .question = long_ascii[0..156], .text_rows = 2, .cut = null },
    };
    for (cases) |case| {
        var rig: RequestRig = undefined;
        try rig.start_with(.{ .rows = case.rows });
        defer rig.deinit();
        const terminal = &rig.screen.terminal;

        try ask_long(&rig, case.question, case.context);
        try rig.wait_for("Esc: cancel");
        const rule = vt_find_ascii(terminal, "Question") orelse return error.MissingRule;
        const labels = [_][]const u8{
            "SQLite",
            "Postgres",
            "Memory",
            "You decide",
            "Up/Down: move",
        };
        for (labels, 1..) |label, below| {
            const at = vt_find_ascii(terminal, label) orelse return error.MissingRow;
            try testing.expectEqual(rule.y + case.text_rows + below, at.y);
        }
        const text = try terminal.plainString(testing.allocator);
        defer testing.allocator.free(text);
        if (case.cut) |end| {
            try testing.expect(std.mem.find(u8, text, end) != null);
        } else try testing.expect(std.mem.find(u8, text, "w…") == null);
        try write_all(rig.pty.master, "\x1b");
        try rig.expect_respond("q1", .cancelled);
        try rig.quit();
    }
}

test "tui request question: the marks in a name stay in the question and the context" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    const question = "Delete __init__.py and src/**/*.zig?";
    const context = "`rm` takes `a__b.py`, **not** 2**8 files.";
    for ([_][2]u16{ .{ 80, 24 }, .{ 120, 40 } }) |size| {
        var rig: RequestRig = undefined;
        try rig.start_with(.{ .cols = size[0], .rows = size[1] });
        defer rig.deinit();
        const terminal = &rig.screen.terminal;

        try ask_long(&rig, question, context);
        try rig.wait_for("Esc: cancel");
        try testing.expectEqual(1, vt_count_ascii(terminal, question));
        try testing.expectEqual(1, vt_count_ascii(terminal, context));
        try write_all(rig.pty.master, "\x1b");
        try rig.expect_respond("q1", .cancelled);
        try rig.quit();
    }
}

test "tui request question: Enter checks no option of several" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.start();
    defer rig.deinit();
    const checks =
        \\{\"question\":\"Which checks?\",\"multi\":true,\"options\":[
    ++
        \\{\"label\":\"unit\",\"recommended\":true},\"smoke\"]}
    ;
    const open = "\"kind\":\"select\",\"options\":[]," ++
        "\"title\":\"ymir.ask_user {\\\"questions\\\":[";

    // The user unchecks the recommended option: Enter keeps the card open and says why.
    try rig.ask("request/dialog", "q1", open ++ checks ++ "]}\"");
    try rig.wait_for("▸ [x] unit");
    try write_all(rig.pty.master, " ");
    try rig.wait_for("▸ [ ] unit");
    try write_all(rig.pty.master, "\r");
    try rig.wait_for("Check an option first");
    try rig.wait_for("▸ [ ] unit");
    try write_all(rig.pty.master, "\x1b[B ");
    try rig.wait_for("▸ [x] smoke");
    try write_all(rig.pty.master, "\r");
    try rig.expect_respond("q1", .{
        .text = "{\"answers\":[{\"picked\":[1],\"text\":\"\"}]}",
    });
    try rig.wait_gone("Which checks?");

    // "You decide" stays the answer when Enter leaves the question from another row.
    const note = ",{\\\"question\\\":\\\"Any note?\\\",\\\"kind\\\":\\\"text\\\"}";
    try rig.ask("request/dialog", "q2", open ++ checks ++ note ++ "]}\"");
    try rig.wait_for("Question 1 of 2");
    try write_all(rig.pty.master, "\x1b[B\x1b[B\r");
    try rig.wait_for("Question 2 of 2");
    try write_all(rig.pty.master, "\x1b[Z");
    try rig.wait_for("▸ (x) You decide");
    try write_all(rig.pty.master, "\x1b[A\r");
    try rig.wait_for("Question 2 of 2");
    try write_all(rig.pty.master, "\x1b[Z");
    try rig.wait_for("▸ (x) You decide");
    try write_all(rig.pty.master, "\x1b");
    try rig.expect_respond("q2", .cancelled);
    try rig.wait_gone("Question 1 of 2");
    try rig.quit();
}

test "tui request resolved: another client's answer drops the card" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.start();
    defer rig.deinit();

    try rig.ask("request/approval", "r9", REQUEST_APPROVAL_FIELDS);
    try rig.wait_for("[y] Allow once");
    try send(
        rig.peer,
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"session\":\"" ++
            REQUEST_SESSION ++ "\",\"seq\":2,\"type\":\"request.resolved\"," ++
            "\"data\":{\"request\":\"r9\",\"decision\":\"once\"}}}\n",
    );
    try rig.wait_gone("Allow once");
    try rig.quit();
}

test "tui request host_closing: notice and clean exit" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.start();
    defer rig.deinit();

    try send(
        rig.peer,
        "{\"jsonrpc\":\"2.0\",\"method\":\"x-ymir/host/closing\"," ++
            "\"params\":{\"close_clients\":true}}\n",
    );
    try wait_end_event(&rig.screen, &rig.stream, &rig.pty, &rig.tui);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, rig.tui.term());
    // The last frame shows the notice on the top row of the empty chat; the line break of the
    // exit scrolls that row into the scrollback, so the check reads the whole screen.
    const gpa = testing.allocator;
    const shown = try rig.screen.terminal.screens.active.dumpStringAlloc(gpa, .{ .screen = .{} });
    defer gpa.free(shown);
    try testing.expectEqual(1, std.mem.count(u8, shown, "Host is shutting down"));
}

/// A completed reasoning item of `REQUEST_SESSION`: two lines of thinking.
const REASONING_EVENT =
    "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"session\":\"" ++
    REQUEST_SESSION ++ "\",\"seq\":2,\"type\":\"item.completed\",\"data\":{" ++
    "\"id\":\"r1\",\"kind\":\"reasoning\",\"status\":\"completed\"," ++
    "\"data\":{\"text\":\"Check the build graph first.\\nThen run the tests.\"}}}}\n";
const REASONING_COLLAPSED_GRID = "▸ Thinking · Check the build graph first.\n";
const REASONING_EXPANDED_GRID =
    "▾ Thinking\n" ++
    "  Check the build graph first.\n" ++
    "  Then run the tests.\n";

test "tui reasoning: 80x24 thinking row is muted, collapsed to one line, Ctrl+T toggles" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.start();
    defer rig.deinit();

    try send(rig.peer, REASONING_EVENT);
    try rig.wait_for("▸ Thinking");
    const head = vt_find_ascii(&rig.screen.terminal, "Thinking") orelse
        return error.MissingThinking;
    try testing.expectEqualStrings(REASONING_COLLAPSED_GRID, try rig.card_rows(head.y, head.y));
    try testing.expect(vt_find_ascii(&rig.screen.terminal, "Then run the tests.") == null);
    // Muted text token of the Targino theme (#8d817e), dim.
    try vt_expect_fg_rgb(&rig.screen.terminal, head.x, head.y, 0x8d, 0x81, 0x7e);
    try testing.expect(vt_cell_style(&rig.screen.terminal, head.x, head.y).flags.faint);

    try write_all(rig.pty.master, "\x14");
    try rig.wait_for("▾ Thinking");
    try testing.expectEqualStrings(REASONING_EXPANDED_GRID, try rig.card_rows(head.y, head.y + 2));
    const body = vt_find_ascii(&rig.screen.terminal, "Then run the tests.") orelse
        return error.MissingThinkingBody;
    try vt_expect_fg_rgb(&rig.screen.terminal, body.x, body.y, 0x8d, 0x81, 0x7e);

    try write_all(rig.pty.master, "\x14");
    try rig.wait_for("▸ Thinking");
    try testing.expect(vt_find_ascii(&rig.screen.terminal, "Then run the tests.") == null);
    try rig.quit();
}

const SCRIPT_CODE = "local a = 1\\ntext(git{x=1,\\n\\ty=2})\\nb()";

/// Sends a script item with `fields` after its code, and one call that it made.
fn send_script(
    rig: *RequestRig,
    id: []const u8,
    status: enum { completed, failed, running },
    fields: []const u8,
) !void {
    const arena = rig.arena_state.allocator();
    const kind = if (status == .running) "item.started" else "item.completed";
    try rig.event(kind, try arena.print(
        "{{\"id\":\"{s}\",\"kind\":\"tool_call\",\"status\":\"{t}\",\"data\":{{" ++
            "\"tool\":\"codemode\",\"args\":{{\"code\":\"{s}\"}}{s}}}}}",
        .{ id, status, SCRIPT_CODE, fields },
    ));
    try rig.event("item.completed", try arena.print(
        "{{\"id\":\"{s}_call\",\"kind\":\"tool_call\",\"status\":\"completed\",\"data\":{{" ++
            "\"tool\":\"read\",\"parent\":\"{s}\",\"args\":{{\"path\":\"a.zig\"}}}}}}",
        .{ id, id },
    ));
}

/// Every cell of `row` in the box has the tint of a removed line; the last column of the screen
/// is not part of the chat.
fn expect_tinted_row(rig: *RequestRig, row: u16, tinted: bool) !void {
    for (2..rig.screen.terminal.cols - 1) |column| {
        const x: u16 = @intCast(column);
        if (tinted) {
            try vt_expect_bg_rgb(&rig.screen.terminal, x, row, 0x2e, 0x15, 0x1b);
        } else try vt_expect_bg_rgb(&rig.screen.terminal, x, row, 0x12, 0x11, 0x12);
    }
}

test "tui script card: 80x24 layout, switch, wrap, copy and the failed statement" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.start();
    defer rig.deinit();
    const long = "boom " ++ "one two three four five six seven " ++
        "one two three four five six seven END";
    try send_script(&rig, "s1", .failed, ",\"duration_ms\":1200," ++
        "\"result\":{\"error_line\":2},\"error\":\"[script error]\\nno x\\n" ++ long ++ "\"");
    try rig.wait_for("  ▌ text(git{x = 1, y = 2})");
    const terminal = &rig.screen.terminal;
    // The preview of the closed card has one color, with no syntax colors on the tint.
    const closed = vt_find_ascii(terminal, "text(git{") orelse return error.MissingPreview;
    try testing.expect(vt_find_ascii(terminal, "local a") == null);
    const ink = vt_cell_style(terminal, closed.x, closed.y).fg_color.value();
    try expect_tinted_row(&rig, closed.y, true);
    try testing.expectEqual(ink, vt_cell_style(terminal, closed.x + 5, closed.y).fg_color.value());
    try write_all(rig.pty.master, "\x0f");
    // The hints are the card's last row: the frame is complete when they show.
    try rig.wait_for("Alt+W wrap · Alt+C copy code");
    const head = vt_find_ascii(terminal, "Script") orelse return error.MissingCard;
    try testing.expectEqualStrings(
        "≡ Script  Read a.zig                                         failed · 1.2s ✗ ▾\n" ++
            "    no x\n" ++
            "  Code\n" ++
            "    local a = 1\n" ++
            "  ▌ text(git{x = 1, y = 2})\n" ++
            "    b()\n" ++
            "  Executed calls (1)\n" ++
            "  └─ • read a.zig\n" ++
            "  Output\n" ++
            "    [script error]\n" ++
            "    no x\n" ++
            "    boom one two three four five six seven one two three four five six seven E…\n" ++
            "                                                  Alt+W wrap · Alt+C copy code\n",
        try rig.card_rows(head.y, head.y + 12),
    );
    for (3..6) |row| {
        try expect_tinted_row(&rig, head.y + @as(u16, @intCast(row)), row == 4);
    }
    try vt_expect_fg_rgb(terminal, 4, head.y + 1, 171, 131, 134);
    try vt_expect_fg_rgb(terminal, 4, head.y + 11, 171, 131, 134);

    // Toggle wrap: a long line wraps onto two rows.
    try write_all(rig.pty.master, "\x1bw");
    try rig.wait_for("Alt+W no wrap · Alt+C copy code");
    try testing.expectEqualStrings(
        "  Code\n" ++
            "    local a = 1\n" ++
            "  ▌ text(git{x = 1, y = 2})\n" ++
            "    b()\n" ++
            "  Executed calls (1)\n" ++
            "  └─ • read a.zig\n" ++
            "  Output\n" ++
            "    [script error]\n" ++
            "    no x\n" ++
            "    boom one two three four five six seven one two three four five six seven EN\n" ++
            "    D\n" ++
            "                                               Alt+W no wrap · Alt+C copy code\n",
        try rig.card_rows(head.y + 2, head.y + 13),
    );

    // Copy gives the bytes that ran: the server repaired nothing.
    const source = "local a = 1\ntext(git{x=1,\n\ty=2})\nb()";
    var buffer: [128]u8 = undefined;
    const encoded = std.base64.standard.Encoder.encode(&buffer, source);
    try write_all(rig.pty.master, "\x1bc");
    try rig.wait_for("Copied the last script");
    try testing.expect(std.mem.find(u8, rig.screen.clipboard(), encoded) != null);
    try rig.quit();
}

test "tui script card: after a repair both views show, mark and copy the code of that view" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.start();
    defer rig.deinit();
    const raw = "local s = \"a\nb\"\nfail(s)\nc()";
    const ran = "local s = \"a\\nb\"\nfail(s)\nc()";
    try rig.event("item.completed", try rig.arena_state.allocator().print(
        "{{\"id\":\"s1\",\"kind\":\"tool_call\",\"status\":\"failed\",\"data\":{{" ++
            "\"tool\":\"codemode\",\"args\":{{\"code\":{f}}}," ++
            "\"result\":{{\"error_line\":2,\"source\":{f}}},\"error\":\"boom\"}}}}",
        .{ std.json.fmt(raw, .{}), std.json.fmt(ran, .{}) },
    ));
    try rig.wait_for("failed ✗ ▸");
    try write_all(rig.pty.master, "\x0f");
    const terminal = &rig.screen.terminal;
    try rig.wait_for("Alt+W wrap · Alt+C copy code");
    _ = vt_find_ascii(terminal, "local s = \"a\\nb\"") orelse return error.NotTheCodeThatRan;
    try testing.expectEqual(null, vt_find_ascii(terminal, "c()  ▌"));
    const failed = vt_find_ascii(terminal, "fail(s)") orelse return error.NoFailedLine;
    try expect_tinted_row(&rig, failed.y, true);
    try expect_tinted_row(&rig, failed.y - 1, false);
    try expect_tinted_row(&rig, failed.y + 1, false);
    var buffer: [128]u8 = undefined;
    const encoded = std.base64.standard.Encoder.encode(&buffer, raw);
    try write_all(rig.pty.master, "\x1bc");
    for (0..200) |_| {
        if (std.mem.find(u8, rig.screen.clipboard(), encoded) != null) break;
        try rig.wait_for("Alt+W wrap · Alt+C copy code");
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    } else return error.NotCopied;
    try rig.quit();
}
test "tui script card: a stop is quiet, a time limit or a run limit is a failure" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    const Case = struct { reason: []const u8, header: []const u8, failure: bool };
    const cases = [_]Case{
        .{ .reason = "\"cancelled\"", .header = "stopped ■ ▸", .failure = false },
        .{ .reason = "\"steered\"", .header = "stopped ■ ▸", .failure = false },
        .{ .reason = "\"timed_out\"", .header = "timed out ✗ ▸", .failure = true },
        .{ .reason = "\"run_limit\"", .header = "limit reached ✗ ▸", .failure = true },
        // A reason of a newer server, and none: a plain failure.
        .{ .reason = "\"new_reason\"", .header = "failed ✗ ▸", .failure = true },
        .{ .reason = "null", .header = "failed ✗ ▸", .failure = true },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case.reason});
        var rig: RequestRig = undefined;
        try rig.start();
        defer rig.deinit();
        const fields = try rig.arena_state.allocator().print(
            ",\"result\":{{\"stop_reason\":{s}}},\"error\":\"why\"",
            .{case.reason},
        );
        try send_script(&rig, "s1", .failed, fields);
        try rig.wait_for(case.header);
        // Only a failure says why below the closed line; the output of a stop is in the open card.
        const terminal = &rig.screen.terminal;
        try testing.expectEqual(case.failure, vt_find_ascii(terminal, "why") != null);
        if (!case.failure) try write_all(rig.pty.master, "\x0f");
        try rig.wait_for("why");
        const at = vt_find_ascii(terminal, "why") orelse return error.MissingOutput;
        const color = vt_cell_style(terminal, at.x, at.y).fg_color.value();
        const danger = color == .rgb and
            color.rgb.r == 171 and color.rgb.g == 131 and color.rgb.b == 134;
        try testing.expectEqual(case.failure, danger);
        try rig.quit();
    }
}

test "tui script card: a call that passes, runs or was stopped has no failure mark" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.start();
    defer rig.deinit();
    try send_script(&rig, "s1", .completed, ",\"output\":\"done\"");
    try rig.wait_for("✓ ▸");
    const stop = ",\"result\":{\"stop_reason\":\"cancelled\"},\"error\":\"interrupted\"";
    try send_script(&rig, "s2", .failed, stop);
    try rig.wait_for("stopped ■ ▸");
    try send_script(&rig, "s3", .running, "");
    try rig.wait_for("… ▸");
    const shown = try rig.card_rows(0, REQUEST_ROWS);
    try testing.expect(std.mem.find(u8, shown, "✗") == null);
    try testing.expect(std.mem.find(u8, shown, "▌ text(") == null);
    try rig.quit();
}

test "tui reasoning: 80x24 live thinking, redacted thinking, and codemode turn with duration" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.start();
    defer rig.deinit();

    // 1. Live thinking started with empty body must render instead of disappearing silently.
    try send(
        rig.peer,
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"session\":\"" ++
            REQUEST_SESSION ++ "\",\"seq\":2,\"type\":\"item.started\",\"data\":{" ++
            "\"id\":\"r_live\",\"kind\":\"reasoning\",\"status\":\"running\"," ++
            "\"at\":\"2026-01-01T00:00:00Z\",\"data\":{\"text\":\"\"}}}}\n",
    );
    try rig.wait_for("… Thinking");

    // 2. Streaming delta updates preview (stripping markdown bold) and expands live with Ctrl+T.
    try send(
        rig.peer,
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"session\":\"" ++
            REQUEST_SESSION ++ "\",\"seq\":3,\"type\":\"item.delta\",\"data\":{" ++
            "\"item\":\"r_live\",\"field\":\"text\",\"offset\":0," ++
            "\"text\":\"**Checking build graph**\\nInspect screen.zig cache.\"}}}\n",
    );
    try rig.wait_for("Checking build graph");
    try write_all(rig.pty.master, "\x14");
    try rig.wait_for("Inspect screen.zig cache.");
    try write_all(rig.pty.master, "\x14");
    try rig.wait_gone("Inspect screen.zig cache.");

    // 3. Completing reasoning followed by a codemode call computes duration (5s) and invalidates
    //    the cached reasoning row cleanly.
    try send(
        rig.peer,
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"session\":\"" ++
            REQUEST_SESSION ++ "\",\"seq\":4,\"type\":\"item.completed\",\"data\":{" ++
            "\"id\":\"r_live\",\"kind\":\"reasoning\",\"status\":\"completed\"," ++
            "\"at\":\"2026-01-01T00:00:00Z\",\"data\":{" ++
            "\"text\":\"**Checking build graph**\\nInspect screen.zig cache.\"}}}}\n",
    );
    try send(
        rig.peer,
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"session\":\"" ++
            REQUEST_SESSION ++ "\",\"seq\":5,\"type\":\"item.completed\",\"data\":{" ++
            "\"id\":\"c1\",\"kind\":\"tool_call\",\"status\":\"completed\"," ++
            "\"at\":\"2026-01-01T00:00:05Z\",\"data\":{\"tool\":\"codemode\"," ++
            "\"args\":{\"code\":\"read{path='ui/tui/screen.zig'}\"},\"output\":\"ok\"}}}}\n",
    );
    try rig.wait_for("▸ Thinking (5s) · Checking build graph");
    try rig.wait_for("Script");

    // 4. Redacted/empty completed reasoning followed by an assistant answer renders duration.
    try send(
        rig.peer,
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"session\":\"" ++
            REQUEST_SESSION ++ "\",\"seq\":6,\"type\":\"item.completed\",\"data\":{" ++
            "\"id\":\"r_red\",\"kind\":\"reasoning\",\"status\":\"completed\"," ++
            "\"at\":\"2026-01-01T00:00:10Z\",\"data\":{\"text\":\"\"}}}}\n",
    );
    try send(
        rig.peer,
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"session\":\"" ++
            REQUEST_SESSION ++ "\",\"seq\":7,\"type\":\"item.completed\",\"data\":{" ++
            "\"id\":\"a1\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
            "\"at\":\"2026-01-01T00:00:14Z\",\"data\":{\"text\":\"Done.\"}}}}\n",
    );
    try rig.wait_for("▸ Thinking (4s)");
    try rig.wait_for("Done.");
    try rig.quit();
}

test "tui slash: 80x24 /thinking and /effort complete and write thinking level" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.start();
    defer rig.deinit();
    const arena = rig.arena_state.allocator();
    const master = rig.pty.master;

    // Switch active model to an Anthropic model offering adaptive|off|low|medium|high.
    try send(
        rig.peer,
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"session\":\"" ++
            REQUEST_SESSION ++ "\",\"seq\":2,\"type\":\"settings.updated\",\"data\":{" ++
            "\"scope\":\"session\",\"key\":\"model\",\"value\":\"anthropic/claude-opus-4-6\"}}}\n",
    );
    try rig.wait_for("claude-opus-4-6");

    // `/thinking h` completes `/thinking high` and writes thinking=high.
    try write_all(master, "/thinking h");
    try expect_prompt(&rig, "/thinking h");
    try rig.wait_for("/thinking high");
    try write_all(master, "\t");
    try expect_prompt(&rig, "/thinking high");
    try write_all(master, "\r");
    const write_high = try request(rig.peer, arena, .@"settings/write");
    try testing.expectEqualStrings("thinking", write_high.params.object.get("key").?.string);
    try testing.expectEqualStrings("high", write_high.params.object.get("value").?.string);
    try respond(rig.peer, write_high.id, "{\"rev\":1,\"seq\":3}");
    try rig.wait_for("Thinking: high");
    try rig.wait_for("· high");

    // `/effort low` alias writes thinking=low directly.
    try write_all(master, "/effort low\r");
    const write_low = try request(rig.peer, arena, .@"settings/write");
    try testing.expectEqualStrings("thinking", write_low.params.object.get("key").?.string);
    try testing.expectEqualStrings("low", write_low.params.object.get("value").?.string);
    try respond(rig.peer, write_low.id, "{\"rev\":2,\"seq\":4}");
    try rig.wait_for("Thinking: low");
    try rig.wait_for("· low");
    try rig.quit();
}

/// `subagents/list` of `REQUEST_SESSION`: a finished run with its cost and a running run
/// with no start time.
const SUBAGENTS_LIST =
    "{\"subagents\":[" ++
    "{\"session\":\"yw_a\",\"state\":\"done\",\"name\":\"builder\",\"role\":\"worker\"," ++
    "\"model\":\"fake/beta\",\"started_ms\":1000,\"ended_ms\":66000," ++
    "\"usage\":{\"cost\":0.12}}," ++
    "{\"session\":\"yw_b\",\"state\":\"running\",\"name\":\"tester\",\"role\":\"reviewer\"," ++
    "\"model\":\"fake/gamma\"}]}";
/// `subagent.updated`: the running run ends.
const SUBAGENT_DONE_EVENT =
    "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"session\":\"" ++
    REQUEST_SESSION ++ "\",\"seq\":3,\"type\":\"subagent.updated\",\"data\":{" ++
    "\"session\":\"yw_b\",\"state\":\"done\",\"name\":\"tester\",\"role\":\"reviewer\"," ++
    "\"model\":\"fake/gamma\"}}}\n";
/// `session/items` of the run `yw_b`.
const SUBAGENT_ITEMS =
    "{\"items\":[" ++
    "{\"id\":\"u1\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
    "\"data\":{\"text\":\"Run the tests\"}}," ++
    "{\"id\":\"a1\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
    "\"data\":{\"text\":\"All tests pass.\"}}]}";
const SUBAGENTS_RULE =
    "  " ++ RULE_20 ++ RULE_20 ++ RULE_20 ++
    "────────────────";
const SUBAGENTS_RUNNING_GRID =
    "  Subagents (2)\n" ++
    SUBAGENTS_RULE ++ "\n" ++
    "\n" ++
    "  ▸ builder                  worker · fake/beta       done        1m5s   $0.12\n" ++
    "    tester                   reviewer · fake/gamma    running        -\n";
const SUBAGENTS_DONE_GRID =
    "  Subagents (2)\n" ++
    SUBAGENTS_RULE ++ "\n" ++
    "\n" ++
    "    builder                  worker · fake/beta       done        1m5s   $0.12\n" ++
    "  ▸ tester                   reviewer · fake/gamma    done           -\n";
const SUBAGENT_TRANSCRIPT_HEAD =
    "Transcript · tester · read-only\n" ++
    "PgUp/PgDn: scroll  Esc: back\n";

test "tui subagents: 80x24 Ctrl+S lists runs, updates states, Enter shows a transcript" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.start();
    defer rig.deinit();
    const arena = rig.arena_state.allocator();

    try write_all(rig.pty.master, "\x13");
    const list = try request(rig.peer, arena, .@"subagents/list");
    try testing.expectEqualStrings(REQUEST_SESSION, list.params.object.get("session").?.string);
    try respond(rig.peer, list.id, SUBAGENTS_LIST);
    try rig.wait_for("Subagents (2)");
    try testing.expectEqualStrings(SUBAGENTS_RUNNING_GRID, try rig.card_rows(0, 4));

    // The drawer follows `subagent.updated`: the ended run shows as done.
    try write_all(rig.pty.master, "\x1b[B");
    try send(rig.peer, SUBAGENT_DONE_EVENT);
    try rig.wait_gone("running");
    try testing.expectEqualStrings(SUBAGENTS_DONE_GRID, try rig.card_rows(0, 4));
    try write_all(rig.pty.master, "\r");
    const items = try request(rig.peer, arena, .@"session/items");
    try testing.expectEqualStrings("yw_b", items.params.object.get("session").?.string);
    try respond(rig.peer, items.id, SUBAGENT_ITEMS);
    try rig.wait_for("All tests pass.");
    try testing.expectEqualStrings(SUBAGENT_TRANSCRIPT_HEAD, try rig.card_rows(0, 1));
    try testing.expect(vt_find_ascii(&rig.screen.terminal, "Run the tests") != null);
    // Read-only: typed text does not reach the editor.
    try write_all(rig.pty.master, "zz");
    try write_all(rig.pty.master, "\x1b");
    try rig.wait_for("Subagents (2)");
    try write_all(rig.pty.master, "\x1b");
    try rig.wait_gone("Subagents (2)");
    try testing.expect(vt_find_ascii(&rig.screen.terminal, "zz") == null);
    try rig.quit();
}

/// Agent messages in the large session of "tui diff".
const DIFF_MESSAGES = 1500;
/// A frame after one typed character on the large session: the changed cells only.
const DIFF_FRAME_BYTES_MAX = 256;
/// Rows 16 to 19 after the key: the last messages, the rule and the editor.
const DIFF_GRID =
    "  Message 1499: the build passed and the tests ran.\n" ++
    "\n" ++
    RULE_20 ++ RULE_20 ++ RULE_20 ++ RULE_20 ++ "\n" ++
    " > x\n";
/// Waits until the program writes nothing for `quiet_ms`; the bytes it wrote stay counted.
fn settle(rig: *RequestRig, quiet_ms: i32) !void {
    for (0..POLLS_MAX * 4) |_| {
        var pfd = [1]c.pollfd{.{ .fd = rig.pty.master, .events = c.POLL.IN, .revents = 0 }};
        if (c.poll(&pfd, 1, quiet_ms) == 0) return;
        rig.screen.pump(rig.pty.master, &rig.stream);
        if (rig.tui.poll_end()) return error.TuiEnded;
    }
    return error.NeverQuiet;
}

test "tui diff: 80x24 a key on a large session writes only the changed cells" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.start();
    defer rig.deinit();
    for (0..DIFF_MESSAGES) |index| {
        var buffer: [512]u8 = undefined;
        const line = try std.mem.print(
            &buffer,
            "{{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{{\"session\":\"" ++
                REQUEST_SESSION ++ "\",\"seq\":{d},\"type\":\"item.completed\",\"data\":{{" ++
                "\"id\":\"m{d}\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
                "\"data\":{{\"text\":\"Message {d:0>4}: the build passed and the tests ran.\"}}" ++
                "}}}}}}\n",
            .{ index + 2, index, index },
        );
        try send(rig.peer, line);
    }
    try rig.wait_for("Message 1499:");
    try settle(&rig, 300);

    const before = rig.screen.bytes_read;
    try write_all(rig.pty.master, "x");
    try rig.wait_for("> x");
    try settle(&rig, 300);
    const frame_bytes = rig.screen.bytes_read - before;
    try testing.expectEqualStrings(DIFF_GRID, try rig.card_rows(16, 19));
    try testing.expect(frame_bytes <= DIFF_FRAME_BYTES_MAX);
    try write_all(rig.pty.master, "\x7f");
    try rig.wait_gone("> x");
    try rig.quit();
}

const START_LOADING_LINE = "Loading session…";
/// The empty chat rows 1 to 17.
const START_BLANK_ROWS = "\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n";
/// Rows 0 to 21 before the host answers the calls that load the session: the chat holds
/// the loading line, and the editor is ready.
const START_LOADING_GRID =
    "  " ++ START_LOADING_LINE ++ "\n" ++
    START_BLANK_ROWS ++
    RULE_20 ++ RULE_20 ++ RULE_20 ++ RULE_20 ++ "\n" ++
    " > Ask anything… (/ for commands)\n" ++
    RULE_20 ++ RULE_20 ++ RULE_20 ++ RULE_20 ++ "\n" ++
    " " ++ U1_HINT_LINE ++ "\n";
/// Rows 0 to 21 after the answers: the empty session.
const START_READY_GRID =
    "\n" ++
    START_BLANK_ROWS ++
    RULE_20 ++ RULE_20 ++ RULE_20 ++ RULE_20 ++ "\n" ++
    " > Ask anything… (/ for commands)\n" ++
    RULE_20 ++ RULE_20 ++ RULE_20 ++ RULE_20 ++ "\n" ++
    " " ++ U1_HINT_LINE ++ "\n";
test "tui start: 80x24 the first frame shows before the host answers the session calls" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.connect();
    defer rig.deinit();
    const arena = rig.arena_state.allocator();
    // The four calls go out at once; none waits for the reply of another.
    const subscribe = try request(rig.peer, arena, .@"session/subscribe");
    const read = try request(rig.peer, arena, .@"session/read");
    const settings = try request(rig.peer, arena, .@"settings/read");
    const commands = try request(rig.peer, arena, .@"commands/list");
    try rig.wait_for(START_LOADING_LINE);
    try rig.wait_for(U1_HINT_LINE);
    try testing.expectEqualStrings(START_LOADING_GRID, try rig.card_rows(0, 21));

    // The editor takes keys while the session loads.
    try write_all(rig.pty.master, "x");
    try rig.wait_for("> x");
    try write_all(rig.pty.master, "\x7f");
    try rig.wait_gone("> x");

    try respond(rig.peer, commands.id, U1_COMMANDS_LIST);
    try respond(rig.peer, settings.id, REQUEST_SETTINGS);
    try respond(rig.peer, read.id, try empty_read_json(arena, REQUEST_SESSION, "Asks"));
    try respond(rig.peer, subscribe.id, try empty_snapshot_json(arena, REQUEST_SESSION, "Asks"));
    try rig.wait_for("Asks");
    try rig.wait_gone(START_LOADING_LINE);
    try testing.expectEqualStrings(START_READY_GRID, try rig.card_rows(0, 21));
    try rig.quit();
}

const RECONNECT_LOST_LINE = "── Disconnected, try 1 ─";
const RECONNECT_BACK_LINE = "Reconnected to the host";
/// Rows 0 to 21 after the link is back and the replay sent the next event.
const RECONNECT_GRID =
    "  Built after the reconnect.\n" ++
    "\n" ++
    "  " ++ RECONNECT_BACK_LINE ++ "\n" ++
    START_BLANK_ROWS[2..] ++
    RULE_20 ++ RULE_20 ++ RULE_20 ++ RULE_20 ++ "\n" ++
    " > half a prompt\n" ++
    RULE_20 ++ RULE_20 ++ RULE_20 ++ RULE_20 ++ "\n" ++
    " " ++ U1_HINT_LINE ++ "\n";
test "tui reconnect: 80x24 a lost link links again, replays after its seq, keeps the prompt" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.start();
    defer rig.deinit();
    const io = testing.io;
    const arena = rig.arena_state.allocator();

    try write_all(rig.pty.master, "half a prompt");
    try expect_prompt(&rig, "half a prompt");
    // The link ends; `deinit` still closes the old socket when the new one does not come.
    try testing.expectEqual(0, c.shutdown(rig.peer.socket.handle, c.SHUT.RDWR));
    try readable(rig.h.listener.socket.handle);
    const peer = try rig.h.listener.accept(io);
    rig.peer.close(io);
    rig.peer = peer;
    try rig.wait_for(RECONNECT_LOST_LINE);
    try rig.initialize();
    const subscribe = try request(rig.peer, arena, .@"session/subscribe");
    const params = subscribe.params.object;
    try testing.expectEqualStrings(REQUEST_SESSION, params.get("session").?.string);
    try testing.expectEqual(1, params.get("after_seq").?.integer);
    try testing.expectEqualStrings("none", params.get("snapshot").?.string);
    try respond(rig.peer, subscribe.id, "{\"last_seq\":1}");
    try rig.wait_for(RECONNECT_BACK_LINE);
    try send(
        rig.peer,
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"session\":\"" ++
            REQUEST_SESSION ++ "\",\"seq\":2,\"type\":\"item.completed\",\"data\":{" ++
            "\"id\":\"m1\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
            "\"data\":{\"text\":\"Built after the reconnect.\"}}}}\n",
    );
    try rig.wait_for("Built after the reconnect.");
    try testing.expectEqualStrings(RECONNECT_GRID, try rig.card_rows(0, 21));
    try write_all(rig.pty.master, "\x03");
    try expect_prompt(&rig, "");
    try rig.quit();
}

test "tui reconnect: a host that stays away keeps the client; the quit line resumes" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.start();
    defer rig.deinit();
    try write_all(rig.pty.master, "start\r");
    try rig.expect_turn("start", "steer");
    try rig.wait_for(" Working ");
    try rig.host_away();
    // Five tries failed; the turn clock does not show while the link is down.
    try rig.wait_for("── Disconnected, try 6 ─");
    try rig.wait_gone(" Working ");
    try rig.wait_gone("ask  running");
    try write_all(rig.pty.master, "more\r");
    try rig.wait_for("Not connected to the host: this action did not run");
    try expect_prompt(&rig, "more");
    try write_all(rig.pty.master, "\x03");
    try expect_prompt(&rig, "");
    try write_all(rig.pty.master, "\x04");
    try wait_end_event(&rig.screen, &rig.stream, &rig.pty, &rig.tui);
    try testing.expectEqual(std.process.Child.Term{ .exited = 1 }, rig.tui.term());
    const gpa = testing.allocator;
    const shown = try rig.screen.terminal.screens.active.dumpStringAlloc(gpa, .{ .screen = .{} });
    defer gpa.free(shown);
    const line = "ymir: the host is not connected; continue with: ymir --session " ++
        REQUEST_SESSION;
    try testing.expectEqual(1, std.mem.count(u8, shown, line));
}

test "tui reconnect: a client whose host is away sleeps between its tries" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    const before_ms = children_cpu_ms();
    var rig: RequestRig = undefined;
    try rig.start_with(.{ .methods = ",\"x-ymir/usage\"" });
    defer rig.deinit();
    // The refused read is due again after 1 s, while the host is away.
    const usage = try request(rig.peer, rig.arena_state.allocator(), .@"x-ymir/usage");
    try respond_error(rig.peer, usage.id, "unavailable", "no usage");
    try rig.event("item.completed", "{\"id\":\"m1\",\"kind\":\"agent_message\"," ++
        "\"status\":\"completed\",\"data\":{\"text\":\"Usage was refused.\"}}");
    try rig.wait_for("Usage was refused.");
    try rig.host_away();
    // The tries to this one take about 4 s.
    try rig.wait_for("── Disconnected, try 6 ─");
    try write_all(rig.pty.master, "\x04");
    try wait_end_event(&rig.screen, &rig.stream, &rig.pty, &rig.tui);
    const used_ms = children_cpu_ms() - before_ms;
    errdefer std.debug.print("processor time of the client: {d} ms\n", .{used_ms});
    try testing.expect(used_ms < AWAY_CPU_MS_MAX);
}
/// The processor time of a client from its start to the sixth try. A loop with no sleep
/// uses about 3 s.
const AWAY_CPU_MS_MAX = 1000;

/// The processor time of the child processes that ended.
fn children_cpu_ms() i64 {
    const usage = posix.getrusage(posix.rusage.CHILDREN);
    const seconds: i64 = usage.utime.sec + usage.stime.sec;
    const micros: i64 = usage.utime.usec + usage.stime.usec;
    return seconds * std.time.ms_per_s + @divFloor(micros, std.time.us_per_ms);
}

test "tui reconnect: a prompt with no reply does not say that it did not run" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.start();
    defer rig.deinit();
    try write_all(rig.pty.master, "more\r");
    _ = try request(rig.peer, rig.arena_state.allocator(), .@"turn/start");
    try rig.host_away();
    try rig.wait_for("No reply from the host: this action may have run");
    try expect_prompt(&rig, "more");
    try write_all(rig.pty.master, "\x03");
    try expect_prompt(&rig, "");
    try write_all(rig.pty.master, "\x04");
    try wait_end_event(&rig.screen, &rig.stream, &rig.pty, &rig.tui);
}

test "tui reconnect: a quick return still says that the action may have run" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.start();
    defer rig.deinit();
    const arena = rig.arena_state.allocator();
    try write_all(rig.pty.master, "more\r");
    _ = try request(rig.peer, arena, .@"turn/start");
    try rig.link_again();
    try exchange(rig.peer, arena, .@"session/subscribe", "{\"last_seq\":1}");
    try rig.wait_for("Reconnected to the host: the action with no reply may have run");
    // The next return has no such action.
    try rig.link_again();
    try exchange(rig.peer, arena, .@"session/subscribe", "{\"last_seq\":1}");
    try rig.wait_gone("may have run");
    try rig.wait_for(RECONNECT_BACK_LINE);
    try expect_prompt(&rig, "more");
    try write_all(rig.pty.master, "\x03");
    try expect_prompt(&rig, "");
    try rig.quit();
}

test "tui reconnect: a session that was loading loads on the new link" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.connect();
    defer rig.deinit();
    const arena = rig.arena_state.allocator();
    try rig.wait_for(START_LOADING_LINE);
    try write_all(rig.pty.master, "half a prompt");
    try expect_prompt(&rig, "half a prompt");
    try rig.link_again();
    const subscribe = try request(rig.peer, arena, .@"session/subscribe");
    try testing.expectEqualStrings("full", subscribe.params.object.get("snapshot").?.string);
    try rig.wait_for(RECONNECT_BACK_LINE);
    try rig.wait_for(START_LOADING_LINE);
    try respond(rig.peer, subscribe.id, try empty_snapshot_json(arena, REQUEST_SESSION, "Asks"));
    const read = try empty_read_json(arena, REQUEST_SESSION, "Asks");
    try exchange(rig.peer, arena, .@"session/read", read);
    try exchange(rig.peer, arena, .@"settings/read", REQUEST_SETTINGS);
    try exchange(rig.peer, arena, .@"commands/list", U1_COMMANDS_LIST);
    try rig.wait_for("Asks");
    try rig.wait_gone(START_LOADING_LINE);
    try expect_prompt(&rig, "half a prompt");
    try write_all(rig.pty.master, "\x03");
    try expect_prompt(&rig, "");
    try rig.quit();
}

test "tui retry: the rule counts the attempts; the end is one sentence and a key" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.start();
    defer rig.deinit();
    try write_all(rig.pty.master, "start\r");
    try rig.expect_turn("start", "steer");
    try rig.wait_for(" Working ");
    try rig.event("item.completed", RETRY_PROMPT);
    try rig.event("status.updated", RETRY_STATUS);
    try rig.wait_for(" Retrying (attempt 2 of 10) ");
    try rig.event("item.started", RETRY_STARTED);
    try rig.wait_for(" Working ");
    try rig.event("status.updated", RETRY_STATUS);
    try rig.wait_for(" Retrying (attempt 2 of 10) ");
    try rig.event("item.completed", RETRY_NOTICE);
    try rig.event("item.completed", RETRY_FAILED);
    // A frame draws between the failed answer and the end of the turn.
    try rig.wait_for(RETRY_ERROR);
    try rig.event("turn.completed", "{\"status\":\"failed\"}");
    try exchange(rig.peer, rig.arena_state.allocator(), .@"session/stats", STATS);
    try rig.wait_gone("Esc to interrupt");
    const shown = try rig.card_rows(0, 21);
    try testing.expectEqual(1, std.mem.count(u8, shown, RETRY_ERROR));
    try testing.expectEqual(0, std.mem.count(u8, shown, "retry_exhausted"));
    try testing.expectEqual(0, std.mem.count(u8, shown, "retries exhausted"));
    const key = "\n  Up: edit the last prompt and send it again\n";
    try testing.expectEqual(1, std.mem.count(u8, shown, key));
    try write_all(rig.pty.master, "\x1b[A");
    try expect_prompt(&rig, "start");
    try write_all(rig.pty.master, "\x03");
    try expect_prompt(&rig, "");
    try rig.quit();
}
const RETRY_ERROR = "The provider did not answer";
const RETRY_PROMPT = "{\"id\":\"u1\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
    "\"data\":{\"text\":\"start\"}}";
const RETRY_STATUS = "{\"busy\":true,\"retry\":{\"attempt\":2,\"max\":10,\"delay_ms\":500," ++
    "\"x-ymir/error\":\"" ++ RETRY_ERROR ++ "\",\"x-ymir/cause\":\"transient\"}}";
const RETRY_STARTED = "{\"id\":\"m1\",\"kind\":\"agent_message\",\"status\":\"running\"," ++
    "\"data\":{\"text\":\"\"}}";
const RETRY_NOTICE = "{\"id\":\"n1\",\"kind\":\"notice\",\"status\":\"completed\",\"data\":{" ++
    "\"level\":\"error\",\"code\":\"retry_exhausted\"," ++
    "\"text\":\"retries exhausted (transient): " ++ RETRY_ERROR ++ "\"}}";
const RETRY_FAILED = "{\"id\":\"m1\",\"kind\":\"agent_message\",\"status\":\"failed\"," ++
    "\"data\":{\"text\":\"\",\"x-ymir/error\":\"" ++ RETRY_ERROR ++ "\"}}";

/// A command of about 1500 bytes: it starts with FIRST and ends with LAST.
const LONG_COMMAND = "FIRST " ++ LONG_WORDS ++ LONG_WORDS ++ LONG_WORDS ++ LONG_WORDS ++ " LAST";
const LONG_WORDS = LONG_PART ++ LONG_PART ++ LONG_PART ++ LONG_PART ++ LONG_PART ++ LONG_PART;
const LONG_PART = "zig build test -Dfilter=name -Dui=both && git status --short; ";

test "tui request approval: a long command keeps the buttons and the keys, and scrolls" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    for ([_]u16{ 24, 15 }) |rows| {
        var rig: RequestRig = undefined;
        try rig.start_with(.{ .rows = rows });
        defer rig.deinit();
        try rig.ask("request/approval", "r1", "\"kind\":\"command\"," ++
            "\"title\":\"Run a command\",\"reason\":\"" ++ LONG_COMMAND ++ "\"," ++
            "\"available_decisions\":[\"once\",\"deny\",\"cancel\"]");
        const buttons = "▸ [y] Allow once    [n] Deny    [Esc] Cancel";
        const keys = "Enter: choose  Left/Right: move  Esc: cancel";
        try rig.wait_for(keys);
        try rig.wait_for(buttons);
        try rig.wait_for("FIRST zig build");
        try rig.wait_for("Approve command");
        try rig.wait_for("… rows 1-");
        try rig.wait_for("Up/Down, PgUp/PgDn: read the rest");
        try write_all(rig.pty.master, "\x1b[B");
        try rig.wait_for("… rows 2-");
        try write_all(rig.pty.master, "\x1b[A");
        try rig.wait_for("… rows 1-");
        for (0..8) |_| try write_all(rig.pty.master, "\x1b[6~");
        try rig.wait_for(" LAST");
        try rig.wait_for(buttons);
        try rig.wait_for(keys);
        // The offset stops at the end: one page up moves the text at once.
        try write_all(rig.pty.master, "\x1b[5~");
        try rig.wait_gone(" LAST");
        try write_all(rig.pty.master, "y");
        try rig.expect_respond("r1", .{ .decision = "once" });
        try rig.wait_gone("Allow once");
        try rig.quit();
    }
}

/// Rows 0 to 9 of the 80x15 screen: the card fills them, and the hint counts the options.
const REQUEST_OPTIONS_GRID =
    "── Choose ─────────" ++ "─" ++ RULE_20 ++ RULE_20 ++ RULE_20 ++ "\n" ++
    "  Pick one\n" ++
    "▸ o1\n  o2\n  o3\n  o4\n  o5\n  o6\n  o7\n" ++
    "  Up/Down: move  Enter: choose  Esc: cancel  1/8\n";

test "tui request dialog select: 80x15 the hint counts the options that do not fit" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.start_with(.{ .rows = 15 });
    defer rig.deinit();
    try rig.ask("request/dialog", "r1", "\"kind\":\"select\",\"title\":\"Pick one\"," ++
        "\"options\":[\"o1\",\"o2\",\"o3\",\"o4\",\"o5\",\"o6\",\"o7\",\"o8\"]");
    try rig.wait_for("Up/Down: move  Enter: choose");
    try testing.expectEqualStrings(REQUEST_OPTIONS_GRID, try rig.card_rows(0, 9));
    for (0..7) |_| try write_all(rig.pty.master, "\x1b[B");
    try rig.wait_for("▸ o8");
    try rig.wait_for("Esc: cancel  8/8");
    try write_all(rig.pty.master, "\r");
    try rig.expect_respond("r1", .{ .text = "o8" });
    // All the options show: no count.
    try rig.ask("request/dialog", "r2", "\"kind\":\"select\",\"title\":\"Pick two\"," ++
        "\"options\":[\"o1\",\"o2\"]");
    try rig.wait_for("Pick two");
    try rig.wait_for("Up/Down: move  Enter: choose");
    try testing.expectEqualStrings(
        "▸ o1\n  o2\n  Up/Down: move  Enter: choose  Esc: cancel",
        std.mem.trimEnd(u8, try rig.card_rows(5, 7), "\n"),
    );
    try write_all(rig.pty.master, "\r");
    try rig.expect_respond("r2", .{ .text = "o1" });
    try rig.wait_gone("Pick two");
    try rig.quit();
}

test "tui request: a large draft and a workflow row give way to an open card" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    const policy = "\"kind\":\"select\",\"title\":\"Allow bash?\\n\\n" ++ LONG_COMMAND ++
        "\\n\\nrule: ask\",\"options\":[\"Allow once\",\"Allow for this session\"," ++
        "\"Always in this project\",\"Deny\"]";
    const once = "\"kind\":\"command\",\"title\":\"Run a command\",\"reason\":\"" ++
        LONG_COMMAND ++ "\",\"available_decisions\":[\"once\",\"deny\",\"cancel\"]";
    const Case = struct {
        method: []const u8,
        fields: []const u8,
        choices: []const []const u8,
        keys: []const u8,
        /// The last text of the card.
        last: []const u8,
        deny: []const u8,
        answer: Answer,
    };
    const cases = [_]Case{
        .{
            .method = "request/dialog",
            .fields = policy,
            .choices = &.{
                "▸ Allow once",
                "  Allow for this session",
                "  Always in this project",
                "  Deny",
            },
            .keys = "Up/Down: move  Enter: choose  Esc: cancel",
            .last = "rule: ask",
            .deny = "\x1b[B\x1b[B\x1b[B\r",
            .answer = .{ .text = "Deny" },
        },
        .{
            .method = "request/approval",
            .fields = once,
            .choices = &.{"▸ [y] Allow once    [n] Deny    [Esc] Cancel"},
            .keys = "Enter: choose  Left/Right: move  Esc: cancel",
            .last = " LAST",
            .deny = "n",
            .answer = .{ .decision = "deny" },
        },
    };
    const words: [700]u8 = @splat('d');
    for ([_]u16{ 24, 15 }) |rows| {
        var rig: RequestRig = undefined;
        try rig.start_with(.{ .rows = rows });
        defer rig.deinit();
        try rig.event("subagent.updated", WORKFLOW_ROW);
        try rig.wait_for("Workflow deploy step 4 check");
        try write_all(rig.pty.master, words ++ " END");
        try rig.wait_for("d END");
        for (cases, 0..) |case, index| {
            const id: []const u8 = if (index == 0) "r1" else "r2";
            try rig.ask(case.method, id, case.fields);
            try rig.wait_for("Allow once");
            try rig.wait_for(case.keys);
            for (case.choices) |choice| try rig.wait_for(choice);
            try rig.wait_for("PgUp/PgDn: read the rest");
            for (0..30) |_| try write_all(rig.pty.master, "\x1b[6~");
            try rig.wait_for(case.last);
            try rig.wait_for(case.keys);
            for (case.choices) |choice| try rig.wait_for(choice);
            for (0..30) |_| try write_all(rig.pty.master, "\x1b[5~");
            try rig.wait_for(if (index == 0) "Allow bash?" else "Run a command");
            try write_all(rig.pty.master, case.deny);
            try rig.expect_respond(id, case.answer);
            try rig.wait_gone("Allow once");
            try rig.wait_for("d END");
        }
        // More options than rows: the chosen one and the keys stay.
        try rig.ask("request/dialog", "r3", "\"kind\":\"select\",\"title\":\"Pick one\"," ++
            "\"options\":[\"o1\",\"o2\",\"o3\",\"o4\",\"o5\",\"o6\",\"o7\",\"o8\"]");
        try rig.wait_for("▸ o1");
        try rig.wait_for("Up/Down: move  Enter: choose");
        for (0..7) |_| try write_all(rig.pty.master, "\x1b[B");
        try rig.wait_for("▸ o8");
        try rig.wait_for("Pick one");
        try rig.wait_for("Up/Down: move  Enter: choose");
        try write_all(rig.pty.master, "\r");
        try rig.expect_respond("r3", .{ .text = "o8" });
        try rig.wait_gone("Pick one");
        try ask_long(&rig, "Which store?", "");
        try rig.wait_for("SQLite");
        for ([_][]const u8{ "Which store?", "Postgres", "Memory", "You decide" }) |text| {
            try rig.wait_for(text);
        }
        try rig.wait_for("Esc: cancel");
        try write_all(rig.pty.master, "\x1b");
        try rig.expect_respond("q1", .cancelled);
        try rig.wait_for("d END");
        try write_all(rig.pty.master, "\x03");
        try rig.wait_for("Ask anything");
        try rig.quit();
    }
}
const WORKFLOW_ROW = "{\"session\":\"yw_wf\",\"state\":\"running\",\"agent\":\"workflow\"," ++
    "\"role\":\"workflow\",\"workflow\":{\"name\":\"deploy\",\"step\":4,\"verb\":\"check\"," ++
    "\"state\":\"running\"}}";

/// Rows 18 to 21 after Ctrl+G: the editor appended to the prompt file.
const EDITOR_GRID =
    RULE_20 ++ RULE_20 ++ RULE_20 ++ RULE_20 ++ "\n" ++
    " > first and more\n" ++
    RULE_20 ++ RULE_20 ++ RULE_20 ++ RULE_20 ++ "\n" ++
    " " ++ U1_HINT_LINE ++ "\n";

/// Waits until the prompt row shows `shown` (or the dim placeholder when empty).
fn expect_prompt(rig: *RequestRig, shown: []const u8) !void {
    var buffer: [128]u8 = undefined;
    const row = if (shown.len > 0)
        try std.mem.print(&buffer, " > {s}\n", .{shown})
    else
        " > Ask anything… (/ for commands)\n";
    for (0..POLLS_MAX) |_| {
        if (std.mem.eql(u8, row, try rig.card_rows(19, 19))) return;
        try settle(rig, 50);
    }
    std.debug.print("prompt row: {s}\nwanted: {s}", .{ try rig.card_rows(19, 19), row });
    return error.PromptNotSeen;
}
test "tui editor: 80x24 word keys, kill ring, undo, Ctrl+C, Ctrl+G and Ctrl+D" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    // The shell runs `$EDITOR "$1"`: the "editor" appends to the prompt file.
    try rig.start_with(.{ .env = &.{"EDITOR=printf ' and more' >>"} });
    defer rig.deinit();
    const master = rig.pty.master;
    try write_all(master, "one two three");
    try expect_prompt(&rig, "one two three");
    // Ctrl+W, then Ctrl+A and a key at the start.
    try write_all(master, "\x17");
    try expect_prompt(&rig, "one two");
    try write_all(master, "\x01X");
    try expect_prompt(&rig, "Xone two");
    // Ctrl+E, Alt+Backspace, then Ctrl+Y and Alt+Y cycle the two kills.
    try write_all(master, "\x05\x1b\x7f");
    try expect_prompt(&rig, "Xone");
    try write_all(master, "\x19");
    try expect_prompt(&rig, "Xone two");
    try write_all(master, "\x1by");
    try expect_prompt(&rig, "Xone three");
    // Alt+B, then Alt+D erases the word after the cursor.
    try write_all(master, "\x1bb\x1bd");
    try expect_prompt(&rig, "Xone");
    // Ctrl+_ undoes it; Ctrl+K erases to the line end, Ctrl+U to its start.
    try write_all(master, "\x1f");
    try expect_prompt(&rig, "Xone three");
    try write_all(master, "\x05\x1b[D\x1b[D\x1b[D\x0b");
    try expect_prompt(&rig, "Xone th");
    try write_all(master, "\x15");
    try expect_prompt(&rig, "");
    try write_all(master, "\x1f");
    try expect_prompt(&rig, "Xone th");
    // Ctrl+C clears a draft and the program goes on.
    try write_all(master, "\x03");
    try expect_prompt(&rig, "");
    try testing.expect(!rig.tui.poll_end());
    // Ctrl+G: the editor gets the draft and the prompt gets what it wrote.
    try write_all(master, "first\x07");
    try expect_prompt(&rig, "first and more");
    try testing.expectEqualStrings(EDITOR_GRID, try rig.card_rows(18, 21));
    // Ctrl+D erases the next character; on an empty prompt it ends the program.
    try write_all(master, "\x01\x04");
    try expect_prompt(&rig, "irst and more");
    try write_all(master, "\x15\x0b\x04");
    try wait_end_event(&rig.screen, &rig.stream, &rig.pty, &rig.tui);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, rig.tui.term());
}

/// Rows 14 to 21 while a turn runs with a steer and a follow-up in the queue.
const QUEUE_GRID =
    "  [steer, not read] nudge\n" ++
    "  [queued] later\n" ++
    "  Alt+Up: select a message\n" ++
    "\n" ++
    ACTIVITY_RULE ++ "\n" ++
    " > Ask anything… (/ for commands)\n" ++
    RULE_20 ++ RULE_20 ++ RULE_20 ++ RULE_20 ++ "\n" ++
    " " ++ U1_HINT_LINE ++ "\n";

/// Rows 14 to 21 after Alt+Up then Enter took the follow-up back into the editor.
const DEQUEUED_GRID =
    "\n" ++
    "  [steer, not read] nudge\n" ++
    "  Alt+Up: select a message\n" ++
    "\n" ++
    ACTIVITY_RULE_EDIT_QUEUE ++ "\n" ++
    " > later\n" ++
    RULE_20 ++ RULE_20 ++ RULE_20 ++ RULE_20 ++ "\n" ++
    " " ++ U1_HINT_LINE ++ "\n";
/// A `queue.updated` event with `entries`, the JSON objects of the queue.
fn send_queue(rig: *RequestRig, seq: u32, entries: []const u8) !void {
    var buffer: [1024]u8 = undefined;
    const line = try std.mem.print(
        &buffer,
        "{{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{{\"session\":\"" ++
            REQUEST_SESSION ++ "\",\"seq\":{d},\"type\":\"queue.updated\",\"data\":[{s}]}}}}\n",
        .{ seq, entries },
    );
    try send(rig.peer, line);
}

const QUEUED_STEER =
    "{\"id\":\"q_1\",\"text\":\"nudge\",\"mode\":\"steer\",\"at\":\"2026-12-11T08:00:00.000Z\"}";
const QUEUED_FOLLOW_UP =
    "{\"id\":\"q_2\",\"text\":\"later\",\"mode\":\"queue\",\"at\":\"2026-12-11T08:00:01.000Z\"}";

test "tui queue: 80x24 Enter starts, then queues; Alt+Enter steers; Alt+Up takes back" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.connect_with(.{ .methods = ",\"queue/list\",\"queue/cancel\"" });
    defer rig.deinit();
    const arena = rig.arena_state.allocator();
    // The subscribe brings the queue of the session with `queue/list`.
    try rig.answer_each(&.{
        .{
            .method = .@"session/subscribe",
            .result = try empty_snapshot_json(arena, REQUEST_SESSION, "Asks"),
        },
        .{ .method = .@"queue/list", .result = "{\"queue\":[]}" },
        .{
            .method = .@"session/read",
            .result = try empty_read_json(arena, REQUEST_SESSION, "Asks"),
        },
        .{ .method = .@"settings/read", .result = REQUEST_SETTINGS },
        .{ .method = .@"commands/list", .result = U1_COMMANDS_LIST },
    });
    try rig.wait_for("Asks");
    const master = rig.pty.master;
    // Enter starts the turn; while it runs, Alt+Enter steers and Enter queues a follow-up.
    try write_all(master, "start\r");
    try rig.expect_turn("start", "steer");
    try rig.wait_for("Working");
    try write_all(master, "nudge\x1b\r");
    try rig.expect_turn("nudge", "steer");
    try write_all(master, "later\r");
    try rig.expect_turn("later", "queue");
    try send_queue(&rig, 2, QUEUED_STEER ++ "," ++ QUEUED_FOLLOW_UP);
    try rig.wait_for("[queued] later");
    try expect_prompt(&rig, "");
    const queued = try rig.card_rows(14, 21);
    try testing.expectEqualStrings(QUEUE_GRID, try mask_activity(arena, queued));
    // Alt+Up selects the last entry; Enter cancels it and puts its text in the editor.
    try write_all(master, "\x1b[1;3A");
    try rig.wait_for("> [queued] later");
    try write_all(master, "\r");
    const cancel = try request(rig.peer, arena, .@"queue/cancel");
    try testing.expectEqualStrings(REQUEST_SESSION, cancel.params.object.get("session").?.string);
    try testing.expectEqualStrings("q_2", cancel.params.object.get("id").?.string);
    try respond(rig.peer, cancel.id, "{\"seq\":3}");
    try send_queue(&rig, 3, QUEUED_STEER);
    try expect_prompt(&rig, "later");
    try rig.wait_gone("[queued]");
    const dequeued = try rig.card_rows(14, 21);
    try testing.expectEqualStrings(DEQUEUED_GRID, try mask_activity(arena, dequeued));
    try write_all(master, "\x15");
    try expect_prompt(&rig, "");
    try rig.quit();
}

test "tui queue strip: delivery order, s/b/x/move controls, sent steer, and 80x12 64 rows" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    {
        var rig: RequestRig = undefined;
        try rig.connect_with(.{
            .methods = ",\"queue/list\",\"queue/cancel\",\"queue/update\"",
        });
        defer rig.deinit();
        const arena = rig.arena_state.allocator();
        try rig.answer_each(&.{
            .{
                .method = .@"session/subscribe",
                .result = try empty_snapshot_json(arena, REQUEST_SESSION, "Asks"),
            },
            .{ .method = .@"queue/list", .result = "{\"queue\":[]}" },
            .{
                .method = .@"session/read",
                .result = try empty_read_json(arena, REQUEST_SESSION, "Asks"),
            },
            .{ .method = .@"settings/read", .result = REQUEST_SETTINGS },
            .{ .method = .@"commands/list", .result = U1_COMMANDS_LIST },
        });
        try rig.wait_for("Asks");
        const master = rig.pty.master;
        try write_all(master, "start\r");
        try rig.expect_turn("start", "steer");
        try rig.wait_for("Working");

        // Mixed server order: queued, unread steer, queued, sent steer.
        const q1 = "{\"id\":\"q_1\",\"text\":\"first queued\"," ++
            "\"mode\":\"queue\",\"at\":\"2026-12-24T08:00:00Z\"}";
        const q2 = "{\"id\":\"q_2\",\"text\":\"unread steer\"," ++
            "\"mode\":\"steer\",\"handoff\":\"offered\",\"at\":\"2026-12-24T08:00:01Z\"}";
        const q3 = "{\"id\":\"q_3\",\"text\":\"second queued\"," ++
            "\"mode\":\"queue\",\"at\":\"2026-12-24T08:00:02Z\"}";
        const q4 = "{\"id\":\"q_4\",\"text\":\"already sent\"," ++
            "\"mode\":\"steer\",\"handoff\":\"sent\",\"at\":\"2026-12-24T08:00:03Z\"}";
        try send_queue(&rig, 2, q1 ++ "," ++ q2 ++ "," ++ q3 ++ "," ++ q4);
        try rig.wait_for("+1 more · Alt+Up: select a message");
        try rig.wait_for("[steer, not read] unread steer");
        try rig.wait_for("[steer, sent] already sent");
        const rest_grid =
            "  [steer, not read] unread steer\n" ++
            "  [steer, sent] already sent\n" ++
            "  [queued] first queued\n" ++
            "  +1 more · Alt+Up: select a message\n" ++
            "\n" ++
            ACTIVITY_RULE ++ "\n" ++
            " > Ask anything… (/ for commands)\n" ++
            RULE_20 ++ RULE_20 ++ RULE_20 ++ RULE_20 ++ "\n" ++
            " " ++ U1_HINT_LINE ++ "\n";
        try testing.expectEqualStrings(
            rest_grid,
            try mask_activity(arena, try rig.card_rows(13, 21)),
        );

        // Alt+Up selects q_3 (last in delivery order).
        try write_all(master, "\x1b[1;3A");
        try rig.wait_for("> [queued] second queued");
        try rig.wait_for("Enter edit · s send now · x remove · Alt+Up/Down move · Esc back");
        const sel_queued_grid =
            "  [steer, not read] unread steer\n" ++
            "  [steer, sent] already sent\n" ++
            "  [queued] first queued\n" ++
            "> [queued] second queued\n" ++
            "  Enter edit · s send now · x remove · Alt+Up/Down move · Esc back\n" ++
            "\n" ++
            ACTIVITY_RULE_UNFOCUSED ++ "\n" ++
            " > Ask anything… (/ for commands)\n" ++
            RULE_20 ++ RULE_20 ++ RULE_20 ++ RULE_20 ++ "\n" ++
            " " ++ U1_HINT_LINE ++ "\n";
        try testing.expectEqualStrings(
            sel_queued_grid,
            try mask_activity(arena, try rig.card_rows(12, 21)),
        );

        // Bracketed paste is ignored while a queue strip row is selected.
        try paste_text(master, "should not paste");

        // Alt+Up while selected moves q_3 up within queued mode; selection follows q_3.
        try write_all(master, "\x1b[1;3A");
        const mv = try request(rig.peer, arena, .@"queue/update");
        try testing.expectEqualStrings("q_3", mv.params.object.get("id").?.string);
        try testing.expectEqualStrings("up", mv.params.object.get("move").?.string);
        try respond(rig.peer, mv.id, "{\"seq\":3,\"changed\":true}");
        try send_queue(&rig, 3, q3 ++ "," ++ q2 ++ "," ++ q1 ++ "," ++ q4);
        try rig.wait_for("> [queued] second queued");

        // 's' promotes q_3 to steer; selection follows q_3 into the steer group.
        try write_all(master, "s");
        const to_steer = try request(rig.peer, arena, .@"queue/update");
        try testing.expectEqualStrings("q_3", to_steer.params.object.get("id").?.string);
        try testing.expectEqualStrings("steer", to_steer.params.object.get("mode").?.string);
        try respond(rig.peer, to_steer.id, "{\"seq\":4,\"changed\":true}");
        const q3_steer = "{\"id\":\"q_3\",\"text\":\"second queued\"," ++
            "\"mode\":\"steer\",\"at\":\"2026-12-24T08:00:02Z\"}";
        try send_queue(&rig, 4, q3_steer ++ "," ++ q2 ++ "," ++ q1 ++ "," ++ q4);
        try rig.wait_for("> [steer, not read] second queued");
        try rig.wait_for(
            "Enter edit · b back to queue · Alt+Up/Down move · Esc back",
        );
        const sel_steer_grid =
            "> [steer, not read] second queued\n" ++
            "  [steer, not read] unread steer\n" ++
            "  [steer, sent] already sent\n" ++
            "  [queued] first queued\n" ++
            "  Enter edit · b back to queue · Alt+Up/Down move · Esc back\n" ++
            "\n" ++
            ACTIVITY_RULE_UNFOCUSED ++ "\n" ++
            " > Ask anything… (/ for commands)\n" ++
            RULE_20 ++ RULE_20 ++ RULE_20 ++ RULE_20 ++ "\n" ++
            " " ++ U1_HINT_LINE ++ "\n";
        try testing.expectEqualStrings(
            sel_steer_grid,
            try mask_activity(arena, try rig.card_rows(12, 21)),
        );

        // 'x' MUST NOT cancel a steer row; 'b' sends q_3 back to queue.
        try write_all(master, "x");
        try write_all(master, "b");
        const to_queue = try request(rig.peer, arena, .@"queue/update");
        try testing.expectEqualStrings("q_3", to_queue.params.object.get("id").?.string);
        try testing.expectEqualStrings("queue", to_queue.params.object.get("mode").?.string);
        try respond(rig.peer, to_queue.id, "{\"seq\":5,\"changed\":true}");
        try send_queue(&rig, 5, q3 ++ "," ++ q2 ++ "," ++ q1 ++ "," ++ q4);
        try rig.wait_for("> [queued] second queued");

        // 'x' removes q_3 without putting its text into the editor.
        try write_all(master, "x");
        const rm = try request(rig.peer, arena, .@"queue/cancel");
        try testing.expectEqualStrings("q_3", rm.params.object.get("id").?.string);
        try respond(rig.peer, rm.id, "{\"seq\":6}");
        try send_queue(&rig, 6, q2 ++ "," ++ q1 ++ "," ++ q4);
        try rig.wait_for("> [queued] first queued");
        try expect_prompt(&rig, "");

        // Up moves to q_4 (sent steer); sent steer has no actions and Esc returns to composer.
        try write_all(master, "\x1b[A");
        try rig.wait_for("> [steer, sent] already sent");
        try rig.wait_for("Sent to the agent · Esc back");
        try write_all(master, "b");
        try write_all(master, "x");
        try write_all(master, "\x1b");
        try rig.wait_for("Alt+Up: select a message");
        try expect_prompt(&rig, "");
        try rig.quit();
    }
    // 80x12 with 64 rows: clean rendering and ellipsis truncation.
    {
        var rig: RequestRig = undefined;
        try rig.connect_with(.{
            .cols = 80,
            .rows = 12,
            .methods = ",\"queue/list\",\"queue/cancel\",\"queue/update\"",
        });
        defer rig.deinit();
        const arena = rig.arena_state.allocator();
        try rig.answer_each(&.{
            .{
                .method = .@"session/subscribe",
                .result = try empty_snapshot_json(arena, REQUEST_SESSION, "Asks"),
            },
            .{ .method = .@"queue/list", .result = "{\"queue\":[]}" },
            .{
                .method = .@"session/read",
                .result = try empty_read_json(arena, REQUEST_SESSION, "Asks"),
            },
            .{ .method = .@"settings/read", .result = REQUEST_SETTINGS },
            .{ .method = .@"commands/list", .result = U1_COMMANDS_LIST },
        });
        try rig.wait_for("Asks");
        var json_buf: std.Io.Writer.Allocating = .init(arena);
        try json_buf.writer.writeAll(
            "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"session\":\"" ++
                REQUEST_SESSION ++ "\",\"seq\":2,\"type\":\"queue.updated\",\"data\":[",
        );
        for (0..64) |i| {
            if (i > 0) try json_buf.writer.writeByte(',');
            if (i == 63) {
                try json_buf.writer.print(
                    "{{\"id\":\"q_{d}\",\"text\":\"Long queued prompt sixty four that exceeds " ++
                        "eighty columns so it must end with an ellipsis cleanly\"," ++
                        "\"mode\":\"queue\",\"at\":\"2026-12-24T08:00:00Z\"}}",
                    .{i + 1},
                );
            } else {
                try json_buf.writer.print(
                    "{{\"id\":\"q_{d}\",\"text\":\"Row {d}\"," ++
                        "\"mode\":\"{s}\",\"at\":\"2026-12-24T08:00:00Z\"}}",
                    .{ i + 1, i + 1, if (i == 0) "steer" else "queue" },
                );
            }
        }
        try json_buf.writer.writeAll("]}}\n");
        try send(rig.peer, json_buf.written());
        try rig.wait_for("+61 more · Alt+Up: select a message");
        try write_all(rig.pty.master, "\x1b[1;3A");
        try rig.wait_for("> [queued] Long queued prompt sixty four");
        try rig.wait_for("64/64 · Enter edit");
        try write_all(rig.pty.master, "\x1b");
        try rig.wait_for("+61 more · Alt+Up: select a message");
        try rig.quit();
    }
}

test "tui queue edit: steer edit preserves mode/before, Escape restores original, conflict notice" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.connect_with(.{
        .methods = ",\"queue/list\",\"queue/cancel\",\"queue/update\"",
    });
    defer rig.deinit();
    const arena = rig.arena_state.allocator();
    try rig.answer_each(&.{
        .{
            .method = .@"session/subscribe",
            .result = try empty_snapshot_json(arena, REQUEST_SESSION, "Asks"),
        },
        .{ .method = .@"queue/list", .result = "{\"queue\":[]}" },
        .{
            .method = .@"session/read",
            .result = try empty_read_json(arena, REQUEST_SESSION, "Asks"),
        },
        .{ .method = .@"settings/read", .result = REQUEST_SETTINGS },
        .{ .method = .@"commands/list", .result = U1_COMMANDS_LIST },
    });
    try rig.wait_for("Asks");
    const master = rig.pty.master;
    try write_all(master, "start\r");
    try rig.expect_turn("start", "steer");
    try rig.wait_for("Working");

    // Two unread steers followed by a queued prompt; raw queue order is q_1, q_2, q_3.
    const q1 = "{\"id\":\"q_1\",\"text\":\"first steer\"," ++
        "\"mode\":\"steer\",\"handoff\":\"waiting\",\"at\":\"2026-12-24T08:00:00Z\"}";
    const q2 = "{\"id\":\"q_2\",\"text\":\"second steer\"," ++
        "\"mode\":\"steer\",\"handoff\":\"waiting\",\"at\":\"2026-12-24T08:00:01Z\"}";
    const q3 = "{\"id\":\"q_3\",\"text\":\"later queued\"," ++
        "\"mode\":\"queue\",\"at\":\"2026-12-24T08:00:02Z\"}";
    try send_queue(&rig, 2, q1 ++ "," ++ q2 ++ "," ++ q3);
    try rig.wait_for("[queued] later queued");

    // Type a draft in the composer before editing a queue entry.
    try write_all(master, "my draft");
    try expect_prompt(&rig, "my draft");

    // (a) Select q_2 (Alt+Up -> q_3, Up -> q_2), press Enter to edit, modify, press Enter to save.
    try write_all(master, "\x1b[1;3A");
    try rig.wait_for("> [queued] later queued");
    try write_all(master, "\x1b[A");
    try rig.wait_for("> [steer, not read] second steer");
    try write_all(master, "\r");
    const cancel1 = try request(rig.peer, arena, .@"queue/cancel");
    try testing.expectEqualStrings("q_2", cancel1.params.object.get("id").?.string);
    try respond(rig.peer, cancel1.id, "{\"seq\":3}");
    try send_queue(&rig, 3, q1 ++ "," ++ q3);
    try expect_prompt(&rig, "second steer");
    try rig.wait_for("Editing steer · Enter save · Esc cancel");

    // A second Alt+Up while an edit is open is refused without losing the active edit or draft.
    try write_all(master, "\x1b[1;3A");
    try rig.wait_for("Finish or cancel the current edit first");
    try expect_prompt(&rig, "second steer");

    try write_all(master, " edited\r");
    const saved = try request(rig.peer, arena, .@"turn/start");
    const saved_input = saved.params.object.get("input").?.object;
    try testing.expectEqualStrings("second steer edited", saved_input.get("text").?.string);
    try testing.expectEqualStrings("steer", saved.params.object.get("mode").?.string);
    try testing.expectEqualStrings("q_3", saved.params.object.get("before").?.string);
    try respond(rig.peer, saved.id, "{\"item\":\"u_2\",\"queued\":true,\"seq\":4}");
    const q2_ed = "{\"id\":\"q_2b\",\"text\":\"second steer edited\"," ++
        "\"mode\":\"steer\",\"handoff\":\"waiting\",\"at\":\"2026-12-24T08:00:03Z\"}";
    try send_queue(&rig, 4, q1 ++ "," ++ q2_ed ++ "," ++ q3);
    try expect_prompt(&rig, "my draft");

    // (b) Select q_2b, press Enter to edit, modify text, press Escape -> re-sends original text
    // with old mode=steer and before=q_3, and restores prior draft.
    try write_all(master, "\x1b[1;3A");
    try rig.wait_for("> [queued] later queued");
    try write_all(master, "\x1b[A");
    try rig.wait_for("> [steer, not read] second steer edited");
    try write_all(master, "\r");
    const cancel2 = try request(rig.peer, arena, .@"queue/cancel");
    try testing.expectEqualStrings("q_2b", cancel2.params.object.get("id").?.string);
    try respond(rig.peer, cancel2.id, "{\"seq\":5}");
    try send_queue(&rig, 5, q1 ++ "," ++ q3);
    try expect_prompt(&rig, "second steer edited");

    try write_all(master, " discard me\x1b");
    const restored = try request(rig.peer, arena, .@"turn/start");
    const restored_input = restored.params.object.get("input").?.object;
    try testing.expectEqualStrings("second steer edited", restored_input.get("text").?.string);
    try testing.expectEqualStrings("steer", restored.params.object.get("mode").?.string);
    try testing.expectEqualStrings("q_3", restored.params.object.get("before").?.string);
    try respond(rig.peer, restored.id, "{\"item\":\"u_3\",\"queued\":true,\"seq\":6}");
    try send_queue(&rig, 6, q1 ++ "," ++ q2_ed ++ "," ++ q3);
    try expect_prompt(&rig, "my draft");

    // (c) Conflict on queue/cancel restores composer and shows the conflict notice.
    try write_all(master, "\x1b[1;3A");
    try rig.wait_for("> [queued] later queued");
    try write_all(master, "\x1b[A");
    try rig.wait_for("> [steer, not read] second steer edited");
    try write_all(master, "\r");
    const cancel3 = try request(rig.peer, arena, .@"queue/cancel");
    try respond_error(rig.peer, cancel3.id, "conflict", "already read");
    try rig.wait_for("The agent already read this message");
    try expect_prompt(&rig, "my draft");

    // (d) Editing the last entry shows the queued edit hint; Ctrl+C discards the edit
    // cleanly (clears queue_edit and restores prior draft without re-sending).
    try write_all(master, "\x1b[1;3A");
    try rig.wait_for("> [queued] later queued");
    try write_all(master, "\r");
    const cancel4 = try request(rig.peer, arena, .@"queue/cancel");
    try testing.expectEqualStrings("q_3", cancel4.params.object.get("id").?.string);
    try respond(rig.peer, cancel4.id, "{\"seq\":7}");
    try send_queue(&rig, 7, q1 ++ "," ++ q2_ed);
    try expect_prompt(&rig, "later queued");
    try rig.wait_for("Editing queued · Enter save · Esc cancel");

    try write_all(master, " temp\x03");
    try expect_prompt(&rig, "my draft");
    try rig.wait_gone("Editing queued");

    // Re-add q_3 as the last entry; editing and saving it omits `before`.
    try send_queue(&rig, 8, q1 ++ "," ++ q2_ed ++ "," ++ q3);
    try rig.wait_for("[queued] later queued");
    try write_all(master, "\x1b[1;3A");
    try rig.wait_for("> [queued] later queued");
    try write_all(master, "\r");
    const cancel5 = try request(rig.peer, arena, .@"queue/cancel");
    try testing.expectEqualStrings("q_3", cancel5.params.object.get("id").?.string);
    try respond(rig.peer, cancel5.id, "{\"seq\":9}");
    try send_queue(&rig, 9, q1 ++ "," ++ q2_ed);
    try expect_prompt(&rig, "later queued");

    try write_all(master, " v2\r");
    const last_saved = try request(rig.peer, arena, .@"turn/start");
    const last_input = last_saved.params.object.get("input").?.object;
    try testing.expectEqualStrings("later queued v2", last_input.get("text").?.string);
    try testing.expectEqualStrings("queue", last_saved.params.object.get("mode").?.string);
    try testing.expect(last_saved.params.object.get("before") == null);
    try respond(rig.peer, last_saved.id, "{\"item\":\"u_4\",\"queued\":true,\"seq\":10}");
    try send_queue(&rig, 10, q1 ++ "," ++ q2_ed ++ "," ++ q3);
    try expect_prompt(&rig, "my draft");

    // (e) Submitting a non-turn slash command during an edit resolves edit state (does not leak).
    try write_all(master, "\x1b[1;3A");
    try rig.wait_for("> [queued] later queued");
    try write_all(master, "\r");
    const cancel6 = try request(rig.peer, arena, .@"queue/cancel");
    try testing.expectEqualStrings("q_3", cancel6.params.object.get("id").?.string);
    try respond(rig.peer, cancel6.id, "{\"seq\":11}");
    try send_queue(&rig, 11, q1 ++ "," ++ q2_ed);
    try expect_prompt(&rig, "later queued");

    try write_all(master, "\x15/not-a-cmd\r");
    try rig.wait_for("Unknown command: /not-a-cmd");
    try expect_prompt(&rig, "my draft");
    try rig.wait_gone("Editing queued");

    // (f) Rejected `before` (older runner invalid_params) retries once without `before`
    // on both save (Enter) and cancel (Escape).
    try send_queue(&rig, 12, q1 ++ "," ++ q2_ed ++ "," ++ q3);
    try rig.wait_for("[queued] later queued");
    try write_all(master, "\x1b[1;3A");
    try rig.wait_for("> [queued] later queued");
    try write_all(master, "\x1b[A");
    try rig.wait_for("> [steer, not read] second steer edited");
    try write_all(master, "\r");
    const cancel7 = try request(rig.peer, arena, .@"queue/cancel");
    try testing.expectEqualStrings("q_2b", cancel7.params.object.get("id").?.string);
    try respond(rig.peer, cancel7.id, "{\"seq\":13}");
    try send_queue(&rig, 13, q1 ++ "," ++ q3);
    try expect_prompt(&rig, "second steer edited");

    try write_all(master, " fallback\r");
    const save_before = try request(rig.peer, arena, .@"turn/start");
    try testing.expectEqualStrings("q_3", save_before.params.object.get("before").?.string);
    try respond_error(rig.peer, save_before.id, "invalid_params", "send it without `before`");
    const save_retry = try request(rig.peer, arena, .@"turn/start");
    try testing.expectEqualStrings(
        "second steer edited fallback",
        save_retry.params.object.get("input").?.object.get("text").?.string,
    );
    try testing.expectEqualStrings("steer", save_retry.params.object.get("mode").?.string);
    try testing.expect(save_retry.params.object.get("before") == null);
    try respond(rig.peer, save_retry.id, "{\"item\":\"u_5\",\"queued\":true,\"seq\":14}");
    try send_queue(&rig, 14, q1 ++ "," ++ q2_ed ++ "," ++ q3);
    try expect_prompt(&rig, "my draft");
    try rig.wait_gone("Editing steer");

    // Same fallback on Escape.
    try write_all(master, "\x1b[1;3A");
    try rig.wait_for("> [queued] later queued");
    try write_all(master, "\x1b[A");
    try rig.wait_for("> [steer, not read] second steer edited");
    try write_all(master, "\r");
    const cancel8 = try request(rig.peer, arena, .@"queue/cancel");
    try testing.expectEqualStrings("q_2b", cancel8.params.object.get("id").?.string);
    try respond(rig.peer, cancel8.id, "{\"seq\":15}");
    try send_queue(&rig, 15, q1 ++ "," ++ q3);
    try expect_prompt(&rig, "second steer edited");

    try write_all(master, " discard\x1b");
    const esc_before = try request(rig.peer, arena, .@"turn/start");
    try testing.expectEqualStrings("q_3", esc_before.params.object.get("before").?.string);
    try respond_error(rig.peer, esc_before.id, "invalid_params", "send it without `before`");
    const esc_retry = try request(rig.peer, arena, .@"turn/start");
    try testing.expectEqualStrings(
        "second steer edited",
        esc_retry.params.object.get("input").?.object.get("text").?.string,
    );
    try testing.expectEqualStrings("steer", esc_retry.params.object.get("mode").?.string);
    try testing.expect(esc_retry.params.object.get("before") == null);
    try respond(rig.peer, esc_retry.id, "{\"item\":\"u_6\",\"queued\":true,\"seq\":16}");
    try send_queue(&rig, 16, q1 ++ "," ++ q2_ed ++ "," ++ q3);
    try expect_prompt(&rig, "my draft");
    try rig.wait_gone("Editing steer");

    try write_all(master, "\x15");
    try expect_prompt(&rig, "");
    try rig.quit();
}

/// Rows 18 to 21 with a large paste in the prompt: one token on one row.
const PASTE_GRID =
    RULE_20 ++ RULE_20 ++ RULE_20 ++ RULE_20 ++ "\n" ++
    " > [Pasted 40 lines] tail\n" ++
    RULE_20 ++ RULE_20 ++ RULE_20 ++ RULE_20 ++ "\n" ++
    " " ++ U1_HINT_LINE ++ "\n";
test "tui paste: 80x24 a large paste is one token; Backspace erases it, Enter sends it all" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.start();
    defer rig.deinit();
    const arena = rig.arena_state.allocator();
    const master = rig.pty.master;
    var body: std.Io.Writer.Allocating = .init(arena);
    for (1..41) |line| {
        if (line > 1) try body.writer.writeByte('\n');
        try body.writer.print("line {d} of the paste", .{line});
    }
    const pasted = body.written();
    try write_all(master, "\x1b[200~");
    try write_all(master, pasted);
    try write_all(master, "\x1b[201~");
    try expect_prompt(&rig, "[Pasted 40 lines]");
    // Backspace erases the whole token; undo brings it back with its text.
    try write_all(master, "\x7f");
    try expect_prompt(&rig, "");
    try write_all(master, "\x1f");
    try expect_prompt(&rig, "[Pasted 40 lines]");
    try write_all(master, " tail");
    try expect_prompt(&rig, "[Pasted 40 lines] tail");
    try testing.expectEqualStrings(PASTE_GRID, try rig.card_rows(18, 21));
    try write_all(master, "\r");
    try rig.expect_turn(try std.mem.concat(arena, u8, &.{ pasted, " tail" }), "steer");
    try expect_prompt(&rig, "");
    // Without bracketed paste, a line break inside one burst of keys does not send.
    try write_all(master, "one\rtwo");
    try settle(&rig, 100);
    try write_all(master, "\r");
    try rig.expect_turn("one\ntwo", "queue");
    try expect_prompt(&rig, "");
    try rig.quit();
}
/// The busy rule with its spinner frame and elapsed time masked: they change with the clock.
const ACTIVITY_RULE = "── * Working Ns · Esc to interrupt · Enter queues · Alt+Enter steers";
const ACTIVITY_RULE_UNFOCUSED = "── * Working Ns · Esc to interrupt";
const ACTIVITY_RULE_EDIT_QUEUE =
    "── * Working Ns · Editing queued · Enter save · Esc cancel";

fn mask_activity(arena: std.mem.Allocator, rows: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var lines = std.mem.splitScalar(u8, rows, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try out.writer.writeByte('\n');
        first = false;
        const working = std.mem.find(u8, line, " Working ") != null;
        const keys = " · Esc to interrupt · Enter queues · Alt+Enter steers ─";
        const unfocused_keys = " · Esc to interrupt ─";
        const edit_queue_keys = " · Editing queued · Enter save · Esc cancel ─";
        if (working and std.mem.startsWith(u8, line, "── ")) {
            if (std.mem.find(u8, line, keys) != null) {
                try out.writer.writeAll(ACTIVITY_RULE);
            } else if (std.mem.find(u8, line, unfocused_keys) != null) {
                try out.writer.writeAll(ACTIVITY_RULE_UNFOCUSED);
            } else if (std.mem.find(u8, line, edit_queue_keys) != null) {
                try out.writer.writeAll(ACTIVITY_RULE_EDIT_QUEUE);
            } else {
                try out.writer.writeAll(line);
            }
        } else {
            try out.writer.writeAll(line);
        }
    }
    return out.written();
}

/// The row of the busy rule over the framed editor.
const ACTIVITY_ROW = 18;
test "tui composer hint: 80 and 40 columns name both send keys while a turn runs" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    for ([_]u16{ 80, 40 }, [_][]const u8{
        " Working 0s · Esc to interrupt · Enter queues · Alt+Enter steers ─",
        " Enter queue · Alt+Enter steer ─",
    }) |cols, hint| {
        var rig: RequestRig = undefined;
        try rig.start_with(.{ .cols = cols });
        defer rig.deinit();
        const idle = try rig.card_rows(ACTIVITY_ROW, ACTIVITY_ROW);
        try testing.expect(std.mem.find(u8, idle, "Enter") == null);
        try write_all(rig.pty.master, "start\r");
        try rig.expect_turn("start", "steer");
        try rig.wait_for(hint);
        try rig.quit();
    }
}

test "tui spinner: 80x24 the busy rule animates, counts seconds, stops at turn.completed" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.start();
    defer rig.deinit();
    try write_all(rig.pty.master, "start\r");
    try rig.expect_turn("start", "steer");
    try rig.wait_for("Esc to interrupt");
    const first = try rig.card_rows(ACTIVITY_ROW, ACTIVITY_ROW);
    try testing.expect(std.mem.startsWith(u8, first, "── "));
    const keys = " · Esc to interrupt · Enter queues · Alt+Enter steers ─";
    try testing.expect(std.mem.find(u8, first, " Working 0s" ++ keys) != null);
    // No key and no event comes: only the tick of the turn draws the next frame.
    try rig.wait_gone(first[0 .. first.len - 1]);
    try rig.wait_for(" Working 1s" ++ keys);
    rig.seq += 1;
    var buffer: [256]u8 = undefined;
    try send(rig.peer, try std.mem.print(
        &buffer,
        "{{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{{\"session\":\"" ++
            REQUEST_SESSION ++ "\",\"seq\":{d},\"type\":\"turn.completed\"," ++
            "\"data\":{{\"status\":\"completed\"}}}}}}\n",
        .{rig.seq},
    ));
    // A completed turn reads the session totals again.
    try exchange(rig.peer, rig.arena_state.allocator(), .@"session/stats", STATS);
    try rig.wait_gone("Esc to interrupt");
    const idle = RULE_20 ++ RULE_20 ++ RULE_20 ++ RULE_20 ++ "\n";
    try testing.expectEqualStrings(idle, try rig.card_rows(ACTIVITY_ROW, ACTIVITY_ROW));
    try rig.quit();
}

/// The first popup row of `/na`, chosen. The fuzzy match also lists `/thinking-display`, the
/// longest name shown, and it sets the width of the name column.
const SLASH_NAME_GRID = "> /name              Rename the session: /name <title>\n";
/// The popup row of `/relo`: the server command only; the TUI has no `/reload`.
const SLASH_RELOAD_GRID = "> /reload_settings  read settings and skills again\n";
const SLASH_SESSION_NOTICE = "Session s_req · 0 turns · 85000 context tokens · $0.13";
const SLASH_REPLY = "The build is green.";
const SLASH_REPLY_EVENT =
    "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"session\":\"" ++
    REQUEST_SESSION ++ "\",\"seq\":3,\"type\":\"item.completed\",\"data\":{" ++
    "\"id\":\"a1\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
    "\"data\":{\"text\":\"" ++ SLASH_REPLY ++ "\"}}}}\n";

/// The row that shows `needle`, with trailing spaces cut. `needle` has no space: a blank
/// cell may hold no codepoint.
fn row_of(rig: *RequestRig, needle: []const u8) ![]const u8 {
    const at = vt_find_ascii(&rig.screen.terminal, needle) orelse return error.RowNotSeen;
    return rig.card_rows(at.y, at.y);
}

test "tui slash: 80x24 popup filter, Tab, /name, /session, /copy OSC 52, /skill" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.start();
    defer rig.deinit();
    const arena = rig.arena_state.allocator();
    const master = rig.pty.master;

    // The popup lists the built-ins the host serves: 17 of 23, with 5 server commands and
    // 1 skill. No `/fork`, `/clone`, `/compact`, `/export`, `/undo`, `/login` or `/logout`.
    try write_all(master, "/");
    try rig.wait_for("1-8 of 23");
    try write_all(master, "na");
    try expect_prompt(&rig, "/na");
    try rig.wait_gone("/help");
    try testing.expectEqualStrings(SLASH_NAME_GRID, try row_of(&rig, "Rename"));
    // Tab completes a command that takes an argument with a space after it.
    try write_all(master, "\t");
    try rig.wait_gone("Rename the session");
    try expect_prompt(&rig, "/name");
    try write_all(master, "Renamed\r");
    const update = try request(rig.peer, arena, .@"session/update");
    try testing.expectEqualStrings(REQUEST_SESSION, update.params.object.get("session").?.string);
    try testing.expectEqualStrings("Renamed", update.params.object.get("title").?.string);
    try respond(rig.peer, update.id, "{\"session\":{\"id\":\"" ++ REQUEST_SESSION ++
        "\",\"title\":\"Renamed\",\"status\":\"idle\",\"last_seq\":2},\"seq\":2}");
    try rig.wait_for("Session title: Renamed");
    try expect_prompt(&rig, "");

    // /session shows the id and the totals of `session/stats` as a notice.
    try write_all(master, "/session\r");
    try exchange(rig.peer, arena, .@"session/stats", STATS);
    try rig.wait_for(SLASH_SESSION_NOTICE);
    try testing.expectEqualStrings("  " ++ SLASH_SESSION_NOTICE ++ "\n", try row_of(&rig, "s_req"));
    // /copy puts the last reply on the clipboard with OSC 52.
    try send(rig.peer, SLASH_REPLY_EVENT);
    try rig.wait_for(SLASH_REPLY);
    try write_all(master, "/copy\r");
    try rig.wait_for("Copied the last reply");
    var encoded: [std.base64.standard.Encoder.calcSize(SLASH_REPLY.len)]u8 = undefined;
    const osc = try std.mem.concat(arena, u8, &.{
        "\x1b]52;c;",
        std.base64.standard.Encoder.encode(&encoded, SLASH_REPLY),
        "\x1b\\",
    });
    try testing.expectEqualStrings(osc, rig.screen.clipboard());

    // No `/reload` built-in: the host has no method for it, so only its own command shows.
    try write_all(master, "/relo");
    try expect_prompt(&rig, "/relo");
    try rig.wait_gone("/help");
    try testing.expectEqualStrings(SLASH_RELOAD_GRID, try row_of(&rig, "skills"));
    try write_all(master, "\x15");
    try rig.wait_gone("read settings and skills again");

    // /skill:<name> turns the skill on with `skills/set`.
    try write_all(master, "/zig");
    try rig.wait_for("/skill:zig-lang");
    try write_all(master, "\r");
    const skill = try request(rig.peer, arena, .@"skills/set");
    try testing.expectEqualStrings("zig-lang", skill.params.object.get("name").?.string);
    try testing.expect(skill.params.object.get("on").?.bool);
    try respond(rig.peer, skill.id, "{\"seq\":4}");
    try rig.wait_for("Skill zig-lang: on");
    try rig.quit();
}

/// The popup rows of `/mode a`: the modes that start with `a`.
const SLASH_MODE_GRID =
    "> /mode ask\n" ++
    "  /mode auto\n";

test "tui slash: 80x24 /mode a lists ask and auto; Tab, Enter write the mode" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.start();
    defer rig.deinit();
    const arena = rig.arena_state.allocator();
    const master = rig.pty.master;
    try write_all(master, "/mode a");
    try expect_prompt(&rig, "/mode a");
    try rig.wait_for("/mode auto");
    const first = vt_find_ascii(&rig.screen.terminal, "ask") orelse return error.RowNotSeen;
    try testing.expectEqualStrings(SLASH_MODE_GRID, try rig.card_rows(first.y, first.y + 1));
    try testing.expect(vt_find_ascii(&rig.screen.terminal, "read-only") == null);
    try write_all(master, "\t");
    try expect_prompt(&rig, "/mode ask");
    try rig.wait_gone("/mode auto");
    try write_all(master, "\r");
    const write = try request(rig.peer, arena, .@"settings/write");
    try testing.expectEqualStrings("mode", write.params.object.get("key").?.string);
    try testing.expectEqualStrings("ask", write.params.object.get("value").?.string);
    try respond(rig.peer, write.id, "{\"rev\":1,\"seq\":2}");
    try expect_prompt(&rig, "");
    try rig.quit();
}

const MENTION_METHODS =
    ",\"command/exec\",\"command/interrupt\",\"x-ymir/files/find\",\"x-ymir/symbols/find\"";
const MENTION_FILES =
    "{\"paths\":[\"ui/tui/main.zig\",\"ui/print_main.zig\"],\"backend\":\"builtin\"}";
const MENTION_SYMBOLS =
    "{\"symbols\":[{\"path\":\"ui/tui/main.zig\",\"name\":\"app_loop\",\"kind\":\"function\"," ++
    "\"line\":438}],\"state\":\"ready\"}";
/// The popup rows of `@main`: the paths of `x-ymir/files/find`, in its order.
const MENTION_FILES_GRID =
    "> ui/tui/main.zig\n" ++
    "  ui/print_main.zig\n";
const MENTION_SYMBOL_GRID = "> ui/tui/main.zig:app_loop\n";
const MENTION_FORBIDDEN = "only the local owner runs commands";

fn mention_event(
    comptime seq: []const u8,
    comptime kind: []const u8,
    comptime data: []const u8,
) []const u8 {
    return "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"session\":\"" ++
        REQUEST_SESSION ++ "\",\"seq\":" ++ seq ++ ",\"type\":\"" ++ kind ++ "\",\"data\":" ++
        data ++ "}}\n";
}

/// Answers the find calls of `method` until the one for `query` comes; returns its params.
fn answer_find(
    rig: *RequestRig,
    method: wire.Method,
    query: []const u8,
    result: []const u8,
) !std.json.ObjectMap {
    const arena = rig.arena_state.allocator();
    for (0..16) |_| {
        const call = try request(rig.peer, arena, method);
        try respond(rig.peer, call.id, result);
        const params = call.params.object;
        const asked = params.get("query") orelse continue;
        if (std.mem.eql(u8, asked.string, query)) return params;
    }
    return error.FindNotSeen;
}

test "tui mention_shell: 80x24 @ picker, @path:sym, !cmd, Esc interrupt, !cmd forbidden" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.start_with(.{ .methods = MENTION_METHODS });
    defer rig.deinit();
    const arena = rig.arena_state.allocator();
    const master = rig.pty.master;

    // `@main` lists the paths of `x-ymir/files/find`; Enter puts the chosen one in the prompt.
    try write_all(master, "@main");
    const files = try answer_find(&rig, .@"x-ymir/files/find", "main", MENTION_FILES);
    try testing.expectEqualStrings(REQUEST_SESSION, files.get("session").?.string);
    try rig.wait_for("print_main.zig");
    const first = vt_find_ascii(&rig.screen.terminal, "ui/tui/main.zig") orelse
        return error.RowNotSeen;
    try testing.expectEqualStrings(MENTION_FILES_GRID, try rig.card_rows(first.y, first.y + 1));
    try write_all(master, "\r");
    try expect_prompt(&rig, "@ui/tui/main.zig");
    try rig.wait_gone("print_main.zig");

    // `@path:sym` asks `x-ymir/symbols/find` in that path; Tab puts the symbol in the prompt.
    try write_all(master, "\x15@ui/tui/main.zig:app_lo");
    const symbols = try answer_find(&rig, .@"x-ymir/symbols/find", "app_lo", MENTION_SYMBOLS);
    try testing.expectEqualStrings("ui/tui/main.zig", symbols.get("path").?.string);
    try rig.wait_for("main.zig:app_loop");
    try testing.expectEqualStrings(MENTION_SYMBOL_GRID, try row_of(&rig, "main.zig:app_loop"));
    try write_all(master, "\t");
    try expect_prompt(&rig, "@ui/tui/main.zig:app_loop");
    try write_all(master, "\x15");
    try expect_prompt(&rig, "");

    // `!echo hi` runs through `command/exec` with its output in the context; it streams into a
    // command card, and Esc sends `command/interrupt` for its item.
    try write_all(master, "!echo hi\r");
    const exec = try request(rig.peer, arena, .@"command/exec");
    try testing.expectEqualStrings("echo hi", exec.params.object.get("command").?.string);
    try testing.expectEqual(false, exec.params.object.get("exclude").?.bool);
    try respond(rig.peer, exec.id, "{\"item\":\"c1\",\"seq\":3}");
    try expect_prompt(&rig, "");
    try send(rig.peer, mention_event("3", "item.started", "{\"id\":\"c1\",\"kind\":\"command\"," ++
        "\"status\":\"running\",\"data\":{\"command\":\"echo hi\"}}"));
    try send(rig.peer, mention_event("4", "item.delta", "{\"item\":\"c1\",\"field\":\"output\"," ++
        "\"offset\":0,\"text\":\"hi from the shell\"}"));
    try rig.wait_for("hi from the shell");
    try testing.expect(vt_find_ascii(&rig.screen.terminal, "echo hi") != null);
    try write_all(master, "\x1b");
    const stop = try request(rig.peer, arena, .@"command/interrupt");
    try testing.expectEqualStrings("c1", stop.params.object.get("item").?.string);
    try respond(rig.peer, stop.id, "{\"seq\":5}");
    try send(rig.peer, mention_event("5", "item.completed", "{\"id\":\"c1\"," ++
        "\"kind\":\"command\"," ++
        "\"status\":\"failed\",\"data\":{\"command\":\"echo hi\"," ++
        "\"output\":\"hi from the shell\",\"exit\":130}}"));
    try rig.wait_for("exit 130");

    // A forbidden `!ls` reply shows as a notice and keeps the refused command in the prompt.
    try write_all(master, "!ls\r");
    const refused = try request(rig.peer, arena, .@"command/exec");
    try testing.expectEqualStrings("ls", refused.params.object.get("command").?.string);
    try testing.expectEqual(false, refused.params.object.get("exclude").?.bool);
    try respond_error(rig.peer, refused.id, "forbidden", MENTION_FORBIDDEN);
    try rig.wait_for(MENTION_FORBIDDEN);
    // The refused command stays in the prompt.
    try expect_prompt(&rig, "!ls");
    try write_all(master, "\x15");
    try expect_prompt(&rig, "");
    try rig.quit();
}

/// Waits until the program wrote `needle` in its title, notice and progress sequences.
fn wait_signal(rig: *RequestRig, needle: []const u8) !void {
    for (0..POLLS_MAX) |_| {
        rig.screen.pump(rig.pty.master, &rig.stream);
        if (std.mem.find(u8, rig.screen.signals(), needle) != null) return;
        if (rig.tui.poll_end()) return error.TuiEnded;
        var pfd = [1]c.pollfd{.{ .fd = rig.pty.master, .events = c.POLL.IN, .revents = 0 }};
        _ = c.poll(&pfd, 1, POLL_MS);
    }
    std.debug.print("signal not seen: {f}\n", .{std.zig.fmtString(needle)});
    std.debug.print("seen: {f}\n", .{std.zig.fmtString(rig.screen.signals())});
    return error.SignalNotSeen;
}

/// Sends a `turn.completed` event with `status`, then answers the stats call it makes.
fn complete_turn(rig: *RequestRig, status: []const u8) !void {
    rig.seq += 1;
    var buffer: [256]u8 = undefined;
    try send(rig.peer, try std.mem.print(
        &buffer,
        "{{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{{\"session\":\"" ++
            REQUEST_SESSION ++ "\",\"seq\":{d},\"type\":\"turn.completed\"," ++
            "\"data\":{{\"status\":\"{s}\"}}}}}}\n",
        .{ rig.seq, status },
    ));
    try exchange(rig.peer, rig.arena_state.allocator(), .@"session/stats", STATS);
}

const PROGRESS_ON = "\x1b]9;4;3\x1b\\";
const PROGRESS_OFF = "\x1b]9;4;0\x1b\\";

test "tui notify: title, progress, BEL and OSC 9 while unfocused, none while focused" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.start();
    defer rig.deinit();
    const arena = rig.arena_state.allocator();
    const master = rig.pty.master;

    // The window title names the program, the project folder and the session.
    const folder = std.fs.path.basename(rig.h.project_path());
    const title = try std.mem.concat(arena, u8, &.{ "\x1b]0;ymir · ", folder, " · Asks\x1b\\" });
    try wait_signal(&rig, title);

    // Focus out: the key after it shows that the program read it.
    try write_all(master, "\x1b[Ox");
    try expect_prompt(&rig, "x");
    try write_all(master, "\x15");
    try expect_prompt(&rig, "");
    rig.screen.signals_len = 0;
    try write_all(master, "start\r");
    try rig.expect_turn("start", "steer");
    try wait_signal(&rig, PROGRESS_ON);
    try complete_turn(&rig, "completed");
    try wait_signal(&rig, PROGRESS_OFF);
    try testing.expectEqualStrings(
        PROGRESS_ON ++ "\x07\x1b]9;ymir · Asks: turn done\x1b\\" ++ PROGRESS_OFF,
        rig.screen.signals(),
    );

    // An approval that opens while unfocused rings too.
    rig.screen.signals_len = 0;
    try rig.ask("request/approval", "r1", REQUEST_APPROVAL_FIELDS);
    try rig.wait_for("Run zig build");
    try wait_signal(&rig, "\x1b\\");
    try testing.expectEqualStrings(
        "\x07\x1b]9;ymir · Asks: waits for an answer\x1b\\",
        rig.screen.signals(),
    );
    try write_all(master, "n");
    try rig.expect_respond("r1", .{ .decision = "deny" });
    try rig.wait_gone("Run zig build");

    // Focus in: a failed turn clears the progress and sends no notice.
    try write_all(master, "\x1b[Ix");
    try expect_prompt(&rig, "x");
    try write_all(master, "\x15");
    try expect_prompt(&rig, "");
    rig.screen.signals_len = 0;
    try write_all(master, "again\r");
    try rig.expect_turn("again", "steer");
    try wait_signal(&rig, PROGRESS_ON);
    try complete_turn(&rig, "failed");
    try wait_signal(&rig, PROGRESS_OFF);
    try testing.expectEqualStrings(PROGRESS_ON ++ PROGRESS_OFF, rig.screen.signals());
    try rig.quit();
}

test "tui cli: 80x24 --model and --thinking open TUI with applied settings in footer" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.connect_with(.{
        .args = &.{ "--model", "sonnet", "--thinking", "high" },
        .methods = ",\"model/list\",\"settings/write\"",
    });
    defer rig.deinit();
    const arena = rig.arena_state.allocator();

    // TUI resolves fuzzy --model via model/list and writes model and thinking via settings/write.
    try exchange(
        rig.peer,
        arena,
        .@"model/list",
        "{\"models\":[" ++
            "{\"provider\":\"anthropic\",\"id\":\"claude-sonnet-4-6\"," ++
            "\"name\":\"Sonnet 4.6\",\"context_window\":200000}," ++
            "{\"provider\":\"openai\",\"id\":\"gpt-5\"," ++
            "\"name\":\"GPT-5\",\"context_window\":128000}]}",
    );

    var wrote_model = false;
    var wrote_thinking = false;
    for (0..2) |_| {
        const call = try request(rig.peer, arena, .@"settings/write");
        const key = call.params.object.get("key").?.string;
        const val = call.params.object.get("value").?.string;
        if (std.mem.eql(u8, key, "model")) {
            try testing.expectEqualStrings("anthropic/claude-sonnet-4-6", val);
            wrote_model = true;
        } else if (std.mem.eql(u8, key, "thinking")) {
            try testing.expectEqualStrings("high", val);
            wrote_thinking = true;
        }
        try respond(rig.peer, call.id, "{\"rev\":1,\"seq\":1}");
    }
    try testing.expect(wrote_model and wrote_thinking);

    const applied_settings =
        "{\"settings\":[" ++
        "{\"key\":\"model\",\"value\":\"anthropic/claude-sonnet-4-6\"}," ++
        "{\"key\":\"thinking\",\"value\":\"high\"}," ++
        "{\"key\":\"mode\",\"value\":\"ask\"}," ++
        "{\"key\":\"tools_mode\",\"value\":\"codemode\"}," ++
        "{\"key\":\"theme\",\"value\":\"targino\"}]}";
    try exchange(
        rig.peer,
        arena,
        .@"session/subscribe",
        try empty_snapshot_json(arena, REQUEST_SESSION, "CliStart"),
    );
    try exchange(
        rig.peer,
        arena,
        .@"session/read",
        try empty_read_json(arena, REQUEST_SESSION, "CliStart"),
    );
    try exchange(rig.peer, arena, .@"settings/read", applied_settings);
    try exchange(rig.peer, arena, .@"commands/list", U1_COMMANDS_LIST);

    // 80x24 footer shows the resolved provider, model, and thinking level.
    try rig.wait_for("high");
    const grid = try rig.screen.terminal.plainString(testing.allocator);
    defer testing.allocator.free(grid);
    try testing.expect(std.mem.find(u8, grid, "(anthropic)") != null);
    try testing.expect(std.mem.find(u8, grid, "claude-sonnet-4-6") != null or
        std.mem.find(u8, grid, "Sonnet 4.6") != null);
    try testing.expect(std.mem.find(u8, grid, "high") != null);
    try rig.quit();
}

test "tui autocomplete: the send keys apply the completion and keep their mode" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.start_with(.{ .methods = MENTION_METHODS });
    defer rig.deinit();
    const master = rig.pty.master;

    // Start a turn: while it runs, Alt+Enter steers and Enter queues.
    try write_all(master, "working\r");
    try rig.expect_turn("working", "steer");

    // Type an @ mention while busy, wait for the completion popup, then press Alt+Enter:
    // the highlighted completion applies first before the prompt goes as a steer.
    try write_all(master, "check @main");
    _ = try answer_find(&rig, .@"x-ymir/files/find", "main", MENTION_FILES);
    try rig.wait_for("ui/tui/main.zig");
    try write_all(master, "\x1b\r");
    try rig.expect_turn("check @ui/tui/main.zig ", "steer");
    try expect_prompt(&rig, "");
    // Enter on a command of the popup queues it, like a typed prompt.
    try write_all(master, "/extra-o");
    try rig.wait_for("first extra server command");
    try write_all(master, "\r");
    try rig.expect_turn("/extra-one", "queue");
    try expect_prompt(&rig, "");

    // Shift+Backspace and Shift+Delete work in the prompt editor (Kitty CSI-u and modifyOtherKeys).
    try write_all(master, "abcd\x1b[127;2u\x1b[D\x1b[3;2u");
    try expect_prompt(&rig, "ab");
    try write_all(master, "\x1b[27;2;127~");
    try expect_prompt(&rig, "a");
    try write_all(master, "\x15");
    try expect_prompt(&rig, "");
    try rig.quit();
}

test "tui access: /access completion, popup toggles across scopes, and policy rule writes" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.start();
    defer rig.deinit();
    const arena = rig.arena_state.allocator();
    const master = rig.pty.master;

    // 1. `/access` alone opens the unified SettingsOverlay on the Policy tab (default-OFF).
    try write_all(master, "/access\r");
    const r_pop = try request(rig.peer, arena, .@"settings/read");
    try respond(rig.peer, r_pop.id, "{\"settings\":[]}");
    try rig.wait_for("[3 Policy]");
    try rig.wait_for("Policy OFF");

    // Jump to Sandbox tab (`4`), switch scope (`s`: Session -> Global), move to Sandbox level
    // (row 2: 0=Scope, 1=OS Sandbox, 2=Sandbox level), Enter steps inherit -> off.
    try write_all(master, "4s\x1b[B\x1b[B\r");
    const w_lvl = try request(rig.peer, arena, .@"settings/write");
    try testing.expectEqualStrings("sandbox_level", w_lvl.params.object.get("key").?.string);
    try testing.expectEqualStrings("global", w_lvl.params.object.get("scope").?.string);
    try testing.expectEqualStrings("off", w_lvl.params.object.get("value").?.string);
    try respond(rig.peer, w_lvl.id, "{\"rev\":1,\"seq\":2}");
    try rig.wait_for("sandbox_level: off (Global)");

    // Move to Sandbox net (row 3), Enter steps inherit -> off.
    try write_all(master, "\x1b[B\r");
    const w_net = try request(rig.peer, arena, .@"settings/write");
    try testing.expectEqualStrings("sandbox_net", w_net.params.object.get("key").?.string);
    try testing.expectEqualStrings("global", w_net.params.object.get("scope").?.string);
    try testing.expectEqualStrings("off", w_net.params.object.get("value").?.string);
    try respond(rig.peer, w_net.id, "{\"rev\":2,\"seq\":3}");
    try rig.wait_for("sandbox_net: off (Global)");
    // Close overlay with Esc.
    try write_all(master, "\x1b");
    try rig.wait_gone("[4 Sandbox]");
    // 2. `/access` quick subcommand writes policy_enabled=on on session scope.
    try write_all(master, "/access policy on\r");
    const w_pol = try request(rig.peer, arena, .@"settings/write");
    try testing.expectEqualStrings("policy_enabled", w_pol.params.object.get("key").?.string);
    try testing.expectEqualStrings("session", w_pol.params.object.get("scope").?.string);
    try testing.expectEqualStrings("on", w_pol.params.object.get("value").?.string);
    try respond(rig.peer, w_pol.id, "{\"rev\":3,\"seq\":4}");
    try rig.wait_for("policy_enabled: on (Session)");

    // 3. `/access project default deny` writes policy_default=deny on project scope.
    try write_all(master, "/access project default deny\r");
    const w_def = try request(rig.peer, arena, .@"settings/write");
    try testing.expectEqualStrings("policy_default", w_def.params.object.get("key").?.string);
    try testing.expectEqualStrings("project", w_def.params.object.get("scope").?.string);
    try testing.expectEqualStrings("deny", w_def.params.object.get("value").?.string);
    try respond(rig.peer, w_def.id, "{\"rev\":4,\"seq\":5}");
    try rig.wait_for("policy_default: deny (Project)");

    // 4. `/access global sandbox on` writes sandbox=on on global scope.
    try write_all(master, "/access global sandbox on\r");
    const w_sb = try request(rig.peer, arena, .@"settings/write");
    try testing.expectEqualStrings("sandbox", w_sb.params.object.get("key").?.string);
    try testing.expectEqualStrings("global", w_sb.params.object.get("scope").?.string);
    try testing.expectEqualStrings("on", w_sb.params.object.get("value").?.string);
    try respond(rig.peer, w_sb.id, "{\"rev\":5,\"seq\":6}");
    try rig.wait_for("sandbox: on (Global)");

    // 5. `/access allow-dir src` reads existing policy (keeping raw `rules`) and writes `policy`.
    try write_all(master, "/access allow-dir src\r");
    const r_pol = try request(rig.peer, arena, .@"settings/read");
    try respond(
        rig.peer,
        r_pol.id,
        "{\"settings\":[{\"key\":\"policy\",\"value\":{},\"chain\":[{\"scope\":\"session\"," ++
            "\"value\":{\"rules\":[{\"match\":\"exec:git status\",\"decision\":\"allow\"," ++
            "\"why\":\"ok\"}]}}]}]}",
    );
    const w_rule = try request(rig.peer, arena, .@"settings/write");
    try testing.expectEqualStrings("policy", w_rule.params.object.get("key").?.string);
    try testing.expectEqualStrings("session", w_rule.params.object.get("scope").?.string);
    const pol_obj = w_rule.params.object.get("value").?.object;
    try testing.expect(pol_obj.get("rules") != null);
    try testing.expectEqualStrings("src", pol_obj.get("allow_dirs").?.array.items[0].string);
    try respond(rig.peer, w_rule.id, "{\"rev\":6,\"seq\":7}");
    try rig.wait_for("policy.allow_dirs: added src (Session)");

    // 6. `/access remove-allow-dir src` removes the simple rule while preserving raw `rules`.
    try write_all(master, "/access remove-allow-dir src\r");
    const r_pol2 = try request(rig.peer, arena, .@"settings/read");
    try respond(
        rig.peer,
        r_pol2.id,
        "{\"settings\":[{\"key\":\"policy\",\"value\":{},\"chain\":[{\"scope\":\"session\"," ++
            "\"value\":{\"rules\":[{\"match\":\"exec:git status\",\"decision\":\"allow\"," ++
            "\"why\":\"ok\"}],\"allow_dirs\":[\"src\"]}}]}]}",
    );
    const w_rem = try request(rig.peer, arena, .@"settings/write");
    try testing.expectEqualStrings("policy", w_rem.params.object.get("key").?.string);
    const rem_obj = w_rem.params.object.get("value").?.object;
    try testing.expect(rem_obj.get("rules") != null);
    try testing.expect(rem_obj.get("allow_dirs") == null);
    try respond(rig.peer, w_rem.id, "{\"rev\":7,\"seq\":8}");
    try rig.wait_for("policy.allow_dirs: removed src (Session)");

    try rig.quit();
}

test "tui access: rejected net_allow add rolls back and empty settings/read clears stale state" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.start();
    defer rig.deinit();
    const arena = rig.arena_state.allocator();
    const master = rig.pty.master;

    // 1. Open popup and load a stale policy rule + net_allow host.
    try write_all(master, "/access\r");
    const r_init = try request(rig.peer, arena, .@"settings/read");
    try respond(
        rig.peer,
        r_init.id,
        "{\"settings\":[{\"key\":\"policy\",\"value\":{},\"chain\":[{\"scope\":\"session\"," ++
            "\"value\":{\"allow_dirs\":[\"stale_dir\"]}}]}," ++
            "{\"key\":\"net_allow\",\"value\":[],\"chain\":[{\"scope\":\"project\"," ++
            "\"value\":[\"stale.example.com\"]}]}]}",
    );
    try rig.wait_for("stale_dir");
    try write_all(master, "\x1b");
    try rig.wait_gone("[3 Policy]");

    // 2. Re-open overlay with an empty settings/read response (external removal / fresh session):
    // stale policy and net_allow entries must be cleared.
    try write_all(master, "/access\r");
    const r_empty = try request(rig.peer, arena, .@"settings/read");
    try respond(rig.peer, r_empty.id, "{\"settings\":[]}");
    try rig.wait_for("[3 Policy]");
    try rig.wait_gone("stale_dir");

    // 3. Switch to Sandbox tab (`4`), switch to Project scope (`ss`: Session -> Global -> Project),
    // move to net_allow row (row 5: 0=Scope, 1=Sandbox, 2=Level, 3=Net, 4=Bash, 5=net_allow),
    // and add a host that the server rejects.
    try write_all(master, "4ss\x1b[B\x1b[B\x1b[B\x1b[B\x1b[B");
    try write_all(master, "abad.host\r");
    const w_bad = try request(rig.peer, arena, .@"settings/write");
    try testing.expectEqualStrings("net_allow", w_bad.params.object.get("key").?.string);
    try testing.expectEqualStrings("project", w_bad.params.object.get("scope").?.string);
    const bad_arr = w_bad.params.object.get("value").?.array.items;
    try testing.expectEqual(@as(usize, 1), bad_arr.len);
    try testing.expectEqualStrings("bad.host", bad_arr[0].string);
    try respond_error(rig.peer, w_bad.id, "invalid_params", "invalid host");
    try rig.wait_for("invalid host");

    // 4. Add a valid host immediately without re-reading: bad.host must have been rolled back.
    try write_all(master, "agood.example.com\r");
    const w_good = try request(rig.peer, arena, .@"settings/write");
    try testing.expectEqualStrings("net_allow", w_good.params.object.get("key").?.string);
    try testing.expectEqualStrings("project", w_good.params.object.get("scope").?.string);
    const good_arr = w_good.params.object.get("value").?.array.items;
    try testing.expectEqual(@as(usize, 1), good_arr.len);
    try testing.expectEqualStrings("good.example.com", good_arr[0].string);
    try respond(rig.peer, w_good.id, "{\"rev\":2,\"seq\":3}");

    try write_all(master, "\x1b");
    try rig.wait_gone("[4 Sandbox]");
    try rig.quit();
}

test "tui controls: Esc closes /settings, Ctrl+C interrupts before quit, unknown /foo rejected" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.start();
    defer rig.deinit();
    const arena = rig.arena_state.allocator();
    const master = rig.pty.master;

    // 1. Unknown /foo is rejected locally with a notice (no turn/start RPC sent).
    try write_all(master, "/foo\r");
    try rig.wait_for("Unknown command: /foo");
    try expect_prompt(&rig, "");

    // 2. Next normal prompt clears the stale notice and starts a turn.
    try write_all(master, "hello\r");
    try rig.expect_turn("hello", "steer");
    try rig.wait_gone("Unknown command: /foo");

    // 3. Ctrl+C while busy with empty prompt interrupts the active turn instead of quitting.
    try write_all(master, "\x03");
    const intr = try request(rig.peer, arena, .@"turn/interrupt");
    try testing.expectEqualStrings(REQUEST_SESSION, intr.params.object.get("session").?.string);
    try respond(rig.peer, intr.id, "{}");
    try complete_turn(&rig, "interrupted");
    try testing.expect(!rig.tui.poll_end());

    // 4. Open /settings, then Esc cleanly closes it (returning to the main screen).
    try write_all(master, "/settings\r");
    try exchange(rig.peer, arena, .@"settings/read", REQUEST_SETTINGS);
    try rig.wait_for("[1 General]");
    try write_all(master, "\x1b");
    try rig.wait_gone("[1 General]");

    // 5. Ctrl+C when idle and empty quits cleanly with exit 0.
    try write_all(master, "\x03");
    try wait_end_event(&rig.screen, &rig.stream, &rig.pty, &rig.tui);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, rig.tui.term());
}

test "tui settings: tabbed SettingsOverlay 5-tab nav, deny_caps, and /login auth UX" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.start_with(.{
        .methods = ",\"x-ymir/providers/signin\",\"x-ymir/providers/list\"",
    });
    defer rig.deinit();
    const arena = rig.arena_state.allocator();
    const master = rig.pty.master;

    // 1. Open /settings -> tab bar renders on [1 General] and switches via Tab / Shift+Tab / 1..5.
    try write_all(master, "/settings\r");
    try exchange(rig.peer, arena, .@"settings/read", REQUEST_SETTINGS);
    try rig.wait_for("[1 General]");
    try rig.wait_for("2 Model");
    try rig.wait_for("3 Policy");
    try rig.wait_for("4 Sandbox");
    try rig.wait_for("5 Account");

    // Tab -> Model, Right -> Policy, Tab -> Sandbox, Shift+Tab -> Policy.
    try write_all(master, "\t");
    try rig.wait_for("[2 Model]");
    try write_all(master, "\x1b[C");
    try rig.wait_for("[3 Policy]");
    try write_all(master, "\t");
    try rig.wait_for("[4 Sandbox]");
    try write_all(master, "\x1b[Z");
    try rig.wait_for("[3 Policy]");

    // Toggle Policy deny_caps (.shell at row 3: 0=Scope, 1=Policy, 2=Policy default, 3=Deny shell).
    try write_all(master, "jjj ");
    const w_cap = try request(rig.peer, arena, .@"settings/write");
    try testing.expectEqualStrings("policy", w_cap.params.object.get("key").?.string);
    try testing.expectEqualStrings("session", w_cap.params.object.get("scope").?.string);
    const cap_arr = w_cap.params.object.get("value").?.object.get("deny_caps").?.array.items;
    try testing.expectEqual(@as(usize, 1), cap_arr.len);
    try testing.expectEqualStrings("shell", cap_arr[0].string);
    try respond(rig.peer, w_cap.id, "{\"rev\":2,\"seq\":3}");
    try rig.wait_for("DENIED");

    // Jump straight to Account tab via `5` -> loads x-ymir/providers/list.
    try write_all(master, "5");
    try exchange(
        rig.peer,
        arena,
        .@"x-ymir/providers/list",
        "{\"providers\":[{\"id\":\"fake\",\"name\":\"Fake\",\"sign_in\":true,\"key\":\"none\"}]," ++
            "\"signin\":{\"phase\":\"none\"}}",
    );
    try rig.wait_for("[5 Account]");
    try rig.wait_for("signed out");

    // Esc closes overlay cleanly.
    try write_all(master, "\x1b");
    try rig.wait_gone("[5 Account]");

    // 2. `/login` initiates sign-in and opens Account tab with inline pending URL & status.
    try write_all(master, "/login\r");
    const req_login = try request(rig.peer, arena, .@"x-ymir/providers/signin");
    try testing.expectEqualStrings("fake", req_login.params.object.get("provider").?.string);
    try testing.expectEqualStrings("sign_in", req_login.params.object.get("action").?.string);
    try respond(
        rig.peer,
        req_login.id,
        "{\"url\":\"https://auth.example.test/device?code=ABCD\"," ++
            "\"list\":{\"providers\":[{\"id\":\"fake\",\"name\":\"Fake\"," ++
            "\"sign_in\":true,\"key\":\"none\"}]," ++
            "\"signin\":{\"phase\":\"waiting\",\"message\":\"Waiting for browser\"}}}",
    );
    try rig.wait_for("[5 Account]");
    try rig.wait_for("Waiting for sign-in");
    try rig.wait_for("https://auth.example.test/device?code=ABCD");

    // Pressing `r` refreshes provider status and clears pending state when signed in.
    try write_all(master, "r");
    try exchange(
        rig.peer,
        arena,
        .@"x-ymir/providers/list",
        "{\"providers\":[{\"id\":\"fake\",\"name\":\"Fake\",\"sign_in\":true,\"key\":\"file\"}]," ++
            "\"signin\":{\"phase\":\"signed_in\"}}",
    );
    try rig.wait_for("signed in");
    try write_all(master, "\x1b");
    try rig.wait_gone("[5 Account]");
    try rig.quit();
}

fn send_sgr_motion(master: posix.fd_t, col: u16, row: u16) !void {
    var buf: [32]u8 = undefined;
    const seq = try std.mem.print(&buf, "\x1b[<35;{d};{d}M", .{ col + 1, row + 1 });
    try write_all(master, seq);
}

fn send_sgr_click(master: posix.fd_t, col: u16, row: u16) !void {
    var buf: [64]u8 = undefined;
    const seq = try std.mem.print(
        &buf,
        "\x1b[<0;{d};{d}M\x1b[<0;{d};{d}m",
        .{ col + 1, row + 1, col + 1, row + 1 },
    );
    try write_all(master, seq);
}

fn send_sgr_wheel(master: posix.fd_t, col: u16, row: u16, down: bool) !void {
    var buf: [32]u8 = undefined;
    const btn: u8 = if (down) 65 else 64;
    const seq = try std.mem.print(&buf, "\x1b[<{d};{d};{d}M", .{ btn, col + 1, row + 1 });
    try write_all(master, seq);
}

test "tui mouse: SettingsOverlay SGR tab clicks, row toggle, wheel, and [login] chip" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    {
        var rig: RequestRig = undefined;
        try rig.start_with(.{
            .methods = ",\"x-ymir/providers/signin\",\"x-ymir/providers/list\"",
            .cols = 80,
            .rows = 24,
        });
        defer rig.deinit();
        const arena = rig.arena_state.allocator();
        const master = rig.pty.master;

        try write_all(master, "/settings\r");
        try exchange(rig.peer, arena, .@"settings/read", REQUEST_SETTINGS);
        try rig.wait_for("[1 General]");

        // Hover and click every tab header at 80x24.
        const tab_clicks = [_]struct { label: []const u8, active: []const u8 }{
            .{ .label = "2 Model", .active = "[2 Model]" },
            .{ .label = "3 Policy", .active = "[3 Policy]" },
            .{ .label = "4 Sandbox", .active = "[4 Sandbox]" },
        };
        for (tab_clicks) |tc| {
            const pos = vt_find_ascii(&rig.screen.terminal, tc.label) orelse
                return error.RowNotSeen;
            try send_sgr_motion(master, pos.x, pos.y);
            try send_sgr_click(master, pos.x, pos.y);
            try rig.wait_for(tc.active);
        }

        // Click 5 Account -> loads x-ymir/providers/list and shows [5 Account].
        const acc_pos = vt_find_ascii(&rig.screen.terminal, "5 Account") orelse
            return error.RowNotSeen;
        try send_sgr_click(master, acc_pos.x, acc_pos.y);
        try exchange(
            rig.peer,
            arena,
            .@"x-ymir/providers/list",
            "{\"providers\":[{\"id\":\"fake\",\"name\":\"Fake\"," ++
                "\"sign_in\":true,\"key\":\"none\"}]," ++
                "\"signin\":{\"phase\":\"none\"}}",
        );
        try rig.wait_for("[5 Account]");

        // Click back to 3 Policy and click the "Deny shell" row to toggle it.
        const pol_pos = vt_find_ascii(&rig.screen.terminal, "3 Policy") orelse
            return error.RowNotSeen;
        try send_sgr_click(master, pol_pos.x, pol_pos.y);
        try rig.wait_for("[3 Policy]");
        const shell_pos = vt_find_ascii(&rig.screen.terminal, "Deny shell") orelse
            return error.RowNotSeen;
        try send_sgr_motion(master, shell_pos.x, shell_pos.y);
        try send_sgr_click(master, shell_pos.x, shell_pos.y);
        const w_cap = try request(rig.peer, arena, .@"settings/write");
        try testing.expectEqualStrings("policy", w_cap.params.object.get("key").?.string);
        try respond(rig.peer, w_cap.id, "{\"rev\":2,\"seq\":3}");
        try rig.wait_for("DENIED");

        // Wheel inside SettingsOverlay stays clean; Esc closes.
        try send_sgr_wheel(master, 10, 6, true);
        try send_sgr_wheel(master, 10, 6, false);
        try write_all(master, "\x1b");
        try rig.wait_gone("[3 Policy]");

        // Start /login so footer shows [login], close overlay, then click [login] chip to reopen.
        try write_all(master, "/login\r");
        const req_login = try request(rig.peer, arena, .@"x-ymir/providers/signin");
        try respond(
            rig.peer,
            req_login.id,
            "{\"url\":\"https://auth.example.test/code\"," ++
                "\"list\":{\"providers\":[{\"id\":\"fake\",\"name\":\"Fake\"," ++
                "\"sign_in\":true,\"key\":\"none\"}]," ++
                "\"signin\":{\"phase\":\"waiting\",\"message\":\"Waiting\"}}}",
        );
        try rig.wait_for("[5 Account]");
        try write_all(master, "\x1b");
        try rig.wait_gone("[5 Account]");
        try rig.wait_for("[login]");
        const login_pos = vt_find_ascii(&rig.screen.terminal, "[login]") orelse
            return error.RowNotSeen;
        try send_sgr_motion(master, login_pos.x, login_pos.y);
        try send_sgr_click(master, login_pos.x, login_pos.y);
        try exchange(rig.peer, arena, .@"settings/read", REQUEST_SETTINGS);
        try exchange(
            rig.peer,
            arena,
            .@"x-ymir/providers/list",
            "{\"providers\":[{\"id\":\"fake\",\"name\":\"Fake\"," ++
                "\"sign_in\":true,\"key\":\"none\"}]," ++
                "\"signin\":{\"phase\":\"waiting\",\"message\":\"Waiting\"}}",
        );
        try rig.wait_for("[5 Account]");
        try write_all(master, "\x1b");
        try rig.wait_gone("[5 Account]");
        try rig.quit();
    }

    // Compact mode (< 54 cols) at 52x20: click every compact tab header.
    {
        var rig: RequestRig = undefined;
        try rig.start_with(.{
            .methods = ",\"x-ymir/providers/list\"",
            .cols = 52,
            .rows = 20,
        });
        defer rig.deinit();
        const arena = rig.arena_state.allocator();
        const master = rig.pty.master;

        try write_all(master, "/settings\r");
        try exchange(rig.peer, arena, .@"settings/read", REQUEST_SETTINGS);
        try rig.wait_for("[1 Gen]");

        const compact_tabs = [_]struct { label: []const u8, active: []const u8 }{
            .{ .label = "2 Mod", .active = "[2 Mod]" },
            .{ .label = "3 Pol", .active = "[3 Pol]" },
            .{ .label = "4 Sbx", .active = "[4 Sbx]" },
        };
        for (compact_tabs) |tc| {
            const pos = vt_find_ascii(&rig.screen.terminal, tc.label) orelse
                return error.RowNotSeen;
            try send_sgr_click(master, pos.x, pos.y);
            try rig.wait_for(tc.active);
        }
        const acc_pos = vt_find_ascii(&rig.screen.terminal, "5 Acc") orelse
            return error.RowNotSeen;
        try send_sgr_click(master, acc_pos.x, acc_pos.y);
        try exchange(
            rig.peer,
            arena,
            .@"x-ymir/providers/list",
            "{\"providers\":[],\"signin\":{\"phase\":\"none\"}}",
        );
        try rig.wait_for("[5 Acc]");
        const gen_pos = vt_find_ascii(&rig.screen.terminal, "1 Gen") orelse
            return error.RowNotSeen;
        try send_sgr_click(master, gen_pos.x, gen_pos.y);
        try rig.wait_for("[1 Gen]");
        try write_all(master, "\x1b");
        try rig.wait_gone("[1 Gen]");
        try rig.quit();
    }
}

test "tui mouse: SGR click on wrapped Approval chips at 50x20 triggers exact decisions" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.start_with(.{ .cols = 50, .rows = 20 });
    defer rig.deinit();
    const master = rig.pty.master;

    const cases = [_]struct {
        id: []const u8,
        chip: []const u8,
        decision: []const u8,
    }{
        .{ .id = "m_deny", .chip = "[n] Deny", .decision = "deny" },
        .{ .id = "m_cancel", .chip = "[Esc] Cancel", .decision = "cancel" },
        .{ .id = "m_session", .chip = "[s] Allow session", .decision = "session" },
    };

    for (cases) |tc| {
        try rig.ask(
            "request/approval",
            tc.id,
            "\"kind\":\"command\",\"title\":\"rm -rf tmp\"," ++
                "\"available_decisions\":[\"once\",\"session\",\"project\",\"deny\",\"cancel\"]",
        );
        try rig.wait_for("[Esc] Cancel");
        const pos = vt_find_ascii(&rig.screen.terminal, tc.chip) orelse return error.RowNotSeen;
        try send_sgr_motion(master, pos.x, pos.y);
        try send_sgr_click(master, pos.x, pos.y);
        try rig.expect_respond(tc.id, .{ .decision = tc.decision });
        try rig.wait_gone("[Esc] Cancel");
    }
    try rig.quit();
}

fn paste_text(master: posix.fd_t, text: []const u8) !void {
    try write_all(master, "\x1b[200~");
    try write_all(master, text);
    try write_all(master, "\x1b[201~");
}

/// Checks that `turn/start` has the text and the one image; the caller answers it.
fn expect_image_turn(
    rig: *RequestRig,
    text: []const u8,
    name: []const u8,
    base64: []const u8,
) !i64 {
    const message = try request(rig.peer, rig.arena_state.allocator(), .@"turn/start");
    const sent = message.params.object.get("input") orelse return error.MissingInput;
    try testing.expectEqualStrings(text, sent.object.get("text").?.string);
    const images = sent.object.get("images") orelse return error.MissingImages;
    try testing.expectEqual(1, images.array.items.len);
    const image = images.array.items[0].object;
    try testing.expectEqualStrings("image/png", image.get("mime_type").?.string);
    try testing.expectEqualStrings(name, image.get("name").?.string);
    try testing.expectEqualStrings(base64, image.get("base64").?.string);
    return message.id;
}

test "tui images: a failed send, the queue and Alt+Up keep the image with its text" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var rig: RequestRig = undefined;
    try rig.connect_with(.{ .methods = ",\"queue/list\",\"queue/cancel\"", .cancel_images = true });
    defer rig.deinit();
    const arena = rig.arena_state.allocator();
    try rig.answer_each(&.{
        .{
            .method = .@"session/subscribe",
            .result = try empty_snapshot_json(arena, REQUEST_SESSION, "Asks"),
        },
        .{ .method = .@"queue/list", .result = "{\"queue\":[]}" },
        .{
            .method = .@"session/read",
            .result = try empty_read_json(arena, REQUEST_SESSION, "Asks"),
        },
        .{ .method = .@"settings/read", .result = REQUEST_SETTINGS },
        .{ .method = .@"commands/list", .result = U1_COMMANDS_LIST },
    });
    try rig.wait_for("Asks");
    const master = rig.pty.master;
    const image = try graphics_test.png(arena, 16, 16, 0x40);
    const base64 = try graphics_test.base64_of(arena, image);
    const path = try std.fs.path.join(arena, &.{ rig.h.project_path(), "a b.png" });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = image });

    // Enter queues only while a turn runs.
    try write_all(master, "start\r");
    try rig.expect_turn("start", "steer");
    try rig.wait_for("Working");

    // The host refuses the first send: the text and the image stay in the composer.
    try paste_text(master, try arena.print("{s}/a\\ b.png", .{rig.h.project_path()}));
    try rig.wait_for("[Image #1] a b.png · PNG · 16×16 · 1 KB");
    try write_all(master, "later\r");
    const refused = try expect_image_turn(&rig, "later", "a b.png", base64);
    try respond_error(rig.peer, refused, "busy", "try again");
    try rig.wait_for("try again");
    try rig.wait_for("[Image #1] a b.png");
    try expect_prompt(&rig, "later");

    try write_all(master, "\r");
    const queued = try expect_image_turn(&rig, "later", "a b.png", base64);
    try respond(rig.peer, queued, "{\"item\":\"u_3\",\"queued\":true,\"seq\":3}");
    try send_queue(&rig, 3, "{\"id\":\"q_2\",\"text\":\"later\",\"mode\":\"queue\"," ++
        "\"at\":\"2026-12-11T08:00:01.000Z\",\"image_count\":1}");
    try rig.wait_for("[queued] [1 image] later");
    try rig.wait_gone("[Image #1]");

    // Alt+Up selects the queued prompt, then Enter takes both back.
    try write_all(master, "\x1b[1;3A");
    try rig.wait_for("> [queued] [1 image] later");
    try write_all(master, "\r");
    const cancel = try request(rig.peer, arena, .@"queue/cancel");
    try respond(rig.peer, cancel.id, try arena.print(
        "{{\"seq\":4,\"images\":[{{\"mime_type\":\"image/png\",\"base64\":\"{s}\"," ++
            "\"name\":\"a b.png\"}}]}}",
        .{base64},
    ));
    try send_queue(&rig, 4, "");
    try rig.wait_for("[Image #1] a b.png");
    try expect_prompt(&rig, "later");
    // Ctrl+C empties the prompt and its images.
    try write_all(master, "\x03");
    try rig.wait_gone("[Image #1]");
    try rig.quit();
}

test "tui images: Alt+Up never loses the images of a queued prompt without a notice" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    // An older host does not say that it returns the images: the prompt stays in the queue.
    // A host that says so and returns none: the notice tells what is lost.
    for ([_]bool{ false, true }) |cancel_images| {
        var rig: RequestRig = undefined;
        try rig.connect_with(.{
            .methods = ",\"queue/list\",\"queue/cancel\"",
            .cancel_images = cancel_images,
        });
        defer rig.deinit();
        const arena = rig.arena_state.allocator();
        try rig.answer_each(&.{
            .{
                .method = .@"session/subscribe",
                .result = try empty_snapshot_json(arena, REQUEST_SESSION, "Asks"),
            },
            .{ .method = .@"queue/list", .result = "{\"queue\":[]}" },
            .{
                .method = .@"session/read",
                .result = try empty_read_json(arena, REQUEST_SESSION, "Asks"),
            },
            .{ .method = .@"settings/read", .result = REQUEST_SETTINGS },
            .{ .method = .@"commands/list", .result = U1_COMMANDS_LIST },
        });
        try rig.wait_for("Asks");
        try send_queue(&rig, 2, "{\"id\":\"q_2\",\"text\":\"later\",\"mode\":\"queue\"," ++
            "\"at\":\"2026-12-11T08:00:01.000Z\",\"image_count\":2}");
        try rig.wait_for("[2 images] later");
        try write_all(rig.pty.master, "\x1b[1;3A");
        try rig.wait_for("> [queued] [2 images] later");
        try write_all(rig.pty.master, "\r");
        if (cancel_images) {
            const cancel = try request(rig.peer, arena, .@"queue/cancel");
            try respond(rig.peer, cancel.id, "{\"seq\":3}");
            try send_queue(&rig, 3, "");
            try rig.wait_for("The host did not return 2 images of this prompt");
            try expect_prompt(&rig, "later");
            try write_all(rig.pty.master, "\x03");
        } else {
            // A cancel call would wait for its reply, and no notice would show.
            try rig.wait_for("This older host cannot return images; the prompt stays queued");
            try rig.wait_for("[2 images] later");
            try write_all(rig.pty.master, "\x1b");
            try rig.wait_for("Alt+Up: select a message");
        }
        try rig.quit();
    }
}

/// Waits until the last request to the fake provider holds each of `needles`.
fn wait_body(fixture: *const Fixture, needles: []const []const u8) ![]const u8 {
    const gpa = testing.allocator;
    const path = try std.fs.path.join(gpa, &.{ fixture.root(), Fixture.BODY_FILE });
    defer gpa.free(path);
    for (0..POLLS_MAX) |_| {
        try testing.io.sleep(.fromMilliseconds(POLL_MS), .awake);
        const body = std.Io.Dir.cwd().readFileAlloc(testing.io, path, gpa, .limited(4 << 20)) catch
            continue;
        for (needles) |needle| {
            if (std.mem.find(u8, body, needle) == null) break;
        } else return body;
        gpa.free(body);
    }
    return error.BodyTimeout;
}

test "tui images: a pasted path and an @image reach the provider as images, and are drawn" {
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    var fixture: Fixture = .{ .capture_body = true };
    defer fixture.stop(io);
    try fixture.start(arena, io, &.{ "--text", "answered" });
    const pasted = try graphics_test.png(arena, 32, 32, 0x40);
    const named = try graphics_test.png(arena, 32, 32, 0x90);
    const project = fixture.project();
    for ([_][]const u8{ "my shot.png", "pic.png" }, [_][]const u8{ pasted, named }) |name, data| {
        const path = try std.fs.path.join(arena, &.{ project, name });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
    }

    var pty: Pty = undefined;
    try pty.open(REQUEST_COLUMNS, REQUEST_ROWS);
    defer pty.close();
    var screen: Screen = .{ .terminal = try .init(io, gpa, .{
        .cols = REQUEST_COLUMNS,
        .rows = REQUEST_ROWS,
    }) };
    defer screen.terminal.deinit(gpa);
    var stream = screen.terminal.vtStream();
    defer stream.deinit();
    const root = fixture.root();
    const state = fixture.state_dir();
    var tui = try Tui.start_args(&pty, root, project, project, state, .default, &.{});
    defer tui.stop(&pty);
    try wait_for_text_event(&screen, &stream, &pty, &tui, "Ask anything");
    // The answer of a terminal with kitty graphics, also when the probe ended before it.
    try write_all(pty.master, "\x1b_Gi=31;OK\x1b\\\x1bP>|ghostty 1.2.0\x1b\\\x1b[?62;22c");

    try paste_text(pty.master, try arena.print("{s}/my\\ shot.png", .{project}));
    try wait_for_text_event(&screen, &stream, &pty, &tui, "[Image #1] my shot.png");
    try write_all(pty.master, "first\r");
    const pasted_base64 = try graphics_test.base64_of(arena, pasted);
    const first = try wait_body(&fixture, &.{ "first", pasted_base64 });
    defer gpa.free(first);
    try testing.expectEqual(null, std.mem.find(u8, first, "my shot.png"));
    try wait_for_text_event(&screen, &stream, &pty, &tui, "answered");
    try testing.expect(screen.placed > 0);
    // The program took ids of its own run, not the base of a screen in a test.
    const fixed: @import("graphics.zig") = .{};
    try testing.expect(screen.placed_id >= 0x4000_0000);
    try testing.expect(screen.placed_id != fixed.id_base);

    try write_all(pty.master, "see @pic.png now\r");
    const named_base64 = try graphics_test.base64_of(arena, named);
    const second = try wait_body(&fixture, &.{ "see pic.png now", pasted_base64, named_base64 });
    gpa.free(second);
    try wait_for_text_event(&screen, &stream, &pty, &tui, "[Image #1] pic.png");
    try write_all(pty.master, "/quit\r");
    try wait_end_event(&screen, &stream, &pty, &tui);
}
