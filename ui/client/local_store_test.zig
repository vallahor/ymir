//! Unit and WAL observation tests for `local_store.zig`.

const std = @import("std");
const builtin = @import("builtin");
const sqlite = @import("sqlite");
const local_store = @import("local_store.zig");

const testing = std.testing;

test "local_store: valid_session_id and path builders reject unsafe inputs" {
    const gpa = testing.allocator;
    try testing.expect(local_store.valid_session_id("s_1"));
    try testing.expect(local_store.valid_session_id("session-ABC_09"));
    try testing.expect(!local_store.valid_session_id(""));
    try testing.expect(!local_store.valid_session_id("../escape"));
    try testing.expect(!local_store.valid_session_id("a/b"));
    try testing.expect(!local_store.valid_session_id("a\\b"));
    try testing.expect(!local_store.valid_session_id("a b"));

    try testing.expectError(error.InvalidPath, local_store.project_db_path(gpa, ""));
    try testing.expectError(
        error.InvalidSessionId,
        local_store.session_db_path(gpa, "/tmp/root", "../bad"),
    );

    const p_path = try local_store.project_db_path(gpa, "/tmp/proj");
    defer gpa.free(p_path);
    try testing.expect(std.mem.endsWith(u8, p_path, "project.db"));

    const s_path = try local_store.session_db_path(gpa, "/tmp/proj", "s_42");
    defer gpa.free(s_path);
    try testing.expect(std.mem.endsWith(u8, s_path, "session.db"));
}

test "local_store: probe_session_lock is non-creating and rejects unsafe lock permissions" {
    // skip: requires POSIX file mode bits (0600/0644) for unsafe permission verification.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    // Missing parent folder: must report free without creating the folder.
    const missing_dir_db = try std.fs.path.join(gpa, &.{ base, "missing_dir", "session.db" });
    defer gpa.free(missing_dir_db);
    const missing_dir_probe = try local_store.probe_session_lock(gpa, io, missing_dir_db);
    try testing.expectEqual(local_store.LockStatus.free, missing_dir_probe.status);
    try testing.expectEqual(@as(?u32, null), missing_dir_probe.holder_pid);
    try testing.expectError(
        error.FileNotFound,
        tmp.dir.access(io, "missing_dir", .{}),
    );

    // Existing folder with no lock file: must report free without creating .writer-lock.
    const db_path = try std.fs.path.join(gpa, &.{ base, "session.db" });
    defer gpa.free(db_path);
    const no_lock_probe = try local_store.probe_session_lock(gpa, io, db_path);
    try testing.expectEqual(local_store.LockStatus.free, no_lock_probe.status);
    try testing.expectEqual(@as(?u32, null), no_lock_probe.holder_pid);
    try testing.expectError(
        error.FileNotFound,
        tmp.dir.access(io, "session.db.writer-lock", .{}),
    );

    // Group-readable lock file (0644): unsafe -> unknown.
    const lock_path = try std.mem.concatWithSentinel(
        gpa,
        u8,
        &.{ db_path, local_store.LOCK_SUFFIX },
        0,
    );
    defer gpa.free(lock_path);
    const unsafe_fd = std.c.open(
        lock_path.ptr,
        .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true },
        @as(std.c.mode_t, 0o644),
    );
    try testing.expect(unsafe_fd >= 0);
    _ = std.c.fchmod(unsafe_fd, 0o644);
    _ = std.c.close(unsafe_fd);
    const unsafe_probe = try local_store.probe_session_lock(gpa, io, db_path);
    try testing.expectEqual(local_store.LockStatus.unknown, unsafe_probe.status);

    // Tight 0600 unlocked lock file -> free.
    const tight_fd = std.c.open(lock_path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    try testing.expect(tight_fd >= 0);
    _ = std.c.fchmod(tight_fd, 0o600);
    _ = std.c.close(tight_fd);
    const unlocked_probe = try local_store.probe_session_lock(gpa, io, db_path);
    try testing.expectEqual(local_store.LockStatus.free, unlocked_probe.status);
    try testing.expectEqual(@as(?u32, null), unlocked_probe.holder_pid);
}

test "local_store: list_sessions returns empty when project.db is absent without creating files" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const sessions = try local_store.list_sessions(arena, io, root, .{});
    try testing.expectEqual(@as(usize, 0), sessions.len);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, ".ymir", .{}));
}

