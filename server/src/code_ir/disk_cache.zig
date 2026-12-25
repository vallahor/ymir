//! The CodeIr disk cache of one checkout (docs/architecture/code-ir-design.md §9.2): one
//! append-only log file, `.ymir/local/code_ir.cache`, mapped read-only, with an in-memory index
//! from the path hash to the last record of the path. The file holds no path text: a record
//! names its file by the path hash only.
//!
//! Layout: a 4 KiB superblock, then records. A record is a 64 B header and the CodeIr buffer;
//! each header starts at a multiple of 64, so each buffer is 8-aligned. A crash can leave a
//! torn tail; the writer cuts it off at open. A damaged record in the middle is found at its
//! first lookup (record checksum and `validate.validate`), dropped and lowered again.
//!
//! Threads: one writer thread appends the records that `enqueue` queues (a bounded queue: a
//! full queue drops, or with `.wait_for_room` waits at most `ENQUEUE_WAITS_MAX` batches). A
//! lookup copies the record out under the shared lock; the writer remaps the file only under
//! the exclusive lock, so no reader reads an unmapped page. The index map changes only on the
//! writer thread (and in `open`, before the thread starts); lookups change only atomic fields
//! of an entry.
//! One process per checkout writes: the advisory lock on `code_ir.cache.lock` decides, and any
//! other opener reads only.
/// `code_ir.disk_cache.DiskCache` names the type where the module name alone is unclear.
pub const DiskCache = @This();

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const CodeIr = @import("CodeIr.zig");
const validate_module = @import("validate.zig");
const tree = @import("../scout/tree.zig");

const log = std.log.scoped(.code_ir_cache);

pub const FILE_NAME = "code_ir.cache";
/// The cache directory of a checkout, relative to its root.
pub const DIR_PATH = ".ymir/local";
pub const FORMAT_VERSION: u16 = 1;
pub const MAGIC: [8]u8 = "YMIRCIRC".*;
const RECORD_MAGIC: u32 = 0x5243_4943;
pub const SUPERBLOCK_BYTES: u32 = 4096;
pub const RECORD_HEADER_BYTES: u32 = 64;
pub const RECORD_ALIGN: u32 = 64;
/// Pending records; a record that comes when the queue is full drops or waits (`Put.mode`).
pub const QUEUE_MAX: u32 = 256;
/// Writer batches an `enqueue` waits for room at most before it drops its record.
pub const ENQUEUE_WAITS_MAX: u32 = 64;
/// Above this file size the writer compacts (when it has dead records to drop).
pub const COMPACT_BYTES_MAX: u64 = 512 * 1024 * 1024;
/// The writer appends no record past this file size.
pub const FILE_BYTES_MAX: u64 = 2 * COMPACT_BYTES_MAX;
pub const RECORD_BYTES_MAX: u32 = RECORD_HEADER_BYTES + CodeIr.BUFFER_BYTES_MAX;
/// Records that one open scans; the rest of a larger file is not read.
pub const RECORDS_MAX: u32 = 1 << 20;
pub const NAME_BYTES_MAX: u32 = 128;
/// The stamp of a record that was written with no file stamp: it matches no stamp lookup.
pub const NO_STAMP: u64 = 0;
const ENDIAN_TAG: u8 = if (builtin.cpu.arch.endian() == .little) 1 else 2;
const SUPERBLOCK_COUNTERS_BYTES = 40;

pub const Superblock = extern struct {
    magic: [8]u8,
    format_version: u16,
    endian: u8,
    _pad: [5]u8 = @splat(0),
    /// Unix seconds when the file was made.
    created: i64,
    live_bytes: u64,
    dead_bytes: u64,
    _reserved: [SUPERBLOCK_BYTES - SUPERBLOCK_COUNTERS_BYTES]u8 = @splat(0),
};

/// The FileStamp {size, mtime, ctime, inode} is packed into `stamp_hash`, so that the header
/// stays 64 bytes; the path hash must match too, so a stamp collision needs both to collide.
pub const RecordHeader = extern struct {
    magic: u32,
    format_version: u16,
    _pad: u16 = 0,
    /// The header and the CodeIr buffer, without the padding to the next header.
    record_len: u32,
    content_len: u32,
    path_hash: u64,
    stamp_hash: u64,
    content_hash: u64,
    schema_hash: u64,
    grammar_hash: u64,
    /// Wyhash of the header (with this field zero) and of the buffer.
    record_checksum: u64,
};

comptime {
    assert(@sizeOf(Superblock) == SUPERBLOCK_BYTES);
    assert(@offsetOf(Superblock, "_reserved") == SUPERBLOCK_COUNTERS_BYTES);
    assert(@sizeOf(RecordHeader) == RECORD_HEADER_BYTES);
    assert(SUPERBLOCK_BYTES % RECORD_ALIGN == 0);
    assert(RECORD_HEADER_BYTES % 8 == 0);
    assert(QUEUE_MAX > 0);
}

pub const Mode = enum { writer, read_only };

