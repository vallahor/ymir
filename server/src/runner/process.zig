//! `ymir-server --run --root R --session S [--backend B] [--cwd C] [--state DIR]`: the
//! session runner process. Its stdin and stdout are one end of the host's socket pair (the
//! lifeline): the host's lines come in on stdin, the runner's lines go out on stdout. The end
//! of stdin ends the runner: a running turn ends interrupted and the writer lock is released.
//!
//! stdin is read on the event loop, never by a blocking read on the loop thread: on macOS
//! and Linux the loop watches fd 0; on Windows a reader thread blocks on the handle and posts
//! each chunk to the loop.

const std = @import("std");
const builtin = @import("builtin");
const runner_module = @import("runner.zig");
const Runner = runner_module.Runner;
const FakeAgent = @import("agent.zig").FakeAgent;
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

pub const USAGE = "usage: ymir-server --run --root DIR --session ID [--backend fake] [--cwd DIR] [--state DIR]\n";
const IS_WINDOWS = builtin.os.tag == .windows;
const STDIN_TOKEN: loop_module.Token = 1;
const EVENTS_MAX = 16;
const READ_BYTES = 64 << 10;
/// Bytes the Windows reader thread may hold before the loop takes them.
const PENDING_BYTES_MAX = 2 * frame.MESSAGE_BYTES_MAX;
const BACKENDS = [_][]const u8{"fake"};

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
    var runner = Runner.open(gpa, io, out, .{
        .root = root,
        .session = session_id,
        .launch_folder = launch,
        .settings_files = settings_files,
        .agent = fake.agent(),
        .clock = system_clock.clock(),
        .grants = gate.grant_sink(),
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
    try runner.write_ready();
    try out.flush();

    var loop = try loop_module.Loop.init(gpa, io, system_clock.clock(), .{});
    defer loop.deinit();
    var reader = try frame.LineReader.init(gpa, frame.MESSAGE_BYTES_MAX);
    defer reader.deinit(gpa);
    var input: Input = .{ .io = io, .loop = &loop };
    defer input.deinit(gpa);
    try input.start(gpa);

    var events: [EVENTS_MAX]loop_module.Event = undefined;
    var ended = false;
    // Runs until the host closes stdin; each pass waits on the loop or moves the turn one step.
    while (!ended) {
        const timeout: ?u64 = if (runner.wants_step()) 0 else null;
        for (try loop.wait(&events, timeout)) |ready| {
            if (ready.token != STDIN_TOKEN) continue;
            ended = try input.read(&reader);
            try drain(&runner, &reader, out);
        }
        if (runner.wants_step()) runner.step() catch |err| switch (err) {
            error.OutOfMemory, error.WriteFailed => return err,
            // The runner already sent the failure as an error status.
            else => {},
        };
        out.flush() catch return 1;
    }
    return 0;
}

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