test "local_store: list_sessions and SessionObserver tail live WAL writes read-only" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.createDirPath(io, ".ymir/local/sessions/s_wal");

    // Seed project.db in WAL mode.
    const proj_path = try local_store.project_db_path(arena, root);
    const proj_path_z = try arena.dupeSentinel(u8, proj_path, 0);
    var proj_db = try sqlite.Db.open(proj_path_z, .read_write_create);
    defer proj_db.close();
    try proj_db.exec("PRAGMA journal_mode = WAL");
    try proj_db.exec(
        \\CREATE TABLE session (id TEXT PRIMARY KEY,
        \\ kind TEXT NOT NULL CHECK(kind IN ('user','run')),
        \\ title TEXT NOT NULL DEFAULT '', parent TEXT NOT NULL DEFAULT '',
        \\ backend TEXT NOT NULL DEFAULT 'ymir', created INTEGER NOT NULL,
        \\ last_seq INTEGER NOT NULL DEFAULT 0, last_active INTEGER NOT NULL DEFAULT 0);
        \\INSERT INTO session (id, kind, title, parent, backend, created, last_seq, last_active)
        \\ VALUES ('s_old', 'user', 'Older', '', 'ymir', 100, 2, 150);
        \\INSERT INTO session (id, kind, title, parent, backend, created, last_seq, last_active)
        \\ VALUES ('s_wal', 'user', 'Active WAL', 's_old', 'fake', 200, 3, 300);
        \\INSERT INTO session (id, kind, title, parent, backend, created, last_seq, last_active)
        \\ VALUES ('r_sub', 'run', 'Subagent', 's_wal', 'ymir', 250, 1, 250);
    );

    const all = try local_store.list_sessions(arena, io, root, .{ .limit = 10 });
    try testing.expectEqual(@as(usize, 3), all.len);
    try testing.expectEqualStrings("s_wal", all[0].id);
    try testing.expectEqual(local_store.SessionKind.user, all[0].kind);
    try testing.expectEqualStrings("Active WAL", all[0].title);
    try testing.expectEqualStrings("s_old", all[0].parent);
    try testing.expectEqualStrings("fake", all[0].backend);
    try testing.expectEqual(@as(i64, 3), all[0].last_seq);
    try testing.expectEqual(local_store.LockStatus.free, all[0].lock.status);
    try testing.expectEqualStrings("r_sub", all[1].id);
    try testing.expectEqualStrings("s_old", all[2].id);
    const user_only = try local_store.list_sessions(arena, io, root, .{
        .kind = .user,
        .limit = 1,
    });
    try testing.expectEqual(@as(usize, 1), user_only.len);
    try testing.expectEqualStrings("s_wal", user_only[0].id);
    // Seed session.db in WAL mode and keep the writer open while observing.
    const sess_path = try local_store.session_db_path(arena, root, "s_wal");
    const sess_path_z = try arena.dupeSentinel(u8, sess_path, 0);
    var sess_db = try sqlite.Db.open(sess_path_z, .read_write_create);
    defer sess_db.close();
    try sess_db.exec("PRAGMA journal_mode = WAL");
    try sess_db.exec(
        \\CREATE TABLE meta (k INTEGER PRIMARY KEY CHECK(k=0), id TEXT NOT NULL,
        \\ parent TEXT NOT NULL DEFAULT '', fork_seq INTEGER NOT NULL DEFAULT 0,
        \\ fork_item TEXT NOT NULL DEFAULT '', created INTEGER NOT NULL,
        \\ title TEXT NOT NULL DEFAULT '');
        \\CREATE TABLE event (seq INTEGER PRIMARY KEY AUTOINCREMENT, type TEXT NOT NULL,
        \\ turn TEXT NOT NULL DEFAULT '', item TEXT NOT NULL DEFAULT '',
        \\ author TEXT NOT NULL DEFAULT '', at INTEGER NOT NULL, data TEXT NOT NULL);
        \\INSERT INTO meta (k, id, parent, fork_seq, fork_item, created, title)
        \\ VALUES (0, 's_wal', 's_old', 2, 'item_2', 200, 'Active WAL');
        \\INSERT INTO event (type, turn, item, author, at, data)
        \\ VALUES ('item.started', 't1', 'i1', 'user', 201, '{"text":"hello"}');
        \\INSERT INTO event (type, turn, item, author, at, data)
        \\ VALUES ('turn.completed', 't1', '', '', 202, '{"status":"completed"}');
    );

    var observer = try local_store.SessionObserver.open(gpa, io, root, "s_wal");
    defer observer.close();

    const meta = (try observer.read_meta(arena)) orelse return error.TestExpectedMeta;
    try testing.expectEqualStrings("s_wal", meta.id);
    try testing.expectEqualStrings("s_old", meta.parent);
    try testing.expectEqual(@as(i64, 2), meta.fork_seq);
    try testing.expectEqualStrings("item_2", meta.fork_item);
    try testing.expectEqual(@as(i64, 200), meta.created);
    try testing.expectEqualStrings("Active WAL", meta.title);

    const batch1 = try observer.poll_events(arena, 0, 100);
    try testing.expectEqual(@as(usize, 2), batch1.len);
    try testing.expectEqual(@as(i64, 1), batch1[0].seq);
    try testing.expectEqualStrings("item.started", batch1[0].type);
    try testing.expectEqual(@as(i64, 2), batch1[1].seq);
    try testing.expectEqual(@as(i64, 2), observer.last_seq);

    // No new events yet.
    const empty = try observer.poll_next(arena, 100);
    try testing.expectEqual(@as(usize, 0), empty.len);

    // Writer commits a 3rd event while observer holds its read-only connection open.
    try sess_db.exec(
        \\INSERT INTO event (type, turn, item, author, at, data)
        \\ VALUES ('item.started', 't2', 'i2', 'assistant', 205, '{"text":"live"}');
    );
    const batch2 = try observer.poll_next(arena, 100);
    try testing.expectEqual(@as(usize, 1), batch2.len);
    try testing.expectEqual(@as(i64, 3), batch2[0].seq);
    try testing.expectEqualStrings("t2", batch2[0].turn);
    try testing.expectEqualStrings("{\"text\":\"live\"}", batch2[0].data);
    try testing.expectEqual(@as(i64, 3), observer.last_seq);
}
