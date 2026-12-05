//! Process hardening at the start of every ymir-server process:
//!   - no core files: RLIMIT_CORE 0 (POSIX), so a crash does not write the process memory (keys,
//!     tokens, file text) to disk;
//!   - the loader injection variables (`DYLD_*`, `LD_PRELOAD`, `LD_AUDIT`, `LD_LIBRARY_PATH`)
//!     leave the environment that children inherit: the host, the runners, the agent's commands
//!     and every git call start without them. PATH and every other variable stay;
//!   - macOS release builds: ptrace(PT_DENY_ATTACH), so no debugger attaches. Debug builds skip
//!     it, because a developer attaches a debugger to them.
//! Windows has no core files by default and its loader ignores these names: there only the
//! environment map loses them.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const PosixBlock = std.process.Environ.PosixBlock;

const log = std.log.scoped(.harden);

/// The exact names of the loader injection variables; every `DYLD_` name is one too.
const INJECTION_NAMES = std.StaticStringMap(void).initComptime(.{
    .{"LD_PRELOAD"},
    .{"LD_AUDIT"},
    .{"LD_LIBRARY_PATH"},
});

/// Hardens this process; main calls it first. The result is the Init that the process runs on:
/// `os_init` itself when the environment holds no injection variable, otherwise a copy whose
/// environment and Io lack them. The new Io goes in `threaded`, which main keeps alive and
/// deinits at the end.
pub fn process_harden(
    os_init: std.process.Init,
    threaded: *?std.Io.Threaded,
) Allocator.Error!std.process.Init {
    assert(threaded.* == null);
    limit_core_files();
    if (deny_debugger(builtin.os.tag, builtin.mode)) deny_attach();
    const removed = strip_map(os_init.environ_map);
    // Windows children read the environment from the process block, not from a slice.
    if (comptime builtin.os.tag == .windows) return os_init;
    const block = try strip_block(os_init.arena.allocator(), os_init.minimal.environ.block) orelse {
        assert(removed == 0);
        return os_init;
    };
    threaded.* = .init(os_init.gpa, .{
        .argv0 = .init(os_init.minimal.args),
        .environ = .{ .block = block },
    });
    var init = os_init;
    init.minimal.environ = .{ .block = block };
    init.io = threaded.*.?.io();
    return init;
}

/// Is `name` a loader injection variable that the hardening removes?
pub fn injection_var(name: []const u8) bool {
    if (std.mem.startsWith(u8, name, "DYLD_")) return true;
    return INJECTION_NAMES.has(name);
}

/// The entries of `block` without the injection variables, in order; the strings stay shared
/// with `block`. Null when no entry is one.
pub fn strip_block(arena: Allocator, block: PosixBlock) Allocator.Error!?PosixBlock {
    var kept: usize = 0;
    for (block.slice) |entry| {
        if (!injection_var(entry_name(entry.?))) kept += 1;
    }
    if (kept == block.slice.len) return null;
    const out = try arena.allocSentinel(?[*:0]const u8, kept, null);
    var index: usize = 0;
    for (block.slice) |entry| {
        if (injection_var(entry_name(entry.?))) continue;
        out[index] = entry;
        index += 1;
    }
    assert(index == kept);
    return .{ .slice = out };
}

/// Removes the injection variables from `map`; returns how many it removed.
pub fn strip_map(map: *std.process.Environ.Map) u32 {
    var removed: u32 = 0;
    var index: usize = 0;
    // Each pass removes an entry or moves on: at most `count` passes.
    while (index < map.count()) {
        const name = map.keys()[index];
        if (injection_var(name)) {
            const gone = map.orderedRemove(name);
            assert(gone);
            removed += 1;
        } else index += 1;
    }
    return removed;
}

/// Does this build deny a debugger attach? Only macOS release builds.
pub fn deny_debugger(os: std.Target.Os.Tag, mode: std.builtin.OptimizeMode) bool {
    return os == .macos and mode != .debug;
}

/// The name of a "NAME=value" environment entry.
fn entry_name(entry: [*:0]const u8) []const u8 {
    const text = std.mem.span(entry);
    return text[0 .. std.mem.findScalar(u8, text, '=') orelse text.len];
}

/// RLIMIT_CORE 0, soft and hard: neither this process nor its children write a core file.
fn limit_core_files() void {
    if (comptime builtin.os.tag == .windows) return;
    std.posix.setrlimit(.CORE, .{ .cur = 0, .max = 0 }) catch |err|
        log.debug("core file limit: {t}", .{err});
}

fn deny_attach() void {
    if (comptime builtin.os.tag != .macos) return;
    if (std.c.ptrace(.DENY_ATTACH, 0, null, 0) != 0) log.debug("ptrace deny attach failed", .{});
}

const testing = std.testing;

