//! The GUI owns each shell until its tab or the window closes.
const TerminalRuntime = @This();
const std = @import("std");
const pty = @import("pty");
const Tabs = @FieldType(@import("ymir_app").App, "terminals");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ.Map;
const log = std.log.scoped(.terminal);

pub const supported = pty.supported;
pub const POLL_MS = 25;
const ENV_ITEMS_MAX = 2048;
const ENV_BYTES_MAX = 128 << 10;
const ProcessSlot = if (supported) struct {
    id: ?Tabs.Id = null,
    grid: Tabs.Grid = undefined,
    process: pty.Process = undefined,
} else struct {};

slots: [Tabs.TABS_MAX]ProcessSlot = @splat(.{}),

pub const Options = struct {
    folder: []const u8,
    environ: *const Environ,
    mode: enum { window, headless },
};

pub fn deinit(runtime: *TerminalRuntime, gpa: Allocator) void {
    if (supported) {
        for (&runtime.slots) |*slot| {
            if (slot.id != null) slot.process.deinit(gpa);
        }
    }
    runtime.* = undefined;
}

pub fn running(runtime: *const TerminalRuntime) bool {
    if (supported) {
        for (&runtime.slots) |*slot| {
            if (slot.id != null and slot.process.end == null) return true;
        }
    }
    return false;
}

/// Match slots by tab identity before touching a process. Slots never move after start.
pub fn pump(
    runtime: *TerminalRuntime,
    tabs: *Tabs,
    gpa: Allocator,
    io: std.Io,
    scratch: Allocator,
    options: Options,
) Allocator.Error!bool {
    if (!supported) return false;
    var changed = false;
    for (&runtime.slots, &tabs.slots) |*slot, *entry| {
        const id = if (entry.*) |tab| tab.id else null;
        if (slot.id != null and slot.id != id) {
            slot.process.deinit(gpa);
            slot.id = null;
        }
        const tab = if (entry.*) |*tab| tab else continue;
        const grid = tab.grid orelse continue;
        var dirty = false;
        if (tab.state == .opening) {
            if (tab.id != tabs.selected) continue;
            start(&slot.process, gpa, io, scratch, grid, options) catch |err| {
                log.warn("Cannot start shell: {t}", .{err});
                tab.state = .failed;
                tab.input.clearRetainingCapacity();
                changed = true;
                continue;
            };
            slot.id = tab.id;
            slot.grid = grid;
            tab.state = .running;
            dirty = true;
        }
        if (slot.id == null) continue;
        if (tab.state == .running and !std.meta.eql(slot.grid, grid)) {
            slot.grid = grid;
            slot.process.resize(gpa, grid.columns, grid.rows) catch |err| {
                log.warn("Cannot resize terminal: {t}", .{err});
            };
            dirty = true;
        }
        if (try receive(&slot.process, tab, gpa, dirty)) changed = true;
    }
    return changed;
}

const StartError = pty.StartError || error{TerminalEnvironmentTooLarge};

fn start(
    process: *pty.Process,
    gpa: Allocator,
    io: std.Io,
    scratch: Allocator,
    grid: Tabs.Grid,
    options: Options,
) StartError!void {
    const map = options.environ;
    const child_options: pty.Options = .{
        .argv = switch (options.mode) {
            .window => &.{ map.get("SHELL") orelse "/bin/sh", "-l" },
            .headless => &.{ "/bin/sh", "-i" },
        },
        .env = switch (options.mode) {
            .window => try terminal_env(scratch, map),
            .headless => &.{
                try scratch.print("HOME={s}", .{map.get("HOME") orelse options.folder}),
                "PATH=/usr/bin:/bin",
                "TERM=xterm",
                "PS1=ymir$ ",
            },
        },
        .cwd = options.folder,
        .columns = grid.columns,
        .rows = grid.rows,
    };
    try process.start(gpa, io, scratch, child_options);
}

