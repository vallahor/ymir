const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const store = @import("../store/store.zig");
const clock_module = @import("../clock.zig");
const paths = @import("../platform/paths.zig");
const run_module = @import("run.zig");
const db_module = @import("db.zig");
const Scheduler = @import("scheduler.zig");
const branch_ledger = @import("branch_ledger.zig");
const created_paths = @import("created_paths.zig");
const cleanup = @import("cleanup.zig");
const lifetime = @import("lifetime.zig");
const retention = @import("retention.zig");
const settings_table = @import("../settings/table.zig");
const query = @import("query.zig");
const Pool = @import("../loop/pool.zig");
const prep_module = @import("prep.zig");
const Token = @import("../loop/loop.zig").Token;

const NullRunners = struct {
    fn spawn(_: *anyopaque, _: *const run_module.Run) void {}
    fn kill(_: *anyopaque, _: *const run_module.Run) void {}
    fn runners(self: *NullRunners) Scheduler.Runners {
        return .{ .context = self, .vtable = &.{ .spawn = spawn, .kill = kill } };
    }
};

const InlineExecutor = struct {
    tokens: [16]Token = undefined,
    count: usize = 0,

    fn executor(self: *InlineExecutor) prep_module.Executor {
        return .{ .context = self, .submit_fn = submit };
    }

    fn submit(context: *anyopaque, job: Pool.Job) error{ QueueFull, Stopping }!void {
        const self: *InlineExecutor = @ptrCast(@alignCast(context));
        job.run(job.context);
        self.tokens[self.count] = job.token;
        self.count += 1;
    }
};

const NullPreparer = struct {
    fn begin(_: *anyopaque, _: u32, _: *const run_module.Run) void {}
    fn preparer(self: *NullPreparer) Scheduler.Preparer {
        return .{ .context = self, .begin_fn = begin };
    }
};

fn git_run(io: Io, gpa: std.mem.Allocator, cwd: []const u8, args: []const []const u8) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, "git");
    try argv.appendSlice(gpa, args);
    const out = try std.process.run(gpa, io, .{
        .argv = argv.items,
        .cwd = .{ .path = cwd },
    });
    defer gpa.free(out.stdout);
    defer gpa.free(out.stderr);
    if (out.term != .exited or out.term.exited != 0) return error.GitFailed;
}

fn init_git_repo(io: Io, gpa: std.mem.Allocator, root: []const u8) !void {
    try git_run(io, gpa, root, &.{ "init", "-q", "-b", "main" });
    try git_run(io, gpa, root, &.{ "config", "user.email", "test@example.com" });
    try git_run(io, gpa, root, &.{ "config", "user.name", "Test" });
    const readme = try std.fs.path.join(gpa, &.{ root, "README.md" });
    defer gpa.free(readme);
    var f = try Io.Dir.cwd().createFile(io, readme, .{});
    try f.writeStreamingAll(io, "init\n");
    f.close(io);
    try git_run(io, gpa, root, &.{ "add", "README.md" });
    try git_run(io, gpa, root, &.{ "commit", "-q", "-m", "init" });
}

fn list_all_for_test(
    db: created_paths.Db,
    arena: std.mem.Allocator,
    run_id: []const u8,
) ![]created_paths.Row {
    var stmt = try db.prepare(
        \\SELECT run, kind, path, created_at, removed_at FROM created_path
        \\ WHERE run = ?1 ORDER BY created_at, kind, path
    );
    defer stmt.finalize();
    try stmt.bind_text(1, run_id);
    var rows: std.ArrayList(created_paths.Row) = .empty;
    while (try stmt.step()) {
        const kind = try created_paths.Kind.parse(stmt.column_text(1));
        const removed_at: ?i64 = if (stmt.column_type(4) == .null) null else stmt.column_int(4);
        try rows.append(arena, .{
            .run = try arena.dupe(u8, stmt.column_text(0)),
            .kind = kind,
            .path = try arena.dupe(u8, stmt.column_text(2)),
            .created_at = stmt.column_int(3),
            .removed_at = removed_at,
        });
    }
    return rows.toOwnedSlice(arena);
}

