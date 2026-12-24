//! session.db data access.
//!
//! - `Writer`: the one writer of a session. It takes the writer lock (lock.zig) before it
//!   opens the file, reads `MAX(seq)` or writes; each durable event goes in with its item in
//!   one `BEGIN IMMEDIATE` transaction. An event row's `data` is the params object of its
//!   `event` line, so a replay sends the same bytes as the live line.
//! - `read_subscribe`: one read-only connection and one read transaction: the cutoff
//!   (`MAX(seq)`), then the snapshot at it or the events after a cursor. It works from any
//!   process, while a runner writes.
//! - `last_turn_running`: whether the last turn event is `turn.started`.

const std = @import("std");
const assert = std.debug.assert;
const store = @import("../store/store.zig");
const sqlite = @import("../store/sqlite.zig");
const codec = @import("../wire/codec.zig");
const protocol = @import("../wire/protocol.zig");
const frame = @import("../wire/frame.zig");
const paths = @import("../platform/paths.zig");
pub const lock = @import("lock.zig");
pub const fold = @import("fold.zig");
const subagent_info = @import("../subagent/info.zig");
const highlight = @import("../syntax/highlight.zig");

pub const Db = sqlite.Db;

/// The JSON of `queue.author`: the wire id of the queued prompt and its author.
pub const QueueAuthor = struct { item: []const u8, author: protocol.Author };

/// The start of every `event` line; the params object follows, then "}".
pub const EVENT_PREFIX = "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":";

/// A snapshot without "full": the last 200 items, about 1 MiB.
pub const SNAPSHOT_ITEMS: u32 = 200;
pub const SNAPSHOT_BYTES: u32 = 1 << 20;
/// A "full" snapshot: every item that fits in one message, with room for the envelope.
pub const SNAPSHOT_FULL_BYTES: u32 = frame.MESSAGE_BYTES_MAX - (64 << 10);
/// Bounds the rows read even when items are tiny.
pub const SNAPSHOT_FULL_ITEMS: u32 = 65536;
pub const SNAPSHOT_TITLE_BYTES: u32 = 8 << 10;
/// The reply envelope around a snapshot: JSON members, seq digits and the line end.
pub const SNAPSHOT_REPLY_BYTES: u32 = 128;
/// The most replayed lines of one read; above the 6,321 and 12,627 lines of the
/// byte-bound replay of a 10k-item session.
pub const REPLAY_LINES_MAX: u32 = 16384;
/// The skill baseline of a cut snapshot: at most this many skills and bytes.
pub const SKILLS_MAX: u32 = 1024;
pub const SKILLS_BYTES: u32 = 48 << 10;
const SKILL_OVERHEAD: u32 = "{\"name\":,\"off\":false,\"drop\":false}".len;

/// `<root>/.ymir/local/sessions/<id>/session.db`. Owned by the caller.
pub fn db_path(gpa: std.mem.Allocator, root: []const u8, session: []const u8) paths.Error![:0]u8 {
    const folder = try paths.run_file(gpa, paths.Os.native, root, .session, session);
    defer gpa.free(folder);
    const joined = try paths.join(gpa, paths.Os.native, &.{ folder, "session.db" });
    defer gpa.free(joined);
    return gpa.dupeSentinel(u8, joined, 0);
}

/// A subagent run's session.db: `<root>/.ymir/local/runs/<run>/session.db`, the file the host
/// gives the run's runner.
pub fn run_db_path(gpa: std.mem.Allocator, root: []const u8, run: []const u8) paths.Error![:0]u8 {
    const folder = try paths.run_file(gpa, paths.Os.native, root, .run, run);
    defer gpa.free(folder);
    const joined = try paths.join(gpa, paths.Os.native, &.{ folder, "session.db" });
    defer gpa.free(joined);
    return gpa.dupeSentinel(u8, joined, 0);
}

/// RFC 3339 UTC with milliseconds, as every `at` is written: "2026-01-02T03:04:05.006Z".
pub fn rfc3339_ms(buffer: *[24]u8, unix_ms: i64) []const u8 {
    const clamped: u64 = @intCast(std.math.clamp(unix_ms, 0, 253402300799999));
    const seconds = std.time.epoch.EpochSeconds{ .secs = clamped / 1000 };
    const day = seconds.getEpochDay().calculateYearDay();
    const month_day = day.calculateMonthDay();
    const clock = seconds.getDaySeconds();
    return std.mem.print(buffer, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        clock.getHoursIntoDay(),
        clock.getMinutesIntoHour(),
        clock.getSecondsIntoMinute(),
        clamped % 1000,
    }) catch unreachable;
}

// Writer

pub const OpenError = error{
    /// Another writer holds the session's writer lock: nothing was read or written.
    Busy,
    /// A newer ymir wrote the file: nothing was written.
    Newer,
    /// The folder or the file could not be made or opened, or it has another schema.
    Session,
    OutOfMemory,
};

pub const AppendError = error{ Store, OutOfMemory } || codec.EncodeError;

