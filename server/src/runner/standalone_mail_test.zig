//! Tests for standalone inter-session mail wakeup (UDP Bell + project.db WAL),
//! local same-project peer discovery/resolution without `--host`, and ACP unsolicited mail turns.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const safe_root = @import("safe_root");
const Coordination = @import("coordination.zig");
const Runner = @import("runner.zig");
const acp = @import("acp_server.zig");
const Bell = @import("../subagent/bell.zig");
const subagent_db = @import("../subagent/db.zig");
const requests = @import("../subagent/requests.zig");
const store = @import("../store/store.zig");
const paths = @import("../platform/paths.zig");
const project_module = @import("../platform/project.zig");
const peer = @import("../policy/peer.zig");
const protocol = @import("../wire/protocol.zig");
const frame = @import("../wire/frame.zig");
const codec = @import("../wire/codec.zig");
const wire = @import("../backend/wire.zig");
const fake = @import("../providers/fake.zig");
const SystemClock = @import("../clock.zig").SystemClock;

fn read_line_timeout(
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    reader: *frame.LineReader,
    file: std.Io.File,
    timeout_secs: i64,
) ![]const u8 {
    const deadline: std.Io.Timeout = .{
        .deadline = .fromNow(io, .{ .raw = .fromSeconds(timeout_secs), .clock = .awake }),
    };
    while (true) {
        const next = reader.next();
        switch (next.status) {
            .line => return arena.dupe(u8, next.line),
            .too_long => continue,
            .more => {},
        }
        const buf = try reader.writable(gpa);
        var vectors = [_][]u8{buf};
        const op = try io.operateTimeout(.{
            .file_read_streaming = .{ .file = file, .data = &vectors },
        }, deadline);
        const n = try op.file_read_streaming;
        if (n == 0) return error.EndOfStream;
        reader.commit(n);
    }
}

fn read_until_contains(
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    reader: *frame.LineReader,
    file: std.Io.File,
    needle: []const u8,
    timeout_secs: i64,
) ![]const u8 {
    const start = std.Io.Timestamp.now(io, .awake);
    while (true) {
        const spent = start.untilNow(io, .awake).toSeconds();
        const left = timeout_secs - spent;
        if (left <= 0) return error.Timeout;
        const line = try read_line_timeout(io, gpa, arena, reader, file, left);
        if (std.mem.indexOf(u8, line, needle) != null) return line;
    }
}

const StandaloneRunner = struct {
    const io = testing.io;
    const gpa = testing.allocator;

    provider: fake.Server,
    serving: std.Io.Future(fake.Server.ServeError!void),
    child: std.process.Child,
    reader: frame.LineReader,

    fn start(
        self: *StandaloneRunner,
        binary: []const u8,
        root: []const u8,
        session_id: []const u8,
        env_cfg: safe_root.IsolatedEnv,
        replies: []const fake.Reply,
    ) !void {
        self.reader = try frame.LineReader.init(gpa, frame.MESSAGE_BYTES_MAX);
        errdefer self.reader.deinit(gpa);
        self.provider = try fake.Server.init(io, 0, replies);
        errdefer self.provider.deinit(io, gpa);
        self.serving = try io.concurrent(fake.Server.serve, .{ &self.provider, io, gpa });
        errdefer self.serving.cancel(io) catch |err| std.log.debug("fake provider: {t}", .{err});
        var url: [64]u8 = undefined;
        var extras: [8]safe_root.EnvPair = undefined;
        @memcpy(extras[0..env_cfg.extra_env.len], env_cfg.extra_env);
        extras[env_cfg.extra_env.len] = .{
            .name = "YMIR_PROVIDER_FAKE_URL",
            .value = self.provider.url(&url),
        };
        var cfg = env_cfg;
        cfg.extra_env = extras[0 .. env_cfg.extra_env.len + 1];

        self.child = try safe_root.spawn_isolated(gpa, io, cfg, .{
            .argv = &.{
                binary, "--run", "--root", root, "--session", session_id, "--backend", "ymir",
            },
            .cwd = .{ .path = root },
            .stdin = .pipe,
            .stdout = .pipe,
        });
    }

    fn close(self: *StandaloneRunner) !void {
        if (self.child.stdin) |f| {
            f.close(io);
            self.child.stdin = null;
        }
        try testing.expect((try self.child.wait(io)).eql(.success));
    }

    fn deinit(self: *StandaloneRunner) void {
        self.child.kill(io);
        self.serving.cancel(io) catch |err| std.log.debug("fake provider: {t}", .{err});
        self.provider.deinit(io, gpa);
        self.reader.deinit(gpa);
    }

    fn wait_for(self: *StandaloneRunner, arena: std.mem.Allocator, needle: []const u8) ![]const u8 {
        return read_until_contains(
            io,
            gpa,
            arena,
            &self.reader,
            self.child.stdout.?,
            needle,
            15,
        );
    }
};

