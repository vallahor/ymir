//! The engine-free core of Lua's io and os for the script library: the run's files, their
//! buffers and rules, and the effects on the file system through `std.Io` (with the user's
//! rights, on every OS).
//!
//! - A file opened with r, r+, a or a+ is read whole at open.
//! - A file opened for writing is a buffer, stored whole at close, flush or the end of the run,
//!   only when a write changed it or a and a+ create it. w truncates at that store, not at open.
//! - a and a+ add their bytes to the file as it is at the store; r+ refuses to store when the
//!   file changed since open.
//! - seek moves in the buffer; positions past `FILE_MAX` fail. io.tmpfile is never stored.
//! - stdin is empty. stdout and stderr are the engine's (io_lib.zig).
//! - With `Io.effects` (codemode) each effect is a host tool call after the capability check
//!   of its path, command or name; io.popen gives a pipe that holds the command's text.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const os_date = @import("os_date.zig");

pub const ENOENT: i64 = 2; // no such file (the third result of a failed io.open)
pub const EBADF: i64 = 9; // a file not open for this
pub const EACCES: i64 = 13; // refused
pub const EINVAL: i64 = 22; // an invalid seek
pub const EFBIG: i64 = 27; // past FILE_MAX
pub const ESPIPE: i64 = 29; // seek of a stream
/// The largest position a seek or write reaches in a buffer (IO_FILE_MAX).
pub const FILE_MAX: usize = 64 * 1024 * 1024;
/// Three standard streams and the file slots in use at once.
const FILE_HANDLES_MAX = 256;
/// A run may keep this many path, original and buffer bytes in open files.
const FILE_BYTES_MAX = 256 << 20;
const BYTE_LIMIT: Fail = .{ .msg = "io: file byte limit reached", .errno = EFBIG };
/// Each Lua file table keeps its identity, even when its core slot is reused.
const FILE_IDENTITIES_MAX = 1 << 24;
const HANDLE_LIMIT: Fail = .{ .msg = "io: file handle limit reached", .errno = 24 };
/// L_MAXLENNUM: the longest numeral read with "n".
pub const READ_NUMBER_MAX: usize = 200;

pub const CHANGED_LINE = "the file changed since io.open (another write came in between); " ++
    "writing this buffer would lose that change: open it again";
pub const STD_CLOSE_LINE = "cannot close standard file";
pub const BAD_FD_LINE = "Bad file descriptor";
pub const BINARY_LINE = "the content is not valid UTF-8, and codemode writes files through " ++
    "the write tool, which carries text only; write binary data with bash (printf, base64 -d)";

pub const Kind = enum(u8) { disk, stdin, stdout, stderr, pipe };

/// A file's index in `Io.files`.
pub const FileId = enum(u32) { _ };

/// One file (Io_File). A small record read and changed whole by one call: an array of structs.
pub const File = struct {
    kind: Kind,
    path: []const u8 = "",
    data: std.ArrayList(u8) = .empty, // disk: the contents
    pos: usize = 0,
    readable: bool = false,
    writable: bool = false,
    appends: bool = false,
    dirty: bool = false, // the buffer differs from the file
    closed: bool = false,
    memory: bool = false, // io.tmpfile: never stored
    same: bool = false, // r+: the file must still be orig at a store
    added: std.ArrayList(u8) = .empty, // a, a+: the bytes written since the last store
    orig: []const u8 = "", // r+: the file as read at open (or as last stored)
    code: i64 = 0, // pipe: the command's exit code
};

