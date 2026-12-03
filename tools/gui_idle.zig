//! The idle check of the normal app window (macOS): a private host, state, socket and project;
//! the app settles, then it may neither build nor present for 5 or 60 seconds; then one resize
//! of its window must give one input frame.
//!
//!   zig build gui_idle -Dgui [-- 5|60 [STDERR_FILE]]
//!
//! It uses the normal app window, not the fixture loop. The resize needs macOS Accessibility
//! permission. It never activates a window or sends keys to the frontmost application.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const common = @import("gate/common.zig");
const safe_root = @import("safe_root");

const USAGE = "usage: gui_idle ymir-server ymir [5|60] [STDERR_FILE]\n";
const APPLICATION_SERVICES = "/System/Library/Frameworks/ApplicationServices.framework";
/// The app's stderr that the check keeps; a full capture is refused, never taken for idle.
const CAPTURE_BYTES_MAX = 65536;
/// The host's output that the check keeps.
const HOST_BYTES_MAX = 16 << 20;
const READY_MS_MAX = 10_000;
/// The time to the first settled frame followed by an indefinite wait.
const SETTLE_MS_MAX = 15_000;
/// A settled app shows no new frame and no new present for this long.
const STABLE_MS = 500;
const SETTLE_POLL_MS = 50;
const IDLE_POLL_MS = 100;
const RESIZE_MS_MAX = 5_000;
const RESIZE_POLL_MS = 50;
const GIT_SECONDS_MAX = 15;
const TAIL_BYTES = 1000;
/// The window size after the resize; the app starts at 960x540.
const RESIZE_WIDTH = 961;
const RESIZE_HEIGHT = 540;

/// What the app's metrics lines said so far.
const Metrics = struct {
    build: u64 = 0,
    present: u64 = 0,
    reason: []const u8 = "",
    waiting: bool = false,
    frames: u64 = 0,
    width: ?[]const u8 = null,
    drawable: ?[]const u8 = null,
};

/// One metrics line, decoded.
const Line = union(enum) {
    frame: struct { build: u64, present: u64, reason: []const u8 },
    target: struct { width: []const u8, drawable: []const u8 },
    wake: u64,
    wait: bool,
    other,
    bad,
};

fn digits_at(text: []const u8, start: usize) usize {
    var end = start;
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    return end;
}

/// Reads `KEY=DIGITS` at text[at.*]; moves at past the digits.
fn number_field(text: []const u8, at: *usize, key: []const u8) ?u64 {
    if (!std.mem.startsWith(u8, text[at.*..], key)) return null;
    const start = at.* + key.len;
    const end = digits_at(text, start);
    if (end == start) return null;
    at.* = end;
    return std.fmt.parseInt(u64, text[start..end], 10) catch null;
}

fn parse_line(line: []const u8) Line {
    if (std.mem.startsWith(u8, line, "metrics_frame ")) {
        var at: usize = "metrics_frame ".len;
        const build = number_field(line, &at, "build=") orelse return .bad;
        const present = number_field(line, &at, " present=") orelse return .bad;
        if (!std.mem.startsWith(u8, line[at..], " reason=")) return .bad;
        const start = at + " reason=".len;
        var end = start;
        while (end < line.len and !common.is_space(line[end])) end += 1;
        if (end == start) return .bad;
        return .{ .frame = .{ .build = build, .present = present, .reason = line[start..end] } };
    }
    if (std.mem.startsWith(u8, line, "metrics_target window ")) {
        // logical=(%d+)x%d+ drawable=(%d+x%d+), anywhere in the line.
        var from: usize = 0;
        while (std.mem.findPos(u8, line, from, "logical=")) |found| : (from = found + 1) {
            const w_start = found + "logical=".len;
            const w_end = digits_at(line, w_start);
            if (w_end == w_start or w_end >= line.len or line[w_end] != 'x') continue;
            const h_end = digits_at(line, w_end + 1);
            if (h_end == w_end + 1) continue;
            if (!std.mem.startsWith(u8, line[h_end..], " drawable=")) continue;
            const d_start = h_end + " drawable=".len;
            const dw_end = digits_at(line, d_start);
            if (dw_end == d_start or dw_end >= line.len or line[dw_end] != 'x') continue;
            const d_end = digits_at(line, dw_end + 1);
            if (d_end == dw_end + 1) continue;
            return .{ .target = .{
                .width = line[w_start..w_end],
                .drawable = line[d_start..d_end],
            } };
        }
        return .bad;
    }
    if (std.mem.startsWith(u8, line, "metrics_wake ")) {
        const key = " present=";
        var start = line.len;
        while (start > 0 and std.ascii.isDigit(line[start - 1])) start -= 1;
        if (start == line.len or !std.mem.endsWith(u8, line[0..start], key)) return .bad;
        return .{ .wake = std.fmt.parseInt(u64, line[start..], 10) catch return .bad };
    }
    if (std.mem.startsWith(u8, line, "metrics_wait ")) {
        const indefinite = "metrics_wait indefinite=1";
        return .{ .wait = std.mem.startsWith(u8, line, indefinite) and
            (line.len == indefinite.len or line[indefinite.len] == ' ') };
    }
    return .other;
}