pub const Writer = struct {
    gpa: std.mem.Allocator,
    db: Db,
    writer_lock: lock.WriterLock,
    statements: std.EnumArray(AppendStatement, ?sqlite.Statement) = .initFill(null),
    /// The last stored seq: the next durable event gets `last_seq + 1`.
    last_seq: i64,
    /// `meta.created` (unix ms) and `meta.title` (owned).
    created_ms: i64,
    title: []u8,
    /// The params object of the last appended event (see `params_json`).
    params: std.Io.Writer.Allocating,
    scratch: std.Io.Writer.Allocating,
    /// `last_seq` when the open batch began; null: no batch, each append commits alone.
    batch_seq: ?i64 = null,

    /// Store the data object of this event as its item row.
    pub const ItemSource = enum { event_data };

    const AppendStatement = enum { top, event, item, supersede };

    fn prepare(
        writer: *Writer,
        which: AppendStatement,
        sql: [:0]const u8,
    ) sqlite.Error!sqlite.Statement {
        const slot = writer.statements.getPtr(which);
        if (slot.* == null) slot.* = try writer.db.prepare(sql);
        return slot.*.?;
    }

    fn release(statement: sqlite.Statement) void {
        statement.reset();
        statement.clear_bindings();
    }

    /// Opens the session at `path` for writing: makes its folder, takes the writer lock
    /// (no wait: `error.Busy`), opens or creates the file, writes the meta row of a new
    /// session (`created = now_ms`) and reads `last_seq`.
    pub fn open(
        gpa: std.mem.Allocator,
        io: std.Io,
        path: [:0]const u8,
        session: []const u8,
        now_ms: i64,
    ) OpenError!Writer {
        if (paths.parent(paths.Os.native, path)) |folder| {
            std.Io.Dir.cwd().createDirPath(io, folder) catch return error.Session;
        }
        var writer_lock = try lock.WriterLock.acquire(gpa, io, path);
        errdefer writer_lock.release();
        var refusal: store.Refusal = .{};
        var db = store.open(.session, path, .read_write, &refusal) catch |err| switch (err) {
            error.VersionNewer => return error.Newer,
            error.NoMemory => return error.OutOfMemory,
            else => return error.Session,
        };
        errdefer db.close();
        // The snapshot reads by kind and by type; a file made before these indexes gets them
        // once here. A missing index makes the reads slow, not wrong.
        for ([_]store.schema.Object{
            store.schema.in_place.item_kind_seq,
            store.schema.in_place.event_type_seq,
        }) |index| {
            store.ensure(db, index, &refusal) catch |err| std.log.warn(
                "session: the index {s} was not made: {t}",
                .{ index.name, err },
            );
        }
        // This index reads each item once (7 s for a 2.6 GB file), so only a short file gets it:
        // a runner start does not wait for it. It then stays with the file as it grows.
        ensure_skill_index(db, &refusal) catch |err| std.log.warn(
            "session: the index of the skill messages was not made: {t}",
            .{err},
        );
        // Older servers kept every update of a run. Rows left make the file large, not wrong.
        drop_superseded(db) catch |err| std.log.warn(
            "session: the superseded subagent rows were not dropped: {t}",
            .{err},
        );
        var writer: Writer = .{
            .gpa = gpa,
            .db = db,
            .writer_lock = writer_lock,
            .last_seq = 0,
            .created_ms = now_ms,
            .title = &.{},
            .params = .init(gpa),
            .scratch = .init(gpa),
        };
        errdefer writer.params.deinit();
        errdefer writer.scratch.deinit();
        writer.read_meta(session, now_ms) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Session,
        };
        return writer;
    }

    fn read_meta(writer: *Writer, session: []const u8, now_ms: i64) !void {
        {
            var statement = try writer.db.prepare(
                "INSERT OR IGNORE INTO meta (k, id, created) VALUES (0, ?, ?)",
            );
            defer statement.finalize();
            try statement.bind_text(1, session);
            try statement.bind_int(2, now_ms);
            _ = try statement.step();
        }
        {
            var statement = try writer.db.prepare("SELECT created, title FROM meta WHERE k = 0");
            defer statement.finalize();
            if (try statement.step()) {
                writer.created_ms = statement.column_int(0);
                writer.title = try writer.gpa.dupe(u8, statement.column_text(1));
            }
        }
        writer.last_seq = try seq_max(writer.db);
    }

    /// Writes the last appends, folds the WAL, releases the writer lock and frees everything.
    pub fn close(writer: *Writer) void {
        if (writer.batch_seq != null) writer.rollback_batch();
        for (&writer.statements.values) |*slot| {
            if (slot.*) |*statement| statement.finalize();
        }
        // The last close alone leaves the WAL while a reader has the file open. A WAL that
        // stays is not an error of the session: its rows are safe, and a later fold takes it.
        _ = fold.truncate_wal(writer.db) catch |err| failed: {
            std.log.warn("session: the WAL was not folded at the close: {t}", .{err});
            break :failed false;
        };
        writer.db.close();
        writer.writer_lock.release();
        writer.gpa.free(writer.title);
        writer.params.deinit();
        writer.scratch.deinit();
        writer.* = undefined;
    }

    /// Stores one durable event (and its item, when `item` is not null) and returns its seq.
    /// `params` is a `protocol.EventOf(Data)`; its seq is set here. `item` is null or a
    /// `protocol.ItemOf(Data)`. `at_ms` is the event's time for the `at` column. After the
    /// call, `params_json` is the stored params object.
    pub fn append(
        writer: *Writer,
        at_ms: i64,
        // TODO: Events have different payloads; use an explicit EventOf payload type.
        params: anytype,
        // TODO: Callers pass typed items or null; take a typed optional ItemOf envelope.
        item: anytype,
    ) AppendError!i64 {
        assert(params.type.durable());
        var event = params;
        // In a batch, a savepoint keeps a failed append from undoing the appends before it.
        const batched = writer.batch_seq != null;
        if (batched) {
            writer.begin_append_in_batch() catch return error.Store;
        } else writer.db.begin_immediate() catch return error.Store;
        errdefer if (batched) writer.rollback_append_in_batch() else writer.db.rollback();
        // Another writer cannot hold the lock, but a seq past `last_seq` (a file changed
        // while no runner held it) must not break the insert: after a failed insert the
        // table's last seq is read, and the insert goes on after it once.
        var seq = writer.last_seq + 1;
        for (0..2) |attempt| {
            event.seq = seq;
            writer.params.clearRetainingCapacity();
            writer.scratch.clearRetainingCapacity();
            if (@TypeOf(item) == ItemSource) {
                try codec.encode(&writer.scratch.writer, event.data);
                const envelope: protocol.Event = .{
                    .seq = event.seq,
                    .session = event.session,
                    .turn = event.turn,
                    .item = event.item,
                    .type = event.type,
                    .author = event.author,
                    .at = event.at,
                    .data = .{ .json = writer.scratch.written() },
                };
                try codec.encode(&writer.params.writer, envelope);
            } else try codec.encode(&writer.params.writer, event);
            const fields: EventFields = .{
                .type = event.type,
                .turn = event.turn,
                .item = event.item,
                .author = event.author,
            };
            if (writer.insert_event(seq, at_ms, fields)) |_| break else |_| {}
            const top = writer.seq_top() catch return error.Store;
            if (attempt > 0 or top < seq) return error.Store;
            seq = top + 1;
        } else unreachable;
        if (event.type == .@"subagent.updated") writer.supersede(seq) catch return error.Store;
        if (@TypeOf(item) == ItemSource) {
            writer.insert_item(seq, event.data.id, event.data.kind) catch return error.Store;
        } else if (@TypeOf(item) != @TypeOf(null)) {
            codec.encode(&writer.scratch.writer, item) catch return error.Store;
            writer.insert_item(seq, item.id, item.kind) catch return error.Store;
        }
        if (batched) {
            writer.db.exec("RELEASE append") catch return error.Store;
        } else writer.db.commit() catch return error.Store;
        writer.last_seq = seq;
        return seq;
    }

    pub const BatchError = error{Store};

    /// Opens one transaction for the appends up to `commit_batch` or `rollback_batch`: a burst
    /// of events takes one WAL commit, not one each. Until `commit_batch` returns, no event of
    /// the batch is stored: the caller sends none of their lines before it.
    pub fn begin_batch(writer: *Writer) BatchError!void {
        assert(writer.batch_seq == null);
        writer.db.begin_immediate() catch return error.Store;
        writer.batch_seq = writer.last_seq;
    }

    /// Commits the open batch. On an error nothing of the batch is stored: it is rolled back
    /// here and `last_seq` is the one before the batch again.
    pub fn commit_batch(writer: *Writer) BatchError!void {
        assert(writer.batch_seq != null);
        writer.db.commit() catch {
            writer.rollback_batch();
            return error.Store;
        };
        writer.batch_seq = null;
    }

    /// Drops the appends of the open batch: the next append takes the seq after the last
    /// stored one again.
    pub fn rollback_batch(writer: *Writer) void {
        const before = writer.batch_seq.?;
        writer.db.rollback();
        writer.last_seq = before;
        writer.batch_seq = null;
    }

    pub fn batch_open(writer: *const Writer) bool {
        return writer.batch_seq != null;
    }

    /// A batch whose transaction a failed statement ended takes no more appends: a savepoint
    /// outside a transaction would commit on its own, apart from the batch.
    fn begin_append_in_batch(writer: *Writer) sqlite.Error!void {
        if (!writer.db.in_transaction()) return error.Misuse;
        try writer.db.exec("SAVEPOINT append");
    }

    fn rollback_append_in_batch(writer: *Writer) void {
        // A failed statement may have ended the whole transaction: `commit_batch` then fails.
        if (!writer.db.in_transaction()) return;
        writer.db.exec("ROLLBACK TO append") catch |err| {
            std.log.warn("session: the append was not rolled back: {t}", .{err});
        };
        writer.db.exec("RELEASE append") catch |err| {
            std.log.warn("session: the append savepoint was not released: {t}", .{err});
        };
    }

    const EventFields = struct {
        type: protocol.EventType,
        turn: ?[]const u8,
        item: ?[]const u8,
        author: ?protocol.Author,
    };

    fn insert_event(writer: *Writer, seq: i64, at_ms: i64, event: EventFields) !void {
        // Keep any item bytes below the temporary author object.
        const start = writer.scratch.written().len;
        defer writer.scratch.writer.end = start;
        if (event.author) |author| try codec.encode(&writer.scratch.writer, author);
        const statement = try writer.prepare(.event, "INSERT INTO event (seq, type, turn, item, " ++
            "author, at, data) VALUES (?, ?, ?, ?, ?, ?, ?)");
        defer release(statement);
        try statement.bind_int(1, seq);
        try statement.bind_text(2, @tagName(event.type));
        try statement.bind_text(3, event.turn orelse "");
        try statement.bind_text(4, event.item orelse "");
        try statement.bind_text(5, writer.scratch.written()[start..]);
        try statement.bind_int(6, at_ms);
        try statement.bind_text(7, writer.params.written());
        _ = try statement.step();
    }

    /// A `subagent.updated` row holds the whole state of its run: the older rows of that run
    /// go in the same transaction, so a replay gives the latest state and the table keeps one
    /// row per run.
    fn supersede(writer: *Writer, seq: i64) sqlite.Error!void {
        const statement = try writer.prepare(.supersede, SUPERSEDE_SQL);
        defer release(statement);
        try statement.bind_int(1, seq);
        _ = try statement.step();
    }

    /// The table's last seq (0: no event), with the reused statement.
    fn seq_top(writer: *Writer) sqlite.Error!i64 {
        const query = try writer.prepare(.top, "SELECT COALESCE(MAX(seq), 0) FROM event");
        defer release(query);
        const has_row = try query.step();
        assert(has_row);
        return query.column_int(0);
    }

    /// An item keeps the seq of its first event: a script stays before the calls that it runs,
    /// in the order that a live client shows.
    fn insert_item(writer: *Writer, seq: i64, id: []const u8, kind: protocol.ItemKind) !void {
        const statement = try writer.prepare(
            .item,
            "INSERT INTO item (id, seq, kind, data) VALUES (?, ?, ?, ?) " ++
                "ON CONFLICT (id) DO UPDATE SET kind = excluded.kind, data = excluded.data",
        );
        defer release(statement);
        try statement.bind_text(1, id);
        try statement.bind_int(2, seq);
        try statement.bind_text(3, @tagName(kind));
        try statement.bind_text(4, writer.scratch.written());
        _ = try statement.step();
    }

    /// The params object of the last appended event. Valid until the next append.
    pub fn params_json(writer: *Writer) []const u8 {
        return writer.params.written();
    }

    /// The turn id of the last `turn.started` that has no `turn.completed` after it, copied
    /// into `buffer`; null when the last turn ended or there is none. A runner that opens
    /// the session ends that turn as interrupted: no runner runs it any more.
    pub fn stale_turn(writer: *const Writer, buffer: []u8) error{Store}!?[]const u8 {
        var statement = writer.db.prepare("SELECT type, COALESCE(json_extract(data, '$.turn'), " ++
            "'') FROM event " ++
            "WHERE type IN ('turn.started', 'turn.completed') AND json_valid(data) ORDER BY seq " ++
            "DESC LIMIT 1") catch return error.Store;
        defer statement.finalize();
        const has_row = statement.step() catch return error.Store;
        if (!has_row) return null;
        if (turn_event(statement.column_text(0)) != .@"turn.started") return null;
        const turn = statement.column_text(1);
        if (turn.len > buffer.len) return error.Store;
        @memcpy(buffer[0..turn.len], turn);
        return buffer[0..turn.len];
    }
};