pub const OpenError = Allocator.Error || error{CacheUnavailable};

pub const Options = struct {
    /// The cache file name in the directory; the lock and compaction files add a suffix.
    name: []const u8 = FILE_NAME,
    /// False: never take the writer lock.
    write: bool = true,
    /// Unix seconds put in a new superblock.
    created: i64 = 0,
};

pub const Stats = struct {
    mode: Mode,
    records: u32,
    file_bytes: u64,
    live_bytes: u64,
    dead_bytes: u64,
    stamp_hits: u32,
    content_hits: u32,
    misses: u32,
    corrupt: u32,
    queued: u32,
    dropped: u32,
    written: u32,
    write_failures: u32,
    compactions: u32,
    torn_bytes: u64,
    stale_bytes: u64,
};

/// A lowered buffer to store; the record keys other than the path and the stamp come from
/// the buffer header.
pub const Put = struct {
    path_hash: u64,
    stamp_hash: u64 = NO_STAMP,
    buffer: []align(8) const u8,
    mode: EnqueueMode = .drop_if_full,
    /// `.wait_for_room` ends its wait when this is set (a canceled pre-warm); null: no cancel.
    canceled: ?*const std.atomic.Value(bool) = null,

    /// What `enqueue` does with a full queue.
    pub const EnqueueMode = enum {
        /// Drop the record: a foreground query never waits behind the writer.
        drop_if_full,
        /// Wait for the writer to take the queue (a background pre-warm).
        wait_for_room,
    };
};

pub const Enqueued = enum { queued, dropped, read_only };

/// The keys that every lookup must match besides the stamp or the content.
pub const Key = struct {
    path_hash: u64,
    schema_hash: u64,
    grammar_hash: u64,
};

const State = enum(u8) { unchecked, valid, dead };

const Entry = struct {
    offset: u64,
    header: RecordHeader,
    /// False after `invalidate_path`: only a content lookup can find the record.
    stamp_valid: std.atomic.Value(bool),
    state: std.atomic.Value(State),
};

const Pending = struct {
    path_hash: u64,
    stamp_hash: u64,
    buffer: []align(8) u8,
};

const Match = union(enum) {
    stamp: u64,
    content: struct { hash: u64, len: u32 },
};

const Counter = enum {
    stamp_hits,
    content_hits,
    misses,
    corrupt,
    queued,
    dropped,
    written,
    write_failures,
    compactions,
};

gpa: Allocator,
io: Io,
mode: Mode,
dir: Io.Dir,
/// One allocation: the file name, then the lock name, then the compaction name.
names: []u8,
name_len: u32,
lock_file: ?Io.File,
file: ?Io.File = null,
map: ?Io.File.MemoryMap = null,
/// The append offset; every byte before it is mapped.
end: u64 = SUPERBLOCK_BYTES,
created: i64,
rwlock: Io.RwLock = .init,
index: std.AutoHashMapUnmanaged(u64, Entry) = .empty,
live_bytes: std.atomic.Value(u64) = .init(0),
dead_bytes: std.atomic.Value(u64) = .init(0),
torn_bytes: u64 = 0,
/// The bytes of a file of another format version (or with a damaged superblock) at open.
stale_bytes: u64 = 0,
/// The open scanned `RECORDS_MAX` records and indexed no more: the rest of the file is kept.
scan_capped: bool = false,
counters: std.enums.EnumArray(Counter, std.atomic.Value(u32)) = .initFill(.init(0)),
queue_mutex: Io.Mutex = .init,
queue_cond: Io.Condition = .init,
idle_cond: Io.Condition = .init,
/// Signaled when the writer takes the pending records, or stops: a full queue has room.
space_cond: Io.Condition = .init,
pending: std.ArrayList(Pending) = .empty,
draining: std.ArrayList(Pending) = .empty,
in_flight: bool = false,
/// Paths invalidated while a batch was in flight: the writer clears their stamps when it indexes
/// the batch. Full: every record of the batch loses its stamp (`flight_invalid_all`).
flight_invalid: std.ArrayList(u64) = .empty,
flight_invalid_all: bool = false,
stopping: bool = false,
thread: ?std.Thread = null,

/// The cache of the checkout at `root`: `.ymir/local/code_ir.cache`.
pub fn open_checkout(gpa: Allocator, io: Io, root: Io.Dir, options: Options) OpenError!*DiskCache {
    return open(gpa, io, root, DIR_PATH, options);
}

