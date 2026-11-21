//! `ymir-server --run --root R --session S [--backend B] [--cwd C] [--state DIR]`: the
//! session runner process. Its stdin and stdout are one end of the host's socket pair (the
//! lifeline): the host's lines come in on stdin, the runner's lines go out on stdout. The end
//! of stdin ends the runner: a running turn ends interrupted and the writer lock is released.
//! The runner also ends (exit 1) when its host (`lifeline.OWNER_ENV`) or a test harness
//! (`lifeline.HARNESS_ENV`) is gone.
//!
//! stdin is read on the event loop, never by a blocking read on the loop thread: on macOS
//! and Linux the loop watches fd 0; on Windows a reader thread blocks on the handle and posts
//! each chunk to the loop.

const std = @import("std");
const builtin = @import("builtin");
const runner_module = @import("runner.zig");
const Runner = runner_module.Runner;
const agent_module = @import("agent.zig");
const FakeAgent = agent_module.FakeAgent;
const native_module = @import("../agent/agent.zig");
const prompt = @import("../agent/prompt.zig");
const descriptor_module = @import("../providers/descriptor.zig");
const sqlite = @import("../store/sqlite.zig");
const policy_section = @import("../policy/section.zig");
const session = @import("../session/session.zig");
const paths = @import("../platform/paths.zig");
const files = @import("../settings/files.zig");
const frame = @import("../wire/frame.zig");
const event = @import("../wire/event.zig");
const errors = @import("../wire/errors.zig");
const loop_module = @import("../loop/loop.zig");
const SystemClock = @import("../clock.zig").SystemClock;
const policy_gate = @import("../policy/gate.zig");
const settings_layers = @import("../settings/layers.zig");
const lifeline = @import("../platform/lifeline.zig");

pub const USAGE = "usage: ymir-server --run --root DIR --session ID [--backend fake] [--cwd DIR] [--state DIR]\n";
const IS_WINDOWS = builtin.os.tag == .windows;
const STDIN_TOKEN: loop_module.Token = 1;
const AGENT_TOKEN: loop_module.Token = 2;
/// While the turn waits for the agent's thread, the loop also looks again after this long, so
/// a lost wake costs at most this delay.
const AGENT_POLL_NS: u64 = 100 * std.time.ns_per_ms;
const EVENTS_MAX = 16;
const READ_BYTES = 64 << 10;
/// Bytes the Windows reader thread may hold before the loop takes them.
const PENDING_BYTES_MAX = 2 * frame.MESSAGE_BYTES_MAX;
/// "ymir": the native agent (the default when the host passes no backend); "fake": the
/// agent with no model.
const BACKENDS = [_][]const u8{ "ymir", "fake" };
/// The instruction files of the system tail, looked for in the launch folder.
const INSTRUCTION_FILES = [_][]const u8{ "AGENTS.md", "CLAUDE.md" };

const Args = struct {
    root: ?[]const u8 = null,
    session: ?[]const u8 = null,
    backend: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    state: ?[]const u8 = null,
};

fn parse_args(args: []const []const u8) ?Args {
    var parsed: Args = .{};
    var index: usize = 0;
    while (index < args.len) : (index += 2) {
        if (index + 1 >= args.len) return null;
        const value = args[index + 1];
        const name = args[index];
        if (std.mem.eql(u8, name, "--root")) {
            parsed.root = value;
        } else if (std.mem.eql(u8, name, "--session")) {
            parsed.session = value;
        } else if (std.mem.eql(u8, name, "--backend")) {
            parsed.backend = value;
        } else if (std.mem.eql(u8, name, "--cwd")) {
            parsed.cwd = value;
        } else if (std.mem.eql(u8, name, "--state")) {
            parsed.state = value;
        } else return null;
    }
    if (parsed.root == null or parsed.session == null) return null;
    return parsed;
}