fn bell_count(db: store.Db) !i64 {
    var stmt = try db.prepare("SELECT count(*) FROM bell");
    defer stmt.finalize();
    if (!try stmt.step()) return 0;
    return stmt.column_int(0);
}

test "standalone mail: local peer_sessions, peer_projects, peer_resolve and bell deregistration" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fixture = try safe_root.create(arena, io, null);
    const dir = std.Io.Dir.cwd();
    defer dir.deleteTree(io, fixture) catch |err| std.log.warn("mail fixture: {t}", .{err});
    const project_id_arr = try project_module.ensure_id(gpa, io, fixture);
    const project_id: []const u8 = &project_id_arr;
    const project_state = try paths.project_file(arena, .native, fixture, .state);
    try dir.createDirPath(io, project_state);

    const project_db_path = try paths.project_file(arena, .native, fixture, .project_db);
    const project_db_z = try arena.dupeSentinel(u8, project_db_path, 0);
    const planner_db_path = try arena.print("{s}/planner.db", .{fixture});
    const planner_db_z = try arena.dupeSentinel(u8, planner_db_path, 0);

    var clock = SystemClock.init(io);
    var c1: Coordination = undefined;
    try c1.open(gpa, io, clock.clock(), .{
        .project_db = project_db_z,
        .planner_db = planner_db_z,
        .root = fixture,
        .caller = .{ .id = "sup:s_peer1", .session = "s_peer1", .cwd = fixture },
        .register_bell = true,
    });
    var c1_open = true;
    defer if (c1_open) c1.deinit();

    var c2: Coordination = undefined;
    try c2.open(gpa, io, clock.clock(), .{
        .project_db = project_db_z,
        .planner_db = planner_db_z,
        .root = fixture,
        .caller = .{ .id = "sup:s_peer2", .session = "s_peer2", .cwd = fixture },
        .register_bell = true,
    });
    var c2_open = true;
    defer if (c2_open) c2.deinit();

    // Verify ZERO host scheduler bell exists while both standalone bells are registered.
    var ports_buf: [8]u16 = undefined;
    try testing.expectEqual(
        @as(usize, 0),
        (try subagent_db.bell_ports(c2.db, requests.SCHEDULER_BELL, &ports_buf)).len,
    );
    try testing.expectEqual(
        @as(usize, 1),
        (try subagent_db.bell_ports(c2.db, "sup:s_peer1", &ports_buf)).len,
    );
    try testing.expectEqual(
        @as(usize, 1),
        (try subagent_db.bell_ports(c2.db, "sup:s_peer2", &ports_buf)).len,
    );

    // Seed an idle user session, a locked user session, and a subagent run in project.db.
    try c1.db.exec(
        "INSERT INTO session (id, kind, title, created, last_active) " ++
            "VALUES ('s_idle1', 'user', 'Idle peer', 100, 200)",
    );
    try c1.db.exec(
        "INSERT INTO session (id, kind, title, created, last_active) " ++
            "VALUES ('s_lock1', 'user', 'Secret title', 100, 300)",
    );
    const lock_dir = try std.fs.path.join(
        arena,
        &.{ fixture, ".ymir", "local", "sessions", "s_lock1" },
    );
    try dir.createDirPath(io, lock_dir);
    try dir.writeFile(io, .{
        .sub_path = try std.fs.path.join(arena, &.{ lock_dir, "settings.json" }),
        .data = "{\"cross_read\":\"locked\"}",
    });
    try subagent_db.run_put(c1.db, gpa, &.{
        .id = "yw_r1",
        .parent = "sup:s_peer1",
        .state = .running,
    }, "s_peer1", null);

    const resolver = c2.coordinator.peer_resolver.?;

    // 1. peer_sessions discovers all user sessions in this project without SCHEDULER_BELL.
    const sess_res = try resolver.sessions(arena, "");
    try testing.expectEqual(peer.ResolveStatus.ok, sess_res.status);
    try testing.expectEqual(@as(usize, 4), sess_res.rows.len);

    var saw_peer1 = false;
    var saw_peer2 = false;
    var saw_idle = false;
    var saw_locked = false;
    for (sess_res.rows) |row| {
        try testing.expectEqualStrings(project_id, row.project);
        if (std.mem.eql(u8, row.id, "s_peer1")) {
            saw_peer1 = true;
            try testing.expect(!row.locked);
            try testing.expectEqual(@as(?protocol.SessionStatus, .running), row.status);
        } else if (std.mem.eql(u8, row.id, "s_peer2")) {
            saw_peer2 = true;
            try testing.expect(!row.locked);
            try testing.expectEqual(@as(?protocol.SessionStatus, .running), row.status);
        } else if (std.mem.eql(u8, row.id, "s_idle1")) {
            saw_idle = true;
            try testing.expect(!row.locked);
            try testing.expectEqual(@as(?protocol.SessionStatus, .idle), row.status);
            try testing.expectEqualStrings("Idle peer", row.title.?);
            try testing.expectEqual(@as(?i64, 200), row.updated);
        } else if (std.mem.eql(u8, row.id, "s_lock1")) {
            saw_locked = true;
            try testing.expect(row.locked);
            try testing.expectEqual(@as(?[]const u8, null), row.title);
            try testing.expectEqual(@as(?protocol.SessionStatus, null), row.status);
            try testing.expectEqual(@as(?i64, null), row.updated);
        }
    }
    try testing.expect(saw_peer1 and saw_peer2 and saw_idle and saw_locked);

    // Project hints match project id or root path, and refuse unregistered projects.
    const by_id = try resolver.sessions(arena, project_id);
    try testing.expectEqual(peer.ResolveStatus.ok, by_id.status);
    try testing.expectEqual(@as(usize, 4), by_id.rows.len);
    const by_root = try resolver.sessions(arena, fixture);
    try testing.expectEqual(peer.ResolveStatus.ok, by_root.status);
    const unknown_proj = try resolver.sessions(arena, "/nonexistent/other/project");
    try testing.expectEqual(peer.ResolveStatus.unregistered_project, unknown_proj.status);

    // 2. peer_projects returns this single local project with its session count.
    const projs = try resolver.projects(arena);
    try testing.expectEqual(@as(usize, 1), projs.len);
    try testing.expectEqualStrings(project_id, projs[0].id);
    try testing.expectEqual(@as(i64, 4), projs[0].sessions);
    try testing.expect(!projs[0].locked);

    // 3. peer_resolve resolves s_..., sup:s_..., and run ids locally without host.
    const r_bare = try resolver.resolve(arena, "s_peer1", "");
    try testing.expectEqual(peer.ResolveStatus.ok, r_bare.status);
    try testing.expectEqualStrings("s_peer1", r_bare.session);
    try testing.expectEqualStrings(project_id, r_bare.project);

    const r_sup = try resolver.resolve(arena, "sup:s_peer1", "");
    try testing.expectEqual(peer.ResolveStatus.ok, r_sup.status);
    try testing.expectEqualStrings("s_peer1", r_sup.session);

    const r_run = try resolver.resolve(arena, "yw_r1", "");
    try testing.expectEqual(peer.ResolveStatus.ok, r_run.status);
    try testing.expectEqualStrings("s_peer1", r_run.session);

    const r_idle = try resolver.resolve(arena, "s_idle1", project_id);
    try testing.expectEqual(peer.ResolveStatus.ok, r_idle.status);
    try testing.expectEqualStrings("s_idle1", r_idle.session);

    const r_miss = try resolver.resolve(arena, "s_missing", "");
    try testing.expectEqual(peer.ResolveStatus.not_found, r_miss.status);

    // 4. Clean bell deregistration on Coordination.deinit().
    c1.deinit();
    c1_open = false;
    try testing.expectEqual(
        @as(usize, 0),
        (try subagent_db.bell_ports(c2.db, "sup:s_peer1", &ports_buf)).len,
    );
    try testing.expectEqual(
        @as(usize, 1),
        (try subagent_db.bell_ports(c2.db, "sup:s_peer2", &ports_buf)).len,
    );
    c2.deinit();
    c2_open = false;

    var refusal: store.Refusal = .{};
    var check_db = try store.open(.project, project_db_z, .read_only, &refusal);
    defer check_db.close();
    try testing.expectEqual(@as(i64, 0), try bell_count(check_db));
}