/// One run's files, the defaults and stdout's unfinished line. Everything is in the run arena.
pub const Io = struct {
    /// The process's I/O: every file system effect goes through it.
    sys: std.Io = undefined,
    /// The process's environment (os.getenv, os.tmpname).
    env: ?*const std.process.Environ.Map = null,
    /// The host's tools in place of `sys` (codemode), or null.
    effects: ?Effects = null,
    identities: u32 = 0,
    file_bytes_left: u32 = FILE_BYTES_MAX,
    gpa: Allocator = undefined,
    files: std.ArrayList(File) = .empty,
    open: std.ArrayList(FileId) = .empty, // disk files stored at the end, in open order
    stdin: FileId = undefined,
    stdout: FileId = undefined,
    stderr: FileId = undefined,
    input: FileId = undefined,
    output: FileId = undefined,
    line: std.ArrayList(u8) = .empty, // stdout's unfinished line
    tmp_count: u32 = 0,

    fn take_bytes(io: *Io, n: usize) bool {
        if (n > io.file_bytes_left) return false;
        io.file_bytes_left -= @intCast(n);
        return true;
    }

    fn release(io: *Io, f: *File) void {
        const bytes = f.path.len + f.orig.len + f.data.capacity + f.added.capacity;
        io.file_bytes_left += @intCast(bytes);
        io.gpa.free(f.path);
        io.gpa.free(f.orig);
        f.data.deinit(io.gpa);
        f.added.deinit(io.gpa);
        f.* = .{ .kind = f.kind, .closed = true };
    }

    /// Release buffers without storing dirty files when the evaluator goes away.
    pub fn deinit_files(io: *Io) void {
        for (io.files.items) |*f| if (!f.closed) io.release(f);
    }

    fn next_slot(io: *const Io) ?FileId {
        if (io.identities >= FILE_IDENTITIES_MAX) return null;
        for (io.files.items, 0..) |file, i| {
            if (!file.closed) continue;
            const id: FileId = @fromBackingInt(@as(u32, @intCast(i)));
            // A closed default must still return its original table.
            if (id != io.input and id != io.output) return id;
        }
        if (io.files.items.len == FILE_HANDLES_MAX) return null;
        return @fromBackingInt(@as(u32, @intCast(io.files.items.len)));
    }

    /// The file of id. The pointer lives until the next `add`.
    pub fn get(io: *Io, id: FileId) *File {
        return &io.files.items[@backingInt(id)];
    }
};

/// A failure as io gives it: nil, the message, errno.
pub const Fail = struct { msg: []const u8, errno: i64 };

pub fn init(io: *Io, arena: Allocator) Allocator.Error!void {
    assert(io.files.items.len == 0);
    io.stdin = try add(io, arena, .{ .kind = .stdin, .readable = true }, "");
    io.stdout = try add(io, arena, .{ .kind = .stdout, .writable = true }, "");
    io.stderr = try add(io, arena, .{ .kind = .stderr, .writable = true }, "");
    io.input = io.stdin;
    io.output = io.stdout;
}

/// A new file, its path and data copied: its id.
fn add(io: *Io, arena: Allocator, f: File, data: []const u8) Allocator.Error!FileId {
    const id = io.next_slot().?;
    var nf = f;
    nf.path = try io.gpa.dupe(u8, f.path);
    errdefer io.gpa.free(nf.path);
    nf.orig = try io.gpa.dupe(u8, f.orig);
    errdefer io.gpa.free(nf.orig);
    nf.data = .empty;
    try nf.data.ensureTotalCapacityPrecise(io.gpa, data.len);
    errdefer nf.data.deinit(io.gpa);
    nf.data.appendSliceAssumeCapacity(data);
    if (@backingInt(id) == io.files.items.len) {
        try io.files.append(arena, nf);
    } else io.files.items[@backingInt(id)] = nf;
    io.identities += 1;
    return id;
}

/// io_fail: a failed load's text as io's message and errno.
pub fn fail_of(arena: Allocator, path: []const u8, text: []const u8) Allocator.Error!Fail {
    const low = try std.ascii.allocLowerString(arena, text);
    for ([_][]const u8{ "not_exist", "no such file", "not exist" }) |w| {
        if (std.mem.find(u8, low, w) != null) {
            return .{
                .msg = try arena.print("{s}: No such file or directory", .{path}),
                .errno = ENOENT,
            };
        }
    }
    const t = std.mem.trim(u8, text, " \t\r\n");
    return .{ .msg = try arena.print("{s}: {s}", .{ path, t }), .errno = EACCES };
}

/// Lua's l_checkmode: [rwa]%+?b*
pub fn mode_ok(mode: []const u8) bool {
    if (mode.len == 0 or std.mem.findScalar(u8, "rwa", mode[0]) == null) return false;
    var rest = mode[1..];
    if (rest.len > 0 and rest[0] == '+') rest = rest[1..];
    for (rest) |ch| if (ch != 'b') return false;
    return true;
}