/// Opens (or makes) the cache file `options.name` in `dir_path` under `parent`. The caller
/// owns the result and ends it with `close`.
pub fn open(
    gpa: Allocator,
    io: Io,
    parent: Io.Dir,
    dir_path: []const u8,
    options: Options,
) OpenError!*DiskCache {
    assert(options.name.len > 0);
    assert(options.name.len <= NAME_BYTES_MAX);
    const names = try std.mem.concat(gpa, u8, &.{ options.name, ".lock", options.name, ".tmp" });
    errdefer gpa.free(names);
    const opened = if (options.write)
        parent.createDirPathOpen(io, dir_path, .{})
    else
        parent.openDir(io, dir_path, .{});
    const dir = opened catch |err| return unavailable("dir", @errorName(err));
    errdefer dir.close(io);
    const name_len: u32 = @intCast(options.name.len);
    const lock_file = if (options.write)
        try take_lock(io, dir, names[0 .. name_len + ".lock".len])
    else
        null;
    errdefer if (lock_file) |file| file.close(io);

    const cache = try gpa.create(DiskCache);
    errdefer gpa.destroy(cache);
    cache.* = .{
        .gpa = gpa,
        .io = io,
        .mode = if (lock_file != null) .writer else .read_only,
        .dir = dir,
        .names = names,
        .name_len = name_len,
        .lock_file = lock_file,
        .created = options.created,
    };
    errdefer cache.release_storage();
    if (cache.mode == .writer) {
        try cache.pending.ensureTotalCapacity(gpa, QUEUE_MAX);
        try cache.draining.ensureTotalCapacity(gpa, QUEUE_MAX);
        try cache.flight_invalid.ensureTotalCapacity(gpa, QUEUE_MAX);
    }
    try cache.load();
    if (cache.mode == .writer) {
        cache.thread = std.Thread.spawn(.{}, writer_main, .{cache}) catch |err|
            return unavailable("thread", @errorName(err));
    }
    return cache;
}

/// Writes the queued records, stops the writer and frees the cache.
pub fn close(cache: *DiskCache) void {
    const io = cache.io;
    if (cache.thread) |thread| {
        cache.queue_mutex.lockUncancelable(io);
        cache.stopping = true;
        cache.queue_cond.signal(io);
        cache.space_cond.broadcast(io);
        cache.queue_mutex.unlock(io);
        thread.join();
    }
    const gpa = cache.gpa;
    cache.release_storage();
    gpa.free(cache.names);
    cache.dir.close(io);
    if (cache.lock_file) |file| file.close(io);
    gpa.destroy(cache);
}

/// The stamp key of a file: equal stamps give equal keys, and no stamp gives `NO_STAMP`.
pub fn pack_stamp(stamp: tree.FileStamp) u64 {
    var hasher: std.hash.Wyhash = .init(0x73_74_61_6d);
    hasher.update(std.mem.asBytes(&stamp.size));
    const mtime: i128 = stamp.mtime;
    const ctime: i128 = stamp.ctime;
    hasher.update(std.mem.asBytes(&mtime));
    hasher.update(std.mem.asBytes(&ctime));
    hasher.update(std.mem.asBytes(&stamp.inode));
    const result = hasher.final();
    return if (result == NO_STAMP) NO_STAMP + 1 else result;
}

/// The content key that the lowering writes in `CodeIr.Header.content_hash`.
pub fn content_hash_of(content: []const u8) u64 {
    return std.hash.Wyhash.hash(0, content);
}

/// The buffer of `key.path_hash` when the file stamp is unchanged: no read or hash of the file.
/// The result is a checked copy in `arena`.
pub fn get_by_stamp(
    cache: *DiskCache,
    arena: Allocator,
    key: Key,
    stamp_hash: u64,
) Allocator.Error!?[]align(8) const u8 {
    if (stamp_hash == NO_STAMP) return null;
    return cache.get(arena, key, .{ .stamp = stamp_hash });
}

/// The buffer of `key.path_hash` for this content (`content_hash_of`). A checked copy in `arena`.
pub fn get_by_content(
    cache: *DiskCache,
    arena: Allocator,
    key: Key,
    content_hash: u64,
    content_len: u32,
) Allocator.Error!?[]align(8) const u8 {
    return cache.get(arena, key, .{ .content = .{ .hash = content_hash, .len = content_len } });
}

/// The file of `path_hash` changed: its stamp no longer names its record.
pub fn invalidate_path(cache: *DiskCache, path_hash: u64) void {
    const io = cache.io;
    if (cache.mode == .writer) {
        // A record queued or in flight before the change must not bring the old stamp back.
        cache.queue_mutex.lockUncancelable(io);
        for (cache.pending.items) |*item| {
            if (item.path_hash == path_hash) item.stamp_hash = NO_STAMP;
        }
        if (cache.in_flight) {
            if (cache.flight_invalid.items.len < QUEUE_MAX) {
                cache.flight_invalid.appendAssumeCapacity(path_hash);
            } else {
                cache.flight_invalid_all = true;
            }
        }
        cache.queue_mutex.unlock(io);
    }
    cache.rwlock.lockSharedUncancelable(io);
    defer cache.rwlock.unlockShared(io);
    const entry = cache.index.getPtr(path_hash) orelse return;
    entry.stamp_valid.store(false, .release);
}