test "standalone mail: two standalone runners exchange call and reply via UDP bell without host" {
    // skip: requires POSIX subprocess stdio.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const exe = @import("test_options").runner_exe;
    // skip: missing test_options.runner_exe build artifact.
    if (exe.len == 0) return error.SkipZigTest;

    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fixture = try safe_root.create(arena, io, null);
    const dir = std.Io.Dir.cwd();
    defer dir.deleteTree(io, fixture) catch |err| std.log.warn("mail fixture: {t}", .{err});
    const home = try arena.print("{s}/home", .{fixture});
    const state = try arena.print("{s}/state", .{fixture});
    const temp = try arena.print("{s}/tmp", .{fixture});
    for ([_][]const u8{ home, state, temp }) |p| try dir.createDir(io, p, .default_dir);
    try safe_root.init_git(gpa, io, fixture, fixture);
    const binary = try dir.realPathFileAlloc(io, exe, arena);

    const env_cfg: safe_root.IsolatedEnv = .{
        .root = fixture,
        .home = home,
        .tmp = temp,
        .state_dir = state,
        .project = fixture,
        .extra_env = &.{
            .{ .name = "YMIR_MODEL", .value = "fake/m" },
        },
    };
    // Session 1 (s_alpha):
    //   Turn 1: initial turn releases startup mail_hold so s_alpha sits idle.
    //   Turn 2: woken via UDP bell by s_beta's call ("ping-from-beta").
    //   Turn 3: while s_beta is guaranteed idle, replies to the call via msg{reply=cid}.
    const alpha_script =
        \\local m = query{from="mail", where={sender="sup:s_beta", call=true}}
        \\assert(#m.rows >= 1, "expected call row from sup:s_beta")
        \\local cid = m.rows[1].id
        \\local r = msg{to="sup:s_beta", reply=cid, text="pong-from-alpha"}
        \\text("replied:" .. cid)
    ;
    const alpha_replies = [_]fake.Reply{
        .{ .script = .{ .text = "alpha-ready" } },
        .{ .script = .{ .text = "alpha-saw-call" } },
        .{ .script = .{ .tool = alpha_script, .tool_name = "codemode", .tool_arg = "code" } },
        .{ .script = .{ .text = "alpha-replied" } },
    };

    // Session 2 (s_beta):
    //   Turn 1: discovers s_alpha locally via query{from="sessions"} and sends a call.
    //   Turn 2: while idle, wakes via UDP bell on s_alpha's reply ("pong-from-alpha").
    const beta_script =
        \\local s = query{from="sessions"}
        \\local found = false
        \\for _, row in ipairs(s.rows) do
        \\  if row.id == "s_alpha" then found = true end
        \\end
        \\assert(found, "s_alpha not discovered in local sessions")
        \\local r = msg{to="sup:s_alpha", text="ping-from-beta", call=true}
        \\text("called")
    ;
    const beta_replies = [_]fake.Reply{
        .{ .script = .{ .tool = beta_script, .tool_name = "codemode", .tool_arg = "code" } },
        .{ .script = .{ .text = "beta-sent" } },
        .{ .script = .{ .text = "beta-got-reply" } },
    };

    var alpha: StandaloneRunner = undefined;
    try alpha.start(binary, fixture, "s_alpha", env_cfg, &alpha_replies);
    defer alpha.deinit();

    var beta: StandaloneRunner = undefined;
    try beta.start(binary, fixture, "s_beta", env_cfg, &beta_replies);
    defer beta.deinit();

    _ = try alpha.wait_for(arena, "\"method\":\"runner/ready\"");
    _ = try beta.wait_for(arena, "\"method\":\"runner/ready\"");

    // Activate Session 1 with an initial user turn so it releases startup mail_hold and goes idle.
    try alpha.child.stdin.?.writeStreamingAll(
        io,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":" ++
            "{\"session\":\"s_alpha\",\"input\":{\"text\":\"init\"}}}\n",
    );
    _ = try alpha.wait_for(arena, "\"type\":\"turn.completed\"");

    // Verify ZERO host scheduler bell, and both standalone bells are registered in project.db.
    const project_db_path = try paths.project_file(arena, .native, fixture, .project_db);
    const project_db_z = try arena.dupeSentinel(u8, project_db_path, 0);
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, project_db_z, .read_only, &refusal);
    defer db.close();

    var ports_buf: [8]u16 = undefined;
    try testing.expectEqual(
        @as(usize, 0),
        (try subagent_db.bell_ports(db, requests.SCHEDULER_BELL, &ports_buf)).len,
    );
    try testing.expectEqual(
        @as(usize, 1),
        (try subagent_db.bell_ports(db, "sup:s_alpha", &ports_buf)).len,
    );
    try testing.expectEqual(
        @as(usize, 1),
        (try subagent_db.bell_ports(db, "sup:s_beta", &ports_buf)).len,
    );

    // Direction 1: idle s_alpha wakes via UDP bell when s_beta sends msg{call=true}.
    try io.sleep(.fromMilliseconds(150), .awake);
    const call_started = std.Io.Timestamp.now(io, .awake);
    try beta.child.stdin.?.writeStreamingAll(
        io,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":" ++
            "{\"session\":\"s_beta\",\"input\":{\"text\":\"ping alpha\"}}}\n",
    );
    _ = try alpha.wait_for(arena, "\"type\":\"turn.started\"");
    const alpha_wake_ms = call_started.untilNow(io, .awake).toMilliseconds();
    try testing.expect(alpha_wake_ms < Runner.ORACLE_CHECK_MS);
    _ = try alpha.wait_for(arena, "\"type\":\"turn.completed\"");
    _ = try beta.wait_for(arena, "\"type\":\"turn.completed\"");
    try testing.expect(
        std.mem.indexOf(u8, alpha.provider.bodies.items[1], "ping-from-beta") != null,
    );

    // Direction 2: idle s_beta (inside ORACLE_CHECK_MS throttle) wakes via UDP bell when
    // s_alpha replies via msg{to="sup:s_beta", reply=cid}.
    try io.sleep(.fromMilliseconds(150), .awake);
    const reply_started = std.Io.Timestamp.now(io, .awake);
    try alpha.child.stdin.?.writeStreamingAll(
        io,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/start\",\"params\":" ++
            "{\"session\":\"s_alpha\",\"input\":{\"text\":\"reply to beta\"}}}\n",
    );
    _ = try alpha.wait_for(arena, "\"type\":\"turn.completed\"");
    try testing.expectEqual(@as(usize, 4), alpha.provider.bodies.items.len);
    {
        const Msg = struct { role: []const u8, content: []const u8 };
        const Req = struct { messages: []const Msg };
        const req = try codec.decode(Req, arena, alpha.provider.bodies.items[3], null);
        const tool_msg = req.messages[req.messages.len - 1];
        try testing.expect(std.mem.indexOf(u8, tool_msg.content, "replied:") != null);
    }
    _ = try beta.wait_for(arena, "\"type\":\"turn.started\"");
    const beta_wake_ms = reply_started.untilNow(io, .awake).toMilliseconds();
    try testing.expect(beta_wake_ms < Runner.ORACLE_CHECK_MS);
    _ = try beta.wait_for(arena, "\"type\":\"turn.completed\"");

    // Verify Session 2's mail-triggered turn received Session 1's reply text.
    try testing.expectEqual(@as(usize, 3), beta.provider.bodies.items.len);
    try testing.expect(
        std.mem.indexOf(u8, beta.provider.bodies.items[2], "pong-from-alpha") != null,
    );
    // Close both runners and verify clean bell deregistration in project.db.
    try alpha.close();
    try beta.close();
    try testing.expectEqual(@as(i64, 0), try bell_count(db));
}
test "standalone mail: bell wakes immediately and lost-bell fallback delivers on poll" {
    // skip: requires POSIX subprocess stdio.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const exe = @import("test_options").runner_exe;
    // skip: missing test_options.runner_exe build artifact.
    if (exe.len == 0) return error.SkipZigTest;

    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fixture = try safe_root.create(arena, io, null);
    const dir = std.Io.Dir.cwd();
    defer dir.deleteTree(io, fixture) catch |err| std.log.warn("mail fixture: {t}", .{err});
    const home = try arena.print("{s}/home", .{fixture});
    const state = try arena.print("{s}/state", .{fixture});
    const temp = try arena.print("{s}/tmp", .{fixture});
    for ([_][]const u8{ home, state, temp }) |p| try dir.createDir(io, p, .default_dir);
    try safe_root.init_git(gpa, io, fixture, fixture);
    const binary = try dir.realPathFileAlloc(io, exe, arena);

    const env_cfg: safe_root.IsolatedEnv = .{
        .root = fixture,
        .home = home,
        .tmp = temp,
        .state_dir = state,
        .project = fixture,
        .extra_env = &.{
            .{ .name = "YMIR_MODEL", .value = "fake/m" },
        },
    };
    const replies = [_]fake.Reply{
        .{ .script = .{ .text = "init-ack" } },
        .{ .script = .{ .text = "fast-ack" } },
        .{ .script = .{ .text = "poll-ack" } },
    };

    var runner: StandaloneRunner = undefined;
    try runner.start(binary, fixture, "s_wake", env_cfg, &replies);
    defer runner.deinit();
    _ = try runner.wait_for(arena, "\"method\":\"runner/ready\"");

    // Run one initial turn so startup mail_hold is released and runner settles into idle.
    try runner.child.stdin.?.writeStreamingAll(
        io,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":" ++
            "{\"session\":\"s_wake\",\"input\":{\"text\":\"init\"}}}\n",
    );
    _ = try runner.wait_for(arena, "\"type\":\"turn.completed\"");

    const project_db_path = try paths.project_file(arena, .native, fixture, .project_db);
    const project_db_z = try arena.dupeSentinel(u8, project_db_path, 0);
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, project_db_z, .read_write, &refusal);
    defer db.close();

    var ports_buf: [8]u16 = undefined;
    const ports = try subagent_db.bell_ports(db, "sup:s_wake", &ports_buf);
    try testing.expectEqual(@as(usize, 1), ports.len);

    // Wait briefly so mail_watch() sets mail_checked_ms inside the ORACLE_CHECK_MS throttle.
    try io.sleep(.fromMilliseconds(150), .awake);

    // 1. Fast wakeup: insert mail row AND ring UDP bell -> wakes well below ORACLE_CHECK_MS.
    var sender_bell = try Bell.open(io);
    defer sender_bell.close(io);
    const t_ring = std.Io.Timestamp.now(io, .awake);
    _ = try subagent_db.mail_send(db, .{
        .event_kind = .message,
        .sender = "sup:s_other",
        .recipient = "sup:s_wake",
        .text = "urgent-udp-ping",
    }, 1000);
    sender_bell.ring(io, ports[0]);

    _ = try runner.wait_for(arena, "\"type\":\"turn.started\"");
    const wake_ms = t_ring.untilNow(io, .awake).toMilliseconds();
    try testing.expect(wake_ms < 500);
    _ = try runner.wait_for(arena, "\"type\":\"turn.completed\"");
    try testing.expect(
        std.mem.indexOf(u8, runner.provider.bodies.items[1], "urgent-udp-ping") != null,
    );

    // 2. Lost-bell fallback: insert mail row WITHOUT ringing UDP -> delivers on poll.
    _ = try subagent_db.mail_send(db, .{
        .event_kind = .message,
        .sender = "sup:s_other",
        .recipient = "sup:s_wake",
        .text = "lost-bell-fallback-msg",
    }, 2000);
    _ = try runner.wait_for(arena, "\"type\":\"turn.started\"");
    _ = try runner.wait_for(arena, "\"type\":\"turn.completed\"");
    try testing.expectEqual(@as(usize, 3), runner.provider.bodies.items.len);
    try testing.expect(
        std.mem.indexOf(u8, runner.provider.bodies.items[2], "lost-bell-fallback-msg") != null,
    );

    try runner.close();
    try testing.expectEqual(@as(i64, 0), try bell_count(db));
}