/// The rows of a run's state: `worker.updated` is the name that older servers wrote. The run
/// is `data.session` in both.
const SUBAGENT_TYPES = "type IN ('subagent.updated', 'worker.updated')";
const SUBAGENT_RUN = "json_extract(data, '$.data.session')";

/// Drops the rows of the run of the row at seq ?1 that are older than it.
const SUPERSEDE_SQL = "DELETE FROM event WHERE " ++ SUBAGENT_TYPES ++ " AND seq < ?1 AND " ++
    SUBAGENT_RUN ++ " = (SELECT " ++ SUBAGENT_RUN ++ " FROM event WHERE seq = ?1)";

/// The most superseded rows that one open drops; the rest go at the next open. Above the
/// 208,000 rows of the largest session seen, so one open cleans it.
const SUPERSEDED_ROWS_MAX: u32 = 1 << 18;

/// Keeps the newest row of each run. The newest row of the table stays, so `MAX(seq)` and the
/// next seq do not change. No VACUUM: the free pages take the next rows.
fn drop_superseded(db: Db) sqlite.Error!void {
    var statement = try db.prepare("DELETE FROM event WHERE seq IN (SELECT seq FROM event " ++
        "WHERE " ++ SUBAGENT_TYPES ++ " AND seq NOT IN (SELECT MAX(seq) FROM event WHERE " ++
        SUBAGENT_TYPES ++ " GROUP BY " ++ SUBAGENT_RUN ++ ") LIMIT ?1)");
    defer statement.finalize();
    try statement.bind_int(1, SUPERSEDED_ROWS_MAX);
    _ = try statement.step();
}