pub const Loaded = union(enum) { data: []const u8, fail: []const u8 };

/// What a capability check is about: a path (read, write), a command (process) or a name (env).
pub const CapOp = enum { read, write, process, env };

/// A command's text and exit code.
pub const Ran = struct { text: []const u8, code: i64 };

/// The file effects of a run whose files go through the host's tools (codemode): each one is a
/// tool call that the run's calls list shows. Null in `Io.effects`: the effects go through `sys`.
pub const Effects = struct {
    context: *anyopaque,
    vtable: *const VTable,

    /// A tool call can end the run (stop, a raised failure): the evaluator's errors.
    pub const Error = error{ LuaError, OutOfMemory, WriteFailed };

    pub const VTable = struct {
        /// path's exact bytes through the read tool, or the tool's failure text.
        load: *const fn (context: *anyopaque, arena: Allocator, path: []const u8) Error!Loaded,
        /// content written whole by the write tool: "" done, else the tool's failure text.
        store: *const fn (
            context: *anyopaque,
            arena: Allocator,
            path: []const u8,
            content: []const u8,
        ) Error![]const u8,
        /// The capability check of op on arg: "" allowed, else the refusal line.
        cap: *const fn (
            context: *anyopaque,
            arena: Allocator,
            op: CapOp,
            arg: []const u8,
        ) Error![]const u8,
        /// command run by the bash tool: its text and exit code.
        process: *const fn (context: *anyopaque, arena: Allocator, command: []const u8) Error!Ran,
        /// remove(3) of path (checked): null done, else the failure.
        remove: *const fn (context: *anyopaque, arena: Allocator, path: []const u8) Error!?Fail,
        /// rename(2) of from to to (both checked): null done, else the failure.
        rename: *const fn (
            context: *anyopaque,
            arena: Allocator,
            from: []const u8,
            to: []const u8,
        ) Error!?Fail,
        /// The runner process value; null when unset or empty.
        getenv: *const fn (
            context: *anyopaque,
            arena: Allocator,
            name: []const u8,
        ) Error!?[]const u8,
    };

    pub fn load(effects: Effects, arena: Allocator, path: []const u8) Error!Loaded {
        return effects.vtable.load(effects.context, arena, path);
    }
};

/// io_cap: "" allowed, else the refusal line without its line feed. With no effects the
/// script library runs with the user's rights: nothing to check.
pub fn cap(io: *const Io, arena: Allocator, op: CapOp, arg: []const u8) Effects.Error![]const u8 {
    const fx = io.effects orelse return "";
    return std.mem.trimEnd(u8, try fx.vtable.cap(fx.context, arena, op, arg), "\n");
}

/// The failure of a refused path: "path: line", EACCES.
fn refused(arena: Allocator, path: []const u8, line: []const u8) Allocator.Error!Fail {
    return .{ .msg = try arena.print("{s}: {s}", .{ path, line }), .errno = EACCES };
}

/// path's bytes through the effects, else through `sys`.
fn fetch(io: *const Io, arena: Allocator, path: []const u8) Effects.Error!Loaded {
    if (io.effects) |fx| return fx.load(arena, path);
    return load(io, arena, path);
}

/// Path's exact bytes (at most FILE_MAX), or why not.
pub fn load(io: *const Io, arena: Allocator, path: []const u8) Allocator.Error!Loaded {
    const data = std.Io.Dir.cwd().readFileAlloc(
        io.sys,
        path,
        arena,
        .limited(FILE_MAX + 1),
    ) catch |e| return .{ .fail = switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => try arena.print("no such file: {s}", .{path}),
        error.IsDir => try arena.print("{s}: Is a directory", .{path}),
        error.StreamTooLong => try arena.print("{s}: over {d} bytes", .{ path, FILE_MAX }),
        else => try arena.print("{s}: {s}", .{ path, @errorName(e) }),
    } };
    return .{ .data = data };
}

