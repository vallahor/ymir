//! The stack of a stuck process: what it does, read with the system's own tool just before a
//! timeout kills it. macOS: `sample PID 1`; Linux: `eu-stack -p PID`, else gdb; a Python
//! process: `py-spy dump` first. No tool, or a tool that cannot attach (Linux ptrace_scope, a
//! protected binary): "" and the caller says nothing. Other systems have no process list here,
//! so no stack.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Io = std.Io;
const lifeline = @import("lifeline.zig");

/// The bytes of stack text at most.
pub const STACK_MAX = 4096;
/// The top frames shown per thread.
pub const STACK_FRAMES = 8;
/// The deepest level of children that `deepest` follows.
const DEPTH_MAX = 64;
/// A frame line longer than this is cut.
const LINE_MAX = 200;
/// The processes listed at most.
const ENTRIES_MAX = 8192;
/// The longest process name kept (macOS: `pbi_name`).
const NAME_MAX = 32;
/// The entries of /proc read at most: the processes and the other entries.
const PROC_ENTRIES_MAX = 4 * ENTRIES_MAX;
/// A stack tool that does not end in this time gives no stack (gdb can hang).
const TOOL_TIMEOUT_MS = 10_000;
const TOOL_OUTPUT_MAX = 4 << 20;
const SPACE = " \t\r\n\x0b\x0c";
const DIGITS = "0123456789";

/// A live process: its pid, its parent's and its name.
pub const Entry = struct {
    pid: i32,
    ppid: i32,
    name_buffer: [NAME_MAX]u8 = undefined,
    name_len: u8 = 0,

    pub fn init(pid: i32, ppid: i32, name_text: []const u8) Entry {
        var entry: Entry = .{ .pid = pid, .ppid = ppid };
        const kept = name_text[0..@min(name_text.len, NAME_MAX)];
        @memcpy(entry.name_buffer[0..kept.len], kept);
        entry.name_len = @intCast(kept.len);
        return entry;
    }

    pub fn name(entry: *const Entry) []const u8 {
        return entry.name_buffer[0..entry.name_len];
    }
};

pub const Found = struct { pid: i32, name: []const u8 };

/// The tools that read a stack, by the name the text gives.
const Tool = enum { @"py-spy", sample, @"eu-stack", gdb };

/// The stack of the deepest process under `root` (root itself when it has no children): the
/// process a timeout would kill. "" when root is gone or no tool can read it.
pub fn hang_stack(arena: std.mem.Allocator, io: Io, root: i32) error{OutOfMemory}![]const u8 {
    if (root <= 1) return "";
    const buffer = try arena.alloc(Entry, ENTRIES_MAX);
    const entries = buffer[0..list(io, buffer)];
    const found = try deepest(arena, entries, root) orelse return "";
    var effects: StackEffects = .{};
    return (try stack_text(
        arena,
        io,
        .{ .diagnostic = found.pid },
        found.name,
        StackEffects,
        &effects,
    )) orelse "";
}

/// The deepest live descendant of `root` in `entries` (root when it has none; null when root
/// is not listed) and its name. Of several at the deepest level, the first listed.
pub fn deepest(
    arena: std.mem.Allocator,
    entries: []const Entry,
    root: i32,
) error{OutOfMemory}!?Found {
    if (root <= 1) return null;
    var found: ?Found = null;
    for (entries) |*entry| {
        if (entry.pid == root) found = .{ .pid = entry.pid, .name = entry.name() };
    }
    if (found == null) return null;
    var level: std.ArrayList(i32) = .empty;
    try level.append(arena, root);
    var next: std.ArrayList(i32) = .empty;
    for (0..DEPTH_MAX) |_| {
        next.clearRetainingCapacity();
        for (entries) |*entry| {
            for (level.items) |parent| {
                if (entry.ppid != parent) continue;
                if (next.items.len == 0) found = .{ .pid = entry.pid, .name = entry.name() };
                try next.append(arena, entry.pid);
                break;
            }
        }
        if (next.items.len == 0) break;
        std.mem.swap(std.ArrayList(i32), &level, &next);
    }
    return found;
}

/// This process's id; 0 where no process list exists, so no process descends from it.
pub fn own_pid() i32 {
    return switch (builtin.os.tag) {
        .macos, .linux => std.c.getpid(),
        else => 0,
    };
}