/// Queues a record for the writer thread. A full queue drops it, or with `.wait_for_room`
/// waits until the writer takes the queued batch (backpressure, so a bulk pre-warm loses no
/// record), at most `ENQUEUE_WAITS_MAX` batches and until `put.canceled` is set. A stopping
/// writer, the wait limit, a cancel or a failed copy drops it.
pub fn enqueue(cache: *DiskCache, put: Put) Enqueued {
    if (cache.mode == .read_only) return .read_only;
    assert(put.buffer.len >= CodeIr.HEADER_BYTES);
    if (put.buffer.len > RECORD_BYTES_MAX - RECORD_HEADER_BYTES) return cache.drop();
    const io = cache.io;
    const copy = cache.gpa.alignedAlloc(u8, .@"8", put.buffer.len) catch return cache.drop();
    @memcpy(copy, put.buffer);
    cache.queue_mutex.lockUncancelable(io);
    // The writer swaps a non-empty queue out and signals `space_cond`, so each wait ends.
    var waits: u32 = switch (put.mode) {
        .drop_if_full => ENQUEUE_WAITS_MAX,
        .wait_for_room => 0,
    };
    while (!cache.stopping and cache.pending.items.len >= QUEUE_MAX and
        waits < ENQUEUE_WAITS_MAX and !put_canceled(put)) : (waits += 1)
    {
        cache.space_cond.waitUncancelable(io, &cache.queue_mutex);
    }
    if (cache.stopping or cache.pending.items.len >= QUEUE_MAX) {
        cache.queue_mutex.unlock(io);
        cache.gpa.free(copy);
        return cache.drop();
    }
    cache.pending.appendAssumeCapacity(.{
        .path_hash = put.path_hash,
        .stamp_hash = put.stamp_hash,
        .buffer = copy,
    });
    cache.queue_cond.signal(io);
    cache.queue_mutex.unlock(io);
    cache.count(.queued);
    return .queued;
}

fn put_canceled(put: Put) bool {
    const canceled = put.canceled orelse return false;
    return canceled.load(.acquire);
}

/// Waits until the writer has written every queued record (tests and benchmarks).
pub fn flush(cache: *DiskCache) void {
    if (cache.mode == .read_only) return;
    const io = cache.io;
    cache.queue_mutex.lockUncancelable(io);
    defer cache.queue_mutex.unlock(io);
    while (cache.pending.items.len > 0 or cache.in_flight) {
        cache.idle_cond.waitUncancelable(io, &cache.queue_mutex);
    }
}

pub fn stats(cache: *DiskCache) Stats {
    const io = cache.io;
    cache.rwlock.lockSharedUncancelable(io);
    defer cache.rwlock.unlockShared(io);
    return .{
        .mode = cache.mode,
        .records = cache.index.count(),
        .file_bytes = cache.end,
        .live_bytes = cache.live_bytes.load(.monotonic),
        .dead_bytes = cache.dead_bytes.load(.monotonic),
        .stamp_hits = cache.counter(.stamp_hits),
        .content_hits = cache.counter(.content_hits),
        .misses = cache.counter(.misses),
        .corrupt = cache.counter(.corrupt),
        .queued = cache.counter(.queued),
        .dropped = cache.counter(.dropped),
        .written = cache.counter(.written),
        .write_failures = cache.counter(.write_failures),
        .compactions = cache.counter(.compactions),
        .torn_bytes = cache.torn_bytes,
        .stale_bytes = cache.stale_bytes,
    };
}

fn file_name(cache: *const DiskCache) []const u8 {
    return cache.names[0..cache.name_len];
}

fn tmp_name(cache: *const DiskCache) []const u8 {
    const start = cache.name_len + ".lock".len;
    return cache.names[start..];
}

fn count(cache: *DiskCache, which: Counter) void {
    _ = cache.counters.getPtr(which).fetchAdd(1, .monotonic);
}

fn counter(cache: *DiskCache, which: Counter) u32 {
    return cache.counters.getPtr(which).load(.monotonic);
}

fn drop(cache: *DiskCache) Enqueued {
    cache.count(.dropped);
    return .dropped;
}

fn unavailable(what: []const u8, err_name: []const u8) error{CacheUnavailable} {
    log.warn("code_ir cache {s}: {s}", .{ what, err_name });
    return error.CacheUnavailable;
}

/// Null: another process holds the lock, so this opener reads only.
fn take_lock(io: Io, dir: Io.Dir, lock_name: []const u8) OpenError!?Io.File {
    return dir.createFile(io, lock_name, .{
        .truncate = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
    }) catch |err| switch (err) {
        error.WouldBlock => null,
        else => |rest| unavailable("lock", @errorName(rest)),
    };
}

fn record_span(record_len: u32) u64 {
    return std.mem.alignForward(u64, record_len, RECORD_ALIGN);
}

fn record_checksum(header: RecordHeader, buffer: []const u8) u64 {
    var copy = header;
    copy.record_checksum = 0;
    var hasher: std.hash.Wyhash = .init(0x63_69_72_63);
    hasher.update(std.mem.asBytes(&copy));
    hasher.update(buffer);
    return hasher.final();
}