/// content stored whole at path; "" done, else why not.
fn save(
    io: *const Io,
    arena: Allocator,
    path: []const u8,
    content: []const u8,
) Allocator.Error![]const u8 {
    std.Io.Dir.cwd().writeFile(io.sys, .{ .sub_path = path, .data = content }) catch |e| {
        return arena.print("{s}: cannot write: {s}", .{ path, @errorName(e) });
    };
    return "";
}

pub const Opened = union(enum) { file: FileId, fail: Fail };

/// io_open_file: io.open(path, mode) with a valid mode.
pub fn open_file(
    io: *Io,
    arena: Allocator,
    path: []const u8,
    mode: []const u8,
) Effects.Error!Opened {
    assert(mode_ok(mode));
    if (io.next_slot() == null) return .{ .fail = HANDLE_LIMIT };
    const plus = mode.len > 1 and mode[1] == '+';
    const m = mode[0];
    var f: File = .{
        .kind = .disk,
        .path = path,
        .readable = m == 'r' or plus,
        .writable = m != 'r' or plus,
        .appends = m == 'a',
    };
    if (m != 'w') {
        const line = try cap(io, arena, .read, path);
        if (line.len > 0) return .{ .fail = try refused(arena, path, line) };
    }
    if (f.writable) {
        const line = try cap(io, arena, .write, path);
        if (line.len > 0) return .{ .fail = try refused(arena, path, line) };
    }
    // w truncates and a creates: stored at close even with no write; r+ and an existing file only
    // after a write
    f.dirty = m != 'r';
    var scratch: std.heap.ArenaAllocator = .init(io.gpa);
    defer scratch.deinit();
    var data: []const u8 = "";
    if (m != 'w') {
        switch (try fetch(io, scratch.allocator(), path)) {
            .fail => |text| {
                const fl = try fail_of(arena, path, text);
                if (m == 'r' or fl.errno != ENOENT) return .{ .fail = fl };
            },
            .data => |d| {
                data = d;
                f.dirty = false;
                f.same = m == 'r' and plus;
                if (f.same) f.orig = d;
            },
        }
    }
    if (!io.take_bytes(path.len +| data.len +| f.orig.len)) return .{ .fail = BYTE_LIMIT };
    const id = try add(io, arena, f, data);
    try io.open.append(arena, id);
    return .{ .file = id };
}

/// io_store: a disk file's buffer stored; "" done, else why not. Append modes add their bytes to
/// the file as it is now; r+ refuses when the file changed since open.
pub fn store(io: *Io, arena: Allocator, f: *File) Effects.Error![]const u8 {
    if (f.memory) {
        f.dirty = false;
        return "";
    }
    const line = try cap(io, arena, .write, f.path);
    if (line.len > 0) return line;
    var scratch: std.heap.ArenaAllocator = .init(io.gpa);
    defer scratch.deinit();
    var content: []const u8 = f.data.items;
    if (f.appends) {
        var cur: []const u8 = "";
        switch (try fetch(io, scratch.allocator(), f.path)) {
            .fail => |text| {
                const fl = try fail_of(arena, f.path, text);
                if (fl.errno != ENOENT) return fl.msg;
            },
            .data => |d| cur = d,
        }
        const size = cur.len +| f.added.items.len;
        if (!try reserve(io, &f.data, size)) return BYTE_LIMIT.msg;
        content = try std.mem.concat(scratch.allocator(), u8, &.{ cur, f.added.items });
    } else if (f.same) {
        switch (try fetch(io, scratch.allocator(), f.path)) {
            .fail => return CHANGED_LINE,
            .data => |d| {
                if (!std.mem.eql(u8, d, f.orig)) return CHANGED_LINE;
            },
        }
    }
    if (f.same and content.len > io.file_bytes_left + f.orig.len) return BYTE_LIMIT.msg;
    const fail = if (io.effects) |fx| written: {
        // The write tool carries text: other bytes are refused, never changed.
        if (!std.unicode.utf8ValidateSlice(content)) return BINARY_LINE;
        const text = try fx.vtable.store(fx.context, arena, f.path, content);
        break :written std.mem.trim(u8, text, " \t\r\n");
    } else try save(io, arena, f.path, content);
    if (fail.len > 0) return fail;
    f.dirty = false;
    if (f.appends) {
        f.data.clearRetainingCapacity();
        f.data.appendSliceAssumeCapacity(content);
        f.added.clearRetainingCapacity();
    } else if (f.same) {
        const next = try io.gpa.dupe(u8, content);
        io.file_bytes_left += @intCast(f.orig.len);
        io.file_bytes_left -= @intCast(next.len);
        io.gpa.free(f.orig);
        f.orig = next;
    }
    return "";
}