fn seq_max(db: Db) sqlite.Error!i64 {
    var statement = try db.prepare("SELECT COALESCE(MAX(seq), 0) FROM event");
    defer statement.finalize();
    const has_row = try statement.step();
    assert(has_row);
    return statement.column_int(0);
}

// Reads

pub const SubscribeRead = struct {
    /// The session file; opened read-only.
    db_path: [:0]const u8,
    session: []const u8,
    project_id: []const u8,
    /// The client's cursor; null asks for a snapshot.
    after_seq: ?i64 = null,
    /// A snapshot of every item that fits in one message (the client's history load).
    full: bool = false,
    /// A runner of the session is ready: only then can the status be `running`.
    runner_ready: bool = false,
    /// The bytes of the request id, so that the reply stays within one message.
    reply_id_bytes: u32 = 0,
    /// Optional project.db path for reading snapshot `subagents`.
    project_db_path: ?[:0]const u8 = null,
    /// Optional planner.db path for enriching snapshot `subagents` with `plan_summary`.
    planner_db_path: ?[:0]const u8 = null,
    /// Optional highlighter for stored snapshot items without `x-ymir/highlight`.
    highlighter: ?*highlight.Highlighter = null,
    /// Set by another thread to stop the read early (the result is then `read`).
    cancelled: ?*const std.atomic.Value(bool) = null,

    fn stopped(request: SubscribeRead) bool {
        const cancelled = request.cancelled orelse return false;
        return cancelled.load(.acquire);
    }
};

pub const Failure = enum {
    none,
    /// The file did not open or a statement failed.
    read,
    /// A row or the snapshot does not fit in one message.
    limit,
};

pub const ReplayEvent = struct {
    seq: i64,
    /// The whole `event` line, without its line end.
    line: []const u8,
};

pub const SubscribeResult = struct {
    failure: Failure = .read,
    /// `MAX(seq)` at the read: the cutoff of the snapshot or of the replay.
    last_seq: i64 = 0,
    /// The last seq the result covers: `last_seq` after a snapshot, else the last replayed.
    cursor: i64 = 0,
    /// The snapshot object; empty for a replay.
    snapshot: []u8 = &.{},
    /// The replayed events, oldest first; their lines are views of `lines`.
    events: []ReplayEvent = &.{},
    lines: []u8 = &.{},
    /// The replay stopped before `last_seq` (output limit or line limit): send `resync`.
    more: bool = false,

    pub fn deinit(result: *SubscribeResult, gpa: std.mem.Allocator) void {
        gpa.free(result.snapshot);
        gpa.free(result.events);
        gpa.free(result.lines);
        result.* = undefined;
    }
};

/// Reads a subscription's start in one read-only transaction: the cutoff, then the snapshot
/// at it (no cursor, `full`, or a cursor past the cutoff) or the events after the cursor.
/// A replay stops after the event that crosses the client's output limit, or at
/// `REPLAY_LINES_MAX` lines; `more` then says that the client resyncs.
pub fn read_subscribe(
    gpa: std.mem.Allocator,
    request: SubscribeRead,
) error{OutOfMemory}!SubscribeResult {
    // Declared before the connection: it stays valid until the connection closes.
    const interrupt: sqlite.Interrupt = .{ .flag = request.cancelled };
    var refusal: store.Refusal = .{};
    var db = store.open_with_timeout(
        .session,
        request.db_path,
        .read_only,
        store.BUSY_TIMEOUT_MS,
        &refusal,
    ) catch |err| switch (err) {
        error.NoMemory => return error.OutOfMemory,
        else => return .{},
    };
    defer db.close();
    // A cancelled read stops inside a long statement too.
    db.interrupt_with(&interrupt);
    return read_subscribe_on(gpa, db, request);
}
/// Same as `read_subscribe`, reusing an already-open read-only session database connection.
pub fn read_subscribe_on(
    gpa: std.mem.Allocator,
    db: sqlite.Db,
    request: SubscribeRead,
) error{OutOfMemory}!SubscribeResult {
    var result: SubscribeResult = .{};
    errdefer result.deinit(gpa);
    db.exec("BEGIN") catch return result;
    defer db.exec("ROLLBACK") catch |err| std.log.warn(
        "session: the read rollback failed: {t}",
        .{err},
    );
    result.last_seq = seq_max(db) catch return result;
    result.cursor = request.after_seq orelse 0;
    const after = request.after_seq orelse 0;
    if (request.after_seq == null or request.full or after > result.last_seq) {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        const failure = snapshot(
            gpa,
            db,
            request,
            result.last_seq,
            &out,
        ) catch |err| switch (err) {
            error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
            else => return result,
        };
        if (failure != .none) {
            result.failure = failure;
            return result;
        }
        if (out.written().len + request.reply_id_bytes + SNAPSHOT_REPLY_BYTES >
            frame.MESSAGE_BYTES_MAX)
        {
            result.failure = .limit;
            return result;
        }
        result.snapshot = try out.toOwnedSlice();
        result.cursor = result.last_seq;
        result.failure = .none;
        return result;
    }
    result.failure = replay(gpa, db, request, &result) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => .read,
    };
    return result;
}