/// Runs the runner until stdin ends. `args` follow `--run`. Returns the exit code.
pub fn run(init: std.process.Init, args: []const []const u8, out: *std.Io.Writer, err_out: *std.Io.Writer) !u8 {
    const parsed = parse_args(args) orelse {
        try err_out.writeAll(USAGE);
        return 2;
    };
    const session_id = parsed.session.?;
    if (!runner_module.valid_session_id(session_id)) {
        try err_out.writeAll("ymir-server --run: the session id is 1 to 128 of A-Z a-z 0-9 _ -\n");
        return 2;
    }
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    const os = paths.Os.native;
    lifeline.watch(io, lifeline.owners_of(io, init.environ_map, true), owner_gone) catch {
        try err_out.writeAll("ymir-server --run: cannot start the lifeline thread\n");
        return 1;
    };

    var message_buffer: [512]u8 = undefined;
    const fail = struct {
        fn send(o: *std.Io.Writer, id: []const u8, text: []const u8) !u8 {
            try runner_module.write_failed(o, id, text);
            try o.flush();
            return 1;
        }
    };

    const current = paths.real_path(arena, io, ".") catch return fail.send(out, session_id, "the session runner did not open: no working folder");
    const root = paths.absolute(arena, os, current, parsed.root.?) catch return fail.send(out, session_id, "the session runner did not open: Project");
    const launch = if (parsed.cwd) |cwd| paths.absolute(arena, os, current, cwd) catch return fail.send(out, session_id, "the session runner did not open: Project") else root;
    if (parsed.backend) |backend| {
        var known = false;
        for (BACKENDS) |name| known = known or std.mem.eql(u8, name, backend);
        if (!known) return fail.send(out, session_id, runner_module.open_error_text(&message_buffer, session_id, error.Backend, 0));
    }

    const folders = paths.native_folders(arena, init.environ_map) catch return fail.send(out, session_id, "the session runner did not open: no home folder");
    var layout = paths.state_layout(gpa, os, folders, paths.state_override(parsed.state, init.environ_map), current) catch return fail.send(out, session_id, "the session runner did not open: no state folder");
    defer layout.deinit(gpa);
    const session_folder = try paths.run_file(arena, os, root, .session, session_id);
    const settings_files = try files.files_of(arena, os, &layout, root, session_folder);

    var system_clock: SystemClock = .init(io);
    // The policy: each settings layer's rules, and YMIR_SECURITY before the `mode` setting.
    const loaded = files.load(arena, io, std.Io.Dir.cwd(), settings_files, false) catch return fail.send(out, session_id, "the session runner did not open: the settings did not load");
    const tmp = paths.temp_folder(arena, os, init.environ_map, folders) catch return fail.send(out, session_id, "the session runner did not open: no temporary folder");
    const roots: policy_gate.Roots = .{ .home = folders.home, .project = root, .workspace = root, .tmp = tmp };
    const policy = try policy_gate.load_settings(gpa, &loaded.stack, roots, init.environ_map.get("YMIR_SECURITY"), .main);
    var gate: policy_gate.PolicyGate = .init(gpa, policy, .main, system_clock.clock());
    defer gate.deinit();
    // The grants of earlier session and project answers hold from the start.
    for (try settings_layers.grants_of(arena, &loaded.stack, "policy_grants")) |entry| try gate.grant(entry);
    var fake: FakeAgent = .init(gpa);
    defer fake.deinit();
    fake.gate = gate.agent_gate();
    // The native agent runs when the session has a model: `YMIR_MODEL` as `provider/model`.
    const wants_fake = if (parsed.backend) |backend| std.mem.eql(u8, backend, "fake") else false;
    var model_config = if (wants_fake) null else model_of(arena, init.environ_map);
    var native: native_module.Native = undefined;
    if (model_config) |*config| {
        var date_buffer: [24]u8 = undefined;
        const policy_block = try policy_section.text(arena, &gate.policy, policy_section.enabled(init.environ_map.get("YMIR_POLICY_SECTION")));
        native = .init(gpa, io, system_clock.clock(), .{
            .descriptor = &config.descriptor,
            .credential = .{ .secret = config.secret },
            .model = config.model,
            .session = session_id,
            .parts = .{
                .cwd = launch,
                .date = (try arena.dupe(u8, session.rfc3339_ms(&date_buffer, system_clock.clock().wall_ms())))[0..10],
                .instructions = try instructions_of(arena, io, launch),
            },
            .policy_block = policy_block,
            .keepwarm = !std.mem.eql(u8, init.environ_map.get("YMIR_KEEPWARM") orelse "1", "0"),
        });
        native.gate = gate.agent_gate();
    }
    defer if (model_config != null) native.deinit();
    var runner = Runner.open(gpa, io, out, .{
        .root = root,
        .session = session_id,
        .launch_folder = launch,
        .settings_files = settings_files,
        .agent = if (model_config != null) native.agent() else fake.agent(),
        .clock = system_clock.clock(),
        .grants = gate.grant_sink(),
        .mode = gate.mode_sink(),
    }) catch |err| {
        var holder: u32 = 0;
        if (err == error.Busy) {
            if (session.db_path(arena, root, session_id)) |db_path| {
                holder = session.lock.holder(arena, io, db_path);
            } else |_| {}
        }
        return fail.send(out, session_id, runner_module.open_error_text(&message_buffer, session_id, err, holder));
    };
    defer runner.close();
    gate.db = runner.writer.db;
    var pin_kv: PinKv = .{ .db = runner.writer.db };
    if (model_config != null) native.pins = pin_kv.store();
    try runner.write_ready();
    try out.flush();

    var loop = try loop_module.Loop.init(gpa, io, system_clock.clock(), .{});
    defer loop.deinit();
    var reader = try frame.LineReader.init(gpa, frame.MESSAGE_BYTES_MAX);
    defer reader.deinit(gpa);
    var input: Input = .{ .io = io, .loop = &loop };
    defer input.deinit(gpa);
    try input.start(gpa);
    if (model_config != null) native.wake = .{ .context = &loop, .function = wake_loop };
    // Before the loop goes: the agent's thread may still post to it.
    defer if (model_config != null) native.halt();

    var events: [EVENTS_MAX]loop_module.Event = undefined;
    var ended = false;
    // Runs until the host closes stdin; each pass waits on the loop or moves the turn one step.
    while (!ended) {
        var timeout: ?u64 = if (runner.wants_step()) 0 else if (runner.waits_for_agent()) AGENT_POLL_NS else null;
        if (timeout == null and model_config != null and !runner.busy()) {
            if (native.keepwarm_due_ms()) |due| {
                const wait_ms = @max(due - system_clock.clock().wall_ms(), 0);
                timeout = @as(u64, @intCast(wait_ms)) * std.time.ns_per_ms;
            }
        }
        for (try loop.wait(&events, timeout)) |ready| {
            if (ready.token != STDIN_TOKEN) continue;
            ended = try input.read(&reader);
            try drain(&runner, &reader, out);
        }
        // A wake or the poll timeout: pull again; an empty pull waits again.
        runner.agent_woke();
        if (model_config != null and !runner.busy()) _ = native.keepwarm_fire(system_clock.clock().wall_ms());
        if (runner.wants_step()) runner.step() catch |err| switch (err) {
            error.OutOfMemory, error.WriteFailed => return err,
            // The runner already sent the failure as an error status.
            else => {},
        };
        out.flush() catch return 1;
    }
    return 0;
}