test "standalone mail: acp_server handles unsolicited mail turn cleanly while idle" {
    const gpa = testing.allocator;
    var tr = acp.AcpTranslator.init(gpa, "dev");
    defer tr.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Unsolicited mail turn emits item.started, item.delta, turn.completed with no active prompt.
    const started = try tr.handle_runner_line(
        arena,
        "s_acp_mail",
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"seq\":1," ++
            "\"session\":\"s_acp_mail\",\"turn\":\"t_mail\",\"type\":\"item.started\"," ++
            "\"at\":\"T\",\"data\":{\"id\":\"i_m1\",\"kind\":\"agent_message\"," ++
            "\"data\":{\"text\":\"\"}}}}",
    );
    try testing.expect(!started.prompt_done);
    const delta = try tr.handle_runner_line(
        arena,
        "s_acp_mail",
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"seq\":2," ++
            "\"session\":\"s_acp_mail\",\"turn\":\"t_mail\",\"type\":\"item.delta\"," ++
            "\"at\":\"T\",\"data\":{\"item\":\"i_m1\",\"field\":\"text\"," ++
            "\"text\":\"Mail reply\"}}}",
    );
    try testing.expect(!delta.prompt_done);
    try testing.expectEqual(@as(usize, 1), delta.acp_lines.len);
    const upd_parsed = try std.json.parseFromSlice(std.json.Value, arena, delta.acp_lines[0], .{});
    try testing.expectEqualStrings("session/update", wire.json_str(upd_parsed.value, "method"));

    const completed = try tr.handle_runner_line(
        arena,
        "s_acp_mail",
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"seq\":3," ++
            "\"session\":\"s_acp_mail\",\"turn\":\"t_mail\",\"type\":\"turn.completed\"," ++
            "\"at\":\"T\",\"data\":{\"status\":\"completed\",\"usage\":{\"input\":1," ++
            "\"output\":1,\"cache_read\":0,\"cache_write\":0,\"cost\":0}}}}",
    );
    try testing.expect(!completed.prompt_done);
    try testing.expectEqual(@as(usize, 0), completed.acp_lines.len);
    // Per-turn state must be cleared when an unsolicited mail turn completes.
    try testing.expectEqual(@as(usize, 0), tr.items.count());

    // Subsequent normal session/prompt still completes cleanly with its own response id.
    try tr.begin_prompt("99", "s_acp_mail", 10);
    const next_done = try tr.handle_runner_line(
        arena,
        "s_acp_mail",
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"seq\":4," ++
            "\"session\":\"s_acp_mail\",\"turn\":\"t_user\",\"type\":\"turn.completed\"," ++
            "\"at\":\"T\",\"data\":{\"status\":\"completed\",\"usage\":{\"input\":1," ++
            "\"output\":1,\"cache_read\":0,\"cache_write\":0,\"cost\":0}}}}",
    );
    try testing.expect(next_done.prompt_done);
    try testing.expectEqual(@as(usize, 1), next_done.acp_lines.len);
    const rep = try std.json.parseFromSlice(std.json.Value, arena, next_done.acp_lines[0], .{});
    try testing.expectEqual(@as(i64, 99), wire.json_i64(rep.value, "id"));
}