fn replay(
    gpa: std.mem.Allocator,
    db: Db,
    request: SubscribeRead,
    result: *SubscribeResult,
) !Failure {
    var statement = try db.prepare("SELECT seq, length(CAST(data AS BLOB)), data FROM event " ++
        "WHERE seq > ? AND seq <= ? ORDER BY seq");
    defer statement.finalize();
    try statement.bind_int(1, result.cursor);
    try statement.bind_int(2, result.last_seq);
    var lines: std.ArrayList(u8) = .empty;
    defer lines.deinit(gpa);
    const Span = struct { seq: i64, start: usize, end: usize };
    var spans: std.ArrayList(Span) = .empty;
    defer spans.deinit(gpa);
    var bytes: u64 = 0;
    while (spans.items.len < REPLAY_LINES_MAX) {
        if (!try statement.step()) break;
        if (request.stopped()) return .read;
        const seq = statement.column_int(0);
        const size = statement.column_int(1);
        // A seq can be missing: a later `subagent.updated` row of its run dropped it.
        assert(seq > result.cursor);
        if (size > frame.MESSAGE_BYTES_MAX - EVENT_PREFIX.len - 1) return .limit;
        const start = lines.items.len;
        try lines.appendSlice(gpa, EVENT_PREFIX);
        try lines.appendSlice(gpa, statement.column_text(2));
        try lines.append(gpa, '}');
        try spans.append(gpa, .{ .seq = seq, .start = start, .end = lines.items.len });
        bytes += lines.items.len - start + 1;
        result.cursor = seq;
        // The crossing event goes out too; the host decides the cursor it sends.
        if (bytes > frame.OUTPUT_BYTES_MAX) break;
    }
    result.more = result.cursor < result.last_seq;
    result.lines = try lines.toOwnedSlice(gpa);
    result.events = try gpa.alloc(ReplayEvent, spans.items.len);
    for (spans.items, result.events) |span, *event| {
        event.* = .{ .seq = span.seq, .line = result.lines[span.start..span.end] };
    }
    return .none;
}

/// Writes the snapshot object at `seq`: the session, its last items oldest first (at most
/// SNAPSHOT_ITEMS and about SNAPSHOT_BYTES; full: SNAPSHOT_FULL_*), and for a cut list the
/// skill baseline and `history_cursor` (the seq of the oldest item sent).
fn snapshot(
    gpa: std.mem.Allocator,
    db: Db,
    request: SubscribeRead,
    seq: i64,
    out: *std.Io.Writer.Allocating,
) !Failure {
    const w = &out.writer;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var title: []const u8 = "";
    var created: i64 = 0;
    // A cancelled read stops before each statement and each item; the connection's interrupt
    // stops a long statement.
    if (request.stopped()) return .read;
    {
        var statement = try db.prepare(
            "SELECT title, created, length(CAST(title AS BLOB)) FROM meta",
        );
        defer statement.finalize();
        if (try statement.step()) {
            if (statement.column_int(2) > SNAPSHOT_TITLE_BYTES) return .limit;
            title = try arena.dupe(u8, statement.column_text(0));
            created = statement.column_int(1);
        }
    }
    var running = false;
    // The data of the running turn's turn.started: the client shows a turn that already ran
    // when it subscribed. A turn.started after `seq` comes as an event.
    var turn: []const u8 = "";
    // The prompt of the running turn. Its queue row stays until its user item is saved.
    var turn_input: []const u8 = "";
    if (request.stopped()) return .read;
    {
        var statement = try db.prepare("SELECT type, seq, json_extract(data, '$.data'), " ++
            "length(CAST(json_extract(data, '$.data') AS BLOB)), " ++
            "COALESCE(json_extract(data, '$.data.input_item'), '') " ++
            "FROM event WHERE type IN ('turn.started', 'turn.completed') AND seq <= ? ORDER BY " ++
            "seq DESC LIMIT 1");
        defer statement.finalize();
        try statement.bind_int(1, seq);
        // A sleeping session (no runner) is idle, even when its last turn did not end.
        if (try statement.step()) {
            running = request.runner_ready and
                turn_event(statement.column_text(0)) == .@"turn.started";
            if (running) {
                assert(statement.column_int(1) <= seq);
                if (statement.column_int(3) > SNAPSHOT_BYTES) return .limit;
                const data = statement.column_text(2);
                if (std.mem.startsWith(u8, data, "{")) turn = try arena.dupe(u8, data);
                turn_input = try arena.dupe(u8, statement.column_text(4));
            }
        }
    }
    var items: std.ArrayList([]const u8) = .empty;
    var cursor: i64 = 0;
    if (request.stopped()) return .read;
    {
        const count: u32 = if (request.full) SNAPSHOT_FULL_ITEMS else SNAPSHOT_ITEMS;
        const limit_bytes: i64 = if (request.full) SNAPSHOT_FULL_BYTES else SNAPSHOT_BYTES;
        var statement = try db.prepare(
            "SELECT data, seq, length(CAST(data AS BLOB)), kind FROM item " ++
                "WHERE seq <= ? ORDER BY seq DESC LIMIT ?",
        );
        defer statement.finalize();
        try statement.bind_int(1, seq);
        try statement.bind_int(2, count + 1);
        var size: i64 = 0;
        var oldest: i64 = 0;
        while (try statement.step()) {
            if (request.stopped()) return .read;
            const data_bytes = statement.column_int(2);
            if (items.items.len > 0 and (size + data_bytes > limit_bytes or
                items.items.len == count))
            {
                cursor = oldest;
                break;
            }
            if (data_bytes > limit_bytes) return .limit;
            const raw_data = try arena.dupe(u8, statement.column_text(0));
            const row_kind = statement.column_text(3);
            const may_enrich = if (std.meta.stringToEnum(protocol.ItemKind, row_kind)) |kind|
                switch (kind) {
                    .agent_message, .tool_call => true,
                    else => false,
                }
            else
                false;
            const data = if (may_enrich)
                if (request.highlighter) |highlighter|
                    try highlight.enrich_item_json(highlighter, arena, raw_data)
                else
                    raw_data
            else
                raw_data;
            if (items.items.len > 0 and size + @as(i64, @intCast(data.len)) > limit_bytes) {
                cursor = oldest;
                break;
            }
            if (data.len > @as(usize, @intCast(limit_bytes))) return .limit;
            size += @intCast(data.len);
            oldest = statement.column_int(1);
            try items.append(arena, data);
        }
    }
    // The rows that a runner has, or restores when it opens. The last queue.updated is not the
    // queue: a fork copies the event and not the rows. A row that no runner can read is left out.
    var queue: std.ArrayList(protocol.QueueEntry) = .empty;
    if (request.stopped()) return .read;
    {
        var statement = try db.prepare("SELECT author, text, mode, at, " ++
            "CASE WHEN json_valid(images) THEN json_array_length(images) ELSE 0 END, " ++
            "length(CAST(author AS BLOB)) + length(CAST(text AS BLOB)) FROM " ++
            "(SELECT *, CASE WHEN json_valid(author) THEN json_extract(author, '$.item') END " ++
            "AS item_id FROM queue) AS saved WHERE item_id <> ? AND NOT EXISTS " ++
            "(SELECT 1 FROM item WHERE item.id = saved.item_id) ORDER BY pos, id LIMIT ?");
        defer statement.finalize();
        try statement.bind_text(1, turn_input);
        try statement.bind_int(2, protocol.QUEUE_MAX);
        var size: i64 = 0;
        while (try statement.step()) {
            size += statement.column_int(5);
            if (size > SNAPSHOT_BYTES) return .limit;
            const author = try arena.dupe(u8, statement.column_text(0));
            const saved = codec.decode(QueueAuthor, arena, author, null) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
            const mode = std.meta.stringToEnum(protocol.TurnMode, statement.column_text(2)) orelse
                continue;
            var time_buffer: [24]u8 = undefined;
            try queue.append(arena, .{
                .id = saved.item,
                .author = saved.author,
                .text = try arena.dupe(u8, statement.column_text(1)),
                .mode = mode,
                .at = try arena.dupe(u8, rfc3339_ms(&time_buffer, statement.column_int(3))),
                .image_count = std.math.cast(u8, statement.column_int(4)) orelse return .read,
            });
        }
    }
    // Only the events say which steers the agent has.
    if (running and queue.items.len > 0) try mark_offered(db, seq, queue.items);
    var skills: []const u8 = "";
    if (request.stopped()) return .read;
    if (cursor > 0) {
        skills = (try skill_baseline(arena, db, cursor)) orelse return .limit;
    }

    var time_buffer: [24]u8 = undefined;
    try w.print("{{\"snapshot_seq\":{d},\"session\":{{\"id\":", .{seq});
    try codec.write_string(w, request.session);
    try w.writeAll(",\"project\":");
    try codec.write_string(w, request.project_id);
    try w.writeAll(",\"title\":");
    try codec.write_string(w, title);
    try w.print(",\"created_at\":\"{s}\",\"status\":\"{s}\",\"settings_rev\":0,\"last_seq\":{d}}" ++
        "}", .{
        rfc3339_ms(&time_buffer, created),
        if (running) "running" else "idle",
        seq,
    });
    if (turn.len > 0) try w.print(",\"turn\":{s}", .{turn});
    if (items.items.len > 0) {
        try w.writeAll(",\"items\":[");
        var index = items.items.len;
        while (index > 0) {
            index -= 1;
            try w.writeAll(items.items[index]);
            if (index > 0) try w.writeByte(',');
        }
        try w.writeByte(']');
    }
    if (skills.len > 0) try w.print(",\"x-ymir/skills\":{s}", .{skills});
    if (queue.items.len > 0) {
        try w.writeAll(",\"queue\":");
        try codec.encode(w, queue.items);
    }
    if (request.project_db_path) |proj_db| {
        if (!request.stopped()) {
            const subagents = subagent_info.read_subagents_db(
                arena,
                proj_db,
                request.planner_db_path,
                request.session,
            ) catch &.{};
            if (subagents.len > 0) {
                const used = out.written().len + request.reply_id_bytes +
                    SNAPSHOT_REPLY_BYTES + SUBAGENTS_TAIL_BYTES;
                const room = @as(usize, frame.MESSAGE_BYTES_MAX) -| used;
                if (!try write_subagents(arena, w, subagents, room)) return .read;
            }
        }
    }
    if (cursor > 0) try w.print(",\"history_cursor\":\"{d}\"", .{cursor});
    try w.writeByte('}');
    return .none;
}