extern "c" fn getpgid(pid: std.c.pid_t) std.c.pid_t;
extern "c" fn getsid(pid: std.c.pid_t) std.c.pid_t;

pub const Identity = struct {
    pid: i32,
    group: i32,
    session: i32,
    start: u64,
};

/// Read the group and session only while the process with this start time is live.
pub fn identify(io: Io, pid: i32) ?Identity {
    if (pid <= 1) return null;
    const before = lifeline.identify(io, pid) orelse return null;
    const group = group_of(pid);
    const session = switch (builtin.os.tag) {
        .macos, .linux => getsid(pid),
        else => return null,
    };
    const after = lifeline.identify(io, pid) orelse return null;
    if (before.start != after.start or after.start == 0) return null;
    if (group <= 1 or session <= 1) return null;
    return .{ .pid = pid, .group = group, .session = session, .start = after.start };
}

extern "c" fn proc_listpids(u32, u32, *anyopaque, c_int) c_int;
const PROC_PGRP_ONLY = 2;
const GROUP_MEMBERS_MAX = 64;

/// A bounded snapshot of identities, independent of the number used for group cleanup.
pub const GroupMembers = struct {
    identities: [GROUP_MEMBERS_MAX]Identity = undefined,
    count: u32 = 0,

    pub fn contains(members: *const GroupMembers, identity: Identity) bool {
        for (members.identities[0..members.count]) |member| {
            if (std.meta.eql(member, identity)) return true;
        }
        return false;
    }

    fn collect(members: *GroupMembers, io: Io, pid: i32, group: i32, session: i32) bool {
        const member = identify(io, pid) orelse return true;
        if (member.group != group or member.session != session) return true;
        if (members.count == GROUP_MEMBERS_MAX) return false;
        members.identities[members.count] = member;
        members.count += 1;
        return true;
    }
};

/// Take the snapshot while the caller holds the session leader's wait right. Even if the
/// pooled command's group number has already been reused, it cannot name a foreign session.
pub fn group_members(io: Io, group: i32, session: i32) GroupMembers {
    if (group <= 1 or session <= 1) return .{};
    var result: GroupMembers = .{};
    switch (builtin.os.tag) {
        .macos => {
            var pids: [GROUP_MEMBERS_MAX + 1]i32 = undefined;
            const bytes = proc_listpids(
                PROC_PGRP_ONLY,
                @intCast(group),
                &pids,
                @sizeOf(@TypeOf(pids)),
            );
            if (bytes <= 0 or bytes >= @sizeOf(@TypeOf(pids))) return .{};
            for (pids[0..@divTrunc(@as(usize, @intCast(bytes)), @sizeOf(i32))]) |pid| {
                if (!result.collect(io, pid, group, session)) return .{};
            }
        },
        .linux => {
            var dir = Io.Dir.cwd().openDir(io, "/proc", .{ .iterate = true }) catch return .{};
            defer dir.close(io);
            var entries = dir.iterate();
            for (0..PROC_ENTRIES_MAX) |_| {
                const item = (entries.next(io) catch return .{}) orelse return result;
                const pid = std.fmt.parseInt(i32, item.name, 10) catch continue;
                if (group_of(pid) != group) continue;
                if (!result.collect(io, pid, group, session)) return .{};
            }
            return .{};
        },
        else => return .{},
    }
    return result;
}

/// The process group of the live process `pid`; 0 when it is gone or no process groups exist.
pub fn group_of(pid: i32) i32 {
    if (pid <= 1) return 0;
    return switch (builtin.os.tag) {
        .macos, .linux => @max(getpgid(pid), 0),
        else => 0,
    };
}

/// Whether `pid` is a live descendant of `ancestor`: its child, grandchild, ...
pub fn descends_from(
    arena: std.mem.Allocator,
    io: Io,
    pid: i32,
    ancestor: i32,
) error{OutOfMemory}!bool {
    if (pid <= 1 or pid == ancestor) return false;
    const buffer = try arena.alloc(Entry, ENTRIES_MAX);
    const entries = buffer[0..list(io, buffer)];
    var at = pid;
    for (0..DEPTH_MAX) |_| {
        var parent: i32 = -1;
        for (entries) |*entry| {
            if (entry.pid == at) {
                parent = entry.ppid;
                break;
            }
        }
        if (parent == ancestor) return true;
        if (parent <= 1) return false;
        at = parent;
    }
    return false;
}