/// The host or the harness is gone: nobody reads this runner any more. The exit releases the
/// writer lock; the next runner ends the stale turn.
fn owner_gone() void {
    std.process.exit(1);
}

fn wake_loop(context: ?*anyopaque) void {
    const loop: *loop_module.Loop = @ptrCast(@alignCast(context.?));
    // A full queue already wakes the loop; the poll timeout covers the lost token.
    loop.post(AGENT_TOKEN) catch {};
}

const ModelConfig = struct {
    descriptor: descriptor_module.Descriptor,
    model: []const u8,
    secret: []const u8,
};

/// The session's model from the environment: `YMIR_MODEL=provider/model`. The provider `fake`
/// is the fake provider at `YMIR_PROVIDER_FAKE_URL`. Null: no model (the fake agent answers).
fn model_of(arena: std.mem.Allocator, env: *const std.process.Environ.Map) ?ModelConfig {
    const full = env.get("YMIR_MODEL") orelse return null;
    const slash = std.mem.findScalar(u8, full, '/') orelse return null;
    const provider = full[0..slash];
    const model = full[slash + 1 ..];
    if (provider.len == 0 or model.len == 0) return null;
    if (std.mem.eql(u8, provider, "fake")) {
        const url = env.get("YMIR_PROVIDER_FAKE_URL") orelse return null;
        return .{
            .descriptor = .{ .id = "fake", .base_url = arena.dupe(u8, url) catch return null, .auth = .bearer, .wire = .chat },
            .model = model,
            .secret = "fake",
        };
    }
    const found = descriptor_module.find(provider) orelse return null;
    const secret = if (found.key_env.len > 0) env.get(found.key_env) orelse "" else "";
    return .{ .descriptor = found.*, .model = model, .secret = secret };
}