fn make_header(path_hash: u64, stamp_hash: u64, buffer: []align(8) const u8) RecordHeader {
    assert(buffer.len >= CodeIr.HEADER_BYTES);
    var ir_header: CodeIr.Header = undefined;
    @memcpy(std.mem.asBytes(&ir_header), buffer[0..CodeIr.HEADER_BYTES]);
    var header: RecordHeader = .{
        .magic = RECORD_MAGIC,
        .format_version = FORMAT_VERSION,
        .record_len = @intCast(RECORD_HEADER_BYTES + buffer.len),
        .content_len = ir_header.content_len,
        .path_hash = path_hash,
        .stamp_hash = stamp_hash,
        .content_hash = ir_header.content_hash,
        .schema_hash = ir_header.schema_hash,
        .grammar_hash = ir_header.grammar_hash,
        .record_checksum = 0,
    };
    header.record_checksum = record_checksum(header, buffer);
    return header;
}

/// A header that can start a record; the checksum is checked later.
fn header_sane(header: RecordHeader) bool {
    if (header.magic != RECORD_MAGIC) return false;
    if (header.format_version != FORMAT_VERSION) return false;
    if (header.record_len < RECORD_HEADER_BYTES + CodeIr.HEADER_BYTES) return false;
    return header.record_len <= RECORD_BYTES_MAX;
}

fn read_header(memory: []const u8, offset: u64) RecordHeader {
    assert(offset % RECORD_ALIGN == 0);
    assert(offset + RECORD_HEADER_BYTES <= memory.len);
    var header: RecordHeader = undefined;
    @memcpy(std.mem.asBytes(&header), memory[@intCast(offset)..][0..RECORD_HEADER_BYTES]);
    return header;
}

fn record_buffer(memory: []const u8, offset: u64, header: RecordHeader) []const u8 {
    const start: usize = @intCast(offset + RECORD_HEADER_BYTES);
    const len: usize = header.record_len - RECORD_HEADER_BYTES;
    assert(start + len <= memory.len);
    return memory[start..][0..len];
}

fn superblock_of(created: i64, live: u64, dead: u64) Superblock {
    return .{
        .magic = MAGIC,
        .format_version = FORMAT_VERSION,
        .endian = ENDIAN_TAG,
        .created = created,
        .live_bytes = live,
        .dead_bytes = dead,
    };
}

fn superblock_valid(block: *const Superblock) bool {
    if (!std.mem.eql(u8, &block.magic, &MAGIC)) return false;
    if (block.format_version != FORMAT_VERSION) return false;
    return block.endian == ENDIAN_TAG;
}

/// Opens the file, maps it and fills the index. A file of another version or a damaged
/// superblock is a miss for every lookup; the writer replaces it with an empty file.
fn load(cache: *DiskCache) OpenError!void {
    const io = cache.io;
    switch (cache.mode) {
        .writer => cache.file = cache.dir.createFile(io, cache.file_name(), .{
            .read = true,
            .truncate = false,
        }) catch |err| return unavailable("create", @errorName(err)),
        .read_only => cache.file = cache.dir.openFile(io, cache.file_name(), .{}) catch |err|
            switch (err) {
                error.FileNotFound => return,
                else => |rest| return unavailable("open", @errorName(rest)),
            },
    }
    const file = cache.file.?;
    const length = file.length(io) catch |err| return unavailable("length", @errorName(err));
    var block: Superblock = undefined;
    var valid = false;
    if (length >= SUPERBLOCK_BYTES) {
        const read = file.readPositionalAll(io, std.mem.asBytes(&block), 0) catch |err|
            return unavailable("read", @errorName(err));
        valid = read == SUPERBLOCK_BYTES and superblock_valid(&block);
    }
    if (!valid) {
        // Every byte of the old file is dead: no record of it can answer.
        cache.stale_bytes = length;
        if (cache.mode == .read_only) return;
        cache.compact() catch |err| return unavailable("reset", @errorName(err));
        return;
    }
    cache.created = block.created;
    cache.map_file(length) catch |err| return unavailable("map", @errorName(err));
    try cache.scan();
    if (cache.scan_capped) {
        cache.end = std.mem.alignForward(u64, length, RECORD_ALIGN);
        return;
    }
    if (cache.mode == .read_only) return;
    if (cache.end < length) cache.torn_bytes = length - cache.end;
    // A tail torn in the padding of a whole record: pad the file, so appends stay aligned.
    if (cache.end != length) {
        cache.unmap();
        file.setLength(io, cache.end) catch |err| return unavailable("truncate", @errorName(err));
        cache.map_file(cache.end) catch |err| return unavailable("map", @errorName(err));
    }
}

fn map_file(cache: *DiskCache, length: u64) !void {
    assert(cache.map == null);
    assert(length >= SUPERBLOCK_BYTES);
    const file = cache.file.?;
    cache.map = try Io.File.MemoryMap.create(cache.io, file, .{
        .len = @intCast(length),
        .protection = .{ .read = true, .write = false },
        .populate = false,
    });
    cache.end = length;
}

fn unmap(cache: *DiskCache) void {
    if (cache.map) |*map| map.destroy(cache.io);
    cache.map = null;
}