/// The bytes after the subagents member: `,"history_cursor":"<seq>"` and the closing brace.
const SUBAGENTS_TAIL_BYTES = ",\"history_cursor\":\"\"}".len + 20;

/// Marks the entries that the last `queue.updated` up to `seq` shows as offered.
fn mark_offered(db: Db, seq: i64, queue: []protocol.QueueEntry) sqlite.Error!void {
    var statement = try db.prepare("SELECT json_extract(entry.value, '$.id') FROM (SELECT data " ++
        "FROM event WHERE type = 'queue.updated' AND seq <= ? " ++
        "ORDER BY seq DESC LIMIT 1) AS last, json_each(last.data, '$.data') AS entry " ++
        "WHERE json_extract(entry.value, '$.handoff') = 'offered'");
    defer statement.finalize();
    try statement.bind_int(1, seq);
    while (try statement.step()) {
        const id = statement.column_text(0);
        for (queue) |*entry| {
            if (std.mem.eql(u8, entry.id, id)) entry.handoff = .offered;
        }
    }
}

/// One `session/items` page.
pub const ItemsPage = struct {
    /// The stored item objects, oldest first.
    items: []const []const u8,
    /// The seq of the oldest item given when older items remain; 0: none remain.
    next: i64,
};

/// The items before seq `before` (null: from the newest), of `kinds` when not empty: the
/// newest `limit` that fit in SNAPSHOT_BYTES, given oldest first, as a cut snapshot gives
/// them, so that `history_cursor` and `next` page back to the first item. Null when one item
/// alone is over SNAPSHOT_FULL_BYTES.
pub fn read_items(
    arena: std.mem.Allocator,
    db: Db,
    before: ?i64,
    limit: u32,
    kinds: []const protocol.ItemKind,
    highlighter: ?*highlight.Highlighter,
) (sqlite.Error || std.mem.Allocator.Error)!?ItemsPage {
    assert(limit > 0);
    assert(limit <= SNAPSHOT_ITEMS);
    var statement = if (kinds.len == 0)
        try db.prepare("SELECT data, seq, length(CAST(data AS BLOB)), kind FROM item " ++
            "WHERE seq < ? ORDER BY seq DESC LIMIT ?")
    else
        try db.prepare("SELECT data, seq, length(CAST(data AS BLOB)), kind FROM item " ++
            "WHERE seq < ? AND kind IN (SELECT value FROM json_each(?)) " ++
            "ORDER BY seq DESC LIMIT ?");
    defer statement.finalize();
    try statement.bind_int(1, before orelse std.math.maxInt(i64));
    if (kinds.len == 0) {
        try statement.bind_int(2, limit + 1);
    } else {
        var names: std.Io.Writer.Allocating = .init(arena);
        names.writer.writeByte('[') catch return error.OutOfMemory;
        for (kinds, 0..) |kind, index| {
            if (index > 0) names.writer.writeByte(',') catch return error.OutOfMemory;
            names.writer.print("\"{t}\"", .{kind}) catch return error.OutOfMemory;
        }
        names.writer.writeByte(']') catch return error.OutOfMemory;
        try statement.bind_text(2, names.written());
        try statement.bind_int(3, limit + 1);
    }
    var items: std.ArrayList([]const u8) = .empty;
    var size: i64 = 0;
    var oldest: i64 = 0;
    var next: i64 = 0;
    while (try statement.step()) {
        const data_bytes = statement.column_int(2);
        if (items.items.len > 0 and (size + data_bytes > SNAPSHOT_BYTES or
            items.items.len == limit))
        {
            next = oldest;
            break;
        }
        if (data_bytes > SNAPSHOT_FULL_BYTES) return null;
        const raw_data = try arena.dupe(u8, statement.column_text(0));
        const row_kind = statement.column_text(3);
        const may_enrich = if (std.meta.stringToEnum(protocol.ItemKind, row_kind)) |kind|
            switch (kind) {
                .agent_message, .tool_call => true,
                else => false,
            }
        else
            false;
        const data = if (may_enrich)
            if (highlighter) |active|
                try highlight.enrich_item_json(active, arena, raw_data)
            else
                raw_data
        else
            raw_data;
        if (items.items.len > 0 and size + @as(i64, @intCast(data.len)) > SNAPSHOT_BYTES) {
            next = oldest;
            break;
        }
        if (data.len > SNAPSHOT_FULL_BYTES) return null;
        size += @intCast(data.len);
        oldest = statement.column_int(1);
        try items.append(arena, data);
    }
    std.mem.reverse([]const u8, items.items);
    assert(items.items.len <= limit);
    return .{ .items = items.items, .next = next };
}