test "standalone mail: acp_server e2e drains idle unsolicited mail turn without stalling" {
    // skip: requires POSIX subprocess stdio.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const exe = @import("test_options").runner_exe;
    // skip: missing test_options.runner_exe build artifact.
    if (exe.len == 0) return error.SkipZigTest;

    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fixture = try safe_root.create(arena, io, null);
    const dir = std.Io.Dir.cwd();
    defer dir.deleteTree(io, fixture) catch |err| std.log.warn("mail fixture: {t}", .{err});
    const home = try arena.print("{s}/home", .{fixture});
    const state = try arena.print("{s}/state", .{fixture});
    const temp = try arena.print("{s}/tmp", .{fixture});
    for ([_][]const u8{ home, state, temp }) |p| try dir.createDir(io, p, .default_dir);
    try safe_root.init_git(gpa, io, fixture, fixture);
    const binary = try dir.realPathFileAlloc(io, exe, arena);

    const replies = [_]fake.Reply{
        .{ .script = .{ .text = "acp-init-ok" } },
        .{ .script = .{ .text = "acp-mail-handled" } },
        .{ .script = .{ .text = "acp-next-prompt-ok" } },
    };
    var provider = try fake.Server.init(io, 0, &replies);
    defer provider.deinit(io, gpa);
    var serving = try io.concurrent(fake.Server.serve, .{ &provider, io, gpa });
    defer serving.cancel(io) catch |err| std.log.debug("fake provider: {t}", .{err});
    var url: [64]u8 = undefined;
    const env_cfg: safe_root.IsolatedEnv = .{
        .root = fixture,
        .home = home,
        .tmp = temp,
        .state_dir = state,
        .project = fixture,
        .extra_env = &.{
            .{ .name = "YMIR_MODEL", .value = "fake/m" },
            .{ .name = "YMIR_PROVIDER_FAKE_URL", .value = provider.url(&url) },
        },
    };

    var child = try safe_root.spawn_isolated(gpa, io, env_cfg, .{
        .argv = &.{ binary, "acp", "--state", state, "--backend", "ymir" },
        .cwd = .{ .path = fixture },
        .stdin = .pipe,
        .stdout = .pipe,
    });
    defer child.kill(io);

    var reader = try frame.LineReader.init(gpa, frame.MESSAGE_BYTES_MAX);
    defer reader.deinit(gpa);
    const stdin_f = child.stdin.?;
    const stdout_f = child.stdout.?;

    // 1. initialize + session/new + initial prompt to release mail_hold.
    try stdin_f.writeStreamingAll(
        io,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\"," ++
            "\"params\":{\"protocolVersion\":1}}\n",
    );
    _ = try read_until_contains(io, gpa, arena, &reader, stdout_f, "\"id\":1", 15);

    const new_req = try arena.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/new\"," ++
            "\"params\":{{\"cwd\":\"{s}\"}}}}\n",
        .{fixture},
    );
    try stdin_f.writeStreamingAll(io, new_req);
    const new_resp_line = try read_until_contains(
        io,
        gpa,
        arena,
        &reader,
        stdout_f,
        "\"id\":2",
        15,
    );
    const new_parsed = try std.json.parseFromSlice(std.json.Value, arena, new_resp_line, .{});
    const sid = wire.json_str(wire.json_field(new_parsed.value, "result"), "sessionId");
    try testing.expect(sid.len > 0);

    const prompt1 = try arena.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/prompt\"," ++
            "\"params\":{{\"sessionId\":\"{s}\"," ++
            "\"prompt\":[{{\"type\":\"text\",\"text\":\"hello\"}}]}}}}\n",
        .{sid},
    );
    try stdin_f.writeStreamingAll(io, prompt1);
    _ = try read_until_contains(io, gpa, arena, &reader, stdout_f, "\"id\":3", 15);

    // 2. While ACP is completely idle, deliver peer mail + ring UDP bell directly.
    const project_db_path = try paths.project_file(arena, .native, fixture, .project_db);
    const project_db_z = try arena.dupeSentinel(u8, project_db_path, 0);
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, project_db_z, .read_write, &refusal);
    defer db.close();

    const recipient = try arena.print("sup:{s}", .{sid});
    var ports_buf: [8]u16 = undefined;
    const ports = try subagent_db.bell_ports(db, recipient, &ports_buf);
    try testing.expectEqual(@as(usize, 1), ports.len);

    var sender_bell = try Bell.open(io);
    defer sender_bell.close(io);
    _ = try subagent_db.mail_send(db, .{
        .event_kind = .message,
        .sender = "sup:s_peer",
        .recipient = recipient,
        .text = "unsolicited-acp-peer-mail",
    }, 5000);
    sender_bell.ring(io, ports[0]);

    // Idle ACP server must forward the unsolicited session/update without needing client stdin.
    _ = try read_until_contains(io, gpa, arena, &reader, stdout_f, "acp-mail-handled", 15);

    // 3. Subsequent normal session/prompt completes cleanly with its own response id.
    const prompt2 = try arena.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"session/prompt\"," ++
            "\"params\":{{\"sessionId\":\"{s}\"," ++
            "\"prompt\":[{{\"type\":\"text\",\"text\":\"after mail\"}}]}}}}\n",
        .{sid},
    );
    try stdin_f.writeStreamingAll(io, prompt2);
    _ = try read_until_contains(io, gpa, arena, &reader, stdout_f, "acp-next-prompt-ok", 15);
    _ = try read_until_contains(io, gpa, arena, &reader, stdout_f, "\"id\":4", 15);

    stdin_f.close(io);
    child.stdin = null;
    try testing.expect((try child.wait(io)).eql(.success));
}