test "harden: the loader injection variables are stripped, the others are kept" {
    for ([_][]const u8{
        "DYLD_INSERT_LIBRARIES",
        "DYLD_LIBRARY_PATH",
        "DYLD_FRAMEWORK_PATH",
        "LD_PRELOAD",
        "LD_AUDIT",
        "LD_LIBRARY_PATH",
    }) |name| {
        try testing.expect(injection_var(name));
    }
    for ([_][]const u8{
        "PATH",
        "HOME",
        "LD_BIND_NOW",
        "XDYLD_X",
        "MallocLargeCache",
        "LANG",
        "DYLD",
    }) |name| {
        try testing.expect(!injection_var(name));
    }
}

test "harden: the block strip removes the injection entries and keeps the others in order" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const entries =
        [_:null]?[*:0]const u8{
            "PATH=/bin",
            "DYLD_INSERT_LIBRARIES=/x.dylib",
            "HOME=/h",
            "LD_PRELOAD=/y.so",
            "LD_PRELOAD_KEEP=1",
        };
    const stripped = (try strip_block(arena, .{ .slice = &entries })).?;
    try testing.expectEqual(3, stripped.slice.len);
    try testing.expectEqualStrings("PATH=/bin", std.mem.span(stripped.slice[0].?));
    try testing.expectEqualStrings("HOME=/h", std.mem.span(stripped.slice[1].?));
    try testing.expectEqualStrings("LD_PRELOAD_KEEP=1", std.mem.span(stripped.slice[2].?));
    try testing.expectEqual(null, stripped.slice.ptr[stripped.slice.len]);
    // No injection entry: no new block.
    const clean = [_:null]?[*:0]const u8{ "PATH=/bin", "HOME=/h" };
    try testing.expectEqual(null, try strip_block(arena, .{ .slice = &clean }));
}

test "harden: the map strip removes the injection variables and keeps the others" {
    var map: std.process.Environ.Map = .init(testing.allocator);
    defer map.deinit();
    try map.put("PATH", "/bin");
    try map.put("DYLD_YMIR_HARDEN_TEST", "1");
    try map.put("YMIR_HARDEN_KEEP_TEST", "1");
    try map.put("LD_LIBRARY_PATH", "/lib");
    try testing.expectEqual(2, strip_map(&map));
    try testing.expectEqual(2, map.count());
    try testing.expectEqualStrings("/bin", map.get("PATH").?);
    try testing.expectEqualStrings("1", map.get("YMIR_HARDEN_KEEP_TEST").?);
    try testing.expectEqual(null, map.get("DYLD_YMIR_HARDEN_TEST"));
    try testing.expectEqual(0, strip_map(&map));
}

test "harden: only macOS release builds deny a debugger" {
    try testing.expect(deny_debugger(.macos, .fast));
    try testing.expect(deny_debugger(.macos, .safe));
    try testing.expect(deny_debugger(.macos, .small));
    try testing.expect(!deny_debugger(.macos, .debug));
    try testing.expect(!deny_debugger(.linux, .fast));
    try testing.expect(!deny_debugger(.windows, .fast));
}

test "harden: a child started on the hardened Init has no injection variable and no core files" {
    // skip: requires POSIX (not supported on Windows).
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var map: std.process.Environ.Map = .init(testing.allocator);
    defer map.deinit();
    try map.put("PATH", "/usr/bin:/bin");
    try map.put("LD_AUDIT", "/ymir-harden-missing.so");
    try map.put("YMIR_HARDEN_KEEP_TEST", "1");
    const entries = [_:null]?[*:0]const u8{ "PATH=/usr/bin:/bin", "LD_AUDIT=/ymir-harden-missing" ++
        ".so", "YMIR_HARDEN_KEEP_TEST=1" };
    const os_init: std.process.Init = .{
        .minimal = .{
            .environ = .{ .block = .{ .slice = &entries } },
            .args = .{ .vector = &.{} },
        },
        .arena = &arena_state,
        .gpa = testing.allocator,
        .io = testing.io,
        .environ_map = &map,
        .preopens = .empty,
    };
    var threaded: ?std.Io.Threaded = null;
    defer if (threaded) |*t| t.deinit();
    const init = try process_harden(os_init, &threaded);
    try testing.expect(threaded != null);
    try testing.expectEqual(null, map.get("LD_AUDIT"));
    try testing.expectEqual(2, init.minimal.environ.block.slice.len);
    const limits = try std.posix.getrlimit(.CORE);
    try testing.expectEqual(0, limits.cur);
    // An inherited environment: the child gets the Io's block.
    const result = try std.process.run(testing.allocator, init.io, .{ .argv = &.{"/usr/bin/env"} });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    try testing.expect(std.mem.find(u8, result.stdout, "YMIR_HARDEN_KEEP_TEST=1") != null);
    try testing.expect(std.mem.find(u8, result.stdout, "LD_AUDIT") == null);
}