fn terminal_env(scratch: Allocator, env: *const Environ) StartError![]const []const u8 {
    const count = env.count();
    if (count >= ENV_ITEMS_MAX) return error.TerminalEnvironmentTooLarge;
    const entries = try scratch.alloc([]const u8, count + 1);
    entries[0] = "TERM=xterm";
    var used: u32 = 1;
    var remaining: usize = ENV_BYTES_MAX - entries[0].len;
    var iter = env.iterator();
    for (0..count) |_| {
        const item = iter.next().?;
        if (std.mem.eql(u8, item.key_ptr.*, "TERM")) continue;
        const key, const value = .{ item.key_ptr.*, item.value_ptr.* };
        const size = key.len + value.len + 2;
        if (size > remaining) return error.TerminalEnvironmentTooLarge;
        entries[used] = try scratch.print("{s}={s}", .{ key, value });
        used += 1;
        remaining -= size;
    }
    return entries[0..used];
}

fn receive(
    process: *pty.Process,
    tab: *Tabs.Tab,
    gpa: Allocator,
    dirty: bool,
) Allocator.Error!bool {
    if (tab.state != .running) return false;
    var input_lost = false;
    if (tab.input.items.len != 0) {
        const bytes = tab.input.items;
        const written = process.write_some(bytes) catch |err| send: {
            log.warn("Cannot send terminal input: {t}", .{err});
            input_lost = true;
            break :send bytes.len;
        };
        @memmove(bytes[0 .. bytes.len - written], bytes[written..]);
        tab.input.shrinkRetainingCapacity(bytes.len - written);
    }
    const updated = process.poll_output(0);
    if (!dirty and !updated and !input_lost and process.end == null) return false;
    const screen = try process.history_text(gpa);
    if (tab.screen) |old| {
        if (!std.mem.eql(u8, screen, old)) tab.clear_selection();
        gpa.free(old);
    }
    tab.screen = screen;
    tab.history = process.history_lines();
    const cursor = &process.terminal.screens.active.cursor;
    tab.cursor = .{ .column = cursor.x, .row = cursor.y };
    tab.input_lost = tab.input_lost or input_lost;
    if (process.end) |end| tab.state = switch (end) {
        .exited => |code| .{ .exited = code },
        .signaled => |sig| .{ .signaled = sig },
    };
    return true;
}

const testing = std.testing;

fn pump_until(
    runtime: *TerminalRuntime,
    tabs: *Tabs,
    options: Options,
    needle: []const u8,
    expected: std.meta.Tag(Tabs.State),
) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (0..200) |_| {
        _ = arena.reset(.retain_capacity);
        const pumped = try runtime.pump(
            tabs,
            testing.allocator,
            testing.io,
            arena.allocator(),
            options,
        );
        const tab = tabs.active() orelse return error.NoTerminal;
        if (tab.state == expected) {
            if (std.mem.find(u8, tab.screen orelse "", needle) != null) return;
        }
        if (runtime.slots[0].id != null and runtime.slots[0].process.master >= 0) {
            var pfd = [1]std.c.pollfd{.{
                .fd = runtime.slots[0].process.master,
                .events = std.c.POLL.IN,
                .revents = 0,
            }};
            const ready = std.c.poll(&pfd, 1, 500);
            const hung_up = (pfd[0].revents &
                (std.c.POLL.HUP | std.c.POLL.ERR | std.c.POLL.NVAL)) != 0;
            if (!pumped and ready > 0 and hung_up and runtime.slots[0].process.end == null) {
                runtime.slots[0].process.wait_exit();
            }
        }
    }
    return error.TerminalTimeout;
}

fn expect_reaped(pid: std.posix.pid_t) !void {
    var status: c_int = 0;
    const result = std.c.waitpid(pid, &status, std.c.W.NOHANG);
    try testing.expectEqual(std.posix.E.CHILD, std.posix.errno(result));
}

