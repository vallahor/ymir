//! The waiting prompts of each session in ymir.db, beside the composer drafts. They are written
//! while the app runs, so that a crash keeps them. After a start they wait for the user.
const std = @import("std");
const screens = @import("ymir_app");
const state_db = @import("state_db");
const draft_images = @import("draft_images.zig");
const Allocator = std.mem.Allocator;
const App = screens.App;
const Sessions = @FieldType(App, "queues");
const Queue = @FieldType(Sessions.Slot, "queue");
const SESSION_BYTES_MAX = @typeInfo(@FieldType(Sessions.Slot, "id")).array.len;
/// The most rows that one start reads.
const ROWS_READ_MAX = 4096;
/// Text that left the rows of a session that is not open, and goes to its draft when it opens.
const RECOVERED_POS = -2;
/// Rows that nobody touched for longer than this do not come back.
const AGE_MS_MAX = 30 * std.time.ms_per_day;
const EMPTY = 0;

pub const Error = draft_images.StoreError;

/// What the database holds, as one hash for each session. Only a changed session is written.
pub const Saved = struct {
    hashes: std.StringHashMapUnmanaged(u64) = .empty,

    pub fn deinit(saved: *Saved, gpa: Allocator) void {
        var keys = saved.hashes.keyIterator();
        while (keys.next()) |key| gpa.free(key.*);
        saved.hashes.deinit(gpa);
        saved.* = undefined;
    }

    pub fn save(
        saved: *Saved,
        gpa: Allocator,
        db: state_db.Db,
        app: *const App,
        now: i64,
    ) Error!void {
        for (app.queues.slots.items) |*slot| {
            const session = slot.session();
            const hash = hash_of(&slot.queue);
            if (hash == (saved.hashes.get(session) orelse EMPTY)) continue;
            try write(gpa, db, app, session, &slot.queue, now);
            if (hash == EMPTY) saved.forget(gpa, session) else try saved.keep(gpa, session, hash);
        }
        // An empty slot goes to another session: the rows of its old session are gone too.
        while (saved.without_slot(app)) |session| {
            try write(gpa, db, app, session, null, now);
            saved.forget(gpa, session);
        }
    }

    fn without_slot(saved: *const Saved, app: *const App) ?[]const u8 {
        var keys = saved.hashes.keyIterator();
        next: while (keys.next()) |key| {
            for (app.queues.slots.items) |*slot| {
                if (std.mem.eql(u8, slot.session(), key.*)) continue :next;
            }
            return key.*;
        }
        return null;
    }

    fn keep(saved: *Saved, gpa: Allocator, session: []const u8, hash: u64) Allocator.Error!void {
        if (saved.hashes.getPtr(session)) |found| {
            found.* = hash;
            return;
        }
        const key = try gpa.dupe(u8, session);
        errdefer gpa.free(key);
        try saved.hashes.putNoClobber(gpa, key, hash);
    }

    fn forget(saved: *Saved, gpa: Allocator, session: []const u8) void {
        const entry = saved.hashes.fetchRemove(session) orelse return;
        gpa.free(entry.key);
    }

    /// A row that cannot come back is logged; the others still do.
    pub fn load(
        saved: *Saved,
        gpa: Allocator,
        db: state_db.Db,
        app: *App,
        now: i64,
    ) (Allocator.Error || state_db.SqlError)!void {
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const Place = struct { session: []const u8, pos: i64 };
        var places: std.ArrayList(Place) = .empty;
        {
            var rows = try db.prepare("SELECT session, pos FROM queue " ++
                "WHERE (pos = ? OR pos >= 0) AND at >= ? " ++
                "AND length(session) BETWEEN 1 AND ? ORDER BY session, pos LIMIT ?");
            defer rows.finalize();
            try rows.bind_int(1, RECOVERED_POS);
            try rows.bind_int(2, now - AGE_MS_MAX);
            try rows.bind_int(3, SESSION_BYTES_MAX);
            try rows.bind_int(4, ROWS_READ_MAX);
            for (0..ROWS_READ_MAX) |_| {
                if (!try rows.step()) break;
                const session = rows.column_text(0);
                if (session.len > SESSION_BYTES_MAX) continue;
                try places.append(arena, .{
                    .session = try arena.dupe(u8, session),
                    .pos = rows.column_int(1),
                });
            }
        }
        for (places.items) |place| {
            load_row(gpa, arena, db, app, place.session, place.pos) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => std.log.warn("A waiting prompt of {s} did not come back: {t}", .{
                    place.session, err,
                }),
            };
        }
        for (app.queues.slots.items) |*slot| {
            const hash = hash_of(&slot.queue);
            if (hash != EMPTY) try saved.keep(gpa, slot.session(), hash);
        }
    }
};

fn load_row(
    gpa: Allocator,
    arena: Allocator,
    db: state_db.Db,
    app: *App,
    session: []const u8,
    pos: i64,
) !void {
    const text = (try draft_images.load(db, arena, app, session, pos)) orelse return;
    const q = try app.queues.get(gpa, session);
    if (pos == RECOVERED_POS) return q.recovered.appendSlice(gpa, text);
    try q.reserve_prompt(gpa, text);
    _ = q.push(text);
    q.pause(.restart);
}

fn write(
    gpa: Allocator,
    db: state_db.Db,
    app: *const App,
    session: []const u8,
    queue: ?*const Queue,
    now: i64,
) Error!void {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    try db.begin_immediate();
    errdefer db.rollback();
    try draft_images.clear_rows(db, session);
    if (queue) |q| {
        const recovered = q.recovered.items;
        if (recovered.len != 0) {
            try draft_images.save(db, arena, app, session, RECOVERED_POS, recovered, now);
        }
        for (0..q.count) |i| {
            const text = q.text(@intCast(i));
            try draft_images.save(db, arena, app, session, @intCast(i), text, now);
        }
    }
    try db.commit();
}

fn hash_of(q: *const Queue) u64 {
    if (q.count == 0 and q.recovered.items.len == 0) return EMPTY;
    var hasher: std.hash.Wyhash = .init(0);
    hash_text(&hasher, q.recovered.items);
    for (0..q.count) |i| hash_text(&hasher, q.text(@intCast(i)));
    return @max(hasher.final(), EMPTY + 1);
}

pub fn hash_text(hasher: *std.hash.Wyhash, text: []const u8) void {
    const len: u64 = text.len;
    hasher.update(std.mem.asBytes(&len));
    hasher.update(text);
}