/// Applies one line; returns false when it breaks the order of builds and presents.
fn apply(arena: std.mem.Allocator, m: *Metrics, line: []const u8) !bool {
    switch (parse_line(line)) {
        .frame => |f| {
            if (f.build < m.build or f.present < m.present) return false;
            m.build = f.build;
            m.present = f.present;
            m.reason = try arena.dupe(u8, f.reason);
            m.waiting = false;
            m.frames += 1;
        },
        .target => |t| {
            m.width = try arena.dupe(u8, t.width);
            m.drawable = try arena.dupe(u8, t.drawable);
        },
        .wake => |present| {
            if (present < m.present) return false;
            m.present = present;
            m.waiting = false;
        },
        .wait => |indefinite| m.waiting = indefinite,
        .other => {},
        .bad => return false,
    }
    return true;
}

const Check = struct {
    arena: std.mem.Allocator,
    io: Io,
    root: []const u8,
    state: []const u8,
    project: []const u8,
    socket: []const u8,
    harness: []const u8,
    /// Why the check failed.
    why: []const u8 = "",

    fn fail(c: *Check, comptime format: []const u8, args: anytype) error{ Failed, OutOfMemory } {
        c.why = try c.arena.print(format, args);
        return error.Failed;
    }

    fn guard(c: *Check, repo: ?[]const u8) !void {
        var failure: safe_root.Failure = .{};
        safe_root.check(c.arena, c.io, .{
            .root = c.root,
            .project = repo,
            .paths = &.{
                c.project,
                try common.join(c.arena, &.{ c.root, "home" }),
                try common.join(c.arena, &.{ c.root, "tmp" }),
                c.state,
                c.socket,
            },
        }, &failure) catch |err| return c.fail("safe-root: {s}{s}: {s}", .{
            failure.path, failure.suffix, safe_root.describe(err),
        });
    }

    fn clean(c: *Check, tail: []const []const u8) ![]const []const u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(c.arena, &.{
            "/usr/bin/env",
            "-i",
            "PATH=/usr/bin:/bin",
            "GIT_CONFIG_NOSYSTEM=1",
            try c.arena.print("{s}={s}", .{ safe_root.HARNESS_ENV, c.harness }),
            try c.arena.print("HOME={s}/home", .{c.root}),
            try c.arena.print("TMPDIR={s}/tmp", .{c.root}),
            try c.arena.print("YMIR_STATE_DIR={s}", .{c.state}),
        });
        try argv.appendSlice(c.arena, tail);
        return argv.items;
    }
};

/// The children and their output streams: the host's stdout and stderr, the app's stderr.
const Children = struct {
    host: ?std.process.Child = null,
    app: ?std.process.Child = null,
    host_streams: Io.File.MultiReader.Buffer(2) = undefined,
    host_output: Io.File.MultiReader = undefined,
    app_streams: Io.File.MultiReader.Buffer(1) = undefined,
    app_output: Io.File.MultiReader = undefined,

    fn app_stderr(ch: *Children) []const u8 {
        if (ch.app == null) return "";
        return ch.app_output.reader(0).buffered();
    }

    /// Ends both children with SIGKILL and reaps them: the app in an indefinite wait does
    /// not end on SIGTERM, and `Child.kill` waits for it after SIGTERM with no limit.
    fn end(ch: *Children, io: Io) void {
        for ([_]*?std.process.Child{ &ch.app, &ch.host }) |slot| {
            if (slot.*) |value| {
                var child = value;
                slot.* = null;
                std.posix.kill(child.id.?, .KILL) catch |err| switch (err) {
                    // The child already ended; wait reaps it.
                    error.ProcessNotFound => {},
                    // A wait could block for ever: report the child and leave it.
                    error.PermissionDenied, error.Unexpected => {
                        std.log.err("cannot end pid {d}: {t}", .{ child.id.?, err });
                        continue;
                    },
                };
                if (child.wait(io)) |_| {} else |err| {
                    std.log.err("cannot reap pid {d}: {t}", .{ child.id.?, err });
                }
            }
        }
    }
};