/// Writes `,"subagents":[...]` with the newest of `subagents` (start order) whose member fits in
/// `room` bytes; the oldest are cut, as `subagents/list` cuts a list over the message limit.
/// Nothing when none fits.
/// False: a subagent did not encode.
fn write_subagents(
    arena: std.mem.Allocator,
    w: *std.Io.Writer,
    subagents: []const protocol.SubagentInfo,
    room: usize,
) !bool {
    var all: std.Io.Writer.Allocating = .init(arena);
    const ends = try arena.alloc(usize, subagents.len);
    for (subagents, ends) |subagent, *end| {
        codec.encode(&all.writer, subagent) catch |err| switch (err) {
            error.WriteFailed => return error.WriteFailed,
            else => return false,
        };
        end.* = all.written().len;
    }
    const bytes = all.written();
    const frame_bytes = ",\"subagents\":[]".len;
    // `first`: the oldest kept subagent. Each step adds one older subagent and its comma.
    var first = subagents.len;
    while (first > 0) {
        const start = if (first == 1) 0 else ends[first - 2];
        const commas = subagents.len - first;
        if (bytes.len - start + commas + frame_bytes > room) break;
        first -= 1;
    }
    if (first == subagents.len) return true;
    if (first > 0) std.log.info(
        "session: the snapshot subagents are over the message limit; {d} oldest runs cut",
        .{first},
    );
    try w.writeAll(",\"subagents\":[");
    for (first..subagents.len) |index| {
        if (index > first) try w.writeByte(',');
        const start = if (index == 0) 0 else ends[index - 1];
        try w.writeAll(bytes[start..ends[index]]);
    }
    try w.writeByte(']');
    return true;
}

/// The skill state before `before`: per skill name its last mark (on, off or dropped), by
/// name. Null when the baseline is over its limits: an incomplete baseline would replace
/// real state. Empty text when there is no mark, or when the marks are not known: the history
/// does not wait for a read of more item text than `skill_read` permits.
fn skill_baseline(arena: std.mem.Allocator, db: Db, before: i64) !?[]const u8 {
    if (try skill_read(db, .custom_items, before) != .fits) return "";
    var statement = try db.prepare(switch (try skill_read(db, .skill_messages, before)) {
        .fits => skill_baseline_sql(.skill_messages),
        .over => return "",
        .no_index => if (try skill_read(db, .user_messages, before) == .fits)
            skill_baseline_sql(.user_messages)
        else
            return "",
    });
    defer statement.finalize();
    try statement.bind_int(1, before);
    try statement.bind_int(2, before);
    try statement.bind_int(3, SKILLS_MAX + 1);
    var out: std.Io.Writer.Allocating = .init(arena);
    var count: u32 = 0;
    var bytes: i64 = "[]".len;
    while (try statement.step()) {
        bytes += statement.column_int(2) + SKILL_OVERHEAD;
        if (count > 0) bytes += 1;
        if (count == SKILLS_MAX or bytes > SKILLS_BYTES) return null;
        // The query gives only the three mark types: the `type IN` filter and two literals.
        const mark = std.meta.stringToEnum(SkillMark, statement.column_text(1)) orelse unreachable;
        try out.writer.writeAll(if (count == 0) "[{\"name\":" else ",{\"name\":");
        try codec.write_string(&out.writer, statement.column_text(0));
        try out.writer.print(",\"off\":{s},\"drop\":{s}}}", switch (mark) {
            .@"ymir-skill" => .{ "false", "false" },
            .@"ymir-skill-off" => .{ "true", "false" },
            .@"ymir-skill-drop" => .{ "true", "true" },
        });
        count += 1;
    }
    if (count == 0) return "";
    try out.writer.writeByte(']');
    return out.written();
}

/// The most items of a file that gets the `item_skill_message` index when a writer opens it.
const SKILL_INDEX_ITEMS_MAX = 1000;

/// Makes the index of the skill messages in a short file. SQLite reads the text of each user
/// message for it, so the file is short in items and in the bytes of its user messages.
fn ensure_skill_index(db: Db, refusal: *store.Refusal) !void {
    var items = try db.prepare("SELECT count(*) FROM (SELECT 1 FROM item LIMIT ?)");
    defer items.finalize();
    try items.bind_int(1, SKILL_INDEX_ITEMS_MAX + 1);
    if (!try items.step() or items.column_int(0) > SKILL_INDEX_ITEMS_MAX) return;
    items.reset();
    var index = try db.prepare("SELECT 1 FROM sqlite_schema WHERE name = 'item_skill_message'");
    defer index.finalize();
    if (try index.step()) return;
    index.reset();
    if (try skill_read(db, .user_messages, std.math.maxInt(i64)) != .fits) return;
    try store.ensure(db, store.schema.in_place.item_skill_message, refusal);
}

/// The most items, and the most bytes of their text, that the skill baseline reads from one
/// source: the host reads the baseline before the history of a session shows. A cold file gives
/// each size with a read of its own page, and 1,024 sizes took 150 ms.
const SKILL_READ_ITEMS_MAX = 256;
const SKILL_READ_BYTES_MAX = 4 << 20;