/// io_writable: g_write's check before its values; null when f takes writes.
pub fn writable(f: *const File) ?Fail {
    if (!f.writable or f.kind == .stdin or f.kind == .pipe) {
        return .{ .msg = BAD_FD_LINE, .errno = EBADF };
    }
    return null;
}

/// io_readable: g_read's check before its formats.
pub fn readable(f: *const File) ?Fail {
    if (!f.readable) return .{ .msg = BAD_FD_LINE, .errno = EBADF };
    return null;
}

/// The replacement frees the old buffer. Count only the increase in capacity.
fn reserve(
    io: *Io,
    list: *std.ArrayList(u8),
    size: usize,
) Allocator.Error!bool {
    if (size <= list.capacity) return true;
    const available = list.capacity + io.file_bytes_left;
    const capacity = @min(std.ArrayList(u8).growCapacity(size), available);
    if (size > capacity) return false;
    const increase = capacity - list.capacity;
    try list.ensureTotalCapacityPrecise(io.gpa, capacity);
    io.file_bytes_left -= @intCast(increase);
    return true;
}

/// io_write_one for a disk file: s into the buffer at the position.
pub fn write_disk(io: *Io, f: *File, s: []const u8) Allocator.Error!?Fail {
    assert(f.kind == .disk);
    if (f.appends) f.pos = f.data.items.len;
    if (f.pos + s.len > @max(FILE_MAX, f.data.items.len)) return .{
        .msg = "File too large",
        .errno = EFBIG,
    };
    if (!try reserve(io, &f.data, f.pos + s.len)) return BYTE_LIMIT;
    if (f.appends) {
        if (!try reserve(io, &f.added, f.added.items.len + s.len)) return BYTE_LIMIT;
        f.added.appendSliceAssumeCapacity(s);
    }
    // a seek past the end leaves a gap the write fills with zeros
    if (f.pos > f.data.items.len) try f.data.appendNTimes(io.gpa, 0, f.pos - f.data.items.len);
    const n = @min(s.len, f.data.items.len - f.pos);
    @memcpy(f.data.items[f.pos..][0..n], s[0..n]);
    f.data.appendSliceAssumeCapacity(s[n..]);
    f.pos += s.len;
    f.dirty = true;
    return null;
}

pub const Format = enum(u8) { count, number, line, line_keep, all };

/// io_format_of: a read format string ("*" allowed before it); null: invalid.
pub fn format_of(s: []const u8) ?Format {
    const p = if (s.len > 0 and s[0] == '*') s[1..] else s;
    if (p.len == 0) return null;
    return switch (p[0]) {
        'n' => .number,
        'l' => .line,
        'L' => .line_keep,
        'a' => .all,
        else => null,
    };
}

/// What one format read: nothing (nil), bytes of the buffer (copy them before the next write),
/// or a numeral to convert as tonumber does.
pub const Read = union(enum) { nil, text: []const u8, numeral: []const u8 };

/// io_read_one: one format of g_read from f's position (n: the count of .count).
pub fn read_one(f: *File, format: Format, n: i64) Read {
    const empty = f.kind == .stdin or f.pos >= f.data.items.len;
    switch (format) {
        .count => {
            if (n == 0) return if (empty) .nil else .{ .text = "" };
            if (empty) return .nil;
            // a negative count reads the rest (C's size_t); the end saturates at the buffer's
            const left = f.data.items.len - f.pos;
            const want: usize = if (n > 0) @intCast(@min(n, @as(i64, @intCast(left)))) else left;
            const r = f.data.items[f.pos..][0..want];
            f.pos += want;
            return .{ .text = r };
        },
        .number => {
            if (empty) return .nil;
            return .{ .numeral = read_number(f) };
        },
        .line, .line_keep => {
            if (empty) return .nil;
            return .{ .text = read_line(f, format == .line_keep) };
        },
        .all => {
            if (empty) return .{ .text = "" };
            const r = f.data.items[f.pos..];
            f.pos = f.data.items.len;
            return .{ .text = r };
        },
    }
}