test "Terminal runtime: show the real exit status and reap closed shells" {
    // skip: PTY terminal runtime unsupported on this OS.
    if (!supported) return error.SkipZigTest;
    const gpa = testing.allocator;
    var folder = testing.tmpDir(.{});
    defer folder.cleanup();
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const len = try folder.dir.realPath(testing.io, &path);
    var environ: Environ = .init(gpa);
    defer environ.deinit();
    const options: Options = .{ .folder = path[0..len], .environ = &environ, .mode = .headless };
    var tabs: Tabs = .{ .available = true };
    defer tabs.deinit(gpa);
    var runtime: TerminalRuntime = .{};
    defer runtime.deinit(gpa);
    try tabs.open();
    const first = tabs.selected.?;
    try testing.expect(!(try runtime.pump(&tabs, gpa, testing.io, gpa, options)));
    try testing.expect(!runtime.running());
    tabs.active().?.grid = .{ .columns = 60, .rows = 12 };
    try pump_until(&runtime, &tabs, options, "ymir$", .running);
    const first_pid = runtime.slots[0].process.pid;
    try tabs.active().?.input.appendSlice(gpa, "exit 3\r");
    try pump_until(&runtime, &tabs, options, "exit 3", .exited);
    try testing.expectEqual(first, tabs.selected.?);
    try testing.expectEqual(3, tabs.active().?.state.exited);
    try expect_reaped(first_pid);
    tabs.close(gpa, first);
    _ = try runtime.pump(&tabs, gpa, testing.io, gpa, options);
    try testing.expect(runtime.slots[0].id == null);

    try tabs.open();
    const second = tabs.selected.?;
    try testing.expectEqual(2, @backingInt(second));
    tabs.active().?.grid = .{ .columns = 60, .rows = 12 };
    try pump_until(&runtime, &tabs, options, "ymir$", .running);
    const second_pid = runtime.slots[0].process.pid;
    try testing.expect(runtime.running());
    tabs.close(gpa, second);
    _ = try runtime.pump(&tabs, gpa, testing.io, gpa, options);
    try testing.expect(!runtime.running());
    try expect_reaped(second_pid);
}

// no reference test: git grep -n '1034' a0301b53d -- src finds none for terminal mode 1034.
test "Terminal runtime: mode 1034 emits no stream warning and interactive echo prints output" {
    // skip: PTY terminal runtime unsupported on this OS.
    if (!supported) return error.SkipZigTest;
    const gpa = testing.allocator;
    var folder = testing.tmpDir(.{});
    defer folder.cleanup();
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const len = try folder.dir.realPath(testing.io, &path);
    var environ: Environ = .init(gpa);
    defer environ.deinit();
    const options: Options = .{ .folder = path[0..len], .environ = &environ, .mode = .headless };
    var tabs: Tabs = .{ .available = true };
    defer tabs.deinit(gpa);
    var runtime: TerminalRuntime = .{};
    defer runtime.deinit(gpa);
    try tabs.open();
    _ = try runtime.pump(&tabs, gpa, testing.io, gpa, options);
    tabs.active().?.grid = .{ .columns = 60, .rows = 12 };
    try pump_until(&runtime, &tabs, options, "ymir$", .running);
    try tabs.active().?.input.appendSlice(gpa, "printf '\\033[?1034h\\033[?1034l'; echo hi\r");
    try pump_until(&runtime, &tabs, options, "\nhi", .running);
}

test "Terminal runtime: wait for exit when PTY hangs up before reap" {
    // skip: PTY terminal runtime unsupported on this OS.
    if (!supported) return error.SkipZigTest;
    const gpa = testing.allocator;
    var folder = testing.tmpDir(.{});
    defer folder.cleanup();
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const len = try folder.dir.realPath(testing.io, &path);
    var environ: Environ = .init(gpa);
    defer environ.deinit();
    const options: Options = .{ .folder = path[0..len], .environ = &environ, .mode = .headless };
    var tabs: Tabs = .{ .available = true };
    defer tabs.deinit(gpa);
    var runtime: TerminalRuntime = .{};
    defer runtime.deinit(gpa);
    try tabs.open();
    tabs.active().?.grid = .{ .columns = 60, .rows = 12 };
    try pump_until(&runtime, &tabs, options, "ymir$", .running);
    const pid = runtime.slots[0].process.pid;
    try tabs.active().?.input.appendSlice(
        gpa,
        "echo closing; exec >/dev/null 2>&1; sleep 0.1; exit 3\r",
    );
    try pump_until(&runtime, &tabs, options, "\nclosing", .running);
    // Drive the HUP-before-reap state directly: a pipe with a closed writer reports POLLHUP
    // immediately while the child has not exited yet.
    var pipe_fds: [2]std.c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&pipe_fds));
    _ = std.c.close(pipe_fds[1]);
    // Keep the real master open until teardown so closing it does not SIGHUP the shell.
    const orig_master = runtime.slots[0].process.master;
    defer _ = std.c.close(orig_master);
    runtime.slots[0].process.master = pipe_fds[0];
    try pump_until(&runtime, &tabs, options, "\nclosing", .exited);
    try testing.expectEqual(3, tabs.active().?.state.exited);
    try expect_reaped(pid);
}