test "created paths: C1 table schema, uniqueness on (run, kind, path), and C6 enum parse" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const db_path = try std.fs.path.joinZ(arena, &.{ root, "project.db" });
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, db_path, .read_write, &refusal);
    defer db.close();

    // C6: closed set enum rejects unknown strings.
    try testing.expectEqual(created_paths.Kind.worktree, try created_paths.Kind.parse("worktree"));
    try testing.expectEqual(created_paths.Kind.bundle, try created_paths.Kind.parse("bundle"));
    try testing.expectError(error.InvalidKind, created_paths.Kind.parse("unknown_kind"));

    // C1: ensure creates run_created; record inserts with null removed_at; duplicate is unique.
    try created_paths.ensure(db);
    const wt = try paths.run_file(arena, .native, root, .worktree, "yw_c1");
    try created_paths.record(db, "yw_c1", .worktree, wt, 1_700_000_000_000);
    try created_paths.record(db, "yw_c1", .worktree, wt, 1_700_000_005_000);
    try created_paths.record(db, "yw_c1", .branch, "ymir/yw_c1", 1_700_000_000_000);

    const open = try created_paths.list_open(db, arena, "yw_c1");
    try testing.expectEqual(@as(usize, 2), open.len);
    for (open) |row| {
        try testing.expectEqualStrings("yw_c1", row.run);
        try testing.expect(row.removed_at == null);
    }
    try testing.expectEqual(created_paths.Kind.branch, open[0].kind);
    try testing.expectEqualStrings("ymir/yw_c1", open[0].path);
    try testing.expectEqual(created_paths.Kind.worktree, open[1].kind);
    try testing.expectEqualStrings(wt, open[1].path);
    try testing.expectEqual(@as(i64, 1_700_000_000_000), open[1].created_at);
}

test "created paths: C2 prep records new tree/branch, skips existing/fail" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try init_git_repo(io, gpa, root);

    const db_path = try std.fs.path.joinZ(arena, &.{ root, "project.db" });
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, db_path, .read_write, &refusal);
    defer db.close();

    var clock: clock_module.FakeClock = .{ .wall = 1_700_000_000_000 };
    var runners: NullRunners = .{};
    var exec: InlineExecutor = .{};
    var prep = try prep_module.init(gpa, io, exec.executor(), root, "", 100);
    defer prep.deinit();
    var scheduler = Scheduler.init(gpa, db, clock.clock(), .{
        .runners = runners.runners(),
        .preparer = prep.preparer(),
    });
    defer scheduler.deinit();

    // 1. Fresh run: creates worktree and branch -> both recorded.
    var r_fresh: run_module.Run = .{ .worktree = true };
    try r_fresh.set(gpa, "id", "yw_fresh");
    try r_fresh.set(gpa, "parent", "sup:s1");
    _ = try scheduler.start(r_fresh);
    try testing.expectEqual(@as(usize, 1), exec.count);
    try prep.finish(&scheduler, exec.tokens[0]);

    const fresh_rows = try created_paths.list_open(db, arena, "yw_fresh");
    try testing.expectEqual(@as(usize, 2), fresh_rows.len);
    const expected_wt = try paths.run_file(arena, .native, root, .worktree, "yw_fresh");
    try testing.expectEqual(created_paths.Kind.branch, fresh_rows[0].kind);
    try testing.expectEqualStrings("ymir/yw_fresh", fresh_rows[0].path);
    try testing.expectEqual(created_paths.Kind.worktree, fresh_rows[1].kind);
    try testing.expectEqualStrings(expected_wt, fresh_rows[1].path);

    // 2. Pre-existing worktree + branch (adopted by leftover_adopt): NOT recorded as created.
    const adopted_wt = try paths.run_file(arena, .native, root, .worktree, "yw_exist");
    try git_run(io, gpa, root, &.{
        "worktree", "add", "-q", "-b", "ymir/yw_exist", adopted_wt, "HEAD",
    });
    var r_exist: run_module.Run = .{ .worktree = true };
    try r_exist.set(gpa, "id", "yw_exist");
    try r_exist.set(gpa, "parent", "sup:s1");
    _ = try scheduler.start(r_exist);
    try testing.expectEqual(@as(usize, 2), exec.count);
    try prep.finish(&scheduler, exec.tokens[1]);

    const exist_rows = try list_all_for_test(db, arena, "yw_exist");
    try testing.expectEqual(@as(usize, 0), exist_rows.len);

    // 3. Failed prep (non-worktree plain folder blocks worktree add): records nothing.
    const blocked_wt = try paths.run_file(arena, .native, root, .worktree, "yw_fail");
    try Io.Dir.cwd().createDirPath(io, blocked_wt);
    const blocker_file = try std.fs.path.join(arena, &.{ blocked_wt, "keep.txt" });
    var bf = try Io.Dir.cwd().createFile(io, blocker_file, .{});
    try bf.writeStreamingAll(io, "block\n");
    bf.close(io);
    var r_fail: run_module.Run = .{ .worktree = true };
    try r_fail.set(gpa, "id", "yw_fail");
    try r_fail.set(gpa, "parent", "sup:s1");
    _ = try scheduler.start(r_fail);
    try testing.expectEqual(@as(usize, 3), exec.count);
    try prep.finish(&scheduler, exec.tokens[2]);

    const fail_rows = try list_all_for_test(db, arena, "yw_fail");
    try testing.expectEqual(@as(usize, 0), fail_rows.len);
}