/// Reads for up to ms; true when the stream set has ended.
fn poll(output: *Io.File.MultiReader, ms: i64) !bool {
    output.fill(1, .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } }) catch |err|
        switch (err) {
            error.Timeout => return false,
            error.EndOfStream => return true,
            else => |e| return e,
        };
    return false;
}

fn ended(output: *Io.File.MultiReader, index: usize) bool {
    const context = &output.streams.contexts()[index];
    return context.err != null;
}

fn millis_since(io: Io, start: Io.Timestamp) i64 {
    return start.untilNow(io, .awake).toMilliseconds();
}

const Sampler = struct {
    check: *Check,
    children: *Children,
    metrics: Metrics = .{},
    cursor: usize = 0,

    /// Reads the children's output for up to ms and applies the new metrics lines.
    fn sample(s: *Sampler, ms: i64) !void {
        const c = s.check;
        const ch = s.children;
        _ = try poll(&ch.host_output, 0);
        _ = try poll(&ch.app_output, ms);
        if (ch.host_output.reader(0).bufferedLen() + ch.host_output.reader(1).bufferedLen() >
            HOST_BYTES_MAX) return c.fail("host output over {d} bytes", .{HOST_BYTES_MAX});
        for ([_]bool{ ended(&ch.host_output, 1), ended(&ch.app_output, 0) }, 0..) |gone, i| {
            if (!gone) continue;
            const child = if (i == 0) &ch.host.? else &ch.app.?;
            const stderr = if (i == 0) ch.host_output.reader(1).buffered() else ch.app_stderr();
            const term = child.wait(c.io) catch |err| return c.fail("child exited: {t}", .{err});
            if (i == 0) ch.host = null else ch.app = null;
            return switch (term) {
                .exited => |code| c.fail("child exited: {d} {s}", .{ code, stderr }),
                else => c.fail("child exited: {any} {s}", .{ term, stderr }),
            };
        }
        const data = ch.app_stderr();
        if (data.len >= CAPTURE_BYTES_MAX) return c.fail("GUI stderr capture full", .{});
        while (std.mem.findScalarPos(u8, data, s.cursor, '\n')) |newline| {
            const line = data[s.cursor..newline];
            if (!try apply(c.arena, &s.metrics, line)) return c.fail("{s}", .{line});
            s.cursor = newline + 1;
        }
    }
};

/// Sets the size of the sole window of pid through the macOS AX API.
fn resize(c: *Check, pid: std.posix.pid_t) !void {
    if (builtin.os.tag != .macos) return c.fail("gui_idle requires macOS", .{});
    const ax = Ax;
    const app = ax.AXUIElementCreateApplication(pid) orelse
        return c.fail("Cannot read GUI windows (AX error -1). Check Accessibility access.", .{});
    defer ax.CFRelease(app);
    const windows_key = ax.key("AXWindows") orelse return error.OutOfMemory;
    defer ax.CFRelease(windows_key);
    var windows: ?*anyopaque = null;
    var code = ax.AXUIElementCopyAttributeValue(app, windows_key, &windows);
    if (code != 0) return c.fail(
        "Cannot read GUI windows (AX error {d}). Check Accessibility access.",
        .{code},
    );
    defer if (windows) |list| ax.CFRelease(list);
    const count = ax.CFArrayGetCount(windows.?);
    if (count != 1) return c.fail("Expected one window for GUI pid, found {d}", .{count});
    const window = ax.CFArrayGetValueAtIndex(windows.?, 0).?;
    const size = [2]f64{ RESIZE_WIDTH, RESIZE_HEIGHT };
    const value = ax.AXValueCreate(ax.CG_SIZE_TYPE, &size) orelse return error.OutOfMemory;
    defer ax.CFRelease(value);
    const size_key = ax.key("AXSize") orelse return error.OutOfMemory;
    defer ax.CFRelease(size_key);
    code = ax.AXUIElementSetAttributeValue(window, size_key, value);
    if (code != 0) return c.fail("Cannot resize test window: AX error {d}", .{code});
}

