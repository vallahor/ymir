//! A foreground shell's one-line progress file. It is separate from both output streams.
const std = @import("std");
const builtin = @import("builtin");
const private = @import("../store/private.zig");
const win32 = @import("../loop/win32.zig");
const Io = std.Io;
const Dir = Io.Dir;
const WINDOWS = builtin.os.tag == .windows;
const PREFIX = "ymir-tool-status-";
const DIR_MODE: Io.File.Permissions = if (WINDOWS) .default_dir else .fromMode(0o700);
const FILE_MODE: Io.File.Permissions = if (WINDOWS) .default_file else .fromMode(0o600);
const LINE_MAX = 2048;
const PERIOD_NS = 200 * std.time.ns_per_ms;

var mutex: Io.Mutex = .init;
var owner_buffer: [4096]u8 = undefined;
var owner_path: []const u8 = "";

pub const Observer = struct {
    context: *anyopaque,
    publish: *const fn (*anyopaque, []const u8) void,
};

fn uuid(io: Io) ?[36]u8 {
    var bytes: [16]u8 = undefined;
    io.randomSecure(&bytes) catch return null;
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    const hex = std.fmt.bytesToHex(bytes, .lower);
    return (hex[0..8].* ++ "-" ++ hex[8..12].* ++ "-" ++ hex[12..16].* ++ "-" ++
        hex[16..20].* ++ "-" ++ hex[20..32].*).*;
}

fn pid() u32 {
    return if (WINDOWS) std.os.windows.GetCurrentProcessId() else @intCast(std.c.getpid());
}

fn dead(number: u32) bool {
    if (number == 0 or number > std.math.maxInt(i32)) return false;
    if (WINDOWS) {
        const handle = win32.OpenProcess(win32.PROCESS_QUERY_LIMITED_INFORMATION, 0, number) orelse
            return win32.GetLastError() == 87; // ERROR_INVALID_PARAMETER, not access denied.
        defer _ = win32.CloseHandle(handle);
        var code: u32 = 0;
        return win32.GetExitCodeProcess(handle, &code) != 0 and code != 259;
    }
    return std.c.errno(std.c.kill(@intCast(number), @fromBackingInt(0))) == .SRCH;
}

fn remove(dir: Dir, io: Io, name: []const u8) void {
    dir.deleteTree(io, name) catch |err| std.log.debug("status cleanup: {t}", .{err});
}

fn sweep(io: Io, base: []const u8) void {
    var dir = Dir.cwd().openDir(io, base, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch return) |entry| {
        if (entry.kind != .directory or !std.mem.startsWith(u8, entry.name, PREFIX)) continue;
        const owner, _ = std.mem.cutScalar(u8, entry.name[PREFIX.len..], '-') orelse continue;
        if (!dead(std.fmt.parseInt(u32, owner, 10) catch continue)) continue;
        if (!WINDOWS) {
            var buffer: [std.fs.max_path_bytes]u8 = undefined;
            const path = std.mem.printSentinel(&buffer, "{s}/{s}", .{ base, entry.name }, 0) catch
                continue;
            if (!private.own_closed_folder(path)) continue;
        }
        remove(dir, io, entry.name);
    }
}

/// One private owner folder for the process, including its warm and fresh shells.
pub fn init(io: Io, temp: []const u8) []const u8 {
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    if (owner_path.len != 0) return owner_path;
    if (!std.fs.path.isAbsolute(temp)) return "";
    sweep(io, temp);
    const id = uuid(io) orelse return "";
    const base = std.mem.trimEnd(u8, temp, if (WINDOWS) "/\\" else "/");
    const path = std.mem.print(&owner_buffer, "{s}{c}" ++ PREFIX ++ "{d}-{s}", .{
        base, std.fs.path.sep, pid(), id,
    }) catch return "";
    Dir.cwd().createDir(io, path, DIR_MODE) catch return "";
    owner_path = path;
    return path;
}