/// Reads the record headers into the index (the last record of a path wins). Stops at the
/// first header that is not sane, at a record past the end of the file, or at a last record
/// with a bad checksum; `cache.end` is then the end of the last good record.
fn scan(cache: *DiskCache) Allocator.Error!void {
    const memory = cache.map.?.memory;
    var offset: u64 = SUPERBLOCK_BYTES;
    var records: u32 = 0;
    while (records < RECORDS_MAX) : (records += 1) {
        if (offset + RECORD_HEADER_BYTES > memory.len) break;
        const header = read_header(memory, offset);
        if (!header_sane(header)) break;
        if (offset + header.record_len > memory.len) break;
        const next = offset + record_span(header.record_len);
        const last = next + RECORD_HEADER_BYTES > memory.len;
        if (last) {
            const buffer = record_buffer(memory, offset, header);
            if (record_checksum(header, buffer) != header.record_checksum) break;
        }
        try cache.index.ensureUnusedCapacity(cache.gpa, 1);
        cache.insert(offset, header);
        offset = next;
    }
    cache.scan_capped = records == RECORDS_MAX;
    cache.end = offset;
}

/// The index has room for the entry. Writer thread (or `open`), under the exclusive lock.
fn insert(cache: *DiskCache, offset: u64, header: RecordHeader) void {
    const gop = cache.index.getOrPutAssumeCapacity(header.path_hash);
    if (gop.found_existing) {
        const old = gop.value_ptr;
        if (old.state.load(.monotonic) != .dead) {
            const span = record_span(old.header.record_len);
            _ = cache.live_bytes.fetchSub(span, .monotonic);
            _ = cache.dead_bytes.fetchAdd(span, .monotonic);
        }
    }
    gop.value_ptr.* = .{
        .offset = offset,
        .header = header,
        .stamp_valid = .init(header.stamp_hash != NO_STAMP),
        .state = .init(.unchecked),
    };
    _ = cache.live_bytes.fetchAdd(record_span(header.record_len), .monotonic);
}

fn mark_dead(cache: *DiskCache, entry: *Entry) void {
    var state = entry.state.load(.monotonic);
    // States only move forward (unchecked, valid, dead): two tries end every race.
    var tries: u32 = 0;
    while (tries < 3) : (tries += 1) {
        if (state == .dead) return;
        state = entry.state.cmpxchgStrong(state, .dead, .monotonic, .monotonic) orelse {
            const span = record_span(entry.header.record_len);
            _ = cache.live_bytes.fetchSub(span, .monotonic);
            _ = cache.dead_bytes.fetchAdd(span, .monotonic);
            return;
        };
    }
}

fn miss(cache: *DiskCache) ?[]align(8) const u8 {
    cache.count(.misses);
    return null;
}

fn get(
    cache: *DiskCache,
    arena: Allocator,
    key: Key,
    match: Match,
) Allocator.Error!?[]align(8) const u8 {
    const io = cache.io;
    cache.rwlock.lockSharedUncancelable(io);
    var locked = true;
    defer if (locked) cache.rwlock.unlockShared(io);
    const map = cache.map orelse return cache.miss();
    const entry = cache.index.getPtr(key.path_hash) orelse return cache.miss();
    const state = entry.state.load(.acquire);
    if (state == .dead) return cache.miss();
    const header = entry.header;
    const matched = switch (match) {
        .stamp => |stamp_hash| entry.stamp_valid.load(.acquire) and
            header.stamp_hash == stamp_hash,
        .content => |content| header.content_hash == content.hash and
            header.content_len == content.len,
    };
    if (!matched) return cache.miss();
    if (header.schema_hash != key.schema_hash or header.grammar_hash != key.grammar_hash) {
        // Another lowering schema or grammar: this record can no longer answer.
        cache.mark_dead(entry);
        return cache.miss();
    }
    const source = record_buffer(map.memory, entry.offset, header);
    const copy = try arena.alignedAlloc(u8, .@"8", source.len);
    @memcpy(copy, source);
    if (state == .unchecked) {
        cache.rwlock.unlockShared(io);
        locked = false;
        // The entry pointer is stable without the lock only until the writer rehashes: keep
        // the check on the copy, then mark the entry under the lock again.
        const trusted = try trust(cache.gpa, header, copy);
        cache.rwlock.lockSharedUncancelable(io);
        locked = true;
        const again = cache.index.getPtr(key.path_hash) orelse return cache.miss();
        if (again.offset != entry_offset(again, header)) return cache.miss();
        if (!trusted) {
            cache.count(.corrupt);
            cache.mark_dead(again);
            return cache.miss();
        }
        _ = again.state.cmpxchgStrong(.unchecked, .valid, .release, .monotonic);
    }
    cache.count(switch (match) {
        .stamp => .stamp_hits,
        .content => .content_hits,
    });
    return copy;
}