/// The name of the live process `pid`, in `arena`; "" when it is gone.
pub fn name_of(arena: std.mem.Allocator, io: Io, pid: i32) error{OutOfMemory}![]const u8 {
    const buffer = try arena.alloc(Entry, ENTRIES_MAX);
    for (buffer[0..list(io, buffer)]) |*entry| {
        if (entry.pid == pid) return arena.dupe(u8, entry.name());
    }
    return "";
}

/// The live processes, at most `buffer.len`: their count.
fn list(io: Io, buffer: []Entry) usize {
    return switch (builtin.os.tag) {
        .macos => list_macos(buffer),
        .linux => list_linux(io, buffer),
        else => 0,
    };
}

extern "c" fn proc_listallpids(buffer: ?*anyopaque, size: c_int) c_int;

fn list_macos(buffer: []Entry) usize {
    var pids: [ENTRIES_MAX]i32 = undefined;
    const got = proc_listallpids(&pids, @sizeOf(@TypeOf(pids)));
    if (got <= 0) return 0;
    var count: usize = 0;
    for (pids[0..@min(@as(usize, @intCast(got)), pids.len)]) |pid| {
        if (pid <= 1 or count >= buffer.len) continue;
        var info: lifeline.BsdInfo = undefined;
        const size = lifeline.proc_pidinfo(
            pid,
            lifeline.PROC_PIDTBSDINFO,
            0,
            &info,
            @sizeOf(lifeline.BsdInfo),
        );
        if (size != @sizeOf(lifeline.BsdInfo)) continue;
        var name = std.mem.sliceTo(&info.name, 0);
        if (name.len == 0) name = std.mem.sliceTo(&info.comm, 0);
        buffer[count] = .init(pid, @intCast(info.ppid), name);
        count += 1;
    }
    return count;
}

fn list_linux(io: Io, buffer: []Entry) usize {
    var dir = Io.Dir.cwd().openDir(io, "/proc", .{ .iterate = true }) catch return 0;
    defer dir.close(io);
    var entries = dir.iterate();
    var count: usize = 0;
    for (0..PROC_ENTRIES_MAX) |_| {
        if (count >= buffer.len) break;
        const item = (entries.next(io) catch break) orelse break;
        const pid = std.fmt.parseInt(i32, item.name, 10) catch continue;
        if (pid <= 1) continue;
        var path_buffer: [32]u8 = undefined;
        // "/proc/" + an i32 (at most 11 bytes) + "/stat" fits in 32 bytes.
        const path = std.mem.print(&path_buffer, "/proc/{d}/stat", .{pid}) catch unreachable;
        var stat_buffer: [1024]u8 = undefined;
        const text = Io.Dir.cwd().readFile(io, path, &stat_buffer) catch continue;
        buffer[count] = stat_entry(pid, text) orelse continue;
        count += 1;
    }
    return count;
}

/// The entry of a `/proc/PID/stat` line: "PID (NAME) STATE PPID ..."; null for a zombie, a
/// dead process or a bad line.
fn stat_entry(pid: i32, text: []const u8) ?Entry {
    const open = std.mem.findScalar(u8, text, '(') orelse return null;
    const close = std.mem.findScalarLast(u8, text, ')') orelse return null;
    if (close < open) return null;
    var fields = std.mem.tokenizeAny(u8, text[close + 1 ..], SPACE);
    const state = fields.next() orelse return null;
    const ppid_text = fields.next() orelse return null;
    if (state[0] == 'Z' or state[0] == 'X') return null;
    const ppid = std.fmt.parseInt(i32, ppid_text, 10) catch 0;
    return .init(pid, ppid, text[open + 1 .. close]);
}

/// Sample an admitted process. Null means the process changed or stopped.
pub fn stack_owned(
    arena: std.mem.Allocator,
    io: Io,
    target: Identity,
    comptime Effects: type,
    effects: *Effects,
) error{OutOfMemory}!?[]const u8 {
    const name = try effects.read_name(arena, io, target.pid);
    const admitted: StackTarget = .{ .admitted = target };
    const stack = (try stack_text(arena, io, admitted, name, Effects, effects)) orelse return null;
    // The tools use a PID, not a checked handle. Discard the output if identity changed.
    const after = effects.read_identity(io, target.pid) orelse return null;
    return if (std.meta.eql(target, after)) stack else null;
}