fn is_space(c: u8) bool {
    return c == ' ' or (c >= '\t' and c <= '\r');
}

/// io_read_number: a numeral's bytes from f's position (l_getn, best effort).
fn read_number(f: *File) []const u8 {
    const d = f.data.items;
    var i = f.pos;
    while (i < d.len and is_space(d[i])) i += 1;
    const start = i;
    if (i < d.len and (d[i] == '+' or d[i] == '-')) i += 1;
    const hex = i + 1 < d.len and d[i] == '0' and (d[i + 1] == 'x' or d[i + 1] == 'X');
    if (hex) i += 2;
    const exp: u8 = if (hex) 'p' else 'e';
    while (i < d.len and i - start < READ_NUMBER_MAX) {
        const ch = d[i] | 0x20; // ASCII lower-case bit
        const digit = (d[i] >= '0' and d[i] <= '9') or (hex and ch >= 'a' and ch <= 'f');
        if (digit or d[i] == '.') {
            i += 1;
            continue;
        }
        if (ch == exp) {
            i += 1;
            if (i < d.len and (d[i] == '+' or d[i] == '-')) i += 1;
            continue;
        }
        break;
    }
    f.pos = i;
    return d[start..i];
}

/// io_read_line: one line from f's position (not at its end); keep: with its newline.
fn read_line(f: *File, keep: bool) []const u8 {
    assert(f.pos < f.data.items.len);
    const rest = f.data.items[f.pos..];
    const nl = std.mem.findScalar(u8, rest, '\n') orelse {
        f.pos = f.data.items.len;
        return rest;
    };
    f.pos += nl + 1;
    return if (keep) rest[0 .. nl + 1] else rest[0..nl];
}

/// A pipe's close gives the command's exit code.
pub const Closed = union(enum) { done, standard, pipe: i64, err: []const u8 };

/// io_close: a disk file is stored when it changed (err: a failed store, to raise). ending: the
/// end of the run closes it.
pub fn close(io: *Io, arena: Allocator, id: FileId, ending: bool) Effects.Error!Closed {
    const f = io.get(id);
    switch (f.kind) {
        .stdin, .stdout, .stderr => return .standard,
        .pipe => {
            defer io.release(f);
            return .{ .pipe = f.code };
        },
        .disk => {},
    }
    var fail: []const u8 = "";
    if (f.dirty) fail = try store(io, arena, f);
    defer io.release(f);
    for (io.open.items, 0..) |x, i| {
        if (x == id) {
            _ = io.open.orderedRemove(i);
            break;
        }
    }
    if (fail.len > 0) {
        if (ending) return .{
            .err = try arena.print(
                "io: {s} was not written at the end of the script: {s}",
                .{ f.path, fail },
            ),
        };
        return .{ .err = try arena.print("io: {s} was not written: {s}", .{ f.path, fail }) };
    }
    return .done;
}

/// io_flush: a changed disk file is stored; "" done, else the error to raise.
pub fn flush(io: *Io, arena: Allocator, f: *File) Effects.Error![]const u8 {
    if (f.kind != .disk or !f.dirty) return "";
    const fail = try store(io, arena, f);
    if (fail.len > 0) return arena.print("io: {s} was not written: {s}", .{ f.path, fail });
    return "";
}

pub const SeekOrigin = enum { set, cur, end };
pub const SEEK_ORIGINS = std.StaticStringMap(SeekOrigin).initComptime(.{
    .{ "set", .set },
    .{ "cur", .cur },
    .{ "end", .end },
});
pub const Seek = union(enum) { pos: i64, fail: Fail, bad_whence };

/// io_seek: the new position, or a failure.
pub fn seek(f: *File, whence: ?SeekOrigin, offset: i64) Seek {
    const base: i64 = switch (whence orelse return .bad_whence) {
        .set => 0,
        .cur => @intCast(f.pos),
        .end => @intCast(f.data.items.len),
    };
    if (f.kind != .disk) return .{ .fail = .{ .msg = "Illegal seek", .errno = ESPIPE } };
    // base is in [0, limit]: the bounds below cannot overflow
    const limit: i64 = @intCast(@max(FILE_MAX, f.data.items.len));
    if (offset < -base or offset > limit - base) return .{
        .fail = .{ .msg = "Invalid argument", .errno = EINVAL },
    };
    f.pos = @intCast(base + offset);
    return .{ .pos = base + offset };
}

