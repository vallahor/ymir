//! A foreground shell's one-line progress file. It is separate from both output streams.
const std = @import("std");
const builtin = @import("builtin");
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
var process_owner: Owner = .{};
const SWEEP_ENTRIES_MAX = 512;
const CLOSE_ENTRIES_MAX = 64;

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

const Identity = struct { device: u64, inode: u128 };
const Metadata = struct { id: Identity, private: bool, trusted_base: bool };

// All three checks describe the open directory, not a second lookup of its pathname.
fn metadata(dir: Dir) ?Metadata {
    if (WINDOWS) {
        const FileIdInfo = extern struct { volume: u64, id: [16]u8 };
        var info: FileIdInfo = undefined;
        const file_id_info_class = 18;
        if (win32.GetFileInformationByHandleEx(
            dir.handle,
            file_id_info_class,
            &info,
            @sizeOf(FileIdInfo),
        ) == 0) return null;
        // No POSIX ownership proof. Never use this to authorize a stale-owner sweep.
        return .{
            .id = .{ .device = info.volume, .inode = @bitCast(info.id) },
            .private = false,
            .trusted_base = true,
        };
    }
    const id: Identity, const uid: u32, const mode: u32 = if (builtin.os.tag == .linux) blk: {
        const linux = std.os.linux;
        var st: linux.Statx = undefined;
        const mask: linux.STATX = .{ .UID = true, .MODE = true, .INO = true };
        if (std.c.statx(dir.handle, "", linux.AT.EMPTY_PATH, mask, &st) != 0) return null;
        if (!st.mask.UID or !st.mask.MODE or !st.mask.INO) return null;
        break :blk .{ .{
            .device = (@as(u64, st.dev_major) << 32) | st.dev_minor,
            .inode = st.ino,
        }, st.uid, st.mode };
    } else blk: {
        var st: std.c.Stat = undefined;
        if (std.c.fstatat(dir.handle, ".", &st, 0) != 0) return null;
        break :blk .{ .{ .device = @as(u32, @bitCast(st.dev)), .inode = st.ino }, st.uid, st.mode };
    };
    const mine = uid == std.c.getuid();
    return .{
        .id = id,
        .private = mine and mode & 0o077 == 0,
        .trusted_base = (mine or uid == 0) and (mode & 0o022 == 0 or mode & 0o1000 != 0),
    };
}

fn matches(io: Io, parent: Dir, name: []const u8, held: Dir) bool {
    const current = parent.openDir(io, name, .{ .follow_symlinks = false }) catch return false;
    defer current.close(io);
    const a = metadata(current) orelse return false;
    const b = metadata(held) orelse return false;
    return std.meta.eql(a.id, b.id);
}

fn remove_empty(io: Io, parent: Dir, name: []const u8, held: Dir) void {
    if (!matches(io, parent, name, held)) return;
    // rmdir cannot descend into a replacement, even across a last-instant rename.
    parent.deleteDir(io, name) catch |err| std.log.debug("status rmdir: {t}", .{err});
}

fn unlink_leaf(io: Io, dir: Dir, name: []const u8) void {
    dir.deleteFile(io, name) catch |err| std.log.debug("status unlink: {t}", .{err});
}

fn clear_files(io: Io, dir: Dir, remaining: *usize) void {
    var it = dir.iterate();
    while (remaining.* != 0) {
        remaining.* -= 1;
        const entry = (it.next(io) catch return) orelse return;
        if (entry.kind != .directory) unlink_leaf(io, dir, entry.name);
    }
}

fn sweep(io: Io, base: Dir, limit: usize) void {
    if (WINDOWS) return;
    var remaining = limit;
    var it = base.iterate();
    while (remaining != 0) {
        remaining -= 1;
        const entry = (it.next(io) catch return) orelse return;
        if (entry.kind != .directory or !std.mem.startsWith(u8, entry.name, PREFIX)) continue;
        const owner, const suffix = std.mem.cutScalar(u8, entry.name[PREFIX.len..], '-') orelse
            continue;
        if (!uuid_name(suffix) or !dead(std.fmt.parseInt(u32, owner, 10) catch continue)) continue;
        const options: Dir.OpenOptions = .{ .follow_symlinks = false, .iterate = true };
        const dir = base.openDir(io, entry.name, options) catch continue;
        defer dir.close(io);
        if (!(metadata(dir) orelse continue).private) continue;
        var calls = dir.iterate();
        while (remaining != 0) {
            remaining -= 1;
            const child = (calls.next(io) catch break) orelse break;
            if (child.kind != .directory) {
                unlink_leaf(io, dir, child.name);
                continue;
            }
            if (!std.mem.startsWith(u8, child.name, "call-") or !uuid_name(child.name[5..]))
                continue;
            const call = dir.openDir(io, child.name, options) catch continue;
            defer call.close(io);
            if (!(metadata(call) orelse continue).private) continue;
            clear_files(io, call, &remaining);
            remove_empty(io, dir, child.name, call);
        }
        remove_empty(io, base, entry.name, dir);
    }
}