pub const StackEffects = struct {
    fn read_identity(_: *StackEffects, io: Io, pid: i32) ?Identity {
        return identify(io, pid);
    }

    fn read_name(
        _: *StackEffects,
        arena: std.mem.Allocator,
        io: Io,
        pid: i32,
    ) error{OutOfMemory}![]const u8 {
        return name_of(arena, io, pid);
    }

    fn run(
        _: *StackEffects,
        arena: std.mem.Allocator,
        io: Io,
        argv: []const []const u8,
    ) error{OutOfMemory}![]const u8 {
        return run_tool(arena, io, argv);
    }
};

const StackTarget = union(enum) {
    admitted: Identity,
    diagnostic: i32,
};

/// The stack of `target` as text: "stack of NAME (pid N, via TOOL):", then each thread with its
/// top STACK_FRAMES frames, cut near STACK_MAX bytes. "" when no tool can read it.
fn stack_text(
    arena: std.mem.Allocator,
    io: Io,
    target: StackTarget,
    name: []const u8,
    comptime Effects: type,
    effects: *Effects,
) error{OutOfMemory}!?[]const u8 {
    const pid = switch (target) {
        .admitted => |identity| identity.pid,
        .diagnostic => |pid| pid,
    };
    if (pid <= 1) return "";
    var pid_buffer: [16]u8 = undefined;
    const pid_text = std.mem.print(&pid_buffer, "{d}", .{pid}) catch unreachable;
    var body: []const u8 = "";
    var tool: Tool = .sample;
    if (std.ascii.findIgnoreCase(name, "python") != null) {
        const output = (try read_tool(arena, io, target, Effects, effects, &.{
            "py-spy", "dump", "--pid", pid_text,
        })) orelse return null;
        body = try thread_frames(arena, output);
        tool = .@"py-spy";
    }
    if (body.len == 0) switch (builtin.os.tag) {
        .macos => {
            const output = (try read_tool(arena, io, target, Effects, effects, &.{
                "/usr/bin/sample", pid_text, "1", "-file", "/dev/stdout",
            })) orelse return null;
            body = try sample_frames(arena, output);
            tool = .sample;
        },
        .linux => {
            const output = (try read_tool(arena, io, target, Effects, effects, &.{
                "eu-stack", "-p", pid_text,
            })) orelse return null;
            body = try thread_frames(arena, output);
            tool = .@"eu-stack";
            if (body.len == 0) {
                const fallback = (try read_tool(arena, io, target, Effects, effects, &.{
                    "gdb", "-p", pid_text, "-batch", "-nx", "-ex", "thread apply all bt",
                })) orelse return null;
                body = try thread_frames(arena, fallback);
                tool = .gdb;
            }
        },
        else => {},
    };
    if (std.mem.trim(u8, body, SPACE).len == 0) return "";
    const text = try arena.print("stack of {s} (pid {d}, via {t}):\n{s}", .{
        if (name.len > 0) name else "?",
        pid,
        tool,
        body,
    });
    if (text.len <= STACK_MAX) return text;
    const cut = std.mem.findScalarLast(u8, text[0 .. STACK_MAX - 16], '\n') orelse 0;
    return try arena.print("{s}\n… (cut at {d} B)\n", .{ text[0..cut], STACK_MAX });
}

fn read_tool(
    arena: std.mem.Allocator,
    io: Io,
    target: StackTarget,
    comptime Effects: type,
    effects: *Effects,
    argv: []const []const u8,
) error{OutOfMemory}!?[]const u8 {
    // Check before every attempt, not just before the first tool in the fallback chain.
    if (target == .admitted) {
        const expected = target.admitted;
        const current = effects.read_identity(io, expected.pid) orelse return null;
        if (!std.meta.eql(expected, current)) return null;
    }
    return try effects.run(arena, io, argv);
}