/// The offset of the entry when it still holds the record of `header`; else a value that no
/// entry offset has.
fn entry_offset(entry: *const Entry, header: RecordHeader) u64 {
    if (entry.header.record_checksum != header.record_checksum) return std.math.maxInt(u64);
    return entry.offset;
}

/// Checks a record copy before its first use in this process.
fn trust(gpa: Allocator, header: RecordHeader, buffer: []align(8) const u8) Allocator.Error!bool {
    if (record_checksum(header, buffer) != header.record_checksum) return false;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    validate_module.validate(scratch.allocator(), buffer) catch |err| switch (err) {
        error.OutOfMemory => |oom| return oom,
        else => return false,
    };
    var ir_header: CodeIr.Header = undefined;
    @memcpy(std.mem.asBytes(&ir_header), buffer[0..CodeIr.HEADER_BYTES]);
    if (ir_header.content_hash != header.content_hash) return false;
    if (ir_header.content_len != header.content_len) return false;
    if (ir_header.schema_hash != header.schema_hash) return false;
    return ir_header.grammar_hash == header.grammar_hash;
}

/// The writer thread: a service loop that ends when `close` sets `stopping` and the queue
/// is empty (the queue bounds each batch).
fn writer_main(cache: *DiskCache) void {
    const io = cache.io;
    cache.compact_when_due();
    while (true) {
        cache.queue_mutex.lockUncancelable(io);
        while (cache.pending.items.len == 0 and !cache.stopping) {
            cache.queue_cond.waitUncancelable(io, &cache.queue_mutex);
        }
        if (cache.pending.items.len == 0) {
            cache.in_flight = false;
            cache.idle_cond.broadcast(io);
            cache.queue_mutex.unlock(io);
            return;
        }
        std.mem.swap(std.ArrayList(Pending), &cache.pending, &cache.draining);
        cache.in_flight = true;
        cache.space_cond.broadcast(io);
        cache.flight_invalid.clearRetainingCapacity();
        cache.flight_invalid_all = false;
        cache.queue_mutex.unlock(io);

        cache.append(cache.draining.items) catch |err| {
            cache.count(.write_failures);
            log.warn("code_ir cache append: {t}", .{err});
        };
        for (cache.draining.items) |item| cache.gpa.free(item.buffer);
        cache.draining.clearRetainingCapacity();
        cache.compact_when_due();

        cache.queue_mutex.lockUncancelable(io);
        cache.in_flight = false;
        cache.idle_cond.broadcast(io);
        cache.queue_mutex.unlock(io);
    }
}

/// Appends one batch with one write and one sync, then maps the longer file and indexes the
/// new records. Writer thread.
fn append(cache: *DiskCache, items: []const Pending) !void {
    assert(cache.mode == .writer);
    assert(items.len <= QUEUE_MAX);
    const io = cache.io;
    const gpa = cache.gpa;
    const file = cache.file orelse return error.NoFile;
    var total: u64 = 0;
    for (items) |item| total += record_span(@intCast(RECORD_HEADER_BYTES + item.buffer.len));
    if (cache.end + total > FILE_BYTES_MAX) return error.FileTooLarge;

    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(gpa);
    try bytes.ensureTotalCapacity(gpa, @intCast(total));
    const headers = try gpa.alloc(RecordHeader, items.len);
    defer gpa.free(headers);
    for (items, headers) |item, *header| {
        header.* = make_header(item.path_hash, item.stamp_hash, item.buffer);
        bytes.appendSliceAssumeCapacity(std.mem.asBytes(header));
        bytes.appendSliceAssumeCapacity(item.buffer);
        const padding = record_span(header.record_len) - header.record_len;
        bytes.appendNTimesAssumeCapacity(0, @intCast(padding));
    }
    assert(bytes.items.len == total);
    const start = cache.end;
    try file.writePositionalAll(io, bytes.items, start);
    try file.sync(io);

    {
        cache.rwlock.lockUncancelable(io);
        defer cache.rwlock.unlock(io);
        // A reserve can rehash the index: lookups read it under the shared lock.
        try cache.index.ensureUnusedCapacity(gpa, @intCast(items.len));
        cache.unmap();
        // The synced bytes live up to `start + total` even if remapping fails.
        cache.end = start + total;
        try cache.map_file(start + total);
        var offset = start;
        for (headers) |header| {
            cache.insert(offset, header);
            offset += record_span(header.record_len);
        }
        cache.apply_flight_invalid(headers);
    }
    _ = cache.counters.getPtr(.written).fetchAdd(
        @intCast(items.len),
        .monotonic,
    );
    const block = superblock_of(
        cache.created,
        cache.live_bytes.load(.monotonic),
        cache.dead_bytes.load(.monotonic),
    );
    try file.writePositionalAll(io, std.mem.asBytes(&block)[0..SUPERBLOCK_COUNTERS_BYTES], 0);
}