/// The instruction files of the launch folder, in `INSTRUCTION_FILES` order.
fn instructions_of(arena: std.mem.Allocator, io: std.Io, folder: []const u8) ![]const prompt.Instruction {
    var list: std.ArrayList(prompt.Instruction) = .empty;
    for (INSTRUCTION_FILES) |name| {
        const path = try std.fs.path.join(arena, &.{ folder, name });
        const text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(prompt.INSTRUCTION_BYTES_MAX)) catch continue;
        try list.append(arena, .{ .path = path, .text = text });
    }
    return list.items;
}

/// The pin record in the session database's kv table.
const PinKv = struct {
    db: sqlite.Db,

    fn store(kv: *PinKv) native_module.PinStore {
        return .{ .context = kv, .get_fn = get, .put_fn = put };
    }

    fn get(context: ?*anyopaque, gpa: std.mem.Allocator, key: []const u8) ?[]u8 {
        const kv: *PinKv = @ptrCast(@alignCast(context.?));
        var statement = kv.db.prepare("SELECT value FROM kv WHERE key = ?") catch return null;
        defer statement.finalize();
        statement.bind_text(1, key) catch return null;
        const row = statement.step() catch return null;
        if (!row) return null;
        return gpa.dupe(u8, statement.column_text(0)) catch null;
    }

    /// Best effort: a lost record costs one cold prefix in the next process.
    fn put(context: ?*anyopaque, key: []const u8, value: []const u8) void {
        const kv: *PinKv = @ptrCast(@alignCast(context.?));
        var statement = kv.db.prepare("INSERT INTO kv (key, value) VALUES (?, ?) ON CONFLICT (key) DO UPDATE SET value = excluded.value") catch return;
        defer statement.finalize();
        statement.bind_text(1, key) catch return;
        statement.bind_text(2, value) catch return;
        _ = statement.step() catch {};
    }
};

fn drain(runner: *Runner, reader: *frame.LineReader, out: *std.Io.Writer) !void {
    // Each `next` consumes bytes of the buffer, so its length bounds the passes.
    var pass: usize = 0;
    while (pass <= reader.buffer.len) : (pass += 1) {
        const next = reader.next();
        switch (next.status) {
            .more => return,
            .line => runner.handle_line(next.line) catch |err| switch (err) {
                error.OutOfMemory, error.WriteFailed => return err,
                else => {},
            },
            .too_long => {
                try event.write_error(out, .{ .json = "null" }, errors.rpc_error(.invalid_request, "the message is longer than 4 MiB"));
                try out.writeByte('\n');
            },
        }
    }
}