pub const Call = struct {
    path: []const u8 = "",
    dir: ?Dir = null,
    last: [LINE_MAX]u8 = undefined,
    last_len: usize = 0,
    next_ns: u64 = 0,

    pub fn open(arena: std.mem.Allocator, io: Io, owner: []const u8) error{OutOfMemory}!Call {
        if (owner.len == 0) return .{};
        const dir_id = uuid(io) orelse return .{};
        const file_id = uuid(io) orelse return .{};
        const folder = try arena.print("{s}{c}call-{s}", .{ owner, std.fs.path.sep, dir_id });
        const name = try arena.print("status-{s}", .{file_id});
        const path = try std.fs.path.join(arena, &.{ folder, name });
        Dir.cwd().createDir(io, folder, DIR_MODE) catch return .{};
        var dir = Dir.cwd().openDir(io, folder, .{ .follow_symlinks = false }) catch {
            remove(.cwd(), io, folder);
            return .{};
        };
        const options: Dir.CreateFileOptions = .{ .exclusive = true, .permissions = FILE_MODE };
        const file = dir.createFile(io, name, options) catch {
            dir.close(io);
            remove(.cwd(), io, folder);
            return .{};
        };
        file.close(io);
        return .{ .path = path, .dir = dir };
    }

    pub fn close(call: *Call, io: Io) void {
        if (call.dir) |dir| {
            dir.close(io);
            remove(.cwd(), io, std.fs.path.dirname(call.path).?);
            call.dir = null;
        }
    }

    /// Reopen the name for each read: a writer can replace its file with a rename.
    pub fn poll(call: *Call, io: Io, now_ns: u64, observer: Observer) void {
        const dir = call.dir orelse return;
        if (now_ns < call.next_ns) return;
        call.next_ns = now_ns +| PERIOD_NS;
        const name = std.fs.path.basename(call.path);
        const file = @import("../search/confine.zig").open_regular(io, dir, name) catch return;
        defer file.close(io);
        const stat = file.stat(io) catch return;
        if (stat.kind != .file or stat.nlink != 1) return;
        var buffer: [LINE_MAX]u8 = undefined;
        const n = file.readPositional(io, &.{&buffer}, 0) catch return;
        const trimmed = std.mem.trim(u8, buffer[0..n], " \t\r\n\x0b\x0c");
        const line = trimmed[0 .. std.mem.findScalar(u8, trimmed, '\n') orelse trimmed.len];
        if (line.len == 0 or std.mem.eql(u8, line, call.last[0..call.last_len])) return;
        @memcpy(call.last[0..line.len], line);
        call.last_len = line.len;
        observer.publish(observer.context, line);
    }
};

test "bash tool status: poll sends only a changed first line, at most 2048 bytes each 200 ms" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var call = try Call.open(arena, io, base);
    defer call.close(io);
    try testing.expect(call.path.len > 0);
    const Seen = struct {
        count: u32 = 0,
        len: usize = 0,
        bytes: [LINE_MAX]u8 = undefined,

        fn receive(context: *anyopaque, line: []const u8) void {
            const seen: *@This() = @ptrCast(@alignCast(context));
            @memcpy(seen.bytes[0..line.len], line);
            seen.len = line.len;
            seen.count += 1;
        }
    };
    var seen: Seen = .{};
    const observer: Observer = .{ .context = &seen, .publish = Seen.receive };
    try Dir.cwd().writeFile(io, .{ .sub_path = call.path, .data = "  first\nsecond\n" });
    call.poll(io, 0, observer);
    try testing.expectEqualStrings("first", seen.bytes[0..seen.len]);
    call.poll(io, PERIOD_NS, observer);
    try testing.expectEqual(1, seen.count);
    try Dir.cwd().writeFile(io, .{ .sub_path = call.path, .data = " \t\r\n" });
    call.poll(io, 2 * PERIOD_NS, observer);
    const long: [LINE_MAX + 1]u8 = @splat('x');
    try Dir.cwd().writeFile(io, .{ .sub_path = call.path, .data = &long });
    call.poll(io, 3 * PERIOD_NS - 1, observer);
    try testing.expectEqual(1, seen.count);
    call.poll(io, 3 * PERIOD_NS, observer);
    try testing.expectEqual(2, seen.count);
    try testing.expectEqualStrings(long[0..LINE_MAX], seen.bytes[0..seen.len]);
}

test "bash tool status: sweep removes only private directories of dead owners" {
    if (WINDOWS) return error.SkipZigTest;
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(base);
    const gone = PREFIX ++ "2147483647-dead";
    const unknown = PREFIX ++ "not-a-pid";
    const shared = PREFIX ++ "2147483647-shared";
    var buffer: [80]u8 = undefined;
    const live = try std.mem.print(&buffer, PREFIX ++ "{d}-live", .{pid()});
    for ([_][]const u8{ gone, live, unknown, shared }) |name|
        try tmp.dir.createDir(io, name, DIR_MODE);
    try tmp.dir.setFilePermissions(io, shared, .fromMode(0o755), .{});
    try tmp.dir.writeFile(io, .{ .sub_path = gone ++ "/status.leftover", .data = "late" });
    sweep(io, base);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, gone, .{}));
    for ([_][]const u8{ live, unknown, shared }) |name| try tmp.dir.access(io, name, .{});
}