/// Clears the stamps of the batch records whose path was invalidated while the batch was in
/// flight. Writer thread, under the exclusive lock (then the queue mutex).
fn apply_flight_invalid(cache: *DiskCache, headers: []const RecordHeader) void {
    const io = cache.io;
    cache.queue_mutex.lockUncancelable(io);
    defer cache.queue_mutex.unlock(io);
    for (headers) |header| {
        const invalid = cache.flight_invalid_all or
            std.mem.findScalar(u64, cache.flight_invalid.items, header.path_hash) != null;
        if (!invalid) continue;
        const entry = cache.index.getPtr(header.path_hash).?;
        entry.stamp_valid.store(false, .release);
    }
}

fn compact_when_due(cache: *DiskCache) void {
    const live = cache.live_bytes.load(.monotonic);
    const dead = cache.dead_bytes.load(.monotonic);
    if (dead == 0) return;
    if (dead <= live and cache.end <= COMPACT_BYTES_MAX) return;
    cache.compact() catch |err| {
        cache.count(.write_failures);
        log.warn("code_ir cache compaction: {t}", .{err});
    };
}

/// Writes the live records to the compaction file, syncs it, renames it over the cache file,
/// then swaps the map and the index under the exclusive lock. Writer thread (or `open`, with
/// an empty index, to replace a file of another version).
fn compact(cache: *DiskCache) !void {
    assert(cache.mode == .writer);
    const io = cache.io;
    const gpa = cache.gpa;
    // With no map, the records cannot be copied: a compaction would drop them all.
    if (cache.map == null and cache.index.count() > 0) return error.NoMap;
    // A new file, never an old one or the target of a link that the checkout holds.
    cache.dir.deleteFile(io, cache.tmp_name()) catch |err| switch (err) {
        error.FileNotFound => {},
        else => |rest| return rest,
    };
    const tmp = try cache.dir.createFile(io, cache.tmp_name(), .{
        .read = true,
        .exclusive = true,
    });
    var swapped = false;
    defer if (!swapped) {
        tmp.close(io);
        cache.dir.deleteFile(io, cache.tmp_name()) catch |err|
            log.warn("code_ir cache tmp delete: {t}", .{err});
    };

    var index: std.AutoHashMapUnmanaged(u64, Entry) = .empty;
    defer index.deinit(gpa);
    try index.ensureTotalCapacity(gpa, cache.index.count());
    var end: u64 = SUPERBLOCK_BYTES;
    var live: u64 = 0;
    if (cache.map) |map| {
        var it = cache.index.iterator();
        while (it.next()) |kv| {
            const entry = kv.value_ptr;
            if (entry.state.load(.monotonic) == .dead) continue;
            const span = record_span(entry.header.record_len);
            const record = map.memory[@intCast(entry.offset)..][0..entry.header.record_len];
            try tmp.writePositionalAll(io, record, end);
            index.putAssumeCapacity(kv.key_ptr.*, .{
                .offset = end,
                .header = entry.header,
                .stamp_valid = .init(entry.stamp_valid.load(.monotonic)),
                .state = .init(entry.state.load(.monotonic)),
            });
            end += span;
            live += span;
        }
    }
    try tmp.setLength(io, end);
    const block = superblock_of(cache.created, live, 0);
    try tmp.writePositionalAll(io, std.mem.asBytes(&block), 0);
    try tmp.sync(io);
    try cache.dir.rename(cache.tmp_name(), cache.dir, cache.file_name(), io);

    cache.rwlock.lockUncancelable(io);
    defer cache.rwlock.unlock(io);
    swapped = true;
    // A lookup or an `invalidate_path` may have changed an entry since the copy: take the
    // atomic fields again, now that no reader runs.
    var dead: u64 = 0;
    var refresh = index.iterator();
    while (refresh.next()) |kv| {
        const old = cache.index.getPtr(kv.key_ptr.*).?;
        kv.value_ptr.stamp_valid.store(old.stamp_valid.load(.monotonic), .monotonic);
        const state = old.state.load(.monotonic);
        kv.value_ptr.state.store(state, .monotonic);
        if (state == .dead) {
            const span = record_span(kv.value_ptr.header.record_len);
            live -= span;
            dead += span;
        }
    }
    cache.unmap();
    if (cache.file) |old| old.close(io);
    cache.file = tmp;
    std.mem.swap(std.AutoHashMapUnmanaged(u64, Entry), &cache.index, &index);
    cache.live_bytes.store(live, .monotonic);
    cache.dead_bytes.store(dead, .monotonic);
    if (cache.index.count() > 0 or cache.stale_bytes > 0) cache.count(.compactions);
    // The file ends here even when the map fails (lookups then miss).
    cache.end = end;
    try cache.map_file(end);
}

/// Frees what `open` made after the cache struct; `close` and the open error path.
fn release_storage(cache: *DiskCache) void {
    const gpa = cache.gpa;
    for (cache.pending.items) |item| gpa.free(item.buffer);
    cache.pending.deinit(gpa);
    cache.draining.deinit(gpa);
    cache.flight_invalid.deinit(gpa);
    cache.index.deinit(gpa);
    cache.unmap();
    if (cache.file) |file| file.close(cache.io);
    cache.file = null;
}