/// stdin on the loop. macOS and Linux: fd 0 is watched; a readable event reads once.
/// Windows: a reader thread blocks on the handle and hands chunks over under a mutex.
const Input = struct {
    io: std.Io,
    loop: *loop_module.Loop,
    mutex: std.Io.Mutex = .init,
    pending: std.ArrayList(u8) = .empty,
    /// Windows: the reader thread saw the end of stdin.
    eof: bool = false,
    /// macOS and Linux: stdin is a file that can seek (a redirected file). The kernel never
    /// reports such a file readable at its end, and a read never blocks on it, so the loop
    /// gets a post after each read instead of a watch.
    seekable: bool = false,
    gpa: std.mem.Allocator = undefined,

    fn start(input: *Input, gpa: std.mem.Allocator) !void {
        input.gpa = gpa;
        if (IS_WINDOWS) {
            try input.pending.ensureTotalCapacity(gpa, PENDING_BYTES_MAX);
            const thread = try std.Thread.spawn(.{}, read_thread, .{input});
            // The thread ends at the end of stdin, or with the process.
            thread.detach();
        } else if (std.c.lseek(0, 0, std.c.SEEK.CUR) >= 0) {
            input.seekable = true;
            try input.loop.post(STDIN_TOKEN);
        } else {
            try input.loop.watch_fd(0, .{ .read = true }, STDIN_TOKEN);
        }
    }

    fn deinit(input: *Input, gpa: std.mem.Allocator) void {
        if (!IS_WINDOWS and !input.seekable) input.loop.unwatch_fd(0) catch {};
        // On Windows the detached thread may still hold the buffer: the process ends next.
        if (!IS_WINDOWS) input.pending.deinit(gpa);
    }

    /// Moves the bytes that came in to `reader`. Returns true at the end of stdin.
    fn read(input: *Input, reader: *frame.LineReader) !bool {
        if (!IS_WINDOWS) {
            const free = try reader.writable(input.gpa);
            const count = std.c.read(0, free.ptr, @min(free.len, READ_BYTES));
            if (count <= 0) return true;
            reader.commit(@intCast(count));
            if (input.seekable) try input.loop.post(STDIN_TOKEN);
            return false;
        }
        input.mutex.lockUncancelable(input.io);
        defer input.mutex.unlock(input.io);
        const taken = try reader.feed(input.gpa, input.pending.items);
        std.mem.copyForwards(u8, input.pending.items[0 .. input.pending.items.len - taken], input.pending.items[taken..]);
        input.pending.shrinkRetainingCapacity(input.pending.items.len - taken);
        // Bytes left over wait for the next post.
        if (input.pending.items.len > 0) input.loop.post(STDIN_TOKEN) catch {};
        return input.eof and input.pending.items.len == 0;
    }

    fn read_thread(input: *Input) void {
        var buffer: [READ_BYTES]u8 = undefined;
        const stdin = std.Io.File.stdin();
        // Ends at the end of stdin or on a read error.
        while (true) {
            const count = stdin.readStreaming(input.io, &.{&buffer}) catch 0;
            var offset: usize = 0;
            // Waits while the loop has not taken enough; each pass moves bytes or sleeps 1 ms.
            while (true) {
                input.mutex.lockUncancelable(input.io);
                if (count == 0) input.eof = true;
                const room = PENDING_BYTES_MAX - input.pending.items.len;
                const moved = @min(room, count - offset);
                input.pending.appendSliceAssumeCapacity(buffer[offset .. offset + moved]);
                offset += moved;
                input.mutex.unlock(input.io);
                input.loop.post(STDIN_TOKEN) catch {};
                if (offset == count) break;
                input.io.sleep(.fromMilliseconds(1), .awake) catch {};
            }
            if (count == 0) return;
        }
    }
};

test "runner process: arguments" {
    const testing = std.testing;
    const parsed = parse_args(&.{ "--root", "/r", "--session", "s_1", "--cwd", "a" }).?;
    try testing.expectEqualStrings("/r", parsed.root.?);
    try testing.expectEqualStrings("s_1", parsed.session.?);
    try testing.expectEqualStrings("a", parsed.cwd.?);
    try testing.expect(parsed.backend == null);
    try testing.expect(parse_args(&.{ "--root", "/r" }) == null);
    try testing.expect(parse_args(&.{ "--root", "/r", "--session" }) == null);
    try testing.expect(parse_args(&.{ "--root", "/r", "--session", "s", "--what", "x" }) == null);
}