/// io_popen: command run at once by the bash tool (effects only); the pipe reads its text.
pub fn popen(io: *Io, arena: Allocator, command: []const u8) Effects.Error!Opened {
    if (io.next_slot() == null) return .{ .fail = HANDLE_LIMIT };
    const fx = io.effects.?;
    const line = try cap(io, arena, .process, command);
    if (line.len > 0) return .{ .fail = .{ .msg = line, .errno = EACCES } };
    const ran = try fx.vtable.process(fx.context, arena, command);
    const file: File = .{ .kind = .pipe, .path = command, .readable = true, .code = ran.code };
    if (!io.take_bytes(command.len +| ran.text.len)) return .{ .fail = BYTE_LIMIT };
    return .{ .file = try add(io, arena, file, ran.text) };
}

pub const Executed = union(enum) { ran: Ran, fail: Fail };

/// os_execute: command run by the bash tool (effects only), after the process check.
pub fn os_execute(io: *Io, arena: Allocator, command: []const u8) Effects.Error!Executed {
    const fx = io.effects.?;
    const line = try cap(io, arena, .process, command);
    if (line.len > 0) return .{ .fail = .{ .msg = line, .errno = EACCES } };
    return .{ .ran = try fx.vtable.process(fx.context, arena, command) };
}

pub fn tmpfile(io: *Io, arena: Allocator) Allocator.Error!Opened {
    if (io.next_slot() == null) return .{ .fail = HANDLE_LIMIT };
    if (!io.take_bytes("(tmpfile)".len)) return .{ .fail = BYTE_LIMIT };
    return .{ .file = try add(
        io,
        arena,
        .{ .kind = .disk, .path = "(tmpfile)", .readable = true, .writable = true, .memory = true },
        "",
    ) };
}

// ---- os ----

/// The errors of a remove or a rename.
const OsError = std.Io.Dir.DeleteFileError || std.Io.Dir.DeleteDirError || std.Io.Dir.RenameError;

/// The message and errno of a failed remove or rename of path.
fn os_fail(
    arena: Allocator,
    path: []const u8,
    cmd_text: []const u8,
    e: OsError,
) Allocator.Error!Fail {
    if (e == error.FileNotFound) {
        return .{
            .msg = try arena.print("{s}: No such file or directory", .{path}),
            .errno = ENOENT,
        };
    }
    return .{ .msg = try arena.print("{s}: {s}", .{ cmd_text, @errorName(e) }), .errno = EACCES };
}

/// os.remove(path): a file or an empty directory.
pub fn os_remove(io: *const Io, arena: Allocator, path: []const u8) Effects.Error!?Fail {
    if (io.effects) |fx| {
        const line = try cap(io, arena, .write, path);
        if (line.len > 0) return try refused(arena, path, line);
        return fx.vtable.remove(fx.context, arena, path);
    }
    const dir = std.Io.Dir.cwd();
    dir.deleteFile(io.sys, path) catch |e| switch (e) {
        error.IsDir => dir.deleteDir(io.sys, path) catch |d| {
            return try os_fail(arena, path, try arena.print("remove {s}", .{path}), d);
        },
        else => return try os_fail(arena, path, try arena.print("remove {s}", .{path}), e),
    };
    return null;
}

/// os.rename(from, to): replaces `to` when it exists.
pub fn os_rename(
    io: *const Io,
    arena: Allocator,
    from: []const u8,
    to: []const u8,
) Effects.Error!?Fail {
    if (io.effects) |fx| {
        for ([_][]const u8{ from, to }) |path| {
            const line = try cap(io, arena, .write, path);
            if (line.len > 0) return try refused(arena, path, line);
        }
        return fx.vtable.rename(fx.context, arena, from, to);
    }
    const dir = std.Io.Dir.cwd();
    std.Io.Dir.rename(dir, from, dir, to, io.sys) catch |e| {
        return try os_fail(arena, from, try arena.print("rename {s} to {s}", .{ from, to }), e);
    };
    return null;
}