fn uuid_name(name: []const u8) bool {
    if (name.len != 36 or name[14] != '4') return false;
    for (name, 0..) |c, i| switch (i) {
        8, 13, 18, 23 => if (c != '-') return false,
        19 => if (std.mem.findScalar(u8, "89ab", c) == null) return false,
        else => if (!std.ascii.isHex(c)) return false,
    };
    return true;
}

/// Borrowed process-lifetime handles. The string is only for export to the shell.
pub const Owner = struct {
    base: ?Dir = null,
    dir: ?Dir = null,
    path: []const u8 = "",

    fn create(io: Io, temp: []const u8, buffer: []u8) Owner {
        if (!std.fs.path.isAbsolute(temp)) return .{};
        const id = uuid(io) orelse return .{};
        const path = std.mem.print(buffer, "{s}{c}" ++ PREFIX ++ "{d}-{s}", .{
            std.mem.trimEnd(u8, temp, if (WINDOWS) "/\\" else "/"), std.fs.path.sep, pid(), id,
        }) catch return .{};
        const name = std.fs.path.basename(path);
        const base = Dir.cwd().openDir(io, temp, .{ .iterate = true }) catch return .{};
        var keep = false;
        defer if (!keep) base.close(io);
        if (!(metadata(base) orelse return .{}).trusted_base) return .{};
        base.createDir(io, name, DIR_MODE) catch return .{};
        const dir = base.openDir(io, name, .{ .follow_symlinks = false }) catch return .{};
        defer if (!keep) dir.close(io);
        if (!WINDOWS and !(metadata(dir) orelse return .{}).private) return .{};
        if (!matches(io, .cwd(), path, dir)) return .{};
        keep = true;
        return .{ .base = base, .dir = dir, .path = path };
    }
};

pub fn init(io: Io, temp: []const u8) Owner {
    mutex.lockUncancelable(io);
    const stale = if (process_owner.dir) |dir|
        !matches(io, .cwd(), process_owner.path, dir)
    else
        false;
    if (stale) {
        if (process_owner.dir) |dir| dir.close(io);
        if (process_owner.base) |base| base.close(io);
        process_owner = .{};
    }
    const fresh = process_owner.dir == null;
    if (fresh) process_owner = Owner.create(io, temp, &owner_buffer);
    const owner = process_owner;
    mutex.unlock(io);
    if (fresh) if (owner.base) |base| sweep(io, base, SWEEP_ENTRIES_MAX);
    return owner;
}

pub const Call = struct {
    path: []const u8 = "",
    parent: ?Dir = null,
    dir: ?Dir = null,
    last: [LINE_MAX]u8 = undefined,
    last_len: usize = 0,
    next_ns: u64 = 0,

    pub fn open(arena: std.mem.Allocator, io: Io, owner: Owner) error{OutOfMemory}!Call {
        const parent = owner.dir orelse return .{};
        if (!matches(io, .cwd(), owner.path, parent)) return .{};
        const dir_id = uuid(io) orelse return .{};
        const file_id = uuid(io) orelse return .{};
        const folder = try arena.print("call-{s}", .{dir_id});
        const name = try arena.print("status-{s}", .{file_id});
        const path = try std.fs.path.join(arena, &.{ owner.path, folder, name });
        parent.createDir(io, folder, DIR_MODE) catch return .{};
        const dir = parent.openDir(io, folder, .{
            .iterate = true,
            .follow_symlinks = false,
        }) catch return .{};
        var keep = false;
        defer if (!keep) dir.close(io);
        if (!WINDOWS and !(metadata(dir) orelse return .{}).private) return .{};
        if (!matches(io, .cwd(), std.fs.path.dirname(path).?, dir)) return .{};
        const options: Dir.CreateFileOptions = .{ .exclusive = true, .permissions = FILE_MODE };
        const file = dir.createFile(io, name, options) catch {
            remove_empty(io, parent, folder, dir);
            return .{};
        };
        file.close(io);
        keep = true;
        return .{ .path = path, .parent = parent, .dir = dir };
    }

    pub fn close(call: *Call, io: Io) void {
        const dir = call.dir orelse return;
        defer dir.close(io);
        call.dir = null;
        // Always unlink the advertised leaf, even when siblings exceed the cleanup budget.
        unlink_leaf(io, dir, std.fs.path.basename(call.path));
        var remaining: usize = CLOSE_ENTRIES_MAX;
        clear_files(io, dir, &remaining);
        const folder = std.fs.path.basename(std.fs.path.dirname(call.path).?);
        remove_empty(io, call.parent.?, folder, dir);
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
    var call = try Call.open(arena, io, .{ .dir = tmp.dir, .path = base });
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

test "bash tool status: close keeps a swapped owner's sentinel" {
    // skip: requires POSIX (not supported on Windows).
    if (WINDOWS) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var owner_buffer_local: [4096]u8 = undefined;
    const owner = Owner.create(io, base, &owner_buffer_local);
    const held = owner.dir orelse return error.MissingOwner;
    defer held.close(io);
    defer owner.base.?.close(io);
    var call = try Call.open(arena, io, owner);
    defer call.close(io);
    const folder = std.fs.path.dirname(call.path) orelse return error.MissingCall;
    try tmp.dir.rename(std.fs.path.basename(owner.path), tmp.dir, "original", io);
    try Dir.cwd().createDirPath(io, folder);
    try Dir.cwd().writeFile(io, .{ .sub_path = call.path, .data = "replacement" });
    const refused = try Call.open(arena, io, owner);
    try std.testing.expect(refused.dir == null);
    call.close(io);
    const contents = try Dir.cwd().readFileAlloc(io, call.path, arena, .limited(32));
    try std.testing.expectEqualStrings("replacement", contents);
    const original = try std.fs.path.join(arena, &.{ "original", std.fs.path.basename(folder) });
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, original, .{}));
}