test "created paths: C3 removals set removed_at for tree, branch, bundle, folder" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try init_git_repo(io, gpa, root);

    const db_path = try std.fs.path.joinZ(arena, &.{ root, "project.db" });
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, db_path, .read_write, &refusal);
    defer db.close();

    var clock: clock_module.FakeClock = .{ .wall = 1_700_000_000_000 };
    var runners: NullRunners = .{};
    var prep_exec: InlineExecutor = .{};
    var prep = try prep_module.init(gpa, io, prep_exec.executor(), root, "", 100);
    defer prep.deinit();
    var clean_exec: InlineExecutor = .{};
    var cleaner = try cleanup.Cleaner.init(gpa, io, clean_exec.executor(), root, 200);
    defer cleaner.deinit();
    var scheduler = Scheduler.init(gpa, db, clock.clock(), .{
        .runners = runners.runners(),
        .preparer = prep.preparer(),
    });
    defer scheduler.deinit();

    // Start & prepare a worktree run.
    var r_c3: run_module.Run = .{ .worktree = true };
    try r_c3.set(gpa, "id", "yw_c3");
    try r_c3.set(gpa, "parent", "sup:s1");
    const idx = try scheduler.start(r_c3);
    try prep.finish(&scheduler, prep_exec.tokens[0]);
    const wt = try paths.run_file(arena, .native, root, .worktree, "yw_c3");

    // Create a commit on the subagent branch so bundle is written on discard cleanup.
    const extra = try std.fs.path.join(arena, &.{ wt, "work.txt" });
    var ef = try Io.Dir.cwd().createFile(io, extra, .{});
    try ef.writeStreamingAll(io, "work\n");
    ef.close(io);
    try git_run(io, gpa, wt, &.{ "add", "work.txt" });
    try git_run(io, gpa, wt, &.{ "commit", "-q", "-m", "work" });

    // Create run_folder and worktree run evidence folder and record them.
    const run_dir = try paths.run_file(arena, .native, root, .run, "yw_c3");
    try Io.Dir.cwd().createDirPath(io, run_dir);
    try created_paths.record(db, "yw_c3", .run_folder, run_dir, clock.wall);
    const wt_run_dir = try std.fs.path.join(arena, &.{ wt, ".ymir/local/runs/yw_c3" });
    try Io.Dir.cwd().createDirPath(io, wt_run_dir);
    const ev_file = try std.fs.path.join(arena, &.{ wt_run_dir, "note.txt" });
    var evf = try Io.Dir.cwd().createFile(io, ev_file, .{});
    try evf.writeStreamingAll(io, "evidence\n");
    evf.close(io);
    try created_paths.record(db, "yw_c3", .run_folder, wt_run_dir, clock.wall);

    // End and force-discard: moves evidence, writes bundle, removes tree and branch.
    clock.wall += 5_000;
    // The subagent reported: with `enforce_done`, a turn without a report is sent back.
    scheduler.actor.get(idx).report = .pass;
    try scheduler.send(.{ .turn_ended = .{ .run = idx, .end = .{ .done = "done" } } });
    try branch_ledger.record_run_end(db, "yw_c3", "ymir/yw_c3", "abc123", 1, clock.wall);
    try scheduler.send(.{ .cleanup_decide = .{ .run = idx, .how = .discard } });
    cleaner.sweep(&scheduler, clock.wall);
    try testing.expectEqual(@as(usize, 1), clean_exec.count);
    try cleaner.finish(&scheduler, clean_exec.tokens[0]);

    // Worktree, branch, and worktree run_folder should be marked removed; bundle should be open!
    const after_clean = try list_all_for_test(db, arena, "yw_c3");
    var saw_wt_removed = false;
    var saw_branch_removed = false;
    var saw_wt_run_removed = false;
    var saw_bundle_open = false;
    var bundle_path: []const u8 = "";
    for (after_clean) |row| {
        if (row.kind == .worktree and std.mem.eql(u8, row.path, wt)) {
            saw_wt_removed = row.removed_at != null;
        } else if (row.kind == .branch and std.mem.eql(u8, row.path, "ymir/yw_c3")) {
            saw_branch_removed = row.removed_at != null;
        } else if (row.kind == .run_folder and std.mem.eql(u8, row.path, wt_run_dir)) {
            saw_wt_run_removed = row.removed_at != null;
        } else if (row.kind == .bundle) {
            saw_bundle_open = row.removed_at == null;
            bundle_path = row.path;
        }
    }
    try testing.expect(saw_wt_removed);
    try testing.expect(saw_branch_removed);
    try testing.expect(saw_wt_run_removed);
    try testing.expect(saw_bundle_open);
    try testing.expect(bundle_path.len > 0);

    // Mark merged -> deletes bundle and sets removed_at on bundle.
    clock.wall += 5_000;
    try testing.expect(try branch_ledger.mark_merged(db, io, "yw_c3", clock.wall));
    const after_merge = try list_all_for_test(db, arena, "yw_c3");
    var saw_bundle_removed = false;
    for (after_merge) |row| {
        if (row.kind == .bundle and std.mem.eql(u8, row.path, bundle_path)) {
            saw_bundle_removed = row.removed_at != null;
        }
    }
    try testing.expect(saw_bundle_removed);

    // Purge of a run whose folder has only server files removes the folder and sets removed_at.
    const purge_id = "yw_c3_purge";
    const purge_dir = try paths.run_file(arena, .native, root, .run, purge_id);
    try Io.Dir.cwd().createDirPath(io, purge_dir);
    const sdb = try std.fs.path.join(arena, &.{ purge_dir, "session.db" });
    var sf = try Io.Dir.cwd().createFile(io, sdb, .{});
    sf.close(io);
    try created_paths.record(db, purge_id, .run_folder, purge_dir, clock.wall);
    const purge_run: run_module.Run = .{
        .id = purge_id,
        .parent = "sup:s1",
        .state = .done,
        .told = true,
        .ended_ms = clock.wall,
    };
    try db_module.run_put(db, gpa, &purge_run, "s1", null);
    {
        var ins = try db.prepare(
            \\INSERT INTO mail (run, sender, recipient, text, at, read, delivered, kind)
            \\ VALUES (?1, 'ymir', 'sup:s1', 'done', ?2, 1, ?2, 'child_end')
        );
        defer ins.finalize();
        try ins.bind_text(1, purge_id);
        try ins.bind_int(2, clock.wall);
        _ = try ins.step();
    }
    var purge_actor: @import("actor.zig") = .init(gpa, .{});
    defer purge_actor.deinit();
    const ret_ms = retention.max_age_ms_for(settings_table.RETENTION_DEFAULT_DAYS);
    const purge_now = clock.wall + ret_ms + lifetime.GRACE_MS + 1_000;
    const purged = try lifetime.purge(db, arena, &purge_actor, .{
        .scope = .live,
        .dry = false,
        .now_ms = purge_now,
        .folders = .{ .io = io, .root = root },
    });
    try testing.expectEqual(@as(u32, 1), purged.folders.folders);
    const open_after_purge = try created_paths.list_open(db, arena, purge_id);
    try testing.expectEqual(@as(usize, 0), open_after_purge.len);
    const all_after_purge = try list_all_for_test(db, arena, purge_id);
    try testing.expectEqual(@as(usize, 1), all_after_purge.len);
    try testing.expectEqual(purge_now, all_after_purge[0].removed_at.?);
}