/// The ApplicationServices and CoreFoundation calls of the resize.
const Ax = struct {
    const CG_SIZE_TYPE: u32 = 2;
    const UTF8: u32 = 0x08000100;
    extern "c" fn AXUIElementCreateApplication(pid: std.posix.pid_t) ?*anyopaque;
    extern "c" fn AXUIElementCopyAttributeValue(
        element: *anyopaque,
        attribute: *anyopaque,
        value: *?*anyopaque,
    ) i32;
    extern "c" fn AXUIElementSetAttributeValue(
        element: *anyopaque,
        attribute: *anyopaque,
        value: *anyopaque,
    ) i32;
    extern "c" fn AXValueCreate(kind: u32, value: *const anyopaque) ?*anyopaque;
    extern "c" fn CFStringCreateWithCString(
        allocator: ?*anyopaque,
        text: [*:0]const u8,
        encoding: u32,
    ) ?*anyopaque;
    extern "c" fn CFArrayGetCount(array: *anyopaque) c_long;
    extern "c" fn CFArrayGetValueAtIndex(array: *anyopaque, index: c_long) ?*anyopaque;
    extern "c" fn CFRelease(object: *anyopaque) void;

    fn key(text: [*:0]const u8) ?*anyopaque {
        return CFStringCreateWithCString(null, text, UTF8);
    }
};