test "bash tool status: sweep removes only private directories of dead owners" {
    // skip: requires POSIX (not supported on Windows).
    if (WINDOWS) return error.SkipZigTest;
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.openDir(io, ".", .{ .iterate = true });
    defer base.close(io);
    const suffix = "9e54dc9e-777d-4305-a962-57017c8879f5";
    const gone = PREFIX ++ "2147483647-" ++ suffix;
    const unknown = PREFIX ++ "not-a-pid";
    const shared = PREFIX ++ "2147483647-40c6a75f-2333-4fc3-a979-2f8a816986af";
    var buffer: [80]u8 = undefined;
    const live = try std.mem.print(&buffer, PREFIX ++ "{d}-{s}", .{ pid(), suffix });
    for ([_][]const u8{ gone, live, unknown, shared }) |name|
        try tmp.dir.createDir(io, name, DIR_MODE);
    try tmp.dir.setFilePermissions(io, shared, .fromMode(0o755), .{});
    const call = gone ++ "/call-" ++ suffix;
    const leftover = call ++ "/status.leftover";
    try tmp.dir.createDir(io, call, DIR_MODE);
    try tmp.dir.writeFile(io, .{ .sub_path = leftover, .data = "late" });
    // With one entry left even the first candidate cannot consume a subtree of work.
    sweep(io, base, 1);
    try tmp.dir.access(io, leftover, .{});
    sweep(io, base, SWEEP_ENTRIES_MAX);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, gone, .{}));
    for ([_][]const u8{ live, unknown, shared }) |name| try tmp.dir.access(io, name, .{});
}

// no reference test: grep for prior owner directory in a0301b53d src/ returned no match; Zig status dir recovery
test "bash tool status: init recovers after a prior owner directory is removed" {
    // skip: requires POSIX (not supported on Windows).
    if (WINDOWS) return error.SkipZigTest;
    const testing = std.testing;
    const io = testing.io;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();

    mutex.lockUncancelable(io);
    const saved_owner = process_owner;
    const saved_buffer = owner_buffer;
    process_owner = .{};
    mutex.unlock(io);
    defer {
        mutex.lockUncancelable(io);
        if (process_owner.dir) |dir| dir.close(io);
        if (process_owner.base) |base| base.close(io);
        owner_buffer = saved_buffer;
        process_owner = saved_owner;
        mutex.unlock(io);
    }

    var first_tmp = testing.tmpDir(.{});
    var first_cleaned = false;
    defer if (!first_cleaned) first_tmp.cleanup();
    const first_base = try first_tmp.dir.realPathFileAlloc(io, ".", arena);
    const first = init(io, first_base);
    try testing.expect(first.dir != null);
    try testing.expect(std.mem.startsWith(u8, first.path, first_base));
    const first_path = try arena.dupe(u8, first.path);

    first_tmp.cleanup();
    first_cleaned = true;
    const stale_call = try Call.open(arena, io, first);
    try testing.expect(stale_call.dir == null);

    var second_tmp = testing.tmpDir(.{});
    defer second_tmp.cleanup();
    const second_base = try second_tmp.dir.realPathFileAlloc(io, ".", arena);
    const recovered = init(io, second_base);
    try testing.expect(recovered.dir != null);
    try testing.expect(std.mem.startsWith(u8, recovered.path, second_base));
    try testing.expect(!std.mem.eql(u8, first_path, recovered.path));

    var call = try Call.open(arena, io, recovered);
    defer call.close(io);
    try testing.expect(call.dir != null);
    try testing.expect(call.path.len > 0);
}