/// The stdout of `argv`; "" when it does not start or does not end in time.
fn run_tool(
    arena: std.mem.Allocator,
    io: Io,
    argv: []const []const u8,
) error{OutOfMemory}![]const u8 {
    const timeout: Io.Timeout = .{ .duration = .{
        .raw = .fromMilliseconds(TOOL_TIMEOUT_MS),
        .clock = .awake,
    } };
    const result = std.process.run(arena, io, .{
        .argv = argv,
        .stdout_limit = .limited(TOOL_OUTPUT_MAX),
        .stderr_limit = .limited(TOOL_OUTPUT_MAX),
        .timeout = timeout.toDeadline(io),
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => {
            // Keep the request: the task's next cancelation point sees it too.
            io.recancel();
            return "";
        },
        else => return "",
    };
    return result.stdout;
}

/// One line of a frame, cut to LINE_MAX bytes.
fn frame_line(writer: *Io.Writer, indent: []const u8, line: []const u8) Io.Writer.Error!void {
    const trimmed = std.mem.trim(u8, line, SPACE);
    try writer.print("{s}{s}\n", .{ indent, trimmed[0..@min(trimmed.len, LINE_MAX)] });
}

/// macOS sample's report: its call graph; per thread the heaviest path (the first child at
/// each level), its top STACK_FRAMES frames first.
pub fn sample_frames(arena: std.mem.Allocator, report: []const u8) error{OutOfMemory}![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;
    var path: std.ArrayList([]const u8) = .empty;
    var head: []const u8 = "";
    var in_graph = false;
    var following = false;
    var thread_col: ?usize = null;
    var last_col: usize = 0;
    var lines = std.mem.splitScalar(u8, report, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, SPACE);
        if (!in_graph) {
            in_graph = std.mem.eql(u8, trimmed, "Call graph:");
            continue;
        }
        if (trimmed.len == 0 or std.mem.startsWith(u8, trimmed, "Total number in stack")) break;
        const col = std.mem.findAny(u8, line, DIGITS) orelse continue;
        var frame = std.mem.trim(u8, std.mem.trimStart(u8, line[col..], DIGITS), SPACE);
        if (std.mem.find(u8, frame, "  [")) |at| frame = frame[0..at];
        if (std.mem.find(u8, frame, "(in ")) |at| {
            if (std.mem.findScalar(u8, frame[at..], ')')) |end| frame = frame[0 .. at + end + 1];
        }
        if (thread_col == null or col <= thread_col.?) {
            flush_thread(writer, head, &path) catch return error.OutOfMemory;
            head = frame;
            thread_col = col;
            last_col = col;
            following = true;
            continue;
        }
        if (following and col > last_col) {
            try path.append(arena, frame);
            last_col = col;
        } else {
            following = false;
        }
    }
    flush_thread(writer, head, &path) catch return error.OutOfMemory;
    return out.written();
}

/// One thread of a sample report: its head, then its path from the top frame down.
fn flush_thread(
    writer: *Io.Writer,
    head: []const u8,
    path: *std.ArrayList([]const u8),
) Io.Writer.Error!void {
    if (head.len == 0) return;
    try frame_line(writer, "", head);
    const count = path.items.len;
    var index = count;
    while (index > count -| STACK_FRAMES) {
        index -= 1;
        try frame_line(writer, "  ", path.items[index]);
    }
    if (count > STACK_FRAMES) try writer.print("  … {d} frames below\n", .{count - STACK_FRAMES});
    path.clearRetainingCapacity();
}

/// eu-stack, gdb and py-spy: the thread headers ("TID n:", "Thread n ...", "PID n",
/// "Process n") and their frames ("#n ..." or indented lines), the first STACK_FRAMES frames
/// of each thread (the top of its stack).
pub fn thread_frames(arena: std.mem.Allocator, output: []const u8) error{OutOfMemory}![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;
    write_threads(writer, output) catch return error.OutOfMemory;
    return out.written();
}

fn write_threads(writer: *Io.Writer, output: []const u8) Io.Writer.Error!void {
    const HEADERS = [_][]const u8{ "TID ", "Thread ", "PID ", "Process " };
    var shown: u32 = 0;
    var more: u32 = 0;
    var in_thread = false;
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, SPACE);
        if (trimmed.len == 0) continue;
        const header = for (HEADERS) |prefix| {
            if (std.mem.startsWith(u8, line, prefix)) break true;
        } else false;
        if (header) {
            if (in_thread and more > 0) try writer.print("  … {d} frames below\n", .{more});
            try frame_line(writer, "", trimmed);
            in_thread = true;
            shown = 0;
            more = 0;
            continue;
        }
        const frame = trimmed[0] == '#' or line[0] == ' ' or line[0] == '\t';
        if (!in_thread or !frame) continue;
        if (shown < STACK_FRAMES) {
            try frame_line(writer, "  ", trimmed);
            shown += 1;
        } else {
            more += 1;
        }
    }
    if (in_thread and more > 0) try writer.print("  … {d} frames below\n", .{more});
}

