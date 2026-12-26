//! An end-to-end test of the host: a client on the real socket and a stub runner on a socket
//! pair. It covers the handshake, unknown methods, subscribe, forwarding, an ask with its
//! conflict, and raw event fan-out.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const c = std.c;
const host = @import("host.zig");
const session_module = @import("../session/session.zig");
const paths = @import("../platform/paths.zig");
const unix_socket = @import("../loop/root.zig").unix_socket;
const SystemClock = @import("../clock.zig").SystemClock;
const project = @import("../platform/project.zig");
const lifeline = @import("../platform/lifeline.zig");
const codec = @import("../wire/codec.zig");
const protocol = @import("../wire/protocol.zig");

test {
    _ = @import("runners.zig");
    _ = @import("subagents.zig");
}
const WAIT_MS: c_int = 5000;
/// A turn that waits for a workflow and its agent sends about 40 events.
const LINES_MAX = 128;
const SESSION = "s_1";

/// The test's end of a socket: reads whole lines with a deadline.
const LineIn = struct {
    fd: c.fd_t,
    buffer: [1 << 16]u8 = undefined,
    start: usize = 0,
    len: usize = 0,
    line: [1 << 16]u8 = undefined,

    fn next(in: *LineIn) ![]const u8 {
        var rounds: u32 = 0;
        while (rounds < 1000) : (rounds += 1) {
            if (std.mem.findScalar(u8, in.buffer[in.start..in.len], '\n')) |end| {
                const text = in.buffer[in.start .. in.start + end];
                @memcpy(in.line[0..text.len], text);
                in.start += end + 1;
                return in.line[0..text.len];
            }
            if (in.start > 0) {
                @memmove(in.buffer[0 .. in.len - in.start], in.buffer[in.start..in.len]);
                in.len -= in.start;
                in.start = 0;
            }
            var poll_fd = [1]c.pollfd{.{ .fd = in.fd, .events = c.POLL.IN, .revents = 0 }};
            if (c.poll(&poll_fd, 1, WAIT_MS) <= 0) return error.Timeout;
            const n = c.read(in.fd, in.buffer[in.len..].ptr, in.buffer.len - in.len);
            if (n <= 0) return error.Closed;
            in.len += @intCast(n);
        }
        return error.Timeout;
    }

    /// The next line that contains `needle`; other lines (presence, events) are skipped.
    fn expect(in: *LineIn, needle: []const u8) ![]const u8 {
        for (0..LINES_MAX) |_| {
            const text = try in.next();
            if (std.mem.find(u8, text, needle) != null) return text;
        }
        return error.NotFound;
    }

    fn send(in: *LineIn, text: []const u8) !void {
        var done: usize = 0;
        while (done < text.len) {
            const n = c.write(in.fd, text[done..].ptr, text.len - done);
            if (n <= 0) {
                var poll_fd = [1]c.pollfd{.{ .fd = in.fd, .events = c.POLL.OUT, .revents = 0 }};
                if (c.poll(&poll_fd, 1, WAIT_MS) <= 0) return error.Timeout;
                continue;
            }
            done += @intCast(n);
        }
    }
};

/// Uses a socket pair for the runner wire. A child gate adds a real exit callback.
const StubStarter = struct {
    runner_fd: std.atomic.Value(c.fd_t) = .init(host.FD_NONE),
    starts: std.atomic.Value(u32) = .init(0),
    mu: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    /// The session of the last start; read after `starts` changes.
    session: [32]u8 = undefined,
    session_len: usize = 0,

    exit_status: ?host.Exit = null,
    child_gate: ?c.fd_t = null,

    const vtable: host.Starter.VTable = .{ .start = start, .exit = exit };

    fn exit(context: *anyopaque, _: []const u8) ?host.Exit {
        const self: *const StubStarter = @ptrCast(@alignCast(context));
        return self.exit_status;
    }

    fn starter(self: *StubStarter) host.Starter {
        return .{ .context = self, .vtable = &vtable };
    }

    fn start(context: *anyopaque, request: host.StartRequest) ?host.Started {
        if (builtin.os.tag == .windows) return null;
        const self: *StubStarter = @ptrCast(@alignCast(context));
        const pair = host.runners.socket_pair() orelse return null;
        const pid = if (self.child_gate) |gate|
            host.process.Child.spawn_stdio(request.gpa, .{
                .argv = &.{"/bin/cat"},
                .env = &.{},
                .cwd = request.root,
                .stdio = .{ .in_out = gate },
            }) orelse {
                host.fd_module.close_pair(pair);
                return null;
            }
        else
            null;
        const ready = "{\"jsonrpc\":\"2.0\",\"method\":\"runner/ready\",\"params\":" ++
            "{\"session\":\"s_1\",\"last_seq\":0,\"queue_update\":true}}\n";
        _ = c.write(pair[1], ready, ready.len);
        const length = @min(request.session.len, self.session.len);
        @memcpy(self.session[0..length], request.session[0..length]);
        self.session_len = length;
        self.mu.lockUncancelable(testing.io);
        self.runner_fd.store(pair[1], .release);
        _ = self.starts.fetchAdd(1, .acq_rel);
        self.cond.broadcast(testing.io);
        self.mu.unlock(testing.io);
        return .{ .fd = pair[0], .pid = pid };
    }

    fn wait_runner_fd(self: *StubStarter, io: std.Io) !c.fd_t {
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const rounds_max = 64;
        for (0..rounds_max) |_| {
            const fd = self.runner_fd.load(.acquire);
            if (fd >= 0) return fd;
            self.cond.waitTimeout(io, &self.mu, seconds(5)) catch return error.Timeout;
        }
        return error.Timeout;
    }

    fn wait_starts(self: *StubStarter, io: std.Io, count: u32) !void {
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const rounds_max = 64;
        for (0..rounds_max) |_| {
            if (self.starts.load(.acquire) >= count) return;
            self.cond.waitTimeout(io, &self.mu, seconds(30)) catch return error.Timeout;
        }
        return error.Timeout;
    }
};

const Ready = struct {
    event: std.Io.Event = .unset,

    fn on_ready(context: ?*anyopaque, socket_path: []const u8) void {
        _ = socket_path;
        const self: *Ready = @ptrCast(@alignCast(context.?));
        self.event.set(testing.io);
    }

    fn wait(self: *Ready, io: std.Io) !void {
        try self.event.waitTimeout(io, seconds(5));
    }
};

/// Plenty free: no disk level below it, so a low host disk never injects disk notices into
/// test mail.
const DISK_FREE_TEST_BYTES: u64 = 1 << 40;

fn test_host_config(config: host.Config) host.Config {
    var resolved = config;
    if (resolved.disk_free_bytes == null) resolved.disk_free_bytes = DISK_FREE_TEST_BYTES;
    return resolved;
}

fn run_host(config: host.Config, code: *u8) void {
    code.* = host.run(testing.allocator, testing.io, test_host_config(config));
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: c.mode_t) c_int;

/// Waits for a UDP bell ring (up to WAIT_MS) and drains queued datagrams.
fn wait_bell(bell: *@import("../subagent/bell.zig")) !void {
    var poll_fd = [1]c.pollfd{.{ .fd = bell.socket.handle, .events = c.POLL.IN, .revents = 0 }};
    if (c.poll(&poll_fd, 1, WAIT_MS) <= 0) return error.Timeout;
    var buffer: [16]u8 = undefined;
    const rings_max = 64;
    for (0..rings_max) |_| {
        if (c.recv(bell.socket.handle, &buffer, buffer.len, c.MSG.DONTWAIT) <= 0) break;
    }
}

// no reference test: session/export is a Zig wire method (00-phases.md:782)
test "wire: the session/export schema id" {
    try testing.expectEqualStrings("a1578ee0294d7239", &host.wire_id());
}

test "host: handshake, forwarding, an ask, raw fan-out and runner exit through the socket" {
    try handshake_and_exit(.stub);
}

test "host: the child exit callback sends one byte-equal notice to the subscriber" {
    try handshake_and_exit(.child);
}

const LaunchGate = struct {
    entered: std.Io.Event = .unset,
    release: std.Io.Event = .unset,
    stub: StubStarter = .{},
    fail: bool,
    session: [host.SESSION_ID_MAX]u8 = undefined,
    session_len: usize = 0,

    fn start(context: *anyopaque, request: host.StartRequest) ?host.Started {
        const gate: *LaunchGate = @ptrCast(@alignCast(context));
        if (request.session.len > gate.session.len) return null;
        @memcpy(gate.session[0..request.session.len], request.session);
        gate.session_len = request.session.len;
        gate.entered.set(testing.io);
        gate.release.waitTimeout(testing.io, seconds(15)) catch return null;
        if (gate.fail) return null;
        return StubStarter.start(&gate.stub, request);
    }
};

fn seconds(count: i64) std.Io.Timeout {
    return .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(count) } };
}

// no reference test: grep -Ei 'concurrent.*launch|blocked.*start|start.*another client' src/host
// The reference starts the child inline too (src/host/runner.odin:95-100).
test "host: runner launch serves a second client before the starter returns" {
    try launch_with_gate(.concurrent);
}

// reference: src/host/host.odin:419 (no reference test for a starter that returns no child).
test "host: runner launch failure keeps the create error" {
    try launch_with_gate(.failed_create);
}

// no reference test: no queued start failure in src/host/runner.odin:90-119.
test "host: runner launch failure preserves the queued close reply" {
    try launch_with_gate(.failed_close);
}

// no reference test: no pending launch slot in src/host/runner.odin:90-119.
test "host: rejected usage does not reserve a runner launch" {
    try launch_with_gate(.rejected_usage);
}

const LaunchCase = enum { concurrent, failed_create, failed_close, rejected_usage };

fn launch_with_gate(case: LaunchCase) !void {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    const root = try @import("safe_root").create_host_root(gpa, io);
    defer gpa.free(root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch |err|
        std.log.warn("cannot remove host test folder: {t}", .{err});
    const listen_dir = try paths.join(gpa, .native, &.{ root, "l" });
    defer gpa.free(listen_dir);
    const socket_path = try paths.join(gpa, .native, &.{ listen_dir, host.SOCKET_FILE });
    defer gpa.free(socket_path);
    if (case == .failed_close or case == .rejected_usage) {
        const path = try session_module.db_path(gpa, root, SESSION);
        defer gpa.free(path);
        var writer = try session_module.Writer.open(gpa, io, path, SESSION, 1);
        writer.close();
    }
    var gate: LaunchGate = .{ .fail = case == .failed_create or case == .failed_close };
    var ready: Ready = .{};
    var clock: SystemClock = .init(io);
    var code: u8 = 99;
    const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
        .listen_dir = listen_dir,
        .projects = &.{.{ .id = "p", .root = root }},
        .starter = .{ .context = &gate, .vtable = &.{ .start = LaunchGate.start } },
        .clock = clock.clock(),
        .build = "test",
        .ready = Ready.on_ready,
        .ready_context = &ready,
        .pool_threads = 1,
        .provider_usage = case == .rejected_usage,
    }, &code });
    defer {
        gate.release.set(io);
        host.request_stop();
        thread.join();
        host.fd_module.close(gate.stub.runner_fd.load(.acquire));
    }
    try ready.wait(testing.io);

    const initialize = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\"," ++
        "\"params\":{\"protocol_version\":1}}\n";
    var first: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    defer host.fd_module.close(first.fd);
    try first.send(initialize);
    _ = try first.expect("\"result\":");
    try first.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}\n");
    if (case == .rejected_usage) return rejected_usage(&first);
    if (case == .failed_close) return failed_close(&first, &gate, initialize);
    try first.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/create\"," ++
        "\"params\":{\"project\":\"p\"}}\n");
    try gate.entered.waitTimeout(io, seconds(5));
    if (case == .concurrent) {
        var second: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
        defer host.fd_module.close(second.fd);
        try second.send(initialize);
        _ = try second.expect("\"result\":");
        try testing.expectEqual(0, gate.stub.starts.load(.acquire));
        const session = gate.session[0..gate.session_len];
        var request: [256]u8 = undefined;
        const query = "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"participants/list\"," ++
            "\"params\":{{\"session\":\"{s}\"}}}}\n";
        try first.send(try std.mem.print(&request, query, .{session}));
        // This reply fences the preceding request on the same connection.
        try first.send(initialize);
        try testing.expect(std.mem.find(u8, try first.next(), "already initialized") != null);
    }
    gate.release.set(io);
    if (case == .failed_create) {
        try testing.expectEqualStrings(
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32603," ++
                "\"message\":\"the session runner did not start\"," ++
                "\"data\":{\"kind\":\"internal\"}}}",
            try first.next(),
        );
    } else {
        _ = try first.expect("\"id\":2,\"result\":{\"session\":");
        _ = try first.expect("\"id\":3,\"result\":");
    }
}

fn rejected_usage(client: *LineIn) !void {
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"x-ymir/usage\"," ++
        "\"params\":{\"session\":\"" ++ SESSION ++ "\",\"project\":7}}\n");
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32008," ++
            "\"message\":\"no such session in this project\",\"data\":{\"kind\":\"not_found\"}}}",
        try client.next(),
    );
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/unsubscribe\"," ++
        "\"params\":{\"session\":\"" ++ SESSION ++ "\"}}\n");
    const unsubscribed = "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{}}";
    try testing.expectEqualStrings(unsubscribed, try client.next());
}

fn failed_close(client: *LineIn, gate: *LaunchGate, initialize: []const u8) !void {
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/update\"," ++
        "\"params\":{\"session\":\"" ++ SESSION ++ "\",\"title\":\"new\"}}\n");
    try gate.entered.waitTimeout(testing.io, seconds(5));
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"session/close\"," ++
        "\"params\":{\"session\":\"" ++ SESSION ++ "\",\"force\":true}}\n");
    try client.send(initialize);
    try testing.expect(std.mem.find(u8, try client.next(), "already initialized") != null);
    gate.release.set(testing.io);
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":{\"code\":-32008," ++
            "\"message\":\"no such session\",\"data\":{\"kind\":\"not_found\"}}}",
        try client.next(),
    );
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{\"closed\":true}}",
        try client.next(),
    );
}

const ExitSource = enum { stub, child };

fn handshake_and_exit(source: ExitSource) !void {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;

    const base = try @import("safe_root").create_host_root(gpa, io);
    defer gpa.free(base);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch |err|
        std.log.warn("cannot remove host test folder: {t}", .{err});
    const root = try paths.real_path(gpa, io, base);
    defer gpa.free(root);
    const listen_dir = try paths.join(gpa, .native, &.{ root, "l" });
    defer gpa.free(listen_dir);

    // The session file exists, as the runner would have made it.
    {
        const db = try session_module.db_path(gpa, root, SESSION);
        defer gpa.free(db);
        var writer = try session_module.Writer.open(gpa, io, db, SESSION, 1);
        writer.close();
    }

    // The project id as the host resolves it: project.json is made under the root.
    var resolved = try project.resolve(gpa, io, root, true);
    defer resolved.deinit(gpa);

    const gate = if (source == .child)
        host.runners.socket_pair() orelse return error.NoSocketPair
    else
        null;
    defer if (gate) |pair| host.fd_module.close_pair(pair);
    var stub: StubStarter = .{
        .exit_status = if (source == .stub) .{ .code = 7, .signal = 0 } else null,
        .child_gate = if (gate) |pair| pair[1] else null,
    };
    var ready: Ready = .{};
    var system_clock: SystemClock = .init(io);
    var fake_clock: @import("../clock.zig").FakeClock = .{ .wall = 1000 };
    var code: u8 = 99;
    const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
        .listen_dir = listen_dir,
        .projects = &.{.{ .id = &resolved.id, .root = root }},
        .starter = stub.starter(),
        .clock = if (source == .child) fake_clock.clock() else system_clock.clock(),
        .build = "test",
        .ready = Ready.on_ready,
        .ready_context = &ready,
        .pool_threads = 1,
    }, &code });
    var joined = false;
    defer if (!joined) {
        host.request_stop();
        thread.join();
    };
    try ready.wait(testing.io);

    const socket_path = try paths.join(gpa, .native, &.{ listen_dir, host.SOCKET_FILE });
    defer gpa.free(socket_path);
    var client: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    defer host.fd_module.close(client.fd);

    // Before initialize: not_initialized.
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/read\",\"params\":" ++
        "{\"session\":\"s_1\"}}\n");
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32002,\"message\":\"send initialize " ++
            "and initialized first\",\"data\":{\"kind\":\"not_initialized\"}}}",
        try client.next(),
    );

    // initialize: the wire id of the schema and the build id.
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"initialize\",\"params\":" ++
        "{\"protocol_version\":1}}\n");
    const init_reply = try client.next();
    const wire = host.wire_id();
    var wire_buffer: [32]u8 = undefined;
    try testing.expect(std.mem.find(
        u8,
        init_reply,
        try std.mem.print(&wire_buffer, "\"wire\":\"{s}\"", .{&wire}),
    ) != null);
    try testing.expect(std.mem.find(u8, init_reply, "\"build\":\"test\"") != null);
    const queue_capabilities = "\"queue_cancel_images\":true,\"queue_update\":true}";
    try testing.expect(std.mem.find(u8, init_reply, queue_capabilities) != null);
    try testing.expect(std.mem.startsWith(
        u8,
        init_reply,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"protocol_version\":1,",
    ));
    try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");

    // A method the API does not name.
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"nope/never\"}\n");
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":{\"code\":-32601,\"message\":\"nope/never\",\"d" ++
            "ata\":{\"kind\":\"method_not_found\"}}}",
        try client.next(),
    );

    // Subscribe reads session.db and starts no runner.
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"session/subscribe\",\"params\":" ++
        "{\"session\":\"s_1\",\"after_seq\":0,\"snapshot\":\"none\"}}\n");
    const subscribed = try client.expect("\"id\":4,");
    try testing.expect(std.mem.find(u8, subscribed, "\"result\"") != null);
    try testing.expectEqual(@as(u32, 0), stub.starts.load(.acquire));

    // Golden case: the snapshot's project id is the id in project.json.
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":41,\"method\":\"session/subscribe\",\"params\":" ++
        "{\"session\":\"s_1\",\"snapshot\":\"full\"}}\n");
    const snapshot_line = try client.expect("\"id\":41,");
    {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const file_path = try paths.join(
            arena,
            .native,
            &.{ root, ".ymir", "local", project.FILE },
        );
        const file_text = try std.Io.Dir.cwd().readFileAlloc(io, file_path, arena, .limited(4096));
        const file = try codec.decode(
            struct { id: []const u8, version: i64 },
            arena,
            file_text,
            null,
        );
        const Reply = struct { result: struct {
            snapshot: struct { session: struct { project: []const u8 } },
        } };
        const reply = try codec.decode(Reply, arena, snapshot_line, null);
        try testing.expect(file.id.len > 0);
        try testing.expectEqualStrings(file.id, reply.result.snapshot.session.project);
    }
    try testing.expectEqual(@as(u32, 0), stub.starts.load(.acquire));

    // A runner method: the runner starts and gets the request under a host id.
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"commands/list\",\"params\":" ++
        "{\"session\":\"s_1\"}}\n");
    _ = try stub.wait_runner_fd(testing.io);
    var runner: LineIn = .{ .fd = stub.runner_fd.load(.acquire) };
    try testing.expect(runner.fd >= 0);
    defer host.fd_module.close(runner.fd);
    const forwarded = try runner.expect("\"method\":\"commands/list\"");
    const id_start = (std.mem.find(u8, forwarded, "\"id\":") orelse return error.NoId) + 5;
    var id_end = id_start;
    while (id_end < forwarded.len and forwarded[id_end] >= '0' and
        forwarded[id_end] <= '9') id_end += 1;
    var reply_buffer: [128]u8 = undefined;
    try runner.send(try std.mem.print(
        &reply_buffer,
        "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"ok\":1}}}}\n",
        .{forwarded[id_start..id_end]},
    ));
    const answered = try client.expect("\"id\":5,");
    try testing.expect(std.mem.find(u8, answered, "\"result\":{\"ok\":1}") != null);

    // The project had no project.db: the runner's start made it, with the host's bell in it.
    {
        const db_module = @import("../subagent/db.zig");
        const requests = @import("../subagent/requests.zig");
        const store = @import("../store/store.zig");
        const db_path = try paths.project_file(gpa, .native, root, .project_db);
        defer gpa.free(db_path);
        const db_path_z = try gpa.dupeSentinel(u8, db_path, 0);
        defer gpa.free(db_path_z);
        var refusal: store.Refusal = undefined;
        var db = try store.open(.project, db_path_z, .read_write, &refusal);
        defer db.close();
        var ports_buffer: [4]u16 = undefined;
        try testing.expectEqual(
            @as(usize, 1),
            (try db_module.bell_ports(db, requests.SCHEDULER_BELL, &ports_buffer)).len,
        );
        // The app takes a running scheduler from the bell row named "scheduler" with a live pid.
        var statement = try db.prepare("SELECT pid FROM bell WHERE who = 'scheduler'");
        defer statement.finalize();
        try testing.expect(try statement.step());
        try testing.expect(statement.column_int(0) > 0);
    }

    // An ask: the subscriber gets it under "h1"; the first answer reaches the runner with the
    // host's author; a second answer gets conflict.
    try runner.send("{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"request/approval\",\"params\":" ++
        "{\"session\":\"s_1\",\"request\":\"rq\"}}\n");
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":\"h1\",\"method\":\"request/approval\",\"params\":" ++
            "{\"session\":\"s_1\",\"request\":\"rq\"}}",
        try client.expect("request/approval"),
    );
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":\"h1\",\"result\":{\"decision\":\"allow\"}}\n");
    const to_runner = try runner.expect("\"id\":7,");
    try testing.expect(std.mem.startsWith(
        u8,
        to_runner,
        "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"decision\":\"allow\",\"author\":",
    ));
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":\"h1\",\"result\":{\"decision\":\"deny\"}}\n");
    const late = try client.expect("\"id\":\"h1\"");
    try testing.expect(std.mem.find(u8, late, "\"kind\":\"conflict\"") != null);

    try forward_rewrite_and_retry(&client, &runner);
    try open_card_replay(&client, &runner, socket_path);

    // An event line reaches the subscriber byte for byte.
    const event = host.EVENT_PREFIX ++
        "{\"seq\":1,\"type\":\"note\",\"session\":\"s_1\",\"data\":{}}}";
    try runner.send(event ++ "\n");
    try testing.expectEqualStrings(event, try client.expect("\"type\":\"note\""));
    try forward_export(&client, &runner);

    // A view client: forbidden names the least level of the method in data.need.
    var viewer: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    defer host.fd_module.close(viewer.fd);
    try viewer.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":" ++
        "{\"protocol_version\":1,\"level\":\"view\"}}\n");
    try testing.expect(std.mem.find(
        u8,
        try viewer.expect("\"id\":1,"),
        "\"level\":\"view\"",
    ) != null);
    try viewer.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");
    try viewer.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/close\",\"params\":" ++
        "{\"session\":\"s_1\"}}\n");
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32003,\"message\":\"this client may " ++
            "only read the session\",\"data\":{\"kind\":\"forbidden\",\"need\":\"drive\"}}}",
        try viewer.expect("\"id\":2,"),
    );
    try viewer.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"settings/write\",\"params\":" ++
        "{\"session\":\"s_1\",\"scope\":\"project\",\"key\":\"k\",\"value\":1}}\n");
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":{\"code\":-32003,\"message\":\"this client may " ++
            "only read the session\",\"data\":{\"kind\":\"forbidden\",\"need\":\"admin\"}}}",
        try viewer.expect("\"id\":3,"),
    );

    // On runner exit, a pending request fails and the subscriber gets the status notice.
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":90,\"method\":\"session/read\",\"params\":" ++
        "{\"session\":\"s_1\"}}\n");
    _ = try runner.expect("\"method\":\"session/read\"");
    try testing.expectEqual(@as(c_int, 0), c.shutdown(runner.fd, c.SHUT.WR));
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":90,\"error\":{\"code\":-32603,\"message\":" ++
            "\"the session runner exited\",\"data\":{\"kind\":\"internal\"}}}",
        try client.expect("\"id\":90,"),
    );
    // The failed request proves the host saw the socket close while the child was live.
    if (gate) |pair| try testing.expectEqual(0, c.shutdown(pair[0], c.SHUT.WR));
    const status = try client.expect("\"type\":\"status.updated\"");
    const notice = "\"data\":{\"busy\":false,\"status_line\":\"the session runner exited\",";
    switch (source) {
        .stub => {
            const at = std.mem.find(u8, status, "\"data\":") orelse return error.NoStatusData;
            try testing.expectEqualStrings(
                notice ++ "\"x-ymir/exit\":{\"code\":7,\"signal\":0}}}}",
                status[at..],
            );
        },
        .child => {
            try testing.expectEqualStrings(
                "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"session\":\"s_1\"," ++
                    "\"type\":\"status.updated\",\"at\":\"1970-01-01T00:00:01.000Z\"," ++
                    notice ++ "\"x-ymir/exit\":{\"code\":0,\"signal\":0}}}}",
                status,
            );
            try testing.expectEqual(client.len, client.start);
            var poll_fd = [1]c.pollfd{.{ .fd = client.fd, .events = c.POLL.IN, .revents = 0 }};
            // Wait past the exit fallback timer. It must not send the notice again.
            try testing.expectEqual(0, c.poll(&poll_fd, 1, 250));
        },
    }

    host.request_stop();
    thread.join();
    joined = true;
    try testing.expectEqual(@as(u8, 0), code);
}

/// The id of a line the host forwarded to the runner: the digits after "id":.
fn forwarded_id(line: []const u8) ![]const u8 {
    const id_start = (std.mem.find(u8, line, "\"id\":") orelse return error.NoId) + 5;
    var id_end = id_start;
    while (id_end < line.len and line[id_end] >= '0' and line[id_end] <= '9') id_end += 1;
    if (id_end == id_start) return error.NoId;
    return line[id_start..id_end];
}

/// A forwarded request goes out under a host id with the host's author and level in place of
/// the client's; a second request with the same client_request_id gets the first result and
/// does not reach the runner.
fn forward_rewrite_and_retry(client: *LineIn, runner: *LineIn) !void {
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"session/read\",\"params\":" ++
        "{\"session\":\"s_1\",\"author\":{\"id\":\"spoof\"},\"level\":\"admin\"," ++
        "\"client_request_id\":\"q1\"}}\n");
    const forwarded = try runner.expect("\"client_request_id\":\"q1\"");
    const id = try forwarded_id(forwarded);
    try testing.expect(!std.mem.eql(u8, "6", id));
    var prefix_buffer: [192]u8 = undefined;
    try testing.expect(std.mem.startsWith(u8, forwarded, try std.mem.print(
        &prefix_buffer,
        "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"method\":\"session/read\",\"params\":{{\"session\":" ++
            "\"s_1\",\"client_request_id\":\"q1\",\"author\":{{\"id\":\"local:",
        .{id},
    )));
    try testing.expect(std.mem.endsWith(u8, forwarded, ",\"level\":\"drive\"}}"));
    try testing.expect(std.mem.find(u8, forwarded, "spoof") == null);
    try testing.expect(std.mem.find(u8, forwarded, "admin") == null);
    var reply_buffer: [128]u8 = undefined;
    try runner.send(try std.mem.print(
        &reply_buffer,
        "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"ok\":2}}}}\n",
        .{id},
    ));
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":6,\"result\":{\"ok\":2}}",
        try client.expect("\"id\":6,"),
    );
    // The same client_request_id again: the first result, under the new request's id.
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"session/read\",\"params\":" ++
        "{\"session\":\"s_1\",\"client_request_id\":\"q1\"}}\n");
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":8,\"result\":{\"ok\":2}}",
        try client.expect("\"id\":8,"),
    );
    // The runner's next request is a later one: the retry never reached it.
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"session/read\",\"params\":" ++
        "{\"session\":\"s_1\"}}\n");
    const next = try runner.expect("\"method\":\"session/read\"");
    try testing.expect(std.mem.find(u8, next, "client_request_id") == null);
    try runner.send(try std.mem.print(
        &reply_buffer,
        "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"ok\":3}}}}\n",
        .{try forwarded_id(next)},
    ));
    _ = try client.expect("\"id\":9,");
    // A prompt without an answer yet: under a new client_request_id the same text reaches the
    // runner a second time, under the same one it does not, and the first result still counts.
    const start = "\"method\":\"turn/start\",\"params\":{\"session\":\"s_1\"," ++
        "\"input\":{\"text\":\"go\"},\"before\":\"i0\",\"client_request_id\":";
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":40," ++ start ++ "\"p1\"}}\n");
    const stalled = try forwarded_id(
        try runner.expect("\"before\":\"i0\",\"client_request_id\":\"p1\""),
    );
    var stalled_buffer: [32]u8 = undefined;
    const stalled_id = try std.mem.print(&stalled_buffer, "{s}", .{stalled});
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":41," ++ start ++ "\"p2\"}}\n");
    _ = try runner.expect("\"client_request_id\":\"p2\"");
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":42," ++ start ++ "\"p1\"}}\n");
    const refused = try client.expect("\"id\":42,");
    try testing.expect(std.mem.find(u8, refused, "\"kind\":\"conflict\"") != null);
    try runner.send(try std.mem.print(
        &reply_buffer,
        "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"item\":\"i1\"}}}}\n",
        .{stalled_id},
    ));
    _ = try client.expect("\"id\":40,");
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":43," ++ start ++ "\"p1\"}}\n");
    try testing.expect(
        std.mem.find(u8, try client.expect("\"id\":43,"), "\"item\":\"i1\"") != null,
    );
}

// no reference test: session/export is a Zig wire method (00-phases.md:782)
fn forward_export(client: *LineIn, runner: *LineIn) !void {
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":\"export\",\"method\":\"session/export\"," ++
        "\"params\":{\"session\":\"s_1\",\"target\":\"stream\"}}\n");
    const id = try forwarded_id(try runner.expect("\"method\":\"session/export\""));
    var buffer: [256]u8 = undefined;
    inline for (.{
        "{\"text\":\"first\",\"more\":true}",
        "{\"text\":\"last\",\"more\":false}",
        "{\"text\":\"late\",\"more\":false}",
    }, 0..) |result, i| {
        try runner.send(try std.mem.print(
            &buffer,
            "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{s}}}\n",
            .{ id, result },
        ));
        if (i < 2) try testing.expectEqualStrings(
            "{\"jsonrpc\":\"2.0\",\"id\":\"export\",\"result\":" ++ result ++ "}",
            try client.expect("\"id\":\"export\""),
        );
    }
    // The next line from this runner must be the event, not a late export reply.
    try runner.send(host.EVENT_PREFIX ++
        "{\"seq\":2,\"type\":\"note\",\"session\":\"s_1\",\"data\":{}}}\n");
    for (0..LINES_MAX) |_| {
        const line = try client.next();
        try testing.expect(std.mem.find(u8, line, "\"id\":\"export\"") == null);
        if (std.mem.find(u8, line, "\"type\":\"note\"") != null) return;
    }
    return error.NotFound;
}

/// An open card goes to a drive client that subscribes after it was sent; that client's answer
/// reaches the runner under the runner's id, and the first client's late answer conflicts.
fn open_card_replay(client: *LineIn, runner: *LineIn, socket_path: []const u8) !void {
    const card = "{\"jsonrpc\":\"2.0\",\"id\":\"h2\",\"method\":\"request/approval\",\"params\":" ++
        "{\"session\":\"s_1\",\"request\":\"rq2\"}}";
    try runner.send("{\"jsonrpc\":\"2.0\",\"id\":\"r8\",\"method\":\"request/approval\"," ++
        "\"params\":{\"session\":\"s_1\",\"request\":\"rq2\"}}\n");
    try testing.expectEqualStrings(card, try client.expect("request/approval"));
    var other: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    defer host.fd_module.close(other.fd);
    try other.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":" ++
        "{\"protocol_version\":1}}\n");
    _ = try other.expect("\"id\":1,");
    try other.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");
    try other.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/subscribe\",\"params\":" ++
        "{\"session\":\"s_1\",\"snapshot\":\"none\"}}\n");
    _ = try other.expect("\"id\":2,");
    try testing.expectEqualStrings(card, try other.expect("request/approval"));
    try other.send("{\"jsonrpc\":\"2.0\",\"id\":\"h2\",\"result\":{\"decision\":\"deny\"," ++
        "\"author\":{\"id\":\"spoof\"}}}\n");
    const to_runner = try runner.expect("\"id\":\"r8\",");
    try testing.expect(std.mem.startsWith(
        u8,
        to_runner,
        "{\"jsonrpc\":\"2.0\",\"id\":\"r8\",\"result\":{\"decision\":\"deny\",\"author\":" ++
            "{\"id\":\"local:",
    ));
    try testing.expect(std.mem.find(u8, to_runner, "spoof") == null);
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":\"h2\",\"result\":{\"decision\":\"allow\"}}\n");
    const late = try client.expect("\"id\":\"h2\"");
    try testing.expect(std.mem.find(u8, late, "\"kind\":\"conflict\"") != null);
}

/// Sends a request line and returns the reply with id `id`.
fn send_request(
    client: *LineIn,
    buffer: []u8,
    id: u32,
    method: []const u8,
    params: []const u8,
) ![]const u8 {
    try write_request(client, buffer, id, method, params);
    var needle: [32]u8 = undefined;
    return client.expect(try std.mem.print(&needle, "\"id\":{d},", .{id}));
}

fn write_request(
    client: *LineIn,
    buffer: []u8,
    id: u32,
    method: []const u8,
    params: []const u8,
) !void {
    try client.send(try std.mem.print(
        buffer,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}\n",
        .{ id, method, params },
    ));
}

test "host context/compact saves a completed fold before the reply" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const exe = @import("test_options").runner_exe;
    // skip: missing test_options.runner_exe build artifact.
    if (exe.len == 0) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    const safe_root = @import("safe_root");
    const store = @import("../store/store.zig");
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    const root = try safe_root.create(arena, io, null);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch |err|
        std.log.warn("compact test: remove {s}: {t}", .{ root, err });
    const listen_dir = try arena.print("{s}/l", .{root});
    const home = try arena.print("{s}/h", .{root});
    const state = try arena.print("{s}/s", .{root});
    const temp = try arena.print("{s}/t", .{root});
    try safe_root.init_git(gpa, io, root, root);
    try safe_root.require(gpa, io, .{ .root = root, .project = root, .paths = &.{
        listen_dir, home, state, temp,
    } });
    for ([_][]const u8{ home, state, temp }) |path| try std.Io.Dir.cwd().createDirPath(io, path);
    const db_path = try session_module.db_path(arena, root, SESSION);
    {
        var writer = try session_module.Writer.open(gpa, io, db_path, SESSION, 1);
        writer.close();
        var refusal: store.Refusal = .{};
        var db = try store.open(.session, db_path, .read_write, &refusal);
        defer db.close();
        try store.ensure(db, @import("../store/schema.zig").in_place.agent_message, &refusal);
        var messages: @import("../runner/message_log.zig") = .{ .db = db };
        const log = messages.log();
        const old = "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"OLD-CONTEXT\"}]}";
        const kept =
            "{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"KEPT-ANSWER\"}]}";
        try testing.expectEqual(@as(?i64, 1), log.append_fn.?(log.context, 1, old, 0));
        try testing.expectEqual(@as(?i64, 2), log.append_fn.?(log.context, 1, kept, 0));
    }
    var resolved = try project.resolve(gpa, io, root, true);
    defer resolved.deinit(gpa);
    const fake = @import("../providers/fake.zig");
    const replies = [_]fake.Reply{
        .{ .script = .{ .text = "FOLD-RECEIPT" } },
        .{ .script = .{ .text = "done" } },
    };
    var provider = try fake.Server.init(io, 0, &replies);
    defer provider.deinit(io, gpa);
    var serving = try io.concurrent(fake.Server.serve, .{ &provider, io, gpa });
    defer serving.cancel(io) catch |err| std.log.debug("fake provider: {t}", .{err});
    var url: [64]u8 = undefined;
    var starter: @import("runners.zig").ProcessStarter = .{
        .exe = try std.Io.Dir.cwd().realPathFileAlloc(io, exe, arena),
        .log_dir = root,
        .state = state,
        .env = &.{
            try arena.print("HOME={s}", .{home}),
            try arena.print("TMPDIR={s}", .{temp}),
            try arena.print("YMIR_PROVIDER_FAKE_URL={s}", .{provider.url(&url)}),
            try arena.print("YMIR_PROC_HARNESS={d}", .{c.getpid()}),
            "YMIR_PROVIDER_FAKE_MODELS=m",
            "YMIR_MODEL=fake/m",
            "PATH=/usr/bin:/bin",
        },
    };
    var ready: Ready = .{};
    var clock: SystemClock = .init(io);
    var code: u8 = 99;
    var joined = false;
    const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
        .listen_dir = listen_dir,
        .projects = &.{.{ .id = &resolved.id, .root = root }},
        .starter = starter.starter(),
        .clock = clock.clock(),
        .build = "test",
        .ready = Ready.on_ready,
        .ready_context = &ready,
        .pool_threads = 1,
    }, &code });
    defer if (!joined) {
        host.request_stop();
        thread.join();
    };
    try ready.wait(testing.io);
    const socket_path = try arena.print("{s}/{s}", .{ listen_dir, host.SOCKET_FILE });
    var client: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    defer host.fd_module.close(client.fd);
    var buffer: [1024]u8 = undefined;
    _ = try result_of(try send_request(&client, &buffer, 1, "initialize", "{\"protocol_version\":1}"));
    try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");
    _ = try result_of(try send_request(&client, &buffer, 2, "context/compact", "{\"session\":\"s_1\"}"));
    try expect_saved_compact(db_path);
    _ = try result_of(try send_request(&client, &buffer, 3, "session/subscribe", "{\"session\":\"s_1\",\"snapshot\":\"none\"}"));
    _ = try result_of(try send_request(&client, &buffer, 4, "turn/start", "{\"session\":\"s_1\",\"input\":{\"text\":\"NEXT-TURN\"}}"));
    _ = try client.expect("\"type\":\"turn.completed\"");
    host.request_stop();
    thread.join();
    joined = true;
    try testing.expectEqual(0, code);
    try serving.await(io);
    try testing.expectEqual(2, provider.bodies.items.len);
    try testing.expect(std.mem.find(u8, provider.bodies.items[0], "OLD-CONTEXT") != null);
    const next = provider.bodies.items[1];
    try testing.expect(std.mem.find(u8, next, "FOLD-RECEIPT") != null);
    try testing.expect(std.mem.find(u8, next, "KEPT-ANSWER") != null);
    try testing.expect(std.mem.find(u8, next, "NEXT-TURN") != null);
    // The note quotes the task; the old message itself is gone.
    try testing.expect(std.mem.find(u8, next, "Task (verbatim): OLD-CONTEXT\\n") != null);
    try testing.expectEqual(1, std.mem.count(u8, next, "OLD-CONTEXT"));
}

/// One project and home folder for hosts with the real runner binary.
const PromptFixture = struct {
    arena: std.mem.Allocator,
    root: []const u8,
    listen_dir: []const u8,
    id: *const [32]u8,
    starter: *@import("runners.zig").ProcessStarter,

    /// Starts a host, gives `turns` turns to the session and stops the host. After the first
    /// turn `between` replaces the user's text. `notice`: the session
    /// shows the approval notice, once.
    fn turns(
        fixture: *const PromptFixture,
        session: []const u8,
        between: ?[]const u8,
        notice: bool,
    ) !void {
        const arena = fixture.arena;
        const io = testing.io;
        const db_path = try session_module.db_path(arena, fixture.root, session);
        std.Io.Dir.cwd().access(io, db_path, .{}) catch {
            var writer = try session_module.Writer.open(testing.allocator, io, db_path, session, 1);
            writer.close();
        };
        var ready: Ready = .{};
        var clock: SystemClock = .init(io);
        var code: u8 = 99;
        var joined = false;
        const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
            .listen_dir = fixture.listen_dir,
            .projects = &.{.{ .id = fixture.id, .root = fixture.root }},
            .starter = fixture.starter.starter(),
            .clock = clock.clock(),
            .build = "test",
            .ready = Ready.on_ready,
            .ready_context = &ready,
            .pool_threads = 1,
        }, &code });
        defer if (!joined) {
            host.request_stop();
            thread.join();
        };
        try ready.wait(io);
        const socket = try arena.print("{s}/{s}", .{ fixture.listen_dir, host.SOCKET_FILE });
        var client: LineIn = .{ .fd = try unix_socket.connect(socket) };
        defer host.fd_module.close(client.fd);
        var buffer: [1024]u8 = undefined;
        const hello = "{\"protocol_version\":1}";
        _ = try result_of(try send_request(&client, &buffer, 1, "initialize", hello));
        try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");
        const watch = try arena.print("{{\"session\":\"{s}\",\"snapshot\":\"none\"}}", .{session});
        _ = try result_of(try send_request(&client, &buffer, 2, "session/subscribe", watch));
        const start = try arena.print(
            "{{\"session\":\"{s}\",\"input\":{{\"text\":\"GO\"}}}}",
            .{session},
        );
        _ = try result_of(try send_request(&client, &buffer, 3, "turn/start", start));
        _ = try client.expect("\"type\":\"turn.completed\"");
        if (between) |data| {
            try fixture.put("h", data);
            _ = try result_of(try send_request(&client, &buffer, 4, "turn/start", start));
            _ = try client.expect("\"type\":\"turn.completed\"");
        }
        host.request_stop();
        thread.join();
        joined = true;
        try testing.expectEqual(0, code);
        var db = try @import("../store/sqlite.zig").Db.open(db_path, .read_only);
        defer db.close();
        var item = try db.prepare("SELECT count(*) FROM item WHERE kind = 'notice' " ++
            "AND instr(data, 'ymir-server prompts trust --root') > 0");
        defer item.finalize();
        try testing.expect(try item.step());
        try testing.expectEqual(@intFromBool(notice), item.column_int(0));
    }

    /// Writes the role text of the user (`h`) or the project (`.`).
    fn put(fixture: *const PromptFixture, folder: []const u8, role: []const u8) !void {
        const io = testing.io;
        const dir = try fixture.arena.print("{s}/{s}/.ymir/prompts", .{ fixture.root, folder });
        try std.Io.Dir.cwd().createDirPath(io, dir);
        try std.Io.Dir.cwd().writeFile(io, .{
            .sub_path = try fixture.arena.print("{s}/system.zon", .{dir}),
            .data = try fixture.arena.print(".{{ .role_main = \"{s}\" }}", .{role}),
        });
    }
};

test "host prompts: a session keeps its texts over a restart; project files need approval" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const exe = @import("test_options").runner_exe;
    // skip: missing test_options.runner_exe build artifact.
    if (exe.len == 0) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    const safe_root = @import("safe_root");
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    const root = try safe_root.create(arena, io, null);
    const cwd = std.Io.Dir.cwd();
    defer cwd.deleteTree(io, root) catch |err|
        std.log.warn("prompts test: remove {s}: {t}", .{ root, err });
    const listen_dir = try arena.print("{s}/l", .{root});
    const home = try arena.print("{s}/h", .{root});
    const state = try arena.print("{s}/s", .{root});
    const temp = try arena.print("{s}/t", .{root});
    try safe_root.init_git(gpa, io, root, root);
    try safe_root.require(gpa, io, .{ .root = root, .project = root, .paths = &.{
        listen_dir, home, state, temp,
    } });
    for ([_][]const u8{ home, state, temp }) |path| try cwd.createDirPath(io, path);
    var resolved = try project.resolve(gpa, io, root, true);
    defer resolved.deinit(gpa);
    const fake = @import("../providers/fake.zig");
    const replies: [7]fake.Reply = @splat(.{ .script = .{ .text = "done" } });
    var provider = try fake.Server.init(io, 0, &replies);
    defer provider.deinit(io, gpa);
    var serving = try io.concurrent(fake.Server.serve, .{ &provider, io, gpa });
    defer serving.cancel(io) catch |err| std.log.debug("fake provider: {t}", .{err});
    var url: [64]u8 = undefined;
    const runner_exe = try cwd.realPathFileAlloc(io, exe, arena);
    var starter: @import("runners.zig").ProcessStarter = .{
        .exe = runner_exe,
        .log_dir = root,
        .state = state,
        .env = &.{
            try arena.print("HOME={s}", .{home}),
            try arena.print("TMPDIR={s}", .{temp}),
            try arena.print("YMIR_PROVIDER_FAKE_URL={s}", .{provider.url(&url)}),
            try arena.print("YMIR_PROC_HARNESS={d}", .{c.getpid()}),
            "YMIR_PROVIDER_FAKE_MODELS=m",
            "YMIR_MODEL=fake/m",
            "YMIR_KEEPWARM=0",
            "PATH=/usr/bin:/bin",
        },
    };
    const fixture: PromptFixture = .{
        .arena = arena,
        .root = root,
        .listen_dir = listen_dir,
        .id = &resolved.id,
        .starter = &starter,
    };
    try fixture.put("h", "USER-ONE");
    try fixture.turns("s_1", "USER-TWO", false);
    try fixture.turns("s_1", null, false);
    try fixture.turns("s_2", null, false);

    try fixture.put(".", "PROJECT-ONE");
    try fixture.turns("s_3", null, true);
    const trusted = try safe_root.run_isolated(gpa, io, .{
        .root = root,
        .home = home,
        .tmp = temp,
        .state_dir = state,
    }, .{
        .argv = &.{ runner_exe, "prompts", "trust", "--root", root, "--state", state },
    });
    defer gpa.free(trusted.stdout);
    defer gpa.free(trusted.stderr);
    try testing.expect(trusted.term.eql(.success));
    try fixture.turns("s_4", null, false);
    try fixture.put(".", "PROJECT-TWO");
    try fixture.turns("s_5", null, true);
    try serving.await(io);

    const wanted = [_][]const u8{
        "USER-ONE", "USER-ONE", "USER-ONE", "USER-TWO", "USER-TWO", "PROJECT-ONE", "USER-TWO",
    };
    try testing.expectEqual(wanted.len, provider.bodies.items.len);
    const all = [_][]const u8{ "USER-ONE", "USER-TWO", "PROJECT-ONE", "PROJECT-TWO" };
    for (wanted, provider.bodies.items) |text, body| for (all) |other| {
        const found = std.mem.find(u8, body, other) != null;
        try testing.expectEqual(std.mem.eql(u8, text, other), found);
    };
}

test "host codemode approval: streamed write runs once and denial suppresses later cards" {
    try codemode_approval(null, .deny);
}

test "host codemode approval: write and edit ask when only reads start early" {
    try codemode_approval("reads", .deny);
}

test "host codemode approval: Stop ends the script and closes the open card" {
    try codemode_approval(null, .stop);
}

const ApprovalScenario = enum { deny, stop };

fn codemode_approval(stream_mode: ?[]const u8, scenario: ApprovalScenario) !void {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const exe = @import("test_options").runner_exe;
    // skip: missing test_options.runner_exe build artifact.
    if (exe.len == 0) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    const safe_root = @import("safe_root");
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    const root = try safe_root.create(arena, io, null);
    const cwd = std.Io.Dir.cwd();
    defer cwd.deleteTree(io, root) catch |err|
        std.log.warn("approval test: remove {s}: {t}", .{ root, err });
    const listen_dir = try arena.print("{s}/l", .{root});
    const home = try arena.print("{s}/h", .{root});
    const state = try arena.print("{s}/s", .{root});
    const temp = try arena.print("{s}/t", .{root});
    try safe_root.init_git(gpa, io, root, root);
    try safe_root.require(gpa, io, .{ .root = root, .project = root, .paths = &.{
        listen_dir, home, state, temp,
    } });
    for ([_][]const u8{ home, state, temp }) |path| try cwd.createDirPath(io, path);
    const db_path = try session_module.db_path(arena, root, SESSION);
    var writer = try session_module.Writer.open(gpa, io, db_path, SESSION, 1);
    writer.close();
    var resolved = try project.resolve(gpa, io, root, true);
    defer resolved.deinit(gpa);
    const script =
        \\write{path='out.txt', content='written'}
        \\text('AFTER-WRITE')
        \\text(write{path='.git/approval-test', content='blocked', expect='any'})
        \\local function do_edit() edit{path='out.txt', line=1, replace='changed'} end
        \\assert(not pcall(do_edit))
        \\for i=1,2 do
        \\  text(edit{path='out.txt', line=1, replace='changed', expect='any'})
        \\end
        \\text('AFTER-RETRIES')
        \\do_edit()
        \\text('AFTER-EDIT')
    ;
    const fake = @import("../providers/fake.zig");
    const replies = [_]fake.Reply{
        .{ .script = .{ .tool = script, .tool_name = "codemode", .tool_arg = "code" } },
        .{ .script = .{ .text = "DONE" } },
    };
    var provider = try fake.Server.init(io, 0, &replies);
    defer provider.deinit(io, gpa);
    var serving = try io.concurrent(fake.Server.serve, .{ &provider, io, gpa });
    defer serving.cancel(io) catch |err| std.log.debug("fake provider: {t}", .{err});
    try cwd.writeFile(io, .{
        .sub_path = try arena.print("{s}/settings.json", .{state}),
        .data = try std.json.Stringify.valueAlloc(arena, .{
            .policy_enabled = "on",
            .codemode_stream = stream_mode,
        }, .{ .emit_null_optional_fields = false }),
    });
    var url: [64]u8 = undefined;
    // The host names itself the owner of its runners: the runner is hosted, not standalone.
    var owner_buffer: [lifeline.IDENT_BYTES_MAX]u8 = undefined;
    const owner = (lifeline.self(io) orelse return error.SkipZigTest).write(&owner_buffer);
    var starter: @import("runners.zig").ProcessStarter = .{
        .exe = try cwd.realPathFileAlloc(io, exe, arena),
        .log_dir = root,
        .state = state,
        .env = &.{
            try arena.print("HOME={s}", .{home}),
            try arena.print("TMPDIR={s}", .{temp}),
            try arena.print("{s}={s}", .{ lifeline.OWNER_ENV, owner }),
            try arena.print("YMIR_STATE_DIR={s}", .{state}),
            try arena.print("YMIR_PROVIDER_FAKE_URL={s}", .{provider.url(&url)}),
            try arena.print("YMIR_PROC_HARNESS={d}", .{c.getpid()}),
            "YMIR_PROVIDER_FAKE_MODELS=m",
            "YMIR_MODEL=fake/m",
            "YMIR_SECURITY=ask",
            "YMIR_KEEPWARM=0",
            "PATH=/usr/bin:/bin",
        },
    };
    try receive_codemode_approval(arena, root, listen_dir, &resolved.id, &starter, scenario);
    if (scenario == .stop) {
        serving.cancel(io) catch |err| switch (err) {
            error.Canceled => {},
            else => return err,
        };
        try testing.expectEqual(1, provider.bodies.items.len);
        return;
    }
    try serving.await(io);
    try testing.expectEqual(2, provider.bodies.items.len);
    const next = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        provider.bodies.items[1],
        .{},
    );
    const messages = next.object.get("messages").?.array.items;
    const result = messages[messages.len - 1].object.get("content").?.string;
    try testing.expect(std.mem.find(u8, result, "AFTER-WRITE") != null);
    try testing.expect(std.mem.find(u8, result, "Blocked by a hard lock: writes to .git/") != null);
    try testing.expect(std.mem.find(u8, result, "AFTER-RETRIES") != null);
    // The two retries after the denial and the last edit give the mode's refusal.
    const refused = "Blocked by ymir's ask mode (the user did not allow it).";
    try testing.expect(std.mem.find(
        u8,
        result,
        "\n" ++ refused ++ "\n" ++ refused ++ "\nAFTER-RETRIES\n\n[tool error: edit]\n" ++
            refused ++ "\nsummary: call 8 failed (line 10): edit out.txt;",
    ) != null);
    try testing.expect(std.mem.find(u8, result, "the user denied it") == null);
    try testing.expect(std.mem.find(u8, result, "AFTER-EDIT") == null);
}

// no reference test: git -C odin/ymir grep '"result"' a0301b53d -- 'src/**/*_test.odin'
// has no read of an image on the wire; the expected item result is the reference host's wire
// item for the same read (probe in .ymir/local/runs/yw_73488cb3531e0adc/handoff.md).
test "host read: an image read's item result names the file; a binary read's result stays empty" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const exe = @import("test_options").runner_exe;
    // skip: missing test_options.runner_exe build artifact.
    if (exe.len == 0) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    const safe_root = @import("safe_root");
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    const root = try safe_root.create(arena, io, null);
    const cwd = std.Io.Dir.cwd();
    defer cwd.deleteTree(io, root) catch |err|
        std.log.warn("read test: remove {s}: {t}", .{ root, err });
    const listen_dir = try arena.print("{s}/l", .{root});
    const home = try arena.print("{s}/h", .{root});
    const state = try arena.print("{s}/s", .{root});
    const temp = try arena.print("{s}/t", .{root});
    try safe_root.init_git(gpa, io, root, root);
    try safe_root.require(gpa, io, .{ .root = root, .project = root, .paths = &.{
        listen_dir, home, state, temp,
    } });
    for ([_][]const u8{ home, state, temp }) |path| try cwd.createDirPath(io, path);
    const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR";
    try cwd.writeFile(io, .{ .sub_path = try arena.print("{s}/shot.png", .{root}), .data = png });
    const binary = try arena.print("{s}/bin.dat", .{root});
    try cwd.writeFile(io, .{ .sub_path = binary, .data = "a\x00b" });
    const db_path = try session_module.db_path(arena, root, SESSION);
    var writer = try session_module.Writer.open(gpa, io, db_path, SESSION, 1);
    writer.close();
    var resolved = try project.resolve(gpa, io, root, true);
    defer resolved.deinit(gpa);
    const fake = @import("../providers/fake.zig");
    var calls: [2][]const u8 = undefined;
    for (&calls, [_][]const u8{ "shot.png", "bin.dat" }) |*call, path| {
        var stream: std.Io.Writer.Allocating = .init(arena);
        const script: fake.Script = .{ .tool = path, .tool_name = "read", .tool_arg = "path" };
        try fake.write_script(&stream.writer, script, false);
        call.* = stream.written();
    }
    const replies = [_]fake.Reply{
        .{ .recorded = calls[0] },
        .{ .script = .{ .text = "DONE" } },
        .{ .recorded = calls[1] },
        .{ .script = .{ .text = "DONE" } },
    };
    var provider = try fake.Server.init(io, 0, &replies);
    defer provider.deinit(io, gpa);
    var serving = try io.concurrent(fake.Server.serve, .{ &provider, io, gpa });
    defer serving.cancel(io) catch |err| std.log.debug("fake provider: {t}", .{err});
    var url: [64]u8 = undefined;
    var starter: @import("runners.zig").ProcessStarter = .{
        .exe = try cwd.realPathFileAlloc(io, exe, arena),
        .log_dir = root,
        .state = state,
        .env = &.{
            try arena.print("HOME={s}", .{home}),
            try arena.print("TMPDIR={s}", .{temp}),
            try arena.print("YMIR_STATE_DIR={s}", .{state}),
            try arena.print("YMIR_PROVIDER_FAKE_URL={s}", .{provider.url(&url)}),
            try arena.print("YMIR_PROC_HARNESS={d}", .{c.getpid()}),
            "YMIR_PROVIDER_FAKE_MODELS=m",
            "YMIR_MODEL=fake/m",
            "YMIR_TOOLS=all",
            "YMIR_KEEPWARM=0",
            "PATH=/usr/bin:/bin",
        },
    };
    const items = try receive_reads(arena, root, listen_dir, &resolved.id, &starter);
    try serving.await(io);
    // The reference host's item result for a read of an image: the three details. The key
    // order is not compared: the reference writes the keys sorted for every tool.
    const event = try std.json.parseFromSliceLeaky(std.json.Value, arena, items[0], .{});
    const item = event.object.get("params").?.object.get("data").?.object;
    try testing.expectEqualStrings("completed", item.get("status").?.string);
    const result = item.get("data").?.object.get("result").?.object;
    try testing.expectEqual(3, result.count());
    try testing.expectEqual(16, result.get("bytes").?.integer);
    try testing.expectEqualStrings("image/png", result.get("mime").?.string);
    const real_root = try cwd.realPathFileAlloc(io, root, arena);
    const shot = try arena.print("{s}/shot.png", .{real_root});
    try testing.expectEqualStrings(shot, result.get("image").?.string);
    // A binary read fails as before: no details on its item.
    try testing.expect(std.mem.find(u8, items[1], "\"result\":{}") != null);
    try testing.expect(std.mem.find(u8, items[1], "\"status\":\"failed\"") != null);
}

/// The completed read items of two turns, one read each, through the host's socket.
fn receive_reads(
    arena: std.mem.Allocator,
    root: []const u8,
    listen_dir: []const u8,
    id: *const [project.ID_LEN]u8,
    starter: *@import("runners.zig").ProcessStarter,
) ![2][]const u8 {
    var ready: Ready = .{};
    var clock: SystemClock = .init(testing.io);
    var code: u8 = 99;
    const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
        .listen_dir = listen_dir,
        .projects = &.{.{ .id = id, .root = root }},
        .starter = starter.starter(),
        .clock = clock.clock(),
        .build = "test",
        .ready = Ready.on_ready,
        .ready_context = &ready,
        .pool_threads = 1,
    }, &code });
    defer {
        host.request_stop();
        thread.join();
        testing.expectEqual(0, code) catch |err| std.log.err("read test host: {t}", .{err});
    }
    try ready.wait(testing.io);
    const socket = try arena.print("{s}/{s}", .{ listen_dir, host.SOCKET_FILE });
    var client: LineIn = .{ .fd = try unix_socket.connect(socket) };
    defer host.fd_module.close(client.fd);
    var buffer: [512]u8 = undefined;
    const initialize = "{\"protocol_version\":1}";
    _ = try result_of(try send_request(&client, &buffer, 1, "initialize", initialize));
    try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");
    const subscribe = "{\"session\":\"s_1\",\"snapshot\":\"none\"}";
    _ = try result_of(try send_request(&client, &buffer, 2, "session/subscribe", subscribe));
    var items: [2][]const u8 = undefined;
    const lines_max = 256;
    for (&items, 0..) |*item, turn| {
        const input = "{\"session\":\"s_1\",\"input\":{\"text\":\"Read the file\"}}";
        const request: u32 = @intCast(3 + turn);
        _ = try result_of(try send_request(&client, &buffer, request, "turn/start", input));
        var found: ?[]const u8 = null;
        for (0..lines_max) |_| {
            const line = try client.next();
            if (std.mem.find(u8, line, "\"type\":\"item.completed\"") != null and
                std.mem.find(u8, line, "\"tool\":\"read\"") != null)
                found = try arena.dupe(u8, line);
            if (std.mem.find(u8, line, "\"type\":\"turn.completed\"") != null) break;
        }
        item.* = found orelse return error.NotFound;
    }
    return items;
}

fn receive_codemode_approval(
    arena: std.mem.Allocator,
    root: []const u8,
    listen_dir: []const u8,
    id: *const [project.ID_LEN]u8,
    starter: *@import("runners.zig").ProcessStarter,
    scenario: ApprovalScenario,
) !void {
    var ready: Ready = .{};
    var clock: SystemClock = .init(testing.io);
    var code: u8 = 99;
    const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
        .listen_dir = listen_dir,
        .projects = &.{.{ .id = id, .root = root }},
        .starter = starter.starter(),
        .clock = clock.clock(),
        .build = "test",
        .ready = Ready.on_ready,
        .ready_context = &ready,
        .pool_threads = 1,
    }, &code });
    defer {
        host.request_stop();
        thread.join();
        testing.expectEqual(0, code) catch |err| std.log.err("approval test host: {t}", .{err});
    }
    try ready.wait(testing.io);
    const socket = try arena.print("{s}/{s}", .{ listen_dir, host.SOCKET_FILE });
    var client: LineIn = .{ .fd = try unix_socket.connect(socket) };
    defer host.fd_module.close(client.fd);
    var buffer: [512]u8 = undefined;
    const initialize = "{\"protocol_version\":1}";
    _ = try result_of(try send_request(&client, &buffer, 1, "initialize", initialize));
    try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");
    const subscribe = "{\"session\":\"s_1\",\"snapshot\":\"none\"}";
    _ = try result_of(try send_request(&client, &buffer, 2, "session/subscribe", subscribe));
    const input = "{\"session\":\"s_1\",\"input\":{\"text\":\"Run the approval check\"}}";
    _ = try result_of(try send_request(&client, &buffer, 3, "turn/start", input));
    const path = try arena.print("{s}/out.txt", .{root});
    const cwd = std.Io.Dir.cwd();
    var receiver: ApprovalReceiver = .{ .client = &client };
    const write = try receiver.card(arena, "Allow write?");
    try testing.expectError(error.FileNotFound, cwd.access(testing.io, path, .{}));
    if (scenario == .stop) {
        try receiver.interrupt(arena, &buffer, write.request);
        const stale = try receiver.answer(&buffer, 5, write.request, .once, false);
        try testing.expect(std.mem.find(u8, stale, "the request is resolved") != null);
        try testing.expectEqual(0, receiver.writes);
        try testing.expectError(error.FileNotFound, cwd.access(testing.io, path, .{}));
        return;
    }
    _ = try result_of(try receiver.answer(&buffer, 4, write.request, .once, true));
    const edit = try receiver.card(arena, "Allow edit?");
    try testing.expect(!std.mem.eql(u8, write.request, edit.request));
    const stale = try receiver.answer(&buffer, 5, write.request, .once, false);
    try testing.expect(std.mem.find(u8, stale, "the request is resolved") != null);
    const before = try cwd.readFileAlloc(testing.io, path, arena, .limited(64));
    try testing.expectEqualStrings("written", before);
    _ = try result_of(try receiver.answer(&buffer, 6, edit.request, .deny, false));
    _ = try receiver.expect("\"type\":\"turn.completed\"", false);
    try testing.expectEqual(1, receiver.writes);
    const after = try cwd.readFileAlloc(testing.io, path, arena, .limited(64));
    try testing.expectEqualStrings(before, after);
    const locked_path = try arena.print("{s}/.git/approval-test", .{root});
    try testing.expectError(error.FileNotFound, cwd.access(testing.io, locked_path, .{}));
}

/// The client side of the approval tests: every line passes `next`, which counts the completed
/// writes and fails on a card where none may come.
const ApprovalReceiver = struct {
    client: *LineIn,
    writes: u32 = 0,

    const Card = struct { request: []const u8 };
    const APPROVAL = "\"method\":\"request/approval\"";
    const LINES_MAX_RECEIVER = 256;

    fn next(receiver: *ApprovalReceiver, allow_card: bool) ![]const u8 {
        const line = try receiver.client.next();
        if (!allow_card) try testing.expect(std.mem.find(u8, line, APPROVAL) == null);
        if (std.mem.find(u8, line, "\"type\":\"item.completed\"") != null and
            std.mem.find(u8, line, "\"kind\":\"tool_call\"") != null and
            std.mem.find(u8, line, "\"tool\":\"write\"") != null and
            std.mem.find(u8, line, "\"status\":\"completed\"") != null)
        {
            receiver.writes += 1;
        }
        return line;
    }

    fn expect(receiver: *ApprovalReceiver, needle: []const u8, allow_card: bool) ![]const u8 {
        for (0..LINES_MAX_RECEIVER) |_| {
            const line = try receiver.next(allow_card);
            if (std.mem.find(u8, line, needle) != null) return line;
        }
        return error.NotFound;
    }

    fn card(receiver: *ApprovalReceiver, arena: std.mem.Allocator, title: []const u8) !Card {
        const line = try receiver.expect(APPROVAL, true);
        const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{});
        const params = value.object.get("params").?.object;
        try testing.expectEqualStrings(title, params.get("title").?.string);
        try testing.expectEqualStrings("tool", params.get("kind").?.string);
        const message = params.get("message") orelse return error.TestUnexpectedResult;
        try testing.expect(std.mem.find(u8, message.string, "out.txt") != null);
        return .{ .request = try arena.dupe(u8, params.get("request").?.string) };
    }

    fn answer(
        receiver: *ApprovalReceiver,
        buffer: []u8,
        id: u32,
        request: []const u8,
        decision: protocol.ApprovalDecision,
        allow_card: bool,
    ) ![]const u8 {
        var params: [256]u8 = undefined;
        const json = try std.mem.print(
            &params,
            "{{\"session\":\"s_1\",\"request\":\"{s}\",\"decision\":\"{t}\"}}",
            .{ request, decision },
        );
        try write_request(receiver.client, buffer, id, "request/respond", json);
        var needle: [32]u8 = undefined;
        return receiver.expect(try std.mem.print(&needle, "\"id\":{d},", .{id}), allow_card);
    }

    /// Stop while the card is open: the card resolves as cancelled and the turn ends interrupted.
    fn interrupt(
        receiver: *ApprovalReceiver,
        arena: std.mem.Allocator,
        buffer: []u8,
        request: []const u8,
    ) !void {
        try write_request(receiver.client, buffer, 4, "turn/interrupt", "{\"session\":\"s_1\"}");
        var resolved = false;
        var completed = false;
        var replied = false;
        for (0..LINES_MAX_RECEIVER) |_| {
            const line = try receiver.next(false);
            if (std.mem.find(u8, line, "\"type\":\"request.resolved\"") != null) {
                const event = try std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{});
                const data = event.object.get("params").?.object.get("data").?.object;
                try testing.expectEqualStrings(request, data.get("request").?.string);
                try testing.expectEqualStrings("cancel", data.get("decision").?.string);
                resolved = true;
            } else if (std.mem.find(u8, line, "\"type\":\"turn.completed\"") != null) {
                try testing.expect(std.mem.find(u8, line, "\"status\":\"interrupted\"") != null);
                completed = true;
            } else if (std.mem.find(u8, line, "\"id\":4,") != null) {
                _ = try result_of(line);
                replied = true;
            }
            if (resolved and completed and replied) return;
        }
        return error.NotFound;
    }
};

test "host subagents: an omitted model uses the parent's model at the provider and in stats" {
    try expect_subagent_model(.session_file);
}

test "host subagents: start_subagent inherits the one-shot model override" {
    try expect_subagent_model(.one_shot);
}

test "host subagents: --state without YMIR_STATE_DIR gives subagent that state root" {
    try expect_subagent_model(.state_flag);
}

test "host subagents: settings refuse a subagent id before and after a model pick and restart" {
    try expect_subagent_model(.subagent_pick);
}

/// state_flag: as session_file, but the state root comes from the host's `--state` only.
const SubagentModelInput = enum { session_file, one_shot, state_flag, subagent_pick };

const SubagentModelError = @import("safe_root").Error || project.Error || paths.Error ||
    session_module.OpenError || @import("../store/store.zig").OpenError ||
    @import("../subagent/db.zig").Error || @import("../providers/fake.zig").Server.ServeError ||
    std.Io.Dir.CreateDirPathError || std.Io.Dir.WriteFileError || std.Io.Dir.ReadFileAllocError ||
    std.Io.Dir.RealPathFileAllocError || std.Io.net.Ip4Address.ParseError ||
    std.Io.net.IpAddress.ListenError || std.Thread.SpawnError || std.Io.ConcurrentError ||
    unix_socket.ConnectError || std.json.ParseError(std.json.Scanner) ||
    error{
        SkipZigTest,
        TestExpectedEqual,
        TestExpectedError,
        TestUnexpectedError,
        TestUnexpectedResult,
        Timeout,
        Closed,
        NotFound,
        NoResult,
        NoSpaceLeft,
    };

fn expect_subagent_model(input: SubagentModelInput) SubagentModelError!void {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const exe = @import("test_options").runner_exe;
    // skip: missing test_options.runner_exe build artifact.
    if (exe.len == 0) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    const safe_root = @import("safe_root");
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    const root = try safe_root.create(arena, io, null);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch |err|
        std.log.warn("subagent model test: remove {s}: {t}", .{ root, err });
    const listen_dir = try arena.print("{s}/l", .{root});
    const home = try arena.print("{s}/h", .{root});
    const state = try arena.print("{s}/s", .{root});
    const temp = try arena.print("{s}/t", .{root});
    const stats_path = try arena.print("{s}/stats.jsonl", .{root});
    try safe_root.init_git(gpa, io, root, root);
    try safe_root.require(gpa, io, .{ .root = root, .project = root, .paths = &.{
        listen_dir, home, state, temp, stats_path,
    } });
    for ([_][]const u8{ home, state, temp }) |path| try std.Io.Dir.cwd().createDirPath(io, path);
    if (input == .one_shot) {
        const git = @import("../subagent/git_exec.zig").git;
        const config = try git(arena, io, root, &.{ "config", "core.hooksPath", "/dev/null" });
        try testing.expect(config != null);
        const commit = try git(arena, io, root, &.{
            "-c",     "user.name=test", "-c",            "user.email=t@t",
            "commit", "--no-gpg-sign",  "--allow-empty", "-mseed",
        });
        try testing.expect(commit != null);
    }
    var resolved = try project.resolve(gpa, io, root, true);
    defer resolved.deinit(gpa);
    const parent_db = try session_module.db_path(arena, root, SESSION);
    {
        var writer = try session_module.Writer.open(gpa, io, parent_db, SESSION, 1);
        writer.close();
    }
    const parent_folder = std.fs.path.dirname(parent_db).?;
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = try arena.print("{s}/settings.json", .{parent_folder}),
        .data = switch (input) {
            .subagent_pick => "{}",
            .session_file,
            .state_flag,
            => "{\"model\":\"loopback/m-variant\",\"thinking\":\"high\"}",
            .one_shot => "{\"thinking\":\"high\"}",
        },
    });
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = try arena.print("{s}/settings.json", .{state}),
        .data = "{\"thinking\":\"low\"}",
    });

    const fake = @import("../providers/fake.zig");
    // A model starts an agent through a workflow only.
    const script =
        \\workflow.start{code=[[local c = subagent.code{task='Check the receiver',
        \\    name='Receiver check', accept={'receiver checked'}, query_skip='No files are needed',
        \\    worktree=false}
        \\return wait{runs={c.run}}]]}
        \\return wait{mail=true, seconds=15}
    ;
    const direct_script =
        \\workflow.start{code=[[local c = subagent.code{task='Check the receiver',
        \\    name='Receiver check', accept={'receiver checked'}, query_skip='No files are needed',
        \\    worktree=true}
        \\return wait{runs={c.run}}]]}
        \\return wait{mail=true, seconds=15}
    ;
    const exe_path = try std.Io.Dir.cwd().realPathFileAlloc(io, exe, arena);
    // state_flag: a bash call of the session and a script it starts print the state root they
    // see, before the subagent starts.
    const seen_lua = try arena.print("{s}/seen.lua", .{root});
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = seen_lua,
        .data = "text(env.get(\"YMIR_STATE_DIR\") or \"unset\")\n",
    });
    const seen_bash = try arena.print("{s}/seen-bash", .{root});
    const seen_script = try arena.print("{s}/seen-script", .{root});
    const state_script = try arena.print(
        \\run{{cmd=[[printf %s "${{YMIR_STATE_DIR-unset}}" > '{s}'
        \\'{s}' script '{s}' > '{s}']]}}
        \\{s}
    , .{ seen_bash, exe_path, seen_lua, seen_script, script });
    const replies = [_]fake.Reply{
        .{ .script = .{
            .tool = switch (input) {
                .session_file, .subagent_pick => script,
                .state_flag => state_script,
                .one_shot => direct_script,
            },
            .tool_name = "codemode",
            .tool_arg = "code",
        } },
        .{ .script = .{
            .tool = "done{status='pass', summary='Subagent finished', " ++
                "checks={{cmd='true', exit=0}}}",
            .tool_name = "codemode",
            .tool_arg = "code",
        } },
        .{ .script = .{ .text = "Parent finished" } },
    };
    const pick_replies = [_]fake.Reply{
        .{ .script = .{ .tool = "return 1", .tool_name = "codemode", .tool_arg = "code" } },
        .hang,
        .{ .script = .{ .text = "Subagent finished" } },
    };
    const responses = if (input == .subagent_pick) &pick_replies else &replies;
    var provider = try fake.Server.init(io, 0, responses);
    defer provider.deinit(io, gpa);
    var url: [64]u8 = undefined;
    const endpoint = provider.url(&url);
    const state_env: []const []const u8 = switch (input) {
        .session_file,
        .one_shot,
        .subagent_pick,
        => &.{try arena.print("YMIR_STATE_DIR={s}", .{state})},
        .state_flag => &.{},
    };
    const base_env: []const []const u8 = &.{
        try arena.print("HOME={s}", .{home}),
        try arena.print("TMPDIR={s}", .{temp}),
        try arena.print("YMIR_RUN_STATS={s}", .{stats_path}),
        try arena.print("YMIR_PROVIDER_LOOPBACK_URL={s}", .{endpoint}),
        try arena.print("YMIR_PROVIDER_FAKE_URL={s}", .{endpoint}),
        try arena.print("YMIR_PROC_HARNESS={d}", .{c.getpid()}),
        "YMIR_PROVIDER_LOOPBACK_KEY=receiver-key",
        "YMIR_PROVIDER_LOOPBACK_MODELS=m-variant,m-picked",
        "YMIR_SUBAGENTS={\"subagent\":{\"thinking\":\"high\"}}",
        "YMIR_KEEPWARM=0",
        "PATH=/usr/bin:/bin",
    };
    const extra_env: []const []const u8 = switch (input) {
        .session_file, .state_flag => &.{ "YMIR_TOOLS=all", "YMIR_MODEL=fake/m-default" },
        .one_shot, .subagent_pick => &.{"YMIR_TOOLS=codemode"},
    };
    const env = try std.mem.concat(arena, []const u8, &.{ state_env, base_env, extra_env });
    var starter: @import("runners.zig").ProcessStarter = .{
        .exe = exe_path,
        .log_dir = root,
        .state = state,
        .env = env,
    };
    var ready: Ready = .{};
    var clock: SystemClock = .init(io);
    var code: u8 = 99;
    const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
        .listen_dir = listen_dir,
        .projects = &.{.{ .id = &resolved.id, .root = root }},
        .starter = starter.starter(),
        .subagent_exe = starter.exe,
        .subagent_env = env,
        .state_dir = if (input == .state_flag) state else "",
        .clock = clock.clock(),
        .build = "test",
        .ready = Ready.on_ready,
        .ready_context = &ready,
        .pool_threads = 1,
    }, &code });
    var joined = false;
    defer if (!joined) {
        host.request_stop();
        thread.join();
    };
    try ready.wait(testing.io);
    const socket = try arena.print("{s}/{s}", .{ listen_dir, host.SOCKET_FILE });
    var client: LineIn = .{ .fd = try unix_socket.connect(socket) };
    defer host.fd_module.close(client.fd);
    var buffer: [1024]u8 = undefined;
    _ = try result_of(try send_request(&client, &buffer, 1, "initialize", "{\"protocol_version\":1}"));
    try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");
    if (input == .subagent_pick) {
        try expect_pick_restart(arena, root, &client, &provider);
        return;
    }
    var serving = try io.concurrent(fake.Server.serve, .{ &provider, io, gpa });
    defer serving.cancel(io) catch |err| std.log.debug("fake provider: {t}", .{err});
    const subscribe_params = "{\"session\":\"s_1\",\"snapshot\":\"none\"}";
    _ = try result_of(try send_request(&client, &buffer, 2, "session/subscribe", subscribe_params));
    if (input == .one_shot) {
        // The one-shot client writes --model to the new session over this route.
        const model_params = "{\"session\":\"s_1\",\"scope\":\"session\",\"key\":\"model\"," ++
            "\"value\":\"loopback/m-variant\"}";
        _ = try result_of(try send_request(&client, &buffer, 3, "settings/write", model_params));
    }
    const start_params = "{\"session\":\"s_1\",\"input\":{\"text\":\"Start the receiver check\"}}";
    _ = try result_of(try send_request(&client, &buffer, 4, "turn/start", start_params));
    _ = try client.expect("\"type\":\"turn.completed\"");
    try serving.await(io);
    host.request_stop();
    thread.join();
    joined = true;
    try testing.expectEqual(0, code);

    try testing.expectEqual(3, provider.bodies.items.len);
    for (provider.bodies.items, provider.routes.items) |body, route| {
        const request = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
        try testing.expectEqualStrings("m-variant", request.object.get("model").?.string);
        try testing.expectEqualStrings("Bearer receiver-key", route.authorization);
        try testing.expect(request.object.get("reasoning_effort") == null);
    }
    try testing.expect(std.mem.find(u8, provider.bodies.items[1], "Check the receiver") != null);

    const store = @import("../store/store.zig");
    var refusal: store.Refusal = .{};
    const project_db = try arena.printSentinel("{s}/.ymir/local/project.db", .{root}, 0);
    var db = try store.open(.project, project_db, .read_only, &refusal);
    defer db.close();
    // The workflow has a run of its own; the agent it started has the task.
    const runs = try @import("../subagent/db.zig").run_load(db, arena, false);
    try testing.expectEqual(2, runs.len);
    const run = for (runs) |row| {
        if (std.mem.eql(u8, row.name, "Receiver check")) break row;
    } else return error.NotFound;
    try testing.expectEqualStrings("loopback/m-variant", run.model);
    if (input == .one_shot) try testing.expect(run.worktree);
    const run_folder = try paths.run_file(arena, .native, root, .run, run.id);
    const subagent_db = try paths.join(arena, .native, &.{ run_folder, "session.db" });
    try expect_subagent_model_stats(arena, stats_path, parent_db, subagent_db);
    if (input == .state_flag) {
        const limit: std.Io.Limit = .limited(4096);
        const bash_saw = try std.Io.Dir.cwd().readFileAlloc(io, seen_bash, arena, limit);
        try testing.expectEqualStrings(state, bash_saw);
        const script_saw = try std.Io.Dir.cwd().readFileAlloc(io, seen_script, arena, limit);
        try testing.expectEqualStrings(state, std.mem.trimEnd(u8, script_saw, "\n"));
    }
    // No runner, and no program a runner started, fell back to the home's state root.
    const home_state = try arena.print("{s}/.ymir", .{home});
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, home_state, .{}));
}

fn expect_pick_restart(
    arena: std.mem.Allocator,
    root: []const u8,
    client: *LineIn,
    provider: *@import("../providers/fake.zig").Server,
) SubagentModelError!void {
    const fake = @import("../providers/fake.zig");
    const store = @import("../store/store.zig");
    const requests = @import("../subagent/requests.zig");
    const db_module = @import("../subagent/db.zig");
    const Bell = @import("../subagent/bell.zig");
    const io = testing.io;
    var buffer: [1024]u8 = undefined;
    _ = try result_of(try send_request(
        client,
        &buffer,
        2,
        "session/subscribe",
        "{\"session\":\"s_1\",\"snapshot\":\"none\"}",
    ));
    const started = try result_of(try send_request(client, &buffer, 4, "subagents/start",
        \\{"session":"s_1","task":"Check the receiver","model":"loopback/m-variant"}
    ));
    const run = try std.json.parseFromSliceLeaky(struct { session: []const u8 }, arena, started, .{
        .allocate = .alloc_always,
    });
    const params = try std.json.Stringify.valueAlloc(arena, run, .{});
    // Leave the first request waiting at the provider until the scheduler accepts the pick.
    var fd = [1]c.pollfd{.{
        .fd = provider.listener.socket.handle,
        .events = c.POLL.IN,
        .revents = 0,
    }};
    if (c.poll(&fd, 1, WAIT_MS) <= 0) return error.Timeout;
    try expect_subagent_settings_refused(arena, client, run.session);
    var refusal: store.Refusal = .{};
    const path = try arena.printSentinel("{s}/.ymir/local/project.db", .{root}, 0);
    var db = try store.open(.project, path, .read_write, &refusal);
    defer db.close();
    var sup_bell = try Bell.open(io);
    defer sup_bell.close(io);
    try db_module.bell_put(db, sup_bell.port(), "sup:s_1", @intCast(c.getpid()));
    const call = try requests.send(db, arena, "sup:s_1", .{
        .kind = .model,
        .id = run.session,
        .model = "loopback/m-picked",
    }, 1);
    var ports_buf: [4]u16 = undefined;
    const sched_ports = try db_module.bell_ports(db, requests.SCHEDULER_BELL, &ports_buf);
    for (sched_ports) |port| sup_bell.ring(io, port);
    const bell_waits_max = 32;
    for (0..bell_waits_max) |_| {
        if (try db_module.reply_take(db, arena, call)) |mail| {
            try testing.expect((try requests.parse_reply(arena, mail.text)).ok);
            break;
        }
        try wait_bell(&sup_bell);
    } else return error.Timeout;
    try expect_subagent_settings_refused(arena, client, run.session);
    var serving = try io.concurrent(fake.Server.serve, .{ provider, io, testing.allocator });
    defer serving.cancel(io) catch |err| std.log.debug("fake provider: {t}", .{err});
    try provider.hanging.waitTimeout(io, .{ .duration = .{
        .raw = .fromMilliseconds(WAIT_MS),
        .clock = .awake,
    } });
    _ = try result_of(try send_request(client, &buffer, 8, "subagents/pause", params));
    var id: u32 = 100;
    try list_until_run(client, &buffer, &id, run.session, "sleeping");
    _ = try result_of(try send_request(client, &buffer, 9, "subagents/resume", params));
    try serving.await(io);
    try expect_subagent_settings_refused(arena, client, run.session);
    try testing.expectEqual(3, provider.bodies.items.len);
    const expected = [_][]const u8{ "m-variant", "m-picked", "m-picked" };
    for (provider.bodies.items, expected) |body, model| {
        const request = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
        const field = request.object.get("model") orelse return error.NotFound;
        try testing.expectEqualStrings(model, field.string);
    }
}

fn expect_subagent_settings_refused(
    arena: std.mem.Allocator,
    client: *LineIn,
    run: []const u8,
) SubagentModelError!void {
    var buffer: [512]u8 = undefined;
    const read = try std.json.Stringify.valueAlloc(arena, .{
        .session = run,
        .scope = "session",
        .keys = &.{"model"},
    }, .{});
    const write = try std.json.Stringify.valueAlloc(arena, .{
        .session = run,
        .scope = "session",
        .key = "model",
        .value = "loopback/m-variant",
    }, .{});
    const expected = "{\"jsonrpc\":\"2.0\",\"id\":7,\"error\":{\"code\":-32008," ++
        "\"message\":\"no such session\",\"data\":{\"kind\":\"not_found\"}}}";
    const got_read = try send_request(client, &buffer, 7, "settings/read", read);
    try testing.expectEqualStrings(expected, got_read);
    const got_write = try send_request(client, &buffer, 7, "settings/write", write);
    try testing.expectEqualStrings(expected, got_write);
}

fn expect_subagent_model_stats(
    arena: std.mem.Allocator,
    stats_path: []const u8,
    parent_db: []const u8,
    subagent_db: []const u8,
) !void {
    const data = try std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        stats_path,
        arena,
        .limited(64 * 1024),
    );
    var counts: [2][2]u32 = @splat(@splat(0));
    var lines = std.mem.tokenizeScalar(u8, data, '\n');
    while (lines.next()) |line| {
        const row = try std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{});
        try testing.expectEqualStrings("loopback/m-variant", row.object.get("model").?.string);
        const session = row.object.get("session").?.string;
        const session_index: u1 = if (std.mem.eql(u8, session, parent_db)) 0 else index: {
            try testing.expectEqualStrings(subagent_db, session);
            break :index 1;
        };
        const kind = row.object.get("type").?.string;
        const kind_index: u1 = if (std.mem.eql(u8, kind, "call_stats")) 0 else index: {
            try testing.expectEqualStrings("run_stats", kind);
            break :index 1;
        };
        counts[session_index][kind_index] += 1;
    }
    // The subagent's notice can start another parent turn before the host stops.
    try testing.expect(counts[0][0] >= 2);
    try testing.expect(counts[0][1] >= 1);
    try testing.expectEqualDeep([2]u32{ 1, 1 }, counts[1]);
}

fn expect_saved_compact(db_path: [:0]const u8) !void {
    const sqlite = @import("../store/sqlite.zig");
    var db = try sqlite.Db.open(db_path, .read_only);
    defer db.close();
    var item = try db.prepare("SELECT count(*) FROM item WHERE kind = 'compaction' " ++
        "AND json_extract(data, '$.status') = 'completed' " ++
        "AND instr(json_extract(data, '$.data.summary'), 'FOLD-RECEIPT') > 0");
    defer item.finalize();
    try testing.expect(try item.step());
    try testing.expectEqual(1, item.column_int(0));
    var note = try db.prepare("SELECT count(*) FROM agent_message " ++
        "WHERE json_extract(data, '$.ymirFoldKeep') = 2 AND instr(data, 'FOLD-RECEIPT') > 0");
    defer note.finalize();
    try testing.expect(try note.step());
    try testing.expectEqual(1, note.column_int(0));
}

/// The `result` of a reply, as its JSON text.
fn result_of(reply: []const u8) ![]const u8 {
    const key = "\"result\":";
    const start = (std.mem.find(u8, reply, key) orelse return error.NoResult) + key.len;
    return reply[start .. reply.len - 1];
}

const ROUTE_MANIFEST = "{\"id\":\"claude-route\",\"version\":\"1\",\"contract\":1," ++
    "\"experimental\":true,\"runtime\":\"lua\",\"entry\":\"plugin.lua\",\"roles\":\"server\"}";
/// A provider plugin with the claude-subscription strategy (runner/claude_test.zig).
const ROUTE_ENTRY =
    \\return function(operation, input)
    \\  if operation == "register" then
    \\    return ymir.json.encode(ymir.json.array({
    \\      {kind = "provider", id = "claude-subscription", wire = "anthropic",
    \\       base = "https://api.anthropic.com", credential_strategy = "claude-subscription",
    \\       override = true}}))
    \\  end
    \\  error("no operation " .. operation)
    \\end
;

/// The value of an `x-ymir/plugin/*` reply: the plugins of `Host.inspect`.
fn plugins_value(arena: std.mem.Allocator, reply: []const u8) ![]const u8 {
    const decoded = try codec.decode(protocol.XResult, arena, try result_of(reply), null);
    return decoded.value.json;
}

/// Settings > Plugins with no session: the list, then the CLI's install, trust and enable
/// through the wire; the enabled provider plugin adds its row to Settings > Providers.
// no reference test: the reference GUI runs plugin_host in process
// (src/gui/app_plugin_runtime.odin:147-213); git grep -n plugin a0301b53d -- 'src/*_test.odin'
// finds no wire route for install, trust or enable (decision
// plugin-manager-ui-install-from-a-folder-or-file-enable-each-p).
fn plugins_with_no_session(
    arena: std.mem.Allocator,
    io: std.Io,
    client: *LineIn,
    view: *LineIn,
    project_id: []const u8,
    temp: []const u8,
) !void {
    const cwd: std.Io.Dir = .cwd();
    const source = try arena.print("{s}/claude-route", .{temp});
    try cwd.createDirPath(io, source);
    const manifest = try arena.print("{s}/plugin.json", .{source});
    try cwd.writeFile(io, .{ .sub_path = manifest, .data = ROUTE_MANIFEST });
    const entry = try arena.print("{s}/plugin.lua", .{source});
    try cwd.writeFile(io, .{ .sub_path = entry, .data = ROUTE_ENTRY });
    var line: [16 * 1024]u8 = undefined;
    const read = try arena.print("{{\"session\":\"\",\"project\":\"{s}\"}}", .{project_id});
    const empty = try send_request(view, &line, 60, "x-ymir/plugin/inspect", read);
    try testing.expect(std.mem.find(u8, try plugins_value(arena, empty), "\"plugins\":[]") != null);
    const install = try arena.print(
        "{{\"session\":\"\",\"project\":\"{s}\",\"action\":\"install\",\"plugin\":\"{s}\"}}",
        .{ project_id, source },
    );
    // Trust is the user's: a view client changes no consent.
    const denied = try send_request(view, &line, 61, "x-ymir/plugin/set", install);
    try testing.expect(std.mem.find(u8, denied, "\"need\":\"admin\"") != null);
    const installed = try plugins_value(
        arena,
        try send_request(client, &line, 62, "x-ymir/plugin/set", install),
    );
    try testing.expect(std.mem.find(u8, installed, "\"id\":\"claude-route\"") != null);
    try testing.expect(std.mem.find(u8, installed, "\"trusted\":false,\"enabled\":false") != null);
    const set_format = "{{\"session\":\"\",\"project\":\"{s}\",\"action\":\"{s}\"," ++
        "\"plugin\":\"claude-route\"}}";
    const early = try arena.print(set_format, .{ project_id, "enable" });
    const refused = try send_request(client, &line, 63, "x-ymir/plugin/set", early);
    try testing.expect(std.mem.find(
        u8,
        refused,
        "plugin enable: enable needs the trust of the current plugin content",
    ) != null);
    const trust = try arena.print(set_format, .{ project_id, "trust" });
    const trusted = try plugins_value(
        arena,
        try send_request(client, &line, 64, "x-ymir/plugin/set", trust),
    );
    try testing.expect(std.mem.find(u8, trusted, "\"trusted\":true,\"enabled\":false") != null);
    const enabled = try plugins_value(
        arena,
        try send_request(client, &line, 65, "x-ymir/plugin/set", early),
    );
    try testing.expect(std.mem.find(u8, enabled, "\"trusted\":true,\"enabled\":true") != null);
    const providers = try send_request(view, &line, 66, "x-ymir/providers/list", read);
    const listed_json = try result_of(providers);
    const listed = try codec.decode(protocol.XProvidersResult, arena, listed_json, null);
    var found = false;
    for (listed.providers) |provider| {
        if (std.mem.eql(u8, provider.id, "claude-subscription")) found = true;
    }
    try testing.expect(found);
    const disable = try arena.print(set_format, .{ project_id, "disable" });
    const disabled = try plugins_value(
        arena,
        try send_request(client, &line, 67, "x-ymir/plugin/set", disable),
    );
    try testing.expect(std.mem.find(u8, disabled, "\"trusted\":true,\"enabled\":false") != null);
}

test "host: pre-session project settings and catalog before create" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const exe = @import("test_options").runner_exe;
    // skip: missing test_options.runner_exe build artifact.
    if (exe.len == 0) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    const safe_root = @import("safe_root");
    var storage: std.heap.ArenaAllocator = .init(gpa);
    defer storage.deinit();
    const arena = storage.allocator();
    const root = try safe_root.create(arena, io, null);
    const cwd: std.Io.Dir = .cwd();
    defer cwd.deleteTree(io, root) catch |err|
        std.log.warn("project settings test: remove {s}: {t}", .{ root, err });
    const listen_dir = try arena.print("{s}/l", .{root});
    const home = try arena.print("{s}/h", .{root});
    const state = try arena.print("{s}/s", .{root});
    const temp = try arena.print("{s}/t", .{root});
    try safe_root.init_git(gpa, io, root, root);
    try safe_root.require(gpa, io, .{ .root = root, .project = root, .paths = &.{
        listen_dir, home, state, temp,
    } });
    for ([_][]const u8{ home, state, temp }) |path| try cwd.createDirPath(io, path);
    var resolved = try project.resolve(gpa, io, root, true);
    defer resolved.deinit(gpa);
    const global = try arena.print("{s}/settings.json", .{state});
    const shared = try paths.project_file(arena, .native, root, .shared_settings);
    const local = try paths.project_file(arena, .native, root, .local_settings);
    const env: []const []const u8 = &.{
        try arena.print("HOME={s}", .{home}),
        try arena.print("TMPDIR={s}", .{temp}),
        try arena.print("YMIR_PROC_HARNESS={d}", .{c.getpid()}),
        "PATH=/usr/bin:/bin",
        "YMIR_PROVIDER_FIXTURE_URL=http://127.0.0.1:1",
        "YMIR_PROVIDER_FIXTURE_MODELS=draft,other",
    };
    var starter: @import("runners.zig").ProcessStarter = .{
        .exe = try cwd.realPathFileAlloc(io, exe, arena),
        .log_dir = root,
        .state = state,
        .env = env,
    };
    var ready: Ready = .{};
    var clock: SystemClock = .init(io);
    var code: u8 = 99;
    const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
        .listen_dir = listen_dir,
        .projects = &.{.{ .id = &resolved.id, .root = root }},
        .starter = starter.starter(),
        .clock = clock.clock(),
        .build = "test",
        .state_root = state,
        .settings_file = global,
        .subagent_env = env,
        .ready = Ready.on_ready,
        .ready_context = &ready,
        .pool_threads = 1,
    }, &code });
    defer {
        host.request_stop();
        thread.join();
    }
    try ready.wait(testing.io);
    const socket_path = try arena.print("{s}/{s}", .{ listen_dir, host.SOCKET_FILE });
    var client: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    defer host.fd_module.close(client.fd);
    var view: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    defer host.fd_module.close(view.fd);
    var line: [1024]u8 = undefined;
    const init = "{\"protocol_version\":1}";
    _ = try result_of(try send_request(&client, &line, 1, "initialize", init));
    _ = try result_of(try send_request(
        &view,
        &line,
        1,
        "initialize",
        "{\"protocol_version\":1,\"level\":\"view\"}",
    ));
    try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");
    try view.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");

    const read = try arena.print(
        "{{\"session\":\"\",\"project\":\"{s}\",\"keys\":[\"mode\",\"sandbox\"]}}",
        .{&resolved.id},
    );
    const save = try arena.print(
        "{{\"session\":\"\",\"root\":\"{s}\",\"scope\":\"project\",\"key\":\"mode\"," ++
            "\"value\":\"read-only\"}}",
        .{root},
    );
    const defaults = try send_request(&view, &line, 2, "settings/read", read);
    try expect_setting(arena, defaults, "mode", "\"auto\"", .default);
    try expect_setting(arena, defaults, "sandbox", "\"off\"", .default);
    const denied = try send_request(&view, &line, 3, "settings/write", save);
    try testing.expect(std.mem.find(u8, denied, "\"need\":\"admin\"") != null);
    try testing.expectError(error.FileNotFound, cwd.statFile(io, local, .{}));

    try cwd.writeFile(io, .{ .sub_path = shared, .data = "{\"mode\":\"ask\"}" });
    try cwd.writeFile(io, .{ .sub_path = local, .data = "{\"keep\":true}" });
    const from_shared = try send_request(&client, &line, 5, "settings/read", read);
    try expect_setting(arena, from_shared, "mode", "\"ask\"", .project_shared);
    const saved = try send_request(&client, &line, 6, "settings/write", save);
    try testing.expectEqualStrings("{\"rev\":0,\"seq\":0}", try result_of(saved));
    const stored = try cwd.readFileAlloc(io, local, arena, .limited(1024));
    try testing.expect(std.mem.find(u8, stored, "\"keep\": true") != null);
    const updated = try send_request(&view, &line, 7, "settings/read", read);
    try expect_setting(arena, updated, "mode", "\"read-only\"", .project);
    try expect_setting(arena, updated, "sandbox", "\"off\"", .default);
    const draft_read = try arena.print(
        "{{\"session\":\"\",\"project\":\"{s}\",\"keys\":[\"model\",\"thinking\"]}}",
        .{&resolved.id},
    );
    const catalog = try send_request(&view, &line, 8, "model/list", draft_read);
    const models = try codec.decode(protocol.ModelListResult, arena, try result_of(catalog), null);
    var found = false;
    for (models.models) |model| {
        try testing.expect(!std.mem.eql(u8, model.provider, "claude-subscription"));
        try testing.expect(!std.mem.eql(u8, model.provider, "openai-chatgpt"));
        if (std.mem.eql(u8, model.provider, "fixture") and std.mem.eql(u8, model.id, "draft")) {
            found = true;
        }
    }
    try testing.expect(found);
    // no reference test: the reference GUI reads its env file in process
    // (src/gui/app_providers.odin:286-309); git grep -n providers a0301b53d -- 'src/*_test.odin'
    // finds no wire route. Settings > Providers fills with no session: the host answers.
    var providers_line: [16 * 1024]u8 = undefined;
    const providers_read = try arena.print(
        "{{\"session\":\"\",\"project\":\"{s}\"}}",
        .{&resolved.id},
    );
    const listed = try send_request(
        &view,
        &providers_line,
        50,
        "x-ymir/providers/list",
        providers_read,
    );
    // reference: src/agent/envfile.odin:23 (a0301b53d): with no YMIR_ENV_FILE, the env file is
    // HOME/.ymir/env, whatever the state folder is.
    const env_path = try arena.print("{s}/.ymir/env", .{home});
    const before = try codec.decode(protocol.XProvidersResult, arena, try result_of(listed), null);
    try testing.expectEqualStrings(env_path, before.env_file);
    try testing.expectEqualStrings("anthropic", before.providers[0].id);
    try testing.expectEqualStrings("Anthropic", before.providers[0].name);
    try testing.expectEqual(protocol.XKeySource.none, before.providers[0].key);
    const key_save = try arena.print(
        "{{\"session\":\"\",\"project\":\"{s}\",\"provider\":\"anthropic\",\"key\":\"sk-test\"}}",
        .{&resolved.id},
    );
    // A test build sends no key to a real provider: the check has no answer, so the key of a
    // provider with a check is refused and not saved.
    // reference: src/gui/app_providers.odin:451-456
    const refused_key =
        try send_request(&client, &providers_line, 51, "x-ymir/providers/key", key_save);
    try testing.expect(std.mem.find(
        u8,
        refused_key,
        "\"message\":\"The provider refused it (000)\"",
    ) != null);
    try testing.expect(before.providers[0].verify);
    const zai_save = try arena.print(
        "{{\"session\":\"\",\"project\":\"{s}\",\"provider\":\"zai\",\"key\":\"zai-test\"}}",
        .{&resolved.id},
    );
    const keyed = try send_request(&client, &providers_line, 52, "x-ymir/providers/key", zai_save);
    const after = try codec.decode(protocol.XProvidersResult, arena, try result_of(keyed), null);
    try testing.expectEqual(protocol.XKeySource.none, after.providers[0].key);
    try testing.expectEqualStrings(
        "Saved (this provider has nothing ymir can check it with)",
        after.message,
    );
    const env_text = try cwd.readFileAlloc(io, env_path, arena, .limited(4096));
    try testing.expect(std.mem.find(u8, env_text, "ANTHROPIC_API_KEY") == null);
    try testing.expect(std.mem.find(u8, env_text, "ZAI_API_KEY=zai-test") != null);
    try plugins_with_no_session(arena, io, &client, &view, &resolved.id, temp);
    const draft_save = try arena.print(
        "{{\"session\":\"\",\"project\":\"{s}\",\"scope\":\"project\",\"values\":{{" ++
            "\"model\":\"fixture/draft\",\"thinking\":\"high\"}}}}",
        .{&resolved.id},
    );
    const saved_draft = try send_request(&client, &line, 9, "settings/write", draft_save);
    try testing.expectEqualStrings("{\"rev\":0,\"seq\":0}", try result_of(saved_draft));
    const draft = try send_request(&view, &line, 10, "settings/read", draft_read);
    try expect_setting(arena, draft, "model", "\"fixture/draft\"", .project);
    try expect_setting(arena, draft, "thinking", "\"high\"", .project);
    const project_params = try arena.print("{{\"project\":\"{s}\"}}", .{&resolved.id});
    const empty = try send_request(&client, &line, 11, "project/sessions", project_params);
    try testing.expectEqualStrings("{}", try result_of(empty));

    const created = try send_request(&client, &line, 12, "session/create", project_params);
    const result = try codec.decode(protocol.SessionIdResult, arena, try result_of(created), null);
    const session_id = try arena.dupe(u8, result.session);
    const runner_read = try arena.print(
        "{{\"session\":\"{s}\",\"keys\":[\"mode\",\"sandbox\",\"model\",\"thinking\"]}}",
        .{session_id},
    );
    const on_create = try send_request(&client, &line, 13, "settings/read", runner_read);
    try expect_setting(arena, on_create, "mode", "\"read-only\"", .project);
    try expect_setting(arena, on_create, "sandbox", "\"off\"", .default);
    try expect_setting(arena, on_create, "model", "\"fixture/draft\"", .project);
    try expect_setting(arena, on_create, "thinking", "\"high\"", .project);

    // The client pins its draft in session scope before sending the first turn.
    const pinned = try arena.print(
        "{{\"session\":\"{s}\",\"scope\":\"session\",\"values\":{{" ++
            "\"model\":\"fixture/draft\",\"thinking\":\"high\"}}}}",
        .{session_id},
    );
    _ = try result_of(try send_request(&client, &line, 14, "settings/write", pinned));
    const other = try arena.print(
        "{{\"session\":\"\",\"project\":\"{s}\",\"scope\":\"project\",\"values\":{{" ++
            "\"model\":\"fixture/other\",\"thinking\":\"low\"}}}}",
        .{&resolved.id},
    );
    _ = try result_of(try send_request(&client, &line, 15, "settings/write", other));
    const unchanged = try send_request(&client, &line, 16, "settings/read", runner_read);
    try expect_setting(arena, unchanged, "model", "\"fixture/draft\"", .session);
    try expect_setting(arena, unchanged, "thinking", "\"high\"", .session);
}

/// A host with one project, a Git tree, and no grant of its own; its runners are stubs.
const GrantHost = struct {
    root: []const u8,
    project: []const u8,
    socket_path: []const u8,
    stub: StubStarter = .{},
    ready: Ready = .{},
    clock: SystemClock,
    resolved: project.Resolved,
    thread: std.Thread = undefined,
    code: u8 = 99,

    fn start(grant: *GrantHost, arena: std.mem.Allocator) !void {
        const io = testing.io;
        const safe_root = @import("safe_root");
        const root = try safe_root.create(arena, io, null);
        errdefer std.Io.Dir.cwd().deleteTree(io, root) catch |err|
            std.log.warn("grant host: remove {s}: {t}", .{ root, err });
        const listen_dir = try arena.print("{s}/l", .{root});
        const state = try arena.print("{s}/s", .{root});
        try safe_root.init_git(testing.allocator, io, root, root);
        try safe_root.require(testing.allocator, io, .{ .root = root, .project = root, .paths = &.{
            listen_dir, state,
        } });
        try std.Io.Dir.cwd().createDirPath(io, state);
        grant.* = .{
            .root = root,
            .project = undefined,
            .socket_path = try arena.print("{s}/{s}", .{ listen_dir, host.SOCKET_FILE }),
            .clock = .init(io),
            .resolved = try project.resolve(testing.allocator, io, root, true),
        };
        errdefer grant.resolved.deinit(testing.allocator);
        grant.project = &grant.resolved.id;
        grant.thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
            .listen_dir = listen_dir,
            .projects = &.{.{ .id = &grant.resolved.id, .root = root }},
            .starter = grant.stub.starter(),
            .clock = grant.clock.clock(),
            .build = "test",
            .state_root = state,
            .ready = Ready.on_ready,
            .ready_context = &grant.ready,
            .pool_threads = 1,
        }, &grant.code });
        try grant.ready.wait(testing.io);
    }

    fn stop(grant: *GrantHost) void {
        host.request_stop();
        grant.thread.join();
        grant.resolved.deinit(testing.allocator);
        std.Io.Dir.cwd().deleteTree(testing.io, grant.root) catch |err|
            std.log.warn("grant host: remove {s}: {t}", .{ grant.root, err });
    }
};

// no reference test: host initialize tests have no client build or wire fields.
test "wire: clients can list sessions without matching fingerprints" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var grant: GrantHost = undefined;
    try grant.start(arena);
    defer grant.stop();
    const list_params = try arena.print("{{\"project\":\"{s}\"}}", .{grant.project});

    const init_params = [_][]const u8{
        "{\"protocol_version\":1,\"client_info\":{\"name\":\"client\",\"version\":\"0.1\"}}",
        "{\"protocol_version\":1,\"client_info\":{\"name\":\"client\",\"version\":\"0.1\"}," ++
            "\"build\":\"other-build\",\"wire\":\"0000000000000000\"}",
    };
    for (init_params) |init| {
        var client: LineIn = .{ .fd = try unix_socket.connect(grant.socket_path) };
        defer host.fd_module.close(client.fd);
        var line: [1024]u8 = undefined;
        _ = try result_of(try send_request(&client, &line, 1, "initialize", init));
        try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");
        try testing.expectEqualStrings(
            "{}",
            try result_of(try send_request(&client, &line, 2, "project/sessions", list_params)),
        );
    }
}

fn expect_setting(
    arena: std.mem.Allocator,
    reply: []const u8,
    key: []const u8,
    value: []const u8,
    scope: protocol.SettingLayer,
) !void {
    const result = try codec.decode(protocol.SettingsReadResult, arena, try result_of(reply), null);
    for (result.settings) |setting| {
        if (!std.mem.eql(u8, setting.key, key)) continue;
        try testing.expectEqualStrings(value, setting.value.json);
        try testing.expectEqual(scope, setting.scope);
        return;
    }
    return error.NoSetting;
}

// no reference test: git grep -n 'project/sessions' a0301b53d -- 'src/*test*.odin'
test "host: project/sessions lists the rows of session/create and the runner's activity, newest first, in pages" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;

    var random: [4]u8 = undefined;
    io.random(&random);
    var base_buffer: [64]u8 = undefined;
    const base = try std.mem.print(
        &base_buffer,
        "/tmp/yp_{x:0>8}",
        .{std.mem.readInt(u32, &random, .little)},
    );
    try std.Io.Dir.cwd().createDirPath(io, base);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};
    const root = try paths.real_path(gpa, io, base);
    defer gpa.free(root);
    const listen_dir = try paths.join(gpa, .native, &.{ root, "l" });
    defer gpa.free(listen_dir);
    var resolved = try project.resolve(gpa, io, root, true);
    defer resolved.deinit(gpa);

    var stub: StubStarter = .{};
    var ready: Ready = .{};
    var system_clock: SystemClock = .init(io);
    var code: u8 = 99;
    const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
        .listen_dir = listen_dir,
        .projects = &.{.{ .id = &resolved.id, .root = root }},
        .starter = stub.starter(),
        .clock = system_clock.clock(),
        .build = "test",
        .ready = Ready.on_ready,
        .ready_context = &ready,
        .pool_threads = 1,
    }, &code });
    var joined = false;
    defer if (!joined) {
        host.request_stop();
        thread.join();
    };
    try ready.wait(testing.io);

    const socket_path = try paths.join(gpa, .native, &.{ listen_dir, host.SOCKET_FILE });
    defer gpa.free(socket_path);
    var client: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    defer host.fd_module.close(client.fd);
    var line: [1024]u8 = undefined;
    var params: [512]u8 = undefined;
    _ = try send_request(&client, &line, 1, "initialize", "{\"protocol_version\":1}");
    try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");
    const list_params = try std.mem.print(&params, "{{\"project\":\"{s}\"}}", .{&resolved.id});
    const all_params = try gpa.dupe(u8, list_params);
    defer gpa.free(all_params);

    // No project.db yet: an empty list. An unknown project: not_found.
    try testing.expectEqualStrings(
        "{}",
        try result_of(try send_request(&client, &line, 2, "project/sessions", all_params)),
    );
    const unknown = try send_request(
        &client,
        &line,
        3,
        "project/sessions",
        "{\"project\":\"nope\"}",
    );
    try testing.expect(std.mem.find(u8, unknown, "\"kind\":\"not_found\"") != null);

    // session/create writes the row; the runner is live and no turn runs: idle.
    const created = try send_request(&client, &line, 4, "session/create", all_params);
    const id_key = "\"session\":\"";
    const id_start = (std.mem.find(u8, created, id_key) orelse return error.NoSession) + id_key.len;
    var session_buffer: [18]u8 = undefined;
    @memcpy(&session_buffer, created[id_start..][0..18]);
    const session: []const u8 = &session_buffer;
    _ = try stub.wait_runner_fd(testing.io);
    var runner: LineIn = .{ .fd = stub.runner_fd.load(.acquire) };
    try testing.expect(runner.fd >= 0);
    defer host.fd_module.close(runner.fd);
    {
        const listed = try result_of(try send_request(
            &client,
            &line,
            5,
            "project/sessions",
            all_params,
        ));
        const prefix = try std.mem.print(
            &params,
            "{{\"sessions\":[{{\"id\":\"{s}\",\"title\":\"\",\"last_active\":\"",
            .{session},
        );
        try testing.expect(std.mem.startsWith(u8, listed, prefix));
        try testing.expect(std.mem.endsWith(
            u8,
            listed,
            "Z\",\"status\":\"idle\",\"held\":true,\"lock\":\"held\",\"events\":0}]}",
        ));
    }

    // A turn starts: the list says running until it completes; a title event names it.
    var event: [512]u8 = undefined;
    try runner.send(try std.mem.print(
        &event,
        "{s}{{\"seq\":1,\"session\":\"{s}\",\"type\":\"turn.started\",\"data\":{{}}}}}}\n",
        .{ host.EVENT_PREFIX, session },
    ));
    try sync_runner(&client, &runner, &line, 9, session);
    try expect_listed(&client, &line, 10, all_params, "\"status\":\"running\"");
    try runner.send(try std.mem.print(&event, "{s}{{\"seq\":2,\"session\":\"{s}\",\"type\":\"ses" ++
        "sion.updated\",\"data\":{{\"title\":\"hello\"}}}}}}\n", .{ host.EVENT_PREFIX, session }));
    try runner.send(try std.mem.print(
        &event,
        "{s}{{\"seq\":3,\"session\":\"{s}\",\"type\":\"turn.completed\",\"data\":{{}}}}}}\n",
        .{ host.EVENT_PREFIX, session },
    ));
    try runner.send(try std.mem.print(
        &event,
        "{s}{{\"seq\":4,\"session\":\"{s}\",\"type\":\"item.completed\",\"data\":{{}}}}}}\n",
        .{ host.EVENT_PREFIX, session },
    ));
    try sync_runner(&client, &runner, &line, 99, session);
    try expect_listed(&client, &line, 100, all_params, "\"title\":\"hello\"");
    try expect_listed(&client, &line, 200, all_params, "\"status\":\"idle\"");

    for ([_][]const u8{ "null", "1", "\"false\"" }, 0..) |value, i| {
        const malformed = try std.mem.print(&params, "{{\"session\":\"{s}\",\"force\":{s}}}", .{
            session, value,
        });
        const refused = try send_request(
            &client,
            &line,
            @intCast(290 + i),
            "session/close",
            malformed,
        );
        try testing.expect(std.mem.find(u8, refused, "\"code\":-32602") != null);
    }
    // The runner's end writes its last seq; the end is no activity.
    const closing = try std.mem.print(
        &params,
        "{{\"session\":\"{s}\",\"force\":true}}",
        .{session},
    );
    try testing.expect(std.mem.find(
        u8,
        try send_request(&client, &line, 300, "session/close", closing),
        "\"closed\":true",
    ) != null);
    const store = @import("../store/store.zig");
    const db_path = try paths.project_file(gpa, .native, root, .project_db);
    defer gpa.free(db_path);
    const db_path_z = try gpa.dupeSentinel(u8, db_path, 0);
    defer gpa.free(db_path_z);
    var refusal: store.Refusal = undefined;
    var db = try store.open(.project, db_path_z, .read_write, &refusal);
    defer db.close();
    {
        var statement = try db.prepare("SELECT kind, title, parent, backend, created, last_seq, " ++
            "last_active FROM session WHERE id = ?1");
        defer statement.finalize();
        try statement.bind_text(1, session);
        try testing.expect(try statement.step());
        try testing.expectEqualStrings("user", statement.column_text(0));
        try testing.expectEqualStrings("hello", statement.column_text(1));
        try testing.expectEqualStrings("", statement.column_text(2));
        try testing.expectEqualStrings("ymir", statement.column_text(3));
        try testing.expect(statement.column_int(4) > 0);
        try testing.expectEqual(4, statement.column_int(5));
        try testing.expect(statement.column_int(6) >= statement.column_int(4));
    }

    // Older rows, a side row and a run row; pages of one row go back in time.
    try db.exec(
        \\INSERT INTO session (id, kind, title, parent, created, last_active) VALUES
        \\ ('s_x1', 'user', '', '', 1000, 1000), ('s_x2', 'user', 't2', 's_x1', 2000, 2000),
        \\ ('b_x3', 'user', '', 's_x1', 3000, 3000), ('r_x4', 'run', '', '', 4000, 4000)
    );
    const first = try send_request(&client, &line, 400, "project/sessions", try std.mem.print(
        &params,
        "{{\"project\":\"{s}\",\"limit\":1}}",
        .{&resolved.id},
    ));
    const next_key = "\"next\":\"";
    const next_start = (std.mem.find(
        u8,
        first,
        next_key,
    ) orelse return error.NoNext) + next_key.len;
    const next_end = std.mem.findScalarPos(u8, first, next_start, '"') orelse return error.NoNext;
    var next_buffer: [64]u8 = undefined;
    const next = try std.mem.print(&next_buffer, "{s}", .{first[next_start..next_end]});
    try testing.expect(std.mem.endsWith(u8, next, session));
    try testing.expectEqualStrings(
        "{\"sessions\":[{\"id\":\"s_x2\",\"title\":\"t2\",\"parent\":" ++
            "{\"session\":\"s_x1\",\"item\":\"\"},\"last_active\":\"1970-01-01T00:00:02.000Z\"," ++
            "\"status\":\"idle\",\"events\":0}],\"next\":\"2000:s_x2\"}",
        try result_of(try send_request(&client, &line, 401, "project/sessions", try std.mem.print(
            &params,
            "{{\"project\":\"{s}\",\"limit\":1,\"before\":\"{s}\"}}",
            .{ &resolved.id, next },
        ))),
    );
    try testing.expectEqualStrings(
        "{\"sessions\":[" ++
            "{\"id\":\"s_x1\",\"title\":\"\",\"last_active\":\"1970-01-01T00:00:01.000Z\",\"stat" ++
            "us\":\"idle\",\"events\":0}]}",
        try result_of(try send_request(&client, &line, 402, "project/sessions", try std.mem.print(
            &params,
            "{{\"project\":\"{s}\",\"before\":\"2000:s_x2\",\"limit\":500}}",
            .{&resolved.id},
        ))),
    );

    // A limit under 1 and a cursor that `next` never gives: invalid_params.
    for ([_][]const u8{
        "\"limit\":0",
        "\"limit\":\"2\"",
        "\"before\":\"s_x2\"",
        "\"before\":\"2000:s/x2\"",
    }, 0..) |bad, n| {
        const reply = try send_request(
            &client,
            &line,
            @intCast(500 + n),
            "project/sessions",
            try std.mem.print(&params, "{{\"project\":\"{s}\",{s}}}", .{ &resolved.id, bad }),
        );
        try testing.expect(std.mem.find(u8, reply, "\"kind\":\"invalid_params\"") != null);
    }

    host.request_stop();
    thread.join();
    joined = true;
    try testing.expectEqual(@as(u8, 0), code);
}

test "host: project/sessions populates size_bytes and events" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;

    var random: [4]u8 = undefined;
    io.random(&random);
    var base_buffer: [64]u8 = undefined;
    const base = try std.mem.print(
        &base_buffer,
        "/tmp/yp_{x:0>8}",
        .{std.mem.readInt(u32, &random, .little)},
    );
    try std.Io.Dir.cwd().createDirPath(io, base);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch |err|
        std.log.warn("host test: {s} stays: {t}", .{ base, err });
    const root = try paths.real_path(gpa, io, base);
    defer gpa.free(root);
    const listen_dir = try paths.join(gpa, .native, &.{ root, "l" });
    defer gpa.free(listen_dir);
    var resolved = try project.resolve(gpa, io, root, true);
    defer resolved.deinit(gpa);

    const store = @import("../store/store.zig");
    const db_path = try paths.project_file(gpa, .native, root, .project_db);
    defer gpa.free(db_path);
    const db_path_z = try gpa.dupeSentinel(u8, db_path, 0);
    defer gpa.free(db_path_z);
    if (std.fs.path.dirname(db_path)) |dir| try std.Io.Dir.cwd().createDirPath(io, dir);
    {
        var refusal: store.Refusal = undefined;
        var db = try store.open(.project, db_path_z, .read_write, &refusal);
        defer db.close();
        try db.exec(
            \\INSERT INTO session (id, kind, title, parent, created, last_seq, last_active) VALUES
            \\ ('s_active', 'user', 'Active', '', 2000, 7, 2000),
            \\ ('s_empty', 'user', '', '', 1000, 0, 1000)
        );
    }

    // Create a real session.db for s_active so stat reports a non-zero size_bytes.
    const active_db = try session_module.db_path(gpa, root, "s_active");
    defer gpa.free(active_db);
    if (std.fs.path.dirname(active_db)) |dir| try std.Io.Dir.cwd().createDirPath(io, dir);
    const active_db_z = try gpa.dupeSentinel(u8, active_db, 0);
    defer gpa.free(active_db_z);
    {
        var refusal: store.Refusal = undefined;
        var sdb = try store.open(.session, active_db_z, .read_write, &refusal);
        defer sdb.close();
    }
    const expected_size = (try std.Io.Dir.cwd().statFile(io, active_db, .{})).size;
    try testing.expect(expected_size > 0);

    var stub: StubStarter = .{};
    var ready: Ready = .{};
    var system_clock: SystemClock = .init(io);
    var code: u8 = 99;
    const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
        .listen_dir = listen_dir,
        .projects = &.{.{ .id = &resolved.id, .root = root }},
        .starter = stub.starter(),
        .clock = system_clock.clock(),
        .build = "test",
        .ready = Ready.on_ready,
        .ready_context = &ready,
        .pool_threads = 1,
    }, &code });
    var joined = false;
    defer if (!joined) {
        host.request_stop();
        thread.join();
    };
    try ready.wait(testing.io);

    const socket_path = try paths.join(gpa, .native, &.{ listen_dir, host.SOCKET_FILE });
    defer gpa.free(socket_path);
    var client: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    defer host.fd_module.close(client.fd);
    var line: [2048]u8 = undefined;
    var params: [512]u8 = undefined;
    _ = try send_request(&client, &line, 1, "initialize", "{\"protocol_version\":1}");
    try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");
    const list_params = try std.mem.print(&params, "{{\"project\":\"{s}\"}}", .{&resolved.id});
    const raw = try result_of(try send_request(&client, &line, 2, "project/sessions", list_params));

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const parsed = try codec.decode(
        protocol.ProjectSessionsResult,
        arena_state.allocator(),
        raw,
        null,
    );
    try testing.expectEqual(@as(usize, 2), parsed.sessions.len);
    try testing.expectEqualStrings("s_active", parsed.sessions[0].id);
    try testing.expectEqual(@as(?u64, expected_size), parsed.sessions[0].size_bytes);
    try testing.expectEqual(@as(?i64, 7), parsed.sessions[0].events);
    try testing.expectEqualStrings("s_empty", parsed.sessions[1].id);
    try testing.expectEqual(@as(?u64, null), parsed.sessions[1].size_bytes);
    try testing.expectEqual(@as(?i64, 0), parsed.sessions[1].events);

    host.request_stop();
    thread.join();
    joined = true;
    try testing.expectEqual(@as(u8, 0), code);
}

/// Lists until the reply has `needle`: the runner's events reach the host on their own.
/// Synchronizes `runner`'s preceding writes with the host loop via a forwarded reply.
fn sync_runner(
    client: *LineIn,
    runner: *LineIn,
    line: []u8,
    id: u32,
    session: []const u8,
) !void {
    var params_buf: [64]u8 = undefined;
    const params = try std.mem.print(&params_buf, "{{\"session\":\"{s}\"}}", .{session});
    try write_request(client, line, id, "session/read", params);
    const forwarded = try runner.expect("\"method\":\"session/read\"");
    const fid_start = (std.mem.find(u8, forwarded, "\"id\":") orelse return error.NoId) + 5;
    var fid_end = fid_start;
    while (fid_end < forwarded.len and forwarded[fid_end] >= '0' and
        forwarded[fid_end] <= '9') fid_end += 1;
    var ack_buf: [128]u8 = undefined;
    try runner.send(try std.mem.print(
        &ack_buf,
        "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{}}}}\n",
        .{forwarded[fid_start..fid_end]},
    ));
    var id_buf: [32]u8 = undefined;
    _ = try client.expect(try std.mem.print(&id_buf, "\"id\":{d},", .{id}));
}

fn expect_listed(
    client: *LineIn,
    line: []u8,
    first_id: u32,
    params: []const u8,
    needle: []const u8,
) !void {
    const reply = try send_request(client, line, first_id, "project/sessions", params);
    if (std.mem.find(u8, reply, needle) == null) return error.NotListed;
}

/// The next line the stub runner `runner` gets is the host's session/update of `title`.
fn expect_title_update(runner: *LineIn, session: []const u8, title: []const u8) !void {
    const update = try runner.expect("\"method\":\"session/update\"");
    var buffer: [128]u8 = undefined;
    try testing.expect(std.mem.find(u8, update, try std.mem.print(
        &buffer,
        "\"session\":\"{s}\",\"title\":\"{s}\",",
        .{ session, title },
    )) != null);
    try testing.expect(std.mem.find(u8, update, "\"level\":\"admin\"") != null);
}

test "host: session/create and session/fork apply their title: the index row lists it and the runner gets it as a session/update" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;

    var random: [4]u8 = undefined;
    io.random(&random);
    var base_buffer: [64]u8 = undefined;
    const base = try std.mem.print(
        &base_buffer,
        "/tmp/yt_{x:0>8}",
        .{std.mem.readInt(u32, &random, .little)},
    );
    try std.Io.Dir.cwd().createDirPath(io, base);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};
    const root = try paths.real_path(gpa, io, base);
    defer gpa.free(root);
    const listen_dir = try paths.join(gpa, .native, &.{ root, "l" });
    defer gpa.free(listen_dir);
    var resolved = try project.resolve(gpa, io, root, true);
    defer resolved.deinit(gpa);

    var stub: StubStarter = .{};
    var ready: Ready = .{};
    var system_clock: SystemClock = .init(io);
    var code: u8 = 99;
    const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
        .listen_dir = listen_dir,
        .projects = &.{.{ .id = &resolved.id, .root = root }},
        .starter = stub.starter(),
        .clock = system_clock.clock(),
        .build = "test",
        .ready = Ready.on_ready,
        .ready_context = &ready,
        .pool_threads = 1,
    }, &code });
    var joined = false;
    defer if (!joined) {
        host.request_stop();
        thread.join();
    };
    try ready.wait(testing.io);

    const socket_path = try paths.join(gpa, .native, &.{ listen_dir, host.SOCKET_FILE });
    defer gpa.free(socket_path);
    var client: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    defer host.fd_module.close(client.fd);
    var line: [1024]u8 = undefined;
    var params: [512]u8 = undefined;
    _ = try send_request(&client, &line, 1, "initialize", "{\"protocol_version\":1}");
    try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");
    const all_params = try gpa.dupe(
        u8,
        try std.mem.print(&params, "{{\"project\":\"{s}\"}}", .{&resolved.id}),
    );
    defer gpa.free(all_params);
    const id_key = "\"session\":\"";

    // Create with a title: the wire result is the id alone; the row has the title and the
    // runner gets it as a session/update, which writes session.db's meta.
    const created = try send_request(&client, &line, 2, "session/create", try std.mem.print(
        &params,
        "{{\"project\":\"{s}\",\"title\":\"plan A\"}}",
        .{&resolved.id},
    ));
    const id_start = (std.mem.find(u8, created, id_key) orelse return error.NoSession) + id_key.len;
    var session_buffer: [18]u8 = undefined;
    @memcpy(&session_buffer, created[id_start..][0..18]);
    const session: []const u8 = &session_buffer;
    try testing.expectEqualStrings(
        try std.mem.print(&params, "{{\"session\":\"{s}\"}}", .{session}),
        try result_of(created),
    );
    try testing.expect(starts_reach(&stub, 1));
    var runner: LineIn = .{ .fd = stub.runner_fd.load(.acquire) };
    defer host.fd_module.close(runner.fd);
    try expect_title_update(&runner, session, "plan A");
    try expect_listed(&client, &line, 10, all_params, try std.mem.print(
        &params,
        "{{\"id\":\"{s}\",\"title\":\"plan A\",",
        .{session},
    ));

    // Fork with a title: the fork's row and runner get it, not the parent's title. The
    // parent's session.db is the one its runner would make.
    {
        const path = try session_module.db_path(gpa, root, session);
        defer gpa.free(path);
        var writer = try session_module.Writer.open(gpa, io, path, session, 1);
        writer.close();
    }
    const forked = try send_request(&client, &line, 200, "session/fork", try std.mem.print(
        &params,
        "{{\"session\":\"{s}\",\"title\":\"plan B\"}}",
        .{session},
    ));
    const fork_start = (std.mem.find(
        u8,
        forked,
        id_key,
    ) orelse return error.NoSession) + id_key.len;
    var fork_buffer: [18]u8 = undefined;
    @memcpy(&fork_buffer, forked[fork_start..][0..18]);
    const fork: []const u8 = &fork_buffer;
    try testing.expect(starts_reach(&stub, 2));
    var fork_runner: LineIn = .{ .fd = stub.runner_fd.load(.acquire) };
    var fork_open = true;
    defer if (fork_open) host.fd_module.close(fork_runner.fd);
    try expect_title_update(&fork_runner, fork, "plan B");
    try expect_listed(&client, &line, 210, all_params, try std.mem.print(
        &params,
        "{{\"id\":\"{s}\",\"title\":\"plan B\",",
        .{fork},
    ));
    // The runner applies the title and ends: the row keeps it.
    _ = try result_of(try send_request(&client, &line, 220, "session/subscribe", try std.mem.print(
        &params,
        "{{\"session\":\"{s}\",\"snapshot\":\"none\"}}",
        .{fork},
    )));
    var event: [256]u8 = undefined;
    try fork_runner.send(try std.mem.print(&event, "{s}{{\"seq\":1,\"session\":\"{s}\",\"type\":" ++
        "\"session.updated\",\"data\":{{\"title\":\"plan B\"}}}}}}\n", .{
        host.EVENT_PREFIX,
        fork,
    }));
    _ = try client.expect("\"type\":\"session.updated\"");
    host.fd_module.close(fork_runner.fd);
    fork_open = false;
    _ = try client.expect("the session runner exited");

    // Create without a title: an empty title, as before.
    const plain = try send_request(&client, &line, 400, "session/create", all_params);
    const plain_start = (std.mem.find(
        u8,
        plain,
        id_key,
    ) orelse return error.NoSession) + id_key.len;
    var plain_buffer: [18]u8 = undefined;
    @memcpy(&plain_buffer, plain[plain_start..][0..18]);
    try testing.expect(starts_reach(&stub, 3));
    const plain_fd = stub.runner_fd.load(.acquire);
    defer host.fd_module.close(plain_fd);
    try expect_listed(&client, &line, 410, all_params, try std.mem.print(
        &params,
        "{{\"id\":\"{s}\",\"title\":\"\",",
        .{&plain_buffer},
    ));

    // A runner that ends before it applies the title: the row takes session.db's title again
    // (none: this runner made no session.db).
    const lost = try send_request(&client, &line, 600, "session/create", try std.mem.print(
        &params,
        "{{\"project\":\"{s}\",\"title\":\"plan C\"}}",
        .{&resolved.id},
    ));
    const lost_start = (std.mem.find(u8, lost, id_key) orelse return error.NoSession) + id_key.len;
    var lost_buffer: [18]u8 = undefined;
    @memcpy(&lost_buffer, lost[lost_start..][0..18]);
    try testing.expect(starts_reach(&stub, 4));
    var lost_runner: LineIn = .{ .fd = stub.runner_fd.load(.acquire) };
    try expect_title_update(&lost_runner, &lost_buffer, "plan C");
    try expect_listed(&client, &line, 610, all_params, try std.mem.print(
        &params,
        "{{\"id\":\"{s}\",\"title\":\"plan C\",",
        .{&lost_buffer},
    ));
    try write_request(&client, &line, 615, "session/read", try std.mem.print(
        &params,
        "{{\"session\":\"{s}\"}}",
        .{&lost_buffer},
    ));
    _ = try lost_runner.expect("\"method\":\"session/read\"");
    host.fd_module.close(lost_runner.fd);
    _ = try client.expect("\"id\":615,");
    try expect_listed(&client, &line, 710, all_params, try std.mem.print(
        &params,
        "{{\"id\":\"{s}\",\"title\":\"\",",
        .{&lost_buffer},
    ));
    try expect_listed(&client, &line, 810, all_params, try std.mem.print(
        &params,
        "{{\"id\":\"{s}\",\"title\":\"plan B\",",
        .{fork},
    ));

    host.request_stop();
    thread.join();
    joined = true;
    try testing.expectEqual(@as(u8, 0), code);
}

test "host: session/fork before_item truncates history and returns not_found" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const store = @import("../store/store.zig");
    const schema = @import("../store/schema.zig");
    const gpa = testing.allocator;
    const io = testing.io;

    var random: [4]u8 = undefined;
    io.random(&random);
    var base_buffer: [64]u8 = undefined;
    const base = try std.mem.print(
        &base_buffer,
        "/tmp/yfb_{x:0>8}",
        .{std.mem.readInt(u32, &random, .little)},
    );
    try std.Io.Dir.cwd().createDirPath(io, base);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch |err|
        std.log.debug("fork before_item test cleanup: {t}", .{err});
    const root = try paths.real_path(gpa, io, base);
    defer gpa.free(root);
    const listen_dir = try paths.join(gpa, .native, &.{ root, "l" });
    defer gpa.free(listen_dir);
    var resolved = try project.resolve(gpa, io, root, true);
    defer resolved.deinit(gpa);

    var stub: StubStarter = .{};
    var ready: Ready = .{};
    var system_clock: SystemClock = .init(io);
    var code: u8 = 99;
    const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
        .listen_dir = listen_dir,
        .projects = &.{.{ .id = &resolved.id, .root = root }},
        .starter = stub.starter(),
        .clock = system_clock.clock(),
        .build = "test",
        .ready = Ready.on_ready,
        .ready_context = &ready,
        .pool_threads = 1,
    }, &code });
    var joined = false;
    defer if (!joined) {
        host.request_stop();
        thread.join();
    };
    try ready.wait(testing.io);

    const socket_path = try paths.join(gpa, .native, &.{ listen_dir, host.SOCKET_FILE });
    defer gpa.free(socket_path);
    var client: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    defer host.fd_module.close(client.fd);
    var line: [1024]u8 = undefined;
    var params: [512]u8 = undefined;
    _ = try send_request(&client, &line, 1, "initialize", "{\"protocol_version\":1}");
    try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");
    const id_key = "\"session\":\"";

    const created = try send_request(&client, &line, 2, "session/create", try std.mem.print(
        &params,
        "{{\"project\":\"{s}\"}}",
        .{&resolved.id},
    ));
    const id_start = (std.mem.find(u8, created, id_key) orelse return error.NoSession) + id_key.len;
    var parent_buf: [18]u8 = undefined;
    @memcpy(&parent_buf, created[id_start..][0..18]);
    const parent: []const u8 = &parent_buf;
    try testing.expect(starts_reach(&stub, 1));
    const parent_runner = stub.runner_fd.load(.acquire);
    defer host.fd_module.close(parent_runner);

    // Seed parent session.db with 4 events/items and 2 agent_message rows.
    const parent_db_path = try session_module.db_path(gpa, root, parent);
    defer gpa.free(parent_db_path);
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(parent_db_path).?);
    const parent_z = try gpa.dupeSentinel(u8, parent_db_path, 0);
    defer gpa.free(parent_z);
    {
        var refusal: store.Refusal = .{};
        var db = try store.open(.session, parent_z, .read_write, &refusal);
        defer db.close();
        try store.ensure(db, schema.in_place.agent_message, &refusal);
        try db.exec(
            "INSERT OR REPLACE INTO meta (k, id, created) VALUES (0, 'parent', 1000);" ++
                "INSERT INTO event (seq, type, turn, item, author, at, data) VALUES " ++
                "(1, 'item.completed', 't1', 'it_1', 'local', 1000, '{}')," ++
                "(2, 'item.completed', 't1', 'it_2', 'agent', 2000, '{}')," ++
                "(3, 'item.started', 't2', 'it_3', 'local', 3000, '{}')," ++
                "(4, 'item.completed', 't2', 'it_3', 'local', 3100, '{}');" ++
                "INSERT INTO item (id, seq, kind, data) VALUES " ++
                "('it_1', 1, 'user_message', '{}')," ++
                "('it_2', 2, 'agent_message', '{}')," ++
                "('it_3', 3, 'user_message', '{}');" ++
                "INSERT INTO agent_message (at, data) VALUES " ++
                "(1000, '{\"role\":\"user\"}'), (3000, '{\"role\":\"user\"}');",
        );
    }

    // Missing before_item returns not_found.
    const missing = try send_request(&client, &line, 3, "session/fork", try std.mem.print(
        &params,
        "{{\"session\":\"{s}\",\"before_item\":\"it_missing\"}}",
        .{parent},
    ));
    try testing.expect(std.mem.find(u8, missing, "\"error\"") != null);
    try testing.expect(std.mem.find(u8, missing, "not_found") != null or
        std.mem.find(u8, missing, "-32004") != null);

    // Valid before_item truncates events/items/agent_message at >= seq 3 and sets meta.
    const forked = try send_request(&client, &line, 4, "session/fork", try std.mem.print(
        &params,
        "{{\"session\":\"{s}\",\"before_item\":\"it_3\"}}",
        .{parent},
    ));
    const f_start = (std.mem.find(u8, forked, id_key) orelse return error.NoSession) + id_key.len;
    var fork_buf: [18]u8 = undefined;
    @memcpy(&fork_buf, forked[f_start..][0..18]);
    const fork_id: []const u8 = &fork_buf;
    try testing.expect(starts_reach(&stub, 2));
    const fork_runner = stub.runner_fd.load(.acquire);
    defer host.fd_module.close(fork_runner);

    const fork_db_path = try session_module.db_path(gpa, root, fork_id);
    defer gpa.free(fork_db_path);
    const fork_z = try gpa.dupeSentinel(u8, fork_db_path, 0);
    defer gpa.free(fork_z);
    {
        var refusal: store.Refusal = .{};
        var db = try store.open(.session, fork_z, .read_only, &refusal);
        defer db.close();
        var ev_cnt = try db.prepare("SELECT COUNT(*), COALESCE(MAX(seq), 0) FROM event");
        defer ev_cnt.finalize();
        try testing.expect(try ev_cnt.step());
        try testing.expectEqual(@as(i64, 2), ev_cnt.column_int(0));
        try testing.expectEqual(@as(i64, 2), ev_cnt.column_int(1));

        var it_cnt = try db.prepare("SELECT COUNT(*) FROM item");
        defer it_cnt.finalize();
        try testing.expect(try it_cnt.step());
        try testing.expectEqual(@as(i64, 2), it_cnt.column_int(0));

        var am_cnt = try db.prepare("SELECT COUNT(*) FROM agent_message");
        defer am_cnt.finalize();
        try testing.expect(try am_cnt.step());
        try testing.expectEqual(@as(i64, 1), am_cnt.column_int(0));

        var meta = try db.prepare("SELECT parent, fork_seq, fork_item FROM meta WHERE k = 0");
        defer meta.finalize();
        try testing.expect(try meta.step());
        try testing.expectEqualStrings(parent, meta.column_text(0));
        try testing.expectEqual(@as(i64, 2), meta.column_int(1));
        try testing.expectEqualStrings("it_3", meta.column_text(2));
    }

    host.request_stop();
    thread.join();
    joined = true;
    try testing.expectEqual(@as(u8, 0), code);
}
test "host: session/fork copies the parent's session settings (model, thinking, mode, tools_mode)" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;

    var random: [4]u8 = undefined;
    io.random(&random);
    var base_buffer: [64]u8 = undefined;
    const base = try std.mem.print(
        &base_buffer,
        "/tmp/yf_{x:0>8}",
        .{std.mem.readInt(u32, &random, .little)},
    );
    try std.Io.Dir.cwd().createDirPath(io, base);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch |err|
        std.log.debug("fork settings test cleanup: {t}", .{err});
    const root = try paths.real_path(gpa, io, base);
    defer gpa.free(root);
    const listen_dir = try paths.join(gpa, .native, &.{ root, "l" });
    defer gpa.free(listen_dir);
    var resolved = try project.resolve(gpa, io, root, true);
    defer resolved.deinit(gpa);

    var stub: StubStarter = .{};
    var ready: Ready = .{};
    var system_clock: SystemClock = .init(io);
    var code: u8 = 99;
    const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
        .listen_dir = listen_dir,
        .projects = &.{.{ .id = &resolved.id, .root = root }},
        .starter = stub.starter(),
        .clock = system_clock.clock(),
        .build = "test",
        .ready = Ready.on_ready,
        .ready_context = &ready,
        .pool_threads = 1,
    }, &code });
    var joined = false;
    defer if (!joined) {
        host.request_stop();
        thread.join();
    };
    try ready.wait(testing.io);

    const socket_path = try paths.join(gpa, .native, &.{ listen_dir, host.SOCKET_FILE });
    defer gpa.free(socket_path);
    var client: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    defer host.fd_module.close(client.fd);
    var line: [1024]u8 = undefined;
    var params: [512]u8 = undefined;
    _ = try send_request(&client, &line, 1, "initialize", "{\"protocol_version\":1}");
    try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");
    const id_key = "\"session\":\"";

    const created = try send_request(&client, &line, 2, "session/create", try std.mem.print(
        &params,
        "{{\"project\":\"{s}\"}}",
        .{&resolved.id},
    ));
    const id_start = (std.mem.find(u8, created, id_key) orelse return error.NoSession) + id_key.len;
    var parent_buf: [18]u8 = undefined;
    @memcpy(&parent_buf, created[id_start..][0..18]);
    const parent: []const u8 = &parent_buf;
    try testing.expect(starts_reach(&stub, 1));
    const parent_runner = stub.runner_fd.load(.acquire);
    defer host.fd_module.close(parent_runner);

    const parent_settings =
        "{\"model\":\"fake/m\",\"thinking\":\"high\",\"mode\":\"ask\",\"tools_mode\":\"all\"}\n";
    {
        const db_path = try session_module.db_path(gpa, root, parent);
        defer gpa.free(db_path);
        var writer = try session_module.Writer.open(gpa, io, db_path, parent, 1);
        writer.close();
        const settings_path = try paths.run_file(gpa, .native, root, .session_settings, parent);
        defer gpa.free(settings_path);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = settings_path, .data = parent_settings });
    }

    // Side "btw" fork carries the parent's settings.json.
    const btw_reply = try send_request(&client, &line, 3, "session/fork", try std.mem.print(
        &params,
        "{{\"session\":\"{s}\",\"side\":\"btw\"}}",
        .{parent},
    ));
    const btw_start = (std.mem.find(
        u8,
        btw_reply,
        id_key,
    ) orelse return error.NoSession) + id_key.len;
    var btw_buf: [18]u8 = undefined;
    @memcpy(&btw_buf, btw_reply[btw_start..][0..18]);
    const btw_id: []const u8 = &btw_buf;
    try testing.expect(starts_reach(&stub, 2));
    const btw_runner = stub.runner_fd.load(.acquire);
    defer host.fd_module.close(btw_runner);
    {
        const child_settings = try paths.run_file(gpa, .native, root, .session_settings, btw_id);
        defer gpa.free(child_settings);
        const got = try std.Io.Dir.cwd().readFileAlloc(io, child_settings, gpa, .limited(4096));
        defer gpa.free(got);
        try testing.expectEqualStrings(parent_settings, got);
    }

    // Plain fork also carries the parent's settings.json.
    const fork_reply = try send_request(&client, &line, 4, "session/fork", try std.mem.print(
        &params,
        "{{\"session\":\"{s}\"}}",
        .{parent},
    ));
    const fork_start = (std.mem.find(
        u8,
        fork_reply,
        id_key,
    ) orelse return error.NoSession) + id_key.len;
    var fork_buf: [18]u8 = undefined;
    @memcpy(&fork_buf, fork_reply[fork_start..][0..18]);
    const fork_id: []const u8 = &fork_buf;
    try testing.expect(starts_reach(&stub, 3));
    const fork_runner = stub.runner_fd.load(.acquire);
    defer host.fd_module.close(fork_runner);
    {
        const child_settings = try paths.run_file(gpa, .native, root, .session_settings, fork_id);
        defer gpa.free(child_settings);
        const got = try std.Io.Dir.cwd().readFileAlloc(io, child_settings, gpa, .limited(4096));
        defer gpa.free(got);
        try testing.expectEqualStrings(parent_settings, got);
    }

    // Parent without settings.json forks cleanly with no settings.json created.
    const plain_reply = try send_request(&client, &line, 5, "session/create", try std.mem.print(
        &params,
        "{{\"project\":\"{s}\"}}",
        .{&resolved.id},
    ));
    const plain_start = (std.mem.find(
        u8,
        plain_reply,
        id_key,
    ) orelse return error.NoSession) + id_key.len;
    var plain_buf: [18]u8 = undefined;
    @memcpy(&plain_buf, plain_reply[plain_start..][0..18]);
    const plain_parent: []const u8 = &plain_buf;
    try testing.expect(starts_reach(&stub, 4));
    const plain_runner = stub.runner_fd.load(.acquire);
    defer host.fd_module.close(plain_runner);
    {
        const db_path = try session_module.db_path(gpa, root, plain_parent);
        defer gpa.free(db_path);
        var writer = try session_module.Writer.open(gpa, io, db_path, plain_parent, 1);
        writer.close();
    }
    const plain_btw = try send_request(&client, &line, 6, "session/fork", try std.mem.print(
        &params,
        "{{\"session\":\"{s}\",\"side\":\"btw\"}}",
        .{plain_parent},
    ));
    const plain_btw_start = (std.mem.find(
        u8,
        plain_btw,
        id_key,
    ) orelse return error.NoSession) + id_key.len;
    var plain_btw_buf: [18]u8 = undefined;
    @memcpy(&plain_btw_buf, plain_btw[plain_btw_start..][0..18]);
    try testing.expect(starts_reach(&stub, 5));
    const plain_btw_runner = stub.runner_fd.load(.acquire);
    defer host.fd_module.close(plain_btw_runner);
    {
        const child_settings = try paths.run_file(
            gpa,
            .native,
            root,
            .session_settings,
            &plain_btw_buf,
        );
        defer gpa.free(child_settings);
        try testing.expectError(
            error.FileNotFound,
            std.Io.Dir.cwd().access(io, child_settings, .{}),
        );
    }

    host.request_stop();
    thread.join();
    joined = true;
    try testing.expectEqual(@as(u8, 0), code);
}

test "host: a socket path over the limit fails before listen with the path and its length" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var random: [4]u8 = undefined;
    io.random(&random);
    var dir_buffer: [256]u8 = undefined;
    const filler: [unix_socket.PATH_MAX]u8 = @splat('d');
    const listen_dir = try std.mem.print(
        &dir_buffer,
        "/tmp/yl_{x:0>8}/{s}",
        .{ std.mem.readInt(u32, &random, .little), &filler },
    );
    const socket_path = try paths.join(gpa, .native, &.{ listen_dir, host.SOCKET_FILE });
    defer gpa.free(socket_path);

    var message_buffer: [std.fs.max_path_bytes + 128]u8 = undefined;
    const path_error = if (unix_socket.check_path(socket_path)) |_|
        return error.NoMessage
    else |err|
        err;
    const message = host.socket_path_text(&message_buffer, socket_path, path_error);
    var length_buffer: [32]u8 = undefined;
    try testing.expect(std.mem.find(u8, message, socket_path) != null);
    try testing.expect(std.mem.find(u8, message, try std.mem.print(
        &length_buffer,
        "{d} bytes",
        .{socket_path.len},
    )) != null);
    try unix_socket.check_path("/tmp/y/server.sock");

    // The host stops before it makes the socket folder: no other path is tried. The failure
    // line goes to the test's writer, not to stderr.
    var error_buffer: [std.fs.max_path_bytes + 256]u8 = undefined;
    var errors: std.Io.Writer = .fixed(&error_buffer);
    var stub: StubStarter = .{};
    var system_clock: SystemClock = .init(io);
    const code = host.run(gpa, io, .{
        .listen_dir = listen_dir,
        .starter = stub.starter(),
        .clock = system_clock.clock(),
        .build = "test",
        .pool_threads = 1,
        .error_out = &errors,
    });
    try testing.expectEqual(@as(u8, 1), code);
    var line_buffer: [std.fs.max_path_bytes + 256]u8 = undefined;
    try testing.expectEqualStrings(
        try std.mem.print(&line_buffer, "ymir-server: {s}\n", .{message}),
        errors.buffered(),
    );
    const base = listen_dir[0 .. "/tmp/yl_".len + 8];
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, base, .{}));
}

// no reference test: git grep -i -E "disk|statfs|free_bytes" a0301b53d -- src (none);
// a host test that read the real disk got a disk notice as its first mail.
test "host subagents: a test host reads a fixed disk with plenty free, not the real disk" {
    var stub: StubStarter = .{};
    var clock: @import("../clock.zig").FakeClock = .{ .wall = 1_000 };
    const prod_default: host.Config = .{
        .listen_dir = "",
        .starter = stub.starter(),
        .clock = clock.clock(),
        .build = "test",
    };
    try testing.expectEqual(@as(?u64, null), prod_default.disk_free_bytes);
    const config = test_host_config(prod_default);
    const build_gate = @import("../harness/build_gate.zig");
    const free = config.disk_free_bytes orelse return error.RealDisk;
    try testing.expect(free > 4 * build_gate.WARN_BYTES_DEFAULT);
    // A test sets a low reading itself; the cleaner gets it, not the real disk.
    const low = test_host_config(.{
        .listen_dir = "",
        .starter = stub.starter(),
        .clock = clock.clock(),
        .build = "test",
        .disk_free_bytes = 14 * build_gate.GIB,
    });
    try testing.expectEqual(14 * build_gate.GIB, low.disk_free_bytes.?);
}

test "host: a second host for the same state folder stops before it listens; the first one holds the lock" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var random: [4]u8 = undefined;
    io.random(&random);
    var base_buffer: [64]u8 = undefined;
    const base_suffix = std.mem.readInt(u32, &random, .little);
    const base = try std.mem.print(&base_buffer, "/tmp/ys_{x:0>8}", .{base_suffix});
    try std.Io.Dir.cwd().createDirPath(io, base);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};
    const state = try paths.real_path(gpa, io, base);
    defer gpa.free(state);
    const lock_path =
        try paths.join(gpa, .native, &.{ state, "run", "host", host.STATE_LOCK_FILE });
    defer gpa.free(lock_path);
    const first_listen = try paths.join(gpa, .native, &.{ state, "a" });
    defer gpa.free(first_listen);
    const second_listen = try paths.join(gpa, .native, &.{ state, "b" });
    defer gpa.free(second_listen);

    var stub: StubStarter = .{};
    var ready: Ready = .{};
    var system_clock: SystemClock = .init(io);
    var code: u8 = 99;
    const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
        .listen_dir = first_listen,
        .starter = stub.starter(),
        .clock = system_clock.clock(),
        .build = "test",
        .state_root = state,
        .ready = Ready.on_ready,
        .ready_context = &ready,
        .pool_threads = 1,
    }, &code });
    var joined = false;
    defer if (!joined) {
        host.request_stop();
        thread.join();
    };
    try ready.wait(testing.io);
    const second_lock = session_module.lock.WriterLock.acquire_file(gpa, lock_path);
    try testing.expectError(error.Busy, second_lock);
    const holder_pid = session_module.lock.file_holder(gpa, lock_path);
    try testing.expectEqual(@as(u32, @intCast(c.getpid())), holder_pid);

    // Another socket folder does not help: the state folder is held.
    var error_buffer: [std.fs.max_path_bytes + 256]u8 = undefined;
    var errors: std.Io.Writer = .fixed(&error_buffer);
    var second_stub: StubStarter = .{};
    const second_code = host.run(gpa, io, .{
        .listen_dir = second_listen,
        .starter = second_stub.starter(),
        .clock = system_clock.clock(),
        .build = "test",
        .state_root = state,
        .pool_threads = 1,
        .error_out = &errors,
    });
    try testing.expectEqual(@as(u8, 1), second_code);
    var line_buffer: [std.fs.max_path_bytes + 256]u8 = undefined;
    const busy_line = try std.mem.print(
        &line_buffer,
        "ymir-server: another host (pid {d}) serves the state folder {s}\n",
        .{ c.getpid(), state },
    );
    try testing.expectEqualStrings(busy_line, errors.buffered());
    const second_socket = try paths.join(gpa, .native, &.{ second_listen, host.SOCKET_FILE });
    defer gpa.free(second_socket);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, second_socket, .{}));

    // The first host's stop releases the lock.
    host.request_stop();
    thread.join();
    joined = true;
    try testing.expectEqual(@as(u8, 0), code);
    var lock = try session_module.lock.WriterLock.acquire_file(gpa, lock_path);
    lock.release();
}

test "host: ephemeral host runs while global state lock is held and cleans up its folder on stop" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var random: [4]u8 = undefined;
    io.random(&random);
    var base_buffer: [64]u8 = undefined;
    const base_suffix = std.mem.readInt(u32, &random, .little);
    const base = try std.mem.print(&base_buffer, "/tmp/ye_{x:0>8}", .{base_suffix});
    try std.Io.Dir.cwd().createDirPath(io, base);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch |err| {
        std.log.debug("ephemeral host test cleanup skipped: {t}", .{err});
    };
    const state = try paths.real_path(gpa, io, base);
    defer gpa.free(state);
    const shared_dir = try paths.join(gpa, .native, &.{ state, "run", "host" });
    defer gpa.free(shared_dir);
    try std.Io.Dir.cwd().createDirPath(io, shared_dir);
    const shared_lock_path = try paths.join(gpa, .native, &.{ shared_dir, host.STATE_LOCK_FILE });
    defer gpa.free(shared_lock_path);
    var shared_lock = try session_module.lock.WriterLock.acquire_file(gpa, shared_lock_path);
    defer shared_lock.release();

    const eph_listen = try paths.join(gpa, .native, &.{ state, "run", "h", "e1" });
    defer gpa.free(eph_listen);
    const eph_records = try paths.join(gpa, .native, &.{ eph_listen, "procs" });
    defer gpa.free(eph_records);
    const eph_socket = try paths.join(gpa, .native, &.{ eph_listen, host.SOCKET_FILE });
    defer gpa.free(eph_socket);

    var stub: StubStarter = .{};
    var ready: Ready = .{};
    var system_clock: SystemClock = .init(io);
    var code: u8 = 99;
    const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
        .listen_dir = eph_listen,
        .scope = .ephemeral,
        .starter = stub.starter(),
        .clock = system_clock.clock(),
        .build = "test",
        .state_root = state,
        .records_dir = eph_records,
        .ready = Ready.on_ready,
        .ready_context = &ready,
        .pool_threads = 1,
    }, &code });
    var joined = false;
    defer if (!joined) {
        host.request_stop();
        thread.join();
    };
    try ready.wait(io);
    _ = try std.Io.Dir.cwd().statFile(io, eph_socket, .{});

    host.request_stop();
    thread.join();
    joined = true;
    try testing.expectEqual(@as(u8, 0), code);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, eph_socket, .{}));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, eph_listen, .{}));
}
test "host subagents: recover before a connection when the crash record names the root" {
    try subagent_recovery(true);
}

test "host subagents: without the crash record recover on the first runner request" {
    try subagent_recovery(false);
}

fn subagent_recovery(recorded: bool) !void {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    const cwd = std.Io.Dir.cwd();
    const db_module = @import("../subagent/db.zig");
    const store = @import("../store/store.zig");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try @import("safe_root").create_host_root(arena, io);
    defer cwd.deleteTree(io, base) catch |err| std.log.warn("cannot remove test folder: {t}", .{err});
    const root = try paths.real_path(arena, io, base);
    const listen_dir = try paths.join(arena, .native, &.{ root, "l" });
    const records_dir = try paths.join(arena, .native, &.{ listen_dir, "procs" });
    const roots_file = try paths.join(arena, .native, &.{ records_dir, "subagent_roots" });
    if (recorded) {
        try cwd.createDirPath(io, records_dir);
        try cwd.writeFile(io, .{ .sub_path = roots_file, .data = try arena.print("{s}\n", .{root}) });
    }
    const session_path = try session_module.db_path(arena, root, SESSION);
    var session_writer = try session_module.Writer.open(arena, io, session_path, SESSION, 1);
    session_writer.close();
    const resolved = try project.resolve(arena, io, root, true);
    const db_path = try paths.project_file(arena, .native, root, .project_db);
    var refusal: store.Refusal = undefined;
    var db = try store.open(.project, try arena.dupeSentinel(u8, db_path, 0), .read_write, &refusal);
    defer db.close();
    try db_module.run_put(db, arena, &.{
        .id = "yw_recover",
        .parent = "sup:" ++ SESSION,
        .cwd = root,
        .state = .running,
        .attempts = 1,
    }, SESSION, null);

    const subagent_exe = try arena.dupeSentinel(u8, try arena.print("{s}/subagent", .{root}), 0);
    try cwd.writeFile(io, .{ .sub_path = subagent_exe, .data = "#!/bin/sh\nexec /bin/sleep 30\n" });
    try testing.expectEqual(@as(c_int, 0), c.chmod(subagent_exe, 0o755));
    var stub: StubStarter = .{};
    var ready: Ready = .{};
    var clock: SystemClock = .init(io);
    var code: u8 = 99;
    const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
        .listen_dir = listen_dir,
        .records_dir = records_dir,
        .projects = &.{.{ .id = &resolved.id, .root = root }},
        .starter = stub.starter(),
        .clock = clock.clock(),
        .ready = Ready.on_ready,
        .ready_context = &ready,
        .subagent_exe = subagent_exe,
        .build = "test",
    }, &code });
    var joined = false;
    defer if (!joined) {
        host.request_stop();
        thread.join();
    };
    try ready.wait(testing.io);
    try expect_subagent_recovery(db, recorded);

    if (!recorded) {
        const socket = try paths.join(arena, .native, &.{ listen_dir, host.SOCKET_FILE });
        var client: LineIn = .{ .fd = try unix_socket.connect(socket) };
        defer host.fd_module.close(client.fd);
        var buffer: [1024]u8 = undefined;
        _ = try send_request(&client, &buffer, 1, "initialize", "{\"protocol_version\":1}");
        try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");
        _ = try result_of(try send_request(
            &client,
            &buffer,
            2,
            "session/subscribe",
            "{\"session\":\"" ++ SESSION ++ "\",\"snapshot\":\"none\"}",
        ));
        try expect_subagent_recovery(db, false);
        try testing.expectError(error.FileNotFound, cwd.access(io, roots_file, .{}));

        try client.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"commands/list\"," ++
            "\"params\":{\"session\":\"" ++ SESSION ++ "\"}}\n");
        _ = try stub.wait_runner_fd(testing.io);
        var runner: LineIn = .{ .fd = stub.runner_fd.load(.acquire) };
        try testing.expect(runner.fd >= 0);
        defer host.fd_module.close(runner.fd);
        _ = try runner.expect("\"method\":\"commands/list\"");
        try expect_subagent_recovery(db, true);
    }
    const roots = try cwd.readFileAlloc(io, roots_file, arena, .limited(std.fs.max_path_bytes + 1));
    try testing.expectEqualStrings(try arena.print("{s}\n", .{root}), roots);
    host.request_stop();
    thread.join();
    joined = true;
    try testing.expectEqual(@as(u8, 0), code);
    try testing.expectError(error.FileNotFound, cwd.access(io, roots_file, .{}));
}

fn expect_subagent_recovery(db: @import("../subagent/db.zig").Db, recovered: bool) !void {
    const gpa = testing.allocator;
    const rows = try @import("../subagent/db.zig").run_load(db, gpa, true);
    defer {
        for (rows) |*row| row.deinit(gpa);
        gpa.free(rows);
    }
    try testing.expectEqual(1, rows.len);
    try testing.expectEqual(.running, rows[0].state);
    try testing.expectEqual(@as(u32, if (recovered) 2 else 1), rows[0].attempts);
    const cause = @import("../subagent/run.zig").EndCause.host_restart;
    try testing.expectEqual(@intFromBool(recovered), rows[0].retries.counts[@backingInt(cause)]);
}

test "host subagents: a start request row gets its reply row through the host's bell" {
    try start_subagent_and_mail(null);
}

const SubagentExitFixture = struct {
    script: []const u8,
    reason: []const u8,
    /// The script runs as YMIR_SUBAGENT_AGENT (`/bin/sh <script>`), not as the subagent binary.
    agent: bool = false,
};

// reference: src/subagent_host/scheduler_test.odin:24 (the fixture's YMIR_SUBAGENT_AGENT command)
// The command replaces `<runner> --run --subagent` and its pin:
// src/subagent_host/scheduler.odin:129.
test "host subagents: YMIR_SUBAGENT_AGENT replaces the whole subagent command, with no pin" {
    try start_subagent_and_mail(.{
        .script = "printf '%s\\n' \"$@\" > \"$(dirname \"$0\")/agent_argv\"\nexit 7\n",
        .reason = "the agent exited (code 7) before finishing",
        .agent = true,
    });
}

test "host subagents: the parent gets the exit code with no stderr reason" {
    try start_subagent_and_mail(.{
        .script = "exit 7\n",
        .reason = "the agent exited (code 7) before finishing",
    });
}

test "host subagents: the parent gets the last meaningful stderr line and exit code" {
    try start_subagent_and_mail(.{
        .script = "printf '%16500s\\n' '' >&2\n" ++
            "printf 'first\\n  Error: boom  \\r\\n  ^~~ \\n  at stack frame\\nNode.js v22\\n' >&2\n" ++
            "exit 12\n",
        .reason = "the agent exited (code 12) before finishing: Error: boom",
    });
}

test "host subagents: the parent gets a signal without stderr" {
    try start_subagent_and_mail(.{
        .script = "kill -TERM $$\n",
        .reason = "the agent exited (code 0) before finishing: killed by signal 15",
    });
}

test "host subagents: the parent gets a signal with the last stderr reason" {
    try start_subagent_and_mail(.{
        .script = "printf 'last words\\n' >&2\nkill -TERM $$\n",
        .reason = "the agent exited (code 0) before finishing: killed by signal 15 · last words",
    });
}

test "host subagents: the parent gets the panic of an aborted runner, not its last frame" {
    try start_subagent_and_mail(.{
        .script = "printf '%s\\n' 'thread 7 panic: reached unreachable code' " ++
            "'/zig/lib/std/debug.zig:442:14: 0x1 in assert (ymir-server)' " ++
            "'    if (!ok) unreachable; // assertion failure' " ++
            "'/w/server/src/codemode/description.zig:77:11: 0x2 in build (ymir-server)' " ++
            "'???:?:?: 0x18f174d7b in start (/usr/lib/dyld)' >&2\n" ++
            "kill -ABRT $$\n",
        .reason = "the agent exited (code 0) before finishing: killed by signal 6 · " ++
            "thread 7 panic: reached unreachable code · " ++
            "server/src/codemode/description.zig:77:11",
    });
}

test "host subagents: the parent gets the subagent runner's interrupted turn reason and code" {
    try start_subagent_and_mail(.{
        .script = "printf '%s\\n' '{\"type\":\"end\",\"status\":\"interrupted\",\"text\":" ++
            "\"the turn was interrupted\"}'\nexit 6\n",
        .reason = "the agent exited (code 6) before finishing: the turn was interrupted",
    });
}

fn start_subagent_and_mail(exit: ?SubagentExitFixture) !void {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    const store = @import("../store/store.zig");
    const db_module = @import("../subagent/db.zig");
    const requests = @import("../subagent/requests.zig");
    const Bell = @import("../subagent/bell.zig");
    const Run = @import("../subagent/run.zig").Run;

    var random: [4]u8 = undefined;
    io.random(&random);
    var base_buffer: [64]u8 = undefined;
    const base = try std.mem.print(
        &base_buffer,
        "/tmp/yw_{x:0>8}",
        .{std.mem.readInt(u32, &random, .little)},
    );
    try std.Io.Dir.cwd().createDirPath(io, base);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch |err| {
        std.log.warn("cannot remove subagent test folder: {t}", .{err});
    };
    const root = try paths.real_path(gpa, io, base);
    defer gpa.free(root);
    const listen_dir = try paths.join(gpa, .native, &.{ root, "l" });
    defer gpa.free(listen_dir);
    var resolved = try project.resolve(gpa, io, root, true);
    defer resolved.deinit(gpa);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const subagent_exe: []const u8 = if (exit) |fixture| executable: {
        const path = try paths.join(arena, .native, &.{ root, "fake_subagent" });
        const script = try std.mem.concat(arena, u8, &.{ "#!/bin/sh\n", fixture.script });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = script });
        try testing.expectEqual(@as(c_int, 0), c.chmod(try arena.dupeSentinel(u8, path, 0), 0o755));
        break :executable path;
    } else "";
    // The agent script has its own file: the rename below replaces the subagent binary.
    const agent_entry: []const u8 = if (exit != null and exit.?.agent) entry: {
        const path = try paths.join(arena, .native, &.{ root, "agent.sh" });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = exit.?.script });
        break :entry try arena.print("YMIR_SUBAGENT_AGENT=/bin/sh {s}", .{path});
    } else "";
    const subagent_env: []const []const u8 = if (agent_entry.len > 0) &.{agent_entry} else &.{};

    // A crash record opens the scheduler before the test rings its bell.
    const records_dir = try paths.join(arena, .native, &.{ listen_dir, "procs" });
    try std.Io.Dir.cwd().createDirPath(io, records_dir);
    try host.records.write_subagent_roots(io, records_dir, &.{root});
    const db_path = try paths.project_file(gpa, .native, root, .project_db);
    defer gpa.free(db_path);
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(db_path).?);
    const db_path_z = try gpa.dupeSentinel(u8, db_path, 0);
    defer gpa.free(db_path_z);
    var refusal: store.Refusal = undefined;
    var db = try store.open(.project, db_path_z, .read_write, &refusal);
    defer db.close();

    var stub: StubStarter = .{};
    var ready: Ready = .{};
    var clock: @import("../clock.zig").FakeClock = .{ .wall = 1_000 };
    var code: u8 = 99;
    const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
        .listen_dir = listen_dir,
        .projects = &.{.{ .id = &resolved.id, .root = root }},
        .starter = stub.starter(),
        .clock = clock.clock(),
        .subagent_exe = subagent_exe,
        .subagent_env = subagent_env,
        .records_dir = records_dir,
        .build = "test",
        .ready = Ready.on_ready,
        .ready_context = &ready,
        .pool_threads = 1,
    }, &code });
    var joined = false;
    defer if (!joined) {
        host.request_stop();
        thread.join();
    };
    try ready.wait(testing.io);

    // The host's bell is in project.db.
    var ports_buffer: [4]u16 = undefined;
    const ports = try db_module.bell_ports(db, requests.SCHEDULER_BELL, &ports_buffer);
    try testing.expectEqual(@as(usize, 1), ports.len);
    // The open of the scheduler does not pin the subagent binary: the first subagent start does.
    const state = try paths.project_file(arena, .native, root, .state);
    const pin_folder = try paths.join(arena, .native, &.{ state, "bin" });
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, pin_folder, .{}));

    // Install build B by rename. The parent must still receive the exit reason from A.
    if (exit != null) {
        const next = try paths.join(arena, .native, &.{ root, "next_subagent" });
        const cwd = std.Io.Dir.cwd();
        try cwd.writeFile(io, .{ .sub_path = next, .data = "#!/bin/sh\nexit 42\n" });
        try testing.expectEqual(0, c.chmod(try arena.dupeSentinel(u8, next, 0), 0o755));
        try cwd.rename(next, cwd, subagent_exe, io);
    }
    // The runner below ends with no close: the WAL of its session.db has every row.
    const fold_test = @import("../session/fold_test.zig");
    const killed_db: ?[:0]const u8 = if (exit != null)
        try fold_test.write_killed_run(arena, root, "yw_host1")
    else
        null;
    var run: Run = .{ .restart = .temporary, .worktree = false };
    defer run.deinit(gpa);
    try run.set(gpa, "id", "yw_host1");
    try run.set(gpa, "parent", "sup:s_1");
    try run.set(gpa, "name", "one");
    try run.set(gpa, "task", "do");
    const call = try requests.send(
        db,
        gpa,
        "sup:s_1",
        .{ .kind = .start, .run = run },
        clock.clock().wall_ms(),
    );
    var bell = try Bell.open(io);
    defer bell.close(io);
    try db_module.bell_put(db, bell.port(), "sup:s_1", @intCast(c.getpid()));
    bell.ring(io, ports[0]);
    const bell_waits_max = 32;
    var reply: ?db_module.Mail = null;
    for (0..bell_waits_max) |_| {
        reply = try db_module.reply_take(db, gpa, call);
        if (reply != null) break;
        try wait_bell(&bell);
    }
    var got = reply orelse return error.NoReply;
    defer got.deinit(gpa);
    try testing.expectEqualStrings("{\"ok\":true,\"id\":\"yw_host1\",\"error\":\"\"}", got.text);

    if (exit) |fixture| {
        const expected = try arena.print(
            "[ymir_subagent FAILED] **subagent** (runId `yw_host1`, exit 1) one (died: {s})" ++
                " · cause crash\n\nIt was temporary: not restarted.\n" ++
                "Usage: 0 turns, 0 tokens, 0 s active; answer cost own: cost unknown; " ++
                "subtree: cost unknown (excludes summaries and keepwarm)\n\n" ++
                "Status: failed: crash\nNext: read its error; resume it once the cause is fixed, " ++
                "or do the task another way\n\n",
            .{fixture.reason},
        );
        for (0..bell_waits_max) |_| {
            const mails = try db_module.mail_take(db, gpa, "sup:s_1", 10);
            defer db_module.Mail.free_all(gpa, mails);
            if (mails.len == 0) {
                try wait_bell(&bell);
                continue;
            }
            try testing.expectEqual(@as(usize, 1), mails.len);
            try testing.expectEqualStrings(expected, mails[0].text);
            break;
        } else return error.NoNotice;
        const fold_waits_max = 1_000;
        for (0..fold_waits_max) |_| {
            if (store.db_disk_bytes(io, arena, killed_db.?).wal == 0) break;
            try io.sleep(.fromMilliseconds(10), .awake);
        } else return error.WalNotFolded;
        if (fixture.agent) {
            // The agent got the run's arguments alone, and nothing was pinned.
            const argv_path = try paths.join(arena, .native, &.{ root, "agent_argv" });
            const argv = try std.Io.Dir.cwd().readFileAlloc(io, argv_path, arena, .limited(4096));
            const run_folder = try paths.run_file(arena, .native, root, .run, "yw_host1");
            const session_db = try paths.join(arena, .native, &.{ run_folder, "session.db" });
            const expected_argv = try arena.print(
                "--session\nyw_host1\n--cwd\n{s}\n--session-db\n{s}\n",
                .{ root, session_db },
            );
            try testing.expectEqualStrings(expected_argv, argv);
            const cwd = std.Io.Dir.cwd();
            try testing.expectError(error.FileNotFound, cwd.statFile(io, pin_folder, .{}));
        } else {
            // The subagent started from the pin of this build.
            const pinned = try paths.join(
                arena,
                .native,
                &.{ pin_folder, "test", "fake_subagent" },
            );
            _ = try std.Io.Dir.cwd().statFile(io, pinned, .{});
        }
    }

    host.request_stop();
    thread.join();
    joined = true;
    try testing.expectEqual(@as(u8, 0), code);
    // A stopped host takes its bell row away.
    try testing.expectEqual(
        @as(usize, 0),
        (try db_module.bell_ports(db, requests.SCHEDULER_BELL, &ports_buffer)).len,
    );
}

/// Starts a host for `root` with `subagent_exe` and waits until it listens; `ready` and `code`
/// outlive the thread.
fn start_subagent_host(
    root: []const u8,
    resolved: *const project.Resolved,
    listen_dir: []const u8,
    records_dir: []const u8,
    subagent_exe: []const u8,
    clock: *@import("../clock.zig").FakeClock,
    stub: *StubStarter,
    ready: *Ready,
    code: *u8,
) !std.Thread {
    try host.records.write_subagent_roots(testing.io, records_dir, &.{root});
    const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
        .listen_dir = listen_dir,
        .projects = &.{.{ .id = &resolved.id, .root = root }},
        .starter = stub.starter(),
        .clock = clock.clock(),
        .subagent_exe = subagent_exe,
        .records_dir = records_dir,
        .build = "test",
        .ready = Ready.on_ready,
        .ready_context = ready,
        .pool_threads = 1,
    }, code });
    try ready.wait(testing.io);
    return thread;
}

/// The number of lines in `path`; 0: no file yet.
fn line_count(path: []const u8) !usize {
    var buffer: [256]u8 = undefined;
    const data = std.Io.Dir.cwd().readFile(testing.io, path, &buffer) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => |other| return other,
    };
    return std.mem.count(u8, data, "\n");
}

// reference: src/subagent_host/orphan_wait_test.odin:67
test "host subagents: a wait end sleeps without a process; mail wakes it after a restart" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    const store = @import("../store/store.zig");
    const db_module = @import("../subagent/db.zig");
    const requests = @import("../subagent/requests.zig");
    const Bell = @import("../subagent/bell.zig");
    const run_module = @import("../subagent/run.zig");
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try @import("safe_root").create_host_root(arena, io);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch |err| {
        std.log.warn("cannot remove subagent test folder: {t}", .{err});
    };
    const root = try paths.real_path(arena, io, base);
    const listen_dir = try paths.join(arena, .native, &.{ root, "l" });
    const records_dir = try paths.join(arena, .native, &.{ listen_dir, "procs" });
    try std.Io.Dir.cwd().createDirPath(io, records_dir);
    const resolved = try project.resolve(arena, io, root, true);
    // Each start of the subagent adds a line; the first turn ends in a wait for a message.
    const starts = try paths.join(arena, .native, &.{ root, "starts" });
    const subagent_exe = try paths.join(arena, .native, &.{ root, "fake_subagent" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = subagent_exe, .data = try arena.print(
        "#!/bin/sh\necho start >> '{s}'\n" ++
            "if [ \"$(wc -l < '{s}')\" -eq 1 ]; then\n" ++
            "printf '%s\\n' '{{\"type\":\"end\",\"status\":\"wait\",\"text\":\"\"," ++
            "\"wait\":{{\"kind\":\"message\",\"arg\":\"\",\"until_ms\":0}}}}'\n" ++
            "else\nprintf '%s\\n' '{{\"type\":\"end\",\"status\":\"completed\"," ++
            "\"text\":\"woke\"}}'\nfi\n",
        .{ starts, starts },
    ) });
    const exe_z = try arena.dupeSentinel(u8, subagent_exe, 0);
    try testing.expectEqual(@as(c_int, 0), c.chmod(exe_z, 0o755));
    {
        const s_db = try session_module.db_path(arena, root, SESSION);
        var writer = try session_module.Writer.open(gpa, io, s_db, SESSION, 1);
        writer.close();
    }
    const db_path = try paths.project_file(arena, .native, root, .project_db);
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(db_path).?);
    var refusal: store.Refusal = undefined;
    const db_z = try arena.dupeSentinel(u8, db_path, 0);
    var db = try store.open(.project, db_z, .read_write, &refusal);
    defer db.close();
    var clock: @import("../clock.zig").FakeClock = .{ .wall = 1_000 };

    var stub: StubStarter = .{};
    var ready: Ready = .{};
    var code: u8 = 99;
    var thread: ?std.Thread = try start_subagent_host(
        root,
        &resolved,
        listen_dir,
        records_dir,
        subagent_exe,
        &clock,
        &stub,
        &ready,
        &code,
    );
    defer if (thread) |running| {
        host.request_stop();
        running.join();
    };
    try ready.wait(io);
    var ports_buffer: [4]u16 = undefined;
    var ports = try db_module.bell_ports(db, requests.SCHEDULER_BELL, &ports_buffer);
    try testing.expectEqual(@as(usize, 1), ports.len);
    var run: run_module.Run = .{ .restart = .temporary, .worktree = false };
    defer run.deinit(gpa);
    try run.set(gpa, "id", "yw_wait1");
    try run.set(gpa, "parent", "sup:s_1");
    try run.set(gpa, "name", "sleeper");
    try run.set(gpa, "task", "wait");
    _ = try requests.send(db, gpa, "sup:s_1", .{ .kind = .start, .run = run }, 1_000);
    const socket_path = try paths.join(arena, .native, &.{ listen_dir, host.SOCKET_FILE });
    const Connect = struct {
        fn open(path: []const u8) !LineIn {
            var c_in: LineIn = .{ .fd = try unix_socket.connect(path) };
            errdefer host.fd_module.close(c_in.fd);
            var buf: [256]u8 = undefined;
            _ = try result_of(try send_request(
                &c_in,
                &buf,
                1,
                "initialize",
                "{\"protocol_version\":1}",
            ));
            try c_in.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");
            _ = try result_of(try send_request(
                &c_in,
                &buf,
                2,
                "session/subscribe",
                "{\"session\":\"s_1\",\"snapshot\":\"none\"}",
            ));
            return c_in;
        }
    };
    var bell = try Bell.open(io);
    defer bell.close(io);
    const Sleep = struct {
        fn state(db_handle: db_module.Db) !?run_module.Run {
            const rows = try db_module.run_load(db_handle, gpa, false);
            defer gpa.free(rows);
            var found: ?run_module.Run = null;
            for (rows) |*row| {
                if (found == null and std.mem.eql(u8, row.id, "yw_wait1")) {
                    found = row.*;
                } else row.deinit(gpa);
            }
            return found;
        }
    };
    {
        var client = try Connect.open(socket_path);
        defer host.fd_module.close(client.fd);
        bell.ring(io, ports[0]);
        // The wait end line: the run sleeps for a message, and its process is gone.
        _ = try client.expect("\"state\":\"sleeping\"");
        var row = (try Sleep.state(db)) orelse return error.TestNoRun;
        defer row.deinit(gpa);
        try testing.expectEqual(run_module.State.sleeping, row.state);
        try testing.expectEqual(run_module.WaitKind.message, row.wait_kind);
    }
    try testing.expectEqual(@as(usize, 1), try line_count(starts));

    // The host stops and starts again: recover_subagent_roots runs before ready fires.
    host.request_stop();
    thread.?.join();
    thread = null;
    try testing.expectEqual(@as(u8, 0), code);
    ready = .{};
    code = 99;
    thread = try start_subagent_host(
        root,
        &resolved,
        listen_dir,
        records_dir,
        subagent_exe,
        &clock,
        &stub,
        &ready,
        &code,
    );
    try ready.wait(io);
    {
        var row = (try Sleep.state(db)) orelse return error.TestNoRun;
        defer row.deinit(gpa);
        try testing.expectEqual(run_module.State.sleeping, row.state);
        try testing.expectEqual(run_module.WaitKind.message, row.wait_kind);
    }
    try testing.expectEqual(@as(usize, 1), try line_count(starts));

    // A message wakes it: a new process runs the next turn, which completes the run.
    var client2 = try Connect.open(socket_path);
    defer host.fd_module.close(client2.fd);
    _ = try db_module.mail_send(db, .{
        .event_kind = .message,
        .sender = "sup:s_1",
        .recipient = "yw_wait1",
        .text = "go on",
    }, 2_000);
    ports = try db_module.bell_ports(db, requests.SCHEDULER_BELL, &ports_buffer);
    try testing.expectEqual(@as(usize, 1), ports.len);
    bell.ring(io, ports[0]);
    const updates_max = 32;
    for (0..updates_max) |_| {
        if (try line_count(starts) >= 2) break;
        _ = try client2.expect("\"type\":\"subagent.updated\"");
    }
    try testing.expect(try line_count(starts) >= 2);
}

/// Sends a request and reads lines until both its reply and a `subagent.updated` event with
/// `state` came, in any order. Returns the reply, copied to `reply_buffer`.
fn request_and_update(
    client: *LineIn,
    buffer: []u8,
    reply_buffer: []u8,
    id: u32,
    method: []const u8,
    params: []const u8,
    state: []const u8,
) ![]const u8 {
    try client.send(try std.mem.print(
        buffer,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}\n",
        .{ id, method, params },
    ));
    var id_needle: [32]u8 = undefined;
    const id_text = try std.mem.print(&id_needle, "\"id\":{d},", .{id});
    var state_needle: [48]u8 = undefined;
    const state_text = try std.mem.print(&state_needle, "\"state\":\"{s}\"", .{state});
    var reply: ?[]const u8 = null;
    var updated = false;
    for (0..LINES_MAX) |_| {
        const line = try client.next();
        if (std.mem.find(u8, line, id_text) != null) {
            @memcpy(reply_buffer[0..line.len], line);
            reply = reply_buffer[0..line.len];
        } else if (std.mem.find(u8, line, "\"type\":\"subagent.updated\"") != null and
            std.mem.find(u8, line, state_text) != null)
        {
            // The whole line is one JSON value: no closing brace is missing.
            const Event = struct {
                params: struct { type: []const u8, data: struct { state: []const u8 } },
            };
            const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
            const parsed = try std.json.parseFromSlice(Event, testing.allocator, line, options);
            defer parsed.deinit();
            try testing.expectEqualStrings("subagent.updated", parsed.value.params.type);
            try testing.expectEqualStrings(state, parsed.value.params.data.state);
            updated = true;
        }
        if (updated) if (reply) |text| return text;
    }
    return error.NotFound;
}

/// Asks subagents/list until the subagent shows `state`. Returns the last list reply.
fn list_until(client: *LineIn, buffer: []u8, id: *u32, state: []const u8) ![]const u8 {
    var needle_buffer: [48]u8 = undefined;
    const needle = try std.mem.print(&needle_buffer, "\"state\":\"{s}\"", .{state});
    const updates_max = 32;
    for (0..updates_max) |_| {
        id.* += 1;
        const reply = try send_request(
            client,
            buffer,
            id.*,
            "subagents/list",
            "{\"session\":\"s_1\"}",
        );
        if (std.mem.find(u8, reply, needle) != null) return reply;
        _ = try client.expect("\"type\":\"subagent.updated\"");
    }
    return error.NotFound;
}

// no reference test: git grep -n 'subagents/list' a0301b53d -- 'src/*test*.odin'
test "host subagents: list, pause, resume, cancel and discard emit subagent.updated" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;

    var random: [4]u8 = undefined;
    io.random(&random);
    var base_buffer: [64]u8 = undefined;
    const base = try std.mem.print(
        &base_buffer,
        "/tmp/yv_{x:0>8}",
        .{std.mem.readInt(u32, &random, .little)},
    );
    try std.Io.Dir.cwd().createDirPath(io, base);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};
    const root = try paths.real_path(gpa, io, base);
    defer gpa.free(root);
    const listen_dir = try paths.join(gpa, .native, &.{ root, "l" });
    defer gpa.free(listen_dir);
    {
        const db = try session_module.db_path(gpa, root, SESSION);
        defer gpa.free(db);
        var writer = try session_module.Writer.open(gpa, io, db, SESSION, 1);
        writer.close();
    }
    var resolved = try project.resolve(gpa, io, root, true);
    defer resolved.deinit(gpa);

    // The fake subagent runner: it takes any arguments and runs until it is stopped.
    const subagent_exe = try paths.join(gpa, .native, &.{ root, "fake_subagent" });
    defer gpa.free(subagent_exe);
    try std.Io.Dir.cwd().writeFile(
        io,
        .{ .sub_path = subagent_exe, .data = "#!/bin/sh\nexec sleep 30\n" },
    );
    const subagent_exe_z = try gpa.dupeSentinel(u8, subagent_exe, 0);
    defer gpa.free(subagent_exe_z);
    try testing.expectEqual(@as(c_int, 0), c.chmod(subagent_exe_z, 0o755));

    var stub: StubStarter = .{};
    var ready: Ready = .{};
    var system_clock: SystemClock = .init(io);
    var code: u8 = 99;
    const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
        .listen_dir = listen_dir,
        .projects = &.{.{ .id = &resolved.id, .root = root }},
        .starter = stub.starter(),
        .clock = system_clock.clock(),
        .build = "test",
        .ready = Ready.on_ready,
        .ready_context = &ready,
        .pool_threads = 1,
        .subagent_exe = subagent_exe,
    }, &code });
    var joined = false;
    defer if (!joined) {
        host.request_stop();
        thread.join();
    };
    try ready.wait(testing.io);

    const socket_path = try paths.join(gpa, .native, &.{ listen_dir, host.SOCKET_FILE });
    defer gpa.free(socket_path);
    var client: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    defer host.fd_module.close(client.fd);
    var buffer: [1024]u8 = undefined;
    var reply_buffer: [1 << 16]u8 = undefined;
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":" ++
        "{\"protocol_version\":1}}\n");
    _ = try client.expect("\"id\":1,");
    try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");
    _ = try send_request(
        &client,
        &buffer,
        2,
        "session/subscribe",
        "{\"session\":\"s_1\",\"snapshot\":\"none\"}",
    );

    // No subagent yet: an empty list, which leaves its member out.
    try testing.expectEqualStrings("{}", try result_of(try send_request(
        &client,
        &buffer,
        3,
        "subagents/list",
        "{\"session\":\"s_1\"}",
    )));

    const started = try send_request(
        &client,
        &buffer,
        4,
        "subagents/start",
        "{\"session\":\"s_1\",\"task\":\"do\",\"plan\":2,\"step\":3}",
    );
    var run_buffer: [32]u8 = undefined;
    const run_id = blk: {
        const Reply = struct { result: struct { session: []const u8 } };
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const parsed = try codec.decode(Reply, arena_state.allocator(), started, null);
        @memcpy(run_buffer[0..parsed.result.session.len], parsed.result.session);
        break :blk run_buffer[0..parsed.result.session.len];
    };
    var params_buffer: [64]u8 = undefined;
    const params = try std.mem.print(&params_buffer, "{{\"session\":\"{s}\"}}", .{run_id});

    var id: u32 = 10;
    const running = try list_until(&client, &buffer, &id, "running");
    {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const listed = try codec.decode(
            protocol.SubagentsListResult,
            arena_state.allocator(),
            try result_of(running),
            null,
        );
        try testing.expectEqual(@as(usize, 1), listed.subagents.len);
        const w = listed.subagents[0];
        try testing.expectEqualStrings(run_id, w.session);
        try testing.expectEqualStrings("running", w.state);
        try testing.expectEqual(@as(?i64, 2), w.plan);
        try testing.expectEqual(@as(?i64, 3), w.step);
        try testing.expectEqualStrings("do", w.task);
        try testing.expectEqualStrings("subagent", w.agent);
        try testing.expectEqualStrings("running", w.phase);
        try testing.expectEqualStrings("working", w.reason);
        try testing.expectEqualStrings("sup:s_1", w.parent_id);
        try testing.expect(w.started_ms > 0);
    }

    // Pause: its process ends and it sleeps; resume: it runs again.
    try testing.expectEqualStrings("{}", try result_of(try request_and_update(
        &client,
        &buffer,
        &reply_buffer,
        100,
        "subagents/pause",
        params,
        "sleeping",
    )));
    _ = try list_until(&client, &buffer, &id, "sleeping");
    try testing.expectEqualStrings("{}", try result_of(try request_and_update(
        &client,
        &buffer,
        &reply_buffer,
        101,
        "subagents/resume",
        params,
        "running",
    )));
    _ = try list_until(&client, &buffer, &id, "running");

    // Change model: the user picks a running subagent's model and thinking value; a bad model, a
    // bad thinking value and an unknown subagent are refused with the reference texts.
    // reference: src/subagent_host/set_model_test.odin:90 (test_set_model_refused: "bad model",
    // "no subagent", "the user may"); texts: src/subagent_host/set_model.odin:51, :82, :116.
    var pick_buffer: [160]u8 = undefined;
    const pick = try std.mem.print(
        &pick_buffer,
        "{{\"session\":\"{s}\",\"model\":\"fake/picked\",\"thinking\":\"high\"}}",
        .{run_id},
    );
    try testing.expectEqualStrings(
        "{}",
        try result_of(try send_request(&client, &buffer, 110, "subagents/set_model", pick)),
    );
    const picked = try send_request(
        &client,
        &buffer,
        111,
        "subagents/list",
        "{\"session\":\"s_1\"}",
    );
    try testing.expect(std.mem.find(u8, picked, "\"model\":\"fake/picked\"") != null);
    const bad_model = try std.mem.print(
        &pick_buffer,
        "{{\"session\":\"{s}\",\"model\":\"nomodel\"}}",
        .{run_id},
    );
    const refused_model = try send_request(&client, &buffer, 112, "subagents/set_model", bad_model);
    try testing.expect(std.mem.find(
        u8,
        refused_model,
        "\"message\":\"bad model \\\"nomodel\\\": use provider/id\"",
    ) != null);
    const bad_thinking = try std.mem.print(
        &pick_buffer,
        "{{\"session\":\"{s}\",\"thinking\":\"huge\"}}",
        .{run_id},
    );
    const refused_thinking =
        try send_request(&client, &buffer, 113, "subagents/set_model", bad_thinking);
    try testing.expect(std.mem.find(
        u8,
        refused_thinking,
        "\"message\":\"bad thinking \\\"huge\\\": use adaptive, off, low, medium, high or " ++
            "xhigh\"",
    ) != null);
    const nobody = try send_request(
        &client,
        &buffer,
        114,
        "subagents/set_model",
        "{\"session\":\"yw_none\",\"model\":\"a/b\"}",
    );
    const no_subagent = "\"message\":\"no subagent \\\"yw_none\\\"\"";
    try testing.expect(std.mem.find(u8, nobody, no_subagent) != null);
    try testing.expect(std.mem.find(u8, nobody, "\"kind\":\"not_found\"") != null);

    // Cancel: it ends, and the event says so.
    try testing.expectEqualStrings("{}", try result_of(try request_and_update(
        &client,
        &buffer,
        &reply_buffer,
        102,
        "subagents/cancel",
        params,
        "cancelled",
    )));
    // An ended subagent leaves the list: the list shows live subagents only.
    try list_until_gone(&client, &buffer, &id, run_id);
    // An ended subagent keeps a new model for its next resume.
    // reference: src/subagent_host/set_model_test.odin:110 (test_set_model_ended_resumes)
    const ended_pick = try std.mem.print(
        &pick_buffer,
        "{{\"session\":\"{s}\",\"model\":\"fake/after\"}}",
        .{run_id},
    );
    try testing.expectEqualStrings(
        "{}",
        try result_of(try send_request(&client, &buffer, 115, "subagents/set_model", ended_pick)),
    );
    // A person resumes an ended subagent: it runs again. A cancel ends it again; a second cancel
    // changes nothing; an unknown one is not found.
    // reference: src/subagent_host/scheduler.odin:488 (a user resume needs no command right),
    // :528 and src/subagent_host/actor.odin:298 (a resume queues an ended run again).
    try testing.expectEqualStrings("{}", try result_of(try request_and_update(
        &client,
        &buffer,
        &reply_buffer,
        103,
        "subagents/resume",
        params,
        "running",
    )));
    const resumed = try list_until(&client, &buffer, &id, "running");
    try testing.expect(std.mem.find(u8, resumed, "\"model\":\"fake/after\"") != null);
    try testing.expectEqualStrings("{}", try result_of(try request_and_update(
        &client,
        &buffer,
        &reply_buffer,
        117,
        "subagents/cancel",
        params,
        "cancelled",
    )));
    try list_until_gone(&client, &buffer, &id, run_id);
    try testing.expectEqualStrings(
        "{}",
        try result_of(try send_request(&client, &buffer, 104, "subagents/cancel", params)),
    );
    // reference: src/subagent_host/scheduler.odin:487 (`no subagent %q`)
    const no_resume = try send_request(
        &client,
        &buffer,
        118,
        "subagents/resume",
        "{\"session\":\"yw_none\"}",
    );
    try testing.expect(std.mem.find(u8, no_resume, no_subagent) != null);
    try testing.expect(std.mem.find(u8, no_resume, "\"kind\":\"not_found\"") != null);
    const unknown = try send_request(
        &client,
        &buffer,
        105,
        "subagents/cancel",
        "{\"session\":\"yw_none\"}",
    );
    try testing.expect(std.mem.find(u8, unknown, "\"kind\":\"not_found\"") != null);

    // Discard of a live subagent ends it too.
    const second = try send_request(
        &client,
        &buffer,
        106,
        "subagents/start",
        "{\"session\":\"s_1\",\"task\":\"two\"}",
    );
    const second_id = blk: {
        const key = "\"session\":\"";
        const start = (std.mem.find(u8, second, key) orelse return error.NoSession) + key.len;
        const end = std.mem.findScalarPos(u8, second, start, '"') orelse return error.NoSession;
        @memcpy(run_buffer[0 .. end - start], second[start..end]);
        break :blk run_buffer[0 .. end - start];
    };
    const second_params = try std.mem.print(
        &params_buffer,
        "{{\"session\":\"{s}\"}}",
        .{second_id},
    );
    try testing.expectEqualStrings("{}", try result_of(try request_and_update(
        &client,
        &buffer,
        &reply_buffer,
        107,
        "subagents/discard",
        second_params,
        "cancelled",
    )));

    host.request_stop();
    thread.join();
    joined = true;
    try testing.expectEqual(@as(u8, 0), code);
}

/// Runs `git -C root args`; true: it exited 0.
fn git_ok(io: std.Io, root: []const u8, args: []const []const u8) !bool {
    var memory: [1 << 16]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&memory);
    var argv: [12][]const u8 = undefined;
    argv[0] = "-C";
    argv[1] = root;
    @memcpy(argv[2..][0..args.len], args);
    const result = try @import("safe_root").run_git(fixed.allocator(), io, .{
        .args = argv[0 .. 2 + args.len],
        .stdout_limit = .limited(1 << 12),
        .stderr_limit = .limited(1 << 12),
        .timeout = @import("../subagent/prep.zig").git_deadline(io),
    });
    return result.term.eql(.success);
}

/// Asks subagents/list until run `run` shows `state`.
fn list_until_run(
    client: *LineIn,
    buffer: []u8,
    id: *u32,
    run: []const u8,
    state: []const u8,
) !void {
    var needle_buffer: [96]u8 = undefined;
    const needle = try std.mem.print(
        &needle_buffer,
        "\"session\":\"{s}\",\"state\":\"{s}\"",
        .{ run, state },
    );
    const updates_max = 32;
    for (0..updates_max) |_| {
        id.* += 1;
        const reply = try send_request(
            client,
            buffer,
            id.*,
            "subagents/list",
            "{\"session\":\"s_1\"}",
        );
        if (std.mem.find(u8, reply, needle) != null) return;
        _ = try client.expect("\"type\":\"subagent.updated\"");
    }
    return error.NotFound;
}

/// Asks subagents/list until run `run` is not in it: an ended run leaves the list.
fn list_until_gone(client: *LineIn, buffer: []u8, id: *u32, run: []const u8) !void {
    var needle_buffer: [64]u8 = undefined;
    const needle = try std.mem.print(&needle_buffer, "\"session\":\"{s}\"", .{run});
    const updates_max = 32;
    for (0..updates_max) |_| {
        id.* += 1;
        const reply = try send_request(
            client,
            buffer,
            id.*,
            "subagents/list",
            "{\"session\":\"s_1\"}",
        );
        if (std.mem.find(u8, reply, "\"result\":{") == null) return error.NoList;
        if (std.mem.find(u8, reply, needle) == null) return;
        _ = try client.expect("\"type\":\"subagent.updated\"");
    }
    return error.NotFound;
}

test "host subagents: discard removes uncommitted tree and branch; refused cleanup conflicts" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    const store = @import("../store/store.zig");
    const db_module = @import("../subagent/db.zig");
    const requests = @import("../subagent/requests.zig");
    const Bell = @import("../subagent/bell.zig");
    const Prep = @import("../subagent/prep.zig");
    const Run = @import("../subagent/run.zig").Run;

    var random: [4]u8 = undefined;
    io.random(&random);
    var base_buffer: [64]u8 = undefined;
    const base = try std.mem.print(
        &base_buffer,
        "/tmp/yg_{x:0>8}",
        .{std.mem.readInt(u32, &random, .little)},
    );
    try std.Io.Dir.cwd().createDirPath(io, base);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};
    const root = try paths.real_path(gpa, io, base);
    defer gpa.free(root);
    const listen_dir = try paths.join(gpa, .native, &.{ root, "l" });
    defer gpa.free(listen_dir);
    {
        const db = try session_module.db_path(gpa, root, SESSION);
        defer gpa.free(db);
        var writer = try session_module.Writer.open(gpa, io, db, SESSION, 1);
        writer.close();
    }
    var resolved = try project.resolve(gpa, io, root, true);
    defer resolved.deinit(gpa);
    const who = [_][]const u8{ "-c", "user.email=t@t", "-c", "user.name=t" };
    try testing.expect(try git_ok(io, root, &.{ "init", "-q" }));
    try testing.expect(try git_ok(io, root, &(who ++
        [_][]const u8{ "commit", "-q", "--allow-empty", "-m", "init" })));

    const subagent_exe = try paths.join(gpa, .native, &.{ root, "fake_subagent" });
    defer gpa.free(subagent_exe);
    try std.Io.Dir.cwd().writeFile(
        io,
        .{ .sub_path = subagent_exe, .data = "#!/bin/sh\nexec sleep 30\n" },
    );
    const subagent_exe_z = try gpa.dupeSentinel(u8, subagent_exe, 0);
    defer gpa.free(subagent_exe_z);
    try testing.expectEqual(@as(c_int, 0), c.chmod(subagent_exe_z, 0o755));

    const db_path = try paths.project_file(gpa, .native, root, .project_db);
    defer gpa.free(db_path);
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(db_path).?);
    const db_path_z = try gpa.dupeSentinel(u8, db_path, 0);
    defer gpa.free(db_path_z);
    var refusal: store.Refusal = undefined;
    var db = try store.open(.project, db_path_z, .read_write, &refusal);
    defer db.close();

    const records_dir = try paths.join(gpa, .native, &.{ listen_dir, "procs" });
    defer gpa.free(records_dir);
    try std.Io.Dir.cwd().createDirPath(io, records_dir);
    try host.records.write_subagent_roots(io, records_dir, &.{root});

    // A run whose tree a person kept, and that runs again (as after a resume): the host's
    // restart queues it, and it runs with its cleanup done.
    const kept_tree = try paths.join(gpa, .native, &.{ root, Prep.TREES_DIR, "yw_kept" });
    defer gpa.free(kept_tree);
    try testing.expect(try git_ok(io, root, &.{ "worktree", "add", "-q", "-b", Prep.BRANCH_PREFIX ++
        "yw_kept", kept_tree, "HEAD" }));
    try db_module.run_put(db, gpa, &.{
        .id = "yw_kept",
        .parent = "sup:s_1",
        .task = "t",
        .state = .running,
        .worktree = true,
        .wt_path = kept_tree,
        .wt_branch = Prep.BRANCH_PREFIX ++ "yw_kept",
        .cleanup = .done,
        .cleanup_why = "kept by you: its worktrees and branches stay",
    }, SESSION, null);

    var stub: StubStarter = .{};
    var ready: Ready = .{};
    var system_clock: SystemClock = .init(io);
    var code: u8 = 99;
    const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
        .listen_dir = listen_dir,
        .records_dir = records_dir,
        .projects = &.{.{ .id = &resolved.id, .root = root }},
        .starter = stub.starter(),
        .clock = system_clock.clock(),
        .build = "test",
        .ready = Ready.on_ready,
        .ready_context = &ready,
        .pool_threads = 1,
        .subagent_exe = subagent_exe,
    }, &code });
    var joined = false;
    defer if (!joined) {
        host.request_stop();
        thread.join();
    };
    try ready.wait(testing.io);

    const socket_path = try paths.join(gpa, .native, &.{ listen_dir, host.SOCKET_FILE });
    defer gpa.free(socket_path);
    var client: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    defer host.fd_module.close(client.fd);
    var buffer: [1024]u8 = undefined;
    var reply_buffer: [1 << 16]u8 = undefined;
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":" ++
        "{\"protocol_version\":1}}\n");
    _ = try client.expect("\"id\":1,");
    try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");
    _ = try send_request(
        &client,
        &buffer,
        2,
        "session/subscribe",
        "{\"session\":\"s_1\",\"snapshot\":\"none\"}",
    );

    // A run with its own tree, as a subagent's start tool asks for it.
    var run: Run = .{};
    defer run.deinit(gpa);
    try run.set(gpa, "id", "yw_gone");
    try run.set(gpa, "parent", "sup:s_1");
    try run.set(gpa, "task", "do");
    run.worktree = true;
    const call = try requests.send(
        db,
        gpa,
        "sup:s_1",
        .{ .kind = .start, .run = run },
        system_clock.clock().wall_ms(),
    );
    var ports_buffer: [4]u16 = undefined;
    const ports = try db_module.bell_ports(db, requests.SCHEDULER_BELL, &ports_buffer);
    try testing.expectEqual(@as(usize, 1), ports.len);
    var bell = try Bell.open(io);
    defer bell.close(io);
    try db_module.bell_put(db, bell.port(), "sup:s_1", @intCast(c.getpid()));
    bell.ring(io, ports[0]);
    var started: ?db_module.Mail = null;
    const bell_waits_max = 32;
    for (0..bell_waits_max) |_| {
        started = try db_module.reply_take(db, gpa, call);
        if (started != null) break;
        try wait_bell(&bell);
    }
    var got = started orelse return error.NoReply;
    defer got.deinit(gpa);
    try testing.expectEqualStrings("{\"ok\":true,\"id\":\"yw_gone\",\"error\":\"\"}", got.text);

    var id: u32 = 10;
    try list_until_run(&client, &buffer, &id, "yw_gone", "running");
    try list_until_run(&client, &buffer, &id, "yw_kept", "running");
    const tree = try paths.join(gpa, .native, &.{ root, Prep.TREES_DIR, "yw_gone" });
    defer gpa.free(tree);
    const file = try paths.join(gpa, .native, &.{ tree, "new.txt" });
    defer gpa.free(file);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = "work" });

    // Discard: the run ends, then the cleanup removes the dirty tree and its branch with force.
    try testing.expectEqualStrings("{}", try result_of(try request_and_update(
        &client,
        &buffer,
        &reply_buffer,
        100,
        "subagents/discard",
        "{\"session\":\"yw_gone\"}",
        "cancelled",
    )));
    var removed = false;
    const flushes_max = 8;
    for (0..flushes_max) |round| {
        const tree_gone = if (std.Io.Dir.cwd().statFile(io, tree, .{})) |_| false else |_| true;
        if (tree_gone and !try git_ok(
            io,
            root,
            &.{ "rev-parse", "--verify", "-q", Prep.BRANCH_PREFIX ++ "yw_gone" },
        )) {
            removed = true;
            break;
        }
        // Ring the scheduler bell so Cleaner.sweep submits, then flush the 1-thread FIFO pool.
        bell.ring(io, ports[0]);
        _ = try result_of(try send_request(
            &client,
            &buffer,
            @intCast(200 + round),
            "session/subscribe",
            "{\"session\":\"s_1\",\"snapshot\":\"full\"}",
        ));
    }
    try testing.expect(removed);

    // A discard whose cleanup is refused: the run is cancelled first, and the cancel stays;
    // the reply is conflict, and the kept tree and its branch stay.
    const refused = try send_request(
        &client,
        &buffer,
        101,
        "subagents/discard",
        "{\"session\":\"yw_kept\"}",
    );
    try testing.expect(std.mem.find(u8, refused, "\"kind\":\"conflict\"") != null);
    try testing.expect(std.mem.find(u8, refused, "the run does not wait for its cleanup") != null);
    // It ran before the discard: it leaves the list of live subagents when the cancel ends it.
    try list_until_gone(&client, &buffer, &id, "yw_kept");
    _ = try std.Io.Dir.cwd().statFile(io, kept_tree, .{});
    try testing.expect(try git_ok(io, root, &.{ "rev-parse", "--verify", "-q", Prep.BRANCH_PREFIX ++
        "yw_kept" }));

    host.request_stop();
    thread.join();
    joined = true;
    try testing.expectEqual(@as(u8, 0), code);
}

// no reference test: `git grep -n 'session/read' a0301b53d -- '*_test.odin'` sends no root.
// Expected from the reference host: a `root` member registers its project before the
// session lookup, and that project is the one searched (src/host/host.odin:339,381); the
// app's resume handshake sends it (src/host_conn/host_conn_unix.odin:73).
// no reference test: git grep '"root"' a0301b53d -- 'src/host/*_test.odin':
// only session/create takes a root there.
test "host: session/read with root opens a session of a project the host did not know" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    const safe_root = @import("safe_root");
    var storage: std.heap.ArenaAllocator = .init(gpa);
    defer storage.deinit();
    const arena = storage.allocator();
    const root = try safe_root.create(arena, io, null);
    const cwd: std.Io.Dir = .cwd();
    defer cwd.deleteTree(io, root) catch |err|
        std.log.warn("session/read root test: remove {s}: {t}", .{ root, err });
    const listen_dir = try arena.print("{s}/l", .{root});
    const state = try arena.print("{s}/s", .{root});
    try safe_root.init_git(gpa, io, root, root);
    try safe_root.require(gpa, io, .{ .root = root, .project = root, .paths = &.{
        listen_dir, state,
    } });
    try cwd.createDirPath(io, state);
    const db_path = try session_module.db_path(gpa, root, "s_1");
    defer gpa.free(db_path);
    var writer = try session_module.Writer.open(gpa, io, db_path, "s_1", 1);
    writer.close();

    var stub: StubStarter = .{};
    var ready: Ready = .{};
    var system_clock: SystemClock = .init(io);
    var code: u8 = 99;
    const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
        .listen_dir = listen_dir,
        .projects = &.{},
        .starter = stub.starter(),
        .clock = system_clock.clock(),
        .build = "test",
        .state_root = state,
        .ready = Ready.on_ready,
        .ready_context = &ready,
        .pool_threads = 1,
    }, &code });
    defer {
        host.request_stop();
        thread.join();
    }
    try ready.wait(testing.io);
    const socket_path = try paths.join(gpa, .native, &.{ listen_dir, host.SOCKET_FILE });
    defer gpa.free(socket_path);
    var client: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    defer host.fd_module.close(client.fd);
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":" ++
        "{\"protocol_version\":1}}\n");
    _ = try client.expect("\"id\":1,");
    try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");

    // No root: no project of the host holds the session.
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/read\",\"params\":" ++
        "{\"session\":\"s_1\"}}\n");
    const missing = try client.expect("\"id\":2,");
    try testing.expect(std.mem.find(u8, missing, "no such session") != null);
    try testing.expectEqual(0, stub.starts.load(.acquire));

    // With root: the host registers the project and serves session/read directly without
    // spawning a cold runner.
    var line_buffer: [1 << 12]u8 = undefined;
    try client.send(try std.mem.print(
        &line_buffer,
        "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/read\",\"params\":" ++
            "{{\"session\":\"s_1\",\"root\":\"{s}\"}}}}\n",
        .{root},
    ));
    const opened = try client.expect("\"id\":3,");
    try testing.expect(std.mem.find(u8, opened, "\"id\":\"s_1\"") != null);
    try testing.expectEqual(@as(u32, 0), stub.starts.load(.acquire));

    // A runner-only method now starts the session's runner in the newly registered project.
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"commands/list\",\"params\":" ++
        "{\"session\":\"s_1\"}}\n");
    _ = try stub.wait_runner_fd(testing.io);
    var runner: LineIn = .{ .fd = stub.runner_fd.load(.acquire) };
    try testing.expect(runner.fd >= 0);
    defer host.fd_module.close(runner.fd);
    try testing.expectEqualStrings("s_1", stub.session[0..stub.session_len]);
    const forwarded = try runner.expect("\"method\":\"commands/list\"");
    const id_start = (std.mem.find(u8, forwarded, "\"id\":") orelse return error.NoId) + 5;
    var id_end = id_start;
    while (id_end < forwarded.len and forwarded[id_end] >= '0' and
        forwarded[id_end] <= '9') id_end += 1;
    try runner.send(try std.mem.print(
        &line_buffer,
        "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{}}}}\n",
        .{forwarded[id_start..id_end]},
    ));
    const stats_reply = try client.expect("\"id\":4,");
    try testing.expect(std.mem.find(u8, stats_reply, "\"result\":{}") != null);
}

test "host subagents: subagent.updated is durable and replays via after_seq" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;

    var random: [4]u8 = undefined;
    io.random(&random);
    var base_buffer: [64]u8 = undefined;
    const base = try std.mem.print(
        &base_buffer,
        "/tmp/yd_{x:0>8}",
        .{std.mem.readInt(u32, &random, .little)},
    );
    try std.Io.Dir.cwd().createDirPath(io, base);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};
    const root = try paths.real_path(gpa, io, base);
    defer gpa.free(root);
    const listen_dir = try paths.join(gpa, .native, &.{ root, "l" });
    defer gpa.free(listen_dir);
    // The test is the root session's runner: it holds the session's writer.
    const db_path = try session_module.db_path(gpa, root, SESSION);
    defer gpa.free(db_path);
    var writer = try session_module.Writer.open(gpa, io, db_path, SESSION, 1);
    defer writer.close();
    var resolved = try project.resolve(gpa, io, root, true);
    defer resolved.deinit(gpa);

    const subagent_exe = try paths.join(gpa, .native, &.{ root, "fake_subagent" });
    defer gpa.free(subagent_exe);
    try std.Io.Dir.cwd().writeFile(
        io,
        .{ .sub_path = subagent_exe, .data = "#!/bin/sh\nexec sleep 30\n" },
    );
    const subagent_exe_z = try gpa.dupeSentinel(u8, subagent_exe, 0);
    defer gpa.free(subagent_exe_z);
    try testing.expectEqual(@as(c_int, 0), c.chmod(subagent_exe_z, 0o755));

    var stub: StubStarter = .{};
    var ready: Ready = .{};
    var system_clock: SystemClock = .init(io);
    var code: u8 = 99;
    const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
        .listen_dir = listen_dir,
        .projects = &.{.{ .id = &resolved.id, .root = root }},
        .starter = stub.starter(),
        .clock = system_clock.clock(),
        .build = "test",
        .ready = Ready.on_ready,
        .ready_context = &ready,
        .pool_threads = 1,
        .subagent_exe = subagent_exe,
    }, &code });
    var joined = false;
    defer if (!joined) {
        host.request_stop();
        thread.join();
    };
    try ready.wait(testing.io);

    const socket_path = try paths.join(gpa, .native, &.{ listen_dir, host.SOCKET_FILE });
    defer gpa.free(socket_path);
    var client: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    var client_open = true;
    defer if (client_open) host.fd_module.close(client.fd);
    var buffer: [1024]u8 = undefined;
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":" ++
        "{\"protocol_version\":1}}\n");
    _ = try client.expect("\"id\":1,");
    try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");
    _ = try send_request(
        &client,
        &buffer,
        2,
        "session/subscribe",
        "{\"session\":\"s_1\",\"snapshot\":\"none\"}",
    );

    // A runner method starts the root session's runner; its reply makes it live.
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"commands/list\",\"params\":" ++
        "{\"session\":\"s_1\"}}\n");
    _ = try stub.wait_runner_fd(testing.io);
    var runner: LineIn = .{ .fd = stub.runner_fd.load(.acquire) };
    try testing.expect(runner.fd >= 0);
    defer host.fd_module.close(runner.fd);
    const forwarded = try runner.expect("\"method\":\"commands/list\"");
    const id_start = (std.mem.find(u8, forwarded, "\"id\":") orelse return error.NoId) + 5;
    var id_end = id_start;
    while (id_end < forwarded.len and forwarded[id_end] >= '0' and
        forwarded[id_end] <= '9') id_end += 1;
    var line_buffer: [1 << 12]u8 = undefined;
    try runner.send(try std.mem.print(
        &line_buffer,
        "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{}}}}\n",
        .{forwarded[id_start..id_end]},
    ));
    _ = try client.expect("\"id\":3,");

    // A subagent starts and is cancelled: the runner gets each change as the host's note.
    const started = try send_request(
        &client,
        &buffer,
        4,
        "subagents/start",
        "{\"session\":\"s_1\",\"task\":\"do\"}",
    );
    var run_buffer: [32]u8 = undefined;
    const run_id = blk: {
        const key = "\"session\":\"";
        const start = (std.mem.find(u8, started, key) orelse return error.NoSession) + key.len;
        const end = std.mem.findScalarPos(u8, started, start, '"') orelse return error.NoSession;
        @memcpy(run_buffer[0 .. end - start], started[start..end]);
        break :blk run_buffer[0 .. end - start];
    };
    var params_buffer: [64]u8 = undefined;
    _ = try send_request(&client, &buffer, 5, "subagents/cancel", try std.mem.print(
        &params_buffer,
        "{{\"session\":\"{s}\"}}",
        .{run_id},
    ));

    // The runner stores each note's event, as a runner does, and sends it with its seq.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Note = struct {
        method: []const u8,
        params: struct { data: protocol.SubagentUpdatedData },
    };
    var cancelled_seq: i64 = 0;
    for (0..LINES_MAX) |_| {
        const line = try runner.expect("\"method\":\"host/subagent.updated\"");
        try testing.expect(std.mem.find(u8, line, "\"id\"") == null);
        const note = try codec.decode(Note, arena, line, null);
        try testing.expectEqualStrings(run_id, note.params.data.session);
        const seq = try writer.append(1, protocol.EventOf(protocol.SubagentUpdatedData){
            .session = SESSION,
            .type = .@"subagent.updated",
            .at = "2026-01-02T03:05:00.000Z",
            .data = note.params.data,
        }, null);
        try runner.send(try std.mem.print(
            &line_buffer,
            "{{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{s}}}\n",
            .{writer.params_json()},
        ));
        if (std.mem.eql(u8, note.params.data.state, "cancelled")) {
            cancelled_seq = seq;
            break;
        }
    }
    try testing.expect(cancelled_seq > 0);
    var needle_buffer: [64]u8 = undefined;
    const seq_needle = try std.mem.print(
        &needle_buffer,
        "\"params\":{{\"seq\":{d},",
        .{cancelled_seq},
    );
    // The live client gets the runner's event, with its seq.
    const live = try client.expect("\"state\":\"cancelled\"");
    try testing.expect(std.mem.find(u8, live, "\"type\":\"subagent.updated\"") != null);
    try testing.expect(std.mem.find(u8, live, seq_needle) != null);

    // The client goes and comes back: a subscribe after the seq before the change replays it.
    host.fd_module.close(client.fd);
    client_open = false;
    var again: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    defer host.fd_module.close(again.fd);
    try again.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":" ++
        "{\"protocol_version\":1}}\n");
    _ = try again.expect("\"id\":1,");
    try again.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");
    var subscribe_buffer: [128]u8 = undefined;
    try again.send(try std.mem.print(&subscribe_buffer, "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method" ++
        "\":\"session/subscribe\",\"params\":{{\"session\":\"s_1\",\"after_seq\":{d},\"snapshot" ++
        "\":\"none\"}}}}\n", .{cancelled_seq - 1}));
    const replayed = try again.expect("\"type\":\"subagent.updated\"");
    try testing.expect(std.mem.find(u8, replayed, seq_needle) != null);
    try testing.expect(std.mem.find(u8, replayed, "\"state\":\"cancelled\"") != null);

    host.request_stop();
    thread.join();
    joined = true;
    try testing.expectEqual(@as(u8, 0), code);
}

/// A main runner's note of capture `seed` (row `row`) of `generation`, in `buffer`, with its
/// newline.
fn oracle_note(buffer: []u8, generation: u32, seed: []const u8, row: i64) ![]const u8 {
    return std.mem.print(buffer, "{{\"jsonrpc\":\"2.0\",\"method\":\"runner/oracle\",\"params\":" ++
        "{{\"seed\":\"{s}\",\"generation\":{d},\"row\":{d}}}}}\n", .{ seed, generation, row });
}

/// A main runner's `x-ymir/oracle` ask of `generation` with seed `seed`, in `buffer`, with its
/// newline.
fn oracle_ask(buffer: []u8, generation: u32, seed: []const u8) ![]const u8 {
    return std.mem.print(buffer, "{{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{{\"sess" ++
        "ion\":\"s_1\",\"type\":\"x-ymir/oracle\",\"at\":\"2026-01-02T03:05:00.000Z\",\"data\":{" ++
        "{\"end\":false,\"session\":\"s_1\",\"seed\":\"{s}\",\"generation\":{d},\"asking\":f" ++
        "alse,\"calls\":[7]}}}}}}\n", .{ seed, generation });
}

/// Main's runner asks: the note of capture `seed` (row `row`), then the event; the client
/// gets the event.
fn oracle_ask_both(
    main: *LineIn,
    client: *LineIn,
    generation: u32,
    seed: []const u8,
    row: i64,
) !void {
    var buffer: [512]u8 = undefined;
    try main.send(try oracle_note(&buffer, generation, seed, row));
    const ask = try oracle_ask(&buffer, generation, seed);
    try main.send(ask);
    try testing.expectEqualStrings(
        std.mem.trimEnd(u8, ask, "\n"),
        try client.expect("x-ymir/oracle"),
    );
}

/// A main runner's `x-ymir/oracle` end of `generation` (one digit).
fn oracle_end(comptime generation: []const u8) []const u8 {
    return "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"session\":\"s_1\",\"type\":" ++
        "\"x-ymir/oracle\",\"at\":\"2026-01-02T03:05:01.000Z\",\"data\":{\"end\":true,\"session" ++
        "\":\"s_1\",\"seed\":\"\",\"generation\":" ++
        generation ++ ",\"asking\":false,\"calls\":[]}}}";
}

/// The app's session/fork side oracle of main with `seed`, request `id`, in `buffer`.
fn oracle_fork(buffer: []u8, id: u32, seed: []const u8) ![]const u8 {
    return std.mem.print(buffer, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"session/" ++
        "fork\",\"params\":{{\"session\":\"s_1\",\"side\":\"oracle\",\"seed\":\"{s}\"}}}}\n", .{
        id,
        seed,
    });
}

/// Waits until the stub started `count` runners; false after about 30 s.
fn starts_reach(stub: *StubStarter, count: u32) bool {
    stub.wait_starts(testing.io, count) catch return false;
    return true;
}

/// True when the host closed the runner socket `fd` of the stub (it reads EOF).
fn runner_closed(fd: c.fd_t) bool {
    var in: LineIn = .{ .fd = fd };
    for (0..LINES_MAX) |_| {
        _ = in.next() catch |err| return err == error.Closed;
    }
    return false;
}

/// The reply line of request `id` (with the comma) refuses the seed with invalid_params.
fn expect_seed_refused(client: *LineIn, comptime id: []const u8) !void {
    const line = try client.expect("\"id\":" ++ id ++ ",");
    try testing.expect(std.mem.find(u8, line, "\"error\"") != null);
    try testing.expect(std.mem.find(u8, line, "seed: not the current capture") != null);
}

test "host oracle: the app forks main's current capture by its seed file's path; a stale, repeated or cancelled seed is refused; an end stops the oracle's runner" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    const store = @import("../store/store.zig");
    const schema = @import("../store/schema.zig");
    const transcript = @import("../agent/transcript.zig");
    const MessageLog = @import("../runner/message_log.zig");
    const metric = @import("../metric.zig");

    var random: [4]u8 = undefined;
    io.random(&random);
    var base_buffer: [64]u8 = undefined;
    const base = try std.mem.print(
        &base_buffer,
        "/tmp/yo_{x:0>8}",
        .{std.mem.readInt(u32, &random, .little)},
    );
    try std.Io.Dir.cwd().createDirPath(io, base);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};
    const root = try paths.real_path(gpa, io, base);
    defer gpa.free(root);
    const listen_dir = try paths.join(gpa, .native, &.{ root, "l" });
    defer gpa.free(listen_dir);

    // Main's session file: the backend row its runner writes at the first open, and two
    // history rows. Row 1 is the capture of the asks; row 2 came after it.
    {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const path = try session_module.db_path(gpa, root, SESSION);
        defer gpa.free(path);
        var writer = try session_module.Writer.open(gpa, io, path, SESSION, 1);
        writer.close();
        var refusal: store.Refusal = .{};
        var db = try store.open(.session, path, .read_write, &refusal);
        defer db.close();
        try db.exec("INSERT INTO setting (key, value, at) VALUES ('backend', '\"fake\"', 1)");
        try store.ensure(db, schema.in_place.agent_message, &refusal);
        var message_log: MessageLog = .{ .db = db };
        for ([_][]const u8{ "which db?", "after the request" }, 0..) |text, index| {
            const rows = try transcript.rows_of(
                arena_state.allocator(),
                .{ .role = .user, .blocks = &.{.{ .text = text }} },
                null,
                .{ .apart = index > 0 },
                1,
            );
            for (rows) |row|
                try testing.expect(message_log.log().append_fn.?(&message_log, 1, row, 0) != null);
        }
    }
    // The seed files main's runner writes: generation 1 of row 1 and of row 2, generation 2
    // of row 1. The host never reads them.
    const seed_1_1 = "/state/oracle/.oracle-11111111-1111-4111-8111-111111111111/context.jsonl";
    const seed_1_2 = "/state/oracle/.oracle-12121212-1212-4212-8212-121212121212/context.jsonl";
    const seed_2_1 = "/state/oracle/.oracle-21212121-2121-4121-8121-212121212121/context.jsonl";
    var line_buffer: [2048]u8 = undefined;
    var resolved = try project.resolve(gpa, io, root, true);
    defer resolved.deinit(gpa);

    var stub: StubStarter = .{};
    var ready: Ready = .{};
    var system_clock: SystemClock = .init(io);
    var code: u8 = 99;
    const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
        .listen_dir = listen_dir,
        .projects = &.{.{ .id = &resolved.id, .root = root }},
        .starter = stub.starter(),
        .clock = system_clock.clock(),
        .build = "test",
        .ready = Ready.on_ready,
        .ready_context = &ready,
        .pool_threads = 1,
    }, &code });
    var joined = false;
    defer if (!joined) {
        host.request_stop();
        thread.join();
    };
    try ready.wait(testing.io);

    const socket_path = try paths.join(gpa, .native, &.{ listen_dir, host.SOCKET_FILE });
    defer gpa.free(socket_path);
    var client: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    defer host.fd_module.close(client.fd);
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":" ++
        "{\"protocol_version\":1}}\n");
    _ = try client.expect("\"id\":1,");
    try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/subscribe\",\"params\":" ++
        "{\"session\":\"s_1\",\"after_seq\":0,\"snapshot\":\"none\"}}\n");
    _ = try client.expect("\"id\":2,");

    // No server serves the method x-ymir/oracle.
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"x-ymir/oracle\",\"params\":" ++
        "{\"session\":\"s_1\"}}\n");
    const unsupported = try client.expect("\"id\":4,");
    try testing.expect(std.mem.find(u8, unsupported, "\"kind\":\"unsupported\"") != null);

    // Main's runner starts for a request.
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"commands/list\",\"params\":" ++
        "{\"session\":\"s_1\"}}\n");
    _ = try stub.wait_runner_fd(testing.io);
    var main: LineIn = .{ .fd = stub.runner_fd.load(.acquire) };
    try testing.expect(main.fd >= 0);
    defer host.fd_module.close(main.fd);
    const forwarded = try main.expect("\"method\":\"commands/list\"");
    const id_start = (std.mem.find(u8, forwarded, "\"id\":") orelse return error.NoId) + 5;
    var id_end = id_start;
    while (id_end < forwarded.len and forwarded[id_end] >= '0' and
        forwarded[id_end] <= '9') id_end += 1;
    var reply_buffer: [128]u8 = undefined;
    try main.send(try std.mem.print(
        &reply_buffer,
        "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{}}}}\n",
        .{forwarded[id_start..id_end]},
    ));
    _ = try client.expect("\"id\":3,");

    // A fork with no ask: no current capture.
    try client.send(try oracle_fork(&line_buffer, 10, seed_1_1));
    try expect_seed_refused(&client, "10");

    // An ask event with no note: the host has no capture of it.
    try main.send(try oracle_ask(&line_buffer, 1, seed_1_1));
    _ = try client.expect("x-ymir/oracle");
    try client.send(try oracle_fork(&line_buffer, 9, seed_1_1));
    try expect_seed_refused(&client, "9");

    // The ask: the host keeps the capture of the note; the subscriber gets the event (not
    // the note); the host forks nothing by itself.
    try oracle_ask_both(&main, &client, 1, seed_1_1, 1);
    try testing.expectEqual(@as(u32, 1), stub.starts.load(.acquire));

    // A seed that is not the current capture gets invalid_params.
    try client.send(try oracle_fork(&line_buffer, 11, seed_1_2));
    try expect_seed_refused(&client, "11");
    try testing.expectEqual(@as(u32, 1), stub.starts.load(.acquire));

    // The app forks the current capture: the host writes the oracle from the capture row and
    // starts its runner.
    const sent = std.Io.Clock.awake.now(io);
    try client.send(try oracle_fork(&line_buffer, 12, seed_1_1));
    const forked = try client.expect("\"id\":12,");
    try testing.expect(std.mem.find(u8, forked, "\"result\":{\"session\":\"o_") != null);
    try testing.expect(starts_reach(&stub, 2));
    const started_ns = sent.durationTo(std.Io.Clock.awake.now(io)).nanoseconds;
    try metric.line("[metric] oracle fork: from session/fork side oracle to the oracle's runner " ++
        "start {d:.3} us", .{@as(f64, @floatFromInt(started_ns)) / 1000.0});
    const oracle_fd = stub.runner_fd.load(.acquire);
    defer host.fd_module.close(oracle_fd);
    const oracle_session = stub.session[0..stub.session_len];
    try testing.expect(std.mem.startsWith(u8, oracle_session, "o_"));
    try testing.expect(std.mem.find(u8, forked, oracle_session) != null);
    {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const path = try session_module.db_path(arena, root, oracle_session);
        var refusal: store.Refusal = .{};
        var db = try store.open(.session, path, .read_write, &refusal);
        defer db.close();
        var statement = try db.prepare("SELECT value FROM setting WHERE key = ?1");
        defer statement.finalize();
        try statement.bind_text(1, "x-ymir/oracle");
        try testing.expect(try statement.step());
        // The setting row: the seed, the source and the generation.
        const setting = try arena.print(
            "{{\"seed\":\"{s}\",\"source\":\"s_1\",\"generation\":1}}",
            .{seed_1_1},
        );
        try testing.expectEqualStrings(setting, statement.column_text(0));
        statement.reset();
        try statement.bind_text(1, "backend");
        try testing.expect(try statement.step());
        try testing.expectEqualStrings("\"fake\"", statement.column_text(0));
        var meta = try db.prepare(
            "SELECT id, parent, fork_seq, (SELECT count(*) FROM event) FROM meta WHERE k = 0",
        );
        defer meta.finalize();
        try testing.expect(try meta.step());
        try testing.expectEqualStrings(oracle_session, meta.column_text(0));
        try testing.expectEqualStrings("s_1", meta.column_text(1));
        try testing.expectEqual(0, meta.column_int(2));
        try testing.expectEqual(0, meta.column_int(3));
        // The capture's messages are the oracle's rows; the row after the capture is not.
        var rows = try db.prepare("SELECT data FROM agent_message ORDER BY n");
        defer rows.finalize();
        try testing.expect(try rows.step());
        try testing.expect(std.mem.find(u8, rows.column_text(0), "which db?") != null);
        try testing.expect(!try rows.step());
    }

    // A second fork of the same seed is invalid_params: its oracle already started.
    try client.send(try oracle_fork(&line_buffer, 13, seed_1_1));
    try expect_seed_refused(&client, "13");

    // The same generation again with another seed: dropped, the first seed stays current.
    try oracle_ask_both(&main, &client, 1, seed_1_2, 2);
    try client.send(try oracle_fork(&line_buffer, 14, seed_1_2));
    try expect_seed_refused(&client, "14");

    // The end cancels generation 1 and stops the oracle's runner at once: its socket closes.
    const end = comptime oracle_end("1");
    try main.send(end ++ "\n");
    try testing.expectEqualStrings(end, try client.expect("x-ymir/oracle"));
    try testing.expect(runner_closed(oracle_fd));
    // A cancelled generation's ask is dropped.
    try oracle_ask_both(&main, &client, 1, seed_1_1, 1);
    try client.send(try oracle_fork(&line_buffer, 15, seed_1_1));
    try expect_seed_refused(&client, "15");

    // Generation 2 forks.
    try oracle_ask_both(&main, &client, 2, seed_2_1, 1);
    try client.send(try oracle_fork(&line_buffer, 16, seed_2_1));
    _ = try client.expect("\"id\":16,\"result\"");
    try testing.expect(starts_reach(&stub, 3));
    const second_fd = stub.runner_fd.load(.acquire);
    defer host.fd_module.close(second_fd);
    // A lower generation after a higher one is dropped.
    try oracle_ask_both(&main, &client, 1, seed_1_2, 2);
    try client.send(try oracle_fork(&line_buffer, 17, seed_1_2));
    try expect_seed_refused(&client, "17");
    try testing.expectEqual(@as(u32, 3), stub.starts.load(.acquire));
    // An end of generation 2 stops the second oracle.
    try main.send(comptime oracle_end("2") ++ "\n");
    _ = try client.expect("x-ymir/oracle");
    try testing.expect(runner_closed(second_fd));

    host.request_stop();
    thread.join();
    joined = true;
    try testing.expectEqual(@as(u8, 0), code);
}

// no reference test: git grep -n 'session/trash\|worktree/create' a0301b53d -- src
test "host gui ops: lock probe, trash, open sessions, summary, cleanup and worktree" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var random: [4]u8 = undefined;
    io.random(&random);
    var base_buffer: [64]u8 = undefined;
    const base = try std.mem.print(
        &base_buffer,
        "/tmp/yg_{x:0>8}",
        .{std.mem.readInt(u32, &random, .little)},
    );
    try std.Io.Dir.cwd().createDirPath(io, base);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};
    const base_real = try paths.real_path(gpa, io, base);
    defer gpa.free(base_real);
    var state_tmp = testing.tmpDir(.{});
    defer state_tmp.cleanup();
    const root = try paths.join(arena, .native, &.{ base_real, "repo" });
    const listen_dir = try paths.join(arena, .native, &.{ base_real, "listen" });
    const state_root = try state_tmp.dir.realPathFileAlloc(io, ".", arena);
    try std.Io.Dir.cwd().createDirPath(io, root);

    // Initialize a real git repo in root so worktree/create can be tested end-to-end.
    const run_git = struct {
        fn call(a: std.mem.Allocator, dir: []const u8, argv: []const []const u8) !void {
            var full: std.ArrayList([]const u8) = .empty;
            try full.appendSlice(a, &.{ "-C", dir });
            try full.appendSlice(a, argv);
            const r = try @import("safe_root").run_git(a, io, .{ .args = full.items });
            try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
        }
    }.call;
    try run_git(arena, root, &.{ "init", "-q", "-b", "main" });
    try run_git(arena, root, &.{ "config", "user.email", "t@example.com" });
    try run_git(arena, root, &.{ "config", "user.name", "Test" });
    const readme = try paths.join(arena, .native, &.{ root, "README.md" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = readme, .data = "hello\n" });
    try run_git(arena, root, &.{ "add", "README.md" });
    try run_git(arena, root, &.{ "commit", "-q", "-m", "init" });

    // Create two session databases and a project.db with a completed subagent candidate.
    const s1_db = try session_module.db_path(arena, root, "s_1");
    {
        var w1 = try session_module.Writer.open(gpa, io, s1_db, "s_1", 1);
        w1.close();
    }
    const s2_db = try session_module.db_path(arena, root, "s_2");
    {
        var w2 = try session_module.Writer.open(gpa, io, s2_db, "s_2", 2);
        w2.close();
    }
    const store = @import("../store/store.zig");
    const run_module = @import("../subagent/run.zig");
    const subagents_db = @import("../subagent/db.zig");
    const wt_clean_dir = try paths.join(arena, .native, &.{ root, ".ymir", "local", "worktrees", "yw_clean1" });
    try std.Io.Dir.cwd().createDirPath(io, wt_clean_dir);
    {
        const project_db_path = try paths.project_file(arena, .native, root, .project_db);
        if (std.fs.path.dirname(project_db_path)) |d| try std.Io.Dir.cwd().createDirPath(io, d);
        const pdb_z = try arena.dupeSentinel(u8, project_db_path, 0);
        var refusal: store.Refusal = undefined;
        var pdb = try store.open(.project, pdb_z, .read_write, &refusal);
        defer pdb.close();
        const r_clean: run_module.Run = .{
            .id = "yw_clean1",
            .name = "subagent-clean",
            .task = "finish task",
            .worktree = true,
            .wt_path = wt_clean_dir,
            .wt_branch = "ymir/yw_clean1",
            .state = .done,
            .cleanup = .waiting,
            .cleanup_why = run_module.CleanupWhy.NEEDS_YOU ++ "uncommitted changes",
            .created_ms = 1000,
            .ended_ms = 2000,
        };
        try subagents_db.run_put(pdb, gpa, &r_clean, "s_1", null);
    }
    var resolved = try project.resolve(gpa, io, root, true);
    defer resolved.deinit(gpa);

    var stub: StubStarter = .{};
    var ready: Ready = .{};
    var system_clock: SystemClock = .init(io);
    var code: u8 = 99;
    const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
        .listen_dir = listen_dir,
        .state_root = state_root,
        .projects = &.{.{ .id = &resolved.id, .root = root }},
        .starter = stub.starter(),
        .clock = system_clock.clock(),
        .build = "test",
        .ready = Ready.on_ready,
        .ready_context = &ready,
        .pool_threads = 1,
    }, &code });
    var joined = false;
    defer if (!joined) {
        host.request_stop();
        thread.join();
    };
    try ready.wait(testing.io);

    const socket_path = try paths.join(arena, .native, &.{ listen_dir, host.SOCKET_FILE });
    var client: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    defer host.fd_module.close(client.fd);
    var buffer: [1024]u8 = undefined;
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":" ++
        "{\"protocol_version\":1}}\n");
    _ = try client.expect("\"id\":1,");
    try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");

    // 1. session/subscribe snapshot includes rich subagents from project.db.
    const sub_reply = try send_request(
        &client,
        &buffer,
        2,
        "session/subscribe",
        "{\"session\":\"s_1\",\"snapshot\":\"full\"}",
    );
    try testing.expect(std.mem.find(u8, sub_reply, "\"subagents\":[") != null);
    try testing.expect(std.mem.find(u8, sub_reply, "\"session\":\"yw_clean1\"") != null);
    try testing.expect(std.mem.find(u8, sub_reply, "\"name\":\"subagent-clean\"") != null);

    // 2. External flock on s_2 shows held_outside in session/close and x-ymir/session/trash.
    {
        var ext_lock = try session_module.lock.WriterLock.acquire(gpa, io, s2_db);
        defer ext_lock.release();

        const closed_held = try result_of(try send_request(
            &client,
            &buffer,
            3,
            "session/close",
            "{\"session\":\"s_2\"}",
        ));
        const close_res = try codec.decode(protocol.SessionCloseResult, arena, closed_held, null);
        try testing.expect(close_res.held_outside);
        try testing.expectEqual(protocol.SessionLockState.held_outside, close_res.lock.?);

        const trash_held = try result_of(try send_request(
            &client,
            &buffer,
            4,
            "x-ymir/session/trash",
            "{\"session\":\"s_2\"}",
        ));
        const trash_res = try codec.decode(protocol.XSessionTrashResult, arena, trash_held, null);
        try testing.expect(!trash_res.trashed);
        try testing.expect(trash_res.held_outside);
        try testing.expectEqual(protocol.SessionLockState.held_outside, trash_res.lock.?);
    }

    // 3. Once unlocked, x-ymir/session/trash moves s_2 to trash and untrash restores it.
    {
        const trashed = try result_of(try send_request(
            &client,
            &buffer,
            5,
            "x-ymir/session/trash",
            "{\"session\":\"s_2\"}",
        ));
        const trash_res = try codec.decode(protocol.XSessionTrashResult, arena, trashed, null);
        try testing.expect(trash_res.trashed);
        try testing.expect(trash_res.trash_path.len > 0);
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, s2_db, .{}));

        const untrashed = try result_of(try send_request(
            &client,
            &buffer,
            6,
            "x-ymir/session/untrash",
            "{\"session\":\"s_2\"}",
        ));
        const untrash_res = try codec.decode(
            protocol.XSessionUntrashResult,
            arena,
            untrashed,
            null,
        );
        try testing.expect(untrash_res.restored);
        try std.Io.Dir.cwd().access(io, s2_db, .{});
    }

    // 4. x-ymir/sessions/open persists and restores open tabs.
    {
        const set_res = try result_of(try send_request(
            &client,
            &buffer,
            7,
            "x-ymir/sessions/open",
            try arena.print(
                "{{\"op\":\"set\",\"sessions\":[{{\"session\":\"s_1\",\"project\":\"{s}\",\"active\":true}}]}}",
                .{resolved.id},
            ),
        ));
        const got_set = try codec.decode(protocol.XOpenSessionsResult, arena, set_res, null);
        try testing.expectEqual(@as(usize, 1), got_set.sessions.len);

        const get_res = try result_of(try send_request(
            &client,
            &buffer,
            8,
            "x-ymir/sessions/open",
            "{\"op\":\"get\"}",
        ));
        const got_get = try codec.decode(protocol.XOpenSessionsResult, arena, get_res, null);
        try testing.expectEqual(@as(usize, 1), got_get.sessions.len);
        try testing.expectEqualStrings("s_1", got_get.sessions[0].session);
        try testing.expect(got_get.sessions[0].active);
    }

    // 5. x-ymir/host/summary & x-ymir/subagents/cleanup report and resolve cleanup candidates.
    {
        const sum_raw = try result_of(try send_request(
            &client,
            &buffer,
            9,
            "x-ymir/host/summary",
            try arena.print("{{\"project\":\"{s}\"}}", .{resolved.id}),
        ));
        const sum = try codec.decode(protocol.XHostSummaryResult, arena, sum_raw, null);
        try testing.expectEqual(@as(usize, 0), sum.active_subagents.len);
        try testing.expectEqual(@as(usize, 1), sum.cleanup_subagents.len);
        try testing.expectEqualStrings("yw_clean1", sum.cleanup_subagents[0].session);

        const plan_raw = try result_of(try send_request(
            &client,
            &buffer,
            10,
            "x-ymir/subagents/cleanup",
            "{\"action\":\"plan\",\"runs\":[\"yw_clean1\"]}",
        ));
        const plan = try codec.decode(protocol.XSubagentCleanupResult, arena, plan_raw, null);
        try testing.expectEqual(@as(usize, 1), plan.plan.len);
        try testing.expectEqualStrings("yw_clean1", plan.plan[0].run_id);

        const keep_raw = try result_of(try send_request(
            &client,
            &buffer,
            11,
            "x-ymir/subagents/cleanup",
            "{\"action\":\"keep\",\"runs\":[\"yw_clean1\"]}",
        ));
        const kept = try codec.decode(protocol.XSubagentCleanupResult, arena, keep_raw, null);
        try testing.expectEqual(@as(usize, 1), kept.ended.len);
    }

    // 5b. x-ymir/subagents/limits: two windows, as src/agent/subagents_test.odin:489. A first
    // send writes only where no limits are yet; the last change wins.
    {
        const limits_module = @import("../subagent/limits.zig");
        const project_db_path = try paths.project_file(arena, .native, root, .project_db);
        const pdb_z = try arena.dupeSentinel(u8, project_db_path, 0);
        const sends = [_]struct { []const u8, limits_module.Limits }{
            .{ "{\"global\":4,\"session\":4,\"missing\":true}", .{ .global = 4, .session = 4 } },
            .{ "{\"global\":2,\"session\":2,\"missing\":true}", .{ .global = 4, .session = 4 } },
            .{ "{\"global\":8,\"session\":4}", .{ .global = 8, .session = 4 } },
            .{ "{\"global\":3,\"session\":2}", .{ .global = 3, .session = 2 } },
        };
        for (sends, 0..) |send, i| {
            _ = try result_of(try send_request(
                &client,
                &buffer,
                @intCast(100 + i),
                "x-ymir/subagents/limits",
                send[0],
            ));
            var refusal: store.Refusal = undefined;
            var pdb = try store.open(.project, pdb_z, .read_write, &refusal);
            defer pdb.close();
            try testing.expectEqual(send[1], try limits_module.read(pdb, arena));
        }
    }

    // 6. x-ymir/worktree/create creates a new worktree and branch.
    {
        const created_raw = try result_of(try send_request(
            &client,
            &buffer,
            13,
            "x-ymir/worktree/create",
            try arena.print("{{\"project\":\"{s}\",\"branch\":\"feat/gui\"}}", .{resolved.id}),
        ));
        const created = try codec.decode(protocol.XWorktreeCreateResult, arena, created_raw, null);
        try testing.expectEqualStrings("feat/gui", created.branch);
        try testing.expect(created.created_branch);
        try testing.expect(std.mem.endsWith(u8, created.path, "repo-feat-gui"));
        try std.Io.Dir.cwd().access(io, created.path, .{});
    }

    host.request_stop();
    thread.join();
    joined = true;
    try testing.expectEqual(@as(u8, 0), code);
}

test "host worktree lifecycle: base_ref, list, branches, remove guardrail, and merge" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var random: [4]u8 = undefined;
    io.random(&random);
    var base_buffer: [64]u8 = undefined;
    const base = try std.mem.print(
        &base_buffer,
        "/tmp/yw_{x:0>8}",
        .{std.mem.readInt(u32, &random, .little)},
    );
    try std.Io.Dir.cwd().createDirPath(io, base);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch |err| {
        std.debug.print("host_test cleanup failed: {t}\n", .{err});
    };
    const base_real = try paths.real_path(gpa, io, base);
    defer gpa.free(base_real);
    var state_tmp = testing.tmpDir(.{});
    defer state_tmp.cleanup();
    const root = try paths.join(arena, .native, &.{ base_real, "repo" });
    const listen_dir = try paths.join(arena, .native, &.{ base_real, "listen" });
    const state_root = try state_tmp.dir.realPathFileAlloc(io, ".", arena);
    try std.Io.Dir.cwd().createDirPath(io, root);

    const run_git = struct {
        fn call(a: std.mem.Allocator, dir: []const u8, argv: []const []const u8) ![]const u8 {
            var full: std.ArrayList([]const u8) = .empty;
            try full.appendSlice(a, &.{ "-C", dir });
            try full.appendSlice(a, argv);
            const r = try @import("safe_root").run_git(a, io, .{ .args = full.items });
            try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
            return std.mem.trim(u8, r.stdout, " \t\r\n");
        }
    }.call;

    _ = try run_git(arena, root, &.{ "init", "-q", "-b", "main" });
    _ = try run_git(arena, root, &.{ "config", "user.email", "t@example.com" });
    _ = try run_git(arena, root, &.{ "config", "user.name", "Test" });
    const readme = try paths.join(arena, .native, &.{ root, "README.md" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = readme, .data = "v1\n" });
    _ = try run_git(arena, root, &.{ "add", "README.md" });
    _ = try run_git(arena, root, &.{ "commit", "-q", "-m", "v1" });
    const base_sha = try run_git(arena, root, &.{ "rev-parse", "HEAD" });
    _ = try run_git(arena, root, &.{ "branch", "release/base" });

    // Advance main one commit ahead of release/base.
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = readme, .data = "v2\n" });
    _ = try run_git(arena, root, &.{ "add", "README.md" });
    _ = try run_git(arena, root, &.{ "commit", "-q", "-m", "v2" });
    var resolved = try project.resolve(gpa, io, root, true);
    defer resolved.deinit(gpa);
    var stub: StubStarter = .{};
    var ready: Ready = .{};
    var system_clock: SystemClock = .init(io);
    var code: u8 = 99;
    const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
        .listen_dir = listen_dir,
        .state_root = state_root,
        .projects = &.{.{ .id = &resolved.id, .root = root }},
        .starter = stub.starter(),
        .clock = system_clock.clock(),
        .build = "test",
        .ready = Ready.on_ready,
        .ready_context = &ready,
        .pool_threads = 1,
    }, &code });
    var joined = false;
    defer if (!joined) {
        host.request_stop();
        thread.join();
    };
    try ready.wait(io);

    const socket_path = try paths.join(arena, .native, &.{ listen_dir, host.SOCKET_FILE });
    var client: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    defer host.fd_module.close(client.fd);
    var buffer: [4096]u8 = undefined;
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":" ++
        "{\"protocol_version\":1}}\n");
    _ = try client.expect("\"id\":1,");
    try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");

    // 1. x-ymir/worktree/branches lists main and release/base with current = "main".
    {
        const raw = try result_of(try send_request(
            &client,
            &buffer,
            2,
            "x-ymir/worktree/branches",
            try arena.print("{{\"project\":\"{s}\"}}", .{resolved.id}),
        ));
        const res = try codec.decode(protocol.XWorktreeBranchesResult, arena, raw, null);
        try testing.expectEqualStrings("main", res.current);
        try testing.expect(res.branches.len >= 2);
        var saw_main = false;
        var saw_release = false;
        for (res.branches) |b| {
            if (std.mem.eql(u8, b.name, "main") and b.current and !b.remote) saw_main = true;
            if (std.mem.eql(u8, b.name, "release/base") and !b.remote) saw_release = true;
        }
        try testing.expect(saw_main and saw_release);
    }

    // 2. base_ref validation rejects leading '-' and unknown refs.
    {
        const bad_flag = try send_request(
            &client,
            &buffer,
            3,
            "x-ymir/worktree/create",
            try arena.print(
                "{{\"project\":\"{s}\",\"branch\":\"feat/bad\",\"base_ref\":\"--orphan\"}}",
                .{resolved.id},
            ),
        );
        try testing.expect(std.mem.find(u8, bad_flag, "\"error\"") != null);
        try testing.expect(std.mem.find(u8, bad_flag, "base_ref: invalid Git ref") != null);

        const missing_ref = try send_request(
            &client,
            &buffer,
            4,
            "x-ymir/worktree/create",
            try arena.print(
                "{{\"project\":\"{s}\",\"branch\":\"feat/missing\",\"base_ref\":\"no-such-ref\"}}",
                .{resolved.id},
            ),
        );
        try testing.expect(std.mem.find(u8, missing_ref, "\"error\"") != null);
        try testing.expect(std.mem.find(u8, missing_ref, "base_ref: unknown Git ref") != null);
    }

    // 3. Create worktree from base_ref = "release/base"; verify its HEAD matches base_sha.
    const wt_a_raw = try result_of(try send_request(
        &client,
        &buffer,
        5,
        "x-ymir/worktree/create",
        try arena.print(
            "{{\"project\":\"{s}\",\"branch\":\"feat/from-base\",\"base_ref\":\"release/base\"}}",
            .{resolved.id},
        ),
    ));
    const wt_a = try codec.decode(protocol.XWorktreeCreateResult, arena, wt_a_raw, null);
    const wt_a_path = try arena.dupe(u8, wt_a.path);
    try testing.expect(wt_a.created_branch);
    const wt_a_head = try run_git(arena, wt_a_path, &.{ "rev-parse", "HEAD" });
    try testing.expectEqualStrings(base_sha, wt_a_head);

    // Dirty wt_a and verify worktree/list reports dirty + behind = 1.
    const dirty_file = try paths.join(arena, .native, &.{ wt_a_path, "scratch.txt" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dirty_file, .data = "dirty\n" });
    {
        const list_raw = try result_of(try send_request(
            &client,
            &buffer,
            6,
            "x-ymir/worktree/list",
            try arena.print("{{\"project\":\"{s}\"}}", .{resolved.id}),
        ));
        const list_res = try codec.decode(protocol.XWorktreeListResult, arena, list_raw, null);
        try testing.expectEqual(@as(usize, 2), list_res.worktrees.len);
        try testing.expect(list_res.worktrees[0].is_main);
        try testing.expectEqualStrings("main", list_res.worktrees[0].branch);
        try testing.expect(!list_res.worktrees[0].dirty);
        try testing.expect(!list_res.worktrees[1].is_main);
        try testing.expectEqualStrings("feat/from-base", list_res.worktrees[1].branch);
        try testing.expect(list_res.worktrees[1].dirty);
        try testing.expectEqual(@as(i64, 1), list_res.worktrees[1].behind);
    }

    // 4. worktree/remove refuses main worktree and dirty worktree unless force = true.
    {
        const rm_main = try send_request(
            &client,
            &buffer,
            7,
            "x-ymir/worktree/remove",
            try arena.print("{{\"project\":\"{s}\",\"path\":\"{s}\"}}", .{ resolved.id, root }),
        );
        try testing.expect(std.mem.find(u8, rm_main, "Cannot remove the main worktree") != null);

        const rm_dirty = try send_request(
            &client,
            &buffer,
            8,
            "x-ymir/worktree/remove",
            try arena.print(
                "{{\"project\":\"{s}\",\"path\":\"{s}\",\"force\":false}}",
                .{ resolved.id, wt_a_path },
            ),
        );
        try testing.expect(std.mem.find(u8, rm_dirty, "uncommitted changes") != null);

        const rm_force_raw = try result_of(try send_request(
            &client,
            &buffer,
            9,
            "x-ymir/worktree/remove",
            try arena.print(
                "{{\"project\":\"{s}\",\"path\":\"{s}\",\"force\":true}}",
                .{ resolved.id, wt_a_path },
            ),
        ));
        const rm_force = try codec.decode(
            protocol.XWorktreeRemoveResult,
            arena,
            rm_force_raw,
            null,
        );
        try testing.expect(rm_force.removed);
    }

    // 5. worktree/merge checks dirty guardrail, then merges cleanly with remove_after = true.
    const wt_b_raw = try result_of(try send_request(
        &client,
        &buffer,
        10,
        "x-ymir/worktree/create",
        try arena.print(
            "{{\"project\":\"{s}\",\"branch\":\"feat/merge-me\",\"base_ref\":\"main\"}}",
            .{resolved.id},
        ),
    ));
    const wt_b = try codec.decode(protocol.XWorktreeCreateResult, arena, wt_b_raw, null);
    const wt_b_path = try arena.dupe(u8, wt_b.path);
    const feat_file = try paths.join(arena, .native, &.{ wt_b_path, "feature.txt" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = feat_file, .data = "new feature\n" });

    // Refuses merge while source worktree is dirty.
    const merge_dirty = try send_request(
        &client,
        &buffer,
        11,
        "x-ymir/worktree/merge",
        try arena.print(
            "{{\"project\":\"{s}\",\"branch\":\"feat/merge-me\",\"remove_after\":true}}",
            .{resolved.id},
        ),
    );
    try testing.expect(std.mem.find(u8, merge_dirty, "uncommitted changes") != null);

    // Commit in wt_b, then merge into main with remove_after = true.
    _ = try run_git(arena, wt_b_path, &.{ "add", "feature.txt" });
    _ = try run_git(arena, wt_b_path, &.{ "commit", "-q", "-m", "add feature" });
    const merge_raw = try result_of(try send_request(
        &client,
        &buffer,
        12,
        "x-ymir/worktree/merge",
        try arena.print(
            "{{\"project\":\"{s}\",\"branch\":\"feat/merge-me\",\"remove_after\":true}}",
            .{resolved.id},
        ),
    ));
    const merge_res = try codec.decode(protocol.XWorktreeMergeResult, arena, merge_raw, null);
    try testing.expect(merge_res.merged);
    try testing.expectEqualStrings("feat/merge-me", merge_res.branch);
    try testing.expectEqualStrings("main", merge_res.target);
    try testing.expect(merge_res.removed);
    // The committed file is now in main, and the worktree directory is gone.
    const merged_file = try paths.join(arena, .native, &.{ root, "feature.txt" });
    try std.Io.Dir.cwd().access(io, merged_file, .{});
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, wt_b_path, .{}));

    host.request_stop();
    thread.join();
    joined = true;
    try testing.expectEqual(@as(u8, 0), code);
}
const WORKFLOW_SOURCE =
    \\.{
    \\    .description = "One question",
    \\    .inputs = .{.{ .name = "task", .required = true }},
    \\    .stages = .{
    \\        .{
    \\            .id = "ask",
    \\            .kind = .gate,
    \\            .question = "Ship it?",
    \\            .options = .{ "ship", "stop" },
    \\        },
    \\    },
    \\}
    \\
;

/// Its gates accept an answer that is not their first option.
const WORKFLOW_APPROVE_LAST =
    \\.{
    \\    .inputs = .{.{ .name = "task", .required = true }},
    \\    .stages = .{
    \\        .{
    \\            .id = "first",
    \\            .kind = .gate,
    \\            .question = "Ship it now?",
    \\            .options = .{ "stop", "ship" },
    \\            .approve = "ship",
    \\            .on_ok = "second",
    \\        },
    \\        .{
    \\            .id = "second",
    \\            .kind = .gate,
    \\            .question = "Tell the users?",
    \\            .options = .{ "no", "yes" },
    \\            .approve = "yes",
    \\        },
    \\    },
    \\}
    \\
;

/// One client of a host that serves the `workflow/*` methods.
const WorkflowClient = struct {
    line: LineIn,
    arena: std.mem.Allocator,
    next_id: u32 = 10,

    fn request(client: *WorkflowClient, method: protocol.WorkflowMethod, params: []const u8) ![]u8 {
        const buffer = try client.arena.alloc(u8, params.len + 256);
        client.next_id += 1;
        const name = @tagName(method);
        const reply = try send_request(&client.line, buffer, client.next_id, name, params);
        return client.arena.dupe(u8, reply);
    }

    fn ok(
        client: *WorkflowClient,
        comptime T: type,
        method: protocol.WorkflowMethod,
        params: []const u8,
    ) !T {
        const reply = try client.request(method, params);
        const result = result_of(reply) catch |err| {
            std.debug.print("{s}\n", .{reply});
            return err;
        };
        return codec.decode(T, client.arena, result, null);
    }

    fn refused(
        client: *WorkflowClient,
        method: protocol.WorkflowMethod,
        params: []const u8,
        text: []const u8,
    ) !void {
        const reply = try client.request(method, params);
        const failed = std.mem.find(u8, reply, "\"error\":") != null;
        if (failed and std.mem.find(u8, reply, text) != null) return;
        std.debug.print("expected \"{s}\" in {s}\n", .{ text, reply });
        return error.OtherRefusal;
    }

    fn control(
        client: *WorkflowClient,
        run_id: []const u8,
        action: protocol.WorkflowControlAction,
    ) !protocol.WorkflowControlResult {
        return client.ok(
            protocol.WorkflowControlResult,
            .@"workflow/control",
            try client.arena.print(
                "{{\"run_id\":\"{s}\",\"action\":\"{t}\"}}",
                .{ run_id, action },
            ),
        );
    }

    /// Reads the snapshot of a run until it asks `question`.
    fn wait_question(
        client: *WorkflowClient,
        run_id: []const u8,
        question: []const u8,
    ) !protocol.WorkflowGraphSnapshot {
        const reads_max = 500;
        for (0..reads_max) |_| {
            const snapshot = try client.wait_state(run_id, .sleeping);
            if (snapshot.pending_gate) |gate| {
                if (std.mem.eql(u8, gate.question, question)) return snapshot;
            }
            try testing.io.sleep(.fromMilliseconds(10), .awake);
        }
        return error.OtherQuestion;
    }

    fn patch(
        client: *WorkflowClient,
        run_id: []const u8,
        format: protocol.WorkflowFormat,
        code: []const u8,
    ) !void {
        _ = try client.ok(
            protocol.WorkflowControlResult,
            .@"workflow/control",
            try std.json.Stringify.valueAlloc(client.arena, .{
                .run_id = run_id,
                .action = "patch",
                .format = @tagName(format),
                .code = code,
            }, .{}),
        );
    }

    /// Reads the snapshot of a run until it has `state`.
    fn wait_state(
        client: *WorkflowClient,
        run_id: []const u8,
        state: protocol.WorkflowRunState,
    ) !protocol.WorkflowGraphSnapshot {
        const reads_max = 500;
        const params = try client.arena.print("{{\"run_id\":\"{s}\"}}", .{run_id});
        var last: protocol.WorkflowRunState = .queued;
        for (0..reads_max) |_| {
            const got = try client.ok(protocol.WorkflowGetResult, .@"workflow/get", params);
            last = got.snapshot.?.state;
            if (last == state) return got.snapshot.?;
            try testing.io.sleep(.fromMilliseconds(10), .awake);
        }
        std.debug.print("expected {t}, last {t}\n", .{ state, last });
        return error.OtherState;
    }
};

test "host workflow: the six methods list, check, save, start and control a workflow" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = std.Io.Dir.cwd();
    const base = try @import("safe_root").create_host_root(arena, io);
    defer cwd.deleteTree(io, base) catch |err| {
        std.log.warn("cannot remove workflow test folder: {t}", .{err});
    };
    const root = try paths.real_path(arena, io, base);
    const home = try paths.join(arena, .native, &.{ root, "home" });
    try cwd.createDirPath(io, home);
    const listen_dir = try paths.join(arena, .native, &.{ root, "l" });
    const records_dir = try paths.join(arena, .native, &.{ listen_dir, "procs" });
    try cwd.createDirPath(io, records_dir);
    const resolved = try project.resolve(arena, io, root, true);
    const project_files = try paths.join(arena, .native, &.{ root, ".ymir", "workflows" });
    try cwd.createDirPath(io, project_files);
    try cwd.writeFile(io, .{
        .sub_path = try paths.join(arena, .native, &.{ project_files, "broken.zon" }),
        .data = ".{ .stages = ",
    });
    {
        const s_db = try session_module.db_path(arena, root, SESSION);
        var writer = try session_module.Writer.open(gpa, io, s_db, SESSION, 1);
        writer.close();
    }
    try host.records.write_subagent_roots(io, records_dir, &.{root});
    var clock: @import("../clock.zig").FakeClock = .{ .wall = 2_000 };
    var stub: StubStarter = .{};
    var ready: Ready = .{};
    var code: u8 = 99;
    const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
        .listen_dir = listen_dir,
        .projects = &.{.{ .id = &resolved.id, .root = root }},
        .home = home,
        .starter = stub.starter(),
        .clock = clock.clock(),
        .subagent_exe = "/usr/bin/true",
        .records_dir = records_dir,
        .build = "test",
        .ready = Ready.on_ready,
        .ready_context = &ready,
        .pool_threads = 1,
    }, &code });
    defer {
        host.request_stop();
        thread.join();
    }
    try ready.wait(io);
    const socket_path = try paths.join(arena, .native, &.{ listen_dir, host.SOCKET_FILE });
    var client: WorkflowClient = .{
        .line = .{ .fd = try unix_socket.connect(socket_path) },
        .arena = arena,
    };
    defer host.fd_module.close(client.line.fd);
    var line: [256]u8 = undefined;
    const hello = "{\"protocol_version\":1}";
    _ = try result_of(try send_request(&client.line, &line, 1, "initialize", hello));
    try client.line.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");

    // validate: a graph, or the place and the text of each fault.
    const source = try std.json.Stringify.valueAlloc(arena, WORKFLOW_SOURCE, .{});
    const valid = try client.ok(
        protocol.WorkflowValidateResult,
        .@"workflow/validate",
        try arena.print("{{\"project\":\"{s}\",\"source\":{s}}}", .{ resolved.id, source }),
    );
    try testing.expect(valid.ok);
    try testing.expectEqualStrings("ask", valid.graph.?.entry);
    try testing.expectEqual(0, valid.diagnostics.len);
    const faulty = try client.ok(
        protocol.WorkflowValidateResult,
        .@"workflow/validate",
        "{\"source\":\".{\\n    .stages = 5,\\n}\"}",
    );
    try testing.expect(!faulty.ok);
    try testing.expect(faulty.graph == null);
    try testing.expectEqual(2, faulty.diagnostics[0].line);
    try testing.expect(faulty.diagnostics[0].message.len > 0);

    // save: only a safe name in the project or in the home folder.
    const save = "{{\"project\":\"{s}\",\"name\":\"{s}\",\"tier\":\"{t}\",\"source\":{s}}}";
    const Tier = protocol.WorkflowTier;
    for ([_]struct { []const u8, Tier, []const u8 }{
        .{ "../ship", .project, "name" },
        .{ "a/b", .user, "name" },
        .{ "ship", .bundled, "bundled" },
    }) |case| try client.refused(
        .@"workflow/save",
        try arena.print(save, .{ resolved.id, case[0], case[1], source }),
        case[2],
    );
    for ([_]Tier{ .project, .user }) |tier| {
        const saved = try client.ok(
            protocol.WorkflowSaveResult,
            .@"workflow/save",
            try arena.print(save, .{ resolved.id, "ship", tier, source }),
        );
        try testing.expect(saved.saved);
        const folder = if (tier == .user) home else root;
        const path = try paths.join(arena, .native, &.{ folder, ".ymir", "workflows", "ship.zon" });
        const written = try cwd.readFileAlloc(io, path, arena, .limited(4096));
        try testing.expectEqualStrings(WORKFLOW_SOURCE, written);
    }

    // catalog: the saved files, the bundled ones, and the broken file with its fault.
    const catalog = try client.ok(
        protocol.WorkflowCatalogResult,
        .@"workflow/catalog",
        try arena.print("{{\"project\":\"{s}\"}}", .{resolved.id}),
    );
    var tiers: std.EnumSet(Tier) = .empty;
    var broken = false;
    for (catalog.workflows) |entry| {
        tiers.insert(entry.tier);
        if (!std.mem.eql(u8, entry.name, "broken")) continue;
        broken = true;
        try testing.expect(entry.parse_error != null);
    }
    try testing.expect(broken);
    try testing.expect(tiers.contains(.project) and tiers.contains(.bundled));

    // get: the source and the graph of one tier.
    const got = try client.ok(
        protocol.WorkflowGetResult,
        .@"workflow/get",
        try arena.print(
            "{{\"project\":\"{s}\",\"name\":\"ship\",\"tier\":\"user\"}}",
            .{resolved.id},
        ),
    );
    try testing.expectEqual(.user, got.tier.?);
    try testing.expectEqualStrings(WORKFLOW_SOURCE, got.source);
    try testing.expectEqual(.gate, got.graph.?.stages[0].kind);
    try testing.expect(got.graph.?.inputs[0].required);
    try client.refused(.@"workflow/get", "{\"name\":\"no_such_one\"}", "no such workflow");
    try client.refused(.@"workflow/get", "{}", "exactly one");

    // start: the contract of the workflow decides on the args.
    try client.refused(
        .@"workflow/start",
        "{\"session\":\"s_1\",\"name\":\"ship\"}",
        "task",
    );
    try client.refused(
        .@"workflow/start",
        "{\"session\":\"s_1\",\"name\":\"ship\",\"args\":{\"task\":\"x\"}," ++
            "\"context\":[{\"key\":\"a\",\"path\":\"../secret\"}]}",
        "outside the project",
    );
    const started = try client.ok(
        protocol.WorkflowStartResult,
        .@"workflow/start",
        "{\"session\":\"s_1\",\"name\":\"ship\",\"args\":{\"task\":\"send it\"}," ++
            "\"context\":[{\"key\":\"note\",\"value\":{\"a\":1}}]}",
    );
    const run_id = started.run_id;
    const asks = try client.wait_state(run_id, .sleeping);
    try testing.expectEqualStrings("ship", asks.workflow_name);
    try testing.expectEqualStrings("ask", asks.active_stage);
    try testing.expectEqual(.waiting, asks.stages[0].state);
    try testing.expectEqualStrings("Ship it?", asks.pending_gate.?.question);
    try testing.expectEqualStrings("ask", asks.pending_gate.?.stage_id);

    // control: pause, resume and patch keep the question open.
    _ = try client.control(run_id, .pause);
    _ = try client.wait_state(run_id, .paused);
    _ = try client.control(run_id, .@"resume");
    _ = try client.wait_state(run_id, .sleeping);
    try client.refused(
        .@"workflow/control",
        try arena.print("{{\"run_id\":\"{s}\",\"action\":\"patch\"}}", .{run_id}),
        "code",
    );
    try client.refused(
        .@"workflow/control",
        try arena.print(
            "{{\"run_id\":\"{s}\",\"action\":\"patch\",\"code\":\".{{ .stages = \"}}",
            .{run_id},
        ),
        "invalid_params",
    );
    _ = try client.ok(
        protocol.WorkflowControlResult,
        .@"workflow/control",
        try arena.print(
            "{{\"run_id\":\"{s}\",\"action\":\"patch\",\"code\":{s}}}",
            .{ run_id, source },
        ),
    );
    _ = try client.wait_state(run_id, .sleeping);
    try client.refused(
        .@"workflow/control",
        try arena.print(
            "{{\"run_id\":\"{s}\",\"action\":\"reject_gate\",\"note\":\"ship\"}}",
            .{run_id},
        ),
        "approves this gate",
    );

    // The answer of the person wakes the run, and the gate takes it.
    const approved = try client.control(run_id, .approve_gate);
    try testing.expectEqual(.approve_gate, approved.action);
    const ended = try client.wait_state(run_id, .done);
    try testing.expect(ended.pending_gate == null);
    try testing.expectEqual(.done, ended.stages[0].state);
    try client.refused(
        .@"workflow/control",
        try arena.print("{{\"run_id\":\"{s}\",\"action\":\"approve_gate\"}}", .{run_id}),
        "ended",
    );
    _ = try client.control(run_id, .cleanup);
    const rejected = try client.ok(
        protocol.WorkflowStartResult,
        .@"workflow/start",
        "{\"session\":\"s_1\",\"name\":\"ship\",\"args\":{\"task\":\"send more\"}}",
    );
    _ = try client.wait_state(rejected.run_id, .sleeping);
    _ = try client.control(rejected.run_id, .reject_gate);
    const blocked = try client.wait_state(rejected.run_id, .done);
    try testing.expectEqual(.failed, blocked.stages[0].state);

    // An inline source has its stages, and the action decides on the answer, not the order of
    // the options.
    const approve_last = try std.json.Stringify.valueAlloc(arena, WORKFLOW_APPROVE_LAST, .{});
    const stopped = try client.ok(
        protocol.WorkflowStartResult,
        .@"workflow/start",
        try arena.print(
            "{{\"session\":\"s_1\",\"source\":{s},\"args\":{{\"task\":\"wait\"}}}}",
            .{approve_last},
        ),
    );
    const first = try client.wait_question(stopped.run_id, "Ship it now?");
    try testing.expectEqual(2, first.stages.len);
    try testing.expectEqualStrings("first", first.pending_gate.?.stage_id);
    _ = try client.control(stopped.run_id, .reject_gate);
    const stop = try client.wait_state(stopped.run_id, .done);
    try testing.expectEqual(.failed, stop.stages[0].state);
    try testing.expectEqual(.pending, stop.stages[1].state);

    // A run keeps its definition when its file changes, and gets a new one from a patch.
    const ship_path = try paths.join(arena, .native, &.{ project_files, "ship.zon" });
    try cwd.writeFile(io, .{ .sub_path = ship_path, .data = WORKFLOW_APPROVE_LAST });
    const kept = (try client.ok(
        protocol.WorkflowStartResult,
        .@"workflow/start",
        "{\"session\":\"s_1\",\"name\":\"ship\",\"args\":{\"task\":\"keep\"}}",
    )).run_id;
    _ = try client.wait_question(kept, "Ship it now?");
    // The fields of the older clients have the name of the workflow.
    const list = try result_of(try send_request(
        &client.line,
        &line,
        2,
        "subagents/list",
        "{\"session\":\"s_1\"}",
    ));
    errdefer std.debug.print("{s}\n", .{list});
    try testing.expect(std.mem.find(u8, list, "\"workflow\":{\"name\":\"ship\"") != null);
    try cwd.writeFile(io, .{ .sub_path = ship_path, .data = WORKFLOW_SOURCE });
    const run_params = try arena.print("{{\"run_id\":\"{s}\"}}", .{kept});
    const before = try client.ok(protocol.WorkflowGetResult, .@"workflow/get", run_params);
    try testing.expectEqualStrings(WORKFLOW_APPROVE_LAST, before.source);
    try testing.expectEqual(.project, before.tier.?);
    try testing.expectEqual(2, before.snapshot.?.stages.len);
    // The question that the run asked stays; the patch adds a stage at the end.
    try client.patch(kept, .zon, try std.mem.replaceOwned(
        u8,
        arena,
        WORKFLOW_APPROVE_LAST,
        ".approve = \"yes\",",
        ".approve = \"yes\", .on_ok = \"third\" }, " ++
            ".{ .id = \"third\", .kind = .gate, .question = \"Close it?\",",
    ));
    const patched = try client.wait_question(kept, "Ship it now?");
    try testing.expectEqual(3, patched.stages.len);
    try testing.expectEqualStrings("third", patched.stages[2].id);
    try testing.expectEqualStrings("first", patched.active_stage);
    _ = try client.control(kept, .approve_gate);
    const second = try client.wait_question(kept, "Tell the users?");
    try testing.expectEqual(.done, second.stages[0].state);
    try testing.expectEqualStrings("second", second.active_stage);

    // A Lua workflow does not tell which answer approves: only a note answers its question.
    try client.patch(
        kept,
        .lua,
        "decide{ question = \"Ship it now?\", options = { \"stop\", \"ship\" } }\n" ++
            "return decide{ question = \"Tell the users?\", options = { \"no\", \"yes\" } }",
    );
    const lua = try client.wait_question(kept, "Tell the users?");
    try testing.expectEqual(0, lua.stages.len);
    for ([_]protocol.WorkflowControlAction{ .approve_gate, .reject_gate }) |action| {
        try client.refused(.@"workflow/control", try arena.print(
            "{{\"run_id\":\"{s}\",\"action\":\"{t}\"}}",
            .{ kept, action },
        ), "give the answer as the note");
    }
    _ = try client.ok(
        protocol.WorkflowControlResult,
        .@"workflow/control",
        try arena.print(
            "{{\"run_id\":\"{s}\",\"action\":\"approve_gate\",\"note\":\"yes\"}}",
            .{kept},
        ),
    );
    _ = try client.wait_state(kept, .done);

    // Cancel ends a run that waits.
    const inline_run = try client.ok(
        protocol.WorkflowStartResult,
        .@"workflow/start",
        try arena.print(
            "{{\"session\":\"s_1\",\"source\":{s},\"args\":{{\"task\":\"again\"}}}}",
            .{source},
        ),
    );
    _ = try client.wait_state(inline_run.run_id, .sleeping);
    _ = try client.control(inline_run.run_id, .cancel);
    _ = try client.wait_state(inline_run.run_id, .cancelled);
    try client.refused(
        .@"workflow/control",
        "{\"run_id\":\"yw_none\",\"action\":\"pause\"}",
        "no such workflow run",
    );
}

test "host: session/create always starts on ymir and ignores driver and backend" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();

    var random: [4]u8 = undefined;
    io.random(&random);
    var base_buffer: [64]u8 = undefined;
    const base = try std.mem.print(
        &base_buffer,
        "/tmp/yt_{x:0>8}",
        .{std.mem.readInt(u32, &random, .little)},
    );
    try std.Io.Dir.cwd().createDirPath(io, base);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};
    const root = try paths.real_path(arena, io, base);
    const listen_dir = try paths.join(arena, .native, &.{ root, "l" });
    const settings_path = try paths.join(arena, .native, &.{ root, "global_settings.json" });
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = settings_path,
        .data = "{\"driver\":\"claude-code\"}",
    });
    var resolved = try project.resolve(gpa, io, root, true);
    defer resolved.deinit(gpa);

    var stub: StubStarter = .{};
    var ready: Ready = .{};
    var system_clock: SystemClock = .init(io);
    var code: u8 = 99;
    const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
        .listen_dir = listen_dir,
        .settings_file = settings_path,
        .projects = &.{.{ .id = &resolved.id, .root = root }},
        .starter = stub.starter(),
        .clock = system_clock.clock(),
        .build = "test",
        .ready = Ready.on_ready,
        .ready_context = &ready,
        .pool_threads = 1,
    }, &code });
    var joined = false;
    defer if (!joined) {
        host.request_stop();
        thread.join();
    };
    try ready.wait(testing.io);

    const socket_path = try paths.join(arena, .native, &.{ listen_dir, host.SOCKET_FILE });
    var client: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    defer host.fd_module.close(client.fd);
    var line: [1024]u8 = undefined;
    _ = try send_request(&client, &line, 1, "initialize", "{\"protocol_version\":1}");
    try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");

    const id_key = "\"session\":\"";
    const store = @import("../store/store.zig");
    const db_path = try paths.project_file(arena, .native, root, .project_db);
    const db_path_z = try arena.dupeSentinel(u8, db_path, 0);

    const cases = [_]struct {
        req_id: u32,
        params_extra: []const u8,
        start_count: u32,
    }{
        .{ .req_id = 2, .params_extra = "", .start_count = 1 },
        .{ .req_id = 3, .params_extra = ",\"backend\":\"antigravity\"", .start_count = 2 },
        .{ .req_id = 4, .params_extra = ",\"backend\":\"claude-code\"", .start_count = 3 },
    };

    var runner_fds: [cases.len]c.fd_t = .{ -1, -1, -1 };
    defer for (runner_fds) |fd| {
        if (fd >= 0) host.fd_module.close(fd);
    };

    for (cases, 0..) |case, idx| {
        const params = try arena.print(
            "{{\"project\":\"{s}\"{s}}}",
            .{ &resolved.id, case.params_extra },
        );
        const created = try send_request(&client, &line, case.req_id, "session/create", params);
        const id_start = (std.mem.find(u8, created, id_key) orelse return error.NoSession) +
            id_key.len;
        const session = try arena.dupe(u8, created[id_start..][0..18]);
        try testing.expect(starts_reach(&stub, case.start_count));
        runner_fds[idx] = stub.runner_fd.load(.acquire);

        var refusal: store.Refusal = undefined;
        var db = try store.open(.project, db_path_z, .read_only, &refusal);
        defer db.close();
        var statement = try db.prepare("SELECT backend FROM session WHERE id = ?1");
        defer statement.finalize();
        try statement.bind_text(1, session);
        try testing.expect(try statement.step());
        try testing.expectEqualStrings("ymir", statement.column_text(0));
    }

    host.request_stop();
    thread.join();
    joined = true;
    try testing.expectEqual(@as(u8, 0), code);

    // ProcessStarter never passes --backend to a new session runner.
    const probe = try paths.join(arena, .native, &.{ root, "record_argv.sh" });
    const argv_file = try paths.join(arena, .native, &.{ root, "argv.txt" });
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = probe,
        .data = "#!/bin/sh\nprintf '%s\\n' \"$@\" > argv.txt\n",
    });
    try std.Io.Dir.cwd().setFilePermissions(io, probe, .fromMode(0o700), .{});

    var process_starter: @import("runners.zig").ProcessStarter = .{
        .exe = probe,
        .env = &.{"PATH=/usr/bin:/bin"},
        .log_dir = "",
    };
    const starter_iface = process_starter.starter();
    std.Io.Dir.cwd().deleteFile(io, argv_file) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    const started = starter_iface.vtable.start(starter_iface.context, .{
        .gpa = gpa,
        .io = io,
        .root = root,
        .session = "s_probe",
        .cwd = "",
    }) orelse return error.ProcessStartFailed;
    host.fd_module.close(started.fd);
    if (started.pid) |pid| {
        var status_word: c_int = 0;
        _ = c.waitpid(pid, &status_word, 0);
    }
    const recorded = try std.Io.Dir.cwd().readFileAlloc(io, argv_file, arena, .limited(4096));
    try testing.expect(std.mem.find(u8, recorded, "--backend") == null);
}

// no reference test: git grep -n 'runs' a0301b53d -- src/gui/app_subagents.odin (the reference GUI
//   reads the subagent's run folder itself; audit 1202 B4 "Transcript file not found")
test "host subagent transcript: a subscribe to a run id reads its run folder" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var random: [4]u8 = undefined;
    io.random(&random);
    var base_buffer: [64]u8 = undefined;
    const base = try std.mem.print(
        &base_buffer,
        "/tmp/yr_{x:0>8}",
        .{std.mem.readInt(u32, &random, .little)},
    );
    try std.Io.Dir.cwd().createDirPath(io, base);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch |err| std.log.warn("base: {t}", .{err});
    const base_real = try paths.real_path(gpa, io, base);
    defer gpa.free(base_real);
    var state_tmp = testing.tmpDir(.{});
    defer state_tmp.cleanup();
    const root = try paths.join(arena, .native, &.{ base_real, "repo" });
    const listen_dir = try paths.join(arena, .native, &.{ base_real, "listen" });
    const state_root = try state_tmp.dir.realPathFileAlloc(io, ".", arena);
    try std.Io.Dir.cwd().createDirPath(io, root);
    // The host gives a subagent runner this file (subagents.zig `start_options`).
    const run_folder = try paths.run_file(arena, .native, root, .run, "yw_r1");
    const subagent_db = try paths.join(arena, .native, &.{ run_folder, "session.db" });
    {
        var writer = try session_module.Writer.open(gpa, io, try arena.dupeSentinel(
            u8,
            subagent_db,
            0,
        ), "yw_r1", 1);
        writer.close();
    }
    var resolved = try project.resolve(gpa, io, root, true);
    defer resolved.deinit(gpa);

    var stub: StubStarter = .{};
    var ready: Ready = .{};
    var system_clock: SystemClock = .init(io);
    var code: u8 = 99;
    const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
        .listen_dir = listen_dir,
        .state_root = state_root,
        .projects = &.{.{ .id = &resolved.id, .root = root }},
        .starter = stub.starter(),
        .clock = system_clock.clock(),
        .build = "test",
        .ready = Ready.on_ready,
        .ready_context = &ready,
        .pool_threads = 1,
    }, &code });
    defer {
        host.request_stop();
        thread.join();
    }
    try ready.wait(testing.io);

    const socket_path = try paths.join(arena, .native, &.{ listen_dir, host.SOCKET_FILE });
    var client: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    defer host.fd_module.close(client.fd);
    var buffer: [1024]u8 = undefined;
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":" ++
        "{\"protocol_version\":1}}\n");
    _ = try client.expect("\"id\":1,");
    try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");
    const reply = try send_request(
        &client,
        &buffer,
        2,
        "session/subscribe",
        "{\"session\":\"yw_r1\",\"snapshot\":\"full\"}",
    );
    const result = try result_of(reply);
    try testing.expect(std.mem.find(u8, result, "\"id\":\"yw_r1\"") != null);
    // The read made no session folder for the run: a runner never took it as a session.
    const session_db = try session_module.db_path(arena, root, "yw_r1");
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, session_db, .{}));
}

/// Reads the socket until `needle` shows, across lines of any length; error.Closed when the
/// host ends the link first. Returns the bytes that follow the needle, up to 64.
fn scan_for(fd: c.fd_t, needle: []const u8, after: *[64]u8) ![]const u8 {
    var window: [64 << 10]u8 = undefined;
    var kept: usize = 0;
    for (0..100_000) |_| {
        if (std.mem.find(u8, window[0..kept], needle)) |at| {
            var end = at + needle.len;
            while (kept - end < after.len and
                std.mem.findScalar(u8, window[end..kept], '\n') == null)
            {
                var poll_fd = [1]c.pollfd{.{ .fd = fd, .events = c.POLL.IN, .revents = 0 }};
                if (c.poll(&poll_fd, 1, WAIT_MS) <= 0) break;
                const n = c.read(fd, window[kept..].ptr, window.len - kept);
                if (n <= 0) break;
                kept += @intCast(n);
            }
            end = @min(kept, at + needle.len + after.len);
            const tail = window[at + needle.len .. end];
            @memcpy(after[0..tail.len], tail);
            return after[0..tail.len];
        }
        // Keep the last bytes: a needle can start at the end of one read.
        if (kept > needle.len) {
            const rest = window[kept - needle.len .. kept];
            @memmove(window[0..rest.len], rest);
            kept = rest.len;
        }
        var poll_fd = [1]c.pollfd{.{ .fd = fd, .events = c.POLL.IN, .revents = 0 }};
        if (c.poll(&poll_fd, 1, WAIT_MS) <= 0) return error.Timeout;
        const n = c.read(fd, window[kept..].ptr, window.len - kept);
        if (n <= 0) return error.Closed;
        kept += @intCast(n);
    }
    return error.NotFound;
}

// no reference test: the reference GUI reads its runs from the project's db
// (git grep -n 'subagents/list' a0301b53d -- src finds no wire method). The user's start view
// lost its link on a session with many subagents: the reply was over MESSAGE_BYTES_MAX.
test "host subagents: a list over the message limit keeps the link and answers with what fits" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    const store = @import("../store/store.zig");
    const frame = @import("../wire/frame.zig");

    var random: [4]u8 = undefined;
    io.random(&random);
    var base_buffer: [64]u8 = undefined;
    const base = try std.mem.print(
        &base_buffer,
        "/tmp/yl_{x:0>8}",
        .{std.mem.readInt(u32, &random, .little)},
    );
    try std.Io.Dir.cwd().createDirPath(io, base);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch |err|
        std.log.warn("host test: {s} stays: {t}", .{ base, err });
    const root = try paths.real_path(gpa, io, base);
    defer gpa.free(root);
    const listen_dir = try paths.join(gpa, .native, &.{ root, "l" });
    defer gpa.free(listen_dir);
    {
        const db = try session_module.db_path(gpa, root, SESSION);
        defer gpa.free(db);
        var writer = try session_module.Writer.open(gpa, io, db, SESSION, 1);
        writer.close();
    }
    var resolved = try project.resolve(gpa, io, root, true);
    defer resolved.deinit(gpa);
    {
        const db_path = try paths.project_file(gpa, .native, root, .project_db);
        defer gpa.free(db_path);
        try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(db_path).?);
        const db_path_z = try gpa.dupeSentinel(u8, db_path, 0);
        defer gpa.free(db_path_z);
        var refusal: store.Refusal = undefined;
        var db = try store.open(.project, db_path_z, .read_write, &refusal);
        defer db.close();
        // 1024 ended runs of session s_1 whose cleanup needs a person, so the list shows them,
        // with a task of 5000 bytes each: about 5 MB of rows.
        try db.exec(
            \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 1024)
            \\INSERT INTO run(id, parent, name, state, created, data, session)
            \\ SELECT 'yw_' || i, 'sup:s_1', 'w' || i, 'done', i,
            \\ '{"id":"yw_' || i || '","parent":"sup:s_1","cleanup":"waiting",' ||
            \\ '"cleanup_why":"needs you: the worktree holds files",' ||
            \\ '"task":"' || printf('%.5000c', 'x') ||
            \\ '"}', 's_1' FROM n
        );
    }

    var stub: StubStarter = .{};
    var ready: Ready = .{};
    var system_clock: SystemClock = .init(io);
    var code: u8 = 99;
    const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
        .listen_dir = listen_dir,
        .projects = &.{.{ .id = &resolved.id, .root = root }},
        .starter = stub.starter(),
        .clock = system_clock.clock(),
        .build = "test",
        .ready = Ready.on_ready,
        .ready_context = &ready,
        .pool_threads = 1,
    }, &code });
    defer {
        host.request_stop();
        thread.join();
    }
    try ready.wait(testing.io);

    const socket_path = try paths.join(gpa, .native, &.{ listen_dir, host.SOCKET_FILE });
    defer gpa.free(socket_path);
    var client: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    defer host.fd_module.close(client.fd);
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":" ++
        "{\"protocol_version\":1}}\n");
    _ = try client.expect("\"id\":1,");
    try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");
    // The list, then a second request on the same link.
    try client.send(
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"subagents/list\"," ++
            "\"params\":{\"session\":\"s_1\"}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"subagents/list\"," ++
            "\"params\":{\"session\":\"s_none\"}}\n",
    );
    var after: [64]u8 = undefined;
    const list = try scan_for(client.fd, "\"id\":3,", &after);
    try testing.expect(std.mem.startsWith(u8, list, "\"result\":{\"subagents\":[{"));
    const next = try scan_for(client.fd, "\"id\":4,", &after);
    try testing.expect(std.mem.startsWith(u8, next, "\"result\":"));
    comptime std.debug.assert(5000 * 1024 > frame.MESSAGE_BYTES_MAX);
}

test "host: session/items serves a subagent run folder before a cursor" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".git");
    const root_rel = try paths.join(gpa, .native, &.{ ".zig-cache/tmp", &tmp.sub_path });
    defer gpa.free(root_rel);
    const root = try paths.real_path(gpa, io, root_rel);
    defer gpa.free(root);
    const listen_dir = try paths.join(gpa, .native, &.{ root_rel, "l" });
    defer gpa.free(listen_dir);

    const run_id = "yw_run_items_1";
    {
        const db = try session_module.run_db_path(gpa, root, run_id);
        defer gpa.free(db);
        try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(db).?);
        var writer = try session_module.Writer.open(gpa, io, db, run_id, 1);
        defer writer.close();
        var item_buf: [32]u8 = undefined;
        var data_buf: [64]u8 = undefined;
        for (1..206) |i| {
            const id = try std.mem.print(&item_buf, "i_{d}", .{i});
            const data = try std.mem.print(&data_buf, "{{\"text\":\"Run Q {d}\"}}", .{i});
            const item: protocol.Item = .{
                .id = id,
                .kind = .user_message,
                .status = .completed,
                .at = "2026-01-01T00:00:00Z",
                .data = .{ .json = data },
            };
            const event: protocol.Event = .{
                .session = run_id,
                .seq = @intCast(i),
                .at = "2026-01-01T00:00:00Z",
                .type = .@"item.completed",
                .item = id,
                .data = .{ .json = "{}" },
            };
            _ = try writer.append(1, event, item);
        }
    }
    var resolved = try project.resolve(gpa, io, root, true);
    defer resolved.deinit(gpa);

    var stub: StubStarter = .{};
    var ready: Ready = .{};
    var system_clock: SystemClock = .init(io);
    var code: u8 = 99;
    const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
        .listen_dir = listen_dir,
        .projects = &.{.{ .id = &resolved.id, .root = root }},
        .starter = stub.starter(),
        .clock = system_clock.clock(),
        .build = "test",
        .ready = Ready.on_ready,
        .ready_context = &ready,
        .pool_threads = 1,
    }, &code });
    defer {
        host.request_stop();
        thread.join();
    }
    try ready.wait(testing.io);

    const socket_path = try paths.join(gpa, .native, &.{ listen_dir, host.SOCKET_FILE });
    defer gpa.free(socket_path);
    var client: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    defer host.fd_module.close(client.fd);
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":" ++
        "{\"protocol_version\":1}}\n");
    _ = try client.expect("\"id\":1,");
    try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/subscribe\"," ++
        "\"params\":{\"session\":\"yw_run_items_1\",\"snapshot\":\"auto\"}}\n");
    const sub = try client.expect("\"id\":2,");
    try testing.expect(std.mem.find(u8, sub, "\"history_cursor\":\"6\"") != null);
    try testing.expect(std.mem.find(u8, sub, "\"Run Q 205\"") != null);
    try testing.expect(std.mem.find(u8, sub, "\"Run Q 5\"") == null);

    try client.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/items\"," ++
        "\"params\":{\"session\":\"yw_run_items_1\",\"before\":\"6\"}}\n");
    const page = try client.expect("\"id\":3,");
    try testing.expect(std.mem.find(u8, page, "\"result\":") != null);
    try testing.expect(std.mem.find(u8, page, "\"Run Q 1\"") != null);
    try testing.expect(std.mem.find(u8, page, "\"Run Q 5\"") != null);
    try testing.expect(std.mem.find(u8, page, "\"Run Q 6\"") == null);
    try testing.expect(std.mem.find(u8, page, "\"next\"") == null);
}

test "host: x-ymir/host/shutdown validates auth/params, notifies clients and stops" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    // A short root under the system temp folder: a checkout's `.zig-cache/tmp` path can make
    // the socket path longer than `sun_path`.
    const base = try @import("safe_root").create_host_root(gpa, io);
    defer gpa.free(base);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch |err|
        std.log.warn("host shutdown test cleanup: {t}", .{err});
    const listen_dir = try paths.join(gpa, .native, &.{ base, "listen" });
    defer gpa.free(listen_dir);
    try std.Io.Dir.cwd().createDirPath(io, listen_dir);

    var stub: StubStarter = .{};
    var ready: Ready = .{};
    var system_clock: SystemClock = .init(io);
    var code: u8 = 99;
    var joined = false;
    const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
        .listen_dir = listen_dir,
        .starter = stub.starter(),
        .clock = system_clock.clock(),
        .build = "test",
        .ready = Ready.on_ready,
        .ready_context = &ready,
        .pool_threads = 1,
    }, &code });
    defer if (!joined) {
        host.request_stop();
        thread.join();
    };
    try ready.wait(io);

    const socket_path = try paths.join(gpa, .native, &.{ listen_dir, host.SOCKET_FILE });
    defer gpa.free(socket_path);

    // Client 1: view-only client (simulates a GUI or viewer that must be rejected on shutdown
    // and notified on close_clients=true).
    var viewer: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    defer host.fd_module.close(viewer.fd);
    var line: [1024]u8 = undefined;
    _ = try send_request(
        &viewer,
        &line,
        1,
        "initialize",
        "{\"protocol_version\":1,\"level\":\"view\"}",
    );
    try viewer.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");
    const refused = try send_request(
        &viewer,
        &line,
        2,
        "x-ymir/host/shutdown",
        "{\"close_clients\":true}",
    );
    try testing.expect(std.mem.find(u8, refused, "\"forbidden\"") != null);

    // Client 2: local drive/admin caller.
    var admin: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    defer host.fd_module.close(admin.fd);
    _ = try send_request(&admin, &line, 1, "initialize", "{\"protocol_version\":1}");
    try admin.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");

    const bad = try send_request(
        &admin,
        &line,
        2,
        "x-ymir/host/shutdown",
        "{\"close_clients\":\"yes\"}",
    );
    try testing.expect(std.mem.find(u8, bad, "\"invalid_params\"") != null);

    const ok = try send_request(
        &admin,
        &line,
        3,
        "x-ymir/host/shutdown",
        "{\"close_clients\":true}",
    );
    try testing.expect(std.mem.find(u8, ok, "\"ok\":true") != null);

    const closing = try viewer.expect("\"x-ymir/host/closing\"");
    try testing.expect(std.mem.find(u8, closing, "\"close_clients\":true") != null);

    thread.join();
    joined = true;
    try testing.expectEqual(@as(u8, 0), code);
}
test "host: empty_exit_ns stops host after last client disconnects" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    const base = try @import("safe_root").create_host_root(gpa, io);
    defer gpa.free(base);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch |err|
        std.log.warn("host empty_exit test cleanup: {t}", .{err});
    const listen_dir = try paths.join(gpa, .native, &.{ base, "listen" });
    defer gpa.free(listen_dir);
    try std.Io.Dir.cwd().createDirPath(io, listen_dir);

    var stub: StubStarter = .{};
    var ready: Ready = .{};
    var system_clock: SystemClock = .init(io);
    var code: u8 = 99;
    var joined = false;
    const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
        .listen_dir = listen_dir,
        .starter = stub.starter(),
        .clock = system_clock.clock(),
        .build = "test",
        .ready = Ready.on_ready,
        .ready_context = &ready,
        .pool_threads = 1,
        .empty_exit_ns = 40 * std.time.ns_per_ms,
    }, &code });
    defer if (!joined) {
        host.request_stop();
        thread.join();
    };
    try ready.wait(io);

    const socket_path = try paths.join(gpa, .native, &.{ listen_dir, host.SOCKET_FILE });
    defer gpa.free(socket_path);

    // Host stays alive before any client connects even past empty_exit_ns.
    try io.sleep(.fromMilliseconds(70), .awake);

    // Two clients connect; closing the first must keep the host alive for the second.
    var c1: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    var c1_open = true;
    defer if (c1_open) host.fd_module.close(c1.fd);
    var c2: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    var c2_open = true;
    defer if (c2_open) host.fd_module.close(c2.fd);
    var line: [1024]u8 = undefined;
    _ = try send_request(&c1, &line, 1, "initialize", "{\"protocol_version\":1}");
    _ = try send_request(&c2, &line, 1, "initialize", "{\"protocol_version\":1}");

    host.fd_module.close(c1.fd);
    c1_open = false;
    try io.sleep(.fromMilliseconds(70), .awake);
    try c2.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");

    // Closing the last client triggers empty_exit_ns and shuts down cleanly (exit 0).
    host.fd_module.close(c2.fd);
    c2_open = false;
    thread.join();
    joined = true;
    try testing.expectEqual(@as(u8, 0), code);
}

fn write_test_file(io: std.Io, path: []const u8, body: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |dir| try cwd.createDirPath(io, dir);
    var file = try cwd.createFile(io, path, .{ .truncate = true });
    defer file.close(io);
    try file.writeStreamingAll(io, body);
}

fn append_test_item(
    writer: *session_module.Writer,
    session_id: []const u8,
    at_ms: i64,
    seq: i64,
    item_id: []const u8,
    text_body: []const u8,
) !void {
    var data_buf: [256]u8 = undefined;
    const data = try std.mem.print(&data_buf, "{{\"text\":\"{s}\"}}", .{text_body});
    const item: protocol.Item = .{
        .id = item_id,
        .kind = .user_message,
        .status = .completed,
        .at = "2026-01-01T00:00:00Z",
        .data = .{ .json = data },
    };
    const event: protocol.Event = .{
        .session = session_id,
        .seq = seq,
        .at = "2026-01-01T00:00:00Z",
        .type = .@"item.completed",
        .item = item_id,
        .data = .{ .json = "{}" },
    };
    _ = try writer.append(at_ms, event, item);
}

fn find_setting(
    settings: []const protocol.SettingValue,
    key: []const u8,
) ?protocol.SettingValue {
    for (settings) |entry| {
        if (std.mem.eql(u8, entry.key, key)) return entry;
    }
    return null;
}

const ManualReadyStarter = struct {
    entered: std.Io.Event = .unset,
    release: std.Io.Event = .unset,
    runner_fd: std.atomic.Value(c.fd_t) = .init(host.FD_NONE),
    starts: std.atomic.Value(u32) = .init(0),

    fn start(context: *anyopaque, request: host.StartRequest) ?host.Started {
        _ = request;
        if (builtin.os.tag == .windows) return null;
        const self: *ManualReadyStarter = @ptrCast(@alignCast(context));
        self.entered.set(testing.io);
        self.release.waitTimeout(testing.io, seconds(15)) catch return null;
        const pair = host.runners.socket_pair() orelse return null;
        self.runner_fd.store(pair[1], .release);
        _ = self.starts.fetchAdd(1, .acq_rel);
        return .{ .fd = pair[0], .pid = null };
    }
};

test "host: session/read serves idle persisted session without starting a runner" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    const safe_root = @import("safe_root");
    const store = @import("../store/store.zig");
    const schema = @import("../store/schema.zig");
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const base = try safe_root.create_host_root(gpa, io);
    defer gpa.free(base);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch |err|
        std.log.warn("idle session/read test cleanup: {t}", .{err});

    const root_a = try paths.join(arena, .native, &.{ base, "pa" });
    const root_b = try paths.join(arena, .native, &.{ base, "pb" });
    const listen_dir = try paths.join(arena, .native, &.{ base, "l" });
    const global_settings = try paths.join(arena, .native, &.{ base, "global.json" });
    try std.Io.Dir.cwd().createDirPath(io, root_a);
    try std.Io.Dir.cwd().createDirPath(io, root_b);
    try std.Io.Dir.cwd().createDirPath(io, listen_dir);
    try write_test_file(io, global_settings, "{\"theme\":\"dark\"}");

    // Project A: session settings override project settings, with saved usage and title.
    try write_test_file(
        io,
        try paths.project_file(arena, .native, root_a, .local_settings),
        "{\"model\":\"openai-chatgpt/gpt-5\",\"thinking\":\"medium\"}",
    );
    const db_idle = try session_module.db_path(arena, root_a, "s_idle");
    {
        var writer = try session_module.Writer.open(gpa, io, db_idle, "s_idle", 1_700_000_000_000);
        defer writer.close();
        try writer.db.exec("UPDATE meta SET title = 'Saved chat' WHERE k = 0");
        try append_test_item(&writer, "s_idle", 1_700_000_001_000, 1, "i1", "hi");
        try append_test_item(&writer, "s_idle", 1_700_000_002_000, 2, "i2", "hello");
        var refusal: store.Refusal = .{};
        try store.ensure(writer.db, schema.in_place.agent_message, &refusal);
        const row1 =
            "INSERT INTO agent_message (at, data, ctx_window) VALUES (1700000001000, " ++
            "'{\"role\":\"assistant\",\"model\":\"anthropic/claude-opus-4-7\"," ++
            "\"usage\":{\"input\":100,\"output\":40,\"cacheRead\":20,\"cacheWrite\":10," ++
            "\"costAccounting\":{\"reported\":0.25,\"estimated\":0.05," ++
            "\"known\":1,\"estimates\":0,\"unknown\":0}}}', 200000)";
        const row2 =
            "INSERT INTO agent_message (at, data, ctx_window) VALUES (1700000002000, " ++
            "'{\"role\":\"assistant\",\"model\":\"anthropic/claude-opus-4-7\"," ++
            "\"usage\":{\"input\":50,\"output\":25,\"cacheRead\":5,\"cacheWrite\":0," ++
            "\"costAccounting\":{\"reported\":0.10,\"estimated\":0.02," ++
            "\"known\":0,\"estimates\":1,\"unknown\":0}}}', 200000)";
        try writer.db.exec(row1);
        try writer.db.exec(row2);
    }
    const idle_dir = try paths.run_file(arena, .native, root_a, .session, "s_idle");
    try write_test_file(
        io,
        try paths.join(arena, .native, &.{ idle_dir, paths.SETTINGS_FILE }),
        "{\"model\":\"anthropic/claude-opus-4-7\",\"thinking\":\"high\"}",
    );

    // Project B (no project/global model): test last-answer model, claude-code default, and unset.
    const db_last = try session_module.db_path(arena, root_b, "s_last");
    {
        var writer = try session_module.Writer.open(gpa, io, db_last, "s_last", 1_700_000_000_000);
        defer writer.close();
        var refusal: store.Refusal = .{};
        try store.ensure(writer.db, schema.in_place.agent_message, &refusal);
        const last_row =
            "INSERT INTO agent_message (at, data, ctx_window) VALUES (1700000001000, " ++
            "'{\"role\":\"assistant\",\"model\":\"openai-chatgpt/gpt-5\"," ++
            "\"usage\":{\"input\":10,\"output\":5,\"costAccounting\":" ++
            "{\"reported\":0.01,\"estimated\":0,\"known\":1,\"estimates\":0,\"unknown\":0}}}', " ++
            "128000)";
        try writer.db.exec(last_row);
    }
    const db_claude = try session_module.db_path(arena, root_b, "s_claude");
    {
        var writer = try session_module.Writer.open(
            gpa,
            io,
            db_claude,
            "s_claude",
            1_700_000_000_000,
        );
        defer writer.close();
        const backend_sql =
            "INSERT OR REPLACE INTO setting (key, value, author, at) " ++
            "VALUES ('backend', '\"claude-code\"', 'local', 1)";
        try writer.db.exec(backend_sql);
    }
    const db_empty = try session_module.db_path(arena, root_b, "s_empty");
    {
        var writer = try session_module.Writer.open(
            gpa,
            io,
            db_empty,
            "s_empty",
            1_700_000_000_000,
        );
        defer writer.close();
    }

    var stub: StubStarter = .{};
    var ready: Ready = .{};
    var system_clock: SystemClock = .init(io);
    var code: u8 = 99;
    const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
        .listen_dir = listen_dir,
        .settings_file = global_settings,
        .projects = &.{
            .{ .id = "pa", .root = root_a },
            .{ .id = "pb", .root = root_b },
        },
        .starter = stub.starter(),
        .clock = system_clock.clock(),
        .build = "test",
        .ready = Ready.on_ready,
        .ready_context = &ready,
        .pool_threads = 1,
    }, &code });
    defer {
        host.request_stop();
        thread.join();
    }
    try ready.wait(io);

    const socket_path = try paths.join(arena, .native, &.{ listen_dir, host.SOCKET_FILE });
    var client: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    defer host.fd_module.close(client.fd);
    var line: [2048]u8 = undefined;
    _ = try send_request(&client, &line, 1, "initialize", "{\"protocol_version\":1}");
    try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");

    // 1. Session with settings model, title, last_seq, and saved stats.
    const r_idle = try send_request(&client, &line, 2, "session/read", "{\"session\":\"s_idle\"}");
    const idle = try codec.decode(protocol.SessionReadResult, arena, try result_of(r_idle), null);
    try testing.expectEqualStrings("s_idle", idle.session.id);
    try testing.expectEqualStrings("Saved chat", idle.session.title);
    try testing.expectEqual(protocol.SessionStatus.idle, idle.session.status);
    try testing.expectEqual(@as(i64, 2), idle.session.last_seq);
    try testing.expect(!idle.session.held);
    try testing.expectEqual(@as(usize, 2), idle.settings.len);
    const model_s = find_setting(idle.settings, "model") orelse return error.MissingModel;
    try testing.expectEqualStrings("\"anthropic/claude-opus-4-7\"", model_s.value.json);
    const state_s = find_setting(idle.settings, "x-ymir/state") orelse return error.MissingState;
    try testing.expect(std.mem.find(u8, state_s.value.json, "\"isStreaming\":false") != null);
    try testing.expect(std.mem.find(u8, state_s.value.json, "\"provider\":\"anthropic\"") != null);
    try testing.expect(std.mem.find(u8, state_s.value.json, "\"id\":\"claude-opus-4-7\"") != null);
    try testing.expect(std.mem.find(u8, state_s.value.json, "\"thinkingLevel\":\"high\"") != null);
    try testing.expect(
        std.mem.find(u8, state_s.value.json, "\"thinkingSource\":\"session\"") != null,
    );
    try testing.expect(std.mem.find(u8, state_s.value.json, "\"contextWindow\":200000") != null);
    try testing.expectEqual(@as(i64, 150), idle.stats.input);
    try testing.expectEqual(@as(i64, 65), idle.stats.output);
    try testing.expectEqual(@as(i64, 25), idle.stats.cache_read);
    try testing.expectEqual(@as(i64, 10), idle.stats.cache_write);
    try testing.expectEqual(@as(i64, 250), idle.stats.tokens);
    try testing.expectApproxEqAbs(@as(f64, 0.35), idle.stats.cost, 1e-9);
    try testing.expectEqual(@as(?i64, null), idle.stats.context_tokens);
    try testing.expectEqual(@as(i64, 200_000), idle.stats.context_window);
    const acct = idle.stats.cost_accounting orelse return error.MissingAccounting;
    try testing.expectApproxEqAbs(@as(f64, 0.35), acct.reported, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.07), acct.estimated, 1e-9);
    try testing.expectEqual(@as(i64, 1), acct.known);
    try testing.expectEqual(@as(i64, 1), acct.estimates);
    try testing.expectEqual(@as(i64, 0), acct.unknown);

    // 2. Fallback to last assistant model when no model setting exists.
    const r_last = try send_request(&client, &line, 3, "session/read", "{\"session\":\"s_last\"}");
    const last = try codec.decode(protocol.SessionReadResult, arena, try result_of(r_last), null);
    const last_model = find_setting(last.settings, "model") orelse return error.MissingModel;
    try testing.expectEqualStrings("\"openai-chatgpt/gpt-5\"", last_model.value.json);
    try testing.expectEqual(@as(i64, 128_000), last.stats.context_window);

    // 3. Fallback to claude-code/default when backend is claude-code and no model is configured.
    const r_claude = try send_request(
        &client,
        &line,
        4,
        "session/read",
        "{\"session\":\"s_claude\"}",
    );
    const claude = try codec.decode(
        protocol.SessionReadResult,
        arena,
        try result_of(r_claude),
        null,
    );
    const claude_model = find_setting(claude.settings, "model") orelse return error.MissingModel;
    try testing.expectEqualStrings("\"claude-code/default\"", claude_model.value.json);

    // 4. Unset model omits settings and cost_accounting.
    const r_empty = try send_request(
        &client,
        &line,
        5,
        "session/read",
        "{\"session\":\"s_empty\"}",
    );
    const empty = try codec.decode(
        protocol.SessionReadResult,
        arena,
        try result_of(r_empty),
        null,
    );
    try testing.expectEqual(@as(usize, 0), empty.settings.len);
    try testing.expectEqual(@as(?protocol.CostAccounting, null), empty.stats.cost_accounting);

    try testing.expectEqual(@as(u32, 0), stub.starts.load(.acquire));
}

test "host: settings/read merges session layers without starting a runner" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    const safe_root = @import("safe_root");
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const base = try safe_root.create_host_root(gpa, io);
    defer gpa.free(base);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch |err|
        std.log.warn("idle settings/read test cleanup: {t}", .{err});

    const root_raw = try paths.join(arena, .native, &.{ base, "p" });
    const listen_dir = try paths.join(arena, .native, &.{ base, "l" });
    const global_settings = try paths.join(arena, .native, &.{ base, "global.json" });
    try std.Io.Dir.cwd().createDirPath(io, root_raw);
    try std.Io.Dir.cwd().createDirPath(io, listen_dir);
    const root = try paths.real_path(arena, io, root_raw);

    try write_test_file(io, global_settings, "{\"theme\":\"tokyo_moon\",\"model\":\"global/m\"}");
    try write_test_file(
        io,
        try paths.project_file(arena, .native, root, .local_settings),
        "{\"model\":\"project/m\",\"thinking\":\"medium\"}",
    );

    const db = try session_module.db_path(arena, root, "s_set");
    {
        var writer = try session_module.Writer.open(gpa, io, db, "s_set", 1);
        writer.close();
    }
    const s_dir = try paths.run_file(arena, .native, root, .session, "s_set");
    try write_test_file(
        io,
        try paths.join(arena, .native, &.{ s_dir, paths.SETTINGS_FILE }),
        "{\"model\":\"session/m\",\"thinking\":\"high\",\"theme\":\"invalid_theme\"}",
    );

    var stub: StubStarter = .{};
    var ready: Ready = .{};
    var system_clock: SystemClock = .init(io);
    var code: u8 = 99;
    const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
        .listen_dir = listen_dir,
        .settings_file = global_settings,
        .projects = &.{.{ .id = "p", .root = root }},
        .starter = stub.starter(),
        .clock = system_clock.clock(),
        .build = "test",
        .ready = Ready.on_ready,
        .ready_context = &ready,
        .pool_threads = 1,
    }, &code });
    defer {
        host.request_stop();
        thread.join();
    }
    try ready.wait(io);

    const socket_path = try paths.join(arena, .native, &.{ listen_dir, host.SOCKET_FILE });
    var client: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    defer host.fd_module.close(client.fd);
    var line: [2048]u8 = undefined;
    _ = try send_request(&client, &line, 1, "initialize", "{\"protocol_version\":1}");
    try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");

    // 1. Merged read (no scope, no keys): verifies precedence, chain, and invalid-value refusal.
    const r_all = try send_request(&client, &line, 2, "settings/read", "{\"session\":\"s_set\"}");
    const all = try codec.decode(protocol.SettingsReadResult, arena, try result_of(r_all), null);
    const m = find_setting(all.settings, "model") orelse return error.MissingModel;
    try testing.expectEqualStrings("\"session/m\"", m.value.json);
    try testing.expectEqual(protocol.SettingLayer.session, m.scope);
    try testing.expectEqual(@as(usize, 3), m.chain.len);
    const th = find_setting(all.settings, "thinking") orelse return error.MissingThinking;
    try testing.expectEqualStrings("\"high\"", th.value.json);
    try testing.expectEqual(protocol.SettingLayer.session, th.scope);
    const theme = find_setting(all.settings, "theme") orelse return error.MissingTheme;
    try testing.expectEqualStrings("\"tokyo_moon\"", theme.value.json);
    try testing.expectEqual(protocol.SettingLayer.global, theme.scope);
    var saw_refused = false;
    for (theme.chain) |entry| {
        if (entry.scope == .session and entry.refused) saw_refused = true;
    }
    try testing.expect(saw_refused);

    // 2. Keys filter on merged read.
    const r_keys = try send_request(
        &client,
        &line,
        3,
        "settings/read",
        "{\"session\":\"s_set\",\"keys\":[\"model\",\"thinking\"]}",
    );
    const keyed = try codec.decode(protocol.SettingsReadResult, arena, try result_of(r_keys), null);
    try testing.expectEqual(@as(usize, 2), keyed.settings.len);
    try testing.expect(find_setting(keyed.settings, "model") != null);
    try testing.expect(find_setting(keyed.settings, "thinking") != null);

    // 3. Explicit scope=session returns raw session layer entries sorted without chain.
    const r_sess = try send_request(
        &client,
        &line,
        4,
        "settings/read",
        "{\"session\":\"s_set\",\"scope\":\"session\"}",
    );
    const sess = try codec.decode(protocol.SettingsReadResult, arena, try result_of(r_sess), null);
    try testing.expectEqual(@as(usize, 3), sess.settings.len);
    try testing.expectEqualStrings("model", sess.settings[0].key);
    try testing.expectEqualStrings("\"session/m\"", sess.settings[0].value.json);
    try testing.expectEqual(protocol.SettingLayer.session, sess.settings[0].scope);
    try testing.expectEqual(@as(usize, 0), sess.settings[0].chain.len);
    try testing.expectEqualStrings("theme", sess.settings[1].key);
    try testing.expectEqualStrings("thinking", sess.settings[2].key);

    // 4. Explicit scope=project + keys filter.
    const r_proj = try send_request(
        &client,
        &line,
        5,
        "settings/read",
        "{\"session\":\"s_set\",\"scope\":\"project\",\"keys\":[\"model\"]}",
    );
    const proj = try codec.decode(protocol.SettingsReadResult, arena, try result_of(r_proj), null);
    try testing.expectEqual(@as(usize, 1), proj.settings.len);
    try testing.expectEqualStrings("\"project/m\"", proj.settings[0].value.json);
    try testing.expectEqual(protocol.SettingLayer.project, proj.settings[0].scope);

    // 5. Explicit scope=default.
    const r_def = try send_request(
        &client,
        &line,
        6,
        "settings/read",
        "{\"session\":\"s_set\",\"scope\":\"default\",\"keys\":[\"thinking\"]}",
    );
    const def = try codec.decode(protocol.SettingsReadResult, arena, try result_of(r_def), null);
    try testing.expectEqual(@as(usize, 1), def.settings.len);
    try testing.expectEqual(protocol.SettingLayer.default, def.settings[0].scope);

    try testing.expectEqual(@as(u32, 0), stub.starts.load(.acquire));
}

test "host: session/items serves idle regular session pages without starting a runner" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    const safe_root = @import("safe_root");
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const base = try safe_root.create_host_root(gpa, io);
    defer gpa.free(base);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch |err|
        std.log.warn("idle session/items test cleanup: {t}", .{err});

    const root = try paths.join(arena, .native, &.{ base, "p" });
    const listen_dir = try paths.join(arena, .native, &.{ base, "l" });
    try std.Io.Dir.cwd().createDirPath(io, root);
    try std.Io.Dir.cwd().createDirPath(io, listen_dir);

    const db = try session_module.db_path(arena, root, "s_items");
    {
        var writer = try session_module.Writer.open(gpa, io, db, "s_items", 1);
        defer writer.close();
        var item_id: [16]u8 = undefined;
        var msg_buf: [32]u8 = undefined;
        for (1..13) |n| {
            const id = try std.mem.print(&item_id, "m{d}", .{n});
            const msg = try std.mem.print(&msg_buf, "Msg {d}", .{n});
            try append_test_item(
                &writer,
                "s_items",
                1000 + @as(i64, @intCast(n)),
                @intCast(n),
                id,
                msg,
            );
        }
    }

    var stub: StubStarter = .{};
    var ready: Ready = .{};
    var system_clock: SystemClock = .init(io);
    var code: u8 = 99;
    const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
        .listen_dir = listen_dir,
        .projects = &.{.{ .id = "p", .root = root }},
        .starter = stub.starter(),
        .clock = system_clock.clock(),
        .build = "test",
        .ready = Ready.on_ready,
        .ready_context = &ready,
        .pool_threads = 1,
    }, &code });
    defer {
        host.request_stop();
        thread.join();
    }
    try ready.wait(io);

    const socket_path = try paths.join(arena, .native, &.{ listen_dir, host.SOCKET_FILE });
    var client: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    defer host.fd_module.close(client.fd);
    var line: [2048]u8 = undefined;
    _ = try send_request(&client, &line, 1, "initialize", "{\"protocol_version\":1}");
    try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");

    // Page 1: newest 5 items (Msg 8..12).
    const p1 = try send_request(
        &client,
        &line,
        2,
        "session/items",
        "{\"session\":\"s_items\",\"limit\":5}",
    );
    try testing.expect(std.mem.find(u8, p1, "\"Msg 12\"") != null);
    try testing.expect(std.mem.find(u8, p1, "\"Msg 8\"") != null);
    try testing.expect(std.mem.find(u8, p1, "\"Msg 7\"") == null);
    try testing.expect(std.mem.find(u8, p1, "\"next\":\"8\"") != null);

    // Page 2: older 5 items before seq 8 (Msg 3..7).
    const p2 = try send_request(
        &client,
        &line,
        3,
        "session/items",
        "{\"session\":\"s_items\",\"before\":\"8\",\"limit\":5}",
    );
    try testing.expect(std.mem.find(u8, p2, "\"Msg 7\"") != null);
    try testing.expect(std.mem.find(u8, p2, "\"Msg 3\"") != null);
    try testing.expect(std.mem.find(u8, p2, "\"Msg 2\"") == null);
    try testing.expect(std.mem.find(u8, p2, "\"next\":\"3\"") != null);

    // Page 3: remaining 2 items before seq 3 (Msg 1..2), no next cursor.
    const p3 = try send_request(
        &client,
        &line,
        4,
        "session/items",
        "{\"session\":\"s_items\",\"before\":\"3\",\"limit\":5}",
    );
    try testing.expect(std.mem.find(u8, p3, "\"Msg 1\"") != null);
    try testing.expect(std.mem.find(u8, p3, "\"Msg 2\"") != null);
    try testing.expect(std.mem.find(u8, p3, "\"next\"") == null);

    // Invalid bounds rejected without starting a runner.
    const bad_limit = try send_request(
        &client,
        &line,
        5,
        "session/items",
        "{\"session\":\"s_items\",\"limit\":0}",
    );
    try testing.expect(std.mem.find(u8, bad_limit, "\"invalid_params\"") != null);
    const bad_before = try send_request(
        &client,
        &line,
        6,
        "session/items",
        "{\"session\":\"s_items\",\"before\":\"0\"}",
    );
    try testing.expect(std.mem.find(u8, bad_before, "\"invalid_params\"") != null);

    try testing.expectEqual(@as(u32, 0), stub.starts.load(.acquire));
}

test "host: read methods reply while runner launches and forward once ready" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    const safe_root = @import("safe_root");
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const base = try safe_root.create_host_root(gpa, io);
    defer gpa.free(base);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch |err|
        std.log.warn("launching read test cleanup: {t}", .{err});

    const root = try paths.join(arena, .native, &.{ base, "p" });
    const listen_dir = try paths.join(arena, .native, &.{ base, "l" });
    try std.Io.Dir.cwd().createDirPath(io, root);
    try std.Io.Dir.cwd().createDirPath(io, listen_dir);

    const db = try session_module.db_path(arena, root, "s_launch");
    {
        var writer = try session_module.Writer.open(gpa, io, db, "s_launch", 1_700_000_000_000);
        defer writer.close();
        try writer.db.exec("UPDATE meta SET title = 'Launching chat' WHERE k = 0");
        try append_test_item(&writer, "s_launch", 1_700_000_001_000, 1, "m1", "Persisted msg");
    }
    const s_dir = try paths.run_file(arena, .native, root, .session, "s_launch");
    try write_test_file(
        io,
        try paths.join(arena, .native, &.{ s_dir, paths.SETTINGS_FILE }),
        "{\"model\":\"anthropic/claude-opus-4-7\"}",
    );

    var starter: ManualReadyStarter = .{};
    var ready: Ready = .{};
    var system_clock: SystemClock = .init(io);
    var code: u8 = 99;
    const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
        .listen_dir = listen_dir,
        .projects = &.{.{ .id = "p", .root = root }},
        .starter = .{ .context = &starter, .vtable = &.{ .start = ManualReadyStarter.start } },
        .clock = system_clock.clock(),
        .build = "test",
        .ready = Ready.on_ready,
        .ready_context = &ready,
        .pool_threads = 1,
    }, &code });
    defer {
        starter.release.set(io);
        host.request_stop();
        thread.join();
        host.fd_module.close(starter.runner_fd.load(.acquire));
    }
    try ready.wait(io);

    const socket_path = try paths.join(arena, .native, &.{ listen_dir, host.SOCKET_FILE });
    var c1: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    defer host.fd_module.close(c1.fd);
    var c2: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    defer host.fd_module.close(c2.fd);
    var line: [2048]u8 = undefined;
    _ = try send_request(&c1, &line, 1, "initialize", "{\"protocol_version\":1}");
    try c1.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");
    _ = try send_request(&c2, &line, 1, "initialize", "{\"protocol_version\":1}");
    try c2.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");

    // Start a runner launch for the existing persisted session (!creates_db).
    try write_request(&c1, &line, 2, "commands/list", "{\"session\":\"s_launch\"}");
    try starter.entered.waitTimeout(io, seconds(5));

    // Stage A: runner state is `.launching` (!creates_db). All 5 reads must answer immediately.
    const r_read_a = try send_request(&c2, &line, 10, "session/read", "{\"session\":\"s_launch\"}");
    try testing.expect(std.mem.find(u8, r_read_a, "\"Launching chat\"") != null);
    try testing.expect(std.mem.find(u8, r_read_a, "\"anthropic/claude-opus-4-7\"") != null);
    const r_set_a = try send_request(&c2, &line, 11, "settings/read", "{\"session\":\"s_launch\"}");
    try testing.expect(std.mem.find(u8, r_set_a, "\"anthropic/claude-opus-4-7\"") != null);
    const r_items_a = try send_request(
        &c2,
        &line,
        12,
        "session/items",
        "{\"session\":\"s_launch\"}",
    );
    try testing.expect(std.mem.find(u8, r_items_a, "\"Persisted msg\"") != null);
    const r_stats_a = try send_request(
        &c2,
        &line,
        13,
        "session/stats",
        "{\"session\":\"s_launch\"}",
    );
    try testing.expect(std.mem.find(u8, r_stats_a, "\"tokens\":0") != null);
    const r_queue_a = try send_request(&c2, &line, 14, "queue/list", "{\"session\":\"s_launch\"}");
    const q_a = try codec.decode(protocol.QueueResult, arena, try result_of(r_queue_a), null);
    try testing.expectEqual(@as(usize, 0), q_a.queue.len);
    // Release starter: runner transitions to `.live` with `ready == false` (no runner/ready).
    starter.release.set(io);
    var runner_fd: c.fd_t = host.FD_NONE;
    for (0..200) |_| {
        runner_fd = starter.runner_fd.load(.acquire);
        if (runner_fd >= 0) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    try testing.expect(runner_fd >= 0);
    // Give the host loop a brief beat to finish_launch into `.live` with `ready == false`.
    try io.sleep(.fromMilliseconds(30), .awake);

    // Stage B: `.live` and `!ready` (!creates_db); all 3 reads still answer immediately.
    const r_read_b = try send_request(&c2, &line, 20, "session/read", "{\"session\":\"s_launch\"}");
    try testing.expect(std.mem.find(u8, r_read_b, "\"Launching chat\"") != null);
    const r_set_b = try send_request(&c2, &line, 21, "settings/read", "{\"session\":\"s_launch\"}");
    try testing.expect(std.mem.find(u8, r_set_b, "\"anthropic/claude-opus-4-7\"") != null);
    const r_items_b = try send_request(
        &c2,
        &line,
        22,
        "session/items",
        "{\"session\":\"s_launch\"}",
    );
    try testing.expect(std.mem.find(u8, r_items_b, "\"Persisted msg\"") != null);
    const r_stats_b = try send_request(
        &c2,
        &line,
        24,
        "session/stats",
        "{\"session\":\"s_launch\"}",
    );
    try testing.expect(std.mem.find(u8, r_stats_b, "\"tokens\":0") != null);
    const r_queue_b = try send_request(&c2, &line, 25, "queue/list", "{\"session\":\"s_launch\"}");
    const q_b = try codec.decode(protocol.QueueResult, arena, try result_of(r_queue_b), null);
    try testing.expectEqual(@as(usize, 0), q_b.queue.len);

    // Stage C: runner sends `runner/ready` -> becomes authoritative and receives forwarded reads.
    var runner: LineIn = .{ .fd = runner_fd };
    try runner.send("{\"jsonrpc\":\"2.0\",\"method\":\"runner/ready\",\"params\":" ++
        "{\"session\":\"s_launch\",\"last_seq\":1}}\n");
    const cmd_fwd = try runner.expect("\"method\":\"commands/list\"");
    const cmd_id_start = (std.mem.find(u8, cmd_fwd, "\"id\":") orelse return error.NoId) + 5;
    var cmd_id_end = cmd_id_start;
    while (cmd_id_end < cmd_fwd.len and cmd_fwd[cmd_id_end] >= '0' and
        cmd_fwd[cmd_id_end] <= '9') cmd_id_end += 1;
    var reply_buf: [256]u8 = undefined;
    try runner.send(try std.mem.print(
        &reply_buf,
        "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"live\":true}}}}\n",
        .{cmd_fwd[cmd_id_start..cmd_id_end]},
    ));
    _ = try c1.expect("\"id\":2,");

    // This runner did not say that it reads `before`: the host refuses it.
    const refused_before = try send_request(&c2, &line, 23, "turn/start", "{\"session\":" ++
        "\"s_launch\",\"input\":{\"text\":\"go\"},\"before\":\"i0\"}");
    try testing.expect(std.mem.find(u8, refused_before, "older than the host") != null);

    // Live ready runner now receives forwarded session/read, settings/read, session/items,
    // session/stats, and queue/list.
    const methods_to_check = [_]struct { id: u32, name: []const u8, marker: []const u8 }{
        .{ .id = 30, .name = "session/read", .marker = "from_live_read" },
        .{ .id = 31, .name = "settings/read", .marker = "from_live_settings" },
        .{ .id = 32, .name = "session/items", .marker = "from_live_items" },
        .{ .id = 33, .name = "session/stats", .marker = "from_live_stats" },
        .{ .id = 34, .name = "queue/list", .marker = "from_live_queue" },
    };
    for (methods_to_check) |m| {
        try write_request(&c2, &line, m.id, m.name, "{\"session\":\"s_launch\"}");
        var needle_buf: [64]u8 = undefined;
        const method_pat = try std.mem.print(&needle_buf, "\"method\":\"{s}\"", .{m.name});
        const fwd = try runner.expect(method_pat);
        const id_start = (std.mem.find(u8, fwd, "\"id\":") orelse return error.NoId) + 5;
        var id_end = id_start;
        while (id_end < fwd.len and fwd[id_end] >= '0' and fwd[id_end] <= '9') id_end += 1;
        try runner.send(try std.mem.print(
            &reply_buf,
            "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"{s}\":true}}}}\n",
            .{ fwd[id_start..id_end], m.marker },
        ));
        const got = try c2.expect(try std.mem.print(&needle_buf, "\"id\":{d},", .{m.id}));
        try testing.expect(std.mem.find(u8, got, m.marker) != null);
    }
    try testing.expectEqual(@as(u32, 1), starter.starts.load(.acquire));
}

test "host: unknown or wrong-project session returns not_found without starting a runner" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    const safe_root = @import("safe_root");
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const base = try safe_root.create_host_root(gpa, io);
    defer gpa.free(base);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch |err|
        std.log.warn("not_found read test cleanup: {t}", .{err});

    const root_a = try paths.join(arena, .native, &.{ base, "pa" });
    const root_b = try paths.join(arena, .native, &.{ base, "pb" });
    const listen_dir = try paths.join(arena, .native, &.{ base, "l" });
    try std.Io.Dir.cwd().createDirPath(io, root_a);
    try std.Io.Dir.cwd().createDirPath(io, root_b);
    try std.Io.Dir.cwd().createDirPath(io, listen_dir);

    const db = try session_module.db_path(arena, root_a, "s_known");
    {
        var writer = try session_module.Writer.open(gpa, io, db, "s_known", 1);
        writer.close();
    }
    const run_db = try session_module.run_db_path(arena, root_a, "yw_run_only");
    {
        var writer = try session_module.Writer.open(gpa, io, run_db, "yw_run_only", 1);
        defer writer.close();
        try append_test_item(&writer, "yw_run_only", 1001, 1, "r1", "Run item");
    }

    var stub: StubStarter = .{};
    var ready: Ready = .{};
    var system_clock: SystemClock = .init(io);
    var code: u8 = 99;
    const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
        .listen_dir = listen_dir,
        .projects = &.{
            .{ .id = "pa", .root = root_a },
            .{ .id = "pb", .root = root_b },
        },
        .starter = stub.starter(),
        .clock = system_clock.clock(),
        .build = "test",
        .ready = Ready.on_ready,
        .ready_context = &ready,
        .pool_threads = 1,
    }, &code });
    defer {
        host.request_stop();
        thread.join();
    }
    try ready.wait(io);

    const socket_path = try paths.join(arena, .native, &.{ listen_dir, host.SOCKET_FILE });
    var client: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    defer host.fd_module.close(client.fd);
    var line: [2048]u8 = undefined;
    _ = try send_request(&client, &line, 1, "initialize", "{\"protocol_version\":1}");
    try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");

    // 1. Missing session returns not_found for all 3 methods.
    const missing_methods = [_][]const u8{ "session/read", "settings/read", "session/items" };
    for (missing_methods, 2..) |method_name, req_id| {
        const reply = try send_request(
            &client,
            &line,
            @intCast(req_id),
            method_name,
            "{\"session\":\"s_missing\"}",
        );
        try testing.expect(std.mem.find(u8, reply, "\"not_found\"") != null);
    }

    // 2. Existing session with mismatched project hint returns not_found for all 3 methods.
    for (missing_methods, 10..) |method_name, req_id| {
        const reply = try send_request(
            &client,
            &line,
            @intCast(req_id),
            method_name,
            "{\"session\":\"s_known\",\"project\":\"pb\"}",
        );
        try testing.expect(std.mem.find(u8, reply, "\"not_found\"") != null);
    }

    // 3. Subagent run folder: session/read & settings/read return not_found; items succeeds.
    const run_read = try send_request(
        &client,
        &line,
        20,
        "session/read",
        "{\"session\":\"yw_run_only\"}",
    );
    try testing.expect(std.mem.find(u8, run_read, "\"not_found\"") != null);
    const run_settings = try send_request(
        &client,
        &line,
        21,
        "settings/read",
        "{\"session\":\"yw_run_only\"}",
    );
    try testing.expect(std.mem.find(u8, run_settings, "\"not_found\"") != null);
    const run_items = try send_request(
        &client,
        &line,
        22,
        "session/items",
        "{\"session\":\"yw_run_only\"}",
    );
    try testing.expect(std.mem.find(u8, run_items, "\"Run item\"") != null);

    try testing.expectEqual(@as(u32, 0), stub.starts.load(.acquire));
}

test "host: subscribe 1-shot snapshot includes settings and tree_cost without starting a runner" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    const safe_root = @import("safe_root");
    const store = @import("../store/store.zig");
    const schema = @import("../store/schema.zig");
    const ymir_db_module = @import("../store/ymir_db.zig");
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const base = try safe_root.create_host_root(gpa, io);
    defer gpa.free(base);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch |err|
        std.log.warn("subscribe 1-shot snapshot test cleanup: {t}", .{err});

    const root_a = try paths.join(arena, .native, &.{ base, "pa" });
    const listen_dir = try paths.join(arena, .native, &.{ base, "l" });
    const state_root = try paths.join(arena, .native, &.{ base, "state" });
    const global_settings = try paths.join(arena, .native, &.{ base, "global.json" });
    try std.Io.Dir.cwd().createDirPath(io, root_a);
    try std.Io.Dir.cwd().createDirPath(io, listen_dir);
    try std.Io.Dir.cwd().createDirPath(io, state_root);
    try write_test_file(io, global_settings, "{\"theme\":\"targino\"}");

    // Seed global ymir.db with main + subagent usage_ledger rows for tree_cost rollup.
    {
        const ymir_path = try paths.join(
            arena,
            .native,
            &.{ state_root, ymir_db_module.FILE_NAME },
        );
        const ymir_path_z = try arena.dupeSentinel(u8, ymir_path, 0);
        var refusal: store.Refusal = .{};
        var ydb = try store.open(.ymir, ymir_path_z, .read_write, &refusal);
        defer ydb.close();
        try ydb.exec(
            "INSERT INTO usage_ledger (ts_ms, session_id, root_session_id, run_id, provider, " ++
                "model, kind, model_calls, input_tokens, output_tokens, reported_cost_usd) " ++
                "VALUES " ++
                "(1700000001000, 's_snap', 's_snap', '', 'anthropic', 'claude-opus-4-7', " ++
                "'conversation', 1, 100, 40, 0.30)," ++
                "(1700000002000, 'yw_sub1', 's_snap', 'yw_sub1', " ++
                "'anthropic', 'claude-opus-4-7', " ++
                "'conversation', 1, 200, 80, 0.45)",
        );
    }

    // Seed persisted session DB + layered session settings.
    const db_snap = try session_module.db_path(arena, root_a, "s_snap");
    {
        var writer = try session_module.Writer.open(gpa, io, db_snap, "s_snap", 1_700_000_000_000);
        defer writer.close();
        try writer.db.exec("UPDATE meta SET title = 'Snapshot session' WHERE k = 0");
        try append_test_item(&writer, "s_snap", 1_700_000_001_000, 1, "i1", "hello snapshot");
        var refusal: store.Refusal = .{};
        try store.ensure(writer.db, schema.in_place.agent_message, &refusal);
        try writer.db.exec(
            "INSERT INTO agent_message (at, data, ctx_window) VALUES (1700000001000, " ++
                "'{\"role\":\"assistant\",\"model\":\"anthropic/claude-opus-4-7\"," ++
                "\"usage\":{\"input\":100,\"output\":40,\"cacheRead\":10,\"cacheWrite\":5," ++
                "\"costAccounting\":{\"reported\":0.30,\"estimated\":0.0,\"known\":1," ++
                "\"estimates\":0,\"unknown\":0}}}', 200000)",
        );
    }
    const snap_dir = try paths.run_file(arena, .native, root_a, .session, "s_snap");
    try write_test_file(
        io,
        try paths.join(arena, .native, &.{ snap_dir, paths.SETTINGS_FILE }),
        "{\"model\":\"anthropic/claude-opus-4-7\",\"mode\":\"auto\",\"thinking\":\"high\"}",
    );

    var stub: StubStarter = .{};
    var ready: Ready = .{};
    var system_clock: SystemClock = .init(io);
    var code: u8 = 99;
    const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
        .listen_dir = listen_dir,
        .state_root = state_root,
        .settings_file = global_settings,
        .projects = &.{.{ .id = "pa", .root = root_a }},
        .starter = stub.starter(),
        .clock = system_clock.clock(),
        .build = "test",
        .ready = Ready.on_ready,
        .ready_context = &ready,
        .pool_threads = 1,
    }, &code });
    defer {
        host.request_stop();
        thread.join();
    }
    try ready.wait(io);

    const socket_path = try paths.join(arena, .native, &.{ listen_dir, host.SOCKET_FILE });
    var client: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    defer host.fd_module.close(client.fd);
    var line: [16384]u8 = undefined;
    _ = try send_request(&client, &line, 1, "initialize", "{\"protocol_version\":1}");
    try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");

    // 1. Cold session/subscribe returns 1-shot settings and stats (with tree_cost).
    const sub_reply = try send_request(
        &client,
        &line,
        2,
        "session/subscribe",
        "{\"session\":\"s_snap\",\"snapshot\":\"auto\"}",
    );
    const sub = try codec.decode(protocol.SubscribeResult, arena, try result_of(sub_reply), null);
    const snap = sub.snapshot orelse return error.MissingSnapshot;
    try testing.expectEqualStrings("s_snap", snap.session.id);
    try testing.expectEqualStrings("Snapshot session", snap.session.title);
    const model_s = find_setting(snap.settings, "model") orelse return error.MissingModel;
    try testing.expectEqualStrings("\"anthropic/claude-opus-4-7\"", model_s.value.json);
    const mode_s = find_setting(snap.settings, "mode") orelse return error.MissingMode;
    try testing.expectEqualStrings("\"auto\"", mode_s.value.json);
    const thinking_s = find_setting(snap.settings, "thinking") orelse return error.MissingThinking;
    try testing.expectEqualStrings("\"high\"", thinking_s.value.json);
    const theme_s = find_setting(snap.settings, "theme") orelse return error.MissingTheme;
    try testing.expectEqualStrings("\"targino\"", theme_s.value.json);

    const stats = snap.stats orelse return error.MissingStats;
    try testing.expectEqual(@as(i64, 155), stats.tokens);
    try testing.expectEqual(@as(i64, 200_000), stats.context_window);
    const tc = stats.tree_cost orelse return error.MissingTreeCost;
    try testing.expectApproxEqAbs(@as(f64, 0.30), tc.main, 1e-6);
    try testing.expectApproxEqAbs(@as(f64, 0.45), tc.subagents, 1e-6);
    try testing.expectApproxEqAbs(@as(f64, 0.75), tc.total, 1e-6);
    try testing.expectEqual(@as(i64, 0), tc.unknown);

    // 2. Cold session/read also populates stats.tree_cost without starting a runner.
    const read_reply = try send_request(
        &client,
        &line,
        3,
        "session/read",
        "{\"session\":\"s_snap\"}",
    );
    const read = try codec.decode(
        protocol.SessionReadResult,
        arena,
        try result_of(read_reply),
        null,
    );
    const read_tc = read.stats.tree_cost orelse return error.MissingTreeCost;
    try testing.expectApproxEqAbs(@as(f64, 0.30), read_tc.main, 1e-6);
    try testing.expectApproxEqAbs(@as(f64, 0.45), read_tc.subagents, 1e-6);
    try testing.expectApproxEqAbs(@as(f64, 0.75), read_tc.total, 1e-6);

    try testing.expectEqual(@as(u32, 0), stub.starts.load(.acquire));
}

test "host subagents: stop pauses running runs and keeps manual pauses" {
    const gpa = testing.allocator;
    const io = testing.io;
    const subagents = host.subagents;
    const db_module = @import("../subagent/db.zig");
    const run_module = @import("../subagent/run.zig");
    var clock: @import("../clock.zig").FakeClock = .{ .wall = 1_000 };
    var loop = try host.Loop.init(gpa, io, clock.clock(), .{});
    defer loop.deinit();
    var pool = try host.Pool.init(gpa, io, &loop, host.token(.pool_signal, 0, 0, 0), .{
        .threads = 1,
        .jobs_max = 4,
    });
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const table = try gpa.alloc(subagents.Project, 1);
    defer gpa.free(table);
    subagents.init_table(table);
    var procs: [4]subagents.Proc = @splat(.{});
    var stub: StubStarter = .{};
    var h: host.Host = .{
        .gpa = gpa,
        .io = io,
        .loop = &loop,
        .pool = &pool,
        .config = .{
            .listen_dir = "",
            .starter = stub.starter(),
            .build = "",
            .clock = clock.clock(),
        },
        .subagents = table,
        .subagent_procs = &procs,
        .out = .init(gpa),
        .arena = .init(gpa),
    };
    defer h.arena.deinit();
    defer h.out.deinit();
    defer h.projects.deinit(gpa);
    defer subagents.stop(&h);
    defer pool.deinit();
    try h.projects.append(gpa, .{ .root = root, .id = "id0" });
    try testing.expect(subagents.open(&h, 0, .create));
    const run_a: run_module.Run = .{
        .id = "yw_stop_run",
        .parent = "sup:s1",
        .cwd = root,
        .task = "keep going",
        .worktree = false,
    };
    const run_m: run_module.Run = .{
        .id = "yw_stop_manual",
        .parent = "sup:s1",
        .cwd = root,
        .task = "stay paused",
        .worktree = false,
    };
    const idx_a = try table[0].scheduler.start(try run_a.clone(gpa));
    const idx_m = try table[0].scheduler.start(try run_m.clone(gpa));
    try testing.expectEqual(run_module.State.running, table[0].scheduler.actor.get(idx_a).state);
    try table[0].scheduler.send(.{ .pause = .{ .run = idx_m, .reason = "user pause" } });
    try testing.expectEqual(run_module.State.sleeping, table[0].scheduler.actor.get(idx_m).state);

    h.stopping = true;
    subagents.stop(&h);

    const db = subagents.open_project_db(gpa, io, root, false) orelse return error.TestMissingDb;
    defer {
        var owned = db;
        owned.close();
    }
    var got_a = (try db_module.run_get(db, gpa, "yw_stop_run")) orelse return error.TestMissingRun;
    defer got_a.deinit(gpa);
    try testing.expectEqual(run_module.State.sleeping, got_a.state);
    try testing.expectEqual(run_module.WaitKind.paused, got_a.wait_kind);
    try testing.expectEqual(run_module.PauseCause.host_restart, got_a.pause_cause);
    var got_m = (try db_module.run_get(db, gpa, "yw_stop_manual")) orelse
        return error.TestMissingRun;
    defer got_m.deinit(gpa);
    try testing.expectEqual(run_module.State.sleeping, got_m.state);
    try testing.expectEqual(run_module.WaitKind.paused, got_m.wait_kind);
    try testing.expectEqual(run_module.PauseCause.manual, got_m.pause_cause);

    // Reopening a scheduler recovers: host_restart resumes to running, manual pause stays paused.
    const Scheduler = @import("../subagent/scheduler.zig");
    const FakeRunners = struct {
        spawned: u32 = 0,
        fn spawn_fn(ctx: *anyopaque, _: *const run_module.Run) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.spawned += 1;
        }
        fn kill_fn(_: *anyopaque, _: *const run_module.Run) void {}
        const VTABLE: Scheduler.Runners.VTable = .{ .spawn = spawn_fn, .kill = kill_fn };
    };
    const FakePreparer = struct {
        fn begin_fn(_: *anyopaque, _: u32, _: *const run_module.Run) void {}
    };
    var runners: FakeRunners = .{};
    var preparer: FakePreparer = .{};
    var recovered: Scheduler = .init(gpa, db, clock.clock(), .{
        .runners = .{ .context = &runners, .vtable = &FakeRunners.VTABLE },
        .preparer = .{ .context = &preparer, .begin_fn = FakePreparer.begin_fn },
    });
    defer recovered.deinit();
    try testing.expectEqual(@as(u32, 2), try recovered.recover());
    try testing.expectEqual(@as(u32, 1), runners.spawned);
    const rec_a = recovered.actor.get(recovered.actor.find("yw_stop_run").?);
    try testing.expectEqual(run_module.State.running, rec_a.state);
    try testing.expectEqual(run_module.WaitKind.none, rec_a.wait_kind);
    try testing.expectEqual(run_module.PauseCause.manual, rec_a.pause_cause);
    try testing.expectEqual(@as(u32, 2), rec_a.attempts);
    const rec_m = recovered.actor.get(recovered.actor.find("yw_stop_manual").?);
    try testing.expectEqual(run_module.State.sleeping, rec_m.state);
    try testing.expectEqual(run_module.WaitKind.paused, rec_m.wait_kind);
    try testing.expectEqual(run_module.PauseCause.manual, rec_m.pause_cause);
}

test "host: ProcessStarter resolves retargeted runner_bin symlink per spawn" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try paths.real_path(arena, io, try tmp.dir.realPathFileAlloc(io, ".", arena));
    const marker = try paths.join(arena, .native, &.{ base, "ran.txt" });
    const bin_v1 = try paths.join(arena, .native, &.{ base, "bin_v1" });
    const bin_v2 = try paths.join(arena, .native, &.{ base, "bin_v2" });
    const current = try paths.join(arena, .native, &.{ base, "current" });
    const current_next = try paths.join(arena, .native, &.{ base, "current.next" });

    const cwd = std.Io.Dir.cwd();
    try cwd.writeFile(io, .{
        .sub_path = bin_v1,
        .data = try arena.print("#!/bin/sh\nprintf v1 > \"{s}\"\n", .{marker}),
    });
    try cwd.writeFile(io, .{
        .sub_path = bin_v2,
        .data = try arena.print("#!/bin/sh\nprintf v2 > \"{s}\"\n", .{marker}),
    });
    try testing.expectEqual(@as(c_int, 0), c.chmod(try arena.dupeSentinel(u8, bin_v1, 0), 0o755));
    try testing.expectEqual(@as(c_int, 0), c.chmod(try arena.dupeSentinel(u8, bin_v2, 0), 0o755));
    try tmp.dir.symLink(io, bin_v1, "current", .{});

    var process_starter: @import("runners.zig").ProcessStarter = .{
        .exe = bin_v1,
        .runner_bin = current,
        .env = &.{},
        .log_dir = "",
    };
    const starter_iface = process_starter.starter();

    const spawn_and_read = struct {
        fn call(
            alloc: std.mem.Allocator,
            test_io: std.Io,
            iface: host.Starter,
            root_dir: []const u8,
            marker_path: []const u8,
        ) ![]u8 {
            std.Io.Dir.cwd().deleteFile(test_io, marker_path) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
            const started = iface.vtable.start(iface.context, .{
                .gpa = alloc,
                .io = test_io,
                .root = root_dir,
                .session = "s_dyn",
                .cwd = "",
            }) orelse return error.ProcessStartFailed;
            defer host.fd_module.close(started.fd);
            if (started.pid) |pid| {
                var status: c_int = 0;
                _ = c.waitpid(pid, &status, 0);
            }
            return std.Io.Dir.cwd().readFileAlloc(test_io, marker_path, alloc, .limited(64));
        }
    }.call;

    // 1. Initial spawn follows symlink -> bin_v1.
    const out1 = try spawn_and_read(arena, io, starter_iface, base, marker);
    try testing.expectEqualStrings("v1", out1);

    // 2. Atomically retarget symlink -> bin_v2; next spawn picks up bin_v2 without restarting host.
    try tmp.dir.symLink(io, bin_v2, "current.next", .{});
    try std.Io.Dir.rename(cwd, current_next, cwd, current, io);
    const out2 = try spawn_and_read(arena, io, starter_iface, base, marker);
    try testing.expectEqualStrings("v2", out2);

    // 3. Remove symlink mid-swap; spawn falls back cleanly to self.exe (bin_v1).
    try cwd.deleteFile(io, current);
    const out3 = try spawn_and_read(arena, io, starter_iface, base, marker);
    try testing.expectEqualStrings("v1", out3);
}

test "host: x-ymir/session/reload reloads idle runner and guards busy runner" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try @import("safe_root").create_host_root(gpa, io);
    defer gpa.free(root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch |err|
        std.log.warn("cannot remove host test folder: {t}", .{err});
    const listen_dir = try paths.join(arena, .native, &.{ root, "l" });
    try std.Io.Dir.cwd().createDirPath(io, listen_dir);

    const s1_db = try session_module.db_path(arena, root, "s_1");
    {
        var w1 = try session_module.Writer.open(gpa, io, s1_db, "s_1", 1);
        w1.close();
    }
    const s2_db = try session_module.db_path(arena, root, "s_2");
    {
        var w2 = try session_module.Writer.open(gpa, io, s2_db, "s_2", 2);
        w2.close();
    }
    var resolved = try project.resolve(gpa, io, root, true);
    defer resolved.deinit(gpa);

    const MultiStarter = struct {
        mu: std.Io.Mutex = .init,
        cond: std.Io.Condition = .init,
        fds: [8]c.fd_t = @splat(host.FD_NONE),
        count: u32 = 0,

        const vtable: host.Starter.VTable = .{ .start = start_fn };

        fn starter(self: *@This()) host.Starter {
            return .{ .context = self, .vtable = &vtable };
        }

        fn start_fn(context: *anyopaque, request: host.StartRequest) ?host.Started {
            const self: *@This() = @ptrCast(@alignCast(context));
            const pair = host.runners.socket_pair() orelse return null;
            var ready_buf: [192]u8 = undefined;
            const ready = std.mem.print(
                &ready_buf,
                "{{\"jsonrpc\":\"2.0\",\"method\":\"runner/ready\",\"params\":" ++
                    "{{\"session\":\"{s}\",\"last_seq\":0}}}}\n",
                .{request.session},
            ) catch {
                host.fd_module.close_pair(pair);
                return null;
            };
            _ = c.write(pair[1], ready.ptr, ready.len);
            self.mu.lockUncancelable(testing.io);
            defer self.mu.unlock(testing.io);
            if (self.count >= self.fds.len) {
                host.fd_module.close_pair(pair);
                return null;
            }
            self.fds[self.count] = pair[1];
            self.count += 1;
            self.cond.broadcast(testing.io);
            return .{ .fd = pair[0], .pid = null };
        }

        fn wait_fd(self: *@This(), test_io: std.Io, index: u32) !c.fd_t {
            self.mu.lockUncancelable(test_io);
            defer self.mu.unlock(test_io);
            for (0..64) |_| {
                if (self.count > index) return self.fds[index];
                self.cond.waitTimeout(test_io, &self.mu, seconds(5)) catch return error.Timeout;
            }
            return error.Timeout;
        }

        fn close_all(self: *@This()) void {
            self.mu.lockUncancelable(testing.io);
            defer self.mu.unlock(testing.io);
            for (self.fds[0..self.count]) |fd| {
                if (fd >= 0) host.fd_module.close(fd);
            }
        }
    };

    var multi: MultiStarter = .{};
    defer multi.close_all();
    var ready: Ready = .{};
    var clock: @import("../clock.zig").FakeClock = .{ .wall = 1_000 };
    var code: u8 = 99;
    const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
        .listen_dir = listen_dir,
        .projects = &.{.{ .id = &resolved.id, .root = root }},
        .starter = multi.starter(),
        .clock = clock.clock(),
        .build = "test",
        .ready = Ready.on_ready,
        .ready_context = &ready,
        .pool_threads = 1,
    }, &code });
    var joined = false;
    defer if (!joined) {
        host.request_stop();
        thread.join();
    };
    try ready.wait(io);

    const socket_path = try paths.join(arena, .native, &.{ listen_dir, host.SOCKET_FILE });
    var client: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    defer host.fd_module.close(client.fd);
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":" ++
        "{\"protocol_version\":1,\"level\":\"drive\"}}\n");
    _ = try client.expect("\"id\":1,");
    try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");

    var reloader: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    defer host.fd_module.close(reloader.fd);
    try reloader.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":" ++
        "{\"protocol_version\":1,\"level\":\"drive\"}}\n");
    _ = try reloader.expect("\"id\":1,");
    try reloader.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");

    // 1. Unknown session returns not_found.
    try reloader.send("{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"x-ymir/session/reload\"," ++
        "\"params\":{\"session\":\"s_missing\"}}\n");
    const missing_reply = try reloader.expect("\"id\":10,");
    try testing.expect(std.mem.find(u8, missing_reply, "\"kind\":\"not_found\"") != null);

    // 2. Existing session with no live runner returns reloaded=false, was_running=false.
    try reloader.send("{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"x-ymir/session/reload\"," ++
        "\"params\":{\"session\":\"s_1\"}}\n");
    const cold_reply = try reloader.expect("\"id\":11,");
    const cold_res = try codec.decode(
        protocol.XSessionReloadResult,
        arena,
        try result_of(cold_reply),
        null,
    );
    try testing.expectEqualStrings("s_1", cold_res.session);
    try testing.expect(!cold_res.reloaded);
    try testing.expect(!cold_res.was_running);

    // 3. Subscribe client to s_1 and s_2, and start live runners for both sessions.
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/subscribe\"," ++
        "\"params\":{\"session\":\"s_1\"}}\n");
    _ = try client.expect("\"id\":2,");
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/subscribe\"," ++
        "\"params\":{\"session\":\"s_2\"}}\n");
    _ = try client.expect("\"id\":3,");

    try client.send("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"commands/list\"," ++
        "\"params\":{\"session\":\"s_1\"}}\n");
    var runner_s1_v1: LineIn = .{ .fd = try multi.wait_fd(io, 0) };
    const r1_req = try runner_s1_v1.expect("\"method\":\"commands/list\"");
    const r1_fid = try forwarded_id(r1_req);
    try runner_s1_v1.send(try arena.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"commands\":[]}}}}\n",
        .{r1_fid},
    ));
    _ = try client.expect("\"id\":4,");

    try client.send("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"commands/list\"," ++
        "\"params\":{\"session\":\"s_2\"}}\n");
    var runner_s2: LineIn = .{ .fd = try multi.wait_fd(io, 1) };
    const r2_req = try runner_s2.expect("\"method\":\"commands/list\"");
    const r2_fid = try forwarded_id(r2_req);
    try runner_s2.send(try arena.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"commands\":[]}}}}\n",
        .{r2_fid},
    ));
    _ = try client.expect("\"id\":5,");

    // 4. Reload idle s_1 from the second client while client remains subscribed.
    try reloader.send("{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"x-ymir/session/reload\"," ++
        "\"params\":{\"session\":\"s_1\"}}\n");
    const idle_reply = try reloader.expect("\"id\":12,");
    const idle_res = try codec.decode(
        protocol.XSessionReloadResult,
        arena,
        try result_of(idle_reply),
        null,
    );
    try testing.expectEqualStrings("s_1", idle_res.session);
    try testing.expect(idle_res.reloaded);
    try testing.expect(idle_res.was_running);

    // Client receives status.updated for s_1 and old s_1 runner gets EOF.
    const status_ev = try client.expect("\"type\":\"status.updated\"");
    try testing.expect(std.mem.find(u8, status_ev, "the session runner was reloaded") != null);
    var eof_buf: [16]u8 = undefined;
    var pfd = [1]c.pollfd{.{ .fd = runner_s1_v1.fd, .events = c.POLL.IN, .revents = 0 }};
    try testing.expectEqual(@as(c_int, 1), c.poll(&pfd, 1, 2000));
    try testing.expectEqual(@as(isize, 0), c.read(runner_s1_v1.fd, &eof_buf, eof_buf.len));

    // Sibling session s_2 is still alive on its original runner without respawning.
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"commands/list\"," ++
        "\"params\":{\"session\":\"s_2\"}}\n");
    const r2_again = try runner_s2.expect("\"method\":\"commands/list\"");
    const r2_fid2 = try forwarded_id(r2_again);
    try runner_s2.send(try arena.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"commands\":[]}}}}\n",
        .{r2_fid2},
    ));
    _ = try client.expect("\"id\":6,");

    // Next request on s_1 spawns a fresh runner; existing subscription still gets events.
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"commands/list\"," ++
        "\"params\":{\"session\":\"s_1\"}}\n");
    var runner_s1_v2: LineIn = .{ .fd = try multi.wait_fd(io, 2) };
    const r1v2_req = try runner_s1_v2.expect("\"method\":\"commands/list\"");
    const r1v2_fid = try forwarded_id(r1v2_req);
    try runner_s1_v2.send(try arena.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"commands\":[]}}}}\n",
        .{r1v2_fid},
    ));
    _ = try client.expect("\"id\":7,");
    const ev_after_reload = host.EVENT_PREFIX ++
        "{\"seq\":1,\"type\":\"note\",\"session\":\"s_1\",\"data\":{}}}";
    try runner_s1_v2.send(ev_after_reload ++ "\n");
    try testing.expectEqualStrings(ev_after_reload, try client.expect("\"type\":\"note\""));

    // 5. Busy runner (in-flight request) refuses reload when force=false, staying untouched.
    try client.send("{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"commands/list\"," ++
        "\"params\":{\"session\":\"s_1\"}}\n");
    const inflight = try runner_s1_v2.expect("\"method\":\"commands/list\"");
    const inflight_fid = try forwarded_id(inflight);
    try reloader.send("{\"jsonrpc\":\"2.0\",\"id\":13,\"method\":\"x-ymir/session/reload\"," ++
        "\"params\":{\"session\":\"s_1\",\"force\":false}}\n");
    const busy_req_reply = try reloader.expect("\"id\":13,");
    try testing.expect(std.mem.find(u8, busy_req_reply, "\"kind\":\"conflict\"") != null);
    try testing.expect(std.mem.find(u8, busy_req_reply, "answering a request") != null);
    // Finish the in-flight request to prove the runner was untouched.
    try runner_s1_v2.send(try arena.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"commands\":[]}}}}\n",
        .{inflight_fid},
    ));
    _ = try client.expect("\"id\":8,");

    // 6. Active turn in session.db refuses reload when force=false, and succeeds with force=true.
    {
        var w1 = try session_module.Writer.open(gpa, io, s1_db, "s_1", 10);
        defer w1.close();
        _ = try w1.append(10, protocol.Event{
            .seq = 0,
            .session = "s_1",
            .turn = "t_1",
            .type = .@"turn.started",
            .at = "1970-01-01T00:00:00.010Z",
            .data = .{ .json = "{}" },
        }, null);
    }
    try reloader.send("{\"jsonrpc\":\"2.0\",\"id\":14,\"method\":\"x-ymir/session/reload\"," ++
        "\"params\":{\"session\":\"s_1\"}}\n");
    const busy_turn_reply = try reloader.expect("\"id\":14,");
    try testing.expect(std.mem.find(u8, busy_turn_reply, "\"kind\":\"conflict\"") != null);
    try testing.expect(std.mem.find(u8, busy_turn_reply, "a turn runs in the session") != null);

    try reloader.send("{\"jsonrpc\":\"2.0\",\"id\":15,\"method\":\"x-ymir/session/reload\"," ++
        "\"params\":{\"session\":\"s_1\",\"force\":true}}\n");
    const force_reply = try reloader.expect("\"id\":15,");
    const force_res = try codec.decode(
        protocol.XSessionReloadResult,
        arena,
        try result_of(force_reply),
        null,
    );
    try testing.expectEqualStrings("s_1", force_res.session);
    try testing.expect(force_res.reloaded);
    try testing.expect(force_res.was_running);
    _ = try client.expect("\"type\":\"status.updated\"");
    pfd[0].fd = runner_s1_v2.fd;
    try testing.expectEqual(@as(c_int, 1), c.poll(&pfd, 1, 2000));
    try testing.expectEqual(@as(isize, 0), c.read(runner_s1_v2.fd, &eof_buf, eof_buf.len));

    host.request_stop();
    thread.join();
    joined = true;
    try testing.expectEqual(@as(u8, 0), code);
}

test "host: vcs/status, vcs/diff, fs/exists, grammars/status serve idle without runner" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The socket path has a length limit, so the root is a short folder and not testing.tmpDir.
    const base = try @import("safe_root").create(arena, io, null);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch |err|
        std.log.warn("vcs test: remove {s}: {t}", .{ base, err });
    const listen_dir = try paths.join(arena, .native, &.{ base, "l" });
    const root_dir = try paths.join(arena, .native, &.{ base, "repo" });
    try std.Io.Dir.cwd().createDirPath(io, listen_dir);
    try std.Io.Dir.cwd().createDirPath(io, root_dir);

    const safe_root = @import("safe_root");
    const git_cmds = [_][]const []const u8{
        &.{ "-C", root_dir, "init", "-b", "main" },
        &.{ "-C", root_dir, "config", "user.email", "test@ymir.local" },
        &.{ "-C", root_dir, "config", "user.name", "Ymir Test" },
    };
    for (git_cmds) |args| {
        const res = try safe_root.run_git(arena, io, .{ .args = args, .home = base });
        try testing.expect(res.term.eql(.success));
    }
    const gi_path = try paths.join(arena, .native, &.{ root_dir, ".gitignore" });
    try write_test_file(io, gi_path, ".ymir/\n");
    const hello_path = try paths.join(arena, .native, &.{ root_dir, "hello.zig" });
    try write_test_file(io, hello_path, "const x = 1;\n");
    {
        const res = try safe_root.run_git(arena, io, .{
            .args = &.{ "-C", root_dir, "add", ".gitignore", "hello.zig" },
            .home = base,
        });
        try testing.expect(res.term.eql(.success));
        const res2 = try safe_root.run_git(arena, io, .{
            .args = &.{ "-C", root_dir, "commit", "-m", "init" },
            .home = base,
        });
        try testing.expect(res2.term.eql(.success));
    }
    try write_test_file(io, hello_path, "const x = 2;\n");

    const db_file = try session_module.db_path(arena, root_dir, "s_vcs");
    {
        var writer = try session_module.Writer.open(gpa, io, db_file, "s_vcs", 1_700_000_000_000);
        defer writer.close();
    }

    var stub: StubStarter = .{};
    var ready: Ready = .{};
    var system_clock: SystemClock = .init(io);
    var code: u8 = 99;
    const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
        .listen_dir = listen_dir,
        .projects = &.{.{ .id = "p_vcs", .root = root_dir }},
        .starter = stub.starter(),
        .clock = system_clock.clock(),
        .build = "test",
        .ready = Ready.on_ready,
        .ready_context = &ready,
        .pool_threads = 2,
    }, &code });
    defer {
        host.request_stop();
        thread.join();
    }
    try ready.wait(io);

    const socket_path = try paths.join(arena, .native, &.{ listen_dir, host.SOCKET_FILE });
    var client: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    defer host.fd_module.close(client.fd);
    var line: [16384]u8 = undefined;
    _ = try send_request(&client, &line, 1, "initialize", "{\"protocol_version\":1}");
    try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");

    const r_status = try send_request(&client, &line, 2, "vcs/status", "{\"session\":\"s_vcs\"}");
    const st = try codec.decode(protocol.VcsStatusResult, arena, try result_of(r_status), null);
    try testing.expectEqual(protocol.VcsKind.git, st.kind);
    try testing.expectEqualStrings("main", st.branch);

    const r_diff = try send_request(
        &client,
        &line,
        3,
        "vcs/diff",
        "{\"session\":\"s_vcs\",\"against\":\"HEAD\"}",
    );
    const diff = try codec.decode(protocol.VcsDiffResult, arena, try result_of(r_diff), null);
    try testing.expect(std.mem.find(u8, diff.diff, "const x = 2;") != null);
    try testing.expectEqual(@as(usize, 1), diff.files.len);
    try testing.expectEqualStrings("hello.zig", diff.files[0].path);

    const git_panel = "{\"session\":\"s_vcs\"}";
    const r_panel = try send_request(&client, &line, 30, "x-ymir/git/panel", git_panel);
    try testing.expect(std.mem.find(u8, r_panel, "hello.zig") != null);
    const git_stage = "{\"session\":\"s_vcs\",\"op\":\"stage\",\"target\":\"hello.zig\"}";
    const r_stage = try send_request(&client, &line, 31, "x-ymir/git/action", git_stage);
    _ = try result_of(r_stage);
    const staged = try safe_root.run_git(arena, io, .{
        .args = &.{ "-C", root_dir, "diff", "--cached", "--name-only" },
        .home = base,
    });
    try testing.expectEqualStrings("hello.zig\n", staged.stdout);

    const r_exists = try send_request(
        &client,
        &line,
        4,
        "x-ymir/fs/exists",
        "{\"session\":\"s_vcs\",\"paths\":[\"hello.zig\",\"nope.zig\"]}",
    );
    const exists = try codec.decode(protocol.XFsExistsResult, arena, try result_of(r_exists), null);
    try testing.expectEqual(@as(usize, 2), exists.paths.len);
    try testing.expect(exists.paths[0].exists);
    try testing.expect(!exists.paths[1].exists);

    const r_grammars = try send_request(
        &client,
        &line,
        5,
        "x-ymir/grammars/status",
        "{\"session\":\"s_vcs\"}",
    );
    const grammars_res = try codec.decode(
        protocol.XGrammarsStatusResult,
        arena,
        try result_of(r_grammars),
        null,
    );
    try testing.expect(grammars_res.files >= 1);

    try testing.expectEqual(@as(u32, 0), stub.starts.load(.acquire));
}

test "host: x-ymir/sessions/find gives an old session by id and by text, over 4096 folders" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var grant: GrantHost = undefined;
    try grant.start(arena);
    defer grant.stop();
    const sessions = try arena.print("{s}/.ymir/local/sessions", .{grant.root});
    for (0..4100) |i| {
        const dir = try arena.print("{s}/s_{x:0>16}", .{ sessions, i });
        try std.Io.Dir.cwd().createDirPath(io, dir);
    }
    const store = @import("../store/store.zig");
    var refusal: store.Refusal = .{};
    const file = try arena.printSentinel("{s}/s_{x:0>16}/session.db", .{ sessions, 7 }, 0);
    var db = try store.open(.session, file, .read_write, &refusal);
    defer db.close();
    try db.exec(
        \\INSERT INTO meta (k, id, parent, created) VALUES (0, 's_0000000000000007', '', 100);
        \\INSERT INTO event (seq, type, at, data) VALUES (1, 'turn.completed', 200, '{}');
        \\INSERT INTO item (id, seq, kind, data) VALUES
        \\ ('i1', 1, 'user_message', '{"data":{"text":"The Old plan, 100% done"}}');
    );
    var client: LineIn = .{ .fd = try unix_socket.connect(grant.socket_path) };
    defer host.fd_module.close(client.fd);
    var line: [1024]u8 = undefined;
    _ = try send_request(&client, &line, 1, "initialize", "{\"protocol_version\":1}");
    try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");

    const method = "x-ymir/sessions/find";
    const cases = [_]struct { method: []const u8, params: []const u8, rows: usize }{
        .{ .method = "project/sessions", .params = "", .rows = 1 },
        // The folder of s_0000000000000008 has no session: a deleted pin.
        .{
            .method = method,
            .params = ",\"ids\":[\"s_0000000000000008\",\"s_0000000000000007\",\"s_gone\"]",
            .rows = 1,
        },
        .{ .method = method, .params = ",\"query\":\"old PLAN\"", .rows = 1 },
        .{ .method = method, .params = ",\"query\":\"00000007\"", .rows = 1 },
        .{ .method = method, .params = ",\"query\":\"0% d\"", .rows = 1 },
        .{ .method = method, .params = ",\"query\":\"old_plan\"", .rows = 0 },
        .{ .method = method, .params = ",\"ids\":[\"s_gone\"]", .rows = 0 },
    };
    // Before the host opens project.db, then with its index.
    for (0..2) |round| {
        for (cases, 0..) |case, i| {
            const params = try arena.print(
                "{{\"project\":\"{s}\"{s}}}",
                .{ grant.project, case.params },
            );
            const id: u32 = @intCast(10 + round * 20 + i);
            const raw = try result_of(try send_request(&client, &line, id, case.method, params));
            const found = try codec.decode(protocol.ProjectSessionsResult, arena, raw, null);
            var rows: usize = 0;
            for (found.sessions) |row| {
                if (!std.mem.eql(u8, row.id, "s_0000000000000007")) continue;
                try testing.expectEqualStrings("The Old plan, 100% done", row.title);
                rows += 1;
            }
            try testing.expectEqual(case.rows, rows);
            if (round == 0) try testing.expectEqual(case.rows, found.sessions.len);
        }
        const create = try arena.print("{{\"project\":\"{s}\"}}", .{grant.project});
        const id: u32 = @intCast(100 + round);
        _ = try send_request(&client, &line, id, "session/create", create);
    }
    const both = try arena.print(
        "{{\"project\":\"{s}\",\"ids\":[\"s_a\"],\"query\":\"a\"}}",
        .{grant.project},
    );
    const refused = try send_request(&client, &line, 200, method, both);
    try testing.expect(std.mem.find(u8, refused, "\"invalid_params\"") != null);
}

test "host: the sessions of a project that is not open are read once, a new search ends the old" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const SESSIONS = 600;
    const PROJECT_FINDS = 6;
    const io = testing.io;
    const cwd = std.Io.Dir.cwd();
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var grant: GrantHost = undefined;
    try grant.start(arena);
    defer grant.stop();
    const sessions = try arena.print("{s}/.ymir/local/sessions", .{grant.root});
    const store = @import("../store/store.zig");
    var refusal: store.Refusal = .{};
    try cwd.createDirPath(io, try arena.print("{s}/s_{x:0>16}", .{ sessions, 0 }));
    const first = try arena.printSentinel("{s}/s_{x:0>16}/session.db", .{ sessions, 0 }, 0);
    {
        var db = try store.open(.session, first, .read_write, &refusal);
        defer db.close();
        try db.exec(
            \\INSERT INTO meta (k, id, parent, created) VALUES (0, 's_0000000000000000', '', 100);
            \\INSERT INTO event (seq, type, at, data) VALUES (1, 'turn.completed', 200, '{}');
            \\INSERT INTO item (id, seq, kind, data) VALUES
            \\ ('i1', 1, 'user_message', '{"data":{"text":"Plan"}}');
        );
    }
    // Every other session is a copy with its own id.
    const bytes = try cwd.readFileAlloc(io, first, arena, .limited(1 << 20));
    for (1..SESSIONS) |i| {
        try cwd.createDirPath(io, try arena.print("{s}/s_{x:0>16}", .{ sessions, i }));
        const file = try arena.printSentinel("{s}/s_{x:0>16}/session.db", .{ sessions, i }, 0);
        try cwd.writeFile(io, .{ .sub_path = file, .data = bytes });
        var db = try store.open(.session, file, .read_write, &refusal);
        defer db.close();
        try db.exec(try arena.printSentinel("UPDATE meta SET id = 's_{x:0>16}'", .{i}, 0));
    }
    // The writer of session 1 could not write its pid.
    const locked = try arena.print("{s}/s_{x:0>16}/session.db", .{ sessions, 1 });
    const lock_file = @import("../session/session.zig").lock;
    var lock: lock_file.WriterLock = try .acquire(testing.allocator, io, locked);
    defer lock.release();
    const blank = lock_file.holder_record(0);
    try testing.expectEqual(
        @as(isize, blank.len),
        c.pwrite(lock.handle, &blank, blank.len, 0),
    );

    var client: LineIn = .{ .fd = try unix_socket.connect(grant.socket_path) };
    defer host.fd_module.close(client.fd);
    var line: [1024]u8 = undefined;
    _ = try send_request(&client, &line, 1, "initialize", "{\"protocol_version\":1}");
    try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");

    // The user types: a request for each project, for each of three texts.
    const texts = [_][]const u8{ "p", "pl", "pla" };
    var id: u32 = 10;
    for (texts) |text| {
        const params = try arena.print(
            "{{\"project\":\"{s}\",\"query\":\"{s}\",\"limit\":1}}",
            .{ grant.project, text },
        );
        for (0..PROJECT_FINDS) |_| {
            try write_request(&client, &line, id, "x-ymir/sessions/find", params);
            id += 1;
        }
        try io.sleep(.fromMilliseconds(100), .awake);
    }
    var ended: u32 = 0;
    for (10..id) |_| {
        const reply = for (0..30) |_| {
            break client.expect("\"id\":") catch continue;
        } else return error.Slow;
        try testing.expect(std.mem.find(u8, reply, "overloaded") == null);
        if (std.mem.find(u8, reply, "\"conflict\"") != null)
            ended += 1
        else
            _ = try result_of(reply);
    }
    try testing.expect(ended > 0);
    try testing.expect(ended <= (texts.len - 1) * PROJECT_FINDS);

    // The list now has a row for each session: it does not read their databases again.
    {
        const last = try arena.printSentinel(
            "{s}/s_{x:0>16}/session.db",
            .{ sessions, SESSIONS - 1 },
            0,
        );
        var db = try store.open(.session, last, .read_write, &refusal);
        defer db.close();
        try db.exec("UPDATE item SET data = '{\"data\":{\"text\":\"Read again\"}}'");
    }
    const params = try arena.print(
        "{{\"project\":\"{s}\",\"ids\":[\"s_{x:0>16}\",\"s_{x:0>16}\"]}}",
        .{ grant.project, 1, SESSIONS - 1 },
    );
    const raw = try result_of(
        try send_request(&client, &line, id, "x-ymir/sessions/find", params),
    );
    const found = try codec.decode(protocol.ProjectSessionsResult, arena, raw, null);
    try testing.expectEqual(2, found.sessions.len);
    for (found.sessions) |row| {
        try testing.expectEqualStrings("Plan", row.title);
        const is_locked = std.mem.eql(u8, row.id, "s_0000000000000001");
        try testing.expectEqual(is_locked, row.held_outside);
    }
}

test "host held mail: after a restart the list and inbox/list give each owner its own mail" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    const store = @import("../store/store.zig");
    const db_module = @import("../subagent/db.zig");
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try @import("safe_root").create_host_root(arena, io);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch |err| {
        std.log.warn("cannot remove held mail test folder: {t}", .{err});
    };
    const root = try paths.real_path(arena, io, base);
    const listen_dir = try paths.join(arena, .native, &.{ root, "l" });
    const records_dir = try paths.join(arena, .native, &.{ listen_dir, "procs" });
    try std.Io.Dir.cwd().createDirPath(io, records_dir);
    const resolved = try project.resolve(arena, io, root, true);
    for ([_][]const u8{ "s_1", "s_2", "s_3" }) |session| {
        const s_db = try session_module.db_path(arena, root, session);
        var writer = try session_module.Writer.open(gpa, io, s_db, session, 1);
        writer.close();
    }
    const db_path = try paths.project_file(arena, .native, root, .project_db);
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(db_path).?);
    var refusal: store.Refusal = undefined;
    const db_z = try arena.dupeSentinel(u8, db_path, 0);
    var db = try store.open(.project, db_z, .read_write, &refusal);
    defer db.close();
    // The workflow of s_1 ended before the host stopped; s_2 has two messages, s_3 none.
    for ([_][2][]const u8{
        .{ "sup:s_1", "workflow report one" },
        .{ "sup:s_2", "second first" },
        .{ "sup:s_2", "second last" },
    }) |mail| _ = try db_module.mail_send(db, .{
        .event_kind = .notice,
        .sender = "yw_ended",
        .recipient = mail[0],
        .text = mail[1],
    }, 1_000);

    var clock: @import("../clock.zig").FakeClock = .{ .wall = 2_000 };
    var stub: StubStarter = .{};
    var ready: Ready = .{};
    var code: u8 = 99;
    const thread = try start_subagent_host(
        root,
        &resolved,
        listen_dir,
        records_dir,
        "/usr/bin/true",
        &clock,
        &stub,
        &ready,
        &code,
    );
    defer {
        host.request_stop();
        thread.join();
    }
    const socket_path = try paths.join(arena, .native, &.{ listen_dir, host.SOCKET_FILE });
    var client: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    defer host.fd_module.close(client.fd);
    var line: [512]u8 = undefined;
    const hello = "{\"protocol_version\":1}";
    _ = try result_of(try send_request(&client, &line, 1, "initialize", hello));
    try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");

    // No session is open: the list alone names the owners.
    const Row = struct { id: []const u8, held_mail: u32 = 0 };
    const List = struct { sessions: []const Row };
    const Inbox = struct {
        count: u32 = 0,
        items: []const struct { from: []const u8, text: []const u8 } = &.{},
    };
    const list_params = try arena.print("{{\"project\":\"{s}\"}}", .{resolved.id});
    const listed = try std.json.parseFromSliceLeaky(List, arena, try arena.dupe(
        u8,
        try result_of(try send_request(&client, &line, 2, "project/sessions", list_params)),
    ), .{ .ignore_unknown_fields = true });
    try testing.expectEqual(3, listed.sessions.len);
    for (listed.sessions) |row| {
        const expected: u32 = if (std.mem.eql(u8, row.id, "s_1"))
            1
        else if (std.mem.eql(u8, row.id, "s_2")) 2 else 0;
        try testing.expectEqual(expected, row.held_mail);
    }
    // A read shows the messages and takes none: the second read gives the same.
    for (0..2) |round| {
        const one = try std.json.parseFromSliceLeaky(Inbox, arena, try arena.dupe(
            u8,
            try result_of(try send_request(
                &client,
                &line,
                @intCast(3 + 2 * round),
                "inbox/list",
                "{\"session\":\"s_1\"}",
            )),
        ), .{ .ignore_unknown_fields = true });
        try testing.expectEqual(1, one.count);
        try testing.expectEqual(1, one.items.len);
        try testing.expectEqualStrings("workflow report one", one.items[0].text);
        const two = try std.json.parseFromSliceLeaky(Inbox, arena, try arena.dupe(
            u8,
            try result_of(try send_request(
                &client,
                &line,
                @intCast(4 + 2 * round),
                "inbox/list",
                "{\"session\":\"s_2\"}",
            )),
        ), .{ .ignore_unknown_fields = true });
        try testing.expectEqual(2, two.count);
        try testing.expectEqualStrings("second first", two.items[0].text);
        try testing.expectEqualStrings("second last", two.items[1].text);
    }
    try testing.expectEqual(1, try db_module.mail_unread(db, "sup:s_1"));
    try testing.expectEqual(2, try db_module.mail_unread(db, "sup:s_2"));
}

test "host held mail: a client that listed the project hears of mail in a session not open" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    const store = @import("../store/store.zig");
    const db_module = @import("../subagent/db.zig");
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try @import("safe_root").create_host_root(arena, io);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch |err| {
        std.log.warn("cannot remove held mail test folder: {t}", .{err});
    };
    const root = try paths.real_path(arena, io, base);
    const listen_dir = try paths.join(arena, .native, &.{ root, "l" });
    const records_dir = try paths.join(arena, .native, &.{ listen_dir, "procs" });
    try std.Io.Dir.cwd().createDirPath(io, records_dir);
    const resolved = try project.resolve(arena, io, root, true);
    for ([_][]const u8{ "s_1", "s_2" }) |session| {
        const s_db = try session_module.db_path(arena, root, session);
        var writer = try session_module.Writer.open(gpa, io, s_db, session, 1);
        writer.close();
    }
    const db_path = try paths.project_file(arena, .native, root, .project_db);
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(db_path).?);
    var refusal: store.Refusal = undefined;
    var db = try store.open(
        .project,
        try arena.dupeSentinel(u8, db_path, 0),
        .read_write,
        &refusal,
    );
    defer db.close();
    const mail: db_module.Mail = .{
        .event_kind = .notice,
        .sender = "yw_ended",
        .recipient = "sup:s_1",
        .text = "workflow report",
    };
    _ = try db_module.mail_send(db, mail, 1_000);

    var clock: @import("../clock.zig").FakeClock = .{ .wall = 2_000 };
    var stub: StubStarter = .{};
    var ready: Ready = .{};
    var code: u8 = 99;
    const thread = try start_subagent_host(
        root,
        &resolved,
        listen_dir,
        records_dir,
        "/usr/bin/true",
        &clock,
        &stub,
        &ready,
        &code,
    );
    defer {
        host.request_stop();
        thread.join();
    }
    const socket_path = try paths.join(arena, .native, &.{ listen_dir, host.SOCKET_FILE });
    // `app` has the list and no session open; `other` works in s_1 and never asked for the list.
    var app: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    defer host.fd_module.close(app.fd);
    var other: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    defer host.fd_module.close(other.fd);
    var line: [512]u8 = undefined;
    for ([_]*LineIn{ &app, &other }) |client| {
        const hello = "{\"protocol_version\":1}";
        _ = try result_of(try send_request(client, &line, 1, "initialize", hello));
        try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");
    }
    const list_params = try arena.print("{{\"project\":\"{s}\"}}", .{resolved.id});
    const page = try send_request(&app, &line, 2, "project/sessions", list_params);
    try testing.expectEqual(1, std.mem.count(u8, page, "\"held_mail\":1"));

    // s_2 has no runner. Its mail comes, and then another process takes it.
    var to_two = mail;
    to_two.recipient = "sup:s_2";
    _ = try db_module.mail_send(db, to_two, 3_000);
    try ring_host(db);
    try expect_held(&app, "s_2", 1);
    const taken = try db_module.mail_take_idle(db, gpa, "sup:s_2", 8);
    db_module.Mail.free_all(gpa, taken);
    try ring_host(db);
    try expect_held(&app, "s_2", 0);

    // `other` starts the runner of s_1. New mail that a runner does not call held is no mark; the
    // mail that the list named is gone when the runner takes it, though the runner says nothing.
    const turn = "{\"session\":\"s_1\",\"input\":{\"text\":\"go\"}}";
    try write_request(&other, &line, 2, "turn/start", turn);
    const runner_fd = try stub.wait_runner_fd(io);
    defer host.fd_module.close(runner_fd);
    _ = try db_module.mail_send(db, mail, 4_000);
    try ring_host(db);
    const both = try db_module.mail_take_idle(db, gpa, "sup:s_1", 8);
    defer db_module.Mail.free_all(gpa, both);
    try testing.expectEqual(2, both.len);
    try ring_host(db);
    try expect_held(&app, "s_1", 0);

    // The runner's own count reaches a client that has only the list, with no seq.
    var runner: LineIn = .{ .fd = runner_fd };
    try runner.send(host.EVENT_PREFIX ++ "{\"session\":\"s_1\",\"seq\":1," ++
        "\"type\":\"inbox.updated\",\"at\":\"2026-01-02T03:04:05.000Z\"," ++
        "\"data\":{\"count\":2,\"items\":[]}}}\n");
    try expect_held(&app, "s_1", 2);

    // `other` has no list and no subscription: it heard nothing.
    try write_request(&other, &line, 3, "project/sessions", "{\"project\":\"none\"}");
    for (0..LINES_MAX) |_| {
        const text = try other.next();
        try testing.expectEqual(null, std.mem.find(u8, text, "inbox.updated"));
        if (std.mem.find(u8, text, "\"id\":3,") != null) break;
    } else return error.NotFound;
}

/// The rows changed: the fixed clock of the test fires no slice, so the host needs a ring.
fn ring_host(db: @import("../store/store.zig").Db) !void {
    var ports_buffer: [4]u16 = undefined;
    const ports = try @import("../subagent/db.zig").bell_ports(
        db,
        @import("../subagent/requests.zig").SCHEDULER_BELL,
        &ports_buffer,
    );
    try testing.expectEqual(1, ports.len);
    var bell = try @import("../subagent/bell.zig").open(testing.io);
    defer bell.close(testing.io);
    bell.ring(testing.io, ports[0]);
}

/// The next inbox.updated of `client` names `session` and `count`, and has no seq.
fn expect_held(client: *LineIn, session: []const u8, count: u32) !void {
    const text = try client.expect("\"type\":\"inbox.updated\"");
    var buffer: [64]u8 = undefined;
    const owner = try std.mem.print(&buffer, "\"session\":\"{s}\"", .{session});
    try testing.expect(std.mem.find(u8, text, owner) != null);
    var data_buffer: [64]u8 = undefined;
    const data = try std.mem.print(&data_buffer, "\"data\":{{\"count\":{d}}}", .{count});
    try testing.expect(std.mem.find(u8, text, data) != null);
    try testing.expectEqual(null, std.mem.find(u8, text, "\"seq\""));
}
test "host: held_outside session answers subscribe, read, stats, and queue/list without spawning a runner" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    const safe_root = @import("safe_root");
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const base = try safe_root.create_host_root(gpa, io);
    defer gpa.free(base);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch |err|
        std.log.warn("held_outside read test cleanup: {t}", .{err});

    const root = try paths.join(arena, .native, &.{ base, "p" });
    const listen_dir = try paths.join(arena, .native, &.{ base, "l" });
    try std.Io.Dir.cwd().createDirPath(io, root);
    try std.Io.Dir.cwd().createDirPath(io, listen_dir);

    const db_path = try session_module.db_path(arena, root, "s_ext");
    {
        var writer = try session_module.Writer.open(gpa, io, db_path, "s_ext", 1_700_000_000_000);
        defer writer.close();
        try writer.db.exec("UPDATE meta SET title = 'Held Elsewhere' WHERE k = 0");
        try append_test_item(&writer, "s_ext", 1_700_000_001_000, 1, "m1", "Saved message");
        try writer.db.exec(
            "INSERT INTO queue (pos, mode, author, text, images, at) VALUES " ++
                "(1, 'steer', json_object('item', 'q_1', 'author', json_object('id', 'u', " ++
                "'name', 'User', 'via', 'local')), 'Follow up', '[]', 1700000002000)",
        );
    }

    // Hold an external writer flock on s_ext (simulating another process owning the session).
    var ext_lock = try session_module.lock.WriterLock.acquire(gpa, io, db_path);
    defer ext_lock.release();

    var stub: StubStarter = .{};
    var ready: Ready = .{};
    var system_clock: SystemClock = .init(io);
    var code: u8 = 99;
    const thread = try std.Thread.spawn(.{}, run_host, .{ host.Config{
        .listen_dir = listen_dir,
        .projects = &.{.{ .id = "p", .root = root }},
        .starter = .{ .context = &stub, .vtable = &.{ .start = StubStarter.start } },
        .clock = system_clock.clock(),
        .build = "test",
        .ready = Ready.on_ready,
        .ready_context = &ready,
        .pool_threads = 1,
    }, &code });
    defer {
        host.request_stop();
        thread.join();
    }
    try ready.wait(io);

    const socket_path = try paths.join(arena, .native, &.{ listen_dir, host.SOCKET_FILE });
    var client: LineIn = .{ .fd = try unix_socket.connect(socket_path) };
    defer host.fd_module.close(client.fd);
    var line: [4096]u8 = undefined;
    _ = try send_request(&client, &line, 1, "initialize", "{\"protocol_version\":1}");
    try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n");

    const sub_reply = try send_request(&client, &line, 2, "session/subscribe", "{\"session\":\"s_ext\"}");
    try testing.expect(std.mem.find(u8, sub_reply, "\"Held Elsewhere\"") != null);
    try testing.expectEqual(@as(u32, 0), stub.starts.load(.acquire));

    const read_raw = try result_of(try send_request(
        &client,
        &line,
        3,
        "session/read",
        "{\"session\":\"s_ext\"}",
    ));
    const read_res = try codec.decode(protocol.SessionReadResult, arena, read_raw, null);
    try testing.expect(read_res.session.held);
    try testing.expect(read_res.session.held_outside);
    try testing.expectEqual(protocol.SessionLockState.held_outside, read_res.session.lock.?);
    try testing.expectEqual(@as(u32, 0), stub.starts.load(.acquire));

    const stats_raw = try result_of(try send_request(
        &client,
        &line,
        4,
        "session/stats",
        "{\"session\":\"s_ext\"}",
    ));
    const stats_res = try codec.decode(protocol.SessionStats, arena, stats_raw, null);
    try testing.expectEqual(@as(i64, 0), stats_res.tokens);
    try testing.expectEqual(@as(u32, 0), stub.starts.load(.acquire));

    const queue_raw = try result_of(try send_request(
        &client,
        &line,
        5,
        "queue/list",
        "{\"session\":\"s_ext\"}",
    ));
    const queue_res = try codec.decode(protocol.QueueResult, arena, queue_raw, null);
    try testing.expectEqual(@as(usize, 1), queue_res.queue.len);
    try testing.expectEqualStrings("q_1", queue_res.queue[0].id);
    try testing.expectEqualStrings("Follow up", queue_res.queue[0].text);
    try testing.expectEqual(protocol.TurnMode.steer, queue_res.queue[0].mode);
    try testing.expectEqual(@as(u32, 0), stub.starts.load(.acquire));

    // Unknown sessions also answer not_found without spawning any runner.
    const missing_stats = try send_request(
        &client,
        &line,
        6,
        "session/stats",
        "{\"session\":\"s_missing\"}",
    );
    try testing.expect(std.mem.find(u8, missing_stats, "no such session") != null);
    const missing_queue = try send_request(
        &client,
        &line,
        7,
        "queue/list",
        "{\"session\":\"s_missing\"}",
    );
    try testing.expect(std.mem.find(u8, missing_queue, "no such session") != null);
    try testing.expectEqual(@as(u32, 0), stub.starts.load(.acquire));
}