/// The items that can hold a skill mark, by the index that finds them.
const SkillSource = enum {
    custom_items,
    /// Only the user messages that load a skill.
    skill_messages,
    /// Each user message, for a file with no usable `item_skill_message`.
    user_messages,

    /// The table with its index. SQLite prefers `item_kind_seq` for each source and then reads
    /// each user message, so the query names the index.
    fn from(comptime source: SkillSource) []const u8 {
        return switch (source) {
            .custom_items, .user_messages => " FROM item INDEXED BY item_kind_seq",
            .skill_messages => " FROM item INDEXED BY item_skill_message",
        } ++ switch (source) {
            .custom_items => " WHERE kind = 'x-ymir/custom'",
            .user_messages => " WHERE kind = 'user_message'",
            .skill_messages => " WHERE kind = 'user_message'" ++
                " AND instr(substr(data, 1, 2048), '<skill name=') > 0",
        };
    }
};

/// `no_index`: the file does not have the index of the source, or has another index of its name.
const SkillRead = enum { fits, over, no_index };

/// Whether the items of `source` before `before` are in the read limits. `octet_length` takes
/// the size from the row header: no item text is read.
fn skill_read(db: Db, comptime source: SkillSource, before: i64) !SkillRead {
    var size = db.prepare("SELECT count(*), sum(bytes) FROM (SELECT octet_length(data) AS bytes" ++
        comptime source.from() ++ " AND seq < ? LIMIT ?)") catch |err| switch (err) {
        // "no such index" and "no query solution" have no code of their own.
        error.Sqlite => return .no_index,
        else => |other| return other,
    };
    defer size.finalize();
    try size.bind_int(1, before);
    try size.bind_int(2, SKILL_READ_ITEMS_MAX + 1);
    if (!try size.step()) return .over;
    const fits = size.column_int(0) <= SKILL_READ_ITEMS_MAX and
        size.column_int(1) <= SKILL_READ_BYTES_MAX;
    return if (fits) .fits else .over;
}

/// The skill marks before `?1` (= `?2`), the last per name, at most `?3` rows. Each item read
/// comes from an index of its source, so the read opens no other text of the session.
fn skill_baseline_sql(comptime messages: SkillSource) [:0]const u8 {
    return comptime (SKILL_BASELINE_HEAD ++ SkillSource.custom_items.from() ++
        SKILL_BASELINE_MARKS ++ messages.from() ++ SKILL_BASELINE_TAIL);
}

const SKILL_BASELINE_HEAD =
    \\WITH custom AS (
    \\ SELECT seq, json_extract(data, '$.data.details.name') AS name,
    \\  json_extract(data, '$.data.custom_type') AS type,
    \\  json_quote(json_extract(data, '$.data.details.names')) AS names
;
const SKILL_BASELINE_MARKS =
    \\
    \\  AND seq < ? AND instr(data, 'ymir-skill') > 0 AND json_valid(data) LIMIT -1
    \\), marks AS (
    \\ SELECT seq, name, type FROM custom WHERE type IN ('ymir-skill', 'ymir-skill-off')
    \\ UNION ALL
    \\ SELECT seq, substr(body, 1, instr(body, '"') - 1), 'ymir-skill'
    \\ FROM (SELECT seq, substr(json_extract(data, '$.data.text'), 14) AS body
;
const SKILL_BASELINE_TAIL =
    \\
    \\   AND seq < ? AND json_valid(data)
    \\   AND substr(json_extract(data, '$.data.text'), 1, 13) = '<skill name="')
    \\ WHERE instr(body, '"') > 1
    \\ UNION ALL
    \\ SELECT custom.seq, names.value, 'ymir-skill-drop'
    \\ FROM custom, json_each(custom.names) AS names
    \\ WHERE custom.type = 'ymir-skill-drop'
    \\), ranked AS (
    \\ SELECT name, type, ROW_NUMBER() OVER (PARTITION BY name ORDER BY seq DESC) AS n
    \\ FROM marks WHERE typeof(name) = 'text' AND name != ''
    \\) SELECT name, type, length(CAST(json_quote(name) AS BLOB)) FROM ranked
    \\ WHERE n = 1 ORDER BY name LIMIT ?
;

/// True when the last turn event of the session is `turn.started` (a turn runs, or the
/// runner stopped in it). One read-only connection.
pub fn last_turn_running(db_file: [:0]const u8) error{ Read, OutOfMemory }!bool {
    var refusal: store.Refusal = .{};
    var db = store.open(.session, db_file, .read_only, &refusal) catch |err| switch (err) {
        error.NoMemory => return error.OutOfMemory,
        else => return error.Read,
    };
    defer db.close();
    var statement = db.prepare("SELECT type FROM event WHERE type IN ('turn.started', " ++
        "'turn.completed') ORDER BY seq DESC LIMIT 1") catch return error.Read;
    defer statement.finalize();
    const has_row = statement.step() catch return error.Read;
    return has_row and turn_event(statement.column_text(0)) == .@"turn.started";
}

/// The type of a stored turn event; null for a type that is not an event type.
fn turn_event(text: []const u8) ?protocol.EventType {
    return std.meta.stringToEnum(protocol.EventType, text);
}

/// The skill mark types of `skill_baseline`: on, off, dropped.
const SkillMark = enum { @"ymir-skill", @"ymir-skill-off", @"ymir-skill-drop" };

test "session: the skill baseline reads only the marks through its two indexes" {
    var db = try Db.open(":memory:", .read_write_create);
    defer db.close();
    for (store.schema.of(.session).objects) |object| try db.exec(object.sql);
    try db.exec(store.schema.in_place.item_kind_seq.sql);
    try db.exec(store.schema.in_place.item_skill_message.sql);
    const sql = comptime skill_baseline_sql(.skill_messages);
    var statement = try db.prepare("EXPLAIN QUERY PLAN " ++ sql);
    defer statement.finalize();
    var kinds: u32 = 0;
    var messages: u32 = 0;
    while (try statement.step()) {
        const detail = statement.column_text(3);
        try std.testing.expect(std.mem.find(u8, detail, "SCAN item") == null);
        if (std.mem.find(u8, detail, "item_kind_seq") != null) kinds += 1;
        if (std.mem.find(u8, detail, "item_skill_message") != null) messages += 1;
    }
    try std.testing.expectEqual(1, kinds);
    try std.testing.expectEqual(1, messages);
}