fn drive(
    c: *Check,
    ch: *Children,
    server: []const u8,
    gui: []const u8,
    seconds: u32,
    out: common.Output,
) !void {
    try c.guard(null);
    for ([_][]const u8{ "home", "tmp", "state", "project" }) |name| {
        const dir = try common.join(c.arena, &.{ c.root, name });
        try Io.Dir.createDirAbsolute(c.io, dir, .default_dir);
    }
    try c.guard(null);
    const init = try common.run(c.arena, c.io, try c.clean(&.{
        "/usr/bin/git", "init", "-q", "--template=",
    }), .{ .cwd = c.project, .timeout_seconds = GIT_SECONDS_MAX });
    if (!init.ok()) return c.fail("{s}", .{init.stderr});
    try c.guard(c.project);
    ch.host = try std.process.spawn(c.io, .{
        .argv = try c.clean(&.{ server, "--host", "--state", c.state, "--project", c.project }),
        .cwd = .{ .path = c.project },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    ch.host_output.init(c.arena, c.io, ch.host_streams.toStreams(), &.{
        ch.host.?.stdout.?, ch.host.?.stderr.?,
    });
    const ready_start = Io.Timestamp.now(c.io, .awake);
    var ready: []const u8 = "";
    while (millis_since(c.io, ready_start) < READY_MS_MAX) {
        const stdout = ch.host_output.reader(0).buffered();
        if (std.mem.findScalar(u8, stdout, '\n')) |newline| {
            ready = stdout[0..newline];
            break;
        }
        if (try poll(&ch.host_output, READY_MS_MAX - millis_since(c.io, ready_start))) break;
    }
    const want = try c.arena.print("ready unix:{s}", .{c.socket});
    if (!std.mem.eql(u8, ready, want)) {
        return c.fail("{s} {s}", .{ ready, ch.host_output.reader(1).buffered() });
    }
    try c.guard(c.project);
    ch.app = try std.process.spawn(c.io, .{
        .argv = try c.clean(&.{
            "SDL_MAC_BACKGROUND_APP=1", "SDL_WINDOW_ACTIVATE_WHEN_SHOWN=0",
            gui,                        "--size",
            "960x540",                  "--metrics",
            c.project,
        }),
        .cwd = .{ .path = c.project },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .pipe,
    });
    ch.app_output.init(c.arena, c.io, ch.app_streams.toStreams(), &.{ch.app.?.stderr.?});

    var s: Sampler = .{ .check = c, .children = ch };
    const settle_start = Io.Timestamp.now(c.io, .awake);
    var stable_since = settle_start;
    var last_frames: u64 = 0;
    var last_present: u64 = 0;
    while (true) {
        try s.sample(SETTLE_POLL_MS);
        const m = s.metrics;
        if (m.frames != last_frames or m.present != last_present) {
            stable_since = Io.Timestamp.now(c.io, .awake);
            last_frames = m.frames;
            last_present = m.present;
        }
        if (millis_since(c.io, settle_start) >= SETTLE_MS_MAX) {
            return c.fail("no settled frame followed by an indefinite wait", .{});
        }
        if (m.waiting and m.build > 0 and m.present > 0 and
            millis_since(c.io, stable_since) >= STABLE_MS) break;
    }

    const original_drawable = s.metrics.drawable;
    if (s.metrics.width) |width| {
        if (!std.mem.eql(u8, width, "960")) return c.fail("unexpected initial window width", .{});
    }
    const idle_start = Io.Timestamp.now(c.io, .awake);
    const build = s.metrics.build;
    const present = s.metrics.present;
    while (true) {
        try s.sample(IDLE_POLL_MS);
        const m = s.metrics;
        if (m.frames != last_frames or m.build != build or m.present != present) {
            return c.fail("unexpected idle work: {s} build={d} present={d}", .{
                m.reason, m.build, m.present,
            });
        }
        if (millis_since(c.io, idle_start) >= seconds * std.time.ms_per_s) break;
    }
    const idle_ns: f64 = @floatFromInt(idle_start.untilNow(c.io, .awake).nanoseconds);
    try out.print("idle {d:.3}s: build={d} present={d} (both unchanged)\n", .{
        idle_ns / std.time.ns_per_s, build, present,
    });
    try c.guard(c.project);
    const pid = ch.app.?.id.?;
    try resize(c, pid);
    const resize_start = Io.Timestamp.now(c.io, .awake);
    while (millis_since(c.io, resize_start) < RESIZE_MS_MAX) {
        try s.sample(RESIZE_POLL_MS);
        const m = s.metrics;
        const resized = if (original_drawable) |before|
            (m.width != null and std.mem.eql(u8, m.width.?, "961") and
                !std.mem.eql(u8, m.drawable.?, before))
        else
            true;
        if (m.frames > last_frames and resized) {
            if (m.build <= build or m.present <= present or !std.mem.eql(u8, m.reason, "input")) {
                return c.fail("unexpected frame after resize: {s}", .{m.reason});
            }
            try out.print(
                "resize pid {d}: build={d} present={d} reason={s} drawable={s} -> {s}\n",
                .{
                    pid,
                    m.build,
                    m.present,
                    m.reason,
                    original_drawable orelse "unknown",
                    m.drawable orelse "unknown",
                },
            );
            return;
        }
    }
    return c.fail("no input frame within 5 seconds of resize", .{});
}

/// Refuses a STDERR_FILE outside a checked folder, in a Git folder, or one that exists.
fn check_log(arena: std.mem.Allocator, io: Io, log: []const u8) !?[]const u8 {
    const parent = common.dir_name(log);
    var failure: safe_root.Failure = .{};
    safe_root.check(arena, io, .{ .root = parent, .paths = &.{log} }, &failure) catch |err| {
        return try arena.print("safe-root: {s}{s}: {s}", .{
            failure.path, failure.suffix, safe_root.describe(err),
        });
    };
    if (common.exists(io, Io.Dir.cwd(), try common.join(arena, &.{ parent, ".git" }))) {
        return "refuse log in a Git repository";
    }
    if (common.exists(io, Io.Dir.cwd(), log)) return "STDERR_FILE must be new";
    return null;
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var out_buffer: [4096]u8 = undefined;
    var err_buffer: [4096]u8 = undefined;
    var out_file = Io.File.stdout().writer(io, &out_buffer);
    var err_file = Io.File.stderr().writer(io, &err_buffer);
    const output: common.Output = .{ .out = &out_file.interface, .err = &err_file.interface };

    const seconds_text = if (args.len > 3) args[3] else "5";
    const seconds: u32 = if (std.mem.eql(u8, seconds_text, "5"))
        5
    else if (std.mem.eql(u8, seconds_text, "60"))
        60
    else
        0;
    if (args.len < 3 or args.len > 5 or seconds == 0) {
        try output.print_err(USAGE, .{});
        return 2;
    }
    if (builtin.os.tag != .macos or !common.exists(io, Io.Dir.cwd(), APPLICATION_SERVICES)) {
        try output.print_err("gui_idle requires macOS\n", .{});
        return 1;
    }
    // The build step passes the binaries relative to the repository root; the children run
    // in the fixture project, so they get absolute paths.
    var bins: [2][]const u8 = .{ args[1], args[2] };
    for (&bins) |*bin| {
        if (!std.fs.path.isAbsolute(bin.*)) {
            const cwd = try std.process.currentPathAlloc(io, arena);
            bin.* = try common.join(arena, &.{ cwd, bin.* });
        }
    }
    const log: ?[]const u8 = if (args.len > 4) args[4] else null;
    if (log) |path| if (try check_log(arena, io, path)) |why| {
        try output.print_err("gui_idle: {s}\n", .{why});
        return 1;
    };
    var failure: safe_root.Failure = .{};
    const root = safe_root.create(arena, io, &failure) catch |err| {
        try output.print_err("safe-root: {s}{s}: {s}\n", .{
            failure.path, failure.suffix, safe_root.describe(err),
        });
        return 1;
    };
    const state = try common.join(arena, &.{ root, "state" });
    var check: Check = .{
        .arena = arena,
        .io = io,
        .root = root,
        .state = state,
        .project = try common.join(arena, &.{ root, "project" }),
        .socket = try common.join(arena, &.{ state, "run/host/server.sock" }),
        // A harness given by its pid alone: the children read its start time now.
        .harness = try arena.print("{d}", .{std.c.getpid()}),
    };
    var children: Children = .{};
    const result = drive(&check, &children, bins[0], bins[1], seconds, output);
    const stderr = try arena.dupe(u8, children.app_stderr());
    children.end(io);
    safe_root.check(arena, io, .{ .root = root }, &failure) catch |err| {
        try output.print_err("safe-root: {s}{s}: {s}\n", .{
            failure.path, failure.suffix, safe_root.describe(err),
        });
        return 1;
    };
    try Io.Dir.cwd().deleteTree(io, root);
    if (log) |path| {
        if (try check_log(arena, io, path)) |why| {
            try output.print_err("gui_idle: {s}\n", .{why});
            return 1;
        }
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = stderr });
    }
    result catch |err| {
        const why = if (err == error.Failed) check.why else @errorName(err);
        try output.print_err("gui_idle: {s}\n{s}\n", .{
            why, stderr[stderr.len -| TAIL_BYTES..],
        });
        return 1;
    };
    return 0;
}