pub const Env = union(enum) { value: ?[]const u8, refused: []const u8 };

/// os.getenv: check the name before looking it up in the process environment.
pub fn os_getenv(io: *const Io, arena: Allocator, name: []const u8) Effects.Error!Env {
    const fx = io.effects orelse return .{ .value = env_value(io, name) };
    const line = try cap(io, arena, .env, name);
    if (line.len > 0) return .{ .refused = line };
    if (name.len == 0 or std.mem.findScalar(u8, name, '=') != null) return .{ .value = null };
    return .{ .value = try fx.vtable.getenv(fx.context, arena, name) };
}

/// The value of environment variable name in `Io.env`, or null when it is not set or empty.
fn env_value(io: *const Io, name: []const u8) ?[]const u8 {
    const env = io.env orelse return null;
    const v = env.get(name) orelse return null;
    return if (v.len == 0) null else v;
}

/// os.tmpname: a fresh name in the temp folder (TMPDIR, TEMP or TMP, else the system's); the
/// file is not created.
pub fn os_tmpname(io: *Io, arena: Allocator) Effects.Error![]const u8 {
    const fallback = if (@import("builtin").os.tag == .windows) "." else "/tmp";
    const dir = if (io.effects) |fx|
        try fx.vtable.getenv(fx.context, arena, "TMPDIR") orelse fallback
    else
        env_value(io, "TMPDIR") orelse env_value(io, "TEMP") orelse env_value(
            io,
            "TMP",
        ) orelse fallback;
    io.tmp_count += 1;
    const tag = @intFromPtr(io) & 0xffffff; // a short tag of this run
    return arena.print(
        "{s}/lua_{x}_{x}_{d}",
        .{ std.mem.trimEnd(u8, dir, "/\\"), os_date.now(), tag, io.tmp_count },
    );
}

test "io files: close returns the file storage to the run" {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const content = "each open reads these bytes";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sample", .data = content });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "sample", arena);
    const limit: u32 = @intCast(path.len + 2 * content.len);
    var io: Io = .{ .gpa = std.testing.allocator, .file_bytes_left = limit, .sys = std.testing.io };
    defer io.deinit_files();
    try init(&io, arena);
    for (0..40) |_| {
        const opened = try open_file(&io, arena, path, "r+");
        try std.testing.expect(opened == .file);
        try std.testing.expectEqualStrings(content, read_one(io.get(opened.file), .all, 0).text);
        const refused_open = try open_file(&io, arena, path, "r+");
        try std.testing.expect(refused_open == .fail);
        try std.testing.expectEqualStrings("io: file byte limit reached", refused_open.fail.msg);
        try std.testing.expectEqual(EFBIG, refused_open.fail.errno);
        try std.testing.expect((try close(&io, arena, opened.file, false)) == .done);
    }
    try std.testing.expect((try open_file(&io, arena, path, "r+")) == .file);
}

test "io buffers read, write and seek" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var io: Io = .{ .gpa = std.testing.allocator };
    defer io.deinit_files();
    try init(&io, arena);
    const id = (try tmpfile(&io, arena)).file;
    const f = io.get(id);
    try std.testing.expect(try write_disk(&io, f, "12 x\nline\n") == null);
    const start = SEEK_ORIGINS.get("set");
    try std.testing.expectEqual(@as(i64, 0), seek(f, start, 0).pos);
    try std.testing.expectEqualStrings("12", read_one(f, .number, 0).numeral);
    try std.testing.expectEqualStrings(" x", read_one(f, .line, 0).text);
    try std.testing.expectEqualStrings("line\n", read_one(f, .line_keep, 0).text);
    try std.testing.expect(read_one(f, .line, 0) == .nil);
    try std.testing.expectEqualStrings("", read_one(f, .all, 0).text);
    const bad = SEEK_ORIGINS.get("bad");
    try std.testing.expect(seek(f, bad, 0) == .bad_whence);
    try std.testing.expect(mode_ok("r+b") and !mode_ok("rw") and !mode_ok(""));
}