test "created paths: C4 query from=created filters and enforces scope" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const db_path = try std.fs.path.joinZ(arena, &.{ root, "project.db" });
    const planner_path = try std.fs.path.joinZ(arena, &.{ root, "planner.db" });
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, db_path, .read_write, &refusal);
    defer db.close();
    var planner_db = try store.open(.planner, planner_path, .read_write, &refusal);
    defer planner_db.close();

    // Two sessions: s1 owns yw_a, s2 owns yw_other.
    const run_a: run_module.Run = .{ .id = "yw_a", .parent = "sup:s1", .state = .running };
    const run_b: run_module.Run = .{ .id = "yw_other", .parent = "sup:s2", .state = .running };
    try db_module.run_put(db, gpa, &run_a, "s1", null);
    try db_module.run_put(db, gpa, &run_b, "s2", null);

    try created_paths.record(db, "yw_a", .worktree, "/tmp/wt_a", 100);
    try created_paths.record(db, "yw_a", .branch, "ymir/yw_a", 100);
    try created_paths.record(db, "yw_a", .scratch, "/tmp/sc_a", 101);
    _ = try created_paths.mark_removed(db, "yw_a", .branch, "ymir/yw_a", 200);
    try created_paths.record(db, "yw_other", .worktree, "/tmp/wt_other", 102);

    // 1. Filter by run, kind, removed=false.
    const args1 = try std.json.parseFromSliceLeaky(
        query.Args,
        arena,
        "{\"from\":\"created\"," ++
            "\"where\":{\"run\":\"yw_a\",\"kind\":\"worktree\",\"removed\":false}}",
        .{},
    );
    const res1 = try query.run(.{
        .project = db,
        .planner = planner_db,
        .session = "",
        .caller = .{ .id = "sup:s1", .session = "s1", .cwd = root },
        .io = io,
        .root = root,
    }, arena, args1);
    try testing.expect(!res1.failed);
    try testing.expect(std.mem.find(u8, res1.text, "/tmp/wt_a") != null);
    try testing.expect(std.mem.find(u8, res1.text, "ymir/yw_a") == null);
    try testing.expect(std.mem.find(u8, res1.text, "/tmp/wt_other") == null);

    // 2. Filter removed=true returns only removed branch.
    const args2 = try std.json.parseFromSliceLeaky(
        query.Args,
        arena,
        "{\"from\":\"created\",\"where\":{\"run\":\"yw_a\",\"removed\":true}}",
        .{},
    );
    const res2 = try query.run(.{
        .project = db,
        .planner = planner_db,
        .session = "",
        .caller = .{ .id = "sup:s1", .session = "s1", .cwd = root },
        .io = io,
        .root = root,
    }, arena, args2);
    try testing.expect(!res2.failed);
    try testing.expect(std.mem.find(u8, res2.text, "ymir/yw_a") != null);
    try testing.expect(std.mem.find(u8, res2.text, "/tmp/wt_a") == null);

    // 3. Scope isolation: s1 cannot see s2's yw_other.
    const args3 = try std.json.parseFromSliceLeaky(
        query.Args,
        arena,
        "{\"from\":\"created\"}",
        .{},
    );
    const res3 = try query.run(.{
        .project = db,
        .planner = planner_db,
        .session = "",
        .caller = .{ .id = "sup:s1", .session = "s1", .cwd = root },
        .io = io,
        .root = root,
    }, arena, args3);
    try testing.expect(!res3.failed);
    try testing.expect(std.mem.find(u8, res3.text, "/tmp/wt_a") != null);
    try testing.expect(std.mem.find(u8, res3.text, "/tmp/wt_other") == null);
}