test "gui idle decodes the app's metrics lines" {
    // no reference test: build tool moved from tools/gui_idle.lua; proof:
    // gui_idle-lua.txt and gui_idle-zig.txt in the lane's run folder
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var m: Metrics = .{};
    try std.testing.expect(try apply(
        arena,
        &m,
        "metrics_frame build=2 present=2 reason=startup x",
    ));
    try std.testing.expectEqual(2, m.build);
    try std.testing.expectEqualStrings("startup", m.reason);
    try std.testing.expect(try apply(arena, &m, "metrics_wait indefinite=1 ms=0"));
    try std.testing.expect(m.waiting);
    try std.testing.expect(try apply(arena, &m, "metrics_wait indefinite=10"));
    try std.testing.expect(!m.waiting);
    try std.testing.expect(try apply(
        arena,
        &m,
        "metrics_target window scale=1 logical=960x540 drawable=960x540",
    ));
    try std.testing.expectEqualStrings("960", m.width.?);
    try std.testing.expectEqualStrings("960x540", m.drawable.?);
    try std.testing.expect(try apply(arena, &m, "metrics_wake reason=input present=3"));
    try std.testing.expectEqual(3, m.present);
    try std.testing.expect(try apply(arena, &m, "other line"));
    try std.testing.expectEqual(1, m.frames);
    // A present that goes back, or a frame line without its fields, is refused.
    try std.testing.expect(!try apply(arena, &m, "metrics_wake present=2"));
    try std.testing.expect(!try apply(arena, &m, "metrics_frame build=3 present=1 reason=input"));
    try std.testing.expect(!try apply(arena, &m, "metrics_frame build=3"));
    try std.testing.expect(!try apply(arena, &m, "metrics_target window logical=960"));
}