const testing = std.testing;

test "proc stacks: sample's call graph gives each thread's heaviest path, top frame first" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const report =
        \\Analysis of sampling sleep (pid 1) every 1 millisecond
        \\Call graph:
        \\    899 Thread_217037284   DispatchQueue_1: com.apple.main-thread  (serial)
        \\      899 start  (in dyld) + 6992  [0x18ff2c4e4]
        \\        899 ???  (in sleep)  load address 0x1007b4000 + 0x740  [0x1007b4740]
        \\          600 nanosleep  (in libsystem_c.dylib) + 220  [0x190192cc0]
        \\          + 600 __semwait_signal  (in libsystem_kernel.dylib) + 8  [0x1902b7308]
        \\          299 other  (in libsystem_c.dylib) + 4  [0x190192cc0]
        \\    10 Thread_2
        \\      10 thread_start  (in libsystem_pthread.dylib) + 8  [0x1]
        \\
        \\Total number in stack (recursive counted multiple, when >=5):
        \\
    ;
    try testing.expectEqualStrings(
        "Thread_217037284   DispatchQueue_1: com.apple.main-thread  (serial)\n" ++
            "  __semwait_signal  (in libsystem_kernel.dylib)\n" ++
            "  nanosleep  (in libsystem_c.dylib)\n  ???  (in sleep)\n  start  (in dyld)\n" ++
            "Thread_2\n  thread_start  (in libsystem_pthread.dylib)\n",
        try sample_frames(arena_state.allocator(), report),
    );
}

test "proc stacks: eu-stack, gdb and py-spy give each thread's first frames, no noise" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var input: Io.Writer.Allocating = .init(arena);
    try input.writer.writeAll("[New LWP 7]\n0x00007f in clock_nanosleep () from " ++
        "/lib/libc.so.6\nThread 1 (Thread 0x7f (LWP 7) \"sleep\"):\n");
    for (0..STACK_FRAMES + 2) |index| {
        try input.writer.print("#{d}  0x00007f in f{d} () at a.c:{d}\n", .{ index, index, index });
    }
    try input.writer.writeAll("Process 9: python3 x.py\nPython v3.11\n\n" ++
        "Thread 9 (idle): \"MainThread\"\n    sleep (x.py:3)\n    <module> (x.py:5)\n");
    const got = try thread_frames(arena, input.written());
    try testing.expectStringStartsWith(
        got,
        "Thread 1 (Thread 0x7f (LWP 7) \"sleep\"):\n  #0  0x00007f in f0 () at a.c:0\n",
    );
    try testing.expect(std.mem.find(u8, got, "  #7  0x00007f in f7 () at a.c:7\n" ++
        "  … 2 frames below\nProcess 9: python3 x.py\nThread 9 (idle): \"MainThread\"\n" ++
        "  sleep (x.py:3)\n  <module> (x.py:5)\n") != null);
    try testing.expect(std.mem.find(u8, got, "#8") == null);
    try testing.expect(std.mem.find(u8, got, "LWP 7]") == null);
    try testing.expect(std.mem.find(u8, got, "Python v3") == null);
}

test "proc stacks: the deepest process under a root, the first listed of a level" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const entries = [_]Entry{
        .init(10, 1, "bash"),
        .init(11, 10, "make"),
        .init(12, 10, "cat"),
        .init(13, 11, "cc"),
        .init(14, 11, "ld"),
        .init(20, 1, "other"),
    };
    const found = (try deepest(arena, &entries, 10)).?;
    try testing.expectEqual(13, found.pid);
    try testing.expectEqualStrings("cc", found.name);
    // A root with no children is the deepest itself; a root not listed has none.
    try testing.expectEqualStrings("other", (try deepest(arena, &entries, 20)).?.name);
    try testing.expectEqual(null, try deepest(arena, &entries, 99));
    try testing.expectEqual(null, try deepest(arena, &entries, 1));
}

test "proc stacks: a stat line gives the name and the parent; a zombie is not live" {
    const entry = stat_entry(42, "42 (my (odd) name) S 7 42 42 0 -1\n").?;
    try testing.expectEqual(7, entry.ppid);
    try testing.expectEqualStrings("my (odd) name", entry.name());
    try testing.expectEqual(null, stat_entry(43, "43 (sleep) Z 7 43\n"));
    try testing.expectEqual(null, stat_entry(44, "44 sleep S 7\n"));
}
